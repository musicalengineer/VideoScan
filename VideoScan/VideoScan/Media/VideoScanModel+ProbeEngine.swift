import Foundation
import Darwin

// MARK: - Probe Engine (the kitchen tools)
//
// The lowest level of the scan stack:
//   - walkDirectoryStream — async streaming filesystem walker
//   - probeFile / probeFileWithTimeout — per-file ffprobe invocation
//   - runTargetProbeGroup / runResumedProbeGroup — concurrent probe pools
//   - prefetchIfNeeded / prefetchHeader — network header staging to RAM disk
//   - cancelledProbeRecord — sentinel for cancelled-before-permit cases
//
// All of this is nonisolated so probe tasks can run off the main actor
// without bouncing back — and the two per-file workhorses
// (probeFileOutcome, probeFileWithTimeoutOutcome) are additionally
// `@concurrent`: under Approachable Concurrency
// (NonisolatedNonsendingByDefault) a plain `nonisolated async` runs on
// its CALLER's actor, and the scan pipeline calls them from main-actor
// probeAndRecord. Without `@concurrent` the pre-race stat, existence
// check, cache lookup, sniff, and 64 KB hash all ran ON THE MAIN ACTOR
// per scanned file (2026-07-02 feedback storm — 207/222 main-thread
// samples in lstat during the 14.5h RicksBackups crawl). The recipe
// layer that orchestrates these tools lives in
// VideoScanModel+ScanExecution.swift.
//
// The two probe-engine stored constants (prefetchBytes, probeTimeoutSeconds)
// stay in the main class because extensions can't add stored properties.
//
// Discovery-completeness (2026-07-02): extensionless and unknown-extension
// candidates now pass a magic-byte content sniff (MediaSignatures) BEFORE
// ffprobe — sniff-fails skip the subprocess, surface as the same
// gated-out ffprobeFailed shape the junk gate already handles, and are
// counted in the per-scan DiscoveryAudit. Known media extensions never
// sniff: zero behavior change for normal scans.

extension VideoScanModel {

    /// `probe.isPlayable` for a file stat(2) refused for a reason other than
    /// absence (EACCES, EIO, …): present but unreadable — an error, never
    /// "Gone". The unmount-abort trail counts it like "File not found".
    nonisolated static let notAccessibleVerdict = "Not accessible"

    /// The outcome for a file stat(2) refused for a reason other than absence,
    /// before or after ffprobe: Failed tile, Errors card, never Gone, never a
    /// skip; `ffprobeRan` is the process runner's evidence when ffprobe did run.
    nonisolated static func notAccessibleOutcome(url: URL, errno code: Int32, ffprobeRan: Bool, when: String) -> ProbeOutcome {
        var o = ProbeOutcome()
        o.filename            = url.lastPathComponent
        o.ext                 = url.pathExtension.uppercased()
        o.fullPath            = url.path
        o.directory           = url.deletingLastPathComponent().path
        o.probe.streamTypeRaw = StreamType.ffprobeFailed.rawValue
        o.probe.isPlayable    = notAccessibleVerdict
        o.notes               = MachineNote.line(author: .scan, text: "File could not be read: \(String(cString: strerror(code))) (errno \(code)) — \(when)")
        o.ffprobeRan          = ffprobeRan
        return o
    }

    /// Streams `target.searchPath` and drains a probe group against it.
    /// Returns the collected records, total discovered, and total completed.
    func runTargetProbeGroup(
        target: CatalogScanTarget,
        root: String,
        volName: String,
        rootIsNetwork: Bool,
        ramMountPoint: String?,
        keepalive: VolumeKeepalive? = nil,
        audit: DiscoveryAuditCollector? = nil
    ) async -> (records: [VideoRecord], discovered: Int, completed: Int) {
        let probesLimit = effectiveProbesPerVolume
        let sem = AsyncSemaphore(limit: probesLimit)
        let skipHashingCaptured = scanOptions.skipChecksums
        var discoveredCount = 0
        var allDiscoveredPaths: [String] = []
        // Counter-integrity stamp (2026-07-03): captured ONCE, on the main
        // actor, before any probe is enqueued. Every discovery increment and
        // every completion from this scan carries it; if the user stops this
        // scan and starts another (resetForScan → new generation), our
        // in-flight stragglers are dropped at the DashboardState seam
        // instead of corrupting the new scan's counters.
        let scanGen = dashboard.scanGeneration
        // Sniff-gate exemption (QA 2026-07-02): paths that ALREADY have a
        // catalog record reach ffprobe even if their first bytes match no
        // signature — ffprobe once vouched for them, and a 264-byte sniff
        // must never overrule that verdict (it would feed the prune chain).
        // Built ONCE per target on the main actor, then carried into the
        // off-actor probe tasks as an immutable Set — zero actor traffic.
        let catalogedPaths = Set(records.lazy
            .map(\.fullPath)
            .filter { PathScope.contains($0, within: root) })

        // Everything the per-outcome handler needs that is constant for
        // this target (see handleProbeOutcome). The gated-outcome log
        // batcher (GH #163 secondary) lives here too — one per run,
        // finished on EVERY exit path below.
        let ctx = ProbeDrainContext(
            target: target,
            volName: volName,
            keepalive: keepalive,
            audit: audit,
            knownMediaExtensions: videoExtensions.union(audioExtensions),
            abortAfter: rootIsNetwork ? 100 : 50,
            gatedLog: GatedOutcomeLogBatcher(sink: probeGroupGatedLogSink ?? appLog)
        )
        var state = ProbeDrainState()

        // GH #163 — bounded LIVE children. Pre-fix this group grew one child
        // per discovered file (≈400k on Projects) and the runtime's child
        // bookkeeping is O(children) per removal → O(n²) on cancel/drain,
        // all on the main actor (minutes-long beachball on Stop). Now at
        // most `liveBound` children exist at once; discovered-but-not-yet-
        // enqueued URLs wait in `pending` (a plain array — cheap, and the
        // network checkpoint already holds every path anyway).
        let liveBound = Self.probeGroupLiveChildBound(probesLimit: probesLimit)
        let completions = ProbeChildCompletionCounter()
        var live = 0            // children added − outcomes drained
        var drained = 0         // outcomes drained (pairs with completions)
        var pending: [URL] = []
        var pendingHead = 0     // pending[pendingHead...] is the FIFO tail
        var walkEnd = ProbeWalkEnd.complete

        let stream = walkDirectoryStream(
            root: root,
            skipDirs: skipDirsSnapshot(),
            skipBundleExtensions: skipBundleExtensionsSnapshot(),
            skipSmallFiles: scanOptions.skipSmallFiles,
            probeExtensionless: scanOptions.probeExtensionless,
            scanAudioFiles: scanOptions.scanAudioFiles,
            scanUnknownExtensions: scanOptions.scanUnknownExtensions,
            videoOnlyCatalogScope: catalogScopeSettings.videoAndLinkedAudioOnly,
            audit: audit
        ) { [weak self] currentDir in
            Task { @MainActor in
                guard let self else { return }
                self.dashboard.scanCurrentVolume = volName
                self.dashboard.scanCurrentFile = "📂 " + currentDir.lastPathComponent
            }
        }

        await withTaskGroup(of: ProbeOutcome.self) { probeGroup in
            walk: for await url in stream {
                if Task.isCancelled { walkEnd = .cancelled; break }
                discoveredCount += 1
                allDiscoveredPaths.append(url.path)
                // Discovery increment SYNCHRONOUSLY before the enqueue —
                // this loop is @MainActor-isolated, so there is no actor
                // hop (the old `await MainActor.run` here suspended between
                // the increment and the enqueue) and no probe can possibly
                // complete before its discovery is visible. The invariant
                // completed ≤ discovered is structural from here on — a
                // URL parked in `pending` was discovered strictly before
                // it is ever enqueued.
                dashboard.recordFileDiscovered(volumeRoot: root, generation: scanGen)

                // Opportunistic drain: children that have ALREADY finished
                // are pulled out now (next() returns immediately for them)
                // so the group never sits at the bound with finished
                // children waiting for the walk to end. Never blocks on an
                // unfinished probe — the walk keeps its own pace, exactly
                // as before ("Found N files", the network checkpoint and
                // the isWalking → percentage flip all land when the walk
                // ends, not when probing does).
                while completions.value > drained {
                    guard let outcome = await probeGroup.next() else { break }
                    drained += 1
                    live -= 1
                    probeGroupLiveChildrenGauge?.observe(live)
                    // Denominator during the walk is the running discovered
                    // count (the same number the dashboard shows while
                    // isWalking) — the final total does not exist yet, so
                    // the handler is told discovery is NOT final.
                    if await handleProbeOutcome(outcome, totalFiles: discoveredCount, discoveryFinal: false,
                                                ctx: ctx, state: &state) {
                        probeGroup.cancelAll()
                        walkEnd = .aborted
                        break walk
                    }
                }

                if live < liveBound {
                    live += 1
                    probeGroupLiveChildrenGauge?.observe(live)
                    probeGroup.addTask { [self] in
                        await self.runProbeChild(
                            url: url, target: target, sem: sem, completions: completions,
                            volName: volName, root: root, rootIsNetwork: rootIsNetwork,
                            ramMountPoint: ramMountPoint, skipHashing: skipHashingCaptured,
                            catalogedPaths: catalogedPaths, scanGeneration: scanGen)
                    }
                } else {
                    pending.append(url)
                }
            }

            // GH #164: the stream's iterator also ends (nil) on a cancelled
            // task, so the loop can finish "normally" without reaching the
            // check above.
            walkEnd = walkEnd.seeing(cancelled: Task.isCancelled)

            let totalFiles = discoveredCount
            target.filesFound = totalFiles
            // Denominator is now FINAL — flips the row out of isWalking so
            // the UI may switch from "N probed — finding files…" to a true
            // N/M percentage (scanDiscoveryFinal).
            dashboard.markVolumeWalkComplete(volumeRoot: root, totalFiles: totalFiles, generation: scanGen)
            log("  Found \(totalFiles) video files on \(volName)")

            if rootIsNetwork {
                saveNetworkWalkCheckpoint(walkEnd, root: root, volName: volName, paths: allDiscoveredPaths,
                                          skipChecksums: skipHashingCaptured, audit: audit)
            }

            // Drain: every outcome goes through the SAME handler as the
            // opportunistic drain above; each drained slot is refilled from
            // `pending` (FIFO) until the queue is empty. On cancel nothing
            // new is enqueued — at most `liveBound` children exist to tear
            // down, which is the whole point of the fix.
            if walkEnd != .aborted {
                while let outcome = await probeGroup.next() {
                    drained += 1
                    live -= 1
                    probeGroupLiveChildrenGauge?.observe(live)
                    if await handleProbeOutcome(outcome, totalFiles: totalFiles, ctx: ctx, state: &state) {
                        probeGroup.cancelAll()
                        break
                    }
                    if pendingHead < pending.count, !Task.isCancelled {
                        let url = pending[pendingHead]
                        pendingHead += 1
                        live += 1
                        probeGroupLiveChildrenGauge?.observe(live)
                        probeGroup.addTask { [self] in
                            await self.runProbeChild(
                                url: url, target: target, sem: sem, completions: completions,
                                volName: volName, root: root, rootIsNetwork: rootIsNetwork,
                                ramMountPoint: ramMountPoint, skipHashing: skipHashingCaptured,
                                catalogedPaths: catalogedPaths, scanGeneration: scanGen)
                        }
                    }
                }
            }
        }
        // Every gated-outcome line is on disk before we return — finalize's
        // own appLog lines (discovery audit, "Cancelled catalog scan …")
        // must follow them, as they always did.
        await ctx.gatedLog.finish()
        // Deterministic final flush: the batched counters must be fully
        // published the moment the probe group returns (finalize and tests
        // read them synchronously; the trailing-timer flush alone would
        // leave up to one throttle window of lag).
        dashboard.flushScanProgress()
        return (state.targetRecords, discoveredCount, state.completedCount)
    }

    /// Bound on LIVE children in a probe task group (GH #163): 4× the
    /// per-volume ffprobe permit count, never below 16. Enough that the
    /// semaphore always has runnable work queued behind it; small enough
    /// that the runtime's O(children) child bookkeeping (and a cancel) is
    /// trivial.
    nonisolated static func probeGroupLiveChildBound(probesLimit: Int) -> Int {
        max(16, 4 * max(1, probesLimit))
    }

    /// The post-walk checkpoint of a NETWORK root: saved after a complete
    /// walk so a crash during probing can resume without re-walking the
    /// tree. Never after a walk that was cut short — by the unmount abort or
    /// by a user cancel (GH #164) — because a checkpoint of a partial walk
    /// resumes as if discovery were complete and feeds the prune chain.
    func saveNetworkWalkCheckpoint(_ end: ProbeWalkEnd, root: String, volName: String, paths: [String],
                                   skipChecksums: Bool, audit: DiscoveryAuditCollector?) {
        guard end == .complete else {
            appLog.write("Checkpoint NOT saved for \(volName): the walk was \(end) after \(paths.count) file(s) — a partial walk is never resumable as complete (GH #164)")
            return
        }
        // Checkpoint honesty (QA 2026-07-02): if the walk hit enumeration
        // errors, the checkpoint must say so — a resume completes only the
        // ADMITTED paths, and without the flag it would finalize as
        // "complete" and prune records under the directories never read.
        let checkpoint = ScanCheckpoint(
            volumePath: root,
            startedAt: Date(),
            discoveredPaths: paths,
            totalDiscovered: paths.count,
            skipChecksums: skipChecksums,
            walkHadEnumerationErrors: (audit?.directoryEnumerationErrors ?? 0) > 0
        )
        ScanCheckpointStorage.save(checkpoint)
        log("  💾 Checkpoint saved (\(paths.count) files) — scan is resumable if interrupted")
    }

    /// The body of one probe child task, shared by both probe groups and
    /// both enqueue sites (fill + refill). Waits out a pause, takes a
    /// permit, probes; a cancellation while waiting for the permit yields
    /// the cancelled sentinel. Signals `completions` on EVERY exit so the
    /// main-actor loop knows a finished child is waiting to be drained.
    /// Runs on the child task's (nonisolated) context — probeAndRecord
    /// hops to the main actor for its bookkeeping and `@concurrent`
    /// probeFile* hops back off, exactly as before.
    nonisolated func runProbeChild(
        url: URL,
        target: CatalogScanTarget,
        sem: AsyncSemaphore,
        completions: ProbeChildCompletionCounter,
        volName: String,
        root: String,
        rootIsNetwork: Bool,
        ramMountPoint: String?,
        skipHashing: Bool,
        catalogedPaths: Set<String>,
        scanGeneration: UInt64
    ) async -> ProbeOutcome {
        defer { completions.signal() }
        await target.pauseGate.waitIfPaused()
        do {
            return try await sem.withPermit {
                await self.probeAndRecord(
                    url: url,
                    volName: volName,
                    root: root,
                    rootIsNetwork: rootIsNetwork,
                    ramMountPoint: ramMountPoint,
                    skipHashing: skipHashing,
                    useTimeout: true,
                    echoFilename: false,
                    catalogedPaths: catalogedPaths,
                    scanGeneration: scanGeneration
                )
            }
        } catch {
            return self.cancelledProbeOutcome(url: url)
        }
    }

    /// Per-target constants for the drain handler (see handleProbeOutcome).
    struct ProbeDrainContext {
        let target: CatalogScanTarget
        let volName: String
        let keepalive: VolumeKeepalive?
        let audit: DiscoveryAuditCollector?
        let knownMediaExtensions: Set<String>
        let milestones: Set<Int> = [10, 25, 50, 75, 90, 100]
        let abortAfter: Int
        let gatedLog: GatedOutcomeLogBatcher
    }

    /// Per-target mutable accounting for the drain handler. One instance
    /// per probe-group run; only ever touched on the main actor.
    struct ProbeDrainState {
        var targetRecords: [VideoRecord] = []
        var completedCount = 0
        var consecutiveNotAccessible = 0
        var loggedMilestones: Set<Int> = []
    }

    /// The per-outcome drain body — the ONE place an outcome is accounted,
    /// gated, materialized or logged. Both probe groups call it from both
    /// their fill-phase drains and their final drains (GH #163), so there is
    /// exactly one copy of this bookkeeping. Returns true when the
    /// consecutive-not-accessible abort threshold tripped (caller cancels
    /// the group and stops enqueueing).
    ///
    /// - Parameter totalFiles: the denominator for progress lines — the
    ///   final discovered total once the walk has ended, the running
    ///   discovered count while it is still going.
    /// - Parameter discoveryFinal: false only from the walk-phase drain
    ///   (see processTargetProbeResult — no milestone/percent lines
    ///   against a provisional total).
    func handleProbeOutcome(
        _ outcome: ProbeOutcome,
        totalFiles: Int,
        discoveryFinal: Bool = true,
        ctx: ProbeDrainContext,
        state: inout ProbeDrainState
    ) async -> Bool {
        state.completedCount += 1

        // Scan-health accounting runs for EVERY outcome — BEFORE the
        // catalog-admission gate below. The gate decides what enters
        // the catalog, never whether the volume-unmount abort counter
        // or filesScanned tick. (Regression: gated-out extensionless
        // + ffprobeFailed outcomes used to `continue` past this, so a
        // mid-scan unmount in an Avid extensionless tree never
        // tripped the consecutive-failures abort and the scan ground
        // through the whole dead volume.)
        await resetAbortStreakIfVolumeRecovered(
            keepalive: ctx.keepalive, outcome: outcome,
            consecutiveNotAccessible: &state.consecutiveNotAccessible)

        // Catalog-admission gate — the SAME junk gate for the streaming
        // path and the network-resume path. Computed ONCE here: the
        // accounting call below needs it too (gated-out failures on a
        // healthy volume keep the quieter appLog-only treatment instead
        // of a console FAILED line per junk blob).
        // A file still being written (bug 3, 2026-10-17) is never a row,
        // whatever its extension: the junk gate alone would admit a known
        // extension with a failed probe.
        // Nor is a probe the scan was stopped before judging (GH #435).
        let shouldCatalog = !outcome.stillBeingWritten && !outcome.probeCancelled && Self.shouldCatalogProbeResult(
            ext: outcome.ext, streamTypeRaw: outcome.probe.streamTypeRaw,
            knownMediaExtensions: ctx.knownMediaExtensions)

        let shouldAbort = processTargetProbeResult(
            outcome: outcome,
            volName: ctx.volName,
            completedCount: state.completedCount,
            totalFiles: totalFiles,
            target: ctx.target,
            catalogGated: !shouldCatalog,
            consecutiveNotAccessible: &state.consecutiveNotAccessible,
            loggedMilestones: &state.loggedMilestones,
            milestones: ctx.milestones,
            abortAfter: ctx.abortAfter,
            discoveryFinal: discoveryFinal
        )

        // Drop pre-construction so we never build a VideoRecord for a
        // file we're about to discard (extensionless + ffprobe-
        // unidentified). The two paths must gate identically.
        if shouldCatalog {
            // MainActor drain point: this method is @MainActor-isolated,
            // so the VideoRecord is constructed HERE — the off-actor
            // probe pipeline only ever produced the Sendable
            // ProbeOutcome carrier.
            let rec = VideoRecord()
            rec.apply(outcome)
            state.targetRecords.append(rec)
        } else {
            recordGatedOutcome(outcome, audit: ctx.audit, gatedLog: ctx.gatedLog)
        }

        return shouldAbort
    }

    /// If keepalive reports the volume healthy again, clear the consecutive
    /// not-accessible streak so transient outages don't accumulate toward
    /// the abort threshold. Shared by both probe-group drain loops.
    func resetAbortStreakIfVolumeRecovered(
        keepalive: VolumeKeepalive?,
        outcome: ProbeOutcome,
        consecutiveNotAccessible: inout Int
    ) async {
        guard let keepalive, consecutiveNotAccessible > 0 else { return }
        let volDown = await keepalive.volumeIsDown
        if !volDown && outcome.probe.streamTypeRaw != StreamType.ffprobeFailed.rawValue {
            consecutiveNotAccessible = 0
        }
    }

    /// Whether a probed file should get a catalog record. Drops files that
    /// ffprobe (or the pre-ffprobe content sniff) could not identify as media
    /// AND whose extension can't vouch for them — the data-blob noise the
    /// "Scan Files With No Extension" / "Scan Unrecognized File Types" passes
    /// admit (e.g. ~4.9k junk rows on a backup-drive sweep). Extensioned
    /// damaged media (a real but unreadable Avid .mxf, say) is STILL cataloged
    /// so it stays visible. Each drop is logged at the call site, so "why
    /// isn't this file cataloged?" always has an answer (and, since
    /// 2026-07-02, an audit entry).
    ///
    /// - Parameter knownMediaExtensions: lowercased extensions that vouch for
    ///   a file even when ffprobe fails (the video+audio allowlists). Pass
    ///   nil (the default, and the pre-2026-07-02 behavior) to gate ONLY
    ///   extensionless failures — kept so the original contract stays pinned
    ///   by ProbeResultCatalogingTests. The scan drain loops pass the real
    ///   sets so unknown-extension junk admitted by the new toggle can't
    ///   flood the catalog as "damaged media".
    nonisolated static func shouldCatalogProbeResult(
        ext: String,
        streamTypeRaw: String,
        knownMediaExtensions: Set<String>? = nil
    ) -> Bool {
        let unidentified = streamTypeRaw == StreamType.ffprobeFailed.rawValue
        guard unidentified else { return true }
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if let known = knownMediaExtensions, !known.contains(trimmed.lowercased()) {
            return false
        }
        return true
    }

    /// Shared drain-point bookkeeping for a gated-out (never-cataloged)
    /// outcome: the quiet appLog line (fa24921 etiquette — file log, not
    /// console) plus the discovery-audit entry, classified by whether the
    /// content sniff or ffprobe did the rejecting — or by neither (GH #435):
    /// a file that was gone before its probe is audited as gone, a file that
    /// could not be read (or timed out) before ffprobe launched as not probed,
    /// and a probe the scan was stopped before judging as nothing at all.
    /// "ffprobe could not identify" is said only of a file ffprobe was asked
    /// (`outcome.ffprobeRan`, the process runner's evidence).
    /// Every class here is for files whose extension can't vouch for them —
    /// that is what "gated" means; a known-extension file never arrives.
    ///
    /// - Parameter gatedLog: when the caller runs inside a probe group, the
    ///   line goes through the run's GatedOutcomeLogBatcher (GH #163: same
    ///   text, batched writes off the main actor). Nil (default) writes
    ///   straight to appLog as before — for one-off callers and tests.
    func recordGatedOutcome(_ outcome: ProbeOutcome, audit: DiscoveryAuditCollector?,
                            gatedLog: GatedOutcomeLogBatcher? = nil) {
        let line: String
        if outcome.probeCancelled {
            // Never judged: a line so the file has a trail, no audit class.
            line = "NOT CATALOGED — the scan was stopped before this file was probed: \(outcome.fullPath)"
        } else if outcome.stillBeingWritten {
            line = "SKIPPED — \(ScanWriteInProgress.skipWords): \(outcome.fullPath)"
            audit?.stillBeingWritten(path: outcome.fullPath)
        } else if outcome.fileNotFound {
            line = "NOT CATALOGED — extension can't vouch for it and it was gone before it could be probed (ffprobe never ran): \(outcome.fullPath)"
            audit?.goneBeforeProbeNoKnownExtension(path: outcome.fullPath)
        } else if outcome.sniffRejected {
            line = "NOT CATALOGED — no media signature in file header (ffprobe skipped): \(outcome.fullPath)"
            audit?.sniffRejected(path: outcome.fullPath)
        } else if outcome.ffprobeRan {
            line = "NOT CATALOGED — extension can't vouch for it and ffprobe could not identify as media: \(outcome.fullPath)"
            audit?.probeRejected(path: outcome.fullPath)
        } else {
            // Review 12/04 R1: unreadable, or timed out before ffprobe was
            // launched. ffprobe was never asked, so it rejected nothing.
            let why = outcome.probe.isPlayable.isEmpty ? "no verdict" : outcome.probe.isPlayable
            line = "NOT CATALOGED — extension can't vouch for it and it could not be probed (\(why); ffprobe never ran): \(outcome.fullPath)"
            audit?.notProbedNoKnownExtension(path: outcome.fullPath, why: why)
        }
        if let gatedLog {
            gatedLog.append(line)
        } else {
            appLog.write(line)
        }
    }

    /// Probe a pre-discovered file list (from a checkpoint). Skips the walk
    /// phase entirely — MetadataCache handles skipping already-probed files.
    func runResumedProbeGroup(
        target: CatalogScanTarget,
        filePaths: [String],
        root: String,
        volName: String,
        rootIsNetwork: Bool,
        ramMountPoint: String?,
        keepalive: VolumeKeepalive?,
        skipChecksums: Bool,
        audit: DiscoveryAuditCollector? = nil
    ) async -> (records: [VideoRecord], discovered: Int, completed: Int) {
        let probesLimit = effectiveProbesPerVolume
        let sem = AsyncSemaphore(limit: probesLimit)
        let totalFiles = filePaths.count
        // Sniff-gate exemption — same per-target context as
        // runTargetProbeGroup (see the comment there).
        let catalogedPaths = Set(records.lazy
            .map(\.fullPath)
            .filter { PathScope.contains($0, within: root) })
        // Counter-integrity stamp — same contract as runTargetProbeGroup.
        let scanGen = dashboard.scanGeneration

        let ctx = ProbeDrainContext(
            target: target,
            volName: volName,
            keepalive: keepalive,
            audit: audit,
            knownMediaExtensions: videoExtensions.union(audioExtensions),
            abortAfter: rootIsNetwork ? 100 : 50,
            gatedLog: GatedOutcomeLogBatcher(sink: probeGroupGatedLogSink ?? appLog)
        )
        var state = ProbeDrainState()

        target.filesFound = totalFiles
        // Resumed scans have no walk: the checkpoint list IS the final
        // denominator, so the row starts with isWalking=false and a known
        // total (the pre-fix row stayed isWalking=true forever and showed
        // the walking treatment for the whole resume).
        dashboard.beginVolumeWalk(volumeRoot: root, volumeName: volName,
                                  generation: scanGen, knownTotal: totalFiles)

        // GH #163 — same bounded-live-children shape as runTargetProbeGroup.
        // The checkpoint list is already in memory, so "pending" is simply
        // an index into it.
        let liveBound = Self.probeGroupLiveChildBound(probesLimit: probesLimit)
        let completions = ProbeChildCompletionCounter()
        var live = 0
        var nextIndex = 0

        await withTaskGroup(of: ProbeOutcome.self) { probeGroup in
            // Discovery increments for the WHOLE list, strictly before any
            // enqueue — same invariant (completed ≤ discovered) and same
            // published counts as before, when every path was enqueued
            // up front.
            for _ in filePaths {
                dashboard.recordFileDiscovered(volumeRoot: root, generation: scanGen)
            }
            // Publish the final discovered total for this root right away.
            dashboard.markVolumeWalkComplete(volumeRoot: root, totalFiles: totalFiles, generation: scanGen)

            // Fill to the bound.
            while nextIndex < filePaths.count, live < liveBound {
                if Task.isCancelled { break }
                let url = URL(fileURLWithPath: filePaths[nextIndex])
                nextIndex += 1
                live += 1
                probeGroupLiveChildrenGauge?.observe(live)
                probeGroup.addTask { [self] in
                    await self.runProbeChild(
                        url: url, target: target, sem: sem, completions: completions,
                        volName: volName, root: root, rootIsNetwork: rootIsNetwork,
                        ramMountPoint: ramMountPoint, skipHashing: skipChecksums,
                        catalogedPaths: catalogedPaths, scanGeneration: scanGen)
                }
            }

            // Drain + refill — the same handler as the streaming path.
            while let outcome = await probeGroup.next() {
                live -= 1
                probeGroupLiveChildrenGauge?.observe(live)
                if await handleProbeOutcome(outcome, totalFiles: totalFiles, ctx: ctx, state: &state) {
                    probeGroup.cancelAll()
                    break
                }
                if nextIndex < filePaths.count, !Task.isCancelled {
                    let url = URL(fileURLWithPath: filePaths[nextIndex])
                    nextIndex += 1
                    live += 1
                    probeGroupLiveChildrenGauge?.observe(live)
                    probeGroup.addTask { [self] in
                        await self.runProbeChild(
                            url: url, target: target, sem: sem, completions: completions,
                            volName: volName, root: root, rootIsNetwork: rootIsNetwork,
                            ramMountPoint: ramMountPoint, skipHashing: skipChecksums,
                            catalogedPaths: catalogedPaths, scanGeneration: scanGen)
                    }
                }
            }
        }
        // Gated lines on disk before finalize writes its trailing lines.
        await ctx.gatedLog.finish()
        // Deterministic final flush — same contract as runTargetProbeGroup.
        dashboard.flushScanProgress()
        return (state.targetRecords, totalFiles, state.completedCount)
    }

    /// Walk a directory tree and yield video file URLs as they are discovered
    /// via an `AsyncStream<URL>`. The walker runs on a detached task so FileManager
    /// I/O doesn't block the cooperative pool. Consumers receive URLs one at a
    /// time and can begin probing long before the full walk completes.
    ///
    /// This is the network-friendly variant: a pure metadata walk over SMB can
    /// take 30-90 minutes on old HDDs, long enough for the remote to let the
    /// SMB session idle out. Interleaving content reads (probe) with directory
    /// enumeration keeps the session warm end-to-end.
    nonisolated func walkDirectoryStream(
        root: String,
        skipDirs: Set<String>,
        skipBundleExtensions: Set<String>,
        skipSmallFiles: Bool,
        probeExtensionless: Bool = false,
        scanAudioFiles: Bool = false,
        scanUnknownExtensions: Bool = false,
        videoOnlyCatalogScope: Bool = false,
        audit: DiscoveryAuditCollector? = nil,
        onDirectoryEntered: (@Sendable (_ currentDir: URL) -> Void)? = nil
    ) -> AsyncStream<URL> {
        FilesystemWalker.walkDirectoryStream(
            root: root,
            videoExtensions: videoExtensions,
            skipDirs: skipDirs,
            skipBundleExtensions: skipBundleExtensions,
            skipSmallFiles: skipSmallFiles,
            probeExtensionless: probeExtensionless,
            audioExtensions: audioExtensions,
            scanAudioFiles: scanAudioFiles,
            scanUnknownExtensions: scanUnknownExtensions,
            videoOnlyCatalogScope: videoOnlyCatalogScope,
            audit: audit,
            onDirectoryEntered: onDirectoryEntered
        )
    }

    /// Sentinel outcome for a probe the scan was stopped before judging:
    /// cancelled before it acquired a permit (the default), or `interrupted`
    /// while it ran (GH #435; `ffprobeRan` then carries the process runner's
    /// evidence). `probeCancelled` is what the drain reads — never a row,
    /// never a FAILED line, never an audit class.
    /// Pure off-actor producer — returns the Sendable carrier, never a
    /// VideoRecord. The task group consumes this.
    nonisolated func cancelledProbeOutcome(url: URL, interrupted: Bool = false, ffprobeRan: Bool = false) -> ProbeOutcome {
        var o = ProbeOutcome()
        o.filename            = url.lastPathComponent
        o.ext                 = url.pathExtension.uppercased()
        o.fullPath            = url.path
        o.directory           = url.deletingLastPathComponent().path
        o.probe.isPlayable    = "Cancelled"
        o.notes               = MachineNote.line(author: .scan, text: interrupted
            ? "Probe cancelled: the scan was stopped while this file was being probed"
            : "Probe cancelled before acquiring a concurrency permit")
        o.probe.streamTypeRaw = StreamType.ffprobeFailed.rawValue
        o.probeCancelled      = true
        o.ffprobeRan          = ffprobeRan
        return o
    }

    /// `@MainActor` VideoRecord shim over `cancelledProbeOutcome`. Retained for
    /// the probe-engine error-path tests and any single-record caller that
    /// wants a materialized record. The VideoRecord is constructed on the main
    /// actor (this method is actor-isolated), so the no-off-actor-construction
    /// invariant holds.
    func cancelledProbeRecord(url: URL) -> VideoRecord {
        let rec = VideoRecord()
        rec.apply(cancelledProbeOutcome(url: url))
        return rec
    }

    /// Wrapper that races probeFile against a timeout. If probeFile takes
    /// longer than probeTimeoutSeconds, returns a timed-out record so the
    /// scan can move past stuck network files.
    ///
    /// Even on timeout, the record carries filename + size so the
    /// VolumeComparer `(filename, size)` fallback can still match it against
    /// other volumes — without that, every timed-out file would be flagged as
    /// "unique to this volume" in Compare & Rescue.
    /// LOAD-BEARING SEAM — `@concurrent` keeps the per-file probe work off
    /// the main actor. Under Approachable Concurrency, `nonisolated async`
    /// alone runs on the caller's actor (main-actor `probeAndRecord`), which
    /// put the pre-race stat below on the main thread once per scanned file
    /// and starved the scan (2026-07-02, 14.5h RicksBackups crawl). Do not
    /// remove the attribute; the main-actor slice per file must stay
    /// lightweight bookkeeping only.
    // #if guard: the nightly CI's Xcode 16.4 (Swift 6.1) knows
    // `@concurrent` only as a deprecated alias of `@Sendable` and warns;
    // pre-6.2 a nonisolated async already runs off-actor.
    #if compiler(>=6.2)
    @concurrent
    #endif
    nonisolated func probeFileWithTimeoutOutcome(url: URL, prefetchToRAM: Bool = false, ramPath: String? = nil, skipHashing: Bool = false, scanRootPath: String? = nil, catalogedPaths: Set<String> = []) async -> ProbeOutcome {
        // Test seam (GH #163) — synthetic scans at scale, no ffprobe.
        if let stub = probeOutcomeStub { return await stub(url) }
        // Best-effort stat before the race. stat() is metadata-only and
        // usually fast even on SMB when content reads stall. We use this only
        // to populate the timeout record; probeFileOutcome re-fetches on its
        // own path for the success case.
        let preSize: Int64 = {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? Int64) ?? 0
        }()

        // The race: the probe against the clock (nil = the clock won). When the
        // clock wins the probe is cancelled (ProcessRunner SIGTERM → SIGKILL →
        // abandon bounds it, as before) and AWAITED for its evidence: whether
        // ffprobe was launched is counted even on a timeout (Codex 2026-11-05
        // re-review 2, P1: the old throwing group discarded it).
        let raced: (outcome: ProbeOutcome?, timedOut: Bool) = await withTaskGroup(of: ProbeOutcome?.self) { group in
            group.addTask {
                await self.probeFileOutcome(url: url, prefetchToRAM: prefetchToRAM, ramPath: ramPath, skipHashing: skipHashing, scanRootPath: scanRootPath, catalogedPaths: catalogedPaths)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: self.probeTimeoutSeconds * 1_000_000_000)
                return nil
            }
            guard let first = await group.next() else { return (nil, true) }
            if let outcome = first { group.cancelAll(); return (outcome, false) }
            group.cancelAll()
            let late = await group.next() ?? nil
            return (late, true)
        }
        if !raced.timedOut, let outcome = raced.outcome { return outcome }
        // Timeout fired before the probe completed. Pure value carrier —
        // the VideoRecord is built later at the main-actor drain point.
        var o = ProbeOutcome()
        o.filename            = url.lastPathComponent
        o.ext                 = url.pathExtension.uppercased()
        o.fullPath            = url.path
        o.directory           = url.deletingLastPathComponent().path
        o.sizeBytes           = preSize
        o.probe.isPlayable    = "Timed out"
        o.notes               = MachineNote.line(author: .scan, text: "File probe exceeded \(probeTimeoutSeconds)s — network I/O may be stalled")
        o.probe.streamTypeRaw = StreamType.ffprobeFailed.rawValue
        o.ffprobeRan          = raced.outcome?.ffprobeRan ?? false   // the process runner's evidence survives the timeout
        return o
    }

    /// `@MainActor` VideoRecord shim over `probeFileWithTimeoutOutcome`.
    /// Retained for the probe-engine timeout-regression tests; the scan
    /// pipeline calls the `…Outcome` core directly via `probeAndRecord`.
    func probeFileWithTimeout(url: URL, prefetchToRAM: Bool = false, ramPath: String? = nil, skipHashing: Bool = false, scanRootPath: String? = nil) async -> VideoRecord {
        let outcome = await probeFileWithTimeoutOutcome(url: url, prefetchToRAM: prefetchToRAM, ramPath: ramPath, skipHashing: skipHashing, scanRootPath: scanRootPath)
        let rec = VideoRecord()
        rec.apply(outcome)
        return rec
    }

    /// Probe a single file and return a populated `VideoRecord`.
    ///
    /// `@MainActor` shim over the nonisolated `reprobeFileOutcome` entry
    /// (ScanWriteInProgress.swift): the heavy work (settle wait, existence
    /// check, hashing, ffprobe subprocess, MXF fallback, caching) runs
    /// off-actor and yields a Sendable `ProbeOutcome`; the `VideoRecord` is
    /// materialized HERE, on the main actor. This is the single-file reprobe
    /// entry point used by TranscodeJob, ReformatJob, TrimJob, CleanupJob,
    /// BalanceAudioJob, RebuildAudioJob, MediaRepairJob, Link Repaired Copy,
    /// Find Missing Audio and TriageView's Import (all `@MainActor`) — and by
    /// the probe-engine tests. The scan pipeline does NOT call this; it
    /// consumes the carrier from the core directly (see `probeAndRecord`).
    ///
    /// A file the caller just wrote is WAITED for, never skipped (codex P1,
    /// 2026-10-17): the scan's "still being written" rule belongs to the
    /// scan. Only a file still changing after the bounded wait yields the
    /// skipped record (ffprobeFailed, "Still being written") — callers that
    /// want the typed fact use `reprobeFileOutcome` directly.
    func probeFile(url: URL, prefetchToRAM: Bool = false, ramPath: String? = nil, skipHashing: Bool = false, scanRootPath: String? = nil) async -> VideoRecord {
        let reprobe = await reprobeFileOutcome(url: url, prefetchToRAM: prefetchToRAM, ramPath: ramPath, skipHashing: skipHashing, scanRootPath: scanRootPath)
        let rec = VideoRecord()
        rec.apply(reprobe.outcome)
        return rec
    }

    /// Probe a single file and return a Sendable `ProbeOutcome`.
    /// If prefetchToRAM is true and ramPath is available, copies the first 10MB
    /// to the RAM disk so ffprobe reads at memory speed instead of network speed.
    ///
    /// Pure off-actor producer: EVERY return path yields a `ProbeOutcome` value
    /// (the not-found sentinel, the cache-hit carrier from `MetadataCache.lookup`,
    /// and the probe-success/fallback carrier). No `VideoRecord` is constructed
    /// here — that now happens only at the main-actor drain points and the
    /// `@MainActor` shims. This is what closes the off-actor reference-mutation
    /// hole: the whole probe stage trafficks in Sendable values.
    /// LOAD-BEARING SEAM — `@concurrent` for the same reason as
    /// `probeFileWithTimeoutOutcome`: the parallel-scan path
    /// (`probeAndRecord` with useTimeout=false) and the @MainActor shims
    /// call this directly from the main actor, and without the attribute
    /// the existence check, attributes fetch, cache lookup, sniff, and
    /// partial-MD5 hash all ran on the main thread per file.
    // #if guard: see probeFileWithTimeoutOutcome above.
    #if compiler(>=6.2)
    @concurrent
    #endif
    /// `skipIfStillBeingWritten` is the SCAN rule (ScanWriteInProgress):
    /// true from the scan pipeline (the default); false from
    /// `reprobeFileOutcome`, which has already waited for the file.
    nonisolated func probeFileOutcome(url: URL, prefetchToRAM: Bool = false, ramPath: String? = nil, skipHashing: Bool = false, scanRootPath: String? = nil, catalogedPaths: Set<String> = [], skipIfStillBeingWritten: Bool = true) async -> ProbeOutcome {
        // Test seam (GH #163) — synthetic scans at scale, no ffprobe.
        if let stub = probeOutcomeStub { return await stub(url) }
        let fm = FileManager.default
        let path = url.path

        // Quick existence check — on network volumes, files discovered during
        // the walk phase can vanish by the time we probe (symlinks, aliases,
        // unmounted subdirs). Skip immediately rather than wasting time on
        // ffprobe which will also fail.
        //
        // This is a true per-file existence question, so we use
        // `FileManager.fileExists` directly rather than VolumeReachability.
        // VolumeReachability answers "is the VOLUME mounted?" — a single bit
        // shared by every file on the mount — which is the wrong granularity
        // here. Using it caused per-file existence misses to overwrite the
        // cached mount bit and flicker the catalog UI (italics flicker bug).
        // stat(2), not `fileExists`: Foundation says false for an EXISTING
        // file whose parent lost search permission (EACCES) or whose volume
        // errors (EIO) — only ENOENT/ENOTDIR is absence (Codex 2026-11-05
        // re-review 2, P0: "Gone, zero errors" for a file still there).
        let firstStat: ScanFileStat
        switch ScanFileStat.read(path: path) {
        case .present(let stat):
            firstStat = stat
        case .gone:
            var o = ProbeOutcome()
            o.filename            = url.lastPathComponent
            o.ext                 = url.pathExtension.uppercased()
            o.fullPath            = path
            o.directory           = url.deletingLastPathComponent().path
            o.probe.streamTypeRaw = StreamType.ffprobeFailed.rawValue
            o.probe.isPlayable    = "File not found"
            o.notes               = MachineNote.line(author: .scan, text: "File was discovered during scan but is no longer accessible")
            o.fileNotFound        = true          // gone before the probe: never "ffprobed", never an ffprobe failure
            return o
        case .inaccessible(let code):
            // Present (or unknowable) but unreadable: an error with its reason, never "Gone".
            return Self.notAccessibleOutcome(url: url, errno: code, ffprobeRan: false, when: "ffprobe skipped")
        }

        // Get file attributes for cache key and record population
        let attrs = try? fm.attributesOfItem(atPath: path)
        let fileSize = (attrs?[.size] as? Int64) ?? 0
        let modDate = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
        // The two stats of the write-in-progress rule come from the SAME
        // source (stat(2), nanosecond mtime): Foundation's modificationDate
        // is coarser, and a before/after pair from different sources reads
        // every file as "changed under the probe".
        let before = firstStat

        // Still being written? (Verify Catalog bug 3, 2026-10-17.) An mtime
        // inside the settle window is judged BEFORE the cache can vouch
        // for the file; the second stat follows ffprobe below. Scan only —
        // a reprobe has waited for the file instead (codex P1).
        if skipIfStillBeingWritten, let why = writeInProgressReason(path: path, before: before, afterProbe: false) {
            return ScanWriteInProgress.skippedOutcome(url: url, stat: before, why: why)
        }

        // Check SQLite cache first — skip ffprobe if file unchanged.
        // Always refresh scanContext on cache hits so provenance (scan host,
        // mount type, volume UUID, remote server) reflects the current scan
        // and legacy records backfill naturally on rescan. The capture is two
        // syscalls — cheap even when multiplied across thousands of hits.
        if var cached = metadataCache.lookup(path: path, fileSize: fileSize, modDate: modDate) {
            cached.wasCacheHit = true
            cached.scanContext = ScanContext.capture(for: url, scanRootPath: scanRootPath)
            cached.identityStamp = FileIdentityStamp.capture(path: path)   // GH #434
            return cached
        }

        // Magic-byte sniff gate (discovery-completeness, 2026-07-02): a file
        // whose extension can't vouch for it (none, or unrecognized) must
        // show a media signature in its first bytes before we pay for an
        // ffprobe subprocess. Placement matters:
        //   * AFTER the existence check + cache lookup — vanished files keep
        //     producing the "File not found" trail the unmount-abort
        //     accounting depends on, and previously-identified media skips
        //     both sniff and ffprobe via the cache;
        //   * BEFORE hashing/prefetch/ffprobe — junk costs a 264-byte read,
        //     not a 64 KB hash + subprocess.
        // `.unreadable` deliberately falls THROUGH to ffprobe: the sniff only
        // ever rejects on evidence, never on an I/O hiccup.
        // Cataloged-path exemption (QA 2026-07-02): a path that already has
        // a catalog record skips the gate entirely — ffprobe once vouched
        // for it, and a 264-byte sniff must never overrule that verdict and
        // feed the prune chain. ffprobe re-judges it below.
        let extLower = url.pathExtension.lowercased()
        if MediaSignatures.needsSniff(pathExtension: extLower,
                                      videoExtensions: videoExtensions,
                                      audioExtensions: audioExtensions),
           !catalogedPaths.contains(path),
           case .noMediaSignature = MediaSignatures.sniff(path: path) {
            var o = ProbeOutcome()
            o.filename            = url.lastPathComponent
            o.ext                 = url.pathExtension.uppercased()
            o.fullPath            = path
            o.directory           = url.deletingLastPathComponent().path
            o.sizeBytes           = fileSize
            o.size                = Formatting.humanSize(fileSize)
            o.probe.isPlayable    = "No media signature"
            o.notes               = MachineNote.line(author: .scan, text: "Content sniff found no media container signature in the file header — ffprobe skipped")
            o.probe.streamTypeRaw = StreamType.ffprobeFailed.rawValue
            o.sniffRejected       = true
            return o
        }

        // Identity, size, dates and the two scan hashes (ScanWriteInProgress.swift).
        var outcome = scanTimeFields(url: url, attrs: attrs, fileSize: fileSize, skipHashing: skipHashing)

        // Prefetch file header to RAM disk for fast ffprobe
        let (probeURL, tempFile) = await prefetchIfNeeded(
            url: url,
            fileSize: fileSize,
            prefetchToRAM: prefetchToRAM,
            ramPath: ramPath
        )
        defer { if let tmp = tempFile { try? fm.removeItem(at: tmp) } }

        // The subprocess gets its own deadline equal to the probe timeout.
        // The task-group race in probeFileWithTimeout alone cannot bound a
        // stuck ffprobe: throwing out of a task group still AWAITS child
        // cleanup, and cancellation only SIGTERMs the child — a process
        // wedged in uninterruptible I/O on a dead volume never exits, so the
        // group (and the whole scan) used to hang forever. The deadline
        // escalates SIGTERM → SIGKILL → abandon inside ProcessRunner, making
        // the blocking work itself bounded.
        let probeResult = await CombineVerifier.runFFProbeDetailed(
            url: probeURL,
            ffprobePath: ffprobePath,
            timeoutSeconds: Double(probeTimeoutSeconds)
        )
        let stderrTrimmed = probeResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        // The one place ffprobe runs in the scan path: the evidence the
        // "ffprobed" card counts (ScanTileTally) is the process runner's own
        // `launched` — a tool path that cannot start is not an execution
        // (Codex 2026-11-05 P0), whatever the verdict below.
        outcome.ffprobeRan = probeResult.launched

        // The second stat: a row is built only from a file that did not
        // change under the probe (bug 3). Never cached — the next scan looks.
        // If ffprobe DID run on it, that execution still counts. A stat that
        // fails for a reason other than absence is an error, not a skip
        // (Codex 2026-11-05 re-review 3, P0).
        if skipIfStillBeingWritten {
            switch afterProbeCheck(path: path, before: before) {
            case .clean:
                break
            case .skip(let why):
                return ScanWriteInProgress.skippedOutcome(url: url, stat: before, why: why, ffprobeRan: probeResult.launched)
            case .inaccessible(let code):
                return Self.notAccessibleOutcome(url: url, errno: code, ffprobeRan: probeResult.launched, when: "after ffprobe ran")
            }
        }

        ScanEngine.applyProbeOrFallback(outcome: &outcome, url: url, path: path,
                                        probe: probeResult.output, stderrTrimmed: stderrTrimmed,
                                        stderrWasLossy: probeResult.stderrWasLossy)

        // Cache the result — but don't cache ffprobe failures, so future runs
        // with improved fallback parsers can retry them.
        if outcome.probe.streamTypeRaw != StreamType.ffprobeFailed.rawValue {
            metadataCache.store(outcome: outcome, fileSize: fileSize, modDate: modDate)
        }

        // Stamp scan-time provenance. Done after caching so the SQLite cache
        // schema stays stable — scanContext lives in catalog.json only and is
        // recaptured fresh on every scan.
        outcome.scanContext = ScanContext.capture(for: url, scanRootPath: scanRootPath)
        // GH #434: the file this probe saw, so the merge can prove a stored
        // whole-file digest still describes it (open + fstat + fgetattrlist
        // + stat: four syscalls, no data read; ~10 µs local, one round trip
        // on SMB — against a full re-read of the file when it is missing).
        outcome.identityStamp = FileIdentityStamp.capture(path: path)
        return outcome
    }

    /// If prefetchToRAM is enabled and a RAM path is available, copy the
    /// file's header to the RAM disk and return the staged URL (plus a temp
    /// file for later cleanup). Falls back to the original URL on failure.
    /// Retries up to 3 times with exponential backoff on network volumes.
    nonisolated func prefetchIfNeeded(
        url: URL,
        fileSize: Int64,
        prefetchToRAM: Bool,
        ramPath: String?
    ) async -> (probeURL: URL, tempFile: URL?) {
        guard prefetchToRAM, let rp = ramPath else { return (url, nil) }
        let prefetchStart = CFAbsoluteTimeGetCurrent()
        let tmpName = "\(UUID().uuidString)_\(url.lastPathComponent)"
        let tmpURL = URL(fileURLWithPath: rp).appendingPathComponent(tmpName)

        let backoffSeconds: [UInt64] = [1, 3, 9]
        var succeeded = false

        for attempt in 0...backoffSeconds.count {
            if prefetchHeader(from: url, to: tmpURL, bytes: prefetchBytes) {
                succeeded = true
                break
            }
            if attempt < backoffSeconds.count {
                if !VolumeReachability.isReachable(path: url.deletingLastPathComponent().path) {
                    break
                }
                try? await Task.sleep(nanoseconds: backoffSeconds[attempt] * 1_000_000_000)
            }
        }

        guard succeeded else { return (url, nil) }

        let elapsed = CFAbsoluteTimeGetCurrent() - prefetchStart
        let mbCopied = Double(min(prefetchBytes, Int(fileSize))) / (1024.0 * 1024.0)
        await MainActor.run { [elapsed, mbCopied] in
            self.dashboard.recordNetworkPrefetch(megabytesCopied: mbCopied, seconds: elapsed)
        }
        return (tmpURL, tmpURL)
    }

    /// Copy the first N bytes of a file to a destination. Used to prefetch
    /// network file headers to RAM disk for fast ffprobe access.
    nonisolated func prefetchHeader(from src: URL, to dst: URL, bytes: Int) -> Bool {
        // Use read() instead of mmap() — mmap on network files can SIGBUS
        // if the remote volume becomes unreachable mid-read.
        let fd = open(src.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var sb = stat()
        guard fstat(fd, &sb) == 0 else { return false }
        let readLen = min(bytes, Int(sb.st_size))
        guard readLen > 0 else { return false }

        // Read into buffer then write to RAM disk
        let buf = UnsafeMutableRawPointer.allocate(byteCount: readLen, alignment: 16)
        defer { buf.deallocate() }

        var totalRead = 0
        while totalRead < readLen {
            let n = read(fd, buf.advanced(by: totalRead), readLen - totalRead)
            if n <= 0 { break }
            totalRead += n
        }
        guard totalRead > 0 else { return false }

        let data = Data(bytesNoCopy: buf, count: totalRead, deallocator: .none)
        do {
            try data.write(to: dst)
            return true
        } catch {
            return false
        }
    }
}

/// How a probe group's directory walk ended (GH #164: one value, not two
/// Bools). Only a `.complete` walk may leave a resumable checkpoint; only an
/// `.aborted` one skips the drain (the unmount abort already cancelled the
/// children). ≈ a C++ `enum class` with a helper member function.
enum ProbeWalkEnd: String, Sendable, CustomStringConvertible {
    /// The stream ended with every directory read.
    case complete
    /// The consecutive-failure abort fired during the walk.
    case aborted
    /// The task was cancelled (Stop) before or during the walk.
    case cancelled

    /// A complete-looking end on a cancelled task is a cancel: the stream's
    /// iterator returns nil on cancellation, indistinguishable from the end.
    func seeing(cancelled: Bool) -> ProbeWalkEnd {
        self == .complete && cancelled ? .cancelled : self
    }

    var description: String { rawValue }
}
