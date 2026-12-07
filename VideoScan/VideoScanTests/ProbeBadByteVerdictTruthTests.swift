// ProbeBadByteVerdictTruthTests.swift — TRUTH for Verify Video and Check
// Media (GH #547 review, 2026-12-07): ffprobe's complaint is evidence only
// when its words are text.
//
// History: ProcessRunner used to return "" for a stderr holding one byte that
// is not UTF-8 (a Latin-1 "caf<E9>.mov" from an old disc): no complaint, no
// verdict. Round 1 kept the words around the byte and round 2 read them, so a
// still-readable file whose probe blamed its contents was Broken, bad byte or
// not. ROUND 4 (Codex cycle #435) took that back: keeping the words also kept
// a file NAME's fragments, and a name can read like ffprobe's complaint (a
// newline in it, ": " in a `from '…'` banner). Words that held a byte that is
// not UTF-8 (`Result.stderrWasLossy`) are not read for a verdict at all — the
// pre-#547 answer, no verdict — while the same complaint under a valid name is
// read as before. A complaint that does not blame the contents (memory, the
// drive) is no verdict either way; a tool-trouble veto ("Input/output error")
// is read on the raw words, so removing a path never removes it; and a file
// that cannot be read back is no verdict whatever ffprobe said.
//
// ffprobe is scripted as a REAL child (/bin/sh printf) so the bytes go
// through the real pipe and the real collector; the "still readable" check
// is the production one, on a scratch file. The third surface, Check for
// Issues, is IssuesHeaderReadingTests in Core.

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

@Suite("Verify Video and Check Media — ffprobe's complaint with a byte that is not UTF-8 is no verdict (GH #547)",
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
                                "/Volumes/Synthetic/moov atom not found/End of file/café.mov: Cannot allocate memory\n",
                                // REVIEW RED r4 (Codex #435 #1, a round-3 regression): the slash in
                                // "Input/output error" read as a path, and stripping took the veto away.
                                "[mov,mp4 @ 0x1] moov atom not found\n/tmp/good.mov: Input/output error\n"]
    /// REVIEW RED r4 (Codex #435 #2): a file name's fragments that read like a
    /// content complaint once the path is stripped. With the name's Latin-1
    /// byte the words are lossy and not read. (In valid UTF-8 these predate
    /// #547 and are listed for an issue, so they run only with `latin1`.)
    static let namesFragments = ["/tmp/clip\nInvalid data found café.mov: Cannot allocate memory\n",
                                 "Input #0, mov, from '/tmp/clip: Invalid data found café.mov':\nCannot allocate memory\n"]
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

    @Test("TRUTH (Verify Video): ffprobe blames the contents — Broken under a valid name; no verdict when its words held a byte that is not UTF-8")
    func verifyVideoBlamedContentsIsBrokenOnlyInText() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        let valid = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: false), claiming: b.dir)
        let diagnosis = try await valid.scoped { try await VerifyVideoProbe.diagnose(path: b.path) }
        #expect(valid.calls.map(\.tool) == ["ffprobe"], "the header probe and nothing after it")
        #expect(diagnosis.verdict == .broken)
        #expect(diagnosis.findings == [.unopenable(detail: Self.contentsNotReadable)])
        #expect(diagnosis.facts.fileSizeBytes == 4096)

        let said = Self.bytes(Self.blamesContent, latin1: true)
        #expect(String(data: said, encoding: .utf8) == nil)
        let lossy = Self.ffprobe(saying: said, claiming: b.dir)
        await lossy.scoped {
            _ = await #expect(throws: Self.verifyNoVerdict) { try await VerifyVideoProbe.diagnose(path: b.path) }
        }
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
        for words in Self.namesFragments {
            let mock = Self.ffprobe(saying: Self.bytes(words, latin1: true), claiming: b.dir)
            await mock.scoped {
                _ = await #expect(throws: Self.verifyNoVerdict, "\(words.debugDescription)") {
                    try await VerifyVideoProbe.diagnose(path: b.path)
                }
            }
        }
        // ffprobe blames the contents under a valid name — and the file is gone: I/O, not content.
        let gone = b.dir.appendingPathComponent("test_gone.mov").path
        let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: false), claiming: b.dir)
        await mock.scoped {
            _ = await #expect(throws: Self.verifyNoVerdict) { try await VerifyVideoProbe.diagnose(path: gone) }
        }
    }

    @Test("REVIEW RED 12/07 (Verify Video): the reason is read with the path removed — a folder named like a complaint gives no reason")
    func verifyVideoReasonIsNotTheFolders() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContentUnderAFolderNamedLikeAComplaint, latin1: false),
                                claiming: b.dir)
        let diagnosis = try await mock.scoped { try await VerifyVideoProbe.diagnose(path: b.path) }
        #expect(diagnosis.verdict == .broken)
        #expect(diagnosis.findings == [.unopenable(detail: Self.contentsNotReadable)])
        // Round 4: with a byte that is not UTF-8 in the name there is no verdict at all.
        let lossy = Self.ffprobe(saying: Self.bytes(Self.blamesContentUnderAFolderNamedLikeAComplaint, latin1: true),
                                 claiming: b.dir)
        await lossy.scoped {
            _ = await #expect(throws: Self.verifyNoVerdict) { try await VerifyVideoProbe.diagnose(path: b.path) }
        }
    }

    // MARK: Check Media (quick tier)

    @Test("REVIEW RED 12/07 (Check Media): the reason is read with the path removed — a folder named like a complaint gives no reason")
    func checkMediaReasonIsNotTheFolders() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContentUnderAFolderNamedLikeAComplaint, latin1: false),
                                claiming: b.dir)
        switch try await mock.scoped({ try await CheckMediaProbe.quick(path: b.path) }) {
        case .unopenable(let detail, _): #expect(detail == Self.contentsNotReadable)
        case .measured: Issue.record("measured")
        }
        // Round 4: with a byte that is not UTF-8 in the name there is no verdict at all.
        let lossy = Self.ffprobe(saying: Self.bytes(Self.blamesContentUnderAFolderNamedLikeAComplaint, latin1: true),
                                 claiming: b.dir)
        await lossy.scoped {
            _ = await #expect(throws: Self.checkNoVerdict) { _ = try await CheckMediaProbe.quick(path: b.path) }
        }
    }

    @Test("TRUTH (Check Media): ffprobe blames the contents — cannot be opened under a valid name; no verdict when its words held a byte that is not UTF-8")
    func checkMediaBlamedContentsIsUnopenableOnlyInText() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        let valid = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: false), claiming: b.dir)
        switch try await valid.scoped({ try await CheckMediaProbe.quick(path: b.path) }) {
        case .unopenable(let detail, let size): #expect(detail == Self.contentsNotReadable && size == 4096)
        case .measured: Issue.record("measured")
        }
        #expect(valid.calls.map(\.tool) == ["ffprobe"], "the header probe and nothing after it")
        let lossy = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: true), claiming: b.dir)
        await lossy.scoped {
            _ = await #expect(throws: Self.checkNoVerdict) { _ = try await CheckMediaProbe.quick(path: b.path) }
        }
    }

    /// Check Media's facts-only probe (Get Media Info) stores no verdict, but
    /// its skip reason is a sentence about the file: it claims nothing about
    /// the contents from lossy words, nor beside a veto (round 4).
    @Test("REVIEW RED r4 (Check Media facts): the skip reason claims nothing about the contents from lossy words or beside a veto")
    func checkMediaFactsReasonClaimsNothing() async throws {
        let b = try Self.bench()
        defer { try? FileManager.default.removeItem(at: b.dir) }
        func reason(_ said: Data) async -> String? {
            let mock = Self.ffprobe(saying: said, claiming: b.dir)
            switch await mock.scoped({ await CheckMediaProbe.facts(path: b.path) }) {
            case .success: return nil
            case .failure(let skip): return skip.reason
            }
        }
        #expect(await reason(Self.bytes(Self.blamesContent, latin1: false)) == Self.contentsNotReadable)
        #expect(await reason(Self.bytes(Self.blamesContent, latin1: true)) == VerifyVideoRules.couldNotReadIt)
        for words in Self.namesFragments {
            #expect(await reason(Self.bytes(words, latin1: true)) == VerifyVideoRules.couldNotReadIt, "\(words.debugDescription)")
        }
        #expect(await reason(Data("[mov,mp4 @ 0x1] moov atom not found\n/tmp/good.mov: Input/output error\n".utf8))
                == VerifyVideoRules.couldNotReadIt)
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
        for words in Self.namesFragments {
            let mock = Self.ffprobe(saying: Self.bytes(words, latin1: true), claiming: b.dir)
            await mock.scoped {
                _ = await #expect(throws: Self.checkNoVerdict, "\(words.debugDescription)") {
                    _ = try await CheckMediaProbe.quick(path: b.path)
                }
            }
        }
        let gone = b.dir.appendingPathComponent("test_gone.mov").path
        let mock = Self.ffprobe(saying: Self.bytes(Self.blamesContent, latin1: false), claiming: b.dir)
        await mock.scoped {
            _ = await #expect(throws: Self.checkNoVerdict) { _ = try await CheckMediaProbe.quick(path: gone) }
        }
    }
}
