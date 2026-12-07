// NoStreamForgeryTests.swift — GH #565 item 3 (P0-class): "this file has no
// sound / no picture" must come from ffprobe's structured stream list, never
// from a phrase in ffmpeg's stderr. ffmpeg echoes the input path on stderr
// ("Error opening input file <path>.", "Input #0, … from '<path>'"), so a
// valid UTF-8 filename containing "does not contain any stream" (or "matches
// no streams") and a newline forged the verdict: AudioPCMDecoder said
// .noAudioStream for a damaged file WITH sound, which the backfill turned
// into a persisted "no sound" stamp on a record with no audio codec; the A/V
// sync reader said .noPicture.
//
//   Truth     — a damaged file with sound and a forged name is a FAILED
//               decode, never "no audio stream" / "no picture" (RED before
//               the fix); the same forged name on a healthy file decodes.
//   Honest    — a file that truly has no sound still reads .noAudioStream,
//               one with no picture still reads .noPicture, forged name or not.
//   Logic     — the ffprobe answer is parsed structurally (JSON), and
//               anything short of a clean, parseable answer is "unknown".
//   Isolation — no ffprobe → the decode failure stands; never "no stream".

import Foundation
import Testing
@testable import VideoScanCore

@Suite(.scratchCleanup)
struct NoStreamForgeryTests {

    /// A name ffmpeg echoes on stderr, carrying both no-stream phrases on
    /// their own lines.
    static let forgedName = "clip\nOutput file does not contain any stream\nStream map '' matches no streams\nx.mp4"

    /// A 3 s mp4 with picture and sound; and its first third (no moov atom:
    /// ffmpeg cannot open it, and says so with the path in the message).
    static func fixtures(in dir: URL) async throws -> (whole: URL, damaged: URL) {
        let whole = dir.appendingPathComponent(forgedName)
        try await AVSyncFixtures.run(["-nostdin", "-v", "error",
                                      "-f", "lavfi", "-i", "testsrc=duration=3:size=64x36:rate=25",
                                      "-f", "lavfi", "-i", "sine=frequency=440:duration=3",
                                      "-shortest", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac",
                                      "-f", "mp4", "-y", whole.path])
        let damaged = dir.appendingPathComponent("damaged " + forgedName)
        let bytes = try Data(contentsOf: whole)
        try bytes.prefix(bytes.count / 3).write(to: damaged)
        return (whole, damaged)
    }

    // MARK: Truth — the forgery (RED before #565)

    @Test("a damaged file WITH sound whose name carries 'does not contain any stream' is a failed decode, never .noAudioStream",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func forgedNameIsNotNoAudioStream() async throws {
        let dir = try TestScratch.unique("test_nostream_forgery_")
        let (_, damaged) = try await Self.fixtures(in: dir)
        do {
            _ = try await AudioPCMDecoder().decode(path: damaged.path)
            Issue.record("a file without a moov atom decoded")
        } catch let failure as AudioPCMDecoder.Failure {
            #expect(failure != .noAudioStream, "a phrase in the echoed filename became a 'no sound' verdict")
            guard case .decodeFailed(let code, _) = failure else {
                Issue.record("expected decodeFailed, got \(failure)"); return
            }
            #expect(code != 0)
        }
    }

    @Test("a damaged file whose name carries 'matches no streams' is a failed picture decode, never .noPicture",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func forgedNameIsNotNoPicture() async throws {
        let dir = try TestScratch.unique("test_nopicture_forgery_")
        let (_, damaged) = try await Self.fixtures(in: dir)
        do {
            _ = try await AVSyncSignalReader().readPicture(path: damaged.path, expectedDurationSeconds: 3,
                                                           control: nil, throttle: nil)
            Issue.record("a file without a moov atom decoded")
        } catch let failure as AVSyncSignalReader.Failure {
            #expect(failure != .noPicture, "a phrase in the echoed filename became a 'no picture' verdict")
            guard case .pictureDecodeFailed(let code, _) = failure else {
                Issue.record("expected pictureDecodeFailed, got \(failure)"); return
            }
            #expect(code != 0)
        }
    }

    @Test("the same forged name on a healthy file decodes sound and picture",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func forgedNameOnHealthyFileDecodes() async throws {
        let dir = try TestScratch.unique("test_nostream_healthy_")
        let (whole, _) = try await Self.fixtures(in: dir)
        let pcm = try await AudioPCMDecoder().decode(path: whole.path)
        #expect(pcm.durationSeconds > 2.5)
        let (times, _) = try await AVSyncSignalReader().readPicture(path: whole.path, expectedDurationSeconds: 3,
                                                                    control: nil, throttle: nil)
        #expect(times.count >= 70)
    }

    // MARK: Logic — ffprobe's answer, read structurally

    @Test("the probe argv: header only, stream kinds as JSON, the path after -i")
    func probeArguments() {
        #expect(MediaStreamPresence.arguments(path: "-x.mov")
                == ["-v", "error", "-show_entries", "stream=index,codec_type", "-of", "json", "-i", "-x.mov"])
    }

    @Test("only a clean exit with a parseable stream list is an answer; everything else is unknown")
    func probeReading() {
        let both = #"{"streams":[{"index":0,"codec_type":"video"},{"index":1,"codec_type":"audio"},{"index":2,"codec_type":"audio"}]}"#
        #expect(MediaStreamPresence.reading(.audio, stdout: both, exitCode: 0) == .present(count: 2))
        #expect(MediaStreamPresence.reading(.video, stdout: both, exitCode: 0) == .present(count: 1))
        let video = #"{"streams":[{"index":0,"codec_type":"video"}]}"#
        #expect(MediaStreamPresence.reading(.audio, stdout: video, exitCode: 0) == .absent)
        #expect(MediaStreamPresence.reading(.audio, stdout: #"{"streams":[]}"#, exitCode: 0) == .absent)
        // ffprobe's output for a file it could not open: exit 1, "{ }".
        for (out, code) in [("{\n\n}\n", Int32(1)), ("{\n\n}\n", 0), ("", 0), ("does not contain any stream", 0),
                            (video, 1), (video, -1)] {
            guard case .unknown = MediaStreamPresence.reading(.audio, stdout: out, exitCode: code) else {
                Issue.record("\(out.debugDescription) exit \(code) is not evidence"); continue
            }
        }
        guard case .unknown = MediaStreamPresence.reading(.audio, stdout: nil, exitCode: 0) else {
            Issue.record("no stdout is not evidence"); return
        }
    }

    // MARK: Isolation — no ffprobe, no verdict

    @Test("with no ffprobe, a file with truly no sound is a failed decode, never .noAudioStream (refuse rather than guess)",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func missingFFprobeRefuses() async throws {
        let dir = try TestScratch.unique("test_nostream_noprobe_")
        let (whole, _) = try await Self.fixtures(in: dir)
        let pictureOnly = dir.appendingPathComponent("picture only.mp4")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-an", "-c:v", "copy",
                                      "-f", "mp4", "-y", pictureOnly.path])
        guard case .unknown = await MediaStreamPresence.probe(.audio, path: pictureOnly.path,
                                                              ffprobePath: "/nonexistent/test_ffprobe") else {
            Issue.record("a missing ffprobe answered"); return
        }
        do {
            _ = try await AudioPCMDecoder(ffprobePath: "/nonexistent/test_ffprobe").decode(path: pictureOnly.path)
            Issue.record("a picture-only file decoded sound")
        } catch let failure as AudioPCMDecoder.Failure {
            guard case .decodeFailed = failure else { Issue.record("expected decodeFailed, got \(failure)"); return }
        }
        let soundOnly = dir.appendingPathComponent("sound only.m4a")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-vn", "-c:a", "copy",
                                      "-f", "mp4", "-y", soundOnly.path])
        do {
            _ = try await AVSyncSignalReader(ffprobePath: "/nonexistent/test_ffprobe")
                .readPicture(path: soundOnly.path, expectedDurationSeconds: 3, control: nil, throttle: nil)
            Issue.record("a sound-only file decoded a picture")
        } catch let failure as AVSyncSignalReader.Failure {
            guard case .pictureDecodeFailed = failure else { Issue.record("expected pictureDecodeFailed, got \(failure)"); return }
        }
    }

    // MARK: Honest — a file that really has no such stream

    @Test("a file with truly no sound (forged name or not) still reads .noAudioStream; one with no picture reads .noPicture",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func honestNoStream() async throws {
        let dir = try TestScratch.unique("test_nostream_honest_")
        let (whole, _) = try await Self.fixtures(in: dir)
        for name in ["picture only.mp4", "picture only " + Self.forgedName] {
            let pictureOnly = dir.appendingPathComponent(name)
            try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-an", "-c:v", "copy",
                                          "-f", "mp4", "-y", pictureOnly.path])
            await #expect(throws: AudioPCMDecoder.Failure.noAudioStream) {
                _ = try await AudioPCMDecoder().decode(path: pictureOnly.path)
            }
        }
        for name in ["sound only.m4a", "sound only " + Self.forgedName] {
            let soundOnly = dir.appendingPathComponent(name)
            try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-vn", "-c:a", "copy",
                                          "-f", "mp4", "-y", soundOnly.path])
            await #expect(throws: AVSyncSignalReader.Failure.noPicture) {
                _ = try await AVSyncSignalReader().readPicture(path: soundOnly.path, expectedDurationSeconds: 3,
                                                               control: nil, throttle: nil)
            }
        }
    }
}
