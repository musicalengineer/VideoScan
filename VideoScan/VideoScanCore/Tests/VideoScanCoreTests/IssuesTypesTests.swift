// IssuesTypesTests.swift — the Issues value types (docs/design/issues.md §2,
// §3): severity order, what counts, and JSON that a build can still read
// when a NEWER build wrote it (the run's JSON is what `issue_runs.report`
// will hold in stage 3).

import Foundation
import Testing
@testable import VideoScanCore

struct IssuesTypesTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func issue(_ severity: IssueSeverity, _ kind: String = "structure.test") -> MediaIssue {
        MediaIssue(kind: kind, severity: severity, sentence: "A sentence")
    }

    static func run(_ severities: [IssueSeverity], outcome: DetectorRun.Outcome = .looked) -> DetectorRun {
        DetectorRun(detector: "structure", version: 1, policy: "v1", outcome: outcome,
                    issues: severities.map { issue($0) }, analyzedAt: at)
    }

    @Test("severity is ordered note < minor < significant < broken")
    func severityOrder() {
        #expect(IssueSeverity.allCases.sorted() == [.note, .minor, .significant, .broken])
        #expect(IssueSeverity.note < .minor && IssueSeverity.minor < .significant)
        #expect(IssueSeverity.significant < .broken)
        #expect([IssueSeverity.minor, .broken, .note].max() == .broken)
    }

    @Test("a severity this build does not know decodes as a note, never as an error")
    func unknownSeverityDecodesAsNote() throws {
        let json = #"{"kind":"picture.future","severity":"catastrophic","sentence":"Something new","evidence":[]}"#
        let issue = try JSONDecoder().decode(MediaIssue.self, from: Data(json.utf8))
        #expect(issue.severity == .note)
        #expect(issue.kind == "picture.future" && issue.sentence == "Something new")
        #expect(issue.whereSeconds == nil && issue.fix == nil)
    }

    @Test("an outcome this build does not know decodes as failed, saying which")
    func unknownOutcomeDecodesAsFailed() throws {
        let json = #"{"detector":"picture","version":7,"policy":"v3","outcome":{"state":"deferred"},"#
            + #""issues":[],"analyzedAt":0}"#
        let run = try JSONDecoder().decode(DetectorRun.self, from: Data(json.utf8))
        #expect(run.outcome == .failed(reason: "unknown outcome: deferred"))
        #expect(run.detector == "picture" && run.version == 7)
    }

    @Test("an outcome is stored as a state word plus its reason (what issue_runs.outcome will hold)")
    func outcomeShape() throws {
        func text(_ outcome: DetectorRun.Outcome) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try #require(String(bytes: try encoder.encode(outcome), encoding: .utf8))
        }
        #expect(try text(.looked) == #"{"state":"looked"}"#)
        #expect(try text(.notApplicable(reason: "an Avid half")) == #"{"reason":"an Avid half","state":"notApplicable"}"#)
        #expect(try text(.failed(reason: "timed out")) == #"{"reason":"timed out","state":"failed"}"#)
        #expect(DetectorRun.Outcome.looked.state == "looked")
        #expect(DetectorRun.Outcome.notApplicable(reason: "x").state == "notApplicable")
        #expect(DetectorRun.Outcome.failed(reason: "x").state == "failed")
    }

    @Test("a run round-trips through JSON with every field, for each outcome", arguments: [
        DetectorRun.Outcome.looked, .notApplicable(reason: "an Avid media half"), .failed(reason: "timed out"),
    ])
    func roundTrip(outcome: DetectorRun.Outcome) throws {
        let full = MediaIssue(kind: "structure.endApart", severity: .significant,
                              sentence: "The picture ends 42 s before the sound",
                              evidence: [IssueEvidence(label: "Difference", value: "42 s")],
                              whereSeconds: [60, 102.5], fix: "Balance Audio")
        let run = DetectorRun(detector: "structure", version: 1, policy: "v1", outcome: outcome, summary: "B",
                              issues: [full, Self.issue(.note), Self.issue(.broken), Self.issue(.minor)],
                              analyzedAt: Self.at)
        let back = try JSONDecoder().decode(DetectorRun.self, from: try JSONEncoder().encode(run))
        #expect(back == run)
    }

    @Test("worst is the worst ISSUE: notes never count, and a run of notes has no worst")
    func worstIgnoresNotes() {
        #expect(Self.run([]).worst == nil)
        #expect(Self.run([.note, .note]).worst == nil)
        #expect(Self.run([.note, .minor]).worst == .minor)
        #expect(Self.run([.minor, .broken, .significant, .note]).worst == .broken)
    }

    @Test("issueCount counts issues, not notes")
    func issueCountExcludesNotes() {
        #expect(Self.run([]).issueCount == 0)
        #expect(Self.run([.note, .note]).issueCount == 0)
        #expect(Self.run([.note, .minor, .broken, .note]).issueCount == 2)
    }
}
