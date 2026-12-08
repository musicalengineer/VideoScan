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

    // MARK: Truth — incomplete files and empty decodes (Codex #437, RED before the fix)

    /// A fragmented mp4 (empty moov + fragments) cut two ways: right after
    /// the moov box HEADER (ffprobe: exit 0, no streams; ffmpeg fails), and
    /// right after the whole moov (ffprobe lists picture and sound; the sound
    /// decode exits 0 with zero bytes). Both still hold no media.
    static func fragmentCuts(in dir: URL) async throws -> (headerOnly: URL, moovOnly: URL) {
        let source = dir.appendingPathComponent("fragmented.mp4")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error",
                                      "-f", "lavfi", "-i", "testsrc=duration=1:size=64x36:rate=25",
                                      "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
                                      "-shortest", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac",
                                      "-movflags", "frag_keyframe+empty_moov", "-f", "mp4", "-y", source.path])
        let bytes = [UInt8](try Data(contentsOf: source))
        var offset = 0
        var moov: (start: Int, size: Int)?
        while offset + 8 <= bytes.count {
            let size = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            if String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self) == "moov" { moov = (offset, size); break }
            guard size >= 8 else { break }
            offset += size
        }
        let box = try #require(moov, "the fragmented mp4 has a top-level moov box")
        let headerOnly = dir.appendingPathComponent("cut after moov header.mp4")
        try Data(bytes.prefix(box.start + 8)).write(to: headerOnly)
        let moovOnly = dir.appendingPathComponent("cut after moov.mp4")
        try Data(bytes.prefix(box.start + box.size)).write(to: moovOnly)
        return (headerOnly, moovOnly)
    }

    @Test("a fragmented mp4 cut after its moov header (ffprobe: no streams at all) is never 'no sound' or 'no picture'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func headerOnlyFragmentIsNotNoStream() async throws {
        let dir = try TestScratch.unique("test_nostream_fraghdr_")
        let (headerOnly, _) = try await Self.fragmentCuts(in: dir)
        #expect(await MediaStreamPresence.probe(.audio, path: headerOnly.path) != .absent)
        do {
            _ = try await AudioPCMDecoder().decode(path: headerOnly.path)
            Issue.record("a header-only file decoded")
        } catch let failure as AudioPCMDecoder.Failure {
            #expect(failure != .noAudioStream, "an empty stream list became a 'no sound' verdict")
            guard case .decodeFailed = failure else { Issue.record("expected decodeFailed, got \(failure)"); return }
        }
        do {
            _ = try await AVSyncSignalReader().readPicture(path: headerOnly.path, expectedDurationSeconds: 1,
                                                           control: nil, throttle: nil)
            Issue.record("a header-only file decoded a picture")
        } catch let failure as AVSyncSignalReader.Failure {
            #expect(failure != .noPicture, "an empty stream list became a 'no picture' verdict")
            guard case .pictureDecodeFailed = failure else { Issue.record("expected pictureDecodeFailed, got \(failure)"); return }
        }
    }

    @Test("a clean ffmpeg exit with zero sound samples, from a file whose stream list HAS sound, is never .noAudioStream",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func cleanExitWithNoSamplesIsNotNoAudioStream() async throws {
        let dir = try TestScratch.unique("test_nostream_fragmoov_")
        let (_, moovOnly) = try await Self.fragmentCuts(in: dir)
        #expect(await MediaStreamPresence.probe(.audio, path: moovOnly.path) == .present(count: 1))
        do {
            _ = try await AudioPCMDecoder().decode(path: moovOnly.path)
            Issue.record("a file with no media fragments decoded sound")
        } catch let failure as AudioPCMDecoder.Failure {
            #expect(failure != .noAudioStream, "zero samples beside a listed sound stream became a 'no sound' verdict")
            #expect(failure == .decodedNothing)
        }
    }

    @Test("a clean ffmpeg exit with zero frames, from a file whose stream list HAS a picture, is never .noPicture",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func cleanExitWithNoFramesIsNotNoPicture() async throws {
        let dir = try TestScratch.unique("test_nopicture_zeroavi_")
        let avi = dir.appendingPathComponent("zero frames.avi")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc=duration=1:size=64x36:rate=25",
                                      "-c:v", "rawvideo", "-pix_fmt", "bgr24", "-t", "0", "-f", "avi", "-y", avi.path])
        #expect(await MediaStreamPresence.probe(.video, path: avi.path) == .present(count: 1))
        do {
            _ = try await AVSyncSignalReader().readPicture(path: avi.path, expectedDurationSeconds: 1,
                                                           control: nil, throttle: nil)
            Issue.record("a zero-frame file gave frames")
        } catch let failure as AVSyncSignalReader.Failure {
            #expect(failure != .noPicture, "zero frames beside a listed picture stream became a 'no picture' verdict")
            #expect(failure == .pictureDecodedNothing)
        }
    }

    // MARK: Logic — ffprobe's answer, read structurally

    @Test("the probe argv: packets counted, stream kinds and the demuxer as JSON, the path after -i")
    func probeArguments() {
        #expect(MediaStreamPresence.arguments(path: "-x.mov")
                == ["-v", "error", "-count_packets",
                    "-show_entries", "stream=index,codec_type,nb_read_packets:format=format_name",
                    "-of", "json", "-i", "-x.mov"])
    }

    @Test("only a clean exit with a parseable stream list is an answer; everything else is unknown")
    func probeReading() {
        let both = #"{"streams":[{"index":0,"codec_type":"video"},{"index":1,"codec_type":"audio"},{"index":2,"codec_type":"audio"}]}"#
        #expect(MediaStreamPresence.reading(.audio, stdout: both, exitCode: 0) == .present(count: 2))
        #expect(MediaStreamPresence.reading(.video, stdout: both, exitCode: 0) == .present(count: 1))
        // The allowlist (coordinator, 2026-12-07): only ISO media whose header
        // walks whole can prove absence; every other demuxer is unknown.
        let iso = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2"}}"#
        #expect(MediaStreamPresence.reading(.audio, stdout: iso, exitCode: 0, isoHeaderIsWhole: { true }) == .absent)
        let isoTyped = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"},{"index":1,"codec_type":"subtitle","nb_read_packets":"3"},{"index":2,"codec_type":"data","nb_read_packets":1},{"index":3,"codec_type":"attachment","nb_read_packets":"1"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2"}}"#
        #expect(MediaStreamPresence.reading(.audio, stdout: isoTyped, exitCode: 0, isoHeaderIsWhole: { true }) == .absent)
        let video = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"}],"format":{"format_name":"matroska,webm"}}"#
        var walked = false
        guard case .unproven = MediaStreamPresence.reading(.audio, stdout: video, exitCode: 0,
                                                           isoHeaderIsWhole: { walked = true; return true }) else {
            Issue.record("a non-ISO demuxer proved absence"); return
        }
        #expect(!walked, "a non-ISO file is not box-walked")
        let noPackets = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"0"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2"}}"#
        let missingPackets = #"{"streams":[{"index":0,"codec_type":"video"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2"}}"#
        let dataWithoutPackets = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"},{"index":1,"codec_type":"data","nb_read_packets":"0"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2"}}"#
        let noFormat = #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"}]}"#
        let rawFallbacks = ["dv", "mpegvideo", "avi", "mxf", "mpeg", "mpegts", "h264"].map {
            #"{"streams":[{"index":0,"codec_type":"video","nb_read_packets":"50"}],"format":{"format_name":"\#($0)"}}"#
        }
        for (label, out, whole) in [("ISO, header not whole", iso, false), ("no packets", noPackets, true),
                                    ("packets not counted", missingPackets, true), ("a data stream with no packets", dataWithoutPackets, true),
                                    ("no format named", noFormat, true)] + rawFallbacks.map({ ("demuxer outside the allowlist", $0, true) }) {
            // Listed, no sound, nothing proves the list whole: "unproven" (#569), never absent.
            guard case .unproven = MediaStreamPresence.reading(.audio, stdout: out, exitCode: 0, isoHeaderIsWhole: { whole }) else {
                Issue.record("\(label) is not proof of absence: \(out)"); continue
            }
        }
        guard case .unproven = MediaStreamPresence.reading(.audio, stdout: iso, exitCode: 0) else {
            Issue.record("the default header answer must refuse"); return
        }
        // Absence needs positive evidence (Codex #437 F1): an EMPTY list, or
        // any stream ffprobe could not type, is no evidence of "no sound".
        let untyped = #"{"streams":[{"index":0,"codec_type":"video"},{"index":1}]}"#
        let unknownType = #"{"streams":[{"index":0,"codec_type":"video"},{"index":1,"codec_type":"unknown"}]}"#
        // ffprobe's output for a file it could not open: exit 1, "{ }".
        for (out, code) in [("{\n\n}\n", Int32(1)), ("{\n\n}\n", 0), ("", 0), ("does not contain any stream", 0),
                            (video, 1), (video, -1), (#"{"streams":[]}"#, 0), ("{\n    \"streams\": [\n\n    ]\n}\n", 0),
                            (untyped, 0), (unknownType, 0)] {
            // No list at all → unknown; a list with a stream it could not
            // type → unproven (#569). Never absent, never present.
            switch MediaStreamPresence.reading(.audio, stdout: out, exitCode: code) {
            case .unknown, .unproven: continue
            default: Issue.record("\(out.debugDescription) exit \(code) is not evidence")
            }
        }
        guard case .unproven = MediaStreamPresence.reading(.audio, stdout: untyped, exitCode: 0) else {
            Issue.record("an untyped stream beside a listed picture is 'unproven'"); return
        }
        guard case .unknown = MediaStreamPresence.reading(.audio, stdout: #"{"streams":[]}"#, exitCode: 0) else {
            Issue.record("an empty list is 'unknown' (the file did not answer)"); return
        }
        guard case .unknown = MediaStreamPresence.reading(.audio, stdout: nil, exitCode: 0) else {
            Issue.record("no stdout is not evidence"); return
        }
    }

    // MARK: Isolation — no ffprobe, no verdict

    @Test("with no ffprobe, a file with truly no sound or picture is 'stream list unavailable' (a tool fault), never a verdict",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func missingFFprobeRefuses() async throws {
        let dir = try TestScratch.unique("test_nostream_noprobe_")
        let (whole, _) = try await Self.fixtures(in: dir)
        let pictureOnly = dir.appendingPathComponent("picture only.mp4")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-an", "-c:v", "copy",
                                      "-f", "mp4", "-y", pictureOnly.path])
        guard case .unavailable = await MediaStreamPresence.probe(.audio, path: pictureOnly.path,
                                                                  ffprobePath: "/nonexistent/test_ffprobe") else {
            Issue.record("a missing ffprobe answered"); return
        }
        do {
            _ = try await AudioPCMDecoder(ffprobePath: "/nonexistent/test_ffprobe").decode(path: pictureOnly.path)
            Issue.record("a picture-only file decoded sound")
        } catch let failure as AudioPCMDecoder.Failure {
            guard case .streamListUnavailable(let reason) = failure else {
                Issue.record("expected streamListUnavailable, got \(failure)"); return
            }
            #expect(reason.contains("/nonexistent/test_ffprobe"))
        }
        let soundOnly = dir.appendingPathComponent("sound only.m4a")
        try await AVSyncFixtures.run(["-nostdin", "-v", "error", "-i", whole.path, "-vn", "-c:a", "copy",
                                      "-f", "mp4", "-y", soundOnly.path])
        do {
            _ = try await AVSyncSignalReader(ffprobePath: "/nonexistent/test_ffprobe")
                .readPicture(path: soundOnly.path, expectedDurationSeconds: 3, control: nil, throttle: nil)
            Issue.record("a sound-only file decoded a picture")
        } catch let failure as AVSyncSignalReader.Failure {
            guard case .streamListUnavailable(let reason) = failure else {
                Issue.record("expected streamListUnavailable, got \(failure)"); return
            }
            #expect(reason.contains("/nonexistent/test_ffprobe"))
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
