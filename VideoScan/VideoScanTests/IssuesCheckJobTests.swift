// IssuesCheckJobTests.swift — Check for Issues' one job (docs/design/
// issues.md §8.5; it replaced Check Sound Quality's job and keeps every one
// of its gates): refusals before a byte is read, each outcome, progress,
// Pause / Stop, the volume gate, what reaches the two session stores, and
// the exact words of every log line.
//
// The job runs through MediaFileOperationsCenter.startIssuesCheck; only the
// measuring is replaced (the `checker` seam) by a closure that answers by
// file name — and builds its answer with the REAL pure rule
// (IssuesProbe.answer) from a header probe and a sound result, so the runs
// are the ones production would keep. Media-level truth is
// SoundGradeEngineTests (the sound probe), IssuesProbeRulesTests (the header) and
// IssuesCheckVerbMediaTests (the verb, real ffmpeg).

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

enum IssuesCheckJobFixture {
    typealias F = SoundGradeFixture
    typealias Sound = Result<SoundGradeReport, CheckMediaSkip>

    static func file(_ name: String, digest: String? = AVSyncAppFixture.d1, size: Int64 = 1_000,
                     volume: String = "Test", fixity: ContentFixity? = nil) -> AVSyncSide {
        AVSyncSide(recordID: UUID(), filename: name, path: "/Volumes/\(volume)/\(name)", sizeBytes: size,
                   durationSeconds: 60, digest: digest, fixity: fixity)
    }

    static let steadyStat = AVSyncAppFixture.steadyStat
    static let vouched: AVSyncJob.Vouch = { _ in true }

    /// ffprobe's answer for an ordinary movie: half a minute of picture and sound, nothing wrong. (Half a
    /// minute: the fixture's files are 1,000 bytes, and a QuickTime file that small stating a minute or more
    /// is, rightly, noted as a reference movie.)
    static let plainJSON = #"{"streams": [{"codec_type": "video", "codec_name": "h264", "r_frame_rate": "30000/1001", "#
        + #""avg_frame_rate": "30000/1001", "nb_frames": "899", "duration": "30.000000", "start_time": "0.000000"}, "#
        + #"{"codec_type": "audio", "codec_name": "aac", "sample_rate": "48000", "duration": "30.000000", "#
        + #""start_time": "0.000000", "channels": 2}], "format": {"format_name": "mov,mp4,m4a,3gp,3g2,mj2", "#
        + #""duration": "30.000000"}}"#
    /// The same with no picture stream: an audio-only file.
    static let audioOnlyJSON = #"{"streams": [{"codec_type": "audio", "codec_name": "pcm_s16le", "sample_rate": "48000", "#
        + #""duration": "60.000000", "start_time": "0.000000", "channels": 2}], "format": {"format_name": "wav", "#
        + #""duration": "60.000000"}}"#

    static func facts(_ json: String = plainJSON) -> MediaFacts {
        (try? MediaFacts.parse(probeJSON: Data(json.utf8))) ?? MediaFacts()
    }

    static func request(_ name: String = "clip.mov", size: Int64 = 1_000, card: MediaReportCard? = nil) -> IssuesProbe.Request {
        IssuesProbe.Request(path: "/Volumes/Test/\(name)", fileSizeBytes: size, card: card)
    }

    /// What production keeps for a header that read `plainJSON` and this sound result.
    static func answer(_ sound: Sound = .success(F.report(.a)), header: IssuesProbe.Header = .facts(facts()),
                       request: IssuesProbe.Request = request()) -> IssuesProbe.Answer {
        IssuesProbe.answer(header: header, sound: sound, request: request, now: F.when)
    }

    static func runs(_ sound: Sound = .success(F.report(.a)), header: IssuesProbe.Header = .facts(facts())) -> [DetectorRun] {
        answer(sound, header: header).runs
    }

    /// Answers by file name; a name with no answer is a clean file graded A.
    static func checker(_ sounds: [String: Sound] = [:], headers: [String: IssuesProbe.Header] = [:],
                        calls: AVSyncPathLog? = nil) -> IssuesCheckJob.Checker {
        { request, _, progress in
            let name = (request.path as NSString).lastPathComponent
            calls?.add(name)
            progress(1)
            return answer(sounds[name] ?? .success(F.report(.a)), header: headers[name] ?? .facts(facts()), request: request)
        }
    }

    /// A checker that waits (cancellably) until the test lets it go.
    static func held(_ latch: AsyncSemaphore, calls: AVSyncPathLog? = nil, control: AVSyncControlBox? = nil,
                     firstTick: Double? = nil) -> IssuesCheckJob.Checker {
        { request, processControl, progress in
            calls?.add((request.path as NSString).lastPathComponent)
            control?.set(processControl)
            if let firstTick { progress(firstTick) }
            try await latch.wait()
            await latch.signal()
            progress(1)
            return answer(request: request)
        }
    }

    /// A latch the test holds: `held` checkers wait until `signal()`.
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

    /// The end of every per-file log line for a file whose two standing detectors looked.
    static let checkedBoth = "Checked: sound (v2), structure (v3). Not checked: picture."
    static let stamps = "[sound v2 policy v3; structure v3 policy v2; sha256 111111111111]"
    static let cleanA = "No issues found \u{00B7} sound A"
    /// What the job's result words end with while a detector that looked is preliminary (Codex #417-9).
    static let prelim = " \u{00B7} preliminary"
}

// MARK: - Refusals and words (pure)

struct IssuesCheckJobRulesTests {
    typealias J = IssuesCheckJobFixture
    typealias F = SoundGradeFixture

    @Test("refused before reading: no full hash, unreachable, changed size, a stamp that no longer vouches")
    func refusals() {
        let ok = J.file("clip.mov")
        #expect(IssuesCheckJob.refusal(ok, stat: J.steadyStat) == nil)
        #expect(IssuesCheckJob.refusal(J.file("clip.mov", digest: nil), stat: J.steadyStat)
                == "clip.mov has no whole-file fingerprint yet \u{2014} run Full Hashes first")
        #expect(IssuesCheckJob.refusal(ok, stat: { _ in nil }) == "clip.mov is not reachable \u{2014} connect its drive")
        let grown: AVSyncJob.Stat = { _ in AVSyncJob.FileStamp(size: 2_000, modified: Date()) }
        #expect(IssuesCheckJob.refusal(ok, stat: grown)
                == "clip.mov changed since it was catalogued (2000 bytes, catalog says 1000)")
        let stamped = J.file("clip.mov", fixity: ContentFixity(digest: AVSyncAppFixture.d1, byteCount: 1_000,
                                                                stamp: FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0),
                                                                computedAt: Date()))
        #expect(IssuesCheckJob.refusal(stamped, stat: J.steadyStat, vouch: { _ in false })
                == "clip.mov may have changed since its whole-file fingerprint was taken \u{2014} run Full Hashes again")
        // No stamp at all (the digest came from an archive fixity) is "no fingerprint yet", not "changed" (Codex #417-1).
        #expect(IssuesCheckJob.refusal(ok, stat: J.steadyStat, vouch: IssuesCheckJob.realVouch)
                == "clip.mov has no whole-file fingerprint taken from this file that can vouch for it now \u{2014} run Full Hashes first")
    }

    @Test("the real vouch: a stored stamp no file on disk carries is refused, whatever the size says")
    func staleStampIsRefused() {
        let stamp = FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0)
        let stale = ContentFixity(digest: AVSyncAppFixture.d1, byteCount: 1_000, stamp: stamp, computedAt: Date())
        let file = J.file("clip.mov", fixity: stale)
        #expect(IssuesCheckJob.refusal(file, stat: J.steadyStat, vouch: IssuesCheckJob.realVouch)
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
        let ok = await IssuesCheckJob.preflight(J.file("clip.mov"), stat: stat, vouch: vouch)
        #expect(ok.refusal == nil && ok.stamp == J.steadyStat("/Volumes/Test/clip.mov") && ok.stamp != nil)
        let refused = await IssuesCheckJob.preflight(J.file("clip.mov", digest: nil), stat: stat, vouch: vouch)
        #expect(refused == IssuesCheckJob.Preflight(
            refusal: "clip.mov has no whole-file fingerprint yet \u{2014} run Full Hashes first", stamp: nil, gate: .noDigest))
        let after = await IssuesCheckJob.stamp("/Volumes/Test/clip.mov", stat: stat)
        #expect(after == ok.stamp)
        #expect(calls.count >= 4 && onMain.count < 1, "\(onMain.count) of \(calls.count) file-system calls ran on the main thread")
    }

    @Test("the rows a start left out are named in one line: the menu's and the busy ones, three names a group")
    func leftOutLine() {
        typealias C = MediaFileOperationsCenter
        #expect(C.issuesCheckLeftOutLine(notEligible: [], busy: []) == nil)
        #expect(C.issuesCheckLeftOutLine(notEligible: ["gone.mov"], busy: [])
                == "check for issues: 1 selected file(s) left out \u{2014}"
                + " 1 removed or not on a connected drive (gone.mov)")
        #expect(C.issuesCheckLeftOutLine(notEligible: ["a", "b", "c", "d", "e"], busy: ["x.mov"])
                == "check for issues: 6 selected file(s) left out \u{2014}"
                + " 5 removed or not on a connected drive (a; b; c; and 2 more); 1 already being checked (x.mov)")
        #expect(C.issuesCheckLeftOutLine(notEligible: [], busy: ["x.mov", "y.mov"])
                == "check for issues: 2 selected file(s) left out \u{2014} 2 already being checked (x.mov; y.mov)")
    }

    @Test("an outcome in words: the headline, the worst issue, the sound letter, and what could not be checked")
    func outcomeWords() {
        typealias O = IssuesCheckJob.Outcome
        #expect(O.checked(J.runs()).words == "No issues found \u{00B7} sound A\(J.prelim)")
        #expect(O.checked(J.runs(.success(F.report(.b, [F.hiss, F.hum])))).words
                == "2 issues (minor): \(F.hiss) (and 1 more) \u{00B7} sound B\(J.prelim)")
        #expect(O.checked(J.runs(.success(F.report(.c, [F.hum])))).words == "1 issue (significant): \(F.hum) \u{00B7} sound C\(J.prelim)")
        #expect(O.checked(J.runs(.success(F.report(nil, notGraded: .noSound)))).words == "No issues found\(J.prelim)",
                "video only: the structure check looked; there is no letter")
        #expect(O.checked(J.runs(.success(F.report(nil, notGraded: .silent)))).words
                == "1 issue (minor): No sound: the sound track is silent throughout\(J.prelim)")
        #expect(O.checked(J.runs(.failure(CheckMediaSkip(reason: "the decode stopped")))).words
                == "No issues found \u{00B7} could not check: sound (the decode stopped)\(J.prelim)")
        #expect(O.checked([]).words == "Not checked yet", "no run is never 'No issues'")
        #expect(O.refused("why").words == "not checked: why")
        #expect(O.failed("why").words == "failed: why")
        #expect(O.cancelled.words == "stopped")
    }

    @Test("a file is FAILED only when every detector failed; one that looked or did not apply makes it checked")
    func everyDetectorFailed() {
        let down = J.runs(header: .toolFailed(reason: "ffprobe not found"))
        #expect(IssuesCheckJob.everyDetectorFailed(down)
                == "structure: ffprobe not found; sound: the file's header could not be read: ffprobe not found")
        #expect(IssuesCheckJob.everyDetectorFailed(J.runs(.failure(CheckMediaSkip(reason: "x")))) == nil,
                "the structure check looked")
        #expect(IssuesCheckJob.everyDetectorFailed(J.runs()) == nil)
        #expect(IssuesCheckJob.everyDetectorFailed(J.runs(header: .refused(exitStatus: 1, stderr: "moov atom not found"))) == nil)
        #expect(IssuesCheckJob.everyDetectorFailed([]) == "nothing was checked")
    }

    @Test("the row summary: one file says its answer; several are counted by their worst issue")
    func summary() {
        typealias O = IssuesCheckJob.Outcome
        #expect(IssuesCheckJob.summary([.checked(J.runs(.success(F.report(.b, [F.hiss]))))])
                == "1 issue (minor): \(F.hiss) \u{00B7} sound B\(J.prelim)")
        let broken = J.runs(header: .refused(exitStatus: 1, stderr: "moov atom not found"))
        let five: [O] = [.checked(J.runs()), .checked(J.runs()), .checked(J.runs(.success(F.report(.b, [F.hiss])))),
                         .checked(J.runs(.success(F.report(.c, [F.hum])))), .checked(broken)]
        #expect(IssuesCheckJob.summary(five) == "5 checked: 3 with issues (1 broken, 1 significant, 1 minor), 2 with none found\(J.prelim)")
        #expect(IssuesCheckJob.summary([.checked(J.runs()), .refused("x"), .failed("y"), .cancelled])
                == "1 checked: 0 with issues, 1 with none found; 1 not checked, 1 failed, 1 stopped\(J.prelim)")
        // A file where no detector had anything to look at is not "none found".
        let notMedia = [DetectorRun(detector: "structure", version: 2, policy: "v2",
                                    outcome: .notApplicable(reason: "no picture or sound"), analyzedAt: F.when)]
        #expect(IssuesCheckJob.summary([.checked(notMedia), .checked(J.runs())])
                == "2 checked: 0 with issues, 1 with none found, 1 with nothing to check\(J.prelim)")
    }

    @Test("the log line: file, headline, EVERY issue's sentence, the letter, which checks ran, each detector's version and policy, the digest")
    func logLine() {
        let file = J.file("clip.mov")
        #expect(IssuesCheckJob.logLine(file: file, outcome: .checked(J.runs(.success(F.report(.b, [F.hiss, F.hum])))))
                == "check for issues: clip.mov \u{2014} 2 issues (minor): \(F.hiss); \(F.hum) \u{00B7} sound B \u{00B7} preliminary."
                + " \(J.checkedBoth) \(J.stamps)")
        #expect(IssuesCheckJob.logLine(file: file, outcome: .checked(J.runs()))
                == "check for issues: clip.mov \u{2014} \(J.cleanA) \u{00B7} preliminary. \(J.checkedBoth) \(J.stamps)")
        #expect(IssuesCheckJob.logLine(file: file, outcome: .checked(J.runs(.success(F.report(nil, notGraded: .noSound)))))
                == "check for issues: clip.mov \u{2014} No issues found \u{00B7} preliminary. Checked: structure (v3)."
                + " Not applicable: sound (video only: no sound track). Not checked: picture. \(J.stamps)")
        #expect(IssuesCheckJob.logLine(file: file, outcome: .checked(J.runs(.failure(CheckMediaSkip(reason: "ffmpeg said no")))))
                == "check for issues: clip.mov \u{2014} No issues found \u{00B7} preliminary. Checked: structure (v3)."
                + " Could not check: sound (ffmpeg said no). Not checked: picture. \(J.stamps)")
        #expect(IssuesCheckJob.logLine(file: J.file("clip.mov", digest: nil), outcome: .refused("why"))
                == "check for issues: clip.mov \u{2014} not checked: why [sha256 -]")
        #expect(IssuesCheckJob.logLine(file: file, outcome: .failed("ffmpeg said no"))
                == "check for issues: clip.mov \u{2014} failed: ffmpeg said no [sha256 111111111111]")
        #expect(IssuesCheckJob.logLine(file: file, outcome: .cancelled)
                == "check for issues: clip.mov \u{2014} stopped [sha256 111111111111]")
    }

    @Test("the log line lists every noted fact after the issues, and a broken structure issue before the sound's")
    func logLineListsTheNotes() {
        let stops = SoundFact(kind: SoundFact.quietStretches, sentence: "The sound stops for 15 s at 0:15")
        let timing = SoundFact(kind: SoundFact.timingNotJudged,
                               sentence: "Timing not judged: this format's timestamps are not exact")
        let noted = J.runs(.success(F.report(.b, [F.hiss], facts: [stops, timing, SoundFact.firstTrack(of: 2)])))
        #expect(IssuesCheckJob.logLine(file: J.file("clip.wmv"), outcome: .checked(noted))
                == "check for issues: clip.wmv \u{2014} 1 issue (minor): \(F.hiss)"
                + " (noted: The sound stops for 15 s at 0:15; Timing not judged: this format's timestamps are not exact;"
                + " Sound track 1 of 2 graded; the others were not listened to) \u{00B7} sound B \u{00B7} preliminary."
                + " \(J.checkedBoth) \(J.stamps)")
        let broken = J.runs(header: .refused(exitStatus: 1, stderr: "[mov @ 0x1] moov atom not found\n"))
        let line = IssuesCheckJob.logLine(file: J.file("clip.mov"), outcome: .checked(broken))
        #expect(line.hasPrefix("check for issues: clip.mov \u{2014} 1 issue (broken): No movie header: the file holds media"
                               + " but nothing that describes it \u{00B7} preliminary. Checked: structure (v3)."
                               + " Not applicable: sound (the file's header could not be read). Not checked: picture. ["))
        #expect(!line.contains("0x1") && !line.contains("/Volumes"), "no path and no pointer in a log sentence: \(line)")
    }

    @Test("the log line names the runs' own versions and policies, not today's")
    func logLineCarriesTheRunsVersions() {
        var report = F.report(.a)
        report.analyzerVersion = 7
        report.policyIdentity = "v9~tuned"
        #expect(IssuesCheckJob.logLine(file: J.file("clip.mov"), outcome: .checked(J.runs(.success(report))))
                .hasSuffix("Checked: sound (v7), structure (v3). Not checked: picture."
                           + " [sound v7 policy v9~tuned; structure v3 policy v2; sha256 111111111111]"))
    }

    @Test("a stored report card adds its detector to the line; its issues are listed with the others, worst first")
    func logLineWithACard() {
        let frozen = MediaCheck(kind: .freeze, verdict: .problem, sentence: "The picture is frozen the whole way through.")
        let card = MediaReportCard(tier: .full, checkedAt: F.when, fileSizeBytes: 1_000, headline: "h", checks: [frozen])
        let runs = J.answer(.success(F.report(.b, [F.hiss])), request: J.request(card: card)).runs
        #expect(runs.map(\.detector) == ["structure", "sound", "checkMedia"])
        #expect(IssuesCheckJob.logLine(file: J.file("clip.mov"), outcome: .checked(runs))
                == "check for issues: clip.mov \u{2014} 2 issues (significant): The picture is frozen the whole way through.;"
                + " \(F.hiss) \u{00B7} sound B \u{00B7} preliminary. Checked: sound (v2), structure (v3), Verify (v1)."
                + " Not checked: picture. [sound v2 policy v3; structure v3 policy v2; checkMedia v1 policy full;"
                + " sha256 111111111111]")
    }

    @Test("the START line's plan names the files and every detector with its version and policy")
    func plan() {
        let files = ["a.mov", "b.mov", "c.mov", "d.mov", "e.mov"].map { J.file($0) }
        let detectors = "(structure v3 policy v2, sound v2 policy v3, Verify v1 on"
        #expect(MediaFileOperationsCenter.issuesCheckPlan(files: Array(files.prefix(1)), storedCards: 0, policy: .default)
                == "issues of 1 file(s) \u{2014} a.mov \(detectors) 0 stored report card(s);"
                + " one header probe and one decode of the sound each; reads only)")
        #expect(MediaFileOperationsCenter.issuesCheckPlan(files: files, storedCards: 3, policy: .default)
                == "issues of 5 file(s) \u{2014} a.mov; b.mov; c.mov; and 2 more \(detectors) 3 stored report card(s);"
                + " one header probe and one decode of the sound each; reads only)")
    }
}

// MARK: - The job, through the Center

@MainActor
@Suite("Check for Issues — the job through the Center", .serialized)
struct IssuesCheckJobRunTests {
    typealias J = IssuesCheckJobFixture
    typealias F = SoundGradeFixture

    func start(_ center: MediaFileOperationsCenter, _ files: [AVSyncSide], _ checker: @escaping IssuesCheckJob.Checker,
               cards: [UUID: MediaReportCard] = [:],
               stat: @escaping AVSyncJob.Stat = J.steadyStat, vouch: @escaping AVSyncJob.Vouch = J.vouched) -> IssuesCheckJob? {
        center.startIssuesCheck(files: files, cards: cards, checker: checker, stat: stat, vouch: vouch)
    }

    @Test("a checked file: its answer in the row, its runs and its grade in the stores, and the log (START, the file's line, OUTCOME)")
    func checkedFile() async throws {
        let center = MediaFileOperationsCenter()
        let report = F.report(.b, [F.hiss, F.hum])
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check for issues: clip.mov \u{2014} issues of 1 file(s) \u{2014} clip.mov"
                             + " (structure v3 policy v2, sound v2 policy v3, Verify v1 on 0 stored report card(s);"
                             + " one header probe and one decode of the sound each; reads only)")),
            .once(.hasPrefix("check for issues: clip.mov \u{2014} 2 issues (minor): \(F.hiss); \(F.hum) \u{00B7} sound B"
                             + " \u{00B7} preliminary. \(J.checkedBoth) \(J.stamps)")),
            .once(.hasPrefix("check for issues done: clip.mov \u{2014} 2 issues (minor): \(F.hiss) (and 1 more) \u{00B7} sound B")),
            .never(.contains("left out")),
            .inOrder(.contains("issues of 1 file(s)"), .contains("2 issues (minor): \(F.hiss); "),
                     .hasPrefix("check for issues done: "))
        ) {
            let job = start(center, [J.file("clip.mov")], J.checker(["clip.mov": .success(report)]))
            await job?.task?.value
            return job
        }
        let done = try #require(job)
        #expect(done.kind == .checkIssues && done.title == "clip.mov")
        #expect(done.state == .finished(summary: "2 issues (minor): \(F.hiss) (and 1 more) \u{00B7} sound B\(J.prelim)"))
        #expect(done.finishedAt != nil && done.fraction == 1)
        #expect(done.items.first?.outcome == .checked(J.runs(.success(report))))
        // The runs, by digest: what the Inspector's list is built from.
        let kept = center.issueRuns.runs(for: AVSyncAppFixture.d1)
        #expect(kept.map(\.detector) == ["sound", "structure"])
        #expect(kept == J.runs(.success(report)).sorted { $0.detector < $1.detector })
        #expect(center.issueRuns.list(for: AVSyncAppFixture.d1).issues.map(\.issue.sentence) == [F.hiss, F.hum])
        // The sound report behind the sound run: the letter line still has its grade.
        #expect(center.soundGrades.entry(forDigest: AVSyncAppFixture.d1)?.report == report)
        #expect(center.soundGrades.entry(forDigest: AVSyncAppFixture.d1)?.filename == "clip.mov")
    }

    @Test("several files: one job, one item each, read one after the other in order; a refused file keeps nothing")
    func severalFiles() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let files = [J.file("a.mov", digest: F.digest(1)), J.file("b.mov", digest: F.digest(2)),
                     J.file("c.mov", digest: F.digest(3)), J.file("d.mov", digest: nil),
                     J.file("e.mov", digest: F.digest(5)), J.file("f.mov", digest: F.digest(6))]
        let sounds: [String: J.Sound] = [
            "b.mov": .success(F.report(.c, [F.hum])),
            "c.mov": .failure(CheckMediaSkip(reason: "the sound could not be decoded to its end")),
            "e.mov": .success(F.report(nil, notGraded: .noSound))]
        let headers: [String: IssuesProbe.Header] = ["f.mov": .toolFailed(reason: "the drive did not answer in 30 s")]
        let (job, _) = await expectingLog(
            .exactly(6, .all(.hasPrefix("check for issues: "), .contains("sha256 "), .contains(".mov \u{2014} "))),
            .once(.hasPrefix("check for issues: c.mov \u{2014} No issues found \u{00B7} preliminary. Checked: structure (v3)."
                             + " Could not check: sound (the sound could not be decoded to its end).")),
            .once(.hasPrefix("check for issues: d.mov \u{2014} not checked: d.mov has no whole-file fingerprint yet")),
            .once(.hasPrefix("check for issues: e.mov \u{2014} No issues found \u{00B7} preliminary. Checked: structure (v3)."
                             + " Not applicable: sound (video only: no sound track).")),
            .once(.hasPrefix("check for issues: f.mov \u{2014} failed: structure: the drive did not answer in 30 s;"
                             + " sound: the file's header could not be read: the drive did not answer in 30 s [sha256 ")),
            .once(.hasPrefix("check for issues done: 6 files \u{2014} 4 checked: 1 with issues (1 significant),"
                             + " 3 with none found; 1 not checked, 1 failed"))
        ) {
            let job = start(center, files, J.checker(sounds, headers: headers, calls: calls))
            await job?.task?.value
            return job
        }
        let done = try #require(job)
        #expect(center.jobs.count == 1 && done.items.count == 6 && done.title == "6 files")
        #expect(calls.all == ["a.mov", "b.mov", "c.mov", "e.mov", "f.mov"], "d.mov was refused and must not be read")
        #expect(done.items[2].outcome == .checked(J.runs(sounds["c.mov"] ?? .success(F.report(.a)))))
        if case .failed = done.items[5].outcome {} else { Issue.record("f.mov: \(String(describing: done.items[5].outcome))") }
        // Runs: every file that was read keeps them — a failed detector's too (the list says what could not be checked).
        #expect(center.issueRuns.list(for: F.digest(1)).headline == "No issues found")
        #expect(center.issueRuns.list(for: F.digest(2)).worst == .significant)
        #expect(center.issueRuns.list(for: F.digest(3)).checkedLine
                == "Checked: structure (v3). Could not check: sound (the sound could not be decoded to its end). Not checked: picture.")
        #expect(center.issueRuns.list(for: F.digest(5)).summary(of: "sound") == nil)
        #expect(center.issueRuns.list(for: F.digest(6)).headline == "Could not be checked")
        #expect(!center.issueRuns.list(for: F.digest(4)).isChecked)
        // Grades: A, C and the not-graded report; never the failed decode's or the refused file's.
        #expect(center.soundGrades.count == 3)
        #expect(center.soundGrades.entry(forDigest: F.digest(1))?.report.quality.grade == .a)
        #expect(center.soundGrades.entry(forDigest: F.digest(2))?.report.quality.grade == .c)
        #expect(center.soundGrades.entry(forDigest: F.digest(3)) == nil)
        #expect(center.soundGrades.entry(forDigest: F.digest(5))?.report.quality.notGraded == .noSound)
    }

    @Test("a file with no sound track finishes with the structure check's answer — it is an answer, not a failure")
    func videoOnlyIsAnAnswer() async throws {
        let center = MediaFileOperationsCenter()
        let job = start(center, [J.file("mute.mov")], J.checker(["mute.mov": .success(F.report(nil, notGraded: .noSound))]))
        await job?.task?.value
        #expect(job?.state == .finished(summary: "No issues found\(J.prelim)"))
    }

    @Test("each file's stored report card reaches its own check, and only its own")
    func cardsReachTheirFiles() async throws {
        let center = MediaFileOperationsCenter()
        let a = J.file("a.mov", digest: F.digest(1)), b = J.file("b.mov", digest: F.digest(2))
        let frozen = MediaCheck(kind: .freeze, verdict: .warning, sentence: "The picture is frozen for 62 % of its length.")
        let card = MediaReportCard(tier: .full, checkedAt: F.when, fileSizeBytes: 1_000, headline: "h", checks: [frozen])
        let job = start(center, [a, b], J.checker(), cards: [a.recordID: card])
        await job?.task?.value
        let withCard = center.issueRuns.list(for: F.digest(1)), without = center.issueRuns.list(for: F.digest(2))
        #expect(withCard.issues.map(\.issue.sentence) == ["The picture is frozen for 62 % of its length."])
        #expect(withCard.issues.first?.detector == "checkMedia" && withCard.worst == .minor)
        #expect(withCard.checkedLine == "Checked: sound (v2), structure (v3), Verify (v1). Not checked: picture.")
        #expect(without.issues.isEmpty && without.checkedLine == J.checkedBoth)
    }

    @Test("a tool that fails on every detector: the reasons in the row, FAILED in the log, no grade kept")
    func failedFile() async throws {
        let center = MediaFileOperationsCenter()
        let why = "structure: ffprobe not found; sound: the file's header could not be read: ffprobe not found"
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check for issues FAILED: clip.mov \u{2014} failed: \(why)"))
        ) {
            let job = start(center, [J.file("clip.mov")],
                            J.checker(headers: ["clip.mov": .toolFailed(reason: "ffprobe not found")]))
            await job?.task?.value
            return job
        }
        #expect(job?.state == .failed(message: "failed: \(why)"))
        #expect(job?.wasRefused == false)
        #expect(center.soundGrades.isEmpty)
        // TRUTH: a tool failure is never a verdict — the list holds no issue, and does not say "No issues".
        let list = center.issueRuns.list(for: AVSyncAppFixture.d1)
        #expect(list.issues.isEmpty && list.worst == nil && list.headline == "Could not be checked")
    }

    @Test("a checker that throws is a failure with the error in words; nothing is kept")
    func thrownError() async throws {
        struct Boom: Error, CustomStringConvertible { var description: String { "the pipe closed" } }
        let center = MediaFileOperationsCenter()
        let job = start(center, [J.file("clip.mov")], { _, _, _ in throw Boom() })
        await job?.task?.value
        #expect(job?.items.first?.outcome == .failed("the pipe closed"))
        #expect(center.soundGrades.isEmpty && !center.issueRuns.list(for: AVSyncAppFixture.d1).isChecked)
    }

    @Test("refused before reading: nothing is read, the OUTCOME says refused, nothing is kept")
    func refusedFile() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check for issues refused: clip.mov \u{2014} not checked: clip.mov may have changed"
                             + " since its whole-file fingerprint was taken \u{2014} run Full Hashes again")),
            .never(.hasPrefix("check for issues done: "))
        ) {
            // A file whose stamp exists but no longer describes it (no stamp at all is another refusal: Codex #417-1).
            let stamped = J.file("clip.mov", fixity: ContentFixity(digest: AVSyncAppFixture.d1, byteCount: 1_000,
                                                                   stamp: FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0),
                                                                   computedAt: Date()))
            let job = start(center, [stamped], J.checker(calls: calls), vouch: { _ in false })
            await job?.task?.value
            return job
        }
        #expect(calls.all.isEmpty, "a file whose stamp no longer matches must not be read")
        #expect(job?.wasRefused == true)
        #expect(center.soundGrades.isEmpty && !center.issueRuns.list(for: AVSyncAppFixture.d1).isChecked)
    }

    @Test("a file that changes while it is read keeps no run and no grade")
    func changedDuringRead() async throws {
        let center = MediaFileOperationsCenter()
        let read = AVSyncCallCounter()
        let stat: AVSyncJob.Stat = { _ in
            AVSyncJob.FileStamp(size: 1_000, modified: Date(timeIntervalSince1970: read.count < 1 ? 1 : 2))
        }
        let checker: IssuesCheckJob.Checker = { request, _, _ in
            read.bump()
            return J.answer(.success(F.report(.c, [F.hum])), request: request)
        }
        let job = start(center, [J.file("clip.mov")], checker, stat: stat)
        await job?.task?.value
        #expect(job?.items.first?.outcome == .refused("the file changed while it was being read"))
        #expect(center.soundGrades.isEmpty && !center.issueRuns.list(for: AVSyncAppFixture.d1).isChecked)
    }

    @Test("Codex #409 F1, the verb too: a file REPLACED during the read with the same size and modification time keeps no run — the digest's stamp must vouch for it after the read as before")
    func replacedDuringReadSameSizeAndDate() async throws {
        let center = MediaFileOperationsCenter()
        let asked = AVSyncCallCounter()
        let vouch: AVSyncJob.Vouch = { _ in
            asked.bump()
            return asked.count <= 1          // vouched for at the gate; another file's identity after the read
        }
        let job = start(center, [J.file("clip.mov")], J.checker(["clip.mov": .success(F.report(.c, [F.hum]))]), vouch: vouch)
        await job?.task?.value
        #expect(job?.items.first?.outcome == .refused("the file changed while it was being read"))
        #expect(center.soundGrades.isEmpty && !center.issueRuns.list(for: AVSyncAppFixture.d1).isChecked)
    }

    @Test("Codex #409 F1, the verb too: a file gone between the gate and the read is 'not reachable', never a read")
    func goneAfterTheGate() async throws {
        let center = MediaFileOperationsCenter()
        let stats = AVSyncCallCounter()
        let stat: AVSyncJob.Stat = { path in
            stats.bump()
            return stats.count <= 1 ? J.steadyStat(path) : nil
        }
        let calls = AVSyncPathLog()
        let job = start(center, [J.file("clip.mov")], J.checker(calls: calls), stat: stat)
        await job?.task?.value
        #expect(job?.items.first?.outcome == .refused("clip.mov is not reachable \u{2014} connect its drive"))
        #expect(calls.all.isEmpty, "nothing was read")
        #expect(!center.issueRuns.list(for: AVSyncAppFixture.d1).isChecked)
    }

    @Test("always runs again: a second check of the same file replaces its runs")
    func runsAgain() async throws {
        let center = MediaFileOperationsCenter()
        let first = start(center, [J.file("clip.mov")], J.checker(["clip.mov": .success(F.report(.c, [F.hum]))]))
        await first?.task?.value
        #expect(center.issueRuns.list(for: AVSyncAppFixture.d1).worst == .significant)
        let calls = AVSyncPathLog()
        let second = start(center, [J.file("clip.mov")], J.checker(calls: calls))
        await second?.task?.value
        #expect(calls.all == ["clip.mov"], "nothing is skipped because a run exists")
        let list = center.issueRuns.list(for: AVSyncAppFixture.d1)
        #expect(list.issues.isEmpty && list.headline == "No issues found" && list.summary(of: "sound") == "A")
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
        #expect(job.state == .finished(summary: "2 checked: 0 with issues, 2 with none found\(J.prelim)"))
    }

    @Test("a read that reports only 'alive' (no stated length) reaches its answer; the bar does not move on it")
    func aliveWithoutAFraction() async throws {
        let center = MediaFileOperationsCenter()
        let latch = try await J.latch()
        let ticked = AVSyncCallCounter()
        let checker: IssuesCheckJob.Checker = { request, _, progress in
            for _ in 0..<50 { progress(nil) }
            ticked.bump()
            try await latch.wait()
            await latch.signal()
            return J.answer(request: request)
        }
        let job = try #require(start(center, [J.file("clip.mov")], checker))
        await J.until("the checker has reported") { ticked.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(job.fraction == 0 && job.subtitle == "Reading clip.mov (0 %)", "\(job.fraction) \(job.subtitle)")
        #expect(job.state == .running && job.isWatchingForStall)
        await latch.signal()
        await job.task?.value
        #expect(job.state == .finished(summary: J.cleanA + J.prelim))
    }

    @Test("Stop mid-file: the read is cancelled, the row says Stopped, the next file is not read, nothing is kept")
    func stop() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let latch = try await J.latch()
        let files = [J.file("a.mov", digest: F.digest(1)), J.file("b.mov", digest: F.digest(2))]
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check for issues cancelled: 2 files")),
            .once(.hasPrefix("check for issues: a.mov \u{2014} stopped ["))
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
        #expect(!center.issueRuns.list(for: F.digest(1)).isChecked && !center.issueRuns.list(for: F.digest(2)).isChecked)
        #expect(job?.finishedAt != nil)
    }

    @Test("Pause holds the read through the job's ProcessControl; Resume continues to the answer")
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
        #expect(job.state == .finished(summary: J.cleanA + J.prelim))
        #expect(center.soundGrades.count == 1 && center.issueRuns.list(for: AVSyncAppFixture.d1).isChecked)
    }

    @Test("a second start for a file already being checked is refused, loudly; a new file beside it still starts")
    func duplicateStart() async throws {
        let center = MediaFileOperationsCenter()
        let latch = try await J.latch()
        let a = J.file("a.mov", digest: F.digest(1)), b = J.file("b.mov", digest: F.digest(2))
        let first = try #require(start(center, [a], J.held(latch)))
        let (second, _) = await expectingLog(
            .once(.hasPrefix("check for issues refused: the selected file(s) are already being checked; nothing was started"))
        ) {
            start(center, [a], J.checker())
        }
        #expect(second == nil && center.jobs.count == 1)
        // A start that leaves a row out says which, once.
        let (started, _) = await expectingLog(
            .once(.hasPrefix("check for issues: 2 selected file(s) left out \u{2014}"
                             + " 1 removed or not on a connected drive (gone.mov); 1 already being checked (a.mov)")),
            .inOrder(.contains("issues of 1 file(s) \u{2014} b.mov"), .contains("selected file(s) left out"))
        ) {
            let job = center.startIssuesCheck(files: [a, b], notEligible: ["gone.mov"], checker: J.checker(),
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
            .once(.hasPrefix("check for issues refused: no file was given; nothing was started"))
        ) {
            start(center, [], J.checker())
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
        let store = IssueRunStore(), grades = SoundGradeResultStore()
        let job = IssuesCheckJob(files: files, store: store, soundGrades: grades,
                                 gatesFor: { paths in asked.add(paths.joined(separator: ",")); return [gate] },
                                 checker: J.held(latch, calls: events), stat: J.steadyStat, vouch: J.vouched)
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
        #expect(job.state == .finished(summary: "2 checked: 0 with issues, 2 with none found\(J.prelim)"))
        // Released at the end: a fresh wait is granted at once.
        let free = AVSyncCallCounter()
        let taker = Task { try await gate.semaphore.wait(); free.bump() }
        await J.until("the gate is free after the job") { free.count == 1 }
        taker.cancel()
        #expect(grades.count == 2 && store.revision == 2)
    }

    @Test("through the Center a spinning disk gets its gate; a refused file takes none")
    func centerGates() async throws {
        let center = MediaFileOperationsCenter()
        center.mediaTechForPath = { _ in .hdd }
        let file = J.file("clip.mov")
        let gate = try #require(center.gatePlan(forPaths: [file.path]).first)
        try await gate.semaphore.wait()   // another job holds the drive
        let refused = try #require(start(center, [J.file("gone.mov", digest: nil)], J.checker()))
        await refused.task?.value         // would hang here if a refusal waited for the drive
        #expect(refused.wasRefused)
        let job = try #require(start(center, [file], J.checker()))
        await J.until("the job queues behind the drive") { job.subtitle.hasPrefix("Waiting for ") }
        #expect(job.state == .running)
        await gate.semaphore.signal()
        await job.task?.value
        #expect(job.state == .finished(summary: J.cleanA + J.prelim))
    }

    // MARK: Isolation and scale

    @Test("poisoned input: a path that does not exist, an empty name and a zero size are refused, not read")
    func poisonedFiles() async throws {
        let center = MediaFileOperationsCenter()
        let calls = AVSyncPathLog()
        let files = [AVSyncSide(recordID: UUID(), filename: "", path: "", sizeBytes: 0, durationSeconds: 0, digest: F.digest(1)),
                     J.file("ghost.mov", digest: F.digest(2), size: 0)]
        // The REAL stat and vouch: nothing is on disk at these paths.
        let job = try #require(center.startIssuesCheck(files: files, checker: J.checker(calls: calls)))
        await job.task?.value
        #expect(calls.all.isEmpty && job.wasRefused && center.soundGrades.isEmpty)
        #expect(job.items.allSatisfy { if case .refused = $0.outcome { true } else { false } })
        #expect(!center.issueRuns.list(for: F.digest(1)).isChecked && !center.issueRuns.list(for: F.digest(2)).isChecked)
    }

    @Test("poisoned answer: a checker that returns no run at all is a failure, never 'No issues'")
    func emptyAnswer() async throws {
        let center = MediaFileOperationsCenter()
        let job = start(center, [J.file("clip.mov")], { _, _, _ in IssuesProbe.Answer(runs: [], sound: nil) })
        await job?.task?.value
        #expect(job?.items.first?.outcome == .failed("nothing was checked"))
        #expect(center.issueRuns.list(for: AVSyncAppFixture.d1).headline == "Not checked yet")
    }

    @Test("scale: 2,500 files through one job in well under 20 s; both stores hold their cap, not more",
          .timeLimit(.minutes(1)))
    func scale() async throws {
        let center = MediaFileOperationsCenter()
        let count = SoundGradeResultStore.cap + 500
        let files = (0..<count).map { J.file("f\($0).mov", digest: F.digest(10_000 + $0)) }
        let clock = ContinuousClock()
        let started = clock.now
        let job = try #require(start(center, files, J.checker()))
        await job.task?.value
        #expect(clock.now - started < .seconds(20), "\(clock.now - started)")
        #expect(job.state == .finished(summary: "\(count) checked: 0 with issues, \(count) with none found\(J.prelim)"))
        #expect(center.soundGrades.count == SoundGradeResultStore.cap)
        // The oldest 500 files' runs were let go; the newest are there.
        #expect(!center.issueRuns.list(for: F.digest(10_000)).isChecked)
        #expect(center.issueRuns.list(for: F.digest(10_000 + count - 1)).isChecked)
    }
}
