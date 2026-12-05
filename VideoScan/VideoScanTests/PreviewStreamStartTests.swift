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
//   * REVIEW 12/04: a cancelled start releases an owner its closures hold
//     (red before: the task held them); the row guard compares record ids;
//     every player start is preceded by a cancel; the pane cancels on
//     disappear; a failed or timed-out prepare is one log line.
// Media matrix: N/A — no media is opened; the pane's AVPlayer construction
// is not in this type.
//
// Suites: PreviewStreamStartTests · PreviewStreamStartSourceSensors

import Foundation
import Testing
@testable import VideoScan

/// What the fake pane did: the rows a player was started for, in order.
@MainActor
private final class Pane {
    var started: [UUID] = []
    var selected: UUID?
    var notReady: [MediaStreamClient.PrepareResult] = []
}

/// A pane as the real one is: it OWNS its starter, and the closures it hands
/// over capture it (review 12/04).
@MainActor
private final class OwningPane {
    let starter = PreviewStreamStart()
    var selected: UUID?
    var started = 0
}

/// A `prepare` that ignores cancellation altogether and comes back only when
/// the test says so — a transport call that cannot be interrupted.
private final class StubbornPrepare: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false
    func callAsFunction() async -> MediaStreamClient.PrepareResult {
        await withCheckedContinuation { c in
            let now = lock.withLock { () -> Bool in
                if released { return true }
                waiter = c
                return false
            }
            if now { c.resume() }
        }
        return .ready
    }
    func release() {
        let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiter = nil }
            return waiter
        }
        c?.resume()
    }
}

private let rowA = UUID(), rowB = UUID()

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

    private func begin(_ starter: PreviewStreamStart, _ pane: Pane, row: UUID,
                       prepare: @escaping @Sendable () async -> MediaStreamClient.PrepareResult) -> Task<Void, Never> {
        pane.selected = row
        return starter.begin(rowID: row, prepare: prepare,
                             isCurrentRow: { pane.selected == $0 },
                             start: { pane.started.append(row) },
                             notReady: { pane.notReady.append($0) })
    }

    // MARK: Regression

    /// The issue's own case: Stop while the master is still preparing.
    @Test func stopDuringASlowPrepareNeverStartsAPlayer() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, row: rowA, prepare: slow())
        #expect(starter.isPending && starter.pendingRowID == rowA)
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
        let first = begin(starter, pane, row: rowA, prepare: slowA())
        starter.cancel()                       // the selection moved
        let second = begin(starter, pane, row: rowB, prepare: { .ready })
        await second.value
        slowA.finish()
        await first.value
        #expect(pane.started == [rowB], "the row that was left started a player too: \(pane.started)")
    }

    /// Play pressed twice on one pane: the newer start replaces the older
    /// one without anyone calling cancel.
    @Test func aSecondStartReplacesTheFirst() async {
        let starter = PreviewStreamStart(), pane = Pane(), slowA = SlowPrepare()
        let first = begin(starter, pane, row: rowA, prepare: slowA())
        let second = begin(starter, pane, row: rowB, prepare: { .ready })
        await second.value
        slowA.finish()
        await first.value
        #expect(pane.started == [rowB], "\(pane.started)")
    }

    /// Row identity, independent of the ticket: the selection moved and
    /// nobody told the starter. The ticket is still current; the row is not.
    @Test func aStartForARowNoLongerSelectedIsDroppedEvenWithACurrentTicket() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, row: rowA, prepare: slow())
        pane.selected = rowB    // no cancel()
        slow.finish()
        await waiting.value
        #expect(pane.started.isEmpty, "a player started for a row that is not the selected one: \(pane.started)")
        #expect(!starter.isPending, "the finished wait is not left pending")
    }

    /// Stop does not only ignore the late answer: it cancels the wait, so
    /// the polling of the master ends.
    @Test func stopCancelsTheWaitItself() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, row: rowA, prepare: slow())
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
        let waiting = begin(starter, pane, row: rowA,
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
        let waiting = begin(starter, pane, row: rowA, prepare: slow())
        #expect(pane.started.isEmpty, "nothing starts before the bytes are ready")
        slow.finish()
        await waiting.value
        #expect(pane.started == [rowA])
        #expect(!starter.isPending && starter.pendingRowID == nil)
    }

    @Test func aFailedOrTimedOutPrepareNeverStartsAPlayer() async {
        for result in [MediaStreamClient.PrepareResult.failed(reason: "ffmpeg exit 1"), .timedOut] {
            let starter = PreviewStreamStart(), pane = Pane()
            await begin(starter, pane, row: rowA, prepare: { result }).value
            #expect(pane.started.isEmpty, "\(result) started a player")
            #expect(!starter.isPending)
            #expect(pane.notReady == [result], "a start nobody cancelled says why it did not play, once")
        }
    }

    /// The one log line (review 12/04: the pane said nothing).
    @Test func theNotStartedLineNamesTheFileAndTheReason() {
        #expect(PreviewStreamStartWords.notStarted(filename: "tape.mxf", result: .failed(reason: "ffmpeg exit 1"))
                == "Viewer: preview of tape.mxf not started — ffmpeg exit 1")
        #expect(PreviewStreamStartWords.notStarted(filename: "tape.mxf", result: .timedOut)
                == "Viewer: preview of tape.mxf not started — the master was still preparing it when the wait ran out")
    }

    /// A start that was cancelled reports nothing: Stop is not a failure
    /// (a cancelled real prepare comes back `.timedOut`).
    @Test func aCancelledStartReportsNothing() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let waiting = begin(starter, pane, row: rowA, prepare: slow(.timedOut))
        starter.cancel()
        slow.finish()
        await waiting.value
        #expect(pane.notReady.isEmpty && pane.started.isEmpty)
    }

    /// Stop, then Play again on the same row: the new start is its own.
    @Test func aStartAfterAStopPlays() async {
        let starter = PreviewStreamStart(), pane = Pane(), slow = SlowPrepare()
        let stopped = begin(starter, pane, row: rowA, prepare: slow())
        starter.cancel()
        let again = begin(starter, pane, row: rowA, prepare: { .ready })
        await again.value
        slow.finish()
        await stopped.value
        #expect(pane.started == [rowA], "exactly one player, the second click's: \(pane.started)")
    }

    // MARK: Isolation

    @Test func cancelWithNothingPendingAndCancelTwiceAreHarmless() async {
        let starter = PreviewStreamStart(), pane = Pane()
        starter.cancel()
        starter.cancel()
        #expect(!starter.isPending)
        await begin(starter, pane, row: rowA, prepare: { .ready }).value
        #expect(pane.started == [rowA], "earlier cancels do not poison the next start")
        starter.cancel()
        starter.cancel()
        #expect(pane.started.count == 1)
    }

    /// The pane (and its starter) went away during the wait.
    @Test func aStartWhoseOwnerIsGoneDoesNothing() async {
        let pane = Pane(), slow = SlowPrepare()
        var starter: PreviewStreamStart? = PreviewStreamStart()
        let waiting = starter?.begin(rowID: rowA, prepare: slow(), isCurrentRow: { _ in true },
                                     start: { pane.started.append(rowA) })
        starter = nil
        slow.finish()
        await waiting?.value
        #expect(pane.started.isEmpty)
    }

    /// Review 12/04: in the pane the closures capture the view whose @State
    /// owns the starter, so whoever holds the closures holds the pane. They
    /// were held by the waiting TASK, so a cancelled start kept its owner
    /// alive until `prepare` came back. Now `cancel()` drops them: the pane
    /// is released at once, while a prepare that cannot be interrupted is
    /// still out — and when it does come back, nothing starts.
    @Test func aCancelledStartReleasesAnOwnerItsClosuresHold() async {
        let stubborn = StubbornPrepare()
        var pane: OwningPane? = OwningPane()
        weak var stillAlive = pane
        pane?.selected = rowA
        let waiting = pane?.starter.begin(
            rowID: rowA,
            prepare: { await stubborn() },
            isCurrentRow: { [pane] in pane?.selected == $0 },
            start: { [pane] in pane?.started += 1 })
        pane?.starter.cancel()                       // what the pane's onDisappear does
        pane = nil
        #expect(stillAlive == nil, "the cancelled start still holds the pane's state (through its closures)")
        stubborn.release()
        await waiting?.value
        #expect(stillAlive == nil)
    }

    /// The limit, stated: with NO cancel, a pane whose closures hold it
    /// lives until `prepare` returns — then it is let go.
    @Test func anAbandonedStartLetsGoOfItsOwnerWhenPrepareReturns() async {
        let stubborn = StubbornPrepare()
        var pane: OwningPane? = OwningPane()
        weak var stillAlive = pane
        pane?.selected = rowB                        // the row is no longer rowA
        let waiting = pane?.starter.begin(
            rowID: rowA,
            prepare: { await stubborn() },
            isCurrentRow: { [pane] in pane?.selected == $0 },
            start: { [pane] in pane?.started += 1 })
        pane = nil
        stubborn.release()
        await waiting?.value
        #expect(stillAlive == nil, "the finished wait keeps the pane's state alive")
    }

    // MARK: Scale

    /// Arrowing through 10,000 rows with Play held: every start replaces the
    /// one before it. One player at the end, one task alive at a time.
    @Test func tenThousandReplacedStartsLeaveOne() async {
        let starter = PreviewStreamStart(), pane = Pane()
        let clock = ContinuousClock.now
        var tasks: [Task<Void, Never>] = []
        tasks.reserveCapacity(10_000)
        let rows = (0..<10_000).map { _ in UUID() }
        for row in rows {
            tasks.append(begin(starter, pane, row: row, prepare: { .ready }))
        }
        for task in tasks { await task.value }
        let elapsed = ContinuousClock.now - clock
        #expect(pane.started == [rows[9_999]], "\(pane.started.count) players started")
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

    /// Review 12/04: every start of a player — local, native stream, the
    /// deferred one — first drops a start still waiting (`cancel()`, or
    /// `begin`, which cancels), inside the same function.
    @Test func everyPlayerStartIsPrecededByACancel() throws {
        let lines = try Self.paneCode()
        let starts = lines.indices.filter { lines[$0].contains("player = AVPlayer(") }
        try #require(starts.count >= 4, "the pane's player starts moved (\(starts.count) found) — update the sensor")
        for line in starts {
            let top = try #require(lines[..<line].lastIndex { $0.contains("func ") }, "no enclosing function above code line \(line + 1)")
            #expect(lines[top..<line].contains { $0.contains("streamStart.cancel()") || $0.contains("streamStart.begin(") },
                    "a player starts near code line \(line + 1) with a stream start possibly still waiting — its late 'ready' would replace this player")
        }
    }

    /// The pane going away cancels the wait (the starter cannot know).
    @Test func thePaneCancelsWhenItDisappears() throws {
        let lines = try Self.paneCode()
        let at = try #require(lines.firstIndex { $0.contains(".onDisappear {") }, "the pane's onDisappear moved — update the sensor")
        #expect(lines[at...min(at + 3, lines.count - 1)].contains { $0.contains("streamStart.cancel()") },
                "the pane leaves the screen without cancelling a stream start still waiting")
    }

    /// The row guard compares record ids, and a failed prepare is logged.
    @Test func theDeferredStartIsKeyedByRecordIDAndLogsAFailure() throws {
        let code = try Self.paneCode().joined(separator: "\n")
        #expect(code.contains("rowID: rec.id,"))
        #expect(code.contains("isCurrentRow: { selectedRecord?.id == $0 },"), "the second guard compares paths, not record ids")
        #expect(code.contains("notReady: { appLog.write(PreviewStreamStartWords.notStarted(filename: name, result: $0)) })"),
                "a failed or timed-out prepare is not written to the log sink")
    }

    /// The wait is owned: the pane starts it through the ticketed seam and
    /// has no bare task around `prepare`.
    @Test func thePaneHasNoUnownedPrepareTask() throws {
        let lines = try Self.paneCode()
        let prepares = lines.indices.filter { lines[$0].contains("MediaStreamClient().prepare(") }
        try #require(prepares.count == 1, "the pane's stream prepare moved (\(prepares.count) found) — update the sensor")
        for line in prepares {
            let window = lines[max(0, line - 5)...line]
            #expect(window.contains { $0.contains("streamStart.begin(") },
                    "MediaStreamClient().prepare is awaited outside streamStart.begin — no ticket, no cancellation")
            #expect(!window.contains { $0.contains("Task {") }, "a bare Task around prepare has no handle to cancel")
        }
    }
}
