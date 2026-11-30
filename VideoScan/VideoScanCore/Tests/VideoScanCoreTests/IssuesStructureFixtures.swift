// IssuesStructureFixtures.swift — synthetic header probes for the Issues
// `structure` detector's tests (docs/design/issues.md §5).
//
// Every probe is a small literal ffprobe-JSON string fed through
// `MediaFacts.parse`, so the parser is in the loop: a rule is tested on what
// ffprobe would have said, not on a hand-built struct. The shapes are the
// ones the header survey met (and the false alarms it produced); the names
// are synthetic.

import Foundation
@testable import VideoScanCore

enum IssuesProbe {
    static let mov = "mov,mp4,m4a,3gp,3g2,mj2"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// One `"key": "value"` pair per non-nil entry (ffprobe writes these as strings).
    private static func pairs(_ entries: [(String, String?)]) -> String {
        entries.compactMap { key, value in value.map { "\"\(key)\": \"\($0)\"" } }.joined(separator: ", ")
    }

    static func video(frames: Int? = nil, r: String = "30000/1001", avg: String? = nil, duration: String? = nil,
                      start: String? = "0.000000", bitRate: String? = nil) -> String {
        "{" + pairs([("codec_type", "video"), ("codec_name", "h264"), ("r_frame_rate", r),
                     ("avg_frame_rate", avg ?? r), ("nb_frames", frames.map(String.init)),
                     ("duration", duration), ("start_time", start), ("bit_rate", bitRate)]) + "}"
    }

    static func audio(duration: String? = nil, start: String? = "0.000000", codec: String = "aac",
                      bitRate: String? = nil) -> String {
        "{" + pairs([("codec_type", "audio"), ("codec_name", codec), ("sample_rate", "48000"),
                     ("duration", duration), ("start_time", start), ("bit_rate", bitRate)])
            + ", \"channels\": 2}"
    }

    /// The tmcd track: a data stream that carries a timecode tag.
    static func timecode(duration: String, tag: String? = "01:00:00;00") -> String {
        let tags = tag.map { ", \"tags\": {\"timecode\": \"\($0)\"}" } ?? ""
        return "{" + pairs([("codec_type", "data"), ("duration", duration)]) + tags + "}"
    }

    static func json(format: String = mov, duration: String? = nil, bitRate: String? = nil,
                     streams: [String]) -> String {
        "{\"streams\": [" + streams.joined(separator: ", ") + "], \"format\": {"
            + pairs([("format_name", format), ("duration", duration), ("bit_rate", bitRate)]) + "}}"
    }

    static func facts(_ json: String) throws -> MediaFacts {
        try MediaFacts.parse(probeJSON: Data(json.utf8))
    }

    static func input(_ json: String, size: Int64 = 250_000_000, fork: Int64? = nil,
                      avid: Bool = false) throws -> StructureInput {
        StructureInput(probe: .facts(try facts(json)), fileSizeBytes: size, resourceForkBytes: fork,
                       isAvidMediaHalf: avid)
    }

    static func run(_ json: String, size: Int64 = 250_000_000) throws -> DetectorRun {
        StructureDetector.run(try input(json, size: size), now: now)
    }

    /// ffprobe ran, exited `status` and wrote `stderr`.
    static func run(stderr: String, status: Int32 = 1, size: Int64 = 250_000_000, fork: Int64? = nil,
                    avid: Bool = false) -> DetectorRun {
        StructureDetector.run(StructureInput(probe: .unreadable(exitStatus: status, stderr: stderr), fileSizeBytes: size,
                                             resourceForkBytes: fork, isAvidMediaHalf: avid), now: now)
    }

    /// An ordinary movie: picture and sound of `seconds`, nothing wrong.
    static func plain(seconds: String = "60.000000", frames: Int? = 1_798) -> String {
        json(duration: seconds, streams: [video(frames: frames, duration: seconds), audio(duration: seconds)])
    }
}

extension DetectorRun {
    /// The issues proper (notes are facts, not faults).
    var faults: [MediaIssue] { issues.filter { $0.severity != .note } }
    var notes: [MediaIssue] { issues.filter { $0.severity == .note } }
    func issue(_ kind: String) -> MediaIssue? { issues.first { $0.kind == kind } }
}

/// The corpus shapes, named: what the scale, sensor and truth tests walk.
enum IssuesShapes {
    static let noHeaderStderr = "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x14f6a0b70] moov atom not found\n"
        + "/Volumes/Synthetic Disk/Old Movies/clip one.mov: Invalid data found when processing input\n"
    static let otherStderr = "[avi @ 0x600003e1c000] error reading header (code 1094995529)\n"
        + "/Volumes/Synthetic Disk/clip two.avi: Invalid data found when processing input\n"

    /// A recording that was interrupted: 150 frames described, 19:27 stated,
    /// and a timecode track that still describes the planned 50:12.
    static let cutShort = IssuesProbe.json(duration: "1167.200000", streams: [
        IssuesProbe.video(frames: 150, duration: "1167.200000"),
        IssuesProbe.audio(duration: "1167.200000"),
        IssuesProbe.timecode(duration: "3012.000000"),
    ])
    static let endApart = IssuesProbe.json(duration: "102.000000", streams: [
        IssuesProbe.video(frames: 1_798, duration: "60.000000"), IssuesProbe.audio(duration: "102.000000"),
    ])
    static let impossible = IssuesProbe.json(duration: "10.000000", streams: [
        IssuesProbe.video(frames: 600_000, r: "60000/1", duration: "10.000000"),
        IssuesProbe.audio(duration: "10.000000"),
    ])
    static let impossibleBitRate = IssuesProbe.json(duration: "10.000000", bitRate: "3200000000", streams: [
        IssuesProbe.video(frames: 300, duration: "10.000000"), IssuesProbe.audio(duration: "10.000000"),
    ])
    static let slideshow = IssuesProbe.json(duration: "874.000000", streams: [
        IssuesProbe.video(frames: 220, r: "25/1", avg: "55/219", duration: "874.000000"),
        IssuesProbe.audio(duration: "874.000000"),
    ])
    static let rawDV = IssuesProbe.json(format: "dv", duration: "612.345000", bitRate: "28771229", streams: [
        IssuesProbe.video(r: "90000/1", avg: "30000/1001", duration: "612.345000", bitRate: "25000000"),
        IssuesProbe.audio(duration: "612.345000", codec: "pcm_s16le"),
    ])
    static let avchd = IssuesProbe.json(format: "mpegts", duration: "95.128367", streams: [
        IssuesProbe.video(r: "60000/1001", avg: "30000/1001", duration: "95.128367", start: "1.033367"),
        IssuesProbe.audio(duration: "95.136000", start: "1.100000", codec: "ac3"),
    ])
    static let livePhoto = IssuesProbe.json(duration: "2.997000", streams: [
        IssuesProbe.video(frames: 87, r: "60000/1001", avg: "2903/100", duration: "2.997000"),
        IssuesProbe.audio(duration: "2.997000"),
    ])
    static let shortClip = IssuesProbe.json(duration: "6.100000", streams: [
        IssuesProbe.video(frames: 180, duration: "6.000000"), IssuesProbe.audio(duration: "6.100000"),
    ])
    static let manyTracks = IssuesProbe.json(duration: "60.000000", streams:
        [IssuesProbe.video(frames: 1_798, r: "30/1", avg: "293/10", duration: "60.000000")]
            + (0..<17).map { _ in IssuesProbe.audio(duration: "60.000000", start: "0.250000") })

    static func inputs() throws -> [(name: String, input: StructureInput)] {
        func unreadable(_ stderr: String, fork: Int64? = nil, avid: Bool = false) -> StructureInput {
            StructureInput(probe: .unreadable(exitStatus: 1, stderr: stderr), fileSizeBytes: 48_112_640,
                           resourceForkBytes: fork, isAvidMediaHalf: avid)
        }
        return [
            ("plain", try IssuesProbe.input(IssuesProbe.plain())),
            ("no header", unreadable(noHeaderStderr)),
            ("no header, fork", unreadable(noHeaderStderr, fork: 3_742)),
            ("unreadable", unreadable(otherStderr)),
            ("avid half", unreadable(otherStderr, avid: true)),
            ("cut short", try IssuesProbe.input(cutShort)),
            ("end apart", try IssuesProbe.input(endApart)),
            ("impossible", try IssuesProbe.input(impossible)),
            ("impossible bit rate", try IssuesProbe.input(impossibleBitRate)),
            ("reference", try IssuesProbe.input(IssuesProbe.plain(seconds: "300.000000", frames: nil), size: 4_096)),
            ("slideshow", try IssuesProbe.input(slideshow)),
            ("raw DV", try IssuesProbe.input(rawDV)),
            ("AVCHD", try IssuesProbe.input(avchd)),
            ("live photo", try IssuesProbe.input(livePhoto)),
            ("short clip", try IssuesProbe.input(shortClip)),
            ("many tracks", try IssuesProbe.input(manyTracks)),
        ]
    }
}
