// NewMediaProvenanceStore.swift — "N new media files came into the catalog —
// review their provenance when you can." (DECISIONS 2026-11-27: the notice
// fires when Fill In Full Hashes lands content the catalog has never seen;
// identity is whole-file SHA-256; it can always be skipped.)
//
// One sentence: files that come INTO the catalog — a scan merge's genuine
// strangers (not re-seen at their path, not a moved file that kept its
// record) and files added by hand — wait here until Fill In Full Hashes gives
// them a whole-file SHA-256; then Core's NewContentFinder decides which are
// content the catalog has never seen, and ONE non-modal notice offers to
// review exactly those (one row per content).
//
// Shape: a feature store behind a seam (rule 12) — the model holds ONE
// (`VideoScanModel.newMediaProvenance`); nothing extends the model. Three
// doors in: `register` (scan merge, manual add), `evaluate` (after Fill In
// Full Hashes saves its hashes), `withdrawUnproven` / `skip` / `reviewed`
// (the notice's buttons).
// It never writes the catalog: the review list writes through
// ProvenanceFieldsStore.
//
// THE INVARIANT (GH #533, Codex 2026-12-04): once a new content has been
// offered, ONLY Rick's answer closes it — Done on a review list that SHOWED
// it, or Skip. Nothing else does: not a rescan, not a rehash, not a relaunch.
// Every digest is in at most one of three sets:
//   * `unanswered` — offered, not answered. Its files are in the open notice
//     (they prove the digest) or in the waiting queue (they do not, yet). A
//     waiting file that proves an unanswered digest goes (back) into the
//     notice at the next `evaluate` — it is never settled as "a copy".
//   * `offered` — ANSWERED. Never offered again.
//   * `known` — digests a re-seen path held before a rescan, when that
//     content was not unanswered. `known` never absorbs an unanswered digest.
// A file a rescan re-saw without its hash, or that does not hold the digest
// when Review… is pressed, goes back to waiting (`withdraw`); its content
// stays unanswered. Done answers exactly the digests its sheet showed —
// whatever the notice holds by then (one withdrawn meanwhile is answered
// too; one offered meanwhile is not).
// Remembered per CONTENT, not path: a copy of content the catalog already
// holds is settled quietly. Never shown for zero.
//
// Persistence: `new-media-provenance.json` beside the catalog — the waiting
// record ids (an open notice's files among them: the notice itself is not
// written, so a relaunch shows it again at the next evaluation), the
// answered digests, the unanswered digests (key `open`, added 2026-12-04:
// absent in an older file, ignored by older code) and the digests a changed
// path held before. Bookkeeping only, never a fact shown as truth; a lost
// file means at most one notice fewer or one offered again. Written
// atomically after each change; a session without a catalog folder keeps it
// in memory. Worst case: 100k waiting ids (~4 MB) plus 100k digests in each
// of the three sets (~7 MB each).
//
// Logging: one line per change through the one sink (`note`): files queued,
// the decision (new / copies / still waiting), the notice shown, skipped,
// reviewed.
//
// (For Rick: a persistent work queue keyed by record id, drained by a pure
// set-difference when the hashes arrive — like a C++ pending-set flushed
// against an unordered_set of seen keys.)

import Combine
import Foundation
import VideoScanCore

/// The words (pure; tests read them).
enum NewMediaProvenanceWords {
    static func notice(_ count: Int) -> String {
        count == 1
            ? "1 new media file came into the catalog — review its provenance when you can."
            : "\(count.formatted()) new media files came into the catalog — review their provenance when you can."
    }
    static let reviewButton = "Review…"
    static let skipButton = "Skip"
    static let reviewHelp = "Enter the digitization date, the tape and the source of each new file. Every field is optional."
    static let skipHelp = "Nothing is required. These files are not offered again; their provenance can be entered any time from the Inspector."
    static let reviewTitle = "Review provenance"
    static func reviewSubtitle(_ count: Int) -> String {
        "\(count.formatted()) new media file\(count == 1 ? "" : "s"). Every field is optional — Skip leaves a file as it is."
    }
    static let doneButton = "Done"
    static let manualAddWaits = "Its provenance (digitized, tape, source) is asked once Content Analysis ▸ Full Hashes gives it a full SHA-256."
}

@MainActor
final class NewMediaProvenanceStore: ObservableObject {

    /// The one notice: the new contents it offers (first-seen order).
    struct Notice: Equatable, Identifiable {
        let id: UUID
        var contents: [NewContentFinder.NewContent]
        var count: Int { contents.count }
        var text: String { NewMediaProvenanceWords.notice(count) }
    }

    nonisolated static let fileName = "new-media-provenance.json"

    @Published private(set) var notice: Notice?
    /// Record ids waiting for a whole-file digest.
    private(set) var pending: Set<UUID> = []
    /// Digests Rick ANSWERED (review list closed over them, or skipped) —
    /// never offered again. An open notice's digests are not here.
    private(set) var offered: Set<String> = []
    /// Digests a re-seen path held before its file changed: content the
    /// catalog has seen, never "new" (bounded by the catalog's contents).
    /// Never an unanswered digest.
    private(set) var known: Set<String> = []
    /// Digests offered and NOT answered: in the open notice now, or with
    /// their files waiting (withdrawn by a rescan, or since a relaunch).
    /// Only `skip` and `reviewed` take a digest out.
    private(set) var unanswered: Set<String> = []
    /// The one log sink.
    var note: (String) -> Void = { _ in }
    private var fileURL: URL?

    private struct Persisted: Codable {
        var version = 1
        var pending: [UUID]
        var offered: [String]
        /// Added 2026-11-27 (round 2); absent in an older file.
        var known: [String]?
        /// Added 2026-12-04: the unanswered digests; absent in an older file.
        var open: [String]?
    }

    // MARK: Attach

    /// Keep the queue beside the catalog in `folder`. Reads what a previous
    /// session left (an unreadable file is said once and replaced).
    func attach(folder: URL) {
        let url = folder.appendingPathComponent(Self.fileName)
        fileURL = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let stored = try JSONDecoder().decode(Persisted.self, from: Data(contentsOf: url))
            pending.formUnion(stored.pending)
            offered.formUnion(stored.offered)
            unanswered.formUnion(Set(stored.open ?? []).subtracting(offered))
            known.formUnion(Set(stored.known ?? []).subtracting(unanswered))
        } catch {
            note("New media: \(Self.fileName) could not be read (\(error)) — starting an empty queue; at most a notice is lost")
        }
    }

    // MARK: Doors in

    /// Files that came into the catalog (`why`: "scan of <volume>", "manual add").
    func register(_ ids: [UUID], why: String) {
        let fresh = ids.filter { !pending.contains($0) }
        guard !fresh.isEmpty else { return }
        pending.formUnion(fresh)
        persist()
        noteQueued(fresh.count, why: why)
    }

    /// A scan merge's arrivals: the ids wait; the digests their re-seen paths
    /// held before are KNOWN content, so the same bytes under a moved stamp
    /// settle quietly while genuinely new bytes are offered (Codex round 2).
    ///
    /// An OPEN notice is checked first (GH #533): a file it offers that
    /// arrives here again was re-seen WITHOUT its whole-file hash — its bytes
    /// may be other bytes now — so it leaves the notice and waits like any
    /// arrival (`withdraw`). The notice never keeps a digest its file no
    /// longer proves.
    func register(_ arrivals: NewContentFinder.Strangers, why: String) {
        let waitingBefore = pending.count
        let left = withdraw(Set(arrivals.ids)) { "re-seen without \($0 == 1 ? "its" : "their") hash (\(why))" }
        // An unanswered digest — open now, withdrawn, or open before a
        // relaunch — is never "known content" (the invariant).
        let unseen = arrivals.priorDigests.subtracting(known).subtracting(unanswered)
        known.formUnion(unseen)
        let fresh = arrivals.ids.filter { !pending.contains($0) }
        pending.formUnion(fresh)
        if !unseen.isEmpty || !left.isEmpty || pending.count != waitingBefore { persist() }
        if !fresh.isEmpty { noteQueued(fresh.count, why: why) }
    }

    private func noteQueued(_ count: Int, why: String) {
        note("New media: \(count.formatted()) file(s) came into the catalog (\(why)) — "
             + "their provenance is offered once Fill In Full Hashes gives them a full SHA-256")
    }

    /// Review… was pressed. MUTATES: every file of the open notice that
    /// does not hold its digest at this moment (`holds(recordID, digest)`,
    /// the caller's read of the catalog — its hash is another one now, or
    /// not known) goes back to waiting, by the same `withdraw` as a rescan.
    /// Returns what is left — the contents a row can be shown for; the
    /// banner's count and the rows of the sheet are that same list. Nothing
    /// is closed over a content no row was shown for (GH #533 review).
    func withdrawUnproven(holds: (UUID, String) -> Bool) -> [NewContentFinder.NewContent] {
        guard let shown = notice else { return [] }
        var unproven: [UUID] = []
        for content in shown.contents {
            unproven += content.recordIDs.filter { !holds($0, content.digest) }
        }
        if !unproven.isEmpty {
            withdraw(Set(unproven)) { _ in "not holding the offered hash when Review was pressed" }
            persist()
        }
        return notice?.contents ?? []
    }

    /// THE withdrawal: take the files in `ids` out of the open notice and
    /// put them back in the waiting queue. A content left with no file
    /// leaves the notice but stays `unanswered`, so Full Hashes offers it
    /// again when a file proves the same bytes, and offers other bytes under
    /// their own digest. Returns the digests that left the notice. `why` is given the number of files withdrawn. Does NOT
    /// persist: the caller does, once, after its own changes.
    /// O(the notice's files).
    @discardableResult
    private func withdraw(_ ids: Set<UUID>, because why: (Int) -> String) -> Set<String> {
        guard var shown = notice, !ids.isEmpty else { return [] }
        var withdrawn = Set<String>()
        var files: [UUID] = []
        for i in shown.contents.indices {
            let kept = shown.contents[i].recordIDs.filter { !ids.contains($0) }
            files += shown.contents[i].recordIDs.filter { ids.contains($0) }
            shown.contents[i].recordIDs = kept
            if kept.isEmpty { withdrawn.insert(shown.contents[i].digest) }
        }
        guard !files.isEmpty else { return [] }
        shown.contents.removeAll { $0.recordIDs.isEmpty }
        pending.formUnion(files)
        notice = shown.contents.isEmpty ? nil : shown
        note("New media: \(files.count.formatted()) file(s) of the open notice \(why(files.count)) — waiting for a full hash again; "
             + "\(withdrawn.count.formatted()) content(s) left the notice, \(shown.count.formatted()) still offered")
        return withdrawn
    }

    /// A rescan replaced re-seen records with fresh instances (old id → new
    /// id): a waiting file keeps waiting under its new id.
    /// The open notice follows too, so Review still finds each file (Codex round 2).
    func followReplacements(_ replacedBy: [UUID: UUID]) {
        guard !replacedBy.isEmpty else { return }
        var followed = false
        if var shown = notice {
            var touched = false
            for i in shown.contents.indices {
                let ids = shown.contents[i].recordIDs.map { replacedBy[$0] ?? $0 }
                if ids != shown.contents[i].recordIDs { shown.contents[i].recordIDs = ids; touched = true }
            }
            if touched { notice = shown }
            followed = touched
        }
        let moved = replacedBy.filter { pending.contains($0.key) }
        for (old, new) in moved {
            pending.remove(old)
            pending.insert(new)
        }
        if followed || !moved.isEmpty { persist() }
    }

    /// Decide every waiting file that has a digest now; offer the new contents.
    /// A waiting file that proves an UNANSWERED content goes into the notice
    /// first (the invariant: only an answer closes an offered content).
    /// O(records) only when something is waiting.
    @discardableResult
    func evaluate(records: [VideoRecord]) -> NewContentFinder.Outcome {
        guard !pending.isEmpty else { return NewContentFinder.Outcome() }
        let back = offerUnanswered(records)
        let out = NewContentFinder.evaluate(records: records, pending: pending, offered: known.isEmpty ? offered : offered.union(known))
        guard !out.settled.isEmpty || back > 0 else { return out }
        pending.subtract(out.settled)
        if !out.newContents.isEmpty {
            var shown = notice ?? Notice(id: UUID(), contents: [])
            shown.contents.append(contentsOf: out.newContents)
            notice = shown
            unanswered.formUnion(out.newContents.map(\.digest))
        }
        persist()
        note("New media: \(out.newContents.count.formatted()) new content(s), \(out.copiesOfKnown.formatted()) cop(ies) of content "
             + "already in the catalog, \(out.dropped.formatted()) gone or removed, \(out.waiting.count.formatted()) still waiting for a full hash"
             + (back > 0 ? ", \(back.formatted()) file(s) of content offered before and not answered" : ""))
        if !out.newContents.isEmpty || back > 0, let shown = notice { note("New media: notice shown — \(shown.text)") }
        return out
    }

    /// Waiting, live files that prove an unanswered digest go into the
    /// notice — joining their content's entry, or opening it again — and
    /// leave the queue. Returns how many. O(records).
    private func offerUnanswered(_ records: [VideoRecord]) -> Int {
        guard !unanswered.isEmpty else { return 0 }
        var shown = notice ?? Notice(id: UUID(), contents: [])
        var at: [String: Int] = [:]
        for (i, content) in shown.contents.enumerated() { at[content.digest] = i }
        var back = 0
        for rec in records where pending.contains(rec.id) && rec.removal == nil {
            guard let digest = CatalogCommit.digest(of: rec), unanswered.contains(digest) else { continue }
            pending.remove(rec.id)
            if let i = at[digest] {
                if !shown.contents[i].recordIDs.contains(rec.id) { shown.contents[i].recordIDs.append(rec.id) }
            } else {
                at[digest] = shown.contents.count
                shown.contents.append(.init(digest: digest, recordIDs: [rec.id]))
            }
            back += 1
        }
        if back > 0 { notice = shown }
        return back
    }

    /// The notice's Skip — an ANSWER for everything it offers: nothing is
    /// required; these contents are not offered again.
    func skip() {
        guard let shown = notice else { return }
        answer(Set(shown.contents.map(\.digest)))
        note("New media: skipped — \(shown.count.formatted()) content(s) not offered again; their provenance can be entered from the Inspector")
    }

    /// The review list closed — an ANSWER for exactly the digests it SHOWED
    /// (`digests`), whatever the notice holds by now: a shown content whose
    /// file a rescan withdrew while the sheet was open is answered too, and
    /// a content offered meanwhile stays open (Codex 2026-12-04).
    func reviewed(_ digests: Set<String>, saved: Int) {
        guard !digests.isEmpty else { return }
        answer(digests)
        note("New media: reviewed — provenance saved for \(saved.formatted()) of \(digests.count.formatted()) content(s); the rest stay unknown"
             + (notice.map { "; \($0.count.formatted()) content(s) offered since are still open" } ?? ""))
    }

    /// THE answer: these digests are decided — out of `unanswered` and the
    /// notice, into `offered`. A file of one still waiting settles as a copy
    /// of known content at the next evaluation.
    private func answer(_ digests: Set<String>) {
        offered.formUnion(digests)
        unanswered.subtract(digests)
        if var shown = notice {
            shown.contents.removeAll { digests.contains($0.digest) }
            notice = shown.contents.isEmpty ? nil : shown
        }
        persist()
    }

    // MARK: Persistence

    private func persist() {
        guard let fileURL else { return }
        // An open notice's files are written as waiting: with `open` (their
        // digests) a relaunch shows them again at the next evaluation.
        let waiting = pending.union(notice?.contents.flatMap(\.recordIDs) ?? [])
        let stored = Persisted(pending: waiting.sorted { $0.uuidString < $1.uuidString }, offered: offered.sorted(),
                               known: known.isEmpty ? nil : known.sorted(), open: unanswered.isEmpty ? nil : unanswered.sorted())
        do {
            try JSONEncoder().encode(stored).write(to: fileURL, options: .atomic)
        } catch {
            note("New media: \(Self.fileName) could not be written (\(error)) — the queue stays in memory this session")
        }
    }
}
