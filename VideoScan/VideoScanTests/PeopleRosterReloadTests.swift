// PeopleRosterReloadTests.swift
// GH #550, round 2 — adopted from the independent review of 0fed5a270
// (.scratch/review/ReviewGH550Tests.swift; 5 tests, 3 red).
//
// The round-1 roster took the disk read out of the menu BODY but left it on
// the main actor: one synchronous whole-folder read after every People write
// and every app activation (102 ms median at 300 profiles, Debug), one read
// PER write when the writes were a few ms apart, and the Catalog row's own
// People menu still read every profile.json when it was drawn.
//
// Fix under test: the read runs off the main actor; one read in flight; a
// change heard while one runs owes exactly one more; a settle window collapses
// writes a few ms apart; the Catalog People menu reads the same roster.
//
//   LOGIC      one read in flight, the last change is never dropped, a stale
//              read never replaces a newer one, warm does not wait.
//   TRUTH      the Catalog menu's options from the roster are the options the
//              old disk read gave (names, order, namesakes told apart); a
//              stale row for a trashed person writes nothing.
//   SCALE      300 people on disk: the main actor is not blocked by the read.
//   ISOLATION  each roster on a centre and a store of its own.
//   SENSOR     the Catalog People menu names no reader; every app file that
//              writes under the People folder posts PeopleStoreChange.
//   (media matrix: n/a — no media is opened.)
//
// Suites (filter by SUITE): PeopleRosterReloadTests,
// PeopleStoreWriterSensorTests

import Foundation
import os
import Testing
@testable import VideoScan

/// A People folder held in memory that any thread may read: the roster's
/// loader runs off the main actor.
private final class LockedStore: Sendable {
    private struct State {
        var profiles: [POIProfile] = []
        var reads = 0
        var readOnMainThread = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var reads: Int { state.withLock { $0.reads } }
    var everReadOnMainThread: Bool { state.withLock { $0.readOnMainThread } }
    func add(_ profile: POIProfile) { state.withLock { $0.profiles.append(profile) } }

    func read() -> (families: [FamilyGroup], profiles: [POIProfile]) {
        let onMain = Thread.isMainThread
        return state.withLock {
            $0.reads += 1
            if onMain { $0.readOnMainThread = true }
            return ([], $0.profiles)
        }
    }
}

/// Holds the roster's loader inside the read until released, and counts how
/// many reads were inside at once. (C++: a condition variable and two counters.)
private final class Gate: Sendable {
    private struct State { var held = false; var inside = 0; var entered = 0; var mostAtOnce = 0 }
    private let condition = NSCondition()
    private nonisolated(unsafe) var state = State()         // guarded by `condition`

    private func locked<T>(_ body: (inout State) -> T) -> T {
        condition.lock(); defer { condition.unlock() }
        return body(&state)
    }
    var inside: Int { locked { $0.inside } }
    var entered: Int { locked { $0.entered } }
    var mostAtOnce: Int { locked { $0.mostAtOnce } }
    func hold() { locked { $0.held = true } }
    func release() { locked { $0.held = false }; condition.broadcast() }
    func enter() {
        condition.lock()
        state.inside += 1; state.entered += 1
        state.mostAtOnce = max(state.mostAtOnce, state.inside)
        while state.held { condition.wait() }
        condition.unlock()
    }
    func leave() { locked { $0.inside -= 1 } }
}

/// A Sendable stopwatch slot (the loader times itself off the main actor).
private final class DurationBox: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: Duration.zero)
    func set(_ duration: Duration) { value.withLock { $0 = duration } }
    var duration: Duration { value.withLock { $0 } }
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

@Suite("GH #550 — the roster reload: off the main actor, one read in flight, no change dropped", .serialized)
@MainActor
struct PeopleRosterReloadTests {

    // MARK: SCALE — RED before the fix

    /// RED before the fix: `reload()` ran the loader synchronously on the
    /// main actor.
    @Test func theLoaderNeverRunsOnTheMainThread() async {
        let store = LockedStore()
        store.add(POIProfile(name: "amy", referencePath: ""))
        let center = NotificationCenter()
        let roster = PeopleTabMenuRoster(loader: { store.read() }, center: center)
        PeopleStoreChange.post(to: center)
        #expect(await eventually { roster.snapshot.people.count == 1 })
        #expect(store.reads >= 1)
        #expect(!store.everReadOnMainThread, "the People folder was read on the main thread")
    }

    /// The reviewer's `reloadingThreeHundredPeopleFitsInOneFrame`, asked the
    /// way that matters: while 300 people are read from disk, how long is
    /// the MAIN ACTOR held? RED before the fix (held for the whole read).
    ///
    /// The loader is the real disk read plus a pad to 400 ms ("a slow
    /// disk"), so the hard assertion is a ratio that load cannot blur: the
    /// longest main-actor stall is under a quarter of the read. The absolute
    /// figure (one 60 Hz frame) goes through TimingBudget — house rule.
    @Test func theMainActorIsNotBlockedWhileThreeHundredPeopleAreRead() async throws {
        let tag = "RV550\(UUID().uuidString.prefix(6))"
        var made: [POIProfile] = []
        defer { for p in made { try? FileManager.default.removeItem(at: POIStorage.folder(for: p)) } }
        for index in 0..<300 {
            var p = POIProfile(name: "\(tag) person \(index)", referencePath: "")
            p.aliases = ["Alias \(index)", "Nick \(index)"]
            p.featuredVideos = (0..<10).map {
                FeaturedVideo(recordID: UUID(), path: "/Volumes/test_RV550/dir/clip-\(index)-\($0).mov",
                              filename: "clip-\(index)-\($0).mov", contentHash: "v1:abcdef0123456789",
                              addedAt: Date(), fullDigest: String(repeating: "a", count: 64), sizeBytes: 1_234_567)
            }
            try p.save(writingFeaturedVideos: true)
            made.append(p)
        }
        try? await Task.sleep(for: .milliseconds(400))      // the saves' own posts settle elsewhere

        let readTook = DurationBox()
        let center = NotificationCenter()
        let roster = PeopleTabMenuRoster(loader: {
            let clock = ContinuousClock()
            let start = clock.now
            let loaded = (families: FamilyGroupStore.listAll(), profiles: POIProfile.listAll())
            let spent = clock.now - start
            if spent < .milliseconds(400) { Thread.sleep(forTimeInterval: 0.4 - spent.seconds) }
            readTook.set(clock.now - start)
            return loaded
        }, center: center)

        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        PeopleStoreChange.post(to: center)
        var longestStall = Duration.zero
        var last = clock.now
        let deadline = clock.now + .seconds(30)
        while !roster.snapshot.isLoaded, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
            let now = clock.now
            longestStall = max(longestStall, now - last)
            last = now
        }
        #expect(roster.snapshot.isLoaded)
        let mine = Set(made.map(\.uuid))
        #expect(roster.snapshot.people.filter { mine.contains($0.uuid) }.count == 300)
        let read = readTook.duration
        print("GH550 reload: 300 people read in \(read); longest main-actor stall \(longestStall)")
        #expect(read >= .milliseconds(400))
        #expect(longestStall * 4 < read,
                "one roster reload held the main actor for \(longestStall) of a \(read) read")
        expectWithinTimingBudget("main-actor stall while the roster reads 300 people", measured: longestStall,
                                 budget: .milliseconds(16), loadBefore: loadBefore)
    }

    // MARK: LOGIC — RED before the fix

    /// The reviewer's test. RED before the fix: 50 writes 4 ms apart (a
    /// background job) were 50 whole-folder reads. Now a handful — and the
    /// roster ends on what the store holds: the LAST write is not dropped.
    @Test func writesAFewMillisecondsApartAreNotOneReadEach() async {
        let store = LockedStore()
        let center = NotificationCenter()
        let roster = PeopleTabMenuRoster(loader: { store.read() }, center: center)
        PeopleStoreChange.post(to: center)
        #expect(await eventually { roster.snapshot.isLoaded })
        let before = store.reads

        await Task.detached {
            for index in 0..<50 {
                store.add(POIProfile(name: "person \(index)", referencePath: ""))
                PeopleStoreChange.post(to: center)
                try? await Task.sleep(for: .milliseconds(4))
            }
        }.value
        #expect(await eventually { roster.snapshot.people.count == 50 }, "the last write never reached the roster")
        try? await Task.sleep(for: .milliseconds(300))
        let extra = store.reads - before
        print("GH550 burst: 50 posts 4 ms apart -> \(extra) reads")
        #expect(extra >= 1)
        #expect(extra <= 5, "50 writes 4 ms apart cost \(extra) whole-folder reads")
        #expect(roster.snapshot.people.count == 50, "the roster's final snapshot is not what the store holds")
    }

    /// A change heard WHILE a read runs: that read may have missed it, so
    /// exactly one more read follows — however many changes arrived — and
    /// the roster ends on the last one. Never two reads at once.
    @Test func changesDuringAReadOweExactlyOneMoreReadAndTheLastOneIsNotDropped() async {
        let store = LockedStore()
        let gate = Gate()
        let center = NotificationCenter()
        let roster = PeopleTabMenuRoster(loader: {
            gate.enter()
            defer { gate.leave() }
            return store.read()
        }, center: center, settle: .milliseconds(20))

        gate.hold()
        roster.warm()
        #expect(await eventually { gate.inside == 1 }, "the first read never started")
        for index in 0..<25 {                       // 25 writes land while the read is stuck
            store.add(POIProfile(name: "late \(index)", referencePath: ""))
            PeopleStoreChange.post(to: center)
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(gate.entered == 1, "a second read started while one was in flight")
        gate.release()

        #expect(await eventually { roster.snapshot.people.count == 25 }, "the last change was dropped")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(gate.entered == 2, "25 changes during one read are one more read, not \(gate.entered - 1)")
        #expect(gate.mostAtOnce == 1, "two reads ran at once")
        #expect(roster.loads == 2)
    }

    /// A read that finishes late must never replace a newer snapshot: a
    /// snapshot is published only when its stamp is newer than the one shown.
    @Test func aStaleReadNeverReplacesANewerSnapshot() async {
        let store = LockedStore()
        let roster = PeopleTabMenuRoster(loader: { store.read() }, center: NotificationCenter())
        await roster.reload()                                           // stamp 1: nobody
        let newer = PeopleTabMenuRoster.project(families: [], profiles: [POIProfile(name: "new", referencePath: "")])
        let older = PeopleTabMenuRoster.project(families: [], profiles: [POIProfile(name: "old", referencePath: "")])
        roster.publish(newer, stamp: 7)
        #expect(roster.snapshot == newer)
        roster.publish(older, stamp: 3)
        #expect(roster.snapshot == newer, "an older read replaced a newer snapshot")
        roster.publish(older, stamp: 7)
        #expect(roster.snapshot == newer, "a read no newer than the one shown replaced it")
        roster.publish(older, stamp: 8)
        #expect(roster.snapshot == older)
    }

    /// The first read does not wait for the settle window (a right-click
    /// just after launch), and never runs on the caller's stack; `reload()`
    /// returns only once the store as it is now is on show.
    @Test func warmAndReloadDoNotWaitForTheSettleWindow() async {
        let store = LockedStore()
        store.add(POIProfile(name: "amy", referencePath: ""))
        let roster = PeopleTabMenuRoster(loader: { store.read() }, center: NotificationCenter(), settle: .seconds(60))
        roster.warm()
        roster.warm()
        #expect(store.reads == 0, "warm read on the caller's stack")
        #expect(await eventually(timeout: .seconds(10)) { roster.snapshot.isLoaded }, "warm waited for the settle window")
        #expect(store.reads == 1)

        store.add(POIProfile(name: "bob", referencePath: ""))
        await roster.reload()
        #expect(roster.snapshot.people.count == 2, "reload returned before its read was on show")
        #expect(!store.everReadOnMainThread)
    }

    // MARK: TRUTH

    /// What the Catalog row's People menu shows is what it showed when it
    /// read the disk itself: `PersonPickerNames.options(POIProfile.listAll())`
    /// — same people, same ORDER, same labels (namesakes told apart), same
    /// tag names, same spellings, same help. Namesakes with and without a
    /// birth year, a nickname, a nickname two people share and the "Family"
    /// wildcard are all in the fixture.
    @Test func theCatalogMenusOptionsAreExactlyWhatTheDiskReadGave() async throws {
        let tag = "RV550opt\(UUID().uuidString.prefix(6))"
        func birth(_ year: Int) -> Date {
            TreeIdentityDeriver.utcCalendar.date(from: DateComponents(year: year, month: 6, day: 15)) ?? .distantPast
        }
        var fixture: [POIProfile] = [
            POIProfile(name: "\(tag) richard", referencePath: "", birthdate: birth(1932)),
            POIProfile(name: "\(tag) richard", referencePath: "", birthdate: birth(1961)),
            POIProfile(name: "\(tag) timothy", referencePath: ""),
            POIProfile(name: "\(tag) timothy", referencePath: ""),
            POIProfile(name: "\(tag) zed", referencePath: ""),
            POIProfile(name: "\(tag) amy", referencePath: ""),
            POIProfile(name: "\(tag) donna", referencePath: ""),
        ]
        fixture[4].aliases = ["\(tag) Zee", "Family"]
        fixture[5].aliases = ["\(tag) shared"]
        fixture[6].aliases = ["\(tag) shared"]

        // Pure: any list, the same answer, in the list's own order.
        let pure = PeopleTabMenuRoster.project(families: [], profiles: fixture).pickerOptions
        Self.expectSameOptions(pure, PersonPickerNames.options(fixture))
        #expect(pure.map(\.id) == fixture.map(\.uuid), "the menu's order is the list's order, not the sorted one")
        #expect(Set(pure.map(\.label)).count == fixture.count, "namesakes are told apart: \(pure.map(\.label))")
        #expect(pure.filter { $0.label.contains("(b. 19") }.count == 2)
        // The two Timothys (no birth year) and the two who share a nickname
        // (the display name is the first alias) are numbered.
        #expect(pure.filter { $0.label.contains("(person ") }.count == 4)

        // Over the real (test-scratch) People folder, through the real read.
        defer { for p in fixture { try? FileManager.default.removeItem(at: POIStorage.folder(for: p)) } }
        for profile in fixture { try profile.save() }
        let roster = PeopleTabMenuRoster()
        await roster.reload()
        let mine = Set(fixture.map(\.uuid))
        let old = PersonPickerNames.options(POIProfile.listAll()).filter { mine.contains($0.id) }
        let new = roster.snapshot.pickerOptions.filter { mine.contains($0.id) }
        #expect(new.count == fixture.count)
        Self.expectSameOptions(new, old)
    }

    private static func expectSameOptions(_ new: [PersonPickerNames.Option], _ old: [PersonPickerNames.Option],
                                          sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(new.map(\.id) == old.map(\.id), "same people, same order", sourceLocation: sourceLocation)
        #expect(new.map(\.label) == old.map(\.label), "same labels", sourceLocation: sourceLocation)
        #expect(new.map(\.tagName) == old.map(\.tagName), "same tag names", sourceLocation: sourceLocation)
        #expect(new.map(\.uniqueKeys) == old.map(\.uniqueKeys), "same spellings", sourceLocation: sourceLocation)
        #expect(new.map(\.help) == old.map(\.help), "same help", sourceLocation: sourceLocation)
        #expect(new == old, sourceLocation: sourceLocation)
    }

    /// An unread roster offers no tag toggles and does not claim an empty
    /// People database; reading its options reads no disk.
    @Test func readingTheOptionsReadsNoDisk() async {
        let store = LockedStore()
        store.add(POIProfile(name: "amy", referencePath: ""))
        let roster = PeopleTabMenuRoster(loader: { store.read() }, center: NotificationCenter())
        #expect(roster.snapshot.pickerOptions.isEmpty)
        #expect(!roster.snapshot.isLoaded, "an unread roster must not let the menu say 'No people'")
        await roster.reload()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        PeopleStoreReads.$probe.withValue({ _ in reads.withLock { $0 += 1 } }) {
            for _ in 0..<1_000 { _ = roster.snapshot.pickerOptions.count }
        }
        #expect(reads.withLock { $0 } == 0)
        #expect(store.reads == 1)
        #expect(roster.snapshot.pickerOptions.map(\.label) == ["amy"])
    }

    /// The reviewer's confirmation (green before and after): a stale row for
    /// a person trashed since the snapshot cannot write — every write
    /// re-reads its target from disk by uuid.
    @Test func aStaleRowForATrashedPersonWritesNothing() throws {
        let profile = POIProfile(name: "RV550ghost\(UUID().uuidString.prefix(6))", referencePath: "")
        try profile.save()
        let stale = PeopleTabMenuRoster.project(families: [], profiles: [profile])
        try POIProfile.delete(uuid: profile.uuid, displayName: profile.name)
        let rec = VideoRecord()
        rec.fullPath = "/Volumes/test_RV550/ghost.mov"; rec.filename = "ghost.mov"; rec.sizeBytes = 1
        let row = try #require(stale.people.first)
        #expect(FeaturedVideos.set([rec], on: true, for: row.uuid) == false)
        #expect(!FileManager.default.fileExists(atPath: POIStorage.folder(forUUID: row.uuid).path),
                "a pick on a stale row re-created a trashed person's folder")
        // A stale UNTICKED row for a video already on the page adds no duplicate.
        let live = POIProfile(name: "RV550live\(UUID().uuidString.prefix(6))", referencePath: "")
        try live.save()
        defer { try? FileManager.default.removeItem(at: POIStorage.folder(for: live)) }
        #expect(FeaturedVideos.set([rec], on: true, for: live.uuid))
        #expect(FeaturedVideos.set([rec], on: true, for: live.uuid))
        #expect(POIProfile.listAll().first { $0.uuid == live.uuid }?.featuredVideos.count == 1)
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

@Suite("GH #550 — source sensors: the Catalog People menu reads no disk; every People-folder writer posts")
struct PeopleStoreWriterSensorTests {

    /// The reviewer's test. RED before the fix: the Catalog row's "People"
    /// menu — the PARENT of the fixed submenu — called POIProfile.listAll()
    /// in its view builder, so every Catalog right-click still read every
    /// profile.json.
    @Test func theCatalogPeopleMenuThatHostsTheSubmenuReadsNoDiskEither() throws {
        let code = try SourceTree.strippingComments(SourceTree.appSource(named: "CatalogRowContextMenu+Organize.swift"))
        let start = try #require(code.range(of: "func peopleMenu(selectedRecs"))
        let end = try #require(code.range(of: "ShowInPeopleTabMenu(records: selectedRecs)", range: start.upperBound..<code.endIndex))
        let menu = String(code[start.lowerBound..<end.upperBound])
        #expect(!menu.contains("listAll("), "the Catalog People menu still reads the People folder when it is drawn")
        #expect(menu.contains("roster.pickerOptions"), "the Catalog People menu shows the roster's options")
        for reader in ["POIProfile.load(", "FileManager", "contentsOf"] {
            #expect(!menu.contains(reader), "the Catalog People menu names a disk reader: \(reader)")
        }
    }

    /// GH #564. RED before the fix: the Inspector's Family Tags picker
    /// (`people`, read from body) was `PersonPickerNames.options(POIProfile.listAll())`.
    @Test func theInspectorFamilyTagsPickerReadsTheRosterNotTheDisk() throws {
        let code = try SourceTree.strippingComments(SourceTree.appSource(named: "InspectorFamilyTagsView.swift"))
        let start = try #require(code.range(of: "struct InspectorFamilyTagsView"))
        let view = String(code[start.lowerBound...])
        #expect(view.contains("var body: some View"), "the sensor must be reading the view")
        for reader in ["listAll(", "POIProfile.load(", "FamilyGroupStore.load(", "FileManager", "contentsOf"] {
            #expect(!view.contains(reader), "InspectorFamilyTagsView names a disk reader: \(reader)")
        }
        #expect(view.contains("PeopleTabMenuRoster.shared"), "the picker reads the in-memory roster")
        #expect(view.contains("snapshot.pickerOptions"), "the picker shows the roster's options")
    }

    // MARK: every writer posts

    /// What says "this code is working under the People folder".
    static let storeNames = [
        "\"profile.json\"", "\"POI\"", "POIStorage.storeDir", "POIStorage.folder(", "POIStorage.profileURL(",
        "POIStorage.poiFolders(", "POIStorage.allPOIFolders(", "FamilyGroupStore.directory",
    ]
    /// The file-system write primitives.
    static let writeVerbs = [".write(to:", "moveItem(", "copyItem(", "trashItem(", "removeItem(", "replaceItem"]

    /// A file that names the People folder AND a write primitive but posts
    /// nothing, with why that is right. The roster shows names, labels and
    /// picks (profile.json, family files): a photo copied into a person's
    /// folder changes none of them.
    static let exempt: [String: String] = [
        "BundleExporter.swift": "copies OUT of the People folder into a bundle; the store is only read",
        "GauntletSeams.swift": "test seam: copies reference photos into a person's folder; no profile.json",
        "IdentifyFamilyModel.swift": "copies face crops (photos); a new person's profile.json goes through POIProfile.save, which posts",
        "PersonEditSheet.swift": "adds / trashes reference photos; the profile goes through POIProfile.save, which posts",
        "POIProfileFileStore.swift": "the staging under POIProfile.save: profile.json is written by the caller's closure (POIProfile.write, which posts)",
    ]

    /// Replaces round 1's "N posts in five named files": every app source
    /// file that names the People folder and a file-system write primitive
    /// must post PeopleStoreChange, or be listed above with the reason. A new
    /// writer in a new file fails here until it posts (or is explained).
    /// File granularity — it cannot see WHICH function in a posting file
    /// forgot; the truth tests cover the writers' paths.
    @Test func everyFileThatWritesUnderThePeopleFolderPostsTheChange() throws {
        var writers: [String] = []
        for source in SourceTree.appSources {
            let name = source.url.lastPathComponent
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            guard Self.storeNames.contains(where: { code.contains($0) }),
                  Self.writeVerbs.contains(where: { code.contains($0) }) else { continue }
            writers.append(name)
            let posts = code.contains("PeopleStoreChange.post(")
            if let reason = Self.exempt[name] {
                #expect(!posts, "\(name) posts now — take it off the exempt list (\(reason))")
            } else {
                #expect(posts, "\(name) writes under the People folder and never posts PeopleStoreChange")
            }
        }
        // The sensor is reading the tree: the known writers are all seen.
        for known in ["PersonFinderTypes.swift", "POIStorage.swift", "FamilyGroup.swift", "BundleImporter.swift", "CatalogSync.swift"] {
            #expect(writers.contains(known), "\(known) is no longer recognised as a People-folder writer")
        }
        for name in Self.exempt.keys {
            #expect(writers.contains(name), "\(name) is exempt but no longer writes under the People folder")
        }
    }
}
