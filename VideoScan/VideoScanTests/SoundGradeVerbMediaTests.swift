// SoundGradeVerbMediaTests.swift — Check Sound Quality end to end with real
// ffmpeg (docs/design/sound_grade.md §6): catalog rows for files made in test
// scratch, the row menu's own target rule, ONE job through the Center with
// the real SoundGradeProbe.grade, the real stat and the real stamp check —
// and the grade that lands in the session store and in the shown line.
//
// Media matrix: SoundFaultMatrix's five containers (mov/prores+pcm,
// mp4/h264+aac, mkv/ffv1+pcm, mxf, avi), a healthy full-range programme and
// the "clipped" fault in each. Nothing of Rick's is read; the job writes
// nothing beside the files (checked).

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

@MainActor
@Suite("Sound Grade — the verb, real ffmpeg (media matrix)", .serialized, .scratchCleanup)
struct SoundGradeVerbMediaTests {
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

    @Test("a menu-level start over a healthy and a clipped file in every container: a stored A and a stored non-A each",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)))
    func endToEnd() async throws {
        let dir = try TestScratch.unique("test_sound_grade_verb_")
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

        // The row menu's rule: the picture-only file is not a target (the item acts on the rest).
        let targets = CatalogRowMenuRules.soundGradeTargets(selection) { FileManager.default.fileExists(atPath: $0) }
        #expect(targets.count == healthyRecs.count + clippedRecs.count)
        #expect(!targets.contains { $0.id == noSound.id })

        let center = MediaFileOperationsCenter()
        let job = try #require(center.startSoundGrade(records: targets))
        await job.task?.value
        #expect(center.jobs.count == 1, "one job for the whole selection")
        guard case .finished = job.state else {
            Issue.record("expected finished: \(job.state) — \(job.items.map { $0.outcome?.words ?? "-" })"); return
        }
        #expect(job.fraction == 1)

        for rec in healthyRecs {
            let entry = try #require(center.soundGrades.entry(forDigest: CatalogCommit.digest(of: rec)), "\(rec.filename)")
            #expect(entry.report.quality.grade == .a, "\(rec.filename): \(entry.report.quality.sentence)")
            #expect(SoundGradeResultStore.line(for: entry.report) == "A \u{2014} nothing found", "\(rec.filename)")
            #expect(entry.report.sync == nil, "no Sound Sync state in this stage")
        }
        for rec in clippedRecs {
            let entry = try #require(center.soundGrades.entry(forDigest: CatalogCommit.digest(of: rec)), "\(rec.filename)")
            let grade = try #require(entry.report.quality.grade, "\(rec.filename): \(entry.report.quality.sentence)")
            #expect(grade != .a, "\(rec.filename)")
            #expect(entry.report.quality.findings.contains { $0.kind == .clipping },
                    "\(rec.filename): \(entry.report.quality.findings.map(\.sentence))")
            let line = SoundGradeResultStore.line(for: entry.report)
            #expect(line.hasPrefix("\(grade.rawValue) \u{2014} machine estimate \u{00B7} "), "\(line)")
            // TRUTH: the shown grade is what a fresh measurement of the same bytes says.
            let fresh = try await SoundGradeProbe.grade(path: rec.fullPath).get()
            #expect(fresh.quality == entry.report.quality, "\(rec.filename)")
        }
        #expect(center.soundGrades.count == targets.count)
        #expect(center.soundGrades.entry(forDigest: CatalogCommit.digest(of: noSound)) == nil)

        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before,
                "the job writes nothing beside the files it reads")
        #expect(selection.map { MFOVerbHarness.sha256($0.fullPath) } == hashesBefore, "the media is read, never changed")
    }

    @Test("a file whose bytes changed after its fingerprint was taken is refused, not graded",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable))
    func changedFileIsRefused() async throws {
        let dir = try TestScratch.unique("test_sound_grade_verb_")
        let path = try M.generate(SoundGradeProbeTests.healthy, .mov, into: dir)
        let rec = try Self.record(path)
        // Same size, later bytes: the stored stamp no longer describes the file.
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seek(toOffset: UInt64(rec.sizeBytes / 2))
        try handle.write(contentsOf: Data(repeating: 0x55, count: 64))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 120)], ofItemAtPath: path)

        let center = MediaFileOperationsCenter()
        let job = try #require(center.startSoundGrade(records: [rec]))
        await job.task?.value
        #expect(job.wasRefused)
        #expect(job.items.first?.outcome == .refused("\(rec.filename) may have changed since its whole-file fingerprint was taken"
                                                     + " \u{2014} run Full Hashes again"))
        #expect(center.soundGrades.isEmpty)
    }
}
