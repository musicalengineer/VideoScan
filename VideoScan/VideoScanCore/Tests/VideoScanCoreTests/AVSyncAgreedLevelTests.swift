// AVSyncAgreedLevelTests.swift — GH #539: the in-sync verdict judges the level
// the windows agree on, not the single worst window. On interpolated (Topaz-
// like) footage one window can read the picture half a frame (~16 ms) off; the
// worst-window rule then flagged a file whose sound sat inside the band.
// Pure: hand-made windows through AVSyncAnalyzer.judge.

import Foundation
import Testing
@testable import VideoScanCore

struct AVSyncAgreedLevelTests {

    /// Windows 20 s every 10 s with these shifts (s, ms; s < 0 late).
    static func judged(_ shifts: [Double], policy: AVSyncPolicy = .default) -> AVSyncReport {
        let windows = shifts.enumerated().map { i, s -> AVSyncWindow in
            var w = AVSyncWindow(startSeconds: Double(i) * 10, durationSeconds: 20)
            w.soundLagMs = s
            w.pictureLagMs = 0
            return w
        }
        var report = AVSyncReport(policyIdentity: policy.identity, verdict: .couldNotMeasure(.noSharedSound),
                                  overlapStartSeconds: 0, overlapEndSeconds: Double(shifts.count - 1) * 10 + 20,
                                  windows: windows)
        AVSyncAnalyzer.judge(&report, policy: policy)
        return report
    }

    @Test("#539 as measured: −57.5, −55.4, −55.4, −70.5 ms (one window half a frame off) reads in sync, and says so truthfully")
    func oneScatteredWindowIsInSync() {
        let report = Self.judged([-57.5, -55.4, -55.4, -70.5])
        guard case let .inSync(within, measured, total, _, setAside, scatter) = report.verdict else {
            Issue.record("expected in sync: \(report.sentence)"); return
        }
        #expect(abs(within - 57.5) < 0.01, "within counts only the windows inside the band")
        #expect(measured == 3 && total == 4 && setAside == 0)
        #expect(scatter == AVSyncScatter(count: 1, worstMs: -70.5))
        #expect(report.sentence == "in sync: sound within 58 ms of the picture across 3 of 4 windows"
                + " (1 more read 71 ms late, within the scatter around the rest)", "\(report.sentence)")
    }

    @Test("a longer file: one noisy window among many at 50 ms late is in sync; several read up to the worst")
    func scatterInALongFile() {
        var shifts = [Double](repeating: -50, count: 30)
        shifts[7] = -64; shifts[19] = -66
        let report = Self.judged(shifts)
        #expect(report.verdict.isInSync, "\(report.sentence)")
        #expect(report.sentence.hasSuffix("(2 more read up to 66 ms late, within the scatter around the rest)"),
                "\(report.sentence)")
    }

    @Test("early side: level 25 ms early with one window at 38 ms early is in sync")
    func earlyScatter() {
        let report = Self.judged([25, 24, 26, 25, 38, 25])
        #expect(report.verdict.isInSync, "\(report.sentence)")
    }

    // MARK: What must still be flagged

    @Test("the level itself outside the band is an offset, even when one window falls inside")
    func levelOutsideBandIsOffset() {
        let report = Self.judged([-66, -65, -64, -65, -52, -66])
        guard case let .offset(shift) = report.verdict else { Issue.record("expected offset: \(report.sentence)"); return }
        #expect(abs(shift + 65) < 1)
    }

    @Test("windows that do not agree on one level are never in sync, whatever their median")
    func disagreeingWindowsAreNotInSync() {
        let report = Self.judged([-40, -80, -40, -80, -40, -80, -40, -80])
        #expect(!report.verdict.isInSync, "\(report.sentence)")
    }

    @Test("a step across the band edge is still a jump, not in sync")
    func stepAcrossTheEdgeIsAJump() {
        let report = Self.judged([-45, -45, -46, -44, -45, -80, -81, -79, -80, -80])
        guard case .jump = report.verdict else { Issue.record("expected jump: \(report.sentence)"); return }
    }

    @Test("a run of consecutive windows beyond the band (set aside) is still a local shift")
    func localRunStillFlagged() {
        var shifts = [Double](repeating: -10, count: 20)
        for i in 8...10 { shifts[i] = -140 }
        let report = Self.judged(shifts)
        guard case .localShift = report.verdict else { Issue.record("expected local shift: \(report.sentence)"); return }
    }

    @Test("every window in band: unchanged words, no scatter note")
    func allInBandUnchanged() {
        let report = Self.judged([-20, -21, -19, -20])
        #expect(report.sentence == "in sync: sound within 21 ms of the picture across 4 of 4 windows", "\(report.sentence)")
    }

    @Test("a rule change bumps the analyzer version (a stored result judged by an older one is re-measured): 3 = GH #540, 4 = GH #541, 5 = #540 review R2")
    func analyzerVersionBumped() {
        #expect(AVSyncReport.currentAnalyzerVersion == 5)
    }

    // MARK: GH #540 — set-aside windows beyond the band, spread through the file

    @Test("#540: −50 / −75 ms alternating ×7 is never in sync — three windows beyond the band were set aside, not in a row")
    func alternatingSetAsideIsNotInSync() {
        let report = Self.judged([-50, -75, -50, -75, -50, -75, -50])
        #expect(!report.verdict.isInSync, "\(report.sentence)")
        // The spread is measured: the furthest window (75) from the level (50).
        #expect(report.verdict == .couldNotMeasure(.windowsDisagree(spreadMs: 25)), "\(report.sentence)")
        #expect(report.sentence == "could not measure: the windows disagree (spread ±25 ms)")
        #expect(report.windows.filter(\.isSetAside).count == 3, "the three were measured and set aside")
    }

    @Test("#540: the same bound as scatter — one set-aside window beyond the band below 10 windows, else 10 %")
    func setAsideShareBound() {
        var seven = [Double](repeating: -50, count: 7)
        seven[3] = -150
        #expect(Self.judged(seven).sentence
                == "in sync: sound within 50 ms of the picture across 6 of 7 windows (1 set aside as out of line with the rest)")
        seven[5] = -150
        #expect(!Self.judged(seven).verdict.isInSync, "2 of 7: \(Self.judged(seven).sentence)")

        var thirty = [Double](repeating: -50, count: 30)
        for i in [3, 11, 19] { thirty[i] = -150 }
        #expect(Self.judged(thirty).verdict.isInSync, "3 of 30 is 10 %: \(Self.judged(thirty).sentence)")
        thirty[26] = -150
        let four = Self.judged(thirty)
        #expect(four.verdict == .couldNotMeasure(.windowsDisagree(spreadMs: 100)), "4 of 30 is over 10 %: \(four.sentence)")
    }

    @Test("#540: set-aside windows INSIDE the band are not a verdict — every window read in sync")
    func setAsideInsideTheBandStaysInSync() {
        let report = Self.judged([-10, -45, -10, -45, -10, -45, -10])
        #expect(report.sentence
                == "in sync: sound within 10 ms of the picture across 4 of 7 windows (3 set aside as out of line with the rest)")
    }

    @Test("R2 (review of #540): windows beyond the band — kept as scatter plus set aside — share ONE bound")
    func scatterAndSetAsideShareOneBound() {
        let five = Self.judged([-50, -66, -50, -150, -50])
        #expect(!five.verdict.isInSync, "2 of 5 windows read beyond the band: \(five.sentence)")
        // The spread said reaches the furthest window that gave a shift, set aside or not.
        #expect(five.verdict == .couldNotMeasure(.windowsDisagree(spreadMs: 100)), "\(five.sentence)")
        var thirty = [Double](repeating: -50, count: 30)
        for i in [3, 9] { thirty[i] = -66 }
        for i in [14, 20, 26] { thirty[i] = -150 }
        let r = Self.judged(thirty)
        #expect(!r.verdict.isInSync, "5 of 30 (17 %) beyond the band, the bound is 10 %: \(r.sentence)")
        // At the bound: 2 scatter + 1 set aside of 30 is 10 % — still in sync, both said.
        thirty[20] = -50; thirty[26] = -50
        #expect(Self.judged(thirty).sentence == "in sync: sound within 50 ms of the picture across 27 of 30 windows"
                + " (2 more read up to 66 ms late, within the scatter around the rest; 1 set aside as out of line with the rest)",
                "\(Self.judged(thirty).sentence)")
    }

    @Test("#540: a tuned share is judged by its own number")
    func tunedSetAsideShare() {
        var loose = AVSyncPolicy.default
        loose.scatterSmallFileWindows = 0   // always the fraction…
        loose.maxScatterFraction = 0.5      // …and half may be out of line
        let report = Self.judged([-50, -75, -50, -75, -50, -75, -50], policy: loose)
        #expect(report.verdict.isInSync, "\(report.sentence)")
    }
}

/// The reviewer's RED tests on the first #539 rule (7d87dd203), which admitted
/// two-level files, long excursions and far windows as "scatter" — plus the
/// bounds that now define scatter (count, distance, adjacency).
struct AVSyncAgreedLevelReviewTests {
    static func judged(_ s: [Double]) -> AVSyncReport { AVSyncAgreedLevelTests.judged(s) }

    @Test("F1: half the windows beyond the band (two levels −50 / −70) is not in sync — and never an offset inside the band")
    func halfBeyondTheBand() {
        let r = Self.judged([-50, -70, -50, -70, -50, -70])
        #expect(!r.verdict.isInSync, "\(r.sentence)")
        if case .offset = r.verdict { Issue.record("an offset of the in-band median contradicts the band: \(r.sentence)") }
    }

    @Test("F1b: four windows, two at 70 ms late, is not in sync")
    func twoOfFour() {
        let r = Self.judged([-50, -70, -70, -50]); #expect(!r.verdict.isInSync, "\(r.sentence)")
    }

    @Test("F2: five consecutive windows beyond the band (a slow excursion to 70 ms late) is a local shift")
    func sustainedExcursion() {
        let r = Self.judged([-50, -52, -56, -62, -68, -70, -68, -62, -56, -52, -50])
        #expect(!r.verdict.isInSync, "\(r.sentence)")
        guard case .localShift = r.verdict else { Issue.record("expected a local shift: \(r.sentence)"); return }
    }

    @Test("F3: two adjacent windows at 72 ms early are not scatter")
    func farBeyondEarlyLimit() {
        let r = Self.judged([10, 30, 20, 10, 72, 72, 30, 20, 10]); #expect(!r.verdict.isInSync, "\(r.sentence)")
    }

    @Test("F3b: windows at 110 ms late are not scatter")
    func farBeyondLateLimit() {
        let r = Self.judged([-48, -110, -58, -68, -48, -68, -58, -110, -48]); #expect(!r.verdict.isInSync, "\(r.sentence)")
    }

    @Test("F4: three windows, one 79 ms late — two windows cannot vouch for a third")
    func threeWindows() {
        let r = Self.judged([-59, -79, -59]); #expect(!r.verdict.isInSync, "\(r.sentence)")
    }

    @Test("F5: the scatter note never calls an early window late")
    func scatterBothSides() {
        let r = Self.judged([-30, 35, -20, -10, -30, -20, -75, -10, -20])
        if r.verdict.isInSync { #expect(!r.sentence.contains("2 more read up to 75 ms late"), "\(r.sentence)") }
    }

    @Test("F6: a scatter window is never worded as the stated bound")
    func scatterRounding() {
        let r = Self.judged([-60, -60, -60, -60.4, -60, -60])
        #expect(!(r.sentence.contains("within 60 ms") && r.sentence.contains("read 60 ms late")), "\(r.sentence)")
        #expect(r.sentence.contains("1 more read 61 ms late"), "\(r.sentence)")
    }

    // MARK: The bounds

    @Test("distance: 20 ms from the in-band level is scatter; 21 ms is a lone window set aside as out of line (the older rule), never scatter")
    func allowanceEdge() {
        guard case let .inSync(_, _, _, _, setAside, scatter) = Self.judged([-50, -50, -50, -70, -50, -50]).verdict else {
            Issue.record("20 ms from the level should be scatter"); return
        }
        #expect(scatter?.count == 1 && setAside == 0)
        let far = Self.judged([-50, -50, -50, -71, -50, -50])
        guard case let .inSync(_, _, _, _, farSetAside, farScatter) = far.verdict else {
            Issue.record("a lone window 21 ms out is set aside: \(far.sentence)"); return
        }
        #expect(farScatter == nil && farSetAside == 1, "\(far.sentence)")
    }

    @Test("adjacency: two scatter windows in a row in a long file are a local shift, not scatter")
    func adjacentScatter() {
        var shifts = [Double](repeating: -50, count: 30)
        shifts[12] = -65; shifts[13] = -66
        let r = Self.judged(shifts)
        guard case .localShift = r.verdict else { Issue.record("expected a local shift: \(r.sentence)"); return }
    }

    @Test("count: at most 10 % of windows (one below 10) may be scatter")
    func countBound() {
        var thirty = [Double](repeating: -50, count: 30)
        for i in [3, 11, 19] { thirty[i] = -65 }
        #expect(Self.judged(thirty).verdict.isInSync, "3 of 30 is 10 %")
        thirty[26] = -65
        #expect(!Self.judged(thirty).verdict.isInSync, "4 of 30 is over 10 %")
        #expect(!Self.judged([-50, -65, -50, -50, -65, -50, -50, -50]).verdict.isInSync, "2 of 8")
    }

    @Test("an out-of-band level keeps its offset: kept windows beyond the band are the level, not a local run")
    func offsetIsNotALocalRun() {
        let r = Self.judged([-80, -81, -79, -80, -80, -82, -78, -80])
        guard case let .offset(shift) = r.verdict else { Issue.record("expected offset: \(r.sentence)"); return }
        #expect(abs(shift + 80) < 1)
    }
}

/// Reviewer round 2 on 53dfa1c42: verdict ORDER — a drift's tail is not a
/// local shift; an unmeasured window does not split a run.
struct AVSyncAgreedLevelRound2Tests {
    static func judged(_ s: [Double]) -> AVSyncReport { AVSyncAgreedLevelTests.judged(s) }

    /// nil = a window that could not be measured (no movement).
    static func judged(gaps shifts: [Double?]) -> AVSyncReport {
        let windows = shifts.enumerated().map { i, s -> AVSyncWindow in
            var w = AVSyncWindow(startSeconds: Double(i) * 10, durationSeconds: 20)
            if let s { w.soundLagMs = s; w.pictureLagMs = 0 } else { w.notMeasured = .noMovement }
            return w
        }
        var report = AVSyncReport(policyIdentity: AVSyncPolicy.default.identity, verdict: .couldNotMeasure(.noSharedSound),
                                  overlapStartSeconds: 0, overlapEndSeconds: Double(shifts.count - 1) * 10 + 20,
                                  windows: windows)
        AVSyncAnalyzer.judge(&report, policy: .default)
        return report
    }

    @Test("R1: a steady drift from 0 to 100 ms late is a drift, not a local shift")
    func driftAcrossTheEdgeIsStillADrift() {
        let r = Self.judged((0...20).map { -5.0 * Double($0) })
        guard case .drift = r.verdict else { Issue.record("expected drift: \(r.sentence)"); return }
    }

    @Test("R1b: a steady drift from 40 to 70 ms late is a drift, not a local shift")
    func shortDriftAcrossTheEdge() {
        let r = Self.judged((0...10).map { -40.0 - 3.0 * Double($0) })
        guard case .drift = r.verdict else { Issue.record("expected drift: \(r.sentence)"); return }
    }

    @Test("R1c: a steady drift from 10 to 50 ms early is a drift")
    func earlyDriftAcrossTheEdge() {
        let r = Self.judged((0...10).map { 10.0 + 4.0 * Double($0) })
        guard case .drift = r.verdict else { Issue.record("expected drift: \(r.sentence)"); return }
    }

    @Test("R2: two windows beyond the band either side of an unmeasured one are a run, not scatter")
    func aGapDoesNotSplitARun() {
        var shifts = [Double?](repeating: -50, count: 24)
        shifts[10] = -68; shifts[11] = nil; shifts[12] = -68
        let r = Self.judged(gaps: shifts)
        #expect(!r.verdict.isInSync, "\(r.sentence)")
        guard case .localShift = r.verdict else { Issue.record("expected a local shift: \(r.sentence)"); return }
    }

    @Test("order: a step still wins over a run (a jump stays a jump)")
    func jumpBeatsLocal() {
        let r = Self.judged([-20, -20, -20, -20, -80, -80, -80, -80, -80, -80])
        guard case .jump = r.verdict else { Issue.record("expected jump: \(r.sentence)"); return }
    }

    // MARK: GH #541 — a drift quotes the fitted line at the first and last kept
    // windows' centres, clamped to the readings (not at the ends of the file)

    /// The kept windows' centres (seconds) and shifts (ms), in order.
    static func kept(_ r: AVSyncReport) -> (times: [Double], shifts: [Double]) {
        let kept = r.windows.filter(\.isMeasured)
        return (kept.map(\.centreSeconds), kept.compactMap(\.shiftMs))
    }

    @Test("#541 as reported: −55, −55, −75 ms never says 45 or 85 — the line at the ends of the file, where no window sits")
    func threeWindowDriftQuotesWhatWasRead() {
        let r = Self.judged([-55, -55, -75])
        #expect(!r.sentence.contains("45") && !r.sentence.contains("85"), "\(r.sentence)")
        // Three windows are still enough for a drift verdict today (a minimum
        // count is an open question on #541); what it quotes is the line at
        // the first and last windows, within the readings.
        #expect(r.sentence == "sound drifts from 55 to 75 ms late over 20 seconds", "\(r.sentence)")
    }

    @Test("#541: a clean drift says the fitted line at its first and last windows and the time between them — not the line carried on to the ends of the file")
    func cleanDriftQuotesItsEnds() {
        let r = Self.judged((0...20).map { -5.0 * Double($0) })   // windows read 0 … 100 ms late, centres 0:10 … 3:30
        #expect(r.verdict == .drift(fromMs: 0, toMs: -100, overSeconds: 200), "\(r.verdict)")
        #expect(r.sentence == "sound drifts from 0 to 100 ms late over 3 minutes", "\(r.sentence)")
    }

    @Test("#541: the numbers a drift quotes stop at the first and last measured windows (the DECISION still does not: see the known-issue tests)")
    func driftStopsAtTheMeasuredWindows() {
        let middle: [Double?] = (0...10).map { -40.0 - 3.0 * Double($0) }
        let r = Self.judged(gaps: [nil, nil] + middle + [nil, nil])
        guard case let .drift(from, to, over) = r.verdict else { Issue.record("expected drift: \(r.sentence)"); return }
        #expect(abs(from + 40) < 0.001 && abs(to + 70) < 0.001 && abs(over - 100) < 0.001, "\(r.verdict)")
    }

    @Test("#541: whatever the series, a drift's two numbers lie within what the kept windows read, over the time between the first and last of them",
          arguments: [[-55, -55, -75], [-55, -55, -75, -75], [-40, -52, -49, -63, -58, -71, -70, -84],
                      [10, 14, 26, 22, 34, 38, 50, 46], [-60, -63, -66, -220, -72, -75, -78, -81, -84, -87, -90]])
    func driftNeverQuotesBeyondTheReadings(shifts: [Double]) {
        let r = Self.judged(shifts)
        guard case let .drift(from, to, over) = r.verdict else { Issue.record("expected drift: \(r.sentence)"); return }
        let (times, read) = Self.kept(r)
        let low = read.min() ?? 0, high = read.max() ?? 0
        #expect(from >= low - 0.001 && from <= high + 0.001 && to >= low - 0.001 && to <= high + 0.001,
                "\(r.sentence) — the windows read \(low) … \(high)")
        #expect(abs(over - ((times.last ?? 0) - (times.first ?? 0))) < 0.001, "\(r.sentence)")
    }

    // MARK: GH #541, OPEN (review R1) — the drift DECISION still rests on the
    // line carried over the whole shared stretch, unmeasured ends included,
    // while the quote stops at the measured windows. Whether to decide on the
    // measured span (and a minimum window count) waits for Rick's ruling on
    // #541. Known issues: the run stays green and lists them; when the rule
    // changes, withKnownIssue fails ("known issue was not recorded") and
    // these become ordinary tests.
    // (For Rick: withKnownIssue ≈ an expected-failure wrapper, xfail.)

    @Test("R1 (known issue, GH #541): a drift verdict quotes a change of at least maxDriftMs — else the windows never measured a drift",
          arguments: [[-40, -46, -52], [-30, -34, -38, -42, -46]] as [[Double]])
    func aDriftIsDecidedOnWhatItQuotes(shifts: [Double]) {
        let r = Self.judged(shifts)
        withKnownIssue("GH #541: the drift decision uses the line over the whole shared stretch; the quote does not") {
            guard case let .drift(from, to, _) = r.verdict else { return }   // any other verdict is not this finding
            #expect(abs(to - from) >= AVSyncPolicy.default.maxDriftMs,
                    "every window in band, quoted change \(abs(to - from)) ms < \(AVSyncPolicy.default.maxDriftMs): \(r.sentence)")
        }
    }

    @Test("R1b (known issue, GH #541): four in-band windows 6 ms apart in the middle of a file are not a drift because the ends went unmeasured")
    func unmeasuredEndsDoNotMakeADrift() {
        let r = Self.judged(gaps: [nil, nil, nil, -50, -52, -54, -56, nil, nil, nil])
        withKnownIssue("GH #541: the drift decision carries the line over the unmeasured ends") {
            #expect(!r.verdict.needsReview, "\(r.sentence)")   // today: "sound drifts from 50 to 56 ms late over 30 seconds"
        }
    }

    @Test("a tuned scatter policy is judged by its own numbers")
    func tunedScatter() {
        var strict = AVSyncPolicy.default
        strict.scatterAllowanceMs = 10
        let windows = [-57.5, -55.4, -55.4, -70.5].enumerated().map { i, s -> AVSyncWindow in
            var w = AVSyncWindow(startSeconds: Double(i) * 10, durationSeconds: 20); w.soundLagMs = s; w.pictureLagMs = 0; return w
        }
        var r = AVSyncReport(policyIdentity: strict.identity, verdict: .couldNotMeasure(.noSharedSound),
                             overlapStartSeconds: 0, overlapEndSeconds: 50, windows: windows)
        AVSyncAnalyzer.judge(&r, policy: strict)
        #expect(!r.verdict.isInSync, "15 ms from the level is beyond a 10 ms allowance: \(r.sentence)")
        #expect(strict.identity != AVSyncPolicy.default.identity)
    }
}

/// Reviewer round 3 on 45afb5068: two distant blips are not one long shift.
struct AVSyncAgreedLevelRound3Tests {
    static func judged(_ s: [Double]) -> AVSyncReport { AVSyncAgreedLevelTests.judged(s) }

    @Test("S1: an 80 ms late offset with two far-apart set-aside windows is still an offset, not a long local shift")
    func offsetWithTwoDistantOutliersIsStillAnOffset() {
        var shifts = [Double](repeating: -80, count: 16)
        shifts[3] = -150; shifts[12] = -150
        let r = Self.judged(shifts)
        guard case let .offset(shift) = r.verdict else { Issue.record("expected offset: \(r.sentence)"); return }
        #expect(abs(shift + 80) < 1)
    }

    @Test("S1b: a drift 60 → 120 ms late with two far-apart set-aside windows is still a drift")
    func driftWithTwoDistantOutliersIsStillADrift() {
        var shifts = (0...20).map { -60.0 - 3.0 * Double($0) }
        shifts[4] = -220; shifts[16] = -260
        let r = Self.judged(shifts)
        guard case .drift = r.verdict else { Issue.record("expected drift: \(r.sentence)"); return }
    }

    @Test("S1c: a set-aside window inside the band breaks a run of set-aside windows beyond it")
    func inBandSetAsideBreaksARun() {
        var shifts = [Double](repeating: -50, count: 12)
        shifts[4] = -150; shifts[5] = 10; shifts[6] = -150
        let r = Self.judged(shifts)
        if case let .localShift(_, _, length) = r.verdict {
            #expect(length < 30, "two separate blips were joined into one: \(r.sentence)")
        }
    }

    @Test("an offset with two ADJACENT set-aside windows is still a short local shift (unchanged)")
    func adjacentOutliersStillLocal() {
        var shifts = [Double](repeating: -80, count: 16)
        shifts[7] = -150; shifts[8] = -150
        guard case let .localShift(_, _, length) = Self.judged(shifts).verdict else {
            Issue.record("expected a local shift"); return
        }
        #expect(length <= 20)
    }
}
