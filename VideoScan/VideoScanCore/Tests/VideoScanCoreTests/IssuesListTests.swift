// IssuesListTests.swift — the per-file view model of Issues (docs/design/
// issues.md §2, §3 "which checks ran", §7 preliminary): the runs of one
// content become one list — issues worst first, notes apart and never
// counted, the worst colour, the count, the "Checked: …" line and
// "preliminary" per run. A file nothing has looked at reads "Not checked
// yet", never "No issues".

import Foundation
import Testing
@testable import VideoScanCore

enum IssuesListFixture {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func issue(_ severity: IssueSeverity, _ sentence: String, kind: String = "test.kind") -> MediaIssue {
        MediaIssue(kind: kind, severity: severity, sentence: sentence)
    }

    static func run(_ detector: String, v version: Int = 2, policy: String = "v2", _ outcome: DetectorRun.Outcome = .looked,
                    summary: String? = nil, _ issues: [MediaIssue] = [], at date: Date = at) -> DetectorRun {
        DetectorRun(detector: detector, version: version, policy: policy, outcome: outcome, summary: summary,
                    issues: issues, analyzedAt: date)
    }

    /// A run that looked and found `issues`.
    static func run(_ detector: String, v version: Int = 2, policy: String = "v2", _ issues: [MediaIssue],
                    at date: Date = at) -> DetectorRun {
        run(detector, v: version, policy: policy, .looked, issues, at: date)
    }
}

struct IssuesListTests {
    typealias F = IssuesListFixture

    @Test("nothing has looked: 'Not checked yet' — never 'No issues'")
    func notCheckedYet() {
        let list = IssueList(runs: [])
        #expect(list.headline == "Not checked yet")
        #expect(!list.isChecked && list.issues.isEmpty && list.notes.isEmpty && list.worst == nil && list.count < 1)
        #expect(list.checkedLine == "Not checked: picture, sound, structure.")
        #expect(!list.headline.contains("No issues") && !list.checkedLine.contains("No issues"))
        #expect(!list.isPreliminary, "nothing was said, so nothing is preliminary")
    }

    @Test("the design's line: 'Checked: sound (v2), structure (v2). Not checked: picture.'")
    func checkedLine() {
        let list = IssueList(runs: [F.run("structure"), F.run("sound", policy: "v3", summary: "A")])
        #expect(list.checkedLine == "Checked: sound (v2), structure (v2). Not checked: picture.")
        #expect(list.headline == "No issues found" && list.isChecked)
        let withCard = IssueList(runs: [F.run("structure", v: 2), F.run("checkMedia", v: 1, policy: "full")])
        #expect(withCard.checkedLine == "Checked: structure (v2), Verify (v1). Not checked: picture, sound.")
        let all = IssueList(runs: [F.run("structure"), F.run("sound"), F.run("picture", v: 1)])
        #expect(all.checkedLine == "Checked: picture (v1), sound (v2), structure (v2).")
    }

    @Test("a detector that did not apply or could not finish is said apart, with its reason — it was not 'checked'")
    func checkedLineOutcomes() {
        let list = IssueList(runs: [
            F.run("structure"),
            F.run("sound", .notApplicable(reason: "audio-only: structure check only")),
            F.run("checkMedia", v: 1, .failed(reason: "the stored report card could not be read")),
        ])
        #expect(list.checkedLine == "Checked: structure (v2). Not applicable: sound (audio-only: structure check only)."
                + " Could not check: Verify (the stored report card could not be read). Not checked: picture.")
        #expect(list.headline == "No issues found \u{00B7} Verify could not be checked" && list.plainHeadline == "No issues found")
        let failed = IssueList(runs: [F.run("structure", .failed(reason: "ffprobe did not answer in 30 s"))])
        #expect(failed.headline == "Could not be checked" && failed.count < 1 && failed.worst == nil)
        #expect(failed.checkedLine == "Could not check: structure (ffprobe did not answer in 30 s). Not checked: picture, sound.")
        let nothing = IssueList(runs: [F.run("structure", .notApplicable(reason: "no picture or sound")),
                                       F.run("sound", .notApplicable(reason: "video only: no sound track"))])
        #expect(nothing.headline == "Nothing to check")
        #expect(!failed.headline.contains("No issues") && !nothing.headline.contains("No issues"))
    }

    @Test("REVIEW 5: 'No issues found' is not said bare when a detector could not check — the headline names it")
    func headlineSaysWhatCouldNotBeChecked() {
        let list = IssueList(runs: [F.run("structure"), F.run("sound", .failed(reason: "the decode stopped"))])
        #expect(list.headline != "No issues found")
        #expect(list.headline == "No issues found \u{00B7} sound could not be checked")
        let two = IssueList(runs: [F.run("structure"), F.run("sound", .failed(reason: "x")),
                                   F.run("checkMedia", v: 1, .failed(reason: "y"))])
        #expect(two.headline == "No issues found \u{00B7} sound, Verify could not be checked")
        // Not applicable is not a failure; and a count is not a claim of a clean file.
        #expect(IssueList(runs: [F.run("structure"), F.run("sound", .notApplicable(reason: "video only"))]).headline
                == "No issues found")
        #expect(IssueList(runs: [F.run("structure", [F.issue(.minor, "m")]), F.run("sound", .failed(reason: "x"))]).headline
                == "1 issue")
    }

    @Test("issues are sorted worst first across the runs; ties keep structure, sound, the report card, then each run's own order")
    func worstFirst() {
        let list = IssueList(runs: [
            F.run("checkMedia", v: 1, [F.issue(.minor, "card minor"), F.issue(.broken, "card broken")]),
            F.run("sound", [F.issue(.significant, "sound significant"), F.issue(.minor, "sound minor 1"),
                            F.issue(.note, "sound note"), F.issue(.minor, "sound minor 2")]),
            F.run("structure", [F.issue(.minor, "structure minor"), F.issue(.note, "structure note"),
                                F.issue(.broken, "structure broken")]),
        ])
        #expect(list.issues.map(\.issue.sentence) == [
            "structure broken", "card broken", "sound significant",
            "structure minor", "sound minor 1", "sound minor 2", "card minor"])
        #expect(list.issues.map(\.detector) == ["structure", "checkMedia", "sound", "structure", "sound", "sound", "checkMedia"])
        #expect(list.notes.map(\.issue.sentence) == ["structure note", "sound note"])
        #expect(list.worst == .broken && list.count == 7)
        #expect(list.headline == "7 issues")
        #expect(Set(list.issues.map(\.id) + list.notes.map(\.id)).count == 9, "every row has its own id")
    }

    @Test("notes are apart: never counted, never the worst, never among the issues")
    func notesApart() {
        let list = IssueList(runs: [F.run("sound", [F.issue(.note, "One channel (mono)"), F.issue(.note, "Quiet")])])
        #expect(list.issues.isEmpty && list.notes.count == 2 && list.count < 1 && list.worst == nil)
        #expect(list.headline == "No issues found")
        let one = IssueList(runs: [F.run("sound", [F.issue(.note, "n"), F.issue(.minor, "m")])])
        #expect(one.headline == "1 issue" && one.count == 1 && one.worst == .minor)
    }

    @Test("issues of a run that did not look are not shown (a failed or not-applicable run is not evidence)")
    func onlyLookedRunsSpeak() {
        let list = IssueList(runs: [
            F.run("sound", .failed(reason: "the decode stopped"), [F.issue(.broken, "must not show")]),
            F.run("structure", .notApplicable(reason: "an Avid media half"), [F.issue(.minor, "nor this")]),
        ])
        #expect(list.issues.isEmpty && list.notes.isEmpty && list.count < 1 && list.worst == nil)
        #expect(list.headline == "Could not be checked")
    }

    @Test("the sound letter is the sound run's summary, only when that run looked")
    func summaries() {
        let list = IssueList(runs: [F.run("sound", summary: "B"), F.run("structure")])
        #expect(list.summary(of: "sound") == "B" && list.summary(of: "structure") == nil && list.summary(of: "picture") == nil)
        let failed = IssueList(runs: [F.run("sound", .failed(reason: "x"), summary: "B")])
        #expect(failed.summary(of: "sound") == nil)
    }

    @Test("one answer per detector: a later run of the same detector replaces the earlier one")
    func newestRunPerDetector() {
        let old = F.run("sound", v: 1, [F.issue(.significant, "old finding")], at: F.at)
        let new = F.run("sound", v: 2, [F.issue(.minor, "new finding")], at: F.at.addingTimeInterval(60))
        for runs in [[old, new], [new, old]] {
            let list = IssueList(runs: runs)
            #expect(list.issues.map(\.issue.sentence) == ["new finding"])
            #expect(list.checkedLine == "Checked: sound (v2). Not checked: picture, structure.")
        }
    }

    @Test("where an issue is, as clock times: the first few, then how many more; nothing for an issue with no place")
    func places() {
        func issue(_ seconds: [Double]?) -> MediaIssue {
            MediaIssue(kind: "k", severity: .minor, sentence: "s", whereSeconds: seconds)
        }
        #expect(issue(nil).places() == nil && issue([]).places() == nil)
        // Written as every sentence writes a time (the one clock formatter): to the nearest second.
        #expect(issue([3.5]).places() == "0:04" && issue([3.4]).places() == "0:03")
        #expect(issue([3.5, 61, 722.25]).places() == "0:04, 1:01, 12:02")
        #expect(issue([1, 2, 3, 4, 5, 6, 7]).places(limit: 5) == "0:01, 0:02, 0:03, 0:04, 0:05 and 2 more")
        #expect(issue([.nan, -1, .infinity]).places() == nil, "a time that is not one is not shown")
        #expect(issue([.nan, 60]).places() == "1:00")
        #expect(issue([1e300]).places() != nil, "an absurd time never traps")
    }

    // MARK: Preliminary (§7)

    @Test("today nothing is declared checked: every run, and every row, is preliminary")
    func everythingPreliminaryToday() {
        #expect(IssueDetectors.checkedThrough.isEmpty)
        let list = IssueList(runs: [F.run("structure", [F.issue(.minor, "m"), F.issue(.note, "n")]), F.run("sound")])
        #expect(list.isPreliminary)
        #expect(list.checks.allSatisfy { $0.isPreliminary })
        #expect(list.issues.allSatisfy { $0.isPreliminary } && list.notes.allSatisfy { $0.isPreliminary })
    }

    @Test("a run is checked when its version is at or under the declared one; a newer version is preliminary again")
    func checkedThrough() {
        let declared = ["sound": 2, "structure": 1]
        let runs = [F.run("sound", v: 2, [F.issue(.minor, "s")]), F.run("structure", v: 2, [F.issue(.minor, "t")]),
                    F.run("checkMedia", v: 1, [F.issue(.minor, "c")])]
        let list = IssueList(runs: runs, checkedThrough: declared)
        let byDetector = Dictionary(uniqueKeysWithValues: list.checks.map { ($0.detector, $0.isPreliminary) })
        #expect(byDetector == ["sound": false, "structure": true, "checkMedia": true])
        #expect(list.issues.first { $0.detector == "sound" }?.isPreliminary == false)
        #expect(list.issues.first { $0.detector == "structure" }?.isPreliminary == true)
        #expect(list.isPreliminary, "one preliminary run makes the list preliminary")
        let settled = IssueList(runs: [F.run("sound", v: 1), F.run("structure", v: 1)], checkedThrough: declared)
        #expect(!settled.isPreliminary && settled.checks.allSatisfy { !$0.isPreliminary })
        #expect(IssueDetectors.isPreliminary(F.run("sound", v: 3), checkedThrough: declared))
        #expect(!IssueDetectors.isPreliminary(F.run("sound", v: 2), checkedThrough: declared))
        #expect(IssueDetectors.isPreliminary(F.run("picture", v: 1), checkedThrough: declared))
    }

    @Test("a run that did not look says nothing, so it does not make the list preliminary")
    func onlyLookedRunsArePreliminary() {
        let list = IssueList(runs: [F.run("sound", v: 1), F.run("structure", v: 9, .failed(reason: "x"))],
                             checkedThrough: ["sound": 1])
        #expect(!list.isPreliminary)
    }

    // MARK: Isolation

    @Test("ISOLATION: a kind and a severity a newer build wrote still display — the severity as a note")
    func unknownKindAndSeverity() throws {
        let json = #"{"detector":"picture","version":7,"policy":"v3","outcome":{"state":"looked"},"issues":["#
            + #"{"kind":"picture.future","severity":"catastrophic","sentence":"Something new","evidence":[]},"#
            + #"{"kind":"picture.alsoNew","severity":"minor","sentence":"A known colour","evidence":[]}],"analyzedAt":0}"#
        let run = try JSONDecoder().decode(DetectorRun.self, from: Data(json.utf8))
        let list = IssueList(runs: [run])
        #expect(list.issues.map(\.issue.kind) == ["picture.alsoNew"] && list.notes.map(\.issue.kind) == ["picture.future"])
        #expect(list.notes.first?.issue.sentence == "Something new")
        #expect(list.count == 1 && list.worst == .minor)
        #expect(list.checkedLine == "Checked: picture (v7). Not checked: sound, structure.")
    }

    @Test("ISOLATION: an outcome a newer build wrote reads as could-not-check; a detector this build never heard of is still named")
    func unknownOutcomeAndDetector() throws {
        let json = #"{"detector":"lipSync","version":1,"policy":"n1","outcome":{"state":"deferred"},"issues":[],"analyzedAt":0}"#
        let run = try JSONDecoder().decode(DetectorRun.self, from: Data(json.utf8))
        let list = IssueList(runs: [run, F.run("structure")])
        #expect(list.checkedLine == "Checked: structure (v2). Could not check: lipSync (unknown outcome: deferred)."
                + " Not checked: picture, sound.")
        #expect(list.headline == "No issues found \u{00B7} lipSync could not be checked")
    }

    @Test("ISOLATION: poisoned runs — empty names, empty sentences, absurd versions — never trap")
    func poisonedRuns() {
        let runs = [F.run("", v: Int.min, policy: "", [F.issue(.broken, "", kind: "")]),
                    F.run("sound", v: Int.max, .notApplicable(reason: "")),
                    F.run("structure", v: 0, .failed(reason: ""))]
        let list = IssueList(runs: runs)
        #expect(list.count == 1 && list.worst == .broken)
        #expect(!list.checkedLine.isEmpty && list.headline == "1 issue")
    }
}
