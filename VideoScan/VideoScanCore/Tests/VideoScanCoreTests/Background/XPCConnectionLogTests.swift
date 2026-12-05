// XPCConnectionLogTests.swift — GH #428: the helper logged two lines for
// every status poll (accepted, closed), ~2,900 a day. The rule: log a
// change, never a poll — the first accepted connection from a client (a pid
// with its accepted line) and every refusal; nothing for a routine accept or
// a close.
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

    @Test("N status polls from one client add at most one log line")
    func pollsFromOneClientAddOneLine() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        // A day of the app's once-a-minute poll: each is one accepted connection.
        for _ in 0..<1_440 {
            connections.accepted(pid: 4_242, words: "XPC connection from pid 4242 accepted under the code-signing requirement")
        }
        #expect(sink.lines == ["XPC connection from pid 4242 accepted under the code-signing requirement"])
    }

    @Test("each new pid is logged once; a pid seen before stays silent whatever the order")
    func eachPidOnce() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        for pid: Int32 in [10, 11, 10, 12, 11, 10] { connections.accepted(pid: pid, words: "accepted \(pid)") }
        #expect(sink.lines == ["accepted 10", "accepted 11", "accepted 12"])
    }

    // Reviewer's red test (review of 364049353, 12/04), adopted verbatim.
    @Test("#428: a DIFFERENT client that inherits a remembered pid is still announced")
    func aRecycledPidIsANewClient() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        connections.accepted(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan pid 4242")
        // The app quit; the kernel hands 4242 to the helper's CLI (another allowed identifier).
        connections.accepted(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan.Background pid 4242")
        #expect(sink.lines.count == 2, "\(sink.lines)")
        // …and each of the two keeps polling in silence.
        for _ in 0..<10 {
            connections.accepted(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan pid 4242")
            connections.accepted(pid: 4_242, words: "XPC connection accepted from Rick-Breen.VideoScan.Background pid 4242")
        }
        #expect(sink.lines.count == 2, "\(sink.lines)")
    }

    @Test("a refusal is logged every time — from a pid never seen and from one already accepted")
    func refusalsAlwaysLogged() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        connections.accepted(pid: 7, words: "accepted 7")
        for _ in 0..<3 { connections.refused("XPC refused: XPC peer pid 7 is signed by a different certificate — refused") }
        connections.refused("XPC refused: XPC peer pid 8 has no code signing identifier — refused")
        #expect(sink.lines.count == 5)
        #expect(sink.lines.filter { $0.hasPrefix("XPC refused: ") }.count == 4)
        // A refusal is not an acceptance: pid 8's first ACCEPTED connection is still logged.
        connections.accepted(pid: 8, words: "accepted 8")
        #expect(sink.lines.last == "accepted 8")
    }

    @Test("the ad-hoc note rides with the first accept only, before it")
    func noteOnlyWithTheFirstAccept() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        for _ in 0..<5 { connections.accepted(pid: 9, words: "accepted 9", note: "XPC: ad-hoc build") }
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
            connections.accepted(pid: pid, words: "accepted \(pid)")
            if pid % 10_000 == 0 { #expect(connections.trackedClientCount <= XPCConnectionLog.capacity) }
        }
        let took = clock.now - start
        #expect(connections.trackedClientCount <= XPCConnectionLog.capacity)
        expectBudget(took, under: .seconds(5), "100k accepts took \(took)")
        // The newest pid is remembered across the reset that made room for it.
        connections.accepted(pid: 100_000, words: "accepted 100000")
        #expect(sink.lines.filter { $0 == "accepted 100000" }.count == 1)
    }

    @Test("isolation: 64 threads accepting the same pid at once write exactly one line")
    func oneLineUnderContention() {
        let sink = InMemoryBackgroundLog()
        let connections = XPCConnectionLog(log: sink)
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            for _ in 0..<200 { connections.accepted(pid: 55, words: "accepted 55") }
        }
        #expect(sink.lines == ["accepted 55"])
    }
}
