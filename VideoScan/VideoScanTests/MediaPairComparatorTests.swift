import Testing
import Foundation
import VideoScanCore
@testable import VideoScan

// MARK: - MediaPairComparator tests (2026-06-10)
//
// Quick Two-File Check ("Compare These Two Files…"). The engine was
// deliberately layered so the decision logic is pure:
//
//   - PairCompareLogic.parseStreamHashes — ffmpeg streamhash stdout parser
//   - PairCompareLogic.streamContentMatches — per-type digest multiset compare
//   - PairCompareLogic.verdict — tier evidence → verdict fold
//   - PairCompareLogic.metadataDiff — side-by-side VideoRecord field diff
//
// Plus two I/O helpers testable with tiny temp files (no media fixtures):
//
//   - MediaPairComparator.fileSize(atPath:)
//   - MediaPairComparator.sha256OfFile(atPath:...) — chunked async hasher
//
// Per the project's safety-critical testing policy, every behavior gets
// positive AND negative coverage — especially "empty never matches",
// which is the difference between "identical" and "we hashed nothing".
//
// (Swift Testing notes for C++ readers: `#expect(x == y)` ≈ EXPECT_EQ;
// `#expect(throws:)` ≈ EXPECT_THROW; `@Suite`/`@Test` ≈ test fixtures
// and TEST_F, but each @Test gets a fresh struct instance.)

// MARK: - Stream hash parsing

@Suite("PairCompareLogic.parseStreamHashes")
struct ParseStreamHashesTests {

    typealias StreamHash = PairCompareLogic.StreamHash

    /// A well-formed SHA-256 digest (64 hex digits) made of one digit.
    static func sha(_ digit: Character) -> String { String(repeating: digit, count: 64) }

    // Positive: a normal two-stream file (video + audio).
    @Test func wellFormedMultiStreamOutput() {
        let output = """
        0,v,SHA256=58f8c2fabc123\(String(repeating: "0", count: 51))
        1,a,SHA256=\(Self.sha("9"))
        """
        let hashes = PairCompareLogic.parseStreamHashes(output)
        #expect(hashes == [
            StreamHash(index: 0, type: "v", digest: "58f8c2fabc123" + String(repeating: "0", count: 51)),
            StreamHash(index: 1, type: "a", digest: Self.sha("9")),
        ])
    }

    // Negative (2026-12-07): ONE line that is not a hash line makes the
    // whole answer unusable. Skipping it would compare the streams that
    // are left — two files whose picture line is garbage and whose sound
    // matches would read "same content".
    @Test func oneMalformedLineRefusesTheWholeOutput() {
        let good = "0,v,SHA256=\(Self.sha("a"))\n1,a,SHA256=\(Self.sha("c"))"
        #expect(PairCompareLogic.parseStreamHashes(good).count == 2)
        for bad in ["this is not a hash line", "not,enough", "x,v,SHA256=\(Self.sha("b"))", ",,,",
                    "0,,SHA256=\(Self.sha("b"))", "0,v,SHA256=\u{FFFD}", "2,s,SHA256=abcd"] {
            #expect(PairCompareLogic.parseStreamHashes(good + "\n" + bad).isEmpty, "after: \(bad)")
            #expect(PairCompareLogic.parseStreamHashes(bad + "\n" + good).isEmpty, "before: \(bad)")
        }
        // Blank lines are not lines.
        #expect(PairCompareLogic.parseStreamHashes("\n" + good + "\n\n   \n").count == 2)
    }

    // Negative: empty input yields nothing (and must not crash).
    @Test func emptyStringYieldsNoHashes() {
        #expect(PairCompareLogic.parseStreamHashes("").isEmpty)
        #expect(PairCompareLogic.parseStreamHashes("\n\n   \n").isEmpty)
    }

    // Negative: a line whose third segment has no "=" is malformed.
    @Test func lineWithoutEqualsIsSkipped() {
        let hashes = PairCompareLogic.parseStreamHashes("0,v,SHA256\(Self.sha("a"))")
        #expect(hashes.isEmpty)
    }

    // Positive: uppercase hex (and type letter) are normalized to lowercase.
    @Test func uppercaseDigestAndTypeNormalized() {
        let hashes = PairCompareLogic.parseStreamHashes("0,V,SHA256=\(Self.sha("A"))")
        #expect(hashes == [StreamHash(index: 0, type: "v", digest: Self.sha("a"))])
    }

    // Negative (2026-12-07; this test used to keep "ab=cd==" as a digest):
    // a digest is hex digits of its algorithm's length and nothing else.
    @Test func aDigestIsHexOfItsAlgorithmsLength() {
        let hex = Self.sha("a")
        func cut(_ dropped: Int, then tail: String) -> String { String(hex.dropLast(dropped)) + tail }
        let digests: [String] = [
            "ab=cd==", "ff00", cut(1, then: ""), hex + "a", cut(1, then: "g"),
            cut(1, then: "\u{FFFD}"), "\u{FFFD}" + String(hex.dropFirst()),
            // 64 BYTES and 62 characters; 64 characters and more bytes: neither is 64 hex digits.
            cut(3, then: "\u{FFFD}"), cut(3, then: "\u{FF11}"), cut(2, then: "é"), cut(1, then: "\u{FF11}"),
            hex + "=", "",
        ]
        for digest in digests {
            #expect(PairCompareLogic.parseStreamHashes("0,v,SHA256=\(digest)").isEmpty, "\(digest.debugDescription)")
        }
        // The length is the NAMED algorithm's: an MD5 is 32 digits, and 64 under its name is not one.
        #expect(PairCompareLogic.parseStreamHashes("0,v,MD5=\(String(hex.prefix(32)))").count == 1)
        #expect(PairCompareLogic.parseStreamHashes("0,v,MD5=\(hex)").isEmpty)
        #expect(PairCompareLogic.parseStreamHashes("0,v,SHA512=\(hex + hex)").count == 1)
        #expect(PairCompareLogic.parseStreamHashes("0,v,SHA512=\(hex)").isEmpty)
        // An algorithm whose length is not known here is not read at all.
        #expect(PairCompareLogic.parseStreamHashes("0,v,CRC32=0a1b2c3d").isEmpty)
        #expect(PairCompareLogic.parseStreamHashes("0,v,=\(hex)").isEmpty)
    }

    // Positive: surrounding whitespace on a line is tolerated.
    @Test func whitespacePaddedLineParses() {
        let hashes = PairCompareLogic.parseStreamHashes("  1 , a , SHA256=\(Self.sha("f"))  ")
        #expect(hashes == [StreamHash(index: 1, type: "a", digest: Self.sha("f"))])
    }

    /// FOUND 2026-12-07 while pinning this parser against the real tool:
    /// ffmpeg 9.1 (Lavf 63) writes streamhash "version 2" — `#` header lines,
    /// then `index, size, hash[, S=n, size, hash]` — not the `0,v,SHA256=…`
    /// this parser reads. The parser before today skipped what it could not
    /// read and KEPT a side-data line as a digest: type "12140" (the size),
    /// digest "1,       40, ce1e…" (the side data's count, size and hash) —
    /// two recordings with equal sizes and equal side data were "the same
    /// movie". Until the tier reads version 2 (an issue, not this fix), the
    /// whole answer is refused: "no stream hashes produced", never a guess.
    @Test("ffmpeg 9's streamhash format is refused whole — a side-data line is never taken for a digest")
    func ffmpegNineStreamHashFormatIsRefusedNotMisread() {
        let header = """
        #format: stream checksums
        #version: 2
        #hash: SHA256
        #software: Lavf63.16.100
        #tb 0: 1/10240
        #media_type 0: video
        #codec_id 0: mjpeg
        #stream#, size, hash

        """
        let plain = header + """
        0,       12140, 07be04d8796ccd52aba377ec7ee5dd190c4b9ed8fe9771f50319c798e61cdad2
        1,       96000, 3b89979af621083d7593d337f16a0c968b227c5140a7f55dd07f956d4d95d8dd
        """
        let withSideData = header + """
        0,       12140, 07be04d8796ccd52aba377ec7ee5dd190c4b9ed8fe9771f50319c798e61cdad2, S=1,       40, ce1e81b112719cc5d71d279dea52d00afe699a9d2ccadcc225411a97190e514b
        1,      176400, fd6f479534cdd14635e88dfedf25c3859c01062b645f2a85570f20451b4a95bc
        """
        #expect(PairCompareLogic.parseStreamHashes(plain).isEmpty)
        #expect(PairCompareLogic.parseStreamHashes(withSideData).isEmpty)
        #expect(!PairCompareLogic.streamContentMatches(PairCompareLogic.parseStreamHashes(withSideData),
                                                       PairCompareLogic.parseStreamHashes(withSideData)))
    }

    /// MEDIA / TRUTH, against whichever ffmpeg is installed: the tier reads
    /// its answer WHOLE (every stream, 64 hex digits each — then a rewrap
    /// matches and another recording does not) or refuses it whole. Never
    /// some of the streams, never a digest that is not one.
    @Test("real ffmpeg streamhash output is read whole or refused whole")
    func realStreamHashOutputIsReadWholeOrRefused() async throws {
        try #require(VerifyVideoTestMedia.toolsAvailable)
        let dir = try VerifyVideoTestMedia.makeScratchDir("streamhash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mov = try VerifyVideoTestMedia.generate(into: dir, name: "test_a.mov", videoCodec: "mjpeg", videoDuration: 1)
        let mkv = dir.appendingPathComponent("test_a.mkv").path
        try CleanupTestMedia.runFFmpeg(["-i", mov, "-map", "0", "-c", "copy"], output: mkv)
        let other = try VerifyVideoTestMedia.generate(into: dir, name: "test_b.mov", videoCodec: "mjpeg",
                                                      size: "160x120", videoDuration: 1)
        /// nil = refused whole ("no stream hashes produced").
        func hashes(_ path: String) async throws -> [StreamHash]? {
            do {
                return try await MediaPairComparator.streamHashes(ffmpegPath: ToolLocator.ffmpegPath, path: path,
                                                                  durationHint: 1, onFraction: { _ in })
            } catch PairCompareError.ffmpegFailed(_, let detail) {
                #expect(detail == "no stream hashes produced", "\(detail)")
                return nil
            }
        }
        let a = try await hashes(mov), rewrapped = try await hashes(mkv), b = try await hashes(other)
        for read in [a, rewrapped, b].compactMap({ $0 }) {
            #expect(read.map(\.type).sorted() == ["a", "v"], "\(read)")
            #expect(read.allSatisfy { PairCompareLogic.isHex($0.digest, digits: 64) && $0.digest == $0.digest.lowercased() })
        }
        #expect((a == nil) == (rewrapped == nil) && (a == nil) == (b == nil), "one ffmpeg, one format")
        if let a, let rewrapped, let b {
            #expect(PairCompareLogic.streamContentMatches(a, rewrapped))
            #expect(!PairCompareLogic.streamContentMatches(a, b))
        }
    }

    /// REVIEW RED R2 (2026-12-07, GH #547 round 2). The runner now returns
    /// text around a byte that is not UTF-8 (U+FFFD in place) where it used
    /// to return nil. Two ffmpeg answers with DIFFERENT bad bytes are then
    /// the same text; taken as digests they compared equal — "same content".
    @Test("REVIEW RED 12/07: two different undecodable answers are refused, never equal digests")
    func twoDifferentUndecodableAnswersAreNeverEqualDigests() async {
        // What the collector makes of `0,v,SHA256=<E9>` and `0,v,SHA256=<FF>`: the real pipe.
        let a = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "printf '0,v,SHA256=\\351\\n'"])
        let b = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "printf '0,v,SHA256=\\377\\n'"])
        #expect(a.exitCode == 0 && b.exitCode == 0)
        #expect(a.stdout == "0,v,SHA256=\u{FFFD}\n" && a.stdout == b.stdout, "different bytes, one text: the parser must refuse it")
        let hashesA = PairCompareLogic.parseStreamHashes(a.stdout ?? ""), hashesB = PairCompareLogic.parseStreamHashes(b.stdout ?? "")
        #expect(hashesA.isEmpty && hashesB.isEmpty, "a: \(hashesA)  b: \(hashesB)")
        #expect(!PairCompareLogic.streamContentMatches(hashesA, hashesB))
        // A full-length digest with one bad byte in it, the same in both files, with a sound stream that matches.
        let bad = String(Self.sha("a").dropLast()) + "\u{FFFD}"
        let output = "0,v,SHA256=\(bad)\n1,a,SHA256=\(Self.sha("c"))\n"
        #expect(!PairCompareLogic.streamContentMatches(PairCompareLogic.parseStreamHashes(output),
                                                       PairCompareLogic.parseStreamHashes(output)))

        // REVIEW RED (Codex #547 r3 #3): the bad byte in the TYPE field, the
        // digest well formed — `0,<E9>,SHA256=<64 a>` and `0,<FF>,…`.
        let digest = Self.sha("a")
        let ta = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "printf '0,\\351,SHA256=\(digest)\\n'"])
        let tb = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "printf '0,\\377,SHA256=\(digest)\\n'"])
        #expect(ta.exitCode == 0 && tb.exitCode == 0)
        #expect(ta.stdout == "0,\u{FFFD},SHA256=\(digest)\n" && ta.stdout == tb.stdout, "different bytes, one text")
        let typedA = PairCompareLogic.parseStreamHashes(ta.stdout ?? ""), typedB = PairCompareLogic.parseStreamHashes(tb.stdout ?? "")
        #expect(typedA.isEmpty && typedB.isEmpty, "a: \(typedA)  b: \(typedB)")
        #expect(!PairCompareLogic.streamContentMatches(typedA, typedB))
    }

    /// The stream type is one of the letters streamhash v1 writes (video,
    /// audio, data, subtitle, attachment); anything else refuses the answer.
    @Test("a stream type that is not v/a/d/s/t refuses the whole answer")
    func streamTypeVocabulary() {
        let good = "0,v,SHA256=\(Self.sha("a"))\n"
        for type in ["v", "a", "d", "s", "t", "V"] {
            #expect(PairCompareLogic.parseStreamHashes("1,\(type),SHA256=\(Self.sha("b"))\n" + good).count == 2, "\(type)")
        }
        for type in ["x", "video", "va", "\u{FFFD}", "é", "1", "?", "v\u{FFFD}"] {
            #expect(PairCompareLogic.parseStreamHashes("1,\(type),SHA256=\(Self.sha("b"))\n" + good).isEmpty, "\(type.debugDescription)")
        }
    }
}

// MARK: - Stream content matching

@Suite("PairCompareLogic.streamContentMatches")
struct StreamContentMatchesTests {

    typealias StreamHash = PairCompareLogic.StreamHash

    private func sh(_ index: Int, _ type: String, _ digest: String) -> StreamHash {
        StreamHash(index: index, type: type, digest: digest)
    }

    // Positive: identical stream sets match.
    @Test func identicalSetsMatch() {
        let a = [sh(0, "v", "aaa"), sh(1, "a", "bbb")]
        let b = [sh(0, "v", "aaa"), sh(1, "a", "bbb")]
        #expect(PairCompareLogic.streamContentMatches(a, b))
    }

    // Positive: a rewrap that reorders streams (audio before video, new
    // indexes) still matches — comparison is order-independent per type.
    @Test func reorderedStreamsStillMatch() {
        let a = [sh(0, "v", "aaa"), sh(1, "a", "bbb")]
        let b = [sh(0, "a", "bbb"), sh(1, "v", "aaa")]
        #expect(PairCompareLogic.streamContentMatches(a, b))
    }

    // Negative: same digests under DIFFERENT type letters must not match —
    // a video stream's bytes showing up as an audio stream is not "same".
    @Test func sameDigestsDifferentTypesDoNotMatch() {
        let a = [sh(0, "v", "aaa"), sh(1, "a", "bbb")]
        let b = [sh(0, "v", "bbb"), sh(1, "a", "aaa")]
        #expect(!PairCompareLogic.streamContentMatches(a, b))
    }

    // Negative: one differing digest means different media.
    @Test func differingDigestDoesNotMatch() {
        let a = [sh(0, "v", "aaa"), sh(1, "a", "bbb")]
        let b = [sh(0, "v", "aaa"), sh(1, "a", "ccc")]
        #expect(!PairCompareLogic.streamContentMatches(a, b))
    }

    // Negative (safety-critical): "we couldn't hash anything" must NEVER
    // read as "identical". Empty vs non-empty and empty vs empty.
    @Test func emptyInputsNeverMatch() {
        let a = [sh(0, "v", "aaa")]
        #expect(!PairCompareLogic.streamContentMatches([], a))
        #expect(!PairCompareLogic.streamContentMatches(a, []))
        #expect(!PairCompareLogic.streamContentMatches([], []))
    }

    // Negative: duplicate digests per type require matching multiplicity —
    // two identical audio streams on one side vs one on the other is a
    // real structural difference (multiset, not set, semantics).
    @Test func duplicateDigestMultiplicityMustMatch() {
        let twoAudio = [sh(0, "v", "vvv"), sh(1, "a", "ddd"), sh(2, "a", "ddd")]
        let oneAudio = [sh(0, "v", "vvv"), sh(1, "a", "ddd")]
        #expect(!PairCompareLogic.streamContentMatches(twoAudio, oneAudio))
        #expect(!PairCompareLogic.streamContentMatches(oneAudio, twoAudio))
    }

    // Positive companion to the above: equal multiplicity DOES match,
    // even with reordered indexes.
    @Test func equalDuplicateMultiplicityMatches() {
        let a = [sh(0, "v", "vvv"), sh(1, "a", "ddd"), sh(2, "a", "ddd")]
        let b = [sh(0, "a", "ddd"), sh(1, "a", "ddd"), sh(2, "v", "vvv")]
        #expect(PairCompareLogic.streamContentMatches(a, b))
    }
}

// MARK: - Verdict fold

@Suite("PairCompareLogic.verdict")
struct VerdictTests {

    // Table-driven over the tier truth table. `nil` = "tier didn't run"
    // (Tier 1 skipped on size mismatch; Tier 2 skipped after byte match).
    struct Case: CustomStringConvertible {
        let sizes: Bool
        let bytes: Bool?
        let streams: Bool?
        let expected: PairCompareVerdict
        var description: String {
            "sizes=\(sizes) bytes=\(String(describing: bytes)) "
            + "streams=\(String(describing: streams)) → \(expected.title)"
        }
    }

    static let table: [Case] = [
        // Byte-identical files: strongest claim, Tier 2 never runs.
        Case(sizes: true, bytes: true, streams: nil, expected: .exactDuplicates),
        // Same size, different bytes, but identical stream content → rewrap.
        Case(sizes: true, bytes: false, streams: true, expected: .sameContentDifferentContainer),
        // Different size (Tier 1 skipped) but stream content matches → rewrap.
        Case(sizes: false, bytes: nil, streams: true, expected: .sameContentDifferentContainer),
        // Different sizes, different streams → genuinely different.
        Case(sizes: false, bytes: nil, streams: false, expected: .differentMedia),
        // Same size coincidence, different bytes, different streams.
        Case(sizes: true, bytes: false, streams: false, expected: .differentMedia),
        // Nil stream evidence must NOT be promoted to a match.
        Case(sizes: true, bytes: false, streams: nil, expected: .differentMedia),
        Case(sizes: false, bytes: nil, streams: nil, expected: .differentMedia),
    ]

    @Test(arguments: table)
    func truthTable(_ c: Case) {
        let v = PairCompareLogic.verdict(sizesMatch: c.sizes,
                                         bytesMatch: c.bytes,
                                         streamsMatch: c.streams)
        #expect(v == c.expected, "\(c)")
    }

    // Negative guard: byte equality alone (without size equality) must not
    // claim exact duplicates — different-size files can't be byte-identical,
    // so this combination indicates a logic error upstream; the fold should
    // still not over-claim.
    @Test func bytesTrueWithoutSizesTrueIsNotExact() {
        let v = PairCompareLogic.verdict(sizesMatch: false,
                                         bytesMatch: true,
                                         streamsMatch: false)
        #expect(v != .exactDuplicates)
    }
}

// MARK: - Metadata diff

@Suite("PairCompareLogic.metadataDiff")
struct MetadataDiffTests {

    /// Two fully-populated records that should read as identical.
    private func makeRecord() -> VideoRecord {
        let r = VideoRecord()
        r.duration = "0:01:30"
        r.durationSeconds = 90
        r.videoCodec = "DV"
        r.audioCodec = "PCM"
        r.resolution = "720x480"
        r.frameRate = "29.97"
        r.totalBitrate = "28.8 Mb/s"
        r.dateCreated = "1995-06-30"
        r.container = "QuickTime"
        r.ext = "mov"
        r.size = "1.2 GB"
        r.sizeBytes = 1_288_490_189
        return r
    }

    private func row(_ rows: [PairCompareLogic.MetadataDiffRow],
                     _ label: String) -> PairCompareLogic.MetadataDiffRow? {
        rows.first { $0.label == label }
    }

    // Positive baseline: identical records → no row flagged.
    @Test func identicalRecordsHaveNoDifferingRows() {
        let rows = PairCompareLogic.metadataDiff(makeRecord(), makeRecord())
        #expect(!rows.isEmpty)
        for r in rows {
            #expect(!r.differs, "Row '\(r.label)' flagged on identical records")
        }
    }

    // Whitespace- or case-only differences are normalization noise, not
    // real metadata differences.
    @Test func whitespaceAndCaseOnlyDifferenceNotFlagged() {
        let a = makeRecord()
        let b = makeRecord()
        b.videoCodec = "  dv "
        b.audioCodec = "pcm"
        let rows = PairCompareLogic.metadataDiff(a, b)
        #expect(row(rows, "Picture codec")?.differs == false)
        #expect(row(rows, "Sound codec")?.differs == false)
    }

    // Negative (the trap the design comment calls out): rounded display
    // sizes can collide ("1.2 GB" both) while the byte counts differ.
    // The File size row must compare sizeBytes, not the display string.
    @Test func sameDisplaySizeDifferentBytesIsFlagged() {
        let a = makeRecord()
        let b = makeRecord()
        b.sizeBytes = a.sizeBytes + 1   // same "1.2 GB" string, different bytes
        let rows = PairCompareLogic.metadataDiff(a, b)
        #expect(row(rows, "File size")?.differs == true)
    }

    // Positive companion: identical sizeBytes with identical display → same.
    @Test func sameBytesNotFlagged() {
        let rows = PairCompareLogic.metadataDiff(makeRecord(), makeRecord())
        #expect(row(rows, "File size")?.differs == false)
    }

    // Empty-vs-value is a genuine difference (and renders as "—" vs value).
    @Test func emptyVersusValueIsFlagged() {
        let a = makeRecord()
        let b = makeRecord()
        a.duration = ""
        let rows = PairCompareLogic.metadataDiff(a, b)
        let lengthRow = row(rows, "Length")
        #expect(lengthRow?.differs == true)
        #expect(lengthRow?.valueA == "—")
        #expect(lengthRow?.valueB == "0:01:30")
    }

    // Empty-vs-empty is "we know nothing about either" — NOT a difference.
    @Test func emptyVersusEmptyNotFlagged() {
        let a = makeRecord()
        let b = makeRecord()
        a.frameRate = ""
        b.frameRate = ""
        let rows = PairCompareLogic.metadataDiff(a, b)
        let frRow = row(rows, "Frame rate")
        #expect(frRow?.differs == false)
        #expect(frRow?.valueA == "—")
        #expect(frRow?.valueB == "—")
    }

    // File type falls back to the uppercased extension when the container
    // string is empty — same logical container must not be flagged just
    // because one record predates container probing.
    @Test func fileTypeUsesExtensionFallback() {
        let a = makeRecord()
        let b = makeRecord()
        a.container = ""
        a.ext = "mxf"
        b.container = ""
        b.ext = "mxf"
        let rows = PairCompareLogic.metadataDiff(a, b)
        let ft = row(rows, "File type")
        #expect(ft?.differs == false)
        #expect(ft?.valueA == "MXF")
    }
}

// MARK: - File I/O helpers (tiny temp files, not media fixtures)

@Suite("MediaPairComparator file helpers")
struct MediaPairComparatorFileTests {

    // Canonical NIST SHA-256 test vectors.
    private static let sha256OfABC =
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private static let sha256OfEmpty =
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    /// Make a unique temp file with the given bytes; caller cleans up the
    /// returned directory via defer.
    private func makeTempFile(_ data: Data) throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pair-compare-test-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("blob.bin")
        try data.write(to: file)
        return (dir, file)
    }

    /// Thread-safe progress recorder; the hash callback is @Sendable.
    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [Int64] = []
        func record(_ v: Int64) {
            lock.lock(); defer { lock.unlock() }
            _values.append(v)
        }
        var values: [Int64] {
            lock.lock(); defer { lock.unlock() }
            return _values
        }
    }

    // MARK: fileSize

    @Test func fileSizeReturnsExactByteCount() async throws {
        let (dir, file) = try makeTempFile(Data(repeating: 0x41, count: 1234))
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = try await MediaPairComparator.fileSize(atPath: file.path)
        #expect(size == 1234)
    }

    @Test func fileSizeThrowsForMissingFile() async {
        await #expect(throws: PairCompareError.self) {
            _ = try await MediaPairComparator.fileSize(
                atPath: "/nonexistent/pair-compare-\(UUID().uuidString).bin")
        }
    }

    // MARK: sha256OfFile — digest correctness

    // "abc" hashed with chunkSize 2 exercises BOTH the known-vector check
    // and a file whose length (3) is not a multiple of the chunk size.
    @Test func sha256MatchesKnownVectorAcrossChunkBoundary() async throws {
        let (dir, file) = try makeTempFile(Data("abc".utf8))
        defer { try? FileManager.default.removeItem(at: dir) }
        let digest = try await MediaPairComparator.sha256OfFile(
            atPath: file.path,
            chunkSize: 2,                  // chunks of 2 + trailing 1 byte
            progressGranularity: 1,
            onBytesHashed: { _ in })
        #expect(digest == Self.sha256OfABC)
    }

    @Test func sha256OfEmptyFileMatchesKnownVector() async throws {
        let (dir, file) = try makeTempFile(Data())
        defer { try? FileManager.default.removeItem(at: dir) }
        let digest = try await MediaPairComparator.sha256OfFile(
            atPath: file.path,
            chunkSize: 1024,
            progressGranularity: 1,
            onBytesHashed: { _ in })
        #expect(digest == Self.sha256OfEmpty)
    }

    // Chunking must be an implementation detail: any chunk size yields the
    // same digest, including a non-divisor of the file length.
    @Test func sha256IsChunkSizeIndependent() async throws {
        // 1000 bytes of varied content; 1000 % 64 != 0, 1000 % 333 != 0.
        let data = Data((0..<1000).map { UInt8($0 % 251) })
        let (dir, file) = try makeTempFile(data)
        defer { try? FileManager.default.removeItem(at: dir) }

        var digests: Set<String> = []
        for chunkSize in [64, 333, 1000, 4096] {
            let d = try await MediaPairComparator.sha256OfFile(
                atPath: file.path,
                chunkSize: chunkSize,
                progressGranularity: .max,  // suppress mid-stream callbacks
                onBytesHashed: { _ in })
            digests.insert(d)
        }
        #expect(digests.count == 1,
                "Digest varied with chunk size: \(digests)")
    }

    // Negative: different content must produce a different digest (guards
    // against a hasher that ignores its input).
    @Test func sha256DiffersForDifferentContent() async throws {
        let (dirA, fileA) = try makeTempFile(Data("abc".utf8))
        defer { try? FileManager.default.removeItem(at: dirA) }
        let (dirB, fileB) = try makeTempFile(Data("abd".utf8))
        defer { try? FileManager.default.removeItem(at: dirB) }
        let dA = try await MediaPairComparator.sha256OfFile(
            atPath: fileA.path, chunkSize: 1024,
            progressGranularity: 1, onBytesHashed: { _ in })
        let dB = try await MediaPairComparator.sha256OfFile(
            atPath: fileB.path, chunkSize: 1024,
            progressGranularity: 1, onBytesHashed: { _ in })
        #expect(dA != dB)
    }

    @Test func sha256ThrowsForMissingFile() async {
        await #expect(throws: PairCompareError.self) {
            _ = try await MediaPairComparator.sha256OfFile(
                atPath: "/nonexistent/pair-compare-\(UUID().uuidString).bin",
                chunkSize: 1024,
                progressGranularity: 1,
                onBytesHashed: { _ in })
        }
    }

    // MARK: sha256OfFile — progress contract

    // Callbacks must be monotonically non-decreasing and the final call
    // must report the full byte count (the UI derives the bar from this).
    @Test func sha256ProgressIsMonotonicAndEndsAtTotal() async throws {
        let totalBytes = 1000
        let data = Data((0..<totalBytes).map { UInt8($0 % 256) })
        let (dir, file) = try makeTempFile(data)
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = ProgressRecorder()
        _ = try await MediaPairComparator.sha256OfFile(
            atPath: file.path,
            chunkSize: 64,               // many chunks
            progressGranularity: 128,    // callback roughly every 2 chunks
            onBytesHashed: { recorder.record($0) })

        let values = recorder.values
        #expect(!values.isEmpty, "Expected at least the final progress callback")
        #expect(values == values.sorted(),
                "Progress went backwards: \(values)")
        #expect(values.last == Int64(totalBytes),
                "Final progress \(String(describing: values.last)) != file size \(totalBytes)")
        // Mid-stream callbacks should exist with this granularity (1000/128).
        #expect(values.count > 1,
                "Expected mid-stream progress callbacks, got only \(values)")
    }

    // Even when granularity suppresses every mid-stream callback, the
    // final full-byte-count callback must still fire.
    @Test func sha256FinalCallbackFiresDespiteLargeGranularity() async throws {
        let (dir, file) = try makeTempFile(Data("abc".utf8))
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = ProgressRecorder()
        _ = try await MediaPairComparator.sha256OfFile(
            atPath: file.path,
            chunkSize: 1024,
            progressGranularity: .max,
            onBytesHashed: { recorder.record($0) })
        #expect(recorder.values == [3])
    }
}

// MARK: - Duration short-circuit (A/V pair pre-check, 2026-07-08)
//
// When BOTH cataloged durations are known-positive and more than five
// minutes apart, the comparator must skip every content tier and land
// on an honest .differentMedia verdict — the orphaned-MXF correlation
// flow feeds it audio/video pairs, and two recordings whose lengths
// differ by 5+ minutes cannot be the same content. FAIL OPEN: an
// unknown/zero/negative duration (ffprobe failure — Avid RGBA MXF,
// extensionless media) always gets the full compare; those are exactly
// the records that need content evidence.
//
// Probe technique ("machinery not invoked", by construction): the
// records point at DISTINCT paths that do not exist. Tier 0 — the very
// first disk touch — throws cantReadFile for a missing file, so a run
// that ends in lastError provably reached the content machinery, and a
// run that ends in a verdict with NO error provably never did.

@MainActor
@Suite("MediaPairComparator duration short-circuit")
struct DurationShortCircuitTests {

    private func record(name: String, duration: Double,
                        streamType: StreamType) -> VideoRecord {
        let r = VideoRecord()
        r.filename = name
        r.fullPath = "/nonexistent/duration-shortcircuit-\(UUID().uuidString)/\(name)"
        r.durationSeconds = duration
        r.streamTypeRaw = streamType.rawValue
        return r
    }

    /// Run one compare and hand back the comparator for inspection.
    private func runCompare(durationA: Double, durationB: Double,
                            typeA: StreamType = .videoOnly,
                            typeB: StreamType = .audioOnly) async -> MediaPairComparator {
        let comparator = MediaPairComparator()
        await comparator.run(
            recordA: record(name: "video.mxf", duration: durationA, streamType: typeA),
            recordB: record(name: "audio.mxf", duration: durationB, streamType: typeB))
        return comparator
    }

    // (a) 301 s apart → short-circuit: honest "different" verdict, no
    // error, no content tier ever ran (files don't exist — see header).
    @Test func over5MinutesApartShortCircuitsToDifferentMedia() async {
        let comparator = await runCompare(durationA: 60, durationB: 361)
        #expect(comparator.verdict == .differentMedia)
        #expect(comparator.lastError == nil,
                "Short-circuit must not surface as an error")
        #expect(!comparator.isRunning)
    }

    // (a2) truth in UI: the finished subtitle must carry the skip
    // reason, not the generic "content doesn't match" line — that line
    // implies the content tiers actually examined the files.
    @Test func shortCircuitSubtitleIsNotTheGenericContentLine() async {
        let comparator = await runCompare(durationA: 60, durationB: 361)
        #expect(comparator.finishedSubtitle != nil)
        #expect(comparator.finishedSubtitle != PairCompareVerdict.differentMedia.detail,
                "Subtitle must record the duration-mismatch reason, not claim a content comparison ran")
    }

    // (b) 299 s apart → inside the threshold, full compare proceeds
    // (probe: reaching Tier 0 on missing files errors, never verdicts).
    @Test func under5MinutesApartRunsFullCompare() async {
        let comparator = await runCompare(durationA: 60, durationB: 359)
        #expect(comparator.verdict == nil)
        #expect(comparator.lastError != nil)
    }

    // (b2) exactly AT the threshold → full compare. The skip requires
    // strictly greater-than; the boundary itself stays conservative.
    @Test func exactlyAtThresholdRunsFullCompare() async {
        let comparator = await runCompare(durationA: 60, durationB: 360)
        #expect(comparator.verdict == nil)
        #expect(comparator.lastError != nil)
    }

    // (c) FAIL OPEN: duration A unknown (0) — even with a huge delta,
    // the full compare must run. Zero-duration records are the ffprobe
    // failures that need content evidence most.
    @Test func unknownDurationFailsOpenToFullCompare() async {
        let comparator = await runCompare(durationA: 0, durationB: 7200)
        #expect(comparator.verdict == nil)
        #expect(comparator.lastError != nil)
    }

    // (c2) FAIL OPEN on corrupt metadata: a negative duration is
    // "unknown", not "very short".
    @Test func negativeDurationFailsOpenToFullCompare() async {
        let comparator = await runCompare(durationA: -5, durationB: 7200)
        #expect(comparator.verdict == nil)
        #expect(comparator.lastError != nil)
    }

    // (d) FAIL OPEN: both durations unknown → full compare.
    @Test func bothDurationsUnknownFailsOpenToFullCompare() async {
        let comparator = await runCompare(durationA: 0, durationB: 0)
        #expect(comparator.verdict == nil)
        #expect(comparator.lastError != nil)
    }

    // The published reason: a short-circuit records WHICH durations
    // clashed (the banner and subtitle render from this), and the
    // subtitle is the mismatch summary verbatim.
    @Test func shortCircuitPublishesTheDurationMismatchReason() async {
        let comparator = await runCompare(durationA: 60, durationB: 361)
        let mismatch = comparator.durationMismatch
        #expect(mismatch == PairCompareLogic.DurationMismatch(durationA: 60,
                                                              durationB: 361))
        #expect(comparator.finishedSubtitle == mismatch?.summary)
    }

    // Negative: a full compare must NOT leave a stale mismatch reason
    // behind (it is reset per run and only set on the skip path).
    @Test func fullCompareLeavesNoDurationMismatch() async {
        let comparator = await runCompare(durationA: 60, durationB: 359)
        #expect(comparator.durationMismatch == nil)
    }
}

// MARK: - Duration short-circuit — pure decision logic

@Suite("PairCompareLogic.shouldSkipForDurationMismatch")
struct ShouldSkipForDurationMismatchTests {

    private func skip(_ a: Double, _ b: Double) -> Bool {
        PairCompareLogic.shouldSkipForDurationMismatch(durationA: a, durationB: b)
    }

    // The threshold is a named constant and is the agreed 5 minutes.
    @Test func thresholdIsFiveMinutes() {
        #expect(PairCompareLogic.durationShortCircuitThreshold == 300)
    }

    // Positive: strictly past the threshold skips, either order.
    @Test func pastThresholdSkips() {
        #expect(skip(60, 361))
        #expect(skip(361, 60))          // symmetric
        #expect(skip(10, 7200))         // way past
        #expect(skip(60, 360.5))        // barely past
    }

    // Boundary: exactly AT the threshold does NOT skip (strict >).
    @Test func exactlyAtThresholdDoesNotSkip() {
        #expect(!skip(60, 360))
        #expect(!skip(360, 60))
    }

    // Negative: inside the threshold never skips.
    @Test func insideThresholdDoesNotSkip() {
        #expect(!skip(60, 359))
        #expect(!skip(90, 90))
    }

    // FAIL OPEN (safety-critical): unknown / zero / negative /
    // non-finite durations never skip, no matter how big the delta —
    // ffprobe-failed records are the ones that need the content tiers.
    @Test func unknownDurationsFailOpen() {
        #expect(!skip(0, 7200))
        #expect(!skip(7200, 0))
        #expect(!skip(0, 0))
        #expect(!skip(-5, 7200))
        #expect(!skip(Double.nan, 7200))
        #expect(!skip(Double.infinity, 60))
    }

    // The custom threshold parameter honors the same strict-> contract
    // (used nowhere in production yet, but pins the seam for tuning).
    @Test func customThresholdIsRespected() {
        #expect(PairCompareLogic.shouldSkipForDurationMismatch(
            durationA: 0, durationB: 11, threshold: 10) == false)  // fail open still wins
        #expect(PairCompareLogic.shouldSkipForDurationMismatch(
            durationA: 1, durationB: 12, threshold: 10))
        #expect(!PairCompareLogic.shouldSkipForDurationMismatch(
            durationA: 1, durationB: 11, threshold: 10))
    }

    // Summary formatting: h:mm:ss on all three numbers, truthful "skipped"
    // wording (the UI shows this string verbatim).
    @Test func mismatchSummaryIsTruthfulAndFormatted() {
        let m = PairCompareLogic.DurationMismatch(durationA: 130, durationB: 3830)
        #expect(m.delta == 3700)
        #expect(m.summary.contains("1:01:40"))   // delta
        #expect(m.summary.contains("0:02:10"))   // A
        #expect(m.summary.contains("1:03:50"))   // B
        #expect(m.summary.contains("skipped"))
    }
}
