// ProcessRunnerLineStreamTests.swift — ProcessRunner's line callbacks
// (`stdoutLine:` / `stderrLine:`) against pipe reads that end anywhere.
//
// REGRESSION (GH #261, QA of the Footage Spectrum trial 2026-10-03):
// `LineStreamer.append` decoded each pipe chunk on its own, and a chunk whose
// bytes were not valid UTF-8 by themselves was dropped whole. A read that ended
// inside a multibyte character ("·", "é", any non-ASCII file name) lost every
// line in that chunk — a DONE/OUTCOME line, a progress line.
//
//   LOGIC      a payload cut at EVERY byte offset (inside 2-, 3- and 4-byte
//              characters, inside a CRLF, between lines) delivers the same
//              lines as the uncut payload; `finish` delivers an unterminated
//              tail once.
//   TRUTH      a line is what the child wrote: a line whose bytes are not
//              UTF-8 at all is delivered with U+FFFD where the bad bytes
//              were — never dropped, and never takes its neighbours with it.
//   ISOLATION  no handler: nothing is buffered. Two streamers do not share
//              state (stdout and stderr each keep their own partial line).
//   SCALE      100k lines fed 7 bytes at a time arrive whole and in order,
//              inside a TimingBudget (quiet-machine).
//   TRUTH      a leading byte-order mark is not part of a line (review 12/04).
//   E2E        the real pipe: `printf` half a character, wait, the rest.
// Media matrix and sensor do not apply (no media; no cross-codebase invariant).

import Foundation
import Testing
@testable import VideoScanCore

/// Lines a handler was given, in order (the handler runs on the pipe reader's queue).
private final class LinesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

@Suite("ProcessRunner — line callbacks survive any read boundary (GH #261)", .timeLimit(.minutes(2)))
struct ProcessRunnerLineStreamTests {

    /// Feeds `chunks` to a fresh streamer, then `finish`; the lines the handler saw.
    private static func lines(_ chunks: [Data]) -> [String] {
        let box = LinesBox()
        let streamer = ProcessRunner.LineStreamer(lineHandler: { box.append($0) })
        for chunk in chunks { streamer.append(chunk) }
        streamer.finish()
        return box.lines
    }

    /// 2-byte (· é), 3-byte (—, 日本) and 4-byte (🎞) characters, a CRLF, an empty line, an unterminated tail.
    static let payload = "A · b\ncafé — DONE\r\n\n日本 🎞 clip.mov\nOUTCOME ok · tail"
    static let expected = ["A · b", "café — DONE", "日本 🎞 clip.mov", "OUTCOME ok · tail"]

    @Test("the QA red test: a read that ends inside a multibyte character loses nothing")
    func aLineSplitInsideAMultibyteCharacterIsDelivered() async {
        let box = LinesBox()
        // \302\267 is "·" (U+00B7). The sleep puts its two bytes in two pipe reads.
        let r = await ProcessRunner.runProcess(executable: "/bin/sh",
                                               arguments: ["-c", "printf 'A \\302'; sleep 0.3; printf '\\267 b\\n'"],
                                               stdoutLine: { box.append($0) })
        #expect(r.exitCode == 0)
        #expect(box.lines == ["A · b"])
    }

    @Test("stderr takes the same path: a split character on stderr loses nothing")
    func aSplitCharacterOnStderrIsDelivered() async {
        let box = LinesBox()
        let r = await ProcessRunner.runProcess(executable: "/bin/sh",
                                               arguments: ["-c", "printf 'caf\\303' 1>&2; sleep 0.3; printf '\\251 done\\n' 1>&2"],
                                               stderrLine: { box.append($0) })
        #expect(r.exitCode == 0)
        #expect(box.lines == ["café done"])
    }

    @Test("cut at every byte offset, the lines are the uncut payload's")
    func everyTwoWaySplitDeliversTheSameLines() {
        let bytes = Data(Self.payload.utf8)
        #expect(Self.lines([bytes]) == Self.expected, "the uncut payload")
        for cut in 0...bytes.count {
            let got = Self.lines([bytes.prefix(cut), bytes.suffix(from: cut)])
            #expect(got == Self.expected, "cut at byte \(cut) of \(bytes.count): \(got)")
        }
    }

    @Test("one byte per read: every character is split everywhere at once")
    func oneByteAtATimeDeliversTheSameLines() {
        let got = Self.lines(Data(Self.payload.utf8).map { Data([$0]) })
        #expect(got == Self.expected)
    }

    @Test("a line that is not UTF-8 at all is delivered with U+FFFD, and its neighbours are untouched")
    func aLineOfInvalidBytesIsDeliveredLossyNotDropped() {
        var bytes = Data("before\n".utf8)
        bytes.append(contentsOf: [0x4C, 0x61, 0x74, 0x69, 0x6E, 0x31, 0x20, 0xE9, 0x0A])   // "Latin1 " + ISO-8859-1 é
        bytes.append(Data("after · ok\n".utf8))
        #expect(Self.lines([bytes]) == ["before", "Latin1 \u{FFFD}", "after · ok"])
    }

    /// Review of 9bee8289e (2026-12-04): the whole-read decode this replaced
    /// swallowed a leading U+FEFF, so a parser's `hasPrefix("out_time_us=")`
    /// matched; the lossy per-line decode kept it, and delivered a BOM-only
    /// line as a "line".
    @Test("a leading byte-order mark is not part of the line; a BOM-only line is blank")
    func aLeadingByteOrderMarkIsNotPartOfTheFirstLine() {
        let bom = Data([0xEF, 0xBB, 0xBF])
        #expect(Self.lines([bom + Data("out_time_us=5\n".utf8)]) == ["out_time_us=5"])
        #expect(Self.lines([bom + Data("\n".utf8), Data("next\n".utf8)]) == ["next"], "a BOM-only line is not delivered")
        #expect(Self.lines([bom.prefix(2), bom.suffix(1) + Data("split\n".utf8)]) == ["split"], "the mark itself cut by a read")
        #expect(Self.lines([Data("a\u{FEFF}b\n".utf8)]) == ["a\u{FEFF}b"], "inside a line it is the child's text, kept")
    }

    @Test("finish delivers an unterminated tail once; a second finish delivers nothing")
    func finishFlushesTheTailOnce() {
        let box = LinesBox()
        let streamer = ProcessRunner.LineStreamer(lineHandler: { box.append($0) })
        streamer.append(Data("one\ntw".utf8))
        #expect(box.lines == ["one"], "a partial line waits for its newline")
        streamer.append(Data("o · \u{00E9}".utf8.dropLast()))      // ends inside é
        streamer.finish()
        #expect(box.lines == ["one", "two · \u{FFFD}"], "the child died mid-character: what it wrote is shown, the cut marked")
        streamer.finish()
        #expect(box.lines.count == 2)
    }

    @Test("no handler: nothing is kept; two streamers keep their own partial lines")
    func streamersAreIndependentAndAnAbsentHandlerBuffersNothing() {
        let silent = ProcessRunner.LineStreamer(lineHandler: nil)
        silent.append(Data(repeating: 0x41, count: 1 << 20))
        #expect(silent.pendingByteCount == 0)
        let out = LinesBox(), err = LinesBox()
        let a = ProcessRunner.LineStreamer(lineHandler: { out.append($0) })
        let b = ProcessRunner.LineStreamer(lineHandler: { err.append($0) })
        a.append(Data([0x41, 0x20, 0xC2])); b.append(Data("err half".utf8)); a.append(Data([0xB7, 0x0A])); b.append(Data(" done\n".utf8))
        #expect(out.lines == ["A ·"] && err.lines == ["err half done"])
        #expect(a.pendingByteCount == 0 && b.pendingByteCount == 0, "a delivered line leaves nothing behind")
    }

    @Test("100k lines fed 7 bytes at a time arrive whole and in order, inside a budget", .tags(.quietMachine))
    func oneHundredThousandLinesInSevenByteReads() {
        let count = 100_000
        var bytes = Data()
        for i in 0..<count { bytes.append(Data("clip \(i) · é\n".utf8)) }
        let box = LinesBox()
        let streamer = ProcessRunner.LineStreamer(lineHandler: { box.append($0) })
        var offset = 0
        var mostPending = 0
        let loadBefore = TimingBudget.sampleLoad()
        let took = ContinuousClock().measure {
            while offset < bytes.count {
                let end = min(offset + 7, bytes.count)
                streamer.append(bytes.subdata(in: offset..<end))
                mostPending = max(mostPending, streamer.pendingByteCount)
                offset = end
            }
            streamer.finish()
        }
        // ~1.7 MB in ~243k reads: 0.12 s in Debug on the dev Mac (30 cores, 2026-12-04). A buffer that rescans or
        // recopies what it already holds on every read is quadratic and lands far outside this.
        expectWithinTimingBudget("LineStreamer: 100k lines in 7-byte reads", measured: took, budget: .seconds(5), loadBefore: loadBefore)
        let got = box.lines
        #expect(got.count == count)
        #expect(got.first == "clip 0 · é" && got.last == "clip \(count - 1) · é")
        #expect(got.indices.allSatisfy { got[$0] == "clip \($0) · é" }, "every line whole, in order")
        #expect(mostPending < 64, "only the partial line is held between reads (held \(mostPending) bytes)")
    }
}
