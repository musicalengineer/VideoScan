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

    enum ProbeResult { case facts(MediaFacts), unreadable(String), timedOut }

    /// One ffprobe header pass. Both pipes are drained on their own threads
    /// (a full pipe would stall ffprobe); past the limit the process is ended.
    static func probe(_ path: String, ffprobe: String) -> ProbeResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobe)
        process.arguments = ["-hide_banner", "-v", "error", "-show_entries", MediaFacts.probeEntries, "-of", "json", path]
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        let collected = Collected()
        let readers = DispatchGroup()
        for (pipe, isOut) in [(out, true), (err, false)] {
            DispatchQueue.global().async(group: readers) {
                collected.set(pipe.fileHandleForReading.readDataToEndOfFile(), isOut: isOut)
            }
        }
        do { try process.run() } catch { return .unreadable("could not start ffprobe") }
        let finished = done.wait(timeout: .now() + probeLimitSeconds) == .success
        if !finished { process.terminate() }
        readers.wait()
        guard finished else { return .timedOut }
        let (stdout, stderr) = collected.take()
        if process.terminationStatus == 0, let facts = try? MediaFacts.parse(probeJSON: stdout), !facts.streams.isEmpty {
            return .facts(facts)
        }
        return .unreadable(String(bytes: stderr, encoding: .utf8) ?? "ffprobe wrote something that is not text")
    }

    /// (For Rick: a mutex-guarded pair of buffers; `@unchecked Sendable` ≈
    /// "I hold the lock myself, compiler, trust me".)
    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data(), err = Data()
        func set(_ data: Data, isOut: Bool) { lock.withLock { if isOut { out = data } else { err = data } } }
        func take() -> (Data, Data) { lock.withLock { (out, err) } }
    }

    static func run(for entry: Entry, ffprobe: String, now: Date) -> DetectorRun {
        let probe: StructureInput.Probe
        switch Self.probe(entry.path, ffprobe: ffprobe) {
        case .facts(let facts): probe = .facts(facts)
        case .unreadable(let stderr): probe = .unreadable(stderr: stderr)
        case .timedOut:
            return DetectorRun(detector: StructureDetector.name, version: StructureDetector.version,
                               policy: StructurePolicy.default.identity,
                               outcome: .failed(reason: "ffprobe did not answer in 60 s"), analyzedAt: now)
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
        print("ISSUES-SURVEY: \(tally.files) files — broken \(tally.broken), significant \(tally.significant), "
            + "minor \(tally.minor), clean \(tally.clean), not applicable \(tally.notApplicable)")
        print("ISSUES-SURVEY: listed \(listed.count), skipped \(listed.count - entries.count) (missing or on the archive), "
            + "failed \(tally.failed)")
    }
}
