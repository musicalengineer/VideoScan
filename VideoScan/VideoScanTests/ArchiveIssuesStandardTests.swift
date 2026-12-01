// ArchiveIssuesStandardTests.swift
// One Issues standard for every path to the archive (DECISIONS 2026-11-30):
// ArchiveReadiness's ONE issues standing, and what the Archive Angel does
// with it — the cleaner-copy floor, the evidence words, the copy order, the
// "Worth a look, never Ready" class rule, the policy switch.
//
//   LOGIC      the standing table (none / minor / flawed / partly checked /
//              not checked / unknown); every row of the ruling across byte
//              duplicates, footage groups (Likely and Possible) and a name-
//              and-length lookalike
//   TRUTH      every evidence line carries the stored issues' sentences
//              unchanged; "preliminary" is said
//   ISOLATION  unknown store, unreadable / failed rows, a cleaner copy that is
//              offline or not itself recommendable — never a rejection on
//              unknown, and an offline cleaner copy keeps the flawed one
//              (Worth a look, "a cleaner copy exists on <volume>, not connected")
//   SCALE      100,000 candidates with standings through markCleanerCopies +
//              select inside the scorer's existing 4 s Debug budget
//
// Synthetic names and sentences only. No media, no catalog, no disk.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

enum IssuesStandardFixture {
    typealias Standing = ArchiveReadiness.IssuesStanding
    static let when = Date(timeIntervalSince1970: 1_800_000_000)

    static let minorA = "Brief silence: 3 s in all, in 2 places"
    static let minorB = "Repeated frames: 4 in a row at 0:12"
    static let significant = "Cut short: the file stops at 19:27 of the 24:00 it states"
    static let broken = "The header could not be read: the file is damaged"
    static let oneSided = "Left channel only: the right channel is silent"

    static func issue(_ severity: IssueSeverity, _ sentence: String, fix: String? = nil) -> MediaIssue {
        MediaIssue(kind: "test.\(severity.rawValue)", severity: severity, sentence: sentence,
                   evidence: [IssueEvidence(label: "Test", value: "1")], fix: fix)
    }

    static func run(_ detector: String = IssueDetectors.structure, _ issues: [MediaIssue] = [],
                    outcome: DetectorRun.Outcome = .looked) -> DetectorRun {
        DetectorRun(detector: detector, version: 2, policy: "v2", outcome: outcome, issues: issues, analyzedAt: when)
    }

    /// The structure detector's run with these issues.
    static func run(_ issues: [MediaIssue]) -> DetectorRun { run(IssueDetectors.structure, issues) }

    static func standing(_ runs: [DetectorRun], known: Bool = true) -> Standing {
        ArchiveReadiness.issuesStanding(list: IssueList(runs: runs), known: known)
    }

    static var clean: Standing { standing([run(), run(IssueDetectors.sound)]) }
    static var minor: Standing { standing([run([issue(.minor, minorA)]), run(IssueDetectors.sound)]) }
    static var flawedSignificant: Standing { standing([run([issue(.significant, significant)])]) }
    static var flawedBroken: Standing { standing([run([issue(.broken, broken)])]) }
    static var oneSidedSignificant: Standing {
        standing([run(IssueDetectors.sound, [issue(.significant, oneSided, fix: "Balance Audio")])])
    }

    /// A candidate the built-in rules call Ready when it is clean: ★★★, dated, 10 min, online.
    static func candidate(_ name: String, issues: Standing = .notChecked, group: UUID? = nil,
                          footage: UUID? = nil, rank: Int? = nil, confidence: FootageConfidence? = nil,
                          online: Bool = true, volume: String = "Vol", stars: Int = 3,
                          disposition: MediaDisposition = .unreviewed) -> ArchiveAngelCandidate {
        var c = ArchiveAngelCandidate(filename: name, fullPath: "/Volumes/\(volume)/\(name)", durationSeconds: 600,
                                      starRating: stars, mediaDisposition: disposition, userDate: "1995",
                                      isOnlyCopy: group == nil, volumeName: volume, volumeOnline: online,
                                      duplicateGroupID: group, duplicateGroupCount: group == nil ? 0 : 2,
                                      footageGroupID: footage, footageRank: rank,
                                      footageConfidence: footage == nil ? nil : (confidence ?? .likely))
        c.issues = issues
        return c
    }

    static func lines(_ v: ArchiveAngelVerdict) -> [String] {
        if case .eligible(_, let ev) = v { return ev.map(\.line) }
        return []
    }
}

private typealias F = IssuesStandardFixture
private typealias Standing = ArchiveReadiness.IssuesStanding
private typealias S = ArchiveAngelScorer

// MARK: - The ONE mapping

@Suite("Issues standard — ArchiveReadiness's one issues standing (LOGIC, TRUTH)")
struct ArchiveReadinessIssuesStandingTests {

    @Test("the standing table: every state of a stored list maps to exactly one standing")
    func table() {
        #expect(F.standing([]) == .notChecked, "nothing has looked")
        #expect(F.standing([], known: false) == .unknown, "the store could not read what is stored: unknown, never 'not checked'")
        #expect(F.standing([F.run()], known: false) == .unknown, "not known means nothing is claimed")
        #expect(F.clean == .none)
        #expect(F.standing([F.run([F.issue(.note, "Recorded in mono")])]) == .none, "a note is a fact, not an issue")
        guard case .minorOnly(let minors, _) = F.standing([F.run([F.issue(.minor, F.minorA), F.issue(.minor, F.minorB)])]) else {
            Issue.record("minor only"); return
        }
        #expect(minors.map(\.sentence) == [F.minorA, F.minorB])
        #expect(F.flawedSignificant == .flawed(worst: .significant, issues: [
            .init(severity: .significant, sentence: F.significant, fix: nil, isPreliminary: true)]))
        guard case .flawed(let worst, let issues, _) = F.standing([F.run([F.issue(.minor, F.minorA), F.issue(.broken, F.broken)])]) else {
            Issue.record("flawed"); return
        }
        #expect(worst == .broken)
        #expect(issues.map(\.sentence) == [F.broken, F.minorA], "worst first, the minor one listed too")
        #expect(F.standing([F.run(), F.run(IssueDetectors.sound, outcome: .failed(reason: "the drive did not answer"))])
                == .partlyChecked(couldNotCheck: ["sound"]), "a failed detector is not evidence of a clean file")
        #expect(F.standing([F.run(outcome: .failed(reason: "ffprobe not found"))]) == .couldNotCheck(["structure"]),
                "a tool failure is never a verdict")
        #expect(F.standing([F.run(outcome: .notApplicable(reason: "an Avid media half"))]) == .couldNotCheck([]),
                "nothing to check is not 'no issues'")
        #expect(F.standing([F.run([F.issue(.significant, F.significant)]), F.run(IssueDetectors.sound, outcome: .failed(reason: "x"))])
                .isFlawed, "an issue found is evidence even when another detector failed")
    }

    @Test("isFlawed, fixes, the copy order and 'cleaner than' — unknown is never cleaner and never flawed")
    func orderAndCleaner() {
        #expect(F.flawedSignificant.isFlawed && F.flawedBroken.isFlawed)
        for s: Standing in [.none, F.minor, .notChecked, .unknown, .partlyChecked(couldNotCheck: ["sound"]), .couldNotCheck(["x"])] {
            #expect(!s.isFlawed)
        }
        #expect(F.oneSidedSignificant.fixes == ["Balance Audio"])
        #expect(F.flawedSignificant.fixes.isEmpty)
        let order: [Standing] = [.none, F.minor, .notChecked, F.flawedSignificant, F.flawedBroken]
        for (a, b) in zip(order, order.dropFirst()) { #expect(a.sortKey < b.sortKey, "\(a) before \(b)") }
        #expect(Standing.unknown.sortKey == Standing.notChecked.sortKey)
        #expect(Standing.partlyChecked(couldNotCheck: ["x"]).sortKey == Standing.notChecked.sortKey)
        // cleaner than a flawed file: checked AND milder.
        #expect(Standing.none.isCleaner(than: F.flawedSignificant))
        #expect(F.minor.isCleaner(than: F.flawedBroken))
        #expect(F.flawedSignificant.isCleaner(than: F.flawedBroken))
        #expect(!F.flawedSignificant.isCleaner(than: F.flawedSignificant))
        #expect(!Standing.notChecked.isCleaner(than: F.flawedBroken), "not checked is never a cleaner copy")
        #expect(!Standing.unknown.isCleaner(than: F.flawedBroken))
        #expect(!Standing.partlyChecked(couldNotCheck: ["sound"]).isCleaner(than: F.flawedBroken))
        #expect(!Standing.couldNotCheck(["structure"]).isCleaner(than: F.flawedBroken))
        #expect(!Standing.none.isCleaner(than: F.minor), "only a flawed file has a 'cleaner copy'")
    }

    @Test("TRUTH: the standing's sentences are the stored issues' sentences, in the Inspector's order; preliminary is the list's")
    func truth() {
        let runs = [F.run([F.issue(.minor, F.minorB)]), F.run(IssueDetectors.sound, [F.issue(.significant, F.oneSided, fix: "Balance Audio")])]
        let list = IssueList(runs: runs)
        guard case .flawed(_, let lines, _) = F.standing(runs) else { Issue.record("flawed"); return }
        #expect(lines.map(\.sentence) == list.issues.map(\.issue.sentence))
        #expect(lines.map(\.severity) == list.issues.map(\.issue.severity))
        #expect(lines.allSatisfy(\.isPreliminary) == list.isPreliminary)
    }

    @Test("the record's current report card is read the Inspector's way (IssuesSectionModel.currentRuns)")
    func currentCard() {
        let stored = [F.run()]
        #expect(ArchiveReadiness.issuesStanding(stored: stored, card: nil, fileSizeBytes: 0, known: true) == .none)
        #expect(ArchiveReadiness.issuesStanding(stored: [], card: nil, fileSizeBytes: 0, known: true) == .notChecked)
    }
}

// MARK: - The Angel

@Suite("Issues standard — Archive Angel: the ruling, row by row (LOGIC, TRUTH, ISOLATION)")
struct ArchiveAngelIssuesRulingTests {

    let policy = AngelRecommendationPolicy.builtIn

    private func marked(_ cs: [ArchiveAngelCandidate]) -> [ArchiveAngelCandidate] {
        var cs = cs
        S.markCleanerCopies(&cs, policy: policy)
        return cs
    }

    private func verdict(_ c: ArchiveAngelCandidate) -> ArchiveAngelVerdict { S.verdict(c, policy: policy, now: F.when) }

    @Test("clean: unchanged — the same verdict as a file nothing has checked")
    func clean() {
        let plain = F.candidate("clean.mov")
        #expect(verdict(F.candidate("clean.mov", issues: .none)) == verdict(plain))
        #expect(F.lines(verdict(plain)).allSatisfy { !$0.contains("issue") })
    }

    @Test("minor only: unchanged eligibility; the minor issues listed in the evidence, in their own words")
    func minorListed() {
        let c = F.candidate("minor.mov", issues: F.standing([F.run([F.issue(.minor, F.minorA), F.issue(.minor, F.minorB)])]))
        let v = verdict(c)
        guard case .eligible = v else { Issue.record("still eligible"); return }
        #expect(F.lines(v).contains("Minor issues: \(F.minorA); \(F.minorB) · preliminary"))
    }

    @Test("not checked, partly checked, unknown, tool failure: never rejected, the old verdict exactly, no claim made")
    func unknownIsNotBroken() {
        let old = verdict(F.candidate("u.mov"))
        for s: Standing in [.notChecked, .unknown, F.standing([F.run(outcome: .failed(reason: "ffprobe not found"))])] {
            let cs = marked([F.candidate("u.mov", issues: s, group: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")),
                             F.candidate("twin.mov", issues: .none, group: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA"))])
            #expect(cs[0].cleanerCopy == nil, "\(s): a non-flawed file has no 'cleaner copy'")
            let before = verdict({ var c = cs[0]; c.issues = .notChecked; return c }())
            guard case .eligible(let score, let lines) = verdict(cs[0]), case .eligible(let oldScore, let oldLines) = before else {
                Issue.record("\(s): never rejected"); continue
            }
            #expect(score == oldScore, "\(s): the same score")
            // The only difference allowed: a 0-point line saying the file was not checked.
            #expect(lines.filter { !$0.line.hasPrefix("Not checked for issues") } == oldLines, "\(s)")
        }
        #expect(F.lines(old).isEmpty == false)
    }

    @Test("flawed + a cleaner BYTE DUPLICATE the Angel recommends → not recommended ('Another copy'), the reason in words; the clean twin is the one")
    func flawedWithCleanerByteCopy() {
        let g = UUID()
        let cs = marked([F.candidate("flawed.mov", issues: F.flawedSignificant, group: g),
                         F.candidate("twin.mov", issues: .none, group: g, volume: "Other")])
        #expect(cs[0].cleanerCopy == ArchiveAngelCleanerCopy(filename: "twin.mov", volumeName: "Other", online: true))
        guard case .eligible = verdict(cs[0]) else { Issue.record("no floor: the copy choice decides, on final scores"); return }
        let result = classify(cs)
        #expect(result.verdicts.map(\.kind) == [.anotherCopy, .ready])
        #expect(result.verdicts[0].reasons == ["A cleaner copy of this recording exists — twin.mov"], "the filename, never a path")
        #expect(result.verdicts[0].lostToCleanerCopy)
        let batch = S.select(cs, count: 5, policy: policy, now: F.when, byClass: true)
        #expect(batch.picks.map(\.candidate.filename) == ["twin.mov"])
        #expect(batch.rejected[.cleanerCopyExists] == 1, "\(batch.rejected)")
        #expect(ArchiveAngelRejection.cleanerCopyExists.rawValue == "A cleaner copy of this recording exists")
    }

    @Test("flawed + a cleaner copy in its FOOTAGE GROUP (Likely or stronger) → not recommended; a Possible group decides nothing")
    func flawedWithCleanerFootage() {
        let fg = UUID()
        let likely = marked([F.candidate("orig.mov", issues: F.flawedBroken, footage: fg, rank: 0),
                             F.candidate("export.mp4", issues: F.minor, footage: fg, rank: 1)])
        #expect(likely[0].cleanerCopy?.filename == "export.mp4")
        #expect(classify(likely).verdicts.map(\.kind) == [.anotherCopy, .ready])
        let possible = marked([F.candidate("orig.mov", issues: F.flawedBroken, footage: fg, rank: 0, confidence: .possible),
                               F.candidate("export.mp4", issues: .none, footage: fg, rank: 1, confidence: .possible)])
        #expect(possible[0].cleanerCopy == nil, "a Possible group is shown to the person, never decided for them")
        #expect(classify(possible).verdicts[0].kind == .worthALook)
    }

    @Test("a name-and-length lookalike is not 'the same recording' for this rule")
    func lookalikeIsNotACopy() {
        let cs = marked([F.candidate("00000.MTS", issues: F.flawedSignificant), F.candidate("00000.MTS", issues: .none)])
        #expect(cs[0].cleanerCopy == nil)
        #expect(cs[0].hasOtherCopies == false)
    }

    @Test("flawed + only copy → eligible, never Ready: Worth a look, with 'Only copy, and flawed: <sentence>; archive as it is, or <fix> first'")
    func flawedOnlyCopy() throws {
        let c = marked([F.candidate("only.mov", issues: F.oneSidedSignificant)])[0]
        let v = verdict(c)
        guard case .eligible = v else { Issue.record("eligible"); return }
        #expect(F.lines(v).contains("Only copy, and flawed: \(F.oneSided); archive as it is, or Balance Audio first · preliminary"))
        let noFix = marked([F.candidate("only2.mov", issues: F.flawedSignificant)])[0]
        #expect(F.lines(verdict(noFix)).contains("Only copy, and flawed: \(F.significant); archive as it is · preliminary"),
                "the fix only when the issue names one")
        // The class: Worth a look, never Ready (the clean one IS Ready).
        let clean = marked([F.candidate("clean.mov", issues: .none)])[0]
        let result = classify([c, clean])
        #expect(result.verdicts[0].kind == .worthALook)
        #expect(result.verdicts[0].reasons.first == AngelPolicyDefaults.flawedLine)
        #expect(result.verdicts[1].kind == .ready)
    }

    @Test("flawed, other copies all as flawed: 'No cleaner copy' — Worth a look, not dropped")
    func flawedNoCleaner() {
        let g = UUID()
        let cs = marked([F.candidate("a.mov", issues: F.flawedSignificant, group: g),
                         F.candidate("b.mov", issues: F.flawedSignificant, group: g)])
        #expect(cs.allSatisfy { $0.cleanerCopy == nil && $0.hasOtherCopies == true })
        #expect(F.lines(verdict(cs[0])).contains("No cleaner copy, and flawed: \(F.significant); archive as it is · preliminary"))
    }

    @Test("ISOLATION: the cleaner copy is OFFLINE → the flawed one stays (Worth a look) and says where the cleaner copy is")
    func offlineCleaner() {
        let g = UUID()
        let cs = marked([F.candidate("flawed.mov", issues: F.flawedSignificant, group: g),
                         F.candidate("twin.mov", issues: .none, group: g, online: false, volume: "Shelf")])
        #expect(cs[0].cleanerCopy == ArchiveAngelCleanerCopy(filename: "twin.mov", volumeName: "Shelf", online: false))
        let v = verdict(cs[0])
        guard case .eligible = v else { Issue.record("an offline cleaner copy never drops the file"); return }
        #expect(F.lines(v).contains("Flawed: \(F.significant); a cleaner copy exists on Shelf, not connected · preliminary"))
        #expect(classify(cs).verdicts[0].kind == .worthALook)
    }

    @Test("ISOLATION: a connected cleaner copy wins over an offline one; a cleaner copy that is not itself recommendable does not count")
    func viability() {
        let g = UUID()
        let both = marked([F.candidate("flawed.mov", issues: F.flawedBroken, group: g),
                           F.candidate("off.mov", issues: .none, group: g, online: false, volume: "Shelf"),
                           F.candidate("on.mov", issues: F.minor, group: g, volume: "Desk")])
        #expect(both[0].cleanerCopy?.filename == "on.mov", "a connected cleaner copy is the one named")
        let junk = marked([F.candidate("flawed.mov", issues: F.flawedSignificant, group: g),
                           F.candidate("junk.mov", issues: .none, group: g, stars: 0, disposition: .confirmedJunk)])
        #expect(junk[0].cleanerCopy == nil, "marked junk: not a copy to archive instead")
        guard case .eligible = verdict(junk[0]) else { Issue.record("so the flawed one stays"); return }
        let unchecked = marked([F.candidate("flawed.mov", issues: F.flawedSignificant, group: g),
                                F.candidate("twin.mov", issues: .notChecked, group: g)])
        #expect(unchecked[0].cleanerCopy == nil, "not checked is never 'cleaner'")
    }

    @Test("TRUTH: a flawed pick judged alone (no set pass: an explicit pick) claims nothing about copies nobody looked at")
    func noClaimWithoutThePass() {
        let alone = F.candidate("alone.mov", issues: F.flawedSignificant)
        #expect(F.lines(verdict(alone)).contains("Only copy, and flawed: \(F.significant); archive as it is · preliminary"),
                "no duplicate group and no footage group: the catalog itself says it is the only copy")
        let grouped = F.candidate("grouped.mov", issues: F.flawedSignificant, group: UUID())
        #expect(grouped.hasOtherCopies == nil)
        #expect(F.lines(verdict(grouped)).contains("Flawed: \(F.significant); archive as it is · preliminary"),
                "copies exist and nobody compared them: neither 'only copy' nor 'no cleaner copy'")
    }

    @Test("a cleaner copy nobody would recommend never displaces the flawed one: it stays (Worth a look) and names that copy")
    func cleanerButNotRecommended() {
        let fg = UUID()
        // The person's ★★★ original is flawed; the clean export carries no star (grade C: Not now).
        let cs = marked([F.candidate("orig.mov", issues: F.flawedSignificant, footage: fg, rank: 0),
                         F.candidate("export.mp4", issues: .none, footage: fg, rank: 1, stars: 0)])
        #expect(cs[0].cleanerCopy == ArchiveAngelCleanerCopy(filename: "export.mp4", volumeName: "Vol", online: true))
        let v = verdict(cs[0])
        guard case .eligible = v else { Issue.record("the recording would be recommended through neither copy"); return }
        #expect(F.lines(v).contains("Flawed: \(F.significant); a cleaner copy exists — export.mp4 · preliminary"))
        #expect(classify(cs).verdicts.map(\.kind) == [.worthALook, .notNow])
        // Starred, the export IS recommended: then it is the one, and the flawed original yields to it.
        let starred = marked([F.candidate("orig.mov", issues: F.flawedSignificant, footage: fg, rank: 0),
                              F.candidate("export.mp4", issues: .none, footage: fg, rank: 1, stars: 2)])
        #expect(classify(starred).verdicts.map(\.kind) == [.anotherCopy, .ready])
    }

    @Test("copy choice: within a duplicate group the fewest and mildest issues win before the score; not checked after clean, before flawed; the person's Keep still wins")
    func copyChoice() {
        let g = UUID()
        // Higher score (★★★ + people) but minor issues vs. a clean twin.
        var minorStar = F.candidate("minor.mov", issues: F.minor, group: g)
        minorStar.confirmedPeople = ["Person A", "Person B"]
        let clean = F.candidate("clean.mov", issues: .none, group: g)
        var picks = S.select([minorStar, clean], count: 5, policy: policy, now: F.when).picks.map(\.candidate.filename)
        #expect(picks == ["clean.mov"], "fewest and mildest first")
        let unchecked = F.candidate("unchecked.mov", issues: .notChecked, group: g)
        picks = S.select([unchecked, clean], count: 5, policy: policy, now: F.when).picks.map(\.candidate.filename)
        #expect(picks == ["clean.mov"], "a checked clean copy before a not-checked one")
        // A flawed one with a not-checked twin: not rejected (not checked is not cleaner) — but the twin is chosen.
        let cs = marked([F.candidate("flawed.mov", issues: F.flawedSignificant, group: g), unchecked])
        picks = S.select(cs, count: 5, policy: policy, now: F.when).picks.map(\.candidate.filename)
        #expect(picks == ["unchecked.mov"], "not checked before flawed")
        var keep = minorStar
        keep.duplicateDisposition = .keep
        picks = S.select([keep, clean], count: 5, policy: policy, now: F.when).picks.map(\.candidate.filename)
        #expect(picks == ["minor.mov"], "the person's Keep wins its group")
        // The classifier agrees (prefer: userKeeper, fewestIssues, footageOriginal, best).
        let result = classify([minorStar, clean])
        #expect(result.verdicts.map(\.kind) == [.anotherCopy, .ready])
    }

    @Test("copy choice in a footage group: a clean re-encode before a minor-issue original; equal issues keep the footage original")
    func footageCopyChoice() {
        let fg = UUID()
        let orig = F.candidate("orig.mov", issues: F.minor, footage: fg, rank: 0)
        let export = F.candidate("export.mp4", issues: .none, footage: fg, rank: 1)
        #expect(S.select([orig, export], count: 5, policy: policy, now: F.when).picks.map(\.candidate.filename) == ["export.mp4"])
        #expect(classify([orig, export]).verdicts.map(\.kind) == [.anotherCopy, .ready])
        let same = [F.candidate("orig.mov", issues: .none, footage: fg, rank: 0), export]
        #expect(S.select(same, count: 5, policy: policy, now: F.when).picks.map(\.candidate.filename) == ["orig.mov"],
                "equal issues: the footage original, as before")
    }

    @Test("policy: the rule is the copy preference 'fewestIssues' (default on), switchable in policy.json; the signal and class rule are named; rules v17")
    func policySwitch() throws {
        #expect(!policy.floors.contains { $0.id == "cleanerCopy" }, "not a floor: a floor cannot know the final class of the copy it defers to")
        #expect(policy.signals.contains { $0.id == "issues" && $0.resolvedKind == .issues })
        #expect(policy.recommend.classes.first == AngelPolicyDefaults.flawedClass)
        #expect(policy.recommend.copies.prefer == ["userKeeper", "fewestIssues", "footageOriginal", "best"])
        #expect(S.rulesVersion == 17)
        #expect(policy.validationProblems().isEmpty)
        let off = try AngelRecommendationPolicy.decodeMerged(
            ["schemaVersion": 2, "recommend": ["copies": ["prefer": ["userKeeper", "footageOriginal", "best"]]]])
        #expect(off.validationProblems().isEmpty)
        let g = UUID()
        var flawed = F.candidate("flawed.mov", issues: F.flawedSignificant, group: g)
        flawed.confirmedPeople = ["Person A"]   // the better score
        var cs = [flawed, F.candidate("twin.mov", issues: .none, group: g)]
        S.markCleanerCopies(&cs, policy: off)
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in cs {
            if case .eligible(let score, let lines) = S.verdict(c, policy: off, now: F.when) {
                evidence[c.id] = .init(score: score, lines: lines, rejection: nil, useCount: 0, lastUsed: nil,
                                       computedAt: F.when, bands: off.grades)
            }
        }
        let kinds = ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: off.recommend, now: F.when).verdicts.map(\.kind)
        #expect(kinds == [.worthALook, .anotherCopy], "switched off, the issues no longer choose the copy: \(kinds)")
    }

    private func classify(_ cs: [ArchiveAngelCandidate]) -> ArchiveAngelRecommendations.Result {
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in cs {
            switch S.verdict(c, policy: policy, now: F.when) {
            case .eligible(let score, let lines):
                evidence[c.id] = .init(score: score, lines: lines, rejection: nil, useCount: 0, lastUsed: nil,
                                       computedAt: F.when, bands: policy.grades)
            case .rejected(let r):
                evidence[c.id] = .init(score: 0, lines: [], rejection: r, useCount: 0, lastUsed: nil, computedAt: F.when)
            }
        }
        return ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: policy.recommend, now: F.when)
    }
}

// MARK: - Scale

@Suite("Issues standard — SCALE: 100k candidates with issue standings")
struct ArchiveAngelIssuesScaleTests {

    @Test("SCALE: 100,000 candidates (groups of three, a tenth flawed) through markCleanerCopies + select inside the scorer's 4 s Debug budget")
    func hundredThousand() {
        var cs: [ArchiveAngelCandidate] = []
        cs.reserveCapacity(100_000)
        var group = UUID()
        for i in 0..<100_000 {
            if i % 3 == 0 { group = UUID() }
            let s: Standing = i % 10 == 0 ? F.flawedSignificant : (i % 7 == 0 ? F.minor : (i % 5 == 0 ? .notChecked : .none))
            var c = F.candidate("clip_\(i).mov", issues: s, group: group, stars: i % 4)
            c.durationSeconds = Double(300 + i % 3000)
            cs.append(c)
        }
        let policy = AngelRecommendationPolicy.builtIn
        let clock = ContinuousClock()
        var picked = 0, cleanerMarked = 0
        let elapsed = clock.measure {
            S.markCleanerCopies(&cs, policy: policy)
            picked = S.select(cs, count: 10, policy: policy, now: F.when).picks.count
        }
        cleanerMarked = cs.count { $0.cleanerCopy != nil }
        print("[angel-perf] issuesMarkSelect100k \(PerformanceLane.configurationName) \(elapsed) — \(cleanerMarked) flawed with a cleaner copy")
        #expect(picked == 10)
        #expect(cleanerMarked > 9_000, "most flawed files have a clean twin in their group (\(cleanerMarked))")
        #expect(elapsed < PerformanceLane.debugCeiling(.seconds(4)), "100k in \(elapsed) (\(PerformanceLane.loadDescription()))")
    }
}

// MARK: - Codex #411 (2026-11-30): the pins, red first

@Suite("Issues standard — Codex #411 pins: no false cleaner copy, no silent drop")
struct ArchiveAngelIssuesCodex411Tests {

    let policy = AngelRecommendationPolicy.builtIn

    private func marked(_ cs: [ArchiveAngelCandidate]) -> [ArchiveAngelCandidate] {
        var cs = cs
        S.markCleanerCopies(&cs, policy: policy, now: F.when)
        return cs
    }

    private func classify(_ cs: [ArchiveAngelCandidate]) -> [ArchiveAngelRecommendationClass] {
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in cs {
            switch S.verdict(c, policy: policy, now: F.when) {
            case .eligible(let score, let lines):
                evidence[c.id] = .init(score: score, lines: lines, rejection: nil, useCount: 0, lastUsed: nil,
                                       computedAt: F.when, bands: policy.grades)
            case .rejected(let r):
                evidence[c.id] = .init(score: 0, lines: [], rejection: r, useCount: 0, lastUsed: nil, computedAt: F.when)
            }
        }
        return ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: policy.recommend, now: F.when).verdicts.map(\.kind)
    }

    @Test("F2: a copy whose sound could not be checked is no witness — minor structure + failed sound never makes another copy 'not recommended'")
    func incompleteAnswerIsNoWitness() {
        let incomplete = F.standing([F.run([F.issue(.minor, F.minorA)]),
                                     F.run(IssueDetectors.sound, outcome: .failed(reason: "the drive did not answer"))])
        #expect(incomplete == .minorOnly([.init(severity: .minor, sentence: F.minorA, fix: nil, isPreliminary: true)],
                                         couldNotCheck: ["sound"]))
        #expect(!incomplete.isCleaner(than: F.flawedSignificant), "it never established that its sound is better")
        let fg = UUID()
        let cs = marked([F.candidate("orig.mov", issues: F.flawedSignificant, footage: fg, rank: 0),
                         F.candidate("export.mp4", issues: incomplete, footage: fg, rank: 1)])
        #expect(cs[0].cleanerCopy == nil)
        guard case .eligible = S.verdict(cs[0], policy: policy, now: F.when) else { Issue.record("not rejected"); return }
    }

    @Test("F3: the same bytes are never each other's cleaner copy, whatever one record's report card says")
    func sameContentIsNeverACleanerCopy() {
        let g = UUID(), digest = String(repeating: "a", count: 64)
        var flawed = F.candidate("a.mov", issues: F.flawedSignificant, group: g)
        var twin = F.candidate("b.mov", issues: .none, group: g)
        flawed.contentDigest = digest
        twin.contentDigest = digest
        let cs = marked([flawed, twin])
        #expect(cs[0].cleanerCopy == nil, "one content, one set of issues: the card overlay is not a second recording")
        #expect(cs[1].issues == F.flawedSignificant, "one content, one standing: the twin is never Ready for bytes known flawed")
        guard case .eligible = S.verdict(cs[0], policy: policy, now: F.when) else { Issue.record("not rejected"); return }
        // A different digest is a different file: then the rule applies.
        var other = twin
        other.contentDigest = String(repeating: "b", count: 64)
        #expect(marked([flawed, other])[0].cleanerCopy?.filename == "b.mov")
    }

    @Test("F4: a name-and-length lookalike is not the same recording — the issue order never makes it 'Another copy'")
    func lookalikesDoNotCompeteOnIssues() {
        var flawed = F.candidate("00000.MTS", issues: F.flawedSignificant)
        flawed.starRating = 3
        let clean = F.candidate("00000.MTS", issues: .none, stars: 2)
        let kinds = classify(marked([flawed, clean]))
        #expect(kinds[0] == .worthALook, "\(kinds)")
    }

    @Test("F5: the only copy, however flawed and whatever its grade, is Worth a look — never Not now, never Ready")
    func unstarredOnlyCopyIsWorthALook() {
        let only = marked([F.candidate("only.mov", issues: F.flawedBroken, stars: 0)])
        #expect(classify(only) == [.worthALook])
        let clean = marked([F.candidate("only.mov", issues: .none, stars: 0)])
        #expect(classify(clean) == [.notNow], "issues never promote a clean file")
    }
}

// MARK: - Codex #412 (closing pass, 2026-11-30): the pins, red first

@Suite("Issues standard — Codex #412 pins: the cleaner copy as it is really scored; Prepare's live group; mixed components")
@MainActor
struct ArchiveAngelIssuesCodex412Tests {

    let policy = AngelRecommendationPolicy.builtIn

    private func classify(_ cs: [ArchiveAngelCandidate]) -> [ArchiveAngelRecommendationClass] {
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in cs { evidence[c.id] = Self.evidence(c, policy: policy) }
        return ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: policy.recommend, now: F.when).verdicts.map(\.kind)
    }

    static func evidence(_ c: ArchiveAngelCandidate, policy: AngelRecommendationPolicy) -> ArchiveAngelEvidenceRecord {
        switch S.verdict(c, policy: policy, now: F.when) {
        case .eligible(let score, let lines):
            return .init(score: score, lines: lines, rejection: nil, useCount: 0, lastUsed: nil, computedAt: F.when,
                         bands: policy.grades)
        case .rejected(let r):
            return .init(score: 0, lines: [], rejection: r, useCount: 0, lastUsed: nil, computedAt: F.when)
        }
    }

    @Test("F1: the cleaner copy is judged as it is really scored — a skip that makes it Not now never lets it displace the flawed original")
    func attentionCounts() {
        let fg = UUID()
        var skipped = ArchiveAngelAttention.none
        skipped.note(.angelProposed, at: F.when.addingTimeInterval(-2 * 86_400))
        skipped.note(.angelSkipped, at: F.when.addingTimeInterval(-86_400))
        var export = F.candidate("export.mp4", issues: .none, footage: fg, rank: 1, stars: 0)
        export.durationSeconds = 3_600
        export.attention = skipped
        var cs = [F.candidate("orig.mov", issues: F.flawedSignificant, footage: fg, rank: 0), export]
        S.markCleanerCopies(&cs, policy: policy, now: F.when)
        #expect(classify(cs) == [.worthALook, .notNow])
    }

    @Test("F2: Prepare's live group re-decision keeps one standing per content — a clean-looking byte twin marked Keep is never Ready for flawed bytes")
    func liveGroupKeepsTheContentStanding() throws {
        let g = UUID(), digest = String(repeating: "c", count: 64)
        var flawed = F.candidate("a.mov", issues: F.flawedSignificant, group: g)
        var twin = F.candidate("b.mov", issues: .none, group: g)
        flawed.contentDigest = digest
        twin.contentDigest = digest
        twin.duplicateDisposition = .keep
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("angel-issues-412-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ArchiveAngelEvidenceStore(directory: dir)
        var records: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in [flawed, twin] { records[c.id] = Self.evidence(c, policy: policy) }
        store.replace(with: ArchiveAngelEvidenceFile(computedAt: F.when, complete: true, considered: 2, eligible: 2, records: records))
        let byID = [flawed.id: flawed, twin.id: twin]
        let group = ArchiveAngelJob.liveGroupChoice(members: [flawed.id, twin.id], anchor: twin.id, store: store, policy: policy,
                                                    now: F.when, excluding: [], project: { byID[$0] })
        let choice = try #require(group.choice)
        #expect(choice.candidate.issues.isFlawed, "the chosen copy carries its content's standing")
        #expect(choice.kind == .worthALook)
    }

    @Test("F3: a footage pair joined to an unrelated lookalike by name never yields to it on issues")
    func mixedComponentDoesNotCompeteOnIssues() {
        let fg = UUID()
        var a = F.candidate("00000.MTS", issues: F.flawedSignificant, footage: fg, rank: 0)
        a.starRating = 3
        let b = F.candidate("export.mp4", issues: F.flawedSignificant, footage: fg, rank: 1)
        let c = F.candidate("00000.MTS", issues: .none, stars: 2)
        var cs = [a, b, c]
        S.markCleanerCopies(&cs, policy: policy, now: F.when)
        #expect(cs[0].cleanerCopy == nil, "C is no relative of A")
        #expect(classify(cs)[0] == .worthALook)
    }
}

// MARK: - Codex #413 (closing pass 2, 2026-11-30): the pin, red first

@Suite("Issues standard — Codex #413 pin: the cleaner copy is judged on the score it ends with (the family's skips)")
@MainActor
struct ArchiveAngelIssuesCodex413Tests {

    @Test("F1: the family's shared skips make the clean copy Not now — so it never excludes the flawed original (both producers' one pass order)")
    func familySkipsComeFirst() {
        let policy = AngelRecommendationPolicy.builtIn
        let fg = UUID()
        var skipped = ArchiveAngelAttention.none
        skipped.note(.angelProposed, at: F.when.addingTimeInterval(-3 * 86_400))
        skipped.note(.angelSkipped, at: F.when.addingTimeInterval(-2 * 86_400))
        skipped.note(.angelSkipped, at: F.when.addingTimeInterval(-86_400))
        // Two contents of one recording, side by side in one folder (one event family).
        var original = F.candidate("Tape.mov", issues: F.flawedSignificant, footage: fg, rank: 0)
        original.durationSeconds = 3_600
        original.attention = skipped
        var copy = F.candidate("Tape.mp4", issues: .none, footage: fg, rank: 1, stars: 0)
        copy.durationSeconds = 3_600
        var cs = [original, copy]
        S.applySetPasses(&cs, policy: policy, archivedGroups: [], now: F.when)
        #expect(cs[1].familySkips > 0, "fixture: the copy carries the family's skips")
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in cs { evidence[c.id] = ArchiveAngelIssuesCodex412Tests.evidence(c, policy: policy) }
        let kinds = ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: policy.recommend, now: F.when).verdicts.map(\.kind)
        #expect(kinds == [.worthALook, .notNow], "never recommended through neither copy: \(kinds)")
    }
}

// MARK: - Codex #414 (closing pass 3, 2026-11-30): the pin, red first

@Suite("Issues standard — Codex #414 pin: which copy is recommended is decided on final scores (a policy may penalize play history)")
struct ArchiveAngelIssuesCodex414Tests {

    @Test("F1: a cleaner copy a played-history penalty makes Not now never displaces the flawed original — the batch takes the original")
    func playedCleanerMustRemainRecommendable() {
        var p = AngelRecommendationPolicy.builtIn
        p.signals.append(AngelRule(id: "playedPenalty", kind: .match,
                                   when: [.init(field: .useCount, op: .ge, value: .number(1))],
                                   points: -60, line: "Already watched"))
        #expect(p.validationProblems().isEmpty)
        let group = UUID()
        var clean = F.candidate("clean.mp4", issues: .none, footage: group, rank: 1, stars: 0)
        clean.durationSeconds = 3_600
        var candidates = [F.candidate("original.mov", issues: F.flawedSignificant, footage: group, rank: 0), clean]
        S.applySetPasses(&candidates, policy: p, archivedGroups: [], now: F.when)
        candidates[1].useCount = 1   // both producers read play history afterwards
        let result = S.select(candidates, count: 1, policy: p, now: F.when, byClass: true)
        #expect(result.picks.map(\.id) == [candidates[0].id], "never recommended through neither copy")
    }
}

// MARK: - Codex #415 (closing pass 4, 2026-11-30): the pin, red first

@Suite("Issues standard — Codex #415 pin: 'a cleaner copy exists' is said only of a complete, cleaner witness")
@MainActor
struct ArchiveAngelIssuesCodex415Tests {

    @Test("F1: an export whose sound check failed may win the copy order, but it is never called 'cleaner' nor counted so")
    func incompleteWinnerIsNotCalledCleaner() {
        let policy = AngelRecommendationPolicy.builtIn
        let incomplete = F.standing([F.run([F.issue(.minor, F.minorA)]),
                                     F.run(IssueDetectors.sound, outcome: .failed(reason: "the drive did not answer"))])
        let fg = UUID()
        var original = F.candidate("orig.mov", issues: F.flawedSignificant, footage: fg, rank: 0)
        var export = F.candidate("export.mp4", issues: incomplete, footage: fg, rank: 1)
        original.contentDigest = String(repeating: "a", count: 64)
        export.contentDigest = String(repeating: "b", count: 64)
        var cs = [original, export]
        S.applySetPasses(&cs, policy: policy, archivedGroups: [], now: F.when)
        var evidence: [UUID: ArchiveAngelEvidenceRecord] = [:]
        for c in cs { evidence[c.id] = ArchiveAngelIssuesCodex412Tests.evidence(c, policy: policy) }
        let verdicts = ArchiveAngelRecommendations.classify(cs, evidence: evidence, rules: policy.recommend, now: F.when).verdicts
        #expect(!verdicts[0].lostToCleanerCopy, "\(verdicts[0].reasons)")
        #expect(verdicts[0].reasons.allSatisfy { !$0.hasPrefix(ArchiveAngelRejection.cleanerCopyExists.rawValue) })
        let batch = S.select(cs, count: 2, policy: policy, now: F.when, byClass: true)
        #expect(batch.rejected[.cleanerCopyExists, default: 0] == 0, "\(batch.rejected)")
        // A not-checked copy may win the order too (the brief's order) — never "cleaner" either.
        var unchecked = export
        unchecked.issues = .notChecked
        var cs2 = [original, unchecked]
        S.applySetPasses(&cs2, policy: policy, archivedGroups: [], now: F.when)
        #expect(S.select(cs2, count: 2, policy: policy, now: F.when, byClass: true).rejected[.cleanerCopyExists, default: 0] == 0)
    }
}
