// NoStreamReview2RedTests.swift — GH #565 item 3, reviewer round 3 (df347b8ee).
// RED on df347b8ee. Each pins MediaStreamPresence.swift:143-152 (`reading`):
// rules (1)-(3) prove the list is typed, that every listed stream has packets
// and (ISO only) that TOP-LEVEL boxes tile. None of them proves the header
// that NAMES the streams was read whole:
//
//   A  one zeroed sector over the sound stream's header entry, INSIDE the
//      header: mp4 `moov/trak` (top-level boxes still tile), AVI `hdrl/strl`
//      (no structural check at all for non-ISO). ffprobe: exit 0, silent,
//      [video] with packets.
//   B  a damaged file head makes ffprobe fall back to a raw elementary-stream
//      demuxer (avi/dv -> "dv", mxf/mpeg2 -> "mpegvideo"), which has no header
//      and can only ever list the one stream. Not ISO, so rule (3) is skipped.
//   C  MPEG-PS has no header: a prefix that ends before the first audio pack
//      lists [video] with packets.
//
// All fixtures are generated; all carry sound (or picture) in their bytes.

import Foundation
import Testing
@testable import VideoScanCore

@Suite(.scratchCleanup)
struct NoStreamReview2RedTests {

    static let picture = ["-f", "lavfi", "-i", "testsrc=duration=2:size=64x36:rate=25"]
    static let sound = ["-f", "lavfi", "-i", "sine=frequency=440:duration=2"]

    /// `source` with `count` bytes zeroed from `offset` (a lost sector, as
    /// ddrescue or a failing drive leaves it).
    static func zeroed(_ source: URL, at offset: Int, count: Int, as name: String) throws -> URL {
        var bytes = [UInt8](try Data(contentsOf: source))
        for i in offset..<min(offset + count, bytes.count) { bytes[i] = 0 }
        let url = source.deletingLastPathComponent().appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    /// The moov's second trak (start, size) and the moov's end.
    static func secondTrak(_ url: URL) throws -> (start: Int, moovEnd: Int) {
        let bytes = [UInt8](try Data(contentsOf: url))
        let moov = try #require(NoStreamHeaderCutTests.boxes(bytes, from: 0, to: bytes.count).first { $0.type == "moov" })
        let traks = NoStreamHeaderCutTests.boxes(bytes, from: moov.start + 8, to: moov.start + moov.size).filter { $0.type == "trak" }
        try #require(traks.count == 2)
        return (traks[1].start, moov.start + moov.size)
    }

    // MARK: A — a zeroed sector inside the header

    @Test("mp4 (moov first): one zeroed sector over the sound trak's box header is never 'no sound' — MediaStreamPresence.swift:149 (top-level boxes still tile)",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func zeroedSectorOverSoundTrakIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_r2_hole_va_")
        let whole = try await NoStreamHeaderCutTests.make(
            Self.picture + Self.sound + ["-shortest", "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "ultrafast",
                                         "-c:a", "aac", "-movflags", "+faststart", "-f", "mp4"],
            dir.appendingPathComponent("va faststart.mp4"))
        let trak = try Self.secondTrak(whole)
        let holed = try Self.zeroed(whole, at: trak.start, count: min(512, trak.moovEnd - trak.start), as: "va zeroed sound trak.mp4")
        // Re-expressed in round 4 (isoBoxesTile removed): the production walker
        // at the TOP level still tiles this file; only the walk into moov sees it.
        #expect(NoStreamHeaderCutTests.topLevel([UInt8](try Data(contentsOf: holed))) != nil,
                "the damage is inside moov: the top-level walk cannot see it")
        #expect(!MediaStreamPresence.isoHeaderIsWhole(path: holed.path))
        await NoStreamHeaderCutTests.expectNotNoSound(holed, "zeroed sector over the sound trak header")
    }

    @Test("mp4 (moov first, sound trak second-to-first): one zeroed sector over the picture trak's box header is never 'no picture' — MediaStreamPresence.swift:149",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func zeroedSectorOverPictureTrakIsNotNoPicture() async throws {
        let dir = try TestScratch.unique("test_nostream_r2_hole_av_")
        let whole = try await NoStreamHeaderCutTests.make(
            Self.picture + Self.sound + ["-shortest", "-map", "1:a", "-map", "0:v", "-c:v", "libx264", "-preset", "ultrafast",
                                         "-c:a", "aac", "-movflags", "+faststart", "-f", "mp4"],
            dir.appendingPathComponent("av faststart.mp4"))
        let trak = try Self.secondTrak(whole)
        let holed = try Self.zeroed(whole, at: trak.start, count: min(512, trak.moovEnd - trak.start), as: "av zeroed picture trak.mp4")
        await NoStreamHeaderCutTests.expectNotNoPicture(holed, "zeroed sector over the picture trak header")
    }

    @Test("avi: one zeroed sector over the sound stream's strl list header is never 'no sound' — MediaStreamPresence.swift:149 (no structural check for non-ISO)",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func zeroedSectorOverAVISoundStreamListIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_r2_hole_avi_")
        let whole = try await NoStreamHeaderCutTests.make(
            Self.picture + Self.sound + ["-shortest", "-map", "0:v", "-map", "1:a", "-c:v", "mjpeg", "-c:a", "pcm_s16le", "-f", "avi"],
            dir.appendingPathComponent("va.avi"))
        let bytes = [UInt8](try Data(contentsOf: whole))
        // The second "LIST….strl" in the header is the sound stream's.
        var lists: [Int] = []
        for i in 0..<min(bytes.count - 12, 65_536)
        where Array(bytes[i..<i + 4]) == Array("LIST".utf8) && Array(bytes[i + 8..<i + 12]) == Array("strl".utf8) {
            lists.append(i)
        }
        try #require(lists.count == 2, "a picture strl and a sound strl")
        let holed = try Self.zeroed(whole, at: lists[1], count: 512, as: "va zeroed sound strl.avi")
        await NoStreamHeaderCutTests.expectNotNoSound(holed, "zeroed sector over the sound strl")
    }

    // MARK: B — a damaged head: ffprobe falls back to a raw elementary-stream demuxer

    @Test("avi/dv+pcm and mxf/mpeg2+pcm with the first 8 bytes zeroed (ffprobe falls back to the raw 'dv' / 'mpegvideo' demuxer) are never 'no sound' — MediaStreamPresence.swift:149",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func damagedHeadRawDemuxerFallbackIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_r2_head_")
        let dvPicture = ["-f", "lavfi", "-i", "testsrc=duration=1:size=720x480:rate=30000/1001"]
        let dvSound = ["-f", "lavfi", "-i", "sine=frequency=440:duration=1:sample_rate=48000"]
        let avi = try await NoStreamHeaderCutTests.make(
            dvPicture + dvSound + ["-shortest", "-map", "0:v", "-map", "1:a", "-pix_fmt", "yuv411p", "-c:v", "dvvideo",
                                   "-c:a", "pcm_s16le", "-ac", "2", "-f", "avi"],
            dir.appendingPathComponent("dv.avi"))
        let mxf = try await NoStreamHeaderCutTests.make(
            Self.picture + dvSound + ["-shortest", "-map", "0:v", "-map", "1:a", "-s", "320x240", "-c:v", "mpeg2video",
                                      "-c:a", "pcm_s16le", "-f", "mxf"],
            dir.appendingPathComponent("mpeg2.mxf"))
        // Control: whole, both have sound.
        #expect(await MediaStreamPresence.probe(.audio, path: avi.path) == .present(count: 1))
        #expect(await MediaStreamPresence.probe(.audio, path: mxf.path) == .present(count: 1))
        await NoStreamHeaderCutTests.expectNotNoSound(try Self.zeroed(avi, at: 0, count: 8, as: "dv head zeroed.avi"),
                                                     "avi/dv, first 8 bytes zeroed")
        await NoStreamHeaderCutTests.expectNotNoSound(try Self.zeroed(mxf, at: 0, count: 8, as: "mpeg2 head zeroed.mxf"),
                                                     "mxf/mpeg2, first 8 bytes zeroed")
    }

    // MARK: C — a headerless container

    @Test("an MPEG program stream cut before its first audio pack is never 'no sound' — MediaStreamPresence.swift:149 (MPEG-PS has no header to read whole)",
          .enabled(if: FFmpegLocator.ffmpegIsAvailable()))
    func mpegProgramStreamStubIsNotNoSound() async throws {
        let dir = try TestScratch.unique("test_nostream_r2_ps_")
        let whole = try await NoStreamHeaderCutTests.make(
            ["-f", "lavfi", "-i", "testsrc2=duration=4:size=320x240:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:duration=4",
             "-c:v", "mpeg2video", "-c:a", "mp2", "-f", "vob"],
            dir.appendingPathComponent("va.vob"))
        #expect(await MediaStreamPresence.probe(.audio, path: whole.path) == .present(count: 1))
        let stub = dir.appendingPathComponent("va first sector.vob")
        try Data(contentsOf: whole).prefix(2_004).write(to: stub)
        await NoStreamHeaderCutTests.expectNotNoSound(stub, "MPEG-PS, first 2004 bytes")
    }
}
