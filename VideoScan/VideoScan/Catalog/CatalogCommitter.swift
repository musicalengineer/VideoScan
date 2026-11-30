// CatalogCommitter.swift
// Where the three save funnels go once catalog.sqlite is the authority
// (cutover B2, docs/archive/design/catalog_cutover_f_prime_2026_10_17.md §3 and §10
// "B2-lite"). One sentence: when the app would have saved catalog.json, it
// commits the records that changed since the last commit into catalog.sqlite
// instead — same debounce, same synchronous save at quit.
//
// B2.2 — ONE SYNCHRONOUS TURN. Two codex rounds in a row (B2, B2.1 closing
// pass) found loss in the off-main "flight" machinery, so the commit was
// re-scoped (safety-critical rule 5): a commit runs ENTIRELY on the main
// actor, snapshot to baseline, with no `await`, no Task and no semaphore in
// between —
//   1. a `VideoRecordDTO` snapshot per record and its fingerprint
//      (CatalogChangeDetector: the hashing still spreads over the cores;
//      the main thread waits for it);
//   2. the changed rows → ONE plan → `CatalogCommit.runBlocking`
//      (`repository.writeBlocking`: GRDB's writer; the main thread waits):
//      purges, then per row insert / update / held / partial / refused,
//      then the Master Archive designation;
//   3. the baseline moves (CatalogCommitBaseline.absorb), the committed
//      curated values go onto the other copies of the same content
//      (`propagate`), held rows get Fill In Full Hashes, one line to the sink.
// So no record can change while a commit runs: an edit "during" a commit, a
// marker change during a first insert, a quit overlapping a commit — the
// whole race class codex found — can no longer be written.
// Cost (B2, M4, Debug, 14k rows): detection 45–83 ms + a one-row write
// 25–33 ms, ≈ 0.1 s of blocked UI per save — about today's JSON save.
// Pinned by CatalogCommitScaleTests.syncCommit* (1 row < 150 ms, 1,000 rows
// < 1.5 s); CatalogCommitterSyncSensorTests fails if a hop comes back.
//
// Doors: the 2 s debounce (it only decides WHEN the synchronous commit
// runs), `commitNow` (quit and every synchronous save), `commitAcknowledged`
// (the same synchronous commit; returns its truth), `commitNow(ids:)` (the
// removal markers), `purge(ids:reason:)` (a door took records out),
// `commitBeforeReplacing` (placeRecord saves the record it replaces first).
//
// Removal markers (gap 2; B2.3 veto). catalog.sqlite wants every marker
// revision with its own tombstone. The one marker writer asks BEFORE a
// change (`markerWillChange`), and the answer is binding (codex B2.2 P1: a
// pre-commit that failed used to be ignored, the change went ahead, and the
// store then refused that row — and every later save of it — for good):
//   * a person's request (`.request`: Trash, Remove, Restore, Undo, an
//     audit's mark) is REFUSED while no commit can be written now — held by
//     a job, read-only / refused, being reopened — with words saying why and
//     when to try again: "the catalog can't save (…); try again when …";
//   * any change (`.request` or `.diskFact`, a file that already left) of a
//     row whose previous marker change is not committed yet commits that one
//     NOW, synchronously; when it cannot be stored the change is REFUSED —
//     the store holds revision n before any record moves to n+1, always.
// A refused change touches nothing (no revision bump). After a change
// (`markerDidChange`) the row is remembered and one commit is asked for at
// once (zero delay), so Trash of 1,000 rows in one turn is ONE commit.
//
// Purges (gap 3; B2.3 — codex B2.2 finding (e)). A row is purged
// (tombstoned; a held row's payload KEPT, `pending_purges`) ONLY when a door
// that removes a record from the catalog says so: `purge(ids:reason:)`,
// through VideoScanModel.purgeCatalogRows, in the same turn as the removal.
// Absence proves nothing — B2.2 purged an id absent at two full commits,
// and codex showed a live file's row (and its saved curated values) could
// go that way. An id the store holds that left memory with no door's purge
// is a BUG: said once per id ("left memory without a purge — kept in the
// catalog") and kept.
//
// Held rows (gap 1): durable only at the fingerprint of the payload the
// store holds — a failed pending update leaves the row dirty and NOT durable.
//
// Outcomes and what the person sees (the console, catalog.log and
// videoscan.log through `sink`; `blockedReason` drives the Reopen item):
//   committed / nothing to write  → the baseline moves; a refused row is
//                                   named ONCE and not sent again until it
//                                   changes; a held row (no whole-file hash)
//                                   is durable and counted in one line;
//   held (MOPS-16)                → nothing written; re-checked every 2 s
//                                   until the holder lets go (only the
//                                   holder's OWN token passes);
//   refused / generation mismatch → nothing written, the records stay
//                                   changed, the store's words are shown, and
//                                   NO further commit is tried until the
//                                   person chooses Catalog ▸ Reopen SQLite
//                                   Catalog (never retried silently);
//   file-stop (GH #359)           → catalog.sqlite or its latch is not the
//                                   file this session opened: refused like
//                                   any refusal, but the words say "quit and
//                                   reopen" and Catalog ▸ Reopen is REFUSED
//                                   (it would open the replacement and
//                                   commit memory into it);
//   marker change refused         → the row is left exactly as it was; the
//                                   door shows the words (once per reason
//                                   here, per row at the door).
//
// Memory: CatalogCommitBaseline (≈ 150 B a record); a commit holds one
// snapshot per record for its length (the snapshots share their strings and
// arrays with the records).
//
// (For Rick: a write-behind flusher whose flush is now a plain blocking
// call on the UI thread — dirty bits computed by checksum, a 2-second timer
// deciding when to flush, and nothing else running while it does. The
// marker veto is a "can I take the lock?" asked before the mutation, the
// purge an explicit erase(key) from the code that erased the element.)

import Foundation
import VideoScanCore

/// What a removal-marker change is, for the veto (B2.3).
enum CatalogMarkerChange: Sendable {
    /// A person's request or an audit's mark: refused while no commit can
    /// be written now.
    case request
    /// The disk already changed (the file is in the Trash): refused only
    /// when the row's previous marker change cannot be stored first.
    case diskFact
}

@MainActor
final class CatalogCommitter {

    /// What the funnels hand over at the moment of a commit.
    struct Input {
        var records: [VideoRecord]
        var designation: MasterArchiveDesignation?
        /// `Clear Master Archive` authorised the designation's removal.
        var clearAuthorized: Bool
        /// MOPS-16: the job holding catalog writes, if any, and its token.
        var holdReason: String?
        var holdOwner: CatalogWriteHoldOwner?
        /// Codex cycle #112: why this session may not write at all (a viewer,
        /// a read-only launch, a Switch freeze — `CatalogReadOnlyFacts
        /// .readOnlyWords`). Non-nil refuses EVERY commit at admission.
        var readOnlyReason: String? = nil
    }

    /// How long after the last edit the timer's commit runs: 2 s. Nothing
    /// in the app binds this — it only decides WHEN the same commit runs —
    /// so production always reads the default.
    ///
    /// Task-local so a test can shorten it for one scope and stop sleeping
    /// out real seconds:
    ///
    ///     CatalogCommitter.$debounce.withValue(.milliseconds(50)) { model.setUserNotes(…) }
    ///
    /// Read when a commit is SCHEDULED (`scheduleCommit`'s default argument),
    /// on the scheduling task — so it reaches a committer built deep inside
    /// a launch, which an init parameter would not. No global setter:
    /// parallel tests each see their own value.
    /// (For Rick: a `thread_local` override that follows the coroutine and
    /// is popped at the closing brace.)
    @TaskLocal static var debounce: Duration = .seconds(2)
    /// Lines naming records that left memory without a purge, per commit.
    static let unpurgedLinesPerCommit = 10

    let repository: any CatalogRepository
    /// The one "this content's provenance_assertions rows changed" signal of
    /// this session: every provenance store that writes those rows posts its
    /// read-back here, and every store that shows them hears it (Codex round
    /// 2, 2026-11-27 — a carrier write refreshes every reader).
    let provenanceAssertions = ProvenanceAssertionsFeed()
    private let input: () -> Input
    private let sink: (String) -> Void
    /// After curated fields were copied onto other copies of a content.
    var onCopiesUpdated: () -> Void = {}
    /// The date seam (`isDateReadOnly`): a date is never copied onto an
    /// archived copy from one that is not (Codex #383, rule 3).
    var dateFixed: (VideoRecord) -> Bool = { _ in false }
    /// The blocked state changed (the Reopen item follows it).
    var onBlockedChanged: (String?) -> Void = { _ in }
    /// New rows with no whole-file hash are held: queue Fill In Full Hashes.
    var onNeedDigest: (Set<UUID>) -> Void = { _ in }
    /// The held set changed (a held row was stored or left the catalog).
    var onHeldChanged: (Set<UUID>) -> Void = { _ in }
    /// A reopen or an adopt made the store writable again.
    var onWritableAgain: () -> Void = {}
    /// True when `record` is THIS session's live record (not a detached
    /// snapshot, not another session's): only those can be vetoed.
    var owns: (VideoRecord) -> Bool = { _ in true }

    private var baseline = CatalogCommitBaseline()
    /// The designation catalog_state holds as far as this session knows.
    private var storedDesignationJSON: String?
    private var debounceTask: Task<Void, Never>?
    /// Rows whose removal marker changed since their last commit.
    private var markerDirty: Set<UUID> = []
    /// Ids a door removed from the catalog, not yet purged (id → why).
    private var purgeRequested: [UUID: String] = [:]
    /// Of `purgeRequested`: purged id → the record that replaces it
    /// (P0 2026-10-22, codex #123 F4 — kept while the store keeps the row).
    private var replacedBy: [UUID: UUID] = [:]
    /// Of `replacedBy`: kept purges already named as waiting on a
    /// replacement that is gone (said once each, codex #124 F2).
    private var notedUnresolved: Set<UUID> = []
    /// Reopen / Adopt / Restore is closing and opening the store: no commit runs.
    private var reopening = false
    /// GH #343: catalog.sqlite was restored from a backup this session. The
    /// records in memory are the catalog as it WAS; nothing may be committed
    /// into the restored file, ever, by this session — quit and reopen.
    private(set) var restoreStop: String?
    private var heldBy: String?
    private var lastRefusalNote: String?
    private var lastMarkerRefusal: String?
    private(set) var blockedReason: String? {
        didSet { if blockedReason != oldValue { onBlockedChanged(blockedReason) } }
    }
    private(set) var lastOutcome: CatalogCommit.Outcome?
    /// catalog.sqlite's generation as this session last knew it: the
    /// launch's read, then every commit's, a reopen's and an adopt's. What
    /// a synchronous stamp (the quit copy's header) records — never the
    /// frozen JSON store's (QA r1 F3, 2026-10-21). Async callers may read
    /// the repository itself (`generationNow()`).
    private(set) var knownGeneration = 0
    /// Writes attempted (tests and the status line).
    private(set) var commitCount = 0
    /// The last commit's snapshot + fingerprint cost.
    private(set) var lastDetection: Duration = .zero

    /// A commit is waiting on the timer (tests wait on this).
    var isBusy: Bool { debounceTask != nil }
    /// Ids held in `pending_rows` (no whole-file hash yet).
    var heldIDs: Set<UUID> { Set(baseline.held.keys) }

    init(repository: any CatalogRepository, storedDesignationJSON: String?,
         input: @escaping () -> Input, sink: @escaping (String) -> Void) {
        self.repository = repository
        self.storedDesignationJSON = storedDesignationJSON
        self.input = input
        self.sink = sink
    }

    // MARK: - Baseline

    /// The store holds exactly these records (right after a load, before
    /// the launch-time migrations run — what they change is then committed).
    /// `held`: records that came from `pending_rows` (still no row).
    func adoptBaseline(_ records: [VideoRecord], held: Set<UUID> = [], generation: Int? = nil) {
        if let generation { knownGeneration = generation }
        baseline.adopt(records, held: held)
        markerDirty = []
        purgeRequested = [:]
        replacedBy = [:]
        notedUnresolved = []
    }

    /// Refuse every commit until a person reopens (a read-only open).
    func block(_ reason: String) {
        blockedReason = reason
    }

    /// Records whose state is durable nowhere in catalog.sqlite (tests; the
    /// quit's question). A held row counts only when it changed since its
    /// `pending_rows` payload was stored.
    func changedRecordCount() -> Int {
        unsavedRecords().count
    }

    /// The records whose current state is durable NOWHERE in catalog.sqlite
    /// — changed since the baseline, or refused — and nothing else: what the
    /// quit's rescue copy holds (GH #356), based on `knownGeneration`. A
    /// held row whose `pending_rows` payload has exactly its current
    /// fingerprint is durable there and is left out (Codex #381 P2: one
    /// failed edit used to rescue the whole pending set) — the same rule as
    /// `CatalogCommitBaseline.notDurable`.
    /// O(records) fingerprinting; called at quit and by tests, never per frame.
    func unsavedRecords() -> [VideoRecord] {
        let records = input().records
        let prints = CatalogChangeDetector.fingerprints(of: records.map(VideoRecordDTO.init))
        return CatalogChangeDetector.changed(records.map(\.id), fingerprints: prints, baseline: baseline.prints)
            .filter { !baseline.isDurablyHeld(records[$0].id, at: prints[$0]) }
            .map { records[$0] }
    }

    /// The commit can't run only because a job holds catalog writes (MOPS-16)
    /// — the one refusal that may clear by itself (the quit waits it out).
    var isHeldByJob: Bool {
        !reopening && blockedReason == nil && input().readOnlyReason == nil && input().holdReason != nil
    }

    // MARK: - Removal markers (through CatalogMarkerRelay)

    /// The marker of `record` is about to change. nil = it may; else the
    /// words ("the catalog can't save (…); try again when …") and the
    /// writer must leave the row exactly as it is. See the header.
    func markerWillChange(_ record: VideoRecord, kind: CatalogMarkerChange) -> String? {
        guard owns(record) else { return nil }
        let id = record.id
        if kind == .request, let why = saveRefusal() { return refuseMarker(why) }
        guard markerDirty.contains(id) else { return nil }
        commitNow(ids: markerDirty)
        guard markerDirty.contains(id) else { return nil }
        let words = baseline.waiting[id]?.words ?? "its previous removal-marker change is not saved yet"
        return refuseMarker(saveRefusal() ?? Self.cantSave(words, until: "that change is saved"))
    }

    /// The marker of `id` changed (its revision already bumped): commit it
    /// as soon as this turn ends — one commit for a whole batch.
    func markerDidChange(id: UUID) {
        guard baseline.prints[id] != nil else { return }
        markerDirty.insert(id)
        scheduleCommit(after: .zero)
    }

    /// Why no commit can be written right now, in the person's words; nil
    /// when one can. (Internal: the quit's recovery-copy words use it.)
    func saveRefusal() -> String? {
        if reopening { return Self.cantSave("it is being reopened", until: "the reopen finishes") }
        // GH #359: catalog.sqlite (or its latch) is not the file this session
        // opened. The words end "quit and reopen" — never Catalog ▸ Reopen,
        // which would open the replacement and commit memory into it.
        if let stop = fileStop { return Self.cantSaveUntilQuit(stop) }
        if let blockedReason { return Self.cantSave(blockedReason, until: "you choose Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog") }
        let now = input()
        if let readOnly = now.readOnlyReason { return Self.readOnlyWords(readOnly) }
        if let hold = now.holdReason { return Self.cantSave("held — \(hold)", until: "that job finishes") }
        return nil
    }

    /// Said once per reason (a batch of 1,000 refusals is one line here;
    /// the door names its rows).
    private func refuseMarker(_ why: String) -> String {
        if lastMarkerRefusal != why {
            lastMarkerRefusal = why
            sink("Catalog store: REFUSED a removal-marker change — \(why). The row is left as it was.")
        }
        return why
    }

    static func cantSave(_ words: String, until: String) -> String {
        "the catalog can't save (\(words)); try again when \(until)"
    }

    /// GH #359: no "try again when" — the stop's own words say quit and reopen.
    static func cantSaveUntilQuit(_ stop: String) -> String {
        "the catalog can't save (\(stop))"
    }

    /// GH #359: the store's file-stop words while saving stopped because
    /// catalog.sqlite or its latch was replaced or moved. Only read while
    /// commits are already blocked, so a working session pays no `stat`.
    private var fileStop: String? {
        restoreStop ?? (blockedReason == nil ? nil : repository.fileStopWords)
    }

    /// Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog is refused after a file-stop.
    var canReopen: Bool { blockedReason != nil && fileStop == nil }

    /// A read-only session never saves; there is no "try again when".
    static func readOnlyWords(_ why: String) -> String {
        "the catalog is read-only in this session (\(why)) — nothing is saved"
    }

    // MARK: - The doors

    /// `saveCatalogDebounced`: 2 s after the last call, one commit.
    func scheduleCommit(after delay: Duration = CatalogCommitter.debounce) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.commitFromTimer()
        }
    }

    /// `saveCatalogNow` (quit, Delete All, every synchronous save): one
    /// synchronous commit. True when every changed record is now in
    /// catalog.sqlite (held rows count as durable at their payload).
    @discardableResult
    func commitNow() -> Bool {
        cancelTimer()
        return commit(.quit, owner: nil, scope: .everything)
    }

    /// `saveCatalogAcknowledged`: the same synchronous commit; its truth is
    /// returned. `owner`: the MOPS-16 token the caller presents — only the
    /// holder's own passes.
    func commitAcknowledged(owner: CatalogWriteHoldOwner?) async -> Bool {
        cancelTimer()
        return commit(.acknowledged, owner: owner, scope: .everything)
    }

    /// The removal-marker door: only these rows, now.
    @discardableResult
    func commitNow(ids: Set<UUID>) -> Bool {
        commit(.save, owner: nil, scope: .only(ids))
    }

    /// `placeRecord` is about to replace `id` at its path (B2.5, codex
    /// B2.4 F1): the record's CURRENT values are committed now, so an edit
    /// made inside the debounce is in files / the display rows /
    /// row_knowledge before anything is inherited, purged or retired.
    /// nil = durable; else the words why not (held, blocked, being
    /// reopened, refused) — and the caller must replace nothing.
    func commitBeforeReplacing(_ id: UUID) -> String? {
        if commitNow(ids: [id]) { return nil }
        return saveRefusal() ?? baseline.waiting[id]?.words ?? "its current values could not be stored"
    }

    /// GH #339, Held Back at Import ▸ Carry Selected…: the records Rick
    /// confirmed a carry onto, committed NOW through the commit door under
    /// its own writer (`import carry`: the provenance lands in
    /// generation_history and row_knowledge). Only these rows. nil = every
    /// one is stored; else the words — the caller closes no held-back row.
    /// (The same synchronous commit as the marker door, another door name.)
    func commitCarried(ids: Set<UUID>) -> String? {
        if let why = saveRefusal() { return why }
        if commit(.importCarry, owner: nil, scope: .only(ids)) { return nil }
        return saveRefusal() ?? ids.lazy.compactMap { self.baseline.waiting[$0]?.words }.first ?? "the rows could not be stored"
    }

    /// GH #520, the launch notice's Apply…: the rescued records Rick chose to
    /// apply, committed NOW through the commit door under its own writer
    /// (`rescue apply`: the provenance lands in generation_history and
    /// row_knowledge). Only these rows. nil = the commit ran (the caller
    /// checks each row with `notDurable`); else the words, nothing written.
    func commitRescued(ids: Set<UUID>) -> String? {
        if let why = saveRefusal() { return why }
        cancelTimer()
        _ = commit(.rescueApply, owner: nil, scope: .only(ids))
        return saveRefusal()
    }

    /// Of `ids`, the records whose current state is durable NOWHERE in
    /// catalog.sqlite (changed since the baseline, or refused) — the same
    /// rule as `unsavedRecords`, for these rows only (O(ids)).
    func notDurable(_ ids: Set<UUID>) -> Set<UUID> {
        let records = input().records.filter { ids.contains($0.id) }
        let prints = CatalogChangeDetector.fingerprints(of: records.map(VideoRecordDTO.init))
        let changed = CatalogChangeDetector.changed(records.map(\.id), fingerprints: prints, baseline: baseline.prints)
            .filter { !baseline.isDurablyHeld(records[$0].id, at: prints[$0]) }
            .map { records[$0].id }
        return Set(changed).union(ids.subtracting(records.map(\.id)))
    }

    /// The store holds a row (or a held payload) for `id`.
    func storesRow(_ id: UUID) -> Bool { baseline.holds(id) }

    /// Why the store did not take `id` at its last commit, if it said.
    func refusalWords(_ id: UUID) -> String? { baseline.waiting[id]?.words }

    /// GH #339 (Codex #385 #5): BEFORE a carry touches these records, the
    /// person's own pending edits on them (typed inside the 2 s debounce)
    /// are committed now through the ordinary save door — durable, and
    /// attributed to the person, not to `import carry`. nil = every one is
    /// durable (a clean row is); else the words, and the carry writes nothing.
    func commitPending(ids: Set<UUID>) -> String? {
        if let why = saveRefusal() { return why }
        if commitNow(ids: ids) { return nil }
        return saveRefusal() ?? ids.lazy.compactMap { self.baseline.waiting[$0]?.words }.first ?? "the rows could not be stored"
    }

    /// A safety copy of catalog.sqlite is about to be sealed (`VACUUM INTO`,
    /// B2.3): what is in memory is committed FIRST, so the copy holds what
    /// the person sees — including an edit typed inside the 2 s debounce
    /// (adversarial review 2026-10-18 #3; the catalog.json snapshot was
    /// written from memory for the same reason, QA #7). nil = the commit ran
    /// (the copy may be sealed); else the words why no commit can be written
    /// now — held, blocked, being reopened, refused — and the caller must
    /// not seal a copy that lags memory. A row the store itself refuses
    /// (named once at its commit) does not stop the copy: it is said here
    /// and the copy carries that row's last stored values.
    func commitBeforeSafetyCopy() -> String? {
        cancelTimer()
        let stored = commit(.save, owner: nil, scope: .everything)
        if let why = saveRefusal() { return why }
        if !stored {
            sink("Catalog store: safety copy — \(baseline.waiting.count) row(s) the store would not take are in it at their last stored values")
        }
        return nil
    }

    /// Catalog folders (2026-10-19, EventsCatalogBacking.swift): why a
    /// folder change cannot be written now — the same refusals as a
    /// person's marker request (read-only session, held, blocked, being
    /// reopened) — nil when it can.
    var folderWriteRefusal: String? { saveRefusal() }

    /// Catalog folders: ONE synchronous write of a folder change (its
    /// `events` rows, its decisions, its membership folds), on the main
    /// actor like every commit here. nil = committed; else the words, and
    /// nothing was written. Records are not touched: their baseline is
    /// unaffected (the store tracks the generation itself).
    func commitFolders(_ what: String, _ body: (any CatalogTransaction) throws -> Void) -> String? {
        commitSideTables(what, via: .folders, body)
    }

    /// The side tables a person's decision writes outside the records:
    /// Catalog folders (2026-10-19), the footage likeness the split records,
    /// the ignore list (schema v1.11), provenance roles (v1.12,
    /// Provenance ▸ Set Role), the public bit (v1.15, Make Public) and the
    /// estimated provenance a rule proposes (2026-11-10).
    /// Each says which in the log line.
    enum SideTable: String, Sendable {
        case folders
        case footageLikeness = "footage likeness"
        case ignoredContent = "ignored content"
        case provenanceRoles = "provenance roles"
        case publicMarks = "public marks"
        /// Estimated provenance (DECISIONS 2026-11-10): the rule's inferred
        /// rows from Estimate Provenance and Rick's "Not Right" — rows of
        /// `provenance_assertions` (v1.13), through ProvenanceEstimateStore.
        case provenanceEstimates = "provenance estimates"
        /// The three provenance fields Rick types (DECISIONS 2026-11-27):
        /// digitization date, tape, source — rows of `provenance_assertions`
        /// by 'rick', through ProvenanceFieldsStore.
        case provenanceFields = "provenance fields"
        /// The background helper's observations (schema v1.13), from its
        /// journal through JournalApplier — the only road in (design §3.4).
        case observations = "background observations"
        /// GH #339: a held-back row closed after Rick confirmed carrying its
        /// tag / date / place onto a proven moved copy (HeldBackStore).
        case heldBack = "held back at import"
        /// Each detector's latest answer for a content (schema v1.17,
        /// `issue_runs`), from IssueStore — the only road in.
        case issues

        var change: String {
            switch self {
            case .folders: "a folder change"
            case .issues: "an issues change"
            default: "a \(rawValue) change"
            }
        }
    }

    /// Why a side-table change cannot be written now (the same refusals
    /// as a person's marker request) — nil when it can.
    var sideTableWriteRefusal: String? { saveRefusal() }

    /// ONE synchronous write of a side-table change, on the main actor like
    /// every commit here. nil = committed; else the words, and nothing was
    /// written. Records are not touched: their baseline is unaffected (the
    /// store tracks the generation itself). `writer`: the generation_history
    /// writer (a person's decision is `.ui`; GH #339's closure after a carry
    /// is `.importCarry`, Codex #385 #9).
    func commitSideTables(_ what: String, via table: SideTable, as writer: CatalogWriter = .ui,
                          _ body: (any CatalogTransaction) throws -> Void) -> String? {
        if let why = saveRefusal() { return why }
        switch repository.writeBlocking(as: writer, body) {
        case .committed(let generation):
            knownGeneration = generation   // codex cycle #116 F3: the quit copy's header stamp
            sink("Catalog store: OUTCOME commit generation \(generation) via \(table.rawValue) — \(what)")
            return nil
        case .refused(let words):
            sink("Catalog store: REFUSED \(table.change) (\(what)) — \(words). Nothing was written.")
            return words
        case .generationMismatch(let expected, let found):
            let words = "another writer committed generation \(found) (this session expected \(expected)) — reopen the catalog"
            blockedReason = words
            sink("Catalog store: REFUSED \(table.change) (\(what)) — \(words). Nothing was written.")
            return words
        }
    }

    /// A door took these records out of the catalog (VideoScanModel
    /// .purgeCatalogRows): their rows are purged in one synchronous commit
    /// now — or, while the store is held or blocked, at the first commit
    /// that can run. The ONLY way a row is purged (B2.3).
    /// `replacements`: purged id → the record that replaces it (a rescan's
    /// fresh instance), from the door that made the swap — the store then
    /// purges the old row only together with a stored or held replacement
    /// (P0 2026-10-22, codex #123). Absent = a plain removal.
    ///
    /// The kept relations are reconciled FIRST, over every id the door
    /// names — stored or not (codex #124 F2): a kept purge waiting on a
    /// replacement the store never took follows what happens to that
    /// replacement (`reconcileKept`).
    func purge(ids: Set<UUID>, reason: String, replacements: [UUID: UUID] = [:]) {
        let reconciled = reconcileKept(removed: ids, replacements: replacements)
        let known = ids.filter { baseline.holds($0) }
        guard !known.isEmpty || reconciled else { return }
        for id in known {
            purgeRequested[id] = reason
            if let r = replacements[id], r != id { replacedBy[id] = r }
        }
        if !known.isEmpty { sink("Catalog store: START purge of \(known.count) row(s) — \(reason)") }
        commit(.save, owner: nil, scope: .everything)
    }

    /// A kept purge (A, waiting on B) when a door removes B before the
    /// store took it (codex #124 F2). True when a relation changed.
    ///   * B is swapped for C (`replacements[B] = C`): A now waits on C and
    ///     goes with it — so C never meets A's live row at the same path.
    ///   * B is removed outright (no replacement — gone from disk, Delete
    ///     All): A's dependency is RELEASED, and so is its purge request.
    ///     A is NOT purged on B's account: nothing proved A's own file
    ///     gone, and the old row may go only beside a stored replacement.
    ///     A stays in the catalog, named here (and once more as a record
    ///     that left memory without a purge); after a reload its own
    ///     evidence decides it.
    /// A relation to a replacement the store DOES hold is left alone: that
    /// dependency is already met (`duePurges` sends A).
    private func reconcileKept(removed ids: Set<UUID>, replacements: [UUID: UUID]) -> Bool {
        let waiting = replacedBy.filter { ids.contains($0.value) && !baseline.holds($0.value) }
        for (old, gone) in waiting.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            if let next = replacements[gone], next != gone, next != old {
                replacedBy[old] = next
                sink("Catalog store: row \(old.uuidString) now waits for \(next.uuidString), "
                     + "which replaced \(gone.uuidString) before it was stored")
            } else {
                replacedBy[old] = nil
                purgeRequested[old] = nil
                sink("Catalog store: KEPT \(old.uuidString) — the record that was to replace it (\(gone.uuidString)) "
                     + "left the catalog before it was stored; the row stays and is not purged on its account")
            }
        }
        return !waiting.isEmpty
    }

    private func commitFromTimer() {
        debounceTask = nil
        commit(.save, owner: nil, scope: .everything)
    }

    private func cancelTimer() {
        debounceTask?.cancel()
        debounceTask = nil
    }

    // MARK: - Reopen / adopt

    /// Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog: close, open again, and — when the
    /// store is writable — commit what is still changed.
    func reopen(at url: URL) async {
        // GH #359: the file at `url` is not the one this session opened —
        // reopening it would commit memory into the replacement. Refused,
        // the store left as it is, the same words as every refused save.
        if let stop = fileStop ?? repository.fileStopWords {
            blockedReason = stop
            sink("Catalog store: REFUSED Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog — \(stop). Nothing was opened or written.")
            return
        }
        reopening = true
        cancelTimer()
        await repository.close()
        for line in repository.lastCloseNotes { sink(line) }        // GH #359 QA r2-2
        // codex #117 F4: a swap while close was pending is a stop too —
        // re-checked AFTER close and BEFORE opening; a stop opens nothing.
        if let stop = repository.fileStopWords {
            reopening = false
            blockedReason = stop
            sink("Catalog store: REFUSED Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog — \(stop). Nothing was opened or written.")
            return
        }
        let opened = await repository.open(at: url, requiringLatch: true)   // QA r1 D (#359): no latch, no reopen
        reopening = false
        switch opened {
        case .readWrite:
            if let now = try? await repository.read({ $0.generation }) { knownGeneration = now }
            sink("Catalog store: OUTCOME reopened catalog.sqlite — writes allowed again; committing what is still changed")
            becameWritable()
        case .readOnly(let reason), .refused(let reason):
            blockedReason = "read-only: \(reason)"
            sink("Catalog store: OUTCOME reopened catalog.sqlite READ-ONLY — \(reason)")
        }
    }

    /// Catalog ▸ Catalog Status… ▸ Adopt This SQLite Catalog… (gap 5): the person accepted a
    /// restored catalog.sqlite below the high-water this Mac already wrote.
    func adopt(toHighWater highWater: Int) async -> CatalogAdoptOutcome {
        if let restoreStop {
            sink("Catalog store: REFUSED Adopt This SQLite Catalog — \(restoreStop). Nothing changed.")
            return .refused(reason: restoreStop)
        }
        reopening = true
        cancelTimer()
        let outcome = await repository.adopt(toHighWater: highWater)
        reopening = false
        switch outcome {
        case .adopted(let from, let to):
            knownGeneration = to
            sink("Catalog store: OUTCOME adopted catalog.sqlite at generation \(from) as generation \(to) — writes allowed again; "
                 + "committing what changed while it was read-only")
            becameWritable()
        case .refused(let words):
            sink("Catalog store: REFUSED Adopt This SQLite Catalog — \(words). Nothing changed.")
        }
        return outcome
    }

    // MARK: - Restore from Backup… (GH #343, CatalogBackupRestore.swift)

    /// The restore's write hold: what is in memory was committed first
    /// (`commitBeforeSafetyCopy`); from here no commit, side-table write or
    /// marker change is admitted (`reopening`) until `endRestore` or
    /// `stopAfterRestore`. Synchronous, on the main actor: nothing can be
    /// admitted between the commit-first and this.
    func beginRestore() {
        cancelTimer()
        reopening = true
    }

    /// The restore was refused before it wrote: writes resume as before.
    func endRestore() {
        reopening = false
        scheduleCommit()
    }

    /// The restore wrote catalog.sqlite (and the store closed itself): this
    /// session stops for good. Every door refuses with `words` (they end
    /// "quit and reopen"); Reopen and Adopt are refused; the quit saves nothing.
    func stopAfterRestore(_ words: String) {
        cancelTimer()
        restoreStop = words
        reopening = false
        blockedReason = words
        sink("Catalog store: saving stopped for this session — \(words)")
    }

    /// catalog.sqlite's generation read now from the store (one small read);
    /// `knownGeneration` when the read fails.
    func generationNow() async -> Int {
        (try? await repository.read { $0.generation }) ?? knownGeneration
    }

    private func becameWritable() {
        blockedReason = nil
        lastRefusalNote = nil
        lastMarkerRefusal = nil
        baseline.forgetWaiting()
        onWritableAgain()
        scheduleCommit()
    }

    // MARK: - One commit (synchronous: snapshot → write → baseline, one turn)

    /// Which records a commit looks at.
    private enum Scope {
        /// Every record; the purges the doors asked for; the designation.
        case everything
        /// Only these rows (the marker door): no purges, no designation.
        case only(Set<UUID>)
    }

    /// The changed records of one commit: what is sent, and what waits
    /// (the store took nothing from it at this fingerprint).
    private struct Detection {
        var items: [CatalogCommit.Item] = []
        var waiting: [(id: UUID, print: CatalogChangeDetector.Fingerprint)] = []
    }

    /// The plan, and the designation text it carries.
    private struct Prepared {
        let plan: CatalogCommit.Plan
        let designationJSON: String?
    }

    /// One synchronous commit. True when every changed record is stored
    /// (as a row, or held in `pending_rows` at its current state).
    @discardableResult
    private func commit(_ door: CatalogWriter, owner: CatalogWriteHoldOwner?, scope: Scope) -> Bool {
        guard let now = admit(owner: owner) else { return false }
        let clock = ContinuousClock()
        let start = clock.now
        var detected = detect(now.records, scope: scope)
        lastDetection = clock.now - start
        // GH #528: a date on a copy of archived content is refused here too.
        let refusal = ArchivedContentDateRefusal.refuse(detected.items, records: now.records, isArchivedItself: dateFixed,
                                                        owns: owns, baselinePrints: baseline.prints)
        detected.items = refusal.items
        for line in refusal.lines { sink(line) }
        let durableWaiting = baseline.notDurable(detected.waiting) == 0
        guard let prepared = prepare(door, detected, now: now, scope: scope) else { return durableWaiting }
        let outcome = CatalogCommit.runBlocking(prepared.plan, on: repository)
        commitCount += 1
        lastOutcome = outcome
        return absorb(outcome, prepared) && durableWaiting
    }

    /// nil = nothing may be written now (reopening, blocked, or held —
    /// said once). Otherwise the records, designation and hold as they are.
    private func admit(owner: CatalogWriteHoldOwner?) -> Input? {
        guard !reopening else { return nil }
        if let blockedReason {
            if let stop = fileStop {
                noteOnce("Catalog store: NOT SAVED — \(stop)")       // GH #359: quit and reopen, not Reopen
            } else {
                noteOnce("Catalog store: NOT SAVED — \(blockedReason) (Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog)")
            }
            return nil
        }
        let now = input()
        // Codex cycle #112: the session's read-only facts gate EVERY commit —
        // the timer's, saveNow / acknowledged, the marker door and the safety
        // copy's commit-first all come through here. Not re-armed: a
        // read-only session has nothing to wait for.
        if let readOnly = now.readOnlyReason {
            noteOnce("Catalog store: NOT SAVED — \(Self.readOnlyWords(readOnly))")
            return nil
        }
        if let hold = now.holdReason, owner == nil || owner != now.holdOwner {
            if heldBy != hold { sink("Catalog store: HELD — \(hold); the commit waits until it finishes") }
            heldBy = hold
            scheduleCommit()
            return nil
        }
        heldBy = nil
        return now
    }

    /// Snapshots, fingerprints, the changed rows.
    private func detect(_ all: [VideoRecord], scope: Scope) -> Detection {
        let records: [VideoRecord]
        switch scope {
        case .everything: records = all
        case .only(let ids): records = all.filter { ids.contains($0.id) }
        }
        let snapshots = records.map(VideoRecordDTO.init)
        let prints = CatalogChangeDetector.fingerprints(of: snapshots)
        let ids = records.map(\.id)
        var found = Detection()
        for index in CatalogChangeDetector.changed(ids, fingerprints: prints, baseline: baseline.prints) {
            let id = ids[index]
            if baseline.waiting[id]?.print == prints[index] {
                found.waiting.append((id, prints[index]))
            } else {
                found.items.append(CatalogCommit.Item(id: id, snapshot: snapshots[index], fingerprint: prints[index],
                                                      sharedBaseline: baseline.shared[id]))
            }
        }
        return found
    }

    /// The plan, or nil when there is nothing to write.
    private func prepare(_ door: CatalogWriter, _ detected: Detection, now: Input, scope: Scope) -> Prepared? {
        guard case .everything = scope else {
            return detected.items.isEmpty ? nil : Prepared(plan: CatalogCommit.Plan(door: door, items: detected.items), designationJSON: nil)
        }
        let purges = duePurges(present: Set(now.records.map(\.id)), sent: Set(detected.items.map(\.id)))
        let json = Self.json(now.designation)
        let designation: CatalogCommit.Designation = Self.sameJSON(json, storedDesignationJSON)
            ? .leave : .current(json: json, clearAuthorized: now.clearAuthorized)
        guard !detected.items.isEmpty || designation != .leave || !purges.isEmpty else { return nil }
        var replacements: [UUID: UUID] = [:]
        for id in purges { if let r = replacedBy[id] { replacements[id] = r } }
        return Prepared(plan: CatalogCommit.Plan(door: door, items: detected.items, designation: designation, purges: purges,
                                                 replacements: replacements),
                        designationJSON: json)
    }

    /// The purges the doors asked for that are due now (the store holds the
    /// row, memory does not). A request whose record came back under the
    /// same id, or that the store does not hold, is dropped. Every other
    /// absence is named once and KEPT.
    ///
    /// A purge with a replacement (P0 2026-10-22, codex #123) is due only
    /// when the replacement is sent in this commit or the store already
    /// holds it — never alone while the replacement waits (refused). If a
    /// door removed a replacement the store HOLDS, the dependency was met
    /// and the purge is a plain one again; one the store never took was
    /// already reconciled at the door (`reconcileKept`, codex #124 F2).
    private func duePurges(present: Set<UUID>, sent: Set<UUID>) -> [UUID] {
        let doomed = Set(purgeRequested.keys)
        for id in purgeRequested.keys.filter({ present.contains($0) || !baseline.holds($0) }) {
            purgeRequested[id] = nil
            replacedBy[id] = nil
        }
        let requested = Set(purgeRequested.keys)
        noteUnpurged(baseline.unpurgedAbsences(present: present, requested: requested))
        let due = baseline.purges(requested: requested, present: present).filter { id in
            guard let replacement = replacedBy[id] else { return true }
            if doomed.contains(replacement) {
                replacedBy[id] = nil
                return true
            }
            return sent.contains(replacement) || baseline.holds(replacement)
        }
        noteUnresolved(present: present)
        return due
    }

    /// Kept purges whose replacement is neither in memory nor in the store
    /// (it left memory without a door's purge): each named ONCE — the row
    /// stays, waiting (codex #124 F2: visible, never silent).
    private func noteUnresolved(present: Set<UUID>) {
        let unresolved = replacedBy.filter { !present.contains($0.value) && !baseline.holds($0.value) }
        notedUnresolved.formIntersection(unresolved.keys)
        let fresh = unresolved.keys.filter { !notedUnresolved.contains($0) }.sorted { $0.uuidString < $1.uuidString }
        notedUnresolved.formUnion(fresh)
        for id in fresh.prefix(Self.unpurgedLinesPerCommit) {
            sink("Catalog store: KEPT \(id.uuidString) — waiting for \(unresolved[id]?.uuidString ?? "?"), "
                 + "which is no longer in memory and was never stored")
        }
        if fresh.count > Self.unpurgedLinesPerCommit {
            sink("Catalog store: … and \(fresh.count - Self.unpurgedLinesPerCommit) more row(s) KEPT waiting for a replacement that is gone")
        }
    }

    private func noteUnpurged(_ ids: [UUID]) {
        for id in ids.prefix(Self.unpurgedLinesPerCommit) {
            sink("Catalog store: record \(id.uuidString) left memory without a purge — kept in the catalog")
        }
        if ids.count > Self.unpurgedLinesPerCommit {
            sink("Catalog store: … and \(ids.count - Self.unpurgedLinesPerCommit) more record(s) left memory without a purge — kept in the catalog")
        }
    }

    private func absorb(_ outcome: CatalogCommit.Outcome, _ prepared: Prepared) -> Bool {
        let door = prepared.plan.door.rawValue
        switch outcome {
        case .committed(let generation, let rows):
            knownGeneration = generation
            adoptDesignation(prepared)
            lastMarkerRefusal = nil
            let durable = apply(rows, prepared.plan)
            sink("Catalog store: OUTCOME commit generation \(generation) via \(door) — " + Self.counts(rows))
            return durable
        case .nothingWritten(let rows):
            // The designation, if sent, already matched catalog_state.
            adoptDesignation(prepared)
            return apply(rows, prepared.plan)
        case .refused(let words, _):
            blockedReason = words
            if fileStop != nil {
                // GH #359: the words already say "quit and reopen".
                sink("Catalog store: REFUSED via \(door) — \(words). Nothing was written.")
            } else {
                sink("Catalog store: REFUSED via \(door) — \(words). Nothing was written; the changes stay in memory "
                     + "until Catalog ▸ Catalog Status… ▸ Reopen SQLite Catalog.")
            }
            return false
        case .generationMismatch(let expected, let found):
            let words = "another writer committed generation \(found) (this session expected \(expected)) — reopen the catalog"
            blockedReason = words
            sink("Catalog store: REFUSED via \(door) — \(words). Nothing was written.")
            return false
        }
    }

    private func adoptDesignation(_ prepared: Prepared) {
        if case .current = prepared.plan.designation { storedDesignationJSON = prepared.designationJSON }
    }

    /// The baseline moves for the rows the store now holds; then the
    /// copies, the revisions, the hash job — all in this same turn.
    /// True = every row durable.
    private func apply(_ rows: [CatalogCommit.RowResult], _ plan: CatalogCommit.Plan) -> Bool {
        let heldBefore = heldIDs
        let report = baseline.absorb(purgeRows: rows.prefix(plan.purges.count),
                                     itemRows: rows.dropFirst(plan.purges.count), sent: plan.items)
        for line in report.lines { sink(line) }
        markerDirty.subtract(rows.filter { $0.landing.landed || $0.landing == .unchanged }.map(\.id))
        markerDirty.subtract(plan.purges)
        for id in plan.purges where !baseline.holds(id) {
            purgeRequested[id] = nil
            replacedBy[id] = nil
        }
        // A purge kept for its replacement (P0 2026-10-22, codex #123 F4)
        // stays requested WITH its relation: `duePurges` sends it again
        // only together with the replacement (or once the store holds it).
        let records = input().records
        if !report.revisions.isEmpty { adoptRevisions(report.revisions, records: records) }
        if !report.shared.isEmpty {
            let shared = baseline.propagate(report.shared, records: records, dateFixed: dateFixed)
            for line in shared.declined { sink(line) }
            if shared.touched { onCopiesUpdated() }
        }
        if heldIDs != heldBefore { onHeldChanged(heldIDs) }
        if !report.needDigest.isEmpty { onNeedDigest(report.needDigest) }
        if report.purged > 0 { sink("Catalog store: REMOVED \(report.purged) row(s) the catalog no longer holds (tombstoned, never deleted)") }
        return report.allStored
    }

    /// A purged row came back: the record carries the revision the store gave it.
    private func adoptRevisions(_ revisions: [(id: UUID, revision: Int)], records: [VideoRecord]) {
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in revisions {
            guard let record = byID[entry.id] else { continue }
            VideoScanModel.adoptStoredRemovalRevision(record, entry.revision)   // the one marker writer's file
        }
    }

    private func noteOnce(_ line: String) {
        guard lastRefusalNote != line else { return }
        lastRefusalNote = line
        sink(line)
    }

    // MARK: - Words

    static func counts(_ rows: [CatalogCommit.RowResult]) -> String {
        var tally: [String: Int] = [:]
        for row in rows { tally[word(row.landing), default: 0] += 1 }
        return ["written", "unchanged", "held", "partial", "refused", "removed"]
            .map { "\($0) \(tally[$0] ?? 0)" }.joined(separator: " · ")
    }

    private static func word(_ landing: CatalogCommit.Landing) -> String {
        switch landing {
        case .written: return "written"
        case .unchanged: return "unchanged"
        case .deferred: return "held"
        case .partial: return "partial"
        case .refused: return "refused"
        case .removed: return "removed"
        }
    }

    /// The designation as catalog_state stores it (sorted keys, ISO dates).
    nonisolated static func json(_ designation: MasterArchiveDesignation?) -> String? {
        guard let designation else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(designation)).flatMap { String(data: $0, encoding: .utf8) }
    }

    nonisolated static func designation(fromJSON json: String?) -> MasterArchiveDesignation? {
        guard let data = json?.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MasterArchiveDesignation.self, from: data)
    }

    nonisolated static func sameJSON(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case (let x?, let y?): return CatalogJSONValue.parse(x) == CatalogJSONValue.parse(y)
        default: return false
        }
    }
}
