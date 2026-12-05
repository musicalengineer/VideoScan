// FeaturedPickCatalog.swift
// The three lookups a hand-picked People-tab video is found by — record id,
// path, whole-file SHA-256 — as ONE lazily rebuilt index, so resolving a pick
// never walks the catalog (GH #371 review, 2026-12-04; hard rule 5).
//
// WHY. `FeaturedVideos.resolveOne` is asked from the Show in People tab menu
// (once per pick, per person and family, each time a right-click menu is
// built) and from the People page. The model's own id and path indexes
// answer a HIT in O(1) but fall back to a linear scan on every MISS (their
// defence against a stale map), and there was no digest index at all — so a
// pick whose file left the catalog cost three whole-catalog passes each time
// it was asked. Here a miss is a dictionary miss.
//
// WHEN IT REBUILDS. Lazily, on the first lookup after the catalog can have
// changed what a pick resolves to:
//   * the records array changed (`VideoScanModel.catalogMutationRevision`,
//     bumped by `records.didSet` — a same-count swap included), or
//   * a row's path, size, removal marker or either fixity changed in place
//     (`VideoRecord.archiveFactsGeneration`; the rebuild marks every row it
//     reads `tracksArchiveFacts`, the same contract ArchivedContentIndex uses).
// A menu opened on an unchanged catalog does no pass at all. Every hit is
// re-checked against the row as it is now (path still equal, digest still
// equal, not removed): a stale entry answers "not found", never another video.
//
// WHERE IT LIVES. One instance for the app's one catalog, held here (a
// regenerable cache, nothing persisted, nothing the model has to own): the
// slot remembers its model weakly and is replaced when another model asks
// (tests). Nothing extends VideoScanModel (rule 12).
//
// COST. Rebuild: one O(records) pass, three dictionary inserts a row.
// Lookup: O(1). MEMORY (worst case, 100k rows): three dictionaries of
// references — id (~3 MB), path (keys share the records' strings; ~5 MB of
// buckets) and digest (~5 MB) — about 13 MB, freed with the model.
//
// (For Rick: three `std::unordered_map<Key, Record*>` behind a generation
// stamp — check the stamp, rebuild if it moved, then plain finds.)

import Foundation
import VideoScanCore

@MainActor
final class FeaturedPickCatalog {

    /// What the index was built against. Any difference ⇒ rebuild.
    private struct Stamp: Equatable {
        let records: UInt64
        let facts: UInt64
    }

    private weak var model: VideoScanModel?
    private var builtFor: Stamp?
    private var byID: [UUID: VideoRecord] = [:]
    private var byPath: [String: VideoRecord] = [:]
    private var byDigest: [String: VideoRecord] = [:]
    /// Whole-catalog passes so far — the "a menu build does none" probe.
    private(set) var rebuildCount = 0

    private static var slot: FeaturedPickCatalog?

    /// The index for `model` (the app has one model; a different one
    /// replaces the slot).
    static func of(_ model: VideoScanModel) -> FeaturedPickCatalog {
        if let slot, slot.model === model { return slot }
        let fresh = FeaturedPickCatalog(model: model)
        slot = fresh
        return fresh
    }

    private init(model: VideoScanModel) {
        self.model = model
    }

    /// The row with this id, removed or not (the caller decides).
    func record(id: UUID) -> VideoRecord? {
        rebuildIfNeeded()
        return byID[id]
    }

    /// The row at this path now.
    func record(path: String) -> VideoRecord? {
        rebuildIfNeeded()
        guard let hit = byPath[path], hit.fullPath == path else { return nil }
        return hit
    }

    /// The first live row (catalog order) holding this whole-file SHA-256.
    func record(digest: String) -> VideoRecord? {
        rebuildIfNeeded()
        guard let hit = byDigest[digest], !hit.isPurged, VideoScanModel.storedFullDigest(hit) == digest else { return nil }
        return hit
    }

    private func rebuildIfNeeded() {
        guard let model else { return }
        let stamp = Stamp(records: model.catalogMutationRevision, facts: VideoRecord.archiveFactsGeneration)
        guard builtFor != stamp else { return }
        var ids: [UUID: VideoRecord] = [:]
        var paths: [String: VideoRecord] = [:]
        var digests: [String: VideoRecord] = [:]
        ids.reserveCapacity(model.records.count)
        paths.reserveCapacity(model.records.count)
        for rec in model.records {
            // Every row an answer reads is tracked, so its in-place path /
            // removal / fixity writes move the generation this is stamped with.
            rec.tracksArchiveFacts = true
            ids[rec.id] = rec
            // A removed row and its fresh replacement can share a path: the live one answers.
            if paths[rec.fullPath].map({ $0.isPurged && !rec.isPurged }) ?? true { paths[rec.fullPath] = rec }
            if !rec.isPurged, let digest = VideoScanModel.storedFullDigest(rec), digests[digest] == nil { digests[digest] = rec }
        }
        byID = ids
        byPath = paths
        byDigest = digests
        // Read again: marking rows tracked moves nothing, but a stamp taken
        // after the pass can never be older than what was read.
        builtFor = Stamp(records: model.catalogMutationRevision, facts: VideoRecord.archiveFactsGeneration)
        rebuildCount += 1
    }
}
