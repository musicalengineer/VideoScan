// IssueRunNeedTests.swift — Issues stage 3, the pure half (docs/design/
// issues.md §6): when a detector must look at a content again
// (`IssueRunNeed.need`), how many attempts a replacing row carries
// (`IssueRunNeed.attempts`), what a run stores (`CatalogRow.IssueRunColumns`:
// worst / issue_count / summary derived from the run, never passed), and what
// a stored row reads back as (`IssueRunReading.decoded`: a row this build
// cannot read still DISPLAYS, as a failed run that is analyzed again).
// Table-driven; no storage. Synthetic digests and sentences only.
// Suites: IssueRunNeedTests · IssueRunColumnsTests

import Foundation
import Testing
@testable import VideoScanCore

@Suite("IssueRunNeed — when a detector looks again, and the attempts a replacing row carries")
struct IssueRunNeedTests {

    private static func stored(_ version: Int, _ outcome: String, _ attempts: Int) -> IssueRunNeed.Stored {
        IssueRunNeed.Stored(version: version, outcome: outcome, attempts: attempts)
    }

    /// (stored row, the build's detector version, need?, why)
    static let needTable: [(IssueRunNeed.Stored?, Int, Bool, String)] = [
        (nil, 1, true, "no row: never looked at"),
        (nil, 7, true, "no row at any version"),
        (stored(1, "looked", 1), 2, true, "stored version lower"),
        (stored(1, "notApplicable", 1), 2, true, "a lower version's 'not applicable' is asked again"),
        (stored(1, "failed", 3), 2, true, "a lower version that gave up is asked again by the new one"),
        (stored(2, "looked", 1), 2, false, "looked at this version"),
        (stored(2, "notApplicable", 1), 2, false, "not applicable at this version"),
        (stored(2, "failed", 1), 2, true, "failed once at this version"),
        (stored(2, "failed", 2), 2, true, "failed twice at this version"),
        (stored(2, "failed", 3), 2, false, "failed three times at this version: given up"),
        (stored(2, "failed", 9), 2, false, "past the limit"),
        (stored(3, "looked", 1), 2, false, "a NEWER build's row is never redone by an older build"),
        (stored(3, "failed", 1), 2, false, "a newer build's failure is not this version's to retry"),
        (stored(2, "looked", 3), 2, false, "looked on the third try: done"),
        (stored(2, "some-future-word", 1), 2, false, "an outcome word this build does not know, at this version, is left alone"),
    ]

    @Test("need: no row; or the stored version is lower; or failed with fewer than 3 attempts at this version")
    func need() {
        for (stored, current, expected, why) in Self.needTable {
            #expect(IssueRunNeed.need(stored: stored, currentVersion: current) == expected, "\(why)")
        }
        #expect(IssueRunNeed.attemptLimit == 3)
    }

    /// (stored row, the new run's version, attempts the new row carries, why)
    static let attemptsTable: [(IssueRunNeed.Stored?, Int, Int, String)] = [
        (nil, 1, 1, "first row"),
        (stored(1, "failed", 1), 1, 2, "a failed run at the same version: one more"),
        (stored(1, "failed", 2), 1, 3, "and again"),
        (stored(1, "failed", 3), 1, 4, "the count keeps the truth past the limit"),
        (stored(1, "looked", 1), 1, 1, "the stored run was not a failure: reset"),
        (stored(1, "notApplicable", 4), 1, 1, "not applicable is not a failure: reset"),
        (stored(1, "failed", 2), 2, 1, "another version: reset"),
        (stored(1, "looked", 5), 2, 1, "another version: reset"),
        (stored(1, "failed", Int.max), 1, Int.max, "Codex #406 F2: at the integer limit the count saturates — it never traps"),
        (stored(1, "failed", Int.max - 1), 1, Int.max, "one below the limit"),
    ]

    @Test("attempts: incremented when the stored row is a failed run at the same detector version, else reset to 1")
    func attempts() {
        for (stored, version, expected, why) in Self.attemptsTable {
            #expect(IssueRunNeed.attempts(replacing: stored, withVersion: version) == expected, "\(why)")
        }
    }

    /// THE ONE REPLACEMENT RULE, for the catalog door and the session keeper
    /// alike. (stored version, stored is a failure or unreadable)?, new
    /// version, new is a failure → what happens.
    static let replacementTable: [((Int, Bool)?, Int, Bool, IssueRunNeed.Replacement, String)] = [
        (nil, 2, false, .store, "nothing held"),
        (nil, 2, true, .store, "nothing held: a failure is recorded (it counts an attempt)"),
        ((2, false), 2, false, .store, "a fresh look replaces a look"),
        ((2, true), 2, false, .store, "a look replaces a failure"),
        ((2, true), 2, true, .store, "a failure replaces a failure (the attempts climb)"),
        ((2, false), 2, true, .keepEarlier, "a failure never replaces a good answer of the same version"),
        ((1, false), 2, true, .store, "a NEWER version's failure is recorded even over an older good answer — else it would be retried for ever"),
        ((1, true), 2, true, .store, "newer version"),
        ((1, false), 2, false, .store, "newer version"),
        ((3, false), 2, false, .olderVersion, "an older detector never replaces a newer answer"),
        ((3, true), 2, true, .olderVersion, "nor a newer failure"),
        ((3, false), 2, true, .olderVersion, "nor with a failure"),
    ]

    @Test("replacement: a failed run is kept out only by a good answer of the SAME version; an older detector never replaces a newer row; everything else is stored")
    func replacement() {
        for (stored, version, failed, expected, why) in Self.replacementTable {
            // The failed / good table, as standings (a good answer here is `.measured`).
            let held: IssueRunNeed.Standing = stored?.1 == true ? .failed : .measured
            #expect(IssueRunNeed.replacement(storedVersion: stored?.0, stored: held, newVersion: version,
                                             new: failed ? .failed : .measured) == expected, "\(why)")
        }
    }

    @Test("Codex #420-2: at the same version a run never replaces one that says MORE about the bytes; a newer version always may", arguments: [
        (IssueRunNeed.Standing.measured, IssueRunNeed.Standing.notMeasured, IssueRunNeed.Replacement.keepEarlier),
        (.measured, .failed, .keepEarlier), (.notMeasured, .failed, .keepEarlier),
        (.notMeasured, .measured, .store), (.failed, .notMeasured, .store), (.failed, .failed, .store),
        (.measured, .measured, .store), (.notMeasured, .notMeasured, .store),
    ])
    func standing(held: IssueRunNeed.Standing, new: IssueRunNeed.Standing, expected: IssueRunNeed.Replacement) {
        #expect(IssueRunNeed.replacement(storedVersion: 2, stored: held, newVersion: 2, new: new) == expected)
        #expect(IssueRunNeed.replacement(storedVersion: 1, stored: held, newVersion: 2, new: new) == .store, "a newer version")
        #expect(IssueRunNeed.Standing(outcomeState: "looked", detector: "sound") == .measured
                && IssueRunNeed.Standing(outcomeState: "looked", detector: "structure") == .notMeasured   // path-dependent (#423-1)
                && IssueRunNeed.Standing(outcomeState: "failed", detector: "sound") == .failed
                && IssueRunNeed.Standing(outcomeState: "notApplicable", detector: "sound") == .notMeasured)
        // Verify reads the record's report card, which can change for the same bytes: a look is no stronger than a non-look.
        #expect(IssueRunNeed.Standing(outcomeState: "looked", detector: "checkMedia") == .notMeasured)
    }

    @Test("the rule and the count agree: three failures at one version, and the fourth look is not asked for")
    func threeFailuresThenGiveUp() {
        var row: IssueRunNeed.Stored?
        var looks = 0
        while IssueRunNeed.need(stored: row, currentVersion: 4), looks < 10 {
            row = IssueRunNeed.Stored(version: 4, outcome: "failed", attempts: IssueRunNeed.attempts(replacing: row, withVersion: 4))
            looks += 1
        }
        #expect(looks == 3)
        #expect(row?.attempts == 3)
        #expect(IssueRunNeed.need(stored: row, currentVersion: 5), "a new detector version starts again")
    }
}

@Suite("IssueRunColumns — what a run stores is derived from the run; what is stored reads back, and an unreadable row still displays")
struct IssueRunColumnsTests {

    static let at = Date(timeIntervalSince1970: 1_796_000_000.25)
    static func hex(_ n: Int) -> String { String(format: "%064x", n) }

    static func issue(_ severity: IssueSeverity, _ kind: String = "structure.test") -> MediaIssue {
        MediaIssue(kind: kind, severity: severity, sentence: "A synthetic sentence about \(kind)",
                   evidence: [IssueEvidence(label: "Length", value: "19:27")], whereSeconds: [1.5, 62], fix: severity == .minor ? "Balance Audio" : nil)
    }

    static func run(_ severities: [IssueSeverity], detector: String = "structure", version: Int = 2,
                    outcome: DetectorRun.Outcome = .looked, summary: String? = nil) -> DetectorRun {
        DetectorRun(detector: detector, version: version, policy: "v2", outcome: outcome, summary: summary,
                    issues: severities.map { issue($0) }, analyzedAt: at)
    }

    private static func reading(_ c: CatalogRow.IssueRunColumns, attempts: Int = 1) -> CatalogRow.IssueRunReading {
        CatalogRow.IssueRunReading(digest: c.digest, detector: c.detector, detectorVersion: c.detectorVersion, policy: c.policy,
                                   outcome: c.outcome, worst: c.worst, issueCount: c.issueCount, summary: c.summary,
                                   attempts: attempts, report: c.report, analyzedAt: c.analyzedAt)
    }

    @Test("worst, issue_count and summary come from the run: notes are not counted and are never the worst")
    func derived() throws {
        let c = try CatalogRow.IssueRunColumns(run: Self.run([.note, .minor, .significant, .note], summary: "B"), digest: Self.hex(1).uppercased())
        #expect(c.digest == Self.hex(1), "the key is the lowercase digest")
        #expect(c.detector == "structure")
        #expect(c.detectorVersion == 2)
        #expect(c.policy == "v2")
        #expect(c.outcome == "looked")
        #expect(c.worst == "significant")
        #expect(c.issueCount == 2)
        #expect(c.summary == "B")
        #expect(c.analyzedAt == 1_796_000_000, "whole unix seconds, rounded down")
    }

    @Test("every outcome and every worst the table's CHECKs allow, and nothing else, is produced")
    func checkedWords() throws {
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([]), digest: Self.hex(1)).worst == nil)
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([.note, .note]), digest: Self.hex(1)).worst == nil, "notes alone: no issue")
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([.note, .note]), digest: Self.hex(1)).issueCount == 0)
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([.minor]), digest: Self.hex(1)).worst == "minor")
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([.broken, .minor]), digest: Self.hex(1)).worst == "broken")
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([], outcome: .notApplicable(reason: "no picture or sound")), digest: Self.hex(1)).outcome == "notApplicable")
        #expect(try CatalogRow.IssueRunColumns(run: Self.run([], outcome: .failed(reason: "timed out")), digest: Self.hex(1)).outcome == "failed")
    }

    @Test("a run the table cannot hold is refused in words before any SQL: no detector name, a version under 1, a number JSON cannot carry")
    func unstorable() {
        func words(_ run: DetectorRun) -> String? {
            do { _ = try CatalogRow.IssueRunColumns(run: run, digest: Self.hex(1)); return nil } catch { return String(describing: error) }
        }
        #expect(words(Self.run([])) == nil)
        #expect(words(Self.run([], detector: "  "))?.contains("no detector name") == true)
        #expect(words(Self.run([], version: 0))?.contains("version 0") == true)
        var bad = Self.run([.minor])
        bad.issues[0].whereSeconds = [.nan]
        #expect(words(bad)?.contains("could not be written as JSON") == true)
    }

    // MARK: Codex cycle #406

    /// F1: GRDB binds text NUL-terminated, so a value with an embedded NUL
    /// reached SQL cut short: a digest `d + "\0x"` addressed d's row, and a
    /// detector "sound\0other" overwrote "sound". The run is refused before
    /// any SQL — and so is any digest that is not a whole-file SHA-256.
    @Test("Codex #406 F1: an embedded NUL in the digest, detector, policy or summary, and a digest that is not 64 hex characters, are refused in words; a NUL inside a sentence is JSON's to carry and round-trips")
    func codex406ValuesTheBindingCannotKeepWholeAreRefused() throws {
        func words(_ run: DetectorRun, _ digest: String = Self.hex(1)) -> String? {
            do { _ = try CatalogRow.IssueRunColumns(run: run, digest: digest); return nil } catch { return String(describing: error) }
        }
        #expect(words(Self.run([]), Self.hex(1) + "\u{0}missing")?.contains("is not a whole-file SHA-256") == true)
        #expect(words(Self.run([]), "abc")?.contains("is not a whole-file SHA-256") == true)
        #expect(words(Self.run([]), "")?.contains("is not a whole-file SHA-256") == true)
        #expect(words(Self.run([]), String(Self.hex(1).dropLast()) + "g")?.contains("is not a whole-file SHA-256") == true)
        #expect(words(Self.run([]), "sha256:" + Self.hex(1))?.contains("is not a whole-file SHA-256") == true)
        #expect(words(Self.run([]), Self.hex(0xabc).uppercased()) == nil, "letter case is not identity")
        #expect(words(Self.run([], detector: "sound\u{0}other"))?.contains("NUL") == true)
        #expect(words(Self.run([], summary: "B\u{0}C"))?.contains("NUL") == true)
        var policy = Self.run([])
        policy.policy = "v2\u{0}x"
        #expect(words(policy)?.contains("NUL") == true)
        var sentence = Self.run([.minor])
        sentence.issues[0].sentence = "ends at 19:27\u{0}and more"
        let stored = try CatalogRow.IssueRunColumns(run: sentence, digest: Self.hex(1))
        #expect(!stored.report.utf8.contains(0), "JSON escapes it: the report text binds whole")
        #expect(Self.reading(stored).decoded(using: JSONDecoder()).run == sentence)
    }

    @Test("TRUTH: the stored report reads back as the run that was written, to the last field (sub-second date included)")
    func roundTrip() throws {
        let runs = [Self.run([.note, .minor, .broken], summary: "C"), Self.run([], outcome: .notApplicable(reason: "audio-only: structure check only")),
                    Self.run([], detector: "sound", version: 3, outcome: .failed(reason: "the decode stopped early"))]
        let decoder = JSONDecoder()
        for run in runs {
            let read = Self.reading(try CatalogRow.IssueRunColumns(run: run, digest: Self.hex(2)), attempts: 2).decoded(using: decoder)
            #expect(read.readable)
            #expect(read.run == run)
            #expect(read.attempts == 2)
            #expect(read.stored == IssueRunNeed.Stored(version: run.version, outcome: run.outcome.state, attempts: 2))
        }
    }

    @Test("ISOLATION: a report that is not JSON, is JSON of another shape, or names another detector or version still DISPLAYS — as a failed run, counted against its attempts, to be analyzed again — and never throws")
    func unreadableReports() throws {
        var c = try CatalogRow.IssueRunColumns(run: Self.run([.broken], summary: "C"), digest: Self.hex(3))
        let good = c.report
        let poisons = ["", "not json", "{", "[]", "{\"detector\":\"structure\"}", "null",
                       good.replacingOccurrences(of: "\"detector\":\"structure\"", with: "\"detector\":\"sound\""),
                       good.replacingOccurrences(of: "\"version\":2", with: "\"version\":9")]
        let decoder = JSONDecoder()
        for poison in poisons {
            c.report = poison
            let read = Self.reading(c, attempts: 1).decoded(using: decoder)
            #expect(!read.readable, "\(poison.prefix(40))")
            #expect(read.run.detector == "structure")
            #expect(read.run.version == 2)
            #expect(read.run.policy == "v2")
            #expect(read.run.outcome == .failed(reason: CatalogRow.IssueRunReading.unreadableReason))
            #expect(read.run.issues.isEmpty, "a row that cannot be read never shows 'no issues' as a verdict, nor invents one")
            #expect(read.run.analyzedAt == Date(timeIntervalSince1970: 1_796_000_000))
            #expect(read.stored.outcome == "failed")
            #expect(IssueRunNeed.need(stored: read.stored, currentVersion: 2), "it is analyzed again")
        }
    }

    /// Found while building the store (2026-11-30): a row whose columns say
    /// "looked, on the third attempt" and whose report is then unreadable
    /// was read as "failed 3 times" — given up, never repaired. The attempts
    /// of a look that SUCCEEDED are not failures of this version.
    @Test("an unreadable row whose stored outcome was NOT a failure has used none of its version's attempts — it is analyzed again whatever its attempts column says; one that WAS a failure keeps its count")
    func anUnreadableRowIsAskedForAgainUnlessItReallyFailedThreeTimes() throws {
        var c = try CatalogRow.IssueRunColumns(run: Self.run([.broken]), digest: Self.hex(5))
        c.report = "not json"
        let decoder = JSONDecoder()
        let looked = Self.reading(c, attempts: 3).decoded(using: decoder)
        #expect(!looked.readable)
        #expect(looked.stored == IssueRunNeed.Stored(version: 2, outcome: "failed", attempts: 0))
        #expect(IssueRunNeed.need(stored: looked.stored, currentVersion: 2), "a look that succeeded on its third try, then was poisoned, is redone")
        c.outcome = "notApplicable"
        #expect(IssueRunNeed.need(stored: Self.reading(c, attempts: 7).decoded(using: decoder).stored, currentVersion: 2))
        c.outcome = "failed"
        let failed = Self.reading(c, attempts: 3).decoded(using: decoder)
        #expect(failed.stored == IssueRunNeed.Stored(version: 2, outcome: "failed", attempts: 3))
        #expect(!IssueRunNeed.need(stored: failed.stored, currentVersion: 2), "three real failures at this version: given up")
        #expect(IssueRunNeed.need(stored: Self.reading(c, attempts: 2).decoded(using: decoder).stored, currentVersion: 2))
    }

    @Test("a NEWER build's row displays: an unknown detector name, an unknown severity (a note here), an unknown outcome (failed here), unknown JSON members")
    func aNewerBuildsRowDisplays() throws {
        let report = #"{"analyzedAt":0,"detector":"picture","futureMember":{"x":1},"issues":[{"evidence":[],"kind":"picture.future","#
            + #""sentence":"Something new","severity":"catastrophic"}],"outcome":{"state":"deferred"},"policy":"v9","version":4}"#
        let reading = CatalogRow.IssueRunReading(digest: Self.hex(4), detector: "picture", detectorVersion: 4, policy: "v9", outcome: "looked",
                                                 worst: nil, issueCount: 0, summary: nil, attempts: 1, report: report, analyzedAt: 978_307_200)
        let read = reading.decoded(using: JSONDecoder())
        #expect(read.readable)
        #expect(read.run.detector == "picture")
        #expect(read.run.issues.map(\.severity) == [.note])
        #expect(read.run.issues.map(\.sentence) == ["Something new"])
        #expect(read.run.outcome == .failed(reason: "unknown outcome: deferred"))
    }
}

// MARK: - REVIEW 2026-11-30 (reviewer agent) — RED on 6523bc695

/// Pins CatalogIssueRunRows.swift:145 (`unreadableReason`) and :157-164
/// (`decoded`): the stand-in's words promise "it will be analyzed again" for
/// every unreadable row, but `IssueRunNeed.need` says NO for two of them — a
/// row that really failed three times at this version, and a row a NEWER
/// detector version wrote. A shown sentence about what will happen must be
/// what the rule will do (CLAUDE.md rule 1).
@Suite("REVIEW: an unreadable row never promises a re-analysis the need rule will not ask for")
struct IssueRunUnreadableWordsReviewTests {

    private static func poisoned(version: Int, outcome: String, attempts: Int) -> CatalogRow.IssueRunDecoded {
        CatalogRow.IssueRunReading(digest: String(format: "%064x", 6), detector: "structure", detectorVersion: version, policy: "v2",
                                   outcome: outcome, worst: nil, issueCount: 0, summary: nil, attempts: attempts,
                                   report: "not json", analyzedAt: 1_796_000_000)
            .decoded(using: JSONDecoder())
    }

    private static func promisesAnotherLook(_ read: CatalogRow.IssueRunDecoded) -> Bool {
        guard case .failed(let reason) = read.run.outcome else { return false }
        return reason.contains("eligible to be checked again") || reason.contains("will be analyzed again")
    }

    @Test("the words promise a new look exactly where the rule asks for one: unreadableWords follows IssueRunNeed.need")
    func theWordsFollowTheRule() {
        let again = Self.poisoned(version: 2, outcome: "looked", attempts: 3)
        #expect(CatalogRow.IssueRunReading.unreadableReason == "the stored result could not be read")
        // Codex #417-10: "eligible" and how — never a promise that anything will run.
        let eligible = "the stored result could not be read; eligible to be checked again "
            + "(Analyze \u{25B8} Issues \u{25B8} Run now, or Check for Issues)"
        #expect(CatalogRow.IssueRunReading.unreadableWords(stored: again.stored, currentVersion: 2) == eligible)
        #expect(CatalogRow.IssueRunReading.unreadableWords(stored: again.stored, currentVersion: 2, cannotStore: "a viewer session")
                == "the stored result could not be read; a new check cannot be stored in this session (a viewer session)")
        let givenUp = Self.poisoned(version: 2, outcome: "failed", attempts: 3)
        #expect(CatalogRow.IssueRunReading.unreadableWords(stored: givenUp.stored, currentVersion: 2) == "the stored result could not be read")
        #expect(CatalogRow.IssueRunReading.unreadableWords(stored: givenUp.stored, currentVersion: 3) == eligible,
                "a new detector version starts again")
        #expect(CatalogRow.IssueRunReading.unreadableWords(stored: givenUp.stored, currentVersion: 2, cannotStore: "held")
                == "the stored result could not be read", "not due: nothing to say about storing")
        let newer = Self.poisoned(version: 9, outcome: "looked", attempts: 1)
        #expect(CatalogRow.IssueRunReading.unreadableWords(stored: newer.stored, currentVersion: 2) == "the stored result could not be read")
    }

    @Test("failed three times at this version, then poisoned: the rule has given up, so the words must not say it will be analyzed again")
    func givenUpAtThisVersion() {
        let read = Self.poisoned(version: 2, outcome: "failed", attempts: 3)
        #expect(!read.readable)
        #expect(!IssueRunNeed.need(stored: read.stored, currentVersion: 2), "the rule: three failures at this version, no fourth look")
        #expect(!Self.promisesAnotherLook(read), "shown: '\(read.run.outcome)' — but nothing will analyze it again at this version")
    }

    @Test("a NEWER detector version's row this build cannot read: this build never redoes it, so the words must not say it will")
    func writtenByANewerVersion() {
        let read = Self.poisoned(version: 9, outcome: "looked", attempts: 1)
        #expect(!read.readable)
        #expect(!IssueRunNeed.need(stored: read.stored, currentVersion: 2), "the rule: a higher version is never redone by an older build")
        #expect(!Self.promisesAnotherLook(read), "shown: '\(read.run.outcome)' — but this build will not analyze it again")
    }
}
