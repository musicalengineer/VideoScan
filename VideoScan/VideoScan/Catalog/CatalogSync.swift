// CatalogSync.swift
// Read-only catalog sync between Rick's Mac fleet.
//
// "master" is load-bearing terminology here — it matches the project's
// hardware-fleet vocabulary in MEMORY.md, the rsync man page, and the
// public conversation Rick and the agents have been having about this
// feature. Renaming it to "primary" or "leader" would make the code
// harder to map to the spec, not easier.
//
// One master (Mac Studio — where the LaCie 8TB media lives) and N
// viewer clients (MBPs, future hardware). Mode is decided by hostname.
// On the master, this file writes a manifest.sha256 next to catalog.json
// after every successful save so a viewer can verify nothing was
// corrupted in transit. On a viewer, it shells out to rsync over SSH
// to mirror the catalog/POI tree into a staging directory, recomputes
// the SHA-256 of each staged file, compares to the manifest, and only
// then atomically swaps the verified copy into place.
//
// Design notes / constraints:
//
//  - Strictly one-direction: master → viewer. No bidirectional sync,
//    no conflict resolution, no queued write-back. Viewer-side writes
//    are refused at CatalogStore (see CatalogStore.isReadOnly).
//
//  - rsync runs over SSH using whatever key Rick already has in place;
//    we don't deal with key setup. If ssh prompts, the sync fails fast
//    and the UI falls back to the last-good snapshot.
//
//  - The rsync runner is dependency-injected (`RsyncRunner` protocol)
//    so a unit test can substitute a stub without spawning real
//    subprocesses. The hostname source is also injected. The Application
//    Support root is injected. Anything that touches the real world
//    is behind a seam.
//
//  - Manifest format is the standard `shasum -a 256` line shape:
//      <64 hex chars><two spaces><relative path>
//    one entry per file, sorted by path. Easy to diff by eye and easy
//    to verify externally with `shasum -a 256 -c manifest.sha256`.
//
//  - Memory: streams files through CryptoKit's SHA256 in 1 MB chunks
//    rather than slurping. catalog.json grows with the library; 100k
//    records puts it around ~80 MB on Rick's machine today.
//    Worst-case footprint: ~1 MB hashing buffer per file + the rsync
//    subprocess's own pages, all transient.
//
//  - Atomic swap: rename(2) is atomic within a filesystem, so the
//    live catalog directory is replaced as a single op. We keep the
//    *previous* live dir as `.sync-previous/` for one generation in
//    case the new copy turns out to be wrong after the fact.
//
// Phase 1 remote use (docs/design/remote_use_design.md, 2026-08-29): the scope
// grew from "catalog + POI" to everything the porch Mac needs to show
// the same tree, people, notes and voice as the master — see
// `CatalogSyncScope.phase1`. One entry (People/) normally lives on the
// Master Archive RAID, outside Application Support; the master lists
// such external sources in `sync-sources.json` (hashed into the manifest
// like any other file) and the viewer runs one extra rsync per entry
// before verifying. The viewer never compiles the tree: it trusts the
// synced generation's manifest (FamilyGraphCompiledStore
// .trustsManifestSources) and shows "compiled on <master> — sync again"
// when the master's generation is one this build cannot read.
//
// Phase 2 (2026-10-19, cutover audit gap 3): the master moved to
// catalog.sqlite on 10/18 and catalog.json is frozen, so the catalog entry
// of the scope is now a sealed `VACUUM INTO` copy plus the latch, under
// viewer-catalog/ (`CatalogSyncScope.sqliteCatalog`, CatalogViewerSnapshot,
// published by CatalogSnapshotPublisher). catalog.json is no longer
// published. A viewer opens the snapshot READ-ONLY and swaps its records
// in (`viewerCatalogLoader`); a viewer that has only the old catalog.json
// never reads it and says "nothing synced from the master yet" (JSON gone,
// slice 2b, 2026-10-21). A master whose
// manifest does not name the snapshot (an older build) is refused with
// those words and the viewer keeps what it had.

import Foundation
import Combine
import CryptoKit

// MARK: - Mode

/// What this process is allowed to do with the catalog.
///
/// `master` is the machine that owns the media and is the only one that
/// can mutate catalog.json. `viewer` is any other Mac in the fleet —
/// it can read but never write.
enum CatalogSyncMode: Equatable {
    case master
    case viewer
}

/// Persisted defaults key. Rick can set this in `defaults` without a
/// recompile if he ever renames a Mac:
///     defaults write Rick-Breen.VideoScan CatalogSyncMasterHostname RicksNewStudio.local
enum CatalogSyncDefaultsKey {
    static let masterHostname = "CatalogSyncMasterHostname"
}

/// Hard-coded default master: the M5 Ultra (DECISIONS 2026-10-27). The
/// defaults key above wins. 2026-11-02: this said RicksM4 for a week after
/// the ruling, and the M4 — whose key had landed in a stale sandbox
/// container plist the non-sandboxed app never reads — ran as a second
/// master on a diverging copy. A missing key must name the real master.
let defaultMasterHostname = "RicksUltra.local"

// MARK: - Scope (what a viewer mirrors)

/// The allow-list: everything not named here is invisible to a viewer.
/// Each entry is a path relative to the Application Support/VideoScan
/// root on BOTH ends. The same list drives the master's manifest, the
/// viewer's rsync include rules, and the viewer's atomic swap, so the
/// three can never disagree about what "the synced set" is.
struct CatalogSyncScope: Equatable, Sendable {
    enum Entry: Equatable, Sendable {
        /// One regular file.
        case file(String)
        /// A whole directory, recursively (hidden files skipped).
        case tree(String)
        /// A FamilyGraphCompiledStore root: the pointer (`current.json`),
        /// the CURRENT generation directory it names, and `sources/`.
        /// rsync mirrors every `gen-*` (the store keeps current + one
        /// previous, ~17 MB each), but only the current one is hashed —
        /// the previous is a rollback spare the viewer never reads.
        case compiledStore(String)

        var relativePath: String {
            switch self {
            case .file(let p), .tree(let p), .compiledStore(let p): return p
            }
        }
    }

    let entries: [Entry]

    /// Name of the master-written map of external sources (relative path
    /// → absolute directory on the master) — see `externalSources`.
    static let externalSourcesFileName = "sync-sources.json"

    /// The pre-Phase-1 scope (catalog + POI). Kept as a named value so the
    /// manifest stress tests and the old round-trip tests still describe
    /// exactly what they cover.
    static let catalogAndPOI = CatalogSyncScope(entries: [
        .file("catalog.json"),
        .file("catalog.json.prev"),
        .tree("POI"),
    ])

    /// Phase 1 remote use: the tree, its originals, People/ enrichments,
    /// the CyberBrain, Hallie's pronunciations (+ drill file when one
    /// exists — the whole `Hallie/` directory is mirrored), and the
    /// kinship attestation/profile data (which lives inside POI/).
    static let phase1 = CatalogSyncScope(entries: [
        .file("catalog.json"),
        .file("catalog.json.prev"),
        .tree("POI"),
        .compiledStore("family-tree/compiled"),
        .tree("family-tree/originals"),
        .tree("family-tree/assets/People"),
        .file("cyberbrain/cyberbrain.json"),
        .tree("Hallie"),
        .file(CatalogSyncScope.externalSourcesFileName),
    ])

    /// Phase 2 (2026-10-19), production: phase 1 with the catalog entry
    /// changed from the frozen catalog.json (+ .prev) to the master's sealed
    /// catalog.sqlite and its latch (CatalogViewerSnapshot). Two `.file`
    /// entries, not a tree, so a publish temp in viewer-catalog/ is never
    /// mirrored.
    static let sqliteCatalog = CatalogSyncScope(entries: [
        .file(CatalogViewerSnapshot.databaseRelativePath),
        .file(CatalogViewerSnapshot.latchRelativePath),
        .tree("POI"),
        .compiledStore("family-tree/compiled"),
        .tree("family-tree/originals"),
        .tree("family-tree/assets/People"),
        .file("cyberbrain/cyberbrain.json"),
        .tree("Hallie"),
        .file(CatalogSyncScope.externalSourcesFileName),
    ])

    /// True when this scope carries the sealed catalog.sqlite.
    var carriesSQLiteSnapshot: Bool {
        entries.contains(.file(CatalogViewerSnapshot.databaseRelativePath))
    }

    /// Relative paths the atomic swap rotates (each entry once), plus the
    /// manifest itself.
    var swapPaths: [String] {
        entries.map(\.relativePath) + ["manifest.sha256"]
    }

    /// rsync filter rules. Every ancestor directory of a nested entry
    /// needs its own `--include=dir/` or rsync prunes the branch before
    /// it reaches the leaf; the trailing `--exclude=*` then drops all
    /// else. Order matters: includes first, exclude last.
    var rsyncIncludeRules: [String] {
        var rules: [String] = ["--include=manifest.sha256"]
        var seenDirs = Set<String>()
        func includeAncestors(of relativePath: String) {
            let parts = relativePath.split(separator: "/").map(String.init)
            guard parts.count > 1 else { return }
            var prefix = ""
            for part in parts.dropLast() {
                prefix += part + "/"
                if seenDirs.insert(prefix).inserted { rules.append("--include=\(prefix)") }
            }
        }
        for entry in entries {
            includeAncestors(of: entry.relativePath)
            switch entry {
            case .file(let p):
                rules.append("--include=\(p)")
            case .tree(let p), .compiledStore(let p):
                if seenDirs.insert(p + "/").inserted { rules.append("--include=\(p)/") }
                rules.append("--include=\(p)/**")
            }
        }
        rules.append("--exclude=*")
        return rules
    }
}

// MARK: - Dependency seams (so tests can stub the world)

/// Where the catalog and POI tree live. Default points at
/// ~/Library/Application Support/VideoScan/. Tests inject a tmp dir.
struct CatalogSyncPaths {
    /// The live directory the app reads/writes (catalog.json, POI/, ...).
    let liveDir: URL
    /// The directory rsync writes into before the swap.
    let stagingDir: URL
    /// Snapshot of the previous live dir, kept for one generation.
    let previousDir: URL
    /// Plaintext file holding the timestamp of the most recent successful sync.
    let lastSyncFile: URL

    static func standard() -> CatalogSyncPaths {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
        let root = appSupport.appendingPathComponent("VideoScan", isDirectory: true)
        return CatalogSyncPaths(
            liveDir: root,
            stagingDir: root.appendingPathComponent(".sync-staging", isDirectory: true),
            previousDir: root.appendingPathComponent(".sync-previous", isDirectory: true),
            lastSyncFile: root.appendingPathComponent("last_sync.txt")
        )
    }
}

/// Source of the local hostname. Tests inject a fixed string.
protocol HostnameSource: Sendable {
    func currentHostname() -> String
}

/// Production hostname source — same lookup the rest of the codebase
/// already uses (see CatalogStore.CatalogHost).
struct SystemHostnameSource: HostnameSource {
    func currentHostname() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }
}

/// Outcome of a single rsync invocation. Tests return a synthetic one;
/// production fills it from ProcessRunner.Result.
struct RsyncOutcome: Sendable {
    let succeeded: Bool
    let exitCode: Int32
    let stderr: String
}

/// Wraps the rsync subprocess. `// `protocol` ≈ a pure-virtual C++ base class
/// with no data — a contract the implementation has to satisfy.
protocol RsyncRunner: Sendable {
    /// Run rsync with the given args. `destDir` is created (incl. parents)
    /// before launch so rsync's --delete behavior is well-defined.
    func run(args: [String], destDir: URL) async -> RsyncOutcome
}

/// Production rsync runner — shells out to /usr/bin/rsync via ProcessRunner.
struct SystemRsyncRunner: RsyncRunner {
    /// Default macOS rsync. Apple ships rsync 2.6.9 here, which is ancient
    /// but supports the flags we use. Homebrew rsync 3.x at
    /// /opt/homebrew/bin/rsync also works; we prefer system to avoid pulling
    /// in a Homebrew dependency for the sync feature.
    static let defaultRsyncPath = "/usr/bin/rsync"

    let rsyncPath: String

    init(rsyncPath: String = SystemRsyncRunner.defaultRsyncPath) {
        self.rsyncPath = rsyncPath
    }

    func run(args: [String], destDir: URL) async -> RsyncOutcome {
        try? FileManager.default.createDirectory(
            at: destDir, withIntermediateDirectories: true)
        let result = await ProcessRunner.runProcess(
            executable: rsyncPath,
            arguments: args
        )
        return RsyncOutcome(
            succeeded: result.exitCode == 0,
            exitCode: result.exitCode,
            stderr: result.stderr
        )
    }
}

// MARK: - Engine

/// State of the most recent sync attempt, observable from SwiftUI for the banner.
struct CatalogSyncState: Equatable {
    enum Phase: Equatable {
        case idle                   // never tried this session
        case syncing                // in flight right now
        case synced(at: Date)       // succeeded — live dir == master
        case failed(reason: String) // could not sync; live dir is last-good snapshot
    }

    var phase: Phase = .idle
    /// Phase 2: what the viewer's catalog is showing (the banner's line).
    var viewerCatalog: ViewerCatalogStatus = .unknown
    /// Set when the master WAS reached but what it sent was refused (a
    /// manifest mismatch, a master on an older build); the live folder is
    /// the last good set. nil after a good sync and on a transport failure.
    var refusal: String?
    /// Timestamp of the most recent successful sync that this app saw at any
    /// point — survives an offline launch because it's persisted to last_sync.txt.
    /// nil if there's never been a successful sync (first run on a brand-new viewer).
    var lastSuccessfulSync: Date?

    var isSynced: Bool {
        if case .synced = phase { return true }
        return false
    }
}

/// Top-level sync engine. Owns mode detection, manifest write/verify,
/// rsync invocation, and the observable state for the banner.
///
/// `// `@MainActor` ≈ "every method runs on the UI thread". Cheap here —
/// the heavy lifting (rsync, hashing) is awaited off-actor via async I/O.
@MainActor
final class CatalogSync: ObservableObject {

    // MARK: Configuration (injected for tests)

    private let paths: CatalogSyncPaths
    private let hostnameSource: HostnameSource
    private let rsyncRunner: RsyncRunner
    /// The master's hostname as configured ("RicksM4.local"). Read by the
    /// viewer banner and the media/Hallie resolvers, which all talk to
    /// the same machine.
    let masterHostname: String
    private let log: (String) -> Void
    /// What a viewer mirrors and the master hashes. Injected so the old
    /// catalog+POI round-trip tests keep their exact coverage.
    let scope: CatalogSyncScope
    /// Master side: directories outside Application Support that back a
    /// scope entry (relative path → absolute directory on this machine).
    /// Production answers "family-tree/assets/People → <archive>/
    /// 40_Family_Tree/People" when a Master Archive is designated. Read
    /// each time the manifest is computed, so a designation made after
    /// launch is picked up on the next save.
    let externalSources: @Sendable () -> [String: URL]

    /// True when this Mac is the catalog master (full read/write).
    let mode: CatalogSyncMode

    /// SSH user@host for the master. Rick has SSH keys set up across the
    /// fleet already; we read the username from `NSUserName()` since his
    /// account is `rickb` on every Mac.
    private let remoteUser: String

    /// Auto-refresh polling task for viewer mode. nil when not running.
    /// See `startViewerAutoRefresh()` for the design rationale.
    private var autoRefreshTask: Task<Void, Never>?

    // MARK: Observable state

    @Published private(set) var state = CatalogSyncState()

    // MARK: Init

    /// Production initializer — uses the system everything.
    ///
    /// Inert under a test host: the app target IS the test host, so
    /// `xcodebuild test` runs this startup path for real. Without the
    /// gate a test run writes the master manifest — and on a viewer-mode
    /// machine syncFromMaster() would pull the master catalog over local
    /// data. Narrow gate: ONLY production() is affected; tests that
    /// construct CatalogSync directly with mocks exercise the real logic
    /// (same pattern as CatalogStore.shared).
    static func production() -> CatalogSync {
        let masterHost = masterHostname(defaults: .standard)

        let paths = CatalogSyncPaths.standard()
        return CatalogSync(
            paths: paths,
            hostnameSource: SystemHostnameSource(),
            rsyncRunner: SystemRsyncRunner(),
            masterHostname: masterHost,
            remoteUser: NSUserName(),
            isInert: TestEnvironment.isTestHost,
            scope: .sqliteCatalog,
            externalSources: { Self.productionExternalSources(liveDir: paths.liveDir) },
            log: { line in
                NSLog("VideoScan: %@", line)
                appLog.write(line)
            }
        )
    }

    /// People/ lives under the designated Master Archive's 40_Family_Tree
    /// when there is one; then it is external to Application Support and
    /// the viewer needs its own rsync for it. With no archive designated
    /// the assets root is already inside Application Support and the
    /// main rsync covers it.
    nonisolated static func productionExternalSources(liveDir: URL) -> [String: URL] {
        let assets = FamilyAssetConfigurationCenter.shared.snapshot().roots.assets
        return externalSources(assetsRoot: assets, liveDir: liveDir)
    }

    /// Pure mapping so a test can pin it without the configuration center.
    nonisolated static func externalSources(assetsRoot: URL, liveDir: URL) -> [String: URL] {
        let people = assetsRoot.appendingPathComponent("People", isDirectory: true)
        let root = liveDir.standardizedFileURL.path
        if people.standardizedFileURL.path.hasPrefix(root + "/") { return [:] }
        return ["family-tree/assets/People": people]
    }

    /// When true, all mutating entry points (manifest write, sync pull,
    /// viewer auto-refresh) are no-ops. Set by production() in test hosts.
    let isInert: Bool

    /// Where the swap posts PeopleStoreChange (GH #564): the app's centre by
    /// default; a test listens on a centre of its own.
    private let peopleChanges: NotificationCenter
    /// Every move the swap makes (GH #564 review): `renameIntoPlace` in the
    /// app; a test injects a fault, or a reader that recreates a folder.
    typealias Move = (_ from: URL, _ to: URL) throws -> Void
    private let move: Move

    init(
        paths: CatalogSyncPaths,
        hostnameSource: HostnameSource,
        rsyncRunner: RsyncRunner,
        masterHostname: String,
        remoteUser: String,
        isInert: Bool = false,
        scope: CatalogSyncScope = .phase1,
        externalSources: @escaping @Sendable () -> [String: URL] = { [:] },
        peopleChanges: NotificationCenter = .default,
        move: @escaping Move = CatalogSync.renameIntoPlace,
        log: @escaping (String) -> Void
    ) {
        self.paths = paths
        self.peopleChanges = peopleChanges
        self.move = move
        self.hostnameSource = hostnameSource
        self.rsyncRunner = rsyncRunner
        self.masterHostname = masterHostname
        self.remoteUser = remoteUser
        self.isInert = isInert
        self.scope = scope
        self.externalSources = externalSources
        self.log = log
        if isInert {
            log("CatalogSync: inert — test host detected; sync disabled")
        }

        // Hostname-based mode detection. Both the canonical "<name>.local"
        // form and the bare "<name>" form match — `localizedName` returns
        // the bare form, while ProcessInfo.hostName usually has .local
        // appended. Compare case-insensitively to handle Mac/macOS UI
        // capitalization quirks.
        let local = hostnameSource.currentHostname()
        let isMaster = Self.hostnameMatches(local: local, master: masterHostname)
        self.mode = isMaster ? .master : .viewer

        // Hydrate last-successful-sync from disk so the banner can show
        // "snapshot from 3 hr ago" even on a launch that hasn't tried to
        // sync yet.
        self.state.lastSuccessfulSync = Self.readLastSyncTimestamp(at: paths.lastSyncFile)

        log("CatalogSync: mode=\(isMaster ? "master" : "viewer") host=\(local) master=\(masterHostname)")
    }

    /// The mode `production()` would decide, without building the engine —
    /// for the model's launch, which must know it BEFORE catalog.sqlite opens
    /// (codex cycle #112: a viewer opens it read-only). Same defaults key,
    /// same default master, same compare.
    /// `nonisolated` (2026-11-04): the headless readers (Hallie shell,
    /// find-tag) ask it before any actor exists; it reads only the hostname
    /// and one defaults key (≈ a free function, not a member of the UI object).
    nonisolated static func launchMode(hostnameSource: HostnameSource = SystemHostnameSource(),
                                       defaults: UserDefaults = .standard) -> CatalogSyncMode {
        hostnameMatches(local: hostnameSource.currentHostname(), master: masterHostname(defaults: defaults)) ? .master : .viewer
    }

    /// The master the launch uses: the one key, else the built-in default.
    nonisolated static func masterHostname(defaults: UserDefaults) -> String {
        masterSetting(defaults: defaults).hostname
    }

    /// The ONE reading of the key — the launch (`production()`, `launchMode`)
    /// and Settings ▸ Catalog Master both call it (codex-1102 F2: the pane
    /// trimmed and defaulted an empty key while the launch read it raw, so a
    /// key of "" launched the Ultra as a viewer under a pane saying master).
    /// Trimmed; empty or whitespace-only reads as unset → the built-in default.
    nonisolated static func masterSetting(defaults: UserDefaults) -> (hostname: String, explicit: Bool) {
        if let saved = defaults.string(forKey: CatalogSyncDefaultsKey.masterHostname)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            return (saved, true)
        }
        return (defaultMasterHostname, false)
    }

    /// Hostname compare that ignores `.local` suffix and is case-insensitive.
    /// Exposed for tests.
    nonisolated static func hostnameMatches(local: String, master: String) -> Bool {
        func normalize(_ s: String) -> String {
            var n = s.lowercased()
            if n.hasSuffix(".local") { n = String(n.dropLast(".local".count)) }
            return n
        }
        return normalize(local) == normalize(master)
    }

    var isReadOnly: Bool { mode == .viewer }

    /// The role the rest of the app reads (ViewerModeCenter). Installed by
    /// VideoScanApp right after construction; tests install directly.
    var viewerRole: RemoteViewerRole {
        mode == .master ? .master : .viewer(masterHostname: masterHostname)
    }

    // MARK: - Manifest (master side)

    /// Write `manifest.sha256` in liveDir covering every scope entry. No-op
    /// on a viewer (defense in depth — the viewer's CatalogStore is
    /// read-only, but if the delegate hook is ever wired up by mistake
    /// this still won't clobber the master's manifest).
    ///
    /// Best-effort: a write failure is logged but doesn't propagate. The
    /// viewer will simply see a stale or missing manifest and refuse to swap.
    func writeManifestIfMaster() {
        if isInert { return }
        guard mode == .master else { return }
        do {
            let count = try Self.computeAndWriteManifest(
                liveDir: paths.liveDir, scope: scope, externalSources: externalSources())
            log("CatalogSync: wrote manifest.sha256 (\(count) files)")
        } catch {
            log("CatalogSync: failed to write manifest.sha256: \(error.localizedDescription)")
        }
    }

    // MARK: Off-main, coalesced manifest refresh (#161 beachball fix)

    /// True while a background manifest computation is running.
    private var manifestRefreshRunning = false
    /// Set when a refresh was requested while one was already running; the
    /// running one re-arms itself on completion so the manifest always
    /// ends up describing the LATEST catalog.json.
    private var manifestRefreshDirty = false
    /// Number of background computations actually started. Test sensor for
    /// coalescing (N rapid requests → far fewer than N computations).
    private(set) var manifestRefreshCount = 0
    /// The in-flight refresh, so tests (and quit-time code) can await it.
    private(set) var manifestRefreshTask: Task<Void, Never>?

    /// Refresh `manifest.sha256` WITHOUT blocking the main actor.
    ///
    /// Why this exists: the store's observer callback used to call
    /// `writeManifestIfMaster()` synchronously after every successful save.
    /// That re-hashed catalog.json + catalog.json.prev + POI/ — hundreds of
    /// megabytes at the pre-reduction size — on the main thread, and was
    /// codex's #1-ranked contributor to the Catalog beachballs (#161).
    /// Hashing now runs on a detached utility task; requests that arrive
    /// while one is in flight coalesce into a single follow-up run.
    ///
    /// Same guards as the synchronous variant: no-op on a viewer, no-op on
    /// an inert (test-host) instance.
    func scheduleManifestRefresh() {
        if isInert { return }
        guard mode == .master else { return }
        if manifestRefreshRunning {
            manifestRefreshDirty = true
            return
        }
        manifestRefreshRunning = true
        manifestRefreshCount += 1
        let liveDir = paths.liveDir
        let scope = self.scope
        let external = externalSources()
        manifestRefreshTask = Task { [weak self] in
            // Task.detached: explicitly OFF the main actor. (A plain
            // nonisolated async call would inherit the caller's actor —
            // see the "approachable concurrency" trap notes.)
            let outcome: Result<Int, Error> = await Task.detached(priority: .utility) {
                Result { try Self.computeAndWriteManifest(liveDir: liveDir, scope: scope, externalSources: external) }
            }.value
            guard let self else { return }
            self.manifestRefreshDidFinish(outcome)
        }
    }

    /// Await any in-flight manifest refresh (and the follow-up it may
    /// re-arm). Used by tests; harmless to call when idle.
    func flushManifestRefresh() async {
        // Each completion clears manifestRefreshTask (or replaces it with
        // the re-armed follow-up), so looping until nil drains the chain.
        while let task = manifestRefreshTask {
            await task.value
        }
    }

    private func manifestRefreshDidFinish(_ outcome: Result<Int, Error>) {
        switch outcome {
        case .success(let count):
            log("CatalogSync: wrote manifest.sha256 (\(count) files, background)")
        case .failure(let error):
            log("CatalogSync: failed to write manifest.sha256: \(error.localizedDescription)")
        }
        manifestRefreshRunning = false
        manifestRefreshTask = nil
        if manifestRefreshDirty {
            manifestRefreshDirty = false
            scheduleManifestRefresh()
        }
    }

    /// Compute + atomically write manifest.sha256 under `liveDir`. Returns
    /// the number of files covered. Pure filesystem work, safe off-main.
    ///
    /// With external sources, `sync-sources.json` is (re)written FIRST so
    /// the manifest hashes the map the viewer will read; with none, a
    /// stale map from an earlier designation is removed.
    nonisolated static func computeAndWriteManifest(
        liveDir: URL,
        scope: CatalogSyncScope = .phase1,
        externalSources: [String: URL] = [:]
    ) throws -> Int {
        try writeExternalSourcesFile(externalSources, in: liveDir)
        let lines = try computeManifestLines(rootDir: liveDir, scope: scope, externalSources: externalSources)
        let text = lines.joined(separator: "\n") + "\n"
        let manifestURL = liveDir.appendingPathComponent("manifest.sha256")
        try text.write(to: manifestURL, atomically: true, encoding: .utf8)
        return lines.count
    }

    /// `sync-sources.json`: `{"family-tree/assets/People": "/Volumes/…/People"}`.
    /// Sorted keys so the bytes — and therefore the manifest hash — are
    /// stable for an unchanged map.
    nonisolated static func writeExternalSourcesFile(_ sources: [String: URL], in liveDir: URL) throws {
        let url = liveDir.appendingPathComponent(CatalogSyncScope.externalSourcesFileName)
        guard !sources.isEmpty else {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return
        }
        let object = sources.mapValues { $0.standardizedFileURL.path }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    /// Parse `sync-sources.json` (relative path → absolute master path).
    /// Paths must be absolute and relative keys must stay inside the
    /// root (no `..`, no leading `/`); anything else is dropped.
    nonisolated static func readExternalSourcesFile(in dir: URL) -> [String: String] {
        let url = dir.appendingPathComponent(CatalogSyncScope.externalSourcesFileName)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return object.filter { key, value in
            !key.hasPrefix("/") && !key.isEmpty
                && !key.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
                && value.hasPrefix("/")
        }
    }

    /// Compute the manifest lines (sorted) for everything under `rootDir`
    /// the scope names. Pure function — no I/O on the app-support tree
    /// other than reads. An external source is hashed from ITS directory
    /// but recorded under the scope's relative path, which is where the
    /// viewer stages it.
    nonisolated static func computeManifestLines(
        rootDir: URL,
        scope: CatalogSyncScope = .phase1,
        externalSources: [String: URL] = [:]
    ) throws -> [String] {
        let fm = FileManager.default
        var entries: [(relPath: String, hash: String)] = []

        func hashTree(at url: URL, recordedUnder relPrefix: String) throws {
            // Recursively walk. enumerator() handles symlinks safely
            // (doesn't follow by default).
            guard let walker = fm.enumerator(at: url,
                                             includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else { return }
            for case let fileURL as URL in walker {
                let vals = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
                guard vals.isRegularFile == true else { continue }
                let inner = relativePath(of: fileURL, under: url)
                let hash = try sha256Hex(of: fileURL)
                entries.append((relPrefix + "/" + inner, hash))
            }
        }

        func hashFile(at url: URL, recordedAs rel: String) throws {
            let hash = try sha256Hex(of: url)
            entries.append((rel, hash))
        }

        for entry in scope.entries {
            let rel = entry.relativePath
            let url = externalSources[rel] ?? rootDir.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            switch entry {
            case .file:
                guard !isDir.boolValue else { continue }
                try hashFile(at: url, recordedAs: rel)
            case .tree:
                if isDir.boolValue {
                    try hashTree(at: url, recordedUnder: rel)
                } else {
                    try hashFile(at: url, recordedAs: rel)
                }
            case .compiledStore:
                guard isDir.boolValue else { continue }
                for name in compiledStoreFiles(in: url) {
                    let fileURL = url.appendingPathComponent(name)
                    var fileIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: fileURL.path, isDirectory: &fileIsDir) else { continue }
                    if fileIsDir.boolValue {
                        try hashTree(at: fileURL, recordedUnder: rel + "/" + name)
                    } else {
                        try hashFile(at: fileURL, recordedAs: rel + "/" + name)
                    }
                }
            }
        }

        entries.sort { $0.relPath < $1.relPath }
        return entries.map { "\($0.hash)  \($0.relPath)" }
    }

    /// The pieces of a compiled-store root that the manifest covers: the
    /// pointer, the generation it names as current, and `sources/`. Read
    /// with a tolerant JSON peek rather than VideoScanCore's Pointer type
    /// so a pointer from a NEWER master build (extra fields, bumped
    /// schema) still tells us which generation directory to hash.
    nonisolated static func compiledStoreFiles(in root: URL) -> [String] {
        var names = ["current.json", "sources"]
        let pointer = root.appendingPathComponent("current.json")
        if let data = try? Data(contentsOf: pointer),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let current = object["current"] as? String,
           !current.isEmpty, !current.contains("/"), !current.hasPrefix(".") {
            names.append(current)
        }
        return names
    }

    /// Relative path from `root` to `url`, using `/` separators.
    nonisolated static func relativePath(of url: URL, under root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let urlPath = url.standardizedFileURL.path
        if urlPath.hasPrefix(rootPath + "/") {
            return String(urlPath.dropFirst(rootPath.count + 1))
        }
        return url.lastPathComponent
    }

    /// Streaming SHA-256 hex digest of a file. Reads in 1 MB chunks so a
    /// huge catalog.json doesn't balloon the process RSS.
    /// Worst-case memory: ~1 MB (chunk size).
    nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            let chunk: Data
            if #available(macOS 13.0, *) {
                chunk = try handle.read(upToCount: chunkSize) ?? Data()
            } else {
                chunk = handle.readData(ofLength: chunkSize)
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Sync (viewer side)

    /// SSH options shared by every rsync: BatchMode=yes so we never block
    /// on a password prompt; tight timeouts so an offline master fails
    /// fast rather than hanging the launch sync.
    static let sshOptions = "ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new"

    /// Backslash-escape spaces so openrsync + the remote shell both see a
    /// single source path, not two split at the space (see
    /// `rsyncArguments`).
    nonisolated static func escapedRemotePath(_ path: String) -> String {
        path.replacingOccurrences(of: " ", with: "\\ ")
    }

    /// rsync arguments built from the include/exclude rules in the brief.
    /// Source ends in `/` so rsync mirrors the *contents* of the master's
    /// VideoScan dir, not the dir itself.
    ///
    /// Path-escape gotcha: Apple ships `openrsync` (protocol 29) on newer
    /// macOS rather than GNU rsync. openrsync's remote-path parser
    /// space-splits the source argument the way the remote shell would,
    /// so a literal space in "Application Support" gets treated as two
    /// separate source paths and both fail with "No such file or
    /// directory" — manifesting in the UI as "master offline." The fix
    /// is to backslash-escape spaces in the remote root so the parser
    /// (and the remote shell) preserve them as one path.
    /// Verified 2026-06-05 by Rick + Claude: with `Application\ Support`
    /// the rsync from M5 to M4.local succeeds; without it the empty-
    /// file-list error fires before catalog transfer can start.
    func rsyncArguments(stagingDir: URL) -> [String] {
        let remoteRoot = "/Users/\(remoteUser)/Library/Application Support/VideoScan/"
        let source = "\(remoteUser)@\(masterHostname):\(Self.escapedRemotePath(remoteRoot))"
        return [
            "-a",                                       // archive — preserve times/perms
            "--delete",                                  // mirror semantics
            "-e", Self.sshOptions,
        ] + scope.rsyncIncludeRules + [
            source,
            stagingDir.path + "/"
        ]
    }

    /// rsync arguments for ONE external source (e.g. People/ on the
    /// master's RAID) into its staged relative path. Whole directory, no
    /// filter rules.
    func rsyncArguments(externalSource masterPath: String, stagingDir: URL, relativePath: String) -> [String] {
        let remote = masterPath.hasSuffix("/") ? masterPath : masterPath + "/"
        let source = "\(remoteUser)@\(masterHostname):\(Self.escapedRemotePath(remote))"
        return [
            "-a", "--delete",
            "-e", Self.sshOptions,
            "--exclude=.*",                              // no .DS_Store / dotfiles
            source,
            stagingDir.appendingPathComponent(relativePath, isDirectory: true).path + "/"
        ]
    }

    // MARK: - Viewer auto-refresh
    //
    // The launch-time `syncFromMaster()` only fires once. Without this
    // helper, a viewer left running for hours sees nothing new — its
    // catalog stays frozen even as the master + dossier workers add
    // hundreds of records. This task fires a fresh `syncFromMaster()`
    // every `intervalSeconds` so M1/M5 viewers stay current.
    //
    // No-op on master mode — the master IS the writer, has nothing to
    // pull from. Idempotent — repeated calls don't stack tasks. Stop
    // with `stopViewerAutoRefresh()` (typically not needed; the task
    // dies with the CatalogSync instance when the app quits).

    /// Start the viewer-side periodic refresh. On master, no-op.
    /// Default interval is 90s — fast enough that the chip/dial tick
    /// up noticeably, slow enough that we don't thrash SSH+rsync.
    @MainActor
    func startViewerAutoRefresh(intervalSeconds: Double = 90) {
        if isInert { return }
        guard mode == .viewer else { return }
        guard autoRefreshTask == nil else { return }
        log("CatalogSync: starting viewer auto-refresh (\(Int(intervalSeconds))s interval)")
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled else { break }
                await self?.syncFromMaster()
            }
        }
    }

    /// Cancel the auto-refresh loop. Idempotent.
    @MainActor
    func stopViewerAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
    }

    /// Top-level entry point for a viewer. Idempotent — calling twice while
    /// one is already in flight collapses to the first attempt.
    ///
    /// On the master, this is a no-op.
    func syncFromMaster() async {
        if isInert { return }
        guard mode == .viewer else { return }
        if case .syncing = state.phase {
            log("CatalogSync: sync already in flight; ignoring duplicate request")
            return
        }
        state.phase = .syncing
        state.refusal = nil
        guard stagingIsSafeToReuse() else {
            let reason = "the staging dir holds an old generation that could not be moved to a recovery folder — not syncing over it"
            log("CatalogSync: \(reason)")
            state.phase = .failed(reason: reason)
            return
        }
        log("CatalogSync: starting rsync from \(masterHostname)")

        // 1. rsync into staging.
        let args = rsyncArguments(stagingDir: paths.stagingDir)
        let outcome = await rsyncRunner.run(args: args, destDir: paths.stagingDir)
        if !outcome.succeeded {
            let reason = "rsync exit \(outcome.exitCode): \(outcome.stderr.prefix(200))"
            log("CatalogSync: \(reason)")
            discardStaging()
            state.phase = .failed(reason: reason)
            return
        }

        // 1b. External sources the master named (People/ on its RAID).
        //     Each is one more rsync into its staged relative path. A
        //     failure here fails the whole sync — a verified-but-partial
        //     tree is exactly what the manifest exists to prevent.
        let external = Self.readExternalSourcesFile(in: paths.stagingDir)
        for (rel, masterPath) in external.sorted(by: { $0.key < $1.key }) {
            let dest = paths.stagingDir.appendingPathComponent(rel, isDirectory: true)
            let extArgs = rsyncArguments(externalSource: masterPath, stagingDir: paths.stagingDir, relativePath: rel)
            log("CatalogSync: rsync external \(rel) from \(masterPath)")
            let extOutcome = await rsyncRunner.run(args: extArgs, destDir: dest)
            if !extOutcome.succeeded {
                let reason = "rsync \(rel) exit \(extOutcome.exitCode): \(extOutcome.stderr.prefix(200))"
                log("CatalogSync: \(reason)")
                discardStaging()
                state.phase = .failed(reason: reason)
                return
            }
        }

        // 2. Verify manifest in the staging dir. If the master never wrote
        //    one (e.g. running an old build), refuse the swap — better to
        //    keep the user on their last-good snapshot than copy in
        //    something unverifiable.
        if let reason = stagedRefusal(in: paths.stagingDir) {
            log("CatalogSync: \(reason) — kept the last good set")
            discardStaging()
            state.phase = .failed(reason: reason)
            state.refusal = reason
            await refreshViewerCatalog()
            return
        }

        // 3. Atomic swap — rotate live → previous, move staging → live.
        do {
            try atomicSwap()
        } catch {
            let reason = "swap failed: \(error.localizedDescription)"
            log("CatalogSync: \(reason)")
            state.phase = .failed(reason: reason)
            return
        }
        // PeopleStoreChange is posted by atomicSwap itself, on success AND on
        // a swap that threw after moving something (GH #564).

        let now = Date()
        state.phase = .synced(at: now)
        state.lastSuccessfulSync = now
        Self.writeLastSyncTimestamp(now, to: paths.lastSyncFile)
        log("CatalogSync: sync complete at \(now)")
        await refreshViewerCatalog()
    }

    /// Why the staged set must not be swapped in, or nil when it verified.
    /// Phase 2: a manifest that does not name the sealed catalog.sqlite came
    /// from a master on an older build (catalog.json only) — refused with
    /// words that say so, before the hash walk.
    func stagedRefusal(in dir: URL) -> String? {
        if scope.carriesSQLiteSnapshot,
           let text = try? String(contentsOf: dir.appendingPathComponent("manifest.sha256"), encoding: .utf8),
           !CatalogViewerSnapshot.manifestNamesSnapshot(text) {
            return "manifest verify failed: the master publishes no catalog.sqlite (an older VideoScan there) — update the master"
        }
        do {
            try verifyManifest(in: dir)
            return nil
        } catch {
            return "manifest verify failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Viewer catalog (phase 2)

    /// Opens what the synced folder holds and swaps the records in; set by
    /// VideoScanApp on a viewer (VideoScanModel.showViewerCatalog). nil on
    /// the master and in tests that only exercise the transport.
    var viewerCatalogLoader: ((CatalogViewerSnapshot.Source) async -> ViewerCatalogStatus)?

    /// The manifest hash of the snapshot the viewer is showing, so an
    /// unchanged snapshot is not reloaded every 90 s.
    private var shownSnapshotHash: String?

    /// Why the status reads "kept the previous catalog" when the snapshot
    /// on screen is no longer in the synced folder.
    static let snapshotLeftWords = "the synced folder no longer holds the snapshot and its latch"

    /// Show what the live folder holds now: at launch (the last good
    /// snapshot, before the master answers) and after every sync attempt.
    /// A snapshot whose manifest hash is the one already shown is skipped.
    func refreshViewerCatalog() async {
        if isInert { return }
        guard mode == .viewer, let loader = viewerCatalogLoader else { return }
        let source = CatalogViewerSnapshot.source(in: paths.liveDir)
        let manifest = (try? String(contentsOf: paths.liveDir.appendingPathComponent("manifest.sha256"), encoding: .utf8)) ?? ""
        let hash = CatalogViewerSnapshot.snapshotHash(inManifest: manifest)
        if case .snapshot = source, let hash, hash == shownSnapshotHash { return }
        // A snapshot is already on screen and the folder no longer holds a
        // snapshot with its latch (a half-done swap moved the latch away):
        // the records shown are the last good catalog — never "nothing
        // synced" (QA r1 on slice 2b, 2026-10-21). Nothing is reloaded.
        let status: ViewerCatalogStatus
        if case .none = source, shownSnapshotHash != nil {
            status = .refused(Self.snapshotLeftWords)
        } else {
            status = await loader(source)
        }
        state.viewerCatalog = status
        if case .snapshot = status { shownSnapshotHash = hash }
        log("CatalogSync: viewer catalog — \(status.words ?? "nothing synced yet")")
    }

    // MARK: - Snapshot publishing (master side, phase 2)

    /// The master's publisher; nil on a viewer and until started.
    private(set) var snapshotPublisher: CatalogSnapshotPublisher?

    /// Start keeping viewer-catalog/catalog.sqlite current for the viewers
    /// (CatalogSnapshotPublisher). Each publish refreshes the manifest. No-op
    /// on a viewer and on an inert (test-host) instance. Idempotent.
    func startSnapshotPublishing(_ source: CatalogSnapshotPublisher.Source) {
        if isInert { return }
        guard mode == .master, snapshotPublisher == nil else { return }
        let publisher = CatalogSnapshotPublisher(
            liveDir: paths.liveDir, source: source, log: log,
            onPublished: { [weak self] in self?.scheduleManifestRefresh() })
        snapshotPublisher = publisher
        publisher.start()
    }

    // MARK: - Verify

    enum ManifestVerifyError: LocalizedError, Equatable {
        case missingManifest
        case malformedManifest(String)
        case missingFile(String)
        case hashMismatch(String)
        case ioError(String)

        var errorDescription: String? {
            switch self {
            case .missingManifest:        return "manifest.sha256 not present"
            case .malformedManifest(let s): return "malformed manifest line: \(s)"
            case .missingFile(let p):     return "file in manifest not in staging: \(p)"
            case .hashMismatch(let p):    return "sha256 mismatch: \(p)"
            case .ioError(let s):         return s
            }
        }
    }

    /// Recompute SHA-256 of each file listed in `<dir>/manifest.sha256` and
    /// compare. Throws on the first discrepancy. Exposed for tests.
    func verifyManifest(in dir: URL) throws {
        let manifestURL = dir.appendingPathComponent("manifest.sha256")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw ManifestVerifyError.missingManifest
        }
        let text: String
        do {
            text = try String(contentsOf: manifestURL, encoding: .utf8)
        } catch {
            throw ManifestVerifyError.ioError(error.localizedDescription)
        }
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            // Format: "<64 hex>  <relpath>"
            guard let sep = line.range(of: "  ") else {
                throw ManifestVerifyError.malformedManifest(line)
            }
            let expectedHash = String(line[..<sep.lowerBound])
            let relPath = String(line[sep.upperBound...])
            let fileURL = dir.appendingPathComponent(relPath)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw ManifestVerifyError.missingFile(relPath)
            }
            let actualHash: String
            do {
                actualHash = try Self.sha256Hex(of: fileURL)
            } catch {
                throw ManifestVerifyError.ioError("hash \(relPath): \(error.localizedDescription)")
            }
            if actualHash != expectedHash {
                throw ManifestVerifyError.hashMismatch(relPath)
            }
        }
    }

    // MARK: - Atomic swap

    /// Replace the live synced set with the staged copy.
    ///
    /// We can't `mv staging live` directly because live also contains
    /// per-machine state we deliberately exclude from sync (sqlite caches,
    /// scan_jobs/, last_sync.txt, .sync-staging itself). So, per scope path
    /// (nested paths keep their parents: `family-tree/compiled`):
    ///
    ///   - live and staged both present: move live aside (into the staging
    ///     dir), move staged in, move the aside to the staged path.
    ///   - only staged present: move it in. Only live present (the master
    ///     dropped it): move it out, to the staged path.
    ///
    /// Every move goes through `move` (`renameIntoPlace`): rename(2) for a
    /// directory, which atomically replaces an EMPTY one — the only thing a
    /// People reader can leave in the gap (POIStorage.storeDir's getter
    /// mkdirs a missing POI/, off the main actor) — and refuses a non-empty
    /// one; a no-clobber rename for a file. So no move ever destroys data.
    /// (RENAME_SWAP would close the gap entirely, but it wedged the kernel on
    /// 2026-09-14 and is banned: DECISIONS 2026-10-07.)
    ///
    /// Every successful move is journalled. Any move that throws undoes the
    /// journal, last move first. If an undo fails too, the old generation is
    /// (partly) still in the staging dir, which the next sync's rsync would
    /// wipe — so the whole staging dir is moved to a `.sync-recovery-*`
    /// folder no sync touches (`protectLeftovers`; if even that fails, it is
    /// left where it is and no sync rsyncs into it — `stagingIsSafeToReuse`).
    ///
    /// When every path is done, the staging dir — now exactly the old live
    /// set — becomes .sync-previous (`publishPrevious`): the older previous
    /// is renamed aside first and deleted only after the new one is in
    /// place. A publish that fails restores the older previous, protects the
    /// retired generation, and throws: the sync is not reported clean.
    ///
    /// A power loss mid-swap can still leave a mixed set; the next
    /// successful sync re-mirrors from the master, and the viewer is
    /// read-only so there's nothing user-typed to lose. Staging lives inside
    /// the live root (one volume); across volumes rename(2) is EXDEV and the
    /// swap rolls back rather than copy.
    func atomicSwap() throws {
        let fm = FileManager.default
        // GH #550/#564: tell the in-memory People projections whenever the
        // live set changed — armed by the first successful move that touched
        // live (a move aside included: a reader may have seen the gap), so a
        // swap that failed and rolled back still posts; one that never
        // touched live posts nothing.
        // C++ analogy: an RAII guard whose destructor fires the signal on
        // every exit path, armed by the first mutation.
        var liveTouched = false
        defer { if liveTouched { PeopleStoreChange.post(to: peopleChanges) } }

        var journal: [(from: URL, to: URL)] = []
        func step(_ from: URL, _ to: URL, touchesLive: Bool) throws {
            try move(from, to)
            journal.append((from, to))
            if touchesLive { liveTouched = true }
        }
        do {
            for entry in scope.swapPaths {
                let live = paths.liveDir.appendingPathComponent(entry)
                let staged = paths.stagingDir.appendingPathComponent(entry)
                switch (fm.fileExists(atPath: live.path), fm.fileExists(atPath: staged.path)) {
                case (true, true):
                    let aside = staged.deletingLastPathComponent()
                        .appendingPathComponent(".\(staged.lastPathComponent).old-\(UUID().uuidString)")
                    try step(live, aside, touchesLive: true)
                    try step(staged, live, touchesLive: true)
                    try step(aside, staged, touchesLive: false)
                case (false, true):
                    try fm.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try step(staged, live, touchesLive: true)
                case (true, false):
                    try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try step(live, staged, touchesLive: true)
                case (false, false):
                    continue
                }
            }
        } catch {
            // A clean rollback put every old copy back: staging holds only the
            // master's data. Otherwise it holds (part of) the old generation.
            if rollBack(journal) { discardStaging() } else { protectLeftovers(why: "a rollback move failed") }
            throw error
        }
        try publishPrevious()
    }

    /// Undo `journal`, last move first; true when every undo succeeded. A
    /// failed undo is logged and the rest still run (no move clobbers, so a
    /// failed one only leaves a copy where it was).
    private func rollBack(_ journal: [(from: URL, to: URL)]) -> Bool {
        var restored = true
        for (from, to) in journal.reversed() {
            do { try move(to, from) } catch {
                restored = false
                log("CatalogSync: ROLLBACK FAILED: \(to.path) could not go back to \(from.path): \(error.localizedDescription)")
            }
        }
        if restored, !journal.isEmpty {
            // True of THIS swap only: an earlier failed rollback may already
            // have moved part of an older generation to a recovery folder.
            log("CatalogSync: swap rolled back \(journal.count) move(s); live is as it was before this swap")
        }
        return restored
    }

    /// The staging dir holds (part of) a generation that is no longer live
    /// and that the next sync's rsync would wipe: move all of it to
    /// `.sync-recovery-<epoch>-<id>` beside it, which no sync touches.
    /// Returns where it went, or nil when that move failed — the staging dir
    /// then stays where it is, and `stagingIsSafeToReuse` keeps every later
    /// sync (this process or a relaunch) from rsyncing into it.
    ///
    /// Never pruned automatically (Codex round 2: a later failure can make a
    /// recovery folder holding only an empty POI/, and keep-newest-N then
    /// deleted the only real copy). One appears only when a swap AND its
    /// rollback both failed; every sync logs how many there are. Removing
    /// them is a user action (#568). Worst-case disk: one copy of the
    /// mirrored set per double failure.
    @discardableResult
    private func protectLeftovers(why: String) -> URL? {
        let name = String(format: "%@%012d-%@", Self.recoveryPrefix, Int(Date().timeIntervalSince1970),
                          String(UUID().uuidString.prefix(8)))
        let recovery = paths.stagingDir.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        do {
            try move(paths.stagingDir, recovery)
        } catch {
            log("CatalogSync: \(why), and the old generation could NOT be moved out of \(paths.stagingDir.path) "
                + "(\(error.localizedDescription)) — no sync will use that staging dir until it is")
            return nil
        }
        log("CatalogSync: \(why) — the old generation is kept at \(recovery.path); no sync touches it")
        return recovery
    }

    static let recoveryPrefix = ".sync-recovery-"

    /// The staging dir holds only data rsync'd from the master (a failed or
    /// refused sync, a swap whose rollback put every old copy back): drop it,
    /// so that a staging dir found at the start of a sync is ALWAYS one that
    /// may hold an old generation. If the removal fails, the next sync moves
    /// it to a recovery folder instead — safe, one spare folder.
    private func discardStaging() {
        guard FileManager.default.fileExists(atPath: paths.stagingDir.path) else { return }
        do { try FileManager.default.removeItem(at: paths.stagingDir) } catch {
            log("CatalogSync: could not drop the staging dir \(paths.stagingDir.path): \(error.localizedDescription)")
        }
    }

    /// Before any rsync. A successful swap turns the staging dir into
    /// .sync-previous, and every other ending drops it (`discardStaging`) —
    /// except a swap whose rollback failed, or a crash. So a staging dir
    /// present now may hold an old generation, in this process or after a
    /// relaunch, with no state to persist: move it to a recovery folder
    /// first, and while that fails, do not sync (rsync --delete would wipe
    /// it). Also logs how many recovery folders exist.
    private func stagingIsSafeToReuse() -> Bool {
        let parent = paths.stagingDir.deletingLastPathComponent()
        let recoveries = ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
            .filter { $0.hasPrefix(Self.recoveryPrefix) }.count
        if recoveries > 0 {
            log("CatalogSync: \(recoveries) recovery folder(s) (\(Self.recoveryPrefix)*) in \(parent.path) hold older generations; none is removed automatically")
        }
        guard FileManager.default.fileExists(atPath: paths.stagingDir.path) else { return true }
        return protectLeftovers(why: "a staging dir was left by an earlier sync") != nil
    }

    /// Why a swap that put the new set live still did not end cleanly.
    struct PreviousNotKept: LocalizedError {
        let underlying: String
        /// The recovery folder the retired generation went to, or nil when
        /// that move failed too (it is then in the poisoned staging dir).
        let keptAt: URL?
        var errorDescription: String? {
            "the new set is live, but the previous set could not be kept as .sync-previous (\(underlying)); "
                + (keptAt.map { "it is at \($0.path)" }
                   ?? "it is still in the staging dir, which no sync will use until it has been moved out")
        }
    }

    /// Staging (the generation just retired from live) becomes
    /// .sync-previous. The older previous is renamed aside first and deleted
    /// only once the new one is in place; on failure it goes back.
    private func publishPrevious() throws {
        let fm = FileManager.default
        let previous = paths.previousDir
        let older = previous.deletingLastPathComponent()
            .appendingPathComponent("\(previous.lastPathComponent).older-\(UUID().uuidString)")
        let hadPrevious = fm.fileExists(atPath: previous.path)
        do {
            if hadPrevious { try move(previous, older) }
            do { try move(paths.stagingDir, previous) } catch {
                if hadPrevious {
                    do { try move(older, previous) } catch let back {
                        log("CatalogSync: the older .sync-previous could not go back; it is at \(older.path): "
                            + back.localizedDescription)
                    }
                }
                throw error
            }
        } catch {
            let keptAt = protectLeftovers(why: "the retired generation could not become .sync-previous")
            throw PreviousNotKept(underlying: error.localizedDescription, keptAt: keptAt)
        }
        if hadPrevious {
            do { try fm.removeItem(at: older) } catch {
                log("CatalogSync: could not drop the older .sync-previous at \(older.path): \(error.localizedDescription)")
            }
        }
    }

    /// One move of the swap: rename(2) for a directory — it replaces an EMPTY
    /// directory at `to` atomically (what a reader's mkdir leaves) and
    /// refuses a non-empty one (ENOTEMPTY) — and a no-clobber rename for
    /// anything else (EEXIST if `to` exists). Never destroys data.
    /// C++ analogy: std::rename, minus FileManager's "destination exists"
    /// refusal for an empty directory, plus no-clobber for files.
    nonisolated static func renameIntoPlace(_ from: URL, _ to: URL) throws {
        var info = stat()
        let isDirectory = lstat(from.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
        let rc = from.withUnsafeFileSystemRepresentation { src in
            to.withUnsafeFileSystemRepresentation { dst -> Int32 in
                guard let src, let dst else { errno = EINVAL; return -1 }
                if isDirectory { return rename(src, dst) }
                return renamex_np(src, dst, UInt32(RENAME_EXCL))
            }
        }
        if rc != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // MARK: - last_sync.txt persistence

    /// ISO-8601 string. Plain text so a user can `cat` it. Also read by
    /// Catalog Database Info… off the main actor (hence nonisolated).
    nonisolated static func readLastSyncTimestamp(at url: URL) -> Date? {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let fmt = ISO8601DateFormatter()
        return fmt.date(from: trimmed)
    }

    private static func writeLastSyncTimestamp(_ date: Date, to url: URL) {
        let fmt = ISO8601DateFormatter()
        let s = fmt.string(from: date) + "\n"
        try? s.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - CatalogStoreObserver bridge

/// On the master, every catalog write triggers a manifest refresh so the
/// next viewer sync verifies cleanly. On a viewer, this is a no-op (the
/// data layer also refuses the write, so we'd never get here anyway).
extension CatalogSync: CatalogStoreObserver {
    func catalogStoreDidWrite(_ store: CatalogStore) {
        // Off-main + coalesced — never hash the catalog on the UI thread
        // in response to a save (#161).
        scheduleManifestRefresh()
    }
}
