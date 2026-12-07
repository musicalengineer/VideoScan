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
// REVIEW RED 2026-12-07 (GH #547 round 2): once the app's runner kept the
// text around a byte that is not UTF-8, the app read "caf<E9>.mov: Invalid
// data found" as the file's refusal while the survey driver still said "not
// text" (the tool's trouble). The driver now decodes with the runner's own
// collector; `bytesThatAreNotText` holds both to one answer, byte for byte.
//
// REVIEW RED 2026-12-07 (GH #547 round 4, Codex cycle #435): keeping the
// text made a file NAME's fragments readable as ffprobe's complaint, and the
// path stripping that answered that (round 3) took the "Input/output error"
// veto with it (its slash reads as a path). Now: words that held bytes that
// are not UTF-8 are never the file's refusal (`stderrWasLossy`, the pre-#547
// answer), and the vetoes are read on the raw words.
//
// Synthetic stderr only: no media. The bytes tests run /bin/sh (printf).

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
        // REVIEW RED r4 (Codex #435 #1): stripping a path must never strip a veto.
        (1, "[mov,mp4 @ 0x1] moov atom not found\n/tmp/good.mov: Input/output error\n", false),
        (1, "Invalid data found when processing input\n/tmp/a.mov: Input/output error\n", false),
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

    // MARK: Bytes that are not UTF-8 (GH #547)

    private static func isRefusal(_ header: IssuesHeader) -> Bool {
        if case .refused = header { return true }
        return false
    }

    /// `text` as bytes, with every "é" as the single ISO-8859-1 byte 0xE9
    /// — not UTF-8 — when `latin1` is set.
    private static func bytes(_ text: String, latin1: Bool) -> Data {
        guard latin1 else { return Data(text.utf8) }
        var out = Data()
        for scalar in text.unicodeScalars {
            if scalar == "\u{E9}" { out.append(0xE9) } else { out.append(contentsOf: Array(String(scalar).utf8)) }
        }
        return out
    }

    /// A real child that writes exactly `stderr` (and `stdout`) and exits
    /// `status`, read by the app's runner: every byte as a printf octal escape.
    private static func ran(exit status: Int32, stdout: Data = Data(), stderr: Data) async -> ProcessRunner.Result {
        func octal(_ data: Data) -> String { data.map { "\\" + String($0, radix: 8) }.joined() }
        let script = "printf '\(octal(stdout))'; printf '\(octal(stderr))' 1>&2; exit \(status)"
        return await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", script])
    }

    /// The reviewer's red test, as written.
    @Test("REVIEW RED 12/07: one ffprobe whose complaint has a Latin-1 byte — the app and the survey agree on whether it is a verdict")
    func theAppAndTheSurveyAgreeOnWhetherItIsAVerdict() async {
        let r = await ProcessRunner.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "printf '/Volumes/Tapes/caf\\351.mov: Invalid data found when processing input\\n' 1>&2; exit 1"])
        var bytes = Data("/Volumes/Tapes/caf".utf8)
        bytes.append(0xE9)
        bytes.append(Data(".mov: Invalid data found when processing input\n".utf8))
        let app = IssuesHeaderReading.classify(r, deadlineSeconds: 30)
        let survey = IssuesStructureSurveyDriver.classify(.exited(1), stdout: Data(), stderr: bytes)
        #expect(Self.isRefusal(app) == Self.isRefusal(survey), "app: \(app)\nsurvey: \(survey)")
        #expect(app == survey)
        // Round 4: and the answer is the pre-#547 one — not the file's refusal.
        #expect(app == .toolFailed(reason: IssuesHeaderReading.lossyReason(exitStatus: 1)), "\(app)")
    }

    /// (exit status, ffprobe's words with "é" in the path, true when they are the FILE's refusal)
    static let accented: [(Int32, String, Bool)] = [
        (1, "/Volumes/Synthetic/café.mov: Invalid data found when processing input\n", true),
        (1, "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x1] moov atom not found\n/Volumes/Synthetic/café.mov: Invalid data found when processing input\n", true),
        (183, "/Volumes/Synthetic/café/a.mov: End of file\n", true),
        (1, "/Volumes/Synthetic/café.mov: Input/output error\n", false),
        (1, "/Volumes/Synthetic/café.mov: No such file or directory\n", false),
        (1, "/Volumes/Synthetic/café.mov: Cannot allocate memory\n", false),
        (1, "[avi @ 0x600003e1c000] error reading header (code 1094995529) café\n", false),
        // A folder named like a complaint, with a bad byte in it, is still a path.
        (1, "/Volumes/café Invalid data found/a.mov: Too many open files\n", false),
        (1, "/Volumes/moov atom not found/café.mov: Operation timed out\n", false),
        (1, "é\n", false),
    ]

    /// Round 4 changed this test's MEANING (it used to require the bad-byte
    /// answer to equal the valid one): words that held a byte that is not
    /// UTF-8 are never the file's refusal — the tool's trouble, as before
    /// #547 — in the app and in the survey alike. A valid name is unchanged.
    @Test("TRUTH (Check for Issues): a byte that is not UTF-8 in ffprobe's words is never a verdict — the tool's trouble, in the app and in the survey")
    func bytesThatAreNotText() async {
        for (status, words, isRefusal) in Self.accented {
            let valid = Self.bytes(words, latin1: false), bad = Self.bytes(words, latin1: true)
            #expect(String(data: bad, encoding: .utf8) == nil, "the sample must not be UTF-8")
            let appValid = IssuesHeaderReading.classify(await Self.ran(exit: status, stderr: valid), deadlineSeconds: 30)
            let appBad = IssuesHeaderReading.classify(await Self.ran(exit: status, stderr: bad), deadlineSeconds: 30)
            let surveyBad = Driver.classify(.exited(status), stdout: Data(), stderr: bad)
            #expect(appBad == surveyBad, "exit \(status), \(words.debugDescription): app \(appBad), survey \(surveyBad)")
            #expect(Driver.classify(.exited(status), stdout: Data(), stderr: valid) == appValid)
            #expect(appBad == .toolFailed(reason: IssuesHeaderReading.lossyReason(exitStatus: status)),
                    "\(words.debugDescription) → \(appBad)")
            #expect(Self.isRefusal(appValid) == isRefusal, "\(words.debugDescription) → \(appValid)")
        }
    }

    /// REVIEW RED r4 (Codex cycle #435 #2, exact bytes): a file name with a
    /// newline, or with ": " inside it in a `from '…'` banner, leaves a
    /// fragment that reads like a content complaint once the path is
    /// stripped. With the name's Latin-1 byte the words are lossy, so they are
    /// not read at all. (The same names in VALID UTF-8 predate #547 and are
    /// listed for an issue; not this test.)
    @Test("REVIEW RED r4: a file name's fragments with a byte that is not UTF-8 are never the file's refusal (Codex's bytes)")
    func aNamesFragmentsAreNotAComplaint() async {
        var newline = Data("/tmp/clip\nInvalid data found caf".utf8)
        newline.append(0xE9)
        newline.append(Data(".mov: Cannot allocate memory\n".utf8))
        var banner = Data("Input #0, mov, from '/tmp/clip: Invalid data found caf".utf8)
        banner.append(0xE9)
        banner.append(Data(".mov':\nCannot allocate memory\n".utf8))
        for bytes in [newline, banner] {
            let r = await Self.ran(exit: 1, stderr: bytes)
            #expect(r.stderrWasLossy, "\(r.stderr.debugDescription)")
            let app = IssuesHeaderReading.classify(r, deadlineSeconds: 30)
            #expect(app == .toolFailed(reason: IssuesHeaderReading.lossyReason(exitStatus: 1)), "\(r.stderr.debugDescription) → \(app)")
            #expect(app == Driver.classify(.exited(1), stdout: Data(), stderr: bytes))
            #expect(!IssuesHeaderReading.probeStderrBlamesContent(r.stderr, wasLossy: r.stderrWasLossy))
        }
    }

    @Test("bytes with no words at all are the tool's trouble on both paths; an exit-0 answer with a bad byte is read one way")
    func noWordsAndExitZeroWithABadByte() async throws {
        let noise = Data([0xFF, 0xFE, 0xFD])
        let app = IssuesHeaderReading.classify(await Self.ran(exit: 1, stderr: noise), deadlineSeconds: 30)
        #expect(app == Driver.classify(.exited(1), stdout: Data(), stderr: noise))
        #expect(!Self.isRefusal(app), "\(app)")

        var json = Data(#"{"streams": [{"codec_type": "audio", "codec_name": "pcm_s16le"}], "format": {"format_name": "wav", "tags": {"title": "caf"#.utf8)
        json.append(0xE9)
        json.append(Data(#""}}}"#.utf8))
        let answered = IssuesHeaderReading.classify(await Self.ran(exit: 0, stdout: json, stderr: Data()), deadlineSeconds: 30)
        #expect(answered == Driver.classify(.exited(0), stdout: json, stderr: Data()), "\(answered)")
        var broken = Data(#"{"streams": ["#.utf8)
        broken.append(0xE9)
        let unread = IssuesHeaderReading.classify(await Self.ran(exit: 0, stdout: broken, stderr: Data()), deadlineSeconds: 30)
        #expect(unread == .toolFailed(reason: "ffprobe exited 0 but its answer could not be read"))
        #expect(unread == Driver.classify(.exited(0), stdout: broken, stderr: Data()))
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

    /// Codex #547 r3 #2: Verify Video and Check Media read raw stderr, path
    /// and all. The entry they now share with `read` removes the path first
    /// for the allowlist — and (round 4) never for the vetoes: a veto inside
    /// a path ("/Volumes/No such file/…") now refuses too (it used to be read
    /// as a content complaint after stripping; only a refusal was gained).
    @Test("raw stderr is read with its paths removed — a folder named like a complaint is not one")
    func rawStderrLosesItsPathsFirst() {
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("/Volumes/Invalid data found/caf.mov: Cannot allocate memory\n", wasLossy: false))
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("/Volumes/moov atom not found/End of file/a.mov: No such file or directory\n", wasLossy: false))
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("/Volumes/No such file/caf.mov: Invalid data found when processing input\n", wasLossy: false))
        #expect(IssuesHeaderReading.probeStderrBlamesContent("/Volumes/Archive/caf.mov: Invalid data found when processing input\n", wasLossy: false))
        #expect(IssuesHeaderReading.probeStderrBlamesContent("[mov,mp4 @ 0x1] moov atom not found\n", wasLossy: false))
    }

    /// REVIEW RED r4 (Codex cycle #435 #1, a round-3 regression): the slash
    /// in "Input/output error" read as a path, so stripping removed the I/O
    /// veto and left only the content complaint.
    @Test("REVIEW RED r4: stripping a path never strips a veto — Input/output error beside a content complaint is no verdict")
    func aVetoSurvivesPathStripping() {
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("Invalid data found … Input/output error", wasLossy: false))
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("[mov,mp4 @ 0x1] moov atom not found\n/tmp/good.mov: Input/output error\n", wasLossy: false))
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("/tmp/a.mov: Invalid data found when processing input\n/tmp/a.mov: Operation timed out\n", wasLossy: false))
        // And words that held a byte that is not UTF-8 are never read, however clean they look.
        #expect(!IssuesHeaderReading.probeStderrBlamesContent("[mov,mp4 @ 0x1] moov atom not found\n", wasLossy: true))
    }
}
