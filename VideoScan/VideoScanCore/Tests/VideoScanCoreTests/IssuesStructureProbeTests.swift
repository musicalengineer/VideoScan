// IssuesStructureProbeTests.swift — the survey driver's own conduct, tested
// on every run (the survey itself is env-gated): a failure of the TOOL is
// never a verdict about the FILE (hard rule 1).
//
// Why: the first full run (6,029 files, 2026-11-30) wrote "Could not be
// read: could not start ffprobe" as a BROKEN issue on 341 ordinary files —
// the driver had turned its own failure to launch a process into evidence
// about the media. A launch failure, a timeout, a killed probe or an answer
// that cannot be parsed is the outcome `failed` with its reason and no
// issue; only an ffprobe that ran, exited non-zero and blamed the file's
// CONTENTS (the app's allowlist, IssuesHeaderReading) is "could not be read".
//
// These spawn real processes (a missing path, /usr/bin/false, /bin/sh): no
// media, no ffprobe, nothing written.
//
// PARALLEL-SAFE (2026-11-30, red on the M4's parallel phase A): nothing here
// counts the process's descriptors — other suites open and close theirs
// meanwhile (312 → 377 there). The descriptor tests hand the probe pipes
// they keep and check that every end the probe was given is closed when it
// returns, with a neighbour holding 64 descriptors throughout; and nothing
// writes to the shared `FileHandle.nullDevice` (NullDeviceSensorTests says
// why).

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Issues structure survey — the probe's conduct", .serialized)
struct IssuesStructureProbeTests {
    typealias Driver = IssuesStructureSurveyDriver
    static let missing = "/nonexistent-\(UUID().uuidString)/ffprobe"
    static let entry = Driver.Entry(digest: "d0", path: "/nonexistent/synthetic clip.mov")

    /// The pipes one probe was given, kept so the test can look at them after.
    final class Handed: @unchecked Sendable {
        private(set) var pipes: [Pipe] = []
        func make() -> (out: Pipe, err: Pipe) {
            let pair = (out: Pipe(), err: Pipe())
            pipes += [pair.out, pair.err]
            return pair
        }
        /// Ends still open. A zero-byte write asks the handle object itself
        /// (no syscall, no descriptor number that a neighbour could have
        /// reused): a closed handle refuses it; an open one accepts it.
        var openEnds: [String] {
            pipes.enumerated().flatMap { index, pipe in
                [("read", pipe.fileHandleForReading), ("write", pipe.fileHandleForWriting)].compactMap { side, handle in
                    (try? handle.write(contentsOf: Data())) == nil ? nil : "pipe \(index) \(side) end"
                }
            }
        }
    }

    @Test("RED 11/30: a probe that cannot be started is FAILED with its reason — never an issue about the file")
    func launchFailureIsFailedNotAnIssue() throws {
        let run = Driver.run(for: Self.entry, ffprobe: Self.missing, now: IssuesProbe.now, retryPauseSeconds: 0)
        guard case .failed(let reason) = run.outcome else {
            Issue.record("outcome is \(run.outcome), issues \(run.issues.map(\.sentence))")
            return
        }
        #expect(reason.hasPrefix("could not start ffprobe"))
        #expect(!reason.contains("/"), "no path in a reason: \(reason)")
        #expect(run.issues.isEmpty && run.worst == nil && run.issueCount == 0)
        let line = String(bytes: try Driver.line(Self.entry, run), encoding: .utf8) ?? ""
        #expect(line.contains(#""outcome":"failed""#) && line.contains(#""issues":[]"#) && line.contains(#""worst":null"#))
    }

    @Test("a tool failure is tried once more; a refusal and an answer are not asked twice")
    func retryOnlyAToolFailure() {
        func attempts(_ results: [Driver.ProbeResult]) -> (count: Int, last: Driver.ProbeResult) {
            var count = 0
            let last = Driver.probeWithRetry(pauseSeconds: 0) {
                count += 1
                return results[min(count, results.count) - 1]
            }
            return (count, last)
        }
        let refusal = Driver.ProbeResult.refused(exitStatus: 1, stderr: "moov atom not found")
        let facts = Driver.ProbeResult.facts(MediaFacts())
        let down = Driver.ProbeResult.toolFailed(reason: "could not start ffprobe: synthetic")
        #expect(attempts([down, facts]) == (2, facts))
        #expect(attempts([down, refusal]) == (2, refusal))
        #expect(attempts([down, down, facts]) == (2, down))
        #expect(attempts([refusal, facts]) == (1, refusal))
        #expect(attempts([facts, down]) == (1, facts))
    }

    @Test("how a process ended decides what it is evidence of: only a non-zero EXIT with text is the file's refusal")
    func classify() throws {
        let json = Data(#"{"streams": [{"codec_type": "audio", "codec_name": "pcm_s16le"}], "format": {"format_name": "wav"}}"#.utf8)
        let words = Data("moov atom not found\n".utf8)
        #expect(Driver.classify(.exited(1), stdout: Data(), stderr: words) == .refused(exitStatus: 1, stderr: "moov atom not found\n"))
        // Words that do not blame the contents are the tool's trouble (the app's allowlist).
        #expect(Driver.classify(.exited(1), stdout: Data(), stderr: Data("[avi @ 0x6000] error reading header (code 1094995529)\n".utf8))
                == .toolFailed(reason: "ffprobe exited 1 and did not blame the file: error reading header (code 1094995529)"))
        #expect(Driver.classify(.exited(0), stdout: json, stderr: words) == .facts(try MediaFacts.parse(probeJSON: json)))
        let failures: [(Driver.Ending, Data, Data, String)] = [
            (.timedOut(seconds: 60), json, words, "ffprobe did not answer in 60 s"),
            (.killed(9), json, words, "ffprobe was ended by signal 9"),
            (.exited(0), Data("not json".utf8), words, "ffprobe exited 0 but its answer could not be read"),
            (.exited(0), Data(), Data(), "ffprobe exited 0 but its answer could not be read"),
            // Bytes that are not text are read as the app's runner reports them (U+FFFD each): words
            // that blame nothing. Until 2026-12-07 this driver had its own answer, "not text".
            (.exited(1), Data(), Data([0xFF, 0xFE, 0xFD]), "ffprobe exited 1 and did not blame the file: \u{FFFD}\u{FFFD}\u{FFFD}"),
        ]
        // The same bytes around words that DO blame the contents are the file's refusal, as in the app.
        #expect(Driver.classify(.exited(1), stdout: Data(), stderr: Data([0xFF]) + words)
                == .refused(exitStatus: 1, stderr: "\u{FFFD}moov atom not found\n"))
        for (ending, stdout, stderr, reason) in failures {
            #expect(Driver.classify(ending, stdout: stdout, stderr: stderr) == .toolFailed(reason: reason))
        }
    }

    @Test("every tool failure becomes the outcome FAILED with no issue; a refusal becomes the file's issue")
    func resultToRun() {
        let failed = Driver.run(for: Self.entry, now: IssuesProbe.now, result: .toolFailed(reason: "ffprobe did not answer in 60 s"))
        #expect(failed.outcome == .failed(reason: "ffprobe did not answer in 60 s") && failed.issues.isEmpty)
        #expect(failed.detector == "structure" && failed.version == StructureDetector.version && failed.policy == "v2")
        let refused = Driver.run(for: Self.entry, now: IssuesProbe.now,
                                 result: .refused(exitStatus: 1, stderr: IssuesShapes.noHeaderStderr))
        #expect(refused.outcome == .looked && refused.issues.map(\.kind) == ["structure.noMovieHeader"])
        let silent = Driver.run(for: Self.entry, now: IssuesProbe.now, result: .refused(exitStatus: 1, stderr: ""))
        #expect(silent.outcome == .failed(reason: "ffprobe exited 1 and gave no reason") && silent.issues.isEmpty)
    }

    @Test("RED 11/30: real processes — words that do not blame the file, or no words, are not evidence")
    func realProcesses() {
        // /bin/sh given ffprobe's flags refuses THEM (exit 2, with words about an option, not the file):
        // the survey used to file that as "Could not be read"; the app's rule never did.
        guard case .toolFailed(let reason) = Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: "/bin/sh") else {
            Issue.record("/bin/sh's complaint about its flags came back as evidence about the file")
            return
        }
        #expect(reason.hasPrefix("ffprobe exited ") && reason.contains("did not blame the file"), "\(reason)")
        // /usr/bin/false exits 1 in silence.
        #expect(Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: "/usr/bin/false")
                == .toolFailed(reason: "ffprobe exited 1 and gave no reason"))
        let run = Driver.run(for: Self.entry, ffprobe: "/usr/bin/false", now: IssuesProbe.now, retryPauseSeconds: 0)
        #expect(run.outcome == .failed(reason: "ffprobe exited 1 and gave no reason") && run.issues.isEmpty)
    }

    @Test("the summary line counts FAILED on its own, never among broken or clean")
    func summaryCountsFailed() throws {
        // Its own handle on /dev/null, never the shared FileHandle.nullDevice (NullDeviceSensorTests).
        let sink = try #require(FileHandle(forWritingAtPath: "/dev/null"))
        defer { try? sink.close() }
        let tally = Driver.Tally(handle: sink)
        let runs = [
            Driver.failedRun("could not start ffprobe: synthetic", now: IssuesProbe.now),
            Driver.failedRun("ffprobe did not answer in 60 s", now: IssuesProbe.now),
            IssuesProbe.run(stderr: IssuesShapes.noHeaderStderr), try IssuesProbe.run(IssuesProbe.plain()),
            IssuesProbe.run(stderr: IssuesShapes.otherStderr, avid: true),
        ]
        for run in runs { try tally.record(run, line: Data()) }
        #expect(tally.summary == "ISSUES-SURVEY: 5 files — broken 1, significant 0, minor 0, clean 1, not applicable 1, failed 2")
    }

    /// Another suite in the same process, opening and holding descriptors
    /// while a measurement runs (what the M4's parallel phase A does).
    final class Neighbour: @unchecked Sendable {
        private var held: [Int32] = []
        private let opened = DispatchSemaphore(value: 0)
        init(holding count: Int) {
            DispatchQueue.global().async { [self] in
                held = (0..<count).map { _ in open("/dev/null", O_RDONLY) }
                opened.signal()
            }
        }
        func waitUntilOpen() { opened.wait() }
        func leave() { for fd in held where fd >= 0 { close(fd) } }
    }

    /// 60 probes with `ffprobe`, a neighbour holding 64 descriptors
    /// throughout; the ends still open afterwards.
    static func openEndsAfterProbes(ffprobe: String) -> (ends: [String], pipes: Int) {
        let neighbour = Neighbour(holding: 64)
        neighbour.waitUntilOpen()
        defer { neighbour.leave() }
        let handed = Handed()
        for _ in 0..<60 { _ = Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: ffprobe, pipes: handed.make) }
        return (handed.openEnds, handed.pipes.count)
    }

    @Test("RED 11/30: failed launches leak no file descriptors (each one used to strand two pipes and two reader threads)")
    func failedLaunchesLeakNothing() {
        let (ends, pipes) = Self.openEndsAfterProbes(ffprobe: Self.missing)
        #expect(pipes == 120, "every probe was handed its two pipes")
        #expect(ends.isEmpty, "left open by a failed launch: \(ends.prefix(8))")
    }

    @Test("probes that run leak no file descriptors either")
    func finishedProbesLeakNothing() {
        let (ends, pipes) = Self.openEndsAfterProbes(ffprobe: "/usr/bin/false")
        #expect(pipes == 120, "every probe was handed its two pipes")
        #expect(ends.isEmpty, "left open by a probe that ran: \(ends.prefix(8))")
    }

    @Test("the open-end check sees an open end, and a closed one, for what they are")
    func openEndCheck() throws {
        let handed = Handed()
        let (out, _) = handed.make()
        #expect(handed.openEnds.count == 4)
        try out.fileHandleForReading.close()
        try out.fileHandleForWriting.close()
        #expect(handed.openEnds == ["pipe 1 read end", "pipe 1 write end"])
    }
}
