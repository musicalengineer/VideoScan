// IssuesBackgroundJob.swift
// ONE SENTENCE: check every catalogued content that has no current answer
// from a detector — the header of each first, then the sound of each,
// smallest file first — through the verb's own engine, and keep the answers
// in `issue_runs` a batch at a time.
//
// Design: docs/design/issues.md §6 (the need rule), §9 stage 4
// (`AnalyzeCycler.issues`), §10 (audio-only: structure only in the
// background). The Analyze panel's "Issues" row starts it (Run now); it is a
// Media File Operation (rule 5): one row, N of M, Pause / Stop, START and
// OUTCOME through the one log sink.
//
// WHAT WAS CUT (safety-critical part 1): no second measuring path, no
// schedule of its own, no resume file (a stored run is not due again, so
// running again IS the resume), no write but `issue_runs`, no change to any
// record, no retry inside a pass.
//
// ONE ENGINE (hard rule 4): every file is read by `IssuesProbe.check` — the
// verb's — through the verb's own seam (`IssuesCheckJob.Checker`), with the
// request saying `asked: .inBackground`. The gates before a read are the
// verb's too (`IssuesCheckJob.preflight`: a whole-file digest, reachable,
// the catalogued size, the stamp the digest was taken under), and so is the
// stat after it. This file holds no ffprobe, no ffmpeg, no detector and no
// SQL (IssuesBackgroundSensorTests). It lives beside IssueStore
// (VideoScan/Issues), not under MediaOps/Issues: it is the one caller of the
// catalog store's `needs` and batch `record`, and the verb's folder stays
// free of the catalog store (IssuesCheckWiringSensorTests).
//
// WHAT IS DUE: `IssueStore.needs` per detector at the build's versions
// (IssueDetectors.currentVersions) — nothing stored, an older version, or a
// failure with fewer than three attempts. The store answers "nothing" when
// it cannot store (a viewer, a read-only session, a hold) or has not read
// its table; the job then refuses to start and says why. Identity is the
// digest: byte copies are ONE content, read once, at the first copy on a
// connected drive — and when that copy cannot be read (missing, changed, its
// drive gone or silent) at the next one, so a content is checked whenever
// ANY copy of it can be read.
//
// ORDER: two rounds. Round 1 — one header probe a file (≈ 0.1 s), in path
// order, for every content whose structure answer (or stored report card)
// is due, so the Catalog column fills quickly. Round 2 — the sound, smallest
// file first. A file met in round 1 that turns out audio-only gets its
// sound answer there ("structure check only") and is not read again.
//
// VOLUMES (the rule of the existing cyclers — Fingerprint Sound, Fill In
// Full Hashes — followed exactly): every CONNECTED volume is read, the
// Master Archive volume included; the read is read-only. One lane a volume
// root, the lanes in parallel, one file at a time in a lane; every read
// holds that volume's MediaVolumeGate and releases it before the next file,
// so a job a person started gets the drive between two files. At most
// `AudioDecodeBudget.maxConcurrent` (4) sound decodes at once across all
// volumes. A volume that is not mounted is not read: its contents are
// counted "drive not connected" — not an attempt, not a failure.
//
// WHAT TIES A RUN TO ITS DIGEST: the stamp the digest was taken under must
// vouch for the file before the read and again after it
// (`IssuesCheckJob.realVouch`). A row whose digest has NO stamp (it came
// from an archive fixity) is vouched for by nothing: a size check cannot
// tell a same-size replacement, so no run is stored for it — it is counted
// with the files never fully hashed ("Full Hashes first"), not an attempt,
// and another copy with a stamp is tried (Codex #417-1).
//
// A FILE THAT CANNOT BE READ NOW IS NOT A FAILED ATTEMPT: not reachable,
// missing at its path, another size than the catalog's, a stamp that no
// longer vouches for the digest, changed during the read, or its drive gone
// mid-pass — each is counted and nothing is stored. A FAILED run is stored
// only when the tool tried and could not finish (the engine's `failed`) —
// and, for a header the tool could not read, only at the LAST copy of the
// content that can be reached (any copy's bytes are the content's);
// the store counts attempts, and after IssueRunNeed.attemptLimit the
// content is left with its failed row.
//
// THE VOLUME THAT DOES NOT ANSWER (IssueBackfillRules.VolumeSilenceGuard):
// when the first three header probes on a volume all run to their deadline,
// the volume is left for this pass, said once in the log and on the row,
// and NOTHING is stored for those files.
//
// STORING: answers wait in `pending` and go to `IssueStore.record([Item])`
// when 25 files are waiting or 30 s have passed — one catalog generation a
// batch, never one a run. A write the session refuses (a hold, a role flip)
// keeps the batch waiting and holds the lanes; it is retried each second
// and, refused for `storeWaitLimit`, the job stops and says how many files
// were not stored. WHICH runs of a batch are stored is asked of the store at
// that moment (`IssueBackfillRules.stores`): only a detector that is still
// due — so an answer that is current, above all a grade Rick asked for by
// hand, is never replaced by the background's. Nothing is reported stored
// unless the store said so: the OUTCOME's counts are read back from the store.
//
// MEMORY (worst case): the plan — one item a content that is due (digest,
// its copies' paths and names, ≈ 0.5 KB) ⇒ ≈ 50 MB at 100,000 contents; a
// report card rides as a reference to the record's own storage, not a copy.
// `pending` holds at most 25 files' runs plus one file a lane (≈ 3 KB a
// file). The decode streams (O(channels)); nothing of the media is buffered.
// `problems` is capped at 500 lines.
//
// (For Rick: `withTaskGroup` ≈ one worker thread a drive, joined at the end
// — but all bookkeeping runs on the main actor, so the counters need no
// mutex; only the ffprobe / ffmpeg waits hop off it.)

import Combine
import Foundation
import os
import SwiftUI
import VideoScanCore

// MARK: - The job

@MainActor
final class IssuesBackgroundJob: @MainActor MediaFileOperationJob, MediaFileOperationOwnDetail {

    static let title = "Issues \u{2014} every file without a current answer"
    static let problemCap = 500

    /// One line of the detail list.
    struct Problem: Identifiable, Equatable, Sendable {
        let id: Int
        let name: String
        let words: String
    }

    /// One volume's lane in the detail.
    struct Lane: Identifiable, Equatable, Sendable {
        enum Phase: String, Sendable { case waiting, reading, finished, disconnected, silent, stopped }
        var id: String { root }
        let root: String
        let label: String
        var planned = 0
        var done = 0
        var phase: Phase = .waiting
    }

    private enum Round: String { case header = "headers", sound = "sound" }

    /// What became of one planned content.
    private enum Fate: UInt8 { case waiting, read, driveNotConnected, missing, changed, volumeSilent, notStored, noStamp }

    /// One file's answer waiting for the next batch.
    private struct Pending {
        let index: Int
        let runs: [DetectorRun]
        /// A header-round answer that already holds the sound's answer (an
        /// audio-only file, a header that could not be read): the content
        /// is not read again in this pass.
        let settlesSound: Bool
    }

    private enum Read {
        case answer(IssuesProbe.Answer)
        case cancelled
    }

    let id = UUID()
    let kind: MediaFileOperationKind = .checkIssues
    let startedAt = Date()

    // Seams (tests replace them; production defaults).
    var checker: IssuesCheckJob.Checker = IssuesCheckJob.realChecker
    var stat: AVSyncJob.Stat = AVSyncJob.realStat
    var vouch: AVSyncJob.Vouch = IssuesCheckJob.realVouch
    var gatesFor: @MainActor (String) -> [MediaVolumeGate] = { _ in [] }
    var volumeOnline: @Sendable (String) -> Bool = { VolumeReachability.isVolumeReachable(path: $0) }
    /// Why the tools cannot run (nil = they can). A missing ffprobe must
    /// refuse the pass, never become a failed attempt on every file.
    var toolsRefusal: @MainActor () -> String? = IssuesBackgroundJob.realToolsRefusal
    var versions = IssueDetectors.currentVersions
    var policy = SoundGradePolicy.default
    var batch = IssueBackfillRules.BatchRule()
    var silenceLimit = 3
    var maxDecodes = AudioDecodeBudget.maxConcurrent
    /// The stored runs are being read again: what is due is not known until
    /// that read lands (the store's own flag; a test replaces it).
    var storeIsReloading: @MainActor () -> Bool
    /// How long a refused store is waited for before the job stops.
    var storeWaitLimit: TimeInterval = 600
    var stallSeconds = StallMonitor.defaultStallThresholdSeconds
    var stallPollSeconds = StallMonitor.defaultPollIntervalSeconds
    var tickMilliseconds = 1_000
    var progressLogSeconds: TimeInterval = 60
    /// The one sink: console + catalog.log, videoscan.log.
    var note: @MainActor (String) -> Void = { _ in }
    /// The digest policy said a copy's stamp no longer describes its file
    /// (Codex #417-3): the views' store is told, for that record (wired at start).
    var fingerprintChanged: @MainActor (UUID, ContentFixity) -> Void = { _, _ in }

    @Published private(set) var totals = IssuesBackgroundTotals()
    @Published private(set) var lanes: [Lane] = []
    @Published private(set) var problems: [Problem] = []
    @Published private(set) var state: MediaFileOperationState = .running {
        didSet { if !state.isActive, finishedAt == nil { finishedAt = Date() } }
    }
    @Published private(set) var finishedAt: Date?
    @Published private(set) var subtitleText = "Preparing\u{2026}"
    @Published private(set) var fractionValue: Double = 0
    @Published private(set) var isPausedValue = false
    private(set) var wasRefused = false
    /// Internal so tests can `await job.task?.value`.
    private(set) var task: Task<Void, Never>?
    /// Batches the store took (tests: never one generation a run).
    private(set) var batchesWritten = 0
    /// Calls into the engine, by round (tests).
    private(set) var headerReads = 0
    private(set) var soundReads = 0

    private let store: IssueStore
    private let records: @MainActor () -> [VideoRecord]
    private var items: [IssuesBackgroundItem] = []
    /// The copy each content is read at (on a connected drive); nil = none is.
    private var chosen: [AVSyncSide?] = []
    /// Which of the content's copies `chosen` is (an index into `copies`).
    private var copyCursor: [Int] = []
    /// Volume root → connected, as asked (once a root) in this pass.
    private var online: [String: Bool] = [:]
    /// Contents moved to another copy during a round: read in a follow-up group of the same round.
    private var requeue: [Int] = []
    /// Why a content's FIRST copy could not be read — what is said if no copy can be.
    private var firstRefusal: [Int: (fate: Fate, words: String, name: String)] = [:]
    private var fates: [Fate] = []
    private var doneFlags: [Bool] = []
    /// Round 1 answered the sound too (or could not read the header): not read again in this pass.
    private var soundSettled: Set<Int> = []
    private var guards: [String: IssueBackfillRules.VolumeSilenceGuard] = [:]
    private var held: [String: [Pending]] = [:]
    /// Volumes left for this pass (silent, or gone).
    private var leftRoots: Set<String> = []
    private var pending: [Pending] = []
    /// "content index|detector" of every FAILED run handed to the store in this pass (one attempt a pass).
    private var failedThisPass: Set<String> = []
    private var lastWrite = Date()
    private var lastProgressLog = Date()
    private var storeRefusedSince: Date?
    private var storeGaveUp: String?
    private var notStoredReason: String?
    private var stopRequested = false
    /// The sound decodes across all volumes: Core's FIFO, cancellation-aware
    /// semaphore (made at the start of a pass, `maxDecodes` permits).
    private var decodeSlots = AsyncSemaphore(limit: AudioDecodeBudget.maxConcurrent)
    private var reading: [String: String] = [:]
    private var inFlight: [String: Task<IssuesProbe.Answer, any Error>] = [:]
    private var laneIndex: [String: Int] = [:]
    private var round = Round.header
    private var problemID = 0

    var title: String { Self.title }
    var subtitle: String { subtitleText }
    var fraction: Double { fractionValue }
    var isIndeterminate: Bool { false }
    var canPause: Bool { state == .running }
    var isPaused: Bool { isPausedValue }
    var detailView: AnyView { AnyView(IssuesBackgroundDetailView(job: self)) }

    init(store: IssueStore, records: @escaping @MainActor () -> [VideoRecord]) {
        self.store = store
        self.records = records
        storeIsReloading = { [weak store] in store?.isLoading ?? false }
    }

    nonisolated static let realToolsRefusal: @MainActor () -> String? = {
        for (name, path) in [("ffprobe", ToolLocator.ffprobePath), ("ffmpeg", ToolLocator.ffmpegPath)]
        where !FileManager.default.isExecutableFile(atPath: path) {
            return "\(name) was not found \u{2014} install it with Homebrew (brew install ffmpeg)"
        }
        return nil
    }

    // MARK: Lifecycle

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run() }
    }

    func refuseToStart(reason: String) {
        guard task == nil, state.isActive else { return }
        wasRefused = true
        state = .failed(message: reason)
        subtitleText = reason
        task = Task {}
    }

    /// Stop: the reads in flight are cut (a decode can take minutes), what
    /// was already answered is stored, nothing new starts.
    func cancel() {
        guard state.isActive else { return }
        state = .cancelling
        isPausedValue = false
        stopRequested = true
        subtitleText = "Stopping \u{2014} storing what was checked\u{2026}"
        for work in inFlight.values { work.cancel() }
        // A lane waiting for a volume another job holds waits on that job, not on a read: cancelling the
        // pass's own task ends the wait (Codex #409 F5). What was already answered is still stored (`conclude`).
        task?.cancel()
    }

    /// Pause takes effect between files; no volume gate is held while paused.
    func pause() {
        guard state == .running, !isPausedValue else { return }
        isPausedValue = true
        subtitleText = "Pausing after the current file \u{2014} \(progressWords)"
    }

    func resume() {
        guard isPausedValue else { return }
        isPausedValue = false
        subtitleText = "Resuming\u{2026}"
    }

    private var stopped: Bool { stopRequested || Task.isCancelled || !state.isActive || state == .cancelling }

    /// What a quit that did not wait for this pass would leave behind, in
    /// words: the answers not yet stored and the reads still running.
    var quitLeftoverWords: String {
        "\(pending.count.formatted()) answered file(s) not stored (a later pass checks them again); "
            + "\(inFlight.count.formatted()) read(s) still running"
    }

    private var progressWords: String { "\(totals.done.formatted()) of \(totals.planned.formatted())" }

    // MARK: Run

    private func run() async {
        if let why = refusal() {
            wasRefused = true
            note("refused \u{2014} \(why). Nothing was read or stored.")
            state = .failed(message: "Refused \u{2014} \(why). Nothing was read or stored.")
            subtitleText = "Refused \u{2014} \(why)"
            return
        }
        decodeSlots = AsyncSemaphore(limit: maxDecodes)
        let plan = IssuesBackgroundPlanner.plan(records: records(), store: store, versions: versions)
        items = plan.items
        fates = Array(repeating: .waiting, count: items.count)
        doneFlags = Array(repeating: false, count: items.count)
        totals.alreadyCurrent = plan.current
        totals.noDigest = plan.noDigest
        await chooseCopies()
        seedLanes()
        note("START \u{2014} " + startClause())
        lastWrite = Date(); lastProgressLog = Date()
        let ticker = startTicker()
        await runRound(.header, indices: orderedHeaderWork())
        if !stopped { await runRound(.sound, indices: orderedSoundWork()) }
        ticker.cancel()
        await ticker.value
        conclude()
    }

    /// Why the pass must not start, in words — nil when it may.
    private func refusal() -> String? {
        guard store.isKnown else { return "the stored results have not been read (or could not be): what is already checked is not known" }
        if let why = store.writeRefusal { return "the results could not be stored: \(why)" }
        guard store.isLoaded else { return "the stored results have not been read yet \u{2014} try again in a moment" }
        return toolsRefusal()
    }

    /// For each content, the first copy on a connected drive. One question
    /// a volume root, off the main actor.
    private func chooseCopies() async {
        chosen = Array(repeating: nil, count: items.count)
        copyCursor = Array(repeating: -1, count: items.count)
        totals.planned = items.count
        for index in items.indices {
            if await !moveToNextCopy(index) { settle(index, .driveNotConnected) }
        }
    }

    /// Point the content at its next copy on a connected volume this pass
    /// has not left. False when there is none (`chosen` is then unchanged).
    /// Identity is the digest: any copy's bytes are the content's.
    private func moveToNextCopy(_ index: Int) async -> Bool {
        let copies = items[index].copies
        var cursor = copyCursor[index] + 1
        while cursor < copies.count {
            let root = MediaVolumeGatePolicy.volumeRoot(forPath: copies[cursor].path)
            if online[root] == nil { online[root] = await rootIsOnline(root) }
            if online[root] == true, !leftRoots.contains(root) {
                copyCursor[index] = cursor
                chosen[index] = copies[cursor]
                return true
            }
            cursor += 1
        }
        return false
    }

    /// This copy cannot be read now. Another copy, if there is one, is read
    /// later in the same round; else the content is settled with the FIRST
    /// copy's reason (said once).
    private func giveUpOnCopy(_ index: Int, _ fate: Fate, _ words: String?) async {
        if let file = chosen[index], let words, firstRefusal[index] == nil { firstRefusal[index] = (fate, words, file.filename) }
        if await moveToAnotherCopy(index) { return }
        let first = firstRefusal[index]
        settle(index, first?.fate ?? fate)
        if let first { addProblem(first.name, "not read: \(first.words)") }
    }

    /// Point the content at its next readable copy and queue it for a
    /// follow-up group of the same round. False when there is no other copy.
    private func moveToAnotherCopy(_ index: Int) async -> Bool {
        let oldRoot = root(of: index)
        guard await moveToNextCopy(index) else { return false }
        if let oldRoot { addPlanned(-1, root: oldRoot) }
        if let newRoot = root(of: index) { addPlanned(1, root: newRoot) }
        requeue.append(index)
        return true
    }

    /// One content more (or less) is this volume's to read; its lane is made on first use.
    private func addPlanned(_ count: Int, root: String) {
        if let index = laneIndex[root] {
            lanes[index].planned += count
        } else {
            laneIndex[root] = lanes.count
            lanes.append(Lane(root: root, label: FullHashBackfillPlanner.label(forRoot: root), planned: max(0, count)))
        }
    }

    private func rootIsOnline(_ root: String) async -> Bool {
        let probe = volumeOnline
        return await CheckCopiesJob.offMain { probe(root) }
    }

    private func root(of index: Int) -> String? {
        chosen[index].map { MediaVolumeGatePolicy.volumeRoot(forPath: $0.path) }
    }

    private func seedLanes() {
        var planned: [String: Int] = [:]
        for index in items.indices { if let root = root(of: index) { planned[root, default: 0] += 1 } }
        for root in planned.keys.sorted() {
            laneIndex[root] = lanes.count
            lanes.append(Lane(root: root, label: FullHashBackfillPlanner.label(forRoot: root), planned: planned[root] ?? 0))
        }
    }

    private func startClause() -> String {
        let headers = items.indices.count { chosen[$0] != nil && items[$0].due.header }
        let sounds = items.indices.count { chosen[$0] != nil && items[$0].due.sound }
        var line = "\(totals.planned.formatted()) content(s) without a current answer on \(lanes.count) connected drive(s): "
            + "\(headers.formatted()) header probe(s) first, then the sound of \(sounds.formatted()), smallest file first "
            + "(structure v\(versions[IssueDetectors.structure] ?? 0), sound v\(versions[IssueDetectors.sound] ?? 0) policy \(policy.identity), "
            + "Verify v\(versions[IssueDetectors.checkMedia] ?? 0) on stored report cards; audio-only files: structure only); "
            + "one reader a drive, at most \(maxDecodes) sound decodes at once; "
            + "\(totals.alreadyCurrent.formatted()) already current"
        if totals.driveNotConnected > 0 { line += "; \(totals.driveNotConnected.formatted()) on drives not connected" }
        if totals.noDigest > 0 { line += "; \(totals.noDigest.formatted()) file(s) never fully hashed (Full Hashes first)" }
        return line + ". Stored in the catalog every \(batch.files) files or \(Int(batch.seconds)) s. Read only on media."
    }

    // MARK: Rounds

    private func orderedHeaderWork() -> [Int] {
        let work = items.indices.filter { fates[$0] == .waiting && items[$0].due.header }
        return IssueBackfillRules.headerOrder(work.compactMap { index in
            chosen[index].map { .init(index: index, path: $0.path, sizeBytes: $0.sizeBytes) }
        })
    }

    /// Everything whose sound is still due after round 1.
    private func orderedSoundWork() -> [Int] {
        let work = items.indices.filter { index in
            items[index].due.sound && !soundSettled.contains(index) && (fates[index] == .waiting || fates[index] == .read)
        }
        return IssueBackfillRules.soundOrder(work.compactMap { index in
            chosen[index].map { .init(index: index, path: $0.path, sizeBytes: $0.sizeBytes) }
        })
    }

    private func runRound(_ round: Round, indices: [Int]) async {
        self.round = round
        var work = indices
        // A content moved to another copy is read in a follow-up group of the same round. Each content
        // walks its copies once, so this ends.
        while !work.isEmpty, !stopped {
            requeue = []
            var byRoot: [String: [Int]] = [:]
            for index in work {
                guard let root = root(of: index) else { continue }
                byRoot[root, default: []].append(index)
            }
            await withTaskGroup(of: Void.self) { group in
                for root in byRoot.keys.sorted() {
                    let laneWork = byRoot[root] ?? []
                    group.addTask { await self.runLane(root: root, work: laneWork, round: round) }
                }
            }
            work = requeue
        }
        requeue = []
    }

    private func runLane(root: String, work: [Int], round: Round) async {
        if leftRoots.contains(root) {
            // Left in round 1: what round 2 would have read there is not read either.
            let silent = laneIndex[root].map { lanes[$0].phase == .silent } ?? false
            for index in work { await giveUpOnCopy(index, silent ? .volumeSilent : .driveNotConnected, nil) }
            return
        }
        setPhase(root, .reading)
        for (position, index) in work.enumerated() {
            guard await waitUntilClear() else {
                setPhase(root, .stopped)
                return
            }
            if await !readOne(index, root: root, round: round, rest: work[(position + 1)...]) { return }
            flushIfDue()
        }
        setPhase(root, .finished)
    }

    /// One file: the gates before the read, the read under the volume's
    /// gate, then what becomes of the answer. False when the lane must stop
    /// (the volume was left, or the job stopped).
    private func readOne(_ index: Int, root: String, round: Round, rest: ArraySlice<Int>) async -> Bool {
        guard let file = chosen[index] else { return true }
        // Settled since the round's list was made (a held header answer released meanwhile).
        if round == .sound, soundSettled.contains(index) {
            markDone(index)
            return true
        }
        let before = await IssuesCheckJob.preflight(file, stat: stat, vouch: vouch)
        if let gate = before.gate {
            return await refusedBeforeRead(index, root: root, gate: gate, words: before.refusal, rest: rest)
        }
        guard let answer = await readUnderGate(index, file: file, root: root, round: round) else {
            setPhase(root, .stopped)
            return false
        }
        // After the read: the same size and date, and the digest's stamp still vouches — else no run is kept.
        guard await IssuesCheckJob.unchanged(file, since: before.stamp, stat: stat, vouch: vouch) else {
            return await unreadable(index, root: root, fate: .changed,
                                    words: "\(file.filename) changed (or went away) while it was being read", rest: rest)
        }
        return await take(answer, index: index, file: file, root: root, round: round, rest: rest)
    }

    /// A gate said no before anything was read. Not reachable with the
    /// drive gone is the DRIVE's (its lane stops); anything else is this
    /// copy's (another copy, or counted and skipped). Never an attempt.
    private func refusedBeforeRead(_ index: Int, root: String, gate: IssuesCheckJob.Gate, words: String?,
                                   rest: ArraySlice<Int>) async -> Bool {
        if gate == .stampChanged, let file = chosen[index], let fixity = file.fixity {
            fingerprintChanged(file.recordID, fixity)
        }
        guard gate == .notReachable else {
            // No stamp to vouch with is "no fingerprint yet" (Full Hashes first), not a changed file.
            await giveUpOnCopy(index, gate == .noStamp ? .noStamp : .changed, words ?? "")
            return true
        }
        return await unreadable(index, root: root, fate: .missing, words: words ?? "", rest: rest)
    }

    /// The copy could not be read (or did not stay the same): the drive's
    /// trouble when the drive is gone — its lane stops — else this copy's.
    private func unreadable(_ index: Int, root: String, fate: Fate, words: String, rest: ArraySlice<Int>) async -> Bool {
        if await !rootIsOnline(root) {
            await driveLeft(root: root, from: [index] + rest)
            return false
        }
        await giveUpOnCopy(index, fate, words)
        return true
    }

    /// The one call into the engine for this file, holding the volume's
    /// gate and (sound round) a decode slot. nil when the job stopped.
    private func readUnderGate(_ index: Int, file: AVSyncSide, root: String, round: Round) async -> IssuesProbe.Answer? {
        // THE RULE (review 2026-11-30, Codex #417-8): the volume's gate FIRST, then a decode slot from a FIFO
        // queue. Gate first: a lane queued behind another job's drive must not sit on one of the few decode
        // slots. FIFO: a freed slot goes to the lane that waited longest — no lane can take it back between
        // polls — so the wait while holding the gate is bounded by the decodes queued ahead (at most one
        // decode per slot when lanes ≤ 2 × slots). Letting the gate go while queued would need either taking
        // the gate while holding a slot (the stage-4 finding) or leaving the queue (reordering): not done.
        guard let permits = await acquireGates(for: file.path) else { return nil }
        if round == .sound {
            guard await waitForDecodeSlot() else {
                await releaseGates(permits)
                return nil
            }
        }
        reading[root] = file.filename
        let request = IssuesProbe.Request(path: file.path, fileSizeBytes: file.sizeBytes, card: items[index].card, policy: policy,
                                          asked: .inBackground, listens: round == .sound)
        if round == .header { headerReads += 1 } else { soundReads += 1 }
        let read = await self.read(request, root: root, filename: file.filename)
        reading[root] = nil
        if round == .sound { await decodeSlots.signal() }
        await releaseGates(permits)
        if case .answer(let answer) = read { return answer }
        return nil
    }

    /// What becomes of an answer: held while the volume has not answered
    /// yet, dropped with the volume when it is left (silent or gone), else
    /// kept for the next batch.
    private func take(_ answer: IssuesProbe.Answer, index: Int, file: AVSyncSide, root: String, round: Round,
                      rest: ArraySlice<Int>) async -> Bool {
        // Which of these runs are stored is decided when the batch is written (`flush`): what is due then.
        let entry = Pending(index: index, runs: answer.runs,
                            settlesSound: round == .header && answer.runs.contains { $0.detector == IssueDetectors.sound })
        switch guards[root, default: .init(limit: silenceLimit)].note(driveDidNotAnswer: answer.driveDidNotAnswer) {
        case .hold:
            held[root, default: []].removeAll { $0.index == index }
            held[root, default: []].append(entry)
            return true
        case .stopVolume:
            await volumeSilent(root: root, from: [index] + rest)
            return false
        case .store(let releaseHeld):
            // The volume is alive: what was held was a real failure of THOSE files (this one has its own answer now).
            // Each goes through the SAME copy fallback as any tool failure (Codex #417-7): a byte copy that can be
            // read is tried before a failed attempt is stored.
            if releaseHeld {
                for earlier in held.removeValue(forKey: root) ?? [] where earlier.index != index {
                    if Self.headerToolFailed(earlier.runs), await moveToAnotherCopy(earlier.index) { continue }
                    keep(earlier, answer: nil, file: nil)
                }
            }
        }
        // Every detector failed and the drive is gone: the drive's trouble, not an attempt.
        if IssuesCheckJob.everyDetectorFailed(answer.runs) != nil, await !rootIsOnline(root) {
            await driveLeft(root: root, from: [index] + rest)
            return false
        }
        // The TOOL could not read this copy's header (the structure run failed — never a verdict about the
        // file): any copy's bytes are the content's, so the next readable copy is tried first. The failure
        // is stored — one attempt — only when the last copy that can be reached fails too.
        if Self.headerToolFailed(answer.runs), await moveToAnotherCopy(index) { return true }
        keep(entry, answer: answer, file: file)
        return true
    }

    /// True when the header probe itself failed as a tool (the structure
    /// detector's run is `failed` only then: IssuesProbe.answer).
    nonisolated static func headerToolFailed(_ runs: [DetectorRun]) -> Bool {
        guard let structure = runs.first(where: { $0.detector == IssueDetectors.structure }) else { return false }
        if case .failed = structure.outcome { return true }
        return false
    }

    /// An answer joins the next batch; a file with a failed detector or an issue is said.
    private func keep(_ entry: Pending, answer: IssuesProbe.Answer?, file: AVSyncSide?) {
        if !entry.runs.isEmpty { pending.append(entry) }
        if fates[entry.index] == .waiting { fates[entry.index] = .read }
        if entry.settlesSound { soundSettled.insert(entry.index) }
        if entry.settlesSound || round == .sound || !items[entry.index].due.sound { markDone(entry.index) }
        guard let answer, let file else { return }
        let list = IssueList(runs: answer.runs)
        if let why = IssuesCheckJob.everyDetectorFailed(answer.runs) {
            addProblem(file.filename, "could not be checked: \(why)")
            note("FAILED \(file.filename) \u{2014} \(why) [sha256 \(items[entry.index].digest.prefix(12))]")
        } else if list.worst != nil || !list.couldNotCheck.isEmpty {
            note(IssuesCheckJob.logLine(file: file, outcome: .checked(answer.runs)))
        }
    }

    /// Counted once a content, however many rounds touched it ("N of M").
    private func markDone(_ index: Int) {
        guard !doneFlags[index] else { return }
        doneFlags[index] = true
        totals.done += 1
        if let root = root(of: index), let lane = laneIndex[root] { lanes[lane].done += 1 }
    }

    /// The pass is finished with a content WITHOUT reading it (now). A
    /// content round 1 already stored an answer for keeps its fate: what is
    /// stored is the truth about it.
    private func settle(_ index: Int, _ fate: Fate) {
        if fates[index] == .waiting {
            fates[index] = fate
            switch fate {
            case .driveNotConnected: totals.driveNotConnected += 1
            case .missing: totals.missing += 1
            case .changed: totals.changed += 1
            case .volumeSilent: totals.volumeSilent += 1
            case .noStamp: totals.noDigest += 1
            case .waiting, .read, .notStored: break
            }
        }
        markDone(index)
    }

    /// The drive went away: its lane stops; what is left there is not an
    /// attempt (a content with a copy on another connected drive is read there).
    private func driveLeft(root: String, from rest: [Int]) async {
        leftRoots.insert(root)
        online[root] = false
        let waiting = Self.eachOnce((held.removeValue(forKey: root) ?? []).map(\.index) + rest)
        setPhase(root, .disconnected)
        for index in waiting { await giveUpOnCopy(index, .driveNotConnected, nil) }
        let label = FullHashBackfillPlanner.label(forRoot: root)
        let why = "the drive went away \u{2014} \(waiting.count.formatted()) file(s) there were not read from it; nothing was stored for them"
        addProblem(label, why)
        note("drive \(label): \(why)")
    }

    /// Each content once, first place kept. In the sound round a file held
    /// in the header round is ALSO in the round's own list: listed twice it
    /// was given up twice — moved to its copy on another drive, then settled
    /// "not read" although that copy was read and stored (review 2026-11-30).
    nonisolated static func eachOnce(_ indexes: [Int]) -> [Int] {
        var seen: Set<Int> = []
        return indexes.filter { seen.insert($0).inserted }
    }

    /// The first probes all ran to their deadline: leave the volume, store nothing for it.
    private func volumeSilent(root: String, from rest: [Int]) async {
        leftRoots.insert(root)
        let waiting = Self.eachOnce((held.removeValue(forKey: root) ?? []).map(\.index) + rest)
        setPhase(root, .silent)
        for index in waiting { await giveUpOnCopy(index, .volumeSilent, nil) }
        let label = FullHashBackfillPlanner.label(forRoot: root)
        let why = "\(IssueBackfillRules.volumeSilentWords): its first \(silenceLimit) header probes ran to their deadline. "
            + "\(waiting.count.formatted()) file(s) there were left for a later pass; nothing was stored for them"
        addProblem(label, why)
        note("drive \(label): \(why)")
        subtitleText = "\(label): \(IssueBackfillRules.volumeSilentWords)"
    }

    // MARK: The read (the verb's engine, with a hang guard)

    /// One call into the engine. A read that shows no sign of life for
    /// `stallSeconds` is cut and comes back as the engine's own "tool
    /// failed" answer; only Stop comes back `.cancelled`.
    private func read(_ request: IssuesProbe.Request, root: String, filename: String) async -> Read {
        let silentFor = OSAllocatedUnfairLock<Double?>(initialState: nil)
        let cut = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let monitor = StallMonitor(label: "issues (background) \(filename)", thresholdSeconds: stallSeconds,
                                   pollIntervalSeconds: stallPollSeconds) { silent in
            silentFor.withLock { $0 = silent }
            cut.withLock { $0 }?()
        }
        let checker = self.checker
        let work = Task<IssuesProbe.Answer, any Error> {
            try await checker(request, ProcessControl()) { _ in monitor.tick() }
        }
        cut.withLock { $0 = { work.cancel() } }
        inFlight[root] = work
        monitor.start()
        let result = await work.result
        monitor.stop()
        inFlight[root] = nil
        switch result {
        case .success(let answer):
            return .answer(answer)
        case .failure(let error):
            if let silent = silentFor.withLock({ $0 }) {
                return .answer(IssuesProbe.answer(header: .toolFailed(reason: "the read showed no sign of life for \(Int(silent)) s and was stopped"),
                                                  sound: nil, request: request, now: Date()))
            }
            if stopped || error is CancellationError { return .cancelled }
            return .answer(IssuesProbe.answer(header: .toolFailed(reason: "the read could not be made (\(error))"),
                                              sound: nil, request: request, now: Date()))
        }
    }

    // MARK: Pause / throttle / gates

    /// Between files: wait out a pause and a store that refuses. False when stopped.
    private func waitUntilClear() async -> Bool {
        while !stopped {
            if isPausedValue {
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            guard let why = storeWaitWords else {
                storeRefusedSince = nil
                return true
            }
            let since = storeRefusedSince ?? Date()
            storeRefusedSince = since
            if Date().timeIntervalSince(since) >= storeWaitLimit {
                storeGaveUp = why
                stopRequested = true
                return false
            }
            subtitleText = "Waiting for the catalog \u{2014} \(why)"
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    /// At most `maxDecodes` sound decodes at once, across all volumes, handed
    /// out first come, first served (Codex #417-8: the 200 ms poll let a busy
    /// lane retake a freed slot before a waiting lane woke). Stop cancels the
    /// pass's task, which takes a waiting lane out of the queue. False = no
    /// slot is held.
    private func waitForDecodeSlot() async -> Bool {
        guard !stopped, (try? await decodeSlots.wait()) != nil else { return false }
        if stopped {
            await decodeSlots.signal()
            return false
        }
        return true
    }

    private func acquireGates(for path: String) async -> [(MediaVolumeGate, PausableGatePermit)]? {
        var held: [(MediaVolumeGate, PausableGatePermit)] = []
        for gate in gatesFor(path) {
            let permit = PausableGatePermit(semaphore: gate.semaphore)
            do { try await permit.acquire() } catch {
                await releaseGates(held)
                return nil
            }
            held.append((gate, permit))
            VolumeGateBoard.shared.claim(root: gate.root, jobID: id, name: Self.title)
        }
        if stopped {
            await releaseGates(held)
            return nil
        }
        return held
    }

    private func releaseGates(_ held: [(MediaVolumeGate, PausableGatePermit)]) async {
        for (gate, permit) in held.reversed() {
            await permit.close()
            VolumeGateBoard.shared.clear(root: gate.root, jobID: id)
        }
    }

    // MARK: Storing

    /// The store can take a batch now: the session may write, and the table
    /// has been read and is not being read again (while it is, nothing is
    /// known to be due, and nothing is written).
    private var storeIsClear: Bool { storeWaitWords == nil }

    private var storeWaitWords: String? {
        if let why = store.writeRefusal { return why }
        // Reopen lets writes through before its reload lands: until it has, `needs` would answer from rows
        // another writer may have replaced (Codex #410 F3).
        return store.isLoaded && !storeIsReloading() ? nil : "the stored results are being read again"
    }

    private func flushIfDue() {
        guard batch.isDue(pendingFiles: pending.count, secondsSinceLastWrite: Date().timeIntervalSince(lastWrite)) else { return }
        flush()
    }

    /// Hand the waiting answers to the store in ONE call. A session that
    /// refuses writes right now keeps the batch waiting (nothing is asked of
    /// the store, so its log is not filled with refusals).
    @discardableResult
    private func flush() -> Bool {
        guard !pending.isEmpty else { return true }
        guard storeIsClear else { return false }
        let files = pending
        pending = []
        let kept = files.map(storable)
        var batchItems: [IssueStore.Item] = []
        for (entry, runs) in zip(files, kept) {
            for run in runs { batchItems.append(.init(digest: items[entry.index].digest, run: run)) }
        }
        lastWrite = Date()
        guard !batchItems.isEmpty else { return true }
        let outcomes = store.record(batchItems)
        if outcomes.contains(where: { if case .refused = $0 { false } else { true } }) { batchesWritten += 1 }
        noteWhatWasNotStored(files, kept: kept, outcomes: outcomes)
        return true
    }

    /// Which of an answer's runs are handed to the store NOW:
    ///   - only a detector that is STILL due — asked at this moment, not when
    ///     the pass was planned: an answer that became current meanwhile (a
    ///     check Rick ran by hand) is never replaced;
    ///   - ONE failed attempt a detector a content a pass: the header round's
    ///     and the sound round's answers can both carry the same detector's
    ///     failure (a report card whose checks did not run), in one batch.
    private func storable(_ entry: Pending) -> [DetectorRun] {
        let digest = items[entry.index].digest
        let due = IssueBackfillRules.due(hasCard: true) { detector in
            store.needs(detector, currentVersion: versions[detector] ?? 0, for: digest)
        }.detectors
        return entry.runs.filter { run in
            guard IssueBackfillRules.stores(run, due: due) else { return false }
            guard case .failed = run.outcome else { return true }
            return failedThisPass.insert("\(entry.index)|\(run.detector)").inserted
        }
    }

    /// A file counts as NOT STORED only when the store took NOTHING of it;
    /// the first reason is kept for the OUTCOME. `outcomes` are the store's,
    /// one a run, in the order the runs were handed over.
    private func noteWhatWasNotStored(_ files: [Pending], kept: [[DetectorRun]], outcomes: [IssueStore.RecordOutcome]) {
        var cursor = 0
        for (entry, runs) in zip(files, kept) {
            let own = outcomes[cursor..<min(outcomes.count, cursor + runs.count)]
            cursor += runs.count
            let refusals = own.compactMap { outcome -> String? in
                if case .refused(let why) = outcome { return why }
                return nil
            }
            guard !own.isEmpty, refusals.count == own.count else { continue }
            if fates[entry.index] == .read {
                fates[entry.index] = .notStored
                totals.notStored += 1
            }
            if notStoredReason == nil { notStoredReason = refusals.first }
        }
    }

    // MARK: Progress

    /// Once a second: the bar, the words, the 30 s batch, a progress line a minute.
    private func startTicker() -> Task<Void, Never> {
        let interval = tickMilliseconds
        return Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshProgress()
                self.flushIfDue()
                if Date().timeIntervalSince(self.lastProgressLog) >= self.progressLogSeconds {
                    self.lastProgressLog = Date()
                    self.note("progress \u{2014} \(self.subtitleText)")
                }
                try? await Task.sleep(for: .milliseconds(interval))
            }
        }
    }

    private func refreshProgress() {
        fractionValue = min(1, Double(totals.done) / Double(max(totals.planned, 1)))
        guard state == .running, !isPausedValue, storeIsClear else { return }
        var parts = ["\(progressWords) \u{00B7} \(round == .header ? "reading headers" : "listening")"]
        let names = reading.values.sorted()
        if let first = names.first { parts.append(names.count > 1 ? "\(first) +\(names.count - 1)" : first) }
        if let silent = lanes.first(where: { $0.phase == .silent }) {
            parts.append("\(silent.label): \(IssueBackfillRules.volumeSilentWords)")
        }
        subtitleText = parts.joined(separator: " \u{00B7} ")
    }

    private func setPhase(_ root: String, _ phase: Lane.Phase) {
        guard let index = laneIndex[root] else { return }
        // A lane that was left stays left; "finished" never overwrites it.
        if lanes[index].phase == .silent || lanes[index].phase == .disconnected { return }
        lanes[index].phase = phase
    }

    private func addProblem(_ name: String, _ words: String) {
        problemID += 1
        guard problems.count < Self.problemCap else { return }
        problems.append(Problem(id: problemID, name: name, words: words))
    }

    // MARK: Finish

    private func conclude() {
        // Held files of a volume that never answered and never reached the limit: nothing is stored for them.
        for (_, entries) in held { for entry in entries { settle(entry.index, .volumeSilent) } }
        held = [:]
        flush()
        // What the store would not take in the end.
        for entry in pending where fates[entry.index] == .read {
            fates[entry.index] = .notStored
            totals.notStored += 1
        }
        if !pending.isEmpty, notStoredReason == nil { notStoredReason = storeWaitWords }
        pending = []
        tallyFromStore()
        var line = totals.line
        if totals.notStored > 0 {
            line += " \u{2014} \(totals.notStored.formatted()) file(s) were read and NOT STORED (\(notStoredReason ?? "the catalog refused")); a later pass checks them again"
        }
        fractionValue = 1
        isPausedValue = false
        if let why = storeGaveUp {
            let message = "Stopped \u{2014} the catalog would not take the results for \(Int(storeWaitLimit)) s (\(why)). " + line
            note("OUTCOME \u{2014} " + message)
            state = .failed(message: message)
            subtitleText = message
        } else if stopRequested || Task.isCancelled {
            note("OUTCOME stopped at \(progressWords) \u{2014} " + line)
            subtitleText = "Stopped \u{2014} \(line)"
            state = .cancelled
        } else {
            note("OUTCOME \u{2014} " + line)
            subtitleText = line
            state = .finished(summary: line)
        }
    }

    /// The counts of what was checked are read back from the store: a
    /// content counts as checked only as the catalog now holds it.
    private func tallyFromStore() {
        for index in items.indices {
            switch fates[index] {
            case .read:
                let list = IssueList(runs: store.runs(for: items[index].digest))
                if !list.isChecked {
                    totals.notStored += 1        // read, yet the catalog holds no run for it
                } else if list.worst != nil {
                    totals.withIssues += 1
                } else if list.checks.contains(where: { $0.outcome == .looked }) {
                    totals.noneFound += 1
                } else if !list.couldNotCheck.isEmpty {
                    totals.failed += 1
                } else {
                    totals.notApplicable += 1
                }
            case .waiting:
                totals.stopped += 1
            case .driveNotConnected, .missing, .changed, .volumeSilent, .notStored, .noStamp:
                break
            }
        }
    }
}

// MARK: - Start

extension MediaFileOperationsCenter {
    /// True while a background Issues pass is live (working or stopping).
    var hasActiveIssuesBackground: Bool {
        jobs.contains { $0.state.isActive && $0 is IssuesBackgroundJob }
    }

    /// How long the quit path waits for a stopped pass: the reads it cut get
    /// SIGTERM, then SIGKILL after the process runner's kill grace (5 s; a
    /// child that ignores SIGTERM), then the last batch is stored: 5 s + 3 s.
    /// (IssuesBackgroundCodex417Tests holds it above the runner's grace.)
    static let issuesBackgroundQuitDeadline: TimeInterval = 8

    /// The quit path (Codex #417-6): stop a live background Issues pass (a
    /// no-op after `stopAllForQuit()`), then wait, bounded, for it to unwind —
    /// its cut reads reaped (the runner's SIGTERM → SIGKILL), its pending
    /// answers stored (`conclude`). Returns nil when it settled, else what
    /// was left, in words, to log.
    func waitForIssuesBackgroundToSettle(deadline: TimeInterval) async -> String? {
        for job in jobs where job.state.isActive && job is IssuesBackgroundJob { job.stopForQuit() }
        let started = Date()
        while hasActiveIssuesBackground, Date().timeIntervalSince(started) < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let live = jobs.compactMap { $0.state.isActive ? $0 as? IssuesBackgroundJob : nil }
        return live.isEmpty ? nil : live.map(\.quitLeftoverWords).joined(separator: "; ")
    }

    /// Start the background Issues pass (the Analyze panel's "Issues" row,
    /// `AnalyzeCycler.issues`): every content without a current answer, over
    /// the whole catalog. One at a time — a second request is refused
    /// (nothing started). The job reads through the verb's engine and stores
    /// only detector runs, through the model's one IssueStore.
    @discardableResult
    func startIssuesBackground(model: VideoScanModel) -> IssuesBackgroundJob {
        let job = IssuesBackgroundJob(store: model.issueStore, records: { [weak model] in model?.records ?? [] })
        job.gatesFor = { [weak self] path in self?.gatePlan(forPaths: [path]) ?? [] }
        job.fingerprintChanged = { [weak self] recordID, fixity in
            self?.issueRuns.noteFingerprintNoLongerDescribes(recordID: recordID, fixity: fixity)
        }
        job.note = { [weak model] line in
            model?.log("Issues (background): " + line)
            appLog.write("[issues-background] " + line)
        }
        let busy = jobs.contains { $0.state.isActive && $0 is IssuesBackgroundJob }
        guard add(job) else { return job }
        if busy {
            job.refuseToStart(reason: "The background Issues check is already running \u{2014} wait for it to finish (or stop it). Nothing was started.")
            return job
        }
        job.start()
        appLog.write(Self.startSummaryLine(verb: job.kind.logVerb, title: job.title,
                                           plan: "every catalogued content without a current answer from a detector: headers first, "
                                               + "then the sound, smallest file first; one reader a drive \u{2014} reads only on media; "
                                               + "each answer is stored in the catalog"))
        return job
    }
}

// MARK: - Detail (double-click)

struct IssuesBackgroundDetailView: View {
    @ObservedObject var job: IssuesBackgroundJob

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(job.lanes) { lane in
                Text("\(lane.label): \(lane.done.formatted()) of \(lane.planned.formatted()) \u{2014} \(lane.phase.rawValue)")
                    .font(.callout)
            }
            if !job.problems.isEmpty { Divider() }
            ForEach(job.problems) { problem in
                VStack(alignment: .leading, spacing: 1) {
                    Text(problem.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text(problem.words).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("mfo.issuesBackground.detail")
    }
}
