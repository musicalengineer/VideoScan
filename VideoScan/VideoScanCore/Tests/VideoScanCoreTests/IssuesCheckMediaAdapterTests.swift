// IssuesCheckMediaAdapterTests.swift — the `checkMedia` detector of Issues:
// a stored Check Media report card read as a DetectorRun (docs/design/
// issues.md §4). The card's own words, never re-derived: each Problem row is
// significant — broken where the card says the file cannot be opened, played
// or read — each Warning row is minor; OK and not-run rows are not issues.

import Foundation
import Testing
@testable import VideoScanCore

enum IssuesCard {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func card(_ checks: [MediaCheck], tier: MediaReportCard.Tier = .full, size: Int64 = 1_000,
                     headline: String = "A headline") -> MediaReportCard {
        MediaReportCard(tier: tier, checkedAt: at, fileSizeBytes: size, headline: headline, checks: checks)
    }

    static let ok = MediaCheck(kind: .decode, verdict: .ok, sentence: "Every frame decoded cleanly.")
    static let frozen = MediaCheck(kind: .freeze, verdict: .warning,
                                   sentence: "The picture is frozen for 62 % of its length.",
                                   evidence: [MediaEvidence("Stretches", "14"), MediaEvidence("Total", "6:12")],
                                   fix: "Watch the frozen stretches; a tape dropout or a stuck encoder looks like this.")
    static let repeats = MediaCheck(kind: .distinctFrames, verdict: .problem,
                                    sentence: "Only 1 frame in 4 is new: the rest are repeats.",
                                    evidence: [MediaEvidence("New frames", "25 %")], fix: "Look for the original.")
    static let unopenable = MediaCheck(kind: .truncation, verdict: .problem,
                                       sentence: "It can't be opened: moov atom not found.",
                                       evidence: [MediaEvidence("File size", "1.2 GB")], fix: "Look for another copy.")
}

struct IssuesCheckMediaAdapterTests {
    typealias C = IssuesCard

    @Test("the run is stamped checkMedia v1, with the card's tier as its policy, its time, and its verdict word")
    func stamp() {
        let run = CheckMediaIssueAdapter.run(C.card([C.ok, C.frozen]))
        #expect(run.detector == "checkMedia" && run.version == 1 && run.policy == "full")
        #expect(run.outcome == .looked && run.analyzedAt == C.at && run.summary == "Warning")
        #expect(CheckMediaIssueAdapter.run(C.card([C.ok], tier: .quick)).policy == "quick")
        #expect(CheckMediaIssueAdapter.version == 1 && CheckMediaIssueAdapter.name == "checkMedia")
    }

    @Test("a Problem row is significant, a Warning row is minor; OK and not-run rows are not issues")
    func severities() {
        let notRun = MediaCheck.notRun(.sound, because: "the sound pass did not run")
        let run = CheckMediaIssueAdapter.run(C.card([C.ok, C.frozen, notRun, C.repeats]))
        #expect(run.issues.map(\.kind) == ["checkMedia.distinctFrames", "checkMedia.freeze"], "worst first")
        #expect(run.issues.map(\.severity) == [.significant, .minor])
        #expect(run.worst == .significant && run.issueCount == 2)
        let clean = CheckMediaIssueAdapter.run(C.card([C.ok, notRun]))
        #expect(clean.outcome == .looked && clean.issues.isEmpty && clean.summary == "OK")
    }

    @Test("TRUTH: the card's own words — sentence, evidence and fix are carried unchanged")
    func cardsOwnWords() {
        let run = CheckMediaIssueAdapter.run(C.card([C.frozen, C.repeats]))
        for (issue, check) in zip(run.issues, [C.repeats, C.frozen]) {
            #expect(issue.sentence == check.sentence)
            #expect(issue.evidence == check.evidence.map { IssueEvidence(label: $0.label, value: $0.value) })
            #expect(issue.fix == check.fix)
            #expect(issue.whereSeconds == nil)
        }
        let noFix = MediaCheck(kind: .black, verdict: .warning, sentence: "The picture is black for 55 % of its length.")
        #expect(CheckMediaIssueAdapter.run(C.card([noFix])).issues.first?.fix == nil, "an empty fix is no fix")
    }

    @Test("broken only where the card says the file cannot be opened, played or read", arguments: [
        ("It can't be opened: moov atom not found.", true),
        ("It can\u{2019}t be opened: the header is missing.", true),
        ("The file cannot be played: no decoder knows this picture.", true),
        ("This file can't be read past its first minute.", true),
        ("The file stops before its last frame \u{2014} it was cut short.", false),
        ("Only 1 frame in 4 is new: the rest are repeats.", false),
        ("The picture is black the whole way through.", false),
    ])
    func brokenWhenItCannotBeUsed(sentence: String, broken: Bool) {
        let problem = MediaCheck(kind: .truncation, verdict: .problem, sentence: sentence)
        #expect(CheckMediaIssueAdapter.run(C.card([problem])).issues.map(\.severity) == [broken ? .broken : .significant])
        // The same words on a Warning row stay a warning: only a Problem can be broken.
        let warning = MediaCheck(kind: .truncation, verdict: .warning, sentence: sentence)
        #expect(CheckMediaIssueAdapter.run(C.card([warning])).issues.map(\.severity) == [.minor])
    }

    @Test("the card Check Media writes for a file it cannot open is one broken issue")
    func unopenableCard() {
        let rows = MediaCheckKind.allCases.map { kind in
            kind == .truncation ? C.unopenable : MediaCheck.notRun(kind, because: "the file can't be opened")
        }
        let run = CheckMediaIssueAdapter.run(C.card(rows, tier: .quick, headline: "Can't be opened: moov atom not found."))
        #expect(run.outcome == .looked && run.issues.count == 1 && run.worst == .broken && run.summary == "Problem")
        #expect(run.issues[0].kind == "checkMedia.truncation" && run.issues[0].sentence == C.unopenable.sentence)
    }

    @Test("a card whose every row did not run is FAILED (nothing was looked at), never 'no issues'")
    func nothingRan() {
        let rows = [MediaCheck.notRun(.decode, because: "ffmpeg not found"), .notRun(.sound, because: "ffmpeg not found")]
        let run = CheckMediaIssueAdapter.run(C.card(rows))
        #expect(run.outcome == .failed(reason: "the report card's checks did not run"))
        #expect(run.issues.isEmpty && run.summary == nil)
        #expect(CheckMediaIssueAdapter.run(C.card([])).outcome == .failed(reason: "the report card's checks did not run"))
    }

    @Test("TRUTH: a card for a file of another size is not this file's card: not applicable, no issue")
    func staleCard() {
        let card = C.card([C.repeats], size: 1_000)
        #expect(CheckMediaIssueAdapter.run(card, fileSizeBytes: 1_000).issues.count == 1)
        #expect(CheckMediaIssueAdapter.run(card).issues.count == 1, "no size given: the caller vouches for the card")
        let stale = CheckMediaIssueAdapter.run(card, fileSizeBytes: 1_001)
        #expect(stale.outcome == .notApplicable(reason: "the stored report card is for a file of another size"))
        #expect(stale.issues.isEmpty && stale.summary == nil)
    }

    @Test("REVIEW 3: a path in a card's words never reaches an issue; a slash that is not a path is left alone")
    func noPathFromACard() {
        let unopenable = MediaCheck(kind: .truncation, verdict: .problem,
                                    sentence: "It can't be opened: /Volumes/Synthetic/1998 Christmas/clip.mkv: End of file.",
                                    evidence: [MediaEvidence("Example", "/Volumes/Synthetic/1998 Christmas/clip.mkv: End of file")],
                                    fix: "Look for another copy of ~/Movies/Old Tapes/clip.mkv: it may be whole.")
        let issue = CheckMediaIssueAdapter.run(C.card([unopenable])).issues[0]
        #expect(issue.sentence == "It can't be opened: End of file." && issue.severity == .broken)
        for text in [issue.sentence, issue.fix ?? ""] + issue.evidence.map(\.value) {
            #expect(!text.contains("/") && !text.contains("Synthetic") && !text.contains("clip"), "\(text)")
        }
        let rate = MediaCheck(kind: .frameRate, verdict: .warning, sentence: "Stored at 30000/1001 frames a second, played at 25/1.",
                              evidence: [MediaEvidence("Stored", "30000/1001")], fix: "Re-wrap at 30000/1001.")
        let kept = CheckMediaIssueAdapter.run(C.card([rate])).issues[0]
        #expect(kept.sentence == rate.sentence && kept.fix == rate.fix && kept.evidence.map(\.value) == ["30000/1001"])
    }

    // MARK: Isolation

    @Test("ISOLATION: poisoned card JSON is FAILED, never a crash and never 'no issues'", arguments: [
        "", "not json", "{}", "[]", #"{"tier":"full"}"#,
        // A check kind a newer build wrote: the whole card cannot be read here.
        #"{"tier":"full","checkedAt":0,"fileSizeBytes":1,"headline":"h","checks":[{"kind":"futureCheck","verdict":{"ok":{}},"sentence":"s","evidence":[],"fix":""}]}"#,
    ])
    func poisonedJSON(text: String) {
        let run = CheckMediaIssueAdapter.run(cardJSON: Data(text.utf8), now: C.at)
        #expect(run.outcome == .failed(reason: "the stored report card could not be read"))
        #expect(run.detector == "checkMedia" && run.version == 1 && run.issues.isEmpty && run.analyzedAt == C.at)
    }

    @Test("a stored card's JSON reads the same as the card itself")
    func storedJSON() throws {
        let card = C.card([C.ok, C.frozen, C.repeats])
        let run = CheckMediaIssueAdapter.run(cardJSON: try JSONEncoder().encode(card), fileSizeBytes: 1_000,
                                             now: Date(timeIntervalSince1970: 5))
        #expect(run == CheckMediaIssueAdapter.run(card))
        #expect(try JSONDecoder().decode(DetectorRun.self, from: try JSONEncoder().encode(run)) == run)
    }

    @Test("every kind of check maps to its own issue kind")
    func everyKind() {
        for kind in MediaCheckKind.allCases {
            let run = CheckMediaIssueAdapter.run(C.card([MediaCheck(kind: kind, verdict: .warning, sentence: "s")]))
            #expect(run.issues.map(\.kind) == ["checkMedia.\(kind.rawValue)"])
        }
    }
}
