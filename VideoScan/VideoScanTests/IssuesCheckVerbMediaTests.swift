// IssuesCheckVerbMediaTests.swift — Check for Issues end to end with real
// ffprobe and ffmpeg (docs/design/issues.md §8.5): catalog rows for files
// made in test scratch, the row menu's own target rule, ONE job through the
// Center with the real IssuesProbe.check, the real stat and the real stamp
// check — and the runs that land in the session store, the list the
// Inspector builds from them, and the grade behind the letter line.
//
// Media matrix: SoundFaultMatrix's five containers (mov/prores+pcm,
// mp4/h264+aac, mkv/ffv1+pcm, mxf, avi), a healthy full-range programme and
// the "clipped" fault in each; a picture with no sound track; a sound track
// that is silent throughout; an audio-only file; a file with no movie
// header; and a stored report card. Nothing of Rick's is read; the job
// writes nothing beside the files (checked).

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

@MainActor
@Suite("Check for Issues — the verb, real ffmpeg (media matrix)", .serialized, .scratchCleanup)
struct IssuesCheckVerbMediaTests {
    typealias M = SoundFaultMatrix

    /// A catalog row for a file on disk, with the whole-file SHA-256 and the
    /// stamp it was taken under — what Full Hashes leaves on a record.
    static func record(_ path: String, stream: StreamType = .videoAndAudio) throws -> VideoRecord {
        let r = VideoRecord()
        r.fullPath = path
        r.filename = (path as NSString).lastPathComponent
        r.sizeBytes = try #require(((try FileManager.default.attributesOfItem(atPath: path))[.size] as? NSNumber)?.int64Value)
        r.durationSeconds = M.seconds
        r.streamTypeRaw = stream.rawValue
        r.contentFixity = ContentFixity(digest: MFOVerbHarness.sha256(path), byteCount: r.sizeBytes,
                                        stamp: try #require(FileIdentityStamp.capture(path: path)))
        return r
    }

    static func list(_ center: MediaFileOperationsCenter, _ rec: VideoRecord) -> IssueList {
        center.issueRuns.list(for: CatalogCommit.digest(of: rec))
    }

    @Test("a menu-level start over a healthy and a clipped file in every container, and a picture with no sound: the runs, the list and the grade",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)))
    func endToEnd() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let clipped = try #require(M.faults.first { $0.name == "clipped" })
        let mute = try #require(M.faults.first { $0.name == "no sound track" })
        var healthyRecs: [VideoRecord] = [], clippedRecs: [VideoRecord] = []
        for c in M.Container.allCases {
            healthyRecs.append(try Self.record(try M.generate(SoundGradeProbeTests.healthy, c, into: dir)))
            if !clipped.skip.contains(c) { clippedRecs.append(try Self.record(try M.generate(clipped, c, into: dir))) }
        }
        let noSound = try Self.record(try M.generate(mute, .mov, into: dir), stream: .videoOnly)
        let selection = healthyRecs + clippedRecs + [noSound]
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let hashesBefore = selection.map { MFOVerbHarness.sha256($0.fullPath) }

        // The row menu's rule: every live file on a connected drive, the picture-only one too.
        let targets = CatalogRowMenuRules.issuesCheckTargets(selection) { FileManager.default.fileExists(atPath: $0) }
        #expect(targets.count == selection.count)

        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: targets))
        await job.task?.value
        #expect(center.jobs.count == 1, "one job for the whole selection")
        guard case .finished = job.state else {
            Issue.record("expected finished: \(job.state) — \(job.items.map { $0.outcome?.words ?? "-" })"); return
        }
        #expect(job.fraction == 1)

        for rec in healthyRecs {
            let list = Self.list(center, rec)
            #expect(list.issues.isEmpty && list.headline == "No issues found",
                    "\(rec.filename): \(list.issues.map(\.issue.sentence))")
            #expect(list.summary(of: "sound") == "A", "\(rec.filename)")
            #expect(list.checkedLine == "Checked: sound (v2), structure (v3). Not checked: picture.", "\(rec.filename)")
            #expect(list.isPreliminary, "nothing is declared checked yet")
            // The letter line still has its grade.
            let entry = try #require(center.soundGrades.entry(forDigest: CatalogCommit.digest(of: rec)), "\(rec.filename)")
            #expect(SoundGradeResultStore.line(for: entry.report) == "A \u{2014} nothing found (preliminary)", "\(rec.filename)")
        }
        for rec in clippedRecs {
            let list = Self.list(center, rec)
            let clippedIssue = try #require(list.issues.first { $0.issue.kind == "sound.clipping" },
                                            "\(rec.filename): \(list.issues.map(\.issue.sentence))")
            #expect(clippedIssue.detector == "sound" && clippedIssue.isPreliminary)
            #expect(list.worst == .minor || list.worst == .significant, "sound is never broken: \(String(describing: list.worst))")
            let entry = try #require(center.soundGrades.entry(forDigest: CatalogCommit.digest(of: rec)), "\(rec.filename)")
            let grade = try #require(entry.report.quality.grade)
            #expect(grade != .a && list.summary(of: "sound") == grade.rawValue, "\(rec.filename)")
            // TRUTH: the shown issue is what a fresh measurement of the same bytes says — its words and its numbers.
            let fresh = try await SoundGradeProbe.grade(path: rec.fullPath).get()
            let finding = try #require(fresh.quality.findings.first { $0.kind == .clipping })
            #expect(clippedIssue.issue.sentence == finding.sentence, "\(rec.filename)")
            #expect(clippedIssue.issue.evidence.map(\.value) == finding.evidence.map(\.value), "\(rec.filename)")
            let row = try #require(IssuesSectionModel(list: list).rows.first { $0.text == finding.sentence })
            #expect(row.evidence == finding.evidence.map { "\($0.label): \($0.value)" }, "\(rec.filename)")
        }
        // A picture with no sound track: the structure check looked; sound is "video only", not an issue.
        let mutedList = Self.list(center, noSound)
        #expect(mutedList.issues.isEmpty && mutedList.headline == "No issues found")
        #expect(mutedList.checkedLine == "Checked: structure (v3). Not applicable: sound (video only: no sound track)."
                + " Not checked: picture.")
        #expect(mutedList.summary(of: "sound") == nil)

        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before,
                "the job writes nothing beside the files it reads")
        #expect(selection.map { MFOVerbHarness.sha256($0.fullPath) } == hashesBefore, "the media is read, never changed")
    }

    @Test("Rick 2026-11-30: a sound track that is silent throughout is the one issue 'No sound', yellow — never red",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func silentTrackIsNoSound() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let silent = try #require(M.faults.first { $0.name.localizedCaseInsensitiveContains("silen") },
                                  "the fault matrix has no silent case: \(M.faults.map(\.name))")
        let rec = try Self.record(try M.generate(silent, .mov, into: dir))
        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: [rec]))
        await job.task?.value
        let list = Self.list(center, rec)
        let noSound = list.issues.filter { $0.detector == "sound" }
        #expect(noSound.map(\.issue.kind) == ["sound.noSound"], "\(list.issues.map(\.issue.sentence)) — \(job.subtitle)")
        #expect(noSound.first?.issue.severity == .minor && noSound.first?.issue.sentence.hasPrefix("No sound") == true)
        #expect(IssuesSectionModel.colorName(noSound.first?.issue.severity) == "yellow")
        #expect(list.summary(of: "sound") == nil, "a silent track has no letter")
    }

    @Test("one-sided sound is a yellow issue whose fix is a verb the app has: the row offers Balance Audio",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func oneSidedOffersBalanceAudio() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let dead = try #require(M.faults.first { $0.name == "left channel dead all through" })
        let rec = try Self.record(try M.generate(dead, .mov, into: dir))
        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: [rec]))
        await job.task?.value
        let list = Self.list(center, rec)
        let balance = try #require(list.issues.first { $0.issue.kind == "sound.balance" },
                                   "\(list.issues.map(\.issue.sentence)) — \(job.subtitle)")
        #expect(balance.issue.severity == .minor && balance.issue.fix == "Balance Audio")
        let row = try #require(IssuesSectionModel(list: list).rows.first { $0.text == balance.issue.sentence })
        #expect(row.fixVerb == "Balance Audio" && row.fixWords == nil)
        #expect(IssueFixVerbs.inApp["Balance Audio"] != nil)
    }

    @Test("an audio-only file, asked for by hand, is still graded (the background path would leave it to structure)",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func audioOnlyIsGradedByHand() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let out = dir.appendingPathComponent("test_issues_audio_only.wav").path
        try CleanupTestMedia.runFFmpeg(
            ["-f", "lavfi", "-i", "aevalsrc=\(SoundGradeReview2TruthTests.left)|\(SoundGradeReview2TruthTests.right):s=48000:d=20",
             "-c:a", "pcm_s16le"], output: out)
        let rec = try Self.record(out, stream: .audioOnly)
        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: [rec]))
        await job.task?.value
        let list = Self.list(center, rec)
        #expect(list.summary(of: "sound") != nil, "graded: \(list.checkedLine) — \(job.subtitle)")
        #expect(list.checkedLine.hasPrefix("Checked: sound (v2), structure (v3)."), "\(list.checkedLine)")
        // The same report through the background's door is structure-only.
        let report = try #require(center.soundGrades.entry(forDigest: CatalogCommit.digest(of: rec))?.report)
        #expect(SoundIssueAdapter.run(report, isAudioOnly: true, asked: .inBackground).outcome
                == .notApplicable(reason: "audio-only: structure check only"))
    }

    @Test("a file with no movie header is the structure detector's broken issue; the sound has nothing to listen to; no grade is kept",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func noMovieHeader() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let whole = try M.generate(SoundGradeProbeTests.healthy, .mp4, into: dir)
        // Cut the file before its end: an mp4 written by ffmpeg keeps its header (moov) last.
        let cut = dir.appendingPathComponent("test_issues_no_header.mp4")
        let data = try Data(contentsOf: URL(fileURLWithPath: whole), options: .mappedIfSafe)
        try data.prefix(data.count / 2).write(to: cut)
        let rec = try Self.record(cut.path)
        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: [rec]))
        await job.task?.value
        let list = Self.list(center, rec)
        #expect(list.issues.map(\.issue.kind) == ["structure.noMovieHeader"], "\(list.issues.map(\.issue.sentence)) — \(job.subtitle)")
        #expect(list.worst == .broken && IssuesSectionModel.colorName(list.worst) == "red")
        #expect(list.checkedLine == "Checked: structure (v3). Not applicable: sound (the file's header could not be read)."
                + " Not checked: picture.")
        #expect(center.soundGrades.isEmpty)
        for issue in list.issues {
            #expect(!issue.issue.sentence.contains("/") && !issue.issue.sentence.contains(dir.lastPathComponent),
                    "a path in a sentence: \(issue.issue.sentence)")
        }
    }

    @Test("a stored report card's problem rows are listed with the measured ones, in the card's own words",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func storedCard() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let rec = try Self.record(try M.generate(SoundGradeProbeTests.healthy, .mov, into: dir))
        let frozen = MediaCheck(kind: .freeze, verdict: .problem, sentence: "The picture is frozen the whole way through.",
                                evidence: [MediaEvidence("Stretches", "1"), MediaEvidence("Total", "0:30")],
                                fix: "Watch the frozen stretches; a tape dropout or a stuck encoder looks like this.")
        rec.mediaReportCard = MediaReportCard(tier: .full, checkedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                              fileSizeBytes: rec.sizeBytes, headline: "h", checks: [frozen])
        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: [rec]))
        await job.task?.value
        let list = Self.list(center, rec)
        #expect(list.issues.map(\.issue.sentence) == [frozen.sentence], "\(job.subtitle)")
        #expect(list.issues.first?.detector == "checkMedia" && list.worst == .significant)
        #expect(list.checkedLine == "Checked: sound (v2), structure (v3), Verify (v1). Not checked: picture.")
        let row = try #require(IssuesSectionModel(list: list).rows.first)
        #expect(row.evidence == ["Stretches: 1", "Total: 0:30"] && row.fixVerb == nil && row.fixWords == frozen.fix)
        // A card taken at another size is not this file's card.
        rec.mediaReportCard?.fileSizeBytes = rec.sizeBytes + 1
        let again = try #require(center.startIssuesCheck(records: [rec]))
        await again.task?.value
        let stale = Self.list(center, rec)
        #expect(stale.issues.isEmpty)
        #expect(stale.checkedLine.contains("Not applicable: Verify (the stored report card is for a file of another size)."))
    }

    @Test("a file whose bytes changed after its fingerprint was taken is refused, not checked",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable))
    func changedFileIsRefused() async throws {
        let dir = try TestScratch.unique("test_issues_verb_")
        let path = try M.generate(SoundGradeProbeTests.healthy, .mov, into: dir)
        let rec = try Self.record(path)
        // Same size, later bytes: the stored stamp no longer describes the file.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seek(toOffset: UInt64(rec.sizeBytes / 2))
        try handle.write(contentsOf: Data(repeating: 0x55, count: 64))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 120)], ofItemAtPath: path)

        let center = MediaFileOperationsCenter()
        let job = try #require(center.startIssuesCheck(records: [rec]))
        await job.task?.value
        #expect(job.wasRefused)
        #expect(job.items.first?.outcome == .refused("\(rec.filename) may have changed since its whole-file fingerprint was taken"
                                                     + " \u{2014} run Full Hashes again"))
        #expect(center.soundGrades.isEmpty && !Self.list(center, rec).isChecked)
    }
}
