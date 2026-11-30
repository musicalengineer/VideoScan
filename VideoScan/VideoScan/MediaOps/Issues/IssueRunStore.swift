// IssueRunStore.swift
// ONE SENTENCE: where a file's Issues runs are kept and looked up — one
// answer per detector per content, keyed by the whole-file digest — behind a
// two-method seam so the catalog's `issue_runs` table can replace this
// session's memory without a view changing.
//
// Design: docs/design/issues.md §6 (the table, stage 3), §8 (the Inspector
// and Get Info read the list by digest), §9 stage 2 ("from session memory").
//
// Feature store (CLAUDE.md rule 12, #337): owned by MediaFileOperationsCenter
// (`issueRuns`), never an `extension VideoScanModel`. TWO PIECES:
//   * `IssueRunKeeping` — the seam: `runs(for:)` and `set(_:for:)`. Stage 2's
//     keeper is `SessionIssueRuns` (memory only; nothing here touches the
//     catalog). Stage 3 hands the SAME store a keeper backed by `issue_runs`.
//   * `IssueRunStore` — the ObservableObject the views hold. It owns no
//     rows; it forwards to its keeper and bumps `revision` on a write so an
//     open Inspector or Get Info redraws.
//
// TRUTH (rule 1): a lookup answers only for the digest the caller holds NOW
// — a file whose bytes changed has another digest and reads "Not checked
// yet". `set` keeps ONE run per detector (the table's key is (digest,
// detector)): a fresh run replaces that detector's earlier one and leaves
// the other detectors' runs alone. One exception in the session keeper: a
// run that FAILED (a tool failure, a drive that went away) never replaces an
// earlier run that did not — the earlier answer is still evidence about the
// same bytes, and "could not check" must not erase it.
//
// COST: `runs(for:)` is one dictionary lookup, O(1) in the number of files —
// the view-body rule. MEMORY (session keeper): up to three runs a file; a
// run is its issues' sentences and evidence rows, about 0.5–3 KB (no
// measurements are kept here). FIFO-capped at `cap` (2,000 files) ⇒ worst
// case ≈ 18 MB, typically well under 2 MB.
//
// (For Rick: `protocol IssueRunKeeping` ≈ a pure-virtual C++ interface with
// two methods; `IssueRunStore` ≈ a thin model object holding a
// std::unique_ptr to it plus a change signal SwiftUI subscribes to.)

import Combine
import Foundation
import VideoScanCore

/// The seam stage 3 swaps: session memory today, `issue_runs` then.
@MainActor
protocol IssueRunKeeping: AnyObject {
    /// Every detector's latest run for content `digest`; empty when nothing has looked. O(1).
    func runs(for digest: String) -> [DetectorRun]
    /// Keep `runs` for content `digest`, one per detector (a run replaces
    /// the same detector's earlier one).
    func set(_ runs: [DetectorRun], for digest: String)
}

/// This session's runs, in memory only.
@MainActor
final class SessionIssueRuns: IssueRunKeeping {
    static let cap = 2_000

    private var byDigest: [String: [String: DetectorRun]] = [:]
    /// Oldest first.
    private var order: [String] = []

    var count: Int { byDigest.count }

    private static func failed(_ run: DetectorRun) -> Bool {
        if case .failed = run.outcome { return true }
        return false
    }

    func runs(for digest: String) -> [DetectorRun] {
        guard let held = byDigest[digest] else { return [] }
        return held.values.sorted { $0.detector < $1.detector }
    }

    func set(_ runs: [DetectorRun], for digest: String) {
        guard !runs.isEmpty else { return }
        var held = byDigest[digest] ?? [:]
        if byDigest[digest] != nil, let index = order.lastIndex(of: digest) { order.remove(at: index) }
        for run in runs {
            // A check that could not finish does not erase an answer about the same bytes.
            if case .failed = run.outcome, let earlier = held[run.detector], !Self.failed(earlier) { continue }
            held[run.detector] = run
        }
        byDigest[digest] = held
        order.append(digest)
        if order.count > Self.cap {
            // One pass, however far over: removeFirst(n) is O(count) once.
            let excess = order.count - Self.cap
            for evicted in order.prefix(excess) { byDigest[evicted] = nil }
            order.removeFirst(excess)
        }
    }
}

/// What the views observe. Holds no rows of its own.
@MainActor
final class IssueRunStore: ObservableObject {
    /// Bumped on every write so observers re-render.
    @Published private(set) var revision = 0
    private let keeper: any IssueRunKeeping

    init(keeper: any IssueRunKeeping = SessionIssueRuns()) {
        self.keeper = keeper
    }

    /// The runs for the file's CURRENT digest; empty without one. O(1).
    func runs(for digest: String?) -> [DetectorRun] {
        guard let digest, !digest.isEmpty else { return [] }
        return keeper.runs(for: digest)
    }

    /// The list a view shows for the file's current digest.
    func list(for digest: String?) -> IssueList {
        IssueList(runs: runs(for: digest))
    }

    /// Keep one file's runs. Refused (false) without a digest — identity is
    /// the whole-file SHA-256 — or with nothing to keep.
    @discardableResult
    func set(_ runs: [DetectorRun], for digest: String?) -> Bool {
        guard let digest, !digest.isEmpty, !runs.isEmpty else { return false }
        keeper.set(runs, for: digest)
        revision += 1
        return true
    }
}
