import Foundation
import SwiftUI
import Combine

/// Separate ObservableObject for high-frequency dashboard and console updates.
/// Isolating these from VideoScanModel prevents the main Table view from
/// re-rendering on every console line or dashboard counter change.
@MainActor
final class DashboardState: ObservableObject {

    /// - Parameter logDirectory: where `catalog.log` lives. Nil (the
    ///   default, and every production caller) keeps the routed default —
    ///   ~/Library/Logs/VideoScan in the app, the per-process
    ///   VideoScanTestLogs-<pid> dir under a test host. GH #211: under a
    ///   test host every model shared that ONE file, and any other suite's
    ///   resetForScan() (overwrite-mode start()) truncated it mid-test, so a
    ///   test reading its own log lines back could read a replaced file.
    ///   Such tests inject their own scratch directory here.
    init(logDirectory: URL? = nil) {
        catalogLog = PersistentLog(name: "catalog", directory: logDirectory)
        chipName = Self.detectChipName()
        // Skip timer-based polling when running as a test host
        if !TestEnvironment.isUnitTestProcess {  // shared detector, codex #1713
            startSystemMetrics()
        }
        catalogLog.start(append: true)
        // The People uuid migration can run before catalog.log is open
        // (PersonFinderModel lists profiles at construction). Its audit
        // lines wait in POIStorage until here.
        for line in POIStorage.drainPendingCatalogLogLines() {
            catalogLog.write(line)
        }
    }

    // MARK: - Chip identity / match flash

    @Published var chipName: String = ""
    @Published var lastMatchFlashAt: Date?

    private static func detectChipName() -> String {
        // Shared with the About window — see ChipInfo.swift.
        ChipInfo.line
    }

    // MARK: - Console

    @Published var consoleLines: [String] = []
    private let maxConsoleLines = 2000
    private var pendingLines: [String] = []
    private var flushScheduled = false
    let catalogLog: PersistentLog

    func log(_ msg: String) {
        log(console: msg, catalogLog: msg)
    }

    /// One event, two lengths: catalog.log gets the whole line (every
    /// filename of a folder change); the console a capped one ("… and 41
    /// more"). Same sink, same order (Catalog folders, 2026-10-19).
    func log(console msg: String, catalogLog fileLine: String) {
        catalogLog.write(fileLine)
        let newLines = msg.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        pendingLines.append(contentsOf: newLines)

        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)  // 0.15 s
            self?.flushConsole()
        }
    }

    private func flushConsole() {
        flushScheduled = false
        guard !pendingLines.isEmpty else { return }
        consoleLines.append(contentsOf: pendingLines)
        pendingLines.removeAll(keepingCapacity: true)
        if consoleLines.count > maxConsoleLines {
            consoleLines.removeFirst(consoleLines.count - maxConsoleLines)
        }
    }

    func clearConsole() {
        consoleLines.removeAll()
        pendingLines.removeAll()
    }

    // MARK: - Scan Progress (used by CompactDashboard / ExpandedDashboard)

    @Published var scanTotal: Int = 0
    @Published var scanCompleted: Int = 0
    var scanStartTime: Date?

    // Counter integrity (2026-07-03 fix — Rick observed "PROBING
    // 18,456/18,450 (99%)" live: completed EXCEEDED discovered). Two rules:
    //
    //  1. GENERATION STAMPS. stopTarget marks a target .stopped immediately,
    //     but its aborted probe pool's in-flight children keep running
    //     (bounded only by the probe timeout). Starting the next scan then
    //     sees no active targets → resetForScan() zeroes both counters →
    //     the OLD scan's straggler completions landed in the NEW scan's
    //     scanCompleted with no matching discovery increment, breaking
    //     completed ≤ discovered for the whole scan (+6 ≈ the in-flight
    //     pool at the moment of the stop). Every probe now carries the
    //     scanGeneration captured at ENQUEUE time — the same turn as its
    //     discovery increment — and stale-generation events are dropped
    //     here at the seam.
    //
    //  2. AUTHORITATIVE INTERNALS. scanDiscoveredInternal /
    //     scanCompletedInternal are updated per event (never batched), so
    //     the invariant completed ≤ discovered holds at EVERY instant; the
    //     @Published pair is flushed from both internals in the SAME flush,
    //     so published values are always mutually consistent even though
    //     they may lag by one throttle window (≤4 Hz / 50-event batching,
    //     item-4 leg-2 of the 2026-07-02 feedback-storm fix).
    //
    // Violations are never clamped away by the UI: the seam counts them,
    // logs them, and (outside test hosts) trips assertionFailure in Debug.
    private(set) var scanGeneration: UInt64 = 0
    private(set) var scanDiscoveredInternal: Int = 0
    private(set) var scanCompletedInternal: Int = 0
    private(set) var scanCounterInvariantViolations: Int = 0
    /// Per-root discovered counts for the CURRENT generation — feeds
    /// volumeProgress[].totalFiles at flush time.
    private var volumeDiscoveredInternal: [String: Int] = [:]

    /// True once every registered volume row has finished its walk — the
    /// denominator (scanTotal) is final and a percentage is meaningful.
    /// While ANY walk is still streaming URLs, discovered grows alongside
    /// completed and a percent would hover at ~99–100% for the entire scan
    /// (the "no way to gauge progress" flaw) — display a running processed
    /// count instead.
    var scanDiscoveryFinal: Bool {
        !volumeProgress.isEmpty && volumeProgress.allSatisfy { !$0.isWalking }
    }

    /// Progress fraction for display: nil while the denominator is still
    /// growing (walk in progress) — the UI must show a count + "finding
    /// files…" indicator instead of a percentage. Deliberately UNCLAMPED:
    /// if the counter invariant ever breaks again, the UI shows >100%
    /// instead of silently masking it.
    var scanDisplayFraction: Double? {
        guard scanDiscoveryFinal, scanTotal > 0 else { return nil }
        return Double(scanCompleted) / Double(scanTotal)
    }

    /// Register (or re-register) a volume row at walk start. Replaces any
    /// stale row for the same root and zeroes its internal discovery count.
    /// Pass `knownTotal` when the denominator is already final (resumed
    /// scans re-verify a fixed checkpoint list — there is no walk).
    func beginVolumeWalk(volumeRoot: String, volumeName: String,
                         generation: UInt64, knownTotal: Int? = nil) {
        guard generation == scanGeneration else { return }
        volumeProgress.removeAll { $0.rootPath == volumeRoot }
        var vp = VolumeProgress(rootPath: volumeRoot, volumeName: volumeName)
        if let knownTotal {
            vp.isWalking = false
            vp.totalFiles = knownTotal
        }
        volumeProgress.append(vp)
        volumeDiscoveredInternal[volumeRoot] = 0
    }

    /// One file discovered. MUST be called strictly BEFORE the file's probe
    /// is enqueued (synchronously, same actor turn) so no completion can
    /// ever precede its discovery increment.
    func recordFileDiscovered(volumeRoot: String, generation: UInt64) {
        guard generation == scanGeneration else { return }
        scanDiscoveredInternal += 1
        volumeDiscoveredInternal[volumeRoot, default: 0] += 1
        pendingVolumeTotalDirty.insert(volumeRoot)
        noteScanProgressEvent()
    }

    /// One probe finished. Stale generations (probes enqueued before the
    /// last resetForScan) are dropped — their discovery increments were
    /// wiped by the reset, so counting them would break the invariant.
    /// The scanner's one door: `tally` is ScanTileTally's rule (not-media,
    /// still-being-written and vanished files are never failures; "ffprobed"
    /// is the engine's execution evidence, never inferred from the cache).
    func recordProbeCompletion(volumeRoot: String, wasCacheHit: Bool,
                               tally: ScanTileTally.Tally, generation: UInt64) {
        guard generation == scanGeneration else { return }
        scanCompletedInternal += 1
        if scanCompletedInternal > scanDiscoveredInternal {
            scanCounterInvariantViolations += 1
            catalogLog.write("⚠️ SCAN COUNTER INVARIANT VIOLATION: completed \(scanCompletedInternal) > discovered \(scanDiscoveredInternal) (generation \(scanGeneration)) — a completion was counted before its discovery increment")
            if !TestEnvironment.isTestHost {
                assertionFailure("scan counter invariant violated: completed \(scanCompletedInternal) > discovered \(scanDiscoveredInternal)")
            }
        }
        pendingCompletedByVolume[volumeRoot, default: 0] += 1
        if wasCacheHit {
            pendingCacheHits += 1
            pendingCacheHitsByVolume[volumeRoot, default: 0] += 1
        } else if tally.ranFFprobe {
            pendingCacheMisses += 1
        }
        if tally.isProbeError {
            pendingErrors += 1
            pendingErrorsByVolume[volumeRoot, default: 0] += 1
        }
        pendingStreamCounts[tally.tileKey, default: 0] += 1
        noteScanProgressEvent()
    }

    /// The walk for `volumeRoot` finished streaming — the denominator is
    /// final. Publishes immediately (once per volume, not high-frequency).
    func markVolumeWalkComplete(volumeRoot: String, totalFiles: Int, generation: UInt64) {
        guard generation == scanGeneration else { return }
        flushScanProgress()
        if let idx = volumeProgress.firstIndex(where: { $0.rootPath == volumeRoot }) {
            volumeProgress[idx].isWalking = false
            volumeProgress[idx].totalFiles = totalFiles
        }
        if scanTotal != scanDiscoveredInternal { scanTotal = scanDiscoveredInternal }
    }

    @Published var scanPhase: ScanPhase = .idle
    @Published var volumeProgress: [VolumeProgress] = []
    @Published var scanCacheHits: Int = 0
    @Published var scanCacheMisses: Int = 0
    @Published var scanErrors: Int = 0
    @Published var liveStreamCounts: [String: Int] = [:]
    @Published var throughputSamples: [ThroughputSample] = []

    /// Live "what is the scanner touching right now" — fed from VideoScanModel
    /// at the probe site so the Realtime Catalog Scan window can paint a
    /// running ticker of activity. Kept short on purpose.
    @Published var scanCurrentFile: String = ""
    @Published var scanCurrentVolume: String = ""
    @Published var scanRecentFiles: [String] = []
    private let maxRecentFiles = 14

    // Scan-progress batching (2026-07-02 feedback-storm fix): recordScanFile
    // used to hit three @Published setters PER SCANNED FILE. During the
    // 14.5h RicksBackups crawl every probe poked objectWillChange, every
    // poke invalidated the toolbar chrome, and (pre DossierToolbarChip
    // cache) every invalidation recounted the 90k-record catalog — the scan
    // starved itself through its own UI. Per-file updates now land in the
    // non-published pending state below and flush at ≤4 Hz OR every 50
    // files, whichever comes first, plus a guaranteed trailing flush so the
    // last file always lands after the burst ends. Pinned by
    // ScanProgressBatchingTests.
    private var pendingScanVolume: String?
    private var pendingScanFile: String?
    private var pendingRecentFiles: [String] = []
    private var pendingScanFileEvents = 0
    private var scanProgressFlushScheduled = false
    private var lastScanProgressFlush: TimeInterval = -.greatestFiniteMagnitude
    private static let scanProgressFlushInterval: TimeInterval = 0.25  // ≤4 Hz
    private static let scanProgressFlushFileCount = 50

    // Pending counter aggregates (item-4 leg-2, 2026-07-03): probeAndRecord's
    // per-file counter block used to hit @Published setters directly — the
    // same storm shape recordScanFile had. Completion/discovery events now
    // accumulate here and ride the SAME flush machinery above.
    private var pendingCacheHits = 0
    private var pendingCacheMisses = 0
    private var pendingErrors = 0
    private var pendingStreamCounts: [String: Int] = [:]
    private var pendingCompletedByVolume: [String: Int] = [:]
    private var pendingCacheHitsByVolume: [String: Int] = [:]
    private var pendingErrorsByVolume: [String: Int] = [:]
    private var pendingVolumeTotalDirty: Set<String> = []

    /// - Parameter generation: when non-nil, the call is dropped unless it
    ///   matches the current scan generation (stale stragglers must not
    ///   repaint the ticker after a reset). Nil (the pre-existing surface)
    ///   applies unconditionally.
    func recordScanFile(volume: String, filename: String, generation: UInt64? = nil) {
        if let generation, generation != scanGeneration { return }
        pendingScanVolume = volume
        pendingScanFile = filename
        pendingRecentFiles.append(filename)
        if pendingRecentFiles.count > maxRecentFiles {
            pendingRecentFiles.removeFirst(pendingRecentFiles.count - maxRecentFiles)
        }
        noteScanProgressEvent()
    }

    /// Shared throttle: flush immediately at the event/interval thresholds,
    /// otherwise guarantee a trailing flush within one window so the final
    /// event always publishes (scan end, stop, or a stalling probe).
    private func noteScanProgressEvent() {
        pendingScanFileEvents += 1
        let now = ProcessInfo.processInfo.systemUptime
        if pendingScanFileEvents >= Self.scanProgressFlushFileCount
            || now - lastScanProgressFlush >= Self.scanProgressFlushInterval {
            flushScanProgress()
        } else if !scanProgressFlushScheduled {
            scanProgressFlushScheduled = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.scanProgressFlushScheduled = false
                self?.flushScanProgress()
            }
        }
    }

    /// Publish any pending scan-progress state now. Safe to call at any
    /// time — no-ops when nothing is pending, so a trailing flush that
    /// fires after `resetForScan()` cannot resurrect stale state.
    ///
    /// COUNTER CONSISTENCY: scanTotal and scanCompleted are published from
    /// the authoritative internals in the SAME flush, so the published pair
    /// can lag but never disagree (published completed ≤ published total as
    /// long as the internals hold the invariant — which the seam enforces).
    func flushScanProgress() {
        guard pendingScanFileEvents > 0 else { return }
        lastScanProgressFlush = ProcessInfo.processInfo.systemUptime
        pendingScanFileEvents = 0
        if let vol = pendingScanVolume, vol != scanCurrentVolume {
            scanCurrentVolume = vol
        }
        if let file = pendingScanFile {
            scanCurrentFile = file
        }
        pendingScanVolume = nil
        pendingScanFile = nil
        if !pendingRecentFiles.isEmpty {
            scanRecentFiles.append(contentsOf: pendingRecentFiles)
            pendingRecentFiles.removeAll(keepingCapacity: true)
            if scanRecentFiles.count > maxRecentFiles {
                scanRecentFiles.removeFirst(scanRecentFiles.count - maxRecentFiles)
            }
        }

        flushPendingCounters()
        flushPendingVolumeRows()
    }

    /// Publish the batched top-line counters — only setters that actually
    /// moved fire objectWillChange.
    private func flushPendingCounters() {
        if scanTotal != scanDiscoveredInternal { scanTotal = scanDiscoveredInternal }
        if scanCompleted != scanCompletedInternal { scanCompleted = scanCompletedInternal }
        if pendingCacheHits > 0 { scanCacheHits += pendingCacheHits; pendingCacheHits = 0 }
        if pendingCacheMisses > 0 { scanCacheMisses += pendingCacheMisses; pendingCacheMisses = 0 }
        if pendingErrors > 0 { scanErrors += pendingErrors; pendingErrors = 0 }
        if !pendingStreamCounts.isEmpty {
            for (key, delta) in pendingStreamCounts {
                liveStreamCounts[key, default: 0] += delta
            }
            pendingStreamCounts.removeAll(keepingCapacity: true)
        }
    }

    /// Apply the batched per-volume deltas — one volumeProgress publish for
    /// the whole batch.
    private func flushPendingVolumeRows() {
        guard !pendingCompletedByVolume.isEmpty || !pendingCacheHitsByVolume.isEmpty
            || !pendingErrorsByVolume.isEmpty || !pendingVolumeTotalDirty.isEmpty else { return }
        var rows = volumeProgress
        for idx in rows.indices {
            let root = rows[idx].rootPath
            if let delta = pendingCompletedByVolume[root] { rows[idx].completedFiles += delta }
            if let delta = pendingCacheHitsByVolume[root] { rows[idx].cacheHits += delta }
            if let delta = pendingErrorsByVolume[root] { rows[idx].errors += delta }
            if pendingVolumeTotalDirty.contains(root), rows[idx].isWalking,
               let total = volumeDiscoveredInternal[root] {
                rows[idx].totalFiles = total
            }
        }
        volumeProgress = rows
        pendingCompletedByVolume.removeAll(keepingCapacity: true)
        pendingCacheHitsByVolume.removeAll(keepingCapacity: true)
        pendingErrorsByVolume.removeAll(keepingCapacity: true)
        pendingVolumeTotalDirty.removeAll(keepingCapacity: true)
    }

    // MARK: - Network Prefetch Stats

    @Published var netPrefetchCount: Int = 0
    @Published var netPrefetchTotalMB: Double = 0
    @Published var netPrefetchTotalSeconds: Double = 0
    @Published var netPrefetchLastMBps: Double = 0

    /// Record a single network→RAM disk prefetch completion.
    func recordNetworkPrefetch(megabytesCopied mb: Double, seconds: Double) {
        netPrefetchCount += 1
        netPrefetchTotalMB += mb
        netPrefetchTotalSeconds += seconds
        netPrefetchLastMBps = seconds > 0 ? mb / seconds : 0
    }

    // MARK: - Combine Progress

    @Published var combineTotal: Int = 0
    @Published var combineCompleted: Int = 0
    var combineStartTime: Date?
    @Published var combineCurrentFile: String = ""
    @Published var combineSucceeded: Int = 0
    @Published var combineFailed: Int = 0
    @Published var combineSkipped: Int = 0
    /// Pairs Rick stopped (Stop All) before they had an outcome of their own.
    @Published var combineCancelled: Int = 0

    // MARK: - Relocate Progress

    @Published var relocateTotal: Int = 0
    @Published var relocateCompleted: Int = 0
    @Published var relocateSucceeded: Int = 0
    @Published var relocateSalvageFailed: Int = 0
    @Published var relocateManuallyDeleted: Int = 0
    /// Bucket B rows the catalog refused to mark (held / read-only
    /// catalog.sqlite) — NOT marked; the next Reconcile asks again.
    @Published var relocateBucketBNotMarked: Int = 0
    /// Bucket B rows whose path still holds a file (or could not be
    /// checked) at mark time — NOT marked "source not found" (adversarial
    /// 2026-10-19: Bucket B is "no other bucket fit", not "absent").
    @Published var relocateBucketBStillThere: Int = 0
    @Published var relocateAdopted: Int = 0
    @Published var relocateSourceMoves: Int = 0
    @Published var relocateSkipped: Int = 0
    /// Records classified as "same content exists on a third volume" by the
    /// new safelyRedundant rule. These are SKIPPED (not copied, label left
    /// as it was, 2026-10-11) with an audit-trail note carrying the source
    /// path and the witness list; the source file is never touched. See VideoScanModel+Relocate.swift §1A.
    @Published var relocateSafelyRedundant: Int = 0
    /// Sum of sizeBytes across safelyRedundant records. Surfaced in the UI
    /// disclosure under the toggle and in the end-of-batch summary as the
    /// "MB not copied" savings figure.
    @Published var relocateSafelyRedundantBytes: Int64 = 0
    @Published var relocateBytesCopied: Int64 = 0
    @Published var relocateCurrentFile: String = ""
    var relocateStartTime: Date?

    func resetForRelocate(total: Int) {
        relocateTotal = total
        relocateCompleted = 0
        relocateSucceeded = 0
        relocateSalvageFailed = 0
        relocateManuallyDeleted = 0
        relocateBucketBNotMarked = 0
        relocateBucketBStillThere = 0
        relocateAdopted = 0
        relocateSourceMoves = 0
        relocateSkipped = 0
        relocateSafelyRedundant = 0
        relocateSafelyRedundantBytes = 0
        relocateBytesCopied = 0
        relocateCurrentFile = ""
        relocateStartTime = Date()
    }

    // MARK: - Throughput Timer

    private var throughputTimer: Timer?
    private var lastSampleCompleted: Int = 0
    private var lastSampleTime: Date = Date()
    private let maxThroughputSamples = 120

    func startThroughputTimer() {
        lastSampleCompleted = scanCompleted
        lastSampleTime = Date()
        throughputSamples = []
        throughputTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                let delta = self.scanCompleted - self.lastSampleCompleted
                let elapsed = now.timeIntervalSince(self.lastSampleTime)
                let fps = elapsed > 0 ? Double(delta) / elapsed : 0
                self.throughputSamples.append(ThroughputSample(timestamp: now, filesPerSecond: fps))
                if self.throughputSamples.count > self.maxThroughputSamples {
                    self.throughputSamples.removeFirst(self.throughputSamples.count - self.maxThroughputSamples)
                }
                self.lastSampleCompleted = self.scanCompleted
                self.lastSampleTime = now
            }
        }
    }

    func stopThroughputTimer() {
        throughputTimer?.invalidate()
        throughputTimer = nil
        // Scan-end funnel: make the final batched file/volume visible
        // immediately rather than waiting out the trailing flush window.
        flushScanProgress()
    }

    // MARK: - System Metrics (always-on)

    @Published var memUsedGB: Double = 0
    @Published var memTotalGB: Double = 0
    @Published var appMemoryMB: Double = 0
    @Published var cpuLoad1: Double = 0
    @Published var cpuLoad5: Double = 0
    @Published var cpuLoad15: Double = 0
    @Published var thermalLabel: String = "Normal"
    @Published var thermalWarning: Bool = false

    // Vision/ANE metrics — updated by PersonFinderModel during scans
    @Published var visionFPS: Double = 0
    @Published var visionMsPerFrame: Double = 0
    @Published var visionWorkers: Int = 0
    @Published var visionActive: Bool = false
    @Published var activeEngineLabel: String = "Vision / ANE"

    private var systemMetricsTimer: Timer?

    func startSystemMetrics() {
        memTotalGB = totalPhysicalMemoryGB()
        pollSystemMetrics()
        systemMetricsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollSystemMetrics()
            }
        }
    }

    func stopSystemMetrics() {
        systemMetricsTimer?.invalidate()
        systemMetricsTimer = nil
    }

    private func pollSystemMetrics() {
        memUsedGB = usedMemoryGB()
        appMemoryMB = processResidentMemoryMB()
        let load = systemCPULoadAverage()
        cpuLoad1 = load.one
        cpuLoad5 = load.five
        cpuLoad15 = load.fifteen
        let thermal = systemThermalState()
        thermalLabel = thermal.label
        thermalWarning = thermal.isWarning
    }

    // MARK: - Reset

    func resetForScan() {
        catalogLog.start()
        consoleLines = []
        pendingLines.removeAll()
        flushScheduled = false
        // New scan generation FIRST: any straggler probe still in flight
        // from the previous scan carries the old stamp and is dropped at
        // the counter seam instead of corrupting the fresh counters.
        scanGeneration &+= 1
        scanDiscoveredInternal = 0
        scanCompletedInternal = 0
        volumeDiscoveredInternal.removeAll()
        scanTotal = 0
        scanCompleted = 0
        scanStartTime = Date()
        scanPhase = .idle
        volumeProgress = []
        scanCacheHits = 0
        scanCacheMisses = 0
        scanErrors = 0
        liveStreamCounts = [:]
        throughputSamples = []
        scanCurrentFile = ""
        scanCurrentVolume = ""
        scanRecentFiles = []
        // Drop pending batched progress too, or a trailing flush scheduled
        // before this reset would resurrect pre-reset state.
        pendingScanVolume = nil
        pendingScanFile = nil
        pendingRecentFiles.removeAll()
        pendingScanFileEvents = 0
        lastScanProgressFlush = -.greatestFiniteMagnitude
        pendingCacheHits = 0
        pendingCacheMisses = 0
        pendingErrors = 0
        pendingStreamCounts.removeAll()
        pendingCompletedByVolume.removeAll()
        pendingCacheHitsByVolume.removeAll()
        pendingErrorsByVolume.removeAll()
        pendingVolumeTotalDirty.removeAll()
        netPrefetchCount = 0
        netPrefetchTotalMB = 0
        netPrefetchTotalSeconds = 0
        netPrefetchLastMBps = 0
    }

    func resetForCombine(total: Int) {
        combineTotal = total
        combineCompleted = 0
        combineStartTime = Date()
        combineCurrentFile = ""
        combineSucceeded = 0
        combineFailed = 0
        combineSkipped = 0
        combineCancelled = 0
        combineJobs = []
    }

    // MARK: - Per-Job Combine Tracking

    @Published var combineJobs: [CombineJobStatus] = []

    // MARK: - A Combine row, by id
    //
    // A Combine task reports to ITS row by the row's `id`, never by array
    // position (review of GH #373, 2026-12-04): a pair still verifying after
    // Stop All, or a batch appended to a running one, reports after rows
    // have left the array, and a position would then name a neighbour's row.
    // (For Rick: the id is a stable handle, like holding a key into a
    // std::map instead of an iterator into a std::vector that erase()
    // invalidates.) The lookup is a linear scan — a batch is tens to a few
    // thousand rows and a report is a phase change or an ffmpeg progress
    // tick, so worst case a few thousand 16-byte compares per report.

    /// The row with this id, nil when it has been cleared or replaced.
    func combineJob(_ id: UUID) -> CombineJobStatus? {
        combineJobs.first { $0.id == id }
    }

    /// Pairs already told "your row is gone" (said once a pair, not once a
    /// phase). Only pairs that outlive their row land here — a handful; the
    /// set is emptied at 4,096 ids (64 KB) so it cannot grow without bound.
    private var rowlessCombinePairs: Set<UUID> = []

    /// True the first time a rowless pair reports, false after.
    func isFirstRowlessCombineReport(_ id: UUID) -> Bool {
        if rowlessCombinePairs.count >= 4096 { rowlessCombinePairs.removeAll() }
        return rowlessCombinePairs.insert(id).inserted
    }

    /// Apply `change` to the row with this id. False when the row is no
    /// longer in the list — the caller drops the report (and says so).
    @discardableResult
    func updateCombineJob(_ id: UUID, _ change: (inout CombineJobStatus) -> Void) -> Bool {
        guard let index = combineJobs.firstIndex(where: { $0.id == id }) else { return false }
        change(&combineJobs[index])
        return true
    }

    // MARK: - A pair's outcome, counted once (GH #549)
    //
    // The ONE door through which a Combine row gets its terminal phase and
    // the tallies move. Two rules, both about truth in the window:
    //   • first outcome wins — a row that has its outcome is never written
    //     again, so nothing is counted twice (Stop All settles the rows that
    //     never started; a pair's own late report then changes nothing);
    //   • a report for a row that has LEFT the list moves no tally — the
    //     tallies describe the rows on screen, and a pair of an older batch
    //     that reports after a new batch began is not part of it.
    // Invariant while the rows of a batch are all in the list:
    //   combineSucceeded + combineSkipped + combineFailed + combineCancelled
    //     == combineCompleted, and == combineTotal once every row is settled.
    // (For Rick: one mutator guarding a class invariant, instead of five
    // call sites each doing `++completed; ++failed; row.phase = …`.)

    /// What `settleCombineJob` did with a report.
    enum CombineSettlement: Equatable {
        /// The row took the outcome and the tallies moved.
        case settled
        /// The row already had an outcome; nothing changed.
        case alreadySettled
        /// No such row any more (cleared, or replaced by a new batch); nothing changed.
        case rowGone
    }

    /// Give the row with this id its outcome (a terminal phase) and count it.
    @discardableResult
    func settleCombineJob(_ id: UUID, as outcome: CombineJobStatus.CombinePhase, at now: Date = Date()) -> CombineSettlement {
        assert(outcome.isTerminal, "settleCombineJob takes an outcome, not a step")
        guard let index = combineJobs.firstIndex(where: { $0.id == id }) else { return .rowGone }
        guard !combineJobs[index].phase.isTerminal else { return .alreadySettled }
        combineJobs[index].phase = outcome
        combineJobs[index].endTime = now
        tallyCombine(outcome, 1)
        return .settled
    }

    /// Stop All: every row still Queued — its pair never started and, its
    /// task being cancelled, never will — ends Cancelled. `among` limits it
    /// to one batch's rows. Returns how many. One pass and ONE assignment,
    /// so the window redraws once however long the queue: the pass works on
    /// a copy of the rows (~200 bytes each; 20 MB for 100,000, freed on return).
    @discardableResult
    func cancelQueuedCombineJobs(among ids: Set<UUID>? = nil, at now: Date = Date()) -> Int {
        var rows = combineJobs
        var cancelled = 0
        for index in rows.indices where rows[index].phase == .queued {
            if let ids, !ids.contains(rows[index].id) { continue }
            rows[index].phase = .cancelled
            rows[index].endTime = now
            cancelled += 1
        }
        guard cancelled > 0 else { return 0 }
        combineJobs = rows
        tallyCombine(.cancelled, cancelled)
        return cancelled
    }

    private func tallyCombine(_ outcome: CombineJobStatus.CombinePhase, _ count: Int) {
        switch outcome {
        case .done: combineSucceeded += count
        case .failed: combineFailed += count
        case .skipped: combineSkipped += count
        case .cancelled: combineCancelled += count
        case .queued, .buffering, .muxing, .verifying: return     // a step is not an outcome
        }
        combineCompleted += count
    }

    /// Rows that have no outcome yet.
    var unsettledCombineJobCount: Int {
        combineJobs.reduce(0) { $0 + ($1.phase.isTerminal ? 0 : 1) }
    }

    /// What the Combining header says once no batch is running — from the
    /// tallies, O(1), never a walk of the rows in a view body.
    enum CombineRestingState: Equatable {
        /// Every pair has an outcome and none was stopped.
        case complete
        /// Stop All was pressed; pairs that were in flight are still being stopped.
        case stopping
        /// Stopped, and every pair has its outcome.
        case stopped
    }

    /// nil when there has been no batch.
    var combineRestingState: CombineRestingState? {
        guard combineTotal > 0 else { return nil }
        if combineCompleted < combineTotal { return .stopping }
        return combineCancelled > 0 ? .stopped : .complete
    }

    // MARK: - Clear Finished (GH #373)
    //
    // Finished rows are dropped only while no batch runs. With rows
    // addressed by id (above) a removal can no longer misdirect a report;
    // the `isCombining` guard stays as a belt, and so the rows of a batch in
    // progress stay together until it ends. One pass over the rows, on the
    // click only.

    /// What one Clear Finished removed from the Combine queue.
    struct ClearedCombineJobs: Equatable {
        var removed = 0
        /// Of `removed`, the rows that had Failed.
        var failed = 0

        /// The line for the log, nil when nothing was removed.
        var logLine: String? {
            guard removed > 0 else { return nil }
            return "Clear Finished: cleared \(removed) Combine row\(removed == 1 ? "" : "s") (\(failed) Failed)"
        }
    }

    /// Whether Clear Finished has a Combine row to drop right now.
    func hasClearableCombineJobs(isCombining: Bool) -> Bool {
        !isCombining && combineJobs.contains { $0.phase.isTerminal }
    }

    /// Drop the finished Combine rows (Verified / Failed / Already
    /// Combined / Cancelled); a row that has no outcome yet stays. One assignment, so the
    /// window redraws once; one line through the log sink.
    @discardableResult
    func clearFinishedCombineJobs(isCombining: Bool) -> ClearedCombineJobs {
        guard hasClearableCombineJobs(isCombining: isCombining) else { return ClearedCombineJobs() }
        var cleared = ClearedCombineJobs()
        var kept: [CombineJobStatus] = []
        for job in combineJobs {
            if job.phase.isTerminal {
                cleared.removed += 1
                if job.phase == .failed { cleared.failed += 1 }
            } else {
                kept.append(job)
            }
        }
        combineJobs = kept
        if let line = cleared.logLine { log(line) }
        return cleared
    }
}

// MARK: - CombineJobStatus

/// What a Combine task holds for its pair, fixed at enqueue: the row's id
/// (to report to) and the pair's WORK INPUTS. A task never reads an input
/// back from its display row — the row can leave the list while the pair
/// runs (review round 2 of GH #373). (For Rick: a small value captured by
/// copy, like passing a struct by value into a std::thread.)
struct CombineJobTicket: Sendable, Equatable {
    let id: UUID
    /// What verify compares the output's duration against.
    let expectedDurationSeconds: Double
    /// The technique asked for (a codec check may still upgrade it).
    let technique: CombineJobStatus.CombineTechnique
}

struct CombineJobStatus: Identifiable {
    let id = UUID()
    let videoFilename: String
    let audioFilename: String
    /// Predicted at enqueue; replaced with the name actually published
    /// (may be "… 2.mov" — Combine never overwrites, CombineOutputPublish).
    var outputFilename: String
    var outputPath: String
    let videoSizeBytes: Int64
    let audioSizeBytes: Int64
    let totalDurationSeconds: Double
    let videoOnline: Bool
    let audioOnline: Bool
    var technique: CombineTechnique = .streamCopy
    var phase: CombinePhase = .queued
    var startTime: Date?
    var endTime: Date?
    var progressFraction: Double = 0
    var isPaused: Bool = false
    var warningMessage: String?

    /// This row's ticket, as enqueued (see `CombineJobTicket`).
    var ticket: CombineJobTicket {
        CombineJobTicket(id: id, expectedDurationSeconds: totalDurationSeconds, technique: technique)
    }

    var estimatedBytes: Int64 { videoSizeBytes + audioSizeBytes }
    var bothOnline: Bool { videoOnline && audioOnline }

    var elapsed: TimeInterval? {
        guard let start = startTime else { return nil }
        return (endTime ?? Date()).timeIntervalSince(start)
    }

    enum CombineTechnique: String {
        case streamCopy = "Stream Copy"
        case reencodeProRes = "Re-encode → ProRes"
        case reencodeH264 = "Re-encode → H.264"
    }

    enum CombinePhase: String {
        case queued = "Queued"
        case buffering = "Buffering"
        case muxing = "Muxing"
        case verifying = "Verifying"
        case done = "Verified"
        case failed = "Failed"
        case skipped = "Already Combined"
        /// Rick stopped it (Stop All) before it had an outcome of its own:
        /// it never started, or it was stopped before anything was
        /// published. Not a failure (GH #549). Shown "Stopped" in grey, as
        /// AVSync, Issues and scan rows say it (Rick 2026-12-07).
        case cancelled = "Stopped"

        /// The pair has its outcome; nothing more will be written to the row.
        var isTerminal: Bool { self == .done || self == .failed || self == .skipped || self == .cancelled }
    }
}
