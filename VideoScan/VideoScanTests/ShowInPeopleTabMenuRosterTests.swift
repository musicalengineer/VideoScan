// ShowInPeopleTabMenuRosterTests.swift
// GH #550 — the "Show in People tab ▸" submenu read every profile.json and
// every family file from disk each time its body was evaluated (every
// right-click on a Catalog, Archive or People row). Rule 5: no disk reads and
// no O(records) work in a SwiftUI view body.
//
// Fix: the body reads PeopleTabMenuRoster.snapshot, an in-memory projection
// re-read — off the main actor (round 2, PeopleRosterReloadTests.swift) —
// when a People-folder writer posts PeopleStoreChange.
//
//   LOGIC      the projection's order, labels and picks; one read per burst
//              of changes; a person added / removed shows / goes.
//   TRUTH      over the real (test-scratch) People folder: a saved person, a
//              pick made through the one engine and a trashed person all
//              reach the roster; the tick is what profile.json says.
//   SCALE      2,000 people, 1,000 selected rows: projection and menu body
//              inside a budget, zero reads.
//   ISOLATION  blank and shared names; an unread roster never claims "no
//              people"; two rosters on two centres do not hear each other.
//   SENSOR     the menu body performs ZERO disk reads (task-local probe on
//              both readers — RED before the fix) and its source names
//              neither reader (RED before the fix).
//   (media matrix: n/a — no media is opened.)
//
// Suites (filter by SUITE): ShowInPeopleTabMenuRosterTests,
// ShowInPeopleTabMenuSourceSensorTests

import Foundation
import os
import SwiftUI
import Testing
@testable import VideoScan

/// The reads one task made, by reader name.
private final class ReadLog: Sendable {
    private let names = OSAllocatedUnfairLock(initialState: [String]())
    func note(_ name: String) { names.withLock { $0.append(name) } }
    var all: [String] { names.withLock { $0 } }
}

/// The rows behind FakeStore. The roster's loader runs OFF the main actor
/// (round 2), so they sit behind a lock.
private final class FakeRows: Sendable {
    struct State {
        var families: [FamilyGroup] = []
        var profiles: [POIProfile] = []
        var reads = 0
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    func read() -> (families: [FamilyGroup], profiles: [POIProfile]) {
        state.withLock { $0.reads += 1; return ($0.families, $0.profiles) }
    }
}

/// A People folder held in memory, behind the roster's loader seam.
@MainActor
private final class FakeStore {
    private let rows = FakeRows()
    var families: [FamilyGroup] {
        get { rows.state.withLock { $0.families } }
        set { rows.state.withLock { $0.families = newValue } }
    }
    var profiles: [POIProfile] {
        get { rows.state.withLock { $0.profiles } }
        set { rows.state.withLock { $0.profiles = newValue } }
    }
    var reads: Int { rows.state.withLock { $0.reads } }
    let center = NotificationCenter()
    lazy var roster = PeopleTabMenuRoster(loader: { [rows] in rows.read() }, center: center)
}

@MainActor
private func eventually(timeout: Duration = .seconds(15), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

private func person(_ name: String, aliases: [String] = [], picks: [FeaturedVideo] = []) -> POIProfile {
    var p = POIProfile(name: name, referencePath: "")
    p.aliases = aliases
    p.featuredVideos = picks
    return p
}

private func record(_ name: String) -> VideoRecord {
    let r = VideoRecord()
    r.fullPath = "/Volumes/test_GH550/\(name)"
    r.filename = name
    r.directory = "/Volumes/test_GH550"
    r.sizeBytes = 4_096
    return r
}

private func pick(of rec: VideoRecord) -> FeaturedVideo {
    FeaturedVideo(recordID: rec.id, path: rec.fullPath, filename: rec.filename, contentHash: nil,
                  addedAt: Date(), fullDigest: nil, sizeBytes: rec.sizeBytes)
}

@Suite("GH #550 — the 'Show in People tab' menu reads an in-memory roster, never the disk")
@MainActor
struct ShowInPeopleTabMenuRosterTests {

    // MARK: SENSOR — RED before the fix

    /// RED before the fix: each evaluation of the body called
    /// `FamilyGroupStore.listAll()` and `POIProfile.listAll()`.
    @Test func evaluatingTheMenuBodyPerformsNoDiskRead() {
        _ = PeopleTabMenuRoster.shared            // created (and its warm-up scheduled) outside the probe
        let rec = record("clip.mov")
        let log = ReadLog()
        PeopleStoreReads.$probe.withValue({ log.note($0) }) {
            for _ in 0..<25 { _ = ShowInPeopleTabMenu(records: [rec]).body }
        }
        #expect(log.all.isEmpty, "the menu body read the People folder \(log.all.count) time(s): \(Set(log.all).sorted())")
    }

    /// The probe itself works: both readers report to it (so the zero above
    /// is a measurement, not a dead seam).
    @Test func theProbeSeesBothReaders() {
        let log = ReadLog()
        PeopleStoreReads.$probe.withValue({ log.note($0) }) {
            _ = PeopleTabMenuRoster.diskLoader()
        }
        #expect(log.all.sorted() == ["FamilyGroupStore.listAll", "POIProfile.listAll"])
    }

    // MARK: LOGIC

    @Test func theProjectionIsTheMenusRowsInTheMenusOrder() async {
        let clip = record("a.mov")
        let store = FakeStore()
        store.families = [FamilyGroup(name: "Hudson Family", featuredVideos: [pick(of: clip)])]
        store.profiles = [person("zed"), person("richard", aliases: ["Dad"]), person("amy", picks: [pick(of: clip)])]
        #expect(!store.roster.snapshot.isLoaded)
        await store.roster.reload()

        let snap = store.roster.snapshot
        #expect(snap.isLoaded)
        #expect(snap.people.map(\.label) == ["amy", "Dad", "zed"], "by display name, case-insensitive")
        #expect(snap.people.map(\.uuid) == [store.profiles[2].uuid, store.profiles[1].uuid, store.profiles[0].uuid])
        #expect(snap.families.map(\.name) == ["Hudson Family"])
        #expect(FeaturedVideos.isFeatured(clip, in: snap.people[0].featuredVideos))
        #expect(!FeaturedVideos.isFeatured(clip, in: snap.people[1].featuredVideos))
        #expect(FeaturedVideos.isFeatured(clip, in: snap.families[0].featuredVideos))
    }

    @Test func readingTheSnapshotNeverReadsTheStore() async {
        let store = FakeStore()
        store.profiles = [person("amy")]
        await store.roster.reload()
        for _ in 0..<1_000 { _ = store.roster.snapshot.people.count }
        #expect(store.reads == 1)
        #expect(store.roster.loads == 1)
    }

    @Test func aPersonAddedThenRemovedShowsThenGoes() async {
        let store = FakeStore()
        store.profiles = [person("amy")]
        await store.roster.reload()
        #expect(store.roster.snapshot.people.map(\.label) == ["amy"])

        let bob = person("bob")
        store.profiles.append(bob)
        #expect(store.roster.snapshot.people.count == 1, "nothing is read until the store says it changed")
        PeopleStoreChange.post(to: store.center)
        #expect(await eventually { store.roster.snapshot.people.map(\.label) == ["amy", "bob"] })

        store.profiles.removeAll { $0.uuid == bob.uuid }
        store.families = [FamilyGroup(name: "Hudson Family")]
        PeopleStoreChange.post(to: store.center)
        #expect(await eventually { store.roster.snapshot.people.map(\.label) == ["amy"] })
        #expect(store.roster.snapshot.families.map(\.name) == ["Hudson Family"])
        #expect(store.reads == 3, "one read per change, none in between")
    }

    /// A drag-reorder saves every profile: 200 posts in one main-actor turn
    /// are one read, and posts from other threads are heard.
    @Test func aBurstOfChangesIsOneRead() async {
        let store = FakeStore()
        store.profiles = [person("amy")]
        await store.roster.reload()
        for _ in 0..<200 { PeopleStoreChange.post(to: store.center) }
        #expect(await eventually { store.reads == 2 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(store.reads == 2, "a burst collapsed into one read")

        let center = store.center
        await Task.detached { PeopleStoreChange.post(to: center) }.value
        #expect(await eventually { store.reads == 3 }, "a change posted off the main thread is heard")
    }

    @Test func warmReadsOnceAndOnlyUntilLoaded() async {
        let store = FakeStore()
        store.profiles = [person("amy")]
        store.roster.warm()
        store.roster.warm()
        #expect(store.reads == 0, "warm never reads on the caller's stack")
        #expect(await eventually { store.roster.snapshot.isLoaded })
        store.roster.warm()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(store.reads == 1)
    }

    // MARK: TRUTH — the real readers and writers, over the test-scratch People folder

    @Test func aSavedPersonAPickAndATrashedPersonReachTheRoster() async throws {
        let roster = PeopleTabMenuRoster()        // disk loader, the default centre
        await roster.reload()
        let name = "GH550\(UUID().uuidString.prefix(8))"
        let profile = POIProfile(name: name, referencePath: "")
        #expect(!roster.snapshot.people.contains { $0.uuid == profile.uuid })

        try profile.save()
        #expect(await eventually { roster.snapshot.people.contains { $0.uuid == profile.uuid } },
                "a saved person never reached the menu's roster")
        #expect(roster.snapshot.people.first { $0.uuid == profile.uuid }?.label == name)

        // The pick goes through the one engine; the tick is what the file says.
        let clip = record("\(name).mov")
        #expect(FeaturedVideos.set([clip], on: true, for: profile.uuid))
        #expect(await eventually {
            roster.snapshot.people.first { $0.uuid == profile.uuid }.map { FeaturedVideos.isFeatured(clip, in: $0.featuredVideos) } == true
        }, "a pick never reached the menu's roster")
        let onDisk = try #require(POIProfile.listAll().first { $0.uuid == profile.uuid })
        #expect(roster.snapshot.people.first { $0.uuid == profile.uuid }?.featuredVideos == onDisk.featuredVideos)

        #expect(FeaturedVideos.set([clip], on: false, for: profile.uuid))
        #expect(await eventually {
            roster.snapshot.people.first { $0.uuid == profile.uuid }?.featuredVideos.isEmpty == true
        })

        try POIProfile.delete(uuid: profile.uuid, displayName: name)
        #expect(await eventually { !roster.snapshot.people.contains { $0.uuid == profile.uuid } },
                "a trashed person stayed in the menu's roster")
    }

    @Test func aSavedFamilyAndItsPickReachTheRoster() async throws {
        let roster = PeopleTabMenuRoster()
        await roster.reload()
        let family = FamilyGroup(name: "GH550 Family \(UUID().uuidString.prefix(8))")
        try FamilyGroupStore.save(family)
        #expect(await eventually { roster.snapshot.families.contains { $0.uuid == family.uuid } })

        let clip = record("family-\(family.uuid.uuidString.prefix(6)).mov")
        #expect(FeaturedVideos.set([clip], on: true, forFamily: family.uuid))
        #expect(await eventually {
            roster.snapshot.families.first { $0.uuid == family.uuid }.map { FeaturedVideos.isFeatured(clip, in: $0.featuredVideos) } == true
        })
    }

    // MARK: ISOLATION

    @Test func blankAndSharedNamesStillGetALabelEach() async {
        let store = FakeStore()
        store.profiles = [person("   "), person("richard"), person("richard")]
        await store.roster.reload()
        let labels = store.roster.snapshot.people.map(\.label)
        #expect(labels.count == 3)
        #expect(labels.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(Set(labels).count == 3, "two people with one name are told apart: \(labels)")
        #expect(Set(labels) == Set(PersonPickerNames.labels(store.profiles).values), "the one label rule")
        #expect(labels.contains("Unnamed person"))
    }

    @Test func twoRostersOnTwoCentresDoNotHearEachOther() async {
        let a = FakeStore(), b = FakeStore()
        await a.roster.reload()
        await b.roster.reload()
        a.profiles = [person("amy")]
        PeopleStoreChange.post(to: a.center)
        #expect(await eventually { a.roster.snapshot.people.count == 1 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(b.reads == 1, "a change on another centre reached this roster")
        #expect(b.roster.snapshot.people.isEmpty)
    }

    /// A roster nobody has read yet: the menu still draws, reads nothing and
    /// starts no read of its own — and the snapshot does not claim an empty
    /// People tab (`isLoaded` is what the body's "No people" line waits for).
    @Test func anUnreadRosterDrawsWithoutReadingOrClaimingNobody() async {
        let store = FakeStore()
        store.profiles = [person("amy")]
        let log = ReadLog()
        PeopleStoreReads.$probe.withValue({ log.note($0) }) {
            for _ in 0..<10 { _ = ShowInPeopleTabMenu(records: [record("a.mov")], roster: store.roster).body }
        }
        try? await Task.sleep(for: .milliseconds(300))
        #expect(log.all.isEmpty)
        #expect(store.reads == 0, "drawing the menu must not start a read")
        #expect(!store.roster.snapshot.isLoaded)
        #expect(store.roster.snapshot.people.isEmpty)
    }

    // MARK: SCALE

    /// 2,000 people on the roster and 1,000 rows selected: drawing the menu
    /// and working out every tick stays inside a budget, with no read.
    @Test func aLargeRosterAndSelectionDrawInsideTheBudgetWithNoRead() async {
        let selection = (0..<1_000).map { record("clip\($0).mov") }
        let store = FakeStore()
        store.profiles = (0..<2_000).map { index in
            person("person \(index)", picks: index % 2 == 0 ? selection.prefix(10).map(pick(of:)) : [])
        }
        store.families = (0..<200).map { FamilyGroup(name: "Family \($0)") }
        await store.roster.reload()
        let log = ReadLog()
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        var ticked = 0
        let elapsed = clock.measure {
            PeopleStoreReads.$probe.withValue({ log.note($0) }) {
                _ = ShowInPeopleTabMenu(records: selection, roster: store.roster).body
                for person in store.roster.snapshot.people
                where ShowInPeopleTabMenu.allFeatured(Array(selection.prefix(10)), in: person.featuredVideos) {
                    ticked += 1
                }
                for person in store.roster.snapshot.people {
                    _ = ShowInPeopleTabMenu.allFeatured(selection, in: person.featuredVideos)
                }
            }
        }
        #expect(ticked == 1_000, "every second person has all ten picks")
        #expect(log.all.isEmpty)
        #expect(store.reads == 1)
        expectWithinTimingBudget("Show in People tab menu, 2,000 people x 1,000 selected rows", measured: elapsed,
                                 budget: .seconds(2), loadBefore: loadBefore)
    }

    @Test func theTickIsEverySelectedVideoOnThePage() {
        let a = record("a.mov"), b = record("b.mov")
        #expect(ShowInPeopleTabMenu.allFeatured([a, b], in: [pick(of: a), pick(of: b)]))
        #expect(!ShowInPeopleTabMenu.allFeatured([a, b], in: [pick(of: a)]))
        #expect(!ShowInPeopleTabMenu.allFeatured([], in: [pick(of: a)]), "nothing selected is never ticked")
    }

    @Test func twoThousandPeopleProjectInsideTheBudget() {
        let profiles = (0..<2_000).map { person("person \($0 % 1_500)") }   // 500 shared names
        let families = (0..<200).map { FamilyGroup(name: "Family \($0)") }
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        var snap = PeopleTabMenuRoster.Snapshot()
        let elapsed = clock.measure { snap = PeopleTabMenuRoster.project(families: families, profiles: profiles) }
        #expect(snap.people.count == 2_000)
        #expect(snap.families.count == 200)
        expectWithinTimingBudget("People-tab menu roster, 2,000 people", measured: elapsed,
                                 budget: .seconds(2), loadBefore: loadBefore)
    }
}

@Suite("GH #550 — source sensor: the 'Show in People tab' menu body names no disk reader")
struct ShowInPeopleTabMenuSourceSensorTests {

    /// RED before the fix: the body named both `listAll()` readers.
    @Test func theMenuBodyNamesNeitherReader() throws {
        let code = try SourceTree.strippingComments(SourceTree.appSource(named: "FeaturedVideos.swift"))
        let start = try #require(code.range(of: "struct ShowInPeopleTabMenu"))
        let end = try #require(code.range(of: "static func addToNewFamily", range: start.upperBound..<code.endIndex))
        let menu = String(code[start.lowerBound..<end.lowerBound])
        #expect(menu.contains("var body: some View"), "the sensor must be reading the menu's body")
        for reader in ["listAll(", "FamilyGroupStore.load(", "POIProfile.load(", "FileManager", "contentsOf"] {
            #expect(!menu.contains(reader), "ShowInPeopleTabMenu's body names a disk reader: \(reader)")
        }
        #expect(menu.contains("roster.snapshot"), "the body reads the in-memory roster")
    }

    // Every writer posts: PeopleStoreWriterSensorTests
    // (PeopleRosterReloadTests.swift) — every app file that writes under the
    // People folder, not a count in five named files.
}
