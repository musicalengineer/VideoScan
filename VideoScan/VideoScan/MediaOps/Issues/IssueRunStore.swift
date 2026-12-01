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
// keeper's words, so the job can say it once. `unsaved` holds ONLY this
// session's own runs; when the content is read they are laid over what the
// keeper holds by the one replacement rule (`SessionIssueRuns.merged`), so a
// failed run shown for this session never hides a stored good one — and
// when the keeper does NOT know what is stored (a reload failed) nothing it
// still holds is mixed in (Codex #410 F2). A later successful store drops,
// DETECTOR BY DETECTOR, only the unsaved runs a stored run now supersedes
// (`SessionIssueRuns.supersedes`): a background structure commit says
// nothing about an unsaved sound finding, which stays (Codex #417-2).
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
// THE CATALOG COLUMN (stage 4, design §8.3): `cell(for:)` is the column's
// value — the SAME list the Inspector shows, as a dot and a count, O(1) per
// row. The column's SORT cannot ask this store per comparison (a table sort
// is a KeyPathComparator over VideoRecord, off this object), so the store
// keeps ONE Int per checked content in `sortKeys` (IssueSortKeyBoard):
// rebuilt whole when the keeper's projection is replaced (`.all`: a load, a
// reload — one pass over the stored contents, in that event's handler, never
// in a view body), and for exactly the contents a commit rewrote
// (`.contents`). A comparison is then two dictionary reads; no JSON is
// decoded and no list is built during a sort. While the keeper does not know
// what is stored, no content has a key: every file sorts as "not checked".
// The folder view sorts a SNAPSHOT of each row's keys (FootageFolders.SortKeys,
// taken when the folders are joined): its Issues order is as of the last
// join, like its other columns'; the cells themselves are always live.
// MEMORY: one entry per checked content (a 64-character key and an Int,
// ≈ 150 bytes) ⇒ ≈ 15 MB at 100,000 contents.
//
// A FILE PROVEN CHANGED (Codex #417-3): the app has ONE rule for whether a
// record's whole-file digest still names its file — the persistent digest
// policy, `ContentFixity.describesFileNow`, asked against a fresh stamp — and
// it keeps no stored "stale" flag (a rescan drops a fixity that fails it;
// Full Hashes replaces it). When the Issues verb or pass asks that rule and
// it says NO for a record, the store remembers that answer for THAT record
// and THAT fixity (`fingerprintChanged`), for the session only; nothing is
// written and no row is touched (other copies of the old digest keep their
// answers). The Issues displays then treat the record as having no digest —
// the existing "no whole-file fingerprint" path — with words saying the file
// changed since it was fingerprinted. A new fixity (Full Hashes) is another
// key, so the memo no longer applies. MEMORY: one entry a record proven
// changed (a UUID and a ContentFixity, ≈ 250 bytes), FIFO-capped at
// `changedCap` (10,000) ⇒ ≤ 2.5 MB. The Catalog column's SORT still reads the
// shared board by digest (a per-comparison record lookup would cost the
// 100k-row sort budget); its cell, the Inspector, the dossier and Get Info
// do not show the old answer.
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
    /// The digests the LAST `set` evicted at the cap (their runs are gone).
    private(set) var lastEvicted: [String] = []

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
        lastEvicted = []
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
            lastEvicted = Array(order.prefix(excess))
            for evicted in order.prefix(excess) { byDigest[evicted] = nil }
            order.removeFirst(excess)
        }
        return nil
    }

    /// Whether anything is held for `digest`. O(1).
    func holds(_ digest: String) -> Bool { byDigest[digest.lowercased()] != nil }

    /// `own` runs laid over `stored` ones by the ONE replacement rule (a run
    /// that failed never hides a good answer of the same version; an older
    /// detector's run never hides a newer one), in detector order. Pure.
    static func merged(stored: [DetectorRun], own: [DetectorRun]) -> [DetectorRun] {
        var held: [String: DetectorRun] = [:]
        for run in stored { held[run.detector] = run }
        for run in own {
            let earlier = held[run.detector]
            guard IssueRunNeed.replacement(storedVersion: earlier?.version, storedFailed: earlier.map(failed) ?? false,
                                           newVersion: run.version, newFailed: failed(run)) == .store else { continue }
            held[run.detector] = run
        }
        return held.values.sorted { $0.detector < $1.detector }
    }

    /// Every digest held (at most `cap`).
    var digests: [String] { order }

    /// Whether a STORED run makes this session's own run of the same
    /// detector unnecessary (Codex #417-2): the one replacement rule would
    /// not let the own run replace it (a newer detector version is stored,
    /// or the own run failed and a good answer of that version is stored),
    /// or the stored run is an answer at least as good — not a failure
    /// unless the own run failed too — of the same version, measured at the
    /// same moment or later. A stored FAILURE never supersedes a good answer
    /// this session holds. Pure.
    static func supersedes(stored: DetectorRun, own: DetectorRun) -> Bool {
        let rule = IssueRunNeed.replacement(storedVersion: stored.version, storedFailed: failed(stored),
                                            newVersion: own.version, newFailed: failed(own))
        if rule != .store { return true }
        return stored.version == own.version && stored.analyzedAt >= own.analyzedAt && (!failed(stored) || failed(own))
    }

    /// Drop, detector by detector, only the runs held for `digest` that a
    /// stored run now supersedes; the rest stay (a commit of the structure
    /// detector says nothing about the sound). O(detectors).
    func reconcile(_ digest: String, against stored: [DetectorRun]) {
        let digest = digest.lowercased()
        guard var held = byDigest[digest] else { return }
        for run in stored {
            if let own = held[run.detector], Self.supersedes(stored: run, own: own) { held[run.detector] = nil }
        }
        if held.isEmpty { forget(digest) } else { byDigest[digest] = held }
    }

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
    /// Record → the fixity the persistent digest policy said NO to, this session (Codex #417-3).
    private var fingerprintChangedFor: [UUID: ContentFixity] = [:]
    private var fingerprintChangedOrder: [UUID] = []
    static let changedCap = 10_000
    private var keeper: any IssueRunStoring
    /// Runs the keeper refused, this session only (FIFO-capped like any session keeper).
    private let unsaved = SessionIssueRuns()
    private var keeperChanges: AnyCancellable?
    private var rowChanges: AnyCancellable?
    /// The Catalog column's sort keys, one per checked content. A private
    /// board by default; the app's one store is given the shared one the
    /// table's key path reads (`follow`).
    private(set) var sortKeys = IssueSortKeyBoard()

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

    /// Stage 4: follow the keeper's rows so the Catalog column sorts by what
    /// is stored. `rows` says which contents' rows changed; `stored` lists
    /// every content with a stored run (asked after `.all` only). `board` is
    /// where the keys are kept — the app passes the shared one
    /// `VideoRecord.issueSortKey` reads.
    func follow(rows: AnyPublisher<IssueRowsChange, Never>, stored: @escaping @MainActor () -> [String],
                sortKeys board: IssueSortKeyBoard) {
        sortKeys = board
        rowChanges = rows.sink { [weak self] change in
            guard let self else { return }
            switch change {
            case .all:
                self.rebuildSortKeys(stored: stored())
            case .contents(let digests):
                // A later successful store drops, detector by detector, only the session-only runs it
                // superseded (Codex #417-2: a structure commit used to erase an unsaved sound finding).
                for digest in digests { self.reconcileUnsaved(digest) }
                for digest in digests { self.refreshSortKey(digest) }
            }
        }
        rebuildSortKeys(stored: stored())
    }

    /// This session's unsaved runs for `digest`, held against what the
    /// keeper now stores — only when the keeper KNOWS what it stores.
    private func reconcileUnsaved(_ digest: String) {
        guard keeper.isKnown, unsaved.holds(digest) else { return }
        unsaved.reconcile(digest, against: keeper.runs(for: digest))
    }

    /// Every stored content's key (and this session's unsaved checks), in
    /// one pass. O(contents); an event handler's work, never a view body's.
    private func rebuildSortKeys(stored: [String]) {
        var fresh: [String: Int] = [:]
        // A reload may hold rows another writer stored: the unsaved runs they supersede go (≤ `cap` contents).
        for digest in unsaved.digests { reconcileUnsaved(digest) }
        if keeper.isKnown {
            fresh.reserveCapacity(stored.count)
            for digest in stored { fresh[digest] = cell(for: digest).sortKey }
        }
        for digest in unsaved.digests { fresh[digest] = cell(for: digest).sortKey }
        sortKeys.replaceAll(fresh)
    }

    private func refreshSortKey(_ digest: String) {
        let key = digest.lowercased()
        sortKeys.set(isKnown || unsaved.holds(key) ? cell(for: key).sortKey : nil, for: key)
    }

    /// The Catalog column's value for the file's CURRENT digest: the list
    /// the Inspector shows, as a dot and a count. O(1) in the number of
    /// files. Without a digest, and for a content nothing looked at: not checked.
    func cell(for digest: String?) -> IssueCell {
        IssueCell(list: list(for: digest))
    }

    /// False when the keeper could not read what is stored: an empty answer
    /// is then "not known", never "Not checked yet".
    var isKnown: Bool { keeper.isKnown }

    /// Whether what `runs(for:)` answers for this content is KNOWN: the
    /// keeper knows what is stored, or the content's runs are this session's
    /// own check (measured here, whatever the keeper could read). False —
    /// a reload failed and only the rows read before it are held — means a
    /// view must show nothing as a fact (Codex #409 F2). O(1).
    func knows(_ digest: String?) -> Bool {
        if keeper.isKnown { return true }
        guard let digest, !digest.isEmpty else { return false }
        return unsaved.holds(digest)
    }

    /// The runs for the file's CURRENT digest; empty without one. O(1).
    /// A content whose store was refused this session shows that check.
    func runs(for digest: String?) -> [DetectorRun] {
        guard let digest, !digest.isEmpty else { return [] }
        let key = digest.lowercased()
        // ONE "known" rule for every reader (the column, the Inspector, Get Info): when the keeper does
        // not know what is stored (its table is unread, or a reload failed) the rows it still holds are
        // NOT answered — only what this session measured itself is a fact (`knows`; review 2026-11-30,
        // Codex #410 F2).
        guard keeper.isKnown else { return unsaved.runs(for: key) }
        guard unsaved.holds(key) else { return keeper.runs(for: digest) }
        // This session's own runs, laid over what is stored by the one replacement rule.
        return SessionIssueRuns.merged(stored: keeper.runs(for: digest), own: unsaved.runs(for: key))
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
            // ONLY this session's own runs are held; what is stored is merged in when the content is read
            // (`runs(for:)`), so the one replacement rule is still applied against the stored answers.
            unsaved.set(runs, for: key)
            // A check evicted at the session cap is no longer shown: its sort key goes with it.
            for evicted in unsaved.lastEvicted { refreshSortKey(evicted) }
            // A session-only check sorts as it shows. (A run the keeper TOOK moves its key through the
            // keeper's own row change — `follow` — so a kept write costs no extra lookup here.)
            refreshSortKey(key)
            return .sessionOnly(why)
        }
        // Only the unsaved runs these stored runs superseded go; another detector's unsaved run stays. (A
        // keeper that reports its rows — the catalog store — has already done this through `follow`.)
        if unsaved.holds(key) {
            reconcileUnsaved(key)
            refreshSortKey(key)
        }
        return .kept
    }

    // MARK: A file proven changed (Codex #417-3)

    /// The Issues verb or pass asked `ContentFixity.describesFileNow` for this
    /// record and it said no: from now on this record's Issues displays do
    /// not show the answer kept for `fixity`'s digest. Writes nothing.
    func noteFingerprintNoLongerDescribes(recordID: UUID, fixity: ContentFixity) {
        if fingerprintChangedFor.updateValue(fixity, forKey: recordID) == nil {
            fingerprintChangedOrder.append(recordID)
            if fingerprintChangedOrder.count > Self.changedCap {
                let excess = fingerprintChangedOrder.count - Self.changedCap
                for evicted in fingerprintChangedOrder.prefix(excess) { fingerprintChangedFor[evicted] = nil }
                fingerprintChangedOrder.removeFirst(excess)
            }
        }
        revision &+= 1
    }

    /// True when this record's CURRENT fixity is one the digest policy was
    /// seen to refuse. O(1). A record rehashed since has another fixity: false.
    func fingerprintChanged(_ record: VideoRecord) -> Bool {
        guard let judged = fingerprintChangedFor[record.id] else { return false }
        return judged == record.contentFixity
    }

    /// The digest the Issues displays look a record up by: the one rule
    /// (`CatalogCommit.digest`), or nil when that digest was proven not to
    /// name the file any more. O(1).
    func displayDigest(of record: VideoRecord) -> String? {
        fingerprintChanged(record) ? nil : CatalogCommit.digest(of: record)
    }

    /// `keep`, for callers that only ask whether the check now shows.
    /// Refused (false) without a digest — identity is the whole-file
    /// SHA-256 — or with nothing to keep.
    @discardableResult
    func set(_ runs: [DetectorRun], for digest: String?) -> Bool {
        keep(runs, for: digest) != .notKept
    }
}
