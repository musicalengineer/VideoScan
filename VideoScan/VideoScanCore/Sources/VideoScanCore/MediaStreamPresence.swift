// MediaStreamPresence.swift (VideoScanCore)
// ONE SENTENCE: ask ffprobe, and only ffprobe's structured JSON, whether a
// file has a sound or a picture stream — the one evidence a "no sound" /
// "no picture" verdict may rest on.
//
// Why (GH #565 item 3, P0-class): ffmpeg echoes the input path on stderr
// ("Error opening input file <path>.", "Input #0, … from '<path>'"), and a
// valid UTF-8 filename may hold any phrase and any newline. AudioPCMDecoder
// and AVSyncSignalReader read "does not contain any stream" / "matches no
// streams" anywhere in stderr as "the file has no such stream", so a damaged
// file WITH sound, suitably named, became a persisted "no sound" stamp. A
// stream list from a parsed JSON document cannot be forged by a filename:
// the path never appears in it, and a JSON string cannot break out of its
// quotes.
//
// The call (header only; no decode):
//   ffprobe -v error -show_entries stream=index,codec_type -of json -i <file>
// `-i` keeps a path that starts with "-" from reading as an option.
//
// ABSENCE NEEDS POSITIVE EVIDENCE (Codex #437 F1): `.absent` only when
// ffprobe exited 0 and listed at least one stream, EVERY listed stream has a
// known type (video, audio, subtitle, data, attachment), and none is of the
// kind asked. An empty list (a fragmented mp4 cut after its moov header
// probes as exit 0, `"streams": []`), a stream without a type, or one typed
// "unknown" is `.unknown` — ffprobe saw too little to say "none".
//
// Two kinds of "no answer", because callers charge them differently:
//   `.unknown`     ffprobe ran on the file and its answer is no evidence
//                  (a nonzero exit, unparseable output, an incomplete list) —
//                  a fact about the FILE.
//   `.unavailable` ffprobe could not be asked (not installed, not started,
//                  timed out) — a fact about the TOOL, never charged to the
//                  file.
// Neither is ever read as "absent" (refuse rather than guess).
//
// MEMORY: one stream-list JSON (≈ 60 bytes per stream; ProcessRunner's
// collection, bounded by the file's stream count) per call.
//
// (For Rick: an enum with payloads ≈ std::variant; `Kind` is the
// codec_type string ffprobe prints, as a closed set.)

import Foundation

public enum MediaStreamPresence: Sendable, Equatable {
    /// ffprobe listed `count` (≥ 1) streams of the kind.
    case present(count: Int)
    /// ffprobe listed streams, all of a known type, none of the kind.
    case absent
    /// ffprobe answered, but its answer is no evidence either way (why).
    case unknown(String)
    /// ffprobe could not be asked (why) — a tool fault, not the file's.
    case unavailable(String)

    public enum Kind: String, Sendable {
        case audio, video
    }

    /// The codec types ffprobe names (libavutil's media types, less
    /// "unknown"). A listed stream outside this set makes absence unknown.
    static let knownTypes: Set<String> = ["video", "audio", "subtitle", "data", "attachment"]

    /// Deadline for the header read: a dead volume must not hold a job.
    public static let defaultDeadlineSeconds: Double = 60

    /// The exact argv (pure, pinned by a test).
    public static func arguments(path: String) -> [String] {
        ["-v", "error", "-show_entries", "stream=index,codec_type", "-of", "json", "-i", path]
    }

    /// ffprobe's output → the answer for `kind` (pure).
    public static func reading(_ kind: Kind, stdout: String?, exitCode: Int32) -> MediaStreamPresence {
        guard exitCode == 0 else { return .unknown("ffprobe exit \(exitCode)") }
        guard let data = stdout?.data(using: .utf8), !data.isEmpty else { return .unknown("ffprobe printed nothing") }
        guard let output = try? JSONDecoder().decode(FFProbeOutput.self, from: data) else {
            return .unknown("ffprobe's output is not its JSON")
        }
        guard let streams = output.streams, !streams.isEmpty else { return .unknown("ffprobe listed no streams") }
        let count = streams.filter { $0.codec_type == kind.rawValue }.count
        if count > 0 { return .present(count: count) }
        guard streams.allSatisfy({ knownTypes.contains($0.codec_type ?? "") }) else {
            return .unknown("ffprobe listed a stream it could not type")
        }
        return .absent
    }

    /// Ask ffprobe about `path`. `control` lets a paused job pause this child too.
    public static func probe(_ kind: Kind, path: String, ffprobePath: String = FFmpegLocator.ffprobePath,
                             deadlineSeconds: Double = defaultDeadlineSeconds,
                             control: ProcessControl? = nil) async -> MediaStreamPresence {
        guard FileManager.default.isExecutableFile(atPath: ffprobePath) else {
            return .unavailable("ffprobe is not installed at \(ffprobePath)")
        }
        let result = await ProcessRunner.runProcess(executable: ffprobePath, arguments: arguments(path: path),
                                                    deadlineSeconds: deadlineSeconds, control: control)
        if result.timedOut { return .unavailable("ffprobe gave no answer within \(Int(deadlineSeconds)) s") }
        if !result.launched && result.exitCode != 0 {
            return .unavailable("ffprobe could not be started at \(ffprobePath)")
        }
        return reading(kind, stdout: result.stdout, exitCode: result.exitCode)
    }
}
