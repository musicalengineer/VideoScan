// IssuesStructureScaleTests.swift — the scale dimension of the `structure`
// detector (docs/design/issues.md §4: "cost: none"): 100,000 header probes
// judged inside a time budget.
//
// The 100k are the sixteen corpus shapes (IssuesShapes) taken in turn, so
// every rule and every sentence formatter is in the loop, and roughly two
// thirds of the runs build at least one issue or note (the real corpus is
// far cleaner, so this is the expensive end). Memory: the inputs are sixteen
// values reused; a run is a few hundred bytes and is dropped at once — the
// test holds nothing that grows with the count.
//
// How the bar is judged (the repo's rule, SoundGradeScaleTests' pattern):
// asserted on the reference run (VIDEOSCAN_TIMING_STRICT=1, the nightly),
// logged elsewhere. Measured 2026-11-30, Debug, M5 Ultra under load
// (1-minute load 24.8): 1.35 s for the 100k (13.5 µs each). The budget is
// 5 s — under four times that, so the M4 and a busy lane fit: 50 µs a file,
// beside the ~100 ms the header probe itself costs.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Issues structure scale", .tags(.scale), .serialized)
struct IssuesStructureScaleTests {

    @Test("100,000 header probes judged within the budget", .tags(.quietMachine))
    func hundredThousand() throws {
        let inputs = try IssuesShapes.inputs().map(\.input)
        let count = 100_000
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        let start = clock.now
        var issues = 0, notApplicable = 0, withIssues = 0
        for i in 0..<count {
            let run = StructureDetector.run(inputs[i % inputs.count], now: IssuesProbe.now)
            issues += run.issueCount
            if run.outcome != .looked { notApplicable += 1 }
            if !run.issues.isEmpty { withIssues += 1 }
        }
        let wall = clock.now - start
        print(String(format: "Issues structure scale: %d probes judged in %.2f s (%.1f µs each); %d issues, %d runs with a line",
                     count, TimingBudget.seconds(wall), TimingBudget.seconds(wall) * 1e6 / Double(count), issues, withIssues))
        // Per pass of the 16 shapes: 2 no-header + 1 unreadable + 2 (cut short) + 1 end apart + 2 impossible = 8 issues.
        #expect(issues == count / inputs.count * 8)
        #expect(notApplicable == count / inputs.count)
        expectWithinReferenceTimingBudget("Issues structure detector, 100k probes", measured: wall,
                                          budget: .seconds(5), loadBefore: loadBefore)
    }
}
