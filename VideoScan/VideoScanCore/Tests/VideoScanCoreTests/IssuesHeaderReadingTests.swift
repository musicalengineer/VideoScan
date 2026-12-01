// IssuesHeaderReadingTests.swift — ONE rule for what an ffprobe header
// answer is evidence of, shared by the app's Check for Issues and the
// corpus survey driver (IssuesHeaderReading).
//
// RED 2026-11-30: the survey driver read ANY non-zero exit with words as the
// file's refusal ("Could not be read", broken), while the app's classifier
// allowlists content complaints — "error reading header", a drive's
// "Input/output error", a shell refusing ffprobe's flags were broken in the
// survey and the tool's trouble in the app.
//
// Synthetic stderr only: no media, no process.

import Foundation
import Testing
@_spi(Testing) @testable import VideoScanCore

@Suite("Issues — one rule reads a header probe (app and survey)")
struct IssuesHeaderReadingTests {
    typealias Driver = IssuesStructureSurveyDriver

    /// (exit status, ffprobe's words, true when the words are the FILE's refusal)
    static let samples: [(Int32, String, Bool)] = [
        (1, "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x14f6a0b70] moov atom not found\n", true),
        (1, "/Volumes/Synthetic/a.mov: Invalid data found when processing input\n", true),
        (1, "[mpeg @ 0x1] Could not find codec parameters for stream 0 (Video: mpeg2video): unspecified size\n", true),
        (1, "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x1] stream 1, offset 0x30: partial file\n/Volumes/Synthetic/a.mov: End of file\n", true),
        (183, "/Volumes/Synthetic/a.mov: Invalid data found when processing input\n", true),
        (1, "[avi @ 0x600003e1c000] error reading header (code 1094995529)\n", false),
        (1, "/Volumes/Synthetic/a.mov: Input/output error\n", false),
        (1, "/Volumes/Synthetic/a.mov: No such file or directory\n", false),
        (1, "/Volumes/Synthetic/a.mov: Operation timed out\n", false),
        (1, "/Volumes/Synthetic/a.mov: Permission denied\n", false),
        (1, "/Volumes/Synthetic/a.mov: Cannot allocate memory\n", false),
        (1, "/Volumes/Synthetic/a.mov: Too many open files\n", false),
        (2, "/bin/sh: -hide_banner: invalid option\n", false),
        // A folder named like a complaint is a path, not a complaint.
        (1, "/Volumes/moov atom not found/a.mov: Input/output error\n", false),
        (1, "", false),
        (1, " \n\n", false),
    ]

    @Test("the survey driver and the app's classifier give the same answer for every sample, and it is the allowlist's")
    func oneRule() {
        for (status, words, isRefusal) in Self.samples {
            let survey = Driver.classify(.exited(status), stdout: Data(), stderr: Data(words.utf8))
            let app = IssuesHeaderReading.classify(
                ProcessRunner.Result(stdout: "", stderr: words, exitCode: status, launched: true), deadlineSeconds: 30)
            #expect(survey == app, "exit \(status), \(words.debugDescription): survey \(survey), app \(app)")
            if isRefusal {
                #expect(app == .refused(exitStatus: status, stderr: words), "\(words.debugDescription) → \(app)")
            } else if case .toolFailed(let reason) = app {
                #expect(!reason.contains("/"), "no path in a reason: \(reason)")
            } else {
                Issue.record("\(words.debugDescription) is not the file's refusal, got \(app)")
            }
        }
    }

    @Test("an answer that exited 0 is read the same way on both paths")
    func exitZero() throws {
        let json = #"{"streams": [{"codec_type": "audio", "codec_name": "pcm_s16le"}], "format": {"format_name": "wav"}}"#
        for stdout in [json, "not json", ""] {
            let survey = Driver.classify(.exited(0), stdout: Data(stdout.utf8), stderr: Data())
            let app = IssuesHeaderReading.classify(
                ProcessRunner.Result(stdout: stdout, stderr: "", exitCode: 0, launched: true), deadlineSeconds: 30)
            #expect(survey == app, "\(stdout.debugDescription): survey \(survey), app \(app)")
        }
        #expect(Driver.classify(.exited(0), stdout: Data(json.utf8), stderr: Data())
                == .facts(try MediaFacts.parse(probeJSON: Data(json.utf8))))
    }

    @Test("the allowlist Verify uses is the one Issues uses (content complaints only)")
    func allowlist() {
        #expect(IssuesHeaderReading.stderrBlamesContent("moov atom not found"))
        #expect(IssuesHeaderReading.stderrBlamesContent("Invalid data found when processing input"))
        #expect(!IssuesHeaderReading.stderrBlamesContent("error reading header"))
        #expect(!IssuesHeaderReading.stderrBlamesContent("Invalid data found … Input/output error"))
    }
}
