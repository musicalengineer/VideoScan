import Foundation

extension VideoScanModel {

    // MARK: - Combine

    /// All correlated pairs (video record is always first in tuple)
    var correlatedPairs: [(video: VideoRecord, audio: VideoRecord)] {
        var seen = Set<UUID>()
        var pairs: [(VideoRecord, VideoRecord)] = []
        for rec in records {
            guard let partner = rec.pairedWith, !seen.contains(rec.id) else { continue }
            seen.insert(rec.id)
            seen.insert(partner.id)
            let v = rec.streamType == .videoOnly ? rec : partner
            let a = rec.streamType == .audioOnly ? rec : partner
            pairs.append((v, a))
        }
        return pairs
    }

    func combineSelectedPairs(_ pairs: [(video: VideoRecord, audio: VideoRecord)], outputFolder: URL, technique: CombineJobStatus.CombineTechnique = .streamCopy, maxConcurrency: Int? = nil) {
        guard !pairs.isEmpty else {
            log("No pairs selected to combine.")
            return
        }
        // High-level narration to videoscan.log — per-pair detail goes to
        // the dashboard log via the existing `log(...)` calls below.
        // Combine's START/OUTCOME granularity is the BATCH, not the pair:
        // an overnight run of hundreds of pairs must not flood the file
        // log (verb format matches the MFO summary lines — see
        // MediaFileOperationsCenter.startSummaryLine).
        appLog.write("combine: \(pairs.count) pair(s) — \(technique.rawValue) → \(outputFolder.lastPathComponent)")
        combineAllPairsInternal(pairs: pairs, outputFolder: outputFolder, technique: technique, maxConcurrency: maxConcurrency)
    }


    // MARK: - Combine helpers

    /// Mount the RAM disk for combine temp buffering. Returns the base URL to
    /// use (RAM disk if mounted, otherwise the system temp dir) and a flag.
    func mountCombineRAMDisk() async -> (tempBase: URL, hasRAMDisk: Bool) {
        let combineDiskMB = perfSettings.ramDiskGB * 1024
        let hasRAMDisk = await ramDisk.mount(sizeMB: combineDiskMB)
        let ramMountPoint = await ramDisk.mountPoint
        if hasRAMDisk, let mp = ramMountPoint {
            log("  RAM disk mounted at \(mp) (\(perfSettings.ramDiskGB) GB)")
            return (URL(fileURLWithPath: mp), true)
        }
        return (FileManager.default.temporaryDirectory, false)
    }

    /// Buffer a single network-side file to the combine temp dir.
    /// Returns the local URL to pass to ffmpeg.
    func bufferCombineSource(
        kind: String,
        from remotePath: String,
        to destination: URL,
        hasRAMDisk: Bool
    ) async throws -> URL {
        await MainActor.run {
            self.log("    Buffering \(kind) to \(hasRAMDisk ? "RAM disk" : "temp")...")
        }
        try await CombineVerifier.bufferedCopy(from: URL(fileURLWithPath: remotePath), to: destination)
        return destination
    }

    /// Copy network-backed inputs to `tempBase` and return the local paths to use.
    /// Creates (and marks for cleanup) a dedicated temp dir only when needed.
    func stageCombineInputs(
        videoPath: String,
        videoFilename: String,
        audioPath: String,
        audioFilename: String,
        tempBase: URL,
        hasRAMDisk: Bool
    ) async throws -> (video: URL, audio: URL, tempDir: URL?) {
        let isNetwork = CombineTestSeams.isNetworkPath ?? { CombineVerifier.isNetworkPath($0) }
        let videoIsNetwork = isNetwork(videoPath)
        let audioIsNetwork = isNetwork(audioPath)
        guard videoIsNetwork || audioIsNetwork else {
            return (URL(fileURLWithPath: videoPath), URL(fileURLWithPath: audioPath), nil)
        }
        let tempDir = tempBase.appendingPathComponent("VS_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var localVideo = URL(fileURLWithPath: videoPath)
        var localAudio = URL(fileURLWithPath: audioPath)
        do {
            if videoIsNetwork {
                localVideo = try await bufferCombineSource(
                    kind: "video", from: videoPath,
                    to: tempDir.appendingPathComponent(videoFilename),
                    hasRAMDisk: hasRAMDisk
                )
            }
            if audioIsNetwork {
                localAudio = try await bufferCombineSource(
                    kind: "audio", from: audioPath,
                    to: tempDir.appendingPathComponent(audioFilename),
                    hasRAMDisk: hasRAMDisk
                )
            }
        } catch {
            // A failed buffer step used to leak this dir (and any copy
            // already in it) on the RAM disk / temp. Remove ONLY the dir
            // this call just created, then report the original error.
            removeCombineTempDir(tempDir)
            throw error
        }
        return (localVideo, localAudio, tempDir)
    }

    /// What the catalog knows about combined outputs already in one output
    /// folder. Built with ONE pass over the catalog per BATCH (never per
    /// pair, never in a view body).
    struct CombineOutputIndex: Sendable, Equatable {
        /// pair group → the output combined from it (first seen).
        var byGroup: [UUID: String] = [:]
        /// standardized output path → the pair group it was combined from.
        /// Only records WITH a combinedFromPairID appear; a file absent
        /// from this map has unknown provenance.
        var ownerByPath: [String: UUID] = [:]
    }

    static func combineOutputIndex(records: [VideoRecord], outputFolder: URL) -> CombineOutputIndex {
        let folder = outputFolder.standardizedFileURL.path
        var index = CombineOutputIndex()
        for rec in records {
            guard let group = rec.combinedFromPairID else { continue }
            // Cheap string compare first; standardize only a near miss
            // (trailing slash, "..") — keeps a 100k catalog pass cheap.
            let dir = rec.directory
            guard dir == folder
                    || URL(fileURLWithPath: dir).standardizedFileURL.path == folder
            else { continue }
            if index.byGroup[group] == nil { index.byGroup[group] = rec.fullPath }
            index.ownerByPath[URL(fileURLWithPath: rec.fullPath).standardizedFileURL.path] = group
        }
        return index
    }

    /// pair group → this pair's already-catalogued output in `outputFolder`.
    static func priorCombinedOutputs(records: [VideoRecord], outputFolder: URL) -> [UUID: String] {
        combineOutputIndex(records: records, outputFolder: outputFolder).byGroup
    }

    enum CombineSkipDecision: Equatable {
        /// Nothing there (or only outputs PROVEN to be other pairs') — make it.
        case proceed
        /// This pair's catalogued output is still on disk.
        case skipAlreadyCombined(path: String)
        /// A file with this pair's output name exists and the catalog can't
        /// prove it came from a DIFFERENT pair — assume it is this pair's.
        case skipNameExists(path: String)
    }

    /// The skip rule (Manager ruling 2026-09-22, conservative — a re-run
    /// must never re-mux and publish " 2.mov" copies of what is already
    /// there): walk `<name>.mov`, `<name> 2.mov`, … while each exists.
    /// Skip unless EVERY existing one is proven (catalog combinedFromPairID,
    /// non-nil and ≠ this pair's group) to be another pair's output; only
    /// then proceed — and the publish lands beside them.
    static func combineSkipDecision(outURL: URL, priorOutputPath: String?, pairGroupID: UUID?,
                                    owners: [String: UUID],
                                    fileExists: (String) -> Bool) -> CombineSkipDecision {
        if let prior = priorOutputPath, fileExists(prior) { return .skipAlreadyCombined(path: prior) }
        for n in 1...200 {
            let candidate = n == 1 ? outURL : CombineOutputPublish.besideURL(for: outURL, attempt: n)
            let path = candidate.standardizedFileURL.path
            guard fileExists(path) else { return .proceed }
            guard let owner = owners[path], owner != pairGroupID else {
                return .skipNameExists(path: path)
            }
        }
        return .proceed
    }

    /// Process one video/audio pair end-to-end: skip rule, pause-gate,
    /// stage inputs, mux, clean up. Returns true on success or skip.
    ///
    /// `priorOutputPath` / `existingOutputOwners` come from the batch's
    /// `combineOutputIndex`; the skip decision (`combineSkipDecision`) is
    /// made BEFORE any staging or ffmpeg work. When the name appears while
    /// the pair runs, the publish still never overwrites (" 2.mov").
    func processCombinePair(
        video: VideoRecordSnapshot,
        audio: VideoRecordSnapshot,
        outputFolder: URL,
        tempBase: URL,
        hasRAMDisk: Bool,
        job: CombineJobTicket,
        priorOutputPath: String? = nil,
        existingOutputOwners: [String: UUID] = [:]
    ) async -> Bool {
        // The pair's inputs come from its ticket (fixed at enqueue); its row
        // is only ever written to, by id.
        let jobID = job.id
        if Task.isCancelled { return false }
        await combinePauseGate.waitIfPaused()
        await waitForJobPause(jobID)
        if Task.isCancelled { return false }

        let videoPath = video.fullPath
        let audioPath = audio.fullPath
        let videoFilename = video.filename
        let audioFilename = audio.filename
        let baseName = URL(fileURLWithPath: videoPath).deletingPathExtension().lastPathComponent
        let outName = "\(baseName)_combined.mov"
        let outURL = outputFolder.appendingPathComponent(outName)

        // Skip offline files (VolumeReachability avoids blocking on network timeouts)
        if !VolumeReachability.isReachable(path: videoPath) || !VolumeReachability.isReachable(path: audioPath) {
            await MainActor.run {
                self.settleCombinePair(jobID, .failed)
                self.log("  [\(self.dashboard.combineCompleted)/\(self.dashboard.combineTotal)] \(outName) — media offline, skipping")
            }
            return false
        }

        let decision = Self.combineSkipDecision(
            outURL: outURL, priorOutputPath: priorOutputPath, pairGroupID: video.pairGroupID,
            owners: existingOutputOwners, fileExists: { FileManager.default.fileExists(atPath: $0) })
        if decision != .proceed {
            let message: String
            switch decision {
            case .skipAlreadyCombined(let path):
                message = "\((path as NSString).lastPathComponent) — already combined from this pair, skipping"
            case .skipNameExists(let path):
                message = "\(outName) — skipped — \((path as NSString).lastPathComponent) already exists; not re-made"
            case .proceed:
                message = ""
            }
            await MainActor.run {
                self.settleCombinePair(jobID, .skipped)
                self.log("  [\(self.dashboard.combineCompleted)/\(self.dashboard.combineTotal)] \(message)")
            }
            return true
        }

        let technique = await resolveCombineTechnique(video: video, audio: audio, job: job)

        // The pair STARTS here, in one main-actor turn with Stop All's own
        // (GH #549): a Stop that came since the checks above has already
        // settled this row as Cancelled, and the pair must not then stage,
        // reserve a partial or launch ffmpeg only to be killed. Either this
        // turn runs first (the row is Buffering, Stop leaves it to report
        // its own outcome) or Stop's does (cancelled: return, nothing done).
        let started = await MainActor.run { () -> Bool in
            guard !Task.isCancelled else { return false }
            self.dashboard.combineCurrentFile = outName
            self.updateJobPhase(jobID, .buffering)
            self.log("  [\(self.dashboard.combineCompleted + 1)/\(self.dashboard.combineTotal)] \(outName) (\(technique.rawValue))")
            self.log("    Video: \(videoPath)")
            self.log("    Audio: \(audioPath)")
            return true
        }
        guard started else { return false }

        let staged: (video: URL, audio: URL, tempDir: URL?)
        do {
            staged = try await stageCombineInputs(
                videoPath: videoPath, videoFilename: videoFilename,
                audioPath: audioPath, audioFilename: audioFilename,
                tempBase: tempBase, hasRAMDisk: hasRAMDisk
            )
        } catch {
            // Stop All while the inputs were being buffered is Rick's stop,
            // not a failure of the pair.
            if Task.isCancelled {
                await cancelCombineJob(jobID, outName, "while buffering its inputs; nothing was muxed")
                return false
            }
            await MainActor.run {
                self.log("    ERROR buffering: \(error.localizedDescription)")
                self.settleCombinePair(jobID, .failed)
            }
            return false
        }

        return await runMuxAndVerify(
            staged: staged, outURL: outURL, outName: outName,
            technique: technique, video: video, audio: audio, job: job
        )
    }

    private func runMuxAndVerify(
        staged: (video: URL, audio: URL, tempDir: URL?),
        outURL: URL, outName: String,
        technique: CombineJobStatus.CombineTechnique,
        video: VideoRecordSnapshot, audio: VideoRecordSnapshot,
        job: CombineJobTicket
    ) async -> Bool {
        let jobID = job.id
        await MainActor.run { self.updateJobPhase(jobID, .muxing) }

        // What verify compares the output against. From the ticket, NEVER
        // read back from the display row (review round 2 of GH #373): a row
        // that had left the list yielded 0 here, CombineVerifier takes 0 as
        // "no expectation", and the output was published and catalogued
        // without its duration check.
        let duration = job.expectedDurationSeconds

        let logFn: @Sendable (String) -> Void = { [weak self] msg in
            DispatchQueue.main.async { self?.log(msg) }
        }
        // A progress tick for a row that has left the list is dropped
        // silently (the phase reports say so once; a tick would say it
        // twice a second).
        let progressFn: @Sendable (Double) -> Void = { [weak self] frac in
            DispatchQueue.main.async {
                self?.dashboard.updateCombineJob(jobID) { $0.progressFraction = frac }
            }
        }

        // ffmpeg never writes the final name: it writes a partial reserved
        // (O_EXCL) beside it, and only a verified partial is published.
        guard let partialURL = await reserveCombinePartial(
            for: outURL, outName: outName, tempDir: staged.tempDir, jobID: jobID
        ) else { return false }

        CombineTestSeams.beforeMux?(outURL, partialURL)
        let result = await CombineEngine.runFFMpeg(
            videoPath: staged.video.path,
            audioPath: staged.audio.path,
            outputPath: partialURL.path,
            technique: technique,
            durationSeconds: duration,
            onProgress: progressFn,
            stallThresholdSeconds: CombineTestSeams.muxStallThresholdSeconds,
            log: logFn
        )

        removeCombineTempDir(staged.tempDir)
        if !result.success || Task.isCancelled {
            removeCombinePartial(partialURL)
            // A watchdog stall is a known cause and is said first, whatever
            // came after it; otherwise a cancelled task is Rick's Stop All:
            // the pair did not fail, it was stopped (GH #549).
            if result.stallReason == nil, Task.isCancelled {
                await cancelCombineJob(jobID, outName, "during the mux; not published")
            } else {
                await failCombineJob(jobID, muxFailureLine(result, outName: outName))
            }
            return false
        }

        await MainActor.run {
            self.updateJobPhase(jobID, .verifying)
            self.log("    Verifying output…")
        }
        let verified = await CombineVerifier.verifyCombineOutput(
            url: partialURL, expectedDuration: duration,
            ffprobePath: ffprobePath, ffmpegPath: CombineEngine.ffmpegPath
        )
        if !verified.ok || Task.isCancelled {
            removeCombinePartial(partialURL)
            // Stopped before the publish: whatever verify said (a probe
            // killed by the stop reads as a verify failure), the pair was
            // stopped and nothing was published.
            if Task.isCancelled {
                await cancelCombineJob(jobID, outName, "before its output was published; not published")
            } else {
                await failCombineJob(jobID, "    ✗ VERIFY FAILED: \(outName) — \(verified.reason)")
            }
            return false
        }

        guard let publishedURL = await publishCombineOutput(
            partial: partialURL, as: outURL, outName: outName, jobID: jobID
        ) else { return false }

        // Build the Sendable spec off-actor; construct + stamp the
        // (non-Sendable) VideoRecord on the main actor at the insertion point.
        let combinedSpec = await buildCombinedRecord(
            outputURL: publishedURL, video: video, audio: audio, summary: verified.summary
        )
        await MainActor.run {
            self.settleCombinePair(jobID, .done)
            self.dashboard.updateCombineJob(jobID) { job in
                job.progressFraction = 1.0
                // The name actually published (may be "… 2.mov").
                job.outputFilename = publishedURL.lastPathComponent
                job.outputPath = publishedURL.path
                if let warning = verified.warning { job.warningMessage = warning }
            }
            if let warning = verified.warning { self.log("    ⚠ \(warning)") }
            self.log("    ✓ Verified: \(publishedURL.path) (\(verified.summary))")
            // Stop All's app-log line counted this pair "in flight being
            // stopped" and promised it would say how it ended: it was past
            // its last check, so it published (review of GH #549).
            if Task.isCancelled {
                appLog.write("combine: \(publishedURL.lastPathComponent) verified — published after the stop: \(publishedURL.path)")
            }
            if let spec = combinedSpec {
                let rec = VideoRecord()
                rec.apply(spec)
                self.records.append(rec)
                self.log("    → Added to catalog for Archive")
            }
        }
        return true
    }

    /// The console line for a mux that FAILED (its partial is already
    /// removed): a watchdog stall first — the watchdog kills ffmpeg without
    /// cancelling the batch — then an ffmpeg failure (its exit code logged).
    /// The user's Stop is not a failure and never comes here (`cancelCombineJob`).
    private func muxFailureLine(_ result: CombineEngine.CombineResult, outName: String) -> String {
        if let reason = result.stallReason {
            appLog.write("combine: \(outName) stalled — \(reason); partial removed")
            return "    ✗ STALLED: \(outName) — \(reason) — partial removed"
        }
        log("ffmpeg exit code \(result.exitCode)")
        return "    ✗ FAILED: \(outName)"
    }

    /// Reserve this run's partial beside `outURL` (O_EXCL). On failure the
    /// staging dir is removed and the job counted failed; returns nil.
    private func reserveCombinePartial(for outURL: URL, outName: String,
                                       tempDir: URL?, jobID: UUID) async -> URL? {
        do {
            return try CombineOutputPublish.reservePartial(for: outURL)
        } catch {
            removeCombineTempDir(tempDir)
            await failCombineJob(jobID, "    ✗ FAILED: \(outName) — \(error.localizedDescription)")
            return nil
        }
    }

    /// Publish a verified partial: atomic rename that never replaces an
    /// existing file ("… 2.mov" when the name is taken — logged). Returns
    /// the URL actually published, or nil after counting the job failed
    /// (the partial is removed; nothing else is touched).
    private func publishCombineOutput(partial: URL, as outURL: URL,
                                      outName: String, jobID: UUID) async -> URL? {
        let outcome: CombineOutputPublish.Outcome
        do {
            outcome = try CombineOutputPublish.publish(partial: partial.path, as: outURL)
        } catch {
            // NEVER delete a verified partial on a publish error — it may
            // be hours of work. Keep it and say exactly where it is.
            let kept = CombineOutputPublish.keepUnpublished(partial)
            appLog.write("combine: \(outName) finished but not published (\(error.localizedDescription)) — output kept at \(kept.path)")
            await failCombineJob(jobID, "    ✗ \(outName) — finished but not published: \(error.localizedDescription) — output kept at \(kept.path)")
            return nil
        }
        if case .publishedBeside(let beside, let kept, let reason) = outcome {
            log("    ⚠ \(reason) — kept it; published as \(beside.lastPathComponent)")
            appLog.write("combine: \(kept.path) already existed (kept) — published as \(beside.lastPathComponent)")
        }
        return outcome.url
    }

    /// Remove partials a crashed/killed earlier run left in the output
    /// folder (older than 24 h, exact partial pattern, regular files, not
    /// reserved by a running job of ANY kind — the one shared sweep,
    /// PartialFileNaming.sweepStale, which also writes each removal with its
    /// size to the app log). Directory I/O runs off the main actor; each
    /// removal is echoed to the Combine console here.
    func sweepStaleCombinePartials(in folder: URL) async {
        let result = await Task.detached(priority: .utility) {
            CombineOutputPublish.sweepStalePartials(in: folder)
        }.value
        for swept in result.removed {
            log("  combine: removed stale partial \(folder.path)/\(swept.name) (\(Formatting.humanSize(swept.sizeBytes)))")
        }
        for failure in result.errors {
            log("  ⚠ could not remove stale partial \(failure)")
        }
    }

    /// Count a pair as failed and say why (one line in the dashboard log).
    private func failCombineJob(_ jobID: UUID, _ message: String) async {
        await MainActor.run {
            self.settleCombinePair(jobID, .failed)
            self.log(message)
        }
    }

    /// A pair that was IN FLIGHT when Rick pressed Stop All has unwound:
    /// its row ends Stopped and it says so by name, in the console and in
    /// the app log. (`when` is where it was stopped; it claims nothing about
    /// the partial — a removal that failed has its own ⚠ line.) At most one
    /// app-log line per pair in flight at the stop — the batch's concurrency,
    /// never the queue's length: pairs that never started are one count in
    /// Stop All's own line.
    private func cancelCombineJob(_ jobID: UUID, _ outName: String, _ when: String) async {
        await MainActor.run {
            self.settleCombinePair(jobID, .cancelled)
            self.log("    ⏹ STOPPED: \(outName) — \(when)")
            appLog.write("combine: \(outName) stopped \(when)")
        }
    }

    /// A pair's OUTCOME goes to its row and the tallies through the one door
    /// (`DashboardState.settleCombineJob`: counted once; a row that has left
    /// the list moves no tally). A report for a row that is gone is said
    /// once per pair, as for a phase.
    @MainActor
    @discardableResult
    func settleCombinePair(_ id: UUID, _ outcome: CombineJobStatus.CombinePhase) -> DashboardState.CombineSettlement {
        let settlement = dashboard.settleCombineJob(id, as: outcome)
        if settlement == .rowGone { noteRowlessCombineReport(id, outcome) }
        return settlement
    }

    /// Said once per pair, not once per phase (it reports up to five).
    @MainActor
    private func noteRowlessCombineReport(_ id: UUID, _ phase: CombineJobStatus.CombinePhase) {
        guard dashboard.isFirstRowlessCombineReport(id) else { return }
        log("  combine: a pair still running has no row in the list any more (first report: \"\(phase.rawValue)\") — its row updates are dropped and it is not counted in this batch; its outcome is still logged here")
    }

    /// Remove the staging temp dir (our own VS_<uuid> dir, created by
    /// stageCombineInputs). A failure is logged, not swallowed.
    private func removeCombineTempDir(_ tempDir: URL?) {
        guard let tempDir else { return }
        do {
            try FileManager.default.removeItem(at: tempDir)
        } catch {
            log("    ⚠ could not remove staging dir \(tempDir.path): \(error.localizedDescription)")
        }
    }

    /// Remove the partial THIS run reserved — never a final name
    /// (CombineOutputPublish.removePartial refuses non-partials).
    private func removeCombinePartial(_ partial: URL) {
        do {
            try CombineOutputPublish.removePartial(partial)
        } catch {
            log("    ⚠ could not remove partial \(partial.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// A pair reports its phase to ITS row, found by the row's id (never
    /// by array position — see DashboardState, "A Combine row, by id"). A
    /// report for a row that is no longer in the list (cleared, or replaced
    /// by a new batch) is dropped and logged; it never lands on another row.
    ///
    /// An outcome (a terminal phase) goes through `settleCombinePair`, so it
    /// is counted, once. A STEP never reopens a row that has its outcome: a
    /// pair Stop All already settled as Cancelled may still report a step
    /// on its way out.
    @MainActor
    func updateJobPhase(_ id: UUID, _ phase: CombineJobStatus.CombinePhase) {
        if phase.isTerminal {
            settleCombinePair(id, phase)
            return
        }
        let found = dashboard.updateCombineJob(id) { job in
            guard !job.phase.isTerminal else { return }
            if phase == .buffering || phase == .muxing {
                job.startTime = job.startTime ?? Date()
            }
            job.phase = phase
        }
        if !found { noteRowlessCombineReport(id, phase) }
    }

    private func resolveCombineTechnique(video: VideoRecordSnapshot, audio: VideoRecordSnapshot, job: CombineJobTicket) async -> CombineJobStatus.CombineTechnique {
        // The technique asked for at enqueue (the ticket), not the row's:
        // a pair whose row is gone must not fall back to stream copy.
        let jobID = job.id
        var technique = job.technique

        if technique == .streamCopy {
            let check = CombineEngine.checkStreamCopyCompatibility(
                videoCodec: video.videoCodec.isEmpty ? nil : video.videoCodec,
                audioCodec: audio.audioCodec.isEmpty ? nil : audio.audioCodec
            )
            if !check.streamCopySafe {
                technique = .reencodeProRes
                await MainActor.run {
                    self.dashboard.updateCombineJob(jobID) { job in
                        job.technique = technique
                        job.warningMessage = check.warning
                    }
                    self.log("    ⚠ \(check.warning ?? "Codec incompatible") — auto-switching to ProRes re-encode")
                }
            }
        }
        return technique
    }

    @MainActor
    func toggleJobPause(_ id: UUID) {
        dashboard.updateCombineJob(id) { $0.isPaused.toggle() }
    }

    /// Build the Sendable spec for a successfully combined output file.
    /// Inherits the star rating from the source pair and links back via
    /// combinedFromPairID. Runs entirely off the main actor — it only produces
    /// the `CombinedRecordSpec` value; the `VideoRecord` itself is constructed
    /// and stamped on the @MainActor side (see runMuxAndVerify) via
    /// `VideoRecord.apply(spec)`. This keeps the non-Sendable VideoRecord off
    /// the actor boundary (Seam A of the VideoRecord-Sendable restructure).
    nonisolated func buildCombinedRecord(
        outputURL: URL, video: VideoRecordSnapshot, audio: VideoRecordSnapshot, summary: String
    ) async -> CombinedRecordSpec? {
        let (probe, _) = await CombineVerifier.runFFProbe(url: outputURL, ffprobePath: ffprobePath,
                                                          timeoutSeconds: CombineTestSeams.verifyToolTimeoutSeconds)
        guard let probe else { return nil }
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: outputURL.path)

        var spec = CombinedRecordSpec()
        spec.filename = outputURL.lastPathComponent
        spec.ext = outputURL.pathExtension.lowercased()
        spec.fullPath = outputURL.path
        spec.directory = outputURL.deletingLastPathComponent().path
        spec.container = probe.format?.format_name ?? "mov"
        spec.streamTypeRaw = StreamType.videoAndAudio.rawValue

        let bytes = (attrs?[.size] as? Int64) ?? Int64(probe.format?.size ?? "0") ?? 0
        spec.sizeBytes = bytes
        spec.size = Formatting.humanSize(bytes)

        let dur = Double(probe.format?.duration ?? "0") ?? 0
        spec.durationSeconds = dur
        spec.duration = Formatting.duration(dur)

        let streams = probe.streams ?? []
        if let vs = streams.first(where: { $0.codec_type == "video" }) {
            spec.videoCodec = vs.codec_name ?? ""
            if let w = vs.width, let h = vs.height { spec.resolution = "\(w)x\(h)" } else { spec.resolution = "" }
            spec.frameRate = vs.r_frame_rate ?? ""
            spec.videoBitrate = vs.bit_rate ?? ""
            spec.colorSpace = vs.color_space ?? ""
            spec.bitDepth = vs.bits_per_raw_sample ?? ""
            spec.scanType = vs.field_order ?? ""
        }
        if let as_ = streams.first(where: { $0.codec_type == "audio" }) {
            spec.audioCodec = as_.codec_name ?? ""
            spec.audioChannels = as_.channels.map(String.init) ?? ""
            spec.audioSampleRate = as_.sample_rate ?? ""
        }

        spec.totalBitrate = probe.format?.bit_rate ?? ""
        spec.isPlayable = "Yes"
        spec.notes = "Combined: \(summary)"

        let dateFmt = ISO8601DateFormatter()
        dateFmt.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        // Reject impossible / 2040-sentinel dates per DateValidation.swift.
        if let created = pfDateOrNilIfImpossible(attrs?[.creationDate] as? Date) {
            spec.dateCreatedRaw = created
            spec.dateCreated = dateFmt.string(from: created)
        }
        if let modified = pfDateOrNilIfImpossible(attrs?[.modificationDate] as? Date) {
            spec.dateModifiedRaw = modified
            spec.dateModified = dateFmt.string(from: modified)
        }

        spec.mediaDisposition = .unreviewed
        spec.archiveStage = .none
        // Newly-combined files start on the Workbench so the user can
        // spot-check them before promoting to the Archive. Without this,
        // every overnight Combine batch would silently sprinkle thousands
        // of new rows into the main Catalog with no way to distinguish
        // "I just made this" from "scanned six months ago".
        spec.lifecycleStage = .workbench
        spec.starRating = max(video.starRating, audio.starRating)
        spec.combinedFromPairID = video.pairGroupID

        return spec
    }

    func waitForJobPause(_ id: UUID) async {
        while await MainActor.run(body: {
            dashboard.combineJob(id)?.isPaused == true
        }) {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return }
        }
    }

    /// Emit the Combine Complete banner and clear the combine UI state.
    /// Only marks isCombining = false when all jobs (including appended ones) are done.
    @MainActor
    func logCombineSummary() {
        let allDone = dashboard.combineCompleted >= dashboard.combineTotal
        guard allDone else { return }
        let perfBlock = VideoScanModel.formatCombinePerfSummary(jobs: dashboard.combineJobs)
        self.log("""

        ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
          Combine Complete
        ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
          Succeeded: \(dashboard.combineSucceeded)
          Skipped:   \(dashboard.combineSkipped)
          Failed:    \(dashboard.combineFailed)\(perfBlock)
        ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
        """)
        // Terminal counterpart of the "combine: N pair(s) — …" START
        // line emitted in combineSelectedPairs (batch granularity).
        appLog.write("combine done: \(dashboard.combineTotal) pair(s) — \(dashboard.combineSucceeded) succeeded, \(dashboard.combineSkipped) skipped, \(dashboard.combineFailed) failed")
        isCombining = false
        dashboard.combineCurrentFile = ""
    }

    func combineAllPairsInternal(pairs: [(video: VideoRecord, audio: VideoRecord)], outputFolder: URL, technique: CombineJobStatus.CombineTechnique = .streamCopy, maxConcurrency: Int? = nil) {
        let (pairs, capInfo) = Self.applyTestPairCap(pairs)
        if let info = capInfo {
            log("  [UI TEST] VS_COMBINE_LIMIT_N=\(info.cap) — capping \(info.original) → \(info.cap) pairs")
        }
        let appending = isCombining

        // First filter: drop pairs already in flight from a prior call.
        let dedupedPairs: [(video: VideoRecord, audio: VideoRecord)]
        if appending {
            let activeOutputs = Set(dashboard.combineJobs
                .filter { !$0.phase.isTerminal }
                .map { $0.outputFilename })
            dedupedPairs = pairs.filter { pair in
                let baseName = URL(fileURLWithPath: pair.video.fullPath).deletingPathExtension().lastPathComponent
                let outName = "\(baseName)_combined.mov"
                if activeOutputs.contains(outName) {
                    log("  ⚠ \(outName) already in progress, skipping")
                    return false
                }
                return true
            }
            guard !dedupedPairs.isEmpty else {
                log("All selected pairs are already in progress.")
                return
            }
        } else {
            dedupedPairs = pairs
        }

        // Second filter: substitute offline sources with reachable UMID
        // copies where possible, and drop pairs that can't run at all.
        // Logs every decision so the user sees exactly what's being
        // swapped or skipped — important for trust in an overnight run.
        let plan = prepareCombineBatch(pairs: dedupedPairs)
        for item in plan.substituted {
            if item.videoSubstituted {
                log("  [SUBSTITUTE video] \(item.originalVideo.fullPath)")
                log("                  →  \(item.resolvedVideo.fullPath)")
            }
            if item.audioSubstituted {
                log("  [SUBSTITUTE audio] \(item.originalAudio.fullPath)")
                log("                  →  \(item.resolvedAudio.fullPath)")
            }
        }
        for item in plan.blocked {
            log("  [BLOCKED] \(item.originalVideo.filename) + \(item.originalAudio.filename) — \(item.blockReason ?? "unknown")")
        }
        let filteredPairs: [(video: VideoRecord, audio: VideoRecord)] =
            plan.runnable.map { ($0.resolvedVideo, $0.resolvedAudio) }
        guard !filteredPairs.isEmpty else {
            log("No pairs runnable after substitution check — see [BLOCKED] entries above.")
            return
        }

        if appending {
            dashboard.combineTotal += filteredPairs.count
        } else {
            isCombining = true
            dashboard.resetForCombine(total: filteredPairs.count)
        }

        for pair in filteredPairs {
            let baseName = URL(fileURLWithPath: pair.video.fullPath).deletingPathExtension().lastPathComponent
            let outName = "\(baseName)_combined.mov"
            dashboard.combineJobs.append(CombineJobStatus(
                videoFilename: pair.video.filename,
                audioFilename: pair.audio.filename,
                outputFilename: outName,
                outputPath: outputFolder.appendingPathComponent(outName).path,
                videoSizeBytes: pair.video.sizeBytes,
                audioSizeBytes: pair.audio.sizeBytes,
                totalDurationSeconds: max(pair.video.durationSeconds, pair.audio.durationSeconds),
                videoOnline: VolumeReachability.isReachable(path: pair.video.fullPath),
                audioOnline: VolumeReachability.isReachable(path: pair.audio.fullPath),
                technique: technique
            ))
        }

        // Each task carries a ticket for its row (the rows just appended,
        // in pair order): the row's id — never a position, which a removal
        // would shift — and the pair's work inputs, fixed here, so a task
        // never reads its inputs back from a row that may be gone.
        // 40 bytes a pair, freed when the batch's task ends.
        let tickets = dashboard.combineJobs.suffix(filteredPairs.count).map(\.ticket)

        log("""

        ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
          \(appending ? "Adding" : "Combining") \(filteredPairs.count) pair\(filteredPairs.count == 1 ? "" : "s") → \(outputFolder.path)
        ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
        """)

        // Snapshot the pairs once on the main actor before crossing into
        // the Task / TaskGroup. VideoRecord is a class and would race;
        // VideoRecordSnapshot is Sendable so the TaskGroup body can
        // capture it freely.
        let snapshotPairs: [(video: VideoRecordSnapshot, audio: VideoRecordSnapshot)] =
            filteredPairs.map { (video: $0.video.snapshot(), audio: $0.audio.snapshot()) }
        // One catalog pass per batch: which pairs already have a combined
        // output in this folder (the only valid reason to skip a pair).
        let outputIndex = Self.combineOutputIndex(records: records, outputFolder: outputFolder)

        let batchID = UUID()
        let newTask = Task {
            await sweepStaleCombinePartials(in: outputFolder)
            let (tempBase, hasRAMDisk) = await mountCombineRAMDisk()
            let semaphore = AsyncSemaphore(limit: maxConcurrency ?? self.perfSettings.combineConcurrency)

            await withTaskGroup(of: Bool.self) { group in
                for (i, (video, audio)) in snapshotPairs.enumerated() {
                    if Task.isCancelled { break }
                    let ticket = tickets[i]
                    let priorOutputPath = video.pairGroupID.flatMap { outputIndex.byGroup[$0] }
                    group.addTask { [self] in
                        do {
                            return try await semaphore.withPermit {
                                await self.processCombinePair(
                                    video: video, audio: audio,
                                    outputFolder: outputFolder,
                                    tempBase: tempBase, hasRAMDisk: hasRAMDisk,
                                    job: ticket,
                                    priorOutputPath: priorOutputPath,
                                    existingOutputOwners: outputIndex.ownerByPath
                                )
                            }
                        } catch {
                            return false
                        }
                    }
                }

                for await _ in group {
                    // Succeeded/failed/skipped counters are updated inside processCombinePair
                }

                await self.ramDisk.unmount()
                self.endCombineBatch(batchID, rows: tickets.map(\.id))
            }
        }

        // EVERY batch is registered, the appended ones too (GH #549): Stop
        // All cancels what is listed here, and nothing else.
        combineBatches.add(newTask, id: batchID)
    }

    /// A batch's task is ending (called from that task, so `Task.isCancelled`
    /// is the batch's own). A batch that ran to its end reports as before.
    /// A STOPPED batch never says "Combine Complete": Stop All wrote its
    /// line, and each pair in flight its own. What is left to do is keep the
    /// promise that a batch never ends with a row of its own still Queued —
    /// Stop All settles those in its own turn, so this finds some only when
    /// the task was cancelled some other way.
    @MainActor
    func endCombineBatch(_ id: UUID, rows: [UUID]) {
        combineBatches.ended(id)
        guard Task.isCancelled else {
            logCombineSummary()
            return
        }
        let neverStarted = dashboard.cancelQueuedCombineJobs(among: Set(rows))
        if neverStarted > 0 {
            log("  ⏹ \(neverStarted) pair\(neverStarted == 1 ? "" : "s") stopped before starting")
            appLog.write("combine: a stopped batch ended — \(neverStarted) pair(s) stopped before starting")
        }
    }

    func pauseCombine() {
        isCombinePaused = true
        Task { await combinePauseGate.pause() }
        log("--- Combine paused ---")
    }

    func resumeCombine() {
        isCombinePaused = false
        Task { await combinePauseGate.resume() }
        log("--- Combine resumed ---")
    }

    /// Stop All. Reaches EVERY live batch — the first and any appended while
    /// it ran (GH #549) — and gives every row an outcome:
    ///   • a pair that never started ends Stopped here, in this turn (its
    ///     task is cancelled, so it never will start — `processCombinePair`
    ///     checks in the turn it would start in);
    ///   • a pair in flight keeps its phase until it has unwound, then
    ///     reports its own outcome: Stopped, or — if it was already past
    ///     its last check and published — Verified, which is what happened.
    /// Bookkeeping only: what a pair does with its partial when cancelled is
    /// unchanged (it removes its own partial and publishes nothing).
    func stopCombine() {
        let batches = combineBatches.cancelAll()
        Task {
            await combinePauseGate.resume()  // release any waiters before cancel
            await ramDisk.unmount()
        }
        let neverStarted = dashboard.cancelQueuedCombineJobs()
        let inFlight = dashboard.unsettledCombineJobCount
        log("--- Combine stopped by user ---")
        if neverStarted > 0 {
            log("  ⏹ \(neverStarted) pair\(neverStarted == 1 ? "" : "s") stopped before starting")
        }
        // Terminal line for the batch — a stopped run never reaches
        // logCombineSummary's "combine done:". The counts are the ones true
        // at the stop; each pair in flight then writes its own line.
        appLog.write("combine stopped: \(dashboard.combineTotal) pair(s) in \(batches) batch(es) — "
            + "\(dashboard.combineSucceeded) succeeded, \(dashboard.combineSkipped) skipped, \(dashboard.combineFailed) failed, "
            + "\(neverStarted) stopped before starting, \(inFlight) in flight being stopped")
        isCombining = false
        isCombinePaused = false
        dashboard.combineCurrentFile = ""
    }
}

// MARK: - Perf summary formatting (pure, testable)

extension VideoScanModel {

    /// Build the perf-summary block appended to the Combine Complete banner.
    /// Pure function — reads only the timing data carried on each job and
    /// stats output files on disk. Returns an empty string when no timing
    /// data is available (e.g. all jobs were skipped).
    ///
    /// Leading "\n" lets the caller concatenate directly after the counts.
    static func formatCombinePerfSummary(jobs: [CombineJobStatus],
                                         fileManager: FileManager = .default,
                                         now: Date = Date()) -> String {
        let ranJobs = jobs.filter { $0.startTime != nil && $0.endTime != nil }
        guard let earliestStart = ranJobs.compactMap(\.startTime).min(),
              let latestEnd = ranJobs.compactMap(\.endTime).max() else {
            return ""
        }
        _ = now  // reserved for future "elapsed since first start" if needed

        let wallSeconds = latestEnd.timeIntervalSince(earliestStart)
        let succeeded = ranJobs.filter { $0.phase == .done }
        let durations = succeeded.compactMap(\.elapsed).sorted()

        var lines: [String] = []
        lines.append("  Wall clock:        \(formatPerfDuration(wallSeconds))")

        if !durations.isEmpty {
            let total = durations.reduce(0, +)
            let avg = total / Double(durations.count)
            let median = durations[durations.count / 2]
            let mn = durations.first ?? 0
            let mx = durations.last ?? 0
            let parallelism = wallSeconds > 0 ? total / wallSeconds : 0
            lines.append("  Per-job duration:  median \(formatPerfDuration(median)), avg \(formatPerfDuration(avg)), min \(formatPerfDuration(mn)), max \(formatPerfDuration(mx))")
            lines.append("  Sum of job time:   \(formatPerfDuration(total)) (effective parallelism: \(String(format: "%.1fx", parallelism)))")
        }

        let outputBytes = succeeded.reduce(Int64(0)) { acc, job in
            let attrs = try? fileManager.attributesOfItem(atPath: job.outputPath)
            return acc + ((attrs?[.size] as? Int64) ?? 0)
        }
        if outputBytes > 0 && wallSeconds > 0 {
            let mbWritten = Double(outputBytes) / 1_048_576.0
            let mbps = mbWritten / wallSeconds
            lines.append("  Output:            \(formatPerfBytes(outputBytes)) total → \(String(format: "%.1f", mbps)) MB/s effective")
        }

        return "\n" + lines.joined(separator: "\n")
    }

    static func formatPerfDuration(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return String(format: "%.1fs", seconds)
        } else if seconds < 3600 {
            let m = Int(seconds) / 60
            let s = Int(seconds) % 60
            return "\(m)m \(s)s"
        } else {
            let h = Int(seconds) / 3600
            let m = (Int(seconds) % 3600) / 60
            return "\(h)h \(m)m"
        }
    }

    static func formatPerfBytes(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return fmt.string(fromByteCount: bytes)
    }

    // MARK: - UI test pair cap

    /// When the `VS_COMBINE_LIMIT_N` env var is set (positive integer < count),
    /// returns the first N pairs and reports the cap so the caller can log.
    /// No-op otherwise. Used by the bulk-combine UI test to bound a real
    /// ffmpeg run to a small, deterministic number of pairs.
    static func applyTestPairCap<T>(_ pairs: [T],
                                    env: [String: String] = ProcessInfo.processInfo.environment)
        -> (pairs: [T], capInfo: (original: Int, cap: Int)?)
    {
        guard let raw = env["VS_COMBINE_LIMIT_N"],
              let n = Int(raw), n > 0, n < pairs.count else {
            return (pairs, nil)
        }
        return (Array(pairs.prefix(n)), (pairs.count, n))
    }
}
