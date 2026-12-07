//
//  VideoScanApp.swift
//  VideoScan
//
//  Created by rickb on 3/15/26.
//

import SwiftUI
import AppKit
import os
import VideoScanCore

/// Quit-path diagnostics — `log stream --predicate 'subsystem ==
/// "Rick-Breen.VideoScan" && category == "shutdown"'` to watch a quit.
private let shutdownLogger = Logger(subsystem: "Rick-Breen.VideoScan", category: "shutdown")

// MARK: - App Lifecycle Log (DI via LogSink)
//
// Persistent file at ~/Library/Logs/VideoScan/videoscan.log — accumulates
// across launches so you can read "started X, quit Y, started Z" history
// by `tail` or Console.app. Distinct from per-scan PersistentLog instances
// (which truncate per job) and from the macOS unified log (`log show`).
//
// `appLog` is typed as `LogSink` (a protocol — see LogSink.swift). In
// production it is always `productionAppLog`: a `PersistentLog` writing to
// videoscan.log. Under a test host that default is a `NullLogSink`, so a
// test that binds nothing cannot pollute the user's real log.
//
// THE TEST SEAM (2026-11-20; VideoScanCore/TaskTreeScope.swift). `appLog`
// is a GET-ONLY computed global. A test that wants to assert on log lines
// binds a sink for its own task tree — `withAppLog(sink) { … }` — and while
// that scope is live, lines logged from that tree go to the bound sink
// INSTEAD of the production one. Nothing can assign `appLog`: the old
// process-global swap (one global ⇒ `.serialized` suites, and still
// cross-suite races) no longer compiles, and a sensor keeps it out.
//
// Cost in production: one task-local read per log line and a nil check —
// no lock, no allocation (Core's log-seam tests measure it; the write that
// follows is a DateFormatter + write(2) + fsync).
//
// (C++: `appLog` used to be a namespace-scope `ILogSink*` that tests
// overwrote. It is now an inline function `ILogSink& appLog()` returning
// `tls_scoped ? *tls_scoped : production` — where the "thread_local"
// follows the coroutine and its children rather than the OS thread.)
var appLog: LogSink {
    AppLogRouting.resolve(scoped: LogScope.current, production: productionAppLog)
}

/// The one production sink. A `let`: nothing reassigns it, ever.
/// (Swift's global `let` is a lazily, thread-safely initialised constant —
/// a function-local `static const` in C++ terms.)
let productionAppLog: LogSink = makeDefaultAppLog()

/// The routing rule, as a pure function so a test can pin it against a
/// real file sink: nothing bound → the production sink ITSELF (no wrapper,
/// no tee); a sink bound → that sink, and nothing reaches production.
enum AppLogRouting {
    @inline(__always)
    static func resolve(scoped: (any TaskScopedLogSink)?, production: LogSink) -> LogSink {
        guard let scoped else { return production }      // production: always this line
        // Test scopes only from here. Every sink bound through
        // `withAppLog` IS a LogSink, so the cast succeeds; the adapter
        // covers a bare Core sink (Core's own recording sink included).
        // (C++: a dynamic_cast across two interfaces of the same object.)
        return (scoped as? any LogSink) ?? ScopedLogSinkAdapter(scoped)
    }
}

/// Gives a Core-only `TaskScopedLogSink` the app's `LogSink` shape.
final class ScopedLogSinkAdapter: LogSink {
    let base: any TaskScopedLogSink
    init(_ base: any TaskScopedLogSink) { self.base = base }
    var name: String { "scoped" }
    var fileURL: URL? { nil }
    func start(append: Bool) {}
    func write(_ line: String) { base.write(line) }
    func flush() {}
    func close() {}
}

/// Builds `productionAppLog`. Returns a
/// production `PersistentLog` opened on videoscan.log, OR a discarding
/// `NullLogSink` if we detect we're being hosted by XCTest / Swift
/// Testing. Test code binds its own sink (`withAppLog`) when it wants to
/// assert on output — the NullLogSink is the safe default so an unscoped
/// line can't write to the user's real videoscan.log.
private func makeDefaultAppLog() -> LogSink {
    if appLogIsRunningUnderTests {
        return NullLogSink(name: "videoscan-null")
    }
    let log = PersistentLog(name: "videoscan")
    log.start(append: true)
    return log
}

/// Mirrors CatalogStore.isRunningTests so the default appLog sink is
/// consistent with the codebase's other test-environment checks.
private let appLogIsRunningUnderTests: Bool = TestEnvironment.isTestHost  // codex #1713: the shared detector

// MARK: - App Delegate (RAM disk lifecycle)

/// We use an NSApplicationDelegate solely so we can:
///   1. Reap any orphaned VideoScan_Temp RAM disks left over from a previous
///      launch that crashed or was force-quit before unmount could run.
///   2. Force-detach our RAM disk on a normal Cmd-Q so we never leak one.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by VideoScanApp at launch so the delegate can flush the catalog
    /// snapshot synchronously on Cmd-Q.
    weak var catalogModel: VideoScanModel?

    /// Set by VideoScanApp at launch — the quit guard below consults it
    /// so a Cmd-Q can't silently kill in-flight file operations.
    weak var fileOpsCenter: MediaFileOperationsCenter?

    /// Set by VideoScanApp at launch — the quit path drains in-flight
    /// VLM (MLX) inference before letting termination proceed, so
    /// `exit()` never tears down Metal underneath running GPU work.
    /// See MLXShutdown.swift for the full crash story.
    weak var captionOrchestrator: CaptionOrchestrator?

    /// Set by VideoScanApp at launch — quit waits for a person-refresh
    /// Apply / Undo that is writing (GH #560).
    weak var personRefreshCenter: PersonRefreshCenter?

    /// Max seconds applicationShouldTerminate waits for the VLM batch
    /// to drain. A single Qwen2.5-VL generation step is sub-second;
    /// the cooperative cancel usually lands within one frame's
    /// inference, so 5s is generous without making Cmd-Q feel hung.
    static let vlmDrainDeadline: TimeInterval = 5.0

    /// True when the quit-time VLM drain hit its deadline. willTerminate
    /// then SKIPS the MLX stream synchronize (it would block behind the
    /// still-running generation) and relies on the `_exit` backstop.
    private var vlmDrainTimedOut = false

    /// Quit-scoped (Codex #381): work this quit already stopped, named in the
    /// catalog alerts as not restarted when VideoScan stays open; cleared
    /// when it does.
    private var stoppedForQuit: [String] = []
    /// The rescue copy written before the quit was approved (GH #356 /
    /// Codex #381 P1): willTerminate writes no second copy of the same state.
    private var quitRescue: CatalogQuitRecovery.RescueCopy?

    /// True when the app is launched as a test host (unit tests). Runner
    /// signals only — the shared detector, codex #1713.
    static var isRunningTests: Bool {
        TestEnvironment.isUnitTestProcess
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // No macOS window tabs (Rick 2026-10-04): on macOS 27 the grey tab
        // strip's "+" cloned the main window — a second ContentView over the
        // same models that findMainWindow() can't tell apart. Set before any
        // window exists; also drops View ▸ Show Tab Bar.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Second check covers the UI-test target (VS_UI_TEST=1): the app
        // under XCUITest runs this delegate for real, and the RAM-disk
        // reap below force-detaches EVERY /Volumes/VideoScan_Temp* —
        // including one belonging to a concurrently running production
        // instance. Skip all launch side effects under UI tests.
        guard !Self.isRunningTests, !TestEnvironment.isTestHost else { return }
        let startLine = "app started — \(BuildInfo.summary) (pid \(ProcessInfo.processInfo.processIdentifier))"
        NSLog("VideoScan: %@", startLine)
        appLog.write(startLine)

        // THE TREE BOOT CHECK (Rick, 2026-09-16). Before anything else
        // touches the family tree, say in the log whether the generation
        // we are about to use is SMALLER than the one before it.
        //
        // On 2026-09-16 a Refresh promoted a tree with 16,383 people over
        // one with 39,250 — Donna's entire line gone — and every step
        // reported success because each was individually correct. Nothing
        // compared the new tree to the old one. The promote path does that
        // now; this covers the other half: a narrowing that happened in an
        // earlier session, or through something that was not a compile at
        // all. Two manifests, no decode, so it costs nothing at launch.
        var treeStore = FamilyGraphCompiledStore.production
        treeStore.log = { appLog.write($0) }
        treeStore.logCurrentGenerationAudit()

        // Install the MLX safety net BEFORE any MLX code runs. This is
        // the belt-and-suspenders global handler — per-call runMLX
        // wrappers (see MLXSafety.swift) are the primary defense, but
        // any forgotten call site will fall through to this handler
        // instead of SIGTRAP. Skipped under tests; tests that need it
        // call installMLXSafetyNet() explicitly.
        installMLXSafetyNet()

        // Last-gasp signal handler: writes to videoscan.log on SIGSEGV/SIGBUS/
        // SIGFPE/SIGILL/SIGABRT, then re-raises for the system crash report.
        // Skipped when appLog isn't file-backed (e.g. NullLogSink under tests)
        // — there's nowhere to write and AppDelegate already guards against
        // running under tests anyway.
        if let logPath = productionAppLog.fileURL?.path {
            logPath.withCString { VSInstallCrashGuard($0) }
        }

        // Decode the promoted family tree + build the tab's bundle on a
        // utility task now, so the first Family Tree tab / Hallie question
        // is a memo hit (2026-08-29, 39k-person launch work).
        FamilyTreeLaunchBundle.prewarm()

        let detached = RAMDisk.cleanupStaleMounts()
        if !detached.isEmpty {
            NSLog("VideoScan: reaped %d orphaned RAM disk(s) from previous run: %@",
                  detached.count, detached.joined(separator: ", "))
        }

        // VideoScan Background (step 0, 2026-10-30): registers the launchd
        // agent ONLY when `background.service.enabled` is true in defaults —
        // and only from the Release build on the catalog master (Rick
        // 2026-11-03); a Debug or viewer launch leaves the registration alone.
        BackgroundServiceRegistrar.registerIfEnabled(refusal: BackgroundServiceRegistrar.launchRefusal()) { appLog.write($0) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            MainWindowHelper.shared.openMainWindow()
        }
        return true
    }

    /// Quit guard, two stages:
    ///   1. If Media File Operations jobs are still running, confirm
    ///      before quitting, then cancel them so any ffmpeg children
    ///      die (ProcessRunner's cancellation handler terminates them).
    ///   2. If a dossier/VLM (MLX) batch is in flight, return
    ///      `.terminateLater`, cancel the batch, and drain it with a
    ///      bounded wait before replying. We use `.terminateLater`
    ///      rather than a synchronous wait in willTerminate because the
    ///      batch task hops through the MainActor for status writes —
    ///      blocking the main thread on the drain would deadlock it.
    ///      `.terminateLater` keeps the runloop alive while the drain
    ///      awaits; the reply is guaranteed within `vlmDrainDeadline`.
    ///   3. If a person-refresh Apply / Undo is writing (GH #560), the
    ///      same `.terminateLater` route: finishQuit waits for it, bounded
    ///      by `personRefreshSettleDeadline`, as its last step — and if it is
    ///      still writing then, the quit is cancelled and Rick is told.
    ///   (Import to SQLite, which held every catalog save while it ran, was
    ///   retired 2026-10-20 with its quit settle; willTerminate's checked
    ///   save is the quit's catalog save.)
    /// Extends — doesn't replace — the existing willTerminate cleanup.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // UI-test target (VS_UI_TEST=1): quit immediately, no alerts —
        // nothing real is running and a modal would hang the test runner.
        guard !Self.isRunningTests, !TestEnvironment.isTestHost else { return .terminateNow }
        // Delegate callbacks arrive on the main thread; assumeIsolated
        // lets us touch the MainActor-bound center and NSAlert without
        // an async hop (same pattern as applicationWillTerminate).
        return MainActor.assumeIsolated {
            // A Delete Duplicates run PAUSED at a safe boundary (nothing in
            // flight, plan on disk) is not a reason to warn: quitting just
            // leaves the plan unfinished, and the next launch offers it
            // (Rick 2026-09-20 evening test drive).
            if let center = fileOpsCenter {
                for job in center.quiescentDeleteDuplicates {
                    appLog.write(job.pausedForQuitLogLine)
                }
            }
            if let center = fileOpsCenter, center.runningCount > 0 {
                let running = center.runningCount

                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = running == 1
                    ? "A file operation is still running"
                    : "\(running) file operations are still running"
                // A live Delete Duplicates run is SUSPENDED by a quit, not
                // abandoned: its plan stays resumable and the dialog says
                // so (codex 1593 #5). Mid-pair it is offered a chance to
                // land the file first — never a bare "Quit Anyway".
                let suspending = center.hasActiveDeleteDuplicates
                let midPair = center.hasDeleteDuplicatesMidPair
                alert.informativeText = MediaFileOperationsCenter.quitInformativeText(
                    running: running, deleteDuplicatesActive: suspending, midPair: midPair)
                if midPair {
                    alert.addButton(withTitle: "Finish this file, then quit")
                    alert.addButton(withTitle: "Stop now")
                    alert.addButton(withTitle: "Keep working")
                } else {
                    alert.addButton(withTitle: "Quit Anyway")
                    alert.addButton(withTitle: "Keep Working")
                }

                appLog.write("quit requested with \(running) file operation(s) running — asking"
                             + (midPair ? " (Delete Duplicates mid-file)" : ""))
                let response = alert.runModal()
                if midPair, response == .alertFirstButtonReturn {
                    appLog.write("quit dialog: user chose Finish this file, then quit — waiting up to \(Int(Self.deleteDuplicatesFinishDeadline))s")
                    center.finishInFlightThenSuspendForQuit()
                    stoppedForQuit.append("Delete Duplicates (suspended after its file; its plan is kept)")
                    Task { @MainActor [weak self] in
                        let settled = await center.waitForDeleteDuplicatesToSettle(deadline: Self.deleteDuplicatesFinishDeadline)
                        // The deadline path revoked "finish this file" and
                        // asked for the put-back; what is logged is what was
                        // OBSERVED after the grace period (codex 1606).
                        appLog.write(settled
                            ? "quit: Delete Duplicates finished its file and suspended (plan kept for resume)"
                            : "quit: Delete Duplicates did not finish in time — finish revoked, put-back requested")
                        for line in center.deleteDuplicatesQuitOutcomeLines { appLog.write("quit: \(line)") }
                        // Nothing else was stopped on this path: a background Issues pass is stopped and settled here.
                        await Self.settleIssuesPassForQuit(center)
                        let reply = await self?.finishQuit() ?? .terminateNow
                        NSApp.reply(toApplicationShouldTerminate: reply == .terminateNow)
                    }
                    return .terminateLater
                } else if (midPair && response == .alertSecondButtonReturn)
                            || (!midPair && response == .alertFirstButtonReturn) {
                    appLog.write("quit dialog: user chose \(midPair ? "Stop now" : "Quit Anyway") — stopping \(running) operation(s)"
                                 + (suspending ? " (Delete Duplicates suspended, plan kept for resume)" : ""))
                    center.stopAllForQuit()
                    stoppedForQuit.append(Self.stoppedOperationsWords(running: running, suspending: suspending))
                    // Jobs that promise their work in flight is settled before the process goes away:
                    // waited for, bounded, and what was seen is logged (`settleStoppedJobsForQuit`).
                    if Self.quitWaitsAfterStop(center, suspending: suspending) {
                        Task { @MainActor [weak self] in
                            await Self.settleStoppedJobsForQuit(center, suspending: suspending)
                            let reply = await self?.finishQuit() ?? .terminateNow
                            NSApp.reply(toApplicationShouldTerminate: reply == .terminateNow)
                        }
                        return .terminateLater
                    }
                } else {
                    // Without this line, "Keep Working" is indistinguishable in
                    // the log from a hang before willTerminate: no "app
                    // quitting" line ever appears either way.
                    appLog.write("quit dialog: user chose Keep Working — quit cancelled")
                    return .terminateCancel
                }
            }

            // Quit is committed past this point (fileops either idle
            // or cancelled). Latch the orchestrator's shutdown flag
            // NOW, even if no batch is active — a fast Cmd-Q during
            // the DossierAutoResume launch delay would otherwise take
            // the .terminateNow path with the latch unset, and the
            // deferred auto-resume could start fresh VLM inference
            // mid-teardown. drainForShutdown latches too; this covers
            // the nothing-active path.
            captionOrchestrator?.beginShutdown()

            // GH #356: the catalog's final commit, while the quit can still
            // be cancelled. The common case lands here synchronously and the
            // quit goes on at once; a VLM batch to drain, a job's hold to wait
            // out, or a failed commit (Keep Open / Quit and Keep a Rescue
            // Copy) goes through finishQuit on the terminateLater path.
            let vlmActive = captionOrchestrator?.currentStatus.isActive == true
            // GH #560: a person-refresh Apply / Undo still writing is waited
            // for in finishQuit, so its overlay never lands without its
            // journal entry and OUTCOME line.
            if Self.quitMayTerminateImmediately(vlmActive: vlmActive, personRefresh: personRefreshCenter,
                                                catalogNeedsNoQuestion: { CatalogQuitRecovery.quitNeedsNoQuestion(model: catalogModel) }) {
                return .terminateNow
            }
            // VLM drain (in finishQuit): cancel + bounded wait so MLX stops
            // dispatching GPU work before AppKit tears Metal down around it
            // (crash variant VideoScan-2026-06-11-232946.ips).
            Task { @MainActor [weak self] in
                let reply = await self?.finishQuit() ?? .terminateNow
                NSApp.reply(toApplicationShouldTerminate: reply == .terminateNow)
            }
            return .terminateLater
        }
    }

    /// Max seconds the quit path waits for Delete Duplicates to land the
    /// file in flight after "Finish this file, then quit". A 50 GB tape
    /// at 200 MB/s is ~4 min; past this the file is put back instead.
    static let deleteDuplicatesFinishDeadline: TimeInterval = 15 * 60

    /// Max seconds the quit path waits for "Move to Trash" to settle after
    /// Stop: at most one trashItem already past its guard (a rename), plus
    /// the catalog stamp and ledger line.
    static let pruneApplySettleDeadline: TimeInterval = 30

    /// Max seconds "Stop now" / "Quit Anyway" waits for Delete Duplicates
    /// to put the file in flight back and save its plan. A put-back is a
    /// rename plus one cancelled read noticing (1 MiB blocks); a minute
    /// is generous, and past it the plan on disk names the file anyway.
    static let deleteDuplicatesStopDeadline: TimeInterval = 60

    /// Whether "Stop now" / "Quit Anyway" must wait for a stopped job to
    /// settle before the process goes away (`settleStoppedJobsForQuit`).
    @MainActor
    static func quitWaitsAfterStop(_ center: MediaFileOperationsCenter, suspending: Bool) -> Bool {
        suspending || center.hasActivePruneApply || center.hasActiveIssuesBackground
    }

    /// After "Stop now" / "Quit Anyway": each stopped job that promised to
    /// settle what it had in flight is waited for, bounded, and what was seen
    /// is logged.
    ///   - Delete Duplicates (codex 1606): the restore + plan save.
    ///   - Move to Trash: a file past its guard is mid-trashItem on a
    ///     detached task; its purgedAt + ledger line land only when the
    ///     job's task returns.
    ///   - The background Issues pass (Codex #417-6): its cut reads escalate
    ///     SIGTERM → SIGKILL and its last batch is stored.
    @MainActor
    static func settleStoppedJobsForQuit(_ center: MediaFileOperationsCenter, suspending: Bool) async {
        if suspending {
            let stopped = await center.waitForDeleteDuplicatesToStop(deadline: deleteDuplicatesStopDeadline)
            appLog.write(stopped
                ? "quit: Delete Duplicates stopped and its plan is saved"
                : "quit: Delete Duplicates did not settle within \(Int(deleteDuplicatesStopDeadline))s — quitting anyway; the next launch offers recovery from the plan")
            for line in center.deleteDuplicatesQuitOutcomeLines { appLog.write("quit: \(line)") }
        }
        if center.hasActivePruneApply {
            appLog.write("quit: waiting up to \(Int(pruneApplySettleDeadline))s for Move to Trash to settle its file")
            let settled = await center.waitForPruneApplyToSettle(deadline: pruneApplySettleDeadline)
            appLog.write(settled ? "quit: Move to Trash settled" : "quit: Move to Trash did not settle in time — proceeding")
        }
        await settleIssuesPassForQuit(center)
    }

    /// The background Issues pass at quit (Codex #417-6): stopped if still
    /// live, waited for up to `issuesBackgroundQuitDeadline`; if the bound is
    /// hit, the log says what was dropped.
    @MainActor
    static func settleIssuesPassForQuit(_ center: MediaFileOperationsCenter) async {
        guard center.hasActiveIssuesBackground else { return }
        let deadline = MediaFileOperationsCenter.issuesBackgroundQuitDeadline
        appLog.write("quit: waiting up to \(Int(deadline))s for the background Issues check to store its results and end its reads")
        if let left = await center.waitForIssuesBackgroundToSettle(deadline: deadline) {
            appLog.write("quit: the background Issues check did not settle within \(Int(deadline))s — proceeding; \(left)")
        } else {
            appLog.write("quit: the background Issues check stored its results and ended its reads")
        }
    }

    /// Max seconds quit waits for a person-refresh Apply / Undo to land its
    /// overlay write, journal entry and OUTCOME line (GH #560). The write is
    /// a few KB with a full fsync plus one journal line: well under a second
    /// on the boot SSD; the bound only covers a stalled disk.
    static let personRefreshSettleDeadline: TimeInterval = 30

    /// The immediate `.terminateNow` (nothing to wait for, nothing to ask):
    /// never while a person-refresh Apply / Undo is writing (GH #560).
    @MainActor
    static func quitMayTerminateImmediately(vlmActive: Bool, personRefresh: PersonRefreshCenter?,
                                            catalogNeedsNoQuestion: () -> Bool) -> Bool {
        !vlmActive && personRefresh?.hasWriteInFlight != true && catalogNeedsNoQuestion()
    }

    /// A person-refresh Apply / Undo in flight at quit (GH #560): waited for,
    /// bounded, so the overlay it publishes never lacks its journal line and
    /// its run never lacks its OUTCOME. If one is STILL registered at the
    /// bound, the quit is CANCELLED (Codex #438-2): exiting would cut the
    /// write between its publish and its journal line. The log names the
    /// writer and `tell` tells the person to quit again in a moment.
    /// `.terminateNow` only when nothing is writing.
    @MainActor
    static func personRefreshQuitReply(_ center: PersonRefreshCenter?,
                                       deadline: TimeInterval = personRefreshSettleDeadline,
                                       tell: @MainActor (String, String) -> Void = tellRefreshStillWriting) async -> NSApplication.TerminateReply {
        guard let center, center.hasWriteInFlight else { return .terminateNow }
        appLog.write("quit: waiting up to \(deadline.formatted())s for the person refresh write to finish "
                     + "(\(center.writesInFlight.names.joined(separator: "; ")))")
        if await center.waitForWritesToSettle(deadline: deadline) {
            appLog.write("quit: the person refresh write finished; its journal entry and outcome are written")
            return .terminateNow
        }
        let writers = center.writesInFlight.names.joined(separator: "; ")
        appLog.write("quit cancelled: the person refresh write did not finish within \(deadline.formatted())s "
                     + "(\(writers)) — VideoScan stays open rather than exit mid-write")
        tell("A family-tree write is still finishing",
             "VideoScan stayed open so the change and its record are saved together (\(writers)). Quit again in a moment.")
        return .terminateCancel
    }

    /// The alert for `personRefreshQuitReply`'s cancel (the same NSAlert
    /// shape as the catalog's quit alerts).
    @MainActor
    static func tellRefreshStillWriting(_ message: String, _ information: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = information
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// "2 file operations (Delete Duplicates suspended; its plan is kept)" —
    /// what a cancelled quit's alert names as stopped (Codex #381 P2).
    static func stoppedOperationsWords(running: Int, suspending: Bool) -> String {
        "\(running) file operation\(running == 1 ? "" : "s")"
            + (suspending ? " (Delete Duplicates suspended; its plan is kept)" : "")
    }

    /// The common end of every `.terminateLater` path, once their jobs have
    /// settled: the dossier/VLM shutdown latch and drain, then the catalog's
    /// final commit (GH #356) — `.terminateCancel` when the commit failed and
    /// the person chose Keep Open. A quit that goes on still ends in
    /// willTerminate's checked save (the rescue copy when it cannot save).
    /// A cancelled quit (Keep Open, or a rescue copy that could not be
    /// written — Codex #381) reopens the caption / dossier shutdown latch;
    /// what the quit already stopped stays stopped and the alerts say so.
    @MainActor
    private func finishQuit() async -> NSApplication.TerminateReply {
        captionOrchestrator?.beginShutdown()
        if await drainVLMForShutdownIfActive() { stoppedForQuit.append("the caption / dossier batch") }
        let decision = await CatalogQuitRecovery.finalCommitBeforeQuit(model: catalogModel, stopped: stoppedForQuit,
                                                                      ask: CatalogQuitRecovery.askWithAlert, tell: CatalogQuitRecovery.tellWithAlert)
        if case .quitWithRescue(let copy) = decision { quitRescue = copy }
        guard decision.proceeds else {
            captionOrchestrator?.endShutdown()
            stoppedForQuit = []
            appLog.write("quit cancelled — VideoScan stays open; the caption / dossier shutdown latch is reopened")
            return .terminateCancel
        }
        // Last, so no suspension point lies between this wait's final check
        // and the reply: an Apply cannot begin after it and be cut off. A
        // write still registered at the bound cancels the quit (Codex #438-2).
        guard await Self.personRefreshQuitReply(personRefreshCenter) == .terminateNow else {
            captionOrchestrator?.endShutdown()
            stoppedForQuit = []
            quitRescue = nil
            return .terminateCancel
        }
        return .terminateNow
    }

    /// The VLM drain, shared by the immediate quit path and the
    /// finish-this-file-first path. No-op when no batch is active.
    /// True when a batch was active (it is cancelled now, drained or not).
    @MainActor @discardableResult
    private func drainVLMForShutdownIfActive() async -> Bool {
        guard let orch = captionOrchestrator, orch.currentStatus.isActive else { return false }
        shutdownLogger.notice("quit requested with VLM batch active — draining (max \(Self.vlmDrainDeadline, format: .fixed(precision: 1))s)")
        appLog.write("shutdown: cancelling dossier/VLM batch, draining in-flight inference")
        let drained = await orch.drainForShutdown(deadline: Self.vlmDrainDeadline)
        vlmDrainTimedOut = !drained
        appLog.write(drained
            ? "shutdown: VLM drain completed"
            : "shutdown: VLM drain deadline expired — proceeding, _exit backstop covers teardown")
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        let quitLine = "app quitting — \(BuildInfo.summary)"
        NSLog("VideoScan: %@", quitLine)
        appLog.write(quitLine)
        // A non-empty list here is the signature of the 2026-09-14 kernel
        // wedge: a publish that started and can never finish. appLog is
        // write-through, so this survives a hang immediately after.
        if let stuck = AtomicFilePublish.inFlightSummary() {
            NSLog("VideoScan: publishes still in flight at quit — %@", stuck)
            appLog.write("publishes still in flight at quit — \(stuck)")
        }
        MainActor.assumeIsolated {
            // Belt-and-suspenders: a termination path that skipped
            // applicationShouldTerminate (rare) could still have a VLM
            // batch active. We can't block on a drain here (MainActor
            // deadlock — see applicationShouldTerminate), so request
            // cancellation and treat it as a timed-out drain: skip the
            // stream synchronize, rely on the _exit backstop.
            captionOrchestrator?.beginShutdown()
            if let orch = captionOrchestrator, orch.currentStatus.isActive {
                shutdownLogger.error("willTerminate with VLM batch still active — cancelling, deferring to _exit backstop")
                orch.cancel()
                vlmDrainTimedOut = true
            }
            // Flush the catalog snapshot first so the user's records
            // survive an offline-volume relaunch.
            //
            // BEGIN line: saveCatalogNow blocks the MAIN THREAD inside
            // writeQueue.sync — encode ~100k records, atomic write,
            // F_FULLFSYNC, then a full streaming SHA-256 re-read. Any of
            // those can block forever on a stalling volume.
            appLog.write("shutdown step: saving catalog")
            // The save is CHECKED: a stalled writer or a failed save becomes
            // a recovery copy, and every branch is logged (codex 2026-10-17
            // round 2 P1/P2).
            if let model = catalogModel {
                let outcome = CatalogQuitRecovery.saveAtTermination(model: model, rescued: quitRescue)
                appLog.write("shutdown step: catalog — \(outcome)")
                // GH #359 (QA r2-2): only after a file-stop — quarantine or
                // checkpoint this session's -wal and say so; else a no-op.
                if CatalogQuitRecovery.closeAfterFileStop(model: model) {
                    appLog.write("shutdown step: catalog.sqlite closed after a file-stop")
                }
            }
        }
        // Synchronous on purpose — Cmd-Q must not return before the RAM disk
        // is gone, otherwise it survives in /Volumes. Skipped under a UI-test
        // target: the test app never creates a RAM disk, and the force-detach
        // would hit a live one owned by a concurrently running real instance.
        if !TestEnvironment.isTestHost {
            appLog.write("shutdown step: sweeping stale RAM disks")
            let detached = RAMDisk.cleanupStaleMounts()
            if !detached.isEmpty {
                NSLog("VideoScan: detached %d RAM disk(s) on exit", detached.count)
            }
        }

        // MLX teardown (see MLXShutdown.swift). Only when in-process
        // VLM inference actually ran this session.
        if mlxInferenceWasUsed() && !Self.isRunningTests {
            if !vlmDrainTimedOut {
                // Flush queued GPU work while Metal is still healthy.
                // BEGIN line: this blocks until ALL queued GPU work drains.
                appLog.write("shutdown step: synchronizing MLX GPU stream")
                synchronizeMLXForShutdown()
                appLog.write("shutdown step: MLX GPU stream synchronized")
            }
            shutdownLogger.notice("MLX used this session — bypassing C++ static destructors via _exit(0)")
            appLog.write("app exit (clean, MLX static-dtor bypass)")
            appLog.flush()
            // MLX's static Scheduler destructor segfaults in
            // __cxa_finalize (Metal waitUntilCompleted after teardown)
            // — see crash reports 2026-06-11/12. All persistence above
            // is explicit (saveCatalogNow is synchronous, appLog is
            // write-through, UserDefaults lives in cfprefsd), so
            // skipping ALL static destructors is safe here.
            _exit(0)
        }
    }
}

// MARK: - Build Info

enum BuildInfo {
    static let version: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    static let build: String   = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

    static let buildDate: String = {
        // __DATE__ and __TIME__ aren't available in Swift, so use the
        // bundle executable's creation date as a proxy for "when did I
        // last build this". Accurate enough to answer "am I running the
        // build I just made?".
        if let execURL = Bundle.main.executableURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: execURL.path),
           let date = attrs[.creationDate] as? Date {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            return fmt.string(from: date)
        }
        return "unknown"
    }()

    /// Git branch baked in at build time via `#filePath`. Walks up from
    /// this source file to find `.git/HEAD`. Works for Debug and Release
    /// builds as long as the app runs on the machine that built it (the
    /// source path is embedded in the binary via #filePath).
    /// Returns "unknown" if the source tree isn't reachable (e.g. a build
    /// shipped to another machine).
    static let gitBranch: String = {
        var url = URL(fileURLWithPath: #filePath)
        // Up to 8 levels should cover any reasonable project layout.
        for _ in 0..<8 {
            url.deleteLastPathComponent()
            if url.path == "/" { break }
            let gitDir = url.appendingPathComponent(".git")
            guard FileManager.default.fileExists(atPath: gitDir.path) else { continue }
            let head = gitDir.appendingPathComponent("HEAD")
            guard let contents = try? String(contentsOf: head, encoding: .utf8) else { break }
            let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "ref: refs/heads/"
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count))
            }
            // Detached HEAD — show the first 8 chars of the SHA.
            return "detached@\(trimmed.prefix(8))"
        }
        return "unknown"
    }()

    /// Short commit hash, resolved the same way (and with the same caveat)
    /// as `gitBranch`: read from the repo at LAUNCH time, so it reflects
    /// the checkout's HEAD, not necessarily the commit the binary was
    /// compiled from — `buildDate` is the tiebreaker for "am I running
    /// what I just built". Handles both a real `.git` directory and the
    /// worktree case where `.git` is a pointer file ("gitdir: …").
    static let gitHash: String = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<8 {
            url.deleteLastPathComponent()
            if url.path == "/" { break }
            var gitDir = url.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: gitDir.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue,
               let pointer = try? String(contentsOf: gitDir, encoding: .utf8),
               pointer.hasPrefix("gitdir: ") {
                let target = pointer.dropFirst("gitdir: ".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                gitDir = URL(fileURLWithPath: target)
            }
            guard let head = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"),
                                         encoding: .utf8) else { break }
            let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "ref: "
            guard trimmed.hasPrefix(prefix) else { return String(trimmed.prefix(8)) }
            let ref = String(trimmed.dropFirst(prefix.count))
            // Worktree gitdirs resolve refs against the shared commondir.
            var refRoot = gitDir
            if let common = try? String(contentsOf: gitDir.appendingPathComponent("commondir"),
                                        encoding: .utf8) {
                let rel = common.trimmingCharacters(in: .whitespacesAndNewlines)
                refRoot = URL(fileURLWithPath: rel, relativeTo: gitDir).standardizedFileURL
            }
            if let sha = try? String(contentsOf: refRoot.appendingPathComponent(ref),
                                     encoding: .utf8) {
                return String(sha.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8))
            }
            // Ref not loose — search packed-refs.
            if let packed = try? String(contentsOf: refRoot.appendingPathComponent("packed-refs"),
                                        encoding: .utf8) {
                for line in packed.split(separator: "\n")
                where line.hasSuffix(" \(ref)") {
                    return String(line.prefix(8))
                }
            }
            break
        }
        return "unknown"
    }()

    static let buildMode: String = {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }()

    static let summary: String = "v\(version) (\(buildMode)) · \(gitBranch) @ \(gitHash) · \(buildDate)"
}

struct VideoScanApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var catalogModel = VideoScanModel()
    /// Read-only catalog sync between Rick's Macs. The master writes
    /// manifest.sha256 after every save; viewers rsync the catalog +
    /// POI tree on launch and on manual Refresh, verify the manifest,
    /// and atomically swap into place. See CatalogSync.swift.
    @StateObject private var catalogSync = CatalogSync.production()
    /// Lifted from ContentView to app level so the separate Dossier
    /// Dashboard window can observe the same in-flight state. Lazy MLX
    /// model load is unchanged — the model container only loads on the
    /// first `caption()` / `dossier()` call.
    @StateObject private var captionOrchestrator = CaptionOrchestrator()

    /// Lifted to app level too — the Compare window scene needs to
    /// observe the same running rescue task that the main window's
    /// toolbar chip observes. Was on ContentView when Compare was a
    /// modal sheet; promoted here once Compare became its own Window.
    @StateObject private var volumeRescue = VolumeRescueOperation()

    /// Registry for the Media File Operations window's new-style jobs
    /// (compare today, extract in phase 2). App-level so the catalog
    /// context menu, the operations window, and the quit guard all see
    /// the same instance — jobs survive the window closing.
    @StateObject private var fileOpsCenter = MediaFileOperationsCenter()
    /// The Catalog menu's feature store (Rick 2026-11-01 regrouping): which
    /// sheet the menu asked the main window to show. CatalogMenu.swift.
    @StateObject private var catalogMenu = CatalogMenuStore()
    /// Content Analysis's three analyzers (11/01): the last run's pace, and
    /// Split Duplicate Groups by Full Hash when Full Hashes reaches 100 %.
    /// Told by the MFO center at each job's end (AnalyzerRuns.swift).
    @State private var analyzerFollowUp = AnalyzerRunFollowUp()
    /// Validate Catalog once a day in the away window, and a catch-up at
    /// launch / when idle (Rick 2026-11-07). Analyze/DailyFileCheck.swift.
    @State private var dailyFileCheck = DailyFileCheckScheduler()
    /// Is the background helper on the content work? Catalog Status's
    /// Content line reads it ("in progress" vs yellow; Rick 2026-11-01
    /// evening). Asks over XPC only when the service is enabled.
    @State private var backgroundActivity = BackgroundServiceActivity()
    /// Settings ▸ Background's Content Analysis rows (2026-11-02): the one
    /// setter for VideoScan Background — register/unregister, launchd's
    /// status, the helper's job line. The helper schedules its own work
    /// (2026-11-04). Built once; attached to the model at launch (below).
    /// Settings ▸ Catalog Master (2026-11-02): the one defaults key the
    /// launch read a moment ago, and what this Mac is because of it.
    @StateObject private var catalogMaster = CatalogMasterStore.production(log: { appLog.write("[catalog-master] " + $0) })
    @StateObject private var backgroundService = BackgroundServiceStore.production(
        isViewer: { false }, log: { appLog.write($0) })
    // The two run markers (fullhash-backfill.json, catalog-audit.json) are
    // MODEL-OWNED since 2026-10-16 (`catalogModel.fullHashResumeMarker`,
    // `catalogModel.catalogAuditRunMarker`) so the Catalog menu, the
    // Analyze panel and the Catalog Status band all hand the SAME marker
    // to the job they start. Read at launch below.

    /// Settings ▸ Background's store logs through the model and the app log
    /// and refuses the toggle on a viewer; one refresh now, then every 10
    /// minutes. The role is the sync engine's, decided at launch (Codex 11/03
    /// F1: a viewer is a ROLE, not "read-only").
    private func wireBackgroundService() {
        backgroundService.log = { [weak catalogModel] line in
            catalogModel?.log(line)
            appLog.write("[background-service] " + line)
        }
        let role: () -> CatalogSyncMode = { [weak catalogSync] in catalogSync?.mode ?? .viewer }
        backgroundService.isViewer = { role() == .viewer }
        if !TestEnvironment.isTestHost { backgroundService.start() }
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            MainWindowCapture {
                ContentView()
                    .environmentObject(catalogModel)
                    .environmentObject(catalogModel.dashboard)
                    .environmentObject(catalogSync)
                    .environmentObject(captionOrchestrator)
                    .environmentObject(volumeRescue)
                    .environmentObject(fileOpsCenter)
                    // The same center, NON-observing — for views that only
                    // start jobs (CatalogView). See
                    // MediaFileOperationsCenterReference.swift (2026-09-22).
                    .environment(\.mediaFileOperationsCenterReference, fileOpsCenter)
                    // Catalog ▸ Validate Catalog… / Tidy Catalog… sheets.
                    .modifier(CatalogMenuSheetHost(store: catalogMenu, model: catalogModel, center: fileOpsCenter))
                    .onAppear { [catalogModel] in
                        // Explicit strong capture: this one-shot wiring
                        // closure holds the model the app already owns (no
                        // cycle possible); the callbacks it installs below
                        // capture it weakly on purpose. Swift 6 flags a weak
                        // inner capture of an implicitly captured outer
                        // reference until the outer capture is spelled out.
                        appDelegate.catalogModel = catalogModel
                        appDelegate.fileOpsCenter = fileOpsCenter
                        // The Observations window (an NSWindow) starts Index Frames here.
                        FrameIndexHost.center = fileOpsCenter
                        // Issues: the views and the verb keep and read runs through the
                        // catalog's `issue_runs` (IssueStore), not session memory.
                        fileOpsCenter.issueRuns.adopt(keeper: catalogModel.issueStore, changes: catalogModel.issueStore.changes)
                        // Stage 4: the Catalog's Issues column sorts by what is stored — one key a
                        // checked content, on the shared board the table's key path reads.
                        fileOpsCenter.issueRuns.follow(rows: catalogModel.issueStore.rowChanges,
                                                       stored: { [weak catalogModel] in catalogModel?.issueStore.storedDigests ?? [] },
                                                       sortKeys: .shared)
                        // A Catalog rename refuses to rewrite the archive
                        // index while a Promote appends to it.
                        let center = fileOpsCenter
                        catalogModel.archiveIndexWriterActive = { [weak center] in center?.hasActivePromote ?? false }
                        // Hallie on the home network (iPad / MBP) — starts
                        // only if enabled in Hallie's settings.
                        HallieWebAccess.shared.attach(model: catalogModel)
                        // Refresh from FamilySearch lines reach the in-app
                        // console + catalog.log through the model's log
                        // (GH #198); videoscan.log is wired in the sink.
                        PersonRefreshCenter.shared.console = { [weak catalogModel] line in
                            catalogModel?.log(line)
                        }
                        // Quit waits for a refresh Apply / Undo that is writing (GH #560).
                        appDelegate.personRefreshCenter = PersonRefreshCenter.shared
                        // Quit path drains in-flight VLM inference —
                        // see AppDelegate.applicationShouldTerminate.
                        appDelegate.captionOrchestrator = captionOrchestrator
                        // Volume classification for per-volume read
                        // gating (HDD = one compare at a time): longest
                        // matching scan-target prefix wins; no match →
                        // .unknown (gate allows 2).
                        fileOpsCenter.mediaTechForPath = { [weak catalogModel] path in
                            guard let model = catalogModel else { return .unknown }
                            return model.scanTargets
                                .filter { !$0.searchPath.isEmpty && path.hasPrefix($0.searchPath) }
                                .max(by: { $0.searchPath.count < $1.searchPath.count })?
                                .mediaTech ?? .unknown
                        }
                        // Remote viewer (Phase 1): publish the role BEFORE the
                        // model applies it — publishFamilyAssetConfiguration,
                        // the compiled store and every write guard read it.
                        ViewerModeCenter.shared.install(catalogSync.viewerRole)
                        // Apply viewer-vs-master semantics to model + store.
                        catalogModel.applyReadOnlyMode(catalogSync.isReadOnly)
                        // NOW the daemon may activate: master spawns/
                        // ingests, a viewer stays inert (codex #277 B).
                        catalogModel.activateFindTagBackground()
                        // Delete Duplicates (2026-09-20): an unfinished
                        // plan from a quit or crash is OFFERED — never
                        // resumed — once the catalog is loaded. Off the
                        // first paint: it reads a few small JSON files.
                        // Not on a test host: the store root is per-process
                        // scratch there anyway.
                        if !TestEnvironment.isTestHost {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak catalogModel] in
                                catalogModel?.checkForUnfinishedDeleteDuplicatesPlans()
                            }
                            // Fill In Full Hashes (2026-10-11): an
                            // unfinished run is OFFERED (a log line + the
                            // menu reads "Resume…"), never restarted.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak catalogModel] in
                                guard let model = catalogModel,
                                      let open = model.fullHashResumeMarker.attach(catalogFile: model.catalogStore.fileLocation) else { return }
                                model.fullHashBackfillNote(FullHashBackfillResumeMarker.launchLine(open))
                            }
                            // Audit Catalog (2026-10-16): the last run's
                            // marker is read (one small JSON); a run that
                            // found files gone, or did not finish, is one
                            // console/log line. Nothing starts.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak catalogModel] in
                                catalogModel?.catalogAuditRunMarker.announceLastRun(to: catalogModel)
                                // A quit that could not save left a recovery
                                // copy beside the catalog: say so, then offer
                                // Apply… / Discard… / Later (GH #520).
                                catalogModel?.announceCatalogRecoveryCopies()
                                CatalogRescueApply.presentLaunchNotice(model: catalogModel)
                            }
                        }
                        // Catalog Status (2026-10-16, §4): the freshness
                        // snapshot follows the MFO center for "running" and
                        // re-judges its relative words once a minute. The red
                        // launch line is written by the snapshot itself on its
                        // first computed state (announceAtLaunch).
                        // Each line's colour / cause change is one [catalog-status] line (F6).
                        catalogModel.catalogFreshness.note = { [weak catalogModel] in catalogModel?.catalogStatusNote($0) }
                        catalogModel.catalogFreshness.observeRunning(in: fileOpsCenter)
                        analyzerFollowUp.attach(center: fileOpsCenter, model: catalogModel)
                        backgroundActivity.start { [weak catalogModel] reading in
                            catalogModel?.catalogFreshness.setBackgroundServiceActive(reading.active)
                            catalogModel?.catalogFreshness.setBackgroundEraLine(reading.eraLine)
                        }
                        wireBackgroundService()
                        // … and the dossier engine (Captions / OCR /
                        // Transcribe), so a running pass is "running" here
                        // too (codex cycle #80). The model's own engine
                        // flags are wired in its init.
                        catalogModel.catalogFreshness.observeDossier(captionOrchestrator.dashboardSnapshot)
                        catalogModel.catalogFreshness.startClock()
                        // Validate Catalog runs itself daily in the away window
                        // (Rick 2026-11-07; DailyFileCheck.swift): the master
                        // only, never on a test host.
                        if !TestEnvironment.isTestHost && catalogSync.mode == .master {
                            dailyFileCheck.attach(.live(model: catalogModel, center: fileOpsCenter))
                        }
                        // Archive Angel phase 2: the scoring sweep parks
                        // while an Angel or Promote job is active
                        // (AngelJobRunner.isBusy; the façade holds the
                        // center weakly).
                        catalogModel.archiveAngel.attach(jobRunner: fileOpsCenter)
                        // On the master, install the observer that
                        // refreshes manifest.sha256 after each save.
                        // On a viewer, kick off the initial sync.
                        if catalogSync.mode == .master {
                            catalogModel.catalogStore.observer = catalogSync
                            // Seed the manifest once at launch so a
                            // viewer that connects before the master
                            // has saved anything still has something
                            // to verify against. Off-main: a cold hash of
                            // a large catalog must not stall first paint.
                            catalogSync.scheduleManifestRefresh()
                            // Phase 2 (2026-10-19): keep the sealed
                            // catalog.sqlite the viewers read current —
                            // commit first, VACUUM INTO, publish, manifest.
                            // Held while an MFO job writes (GH #350).
                            catalogSync.startSnapshotPublishing(catalogModel.viewerSnapshotSource(
                                catalogWriterTitle: { [weak center] in center?.runningCatalogWriterTitle }))
                        } else {
                            // Phase 2: the viewer shows the master's
                            // catalog.sqlite read-only (or the frozen
                            // catalog.json, labelled) — first the last
                            // good copy on disk, then after each sync.
                            catalogSync.viewerCatalogLoader = { [weak catalogModel] source in
                                await catalogModel?.showViewerCatalog(source) ?? .unknown
                            }
                            // Initial sync at launch — pulls the
                            // latest catalog from M4 if the master is
                            // reachable. Auto-refresh below keeps it
                            // current after that.
                            Task {
                                await catalogSync.refreshViewerCatalog()
                                await catalogSync.syncFromMaster()
                            }
                            catalogSync.startViewerAutoRefresh()
                        }
                        // (The live dossier reload — a 30 s poll that merged
                        // catalog.json written by external workers into the
                        // records — was retired 2026-10-20, JSON gone. It was
                        // already off under catalog.sqlite; viewers no longer
                        // receive catalog.json, and no script writes it.)

                        if !TestEnvironment.isTestHost,
                           !catalogSync.isReadOnly,
                           UserDefaults.standard.bool(forKey: CaptionOrchestrator.autoResumePrefsKey) {
                            Task {
                                try? await Task.sleep(for: .seconds(3))
                                guard !Task.isCancelled else { return }
                                // Per-volume auto-resume (Rick 2026-06-13;
                                // queue-unified 2026-07-14). Interrupted
                                // volumes (DossierActiveVolumes) AND the
                                // pending FIFO queue (DossierQueuedVolumes)
                                // both resume through the ONE queue path —
                                // interrupted work first, then the queue in
                                // its original order. The old direct loop
                                // over startAnalyzing raced the queue's own
                                // settle hand-off (two dispatchers, one
                                // busy-guard → dropped volumes). Falls back
                                // to the global pass when no per-volume work
                                // was recorded (legacy catalogs migrating
                                // from the old single-batch model).
                                if captionOrchestrator.activeVolumePrefixes.isEmpty
                                    && captionOrchestrator.queuedVolumePrefixes.isEmpty {
                                    await captionOrchestrator.startCatalogWideDossier(model: catalogModel)
                                } else {
                                    captionOrchestrator.resumePersistedWork(model: catalogModel)
                                }
                            }
                        }
                    }
                    // A drive just mounted: nudge the analyze queue so
                    // volumes PARKED as offline (QA F2 — e.g. LaCie
                    // queued at bedtime, mounted after the 3 s auto-
                    // resume delay) get a fresh advance now that their
                    // prefix is reachable. invalidateCache first so the
                    // advance's reachability read sees the new mount
                    // table regardless of observer ordering.
                    // scheduleQueueAdvance self-guards (busy / paused /
                    // empty queue), so this is a cheap no-op otherwise.
                    .onReceive(NSWorkspace.shared.notificationCenter.publisher(
                        for: NSWorkspace.didMountNotification)) { _ in
                        VolumeReachability.invalidateCache()
                        captionOrchestrator.scheduleQueueAdvance(model: catalogModel)
                    }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                AboutMenuItem()
            }
            CommandGroup(replacing: .appSettings) {
                SettingsMenuItem()
            }
            // Anchor on .newItem (which always has the default Close item
            // in non-document SwiftUI apps). Anchoring on .saveItem looks
            // correct semantically but silently no-ops when no Save group
            // exists — the symptom Rick saw: File menu had only New and
            // Close.
            CommandGroup(after: .newItem) {
                Divider()
                // ⌘O as a real key equivalent (2026-09-26): opens the
                // focused catalog table's highlighted rows the way a
                // double-click does — see CatalogOpenCommand.swift.
                // (⇧⌘O stays the Analyze Dashboard.)
                CatalogOpenMenuItem()
                // ⌘I — Catalog Info for the highlighted volume, as Finder's
                // Get Info (Rick 2026-10-06). See CatalogInfoCommand.swift.
                CatalogInfoMenuItem()
                Divider()
                // Documents are added deliberately, never swept up by a
                // volume scan — the scan is video-only on purpose. See
                // DocumentIngest for why.
                // No shortcut: ⇧⌘D is Dashboard, and adding documents is
                // an occasional deliberate act, not a hot path.
                Button("Add Documents…") {
                    catalogModel.promptForDocuments()
                }

                Divider()
                // One backup action, two entry points (2026-07): this menu
                // item and the badge in the catalog header both run
                // exportBundleViaPanel() — the whole-shebang bundle
                // (catalog + volume metadata + settings + POI photos).
                // The old partial menu items (Volume CSV, Catalog Only)
                // are gone from the menu; their functions remain in
                // VideoScanModel unreferenced, for scripted/diagnostic use.
                Button("Back Up Catalog…") {
                    catalogModel.exportBundleViaPanel()
                }
                .keyboardShortcut("e", modifiers: [.command])

                // GH #343 (Rick 2026-11-25): the Import Catalog… item, parked
                // disabled since slice 2b for exactly this, returns as Restore
                // from Backup… beside Back Up Catalog… — it REPLACES the
                // catalog (never merges), so it is named for what it does and
                // has no shortcut: a rare, deliberate act. The Catalog menu's
                // three groups (DECISIONS 2026-11-01) are unchanged.
                Button("Restore from Backup…") {
                    catalogModel.restoreFromBackupViaPanel()
                }
                .disabled(catalogModel.isReadOnly)
                .help(VideoScanModel.restoreFromBackupHelp)

                // Same prompt the backup-time nag shows, on demand — so the
                // user never has to run a backup just to reach it
                // (Rick 2026-08-16).
                Button("Clean Up Retired Volume Catalogs…") {
                    catalogModel.promptRetiredCatalogCleanup(explicit: true)
                }
                .disabled(catalogModel.isReadOnly)

                Divider()
                // Master Archive (docs/archive_promotion_workflow.md §4).
                // Every item routes through the model so the same sheets
                // the Volumes / Catalog right-clicks use are presented
                // (bound in ContentView).
                Menu("Archive") {
                    Button("Initialize Master Archive…") {
                        catalogModel.chooseAndOfferInitializeMasterArchive()
                    }
                    .disabled(catalogModel.isReadOnly)
                    // Acts only on the files highlighted AND visible in the
                    // focused files table — see CatalogPromoteCommand.swift.
                    CatalogPromoteMenuItem(model: catalogModel)
                    Divider()
                    Button("Reveal Master Archive in Finder") {
                        catalogModel.revealMasterArchiveInFinder()
                    }
                    .disabled(catalogModel.masterArchive == nil)
                    Button("Open Manifest") {
                        catalogModel.openMasterArchiveManifest()
                    }
                    .disabled(catalogModel.masterArchive == nil)
                }
            }
            CommandGroup(after: .windowArrangement) {
                WindowMenuItems()
            }
            // View ▸ Curator (2026-10-07): persisted, default off — shows
            // Triage's CLEAN UP section (excess copies of archived videos).
            CommandGroup(after: .toolbar) {
                CuratorMenuToggle()
            }
            CommandMenu("Catalog") {
                // The Catalog menu in three groups (Rick 2026-11-01, DECISIONS
                // "The Catalog menu is three groups…"): catalog verbs · the
                // file verb · the content verb. The item list and order are
                // ONE value (CatalogMenuLayout.entries); CatalogMenuContent
                // renders exactly that list. Purge Non-Video Media, Split
                // Duplicate Groups by Full Hash (and #402's junk captions)
                // moved into Tidy Catalog…; Refresh Embedded Dates, Fill In
                // Full Hashes and Fingerprint Sound into Content Analysis;
                // Reopen / Adopt and the database facts into the Catalog
                // Status window. Same engines, new doors (rule 4).
                CatalogMenuContent(model: catalogModel, store: catalogMenu,
                                   coverage: catalogModel.analyzeCoverageSnapshot,
                                   isReadOnly: catalogModel.isReadOnly)
            }
        }

        Window("About VideoScan", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // Keep About out of the Window menu — it's reachable from
        // VideoScan ▸ About VideoScan and doesn't belong in the list of
        // working windows. (commandsRemoved strips the scene's auto-added
        // menu items; openWindow(id: "about") still works.)
        .commandsRemoved()

        Window("VideoScan Dashboard", id: "dashboard") {
            DashboardWindow()
                .environmentObject(catalogModel)
                .environmentObject(catalogModel.dashboard)
        }
        // Rick 2026-08-19: more volumes than the fixed window could show —
        // let both dashboards grow past their ideal size (content scrolls).
        .windowResizability(.contentMinSize)
        .defaultPosition(.topTrailing)

        // Analyze panel (Phase A trial, 2026-10-02): ⇧⌘O and the Catalog
        // "Analyze Catalog" button open THIS window now. Same observation
        // discipline as the legacy dashboard: plain references, and the
        // view observes only two equality-gated snapshots.
        Window(AnalyzeWindowOpener.windowTitle, id: AnalyzeWindowOpener.sceneID) {
            AnalyzePanelView(model: catalogModel,
                             orchestrator: captionOrchestrator,
                             center: fileOpsCenter)
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.topTrailing)

        // The legacy dashboard — unchanged, reachable from Window ▸
        // "Analyze Dashboard (legacy)" until Phase C retires it.
        Window(DossierWindowOpener.windowTitle, id: DossierWindowOpener.sceneID) {
            // Direct references, NOT .environmentObject — the dashboard
            // deliberately holds model/orchestrator unobserved and
            // observes only the ≤2 Hz dashboardSnapshot (2026-07-14
            // render-loop fix; see DossierDashboardSnapshot.swift).
            // Re-adding environmentObject here would silently re-couple
            // the window to every @Published write.
            DossierDashboardView(model: catalogModel,
                                 orchestrator: captionOrchestrator)
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.topTrailing)

        // Compare Volumes — independent NSWindow rather than a modal sheet.
        // Reason: sheets are macOS-modal, which throttles the parent
        // window's event delivery and produces the beachball behavior Rick
        // hit during a multi-hour rescue copy (2026-06-07). The window
        // pattern matches Dossier Dashboard: non-modal, fully responsive,
        // user can interact with the main window while a copy is in flight.
        // `volumeRescue` is owned by ContentView's @StateObject so its
        // running task survives whether this window is open, closed, or
        // re-opened mid-copy.
        Window("Compare Volumes", id: "compare") {
            VolumeCompareSheet(model: catalogModel, rescue: volumeRescue)
                .environmentObject(catalogModel)
                .environmentObject(volumeRescue)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("VideoScan Console", id: "console") {
            ConsoleWindow()
                .environmentObject(catalogModel.dashboard)
        }
        .defaultPosition(.bottomTrailing)

        // Catalog ▸ Catalog Status… (Rick 2026-11-01): the three lines
        // (Database · Files · Content), the band's details, the database
        // facts (once their own Catalog Database Info window) and — only
        // when they apply — Reopen / Adopt. The facts' sources are resolved
        // on every read, so a catalog opened after the window still counts.
        Window(CatalogStatusWindow.windowTitle, id: CatalogStatusWindow.sceneID) {
            CatalogStatusWindow(model: catalogModel, center: fileOpsCenter, orchestrator: captionOrchestrator,
                                sources: { [catalogModel, catalogSync] in
                CatalogDatabaseInfoSources.live(model: catalogModel, sync: catalogSync)
            })
            .environment(\.mediaFileOperationsCenterReference, fileOpsCenter)
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)

        // Independent resizable window per-volume for "Catalog Info" — the
        // value-based WindowGroup reuses the window when the same volume is
        // re-opened (CatalogInfoItem.id == volume path) and shows side-by-side
        // windows for different volumes. Truly resizable, unlike .sheet.
        WindowGroup("Catalog Info", for: CatalogInfoItem.self) { $item in
            if let item {
                CatalogInfoWindow(item: item)
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 560)

        // Media File Operations — the one window for every file-by-file
        // verb (combine, compare, extract-frames…). Evolved from the old
        // "Combine & Render" window; keeps the scene id "combine" so
        // existing openWindow(id:) call sites and the ⌘⇧R shortcut
        // keep working.
        Window("Media File Operations", id: "combine") {
            MediaFileOperationsWindow()
                .environmentObject(catalogModel)
                .environmentObject(catalogModel.dashboard)
                .environmentObject(fileOpsCenter)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 480)
        .defaultPosition(.center)

        // Footage Spectrum (trial, 2026-10-03): the page "Compare Footage…"
        // writes, in a web view that reads only its own run folder. Shows
        // whichever run FootageSpectrumViewer holds (the newest, or the one
        // an MFO row's Open put back).
        Window(FootageSpectrumWindowOpener.windowTitle, id: FootageSpectrumWindowOpener.sceneID) {
            FootageSpectrumWindowView(viewer: FootageSpectrumViewer.shared, model: catalogModel)
                .environment(\.mediaFileOperationsCenterReference, fileOpsCenter)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1280, height: 860)
        .defaultPosition(.center)

        Window("Settings", id: "settings") {
            SettingsTabView(
                settings: Binding(
                    get: { catalogModel.perfSettings },
                    set: { catalogModel.perfSettings = $0 }
                ),
                totalRAMGB: Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)),
                // Background preview sweep (2026-07-27): setter routes
                // through the model so the persisted setting and the
                // service start/stop stay in lockstep.
                sweepEnabled: Binding(
                    get: { catalogModel.previewSweepSettings.enabled },
                    set: { catalogModel.setPreviewSweepEnabled($0) }
                ),
                sweep: catalogModel.previewSweep,
                isPreviewHelperRunning: { catalogModel.isPreviewHelperRunning },
                // Detached Find and Tag daemon (2026-08-06): same
                // model-routed setter contract as the sweep toggle.
                findTagEnabled: Binding(
                    get: { catalogModel.findTagBackgroundSetting.enabled },
                    set: { catalogModel.setFindTagBackgroundEnabled($0) }
                ),
                isFindTagHelperRunning: { catalogModel.isFindTagHelperRunning },
                backgroundService: backgroundService,
                catalogMaster: catalogMaster,
                isViewer: catalogModel.isReadOnly,
                fileOpsForwarder: fileOpsCenter.windowForwarder
            )
            .frame(minWidth: 500, idealWidth: 620, minHeight: 400, idealHeight: 620)
        }
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)

        Window("Volumes", id: "volumes") {
            VolumesWindow()
                .environmentObject(catalogModel)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 560)
        .defaultPosition(.center)

        // The Family Archivist chat (2026-08-07) — floats above the
        // catalog and carries the conversation; the catalog stays the
        // display surface (results route via archivistSearchRequest).
        Window("Family Archivist", id: "archivist") {
            ArchivistChatWindow()
                .environmentObject(catalogModel)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 500, height: 620)
        .defaultPosition(.trailing)
    }
}

struct AboutMenuItem: View {
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("About VideoScan") {
            openWindow(id: "about")
        }
    }
}

struct SettingsMenuItem: View {
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("Settings…") {
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

struct WindowMenuItems: View {
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button("Main Window") {
            MainWindowHelper.shared.openMainWindow()
        }
        .keyboardShortcut("0", modifiers: .command)

        Button("Dashboard") {
            openWindow(id: "dashboard")
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])

        Button("Console") {
            openWindow(id: "console")
        }
        .keyboardShortcut("c", modifiers: [.command, .shift])

        Button("Media File Operations") {
            openWindow(id: "combine")
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])

        Button("Volumes") {
            openWindow(id: "volumes")
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])

        // Phase A trial (2026-10-02): ⇧⌘O opens the Analyze PANEL; the old
        // dashboard keeps a plain item until Phase C retires it.
        Button(AnalyzeWindowOpener.windowTitle) {
            AnalyzeWindowOpener.open(using: openWindow, source: "menu")
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])

        Button("Analyze Dashboard (legacy)") {
            DossierWindowOpener.open(using: openWindow, source: "menu")
        }
    }
}

/// Provides a way to reopen the main WindowGroup window from anywhere.
/// SwiftUI's WindowGroup destroys windows on close and `openWindow` only
/// works from a View's Environment. We capture the Environment action on
/// appear and stash it so non-View code (Dock click, menu) can use it.
@MainActor
final class MainWindowHelper {
    static let shared = MainWindowHelper()

    /// Captured from a View's @Environment(\.openWindow)
    var openWindowAction: OpenWindowAction?

    /// Known auxiliary window titles — the FALLBACK filter when the
    /// identifier probe below finds nothing. Kept current is a losing
    /// game (Volumes, Family Archivist, Settings… kept arriving), which
    /// is why identity now comes first: 2026-08-19 Rick launched Promote
    /// from the MFO window and the sheet attached to a main window BURIED
    /// behind it — this helper had "raised" some other window, so the app
    /// looked hung.
    private let auxiliaryTitles = ["Dashboard", "Console", "About", "Realtime",
                                   "Media File Operations", "Volumes", "Family Archivist",
                                   "Settings", "Compare Volumes", "Catalog Info", "Analyze", "Content Analysis",
                                   "Catalog Status", "Footage Spectrum"]

    func openMainWindow() {
        // First try to find and unhide an existing main window
        if let w = findMainWindow() {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: false)
            return
        }
        // Otherwise ask SwiftUI to create a new one
        openWindowAction?(id: "main")
    }

    func findMainWindow() -> NSWindow? {
        // SwiftUI stamps a WindowGroup window's identifier with its scene
        // id ("main-AppWindow-1" for WindowGroup(id: "main")) — the ONLY
        // positive identity we have. Title heuristics are the fallback.
        if let byID = NSApp.windows.first(where: { w in
            (w.identifier?.rawValue.hasPrefix("main") ?? false)
                && w.contentView != nil && w.frame.width > 200
        }) {
            return byID
        }
        return NSApp.windows.first { w in
            // Skip known auxiliary windows and tiny/invisible ones
            !auxiliaryTitles.contains(where: { w.title.contains($0) })
            && w.contentView != nil
            && w.frame.width > 200
        }
    }
}

/// Thin wrapper that captures the SwiftUI openWindow environment action
/// so non-View code can reopen the main WindowGroup.
struct MainWindowCapture<Content: View>: View {
    @Environment(\.openWindow) private var openWindow
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .onAppear {
                MainWindowHelper.shared.openWindowAction = openWindow
            }
    }
}

// MARK: - About View

struct AboutView: View {
    /// The REAL family filmstrip, restored 2026-08-04 (Rick: "get that
    /// back") — loaded from LOCAL disk, never bundled: the 2026-08-03
    /// privacy scrub keeps personal media out of git, so the repo ships
    /// only the synthetic placeholder and machines with the family
    /// collage on disk (hand-provisioned, like test fixtures) show the
    /// real one.
    private static let localCollagePath =
        NSHomeDirectory() + "/dev/VideoScan/assets/app_photos/about_collage.png"

    /// The Family Map's border-data credits (Resources/FamilyMap/ATTRIBUTION.txt).
    static let familyMapAttribution =
        "Family map: This mapping made use of data provided by the Historic County Borders Project. Made with Natural Earth."

    private var collage: Image {
        if let local = NSImage(contentsOfFile: Self.localCollagePath) {
            return Image(nsImage: local)
        }
        return Image("AboutCollage")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header collage — full image, nothing on top of the faces
            collage
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity)

            // Title sits below the collage so both rows of family photos stay visible
            VStack(spacing: 4) {
                Text("VideoScan")
                    .font(.largeTitle.bold())
                    // XCUITest hook — SmokeUITests asserts the About window's
                    // content actually rendered, not just that a window with
                    // the right title exists.
                    .accessibilityIdentifier("about.title")
                Text("Find friends and family in all your home videos.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)

            // Body
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    AboutSection(icon: "heart.fill", color: .pink, title: "Find, catalog, and search all your videos."){}
                    AboutSection(icon: "externaldrive.connected.to.line.below", color: .green, title: "Works locally or on networks.") {}
                    AboutSection(icon: "person.crop.rectangle.stack", color: .blue, title: "Repairs, modernizes, and archives your media.") {}
                    AboutSection(icon: "waveform.and.magnifyingglass", color: .purple, title: "Manage and View your Family Tree.") {}
                    AboutSection(icon: "brain.head.profile", color: .indigo, title: "Uses AI technology to find people and events.") {}
                    
                    Divider()

                    HStack {
                        Spacer()
                        VStack(spacing: 4) {
                            Text("Developed by Rick, inspired by Donna.")
                                .font(.headline)
                            Text(BuildInfo.summary)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                // Gauntlet flow 5 asserts the version + git
                                // hash summary line rendered. Test-only.
                                .accessibilityIdentifier("about.buildSummary")
                            HStack(spacing: 4) {
                                Image(systemName: "cpu.fill")
                                    .font(.system(size: 10))
                                Text(ChipInfo.line)
                                    .font(.system(.caption, design: .monospaced))
                            }
                            .foregroundStyle(.secondary)
                            Text("This code can be shared but not sold. (PolyForm Noncom License 1.0)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.tertiary)
                            // Family Map borders (GH #227) — the acknowledgement
                            // the Historic Counties Trust asks for, and Natural
                            // Earth's. Full sources: Resources/FamilyMap/ATTRIBUTION.txt.
                            Text(AboutView.familyMapAttribution)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 4)
                        }
                        Spacer()
                    }
                    .padding(.bottom, 4)
                }
                .padding(24)
            }
        }
        .frame(width: 520, height: 620)
    }
}

struct AboutSection<Content: View>: View {
    let icon: String
    let color: Color
    let title: String
    @ViewBuilder let content: () -> Content

    init(icon: String, color: Color, title: String, @ViewBuilder content: @escaping () -> Content) {
        self.icon = icon; self.color = color; self.title = title; self.content = content
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(color)
                .frame(width: 32)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                content()
                    .font(.body)
                    .foregroundColor(.primary.opacity(0.85))
            }
        }
    }
}

