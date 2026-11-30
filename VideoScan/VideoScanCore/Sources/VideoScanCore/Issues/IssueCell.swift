// IssueCell.swift (VideoScanCore/Issues)
// ONE SENTENCE: what the Catalog table's "Issues" column shows for one
// content — a dot, a count, and the one Int the column sorts by — made from
// that content's `IssueList` and nothing else.
//
// Design: docs/design/issues.md §2 (colours), §8.3 ("coloured dot and count,
// sortable by worst then count").
//
// TRUTH (hard rule 1): the cell is a projection of the SAME list the
// Inspector shows — worst, count and "preliminary" are the list's own; no
// rule is repeated here. Five states are kept apart, because each is a
// different fact:
//   not checked            no detector has a run: NO dot, nothing written;
//   nothing looked         every run failed or did not apply: no dot, a dash
//                          (the tooltip says "Could not be checked" /
//                          "Nothing to check") — never the grey of "none found";
//   none found             every detector that ran looked and found no issue:
//                          a filled grey dot;
//   partly checked         a detector looked and found none, but another
//                          could NOT check (it failed): a HOLLOW grey dot —
//                          never the filled grey of a clean file (Rick
//                          2026-11-30). The tooltip is the list's headline
//                          ("No issues found · sound could not be checked").
//                          A detector that does not APPLY is not a failure;
//   issues                 the worst one's colour and how many.
//
// SORT: one Int, ascending = worst first, then more issues first, then the
// files with none, then the partly checked, then the ones nothing could look
// at, and the files not checked LAST: rank × 1,000,000 + (999,999 − count).
// O(1) to compare.
//
// PURE: values in, a value out.
//
// (For Rick: a POD of four fields and a packed sort key — like sorting on a
// uint64 built from {rank, inverted count} instead of a comparator chain.)

import Foundation

public struct IssueCell: Sendable, Equatable {

    /// The dot's colour, by name (the view maps it to a Color).
    public enum Dot: String, Sendable, Equatable {
        case yellow, orange, red, grey
        /// A grey outline: nothing found by what looked, but a detector could not check.
        case greyHollow
    }

    /// The worst issue's severity; nil when there is none.
    public var worst: IssueSeverity?
    /// How many issues (notes are not counted).
    public var count: Int
    /// At least one detector has a run for this content.
    public var checked: Bool
    /// At least one detector LOOKED (its answer is evidence about the file).
    public var looked: Bool
    /// A run that looked has not been declared checked (design §7).
    public var preliminary: Bool
    /// A detector tried and could not finish (failed). Not applicable is not this.
    public var couldNotCheck: Bool

    public init(worst: IssueSeverity? = nil, count: Int = 0, checked: Bool = false, looked: Bool = false,
                preliminary: Bool = false, couldNotCheck: Bool = false) {
        self.couldNotCheck = couldNotCheck
        self.worst = worst
        self.count = count
        self.checked = checked
        self.looked = looked
        self.preliminary = preliminary
    }

    /// Nothing has looked at the content.
    public static let notChecked = IssueCell()

    public init(list: IssueList) {
        worst = list.worst
        count = list.count
        checked = list.isChecked
        looked = list.checks.contains { $0.outcome == .looked }
        preliminary = list.isPreliminary
        couldNotCheck = !list.couldNotCheck.isEmpty
    }

    public init(runs: [DetectorRun]) {
        self.init(list: IssueList(runs: runs))
    }

    /// nil = draw no dot.
    public var dot: Dot? {
        switch worst {
        case .broken: .red
        case .significant: .orange
        case .minor: .yellow
        case .note, nil: looked ? (couldNotCheck ? .greyHollow : .grey) : nil
        }
    }

    /// The count beside the dot: "3"; a dash when checked but nothing could
    /// look; empty when there is nothing to count or the file is not checked.
    public var text: String {
        if count >= 1 { return String(count) }
        return checked && !looked ? "\u{2014}" : ""
    }

    // MARK: Sorting

    public static let rankStride = 1_000_000
    /// The key of a content nothing has looked at (and of a file with no
    /// digest, and of every file while the stored results are not known).
    public static let notCheckedSortKey = 6 * rankStride + rankStride - 1

    private var rank: Int {
        switch worst {
        case .broken: 0
        case .significant: 1
        case .minor: 2
        case .note, nil: looked ? (couldNotCheck ? 4 : 3) : (checked ? 5 : 6)
        }
    }

    /// Ascending: broken, significant, minor (each with more issues first),
    /// none found, partly checked, nothing looked, not checked.
    public var sortKey: Int {
        rank * Self.rankStride + (Self.rankStride - 1 - min(max(count, 0), Self.rankStride - 1))
    }
}
