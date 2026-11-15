// CatalogFirstDayScaleTests.swift
// GH #476, SCALE: what the first-catalogued day costs a commit. The door
// reads one row's held payload (one indexed read) for every record that is
// NEW to the store or held; a record with a `files` row costs nothing extra.
// Measured here on the largest commit fixture (100,000 rows): one commit of
// 2,000 new rows — half with a hash (inserted), half held — and, apart, the
// 2,000 reads on their own. Recorded 2026-11-14, Debug, M5 Ultra under load
// 6.5: commit 1.10 s; the reads 21.5 ms (≈ 11 µs each, ≈ 2 % of the commit).
// The budgets only catch a collapse (a read that stopped being indexed).
// In its own file so the manifest can put it in the performance stage: the
// 100k import alone is ≈ 110 s, too long for the catalog lane.
// Under Tests/…/Store/ because it reads the database with GRDB.
//
// Suites (filter by SUITE): CatalogFirstDayScaleTests

import Foundation
import GRDB
import Testing
@testable import VideoScanCore

private let healthyID = PoisonedCatalogFixture.id(.healthy)
/// The commit's `now` (late October 2026).
private let stamp: Int64 = 1_793_000_000

@Suite("CatalogFirstDay scale — the extra read per new row (GH #476)", .serialized)
struct CatalogFirstDayScaleTests {

    /// 2,000 new rows (1,000 with a hash, 1,000 held) into a 100,000-row
    /// catalog.sqlite: one commit, Debug, load-aware. The budget catches a
    /// collapse (a read that is not indexed); the number is printed.
    static let commitBudget: Duration = .seconds(8)
    /// The 2,000 payload reads the door added, on their own.
    static let readsBudget: Duration = .milliseconds(250)

    @Test("100k rows: a commit of 2,000 NEW rows, and the 2,000 reads the first day costs (recorded)")
    func newRowsAtScale() async throws {
        let s = try await CommitScene.make(healthyRows: 100_000); defer { s.remove() }
        let template = try #require(try await s.load().records[healthyID])
        var fresh: [VideoRecord] = []
        for index in 0..<2_000 {
            let record = try FreshRecord.copy(template, path: "/Volumes/Fixture/ScaleFirst/n\(index).mov")
            if index.isMultiple(of: 2) {
                let hex = String(index, radix: 16)
                FreshRecord.giveDigest(record, String(repeating: "f", count: 64 - hex.count) + hex)
            }
            fresh.append(record)
        }
        let items = fresh.map { CommitScene.item($0) }
        let ids = fresh.map(\.id.uuidString)
        let repository = GRDBCatalogRepository(host: "first-day-scale", durability: .volatileForTests)
        _ = await repository.open(at: s.scene.databaseURL)
        let clock = ContinuousClock()
        let commitLoad = TimingBudget.sampleLoad()
        var start = clock.now
        let outcome = await CatalogCommit.run(CatalogCommit.Plan(door: .save, items: items, now: stamp), on: repository)
        let commit = clock.now - start
        let readsLoad = TimingBudget.sampleLoad()
        start = clock.now
        let found = try await repository.read { reader in
            var held = 0
            for id in ids {
                if try reader.pendingRowJSON(id: id) != nil { held += 1 }
            }
            return held
        }
        let reads = clock.now - start
        await repository.close()
        print("[first-day-scale] 100k rows: commit of 2,000 new rows \(commit); the 2,000 first-day reads alone \(reads) "
              + "(\(TimingBudget.loadDescription()))")
        #expect(outcome.isCommitted)
        #expect(found == 1_000)
        let stamped: Int? = try s.scalar("SELECT count(*) FROM files WHERE catalogued_at = ?", [stamp])
        #expect(stamped == 1_000)
        #expect(outcome.rows.filter { $0.adoptedFirstCatalogued == .day(stamp) }.count == 2_000)
        expectWithinTimingBudget("100k-row commit of 2,000 new rows", measured: commit, budget: Self.commitBudget, loadBefore: commitLoad)
        expectWithinTimingBudget("2,000 first-day reads", measured: reads, budget: Self.readsBudget, loadBefore: readsLoad)
    }
}
