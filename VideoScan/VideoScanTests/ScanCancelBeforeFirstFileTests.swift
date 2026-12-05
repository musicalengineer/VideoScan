// ScanCancelBeforeFirstFileTests.swift
// REGRESSION GH #524: a scan stopped before it found any file was finalized as
// an EMPTY scan, not a cancelled one. finalizeSingleTargetScan tested
// `discoveredCount == 0` before `Task.isCancelled`, so Stop during discovery:
//   * marked the target `.complete` and stamped `lastScannedDate` — a scan
//     that walked nothing shown as done today;
//   * deleted the target's scan checkpoint ("the walk ran to completion");
//   * told the Update Catalog sheet "No media files were found".
// It never pruned (empty discovery never prunes), so no record was lost; the
// status, the date and the checkpoint were the false facts.
//
// Red/green:
//   stopBeforeTheFirstFileIsStoppedNeverComplete — RED before the fix
//     (status .complete, lastScannedDate set), GREEN after.
//   stopBeforeAnyFileKeepsTheCheckpoint — RED before the fix (checkpoint
//     deleted, status .complete), GREEN after.
//   anEmptyTreeScannedToTheEndIsStillComplete — green both sides (the fix
//     must not turn an honest empty scan into a stopped one).

import Testing
import Foundation
@testable import VideoScan

@MainActor
@Suite("Scan cancelled before its first file — stopped, never complete (GH #524)", .serialized, .scratchCleanup)
struct ScanCancelBeforeFirstFileTests {

    private static func model() -> VideoScanModel {
        let m = VideoScanModel()
        m.scanOptions.skipChecksums = true
        m.scanOptions.skipSmallFiles = false
        m.scanTargets.removeAll()
        return m
    }

    /// Stop during discovery. The scan task is created by startTarget and
    /// cancelled before it first runs (this test holds the main actor until
    /// the await), so the walk yields nothing: discovered == 0 AND cancelled —
    /// deterministic, no sleeps.
    @Test("Stop before the first file: the target is stopped, with no scan date")
    func stopBeforeTheFirstFileIsStoppedNeverComplete() async throws {
        let dir = try TestScratch.unique("vs_cancel0_")
        for i in 0..<8 {
            try Data(repeating: 0xAB, count: 4096).write(to: dir.appendingPathComponent("clip\(i).mov"))
        }
        defer { ScanCheckpointStorage.delete(for: dir.path) }
        let model = Self.model()
        let seed = VideoRecord()
        seed.fullPath = dir.appendingPathComponent("clip0.mov").path
        seed.filename = "clip0.mov"
        seed.streamTypeRaw = StreamType.videoAndAudio.rawValue
        model.records = [seed]

        let target = CatalogScanTarget(searchPath: dir.path)
        model.scanTargets = [target]
        model.startTarget(target)
        let task = try #require(target.scanTask, "startTarget must have launched the scan (is ffprobe installed?)")
        model.stopTarget(target)
        _ = await task.value

        #expect(target.filesFound == 0, "fixture sanity: the walk was cancelled before its first file (found \(target.filesFound))")
        #expect(target.status == .stopped,
                "a scan stopped before it found a file did not complete — got \(target.status)")
        #expect(target.lastScannedDate == nil,
                "nothing was walked, so there is no scan date to show (got \(String(describing: target.lastScannedDate)))")
        #expect(model.records.count == 1 && model.records.first === seed, "the catalog is untouched")
        #expect(model.pendingPreservedFields.isEmpty, "the cancelled branch discards its preserved-fields snapshot")
    }

    /// The checkpoint half. A resume whose checkpointed files all sit inside an
    /// editor render cache has nothing left to probe (GH #383 drops them), so
    /// it reaches finalize with discovered == 0 while the checkpoint is still
    /// on disk. Stopped → the checkpoint must survive, like every other cancel.
    @Test("Stop with nothing discovered: the checkpoint on disk is kept")
    func stopBeforeAnyFileKeepsTheCheckpoint() async throws {
        let dir = try TestScratch.unique("vs_cancel0cp_")
        let cache = dir.appendingPathComponent("Render Files", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        var paths: [String] = []
        for i in 0..<3 {
            let p = cache.appendingPathComponent("render\(i).mov")
            try Data(repeating: 0xAB, count: 4096).write(to: p)
            paths.append(p.path)
        }
        try #require(CatalogScopePolicy.partitionEditorCachePaths(paths).kept.isEmpty,
                     "fixture sanity: every checkpointed path is inside an editor cache directory")
        ScanCheckpointStorage.save(ScanCheckpoint(
            volumePath: dir.path, startedAt: Date(), discoveredPaths: paths,
            totalDiscovered: paths.count, skipChecksums: true))
        defer { ScanCheckpointStorage.delete(for: dir.path) }

        let model = Self.model()
        let target = CatalogScanTarget(searchPath: dir.path)
        model.scanTargets = [target]
        model.resumeTarget(target)
        let task = try #require(target.scanTask, "resumeTarget must have launched the scan")
        model.stopTarget(target)
        _ = await task.value

        #expect(ScanCheckpointStorage.load(for: dir.path) != nil,
                "a stopped scan commits nothing, so its checkpoint must survive — it was deleted")
        #expect(target.status == .stopped, "got \(target.status)")
        #expect(target.lastScannedDate == nil)
    }

    /// The other side: an empty tree walked to the end is an honest empty
    /// scan — complete, dated, checkpoint consumed. Unchanged by the fix.
    @Test("an empty tree scanned to the end is still complete")
    func anEmptyTreeScannedToTheEndIsStillComplete() async throws {
        let dir = try TestScratch.unique("vs_empty0_")
        let model = Self.model()
        let target = CatalogScanTarget(searchPath: dir.path)
        model.scanTargets = [target]
        model.startTarget(target)
        await ScanTaskAwait.value(of: target)

        #expect(target.status == .complete, "got \(target.status)")
        #expect(target.lastScannedDate != nil)
        #expect(!ScanCheckpointStorage.exists(for: dir.path))
    }
}
