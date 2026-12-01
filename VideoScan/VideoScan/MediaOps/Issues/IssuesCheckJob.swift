// IssuesCheckJob.swift
// ONE SENTENCE: the one engine of "Check for Issues" (CLAUDE.md rule 4) —
// for each selected file, read its header once and decode its sound once
// (IssuesProbe.check), run Core's detectors over what was measured
// (structure, sound, and the stored Check Media card when there is one),
// and keep each detector's run for that content.
//
// Design: docs/design/issues.md §8.5 (the verb: "always runs again, all
// detectors, as one MFO job"), §4 (the detectors). It REPLACES Check Sound
// Quality (docs/design/issues.md §SG-6): this is that job — the same
// gates, the same decode — widened from one detector to all of them. An MFO
// job (rule 5): a row with progress, Pause/Stop, a per-file detail on
// double-click, START from the Center, one log line per file, and the
// OUTCOME line the Center writes at the terminal transition.
//
// It reads, never writes media: ffprobe and ffmpeg open the file read-only.
// Every check that can say no runs before the first read: the file must
// carry a whole-file SHA-256 (identity is the digest — the runs are keyed by
// it), must be reachable, must still be the size the catalog knows, and the
// stamp its digest was taken under must still describe it (the same vouch
// Check A/V Sync uses, #523). Its size and modification date are taken again
// after the read; a file that changed while it was read keeps no run
// ("refuse rather than guess").
//
// WHAT IS KEPT: each file's runs go to IssueRunStore in ONE call
// (`keep`) — in the app its keeper is the catalog's `issue_runs` table
// (IssueStore), which stores a file's runs in one transaction, one catalog
// generation per file, never one per run. When the catalog refuses (a
// viewer or read-only session, a write hold, a content it does not hold)
// the check still shows for this session, and the job's OUTCOME says once
// how many files that was and why. The sound report behind the sound run
// goes to SoundGradeResultStore (the "Sound quality" letter line). No SQL
// here: the store's one door writes.
//
// A FILE'S OUTCOME: `checked` when at least one detector did not fail (a
// detector that failed is said in the words, and in the list's last line);
// `failed` when every detector failed — a tool failure is never a verdict.
//
// ORDER: files are read one after the other, each under its own volume's
// gate — the gate is taken per file and released before the next, so another
// job waiting for the drive gets its turn between files.
//
// Pause: the pause coordinator's ProcessControl SIGSTOPs the live child, and
// the stall watchdog is held while paused. Stop cancels the task;
// ProcessRunner kills the child.
//
// MAIN ACTOR: no file-system call runs on it. The checks that can say no
// (stat, the stamp's lstat) and the stat after the read run in `preflight` /
// `stamp`, off the main actor, and are awaited — a sleeping drive answers in
// seconds, and the UI must not wait for it. Each await is also where the job
// yields, so a long run of refused files (10,000 rows with no fingerprint)
// leaves the window live and Stop takes effect at the next file.
//
// WATCHDOG: kicked by every sign of life from the read — a progress
// fraction, or a bare "still reading" (nil) when the file states no length
// or the decode has passed it.
//
// MEMORY: nothing of the media is buffered here — the probe streams the
// decode (O(channels) state). The job keeps one Outcome per file: its runs
// (sentences and evidence rows, about 0.5–3 KB a file; the sound report's
// measurements are NOT kept on the row), so a 10,000-file selection holds
// ≈ 30 MB at worst on the job row until it is cleared; the two session
// stores beside it are capped (SessionIssueRuns.cap, SoundGradeResultStore.cap).
// A stored report card rides in with the request (≈ 5–15 KB each, released
// as its file finishes).
//
// (For Rick: `@MainActor final class` ≈ a C++ object whose methods all run on
// the UI thread; the `await`s are where it yields while ffmpeg works.)

import Combine
import Foundation
import os
import SwiftUI
import VideoScanCore

private let issuesCheckLog = Logger(subsystem: "Rick-Breen.VideoScan", category: "fileOps")

@MainActor
final class IssuesCheckJob: @MainActor MediaFileOperationJob, MediaFileOperationOwnDetail {

    enum Outcome: Sendable, Equatable {
        /// The detectors ran: their runs (a detector that failed is among them, saying why).
        case checked([DetectorRun])
        /// A gate said no before anything was read (or the file changed).
        case refused(String)
        /// Nothing could be checked: every detector failed, or the read threw.
        case failed(String)
        case cancelled

        var words: String {
            switch self {
            case let .checked(runs): return IssuesCheckJob.words(IssueList(runs: runs))
            case let .refused(why): return "not checked: \(why)"
            case let .failed(why): return "failed: \(why)"
            case .cancelled: return "stopped"
            }
        }
    }

    /// One selected file. `AVSyncSide` is the app's Sendable snapshot of a
    /// catalog row for a reading verb (name, path, size, digest and the stamp
    /// the digest was taken under) — reused, not copied.
    struct Item: Identifiable {
        let file: AVSyncSide
        var outcome: Outcome?
        var id: UUID { file.recordID }
    }

    /// Test seam. Production: IssuesProbe.check (one ffprobe, one ffmpeg
    /// decode). The progress callback takes the file's fraction, or nil for
    /// "alive, no fraction to give" (no stated length, or past it).
    typealias Checker = @Sendable (IssuesProbe.Request, ProcessControl, @escaping @Sendable (Double?) -> Void) async throws
        -> IssuesProbe.Answer

    /// What the file system said of a file before it is read: why it is
    /// refused, or its size and date to compare after the read.
    struct Preflight: Sendable, Equatable {
        let refusal: String?
        let stamp: AVSyncJob.FileStamp?
        /// Which gate said no (the background pass counts by it); nil when none did.
        var gate: Gate?
    }

    /// The gates before a read, in the order they are asked. The verb and
    /// the background pass share them (`refusal`); only the background pass
    /// needs to know WHICH said no — a file that is not reachable is not an
    /// attempt and not a failure.
    enum Gate: Sendable, Equatable {
        case noDigest
        /// The digest has no stamp to vouch that it is still this file's
        /// (it came from an archive fixity): like "no fingerprint yet" —
        /// nothing is read, nothing stored, no attempt (Codex #417-1).
        case noStamp
        case notReachable
        case sizeChanged(now: Int64)
        case stampChanged

        func words(_ file: AVSyncSide) -> String {
            switch self {
            case .noDigest:
                "\(file.filename) has no whole-file fingerprint yet \u{2014} run Full Hashes first"
            case .noStamp:
                "\(file.filename) has no whole-file fingerprint taken from this file that can vouch for it now "
                    + "\u{2014} run Full Hashes first"
            case .notReachable:
                "\(file.filename) is not reachable \u{2014} connect its drive"
            case .sizeChanged(let now):
                "\(file.filename) changed since it was catalogued (\(now) bytes, catalog says \(file.sizeBytes))"
            case .stampChanged:
                "\(file.filename) may have changed since its whole-file fingerprint was taken \u{2014} run Full Hashes again"
            }
        }
    }

    /// The Issues verb's and pass's vouch: the stamp the digest was taken
    /// under must exist AND still describe the file (the persistent digest
    /// policy, `ContentFixity.describesFileNow`). A digest with NO stamp (an
    /// archive fixity's) vouches for nothing here: a same-size file put in
    /// its place would pass a size check and its findings would be stored
    /// under the old digest, for every copy (Codex #417-1). Check A/V Sync's
    /// own vouch (`AVSyncJob.realVouch`) is not changed.
    nonisolated static let realVouch: AVSyncJob.Vouch = { side in
        guard let fixity = side.fixity else { return false }
        return fixity.describesFileNow(FileIdentityStamp.capture(path: side.path))
    }

    nonisolated static let realChecker: Checker = { request, control, progress in
        try await IssuesProbe.check(request, control: control, progress: progress)
    }

    let id = UUID()
    let kind: MediaFileOperationKind = .checkIssues
    let startedAt = Date()
    let policy: SoundGradePolicy

    @Published private(set) var items: [Item]
    @Published private(set) var state: MediaFileOperationState = .running
    @Published private(set) var finishedAt: Date?
    @Published private(set) var fraction: Double = 0
    @Published private(set) var status = "Starting\u{2026}"
    @Published private(set) var waitingForVolumeLabel: String?
    private(set) var wasRefused = false

    private let store: IssueRunStore
    private let soundGrades: SoundGradeResultStore
    /// Each file's stored Check Media card, by record. Emptied as files finish.
    private var cards: [UUID: MediaReportCard]
    private let checker: Checker
    private let stat: AVSyncJob.Stat
    private let vouch: AVSyncJob.Vouch
    /// The volume gates for the one path about to be read.
    private let gatesFor: ([String]) -> [MediaVolumeGate]
    private let pauseCoordinator = JobPauseCoordinator()
    private var stallMonitor: StallMonitor?
    private var stallReason: String?
    private var wasCancelled = false
    /// Files whose runs the keeper refused (shown for this session only), and the first reason.
    private(set) var sessionOnlyFiles = 0
    private(set) var sessionOnlyReason: String?
    /// The run task — internal so tests can await it.
    private(set) var task: Task<Void, Never>?

    init(files: [AVSyncSide], store: IssueRunStore, soundGrades: SoundGradeResultStore,
         cards: [UUID: MediaReportCard] = [:], policy: SoundGradePolicy = .default,
         gatesFor: @escaping ([String]) -> [MediaVolumeGate] = { _ in [] },
         checker: Checker? = nil, stat: @escaping AVSyncJob.Stat = AVSyncJob.realStat,
         vouch: @escaping AVSyncJob.Vouch = IssuesCheckJob.realVouch) {
        items = files.map { Item(file: $0, outcome: nil) }
        self.store = store
        self.soundGrades = soundGrades
        self.cards = cards
        self.policy = policy
        self.gatesFor = gatesFor
        self.checker = checker ?? Self.realChecker
        self.stat = stat
        self.vouch = vouch
    }

    /// True while the stall watchdog is running (tests: never while queued
    /// for a volume gate, never while paused).
    var isWatchingForStall: Bool { stallMonitor?.isRunningForTesting ?? false }

    // MARK: MediaFileOperationJob

    var title: String {
        guard let first = items.first else { return "Check for Issues" }
        return items.count == 1 ? first.file.filename : "\(items.count) files"
    }

    var subtitle: String {
        if let label = waitingForVolumeLabel { return "Waiting for \(label)\u{2026}" }
        switch state {
        case .running: return pauseCoordinator.isPaused ? "Paused \u{2014} \(status)" : status
        case .cancelling: return "Stopping\u{2026}"
        case let .finished(summary): return summary
        case let .failed(message): return message
        case .cancelled: return "Stopped"
        }
    }

    var isIndeterminate: Bool { waitingForVolumeLabel != nil }
    var canPause: Bool { true }
    var isPaused: Bool { pauseCoordinator.isPaused }

    func pause() {
        guard state.isActive, pauseCoordinator.pause() else { return }
        objectWillChange.send()
        issuesCheckLog.info("check for issues paused: \(self.title, privacy: .public)")
    }

    func resume() {
        guard pauseCoordinator.resume() else { return }
        objectWillChange.send()
        issuesCheckLog.info("check for issues resumed: \(self.title, privacy: .public)")
    }

    func cancel() {
        guard state.isActive, !wasCancelled else { return }
        wasCancelled = true
        if pauseCoordinator.isPaused { pauseCoordinator.resume() }   // a stopped child cannot take SIGTERM
        state = .cancelling
        task?.cancel()
        if task == nil { finish() }
    }

    // MARK: Run

    func start() {
        guard task == nil, state.isActive else { return }
        task = Task { [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        for index in items.indices {
            // Stop lands here: every file suspends at least once (its preflight), refused or not.
            if Task.isCancelled || wasCancelled { break }
            let outcome = await check(items[index].file, index: index)
            items[index].outcome = outcome
            cards[items[index].file.recordID] = nil
            appLog.write(Self.logLine(file: items[index].file, outcome: outcome))
            fraction = max(fraction, Double(index + 1) / Double(items.count))
        }
        finish()
    }

    private func finish() {
        guard finishedAt == nil else { return }
        // ONE write to the published array. Writing `items[i].outcome` in a loop copies the whole array
        // per write (a @Published property is read, changed and stored back): Stop on a 10,000-file job
        // with most still waiting held the main thread 4.6 s here (measured, review round 2).
        var settled = items
        for index in settled.indices where settled[index].outcome == nil { settled[index].outcome = .cancelled }
        items = settled
        cards = [:]
        stallMonitor?.stop()
        stallMonitor = nil
        waitingForVolumeLabel = nil
        // Codex #408 F2: a job that stalls or is stopped ends without the
        // summary below, so the "not stored" notice rides here — on the
        // stall's message, and for a stop (whose state carries no words) as
        // its own line just before the Center's OUTCOME. Once, either way.
        let notStored = Self.sessionOnlyWords(files: sessionOnlyFiles, why: sessionOnlyReason)
        if let stallReason {
            state = .failed(message: stallReason + notStored)
        } else if wasCancelled {
            if !notStored.isEmpty { appLog.write("check for issues: \(title)\(notStored)") }
            state = .cancelled
        } else {
            let outcomes = items.compactMap(\.outcome)
            wasRefused = !outcomes.isEmpty && outcomes.allSatisfy { if case .refused = $0 { true } else { false } }
            let summary = Self.summary(outcomes) + notStored
            if outcomes.contains(where: { if case .checked = $0 { true } else { false } }) || outcomes.isEmpty {
                state = .finished(summary: summary)
            } else {
                state = .failed(message: summary)
            }
        }
        fraction = 1
        finishedAt = Date()
    }

    /// One file: refuse before reading; read it under its volume's gate;
    /// refuse if it changed meanwhile; keep the runs.
    private func check(_ file: AVSyncSide, index: Int) async -> Outcome {
        let before = await Self.preflight(file, stat: stat, vouch: vouch)
        if let why = before.refusal {
            // The digest policy said its stamp no longer describes the file: the displays stop showing the
            // old digest's answer for THIS record (Codex #417-3); nothing is written.
            if before.gate == .stampChanged, let fixity = file.fixity {
                store.noteFingerprintNoLongerDescribes(recordID: file.recordID, fixity: fixity)
            }
            return .refused(why)
        }
        if Task.isCancelled || wasCancelled { return .cancelled }
        status = Self.readingStatus(file, index: index, of: items.count, fraction: 0)
        let monitor = StallMonitor(label: "check for issues \(file.filename)") { [weak self] silent in
            Task { @MainActor [weak self] in self?.handleStall(silentFor: silent) }
        }
        // Started only once the volume gate is held: waiting hours behind
        // another job's read is not a stall.
        let beginWatching: @Sendable () async -> Void = { [weak self] in
            await self?.watch(monitor)
        }
        defer { monitor.stop(); if stallMonitor === monitor { stallMonitor = nil } }
        let control = pauseCoordinator.control
        let onProgress: @Sendable (Double?) -> Void = { [weak self] f in
            self?.progress(index: index, of: f, monitor: monitor)
        }
        let request = IssuesProbe.Request(path: file.path, fileSizeBytes: file.sizeBytes, card: cards[file.recordID],
                                          policy: policy)
        do {
            let answer = try await withGates(gatesFor([file.path])[...]) { [checker] in
                await beginWatching()
                return try await checker(request, control, onProgress)
            }
            try Task.checkCancellation()
            guard await Self.unchanged(file, since: before.stamp, stat: stat, vouch: vouch) else {
                return .refused("the file changed while it was being read")
            }
            // Every run is kept, a failed one too: the list's last line says what could not be checked.
            if case .sessionOnly(let why) = store.keep(answer.runs, for: file.digest) {
                sessionOnlyFiles += 1
                if sessionOnlyReason == nil { sessionOnlyReason = why }
            }
            if let report = answer.sound { soundGrades.record(report, digest: file.digest, filename: file.filename) }
            if let why = Self.everyDetectorFailed(answer.runs) { return .failed(why) }
            return .checked(answer.runs)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return Task.isCancelled ? .cancelled : .failed(String(describing: error))
        }
    }

    private func watch(_ monitor: StallMonitor) {
        guard state.isActive else { return }
        stallMonitor = monitor
        monitor.start()
        pauseCoordinator.register(monitor)
    }

    /// Called from the reader thread. Any call is a sign of life (the
    /// watchdog is kicked); only a fraction moves the bar.
    nonisolated private func progress(index: Int, of fraction: Double?, monitor: StallMonitor) {
        monitor.tick()
        guard let fileFraction = fraction else { return }
        Task { @MainActor [weak self] in
            guard let self, self.state.isActive, self.items.indices.contains(index),
                  self.items[index].outcome == nil else { return }
            let done = min(1, max(0, fileFraction))
            let overall = (Double(index) + done) / Double(max(1, self.items.count))
            self.fraction = min(1, max(self.fraction, overall))
            self.status = Self.readingStatus(self.items[index].file, index: index, of: self.items.count, fraction: done)
        }
    }

    /// Hold each volume gate in order (sorted by the Center), then run `body`.
    private func withGates<T: Sendable>(_ gates: ArraySlice<MediaVolumeGate>,
                                        _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let gate = gates.first else {
            waitingForVolumeLabel = nil
            return try await body()
        }
        waitingForVolumeLabel = gate.label
        return try await gate.semaphore.withPermit { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.withGates(gates.dropFirst(), body)
        }
    }

    func handleStall(silentFor: Double) {
        guard state.isActive, stallReason == nil, !wasCancelled else { return }
        stallReason = "Stalled \u{2014} no progress for \(Int(silentFor))s. "
            + StallMonitor.attribution(forPaths: items.map(\.file.path))
        appLog.write("check for issues watchdog: \(title) stalled \(Int(silentFor))s; stopping")
        task?.cancel()
    }

    // MARK: Pure rules (tested)

    /// "Reading a.mov (40 %)"; in a job of several, "File 2 of 5 — reading a.mov (40 %)".
    nonisolated static func readingStatus(_ file: AVSyncSide, index: Int, of count: Int, fraction: Double) -> String {
        let reading = "eading \(file.filename) (\(Int(fraction * 100)) %)"
        return count > 1 ? "File \(index + 1) of \(count) \u{2014} r" + reading : "R" + reading
    }

    /// The checks before a read — the refusal, else the file's size and date
    /// — OFF the main actor: `stat` and `vouch` are file-system calls.
    /// (For Rick: `@concurrent` ≈ "always run this on a worker thread, never
    /// on the caller's" — std::async with launch::async.)
    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func preflight(_ file: AVSyncSide, stat: AVSyncJob.Stat,
                                      vouch: AVSyncJob.Vouch) async -> Preflight {
        if let gate = gate(file, stat: stat, vouch: vouch) { return Preflight(refusal: gate.words(file), stamp: nil, gate: gate) }
        // The size and date to hold the read to. A file gone (or another size) since the gate asked is
        // refused HERE: "nothing before, nothing after" must never pass for "unchanged" (Codex #409 F1).
        guard let stamp = stat(file.path) else {
            return Preflight(refusal: Gate.notReachable.words(file), stamp: nil, gate: .notReachable)
        }
        guard stamp.size == file.sizeBytes else {
            let gate = Gate.sizeChanged(now: stamp.size)
            return Preflight(refusal: gate.words(file), stamp: nil, gate: gate)
        }
        return Preflight(refusal: nil, stamp: stamp)
    }

    /// After the read: the file is the one the gates passed — the same size
    /// and date as before the read, AND the stamp its digest was taken under
    /// still vouches for it (device, inode, size, mtime, ctime: a file
    /// swapped for another of the same length with its date put back has
    /// another inode or change time). False keeps no run: the runs would be
    /// stored under a digest whose bytes were not the ones read (rule 6;
    /// Codex #409 F1). Off the main actor: `stat` and `vouch` touch the disk.
    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func unchanged(_ file: AVSyncSide, since before: AVSyncJob.FileStamp?, stat: AVSyncJob.Stat,
                                      vouch: AVSyncJob.Vouch) async -> Bool {
        guard let before, stat(file.path) == before else { return false }
        return vouch(file)
    }

    /// The file's size and date now, off the main actor.
    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func stamp(_ path: String, stat: AVSyncJob.Stat) async -> AVSyncJob.FileStamp? {
        stat(path)
    }

    /// The refusal for a file, or nil. Runs before anything is read. Pure
    /// but for `stat` and `vouch`, which touch the disk: call it through
    /// `preflight`, never on the main actor.
    nonisolated static func refusal(_ file: AVSyncSide, stat: AVSyncJob.Stat,
                                    vouch: AVSyncJob.Vouch = { _ in true }) -> String? {
        gate(file, stat: stat, vouch: vouch)?.words(file)
    }

    /// The gate that says no, or nil — `refusal`'s rule, typed.
    nonisolated static func gate(_ file: AVSyncSide, stat: AVSyncJob.Stat,
                                 vouch: AVSyncJob.Vouch = { _ in true }) -> Gate? {
        if file.digest == nil { return .noDigest }
        guard let stamp = stat(file.path) else { return .notReachable }
        if stamp.size != file.sizeBytes { return .sizeChanged(now: stamp.size) }
        // The digest is evidence only while its stamp still describes the
        // file (device, inode, size, mtime, ctime) — the #523 precedent. No
        // stamp at all is not "changed": it was never vouched for.
        if !vouch(file) { return file.fixity == nil ? .noStamp : .stampChanged }
        return nil
    }

    /// The reasons, when EVERY detector failed (nothing was checked); nil
    /// when at least one looked or did not apply. "structure: ffprobe not
    /// found; sound: the file's header could not be read: ffprobe not found".
    nonisolated static func everyDetectorFailed(_ runs: [DetectorRun]) -> String? {
        var reasons: [String] = []
        for run in runs {
            guard case .failed(let reason) = run.outcome else { return nil }
            reasons.append("\(IssueDetectors.displayName(run.detector)): \(reason)")
        }
        return reasons.isEmpty ? "nothing was checked" : reasons.joined(separator: "; ")
    }

    /// One file's answer in a line: "No issues found · sound A",
    /// "2 issues (significant): <the worst one> (and 1 more) · sound C",
    /// and " · could not check: sound (<why>)" when a detector failed.
    nonisolated static func words(_ list: IssueList) -> String {
        var said = list.plainHeadline
        if let top = list.issues.first, let worst = list.worst {
            let more = list.count - 1
            said += " (\(worst.rawValue)): \(top.issue.sentence)" + (more > 0 ? " (and \(more) more)" : "")
        }
        if let letter = list.summary(of: IssueDetectors.sound) { said += " \u{00B7} sound \(letter)" }
        let failed = list.checks.compactMap { check -> String? in
            guard case .failed(let reason) = check.outcome else { return nil }
            return "\(IssueDetectors.displayName(check.detector)) (\(reason))"
        }
        // "Could not be checked" already says it when nothing looked.
        if !failed.isEmpty, list.checks.contains(where: { $0.outcome == .looked }) {
            said += " \u{00B7} could not check: " + failed.joined(separator: ", ")
        }
        // The list's own predicate (a detector that looked has not been declared checked): Codex #417-9.
        if list.isPreliminary { said += " \u{00B7} preliminary" }
        return said
    }

    /// The row's summary: one file → its answer in words; several → counts.
    /// "5 checked: 2 with issues (1 broken, 1 minor), 3 with none found; 1
    /// not checked, 1 failed". "N checked" counts only the files that WERE
    /// checked; the refused, failed and stopped ones follow the semicolon.
    /// What the OUTCOME adds, once, when the catalog refused to store some
    /// files' results: they show for this session and are gone at quit.
    /// Empty when every result was stored.
    nonisolated static func sessionOnlyWords(files: Int, why: String?) -> String {
        guard files > 0 else { return "" }
        return " \u{2014} NOT STORED for \(files) file\(files == 1 ? "" : "s"): shown for this session only (\(why ?? "the catalog refused"))"
    }

    nonisolated static func summary(_ outcomes: [Outcome]) -> String {
        if outcomes.count == 1, let only = outcomes.first { return only.words }
        return Tally(outcomes).words
    }

    /// How a job's files ended, counted. (For Rick: a plain struct of counters with one formatter.)
    struct Tally: Equatable {
        /// Checked files with an issue, by their worst one.
        var byWorst: [IssueSeverity: Int] = [:]
        /// Checked, a detector looked, nothing found.
        var none = 0
        /// Checked, but no detector had anything to look at.
        var nothingLooked = 0
        var refused = 0, failed = 0, stopped = 0
        /// A checked file's list is preliminary (IssueList.isPreliminary).
        var preliminary = false

        init(_ outcomes: [Outcome]) {
            for outcome in outcomes {
                switch outcome {
                case let .checked(runs): count(IssueList(runs: runs))
                case .refused: refused += 1
                case .failed: failed += 1
                case .cancelled: stopped += 1
                }
            }
        }

        private mutating func count(_ list: IssueList) {
            preliminary = preliminary || list.isPreliminary
            if let worst = list.worst {
                byWorst[worst, default: 0] += 1
            } else if list.checks.contains(where: { $0.outcome == .looked }) {
                none += 1
            } else {
                nothingLooked += 1
            }
        }

        var withIssues: Int { byWorst.values.reduce(0, +) }
        /// Only the files that WERE checked.
        var checked: Int { withIssues + none + nothingLooked }

        /// "2 with issues (1 broken, 1 minor), 3 with none found".
        var checkedWords: String {
            let breakdown = [IssueSeverity.broken, .significant, .minor]
                .compactMap { severity in byWorst[severity].map { "\($0) \(severity.rawValue)" } }
            let issues = "\(withIssues) with issues" + (breakdown.isEmpty ? "" : " (" + breakdown.joined(separator: ", ") + ")")
            let nothing = nothingLooked > 0 ? ["\(nothingLooked) with nothing to check"] : []
            return ([issues, "\(none) with none found"] + nothing).joined(separator: ", ")
        }

        /// "1 not checked, 1 failed, 1 stopped"; empty when every file was checked.
        var otherWords: String {
            [(refused, "not checked"), (failed, "failed"), (stopped, "stopped")]
                .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        }

        var words: String {
            "\(checked) checked" + (checked > 0 ? ": " + checkedWords : "") + (otherWords.isEmpty ? "" : "; " + otherWords)
                + (preliminary ? " \u{00B7} preliminary" : "")
        }
    }

    /// One videoscan.log line per file — the runs' record until the catalog
    /// has its table: the headline, EVERY issue's sentence, the notes, the
    /// sound letter, the list's "Checked: …" line, each detector's version
    /// and policy, and the digest (prefix).
    nonisolated static func logLine(file: AVSyncSide, outcome: Outcome) -> String {
        let digest = file.digest.map { String($0.prefix(12)) } ?? "-"
        guard case let .checked(runs) = outcome else {
            return "check for issues: \(file.filename) \u{2014} \(outcome.words) [sha256 \(digest)]"
        }
        let list = IssueList(runs: runs)
        var said = list.plainHeadline
        if let worst = list.worst {
            said += " (\(worst.rawValue)): " + list.issues.map(\.issue.sentence).joined(separator: "; ")
        }
        if !list.notes.isEmpty { said += " (noted: " + list.notes.map(\.issue.sentence).joined(separator: "; ") + ")" }
        if let letter = list.summary(of: IssueDetectors.sound) { said += " \u{00B7} sound \(letter)" }
        if list.isPreliminary { said += " \u{00B7} preliminary" }
        let stamps = list.checks.map { "\($0.detector) v\($0.version) policy \($0.policy.isEmpty ? "-" : $0.policy)" }
        return "check for issues: \(file.filename) \u{2014} \(said). \(list.checkedLine)"
            + " [" + (stamps + ["sha256 \(digest)"]).joined(separator: "; ") + "]"
    }

    // MARK: Detail (double-click)

    var detailView: AnyView { AnyView(IssuesCheckJobDetailView(job: self)) }
}

/// The per-file list under the row.
struct IssuesCheckJobDetailView: View {
    @ObservedObject var job: IssuesCheckJob

    var body: some View {
        // LazyVStack: a whole-selection job can list thousands of files.
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(job.items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.file.filename)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // The colour is a dot; the words stay readable (yellow text cannot be read on white).
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Circle().fill(Self.color(item.outcome)).frame(width: 7, height: 7)
                        Text(item.outcome?.words ?? "waiting\u{2026}")
                            .font(.callout)
                            .foregroundStyle(item.outcome == nil ? Color.secondary : Color.primary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("mfo.checkIssues.detail")
    }

    /// The dot: the worst issue's colour; grey for a file with none (not
    /// green: nothing found by preliminary detectors is not a clean bill),
    /// for one not checked, and for a tool failure (red is the FILE's colour).
    static func color(_ outcome: IssuesCheckJob.Outcome?) -> Color {
        let grey = Color.secondary.opacity(0.4)
        guard case let .checked(runs)? = outcome else { return grey }
        return IssuesSectionModel.color(IssueList(runs: runs).worst) ?? grey
    }
}
