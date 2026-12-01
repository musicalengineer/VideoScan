// SoundGradeResultStoreTests.swift — the Sound Quality grades' session store
// (docs/design/issues.md §SG-6, §8): keyed by the file's whole-file digest,
// the analyzer version and the policy; answers only for the digest the caller
// holds NOW and only for the current analyzer and policy (truth, rule 1);
// FIFO-capped; and the words Media Info and the Inspector show.
//
// Pure: no ffmpeg, no file, no catalog.

import Foundation
import SwiftUI
import Testing
import VideoScanCore
@testable import VideoScan

enum SoundGradeFixture {
    static let hiss = "Background noise: the quiet parts are only 17 dB under the loud parts"
    static let hum = "Mains hum at 60 Hz, 24 dB under the programme"
    static let when = Date(timeIntervalSince1970: 1_800_000_000)

    /// A report with `grade` and one finding per sentence (minor for B, major for C).
    static func report(_ grade: SoundGrade?, _ sentences: [String] = [], notGraded: SoundNotGraded? = nil,
                       facts: [SoundFact] = []) -> SoundGradeReport {
        let findings = sentences.map {
            SoundFinding(kind: .noiseFloor, severity: grade == .c ? .major : .minor, sentence: $0)
        }
        return SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity,
                                quality: SoundQualityReport(grade: grade, notGraded: notGraded, findings: findings,
                                                            facts: facts),
                                analyzedAt: when)
    }

    static func digest(_ n: Int) -> String { String(format: "%064x", n) }
}

@MainActor
@Suite("Sound Grade — the session store (truth)")
struct SoundGradeResultStoreTests {
    typealias F = SoundGradeFixture

    @Test("kept only with a digest; found only by the file's CURRENT digest")
    func keyedByDigest() {
        let store = SoundGradeResultStore()
        let report = F.report(.b, [F.hiss])
        #expect(!store.record(report, digest: nil, filename: "clip.mov"), "no digest, no identity: not kept")
        #expect(store.isEmpty)
        #expect(store.record(report, digest: F.digest(1), filename: "clip.mov", at: F.when))
        #expect(store.count == 1 && store.revision == 1)
        let entry = store.entry(forDigest: F.digest(1))
        #expect(entry?.report == report && entry?.filename == "clip.mov" && entry?.measuredAt == F.when)
        #expect(entry?.key == SoundGradeResultStore.Key(digest: F.digest(1), analyzerVersion: 2, policyIdentity: "v3"))
        #expect(store.entry(forDigest: F.digest(2)) == nil, "changed bytes → another digest → nothing")
        #expect(store.entry(forDigest: nil) == nil)
    }

    @Test("a grade from an older analyzer or another policy is not shown")
    func currentRulesOnly() {
        let store = SoundGradeResultStore()
        var old = F.report(.a)
        old.analyzerVersion = SoundGradeReport.currentAnalyzerVersion - 1
        #expect(store.record(old, digest: F.digest(1), filename: "clip.mov"))
        #expect(store.entry(forDigest: F.digest(1)) == nil, "an older analyzer's grade")

        var tuned = SoundGradePolicy.default
        tuned.noiseMinorSNRDB = 40
        var other = F.report(.b, [F.hiss])
        other.policyIdentity = tuned.identity
        #expect(store.record(other, digest: F.digest(1), filename: "clip.mov"))
        #expect(store.entry(forDigest: F.digest(1)) == nil, "another policy's grade is not the default policy's")
        #expect(store.entry(forDigest: F.digest(1), policy: tuned)?.report == other)

        let current = F.report(.c, [F.hum])
        #expect(store.record(current, digest: F.digest(1), filename: "clip.mov"))
        #expect(store.entry(forDigest: F.digest(1))?.report == current)
        #expect(store.entry(forDigest: F.digest(1), policy: tuned)?.report == other,
                "each policy's grade is found under its own policy")
        #expect(store.count == 3)
    }

    @Test("a fresh grade of the same content replaces the earlier one")
    func freshReplaces() {
        let store = SoundGradeResultStore()
        store.record(F.report(.b, [F.hiss]), digest: F.digest(1), filename: "clip.mov")
        store.record(F.report(.a), digest: F.digest(1), filename: "copy of clip.mov")
        #expect(store.count == 1)
        #expect(store.entry(forDigest: F.digest(1))?.report.quality.grade == .a)
        #expect(store.entry(forDigest: F.digest(1))?.filename == "copy of clip.mov")
    }

    @Test("FIFO cap: the oldest goes first; a re-graded file is the newest again")
    func cap() {
        let store = SoundGradeResultStore()
        store.record(F.report(.a), digest: F.digest(1), filename: "first")
        store.record(F.report(.a), digest: F.digest(2), filename: "second")
        store.record(F.report(.b, [F.hiss]), digest: F.digest(1), filename: "first")   // refreshed
        for i in 0..<(SoundGradeResultStore.cap - 1) {
            store.record(F.report(.a), digest: F.digest(1_000 + i), filename: "f\(i)")
        }
        #expect(store.count == SoundGradeResultStore.cap)
        #expect(store.entry(forDigest: F.digest(2)) == nil, "the oldest was evicted")
        #expect(store.entry(forDigest: F.digest(1))?.report.quality.grade == .b, "the refreshed entry survives")
        #expect(store.entry(forDigest: F.digest(1_000 + SoundGradeResultStore.cap - 2)) != nil)
    }
}

@Suite("Sound Grade — the words Media Info and the Inspector show")
struct SoundGradeLineWordsTests {
    typealias F = SoundGradeFixture

    @Test("A, B and C")
    func grades() {
        // " (preliminary)" while the sound detector has not been declared checked (Codex #417-9).
        #expect(SoundGradeResultStore.line(for: F.report(.a)) == "A \u{2014} nothing found (preliminary)")
        #expect(SoundGradeResultStore.line(for: F.report(.b, [F.hiss]))
                == "B \u{2014} machine estimate \u{00B7} Background noise: the quiet parts are only 17 dB under the loud parts (preliminary)")
        #expect(SoundGradeResultStore.line(for: F.report(.c, [F.hum, F.hiss]))
                == "C \u{2014} machine estimate \u{00B7} Mains hum at 60 Hz, 24 dB under the programme (and 1 more) (preliminary)")
        #expect(SoundGradeResultStore.line(for: F.report(.c, [F.hum, F.hiss, "x"])).hasSuffix("(and 2 more) (preliminary)"))
    }

    @Test("not graded: each reason in words", arguments: [
        (SoundNotGraded.noSound, "not graded \u{2014} no sound track"),
        (.silent, "not graded \u{2014} silent throughout (preliminary)"),   // a measured answer (Codex #420-8)
        (.decodeStoppedEarly, "not graded \u{2014} the sound could not be read to the end"),
        (.tooShort, "not graded \u{2014} too little sound to judge"),
        (.unknown("wowAndFlutter"), "not graded \u{2014} a reason this version does not know (wowAndFlutter)")])
    func notGraded(_ reason: SoundNotGraded, _ words: String) {
        #expect(SoundGradeResultStore.line(for: F.report(nil, notGraded: reason)) == words)
    }

    @Test("a report with no letter and no reason never reads as a grade")
    func noLetterNoReason() {
        #expect(SoundGradeResultStore.line(for: F.report(nil)) == "not graded \u{2014} not analyzed")
    }

    @Test("the tooltip lists every finding, the facts, the analyzer and 'measured this session'")
    @MainActor
    func help() throws {
        let store = SoundGradeResultStore()
        let report = F.report(.c, [F.hum, F.hiss],
                              facts: [SoundFact(kind: SoundFact.dualMono, sentence: "Dual mono: both channels carry the same sound")])
        store.record(report, digest: F.digest(1), filename: "clip.mov", at: F.when)
        let entry = try #require(store.entry(forDigest: F.digest(1)))
        let lines = SoundGradeResultStore.help(for: entry).components(separatedBy: "\n")
        #expect(lines.first == "Sound Quality C \u{2014} a machine estimate from measured facts, not a judgement by ear.")
        #expect(lines.contains("\u{2022} " + F.hum) && lines.contains("\u{2022} " + F.hiss))
        #expect(lines.contains("Also noted: Dual mono: both channels carry the same sound"))
        let last = try #require(lines.last)
        #expect(last.hasPrefix("Analyzer v2, policy v3 \u{2014} measured this session ("), "\(last)")

        store.record(F.report(.a), digest: F.digest(2), filename: "a.mov", at: F.when)
        let a = SoundGradeResultStore.help(for: try #require(store.entry(forDigest: F.digest(2))))
        #expect(a.contains("\nNothing found.\n"))
        store.record(F.report(nil, notGraded: .noSound), digest: F.digest(3), filename: "n.mov", at: F.when)
        let n = SoundGradeResultStore.help(for: try #require(store.entry(forDigest: F.digest(3))))
        #expect(n.hasPrefix("Sound Quality: not graded \u{2014} no sound track.\n") && n.contains("measured this session"))
    }

    /// Review round 2: only the first sound track is decoded, and nothing said so.
    @Test("several sound tracks: the line, the tooltip, the job row and the log all say only track 1 was graded")
    @MainActor
    func firstTrackOnly() throws {
        let fact = SoundFact.firstTrack(of: 2)
        #expect(SoundGradeResultStore.line(for: F.report(.a, facts: [fact])) == "A \u{2014} nothing found (preliminary) \u{00B7} track 1 of 2")
        #expect(SoundGradeResultStore.line(for: F.report(.b, [F.hiss, F.hum], facts: [fact]))
                == "B \u{2014} machine estimate \u{00B7} \(F.hiss) (and 1 more) (preliminary) \u{00B7} track 1 of 2")
        #expect(SoundGradeResultStore.line(for: F.report(nil, notGraded: .silent, facts: [SoundFact.firstTrack(of: 3)]))
                == "not graded \u{2014} silent throughout (preliminary) \u{00B7} track 1 of 3")
        // The verb's log line (Check for Issues): the fact is a note of the sound run, on every kind of answer.
        typealias J = IssuesCheckJobFixture
        let said = "Sound track 1 of 2 graded; the others were not listened to"
        for report in [F.report(.a, facts: [fact]), F.report(.c, [F.hum], facts: [fact]),
                       F.report(nil, notGraded: .silent, facts: [fact])] {
            let line = IssuesCheckJob.logLine(file: J.file("two.mov"), outcome: .checked(J.runs(.success(report))))
            #expect(line.contains("(noted: \(said))"), "\(line)")
        }
        #expect(IssuesCheckJob.logLine(file: J.file("two.mov"), outcome: .checked(J.runs(.success(F.report(.a, facts: [fact])))))
                == "check for issues: two.mov \u{2014} No issues found (noted: \(said)) \u{00B7} sound A \u{00B7} preliminary."
                + " \(J.checkedBoth) \(J.stamps)")
        let store = SoundGradeResultStore()
        store.record(F.report(.a, facts: [fact]), digest: F.digest(1), filename: "two.mov", at: F.when)
        let help = SoundGradeResultStore.help(for: try #require(store.entry(forDigest: F.digest(1))))
        #expect(help.components(separatedBy: "\n").contains("Also noted: Sound track 1 of 2 graded; the others were not listened to"))
        // One track: nothing is added anywhere.
        #expect(SoundGradeResultStore.line(for: F.report(.a)) == "A \u{2014} nothing found (preliminary)")
    }

    /// Rick 2026-11-29: brief silence is tolerated — recorded and said, the file not marked down.
    @Test("a tolerated quiet stretch: the line stays 'A — nothing found'; the tooltip and the log line say it")
    @MainActor
    func toleratedQuietStretch() throws {
        let fact = SoundFact(kind: SoundFact.quietStretches, sentence: "The sound stops for 15 s at 0:15")
        let side = SoundFact(kind: SoundFact.oneSideQuietStretches,
                             sentence: "The right channel goes quiet for 12 s at 0:09 while the left carries on")
        let report = F.report(.a, facts: [fact])
        #expect(SoundGradeResultStore.line(for: report) == "A \u{2014} nothing found (preliminary)")
        typealias J = IssuesCheckJobFixture
        #expect(IssuesCheckJob.logLine(file: J.file("a.mov"), outcome: .checked(J.runs(.success(report))))
                .contains("No issues found (noted: The sound stops for 15 s at 0:15) \u{00B7} sound A"))
        let both = F.report(.b, [F.hiss], facts: [fact, side])
        #expect(IssuesCheckJob.logLine(file: J.file("a.mov"), outcome: .checked(J.runs(.success(both))))
                .contains("1 issue (minor): \(F.hiss) (noted: The sound stops for 15 s at 0:15;"
                          + " The right channel goes quiet for 12 s at 0:09 while the left carries on) \u{00B7} sound B"))
        let store = SoundGradeResultStore()
        store.record(report, digest: F.digest(1), filename: "a.mov", at: F.when)
        let help = SoundGradeResultStore.help(for: try #require(store.entry(forDigest: F.digest(1))))
        #expect(help.components(separatedBy: "\n").contains("Also noted: The sound stops for 15 s at 0:15"))
        // Dual mono is a fact too: every fact is a note in the Issues list, so the log line lists it.
        let dual = F.report(.a, facts: [SoundFact(kind: SoundFact.dualMono, sentence: "Both channels are the same (dual mono)")])
        #expect(IssuesCheckJob.logLine(file: J.file("a.mov"), outcome: .checked(J.runs(.success(dual))))
                .contains("(noted: Both channels are the same (dual mono))"))
    }

    @Test("colours: A green, B yellow, C orange; red is kept for damaged or broken sound (Rick 2026-11-29); not graded secondary")
    func tint() {
        #expect(SoundGradeLine.tint(.a) == .green && SoundGradeLine.tint(.b) == .yellow)
        #expect(SoundGradeLine.tint(.c) == .orange && SoundGradeLine.tint(nil) == .secondary)
        #expect(SoundGradeLine.symbol(.a) == "checkmark.circle" && SoundGradeLine.symbol(.b) == "exclamationmark.triangle")
        #expect(SoundGradeLine.symbol(.c) == "xmark.octagon" && SoundGradeLine.symbol(nil) == "questionmark.circle")
    }
}
