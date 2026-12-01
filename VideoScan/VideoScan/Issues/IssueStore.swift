// IssueStore.swift — Issues, stage 3: each detector's latest answer for a
// content, kept in catalog.sqlite. Schema v1.17 `issue_runs` (Core
// CatalogIssueRunRows.swift); design docs/design/issues.md §6; ruling
// 2026-11-30 (docs/DECISIONS.md "Issues: the issue_runs table is approved").
//
// One sentence: "keep each detector's latest answer for a file's content,
// and give it back exactly as it was written."
//
// What this is NOT (cut, on purpose): no detector runs here, no job, no
// view, no column, no cycler (stages 2 and 4); no delete, no "clear", no
// history of older runs (a newer run replaces the row; the table has no
// second copy to reconcile); no `VideoRecord` field. `av_sync_results` is
// created by the same migration and has no store yet.
//
// Shape: a feature store behind a seam (rule 12, #337) — the model holds ONE
// (`VideoScanModel.issueStore`, like `publicMarks`); nothing here extends
// the model. It is the catalog-backed `IssueRunStoring` (Core), so the
// Issues views and verb can hold `any IssueRunStoring` and never know
// whether a session-memory store or this one is behind it. Every write goes
// through the session's ONE writer, the CatalogCommitter's side-table door
// (`commitSideTables(via: .issues)`): one synchronous transaction on the
// main actor, with the same refusals as every other write (read-only /
// viewer session, a job's write hold, a blocked or reopening catalog). No
// SQL here.
//
// Truth: catalog.sqlite is the truth; `index` is a read-only projection of
// the whole table, read when catalog.sqlite becomes the authority, read
// AGAIN whenever the catalog becomes writable again (Catalog ▸ Reopen, Adopt:
// another writer may have stored rows) and after a write whose commit could
// not be confirmed, and corrected — for every content a write touched — from
// the transaction's own read-back after each commit. What a run stores besides itself (worst,
// issue_count, summary, attempts) is derived in Core's door from the run and
// the row it replaces, never passed in. A load snapshot whose read began
// before a commit or attach is discarded (`commitEpoch`). A content nothing
// has looked at has NO runs ("Not checked yet"): absent is never "no issues".
// A row this build cannot read is shown as a FAILED run; whether it is
// analyzed again is the need rule's to say. Until the table has been read
// (`isKnown` false) nothing is known: no work is asked for, and a view must
// not say "Not checked yet". No work is asked for either in a session that
// cannot store the answer (viewer, read-only, held, blocked), nor for a
// content the door refused as not in catalog.sqlite during this session.
//
// Writer word: every run is stamped `.ui` in generation_history — also a
// BACKGROUND detector's. The history's writer words are a CHECKed column; a
// word of its own ("issues") would be a schema change needing Rick's
// approval, and the background journal's observations already ride on `.ui`
// for the same reason. The committer's log line says "via issues".
//
// Outcomes of a record (each tested, none reported as stored unless it was):
//   .recorded(attempts:)  the row now holds this run;
//   .keptEarlier          the run failed and a good answer of the same
//                         detector version is stored: that answer stays
//                         (Core's one replacement rule); not a refusal;
//   .refused(words)       nothing written for THIS run — no catalog, a
//                         read-only or viewer session, a hold, a blocked
//                         store, a content catalog.sqlite does not hold, a
//                         stored answer from a newer detector version, a run
//                         the table cannot hold. Other runs of the same
//                         batch still land; when none can, nothing commits.
//
// Memory (worst case, documented per CLAUDE.md): one `Entry` per stored row,
// held for the session. A clean run is ~200 bytes (its strings are short and
// inline); a run with issues is its sentences and evidence, typically under
// 1 KB. Today's corpus: ~6,000 contents × 3 detectors ≈ 4 MB. At 100k
// contents × 3 detectors, 2 % with issues: ~70 MB; if EVERY run carried 1 KB
// of issues, ~300 MB — bounded by the table, which only detectors grow, one
// row per (content, detector). Replaced whole on `load`; a commit replaces
// only the contents it touched.
//
// (For Rick: a write-through cache in front of a keyed table — a
// std::unordered_map<digest, small vector<run>> rebuilt from SQL once, and
// the only mutator is a blocking call into the one writer thread.)

import Combine
import Foundation
import VideoScanCore

/// The catalog side of the store: reads through the repository, writes
/// through the session's committer (the one door). Mirrors
/// PublicMarkCatalogBacking.
@MainActor
final class IssueRunCatalogBacking {

    /// One synchronous write of `body` under a few words; nil = committed.
    typealias Commit = (_ what: String, _ body: (any CatalogTransaction) throws -> Void) -> String?

    let repository: any CatalogRepository
    private let commit: Commit
    /// Why a write cannot be taken right now (nil = it can).
    let writeRefusal: () -> String?

    init(repository: any CatalogRepository, writeRefusal: @escaping () -> String?, commit: @escaping Commit) {
        self.repository = repository
        self.writeRefusal = writeRefusal
        self.commit = commit
    }

    /// The session's committer: its repository, its refusal, its door.
    convenience init(committer: CatalogCommitter) {
        self.init(repository: committer.repository, writeRefusal: { [weak committer] in
            guard let committer else { return "the catalog is closed" }
            return committer.sideTableWriteRefusal
        }, commit: { [weak committer] what, body in
            guard let committer else { return "the catalog is closed" }
            return committer.commitSideTables(what, via: .issues, body)
        })
    }

    func write(_ what: String, _ body: (any CatalogTransaction) throws -> Void) -> String? { commit(what, body) }
}

private extension CatalogRow.IssueRunLanding {
    var isRecorded: Bool { if case .recorded = self { true } else { false } }
}

/// Thrown inside the transaction when no run of a batch could be stored, so
/// nothing commits (no empty generation); its words are the first reason.
private struct IssueRunsNothingStored: Error, CustomStringConvertible {
    let description: String
}

/// Which contents' stored runs changed (IssueStore.rowChanges).
enum IssueRowsChange: Sendable, Equatable {
    /// The whole projection was replaced, or is no longer known.
    case all
    /// These contents' rows were rewritten by a commit (lowercase digests).
    case contents(Set<String>)
}

@MainActor
final class IssueStore: ObservableObject, IssueRunStoring {

    enum RecordOutcome: Equatable {
        case recorded(attempts: Int)
        /// The run failed and a good answer of the same version is stored:
        /// the earlier answer stays (the one replacement rule). Not a refusal.
        case keptEarlier
        case refused(String)
    }

    /// One run to store, for one content.
    struct Item {
        var digest: String
        var run: DetectorRun
    }

    /// One stored row as the projection holds it.
    struct Entry: Equatable {
        var run: DetectorRun
        var attempts: Int
        /// False: `run` is the failed stand-in for a report this build could not read.
        var readable: Bool
    }

    /// Bumped after every load and every commit — what a view observes.
    @Published private(set) var revision = 0
    /// Fires after every load and every commit (what `IssueRunStore` hears).
    var changes: AnyPublisher<Void, Never> { $revision.dropFirst().map { _ in }.eraseToAnyPublisher() }
    /// WHICH contents' rows changed (stage 4): what a per-content cache —
    /// the Catalog column's sort keys (IssueRunStore) — invalidates by.
    /// `.all` after a load, an attach or a failed read (the whole projection
    /// was replaced or is no longer known); `.contents` after a commit, with
    /// exactly the digests whose rows it rewrote. Sent after the projection
    /// holds the new rows, on the main actor.
    var rowChanges: AnyPublisher<IssueRowsChange, Never> { rowChangeSubject.eraseToAnyPublisher() }
    private let rowChangeSubject = PassthroughSubject<IssueRowsChange, Never>()
    /// DISPLAY ONLY: digest → that content's entries, in detector order.
    private var index: [String: [Entry]] = [:]
    /// Rows whose report this build could not read (counted at load).
    private(set) var unreadable = 0
    private var saidUnreadable: Set<String> = []
    private(set) var backing: IssueRunCatalogBacking?
    /// True once a whole-table snapshot has been applied since the last
    /// attach, and no later read of the table has failed.
    private(set) var isLoaded = false
    /// True while a read of the table is in flight (a launch's load, a
    /// reload after Catalog ▸ Reopen or an unconfirmed commit): set the
    /// moment the load is started, cleared when the NEWEST load has ended.
    /// While it is true the projection may be older than the table — a
    /// writer that decides by `needs` waits (Codex #410 F3).
    private(set) var isLoading = false
    private var loadNumber = 0
    /// IssueRunStoring: whether an empty answer means "not checked". False
    /// while the attached catalog's table has not been read, or could not
    /// be. With NO catalog behind the store (a launch on catalog.json) there
    /// are no stored results to be unread: true.
    var isKnown: Bool { backing == nil || isLoaded }
    /// The version of each detector this build runs: what the words of an
    /// unreadable stored row are decided with (a new look is promised only
    /// where `IssueRunNeed.need` will ask for one). A test may set it.
    var currentVersions: [String: Int] = IssueDetectors.currentVersions
    /// Digests the door refused as not in catalog.sqlite since the last
    /// (re)load: no work is asked for them again in this session. Bounded by
    /// the refusals of one session (64 bytes each).
    private var contentMissing: Set<String> = []
    /// The one load in flight; a new load cancels it (its snapshot is then
    /// never applied and it says nothing).
    private var loadTask: Task<String?, Never>?
    /// The one log sink (the model's console + catalog.log + videoscan.log).
    var note: (String) -> Void = { _ in }

    // MARK: Attach / load

    func attach(_ backing: IssueRunCatalogBacking) {
        loadTask?.cancel()
        self.backing = backing
        index = [:]
        unreadable = 0
        isLoaded = false
        contentMissing = []
        commitEpoch &+= 1          // a load begun on the old backing is stale
        revision &+= 1
        rowChangeSubject.send(.all)
    }

    /// The launch's one call: say everything through `note`, write through
    /// `committer`, start the load (until it lands nothing is known), and
    /// read the table again whenever the catalog becomes writable again —
    /// Catalog ▸ Reopen and Adopt both end in the committer's
    /// `onWritableAgain`, and Reopen is what follows "another writer
    /// committed": the table may hold rows this session never saw. The hook
    /// the launch installed is kept and called first.
    func attachAndLoad(_ committer: CatalogCommitter, note: @escaping (String) -> Void) {
        self.note = note
        attach(IssueRunCatalogBacking(committer: committer))
        let earlier = committer.onWritableAgain
        committer.onWritableAgain = { [weak self] in
            earlier()
            self?.reload()
        }
        reload()
    }

    /// Start reading the table again, in the background; the projection
    /// shown meanwhile is the one already held. The load task exists when
    /// this returns (it is not started by a second, later task), so a load
    /// begun afterwards always supersedes it — never the other way round.
    func reload() {
        _ = startLoad()
    }

    static let superseded = "superseded by a newer load"

    /// Read every row off the main actor (the reports are decoded there
    /// too) and replace the projection. nil = read; else the words. A load
    /// started while another is in flight CANCELS the older one: the older
    /// returns `superseded`, applies nothing and logs nothing. A load that
    /// fails leaves the store not known (`isKnown` false) and says so.
    @discardableResult
    func load() async -> String? {
        await startLoad().value
    }

    /// The one place a load task is made: cancels the one in flight, holds
    /// the new one.
    private func startLoad() -> Task<String?, Never> {
        loadTask?.cancel()
        loadNumber &+= 1
        let mine = loadNumber
        isLoading = true
        let task = Task { [weak self] () -> String? in
            guard let self else { return Self.superseded }
            let words = await self.readTable()
            if self.loadNumber == mine { self.isLoading = false }     // a superseded load leaves the flag to its successor
            return words
        }
        loadTask = task
        return task
    }

    private func readTable() async -> String? {
        do {
            // A commit (or attach) during the read makes the snapshot stale:
            // read again. A read is ~0.5 s at 100k rows and a commit bumps
            // the epoch once, so five tries only fail under a writer that
            // commits faster than the table can be read.
            for _ in 0..<5 {
                guard let backing else { return "the catalog is not open" }
                let epoch = commitEpoch
                let rows = try await backing.repository.read { reader -> [Loaded] in
                    let decoder = JSONDecoder()
                    var out: [Loaded] = []
                    try reader.issueRuns { out.append(Loaded(digest: $0.digest, decoded: $0.decoded(using: decoder))) }
                    return out
                }
                if Task.isCancelled { return Self.superseded }
                if apply(rows, takenAt: epoch) { return nil }
            }
            if Task.isCancelled { return Self.superseded }
            let words = "issue runs kept changing while they were read"
            isLoaded = false
            revision &+= 1
            rowChangeSubject.send(.all)
            note("\(words) — what has been checked is not known: no background check is asked for in this session, and stored runs may not show, until VideoScan is relaunched or the catalog is reopened")
            return words
        } catch {
            if Task.isCancelled { return Self.superseded }
            let words = String(describing: error)
            isLoaded = false
            revision &+= 1
            rowChangeSubject.send(.all)
            note("issue runs could not be read from catalog.sqlite (\(words)) — what has been checked is not known: no background check is asked for in this session, and stored runs may not show, until VideoScan is relaunched or the catalog is reopened")
            return words
        }
    }

    /// One decoded row of a load snapshot (rows arrive in digest, detector order).
    struct Loaded: Sendable {
        var digest: String
        var decoded: CatalogRow.IssueRunDecoded
    }

    /// Bumped by every commit and every `attach`; a load snapshot is stamped
    /// with it when its read starts.
    private(set) var commitEpoch = 0

    /// Replace the projection with a whole-table snapshot taken at `epoch`.
    /// Returns false — and changes nothing — when a commit or an attach
    /// happened after the snapshot's read began: an older snapshot never
    /// replaces newer committed state. O(rows).
    @discardableResult
    func apply(_ rows: [Loaded], takenAt epoch: Int) -> Bool {
        guard epoch == commitEpoch else { return false }
        var fresh: [String: [Entry]] = [:]
        var bad: [(digest: String, detector: String)] = []
        for row in rows {
            fresh[row.digest, default: []].append(Entry(run: row.decoded.run, attempts: row.decoded.attempts, readable: row.decoded.readable))
            if !row.decoded.readable { bad.append((row.digest, row.decoded.run.detector)) }
        }
        index = fresh
        contentMissing = []        // a fresh read of the table: ask again what it does not hold
        unreadable = bad.count
        sayUnreadable(bad)
        isLoaded = true
        revision &+= 1
        rowChangeSubject.send(.all)
        return true
    }

    // MARK: Reading (display) — IssueRunStoring

    /// Every detector's latest run for this content, in detector order.
    /// Empty = nothing has looked at it. O(1) in the catalog's size.
    /// A stored row this build cannot read is the failed stand-in, saying
    /// whether it is eligible to be checked again (the need rule's answer for
    /// this build's version of that detector; a detector this build does not
    /// have promises nothing), or that this session cannot store a new check.
    func runs(for digest: String) -> [DetectorRun] {
        let held = entries(for: digest)
        // The session's refusal is asked only when a row could not be read (one closure call, O(1)).
        let cannotStore = held.allSatisfy(\.readable) ? nil : writeRefusal
        return held.map { entry in
            guard !entry.readable else { return entry.run }
            var run = entry.run
            let stored = IssueRunNeed.Stored(version: run.version, outcome: run.outcome.state, attempts: entry.attempts)
            run.outcome = .failed(reason: CatalogRow.IssueRunReading.unreadableWords(
                stored: stored, currentVersion: currentVersions[run.detector] ?? 0, cannotStore: cannotStore))
            return run
        }
    }

    /// The same, with each row's attempts and whether it could be read.
    func entries(for digest: String) -> [Entry] {
        index[digest.lowercased()] ?? []
    }

    /// What the catalog holds for one detector of one content, as the
    /// re-analysis rule needs it; nil = no row.
    func stored(for digest: String, detector: String) -> IssueRunNeed.Stored? {
        entries(for: digest).first { $0.run.detector == detector }
            .map { IssueRunNeed.Stored(version: $0.run.version, outcome: $0.run.outcome.state, attempts: $0.attempts) }
    }

    /// Whether `detector` at `currentVersion` should look at this content
    /// (again): Core's `IssueRunNeed.need` over what is stored. False —
    /// no work is asked for — when the answer could not be used:
    ///   - the table has not been read (work it cannot see was done);
    ///   - this session cannot store a run now (viewer, read-only, a hold,
    ///     a blocked catalog): the door would refuse the answer;
    ///   - the door already refused this content as not in catalog.sqlite
    ///     since the last (re)load.
    func needs(_ detector: String, currentVersion: Int, for digest: String) -> Bool {
        guard isLoaded, writeRefusal == nil, !contentMissing.contains(digest.lowercased()) else { return false }
        return IssueRunNeed.need(stored: stored(for: digest, detector: detector), currentVersion: currentVersion)
    }

    /// How many contents have at least one stored run.
    var contentCount: Int { index.count }

    /// Every content with at least one stored run (lowercase digests, no
    /// order). O(contents) to walk: for an event handler that rebuilds a
    /// per-content cache after `.all`, never a view body.
    var storedDigests: [String] { Array(index.keys) }

    /// Why a record would be refused now; nil = it would be written.
    var writeRefusal: String? {
        guard let backing else { return Self.notOpen }
        return backing.writeRefusal()
    }

    static let notOpen = "the catalog is not open for writing in this session"

    // MARK: The one writer

    /// Store `run` as its detector's latest answer for `digest`.
    @discardableResult
    func record(_ run: DetectorRun, for digest: String) -> RecordOutcome {
        record([Item(digest: digest, run: run)]).first ?? .refused("nothing to store")
    }

    /// IssueRunStoring: nil = every run was stored; else the first refusal's words.
    @discardableResult
    func set(_ runs: [DetectorRun], for digest: String) -> String? {
        for case .refused(let why) in record(runs.map { Item(digest: digest, run: $0) }) { return why }
        return nil
    }

    /// Store a batch in ONE transaction; one outcome per item, in order.
    /// Every check that can say no for the whole batch runs before the
    /// transaction; inside it each run is refused or stored on its own.
    func record(_ items: [Item]) -> [RecordOutcome] {
        guard !items.isEmpty else { return [] }
        let scope = "\(items.count) run\(items.count == 1 ? "" : "s")"
        guard let backing else { return refuseAll(items, Self.notOpen, scope) }
        if let why = backing.writeRefusal() { return refuseAll(items, why, scope) }
        var landings: [CatalogRow.IssueRunLanding] = []
        var after: [String: [CatalogRow.IssueRunReading]] = [:]
        var noneStored = false, entered = false
        let refusal = backing.write("record \(scope)") { tx in
            landings = []
            after = [:]
            noneStored = false
            entered = true             // from here on the transaction has run
            for item in items { landings.append(try tx.recordIssueRun(item.run, digest: item.digest)) }
            guard landings.contains(where: \.isRecorded) else {
                noneStored = true          // roll back: no empty generation for a batch that stored nothing
                let first = landings.firstIndex { $0 != .keptEarlier } ?? 0
                throw IssueRunsNothingStored(description: Self.words(landings[first], items[first]))
            }
            // The read-back of every touched content, inside the commit.
            for (item, landing) in zip(items, landings) where landing.isRecorded {
                let key = item.digest.lowercased()
                if after[key] == nil { after[key] = try tx.issueRuns(digest: key) }
            }
        }
        for (item, landing) in zip(items, landings) where landing == .contentMissing { contentMissing.insert(item.digest.lowercased()) }
        if let refusal {
            if noneStored, landings.count == items.count {
                // Our own roll-back: every run was refused on its own and each keeps its reason. Nothing was written.
                let outcomes = zip(items, landings).map { Self.outcome($0.1, $0.0) }
                sayRefusals(items, outcomes)
                return outcomes
            }
            // The door refused before the transaction ran: nothing was written.
            guard entered else { return refuseAll(items, refusal, scope) }
            // The transaction ran and did not end in a confirmed commit (an
            // engine error part-way, or a COMMIT whose result is not known).
            // What the table holds now cannot be claimed either way: say so,
            // and read the table again so what shows is what it holds.
            note("REFUSED record \(scope) — \(refusal). The runs may not have been stored; the stored runs are being read again.")
            commitEpoch &+= 1
            reload()
            return items.map { _ in .refused(refusal) }
        }
        let decoder = JSONDecoder()
        for (digest, rows) in after {
            index[digest] = rows.map { row in
                let decoded = row.decoded(using: decoder)
                return Entry(run: decoded.run, attempts: decoded.attempts, readable: decoded.readable)
            }
        }
        commitEpoch &+= 1
        revision &+= 1
        rowChangeSubject.send(.contents(Set(after.keys)))
        let outcomes: [RecordOutcome] = zip(items, landings).map { Self.outcome($0.1, $0.0) }
        let stored = landings.count(where: \.isRecorded)
        sayRefusals(items, outcomes)
        let earlier = landings.count { $0 == .keptEarlier }
        note("OUTCOME record \(scope): \(stored) stored for \(after.count) content\(after.count == 1 ? "" : "s"), "
             + "\(items.count - stored - earlier) refused" + (earlier > 0 ? ", \(earlier) left as the earlier answer" : ""))
        return outcomes
    }

    nonisolated private static func outcome(_ landing: CatalogRow.IssueRunLanding, _ item: Item) -> RecordOutcome {
        switch landing {
        case .recorded(let attempts): .recorded(attempts: attempts)
        case .keptEarlier: .keptEarlier
        default: .refused(words(landing, item))
        }
    }

    // MARK: Words

    /// Why one landing wrote nothing, in words.
    nonisolated static func words(_ landing: CatalogRow.IssueRunLanding, _ item: Item) -> String {
        switch landing {
        case .recorded: "stored"
        case .keptEarlier:
            // Why the earlier answer stays (Codex #423-2): a failure could not finish; anything else said less.
            if case .failed = item.run.outcome {
                "the earlier answer of \(item.run.detector) version \(item.run.version) stays: a check that could not finish does not replace it"
            } else {
                "the earlier answer of \(item.run.detector) version \(item.run.version) stays: it was measured, and this run "
                    + "(\(item.run.outcome.state == "notApplicable" ? "not applicable" : item.run.outcome.state)) says less about the same bytes"
            }
        case .contentMissing: "content \(item.digest.prefix(12))… is not in catalog.sqlite (its row may still be being saved)"
        case .olderVersion(let stored):
            "catalog.sqlite already holds an answer from \(item.run.detector) version \(stored), newer than this version \(item.run.version)"
        case .unstorable(let why): why
        }
    }

    private func refuseAll(_ items: [Item], _ why: String, _ scope: String) -> [RecordOutcome] {
        note("REFUSED record \(scope) — \(why). Nothing was written.")
        return items.map { _ in .refused(why) }
    }

    private func sayRefusals(_ items: [Item], _ outcomes: [RecordOutcome]) {
        var said = 0, more = 0
        for (item, outcome) in zip(items, outcomes) {
            guard case .refused(let why) = outcome else { continue }
            if said < 10 {
                note("REFUSED \(item.run.detector) v\(item.run.version) for content \(item.digest.prefix(12))… — \(why). Nothing was written for it.")
                said += 1
            } else {
                more += 1
            }
        }
        if more > 0 { note("… and \(more) more run(s) refused") }
    }

    private func sayUnreadable(_ bad: [(digest: String, detector: String)]) {
        let fresh = bad.filter { saidUnreadable.insert("\($0.digest)|\($0.detector)").inserted }
        for row in fresh.prefix(10) {
            note("the stored \(row.detector) result for content \(row.digest.prefix(12))… could not be read — "
                 + "shown as failed. Nothing was changed.")
        }
        if fresh.count > 10 { note("… and \(fresh.count - 10) more stored result(s) this version cannot read — shown as failed") }
    }
}
