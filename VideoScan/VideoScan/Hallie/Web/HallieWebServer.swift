// HallieWebServer.swift
// Hallie on the home network (Rick 2026-08-21: "talk to Hallie from my MBP
// downstairs… a mini app my wife can use on her iPad").
//
// The smallest thing that works: VideoScan listens on one port, serves one
// page, and answers `POST /api/ask` with the SAME coordinator the chat
// window uses — same routing, same verifier, same citations. No framework,
// no cloud, no app store. Safari's "Add to Home Screen" is the iPad app.
//
// Boundaries, on purpose:
// - Only private (RFC 1918 / link-local / loopback) peers are answered;
//   anyone else gets 403 before a byte of family data moves.
// - A passphrase (X-Hallie-Key) gates every API call.
// - Media streams only for files Safari can play, with HTTP Range support;
//   nothing is transcoded, nothing is written.
// - HTTP/1.1 parsing is deliberately minimal: one request per connection,
//   bounded headers and body, no keep-alive, no chunked bodies.

import Foundation
import Network
import os

/// One parsed HTTP request. Pure value; `HTTPRequest.parse` is unit-tested
/// without a socket.
struct HallieHTTPRequest: Equatable, Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]   // lowercased keys
    let body: Data

    static let maximumHeaderBytes = 16 * 1024
    static let maximumBodyBytes = 64 * 1024

    enum ParseState: Equatable, Sendable {
        case needMore
        case complete(HallieHTTPRequest, consumed: Int)
        case invalid(String)
    }

    /// Parse from the bytes received so far.
    static func parse(_ data: Data) -> ParseState {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > maximumHeaderBytes ? .invalid("headers too large") : .needMore
        }
        guard headerEnd.lowerBound <= maximumHeaderBytes else { return .invalid("headers too large") }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else {
            return .invalid("non-UTF-8 headers")
        }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return .invalid("empty request") }
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            return .invalid("bad request line")
        }
        let method = String(requestLine[0]).uppercased()
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .invalid("bad header") }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? -1
        guard contentLength >= 0 else { return .invalid("bad content-length") }
        guard contentLength <= maximumBodyBytes else { return .invalid("body too large") }
        let bodyStart = headerEnd.upperBound
        guard data.count - bodyStart >= contentLength else { return .needMore }
        let body = data[bodyStart..<(bodyStart + contentLength)]

        let target = String(requestLine[1])
        let pathAndQuery = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pathAndQuery[0]).removingPercentEncoding ?? String(pathAndQuery[0])
        var query: [String: String] = [:]
        if pathAndQuery.count == 2 {
            for pair in pathAndQuery[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let value = kv.count == 2 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                query[key] = value
            }
        }
        return .complete(
            HallieHTTPRequest(method: method, path: path, query: query,
                              headers: headers, body: Data(body)),
            consumed: bodyStart + contentLength)
    }
}

/// One response. `body` may be a file range so large media never sits in
/// memory.
struct HallieHTTPResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        case file(URL, range: Range<Int64>, totalLength: Int64)
    }
    var status: Int
    var reason: String
    var headers: [(String, String)]
    var body: Body

    static func text(_ status: Int, _ text: String) -> HallieHTTPResponse {
        .init(status: status, reason: reasonPhrase(status),
              headers: [("Content-Type", "text/plain; charset=utf-8")],
              body: .data(Data(text.utf8)))
    }

    static func html(_ html: String) -> HallieHTTPResponse {
        .init(status: 200, reason: "OK",
              headers: [("Content-Type", "text/html; charset=utf-8"),
                        ("Cache-Control", "no-store")],
              body: .data(Data(html.utf8)))
    }

    static func json(_ object: Any, status: Int = 200) -> HallieHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return .init(status: status, reason: reasonPhrase(status),
                     headers: [("Content-Type", "application/json; charset=utf-8"),
                               ("Cache-Control", "no-store")],
                     body: .data(data))
    }

    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 416: return "Range Not Satisfiable"
        case 500: return "Internal Server Error"
        default: return "Status \(status)"
        }
    }

    var headBytes: Data {
        var lines = ["HTTP/1.1 \(status) \(reason)"]
        var all = headers
        switch body {
        case .data(let data):
            all.append(("Content-Length", String(data.count)))
        case .file(_, let range, _):
            all.append(("Content-Length", String(range.upperBound - range.lowerBound)))
        }
        all.append(("Connection", "close"))
        for (name, value) in all { lines.append("\(name): \(value)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }
}

enum HallieWebRange {
    /// "bytes=START-END" / "bytes=START-" / "bytes=-SUFFIX" → a half-open
    /// byte range within `length`, or nil when absent/unsatisfiable.
    static func parse(_ header: String?, length: Int64) -> Range<Int64>? {
        guard let header, header.hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst("bytes=".count).split(separator: ",", maxSplits: 1)[0]
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int64(endText), suffix > 0 else { return nil }
            let start = max(0, length - suffix)
            return start..<length
        }
        guard let start = Int64(startText), start >= 0, start < length else { return nil }
        let end = endText.isEmpty ? length - 1 : min(Int64(endText) ?? (length - 1), length - 1)
        guard end >= start else { return nil }
        return start..<(end + 1)
    }
}

enum HallieWebPeer {
    /// Only the home network: loopback, RFC 1918, link-local, ULA.
    static func isPrivate(_ host: String) -> Bool {
        var address = host
        if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
        if address == "::1" || address.hasPrefix("fe80:") || address.hasPrefix("fd") || address.hasPrefix("fc") {
            return true
        }
        if address.hasPrefix("::ffff:") { address = String(address.dropFirst("::ffff:".count)) }
        let octets = address.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, let second) where (16...31).contains(second): return true
        default: return false
        }
    }
}

/// Start-up hand-off between the listener's queue, which learns `.ready` /
/// `.failed`, and the thread in `HallieWebServer.start`, which waits for it.
///
/// Before 2026-09-22 this was a captured `var failure` plus `self.port`,
/// written on the listener queue and read by the caller after
/// `ready.wait(timeout: 5)`. On timeout the read raced a late `.failed`, and a
/// listener that never became ready was kept without throwing. Now every
/// field is behind one lock, the FIRST outcome wins, and once the caller has
/// stopped waiting (`finishWaiting`) later outcomes are refused, so what the
/// caller acted on can never change underneath it.
/// (`@unchecked Sendable` ≈ "this class does its own locking" — the NSLock is
/// the invariant.)
final class HallieListenerStartup: @unchecked Sendable {
    enum Outcome {
        case ready(port: UInt16)
        case failed(any Error)
    }

    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var outcome: Outcome?
    private var lastState = "setup"
    private var closed = false

    /// Listener queue: record a state for the timeout diagnostic.
    func note(state: String) {
        lock.withLock { lastState = state }
    }

    /// Listener queue: report the outcome. Returns false (and changes
    /// nothing) when an outcome already arrived or the caller gave up.
    @discardableResult
    func resolve(_ result: Outcome) -> Bool {
        let accepted = lock.withLock { () -> Bool in
            guard outcome == nil, !closed else { return false }
            outcome = result
            return true
        }
        if accepted { signal.signal() }
        return accepted
    }

    /// Caller: wait up to `timeout`, then close the hand-off. Returns the
    /// outcome, or nil when none arrived in time, plus the last state seen.
    func finishWaiting(timeout: DispatchTimeInterval) -> (outcome: Outcome?, lastState: String) {
        _ = signal.wait(timeout: .now() + timeout)
        return lock.withLock {
            closed = true
            return (outcome, lastState)
        }
    }
}

/// The bytes of one file response, a chunk at a time: the seam between the
/// stream and the disk, so a test can hand the server a slow or counting
/// reader. `read` returns up to `count` bytes at `offset` (empty = no more);
/// `close` releases the file. (C++: a two-function vtable passed by value.)
struct HallieStreamSource: Sendable {
    var read: @Sendable (_ offset: Int64, _ count: Int) throws -> Data
    var close: @Sendable () -> Void

    /// The real file, opened for reading. Throws the open's own error, so
    /// the stream can say why in the log.
    static func file(_ url: URL) throws -> HallieStreamSource {
        let handle = try FileHandle(forReadingFrom: url)
        return HallieStreamSource(
            read: { offset, count in
                try handle.seek(toOffset: UInt64(offset))
                return try handle.read(upToCount: count) ?? Data()
            },
            close: { try? handle.close() })
    }
}

/// The listener. Each connection: read one request, hand it to `handle`,
/// write the response, close. `handle` runs on the main actor because the
/// coordinator does; media streaming reads the file on a utility queue of
/// its own (`HallieFileStream`), never on the listener's queue.
final class HallieWebServer: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (HallieHTTPRequest, _ peer: String) async -> HallieHTTPResponse

    enum StartError: LocalizedError {
        /// The listener reported neither `.ready` nor `.failed` in time.
        case notReady(port: UInt16, seconds: Double, lastState: String)

        var errorDescription: String? {
            switch self {
            case let .notReady(port, seconds, lastState):
                let which = port == 0 ? "an ephemeral port" : "port \(port)"
                return "the listener on \(which) was not ready after \(seconds) s (last state: \(lastState)); it was cancelled"
            }
        }
    }

    private let queue = DispatchQueue(label: "Rick-Breen.VideoScan.HallieWeb")
    // `listener` is touched only by start()/stop(), which callers make from
    // one actor (HallieWebAccess and the tests are @MainActor); the listener
    // queue never reads it.
    private var listener: NWListener?
    private let handler: Handler
    private let openSource: @Sendable (URL) throws -> HallieStreamSource
    private let log: @Sendable (String) -> Void
    // `port` is written on the listener queue (every `.ready`) and read by
    // callers, so it lives behind a lock.
    private let portLock = NSLock()
    private var boundPort: UInt16 = 0
    var port: UInt16 { portLock.withLock { boundPort } }

    /// `openSource` is the test seam for the file reader (default: the
    /// file); `log` is the seam for the one log sink (default: `appLog`).
    init(openSource: @escaping @Sendable (URL) throws -> HallieStreamSource = { try HallieStreamSource.file($0) },
         log: @escaping @Sendable (String) -> Void = { appLog.write($0) },
         handler: @escaping Handler) {
        self.openSource = openSource
        self.log = log
        self.handler = handler
    }

    /// Start on `port` (0 = ephemeral, for tests). Throws if the port is
    /// busy, or if the listener is not ready within `readyTimeout` — in which
    /// case it is cancelled, never kept half-started.
    func start(port requested: UInt16, readyTimeout: DispatchTimeInterval = .seconds(5)) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(
            using: parameters,
            on: requested == 0 ? .any : NWEndpoint.Port(rawValue: requested)!)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let startup = HallieListenerStartup()
        listener.stateUpdateHandler = { [weak self] state in
            startup.note(state: "\(state)")
            switch state {
            case .ready:
                let bound = listener.port?.rawValue ?? requested
                if let self { self.portLock.withLock { self.boundPort = bound } }
                startup.resolve(.ready(port: bound))
            case .failed(let error):
                startup.resolve(.failed(error))
            default: break
            }
        }
        listener.start(queue: queue)
        let (outcome, lastState) = startup.finishWaiting(timeout: readyTimeout)
        switch outcome {
        case .ready:
            self.listener = listener
        case .failed(let error):
            listener.cancel()
            throw error
        case nil:
            listener.cancel()
            let error = StartError.notReady(port: requested, seconds: Self.seconds(readyTimeout),
                                            lastState: lastState)
            appLog.write("Hallie web: \(error.localizedDescription)")
            throw error
        }
    }

    private static func seconds(_ interval: DispatchTimeInterval) -> Double {
        switch interval {
        case .seconds(let s): return Double(s)
        case .milliseconds(let ms): return Double(ms) / 1_000
        case .microseconds(let us): return Double(us) / 1_000_000
        case .nanoseconds(let ns): return Double(ns) / 1_000_000_000
        default: return .infinity
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ connection: NWConnection) {
        let peer: String
        if case .hostPort(let host, _) = connection.endpoint {
            peer = "\(host)"
        } else {
            peer = "unknown"
        }
        connection.start(queue: queue)
        // The lock owns the request bytes received so far (C++: a mutex
        // wrapping the buffer): the receive completions are @Sendable and
        // may not share a captured `var`. Bounded by the parser's header +
        // body caps (16 KiB + 64 KiB) plus one 64 KiB read.
        let buffer = OSAllocatedUnfairLock(initialState: Data())
        @Sendable func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { connection.cancel(); return }
                let parsed = buffer.withLock { bytes -> HallieHTTPRequest.ParseState in
                    if let data { bytes.append(data) }
                    return HallieHTTPRequest.parse(bytes)
                }
                switch parsed {
                case .needMore:
                    if isComplete || error != nil { connection.cancel() } else { receive() }
                case .invalid(let why):
                    self.send(.text(400, why), on: connection)
                case .complete(let request, _):
                    guard HallieWebPeer.isPrivate(peer) else {
                        self.send(.text(403, "Hallie only answers on the home network."), on: connection)
                        return
                    }
                    Task { @MainActor in
                        let response = await self.handler(request, peer)
                        self.send(response, on: connection)
                    }
                }
            }
        }
        receive()
    }

    private func send(_ response: HallieHTTPResponse, on connection: NWConnection) {
        queue.async {
            connection.send(content: response.headBytes, completion: .contentProcessed { _ in })
            switch response.body {
            case .data(let data):
                connection.send(content: data, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            case .file(let url, let range, _):
                self.stream(url: url, range: range, on: connection)
            }
        }
    }

    /// Hand a file response to a `HallieFileStream` (GH #380). This queue —
    /// the server's only one — never opens or reads the file: the stream
    /// does both on a read queue of its own and comes back here only to
    /// send, so a slow disk (a drive spinning up, a 1 MiB read off a NAS)
    /// delays that one response and no other request.
    private func stream(url: URL, range: Range<Int64>, on connection: NWConnection) {
        let openSource = self.openSource
        let stream = HallieFileStream(
            name: url.path,
            open: { try openSource(url) },
            range: range,
            // Serial, one per response: a response's reads stay in order
            // and its file is closed on the queue that reads it; two
            // responses never wait on each other's disk.
            // .userInitiated, not .utility: a person is waiting on these
            // bytes (a video that will not start), and utility I/O is
            // throttled behind a scan or a hash pass on the same drive.
            readQueue: DispatchQueue(label: "Rick-Breen.VideoScan.HallieWeb.read", qos: .userInitiated),
            sendQueue: queue,
            log: log,
            sink: HallieFileStream.Sink(
                send: { data, done in
                    connection.send(content: data, completion: .contentProcessed { error in done(error == nil) })
                },
                finish: { connection.cancel() }))
        // A connection that fails or is cancelled while a chunk is being
        // read tells the stream at once (a failed send already does).
        // Weak: the stream is kept alive by its own step in flight, never
        // by the connection it sends on.
        connection.stateUpdateHandler = { [weak stream] state in
            switch state {
            case .failed, .cancelled: stream?.cancel()
            default: break
            }
        }
        stream.start()
    }
}

/// One file response on its way out: read a chunk, send it, and only when
/// the connection has taken it read the next (GH #380).
///
/// Who touches what — the whole design:
/// - the FILE (`open`, `read`, `close`) only on `readQueue`, a serial
///   queue of its own. So reads are in order, the file is never closed under a
///   read in flight, and nothing here can stall the server's queue;
/// - the CONNECTION (`sink`) only on `sendQueue`, the server's queue;
/// - `ended`, the one shared flag, behind a lock. Whoever sets it first
///   (end of range, a short or failed read, a failed send, `cancel()` from
///   the connection) schedules the one close and the one finish; every
///   later step sees it and does nothing. So: no read begins after the
///   connection closed, and the file is closed exactly once.
///
/// MEMORY, worst case: ONE chunk (1 MiB) per response — either being read
/// or in the connection's hands, never both, because the next read is
/// scheduled by the completion of the send before it. A 4 GB file costs
/// 1 MiB. N responses at once cost N MiB and N threads when every
/// one of them is blocked in a read; N is the number of open media
/// requests on the home network (a handful).
///
/// (For Rick: two single-threaded executors and a std::atomic<bool>; each
/// step posts the next step to the other executor. `@unchecked Sendable` ≈
/// "this class does its own locking": `source` is confined to `readQueue`.)
final class HallieFileStream: @unchecked Sendable {
    /// The connection, as the stream needs it. Called on `sendQueue` only.
    struct Sink: Sendable {
        /// Hand one chunk over. `done(true)` once the connection has taken
        /// it, `done(false)` when it failed; exactly one of them, once.
        var send: @Sendable (Data, _ done: @escaping @Sendable (Bool) -> Void) -> Void
        /// The response is over — complete, failed or cancelled. Called once.
        var finish: @Sendable () -> Void
    }

    static let defaultChunkSize = 1 << 20

    /// The file, for the log line (its path).
    private let name: String
    private let open: @Sendable () throws -> HallieStreamSource
    private let log: @Sendable (String) -> Void
    private let range: Range<Int64>
    private let chunkSize: Int
    private let readQueue: DispatchQueue
    private let sendQueue: DispatchQueue
    private let sink: Sink
    private let ended = OSAllocatedUnfairLock(initialState: false)
    /// `readQueue` only.
    private var source: HallieStreamSource?

    init(name: String, open: @escaping @Sendable () throws -> HallieStreamSource, range: Range<Int64>,
         chunkSize: Int = HallieFileStream.defaultChunkSize,
         readQueue: DispatchQueue, sendQueue: DispatchQueue,
         log: @escaping @Sendable (String) -> Void, sink: Sink) {
        self.name = name
        self.open = open
        self.log = log
        self.range = range
        self.chunkSize = max(1, chunkSize)
        self.readQueue = readQueue
        self.sendQueue = sendQueue
        self.sink = sink
    }

    /// Open the file and send the range. Call once.
    func start() {
        readQueue.async {
            guard !self.hasEnded else { return }
            do {
                self.source = try self.open()
            } catch {
                // A file on a family drive that will not open leaves a line.
                self.log("Hallie web: could not open \(self.name) to stream bytes "
                         + "\(self.range.lowerBound)..<\(self.range.upperBound) — \(error.localizedDescription)")
                self.end()
                return
            }
            self.read(from: self.range.lowerBound)
        }
    }

    /// The connection closed: read no more, close the file, finish. Safe
    /// from any thread, any number of times, before or after `start()`.
    func cancel() {
        end()
    }

    private var hasEnded: Bool { ended.withLock { $0 } }

    /// `readQueue`: one chunk, then over to the send queue.
    private func read(from offset: Int64) {
        guard !hasEnded, let source else { return }
        guard offset < range.upperBound else { end(); return }
        let count = Int(min(Int64(chunkSize), range.upperBound - offset))
        // A read that throws and a file shorter than its range end the
        // response the same way — the connection closes short of its
        // Content-Length, which is how the client learns — and each
        // leaves one line: a read error on a family drive is news.
        let read: Data
        do {
            read = try source.read(offset, count)
        } catch {
            log("Hallie web: read error in \(name) at offset \(offset) (\(count) bytes asked, range ends at "
                + "\(range.upperBound)) — \(error.localizedDescription); the response was cut short")
            end()
            return
        }
        guard !read.isEmpty else {
            log("Hallie web: \(name) ended at offset \(offset), before the end of the range at "
                + "\(range.upperBound); the response was cut short")
            end()
            return
        }
        // Never more than was asked: a source that over-delivers cannot
        // push the response past its range (and its Content-Length).
        let data = read.prefix(count)
        let next = offset + Int64(data.count)
        sendQueue.async { self.send(data, thenReadFrom: next) }
    }

    /// `sendQueue`: one chunk to the connection; its completion schedules
    /// the next read. A chunk read while the connection was closing is
    /// dropped here.
    private func send(_ data: Data, thenReadFrom next: Int64) {
        guard !hasEnded else { return }
        sink.send(data) { delivered in
            guard delivered else { self.end(); return }
            self.readQueue.async { self.read(from: next) }
        }
    }

    /// Any thread. The first caller wins; the close waits its turn behind a
    /// read in flight (same serial queue), so it is never under one.
    private func end() {
        let first = ended.withLock { ended -> Bool in
            defer { ended = true }
            return !ended
        }
        guard first else { return }
        readQueue.async {
            self.source?.close()
            self.source = nil
        }
        sendQueue.async { self.sink.finish() }
    }
}
