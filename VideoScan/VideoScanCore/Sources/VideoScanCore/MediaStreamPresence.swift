// MediaStreamPresence.swift (VideoScanCore)
// ONE SENTENCE: decide, from ffprobe's structured answer and the file's own
// box structure — never from free text — whether a file has a sound or a
// picture stream; the one evidence a "no sound" / "no picture" verdict may
// rest on.
//
// Why (GH #565 item 3, P0-class): ffmpeg echoes the input path on stderr
// ("Error opening input file <path>.", "Input #0, … from '<path>'"), and a
// valid UTF-8 filename may hold any phrase and any newline. AudioPCMDecoder
// and AVSyncSignalReader read "does not contain any stream" / "matches no
// streams" anywhere in stderr as "the file has no such stream", so a damaged
// file WITH sound, suitably named, became a persisted "no sound" stamp. A
// stream list from a parsed JSON document cannot be forged by a filename.
//
// THE RULE (Codex #437 and #439, coordinator 2026-12-07): absence of a stream
// kind needs proof that the header was read whole —
//   (1) ffprobe exit 0 with a fully typed list (video, audio, subtitle, data,
//       attachment; at least one stream) lacking the kind;
//   (2) at least one packet read in every listed stream (`-count_packets`);
//   (3) for ISO media (mp4/mov/m4a/3gp — ffprobe's "mov,mp4,…" demuxer),
//       top-level boxes that tile the file exactly (`isoBoxesTile`).
// Any doubt is `.unknown`. Why each part: ffprobe's list is the HEADER's
// opinion. A fragmented mp4 cut after its first trak lists [video] (or
// [video, data] — a half-read sound trak is typed "data") with exit 0 and
// empty stderr, and a stream-copy pass reads it clean; (2) catches it (no
// packets). An mp4 with its moov at the end, cut after the picture trak,
// lists [video] with 50 packets and also copies clean; only (3) catches it
// (the moov box runs past end of file). A truncation sweep of mkv, avi,
// faststart mov, mxf and ts left no false absence once (2) held. A
// stream-copy pass (`ffmpeg -xerror -map 0 -c copy -f null -`) was tried and
// rejected: it read every one of these cuts clean.
//
// The call reads the whole file (`-count_packets` demuxes every packet; no
// decode):
//   ffprobe -v error -count_packets
//           -show_entries stream=index,codec_type,nb_read_packets:format=format_name
//           -of json -i <file>
// `-i` keeps a path that starts with "-" from reading as an option. The
// deadline scales with the file (60 s + 1 s per 10 MB); `control` pauses the
// child and task cancellation kills it. Callers ask only after ffmpeg gave
// nothing (a failed run, or a clean exit with no samples / frames), so the
// normal path never pays for it.
//
// Two kinds of "no answer", because callers charge them differently:
//   `.unknown`     ffprobe ran on the file and its answer proves nothing (a
//                  nonzero exit, unparseable output, an incomplete or untyped
//                  list, a stream with no packets, boxes that do not tile) —
//                  a fact about the FILE.
//   `.unavailable` ffprobe could not be asked (not installed, not started,
//                  timed out) — a fact about the TOOL, never charged to the
//                  file.
// Neither is ever read as "absent" (refuse rather than guess).
//
// MEMORY: one stream-list JSON (≈ 100 bytes per stream; bounded by the
// file's stream count) per call. The box walk holds one 16-byte header at a
// time and reads at most `maxTopLevelBoxes` headers (16 MB of reads worst
// case), then refuses.
//
// (For Rick: an enum with payloads ≈ std::variant; `Kind` is the
// codec_type string ffprobe prints, as a closed set.)

import Foundation

public enum MediaStreamPresence: Sendable, Equatable {
    /// ffprobe listed `count` (≥ 1) streams of the kind.
    case present(count: Int)
    /// Proven absent: rules (1)–(3) above all held.
    case absent
    /// ffprobe answered, but its answer proves nothing either way (why).
    case unknown(String)
    /// ffprobe could not be asked (why) — a tool fault, not the file's.
    case unavailable(String)

    public enum Kind: String, Sendable {
        case audio, video
    }

    /// The codec types ffprobe names (libavutil's media types, less
    /// "unknown"). A listed stream outside this set makes absence unknown.
    static let knownTypes: Set<String> = ["video", "audio", "subtitle", "data", "attachment"]

    /// The box walk's bound: a fragmented file has two top-level boxes per
    /// fragment (a 4-hour file at 1-s fragments ≈ 29 000).
    static let maxTopLevelBoxes = 1_000_000

    /// 60 s, plus 1 s per 10 MB: `-count_packets` reads the whole file. A
    /// dead volume must not hold a job; a slow one gets time in proportion.
    public static func deadline(fileSizeBytes: Int64?) -> Double {
        60 + Double(max(0, fileSizeBytes ?? 0)) / 10_000_000
    }

    /// The exact argv (pure, pinned by a test).
    public static func arguments(path: String) -> [String] {
        ["-v", "error", "-count_packets",
         "-show_entries", "stream=index,codec_type,nb_read_packets:format=format_name",
         "-of", "json", "-i", path]
    }

    /// What this file reads of ffprobe's JSON.
    private struct Listing: Decodable {
        struct Stream: Decodable {
            let codecType: String?
            /// ffprobe prints it as a JSON string ("50"); a number is read too.
            let packets: Int?
            enum CodingKeys: String, CodingKey { case codecType = "codec_type", packets = "nb_read_packets" }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                codecType = try? c.decodeIfPresent(String.self, forKey: .codecType)
                if let text = try? c.decodeIfPresent(String.self, forKey: .packets) {
                    packets = Int(text)
                } else {
                    packets = try? c.decodeIfPresent(Int.self, forKey: .packets)
                }
            }
        }
        struct Format: Decodable {
            let formatName: String?
            enum CodingKeys: String, CodingKey { case formatName = "format_name" }
        }
        let streams: [Stream]?
        let format: Format?
    }

    /// ffprobe's demuxer name for ISO base media ("mov,mp4,m4a,3gp,3g2,mj2").
    static func isISOMedia(formatName: String?) -> Bool {
        let names = Set((formatName ?? "").split(separator: ",").map(String.init))
        return names.contains("mov") || names.contains("mp4")
    }

    /// ffprobe's output → the answer for `kind` (pure). `isoBoxesTile` is
    /// asked only for ISO media whose list otherwise proves absence; its
    /// default refuses (never assume the header was read whole).
    public static func reading(_ kind: Kind, stdout: String?, exitCode: Int32,
                               isoBoxesTile: () -> Bool = { false }) -> MediaStreamPresence {
        guard exitCode == 0 else { return .unknown("ffprobe exit \(exitCode)") }
        guard let data = stdout?.data(using: .utf8), !data.isEmpty else { return .unknown("ffprobe printed nothing") }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else {
            return .unknown("ffprobe's output is not its JSON")
        }
        guard let streams = listing.streams, !streams.isEmpty else { return .unknown("ffprobe listed no streams") }
        let count = streams.filter { $0.codecType == kind.rawValue }.count
        if count > 0 { return .present(count: count) }
        guard streams.allSatisfy({ knownTypes.contains($0.codecType ?? "") }) else {
            return .unknown("ffprobe listed a stream it could not type")
        }
        guard streams.allSatisfy({ ($0.packets ?? 0) > 0 }) else {
            return .unknown("a listed stream has no packets — the header may not have been read whole")
        }
        if isISOMedia(formatName: listing.format?.formatName), !isoBoxesTile() {
            return .unknown("the file's top-level boxes do not tile it — the header may be cut or padded")
        }
        return .absent
    }

    /// True when ISO base-media top-level boxes (ISO/IEC 14496-12 §4.2) tile
    /// [0, fileSize) exactly (pure; `read(offset, count)` returns exactly
    /// `count` bytes or nil). Refuses a header cut short, a type that is not
    /// four printable ASCII bytes (zero padding has none), a 32-bit size of
    /// 2…7, a 64-bit size (size 1) under 16, and a box that runs past the end.
    /// Size 0 means "to the end of the file", so it is the last box. Reads at
    /// most `maxBoxes` headers.
    static func isoBoxesTile(fileSize: UInt64, maxBoxes: Int = maxTopLevelBoxes,
                             read: (UInt64, Int) -> [UInt8]?) -> Bool {
        guard fileSize >= 8 else { return false }
        var offset: UInt64 = 0
        var seen = 0
        while offset < fileSize {
            seen += 1
            guard seen <= maxBoxes, fileSize - offset >= 8,
                  let header = read(offset, 8), header.count == 8 else { return false }
            guard header[4..<8].allSatisfy({ (0x20...0x7E).contains($0) }) else { return false }
            let size32 = header[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let size: UInt64
            switch size32 {
            case 0:
                return true   // extends to end of file: the last box
            case 1:
                guard fileSize - offset >= 16, let large = read(offset + 8, 8), large.count == 8 else { return false }
                size = large.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard size >= 16 else { return false }
            case 2..<8:
                return false
            default:
                size = UInt64(size32)
            }
            guard size <= fileSize - offset else { return false }
            offset += size
        }
        return true
    }

    /// The box walk on the file at `path` (read-only; one header at a time).
    static func isoBoxesTile(path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return false }
        return isoBoxesTile(fileSize: end) { offset, count in
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: count) else { return nil }
            return [UInt8](data)
        }
    }

    /// Ask about `path`. `deadlineSeconds` nil → scaled by the file's size.
    /// `control` lets a paused job pause this child too.
    public static func probe(_ kind: Kind, path: String, ffprobePath: String = FFmpegLocator.ffprobePath,
                             deadlineSeconds: Double? = nil,
                             control: ProcessControl? = nil) async -> MediaStreamPresence {
        guard FileManager.default.isExecutableFile(atPath: ffprobePath) else {
            return .unavailable("ffprobe is not installed at \(ffprobePath)")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        let deadline = deadlineSeconds ?? Self.deadline(fileSizeBytes: size)
        let result = await ProcessRunner.runProcess(executable: ffprobePath, arguments: arguments(path: path),
                                                    deadlineSeconds: deadline, control: control)
        if result.timedOut { return .unavailable("ffprobe gave no answer within \(Int(deadline)) s") }
        if !result.launched && result.exitCode != 0 {
            return .unavailable("ffprobe could not be started at \(ffprobePath)")
        }
        return reading(kind, stdout: result.stdout, exitCode: result.exitCode,
                       isoBoxesTile: { isoBoxesTile(path: path) })
    }
}
