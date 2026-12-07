// NoStreamReviewRedTests.swift — reviewer RED tests for fix/565-no-stream-forgery @ b2082f490.
// Seen RED at b2082f490, green after the fix. R3 asserts the distinct tool-fault case
// (`streamListUnavailable`) the coordinator asked for instead of a `decodeFailed` tail.
//
//   R1  MediaStreamPresence.swift:62-64 — an EMPTY stream list reads `.absent`.
//       ffprobe exits 0 with {"streams":[]} for an mp4/mov whose moov survives but whose
//       track headers do not; the sound is still in mdat. "ffprobe found nothing" is not
//       "this file has no sound". (NoStreamForgeryTests.swift:110 pins the opposite.)
//   R2  AudioPCMDecoder.swift:243-246 — the same file through the decoder: .noAudioStream.
//   R3  AudioPCMDecoder.swift:249-250 — when the probe is `.unknown`, its reason is dropped:
//       the failure blames the file with ffmpeg's words and never names ffprobe.

import Foundation
import Testing
@testable import VideoScanCore

@Suite(.scratchCleanup)
struct NoStreamReviewRedTests {

    /// A 3 s mp4 with picture and sound.
    static func whole(in dir: URL, name: String = "whole.mp4") async throws -> URL {
        let url = dir.appendingPathComponent(name)
        try await AVSyncFixtures.run(["-nostdin", "-v", "error",
                                      "-f", "lavfi", "-i", "testsrc=duration=3:size=64x36:rate=25",
                                      "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
                                      "-shortest", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac",
                                      "-f", "mp4", "-y", url.path])
        return url
    }

    /// Every "trak" box type → "free": moov still parses, no track is listed, mdat is untouched.
    static func withoutTrackHeaders(_ source: URL, in dir: URL) throws -> URL {
        var bytes = try Data(contentsOf: source)
        let trak = Data("trak".utf8), free = Data("free".utf8)
        var from = bytes.startIndex
        var replaced = 0
        while let hit = bytes.range(of: trak, in: from..<bytes.endIndex) {
            bytes.replaceSubrange(hit, with: free)
            from = hit.upperBound
            replaced += 1
        }
        try #require(replaced >= 2, "the fixture should have a picture and a sound track")
        let url = dir.appendingPathComponent("track headers gone.mp4")
        try bytes.write(to: url)
        return url
    }

    @Test("R1: a stream list with NO streams of any kind is no evidence — unknown, never 'absent'")
    func emptyStreamListIsNotEvidence() {
        for kind in [MediaStreamPresence.Kind.audio, .video] {
            guard case .unknown = MediaStreamPresence.reading(kind, stdout: #"{"streams":[]}"#, exitCode: 0) else {
                Issue.record("an empty stream list was read as 'the file has no \(kind.rawValue) stream'"); continue
            }
        }
    }

    @Test("R2: an mp4 whose track headers are gone (sound still in mdat) is a failed decode, never .noAudioStream",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func trackHeadersGoneIsNotNoAudioStream() async throws {
        let dir = try TestScratch.unique("test_nostream_notrak_")
        let damaged = try Self.withoutTrackHeaders(try await Self.whole(in: dir), in: dir)
        do {
            _ = try await AudioPCMDecoder().decode(path: damaged.path)
            Issue.record("a file with no track headers decoded")
        } catch let failure as AudioPCMDecoder.Failure {
            #expect(failure != .noAudioStream, "ffprobe listing nothing at all became a 'no sound' verdict")
        }
    }

    @Test("R3: when ffprobe cannot answer, the failure says so — the file is not blamed in ffmpeg's words alone",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func unknownProbeReasonIsSurfaced() async throws {
        let dir = try TestScratch.unique("test_nostream_reason_")
        let whole = try await Self.whole(in: dir)
        let pictureOnly = dir.appendingPathComponent("picture only.mp4")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-an", "-c:v", "copy",
                                      "-f", "mp4", "-y", pictureOnly.path])
        do {
            _ = try await AudioPCMDecoder(ffprobePath: "/nonexistent/test_ffprobe").decode(path: pictureOnly.path)
            Issue.record("a picture-only file decoded sound")
        } catch let failure as AudioPCMDecoder.Failure {
            // Adapted after review (coordinator, F2): a distinct tool-fault
            // failure carrying the reason, not ffmpeg's tail.
            guard case .streamListUnavailable(let reason) = failure else {
                Issue.record("expected streamListUnavailable, got \(failure)"); return
            }
            #expect(reason.contains("ffprobe"),
                    "the stream list was unavailable (ffprobe missing) and the failure does not say so: \(reason)")
        }
    }
}
