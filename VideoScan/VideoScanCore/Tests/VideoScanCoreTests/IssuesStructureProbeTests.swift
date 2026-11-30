// IssuesStructureProbeTests.swift — the survey driver's own conduct, tested
// on every run (the survey itself is env-gated): a failure of the TOOL is
// never a verdict about the FILE (hard rule 1).
//
// Why: the first full run (6,029 files, 2026-11-30) wrote "Could not be
// read: could not start ffprobe" as a BROKEN issue on 341 ordinary files —
// the driver had turned its own failure to launch a process into evidence
// about the media. A launch failure, a timeout, a killed probe or an answer
// that cannot be parsed is the outcome `failed` with its reason and no
// issue; only an ffprobe that ran and exited non-zero WITH words is
// "could not be read".
//
// These spawn real processes (a missing path, /usr/bin/false, /bin/sh): no
// media, no ffprobe, nothing written.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Issues structure survey — the probe's conduct", .serialized)
struct IssuesStructureProbeTests {
    typealias Driver = IssuesStructureSurveyDriver
    static let missing = "/nonexistent-\(UUID().uuidString)/ffprobe"
    static let entry = Driver.Entry(digest: "d0", path: "/nonexistent/synthetic clip.mov")

    /// How many file descriptors this process holds now.
    static func openDescriptors() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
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
        #expect(Driver.classify(.exited(0), stdout: json, stderr: words) == .facts(try MediaFacts.parse(probeJSON: json)))
        let failures: [(Driver.Ending, Data, Data, String)] = [
            (.timedOut(seconds: 60), json, words, "ffprobe did not answer in 60 s"),
            (.killed(9), json, words, "ffprobe was ended by signal 9"),
            (.exited(0), Data("not json".utf8), words, "ffprobe exited 0 but its answer could not be read"),
            (.exited(0), Data(), Data(), "ffprobe exited 0 but its answer could not be read"),
            (.exited(1), Data(), Data([0xFF, 0xFE, 0xFD]), "ffprobe exited 1 and wrote something that is not text"),
        ]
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

    @Test("real processes: one that exits non-zero with words is a refusal; one that says nothing is not evidence")
    func realProcesses() {
        // /bin/sh given ffprobe's flags refuses them (exit 2, with words); /usr/bin/false exits 1 in silence.
        guard case .refused(let status, let stderr) = Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: "/bin/sh") else {
            Issue.record("/bin/sh did not come back as a refusal")
            return
        }
        #expect(status != 0 && !stderr.isEmpty)
        #expect(Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: "/usr/bin/false") == .refused(exitStatus: 1, stderr: ""))
        let run = Driver.run(for: Self.entry, ffprobe: "/usr/bin/false", now: IssuesProbe.now, retryPauseSeconds: 0)
        #expect(run.outcome == .failed(reason: "ffprobe exited 1 and gave no reason") && run.issues.isEmpty)
    }

    @Test("the summary line counts FAILED on its own, never among broken or clean")
    func summaryCountsFailed() throws {
        let tally = Driver.Tally(handle: FileHandle.nullDevice)
        let runs = [
            Driver.failedRun("could not start ffprobe: synthetic", now: IssuesProbe.now),
            Driver.failedRun("ffprobe did not answer in 60 s", now: IssuesProbe.now),
            IssuesProbe.run(stderr: IssuesShapes.noHeaderStderr), try IssuesProbe.run(IssuesProbe.plain()),
            IssuesProbe.run(stderr: IssuesShapes.otherStderr, avid: true),
        ]
        for run in runs { try tally.record(run, line: Data()) }
        #expect(tally.summary == "ISSUES-SURVEY: 5 files — broken 1, significant 0, minor 0, clean 1, not applicable 1, failed 2")
    }

    @Test("RED 11/30: failed launches leak no file descriptors (each one used to strand two pipes and two reader threads)")
    func failedLaunchesLeakNothing() throws {
        let before = try Self.openDescriptors()
        for _ in 0..<60 { _ = Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: Self.missing) }
        let after = try Self.openDescriptors()
        // A leak is 4 descriptors a launch (240 here); the slack is for other suites running beside this one.
        #expect(after - before < 40, "open descriptors \(before) → \(after)")
    }

    @Test("probes that run leak no file descriptors either")
    func finishedProbesLeakNothing() throws {
        let before = try Self.openDescriptors()
        for _ in 0..<60 { _ = Driver.probe("/nonexistent/synthetic clip.mov", ffprobe: "/usr/bin/false") }
        let after = try Self.openDescriptors()
        #expect(after - before < 40, "open descriptors \(before) → \(after)")
    }
}
