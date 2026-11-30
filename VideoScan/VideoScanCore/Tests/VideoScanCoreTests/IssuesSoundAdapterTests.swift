// IssuesSoundAdapterTests.swift — the `sound` detector of Issues: Sound
// Grade's report read as a DetectorRun (docs/design/issues.md §4 the sound
// row, §10 the rulings of 2026-11-30). Every mapping and every rule:
// findings to issues (minor → minor, major → significant), facts to notes,
// a silent track as the ONE issue "No sound" in yellow, too short as not
// applicable, a decode that failed as `failed` with no issue, and audio-only
// files left to the structure check in the background.

import Foundation
import Testing
@testable import VideoScanCore

enum IssuesSound {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)
    static let hiss = "Background noise: the quiet parts are only 17 dB under the loud parts"
    static let hum = "Mains hum at 60 Hz, 11 dB under the programme"

    static func finding(_ kind: SoundFindingKind, _ severity: SoundFinding.Severity, _ sentence: String,
                        evidence: [SoundEvidence] = [], at seconds: [Double]? = nil) -> SoundFinding {
        SoundFinding(kind: kind, severity: severity, sentence: sentence, evidence: evidence, whereSeconds: seconds)
    }

    static func report(_ grade: SoundGrade?, _ findings: [SoundFinding] = [], notGraded: SoundNotGraded? = nil,
                       facts: [SoundFact] = [], measurements: SoundMeasurements? = nil) -> SoundGradeReport {
        SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity,
                         quality: SoundQualityReport(grade: grade, notGraded: notGraded, findings: findings, facts: facts),
                         analyzedAt: at, measurements: measurements)
    }

    /// The real grader on real numbers: one side dead, hum close under the programme.
    static func graded(_ edit: (inout SoundMeasurements) -> Void) -> SoundGradeReport {
        var m = SoundGradeCases.clean()
        edit(&m)
        return SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity,
                                quality: SoundQualityGrader.grade(m), analyzedAt: at, measurements: m)
    }
}

struct IssuesSoundAdapterTests {
    typealias S = IssuesSound

    @Test("the run is stamped with Sound Grade's own analyzer version, policy and time; the summary is the letter")
    func stamp() {
        var report = S.report(.b, [S.finding(.noiseFloor, .minor, S.hiss)])
        report.analyzerVersion = 7
        report.policyIdentity = "v9~tuned"
        let run = SoundIssueAdapter.run(report)
        #expect(run.detector == "sound" && run.version == 7 && run.policy == "v9~tuned")
        #expect(run.outcome == .looked && run.summary == "B" && run.analyzedAt == S.at)
        let today = SoundIssueAdapter.run(S.report(.a))
        #expect(today.version == SoundGradeReport.currentAnalyzerVersion && today.policy == SoundGradePolicy.default.identity)
        #expect(today.summary == "A" && today.issues.isEmpty && today.outcome == .looked)
    }

    @Test("each finding is one issue: minor → minor (yellow), major → significant (orange); never broken")
    func severities() {
        let report = S.report(.c, [S.finding(.hum, .major, S.hum), S.finding(.noiseFloor, .minor, S.hiss)])
        let run = SoundIssueAdapter.run(report)
        #expect(run.issues.map(\.severity) == [.significant, .minor])
        #expect(run.issues.map(\.kind) == ["sound.hum", "sound.noiseFloor"])
        #expect(run.issues.map(\.sentence) == [S.hum, S.hiss])
        #expect(run.worst == .significant && run.issueCount == 2 && run.summary == "C")
        for kind in SoundFindingKind.known {
            for (severity, expected) in [(SoundFinding.Severity.minor, IssueSeverity.minor), (.major, .significant)] {
                let one = SoundIssueAdapter.run(S.report(.c, [S.finding(kind, severity, "A sentence")]))
                #expect(one.issues.map(\.severity) == [expected], "\(kind.rawValue)")
                #expect(one.issues.first?.kind == "sound.\(kind.rawValue)")
            }
        }
    }

    @Test("TRUTH: an issue keeps the finding's sentence, its numbers as evidence and its times, unchanged")
    func carriesEvidenceAndTimes() {
        let evidence = [SoundEvidence("Dropouts", "12"), SoundEvidence("Longest", "1.4 s")]
        let finding = S.finding(.dropouts, .major, "12 dropouts to silence, the longest 1.4 s", evidence: evidence,
                                at: [3.5, 61, 722.25])
        let issue = SoundIssueAdapter.run(S.report(.c, [finding])).issues[0]
        #expect(issue.sentence == finding.sentence)
        #expect(issue.evidence == [IssueEvidence(label: "Dropouts", value: "12"), IssueEvidence(label: "Longest", value: "1.4 s")])
        #expect(issue.whereSeconds == [3.5, 61, 722.25])
        #expect(issue.fix == nil)
        let whole = SoundIssueAdapter.run(S.report(.b, [S.finding(.noiseFloor, .minor, S.hiss)])).issues[0]
        #expect(whole.whereSeconds == nil && whole.evidence.isEmpty)
    }

    @Test("the real grader's one-sided sound is a minor issue whose fix is the verb it names: Balance Audio")
    func balanceNamesItsFix() throws {
        let report = S.graded { $0.channels = SoundGradeCases.sides(-20, SoundDB.floor) }
        let run = SoundIssueAdapter.run(report)
        let issue = try #require(run.issues.first { $0.kind == "sound.balance" })
        #expect(issue.severity == .minor && issue.fix == "Balance Audio")
        #expect(issue.sentence.contains("Balance Audio can fix this"))
        #expect(issue.sentence == report.quality.findings.first { $0.kind == .balance }?.sentence)
        #expect(!issue.evidence.isEmpty)
        // A finding that names no verb has no fix.
        let hum = SoundIssueAdapter.run(S.graded { $0.spectrum?.hum = SoundGradeCases.hum(under: 5) })
        #expect(hum.issues.first?.kind == "sound.hum" && hum.issues.first?.severity == .significant)
        #expect(hum.issues.allSatisfy { $0.fix == nil })
    }

    @Test("facts are notes: shown, never counted, never the worst")
    func factsAreNotes() {
        let facts = [SoundFact(kind: SoundFact.mono, sentence: "One channel (mono)"),
                     SoundFact(kind: SoundFact.quiet, sentence: "Quiet: -44.1 LUFS"), SoundFact.firstTrack(of: 3)]
        let run = SoundIssueAdapter.run(S.report(.a, facts: facts))
        #expect(run.issues.map(\.severity) == [.note, .note, .note])
        #expect(run.issues.map(\.kind) == ["sound.mono", "sound.quiet", "sound.firstTrackOnly"])
        #expect(run.issues.map(\.sentence) == facts.map(\.sentence))
        #expect(run.issues[2].evidence == [IssueEvidence(label: "Sound tracks", value: "3")])
        #expect(run.worst == nil && run.issueCount == 0 && run.summary == "A")
        // Findings first (worst first, as the report has them), then the notes.
        let mixed = SoundIssueAdapter.run(S.report(.b, [S.finding(.noiseFloor, .minor, S.hiss)], facts: facts))
        #expect(mixed.issues.map(\.severity) == [.minor, .note, .note, .note])
    }

    @Test("Rick 2026-11-30: a sound track silent throughout is ONE issue, 'No sound', minor (yellow) — never red")
    func silentIsNoSound() {
        var m = SoundGradeCases.clean()
        m.durationSeconds = 1_805
        let fact = SoundFact.firstTrack(of: 2)
        // Even if a newer grader attached findings to a silent report, the answer is the one issue.
        let report = S.report(nil, [S.finding(.veryQuiet, .major, "Very quiet")], notGraded: .silent, facts: [fact],
                              measurements: m)
        let run = SoundIssueAdapter.run(report)
        #expect(run.outcome == .looked && run.summary == nil)
        let issues = run.issues.filter { $0.severity != .note }
        #expect(issues.count == 1 && run.issueCount == 1 && run.worst == .minor)
        #expect(issues[0].kind == "sound.noSound" && issues[0].severity == .minor)
        #expect(issues[0].sentence.hasPrefix("No sound"))
        #expect(issues[0].sentence == "No sound: the sound track is silent throughout")
        #expect(issues[0].evidence == [IssueEvidence(label: "Sound track length", value: "30:05 (1805.00 s)")])
        #expect(issues[0].fix == nil)
        #expect(run.issues.last?.kind == "sound.firstTrackOnly", "the facts are still noted")
        // Without measurements there is still the one issue, with no number to show.
        let bare = SoundIssueAdapter.run(S.report(nil, notGraded: .silent))
        #expect(bare.issues.map(\.kind) == ["sound.noSound"] && bare.issues[0].evidence.isEmpty)
    }

    @Test("no sound track at all is 'video only': not applicable, not an issue")
    func videoOnly() {
        let run = SoundIssueAdapter.run(S.report(nil, notGraded: .noSound))
        #expect(run.outcome == .notApplicable(reason: "video only: no sound track"))
        #expect(run.issues.isEmpty && run.worst == nil && run.summary == nil)
    }

    @Test("too little sound to judge is not applicable, with the reason")
    func tooShort() {
        let run = SoundIssueAdapter.run(S.report(nil, notGraded: .tooShort))
        #expect(run.outcome == .notApplicable(reason: "too little sound to judge"))
        #expect(run.issues.isEmpty && run.summary == nil)
    }

    @Test("a tool failure is never a verdict: a decode that stopped, was not measured, or has no stated reason is FAILED with no issue",
          arguments: [
              (SoundNotGraded.decodeStoppedEarly, "the sound could not be read to the end"),
              (.notMeasured, "the sound was not fully measured"),
              (.unknown("deferred"), "not graded (deferred)"),
          ])
    func failedDecode(reason: SoundNotGraded, words: String) {
        // Findings on a report that was not graded are not evidence either.
        let run = SoundIssueAdapter.run(S.report(nil, [S.finding(.dropouts, .major, "9 dropouts")], notGraded: reason))
        #expect(run.outcome == .failed(reason: words))
        #expect(run.issues.isEmpty && run.worst == nil && run.issueCount == 0 && run.summary == nil)
    }

    @Test("a report with neither a letter nor a reason is FAILED, not 'no issues'")
    func neitherLetterNorReason() {
        let run = SoundIssueAdapter.run(S.report(nil))
        #expect(run.outcome == .failed(reason: "not analyzed") && run.issues.isEmpty)
    }

    @Test("the decode's own failure (ffmpeg's words from the caller) is FAILED with the reason and today's stamp")
    func failedWithReason() {
        let run = SoundIssueAdapter.failed("the sound could not be decoded to its end", policy: "v3", now: S.at)
        #expect(run.detector == "sound" && run.version == SoundGradeReport.currentAnalyzerVersion && run.policy == "v3")
        #expect(run.outcome == .failed(reason: "the sound could not be decoded to its end"))
        #expect(run.issues.isEmpty && run.analyzedAt == S.at)
        let skipped = SoundIssueAdapter.notApplicable("the file's header could not be read", policy: "v3", now: S.at)
        #expect(skipped.outcome == .notApplicable(reason: "the file's header could not be read") && skipped.issues.isEmpty)
    }

    @Test("Rick 2026-11-30: an audio-only file is structure-only in the background; asked by hand it is still graded")
    func audioOnly() {
        let report = S.report(.c, [S.finding(.hum, .major, S.hum)])
        let background = SoundIssueAdapter.run(report, isAudioOnly: true, asked: .inBackground)
        #expect(background.outcome == .notApplicable(reason: "audio-only: structure check only"))
        #expect(background.issues.isEmpty && background.summary == nil)
        #expect(background.version == report.analyzerVersion && background.policy == report.policyIdentity)
        let byHand = SoundIssueAdapter.run(report, isAudioOnly: true, asked: .byHand)
        #expect(byHand.outcome == .looked && byHand.summary == "C" && byHand.issues.map(\.severity) == [.significant])
        // A file with a picture is graded whoever asks.
        #expect(SoundIssueAdapter.run(report, isAudioOnly: false, asked: .inBackground).summary == "C")
        #expect(SoundIssueAdapter.run(report).summary == "C", "the default is the hand-run verb on a file with a picture")
        // The background path can know before any decode.
        #expect(!SoundIssueAdapter.decodes(isAudioOnly: true, asked: .inBackground))
        #expect(SoundIssueAdapter.decodes(isAudioOnly: true, asked: .byHand))
        #expect(SoundIssueAdapter.decodes(isAudioOnly: false, asked: .inBackground))
        let early = SoundIssueAdapter.audioOnly(policy: "v3", now: S.at)
        #expect(early.outcome == .notApplicable(reason: "audio-only: structure check only"))
        #expect(early.version == SoundGradeReport.currentAnalyzerVersion && early.policy == "v3" && early.analyzedAt == S.at)
    }

    // MARK: Isolation: a report a newer build wrote

    @Test("ISOLATION: an unknown finding kind and severity still display — the kind by its own word, the severity as minor")
    func unknownKindAndSeverity() throws {
        let json = #"{"analyzerVersion":9,"policyIdentity":"v12","analyzedAt":0,"quality":{"grade":"B","findings":["#
            + #"{"kind":"wowAndFlutter","severity":"dreadful","sentence":"The pitch wavers","evidence":[]}],"facts":["#
            + #"{"kind":"somethingNew","sentence":"A new fact"}]}}"#
        let report = try JSONDecoder().decode(SoundGradeReport.self, from: Data(json.utf8))
        let run = SoundIssueAdapter.run(report)
        #expect(run.version == 9 && run.policy == "v12" && run.summary == "B" && run.outcome == .looked)
        #expect(run.issues.map(\.kind) == ["sound.wowAndFlutter", "sound.somethingNew"])
        #expect(run.issues.map(\.severity) == [.minor, .note], "this build never calls an unknown severity significant")
        #expect(run.issues.map(\.sentence) == ["The pitch wavers", "A new fact"])
    }

    @Test("ISOLATION: a letter this build does not know is never shown as A, B or C: no summary, and a note says so")
    func unknownLetter() throws {
        let json = #"{"analyzerVersion":9,"policyIdentity":"v12","analyzedAt":0,"quality":{"grade":"D","findings":["#
            + #"{"kind":"hum","severity":"major","sentence":"Hum","evidence":[]}],"facts":[]}}"#
        let report = try JSONDecoder().decode(SoundGradeReport.self, from: Data(json.utf8))
        let run = SoundIssueAdapter.run(report)
        #expect(run.outcome == .looked && run.summary == nil)
        #expect(run.issues.map(\.severity) == [.significant, .note])
        #expect(run.issues.last?.sentence == "Not graded here: a newer VideoScan graded this D")
    }

    @Test("ISOLATION: poisoned report JSON is FAILED, never a crash and never 'no issues'", arguments: [
        "", "not json", "{}", #"{"quality":7}"#, #"{"analyzerVersion":"two","policyIdentity":3}"#, "[1,2,3]",
    ])
    func poisonedJSON(text: String) {
        let run = SoundIssueAdapter.run(reportJSON: Data(text.utf8), now: S.at)
        #expect(run.outcome == .failed(reason: "the stored sound report could not be read"))
        #expect(run.detector == "sound" && run.issues.isEmpty && run.analyzedAt == S.at)
    }

    @Test("a stored report's JSON reads the same as the report itself")
    func storedJSON() throws {
        let report = S.graded { $0.channels = SoundGradeCases.sides(-20, SoundDB.floor) }
        let run = SoundIssueAdapter.run(reportJSON: try JSONEncoder().encode(report), now: Date(timeIntervalSince1970: 5))
        #expect(run == SoundIssueAdapter.run(report))
    }

    @Test("every run survives its own JSON (what issue_runs.report will hold)")
    func roundTrip() throws {
        let runs = [SoundIssueAdapter.run(S.graded { $0.channels = SoundGradeCases.sides(-20, SoundDB.floor) }),
                    SoundIssueAdapter.run(S.report(nil, notGraded: .silent)),
                    SoundIssueAdapter.run(S.report(nil, notGraded: .tooShort)),
                    SoundIssueAdapter.failed("why", policy: "v3", now: S.at)]
        for run in runs {
            #expect(try JSONDecoder().decode(DetectorRun.self, from: try JSONEncoder().encode(run)) == run)
        }
    }
}
