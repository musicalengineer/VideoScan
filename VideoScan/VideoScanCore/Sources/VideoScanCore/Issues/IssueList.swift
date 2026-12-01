// IssueList.swift (VideoScanCore/Issues)
// ONE SENTENCE: the per-file view model of Issues — the detector runs of one
// content turned into the one list a person reads: issues worst first, notes
// apart, the worst colour, the count, the "Checked: …" line and
// "preliminary" per run.
//
// Design: docs/design/issues.md §2 (notes are shown under the issues, never
// counted, never coloured), §3 ("which checks ran"), §7 (preliminary until
// checked), §8 (the Inspector and Get Info show this list; later a column).
//
// TRUTH (hard rule 1):
//   * Only a run that LOOKED speaks. A failed or not-applicable run shows no
//     issue, whatever its `issues` array holds; it is named in the last line
//     with its reason.
//   * No run at all reads "Not checked yet". "No issues found" is said only
//     when at least one detector looked and found none — and then with the
//     name of any detector that could not check beside it.
//   * One answer a detector: a later run of the same detector replaces an
//     earlier one (the `issue_runs` key is (digest, detector)).
//
// PURE and cheap: one pass over the runs and one sort of their issues —
// O(issues · log issues) for ONE file, a handful of rows. The views build
// it per render from an O(1) store lookup; nothing here is O(records).
// Measured: IssuesListScaleTests (100,000 files of three runs).
//
// (For Rick: `IssueList` ≈ a const struct built once from a
// std::vector<DetectorRun>; `Row` ≈ {index, detector name, the issue}.)

import Foundation

/// What the build knows about the detectors as a set (design §4, §7).
public enum IssueDetectors {
    public static let structure = "structure"
    public static let sound = "sound"
    public static let checkMedia = "checkMedia"
    /// Not built yet (design §4 "later"); named so the last line can say the
    /// picture has not been checked.
    public static let picture = "picture"

    /// The version of each detector Rick has declared right (design §7).
    /// EMPTY TODAY: everything the detectors say is preliminary. Declaring a
    /// version is a DECISIONS line plus this constant.
    public static let checkedThrough: [String: Int] = [:]

    /// The version of each detector THIS BUILD runs — what a stored row's
    /// version is compared with (IssueRunNeed.need; the words of a stored
    /// row that cannot be read). A detector not named here is one this
    /// build does not have.
    public static var currentVersions: [String: Int] {
        [structure: StructureDetector.version, sound: SoundGradeReport.currentAnalyzerVersion, checkMedia: CheckMediaIssueAdapter.version]
    }

    /// The standing checks every file is due. The stored report card
    /// (Verify) is not one: it is on demand, and is named only when a card exists.
    public static let standing = [picture, sound, structure]

    /// The order equal severities are listed in: how a file is put together
    /// first, then its sound, then the report card's deeper look.
    static let listOrder = [structure, sound, checkMedia]

    /// A detector's name as a person reads it. The stored report card is
    /// "Verify" — the app's word for that check since 2026-10-08.
    public static func displayName(_ detector: String) -> String {
        detector == checkMedia ? "Verify" : detector
    }

    /// A run is checked when its version is at or under the declared one.
    public static func isPreliminary(_ run: DetectorRun,
                                     checkedThrough: [String: Int] = IssueDetectors.checkedThrough) -> Bool {
        isPreliminary(detector: run.detector, version: run.version, checkedThrough: checkedThrough)
    }

    /// The same rule for a presentation that holds a detector's result but
    /// not its run (the Sound Quality line holds the grade report).
    public static func isPreliminary(detector: String, version: Int,
                                     checkedThrough: [String: Int] = IssueDetectors.checkedThrough) -> Bool {
        guard let declared = checkedThrough[detector] else { return true }
        return version > declared
    }
}

extension MediaIssue {
    /// Worst first; equals keep the given order (an explicit tie-break: the
    /// standard sort does not promise to be stable).
    static func worstFirst(_ issues: [MediaIssue]) -> [MediaIssue] {
        issues.enumerated()
            .sorted { a, b in
                a.element.severity == b.element.severity ? a.offset < b.offset : a.element.severity > b.element.severity
            }
            .map(\.element)
    }
}

extension MediaIssue {
    /// Where the issue is, as clock times: "0:03, 1:01 and 3 more" — at most
    /// `limit` written out; nil when the issue has no place.
    public func places(limit: Int = 5) -> String? {
        let finite = (whereSeconds ?? []).filter { $0.isFinite && $0 >= 0 }
        guard !finite.isEmpty, limit > 0 else { return nil }
        let shown = finite.prefix(limit).map(StructureWords.clock).joined(separator: ", ")
        let more = finite.count - limit
        return shown + (more > 0 ? " and \(more) more" : "")
    }
}

public struct IssueList: Sendable, Equatable {

    /// One line of the list: an issue (or a note) and the detector that said it.
    public struct Row: Sendable, Equatable, Identifiable {
        /// Stable within one list (its position before sorting).
        public let id: Int
        public let detector: String
        public let issue: MediaIssue
        /// The run that said it has not been declared checked (design §7).
        public let isPreliminary: Bool
    }

    /// One detector's part in the list: what it was and how it ended.
    public struct Check: Sendable, Equatable {
        public let detector: String
        public let version: Int
        public let policy: String
        public let outcome: DetectorRun.Outcome
        /// The detector's short value (sound: the letter), only when it looked.
        public let summary: String?
        public let isPreliminary: Bool
        public let analyzedAt: Date
    }

    /// Issues, worst first. Notes are not here.
    public let issues: [Row]
    /// Facts, not faults: shown under the issues, never counted.
    public let notes: [Row]
    /// One entry a detector, by display name.
    public let checks: [Check]
    /// The worst severity among the issues; nil when there is none.
    public let worst: IssueSeverity?
    /// How many issues; notes are not counted.
    public let count: Int
    /// True when a run that looked has not been declared checked.
    public let isPreliminary: Bool

    /// False for a file nothing has looked at.
    public var isChecked: Bool { !checks.isEmpty }

    public init(runs: [DetectorRun], checkedThrough: [String: Int] = IssueDetectors.checkedThrough) {
        // One answer a detector: the newest; equal times keep the later one in the array.
        var newest: [String: DetectorRun] = [:]
        for run in runs {
            if let held = newest[run.detector], held.analyzedAt > run.analyzedAt { continue }
            newest[run.detector] = run
        }
        let ordered = newest.values.sorted { Self.rank($0.detector) < Self.rank($1.detector) }

        var rows: [Row] = [], noteRows: [Row] = []
        var preliminary = false
        for run in ordered where run.outcome == .looked {
            let runIsPreliminary = IssueDetectors.isPreliminary(run, checkedThrough: checkedThrough)
            preliminary = preliminary || runIsPreliminary
            for issue in run.issues {
                let row = Row(id: rows.count + noteRows.count, detector: run.detector, issue: issue,
                              isPreliminary: runIsPreliminary)
                if issue.severity == .note { noteRows.append(row) } else { rows.append(row) }
            }
        }
        // Worst first; equals keep detector order, then each run's own order (ids ascend that way).
        rows.sort { a, b in a.issue.severity == b.issue.severity ? a.id < b.id : a.issue.severity > b.issue.severity }

        issues = rows
        notes = noteRows
        worst = rows.first?.issue.severity
        count = rows.count
        isPreliminary = preliminary
        checks = ordered
            .map { run in
                Check(detector: run.detector, version: run.version, policy: run.policy, outcome: run.outcome,
                      summary: run.outcome == .looked ? run.summary : nil,
                      isPreliminary: IssueDetectors.isPreliminary(run, checkedThrough: checkedThrough),
                      analyzedAt: run.analyzedAt)
            }
            .sorted { Self.nameOrder($0.detector, $1.detector) }
    }

    /// Known detectors in their list order, then any other by name.
    private static func rank(_ detector: String) -> (Int, String) {
        (IssueDetectors.listOrder.firstIndex(of: detector) ?? IssueDetectors.listOrder.count, detector)
    }

    private static func nameOrder(_ a: String, _ b: String) -> Bool {
        let left = IssueDetectors.displayName(a).lowercased(), right = IssueDetectors.displayName(b).lowercased()
        return left == right ? a < b : left < right
    }

    /// The detector's short value (sound: "B"); nil unless that detector looked.
    public func summary(of detector: String) -> String? {
        checks.first { $0.detector == detector }?.summary
    }

    // MARK: Words

    /// The detectors that could not finish, by display name.
    public var couldNotCheck: [String] {
        checks.compactMap { check in
            guard case .failed = check.outcome else { return nil }
            return IssueDetectors.displayName(check.detector)
        }
    }

    /// What a person reads first. `plainHeadline`, and — because "No issues
    /// found" beside a check that could not run would overclaim — the
    /// detectors that failed: "No issues found · sound could not be checked".
    public var headline: String {
        let plain = plainHeadline
        let failed = couldNotCheck
        guard issues.isEmpty, !failed.isEmpty, checks.contains(where: { $0.outcome == .looked }) else { return plain }
        return "\(plain) \u{00B7} \(failed.joined(separator: ", ")) could not be checked"
    }

    /// "Not checked yet" · "3 issues" · "No issues found" · "Could not be
    /// checked" · "Nothing to check" — for a line that names what could not
    /// be checked itself (the job's row, the log).
    public var plainHeadline: String {
        guard isChecked else { return "Not checked yet" }
        if !issues.isEmpty { return count == 1 ? "1 issue" : "\(count) issues" }
        if checks.contains(where: { $0.outcome == .looked }) { return "No issues found" }
        let failed = checks.contains { check in
            if case .failed = check.outcome { return true }
            return false
        }
        return failed ? "Could not be checked" : "Nothing to check"
    }

    /// "Checked: sound (v2), structure (v2). Not checked: picture." — and,
    /// where they apply, "Not applicable: …" and "Could not check: …" with
    /// each reason. Never empty.
    public var checkedLine: String {
        var looked: [String] = [], notApplicable: [String] = [], failed: [String] = []
        for check in checks {
            let name = IssueDetectors.displayName(check.detector)
            switch check.outcome {
            case .looked: looked.append("\(name) (v\(check.version))")
            case .notApplicable(let reason): notApplicable.append(reason.isEmpty ? name : "\(name) (\(reason))")
            case .failed(let reason): failed.append(reason.isEmpty ? name : "\(name) (\(reason))")
            }
        }
        let seen = Set(checks.map(\.detector))
        let missing = IssueDetectors.standing.filter { !seen.contains($0) }.map(IssueDetectors.displayName)
        let clauses = [("Checked", looked), ("Not applicable", notApplicable), ("Could not check", failed),
                       ("Not checked", missing)]
        return clauses.filter { !$0.1.isEmpty }
            .map { "\($0.0): \($0.1.joined(separator: ", "))." }
            .joined(separator: " ")
    }
}
