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
// stream count from a parsed JSON document cannot be forged by a filename:
// the path never appears in it, and a JSON string cannot break out of its
// quotes.
//
// The call (header only; no decode):
//   ffprobe -v error -show_entries stream=index,codec_type -of json -i <file>
// `-i` keeps a path that starts with "-" from reading as an option.
//
// Anything short of a clean answer — ffprobe missing, not launched, a nonzero
// exit, a timeout, output that does not parse, no "streams" key — is
// `.unknown`: never evidence that a stream is absent (refuse rather than
// guess). Callers ask only AFTER ffmpeg has already failed, so the happy path
// costs nothing.
//
// MEMORY: one stream-list JSON (≈ 60 bytes per stream; ProcessRunner's
// default collection, bounded by the file's stream count) for one call.
//
// (For Rick: an enum with a payload ≈ std::variant; `Kind` is the codec_type
// string ffprobe prints, as a closed set.)

import Foundation

public enum MediaStreamPresence: Sendable, Equatable {
    /// ffprobe listed `count` (≥ 1) streams of the kind.
    case present(count: Int)
    /// ffprobe opened the file and listed its streams: none of the kind.
    case absent
    /// No evidence either way; the words say why (for a log line).
    case unknown(String)

    public enum Kind: String, Sendable {
        case audio, video
    }

    /// Deadline for the header read: a dead volume must not hold a job.
    public static let defaultDeadlineSeconds: Double = 60

    /// The exact argv (pure, pinned by a test).
    public static func arguments(path: String) -> [String] {
        ["-v", "error", "-show_entries", "stream=index,codec_type", "-of", "json", "-i", path]
    }

    /// ffprobe's output → the answer for `kind` (pure). Only a clean exit
    /// with a parseable document that carries a "streams" array counts.
    public static func reading(_ kind: Kind, stdout: String?, exitCode: Int32) -> MediaStreamPresence {
        guard exitCode == 0 else { return .unknown("ffprobe exit \(exitCode)") }
        guard let data = stdout?.data(using: .utf8), !data.isEmpty else { return .unknown("ffprobe printed nothing") }
        guard let output = try? JSONDecoder().decode(FFProbeOutput.self, from: data) else {
            return .unknown("ffprobe's output is not its JSON")
        }
        guard let streams = output.streams else { return .unknown("ffprobe listed no streams section") }
        let count = streams.filter { $0.codec_type == kind.rawValue }.count
        return count > 0 ? .present(count: count) : .absent
    }

    /// Ask ffprobe about `path`. `control` lets a paused job pause this child too.
    public static func probe(_ kind: Kind, path: String, ffprobePath: String = FFmpegLocator.ffprobePath,
                             deadlineSeconds: Double = defaultDeadlineSeconds,
                             control: ProcessControl? = nil) async -> MediaStreamPresence {
        guard FileManager.default.isExecutableFile(atPath: ffprobePath) else {
            return .unknown("ffprobe is not installed at \(ffprobePath)")
        }
        let result = await ProcessRunner.runProcess(executable: ffprobePath, arguments: arguments(path: path),
                                                    deadlineSeconds: deadlineSeconds, control: control)
        if result.timedOut { return .unknown("ffprobe timed out") }
        return reading(kind, stdout: result.stdout, exitCode: result.exitCode)
    }
}
