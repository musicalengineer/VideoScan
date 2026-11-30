// IssuesListScaleTests.swift — the scale dimension of the Issues list
// (docs/design/issues.md §8: the Inspector, Get Info and, later, a table
// column each build one list per file): 100,000 files' runs — 300,000
// DetectorRuns — through the adapters' output and IssueList inside a time
// budget, and one pathological list of 100,000 runs.
//
// The runs are eight real shapes taken in turn (a clean file, a graded B
// with a fix, a silent track, a failed decode, a report card with a broken
// row, the structure detector's cut-short and end-apart shapes, notes
// only), so the sort, the "Checked: …" line and the preliminary rule are
// all in the loop. Memory: the eight shapes are built once and reused; a
// list is a few hundred bytes and is dropped at once — nothing here grows
// with the count except the one 100,000-run array (≈ 40 MB, freed on return).
//
// How the bar is judged (the repo's rule, IssuesStructureScaleTests'
// pattern): asserted on the reference run (VIDEOSCAN_TIMING_STRICT=1, the
// nightly), logged elsewhere. Measured 2026-11-30, Debug, M5 Ultra under
// load (1-minute load 15): 0.94 s for the 100k files (9.4 µs a file) and
// 1.12 s for the one list. Budgets: 5 s each — about five times the measure,
// so the M4 and a busy lane fit; 50 µs a file is far under a frame.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Issues list scale", .tags(.scale), .serialized)
struct IssuesListScaleTests {
    typealias S = IssuesSound
    typealias C = IssuesCard

    /// Eight files' worth of runs, three runs a file.
    static func shapes() throws -> [[DetectorRun]] {
        let clean = try IssuesProbe.run(IssuesProbe.plain())
        let cutShort = try IssuesProbe.run(IssuesShapes.cutShort)
        let endApart = try IssuesProbe.run(IssuesShapes.endApart)
        let soundA = SoundIssueAdapter.run(S.report(.a, facts: [SoundFact(kind: SoundFact.mono, sentence: "One channel (mono)")]))
        let soundB = SoundIssueAdapter.run(S.graded { $0.channels = SoundGradeCases.sides(-20, SoundDB.floor) })
        let soundC = SoundIssueAdapter.run(S.graded { $0.spectrum?.hum = SoundGradeCases.hum(under: 5) })
        let silent = SoundIssueAdapter.run(S.report(nil, notGraded: .silent))
        let failed = SoundIssueAdapter.failed("the sound could not be decoded to its end", policy: "v3", now: S.at)
        let cardOK = CheckMediaIssueAdapter.run(C.card([C.ok]))
        let cardBad = CheckMediaIssueAdapter.run(C.card([C.ok, C.frozen, C.repeats, C.unopenable]))
        return [[clean, soundA, cardOK], [clean, soundB, cardOK], [cutShort, soundC, cardBad], [clean, silent, cardOK],
                [endApart, failed, cardOK], [clean, soundA, cardBad], [cutShort, soundB, cardOK], [clean, soundC, cardOK]]
    }

    @Test("100,000 files' runs become 100,000 lists within the budget", .tags(.quietMachine))
    func hundredThousandFiles() throws {
        let shapes = try Self.shapes()
        let count = 100_000
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        let start = clock.now
        var issues = 0, withIssues = 0, preliminary = 0, characters = 0
        for i in 0..<count {
            let list = IssueList(runs: shapes[i % shapes.count])
            issues += list.count
            if list.worst != nil { withIssues += 1 }
            if list.isPreliminary { preliminary += 1 }
            characters += list.checkedLine.utf8.count + list.headline.utf8.count
        }
        let wall = clock.now - start
        print(String(format: "Issues list scale: %d files (%d runs) in %.2f s (%.1f µs a file); %d issues, %d files with one",
                     count, count * 3, TimingBudget.seconds(wall), TimingBudget.seconds(wall) * 1e6 / Double(count),
                     issues, withIssues))
        let perPass = shapes.map { IssueList(runs: $0).count }.reduce(0, +)
        #expect(issues == count / shapes.count * perPass && perPass > 0)
        #expect(preliminary == count, "nothing is declared checked today")
        #expect(characters > count * 20)
        expectWithinReferenceTimingBudget("Issues list, 100k files of three runs", measured: wall,
                                          budget: .seconds(5), loadBefore: loadBefore)
    }

    @Test("one list of 100,000 runs (a poisoned store) is sorted and counted within the budget", .tags(.quietMachine))
    func oneHugeList() throws {
        let shapes = try Self.shapes().flatMap { $0 }
        // Distinct detector names, or the list keeps one run a detector.
        let runs = (0..<100_000).map { i -> DetectorRun in
            var run = shapes[i % shapes.count]
            run.detector += "-\(i)"
            return run
        }
        let expected = runs.reduce(0) { $0 + ($1.outcome == .looked ? $1.issueCount : 0) }
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        let start = clock.now
        let list = IssueList(runs: runs)
        let wall = clock.now - start
        print(String(format: "Issues list scale: one list of %d runs in %.2f s; %d issues, %d notes",
                     runs.count, TimingBudget.seconds(wall), list.count, list.notes.count))
        #expect(list.count == expected && list.issues.count == expected)
        #expect(zip(list.issues, list.issues.dropFirst()).allSatisfy { $0.issue.severity >= $1.issue.severity }, "worst first")
        #expect(list.worst == .broken)
        expectWithinReferenceTimingBudget("Issues list, one list of 100k runs", measured: wall,
                                          budget: .seconds(5), loadBefore: loadBefore)
    }
}
