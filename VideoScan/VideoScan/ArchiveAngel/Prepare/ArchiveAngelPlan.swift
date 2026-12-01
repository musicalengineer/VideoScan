// ArchiveAngelPlan.swift
// Archive Angel — the batch plan (archive_angel_design.md, retired — git show f82bbd69^:docs/archive_angel_design.md §5–§6).
//
// `plan.json` in the batch folder is the SOURCE OF TRUTH for Stage 2: the
// candidates, their scores and why-lines, every preparation step's outcome
// and output path, and the user's edits (name, date, selected, notes). It is
// rewritten atomically after every step so a crash or quit mid-batch
// resumes where it stopped and a ready batch survives until reviewed.
//
// Originals are NEVER copied into the buffer — only companions are. The
// Promote job copies originals source → archive at approval time.

import Foundation
import os
import VideoScanCore

struct ArchiveAngelPlan: Codable, Sendable, Identifiable, Equatable {

    enum Status: String, Codable, Sendable {
        case preparing      // Stage 1 running (or interrupted — resumable)
        case ready          // Stage 1 done; waiting for review
        case promoting      // user pressed Promote; Promote job in flight
        case promoted       // done; report in `report`
        case discarded      // user discarded the batch
    }

    enum StepKind: String, Codable, Sendable, CaseIterable {
        case verifyAudio
        case balanceAudio
        case accessCopy
        case losslessCopy
        var label: String {
            switch self {
            case .verifyAudio: return "Verify audio"
            case .balanceAudio: return "Balanced audio"
            case .accessCopy: return "Access copy"
            case .losslessCopy: return "Lossless copy"
            }
        }
    }

    enum StepState: String, Codable, Sendable {
        case pending
        case done
        case skipped        // deliberately not needed — `note` says why
        case failed         // degrade, never block — `note` says why
    }

    struct StepOutcome: Codable, Sendable, Equatable, Identifiable {
        var kind: StepKind
        var state: StepState = .pending
        var note: String = ""
        /// Companion file in the buffer (relative to the batch folder).
        var outputRelPath: String?
        /// Catalog record of the companion (Transcode/Balance jobs catalog
        /// their outputs; Promote only accepts catalog record IDs).
        var recordID: UUID?
        /// Wall-clock seconds the step took (2026-09-19, the Angel testbed
        /// and journey audit). Additive: plans written before it decode nil.
        var seconds: Double?
        /// An EXISTING catalogued companion reused instead of made (S4 fix:
        /// an original already balanced gets its `_balanced` copy reused,
        /// never a second balance). Absolute path OUTSIDE the buffer — the
        /// buffer's reclaim and hygiene key on `outputRelPath` and never
        /// touch it. Additive: older plans decode nil.
        var existingPath: String?
        var id: StepKind { kind }
    }

    enum EntryStatus: String, Codable, Sendable {
        case pending
        case preparing
        case ready
        case promoted
        case failed
        /// The user pressed Skip on this row while the batch was preparing
        /// (Rick 2026-09-13: "just skip this file for this batch is fine").
        /// DISTINCT from `.failed` on purpose — "I decided against it" and
        /// "the transcode blew up" must never look alike in the plan, the
        /// icons or the summary. Scope: this batch only; nothing durable is
        /// written to the record, so a later batch may propose it again.
        case skipped

        /// Rows the preparation loop has not settled yet. A skipped row is
        /// settled — it keeps its status through an interruption.
        var isUnsettled: Bool { self == .pending || self == .preparing }

        /// A skip is only meaningful while the row is still on its way into
        /// the batch. Promoted / failed / already-skipped rows refuse it.
        var isSkippable: Bool { self == .pending || self == .preparing || self == .ready }
    }

    /// What the preparation loop does with a row when it reaches it.
    enum LoopAction: Equatable, Sendable {
        case prepare          // pending / preparing
        case passOver         // ready (resumed batch), promoted, failed
        case reclaimBuffer    // skipped — delete its companions, then go on
    }

    /// Whose proposed date a row carries.
    enum ProposedDateSource: String, Codable, Sendable, Equatable {
        case typed, fromCopy, machine
    }

    /// A hand-entered value and the copy it came from.
    struct InheritedFact: Codable, Sendable, Equatable {
        var value: String
        var confidence: String
        var fromRecordID: UUID
        var fromFilename: String
    }

    /// One field Promote stamped on one record, and what was there before.
    struct StampedFact: Codable, Sendable, Equatable {
        enum Field: String, Codable, Sendable { case date, place, attestations }
        var recordID: UUID
        var field: Field
        var previousValue: String?
        var previousConfidence: String?
        var writtenValue: String?
        var writtenConfidence: String?
        var previousAttestations: [BackupAttestation]?
        var writtenAttestations: [BackupAttestation]?
        /// Already restored in memory; waiting for the catalog save that
        /// makes the restore durable (codex #1659). Re-applied (compare-
        /// before-restore) by every settle until that save is acknowledged,
        /// then removed. Never "kept" as a landed fact.
        var awaitingSave: Bool?
    }

    struct Entry: Codable, Sendable, Identifiable, Equatable {
        /// Catalog record id of the ORIGINAL.
        var id: UUID
        var sourcePath: String
        var filename: String
        var sizeBytes: Int64
        /// Identity captured at preparation; Promote re-checks all three and
        /// refuses the row if the source changed underneath (codex #1239 g1).
        var sourceContentHash: String = ""
        var sourceModifiedAt: Date?
        var durationSeconds: Double
        var score: Int
        var evidence: [ArchiveAngelEvidence]
        /// Archive filename proposed by the naming rule; user-editable.
        var proposedName: String
        /// "YYYY", "YYYY-MM" or "YYYY-MM-DD"; nil = undated. User-editable;
        /// drives the decade/year folder at Promote time.
        var proposedDate: String?
        var selected: Bool = true
        /// True once the user typed an archive name in the sheet — a
        /// catalog rename then leaves `proposedName` alone. Optional so
        /// batches written before 2026-09-10 still decode (nil = false).
        var userEditedName: Bool?
        var userNotes: String = ""
        /// Hand-entered facts this row INHERITS from another copy of the
        /// same recording because it has none of its own (S4, 2026-09-23 —
        /// the retired Promote Helper's rule, ArchiveAngelFamilyStamp).
        /// Found at plan build so Review can say where each came from;
        /// stamped onto the record at Promote. Additive: older plans decode
        /// nil (nothing inherited).
        var inheritedDate: InheritedFact?
        var inheritedPlace: InheritedFact?
        /// Backup-attestation kinds ("cloud", "offsite", "drive") the
        /// family adds or updates on this row.
        var inheritedAttestationKinds: [String]?
        /// A date a SIMILAR copy carries (same duplicate group, no identity
        /// link) — shown in Review, never applied (QA on S4: duplicate
        /// detection is a heuristic). nil = none, or an identity date won.
        var similarDate: InheritedFact?
        /// What Promote wrote onto records from the family, with the values
        /// they replaced, so a promote that never lands is UNDONE (QA on
        /// S4). Cleared once settled. Persisted so an interrupted promote
        /// can still be undone at the next settle.
        var stampedFacts: [StampedFact]?
        /// A `<stem>_balanced` file that LOOKS like this original's balanced
        /// copy (same name stem and length) but carries no Balance Audio
        /// link to it — shown in Review, never used (codex #1654 P1-3).
        var balancedNomination: String?
        /// True once the person answered Review's "which date?" question
        /// about this row's copies (Rick 2026-09-27, PromoteDateChoice) —
        /// Use a copy's date, Enter a date…, or Promote undated. Additive:
        /// older plans decode nil (not answered yet).
        var dateFromCopiesAnswered: Bool?
        /// WHOSE `proposedDate` is (codex r1 #4): set where the value is set
        /// — the plan build (fromCopy / machine) and each Review answer
        /// (typed / fromCopy / machine) — and read as-is by the promoter;
        /// never inferred from equality with a machine date. Additive: nil
        /// (older plans) is treated as the machine's.
        var proposedDateSource: ProposedDateSource?
        var steps: [StepOutcome] = StepKind.allCases.map { StepOutcome(kind: $0) }
        var status: EntryStatus = .pending
        /// Archive relpath of the original after Promote (nil until then).
        var promotedRelPath: String?
        var failure: String?
        /// When the user pressed Skip (nil = never skipped). Optional so
        /// batches written before 2026-09-13 still decode — synthesized
        /// Codable does NOT fall back to a property's default value for a
        /// missing key (≈ a C++ struct with no default-member-init: the
        /// field would simply be garbage, so Swift refuses instead).
        var skippedAt: Date?
        /// Short human line for a skipped row ("Skipped by you at 14:32 —
        /// not in this batch"). Never rendered as a failure.
        var skipNote: String?
        /// When a ready row left UNCHECKED at Promote had its pass noted
        /// in the ledger (`angelSkipped`, reason "unchecked"). Set once
        /// per batch and row, so a retried Promote — three failed clicks
        /// with B still unchecked — is one decision, not three skips and
        /// a 90-day rest (codex 2026-09-20 #7). Optional: older batches
        /// decode with nil = never noted.
        var uncheckedNotedAt: Date?
        /// REPORT ONLY (2026-11-18): what the balanced-copy proof said about
        /// the balanced copy this batch made for the row. Decides NOTHING —
        /// readiness, Promote, the holds, the gates and every Trash offer
        /// never read it (ArchiveAngelBalancedProofSensorTests). Written only
        /// by ArchiveAngelJob's last stage. Additive: older plans decode nil.
        var balancedCopyProof: BalancedProofNote?
        /// "Archive anyway (I know this file)" for THIS row (DECISIONS
        /// 2026-11-30): its significant or broken issues were read and it is
        /// to be archived as it is. Carried into the promote plan's
        /// `acknowledgedFlawed`; the Promote job refuses a flawed file
        /// without it. Additive: older plans decode nil (not acknowledged).
        var archiveAnyway: Bool?

        var companionsMade: [StepOutcome] {
            steps.filter { $0.state == .done && ($0.outputRelPath != nil || $0.existingPath != nil) }
        }
        var isOriginalOnly: Bool { status == .ready && companionsMade.isEmpty }
        /// Left out of this batch for buffer space, not broken (2026-09-19).
        var isBufferShort: Bool {
            status == .failed && (failure ?? "").hasPrefix(ArchiveAngelPlan.bufferShortPrefix)
        }
        /// The ROW's skippability (Rick 2026-09-19: "can't I skip a file
        /// right off the bat?"): every status the state machine allows,
        /// plus a row waiting for buffer space — it is parked, not broken,
        /// and a decision against it needs no buffer at all.
        var isSkippable: Bool { status.isSkippable || isBufferShort }
        func step(_ kind: StepKind) -> StepOutcome { steps.first { $0.kind == kind } ?? StepOutcome(kind: kind) }
        /// The user's skip, recorded on the row. Clears `failure` — a skip
        /// is a decision, not a breakage — and leaves the step outcomes
        /// alone (the preparation loop marks the stopped step `.skipped`).
        mutating func markSkippedByUser(at when: Date = Date(), note: String) {
            status = .skipped
            skippedAt = when
            skipNote = note
            failure = nil
        }

        var loopAction: LoopAction {
            switch status {
            case .pending, .preparing: return .prepare
            case .skipped: return .reclaimBuffer
            case .ready, .promoted, .failed: return .passOver
            }
        }

        /// The original this file was exported from, by NAME ONLY
        /// (`something.vs.edit.mov` → "something"). Rick 2026-09-13 spotted
        /// a batch full of derivative exports: the scorer only rejects one
        /// when the original is IN the catalog, so these are exports whose
        /// original the catalog cannot see. Pure string work on the
        /// filename — no catalog lookup, no new plumbing.
        var derivativeOfStem: String? {
            ArchiveAngelNaming.derivativeBaseStem((filename as NSString).deletingPathExtension)
        }

        mutating func set(_ kind: StepKind, _ state: StepState, note: String = "", output: String? = nil) {
            if let i = steps.firstIndex(where: { $0.kind == kind }) {
                steps[i].state = state; steps[i].note = note; steps[i].outputRelPath = output
            } else {
                steps.append(StepOutcome(kind: kind, state: state, note: note, outputRelPath: output))
            }
        }
    }

    struct Report: Codable, Sendable, Equatable {
        var promotedOriginals = 0
        var accessCopies = 0
        var losslessCopies = 0
        var balancedAudio = 0
        var originalOnly: [String] = []
        var failed: [String] = []
        /// Rows the user skipped for this batch. Optional so reports written
        /// before 2026-09-13 still decode. Reported separately from `failed`
        /// — a skip is never a failure.
        var skippedByUser: [String]?
        var summary: String {
            var s = "\(promotedOriginals) promoted (\(promotedOriginals) originals, \(accessCopies) access "
                + "\(accessCopies == 1 ? "copy" : "copies"), \(losslessCopies) lossless, \(balancedAudio) balanced audio)"
            if !originalOnly.isEmpty { s += "; \(originalOnly.count) original-only: " + originalOnly.joined(separator: ", ") }
            if let skipped = skippedByUser, !skipped.isEmpty {
                s += "; \(skipped.count) skipped: " + skipped.joined(separator: ", ")
            }
            if !failed.isEmpty { s += "; \(failed.count) failed: " + failed.joined(separator: ", ") }
            return s
        }
    }

    var id: UUID
    var createdAt: Date
    /// Absolute path of the batch folder (buffer root / batch-<stamp>).
    var batchDir: String
    var requestedCount: Int
    var makeLossless: Bool
    var status: Status
    var entries: [Entry]
    /// Rejection reason (ArchiveAngelRejection.rawValue) → count.
    var rejected: [String: Int]
    var overflow: Int
    var consideredCount: Int
    var startedAt: Date?
    var finishedAt: Date?
    var report: Report?
    var log: [String] = []

    init(id: UUID = UUID(), createdAt: Date = Date(), batchDir: String, requestedCount: Int,
         makeLossless: Bool, entries: [Entry] = [], rejected: [String: Int] = [:],
         overflow: Int = 0, consideredCount: Int = 0) {
        self.id = id; self.createdAt = createdAt; self.batchDir = batchDir
        self.requestedCount = requestedCount; self.makeLossless = makeLossless
        self.status = .preparing; self.entries = entries; self.rejected = rejected
        self.overflow = overflow; self.consideredCount = consideredCount
    }

    static let planFilename = "plan.json"
    var planURL: URL { URL(fileURLWithPath: batchDir).appendingPathComponent(Self.planFilename) }
    /// The ledger's batch id for this batch — the folder name
    /// ("batch-2026-09-19T14-02-11"), stable across saves.
    var batchID: String { (batchDir as NSString).lastPathComponent }

    var selectedEntries: [Entry] { entries.filter { $0.selected && $0.status == .ready } }
    var readyCount: Int { entries.filter { $0.status == .ready }.count }
    /// Rows the user skipped for this batch — counted, kept and shown, so
    /// Rick can "look at them later" (2026-09-13).
    var skippedCount: Int { entries.filter { $0.status == .skipped }.count }
    var skippedEntries: [Entry] { entries.filter { $0.status == .skipped } }
    /// "· 3 skipped" for a status line, or "" when nothing was skipped.
    var skippedClause: String { skippedCount > 0 ? " · \(skippedCount) skipped" : "" }

    // MARK: Buffer space (Rick 2026-09-19: "archive angel does not advance
    // files … it just shows a list"). One 42 GB tape needing 125 GB stopped
    // the whole batch at "buffer full after 0 of 10" — silently, with nine
    // files that would have fit. A file that does not fit is now left for
    // a later batch, with the numbers, and the loop goes on.

    /// Buffer bytes a file needs before preparation starts: the original
    /// plus its companions (design §5 — ×3 with a lossless copy, else ×2).
    static func bufferNeed(sizeBytes: Int64, lossless: Bool) -> Int64 {
        sizeBytes * (lossless ? 3 : 2)
    }

    static let bufferShortPrefix = "Not prepared — needs "

    /// The row's reason when it does not fit, or nil when it does.
    static func bufferShortNote(need: Int64, free: Int64) -> String? {
        guard free < need else { return nil }
        let fmt = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return bufferShortPrefix + "\(fmt(need)) free in the buffer, \(fmt(free)) free. "
            + "Left for a later batch once there is room; nothing was written to the catalog."
    }

    /// Rows left out for buffer space (failed with the buffer-short reason).
    var bufferShortCount: Int {
        entries.filter(\.isBufferShort).count
    }
    /// "· 2 waiting for buffer space", or "".
    var bufferShortClause: String {
        bufferShortCount > 0 ? " · \(bufferShortCount) waiting for buffer space" : ""
    }

    /// GH #177 (Rick 2026-09-10 evening): three cancelled batches stayed
    /// `preparing` forever — invisible in the Archive tab (only `ready`
    /// batches are listed) yet their rows were reserved from later batches
    /// by `inFlightRecordIDs`. Settling a batch that will not continue:
    /// rows never prepared become `failed` with the reason; rows already
    /// prepared keep the batch alive as `ready` (they are reviewable);
    /// nothing prepared → `discarded`. Returns true when the batch stays.
    ///
    /// A `.skipped` row is already settled: the user decided, so a settle
    /// leaves it exactly as it is — never converted to failed or ready
    /// (2026-09-13). Only `pending`/`preparing` rows are unsettled.
    @discardableResult
    mutating func settleAfterInterruption(reason: String) -> Bool {
        for i in entries.indices where entries[i].status.isUnsettled {
            entries[i].status = .failed
            entries[i].failure = reason
        }
        if readyCount > 0 {
            status = .ready
            log.append("Settled after interruption: \(readyCount) ready"
                       + (skippedCount > 0 ? ", \(skippedCount) skipped by you" : "")
                       + ", the rest marked failed — \(reason)")
            return true
        }
        status = .discarded
        log.append("Discarded after interruption: nothing was prepared"
                   + (skippedCount > 0 ? " (\(skippedCount) skipped by you)" : "") + " — \(reason)")
        return false
    }
    /// THE SKIP TRANSITION (Rick 2026-09-13: "just skip this file for this
    /// batch is fine. skip."). Pure and total: marks the row `.skipped`
    /// with its note, or returns nil when the row is unknown or no longer
    /// skippable. The caller (`ArchiveAngelJob.skip`) owns the side effects
    /// — cancelling that row's sub-job, reclaiming its buffer folder,
    /// saving the plan.
    ///
    /// Scope: this batch only. Nothing is written to the catalog record,
    /// so a later batch may propose the same file again.
    mutating func skipEntry(id: UUID, now: Date = Date(),
                            note: (EntryStatus, Date) -> String) -> (index: Int, previous: EntryStatus)? {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let previous = entries[i].status
        guard entries[i].isSkippable else { return nil }
        entries[i].markSkippedByUser(at: now, note: note(previous, now))
        return (i, previous)
    }

    var rejectedTotal: Int { rejected.values.reduce(0, +) }
    var bytesToCopy: Int64 {
        selectedEntries.reduce(0) { $0 + $1.sizeBytes }
    }

    /// Batch folder name — sortable, filesystem-safe. Second resolution:
    /// two starts in the same minute used to land in ONE folder.
    static func batchFolderName(for date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return "batch-" + f.string(from: date)
    }
}

// MARK: - Store (atomic plan.json; list batches)

enum ArchiveAngelPlanStore {

    /// The running process's buffer root. The formula and the test-host
    /// isolation live in AngelEnvironment (S2); the app injects the root
    /// through the façade — this forwarder is for tests and tools.
    static var defaultBufferRoot: URL { AngelEnvironment.currentBufferRoot }

    nonisolated static var testHostBufferRoot: URL { AngelEnvironment.testHostBufferRoot }

    nonisolated static func save(_ plan: ArchiveAngelPlan) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        // A forced reboot is the operational reality of this app's worst bug;
        // the plan is not regenerable, so pay for the device flush.
        try AtomicFilePublish.write(try enc.encode(plan), to: plan.planURL,
                                    durability: .fullFsync)
    }

    /// `save`, logging a failure instead of swallowing it (audit P2 — Rick
    /// 2026-09-19: "tests and LOGGING … for any actions"). `context` says
    /// what the save was for. Returns whether it was written.
    @discardableResult
    nonisolated static func saveLogged(_ plan: ArchiveAngelPlan, context: String,
                                       log: (String) -> Void = { appLog.write($0) }) -> Bool {
        do {
            try save(plan)
            return true
        } catch {
            log("Archive Angel: could not save plan.json for \((plan.batchDir as NSString).lastPathComponent) "
                + "(\(context)) — \(error.localizedDescription)")
            return false
        }
    }

    nonisolated static func load(batchDir: String) throws -> ArchiveAngelPlan {
        let url = URL(fileURLWithPath: batchDir).appendingPathComponent(ArchiveAngelPlan.planFilename)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var plan = try dec.decode(ArchiveAngelPlan.self, from: Data(contentsOf: url))
        plan.batchDir = batchDir   // the folder may have been moved
        return plan
    }

    /// A batch folder path under `bufferRoot` that does not exist yet:
    /// the stamped name, or `-2`, `-3`… when a start lands on a taken name.
    nonisolated static func newBatchDir(bufferRoot: URL, now: Date = Date(),
                                        fileManager fm: FileManager = .default) -> String {
        let base = ArchiveAngelPlan.batchFolderName(for: now)
        var candidate = base
        var n = 2
        while fm.fileExists(atPath: bufferRoot.appendingPathComponent(candidate).path) {
            candidate = "\(base)-\(n)"; n += 1
        }
        return bufferRoot.appendingPathComponent(candidate, isDirectory: true).path
    }

    /// A batch that is still `preparing` is a live job only while its
    /// plan.json keeps moving (every step rewrites it); older than
    /// `staleAfter` it is interrupted — the app quit or the job was stopped
    /// before it could settle (GH #177).
    nonisolated static func isInterrupted(_ plan: ArchiveAngelPlan, now: Date = Date(),
                                          staleAfter: TimeInterval = 3600,
                                          fileManager fm: FileManager = .default) -> Bool {
        guard plan.status == .preparing else { return false }
        // Running in this app right now: alive, however long its step.
        guard !ArchiveAngelLiveBatches.isLive(plan.batchDir) else { return false }
        let attrs = (try? fm.attributesOfItem(atPath: plan.planURL.path)) ?? [:]
        let modified = (attrs[.modificationDate] as? Date) ?? plan.startedAt ?? plan.createdAt
        return now.timeIntervalSince(modified) > staleAfter
    }

    /// Settle every interrupted batch under the buffer root (GH #177): rows
    /// never prepared become failed, a batch with prepared rows becomes
    /// `ready` (so the Archive tab lists it), one with none is discarded
    /// and its folder removed. Returns the plans it changed. Safe to call
    /// on every Archive-tab refresh; a live job's batch is never touched.
    nonisolated static func settleInterruptedBatches(bufferRoot: URL, now: Date = Date(),
                                                     staleAfter: TimeInterval = 3600,
                                                     fileManager fm: FileManager = .default) -> [ArchiveAngelPlan] {
        var settled: [ArchiveAngelPlan] = []
        for var plan in listBatches(bufferRoot: bufferRoot) where isInterrupted(plan, now: now, staleAfter: staleAfter, fileManager: fm) {
            let unfinished = plan.entries.filter { $0.status.isUnsettled }
            let kept = plan.settleAfterInterruption(reason: "Interrupted — the app quit or the job was stopped before this row was prepared")
            saveLogged(plan, context: "settling an interrupted batch")
            if kept { reclaimUnfinished(plan, unfinished: unfinished) }
            if !kept {
                do { try removeBatchFolder(plan, bufferRoot: bufferRoot) } catch {
                    appLog.write("Archive Angel: could not remove the discarded batch \((plan.batchDir as NSString).lastPathComponent) — \(error.localizedDescription)")
                }
            }
            settled.append(plan)
        }
        return settled
    }

    /// Records already spoken for by another batch: every ready row in a
    /// ready or promoting plan, plus the pending/preparing rows of a plan
    /// whose job is still LIVE (plan.json moving). Promoted, failed,
    /// discarded and interrupted rows are free again (GH #177) — and so is
    /// a row the user SKIPPED (2026-09-13): a skip means "not in this
    /// batch", so the record must be free for the next one. The switch
    /// below enumerates the reserving statuses explicitly; `.skipped` is
    /// deliberately absent from every arm.
    nonisolated static func inFlightRecordIDs(bufferRoot: URL, now: Date = Date(),
                                              staleAfter: TimeInterval = 3600,
                                              fileManager fm: FileManager = .default) -> Set<UUID> {
        inFlightRecordIDs(in: listBatches(bufferRoot: bufferRoot), now: now, staleAfter: staleAfter, fileManager: fm)
    }

    /// The same rule over plans already in hand.
    nonisolated static func inFlightRecordIDs(in plans: [ArchiveAngelPlan], now: Date = Date(),
                                              staleAfter: TimeInterval = 3600,
                                              fileManager fm: FileManager = .default) -> Set<UUID> {
        var ids: Set<UUID> = []
        for plan in plans {
            switch plan.status {
            case .ready, .promoting:
                for e in plan.entries where e.status == .ready { ids.insert(e.id) }
            case .preparing:
                guard !isInterrupted(plan, now: now, staleAfter: staleAfter, fileManager: fm) else { continue }
                for e in plan.entries where e.status == .pending || e.status == .preparing || e.status == .ready {
                    ids.insert(e.id)
                }
            case .promoted, .discarded: continue
            }
        }
        return ids
    }

    // MARK: The buffer, read for Delete Duplicates' holds
    //
    // Delete Duplicates asks "is this record in a batch on disk?" before
    // every copy's turn and again at every removal (codex #258 F6/F7).
    // Decoding every plan.json each time costs O(rows × buffered entries)
    // (codex #258 r2). So the DECODED plans are kept per buffer root and
    // reused while the buffer's FINGERPRINT is unchanged: the batch folder
    // names and, for each plan.json, its inode, modification time (ns),
    // CHANGE time (ns — kernel-set; an in-place rewrite with its mtime put
    // back still moves it) and size — one directory listing and one stat
    // per batch, no file opened. The rule itself (which rows hold, which
    // batch is interrupted, which is live) is applied afresh on every call.
    // Strictly read-only.
    //
    // THE CACHE IS FOR THE PER-TURN PRE-CHECK ONLY (codex #258 r3-2;
    // MOPS-2): a fingerprint is not the content. The FINAL VERDICT before a
    // removal reads the buffer's plan files themselves —
    // `inFlightRecordIDsFresh`.

    /// What the buffer looks like without opening a file.
    nonisolated static func bufferFingerprint(bufferRoot: URL) -> String {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: bufferRoot.path) else { return "" }
        var parts: [String] = []
        for name in names.sorted() where name.hasPrefix("batch-") {
            let dir = bufferRoot.appendingPathComponent(name).path
            var link = stat(), info = stat()
            let isLink = lstat(dir, &link) == 0 && (link.st_mode & S_IFMT) == S_IFLNK
            let plan = dir + "/" + ArchiveAngelPlan.planFilename
            if stat(plan, &info) == 0 {
                parts.append("\(name)|\(isLink ? "L" : "D")|\(info.st_ino)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
                             + "|\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)|\(info.st_size)")
            } else {
                parts.append("\(name)|\(isLink ? "L" : "D")|-")
            }
        }
        return parts.joined(separator: "\n")
    }

    private final class HoldReadings: @unchecked Sendable {
        let lock = NSLock()
        var byRoot: [String: (fingerprint: String, plans: [ArchiveAngelPlan])] = [:]
        var decodes = 0
    }
    private static let holdReadings = HoldReadings()

    /// How many times the buffer's plans were actually decoded for the
    /// holds (tests read it).
    nonisolated static var holdReadingDecodes: Int { holdReadings.lock.withLock { holdReadings.decodes } }

    /// What a FRESH reading of the buffer can say (codex #258 r4-2). There
    /// is no "probably nothing": either every batch folder was read — then
    /// these are the records the buffer holds — or something could not be
    /// read, and then NOTHING is known about what that something holds.
    enum FreshHoldReading: Sendable, Equatable {
        case ids(Set<UUID>)
        /// The reason, for the row ("batch-… has no plan.json yet").
        case uncertain(String)
    }

    /// One record, asked of a fresh reading.
    enum FreshHold: Sendable, Equatable {
        case free
        case held
        case uncertain(String)
    }

    /// FRESH — for the final verdict before a removal: every plan.json in
    /// the buffer is read and decoded NOW. No cache is read or written.
    /// DISK I/O — never on the main thread.
    ///
    /// FAILS CLOSED (codex #258 r4-2): this reading authorizes a removal, so
    /// anything it could not read is `.uncertain`, never "holds nothing" —
    /// the buffer folder that cannot be listed, a `batch-` folder with no
    /// plan.json yet (a batch being written), a plan.json that cannot be
    /// read or decoded, a batch being prepared whose plan.json cannot be
    /// examined (its age decides whether it is live). (The listing readers
    /// above — `listBatches`, `scanBatches` — skip what they cannot read:
    /// right for a list on screen, wrong for this.) A buffer folder that is
    /// simply NOT THERE holds nothing — unless its drive is not connected.
    nonisolated static func inFlightRecordIDsFresh(bufferRoot: URL, now: Date = Date()) -> FreshHoldReading {
        let fm = FileManager.default
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: bufferRoot.path)
        } catch {
            if bufferIsAbsent(bufferRoot) { return .ids([]) }
            return .uncertain("its buffer folder could not be listed: \(error.localizedDescription)")
        }
        var plans: [ArchiveAngelPlan] = []
        for name in names.sorted() where name.hasPrefix("batch-") {
            let dir = bufferRoot.appendingPathComponent(name).path
            // An alias is never read through (see `scanBatches`) — and what
            // it points at is unknown, so it is not "free" (codex #258 r5-5).
            if isSymlink(dir, fm: fm) { return .uncertain("\(name) is a symlink — not read through") }
            let plan: ArchiveAngelPlan
            do {
                plan = try load(batchDir: dir)
            } catch {
                let planPath = URL(fileURLWithPath: dir).appendingPathComponent(ArchiveAngelPlan.planFilename).path
                return .uncertain(fm.fileExists(atPath: planPath)
                                  ? "\(name)'s plan.json can't be read (\(describe(error)))"
                                  : "\(name) has no plan.json yet")
            }
            // A batch being prepared holds its rows while it is live — in
            // this app now, or by the age of its plan.json. An age that
            // cannot be read is not "old".
            if plan.status == .preparing, !ArchiveAngelLiveBatches.isLive(plan.batchDir),
               (try? fm.attributesOfItem(atPath: plan.planURL.path))?[.modificationDate] == nil {
                return .uncertain("\(name)'s plan.json could not be examined")
            }
            plans.append(plan)
        }
        return .ids(inFlightRecordIDs(in: plans, now: now))
    }

    /// The buffer folder is NOT THERE — a definite answer (no batch was
    /// ever prepared), so it holds nothing. Only when the drive it lives on
    /// is MOUNTED (codex #258 r5-5): the configured path, and the nearest
    /// part of it that exists (symlinks resolved), must not lead under a
    /// drive root (`/Volumes/<name>`) that is not a mount point right now —
    /// a leftover mount directory after a disconnection, a symlink into one.
    /// A dangling symlink on the way, or any failure other than "no such
    /// file", is not definite either.
    nonisolated static func bufferIsAbsent(_ bufferRoot: URL) -> Bool {
        var info = stat()
        guard lstat(bufferRoot.path, &info) != 0, errno == ENOENT else { return false }
        let volumes = canonicalVolumesRoot()
        func driveIsMounted(under path: String) -> Bool {
            guard path.hasPrefix(volumes), let name = path.dropFirst(volumes.count).split(separator: "/").first else { return true }
            return isMountPoint(volumes + name)
        }
        guard driveIsMounted(under: bufferRoot.standardizedFileURL.path) else { return false }
        var ancestor = bufferRoot.standardizedFileURL.deletingLastPathComponent()
        while ancestor.path != "/" {
            if lstat(ancestor.path, &info) == 0 {
                guard let real = realpath(ancestor.path, nil) else { return false }   // a dangling symlink
                defer { free(real) }
                return driveIsMounted(under: String(cString: real) + "/")
            }
            ancestor = ancestor.deletingLastPathComponent()
        }
        return true
    }

    /// `volumesRoot` with a trailing "/", symlinks resolved when it exists.
    private nonisolated static func canonicalVolumesRoot() -> String {
        var root = volumesRoot
        if let real = realpath(root, nil) { root = String(cString: real); free(real) }
        return root.hasSuffix("/") ? root : root + "/"
    }

    /// Something is mounted exactly here (statfs says this is its mount point).
    private nonisolated static func isMountPoint(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0, let real = realpath(path, nil) else { return false }
        defer { free(real) }
        let mountedOn = withUnsafePointer(to: &fs.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return mountedOn == String(cString: real)
    }

    /// TEST SEAM — task-local: where external drives are mounted ("/Volumes"
    /// in production), so a test can make a leftover mount directory without
    /// writing into /Volumes.
    @TaskLocal static var volumesRoot = "/Volumes"

    /// CACHED — advisory (the per-turn pre-check, the façade's published
    /// set): the same answer, decoding the buffer only when its fingerprint
    /// changed. NEVER the final verdict's source. DISK I/O (a listing + one
    /// stat per batch) — never on the main thread.
    nonisolated static func inFlightRecordIDsCached(bufferRoot: URL, now: Date = Date()) -> Set<UUID> {
        let fingerprint = bufferFingerprint(bufferRoot: bufferRoot)
        let key = bufferRoot.path
        let cached: [ArchiveAngelPlan]? = holdReadings.lock.withLock {
            guard let hit = holdReadings.byRoot[key], hit.fingerprint == fingerprint else { return nil }
            return hit.plans
        }
        let plans: [ArchiveAngelPlan]
        if let cached {
            plans = cached
        } else {
            plans = listBatches(bufferRoot: bufferRoot)
            holdReadings.lock.withLock {
                holdReadings.byRoot[key] = (fingerprint, plans)
                holdReadings.decodes += 1
            }
        }
        return inFlightRecordIDs(in: plans, now: now)
    }

    /// Every readable batch under the buffer root, newest first.
    nonisolated static func listBatches(bufferRoot: URL) -> [ArchiveAngelPlan] {
        scanBatches(bufferRoot: bufferRoot).plans
    }

    /// A `batch-` folder whose plan.json cannot be read — written by a newer
    /// build, damaged, or never written (a crash right after the folder
    /// was made). Audit #7 (Rick 2026-09-19, option a): such a batch used
    /// to vanish from every list SILENTLY, with its gigabytes and its row
    /// reservations. It is now listed as unreadable, with its size, logged
    /// once, and otherwise left alone — never settled, never deleted.
    struct UnreadableBatch: Equatable, Sendable {
        let batchDir: String
        let reason: String
        let sizeBytes: Int64
    }

    /// Readable plans (newest first) and unreadable folders. `log` gets one
    /// line per unreadable folder per session (not on every refresh).
    nonisolated static func scanBatches(bufferRoot: URL,
                                        log: (String) -> Void = { appLog.write($0) })
        -> (plans: [ArchiveAngelPlan], unreadable: [UnreadableBatch]) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: bufferRoot.path) else { return ([], []) }
        var plans: [ArchiveAngelPlan] = []
        var unreadable: [UnreadableBatch] = []
        for name in names.sorted() where name.hasPrefix("batch-") {
            let dir = bufferRoot.appendingPathComponent(name).path
            // An alias is not a batch (codex review 2026-09-20 #3): it would
            // carry a second liveness key and a second path to the same
            // plan.json, or reach a folder outside the buffer. Skipped, and
            // said once.
            if isSymlink(dir, fm: fm) {
                if reportedSymlinks.withLock({ $0.insert(dir).inserted }) {
                    log("Archive Angel: \(name) in the buffer is a symlink, not a batch — ignored, never read or deleted through")
                }
                continue
            }
            do {
                plans.append(try load(batchDir: dir))
            } catch {
                let planPath = URL(fileURLWithPath: dir).appendingPathComponent(ArchiveAngelPlan.planFilename).path
                let reason = fm.fileExists(atPath: planPath)
                    ? "its plan.json can't be read (\(describe(error)))"
                    : "it has no plan.json"
                let batch = UnreadableBatch(batchDir: dir, reason: reason, sizeBytes: folderBytes(dir, fm: fm))
                unreadable.append(batch)
                if reportedUnreadable.withLock({ $0.insert(dir).inserted }) {
                    log("Archive Angel: batch \(name) can't be read — \(reason); "
                        + "\(ByteCountFormatter.string(fromByteCount: batch.sizeBytes, countStyle: .file)) left in place, not settled or deleted")
                }
            }
        }
        return (plans.sorted { $0.createdAt > $1.createdAt }, unreadable)
    }

    private static let reportedUnreadable = OSAllocatedUnfairLock(initialState: Set<String>())
    private static let reportedSymlinks = OSAllocatedUnfairLock(initialState: Set<String>())

    private nonisolated static func describe(_ error: Error) -> String {
        switch error {
        case DecodingError.dataCorrupted(let c): return "damaged: \(c.debugDescription)"
        case DecodingError.keyNotFound(let k, _): return "missing field \(k.stringValue)"
        case DecodingError.valueNotFound(_, let c), DecodingError.typeMismatch(_, let c):
            return "unexpected value at \(c.codingPath.map(\.stringValue).joined(separator: "."))"
        default: return error.localizedDescription
        }
    }

    /// Bytes under a folder (companions + plan.json). Internal since the
    /// buffer-hygiene report (2026-09-19) measures batches with it.
    nonisolated static func folderBytes(_ dir: String, fm: FileManager) -> Int64 {
        guard let walker = fm.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// Why `removeBatchFolder` refused (QA 2026-09-19: the one delete
    /// entry point had no path guard).
    enum BatchFolderError: Error, LocalizedError, Equatable {
        case notABatchFolder(String)
        case outsideBufferRoot(String, root: String)
        /// The folder is a symlink (codex review 2026-09-20 #3): an alias
        /// to a live or external batch must never be read, written or
        /// deleted through — the real folder has its own name and key.
        case isASymlink(String)
        var errorDescription: String? {
            switch self {
            case .notABatchFolder(let p): return "\(p) is not a batch-… folder — refusing to delete it"
            case .outsideBufferRoot(let p, let root): return "\(p) is not directly under the buffer \(root) — refusing to delete it"
            case .isASymlink(let p): return "\(p) is a symlink, not a batch folder — refusing to touch it"
            }
        }
    }

    /// True when `path` itself is a symbolic link (lstat, not stat — a
    /// dangling alias counts too). False for a missing path.
    nonisolated static func isSymlink(_ path: String, fm: FileManager = .default) -> Bool {
        let type = (try? fm.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        return type == .typeSymbolicLink
    }

    /// The guard: the folder must be `<bufferRoot>/batch-…` — a direct
    /// child, name prefixed `batch-` — lexically AND canonically (symlinks
    /// resolved on both sides), and must not itself be a symlink. Throws
    /// otherwise. Path work plus one lstat.
    nonisolated static func checkBatchFolder(_ dir: String, bufferRoot: URL) throws {
        let url = URL(fileURLWithPath: dir).standardizedFileURL
        let path = url.path
        guard path != "/", url.lastPathComponent.hasPrefix("batch-") else {
            throw BatchFolderError.notABatchFolder(path)
        }
        let root = bufferRoot.standardizedFileURL.path
        guard url.deletingLastPathComponent().path == root else {
            throw BatchFolderError.outsideBufferRoot(path, root: root)
        }
        if isSymlink(path) { throw BatchFolderError.isASymlink(path) }
        // Canonical identity: a parent that is itself an alias must resolve
        // to the buffer, and the real folder must be a batch-… child of it.
        let canonical = url.resolvingSymlinksInPath()
        let canonicalRoot = bufferRoot.standardizedFileURL.resolvingSymlinksInPath().path
        guard canonical.lastPathComponent.hasPrefix("batch-") else {
            throw BatchFolderError.notABatchFolder(canonical.path)
        }
        guard canonical.deletingLastPathComponent().path == canonicalRoot else {
            throw BatchFolderError.outsideBufferRoot(canonical.path, root: canonicalRoot)
        }
    }

    /// Delete a batch folder (companions + plan) — THE delete entry point
    /// for whole batches (the clear verb, the settle, the job's cancel).
    /// Refuses, with a typed and logged error, anything that is not
    /// `<bufferRoot>/batch-…`. Every caller names the root (S2: no default
    /// pointing at the live buffer on the one delete entry point).
    nonisolated static func removeBatchFolder(_ plan: ArchiveAngelPlan, bufferRoot: URL,
                                              log: (String) -> Void = { appLog.write($0) }) throws {
        do {
            try checkBatchFolder(plan.batchDir, bufferRoot: bufferRoot)
        } catch {
            log("Archive Angel: refused to remove \(plan.batchDir) — \(error.localizedDescription)")
            throw error
        }
        try FileManager.default.removeItem(atPath: plan.batchDir)
    }

    nonisolated static func removeEntryFolder(_ plan: ArchiveAngelPlan, entry: ArchiveAngelPlan.Entry,
                                              log: (String) -> Void = { appLog.write($0) }) {
        let dir = URL(fileURLWithPath: plan.batchDir).appendingPathComponent(entry.id.uuidString)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }   // nothing there: fine
        do { try FileManager.default.removeItem(at: dir) } catch {
            log("Archive Angel: could not remove the buffer folder of \(entry.filename) — \(error.localizedDescription)")
        }
    }

    /// Rows a cancel or an interruption left unfinished keep their partial
    /// companions forever once the batch survives (it has ready rows) —
    /// audit P2. They can't be promoted, so their folders go, and the space
    /// that comes back is logged. `unfinished` = the rows that were
    /// unsettled before the settle.
    nonisolated static func reclaimUnfinished(_ plan: ArchiveAngelPlan, unfinished: [ArchiveAngelPlan.Entry],
                                              log: (String) -> Void = { appLog.write($0) }) {
        guard !unfinished.isEmpty else { return }
        var bytes: Int64 = 0
        for entry in unfinished {
            bytes += folderBytes(URL(fileURLWithPath: plan.batchDir).appendingPathComponent(entry.id.uuidString).path,
                                 fm: .default)
            removeEntryFolder(plan, entry: entry, log: log)
        }
        log("Archive Angel: removed the partial files of \(unfinished.count) unfinished row(s) in "
            + "\((plan.batchDir as NSString).lastPathComponent) — \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) back")
    }

    /// Free bytes on the volume holding `url`.
    nonisolated static func freeBytes(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}


/// The ONE writer of plan.json for the preparing job (audit P2, 2026-09-19).
/// The job saves from its loop and, on Skip or Cancel, from detached tasks;
/// those could land out of order and an OLDER snapshot overwrite a newer
/// plan. Each save carries a generation taken on the main actor when it is
/// requested; this actor writes in arrival order and drops a save older than
/// the last one written for that batch. Nothing is lost by the drop: the
/// newer save already holds the older one's change, because the plan was
/// mutated before its snapshot was taken.
actor ArchiveAngelPlanWriter {
    static let shared = ArchiveAngelPlanWriter()
    private var written: [String: UInt64] = [:]

    /// Test seam (the Angel testbed's disk-full injection): for a batch
    /// folder whose name contains `batchNameContains`, every write after
    /// the first `afterWrites` throws "out of space". Always compiled —
    /// nil in production, and Release test runs (TestDriver, the testbed)
    /// must be able to bind it (codex #1570: a DEBUG-only seam made the
    /// whole-job suite uncompilable in Release).
    struct InjectedFailure: Sendable, Equatable {
        let batchNameContains: String
        let afterWrites: Int
    }

    /// The fault a TEST bound for its own task tree; nil in production,
    /// always (a sensor holds that no app source binds it). Until
    /// 2026-11-21 this was a process-global `static var`, which forced the
    /// whole-job suite `.serialized` and let one test's fault reach any
    /// other test's batch whose path matched.
    ///   ArchiveAngelPlanWriter.$injectedFailure.withValue(.init(…)) { await job… }
    /// (C++: a thread_local that follows the coroutine and its children
    /// instead of the OS thread; there is no setter, only a scoped bind.)
    ///
    /// It is read by the CALLER of `write` (the default argument below),
    /// never inside the actor, so a save requested on the task tree and
    /// performed in a detached task still carries it: the job reads it
    /// before `TaskTreeScope.detached` and passes the value in
    /// (capture-and-pass — a detached task inherits no task-locals).
    @TaskLocal static var injectedFailure: InjectedFailure? = nil
    private var writesPerBatch: [String: Int] = [:]

    /// Writes unless a newer generation of this batch is already on disk.
    /// Returns false when the save was dropped as stale.
    /// `injecting` is the test fault for this one write; its default is
    /// evaluated at the call site, on the caller's task (C++: a default
    /// argument is an expression the CALLER runs).
    @discardableResult
    func write(_ plan: ArchiveAngelPlan, generation: UInt64,
               injecting inject: InjectedFailure? = ArchiveAngelPlanWriter.injectedFailure) throws -> Bool {
        let key = URL(fileURLWithPath: plan.batchDir).standardizedFileURL.path
        if let inject, key.contains(inject.batchNameContains) {
            writesPerBatch[key, default: 0] += 1
            if writesPerBatch[key, default: 0] > inject.afterWrites { throw CocoaError(.fileWriteOutOfSpace) }
        }
        if let last = written[key], last >= generation { return false }
        try ArchiveAngelPlanStore.save(plan)
        written[key] = generation
        return true
    }
}
