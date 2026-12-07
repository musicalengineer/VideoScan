//
//  PeopleTabMenuRoster.swift
//  VideoScan
//
//  GH #550 — the "Show in People tab ▸" submenu (FeaturedVideos.swift) and
//  the Catalog row's "People ▸" menu that hosts it read every profile.json
//  and every family file from disk each time they were drawn: every
//  right-click on a Catalog, Archive or People row. Rule 5: no disk reads and
//  no O(records) work in a SwiftUI view body — and none on the main actor.
//
//  SHAPE
//    PeopleStoreChange   one notification every People-folder writer posts
//                        after it has written (the store has no single owner
//                        object: profiles and families are files).
//    PeopleTabMenuRoster the menus' in-memory projection. It reads the People
//                        folder when the store changed — never when a menu is
//                        drawn, never on the main actor — and publishes slim
//                        rows the bodies only read.
//    PeopleStoreReads    a task-local probe on the two disk readers, so a
//                        test can PROVE a body performed zero reads.
//
//  C++ analogy: an observer-refreshed cache with a worker thread. The writers
//  call `notify_changed()`; the worker re-reads and hands the UI thread a
//  finished vector to swap in; the paint path only dereferences it.
//
//  THE READ (round 2). The whole-folder read was 102 ms at 300 profiles
//  (Debug), on the main actor after every write and every activation. Now:
//    - it runs in a detached task; the main actor only swaps the result in;
//    - ONE read is in flight at a time (`draining`);
//    - every change bumps `changes`; a read is stamped with the count when it
//      STARTS. A change heard while a read runs leaves `published < changes`,
//      so exactly one more read follows it: the last change is never dropped;
//    - a snapshot is published only if its stamp is newer than the one on
//      show, so a stale read can never replace a newer snapshot;
//    - a read waits until the store has been quiet for one `settle`
//      (100 ms), and at most five of them, after the change that asked for
//      it: a job writing every few ms is one read when it stops (or two a
//      second while it runs), not one per write. The first read (`warm`)
//      does not wait.
//
//  FRESHNESS. A change made by this process reaches the roster through
//  PeopleStoreChange: profile.json's one writer, the People trash and its
//  undo, the family writers, a bundle import and a viewer's sync swap. A
//  change made behind the app's back (a file edited in Finder) is picked up
//  when the app next becomes active. The snapshot trails a lone write by one
//  settle plus one read (~0.1–0.2 s), and a stream of writes by at most
//  0.5 s plus one read. Every write still reloads its target
//  from disk first (FeaturedVideos.set), so a stale tick can never become a
//  wrong write.
//
//  MEMORY (worst case). One row per person and per family: a uuid, a label
//  and that page's picks (a pick is ~300 bytes; a page holds ~10), plus one
//  tag-picker option per person (a label and a few lowercased spellings,
//  ~200 bytes). 200 people + 50 families at 15 picks each is ~1.2 MB at the
//  very most; Rick's real store (a few dozen people) is tens of KB. One
//  snapshot is held, replaced on reload; while a read runs, the decoded
//  profiles it is projecting exist once more, off the main actor, and are
//  freed when it ends. Nothing accumulates.
//

import AppKit
import Combine
import Foundation

/// "Something under the People folder was written." Posted AFTER the write,
/// from whatever thread did it. Carries no payload: a listener re-reads.
enum PeopleStoreChange {
    static let notification = Notification.Name("VideoScan.peopleStoreChanged")

    static func post(to center: NotificationCenter = .default) {
        center.post(name: notification, object: nil)
    }
}

/// Test seam: counts the whole-folder disk reads (`POIProfile.listAll()`,
/// `FamilyGroupStore.listAll()`) made by the CURRENT TASK. Task-local, so a
/// test sees only its own reads however many suites share the process.
/// nil in production: one task-local lookup per read, nothing else.
/// C++ analogy: a scoped thread_local hook pointer.
enum PeopleStoreReads {
    @TaskLocal static var probe: (@Sendable (String) -> Void)?

    static func note(_ reader: String) { probe?(reader) }
}

/// The People tab's people and families as the right-click menus show them.
/// Main-actor state; a menu body reads `snapshot` and nothing else.
@MainActor
final class PeopleTabMenuRoster: ObservableObject {

    struct Family: Identifiable, Equatable, Sendable {
        let uuid: UUID
        let name: String
        let featuredVideos: [FeaturedVideo]
        var id: UUID { uuid }
    }

    struct Person: Identifiable, Equatable, Sendable {
        let uuid: UUID
        /// The picker label (`PersonPickerNames.labels`): the display name,
        /// told apart when two people share one.
        let label: String
        let featuredVideos: [FeaturedVideo]
        var id: UUID { uuid }
    }

    struct Snapshot: Equatable, Sendable {
        /// Oldest family first (FamilyGroupStore.listAll's order).
        var families: [Family] = []
        /// By display name, case-insensitive — "Show in People tab ▸"'s order.
        var people: [Person] = []
        /// The Catalog row's "People ▸" tag toggles: exactly
        /// `PersonPickerNames.options(POIProfile.listAll())`, in listAll's
        /// order — what that menu used to build from disk when drawn.
        var pickerOptions: [PersonPickerNames.Option] = []
        /// False until the first read has finished. A menu must not say
        /// "No people" about a folder nobody has read yet.
        var isLoaded = false
    }

    /// The disk read. Runs OFF the main actor, so it is `@Sendable` and
    /// touches no actor state. Injectable so a test can count calls and feed
    /// rows.
    typealias Loader = @Sendable () -> (families: [FamilyGroup], profiles: [POIProfile])

    static let diskLoader: Loader = { (FamilyGroupStore.listAll(), POIProfile.listAll()) }

    /// How long the store must be quiet before a change is read.
    static let defaultSettle: Duration = .milliseconds(100)
    /// …and the most settles a read waits when the changes keep coming.
    static let patience = 5

    /// The app's roster. Created on first use and warmed without blocking
    /// the caller; ContentView touches it at launch so the first right-click
    /// finds it loaded.
    static let shared: PeopleTabMenuRoster = {
        let roster = PeopleTabMenuRoster()
        roster.warm()
        return roster
    }()

    @Published private(set) var snapshot = Snapshot()

    /// How many times the folder has been read (sensors pin a handful of
    /// reads per burst of changes, and none per menu).
    private(set) var loads = 0

    private let loader: Loader
    private let settle: Duration
    /// Changes heard so far — the generation counter. A read is stamped with
    /// its value at the moment the read starts.
    private var changes = 0
    /// The stamp of the snapshot on show. `published < changes` means a
    /// change nobody has read yet.
    private var published = 0
    /// True while the one read loop is alive: at most one read in flight.
    private var draining = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var subscriptions: [AnyCancellable] = []

    /// `center` is where PeopleStoreChange (and app activation) is heard —
    /// `.default` for the app; a private centre isolates a test's roster.
    init(loader: @escaping Loader = PeopleTabMenuRoster.diskLoader, center: NotificationCenter = .default,
         settle: Duration = PeopleTabMenuRoster.defaultSettle) {
        self.loader = loader
        self.settle = settle
        // @Sendable, so the closure is NOT inferred main-actor-isolated: a
        // notification arrives on the poster's thread, and a main-actor
        // closure called there traps (Swift 6 dynamic isolation check).
        let changed: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.storeChanged() }
        }
        subscriptions = Self.subscribe(
            center, to: [PeopleStoreChange.notification, NSApplication.didBecomeActiveNotification], changed)
    }

    private nonisolated static func subscribe(_ center: NotificationCenter, to names: [Notification.Name],
                                              _ changed: @escaping @Sendable () -> Void) -> [AnyCancellable] {
        names.map { center.publisher(for: $0).sink { _ in changed() } }
    }

    /// First read: started now, without the settle wait, and never on the
    /// caller's stack. No-op once loaded or while a read is already owed.
    func warm() {
        guard !snapshot.isLoaded, !draining else { return }
        changes += 1
        startDraining(after: .zero)
    }

    /// The store changed: note it and make sure a read follows. Cheap — a
    /// counter and, when no read loop is alive, one task.
    func storeChanged() {
        changes += 1
        startDraining(after: settle)
    }

    /// Read now and return once a snapshot at least as new as this call is
    /// on show. For a caller (or test) that must see the store as it is.
    func reload() async {
        changes += 1
        let wanted = changes
        startDraining(after: .zero)
        while published < wanted {
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private func startDraining(after wait: Duration) {
        guard !draining else { return }      // the live loop will see `changes`
        draining = true
        Task { @MainActor [weak self] in
            await self?.drain(firstWait: wait)
        }
    }

    /// Wait until no change has been heard for one `settle` — but never more
    /// than `patience` of them, so a writer that never pauses cannot starve
    /// the menus. (A trailing debounce with a deadline.)
    private func waitForQuiet(_ settle: Duration) async {
        guard settle > .zero else { return }
        var seen = changes
        for _ in 0..<Self.patience {
            try? await Task.sleep(for: settle)
            if changes == seen { return }
            seen = changes
        }
    }

    /// The one read loop. Each pass: wait for quiet, stamp, read off the
    /// main actor, publish. It ends only when the snapshot on show is as new
    /// as the last change heard — checked and cleared in one main-actor step
    /// (no suspension between the test and `draining = false`), so a change
    /// can never fall between a finished loop and an unstarted one.
    private func drain(firstWait: Duration) async {
        var wait = firstWait
        while published < changes {
            await waitForQuiet(wait)
            wait = settle
            let stamp = changes
            loads += 1
            let loader = loader
            let next = await Task.detached(priority: .userInitiated) {
                let loaded = loader()
                return PeopleTabMenuRoster.project(families: loaded.families, profiles: loaded.profiles)
            }.value
            publish(next, stamp: stamp)
        }
        draining = false
    }

    /// Put a finished read on show — unless something at least as new is
    /// there already. With one read in flight a stamp only ever grows; the
    /// guard is what keeps that true if a second reader is ever added.
    /// Internal for its test.
    func publish(_ next: Snapshot, stamp: Int) {
        if stamp > published {
            published = stamp
            if next != snapshot { snapshot = next }
        }
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Pure: the rows the menus show, in the menus' order.
    nonisolated static func project(families: [FamilyGroup], profiles: [POIProfile]) -> Snapshot {
        let sorted = profiles.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        let labels = PersonPickerNames.labels(sorted)
        return Snapshot(
            families: families.map { Family(uuid: $0.uuid, name: $0.name, featuredVideos: $0.featuredVideos) },
            people: sorted.map {
                Person(uuid: $0.uuid, label: labels[$0.uuid] ?? $0.displayName, featuredVideos: $0.featuredVideos)
            },
            pickerOptions: PersonPickerNames.options(profiles),
            isLoaded: true)
    }
}
