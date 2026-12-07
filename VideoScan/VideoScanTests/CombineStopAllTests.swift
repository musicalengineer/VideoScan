import Testing
import Foundation
@testable import VideoScan
import VideoScanCore

// MARK: - CombineStopAllTests (GH #549, 2026-12-07)
//
// Found by the reviews of GH #373:
//   1. Stop All cancelled only the FIRST batch's task. A batch appended while
//      one was running was never stored, so it kept muxing after Stop All
//      with `isCombining == false`.
//   2. A stopped row had no outcome: a pair that never started stayed
//      "Queued" for ever (Clear Finished clears terminal rows only), and a
//      pair stopped mid-mux was shown "Failed" — it did not fail, Rick
//      stopped it.
//   3. A pair of an older batch that reported after a new batch began was
//      counted in the new batch's tallies.
//
// Contract pinned here: Stop All reaches every live batch; every row it stops
// ends "Cancelled" (a terminal phase Clear Finished can clear), with one
// batch line and one line per pair that was in flight in the app log; a
// report for a row that has left the list moves no tally.
//
// No real media and no real ffmpeg: the inputs are a few bytes each (a pair
// only has to be reachable to get as far as its mux), and a ScriptedExecutor
// bound to the test's task tree answers the mux with a REAL child that never
// finishes — so Stop goes through the real cancel → SIGTERM path — and
// refuses the RAM disk (`hdiutil` exits 1; staging falls back to the temp
// dir, and these local inputs are never staged anyway).
// Media matrix: not applicable — nothing here depends on what is in a file.
//
// Memory: a handful of rows, except the scale test's 100,000 rows of ~200
// bytes (20 MB, freed with the test).

@Suite(.timeLimit(.minutes(2))) @MainActor
struct CombineStopAllTests {

    typealias H = CombineNeverOverwritesTests

    /// A reachable video-only + audio-only pair of placeholder files.
    static func placeholderPair(_ stem: String, in dir: URL) throws -> (video: VideoRecord, audio: VideoRecord) {
        let video = dir.appendingPathComponent("\(stem).mov")
        let audio = dir.appendingPathComponent("\(stem)_audio.wav")
        try Data("test_ placeholder video".utf8).write(to: video)
        try Data("test_ placeholder audio".utf8).write(to: audio)
        let group = UUID()
        return (H.record(path: video, streamType: .videoOnly, videoCodec: "prores", seconds: 10, group: group),
                H.record(path: audio, streamType: .audioOnly, audioCodec: "pcm_s16le", seconds: 10, group: group))
    }

    /// The mux never ends on its own (60 s at most, so a red run leaves no
    /// day-long orphan); no RAM disk; nothing else may run.
    static func hangingMux(claiming root: URL) -> ScriptedExecutor {
        ScriptedExecutor(claiming: [root.path])
            .on("hdiutil", .output(exit: 1))
            .on("ffmpeg", containing: ["-movflags", "test_stopall_"], .hang(maxSeconds: 60))
    }

    /// Poll the main actor until `done()` or the deadline. True when met.
    static func wait(upTo seconds: Double, until done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    static func phases(_ model: VideoScanModel) -> [String] {
        model.dashboard.combineJobs.map(\.phase.rawValue)
    }

    static func muxCalls(_ mock: ScriptedExecutor) -> Int {
        mock.calls(to: "ffmpeg", containing: ["-movflags"]).count
    }

    // MARK: 1. Stop All reaches an appended batch

    @Test("Stop All cancels a batch appended while another was running: both muxes are stopped and both rows end Cancelled")
    func stopAllReachesABatchAppendedWhileAnotherWasRunning() async throws {
        let root = try H.makeDir("stopall_appended")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let first = try Self.placeholderPair("test_stopall_first", in: root)
        let appended = try Self.placeholderPair("test_stopall_appended", in: root)
        let mock = Self.hangingMux(claiming: root)
        let model = await H.makeModel()
        let sink = InMemoryLogSink()

        await mock.scoped {
            await withAppLog(sink) {
                model.combineSelectedPairs([first], outputFolder: out, maxConcurrency: 1)
                let reached1 = await Self.wait(upTo: 20) { Self.muxCalls(mock) == 1 }
                #expect(reached1, "the first batch never reached its mux: \(Self.phases(model))")
                #expect(model.isCombining)
                model.combineSelectedPairs([appended], outputFolder: out, maxConcurrency: 1)
                let reached2 = await Self.wait(upTo: 20) { Self.muxCalls(mock) == 2 }
                #expect(reached2, "the appended batch never reached its mux: \(Self.phases(model))")
                #expect(Self.phases(model) == ["Muxing", "Muxing"])
                #expect(model.combineBatches.count == 2, "both batches are registered, the appended one too")

                model.stopCombine()
                #expect(!model.isCombining)
                #expect(model.dashboard.combineRestingState == .stopping, "two pairs are still being stopped: not Complete, not yet Stopped")

                let settled = await Self.wait(upTo: 20) { model.dashboard.combineJobs.allSatisfy(\.phase.isTerminal) }
                #expect(settled, "a row was still live 20 s after Stop All: \(Self.phases(model))")
                #expect(Self.phases(model) == ["Cancelled", "Cancelled"],
                        "Rick stopped both pairs; neither failed and neither may keep running")
                #expect(H.names(in: out).isEmpty, "a stopped mux leaves nothing behind: \(H.names(in: out))")
                let unwound = await Self.wait(upTo: 20) { model.combineBatches.isEmpty }
                #expect(unwound, "a stopped batch's task must end and leave the list")
                #expect(model.dashboard.combineRestingState == .stopped)
                #expect(model.dashboard.combineCancelled == 2 && model.dashboard.combineFailed == 0)
                // Each pair that was in flight says how it ended, by name.
                for stem in ["test_stopall_first", "test_stopall_appended"] {
                    let line4 = await sink.waitForLine(containing: "combine: \(stem)_combined.mov cancelled")
                    #expect(line4 != nil, "no outcome line for \(stem): \(sink.lines)")
                }
                #expect(sink.lines(containing: "combine cancelled: ").count == 1, "one batch line for one Stop: \(sink.lines)")
                #expect(!sink.contains("combine done:"), "a stopped run is not 'done': \(sink.lines)")
            }
        }
    }

    // MARK: 2. Queued rows end Cancelled

    @Test("Stop All: pairs that never started end Cancelled at once and never run; the pair in flight ends Cancelled; Clear Finished then empties the list")
    func stopAllSettlesQueuedAndInFlightRowsAsCancelled() async throws {
        let root = try H.makeDir("stopall_queued")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pairs = try (0..<3).map { try Self.placeholderPair("test_stopall_q\($0)", in: root) }
        let mock = Self.hangingMux(claiming: root)
        let model = await H.makeModel()
        let center = MediaFileOperationsCenter()
        let sink = InMemoryLogSink()

        await mock.scoped {
            await withAppLog(sink) {
                model.combineSelectedPairs(pairs, outputFolder: out, maxConcurrency: 1)
                let reached3 = await Self.wait(upTo: 20) { Self.muxCalls(mock) == 1 }
                #expect(reached3, "the first pair never reached its mux: \(Self.phases(model))")
                // Which pair takes the one permit first is the task group's
                // choice, so the rows are judged as a set, not by position.
                #expect(Self.phases(model).sorted() == ["Muxing", "Queued", "Queued"])

                model.stopCombine()
                // In the same main-actor turn as the click: the pairs that
                // never started have their outcome; the one in flight is
                // still being stopped and says so by keeping its phase.
                #expect(Self.phases(model).sorted() == ["Cancelled", "Cancelled", "Muxing"],
                        "a pair that never started must not stay Queued after Stop All")

                let settled = await Self.wait(upTo: 20) { model.dashboard.combineJobs.allSatisfy(\.phase.isTerminal) }
                #expect(settled, "a row was still live 20 s after Stop All: \(Self.phases(model))")
                #expect(Self.phases(model) == ["Cancelled", "Cancelled", "Cancelled"])
                #expect(Self.muxCalls(mock) == 1, "a cancelled pair must never start its mux")
                let dash = model.dashboard
                #expect(dash.combineCancelled == 3 && dash.combineFailed == 0 && dash.combineSucceeded == 0 && dash.combineSkipped == 0)
                #expect(dash.combineCompleted == 3 && dash.combineTotal == 3, "every pair is accounted for, once")
                #expect(dash.combineRestingState == .stopped, "a stopped batch is never shown as Complete")
                #expect(H.names(in: out).isEmpty, "nothing published, no partial left: \(H.names(in: out))")

                #expect(center.offersClearFinished(combine: model.dashboard, isCombining: model.isCombining))
                center.clearFinished(combine: model.dashboard, isCombining: model.isCombining)
                #expect(model.dashboard.combineJobs.isEmpty, "every stopped row is finished, so Clear Finished clears it")

                let batchLine = sink.lines(containing: "combine cancelled: ")
                #expect(batchLine.count == 1 && batchLine[0].contains("3 pair(s)") && batchLine[0].contains("2 cancelled before starting")
                        && batchLine[0].contains("1 in flight"), "\(sink.lines)")
                // The ONE pair that was in flight names itself; the two that
                // never started are a count in the batch line, not a line each.
                let line5 = await sink.waitForLine { $0.hasPrefix("combine: test_stopall_q") && $0.contains("_combined.mov cancelled") }
                #expect(line5 != nil, "\(sink.lines)")
                #expect(sink.lines(matching: { $0.contains("_combined.mov cancelled") }).count == 1, "\(sink.lines)")
                #expect(!sink.contains("combine done:"), "\(sink.lines)")
            }
        }
    }

    // MARK: 3. A late pair does not count in the next batch

    @Test("a pair of an older batch that reports after a new batch began moves none of the new batch's tallies")
    func aLatePairOfAnOlderBatchDoesNotCountInTheNextBatch() async throws {
        let root = try H.makeDir("stopall_late")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try Self.placeholderPair("test_stopall_old", in: root)
        let oldPair = H.Pair(video: old.video.snapshot(), audio: old.audio.snapshot())
        let model = await H.makeModel()
        let oldTicket = H.addJob(model, pair: oldPair, outputFolder: root, expectedDuration: 10)
        // The pair's sources go away, so its report is "media offline" → Failed.
        try FileManager.default.removeItem(atPath: old.video.fullPath)

        // A new batch of one pair starts: the old row is replaced.
        model.dashboard.resetForCombine(total: 1)
        let fresh = try Self.placeholderPair("test_stopall_fresh", in: root)
        _ = H.addJob(model, pair: H.Pair(video: fresh.video.snapshot(), audio: fresh.audio.snapshot()),
                     outputFolder: root, expectedDuration: 10)
        model.dashboard.combineTotal = 1

        let ok = await model.processCombinePair(
            video: oldPair.video, audio: oldPair.audio, outputFolder: root,
            tempBase: FileManager.default.temporaryDirectory, hasRAMDisk: false, job: oldTicket)
        #expect(!ok)
        #expect(model.dashboard.combineFailed == 0 && model.dashboard.combineCompleted == 0,
                "the old batch's pair was counted in the new batch: \(model.dashboard.combineCompleted) completed, \(model.dashboard.combineFailed) failed")
        #expect(Self.phases(model) == ["Queued"], "and the new batch's row is untouched")
    }

    // MARK: 4. A batch cancelled some other way

    @Test("a batch whose task is cancelled without Stop All still ends with every row settled: none is left Queued")
    func aBatchCancelledWithoutStopAllLeavesNoRowQueued() async throws {
        let root = try H.makeDir("stopall_backstop")
        defer { try? FileManager.default.removeItem(at: root) }
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let pairs = try (0..<2).map { try Self.placeholderPair("test_stopall_b\($0)", in: root) }
        let mock = Self.hangingMux(claiming: root)
        let model = await H.makeModel()

        await mock.scoped {
            model.combineSelectedPairs(pairs, outputFolder: out, maxConcurrency: 1)
            let reached = await Self.wait(upTo: 20) { Self.muxCalls(mock) == 1 }
            #expect(reached, "the first pair never reached its mux: \(Self.phases(model))")

            #expect(model.combineBatches.cancelAll() == 1)     // the task only: no sweep of the rows
            #expect(Self.phases(model).sorted() == ["Muxing", "Queued"])

            let unwound = await Self.wait(upTo: 20) { model.combineBatches.isEmpty }
            #expect(unwound, "the cancelled batch never ended: \(Self.phases(model))")
            #expect(Self.phases(model) == ["Cancelled", "Cancelled"])
            #expect(model.dashboard.combineCancelled == 2 && model.dashboard.combineCompleted == 2)
            #expect(Self.muxCalls(mock) == 1)
            #expect(H.names(in: out).isEmpty, "\(H.names(in: out))")
        }
    }

    // MARK: 5. The one door: counted once, first outcome wins

    static func row(_ index: Int, _ phase: CombineJobStatus.CombinePhase = .queued) -> CombineJobStatus {
        CombineJobStatus(videoFilename: "v\(index).mxf", audioFilename: "a\(index).mxf",
                         outputFilename: "v\(index)_combined.mov", outputPath: "/tmp/v\(index)_combined.mov",
                         videoSizeBytes: 1000, audioSizeBytes: 500, totalDurationSeconds: 10,
                         videoOnline: true, audioOnline: true, phase: phase)
    }

    @Test("a row's outcome is counted once: a second report changes nothing, a step never reopens it, a row that is gone moves no tally")
    func anOutcomeIsCountedOnceAndNeverReopened() {
        let model = VideoScanModel()
        let dash = model.dashboard
        dash.resetForCombine(total: 3)
        dash.combineJobs = [Self.row(0), Self.row(1, .muxing), Self.row(2, .verifying)]
        let ids = dash.combineJobs.map(\.id)

        #expect(dash.settleCombineJob(ids[0], as: .cancelled) == .settled)
        #expect(dash.settleCombineJob(ids[0], as: .cancelled) == .alreadySettled, "the pair's own late report")
        #expect(dash.settleCombineJob(ids[0], as: .failed) == .alreadySettled, "first outcome wins")
        #expect(dash.combineCancelled == 1 && dash.combineFailed == 0 && dash.combineCompleted == 1)
        #expect(dash.combineJob(ids[0])?.endTime != nil)

        model.updateJobPhase(ids[0], .buffering)          // a step on the way out
        #expect(dash.combineJob(ids[0])?.phase == .cancelled, "a step must not reopen a settled row")
        #expect(dash.combineJob(ids[0])?.startTime == nil)

        #expect(dash.settleCombineJob(UUID(), as: .failed) == .rowGone)
        #expect(dash.combineFailed == 0 && dash.combineCompleted == 1, "a row that is not in the list is not in the tallies")

        // The model's door is the same one, whichever name it is called by.
        model.updateJobPhase(ids[1], .failed)
        #expect(model.settleCombinePair(ids[2], .done) == .settled)
        #expect(dash.combineFailed == 1 && dash.combineSucceeded == 1 && dash.combineCompleted == 3)
        #expect(dash.combineSucceeded + dash.combineSkipped + dash.combineFailed + dash.combineCancelled == dash.combineTotal)
        #expect(dash.combineRestingState == .stopped, "one pair was cancelled")
    }

    @Test("truth: a pair already past its last check when Stop All came ends Verified — Stop All does not paint it Cancelled")
    func aPairThatPublishedAfterStopAllEndsVerified() {
        let model = VideoScanModel()
        let dash = model.dashboard
        dash.resetForCombine(total: 2)
        dash.combineJobs = [Self.row(0, .verifying), Self.row(1)]
        let publishing = dash.combineJobs[0].id
        model.isCombining = true

        model.stopCombine()
        #expect(Self.phases(model) == ["Verifying", "Cancelled"], "the pair in flight keeps its phase until it reports")
        #expect(dash.combineRestingState == .stopping)
        #expect(dash.hasClearableCombineJobs(isCombining: false), "the cancelled row can be cleared")

        #expect(model.settleCombinePair(publishing, .done) == .settled)   // what runMuxAndVerify reports after its publish
        #expect(Self.phases(model) == ["Verified", "Cancelled"])
        #expect(dash.combineSucceeded == 1 && dash.combineCancelled == 1 && dash.combineCompleted == 2)
        #expect(dash.combineRestingState == .stopped)
    }

    @Test("the header's word: Complete only when every pair has an outcome and none was stopped; nothing before any batch")
    func theRestingStateIsCompleteOnlyForABatchThatRanToItsEnd() {
        let dash = DashboardState()
        #expect(dash.combineRestingState == nil)
        dash.resetForCombine(total: 2)
        dash.combineJobs = [Self.row(0, .muxing), Self.row(1, .muxing)]
        let ids = dash.combineJobs.map(\.id)
        dash.settleCombineJob(ids[0], as: .done)
        dash.settleCombineJob(ids[1], as: .skipped)
        #expect(dash.combineRestingState == .complete)
        // Clear Finished removes the rows, not what happened to them.
        dash.clearFinishedCombineJobs(isCombining: false)
        #expect(dash.combineRestingState == .complete)
    }

    // MARK: 6. Isolation: nothing to stop, and stopping twice

    @Test("isolation: Stop All with nothing running changes no row and no tally; a second Stop All counts nothing twice")
    func stopAllWithNothingRunningAndStopAllTwice() {
        let model = VideoScanModel()
        let dash = model.dashboard
        model.stopCombine()
        #expect(dash.combineJobs.isEmpty && dash.combineCompleted == 0 && dash.combineCancelled == 0)
        #expect(!model.isCombining && !model.isCombinePaused)

        // Poisoned: rows on screen with no batch behind them, tallies at zero.
        dash.combineJobs = [Self.row(0, .done), Self.row(1), Self.row(2, .failed), Self.row(3)]
        dash.combineTotal = 4
        model.stopCombine()
        model.stopCombine()
        #expect(Self.phases(model) == ["Verified", "Cancelled", "Failed", "Cancelled"], "rows that had an outcome keep it")
        #expect(dash.combineCancelled == 2 && dash.combineCompleted == 2, "the second Stop All found nothing left to cancel")
        #expect(dash.cancelQueuedCombineJobs() == 0)
    }

    @Test("a batch's rows only: cancelling one batch's queued rows leaves another batch's queued rows alone")
    func cancellingOneBatchsQueuedRowsLeavesTheOthers() {
        let dash = DashboardState()
        dash.resetForCombine(total: 4)
        dash.combineJobs = (0..<4).map { Self.row($0) }
        let mine = Set(dash.combineJobs.prefix(2).map(\.id))
        #expect(dash.cancelQueuedCombineJobs(among: mine) == 2)
        #expect(dash.combineJobs.map(\.phase) == [.cancelled, .cancelled, .queued, .queued])
        #expect(dash.combineCancelled == 2 && dash.unsettledCombineJobCount == 2)
    }

    // MARK: 7. Scale

    @Test("scale: Stop All settles 100,000 queued rows as Cancelled in one pass, inside 2 s")
    func stopAllSettlesAHundredThousandQueuedRows() {
        let model = VideoScanModel()
        model.dashboard.combineJobs = (0..<100_000).map { index in
            CombineJobStatus(videoFilename: "v\(index).mxf", audioFilename: "a\(index).mxf",
                             outputFilename: "v\(index)_combined.mov", outputPath: "/tmp/v\(index)_combined.mov",
                             videoSizeBytes: 1000, audioSizeBytes: 500, totalDurationSeconds: 10,
                             videoOnline: true, audioOnline: true)
        }
        model.dashboard.combineTotal = 100_000
        model.isCombining = true
        let started = Date()
        model.stopCombine()
        let elapsed = Date().timeIntervalSince(started)
        #expect(model.dashboard.combineJobs.allSatisfy { $0.phase.rawValue == "Cancelled" })
        #expect(elapsed < 2.0, "Stop All took \(elapsed) s on 100,000 rows")
        #expect(model.dashboard.combineCancelled == 100_000 && model.dashboard.combineCompleted == 100_000)
    }
}
