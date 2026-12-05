// HallieWebStreamTests.swift
// GH #380: a ranged media stream used to read each 1 MiB chunk
// synchronously on the web server's one serial queue, so every other
// request waited behind each read of any stream. The file is now read on
// the stream's own utility queue and the server queue only sends.
//
// Two layers, no real timing in either:
// - loopback, through the real listener, with the reader seam
//   (`HallieStreamSource`): a read that does not return must not delay a
//   second request; a multi-chunk file arrives byte for byte.
// - `HallieFileStream` alone, with a counting source and a recording sink:
//   order, one chunk in flight, and what a closed connection does to the
//   reads and to the file handle.
// Synthetic bytes only.

import Foundation
import Testing
@testable import VideoScan

/// A reader the test controls. Serves `bytes`; counts reads and closes;
/// can hold one read (by ordinal) until released; can fail one read.
/// (C++: a mutex-guarded fake behind the reader's two function pointers.)
final class HallieStreamSourceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: Data
    private var readOffsets: [Int64] = []
    private var closes = 0
    private var readsAfterClose = 0
    /// Which read (0-based) waits for `release()`; nil = none.
    private let heldRead: Int?
    private let failingRead: Int?
    /// Extra bytes every read hands back beyond what was asked.
    private let overDeliver: Int
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    /// Called (off the lock) for every read and close, to record order.
    private let note: @Sendable (String) -> Void

    struct ReadFailed: LocalizedError {
        var errorDescription: String? { "the disk said no" }
    }

    init(bytes: Data, holdingRead: Int? = nil, failingRead: Int? = nil, overDeliver: Int = 0,
         note: @escaping @Sendable (String) -> Void = { _ in }) {
        self.bytes = bytes
        self.overDeliver = overDeliver
        self.heldRead = holdingRead
        self.failingRead = failingRead
        self.note = note
    }

    var source: HallieStreamSource {
        HallieStreamSource(
            read: { [self] offset, count in try read(offset: offset, count: count) },
            close: { [self] in
                lock.withLock { closes += 1 }
                note("close")
            })
    }

    private func read(offset: Int64, count: Int) throws -> Data {
        let ordinal = lock.withLock { () -> Int in
            if closes > 0 { readsAfterClose += 1 }
            readOffsets.append(offset)
            return readOffsets.count - 1
        }
        note("read \(offset)")
        if ordinal == heldRead {
            entered.signal()
            released.wait()
        }
        if ordinal == failingRead { throw ReadFailed() }
        let start = min(Int(offset), bytes.count)
        let end = min(start + count + overDeliver, bytes.count)
        return bytes.subdata(in: start..<end)
    }

    /// True once the held read has begun (false on timeout).
    func heldReadBegan(within seconds: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [entered] in
                continuation.resume(returning: entered.wait(timeout: .now() + seconds) == .success)
            }
        }
    }

    /// Let the held read return. Safe to call more than once.
    func release() { released.signal() }

    var offsetsRead: [Int64] { lock.withLock { readOffsets } }
    var closeCount: Int { lock.withLock { closes } }
    var readsStartedAfterClose: Int { lock.withLock { readsAfterClose } }
}

/// Deterministic bytes: no two 1 MiB chunks alike, no chunk periodic.
private func patternedBytes(_ count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { raw in
        var state: UInt32 = 0x2545_F491
        for i in 0..<count {
            state = state &* 1_664_525 &+ 1_013_904_223
            raw[i] = UInt8(truncatingIfNeeded: state >> 24)
        }
    }
    return data
}

@Suite("Hallie web stream — the server queue never reads the file (#380)")
struct HallieWebStreamLoopbackTests {

    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }

    /// The issue's pin: while one response's read is stuck in the reader
    /// (the second chunk of a 3 MiB stream), a second request is received
    /// and answered. Before the fix the stuck read held the server's only
    /// queue, the second request was never received, and this timed out.
    @MainActor
    @Test func aStuckReadOfOneResponseDoesNotDelayASecondRequest() async throws {
        let bytes = patternedBytes(3 << 20)
        let probe = HallieStreamSourceProbe(bytes: bytes, holdingRead: 1)
        defer { probe.release() }                      // never leave the reader's thread parked
        let server = HallieWebServer(openSource: { _ in probe.source }) { request, _ in
            if request.path == "/api/ping" { return .json(["ok": true]) }
            return HallieHTTPResponse(status: 200, reason: "OK",
                                      headers: [("Content-Type", "application/octet-stream")],
                                      body: .file(URL(fileURLWithPath: "/dev/null"),
                                                  range: 0..<Int64(bytes.count), totalLength: Int64(bytes.count)))
        }
        try server.start(port: 0)
        defer { server.stop() }
        let session = Self.session()
        let mediaURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/media"))
        let pingURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/api/ping"))
        let media = Task { try await session.data(from: mediaURL) }
        try #require(await probe.heldReadBegan(within: 10), "the stream never reached its second chunk")

        // The stream is in flight and its reader is stuck. Ask again.
        let ping: (Data, URLResponse)
        do {
            ping = try await session.data(from: pingURL)
        } catch {
            probe.release()
            _ = try? await media.value
            Issue.record("a second request was not answered while a stream's read was stuck: \(error.localizedDescription)")
            return
        }
        #expect((ping.1 as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: ping.0, encoding: .utf8) == "{\"ok\":true}")
        #expect(probe.offsetsRead == [0, 1 << 20], "the stream is still waiting on its second chunk")

        // Released, the stream finishes whole and closes its file once.
        probe.release()
        let (data, response) = try await media.value
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == bytes)
        #expect(probe.offsetsRead == [0, 1 << 20, 2 << 20])
        #expect(probe.readsStartedAfterClose == 0)
    }

    /// Through the real listener and the real reader: a file that is not
    /// there leaves one line in the server's log sink naming the file and
    /// the open's own error, and the connection is closed.
    @MainActor
    @Test func aFileThatWillNotOpenLeavesALineInTheServersLog() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_HallieWebStream-missing-\(UUID().uuidString).mov")
        let lines = HallieStreamEvents()
        let server = HallieWebServer(log: { lines.note($0) }) { _, _ in
            HallieHTTPResponse(status: 200, reason: "OK", headers: [("Content-Type", "application/octet-stream")],
                               body: .file(missing, range: 0..<1_000, totalLength: 1_000))
        }
        try server.start(port: 0)
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/media"))
        // 1,000 bytes were promised and none sent: the client sees a failure.
        await #expect(throws: (any Error).self) { _ = try await Self.session().data(from: url) }
        #expect(lines.all.count == 1)
        let line = lines.all.first ?? ""
        #expect(line.hasPrefix("Hallie web: could not open \(missing.path) to stream bytes 0..<1000 — "), Comment(rawValue: line))
        #expect(line.count > "Hallie web: could not open \(missing.path) to stream bytes 0..<1000 — ".count, "the error is named")
    }

    /// A real file of three chunks and a ragged tail arrives byte for
    /// byte, whole and as an unaligned range that crosses two boundaries.
    @MainActor
    @Test func aMultiChunkFileArrivesByteForByte() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_HallieWebStream-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = patternedBytes((3 << 20) + 12_345)
        let file = directory.appendingPathComponent("tone.bin")
        try bytes.write(to: file)
        let total = Int64(bytes.count)
        let server = HallieWebServer { request, _ in
            let range = HallieWebRange.parse(request.headers["range"], length: total)
            return HallieHTTPResponse(status: range == nil ? 200 : 206, reason: range == nil ? "OK" : "Partial Content",
                                      headers: [("Content-Type", "application/octet-stream")],
                                      body: .file(file, range: range ?? 0..<total, totalLength: total))
        }
        try server.start(port: 0)
        defer { server.stop() }
        let session = Self.session()
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/media"))

        let (whole, wholeResponse) = try await session.data(from: url)
        #expect((wholeResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(whole.count == bytes.count)
        #expect(whole == bytes)

        let start = (1 << 20) - 7, end = (3 << 20) + 99          // inclusive end, as the header says
        var ranged = URLRequest(url: url)
        ranged.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let (part, partResponse) = try await session.data(for: ranged)
        #expect((partResponse as? HTTPURLResponse)?.statusCode == 206)
        #expect(part == bytes.subdata(in: start..<(end + 1)))
    }
}

/// What the stream did, in order, across both queues.
final class HallieStreamEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func note(_ event: String) { lock.withLock { stored.append(event) } }
    var all: [String] { lock.withLock { stored } }
    var count: Int { lock.withLock { stored.count } }
}

/// A connection the test controls: records each chunk; either takes it at
/// once or keeps the completion until the test answers it.
private final class StreamSinkProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var pending: [@Sendable (Bool) -> Void] = []
    private var finishes = 0
    private var mostPending = 0
    private let holdSends: Bool
    private let events: HallieStreamEvents

    init(holdSends: Bool, events: HallieStreamEvents) {
        self.holdSends = holdSends
        self.events = events
    }

    var sink: HallieFileStream.Sink {
        HallieFileStream.Sink(
            send: { [self] data, done in
                events.note("send \(data.count)")
                let answerNow = lock.withLock { () -> Bool in
                    chunks.append(data)
                    if holdSends {
                        pending.append(done)
                        mostPending = max(mostPending, pending.count)
                    }
                    return !holdSends
                }
                if answerNow { done(true) }
            },
            finish: { [self] in
                lock.withLock { finishes += 1 }
                events.note("finish")
            })
    }

    /// Answer the oldest held send. False when none is held.
    @discardableResult
    func answer(delivered: Bool) -> Bool {
        let done = lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
        done?(delivered)
        return done != nil
    }

    var received: Data { lock.withLock { chunks.reduce(Data(), +) } }
    var chunkSizes: [Int] { lock.withLock { chunks.map(\.count) } }
    var finishCount: Int { lock.withLock { finishes } }
    var heldSends: Int { lock.withLock { pending.count } }
    var mostSendsInFlight: Int { lock.withLock { mostPending } }
}

/// `HallieFileStream` with a counting source and a recording sink. Every
/// wait is a queue drain (`settle`), never a sleep.
@Suite("HallieFileStream — order, one chunk in flight, and a closed connection (#380)")
struct HallieFileStreamTests {

    private struct Rig {
        let stream: HallieFileStream
        let source: HallieStreamSourceProbe
        let sink: StreamSinkProbe
        let events: HallieStreamEvents
        let readQueue: DispatchQueue
        let sendQueue: DispatchQueue

        /// Run both queues dry: a full pass over both in which nothing
        /// happened means nothing is queued. A HELD read parks the read
        /// queue, so do not call this while one is held.
        var logLines: [String] { events.all.filter { $0.hasPrefix("LOG ") }.map { String($0.dropFirst(4)) } }

        func settle() {
            var before = -1
            while before != events.count {
                before = events.count
                for _ in 0..<2 {
                    readQueue.sync {}
                    sendQueue.sync {}
                }
            }
        }
    }

    private struct OpenFailed: LocalizedError {
        var errorDescription: String? { "no such drive" }
    }

    private static func rig(bytes: Data, range: Range<Int64>, chunkSize: Int, holdSends: Bool,
                            holdingRead: Int? = nil, failingRead: Int? = nil, overDeliver: Int = 0,
                            opens: Bool = true) -> Rig {
        let events = HallieStreamEvents()
        let source = HallieStreamSourceProbe(bytes: bytes, holdingRead: holdingRead, failingRead: failingRead,
                                             overDeliver: overDeliver, note: { events.note($0) })
        let sink = StreamSinkProbe(holdSends: holdSends, events: events)
        let readQueue = DispatchQueue(label: "HallieFileStreamTests.read")
        let sendQueue = DispatchQueue(label: "HallieFileStreamTests.send")
        let stream = HallieFileStream(
            name: "/Volumes/Tapes/cape.mov",
            open: {
                events.note("open")
                guard opens else { throw OpenFailed() }
                return source.source
            },
            range: range, chunkSize: chunkSize, readQueue: readQueue, sendQueue: sendQueue,
            log: { events.note("LOG " + $0) }, sink: sink.sink)
        return Rig(stream: stream, source: source, sink: sink, events: events, readQueue: readQueue, sendQueue: sendQueue)
    }

    private static let bytes = Data((0..<40).map { UInt8($0) })

    /// The whole range, in order: each read follows the delivery of the
    /// chunk before it, the tail chunk is short, the file is closed once
    /// and the connection finished once.
    @Test func aRangeIsReadAndSentChunkByChunkInOrder() {
        let rig = Self.rig(bytes: Self.bytes, range: 3..<25, chunkSize: 8, holdSends: false)
        rig.stream.start()
        rig.settle()
        #expect(rig.sink.received == Self.bytes.subdata(in: 3..<25))
        #expect(rig.sink.chunkSizes == [8, 8, 6])
        #expect(rig.source.offsetsRead == [3, 11, 19])
        #expect(rig.events.all.prefix(7) == ["open", "read 3", "send 8", "read 11", "send 8", "read 19", "send 6"])
        #expect(Set(rig.events.all.suffix(2)) == ["close", "finish"])
        #expect(rig.events.all.count == 9)
        #expect(rig.logLines.isEmpty, "a clean stream says nothing")
        #expect(rig.source.closeCount == 1)
        #expect(rig.sink.finishCount == 1)
    }

    /// A source that hands back more than it was asked for cannot push the
    /// response past its range: each chunk is cut to the bytes asked, so
    /// what is sent is exactly the range (and its Content-Length).
    @Test func aSourceThatOverDeliversCannotOverrunTheRange() {
        let rig = Self.rig(bytes: Self.bytes, range: 3..<25, chunkSize: 8, holdSends: false, overDeliver: 5)
        rig.stream.start()
        rig.settle()
        #expect(rig.sink.chunkSizes == [8, 8, 6])
        #expect(rig.sink.received == Self.bytes.subdata(in: 3..<25))
        #expect(rig.source.offsetsRead == [3, 11, 19])
        #expect(rig.logLines.isEmpty)
    }

    /// No unbounded buffering: while the connection has not taken a chunk,
    /// the next one is not read. One chunk exists at a time.
    @Test func theNextChunkIsNotReadUntilTheConnectionTookTheLast() {
        let rig = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: true)
        rig.stream.start()
        for delivered in 1...5 {
            rig.settle()
            #expect(rig.source.offsetsRead.count == delivered, "read ahead of the connection")
            #expect(rig.sink.heldSends == 1)
            #expect(rig.source.closeCount == 0)
            rig.sink.answer(delivered: true)
        }
        rig.settle()
        #expect(rig.sink.mostSendsInFlight == 1)
        #expect(rig.sink.received == Self.bytes)
        #expect(rig.source.offsetsRead == [0, 8, 16, 24, 32])
        #expect(rig.source.closeCount == 1)
        #expect(rig.sink.finishCount == 1)
    }

    /// The connection closes mid-file, with a chunk in its hands: nothing
    /// more is read — not even when that chunk's completion then reports
    /// success — and the file is closed exactly once.
    @Test func aConnectionClosedMidFileReadsNoMoreAndClosesTheFileOnce() {
        let rig = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: true)
        rig.stream.start()
        rig.settle()
        rig.sink.answer(delivered: true)
        rig.settle()
        #expect(rig.source.offsetsRead == [0, 8])

        rig.stream.cancel()                                  // the connection closed
        rig.settle()
        #expect(rig.source.closeCount == 1)
        #expect(rig.sink.finishCount == 1)

        rig.sink.answer(delivered: true)                     // the late completion of the chunk in flight
        rig.stream.cancel()                                  // and a second close notice
        rig.settle()
        #expect(rig.source.offsetsRead == [0, 8], "a read began after the connection closed")
        #expect(rig.source.readsStartedAfterClose == 0)
        #expect(rig.source.closeCount == 1)
        #expect(rig.sink.finishCount == 1)
        #expect(rig.sink.received == Self.bytes.subdata(in: 0..<16))
    }

    /// The connection fails a send (the peer went away): the same ending.
    @Test func aFailedSendReadsNoMoreAndClosesTheFileOnce() {
        let rig = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: true)
        rig.stream.start()
        rig.settle()
        rig.sink.answer(delivered: false)
        rig.settle()
        #expect(rig.source.offsetsRead == [0])
        #expect(rig.source.readsStartedAfterClose == 0)
        #expect(rig.source.closeCount == 1)
        #expect(rig.sink.finishCount == 1)
    }

    /// The connection closes while a read is still inside the reader. The
    /// file is NOT closed under that read; once it returns, its bytes are
    /// dropped (never sent), nothing more is read, and the file closes once.
    @Test func aCloseDuringAReadWaitsForItThenDropsItsBytes() async throws {
        let rig = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: false, holdingRead: 1)
        defer { rig.source.release() }
        rig.stream.start()
        try #require(await rig.source.heldReadBegan(within: 10))
        rig.stream.cancel()
        rig.sendQueue.sync {}
        #expect(rig.sink.finishCount == 1, "the connection is let go at once")
        #expect(rig.source.closeCount == 0, "the file was closed under a read in flight")

        rig.source.release()
        rig.settle()
        #expect(rig.source.offsetsRead == [0, 8])
        #expect(rig.sink.chunkSizes == [8], "the chunk read after the close was sent")
        #expect(rig.source.readsStartedAfterClose == 0)
        #expect(rig.source.closeCount == 1)
        #expect(rig.sink.finishCount == 1)
    }

    /// A read that throws, a file shorter than its range, a file that will
    /// not open, and a close before the first read: each ends the response
    /// once, and closes the file once if it was opened.
    @Test func everyOtherEndingFinishesOnceAndClosesWhatItOpened() {
        let failing = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: false, failingRead: 2)
        failing.stream.start()
        failing.settle()
        #expect(failing.sink.chunkSizes == [8, 8])
        #expect(failing.source.offsetsRead == [0, 8, 16])
        #expect(failing.logLines == [
            "Hallie web: read error in /Volumes/Tapes/cape.mov at offset 16 (8 bytes asked, range ends at 40) — "
                + "the disk said no; the response was cut short",
        ], "a read error must leave one line: which file, which offset, the error")
        #expect(failing.source.closeCount == 1)
        #expect(failing.sink.finishCount == 1)

        let short = Self.rig(bytes: Self.bytes, range: 32..<64, chunkSize: 8, holdSends: false)
        short.stream.start()
        short.settle()
        #expect(short.sink.received == Self.bytes.subdata(in: 32..<40))
        #expect(short.source.offsetsRead == [32, 40])
        #expect(short.logLines == [
            "Hallie web: /Volumes/Tapes/cape.mov ended at offset 40, before the end of the range at 64; "
                + "the response was cut short",
        ])
        #expect(short.source.closeCount == 1)
        #expect(short.sink.finishCount == 1)

        let unopened = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: false, opens: false)
        unopened.stream.start()
        unopened.settle()
        #expect(unopened.events.all == [
            "open",
            "LOG Hallie web: could not open /Volumes/Tapes/cape.mov to stream bytes 0..<40 — no such drive",
            "finish",
        ], "a file that will not open must leave one line: which file, the error")
        #expect(unopened.source.closeCount == 0)

        let early = Self.rig(bytes: Self.bytes, range: 0..<40, chunkSize: 8, holdSends: false)
        early.stream.cancel()
        early.stream.start()
        early.settle()
        #expect(early.events.all == ["finish"], "a stream cancelled before it started opened or read the file")
    }
}
