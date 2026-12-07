// ProcessRunner.swift (VideoScanCore)
// Cancellation-aware subprocess execution — the single shell-out primitive
// for VideoScan. Lifted VERBATIM from the app target (2026-07-28, Stage 1
// of the out-of-process preview helper) so BOTH the app and the CLI helper
// invoke ffmpeg/ffprobe/Python through ONE runner instead of duplicating a
// Process wrapper (the project's ExecuteShellCommand-through-one-module
// rule). The app keeps every existing `ProcessRunner.*` call site working
// via `@_exported import VideoScanCore` (VideoScanCoreExports.swift); only
// the access level changed (internal → public) — behavior, threading, the
// fd-lifecycle state machine, and the deadline/kill escalation are all
// identical, and the app's ProcessRunnerFdLifecycleTests / *StressTests /
// *ConsolidationTests continue to pin them.
//
// For Rick: this was `enum ProcessRunner` in the app's ProcessRunner.swift;
// it moved down into the domain package so the CLI (which links only
// VideoScanCore, not the app) can shell out through the same code. The
// private helper boxes (PipeLifecycle, DeadlineFlag, …) stay private — no
// test reaches them directly.

import Darwin
import Foundation
import os

private let processRunnerLog = Logger(subsystem: "Rick-Breen.VideoScan",
                                      category: "process-runner")

/// Suspend/resume handle for a live `ProcessRunner` child (GH #150 —
/// MFO Pause All). A job creates one control, passes it to
/// `runProcess`/`runStreaming`, and calls `suspend()`/`resume()` from its
/// pause buttons; the runner attaches each launched child.
///
/// For Rick: `Process.suspend()`/`.resume()` are Foundation's counted
/// SIGSTOP/SIGCONT wrappers. The subtleties this class owns:
///   - Pause between phases: a job may run SEVERAL children in sequence
///     (encode → verify). If `suspend()` lands while no child is live, the
///     wish is remembered and `attach()` suspends the next child at birth.
///   - Kill-while-paused: a stopped process does NOT receive SIGTERM until
///     continued — it would just sit there "cancelling" forever. Every
///     ProcessRunner SIGTERM site calls `resumeForKill()` first. (SIGKILL
///     needs no such help; it destroys stopped processes directly.)
///   - Several live children: one job may run children side by side (A/V
///     sync reads sound and picture of both files at once — four). The
///     control holds every live child (weakly) and pauses, resumes and
///     unfreezes-for-kill ALL of them; it once held only the last one
///     attached, so Pause left the others running (2026-11-28).
///   - Its own books, not Foundation's: `Process.suspend()/resume()` keep a
///     signed counter, so a resume sent to a child that was never stopped
///     (Stop racing a launch while paused) left the NEXT stop unbalanced and
///     the child frozen until SIGKILL (review 2026-11-28). The control keeps
///     the set of children IT stopped, signals under its lock, and resumes
///     only those — one stop, one continue, per child.
public final class ProcessControl: @unchecked Sendable {
    private let lock = NSLock()
    /// Live children, held weakly (≈ a set of weak_ptr; a finished child
    /// drops out by itself). Touched only under `lock`.
    private let procs = NSHashTable<Process>.weakObjects()
    /// The children this control stopped and has not continued. Under `lock`.
    private let stopped = NSHashTable<Process>.weakObjects()
    private var wantsSuspended = false
    /// True while the child (or the pending wish) is suspended.
    public var isSuspended: Bool {
        lock.lock(); defer { lock.unlock() }
        return wantsSuspended
    }

    public init() {}

    /// Under `lock`: stop `process` once.
    private func stopLocked(_ process: Process) {
        guard process.isRunning, !stopped.contains(process) else { return }
        if process.suspend() { stopped.add(process) }
    }

    /// Under `lock`: continue `process` only if this control stopped it.
    private func continueLocked(_ process: Process) {
        guard stopped.contains(process) else { return }
        stopped.remove(process)
        if process.isRunning { _ = process.resume() }
    }

    /// Runner-side: adopt a freshly launched child. Applies a pending
    /// suspend wish immediately so "pause between phases" holds.
    func attach(_ process: Process) {
        lock.lock(); defer { lock.unlock() }
        procs.add(process)
        if wantsSuspended { stopLocked(process) }
    }

    /// Suspend every live child (or remember the wish for the next one).
    @discardableResult
    public func suspend() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !wantsSuspended else { return false }
        wantsSuspended = true
        for target in procs.allObjects { stopLocked(target) }
        return true
    }

    /// When the child was last user-resumed (nil if never). The runner's
    /// deadline reads this so a freshly resumed child gets a FULL budget
    /// from resume time — without it, a resume landing just before a
    /// scheduled deadline check kills the child with near-zero runway.
    var lastResumedAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return lastResumedAtValue
    }
    private var lastResumedAtValue: Date?

    /// Resume every child this control stopped and clear any pending wish.
    @discardableResult
    public func resume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard wantsSuspended else { return false }
        wantsSuspended = false
        lastResumedAtValue = Date()
        for target in stopped.allObjects { continueLocked(target) }
        return true
    }

    /// Runner-side, before any SIGTERM: continue a stopped child so the
    /// signal can actually be delivered. Keeps `wantsSuspended` — a job
    /// paused then cancelled must not flip its UI back to "running".
    /// Only the child being killed, and only if this control stopped it:
    /// its paused siblings stay paused, and a call before `attach` is a no-op.
    func resumeForKill(_ process: Process) {
        lock.lock(); defer { lock.unlock() }
        continueLocked(process)
    }
}

/// Cancellation-aware subprocess execution.
/// Wraps `Process` with `withTaskCancellationHandler` so running subprocesses
/// are terminated immediately when the parent task is cancelled.
public enum ProcessRunner {
    public struct Result: Sendable {
        /// What the child wrote to stdout, as far as `stdoutLimitBytes`
        /// allowed. nil ONLY when there was no child to read to its end: it
        /// never launched, the task was cancelled first, or it was abandoned
        /// as unkillable. Since GH #547 a byte that is not UTF-8 no longer
        /// makes this nil (it is U+FFFD in place) — so non-nil says "the child
        /// ran and exited", never "the output is well formed": a consumer
        /// judges `exitCode` and parses strictly.
        public let stdout: String?
        /// The same for stderr; "" when it wrote nothing (or nothing was kept).
        /// When there was no child to read, the runner's own reason instead
        /// ("cancelled", the launch error, "timed out …; abandoned").
        public let stderr: String
        public let exitCode: Int32
        /// True when THIS run's `deadlineSeconds` expired and the runner
        /// itself signalled the child (GH #136). Exit codes alone cannot
        /// carry this: ffmpeg traps SIGTERM and exits nonzero exactly like
        /// a genuine decode failure, so without this flag "we killed it at
        /// our own deadline" and "the tool failed on the file" are
        /// indistinguishable — which is how a healthy 63.7 GB archive got
        /// a persisted "undecodable audio" damage verdict. Defaults false;
        /// callers that don't care see no change (additive).
        ///
        /// RACE NOTE: `timedOut` can be true alongside `exitCode == 0` —
        /// the child may finish in the instant between the deadline
        /// firing and the SIGTERM landing. Consumers must gate on a
        /// nonzero exit FIRST and only then consult `timedOut`;
        /// `succeeded` already answers correctly for that race.
        public var timedOut: Bool = false
        /// True only when `Process.run()` succeeded — the child really
        /// started (Codex 2026-11-05 P0: a tool path that cannot launch
        /// returns normally with exitCode -1, and the scan counted it as an
        /// ffprobe execution). The one source of execution evidence; the
        /// never-launched paths (cancelled first, launch threw) leave false.
        public var launched: Bool = false
        /// True only when the runner REFUSED to launch because the calling
        /// task was already cancelled. With `launched == false` this is how
        /// "the user's Stop got there first" is told from "the tool could
        /// not be started" — the task's cancellation flag cannot say, since
        /// a Stop may land after a genuine launch failure (Codex r1 P2).
        public var cancelledBeforeLaunch: Bool = false
        /// True when `stdoutLimitBytes` dropped at least one byte the child
        /// wrote: `stdout` is then NOT all of it. The only way to know — the
        /// text's length cannot say, because a character the cap cut in half
        /// is left out whole, so a capped stream can be up to three bytes
        /// SHORTER than its cap (GH #547 review). A consumer that needs the
        /// whole stream (a log that must end with a closing line) refuses on
        /// this. With `stdoutLimitBytes: 0` (a caller that streams through
        /// `stdoutLine` / `stdoutData`) it is true as soon as the child writes
        /// anything. False when there was no child to read. (C++: the
        /// `truncated` flag `snprintf`'s return value gives you.)
        public var stdoutTruncated: Bool = false
        /// The same for `stderrLimitBytes` and `stderr`.
        public var stderrTruncated: Bool = false
        /// True when `stdout` holds at least one U+FFFD the collector put in
        /// place of bytes that are not UTF-8 (the strict decode failed; GH
        /// #547 round 4). Before #547 such a stream was nil. The text is still
        /// fit to SHOW; it is not fit to JUDGE: a reader that derives a
        /// verdict or a stored label from the words refuses on this flag —
        /// the bad bytes are almost always a file name the tool echoed, and
        /// lossy decoding is what let a name's fragments read as the tool's
        /// complaint. False when there was no child to read.
        /// (C++: the `error` out-parameter of a converter told to substitute.)
        public var stdoutWasLossy: Bool = false
        /// The same for `stderr`.
        public var stderrWasLossy: Bool = false

        public var succeeded: Bool { exitCode == 0 && stdout != nil }

        /// For a test's `.custom` answer outside this module (app tests
        /// `@_spi(Testing) import VideoScanCore`); production code never
        /// mints a Result — a sensor forbids `ProcessRunner.Result(` in the
        /// app sources. Same fields and defaults as the memberwise init.
        @_spi(Testing) public init(stdout: String?, stderr: String, exitCode: Int32,
                    timedOut: Bool = false, launched: Bool = false, cancelledBeforeLaunch: Bool = false,
                    stdoutTruncated: Bool = false, stderrTruncated: Bool = false,
                    stdoutWasLossy: Bool = false, stderrWasLossy: Bool = false) {
            self.cancelledBeforeLaunch = cancelledBeforeLaunch
            self.stdoutTruncated = stdoutTruncated
            self.stderrTruncated = stderrTruncated
            self.stdoutWasLossy = stdoutWasLossy
            self.stderrWasLossy = stderrWasLossy
            self.stdout = stdout
            self.stderr = stderr
            self.exitCode = exitCode
            self.timedOut = timedOut
            self.launched = launched
        }
    }

    // MARK: - Capture stdout, discard stderr

    /// Run an executable and return its stdout as a string.
    /// Returns nil on failure or cancellation.
    public static func run(executable: String, arguments: [String]) async -> String? {
        await runProcess(executable: executable, arguments: arguments).stdout
    }

    // MARK: - Capture stdout + stderr

    /// Run an executable and return (stdout, stderr) as strings.
    /// Returns nil stdout on failure or cancellation; stderr is best-effort.
    /// `deadlineSeconds` (optional) bounds the subprocess itself — see
    /// `runProcess` for the SIGTERM → SIGKILL → abandon escalation.
    public static func runCapturingStderr(
        executable: String,
        arguments: [String],
        deadlineSeconds: Double? = nil
    ) async -> (stdout: String?, stderr: String) {
        let result = await runProcess(executable: executable, arguments: arguments,
                                      deadlineSeconds: deadlineSeconds)
        return (result.stdout, result.stderr)
    }

    /// Default SIGTERM → SIGKILL grace period for deadline/cancellation
    /// escalation. Long enough for ffmpeg/ffprobe to flush and exit cleanly
    /// on SIGTERM; short enough that a wedged child can't stall a scan.
    public static let defaultKillGraceSeconds: Double = 5.0

    /// Run an executable while draining stdout and stderr continuously.
    /// This is the safe default for ffmpeg/ffprobe/Python subprocesses: a child
    /// that writes more than the OS pipe buffer cannot block waiting for us to
    /// read after termination.
    ///
    /// - Parameters:
    ///   - stdoutLine: optional per-line callback for stdout (complete lines,
    ///     trimmed, delivered in order). Used by callers that parse progress
    ///     streams (e.g. ffmpeg `-progress pipe:1`).
    ///   - stderrLine: same, for stderr.
    ///   - stdoutData: optional raw-bytes callback for stdout (chunks in
    ///     order, as read from the pipe — typically ≤ 64 KB). For binary
    ///     streams (e.g. raw PCM from `ffmpeg -f s32le pipe:1`) that must be
    ///     analysed without buffering the whole output: pass
    ///     `stdoutLimitBytes: 0` so nothing is collected. The callback runs
    ///     on the pipe's reader thread; while it runs the pipe isn't drained,
    ///     so the child blocks — natural back-pressure, bounded memory.
    ///     (≈ C++: a read() loop handing each buffer to a consumer.)
    ///   - stdoutLimitBytes / stderrLimitBytes: cap on the *collected* copy
    ///     returned in `Result`. `nil` = unbounded. Line callbacks always see
    ///     the full stream regardless of the cap.
    ///   - deadlineSeconds: optional bound on the *subprocess itself*, not
    ///     just the awaiting task. Task cancellation alone only sends SIGTERM
    ///     — a child blocked in uninterruptible kernel I/O (the classic case:
    ///     ffprobe stuck reading a dead SMB volume) ignores or never receives
    ///     it, its terminationHandler never fires, and the caller awaits
    ///     forever. The deadline escalates: SIGTERM at the deadline, SIGKILL
    ///     after `killGraceSeconds`, and if even SIGKILL can't reap the
    ///     child, the process is abandoned and the caller resumed with a
    ///     timed-out Result.
    ///   - killGraceSeconds: SIGTERM → SIGKILL (→ abandon) grace period.
    ///     One escalation path serves BOTH triggers — task cancellation and
    ///     `deadlineSeconds`. (C analogy: kill(pid, SIGTERM) then
    ///     kill(pid, SIGKILL) after a timeout — some tools trap TERM
    ///     mid-write and linger.)
    public static func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdoutLine: (@Sendable (String) -> Void)? = nil,
        stderrLine: (@Sendable (String) -> Void)? = nil,
        stdoutData: (@Sendable (Data) -> Void)? = nil,
        stdoutLimitBytes: Int? = nil,
        stderrLimitBytes: Int? = 256 * 1024,
        deadlineSeconds: Double? = nil,
        killGraceSeconds: Double = ProcessRunner.defaultKillGraceSeconds,
        control: ProcessControl? = nil
    ) async -> Result {
        // The seam (2026-11-20, CommandExecutor.swift): one request, handed
        // to the task's executor — `RealCommandExecutor` (→ realRunProcess
        // below) unless a test bound a mock for its own task tree.
        //
        // The callbacks are invoked on the pipe-reader (GCD) threads, which
        // carry no task-locals; a `Task {}` started there (every job's
        // "hop to the main actor with this progress line") would leave the
        // caller's task tree — and its log capture / command mock. They are
        // delivered under the caller's scope instead. In production the
        // scope is the default and `carrying` hands back the same closure.
        let scope = TaskTreeScope.current
        return await executor.run(CommandRequest(
            executable: executable, arguments: arguments, environment: environment,
            stdoutLine: scope.carrying(stdoutLine), stderrLine: scope.carrying(stderrLine),
            stdoutData: scope.carrying(stdoutData),
            stdoutLimitBytes: stdoutLimitBytes, stderrLimitBytes: stderrLimitBytes,
            deadlineSeconds: deadlineSeconds, killGraceSeconds: killGraceSeconds,
            control: control))
    }

    /// The real fork/exec. Only `RealCommandExecutor` and
    /// `ScriptedExecutor`'s real-child behaviours (`.hang`, `.passThrough`)
    /// call it.
    static func realRunProcess(_ request: CommandRequest) async -> Result {
        await spawn(executable: request.executable, arguments: request.arguments,
                    environment: request.environment,
                    stdoutLine: request.stdoutLine, stderrLine: request.stderrLine,
                    stdoutData: request.stdoutData,
                    stdoutLimitBytes: request.stdoutLimitBytes, stderrLimitBytes: request.stderrLimitBytes,
                    deadlineSeconds: request.deadlineSeconds, killGraceSeconds: request.killGraceSeconds,
                    control: request.control)
    }

    /// `runProcess`'s body before the seam, MOVED VERBATIM (2026-11-20):
    /// same parameters, same lines — only the name changed, so the
    /// fd-lifecycle, deadline and kill behaviour pinned by the
    /// ProcessRunner*Tests is the code that ran before.
    private static func spawn(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        stdoutLine: (@Sendable (String) -> Void)?,
        stderrLine: (@Sendable (String) -> Void)?,
        stdoutData: (@Sendable (Data) -> Void)?,
        stdoutLimitBytes: Int?,
        stderrLimitBytes: Int?,
        deadlineSeconds: Double?,
        killGraceSeconds: Double,
        control: ProcessControl?
    ) async -> Result {
        guard !Task.isCancelled else {
            return Result(stdout: nil, stderr: "cancelled", exitCode: -1, cancelledBeforeLaunch: true)
        }

        let proc = Process()
        proc.executableURL  = URL(fileURLWithPath: executable)
        proc.arguments      = arguments
        if let environment { proc.environment = environment }

        let stdoutPipe      = Pipe()
        let stderrPipe      = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError  = stderrPipe

        let stdoutCollector = DataCollector(limitBytes: stdoutLimitBytes)
        let stderrCollector = DataCollector(limitBytes: stderrLimitBytes)
        let stdoutStreamer = LineStreamer(lineHandler: stdoutLine)
        let stderrStreamer = LineStreamer(lineHandler: stderrLine)
        let completion = CompletionBox<Result>()
        let launchState = ProcessLaunchState()
        // Set exactly once, when the per-run deadline fires (before the
        // SIGTERM goes out); the terminationHandler copies it into
        // `Result.timedOut`. Task-cancellation kills do NOT set it — only
        // the runner's own deadline does (GH #136).
        let deadlineFlag = DeadlineFlag()

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        // fd-lifecycle box (walker-subtree-loss incident, 2026-07-02): owns
        // the deadline/escalation work items and closes the parent-side pipe
        // fds at the FIRST terminal event. Before this existed, the deadline
        // was a plain un-cancellable asyncAfter closure that pinned both
        // FileHandles (2 fds) for the full deadline — 300 s per ffprobe —
        // after the child had already exited. A fast rescan bursts hundreds
        // of probes inside that window, exhausting the GUI-app default
        // RLIMIT_NOFILE of 256; from then on contentsOfDirectory fails with
        // Cocoa error 256 (the scan walker loses whole subtrees) and new
        // Pipe()/spawn calls fail with EBADF. Pinned by
        // ProcessRunnerFdLifecycleTests.
        let lifecycle = PipeLifecycle(
            readHandles: [stdoutHandle, stderrHandle],
            writeHandles: [stdoutPipe.fileHandleForWriting, stderrPipe.fileHandleForWriting]
        )
        // CRASH-RACE GUARD (QA 2026-07-02): these handlers run on a GCD
        // thread and can be IN FLIGHT at the instant PipeLifecycle closes the
        // read fd (finishAfterChildExit / abandon). On a closed FileHandle,
        // a bare `handle.availableData` raises NSFileHandleOperationException
        // — an uncaught ObjC exception on a dispatch thread, i.e. a hard
        // crash of the whole app. `lifecycle.readAndDeliver(from:_:)` makes
        // the read and the close MUTUALLY EXCLUSIVE (shared lock + state
        // check), so the race cannot occur at all. Do NOT "simplify" these
        // closures to a direct `handle.availableData` — the lifecycle gate
        // is load-bearing. (The throwing `read(upToCount:)` API is NOT a
        // usable alternative: on Darwin it blocks until count-or-EOF, which
        // stalls live progress streaming — verified empirically 2026-07-02.)
        //
        // LOST-OUTPUT GUARD (CI run 36214064340, 2026-09-26): the read AND
        // its delivery (collector + line callbacks) happen inside ONE
        // `readAndDeliver` critical section, and the terminationHandler's
        // drain takes the same lock. Before, only the read was guarded: a
        // handler could read "out1\nout2\n", the child's exit could run the
        // drain (finding nothing — already read), finish() and resume the
        // caller, and only THEN would the handler append — so the Result
        // and the line callbacks were missing output the child wrote. A
        // concurrent read by both could also reorder lines.
        stdoutHandle.readabilityHandler = { handle in
            lifecycle.readAndDeliver(from: handle) { data in
                stdoutCollector.append(data)
                stdoutStreamer.append(data)
                stdoutData?(data)
            }
        }
        stderrHandle.readabilityHandler = { handle in
            // Same guards as stdout above: reads must go through the
            // lifecycle gate, never a direct `availableData`.
            lifecycle.readAndDeliver(from: handle) { data in
                stderrCollector.append(data)
                stderrStreamer.append(data)
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                completion.setContinuation(continuation)
                proc.terminationHandler = makeTerminationHandler(
                    stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                    stdoutCollector: stdoutCollector, stderrCollector: stderrCollector,
                    stdoutStreamer: stdoutStreamer, stderrStreamer: stderrStreamer,
                    stdoutData: stdoutData,
                    completion: completion, lifecycle: lifecycle,
                    deadlineFlag: deadlineFlag
                )
                guard !Task.isCancelled, launchState.markLaunchingUnlessCancelled() else {
                    stdoutHandle.readabilityHandler = nil
                    stderrHandle.readabilityHandler = nil
                    lifecycle.finishNeverLaunched()
                    completion.resume(Result(stdout: nil, stderr: "cancelled", exitCode: -1, cancelledBeforeLaunch: true))
                    return
                }
                launchAndArm(
                    proc: proc, executable: executable,
                    deadlineSeconds: deadlineSeconds, killGraceSeconds: killGraceSeconds,
                    stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                    completion: completion, lifecycle: lifecycle,
                    launchState: launchState, deadlineFlag: deadlineFlag,
                    control: control
                )
            }
        } onCancel: {
            launchState.markCancelled()
            if proc.isRunning {
                // A SIGSTOPped child can't receive SIGTERM — continue it
                // first so cancel-while-paused actually cancels (GH #150).
                control?.resumeForKill(proc)
                proc.terminate()
                // Escalate SIGTERM → SIGKILL (→ abandon) if the child lingers
                // past the grace period. `isRunning` is re-checked at fire
                // time so a child that exited cleanly is never signalled again.
                escalateAfterTerminate(
                    proc: proc, executable: executable,
                    killGraceSeconds: killGraceSeconds,
                    stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                    completion: completion, lifecycle: lifecycle,
                    deadlineFlag: deadlineFlag,
                    reason: "cancelled"
                )
            }
        }
    }

    /// Build the Process terminationHandler: drain both pipes, release the
    /// per-run fd lifecycle, resume the caller. Extracted from `spawn`
    /// purely for function-length hygiene — behavior is identical.
    private static func makeTerminationHandler(
        stdoutHandle: FileHandle,
        stderrHandle: FileHandle,
        stdoutCollector: DataCollector,
        stderrCollector: DataCollector,
        stdoutStreamer: LineStreamer,
        stderrStreamer: LineStreamer,
        stdoutData: (@Sendable (Data) -> Void)?,
        completion: CompletionBox<Result>,
        lifecycle: PipeLifecycle,
        deadlineFlag: DeadlineFlag
    ) -> (@Sendable (Process) -> Void) {
        return { process in
            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil

            // If the abandon path already closed the handles (child was
            // declared unkillable but eventually exited), the drain below
            // would raise on a closed fd — skip it; the caller was already
            // resumed with the timed-out Result.
            guard lifecycle.beginDraining() else { return }

            // Exclusive with every readabilityHandler read+deliver: waits
            // out one already in flight, so its data is appended BEFORE the
            // tail below and before the caller is resumed (lost-output
            // guard, see runProcess).
            lifecycle.withReadsExcluded {
                let remainingOut = stdoutHandle.readDataToEndOfFile()
                if !remainingOut.isEmpty {
                    stdoutCollector.append(remainingOut)
                    stdoutStreamer.append(remainingOut)
                    stdoutData?(remainingOut)
                }
                stdoutStreamer.finish()

                let remainingErr = stderrHandle.readDataToEndOfFile()
                if !remainingErr.isEmpty {
                    stderrCollector.append(remainingErr)
                    stderrStreamer.append(remainingErr)
                }
                stderrStreamer.finish()
            }

            // Child exited: cancel any pending deadline/escalation work
            // items and close the parent-side READ fds NOW — not 300 s from
            // now when the deadline block fires.
            lifecycle.finishAfterChildExit()

            let out = stdoutCollector.decoded, err = stderrCollector.decoded
            completion.resume(
                Result(
                    stdout: out.text,
                    stderr: err.text,
                    exitCode: process.terminationStatus,
                    timedOut: deadlineFlag.didFire,
                    launched: true,
                    stdoutTruncated: stdoutCollector.truncated,
                    stderrTruncated: stderrCollector.truncated,
                    stdoutWasLossy: out.lossy,
                    stderrWasLossy: err.lossy
                )
            )
        }
    }

    /// Launch the child and arm the deadline/cancellation escalation.
    /// Extracted from `spawn` (runProcess's body before the seam) for
    /// function-length hygiene.
    private static func launchAndArm(
        proc: Process,
        executable: String,
        deadlineSeconds: Double?,
        killGraceSeconds: Double,
        stdoutHandle: FileHandle,
        stderrHandle: FileHandle,
        completion: CompletionBox<Result>,
        lifecycle: PipeLifecycle,
        launchState: ProcessLaunchState,
        deadlineFlag: DeadlineFlag,
        control: ProcessControl? = nil
    ) {
        do {
            try proc.run()
            // Hand the live child to the pause control. AFTER run() —
            // suspend() on an unlaunched Process raises — and BEFORE the
            // deadline arming, so a pause-before-launch wish is already
            // applied by the time anything else can signal the child.
            control?.attach(proc)
            if let deadlineSeconds {
                scheduleDeadline(
                    afterSeconds: deadlineSeconds,
                    killGraceSeconds: killGraceSeconds,
                    proc: proc,
                    executable: executable,
                    stdoutHandle: stdoutHandle,
                    stderrHandle: stderrHandle,
                    completion: completion,
                    lifecycle: lifecycle,
                    deadlineFlag: deadlineFlag,
                    control: control
                )
            }
            if launchState.isCancelled, proc.isRunning {
                control?.resumeForKill(proc)
                proc.terminate()
                escalateAfterTerminate(
                    proc: proc, executable: executable,
                    killGraceSeconds: killGraceSeconds,
                    stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                    completion: completion, lifecycle: lifecycle,
                    deadlineFlag: deadlineFlag,
                    reason: "cancelled"
                )
            }
        } catch {
            stdoutHandle.readabilityHandler = nil
            stderrHandle.readabilityHandler = nil
            // The child never spawned, so every pipe end is still
            // parent-owned — close all four or a misconfigured tool path
            // leaks fds on every attempt.
            lifecycle.finishNeverLaunched()
            completion.resume(Result(stdout: nil, stderr: error.localizedDescription, exitCode: -1))
        }
    }

    // MARK: - Deadline / kill escalation

    /// Fire the subprocess deadline: SIGTERM, then escalate. No-op if the
    /// process already exited (`isRunning` guard) — normal completions never
    /// see any of this.
    private static func scheduleDeadline(
        afterSeconds: Double,
        killGraceSeconds: Double,
        proc: Process,
        executable: String,
        stdoutHandle: FileHandle,
        stderrHandle: FileHandle,
        completion: CompletionBox<Result>,
        lifecycle: PipeLifecycle,
        deadlineFlag: DeadlineFlag,
        control: ProcessControl? = nil
    ) {
        let tool = (executable as NSString).lastPathComponent
        // Cancellable work item, NOT a bare asyncAfter closure: when the
        // child exits normally, finishAfterChildExit() cancels this item so
        // it cannot pin the Process + FileHandles (and their fds) for the
        // remaining deadline (walker-subtree-loss incident, 2026-07-02).
        lifecycle.schedule(on: DispatchQueue.global(qos: .utility), after: afterSeconds) {
            guard proc.isRunning else { return }
            // A paused child is silent BY DESIGN (MFO Pause All, GH #150):
            // its deadline must not fire while suspended, or pausing any
            // deadline-guarded job longer than its budget kills the child
            // and mints a bogus timed-out result. Restart the full clock
            // and look again — the reschedule goes through the same
            // lifecycle box, so a normal exit still cancels it. A child
            // resumed less than a full period ago gets the remainder of
            // a fresh budget from resume time, so a resume landing just
            // before this check can never kill it with zero runway.
            if let control {
                if control.isSuspended {
                    processRunnerLog.info("\(tool, privacy: .public) pid \(proc.processIdentifier) suspended at deadline — clock restarted")
                    scheduleDeadline(
                        afterSeconds: afterSeconds,
                        killGraceSeconds: killGraceSeconds,
                        proc: proc, executable: executable,
                        stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                        completion: completion, lifecycle: lifecycle,
                        deadlineFlag: deadlineFlag, control: control
                    )
                    return
                }
                if let resumedAt = control.lastResumedAt {
                    let sinceResume = Date().timeIntervalSince(resumedAt)
                    if sinceResume < afterSeconds {
                        scheduleDeadline(
                            afterSeconds: afterSeconds - sinceResume,
                            killGraceSeconds: killGraceSeconds,
                            proc: proc, executable: executable,
                            stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                            completion: completion, lifecycle: lifecycle,
                            deadlineFlag: deadlineFlag, control: control
                        )
                        return
                    }
                }
            }
            // Mark BEFORE signalling so the terminationHandler (which can
            // run immediately after terminate()) always sees it (GH #136).
            deadlineFlag.markFired()
            processRunnerLog.warning("\(tool, privacy: .public) pid \(proc.processIdentifier) exceeded \(afterSeconds, format: .fixed(precision: 0), privacy: .public)s deadline — sending SIGTERM")
            control?.resumeForKill(proc)
            proc.terminate()
            escalateAfterTerminate(
                proc: proc, executable: executable,
                killGraceSeconds: killGraceSeconds,
                stdoutHandle: stdoutHandle, stderrHandle: stderrHandle,
                completion: completion, lifecycle: lifecycle,
                deadlineFlag: deadlineFlag,
                reason: "deadline \(Int(afterSeconds))s"
            )
        }
    }

    /// After SIGTERM has been sent: SIGKILL once the grace period lapses, and
    /// if the child survives even SIGKILL (stuck in uninterruptible kernel
    /// I/O — e.g. a read against a dead SMB mount, where the kernel can't
    /// deliver any signal until the I/O returns), abandon it: detach the pipe
    /// handlers and resume the caller with a failed Result. Without the
    /// abandon step, terminationHandler never fires and the awaiting task —
    /// and the whole scan behind it — hangs forever.
    ///
    /// PID-reuse safety: SIGKILL is only sent while `proc.isRunning` is true,
    /// i.e. while Foundation still owns the unreaped child, so the pid cannot
    /// yet have been recycled (modulo a microsecond TOCTOU window that is
    /// inherent to kill(2) and accepted here).
    private static func escalateAfterTerminate(
        proc: Process,
        executable: String,
        killGraceSeconds: Double,
        stdoutHandle: FileHandle,
        stderrHandle: FileHandle,
        completion: CompletionBox<Result>,
        lifecycle: PipeLifecycle,
        deadlineFlag: DeadlineFlag,
        reason: String
    ) {
        let tool = (executable as NSString).lastPathComponent
        let queue = DispatchQueue.global(qos: .utility)
        lifecycle.schedule(on: queue, after: killGraceSeconds) {
            guard proc.isRunning else { return }
            processRunnerLog.warning("\(tool, privacy: .public) pid \(proc.processIdentifier) ignored SIGTERM (\(reason, privacy: .public)) — sending SIGKILL")
            kill(proc.processIdentifier, SIGKILL)
            lifecycle.schedule(on: queue, after: killGraceSeconds) {
                guard proc.isRunning else { return }
                processRunnerLog.error("\(tool, privacy: .public) pid \(proc.processIdentifier) survived SIGKILL (uninterruptible I/O?) — abandoning process and resuming caller")
                stdoutHandle.readabilityHandler = nil
                stderrHandle.readabilityHandler = nil
                // Abandon also RELEASES the parent-side read fds — the whole
                // point is that a wedged child must not pin scan resources.
                // beginDraining()/abandon() are mutually exclusive, so a
                // child that exits after abandonment cannot double-drain.
                if lifecycle.abandon() {
                    completion.resume(Result(stdout: nil,
                                             stderr: "timed out (\(reason)); process unkillable, abandoned",
                                             exitCode: -1,
                                             timedOut: deadlineFlag.didFire,
                                             launched: true))
                }
            }
        }
    }

    // MARK: - Stream stderr to callback, capture stdout for structured output

    /// Run an executable, streaming stderr line-by-line to `stderrLine`,
    /// and return the full stdout string when the process exits.
    ///
    /// Designed for tools (e.g. Python recognition scripts) that write
    /// human-readable progress to stderr and machine-readable JSON to stdout.
    /// Returns nil if the process could not be launched or was cancelled.
    public static func runStreaming(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        control: ProcessControl? = nil,
        stderrLine: @escaping @Sendable (String) -> Void
    ) async -> String? {
        let result = await runProcess(
            executable: executable,
            arguments: arguments,
            environment: environment,
            stderrLine: stderrLine,
            control: control
        )
        if result.exitCode == -1, result.stdout == nil, !result.stderr.isEmpty {
            stderrLine("Could not launch: \(executable) — \(result.stderr)")
        }
        return result.stdout
    }

    /// Per-run fd lifecycle: owns the deadline/escalation DispatchWorkItems
    /// and the parent-side pipe FileHandles, and guarantees the fds are
    /// released at the FIRST terminal event instead of when the last
    /// asyncAfter block fires (walker-subtree-loss incident, 2026-07-02 —
    /// see the note in `runProcess` and ProcessRunnerFdLifecycleTests).
    ///
    /// For Rick: a mutex-guarded state machine —
    ///   running → draining → closed   (normal child exit)
    ///   running → closed              (abandon / never launched)
    /// `draining` exists so the abandon block and the terminationHandler can
    /// never both operate on the handles: whoever transitions first wins.
    private final class PipeLifecycle: @unchecked Sendable {
        private enum State { case running, draining, closed }

        private let lock = NSLock()
        /// Serializes readabilityHandler reads against the explicit read-fd
        /// close (crash-race guard, QA 2026-07-02) — separate from `lock` so
        /// a read in progress never blocks state transitions or scheduling.
        private let readLock = NSLock()
        private var state: State = .running
        private var workItems: [DispatchWorkItem] = []
        private let readHandles: [FileHandle]
        private let writeHandles: [FileHandle]

        init(readHandles: [FileHandle], writeHandles: [FileHandle]) {
            self.readHandles = readHandles
            self.writeHandles = writeHandles
        }

        /// Crash-race guard for the readabilityHandler closures: an in-flight
        /// handler invocation can otherwise race the explicit read-fd close
        /// in `finishAfterChildExit()`/`abandon()`, and `availableData` on a
        /// closed FileHandle raises NSFileHandleOperationException — an
        /// uncaught ObjC exception on a GCD thread, i.e. a hard app crash.
        /// Holding `readLock` across BOTH this read and the close (see
        /// `close(alsoWriteEnds:expected:)`) makes them mutually exclusive:
        /// once the state is `.closed` the handler sees it here and returns
        /// empty instead of touching a dead handle. `availableData` cannot
        /// stall the lock: dispatch only invokes the handler when the fd is
        /// readable (data or EOF), so the read returns immediately.
        ///
        /// Lost-output guard (2026-09-26): read AND hand the bytes to `deliver` inside one `readLock`
        /// critical section, so the terminationHandler's drain (which runs
        /// under `withReadsExcluded`) can never finish and resume the caller
        /// between a handler's read and its delivery. `deliver` is not
        /// called for an empty read (EOF, or the run already closed).
        func readAndDeliver(from handle: FileHandle, _ deliver: (Data) -> Void) {
            readLock.lock()
            defer { readLock.unlock() }
            let data = readLocked(from: handle)
            if !data.isEmpty { deliver(data) }
        }

        /// Run `body` (the terminationHandler's drain) with no readability
        /// read/delivery in progress. Must not be nested inside `close` —
        /// `close` takes `readLock` too; the drain calls
        /// `finishAfterChildExit()` only after this returns.
        func withReadsExcluded(_ body: () -> Void) {
            readLock.lock()
            defer { readLock.unlock() }
            body()
        }

        /// Caller holds `readLock`.
        private func readLocked(from handle: FileHandle) -> Data {
            lock.lock()
            let isClosed = state == .closed
            lock.unlock()
            guard !isClosed else { return Data() }
            return handle.availableData
        }

        /// Schedule a cancellable deadline/escalation block. No-op when the
        /// run already reached a terminal state (e.g. the deadline fired,
        /// SIGTERM worked, terminationHandler finished the run, and only
        /// then the escalation tries to arm the SIGKILL stage).
        func schedule(on queue: DispatchQueue, after seconds: Double,
                      _ body: @escaping @Sendable () -> Void) {
            let item = DispatchWorkItem(block: body)
            lock.lock()
            guard state == .running else {
                lock.unlock()
                return
            }
            workItems.append(item)
            lock.unlock()
            queue.asyncAfter(deadline: .now() + seconds, execute: item)
        }

        /// terminationHandler entry gate: running → draining. Returns false
        /// when the run was already closed (abandoned) — the handles are
        /// gone, so the caller must not touch them.
        func beginDraining() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .running else { return false }
            state = .draining
            return true
        }

        /// Normal child exit (after draining): cancel pending work items and
        /// close the parent-side READ fds. The write ends were handed to the
        /// child at spawn — Foundation already closed the parent's copies,
        /// so they are deliberately NOT touched here (double-close hazard).
        func finishAfterChildExit() {
            close(alsoWriteEnds: false, expected: .draining)
        }

        /// The child never spawned (pre-launch cancel, `run()` throw): every
        /// pipe end is still parent-owned, so all four fds are closed.
        func finishNeverLaunched() {
            close(alsoWriteEnds: true, expected: .running)
        }

        /// Unkillable-child abandonment: release the read fds so a wedged
        /// child cannot pin scan resources. Returns false if the child beat
        /// us to terminationHandler (that path owns cleanup + resume).
        func abandon() -> Bool {
            close(alsoWriteEnds: false, expected: .running)
        }

        @discardableResult
        private func close(alsoWriteEnds: Bool, expected: State) -> Bool {
            lock.lock()
            guard state == expected else {
                lock.unlock()
                return false
            }
            state = .closed
            let items = workItems
            workItems = []
            lock.unlock()
            for item in items { item.cancel() }
            // readLock pairs with readAndDeliver(from:_:): wait out any
            // in-flight readabilityHandler read before closing its fd, and
            // any handler arriving after this sees state == .closed and
            // never touches the handle. (`lock` is NOT held here, so the
            // handler's brief lock/unlock state check cannot deadlock.)
            readLock.lock()
            for handle in readHandles { try? handle.close() }
            readLock.unlock()
            if alsoWriteEnds {
                for handle in writeHandles { try? handle.close() }
            }
            return true
        }
    }

    /// One-way latch: set when THIS run's `deadlineSeconds` expired (GH
    /// #136). Written on the deadline's utility queue, read from the
    /// terminationHandler's GCD thread — hence the lock. (For Rick: a
    /// mutex-guarded bool; std::atomic<bool> would do in C++, but the
    /// repo's convention for these tiny boxes is NSLock.)
    private final class DeadlineFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        func markFired() {
            lock.lock()
            fired = true
            lock.unlock()
        }

        var didFire: Bool {
            lock.lock()
            defer { lock.unlock() }
            return fired
        }
    }

    /// Thread-safe collector for pipe data arriving via readabilityHandler:
    /// the copy of a stream that `Result.stdout` / `Result.stderr` return.
    ///
    /// `string` is always what the child wrote, as far as the cap allowed
    /// (GH #547). It used to decode the whole buffer strictly, so ONE byte
    /// that is not UTF-8 (a Latin-1 file name a tool echoes), or a cap that
    /// cut inside a multibyte character, turned the whole stream into nil —
    /// `Result.stderr` "" — while the line callback showed the complaint. A
    /// failure tail quoted nothing, and a proof path's "one word on stderr is
    /// an error" saw no word. Now:
    ///   * valid text is returned exactly as before (the strict decode is
    ///     still tried first, so nothing changes for it, byte for byte);
    ///   * otherwise each byte that is not UTF-8 is U+FFFD in place and the
    ///     text around it is kept — the rule `LineStreamer` follows (GH #261);
    ///   * when the cap dropped bytes, a character it cut in half is left out
    ///     whole (that cut is the runner's, not the child's) — and ONLY that:
    ///     the last one to three bytes must be the valid start of a longer
    ///     character (a lead C2…DF, E0…EF or F0…F4, then continuation bytes
    ///     its second-byte range allows). Bytes at the cap that start nothing
    ///     — C0, C1, F5…FF, a stray continuation byte, E0 80 (over-long),
    ///     ED A0 (a surrogate), F4 90 (past U+10FFFF) — are the CHILD's bad
    ///     bytes and are shown as U+FFFD like any other. A stream the CHILD
    ///     ended mid-character is not trimmed either: its cut is shown.
    ///   * `truncated` says whether the cap dropped anything
    ///     (`Result.stdoutTruncated` / `.stderrTruncated`): after the trim a
    ///     capped stream can be shorter than its cap, so a length cannot say.
    /// (C++: `std::string` bytes you keep, and a decoder told to substitute
    /// instead of throw.)
    ///
    /// Memory: the collected bytes are at most the cap (stderr's default is
    /// 256 KiB; a nil cap is unbounded, as it always was — a caller streaming
    /// binary through `stdoutData` passes `stdoutLimitBytes: 0`). `string` is
    /// one more copy of them; when it has to substitute, at most 3× (U+FFFD is
    /// three bytes, one per bad byte).
    /// Internal, not private, for ProcessRunnerCollectedOutputTests.
    final class DataCollector: @unchecked Sendable {
        private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]
        private let lock = NSLock()
        private let limitBytes: Int?
        private var data = Data()
        /// True once the cap dropped at least one byte the child wrote.
        private var cutByCap = false

        init(limitBytes: Int? = nil) {
            self.limitBytes = limitBytes
        }

        func append(_ chunk: Data) {
            lock.lock()
            if let limitBytes {
                let remaining = max(0, limitBytes - data.count)
                if chunk.count > remaining { cutByCap = true }
                if remaining > 0 {
                    data.append(chunk.prefix(remaining))
                }
            } else {
                data.append(chunk)
            }
            lock.unlock()
        }

        /// True once the cap dropped at least one byte: `string` is not all the child wrote.
        var truncated: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cutByCap
        }

        var string: String { decoded.text }

        /// The text, and whether any byte had to be replaced by U+FFFD to make
        /// it (`Result.stdoutWasLossy` / `.stderrWasLossy`, GH #547 round 4).
        /// A character the CAP cut in half is not a replacement: it is left
        /// out (`withoutACharacterCutAtTheEnd`) and does not set `lossy`.
        var decoded: (text: String, lossy: Bool) {
            lock.lock()
            let bytes = cutByCap ? Self.withoutACharacterCutAtTheEnd(data) : data
            lock.unlock()
            if let exact = String(data: bytes, encoding: .utf8) { return (exact, false) }
            // Not UTF-8 somewhere: substitute, never drop. The strict decode above swallows a leading
            // byte-order mark; do the same here so one stream reads one way with or without a bad byte.
            let text = bytes.starts(with: Self.byteOrderMark) ? bytes.dropFirst(Self.byteOrderMark.count) : bytes
            // Lossy on purpose: the failable initializer is what emptied the Result (GH #547).
            // swiftlint:disable:next optional_data_string_conversion
            return (String(decoding: text, as: UTF8.self), true)
        }

        /// `data` without a multibyte character whose first bytes are its last
        /// bytes (the cap fell inside it). Looks at the last three bytes only:
        /// walks back over continuation bytes (10xxxxxx) to the byte before
        /// them. If that is a lead byte of a character LONGER than what is
        /// there, and the byte after it (when there is one) is in the range
        /// that lead allows (Unicode table 3-7, well-formed UTF-8), the bytes
        /// are a character the cap cut and they go. Anything else at the end
        /// — a complete character, a stray continuation byte, a byte or pair
        /// that starts nothing — is the child's and is left for the decoder
        /// to keep or mark. (C++: the tail check of a strict UTF-8 validator.)
        static func withoutACharacterCutAtTheEnd(_ data: Data) -> Data {
            let count = data.count
            var back = 1                                    // how many bytes from the end `byte` is
            while back <= min(3, count) {
                let at = data.startIndex + count - back
                let byte = data[at]
                if byte & 0xC0 == 0x80 { back += 1; continue }          // 10xxxxxx: a continuation byte
                let length: Int
                var second: ClosedRange<UInt8> = 0x80...0xBF            // what may follow this lead
                switch byte {
                case 0xC2...0xDF: length = 2
                case 0xE0: length = 3; second = 0xA0...0xBF             // below A0: over-long
                case 0xED: length = 3; second = 0x80...0x9F             // above 9F: a surrogate
                case 0xE1...0xEF: length = 3
                case 0xF0: length = 4; second = 0x90...0xBF             // below 90: over-long
                case 0xF4: length = 4; second = 0x80...0x8F             // above 8F: past U+10FFFF
                case 0xF1...0xF3: length = 4
                default: return data                                    // ASCII, or C0, C1, F5…FF: starts nothing
                }
                guard length > back else { return data }                // all there (or too many bytes after it)
                if back >= 2, !second.contains(data[at + 1]) { return data }
                return data.prefix(count - back)
            }
            return data
        }
    }

    /// Turns a pipe's reads into whole lines for `stdoutLine:` / `stderrLine:`.
    ///
    /// A pipe read ends wherever the kernel's buffer did — also in the middle
    /// of a multibyte UTF-8 character. So the BYTES are buffered and cut at
    /// `\n` (0x0A, which is never part of a multibyte sequence), and only a
    /// complete line is decoded; the bytes after the last newline wait for the
    /// next read. GH #261: this used to decode each read on its own and drop
    /// the whole read — every line in it — when it ended mid-character.
    /// (C++: a `std::string` byte buffer you `find('\n')` in, not a decoder
    /// you feed arbitrary fragments.)
    ///
    /// A line that is not UTF-8 at all (a Latin-1 file name echoed by a tool)
    /// is delivered with U+FFFD in place of the bad bytes, never dropped: the
    /// caller is shown what the child wrote, and its neighbours are unaffected.
    ///
    /// Memory: `pending` holds only the bytes since the last newline, so its
    /// worst case is the longest run the child writes without one (ffmpeg and
    /// ffprobe lines are < 1 KB; a child that never writes a newline grows it
    /// without bound, as the String buffer before it did). The decoded lines
    /// of one read live for that one call (a read is at most the pipe buffer,
    /// 64 KiB). Nothing is kept when there is no handler.
    /// Internal, not private, for ProcessRunnerLineStreamTests.
    final class LineStreamer: @unchecked Sendable {
        private static let newline: UInt8 = 0x0A
        private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]
        private let lock = NSLock()
        private let lineHandler: (@Sendable (String) -> Void)?
        private var pending = Data()
        /// Bytes held for a line whose newline has not arrived (tests).
        var pendingByteCount: Int { lock.lock(); defer { lock.unlock() }; return pending.count }

        init(lineHandler: (@Sendable (String) -> Void)?) {
            self.lineHandler = lineHandler
        }

        func append(_ data: Data) {
            guard let lineHandler, !data.isEmpty else { return }
            lock.lock()
            // Only the new bytes can hold a newline: `pending` never does.
            guard let lastInChunk = data.lastIndex(of: Self.newline) else {
                pending.append(data)
                lock.unlock()
                return
            }
            var whole = pending
            whole.append(data[data.startIndex..<lastInChunk])
            pending = Data(data[data.index(after: lastInChunk)...])     // a fresh, zero-based buffer
            lock.unlock()

            for line in whole.split(separator: Self.newline) {
                Self.deliver(line, to: lineHandler)
            }
        }

        func finish() {
            guard let lineHandler else { return }
            lock.lock()
            let tail = pending
            pending = Data()
            lock.unlock()
            Self.deliver(tail, to: lineHandler)
        }

        /// One line's bytes → text (lossy: U+FFFD for bytes that are not UTF-8), trimmed; blank lines are not delivered.
        /// A leading byte-order mark (EF BB BF) is not text: `String(data:encoding:)`, which this replaced, swallowed
        /// it, and a caller's `hasPrefix("out_time_us=")` must still match (review 2026-12-04). Inside a line it is kept.
        private static func deliver(_ bytes: Data, to lineHandler: @Sendable (String) -> Void) {
            let text = bytes.starts(with: byteOrderMark) ? bytes.dropFirst(byteOrderMark.count) : bytes
            // Lossy on purpose: the failable initializer is what dropped lines (GH #261).
            // swiftlint:disable:next optional_data_string_conversion
            let trimmed = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lineHandler(trimmed) }
        }
    }

    private final class CompletionBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var result: T?

        func setContinuation(_ continuation: CheckedContinuation<T, Never>) {
            lock.lock()
            if let result {
                self.result = nil
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }

        func resume(_ value: T) {
            lock.lock()
            if let continuation {
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: value)
            } else if result == nil {
                result = value
                lock.unlock()
            } else {
                lock.unlock()
            }
        }
    }

    private final class ProcessLaunchState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func markLaunchingUnlessCancelled() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return false }
            return true
        }

        func markCancelled() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            let result = cancelled
            lock.unlock()
            return result
        }
    }
}
