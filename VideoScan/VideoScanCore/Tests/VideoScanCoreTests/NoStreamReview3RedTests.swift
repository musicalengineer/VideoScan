// NoStreamReview3RedTests.swift — GH #565 item 3, reviewer round 4 (c2952f275).
// Pins MediaStreamPresence.swift:255-258 (`isoHeaderIsWhole`): the walk stops
// at each trak's CHILDREN (tkhd / edts / mdia). The boxes that TYPE a stream
// sit one level lower, inside mdia (mdhd, hdlr, minf).
//
//   A  Fragmented mp4, 8 zero bytes over the sound trak's mdia/mdhd (or
//      mdia/hdlr) box header. The mov demuxer reads the zero size as "the
//      rest of mdia" and skips it, so the trak has no handler and is typed
//      "data"; its packets still arrive from the moof/trun boxes, so rule (2)
//      holds. ffprobe: exit 0, silent, [video, data] — the same shape as an
//      honest camera file with a tmcd track. (Non-fragmented files are safe
//      here: no stbl, no packets, rule (2) refuses.)
//   B  One flipped bit in a trak's box TYPE ("trak" -> "tsak"): still four
//      printable bytes, so the walk accepts it; the demuxer skips the unknown
//      box. Every layout. (Residual, see the report: 32 specific bits.)

import Foundation
import Testing
@testable import VideoScanCore

@Suite(.scratchCleanup)
struct NoStreamReview3RedTests {

    typealias Found = (type: String, start: Int, size: Int)

    /// The moov's traks, in file order.
    static func traks(_ bytes: [UInt8]) throws -> [Found] {
        let moov = try #require(NoStreamHeaderCutTests.boxes(bytes, from: 0, to: bytes.count).first { $0.type == "moov" })
        let traks = NoStreamHeaderCutTests.boxes(bytes, from: moov.start + 8, to: moov.start + moov.size).filter { $0.type == "trak" }
        try #require(traks.count == 2, "a picture trak and a sound trak")
        return traks
    }

    /// The named child of `trak`'s mdia box.
    static func mdiaChild(_ name: String, of trak: Found, in bytes: [UInt8]) throws -> Found {
        let mdia = try #require(NoStreamHeaderCutTests.boxes(bytes, from: trak.start + 8, to: trak.start + trak.size)
            .first { $0.type == "mdia" })
        return try #require(NoStreamHeaderCutTests.boxes(bytes, from: mdia.start + 8, to: mdia.start + mdia.size)
            .first { $0.type == name })
    }

    static func write(_ bytes: [UInt8], _ dir: URL, _ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    // MARK: A — damage one level below the walk

    @Test("fragmented mp4: 8 zero bytes over the sound trak's mdia/mdhd or mdia/hdlr box header (ffprobe: [video, data] with packets) is never 'no sound' — MediaStreamPresence.swift:255",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func zeroedMdiaChildHeaderInFragmentedFileIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_r3_mdia_va_")
        let whole = [UInt8](try Data(contentsOf: try await NoStreamHeaderCutTests.fragmentedPictureFirst(in: dir)))
        let soundTrak = try Self.traks(whole)[1]
        for child in ["mdhd", "hdlr"] {
            let box = try Self.mdiaChild(child, of: soundTrak, in: whole)
            var bytes = whole
            for i in box.start..<box.start + 8 { bytes[i] = 0 }
            let url = try Self.write(bytes, dir, "va sound \(child) header zeroed.mp4")
            #expect(MediaStreamPresence.isoHeaderIsWhole(path: url.path) == false,
                    "\(child): the walk stops at the trak's children and does not see it")
            await NoStreamHeaderCutTests.expectNotNoSound(url, "sound trak's mdia/\(child) header zeroed")
        }
    }

    @Test("fragmented mp4, sound trak first: 8 zero bytes over the picture trak's mdia/mdhd box header is never 'no picture' — MediaStreamPresence.swift:255",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func zeroedMdiaChildHeaderInFragmentedFileIsNotNoPicture() async throws {
        let dir = try TestScratch.unique("test_nostream_r3_mdia_av_")
        let whole = [UInt8](try Data(contentsOf: try await NoStreamHeaderCutTests.fragmentedSoundFirst(in: dir)))
        let pictureTrak = try Self.traks(whole)[1]
        let box = try Self.mdiaChild("mdhd", of: pictureTrak, in: whole)
        var bytes = whole
        for i in box.start..<box.start + 8 { bytes[i] = 0 }
        await NoStreamHeaderCutTests.expectNotNoPicture(try Self.write(bytes, dir, "av picture mdhd header zeroed.mp4"),
                                                       "picture trak's mdia/mdhd header zeroed")
    }

    // MARK: B — one flipped bit in a box type

    @Test("mp4: one flipped bit in the sound trak's box type ('trak' -> 'tsak', still printable) is never 'no sound' — MediaStreamPresence.swift:201",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func bitFlipInTrakTypeIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_r3_flip_")
        let source = try await NoStreamHeaderCutTests.make(
            NoStreamHeaderCutTests.picture + NoStreamHeaderCutTests.sound
                + ["-shortest", "-map", "0:v", "-map", "1:a"] + NoStreamHeaderCutTests.h264
                + ["-c:a", "aac", "-movflags", "+faststart", "-f", "mp4"],
            dir.appendingPathComponent("va faststart.mp4"))
        var bytes = [UInt8](try Data(contentsOf: source))
        let soundTrak = try Self.traks(bytes)[1]
        bytes[soundTrak.start + 5] ^= 0x01   // 'r' (0x72) -> 's' (0x73)
        await NoStreamHeaderCutTests.expectNotNoSound(try Self.write(bytes, dir, "va sound trak type flipped.mp4"),
                                                     "one bit flipped in the sound trak's type")
    }
}
