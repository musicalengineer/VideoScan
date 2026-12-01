// ArchiveReadiness+Issues.swift
// ONE SENTENCE: what a file's stored Issues mean for ANY path to the archive
// — one standing (none / minor only / flawed / partly checked / could not
// check / not checked / unknown) read from the SAME list the Inspector shows, so Archive Angel,
// Promote and any later archiving workflow apply one standard through one
// door (DECISIONS 2026-11-30, "Every path to the archive applies the same
// Issues standard…").
//
// Design: docs/design/issues.md §2 (severities: note < minor < significant <
// broken), §7 (preliminary), §8 (the list). The ruling:
//   * among copies of one recording the one with the fewest and mildest
//     issues is preferred (`sortKey`: lower = cleaner);
//   * a significant or broken file is not recommended when a CLEANER copy
//     exists (`isCleaner(than:)`);
//   * the only copy, however flawed, is "Worth a look", never "Ready",
//     with its issues in words and its fix where there is one;
//   * minor issues do not stop a pick; they are listed;
//   * UNKNOWN IS NOT BROKEN: not checked, partly checked, could not check
//     and unknown never
//     reject and never count as cleaner (archive-safety principle: smooth
//     the path, never lose the file).
//
// TRUTH (hard rule 1): the standing is a projection of `IssueList` — the
// worst, the issues and their sentences are the list's own; nothing here
// repeats a detector rule. A store that cannot say what is stored answers
// `.unknown`, never "not checked" and never "no issues".
//
// PURE but for the main-actor adapter at the bottom (one O(1) store lookup
// and one IssueList over that file's few runs). Memory: one standing per
// candidate — a handful of short sentences for the few files with issues.
//
// (For Rick: `IssuesStanding` ≈ a std::variant<None, MinorOnly{lines},
// Flawed{worst, lines}, PartlyChecked{names}, CouldNotCheck{names},
// NotChecked, Unknown>.)

import Foundation
import VideoScanCore

extension ArchiveReadiness {

    /// One issue as an archiving path reads it: the list's own sentence.
    struct IssueLine: Equatable, Sendable {
        let severity: IssueSeverity
        /// The detector's sentence, unchanged.
        let sentence: String
        /// The verb that repairs it, when the issue names one.
        let fix: String?
        let isPreliminary: Bool
    }

    /// What a file's stored issues mean for archiving it.
    enum IssuesStanding: Equatable, Sendable {
        /// Every detector that ran looked, and none found an issue.
        case none
        /// Minor issues only (worst first). Never stops a pick.
        /// `couldNotCheck`: detectors that could not finish beside the ones
        /// that found these — the answer is then INCOMPLETE (Codex #411 F2).
        case minorOnly([IssueLine], couldNotCheck: [String] = [])
        /// At least one significant or broken issue; `issues` worst first.
        case flawed(worst: IssueSeverity, issues: [IssueLine], couldNotCheck: [String] = [])
        /// A detector looked and found no issue, but another could not
        /// check: not evidence of a clean file, never of a flawed one.
        case partlyChecked(couldNotCheck: [String])
        /// Something was stored, but nothing could look at the file: every
        /// detector failed (a tool failure, a drive that did not answer) or
        /// did not apply. Never a verdict about the file.
        case couldNotCheck([String])
        /// Nothing has looked at this content (or it has no whole-file
        /// fingerprint to look it up by).
        case notChecked
        /// The stored results could not be read: nothing is known.
        case unknown

        /// A significant or broken issue was found.
        var isFlawed: Bool {
            if case .flawed = self { return true }
            return false
        }

        /// The issues found (not notes), worst first; empty for every other case.
        var lines: [IssueLine] {
            switch self {
            case .minorOnly(let lines, _), .flawed(_, let lines, _): return lines
            case .none, .partlyChecked, .couldNotCheck, .notChecked, .unknown: return []
            }
        }

        /// The worst issue — the one an archiving path names first.
        var worstLine: IssueLine? { lines.first }

        /// A run that found these issues has not been declared checked.
        var isPreliminary: Bool { lines.contains(where: \.isPreliminary) }

        /// The fixes the issues name, worst issue first, each once.
        var fixes: [String] {
            var seen = Set<String>()
            return lines.compactMap { line in
                guard let fix = line.fix, !fix.isEmpty, seen.insert(fix).inserted else { return nil }
                return fix
            }
        }

        /// 0 none · 1 minor · 2 not known (not checked, partly checked,
        /// unknown) · 3 significant · 4 broken.
        private var tier: Int {
            switch self {
            case .none: return 0
            case .minorOnly: return 1
            case .partlyChecked, .couldNotCheck, .notChecked, .unknown: return 2
            case .flawed(let worst, _, _): return worst == .broken ? 4 : 3
            }
        }

        /// Lower = cleaner: the tier, then fewer issues
        /// (`tier * 1000 + count`). The copy order among copies of one
        /// recording — "the fewest and mildest issues first; not checked
        /// after a checked clean copy and before a flawed one".
        var sortKey: Int { tier * 1_000 + min(lines.count, 999) }

        /// The detectors that could not finish beside an answer that found
        /// issues (or found none, for `partlyChecked` / `couldNotCheck`).
        var couldNotCheck: [String] {
            switch self {
            case .minorOnly(_, let names), .flawed(_, _, let names), .partlyChecked(let names), .couldNotCheck(let names):
                return names
            case .none, .notChecked, .unknown: return []
            }
        }

        /// A COMPLETE checked copy whose standing is strictly cleaner than a
        /// FLAWED `other` — what makes `other` "not recommended". Only an
        /// answer every detector finished is a witness (Codex #411 F2: minor
        /// structure beside a sound check that failed never established that
        /// its sound is better). Not checked, partly checked and unknown are
        /// never cleaner than anything; only a flawed file has a cleaner copy.
        func isCleaner(than other: IssuesStanding) -> Bool {
            guard other.isFlawed, tier != 2, couldNotCheck.isEmpty else { return false }
            return tier < other.tier
        }

        /// The choice name an `issues` condition reads in a policy rule.
        var conditionName: String {
            switch self {
            case .none: return "none"
            case .minorOnly: return "minor"
            case .flawed(let worst, _, _): return worst == .broken ? "broken" : "significant"
            case .partlyChecked: return "partlyChecked"
            case .couldNotCheck: return "couldNotCheck"
            case .notChecked: return "notChecked"
            case .unknown: return "unknown"
            }
        }

        static let conditionNames = ["none", "minor", "significant", "broken", "partlyChecked", "couldNotCheck",
                                     "notChecked", "unknown"]
    }

    /// THE mapping (one, for every caller): an `IssueList` and whether the
    /// store knows what is stored for this content. Pure.
    static func issuesStanding(list: IssueList, known: Bool) -> IssuesStanding {
        // Not known: nothing is claimed — not "not checked", not "no issues".
        guard known else { return .unknown }
        guard list.isChecked else { return .notChecked }
        let lines = list.issues.map { row in
            IssueLine(severity: row.issue.severity, sentence: row.issue.sentence,
                      fix: row.issue.fix.flatMap { $0.isEmpty ? nil : $0 }, isPreliminary: row.isPreliminary)
        }
        switch list.worst {
        case .broken?, .significant?:
            // An issue found is evidence, whatever another detector could not do.
            return .flawed(worst: list.worst ?? .significant, issues: lines, couldNotCheck: list.couldNotCheck)
        case .minor?:
            return .minorOnly(lines, couldNotCheck: list.couldNotCheck)
        case .note?, nil:
            // Nothing found. "None" only when every detector that ran looked;
            // one that could not finish (or nothing that looked) is not
            // evidence of a clean file.
            let looked = list.checks.contains { $0.outcome == .looked }
            let couldNot = list.couldNotCheck
            guard looked else { return .couldNotCheck(couldNot) }
            return couldNot.isEmpty ? .none : .partlyChecked(couldNotCheck: couldNot)
        }
    }

    /// The runs a view shows for a record NOW — the stored runs with the
    /// record's current report card (IssuesSectionModel.currentRuns, the
    /// Inspector's two steps) — as a standing. Pure.
    static func issuesStanding(stored: [DetectorRun], card: MediaReportCard?, fileSizeBytes: Int64,
                               known: Bool) -> IssuesStanding {
        issuesStanding(list: IssueList(runs: IssuesSectionModel.currentRuns(stored: stored, card: card,
                                                                            fileSizeBytes: fileSizeBytes)),
                       known: known)
    }
}

// MARK: - Main-actor adapter

extension ArchiveReadiness {
    /// The standing of a catalogued record: its CURRENT whole-file digest
    /// looked up in the store the Inspector reads (O(1)), with its current
    /// report card. No store (a test host, a preview) → `.unknown`.
    @MainActor
    static func issuesStanding(of r: VideoRecord, store: IssueRunStore?) -> IssuesStanding {
        guard let store else { return .unknown }
        let digest = CatalogCommit.digest(of: r)
        return issuesStanding(stored: store.runs(for: digest), card: r.mediaReportCard, fileSizeBytes: r.sizeBytes,
                              known: store.knows(digest))
    }

    /// The standing of the bytes Promote PROVED (`provenDigest`, lowercase
    /// hex), which may not be the bytes the catalog fingerprinted: the
    /// record's own standing when they are the same; otherwise the runs
    /// stored for the proven bytes alone — the record's report card
    /// describes other bytes and is not read (Codex #418 F1). No store →
    /// `.unknown`.
    @MainActor
    static func issuesStanding(of r: VideoRecord, provenDigest: String, store: IssueRunStore?) -> IssuesStanding {
        guard let store else { return .unknown }
        let proven = provenDigest.lowercased()
        if proven == CatalogCommit.digest(of: r) { return issuesStanding(of: r, store: store) }
        return issuesStanding(stored: store.runs(for: proven), card: nil, fileSizeBytes: r.sizeBytes,
                              known: store.knows(proven))
    }

    /// The Inspector's rows for the same list (the same sentences, colours
    /// and "preliminary") — what Promote shows before it writes. No store →
    /// the unknown headline, no rows.
    @MainActor
    static func issuesSection(of r: VideoRecord, store: IssueRunStore?) -> IssuesSectionModel {
        guard let store else { return IssuesSectionModel(list: IssueList(runs: []), storedKnown: false) }
        let digest = CatalogCommit.digest(of: r)
        let runs = IssuesSectionModel.currentRuns(stored: store.runs(for: digest), card: r.mediaReportCard,
                                                  fileSizeBytes: r.sizeBytes)
        return IssuesSectionModel(list: IssueList(runs: runs), storedKnown: store.knows(digest))
    }
}
