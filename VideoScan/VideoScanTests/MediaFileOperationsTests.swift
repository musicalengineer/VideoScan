import Testing
import Combine
import SwiftUI
import AppKit
import Foundation
@testable import VideoScan

// MARK: - Media File Operations tests (2026-06-10)
//
// Phase 1 of the Media File Operations window:
//
//   - MediaFileOperationsCenter — list registry (newest-first ordering,
//     finished cap, runningCount, clearFinished).
//   - PairCompareJob — state mapping from comparator state + the
//     explicit wasCancelled flag (never sniffed from statusText).
//   - MediaVolumeGatePolicy — PURE per-volume slot policy (HDD=1,
//     SSD/internal unrestricted, unclassified=2). Injected mediaTech —
//     no real volumes touched.
//   - Badge/kind mapping for the row UI.
//
// Per the project's safety-critical testing policy: positive AND
// negative coverage for each behavior.

// MARK: - Fake job

/// Minimal protocol conformer so center list tests don't need real
/// comparisons. State is settable so tests can flip running→finished.
@MainActor
private final class FakeOperationJob: @MainActor MediaFileOperationJob {
    let id = UUID()
    let kind: MediaFileOperationKind
    let title: String
    var subtitle: String = ""
    var fraction: Double = 0
    var isIndeterminate = false
    let startedAt = Date()
    var finishedAt: Date?

    @Published var settableState: MediaFileOperationState
    var state: MediaFileOperationState { settableState }

    var cancelCallCount = 0
    var pauseCallCount = 0
    var resumeCallCount = 0

    /// Opt-in pause capability so bulk pauseAll/resumeAll tests can mix
    /// pausable and non-pausable jobs (pause defaults off protocol-wide).
    let canPause: Bool
    var isPaused: Bool

    init(kind: MediaFileOperationKind = .compare,
         title: String = "fake",
         state: MediaFileOperationState = .running,
         canPause: Bool = false,
         isPaused: Bool = false) {
        self.kind = kind
        self.title = title
        self.settableState = state
        self.canPause = canPause
        self.isPaused = isPaused
    }

    func cancel() {
        cancelCallCount += 1
        settableState = .cancelled
    }

    func pause() {
        pauseCallCount += 1
        isPaused = true
    }

    func resume() {
        resumeCallCount += 1
        isPaused = false
    }
}

// MARK: - Center list logic

@MainActor
@Suite("MediaFileOperationsCenter list logic")
struct MediaFileOperationsCenterTests {

    @Test func jobsAreNewestFirst() {
        let center = MediaFileOperationsCenter()
        let first = FakeOperationJob(title: "first")
        let second = FakeOperationJob(title: "second")
        let third = FakeOperationJob(title: "third")
        center.add(first)
        center.add(second)
        center.add(third)
        #expect(center.jobs.map { $0.id } == [third.id, second.id, first.id])
    }

    @Test func runningCountCountsOnlyActiveStates() {
        let center = MediaFileOperationsCenter()
        center.add(FakeOperationJob(state: .running))
        center.add(FakeOperationJob(state: .cancelling))   // active too
        center.add(FakeOperationJob(state: .finished(summary: "ok")))
        center.add(FakeOperationJob(state: .failed(message: "boom")))
        center.add(FakeOperationJob(state: .cancelled))
        #expect(center.runningCount == 2)
    }

    /// GH #350 QA r1: a paused Fill In Full Hashes writes nothing, so it
    /// must not hold viewer publishing or keep the folder Table on its
    /// 10 s gap; only live, unpaused catalog-writing jobs count.
    @Test func aPausedJobIsNotACatalogWriter() {
        let center = MediaFileOperationsCenter()
        center.add(FakeOperationJob(kind: .fillFullHashes, title: "Fill In Full Hashes", canPause: true, isPaused: true))
        #expect(center.runningCatalogWriterTitle == nil, "paused → not writing")
        center.add(FakeOperationJob(kind: .compare, title: "Compare"))
        #expect(center.runningCatalogWriterTitle == nil, "a running compare never writes the catalog")
        center.add(FakeOperationJob(kind: .fillFullHashes, title: "Fill In Full Hashes", state: .finished(summary: "done")))
        #expect(center.runningCatalogWriterTitle == nil, "a finished job writes nothing")
        center.add(FakeOperationJob(kind: .fingerprintSound, title: "Sound Prints"))
        #expect(center.runningCatalogWriterTitle == "Sound Prints")
    }

    @Test func clearFinishedKeepsActiveJobs() {
        let center = MediaFileOperationsCenter()
        let running = FakeOperationJob(state: .running)
        center.add(FakeOperationJob(state: .finished(summary: "done")))
        center.add(running)
        center.add(FakeOperationJob(state: .cancelled))
        center.clearFinished()
        #expect(center.jobs.count == 1)
        #expect(center.jobs.first?.id == running.id)
    }

    // Negative: clearFinished on an all-active list removes nothing.
    @Test func clearFinishedIsNoOpWhenAllActive() {
        let center = MediaFileOperationsCenter()
        center.add(FakeOperationJob(state: .running))
        center.add(FakeOperationJob(state: .running))
        center.clearFinished()
        #expect(center.jobs.count == 2)
    }

    // MARK: Clear Finished and the Combine queue (GH #373)

    private func combineRow(_ index: Int, _ phase: CombineJobStatus.CombinePhase) -> CombineJobStatus {
        CombineJobStatus(videoFilename: "v\(index).mxf", audioFilename: "a\(index).mxf",
                         outputFilename: "v\(index)_combined.mov", outputPath: "/tmp/v\(index)_combined.mov",
                         videoSizeBytes: 1000, audioSizeBytes: 500, totalDurationSeconds: 10,
                         videoOnline: true, audioOnline: true, phase: phase)
    }

    /// GH #373 (Rick 2026-10-24): a finished Combine stayed in the window —
    /// Clear Finished was neither offered for it nor acted on it.
    @Test func clearFinishedIsOfferedForAFinishedCombineRowAloneAndDropsIt() {
        let center = MediaFileOperationsCenter()
        let dash = DashboardState()
        dash.combineJobs = [combineRow(0, .done)]
        #expect(center.offersClearFinished(combine: dash, isCombining: false),
                "a finished Combine row alone must offer Clear Finished")
        center.clearFinished(combine: dash, isCombining: false)
        #expect(dash.combineJobs.isEmpty, "clearing leaves no Combine row")
        #expect(!center.offersClearFinished(combine: dash, isCombining: false))
    }

    /// Every terminal phase is "finished"; the other list is cleared in the
    /// same click, and its running job stays.
    @Test func clearFinishedDropsEveryTerminalCombineRowAndTheFinishedJobsTogether() {
        let center = MediaFileOperationsCenter()
        let running = FakeOperationJob(state: .running)
        center.add(FakeOperationJob(state: .finished(summary: "done")))
        center.add(running)
        let dash = DashboardState()
        dash.combineJobs = [combineRow(0, .done), combineRow(1, .failed), combineRow(2, .skipped), combineRow(3, .cancelled)]
        center.clearFinished(combine: dash, isCombining: false)
        #expect(dash.combineJobs.isEmpty)
        #expect(center.jobs.map(\.id) == [running.id])
    }

    /// A running Combine is untouched: the rows of a batch in progress stay
    /// together until it ends, and the button is not offered on their
    /// account, or it would do nothing.
    @Test func clearFinishedLeavesARunningCombineBatchAlone() {
        let center = MediaFileOperationsCenter()
        let dash = DashboardState()
        dash.combineJobs = [combineRow(0, .done), combineRow(1, .muxing), combineRow(2, .queued)]
        let before = dash.combineJobs.map(\.id)
        #expect(!center.offersClearFinished(combine: dash, isCombining: true))
        center.clearFinished(combine: dash, isCombining: true)
        #expect(dash.combineJobs.map(\.id) == before, "no row leaves while the batch runs")
        #expect(dash.combineJobs[1].phase == .muxing)
    }

    /// After Stop All a pair still being stopped keeps its phase until it
    /// has unwound: it is not "finished" yet, so it stays; the finished ones go.
    @Test func clearFinishedKeepsACombineRowThatNeverFinished() {
        let center = MediaFileOperationsCenter()
        let dash = DashboardState()
        dash.combineJobs = [combineRow(0, .done), combineRow(1, .muxing), combineRow(2, .failed)]
        let stuck = dash.combineJobs[1].id
        #expect(center.offersClearFinished(combine: dash, isCombining: false))
        center.clearFinished(combine: dash, isCombining: false)
        #expect(dash.combineJobs.map(\.id) == [stuck])
        #expect(!center.offersClearFinished(combine: dash, isCombining: false),
                "nothing finished is left, so the button goes")
    }

    /// Review of GH #373 (2026-12-04): `!isCombining` is not "nothing
    /// addresses these rows". Stop All sets the flag false at once while the
    /// pair in flight still reports afterwards. Stop All, then Clear
    /// Finished, then that report: it must land on ITS row.
    @Test func clearFinishedAfterStopDoesNotRepointThePairStillInFlight() {
        let model = VideoScanModel()
        let center = MediaFileOperationsCenter()
        // Two pairs in flight (concurrency 2): the second is the neighbour a
        // report by position would land on once Clear Finished has shifted
        // the list — the witness this test needs (review of GH #549).
        model.dashboard.combineJobs = [combineRow(0, .done), combineRow(1, .verifying),
                                       combineRow(2, .muxing), combineRow(3, .queued)]
        let inFlight = model.dashboard.combineJobs[1].id
        let neighbour = model.dashboard.combineJobs[2].id
        let neverRan = model.dashboard.combineJobs[3].id
        model.isCombining = true

        model.stopCombine()                      // flag false now; pairs 1 and 2 are still in flight
        #expect(!model.isCombining)
        // GH #549: Stop All gives the pair that never ran its outcome at
        // once — Stopped, not Failed — and leaves the ones in flight alone.
        #expect(model.dashboard.combineJob(neverRan)?.phase == .cancelled)
        #expect(model.dashboard.combineJob(inFlight)?.phase == .verifying)
        #expect(model.dashboard.combineJob(neighbour)?.phase == .muxing)
        if center.offersClearFinished(combine: model.dashboard, isCombining: model.isCombining) {
            center.clearFinished(combine: model.dashboard, isCombining: model.isCombining)
        }
        // Pair 1's task now reports as failCombineJob does. Seen RED as the
        // reviewer wrote it, `updateJobPhase(1, .failed)` by array position:
        // the report missed its own row and marked the queued neighbour
        // Failed. A task now holds its row's id, so that is what it reports by.
        model.updateJobPhase(inFlight, .failed)

        let rows = model.dashboard.combineJobs
        #expect(rows.first { $0.id == inFlight }?.phase == .failed,
                "the stopped pair's own row carries its outcome")
        // Clear Finished took the Verified and the Stopped rows; the two in
        // flight stay. Pair 1 started at index 1; after the clear index 1 is
        // its neighbour, so a report by position would have hit the neighbour.
        #expect(rows.map(\.id) == [inFlight, neighbour],
                "the finished rows were cleared; both pairs in flight stay")
        #expect(rows.first { $0.id == neighbour }?.phase == .muxing,
                "the neighbour still in flight is untouched by pair 1's report")
    }

    /// A report for a row that has LEFT the list is dropped: no row changes,
    /// no row is added, and the id-keyed pause finds nothing to toggle.
    @Test func aReportForAClearedCombineRowIsDroppedNotRepointed() {
        let model = VideoScanModel()
        model.dashboard.combineJobs = [combineRow(0, .done), combineRow(1, .queued)]
        let cleared = model.dashboard.combineJobs[0].id
        let kept = model.dashboard.combineJobs[1].id
        model.dashboard.clearFinishedCombineJobs(isCombining: false)

        #expect(model.dashboard.isFirstRowlessCombineReport(UUID()), "a pair nobody has reported for: first")
        model.updateJobPhase(cleared, .muxing)      // the one "row is gone" line is said here
        model.updateJobPhase(cleared, .failed)
        #expect(!model.dashboard.isFirstRowlessCombineReport(cleared),
                "the rowless pair was already told once; a later phase says nothing more")
        model.toggleJobPause(cleared)
        #expect(model.dashboard.combineJobs.map(\.id) == [kept])
        #expect(model.dashboard.combineJobs[0].phase == .queued)
        #expect(!model.dashboard.combineJobs[0].isPaused)
        #expect(!model.dashboard.updateCombineJob(cleared) { $0.progressFraction = 1 })

        // The row still there is reached by its id whatever its position now.
        model.toggleJobPause(kept)
        model.updateJobPhase(kept, .muxing)
        #expect(model.dashboard.combineJob(kept)?.isPaused == true)
        #expect(model.dashboard.combineJob(kept)?.phase == .muxing)
        #expect(model.dashboard.combineJob(kept)?.startTime != nil)
    }

    /// The clear says what it removed, Failed rows counted apart — the line
    /// that goes through dashboard.log.
    @Test func clearFinishedCombineJobsReportsHowManyWereFailed() {
        let dash = DashboardState()
        dash.combineJobs = [combineRow(0, .done), combineRow(1, .failed), combineRow(2, .skipped),
                            combineRow(3, .failed), combineRow(4, .queued)]
        let cleared = dash.clearFinishedCombineJobs(isCombining: false)
        #expect(cleared == DashboardState.ClearedCombineJobs(removed: 4, failed: 2))
        #expect(cleared.logLine == "Clear Finished: cleared 4 Combine rows (2 Failed)")
        #expect(DashboardState.ClearedCombineJobs(removed: 1, failed: 0).logLine
                == "Clear Finished: cleared 1 Combine row (0 Failed)")
        // Nothing removed: no line (a click that did nothing is not an event).
        #expect(dash.clearFinishedCombineJobs(isCombining: false).logLine == nil)
        #expect(dash.clearFinishedCombineJobs(isCombining: true) == DashboardState.ClearedCombineJobs())
    }

    /// Negative: with no Combine rows the verb is exactly the old one.
    @Test func clearFinishedWithNoCombineRowsFollowsTheJobListOnly() {
        let center = MediaFileOperationsCenter()
        let dash = DashboardState()
        #expect(!center.offersClearFinished(combine: dash, isCombining: false))
        center.add(FakeOperationJob(state: .running))
        #expect(!center.offersClearFinished(combine: dash, isCombining: false))
        center.add(FakeOperationJob(state: .cancelled))
        #expect(center.offersClearFinished(combine: dash, isCombining: false))
        center.clearFinished(combine: dash, isCombining: false)
        #expect(center.jobs.count == 1)
    }

    /// Scale: 100k Combine rows clear in one pass, well inside a frame budget
    /// multiple (the button is a main-actor click).
    @Test func clearFinishedHandlesAHundredThousandCombineRows() {
        let center = MediaFileOperationsCenter()
        let dash = DashboardState()
        dash.combineJobs = (0..<100_000).map { combineRow($0, $0 % 10 == 0 ? .queued : .done) }
        let started = Date()
        #expect(center.offersClearFinished(combine: dash, isCombining: false))
        center.clearFinished(combine: dash, isCombining: false)
        #expect(dash.combineJobs.count == 10_000)
        #expect(Date().timeIntervalSince(started) < 2.0)
    }

    @Test func finishedJobsAreCappedAtFifty() {
        let center = MediaFileOperationsCenter()
        for i in 0..<60 {
            center.add(FakeOperationJob(title: "job\(i)",
                                        state: .finished(summary: "ok")))
        }
        #expect(center.jobs.count == MediaFileOperationsCenter.finishedCap)
        // Newest survive — the last-added job is still at the front.
        #expect(center.jobs.first?.title == "job59")
        // Oldest were dropped.
        #expect(!center.jobs.contains(where: { $0.title == "job0" }))
    }

    @Test func capDoesNotEvictActiveJobs() {
        let center = MediaFileOperationsCenter()
        let running = FakeOperationJob(title: "long-runner", state: .running)
        center.add(running)
        for i in 0..<60 {
            center.add(FakeOperationJob(title: "job\(i)",
                                        state: .finished(summary: "ok")))
        }
        // 50 finished + the active one, which must never be trimmed.
        #expect(center.jobs.count == MediaFileOperationsCenter.finishedCap + 1)
        #expect(center.jobs.contains(where: { $0.id == running.id }))
    }

    @Test func cancelAllReachesOnlyActiveJobs() {
        let center = MediaFileOperationsCenter()
        let active = FakeOperationJob(state: .running)
        let done = FakeOperationJob(state: .finished(summary: "ok"))
        center.add(active)
        center.add(done)
        center.cancelAll()
        #expect(active.cancelCallCount == 1)
        #expect(done.cancelCallCount == 0)
        #expect(center.runningCount == 0)
    }

    // MARK: Bulk pause/resume (header Pause All / Resume All, 2026-07-31)

    @Test func pauseAllReachesOnlyPausableUnpausedActiveJobs() {
        let center = MediaFileOperationsCenter()
        let pausable = FakeOperationJob(state: .running, canPause: true)
        let alreadyPaused = FakeOperationJob(state: .running, canPause: true, isPaused: true)
        let unpausable = FakeOperationJob(state: .running)
        let finished = FakeOperationJob(state: .finished(summary: "ok"), canPause: true)
        center.add(pausable)
        center.add(alreadyPaused)
        center.add(unpausable)
        center.add(finished)
        center.pauseAll()
        #expect(pausable.pauseCallCount == 1)
        #expect(alreadyPaused.pauseCallCount == 0)
        #expect(unpausable.pauseCallCount == 0)
        #expect(finished.pauseCallCount == 0)
    }

    // Negative: nothing pausable → no calls, no crash.
    @Test func pauseAllIsNoOpWithoutPausableJobs() {
        let center = MediaFileOperationsCenter()
        let unpausable = FakeOperationJob(state: .running)
        center.add(unpausable)
        center.pauseAll()
        #expect(unpausable.pauseCallCount == 0)
        #expect(!center.hasPausableRunning)
    }

    @Test func resumeAllReachesOnlyPausedActiveJobs() {
        let center = MediaFileOperationsCenter()
        let paused = FakeOperationJob(state: .running, canPause: true, isPaused: true)
        let runningUnpaused = FakeOperationJob(state: .running, canPause: true)
        center.add(paused)
        center.add(runningUnpaused)
        center.resumeAll()
        #expect(paused.resumeCallCount == 1)
        #expect(runningUnpaused.resumeCallCount == 0)
    }

    // Negative: no paused jobs → no calls.
    @Test func resumeAllIsNoOpWhenNothingPaused() {
        let center = MediaFileOperationsCenter()
        let running = FakeOperationJob(state: .running, canPause: true)
        center.add(running)
        center.resumeAll()
        #expect(running.resumeCallCount == 0)
        #expect(!center.hasPausedJobs)
    }

    /// The header's adaptive button: Pause All while anything unpaused
    /// remains, Resume All once everything pausable is paused.
    @Test func adaptiveButtonFlagsFlipAcrossPauseAll() {
        let center = MediaFileOperationsCenter()
        center.add(FakeOperationJob(state: .running, canPause: true))
        #expect(center.hasPausableRunning)
        #expect(!center.hasPausedJobs)
        center.pauseAll()
        #expect(!center.hasPausableRunning)
        #expect(center.hasPausedJobs)
        center.resumeAll()
        #expect(center.hasPausableRunning)
        #expect(!center.hasPausedJobs)
    }
}

// MARK: - PairCompareJob state mapping

@MainActor
@Suite("PairCompareJob state mapping")
struct PairCompareJobStateTests {

    private func makeJob(pathA: String = "/tmp/a.mov",
                         pathB: String = "/tmp/b.mov") -> PairCompareJob {
        let a = VideoRecord()
        a.filename = "a.mov"
        a.fullPath = pathA
        let b = VideoRecord()
        b.filename = "b.mov"
        b.fullPath = pathB
        return PairCompareJob(recordA: a, recordB: b, gates: [])
    }

    @Test func freshJobIsRunning() {
        let job = makeJob()
        #expect(job.state == .running)
        #expect(job.state.isActive)
        #expect(job.kind == .compare)
    }

    @Test func verdictMapsToFinishedWithTitleSummary() {
        let job = makeJob()
        job.comparator.verdict = .exactDuplicates
        #expect(job.state == .finished(summary: PairCompareVerdict.exactDuplicates.title))
        #expect(!job.state.isActive)
    }

    @Test func errorMapsToFailed() {
        let job = makeJob()
        job.comparator.lastError = "Couldn't read \"a.mov\""
        #expect(job.state == .failed(message: "Couldn't read \"a.mov\""))
    }

    @Test func cancelWhileComparatorRunningIsCancelling() {
        let job = makeJob()
        job.comparator.isRunning = true
        job.cancel()
        #expect(job.wasCancelled)
        #expect(job.state == .cancelling)
        #expect(job.state.isActive)   // still unwinding
        // ...and once the comparator's run loop exits:
        job.comparator.isRunning = false
        #expect(job.state == .cancelled)
        #expect(!job.state.isActive)
    }

    @Test func cancelBeforeStartIsImmediatelyCancelled() {
        let job = makeJob()
        job.cancel()
        #expect(job.state == .cancelled)
    }

    // Negative: a verdict that landed before cancel wins — the work IS
    // done, and cancel() on a non-active job is a no-op.
    @Test func cancelAfterVerdictDoesNotOverrideFinished() {
        let job = makeJob()
        job.comparator.verdict = .differentMedia
        job.cancel()
        #expect(!job.wasCancelled)
        #expect(job.state == .finished(summary: PairCompareVerdict.differentMedia.title))
    }

    @Test func comparePauseIsOffInPhaseOne() {
        let job = makeJob()
        #expect(job.canPause == false)
        #expect(job.isPaused == false)
    }

    @Test func titleJoinsBothFilenames() {
        let job = makeJob()
        #expect(job.title == "a.mov vs b.mov")
    }

    // MARK: End-to-end: two concurrent jobs reach terminal states
    // independently. Pair 1 is two byte-identical temp files (Tier 1
    // verdict — no ffmpeg needed); pair 2 references a missing file
    // (Tier 0 stat failure). Both run at once through the center.
    @Test func twoConcurrentJobsReachTerminalStatesIndependently() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaFileOpsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bytes = Data(repeating: 0x42, count: 64 * 1024)
        let dupA = dir.appendingPathComponent("dupA.bin").path
        let dupB = dir.appendingPathComponent("dupB.bin").path
        FileManager.default.createFile(atPath: dupA, contents: bytes)
        FileManager.default.createFile(atPath: dupB, contents: bytes)

        let present = dir.appendingPathComponent("present.bin").path
        FileManager.default.createFile(atPath: present, contents: bytes)
        let missing = dir.appendingPathComponent("does-not-exist.bin").path

        func record(_ path: String) -> VideoRecord {
            let r = VideoRecord()
            r.filename = (path as NSString).lastPathComponent
            r.fullPath = path
            return r
        }

        let center = MediaFileOperationsCenter()
        let dupJob = center.startCompare(recordA: record(dupA),
                                         recordB: record(dupB))
        let failJob = center.startCompare(recordA: record(present),
                                          recordB: record(missing))
        #expect(center.runningCount == 2)

        await dupJob.task?.value
        await failJob.task?.value

        #expect(dupJob.state == .finished(summary: PairCompareVerdict.exactDuplicates.title))
        if case .failed = failJob.state {
            // expected
        } else {
            Issue.record("expected .failed, got \(failJob.state)")
        }
        #expect(center.runningCount == 0)
        // Newest-first: the second-started job is the first row.
        #expect(center.jobs.map { $0.id } == [failJob.id, dupJob.id])
    }
}

// MARK: - Per-volume gate policy (pure)

@Suite("MediaVolumeGatePolicy")
struct MediaVolumeGatePolicyTests {

    @Test func hddAllowsExactlyOneReader() {
        #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: .hdd,
                                                   isInternalPath: false) == 1)
    }

    @Test func ssdIsUnrestricted() {
        #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: .ssd,
                                                   isInternalPath: false) == nil)
    }

    // Internal paths are unrestricted regardless of classification —
    // even a (mis)classified HDD tech on an internal path.
    @Test func internalPathIsUnrestricted() {
        for tech in VolumeMediaTech.allCases {
            #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: tech,
                                                       isInternalPath: true) == nil)
        }
    }

    @Test func unclassifiedAllowsTwo() {
        #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: .unknown,
                                                   isInternalPath: false) == 2)
    }

    @Test func networkAndCloudAreGentle() {
        #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: .network,
                                                   isInternalPath: false) == 2)
        #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: .cloud,
                                                   isInternalPath: false) == 2)
    }

    @Test func raidVariantsFallBackToTwo() {
        for tech: VolumeMediaTech in [.raid0, .raid1, .raid5, .raid10] {
            #expect(MediaVolumeGatePolicy.compareSlots(mediaTech: tech,
                                                       isInternalPath: false) == 2)
        }
    }

    @Test func volumeRootForExternalPath() {
        #expect(MediaVolumeGatePolicy.volumeRoot(
            forPath: "/Volumes/MyBook3Terabytes/family/tape7.mxf")
            == "/Volumes/MyBook3Terabytes")
    }

    @Test func volumeRootForInternalPath() {
        #expect(MediaVolumeGatePolicy.volumeRoot(
            forPath: "/Users/rickb/Movies/clip.mov") == "/")
    }

    // Negative: a bare "/Volumes/" prefix with no volume name must not
    // produce a bogus root.
    @Test func volumeRootForBareVolumesPath() {
        #expect(MediaVolumeGatePolicy.volumeRoot(forPath: "/Volumes/") == "/")
    }
}

// MARK: - Badge / kind mapping

@Suite("MediaFileOperationKind badges")
struct MediaFileOperationKindTests {

    @Test func badgeTextMapping() {
        #expect(MediaFileOperationKind.combine.badgeText == "Combine")
        #expect(MediaFileOperationKind.compare.badgeText == "Compare")
        // Verb split 2026-06-10: .extract (Vision facial rip) says
        // "Faces" so it reads distinctly next to .ripFrames "Frames".
        #expect(MediaFileOperationKind.extract.badgeText == "Faces")
        #expect(MediaFileOperationKind.ripFrames.badgeText == "Frames")
    }

    /// WCAG relative luminance of a badge fill in sRGB.
    private func luminance(_ color: Color) -> CGFloat? {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func lin(_ c: CGFloat) -> CGFloat {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(srgb.redComponent)
             + 0.7152 * lin(srgb.greenComponent)
             + 0.0722 * lin(srgb.blueComponent)
    }

    /// Sensor for the 2026-07-31 legibility pass: every badge fill must
    /// be dark enough to carry the badge's WHITE small-caps text. Pins
    /// the property Rick asked for (plain .yellow read as illegible)
    /// instead of exact hues, so future recolors stay honest without
    /// churning this test.
    @Test func badgeFillsCarryWhiteTextLegibly() throws {
        for kind in MediaFileOperationKind.all {
            let lum = try #require(luminance(kind.badgeColor))
            let contrastVsWhite = 1.05 / (lum + 0.05)
            #expect(contrastVsWhite >= 3.0,
                    "\(kind.rawValue) badge fill too light for white text (contrast \(contrastVsWhite))")
        }
    }

    /// Negative sensor: the darkening must not collapse hues together —
    /// every verb keeps a visually distinct fill.
    @Test func badgeFillsArePairwiseDistinct() throws {
        var seen: [(MediaFileOperationKind, NSColor)] = []
        for kind in MediaFileOperationKind.all {
            let srgb = try #require(NSColor(kind.badgeColor).usingColorSpace(.sRGB))
            for (otherKind, other) in seen {
                let dr = srgb.redComponent - other.redComponent
                let dg = srgb.greenComponent - other.greenComponent
                let db = srgb.blueComponent - other.blueComponent
                let distance = (dr * dr + dg * dg + db * db).squareRoot()
                #expect(distance > 0.10,
                        "\(kind.rawValue) and \(otherKind.rawValue) badge fills are near-identical (Δ\(distance))")
            }
            seen.append((kind, srgb))
        }
    }

    // MARK: Kind-as-data sensors (2026-10-08)
    //
    // MediaFileOperationKind became a struct with `static let` instances
    // (was an enum + an exhaustive `style` switch). The compiler no longer
    // proves `all` lists every kind, so these pins do. The fill sensors
    // above (legibility, pairwise distinct) iterate `all`, so they cover
    // every kind only while this list is complete.

    /// The persisted / logged / accessibility-id names, in declaration
    /// order. Pinned exactly: these were the enum's raw values and must
    /// never change. UPDATE THIS LIST (and the count) WHEN ADDING A KIND.
    @Test func allPinsEveryKindInDeclarationOrder() {
        let expected = [
            "combine", "compare", "extract", "ripFrames", "reformat", "analyze", "transcode",
            "cleanup", "trim", "balanceAudio", "rebuildAudio", "verifyAudio", "verifyVideo",
            "checkMedia", "repair", "findPerson", "promote", "verifyArchive", "archiveAngel",
            "deleteDuplicates", "pruneCopies", "findSimilarFootage", "bindFixity", "lockArchive",
            "compareFootage", "fingerprintBackfill", "showAgain", "checkCopies", "fillFullHashes",
            "cleanupTrash", "fingerprintSound", "auditCatalog", "verifyCatalog", "validateCatalog",
            "findMaster", "indexFrames", "estimateProvenance", "remeasureSoundLevels", "findMovedCopies",
            "checkAVSync", "checkIssues",
        ]
        #expect(MediaFileOperationKind.all.count == 41)   // update when adding a kind
        #expect(MediaFileOperationKind.all.map(\.rawValue) == expected)
    }

    /// Every `static let x = Self(` declared in the type is listed in
    /// `all` (the compiler used to prove this for `CaseIterable`). Reads
    /// the source because Swift cannot enumerate static members at run time.
    @Test func everyDeclaredKindIsInAll() throws {
        let src = try SourceTree.appSource(named: "MediaFileOperations.swift")
        let regex = try NSRegularExpression(pattern: #"static let (\w+) = Self\(""#)
        let declared = regex.matches(in: src, range: NSRange(src.startIndex..., in: src)).compactMap {
            Range($0.range(at: 1), in: src).map { String(src[$0]) }
        }
        #expect(declared.count == MediaFileOperationKind.all.count)
        #expect(declared == MediaFileOperationKind.all.map(\.rawValue),
                "a kind is declared but missing from `all`, or listed out of order")
    }

    @Test func rawValuesAndBadgesAreUnique() {
        let all = MediaFileOperationKind.all
        #expect(Set(all.map(\.rawValue)).count == all.count, "duplicate rawValue in MediaFileOperationKind.all")
        #expect(Set(all.map(\.badgeText)).count == all.count, "duplicate badge text in MediaFileOperationKind.all")
        #expect(Set(all).count == all.count, "a kind is listed twice in MediaFileOperationKind.all")
    }

    /// Identity is the rawValue: equal kinds hash equal, distinct kinds
    /// are unequal, and `"\(kind)"` still prints the old case name.
    @Test func identityIsTheRawValue() {
        for kind in MediaFileOperationKind.all {
            #expect(kind == kind)
            #expect("\(kind)" == kind.rawValue)
        }
        #expect(MediaFileOperationKind.repair != .rebuildAudio)
        #expect(Set<MediaFileOperationKind>([.repair, .repair, .checkMedia]).count == 2)
    }

    @Test func repairKindStyle() {
        let k = MediaFileOperationKind.repair
        #expect(k.rawValue == "repair")
        #expect(k.badgeText == "Repair")
        #expect(k.logVerb == "repair")
        #expect(k.style.fill == .init(0.00, 0.25, 0.00))
        #expect(k.hasDetailView)
    }

    // The verdict chip colors must keep matching the retired sheet's
    // palette (green/blue/orange/yellow), plus teal for the perceptual
    // verdict — meaning-wise it sits between blue (packet-identical)
    // and orange (different).
    @Test func verdictChipColors() {
        #expect(PairCompareVerdict.exactDuplicates.displayColor == .green)
        #expect(PairCompareVerdict.sameContentDifferentContainer.displayColor == .blue)
        #expect(PairCompareVerdict.samePerceptualContent.displayColor == .teal)
        #expect(PairCompareVerdict.differentMedia.displayColor == .orange)
        #expect(PairCompareVerdict.sameFile.displayColor == .yellow)
    }
}

// MARK: - State helper

@Suite("MediaFileOperationState.isActive")
struct MediaFileOperationStateTests {

    @Test func activeStates() {
        #expect(MediaFileOperationState.running.isActive)
        #expect(MediaFileOperationState.cancelling.isActive)
    }

    @Test func terminalStates() {
        #expect(!MediaFileOperationState.finished(summary: "ok").isActive)
        #expect(!MediaFileOperationState.failed(message: "x").isActive)
        #expect(!MediaFileOperationState.cancelled.isActive)
    }
}

// MARK: - Duration clock (regression 2026-07-07)
//
// Bug: the operations window rendered `Text(job.startedAt, style:
// .relative)` on EVERY row regardless of state — a self-updating
// counter that never stops, so a 5-minute job read "45 min" when
// glanced at 40 minutes later. Fix: jobs stamp `finishedAt` at their
// terminal transition and `MediaFileOperationClock` freezes the
// duration there. The clock is PURE (injected `now`) so these tests
// evaluate it at a simulated wall-clock 40+ minutes after completion.

@Suite("MediaFileOperationClock — duration freezing")
struct MediaFileOperationClockTests {

    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// The exact bug report: a 5-minute job read 40 minutes later must
    /// say 5 minutes, not 45.
    @Test func finishedJobReadsRunDurationNotWallClock() {
        let d = MediaFileOperationClock.duration(
            state: .finished(summary: "ok"),
            startedAt: t0,
            finishedAt: t0.addingTimeInterval(300),
            at: t0.addingTimeInterval(2700))
        #expect(d == 300)
    }

    @Test func failedJobDurationIsFrozen() {
        let d = MediaFileOperationClock.duration(
            state: .failed(message: "boom"),
            startedAt: t0,
            finishedAt: t0.addingTimeInterval(42),
            at: t0.addingTimeInterval(2700))
        #expect(d == 42)
    }

    @Test func cancelledJobDurationIsFrozen() {
        let d = MediaFileOperationClock.duration(
            state: .cancelled,
            startedAt: t0,
            finishedAt: t0.addingTimeInterval(7),
            at: t0.addingTimeInterval(2700))
        #expect(d == 7)
    }

    // Positive counterpart: ACTIVE jobs keep ticking live.
    @Test func runningJobTicksLive() {
        let d = MediaFileOperationClock.duration(
            state: .running, startedAt: t0, finishedAt: nil,
            at: t0.addingTimeInterval(120))
        #expect(d == 120)
    }

    /// `.cancelling` is still active (task unwinding) — live clock.
    @Test func cancellingJobTicksLive() {
        let d = MediaFileOperationClock.duration(
            state: .cancelling, startedAt: t0, finishedAt: nil,
            at: t0.addingTimeInterval(65))
        #expect(d == 65)
    }

    // Negative: clock skew / bad stamp must never show a negative
    // duration.
    @Test func negativeIntervalsClampToZero() {
        #expect(MediaFileOperationClock.duration(
            state: .running, startedAt: t0, finishedAt: nil,
            at: t0.addingTimeInterval(-5)) == 0)
        #expect(MediaFileOperationClock.duration(
            state: .cancelled, startedAt: t0,
            finishedAt: t0.addingTimeInterval(-5),
            at: t0.addingTimeInterval(2700)) == 0)
    }

    @Test func formatMatchesCombineSectionShape() {
        #expect(MediaFileOperationClock.format(5) == "5s")
        #expect(MediaFileOperationClock.format(312) == "5m 12s")
        #expect(MediaFileOperationClock.format(3900) == "1h 5m")
    }

    @Test func textFormatsFrozenTerminalDuration() {
        let s = MediaFileOperationClock.text(
            state: .finished(summary: "ok"),
            startedAt: t0,
            finishedAt: t0.addingTimeInterval(312),
            at: t0.addingTimeInterval(2700))
        #expect(s == "5m 12s")
    }
}

// MARK: - finishedAt stamping (regression 2026-07-07, model side)
//
// The clock can only freeze if every conformer actually stamps
// `finishedAt` at its terminal transition — including jobs that were
// already terminal before the window ever rendered (the stamp lives in
// the MODEL, not the view, precisely for that case).

@MainActor
@Suite("MediaFileOperationJob finishedAt stamping")
struct MediaFileOperationFinishedAtTests {

    private func record(_ path: String) -> VideoRecord {
        let r = VideoRecord()
        r.filename = (path as NSString).lastPathComponent
        r.fullPath = path
        return r
    }

    /// Derived-state job (PairCompareJob) run to a REAL `.finished`
    /// via two byte-identical temp files (Tier 1 — no ffmpeg), then
    /// the duration is read at a simulated now 40 minutes later: it
    /// must equal the stamped run duration, not the inflated one.
    @Test func compareJobStampsFinishedAtAndClockFreezes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MFOClockTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data(repeating: 0x42, count: 64 * 1024)
        let a = dir.appendingPathComponent("a.bin").path
        let b = dir.appendingPathComponent("b.bin").path
        FileManager.default.createFile(atPath: a, contents: bytes)
        FileManager.default.createFile(atPath: b, contents: bytes)

        let job = PairCompareJob(recordA: record(a), recordB: record(b),
                                 gates: [])
        job.start()
        await job.task?.value

        #expect(!job.state.isActive)
        let stamped = try #require(job.finishedAt)
        let runDuration = stamped.timeIntervalSince(job.startedAt)
        #expect(runDuration >= 0)
        #expect(runDuration < 60)   // a 64 KB Tier-1 compare is seconds at most

        // Glance 40 minutes later — the row must still read the run
        // duration.
        let later = stamped.addingTimeInterval(2400)
        let shown = MediaFileOperationClock.duration(
            state: job.state, startedAt: job.startedAt,
            finishedAt: job.finishedAt, at: later)
        #expect(shown == runDuration)
    }

    /// Derived-state job driven to `.failed` (missing file, Tier 0
    /// stat failure) — the failure path must stamp too.
    @Test func compareJobStampsFinishedAtOnFailure() async throws {
        let missing = "/tmp/MFOClockTests-\(UUID().uuidString)-missing.bin"
        let job = PairCompareJob(recordA: record(missing),
                                 recordB: record(missing + "2"),
                                 gates: [])
        job.start()
        await job.task?.value
        if case .failed = job.state {
            #expect(job.finishedAt != nil)
        } else {
            Issue.record("expected .failed, got \(job.state)")
        }
    }

    /// Stall watchdog path: `handleStall` flips the derived state to
    /// `.failed` IMMEDIATELY (stallReason wins the derivation), but a
    /// Tier-1 hash read blocked in uninterruptible kernel I/O means the
    /// run Task may NEVER unwind to deliver the task-end stamp — so
    /// handleStall itself must stamp, or a volume-drop "failed" row's
    /// clock keeps growing (the original 2026-07-07 bug on the one path
    /// the watchdog exists for).
    @Test func compareJobStallStampsFinishedAtImmediately() {
        let job = PairCompareJob(recordA: record("/tmp/x.mov"),
                                 recordB: record("/tmp/y.mov"),
                                 gates: [])
        // No start(): models the blocked run Task that never returns.
        job.handleStall(silentFor: 90)
        if case .failed = job.state {
            #expect(job.finishedAt != nil)
        } else {
            Issue.record("expected .failed after stall, got \(job.state)")
        }
    }

    /// Cancelled BEFORE start(): the job is terminal instantly and no
    /// run Task will ever end — cancel() itself must stamp, otherwise
    /// finishedAt stays nil and the clock would fall back to "now".
    @Test func compareJobCancelledBeforeStartStampsFinishedAt() {
        let job = PairCompareJob(recordA: record("/tmp/x.mov"),
                                 recordB: record("/tmp/y.mov"),
                                 gates: [])
        job.cancel()
        #expect(job.state == .cancelled)
        #expect(job.finishedAt != nil)
    }

    // (ExtractFramesJob / RipAllFramesJob cancel-stamp tests retired with
    // the two frame-extract verbs, 2026-10-07.)

    /// Stored-state job (TranscodeJob — same `didSet` hook as
    /// Reformat/Analyze/Cleanup): a missing source fails fast, before
    /// any ffmpeg launch, and the terminal transition must stamp. The
    /// frozen reading at +40 min pins the didSet path end-to-end.
    @Test func transcodeJobStampsFinishedAtOnFailure() async throws {
        let missing = "/tmp/MFOClockTests-\(UUID().uuidString)-missing.mov"
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("MFOClockTests-\(UUID().uuidString).mov")
        let job = TranscodeJob(record: record(missing),
                               preset: .editing,
                               outputURL: out,
                               model: VideoScanModel())
        job.start()
        await job.task?.value

        if case .failed = job.state {
            let stamped = try #require(job.finishedAt)
            let later = stamped.addingTimeInterval(2400)
            let shown = MediaFileOperationClock.duration(
                state: job.state, startedAt: job.startedAt,
                finishedAt: job.finishedAt, at: later)
            #expect(shown == stamped.timeIntervalSince(job.startedAt))
        } else {
            Issue.record("expected .failed, got \(job.state)")
        }
    }

    /// Stored-state job #2 (ReformatJob — identical `didSet` hook):
    /// missing source fails fast before ffmpeg; the terminal
    /// transition must stamp.
    @Test func reformatJobStampsFinishedAtOnFailure() async throws {
        let missing = "/tmp/MFOClockTests-\(UUID().uuidString)-missing.mov"
        let job = ReformatJob(record: record(missing),
                              model: VideoScanModel(),
                              orchestrator: nil)
        job.start()
        await job.task?.value

        if case .failed = job.state {
            #expect(job.finishedAt != nil)
        } else {
            Issue.record("expected .failed, got \(job.state)")
        }
    }

    /// Stored-state job #3 (CleanupJob — identical `didSet` hook):
    /// missing source fails fast at the early guard; stamp must fire
    /// there too. (AnalyzeJob shares the same one-line didSet but
    /// needs a live CaptionOrchestrator to run — the compiler-enforced
    /// protocol member plus these three siblings pin the pattern.)
    @Test func cleanupJobStampsFinishedAtOnFailure() async throws {
        let missing = "/tmp/MFOClockTests-\(UUID().uuidString)-missing.mov"
        let source = makeCleanupSourceRecord(path: missing,
                                             durationSeconds: 0,
                                             fieldOrder: "tt")
        let job = CleanupJob(record: source,
                             recipe: CleanupRecipeRegistry.vhsQuickClean,
                             model: VideoScanModel())
        job.start()
        await job.task?.value

        if case .failed = job.state {
            #expect(job.finishedAt != nil)
        } else {
            Issue.record("expected .failed, got \(job.state)")
        }
    }
}
