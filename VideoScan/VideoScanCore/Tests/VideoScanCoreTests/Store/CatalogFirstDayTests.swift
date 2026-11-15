// CatalogFirstDayTests.swift
// GH #476 — `files.catalogued_at` is the day a record FIRST came into the
// catalog, written once by the commit door; a rescan never moves it (Rick
// 2026-11-14) and an unknown day is never invented (DECISIONS 2026-10-23).
//
//   LOGIC     a first insert stamps the commit's `now`; a rescan, an edit and
//             a re-send leave the column alone; a record HELD for its hash
//             lands with the day it was first held, however often its payload
//             was re-put and across a relaunch; a record that replaces a row
//             (a rescan re-minting the id — P0 2026-10-22) inherits that
//             row's day, known or unknown.
//   TRUTH     the load gives back exactly the column; the row result tells
//             the app the day AND the fingerprint its record then has.
//   ISOLATION a payload held before this change, and payloads whose value is
//             text, a number, 0, negative, before 2020 or in the future: the
//             day is unknown — never `queued_at`, never clamped to now — and
//             the held record still decodes.
//   SENSOR    no UPDATE names `catalogued_at`; the importer maps only what
//             the JSON carries; the diff sets the column aside.
//   Codex #295 (2026-11-14), each seen red on aedc58628 first:
//     F1  durable evidence outranks the snapshot — a carried day never
//         decides: not over a held day (earlier, later or future), not over a
//         legacy payload's unknown, not for a new id, not over inheritance;
//         a held day survives a clock that steps back (judged at the insert);
//     F2  a replacement's relation is evidence on its first save even when
//         the purge is not in that plan (a scoped save);
//     F3  PINNED, not fixed: a writer that does not know the key drops it;
//     F5  the importer applies the door's window.
//   SCALE     CatalogFirstDayScaleTests.swift: the extra read per new row
//             (its own file — the performance stage, not the catalog lane).
// Under Tests/…/Store/ because it reads the database with GRDB.
// One condition per #expect.
//
// Suites (filter by SUITE): CatalogFirstDayTests · CatalogFirstDayNonsenseTests ·
// CatalogFirstDaySensorTests

import Foundation
import GRDB
import Testing
@testable import VideoScanCore

private let healthyID = PoisonedCatalogFixture.id(.healthy)

/// Three days of one catalog's life (unix seconds; late October 2026).
private enum Day {
    static let t1: Int64 = 1_793_000_000
    static let t2: Int64 = t1 + 2 * 86_400
    static let t3: Int64 = t1 + 5 * 86_400
    static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
    static func iso(_ seconds: Int64) -> String { CatalogJSONDate(unixSeconds: seconds).text }
}

extension CommitScene {

    /// One commit at a stated `now` (the day the door stamps).
    func commit(_ records: [VideoRecord], at now: Int64, purges: [UUID] = [],
                replacements: [UUID: UUID] = [:]) async throws -> CatalogCommit.Outcome {
        let repository = GRDBCatalogRepository(host: "commit-test", durability: .volatileForTests)
        guard await repository.open(at: scene.databaseURL) == .readWrite else {
            await repository.close()
            throw FixtureFailure(words: "commit could not open")
        }
        let plan = CatalogCommit.Plan(door: .save, items: records.map { CommitScene.item($0) }, purges: purges,
                                      replacements: replacements, now: now)
        let outcome = await CatalogCommit.run(plan, on: repository)
        await repository.close()
        return outcome
    }

    /// What the app's committer does with a row result (CatalogCommitter.adoptFirstDays).
    static func adoptFirstDays(_ outcome: CatalogCommit.Outcome, onto records: [VideoRecord]) {
        for row in outcome.rows {
            guard let adopted = row.adoptedFirstCatalogued, let record = records.first(where: { $0.id == row.id }) else { continue }
            record.firstCataloguedAt = adopted.date
        }
    }

    func cataloguedAt(_ id: UUID) throws -> Int64? {
        try scalar("SELECT catalogued_at FROM files WHERE id = ?", [id.uuidString])
    }

    func hasRow(_ id: UUID) throws -> Bool {
        (try scalar("SELECT count(*) FROM files WHERE id = ?", [id.uuidString]) ?? 0) == 1
    }

    func heldJSON(_ id: UUID) throws -> String? {
        try scalar("SELECT json FROM pending_rows WHERE id = ?", [id.uuidString])
    }

    func queuedAt(_ id: UUID) throws -> Int64? {
        try scalar("SELECT queued_at FROM pending_rows WHERE id = ?", [id.uuidString])
    }

    /// A new record (no whole-file hash) built from the fixture's healthy row.
    func fresh(_ path: String) async throws -> VideoRecord {
        try FreshRecord.copy(try #require(try await load().records[healthyID]), path: path)
    }

    /// A held payload written straight into `pending_rows`, with `edit`
    /// applied to its JSON object (a payload from before this change, or a
    /// damaged one).
    func holdDirectly(_ record: VideoRecord, queuedAt: Int64, edit: (inout [String: Any]) -> Void = { _ in }) async throws {
        let encoded = Data(try CatalogPendingRecord.json(VideoRecordDTO(record)).utf8)
        var object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        edit(&object)
        let json = try #require(String(bytes: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8))
        let id = record.id.uuidString
        try await queue().write { db in
            try db.execute(sql: "INSERT INTO pending_rows (id, json, queued_at) VALUES (?, ?, ?)", arguments: [id, json, queuedAt])
        }
    }
}

private func digest(_ character: Character) -> String { String(repeating: character, count: 64) }

// MARK: - Logic and truth

@Suite("CatalogFirstDay — catalogued_at is written once, at the first insert, and a rescan never moves it (GH #476)", .serialized)
struct CatalogFirstDayTests {

    @Test("a first insert stamps the commit's now; the load gives it back; a rescan, an edit and a re-send leave it alone")
    func firstInsertStampsOnce() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/First/a.mov")
        FreshRecord.giveDigest(record, digest("a"))
        let first = try await s.commit([record], at: Day.t1)
        #expect(first.landing(record.id.uuidString)?.landed == true)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(first.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
        #expect(try await s.load().records[record.id.uuidString]?.firstCataloguedAt == Day.date(Day.t1))

        // The app adopts the day; then a rescan re-stamps scannedAt.
        CommitScene.adoptFirstDays(first, onto: [record])
        record.scanContext.scannedAt = Day.date(Day.t3)
        let rescan = try await s.commit([record], at: Day.t3)
        #expect(rescan.landing(record.id.uuidString)?.landed == true)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(rescan.rows.first?.adoptedFirstCatalogued == nil, "the record already agrees with the store")

        // An edit of curated fields.
        record.starRating = 3
        record.userNotes = "first reel"
        let edit = try await s.commit([record], at: Day.t3 + 86_400)
        #expect(edit.landing(record.id.uuidString)?.landed == true, "\(String(describing: edit.landing(record.id.uuidString)))")
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(try await s.load().records[record.id.uuidString]?.firstCataloguedAt == Day.date(Day.t1))
    }

    @Test("a record the app never adopted the day onto (a crash) is told the stored day again; the column does not move")
    func notAdoptedIsToldAgain() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/First/b.mov")
        FreshRecord.giveDigest(record, digest("b"))
        _ = try await s.commit([record], at: Day.t1)
        record.scanContext.scannedAt = Day.date(Day.t3)          // still no firstCataloguedAt in memory
        let again = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(again.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
    }

    @Test("TRUTH: the row result's fingerprint is the record's once it adopts the day — the adoption is not a change to send",
          arguments: [true, false])
    func fingerprintFollowsAdoption(hashed: Bool) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/First/c-\(hashed).mov")
        if hashed { FreshRecord.giveDigest(record, digest("c")) }
        let before = CatalogChangeDetector.fingerprint(VideoRecordDTO(record))
        let outcome = try await s.commit([record], at: Day.t1)
        let row = try #require(outcome.rows.first)
        #expect(row.adoptedFirstCatalogued == .day(Day.t1))
        #expect(row.fingerprint != before)
        CommitScene.adoptFirstDays(outcome, onto: [record])
        #expect(row.fingerprint == CatalogChangeDetector.fingerprint(VideoRecordDTO(record)))
    }

    // MARK: Held, then hashed

    @Test("held at T1, re-put changed at T2 (queued_at moves), hashed at T3: catalogued_at is T1", arguments: [true, false])
    func heldThenHashed(adopts: Bool) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Held/h-\(adopts).mov")
        let held = try await s.commit([record], at: Day.t1)
        #expect(held.rows.first?.heldPending == true)
        #expect(held.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
        #expect(try s.queuedAt(record.id) == Day.t1)
        if adopts { CommitScene.adoptFirstDays(held, onto: [record]) }

        record.userNotes = "typed while it waits for its hash"
        let reput = try await s.commit([record], at: Day.t2)
        #expect(reput.rows.first?.heldPending == true)
        #expect(try s.queuedAt(record.id) == Day.t2, "queued_at moved: it is not the first day")
        if adopts { CommitScene.adoptFirstDays(reput, onto: [record]) }

        FreshRecord.giveDigest(record, digest("d"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(stored.landing(record.id.uuidString)?.landed == true)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(try s.heldJSON(record.id) == nil)
    }

    @Test("held at T1, relaunch (the record comes back from its payload), hashed at T3: catalogued_at is T1", arguments: [true, false])
    func heldAcrossRelaunch(payloadDayReachesMemory: Bool) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let original = try await s.fresh("/Volumes/Fixture/Held/r-\(payloadDayReachesMemory).mov")
        let id = original.id
        _ = try await s.commit([original], at: Day.t1)

        // Relaunch: the in-memory record is gone; the load decodes the payload.
        let pending = try #require(try await s.snapshot().pending.first { $0.id == id.uuidString })
        let back = try CatalogPendingRecord.record(pending.json)
        #expect(back.firstCataloguedAt == Day.date(Day.t1))
        if !payloadDayReachesMemory { back.firstCataloguedAt = nil }      // whatever lost it, the payload still says
        FreshRecord.giveDigest(back, digest("e"))
        let stored = try await s.commit([back], at: Day.t3)
        #expect(stored.landing(id.uuidString)?.landed == true)
        #expect(try s.cataloguedAt(id) == Day.t1)
    }

    @Test("an unchanged held row is still not rewritten at a later commit (its payload already carries the day)")
    func unchangedHeldRowNotRewritten() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Held/same.mov")
        _ = try await s.commit([record], at: Day.t1)
        let again = try await s.commit([record], at: Day.t2)
        #expect(again == .nothingWritten(rows: again.rows))
        #expect(try s.queuedAt(record.id) == Day.t1)
    }

    @Test("a purged held record that comes back keeps the day it was first held")
    func purgedHeldComesBack() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Held/back.mov")
        _ = try await s.commit([record], at: Day.t1)
        _ = try await s.commit([], at: Day.t2, purges: [record.id])
        FreshRecord.giveDigest(record, digest("f"))
        _ = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
    }

    // MARK: Replacement (a rescan re-minting the id)

    /// A stored row first catalogued at T1, and a fresh record at its path
    /// under a new id (hashed or not).
    private func replaced(_ s: CommitScene, name: String, hashed: Bool) async throws -> (old: VideoRecord, fresh: VideoRecord) {
        let old = try await s.fresh("/Volumes/Fixture/Replace/\(name).mov")
        FreshRecord.giveDigest(old, digest("1"))
        _ = try await s.commit([old], at: Day.t1)
        let fresh = try FreshRecord.copy(old, path: old.fullPath)
        if hashed { FreshRecord.giveDigest(fresh, digest("1")) }
        return (old, fresh)
    }

    @Test("a replacement inherits the day of the row it replaces — a rescan never moves it")
    func replacementInheritsDay() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let (old, fresh) = try await replaced(s, name: "inherit", hashed: true)
        let outcome = try await s.commit([fresh], at: Day.t3, purges: [old.id], replacements: [old.id: fresh.id])
        #expect(outcome.rows.first?.landing == .removed(.purged(revision: 1)))
        #expect(try s.cataloguedAt(fresh.id) == Day.t1)
        #expect(outcome.rows.last?.adoptedFirstCatalogued == .day(Day.t1))
    }

    @Test("a replacement of a row whose day is unknown stays unknown — never the rescan's day")
    func replacementInheritsUnknown() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let path: String = try #require(try s.scalar("SELECT full_path FROM files WHERE id = ?", [healthyID]))
        let stored: String = try #require(try s.scalar("SELECT content_digest FROM files WHERE id = ?", [healthyID]))
        let fresh = try await s.fresh(path)
        FreshRecord.giveDigest(fresh, stored)
        let old = try #require(UUID(uuidString: healthyID))
        let outcome = try await s.commit([fresh], at: Day.t3, purges: [old], replacements: [old: fresh.id])
        #expect(outcome.landing(fresh.id.uuidString)?.landed == true)
        #expect(try s.hasRow(fresh.id))
        #expect(try s.cataloguedAt(fresh.id) == nil)
        #expect(outcome.rows.last?.adoptedFirstCatalogued == nil)
    }

    @Test("a replacement HELD for its hash carries the old row's day in its payload and lands with it")
    func heldReplacementCarriesDay() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let (old, fresh) = try await replaced(s, name: "held", hashed: false)
        let held = try await s.commit([fresh], at: Day.t2, purges: [old.id], replacements: [old.id: fresh.id])
        #expect(held.rows.first?.landing == .removed(.purged(revision: 1)))
        let payload = try #require(try s.heldJSON(fresh.id))
        #expect(try CatalogPendingRecord.record(payload).firstCataloguedAt == Day.date(Day.t1))
        FreshRecord.giveDigest(fresh, digest("1"))
        _ = try await s.commit([fresh], at: Day.t3)
        #expect(try s.cataloguedAt(fresh.id) == Day.t1)
    }

    @Test("a record replacing two rows inherits the EARLIEST day; one of them unknown makes it unknown")
    func replacesTwo() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let a = try await s.fresh("/Volumes/Fixture/Replace/two-a.mov")
        FreshRecord.giveDigest(a, digest("2"))
        _ = try await s.commit([a], at: Day.t2)
        let b = try await s.fresh("/Volumes/Fixture/Replace/two-b.mov")
        FreshRecord.giveDigest(b, digest("2"))
        _ = try await s.commit([b], at: Day.t1)
        let heir = try FreshRecord.copy(a, path: a.fullPath)
        FreshRecord.giveDigest(heir, digest("2"))
        _ = try await s.commit([heir], at: Day.t3, purges: [a.id, b.id], replacements: [a.id: heir.id, b.id: heir.id])
        #expect(try s.cataloguedAt(heir.id) == Day.t1)

        // The same again with one replaced row whose day is not on record.
        let c = try await s.fresh("/Volumes/Fixture/Replace/two-c.mov")
        FreshRecord.giveDigest(c, digest("3"))
        _ = try await s.commit([c], at: Day.t1)
        let d = try await s.fresh("/Volumes/Fixture/Replace/two-d.mov")
        try await s.holdDirectly(d, queuedAt: Day.t1)                       // held before this change: no day
        let second = try FreshRecord.copy(c, path: c.fullPath)
        FreshRecord.giveDigest(second, digest("3"))
        _ = try await s.commit([second], at: Day.t3, purges: [c.id, d.id], replacements: [c.id: second.id, d.id: second.id])
        #expect(try s.hasRow(second.id))
        #expect(try s.cataloguedAt(second.id) == nil)
    }

    @Test("a replaced id the store holds in neither table replaces nothing: the record is new today")
    func replacedIDInNeitherTable() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let fresh = try await s.fresh("/Volumes/Fixture/Replace/nothing.mov")
        FreshRecord.giveDigest(fresh, digest("4"))
        let ghost = UUID()
        // The relation alone (a purge the store never held): the group needs the record stored first.
        _ = try await s.commit([fresh], at: Day.t3, purges: [ghost], replacements: [ghost: fresh.id])
        #expect(try s.cataloguedAt(fresh.id) == Day.t3)
    }

    @Test("a replacement the store refuses adopts nothing, and its fingerprint is the one that was sent")
    func refusedReplacementAdoptsNothing() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let (old, fresh) = try await replaced(s, name: "refused", hashed: true)
        try await s.refuseInsert(of: fresh.id)
        let sent = CatalogChangeDetector.fingerprint(VideoRecordDTO(fresh))
        let outcome = try await s.commit([fresh], at: Day.t3, purges: [old.id], replacements: [old.id: fresh.id])
        let row = try #require(outcome.rows.last)
        #expect({ if case .refused = row.landing { return true }; return false }())
        #expect(row.adoptedFirstCatalogued == nil)
        #expect(row.fingerprint == sent)
        #expect(try s.cataloguedAt(old.id) == Day.t1)
    }

    // MARK: The importer

    @Test("the importer still writes NULL for every row of a catalog.json that carries no first day")
    func importerWritesNull() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let rows: Int = try #require(try s.scalar("SELECT count(*) FROM files"))
        #expect(rows > 0)
        let dated: Int? = try s.scalar("SELECT count(*) FROM files WHERE catalogued_at IS NOT NULL")
        #expect(dated == 0)
        #expect(try await s.load().records[healthyID]?.firstCataloguedAt == nil)
    }

    @Test("an edit of an imported row never gives it a day: unknown stays unknown")
    func importedRowStaysUnknown() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let healthy = try #require(try await s.load().records[healthyID])
        healthy.starRating = 3
        healthy.scanContext.scannedAt = Day.date(Day.t3)
        let outcome = try await s.commit([healthy], at: Day.t3)
        #expect(outcome.landing(healthyID)?.landed == true, "\(String(describing: outcome.landing(healthyID)))")
        #expect(try s.cataloguedAt(healthy.id) == nil)
        #expect(outcome.rows.first?.adoptedFirstCatalogued == nil)
    }
}

// MARK: - Isolation: payloads from before the change, and nonsense

/// One `firstCataloguedAt` value a held payload must not be believed on.
struct NonsenseDay: Sendable, CustomTestStringConvertible {
    let name: String
    let value: @Sendable () -> Any
    var testDescription: String { name }

    static let all: [NonsenseDay] = [
        NonsenseDay(name: "text that is not a date") { "yesterday" },
        NonsenseDay(name: "an empty string") { "" },
        NonsenseDay(name: "a negative number") { -5 },
        NonsenseDay(name: "zero") { 0 },
        NonsenseDay(name: "unix seconds as a number (not what the encoder writes)") { 1_793_000_000 },
        NonsenseDay(name: "a date before 2020") { "1999-01-01T00:00:00Z" },
        NonsenseDay(name: "the epoch") { "1970-01-01T00:00:00Z" },
        NonsenseDay(name: "a date after this commit") { "2031-01-01T00:00:00Z" },
        NonsenseDay(name: "JSON null") { NSNull() },
        NonsenseDay(name: "an object") { ["at": "2026-10-01T00:00:00Z"] },
    ]
}

@Suite("CatalogFirstDay — an unknown or nonsense day is never invented, never queued_at, never clamped to now (GH #476)", .serialized)
struct CatalogFirstDayNonsenseTests {

    @Test("a row held BEFORE this change (its payload has no day), re-put, then hashed: catalogued_at IS NULL")
    func heldBeforeThisChange() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/held.mov")
        try await s.holdDirectly(record, queuedAt: Day.t1)
        #expect(try s.heldJSON(record.id)?.contains("firstCataloguedAt") == false)

        record.userNotes = "edited while held"
        let reput = try await s.commit([record], at: Day.t2)
        #expect(reput.rows.first?.heldPending == true)
        #expect(reput.rows.first?.adoptedFirstCatalogued == nil)
        #expect(try s.heldJSON(record.id)?.contains("firstCataloguedAt") == false, "no day is written into an old payload")

        FreshRecord.giveDigest(record, digest("5"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(stored.landing(record.id.uuidString)?.landed == true)
        #expect(try s.hasRow(record.id))
        #expect(try s.cataloguedAt(record.id) == nil)
        #expect(stored.rows.first?.adoptedFirstCatalogued == nil)
    }

    @Test("a held payload whose day is nonsense: the record still loads, and it lands with NULL", arguments: NonsenseDay.all)
    func nonsenseHeldPayload(_ nonsense: NonsenseDay) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/nonsense.mov")
        try await s.holdDirectly(record, queuedAt: Day.t1) { $0["firstCataloguedAt"] = nonsense.value() }
        let payload = try #require(try s.heldJSON(record.id))
        #expect(throws: Never.self) { _ = try CatalogPendingRecord.record(payload) }

        FreshRecord.giveDigest(record, digest("6"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(stored.landing(record.id.uuidString)?.landed == true)
        #expect(try s.hasRow(record.id))
        #expect(try s.cataloguedAt(record.id) == nil)
    }

    // MARK: Codex #295 F1 — durable evidence outranks the snapshot

    @Test("F1: a snapshot day LATER than the one its held payload has: the payload decides, and the record is told")
    func snapshotLaterThanHeld() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/later.mov")
        _ = try await s.commit([record], at: Day.t1)
        record.firstCataloguedAt = Day.date(Day.t2)
        FreshRecord.giveDigest(record, digest("7"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(stored.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
    }

    @Test("F1: a snapshot day EARLIER than its held payload's (invented — nothing says where it came from) never replaces it",
          arguments: [true, false])
    func snapshotEarlierThanHeld(reputFirst: Bool) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/earlier-\(reputFirst).mov")
        _ = try await s.commit([record], at: Day.t1)
        record.firstCataloguedAt = Day.date(Day.t1 - 86_400)
        if reputFirst {
            let reput = try await s.commit([record], at: Day.t2)
            #expect(reput.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
            #expect(try CatalogPendingRecord.record(try #require(try s.heldJSON(record.id))).firstCataloguedAt == Day.date(Day.t1))
        }
        FreshRecord.giveDigest(record, digest("8"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(stored.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
    }

    @Test("F1: a snapshot carrying a FUTURE day never erases the day its held payload has — re-put, then hashed: T1",
          arguments: [true, false])
    func futureSnapshotKeepsHeldDay(reputFirst: Bool) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/future-\(reputFirst).mov")
        _ = try await s.commit([record], at: Day.t1)
        record.firstCataloguedAt = Day.date(Day.t3 + 30 * 86_400)
        if reputFirst {
            record.userNotes = "an edit"
            _ = try await s.commit([record], at: Day.t2)
            #expect(try CatalogPendingRecord.record(try #require(try s.heldJSON(record.id))).firstCataloguedAt == Day.date(Day.t1))
        }
        FreshRecord.giveDigest(record, digest("9"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
        #expect(stored.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
    }

    @Test("F1: a legacy held payload (no day) and a snapshot carrying a valid-looking day: unknown stays unknown — NULL",
          arguments: [true, false])
    func snapshotNeverFillsALegacyPayload(reputFirst: Bool) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/legacy-\(reputFirst).mov")
        try await s.holdDirectly(record, queuedAt: Day.t1)
        record.firstCataloguedAt = Day.date(Day.t2)
        if reputFirst {
            record.userNotes = "an edit"
            let reput = try await s.commit([record], at: Day.t2)
            #expect(reput.rows.first?.adoptedFirstCatalogued == .unknown)
            #expect(try s.heldJSON(record.id)?.contains("firstCataloguedAt") == false)
        }
        FreshRecord.giveDigest(record, digest("a"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(stored.landing(record.id.uuidString)?.landed == true)
        #expect(try s.hasRow(record.id))
        #expect(try s.cataloguedAt(record.id) == nil)
        #expect(stored.rows.first?.adoptedFirstCatalogued == .unknown)
    }

    @Test("F1: the clock steps back between hold and hash — a re-put under the earlier clock keeps the held day; hashed after the clock recovers: T1")
    func backwardClockKeepsTheHeldDay() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/clock.mov")
        let held = try await s.commit([record], at: Day.t1)
        CommitScene.adoptFirstDays(held, onto: [record])
        record.userNotes = "saved while the clock was a day behind"
        let reput = try await s.commit([record], at: Day.t1 - 86_400)
        #expect(reput.rows.first?.heldPending == true)
        #expect(try CatalogPendingRecord.record(try #require(try s.heldJSON(record.id))).firstCataloguedAt == Day.date(Day.t1),
                "the evidence is kept, not judged, while the record is only held")
        CommitScene.adoptFirstDays(reput, onto: [record])
        FreshRecord.giveDigest(record, digest("b"))
        _ = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t1)
    }

    @Test("F1: hashed WHILE the clock is still behind the held day: the row cannot claim a day after its own commit — NULL")
    func insertedUnderTheEarlierClockIsUnknown() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/clock-insert.mov")
        _ = try await s.commit([record], at: Day.t1)
        FreshRecord.giveDigest(record, digest("c"))
        let stored = try await s.commit([record], at: Day.t1 - 86_400)
        #expect(stored.landing(record.id.uuidString)?.landed == true)
        #expect(try s.hasRow(record.id))
        #expect(try s.cataloguedAt(record.id) == nil)
        #expect(stored.rows.first?.adoptedFirstCatalogued == nil, "the record carried none, and gets none")
    }

    @Test("F1: a NEW record carrying a day the store has no evidence for (valid-looking, future, or pre-2020): the door's own clock decides",
          arguments: [Day.t1, Day.t3 + 86_400, 946_684_800])
    func carriedDayNeverDecides(seconds: Int64) async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/carried.mov")
        record.firstCataloguedAt = Day.date(seconds)
        FreshRecord.giveDigest(record, digest("d"))
        let stored = try await s.commit([record], at: Day.t3)
        #expect(try s.cataloguedAt(record.id) == Day.t3)
        #expect(stored.rows.first?.adoptedFirstCatalogued == .day(Day.t3))
        CommitScene.adoptFirstDays(stored, onto: [record])
        #expect(record.firstCataloguedAt == Day.date(Day.t3))
    }

    @Test("F1: a carried day never overrides what the replaced row says — replaced row unknown, snapshot carries a day: NULL")
    func carriedDayNeverOverridesInheritance() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let path: String = try #require(try s.scalar("SELECT full_path FROM files WHERE id = ?", [healthyID]))
        let stored: String = try #require(try s.scalar("SELECT content_digest FROM files WHERE id = ?", [healthyID]))
        let fresh = try await s.fresh(path)
        fresh.firstCataloguedAt = Day.date(Day.t1)
        FreshRecord.giveDigest(fresh, stored)
        let old = try #require(UUID(uuidString: healthyID))
        let outcome = try await s.commit([fresh], at: Day.t3, purges: [old], replacements: [old: fresh.id])
        #expect(try s.hasRow(fresh.id))
        #expect(try s.cataloguedAt(fresh.id) == nil)
        #expect(outcome.rows.last?.adoptedFirstCatalogued == .unknown)
    }

    // MARK: Codex #295 F2 — the relation alone (no purge in the plan) is evidence

    @Test("F2: a scoped save of a replacement (its relation in the plan, the purge not): held with the replaced row's day, known or unknown")
    func relationWithoutPurgeInherits() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let old = try #require(UUID(uuidString: healthyID))                  // imported: day unknown
        let path: String = try #require(try s.scalar("SELECT full_path FROM files WHERE id = ?", [healthyID]))
        let fresh = try await s.fresh(path)
        let scoped = try await s.commit([fresh], at: Day.t2, replacements: [old: fresh.id])
        #expect(scoped.rows.first?.heldPending == true)
        #expect(scoped.rows.first?.adoptedFirstCatalogued == nil)
        #expect(try s.heldJSON(fresh.id)?.contains("firstCataloguedAt") == false)
        let state: String? = try s.scalar("SELECT removal_state FROM files WHERE id = ?", [healthyID])
        #expect(state == nil, "a relation with no purge in the plan purges nothing")

        let dated = try await s.fresh("/Volumes/Fixture/Old/dated.mov")
        FreshRecord.giveDigest(dated, digest("e"))
        _ = try await s.commit([dated], at: Day.t1)
        let heir = try FreshRecord.copy(dated, path: dated.fullPath)
        let second = try await s.commit([heir], at: Day.t3, replacements: [dated.id: heir.id])
        #expect(second.rows.first?.adoptedFirstCatalogued == .day(Day.t1))
        #expect(try s.cataloguedAt(dated.id) == Day.t1)
    }

    // MARK: Codex #295 F3 — pinned, NOT fixed (a schema decision for Rick)

    @Test("F3 (PIN of today's behaviour): a writer that does not know the key re-encodes the held payload without it — the day is lost, the row lands NULL")
    func anOlderWriterDropsTheHeldDay() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/older-build.mov")
        _ = try await s.commit([record], at: Day.t1)
        let payload = try #require(try s.heldJSON(record.id))
        #expect(payload.contains("firstCataloguedAt"))
        // The older build: decodes the payload (an unknown key is ignored),
        // the person edits a note, and its hold re-encodes ITS shape of the record.
        var older = try #require(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        older.removeValue(forKey: "firstCataloguedAt")
        older["userNotes"] = "edited in the older build"
        let rewritten = try #require(String(bytes: try JSONSerialization.data(withJSONObject: older, options: [.sortedKeys]), encoding: .utf8))
        let id = record.id.uuidString
        try await s.queue().write { db in
            try db.execute(sql: "UPDATE pending_rows SET json = ?, queued_at = ? WHERE id = ?", arguments: [rewritten, Day.t2, id])
        }
        // Back in this build: nothing on disk says T1 any more.
        let back = try CatalogPendingRecord.record(try #require(try s.heldJSON(record.id)))
        #expect(back.firstCataloguedAt == nil)
        FreshRecord.giveDigest(back, digest("f"))
        _ = try await s.commit([back], at: Day.t3)
        #expect(try s.hasRow(record.id))
        #expect(try s.cataloguedAt(record.id) == nil, "lost, not invented: the day is unknown for good")
    }

    @Test("a stored row and a snapshot carrying another day: the column does not move and the app is told the stored day")
    func snapshotDisagreesWithStoredRow() async throws {
        let s = try await CommitScene.make(); defer { s.remove() }
        let record = try await s.fresh("/Volumes/Fixture/Old/stored.mov")
        FreshRecord.giveDigest(record, digest("b"))
        _ = try await s.commit([record], at: Day.t2)
        record.firstCataloguedAt = Day.date(Day.t1)             // earlier than the store's: still not written
        record.userNotes = "an edit"
        let outcome = try await s.commit([record], at: Day.t3)
        #expect(outcome.landing(record.id.uuidString)?.landed == true)
        #expect(try s.cataloguedAt(record.id) == Day.t2)
        #expect(outcome.rows.first?.adoptedFirstCatalogued == .day(Day.t2))
    }

    // MARK: Codex #295 F5 — the importer applies the same window

    @Test("F5: the importer does not believe a first day that is not one — epoch, before 2020, the future: NULL",
          arguments: ["1970-01-01T00:00:00Z", "2019-12-31T23:59:59Z", "2099-01-01T00:00:00Z"])
    func importerRefusesNonsenseDays(text: String) async throws {
        let scene = try ImporterScene.make()
        try scene.replaceRow(.healthy) { $0["firstCataloguedAt"] = .string(text) }
        let run = await scene.run()
        _ = try #require(run.outcome.reconciliation, Comment(rawValue: "\(run.outcome)"))
        let s = CommitScene(scene: scene); defer { s.remove() }
        #expect(try s.hasRow(try #require(UUID(uuidString: healthyID))))
        #expect(try s.cataloguedAt(try #require(UUID(uuidString: healthyID))) == nil)
        #expect(scene.sink.lines.contains { $0.contains("first-catalogued day") && $0.contains("not believed") })
    }

    @Test("F5 (PIN): a valid first day in the JSON being imported travels into catalogued_at — what an export of this catalog carries")
    func importerKeepsAValidDay() async throws {
        let scene = try ImporterScene.make()
        try scene.replaceRow(.healthy) { $0["firstCataloguedAt"] = .string(Day.iso(Day.t1)) }
        let run = await scene.run()
        _ = try #require(run.outcome.reconciliation, Comment(rawValue: "\(run.outcome)"))
        let s = CommitScene(scene: scene); defer { s.remove() }
        #expect(try s.cataloguedAt(try #require(UUID(uuidString: healthyID))) == Day.t1)
        #expect(try await s.load().records[healthyID]?.firstCataloguedAt == Day.date(Day.t1))
    }

    @Test("the rule: a day is evidence only in 2020-01-01 … now")
    func theWindow() {
        #expect(CatalogFirstDay.known(Day.t1, now: Day.t3) == Day.t1)
        #expect(CatalogFirstDay.known(Day.t3, now: Day.t3) == Day.t3)
        #expect(CatalogFirstDay.known(Day.t3 + 1, now: Day.t3) == nil)
        #expect(CatalogFirstDay.known(CatalogFirstDay.earliest, now: Day.t3) == CatalogFirstDay.earliest)
        #expect(CatalogFirstDay.known(CatalogFirstDay.earliest - 1, now: Day.t3) == nil)
        #expect(CatalogFirstDay.known(nil, now: Day.t3) == nil)
        #expect(CatalogFirstDay.seconds(Date(timeIntervalSince1970: .infinity)) == nil)
        #expect(CatalogFirstDay.heldDay(json: "not json") == nil)
        #expect(CatalogFirstDay.heldDay(json: #"{"firstCataloguedAt":"\#(Day.iso(Day.t1))"}"#) == Day.t1)
        // A held payload keeps a day the clock cannot confirm yet; only the insert judges the upper bound.
        #expect(CatalogFirstDay.plausible(Day.t3 + 86_400) == Day.t3 + 86_400)
        #expect(CatalogFirstDay.plausible(CatalogFirstDay.earliest - 1) == nil)
    }
}

// MARK: - Sensors (source)

@Suite("CatalogFirstDay sensors — catalogued_at has one writer (GH #476)")
struct CatalogFirstDaySensorTests {

    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/VideoScanCore")

    private func text(_ relative: String) throws -> String {
        try String(contentsOf: Self.sources.appendingPathComponent(relative), encoding: .utf8)
    }

    private func swiftFiles() throws -> [URL] {
        let walker = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    @Test("updateFile never names catalogued_at, and no statement in Core assigns it")
    func noUpdateNamesTheColumn() throws {
        let live = try text("Store/GRDBCatalogRepository+Live.swift")
        let start = try #require(live.range(of: "func updateFile("))
        let end = try #require(live.range(of: "private static func occurrenceValues", range: start.upperBound..<live.endIndex))
        #expect(!live[start.upperBound..<end.lowerBound].contains("catalogued_at"))
        #expect(!live[end.upperBound...].prefix(2_000).contains("cataloguedAt"), "occurrenceValues must not carry the column")
        var files = 0
        for url in try swiftFiles() {
            let source = try String(contentsOf: url, encoding: .utf8)
            files += 1
            #expect(source.range(of: #"catalogued_at\s*=[^=]"#, options: .regularExpression) == nil,
                    "\(url.lastPathComponent) assigns catalogued_at — it is written once, by insertFile")
        }
        #expect(files > 100, "the sensor read \(files) files — it is looking in the wrong place")
    }

    @Test("the column appears in exactly one INSERT, and the commit body sets it only for a row it is about to insert")
    func oneWriter() throws {
        var inserts: [String] = []
        for url in try swiftFiles() {
            let source = try String(contentsOf: url, encoding: .utf8)
            if source.range(of: #"INSERT INTO files[^;]*?catalogued_at"#, options: .regularExpression) != nil {
                inserts.append(url.lastPathComponent)
            }
        }
        #expect(inserts == ["GRDBCatalogRepository+Writes.swift"])
        let body = try text("Commit/CatalogCommitBody.swift")
        #expect(body.components(separatedBy: "file.cataloguedAt =").count == 2, "one assignment, on the insert path")
        let assignment = try #require(body.range(of: "file.cataloguedAt ="))
        let guardLine = try #require(body.range(of: "if stored == nil", options: .backwards, range: body.startIndex..<assignment.lowerBound))
        #expect(body.distance(from: guardLine.lowerBound, to: assignment.lowerBound) < 400)
    }

    @Test("the importer's FileRow maps the JSON's own value (NULL without one); the diff sets the column aside")
    func importerAndDiff() throws {
        let rows = try text("Import/CatalogRecordDTO+Rows.swift")
        #expect(rows.contains("cataloguedAt = r.firstCataloguedAt?.unixSeconds"))
        #expect(rows.components(separatedBy: "cataloguedAt =").count == 2)
        let diff = try text("Commit/CatalogRecordDiff.swift")
        #expect(diff.contains("f.cataloguedAt = nil"))
        // The first day is never read from queued_at.
        #expect(!(try text("Commit/CatalogFirstDay.swift")).contains("queuedAt"))
    }
}
