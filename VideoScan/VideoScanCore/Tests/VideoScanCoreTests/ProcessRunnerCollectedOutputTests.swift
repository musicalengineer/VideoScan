// ProcessRunnerCollectedOutputTests.swift — the COLLECTED copy of a child's
// output (`ProcessRunner.Result.stdout` / `.stderr`), against bytes that are
// not UTF-8 and a size cap that lands anywhere.
//
// REGRESSION (GH #547, found by the review of GH #261's fix, 2026-12-04):
// `DataCollector.string` decoded the whole captured buffer strictly. One byte
// that is not UTF-8 anywhere in it (a Latin-1 file name a tool echoes), or a
// cap that cut inside a multibyte character, made the whole thing nil:
// `Result.stderr` "" and `Result.stdout` nil. A failure tail quoted nothing,
// and a proof path's "one word on stderr is an error" saw no word.
//
//   LOGIC      a cap inside a 2-, 3- and 4-byte character keeps everything
//              before that character; a cap exactly on a boundary keeps
//              exactly the cap; the same whether the bytes arrive in one read
//              or one byte at a time.
//   TRUTH      what the child wrote is what the Result says: valid text is
//              unchanged byte for byte; a byte that is not UTF-8 is U+FFFD in
//              place, and the text around it is kept. A stream the CHILD ended
//              mid-character shows the cut (U+FFFD); only the runner's own cap
//              is trimmed silently.
//   ISOLATION  two collectors share nothing; a zero cap collects nothing.
//   SCALE      1 MiB of bytes that are not UTF-8 decodes to 1 MiB of U+FFFD.
//   E2E        the real pipe: the reviewer's two red tests, a failed run that
//              still reads as failed, and an exit-0 run whose only stderr word
//              is not UTF-8.
//   REVIEW     (2026-12-07, round 2) the cap is SAID, not guessed from a
//              length (`stdoutTruncated` / `stderrTruncated`: a stream cut
//              inside a character is shorter than its cap); and only a
//              genuinely cut, otherwise valid character is trimmed — a byte
//              or pair that starts nothing is the child's and is shown.
// Media matrix and sensor do not apply (no media; no cross-codebase invariant).

import Foundation
import Testing
@testable import VideoScanCore

private final class CollectedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

@Suite("ProcessRunner — the collected output survives bad bytes and any cap (GH #547)", .timeLimit(.minutes(2)))
struct ProcessRunnerCollectedOutputTests {

    /// What a collector with `limit` says after being fed `chunks`.
    private static func collected(_ chunks: [Data], limit: Int? = nil) -> String? {
        let collector = ProcessRunner.DataCollector(limitBytes: limit)
        for chunk in chunks { collector.append(chunk) }
        return collector.string
    }

    private static func oneByteAtATime(_ bytes: Data) -> [Data] { bytes.map { Data([$0]) } }

    /// A 2-byte, a 3-byte and a 4-byte character.
    static let characters = ["é", "—", "🎞"]

    @Test("one byte that is not UTF-8, in the middle: U+FFFD in its place, every other character kept")
    func anInvalidByteInTheMiddleKeepsTheText() {
        var bytes = Data("ffprobe: title : caf".utf8)
        bytes.append(0xE9)                                              // ISO-8859-1 é
        bytes.append(Data(": Invalid data found\nsecond · line\n".utf8))
        let expected = "ffprobe: title : caf\u{FFFD}: Invalid data found\nsecond · line\n"
        #expect(Self.collected([bytes]) == expected)
        #expect(Self.collected(Self.oneByteAtATime(bytes)) == expected, "one byte per read")
        #expect(Self.collected([bytes], limit: 256 * 1024) == expected, "under a cap it does not reach")
    }

    @Test("a cap inside a 2-, 3- or 4-byte character keeps everything before that character", arguments: characters)
    func aCapInsideACharacterCutsBeforeIt(character: String) {
        let bytes = Data(("ab" + character + " could not be opened\n").utf8)
        let width = character.utf8.count
        for inside in 1..<width {
            let cap = 2 + inside                                        // "ab" + `inside` byte(s) of the character
            #expect(Self.collected([bytes], limit: cap) == "ab", "\(character): cap \(cap), one read")
            #expect(Self.collected(Self.oneByteAtATime(bytes), limit: cap) == "ab", "\(character): cap \(cap), one byte per read")
            #expect(Self.collected([bytes.prefix(cap - 1), bytes.suffix(from: cap - 1)], limit: cap) == "ab",
                    "\(character): cap \(cap), a read that ends one byte short of it")
        }
    }

    @Test("a cap exactly on a character boundary keeps exactly the cap", arguments: characters)
    func aCapOnABoundaryKeepsExactlyTheCap(character: String) {
        let text = "ab" + character + " tail"
        let bytes = Data(text.utf8)
        let width = character.utf8.count
        #expect(Self.collected([bytes], limit: 2) == "ab", "just before \(character)")
        #expect(Self.collected([bytes], limit: 2 + width) == "ab" + character, "just after \(character)")
        #expect(Self.collected(Self.oneByteAtATime(bytes), limit: 2 + width) == "ab" + character, "just after, one byte per read")
        #expect(Self.collected([bytes], limit: bytes.count) == text, "the cap is the stream's length: nothing was cut")
        #expect(Self.collected([bytes], limit: bytes.count + 1) == text, "a cap it does not reach")
        #expect(Self.collected([bytes], limit: 0)?.isEmpty == true, "a zero cap collects nothing")
    }

    @Test("valid text is unchanged byte for byte, capped or not, however it is read")
    func validTextIsUnchangedByteForByte() throws {
        let text = "A · b\ncafé — DONE\r\n\n日本 🎞 clip.mov\n\tOUTCOME ok · tail  "
        let bytes = Data(text.utf8)
        for chunks in [[bytes], Self.oneByteAtATime(bytes)] {
            for limit in [nil, bytes.count, 256 * 1024] as [Int?] {
                let got = try #require(Self.collected(chunks, limit: limit))
                #expect(Data(got.utf8) == bytes, "limit \(String(describing: limit)), \(chunks.count) read(s)")
            }
        }
        #expect(Self.collected([])?.isEmpty == true, "nothing written is the empty string")
    }

    @Test("only the runner's own cap is trimmed: a stream the child ended mid-character shows the cut")
    func aStreamTheChildEndedMidCharacterShowsTheCut() {
        let bytes = Data("two · \u{00E9}".utf8.dropLast())              // the child died inside é
        #expect(Self.collected([bytes]) == "two · \u{FFFD}", "no cap")
        #expect(Self.collected([bytes], limit: bytes.count) == "two · \u{FFFD}", "the cap dropped nothing, so it trimmed nothing")
        // The cap cuts after a byte that is not the start of anything: that byte is the child's, and is shown.
        #expect(Self.collected([Data([0x61, 0x62, 0xFF, 0x63, 0x64])], limit: 3) == "ab\u{FFFD}")
        #expect(Self.collected([Data([0x61, 0x62, 0x80, 0x63, 0x64])], limit: 3) == "ab\u{FFFD}", "a stray continuation byte")
    }

    /// REVIEW RED R4 (2026-12-07): C0, C1 and F5…FF start no character, and
    /// E0 80 / ED A0 / F4 90 are the start of none (over-long, a surrogate,
    /// past U+10FFFF). They were taken for a character the cap had cut and
    /// dropped in silence; they are the CHILD's bad bytes.
    @Test("bytes that cannot start a character are shown at the cap, not dropped",
          arguments: [[0xC0], [0xC1], [0xF5], [0xF7], [0xF8], [0xFF], [0xE0, 0x80], [0xE0, 0x9F], [0xED, 0xA0], [0xED, 0xBF],
                      [0xF0, 0x80], [0xF0, 0x8F], [0xF4, 0x90], [0xF4, 0xBF], [0xC0, 0x80], [0xF5, 0x80, 0x80]] as [[UInt8]])
    func aByteThatStartsNothingAtTheCapIsShown(tail: [UInt8]) {
        let kept: [UInt8] = [0x61, 0x62] + tail
        let collector = ProcessRunner.DataCollector(limitBytes: kept.count)
        collector.append(Data(kept + [0x63, 0x64]))
        // Lossy on purpose: the expectation is what the decoder alone makes of these bytes.
        // swiftlint:disable:next optional_data_string_conversion
        let expected = String(decoding: kept, as: UTF8.self)       // "ab" + U+FFFD for what the decoder cannot read
        #expect(expected.hasPrefix("ab\u{FFFD}"))
        #expect(collector.string == expected, "got \(collector.string.debugDescription), the decoder alone says \(expected.debugDescription)")
        #expect(collector.truncated)
    }

    /// The other side of R4: the first and last second byte each lead allows.
    /// These ARE the start of a character, so the cap's cut is left out whole.
    @Test("a valid start of a character at the cap is still left out whole, at each edge of the second byte's range",
          arguments: [[0xC2], [0xDF], [0xE0], [0xEF], [0xF0], [0xF4], [0xE0, 0xA0], [0xE0, 0xBF], [0xE1, 0x80], [0xEC, 0xBF],
                      [0xED, 0x80], [0xED, 0x9F], [0xEE, 0x80], [0xEF, 0xBF], [0xF0, 0x90], [0xF0, 0xBF], [0xF1, 0x80],
                      [0xF3, 0xBF], [0xF4, 0x80], [0xF4, 0x8F], [0xF0, 0x90, 0x80], [0xF4, 0x8F, 0xBF]] as [[UInt8]])
    func aValidStartOfACharacterAtTheCapIsLeftOut(tail: [UInt8]) {
        let kept: [UInt8] = [0x61, 0x62] + tail
        let collector = ProcessRunner.DataCollector(limitBytes: kept.count)
        collector.append(Data(kept + [0x80, 0x80, 0x80]))
        #expect(collector.string == "ab", "got \(collector.string.debugDescription)")
        #expect(collector.truncated)
    }

    /// REVIEW RED R3 (2026-12-07): a consumer could only guess "did the cap
    /// drop bytes?" from the text's length, and a stream cut inside a
    /// character is SHORTER than its cap. The collector says so itself.
    @Test("the collector says when its cap dropped bytes — also when the text is shorter than the cap")
    func theCollectorSaysWhenItsCapDroppedBytes() {
        let bytes = Data("café and more".utf8)                              // é is bytes 3 and 4
        func truncated(_ limit: Int?, _ chunks: [Data]) -> Bool {
            let collector = ProcessRunner.DataCollector(limitBytes: limit)
            for chunk in chunks { collector.append(chunk) }
            return collector.truncated
        }
        for chunks in [[bytes], Self.oneByteAtATime(bytes)] {
            #expect(truncated(4, chunks), "cut inside é: the text is 3 bytes under a cap of 4")
            #expect(truncated(5, chunks), "cut on a boundary")
            #expect(truncated(0, chunks), "a zero cap drops everything")
            #expect(truncated(bytes.count - 1, chunks))
            #expect(!truncated(bytes.count, chunks), "the cap is the stream's length: nothing was dropped")
            #expect(!truncated(bytes.count + 1, chunks))
            #expect(!truncated(nil, chunks), "no cap")
        }
        #expect(!truncated(4, []) && !truncated(0, []) && !truncated(0, [Data()]), "nothing written, nothing dropped")
    }

    @Test("a leading byte-order mark is not text, whether or not the rest is valid")
    func aLeadingByteOrderMarkIsNotText() {
        let bom = Data([0xEF, 0xBB, 0xBF])
        #expect(Self.collected([bom + Data("12.5\n".utf8)]) == "12.5\n", "valid: as it always was")
        #expect(Self.collected([bom + Data([0x31, 0x32, 0xE9, 0x0A])]) == "12\u{FFFD}\n", "with a bad byte: the same rule")
    }

    @Test("two collectors share nothing")
    func collectorsAreIndependent() {
        let out = ProcessRunner.DataCollector(limitBytes: nil), err = ProcessRunner.DataCollector(limitBytes: 4)
        out.append(Data([0x41, 0xC3])); err.append(Data("caf".utf8)); out.append(Data([0xA9])); err.append(Data([0xC3, 0xA9, 0x21]))
        #expect(out.string == "Aé")
        #expect(err.string == "caf")
    }

    @Test("1 MiB of bytes that are not UTF-8 is 1 MiB of U+FFFD, not nothing")
    func aMebibyteOfBadBytesIsAllShown() throws {
        let count = 1 << 20
        let got = try #require(Self.collected([Data(repeating: 0xE9, count: count)]))
        #expect(got.unicodeScalars.count == count)
        #expect(got.unicodeScalars.allSatisfy { $0 == "\u{FFFD}" })
    }

    // MARK: The real pipe

    /// The reviewer's red test (2026-12-04): after GH #261 the line callback
    /// showed the complaint and `Result.stderr` was "".
    @Test("what the line callback was shown is also in the Result")
    func whatTheLineCallbackWasShownIsAlsoInTheResult() async {
        let box = CollectedLines()
        let r = await ProcessRunner.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'ffprobe: title : caf\\351: Invalid data found\\n' 1>&2; exit 3"],
            stderrLine: { box.append($0) })
        #expect(r.exitCode == 3)
        #expect(box.lines == ["ffprobe: title : caf\u{FFFD}: Invalid data found"])
        #expect(r.stderr == "ffprobe: title : caf\u{FFFD}: Invalid data found\n", "Result.stderr = \(r.stderr.debugDescription)")
    }

    /// The reviewer's red test: the cap is "caf" + the first byte of é.
    @Test("a cap that lands inside a character keeps what came before it")
    func aCapThatLandsInsideACharacterKeepsWhatCameBeforeIt() async {
        let r = await ProcessRunner.runProcess(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'caf\\303\\251 could not be opened\\n' 1>&2; exit 1"],
            stderrLimitBytes: 4)
        #expect(r.exitCode == 1)
        #expect(r.stderr == "caf", "Result.stderr = \(r.stderr.debugDescription)")
    }

    /// REVIEW RED R3, through the real pipe: the reviewer's run (a cap of 4
    /// inside é) reads "caf" — 3 bytes, under the cap — and must still be
    /// known to be capped. Each stream answers for itself.
    @Test("a Result says which stream its cap cut; a stream it did not cut, and a run with no child, say false")
    func aResultSaysWhichStreamWasCut() async {
        let script = "printf 'caf\\303\\251 and a great deal more that was dropped\\n' 1>&2; printf 'ok\\n'; exit 0"
        let cut = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", script], stderrLimitBytes: 4)
        #expect(cut.exitCode == 0 && cut.stderr == "caf")
        #expect(cut.stderr.utf8.count < 4, "the length idiom reads this as complete")
        #expect(cut.stderrTruncated, "stderr \(cut.stderr.debugDescription) was cut by a cap of 4")
        #expect(!cut.stdoutTruncated && cut.stdout == "ok\n")

        let whole = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", script])
        #expect(!whole.stderrTruncated && !whole.stdoutTruncated && whole.stderr.hasSuffix("dropped\n"))

        let outCut = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", script], stdoutLimitBytes: 2)
        #expect(outCut.stdoutTruncated && outCut.stdout == "ok" && !outCut.stderrTruncated)
        let exact = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", script], stdoutLimitBytes: 3)
        #expect(!exact.stdoutTruncated && exact.stdout == "ok\n", "a cap the stream exactly fills dropped nothing")

        let streamed = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", script],
                                                      stdoutLine: { _ in }, stdoutLimitBytes: 0)
        #expect(streamed.stdoutTruncated && streamed.stdout?.isEmpty == true, "a zero cap: the collected copy is not what the child wrote")

        let never = await ProcessRunner.runProcess(executable: "/nonexistent-\(UUID().uuidString)/tool", arguments: [], stderrLimitBytes: 4)
        #expect(!never.launched && !never.stdoutTruncated && !never.stderrTruncated)
    }

    /// GH #547 round 4: the text around a bad byte is kept for SHOWING; a
    /// reader that JUDGES the words must know it had to be substituted —
    /// `Result.stdoutWasLossy` / `.stderrWasLossy`, through the real pipe.
    @Test("a Result says which stream held bytes that are not UTF-8; a cap inside a character, valid text and no child say false")
    func aResultSaysWhichStreamWasLossy() async {
        let errBad = await ProcessRunner.runProcess(
            executable: "/bin/sh", arguments: ["-c", "printf 'ok\\n'; printf 'caf\\351.mov: x\\n' 1>&2; exit 1"])
        #expect(errBad.stderrWasLossy && !errBad.stdoutWasLossy, "\(errBad.stderr.debugDescription)")
        #expect(errBad.stderr == "caf\u{FFFD}.mov: x\n", "the text is still all there to show")

        let outBad = await ProcessRunner.runProcess(
            executable: "/bin/sh", arguments: ["-c", "printf 'caf\\351\\n'; printf 'fine\\n' 1>&2"])
        #expect(outBad.stdoutWasLossy && !outBad.stderrWasLossy)

        let valid = await ProcessRunner.runProcess(
            executable: "/bin/sh", arguments: ["-c", "printf 'caf\\303\\251\\n'; printf 'caf\\303\\251\\n' 1>&2"])
        #expect(!valid.stdoutWasLossy && !valid.stderrWasLossy)

        // The runner's own cap cutting é in half is not a substitution: left out, not replaced.
        let capped = await ProcessRunner.runProcess(
            executable: "/bin/sh", arguments: ["-c", "printf 'caf\\303\\251 x\\n' 1>&2"], stderrLimitBytes: 4)
        #expect(capped.stderr == "caf" && capped.stderrTruncated && !capped.stderrWasLossy)

        // The CHILD ending mid-character is the child's bad byte: shown as U+FFFD, and lossy.
        let childCut = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "printf 'caf\\303' 1>&2"])
        #expect(childCut.stderr == "caf\u{FFFD}" && childCut.stderrWasLossy)

        let never = await ProcessRunner.runProcess(executable: "/nonexistent-\(UUID().uuidString)/tool", arguments: [])
        #expect(!never.launched && !never.stdoutWasLossy && !never.stderrWasLossy)
    }

    @Test("stdout takes the same path, and a failed run still reads as failed")
    func stdoutWithABadByteIsPresentAndAFailedRunStaysFailed() async {
        let failed = await ProcessRunner.runProcess(
            executable: "/bin/sh", arguments: ["-c", "printf 'name=caf\\351.mov\\nduration=12.5\\n'; exit 3"])
        #expect(failed.stdout == "name=caf\u{FFFD}.mov\nduration=12.5\n", "stdout = \(String(describing: failed.stdout))")
        #expect(failed.exitCode == 3 && !failed.succeeded, "what the child wrote is shown; its exit code still decides")

        let capped = await ProcessRunner.runProcess(
            executable: "/bin/sh", arguments: ["-c", "printf 'caf\\303\\251 x\\n'"], stdoutLimitBytes: 4)
        #expect(capped.stdout == "caf", "stdout = \(String(describing: capped.stdout))")
    }

    /// The shape of BalancedCopyProofMeasure's packet pass: ffprobe at
    /// `-v error` exits 0, and one word on stderr is an error. A word that
    /// is not UTF-8 must still be a word.
    @Test("exit 0 with one stderr word that is not UTF-8: stderr is not empty")
    func anExitZeroRunThatSaidSomethingUndecodableStillSaidSomething() async {
        let r = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "printf '\\351\\n' 1>&2; exit 0"])
        #expect(r.exitCode == 0)
        let said = r.stderr.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) })
        #expect(said == "\u{FFFD}", "Result.stderr = \(r.stderr.debugDescription)")
    }
}
