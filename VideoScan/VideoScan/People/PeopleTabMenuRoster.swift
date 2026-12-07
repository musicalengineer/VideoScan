//
//  PeopleTabMenuRoster.swift
//  VideoScan
//
//  GH #550 — the "Show in People tab ▸" submenu (FeaturedVideos.swift) read
//  every profile.json and every family file from disk each time its body was
//  evaluated: every right-click on a Catalog, Archive or People row. Rule 5:
//  no disk reads and no O(records) work in a SwiftUI view body.
//
//  SHAPE
//    PeopleStoreChange   one notification every People-folder writer posts
//                        after it has written (the store has no single owner
//                        object: profiles and families are files).
//    PeopleTabMenuRoster the menu's in-memory projection. It reads the People
//                        folder when the store changed — never when a menu is
//                        drawn — and publishes slim rows the body only reads.
//    PeopleStoreReads    a task-local probe on the two disk readers, so a
//                        test can PROVE a body performed zero reads.
//
//  C++ analogy: an observer-refreshed cache. The writers call
//  `notify_changed()`; the cache re-reads once on the UI thread and the
//  paint path only dereferences the cached vector.
//
//  FRESHNESS. A change made by this process reaches the roster through
//  PeopleStoreChange: profile.json's one writer, the People trash and its
//  undo, the family writers, a bundle import and a viewer's sync swap. A
//  change made behind the app's back (a file edited in Finder) is picked up
//  when the app next becomes active. Every write still reloads its target
//  from disk first (FeaturedVideos.set), so a stale tick can never become a
//  wrong write.
//
//  MEMORY (worst case). One row per person and per family: a uuid, a label
//  and that page's picks (a pick is ~300 bytes; a page holds ~10). 200
//  people + 50 families at 15 picks each is ~1.1 MB of picks at the very
//  most; Rick's real store (a few dozen people) is tens of KB. One snapshot
//  is held, replaced on reload; nothing accumulates.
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

/// The People tab's people and families as the "Show in People tab ▸" menu
/// shows them. Main-actor state; the menu body reads `snapshot` and nothing
/// else.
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
        /// By display name, case-insensitive — the menu's order.
        var people: [Person] = []
        /// False until the first read has finished. The menu must not say
        /// "No people" about a folder nobody has read yet.
        var isLoaded = false
    }

    /// The disk read. Injectable so a test can count calls and feed rows.
    typealias Loader = @MainActor () -> (families: [FamilyGroup], profiles: [POIProfile])

    static let diskLoader: Loader = { (FamilyGroupStore.listAll(), POIProfile.listAll()) }

    /// The app's roster. Created on first use and warmed without blocking
    /// the caller; ContentView touches it at launch so the first right-click
    /// finds it loaded.
    static let shared: PeopleTabMenuRoster = {
        let roster = PeopleTabMenuRoster()
        roster.warm()
        return roster
    }()

    @Published private(set) var snapshot = Snapshot()

    /// How many times the folder has been read (sensors pin one read per
    /// burst of changes, and none per menu).
    private(set) var loads = 0

    private let loader: Loader
    private var reloadScheduled = false
    private var subscriptions: [AnyCancellable] = []

    /// `center` is where PeopleStoreChange (and app activation) is heard —
    /// `.default` for the app; a private centre isolates a test's roster.
    init(loader: @escaping Loader = PeopleTabMenuRoster.diskLoader, center: NotificationCenter = .default) {
        self.loader = loader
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

    /// First read, off the caller's stack. No-op once loaded.
    func warm() {
        if !snapshot.isLoaded { storeChanged() }
    }

    /// The store changed: read it once, soon. A burst (a drag-reorder saves
    /// every profile) collapses into one read — the reads queue behind the
    /// rest of the burst on the main actor.
    func storeChanged() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reloadScheduled = false
            self.reload()
        }
    }

    /// Read the People folder NOW and publish what it holds. The only disk
    /// read this type makes; called on a store change, never from a body.
    func reload() {
        loads += 1
        let loaded = loader()
        let next = Self.project(families: loaded.families, profiles: loaded.profiles)
        if next != snapshot { snapshot = next }
    }

    /// Pure: the rows the menu shows, in the menu's order.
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
            isLoaded: true)
    }
}
