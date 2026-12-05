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
//   * the ROW the start is for (its path), asked again at the end through
//     the caller's `isCurrentRow` — a second, independent guard should a
//     selection change ever reach the pane without a `cancel()`;
//   * the TASK handle, so `cancel()` (Stop, a row change, the pane going
//     away, any other player start) also stops the polling itself
//     (`prepare` checks cancellation between polls).
// The pane keeps `player` / `isPlaying`; this type never sees an AVPlayer,
// which is what makes it testable with a slow fake `prepare`.
//
// MEMORY. One Task and one path string at most, whatever the catalog's size.
//
// (For Rick: a generation counter as the ABA guard plus a std::jthread-style
// handle — `cancel()` is request_stop() and bumping the generation in one
// call; the same idea as `PlaybackAudioChecker`, with the task owned too.)

import Foundation

@MainActor
final class PreviewStreamStart {

    /// Bumped by every `begin` and every `cancel`; a start's ticket is the
    /// value it took.
    private(set) var generation = 0
    /// The row a start is waiting for, nil when none is.
    private(set) var pendingPath: String?
    private var task: Task<Void, Never>?

    var isPending: Bool { pendingPath != nil }

    /// Drop whatever start is waiting: Stop, a row change, the pane leaving
    /// the screen, or another player starting. Safe to call when nothing is
    /// pending.
    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        pendingPath = nil
    }

    /// Wait for `prepare`, then call `start` — only when the bytes are
    /// ready, this is still the newest start, and `isCurrentRow(path)` still
    /// holds. A start already waiting is dropped first (one pane, one
    /// player). The returned task is for tests to await; the pane ignores it.
    @discardableResult
    func begin(path: String,
               prepare: @escaping @Sendable () async -> MediaStreamClient.PrepareResult,
               isCurrentRow: @escaping @MainActor (String) -> Bool,
               start: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        cancel()
        let ticket = generation
        pendingPath = path
        let waiting = Task { @MainActor [weak self] in
            let result = await prepare()
            guard let self, self.generation == ticket else { return }
            // This start is over, whatever its result: nothing is pending.
            self.task = nil
            self.pendingPath = nil
            guard result == .ready, isCurrentRow(path) else { return }
            start()
        }
        task = waiting
        return waiting
    }
}
