// ArchiveAngelJob.swift
// Archive Angel — Stage 1 as an MFO job (archive_angel_design.md, retired — git show f82bbd69^:docs/archive_angel_design.md §3–§5).
//
// Consider N candidates → prepare each one's companions in the buffer →
// stop for review. The plan (`plan.json` in the batch folder) is saved
// after every step, so a quit or crash leaves a recoverable batch.
//
// Guardrails (codex #1239 / my #1240):
//   • identity is captured per entry (contentHash / size / mtime) for
//     Promote's re-check;
//   • a companion counts as DONE only when its sub-job finished AND the
//     file exists with size > 0 — partial outputs are never counted;
//   • cancel stops the current sub-job and leaves what was prepared
//     as `.ready`, the rest `.pending`, plan status `.preparing`.
//
// Cancel vs skip (Rick 2026-09-13): `cancel()` ends the JOB — sub-job and
// task both cancelled, the batch settles. `skip(entryID:)` ends ONE ROW —
// only that row's sub-job is cancelled, the row becomes `.skipped`, its
// partial companions are deleted, and the loop carries on with the next
// entry. The job's state is never touched by a skip.
//
// Originals are never copied here. Every media-writing step is an
// existing job (Verify Audio, Balance Audio, Transcode) launched through
// the Center with the buffer as its output — nothing new touches ffmpeg.

import Combine
import Foundation
import OSLog
import VideoScanCore

private let angelLog = Logger(subsystem: "Rick-Breen.VideoScan", category: "archiveAngel")

@MainActor
final class ArchiveAngelJob: @MainActor MediaFileOperationJob {

    let id = UUID()
    let kind: MediaFileOperationKind = .archiveAngel
    let startedAt = Date()

    weak var model: VideoScanModel?
    weak var center: MediaFileOperationsCenter?

    let bufferRoot: URL
    let requestedCount: Int
    let makeLossless: Bool
    /// "Prepare with Archive Angel" from the catalog (Rick 2026-09-11):
    /// exactly these records, no pick. The hard floor still applies —
    /// a 40-second clip is refused with its reason, never silently — but
    /// nothing else is ranked or dropped.
    let explicitRecordIDs: [UUID]?
    /// The recommendation policy (the façade's AngelRecommendationPolicy;
    /// `.builtIn` by default): its floors, signals, weights and tables.
    let policy: AngelRecommendationPolicy
    var weights: ArchiveAngelWeights { policy.weights }

    /// The batch plan — rewritten (and saved) after every step.
    @Published private(set) var plan: ArchiveAngelPlan

    @Published private(set) var state: MediaFileOperationState = .running {
        didSet {
            if !state.isActive, finishedAt == nil { finishedAt = Date() }
            // THE HAND-OVER (codex #258 F7): the instant this job stops
            // being "a Prepare still running", what it held is handed to the
            // façade, which keeps it held until the buffer has been re-read.
            // Every way out (finished, failed, cancelled, refused) is here.
            if oldValue.isActive, !state.isActive {
                model?.archiveAngel.notePrepareEnded(holding: Self.heldRecordIDs(explicit: explicitRecordIDs, plan: plan))
            }
        }
    }
    @Published private(set) var finishedAt: Date?
    @Published private(set) var subtitleText = "Walking the catalog…"
    @Published private(set) var fractionValue: Double = 0
    @Published private(set) var isIndeterminateValue = true
    private(set) var wasRefused = false

    /// Internal so tests can `await job.task?.value`.
    private(set) var task: Task<Void, Never>?
    /// The Verify / Balance / Transcode job currently running for an
    /// entry — cancelled together with this job, and cancelled ALONE when
    /// that one entry is skipped.
    private var currentSubJob: (any MediaFileOperationJob)?
    /// The entry the preparation loop is holding right now (nil between
    /// entries). `skip(entryID:)` uses it to tell "this is the live one,
    /// the loop will clean up after me" from "nobody is holding it, I clean
    /// up myself".
    private(set) var preparingEntryID: UUID?

    /// The last stage's proof (REPORT ONLY — ArchiveAngelBalancedProof.swift).
    /// A seam: tests inject an outcome, a throw, a hang or missing tools.
    var balancedCopyProver: ArchiveAngelBalancedProof.Prover = ArchiveAngelBalancedProof.engine
    /// TEST SEAM for "Prove balanced copies after Prepare"; nil = the Angel's
    /// setting, read when the stage starts.
    var provesBalancedCopiesOverride: Bool?
    /// The proof running now — cancelled by Stop, and by a Skip of its row.
    private var proofTask: Task<BalancedCopyProof.Outcome, Never>?
    /// TEST SEAM (rules v17): the issues engine and the file checks the
    /// Check for Issues job runs with; nil = the real ones (IssuesProbe.check).
    var issuesCheckSeams: (checker: IssuesCheckJob.Checker, stat: AVSyncJob.Stat, vouch: AVSyncJob.Vouch)?

    var title: String {
        explicitRecordIDs == nil
            ? "Archive Angel — consider \(requestedCount)"
            : "Archive Angel — prepare \(requestedCount) selected"
    }
    var subtitle: String { subtitleText }
    var fraction: Double { fractionValue }
    var isIndeterminate: Bool { isIndeterminateValue }

    init(model: VideoScanModel, center: MediaFileOperationsCenter,
         count: Int, makeLossless: Bool, bufferRoot: URL,
         explicitRecordIDs: [UUID]? = nil, policy: AngelRecommendationPolicy = .builtIn) {
        self.model = model
        self.center = center
        let wanted = max(1, explicitRecordIDs?.count ?? count)
        self.requestedCount = wanted
        self.makeLossless = makeLossless
        self.bufferRoot = bufferRoot
        self.explicitRecordIDs = explicitRecordIDs
        self.policy = policy
        let dir = ArchiveAngelPlanStore.newBatchDir(bufferRoot: bufferRoot)
        self.plan = ArchiveAngelPlan(batchDir: dir, requestedCount: wanted, makeLossless: makeLossless)
    }

    /// The catalog's "Prepare with Archive Angel": every requested record
    /// that clears the hard floor becomes a pick, best score first; the
    /// rest are counted by reason so the finish line can say why. Rows
    /// already in a prepared batch are refused as such. Pure.
    ///
    /// Deliberately NOT run through `markDerivatives` (codex #1345): the
    /// user chose these rows, so a "_balanced" export they picked on
    /// purpose is not displaced by a same-folder original they did not
    /// pick. The HARD floors still apply, and since the projection's
    /// `archivedCopyExists` now follows provenance, an explicitly
    /// selected version of something archived is refused as
    /// `.duplicateArchived` — the same answer the to-do view gives by
    /// hiding it (the catalog's Prepare item pre-filters on
    /// `pfNotYetArchived`, so such a row normally never reaches here).
    ///
    /// Duration: an explicit pick is judged against
    /// `explicitPickMinimumDurationSeconds` (60 s), not the automatic
    /// 2-minute floor (Rick 2026-09-21) — raising the proposal floor must
    /// not refuse a 90 s clip Rick chose himself. Every floor the policy
    /// marks `explicitPicks: false` (Live Photo motion, recent phone clips)
    /// is off here for the same reason (`forExplicitPicks`).
    nonisolated static func explicitSelection(
        ids: [UUID], inFlight: Set<UUID>, now: Date = Date(),
        policy base: AngelRecommendationPolicy = .builtIn,
        project: (UUID) -> ArchiveAngelCandidate?
    ) -> ArchiveAngelSelection {
        var picks: [ArchiveAngelPick] = []
        var rejected: [ArchiveAngelRejection: Int] = [:]
        var seen = Set<UUID>()
        // Rick 2026-09-21: the Live Photo / recent-phone-clip rules keep
        // the Angel from PROPOSING such files; a hand-picked one goes.
        let policy = base.forExplicitPicks()
        for id in ids where seen.insert(id).inserted {
            guard var candidate = project(id) else { continue }
            if inFlight.contains(id) { rejected[.inAnotherBatch, default: 0] += 1; continue }
            // The person chose this row: attention memory (resting,
            // fatigue) does not apply to an explicit pick.
            candidate.attention = .none
            candidate.familySkips = 0
            switch ArchiveAngelScorer.verdict(candidate, policy: policy, now: now) {
            case .eligible(let score, let evidence):
                picks.append(.init(candidate: candidate, score: score, evidence: evidence))
            case .rejected(let reason):
                rejected[reason, default: 0] += 1
            }
        }
        picks.sort { $0.score > $1.score }
        return ArchiveAngelSelection(picks: picks, overflow: 0, rejected: rejected)
    }

    // MARK: What this run holds (GH #258)

    /// The records this Prepare holds WHILE IT RUNS — what "Delete
    /// duplicates" must leave alone until the batch is ready (from then on
    /// the prepared set says so). Empty once the job is over — at that
    /// instant the same ids are handed to the façade (`state`'s observer),
    /// so there is no moment at which nobody holds them. O(entries).
    var heldRecordIDs: Set<UUID> {
        state.isActive ? Self.heldRecordIDs(explicit: explicitRecordIDs, plan: plan) : []
    }

    /// Pure: the plan's rows still on their way into the batch (pending /
    /// preparing / ready — the same statuses `inFlightRecordIDs` reserves
    /// for a live batch; a skipped or failed row is free), and — until the
    /// plan has rows — the records picked by hand for it.
    nonisolated static func heldRecordIDs(explicit: [UUID]?, plan: ArchiveAngelPlan) -> Set<UUID> {
        var ids = Set<UUID>()
        for entry in plan.entries where entry.status.isUnsettled || entry.status == .ready { ids.insert(entry.id) }
        if plan.entries.isEmpty, let explicit { ids.formUnion(explicit) }
        return ids
    }

    // MARK: Lifecycle

    /// Why this job must not start (nil = go). Mirrors Promote's gates.
    func preflight(model: VideoScanModel) -> String? {
        if model.isReadOnly {
            return "This catalog is open read-only — Archive Angel cannot prepare files here."
        }
        if model.masterArchive == nil {
            return "No Master Archive is designated yet — initialize one first (Archive tab)."
        }
        return nil
    }

    /// Idempotent — a second call is a no-op.
    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            await self.run()
        }
    }

    func refuseToStart(reason: String) {
        guard task == nil, state.isActive else { return }
        wasRefused = true
        finish(failed: reason)
        task = Task {}
    }

    /// STOP THE WHOLE JOB. Cancels the live sub-job AND this job's task, so
    /// `stopRequested` turns true, the loop breaks and the batch settles
    /// (`finishCancelled`). Contrast `skip(entryID:)`, which cancels only
    /// the sub-job and leaves the job running.
    func cancel() {
        guard state.isActive else { return }
        state = .cancelling
        subtitleText = "Cancelling — prepared candidates stay reviewable…"
        currentSubJob?.cancel()
        proofTask?.cancel()
        task?.cancel()
    }

    private var stopRequested: Bool { state.cancelWasRequested || Task.isCancelled }
    /// Stage 1a′ (ArchiveAngelJob+Issues.swift) reads Stop through this.
    var stopRequestedForIssues: Bool { stopRequested }

    /// Stage 1a′: run the Check for Issues sub-job — Stop cancels it with the
    /// batch (`cancel()` cancels `currentSubJob`).
    func runIssuesSubJob(_ job: IssuesCheckJob, subtitle: String) async {
        subtitleText = subtitle
        currentSubJob = job
        await job.task?.value
        currentSubJob = nil
    }
    /// A plan.json write failed: the job is already `.failed` with the
    /// reason, and nothing after it may run or report success (audit #5).
    private var planSaveFailed = false
    /// Orders this job's plan.json saves (ArchiveAngelPlanWriter).
    private var saveGeneration: UInt64 = 0
    /// When the current preparation step began (set by prepare's progress()).
    private var stepStartedAt: Date?
    private func nextSaveGeneration() -> UInt64 { saveGeneration += 1; return saveGeneration }

    // MARK: Skip one entry (Rick 2026-09-13: "just skip this file for this
    // batch is fine. skip.")
    //
    // A skip is NOT a cancel. Nothing here touches `state` or `task`, so
    // `stopRequested` stays false: the batch keeps running and moves to the
    // next entry. The only thing cancelled is the sub-job of the row being
    // skipped. The decision lives in the plan (`EntryStatus.skipped`),
    // which is saved immediately, so it survives a quit and a settle.
    //
    // Scope: THIS batch only. No disposition, tag or catalog field is
    // written — a later batch may propose the file again.

    /// The detached half of the last non-live skip or the cancel settle
    /// (removal → plan save → companion reconciliation). Internal so
    /// tests can await it; production never needs to.
    private(set) var cleanupTask: Task<Void, Never>?

    /// Skip `id` for this batch. Valid from `.pending`, `.preparing` and
    /// `.ready`; anything else (already promoted, failed or skipped) is
    /// refused and returns false. Once the job is over, only a row still
    /// WAITING for buffer space may be skipped (codex review 2026-09-20
    /// #11): it never needed the job, and the batch it sits in is the one
    /// on disk.
    @discardableResult
    func skip(entryID id: UUID, now: Date = Date()) -> Bool {
        guard state.isActive else { return skipAfterFinish(entryID: id, now: now) }
        // The transition itself lives on the plan (pure, unit-tested); the
        // job only does the side effects.
        guard let (idx, before) = plan.skipEntry(id: id, now: now, note: Self.skipNoteMaker(for: plan, id: id)) else { return false }
        let filename = plan.entries[idx].filename
        note("Archive Angel: you skipped \(filename) — out of this batch (it was \(before.rawValue)); "
             + "nothing was written to the catalog record; the Angel remembers the pass (ledger) and "
             + "will rank it lower next time")
        // Phase 1 attention memory: the pass is a ledger line, not a
        // catalog field — the scorer reads it back as fatigue.
        model?.ledgerAngelAttention(.angelSkipped, recordIDs: [id], batchID: plan.batchID, reason: "skip", at: now)

        if preparingEntryID == id {
            // The live one. Stop ONLY its sub-job; the loop notices the
            // `.skipped` status when the sub-job unwinds, deletes the
            // partial companions and continues with the next entry. The
            // buffer folder must NOT be deleted here — ffmpeg may still
            // have the file open (or the balanced-copy proof be reading it).
            currentSubJob?.cancel()
            proofTask?.cancel()
            subtitleText = "Skipping \(filename)…"
        } else {
            // Nobody is holding it: reclaim its buffer space and persist
            // the decision now. Both hops are off the main actor. Its
            // catalogued companions are retired AFTER the removal, and
            // only when their files are confirmed gone (codex #1572;
            // review 2026-09-20 #4).
            let snapshot = plan
            let entry = plan.entries[idx]
            let generation = nextSaveGeneration()
            let fault = ArchiveAngelPlanWriter.injectedFailure   // test seam, read on the tree (nil in production)
            cleanupTask = TaskTreeScope.detached(priority: .utility) { [weak self] in
                ArchiveAngelPlanStore.removeEntryFolder(snapshot, entry: entry)
                do { try await Self.savePlanOffMain(snapshot, generation: generation, injecting: fault) } catch {
                    appLog.write("Archive Angel: could not save the skip of \(entry.filename) — \(error.localizedDescription)")
                }
                await MainActor.run {
                    _ = self?.model?.forgetArchiveAngelCompanions(of: [entry], in: snapshot, reason: "skipped by you", at: now)
                }
            }
        }
        return true
    }

    /// A row parked for buffer space reads "waiting", never "failed".
    private static func skipNoteMaker(for plan: ArchiveAngelPlan, id: UUID)
    -> (ArchiveAngelPlan.EntryStatus, Date) -> String {
        let wasWaiting = plan.entries.first(where: { $0.id == id })?.isBufferShort == true
        return { was, when in
            if wasWaiting {
                return Self.skipNote(was: .pending, at: when)
                    .replacingOccurrences(of: "while it was pending", with: "while it was waiting for buffer space")
            }
            return Self.skipNote(was: was, at: when)
        }
    }

    /// Skip after the job finished or was cancelled (#11): the batch on
    /// disk is the truth now — it may have been promoted or cleared from
    /// the Archive tab since — so it is reloaded, the row must still be
    /// waiting for buffer space there, and the batch must be `.ready` and
    /// not in another job's hands. The transition, the save and the
    /// ledger line all still happen; there is no sub-job to cancel and no
    /// folder to reclaim (a waiting row never wrote one).
    private func skipAfterFinish(entryID id: UUID, now: Date) -> Bool {
        let filename = plan.entries.first(where: { $0.id == id })?.filename ?? id.uuidString
        guard !ArchiveAngelLiveBatches.isLive(plan.batchDir) else {
            note("Archive Angel: can't skip \(filename) — a job in this app is working on the batch"); return false
        }
        var fresh: ArchiveAngelPlan
        do { fresh = try ArchiveAngelPlanStore.load(batchDir: plan.batchDir) } catch {
            note("Archive Angel: can't skip \(filename) — the batch's plan.json can't be read (\(error.localizedDescription))")
            return false
        }
        guard fresh.status == .ready else {
            note("Archive Angel: can't skip \(filename) — the batch is \(fresh.status.rawValue) now, not open for decisions")
            return false
        }
        guard let current = fresh.entries.first(where: { $0.id == id }), current.isBufferShort else {
            note("Archive Angel: can't skip \(filename) — the job is over and the row is not waiting for buffer space; decide it in the review")
            return false
        }
        guard fresh.skipEntry(id: id, now: now, note: Self.skipNoteMaker(for: fresh, id: id)) != nil else { return false }
        plan = fresh   // the published copy follows the disk
        note("Archive Angel: you skipped \(filename) — out of this batch (it was waiting for buffer space); "
             + "nothing was written to the catalog record; the Angel remembers the pass (ledger) and "
             + "will rank it lower next time")
        model?.ledgerAngelAttention(.angelSkipped, recordIDs: [id], batchID: fresh.batchID, reason: "skip", at: now)
        let generation = nextSaveGeneration()
        let snapshot = fresh
        let fault = ArchiveAngelPlanWriter.injectedFailure   // test seam, read on the tree (nil in production)
        cleanupTask = TaskTreeScope.detached(priority: .utility) {
            do { try await Self.savePlanOffMain(snapshot, generation: generation, injecting: fault) } catch {
                appLog.write("Archive Angel: could not save the skip of \(filename) — \(error.localizedDescription)")
            }
        }
        return true
    }

    nonisolated static func skipNote(was: ArchiveAngelPlan.EntryStatus, at when: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        let where_ = was == .ready ? "after it was prepared" : "while it was \(was.rawValue)"
        return "Skipped by you at \(f.string(from: when)) \(where_) — not in this batch"
    }

    /// True once the user has skipped the entry the loop is working on.
    private func wasSkipped(_ idx: Int) -> Bool {
        plan.entries.indices.contains(idx) && plan.entries[idx].status == .skipped
    }

    private let skipStepNote = "You skipped this file — this step was stopped"

    // MARK: Run

    private func run() async {
        guard let model else { finish(failed: "Catalog went away."); return }
        // Live for the whole run, whatever the exit (audit #4): the hour
        // rule must never settle or delete a batch this app is working on.
        let liveDir = plan.batchDir
        ArchiveAngelLiveBatches.begin(liveDir)
        defer { ArchiveAngelLiveBatches.end(liveDir) }
        settleStrandedPromotions(model: model)

        // ── Stage 1a: pick from FRESH evidence (phase 2 sweep) or walk.
        let policy = model.duplicateKeeperPolicy()
        note("Archive Angel: want \(requestedCount), lossless \(makeLossless ? "on" : "off"), buffer \(plan.batchDir)")
        // Rows already in another batch (preparing / ready / promoting) are
        // not picked again — a second "10" brings the NEXT ten.
        let root = bufferRoot
        let inFlight = await Task.detached(priority: .utility) {
            ArchiveAngelPlanStore.inFlightRecordIDs(bufferRoot: root)
        }.value
        if !inFlight.isEmpty { note("Archive Angel: \(inFlight.count) record(s) already in a prepared batch — skipping them") }
        guard let first = await pick(keeper: policy, inFlight: inFlight, forceWalk: false) else {
            finishCancelled(); return
        }
        // ── Stage 1a′ (rules v17, DECISIONS 2026-11-30): the picks' issues,
        // checked with the ONE engine before they are presented.
        guard case let (selection, consideredCount)? = await withCheckedIssues(first, keeper: policy, inFlight: inFlight) else {
            finishCancelled(); return
        }
        plan.consideredCount = consideredCount
        plan.rejected = Dictionary(uniqueKeysWithValues: selection.rejected.map { ($0.key.rawValue, $0.value) })
        plan.overflow = selection.overflow

        // ── Plan entries.
        var entries: [ArchiveAngelPlan.Entry] = []
        // Rick's hand-entered facts ride the promote (S4 fix): a row with no
        // date / place of its own inherits the best one another copy of the
        // same recording carries — found here so Review shows it and where
        // it came from. ONE family index per batch (O(n) once).
        // Whole-file digests lend only while a stat confirms they still
        // describe the files (codex #1659) — donors AND targets, off-main.
        let discovery = ArchiveAngelCopyFamily.Index(catalog: model)
        let fresh = await ArchiveAngelFixityCheck.verify(
            targets: selection.picks.compactMap { model.record(forID: $0.candidate.id) },
            index: discovery, catalog: model)
        let familyIndex = ArchiveAngelCopyFamily.Index(catalog: model)   // the catalog as it is after the hop
        for pick in selection.picks {
            guard let rec = model.record(forID: pick.candidate.id) else { continue }
            var facts = ArchivePathResolver.facts(for: rec)
            let relatives = ArchiveAngelFamilyFacts.relatives(of: rec, index: familyIndex, catalog: model, fresh: fresh)
            let inherited = ArchiveAngelFamilyFacts.inherited(for: rec, relatives: relatives)
            if let d = inherited.date, let hint = ArchiveAngelPromoter.dateHint(from: d.value) {
                facts.dateHint = hint
                facts.dateIsLowConfidence = false
            }
            let people = rec.confirmedByUserPeople.map(\.name) + rec.detectedPeople
            var entry = ArchiveAngelPlan.Entry(
                id: rec.id,
                sourcePath: rec.fullPath,
                filename: rec.filename,
                sizeBytes: rec.sizeBytes,
                sourceContentHash: rec.contentHash,
                sourceModifiedAt: rec.dateModifiedRaw,
                durationSeconds: rec.durationSeconds,
                score: pick.score,
                evidence: pick.evidence,
                proposedName: ArchiveAngelNaming.proposedName(facts: facts, people: people, tags: rec.tags),
                proposedDate: inherited.date?.value
                    ?? ArchiveAngelNaming.proposedDate(fromFilenamePrefix: facts.dateHint.filenamePrefix))
            entry.inheritedDate = inherited.date
            entry.proposedDateSource = inherited.date != nil ? .fromCopy
                : (entry.proposedDate == nil ? nil : .machine)
            entry.inheritedPlace = inherited.place
            entry.inheritedAttestationKinds = inherited.attestationKinds
            entry.similarDate = inherited.similarDate
            let line = ArchiveAngelFamilyFacts.reviewLine(entry)
            if !line.isEmpty { note("Archive Angel: \(rec.filename) — \(line)") }
            entries.append(entry)
        }
        plan.entries = entries
        plan.startedAt = Date()
        // Phase 1 attention memory: every row shown is a ledger line; a
        // later batch ranks it lower and reserves slots for files never shown.
        model.ledgerAngelAttention(.angelProposed, recordIDs: entries.map(\.id), batchID: plan.batchID,
                                   scores: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.score) }))
        for (n, pick) in selection.picks.enumerated() {
            let why = pick.evidence.prefix(3).map(\.line).joined(separator: " · ")
            note("Archive Angel pick \(n + 1)/\(entries.count) [\(pick.score)] \(pick.candidate.filename) — \(why)")
        }
        let walkLine = "Archive Angel: considered \(consideredCount), \(entries.count) picked, "
            + "\(selection.rejectedTotal) rejected, \(selection.overflow) more would qualify"
        note(walkLine)   // every job line through note(): all four logs (audit P2)

        if entries.isEmpty {
            plan.status = .ready
            plan.finishedAt = Date()
            _ = await savePlan()
            finish(success: "Nothing to recommend — " + topRejections(selection.rejected))
            return
        }
        guard await savePlan() else { return }

        await prepareEntries(model: model)
        // The setting is read here, when the proof stage is about to start.
        await endBatch(provingBalancedCopies: provesBalancedCopiesOverride ?? model.archiveAngel.proveBalancedCopies)
    }

    /// One pick: an explicit selection, fresh evidence (unless `forceWalk`),
    /// or the walk. nil = stopped. Split out of run() so Stage 1a′ can choose
    /// again once the picks' issues are known (rules v17).
    struct Picked {
        var selection: ArchiveAngelSelection
        var considered: Int
        /// From the sweep's evidence: each pick projected alone, so its
        /// cleaner copy (a whole-set question) is the sweep's answer.
        var fromEvidence: Bool
    }

    func pick(keeper: DuplicateKeeperPolicy, inFlight: Set<UUID>, forceWalk: Bool) async -> Picked? {
        guard let model else { return nil }
        let policy = keeper
        let issues = center?.issueRuns
        let selection: ArchiveAngelSelection
        let consideredCount: Int
        var fromEvidencePath = false
        // QA on S3: a record purged, set aside, superseded or already
        // promoted since the evidence was written is never projected.
        let live = { (id: UUID) -> VideoRecord? in
            guard let r = model.record(forID: id), model.isRecommendableNow(r) else { return nil }
            return r
        }
        if let ids = explicitRecordIDs {
            selection = Self.explicitSelection(
                ids: ids, inFlight: inFlight, policy: self.policy,
                project: { id in live(id).map { ArchiveAngelCandidate.project($0, model: model, policy: policy, issues: issues) } })
            consideredCount = ids.count
            note("Archive Angel: preparing \(selection.picks.count) of \(ids.count) selected record(s)")
        } else if !forceWalk, let fromEvidence = Self.selectFromEvidence(
            store: model.archiveAngel.store, count: requestedCount, now: Date(), policy: self.policy, excluding: inFlight,
            attentionChangedAt: model.archiveAngel.attention.lastEventAt,
            attentionRevision: model.archiveAngel.attention.revision,
            catalogRevision: model.archiveAngel.catalogRevision, launchToken: model.archiveAngel.launchToken,
            birthdays: model.archiveAngel.familyBirthdays,
            project: { id in live(id).map { ArchiveAngelCandidate.project($0, model: model, policy: policy, issues: issues) } }) {
            selection = fromEvidence.selection
            consideredCount = model.archiveAngel.store.consideredCount
            let age = max(0, Int(Date().timeIntervalSince(fromEvidence.computedAt) / 60))
            note("Archive Angel: picked from evidence computed \(age) min ago")
            fromEvidencePath = true
        } else {
            // The walk (main actor, in the job's task — never a view body).
            let active = pfActiveRecords(model.records)
            note("Archive Angel: assessing \(active.count) records")
            var candidates: [ArchiveAngelCandidate] = []
            candidates.reserveCapacity(active.count)
            for (i, r) in active.enumerated() {
                candidates.append(ArchiveAngelCandidate.project(r, model: model, policy: policy, issues: issues))
                // O(records) on the main actor: yield every 500 so the UI keeps
                // painting on an 18k-record catalog (no beachball, GH #104 class).
                if i % 500 == 499 {
                    subtitleText = "Considering \(i + 1) of \(active.count) records…"
                    await Task.yield()
                    if stopRequested { return nil }
                }
            }
            if stopRequested { return nil }
            ArchiveAngelScorer.markDerivatives(&candidates, policy: self.policy)   // T10 H3: same rule as the sweep
            // Rules v12 pass the walk never ran (codex C1 / QA MAJOR-3,
            // 2026-09-26): a Likely footage sibling of an archived original
            // is covered here exactly as in the sweep — and the coverage
            // pre-pass below counts it as archived backlog, so the
            // "Fills a gap" line agrees between the two paths.
            ArchiveAngelScorer.markArchivedFootage(&candidates, archivedGroups: model.archivedFootageGroupIDs(active))
            ArchiveAngelScorer.markCleanerCopies(&candidates, policy: self.policy)   // rules v17: same pass as the sweep
            ArchiveAngelScorer.applyFamilyAttention(&candidates, weights: weights)   // Phase 1: same rule as the sweep
            if self.policy.coverage.isActive {   // rules v13: the same pre-pass as the sweep; off = rules v12, no cost
                let backlog = ArchiveAngelEvent.applyCoverage(&candidates, policy: self.policy,
                                                              birthdays: model.archiveAngel.familyBirthdays)
                note("Archive Angel: " + ArchiveAngelEvent.summaryLine(backlog))
            }

            // Spotlight play history for the eligible ones only, off-main.
            let rules = self.policy
            let eligiblePaths = candidates.filter { ArchiveAngelScorer.hardFloor($0, policy: rules) == nil }.map(\.fullPath)
            subtitleText = "Reading play history for \(eligiblePaths.count) eligible files…"
            let readings = await Self.readPlayHistoryOffMain(paths: eligiblePaths)
            for i in candidates.indices {
                if let r = readings[candidates[i].fullPath] {
                    candidates[i].useCount = r.useCount
                    candidates[i].lastUsed = r.lastUsed
                }
            }
            if stopRequested { return nil }
            let skipped = candidates.filter { inFlight.contains($0.id) }.count
            var walked = ArchiveAngelScorer.select(candidates.filter { !inFlight.contains($0.id) }, count: requestedCount,
                                                   policy: rules, byClass: true)
            if skipped > 0 { walked.rejected[.inAnotherBatch, default: 0] += skipped }
            selection = walked
            consideredCount = candidates.count
        }
        return Picked(selection: selection, considered: consideredCount, fromEvidence: fromEvidencePath)
    }

    /// The batch's ending, once the preparation loop has returned: the
    /// report-only proof stage (Stage 1c), then "N ready to review". A failed
    /// plan save ends it with its reason (never "N ready"); a Stop settles
    /// it — every row prepared before the Stop stays reviewable.
    private func endBatch(provingBalancedCopies proving: Bool) async {
        if planSaveFailed { return }   // failed with its reason; never "N ready"
        if stopRequested { _ = await savePlan(); finishCancelled(); return }

        // ── Stage 1c: REPORT ONLY — prove the balanced copies this batch made.
        // Every row is already prepared and saved; a Stop here keeps them all.
        await proveBalancedCopies(enabled: proving)
        if planSaveFailed { return }
        if stopRequested { _ = await savePlan(); finishCancelled(); return }

        plan.status = .ready
        plan.finishedAt = Date()
        let ready = plan.readyCount
        // "7 ready to review · 3 skipped · 412 rejected · 18 more would
        // qualify" — the skips are the user's own, counted apart from
        // rejections and never folded into failures. Noted BEFORE the
        // final save so plan.json carries its own summary (codex #1572).
        let summary = "\(ready) ready to review\(plan.skippedClause)\(plan.bufferShortClause) · \(plan.rejectedTotal) rejected · \(plan.overflow) more would qualify"
        note("Archive Angel: " + summary)
        _ = await savePlan()
        finish(success: summary)
    }

    /// Stage 1b: preparation, one entry at a time. Split out of run() so
    /// each stage stays readable (and under the lint bar); it stops on a
    /// stop request or a failed plan save, and run() decides the ending.
    private func prepareEntries(model: VideoScanModel) async {
        isIndeterminateValue = false
        let total = plan.entries.count
        for idx in plan.entries.indices {
            if stopRequested || planSaveFailed { break }
            // Only unsettled rows are prepared: a resumed batch's `.ready`
            // rows, and any row the user skipped before the loop reached
            // it, are passed over.
            switch plan.entries[idx].loopAction {
            case .passOver: continue            // resumed-ready, promoted, failed
            case .reclaimBuffer:                // skipped before the loop arrived
                _ = await settleSkip(idx, total: total)
                continue
            case .prepare: break                // `break` leaves the switch, not the for
            }
            let entry = plan.entries[idx]

            // Free-space precheck (design §5), per FILE (2026-09-19): one
            // file too big for the buffer used to `break` the whole batch
            // silently. It is left for a later batch with the numbers on
            // its row, and the loop tries the next — smaller files fit.
            let need = ArchiveAngelPlan.bufferNeed(sizeBytes: entry.sizeBytes, lossless: makeLossless)
            let free = await Self.freeBytesOffMain(at: bufferRoot)
            if let short = ArchiveAngelPlan.bufferShortNote(need: need, free: free) {
                // A skip that landed during the probe wins: the user's
                // decision is never overwritten by a verdict.
                if await settleSkip(idx, total: total) { continue }
                plan.entries[idx].status = .failed
                plan.entries[idx].failure = short
                let line = "Archive Angel [\(idx + 1)/\(total)] \(entry.filename) — " + short
                note(line)
                _ = await savePlan()
                continue
            }

            let sourceExists = await Self.fileExistsOffMain(entry.sourcePath)
            // A skip that landed during the two probes above wins: a user's
            // decision is never overwritten by a failure verdict.
            if await settleSkip(idx, total: total) { continue }
            let rec = model.record(forID: entry.id)
            if let reason = Self.unpreparableReason(recordPresent: rec != nil, sourceExists: sourceExists,
                                                    sourcePath: entry.sourcePath) {
                // Named and logged (audit P2): this used to fail silently,
                // and said "missing" for a record that had been removed.
                plan.entries[idx].status = .failed
                plan.entries[idx].failure = reason
                note("Archive Angel [\(idx + 1)/\(total)] \(entry.filename) — not prepared: \(reason)")
                _ = await savePlan()
                continue
            }
            guard let rec else { continue }
            plan.entries[idx].status = .preparing
            preparingEntryID = entry.id
            _ = await savePlan()
            note("Archive Angel [\(idx + 1)/\(total)] \(entry.filename) — preparing (\(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file)), score \(entry.score))")

            let entryDir = URL(fileURLWithPath: plan.batchDir).appendingPathComponent(entry.id.uuidString, isDirectory: true)
            await Self.ensureDirectoryOffMain(entryDir)
            // The user may have pressed Skip during those two hops.
            if await settleSkip(idx, total: total) { continue }

            await prepare(index: idx, record: rec, entryDir: entryDir, position: idx + 1, total: total)
            preparingEntryID = nil
            // Skipped while preparing: clean up its partial companions and
            // go on. The batch is NOT cancelled — `stopRequested` is false.
            if await settleSkip(idx, total: total) { continue }
            if stopRequested { break }

            // Never a false green (2026-09-19): "ready" only when every step
            // ran to a verdict. A preparation that returned early — its
            // operations center gone, or any future early exit — used to
            // leave four pending steps under a "ready" row.
            if let unfinished = Self.unfinishedStepReason(plan.entries[idx]) {
                plan.entries[idx].status = .failed
                plan.entries[idx].failure = unfinished
                note("Archive Angel [\(idx + 1)/\(total)] \(entry.filename) — not ready: \(unfinished)")
                _ = await savePlan()
                continue
            }
            plan.entries[idx].status = .ready
            let made = plan.entries[idx].companionsMade.map { $0.kind.label.lowercased() }
            note("Archive Angel [\(idx + 1)/\(total)] \(entry.filename) — ready to review"
                 + (made.isEmpty ? " (original only)" : " with " + made.joined(separator: ", ")))
            fractionValue = Double(idx + 1) / Double(total)
            _ = await savePlan()
        }
    }

    /// A promote a quit left `.promoting` must not reserve its rows from
    /// this batch (audit #3).
    private func settleStrandedPromotions(model: VideoScanModel) {
        for line in ArchiveAngelPromoter.settleStrandedPromotions(bufferRoot: bufferRoot, model: model) { note(line) }
    }

    /// The loop's half of a skip: the row is already `.skipped` in the plan
    /// (the button did that), so here we only reclaim the buffer and save.
    /// Returns true when the caller should move to the next entry.
    private func settleSkip(_ idx: Int, total: Int) async -> Bool {
        guard wasSkipped(idx) else { return false }
        preparingEntryID = nil
        let entry = plan.entries[idx]
        await Self.removeEntryFolderOffMain(plan, entry: entry)
        model?.forgetArchiveAngelCompanions(of: [entry], in: plan, reason: "skipped by you")
        fractionValue = Double(idx + 1) / Double(total)
        note("Archive Angel [\(idx + 1)/\(total)] \(entry.filename) — skipped by you; "
             + "its partial companions were removed from the buffer, the batch continues")
        _ = await savePlan()
        return true
    }

    // MARK: Stage 1c — the balanced-copy proof, REPORT ONLY (2026-11-18)
    //
    // Runs after EVERY row is prepared, so it never delays another file's
    // preparation, and a row is already `.ready` and saved before its copy is
    // read: a proof that fails, throws or is stopped cannot fail the row.
    // The proof reads both files and writes nothing; this stage writes only
    // the row's `balancedCopyProof` note and the engine's two log lines.
    // Nothing that decides (readiness, Promote, holds, gates, Trash) reads it.

    private func proveBalancedCopies(enabled: Bool) async {
        let work = ArchiveAngelBalancedProof.work(in: plan)
        guard !work.isEmpty else { return }
        guard enabled else {
            note(ArchiveAngelBalancedProof.offLine(count: work.count))
            return
        }
        isIndeterminateValue = true   // the engine reports no progress of its own
        defer { isIndeterminateValue = false; preparingEntryID = nil }
        for (n, item) in work.enumerated() {
            if stopRequested || planSaveFailed { break }
            // A row skipped since the list was made is not proven.
            guard let idx = plan.entries.firstIndex(where: { $0.id == item.id }),
                  plan.entries[idx].status == .ready else { continue }
            subtitleText = ArchiveAngelBalancedProof.progressLine(position: n + 1, of: work.count, filename: item.filename)
            // Held like a row being prepared: a Skip of it stops the proof and
            // leaves the clean-up to `settleSkip` below, after the reads end.
            preparingEntryID = item.id
            note(BalancedCopyProof.startLine(original: item.pair.original, balanced: item.pair.balanced))
            let outcome = await runProof(item.pair)
            preparingEntryID = nil
            note(BalancedCopyProof.logLine(original: item.pair.original, balanced: item.pair.balanced, outcome: outcome))
            if await settleSkip(idx, total: plan.entries.count) { continue }
            plan.entries[idx].balancedCopyProof = ArchiveAngelBalancedProof.note(for: outcome)
            _ = await savePlan()
        }
    }

    /// One proof in its own task, so a Skip can stop it alone; a Stop of the
    /// job stops it too (`cancel()`, and the handler for a cancelled job task).
    private func runProof(_ pair: ArchiveAngelBalancedProof.Pair) async -> BalancedCopyProof.Outcome {
        let prover = balancedCopyProver
        // `Task {}` inherits the main actor; `outcome(of:by:)` is @concurrent,
        // so the reads run off it (≈ posting to a worker pool and joining).
        let proof = Task { await ArchiveAngelBalancedProof.outcome(of: pair, by: prover) }
        proofTask = proof
        defer { proofTask = nil }
        if stopRequested { proof.cancel() }
        return await withTaskCancellationHandler { await proof.value } onCancel: { proof.cancel() }
    }

    // MARK: Preparation of one entry

    /// The job's two concrete collaborators, as `prepare` holds them for
    /// one file's whole run (strong, unwrapped once from the job's weak
    /// references) and hands them to each step. Named once here rather
    /// than spelled out in every step's signature (≈ a `std::pair` of
    /// references passed by value).
    typealias PrepareTools = (model: VideoScanModel, center: MediaFileOperationsCenter)

    /// One file's four steps, each saved before the next and each a place a
    /// Stop or a Skip of this row ends the file: verify audio → balanced
    /// audio (only on a fixable problem) → access copy (always; from the
    /// balanced companion when there is one) → lossless copy (only when
    /// enabled and the format is at risk).
    private func prepare(index idx: Int, record rec: VideoRecord, entryDir: URL, position: Int, total: Int) async {
        guard let model, let center else {
            note("Archive Angel [\(position)/\(total)] \(rec.filename) — cannot prepare: the operations center or catalog went away")
            return
        }
        let stem = (rec.filename as NSString).deletingPathExtension
        let tools: PrepareTools = (model, center)
        func progress(_ step: String, _ n: Int) {
            stepStartedAt = Date()   // every step's clock starts with its progress line
            subtitleText = "\(position) of \(total) — \(rec.filename): \(step)"
            fractionValue = (Double(position - 1) + Double(n) / 4.0) / Double(total)
        }

        // a. Verify audio
        progress("verifying audio", 0)
        let diagnosis = await verifyAudioStep(idx, rec, tools)
        _ = await savePlan()
        if stopRequested || wasSkipped(idx) { return }

        // b. Balanced audio — only on a fixable problem, and never twice:
        // an original already balanced reuses its catalogued `_balanced`
        // copy (S4 fix — the retired Helper's 2026-08-19 rule).
        progress("balancing audio", 1)
        let balancedRecord = await balancedAudioStep(idx, rec, diagnosis: diagnosis, entryDir: entryDir, stem: stem,
                                                     tools)
        _ = await savePlan()
        if stopRequested || wasSkipped(idx) { return }

        // c. Access copy — always; from the balanced companion when there is one.
        progress("access copy", 2)
        let accessSource = balancedRecord ?? rec
        let accessOut = entryDir.appendingPathComponent("\(stem).vs.archive.mov")
        await Self.removeIfPresentOffMain(accessOut)
        await runTranscode(index: idx, kind: .accessCopy, record: accessSource, preset: .archival,
                           outputURL: accessOut, tools: tools,
                           doneNote: balancedRecord == nil ? "HEVC access copy" : "HEVC access copy (from balanced audio)")
        _ = await savePlan()
        if stopRequested || wasSkipped(idx) { return }

        // d. Lossless — only when enabled AND the format is at risk.
        progress("lossless copy", 3)
        await losslessCopyStep(idx, rec, entryDir: entryDir, stem: stem, tools)
        _ = await savePlan()
    }

    /// Step a: the file's sound checked — or why not. Returns the
    /// diagnosis the balance step decides on (nil = none in hand).
    private func verifyAudioStep(_ idx: Int, _ rec: VideoRecord, _ tools: PrepareTools) async -> AudioVerifyDiagnosis? {
        let (model, center) = tools
        if rec.streamType == .videoOnly {
            step(idx, .verifyAudio, .skipped, note: "No audio track")
            return nil
        }
        // The standing is the reading the row routed by (ArchiveReadiness):
        // a stored verdict that does not describe this record is not
        // "already verified" (Codex #302).
        if let cached = ArchiveAngelAudioOutcome.reusableDiagnosis(
            storedStatus: rec.audioVerifyStatus, cached: center.verifyDiagnosis(forRecordID: rec.id),
            standing: ArchiveReadiness.assess(record: rec).sound) {
            // Only with the diagnosis in hand (audit #6): it lives in an
            // in-memory cache, so after a restart it is gone and the file
            // is verified again below rather than assumed fine.
            step(idx, .verifyAudio, .skipped, note: "Already verified: \(rec.audioVerifyStatus)")
            return cached
        }
        if let waited = await waitForRunningVerify(of: rec, index: idx, center: center) {
            // QA 2026-09-25 MAJOR-1: an Angel Check (or Rick) was already
            // verifying this file. Its verdict is ours; starting a second
            // one would be refused as a duplicate, and without a diagnosis
            // the balance step used to be skipped and the access copy cut
            // from unbalanced sound.
            switch waited {
            case .diagnosis(let d):
                step(idx, .verifyAudio, .done,
                     note: ArchiveAngelAudioOutcome.from(d).headline + " (waited for the sound check in progress)")
                return d
            case .stopped:
                step(idx, .verifyAudio, .skipped,
                     note: wasSkipped(idx) ? skipStepNote : "Stopped while waiting for the sound check in progress")
                return nil
            }
        }
        guard let vj = center.startVerifyAudio(record: rec, model: model) else {
            step(idx, .verifyAudio, .skipped, note: "A verify job for this file is already running")
            return nil
        }
        currentSubJob = vj
        await vj.task?.value
        currentSubJob = nil
        if wasSkipped(idx) {
            step(idx, .verifyAudio, .skipped, note: skipStepNote)
        } else if let d = vj.diagnosis {
            step(idx, .verifyAudio, .done, note: ArchiveAngelAudioOutcome.from(d).headline)
            return d
        } else if case .failed(let m) = vj.state {
            step(idx, .verifyAudio, .failed, note: m)
        } else {
            step(idx, .verifyAudio, .skipped, note: "Verify did not finish")
        }
        return nil
    }

    /// Step b: an existing linked `_balanced` copy is reused (a same-name
    /// one that is NOT linked is only nominated, never used); else, on a
    /// fixable problem, Balance Audio makes one into the entry folder.
    /// Returns the balanced record the access copy is cut from (nil = cut
    /// from the original).
    private func balancedAudioStep(_ idx: Int, _ rec: VideoRecord, diagnosis: AudioVerifyDiagnosis?, entryDir: URL,
                                   stem: String, _ tools: PrepareTools) async -> VideoRecord? {
        let found = await existingBalancedCopy(of: rec, catalog: tools.model)
        if let nominated = found.nomination {
            plan.entries[idx].balancedNomination = nominated.fullPath
            note("Archive Angel: \(rec.filename) — an existing balanced copy may exist: \(nominated.filename) — "
                 + "not used (no Balance Audio link to this original)")
        }
        if let existing = found.reuse {
            useExistingBalancedCopy(idx, rec, existing, catalog: tools.model)
            return existing
        }
        guard let d = diagnosis, let analysis = d.balanceAnalysis else {
            step(idx, .balanceAudio, .skipped,
                 note: Self.balanceSkipNote(hasDiagnosis: diagnosis != nil, videoOnly: rec.streamType == .videoOnly))
            return nil
        }
        // TODO(S4 finding 3, for Rick): "fixable" is decided here by
        // BalanceAudioFix.refusalReason(for: analysis) alone, while
        // ArchiveAngelAudioOutcome.from(_:) (the verify note above)
        // requires a channel-imbalance finding first. The two can
        // disagree on an analysis without that finding. Left as-is in
        // S4 (behaviour-preserving); pick one predicate later.
        if let reason = ArchiveAngelAudioOutcome.balanceSkipReason(for: analysis) {
            step(idx, .balanceAudio, .skipped, note: reason)
            return nil
        }
        return await runBalanceAudio(idx, rec, diagnosis: d, analysis: analysis, entryDir: entryDir, stem: stem,
                                     tools)
    }

    /// The reused balanced copy is the step's outcome — a companion to
    /// promote unless it is already in the Master Archive.
    private func useExistingBalancedCopy(_ idx: Int, _ rec: VideoRecord, _ existing: VideoRecord,
                                         catalog: any AngelCatalog) {
        note("Archive Angel: \(rec.filename) — using existing balanced copy \(existing.filename)")
        if catalog.isRecommendableNow(existing) {
            step(idx, .balanceAudio, .done, note: "Using existing balanced copy \(existing.filename)")
            if let i = plan.entries[idx].steps.firstIndex(where: { $0.kind == .balanceAudio }) {
                plan.entries[idx].steps[i].recordID = existing.id
                plan.entries[idx].steps[i].existingPath = existing.fullPath
            }
        } else {
            step(idx, .balanceAudio, .skipped,
                 note: "Using existing balanced copy \(existing.filename) (already in the Master Archive — not promoted again)")
        }
    }

    /// Balance Audio into `<stem>_balanced.<ext>` in the entry folder. The
    /// companion record (when the output landed and is catalogued) is
    /// returned and linked to the step; nil otherwise.
    private func runBalanceAudio(_ idx: Int, _ rec: VideoRecord, diagnosis d: AudioVerifyDiagnosis,
                                 analysis: AudioBalanceAnalysis, entryDir: URL, stem: String,
                                 _ tools: PrepareTools) async -> VideoRecord? {
        let (model, center) = tools
        let ext = BalanceAudioFix.balancedOutputURL(forSourcePath: rec.fullPath,
                                                    containerFormat: analysis.shape.containerFormat,
                                                    fileExists: { _ in false }).pathExtension
        let planned = entryDir.appendingPathComponent("\(stem)_balanced.\(ext)")
        await Self.removeIfPresentOffMain(planned)
        guard let bj = center.startBalanceAudio(record: rec, fromDiagnosis: d, model: model, plannedOutput: planned) else {
            step(idx, .balanceAudio, .skipped, note: "A balance job for this file is already running")
            return nil
        }
        currentSubJob = bj
        await bj.task?.value
        currentSubJob = nil
        if wasSkipped(idx) {
            step(idx, .balanceAudio, .skipped, note: skipStepNote)
        } else if case .finished = bj.state, let out = bj.publishedURL,
           await Self.fileSizeOffMain(out) > 0 {
            // O(1) (AngelCatalog.record(forPath:) — the indexed
            // lookup; was an O(records) `records.first` scan).
            let companion = (model as any AngelCatalog).record(forPath: out.path)
            step(idx, .balanceAudio, .done, note: "Audio balanced (\(analysis.classification.rawValue))",
                                  output: Self.relPath(out, in: plan.batchDir))
            if let i = plan.entries[idx].steps.firstIndex(where: { $0.kind == .balanceAudio }) {
                plan.entries[idx].steps[i].recordID = companion?.id
            }
            return companion
        } else if case .failed(let m) = bj.state {
            step(idx, .balanceAudio, .failed, note: "Balance failed: \(m)")
        } else {
            step(idx, .balanceAudio, .failed, note: "Balance did not finish")
        }
        return nil
    }

    /// Step d: an FFV1 preservation copy — only when lossless is on and the
    /// original's format is at risk.
    private func losslessCopyStep(_ idx: Int, _ rec: VideoRecord, entryDir: URL, stem: String,
                                  _ tools: PrepareTools) async {
        let readiness = ArchiveReadiness.assess(record: rec)
        if !makeLossless {
            step(idx, .losslessCopy, .skipped, note: "Lossless off (alpha default)")
        } else if case .atRisk = readiness.format {
            let out = entryDir.appendingPathComponent("\(stem).vs.preserve.mkv")
            await Self.removeIfPresentOffMain(out)
            await runTranscode(index: idx, kind: .losslessCopy, record: rec, preset: .preservation,
                               outputURL: out, tools: tools, doneNote: "FFV1 preservation copy")
        } else {
            let codec = rec.videoCodec.isEmpty ? "the" : rec.videoCodec
            step(idx, .losslessCopy, .skipped, note: "Lossless copy not needed — \(codec) original is the preservation master")
        }
    }

    enum RunningVerify { case diagnosis(AudioVerifyDiagnosis), stopped }

    /// A Verify Audio job already running for `rec` (an Angel Check, or
    /// Rick's own): wait for it — polling, so a Stop or a Skip of this row
    /// ends the wait at once — and hand back its diagnosis. It is NOT made
    /// `currentSubJob`: this job did not start it and must never cancel it.
    /// nil = none was running, or it ended without a diagnosis (the caller
    /// then verifies on its own).
    private func waitForRunningVerify(of rec: VideoRecord, index idx: Int,
                                      center: MediaFileOperationsCenter) async -> RunningVerify? {
        guard let running = center.activeVerifyAudioJob(forRecordID: rec.id) else { return nil }
        note("Archive Angel: \(rec.filename) — a sound check is already running; waiting for its verdict")
        while running.state.isActive {
            if stopRequested || wasSkipped(idx) { return .stopped }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if let d = running.diagnosis { return .diagnosis(d) }
        note("Archive Angel: \(rec.filename) — the running sound check ended without a verdict; checking it here")
        return nil
    }

    /// A Balance Audio output already catalogued for `rec` whose file is
    /// on disk: first one linked by `derivedFrom` (the Balance job's own
    /// provenance), else the conventional `<stem>_balanced.<ext|mov>` beside
    /// it if the catalog holds it. Never a file inside the Angel's buffer
    /// (another batch's companion can be reclaimed under us). nil = none.
    private func existingBalancedCopy(of rec: VideoRecord, catalog: any AngelCatalog) async
        -> (reuse: VideoRecord?, nomination: VideoRecord?) {
        let bufferPrefix = bufferRoot.standardizedFileURL.path + "/"
        // REUSE only with established provenance: the Balance Audio job's
        // own link (derivedFrom = this original, kind balanceAudio). codex
        // #1654 P1-3: a name + length match is a NOMINATION — shown in
        // Review, never used as the access-copy source or a companion.
        let linked = catalog.catalogedBalancedCopies(of: rec).sorted { $0.fullPath < $1.fullPath }
        for c in linked where !c.fullPath.hasPrefix(bufferPrefix) {
            if await Self.fileExistsOffMain(c.fullPath) { return (c, nil) }
        }
        let src = URL(fileURLWithPath: rec.fullPath)
        let stem = src.deletingPathExtension().lastPathComponent
        for ext in Array(Set([src.pathExtension.isEmpty ? "mov" : src.pathExtension, "mov"])).sorted() {
            let path = src.deletingLastPathComponent().appendingPathComponent("\(stem)_balanced.\(ext)").path
            if let r = catalog.record(forPath: path), r.id != rec.id, !r.isPurged, r.derivedFrom != rec.id,
               rec.durationSeconds > 0, r.durationSeconds > 0, abs(r.durationSeconds - rec.durationSeconds) <= 1,
               !r.fullPath.hasPrefix(bufferPrefix), await Self.fileExistsOffMain(r.fullPath) {
                return (nil, r)
            }
        }
        return (nil, nil)
    }

    private func runTranscode(index idx: Int, kind: ArchiveAngelPlan.StepKind, record: VideoRecord,
                              preset: TranscodePreset, outputURL: URL,
                              tools: PrepareTools, doneNote: String) async {
        let (model, center) = tools
        let startedAt = Date()
        note("Archive Angel [\(idx + 1)/\(plan.entries.count)] \(plan.entries[idx].filename) — "
             + "\(kind.label.lowercased()): starting \(preset.rawValue) → \(outputURL.lastPathComponent)")
        let tj = center.startTranscode(record: record, preset: preset, outputURL: outputURL, model: model)
        currentSubJob = tj
        await tj.task?.value
        currentSubJob = nil
        if wasSkipped(idx) {
            // The user skipped this file mid-transcode: record the step as
            // SKIPPED. A partial output is irrelevant — the whole entry
            // folder is about to be deleted.
            step(idx, kind, .skipped, note: skipStepNote)
            return
        }
        let outBytes = await Self.fileSizeOffMain(tj.outputURL)
        if case .finished = tj.state, outBytes > 0 {
            let companion = (model as any AngelCatalog).record(forPath: tj.outputURL.path)   // O(1), indexed
            step(idx, kind, .done, note: doneNote, output: Self.relPath(tj.outputURL, in: plan.batchDir),
                 startedAt: startedAt, outputBytes: outBytes)
            if let i = plan.entries[idx].steps.firstIndex(where: { $0.kind == kind }) {
                plan.entries[idx].steps[i].recordID = companion?.id
            }
        } else if case .failed(let m) = tj.state {
            step(idx, kind, .failed, note: "\(kind.label) failed: \(m) — original will still be promoted")
        } else if stopRequested {
            step(idx, kind, .failed, note: "\(kind.label) cancelled")
        } else {
            step(idx, kind, .failed, note: "\(kind.label) did not finish — original will still be promoted")
        }
    }

    // MARK: Logging (Rick 2026-09-09: "good logging around archival steps")
    //
    // Every step outcome goes to FOUR places: the app console (model.log),
    // the file log (appLog), OSLog category "archiveAngel", and plan.log so
    // the batch folder tells its own story. Format:
    //   Archive Angel [3/25] 1993_CapeCod.mov — access copy: done — HEVC access copy (41.2 s, 812 MB)

    /// The job's ONE log verb: the console (model), videoscan.log (appLog),
    /// the unified log, and the batch's own plan log — so a line is never in
    /// one place and missing from the others (the buffer-full stop of
    /// 2026-09-19 was only in catalog.log).
    func note(_ line: String) {
        model?.log(line)
        appLog.write(line)
        angelLog.info("\(line, privacy: .public)")
        plan.log.append(line)
    }

    private func step(_ idx: Int, _ kind: ArchiveAngelPlan.StepKind, _ state: ArchiveAngelPlan.StepState,
                      note text: String, output: String? = nil, startedAt: Date? = nil, outputBytes: Int64 = 0) {
        plan.entries[idx].set(kind, state, note: text, output: output)   // step-helper
        var extra: [String] = []
        if let started = startedAt ?? stepStartedAt {
            let seconds = Date().timeIntervalSince(started)
            if let i = plan.entries[idx].steps.firstIndex(where: { $0.kind == kind }) {
                plan.entries[idx].steps[i].seconds = seconds
            }
            extra.append(String(format: "%.1f s", seconds))
        }
        if outputBytes > 0 { extra.append(ByteCountFormatter.string(fromByteCount: outputBytes, countStyle: .file)) }
        let tail = extra.isEmpty ? "" : " (" + extra.joined(separator: ", ") + ")"
        note("Archive Angel [\(idx + 1)/\(plan.entries.count)] \(plan.entries[idx].filename) — "
             + "\(kind.label.lowercased()): \(state.rawValue) — \(text)\(tail)")
    }

    // MARK: Plan persistence

    /// Save the plan; on failure the job fails (a batch nobody can review
    /// is not a batch). Returns false when it failed.
    /// Why an entry whose preparation returned is NOT ready: a step that
    /// never reached a verdict. Nil when every step is done, skipped or
    /// failed (a failed companion still leaves the original promotable).
    nonisolated static func unfinishedStepReason(_ entry: ArchiveAngelPlan.Entry) -> String? {
        guard let step = entry.steps.first(where: { $0.state == .pending }) else { return nil }
        return "preparation stopped before \(ArchiveAngelStepPresentation.columnTitle(step.kind)) ran — nothing was checked or made after that; prepare it again in a later batch."
    }

    /// Why a picked file cannot be prepared at all, or nil when it can.
    nonisolated static func unpreparableReason(recordPresent: Bool, sourceExists: Bool, sourcePath: String) -> String? {
        if !recordPresent { return "its catalog record was removed after it was picked — nothing to prepare." }
        if !sourceExists {
            return "the source file isn't at \(sourcePath) any more (moved, renamed, or its drive disconnected) — cannot promote."
        }
        return nil
    }

    /// Why the balance step did not run, when there was nothing to balance
    /// or nothing to go on (audit #6, 2026-09-19): "Audio OK" only when a
    /// verify said so — a failed, unfinished or missing verify is never
    /// reported as a clean bill of health.
    nonisolated static func balanceSkipNote(hasDiagnosis: Bool, videoOnly: Bool) -> String {
        if videoOnly { return "No audio track" }
        return hasDiagnosis ? "Audio OK — nothing to fix"
            : "Not balanced — there's no audio check result for this file"
    }

    private func savePlan() async -> Bool {
        do {
            try await Self.savePlanOffMain(plan, generation: nextSaveGeneration(),
                                           injecting: ArchiveAngelPlanWriter.injectedFailure)
            return true
        } catch {
            // Audit #5: every later step used to ignore this, keep
            // transcoding, and end with finish(success:) over a stale
            // plan.json. The loop stops at the next file and success can
            // no longer overwrite the failure.
            planSaveFailed = true
            finish(failed: "Could not write plan.json in \(plan.batchDir): \(error.localizedDescription)")
            return false
        }
    }

    private func topRejections(_ rejected: [ArchiveAngelRejection: Int]) -> String {
        let top = rejected.sorted { $0.value > $1.value }.prefix(3)
        if top.isEmpty { return "no unarchived videos found" }
        return top.map { "\($0.value) \($0.key.rawValue.lowercased())" }.joined(separator: ", ")
    }

    private static func relPath(_ url: URL, in batchDir: String) -> String {
        let base = URL(fileURLWithPath: batchDir, isDirectory: true).standardizedFileURL.path + "/"
        let p = url.standardizedFileURL.path
        return p.hasPrefix(base) ? String(p.dropFirst(base.count)) : p
    }

    // MARK: Finish

    private func finish(success: String) {
        guard !planSaveFailed else { return }
        state = .finished(summary: success)
        subtitleText = success
        fractionValue = 1
        isIndeterminateValue = false
    }

    private func finish(failed: String) {
        if state.cancelWasRequested { finishCancelled(); return }
        state = .failed(message: failed)
        subtitleText = failed
        isIndeterminateValue = false
        angelLog.warning("archive angel failed: \(failed, privacy: .public)")
    }

    private func finishCancelled() {
        // GH #177: settle the batch so it is either reviewable (ready rows
        // kept, the rest marked failed) or gone (nothing prepared) — never a
        // `preparing` ghost that hides from the Archive tab and reserves
        // its rows from later batches.
        let unfinished = plan.entries.filter { $0.status.isUnsettled }
        let kept = plan.settleAfterInterruption(reason: "Cancelled before it was prepared")
        let settled = plan
        let generation = nextSaveGeneration()
        let root = bufferRoot   // the delete guard: only <root>/batch-… may go
        // The files below go; their catalog records go AFTER them, and
        // only for files confirmed gone (codex #1572; review 2026-09-20 #4).
        let fault = ArchiveAngelPlanWriter.injectedFailure   // test seam, read on the tree (nil in production)
        cleanupTask = TaskTreeScope.detached(priority: .utility) { [weak self] in
            do { try await Self.savePlanOffMain(settled, generation: generation, injecting: fault) } catch {
                appLog.write("Archive Angel: could not save the cancelled batch — \(error.localizedDescription)")
            }
            if kept { ArchiveAngelPlanStore.reclaimUnfinished(settled, unfinished: unfinished) }
            if !kept {
                do { try ArchiveAngelPlanStore.removeBatchFolder(settled, bufferRoot: root) } catch {
                    appLog.write("Archive Angel: could not remove the cancelled batch's folder — \(error.localizedDescription)")
                }
            }
            await MainActor.run {
                guard let model = self?.model else { return }
                if kept {
                    model.forgetArchiveAngelCompanions(of: unfinished, in: settled, reason: "cancelled before the row was prepared")
                } else {
                    model.forgetArchiveAngelCompanions(batchDir: settled.batchDir, reason: "cancelled — nothing was prepared, batch discarded")
                }
            }
        }
        state = .cancelled
        subtitleText = kept
            ? "Cancelled — \(plan.readyCount) prepared candidates stay reviewable"
            : "Cancelled — nothing was prepared; the batch was discarded"
        isIndeterminateValue = false
    }

    // MARK: Off-main hops
    //
    // `@concurrent`: a bare `nonisolated async` runs on the CALLER's actor
    // (the trap that has bitten this repo 3×).

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func readPlayHistoryOffMain(paths: [String]) async -> [String: ArchiveAngelPlayHistory.Reading] {
        var out: [String: ArchiveAngelPlayHistory.Reading] = [:]
        out.reserveCapacity(paths.count)
        for p in paths {
            if Task.isCancelled { break }
            let r = ArchiveAngelPlayHistory.reading(forPath: p)
            if r.useCount > 0 || r.lastUsed != nil { out[p] = r }
        }
        return out
    }

    /// `fault` is the plan writer's test seam, read by the caller ON its
    /// task tree and handed in — three of the four callers run this inside
    /// a detached task, which inherits no task-locals. Nil in production.
    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func savePlanOffMain(_ plan: ArchiveAngelPlan, generation: UInt64,
                                            injecting fault: ArchiveAngelPlanWriter.InjectedFailure?) async throws {
        try await ArchiveAngelPlanWriter.shared.write(plan, generation: generation, injecting: fault)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func freeBytesOffMain(at url: URL) async -> Int64 {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ArchiveAngelPlanStore.freeBytes(at: url)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func ensureDirectoryOffMain(_ url: URL) async {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func removeIfPresentOffMain(_ url: URL) async {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Delete one entry's companions from the buffer (skip / cleanup).
    /// Worst case it removes one entry folder — a handful of files, no
    /// recursion beyond it, nothing read into memory.
    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func removeEntryFolderOffMain(_ plan: ArchiveAngelPlan,
                                                     entry: ArchiveAngelPlan.Entry) async {
        ArchiveAngelPlanStore.removeEntryFolder(plan, entry: entry)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func fileExistsOffMain(_ path: String) async -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func fileSizeOffMain(_ url: URL) async -> Int64 {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }
}
