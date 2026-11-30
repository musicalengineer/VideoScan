// AnalyzePanelView.swift
// The Analyze panel — a quiet control panel for the knowledge kinds
// (Rick 2026-10-02, design §5.5: "Time Machine's pane, one row per
// cycler"). Replaces the content of the ⇧⌘O window and the Catalog
// toolbar's "Analyze Catalog" button target. PHASE A TRIAL: rewires the
// existing engines into this shape; nothing underneath is refactored.
//
// CATALOG STATUS (Rick 2026-10-16,
// docs/archive/design/catalog_status_freshness_2026_10_16.md §2): the summary band sits at the TOP (CatalogStatusBand
// — one colour, one headline, one button per item, "Update everything
// stale"); the three integrity rows (File Presence, Full Hashes, Sound
// Prints) come first; every row carries a FRESHNESS column (colour dot +
// the policy's words) beside its coverage text.
//
// One row per cycler, in registry order:
//   name · STATE chip (Current / Cycling — N to go / Paused / Waiting for
//   drive / Manual / Auto) · COVERAGE "x of y eligible · z%" with a small
//   "n offline · m not applicable" · FRESHNESS "● 660 files without a full
//   hash" · Pause/Resume (enabled only where the engine supports it) · Run
//   now · schedule menu (stored; label-only in Phase A) · an optional
//   disclosure with the per-volume breakdown.
//
// OBSERVATION (the 2026-07-14 render-loop lesson): the panel observes
// FOUR equality-gated snapshot objects — the model's AnalyzeCoverageSnapshot
// and CatalogFreshnessSnapshot (recomputed off-main on catalog mutation),
// the orchestrator's DossierDashboardSnapshot (≤2 Hz) and the update
// queue — and samples the handful of engine flags (isAnalyzingDuplicates,
// isCorrelating, …, the footage job, the three integrity jobs) on a 1 s
// tick into ONE Equatable @State value, written only when it changed.
// `model`, `orchestrator` and `center` are plain references: reads and
// action calls only. NO O(records) work in this body — every number is
// read from the cached reports (AnalyzePanelSensorTests pins it).
//
// (For Rick: `@ObservedObject` ≈ subscribing to an object's change signal;
// a plain `let model` ≈ holding a pointer without subscribing.)

import SwiftUI
import Combine
import VideoScanCore

struct AnalyzePanelView: View {

    let model: VideoScanModel
    let orchestrator: CaptionOrchestrator
    let center: MediaFileOperationsCenter

    @ObservedObject private var coverage: AnalyzeCoverageSnapshot
    @ObservedObject private var freshness: CatalogFreshnessSnapshot
    @ObservedObject private var dossier: DossierDashboardSnapshot
    @ObservedObject private var queue: CatalogStatusUpdateQueue

    @Environment(\.openWindow) private var openWindow
    @AppStorage(CaptionOrchestrator.autoResumePrefsKey) private var autoResume: Bool = false

    @State private var live = AnalyzeLiveSample()
    @State private var expanded: Set<AnalyzeCycler> = []
    @State private var showClearRecorrelateConfirm = false
    /// Results… (Rick 2026-11-04): what the background analyzers produced.
    @State private var showResults = false
    /// Bumped after a schedule-menu write so the sampled schedules refresh
    /// on the same frame instead of the next tick.
    @State private var scheduleRevision = 0

    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(model: VideoScanModel, orchestrator: CaptionOrchestrator, center: MediaFileOperationsCenter) {
        self.model = model
        self.orchestrator = orchestrator
        self.center = center
        // Property-wrapper backing init (`_coverage` ≈ the wrapper struct
        // itself, not the wrapped value).
        self._coverage = ObservedObject(wrappedValue: model.analyzeCoverageSnapshot)
        self._freshness = ObservedObject(wrappedValue: model.catalogFreshness)
        self._dossier = ObservedObject(wrappedValue: orchestrator.dashboardSnapshot)
        self._queue = ObservedObject(wrappedValue: model.catalogStatusUpdateQueue)
    }

    private var runner: AnalyzeRunner {
        AnalyzeRunner(model: model, orchestrator: orchestrator, center: center)
    }

    // MARK: Body

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                header
                statusBand
                VStack(spacing: 8) {
                    ForEach(AnalyzeCycler.allCases) { cycler in
                        row(cycler)
                    }
                }
                scopeAndResume
                footnote
            }
            .padding(20)
        }
        .frame(minWidth: 940, minHeight: 720)
        .accessibilityIdentifier("analyze.panel")
        .onAppear { sampleLive() }
        .onReceive(tick) { _ in sampleLive() }
        .onChange(of: scheduleRevision) { _, _ in sampleLive() }
        .sheet(isPresented: $showResults) {
            AnalysisResultsSheet(store: AnalysisResultsStore.production(model: model))
        }
        .alert("Clear & Re-correlate All", isPresented: $showClearRecorrelateConfirm) {
            Button("Clear All Pairs & Re-correlate", role: .destructive) {
                runner.clearAndRecorrelateAll(source: "panel")
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This wipes EVERY A/V pairing — including pairs you made by hand — and re-derives them all from file evidence.\n\nNormal \"Run now\" already handles new files and never touches existing pairs. Only use this if the pairings themselves are wrong.")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(AnalyzeWindowOpener.windowTitle)
                    .font(.title.weight(.semibold))
                // The 11/01 "what and how long" rule: Catalog ▸ Content
                // Analysis…'s brief is this window's first lines.
                CatalogActionBriefHeader(brief: .contentAnalysis)
            }
            Spacer()
            // Realtime… (Rick 2026-11-05): watch captions + transcripts, the
            // machine and VideoScan Background as they work — one door.
            Button("Realtime…") {
                RealtimeContentAnalysisWindowController.shared.show(model: model, orchestrator: orchestrator, center: center, source: "panel")
            }
            .help("Watch content analysis as it happens: the files in the pipeline, CPU/GPU/memory/disk, what each file produced, and VideoScan Background's own numbers")
            .accessibilityIdentifier("analyze.realtime")
            Button("Results…") { showResults = true }
                .help("What VideoScan Background's analyzers produced: eras found, none, given up, still to do (read-only)")
                .accessibilityIdentifier("analyze.results")
            // Observations… (Rick 2026-11-06): what the machine observed across
            // the catalog, in three tiers, searchable — one door, read-only.
            Button("Observations…") {
                ObservationsWindowController.shared.show(model: model, scope: .everything, source: "panel")
            }
            .help("What the analyzers observed across the catalog — technical readings, eras, scenes, speech, on-screen text, people — searchable, read-only")
            .accessibilityIdentifier("analyze.observations")
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(coverage.report.activeRecords.formatted()) files in the catalog")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if coverage.report.computedAt.timeIntervalSince1970 > 0 {
                    Text("counts as of \(MediaDistributionFormat.timeString(coverage.report.computedAt))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Catalog Status band (§2.1)

    private var statusBand: some View {
        CatalogStatusBand(
            state: freshness.state,
            queue: queue,
            runningJob: { cycler in runner.activeIntegrityJob(for: cycler) },
            onRunNow: { cycler in runner.runNow(cycler, source: "status band") },
            onUpdateAll: {
                queue.enqueue(freshness.state.staleCyclers, runner: runner, source: "status band")
            },
            onSeeDetails: { job in
                center.revealJobID = job.id
                openWindow(id: MediaFileOperationsWindowOpener.sceneID)
            })
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ cycler: AnalyzeCycler) -> some View {
        let facts = rowFacts(cycler)
        AnalyzeCyclerRow(
            facts: facts,
            isExpanded: expanded.contains(cycler),
            onToggleExpanded: {
                if expanded.contains(cycler) { expanded.remove(cycler) } else { expanded.insert(cycler) }
            },
            onRunNow: { volume in runner.runNow(cycler, volume: volume, source: "panel") },
            onPause: { runner.pause(cycler); sampleLive() },
            onResume: { runner.resume(cycler); sampleLive() },
            onStop: { runner.stop(cycler); sampleLive() },
            onSetSchedule: { s in
                UserDefaults.standard.set(s.rawValue, forKey: cycler.scheduleKey)
                model.log("Analyze: \(cycler.title) — schedule set to \(s.title) (label only for now)")
                scheduleRevision &+= 1
            },
            onFindPairsAcrossVolumes: { runner.findPairsAcrossVolumes(source: "panel") },
            onClearAndRecorrelate: { showClearRecorrelateConfirm = true }
        )
        .equatable()
    }

    /// Everything a row renders, as values — derived from the snapshots
    /// and the sampled flags, never from `records`.
    private func rowFacts(_ cycler: AnalyzeCycler) -> AnalyzeRowFacts {
        let report = coverage.report
        let counts = rowCounts(cycler)
        let known = report.coverageKnown(cycler) || cycler == .filePresence
        let schedule = live.schedules[cycler] ?? cycler.defaultSchedule
        let liveRule = liveRule(for: cycler)

        let remaining: Int
        let offline: Int
        if cycler == .correlate {
            remaining = report.correlate.unpaired
            offline = report.correlate.offlineCandidates
        } else {
            remaining = counts.remaining
            offline = counts.offline > 0 && counts.remaining == 0 ? counts.offline : 0
        }
        let state = AnalyzeRowStateRule.state(for: cycler, live: liveRule, remaining: remaining,
                                              offlineRemaining: offline, coverageKnown: known,
                                              schedule: schedule)

        let words = Self.coverageWords(for: cycler, counts: counts, report: report)
        let verdict = freshness.state.verdict(cycler)

        return AnalyzeRowFacts(cycler: cycler, state: state, coverageLine: words.line, sideLine: words.side,
                               note: words.note, schedule: schedule, isPaused: liveRule.isPaused,
                               isRunning: liveRule.isRunning, volumes: volumeLines(cycler),
                               freshnessColour: verdict?.colour, freshnessWords: verdict?.words ?? "",
                               sentence: AnalyzerRunWords.sentence(cycler) ?? "",
                               howLong: Self.howLongWords(cycler, remaining: counts.remaining,
                                                          rate: live.rates[cycler], isRunning: liveRule.isRunning))
    }

    /// The three analyzers that left the Catalog menu (Rick 2026-11-01) say
    /// how long a run would take; while one runs its progress line (the
    /// MFO job's own words) already says it, so this stays quiet.
    static func howLongWords(_ cycler: AnalyzeCycler, remaining: Int, rate: AnalyzerRunRate?, isRunning: Bool) -> String {
        guard AnalyzerRunRates.analyzers.contains(cycler), !isRunning else { return "" }
        return AnalyzerRunWords.howLong(remaining: remaining, rate: rate)
    }

    /// The counts a row renders. File Presence has no per-record stamp:
    /// its "covered" is the last audit's checked count, carried by the
    /// freshness row; everything else reads the coverage report.
    private func rowCounts(_ cycler: AnalyzeCycler) -> AnalyzeCoverageCounts {
        var counts = coverage.report.counts(cycler)
        if cycler == .filePresence, let row = freshness.state.row(cycler) {
            counts.covered = row.covered
        }
        return counts
    }

    /// The per-volume disclosure lines for cyclers with a volume scope.
    private func volumeLines(_ cycler: AnalyzeCycler) -> [AnalyzeRowFacts.VolumeLine] {
        let report = coverage.report
        guard cycler.hasVolumeScope, let perVolume = report.byVolume[cycler] else { return [] }
        var volumes: [AnalyzeRowFacts.VolumeLine] = live.volumes.compactMap { v in
            guard let k = perVolume[v.root] else { return nil }
            var text = cycler == .footage ? "\(k.secondary.formatted()) grouped" : k.line
            if !k.sideLine.isEmpty { text += " · \(k.sideLine)" }
            if cycler.isDossierStage {
                if dossier.state.isVolumeAnalyzing(v.root) { text += " · analyzing" }
                else if let q = dossier.state.queuePosition(of: v.root) { text += " · in line (#\(q))" }
                else if dossier.state.parkedVolumePrefixes.contains(v.root) { text += " · waiting for drive" }
            }
            return .init(root: v.root, label: v.label, text: text, isReachable: v.isReachable)
        }
        if let other = perVolume[AnalyzeCoverageCalculator.otherRoot], other.eligible + other.offline > 0 {
            volumes.append(.init(root: AnalyzeCoverageCalculator.otherRoot, label: "Other locations",
                                 text: other.line, isReachable: false))
        }
        return volumes
    }

    /// The coverage line, its small side note and the honesty note per
    /// cycler — words only, from the cached counts.
    static func coverageWords(for cycler: AnalyzeCycler, counts: AnalyzeCoverageCounts,
                              report: AnalyzeCoverageReport, now: Date = Date()) -> (line: String, side: String, note: String) {
        if cycler.isIntegrity { return integrityCoverageWords(for: cycler, counts: counts) }
        switch cycler {
        case .correlate:
            let offline = report.correlate.offlineCandidates
            return (report.correlate.line, offline > 0 ? "\(offline.formatted()) candidates offline" : "", "")
        case .footage:
            var s = "\(counts.secondary.formatted()) files grouped"
            if let d = counts.newestStamp { s += " · last run \(AnalyzeRowStateRule.relative(d, now: now))" }
            return (s, counts.sideLine,
                    "coverage: unknown — only files in a group carry a record of the check; a file in no group is a complete answer with no mark")
        case .ocr:
            return (counts.line, counts.sideLine,
                    "\(counts.secondary.formatted()) with text found · OCR keeps no record of its own — the analysis pass's record stands in")
        case .embeddedDates:
            return (counts.line, counts.sideLine, "a file whose camera wrote no date can never be covered — nothing records that check yet")
        case .dateInference:
            return (counts.line,
                    counts.notApplicable > 0 ? "\(counts.notApplicable.formatted()) have a date you set" : "",
                    "over files with no date of yours; some may never get one")
        case .issues:
            // The answers are kept per content (issue_runs); the count of files still due is the pass's
            // own, made when it starts — this row does not guess one.
            return ("each file's answer is in the Catalog's Issues column", "",
                    "kept per content, not per row: copies share one answer \u{00B7} everything it says is preliminary")
        default:
            return (counts.line, counts.sideLine, "")
        }
    }

    /// The integrity kinds' words: two of them keep a stamp per file (Full
    /// Hashes, Sound Prints); two keep ONE run record beside the catalog and
    /// no stamp per row (File Presence → catalog-audit.json, Integrity →
    /// integrity-latest.json), so their line is "N checked by the last run".
    static func integrityCoverageWords(for cycler: AnalyzeCycler,
                                       counts: AnalyzeCoverageCounts) -> (line: String, side: String, note: String) {
        switch cycler {
        case .filePresence:
            let line = counts.eligible > 0
                ? "\(counts.covered.formatted()) of \(counts.eligible.formatted()) checked by the last audit"
                : "nothing eligible"
            return (line, counts.sideLine, "one stat per file on a connected drive; the run's own record is catalog-audit.json, not a stamp per row")
        case .fullHashes:
            return (counts.line, counts.sideLine, "a whole-file SHA-256 only — the sampled hash a scan leaves does not count")
        case .soundPrints:
            return (counts.line, counts.sideLine, "a stamp per file, fingerprint or \"no sound\"; the landmarks live in the sidecar")
        case .integrity:
            let line = counts.eligible > 0 ? "\(counts.eligible.formatted()) rows checked by the last Validate Catalog run" : "nothing eligible"
            return (line, counts.sideLine, "the run's own record is integrity-latest.json beside the catalog, not a stamp per row")
        default:
            return (counts.line, counts.sideLine, "")
        }
    }

    /// The engine facts for the state rule, per cycler.
    private func liveRule(for cycler: AnalyzeCycler) -> AnalyzeRowStateRule.Live {
        var l = AnalyzeRowStateRule.Live()
        switch cycler {
        case .filePresence, .fullHashes, .soundPrints, .integrity, .issues:
            if let job = live.integrity[cycler] {
                l.isRunning = true
                l.isPaused = job.isPaused
                l.progressText = job.subtitle
            }
        case .duplicates:
            l.isRunning = live.isAnalyzingDuplicates
            l.progressText = live.isAnalyzingDuplicates ? live.duplicateStatus : ""
        case .footage:
            l.isRunning = live.footageActive
            l.isPaused = live.footagePaused
            l.progressText = live.footageActive ? live.footageSubtitle : ""
            l.lastAutoRunAt = live.footageLastAutoRunAt
        case .sceneCaptions, .ocr, .transcribe:
            l = dossierLiveRule()
        case .correlate:
            l.isRunning = live.isCorrelating
            l.progressText = live.isCorrelating ? live.correlateStatus : ""
        case .fileSignatures:
            l.isRunning = live.isComputingSignatures
        case .embeddedDates:
            l.isRunning = live.isRefreshingEmbeddedDates
        case .dateInference:
            break   // runs synchronously on the main actor; never "running" between frames
        }
        return l
    }

    /// The three dossier stages share one engine and one queue.
    private func dossierLiveRule() -> AnalyzeRowStateRule.Live {
        var l = AnalyzeRowStateRule.Live()
        let d = dossier.state
        l.isRunning = d.statusIsActive
        l.isPaused = d.paused || (d.queuePaused && !d.queuedVolumePrefixes.isEmpty)
        l.queueWaitingFromLastSession = d.queuePaused && !d.queuedVolumePrefixes.isEmpty && !d.statusIsActive
        l.parkedVolumes = d.parkedVolumePrefixes.count
        if d.statusIsActive {
            var parts: [String] = []
            if let v = d.currentVolumePrefix { parts.append(VolumeReachability.displayLabel(forPath: v)) }
            if live.dossierTotal > 0 { parts.append("\(live.dossierIndex.formatted()) of \(live.dossierTotal.formatted()) this pass") }
            if !d.queuedVolumePrefixes.isEmpty { parts.append("\(d.queuedVolumePrefixes.count) in line") }
            l.progressText = parts.joined(separator: " · ")
        }
        return l
    }

    // MARK: Scope + Resume (kept from the legacy dashboard, same bindings)

    private var scopeAndResume: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Toggle("Include music and other audio-only files", isOn: includeAudioBinding)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13))
                        .help("Off (recommended): Scene Captions, OCR and Transcribe focus on files with video. On: audio-only files (music, voice recordings) are transcribed too. Either way, nothing is tagged or removed — set-aside files just wait.")
                        .accessibilityIdentifier("analyze.scope.includeAudio")
                    Spacer()
                    Text("Photos and camera raw files are never analyzed here.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Toggle("Resume Scene Captions, OCR and Transcribe on launch", isOn: $autoResume)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13))
                    .help("When on, volumes still in line from the last session start again by themselves a moment after launch. Off: they wait in line until you press Resume.")
                    .accessibilityIdentifier("analyze.resumeOnLaunch")
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 4)
        } label: {
            Text("Analysis Scope").font(.title3.weight(.semibold))
        }
    }

    /// Two-way binding onto the orchestrator's scope — the ONE mutation
    /// point (updateAnalysisScope does the explicit save); the get side
    /// reads the SNAPSHOT and the set side republishes it synchronously so
    /// the checkbox never visually snaps back.
    private var includeAudioBinding: Binding<Bool> {
        Binding(
            get: { dossier.state.analysisScope.includeAudioOnly },
            set: { on in
                var scope = dossier.state.analysisScope
                scope.includeAudioOnly = on
                orchestrator.updateAnalysisScope(scope)
                orchestrator.publishDashboardSnapshotNow()
                model.analyzeCoverageScope = scope
            }
        )
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Trial: these rows drive the engines as they are today. File Presence, Full Hashes, Sound Prints and Find Similar Footage run as Media File Operations (the band above mirrors their row); the schedule choice is remembered but not yet acted on. The old dashboard is under Window ▸ Analyze Dashboard (legacy).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Live sampling (1 s tick; writes only on change)

    private func sampleLive() {
        var s = AnalyzeLiveSample()
        s.isAnalyzingDuplicates = model.isAnalyzingDuplicates
        s.duplicateStatus = model.duplicateStatus
        s.isCorrelating = model.isCorrelating
        s.correlateStatus = model.correlateStatus
        s.isComputingSignatures = model.isComputingSignatures
        s.isRefreshingEmbeddedDates = model.isRefreshingEmbeddedDates
        if let job = runner.activeFootageJob() {
            s.footageActive = true
            s.footagePaused = job.isPaused
            s.footageSubtitle = job.subtitle
        }
        // The three integrity jobs: the same objects the MFO rows show.
        for c in AnalyzeCycler.jobBacked {
            if let job = runner.activeIntegrityJob(for: c) {
                s.integrity[c] = .init(isPaused: job.isPaused, subtitle: job.subtitle)
            }
        }
        s.footageLastAutoRunAt = model.archiveAngel.lastFootageAutoRunAt
        s.dossierIndex = orchestrator.liveCurrentIndex
        s.dossierTotal = orchestrator.liveTotal
        for c in AnalyzeCycler.allCases { s.schedules[c] = AnalyzeSchedule.stored(for: c) }
        // Three small defaults keys: the analyzers' last measured pace.
        s.rates = AnalyzerRunRates.readAll()
        // O(targets), not O(records): the per-volume disclosure's rows.
        s.volumes = CatalogScanTarget.excludingScratch(model.scanTargets)
            .filter { !$0.isRetired && !$0.searchPath.isEmpty }
            .map { .init(root: VolumeDashboardCalculator.normalizedRoot($0.searchPath),
                         label: VolumeReachability.displayLabel(forPath: $0.searchPath),
                         isReachable: $0.isReachable) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        if s != live { live = s }
        // Keep the coverage math's scope in step with the orchestrator's.
        let scope = dossier.state.analysisScope
        if model.analyzeCoverageScope != scope { model.analyzeCoverageScope = scope }
    }
}

// MARK: - Sampled engine state (Equatable; written once per change)

struct AnalyzeLiveSample: Equatable {
    struct Volume: Equatable { var root: String; var label: String; var isReachable: Bool }
    /// One integrity job's sampled facts (the job itself is observed by the band's mirror).
    struct IntegrityJob: Equatable { var isPaused: Bool; var subtitle: String }
    var isAnalyzingDuplicates = false
    var duplicateStatus = ""
    var isCorrelating = false
    var correlateStatus = ""
    var isComputingSignatures = false
    var isRefreshingEmbeddedDates = false
    var footageActive = false
    var footagePaused = false
    var footageSubtitle = ""
    var footageLastAutoRunAt: Date?
    var integrity: [AnalyzeCycler: IntegrityJob] = [:]
    var dossierIndex = 0
    var dossierTotal = 0
    var schedules: [AnalyzeCycler: AnalyzeSchedule] = [:]
    var volumes: [Volume] = []
    /// The last run's pace of the three analyzers (AnalyzerRunRates).
    var rates: [AnalyzeCycler: AnalyzerRunRate] = [:]
}

// MARK: - One row's values

struct AnalyzeRowFacts: Equatable {
    struct VolumeLine: Equatable, Identifiable {
        var root: String
        var label: String
        var text: String
        var isReachable: Bool
        var id: String { root }
    }
    var cycler: AnalyzeCycler
    var state: AnalyzeRowState
    var coverageLine: String
    var sideLine: String
    var note: String
    var schedule: AnalyzeSchedule
    var isPaused: Bool
    var isRunning: Bool
    var volumes: [VolumeLine]
    /// The freshness column (Catalog Status §2): nil until judged.
    var freshnessColour: FreshnessColour?
    var freshnessWords: String
    /// What it does in one sentence (the three analyzers that left the
    /// Catalog menu, 11/01); "" = the row has none.
    var sentence: String = ""
    /// "How long: …" from the last run's pace and the count left; "" = none.
    var howLong: String = ""
}

// MARK: - Row view (value-only; Equatable so an unchanged row is skipped)

struct AnalyzeCyclerRow: View, Equatable {

    static func == (a: AnalyzeCyclerRow, b: AnalyzeCyclerRow) -> Bool {
        a.facts == b.facts && a.isExpanded == b.isExpanded
    }

    let facts: AnalyzeRowFacts
    let isExpanded: Bool
    let onToggleExpanded: () -> Void
    /// nil = all reachable; a root = that volume only.
    let onRunNow: (String?) -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void
    let onSetSchedule: (AnalyzeSchedule) -> Void
    let onFindPairsAcrossVolumes: () -> Void
    let onClearAndRecorrelate: () -> Void

    private var cycler: AnalyzeCycler { facts.cycler }
    private var hasDisclosure: Bool { !facts.volumes.isEmpty || cycler == .correlate }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                if hasDisclosure {
                    Button(action: onToggleExpanded) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 14)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("analyze.row.\(cycler.rawValue).disclose")
                } else {
                    Color.clear.frame(width: 14)
                }
                // The icon sits in a tinted tile in its family's colour — the
                // same darkened hues as the Media File Operations verb chips,
                // so the two windows read as one family (Rick 2026-10-03).
                Image(systemName: cycler.systemImage)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(cycler.familyTint)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(cycler.familyTint.opacity(0.16)))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(cycler.title)
                            .font(.system(size: 16, weight: .semibold))
                        stateChip
                        if !facts.state.detail.isEmpty {
                            Text(facts.state.detail)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(facts.coverageLine)
                            .font(.system(size: 13, design: .monospaced))
                            .monospacedDigit()
                            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).coverage")
                        if !facts.sideLine.isEmpty {
                            Text(facts.sideLine)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        freshnessColumn
                    }
                    if !facts.sentence.isEmpty {
                        Text(facts.sentence)
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).sentence")
                    }
                    if !facts.howLong.isEmpty {
                        Text(facts.howLong)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).howLong")
                    }
                    if !facts.note.isEmpty {
                        Text(facts.note)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .help(cycler.help)

                Spacer(minLength: 8)

                controls
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            // A gentle wash of the family colour, with a thin edge so the
            // row holds together in both light and dark appearance.
            .background(RoundedRectangle(cornerRadius: 10).fill(cycler.familyTint.opacity(0.075)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(cycler.familyTint.opacity(0.18), lineWidth: 1))
            .accessibilityIdentifier("analyze.row.\(cycler.rawValue)")

            if isExpanded { disclosure.padding(.leading, 72) }
        }
    }

    /// Freshness (Catalog Status §2): the policy's colour dot + words,
    /// beside the coverage text — the same verdict the band summarizes.
    @ViewBuilder
    private var freshnessColumn: some View {
        if let colour = facts.freshnessColour {
            HStack(spacing: 5) {
                Circle().fill(colour.tint).frame(width: 8, height: 8)
                Text(facts.freshnessWords)
                    .font(.system(size: 12))
                    .foregroundStyle(colour == .green || colour == .grey ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 4)
            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).freshness")
        }
    }

    private var stateChip: some View {
        Text(facts.state.chipText)
            .font(.system(size: 12, weight: .bold))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(chipColor.opacity(0.15), in: Capsule())
            .foregroundStyle(chipColor)
            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).state")
    }

    private var chipColor: Color {
        switch facts.state {
        case .current: return .green
        case .cycling: return .blue
        case .paused: return .orange
        case .waitingForDrive: return .orange
        case .manual: return .secondary
        case .auto: return .teal
        case .off: return .gray
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if facts.isRunning || facts.isPaused {
                if facts.isPaused {
                    Button("Resume", action: onResume)
                        .accessibilityIdentifier("analyze.row.\(cycler.rawValue).resume")
                } else {
                    Button("Pause", action: onPause)
                        .disabled(!cycler.isPausable)
                        .help(cycler.isPausable ? "Pause after the current file." : AnalyzeCycler.notPausableHelp)
                        .accessibilityIdentifier("analyze.row.\(cycler.rawValue).pause")
                }
                if cycler.isPausable {
                    Button(action: onStop) { Image(systemName: "stop.fill") }
                        .help("Stop this pass. Results already recorded are kept.")
                        .accessibilityIdentifier("analyze.row.\(cycler.rawValue).stop")
                }
            } else {
                Button("Pause") { }
                    .disabled(true)
                    .help(cycler.isPausable ? "Nothing is running." : AnalyzeCycler.notPausableHelp)
                    .accessibilityIdentifier("analyze.row.\(cycler.rawValue).pause")
            }
            Button("Run now") { onRunNow(nil) }
                .disabled(facts.isRunning)
                .help(facts.isRunning ? "Already running." : "Bring every reachable file up to date for this one now.")
                .accessibilityIdentifier("analyze.row.\(cycler.rawValue).runNow")
            Picker("", selection: Binding(get: { facts.schedule }, set: { onSetSchedule($0) })) {
                ForEach(AnalyzeSchedule.allCases) { s in
                    Text(s.title).tag(s)
                }
            }
            .labelsHidden()
            .frame(width: 124)
            .help(AnalyzeSchedule.phaseAHelp)
            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).schedule")
        }
        .controlSize(.large)
    }

    @ViewBuilder
    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 4) {
            if cycler == .correlate {
                HStack(spacing: 10) {
                    Button("Find A/V Pairs Across Volumes", action: onFindPairsAcrossVolumes)
                        .help("Match Avid MXF video and audio by their material id even when the halves sit on different drives.")
                        .accessibilityIdentifier("analyze.correlate.findPairsAcrossVolumes")
                    Button("Clear & Re-correlate All…", role: .destructive, action: onClearAndRecorrelate)
                        .help("The only from-scratch redo: wipes EVERY pairing, including ones you made by hand, and asks first.")
                        .accessibilityIdentifier("analyze.correlate.clearAndRecorrelate")
                }
                .controlSize(.regular)
            }
            ForEach(facts.volumes) { v in
                HStack(spacing: 10) {
                    Image(systemName: v.isReachable ? "externaldrive.fill" : "externaldrive.badge.xmark")
                        .font(.system(size: 13))
                        .foregroundStyle(v.isReachable ? Color.secondary : Color.orange)
                        .frame(width: 18)
                    Text(v.label)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 190, alignment: .leading)
                        .lineLimit(1)
                    Text(v.text)
                        .font(.system(size: 13, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if v.root != AnalyzeCoverageCalculator.otherRoot {
                        Button("Run now") { onRunNow(v.root) }
                            .controlSize(.small)
                            .disabled(!v.isReachable || facts.isRunning)
                            .help(!v.isReachable ? "Drive not connected."
                                  : cycler == .duplicates
                                    ? "Re-check this drive's files for duplicates from scratch — their duplicate marks are cleared and redone. (The catalog-wide Run now only checks new files.)"
                                    : "Bring this drive's files up to date for \(cycler.title).")
                            .accessibilityIdentifier("analyze.row.\(cycler.rawValue).volume.runNow")
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Family colours (Rick 2026-10-03)

/// Each row carries the colour of the FAMILY its cycler belongs to — gentle
/// hues taken from the Media File Operations verb chips (the darkened,
/// legible set of 2026-07-31), so the Analyze window and the MFO window
/// read as one family, and the rows fall into bands down the list:
///   catalog integrity     → Audit's slate teal       (File Presence,
///                           Full Hashes, Sound Prints — the AUDIT chip's hue)
///   finding copies        → Compare's cobalt        (Detect Duplicates,
///                           Find Similar Footage)
///   understanding content → Analyze's dark cyan     (Scene Captions, OCR,
///                           Transcribe — the MFO "Analyze" verb's own colour)
///   pairing A/V           → Combine's forest green  (Correlate A/V — its
///                           pairs are what Combine joins)
///   facts about the file  → Verify's dark goldenrod (File Signatures,
///                           Embedded Dates, Inferred Dates)
/// View-layer only: the registry (AnalyzeCyclers.swift) stays colour-free.
extension AnalyzeCycler {
    var familyTint: Color {
        switch self {
        case .filePresence, .fullHashes, .soundPrints, .integrity:
            return Color(red: 0.20, green: 0.50, blue: 0.55)
        case .duplicates, .footage:
            return Color(red: 0.08, green: 0.32, blue: 0.72)
        case .correlate:
            return Color(red: 0.10, green: 0.45, blue: 0.16)
        case .sceneCaptions, .ocr, .transcribe:
            return Color(red: 0.00, green: 0.42, blue: 0.58)
        case .fileSignatures, .embeddedDates, .dateInference:
            return Color(red: 0.72, green: 0.53, blue: 0.04)
        case .issues:
            // Check for Issues' own chip (MediaFileOperationKind.checkIssues), lightened to a row tint.
            return Color(red: 0.55, green: 0.12, blue: 0.12)
        }
    }
}
