// XPCConnectionLog.swift — VideoScanCore/Background
//
// What the helper's XPC listener writes to background.log about its
// connections (GH #428). The app asks for status once a minute, and every
// ask is its own connection: accepted, answered, closed. Logging both ends
// put ~2,900 lines a day in the log and buried the START/OUTCOME lines.
// The logging rule is "log a change, never a poll", so:
//
//   • the FIRST accepted connection from a client → one line (a new client)
//   • every refusal                               → one line, always
//   • a later accept from that client, any close  → nothing
//
// The listener (VideoScanBackground/XPCServer.swift) owns the Security
// framework calls and the words; the DECISION to write lives here, pure, so
// it has a test — the same split as `PeerTrustPolicy`.
//
// A client is the pid AND the accepted line's own words (review 12/04): the
// kernel reuses pids, so the app's old pid can come back as the helper's CLI.
// The line names the peer's identifier where the listener read one, so a
// different program on a remembered pid has different words and is
// announced. Where the line carries only the pid (the certificate tier),
// the pid is all there is to tell clients apart. This set is a label for
// the log, never an identity: who may connect is decided by the
// code-signing check on every connection.
//
// Memory: at most `capacity` (256) entries of a pid and one log line
// (~100 bytes) — about 40 KB worst case. When the set is full it is emptied
// before the new client goes in: a client still polling is then announced
// once more — one extra line per 256 new clients, never one per poll.
//
// C++ reading: a mutex-guarded `std::unordered_set<std::pair<pid_t,
// std::string>>` in front of the logger; `accepted()` logs only when
// `insert()` reports a new element.

import Foundation

public final class XPCConnectionLog: @unchecked Sendable {
    /// The most clients remembered at once.
    public static let capacity = 256

    private struct Client: Hashable {
        let pid: Int32
        let words: String
    }

    private let log: any BackgroundLogSink
    private let lock = NSLock()
    /// Clients whose first accepted connection has been logged. Under `lock`.
    private var announced: Set<Client> = []

    public init(log: any BackgroundLogSink) { self.log = log }

    /// An accepted connection. Writes `note` (when there is one) and then
    /// `words` the first time this pid is seen WITH these words; nothing
    /// after that. `words` must name the peer as far as the caller knows it.
    public func accepted(pid: Int32, words: String, note: String? = nil) {
        let client = Client(pid: pid, words: words)
        lock.lock()
        if announced.contains(client) {
            lock.unlock()
            return
        }
        if announced.count >= Self.capacity { announced.removeAll(keepingCapacity: true) }
        announced.insert(client)
        // Written under the lock so a client's note and line stay together and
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

    /// How many clients are remembered (for the bound's test).
    public var trackedClientCount: Int {
        lock.lock(); defer { lock.unlock() }
        return announced.count
    }
}
