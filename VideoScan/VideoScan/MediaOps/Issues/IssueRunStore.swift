// IssueRunStore.swift
// ONE SENTENCE: where the views and the verb reach a file's Issues runs —
// one answer per detector per content, keyed by the whole-file digest —
// behind Core's one seam (`IssueRunStoring`), so the keeper can be the
// catalog's `issue_runs` table or this session's memory without a view
// changing.
//
// Design: docs/design/issues.md §6 (the table), §8 (the Inspector and Get
// Info read the list by digest), §9 stages 2 and 3.
//
// Feature store (CLAUDE.md rule 12, #337): owned by MediaFileOperationsCenter
// (`issueRuns`), never an `extension VideoScanModel`. THREE PIECES:
//   * `IssueRunStoring` (Core) — the ONE seam: `isKnown`, `runs(for:)`,
//     `set(_:for:)`. Stage 2's `IssueRunKeeping` was folded onto it.
//   * `SessionIssueRuns` — a keeper in memory only: tests, previews, and a
//     launch with no catalog behind it.
//   * `IssueRunStore` — the ObservableObject the views hold. In the app its
//     keeper is the catalog-backed `IssueStore` (VideoScan/Issues), adopted
//     at launch (`adopt`). It forwards to the keeper and bumps `revision`
//     on a write, and when the keeper's own rows change (its load landing,
//     a reload after Catalog ▸ Reopen), so an open Inspector redraws.
//
// A STORE THAT IS REFUSED STILL SHOWS (Rick's coordinator, 2026-11-30): when
// the keeper refuses a file's runs (a viewer or read-only session, a write
// hold, a content the catalog does not hold yet) the check is kept in
// `unsaved` — session memory, this run only — and `keep` says so with the
// keeper's words, so the job can say it once. `unsaved` is first seeded with
// what the keeper holds for that content, so the one replacement rule is
// applied against the STORED answers: a failed run shown for this session
// never hides a stored good one. A later successful store drops the
// content's unsaved entry.
//
// TRUTH (rule 1): a lookup answers only for the digest the caller holds NOW
// — a file whose bytes changed has another digest and reads "Not checked
// yet". When the keeper does not know what is stored (`isKnown` false: its
// table could not be read) a view must not say "Not checked yet". ONE run is
// kept per detector; which run stays is Core's one rule,
// `IssueRunNeed.replacement`, the same in the catalog door and here: a run
// that FAILED never replaces a good answer of the same detector version (the
// earlier answer is still evidence about the same bytes), and an older
// detector's run never replaces a newer one.
//
// COST: `runs(for:)` is one dictionary lookup in the keeper and one in
// `unsaved`, O(1) in the number of files — the view-body rule. MEMORY
// (`SessionIssueRuns`): up to three runs a file; a run is its issues'
// sentences and evidence rows, about 0.5–3 KB. FIFO-capped at `cap` (2,000
// files) ⇒ worst case ≈ 18 MB, typically well under 2 MB. The catalog
// keeper states its own (IssueStore.swift).
//
// (For Rick: `IssueRunStore` ≈ a thin model object holding a pointer to the
// abstract keeper plus a small std::map of "could not be saved" results and
// a change signal SwiftUI subscribes to.)

import Combine
import Foundation
import VideoScanCore

/// This session's runs, in memory only.
@MainActor
final class SessionIssueRuns: IssueRunStoring {
    static let cap = 2_000

    /// What is held is all there is: an empty answer is "not checked".
    var isKnown: Bool { true }

    private var byDigest: [String: [String: DetectorRun]] = [:]
    /// Oldest first.
    private var order: [String] = []

    var count: Int { byDigest.count }

    private static func failed(_ run: DetectorRun) -> Bool {
        if case .failed = run.outcome { return true }
        return false
    }

    func runs(for digest: String) -> [DetectorRun] {
        guard let held = byDigest[digest.lowercased()] else { return [] }
        return held.values.sorted { $0.detector < $1.detector }
    }

    @discardableResult
    func set(_ runs: [DetectorRun], for digest: String) -> String? {
        guard !runs.isEmpty else { return nil }
        let digest = digest.lowercased()            // letter case is not identity (the seam's contract)
        var held = byDigest[digest] ?? [:]
        if byDigest[digest] != nil, let index = order.lastIndex(of: digest) { order.remove(at: index) }
        for run in runs {
            // The one replacement rule (Core): a check that could not finish does not erase a good answer
            // of the same version about the same bytes; an older detector's run does not replace a newer one.
            let earlier = held[run.detector]
            guard IssueRunNeed.replacement(storedVersion: earlier?.version, storedFailed: earlier.map(Self.failed) ?? false,
                                           newVersion: run.version, newFailed: Self.failed(run)) == .store else { continue }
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
        return nil
    }

    /// Whether anything is held for `digest`. O(1).
    func holds(_ digest: String) -> Bool { byDigest[digest.lowercased()] != nil }

    /// Let go of one content's runs.
    func forget(_ digest: String) {
        let digest = digest.lowercased()
        guard byDigest.removeValue(forKey: digest) != nil else { return }
        if let index = order.lastIndex(of: digest) { order.remove(at: index) }
    }
}

/// What the views observe. Holds no stored rows of its own.
@MainActor
final class IssueRunStore: ObservableObject {

    /// What became of one file's runs.
    enum Kept: Equatable {
        /// No digest, or nothing to keep.
        case notKept
        /// The keeper took them.
        case kept
        /// The keeper refused (its words): the check shows for this session only.
        case sessionOnly(String)
    }

    /// Bumped on every write, and when the keeper's rows change, so observers re-render.
    @Published private(set) var revision = 0
    private var keeper: any IssueRunStoring
    /// Runs the keeper refused, this session only (FIFO-capped like any session keeper).
    private let unsaved = SessionIssueRuns()
    private var keeperChanges: AnyCancellable?

    init(keeper: any IssueRunStoring = SessionIssueRuns()) {
        self.keeper = keeper
    }

    /// The app's launch: from now on the keeper is `keeper` (the
    /// catalog-backed IssueStore). `changes` fires when its rows change
    /// without a write through this store (its load, a reload).
    func adopt(keeper: any IssueRunStoring, changes: AnyPublisher<Void, Never>) {
        self.keeper = keeper
        keeperChanges = changes.sink { [weak self] in self?.revision &+= 1 }
        revision &+= 1
    }

    /// False when the keeper could not read what is stored: an empty answer
    /// is then "not known", never "Not checked yet".
    var isKnown: Bool { keeper.isKnown }

    /// The runs for the file's CURRENT digest; empty without one. O(1).
    /// A content whose store was refused this session shows that check.
    func runs(for digest: String?) -> [DetectorRun] {
        guard let digest, !digest.isEmpty else { return [] }
        let key = digest.lowercased()
        return unsaved.holds(key) ? unsaved.runs(for: key) : keeper.runs(for: digest)
    }

    /// The list a view shows for the file's current digest.
    func list(for digest: String?) -> IssueList {
        IssueList(runs: runs(for: digest))
    }

    /// Keep one file's runs — ONE call to the keeper for the file (the
    /// catalog keeper stores them in one transaction, one generation).
    func keep(_ runs: [DetectorRun], for digest: String?) -> Kept {
        guard let digest, !digest.isEmpty, !runs.isEmpty else { return .notKept }
        let key = digest.lowercased()
        defer { revision &+= 1 }
        if let why = keeper.set(runs, for: digest) {
            // Seeded with what is stored, so the replacement rule is applied against the stored answers.
            if !unsaved.holds(key) { unsaved.set(keeper.runs(for: digest), for: key) }
            unsaved.set(runs, for: key)
            return .sessionOnly(why)
        }
        unsaved.forget(key)
        return .kept
    }

    /// `keep`, for callers that only ask whether the check now shows.
    /// Refused (false) without a digest — identity is the whole-file
    /// SHA-256 — or with nothing to keep.
    @discardableResult
    func set(_ runs: [DetectorRun], for digest: String?) -> Bool {
        keep(runs, for: digest) != .notKept
    }
}
