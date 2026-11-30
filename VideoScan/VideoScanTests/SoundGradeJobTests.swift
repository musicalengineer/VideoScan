// SoundGradeJobTests.swift — Check Sound Quality's one job (docs/design/
// sound_grade.md §6, stage 4's verb): refusals before a byte is read, each
// outcome, progress, Pause / Stop, the volume gate, what reaches the session
// store, and the exact words of every log line.
//
// The job runs through MediaFileOperationsCenter.startSoundGrade; only the
// ffmpeg decode is replaced (the `grader` seam) by a closure that answers by
// file name. Media-level truth is SoundGradeEngineTests (the probe) and
// SoundGradeVerbMediaTests (the verb, real ffmpeg).

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

enum SoundGradeJobFixture {
    typealias F = SoundGradeFixture
    typealias Answer = Result<SoundGradeReport, CheckMediaSkip>

    static func file(_ name: String, digest: String? = AVSyncAppFixture.d1, size: Int64 = 1_000,
                     volume: String = "Test", fixity: ContentFixity? = nil) -> AVSyncSide {
        AVSyncSide(recordID: UUID(), filename: name, path: "/Volumes/\(volume)/\(name)", sizeBytes: size,
                   durationSeconds: 60, digest: digest, fixity: fixity)
    }

    static let steadyStat = AVSyncAppFixture.steadyStat
    static let vouched: AVSyncJob.Vouch = { _ in true }

    /// Answers by file name; a name with no answer is graded A.
    static func grader(_ answers: [String: Answer] = [:], calls: AVSyncPathLog? = nil) -> SoundGradeJob.Grader {
        { path, _, progress in
            calls?.add((path as NSString).lastPathComponent)
            progress(1)
            return answers[(path as NSString).lastPathComponent] ?? .success(F.report(.a))
        }
    }

    /// A grader that waits (cancellably) until the test lets it go.
    static func held(_ latch: AsyncSemaphore, calls: AVSyncPathLog? = nil, control: AVSyncControlBox? = nil,
                     firstTick: Double? = nil) -> SoundGradeJob.Grader {
        { path, processControl, progress in
            calls?.add((path as NSString).lastPathComponent)
            control?.set(processControl)
            if let firstTick { progress(firstTick) }
            try await latch.wait()
            await latch.signal()
            progress(1)
            return .success(F.report(.a))
        }
    }

    /// A latch the test holds: `held` graders wait until `signal()`.
    static func latch() async throws -> AsyncSemaphore {
        let latch = AsyncSemaphore(limit: 1)
        try await latch.wait()
        return latch
    }

    @MainActor
    static func until(_ what: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), "timed out waiting until \(what)")
    }
}

// MARK: - Refusals and words (pure)

struct SoundGradeJobRulesTests {
    typealias J = SoundGradeJobFixture
    typealias F = SoundGradeFixture

    @Test("refused before reading: no full hash, unreachable, changed size, a stamp that no longer vouches")
    func refusals() {
        let ok = J.file("clip.mov")
        #expect(SoundGradeJob.refusal(ok, stat: J.steadyStat) == nil)
        #expect(SoundGradeJob.refusal(J.file("clip.mov", digest: nil), stat: J.steadyStat)
                == "clip.mov has no whole-file fingerprint yet \u{2014} run Full Hashes first")
        #expect(SoundGradeJob.refusal(ok, stat: { _ in nil }) == "clip.mov is not reachable \u{2014} connect its drive")
        let grown: AVSyncJob.Stat = { _ in AVSyncJob.FileStamp(size: 2_000, modified: Date()) }
        #expect(SoundGradeJob.refusal(ok, stat: grown)
                == "clip.mov changed since it was catalogued (2000 bytes, catalog says 1000)")
        #expect(SoundGradeJob.refusal(ok, stat: J.steadyStat, vouch: { _ in false })
                == "clip.mov may have changed since its whole-file fingerprint was taken \u{2014} run Full Hashes again")
    }

    @Test("the real vouch: a stored stamp no file on disk carries is refused, whatever the size says")
    func staleStampIsRefused() {
        let stamp = FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0)
        let stale = ContentFixity(digest: AVSyncAppFixture.d1, byteCount: 1_000, stamp: stamp, computedAt: Date())
        let file = J.file("clip.mov", fixity: stale)
        #expect(SoundGradeJob.refusal(file, stat: J.steadyStat, vouch: AVSyncJob.realVouch)
                == "clip.mov may have changed since its whole-file fingerprint was taken \u{2014} run Full Hashes again")
    }

    @Test("the checks before a read run off the main thread and answer with the refusal, or the file's size and date")
    @MainActor
    func preflightOffMain() async {
        let onMain = AVSyncCallCounter(), calls = AVSyncCallCounter()
        let stat: AVSyncJob.Stat = { path in
            calls.bump()
            if Thread.isMainThread { onMain.bump() }
            return J.steadyStat(path)
        }
        let vouch: AVSyncJob.Vouch = { _ in
            calls.bump()
            if Thread.isMainThread { onMain.bump() }
            return true
        }
        let ok = await SoundGradeJob.preflight(J.file("clip.mov"), stat: stat, vouch: vouch)
        #expect(ok.refusal == nil && ok.stamp == J.steadyStat("/Volumes/Test/clip.mov") && ok.stamp != nil)
        let refused = await SoundGradeJob.preflight(J.file("clip.mov", digest: nil), stat: stat, vouch: vouch)
        #expect(refused == SoundGradeJob.Preflight(
            refusal: "clip.mov has no whole-file fingerprint yet \u{2014} run Full Hashes first", stamp: nil))
        let after = await SoundGradeJob.stamp("/Volumes/Test/clip.mov", stat: stat)
        #expect(after == ok.stamp)
        #expect(calls.count >= 4 && onMain.count < 1, "\(onMain.count) of \(calls.count) file-system calls ran on the main thread")
    }

    @Test("the rows a start left out are named in one line: the menu's and the busy ones, three names a group")
    func leftOutLine() {
        typealias C = MediaFileOperationsCenter
        #expect(C.soundGradeLeftOutLine(notEligible: [], busy: []) == nil)
        #expect(C.soundGradeLeftOutLine(notEligible: ["mute.mov"], busy: [])
                == "check sound quality: 1 selected file(s) left out \u{2014}"
                + " 1 with no sound track or not on a connected drive (mute.mov)")
        #expect(C.soundGradeLeftOutLine(notEligible: ["a", "b", "c", "d", "e"], busy: ["x.mov"])
                == "check sound quality: 6 selected file(s) left out \u{2014}"
                + " 5 with no sound track or not on a connected drive (a; b; c; and 2 more); 1 already being checked (x.mov)")
        #expect(C.soundGradeLeftOutLine(notEligible: [], busy: ["x.mov", "y.mov"])
                == "check sound quality: 2 selected file(s) left out \u{2014} 2 already being checked (x.mov; y.mov)")
    }

    @Test("an outcome in words")
    func outcomeWords() {
        #expect(SoundGradeJob.Outcome.graded(F.report(.a)).words == "A: nothing found")
        #expect(SoundGradeJob.Outcome.graded(F.report(.b, [F.hiss, F.hum])).words == "B: \(F.hiss) (and 1 more)")
        #expect(SoundGradeJob.Outcome.graded(F.report(nil, notGraded: .noSound)).words == "not graded: no sound track")
        #expect(SoundGradeJob.Outcome.refused("why").words == "not checked: why")
        #expect(SoundGradeJob.Outcome.failed("why").words == "failed: why")
        #expect(SoundGradeJob.Outcome.cancelled.words == "stopped")
    }

    @Test("the row summary: one file says its grade; several are counted")
    func summary() {
        #expect(SoundGradeJob.summary([.graded(F.report(.b, [F.hiss]))]) == "B: \(F.hiss)")
        #expect(SoundGradeJob.summary([.graded(F.report(.a)), .graded(F.report(.a)), .graded(F.report(.b, [F.hiss])),
                                       .graded(F.report(.c, [F.hum])), .graded(F.report(nil, notGraded: .silent))])
                == "5 checked: 2 A, 1 B, 1 C, 1 not graded")
        #expect(SoundGradeJob.summary([.graded(F.report(.a)), .refused("x"), .failed("y"), .cancelled])
                == "4 checked: 1 A, 0 B, 0 C, 0 not graded, 1 not checked, 1 failed, 1 stopped")
    }

    @Test("the log line: file, grade, every finding's sentence, analyzer, policy and the digest")
    func logLine() {
        let file = J.file("clip.mov")
        #expect(SoundGradeJob.logLine(file: file, outcome: .graded(F.report(.b, [F.hiss, F.hum])), policy: .default)
                == "check sound quality: clip.mov \u{2014} grade B \u{2014} \(F.hiss); \(F.hum)"
                + " [analyzer v2, policy v3, sha256 111111111111]")
        #expect(SoundGradeJob.logLine(file: file, outcome: .graded(F.report(.a)), policy: .default)
                == "check sound quality: clip.mov \u{2014} grade A \u{2014} nothing found [analyzer v2, policy v3, sha256 111111111111]")
        #expect(SoundGradeJob.logLine(file: file, outcome: .graded(F.report(nil, notGraded: .noSound)), policy: .default)
                == "check sound quality: clip.mov \u{2014} not graded: no sound track [analyzer v2, policy v3, sha256 111111111111]")
        #expect(SoundGradeJob.logLine(file: J.file("clip.mov", digest: nil), outcome: .refused("why"), policy: .default)
                == "check sound quality: clip.mov \u{2014} not checked: why [analyzer v2, policy v3, sha256 -]")
        #expect(SoundGradeJob.logLine(file: file, outcome: .failed("ffmpeg said no"), policy: .default)
                == "check sound quality: clip.mov \u{2014} failed: ffmpeg said no [analyzer v2, policy v3, sha256 111111111111]")
    }

    /// Cycle 4: the line listed the tolerated quiet stretches only, so a quiet file, a steady one, a stray
    /// dropout and "timing not judged" were in the tooltip and missing from the record.
    @Test("the log line lists every noted fact in the report's order; the channel shape is left out and the track is said once")
    func logLineListsTheFacts() {
        let stops = SoundFact(kind: SoundFact.quietStretches, sentence: "The sound stops for 15 s at 0:15")
        let dropout = SoundFact(kind: SoundFact.fewDropouts, sentence: "1 dropout to silence, the longest 33 ms, at 12:03")
        let timing = SoundFact(kind: SoundFact.timingNotJudged,
                               sentence: "Timing not judged: this format's timestamps are not exact")
        let quiet = SoundFact(kind: SoundFact.quiet, sentence: "Quiet: -44.1 LUFS")
        let steady = SoundFact(kind: SoundFact.steadySound,
                               sentence: "Steady sound throughout: no quiet parts to judge the background noise by")
        let mono = SoundFact(kind: SoundFact.mono, sentence: "One channel (mono)")
        for one in [dropout, timing, quiet, steady] {
            #expect(SoundGradeJob.gradeWords(F.report(.a, facts: [one]).quality)
                    == "grade A \u{2014} nothing found (noted: \(one.sentence))", "\(one.kind)")
        }
        let all = F.report(.b, [F.hiss], facts: [mono, stops, dropout, timing, quiet, steady, SoundFact.firstTrack(of: 2)])
        #expect(SoundGradeJob.logLine(file: J.file("clip.wmv"), outcome: .graded(all), policy: .default)
                == "check sound quality: clip.wmv \u{2014} grade B \u{2014} \(F.hiss)"
                + " (noted: The sound stops for 15 s at 0:15; 1 dropout to silence, the longest 33 ms, at 12:03;"
                + " Timing not judged: this format's timestamps are not exact; Quiet: -44.1 LUFS;"
                + " Steady sound throughout: no quiet parts to judge the background noise by) \u{00B7} track 1 of 2"
                + " [analyzer v2, policy v3, sha256 111111111111]")
        // A timing-jump finding carries its total in the same words the report shows.
        let jumps = "170 jumps in the sound's timing, the longest 43 ms, 7.2 s in all"
        #expect(SoundGradeJob.gradeWords(F.report(.c, [jumps]).quality) == "grade C \u{2014} \(jumps)")
        #expect(SoundGradeJob.gradeWords(F.report(.a, facts: [mono]).quality) == "grade A \u{2014} nothing found")
    }

    @Test("the log line names the report's own analyzer and policy, not today's")
    func logLineCarriesTheReportsVersions() {
        var report = F.report(.a)
        report.analyzerVersion = 7
        report.policyIdentity = "v9~tuned"
        #expect(SoundGradeJob.logLine(file: J.file("clip.mov"), outcome: .graded(report), policy: .default)
                .hasSuffix("[analyzer v7, policy v9~tuned, sha256 111111111111]"))
    }

    @Test("the START line's plan names the files, the analyzer and the policy")
    func plan() {
        let files = ["a.mov", "b.mov", "c.mov", "d.mov", "e.mov"].map { J.file($0) }
        #expect(MediaFileOperationsCenter.soundGradePlan(files: Array(files.prefix(1)), policy: .default)
                == "sound quality of 1 file(s) \u{2014} a.mov (analyzer v2, policy v3; one decode of the sound each; reads only)")
        #expect(MediaFileOperationsCenter.soundGradePlan(files: files, policy: .default)
                == "sound quality of 5 file(s) \u{2014} a.mov; b.mov; c.mov; and 2 more"
                + " (analyzer v2, policy v3; one decode of the sound each; reads only)")
    }
}

// MARK: - The job, through the Center

@MainActor
@Suite("Sound Grade — the job through the Center", .serialized)
struct SoundGradeJobRunTests {
    typealias J = SoundGradeJobFixture
    typealias F = SoundGradeFixture

    func start(_ center: MediaFileOperationsCenter, _ files: [AVSyncSide], _ grader: @escaping SoundGradeJob.Grader,
               stat: @escaping AVSyncJob.Stat = J.steadyStat, vouch: @escaping AVSyncJob.Vouch = J.vouched) -> SoundGradeJob? {
        center.startSoundGrade(files: files, grader: grader, stat: stat, vouch: vouch)
    }

    @Test("a graded file: the grade in the row, the store and the log (START, the file's line, OUTCOME)")
    func gradedFile() async throws {
        let center = MediaFileOperationsCenter()
        let report = F.report(.b, [F.hiss, F.hum])
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check sound quality: clip.mov \u{2014} sound quality of 1 file(s) \u{2014} clip.mov"
                             + " (analyzer v2, policy v3; one decode of the sound each; reads only)")),
            .once(.hasPrefix("check sound quality: clip.mov \u{2014} grade B \u{2014} \(F.hiss); \(F.hum)"
                             + " [analyzer v2, policy v3, sha256 111111111111]")),
            .once(.hasPrefix("check sound quality done: clip.mov \u{2014} B: \(F.hiss) (and 1 more)")),
            .never(.contains("left out")),
            .inOrder(.contains("sound quality of 1 file(s)"), .contains("grade B"), .hasPrefix("check sound quality done: "))
        ) {
            let job = start(center, [J.file("clip.mov")], J.grader(["clip.mov": .success(report)]))
            await job?.task?.value
            return job
        }
        let done = try #require(job)
        #expect(done.kind == .gradeSound && done.title == "clip.mov")
        #expect(done.state == .finished(summary: "B: \(F.hiss) (and 1 more)"))
        #expect(done.finishedAt != nil && done.fraction == 1)
        #expect(done.items.first?.outcome == .graded(report))
        #expect(center.soundGrades.entry(forDigest: AVSyncAppFixture.d1)?.report == report)
        #expect(center.soundGrades.entry(forDigest: AVSyncAppFixture.d1)?.filename == "clip.mov")
    }

    @Test("several files: one job, one item each, read one after the other in order; only graded outcomes are kept")
    func severalFiles() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let files = [J.file("a.mov", digest: F.digest(1)), J.file("b.mov", digest: F.digest(2)),
                     J.file("c.mov", digest: F.digest(3)), J.file("d.mov", digest: nil),
                     J.file("e.mov", digest: F.digest(5))]
        let answers: [String: J.Answer] = [
            "b.mov": .success(F.report(.c, [F.hum])),
            "c.mov": .failure(CheckMediaSkip(reason: "the sound could not be decoded to its end")),
            "e.mov": .success(F.report(nil, notGraded: .noSound))]
        let (job, _) = await expectingLog(
            .exactly(5, .all(.hasPrefix("check sound quality: "), .contains(" [analyzer v2, policy v3, sha256 "))),
            .once(.hasPrefix("check sound quality: c.mov \u{2014} failed: the sound could not be decoded to its end [")),
            .once(.hasPrefix("check sound quality: d.mov \u{2014} not checked: d.mov has no whole-file fingerprint yet")),
            .once(.hasPrefix("check sound quality: e.mov \u{2014} not graded: no sound track [")),
            .once(.hasPrefix("check sound quality done: 5 files \u{2014} 5 checked: 1 A, 0 B, 1 C, 1 not graded, 1 not checked, 1 failed"))
        ) {
            let job = start(center, files, J.grader(answers, calls: calls))
            await job?.task?.value
            return job
        }
        let done = try #require(job)
        #expect(center.jobs.count == 1 && done.items.count == 5 && done.title == "5 files")
        #expect(calls.all == ["a.mov", "b.mov", "c.mov", "e.mov"], "d.mov was refused and must not be read")
        #expect(done.items[2].outcome == .failed("the sound could not be decoded to its end"))
        #expect(center.soundGrades.count == 3, "A, C and the not-graded report; never the failed or refused file")
        #expect(center.soundGrades.entry(forDigest: F.digest(1))?.report.quality.grade == .a)
        #expect(center.soundGrades.entry(forDigest: F.digest(2))?.report.quality.grade == .c)
        #expect(center.soundGrades.entry(forDigest: F.digest(3)) == nil)
        #expect(center.soundGrades.entry(forDigest: F.digest(5))?.report.quality.notGraded == .noSound)
    }

    @Test("a file with no sound track finishes 'not graded' — it is an answer, not a failure")
    func notGradedIsAnAnswer() async throws {
        let center = MediaFileOperationsCenter()
        let job = start(center, [J.file("mute.mov")], J.grader(["mute.mov": .success(F.report(nil, notGraded: .noSound))]))
        await job?.task?.value
        #expect(job?.state == .finished(summary: "not graded: no sound track"))
    }

    @Test("a decode that fails: the reason in the row, FAILED in the log, nothing kept")
    func failedFile() async throws {
        let center = MediaFileOperationsCenter()
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check sound quality FAILED: clip.mov \u{2014} failed: ffprobe could not read the file"))
        ) {
            let job = start(center, [J.file("clip.mov")],
                            J.grader(["clip.mov": .failure(CheckMediaSkip(reason: "ffprobe could not read the file"))]))
            await job?.task?.value
            return job
        }
        #expect(job?.state == .failed(message: "failed: ffprobe could not read the file"))
        #expect(job?.wasRefused == false)
        #expect(center.soundGrades.isEmpty)
    }

    @Test("a grader that throws is a failure with the error in words")
    func thrownError() async throws {
        struct Boom: Error, CustomStringConvertible { var description: String { "the pipe closed" } }
        let center = MediaFileOperationsCenter()
        let job = start(center, [J.file("clip.mov")], { _, _, _ in throw Boom() })
        await job?.task?.value
        #expect(job?.items.first?.outcome == .failed("the pipe closed"))
        #expect(center.soundGrades.isEmpty)
    }

    @Test("refused before reading: nothing is read, the OUTCOME says refused, nothing is kept")
    func refusedFile() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check sound quality refused: clip.mov \u{2014} not checked: clip.mov may have changed"
                             + " since its whole-file fingerprint was taken \u{2014} run Full Hashes again")),
            .never(.hasPrefix("check sound quality done: "))
        ) {
            let job = start(center, [J.file("clip.mov")], J.grader(calls: calls), vouch: { _ in false })
            await job?.task?.value
            return job
        }
        #expect(calls.all.isEmpty, "a file whose stamp no longer matches must not be read")
        #expect(job?.wasRefused == true)
        #expect(center.soundGrades.isEmpty)
    }

    @Test("a file that changes while it is read gives no grade")
    func changedDuringRead() async throws {
        let center = MediaFileOperationsCenter()
        let read = AVSyncCallCounter()
        let stat: AVSyncJob.Stat = { _ in
            AVSyncJob.FileStamp(size: 1_000, modified: Date(timeIntervalSince1970: read.count < 1 ? 1 : 2))
        }
        let grader: SoundGradeJob.Grader = { _, _, _ in
            read.bump()
            return .success(F.report(.a))
        }
        let job = start(center, [J.file("clip.mov")], grader, stat: stat)
        await job?.task?.value
        #expect(job?.items.first?.outcome == .refused("the file changed while it was being read"))
        #expect(center.soundGrades.isEmpty)
    }

    @Test("progress: half of the first of two files is a quarter; the end is 1")
    func progress() async throws {
        let center = MediaFileOperationsCenter()
        let latch = try await J.latch()
        let files = [J.file("a.mov", digest: F.digest(1)), J.file("b.mov", digest: F.digest(2))]
        let job = try #require(start(center, files, J.held(latch, firstTick: 0.5)))
        await J.until("the first tick lands") { job.fraction > 0 }
        #expect(abs(job.fraction - 0.25) < 0.001, "\(job.fraction)")
        #expect(job.subtitle == "File 1 of 2 \u{2014} reading a.mov (50 %)")
        await latch.signal()
        await job.task?.value
        #expect(job.fraction == 1)
        #expect(job.state == .finished(summary: "2 checked: 2 A, 0 B, 0 C, 0 not graded"))
    }

    @Test("a decode that reports only 'alive' (no stated length) reaches the grade; the bar does not move on it")
    func aliveWithoutAFraction() async throws {
        let center = MediaFileOperationsCenter()
        let latch = try await J.latch()
        let ticked = AVSyncCallCounter()
        let grader: SoundGradeJob.Grader = { _, _, progress in
            for _ in 0..<50 { progress(nil) }
            ticked.bump()
            try await latch.wait()
            await latch.signal()
            return .success(F.report(.a))
        }
        let job = try #require(start(center, [J.file("clip.mov")], grader))
        await J.until("the grader has reported") { ticked.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(job.fraction == 0 && job.subtitle == "Reading clip.mov (0 %)", "\(job.fraction) \(job.subtitle)")
        #expect(job.state == .running && job.isWatchingForStall)
        await latch.signal()
        await job.task?.value
        #expect(job.state == .finished(summary: "A: nothing found"))
    }

    @Test("Stop mid-file: the read is cancelled, the row says Stopped, the next file is not read, nothing is kept")
    func stop() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let latch = try await J.latch()
        let files = [J.file("a.mov", digest: F.digest(1)), J.file("b.mov", digest: F.digest(2))]
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check sound quality cancelled: 2 files")),
            .once(.hasPrefix("check sound quality: a.mov \u{2014} stopped ["))
        ) {
            let job = start(center, files, J.held(latch, calls: calls))
            await J.until("the first read starts") { calls.all == ["a.mov"] }
            job?.cancel()
            await job?.task?.value
            return job
        }
        #expect(job?.state == .cancelled && job?.subtitle == "Stopped")
        #expect(job?.items.map(\.outcome) == [.cancelled, .cancelled])
        #expect(calls.all == ["a.mov"])
        #expect(center.soundGrades.isEmpty)
        #expect(job?.finishedAt != nil)
    }

    @Test("Pause holds the read through the job's ProcessControl; Resume continues to the grade")
    func pauseResume() async throws {
        let center = MediaFileOperationsCenter()
        let seen = AVSyncControlBox()
        let latch = try await J.latch()
        let job = try #require(start(center, [J.file("clip.mov")], J.held(latch, control: seen, firstTick: 0.4)))
        await J.until("the read starts") { seen.control != nil && job.fraction > 0 }
        #expect(job.canPause)
        job.pause()
        #expect(job.isPaused && seen.control?.isSuspended == true)
        #expect(job.subtitle == "Paused \u{2014} Reading clip.mov (40 %)")
        #expect(!job.isWatchingForStall, "a paused read is silent by design — the stall watchdog must be held")
        try await Task.sleep(for: .milliseconds(100))
        #expect(job.state == .running && center.soundGrades.isEmpty)
        job.resume()
        #expect(!job.isPaused && seen.control?.isSuspended == false && job.isWatchingForStall)
        await latch.signal()
        await job.task?.value
        #expect(job.state == .finished(summary: "A: nothing found"))
        #expect(center.soundGrades.count == 1)
    }

    @Test("a second start for a file already being checked is refused, loudly; a new file beside it still starts")
    func duplicateStart() async throws {
        let center = MediaFileOperationsCenter()
        let latch = try await J.latch()
        let a = J.file("a.mov", digest: F.digest(1)), b = J.file("b.mov", digest: F.digest(2))
        let first = try #require(start(center, [a], J.held(latch)))
        let (second, _) = await expectingLog(
            .once(.hasPrefix("check sound quality refused: the selected file(s) are already being checked; nothing was started"))
        ) {
            start(center, [a], J.grader())
        }
        #expect(second == nil && center.jobs.count == 1)
        // A start that leaves a row out says which, once (review round 2: it was dropped silently).
        let (started, _) = await expectingLog(
            .once(.hasPrefix("check sound quality: 2 selected file(s) left out \u{2014}"
                             + " 1 with no sound track or not on a connected drive (mute.mov); 1 already being checked (a.mov)")),
            .inOrder(.contains("sound quality of 1 file(s) \u{2014} b.mov"), .contains("selected file(s) left out"))
        ) {
            let job = center.startSoundGrade(files: [a, b], notEligible: ["mute.mov"], grader: J.grader(),
                                             stat: J.steadyStat, vouch: J.vouched)
            await job?.task?.value
            return job
        }
        let third = try #require(started)
        #expect(third.items.map(\.file.filename) == ["b.mov"], "only the file not already being checked")
        await latch.signal()
        await first.task?.value
    }

    @Test("nothing to check is refused, loudly, and starts no job")
    func nothingToCheck() async throws {
        let center = MediaFileOperationsCenter()
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check sound quality refused: no file was given; nothing was started"))
        ) {
            start(center, [], J.grader())
        }
        #expect(job == nil && center.jobs.isEmpty)
    }

    // MARK: The volume gate

    @Test("the gate is held during a read, released after it, and taken once per file")
    func gateHeldPerFile() async throws {
        let gate = MediaVolumeGate(root: "/Volumes/Test", label: "Test", semaphore: AsyncSemaphore(limit: 1))
        let events = AVSyncPathLog(), asked = AVSyncPathLog()
        let latch = try await J.latch()
        let files = [J.file("a.mov", digest: F.digest(1)), J.file("b.mov", digest: F.digest(2))]
        let store = SoundGradeResultStore()
        let job = SoundGradeJob(files: files, store: store,
                                gatesFor: { paths in asked.add(paths.joined(separator: ",")); return [gate] },
                                grader: J.held(latch, calls: events), stat: J.steadyStat, vouch: J.vouched)
        job.start()
        await J.until("the first read starts") { events.all == ["a.mov"] }
        // Another job asks for the same drive while a.mov is being read.
        let other = Task {
            try await gate.semaphore.wait()
            events.add("another job has the drive")
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(events.all == ["a.mov"], "the gate must be held for the whole read")
        // a.mov finishes: the gate is released, the other job (first in line) takes it, b.mov waits.
        await latch.signal()
        await J.until("the other job gets the drive") { events.all.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(events.all == ["a.mov", "another job has the drive"], "the gate must be released between files")
        #expect(job.subtitle == "Waiting for Test\u{2026}" && job.isIndeterminate)
        #expect(!job.isWatchingForStall, "waiting for the drive must not arm the stall watchdog")
        try await other.value
        await gate.semaphore.signal()
        await job.task?.value
        #expect(events.all == ["a.mov", "another job has the drive", "b.mov"])
        #expect(asked.all == ["/Volumes/Test/a.mov", "/Volumes/Test/b.mov"], "one file read per gate hold")
        #expect(job.state == .finished(summary: "2 checked: 2 A, 0 B, 0 C, 0 not graded"))
        // Released at the end: a fresh wait is granted at once.
        let free = AVSyncCallCounter()
        let taker = Task { try await gate.semaphore.wait(); free.bump() }
        await J.until("the gate is free after the job") { free.count == 1 }
        taker.cancel()
        #expect(store.count == 2)
    }

    @Test("through the Center a spinning disk gets its gate; a refused file takes none")
    func centerGates() async throws {
        let center = MediaFileOperationsCenter()
        center.mediaTechForPath = { _ in .hdd }
        let file = J.file("clip.mov")
        let gate = try #require(center.gatePlan(forPaths: [file.path]).first)
        try await gate.semaphore.wait()   // another job holds the drive
        let refused = try #require(start(center, [J.file("gone.mov", digest: nil)], J.grader()))
        await refused.task?.value         // would hang here if a refusal waited for the drive
        #expect(refused.wasRefused)
        let job = try #require(start(center, [file], J.grader()))
        await J.until("the job queues behind the drive") { job.subtitle.hasPrefix("Waiting for ") }
        #expect(job.state == .running)
        await gate.semaphore.signal()
        await job.task?.value
        #expect(job.state == .finished(summary: "A: nothing found"))
    }

    // MARK: Isolation and scale

    @Test("poisoned input: a path that does not exist, an empty name and a zero size are refused, not read")
    func poisonedFiles() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let files = [AVSyncSide(recordID: UUID(), filename: "", path: "", sizeBytes: 0, durationSeconds: 0, digest: F.digest(1)),
                     J.file("ghost.mov", digest: F.digest(2), size: 0)]
        // The REAL stat and vouch: nothing is on disk at these paths.
        let job = try #require(center.startSoundGrade(files: files, grader: J.grader(calls: calls)))
        await job.task?.value
        #expect(calls.all.isEmpty && job.wasRefused && center.soundGrades.isEmpty)
        #expect(job.items.allSatisfy { if case .refused = $0.outcome { true } else { false } })
    }

    @Test("scale: 2,000 files through one job in well under 20 s; the store holds its cap, not more",
          .timeLimit(.minutes(1)))
    func scale() async throws {
        let center = MediaFileOperationsCenter()
        let count = SoundGradeResultStore.cap + 500
        let files = (0..<count).map { J.file("f\($0).mov", digest: F.digest(10_000 + $0)) }
        let clock = ContinuousClock()
        let started = clock.now
        let job = try #require(start(center, files, J.grader()))
        await job.task?.value
        #expect(clock.now - started < .seconds(20), "\(clock.now - started)")
        #expect(job.state == .finished(summary: "\(count) checked: \(count) A, 0 B, 0 C, 0 not graded"))
        #expect(center.soundGrades.count == SoundGradeResultStore.cap)
    }
}
