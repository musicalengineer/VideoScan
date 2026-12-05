// CatalogLaunchWaitPriorityTests.swift
// GH #431 — priority inversion at launch. `CatalogLaunchWait.run` blocks its
// caller (the main thread, user-interactive) on a semaphore while the work
// runs in a detached task. The task was created with no priority, so it ran
// at Default: a user-interactive thread waiting on a Default one, with no
// owner on the semaphore for the kernel to lend priority through (525 Xcode
// runtime warnings in the M4 regression stage, 394 of them here).
//
// Pins:
//   * REGRESSION (red before the fix): work waited for from the main thread
//     runs at user-initiated — the highest a Swift task runs at — not Default.
//   * LOGIC: `workPriority` — the higher of the thread's QoS and the task's
//     priority, never below `.medium` (what the work got before), never above
//     `.userInitiated`.
//   * ORDER / CONTENT unchanged: the value comes back, calls made one after
//     another run one after another, a call from a low-priority task is not
//     lowered below what it got before.
// Scale, media matrix: N/A (one task start per call; no media).
//
// Suite: CatalogLaunchWaitPriorityTests

import Foundation
import Testing
@testable import VideoScan

@Suite("CatalogLaunchWait — the work runs at the waiter's priority (GH #431)")
struct CatalogLaunchWaitPriorityTests {

    /// The launch's own shape: the main thread waits. The work must not be
    /// left at Default behind it.
    @Test @MainActor func workWaitedForOnTheMainThreadRunsAtUserInitiated() {
        #expect(Thread.isMainThread)
        let ran = CatalogLaunchWait.run { Task.currentPriority }
        #expect(ran == .userInitiated,
                "the main thread blocked on work running at \(ran) — a user-interactive thread waiting on a lower-priority task (GH #431)")
    }

    /// A waiter below Default is not a reason to slow the work down: it
    /// keeps what it had before the fix.
    @Test func workWaitedForByALowPriorityTaskIsNotLowered() async {
        let ran = await Task.detached(priority: .background) {
            CatalogLaunchWait.run { Task.currentPriority }
        }.value
        #expect(ran >= .medium, "the work ran at \(ran), below the Default it had before")
    }

    @Test func workPriorityIsTheWaitersBoundedByMediumAndUserInitiated() {
        let rows: [(qos: qos_class_t, task: TaskPriority, expect: TaskPriority)] = [
            (QOS_CLASS_USER_INTERACTIVE, .medium, .userInitiated),     // the launch: main thread, any task
            (QOS_CLASS_USER_INTERACTIVE, .background, .userInitiated),
            (QOS_CLASS_USER_INITIATED, .medium, .userInitiated),
            (QOS_CLASS_DEFAULT, .userInitiated, .userInitiated),       // the task outranks its thread
            (QOS_CLASS_DEFAULT, .medium, .medium),
            (QOS_CLASS_UTILITY, .utility, .medium),                    // never lowered
            (QOS_CLASS_BACKGROUND, .background, .medium),
            (QOS_CLASS_UNSPECIFIED, .low, .medium),                    // a thread with no QoS class
            (QOS_CLASS_UNSPECIFIED, .high, .userInitiated),
        ]
        for row in rows {
            #expect(CatalogLaunchWait.workPriority(threadQoS: row.qos, taskPriority: row.task) == row.expect,
                    "thread QoS \(row.qos.rawValue), task \(row.task)")
        }
    }

    /// Only the priority changed: each call still returns its own work's
    /// value, and calls made one after another run one after another.
    @Test @MainActor func valuesAndOrderAreUnchanged() {
        let log = OrderLog()
        var returned: [Int] = []
        for i in 0..<50 {
            returned.append(CatalogLaunchWait.run { await log.append(i); return i * 2 })
        }
        #expect(returned == (0..<50).map { $0 * 2 })
        #expect(CatalogLaunchWait.run { await log.entries } == Array(0..<50))
    }

    private actor OrderLog {
        private(set) var entries: [Int] = []
        func append(_ i: Int) { entries.append(i) }
    }
}
