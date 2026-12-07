// IssuesStructureSurveyDriver.swift — a read-only survey of real files with
// the Issues `structure` detector (docs/design/issues.md §5). NOT a test of
// anything: it is how the rules are checked against the corpus before Rick
// declares a version "checked" (§7).
//
// DISABLED unless VS_ISSUES_SURVEY_LIST is set. Reads lines
// `<volume>\t<digest>\t<path>` (the sound survey's list format); for each
// path that exists and is not on the archive volume it runs ONE ffprobe
// header pass (MediaFacts.probeEntries, 60 s limit, stdin closed), stats the
// resource fork, runs the detector and appends one JSON line to
// VS_ISSUES_SURVEY_OUT. Four files at a time.
//
// A TOOL FAILURE IS NOT A VERDICT (hard rule 1): a probe that could not be
// started, timed out, was killed, answered something unreadable or exited
// non-zero without blaming the file's contents is tried once more and then
// recorded as outcome `failed` with its reason — no issue. What a finished
// probe is evidence of is the APP's rule, `IssuesHeaderReading.read`
// (2026-11-30: this driver used to call any non-zero exit with words the
// file's refusal). IssuesStructureProbeTests and IssuesHeaderReadingTests
// hold this on every run.
//
// STRICTLY READ-ONLY on media: a file is touched only by ffprobe and stat.
// Memory: one ffprobe's JSON at a time per worker (tens of KB); results go
// to the output file as they finish, nothing is kept but five counters.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Issues structure survey (env-gated)")
struct IssuesStructureSurveyDriver {
    static let listVariable = "VS_ISSUES_SURVEY_LIST"
    static let outVariable = "VS_ISSUES_SURVEY_OUT"
    static let archivePrefix = "/Volumes/FamilyArchive/"
    static let width = 4
    static let probeLimitSeconds = 60.0

    struct Entry: Sendable { let digest: String; let path: String }

    /// `<volume>\t<digest>\t<path>`; anything else (a header, a blank) is skipped.
    static func entries(inList text: String) -> [Entry] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[2].hasPrefix("/") else { return nil }
            return Entry(digest: String(parts[1]), path: String(parts[2]))
        }
    }

    static func ffprobePath(environment: [String: String]) -> String? {
        let candidates = ["/opt/homebrew/bin/ffprobe", environment["VS_FFPROBE_PATH"] ?? ""]
        return candidates.first { !$0.isEmpty && FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// stat(2) size; nil when there is nothing there.
    static func statSize(_ path: String) -> Int64? {
        var info = stat()
        return stat(path, &info) == 0 ? Int64(info.st_size) : nil
    }

    static func isAvidMediaHalf(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        return url.pathExtension.lowercased() == "mxf" && url.pathComponents.dropLast().contains("Avid MediaFiles")
    }

    /// What one probe came to — the app's own type. Only `refused` is
    /// evidence about the FILE; `toolFailed` is about the tool (it did not
    /// start, did not finish, was killed, answered something unreadable, or
    /// did not blame the file's contents) and never becomes an issue.
    typealias ProbeResult = IssuesHeader

    /// How a finished (or unfinished) process is read. Pure. A process
    /// that ran to its exit is read by the app's one rule
    /// (`IssuesHeaderReading.read`); the endings only this driver meets —
    /// its own deadline, a signal — are its own. Its bytes become text the
    /// way the app's runner makes text of them (`text`), so a complaint with
    /// one byte that is not UTF-8 is read by the same rule in both (GH #547
    /// review, 2026-12-07: this driver used to call it "not text", the
    /// tool's trouble, while the app read the words around the byte).
    enum Ending: Equatable { case exited(Int32), killed(Int32), timedOut(seconds: Double) }

    static func classify(_ ending: Ending, stdout: Data, stderr: Data) -> ProbeResult {
        switch ending {
        case .timedOut(let seconds):
            return .toolFailed(reason: "ffprobe did not answer in \(Int(seconds)) s")
        case .killed(let signal):
            return .toolFailed(reason: "ffprobe was ended by signal \(signal)")
        case .exited(0):
            return IssuesHeaderReading.read(exitStatus: 0, stdout: text(stdout).text, stderr: "", stderrWasLossy: false)
        case .exited(let status):
            let words = text(stderr)
            return IssuesHeaderReading.read(exitStatus: status, stdout: nil, stderr: words.text,
                                            stderrWasLossy: words.lossy)
        }
    }

    /// A pipe's bytes as the app's runner reports them in `Result.stdout` /
    /// `.stderr` (and `…WasLossy`): its own collector, uncapped — valid text
    /// as it is, a byte that is not UTF-8 as U+FFFD in place. Not a second decoder.
    static func text(_ bytes: Data) -> (text: String, lossy: Bool) {
        let collector = ProcessRunner.DataCollector()
        collector.append(bytes)
        return collector.decoded
    }

    /// One ffprobe header pass. Both pipes are drained on their own threads
    /// (a full pipe would stall ffprobe); past the limit the process is ended.
    ///
    /// Every descriptor is closed here, on every path. Left to deallocation,
    /// each probe kept two (measured: 60 probes, 120 descriptors), and a
    /// launch that failed stranded both pipes and both reader threads — the
    /// full run hit the 10,240-descriptor limit at file 5,109 and every
    /// launch after that failed (2026-11-30). `pipes` is the tests' seam:
    /// they hand in pipes they keep and check every end is closed after.
    static func probe(_ path: String, ffprobe: String, limitSeconds: Double = probeLimitSeconds,
                      pipes: () -> (out: Pipe, err: Pipe) = { (Pipe(), Pipe()) }) -> ProbeResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-hide_banner", "-v", "error", "-show_entries", MediaFacts.probeEntries, "-of", "json", path]
        process.standardInput = FileHandle.nullDevice
        let (out, err) = pipes()
        process.standardOutput = out
        process.standardError = err
        defer { for pipe in [out, err] { try? pipe.fileHandleForReading.close() } }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            for pipe in [out, err] { try? pipe.fileHandleForWriting.close() }
            return .toolFailed(reason: "could not start ffprobe: \(launchWords(error))")
        }
        // The child holds its own copies; ours must go, or the readers never see the end.
        for pipe in [out, err] { try? pipe.fileHandleForWriting.close() }
        let collected = Collected()
        let readers = DispatchGroup()
        for (pipe, isOut) in [(out, true), (err, false)] {
            DispatchQueue.global().async(group: readers) {
                collected.set(pipe.fileHandleForReading.readDataToEndOfFile(), isOut: isOut)
            }
        }
        let finished = done.wait(timeout: .now() + limitSeconds) == .success
        if !finished { process.terminate() }
        readers.wait()
        process.waitUntilExit()
        let (stdout, stderr) = collected.take()
        return classify(ending(of: process, finished: finished, limitSeconds: limitSeconds), stdout: stdout, stderr: stderr)
    }

    static func ending(of process: Process, finished: Bool, limitSeconds: Double) -> Ending {
        if !finished { return .timedOut(seconds: limitSeconds) }
        return process.terminationReason == .exit ? .exited(process.terminationStatus) : .killed(process.terminationStatus)
    }

    /// The system's reason for a failed launch, in words and without a path
    /// ("The file “ffprobe” doesn’t exist." names only the last component;
    /// anything that still holds a slash is reduced to its error code).
    static func launchWords(_ error: any Error) -> String {
        let nsError = error as NSError
        let words = nsError.localizedDescription
        return words.contains("/") ? "\(nsError.domain) error \(nsError.code)" : words
    }

    /// (For Rick: a mutex-guarded pair of buffers; `@unchecked Sendable` ≈
    /// "I hold the lock myself, compiler, trust me".)
    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data(), err = Data()
        func set(_ data: Data, isOut: Bool) { lock.withLock { if isOut { out = data } else { err = data } } }
        func take() -> (Data, Data) { lock.withLock { (out, err) } }
    }

    /// A tool failure is tried once more after a pause (a full process
    /// table or descriptor table is over in a moment); a refusal is the
    /// file's answer and is not asked twice.
    static func probeWithRetry(pauseSeconds: Double, _ probe: () -> ProbeResult) -> ProbeResult {
        let first = probe()
        guard case .toolFailed = first else { return first }
        if pauseSeconds > 0 { Thread.sleep(forTimeInterval: pauseSeconds) }
        return probe()
    }

    static func failedRun(_ reason: String, now: Date) -> DetectorRun {
        DetectorRun(detector: StructureDetector.name, version: StructureDetector.version,
                    policy: StructurePolicy.default.identity, outcome: .failed(reason: reason), analyzedAt: now)
    }

    static func run(for entry: Entry, ffprobe: String, now: Date, retryPauseSeconds: Double = 1) -> DetectorRun {
        run(for: entry, now: now, result: probeWithRetry(pauseSeconds: retryPauseSeconds) {
            probe(entry.path, ffprobe: ffprobe)
        })
    }

    /// One probe's result → the line's run. The ONLY place a probe becomes
    /// the detector's input: `.unreadable` is built from a refusal alone.
    static func run(for entry: Entry, now: Date, result: ProbeResult) -> DetectorRun {
        let probe: StructureInput.Probe
        switch result {
        case .facts(let facts): probe = .facts(facts)
        case .refused(let status, let stderr): probe = .unreadable(exitStatus: status, stderr: stderr)
        case .toolFailed(let reason): return failedRun(reason, now: now)
        }
        let input = StructureInput(probe: probe, fileSizeBytes: statSize(entry.path) ?? 0,
                                   resourceForkBytes: statSize(entry.path + "/..namedfork/rsrc"),
                                   isAvidMediaHalf: isAvidMediaHalf(entry.path))
        return StructureDetector.run(input, now: now)
    }

    /// `{digest, path, worst, issueCount, issues, notes, outcome}` on one line.
    static func line(_ entry: Entry, _ run: DetectorRun) throws -> Data {
        let faults = run.issues.filter { $0.severity != .note }
        let object: [String: Any] = [
            "digest": entry.digest, "path": entry.path,
            "worst": run.worst.map { $0.rawValue as Any } ?? NSNull(),
            "issueCount": run.issueCount,
            "issues": faults.map { "[\($0.severity.rawValue)] \($0.kind): \($0.sentence)" },
            "notes": run.issues.filter { $0.severity == .note }.map(\.sentence),
            "outcome": run.outcome.state,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
    }

    /// The counters and the output file, behind one lock.
    final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private let handle: FileHandle
        private(set) var files = 0, broken = 0, significant = 0, minor = 0, clean = 0, notApplicable = 0, failed = 0

        init(handle: FileHandle) { self.handle = handle }

        /// Failed is its own count: a probe that did not run says nothing about the file.
        var summary: String {
            "ISSUES-SURVEY: \(files) files — broken \(broken), significant \(significant), minor \(minor), "
                + "clean \(clean), not applicable \(notApplicable), failed \(failed)"
        }

        func record(_ run: DetectorRun, line: Data) throws {
            try lock.withLock {
                try handle.write(contentsOf: line)
                files += 1
                switch (run.outcome, run.worst) {
                case (.notApplicable, _): notApplicable += 1
                case (.failed, _): failed += 1
                case (.looked, .broken?): broken += 1
                case (.looked, .significant?): significant += 1
                case (.looked, .minor?): minor += 1
                case (.looked, _): clean += 1
                }
            }
        }
    }

    @Test("survey the listed files with the structure detector (read-only)",
          .enabled(if: ProcessInfo.processInfo.environment[listVariable] != nil),
          .timeLimit(.minutes(60)))
    func survey() throws {
        let environment = ProcessInfo.processInfo.environment
        let listPath = try #require(environment[Self.listVariable])
        let outPath = try #require(environment[Self.outVariable], "set VS_ISSUES_SURVEY_OUT to the .jsonl to write")
        let ffprobe = try #require(Self.ffprobePath(environment: environment), "ffprobe not found")
        let listed = Self.entries(inList: try String(contentsOfFile: listPath, encoding: .utf8))
        let entries = listed.filter { !$0.path.hasPrefix(Self.archivePrefix) && Self.statSize($0.path) != nil }
        #expect(FileManager.default.createFile(atPath: outPath, contents: nil))
        let handle = try #require(FileHandle(forWritingAtPath: outPath))
        defer { try? handle.close() }
        let tally = Tally(handle: handle)
        let now = Date()
        // Four workers, each taking every fourth entry (≈ a parallel-for with a stride).
        DispatchQueue.concurrentPerform(iterations: Self.width) { worker in
            for index in stride(from: worker, to: entries.count, by: Self.width) {
                let run = Self.run(for: entries[index], ffprobe: ffprobe, now: now)
                if let line = try? Self.line(entries[index], run) { try? tally.record(run, line: line) }
            }
        }
        #expect(tally.files == entries.count, "every surveyed file has a line")
        print(tally.summary)
        print("ISSUES-SURVEY: listed \(listed.count), skipped \(listed.count - entries.count) (missing or on the archive)")
    }
}
