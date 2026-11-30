// IssueRunStoring.swift (VideoScanCore/Issues)
// ONE SENTENCE: the seam the Issues views read and the Issues verb writes —
// "the detector runs of this content" — so a session-memory store (stage 2)
// and the catalog-backed `IssueStore` (stage 3, `issue_runs`) are
// interchangeable.
//
// Design: docs/design/issues.md §3, §6, §9. Identity is the whole-file
// SHA-256 (rule 6): byte-identical copies share one list.
//
// (For Rick: a small abstract base class — two methods and one flag; the UI holds a pointer to
// the interface and never knows which implementation is behind it.
// `@MainActor` ≈ "call only on the UI thread", checked by the compiler.)

import Foundation

@MainActor
public protocol IssueRunStoring: AnyObject {

    /// Whether this store KNOWS what has been looked at. False while a
    /// catalog-backed store has not read its table yet, or could not: then
    /// an empty `runs(for:)` is "not known", and a view must not say "Not
    /// checked yet" (nor "No issues"). A session-memory store is always
    /// true: what it holds is all there is.
    var isKnown: Bool { get }

    /// Every detector's latest run for the content with this whole-file
    /// digest (any letter case), in detector-name order. Empty = nothing
    /// has looked at it ("Not checked yet" — never "No issues") when
    /// `isKnown`; when not, nothing is known.
    /// O(1) in the number of contents: safe to call per table row.
    func runs(for digest: String) -> [DetectorRun]

    /// Take `runs` as the latest answers for this content: each replaces
    /// the held run of the SAME detector; other detectors' runs are kept.
    /// nil = every run was taken; else the words why not (a read-only
    /// session, a write hold, a content the catalog does not hold…) — and
    /// what was not taken is not shown.
    @discardableResult
    func set(_ runs: [DetectorRun], for digest: String) -> String?
}
