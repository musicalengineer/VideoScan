// PreviewStreamStartTests.swift
// GH #452 — the Preview pane's deferred stream start had no cancellation and
// no row identity. On a viewer Mac, a file the master must first make an
// access copy of waits in `MediaStreamClient.prepare`; a Stop, or a click on
// another row, during that wait let the late continuation set `player` /
// `isPlaying` for a row no longer on screen.
//
// Pins:
//   * REGRESSION (red before the fix): Stop during a slow fake `prepare` →
//     no player start; a row change during it → only the new row starts; a
//     second Play replaces the first; a row that is no longer the selected
//     one at the end is dropped even with a current ticket; Stop reaches the
//     wait itself (the polling stops).
//   * LOGIC: an undisturbed start runs once; a failed or timed-out prepare
//     never starts a player; nothing stays pending afterwards.
//   * ISOLATION: cancel with nothing pending, cancel twice, a start whose
//     owner is gone.
//   * SCALE: 10,000 starts replaced one after another — one start, bounded.
//   * SOURCE SENSOR: every teardown of the pane's player also cancels the
//     pending start, and the pane has no unowned `prepare` task.
// Media matrix: N/A — no media is opened; the pane's AVPlayer construction
// is not in this type.
//
// Suites: PreviewStreamStartTests · PreviewStreamStartSourceSensors

import Foundation
import Testing
@testable import VideoScan

/// What the fake pane did: the paths a player was started for, in order.
@MainActor
private final class Pane {
    var started: [String] = []
    var selected: String?
}

/// A `prepare` that waits until the test opens it, then reports `result`.
/// When its task is cancelled it comes back at once STILL saying `result` —
/// a network call that completed anyway — so only the ticket can drop the
/// answer; `sawCancellation` records that the cancel reached it.
private struct SlowPrepare: Sendable {
    let gate: AsyncStream<Void>
    let open: AsyncStream<Void>.Continuation
    let sawCancellation = Flag()

    init() { (gate, open) = AsyncStream<Void>.makeStream() }

    func callAsFunction(_ result: MediaStreamClient.PrepareResult = .ready) -> @Sendable () async -> MediaStreamClient.PrepareResult {
        { [gate, sawCancellation] in
            for await _ in gate { break }
            // An AsyncStream iteration ends at once in a cancelled task.
            if Task.isCancelled { sawCancellation.set() }
            return result
        }
    }

    func finish() { open.yield(()); open.finish() }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
    var count: Int { lock.withLock { n } }
}

@Suite("Preview pane — a late stream start never plays for a row that was stopped or left (GH #452)")
@MainActor
struct PreviewStreamStartTests {

    private func begin(_ starter: PreviewStreamStart, _ pane: Pane, path: String,
                       prepare: @escaping @Sendable () async -> MediaStreamClient.PrepareResult) -> Task<Void, Never> {
        pane.selected = path
        return starter.begin(path: path, prepare: prepare,
                             isCurrentRow: { pane.selected == $0 },
                             start: { pane.started.append(path) })
    }

    // MARK: Regression

    /// The issue's own case: Stop while the master is still preparing.
    @Test func stopDuringASlowPrepareNeverStartsAPlayer() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slow())
        #expect(starter.isPending && starter.pendingPath == "/Volumes/X9/a.mxf")
        starter.cancel()                       // Stop
        slow.finish()                          // …and only now the master says "ready"
        await waiting.value
        #expect(pane.started.isEmpty, "a player started after Stop: \(pane.started)")
        #expect(!starter.isPending)
    }

    /// The other case: another row is clicked (and played) during the wait.
    /// The first row's "ready" arrives last and must not replace the player.
    @Test func aRowChangeDuringASlowPrepareStartsOnlyTheNewRow() async {
        let starter = PreviewStreamStart(), pane = Pane(), slowA = SlowPrepare()
        let first = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slowA())
        starter.cancel()                       // the selection moved
        let second = begin(starter, pane, path: "/Volumes/X9/b.mxf", prepare: { .ready })
        await second.value
        slowA.finish()
        await first.value
        #expect(pane.started == ["/Volumes/X9/b.mxf"], "the row that was left started a player too: \(pane.started)")
    }

    /// Play pressed twice on one pane: the newer start replaces the older
    /// one without anyone calling cancel.
    @Test func aSecondStartReplacesTheFirst() async {
        let starter = PreviewStreamStart(), pane = Pane(), slowA = SlowPrepare()
        let first = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slowA())
        let second = begin(starter, pane, path: "/Volumes/X9/b.mxf", prepare: { .ready })
        await second.value
        slowA.finish()
        await first.value
        #expect(pane.started == ["/Volumes/X9/b.mxf"], "\(pane.started)")
    }

    /// Row identity, independent of the ticket: the selection moved and
    /// nobody told the starter. The ticket is still current; the row is not.
    @Test func aStartForARowNoLongerSelectedIsDroppedEvenWithACurrentTicket() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slow())
        pane.selected = "/Volumes/X9/b.mxf"    // no cancel()
        slow.finish()
        await waiting.value
        #expect(pane.started.isEmpty, "a player started for a row that is not the selected one: \(pane.started)")
        #expect(!starter.isPending, "the finished wait is not left pending")
    }

    /// Stop does not only ignore the late answer: it cancels the wait, so
    /// the polling of the master ends.
    @Test func stopCancelsTheWaitItself() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slow())
        starter.cancel()
        slow.finish()
        await waiting.value
        #expect(slow.sawCancellation.isSet, "the prepare task was never cancelled — it would poll the master to the end")
        #expect(pane.started.isEmpty)
    }

    /// The same, through the real client: a master that answers "preparing"
    /// for ever is polled only until Stop.
    @Test func stopEndsTheRealClientsPolling() async {
        let starter = PreviewStreamStart(), pane = Pane()
        let calls = Calls()
        let (polled, signal) = AsyncStream<Void>.makeStream()
        let client = MediaStreamClient(
            transport: { _ in
                if calls.next() == 3 { signal.yield(()) }
                return (202, Data("{\"state\":\"preparing\",\"seconds\":1}".utf8))
            },
            sleep: { _ in await Task.yield() }, pollInterval: .milliseconds(1), maximumPolls: 20_000)
        let stream = URL(fileURLWithPath: "/api/media/x"), status = URL(fileURLWithPath: "/api/media/x/status")
        let waiting = begin(starter, pane, path: "/Volumes/X9/a.mxf",
                            prepare: { await client.prepare(streamURL: stream, statusURL: status) })
        for await _ in polled { break }        // it is polling
        starter.cancel()
        await waiting.value
        let atStop = calls.count
        #expect(atStop < 20_000, "the client polled to its limit (\(atStop) requests) — Stop never reached it")
        await Task.yield()
        #expect(calls.count == atStop, "the master was polled after the wait ended")
        #expect(pane.started.isEmpty)
    }

    // MARK: Logic

    @Test func anUndisturbedStartRunsOnceAndLeavesNothingPending() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slow())
        #expect(pane.started.isEmpty, "nothing starts before the bytes are ready")
        slow.finish()
        await waiting.value
        #expect(pane.started == ["/Volumes/X9/a.mxf"])
        #expect(!starter.isPending && starter.pendingPath == nil)
    }

    @Test func aFailedOrTimedOutPrepareNeverStartsAPlayer() async {
        for result in [MediaStreamClient.PrepareResult.failed(reason: "ffmpeg exit 1"), .timedOut] {
            let starter = PreviewStreamStart(), pane = Pane()
            await begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: { result }).value
            #expect(pane.started.isEmpty, "\(result) started a player")
            #expect(!starter.isPending)
        }
    }

    /// Stop, then Play again on the same row: the new start is its own.
    @Test func aStartAfterAStopPlays() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let stopped = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: slow())
        starter.cancel()
        let again = begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: { .ready })
        await again.value
        slow.finish()
        await stopped.value
        #expect(pane.started == ["/Volumes/X9/a.mxf"], "exactly one player, the second click's: \(pane.started)")
    }

    // MARK: Isolation

    @Test func cancelWithNothingPendingAndCancelTwiceAreHarmless() async {
        let starter = PreviewStreamStart(), pane = Pane()
        starter.cancel()
        starter.cancel()
        #expect(!starter.isPending)
        await begin(starter, pane, path: "/Volumes/X9/a.mxf", prepare: { .ready }).value
        #expect(pane.started == ["/Volumes/X9/a.mxf"], "earlier cancels do not poison the next start")
        starter.cancel()
        starter.cancel()
        #expect(pane.started.count == 1)
    }

    /// The pane (and its starter) went away during the wait.
    @Test func aStartWhoseOwnerIsGoneDoesNothing() async {
        let pane = Pane(), slow = SlowPrepare()
        var starter: PreviewStreamStart? = PreviewStreamStart()
        let waiting = starter?.begin(path: "/Volumes/X9/a.mxf", prepare: slow(), isCurrentRow: { _ in true },
                                     start: { pane.started.append("/Volumes/X9/a.mxf") })
        starter = nil
        slow.finish()
        await waiting?.value
        #expect(pane.started.isEmpty)
    }

    // MARK: Scale

    /// Arrowing through 10,000 rows with Play held: every start replaces the
    /// one before it. One player at the end, one task alive at a time.
    @Test func tenThousandReplacedStartsLeaveOne() async {
        let starter = PreviewStreamStart(), pane = Pane()
        let clock = ContinuousClock.now
        var tasks: [Task<Void, Never>] = []
        tasks.reserveCapacity(10_000)
        for i in 0..<10_000 {
            tasks.append(begin(starter, pane, path: "/Volumes/X9/clip\(i).mxf", prepare: { .ready }))
        }
        for task in tasks { await task.value }
        let elapsed = ContinuousClock.now - clock
        #expect(pane.started == ["/Volumes/X9/clip9999.mxf"], "\(pane.started.count) players started")
        #expect(!starter.isPending)
        #expect(elapsed < PerformanceLane.debugCeiling(.seconds(2)), "10,000 replaced starts took \(elapsed)")
    }
}

// MARK: - Source sensor

@Suite("Preview pane — every player teardown cancels the pending stream start (GH #452)")
struct PreviewStreamStartSourceSensors {

    private static func paneCode() throws -> [String] {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VideoScan", isDirectory: true)
        let lines = try String(contentsOf: app.appendingPathComponent("Catalog/CatalogHelpers.swift"), encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
        // The pane is CatalogContent: everything above the table cell views.
        let end = try #require(lines.firstIndex { $0.contains("// MARK: - Table Cell Views") },
                               "CatalogHelpers.swift's layout changed — update the sensor")
        return lines[..<end].filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// Stop, a row change, the live-preview mode's stop and start: each one
    /// that clears the player also cancels a start still waiting.
    @Test func everyPlayerTeardownCancelsThePendingStart() throws {
        let lines = try Self.paneCode()
        let teardowns = lines.indices.filter { lines[$0].contains("player = nil") }
        try #require(teardowns.count >= 4, "the pane's player teardowns moved (\(teardowns.count) found) — update the sensor")
        for line in teardowns {
            let window = lines[max(0, line - 4)...line]
            #expect(window.contains { $0.contains("streamStart.cancel()") },
                    "the player is cleared near code line \(line + 1) without cancelling the pending stream start — a late 'ready' would start it again")
        }
    }

    /// The wait is owned: the pane starts it through the ticketed seam and
    /// has no bare task around `prepare`.
    @Test func thePaneHasNoUnownedPrepareTask() throws {
        let lines = try Self.paneCode()
        let prepares = lines.indices.filter { lines[$0].contains("MediaStreamClient().prepare(") }
        try #require(prepares.count == 1, "the pane's stream prepare moved (\(prepares.count) found) — update the sensor")
        for line in prepares {
            let window = lines[max(0, line - 4)...line]
            #expect(window.contains { $0.contains("streamStart.begin(") },
                    "MediaStreamClient().prepare is awaited outside streamStart.begin — no ticket, no cancellation")
            #expect(!window.contains { $0.contains("Task {") }, "a bare Task around prepare has no handle to cancel")
        }
    }
}
