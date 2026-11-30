// SoundGradeJob.swift
// ONE SENTENCE: the one engine of "Check Sound Quality" (CLAUDE.md rule 4) —
// for each selected file, decode its sound once (SoundGradeProbe.grade, the
// same decode Check Media's Full tier runs) and say the grade, A / B / C,
// with the findings that produced it.
//
// Design: docs/design/sound_grade.md §6 (the verb), §8 (the log). An MFO job
// (rule 5): a row with progress, Pause/Stop, a per-file detail on
// double-click, START from the Center, one log line per file, and the OUTCOME
// line the Center writes at the terminal transition. Same shape as AVSyncJob,
// with one file per item instead of a pair.
//
// It reads, never writes media: ffmpeg opens the file read-only and pipes
// the samples. Every check that can say no runs before the first read: the
// file must carry a whole-file SHA-256 (identity is the digest — the grade is
// keyed by it), must be reachable, must still be the size the catalog knows,
// and the stamp its digest was taken under must still describe it (the same
// vouch Check A/V Sync uses, #523). Its size and modification date are taken
// again after the read; a file that changed while it was read gives no grade
// ("refuse rather than guess").
//
// ORDER: files are read one after the other, each under its own volume's
// gate — the gate is taken per file and released before the next, so another
// job waiting for the drive gets its turn between files. (Reading files on
// different drives together is a later stage: design §11.)
//
// Pause: the pause coordinator's ProcessControl SIGSTOPs the live ffmpeg
// child, and the stall watchdog is held while paused. Stop cancels the task;
// ProcessRunner kills the child.
//
// MAIN ACTOR: no file-system call runs on it. The checks that can say no
// (stat, the stamp's lstat) and the stat after the read run in `preflight` /
// `stamp`, off the main actor, and are awaited — a sleeping drive answers in
// seconds, and the UI must not wait for it. Each await is also where the job
// yields, so a long run of refused files (10,000 rows with no fingerprint)
// leaves the window live and Stop takes effect at the next file.
//
// WATCHDOG: kicked by every sign of life from the decode — a progress
// fraction, or a bare "still decoding" (nil) when the file states no length
// or the decode has passed it (AVSyncJob's reader does the same).
//
// MEMORY: nothing of the media is buffered here — the probe streams the
// decode (O(channels) state). The job keeps one Outcome per file: a
// SoundGradeReport of about 2–6 KB each, so a 10,000-file selection holds
// ≈ 60 MB at worst on the job row until it is cleared; the session store
// beside it is capped (SoundGradeResultStore.cap).
//
// (For Rick: `@MainActor final class` ≈ a C++ object whose methods all run on
// the UI thread; the `await`s are where it yields while ffmpeg works.)

import Combine
import Foundation
import os
import SwiftUI
import VideoScanCore

private let soundGradeLog = Logger(subsystem: "Rick-Breen.VideoScan", category: "fileOps")

@MainActor
final class SoundGradeJob: @MainActor MediaFileOperationJob, MediaFileOperationOwnDetail {

    enum Outcome: Sendable, Equatable {
        /// The decode ran to its end: a letter with its findings, or "not
        /// graded" with the reason (no sound track, silent throughout).
        case graded(SoundGradeReport)
        /// A gate said no before anything was read (or the file changed).
        case refused(String)
        case failed(String)
        case cancelled

        var words: String {
            switch self {
            case let .graded(report): return report.quality.sentence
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

    /// Test seam. Production: SoundGradeProbe.grade (one ffmpeg decode).
    /// The progress callback takes the file's fraction, or nil for "alive,
    /// no fraction to give" (no stated length, or past it).
    typealias Grader = @Sendable (String, ProcessControl, @escaping @Sendable (Double?) -> Void) async throws
        -> Result<SoundGradeReport, CheckMediaSkip>

    /// What the file system said of a file before it is read: why it is
    /// refused, or its size and date to compare after the read.
    struct Preflight: Sendable, Equatable {
        let refusal: String?
        let stamp: AVSyncJob.FileStamp?
    }

    nonisolated static func realGrader(policy: SoundGradePolicy) -> Grader {
        { path, control, progress in
            try await SoundGradeProbe.grade(path: path, policy: policy, control: control, progress: progress)
        }
    }

    let id = UUID()
    let kind: MediaFileOperationKind = .gradeSound
    let startedAt = Date()
    let policy: SoundGradePolicy

    @Published private(set) var items: [Item]
    @Published private(set) var state: MediaFileOperationState = .running
    @Published private(set) var finishedAt: Date?
    @Published private(set) var fraction: Double = 0
    @Published private(set) var status = "Starting\u{2026}"
    @Published private(set) var waitingForVolumeLabel: String?
    private(set) var wasRefused = false

    private let store: SoundGradeResultStore
    private let grader: Grader
    private let stat: AVSyncJob.Stat
    private let vouch: AVSyncJob.Vouch
    /// The volume gates for the one path about to be read.
    private let gatesFor: ([String]) -> [MediaVolumeGate]
    private let pauseCoordinator = JobPauseCoordinator()
    private var stallMonitor: StallMonitor?
    private var stallReason: String?
    private var wasCancelled = false
    /// The run task — internal so tests can await it.
    private(set) var task: Task<Void, Never>?

    init(files: [AVSyncSide], store: SoundGradeResultStore, policy: SoundGradePolicy = .default,
         gatesFor: @escaping ([String]) -> [MediaVolumeGate] = { _ in [] },
         grader: Grader? = nil, stat: @escaping AVSyncJob.Stat = AVSyncJob.realStat,
         vouch: @escaping AVSyncJob.Vouch = AVSyncJob.realVouch) {
        items = files.map { Item(file: $0, outcome: nil) }
        self.store = store
        self.policy = policy
        self.gatesFor = gatesFor
        self.grader = grader ?? Self.realGrader(policy: policy)
        self.stat = stat
        self.vouch = vouch
    }

    /// True while the stall watchdog is running (tests: never while queued
    /// for a volume gate, never while paused).
    var isWatchingForStall: Bool { stallMonitor?.isRunningForTesting ?? false }

    // MARK: MediaFileOperationJob

    var title: String {
        guard let first = items.first else { return "Check Sound Quality" }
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
        soundGradeLog.info("check sound quality paused: \(self.title, privacy: .public)")
    }

    func resume() {
        guard pauseCoordinator.resume() else { return }
        objectWillChange.send()
        soundGradeLog.info("check sound quality resumed: \(self.title, privacy: .public)")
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
            let outcome = await grade(items[index].file, index: index)
            items[index].outcome = outcome
            appLog.write(Self.logLine(file: items[index].file, outcome: outcome, policy: policy))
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
        stallMonitor?.stop()
        stallMonitor = nil
        waitingForVolumeLabel = nil
        if let stallReason {
            state = .failed(message: stallReason)
        } else if wasCancelled {
            state = .cancelled
        } else {
            let outcomes = items.compactMap(\.outcome)
            wasRefused = !outcomes.isEmpty && outcomes.allSatisfy { if case .refused = $0 { true } else { false } }
            let summary = Self.summary(outcomes)
            if outcomes.contains(where: { if case .graded = $0 { true } else { false } }) || outcomes.isEmpty {
                state = .finished(summary: summary)
            } else {
                state = .failed(message: summary)
            }
        }
        fraction = 1
        finishedAt = Date()
    }

    /// One file: refuse before reading; read it under its volume's gate;
    /// refuse if it changed meanwhile; keep the grade.
    private func grade(_ file: AVSyncSide, index: Int) async -> Outcome {
        let before = await Self.preflight(file, stat: stat, vouch: vouch)
        if let why = before.refusal { return .refused(why) }
        if Task.isCancelled || wasCancelled { return .cancelled }
        status = Self.readingStatus(file, index: index, of: items.count, fraction: 0)
        let monitor = StallMonitor(label: "check sound quality \(file.filename)") { [weak self] silent in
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
        do {
            let result = try await withGates(gatesFor([file.path])[...]) { [grader] in
                await beginWatching()
                return try await grader(file.path, control, onProgress)
            }
            try Task.checkCancellation()
            guard await Self.stamp(file.path, stat: stat) == before.stamp else {
                return .refused("the file changed while it was being read")
            }
            switch result {
            case let .failure(skip):
                return .failed(skip.reason)
            case let .success(report):
                store.record(report, digest: file.digest, filename: file.filename)
                return .graded(report)
            }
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

    /// Called from ffmpeg's reader thread. Any call is a sign of life (the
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
        appLog.write("check sound quality watchdog: \(title) stalled \(Int(silentFor))s; stopping")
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
        if let why = refusal(file, stat: stat, vouch: vouch) { return Preflight(refusal: why, stamp: nil) }
        return Preflight(refusal: nil, stamp: stat(file.path))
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
        if file.digest == nil {
            return "\(file.filename) has no whole-file fingerprint yet \u{2014} run Full Hashes first"
        }
        guard let stamp = stat(file.path) else {
            return "\(file.filename) is not reachable \u{2014} connect its drive"
        }
        if stamp.size != file.sizeBytes {
            return "\(file.filename) changed since it was catalogued (\(stamp.size) bytes, catalog says \(file.sizeBytes))"
        }
        // The digest is evidence only while its stamp still describes the
        // file (device, inode, size, mtime, ctime) — the #523 precedent.
        if !vouch(file) {
            return "\(file.filename) may have changed since its whole-file fingerprint was taken \u{2014} run Full Hashes again"
        }
        return nil
    }

    /// The row's summary: one file → its grade in words; several → counts.
    nonisolated static func summary(_ outcomes: [Outcome]) -> String {
        if outcomes.count == 1, let only = outcomes.first { return only.words }
        var letters: [SoundGrade: Int] = [:]
        var notGraded = 0, refused = 0, failed = 0, stopped = 0
        for outcome in outcomes {
            switch outcome {
            case let .graded(report):
                if let grade = report.quality.grade { letters[grade, default: 0] += 1 } else { notGraded += 1 }
            case .refused: refused += 1
            case .failed: failed += 1
            case .cancelled: stopped += 1
            }
        }
        var parts = SoundGrade.allCases.map { "\(letters[$0] ?? 0) \($0.rawValue)" } + ["\(notGraded) not graded"]
        if refused > 0 { parts.append("\(refused) not checked") }
        if failed > 0 { parts.append("\(failed) failed") }
        if stopped > 0 { parts.append("\(stopped) stopped") }
        return "\(outcomes.count) checked: " + parts.joined(separator: ", ")
    }

    /// One videoscan.log line per file: the grade (or why there is none),
    /// every finding's sentence, the analyzer and policy that judged it and
    /// the digest (prefix) — the grade's record until the catalog has its
    /// table.
    nonisolated static func logLine(file: AVSyncSide, outcome: Outcome, policy: SoundGradePolicy) -> String {
        var analyzer = SoundGradeReport.currentAnalyzerVersion, identity = policy.identity
        let said: String
        if case let .graded(report) = outcome {
            analyzer = report.analyzerVersion
            identity = report.policyIdentity
            said = gradeWords(report.quality)
        } else {
            said = outcome.words
        }
        let digest = file.digest.map { String($0.prefix(12)) } ?? "-"
        return "check sound quality: \(file.filename) \u{2014} \(said)"
            + " [analyzer v\(analyzer), policy \(identity), sha256 \(digest)]"
    }

    /// "grade B — <every finding, '; ' between>", "grade A — nothing found",
    /// or Core's "not graded: <reason>" — then " (noted: <every fact that
    /// was heard or not judged, in the report's order: a tolerated quiet
    /// stretch, a quiet or steady file, a stray break, timing not judged>)"
    /// when there are any (`SoundQualityReport.logNotes`), and
    /// " · track 1 of N" when only the first of several sound tracks was
    /// heard.
    nonisolated static func gradeWords(_ quality: SoundQualityReport) -> String {
        guard let grade = quality.grade else { return quality.sentence }
        let findings = quality.findings.isEmpty ? "nothing found" : quality.findings.map(\.sentence).joined(separator: "; ")
        let notes = quality.logNotes
        let noted = notes.isEmpty ? "" : " (noted: " + notes.joined(separator: "; ") + ")"
        return quality.withTrackNote("grade \(grade.rawValue) \u{2014} \(findings)\(noted)")
    }

    // MARK: Detail (double-click)

    var detailView: AnyView { AnyView(SoundGradeJobDetailView(job: self)) }
}

/// The per-file list under the row.
struct SoundGradeJobDetailView: View {
    @ObservedObject var job: SoundGradeJob

    var body: some View {
        // LazyVStack: a whole-selection job can list thousands of files.
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(job.items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.file.filename)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(item.outcome?.words ?? "waiting\u{2026}")
                        .font(.callout)
                        .foregroundStyle(Self.color(item.outcome))
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("mfo.soundGrade.detail")
    }

    static func color(_ outcome: SoundGradeJob.Outcome?) -> Color {
        guard let outcome else { return .secondary }
        switch outcome {
        case let .graded(report): return SoundGradeLine.tint(report.quality.grade)
        case .refused, .cancelled: return .secondary
        case .failed: return .red
        }
    }
}
