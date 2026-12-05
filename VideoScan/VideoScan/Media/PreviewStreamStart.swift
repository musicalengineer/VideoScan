// PreviewStreamStart.swift
// GH #452 — the Preview pane's deferred stream start, with an identity.
//
// On a viewer Mac a file the master must first make an access copy of is not
// playable at once: `MediaStreamClient.prepare` polls the master (up to
// minutes for a long tape) and only then may the pane build its AVPlayer.
// That wait used to be a bare `Task { @MainActor in … }` with no handle and
// no identity, so a Stop, or a click on another row, during the wait let the
// late continuation set `player` / `isPlaying` — sound and picture for a row
// that was no longer the one on screen.
//
// THE SHAPE. One small main-actor object owns the wait:
//   * a TICKET (generation counter) taken when a start begins and compared
//     before the player is touched — a late start whose ticket is no longer
//     current is dropped;
//   * the ROW the start is for (its record id), asked again at the end
//     through the caller's `isCurrentRow` — a second, independent guard
//     should a selection change ever reach the pane without a `cancel()`;
//   * the TASK handle, so `cancel()` (Stop, a row change, the pane going
//     away, any other player start) also stops the polling itself
//     (`prepare` checks cancellation between polls);
//   * the caller's CLOSURES. In the pane they capture the view, whose
//     @State owns this object, so whoever holds them holds the pane's state.
//     They are held HERE, not by the task, and dropped by `cancel()` and when
//     the wait ends: a cancelled start lets go of its owner at once, even
//     while a slow `prepare` is still coming back. The task itself holds
//     only `prepare` and a weak reference to this object.
//     What this cannot do: a pane that goes away WITHOUT calling `cancel()`
//     stays alive (through its own closures) until `prepare` returns — which
//     it always does, bounded by `MediaStreamClient.maximumPolls`. The pane
//     cancels in `onDisappear` (pinned by PreviewStreamStartSourceSensors).
// The pane keeps `player` / `isPlaying`; this type never sees an AVPlayer,
// which is what makes it testable with a slow fake `prepare`.
//
// MEMORY. One Task, one id and three closures at most, whatever the
// catalog's size.
//
// (For Rick: a generation counter as the ABA guard plus a std::jthread-style
// handle — `cancel()` is request_stop(), bumping the generation and
// resetting the std::function members in one call; the same idea as
// `PlaybackAudioChecker`, with the task owned too.)

import Foundation

@MainActor
final class PreviewStreamStart {

    /// What one waiting start needs when `prepare` comes back. Held by this
    /// object so `cancel()` can drop the closures (and what they capture).
    private struct Pending {
        let ticket: Int
        let rowID: UUID
        let isCurrentRow: @MainActor (UUID) -> Bool
        let start: @MainActor () -> Void
        let notReady: @MainActor (MediaStreamClient.PrepareResult) -> Void
    }

    /// Bumped by every `begin` and every `cancel`; a start's ticket is the
    /// value it took.
    private(set) var generation = 0
    private var pending: Pending?
    private var task: Task<Void, Never>?

    /// The row a start is waiting for, nil when none is.
    var pendingRowID: UUID? { pending?.rowID }
    var isPending: Bool { pending != nil }

    /// Drop whatever start is waiting: Stop, a row change, the pane leaving
    /// the screen, or another player starting. Safe to call when nothing is
    /// pending.
    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        pending = nil
    }

    /// Wait for `prepare`, then call `start` — only when the bytes are
    /// ready, this is still the newest start, and `isCurrentRow(rowID)`
    /// still holds. A start already waiting is dropped first (one pane, one
    /// player). `notReady` is told a failed or timed-out prepare of a start
    /// nobody cancelled, so the caller can say so (one log line); a
    /// cancelled start says nothing. The returned task is for tests to
    /// await; the pane ignores it.
    @discardableResult
    func begin(rowID: UUID,
               prepare: @escaping @Sendable () async -> MediaStreamClient.PrepareResult,
               isCurrentRow: @escaping @MainActor (UUID) -> Bool,
               start: @escaping @MainActor () -> Void,
               notReady: @escaping @MainActor (MediaStreamClient.PrepareResult) -> Void = { _ in }) -> Task<Void, Never> {
        cancel()
        let ticket = generation
        pending = Pending(ticket: ticket, rowID: rowID, isCurrentRow: isCurrentRow, start: start, notReady: notReady)
        let waiting = Task { @MainActor [weak self] in
            let result = await prepare()
            guard let self, let mine = self.pending, mine.ticket == ticket else { return }
            // This start is over, whatever its result: nothing is pending.
            self.task = nil
            self.pending = nil
            guard result == .ready else { mine.notReady(result); return }
            guard mine.isCurrentRow(mine.rowID) else { return }
            mine.start()
        }
        task = waiting
        return waiting
    }
}

/// The one log line for a stream the master did not make ready (the pane
/// used to say nothing). Pure, so the words are tested.
enum PreviewStreamStartWords {
    static func notStarted(filename: String, result: MediaStreamClient.PrepareResult) -> String {
        switch result {
        case .ready:
            return "Viewer: preview of \(filename) is ready"
        case .failed(let reason):
            return "Viewer: preview of \(filename) not started — \(reason)"
        case .timedOut:
            return "Viewer: preview of \(filename) not started — the master was still preparing it when the wait ran out"
        }
    }
}
