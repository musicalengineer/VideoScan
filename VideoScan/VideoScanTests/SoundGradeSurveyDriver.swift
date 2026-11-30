// SoundGradeSurveyDriver.swift — the overnight Sound Grade survey (Rick 2026-11-29:
// "run the process over the corpus automatically overnight just to see what you discover").
//
// A DRIVER, not a test: it runs only when VS_SOUND_SURVEY_LIST names a list file
// (xcodebuild: TEST_RUNNER_VS_SOUND_SURVEY_LIST=…). It grades each listed file with
// the real engine (SoundGradeProbe — one decode of the sound, read-only on the
// media) and appends one JSON line per file to VS_SOUND_SURVEY_OUT. It writes
// NOTHING to the catalog: the results are PRELIMINARY (analyzer not yet checked
// against Rick's ears) and are for reading, not for showing in the app.
//
// The list: one file per line, "<volume>\t<digest>\t<path>". Lines of one volume
// are read one at a time (a spinning disk has one head); volumes run side by side.
// Resumable: a digest already in the output is skipped. Stops starting new files
// at VS_SOUND_SURVEY_UNTIL (seconds since 1970), so it is off the machine before
// the 02:00 nightly.

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

enum SoundGradeSurvey {
    struct Entry: Sendable { let volume: String; let digest: String; let path: String }

    /// One output line. `report` is the stored-report shape (stage 3 will keep the same JSON).
    struct Line: Codable, Sendable {
        var digest: String
        var path: String
        var volume: String
        var sizeBytes: Int64
        var tookSeconds: Double
        var outcome: String            // graded | failed | missing
        var reason: String?
        var grade: String?
        var notGraded: String?
        var findings: [String]
        var facts: [String]
        var report: SoundGradeReport?
    }

    static func parse(_ text: String) -> [Entry] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, !parts[2].isEmpty else { return nil }
            return Entry(volume: parts[0], digest: parts[1], path: parts[2])
        }
    }

    /// Digests already written (a resumed run skips them).
    static func done(in outputPath: String) -> Set<String> {
        guard let text = try? String(contentsOfFile: outputPath, encoding: .utf8) else { return [] }
        var seen = Set<String>()
        for line in text.split(separator: "\n") {
            if let data = line.data(using: .utf8), let row = try? JSONDecoder().decode(Line.self, from: data) {
                seen.insert(row.digest)
            }
        }
        return seen
    }

    static func line(for entry: Entry, result: Result<SoundGradeReport, CheckMediaSkip>?, took: Double) -> Line {
        let size = ((try? FileManager.default.attributesOfItem(atPath: entry.path))?[.size] as? NSNumber)?.int64Value ?? 0
        var row = Line(digest: entry.digest, path: entry.path, volume: entry.volume, sizeBytes: size, tookSeconds: took,
                       outcome: "missing", reason: nil, grade: nil, notGraded: nil, findings: [], facts: [], report: nil)
        switch result {
        case nil: row.reason = "not on a connected drive"
        case .failure(let skip): row.outcome = "failed"; row.reason = skip.reason
        case .success(let report):
            row.outcome = "graded"
            row.grade = report.quality.grade?.rawValue
            row.notGraded = report.quality.notGraded?.rawValue
            row.findings = report.quality.findings.map { "[\($0.severity)] \($0.kind.rawValue): \($0.sentence)" }
            row.facts = report.quality.facts.map(\.sentence)
            row.report = report
        }
        return row
    }
}

/// Serialises appends from the per-volume tasks. (≈ C++: an ofstream behind a mutex.)
actor SoundGradeSurveyWriter {
    private let handle: FileHandle
    private let encoder = JSONEncoder()
    private(set) var written = 0

    init(path: String) throws {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
    }

    func append(_ line: SoundGradeSurvey.Line) throws {
        var data = try encoder.encode(line)
        data.append(0x0A)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        written += 1
    }
}

@Suite("Sound Grade survey driver (overnight; runs only when a list is named)")
struct SoundGradeSurveyDriver {
    static let env = ProcessInfo.processInfo.environment

    @Test("the list parses: volume, digest, path; a malformed line is dropped")
    func parse() {
        let entries = SoundGradeSurvey.parse("/Volumes/A\tabc\t/Volumes/A/x y.mov\nbroken line\n/Volumes/B\tdef\t/Volumes/B/z.dv\n")
        #expect(entries.count == 2 && entries[0].path == "/Volumes/A/x y.mov" && entries[1].volume == "/Volumes/B")
    }

    @Test("a line carries the grade, the findings in words and the whole report; a missing file says so")
    func line() throws {
        let entry = SoundGradeSurvey.Entry(volume: "/Volumes/A", digest: "abc", path: "/nonexistent/x.mov")
        let missing = SoundGradeSurvey.line(for: entry, result: nil, took: 0)
        #expect(missing.outcome == "missing" && missing.report == nil)
        let failed = SoundGradeSurvey.line(for: entry, result: .failure(CheckMediaSkip(reason: "cut short")), took: 1)
        #expect(failed.outcome == "failed" && failed.reason == "cut short")
        var m = SoundMeasurements(durationSeconds: 60, soundingSeconds: 60, channelCount: 2, sampleRate: 48_000,
                                  channels: [SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3), SoundChannelLevel(rmsDBFS: -150, peakDBFS: -150)])
        m.adopt(SoundSpectrumResult(analyzedSeconds: 60, soundingSeconds: 60, channels: m.channels))
        let report = SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity, quality: SoundQualityGrader.grade(m),
                                      analyzedAt: Date(timeIntervalSince1970: 0), measurements: m)
        let graded = SoundGradeSurvey.line(for: entry, result: .success(report), took: 2)
        #expect(graded.outcome == "graded" && graded.grade == "B")
        #expect(graded.findings.contains { $0.contains("balance") && $0.contains("Balance Audio can fix this") }, "\(graded.findings)")
        let data = try JSONEncoder().encode(graded)
        #expect(try JSONDecoder().decode(SoundGradeSurvey.Line.self, from: data).digest == "abc")
    }

    @Test("THE RUN: grade every listed file, one at a time per volume, until the deadline",
          .enabled(if: env["VS_SOUND_SURVEY_LIST"] != nil, "set VS_SOUND_SURVEY_LIST (TEST_RUNNER_ prefix under xcodebuild)"))
    func run() async throws {
        let listPath = try #require(Self.env["VS_SOUND_SURVEY_LIST"])
        let outPath = Self.env["VS_SOUND_SURVEY_OUT"] ?? listPath + ".jsonl"
        let until = Self.env["VS_SOUND_SURVEY_UNTIL"].flatMap(Double.init).map(Date.init(timeIntervalSince1970:)) ?? .distantFuture
        let entries = SoundGradeSurvey.parse(try String(contentsOfFile: listPath, encoding: .utf8))
        let done = SoundGradeSurvey.done(in: outPath)
        let todo = entries.filter { !done.contains($0.digest) }
        let writer = try SoundGradeSurveyWriter(path: outPath)
        let byVolume = Dictionary(grouping: todo, by: \.volume)
        print("SOUND-SURVEY start: \(entries.count) listed, \(done.count) already done, \(todo.count) to do on \(byVolume.count) volume(s)")
        await withTaskGroup(of: Void.self) { group in
            for (_, files) in byVolume {
                group.addTask {
                    for entry in files {
                        if Date() >= until { return }
                        let start = Date()
                        var result: Result<SoundGradeReport, CheckMediaSkip>?
                        if FileManager.default.fileExists(atPath: entry.path) {
                            result = (try? await SoundGradeProbe.grade(path: entry.path))
                                ?? .failure(CheckMediaSkip(reason: "cancelled"))
                        }
                        try? await writer.append(SoundGradeSurvey.line(for: entry, result: result,
                                                                        took: Date().timeIntervalSince(start)))
                    }
                }
            }
        }
        let written = await writer.written
        print("SOUND-SURVEY done: \(written) file(s) written to \(outPath)")
    }
}
