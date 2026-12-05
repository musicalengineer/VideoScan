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
// Full Hashes saves its hashes), `reviewable` / `skip` / `reviewed` (the
// notice's buttons).
// It never writes the catalog: the review list writes through
// ProvenanceFieldsStore.
//
// Remembered per CONTENT, not path: a digest offered once (reviewed or
// skipped) is never offered again, and a copy of content the catalog already
// holds is settled quietly. Never shown for zero. An open notice offers a
// digest only while a file of it still proves it: a file a rescan re-saw
// without its hash, or that does not hold the digest when Review… is
// pressed, goes back to waiting (GH #533, `withdraw`).
//
// Persistence: `new-media-provenance.json` beside the catalog — the waiting
// record ids, the offered digests and the digests a changed path held before
// (bookkeeping only, never a fact shown as
// truth; a lost file means at most one notice fewer or one offered again).
// Written atomically after each change; a session without a catalog folder
// keeps it in memory. Worst case: 100k waiting ids (~4 MB) plus 100k offered
// and 100k known digests (~7 MB each).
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
    /// Digests ever offered (reviewed or skipped) — never offered again.
    private(set) var offered: Set<String> = []
    /// Digests a re-seen path held before its file changed: content the
    /// catalog has seen, never "new" (bounded by the catalog's contents).
    private(set) var known: Set<String> = []
    /// The one log sink.
    var note: (String) -> Void = { _ in }
    private var fileURL: URL?

    private struct Persisted: Codable {
        var version = 1
        var pending: [UUID]
        var offered: [String]
        /// Added 2026-11-27 (round 2); absent in an older file.
        var known: [String]?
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
            known.formUnion(stored.known ?? [])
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
        note("New media: \(fresh.count.formatted()) file(s) came into the catalog (\(why)) — "
             + "their provenance is offered once Fill In Full Hashes gives them a full SHA-256")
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
        let withdrawn = withdraw(Set(arrivals.ids), because: "re-seen without \(arrivals.ids.count == 1 ? "its" : "their") hash (\(why))")
        // A digest just withdrawn was never reviewed or skipped: it must not
        // come back as "known content" through this same scan's prior digests.
        let unseen = arrivals.priorDigests.subtracting(known).subtracting(withdrawn)
        if !unseen.isEmpty {
            known.formUnion(unseen)
            persist()
        }
        register(arrivals.ids, why: why)
    }

    /// Review… was pressed: the open notice's contents a row can be shown
    /// for NOW — each with only the files that hold its digest at this
    /// moment (`holds(recordID, digest)`, the caller's read of the catalog).
    /// A file that does not (its hash is another one now, or not known) goes
    /// back to waiting, by the same `withdraw` as a rescan: nothing is closed
    /// over a content no row was shown for (GH #533 review). The banner's
    /// count and the rows of the sheet are the same list.
    func reviewable(holds: (UUID, String) -> Bool) -> [NewContentFinder.NewContent] {
        guard let shown = notice else { return [] }
        var unproven: [UUID] = []
        for content in shown.contents {
            unproven += content.recordIDs.filter { !holds($0, content.digest) }
        }
        if !unproven.isEmpty {
            withdraw(Set(unproven), because: "not holding the offered hash when Review was pressed")
            pending.formUnion(unproven)
            persist()
        }
        return notice?.contents ?? []
    }

    /// THE withdrawal: take the files in `ids` out of the open notice. A
    /// content left with no file leaves the notice and EVERY memory of
    /// having been decided — `offered` and `known` — so Full Hashes offers it
    /// again if a file proves the same bytes, and offers other bytes under
    /// their own digest. Returns those digests. The caller queues the files.
    /// O(the notice's files).
    @discardableResult
    private func withdraw(_ ids: Set<UUID>, because why: String) -> Set<String> {
        guard var shown = notice, !ids.isEmpty else { return [] }
        var withdrawn = Set<String>()
        var files = 0
        for i in shown.contents.indices {
            let kept = shown.contents[i].recordIDs.filter { !ids.contains($0) }
            files += shown.contents[i].recordIDs.count - kept.count
            shown.contents[i].recordIDs = kept
            if kept.isEmpty { withdrawn.insert(shown.contents[i].digest) }
        }
        guard files > 0 else { return [] }
        shown.contents.removeAll { $0.recordIDs.isEmpty }
        offered.subtract(withdrawn)
        known.subtract(withdrawn)
        notice = shown.contents.isEmpty ? nil : shown
        persist()
        note("New media: \(files.formatted()) file(s) of the open notice \(why) — waiting for a full hash again; "
             + "\(withdrawn.count.formatted()) content(s) left the notice, \(shown.count.formatted()) still offered")
        return withdrawn
    }

    /// A rescan replaced re-seen records with fresh instances (old id → new
    /// id): a waiting file keeps waiting under its new id.
    /// The open notice follows too, so Review still finds each file (Codex round 2).
    func followReplacements(_ replacedBy: [UUID: UUID]) {
        guard !replacedBy.isEmpty else { return }
        if var shown = notice {
            var touched = false
            for i in shown.contents.indices {
                let ids = shown.contents[i].recordIDs.map { replacedBy[$0] ?? $0 }
                if ids != shown.contents[i].recordIDs { shown.contents[i].recordIDs = ids; touched = true }
            }
            if touched { notice = shown }
        }
        let moved = replacedBy.filter { pending.contains($0.key) }
        guard !moved.isEmpty else { return }
        for (old, new) in moved {
            pending.remove(old)
            pending.insert(new)
        }
        persist()
    }

    /// Decide every waiting file that has a digest now; offer the new contents.
    /// O(records) only when something is waiting.
    @discardableResult
    func evaluate(records: [VideoRecord]) -> NewContentFinder.Outcome {
        guard !pending.isEmpty else { return NewContentFinder.Outcome() }
        let out = NewContentFinder.evaluate(records: records, pending: pending, offered: known.isEmpty ? offered : offered.union(known))
        guard !out.settled.isEmpty else { return out }
        pending.subtract(out.settled)
        offered.formUnion(out.newContents.map(\.digest))
        persist()
        note("New media: \(out.newContents.count.formatted()) new content(s), \(out.copiesOfKnown.formatted()) cop(ies) of content "
             + "already in the catalog, \(out.dropped.formatted()) gone or removed, \(out.waiting.count.formatted()) still waiting for a full hash")
        guard !out.newContents.isEmpty else { return out }
        var shown = notice ?? Notice(id: UUID(), contents: [])
        shown.contents.append(contentsOf: out.newContents)
        notice = shown
        note("New media: notice shown — \(shown.text)")
        return out
    }

    /// The notice's Skip: nothing is required; the contents stay offered.
    func skip() {
        guard let shown = notice else { return }
        notice = nil
        note("New media: skipped — \(shown.count.formatted()) content(s) not offered again; their provenance can be entered from the Inspector")
    }

    /// The review list closed.
    func reviewed(saved: Int) {
        guard let shown = notice else { return }
        notice = nil
        note("New media: reviewed — provenance saved for \(saved.formatted()) of \(shown.count.formatted()) content(s); the rest stay unknown")
    }

    // MARK: Persistence

    private func persist() {
        guard let fileURL else { return }
        let stored = Persisted(pending: pending.sorted { $0.uuidString < $1.uuidString }, offered: offered.sorted(),
                               known: known.isEmpty ? nil : known.sorted())
        do {
            try JSONEncoder().encode(stored).write(to: fileURL, options: .atomic)
        } catch {
            note("New media: \(Self.fileName) could not be written (\(error)) — the queue stays in memory this session")
        }
    }
}
