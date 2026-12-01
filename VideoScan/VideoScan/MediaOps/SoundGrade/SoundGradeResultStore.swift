// SoundGradeResultStore.swift
// ONE SENTENCE: this session's Sound Quality grades, keyed by the file's
// whole-file digest, the analyzer version and the policy that judged it, so
// a "Sound quality" line is shown only for the exact content that was graded
// and only by today's rules.
//
// Feature store (CLAUDE.md rule 12, #337): owned by MediaFileOperationsCenter
// (`soundGrades`), never an `extension VideoScanModel`. SESSION MEMORY ONLY:
// Check for Issues (IssuesCheckJob) records the sound report behind its
// `sound` run here, for the letter line; the runs themselves are in
// IssueRunStore and in videoscan.log (one line per file) until the
// `issue_runs` table (docs/design/issues.md §6) is built. Nothing here
// touches the catalog.
//
// TRUTH (rule 1): `entry(forDigest:)` answers only for the digest the caller
// holds NOW, and only for a grade from the CURRENT analyzer and the asked
// policy — a file whose bytes changed, or a grade from an older rule, shows
// nothing rather than a stale letter. (The design's "stale row still shown,
// marked" belongs to the stored table; in one session the analyzer cannot
// change, so here it would only ever be a wrong answer.)
//
// MEMORY: one SoundGradeReport per entry — the findings (a sentence and a few
// labelled numbers each) plus SoundMeasurements (per-channel numbers and the
// first few times of each event kind): about 2–6 KB. FIFO-capped at `cap`
// (2,000) entries ⇒ worst case ≈ 12 MB, typically well under 1 MB. The cap
// is larger than A/V sync's 100 because this verb takes a whole selection.
//
// (For Rick: @MainActor ObservableObject ≈ a main-thread-only C++ model
// object with a change signal SwiftUI subscribes to.)

import Combine
import Foundation
import VideoScanCore

@MainActor
final class SoundGradeResultStore: ObservableObject {

    struct Key: Hashable, Sendable {
        /// Whole-file SHA-256 (CatalogCommit.digest) — identity, never the path.
        let digest: String
        let analyzerVersion: Int
        /// SoundGradePolicy.identity of the policy that judged it.
        let policyIdentity: String
    }

    struct Entry: Identifiable, Sendable {
        let id = UUID()
        let key: Key
        let report: SoundGradeReport
        /// The file that was read (a second copy of the same content shares the grade).
        let filename: String
        let measuredAt: Date
    }

    static let cap = 2_000

    /// Bumped on every write so observers re-render.
    @Published private(set) var revision = 0
    private var entries: [Key: Entry] = [:]
    /// Oldest first.
    private var order: [Key] = []

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    /// Keep a grade. Refused (false) without a digest — identity is the
    /// whole-file SHA-256. A fresh grade under the same key replaces the
    /// earlier one and is the newest again.
    @discardableResult
    func record(_ report: SoundGradeReport, digest: String?, filename: String, at date: Date = Date()) -> Bool {
        guard let digest else { return false }
        let key = Key(digest: digest, analyzerVersion: report.analyzerVersion, policyIdentity: report.policyIdentity)
        if entries[key] != nil, let index = order.lastIndex(of: key) { order.remove(at: index) }
        order.append(key)
        entries[key] = Entry(key: key, report: report, filename: filename, measuredAt: date)
        if order.count > Self.cap {
            // One pass, however far over: removeFirst(n) is O(count) once.
            let excess = order.count - Self.cap
            for evicted in order.prefix(excess) { entries[evicted] = nil }
            order.removeFirst(excess)
        }
        revision += 1
        return true
    }

    /// The grade of content `digest` by the current analyzer and `policy`;
    /// nil otherwise. O(1): the key is built, not searched for.
    func entry(forDigest digest: String?, policy: SoundGradePolicy = .default) -> Entry? {
        guard let digest else { return nil }
        return entries[Key(digest: digest, analyzerVersion: SoundGradeReport.currentAnalyzerVersion,
                           policyIdentity: policy.identity)]
    }

    // MARK: The words (pure, tested)

    /// What follows "Sound quality:" in Media Info and the Inspector:
    /// "A — nothing found", "B — machine estimate · <the top finding>",
    /// "not graded — no sound track" — each ending " · track 1 of N" when
    /// the file holds several sound tracks (only the first is heard).
    nonisolated static func line(for report: SoundGradeReport) -> String {
        report.quality.withTrackNote(gradeLine(report.quality) + preliminaryMark(report))
    }

    /// " (preliminary)" while the sound detector at this report's version has
    /// not been declared checked — the Issues list's one predicate
    /// (IssueDetectors.isPreliminary; Codex #417-9) — whenever the detector
    /// MEASURED an answer: a grade, or "silent throughout" (Codex #420-8), as
    /// the sound adapter decides. Nothing when nothing was measured.
    nonisolated static func preliminaryMark(_ report: SoundGradeReport) -> String {
        guard SoundIssueAdapter.run(report).outcome == .looked,
              IssueDetectors.isPreliminary(detector: IssueDetectors.sound, version: report.analyzerVersion) else { return "" }
        return " (preliminary)"
    }

    private nonisolated static func gradeLine(_ quality: SoundQualityReport) -> String {
        guard let grade = quality.grade else { return "not graded \u{2014} " + notGradedWords(quality.notGraded) }
        guard let top = quality.topFinding else {
            return grade == .a ? "A \u{2014} nothing found" : "\(grade.rawValue) \u{2014} machine estimate"
        }
        let more = quality.findings.count - 1
        return "\(grade.rawValue) \u{2014} machine estimate \u{00B7} \(top.sentence)" + (more > 0 ? " (and \(more) more)" : "")
    }

    nonisolated static func notGradedWords(_ reason: SoundNotGraded?) -> String {
        guard let reason else { return "not analyzed" }
        if case let .unknown(raw) = reason { return "a reason this version does not know (\(raw))" }
        return reason.words
    }

    /// The tooltip: every finding, the facts that are not faults, the
    /// analyzer and policy, and that it was measured this session.
    nonisolated static func help(for entry: Entry) -> String {
        let quality = entry.report.quality
        var lines: [String]
        if let grade = quality.grade {
            lines = ["Sound Quality \(grade.rawValue) \u{2014} a machine estimate from measured facts, not a judgement by ear."]
            lines += quality.findings.isEmpty ? ["Nothing found."] : quality.findings.map { "\u{2022} " + $0.sentence }
        } else {
            lines = ["Sound Quality: not graded \u{2014} \(notGradedWords(quality.notGraded))."]
        }
        lines += quality.facts.map { "Also noted: " + $0.sentence }
        let when = entry.measuredAt.formatted(date: .abbreviated, time: .shortened)
        lines.append("Analyzer v\(entry.report.analyzerVersion), policy \(entry.report.policyIdentity)"
                     + " \u{2014} measured this session (\(when)).")
        return lines.joined(separator: "\n")
    }
}
