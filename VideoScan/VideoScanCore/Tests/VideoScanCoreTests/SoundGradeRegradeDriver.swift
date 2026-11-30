// SoundGradeRegradeDriver.swift — grade stored measurements again under the
// current policy, without touching a media file.
//
// A DRIVER, not a test: THE RUN below is off unless VS_SOUND_REGRADE_IN names
// a survey file (the app-side SoundGradeSurveyDriver's output: one JSON object
// a line with `digest`, `path`, `outcome` and — when the file was graded —
// `report`, a SoundGradeReport that kept its `measurements`). Each such line
// is graded again with SoundQualityGrader under SoundGradePolicy.default and
// one JSON line is written to VS_SOUND_REGRADE_OUT:
//   {digest, path, durationSeconds, grade | null, notGraded | null,
//    findings: ["[minor] kind: sentence", …], facts: ["sentence", …]}
// and one summary line is printed:
//   SOUND-REGRADE: <n> regraded — A <a>, B <b>, C <c>, not graded <x>
// A line without a report (the file failed or was missing) is skipped.
//
// This is how a policy change is tried on the corpus in seconds: the decode
// was done once, overnight; the rules are a pure function of its numbers.
// Reads one file and writes one file, both named by the caller; nothing goes
// to the catalog. The results are PRELIMINARY, like the survey's.
//
// Memory: one line at a time (`URL.lines` streams the file; ≈ C++: getline
// in a loop). The largest line is one report — a few KB — so the worst case
// is that, not the file's size.

import Foundation
import Testing
@testable import VideoScanCore

enum SoundGradeRegrade {
    /// What is read from a survey line; every other key is ignored.
    struct Input: Decodable {
        var digest: String
        var path: String
        var outcome: String?
        var report: SoundGradeReport?
    }

    /// One output line. `grade` and `notGraded` are written as null when
    /// absent (never left out), so every line has the same keys.
    struct Output: Encodable, Equatable {
        var digest: String
        var path: String
        var durationSeconds: Double
        var grade: String?
        var notGraded: String?
        var findings: [String]
        var facts: [String]

        enum CodingKeys: String, CodingKey { case digest, path, durationSeconds, grade, notGraded, findings, facts }

        /// Hand-written only for the nulls: the compiler's version omits a
        /// nil Optional (≈ writing `"grade": null` instead of no member).
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(digest, forKey: .digest)
            try c.encode(path, forKey: .path)
            try c.encode(durationSeconds, forKey: .durationSeconds)
            try c.encode(grade, forKey: .grade)
            try c.encode(notGraded, forKey: .notGraded)
            try c.encode(findings, forKey: .findings)
            try c.encode(facts, forKey: .facts)
        }
    }

    /// The survey writes `analyzedAt` as ISO 8601 (SoundGradeSurveyWriter).
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// One survey line graded again; nil when the line holds no measurements
    /// (a failed or missing file). Throws when the line is not a survey line.
    static func regrade(line: String, policy: SoundGradePolicy = .default) throws -> Output? {
        let input = try decoder().decode(Input.self, from: Data(line.utf8))
        guard let m = input.report?.measurements else { return nil }
        let quality = SoundQualityGrader.grade(m, policy: policy)
        return Output(digest: input.digest, path: input.path, durationSeconds: m.durationSeconds,
                      grade: quality.grade?.rawValue, notGraded: quality.notGraded?.rawValue,
                      findings: quality.findings.map { "[\($0.severity.rawValue)] \($0.kind.rawValue): \($0.sentence)" },
                      facts: quality.facts.map(\.sentence))
    }

    /// The counts behind the summary line.
    struct Tally: Equatable {
        var regraded = 0
        var skipped = 0
        var letters: [String: Int] = [:]
        var notGraded = 0

        mutating func count(_ output: Output?) {
            guard let output else { skipped += 1; return }
            regraded += 1
            if let grade = output.grade { letters[grade, default: 0] += 1 } else { notGraded += 1 }
        }

        var summary: String {
            "SOUND-REGRADE: \(regraded) regraded \u{2014} A \(letters["A", default: 0]), B \(letters["B", default: 0]), "
                + "C \(letters["C", default: 0]), not graded \(notGraded)"
        }
    }
}

@Suite("Sound Grade regrade driver (stored measurements → the current policy; runs only when a survey file is named)")
struct SoundGradeRegradeDriver {
    static let env = ProcessInfo.processInfo.environment

    /// A survey line as the app-side driver writes it, around made-up measurements.
    static func surveyLine(_ m: SoundMeasurements?, digest: String = "abc", outcome: String = "graded") throws -> String {
        var object: [String: Any] = ["digest": digest, "path": "/Volumes/X/clip.mov", "outcome": outcome,
                                     "volume": "/Volumes/X", "sizeBytes": 1_000, "tookSeconds": 0.5,
                                     "findings": [String](), "facts": [String]()]
        if let m {
            // The stored grade is a v1 one on purpose: the driver must grade again, not copy it.
            let stored = SoundQualityReport(grade: .c, findings: [SoundFinding(kind: .veryQuiet, severity: .major,
                                                                               sentence: "Very quiet: -52.0 LUFS")])
            let report = SoundGradeReport(policyIdentity: "v1", quality: stored,
                                          analyzedAt: Date(timeIntervalSince1970: 1_796_000_000), measurements: m)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            object["report"] = try JSONSerialization.jsonObject(with: encoder.encode(report))
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test("a survey line is graded again from its stored measurements under the current policy; a line with no report is skipped")
    func regradesALine() throws {
        // A 15-second clip at −52 LUFS with one 33 ms dropout and a +0.4 dBTP over: all B-or-worse under v1.
        var m = SoundGradeCases.clean()
        m.durationSeconds = 15
        m.soundingSeconds = 14
        m.integratedLUFS = -52
        m.truePeakDBTP = 0.4
        m.dropouts = SoundEvents(count: 1, longestSeconds: 0.033, firstSeconds: [7])
        let line = try Self.surveyLine(m)
        #expect(line.contains(#""analyzedAt":"2026-"#), "the date is ISO 8601, as the survey writes it: \(line.prefix(200))")
        let output = try #require(try SoundGradeRegrade.regrade(line: line))
        #expect(output == SoundGradeRegrade.Output(
            digest: "abc", path: "/Volumes/X/clip.mov", durationSeconds: 15, grade: "A", notGraded: nil, findings: [],
            facts: ["1 dropout to silence, the longest 33 ms, at 0:07", "Quiet: -52.0 LUFS"]))

        // A finding is written "[severity] kind: sentence"; no letter is written as a reason and a null grade.
        m.spectrum?.garbage = SoundGradeCases.garbage(longest: 4, total: 4)
        m.truePeakDBTP = 2
        let graded = try #require(try SoundGradeRegrade.regrade(line: try Self.surveyLine(m, digest: "def")))
        #expect(graded.grade == "C" && graded.findings == [
            "[major] garbage: Loud harsh noise for 4.0 s at 0:42 on the left channel",
            "[minor] overFullScale: Peaks over full scale: +2.0 dBTP"])
        var silent = m
        silent.soundingSeconds = 0
        silent.channels = SoundGradeCases.sides(-90, -90)
        let none = try #require(try SoundGradeRegrade.regrade(line: try Self.surveyLine(silent)))
        #expect(none.grade == nil && none.notGraded == "silent" && none.findings.isEmpty)
        let json = try #require(try JSONSerialization.jsonObject(with: SoundGradeRegrade.encoder().encode(none)) as? [String: Any])
        #expect(Set(json.keys) == ["digest", "path", "durationSeconds", "grade", "notGraded", "findings", "facts"])
        #expect(json["grade"] is NSNull, "no letter is written as null, not left out")
        let lettered = try #require(try JSONSerialization.jsonObject(with: SoundGradeRegrade.encoder().encode(output)) as? [String: Any])
        #expect(lettered["grade"] as? String == "A" && lettered["notGraded"] is NSNull)

        // No report (the file failed): skipped. Not a survey line at all: an error, not a silent skip.
        #expect(try SoundGradeRegrade.regrade(line: try Self.surveyLine(nil, outcome: "failed")) == nil)
        #expect(throws: (any Error).self) { _ = try SoundGradeRegrade.regrade(line: "not json") }

        var tally = SoundGradeRegrade.Tally()
        for one in [output, graded, none, nil] { tally.count(one) }
        #expect(tally.summary == "SOUND-REGRADE: 3 regraded \u{2014} A 1, B 0, C 1, not graded 1" && tally.skipped == 1)
    }

    @Test("THE RUN: grade every stored report in the survey file again and write one line each",
          .enabled(if: env["VS_SOUND_REGRADE_IN"] != nil, "set VS_SOUND_REGRADE_IN (and VS_SOUND_REGRADE_OUT)"))
    func run() async throws {
        let inPath = try #require(Self.env["VS_SOUND_REGRADE_IN"])
        let outPath = Self.env["VS_SOUND_REGRADE_OUT"] ?? inPath + ".regrade.jsonl"
        #expect(FileManager.default.createFile(atPath: outPath, contents: nil), "cannot write \(outPath)")
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        defer { try? handle.close() }
        let encoder = SoundGradeRegrade.encoder()
        var tally = SoundGradeRegrade.Tally()
        var unreadable = 0
        for try await line in URL(fileURLWithPath: inPath).lines where !line.isEmpty {
            do {
                let output = try SoundGradeRegrade.regrade(line: line)
                tally.count(output)
                guard let output else { continue }
                var data = try encoder.encode(output)
                data.append(0x0A)
                try handle.write(contentsOf: data)
            } catch {
                unreadable += 1
            }
        }
        print(tally.summary)
        print("SOUND-REGRADE: \(tally.skipped) line(s) without a report skipped, \(unreadable) unreadable; written to \(outPath)")
        #expect(unreadable == 0, "\(unreadable) line(s) of \(inPath) could not be read as survey lines")
        #expect(tally.regraded > 0, "no line of \(inPath) held a report with measurements")
    }
}
