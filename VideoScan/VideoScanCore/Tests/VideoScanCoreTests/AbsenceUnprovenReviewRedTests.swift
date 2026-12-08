// AbsenceUnprovenReviewRedTests.swift
// Reviewer's test for fix/569-video-only-proof round 2 (9c7cd6346, 2026-12-08).
//
// RED  AudioPCMDecoder.swift:165 (`Failure.words`, `.decodedNothing`) and
//      AudioFingerprintBackfillJob.swift `decodedNothingWords`: round 2
//      reworded "the stream list does not rule sound out" to "the file's
//      streams LIST sound" / "the file's stream list NAMES sound". But
//      `throwStreamVerdict` still throws `.decodedNothing` for
//      `MediaStreamPresence.unknown` too — ffprobe could not list the
//      streams at all (AudioPCMDecoder.swift:295, `case .present, .unknown`).
//      On that arm nobody saw a stream list, so the words state a fact with
//      no evidence behind it (hard rule 1).
// Fake tools: an "ffmpeg" that exits 0 with no samples, an "ffprobe" that
// exits 1 with nothing printed. No media, no real tools.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Review #569 r2 — 'the streams list sound' is said only when a list was read")
struct AbsenceUnprovenReviewRedTests {

    private static func tool(_ dir: URL, _ name: String, exit code: Int) throws -> String {
        let url = dir.appendingPathComponent(name)
        try "#!/bin/sh\nexit \(code)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @Test("RED: zero samples + an ffprobe that listed nothing is never worded 'the file's streams list sound'")
    func unreadableStreamListIsNotWordedAsListingSound() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("afb569_r2_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let media = dir.appendingPathComponent("test_afb569_r2.mov").path
        try Data(repeating: 7, count: 64).write(to: URL(fileURLWithPath: media))
        let decoder = AudioPCMDecoder(ffmpegPath: try Self.tool(dir, "ffmpeg", exit: 0), deadlineSeconds: 20,
                                      ffprobePath: try Self.tool(dir, "ffprobe", exit: 1))
        do {
            _ = try await decoder.decode(path: media)
            Issue.record("a decode with no samples returned PCM")
        } catch let failure as AudioPCMDecoder.Failure {
            // Whatever arm it lands in, it may not claim a list nobody read.
            #expect(!failure.words.contains("list sound"),
                    Comment(rawValue: "ffprobe exited 1 and printed nothing, yet: \(failure) → \(failure.words)"))
            #expect(failure != .noAudioStream, "and never a verdict")
        }
    }

    /// Round 2 item 3 (coordinator): ffmpeg FAILED (exit 1, a stderr reason)
    /// and ffprobe listed a picture only in a format the proof cannot walk —
    /// the failure must keep ffmpeg's exit code and tail, so a row whose
    /// header names a codec can still say what ffmpeg said.
    @Test("RED: a failed ffmpeg run that ends 'unproven' keeps ffmpeg's exit code and stderr tail")
    func unprovenAfterAFailedRunKeepsFFmpegsEvidence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("afb569_r2b_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let media = dir.appendingPathComponent("test_afb569_r2b.mkv").path
        try Data(repeating: 7, count: 64).write(to: URL(fileURLWithPath: media))
        let ffmpeg = dir.appendingPathComponent("ffmpeg")
        try "#!/bin/sh\necho 'Invalid data found when processing input' >&2\nexit 1\n".write(to: ffmpeg, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ffmpeg.path)
        let ffprobe = dir.appendingPathComponent("ffprobe")
        let listing = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"}],"format":{"format_name":"matroska,webm"}}"#
        try "#!/bin/sh\ncat <<'EOF'\n\(listing)\nEOF\n".write(to: ffprobe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ffprobe.path)
        let decoder = AudioPCMDecoder(ffmpegPath: ffmpeg.path, deadlineSeconds: 20, ffprobePath: ffprobe.path)
        do {
            _ = try await decoder.decode(path: media)
            Issue.record("a failed ffmpeg run returned PCM")
        } catch let failure as AudioPCMDecoder.Failure {
            #expect(failure.words.contains("could not prove there is no sound") || failure.words.contains("cannot prove there is no sound"),
                    Comment(rawValue: failure.words))
            #expect(failure.words.contains("exit 1"), Comment(rawValue: "ffmpeg's exit code is lost: \(failure.words)"))
            #expect(failure.words.contains("Invalid data found"), Comment(rawValue: "ffmpeg's stderr tail is lost: \(failure.words)"))
        }
    }
}
