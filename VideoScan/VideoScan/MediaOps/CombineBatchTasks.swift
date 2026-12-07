import Foundation

// MARK: - CombineBatchTasks (GH #549)
//
// Every Combine batch task that is still alive, so Stop All reaches all of
// them. Before, the model kept ONE task handle — the first batch's — and a
// batch appended while that one ran was never stored: Stop All cancelled the
// first and the appended batch went on muxing with `isCombining == false`.
//
// A batch is registered in the same main-actor turn that creates its task
// and removes itself when its task ends, so "live" here means exactly "has
// not finished unwinding". A cancelled batch stays listed until then: its
// pairs in flight are still being stopped.
//
// Ownership: the model holds one of these (`combineBatches`); only
// `combineAllPairsInternal` adds, only the batch's own task removes, only
// `stopCombine` cancels. It knows nothing about rows or tallies — those are
// DashboardState's (`settleCombineJob`).
//
// (For Rick: a std::unordered_map<id, std::jthread> owned by one thread —
// the main actor is the mutex, so there is no lock.)
//
// Memory: one task handle (a pointer) per live batch; a batch is one
// "Combine" click, so a handful at most, each freed when its batch ends.

@MainActor
final class CombineBatchTasks {
    private var live: [UUID: Task<Void, Never>] = [:]

    /// Batches whose task has not ended yet (running, or cancelled and unwinding).
    var count: Int { live.count }
    /// True when every batch has finished unwinding.
    var isEmpty: Bool { live.isEmpty }

    /// Register a batch. Call it in the turn that created `task`: the task's
    /// body is main-actor isolated, so it cannot reach `ended` before this.
    func add(_ task: Task<Void, Never>, id: UUID) {
        live[id] = task
    }

    /// The batch's task is returning; forget its handle.
    func ended(_ id: UUID) {
        live[id] = nil
    }

    /// Cancel every live batch. Returns how many were told. Cancelling
    /// twice is harmless (Task.cancel is idempotent).
    @discardableResult
    func cancelAll() -> Int {
        for task in live.values { task.cancel() }
        return live.count
    }
}
