// ScanCancelledProbeTruthTests.swift
// REGRESSION GH #435 — two false facts in the Realtime Catalog Scan and its
// discovery audit (truth rule: a tile counts only what really happened).
//
// (1) A probe the Stop interrupted was counted as a failure. The stop cancels
//     the probe's timeout race, so the clock "won" at once and the probe came
//     back as "Timed out — File probe exceeded 300s" (or as an ffprobe failure
//     when the stop's SIGTERM killed ffprobe): Failed tile +1, Errors card +1,
//     for a file nothing ever judged. In the drain the cancelled sentinel of an
//     extensionless file was also audited "ffprobe could not identify".
//     (A probe cancelled BEFORE its permit never reached the tiles — pinned
//     below, green both sides; the audit line was its only false fact.)
// (2) An extensionless file that vanished between the walk and its probe was
//     audited as probeRejected ("unidentified by ffprobe"); ffprobe never
//     opened it. It is "gone before the probe" — for files with no known
//     extension only; the Gone tile counts every vanished file (GH #548).
// Review 12/04: R1 — an unreadable extensionless file ffprobe never opened was
//     still "ffprobe could not identify" (notAccessibleExtensionlessIsNot…,
//     RED before the guard on ffprobeRan). R3 — the gone class is named and
//     worded for its scope (no known extension), and the general "audit ==
//     Gone tile" claim is a known issue until #548
//     (goneAuditEqualsGoneTileWithAKnownExtension).
//
// Red/green (each red seen against the pre-fix code):
//   aProbeTheStopInterruptedIsNeverAFailure — RED: scanErrors 1, Failed tile
//     1, verdict "Timed out"; GREEN: 0 / 0 / "Cancelled".
//   aCancelledProbeIsNeverAuditedAsAnFFprobeRejection — RED: probeRejected 1.
//   vanishedExtensionlessFilesAreAuditedAsGoneNotAsFFprobeRejections — RED:
//     probeRejected 3 for 3 files ffprobe never opened; GREEN: 0, gone 3,
//     equal to the Gone tile.
//   aProbeCancelledBeforeItsPermitCountsOnNoTile — green both sides (pin).
// (Seen red with the assertions that compile against the old code; the
// assertions on the new `probeCancelled` flag and `goneBeforeProbeNoKnownExtension` audit
// class were added with the fix, as were the rule, drain-row and scale tests.)

import Testing
import Foundation
@testable import VideoScan
import VideoScanCore

@MainActor
@Suite("Scan truth: a stopped probe is not a failure, a vanished file is not an ffprobe rejection (GH #435)",
       .serialized, .scratchCleanup, .timeLimit(.minutes(2)))
struct ScanCancelledProbeTruthTests {

    private let failed = StreamType.ffprobeFailed.rawValue

    private static func model() -> VideoScanModel {
        let m = VideoScanModel()
        m.scanOptions.skipChecksums = true
        m.scanOptions.skipSmallFiles = false
        m.scanTargets.removeAll()
        return m
    }

    /// A stand-in ffprobe that says it started (touches `marker`) and then
    /// sleeps; `exec` so the stop's SIGTERM reaches the sleeper itself.
    private static func makeSleepingFFprobe(in dir: URL, marker: URL) throws -> URL {
        let script = dir.appendingPathComponent("fake-ffprobe-sleeps")
        let body = "#!/bin/sh\n/usr/bin/touch '\(marker.path)'\nexec /bin/sleep 60\n"
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// The run's quiet "NOT CATALOGED" lines go to a log of the test's own
    /// (the model's sink seam) — the process-wide appLog is never written.
    private static func makeLog() throws -> PersistentLog {
        let log = PersistentLog(name: "catalog", directory: try TestScratch.unique("vs_cancelprobe_log_"))
        log.start(append: false)
        return log
    }

    /// Body lines with the "[HH:mm:ss] " stamp stripped (two header lines dropped).
    private static func bodyLines(_ log: PersistentLog) throws -> [String] {
        try String(contentsOf: log.url, encoding: .utf8)
            .split(separator: "\n").dropFirst(2)
            .map { line -> String in
                guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return String(line) }
                return String(line[line.index(close, offsetBy: 2)...])
            }
    }

    // MARK: (1) the tiles

    /// The real pipeline: probeAndRecord(useTimeout: true) with ffprobe
    /// running, then Stop. Deterministic: the cancel is sent only after the
    /// stand-in ffprobe has written its marker.
    @Test("a probe the Stop interrupted is not Failed, not an Error, not 'Timed out'")
    func aProbeTheStopInterruptedIsNeverAFailure() async throws {
        let dir = try TestScratch.unique("vs_cancelprobe_")
        let marker = dir.appendingPathComponent("ffprobe-started")
        let media = dir.appendingPathComponent("clip.mov")
        try Data(repeating: 0x42, count: 4096).write(to: media)
        // Outside the settle window, or the file is skipped as still being written.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: media.path)

        let model = Self.model()
        model.ffprobePath = try Self.makeSleepingFFprobe(in: dir, marker: marker).path
        let ds = model.dashboard
        ds.resetForScan()
        let gen = ds.scanGeneration
        ds.beginVolumeWalk(volumeRoot: dir.path, volumeName: "stopped", generation: gen)
        ds.recordFileDiscovered(volumeRoot: dir.path, generation: gen)

        let task = Task { @MainActor in
            await model.probeAndRecord(
                url: media, volName: "stopped", root: dir.path, rootIsNetwork: false, ramMountPoint: nil,
                skipHashing: true, useTimeout: true, echoFilename: false, scanGeneration: gen)
        }
        for _ in 0..<1_500 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(FileManager.default.fileExists(atPath: marker.path), "fixture: the stand-in ffprobe never started")
        task.cancel()                                   // Stop
        let outcome = await task.value
        ds.flushScanProgress()

        #expect(outcome.probe.isPlayable == "Cancelled",
                "the stop interrupted this probe; nothing timed out and nothing was judged — got \"\(outcome.probe.isPlayable)\" (\(outcome.notes))")
        #expect(outcome.probeCancelled && outcome.fullPath == media.path)
        #expect(outcome.ffprobeRan, "the stand-in ffprobe did start: the runner's evidence survives on the sentinel")
        #expect(ds.scanCompletedInternal == 0, "never judged, never completed")
        #expect(ds.scanErrors == 0, "a stopped probe is not an error — Errors card says \(ds.scanErrors)")
        #expect((ds.liveStreamCounts[failed] ?? 0) == 0, "a stopped probe is not Failed — tiles \(ds.liveStreamCounts)")
        #expect((ds.volumeProgress.first { $0.rootPath == dir.path }?.errors ?? 0) == 0)
        #expect(ds.liveStreamCounts.values.reduce(0, +) == ds.scanCompleted, "tiles add up to the files completed")
    }

    /// The path the issue names. A probe cancelled before its permit returns
    /// the sentinel without passing the tiles' door — true before the fix too.
    @Test("a probe cancelled before its permit counts on no tile (pin)")
    func aProbeCancelledBeforeItsPermitCountsOnNoTile() async throws {
        let model = Self.model()
        let ds = model.dashboard
        ds.resetForScan()
        let gen = ds.scanGeneration
        let root = "/Volumes/NeverMounted-\(UUID().uuidString)"
        ds.beginVolumeWalk(volumeRoot: root, volumeName: "X", generation: gen)
        ds.recordFileDiscovered(volumeRoot: root, generation: gen)
        let target = CatalogScanTarget(searchPath: root)
        let sem = AsyncSemaphore(limit: 1)
        let completions = ProbeChildCompletionCounter()

        // Created and cancelled before it first runs (the test holds the main actor).
        let task = Task {
            await model.runProbeChild(
                url: URL(fileURLWithPath: root + "/clip.mov"), target: target, sem: sem, completions: completions,
                volName: "X", root: root, rootIsNetwork: false, ramMountPoint: nil, skipHashing: true,
                catalogedPaths: [], scanGeneration: gen)
        }
        task.cancel()
        let outcome = await task.value
        ds.flushScanProgress()

        #expect(outcome.probe.isPlayable == "Cancelled" && outcome.probeCancelled)
        #expect(outcome.fullPath == root + "/clip.mov")
        #expect(ds.scanErrors == 0 && ds.scanCacheMisses == 0)
        #expect(ds.liveStreamCounts.isEmpty, "tiles \(ds.liveStreamCounts)")
        #expect(ds.scanCompletedInternal == 0, "never judged, never completed")
    }

    // MARK: (1) the drain

    @Test("a cancelled probe is never audited as 'ffprobe could not identify'")
    func aCancelledProbeIsNeverAuditedAsAnFFprobeRejection() async throws {
        let model = Self.model()
        let collector = DiscoveryAuditCollector(scanRoot: "/Volumes/X", volumeName: "X")
        let log = try Self.makeLog()
        let batcher = GatedOutcomeLogBatcher(sink: log)
        // Extensionless: the shape the junk gate drops and audits.
        let outcome = model.cancelledProbeOutcome(url: URL(fileURLWithPath: "/Volumes/X/Avid MediaFiles/A001C003"))
        model.recordGatedOutcome(outcome, audit: collector, gatedLog: batcher)
        await batcher.finish()

        let audit = collector.finish(cataloged: 0)
        #expect(audit.probeRejected == 0 && audit.probeRejectedPaths.isEmpty,
                "ffprobe never ran on a cancelled probe — the audit says it rejected \(audit.probeRejected)")
        #expect(audit.sniffRejected == 0 && audit.stillBeingWritten == 0)
        let lines = try Self.bodyLines(log)
        #expect(lines.count == 1, "every gated outcome still leaves its one quiet line (got \(lines))")
        #expect(lines.allSatisfy { !$0.contains("ffprobe could not identify") }, "got \(lines)")
        #expect(lines.first == "NOT CATALOGED — the scan was stopped before this file was probed: /Volumes/X/Avid MediaFiles/A001C003")
        #expect(audit.goneBeforeProbeNoKnownExtension == 0, "stopped is not gone either")
    }

    /// The drain: a cancelled probe of a KNOWN extension used to pass the junk
    /// gate (the extension vouches) and become a "Cancelled / ffprobe failed"
    /// record with a console FAILED line. Never a row, never FAILED.
    @Test("the drain builds no row and prints no FAILED line for a cancelled probe")
    func theDrainBuildsNoRowForACancelledProbe() async throws {
        let model = Self.model()
        let log = try Self.makeLog()
        let collector = DiscoveryAuditCollector(scanRoot: "/Volumes/X", volumeName: "X")
        let ctx = VideoScanModel.ProbeDrainContext(
            target: CatalogScanTarget(searchPath: "/Volumes/X"), volName: "X", keepalive: nil, audit: collector,
            knownMediaExtensions: ["mov"], abortAfter: 50, gatedLog: GatedOutcomeLogBatcher(sink: log))
        var state = VideoScanModel.ProbeDrainState()
        let cancelled = model.cancelledProbeOutcome(url: URL(fileURLWithPath: "/Volumes/X/clip.mov"), interrupted: true)
        let abort = await model.handleProbeOutcome(cancelled, totalFiles: 1, ctx: ctx, state: &state)
        await ctx.gatedLog.finish()

        #expect(!abort)
        #expect(state.targetRecords.isEmpty, "a file nothing judged is never a row")
        #expect(state.consecutiveNotAccessible == 0, "a stop is not a step toward the unmount abort")
        #expect(VideoScanModel.probeFailureLine(outcome: cancelled, notFound: false, catalogGated: false) == nil,
                "nothing failed: no console FAILED line")
        #expect(try Self.bodyLines(log) == ["NOT CATALOGED — the scan was stopped before this file was probed: /Volumes/X/clip.mov"])
        #expect(collector.finish(cataloged: 0).probeRejected == 0)
    }

    // MARK: (1) the rule

    @Test("stopLeftUnjudged: only a failure the stop could have caused, only when the scan was stopped")
    func theRule() {
        func unjudged(cancelled: Bool, type: String, sniff: Bool = false, writing: Bool = false,
                      gone: Bool = false, unreadable: Bool = false) -> Bool {
            ScanTileTally.stopLeftUnjudged(scanCancelled: cancelled, streamTypeRaw: type, sniffRejected: sniff,
                                           stillBeingWritten: writing, fileNotFound: gone, notAccessible: unreadable)
        }
        // The two shapes a stop produces: the ended timeout race and the SIGTERMed ffprobe.
        #expect(unjudged(cancelled: true, type: failed))
        // Not stopped: a failure is a failure (Failed tile, Errors card — unchanged).
        #expect(!unjudged(cancelled: false, type: failed))
        // Stopped, but the verdict has its own evidence: it stands.
        #expect(!unjudged(cancelled: true, type: StreamType.videoAndAudio.rawValue), "a probe that finished")
        #expect(!unjudged(cancelled: true, type: failed, gone: true), "stat(2) says gone")
        #expect(!unjudged(cancelled: true, type: failed, unreadable: true), "stat(2) says unreadable")
        #expect(!unjudged(cancelled: true, type: failed, sniff: true), "the sniff read the header")
        #expect(!unjudged(cancelled: true, type: failed, writing: true), "the size or mtime moved")
    }

    // MARK: (1b) a file ffprobe was never asked about (review R1)

    /// Review 12/04 R1: an extensionless file stat(2) refused (EACCES/EIO)
    /// BEFORE ffprobe — ffprobeRan false, "ffprobe skipped" — still fell into
    /// recordGatedOutcome's final else and was audited "ffprobe could not
    /// identify". Said only of a file ffprobe was asked.
    @Test("an unreadable extensionless file ffprobe never opened is not 'unidentified by ffprobe'")
    func notAccessibleExtensionlessIsNotAnFFprobeRejection() async throws {
        let model = Self.model()
        let collector = DiscoveryAuditCollector(scanRoot: "/Volumes/X", volumeName: "X")
        let log = try Self.makeLog()
        let batcher = GatedOutcomeLogBatcher(sink: log)
        let outcome = VideoScanModel.notAccessibleOutcome(
            url: URL(fileURLWithPath: "/Volumes/X/Avid MediaFiles/A001C003"),
            errno: EACCES, ffprobeRan: false, when: "ffprobe skipped")
        try #require(!outcome.ffprobeRan)
        model.recordGatedOutcome(outcome, audit: collector, gatedLog: batcher)
        await batcher.finish()

        let audit = collector.finish(cataloged: 0)
        #expect(audit.probeRejected == 0,
                "ffprobe never ran on this file — the audit says ffprobe could not identify \(audit.probeRejected): \(audit.probeRejectedPaths)")
        let lines = try Self.bodyLines(log)
        #expect(lines.count == 1 && lines.allSatisfy { !$0.contains("ffprobe could not identify") }, "log said: \(lines)")
        #expect(lines.first == "NOT CATALOGED — extension can't vouch for it and it could not be probed (Not accessible; ffprobe never ran): /Volumes/X/Avid MediaFiles/A001C003")
        #expect(audit.notProbedNoKnownExtension == 1
                && audit.notProbedNoKnownExtensionPaths == ["/Volumes/X/Avid MediaFiles/A001C003 — Not accessible"])
        #expect(audit.goneBeforeProbeNoKnownExtension == 0, "unreadable is not gone")
        let block = VideoScanModel.discoveryAuditLines(audit, volName: "X", sidecarPath: nil)
        #expect(block.contains { $0.contains("1 file(s) with no or an unrecognized extension could not be probed") }, "got \(block)")
        #expect(block.allSatisfy { !$0.contains("unidentified by ffprobe") }, "got \(block)")
    }

    /// The other side of the guard: a file ffprobe WAS asked about and could
    /// not identify is still exactly that (unchanged).
    @Test("a file ffprobe ran on and could not identify is still an ffprobe rejection")
    func aFileFFprobeRanOnIsStillAnFFprobeRejection() async throws {
        let model = Self.model()
        let collector = DiscoveryAuditCollector(scanRoot: "/Volumes/X", volumeName: "X")
        let log = try Self.makeLog()
        let batcher = GatedOutcomeLogBatcher(sink: log)
        var outcome = ProbeOutcome()
        outcome.fullPath = "/Volumes/X/t1-v"
        outcome.probe.streamTypeRaw = failed
        outcome.probe.isPlayable = "No"
        outcome.ffprobeRan = true
        model.recordGatedOutcome(outcome, audit: collector, gatedLog: batcher)
        await batcher.finish()
        let audit = collector.finish(cataloged: 0)
        #expect(audit.probeRejected == 1 && audit.probeRejectedPaths == ["/Volumes/X/t1-v"])
        #expect(audit.notProbedNoKnownExtension == 0)
        #expect(try Self.bodyLines(log) == ["NOT CATALOGED — extension can't vouch for it and ffprobe could not identify as media: /Volumes/X/t1-v"])
    }

    // MARK: (2) a vanished extensionless file

    /// Through the real pipeline: a checkpoint of three extensionless paths
    /// that are gone (below the unmount-abort threshold, so the scan ends
    /// complete and publishes its audit).
    @Test("vanished extensionless files are audited as gone, never as ffprobe rejections")
    func vanishedExtensionlessFilesAreAuditedAsGoneNotAsFFprobeRejections() async throws {
        let dir = try TestScratch.unique("vs_gonegated_")
        let paths = (0..<3).map { dir.appendingPathComponent("A001C00\($0)").path }
        ScanCheckpointStorage.save(ScanCheckpoint(
            volumePath: dir.path, startedAt: Date(), discoveredPaths: paths,
            totalDiscovered: paths.count, skipChecksums: true))
        defer { ScanCheckpointStorage.delete(for: dir.path) }

        let model = Self.model()
        let log = try Self.makeLog()
        model.probeGroupGatedLogSink = log
        let target = CatalogScanTarget(searchPath: dir.path)
        model.scanTargets = [target]
        model.resumeTarget(target)
        await ScanTaskAwait.value(of: target)

        let audit = try #require(model.lastDiscoveryAudit, "a completed scan publishes its discovery audit")
        #expect(audit.probeRejected == 0 && audit.probeRejectedPaths.isEmpty,
                "ffprobe never opened a file that was gone — the audit says it could not identify \(audit.probeRejected): \(audit.probeRejectedPaths)")
        #expect(model.records.isEmpty, "a vanished extensionless file is never a row")
        #expect(audit.goneBeforeProbeNoKnownExtension == 3 && Set(audit.goneBeforeProbeNoKnownExtensionPaths) == Set(paths),
                "gone \(audit.goneBeforeProbeNoKnownExtension): \(audit.goneBeforeProbeNoKnownExtensionPaths)")
        // Truth, WITHIN THIS FIXTURE'S LIMIT: every vanished file here has no
        // extension, so the audit class and the Gone tile count the same three
        // files. That is not true in general — the audit class counts only
        // files with no known extension, the tile counts every vanished file
        // (see goneAuditEqualsGoneTileWithAKnownExtension, GH #548).
        let ds = model.dashboard
        ds.flushScanProgress()
        #expect(ds.liveStreamCounts[ScanTileTally.goneKey] == audit.goneBeforeProbeNoKnownExtension, "tiles \(ds.liveStreamCounts)")
        #expect(ds.scanErrors == 0 && ds.scanCacheMisses == 0)
        let lines = try Self.bodyLines(log)
        #expect(lines.filter { $0.hasPrefix("NOT CATALOGED — extension can't vouch for it and it was gone before it could be probed (ffprobe never ran): ") }.count == 3,
                "got \(lines)")
        let block = VideoScanModel.discoveryAuditLines(audit, volName: "X", sidecarPath: nil)
        #expect(block.contains("  3 file(s) with no or an unrecognized extension were gone before they could be probed — not cataloged; the next scan looks again"),
                "got \(block)")
        #expect(block.allSatisfy { !$0.contains("unidentified by ffprobe") }, "nothing was rejected by ffprobe: \(block)")
        #expect(target.status == .complete)
    }

    /// KNOWN ISSUE GH #548 (review 12/04 R3; not fixed on this branch — it is
    /// data-risk work with its own Codex-reviewed branch). A vanished file
    /// with a KNOWN extension passes the junk gate: it becomes a "File not
    /// found" row and is not in the audit's gone class, so the Gone tile says
    /// 3 and the audit says 2. Recorded as a known issue so this test turns
    /// red ("known issue was not recorded") the day #548 lands — promote the
    /// two expectations to plain assertions then.
    @Test("KNOWN ISSUE #548: the audit's gone count vs the Gone tile when a known-extension file vanished too")
    func goneAuditEqualsGoneTileWithAKnownExtension() async throws {
        var dir = try TestScratch.unique("vs_gonemixed_")
        if let canonical = try dir.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath {
            dir = URL(fileURLWithPath: canonical, isDirectory: true)
        }
        let paths = [dir.appendingPathComponent("A001C001").path,
                     dir.appendingPathComponent("A001C002").path,
                     dir.appendingPathComponent("clip.mov").path]          // none on disk
        ScanCheckpointStorage.save(ScanCheckpoint(
            volumePath: dir.path, startedAt: Date(), discoveredPaths: paths,
            totalDiscovered: paths.count, skipChecksums: true))
        defer { ScanCheckpointStorage.delete(for: dir.path) }

        let model = Self.model()
        model.probeGroupGatedLogSink = try Self.makeLog()
        let target = CatalogScanTarget(searchPath: dir.path)
        model.scanTargets = [target]
        model.resumeTarget(target)
        await ScanTaskAwait.value(of: target)

        let audit = try #require(model.lastDiscoveryAudit)
        let ds = model.dashboard
        ds.flushScanProgress()
        let goneTile = ds.liveStreamCounts[ScanTileTally.goneKey] ?? 0
        try #require(goneTile == 3, "fixture: three files vanished (tile says \(goneTile))")
        // What the audit class does promise today: its own scope, exactly.
        #expect(audit.goneBeforeProbeNoKnownExtension == 2, "the two extensionless files")
        #expect(audit.probeRejected == 0)
        withKnownIssue("GH #548: a vanished known-extension file becomes a row and is outside the audit's gone class") {
            #expect(audit.goneBeforeProbeNoKnownExtension == goneTile,
                    "Gone tile \(goneTile) vs audit gone-before-probe \(audit.goneBeforeProbeNoKnownExtension)")
            #expect(model.records.isEmpty,
                    "a file that was gone before its probe became a row: \(model.records.map { "\($0.filename) [\($0.isPlayable)]" })")
        }
    }

    /// Scale + bounded memory: the new class counts exactly and its path list
    /// is capped like the other eight (5,000 paths; the count stays exact).
    @Test("100k vanished files: exact count, capped path list, inside the budget")
    func goneBeforeProbeAtScale() {
        let collector = DiscoveryAuditCollector(scanRoot: "/Volumes/X", volumeName: "X")
        let start = SuspendingClock.now
        for i in 0..<100_000 { collector.goneBeforeProbeNoKnownExtension(path: "/Volumes/X/Avid MediaFiles/blob\(i)") }
        let elapsed = start.duration(to: .now)
        let audit = collector.finish(cataloged: 0)
        #expect(audit.goneBeforeProbeNoKnownExtension == 100_000)
        #expect(audit.goneBeforeProbeNoKnownExtensionPaths.count == DiscoveryAuditCollector.maxRecordedPaths)
        #expect(audit.pathListsTruncated)
        #expect(audit.probeRejected == 0)
        #expect(elapsed < .seconds(5), "100k audit entries took \(elapsed) (budget 5 s)")
    }
}
