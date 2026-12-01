import Combine
import Foundation
import os

// MARK: - PromoteToArchiveJob
//
// "Promote to Archive" (docs/archive_promotion_workflow.md §5, Rick
// 2026-08-15; hardened per codex QA rounds 1–2). ONE job per confirmation
// — N files, disk-paced through the MediaVolumeGate like every other MFO
// verb. Per file (see PromoteToArchiveJob+Steps.swift):
//
//   0. Reconcile the intent journal from any earlier interrupted run
//      (crash after rename / after manifest / mid-copy) so the archive
//      CONVERGES to exactly one copy + one manifest row + one catalog link
//      per source before new work starts.
//   1. Idempotency by SOURCE IDENTITY (source record id): a catalog copy
//      or a manifest row already naming this source ⇒ never copy again
//      (a manifest-only row is adopted into the catalog instead).
//   1b. Idempotency by CONTENT (GH #190): the source's sha256 is looked up
//      in the run's ArchiveDigestIndex (manifest + catalog archive fixity)
//      and the model's process-wide claims BEFORE the journal intent; a hit
//      is refused, naming the archived file. One date for the record
//      (GH #219): a Promote date the record cannot carry must agree with
//      the source's own date, or the file is refused here too.
//   2. Resolve the destination name; on collision, compare the existing
//      file's bytes with the source and ADOPT it if identical — `_NN` is
//      minted only for a genuinely different file.
//   3. Journal INTENT → copy source→`.partial` via open descriptors with
//      the TOCTOU contract (ArchivePromoteEngine) → verify → RENAME_EXCL →
//      fsync dir → journal RENAMED.
//   4. Probe the copy, append the manifest row (single O_APPEND write) →
//      journal MANIFEST.
//   5. Main actor: linked record + source stamp + noteCatalogRecordsMutated
//      + debounced save → journal DONE.
//
// Locked archive files (Rick 2026-09-27): once a copy's fixity is verified
// it is LOCKED (UF_IMMUTABLE, ArchiveFileLock) before its manifest row is
// written. A lock that fails never undoes a good copy: the file stays
// promoted and the outcome says "promoted — not locked" (warned on the row,
// logged, and the ledger's `archived` line carries locked=false).
//
// One date, three places (GH #219): the date chosen at Promote — typed on
// the sheet, set in Angel Review, or taken from a copy's hand-entered date —
// is the ONE value used for the placement (folder + filename prefix), the
// manifest's record_date / date_confidence, and the archived copy's catalog
// record (`dateDecision`).
//
// Free space for the WHOLE batch is checked once, up front (§5.2).
// Cancel-safe: the in-flight partial is removed; completed files stay
// (they are verified, journaled, indexed and recorded). Source files are
// NEVER modified — the pipeline only reads them.
//
// Promote-and-prune stage 2 (Rick 2026-09-12): at batch end the job
//   - appends one Media Ledger `archived` line per landed file (batch id
//     = the job id) and MIRRORS the ledger into the archive's 00_Index/
//     (GH #170) — both on the ledger's ordered off-main worker;
//   - when EVERY file landed verified (no failure, not cancelled),
//     computes the batch's protection line off-main, shows it on the
//     finished row (`protectionLine`) and offers the "Archived — what
//     next?" sheet ONCE (`model.offerArchivedWhatNext`). A failed file or
//     a cancel never offers the sheet.
//
// Memory: constant per file (ArchivePromoteEngine's chunk buffers); the
// plan/result/journal/ledger maps are O(selection + journal entries) — a
// few hundred bytes each. Worst case for a 500-file batch < 4 MB in-process.

let promoteLog = Logger(subsystem: "Rick-Breen.VideoScan", category: "promote")

/// (For Rick: `@MainActor` before the protocol name (SE-0470) says the
/// conformance itself may only be used from the UI thread — statically
/// checked, like the other new-style jobs.)
@MainActor
final class PromoteToArchiveJob: @MainActor MediaFileOperationJob {

    let id = UUID()
    let kind: MediaFileOperationKind = .promote
    let startedAt = Date()

    /// The confirmed plan (root, entries, byte totals). Immutable.
    let plan: ArchivePromotePlan

    weak var model: VideoScanModel?

    /// Per-disk pacing: the source volumes AND the archive volume. Held
    /// for the whole run (a batch is one long sequential read+write).
    private let gates: [MediaVolumeGate]

    /// One-file result rows for the end-of-run summary.
    struct FileOutcome: Identifiable, Equatable {
        enum Kind: Equatable { case promoted, adopted, skipped, failed }
        let id = UUID()
        let filename: String
        let kind: Kind
        /// relpath for promoted/adopted; reason for skipped / failed.
        let detail: String
        /// The catalog record this outcome is about (2026-09-19). Filenames
        /// collide — two `00000.MTS` from two cards, or two companions both
        /// named `<stem>.vs.archive.mov` — so a caller settling its own
        /// rows must match on this, never the name. Nil only for outcomes
        /// recorded without a record (none from the promote loop).
        var recordID: UUID? = nil
        /// Set when the file landed but could NOT be locked — why. The
        /// copy is good and stays; Verify Copies keeps listing it as not locked.
        var notLocked: String? = nil
        /// What the sound gate recorded for a file that landed: "sound on the
        /// left side only", or that the owner's tag accepted it without sound.
        var soundNote: String? = nil
        /// The refusal's code ("sound-silent", "duplicate", …) when a guard
        /// refused the file; Archive Angel chooses its words from it.
        var refusalCode: String? = nil
    }
    @Published private(set) var outcomes: [FileOutcome] = []

    /// The flag primitives (production = live chflags). Tests replace it
    /// before `start()` to inject a lock failure.
    var fileLock: ArchiveFileLock.Seams = .live
    /// source record id → why its archive copy could not be locked (this run).
    var lockWarnings: [UUID: String] = [:]
    /// The sound gate's measurement step (PromoteSoundGate). Production never
    /// assigns this: it stays `.live` (ffprobe + the levels pass on the
    /// source). Tests that promote random bytes replace it before the run.
    var soundMeasure: PromoteSoundGate.Measure = .live
    /// Where the job reads each file's issues (the Inspector's and the
    /// sheet's store). `startPromote` hands it the center's; nil = the
    /// job reads the catalog's keeper itself (PromoteToArchiveJob+Issues) —
    /// never "no issues".
    var issueRuns: IssueRunStore?
    /// source record id → the sound gate's note for a file it let through.
    var soundNotes: [UUID: String] = [:]
    /// "<file>: <why>" for each file the sound gate refused, in order — the
    /// finished row shows the first (names stay out of the persistent logs).
    var soundRefusalRows: [String] = []
    /// source record id → why this run's date was refused: an earlier,
    /// interrupted run had already placed the file elsewhere (codex r1 #3).
    var placementConflicts: [UUID: String] = [:]

    /// Destination paths claimed by THIS batch — resolved but possibly not
    /// on disk yet when the next file resolves. Folded into the collision
    /// check so two files in one batch can never pick the same name.
    var claimedNames = Set<String>()

    /// GH #190: sha256 → archived file, read once per run from the 00_Index
    /// manifest + the catalog's archive-copy fixity (ArchiveDigestIndex).
    /// Checked, with the model's process-wide claims, before any byte of a
    /// new file moves.
    var archiveDigests = ArchiveDigestIndex()

    /// Test seam (always nil in production): runs on the main actor after a
    /// file's digest is claimed AND proven and its sound has passed, before
    /// the destination is chosen or the journal intent is written — so a
    /// test can change the source under the copy, or cancel, at a
    /// deterministic point.
    var testHookAfterSourceProof: ((VideoRecord) -> Void)?
    /// Test seam (always nil in production): between the digest proof and
    /// the sound check — a file replaced here is no longer the proven one.
    var testHookBeforeSoundCheck: ((VideoRecord) -> Void)?

    /// "promote 1A2B3C4D item 3/12" — names the file being worked on in
    /// PERSISTENT log lines without naming the file (codex 2026-10-02 #7).
    /// The Promote window's outcome rows map it back to the file.
    var currentOpLabel = "promote"

    /// The operation label for item `index` (0-based) of `total`. Pure.
    nonisolated static func opLabel(jobID: UUID, index: Int, total: Int) -> String {
        "promote \(jobID.uuidString.prefix(8)) item \(index + 1)/\(total)"
    }

    /// Journal entries this run brought to `published` (file + manifest
    /// durable, catalog link in memory). Advanced to `done` ONLY after
    /// the batch-end `saveCatalogNow()` returns true (codex R3 blocker 5).
    var publishedThisBatch: [ArchivePromoteJournal.Entry] = []

    /// Media Ledger (stage 2): who this promotion is attributed to —
    /// `.promote` for the sheet / menu, `.angel` when Archive Angel ran it.
    var ledgerActor: MediaLedgerEvent.Actor = .promote
    /// The `archived` ledger lines collected per landed file, appended
    /// once at batch end (one worker hop, one fsync).
    var ledgerEvents: [MediaLedgerEvent] = []
    /// The records that landed verified this run (promoted or adopted) —
    /// the batch the protection line and the sheet describe.
    var landedIDs: [UUID] = []

    /// Stage 2: the batch's protection line, set only when every copy
    /// landed verified. Shown on the finished row.
    @Published private(set) var protectionLine: String?
    /// True once the "what next?" sheet was offered for this batch (a
    /// batch offers at most once).
    private(set) var offeredWhatNext = false

    @Published private(set) var state: MediaFileOperationState = .running {
        didSet {
            if !state.isActive, finishedAt == nil { finishedAt = Date() }
        }
    }
    @Published private(set) var finishedAt: Date?
    @Published private(set) var subtitleText: String
    @Published private(set) var fractionValue: Double = 0
    @Published private(set) var isIndeterminateValue: Bool = true
    private(set) var wasRefused = false

    /// The run Task — internal so tests can `await job.task?.value`.
    private(set) var task: Task<Void, Never>?
    /// The stage-2 tail (ledger append + mirror + protection + offer) —
    /// tests await it after `task`.
    private(set) var completionTask: Task<Void, Never>?

    var title: String {
        plan.entries.count == 1
            ? (plan.entries.first?.filename ?? "1 file")
            : "\(plan.entries.count) files → Master Archive"
    }
    var subtitle: String {
        if let label = waitingForVolumeLabel {
            return VolumeGateBoard.describeWait(label: label,
                                                root: waitingForVolumeRoot ?? "")
        }
        return subtitleText
    }
    var fraction: Double { fractionValue }
    var isIndeterminate: Bool { isIndeterminateValue }

    @Published private(set) var waitingForVolumeLabel: String?
    private var waitingForVolumeRoot: String?
    private var heldGates: [(gate: MediaVolumeGate, permit: PausableGatePermit)] = []

    // MARK: Init / start

    init(plan: ArchivePromotePlan,
         model: VideoScanModel,
         gates: [MediaVolumeGate] = []) {
        self.plan = plan
        self.model = model
        self.gates = gates
        self.subtitleText = plan.entries.isEmpty
            ? "Nothing to promote"
            : "Preparing to promote \(plan.entries.count) file(s)…"
    }

    /// Idempotent — a second call is a no-op.
    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            await self.runHoldingGates()
        }
    }

    /// Park the row as refused before any work (Center-level guard).
    func refuseToStart(reason: String) {
        guard task == nil, state.isActive else { return }
        wasRefused = true
        finish(failed: reason)
        task = Task {}
    }

    func cancel() {
        guard state.isActive else { return }
        state = .cancelling
        subtitleText = "Cancelling…"
        task?.cancel()
    }

    // MARK: Gates

    private func runHoldingGates() async {
        for gate in gates {
            waitingForVolumeLabel = gate.label
            waitingForVolumeRoot = gate.root
            let permit = PausableGatePermit(semaphore: gate.semaphore)
            do {
                try await permit.acquire()
                heldGates.append((gate, permit))
                VolumeGateBoard.shared.claim(root: gate.root, jobID: id,
                                             name: "Promote \(title)")
            } catch {
                waitingForVolumeLabel = nil
                waitingForVolumeRoot = nil
                await releaseGates()
                finishCancelled()
                return
            }
        }
        waitingForVolumeLabel = nil
        waitingForVolumeRoot = nil
        await run()
        await releaseGates()
    }

    private func releaseGates() async {
        for entry in heldGates.reversed() {
            await entry.permit.close()
            VolumeGateBoard.shared.clear(root: entry.gate.root, jobID: id)
        }
        heldGates = []
    }

    // MARK: Run

    struct Tally {
        var promoted = 0, adopted = 0, skipped = 0, failed = 0
        /// Landed (promoted or adopted) but not locked — a warning.
        var notLocked = 0
        var bytesDone: Int64 = 0
    }

    private func run() async {
        guard state != .cancelling else { finishCancelled(); return }
        guard let model else { finish(failed: "The catalog went away before the job could start"); return }
        guard let ctx = preflight(model: model) else { return }

        var tally = Tally()
        let total = plan.entries.count
        promoteLog.info("promote START: \(total) file(s) → \(ctx.root, privacy: .public)")
        isIndeterminateValue = false

        // GH #190 — what the archive already holds, by content. Read once,
        // off-main; an index that cannot be read refuses the run (Promote
        // could not prove a file is not already archived).
        subtitleText = "Reading the archive index…"
        do {
            archiveDigests = try await ArchiveDigestIndex.loadOffMain(rootPath: ctx.root)
        } catch {
            let why = "The archive index could not be read to check for files already in the archive — \(Self.describe(error)). Nothing was copied."
            model.log("Promote: refused — \(why)")
            appLog.write("promote REFUSED: \(why)")
            finish(failed: why)
            return
        }
        archiveDigests.addArchiveCopies(model.records, root: ctx.root)
        if archiveDigests.malformedRows > 0 {
            model.log("Promote: \(archiveDigests.malformedRows) archive index row(s) could not be read and were skipped — a duplicate of the file(s) they name cannot be detected; repair the row(s) by hand.")
            appLog.write("promote: \(archiveDigests.malformedRows) malformed manifest row(s) skipped by the duplicate check")
        }
        promoteLog.info("promote: archive holds \(self.archiveDigests.count, privacy: .public) distinct digest(s)")

        // Step 0 — converge anything an earlier run left half-done.
        subtitleText = "Checking the archive journal…"
        let reconciled = await reconcileJournal(model: model, ctx: ctx)
        if reconciled > 0 {
            model.log("Promote: finished \(reconciled) promotion(s) an earlier run left incomplete.")
        }

        for (index, entry) in plan.entries.enumerated() {
            if Task.isCancelled || state == .cancelling { break }
            subtitleText = "\(index + 1)/\(total) · \(entry.filename)"
            currentOpLabel = Self.opLabel(jobID: id, index: index, total: total)
            let outcome = await promoteOne(entry: entry, model: model, ctx: ctx,
                                           bytesDone: tally.bytesDone)
            settle(outcome, for: entry, tally: &tally, model: model)
            if case .cancelled = outcome { break }
        }

        // Batch end: ONE durable catalog save; only then are the batch's
        // journal entries marked done. Runs on cancel too — whatever was
        // published stays published and must be persisted.
        let saved = await finalizeBatch(model: model, ctx: ctx)
        finishRun(tally: tally, saved: saved, model: model, ctx: ctx)
    }

    private func finishRun(tally: Tally, saved: Bool, model: VideoScanModel, ctx: RunContext) {
        // Stage 2, part 1 — the ledger lines for whatever landed, even on
        // cancel (those copies are verified and in the archive). The mirror
        // into 00_Index/ is part 2: only a batch that finished cleanly
        // copies the ledger into the archive (a cancel must leave no
        // in-flight file behind — the cancel sensor enumerates the tree).
        let landedCancelled = Task.isCancelled || state == .cancelling
        let ledgerFlush = flushLedger(model: model, root: ctx.root, mirror: !landedCancelled)

        if landedCancelled {
            let kept = tally.promoted + tally.adopted
            let done = kept > 0 ? " (\(kept) already promoted stay in the archive)" : ""
            model.log("Promote: cancelled\(done).")
            finishCancelled()
            completionTask = ledgerFlush
            return
        }
        var parts = ["Promoted \(tally.promoted)"]
        if tally.adopted > 0 { parts.append("adopted \(tally.adopted)") }
        parts.append("skipped \(tally.skipped)")
        parts.append("failed \(tally.failed)")
        if tally.notLocked > 0 {
            parts.append("\(tally.notLocked) promoted — NOT locked (Verify Copies lists them)")
        }
        if !saved && (tally.promoted + tally.adopted) > 0 {
            parts.append("catalog save deferred (links re-established next run)")
        }
        let summary = parts.joined(separator: " · ")
        model.log("Promote: \(summary).")
        if tally.promoted + tally.adopted == 0 && tally.failed > 0 {
            finish(failed: summary)
            showSoundRefusals(after: summary)
            completionTask = ledgerFlush
            return
        }
        finish(success: summary)
        showSoundRefusals(after: summary)

        // Stage 2, part 2 — protection line + the sheet, ONLY when every
        // copy landed verified: no failed file, something landed.
        let landed = landedIDs
        guard tally.failed == 0, !landed.isEmpty else { completionTask = ledgerFlush; return }
        let bytes = plan.entries.filter { landed.contains($0.recordID) }.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let batchID = id.uuidString
        completionTask = Task { [weak self, weak model] in
            await ledgerFlush?.value
            guard let self, let model else { return }
            let protection = await model.batchProtection(for: landed)
            self.protectionLine = protection.displayLine
            model.log("Promote: protection now — \(protection.displayLine)")
            guard !self.offeredWhatNext else { return }
            self.offeredWhatNext = true
            model.offerArchivedWhatNext(batchID: batchID, recordIDs: landed, totalBytes: bytes,
                                        protection: protection, source: .promoteBatch)
        }
    }

    /// The finished row says WHY a file was refused for its sound: the
    /// summary, then the first refused file and its sentence. Row text only
    /// — the persistent lines carry the op id, the code and path-free facts
    /// (`noteRefusal`). Pure text builder below.
    private func showSoundRefusals(after summary: String) {
        guard let text = Self.soundRefusalSubtitle(summary: summary, rows: soundRefusalRows) else { return }
        subtitleText = text
    }

    nonisolated static func soundRefusalSubtitle(summary: String, rows: [String]) -> String? {
        guard let first = rows.first else { return nil }
        let more = rows.count > 1 ? " (and \(rows.count - 1) more refused for their sound)" : ""
        return "\(summary) — \(first)\(more)"
    }

    /// Append this run's `archived` lines and (for a clean finish) mirror
    /// the ledger into the archive — both on the ledger's ordered worker.
    /// nil when nothing landed (no lines, no mirror).
    private func flushLedger(model: VideoScanModel, root: String, mirror: Bool) -> Task<Void, Never>? {
        guard !ledgerEvents.isEmpty else { return nil }
        let events = ledgerEvents
        ledgerEvents.removeAll()
        let append = model.ledgerAppend(events)
        guard mirror else { return append }
        return model.mediaLedger.mirror(intoArchiveRoot: root)
    }

    /// Count, record and log one file's result (the run loop's body; split
    /// out to keep `run()` readable).
    private func settle(_ outcome: FileResult, for entry: ArchivePromotePlan.Entry,
                        tally: inout Tally, model: VideoScanModel) {
        switch outcome {
        case .promoted(let relPath):
            tally.promoted += 1
            tally.bytesDone += entry.sizeBytes
            record(.promoted, entry.filename, relPath, recordID: entry.recordID,
                   notLocked: noteLockWarning(entry, &tally, model: model),
                   soundNote: soundNotes[entry.recordID])
        case .adopted(let relPath):
            tally.adopted += 1
            tally.bytesDone += entry.sizeBytes
            record(.adopted, entry.filename, relPath, recordID: entry.recordID,
                   notLocked: noteLockWarning(entry, &tally, model: model),
                   soundNote: soundNotes[entry.recordID])
            model.log("Promote: \(entry.filename) — an identical copy already sat at \(relPath); adopted it (no second copy).")
        case .skipped(let why):
            tally.skipped += 1
            record(.skipped, entry.filename, why, recordID: entry.recordID)
            model.log("Promote: skipped \(entry.filename) — \(why).")
        case .failed(let why):
            tally.failed += 1
            tally.bytesDone += entry.sizeBytes
            record(.failed, entry.filename, why, recordID: entry.recordID)
            model.log("Promote: FAILED \(entry.filename) — \(why)")
            promoteLog.error("promote FAILED \(entry.filename, privacy: .public): \(why, privacy: .public)")
        case .refused(let refusal):
            if refusal.kind == .skipped {
                tally.skipped += 1
            } else {
                tally.failed += 1
                tally.bytesDone += entry.sizeBytes
            }
            // The detail (names, paths, dates) goes to the outcome row
            // only; the persistent lines carry the op id + code + facts.
            record(refusal.kind, entry.filename, refusal.detail, recordID: entry.recordID,
                   refusalCode: refusal.code.rawValue)
            if refusal.code.isSound { soundRefusalRows.append("\(entry.filename): \(refusal.detail)") }
            noteRefusal(refusal, model: model)
        case .cancelled:
            break
        }
    }

    /// The ONE place a Promote refusal reaches persistent logs (console +
    /// catalog.log, videoscan.log, unified log): op id, code, path-free
    /// facts (codex 2026-10-02 #7).
    private func noteRefusal(_ refusal: Refusal, model: VideoScanModel) {
        let op = currentOpLabel
        model.log("Promote: \(op) refused [\(refusal.code.rawValue)] — \(refusal.logFacts). The file and the reason are listed in the Promote window.")
        appLog.write("promote REFUSED [\(refusal.code.rawValue)] \(op): \(refusal.logFacts)")
        promoteLog.notice("promote REFUSED [\(refusal.code.rawValue, privacy: .public)] \(op, privacy: .public): \(refusal.logFacts, privacy: .public)")
    }

    func record(_ kind: FileOutcome.Kind, _ filename: String, _ detail: String, recordID: UUID? = nil,
                notLocked: String? = nil, soundNote: String? = nil, refusalCode: String? = nil) {
        outcomes.append(FileOutcome(filename: filename, kind: kind, detail: detail, recordID: recordID,
                                    notLocked: notLocked, soundNote: soundNote, refusalCode: refusalCode))
    }

    /// The "promoted — not locked" warning for one landed entry, if any:
    /// counted, logged loudly, returned for the outcome row.
    private func noteLockWarning(_ entry: ArchivePromotePlan.Entry, _ tally: inout Tally,
                                 model: VideoScanModel) -> String? {
        guard let why = lockWarnings[entry.recordID] else { return nil }
        tally.notLocked += 1
        model.log("Promote: WARNING \(entry.filename) is promoted but NOT locked — \(why). The copy is good and stays; Verify Copies will list it as not locked.")
        appLog.write("promote: WARNING \(entry.filename) promoted but NOT locked — \(why)")
        promoteLog.error("promote NOT LOCKED \(entry.filename, privacy: .public): \(why, privacy: .public)")
        return why
    }

    func applyProgress(_ fraction: Double) {
        guard state.isActive else { return }
        fractionValue = min(1, max(fractionValue, fraction))
    }

    /// Phase text from the copy/verify loop ("Copying X · 47 of 69 GB ·
    /// 187 MB/s · ~2 min"). Only while active — a finished/cancelled row
    /// keeps its summary.
    func applyPhaseSubtitle(_ text: String) {
        guard state.isActive else { return }
        subtitleText = text
    }

    // MARK: Finish helpers

    func finish(success: String) {
        state = .finished(summary: success)
        subtitleText = success
        fractionValue = 1.0
        isIndeterminateValue = false
    }

    func finish(failed: String) {
        // Rick 2026-08-26: a job whose cancel was requested NEVER ends
        // .failed — the SIGTERM'd child's non-zero exit, or any typed error
        // thrown while the Task unwinds, is the user's Stop, not a failure.
        // (Stalls are unaffected: the watchdog cancels the Task but never
        // sets .cancelling — see MediaFileOperationState.cancelWasRequested.)
        if state.cancelWasRequested { finishCancelled(); return }
        state = .failed(message: failed)
        subtitleText = failed
        isIndeterminateValue = false
        promoteLog.warning("promote failed: \(failed, privacy: .public)")
    }

    private func finishCancelled() {
        state = .cancelled
        subtitleText = "Cancelled"
        isIndeterminateValue = false
    }

    static func humanBytes(_ bytes: Int64) -> String {
        // Rick 2026-08-18: one app-wide decimal formatter (Finder / df base).
        MediaBytes.display(bytes)
    }
}

/// Typed per-file failure so the summary row carries the exact reason.
struct PromoteError: Error, Sendable {
    let message: String
}
