// SoundGradeReview2Tests.swift — the second reviewer round on Sound Grade
// (app side), adopted from the reviewer's file. Each test names what it pins.
// Numbers a test measures are printed with the prefix SG2NUM.

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

private final class SG2Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// Worst time the main queue took to answer a ping (main-actor starvation).
/// A ping still waiting when `stop()` is called counts for as long as it has
/// waited: without that, a test that asks right as the main thread comes free
/// can read "5 ms" for a 4 s hold (seen: the answer raced the ping's return).
private final class SG2MainStallProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var worst = 0.0
    private var stopped = false
    /// When the ping now waiting on the main queue was sent (uptime ns).
    private var waitingSince: UInt64?

    func start() {
        Thread.detachNewThread { [self] in
            while !isStopped {
                let t0 = DispatchTime.now().uptimeNanoseconds
                setWaiting(t0)
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { sem.signal() }
                sem.wait()
                note(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
                usleep(2_000)
            }
        }
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    private func setWaiting(_ t: UInt64) { lock.lock(); waitingSince = t; lock.unlock() }
    private func note(_ s: Double) { lock.lock(); worst = max(worst, s); waitingSince = nil; lock.unlock() }
    func stop() -> Double {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if let waitingSince {
            worst = max(worst, Double(DispatchTime.now().uptimeNanoseconds - waitingSince) / 1e9)
        }
        return worst
    }
}

private func sg2Say(_ line: String) {
    print("SG2NUM \(line)")
}

// MARK: - Truth (real ffmpeg)

@Suite("SG2 review — truth, real ffmpeg", .serialized)
struct SoundGradeReview2TruthTests {
    typealias M = SoundFaultMatrix
    static let b = SoundGradeProbeTests.bright
    static let left = "\(M.left)\(b)", right = "\(M.right)\(b)"

    static let quietFaults: [String: String] = [
        "right channel dies halfway": "\(left)|\(M.gated(right, "gte(t,15)"))",
        "right channel out for 12 s mid-file": "\(left)|\(M.gated(right, "between(t,9,21)"))",
        "both channels die halfway": "\(M.gated(left, "gte(t,15)"))|\(M.gated(right, "gte(t,15)"))",
        "both channels out for 12 s mid-file": "\(M.gated(left, "between(t,9,21)"))|\(M.gated(right, "between(t,9,21)"))",
    ]

    /// PINS SoundGradeProbe.swift:19-43 (`measurements(from:)` drops
    /// report.allQuiet / oneSidedQuiet / silentPassages) and so
    /// SoundGradeResultStore.swift:101 ("A — nothing found").
    /// The SAME decode makes Check Media's Sound-continuity row a Warning.
    @Test("sound that stops (one side or both) is never 'A — nothing found' while Check Media warns on the same decode",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)),
          arguments: ["right channel dies halfway", "right channel out for 12 s mid-file",
                      "both channels die halfway", "both channels out for 12 s mid-file"])
    func soundThatStops(_ name: String) async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let expr: String = try #require(Self.quietFaults[name])
        let fault = M.Fault(name: name, expr: expr, expect: .flagged(.soundContinuity))
        let path = try M.generate(fault, .mov, into: dir)
        let facts = try await CheckMediaProbe.facts(path: path).get()
        let continuity = try await CheckMediaProbe.soundContinuity(path: path, facts: facts)
        let row = CheckMediaRules.checkSoundContinuity(continuity, facts: facts)
        try #require(row.verdict.rank >= MediaCheckVerdict.warning.rank, "precondition: Check Media warns — \(row.sentence)")
        let report = try await SoundGradeProbe.grade(path: path).get()
        let line = SoundGradeResultStore.line(for: report)
        sg2Say("stops '\(name)': checkMedia=\(row.sentence) | soundGrade=\(line) | findings=\(report.quality.findings.map(\.sentence))")
        #expect(report.quality.grade != .a, "Check Media: \"\(row.sentence)\" — Sound Grade: \"\(line)\"")
        #expect(line != "A \u{2014} nothing found")
    }

    /// PINS SoundGradeProbe.swift:64-83 (`grade(path:)` runs the continuity
    /// decode only; Check Media Full also runs VerifyAudioProbe.diagnose and
    /// Promote's gate refuses this file as "unchecked").
    @Test("10 % of the file's bytes zeroed mid-file is never 'A — nothing found'",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)),
          arguments: [M.Container.mp4, .mkv, .mxf, .avi])
    func zeroedBytes(_ c: M.Container) async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = M.Fault(name: "zeroed", expr: "\(Self.left)|\(Self.right)", damage: .zerosTenPercentMid,
                            expect: .refused(.unchecked))
        let path = try M.generate(fault, c, into: dir)
        let result = try await SoundGradeProbe.grade(path: path)
        guard case let .success(report) = result else {
            sg2Say("zeroed \(c.rawValue): failed (good) \(result)"); return
        }
        let line = SoundGradeResultStore.line(for: report)
        sg2Say("zeroed \(c.rawValue): \(line) | \(report.quality.findings.map(\.sentence))")
        #expect(report.quality.grade != .a, "\(c.rawValue): a file with 10 % of its bytes zeroed reads \"\(line)\"")
    }

    /// PINS CheckMediaProbe+SoundContinuity.swift:33 (`-map 0:a:0`) as used by
    /// SoundGradeProbe.swift:76, and SoundGradeResultStore.swift:97-128 (the
    /// line and the tooltip never say only the first of N tracks was heard).
    @Test("two sound tracks, the second clipped: the words say only the first track was graded",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func secondTrackUnheard() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("test_sg2_two_tracks.mov").path
        let clipped = "clip(8*(\(M.left))\\,-1\\,1)|clip(8*(\(M.right))\\,-1\\,1)"
        try CleanupTestMedia.runFFmpeg(
            ["-f", "lavfi", "-i", "aevalsrc=\(Self.left)|\(Self.right):s=48000:d=30",
             "-f", "lavfi", "-i", "aevalsrc=\(clipped):s=48000:d=30",
             "-map", "0:a:0", "-map", "1:a:0", "-c:a", "pcm_s16le"], output: out)
        let facts = try await CheckMediaProbe.facts(path: out).get()
        try #require(facts.audioStreams.count == 2)
        let report = try await SoundGradeProbe.grade(path: out).get()
        let line = SoundGradeResultStore.line(for: report)
        let entry = SoundGradeResultStore.Entry(
            key: .init(digest: "x", analyzerVersion: report.analyzerVersion, policyIdentity: report.policyIdentity),
            report: report, filename: "two.mov", measuredAt: Date())
        let help = SoundGradeResultStore.help(for: entry)
        let log = IssuesCheckJob.logLine(file: IssuesCheckJobFixture.file("two.mov"),
                                         outcome: .checked([SoundIssueAdapter.run(report)]))
        sg2Say("two tracks: line=\(line) | log=\(log)")
        let saysSo = [line, help, log].contains { $0.localizedCaseInsensitiveContains("track") }
            || report.quality.facts.contains { $0.sentence.localizedCaseInsensitiveContains("track") }
        #expect(saysSo, "shown: \"\(line)\" — the clipped second track was never read and nothing says so")
        // The exact words, in all three places (the fix): the line, the tooltip, the log.
        #expect(line == "A \u{2014} nothing found (preliminary) \u{00B7} track 1 of 2")
        #expect(help.contains("Also noted: Sound track 1 of 2 graded; the others were not listened to"))
        #expect(log.hasPrefix("check for issues: two.mov \u{2014} No issues found"
                              + " (noted: Sound track 1 of 2 graded; the others were not listened to) \u{00B7} sound A"))
        #expect(report.quality.facts.map(\.kind) == [SoundFact.firstTrackOnly])
        #expect(report.measurements?.soundTrackCount == 2)
    }
}

// MARK: - Job (no ffmpeg)

@MainActor
@Suite("SG2 review — the job", .serialized)
struct SoundGradeReview2JobTests {
    typealias J = IssuesCheckJobFixture
    typealias F = SoundGradeFixture

    /// PINS IssuesCheckJob.swift (was SoundGradeJob.swift:222-224) (`refusal(file, stat:, vouch:)` and
    /// `stat(file.path)` inside the @MainActor `grade`) and :244 (the
    /// after-read stat): file-system calls on the UI thread. A sleeping drive
    /// answers stat in seconds; the mount table (the menu's check) says it is
    /// connected. (Inherited from AVSyncJob.swift:255-256/272.)
    @Test("the job never stats a file (or asks the stamp) on the main thread")
    func noFileSystemCallsOnMain() async throws {
        let center = MediaFileOperationsCenter()
        let statOnMain = SG2Flag(), vouchOnMain = SG2Flag(), calls = SG2Flag()
        let stat: AVSyncJob.Stat = { path in
            calls.bump()
            if Thread.isMainThread { statOnMain.bump() }
            return J.steadyStat(path)
        }
        let vouch: AVSyncJob.Vouch = { _ in
            if Thread.isMainThread { vouchOnMain.bump() }
            return true
        }
        let job = try #require(center.startIssuesCheck(files: [J.file("clip.mov")], checker: J.checker(), stat: stat, vouch: vouch))
        await job.task?.value
        try #require(calls.count >= 2)
        #expect(statOnMain.count < 1, "\(statOnMain.count) of \(calls.count) stat calls ran on the main thread")
        #expect(vouchOnMain.count < 1, "the stamp check (lstat) ran on the main thread")
    }

    /// PINS IssuesCheckJob.swift `run()` (was SoundGradeJob.swift:185-193): a refused file returns
    /// without one suspension, so N refusals are one unbroken main-actor run
    /// (N stats, N log writes, N copies of the @Published items array).
    @Test("10,000 selected files that are all refused: the main thread answers within 250 ms throughout",
          .timeLimit(.minutes(3)))
    func tenThousandRefusedDoNotHoldTheMainThread() async throws {
        let center = MediaFileOperationsCenter()
        let files = (0..<10_000).map { J.file("f\($0).mov", digest: nil) }
        let probe = SG2MainStallProbe()
        let clock = ContinuousClock(), started = clock.now
        probe.start()
        let job = try #require(center.startIssuesCheck(files: files, checker: J.checker(), stat: J.steadyStat, vouch: J.vouched))
        await job.task?.value
        let worst = probe.stop()
        sg2Say("10,000 refused: wall \(clock.now - started), worst main-thread stall \(String(format: "%.3f", worst)) s")
        #expect(job.wasRefused)
        #expect(worst < 0.25, "the main thread did not answer for \(String(format: "%.2f", worst)) s")
    }

    /// The fix for the test above, taken to its purpose: Stop must WORK
    /// during a long run of refusals (before: `cancel()` could not run until
    /// all 10,000 were done — the main actor never came free).
    @Test("Stop during 10,000 refusals ends the job early: the rest read 'stopped', and the main thread stayed live",
          .timeLimit(.minutes(3)))
    func stopDuringRefusals() async throws {
        let center = MediaFileOperationsCenter()
        let files = (0..<10_000).map { J.file("f\($0).mov", digest: nil) }
        let probe = SG2MainStallProbe()
        probe.start()
        let job = try #require(center.startIssuesCheck(files: files, checker: J.checker(), stat: J.steadyStat, vouch: J.vouched))
        await J.until("the first refusals land") { job.items[20].outcome != nil }
        job.cancel()
        await job.task?.value
        let worst = probe.stop()
        let refused = job.items.filter { if case .refused = $0.outcome { true } else { false } }.count
        let stopped = job.items.filter { $0.outcome == .cancelled }.count
        sg2Say("Stop during 10,000 refusals: \(refused) refused, \(stopped) stopped, worst main-thread stall \(String(format: "%.3f", worst)) s")
        #expect(job.state == .cancelled && job.finishedAt != nil)
        #expect(refused >= 21 && refused < 10_000 && refused + stopped == 10_000, "\(refused) refused, \(stopped) stopped")
        #expect(stopped > 5_000, "Stop took effect promptly: \(stopped) of 10,000 never checked")
        #expect(worst < 0.25, "the main thread did not answer for \(String(format: "%.2f", worst)) s")
        #expect(!job.wasRefused && center.soundGrades.isEmpty)
    }

    @Test("SCALE: 10,000 files graded by a fake grader — the main thread stays live and the store holds its cap",
          .timeLimit(.minutes(5)))
    func tenThousandGraded() async throws {
        let center = MediaFileOperationsCenter()
        let files = (0..<10_000).map { J.file("f\($0).mov", digest: F.digest(50_000 + $0)) }
        let probe = SG2MainStallProbe()
        let clock = ContinuousClock(), started = clock.now
        probe.start()
        let job = try #require(center.startIssuesCheck(files: files, checker: J.checker(), stat: J.steadyStat, vouch: J.vouched))
        await job.task?.value
        let worst = probe.stop()
        sg2Say("10,000 graded (fake): wall \(clock.now - started), worst main-thread stall \(String(format: "%.3f", worst)) s")
        #expect(center.soundGrades.count == SoundGradeResultStore.cap)
        #expect(center.issueRuns.revision == 10_000, "every file's runs were kept (the session keeper holds its cap)")
        #expect(worst < 0.25, "the main thread did not answer for \(String(format: "%.2f", worst)) s")
    }

    /// PINS CheckMediaProbe+SoundContinuity.swift:111-119 (ProgressMeter) as
    /// the ONLY kick of the job's watchdog (IssuesCheckJob.progress; was SoundGradeJob.swift:267-268):
    /// no kick when the header states no length, none once the decode passes
    /// the stated length. AVSyncJob's reader takes `Double?` and ticks with
    /// nil (AVSyncJob.swift:84, 419-421) — the copy lost that.
    @Test("a decode that is alive kicks the watchdog even when the length is unknown or exceeded")
    func livenessWithoutALength() {
        let unknown = SG2Flag(), past = SG2Flag()
        let a = CheckMediaProbe.ProgressMeter(totalSeconds: 0, report: { _ in unknown.bump() })
        for s in 1...600 { a.note(Double(s)) }
        let b = CheckMediaProbe.ProgressMeter(totalSeconds: 10, report: { _ in past.bump() })
        for s in 1...10 { b.note(Double(s)) }
        let atEnd = past.count
        for s in 11...600 { b.note(Double(s)) }
        #expect(unknown.count >= 1, "600 s of decoded sound, header states no length: the watchdog was never kicked")
        #expect(past.count > atEnd, "590 s decoded past the stated length: the watchdog was never kicked again")
    }

    @Test("the meter says a fraction when it has one and 'alive' (nil) otherwise, about once per decoded second")
    func meterFractionAndAlive() {
        let fractions = SG2Flag(), alive = SG2Flag()
        let reporter = CheckMediaProbe.ProgressMeter.reporter(fraction: { _ in fractions.bump() }, alive: { alive.bump() })
        let meter = CheckMediaProbe.ProgressMeter(totalSeconds: 100, report: reporter)
        for tenth in 1...1_000 { meter.note(Double(tenth) / 10) }          // 0.1 … 100 s: a fraction every 0.5 %
        let atEnd = fractions.count
        // About 200 (one per 0.5 %; a step can land a hair under 0.005 in floating point and wait for the next).
        #expect((150...201).contains(atEnd) && alive.count < 1, "\(atEnd) fractions, \(alive.count) alive")
        for tenth in 1_001...1_600 { meter.note(Double(tenth) / 10) }      // 60 s past the stated length
        #expect(fractions.count <= atEnd + 1 && (58...61).contains(alive.count),
                "\(fractions.count) fractions, \(alive.count) alive")
        #expect(CheckMediaProbe.ProgressMeter.reporter(fraction: nil, alive: nil) == nil, "nobody listening: no reporter")
        // Only a fraction listener (Check Media's progress bar): 'alive' goes nowhere and nothing breaks.
        let only = SG2Flag()
        let bar = CheckMediaProbe.ProgressMeter(totalSeconds: 0, report: CheckMediaProbe.ProgressMeter.reporter(
            fraction: { _ in only.bump() }, alive: nil))
        for s in 1...50 { bar.note(Double(s)) }
        #expect(only.count < 1, "no stated length: no fraction is invented")
    }
}

// MARK: - Engine (no ffmpeg)

@Suite("SG2 review — the engine")
struct SoundGradeReview2EngineTests {
    typealias PCM = SoundGradeTestPCM

    /// PINNED SoundContinuity.swift's `private let spectrum: SoundSpectrum`
    /// in a copyable struct: a copy of the analyzer shared the one tracker
    /// (the reviewer's test: the original heard 5 s, its spectrum said 10 s).
    ///
    /// The fix is a COMPILE-TIME guarantee, so the reviewer's test cannot be
    /// written any more: the analyzer is `~Copyable`, and
    ///     var b = a          // a move
    ///     b.consume(five)
    ///     a.finish()         // error: 'a' used after consume
    /// does not compile. What can still be tested: the declaration (a
    /// sensor), that a MOVED analyzer carries its whole state with it, and
    /// that two analyzers share nothing.
    @Test("the analyzer cannot be copied: it is declared ~Copyable (a copy shared one spectrum tracker)")
    func analyzerIsNotCopyable() throws {
        let source = SourceTree.strippingComments(try SourceTree.appSource(named: "SoundContinuity.swift"))
        #expect(source.contains("struct SoundContinuityAnalyzer: ~Copyable {"))
        #expect(source.contains("final class SoundContinuityTally"), "the one owner that is shared across threads is a class")
    }

    @Test("a moved analyzer carries all it heard, and two analyzers share nothing")
    func moveKeepsStateAndAnalyzersAreIndependent() {
        let five = PCM.stereo(seconds: 5)
        var a = SoundContinuityAnalyzer(channels: 2, sampleRate: 48_000)
        a.consume(five)
        var moved = a                       // not a copy: `a` is gone from here on
        moved.consume(five)
        var other = SoundContinuityAnalyzer(channels: 2, sampleRate: 48_000)
        other.consume(five)
        let ten = moved.finish(), alone = other.finish()
        #expect(abs(ten.seconds - 10) < 0.01 && abs((ten.spectrum?.analyzedSeconds ?? -1) - 10) < 0.2)
        #expect(abs(alone.seconds - 5) < 0.01)
        #expect(abs((alone.spectrum?.analyzedSeconds ?? -1) - 5) < 0.2,
                "it heard 5 s; its spectrum says \(alone.spectrum?.analyzedSeconds ?? -1) s")
    }

    /// The pass feeds the spectrum through Core's feed(s32le:) (no [Int32]
    /// allocated per pipe chunk). One minute of sound in 64 KB chunks: the
    /// pass's spectrum equals a stand-alone tracker fed the same bytes
    /// either way. Memory: 23 MB of generated PCM, freed with the test.
    @Test("the pass's spectrum equals a stand-alone tracker fed the same bytes, by either door",
          .timeLimit(.minutes(5)))
    func spectrumFeedEquivalence() {
        let ten = PCM.stereo(seconds: 10)
        var data = Data(capacity: ten.count * 6)
        for _ in 0..<6 { data.append(ten) }
        let chunk = 65_536
        let clock = ContinuousClock()

        var t = clock.now
        let report = PCM.analyze(data, chunk: chunk)
        let whole = clock.now - t

        // The feed as it was written before (one [Int32] per chunk).
        t = clock.now
        let s1 = SoundSpectrum(channels: 2, sampleRate: 48_000)
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunk, data.count)
            let n = end - offset
            var samples = [Int32](repeating: 0, count: n / 4)
            samples.withUnsafeMutableBytes { target in
                data.withUnsafeBytes { raw in
                    target.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + n / 4 * 4)]))
                }
            }
            samples.withUnsafeBufferPointer { s1.feed(interleavedS32: $0) }
            offset = end
        }
        let r1 = s1.finish()
        let copied = clock.now - t

        // Core's raw-bytes door, as the pass now feeds it.
        t = clock.now
        let s2 = SoundSpectrum(channels: 2, sampleRate: 48_000)
        offset = 0
        while offset < data.count {
            let end = min(offset + chunk, data.count)
            data.withUnsafeBytes { raw in s2.feed(s32le: UnsafeRawBufferPointer(rebasing: raw[offset..<end])) }
            offset = end
        }
        let r2 = s2.finish()
        let rawDoor = clock.now - t

        sg2Say("1 min 48k stereo (\(data.count / 1_000_000) MB), this build config: continuity pass WITH spectrum \(whole);"
               + " spectrum alone by per-chunk [Int32] \(copied); by feed(s32le:) \(rawDoor)")
        #expect(report.spectrum == r1, "the pass's spectrum equals a stand-alone tracker fed the same samples")
        #expect(r1 == r2, "feed(s32le:) gives the same answer as the per-chunk [Int32] copy")
        #expect(abs((report.spectrum?.analyzedSeconds ?? 0) - 60) < 0.2)
    }
}

// MARK: - Stop, Pause and the watchdog against a REAL ffmpeg (characterization)

@MainActor
@Suite("SG2 review — Stop / Pause / stall with real ffmpeg", .serialized)
struct SoundGradeReview2RealStopTests {
    typealias J = IssuesCheckJobFixture

    static func pids(matching needle: String) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", needle]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out.split(separator: "\n").map(String.init)
    }

    static func processState(_ pid: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "state=", "-p", pid]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return "" }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A long file: one hour of stereo FLAC (small on disk, slow enough to catch mid-read).
    static func longFile(in dir: URL, name: String) throws -> AVSyncSide {
        let out = dir.appendingPathComponent(name).path
        try CleanupTestMedia.runFFmpeg(
            ["-f", "lavfi", "-i", "aevalsrc=\(SoundGradeReview2TruthTests.left)|\(SoundGradeReview2TruthTests.right):s=48000:d=3600",
             "-c:a", "flac"], output: out)
        let size = ((try FileManager.default.attributesOfItem(atPath: out))[.size] as? NSNumber)?.int64Value ?? 0
        return AVSyncSide(recordID: UUID(), filename: name, path: out, sizeBytes: size, durationSeconds: 3_600,
                          digest: String(repeating: "d", count: 64))
    }

    enum Ending: String, CaseIterable, Sendable { case stop, stopWhilePaused, stall }

    @Test("mid-read with real ffmpeg: Pause stops the child, and Stop / Stop-while-paused / a stall kill it, keep nothing, free the drive",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)), arguments: Ending.allCases)
    func realEnding(_ ending: Ending) async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg2")
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "test_sg2_long_\(UUID().uuidString.prefix(8)).flac"
        let file = try Self.longFile(in: dir, name: name)
        let gate = MediaVolumeGate(root: "/Volumes/Test", label: "Test", semaphore: AsyncSemaphore(limit: 1))
        let store = SoundGradeResultStore(), runs = IssueRunStore()
        let second = J.file("never.mov", digest: SoundGradeFixture.digest(2))
        // The fixture's files carry no fingerprint stamp: the verb's own vouch would refuse them (Codex #417-1).
        let job = IssuesCheckJob(files: [file, second], store: runs, soundGrades: store, gatesFor: { _ in [gate] },
                                 vouch: J.vouched)
        job.start()
        await J.until("real progress arrives") { job.fraction > 0.01 }
        let children = Self.pids(matching: name)
        try #require(!children.isEmpty, "no ffmpeg child found for \(name)")

        if ending == .stopWhilePaused {
            job.pause()
            try await Task.sleep(for: .milliseconds(300))
            let before = job.fraction
            try await Task.sleep(for: .milliseconds(700))
            #expect(job.fraction == before, "a paused read made progress")
            #expect(children.allSatisfy { Self.processState($0).hasPrefix("T") }, "the child is not stopped: \(children.map(Self.processState))")
            #expect(!job.isWatchingForStall)
        }
        switch ending {
        case .stop, .stopWhilePaused: job.cancel()
        case .stall: job.handleStall(silentFor: 300)
        }
        await job.task?.value
        for _ in 0..<200 where !Self.pids(matching: name).isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.pids(matching: name).isEmpty, "ffmpeg outlived the job")
        #expect(store.isEmpty && runs.revision == 0, "nothing may be kept")
        #expect(job.items.map(\.outcome) == [.cancelled, .cancelled], "\(job.items.map { $0.outcome?.words ?? "-" })")
        #expect(job.fraction == 1 && job.finishedAt != nil && !job.isWatchingForStall)
        if ending == .stall {
            guard case let .failed(message) = job.state else { Issue.record("expected failed: \(job.state)"); return }
            #expect(message.hasPrefix("Stalled \u{2014} no progress for 300s."), "\(message)")
        } else {
            #expect(job.state == .cancelled)
        }
        let free = SG2Flag()
        let taker = Task { try await gate.semaphore.wait(); free.bump() }
        await J.until("the drive is free") { free.count == 1 }
        taker.cancel()
    }
}
