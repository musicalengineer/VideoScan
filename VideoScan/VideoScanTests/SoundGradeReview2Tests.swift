// SoundGradeReview2Tests.swift — the second reviewer round on Sound Grade
// (app side), adopted from the reviewer's file. Each test names what it pins.
// Numbers a test measures are printed with the prefix SG2NUM.

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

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
        let fault = M.Fault(name: name, expr: try #require(Self.quietFaults[name]), expect: .flagged(.soundContinuity))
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
        let log = SoundGradeJob.gradeWords(report.quality)
        sg2Say("two tracks: line=\(line) | log=\(log)")
        let saysSo = [line, help, log].contains { $0.localizedCaseInsensitiveContains("track") }
            || report.quality.facts.contains { $0.sentence.localizedCaseInsensitiveContains("track") }
        #expect(saysSo, "shown: \"\(line)\" — the clipped second track was never read and nothing says so")
        // The exact words, in all three places (the fix): the line, the tooltip, the log.
        #expect(line == "A \u{2014} nothing found \u{00B7} track 1 of 2")
        #expect(help.contains("Also noted: Sound track 1 of 2 graded; the others were not listened to"))
        #expect(log == "grade A \u{2014} nothing found \u{00B7} track 1 of 2")
        #expect(report.quality.facts.map(\.kind) == [SoundFact.firstTrackOnly])
        #expect(report.measurements?.soundTrackCount == 2)
    }
}
