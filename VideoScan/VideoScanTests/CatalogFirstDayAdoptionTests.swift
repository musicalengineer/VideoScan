// CatalogFirstDayAdoptionTests.swift
// GH #476, the app's half: the commit door settles the day a record first
// came into the catalog; the committer puts it on the record in the same
// turn, and sends the door the relation of every replacement it saves.
//
// Hard rule 8, the catalog-writer list, for THIS field:
//   debounce      the day is the stamp of the commit that first stores or
//                 holds the record — an edit inside the debounce window is
//                 part of that one commit, and a later edit never moves it;
//   write hold    no commit runs under a hold, so no day is settled and none
//                 is shown; the day is the first commit after the hold;
//   role flip     the flip to read-only commits what was accepted before it
//                 (that commit settles the day); a viewer settles none;
//   relaunch      the stored / held day comes back with the record.
//   LOGIC         the adoption is not a change (nothing is re-sent); one log
//                 line per commit; a rescan's swap during a write hold then a
//                 scoped pre-save inherits the replaced row's day (Codex #295
//                 F2); the day is not carried in memory across a rescan.
//   SCALE / MEDIA Core (CatalogFirstDayScaleTests) / N/A — no media is opened.
// Every case runs in a sandbox folder (CutoverScene), never Application Support.
//
// Suites (filter by SUITE): CatalogFirstDayAdoptionTests · CatalogFirstDayWriterListTests

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

@MainActor
private func giveDigest(_ record: VideoRecord, _ character: Character) {
    record.contentFixity = ContentFixity(digest: String(repeating: character, count: 64), byteCount: record.sizeBytes,
                                         stamp: FileIdentityStamp(device: 1, inode: 2, size: record.sizeBytes, mtimeNs: 3,
                                                                  ctimeNs: 4, volumeUUID: nil))
}

/// Whole seconds: the store keeps unix seconds.
private func isBetween(_ date: Date?, _ from: Date, _ to: Date) -> Bool {
    guard let date else { return false }
    return date.timeIntervalSince1970 >= from.timeIntervalSince1970.rounded(.down) && date <= to
}

@Suite("Catalog first day — the committer adopts the day the store settled; a replacement inherits it (GH #476)", .serialized)
@MainActor
struct CatalogFirstDayAdoptionTests {

    @Test("a new hashed record: the save puts today on it, the record is not left changed, and a relaunch gives the same day")
    func newRowAdoptsTheDay() async throws {
        let scene = try CutoverScene.make("firstday_new"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let fresh = try scene.freshCopy(of: .healthy, path: "/Volumes/Fixture/New/first-day.mov")
        giveDigest(fresh, "a")
        scene.model.records.append(fresh)
        #expect(fresh.firstCataloguedAt == nil)
        let before = Date()
        #expect(scene.model.saveCatalogNow())
        let day = try #require(fresh.firstCataloguedAt)
        #expect(isBetween(day, before, Date()))
        #expect(try scene.committer().changedRecordCount() == 0, "adopting the day must not read as a change")
        let commits = try scene.committer().commitCount
        #expect(scene.model.saveCatalogNow())
        #expect(try scene.committer().commitCount == commits, "nothing is sent again")

        try await scene.relaunch()
        let back = try #require(scene.model.records.first { $0.id == fresh.id })
        #expect(back.firstCataloguedAt == day)
    }

    @Test("a new record HELD for its hash: the day is on it at once, survives a relaunch, and is the row's day when the hash lands")
    func heldRowKeepsTheDay() async throws {
        let scene = try CutoverScene.make("firstday_held"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let fresh = try scene.freshCopy(of: .healthy, path: "/Volumes/Fixture/New/first-day-held.mov")
        scene.model.records.append(fresh)
        #expect(scene.model.saveCatalogNow(), "a held row is durable")
        let day = try #require(fresh.firstCataloguedAt)
        let commits = try scene.committer().commitCount
        #expect(scene.model.saveCatalogNow())
        #expect(try scene.committer().commitCount == commits, "the held payload already carries the day: nothing to re-put")

        try await scene.relaunch()
        let back = try #require(scene.model.records.first { $0.id == fresh.id })
        #expect(back.firstCataloguedAt == day)
        giveDigest(back, "b")
        back.scanContext.scannedAt = Date().addingTimeInterval(5)     // the hash job's rescan stamp
        #expect(scene.model.saveCatalogNow())
        #expect(try scene.committer().heldIDs.isEmpty)
        let stored = try await scene.sqliteLoad()
        #expect(stored.records.first { $0.id == fresh.id }?.firstCataloguedAt == day)
    }

    @Test("an imported row's day is unknown and an edit never gives it one")
    func importedRowStaysUnknown() async throws {
        let scene = try CutoverScene.make("firstday_imported"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let healthy = try scene.record(.healthy)
        #expect(healthy.firstCataloguedAt == nil)
        healthy.userNotes = "an edit"
        #expect(scene.model.saveCatalogNow())
        #expect(healthy.firstCataloguedAt == nil)
        #expect(try await scene.reloaded(.healthy).firstCataloguedAt == nil)
    }

    @Test("one line per commit, counted by kind — never one per record; nothing to adopt, no line")
    func oneLine() {
        let now: Int64 = 1_793_000_000
        let records = (0..<4).map { _ in VideoRecord() }
        let entries: [CatalogFirstDayAdoption.Entry] = [
            (records[0].id, .day(now)), (records[1].id, .day(now)), (records[2].id, .day(now - 86_400)),
            (records[3].id, .day(now)), (records[3].id, .unknown),        // two snapshots of one record: the last wins
        ]
        let line = CatalogFirstDayAdoption.adopt(entries, onto: records, now: now)
        #expect(line == "Catalog store: FIRST CATALOGUED — 2 record(s) new to the catalog today; "
                + "1 record(s) keep an earlier first day (the row each replaces, or the day it was first held); "
                + "1 record(s) carried a first day that is not a date this catalog could have recorded — now unknown, never invented")
        #expect(records[0].firstCataloguedAt == Date(timeIntervalSince1970: TimeInterval(now)))
        #expect(records[2].firstCataloguedAt == Date(timeIntervalSince1970: TimeInterval(now - 86_400)))
        #expect(records[3].firstCataloguedAt == nil)
        #expect(CatalogFirstDayAdoption.adopt([], onto: records, now: now) == nil)
    }

    @Test("Codex #295 F2: a rescan replaces a legacy row during a write hold; the scoped pre-save of the replacement must not stamp it today — its day is the replaced row's: unknown")
    func scopedPreSaveInheritsFromThePredecessor() async throws {
        let scene = try CutoverScene.make("firstday_scoped"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let old = try scene.record(.healthy)                       // imported: its day is unknown
        #expect(old.firstCataloguedAt == nil)
        _ = await scene.model.catalogStore.holdWrites(reason: "a test job is reading the catalog", owner: CatalogWriteHoldOwner())
        // The rescan's merge: a fresh, unhashed instance takes the old one's place and says so.
        let fresh = try scene.freshCopy(of: .healthy, path: old.fullPath)
        let index = try #require(scene.model.records.firstIndex { $0 === old })
        scene.model.records[index] = fresh
        scene.model.purgeCatalogRows(ids: [old.id], reason: "a test rescan re-saw the file", replacedBy: [old.id: fresh.id])
        scene.model.catalogStore.releaseWriteHold()

        // A job's scoped pre-save (placeRecord → commitBeforeReplacing) reaches the store before the full save.
        #expect(try scene.committer().commitBeforeReplacing(fresh.id) == nil)
        #expect(fresh.firstCataloguedAt == nil, "the scoped save knew what it replaces: no day is invented")
        #expect(scene.model.saveCatalogNow())
        #expect(fresh.firstCataloguedAt == nil)
        giveDigest(fresh, "9")
        #expect(scene.model.saveCatalogNow())
        #expect(try scene.committer().heldIDs.isEmpty)
        let stored = try await scene.sqliteLoad()
        let back = try #require(stored.records.first { $0.id == fresh.id })
        #expect(back.firstCataloguedAt == nil, "unknown stays unknown across the swap")
        #expect(!stored.records.contains { $0.id == old.id }, "the old row was purged with its replacement stored")
    }

    @Test("a rescan's carry no longer travels in memory (Codex #295 F1: a carried day never decides) — the door inherits through the relation")
    func rescanPreservationDoesNotCarryTheDay() {
        let old = VideoRecord()
        old.firstCataloguedAt = Date(timeIntervalSince1970: 1_793_000_000)
        old.userNotes = "curated"
        let fresh = VideoRecord()
        RescanPreservedFields(from: old).apply(to: fresh)
        #expect(fresh.firstCataloguedAt == nil)
        #expect(fresh.userNotes == "curated")
    }
}

@Suite("Catalog first day — the writer list: debounce, write hold, role flip, relaunch (GH #476)", .serialized)
@MainActor
struct CatalogFirstDayWriterListTests {

    @Test("debounce: an edit before the first commit is part of it; an edit after it never moves the day")
    func editsAroundTheFirstCommit() async throws {
        let scene = try CutoverScene.make("firstday_debounce"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let fresh = try scene.freshCopy(of: .healthy, path: "/Volumes/Fixture/New/debounce.mov")
        giveDigest(fresh, "c")
        scene.model.records.append(fresh)
        scene.model.saveCatalogDebounced()
        fresh.userNotes = "typed inside the debounce window"      // before the timer's commit
        #expect(fresh.firstCataloguedAt == nil, "no commit yet, no day")
        try await scene.settle()
        let day = try #require(fresh.firstCataloguedAt)

        fresh.userNotes = "typed later"
        fresh.scanContext.scannedAt = Date().addingTimeInterval(3_600)
        #expect(scene.model.saveCatalogNow())
        #expect(fresh.firstCataloguedAt == day)
        try await scene.relaunch()
        let back = try #require(scene.model.records.first { $0.id == fresh.id })
        #expect(back.firstCataloguedAt == day)
        #expect(back.userNotes == "typed later")
    }

    @Test("write hold: nothing is settled while another job holds the catalog; the day is the first commit after it")
    func duringAWriteHold() async throws {
        let scene = try CutoverScene.make("firstday_hold"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        _ = await scene.model.catalogStore.holdWrites(reason: "a test job is reading the catalog", owner: CatalogWriteHoldOwner())
        let fresh = try scene.freshCopy(of: .healthy, path: "/Volumes/Fixture/New/held-writes.mov")
        giveDigest(fresh, "d")
        scene.model.records.append(fresh)
        #expect(await scene.model.saveCatalogAcknowledged(asHoldOwner: CatalogWriteHoldOwner()) == false)
        #expect(fresh.firstCataloguedAt == nil, "no commit ran: no day is claimed")
        scene.model.catalogStore.releaseWriteHold()
        let released = Date()
        #expect(scene.model.saveCatalogNow())
        #expect(isBetween(fresh.firstCataloguedAt, released, Date()))
        try await scene.relaunch()
        #expect(scene.model.records.first { $0.id == fresh.id }?.firstCataloguedAt == fresh.firstCataloguedAt)
    }

    @Test("role flip: a record that arrived before the session turned read-only has its day from the flip's commit; one that arrives after has none until the session writes again")
    func acrossARoleFlip() async throws {
        let scene = try CutoverScene.make("firstday_role"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        let early = try scene.freshCopy(of: .healthy, path: "/Volumes/Fixture/New/before-flip.mov")
        giveDigest(early, "e")
        scene.model.records.append(early)
        scene.model.applyReadOnlyMode(true)
        let day = try #require(early.firstCataloguedAt, "the flip commits what was accepted before it")

        let late = try scene.freshCopy(of: .healthy, path: "/Volumes/Fixture/New/after-flip.mov")
        giveDigest(late, "f")
        scene.model.records.append(late)
        _ = scene.model.saveCatalogNow()
        #expect(late.firstCataloguedAt == nil, "a viewer stores nothing, so it settles no day")
        #expect(try await scene.sqliteLoad().records.contains { $0.id == late.id } == false)

        scene.model.applyReadOnlyMode(false)
        let writable = Date()
        #expect(scene.model.saveCatalogNow())
        #expect(isBetween(late.firstCataloguedAt, writable, Date()))
        #expect(early.firstCataloguedAt == day, "the flip back does not move a day already stored")
        try await scene.relaunch()
        #expect(scene.model.records.first { $0.id == early.id }?.firstCataloguedAt == day)
        #expect(scene.model.records.first { $0.id == late.id }?.firstCataloguedAt == late.firstCataloguedAt)
    }
}
