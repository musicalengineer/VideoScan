// XPCConnectionLogTests.swift — GH #428: the helper logged two lines for
// every status poll (accepted, closed), ~2,900 a day. The rule: log a
// change, never a poll — the first connection opened by a client (a pid
// with its line), every refusal, and every connection that ends without
// having served a request (Codex 12/04); nothing for a later open or for the
// close of a connection that served one.
//
// Dimensions: LOGIC (first per pid, refusals, the ad-hoc note) · SCALE (100k
// pids: the client set stays bounded, inside a time budget) · ISOLATION (many
// threads, one pid: one line) · MEDIA N/A. The SENSOR is in the app target
// (BackgroundServiceSensorTests.aConnectionIsNotALogLine): XPCServer.swift
// writes no connection line of its own.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("XPCConnectionLog — a connection is not a log line (GH #428)")
struct XPCConnectionLogTests {

    @Test("N status polls from one client add at most one log line — each opened, served and closed")
    func pollsFromOneClientAddOneLine() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        let words = "XPC connection opened from Rick-Breen.VideoScan pid 4242, pending the code-signing requirement"
        // A day of the app's once-a-minute poll: each is its own connection that serves one request.
        for _ in 0..<1_440 {
            let poll = connections.opened(pid: 4_242, words: words,
                                          unservedBecause: "refused by the code-signing requirement, or the client quit")
            connections.served(poll)
            connections.ended(poll)
        }
        #expect(sink.lines == [words])
    }

    // Codex 12/04, P1: under the code-signing requirement a rejected peer never reaches a
    // refusal — its connection just ends. Every such end leaves a line, never deduplicated.
    @Test("two never-served connections from one pid leave two 'ended before any request was served' lines")
    func everyUnservedEndIsALine() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        let why = "refused by the code-signing requirement, or the client quit"
        for _ in 0..<2 {
            let attempt = connections.opened(pid: 666, words: "XPC connection opened from com.example.other pid 666, pending the code-signing requirement",
                                             unservedBecause: why)
            connections.ended(attempt)
        }
        let ended = "XPC connection from pid 666 ended before any request was served (\(why))"
        #expect(sink.lines.filter { $0 == ended }.count == 2, "\(sink.lines)")
        #expect(sink.lines.count == 3, "one opened line (deduplicated) and two ended lines: \(sink.lines)")
        #expect(!sink.lines.contains { $0.contains("accepted") }, "nothing was accepted: \(sink.lines)")
        // A hundred more attempts: a hundred more lines.
        for _ in 0..<100 { connections.ended(connections.opened(pid: 666, words: "opened 666", unservedBecause: why)) }
        #expect(sink.lines.filter { $0 == ended }.count == 102)
    }

    @Test("a served connection's close leaves no line; both handlers firing on an unserved one leave exactly one")
    func aServedCloseIsSilentAndAnUnservedEndIsReportedOnce() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        let served = connections.opened(pid: 5, words: "opened 5")
        connections.served(served)
        connections.ended(served)      // invalidation
        connections.ended(served)      // interruption
        #expect(sink.lines == ["opened 5"])
        let unserved = connections.opened(pid: 6, words: "opened 6")
        connections.ended(unserved)    // interruption
        connections.ended(unserved)    // then invalidation
        #expect(sink.lines == ["opened 5", "opened 6", "XPC connection from pid 6 ended before any request was served (the client quit)"])
        // "Served" belongs to the connection, not the pid: pid 5's NEXT connection, unserved, is reported.
        connections.ended(connections.opened(pid: 5, words: "opened 5"))
        #expect(sink.lines.last == "XPC connection from pid 5 ended before any request was served (the client quit)")
    }

    // Codex 12/04, P2: with no identity to tell clients apart, the pid alone is not one.
    @Test("a connection whose identifier could not be read is announced every time — a recycled pid is a new client")
    func withoutAnIdentityEveryOpenIsAnnounced() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        for _ in 0..<3 { connections.opened(pid: 4_242, words: "XPC connection opened from ? pid 4242", identityKnown: false) }
        #expect(sink.lines.count == 3)
        #expect(connections.trackedClientCount == 0, "nothing is remembered for an unknown client")
    }

    @Test("isolation: 64 threads reporting the end of one unserved connection write exactly one line")
    func endedOnceUnderContention() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        let attempt = connections.opened(pid: 77, words: "opened 77")
        DispatchQueue.concurrentPerform(iterations: 64) { _ in connections.ended(attempt) }
        #expect(sink.lines.filter { $0.contains("ended before any request") }.count == 1)
    }

    @Test("each new pid is logged once; a pid seen before stays silent whatever the order")
    func eachPidOnce() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        for pid: Int32 in [10, 11, 10, 12, 11, 10] { connections.opened(pid: pid, words: "accepted \(pid)") }
        #expect(sink.lines == ["accepted 10", "accepted 11", "accepted 12"])
    }

    // Reviewer's red test (review of 364049353, 12/04), adopted verbatim.
    @Test("#428: a DIFFERENT client that inherits a remembered pid is still announced")
    func aRecycledPidIsANewClient() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        connections.opened(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan pid 4242")
        // The app quit; the kernel hands 4242 to the helper's CLI (another allowed identifier).
        connections.opened(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan.Background pid 4242")
        #expect(sink.lines.count == 2, "\(sink.lines)")
        // …and each of the two keeps polling in silence.
        for _ in 0..<10 {
            connections.opened(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan pid 4242")
            connections.opened(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan.Background pid 4242")
        }
        #expect(sink.lines.count == 2, "\(sink.lines)")
    }

    @Test("a refusal is logged every time — from a pid never seen and from one already accepted")
    func refusalsAlwaysLogged() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        connections.opened(pid: 7, words: "accepted 7")
        for _ in 0..<3 { connections.refused("XPC refused: XPC peer pid 7 is signed by a different certificate — refused") }
        connections.refused("XPC refused: XPC peer pid 8 has no code signing identifier — refused")
        #expect(sink.lines.count == 5)
        #expect(sink.lines.filter { $0.hasPrefix("XPC refused: ") }.count == 4)
        // A refusal is not an acceptance: pid 8's first ACCEPTED connection is still logged.
        connections.opened(pid: 8, words: "accepted 8")
        #expect(sink.lines.last == "accepted 8")
    }

    @Test("the ad-hoc note rides with the first accept only, before it")
    func noteOnlyWithTheFirstAccept() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        for _ in 0..<5 { connections.opened(pid: 9, words: "accepted 9", note: "XPC: ad-hoc build") }
        #expect(sink.lines == ["XPC: ad-hoc build", "accepted 9"])
    }

    @Test("scale: 100,000 different pids keep the pid set bounded and finish inside the budget",
          .timeLimit(.minutes(1)), .tags(.quietMachine))
    func boundedAtScale() {
        // A small sink: this test is about the pid set, not about holding 100k lines.
        let sink = InMemoryBackgroundLog(capacity: 16)
        let connections = XPCConnectionLog(log: sink)
        let clock = ContinuousClock()
        let start = clock.now
        for pid in Int32(1)...100_000 {
            connections.opened(pid: pid, words: "accepted \(pid)")
            if pid % 10_000 == 0 { #expect(connections.trackedClientCount <= XPCConnectionLog.capacity) }
        }
        let took = clock.now - start
        #expect(connections.trackedClientCount <= XPCConnectionLog.capacity)
        expectBudget(took, under: .seconds(5), "100k accepts took \(took)")
        // The newest pid is remembered across the reset that made room for it.
        connections.opened(pid: 100_000, words: "accepted 100000")
        #expect(sink.lines.filter { $0 == "accepted 100000" }.count == 1)
    }

    @Test("isolation: 64 threads accepting the same pid at once write exactly one line")
    func oneLineUnderContention() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            for _ in 0..<200 { connections.opened(pid: 55, words: "accepted 55") }
        }
        #expect(sink.lines == ["accepted 55"])
    }
}
