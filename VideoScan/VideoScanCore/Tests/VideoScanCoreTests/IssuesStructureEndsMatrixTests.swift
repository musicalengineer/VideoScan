// IssuesStructureEndsMatrixTests.swift — "picture and sound end apart" on
// REAL files across the media matrix (CLAUDE.md rule 8), Codex #417 finding 5.
//
// The rule used to compare the two stream LENGTHS as if they were end times,
// so a sound that starts 5 s late and ends with the picture was reported as
// "the sound ends 5 s before the picture". Each file here is built by ffmpeg
// with a known shape and read by the real ffprobe with the app's own entry
// list (`MediaFacts.probeEntries`), so the detector sees what it sees in the
// field:
//   - LATE START: picture 0–20 s, sound from 5 s to 20 s (`-itsoffset 5`):
//     ends together — no issue.
//   - EARLY END: picture 0–20 s, sound 0–12 s: the sound ends 8 s early —
//     significant, "The sound ends 8 s before the picture".
//   - UNKNOWN: Matroska with a late-starting compressed sound states only a
//     DURATION tag (ffmpeg writes the END there, other writers the length):
//     where it ends cannot be known — no claim.
// What a container cannot express is said, not faked: AVI as ffmpeg writes it
// has no sound start offset (the late sound is placed at 0 and so truly ends
// 5 s early), and ffmpeg's MXF muxer stops both streams with the shorter one.
//
// Small files (320×240, 20 s, ~1 MB each) in one TestScratch folder per case,
// removed when the case ends.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Issues structure — ends apart on real files", .serialized, .scratchCleanup)
struct IssuesStructureEndsMatrixTests {

    enum Shape: String, CaseIterable, Sendable { case lateStart, earlyEnd }

    struct Format: Sendable, CustomStringConvertible {
        let ext: String
        let codecArgs: [String]
        let picture: String
        var description: String { ext + " " + (codecArgs.dropFirst().first ?? "") }
    }

    static let mp4 = Format(ext: "mp4", codecArgs: ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                    "-c:a", "aac"], picture: "320x240:r=30")
    static let mov = Format(ext: "mov", codecArgs: ["-c:v", "prores_ks", "-profile:v", "0", "-c:a", "pcm_s16le"],
                            picture: "320x240:r=30")
    static let mkv = Format(ext: "mkv", codecArgs: ["-c:v", "ffv1", "-c:a", "pcm_s16le"], picture: "320x240:r=30")
    static let mkvAAC = Format(ext: "mkv", codecArgs: ["-c:v", "ffv1", "-c:a", "aac"], picture: "320x240:r=30")
    static let mxf = Format(ext: "mxf", codecArgs: ["-c:v", "mpeg2video", "-q:v", "4", "-pix_fmt", "yuv420p",
                                                    "-c:a", "pcm_s16le"], picture: "320x240:r=25")
    static let avi = Format(ext: "avi", codecArgs: ["-c:v", "dvvideo", "-pix_fmt", "yuv411p", "-c:a", "pcm_s16le"],
                            picture: "720x480:r=30000/1001")
    static let mts = Format(ext: "ts", codecArgs: ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
                                                   "-c:a", "aac"], picture: "320x240:r=30")

    /// Picture 20 s from 0; sound 15 s from 5 s (late start) or 12 s from 0 (early end).
    static func build(_ shape: Shape, _ format: Format, in dir: URL) async throws -> URL {
        let out = dir.appendingPathComponent("\(shape.rawValue).\(format.ext)")
        let sound: [String] = shape == .lateStart
            ? ["-itsoffset", "5", "-f", "lavfi", "-i", "sine=d=15:r=48000"]
            : ["-f", "lavfi", "-i", "sine=d=12:r=48000"]
        let args = ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=d=20:s=\(format.picture)"] + sound
            + format.codecArgs + ["-ar", "48000", out.path]
        let made = await ProcessRunner.runProcess(executable: FFmpegLocator.ffmpegPath, arguments: args,
                                                  deadlineSeconds: 120)
        guard made.exitCode == 0 else { throw Failed(what: "ffmpeg \(made.exitCode): \(made.stderr.suffix(300))") }
        return out
    }

    /// The app's header probe: the same entry list, the same parser.
    static func structure(of url: URL) async throws -> DetectorRun {
        let probed = await ProcessRunner.runProcess(
            executable: FFmpegLocator.ffprobePath,
            arguments: ["-v", "error", "-of", "json", "-show_entries", MediaFacts.probeEntries, url.path],
            deadlineSeconds: 60)
        guard probed.exitCode == 0, let json = probed.stdout else { throw Failed(what: "ffprobe \(probed.exitCode)") }
        let facts = try MediaFacts.parse(probeJSON: Data(json.utf8))
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return StructureDetector.run(StructureInput(probe: .facts(facts), fileSizeBytes: size), now: IssuesProbe.now)
    }

    struct Failed: Error, CustomStringConvertible { let what: String; var description: String { what } }

    @Test("RED #417-5: sound that starts late and ends WITH the picture is not 'ending apart'",
          arguments: [mp4, mov, mkv, mkvAAC, mts])
    func lateStartIsNotApart(format: Format) async throws {
        let dir = try TestScratch.unique("test_issues_ends_late_")
        let run = try await Self.structure(of: Self.build(.lateStart, format, in: dir))
        #expect(run.outcome == .looked)
        #expect(run.issue("structure.endApart") == nil, "\(format): \(run.issues.map(\.sentence))")
    }

    @Test("sound that truly ends 8 s early IS apart — significant, and says the sound ends first",
          arguments: [mp4, mov, mkv, avi, mts])
    func earlyEndIsApart(format: Format) async throws {
        let dir = try TestScratch.unique("test_issues_ends_early_")
        let run = try await Self.structure(of: Self.build(.earlyEnd, format, in: dir))
        let issue = try #require(run.issue("structure.endApart"), "\(format): \(run.issues.map(\.sentence))")
        #expect(issue.severity == .significant)
        // 8 s; 8.2 s in MPEG-TS, whose AAC sound is cut to whole frames (11.86 s).
        #expect(["The sound ends 8 s before the picture", "The sound ends 8.2 s before the picture"]
            .contains(issue.sentence), "\(format): \(issue.sentence)")
        let at = try #require(issue.whereSeconds?.first)
        #expect(abs(at - 12) < 0.25, "\(format): where \(at)")
    }

    @Test("AVI has no sound start offset: the 'late' sound is written from 0 and so truly ends 5 s early")
    func aviLateSoundIsWrittenFromZero() async throws {
        let dir = try TestScratch.unique("test_issues_ends_avi_")
        let run = try await Self.structure(of: Self.build(.lateStart, Self.avi, in: dir))
        #expect(run.issue("structure.endApart")?.sentence == "The sound ends 5 s before the picture",
                "\(run.issues.map(\.sentence))")
    }

    @Test("MXF: ffmpeg's muxer ends both streams together, whatever the input — never a false 'apart'",
          arguments: Shape.allCases)
    func mxfNeverFalselyApart(shape: Shape) async throws {
        let dir = try TestScratch.unique("test_issues_ends_mxf_")
        let run = try await Self.structure(of: Self.build(shape, Self.mxf, in: dir))
        #expect(run.outcome == .looked)
        #expect(run.issue("structure.endApart") == nil, "\(run.issues.map(\.sentence))")
    }
}
