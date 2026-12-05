import Testing
import Foundation
import os
@testable import VideoScan

// MARK: - CombineNeverOverwritesTests
//
// Regression net for the 2026-09-22 audit finding: processCombinePair
// checked "does <video>_combined.mov exist?", then staged inputs (can take
// minutes), then ffmpeg wrote DIRECTLY to that final name with `-y`, and
// the failure / verify-failure paths called removeItem on the final name.
// Two pairs whose videos share a base name (different source folders, one
// output folder) — or anything else that created the name in the gap —
// could be overwritten or deleted.
//
// The contract pinned here:
//   • ffmpeg writes a unique partial beside the destination;
//   • success + verify → publish with RENAME_EXCL; name taken → "name 2.mov";
//   • failure / verify failure / cancel remove ONLY our own partial;
//   • the catalog record carries the name actually published.
//
// Fixtures are synthetic (ffmpeg lavfi), `test_` prefixed, in a per-test
// temp dir. Media matrix: mov/ProRes video + wav/PCM audio, and an Avid-
// style pair (OP1a MPEG-2 video-only MXF + OP-Atom PCM audio-only MXF).
//
// Isolation (2026-09-25): every model is built by `makeModel()`, which turns
// the Combine gate's memory auto-pause OFF. The gate otherwise reads the
// HOST's free RAM against a 4 GB floor; the GitHub runner (~7 GB, 2.2 GB
// free) auto-paused the first pair forever and every CI run timed out here.
// The per-test time limit makes any future stall a loud failure, not a
// 20-minute step timeout (PauseGate now honors cancellation, so the limit's
// cancel actually ends a stuck test — see PauseGateCancellationTests).

@Suite(.serialized, .timeLimit(.minutes(2))) @MainActor
struct CombineNeverOverwritesTests {

    enum Kind: String, CaseIterable, Sendable, CustomStringConvertible {
        case movProRes
        case mxfPair
        var description: String { rawValue }
    }

    struct Pair {
        let video: VideoRecordSnapshot
        let audio: VideoRecordSnapshot
    }

    // MARK: - Fixture helpers

    /// A model whose Combine gate ignores host memory pressure (see header).
    static func makeModel() async -> VideoScanModel {
        let model = VideoScanModel()
        await model.combinePauseGate.setAutoPause(false)
        return model
    }

    static func makeDir(_ purpose: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_combine_never_overwrites_\(purpose)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func ffmpeg(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ToolLocator.ffmpegPath)
        proc.arguments = ["-hide_banner", "-loglevel", "error", "-y"] + args
        proc.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        proc.standardError = err
        try proc.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "test_combine", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "ffmpeg failed: \((String(bytes: errData, encoding: .utf8) ?? "<non-UTF-8 stderr>"))"
            ])
        }
    }

    static func record(path: URL, streamType: StreamType, videoCodec: String = "",
                       audioCodec: String = "", seconds: Double, group: UUID?) -> VideoRecord {
        let r = VideoRecord()
        r.filename = path.lastPathComponent
        r.fullPath = path.path
        r.directory = path.deletingLastPathComponent().path
        r.ext = path.pathExtension.lowercased()
        r.streamTypeRaw = streamType.rawValue
        r.videoCodec = videoCodec
        r.audioCodec = audioCodec
        r.durationSeconds = seconds
        r.pairGroupID = group
        return r
    }

    /// A video-only + audio-only pair named `<stem>.<ext>` in `dir`.
    /// `seconds` differs between pairs so each output can be traced to its
    /// source by duration alone.
    static func makePair(_ kind: Kind, in dir: URL, stem: String, seconds: Int,
                         group: UUID = UUID()) throws -> Pair {
        let videoURL: URL
        let audioURL: URL
        let videoCodec: String
        switch kind {
        case .movProRes:
            videoURL = dir.appendingPathComponent("\(stem).mov")
            audioURL = dir.appendingPathComponent("\(stem)_audio.wav")
            videoCodec = "prores"
            try ffmpeg(["-f", "lavfi", "-i", "testsrc=duration=\(seconds):size=320x240:rate=25",
                        "-an", "-c:v", "prores_ks", "-profile:v", "0", videoURL.path])
            try ffmpeg(["-f", "lavfi", "-i", "sine=duration=\(seconds):sample_rate=48000",
                        "-c:a", "pcm_s16le", audioURL.path])
        case .mxfPair:
            videoURL = dir.appendingPathComponent("\(stem).mxf")
            audioURL = dir.appendingPathComponent("\(stem)_A1.mxf")
            videoCodec = "mpeg2video"   // not MOV-stream-copy-safe → ProRes re-encode path
            try ffmpeg(["-f", "lavfi", "-i", "testsrc=duration=\(seconds):size=720x576:rate=25",
                        "-an", "-c:v", "mpeg2video", "-pix_fmt", "yuv422p", "-b:v", "5M", videoURL.path])
            try ffmpeg(["-f", "lavfi", "-i", "sine=duration=\(seconds):sample_rate=48000",
                        "-ac", "1", "-c:a", "pcm_s16le", "-f", "mxf_opatom", audioURL.path])
        }
        let v = record(path: videoURL, streamType: .videoOnly, videoCodec: videoCodec,
                       seconds: Double(seconds), group: group)
        let a = record(path: audioURL, streamType: .audioOnly, audioCodec: "pcm_s16le",
                       seconds: Double(seconds), group: group)
        return Pair(video: v.snapshot(), audio: a.snapshot())
    }

    /// Register a dashboard row and hand back its ticket, as the batch does
    /// at enqueue: the row's id plus the pair's work inputs (the expected
    /// duration verify compares against, and the technique).
    static func addJob(_ model: VideoScanModel, pair: Pair, outputFolder: URL,
                       expectedDuration: Double) -> CombineJobTicket {
        let idx = model.dashboard.combineJobs.count
        let base = URL(fileURLWithPath: pair.video.fullPath).deletingPathExtension().lastPathComponent
        model.dashboard.combineTotal += 1
        model.dashboard.combineJobs.append(CombineJobStatus(
            videoFilename: pair.video.filename,
            audioFilename: pair.audio.filename,
            outputFilename: "\(base)_combined.mov",
            outputPath: outputFolder.appendingPathComponent("\(base)_combined.mov").path,
            videoSizeBytes: 0, audioSizeBytes: 0,
            totalDurationSeconds: expectedDuration,
            videoOnline: true, audioOnline: true,
            technique: .streamCopy
        ))
        return model.dashboard.combineJobs[idx].ticket
    }

    static func run(_ model: VideoScanModel, _ pair: Pair, into out: URL,
                    expectedDuration: Double? = nil) async -> Bool {
        let job = addJob(model, pair: pair, outputFolder: out,
                         expectedDuration: expectedDuration ?? pair.video.durationSeconds)
        // Same per-batch index combineAllPairsInternal builds.
        let index = VideoScanModel.combineOutputIndex(records: model.records, outputFolder: out)
        return await model.processCombinePair(
            video: pair.video, audio: pair.audio, outputFolder: out,
            tempBase: FileManager.default.temporaryDirectory, hasRAMDisk: false,
            job: job,
            priorOutputPath: pair.video.pairGroupID.flatMap { index.byGroup[$0] },
            existingOutputOwners: index.ownerByPath
        )
    }

    static func probeDuration(_ url: URL) -> Double? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ToolLocator.ffprobePath)
        proc.arguments = ["-v", "error", "-show_entries", "format=duration",
                          "-of", "default=nw=1:nk=1", url.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(Double.init)
    }

    static func names(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    static func partials(in dir: URL) -> [String] {
        names(in: dir).filter { $0.contains("vs-partial") }
    }

    static let sentinel = Data("test_sentinel — a file that was here first; Combine must never touch it\n".utf8)

    static var toolsPresent: Bool {
        FileManager.default.isExecutableFile(atPath: ToolLocator.ffmpegPath)
            && FileManager.default.isExecutableFile(atPath: ToolLocator.ffprobePath)
    }

    // MARK: - Same base name, one output folder

    /// mov/ProRes + wav: stream-copy mux, no encoder needed — runs everywhere.
    @Test(arguments: [Kind.movProRes])
    func sameBaseName_twoPairs_oneFolder_bothOutputsKept(_ kind: Kind) async throws {
        try await Self.sameBaseNameBody(kind)
    }

    /// Avid MXF pair: MPEG-2 video is not MOV-stream-copy-safe, so Combine
    /// auto-switches to `.reencodeProRes` = `prores_videotoolbox`. The GitHub
    /// runner is a virtual M1 with no ProRes encoder (CI run 36192353105:
    /// okA == false in 0.8 s, while this same run's encoder probe skipped
    /// every other prores_videotoolbox test). Gated on the project's shared
    /// capability check: skips ONLY when the encoder is missing AND
    /// GITHUB_ACTIONS=true; on a real Mac it always runs, and
    /// CleanupTests' "sensor: off GitHub-hosted runners, prores_videotoolbox
    /// encodes" fails if the encoder ever goes missing there.
    @Test(.enabled(if: CleanupTestMedia.runsHardwareProResTests,
                   CleanupTestMedia.hardwareProResSkipReason))
    func sameBaseName_twoPairs_oneFolder_bothOutputsKept_mxfPair() async throws {
        try await Self.sameBaseNameBody(.mxfPair)
    }

    static func sameBaseNameBody(_ kind: Kind) async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("same_base_\(kind)")
        defer { try? FileManager.default.removeItem(at: root) }
        let srcA = root.appendingPathComponent("srcA"), srcB = root.appendingPathComponent("srcB")
        let out = root.appendingPathComponent("out")
        for d in [srcA, srcB, out] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

        let pairA = try Self.makePair(kind, in: srcA, stem: "test_clip", seconds: 2)
        let pairB = try Self.makePair(kind, in: srcB, stem: "test_clip", seconds: 4)

        let model = await Self.makeModel()
        let okA = await Self.run(model, pairA, into: out)
        let okB = await Self.run(model, pairB, into: out)
        #expect(okA && okB)

        let first = out.appendingPathComponent("test_clip_combined.mov")
        let second = out.appendingPathComponent("test_clip_combined 2.mov")
        let d1 = Self.probeDuration(first)
        let d2 = Self.probeDuration(second)
        #expect(d1.map { abs($0 - 2) < 0.5 } == true, "first output should be pair A's (2s); got \(String(describing: d1)) — \(Self.names(in: out))")
        #expect(d2.map { abs($0 - 4) < 0.5 } == true, "second output should be pair B's (4s) beside it; got \(String(describing: d2)) — \(Self.names(in: out))")
        #expect(Self.partials(in: out).isEmpty, "partials left behind: \(Self.partials(in: out))")
        #expect(model.dashboard.combineSucceeded == 2)

        // The catalog carries the names actually published.
        let paths = Set(model.records.filter { $0.combinedFromPairID != nil }.map(\.fullPath))
        #expect(paths == [first.path, second.path], "catalog paths: \(paths)")
        // …and the dashboard job reports them too.
        let jobPaths = Set(model.dashboard.combineJobs.map(\.outputPath))
        #expect(jobPaths == [first.path, second.path], "job paths: \(jobPaths)")
    }

    @Test func sameBaseName_concurrentPairs_neverShareANameOrPartial() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let srcA = root.appendingPathComponent("srcA"), srcB = root.appendingPathComponent("srcB")
        let out = root.appendingPathComponent("out")
        for d in [srcA, srcB, out] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

        let pairA = try Self.makePair(.movProRes, in: srcA, stem: "test_clip", seconds: 2)
        let pairB = try Self.makePair(.movProRes, in: srcB, stem: "test_clip", seconds: 4)

        let model = await Self.makeModel()
        let jobA = Self.addJob(model, pair: pairA, outputFolder: out, expectedDuration: 2)
        let jobB = Self.addJob(model, pair: pairB, outputFolder: out, expectedDuration: 4)
        let tmp = FileManager.default.temporaryDirectory
        async let okA = model.processCombinePair(video: pairA.video, audio: pairA.audio, outputFolder: out,
                                                 tempBase: tmp, hasRAMDisk: false, job: jobA)
        async let okB = model.processCombinePair(video: pairB.video, audio: pairB.audio, outputFolder: out,
                                                 tempBase: tmp, hasRAMDisk: false, job: jobB)
        let results = await [okA, okB]
        #expect(results == [true, true])

        let outs = Self.names(in: out)
        #expect(outs == ["test_clip_combined 2.mov", "test_clip_combined.mov"], "outputs: \(outs)")
        let durations = outs.compactMap { Self.probeDuration(out.appendingPathComponent($0)) }
            .map { $0.rounded() }.sorted()
        #expect(durations == [2, 4], "each pair's output must survive intact: \(durations)")
    }

    // MARK: - A file already at (or appearing at) the final name

    /// Unknown provenance (legacy record, no record, nil pair group):
    /// assume it is this pair's — skip BEFORE any work, touch nothing.
    @Test func preExistingFinal_unattributed_isSkipped_andUntouched() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("pre_existing_unattributed")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)
        let final = out.appendingPathComponent("test_clip_combined.mov")
        try Self.sentinel.write(to: final)

        let model = await Self.makeModel()
        let muxStarted = OSAllocatedUnfairLock(initialState: false)
        let ok = await CombineTestSeams.$beforeMux.withValue({ _, _ in muxStarted.withLock { $0 = true } }) {
            await Self.run(model, pair, into: out)
        }
        #expect(ok)
        #expect(!muxStarted.withLock { $0 }, "skip must happen before staging/ffmpeg")
        #expect(model.dashboard.combineSkipped == 1)
        #expect(try Data(contentsOf: final) == Self.sentinel, "pre-existing file was modified")
        #expect(Self.names(in: out) == ["test_clip_combined.mov"])
        try await Task.sleep(nanoseconds: 400_000_000)   // console flushes every 0.15 s
        #expect(model.dashboard.consoleLines.contains { $0.contains("already exists; not re-made") })
    }

    /// The catalog PROVES the file at the name came from a different pair
    /// → make this pair's output and publish it beside ("… 2.mov").
    @Test func preExistingFinal_provenOtherPair_isUntouched_andOutputPublishedBeside() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("pre_existing_other_pair")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)
        let final = out.appendingPathComponent("test_clip_combined.mov")
        try Self.sentinel.write(to: final)

        let model = await Self.makeModel()
        let other = VideoRecord()
        other.filename = final.lastPathComponent
        other.fullPath = final.path
        other.directory = out.path
        other.combinedFromPairID = UUID()          // a DIFFERENT pair
        model.records = [other]

        let ok = await Self.run(model, pair, into: out)
        #expect(ok)
        #expect(try Data(contentsOf: final) == Self.sentinel, "pre-existing file was modified")
        let beside = out.appendingPathComponent("test_clip_combined 2.mov")
        #expect(Self.probeDuration(beside).map { abs($0 - 2) < 0.5 } == true,
                "new output should be published beside: \(Self.names(in: out))")
        #expect(model.records.last?.fullPath == beside.path)
        #expect(Self.partials(in: out).isEmpty)
    }

    @Test func ffmpegFailure_leavesFileAtFinalName_untouched() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("ffmpeg_fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let good = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)
        // Audio half is not media at all → ffmpeg exits non-zero.
        let badAudio = root.appendingPathComponent("test_clip_bad.wav")
        try Data("not audio".utf8).write(to: badAudio)
        let pair = Pair(video: good.video,
                        audio: Self.record(path: badAudio, streamType: .audioOnly, audioCodec: "pcm_s16le",
                                           seconds: 2, group: good.video.pairGroupID).snapshot())
        let final = out.appendingPathComponent("test_clip_combined.mov")

        let model = await Self.makeModel()
        // Something else lands at the final name AFTER the pre-check —
        // exactly the audit's window (e.g. a same-named pair publishing).
        let sentinel = Self.sentinel
        let ok = await CombineTestSeams.$beforeMux.withValue({ destination, _ in
            try? sentinel.write(to: destination)
        }) {
            await Self.run(model, pair, into: out)
        }
        #expect(!ok)
        #expect((try? Data(contentsOf: final)) == Self.sentinel, "failure path deleted/overwrote a file it did not create")
        #expect(Self.partials(in: out).isEmpty, "partial left behind: \(Self.partials(in: out))")
        #expect(Self.names(in: out) == ["test_clip_combined.mov"])
    }

    @Test func verifyFailure_removesOnlyThePartial() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("verify_fail")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)
        let final = out.appendingPathComponent("test_clip_combined.mov")

        let model = await Self.makeModel()
        let sentinel = Self.sentinel
        // Expected 100 s vs a 2 s mux → CombineVerifier reports a duration mismatch.
        let ok = await CombineTestSeams.$beforeMux.withValue({ destination, _ in
            try? sentinel.write(to: destination)
        }) {
            await Self.run(model, pair, into: out, expectedDuration: 100)
        }
        #expect(!ok)
        #expect(model.dashboard.combineFailed == 1)
        #expect((try? Data(contentsOf: final)) == Self.sentinel, "verify-failure path deleted/overwrote a file it did not create")
        #expect(Self.names(in: out) == ["test_clip_combined.mov"], "only the sentinel may remain: \(Self.names(in: out))")
        #expect(!model.records.contains { $0.combinedFromPairID != nil }, "an unverified output must not be catalogued")
    }

    /// Review round 2 of GH #373 (2026-12-04). A pair's WORK INPUTS (expected
    /// duration, technique) were read back from its display row. When the row
    /// has left the list — a new batch's resetForCombine while an appended
    /// batch, which Stop All does not cancel, still runs — the duration read
    /// back was 0, CombineVerifier takes 0 as "no expectation" and skips the
    /// duration comparison, and the output was published, logged "Verified"
    /// and catalogued on a weaker proof. Control: verifyFailure_removesOnlyThePartial
    /// (same fixture, row present).
    @Test func aPairWhoseRowWasReplacedStillVerifiesAgainstItsExpectedDuration() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("rowless_verify")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)

        let model = await Self.makeModel()
        // Enqueued expecting 100 s; the mux will be 2 s, so verify must refuse it.
        let job = Self.addJob(model, pair: pair, outputFolder: out, expectedDuration: 100)
        // A new batch starts before this pair runs: its row is gone.
        model.dashboard.resetForCombine(total: 1)

        let ok = await model.processCombinePair(
            video: pair.video, audio: pair.audio, outputFolder: out,
            tempBase: FileManager.default.temporaryDirectory, hasRAMDisk: false, job: job)

        #expect(!ok, "the expected duration came from a row that is gone, so verify ran without it")
        #expect(Self.names(in: out).isEmpty, "an output that failed its duration check must not be published: \(Self.names(in: out))")
        #expect(!model.records.contains { $0.combinedFromPairID != nil }, "nor catalogued")
        #expect(Self.partials(in: out).isEmpty, "partial left behind: \(Self.partials(in: out))")
    }

    /// The other work input: a pair enqueued for re-encode whose row is gone
    /// must still be re-encoded, never silently stream-copied. The ticket
    /// carries what was asked; the row is not consulted.
    @Test func aTicketCarriesTheWorkInputsAsEnqueued() {
        var row = CombineJobStatus(
            videoFilename: "v.mxf", audioFilename: "a.mxf", outputFilename: "o.mov", outputPath: "/tmp/o.mov",
            videoSizeBytes: 1, audioSizeBytes: 1, totalDurationSeconds: 61.5,
            videoOnline: true, audioOnline: true, technique: .reencodeProRes)
        let ticket = row.ticket
        #expect(ticket == CombineJobTicket(id: row.id, expectedDurationSeconds: 61.5, technique: .reencodeProRes))
        // The row may change (or leave) afterwards; the ticket is a value.
        row.technique = .streamCopy
        #expect(ticket.technique == .reencodeProRes)
        #expect(ticket.expectedDurationSeconds == 61.5)
    }

    // MARK: - Re-run after Stop

    @Test func rerun_pairAlreadyCombinedHere_isSkipped_notDuplicated() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("rerun")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)

        let model = await Self.makeModel()
        #expect(await Self.run(model, pair, into: out))
        let prior = VideoScanModel.priorCombinedOutputs(records: model.records, outputFolder: out)
        let priorPath = try #require(pair.video.pairGroupID.flatMap { prior[$0] })

        let job = Self.addJob(model, pair: pair, outputFolder: out, expectedDuration: 2)
        let ok = await model.processCombinePair(
            video: pair.video, audio: pair.audio, outputFolder: out,
            tempBase: FileManager.default.temporaryDirectory, hasRAMDisk: false,
            job: job, priorOutputPath: priorPath)
        #expect(ok)
        #expect(model.dashboard.combineSkipped == 1)
        #expect(Self.names(in: out) == ["test_clip_combined.mov"])
    }

    /// QA red test (2026-09-22): legacy combined records carry no
    /// combinedFromPairID, and UMID-substitute videos have nil pairGroupID.
    /// A re-run must not re-mux them into " 2.mov" copies.
    @Test(arguments: [false, true])
    func rerun_legacyOrUngroupedOutput_isNotRecombined(_ legacyRecord: Bool) async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("rerun_dup_\(legacyRecord)")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let p = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)
        let pair = legacyRecord ? p : Pair(video: Self.record(path: URL(fileURLWithPath: p.video.fullPath), streamType: .videoOnly, videoCodec: "prores", seconds: 2, group: nil).snapshot(), audio: p.audio)
        let model = await Self.makeModel()
        #expect(await Self.run(model, pair, into: out))
        if legacyRecord { model.records.last?.combinedFromPairID = nil }
        let prior = VideoScanModel.priorCombinedOutputs(records: model.records, outputFolder: out)
        let job = Self.addJob(model, pair: pair, outputFolder: out, expectedDuration: 2)
        _ = await model.processCombinePair(video: pair.video, audio: pair.audio, outputFolder: out, tempBase: FileManager.default.temporaryDirectory, hasRAMDisk: false, job: job, priorOutputPath: pair.video.pairGroupID.flatMap { prior[$0] })
        #expect(Self.names(in: out) == ["test_clip_combined.mov"], "re-run duplicated: \(Self.names(in: out))")
    }

    // MARK: - Publish failure keeps the verified output

    /// RENAME_EXCL fails with a hard error (not EEXIST/ENOTSUP) for the
    /// final names: the verified output must NOT be deleted — it is moved
    /// to `.vs-kept.` (off the sweep pattern) and its path reported.
    @Test func publishError_keepsVerifiedOutput_neverDeletesIt() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("publish_error")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)

        let model = await Self.makeModel()
        let failFinals: @Sendable (String, String) -> Int32 = { src, dst in
            if dst.contains(".vs-kept.") {
                return renamex_np(src, dst, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
            return EIO
        }
        let ok = await ExclusivePublish.$renameExclSyscall.withValue(failFinals) {
            await Self.run(model, pair, into: out)
        }
        #expect(!ok)
        let names = Self.names(in: out)
        let kept = names.filter { $0.contains(".vs-kept.") }
        #expect(kept.count == 1, "verified output must be kept: \(names)")
        if let k = kept.first {
            #expect(Self.probeDuration(out.appendingPathComponent(k)).map { abs($0 - 2) < 0.5 } == true)
        }
        #expect(Self.partials(in: out).isEmpty)
        try await Task.sleep(nanoseconds: 400_000_000)   // console flushes every 0.15 s
        #expect(model.dashboard.consoleLines.contains { $0.contains("finished but not published") && $0.contains("output kept at") })
    }

    // MARK: - Cancel

    @Test func cancelDuringMux_leavesNoPartial_andPublishesNothing() async throws {
        try #require(Self.toolsPresent, "ffmpeg/ffprobe not found")
        let root = try Self.makeDir("cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pair = try Self.makePair(.movProRes, in: root, stem: "test_clip", seconds: 2)

        let model = await Self.makeModel()
        let task = Task { @MainActor in
            await CombineTestSeams.$beforeMux.withValue({ _, writeTarget in
                // A half-written output exists, then the user presses Stop.
                try? Data("half-written".utf8).write(to: writeTarget)
                withUnsafeCurrentTask { $0?.cancel() }
            }) {
                await Self.run(model, pair, into: out)
            }
        }
        let ok = await task.value
        #expect(!ok)
        #expect(Self.names(in: out).isEmpty, "cancel must leave nothing behind: \(Self.names(in: out))")
    }
}
