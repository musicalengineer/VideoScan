import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

// MARK: - GH #478: a rescan never gives Rick's date to a DIFFERENT file at the same path
//
// RescanPreservedFields is keyed by PATH. Before the fix it carried
// `userDate` / `userDateConfidence` onto whatever the fresh probe found
// there — so a re-export under the same name, or another tape captured to the
// same filename, inherited the old footage's hand-entered date: Reviewed
// "date set", the Confirmed-date filter, and Promote filing it under the old
// footage's year. Identity is the bytes (rule 6), not the path.
//
// The rule now: when the rescan's evidence says the bytes are not the same
// (the size differs, or both sides carry a partialMD5 and they differ — the
// same evidence the archive-fixity guard uses) Rick's date is NOT carried.
// The earlier record keeps it: instead of being purged it stays in the
// catalog's history as `replacedAtPath` (the B2.4 shape placeRecord uses),
// date intact, and the scan's summary says so in one line. No evidence of a
// difference (same size, a partialMD5 missing on either side) carries as
// before. Everything else in the preserved set is unchanged by this fix
// (notes, tags, analyzer stamps: Rick's ruling, see the issue).
//
// Dimensions:
//   logic      different size / different partialMD5 → dropped, history row
//              kept; same bytes / no evidence → carried; a record with no
//              date → no history row; the partial merge as well
//   isolation  a date typed on the OLD record while the scan ran (the live
//              re-read) still does not reach the different file
//   scale      100k re-seen paths, half replaced, inside the debug budget,
//              one summary line
//   writer     through catalog.sqlite: commit, relaunch — the history row and
//              its date are stored, the fresh row has none
//   media      not applicable — no file is decoded (sizes and fingerprints
//              are the probe's values)

@MainActor
@Suite("GH #478 — a rescan carries Rick's date only onto the same bytes", .serialized)
struct RescanIdentityDateCarryTests {

    private static func makeRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_rescan_identity_\(label)_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func record(path: String, size: Int64, md5: String = "") -> VideoRecord {
        let r = VideoRecord()
        r.filename = (path as NSString).lastPathComponent
        r.fullPath = path
        r.directory = (path as NSString).deletingLastPathComponent
        r.sizeBytes = size
        r.partialMD5 = md5
        return r
    }

    private static func dated(_ r: VideoRecord) -> VideoRecord {
        r.userDate = "1984-07"
        r.userDateConfidence = UserDateConfidence.known.rawValue
        r.userNotes = "Grandpa at the lake"
        return r
    }

    /// Snapshot → fresh probe → apply → complete merge, as ScanExecution runs it.
    private static func rescan(_ model: VideoScanModel, root: URL, fresh: [VideoRecord],
                               complete: Bool = true) async {
        let target = model.scanTargets[0]
        model.applyPreservedFieldsAfterRescan(of: target, onto: fresh)
        await model.commitScanResults(root: root.path, volName: "Test", targetRecords: fresh,
                                      scanWasComplete: complete)
    }

    private static func console(_ model: VideoScanModel) async -> String {
        try? await Task.sleep(nanoseconds: 400_000_000)   // the console flush debounce
        return model.dashboard.consoleLines.joined(separator: "\n")
    }

    // MARK: Logic

    @Test("RED before #478: another file at the same path (different size) does not get the old file's date; the old record keeps it as history")
    func differentSizeDropsTheDateAndKeepsTheOldRow() async throws {
        let root = try Self.makeRoot("size"); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test_tape01.mov").path
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        let old = Self.dated(Self.record(path: path, size: 1_000, md5: "aaaa"))
        model.records = [old]
        model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])
        let fresh = Self.record(path: path, size: 2_000, md5: "bbbb")
        await Self.rescan(model, root: root, fresh: [fresh])

        #expect(fresh.userDate == nil, "the different file took the old footage's date: \(fresh.userDate ?? "")")
        #expect(fresh.userDateConfidence == nil)
        #expect(!pfRecordHasConfirmedDate(fresh), "TRUTH: Reviewed would say 'date set'")
        let kept = try #require(model.records.first { $0.id == old.id }, "the old record was purged with its date")
        #expect(kept.userDate == "1984-07" && kept.userDateConfidence == UserDateConfidence.known.rawValue)
        #expect(kept.removal?.reason == .replacedAtPath, "kept as history, not live")
        #expect(model.records.filter { $0.fullPath == path && $0.removal == nil }.map(\.id) == [fresh.id],
                "one live row at the path: the fresh one")
        let said = await Self.console(model)
        #expect(said.contains("1 hand-entered date(s) not carried"), "console: \(said)")
        #expect(said.contains("test_tape01.mov"))
    }

    @Test("RED before #478: same size but a different partialMD5 is a different file")
    func differentFingerprintDropsTheDate() async throws {
        let root = try Self.makeRoot("md5"); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test_tape02.mov").path
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        let old = Self.dated(Self.record(path: path, size: 1_000, md5: "aaaa"))
        model.records = [old]
        model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])
        let fresh = Self.record(path: path, size: 1_000, md5: "cccc")
        await Self.rescan(model, root: root, fresh: [fresh])
        #expect(fresh.userDate == nil)
        #expect(model.records.first { $0.id == old.id }?.userDate == "1984-07")
    }

    @Test("control: the same bytes, or no evidence either way, carry the date as before and keep no history row",
          arguments: [("aaaa", "aaaa"), ("", "aaaa"), ("aaaa", ""), ("", "")])
    func sameOrUnknownCarries(_ md5s: (String, String)) async throws {
        let root = try Self.makeRoot("same"); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test_tape03.mov").path
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        let old = Self.dated(Self.record(path: path, size: 1_000, md5: md5s.0))
        model.records = [old]
        model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])
        let fresh = Self.record(path: path, size: 1_000, md5: md5s.1)
        await Self.rescan(model, root: root, fresh: [fresh])
        #expect(fresh.userDate == "1984-07" && fresh.userDateConfidence == UserDateConfidence.known.rawValue)
        #expect(!model.records.contains { $0.id == old.id }, "the same file: the old id is replaced, as before")
        #expect(!(await Self.console(model)).contains("hand-entered date(s) not carried"))
    }

    @Test("a different file over a record with NO date keeps no history row (nothing to keep); its other curation still carries")
    func noDateNoHistory() async throws {
        let root = try Self.makeRoot("nodate"); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test_tape04.mov").path
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        let old = Self.record(path: path, size: 1_000)
        old.userNotes = "no date on this one"
        model.records = [old]
        model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])
        let fresh = Self.record(path: path, size: 2_000)
        await Self.rescan(model, root: root, fresh: [fresh])
        #expect(fresh.userNotes == "no date on this one", "unchanged by #478: notes still carry")
        #expect(!model.records.contains { $0.id == old.id })
    }

    @Test("the partial (aborted) merge keeps the old record as history too")
    func partialMerge() async throws {
        let root = try Self.makeRoot("partial"); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test_tape05.mov").path
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        let old = Self.dated(Self.record(path: path, size: 1_000))
        model.records = [old]
        model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])
        let fresh = Self.record(path: path, size: 3_000)
        await Self.rescan(model, root: root, fresh: [fresh], complete: false)
        #expect(fresh.userDate == nil)
        #expect(model.records.first { $0.id == old.id }?.removal?.reason == .replacedAtPath)
    }

    // MARK: Isolation — the live re-read

    @Test("a date typed on the OLD record while the scan ran still does not reach the different file; the history row has the typed date")
    func dateTypedDuringTheScan() async throws {
        let root = try Self.makeRoot("live"); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test_tape06.mov").path
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        let old = Self.record(path: path, size: 1_000)
        model.records = [old]
        model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])   // no date at scan start
        old.userDate = "1991"
        old.userDateConfidence = UserDateConfidence.estimated.rawValue
        let fresh = Self.record(path: path, size: 5_000)
        await Self.rescan(model, root: root, fresh: [fresh])
        #expect(fresh.userDate == nil)
        #expect(model.records.first { $0.id == old.id }?.userDate == "1991")
    }

    // MARK: Scale

    @Test("SCALE: 100k re-seen paths, every other one a different file — inside the budget, one summary line",
          .timeLimit(.minutes(1)))
    func scale() async throws {
        let root = try Self.makeRoot("scale"); defer { try? FileManager.default.removeItem(at: root) }
        let model = VideoScanModel()
        model.scanTargets = [CatalogScanTarget(searchPath: root.path)]
        var old: [VideoRecord] = [], fresh: [VideoRecord] = []
        old.reserveCapacity(100_000); fresh.reserveCapacity(100_000)
        for i in 0..<100_000 {
            let p = root.path + "/d\(i % 100)/test_clip\(i).mov"
            old.append(Self.dated(Self.record(path: p, size: 1_000)))
            fresh.append(Self.record(path: p, size: i % 2 == 0 ? 1_000 : 2_000))
        }
        model.records = old
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            model.snapshotPreservedFieldsForRescan(of: model.scanTargets[0])
            await Self.rescan(model, root: root, fresh: fresh)
        }
        #expect(elapsed < PerformanceLane.debugCeiling(.seconds(6)), "took \(elapsed)")
        #expect(fresh.filter { $0.userDate != nil }.count == 50_000)
        #expect(model.records.filter { $0.removal?.reason == .replacedAtPath }.count == 50_000)
        let said = await Self.console(model)
        #expect(said.contains("50000 hand-entered date(s) not carried"))
        #expect(said.components(separatedBy: "hand-entered date(s) not carried").count == 2, "one line")
    }

    // MARK: Writer (catalog.sqlite)

    @Test("WRITER: the history row and its date are stored; the relaunch shows the fresh row undated and the old row kept")
    func storedThroughTheCommitter() async throws {
        let scene = try CutoverScene.make("rescan_478"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        try #require(scene.model.catalogCutover.isSQLiteAuthority)
        let old = try scene.record(.healthy)
        old.userDate = "1984-07"
        old.userDateConfidence = UserDateConfidence.known.rawValue
        #expect(scene.model.saveCatalogNow())
        let path = old.fullPath
        let root = (path as NSString).deletingLastPathComponent
        let target = CatalogScanTarget(searchPath: root)
        scene.model.scanTargets = [target]
        scene.model.snapshotPreservedFieldsForRescan(of: target)
        let fresh = try scene.probe(of: old)
        fresh.sizeBytes = old.sizeBytes + 4_096
        scene.model.applyPreservedFieldsAfterRescan(of: target, onto: [fresh])
        await scene.model.commitScanResults(root: root, volName: "Fixture", targetRecords: [fresh],
                                            scanWasComplete: false)
        #expect(scene.model.saveCatalogNow())

        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
        let relaunched = VideoScanModel(logDirectory: scene.sandbox.logs)
        relaunched.catalogStore = CatalogStore(directory: scene.sandbox.catalogDir)
        relaunched.records = relaunched.loadCatalogAtLaunch()
        try #require(relaunched.catalogCutover.isSQLiteAuthority)
        let back = try #require(relaunched.records.first { $0.id == fresh.id }, "the fresh row is stored")
        #expect(back.userDate == nil)
        let history = try #require(relaunched.records.first { $0.id == old.id }, "the old row was purged")
        #expect(history.userDate == "1984-07")
        #expect(history.removal?.reason == .replacedAtPath)
        if let c = relaunched.catalogCutover.committer { await c.repository.close() }
    }
}
