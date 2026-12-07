// ProbeBadByteVerdictTruthTests.swift — TRUTH for Verify Video and Check
// Media's quick tier (GH #547 review, 2026-12-07): what a header probe's
// failure is evidence of does not depend on whether the file's NAME, echoed
// in ffprobe's complaint, is valid UTF-8.
//
// Why: ProcessRunner used to return "" for a stderr holding one byte that is
// not UTF-8 (a Latin-1 "caf<E9>.mov" from an old disc). Both probes then saw
// no complaint — "no verdict" — for a file that the same ffprobe, on the same
// bytes under a clean name, calls unopenable. Since 69263fab2 the words
// around the byte are kept, so the complaint is read: a still-readable file
// whose probe blames its CONTENTS is Broken / "cannot be opened", bad byte
// or not; a complaint that does not blame the contents (memory, the drive)
// is still no verdict, bad byte or not; and a file that cannot be read back
// is still no verdict whatever ffprobe said.
//
// ffprobe is scripted as a REAL child (/bin/sh printf) so the bytes go
// through the real pipe and the real collector; the "still readable" check
// is the production one, on a scratch file. The third surface, Check for
// Issues, is IssuesHeaderReadingTests in Core.

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

@Suite("Verify Video and Check Media — a byte that is not UTF-8 in ffprobe's complaint changes no verdict (GH #547)",
       .timeLimit(.minutes(2)))
struct ProbeBadByteVerdictTruthTests {

    static let blamesContent = "/Volumes/Synthetic/café.mov: Invalid data found when processing input\n"
    static let blamesNothing = ["/Volumes/Synthetic/café.mov: Cannot allocate memory\n",
                                "/Volumes/Synthetic/café.mov: Input/output error\n",
                                "/Volumes/Synthetic/café Invalid data found.mov: Input/output error\n",
                                "é\n",
                                // REVIEW RED (Codex #547 r3 #2): a FOLDER named like a content
                                // complaint, and a complaint that blames memory — the path is
                                // removed before the words are read, as Check for Issues does.
                                "/Volumes/Invalid data found/café.mov: Cannot allocate memory\n",
                                "/Volumes/Synthetic/moov atom not found/End of file/café.mov: Cannot allocate memory\n"]
    /// REVIEW RED (Codex #547 r3 #2): the complaint blames the contents and a
    /// folder on the way is named like ANOTHER complaint — the reason given
    /// is the tool's, never the folder's.
    static let blamesContentUnderAFolderNamedLikeAComplaint =
        "/Volumes/moov atom not found/café.mov: Invalid data found when processing input\n"
    static let contentsNotReadable = "the contents are not a readable video — damaged or not really a video"
    static let verifyNoVerdict = VideoVerifyProbeError.probeFailed(
        "ffprobe could not read the file (exit 1) and the drive may be unavailable — no verdict was recorded")
    static let checkNoVerdict = CheckMediaProbe.ProbeError.couldNotRead(
        "ffprobe could not read the file (exit 1) and the drive may be unavailable")

    /// A scratch directory holding one readable file that is not media.
    static func bench() throws -> (dir: URL, path: String) {
        try #require(FileManager.default.isExecutableFile(atPath: ToolLocator.ffprobePath)
                     && FileManager.default.isExecutableFile(atPath: ToolLocator.ffmpegPath),
                     "ffmpeg/ffprobe not found — both probes refuse before any command")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_probe_badbyte_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("test_clip.mov")
        try Data(repeating: 0x5A, count: 4096).write(to: file)
        return (dir, file.path)
    }

    /// `text` as bytes; with `latin1`, every "é" is the single ISO-8859-1
    /// byte 0xE9 — not UTF-8.
    static func bytes(_ text: String, latin1: Bool) -> Data {
        guard latin1 else { return Data(text.utf8) }
        var out = Data()
        for scalar in text.unicodeScalars {
            if scalar == "\u{E9}" { out.append(0xE9) } else { out.append(contentsOf: Array(String(scalar).utf8)) }
        }
        return out
    }

    /// ffprobe as a real child that writes exactly `stderr` and exits 1,
    /// under the caller's own limits: the bytes cross a real pipe.
    static func ffprobe(saying stderr: Data, claiming dir: URL) -> ScriptedExecutor {
        let octal = stderr.map { "\\" + String($0, radix: 8) }.joined()
        return ScriptedExecutor(claiming: [dir.path]).on("ffprobe", .custom { request in
            var child = request
            child.executable = "/bin/sh"
            child.arguments = ["-c", "printf '\(octal)' 1>&2; exit 1"]
            return await ScriptedExecutor().on("*", .passThrough).run(child)
        })
    }

    // MARK: Verify Video

    @Test("TRUTH (Verify Video): ffprobe blames the contents — Broken, the same diagnosis with a bad byte in the path as with a valid one")
    func verifyVideoBlamedContentsIsBrokenEitherWay() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        var diagnoses: [VideoVerifyDiagnosis] = []
        for latin1 in [false, true] {
            let said = Self.bytes(Self.blamesContent, latin1: latin1)
            #expect((String(data: said, encoding: .utf8) == nil) == latin1)
            let mock = Self.ffprobe(saying: said, claiming: b.dir)
            diagnoses.append(try await mock.scoped { try await VerifyVideoProbe.diagnose(path: b.path) })
            #expect(mock.calls.map(\.tool) == ["ffprobe"], "the header probe and nothing after it")
        }
        #expect(diagnoses[0] == diagnoses[1])
        #expect(diagnoses[1].verdict == .broken)
        #expect(diagnoses[1].findings == [.unopenable(detail: "the contents are not a readable video — damaged or not really a video")])
        #expect(diagnoses[1].facts.fileSizeBytes == 4096)
    }

    @Test("TRUTH (Verify Video): a complaint that does not blame the contents is no verdict, bad byte or not; nor is a file that cannot be read back")
    func verifyVideoNoVerdictEitherWay() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        for words in Self.blamesNothing {
            for latin1 in [false, true] {
                let mock = Self.ffprobe(saying: Self.bytes(words, latin1: latin1), claiming: b.dir)
                await mock.scoped {
                    _ = await #expect(throws: Self.verifyNoVerdict, "\(words.debugDescription) latin1=\(latin1)") {
                        try await VerifyVideoProbe.diagnose(path: b.path)
                    }
                }
            }
        }
        // ffprobe blames the contents, with the bad byte — and the file is gone: I/O, not content.
        let gone = b.dir.appendingPathComponent("test_gone.mov").path
        let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: true), claiming: b.dir)
        await mock.scoped {
            _ = await #expect(throws: Self.verifyNoVerdict) { try await VerifyVideoProbe.diagnose(path: gone) }
        }
    }

    @Test("REVIEW RED 12/07 (Verify Video): the reason is read with the path removed — a folder named like a complaint gives no reason")
    func verifyVideoReasonIsNotTheFolders() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        for latin1 in [false, true] {
            let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContentUnderAFolderNamedLikeAComplaint, latin1: latin1),
                                    claiming: b.dir)
            let diagnosis = try await mock.scoped { try await VerifyVideoProbe.diagnose(path: b.path) }
            #expect(diagnosis.verdict == .broken)
            #expect(diagnosis.findings == [.unopenable(detail: Self.contentsNotReadable)], "latin1=\(latin1)")
        }
    }

    // MARK: Check Media (quick tier)

    @Test("REVIEW RED 12/07 (Check Media): the reason is read with the path removed — a folder named like a complaint gives no reason")
    func checkMediaReasonIsNotTheFolders() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        for latin1 in [false, true] {
            let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContentUnderAFolderNamedLikeAComplaint, latin1: latin1),
                                    claiming: b.dir)
            switch try await mock.scoped({ try await CheckMediaProbe.quick(path: b.path) }) {
            case .unopenable(let detail, _): #expect(detail == Self.contentsNotReadable, "latin1=\(latin1)")
            case .measured: Issue.record("measured")
            }
        }
    }

    @Test("TRUTH (Check Media): ffprobe blames the contents — cannot be opened, the same words with a bad byte in the path as with a valid one")
    func checkMediaBlamedContentsIsUnopenableEitherWay() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        var outcomes: [String] = []
        for latin1 in [false, true] {
            let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: latin1), claiming: b.dir)
            switch try await mock.scoped({ try await CheckMediaProbe.quick(path: b.path) }) {
            case .unopenable(let detail, let size): outcomes.append("unopenable: \(detail) [\(size)]")
            case .measured: outcomes.append("measured")
            }
            #expect(mock.calls.map(\.tool) == ["ffprobe"], "the header probe and nothing after it")
        }
        #expect(outcomes[0] == outcomes[1])
        #expect(outcomes[1] == "unopenable: the contents are not a readable video — damaged or not really a video [4096]")
    }

    @Test("TRUTH (Check Media): a complaint that does not blame the contents is no verdict, bad byte or not; nor is a file that cannot be read back")
    func checkMediaNoVerdictEitherWay() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        for words in Self.blamesNothing {
            for latin1 in [false, true] {
                let mock = Self.ffprobe(saying: Self.bytes(words, latin1: latin1), claiming: b.dir)
                await mock.scoped {
                    _ = await #expect(throws: Self.checkNoVerdict, "\(words.debugDescription) latin1=\(latin1)") {
                        _ = try await CheckMediaProbe.quick(path: b.path)
                    }
                }
            }
        }
        let gone = b.dir.appendingPathComponent("test_gone.mov").path
        let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: true), claiming: b.dir)
        await mock.scoped {
            _ = await #expect(throws: Self.checkNoVerdict) { _ = try await CheckMediaProbe.quick(path: gone) }
        }
    }
}
