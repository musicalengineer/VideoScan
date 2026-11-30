// SoundGradeCycle4Tests.swift — policy v3 (2026-11-30, design §4): the four
// changes found by checking the first corpus regrade by hand.
//   1. Timing jumps are not judged where the container's timestamps are
//      inexact by design (ASF / WMV, RealMedia): a fact says so.
//   2. The jumps' total is kept, said (", 86 ms in all") and judged: a second
//      or more in all is major whatever the count.
//   3. "More than one a minute" is major only from five events up, so two
//      short dropouts in a 3-second clip are minor.
//   4. The log's notes list every such fact, in the report's order.
// Pure: made-up measurements through the grader; no signal, no file.

import Foundation
import Testing
@testable import VideoScanCore

struct SoundGradeCycle4Tests {
    static let notJudged = SoundFact(kind: "timingNotJudged",
                                     sentence: "Timing not judged: this format's timestamps are not exact")

    /// The clean ten-minute file with one edit.
    private func graded(_ policy: SoundGradePolicy = .default,
                        _ edit: (inout SoundMeasurements) -> Void) -> SoundQualityReport {
        var m = SoundGradeCases.clean()
        edit(&m)
        return SoundQualityGrader.grade(m, policy: policy)
    }

    /// A 3-second clip (a rate counts it as one minute).
    private func clip(_ policy: SoundGradePolicy = .default,
                      _ edit: (inout SoundMeasurements) -> Void) -> SoundQualityReport {
        graded(policy) {
            $0.durationSeconds = 3
            $0.soundingSeconds = 2.8
            edit(&$0)
        }
    }

    // MARK: 1. Timing not judged

    @Test("inexact timestamps: 2,934 'jumps' make no finding and no count; one fact says timing was not judged")
    func timingNotJudged() {
        let jittery = SoundEvents(count: 2_934, longestSeconds: 0.04, firstSeconds: [0.1, 0.2, 0.3])
        let judged = graded { $0.timingJumps = jittery }
        #expect(judged.grade == .c && judged.findings.map(\.kind) == [.timingJumps], "exact timestamps: judged")

        let report = graded {
            $0.timingJumps = jittery
            $0.timingJumpTotalSeconds = 61.5
            $0.timingJudged = false
        }
        #expect(report.grade == .a && report.findings.isEmpty, "\(report.findings)")
        #expect(report.facts == [Self.notJudged])
        #expect(report.sentence == "A: nothing found")
        #expect(SoundFact.timingNotJudged == "timingNotJudged", "the stored string")
    }

    @Test("timing not judged is said even when no jump was counted: a check that was not made is named")
    func timingNotJudgedWithoutJumps() {
        #expect(graded { $0.timingJudged = false }.facts == [Self.notJudged])
        #expect(graded { _ in }.facts.isEmpty, "exact timestamps and no jump: nothing to say")
    }

    @Test("timing not judged: dropouts and replayed stretches are still judged, and their facts keep their order")
    func theOtherBreaksAreStillJudged() {
        let found = graded {
            $0.timingJudged = false
            $0.dropouts = SoundEvents(count: 11, longestSeconds: 0.02, firstSeconds: [12])
            $0.repeatedBlocks = SoundEvents(count: 3, firstSeconds: [20, 30, 40])
        }
        #expect(found.grade == .c)
        #expect(found.findings.map(\.kind) == [.dropouts, .repeatedBlocks])
        #expect(found.findings.map(\.severity) == [.major, .minor])
        #expect(found.facts == [Self.notJudged])

        let said = graded {
            $0.timingJudged = false
            $0.dropouts = SoundEvents(count: 1, longestSeconds: 0.033, firstSeconds: [61])
            $0.repeatedBlocks = SoundEvents(count: 1, firstSeconds: [75])
            $0.timingJumps = SoundEvents(count: 40, longestSeconds: 3, firstSeconds: [5])
        }
        #expect(said.grade == .a && said.findings.isEmpty)
        #expect(said.facts.map(\.kind) == ["fewDropouts", "fewRepeatedBlocks", "timingNotJudged"])
    }

    @Test("a not-graded file says why it has no letter, not that its timing was not judged")
    func notGradedSaysNothingOfTiming() {
        let report = graded {
            $0.timingJudged = false
            $0.decodeStoppedEarly = true
        }
        #expect(report.grade == nil && report.notGraded == .decodeStoppedEarly && report.facts.isEmpty)
    }

    // MARK: 2. The jumps' total

    @Test("the total is said in the finding and in the fact, with an 'In all' evidence row")
    func totalIsSaid() throws {
        // Two joins of a stream-copy concat, two 21.3 ms steps back at each: 4 jumps, about 85 ms.
        let finding = try #require(graded {
            $0.timingJumps = SoundEvents(count: 4, longestSeconds: 0.0213, firstSeconds: [120, 120.02, 300, 300.02])
            $0.timingJumpTotalSeconds = 0.0852
        }.findings.first)
        #expect(finding.kind == .timingJumps && finding.severity == .minor)
        #expect(finding.sentence == "4 jumps in the sound's timing, the longest 21 ms, 85 ms in all")
        #expect(finding.evidence == [SoundEvidence("Count", "4"), SoundEvidence("Longest", "21 ms"),
                                     SoundEvidence("In all", "85 ms")])

        // Two in ten minutes: a fact — the same words, then where.
        let fact = graded {
            $0.timingJumps = SoundEvents(count: 2, longestSeconds: 0.043, firstSeconds: [61, 300])
            $0.timingJumpTotalSeconds = 0.086
        }
        #expect(fact.grade == .a)
        #expect(fact.facts == [SoundFact(kind: "fewTimingJumps",
                                         sentence: "2 jumps in the sound's timing, the longest 43 ms, 86 ms in all, at 1:01, 5:00")])

        // Seconds from one second up.
        let long = try #require(graded {
            $0.timingJumps = SoundEvents(count: 170, longestSeconds: 0.043, firstSeconds: [61])
            $0.timingJumpTotalSeconds = 7.2
        }.findings.first)
        #expect(long.sentence == "170 jumps in the sound's timing, the longest 43 ms, 7.2 s in all")
        #expect(long.evidence.last == SoundEvidence("In all", "7.2 s"))
    }

    @Test("no total kept (an older row), a total of zero, or one that is not a number: nothing is said of it and nothing judged",
          arguments: [nil, 0, -1, Double.nan] as [Double?])
    func noTotalNothingSaid(_ total: Double?) throws {
        let report = graded {
            $0.timingJumps = SoundEvents(count: 4, longestSeconds: 0.04, firstSeconds: [61])
            $0.timingJumpTotalSeconds = total
        }
        let finding = try #require(report.findings.first)
        #expect(finding.sentence == "4 jumps in the sound's timing, the longest 40 ms")
        #expect(finding.evidence.map(\.label) == ["Count", "Longest"])
        #expect(finding.severity == .minor && report.grade == .b)
    }

    @Test("a total of one second or more is major whatever the count; just under it changes nothing",
          arguments: [(0.999, 3, .minor), (1.0, 3, .major), (1.0, 1, .major), (7.2, 2, .major),
                      (0.999, 2, nil), (0.999, 1, nil)] as [(Double, Int, SoundFinding.Severity?)])
    func totalIsJudged(_ total: Double, _ count: Int, _ expected: SoundFinding.Severity?) {
        let report = graded {
            $0.timingJumps = SoundEvents(count: count, longestSeconds: 0.02, firstSeconds: [61])
            $0.timingJumpTotalSeconds = total
        }
        #expect(report.findings.first?.severity == expected, "\(report.findings)")
        #expect(report.findings.count == (expected == nil ? 0 : 1))
        // A thing is a finding or a fact, never both.
        #expect(report.facts.count == (expected == nil ? 1 : 0), "\(report.facts)")
    }

    @Test("the total's line is data: a tuned policy moves it; and with timing not judged a total judges nothing")
    func totalLineIsData() {
        let edit: (inout SoundMeasurements) -> Void = {
            $0.timingJumps = SoundEvents(count: 2, longestSeconds: 0.5, firstSeconds: [61])
            $0.timingJumpTotalSeconds = 7.2
        }
        #expect(graded(.default, edit).grade == .c)
        var lax = SoundGradePolicy()
        lax.timingJumpTotalMajorSeconds = 10
        #expect(graded(lax, edit).grade == .b, "one of 0.5 s is still minor")
        #expect(lax.identity.hasPrefix("v3~") && lax.identity != SoundGradePolicy.default.identity)
        let notJudged = graded {
            edit(&$0)
            $0.timingJudged = false
        }
        #expect(notJudged.grade == .a && notJudged.facts == [Self.notJudged])
    }

    // MARK: 3. A floor under "more than one a minute"

    @Test("a 3-second clip with two 89 ms dropouts is minor, not major: the rate tier needs five events",
          arguments: [(1, nil), (2, .minor), (4, .minor), (5, .major), (11, .major)] as [(Int, SoundFinding.Severity?)])
    func rateTierNeedsFive(_ count: Int, _ expected: SoundFinding.Severity?) {
        // Each break kind through its own field: the three share the one rule.
        for (kind, name, path) in SoundGradeCases.breakFields {
            let report = clip { $0[keyPath: path] = SoundEvents(count: count, longestSeconds: 0.089, firstSeconds: [1]) }
            #expect(report.findings.map(\.severity) == (expected.map { [$0] } ?? []), "\(name): \(report.findings)")
            #expect(report.findings.allSatisfy { $0.kind == kind })
            #expect(report.grade == (expected == nil ? .a : (expected == .minor ? .b : .c)), "\(name)")
        }
    }

    @Test("the floor is on the rate tier only: one break of 2 s, or jumps of a second in all, are major in any clip")
    func theOtherMajorTiersAreUnaffected() {
        #expect(clip { $0.dropouts = SoundEvents(count: 1, longestSeconds: 2) }.grade == .c)
        #expect(clip { $0.repeatedBlocks = SoundEvents(count: 2, longestSeconds: 2.5) }.grade == .c)
        #expect(clip {
            $0.timingJumps = SoundEvents(count: 2, longestSeconds: 0.6)
            $0.timingJumpTotalSeconds = 1.2
        }.grade == .c)
    }

    @Test("in a longer file the floor changes four events in three minutes (minor) and nothing above it")
    func floorInALongerFile() {
        let fourInThree = graded {
            $0.durationSeconds = 180
            $0.soundingSeconds = 170
            $0.dropouts = SoundEvents(count: 4, longestSeconds: 0.02, firstSeconds: [12])
        }
        #expect(fourInThree.findings.map(\.severity) == [.minor], "more than one a minute, but only four")
        let fiveInThree = graded {
            $0.durationSeconds = 180
            $0.soundingSeconds = 170
            $0.dropouts = SoundEvents(count: 5, longestSeconds: 0.02, firstSeconds: [12])
        }
        #expect(fiveInThree.findings.map(\.severity) == [.major])
        // Five in ten minutes is half a minute's rate: the floor alone never makes a major.
        #expect(graded { $0.dropouts = SoundEvents(count: 5, longestSeconds: 0.02) }.findings.map(\.severity) == [.minor])
    }

    @Test("the floor is data: a policy with a floor of two reads two dropouts in a short clip as major again")
    func floorIsData() {
        var v2 = SoundGradePolicy()
        v2.breakMajorMinCount = 2
        #expect(clip(v2) { $0.dropouts = SoundEvents(count: 2, longestSeconds: 0.089) }.grade == .c)
        var none = SoundGradePolicy()
        none.breakMajorMinCount = .nan
        #expect(clip(none) { $0.dropouts = SoundEvents(count: 40, longestSeconds: 0.089) }.grade == .b,
                "a floor that is not a number makes no major by rate (NaN compares false)")
    }

    // MARK: 4. The log's notes

    @Test("the log's notes: every fact but the channel shape and the track note, in the report's order")
    func logNotes() {
        var m = SoundGradeCases.clean()
        m.durationSeconds = 3_600
        m.soundingSeconds = 3_400
        m.channelCount = 1
        m.channels = [m.channels[0]]
        m.soundTrackCount = 2
        m.timingJudged = false
        m.integratedLUFS = -44.1
        m.quietStretches = SoundQuietStretches(count: 1, totalSeconds: 15, longestSeconds: 15, longestStartSeconds: 15,
                                               firstStartSeconds: [15])
        m.dropouts = SoundEvents(count: 1, longestSeconds: 0.033, firstSeconds: [723])
        m.spectrum?.noise = SoundGradeCases.noise(6)
        let report = SoundQualityGrader.grade(m)
        #expect(report.grade == .a && report.findings.isEmpty)
        #expect(report.facts.map(\.kind) == ["mono", "quietStretches", "fewDropouts", "timingNotJudged", "quiet",
                                             "steadySound", "firstTrackOnly"])
        #expect(report.logNotes == [
            "The sound stops for 15 s at 0:15",
            "1 dropout to silence, the longest 33 ms, at 12:03",
            "Timing not judged: this format's timestamps are not exact",
            "Quiet: -44.1 LUFS",
            "Steady sound throughout: no quiet parts to judge the background noise by",
        ])
        #expect(report.trackNote == "track 1 of 2", "the track is said by its own note, once")
        // A fact a newer analyzer wrote is listed too: it is not one this build knows to leave out.
        let later = SoundQualityReport(grade: .a, facts: [SoundFact(kind: "wowAndFlutter", sentence: "Wow: 0.3 %"),
                                                          SoundFact(kind: SoundFact.dualMono, sentence: "x"),
                                                          SoundFact(kind: SoundFact.monoInStereo, sentence: "y")])
        #expect(later.logNotes == ["Wow: 0.3 %"])
        #expect(SoundQualityReport(grade: .a).logNotes.isEmpty)
    }

    // MARK: Stored shape and versions

    @Test("a row stored before these fields decodes as 'timing judged, no total kept'; the new fields round-trip")
    func storedShape() throws {
        var m = SoundGradeCases.clean()
        m.timingJumps = SoundEvents(count: 4, longestSeconds: 0.0213, firstSeconds: [120])
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m))
        var object = try #require(encoded as? [String: Any])
        #expect(object["timingJudged"] as? Bool == true)
        #expect(object["timingJumpTotalSeconds"] == nil, "no total is no key, as in an older row")
        object["timingJudged"] = nil
        let old = try JSONDecoder().decode(SoundMeasurements.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old == m && old.timingJudged && old.timingJumpTotalSeconds == nil)
        #expect(SoundQualityGrader.grade(old) == SoundQualityGrader.grade(m))

        m.timingJudged = false
        m.timingJumpTotalSeconds = 0.0852
        let back = try JSONDecoder().decode(SoundMeasurements.self, from: JSONEncoder().encode(m))
        #expect(back == m && !back.timingJudged && back.timingJumpTotalSeconds == 0.0852)
    }

    @Test("the measurements changed, so the analyzer is version 2: a version 1 row is stale and due a re-measure")
    func analyzerVersion() {
        #expect(SoundGradeReport.currentAnalyzerVersion == 2)
        var row = SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity,
                                   quality: SoundQualityReport(grade: .a), analyzedAt: Date(timeIntervalSince1970: 0))
        #expect(row.analyzerVersion == 2 && !row.isStale())
        row.analyzerVersion = 1
        #expect(row.isStale(), "it kept no total and was graded before the format was looked at")
        row.analyzerVersion = 3
        #expect(!row.isStale(), "a newer analyzer's row is never re-measured by this build")
    }

    @Test("isolation: a file of no length, a huge count and a huge total make words and a letter, never a trap")
    func poisoned() {
        let report = graded {
            $0.durationSeconds = 0
            $0.timingJumps = SoundEvents(count: .max, longestSeconds: .nan, firstSeconds: [.nan, .infinity])
            $0.timingJumpTotalSeconds = 1e300
        }
        #expect(report.grade == .c)
        #expect(report.findings.first?.sentence.hasSuffix(" in all") == true, "\(report.findings)")
        let none = graded {
            $0.durationSeconds = .nan
            $0.timingJudged = false
            $0.timingJumps = SoundEvents(count: -3, longestSeconds: -.infinity)
            $0.timingJumpTotalSeconds = -.infinity
        }
        #expect(none.grade == .a && none.facts == [Self.notJudged])
    }
}
