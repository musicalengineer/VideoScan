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

    @Test("the rule change bumps the analyzer version (a stored result judged by v1 is re-measured)")
    func analyzerVersionBumped() {
        #expect(AVSyncReport.currentAnalyzerVersion == 2)
    }
}
