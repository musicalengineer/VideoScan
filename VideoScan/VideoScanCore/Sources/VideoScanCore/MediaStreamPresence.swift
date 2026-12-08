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
// THE RULE — an ALLOWLIST (coordinator's ruling, 2026-12-07, replacing the
// earlier deny-list of observed damage, which each review round defeated
// with the next shape: Codex #437, #439, reviewer round 3). `.absent` only
// when the header that NAMES every stream was read whole, and that is
// proven only for formats whose header declares every stream AND whose
// header we walk ourselves. Today that is ISO base media alone:
//   (1) ffprobe exit 0 with a fully typed list (video, audio, subtitle, data,
//       attachment; at least one stream) lacking the kind;
//   (2) at least one packet read in every listed stream (`-count_packets`);
//   (3) ffprobe's demuxer is ISO ("mov" or "mp4" in format_name) AND the
//       file's own first box is ftyp (or moov/mdat/free/wide for old
//       QuickTime), so a raw-stream fallback cannot pass;
//   (4) the header SKELETON walks whole, down to mdia (`isoHeaderIsWhole`):
//       top-level boxes tile the file exactly; one moov whose children tile
//       it and come only from the known set (mvhd, trak, mvex, udta, meta,
//       iods, free, skip, wide, uuid; old QuickTime clip, ctab, cmov, rmra,
//       prfl); each trak's children tile it, with exactly one tkhd and one
//       mdia; each mdia's children tile it and include mdhd, hdlr and minf.
//       Every type is four printable ASCII bytes. "Read whole" means exactly
//       this skeleton — nothing below mdia is walked.
//       A trak renamed "free" stays `.absent`: that is how tools remove a
//       track, and the file then truly has no such stream.
// Every other demuxer (avi, matroska, mxf, mpeg-ps/ts, dv, raw streams…) is
// `.unknown`, whatever ffprobe lists. Any doubt is `.unknown`.
//
// THE ACCEPTED COST: an honest silent AVI, MKV, MXF or MPG never earns a "no
// sound" verdict (nor a picture-less one "no picture"); it ends as a bounded
// number of failed tries in the backfill, never a stamp.
//
// What each part stopped (real ffmpeg 9.1): a fragmented mp4 cut after its
// first trak lists [video] (or [video, data]) with exit 0 and empty stderr
// — (2), no packets. An mp4 with its moov at the end, cut after the picture
// trak, lists [video] with 50 packets — top-level tiling. A zeroed sector
// over the sound trak of a faststart mp4 leaves the top level tiling — the
// trak-level walk. An AVI with its sound strl zeroed lists [video] with 100
// packets, an avi/dv or mxf/mpeg2 with its first 8 bytes zeroed falls back to
// the raw "dv" / "mpegvideo" demuxer, and an MPEG-PS stub ends before its
// first audio pack — the allowlist. A fragmented mp4 with the sound trak's
// mdia/mdhd or mdia/hdlr header zeroed types that stream "data" while its
// packets still arrive from the moofs — the mdia walk. One flipped bit
// ("trak" → "tsak") hides a track behind a printable unknown type — the
// known set of moov children. A stream-copy pass (`ffmpeg -xerror
// -map 0 -c copy -f null -`) was tried and rejected: it read every one of
// the cuts clean.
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
// Three kinds of "no answer", because callers word and charge them
// differently:
//   `.unknown`     ffprobe ran on the file and could not list its streams (a
//                  nonzero exit, nothing printed, unparseable output, no
//                  streams) — the FILE did not answer; a decode failure is
//                  the honest word.
//   `.unproven`    ffprobe listed the file's streams and none is of the kind,
//                  but nothing proves the list is whole (an untyped stream, a
//                  stream with no packets, a format outside the allowlist, a
//                  header that does not walk whole) — "could not prove there
//                  is none", with the reason (GH #569 review R2: a healthy
//                  picture-only MKV is not a decode failure).
//   `.unavailable` ffprobe could not be asked (not installed, not started,
//                  timed out) — a fact about the TOOL, never charged to the
//                  file.
// None is ever read as "absent" (refuse rather than guess).
//
// MEMORY: one stream-list JSON (≈ 100 bytes per stream; bounded by the
// file's stream count) per call. The box walks hold one 16-byte header at a
// time plus the list of top-level / moov boxes they walked (≈ 24 bytes
// each), and read at most `maxTopLevelBoxes` headers in all (16 MB of reads,
// 24 MB of list worst case), then refuse.
//
// (For Rick: an enum with payloads ≈ std::variant; `Kind` is the
// codec_type string ffprobe prints, as a closed set.)

import Foundation

public enum MediaStreamPresence: Sendable, Equatable {
    /// ffprobe listed `count` (≥ 1) streams of the kind.
    case present(count: Int)
    /// Proven absent: rules (1)–(4) above all held (ISO media only).
    case absent
    /// ffprobe could not list the file's streams (why).
    case unknown(String)
    /// ffprobe listed no stream of the kind, but nothing proves the list is
    /// whole (why) — never "absent" (GH #569).
    case unproven(String)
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

    /// ffprobe's output → the answer for `kind` (pure). `isoHeaderIsWhole`
    /// is asked only for ISO media whose list otherwise proves absence; its
    /// default refuses (never assume the header was read whole).
    public static func reading(_ kind: Kind, stdout: String?, exitCode: Int32,
                               isoHeaderIsWhole: () -> Bool = { false }) -> MediaStreamPresence {
        guard exitCode == 0 else { return .unknown("ffprobe exit \(exitCode)") }
        guard let data = stdout?.data(using: .utf8), !data.isEmpty else { return .unknown("ffprobe printed nothing") }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else {
            return .unknown("ffprobe's output is not its JSON")
        }
        guard let streams = listing.streams, !streams.isEmpty else { return .unknown("ffprobe listed no streams") }
        let count = streams.filter { $0.codecType == kind.rawValue }.count
        if count > 0 { return .present(count: count) }
        guard streams.allSatisfy({ knownTypes.contains($0.codecType ?? "") }) else {
            return .unproven("ffprobe listed a stream it could not type")
        }
        guard streams.allSatisfy({ ($0.packets ?? 0) > 0 }) else {
            return .unproven("a listed stream has no packets — the header may not have been read whole")
        }
        guard isISOMedia(formatName: listing.format?.formatName) else {
            return .unproven("only ISO media (mp4/mov) declare every stream in a header this check walks — "
                + "\(listing.format?.formatName ?? "an unnamed format") cannot prove a stream is absent")
        }
        guard isoHeaderIsWhole() else {
            return .unproven("the file's boxes do not walk whole — the header may be cut, damaged or padded")
        }
        return .absent
    }

    /// One ISO box header: its type and where it sits.
    struct Box: Equatable {
        let type: String
        let start: UInt64
        let size: UInt64
        /// Where its payload begins (after the 8- or 16-byte header).
        let payload: UInt64
    }

    /// The boxes that tile [start, end) exactly, or nil (pure; `read(offset,
    /// count)` returns exactly `count` bytes or nil). Refuses a header cut
    /// short, a type that is not four printable ASCII bytes (zero padding has
    /// none), a 32-bit size of 2…7, a 64-bit size (size 1) under 16, and a
    /// box that runs past `end`. Size 0 ("to the end of the file") only when
    /// `allowToEnd` (the top level, ISO/IEC 14496-12 §4.2): it is then the
    /// last box. `budget` counts headers read across all walks; nil when spent.
    static func tilingBoxes(from start: UInt64, to end: UInt64, allowToEnd: Bool, budget: inout Int,
                            read: (UInt64, Int) -> [UInt8]?) -> [Box]? {
        var boxes: [Box] = []
        var offset = start
        while offset < end {
            budget -= 1
            guard budget >= 0, end - offset >= 8,
                  let header = read(offset, 8), header.count == 8 else { return nil }
            guard header[4..<8].allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
            let type = String(decoding: header[4..<8], as: UTF8.self)
            let size32 = header[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var size: UInt64
            var headerBytes: UInt64 = 8
            switch size32 {
            case 0:
                guard allowToEnd else { return nil }
                size = end - offset
            case 1:
                guard end - offset >= 16, let large = read(offset + 8, 8), large.count == 8 else { return nil }
                size = large.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                headerBytes = 16
                guard size >= 16 else { return nil }
            case 2..<8:
                return nil
            default:
                size = UInt64(size32)
            }
            guard size <= end - offset else { return nil }
            boxes.append(Box(type: type, start: offset, size: size, payload: offset + headerBytes))
            offset += size
        }
        return boxes
    }

    /// The first box types an ISO file may open with: ftyp, or for old
    /// QuickTime moov / mdat / free / wide. A raw stream that ffprobe's mov
    /// demuxer never saw opens with none of them as a valid box.
    static let isoOpeningTypes: Set<String> = ["ftyp", "moov", "mdat", "free", "wide"]

    /// The boxes moov may hold (ISO/IEC 14496-12 and QuickTime). Any other
    /// type — a flipped bit in "trak" included — refuses.
    static let moovChildTypes: Set<String> = ["mvhd", "trak", "mvex", "udta", "meta", "iods", "free", "skip", "wide", "uuid",
                                              "clip", "ctab", "cmov", "rmra", "prfl"]

    /// The boxes every mdia must hold: the media header, the handler that
    /// types the stream, and the media information.
    static let mdiaRequiredTypes = ["mdhd", "hdlr", "minf"]

    /// True when the ISO header SKELETON that names and types every stream
    /// walks whole (pure): the file opens with an ISO box; top-level boxes
    /// tile the file; exactly one moov, whose children tile it and come from
    /// `moovChildTypes`; each trak's children tile it with exactly one tkhd
    /// and one mdia; each mdia's children tile it and include mdhd, hdlr and
    /// minf. Nothing below mdia is walked. Reads at most `maxBoxes` headers.
    static func isoHeaderIsWhole(fileSize: UInt64, maxBoxes: Int = maxTopLevelBoxes,
                                 read: (UInt64, Int) -> [UInt8]?) -> Bool {
        guard fileSize >= 8 else { return false }
        var budget = maxBoxes
        guard let top = tilingBoxes(from: 0, to: fileSize, allowToEnd: true, budget: &budget, read: read),
              let first = top.first, isoOpeningTypes.contains(first.type) else { return false }
        let moovs = top.filter { $0.type == "moov" }
        guard moovs.count == 1, let moov = moovs.first,
              let children = tilingBoxes(from: moov.payload, to: moov.start + moov.size, allowToEnd: false,
                                         budget: &budget, read: read) else { return false }
        guard children.allSatisfy({ moovChildTypes.contains($0.type) }) else { return false }
        for trak in children where trak.type == "trak" {
            guard let parts = tilingBoxes(from: trak.payload, to: trak.start + trak.size, allowToEnd: false,
                                          budget: &budget, read: read),
                  parts.filter({ $0.type == "tkhd" }).count == 1 else { return false }
            let mdias = parts.filter { $0.type == "mdia" }
            guard mdias.count == 1, let mdia = mdias.first,
                  let media = tilingBoxes(from: mdia.payload, to: mdia.start + mdia.size, allowToEnd: false,
                                          budget: &budget, read: read) else { return false }
            let types = Set(media.map(\.type))
            guard mdiaRequiredTypes.allSatisfy(types.contains) else { return false }
        }
        return true
    }

    /// Runs `body` with a header reader over the file at `path` (read-only;
    /// one header at a time), or false when the file cannot be opened.
    private static func withHeaderReader(path: String,
                                         _ body: (UInt64, (UInt64, Int) -> [UInt8]?) -> Bool) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return false }
        return body(end) { offset, count in
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: count) else { return nil }
            return [UInt8](data)
        }
    }

    /// The whole-header walk on the file at `path`.
    static func isoHeaderIsWhole(path: String) -> Bool {
        withHeaderReader(path: path) { size, read in isoHeaderIsWhole(fileSize: size, read: read) }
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
                       isoHeaderIsWhole: { isoHeaderIsWhole(path: path) })
    }
}
