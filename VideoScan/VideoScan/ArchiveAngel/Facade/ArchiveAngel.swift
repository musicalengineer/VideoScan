// ArchiveAngel.swift
// The Archive Angel's ONE front door (docs/design/archive_angel_consolidation_plan.md,
// "Target architecture"). The rest of the app talks to `model.archiveAngel`
// and to the few public views (ArchiveAngelStrip, ArchiveAngelMenuItems,
// ArchiveAngelCatalogBadgeView, ArchiveAngelJobDetailView,
// ArchiveAngelShowCopiesHost); everything else
// under ArchiveAngel/ is the module's inside. ArchiveAngelBoundarySensorTests
// fails when app code reaches past this surface.
//
// S2 (2026-09-22): the façade OWNS the Angel's state — the evidence store,
// the background sweep, the attention memory, the settings, the prepared
// batches the Archive tab shows (moved here from ArchiveView), and the
// recommendation policy — and reaches the app only through the seams in
// Seams/AngelSeams.swift. Behaviour is unchanged (S0's characterization
// tests pin it).
//
// LOGGING: every action entry point writes a START line and a result line
// to the unified log (subsystem Rick-Breen.VideoScan, category
// "archiveAngel"); the ones a person triggers (Prepare, Assess Now, Assess
// Continuously) also go to the console + videoscan.log. O(1) reads and the
// debounced signals (catalogChanged, noteAttention) are deliberately NOT
// logged — they run on every records change / ledger append.
//
// (For Rick: think of this as the module's public header plus its owning
// object — one instance per catalog model, created lazily by the model.)

import Combine
import Foundation
import OSLog
import VideoScanCore

private let facadeLog = Logger(subsystem: "Rick-Breen.VideoScan", category: "archiveAngel")

@MainActor
final class ArchiveAngel: ObservableObject {

    /// What the catalog shows for a record (grade, score, why-lines, floor).
    typealias Evidence = ArchiveAngelEvidenceRecord
    /// The catalog row's "Promote me" / "Worth a look" chip.
    typealias Badge = ArchiveAngelCatalogBadge

    /// The prepared batches the Archive tab shows. Read from the buffer
    /// OUTSIDE any view body (disk I/O), by `refreshBatches`.
    struct Batches: Equatable {
        /// `.ready` batches with at least one ready row, newest first.
        var ready: [ArchiveAngelPlan] = []
        /// Batch folders whose plan can't be read (audit #7) — listed, never touched.
        var unreadable: [ArchiveAngelPlanStore.UnreadableBatch] = []
        /// Buffer hygiene (curation Phase 2, 2026-09-19): what is waiting in
        /// the buffer and what finished batches still hold.
        var hygiene: ArchiveAngelBufferHygiene.Report = .empty
    }

    // MARK: State (owned)

    let environment: AngelEnvironment
    /// Archive Angel phase 2 (2026-09-09): the evidence sidecar.
    let store: ArchiveAngelEvidenceStore
    /// The background scoring sweep over the evidence store.
    let sweep: ArchiveAngelSweep
    /// Angel Checks (docs/design/archive_angel_wise_design.md §4): Verify Audio on
    /// the top of the list, in the background, before a row is shown as
    /// "Needs audio checked".
    let checks: ArchiveAngelChecks
    /// Phase 1 attention memory — derived from the Media Ledger's
    /// angelProposed / angelSkipped / angelCleared lines.
    let attention: ArchiveAngelAttentionStore
    /// The recommendation rules (built-in, bundled default, or Rick's
    /// policy.json). Loaded ONCE, off the main actor, starting when the
    /// façade is made (codex #1643: reading and validating policy.json
    /// used to run in this main-actor initializer). Until it lands this is
    /// the built-in rule set and `policyIsLoaded` is false; the sweep waits
    /// for the load (`policyLoaded()`) and Prepare refuses until then.
    private(set) var policy: AngelRecommendationPolicy = .builtIn
    /// Rules v13 coverage: bumped on every catalog change (`catalogChanged`)
    /// and stamped into the evidence at each sweep's snapshot. The per-year
    /// backlog the coverage rules read is a catalog fact, so a Prepare with
    /// coverage on declines evidence stamped older than this. Within a
    /// launch only; restarts at 0.
    private(set) var catalogRevision = 0
    /// QA MAJOR-4: the launch this façade's `catalogRevision` counts within
    /// — stamped beside the revision; a stamp from another launch is never
    /// current (the counter restarts at 0).
    let launchToken = UUID().uuidString
    /// Rules v14 event labels: the People tab's birthdays, read OFF the
    /// main actor through `environment.familyBirthdays` when the façade is
    /// made and again before every sweep (an edited birthday counts from
    /// the next assessment). [] until the first read lands, and always
    /// under a test host.
    private(set) var familyBirthdays: [FamilyBirthday] = []
    private(set) var policySource: AngelRecommendationPolicy.Source = .builtIn
    private(set) var policyIsLoaded = false
    private var policyLoad: Task<Void, Never>?
    /// Lines the policy load wants a person to see (a refused override…),
    /// written once the console exists (`launch()`) and the load is in.
    private var policyNotices: [String] = []
    private var launched = false

    /// "Assess Continuously" — ON by default (scoring reads catalog fields
    /// + Spotlight, never media). A test host starts from the pristine ON
    /// default and never reads Rick's preference.
    @Published private(set) var sweepEnabled: Bool
    /// "Check Sound in the Background" — ON by default (§4).
    @Published private(set) var checksEnabled: Bool
    /// "Keep footage groups current" — ON by default (§5).
    @Published private(set) var footageAutoEnabled: Bool
    @Published private(set) var batches = Batches()
    /// Records the batches ON DISK hold — see `refreshRecordIDsInBatchesOnDisk`.
    private(set) var recordIDsInBatchesOnDisk: Set<UUID> = []
    /// THE HAND-OVER (codex #258 F7): what a Prepare that has just ENDED
    /// was holding — still held here until a reading of the buffer that
    /// began after it ended has been published (`notePrepareEnded`). Without
    /// it there is a gap: the running job stops holding the instant it
    /// ends, and the prepared set only says so at the next refresh.
    private(set) var recordIDsHandedOver: Set<UUID> = []
    /// Each handed-over id → the hand-over it came with; a reading clears
    /// only the hand-overs made before it began.
    private var handOverSequence: [UUID: UInt64] = [:]
    private var handOverCount: UInt64 = 0
    /// Readings of the buffer, in the order they BEGAN; an older one that
    /// finishes late is dropped (it may predate a batch a newer one saw).
    private var bufferReadingsBegun: UInt64 = 0
    private var bufferReadingPublished: UInt64 = 0
    /// Keep footage current: the automatic run fires once after the first
    /// COMPLETE sweep of a launch, and again after a catalog change once
    /// `footageRearmSeconds` have passed since the last automatic run.
    /// Persisted (QA MAJOR-4) in the environment's defaults — never in a
    /// test host's `.standard` (Rick's real preferences; see
    /// `ArchiveAngelSettings.persistsFootageStamp`), where it is in memory.
    var lastFootageAutoRunAt: Date? {
        ArchiveAngelSettings.footageLastAutoRunAt(in: environment.defaults, isTestHost: environment.isTestHost)
            ?? footageRunInMemory
    }
    private var footageRunInMemory: Date?
    private var footageArmed = true
    private var footageRearmTask: Task<Void, Never>?
    /// The last stalled count logged (only a change is logged).
    private var lastStalledLogged: Int?
    private var checksForwarder: AnyCancellable?
    /// ONE set of numbers (S3b): the class counts every surface reads —
    /// the strip headline, the badge, the catalog filter.
    /// Rebuilt by `rebuildRecommendations()` (ArchiveAngel+Recommendations).
    @Published private(set) var recommendations = ArchiveAngelRecommendationSummary()
    /// The pending live recount after a catalog change.
    var recountTask: Task<Void, Never>?
    /// The Catalog's "Ready for archive" / "Angel pick" hints, one per
    /// recommended record — rebuilt off the main actor after every recount
    /// (ArchiveAngel+CatalogHints.swift).
    @Published private(set) var catalogHints = ArchiveAngelCatalogHints()
    /// The hint build in flight; a newer recount cancels and supersedes it.
    var catalogHintTask: Task<Void, Never>?
    var catalogHintGeneration = 0
    /// The catalog's Show Copies… sheet (S4) — its own small observable so
    /// the sheet host does not re-render on every recount.
    let showCopiesPresenter = ArchiveAngelShowCopiesPresenter()
    /// Refreshes are stamped when requested; a scan publishes only if it
    /// is newer than what is on screen (codex review 2026-09-20 #9).
    private var refreshGeneration = 0

    // MARK: Seams (non-owning)

    /// The composition root. VideoScanModel conforms to AngelCatalog,
    /// AngelNavigator, AngelArchive and AngelLedger (AppConformances.swift);
    /// the concrete type is kept only because the core job still takes it
    /// (S6). `weak` ≈ a non-owning pointer that nils itself — the model
    /// owns this façade, never the other way round.
    private weak var model: VideoScanModel?
    /// The MFO center, attached by VideoScanApp once it exists. nil = no
    /// job can be running (the pre-S2 default closure answered "not busy").
    private weak var jobRunner: (any AngelJobRunner)?

    var catalog: (any AngelCatalog)? { model }
    /// Rules v17: the Issues store the Inspector reads (the MFO center's),
    /// nil until the center is attached — candidates are then `.unknown`.
    var issueRuns: IssueRunStore? { jobRunner?.issueRuns }
    var navigator: (any AngelNavigator)? { model }
    var archive: (any AngelArchive)? { model }
    var ledger: (any AngelLedger)? { model }

    init(model: VideoScanModel, environment: AngelEnvironment = .app) {
        self.model = model
        self.environment = environment
        // The evidence is stamped with the policy it was scored under; a
        // file from other rules is re-scored (S2, QA 2026-09-22 #3). The
        // stamp is set to the LOADED policy's in `adoptPolicy`, which runs
        // before the evidence is read or any sweep scores.
        let store = ArchiveAngelEvidenceStore(directory: environment.evidenceDirectory,
                                              policyFingerprint: AngelRecommendationPolicy.defaultFingerprint)
        self.store = store
        self.sweep = ArchiveAngelSweep(store: store)
        self.checks = ArchiveAngelChecks()
        self.attention = ArchiveAngelAttentionStore()
        let settings = environment.isTestHost
            ? ArchiveAngelSettings()
            : ArchiveAngelSettings.restored(from: environment.defaults)
        self.sweepEnabled = settings.sweepEnabled
        self.checksEnabled = settings.checksEnabled
        self.footageAutoEnabled = settings.footageAutoEnabled
        // The strip observes the façade; the checks' own changes (status,
        // the queued ids) are forwarded so rows re-render on them.
        checksForwarder = checks.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // After every evidence replace (the new file is in place): recount.
        store.didChange = { [weak self] in self?.rebuildRecommendations() }
        // Read + validate policy.json OFF the main actor (bounded: ≤ 1 MB,
        // linear, no regex), then adopt it here.
        let overrideURL = environment.policyOverrideURL
        let bundledURL = environment.bundledPolicyURL
        policyLoad = Task { [weak self] in
            let loaded = await AngelRecommendationPolicy.loadOffMain(overrideURL: overrideURL, bundledURL: bundledURL)
            self?.adoptPolicy(loaded)
            await self?.refreshFamilyBirthdays()
        }
    }

    /// Waits for the off-main policy load (instant once it has landed).
    func policyLoaded() async {
        await policyLoad?.value
    }

    /// Re-reads the People tab's birthdays off the main actor (a few dozen
    /// small JSON files, read-only) and adopts them here.
    func refreshFamilyBirthdays() async {
        let birthdays = await Self.readBirthdaysOffMain(environment.familyBirthdays)
        familyBirthdays = birthdays
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func readBirthdaysOffMain(_ read: @escaping @Sendable () -> [FamilyBirthday]) async -> [FamilyBirthday] {
        read()
    }

    /// The loaded rules take effect: the evidence stamp, the sweep's rules,
    /// the log. Main actor; runs once.
    private func adoptPolicy(_ loaded: AngelRecommendationPolicy.Loaded) {
        policy = loaded.policy
        policySource = loaded.source
        store.policyFingerprint = loaded.policy.fingerprint
        sweep.setPolicy(loaded.policy)
        policyIsLoaded = true
        policyNotices += loaded.notices
        facadeLog.info("recommendation policy: \(loaded.source.rawValue, privacy: .public) “\(loaded.policy.name, privacy: .public)” schema \(loaded.policy.schemaVersion) fingerprint \(loaded.policy.fingerprint, privacy: .public)")
        if launched { flushPolicyNotices() }
    }

    private func flushPolicyNotices() {
        for line in policyNotices { catalog?.angelLog(line) }
        policyNotices = []
    }

    /// The one writer of `recommendations` (the rebuild lives in an
    /// extension file; `private(set)` stays in this one).
    func publishRecommendations(_ summary: ArchiveAngelRecommendationSummary) {
        recommendations = summary
        // The Catalog's "Ready for archive" hints follow every recount.
        scheduleCatalogHints()
        // Angel Checks look again at the new top of the list.
        checks.noteRecommendationsChanged()
        logStalledIfChanged()
        // Keep footage current: after the first COMPLETE assessment of a
        // launch (never on a partial checkpoint or a hand-fed summary).
        if footageArmed, store.file?.complete == true, !environment.isTestHost {
            considerFootageRun(trigger: "first complete assessment")
        }
    }

    // MARK: Lifecycle

    /// Called once from the model's init (was configureArchiveAngelSweep).
    /// Loads the sidecar (off-main) so the catalog filter works at once,
    /// then schedules the first scoring run. A test host never starts the
    /// launch task: the setting is the pristine default and the sweep only
    /// runs when a test drives it.
    func launch() {
        store.log = { [weak self] line in
            facadeLog.info("\(line, privacy: .public)")
            self?.catalog?.angelLog(line)
        }
        facadeLog.info("launch START — assessment \(self.sweepEnabled ? "on" : "off", privacy: .public), test host \(self.environment.isTestHost)")
        launched = true
        flushPolicyNotices()
        var configuration = ArchiveAngelSweep.Configuration(
            candidates: { [weak self] in self?.catalog?.archiveAngelSweepCandidates() ?? [] },
            isExternallyBusy: { [weak self] in
                guard let self, let catalog = self.catalog else { return true }
                if catalog.isCatalogBusyForAngel { return true }
                return self.jobRunner?.isBusy ?? false
            },
            attentionState: { [weak self] in
                guard let self else { return (0, nil) }
                return (self.attention.revision, self.attention.lastEventAt)
            },
            catalogState: { [weak self] in (self?.launchToken, self?.catalogRevision ?? 0) },
            policy: policy,
            log: { [weak self] line in self?.catalog?.angelLog(line) }
        )
        // Every run first waits for the off-main policy load (codex #1643),
        // then (rules v14) re-reads the People tab's birthdays off-main.
        configuration.policyReady = { [weak self] in
            await self?.policyLoaded()
            await self?.refreshFamilyBirthdays()
        }
        sweep.configure(configuration, enabled: sweepEnabled)
        checks.configure(checksConfiguration(), enabled: checksEnabled && !environment.isTestHost)

        guard !environment.isTestHost else {
            facadeLog.info("launch done — test host: no launch pass")
            return
        }
        let root = environment.bufferRoot
        Task { [weak self] in
            guard let self, let catalog = self.catalog, let ledger = self.ledger else { return }
            // Buffer companions whose batch folder is already gone (batches
            // cleared before the companion-retirement fix) are retired
            // once per launch — stats off-main, the catalog on main
            // (2026-09-21; VideoScanModel+ArchiveAngelCompanions).
            await catalog.reconcileArchiveAngelBufferAtLaunch(bufferRoot: root,
                                                         presence: { ArchiveAngelFilePresence.of($0) })
            // The evidence is read under the LOADED policy's stamp.
            await self.policyLoaded()
            // Which records the buffer's batches hold (read-only; GH #258).
            await self.refreshRecordIDsInBatchesOnDisk()
            // Attention memory first (the scorer reads it), then the grades.
            await self.attention.load(from: ledger.mediaLedger)
            let loaded = await self.store.load()
            // No sidecar, or one assessed under older rules: the grades
            // are needed now, not in 90 s — a pass is under 2 s.
            self.sweep.scheduleLaunchRun(delay: loaded ? nil : 15)
            facadeLog.info("launch done — evidence \(loaded ? "loaded" : "missing or old rules", privacy: .public); \(self.recommendations.headline, privacy: .public)")
        }
    }

    /// The MFO center, once VideoScanApp has it: the sweep parks behind an
    /// active Angel or Promote job (`AngelJobRunner.isBusy`); the checks
    /// and the footage run start through it.
    func attach(jobRunner: any AngelJobRunner) {
        self.jobRunner = jobRunner
        facadeLog.info("job runner attached")
        checks.noteRecommendationsChanged()
    }

    /// Rescore once the catalog settles (the sweep debounces). Called on
    /// every records change — O(1), never logged.
    func catalogChanged() {
        catalogRevision &+= 1
        sweep.noteCatalogChanged()
        // The classes follow the LIVE catalog now, the scores at the next sweep.
        scheduleRecommendationsRecount()
        scheduleFootageRearm()
    }

    // MARK: Angel Checks (§4)

    /// The loop's closures, all through the seams. `facts` is O(1) per
    /// record (one readiness assess, one mount-table lookup).
    func checksConfiguration() -> ArchiveAngelChecks.Configuration {
        var cfg = ArchiveAngelChecks.Configuration(
            ranked: { [weak self] in self?.recommendations.ranked ?? [] },
            facts: { [weak self] id in self?.checkFacts(for: id) },
            start: { [weak self] id in
                guard let self, let model = self.model, let runner = self.jobRunner,
                      let rec = self.catalog?.record(forID: id) else { return nil }
                return runner.startVerifyAudioForAngel(record: rec, model: model)
            },
            verdict: { [weak self] id in
                guard let rec = self?.catalog?.record(forID: id) else { return nil }
                return (rec.audioVerifyStatus, rec.audioVerifyNote)
            },
            isExternallyBusy: { [weak self] in
                guard let self, let catalog = self.catalog else { return true }
                if catalog.isCatalogBusyForAngel { return true }
                return self.jobRunner?.isBusy ?? true   // no runner yet = nothing can start
            })
        cfg.lastInteraction = { [weak self] in self?.catalog?.lastUserInteractionAt }
        cfg.isAnyJobActive = { [weak self] in self?.jobRunner?.hasActiveJobs ?? true }
        cfg.isReadOnly = { [weak self] in self?.catalog?.isReadOnly ?? true }
        cfg.log = { [weak self] line in self?.note(line) }
        return cfg
    }

    /// One record as the checks see it (nil = gone from the catalog).
    func checkFacts(for id: UUID) -> ArchiveAngelCheckFacts? {
        guard let catalog, let rec = catalog.record(forID: id), catalog.isRecommendableNow(rec) else { return nil }
        let readiness = ArchiveReadiness.assess(record: rec)
        let root = archive?.masterArchiveRootPath
        let onMaster = root.map { rec.fullPath.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } ?? false
        return ArchiveAngelCheckFacts(
            id: rec.id, filename: rec.filename, fullPath: rec.fullPath,
            audioNotVerified: readiness.audio == .notVerified,
            hasAudioTrack: rec.streamType == .videoAndAudio || rec.streamType == .audioOnly,
            volumeMounted: VolumeReachability.isVolumeReachable(path: rec.fullPath),
            onMasterArchive: onMaster)
    }

    /// The person pressed an Angel button (a row, the strip, a sheet):
    /// Angel Checks wait `quietSeconds` before reading a disk (QA MAJOR-2).
    /// O(1), never logged.
    func noteInteraction() {
        catalog?.noteUserInteraction()
    }

    /// "Check Sound in the Background": persist, then start/stop the loop.
    func setChecks(_ on: Bool) {
        note("Archive Angel: Check Sound in the Background → \(on ? "on" : "off") — START")
        noteInteraction()   // the person is here: a first check waits the quiet window
        checksEnabled = on
        ArchiveAngelSettings.saveChecksEnabled(on, to: environment.defaults)
        checks.setEnabled(on)
        note("Archive Angel: Check Sound in the Background is \(on ? "on" : "off") — \(checks.status.line)")
    }

    /// The rows the checker is handling right now (queued or running).
    var checkingIDs: Set<UUID> { checks.checkingIDs }

    /// The stalled count over the first page of the list (O(page)),
    /// logged only when it changes.
    func logStalledIfChanged(pageSize: Int = ArchiveAngelAssessmentPanel.pageSize) {
        guard let catalog else { return }
        var facts: [ArchiveAngelRowFacts] = []
        for id in recommendations.ranked.prefix(pageSize) {
            guard let rec = catalog.record(forID: id) else { continue }
            facts.append(ArchiveAngelRowFacts.make(record: rec, evidence: store.record(for: id),
                                                   kind: recommendationClass(for: id) ?? .notNow,
                                                   isBeingChecked: false))
        }
        let stalled = ArchiveAngelStalled.count(rows: ArchiveAngelListRowBuilder.rows(facts), checking: checks.checkingIDs)
        guard stalled != lastStalledLogged else { return }
        lastStalledLogged = stalled
        let state = !checksEnabled ? "off" : (checks.status.isParked ? "parked" : "on")
        note("Archive Angel: \(stalled) recommended row\(stalled == 1 ? "" : "s") waiting for a sound check (checks \(state))")
    }

    // MARK: Keep footage current (§5)

    /// A run is stale when nothing is grouped or the newest run is older
    /// than this.
    static let footageStaleSeconds: TimeInterval = 24 * 3600
    /// After an automatic run, a catalog change re-arms one only this much later.
    static let footageRearmSeconds: TimeInterval = 6 * 3600
    static let footageRearmDebounceSeconds: TimeInterval = 5 * 60

    /// "Keep footage groups current": persist; on → consider a run now.
    func setFootageAuto(_ on: Bool) {
        note("Archive Angel: Keep footage groups current → \(on ? "on" : "off") — START")
        footageAutoEnabled = on
        ArchiveAngelSettings.saveFootageAutoEnabled(on, to: environment.defaults)
        if on { footageArmed = true; considerFootageRun(trigger: "setting turned on") }
        note("Archive Angel: Keep footage groups current is \(on ? "on" : "off")")
    }

    /// Start Find Similar Footage (whole catalog) when armed, enabled, not
    /// read-only, nothing else busy, and the groups are stale. Returns
    /// whether a run was started. Internal so tests can drive it without
    /// a launch pass; the automatic callers add the test-host gate.
    @discardableResult
    func considerFootageRun(trigger: String, now: Date = Date()) -> Bool {
        guard footageArmed, footageAutoEnabled, let model, let catalog, let runner = jobRunner else { return false }
        guard !catalog.isReadOnly, !catalog.isCatalogBusyForAngel, !runner.isBusy else { return false }
        // QA MAJOR-4: currency is WHEN THE LAST AUTOMATIC RUN STARTED, not
        // the newest record stamp — a run that changes no answer writes
        // nothing, so on a stable catalog the record stamps never move and
        // every launch used to start a whole-catalog run.
        let last = lastFootageAutoRunAt
        let stale = last.map { now.timeIntervalSince($0) > Self.footageStaleSeconds } ?? true
        footageArmed = false
        let currency = catalog.footageCurrency()
        let lastText = last.map { Self.dayFormatter.string(from: $0) } ?? "never"
        guard stale else {
            facadeLog.info("keep footage current (\(trigger, privacy: .public)): current — last automatic run \(lastText, privacy: .public), \(currency.grouped) grouped")
            return false
        }
        note("Archive Angel: Keep footage groups current — START (\(trigger); last automatic run \(lastText); \(currency.grouped) record(s) grouped)")
        guard let job = runner.startFindSimilarFootageForAngel(model: model) else {
            note("Archive Angel: Keep footage groups current — not started (the operations center refused it)")
            return false
        }
        footageRunInMemory = now
        ArchiveAngelSettings.saveFootageLastAutoRunAt(now, to: environment.defaults, isTestHost: environment.isTestHost)
        note("Archive Angel: Keep footage groups current — started “\(job.title)”")
        return true
    }

    /// A catalog change re-arms the automatic run once `footageRearmSeconds`
    /// have passed since the last one, debounced 5 min so a scan's stream
    /// of appends is one look.
    private func scheduleFootageRearm() {
        guard footageAutoEnabled, !environment.isTestHost else { return }
        if let last = lastFootageAutoRunAt, Date().timeIntervalSince(last) < Self.footageRearmSeconds { return }
        footageRearmTask?.cancel()
        footageRearmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.footageRearmDebounceSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.footageArmed = true
            self.considerFootageRun(trigger: "catalog changed")
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .gmt
        return f
    }()

    /// Attention events were just ledgered: fold them into the memory and
    /// let the grades catch up (debounced). O(events), never logged here —
    /// the ledger line is the record.
    func noteAttention(_ events: [MediaLedgerEvent]) {
        attention.note(events)
        sweep.noteCatalogChanged()
    }

    // MARK: Recommend (O(1) reads — safe in a row or an inspector)

    /// Ready + Needs a date + Worth a look, not already in a prepared
    /// batch — the "Archive candidates" set behind the catalog badges (S3b: the
    /// classes, the same numbers the Archive tab shows).
    var candidateIDs: Set<UUID> { recommendations.candidateIDs }

    /// The records a Prepare that is still running holds (GH #258) — not
    /// in `recommendations` yet: a batch joins the prepared set only once
    /// it is ready. Read from the running job itself, through the job
    /// runner; empty when none is attached (then no job can be running).
    var recordIDsInRunningPrepare: Set<UUID> { jobRunner?.recordIDsInRunningPrepare ?? [] }

    /// A Prepare just ended (finished, failed, cancelled or refused) holding
    /// `ids`: they stay held — `recordIDsHandedOver` — until a reading of
    /// the buffer that BEGINS after this call has been published; that
    /// reading says what became of them (a ready batch holds them on; a
    /// batch with nothing prepared frees them). A reading is started here.
    /// Called by the job itself the moment its state turns inactive.
    func notePrepareEnded(holding ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        handOverCount += 1
        for id in ids { handOverSequence[id] = handOverCount }
        recordIDsHandedOver.formUnion(ids)
        Task { await self.refreshRecordIDsInBatchesOnDisk() }
    }

    /// Re-read which records the buffer's batches hold, from their own
    /// plan.json files — the same rule Prepare uses to keep a second batch
    /// off the same rows (`ArchiveAngelPlanStore.inFlightRecordIDs`: ready
    /// rows of a ready or promoting batch, and the rows of a batch being
    /// prepared right now). STRICTLY READ-ONLY: it lists and decodes; it
    /// never settles, removes or rewrites a batch folder (that is
    /// `refreshBatches`, which only the Archive tab asks for). Off the main
    /// actor; called at launch, after every `refreshBatches`, when a Prepare
    /// ends, and by Delete Duplicates before it plans, before it resumes
    /// and before EVERY copy's turn — so its hold never depends on the
    /// Archive tab having been opened, nor on which route saved a batch
    /// (GH #258; codex #258 F7).
    ///
    /// Readings may overlap. Each takes a number when it BEGINS; one that
    /// finishes after a later-begun reading was published is dropped — an
    /// older picture of the buffer never overwrites a newer one.
    func refreshRecordIDsInBatchesOnDisk() async {
        let root = environment.bufferRoot
        bufferReadingsBegun += 1
        let reading = bufferReadingsBegun
        let handOversBefore = handOverCount
        let ids: Set<UUID>
        if let reader = diskBatchReaderForTests { ids = await reader(root) } else { ids = await Self.readRecordIDsInBatches(bufferRoot: root) }
        guard reading > bufferReadingPublished else { return }
        bufferReadingPublished = reading
        if ids != recordIDsInBatchesOnDisk { recordIDsInBatchesOnDisk = ids }
        // The hand-over is complete for every Prepare that ended BEFORE this
        // reading began: what became of its records is in `ids` now.
        if !handOverSequence.isEmpty {
            handOverSequence = handOverSequence.filter { $0.value > handOversBefore }
            recordIDsHandedOver = Set(handOverSequence.keys)
        }
    }

    /// The DISK TRUTH for one record, for a disk thread: is it a row of a
    /// batch in the buffer right now? FRESH: every plan.json is read and
    /// decoded at the moment of the call — no cache, no fingerprint (codex
    /// #258 r3-2) — because this is what Delete Duplicates asks at the
    /// FINAL VERDICT, immediately before it removes a file (F6/F7).
    /// THREE answers (codex #258 r4-2): free, held, or UNCERTAIN — part of
    /// the buffer could not be read, so nothing is known about what that
    /// part holds; the caller must not treat that as free.
    /// Read-only. DISK I/O: never call the returned probe on the main thread.
    func recordInBatchOnDiskFreshProbe() -> @Sendable (UUID) -> ArchiveAngelPlanStore.FreshHold {
        let root = environment.bufferRoot
        return { id in
            switch ArchiveAngelPlanStore.inFlightRecordIDsFresh(bufferRoot: root) {
            case .ids(let ids): return ids.contains(id) ? .held : .free
            case .uncertain(let why): return .uncertain(why)
            }
        }
    }

    /// What a whole-catalog writer must know before it copies rows: the
    /// words for every open batch, or for a buffer that could not be read —
    /// empty when the buffer holds nothing. The public door to the same
    /// fresh read Delete Duplicates uses, so a writer never names the plan
    /// store (boundary sensor, 2026-10-18). Its first caller, Import to
    /// SQLite, was retired 2026-10-20; no production code calls it now.
    /// Read-only. DISK I/O: never call the returned probe on the main thread.
    func openBatchesProbe() -> @Sendable () -> [String] {
        let root = environment.bufferRoot
        return {
            switch ArchiveAngelPlanStore.inFlightRecordIDsFresh(bufferRoot: root) {
            case .ids(let ids): return ids.isEmpty ? [] : ["Archive Angel batches holding \(ids.count) row(s)"]
            case .uncertain(let why): return ["Archive Angel buffer: \(why)"]
            }
        }
    }

    /// TEST SEAM: stands in for the buffer read, so a test can make two
    /// readings overlap. nil in production.
    var diskBatchReaderForTests: (@Sendable (URL) async -> Set<UUID>)?

    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated static func readRecordIDsInBatches(bufferRoot: URL) async -> Set<UUID> {
        ArchiveAngelPlanStore.inFlightRecordIDsCached(bufferRoot: bufferRoot)
    }

    func evidence(for id: UUID) -> Evidence? { store.record(for: id) }

    /// The record's EFFECTIVE class — stored evidence, the batches'
    /// overlay and the live refusal (codex #1643 A3: the same answer the
    /// counts and the filter give). nil = not assessed and not in a batch.
    func recommendationClass(for id: UUID) -> ArchiveAngelRecommendationClass? {
        effectiveRecommendation(for: id)?.kind
    }

    /// The row chip, drawn from the effective class — never "Promote me"
    /// on a record the counts excluded or a batch promoted.
    func badge(for id: UUID) -> Badge? {
        guard let kind = recommendationClass(for: id) else { return nil }
        return ArchiveAngelCatalogBadge.make(kind: kind, record: store.record(for: id))
    }

    /// Bumps on EVERY recount — every sweep result and every batch change —
    /// and when the Catalog hints land (rows re-render their badge on it).
    /// Both counters only grow, so their sum grows whenever either does.
    var evidenceRevisionPublisher: AnyPublisher<Int, Never> {
        $recommendations.map(\.revision)
            .combineLatest($catalogHints.map(\.revision))
            .map { $0 &+ $1 }
            .removeDuplicates().dropFirst().eraseToAnyPublisher()
    }

    /// The one writer of `catalogHints` (the build lives in
    /// ArchiveAngel+CatalogHints; `private(set)` stays in this file).
    func publishCatalogHints(_ byID: [UUID: ArchiveAngelCatalogHint]) {
        catalogHints = ArchiveAngelCatalogHints(byID: byID, revision: catalogHints.revision &+ 1)
    }

    /// Changes only when the candidate set does (the filter recomputes on it).
    var candidateIDsPublisher: AnyPublisher<Set<UUID>, Never> {
        $recommendations.map(\.candidateIDs).removeDuplicates().dropFirst().eraseToAnyPublisher()
    }

    /// "Assess Now": re-score every record (a few seconds).
    func assessNow() {
        note("Archive Angel: Assess Now — START (\(sweep.status.line))")
        sweep.rescoreNow()
        note("Archive Angel: Assess Now — \(sweepEnabled ? sweep.status.line : "not run: Assess Continuously is off")")
    }

    /// "Assess Continuously": persist, then start/stop the sweep.
    func setContinuous(_ on: Bool) {
        note("Archive Angel: Assess Continuously → \(on ? "on" : "off") — START")
        sweepEnabled = on
        ArchiveAngelSettings.saveSweepEnabled(on, to: environment.defaults)
        sweep.setEnabled(on)
        if on { sweep.rescoreNow() }
        note("Archive Angel: Assess Continuously is \(on ? "on" : "off") — \(sweep.status.line)")
    }

    // MARK: Settings the sheets bind to (live reads — the @AppStorage semantics)

    var batchCount: Int { ArchiveAngelSettings.restored(from: environment.defaults).batchCount }
    var makeLossless: Bool { ArchiveAngelSettings.restored(from: environment.defaults).makeLossless }

    func setBatchCount(_ n: Int) {
        objectWillChange.send()
        ArchiveAngelSettings.saveBatchCount(n, to: environment.defaults)
    }

    func setMakeLossless(_ on: Bool) {
        objectWillChange.send()
        ArchiveAngelSettings.saveMakeLossless(on, to: environment.defaults)
    }

    /// "Prove balanced copies after Prepare" (REPORT ONLY; default on). Read
    /// by the Prepare job when its last stage starts.
    var proveBalancedCopies: Bool { ArchiveAngelSettings.restored(from: environment.defaults).proveBalancedCopies }

    func setProveBalancedCopies(_ on: Bool) {
        objectWillChange.send()
        ArchiveAngelSettings.saveProveBalancedCopies(on, to: environment.defaults)
        note("Archive Angel: \(ArchiveAngelSettings.proveBalancedCopiesTitle) → \(on ? "on" : "off")")
    }

    // MARK: Prepare

    /// The start sheet's Start: the Angel picks `count` and prepares them.
    @discardableResult
    func prepare(count: Int, lossless: Bool, using runner: any AngelJobRunner) -> ArchiveAngelJob? {
        startPrepare(count: count, recordIDs: nil, lossless: lossless, runner: runner,
                     what: "\(count) candidates")
    }

    /// The catalog's "Prepare with Archive Angel": exactly these records.
    /// Lossless follows the start sheet's remembered choice.
    @discardableResult
    func prepare(recordIDs: [UUID], using runner: any AngelJobRunner) -> ArchiveAngelJob? {
        startPrepare(count: recordIDs.count, recordIDs: recordIDs, lossless: makeLossless, runner: runner,
                     what: "\(recordIDs.count) selected record(s)")
    }

    private func startPrepare(count: Int, recordIDs: [UUID]?, lossless: Bool,
                              runner: any AngelJobRunner, what: String) -> ArchiveAngelJob? {
        note("Archive Angel: Prepare \(what), lossless \(lossless ? "on" : "off") — START")
        guard let model else {
            note("Archive Angel: Prepare \(what) — not started: the catalog went away")
            return nil
        }
        // Never prepare under rules that are not the ones Rick wrote.
        guard policyIsLoaded else {
            note("Archive Angel: Prepare \(what) — not started: the recommendation rules are still loading; try again in a moment")
            return nil
        }
        let job = runner.startArchiveAngelByUser(count: count, recordIDs: recordIDs, makeLossless: lossless,
                                                 model: model, bufferRoot: environment.bufferRoot,
                                                 policy: policy)
        switch job.state {
        case .failed(let message): note("Archive Angel: Prepare \(what) — refused: \(message)")
        default: note("Archive Angel: Prepare \(what) — started “\(job.title)” (\(job.state.isActive ? "running" : "finished"))")
        }
        return job
    }

    // MARK: Review — the prepared batches (moved from ArchiveView, S2)

    /// Re-read the buffer: settle a promote a quit left `.promoting`, settle
    /// batches a quit or stop left `preparing`, list ready + unreadable
    /// batches and the hygiene report (folder sizes are disk walks — off
    /// the main actor), retire the companions the settle reclaimed, follow
    /// catalog renames, publish. An older scan that finishes late never
    /// overwrites a newer one.
    func refreshBatches(reason: String) {
        guard let model else { return }
        let root = environment.bufferRoot
        facadeLog.info("refreshBatches START (\(reason, privacy: .public))")
        // A promote a quit left `.promoting` is settled against the catalog
        // first (audit #3), so its batch is listed again or finished.
        ArchiveAngelPromoter.settleStrandedPromotions(bufferRoot: root, model: model)
        refreshGeneration += 1
        let generation = refreshGeneration
        Task { [weak self] in
            let (readyPlans, unreadable, settled, hygiene) = await Task.detached(priority: .utility) {
                // GH #177: a batch left `preparing` by a quit or a stop is
                // settled here (ready rows kept → listed; none → removed).
                let settled = ArchiveAngelPlanStore.settleInterruptedBatches(bufferRoot: root)
                let scan = ArchiveAngelPlanStore.scanBatches(bufferRoot: root)
                // Folder sizes are disk walks — here, never in body.
                var hygiene = ArchiveAngelBufferHygiene.report(
                    plans: scan.plans,
                    bytesOf: { ArchiveAngelPlanStore.folderBytes($0.batchDir, fm: .default) },
                    modifiedAt: ArchiveAngelBufferHygiene.planModifiedAt,
                    diskFree: ArchiveAngelBufferHygiene.diskFree(bufferRoot: root))
                hygiene.generation = generation
                // A "ready" batch with no ready rows has nothing to review
                // (Rick 2026-09-22: "Archive Angel has 0 videos ready" in
                // orange) — it is not offered.
                return (scan.plans.filter { $0.status == .ready && $0.readyCount > 0 },
                        scan.unreadable, settled, hygiene)
            }.value
            var ready = readyPlans
            await MainActor.run {
                guard let self, let model = self.model else { return }
                // The settle reclaimed the unfinished rows' files; their
                // catalogued companions are retired here (codex #1572) —
                // after the settle's removals, reconciled against the disk.
                model.forgetArchiveAngelCompanions(settled: settled)
                // An older scan that finished late must not overwrite a
                // newer one (#9): its side effects above are idempotent,
                // its picture of the buffer is stale.
                guard hygiene.isNewer(than: self.batches.hygiene) else {
                    facadeLog.info("refreshBatches — generation \(generation) superseded, not published")
                    return
                }
                // Rows follow catalog renames (Rick 2026-09-10) — the row
                // and the sheet show the record's current name.
                for i in ready.indices {
                    let lines = ArchiveAngelPromoter.followRenames(plan: &ready[i], model: model)
                    if !lines.isEmpty {
                        lines.forEach { model.log($0) }
                        ArchiveAngelPlanStore.saveLogged(ready[i], context: "following a catalog rename")
                    }
                }
                self.batches = Batches(ready: ready, unreadable: unreadable, hygiene: hygiene)
                // The same buffer, as the Delete planner's hold reads it.
                Task { await self.refreshRecordIDsInBatchesOnDisk() }
                // Prepared / promoted rows move between classes: recount.
                self.rebuildRecommendations()
                facadeLog.info("refreshBatches done — \(ready.count) ready batch(es), \(unreadable.count) unreadable, \(hygiene.batches.count) in the buffer (generation \(generation)); \(self.recommendations.headline, privacy: .public)")
            }
        }
    }

    /// The start sheet's banner: un-hide anything put off with Later so
    /// the whole buffer picture is on screen again.
    func revealHygiene() {
        facadeLog.info("revealHygiene START — \(ArchiveAngelHygieneSession.shared.laterBatchIDs.count) batch(es) put off")
        ArchiveAngelHygieneSession.shared.laterBatchIDs.removeAll()
        facadeLog.info("revealHygiene done")
    }

    /// Finished Angel jobs among `jobs` — a change means a batch just
    /// became ready (the Archive tab refreshes on it).
    static func finishedJobCount(_ jobs: [any MediaFileOperationJob]) -> Int {
        jobs.filter { $0.kind == .archiveAngel && !$0.state.isActive }.count
    }

    // MARK: Shared pure helpers other app code uses (the three funcs are nonisolated — callable anywhere)

    /// The ledger kinds that are attention events.
    static var attentionKinds: Set<MediaLedgerEvent.Kind> { ArchiveAngelAttentionStore.attentionKinds }

    /// Lines of `notes` a PERSON could have written (machine text filtered).
    nonisolated static func hasHumanNote(_ notes: String) -> Bool { ArchiveAngelCandidate.hasHumanNote(notes) }

    /// An event family's stem: derivative and share-out tokens stripped, case-folded.
    nonisolated static func familyBaseStem(_ stem: String) -> String { ArchiveAngelFamily.baseStem(stem) }

    /// The stem an export was made from ("x_balanced" → "x"), or nil for an original.
    nonisolated static func derivativeBaseStem(_ stem: String) -> String? { ArchiveAngelNaming.derivativeBaseStem(stem) }

    // MARK: Logging

    /// A user-visible line: unified log + console + videoscan.log.
    private func note(_ line: String) {
        facadeLog.info("\(line, privacy: .public)")
        catalog?.angelLog(line)
    }
}
