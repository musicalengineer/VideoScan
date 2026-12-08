// NoStreamHeaderCutTests.swift — GH #565 item 3, Codex round 2 (cycle #439):
// ffprobe's stream list is the HEADER's opinion. A file cut inside its
// header can list a complete-looking, fully typed set of streams that lacks
// the one that was cut off:
//
//   fragmented mp4, cut after the 1st trak (video first)  → [video]
//   … 8 bytes later (the audio trak's box header)          → [video, data]
//   fragmented mp4, audio first, cut after the 1st trak    → [audio]
//   mp4 with its moov at the END, cut after the video trak → [video], 50 packets
//
// All four probe exit 0 with empty stderr, and a stream-copy pass reads them
// clean. Absence now needs proof the header was read whole: a fully typed list
// lacking the kind, ≥ 1 packet in every listed stream, and for ISO media
// top-level boxes that tile the file exactly.
//
//   Truth   — each cut is .unknown, never "no sound" / "no picture" (RED
//             before the fix); a picture-only mp4 with a padded trailer is
//             .unknown too.
//   Honest  — a camera-style mov / mp4 with a tmcd (data) track and no audio
//             is still .absent → .noAudioStream; a sound-only m4a is still
//             .noPicture.

import Foundation
import Testing
@testable import VideoScanCore

@Suite(.scratchCleanup)
struct NoStreamHeaderCutTests {

    /// Top-level (or child) boxes between `start` and `end` (test helper:
    /// fixtures are made by ffmpeg, so 32-bit sizes suffice).
    static func boxes(_ bytes: [UInt8], from start: Int, to end: Int) -> [(type: String, start: Int, size: Int)] {
        var found: [(type: String, start: Int, size: Int)] = []
        var offset = start
        while offset + 8 <= end {
            let size = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            let type = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
            found.append((type, offset, size))
            guard size >= 8 else { break }
            offset += size
        }
        return found
    }

    /// The prefix of `source` ending after the moov's first trak, and the one
    /// 8 bytes later (the second trak's box header).
    static func trakCuts(_ source: URL, in dir: URL, label: String) throws -> (afterFirstTrak: URL, secondTrakHeader: URL) {
        let bytes = [UInt8](try Data(contentsOf: source))
        let moov = try #require(boxes(bytes, from: 0, to: bytes.count).first { $0.type == "moov" })
        let traks = boxes(bytes, from: moov.start + 8, to: moov.start + moov.size).filter { $0.type == "trak" }
        try #require(traks.count == 2, "a picture trak and a sound trak")
        let end = traks[0].start + traks[0].size
        let first = dir.appendingPathComponent("\(label) cut after first trak.mp4")
        try Data(bytes.prefix(end)).write(to: first)
        let second = dir.appendingPathComponent("\(label) cut at second trak header.mp4")
        try Data(bytes.prefix(end + 8)).write(to: second)
        return (first, second)
    }

    static let picture = ["-f", "lavfi", "-i", "testsrc=duration=2:size=64x36:rate=25"]
    static let sound = ["-f", "lavfi", "-i", "sine=frequency=440:duration=2"]
    static let h264 = ["-c:v", "libx264", "-preset", "ultrafast"]

    static func make(_ args: [String], _ url: URL) async throws -> URL {
        try await AVSyncFixtures.run(["-nostdin", "-v", "error"] + args + ["-y", url.path])
        return url
    }

    /// Fragmented, picture then sound.
    static func fragmentedPictureFirst(in dir: URL) async throws -> URL {
        try await make(picture + sound + ["-shortest", "-map", "0:v", "-map", "1:a"] + h264
                       + ["-c:a", "aac", "-movflags", "frag_keyframe+empty_moov", "-f", "mp4"],
                       dir.appendingPathComponent("fragmented va.mp4"))
    }

    /// Fragmented, sound then picture.
    static func fragmentedSoundFirst(in dir: URL) async throws -> URL {
        try await make(picture + sound + ["-shortest", "-map", "1:a", "-map", "0:v"] + h264
                       + ["-c:a", "aac", "-movflags", "frag_keyframe+empty_moov", "-f", "mp4"],
                       dir.appendingPathComponent("fragmented av.mp4"))
    }

    /// ffmpeg's default mp4: mdat first, moov at the END; picture trak first.
    static func moovAtEnd(in dir: URL) async throws -> URL {
        let url = try await make(picture + sound + ["-shortest", "-map", "0:v", "-map", "1:a"] + h264 + ["-c:a", "aac", "-f", "mp4"],
                                 dir.appendingPathComponent("moov at end.mp4"))
        let top = boxes([UInt8](try Data(contentsOf: url)), from: 0, to: try Data(contentsOf: url).count).map(\.type)
        try #require(top.last == "moov", "the fixture's moov is the last box: \(top)")
        return url
    }

    /// The sound side of a cut file must never read "no sound".
    static func expectNotNoSound(_ url: URL, _ comment: String) async {
        let presence = await MediaStreamPresence.probe(.audio, path: url.path)
        #expect(presence != .absent, "\(comment): ffprobe's partial list read as 'no sound stream'")
        do {
            _ = try await AudioPCMDecoder().decode(path: url.path)
        } catch let failure as AudioPCMDecoder.Failure {
            #expect(failure != .noAudioStream, "\(comment): \(failure)")
        } catch {
            Issue.record("\(comment): \(error)")
        }
    }

    /// The picture side of a cut file must never read "no picture".
    static func expectNotNoPicture(_ url: URL, _ comment: String) async {
        let presence = await MediaStreamPresence.probe(.video, path: url.path)
        #expect(presence != .absent, "\(comment): ffprobe's partial list read as 'no picture stream'")
        do {
            _ = try await AVSyncSignalReader().readPicture(path: url.path, expectedDurationSeconds: 2, control: nil, throttle: nil)
        } catch let failure as AVSyncSignalReader.Failure {
            #expect(failure != .noPicture, "\(comment): \(failure)")
        } catch {
            Issue.record("\(comment): \(error)")
        }
    }

    // MARK: Truth — header cuts (RED before the fix)

    @Test("a fragmented mp4 cut after its picture trak, or at the sound trak's header, is never 'no sound'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func fragmentedTrakCutsAreNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_trakcut_va_")
        let cuts = try Self.trakCuts(try await Self.fragmentedPictureFirst(in: dir), in: dir, label: "va")
        await Self.expectNotNoSound(cuts.afterFirstTrak, "cut after the picture trak")
        await Self.expectNotNoSound(cuts.secondTrakHeader, "cut at the sound trak's header (ffprobe calls it data)")
    }

    @Test("a fragmented mp4 with the sound trak first, cut after it, is never 'no picture'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func reversedTrakCutIsNotNoPicture() async throws {
        let dir = try TestScratch.unique("test_nostream_trakcut_av_")
        let cuts = try Self.trakCuts(try await Self.fragmentedSoundFirst(in: dir), in: dir, label: "av")
        await Self.expectNotNoPicture(cuts.afterFirstTrak, "cut after the sound trak")
        await Self.expectNotNoPicture(cuts.secondTrakHeader, "cut at the picture trak's header")
    }

    @Test("an mp4 with its moov at the end, cut after the picture trak (50 packets read, a clean copy), is never 'no sound'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func moovAtEndTrakCutIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_moovend_")
        let cuts = try Self.trakCuts(try await Self.moovAtEnd(in: dir), in: dir, label: "end")
        await Self.expectNotNoSound(cuts.afterFirstTrak, "moov at end, cut after the picture trak")
    }

    @Test("a picture-only mp4 with a padded trailer (zeros, or junk) is unknown, never 'no sound'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func paddedTrailerIsUnknown() async throws {
        let dir = try TestScratch.unique("test_nostream_padded_")
        let clean = try await Self.make(Self.picture + Self.h264 + ["-f", "mp4"], dir.appendingPathComponent("picture only.mp4"))
        let bytes = try Data(contentsOf: clean)
        for (label, pad) in [("zeros", Data(count: 4_096)), ("junk", Data(repeating: 0xFF, count: 37))] {
            let padded = dir.appendingPathComponent("picture only padded \(label).mp4")
            try (bytes + pad).write(to: padded)
            await Self.expectNotNoSound(padded, "padded with \(label)")
        }
    }

    // MARK: Logic — the ISO box walk (bounds-checked; refuses any malformed size)

    static func box(_ type: String, size: UInt32, payload: Int? = nil) -> [UInt8] {
        let body = payload ?? max(0, Int(size) - 8)
        return withUnsafeBytes(of: size.bigEndian, Array.init) + Array(type.utf8) + [UInt8](repeating: 0, count: body)
    }

    /// The production walker over the whole of `bytes` at the top level
    /// (size 0 allowed): the boxes that tile it, or nil.
    static func topLevel(_ bytes: [UInt8], maxBoxes: Int = MediaStreamPresence.maxTopLevelBoxes) -> [MediaStreamPresence.Box]? {
        var budget = maxBoxes
        return MediaStreamPresence.tilingBoxes(from: 0, to: UInt64(bytes.count), allowToEnd: true, budget: &budget) { offset, count in
            let start = Int(offset)
            guard start + count <= bytes.count else { return nil }
            return Array(bytes[start..<start + count])
        }
    }

    static func tiles(_ bytes: [UInt8], maxBoxes: Int = MediaStreamPresence.maxTopLevelBoxes) -> Bool {
        topLevel(bytes, maxBoxes: maxBoxes) != nil
    }

    @Test("box walk: boxes that tile, a size-0 last box and a 64-bit size are whole; every malformed or overrunning size refuses")
    func boxWalk() {
        let ftyp = Self.box("ftyp", size: 24), moov = Self.box("moov", size: 100), mdat = Self.box("mdat", size: 40)
        #expect(Self.tiles(ftyp + moov + mdat))
        #expect(Self.tiles(ftyp + Self.box("mdat", size: 0, payload: 50)), "size 0 = to the end of the file")
        let large: [UInt8] = Self.box("mdat", size: 1, payload: 0) + withUnsafeBytes(of: UInt64(48).bigEndian, Array.init)
            + [UInt8](repeating: 0, count: 32)
        #expect(Self.tiles(ftyp + large), "size 1 = a 64-bit size that tiles")
        #expect(Self.topLevel(ftyp + moov + mdat)?.map(\.type) == ["ftyp", "moov", "mdat"])
        #expect(Self.topLevel([])?.isEmpty == true, "an empty range tiles with no boxes; the header walk refuses an empty file")
        let refused: [(String, [UInt8])] = [
            ("a header cut short", ftyp + [0, 0, 0]),
            ("the last box runs past the end", ftyp + Array(moov.prefix(60))),
            ("a size of 4", ftyp + Self.box("free", size: 4, payload: 4)),
            ("zero padding (type of NULs)", ftyp + moov + [UInt8](repeating: 0, count: 64)),
            ("0xFF junk", ftyp + moov + [UInt8](repeating: 0xFF, count: 37)),
            ("a 64-bit size under 16", ftyp + Self.box("mdat", size: 1, payload: 0) + withUnsafeBytes(of: UInt64(8).bigEndian, Array.init)),
            ("a 64-bit size cut short", ftyp + Self.box("mdat", size: 1, payload: 0) + [0, 0, 0]),
            ("a 64-bit size past the end", ftyp + Self.box("mdat", size: 1, payload: 0)
                + withUnsafeBytes(of: UInt64(1 << 40).bigEndian, Array.init)),
        ]
        for (label, bytes) in refused {
            #expect(!Self.tiles(bytes), "\(label)")
        }
        #expect(!Self.tiles(ftyp + moov + mdat, maxBoxes: 2), "more boxes than the bound refuses")
    }

    static func wholeHeader(_ bytes: [UInt8], maxBoxes: Int = MediaStreamPresence.maxTopLevelBoxes) -> Bool {
        MediaStreamPresence.isoHeaderIsWhole(fileSize: UInt64(bytes.count), maxBoxes: maxBoxes) { offset, count in
            let start = Int(offset)
            guard start + count <= bytes.count else { return nil }
            return Array(bytes[start..<start + count])
        }
    }

    /// A box around `children`.
    static func container(_ type: String, _ children: [UInt8]) -> [UInt8] {
        withUnsafeBytes(of: UInt32(8 + children.count).bigEndian, Array.init) + Array(type.utf8) + children
    }

    @Test("header walk: the skeleton down to mdia — ISO opening box, one moov of known children, traks with one tkhd and one mdia, mdia with mdhd, hdlr and minf; anything else refuses")
    func headerWalk() {
        let ftyp = Self.box("ftyp", size: 24), mdat = Self.box("mdat", size: 40)
        let mdia = Self.container("mdia", Self.box("mdhd", size: 32) + Self.box("hdlr", size: 45) + Self.container("minf", Self.box("vmhd", size: 20)))
        let trak = Self.container("trak", Self.box("tkhd", size: 92) + mdia)
        let moov = Self.container("moov", Self.box("mvhd", size: 108) + trak + trak)
        #expect(Self.wholeHeader(ftyp + moov + mdat))
        #expect(Self.wholeHeader(Self.box("wide", size: 8) + mdat + moov), "old QuickTime: wide, mdat, moov at the end")
        let removedTrack = Self.container("moov", Self.box("mvhd", size: 108) + trak + Self.container("free", Array(trak.dropFirst(8))))
        #expect(Self.wholeHeader(ftyp + removedTrack + mdat), "a trak renamed 'free' is how tools remove a track: the file truly lacks it")
        var holedTrak = moov
        let second = 8 + 108 + trak.count
        for i in second..<second + 16 { holedTrak[i] = 0 }   // a zeroed sector over the second trak's header
        let refused: [(String, [UInt8])] = [
            ("no moov", ftyp + mdat),
            ("two moovs", ftyp + moov + moov),
            ("a zeroed trak header inside moov", ftyp + holedTrak + mdat),
            ("moov's children overrun moov", ftyp + Self.container("moov", Self.box("mvhd", size: 108) + Array(trak.dropLast(4))) + mdat),
            ("a trak whose child overruns it", ftyp + Self.container("moov", Self.box("mvhd", size: 108)
                + Self.container("trak", Self.box("tkhd", size: 200, payload: 10))) + mdat),
            ("a size-0 child", ftyp + Self.container("moov", Self.box("mvhd", size: 0, payload: 100)) + mdat),
            ("a raw stream (no ISO opening box)", Self.box("abcd", size: 16) + moov),
            ("an empty file", []),
            ("one flipped bit: 'tsak' in moov", ftyp + Self.container("moov", Self.box("mvhd", size: 108) + trak
                + Self.container("tsak", Array(trak.dropFirst(8)))) + mdat),
            ("a trak without tkhd", ftyp + Self.container("moov", Self.box("mvhd", size: 108) + Self.container("trak", mdia)) + mdat),
            ("a trak with two tkhd", ftyp + Self.container("moov", Self.box("mvhd", size: 108)
                + Self.container("trak", Self.box("tkhd", size: 92) + Self.box("tkhd", size: 92) + mdia)) + mdat),
            ("a trak with two mdia", ftyp + Self.container("moov", Self.box("mvhd", size: 108)
                + Self.container("trak", Self.box("tkhd", size: 92) + mdia + mdia)) + mdat),
            ("a trak without mdia", ftyp + Self.container("moov", Self.box("mvhd", size: 108)
                + Self.container("trak", Self.box("tkhd", size: 92))) + mdat),
            ("an mdia without hdlr", ftyp + Self.container("moov", Self.box("mvhd", size: 108)
                + Self.container("trak", Self.box("tkhd", size: 92) + Self.container("mdia", Self.box("mdhd", size: 32)
                    + Self.container("minf", Self.box("vmhd", size: 20))))) + mdat),
            ("an mdia whose child header is zeroed", ftyp + Self.container("moov", Self.box("mvhd", size: 108)
                + Self.container("trak", Self.box("tkhd", size: 92) + Self.container("mdia", [UInt8](repeating: 0, count: 8)
                    + Self.box("hdlr", size: 45) + Self.container("minf", Self.box("vmhd", size: 20))))) + mdat),
            ("top level does not tile", ftyp + moov + mdat + [0, 0, 0]),
        ]
        for (label, bytes) in refused {
            #expect(!Self.wholeHeader(bytes), "\(label)")
        }
        #expect(!Self.wholeHeader(ftyp + moov + mdat, maxBoxes: 5), "more headers than the bound refuses")
        #expect(!MediaStreamPresence.isoHeaderIsWhole(path: "/nonexistent/test_header_walk.mp4"))
    }

    @Test("the probe's deadline scales with the file: 60 s, plus 1 s per 10 MB")
    func deadlineScales() {
        #expect(MediaStreamPresence.deadline(fileSizeBytes: nil) == 60)
        #expect(MediaStreamPresence.deadline(fileSizeBytes: 50_000_000_000) == 5_060)
    }

    // MARK: Honest — whole files with no such stream

    @Test("a camera-style mov and mp4 with a tmcd (data) track and no audio still read 'no audio stream'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func timecodeTrackWithoutSoundIsStillAbsent() async throws {
        let dir = try TestScratch.unique("test_nostream_tmcd_")
        for format in ["mov", "mp4"] {
            let url = try await Self.make(Self.picture + Self.h264 + ["-timecode", "01:00:00:00", "-f", format],
                                          dir.appendingPathComponent("camera.\(format)"))
            #expect(await MediaStreamPresence.probe(.audio, path: url.path) == .absent, "\(format)")
            await #expect(throws: AudioPCMDecoder.Failure.noAudioStream, "\(format)") {
                _ = try await AudioPCMDecoder().decode(path: url.path)
            }
        }
    }

    @Test("a sound-only m4a still reads 'no picture'; a picture-only mp4 still reads 'no audio stream'",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func wholeSingleStreamFilesAreStillAbsent() async throws {
        let dir = try TestScratch.unique("test_nostream_whole_")
        let soundOnly = try await Self.make(Self.sound + ["-c:a", "aac", "-f", "mp4"], dir.appendingPathComponent("sound.m4a"))
        await #expect(throws: AVSyncSignalReader.Failure.noPicture) {
            _ = try await AVSyncSignalReader().readPicture(path: soundOnly.path, expectedDurationSeconds: 2, control: nil, throttle: nil)
        }
        let pictureOnly = try await Self.make(Self.picture + Self.h264 + ["-f", "mp4"], dir.appendingPathComponent("picture.mp4"))
        await #expect(throws: AudioPCMDecoder.Failure.noAudioStream) {
            _ = try await AudioPCMDecoder().decode(path: pictureOnly.path)
        }
    }
}
