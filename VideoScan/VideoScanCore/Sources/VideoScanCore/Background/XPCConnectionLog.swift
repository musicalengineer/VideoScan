// XPCConnectionLog.swift — VideoScanCore/Background
//
// What the helper's XPC listener writes to background.log about its
// connections (GH #428). The app asks for status once a minute, and every
// ask is its own connection: opened, answered, closed. Logging both ends
// put ~2,900 lines a day in the log and buried the START/OUTCOME lines.
// The logging rule is "log a change, never a poll", so:
//
//   • the FIRST connection opened by a client       → one line (a new client)
//   • every refusal by the listener                 → one line, always
//   • every connection that ENDS WITHOUT HAVING     → one line, always, never
//     SERVED A REQUEST                                deduplicated
//   • a later open from that client, and the close  → nothing
//     of a connection that served a request
//
// The third row is the audit trail (Codex 12/04, P1): under the code-signing
// requirement XPC itself drops a peer that fails it, when its first message
// arrives — the listener never sees a refusal, only the connection ending.
// A connection that ends with nothing served is therefore reported on EVERY
// attempt, in words that claim no acceptance. The status poll serves a
// request, so its close stays silent and the #428 saving holds.
//
// The listener (VideoScanBackground/XPCServer.swift) owns the Security
// framework calls and reports three events — opened, served, ended; the
// DECISION to write lives here, pure, so it has a test — the same split as
// `PeerTrustPolicy`.
//
// A client is the pid AND the opened line's own words (review 12/04): the
// kernel reuses pids, so the app's old pid can come back as the helper's CLI.
// The line names the peer's identifier where the listener could read one, so
// a different program on a remembered pid has different words and is
// announced. When no identifier could be read (`identityKnown: false`) the
// pid alone proves nothing, so that connection is its own client: announced
// every time, never remembered. This set is a label for the log, never an
// identity: who may connect is decided by the code-signing check.
//
// "Served" is tracked per CONNECTION, in the `Connection` token `opened`
// returns and the listener's handlers hold — a few words each, freed with
// the connection; the log keeps no table of them, so there is nothing to
// bound. Memory of the client set: at most `capacity` (256) entries of a pid
// and one log line (~100 bytes) — about 40 KB worst case. When the set is
// full it is emptied before the new client goes in: a client still polling
// is then announced once more — one extra line per 256 new clients.
//
// C++ reading: a mutex-guarded `std::unordered_set<std::pair<pid_t,
// std::string>>` in front of the logger, and a small ref-counted
// per-connection object with two flags (`served`, `ended`) under its own mutex.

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

    /// One connection's own state: did it ever serve a request, and has its
    /// end been reported. Held by the listener's handlers for that connection.
    public final class Connection: @unchecked Sendable {
        let pid: Int32
        let unservedBecause: String
        private let lock = NSLock()
        private var served = false
        private var ended = false

        init(pid: Int32, unservedBecause: String) {
            self.pid = pid
            self.unservedBecause = unservedBecause
        }

        func markServed() {
            lock.lock(); defer { lock.unlock() }
            served = true
        }

        /// True exactly once, and only when nothing was ever served.
        func endsUnserved() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if ended { return false }
            ended = true
            return !served
        }
    }

    /// A connection was opened. Writes `note` (when there is one) and then
    /// `words` the first time this pid is seen WITH these words; nothing
    /// after that. `words` must name the peer as far as the caller knows it;
    /// with `identityKnown: false` (no identifier could be read) the line is
    /// written every time and nothing is remembered. `unservedBecause`: what
    /// an end with no request served can mean on this path, for `ended`.
    @discardableResult
    public func opened(pid: Int32, words: String, note: String? = nil, identityKnown: Bool = true,
                       unservedBecause: String = "the client quit") -> Connection {
        let connection = Connection(pid: pid, unservedBecause: unservedBecause)
        let client = Client(pid: pid, words: words)
        lock.lock()
        defer { lock.unlock() }
        if identityKnown {
            if announced.contains(client) { return connection }
            if announced.count >= Self.capacity { announced.removeAll(keepingCapacity: true) }
            announced.insert(client)
        }
        // Written under the lock so a client's note and line stay together and
        // two first opens keep their order; the sink takes its own lock
        // and never calls back here.
        if let note { log.write(note) }
        log.write(words)
        return connection
    }

    /// A request on this connection reached the service and is being answered.
    public func served(_ connection: Connection) {
        connection.markServed()
    }

    /// The connection was invalidated or interrupted. Silent when it served
    /// a request; otherwise one line, every time, once per connection (both
    /// handlers may fire), claiming nothing about acceptance.
    public func ended(_ connection: Connection) {
        guard connection.endsUnserved() else { return }
        log.write("XPC connection from pid \(connection.pid) ended before any request was served (\(connection.unservedBecause))")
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
