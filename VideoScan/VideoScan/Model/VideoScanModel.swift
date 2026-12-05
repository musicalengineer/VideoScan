import Foundation
import SwiftUI
import Combine
import Darwin
import AVFoundation
import SQLite3

// MARK: - Model

@MainActor
final class VideoScanModel: ObservableObject {
    /// Launch-phase timings (fix D, 2026-11-02): started here, the first
    /// stored property, so "total" runs from model init. One line per launch.
    let launchPhases = LaunchPhaseClock()
    @Published var records: [VideoRecord] = [] {
        // Keeps the O(1) chrome counters honest — see `dossierCounts`.
        // Covers every array-level mutation (scan commit, import, delete,
        // purge, live-reload append). In-place field writes that don't
        // touch the array (dossier writeback, provenance stamping) call
        // noteCatalogChangedForDossierCounts() at their own sites.
        didSet {
            noteCatalogMutated()
            noteCatalogChangedForDossierCounts()
            noteVolumeStatusesStale()
            noteVolumeRenameCandidatesStale()
            // Path-index staleness (ride-along 2026-07-14): fullPaths
            // PERSIST across rescans, so a same-count array swap would
            // stale-HIT the path map and hand back an orphaned record
            // — a dossier writeback to it would be silently lost. O(1)
            // un-latch; cheap enough for per-file live-reload appends.
            recordIndex.invalidate()
            recordPathIndex.invalidate()
            // GH #528: the date seam's twin leg (digest → live archived copy).
            archivedContentIndex.invalidate()
            // GH #371: the People-tab pick lookups (id / path / digest).
            featuredPickCatalog.invalidate()
            // Hallie's filename memo too (codex #1020 item 1): a row
            // replaced by a PREBUILT record (`records[i] = decoded`) keeps
            // the buffer, the version and the identity generation — no
            // field write happens — so only this un-latch sees it.
            hallieRecordIndex.invalidate()
            // Background preview sweep (2026-07-27): re-diff against the
            // disk cache once records settle. Debounced inside the
            // service; no-op while the checkbox is off.
            previewSweep.noteCatalogChanged()
            // Archive Angel phase 2: rescore once the catalog settles (5-min debounce).
            archiveAngel.catalogChanged()
        }
    }
    /// True when this session may not edit the catalog: a viewer Mac, a
    /// refused SQLite launch, a read-only catalog.sqlite, or a Switch in
    /// progress. Views disable Combine / Archive / Delete affordances on
    /// it; the CatalogStore layer also refuses writes — this flag is the
    /// UI half of the belt-and-suspenders. App code never assigns it: it
    /// is `readOnlyFacts.modelReadOnly`, written by `updateReadOnlyFacts`
    /// (a source sensor pins that). Tests may still poke it directly.
    @Published var isReadOnly: Bool = false

    /// Why the session is read-only, one fact per owner (launch, role,
    /// Switch). See CatalogReadOnlyFacts.swift.
    private(set) var readOnlyFacts = CatalogReadOnlyFacts()
    /// Edits accepted while this session was writable did not reach
    /// catalog.sqlite when it became read-only (codex cycle #116 F1): the
    /// quit must still rescue them. nil = nothing at risk from that switch.
    private(set) var unsavedFromWritableSession: String?

    /// Relocate Bucket E: is a witness an independent copy, off the drive
    /// being emptied? Production compares devices + inodes. Test seam only:
    /// hermetic tests whose "volumes" are sibling temp folders on one disk
    /// swap in `RelocateReconcile.witnessIsNotTheSourceFile`.
    var relocateWitnessIndependence: WitnessIndependenceProbe = RelocateReconcile.witnessIsOffTheSourceDrive
    @Published var isScanning: Bool = false
    @Published var isCombining: Bool = false
    /// §3 Relocate Job Queue — backing store for the per-volume queue.
    /// Each user "Run/Add to Queue" click appends one job; the queue is
    /// strictly serial (a parallel-to-the-user illusion). See
    /// `VideoScanModel+RelocateQueue.swift` and
    /// docs/design/relocate_volume_plan.md §3.
    @Published var relocateQueue: [RelocateQueuedJob] = []
    /// Handle to the currently-running relocate runner Task, retained so
    /// the user can cancel an in-flight job. Cancellation is cooperative:
    /// `runRelocate`'s copy loop checks `Task.isCancelled` between files
    /// (see `cancelActiveRelocate()`). Not `@Published` — it's an internal
    /// control handle, not view state.
    var relocateRunnerTask: Task<Void, Never>?
    /// True while any queued job is in flight. Replaces the prior stored
    /// `isRelocating: Bool` — kept as a computed property so existing UI
    /// gating (`disabled(model.isRelocating)`, the in-flight progress
    /// sheet binding, RelocateSheet's `canRelocate`) keeps working
    /// unchanged. Drives `.reconciling`, `.copying`, and `.awaitingDone`
    /// — the user-facing definition of "something's happening."
    var isRelocating: Bool {
        relocateQueue.contains { $0.isInFlight }
    }

    /// Distinct from `isRelocating`: this is true ONLY while a job is in
    /// .reconciling or .copying — NOT during .awaitingDone. The progress
    /// sheet binds to this so it dismisses the moment the work finishes,
    /// freeing SwiftUI's single-sheet stack to render the post-flight
    /// summary sheet (which is bound to `pendingRelocateSummary`). Without
    /// this distinction the progress sheet stayed up while .awaitingDone
    /// held isRelocating true, blocking the summary from ever appearing —
    /// the "stuck at preparing" bug observed 2026-05-31.
    var isRelocateActivelyWorking: Bool {
        relocateQueue.contains { job in
            switch job.status {
            case .reconciling, .copying: return true
            default: return false
            }
        }
    }
    /// §1B Retire Volume — set by `runRelocate` when the just-completed
    /// run leaves 100% of the source volume's catalogued records marked
    /// `.manuallyDeleted`. The UI binds a sheet to this; selecting Retire
    /// or Skip clears it. nil ⇒ no pending offer. Carries the source
    /// volume root path so the sheet doesn't have to recompute.
    @Published var pendingRetireOffer: PendingRetireOffer?
    /// Post-Apply summary sheet payload. Set unconditionally at the end of
    /// `runRelocate` (both real runs AND dry runs). The UI binds a
    /// `.sheet(item:)` to this. The sheet's Done button is the ONLY trigger
    /// that fires `maybeOfferRetire` — Rick has to see the verification
    /// summary before the Retire prompt can appear. See
    /// docs/design/relocate_volume_plan.md (§1A summary-sheet note).
    @Published var pendingRelocateSummary: RelocateSummary?
    /// Live (done, total) of the reconcile classify loop — nil when no
    /// reconcile is running. One channel serves both the Jobs panel and
    /// the progress sheet because the relocate queue is strictly serial.
    /// (2026-07-06: the reconcile used to run minutes with an
    /// indeterminate bar and a silent log — "2 weeks or 20 minutes".)
    @Published var reconcileProgress: (done: Int, total: Int)?
    @Published var isCorrelating: Bool = false
    @Published var isAnalyzingDuplicates: Bool = false
    @Published var isDeletingDuplicates: Bool = false
    /// An unfinished Delete Duplicates plan found at launch (Rick
    /// 2026-09-20: quit + resume). Set by
    /// `checkForUnfinishedDeleteDuplicatesPlans`; the MFO window and the
    /// main window OFFER Resume / Discard. Never resumed automatically.
    @Published var pendingDeleteDuplicatesResume: DeleteDuplicatesPlan?
    /// Scan-target IDs currently undergoing a Verify pass. Verify uses
    /// `target.status = .scanning` for its lifecycle plumbing, so this set
    /// is the only way to distinguish a verify from a fresh scan in the UI.
    /// Read by VolumeUIStatus.compute().
    @Published var verifyingTargetIDs: Set<UUID> = []
    /// True while `backfillAllProvenance` is running. Drives the
    /// "Backfilling" badge in VolumeStatusView.
    @Published var isBackfillingProvenance: Bool = false
    /// Progress text shown in toolbar during correlate/duplicate operations
    @Published var correlateStatus: String = ""
    @Published var duplicateStatus: String = ""
    @Published var avidBinResults: [AvbBinResult] = []
    @Published var scanTargets: [CatalogScanTarget] = [] {
        // Add / remove / `notifyTargetsChanged()` republish — every
        // per-target projection keys off the target list (codex #1393).
        didSet { noteCatalogMutated() }
    }
    /// Set by other views to ask the Volumes window to open with a specific
    /// volume pre-selected. The window consumes and clears this on appear /
    /// change. Lets the Archive sidebar (and future badges elsewhere) deep-
    /// link into the editor without a separate routing layer.
    @Published var pendingVolumesSelectionID: UUID?
    @Published var outputCSVPath: String = ""
    // previewImage / previewFilename: PreviewService (forwarders below).
    /// Set by Archive tab to navigate the Catalog tab to a specific record.
    @Published var pendingCatalogSelection: UUID?
    /// When true, Show Pair mode: filter catalog to show the selected file
    /// and its correlated pair instead of just the one file.
    @Published var pendingCatalogPairMode: Bool = false
    /// Set by Catalog tab to navigate the Archive tab to a specific record.
    @Published var pendingArchiveSelection: UUID?
    /// Search term to carry into the Archive tab alongside
    /// `pendingArchiveSelection` (2026-08-22: a catalog search whose hits
    /// are all archived hands the query over so every hit is listed there,
    /// not just the highlighted first one). Consumed with the selection.
    @Published var pendingArchiveSearch: String?
    /// The file(s) currently "under the microscope" — persists across tab
    /// switches so both Catalog and Archive highlight the same set. Includes
    /// the primary record plus any duplicate-group members.
    @Published var focusedMediaIDs: Set<UUID> = []
    /// Caption for the Catalog focus banner the next time `focusedMediaIDs`
    /// is restored (nil → the default "A/V Pair focus"). Set by the
    /// catalog audit's "Show me" (2026-08-19); consumed once.
    @Published var pendingFocusLabel: String?
    /// A confirmed event (a Catalog folder) to reveal: Triage ▸ Events'
    /// "Show in Catalog" sets it and switches to the Catalog tab; the
    /// Catalog turns Show ▸ As folders on, clears the focus and search,
    /// and hands it to the after-make reveal (`pendingFolderReveal`),
    /// which selects the folder and opens its triangle. Consumed once.
    @Published var pendingCatalogFolderReveal: UUID?
    // previewOfflineVolumeName / previewUnavailable / filmstripState:
    // PreviewService (GH #337 slice 1; forwarders in the Preview section).

    /// Set by an operation that can't proceed because an external tool
    /// is missing (e.g. ffmpeg not installed). The view binds an alert to
    /// this; clearing it dismisses the dialog. Prevents the silent-no-op
    /// failure mode where Scan just sits there because every probe fails.
    @Published var missingDependency: MissingDependency?

    /// Force SwiftUI to recompute volumeTableRows when target properties
    /// (phase, reachability, etc.) change. Reassigning the array triggers
    /// @Published even though the contents are the same references —
    /// this is the nuclear option that works through NSSplitView hosting.
    func notifyTargetsChanged() {
        scanTargets = scanTargets
        // Role/trust/retire edits change the safe-witness resolution, so
        // the cached retire statuses are stale too.
        noteVolumeStatusesStale()
    }

    /// Revision counter for in-place mutations of `records` that don't
    /// change the array count — currently the Bucket-D adoption path
    /// rewrites `fullPath` on existing records without adding/removing
    /// entries. Bumping this flips the published value and lets
    /// ContentView's per-volume aggregate cache invalidate. Pure count
    /// triggers aren't enough because a Bucket-D move shifts records
    /// from one volume's bucket to another without changing total
    /// count.
    @Published var volumeAggregatesRevision: Int = 0

    /// Bump the per-volume aggregate cache so ContentView rebuilds its
    /// `[UUID: VolumeAggregate]` map. Call after any bulk in-place
    /// mutation of `records` that doesn't change overall count.
    func notifyVolumeAggregatesStale() {
        volumeAggregatesRevision &+= 1
        noteCatalogMutated()
        // In-place fullPath/archiveStage rewrites (Bucket-D adoption,
        // Relocate disposal) shift records between volumes without an
        // array-level mutation — the retire-status cache must follow.
        noteVolumeStatusesStale()
    }

    // MARK: - Cached chrome counts (2026-07-02 feedback-storm fix)
    //
    // Always-visible toolbar chrome (DossierToolbarChip) used to reduce
    // over the whole `records` array INSIDE view body per invalidation.
    // At 90k records × per-file dashboard invalidations during a scan,
    // that recount was one leg of the three-leg feedback storm that
    // stretched the RicksBackups sweep to 14.5h. Rule: NO O(records)
    // work in view bodies — chrome reads this cached value; the model
    // recomputes it (debounced, 250 ms) on catalog mutation. Pinned by
    // DossierCountsCacheTests.

    struct DossierCounts: Equatable {
        var dossiered: Int = 0
        var total: Int = 0
    }

    /// O(1) dossier progress for chrome views. Never compute this from
    /// `records` inside a view body.
    @Published private(set) var dossierCounts = DossierCounts()
    /// Test hook: proves reads never recompute (N reads between
    /// mutations = 1 computation).
    private(set) var dossierCountsRecomputeCount = 0
    private var dossierCountsRefreshScheduled = false

    /// Debounced invalidation — cheap enough to call from per-record
    /// loops. Coalesces any burst of catalog mutations into ONE
    /// recompute 250 ms later.
    func noteCatalogChangedForDossierCounts() {
        // In-place record edits (stars, people, dates, notes, dossier
        // writeback) reach the Archive Angel Assessment through here too —
        // the sweep debounces, so a burst is one re-score (2026-09-10).
        archiveAngel.catalogChanged()
        // The Triage tab's snapshot (2026-10-03) — its own coalescing; a
        // no-op unless the tab is on screen.
        noteTriageCatalogChanged()
        guard !dossierCountsRefreshScheduled else { return }
        dossierCountsRefreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.dossierCountsRefreshScheduled = false
            self?.refreshDossierCountsNow()
        }
    }

    /// O(1) "any A/V pairs exist" flag for toolbar chrome (Show Pairs
    /// Only toggle). Body evals used to build the FULL correlatedPairs
    /// array just to ask isEmpty (2026-07-05 beachball arc).
    @Published private(set) var hasAnyPairs = false

    /// Cached "Delete duplicates on volume X" menu payload. Was computed
    /// in ContentView's body — two full-catalog passes with per-record
    /// volumeRoot() string work, per body evaluation (2026-07-05 arc).
    @Published private(set) var deletableDupVolumes: [(path: String, count: Int)] = []

    /// Rick's own places, by frequency then name — the inspector's Place
    /// picker (2026-09-12). Rides the same debounced catalog-change pass
    /// as dossierCounts (records didSet + the mutation notification), so
    /// the picker never touches `records` itself. Logic in
    /// VideoScanModel+UserPlaces.swift; the storage lives here because
    /// extensions cannot add stored properties.
    @Published var userPlaceRoster = UserPlaceRoster()
    var userPlaceRosterTask: Task<Void, Never>?

    /// Analyze panel + Catalog "Analyze" menu coverage (Phase A trial,
    /// 2026-10-02). ONE observed object, equality-gated, refreshed off-main
    /// on the same debounced catalog-change pass as `dossierCounts` — so
    /// the menu and the panel read O(1) and never walk `records`. Logic in
    /// Analyze/VideoScanModel+AnalyzeCoverage.swift; storage lives here
    /// because extensions cannot add stored properties.
    let analyzeCoverageSnapshot = AnalyzeCoverageSnapshot()
    var analyzeCoverageTask: Task<Void, Never>?
    /// Catalog Status (2026-10-16): the ONE freshness snapshot every
    /// attention surface observes (chip, toolbar dot, menu row, band),
    /// published from the same pass. Logic in Analyze/CatalogFreshnessSnapshot.swift.
    let catalogFreshness = CatalogFreshnessSnapshot()
    /// Footage folders (Show ▸ Folders, 2026-10-16; one view 2026-11-17):
    /// the ONE snapshot the Catalog's folder view observes — the join
    /// (families, folders, summaries) from the same debounced pass, only
    /// while the option is on and the pane is on screen. Logic in
    /// Catalog/FootageFoldersSnapshot.swift; storage lives here because
    /// extensions cannot add stored properties.
    let footageFolders = FootageFoldersSnapshot()
    var footageFoldersTask: Task<Void, Never>?
    var footageFoldersWanted = false
    /// A finished Transcode / Reformat / Trim / Repair / Clean Up job's
    /// derivative entered the catalog (`adoptDerivative`); the Catalog
    /// pane selects and reveals it. nil until the first one this session.
    @Published var lastDerivativeLanding: DerivativeLanding?
    /// "Update everything stale": one kind at a time through the runner.
    let catalogStatusUpdateQueue = CatalogStatusUpdateQueue()
    /// The two run markers beside catalog.json (fullhash-backfill.json,
    /// catalog-audit.json). Model-owned since 2026-10-16 so every surface
    /// that starts the job (Catalog menu, Analyze panel, the band) hands
    /// the SAME marker to it; VideoScanApp attaches them at launch.
    let fullHashResumeMarker = FullHashBackfillResumeMarker()
    let catalogAuditRunMarker = CatalogAuditRunMarker()
    /// The dossier Analysis Scope the coverage math uses (decides which
    /// audio-only files are "eligible"). The Analyze panel mirrors the
    /// orchestrator's live scope into this; default = the app default.
    var analyzeCoverageScope = AnalysisScope() {
        didSet { if analyzeCoverageScope != oldValue { scheduleAnalyzeCoverageRefresh() } }
    }

    /// The Triage tab's steward pane (trial UI, 2026-10-03; design §5.6):
    /// the queue of cases, built off-main from one projection pass on the
    /// same debounced catalog-change pass — but only once the pane has
    /// been on screen this launch (`stewardWanted`). Logic in
    /// Steward/VideoScanModel+Steward.swift; storage lives here because
    /// extensions cannot add stored properties.
    let stewardSnapshot = StewardSnapshot()
    var stewardTask: Task<Void, Never>?
    var stewardWanted = false
    /// Steward panes on screen right now — `stewardWanted` follows it, so
    /// the queue stops rebuilding when the Triage tab is left (QA F9).
    var stewardPaneCount = 0
    /// Where the pane's Skip memory lives (tests hand in their own suite).
    var stewardDefaults: UserDefaults = .standard
    /// While a pane is on screen: the Angel's picks changing (a sweep, a
    /// batch) rebuilds the queue, debounced (QA F9).
    var stewardAngelWatch: AnyCancellable?

    /// Everything the Triage tab draws (2026-10-03): sidebar counts, the
    /// status bar's numbers and the table's rows for the current filter /
    /// search / sort — built off-main from one projection pass, only while
    /// a Triage tab is on screen. The tab observes THIS, not the model.
    /// Logic in Catalog/VideoScanModel+TriageSnapshot.swift; storage lives
    /// here because extensions cannot add stored properties.
    let triageSnapshot = TriageSnapshot()
    var triageTask: Task<Void, Never>?
    /// Triage tabs on screen right now (0 = nothing is built or kept).
    var triageViewers = 0
    var triageQuery = TriageQuery()
    /// The last main-actor projection, reused when only the query changes;
    /// nil = the catalog moved since. Dropped when the tab leaves the screen.
    var triageProjection: TriageProjection?
    /// A build that finishes after a NEWER one was started must not publish.
    var triageGeneration: UInt64 = 0
    var triageRefreshScheduled = false
    var triageCatalogDirty = false
    /// Test hook: how many times the O(records) projection actually ran.
    var triageProjectionCount = 0
    /// How long the last projection took — stretches the debounce on a
    /// large catalog (see `triageDebounceNanos`).
    var triageLastProjectionNanos: UInt64 = 0
    /// "Is this path's drive connected?" — a seam so tests don't depend on
    /// what is plugged in.
    var triageReachability: @Sendable (String) -> Bool = { VolumeReachability.isReachable(path: $0) }

    /// Immediate recompute — the ONLY place the O(records) count runs.
    /// Piggybacked (2026-07-05): the pair flag and the deletable-dups
    /// menu payload ride the same debounced catalog-change pass, so
    /// chrome reads stay O(1) with no extra invalidation machinery.
    func refreshDossierCountsNow() {
        dossierCountsRecomputeCount += 1
        var dossiered = 0
        var anyPairs = false
        for record in records {
            if record.dossierProcessedAt != nil { dossiered += 1 }
            if record.pairedWith != nil { anyPairs = true }
        }
        let fresh = DossierCounts(dossiered: dossiered, total: records.count)
        if fresh != dossierCounts {
            dossierCounts = fresh
        }
        if anyPairs != hasAnyPairs {
            hasAnyPairs = anyPairs
        }
        // QA P2-2: diff before publishing — tuples aren't Equatable, so
        // compare element-wise rather than invalidating dependents on
        // every debounced tick.
        let freshDeletable = volumesWithDeletableDuplicates()
        let changed = freshDeletable.count != deletableDupVolumes.count
            || !zip(freshDeletable, deletableDupVolumes).allSatisfy {
                $0.path == $1.path && $0.count == $1.count
            }
        if changed {
            deletableDupVolumes = freshDeletable
        }
        // Place picker roster (2026-09-12) — projected here, counted off-main.
        scheduleUserPlaceRosterRefresh()
        // Analyze coverage (2026-10-02) — same pass, same off-main pattern.
        scheduleAnalyzeCoverageRefresh()
        // Footage folders (2026-10-16) — same pass; a no-op unless the
        // Catalog's folder view is on screen.
        scheduleFootageFoldersRefresh()
        // Steward pane cases (2026-10-03) — same pass; a no-op until the
        // pane has been shown.
        scheduleStewardRefresh()
    }

    // MARK: - Cached per-volume retire statuses (2026-07-05 beachball fix)
    //
    // VolumesWindow used to compute retire readiness INSIDE its body: four
    // full-catalog sweeps per volume row per body evaluation (~8M
    // PathScope comparisons per keystroke in the notes field — 91% of a
    // 20 s main-thread sample). Same rule as dossierCounts above: NO
    // O(records) work in view bodies. Rows read this cache; the model
    // rebuilds it off the main thread (debounced 300 ms) whenever the
    // catalog or the scan targets change. Pinned by VolumeStatusCacheTests.

    /// O(1) per-volume retire readiness for the Volumes window, keyed by
    /// the target's `searchPath`. Never compute retire status from
    /// `records` inside a view body — read this.
    @Published private(set) var volumeStatusCache: [String: VolumeRetireStatus] = [:]
    /// Test hook: proves reads never recompute (mirrors
    /// `dossierCountsRecomputeCount`).
    private(set) var volumeStatusRecomputeCount = 0
    /// Debounce flag for `noteVolumeStatusesStale()`.
    var volumeStatusRefreshScheduled = false
    /// Generation stamp: a rebuild that finishes after a NEWER
    /// invalidation must not publish its stale result.
    var volumeStatusGeneration: UInt64 = 0

    /// Cache lookup for a volume row. Missing entry (cache still warming
    /// up) returns `.empty` — fail-safe: `canRetire` is false, so a cold
    /// cache can never enable a destructive action it shouldn't.
    func volumeStatus(for searchPath: String) -> VolumeRetireStatus {
        volumeStatusCache[PathScope.normalize(searchPath)] ?? .empty
    }

    /// Bookkeeping for the test hook — called by the rebuild in
    /// VideoScanModel+VolumeStatusCache.swift when it actually recomputes.
    func countVolumeStatusRecompute() {
        volumeStatusRecomputeCount += 1
    }

    /// Publish a freshly-computed status dictionary. Same-file setter for
    /// the `private(set)` cache — ONLY the rebuild in
    /// VideoScanModel+VolumeStatusCache.swift may call this.
    func publishVolumeStatuses(_ fresh: [String: VolumeRetireStatus]) {
        if fresh != volumeStatusCache {
            volumeStatusCache = fresh
        }
    }

    // MARK: - Cached volume-rename candidates (feature/volume-rename-migration)
    //
    // "Crucial2TB was renamed to CrucialX9" detection — an offline scan
    // target whose records' consensus volumeUUID matches a currently
    // mounted volume at a different path. Same shape as volumeStatusCache
    // above: NO O(records) work in view bodies; rows read the dictionary
    // (O(1)), the model rebuilds it off-main (debounced 500 ms) when the
    // catalog changes or volumes mount/unmount. Detection, migration, and
    // the value types live in VideoScanModel+VolumeRenameMigration.swift;
    // the stored properties are here because extensions can't add them.

    /// O(1) per-target rename candidates for the scan-targets table badge,
    /// keyed by the target's NORMALIZED searchPath. Never compute rename
    /// detection from `records` inside a view body — read this.
    @Published private(set) var volumeRenameCache: [String: VolumeRenameCandidate] = [:]
    /// Test hook: proves reads never recompute (mirrors
    /// `volumeStatusRecomputeCount`).
    private(set) var volumeRenameRecomputeCount = 0
    /// Debounce flag for `noteVolumeRenameCandidatesStale()`.
    var volumeRenameRefreshScheduled = false
    /// Generation stamp: a rebuild that finishes after a NEWER invalidation
    /// must not publish its stale result.
    var volumeRenameGeneration: UInt64 = 0
    /// Normalized old searchPath of the migration currently running, or
    /// nil. Serializes migrations (one at a time — they rewrite `records`
    /// in place).
    @Published var volumeRenameMigrationInFlight: String?
    /// Scan-target id of the migration currently running — drives the
    /// row-level SpinningRing (the row's path flips old→new mid-flight,
    /// so the path-keyed cache can't anchor the indicator; the id can).
    @Published var volumeRenameMigrationInFlightTargetID: UUID?
    /// Auto/ask dialog payload (informational after an auto-migration,
    /// question for the ask tier, refusal for a failed manual check).
    /// The UI binds an alert to this; the model's accept/dismiss/undo
    /// handlers clear it.
    @Published var pendingVolumeRenameNotice: VolumeRenameNotice?
    /// Normalized old paths the AUTO pass must leave alone this session:
    /// set after Undo and after "Not Now" so the dialog never nags. The
    /// row badge stays as the manual affordance.
    var volumeRenameAutoSuppressed: Set<String> = []
    /// Kill switch for the auto-migrate/ask pass that runs after each
    /// detection rebuild. Always true in production; detection-only tests
    /// flip it off to observe candidates without side effects.
    var volumeRenameAutoPassEnabled = true
    /// Test seam (VolumeRenameMigrationTests): replaces the real
    /// mounted-volume UUID probe so detection/migration can be exercised
    /// against synthetic volumes. Always nil in production.
    var mountedVolumeInfoProviderForTesting: (@Sendable () -> [MountedVolumeInfo])?
    /// Test seam: replaces the on-disk file-size stat used by the Signal-B
    /// spot-check (returns size in bytes, nil = missing). Always nil in
    /// production.
    var volumeRenameStatProviderForTesting: (@Sendable (String) -> Int64?)?

    /// Cache lookup for a scan-target row. Missing entry (no rename
    /// detected, or cache still warming) returns nil — fail-safe: no
    /// badge, no migration offered.
    func volumeRenameCandidate(for searchPath: String) -> VolumeRenameCandidate? {
        volumeRenameCache[PathScope.normalize(searchPath)]
    }

    /// Bookkeeping for the test hook — called by the rebuild in
    /// VideoScanModel+VolumeRenameMigration.swift when it actually recomputes.
    func countVolumeRenameRecompute() {
        volumeRenameRecomputeCount += 1
    }

    /// Publish a freshly-computed candidate dictionary. Same-file setter
    /// for the `private(set)` cache — ONLY the rebuild/migrate code in
    /// VideoScanModel+VolumeRenameMigration.swift may call this.
    func publishVolumeRenameCandidates(_ fresh: [String: VolumeRenameCandidate]) {
        if fresh != volumeRenameCache {
            volumeRenameCache = fresh
        }
    }

    // MARK: - Backup status (Back Up Catalog tracking)
    //
    // "Back Up Catalog…" (File menu ⌘E and the catalog-header badge —
    // one code path, exportBundleViaPanel) writes a .videoscanbundle
    // that's the canonical disaster-recovery snapshot — catalog records,
    // scan-target metadata, POI profiles + photos, manifest with
    // SHA-256s. Persisting when/where the user last backed up makes the
    // badge in the catalog header honest about recency, so Rick can see
    // at a glance whether today's Migrate work is safely captured off
    // the Mac Studio.
    //
    // Persisted via UserDefaults so the badge survives app restarts.

    /// Date of the most recent successful catalog backup, or nil if
    /// the catalog has never been bundle-exported on this machine.
    @Published var lastBackupAt: Date? = {
        let t = UserDefaults.standard.double(forKey: "VideoScan.lastBackupAt")
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }()

    /// Filesystem path of the most recent successful backup destination.
    /// Used to render "→ iCloud Drive" or similar in the badge, to power
    /// the badge's reveal-in-Finder context menu, and to pre-aim the
    /// save panel at the same folder next time.
    @Published var lastBackupPath: String? = UserDefaults.standard.string(forKey: "VideoScan.lastBackupPath")

    /// Call from `exportBundleViaPanel` after a successful bundle write.
    /// Updates both the published values (drives the badge) and the
    /// UserDefaults entries (survives restart).
    func recordBackupSuccess(at url: URL) {
        let now = Date()
        UserDefaults.standard.set(now.timeIntervalSince1970,
                                  forKey: "VideoScan.lastBackupAt")
        UserDefaults.standard.set(url.path,
                                  forKey: "VideoScan.lastBackupPath")
        lastBackupAt = now
        lastBackupPath = url.path
    }

    /// High-frequency dashboard + console state — separate ObservableObject
    /// so updates don't trigger re-render of the main Table view.
    /// Built in `init` so a test can hand it its own log directory
    /// (GH #211); production passes nil — the routed default.
    let dashboard: DashboardState

    /// In-memory search accelerator. Built after catalog load, updated
    /// on dossier live-reload merges, cleared on full reset. Toolbar
    /// hit-count badge and the catalog table both filter through it
    /// instead of running raw `pfRecordsMatchingQuery` over `records`.
    /// See CatalogSearchIndex.swift for the design + invariants.
    /// Rick 2026-06-09: per-keystroke lowercase + concat of 50 MB of
    /// dossier text was the bottleneck behind sluggish typing.
    let searchIndex = CatalogSearchIndex()

    // MARK: - Preview pane → PreviewService (GH #337 slice 1, 2026-10-19)
    //
    // Thumbnail / filmstrip / preview-sweep state and logic live in
    // PreviewService (Media/PreviewService*.swift). The names below are
    // computed forwarders so every existing caller compiles unchanged —
    // a pimpl with inline forwarding accessors, in C++ terms. The six
    // formerly-@Published properties still fire this model's
    // objectWillChange (PreviewService.Host.willChange, wired in init), so
    // views observing the model refresh exactly as before. Only names that
    // something outside PreviewService uses are forwarded.

    /// The preview pane's store. One per model; owned here.
    let previewService = PreviewService()

    var previewImage: NSImage? { get { previewService.previewImage } set { previewService.previewImage = newValue } }
    var previewFilename: String { get { previewService.previewFilename } set { previewService.previewFilename = newValue } }
    var previewOfflineVolumeName: String? { get { previewService.previewOfflineVolumeName } set { previewService.previewOfflineVolumeName = newValue } }
    var previewUnavailable: Bool { get { previewService.previewUnavailable } set { previewService.previewUnavailable = newValue } }
    var filmstripState: PreviewFilmstripState { get { previewService.filmstripState } set { previewService.filmstripState = newValue } }
    var previewSweepSettings: PreviewSweepSettings { get { previewService.previewSweepSettings } set { previewService.previewSweepSettings = newValue } }
    func savePreviewSweepSettings() { previewService.savePreviewSweepSettings() }

    var thumbnailCache: NSCache<NSString, NSImage> { previewService.thumbnailCache }
    var thumbnailFailureStore: ThumbnailFailureStore { previewService.thumbnailFailureStore }
    var previewDiskCache: PreviewDiskCache { previewService.previewDiskCache }
    var thumbnailPrecacher: ThumbnailPrecacher { previewService.thumbnailPrecacher }
    var previewSweep: PreviewSweepService { previewService.previewSweep }

    var previewRequestPath: String? { get { previewService.previewRequestPath } set { previewService.previewRequestPath = newValue } }
    var filmstripTask: Task<Void, Never>? { get { previewService.filmstripTask } set { previewService.filmstripTask = newValue } }
    var filmstripTaskPath: String? { get { previewService.filmstripTaskPath } set { previewService.filmstripTaskPath = newValue } }
    var filmstripTaskIsInteractive: Bool { get { previewService.filmstripTaskIsInteractive } set { previewService.filmstripTaskIsInteractive = newValue } }
    var filmstripLatestProgress: (done: Int, total: Int) { get { previewService.filmstripLatestProgress } set { previewService.filmstripLatestProgress = newValue } }
    var filmstripRunID: UUID { get { previewService.filmstripRunID } set { previewService.filmstripRunID = newValue } }
    var filmstripFailedPaths: Set<String> { get { previewService.filmstripFailedPaths } set { previewService.filmstripFailedPaths = newValue } }

    func invalidateThumbnailCacheEntry(forPath path: String) {
        previewService.invalidateThumbnailCacheEntry(forPath: path)
    }
    func storePrecachedThumbnail(_ cgImage: CGImage, forPath path: String) {
        previewService.storePrecachedThumbnail(cgImage, forPath: path)
    }
    func requestThumbnailDebounced(for record: VideoRecord) {
        previewService.requestThumbnailDebounced(for: record)
    }
    func clearPreview() { previewService.clearPreview() }
    func generateThumbnail(for record: VideoRecord) {
        previewService.generateThumbnail(for: record)
    }

    typealias FilmstripWorkItem = PreviewService.FilmstripWorkItem
    func requestFilmstrip(for record: VideoRecord,
                          dependencyCheck: () -> MissingDependency? = { DependencyChecker.checkFilmstripPreview() }) {
        previewService.requestFilmstrip(for: record, dependencyCheck: dependencyCheck)
    }
    func prewarmFilmstripIfNeeded(item: FilmstripWorkItem,
                                  dependencyCheck: () -> MissingDependency? = { DependencyChecker.checkFilmstripPreview() }) {
        previewService.prewarmFilmstripIfNeeded(item: item, dependencyCheck: dependencyCheck)
    }
    func stopFilmstrip() { previewService.stopFilmstrip() }
    func resetFilmstrip(forNewPath newPath: String?) {
        previewService.resetFilmstrip(forNewPath: newPath)
    }

    func setPreviewSweepEnabled(_ on: Bool) { previewService.setPreviewSweepEnabled(on) }
    var isPreviewHelperRunning: Bool { previewService.isPreviewHelperRunning }

    // Static forwarders to the frame-rip cores. Each callee is itself
    // `@concurrent` where the original was, so the work still runs on the
    // global pool whatever actor the caller is on.
    nonisolated static func makeThumbnailCache() -> NSCache<NSString, NSImage> {
        PreviewService.makeThumbnailCache()
    }
    nonisolated static var avfPreviewDeadlineSeconds: Double { PreviewFrameRenderer.avfPreviewDeadlineSeconds }
    nonisolated static var ffmpegPreviewDeadlineSeconds: Double { PreviewFrameRenderer.ffmpegPreviewDeadlineSeconds }
    nonisolated static func renderThumbnailCGImage(path: String,
                                                   container: String,
                                                   videoCodec: String,
                                                   likelyUnanalyzable: Bool) async throws -> CGImage {
        try await PreviewFrameRenderer.renderThumbnailCGImage(path: path, container: container,
                                                              videoCodec: videoCodec,
                                                              likelyUnanalyzable: likelyUnanalyzable)
    }
    nonisolated static func renderBestPreviewCGImage(path: String,
                                                     container: String,
                                                     videoCodec: String,
                                                     likelyUnanalyzable: Bool,
                                                     durationSeconds: Double) async throws -> CGImage {
        try await PreviewFrameRenderer.renderBestPreviewCGImage(path: path, container: container,
                                                                videoCodec: videoCodec,
                                                                likelyUnanalyzable: likelyUnanalyzable,
                                                                durationSeconds: durationSeconds)
    }
    nonisolated static func dedupedCandidateTimes(offsets: [Double]) -> [NSValue] {
        PreviewFrameRenderer.dedupedCandidateTimes(offsets: offsets)
    }
    nonisolated static func renderPreviewFilmstrip(path: String,
                                                   container: String,
                                                   videoCodec: String,
                                                   likelyUnanalyzable: Bool,
                                                   durationSeconds: Double,
                                                   frameCount: Int = PreviewFilmstripPlan.defaultFrameCount,
                                                   ffmpegPath: String = ToolLocator.ffmpegPath,
                                                   onFrameProgress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> PreviewFilmstrip {
        try await PreviewFrameRenderer.renderPreviewFilmstrip(path: path, container: container,
                                                              videoCodec: videoCodec,
                                                              likelyUnanalyzable: likelyUnanalyzable,
                                                              durationSeconds: durationSeconds,
                                                              frameCount: frameCount,
                                                              ffmpegPath: ffmpegPath,
                                                              onFrameProgress: onFrameProgress)
    }

    /// O(1) id → record lookup over `records`. Lazily rebuilt when the
    /// array changes; see RecordIDIndex (CatalogPerfMemo.swift) for the
    /// staleness contract. Private — go through record(forID:).
    private let recordIndex = RecordIDIndex()

    /// Fast selected-record resolution for views. Replaces the
    /// `records.first(where: { $0.id == id })` linear scans that ran
    /// several times per arrow-key step.
    func record(forID id: UUID) -> VideoRecord? {
        recordIndex.record(forID: id, in: records)
    }

    /// Many ids in one lookup — one scan for all misses, not one per id.
    func records(forIDs ids: [UUID]) -> [UUID: VideoRecord] {
        recordIndex.records(forIDs: ids, in: records)
    }

    /// O(1) fullPath → record lookup (perf ride-along 2026-07-14); see
    /// RecordPathIndex (CatalogPerfMemo.swift) for the staleness
    /// contract — invalidated by records.didSet AND keyed on
    /// volumeAggregatesRevision for in-place fullPath rewrites.
    /// Private index — go through record(forPath:).
    private let recordPathIndex = RecordPathIndex()

    /// Hallie's filename / stem memo for "who is in New Hampshire.mov"
    /// (ArchivistRecordReferenceResolver, 2026-09-02): rebuilt at most once
    /// per RecordsVersion, read once per chat turn, never in a view body.
    let hallieRecordIndex = ArchivistRecordReferenceIndex()

    /// Fast per-file record resolution for the dossier writeback path
    /// and single-file Analyze batches. Replaces per-file
    /// `records.first(where: { $0.fullPath == path })` scans — on a
    /// ~103k-record catalog an N-file multi-select Analyze paid N full
    /// passes on the MainActor.
    func record(forPath path: String) -> VideoRecord? {
        recordPathIndex.record(forPath: path, in: records,
                               revision: volumeAggregatesRevision)
    }

    /// Resolved ffprobe path. `var` (not `let`) purely as a test seam so the
    /// probe-timeout regression tests can inject a fake stuck ffprobe;
    /// production code never reassigns it. nonisolated(unsafe) because
    /// nonisolated probe code reads it and writes only happen before probing
    /// starts (tests).
    nonisolated(unsafe) var ffprobePath = ToolLocator.ffprobePath

    /// One ffprobe of `url` with this model's `ffprobePath`. (Moved here
    /// from VideoScanModel+Thumbnail.swift with GH #337 slice 1 — it sits
    /// beside the state it reads.)
    nonisolated func runFFProbe(url: URL) async -> (output: FFProbeOutput?, stderr: String) {
        await CombineVerifier.runFFProbe(url: url, ffprobePath: ffprobePath)
    }

    /// Test seam (GH #163 scale tests): when set, `probeFileOutcome` /
    /// `probeFileWithTimeoutOutcome` return `stub(url)` instead of running
    /// ffprobe, so a 100k-file synthetic scan exercises the REAL walk →
    /// task-group → drain pipeline without 100k subprocesses. Consulted
    /// off the main actor (same read discipline as `ffprobePath`); written
    /// only before a scan starts (tests). Production never sets it.
    nonisolated(unsafe) var probeOutcomeStub: (@Sendable (URL) async -> ProbeOutcome)?

    /// A file modified more recently than this is still being written and
    /// is skipped this scan (ScanWriteInProgress, Verify Catalog bug 3).
    /// 60 s in the app; 0 under the test host, whose scans fixture-then-
    /// scan within seconds (ScanStillBeingWrittenTests pins both). Read
    /// off the main actor like `ffprobePath`; set before a scan starts.
    nonisolated(unsafe) var scanSettleSeconds: TimeInterval =
        ScanWriteInProgress.defaultSettleSeconds(isTestHost: TestEnvironment.isTestHost)

    /// Test seam: the stat taken AFTER ffprobe (nil = `ScanFileStat.of`).
    /// A test grows the file inside this closure to prove the skip.
    nonisolated(unsafe) var scanSecondStatForTesting: (@Sendable (String) -> ScanFileReading)?

    /// Test seam: the clock the settle window is measured against.
    nonisolated(unsafe) var scanClockForTesting: (@Sendable () -> Date)?

    /// Test seam (GH #163): observes the probe task groups' LIVE child
    /// count (children added minus outcomes drained) after every change,
    /// so a test can pin `max ≤ probeGroupLiveChildBound`. Nil in
    /// production — one optional check per enqueue/drain, no other cost.
    var probeGroupLiveChildrenGauge: ProbeGroupLiveChildrenGauge?

    /// Test seam (GH #163 isolation, 2026-09-23): the sink the probe groups'
    /// GatedOutcomeLogBatcher writes to. Nil in production → the
    /// process-wide `appLog`. Tests inject a private log so parallel suites
    /// writing to the global `appLog` cannot land in (and inflate) the
    /// run's line / fsync counts — the battery saw 213 fsyncs vs a bound of
    /// 200 that way.
    var probeGroupGatedLogSink: (any LogSink)?

    /// Test seam (GH #163 isolation): overrides the per-volume ffprobe
    /// permit count the probe groups use, so a test's concurrency bound
    /// does not depend on the machine's saved preference (128 on the M4,
    /// 32 on the M5). Nil in production → `perfSettings.probesPerVolume`.
    /// Never written to perfSettings (its didSet persists to UserDefaults).
    var probesPerVolumeOverride: Int?

    /// The permit count the probe groups actually use.
    var effectiveProbesPerVolume: Int {
        probesPerVolumeOverride ?? perfSettings.probesPerVolume
    }

    let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mkv", "mxf", "mts", "m2ts", "ts", "mpg", "mpeg",
        "m2v", "vob", "wmv", "asf", "webm", "ogv", "ogg", "rm", "rmvb", "divx", "flv",
        "f4v", "3gp", "3g2", "dv", "dif", "braw", "r3d", "vro", "mod", "tod"
    ]

    /// Standalone audio-file extensions. NOT scanned by default — only when the
    /// "Scan for Audio Files" option is on — because archives hold thousands of
    /// scratch/temp audio files (FCP/iMovie render audio, etc.). Audio-only
    /// files inside video containers (.mxf, .mov) are already covered by
    /// videoExtensions; this set is for files that carry an audio extension.
    let audioExtensions: Set<String> = [
        "wav", "aif", "aiff", "mp3", "mp2", "m4a", "aac", "flac", "caf",
        "wma", "ac3", "oga", "opus", "alac", "amr", "au", "snd"
    ]

    /// User-toggleable scan policy. Bound to the Scan Options menu. Walkers
    /// snapshot this at scan start via `skipDirsSnapshot()` /
    /// `skipBundleExtensionsSnapshot()` so toggling a category takes effect
    /// on the next scan (not mid-flight). Kept @Published so the menu
    /// checkmarks update live.
    @Published var scanOptions: ScanOptions = .restored()

    /// Catalog scope: video and linked audio only (DEFAULT ON — Rick's
    /// 2026-07-15 directive). Drives the walker's pre-ffprobe extension
    /// skip and the post-scan linked-audio evidence gate. Test hosts get
    /// the pristine default and never read/write the real plist
    /// (settings-pollution class).
    @Published var catalogScopeSettings: CatalogScopeSettings =
        TestEnvironment.isTestHost
            ? CatalogScopeSettings()
            : CatalogScopeSettings.restored(from: .standard)

    /// Explicit save — @Published kills didSet, so every UI mutation of
    /// `catalogScopeSettings` must call this (AnalysisScope pattern).
    func saveCatalogScopeSettings() {
        guard !TestEnvironment.isTestHost else { return }
        catalogScopeSettings.save(to: .standard)
    }

    /// Duplicate keeper election preferences (2026-08-18): the
    /// user-ordered volume precedence list that decides which copy of a
    /// duplicate group is "Keep" (DuplicateKeeperPolicy — 8/14
    /// offline-strand and 8/17 volume-provenance findings). Test hosts get
    /// the seed default and never read/write the real plist.
    @Published var duplicateKeeperSettings: DuplicateKeeperSettings =
        TestEnvironment.isTestHost
            ? DuplicateKeeperSettings()
            : DuplicateKeeperSettings.restored(from: .standard)

    /// One-line "settings changed — run Find Duplicates again" note
    /// (QA minor 7). Set by `noteDuplicateKeeperSettingsChanged`, cleared
    /// by the next full Analyze pass. Never triggers analysis itself.
    @Published var duplicateReanalyzeHint: String?

    /// Test-only seam for `reelectDuplicateKeepers`: awaited between the
    /// off-main election and the main-actor copy-back so a test can
    /// replace catalog rows mid-pass (codex follow-up NOTE 3). nil in
    /// production.
    var duplicateReelectionAwaitHook: (@MainActor () async -> Void)?

    /// Explicit save — same contract as `saveCatalogScopeSettings`.
    func saveDuplicateKeeperSettings() {
        guard !TestEnvironment.isTestHost else { return }
        duplicateKeeperSettings.save(to: .standard)
    }

    /// The Archive Angel — its ONE property on the model (consolidation S2,
    /// 2026-09-22). The façade owns the evidence sidecar, the background
    /// scoring sweep, the attention memory, the settings and the prepared
    /// batches; see ArchiveAngel/Facade/ArchiveAngel.swift. Lazy because it
    /// holds a (weak) back-reference to this model; `launch()` at the end
    /// of init creates it.
    lazy var archiveAngel = ArchiveAngel(model: self)

    /// Content-keyed ignore list (2026-09-11): set-aside / removed content
    /// is never re-ingested under a new path. `var` so tests inject a
    /// directory; the default directory is a scratch folder under a test
    /// host. Wiring in VideoScanModel+IgnoredContent.swift.
    var ignoredContentStore = IgnoredContentStore()
    /// Bumped on every ignore-list change so menu labels re-render on
    /// the count without observing the store directly.
    @Published var ignoredContentRevision: Int = 0

    /// Archive ▸ Audit <year>… (2026-10-07): "keep both" answers and
    /// occasion tags — an app-data sidecar (ArchiveAuditStore.swift). `var`
    /// so tests inject a directory. Loaded on the Archive tab's first
    /// appearance; wiring in ArchiveView+AuditYear.swift.
    var archiveAuditStore = ArchiveAuditStore()
    /// Bumped on every audit decision / tag change: the decade page's
    /// timeline memo keys on it, so a tag re-colours the cue and strip.
    @Published var archiveAuditRevision: Int = 0

    // MARK: Detached Find and Tag daemon (2026-08-06)

    /// Background Find and Tag opt-in ("survives app quit"). DEFAULT
    /// OFF. Same explicit-save + test-host-pristine discipline as the
    /// preview sweep (PreviewService). Wiring: VideoScanModel+FindTagHelper.swift.
    @Published var findTagBackgroundSetting: FindTagBackgroundSetting =
        TestEnvironment.isTestHost
            ? FindTagBackgroundSetting()
            : FindTagBackgroundSetting.restored(from: .standard)

    /// Lifecycle manager for the detached --find-tag daemon (the app
    /// binary respawned headless via posix_spawn+SETSID). Reuses the
    /// preview helper's generic coordinator with find-tag paths/args.
    /// nil under a test host.
    var findTagHelperCoordinator: PreviewHelperCoordinator?

    /// Journal-ingest poll while the background scan is enabled — the
    /// daemon writes verdicts, this timer applies them (30 s cadence;
    /// each tick is one directory listing + at most a few appends'
    /// worth of parsing).
    var findTagIngestTimer: Timer?

    /// Per-file ingest parse state (FindTagIngestEngine): committed
    /// byte offsets + sticky rejections, so the 30 s MainActor tick
    /// reads only appended journal bytes and never re-evaluates
    /// rejected files (codex QA #277/#279 perf). In-memory only; a
    /// relaunch re-parses once.
    var findTagIngestFileStates: [String: FindTagIngestFileState] = [:]

    /// Launch-cached gallery digest for ingest provenance logging
    /// (computing it reads every gallery photo — once is enough).
    /// Double-optional: nil = not yet computed; .some(nil) = computed,
    /// gallery unreadable.
    var findTagGalleryDigestCache: String??

    /// Cross-window search routing for the Family Archivist chat
    /// window (2026-08-07): the archivist publishes a composed query
    /// here; the catalog view observes it, applies it to its own
    /// search field, and clears it. One-way, last-writer.
    @Published var archivistSearchRequest: String?
    /// A question another view wants Hallie to ask out loud (Family Tree
    /// right-click "Tell me about this person", 2026-08-24). Consumed by
    /// the chat window.
    @Published var archivistAskRequest: String?

    /// Exactly one selected Catalog row, published for Hallie's
    /// `currentSelection` temporal reference. Zero or multiple selections
    /// intentionally publish nil so factual chat cannot guess a referent.
    @Published var hallieCurrentSelectionID: UUID?

    /// Snapshot the current skip-directory set from scanOptions.
    /// Must be called on the main actor (returns a Sendable Set<String>
    /// that nonisolated walkers can then capture safely). The derivation
    /// itself is `ScanOptions.skipDirs()` — pure, unit-tested without a
    /// model (GH #124 layer 3 refactor; behavior unchanged for the
    /// pre-existing categories, music-library trees added).
    func skipDirsSnapshot() -> Set<String> {
        scanOptions.skipDirs()
    }

    /// Snapshot the current skip-bundle-extensions set from scanOptions.
    /// App bundles fold into "system files"; media bundles are a separate
    /// toggle (since media libraries are where user content often lives).
    /// "Look Inside Video Project Bundles" then carves the PRO-VIDEO subset
    /// (.fcpbundle, .imovielibrary, .rcproject, …) back OUT of whatever the
    /// skips added — photo/music libraries (.photoslibrary, .lrdata, …) are
    /// never unlocked by it. Derivation lives in
    /// `ScanOptions.skipBundleExtensions()` (pure, unit-tested).
    func skipBundleExtensionsSnapshot() -> Set<String> {
        scanOptions.skipBundleExtensions()
    }

    /// Discovery audit of the most recently FINALIZED scan (one entry per
    /// finished target; the sidecar JSON under ~/Library/Logs/VideoScan/
    /// keeps the full history). Read by tests and available to future UI.
    var lastDiscoveryAudit: DiscoveryAudit?

    /// Test seam: where finalize writes the scan-audit sidecar. nil (the
    /// default) → ~/Library/Logs/VideoScan in production, and NOWHERE in a
    /// test host (same narrow gate as CatalogStore.saveNow) — tests that
    /// want to see the JSON point this at a temp directory.
    var discoveryAuditDirectoryOverride: URL?

    var combineTask: Task<Void, Never>?
    var backfillTask: Task<Void, Never>?
    var ramDisk = RAMDisk()
    // Internal so VideoScanModel+ProbeEngine.probeFile can read/write the
    // SQLite cache; spine helpers (clearCache, cacheCount) also use it.
    nonisolated let metadataCache = MetadataCache()
    /// True while a file-signature pass is running. Guards against two
    /// overlapping fleets (each would honour the lane cap alone and
    /// together exceed it) and drives the UI's disabled state.
    @Published var isComputingSignatures = false

    /// True while a "Refresh Embedded Dates" pass is running (2026-08-16).
    /// Same one-fleet-at-a-time guard as the signature pass.
    @Published var isRefreshingEmbeddedDates = false

    /// Cooperative pause gate for combine tasks
    let combinePauseGate = PauseGate()
    @Published var isCombinePaused: Bool = false

    /// Tuneable performance settings — persisted via UserDefaults
    @Published var perfSettings = ScanPerformanceSettings.restored() {
        didSet {
            perfSettings.save()
            Task { await MemoryPressureMonitor.shared.setFloorGB(perfSettings.memoryFloorGB) }
        }
    }

    /// How many bytes to prefetch from network files to RAM disk for ffprobe.
    /// Set from perfSettings at scan start so nonisolated code can read it.
    /// Internal (not private) so VideoScanModel+ProbeEngine can reference it
    /// — extensions can't add stored properties so it has to live here.
    nonisolated(unsafe) var prefetchBytes: Int = 50 * 1024 * 1024

    /// Per-file probe timeout (seconds). Prevents the scan from stalling on
    /// network files that block indefinitely on read/open. 300s to accommodate
    /// SMB mounts on sleepy external drives — a too-short timeout was flagging
    /// healthy network volumes as "stalled" when they just needed to spin up.
    /// Internal so VideoScanModel+ProbeEngine can race against it.
    /// `var` as a test seam (regression tests inject a short timeout so the
    /// stuck-ffprobe repro runs in seconds, not 300s); production never
    /// reassigns it. nonisolated(unsafe) for the same reason as ffprobePath.
    nonisolated(unsafe) var probeTimeoutSeconds: UInt64 = 300

    // Internal so VideoScanModel+ScanTargetPersistence can reference them.
    static let savedTargetsKey = "VideoScan.scanTargetPaths"
    static let savedDatesKey = "VideoScan.scanTargetDates"
    static let savedPhasesKey = "VideoScan.scanTargetPhases"
    static let savedRolesKey = "VideoScan.scanTargetRoles"
    static let savedTrustKey = "VideoScan.scanTargetTrust"
    static let savedFilesystemKey = "VideoScan.scanTargetFilesystems"
    static let savedMediaTechKey = "VideoScan.scanTargetMediaTechs"
    static let savedPurchaseYearKey = "VideoScan.scanTargetPurchaseYears"
    static let savedCapacityKey = "VideoScan.scanTargetCapacities"
    static let savedNotesKey = "VideoScan.scanTargetNotes"
    // §1B Retire Volume — three parallel dictionaries keyed by searchPath.
    // Presence of an entry in savedRetiredAtKey is the retired-or-not signal;
    // reason + witnesses are aggregate data captured at retire time.
    static let savedRetiredAtKey = "VideoScan.scanTargetRetiredAt"
    static let savedRetiredReasonKey = "VideoScan.scanTargetRetiredReason"
    static let savedRetiredWitnessesKey = "VideoScan.scanTargetRetiredWitnesses"
    // "Read only" (Rick 2026-10-03) — one dictionary keyed by searchPath;
    // an entry (when it was marked, and the volume's UUID then) is the
    // marked-or-not signal. Additive: absent = every volume allows changes.
    static let savedReadOnlyKey = "VideoScan.scanTargetReadOnly"
    // #401 (2026-11-02) — the volume UUID last seen mounted at each path,
    // keyed by searchPath. Additive: absent = never seen on this build.
    static let savedVolumeUUIDKey = "VideoScan.scanTargetVolumeUUID"

    // `internal var` (not `private let`) so tests can swap in a per-test
    // CatalogStore(directory:) instance — necessary because the shared
    // CatalogStore short-circuits saves under XCTest to avoid polluting
    // Application Support. Production code never reassigns this.
    // didSet: the designation guard's audit lines follow the store (GH #167).
    var catalogStore: CatalogStore = .shared {
        didSet { installDesignationAuditSink() }
    }

    /// Cutover B2: set once catalog.sqlite is the authority — its committer
    /// then takes every save funnel below (CatalogCommitter.swift); the
    /// JSON store above is frozen.
    let catalogCutover = CatalogCutoverState()

    /// Date-inference pass memory (VideoScanModel+DateInference, codex
    /// #1415): record id → fingerprint of the stored evidence that a
    /// bounded pass already examined and found to name NO date. The
    /// next pass skips those rows without spending budget, so a limited
    /// pass ADVANCES instead of re-reading the same noise prefix. In-
    /// memory only; a changed transcript / OCR / caption set changes the
    /// fingerprint and the row is examined again. (For Rick: a
    /// memo table, `std::unordered_map<uuid, size_t>`, keyed by row.)
    var inferredDateNoDateEvidence: [UUID: Int] = [:]

    /// GH #201: the People tab's birth years the date triangulator reads
    /// for "how old are you? eight". nil = not loaded yet (loaded on first
    /// use from the POI profiles, cached for `dateInferencePeopleTTL`);
    /// tests inject `[]` or a fixture so the real People store is never
    /// read (isolation). See VideoScanModel+DateInference.
    var dateInferencePeople: [DateTriangulationPerson]?
    var dateInferencePeopleLoadedAt: Date?

    /// Per-volume snapshot of dossier + user-edit fields, captured by
    /// `snapshotPreservedFieldsForRescan` before the scan's removeAll
    /// destroys them, applied by `applyPreservedFieldsAfterRescan`
    /// when the new scan results are about to land. Keyed by the
    /// target's searchPath so concurrent rescans don't collide.
    /// See VideoScanModel+RescanPreservation.swift for the contract.
    var pendingPreservedFields: [String: [String: RescanPreservedFields]] = [:]

    /// Sibling of `pendingPreservedFields` (deep-test finding 2, GH
    /// #132): fullPath → the record's PRE-RESCAN id for EVERY record
    /// under the target (not just worth-restoring ones — the target of
    /// a lifecycle pointer may itself carry no curated fields). The
    /// scan merge mints fresh ids, so restored `supersededByID` /
    /// `derivedFrom` values go stale; the apply pass joins this map
    /// with the fresh instances (by fullPath) to build old-id → new-id
    /// and re-link both pointers. Transient — cleared on apply/discard.
    /// Memory: ~path + 16 bytes per record; ~12 MB worst case at 100k,
    /// held only for the duration of one rescan.
    var pendingRescanOldIDs: [String: [String: UUID]] = [:]

    /// Sibling of `pendingPreservedFields` (adversarial 2026-10-18 #1,
    /// VOL-4): normalized root → the fullPaths whose fresh record was
    /// restored from the scan-start snapshot. The merge's live-wins pass
    /// (`reconcileLivePreservedFieldsBeforeReplacement`) uses it to tell
    /// "the person CLEARED every curated field during the scan" (re-apply
    /// the empty live values) from "a never-curated record" (leave the
    /// fresh probe's own values — e.g. its machine note — alone).
    /// Transient: written by apply, consumed by the merge, cleared on
    /// discard. A stale entry is harmless (it only allows a live re-read).
    var pendingRescanRestoredPaths: [String: Set<String>] = [:]

    /// Test seam (ScanMergeScopeTests): invoked by the scan-merge existence
    /// sweep right after its initial root-reachability check passes, so the
    /// millisecond-unmount-window recheck can be exercised deterministically
    /// (the test removes the root here, simulating a volume that unmounts
    /// between the root check and the per-record existence loop). Since the
    /// sweep moved off the main actor (2026-07-02, beachball fix) the hook
    /// runs on the detached checker task — hence `@Sendable`. Always nil
    /// in production; `var` for the same test-seam reason as ffprobePath.
    var scanMergeAfterRootCheckForTesting: (@Sendable () -> Void)?

    /// Test seam (ScanMergeScopeTests): awaited ON THE MAIN ACTOR by
    /// `commitScanResults` while the detached existence sweep runs, i.e.
    /// inside the merge's one suspension window. Lets the atomicity test
    /// mutate `records` deterministically "during the await" and assert the
    /// post-suspension re-derivation still merges correctly. Always nil in
    /// production.
    var scanMergeDuringExistenceChecksForTesting: (@MainActor () async -> Void)?

    // Internal so VideoScanModel+ScanTargetPersistence can gate persistence
    // during XCTest runs.
    static var isRunningTests: Bool {
        // The shared detector (codex #1713) — incl. VS_UI_TEST=1 and `swift test`.
        TestEnvironment.isTestHost
    }

    /// - Parameter logDirectory: `catalog.log`'s directory. Nil — the app,
    ///   and every existing caller — keeps the routed default. Tests that
    ///   read their own catalog.log lines back pass a scratch dir (GH #211).
    /// - Parameter familyAssetCenter: where this model publishes its
    ///   Master Archive authority. Nil — the app and every existing caller
    ///   — takes `FamilyAssetConfigurationCenter.forNewModel()`: `.shared`
    ///   in the app, a private centre per model in a unit-test process
    ///   (GH #511).
    init(logDirectory: URL? = nil, familyAssetCenter: FamilyAssetConfigurationCenter? = nil) {
        self.familyAssetCenter = familyAssetCenter ?? .forNewModel()
        dashboard = DashboardState(logDirectory: logDirectory)
        // GH #337 slice 1: connect the preview store FIRST, before anything
        // can touch preview state.
        connectPreviewService()
        installLifecycleObservers()
        restoreScanTargets()
        // GH #167: designation START / OUTCOME / REFUSED lines reach the
        // console, catalog.log and videoscan.log from the very first load.
        installDesignationAuditSink()
        // Catalog Status (codex cycle #80): the freshness snapshot hears the
        // model's own engine flags, so a running Duplicates / Correlate /
        // Signatures / Embedded Dates pass reads "running" on every surface
        // and stays out of "Update everything stale".
        catalogFreshness.observeEngines(of: self)
        // GH #441: while "Update everything stale" runs, Catalog reads grey
        // "Checking…"; the Update's last step (the catalog check) colours it.
        catalogFreshness.observeUpdate(catalogStatusUpdateQueue)
        // The launch restore (moved out of init unchanged, 2026-10-21, so a
        // test drives the exact code init runs — codex review of slice 2).
        restoreCatalogAtLaunch()
        // One-time notes → userNotes split (2026-07-23): move legacy
        // human text out of the machine `notes` field. Runs over the
        // FULL assembled set (restored + backfilled) and BEFORE the
        // search-index load/rebuild below so haystacks see the
        // post-migration values. Idempotent — see migrateLegacyUserNotes.
        let notesMigrated = migrateLegacyUserNotes()
        if notesMigrated > 0 {
            log("Moved your notes on \(notesMigrated) record(s) into the new Notes field (probe details stay separate).")
            saveCatalogDebounced()   // one funnel (B2.1)
        }
        // GH #176 (2026-09-11): one-time repair of the machine text the
        // split above pumped into userNotes before it knew every machine
        // shape. Backup first, marker beside catalog.json, idempotent —
        // see VideoScanModel+NotesRepair. Schedules its own save.
        repairMachineTextInUserNotes()
        enforcePhaseConsistency()
        repairCorruptedPhases()
        // Volume-role taxonomy migration (2026-08-16): boot volume → System,
        // ~/… folders → Working, legacy non-master "Archive" → ask once.
        // Idempotent; runs after the Master Archive designation is known.
        migrateVolumeRoles()
        detectResumableTargets()
        installVolumeMountObservers()
        installArchiveVolumeSnapshotObservers()
        refreshTargetReachability()
        // Warm the per-volume retire-status cache so the Volumes window
        // has real numbers on first open (until then rows read .empty —
        // fail-safe but blank).
        noteVolumeStatusesStale()
        // Warm the volume-rename detection too — an offline target whose
        // volume was renamed while the app was closed should show its
        // "Update catalog" badge shortly after launch.
        noteVolumeRenameCandidatesStale()
        // Build the per-record haystack cache once the catalog is fully
        // assembled (restored + backfilled). All subsequent search
        // operations route through this index — see searchIndex above.
        // Rick 2026-06-16: try to load the persisted index first
        // (~70% launch-time savings on a warm cache). Stale-check
        // against the catalog store's newest mtime — catalog.json,
        // catalog.sqlite and its -wal (2026-10-19: catalog.json alone
        // went silent at the SQLite cutover) — any catalog change since
        // save forces a fresh rebuild for correctness.
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent("VideoScan", isDirectory: true)
        let catalogMTime: Date? = appSupport.flatMap { CatalogSearchIndex.catalogStoreModifiedAt(in: $0) }
        // GH #123 (2026-07-19): two poisoning defenses live in the index
        // itself — defaultPersistenceURL() diverts test hosts to a temp
        // dir (so this load/rebuild/save block can never touch the real
        // plist under a test run), and expectedRecordCount rejects a
        // persisted index grossly inconsistent with the catalog (the
        // 0-record poison a guardless test run used to write here cost
        // 5.4 s of inline haystack builds per settled keystroke).
        // Rejection falls through to the rebuild branch — recovery is
        // automatic on the next launch.
        let idxStart = Date()
        let idxMark = launchPhases.now
        let loaded = searchIndex.loadFromDisk(catalogModifiedAt: catalogMTime,
                                              expectedRecordCount: records.count)
        if loaded {
            let ms = Int((Date().timeIntervalSince(idxStart)) * 1000)
            log("Search index loaded from disk in \(ms) ms (\(searchIndex.recordCount()) indexed / \(records.count) records)")
        } else {
            searchIndex.rebuild(records: records)
            let rebuildMs = Int((Date().timeIntervalSince(idxStart)) * 1000)
            // Persist the freshly-built index so the NEXT launch hits
            // the fast path. Best-effort — a failure here just means
            // we'll rebuild again next time.
            let saveStart = Date()
            try? searchIndex.saveToDisk()
            let saveMs = Int((Date().timeIntervalSince(saveStart)) * 1000)
            log("Search index rebuilt in \(rebuildMs) ms, saved in \(saveMs) ms (\(records.count) records)")
        }
        launchPhases.record(.searchIndex, since: idxMark)
        // Seed the memoized probe-cache count so the toolbar's first
        // render doesn't show 0 for 10 seconds.
        refreshCacheCountSoon()
        // Background preview sweep (2026-07-27): wire the service and —
        // when the persisted checkbox is ON — hand it the restored
        // catalog as its first change signal (records.didSet doesn't
        // fire inside init). Test hosts get the pristine OFF default,
        // so the ~200 model-constructing tests never start a sweep.
        previewService.configurePreviewSweep()
        // Archive Angel phase 2: evidence sidecar + background scoring sweep
        // (the façade owns both since consolidation S2).
        archiveAngel.launch()
        // Content-keyed ignore list (2026-09-11): load so the first scan
        // already knows what not to re-ingest.
        configureIgnoredContent()
        // Archived date (2026-09-09): stamp copies promoted before the field
        // existed, once, from their Promote note / manifest row / fixity.
        backfillArchivedAtIfNeeded()

        // Detached Find and Tag daemon (2026-08-06): BUILD only — the
        // launch-resume respawn and catch-up ingest wait for
        // activateFindTagBackground(), called by VideoScanApp after
        // CatalogSync decides master-vs-viewer (a read-only viewer must
        // never spawn or ingest; codex QA #277 blocker B). No-op under
        // a test host.
        configureFindTagHelper()
    }

    /// Wire PreviewService's owner hooks. Its formerly-@Published
    /// properties announce through this model's objectWillChange, exactly
    /// as they did when they lived here. Weak captures: the model owns the
    /// store (a strong capture would be a shared_ptr cycle, for Rick).
    private func connectPreviewService() {
        previewService.host = PreviewService.Host(
            willChange: { [weak self] in self?.objectWillChange.send() },
            records: { [weak self] in self?.records ?? [] },
            reportMissingDependency: { [weak self] in self?.missingDependency = $0 })
    }

    /// The two NotificationCenter observers installed at init. Extracted
    /// from `init` verbatim (2026-07-07, concurrency-warning pass). Both
    /// observers use `queue: .main`, so the blocks are GUARANTEED to run
    /// on the main thread — `MainActor.assumeIsolated` makes that
    /// guarantee visible to the compiler (and enforces it with a runtime
    /// check) instead of calling MainActor-isolated methods from a
    /// nominally nonisolated closure. Same pattern as the app-delegate
    /// callbacks in VideoScanApp. NO async hop: everything below still
    /// executes synchronously inside the notification delivery, exactly
    /// as before.
    private func installLifecycleObservers() {
        // Listen for catalog-mutation pings from InspectorFamilyTagsView
        // (and any other downstream view that mutates a VideoRecord's
        // class-typed fields, which can't fire @Published didSet on
        // the records array). Triggers the debounced save path.
        let center = NotificationCenter.default
        let catalogMutated = center.addObserver(
            forName: .videoScanCatalogMutated,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Swift 6: the observer is registered with `queue: .main`, so
            // Foundation delivers on the main thread and the main-actor
            // assertion below checks it at runtime; the Notification never
            // leaves this frame. The region checker cannot see the queue,
            // hence the local opt-out on a `let` (no async hop, as the
            // comment above requires).
            nonisolated(unsafe) let note = note
            MainActor.assumeIsolated {
                guard let self else { return }
                // When the poster names the mutated record (Inspector
                // family-tag edits), refresh its search-index entry so
                // people:/tag: searches see the change immediately —
                // the same single-record contract as dossier writeback.
                if let rec = note.object as? VideoRecord {
                    self.searchIndex.update(rec)
                }
                self.saveCatalogDebounced()
                self.noteVolumeStatusesStale()
                // QA P0-1 (2026-07-05): the correlate/duplicate ledger paths
                // publish through THIS notification instead of republishing the
                // records array — the debounced chrome caches (dossierCounts,
                // hasAnyPairs, deletableDupVolumes) must refresh here too, or
                // "Show Pairs Only" / the delete-dups menu go stale.
                self.noteCatalogChangedForDossierCounts()
                self.objectWillChange.send()
            }
        }
        // When scans hit the RAM floor (MemoryPressureMonitor auto-pause),
        // drop the thumbnail cache wholesale — it's pure derived data and
        // the cheapest several GB we can hand back. NSCache would shed
        // entries on its own eventually; this makes it immediate. Also
        // stop any in-flight prewarm so it doesn't refill what we just
        // freed.
        let memoryPause = center.addObserver(
            forName: .memoryPressureAutoPause,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.thumbnailCache.removeAllObjects()
                self.thumbnailPrecacher.cancel(reason: "memory pressure")
            }
        }
        // Both tokens used to be discarded — registered forever, one pair
        // per model ever built. The bag unregisters them with the model.
        notificationObservers.add(catalogMutated, to: center)
        notificationObservers.add(memoryPause, to: center)
    }

    /// EVERY block-based NotificationCenter registration this model makes
    /// (lifecycle, volume mount/unmount/probe-change, archive-snapshot).
    /// Released with the model, and releasing it unregisters them all —
    /// see NotificationObserverBag for the CI run 36223041786 leak that
    /// made this necessary. Lives in the main class because extensions
    /// can't add stored properties; internal so the +VolumeLifecycle and
    /// +ArchiveVolumeSnapshot extensions can add to it.
    let notificationObservers = NotificationObserverBag()




    /// Delete all catalog records across all volumes.
    func deleteAllCatalog() {
        // Reset all target state BEFORE touching records
        for target in scanTargets {
            target.phase = .noCatalog
            target.lastScannedDate = nil
            target.filesFound = 0
            target.filesScanned = 0
            if target.status == .complete || target.status == .stopped || target.status == .error {
                target.status = .idle
            }
            clearCacheForTarget(target)
        }
        let count = records.count
        let ids = Set(records.map(\.id))
        records.removeAll()
        purgeCatalogRows(ids: ids, reason: "Delete All")   // cutover B2.3: explicit
        searchIndex.clear()
        // Records the banner was tracking are gone — drop it so the user
        // doesn't see a now-meaningless "Undo" affordance after a wipe.
        clearPurgeUndoState()
        persistScanDates()
        saveCatalogNow()
        notifyTargetsChanged()
        log("Deleted all \(count) catalog record(s).")
    }

    /// What init restores at launch: the catalog (the launch rule,
    /// CatalogAuthorityFlip), the designation, the restored records' launch
    /// migrations, and the metadata-cache backfill. Called once, from init;
    /// internal so tests run the same code init runs.
    func restoreCatalogAtLaunch() {
        // Restore previously-scanned records so the user can browse the
        // catalog even when source volumes are offline. Cutover B1: the
        // launch rule picks catalog.json (today's path, unchanged) unless
        // the SQLite switch was made — CatalogAuthorityFlip.swift.
        let catalogMark = launchPhases.now
        let restored = loadCatalogAtLaunch()
        launchPhases.record(.catalog, since: catalogMark)
        // Master Archive designation rides the same snapshot (additive
        // key) — adopt it before anything else reads `masterArchive`.
        // Test hosts: the shared store never loads, and its `masterArchive`
        // slot is a process-wide mirror that an earlier test's model may
        // have written — a fresh model must not inherit it (same narrow
        // gate as CatalogStore.load()).
        if !(Self.isRunningTests && catalogStore === CatalogStore.shared) {
            masterArchive = catalogStore.masterArchive
        }
        reresolveMasterArchiveMount()   // volume-UUID-first re-resolution
        publishFamilyAssetConfiguration()
        if !restored.isEmpty {
            records = restored
            log("Restored \(restored.count) records from previous session.")
            let repairMark = launchPhases.now
            // One UUID = one record. Repairs the 8/17 duplicate-id incident
            // and any future re-append; see +RecordIdentityRepair.
            repairDuplicateRecordIDs()
            // Migrate: backfill lifecycleStage for records that predate the field.
            var migrated = 0
            for rec in records where rec.lifecycleStage == .cataloged {
                if rec.archiveStage >= .masterAssigned {
                    rec.lifecycleStage = .archived
                    migrated += 1
                } else if rec.mediaDisposition != .unreviewed {
                    rec.lifecycleStage = .reviewing
                    migrated += 1
                }
            }
            // Phase 0 (Rick 2026-06-15): backfill dossier propagation
            // across MD5-identical duplicate records. Different scans of
            // the same physical file (Whisper non-determinism) produce
            // divergent transcripts; this harmonizes them by picking the
            // longest/best result per MD5 group and applying to all
            // members. Idempotent — re-running on an already-harmonized
            // catalog is a no-op (0 records mutated, no save).
            //
            // First, one-shot cleanup of the pre-2026-06-30 smear
            // corruption: unreadable/ffprobe-failed records that earlier
            // builds smeared hallucinated dossier content onto (no
            // dossierProcessedAt stamp). Gated so it runs exactly once;
            // prior content is quarantined to a JSON sidecar for undo.
            cleanupSmearedDossiersOnUnreadableRecords()
            backfillDossierAcrossDuplicates()
            // Rick 2026-09-12 (NV12): the backfill above carries OCR /
            // transcript / captions between copies but never the DATE
            // they imply, and nothing re-derived it — so one copy of the
            // same bytes showed 1991 and the other 2026. Catch up every
            // record that has evidence but no conclusion, then share
            // dates across each content group. Bounded, one log line.
            //
            // codex #1413 (2026-09-12 evening): the first version of that
            // pass keyed groups on duplicateGroupID and persisted 558
            // dates onto heuristic siblings whose bytes differ. Unwind
            // them first — reversible (sidecar under App Support/VideoScan/
            // date-inference/), idempotent, machine data only — so the
            // verified pass below re-dates only what it can prove.
            unwindUnverifiedPropagatedDates(trigger: "load")
            catchUpInferredDates(trigger: "load")
            if migrated > 0 {
                log("Migrated \(migrated) records to lifecycleStage.")
                saveCatalogDebounced()   // one funnel (B2.1)
            }
            launchPhases.record(.repair, since: repairMark)
        }
        // Backfill: for any scan target that has zero records in the restored
        // snapshot, pull whatever the SQLite metadata cache has under that
        // path. This covers volumes scanned by builds older than catalog.json
        // persistence — without this, View Catalog shows (0) for offline
        // volumes even though the ffprobe cache is full of their files.
        // Codex cycle #116 F2: only a writable catalog.sqlite session
        // backfills. A launch that opened no catalog (a viewer with nothing
        // synced, no latch, refused) must not show stale cache rows as its
        // catalog, and a read-only one could not keep them.
        let mayBackfill = catalogCutover.committer != nil && readOnlyFacts.readOnlyWords == nil
        var backfilled = 0
        for t in scanTargets where mayBackfill && !t.searchPath.isEmpty {
            // Don't backfill volumes whose catalog was explicitly deleted
            if t.phase == .noCatalog { continue }
            let already = records.contains { $0.fullPath.hasPrefix(t.searchPath) }
            if already { continue }
            let cached = metadataCache.allRecordsWithPrefix(t.searchPath)
            if !cached.isEmpty {
                records.append(contentsOf: cached)
                backfilled += cached.count
                log("Backfilled \(cached.count) records for \(URL(fileURLWithPath: t.searchPath).lastPathComponent) from metadata cache.")
            }
        }
        if backfilled > 0 {
            // Persist the merged set so subsequent launches skip the backfill.
            saveCatalogDebounced()   // one funnel (B2.1)
        }
    }

    /// Apply the viewer/master ROLE. Called by VideoScanApp (and the
    /// audit CLI) once CatalogSync has decided the mode — after the
    /// launch already decided. The role only ADDS read-only: `false`
    /// (master) never clears what the launch or a Switch decided. Idempotent.
    func applyReadOnlyMode(_ viewer: Bool) {
        if viewer { settleEditsBeforeTheSessionTurnsReadOnly() }
        updateReadOnlyFacts { $0.viewerRole = viewer }
        publishFamilyAssetConfiguration()
    }

    /// Codex cycle #116 F1: a WRITABLE session about to become read-only
    /// commits what it accepted first; if that commit fails, the quit's
    /// rescue stays armed (`unsavedFromWritableSession`). A session that is
    /// already read-only, or has no committer, has nothing of this kind.
    private func settleEditsBeforeTheSessionTurnsReadOnly() {
        guard readOnlyFacts.readOnlyWords == nil, let committer = catalogCutover.committer else { return }
        if committer.commitNow() { return }
        let why = committer.saveRefusal() ?? "catalog.sqlite did not take the commit"
        unsavedFromWritableSession = why
        catalogAuthorityNote("the session turned read-only with changes not in catalog.sqlite — \(why); "
                             + "the quit will write a recovery copy")
    }

    /// THE one writer of `isReadOnly` and `catalogStore.isReadOnly`: the
    /// owner changes its own fact, then both flags are recomputed as the
    /// OR of all facts. (C++: a setter that edits one member of a bitset
    /// and re-derives the cached flags.)
    func updateReadOnlyFacts(_ change: (inout CatalogReadOnlyFacts) -> Void) {
        change(&readOnlyFacts)
        isReadOnly = readOnlyFacts.modelReadOnly
        catalogStore.isReadOnly = readOnlyFacts.storeReadOnly
        // QA r1 F5: the side stores' JSON files follow the same facts — a
        // read-only session (a viewer, a launch with no catalog) writes none.
        // The shared Events store only outside a test host (one per app).
        ignoredContentStore.sessionRefusal = readOnlyFacts.readOnlyWords
        if !Self.isRunningTests { EventsDecisionStore.shared.sessionRefusal = readOnlyFacts.readOnlyWords }
    }

    /// Persist the current records array. Debounced; bursts of mutations
    /// (e.g. mid-scan) collapse into one disk write.
    func saveCatalogDebounced() {
        noteCatalogMutated()
        if let committer = catalogCutover.committer { return committer.scheduleCommit() }
        catalogStore.scheduleSave(records: records)
    }

    /// Synchronous save — call from `applicationWillTerminate` so the
    /// snapshot is on disk before the process exits. Returns whether the
    /// snapshot durably reached disk (see CatalogStore.saveNow).
    @discardableResult
    func saveCatalogNow() -> Bool {
        noteCatalogMutated()
        if let committer = catalogCutover.committer { return committer.commitNow() }
        return catalogStore.saveNow(records: records)
    }

    /// Durable save the caller AWAITS without blocking the main actor
    /// (codex #1659 — the Archive Angel's rollback journal is cleared only
    /// after this returns true). See CatalogStore.saveAcknowledged.
    /// The owner-token form is `saveCatalogAcknowledged(asHoldOwner:)`
    /// (ImportToSQLitePhases.swift).
    func saveCatalogAcknowledged() async -> Bool {
        await saveCatalogAcknowledged(asHoldOwner: nil)
    }

    // MARK: - Catalog mutation revision (codex #1393)

    /// THE authoritative "something about the catalog changed" counter
    /// for cached per-target projections (`scanTargetFacts`,
    /// `volumeAggregateCache`, `storageTotals`, `hashBackfillPlan`, …).
    ///
    /// Bumped from the funnels every mutation already passes through —
    /// not from each mutation site, which is how the previous trigger set
    /// (records.count / lastPurgedBatch / volumeAggregatesRevision)
    /// missed Tidy apply/undo, Confirm Repair/undo, same-count scan
    /// merges and in-place target re-points:
    ///   • `records.didSet`            — every array-level mutation,
    ///                                   including same-count swaps
    ///   • `saveCatalogDebounced()` /
    ///     `saveCatalogNow()`          — every persisted in-place field
    ///                                   write (a mutation that is not
    ///                                   saved does not survive relaunch,
    ///                                   so it is not catalog state)
    ///   • `notifyVolumeAggregatesStale()` — the legacy in-place signal
    ///   • `scanTargets.didSet`        — add / remove / republish, which
    ///                                   `repointScanTarget` also drives
    ///
    /// Cheap: an integer bump. Observers coalesce bursts themselves
    /// (CatalogView's aggregate recompute is leading+trailing debounced),
    /// so per-record loops that save per item stay bounded.
    @Published private(set) var catalogMutationRevision: UInt64 = 0

    func noteCatalogMutated() {
        catalogMutationRevision &+= 1
        // Saved in-place edits reach the Triage tab's snapshot through
        // here (debounced; a no-op unless the tab is on screen).
        noteTriageCatalogChanged()
        // Catalog toolbar counts (2026-10-11 resize-hang fix) — debounced,
        // one pass per burst. Logic in VideoScanModel+CatalogChromeCounts.
        noteCatalogChromeCountsStale()
    }

    /// Cached catalog-wide toolbar counts (the 2026-10-11 resize beachball:
    /// CatalogToolbar.body counted over every record on every publish).
    /// Storage only — logic in VideoScanModel+CatalogChromeCounts.swift.
    let catalogChromeCounts = CatalogChromeCountsCache()

    // MARK: - Soft-delete state (logic in VideoScanModel+SoftDelete.swift)
    //
    // @Published storage stays in the main class because extensions cannot
    // add stored properties. All purge/restore/undo behavior lives in
    // VideoScanModel+SoftDelete.swift.

    /// The banner observes this. nil = no banner shown.
    @Published var lastPurgedBatch: LastPurgedBatch?

    /// Surface for undo errors (e.g. all target records have been deleted
    /// from the catalog between purge and undo). Banner shows this in
    /// place of the default "Removed N items." message.
    @Published var lastPurgeUndoError: String?

    // MARK: - Tidy Catalog undo state (logic in VideoScanModel+TidyCatalog.swift)

    /// The Tidy undo banner observes this. nil = no banner shown. Same
    /// session-scope one-target-at-a-time semantics as lastPurgedBatch.
    @Published var lastTidyBatch: LastTidyBatch?

    // MARK: - Repair-lifecycle undo state (logic in VideoScanModel+RepairLifecycle.swift)

    /// The confirm-repair undo banner observes this (GH #132). nil = no
    /// banner shown. Same session-scope one-target-at-a-time semantics
    /// as lastPurgedBatch.
    @Published var lastConfirmBatch: LastConfirmBatch?

    // MARK: - Cover-Art Music Purge (logic in VideoScanModel+CoverArtMusicPurge.swift)

    /// Drives the "Purge Cover-Art Music Records…" confirmation sheet.
    /// Flipped true by the Catalog-menu command (VideoScanApp); the sheet
    /// is bound in ContentView. Model-level (not a view @State) precisely
    /// so the app-level menu can open it. The sheet recomputes the live
    /// candidate count on appear — never a hard-coded number.
    @Published var showCoverArtMusicPurgeSheet: Bool = false

    // MARK: - Unrelated Audio Purge (logic in VideoScanModel+UnrelatedAudioPurge.swift)

    /// Drives the "Purge Non-Video Audio Junk…" confirmation sheet. Flipped
    /// true by the Catalog-menu command (VideoScanApp); the sheet is bound
    /// in ContentView. Model-level (not a view @State) precisely so the
    /// app-level menu can open it. The sheet recomputes the live candidate
    /// count + top-trees breakdown on appear — never a hard-coded number.
    @Published var showUnrelatedAudioPurgeSheet: Bool = false

    // MARK: - Non-Video Media Purge (logic in VideoScanModel+NonVideoMediaPurge.swift)

    /// Drives the unified "Purge Non-Video Media…" dialog opened from the
    /// Catalog menu. Flipped true by the Catalog-menu command (VideoScanApp);
    /// the sheet is bound in ContentView. Model-level (not a view @State)
    /// precisely so the app-level menu can open it. The volume right-click
    /// entry point (VolumesWindow) drives its OWN local sheet item so it can
    /// pre-select that one volume. Replaces showCoverArtMusicPurgeSheet /
    /// showUnrelatedAudioPurgeSheet as the live purge surface.
    @Published var showNonVideoMediaPurgeSheet: Bool = false
    /// Catalog ▸ "Fingerprint Sound…" (2026-10-14) opens its confirm sheet
    /// through this flag (bound in ContentView), the same door the purge
    /// dialog uses — the menu lives at app level, the sheet in the window.
    @Published var showFingerprintSoundSheet: Bool = false

    // MARK: - Update Catalog (VideoScanModel+UpdateCatalog.swift)
    //
    // Stored here because extensions cannot add stored properties. The
    // ONE door for "humans moved things outside the app": rename badge +
    // deferred rescan-with-preview + relink + the "looks moved" banner.
    /// Sheet visibility — bound in ContentView, set by the Catalog menu,
    /// the rename badge, and the "looks moved" banner.
    @Published var showUpdateCatalogSheet: Bool = false
    /// One row per eligible scan target; a pure value the sheet renders.
    @Published var updateCatalogRows: [UpdateCatalogRow] = []
    /// "Looks moved" banner payload (nil = hidden).
    @Published var looksMovedNotice: LooksMovedNotice?
    /// Normalized roots whose finishing scan must PARK its results for the
    /// sheet instead of committing.
    var updateCatalogDeferredRoots: Set<String> = []
    /// Parked probe results per normalized root — live records, main actor
    /// only. Cleared on Apply and on close.
    var updateCatalogPendingMerges: [String: UpdateCatalogPendingMerge] = [:]
    /// Volumes already prompted with the "looks moved" banner this session
    /// (once per volume unless the user asks again).
    var looksMovedPromptedVolumes: Set<String> = []
    /// Generation guard for the off-main missing-file default check.
    var updateCatalogCheckGeneration: Int = 0

    // MARK: - Master Archive (docs/archive_promotion_workflow.md)
    //
    // Stored here (not in VideoScanModel+MasterArchive.swift) because
    // Swift extensions cannot add stored properties. All the LOGIC —
    // initialize / clear / promote plan / linked-copy index — lives in
    // the extension file.

    /// Where `publishFamilyAssetConfiguration()` publishes the archive
    /// authority the Family Tree, Hallie and research writers read. An
    /// immutable collaborator fixed at init (not state): `.shared` for the
    /// app's one model; a private centre for each model a unit test builds,
    /// so no test leaves the process-wide centre `.unavailable` (GH #511).
    let familyAssetCenter: FamilyAssetConfigurationCenter

    /// The one designated Master Archive, or nil when none. Mirrored into
    /// `catalogStore.masterArchive` on every change so the next catalog
    /// save persists it (additive snapshot key). Loaded from the store
    /// in `init` right after `load()`.
    @Published var masterArchive: MasterArchiveDesignation? {
        didSet {
            catalogStore.masterArchive = masterArchive
            // Family photos / crests follow the same archive authority.
            publishFamilyAssetConfiguration()
            // The whole-volume protection snapshot is rebuilt off-main;
            // until it lands, bulk deletes refuse what they cannot prove.
            if oldValue != masterArchive { noteArchiveVolumeSnapshotStale(reason: "designation changed") }
        }
    }

    /// The cached Master Archive VOLUME snapshot every bulk verb reads
    /// (2026-09-22 follow-up, QA MAJOR 2). Built off the main thread —
    /// see VideoScanModel+ArchiveVolumeSnapshot.swift; never read it
    /// directly, call `archiveVolumeProtection()`.
    var archiveVolumeSnapshotCache = ArchiveVolumeSnapshotCache()
    /// The in-flight off-main rebuild, if any.
    var archiveVolumeSnapshotTask: Task<Void, Never>?
    /// The cached snapshot of the volumes the person marked Read only
    /// (2026-10-03) — see Archive/ReadOnlyVolumeProtection.swift; never read
    /// it directly, call `readOnlyVolumeProtection()`.
    var readOnlyVolumeSnapshotCache = ReadOnlyVolumeSnapshotCache()

    /// Reverse index source-id → promoted-copy record (and copy-id →
    /// source-id), memoized on `RecordsVersion` like the CatalogHelpers
    /// memos. Reads are O(1); the O(records) rebuild runs once per
    /// catalog mutation, never in a view body.
    let archivePromotionIndex = ArchivePromotionIndex()

    /// GH #528: whole-file digest → live archived copy — the date seam's
    /// twin leg (`isDateReadOnly`, VideoScanModel+DateReadOnly.swift). O(1)
    /// lookups; rebuilt lazily when the records array or any row's archive
    /// facts change. See ArchivedContentIndex.swift.
    let archivedContentIndex = ArchivedContentIndex()

    /// GH #371: record id / path / whole-file digest → row, for resolving a
    /// hand-picked People-tab video without walking the catalog. Same
    /// ownership and invalidation as `archivedContentIndex` (records array,
    /// archive facts). See FeaturedPickCatalog.swift.
    let featuredPickCatalog = FeaturedPickCatalog()

    /// GH #190: sha256 digests landed or landing in a Master Archive during
    /// THIS process, per normalized archive root → digest → archive-relative
    /// path. Promote checks it beside the run's index so two identical files
    /// (one batch, or two jobs at once) never both land. In memory only —
    /// see ArchiveDigestIndex.swift for the lifecycle.
    var promoteDigestClaims: [String: [String: String]] = [:]

    /// Sheet driver for "Initialize as Master Archive…" — set by the
    /// Volumes window right-click, the File ▸ Archive menu (after the
    /// open panel), and the no-master alert's fix-it button. Bound in
    /// ContentView. Model-level so every entry point shares ONE sheet.
    @Published var pendingMasterArchiveInitOffer: MasterArchiveInitOffer?

    /// Sheet driver for the Promote confirmation (N files, GB, folders,
    /// warnings). Set by the catalog right-click and the File menu.
    @Published var pendingPromoteRequest: ArchivePromoteRequest?

    /// Sheet driver for "Archived — what next?" (promote-and-prune stage
    /// 2, Rick 2026-09-12): set ONCE per finished Promote batch when every
    /// copy landed verified, and by Tidy → "Copies of archived media" for
    /// the backlog. Bound in ContentView. Dry run: the sheet's Apply is
    /// disabled until Rick has seen the numbers on real batches.
    @Published var pendingArchivedWhatNext: ArchivedWhatNextRequest?

    /// The Media Ledger (stage 2): the append-only, per-file audit trail
    /// under App Support/VideoScan/ledger/ (a test host writes to a
    /// scratch folder). Injectable so a test can point it at a sandbox.
    var mediaLedger = MediaLedger()

    /// True while something is appending to the Master Archive's index
    /// (a Promote job — the Archive Angel's included). A Catalog rename
    /// that would rewrite the index refuses while it answers true
    /// (VideoScanModel+Rename). Wired by VideoScanApp to the Media File
    /// Operations center; nil (tests, previews) = not busy.
    /// (`@MainActor () -> Bool` ≈ a std::function that must be called on
    /// the UI thread.)
    var archiveIndexWriterActive: (@MainActor () -> Bool)?

    /// Archive copies with an Update… sheet open right now (Rick
    /// 2026-09-27: "you can't have two writers — 'This item is being
    /// edited.'"). Main actor, in memory only. VideoScanModel+ArchiveUpdate.
    var archiveUpdatesOpen: Set<UUID> = []

    /// Find Similar Footage: bumped by every "same footage" / "not the
    /// same" / "forget" answer (codex #1674 F4). A run records the value
    /// when it snapshots the catalog; an apply whose snapshot predates the
    /// latest answer is discarded and a fresh run is queued. In memory
    /// only (a relaunch starts every run from a fresh snapshot anyway).
    var footageDecisionRevision = 0

    /// Footage likeness in catalog.sqlite (schema v1.11), by content — the
    /// inspector's "Same footage as (possible)" lines. Read when
    /// catalog.sqlite becomes the authority and after a split records
    /// pairs. Evidence only; never read by a delete path.
    let footageLikeness = FootageLikenessStore()

    /// Provenance roles in catalog.sqlite (schema v1.12): what each content
    /// is, set by Rick through Provenance ▸ Set Role — the feature's store
    /// (ProvenanceRoleStore.swift; rule 12: state behind a seam, no model
    /// extension). Attached to the committer when catalog.sqlite becomes the
    /// authority; a viewer or a JSON session leaves it unattached (refuses).
    let provenanceRoles = ProvenanceRoleStore()

    /// The public bit in catalog.sqlite (schema v1.15): which contents the
    /// whole family may watch, set by Rick through Make Public / Make
    /// Private — the feature's store (PublicMarkStore.swift; rule 12: state
    /// behind a seam, no model extension). Attached to the committer when
    /// catalog.sqlite becomes the authority; a viewer or a JSON session
    /// leaves it unattached (refuses, and everything reads as private).
    let publicMarks = PublicMarkStore()

    /// Issues in catalog.sqlite (schema v1.17, `issue_runs`): each detector's
    /// latest answer per content — the feature's store (IssueStore.swift;
    /// rule 12: state behind a seam, no model extension). The catalog-backed
    /// `IssueRunStoring`. Attached to the committer when catalog.sqlite
    /// becomes the authority; a JSON session leaves it unattached (it
    /// refuses, and every file reads as not checked).
    let issueStore = IssueStore()

    /// Estimated provenance (DECISIONS 2026-11-10): what a rule proposes an
    /// archived capture master is — shown as PROVISIONAL until Rick confirms
    /// (ProvenanceEstimateStore.swift; rule 12: state behind a seam, no model
    /// extension). Attached to the committer when catalog.sqlite becomes the
    /// authority; unattached it shows nothing and refuses.
    let provenanceEstimates = ProvenanceEstimateStore()

    /// The provenance fields Rick types — digitization date, tape, source
    /// (DECISIONS 2026-11-27; ProvenanceFieldsStore.swift; rule 12: state
    /// behind a seam, no model extension). Rows of `provenance_assertions`;
    /// attached when catalog.sqlite becomes the authority; unattached it
    /// shows unknown and refuses.
    let provenanceFields = ProvenanceFieldsStore()

    /// New media waiting for their provenance to be offered: files a scan or
    /// a manual add brought in, until Fill In Full Hashes shows which are
    /// content the catalog never saw (NewMediaProvenanceStore.swift; rule 12).
    let newMediaProvenance = NewMediaProvenanceStore()

    /// Held back at import (GH #339, DECISIONS 2026-11-25 evening): the rows
    /// the October import kept in `quarantine` — Catalog Status's count, the
    /// read-only list, Find Moved Copies' offers and Rick's confirmed carry
    /// (HeldBackStore.swift; rule 12: state behind a seam, no model
    /// extension). Attached to the committer when catalog.sqlite becomes the
    /// authority; unattached it shows nothing and refuses.
    let heldBack = HeldBackStore()

    /// The background helper's journal into catalog.sqlite (schema v1.13,
    /// JournalApplier.swift; rule 12: state behind a seam). Attached to the
    /// committer when catalog.sqlite becomes the authority; its journal is
    /// `background/journal` beside catalog.json (App Support in production,
    /// the sandbox under a test host).
    let journalApplier = JournalApplier()

    /// The era job's observations as the app shows them (MachineEraStore.swift;
    /// rule 12): the inspector's "Machine era" line, the Catalog Status
    /// convergence count, the era words in search. Attached with the
    /// journal applier; refreshed after each of its commits.
    let machineEras = MachineEraStore()

    /// Alert driver: "You need to designate a volume as the master
    /// archive." Carries the ids the user tried to promote so the fix-it
    /// button can re-offer the promotion after Initialize.
    @Published var pendingPromoteWithoutMaster: ArchivePromoteWithoutMaster?

    /// Non-nil when the volume mounted at the designation's path is NOT
    /// the archive volume (UUID mismatch — codex R3 blocker 1). Set by
    /// `reresolveMasterArchiveMount`; every write path refuses while set;
    /// the UI surfaces it. Cleared by a successful re-resolution or a
    /// fresh Initialize.
    @Published var masterArchiveIdentityMismatch: String?

    /// Volume-role taxonomy migration (2026-08-16): targets whose persisted
    /// role was "Archive" but which are NOT the designated Master Archive.
    /// `.archive` now means THE Master Archive, so we do not silently
    /// rename these — the Volumes window surfaces a one-time sheet asking
    /// Workspace / Backup for each. Filled by
    /// `migrateVolumeRoles()`, drained by `resolveRoleReclassification`.
    @Published var pendingRoleReclassifications: [CatalogScanTarget] = []

    // MARK: - Logging (delegates to DashboardState)

    func log(_ msg: String) { dashboard.log(msg) }

    func clearResults() {
        let ids = Set(records.map(\.id))
        records = []
        purgeCatalogRows(ids: ids, reason: "Clear Results")   // cutover B2.3: explicit
        // Wholesale reseed of records — same reasoning as deleteAllCatalog:
        // the banner has nothing left to undo, so drop it.
        clearPurgeUndoState()
        outputCSVPath = ""
        previewImage = nil
        previewFilename = ""
        previewOfflineVolumeName = nil
        previewUnavailable = false
        resetFilmstrip(forNewPath: nil)
        saveCatalogNow()
    }

    func clearCache() -> Int {
        let before = metadataCache.count
        metadataCache.clearAll()
        let after = metadataCache.count
        // We just paid for the authoritative COUNT(*) — seed the memo
        // directly instead of scheduling a refresh.
        cacheCountMemo = (value: after, fetchedAt: Date())
        log("━━ Metadata cache cleared: \(before) → \(after) entries (DB VACUUM done) ━━")
        return before
    }

    /// Drop cached probe results whose path lives under `target.searchPath`.
    /// Called from per-target Reset and per-target Trash so a re-scan of the same
    /// volume actually re-runs ffprobe instead of returning instantly from cache.
    func clearCacheForTarget(_ target: CatalogScanTarget) {
        let path = target.searchPath
        guard !path.isEmpty else { return }
        let dropped = metadataCache.clearForPathPrefix(path)
        if dropped > 0 {
            log("  Dropped \(dropped) cached probe entries under \(path)")
            // Memoized count is now wrong — adjust in place (exact: we
            // know how many rows were dropped) and let the TTL refresh
            // reconcile any drift.
            if let memo = cacheCountMemo {
                cacheCountMemo = (value: max(0, memo.value - dropped), fetchedAt: memo.fetchedAt)
            }
        }
    }

    func resetTarget(_ target: CatalogScanTarget) {
        target.reset()
        clearCacheForTarget(target)
        // Drop in-memory records that came from this target so the table
        // reflects the reset — through the guarded helper (2026-07-03):
        // records still covered by another registered target's root are
        // KEPT, and any removal >50 records lands a
        // catalog.pre-target-removal snapshot first (or degrades to
        // no-removal). The bare removeAll that used to live here is the
        // hole QA flagged after the 2,720-record folder-target loss.
        removeCatalogRecords(underTargetRoot: target.searchPath, action: "reset",
                             identity: .own(target.volumeUUID))
    }

    // MARK: - Probe-cache count (memoized)
    //
    // `metadataCache.count` is a synchronous SQLite COUNT(*) under the
    // cache's shared NSLock. The toolbar read it PER RENDER — every
    // arrow-key step paid a lock acquisition that probe writers also
    // contend on (audit 2026-06-10). Now the value is memoized with a
    // coarse TTL; the refresh runs off the main thread and only nudges
    // the UI when the number actually changed.

    /// (value, fetchedAt) memo. Internal-by-fileprivate contract: only
    /// cacheCount / refreshCacheCountSoon / clearCache paths touch it.
    var cacheCountMemo: (value: Int, fetchedAt: Date)?
    private var cacheCountRefreshInFlight = false
    private let cacheCountTTL: TimeInterval = 10

    /// Memoized probe-cache row count. Reading a stale value schedules a
    /// background refresh (stale-while-revalidate, same idea as
    /// SWRProbeCache) — the getter itself never touches SQLite.
    var cacheCount: Int {
        if let memo = cacheCountMemo,
           Date().timeIntervalSince(memo.fetchedAt) < cacheCountTTL {
            return memo.value
        }
        refreshCacheCountSoon()
        return cacheCountMemo?.value ?? 0
    }

    /// Schedule an off-main-thread COUNT(*) refresh; coalesced so render
    /// storms can't stack queries. Safe to call from a view body — it only
    /// mutates non-@Published bookkeeping synchronously.
    func refreshCacheCountSoon() {
        guard !cacheCountRefreshInFlight else { return }
        cacheCountRefreshInFlight = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let fresh = self.metadataCache.count   // nonisolated, lock inside
            await MainActor.run {
                let changed = self.cacheCountMemo?.value != fresh
                self.cacheCountMemo = (value: fresh, fetchedAt: Date())
                self.cacheCountRefreshInFlight = false
                // Only poke SwiftUI when the displayed number moved.
                if changed { self.objectWillChange.send() }
            }
        }
    }
}
