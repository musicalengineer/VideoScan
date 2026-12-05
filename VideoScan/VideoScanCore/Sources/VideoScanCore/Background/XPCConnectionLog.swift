// XPCConnectionLog.swift — VideoScanCore/Background
//
// What the helper's XPC listener writes to background.log about its
// connections (GH #428). The app asks for status once a minute, and every
// ask is its own connection: accepted, answered, closed. Logging both ends
// put ~2,900 lines a day in the log and buried the START/OUTCOME lines.
// The logging rule is "log a change, never a poll", so:
//
//   • the FIRST accepted connection from a pid   → one line (a new client)
//   • every refusal                              → one line, always
//   • a later accept from that pid, any close    → nothing
//
// The listener (VideoScanBackground/XPCServer.swift) owns the Security
// framework calls and the words; the DECISION to write lives here, pure, so
// it has a test — the same split as `PeerTrustPolicy`.
//
// A pid is a label for "this client process", not an identity: the kernel
// reuses pids, so a new process that inherits a remembered pid is not
// announced. That costs one missing "accepted" line; who may connect is
// decided by the code-signing check on every connection, never by this set.
//
// Memory: at most `pidCapacity` Int32s (256 → about 2 KB with the set's
// overhead). When the set is full it is emptied before the new pid goes in:
// a client still polling is then announced once more — one extra line per
// 256 new clients, never one per poll.
//
// C++ reading: a mutex-guarded `std::unordered_set<pid_t>` in front of the
// logger; `accepted()` logs only when `insert()` reports a new element.

import Foundation

public final class XPCConnectionLog: @unchecked Sendable {
    /// The most pids remembered at once.
    public static let pidCapacity = 256

    private let log: any BackgroundLogSink
    private let lock = NSLock()
    /// Pids whose first accepted connection has been logged. Under `lock`.
    private var announced: Set<Int32> = []

    public init(log: any BackgroundLogSink) { self.log = log }

    /// An accepted connection. Writes `note` (when there is one) and then
    /// `words` the first time `pid` is seen; nothing after that.
    public func accepted(pid: Int32, words: String, note: String? = nil) {
        lock.lock()
        if announced.contains(pid) {
            lock.unlock()
            return
        }
        if announced.count >= Self.pidCapacity { announced.removeAll(keepingCapacity: true) }
        announced.insert(pid)
        // Written under the lock so a pid's note and line stay together and
        // two first-accepts keep their order; the sink takes its own lock
        // and never calls back here.
        if let note { log.write(note) }
        log.write(words)
        lock.unlock()
    }

    /// A refused connection: always written.
    public func refused(_ words: String) {
        log.write(words)
    }

    /// How many pids are remembered (for the bound's test).
    public var trackedPIDCount: Int {
        lock.lock(); defer { lock.unlock() }
        return announced.count
    }
}
