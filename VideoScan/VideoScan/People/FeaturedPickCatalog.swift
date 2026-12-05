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
// changed what a pick resolves to — the two signals ArchivedContentIndex
// uses, and no other:
//   * the records array was replaced or appended (`invalidate()`, called
//     from `VideoScanModel.records.didSet`), or
//   * a row's path, size, removal marker or either fixity changed in place
//     (`VideoRecord.archiveFactsGeneration`; the rebuild marks every row it
//     reads `tracksArchiveFacts`, the same contract ArchivedContentIndex uses).
// A saved edit that moves none of those — a star, a note, a scan-target
// republish (`catalogMutationRevision`) — costs nothing here. While Full
// Hashes or a promote is writing fixities the generation moves per file, so
// the first lookup after such a write pays one pass.
// Every hit is re-checked against the row as it is now (path still equal,
// digest still equal, not removed): a stale entry answers "not found", never
// another video.
//
// THE FIRST BUILD is lazy, like ArchivedContentIndex (which has no
// build-ahead pattern either): the first lookup after a change pays the one
// pass wherever it is asked from — a menu body included.
//
// WHERE IT LIVES. `VideoScanModel.featuredPickCatalog`, a stored `let` on
// the model class beside `archivedContentIndex` (not an extension, rule 12;
// a regenerable cache, nothing persisted). It is freed with its model.
//
// COST. Rebuild: one O(records) pass, three dictionary inserts a row.
// Lookup: O(1). MEMORY (worst case, 100k rows): three dictionaries of
// references — id (~3 MB), path (keys share the records' strings; ~5 MB of
// buckets) and digest (~5 MB) — about 13 MB, for the model's lifetime.
//
// (For Rick: three `std::unordered_map<Key, Record*>` behind a generation
// stamp — check the stamp, rebuild if it moved, then plain finds.)

import Foundation
import VideoScanCore

@MainActor
final class FeaturedPickCatalog {

    /// The archive-facts generation the index was built against; nil ⇒ rebuild.
    private var builtFor: UInt64?
    private var byID: [UUID: VideoRecord] = [:]
    private var byPath: [String: VideoRecord] = [:]
    private var byDigest: [String: VideoRecord] = [:]
    /// Whole-catalog passes so far — the "a menu build does none" probe.
    private(set) var rebuildCount = 0

    /// The records array changed (append, replace, remove): rebuild on the
    /// next lookup. O(1). Called from `VideoScanModel.records.didSet`.
    func invalidate() { builtFor = nil }

    /// The row with this id, removed or not (the caller decides).
    func record(id: UUID, in records: [VideoRecord]) -> VideoRecord? {
        rebuildIfNeeded(records)
        return byID[id]
    }

    /// The row at this path now.
    func record(path: String, in records: [VideoRecord]) -> VideoRecord? {
        rebuildIfNeeded(records)
        guard let hit = byPath[path], hit.fullPath == path else { return nil }
        return hit
    }

    /// The first live row (catalog order) holding this whole-file SHA-256.
    func record(digest: String, in records: [VideoRecord]) -> VideoRecord? {
        rebuildIfNeeded(records)
        guard let hit = byDigest[digest], !hit.isPurged, VideoScanModel.storedFullDigest(hit) == digest else { return nil }
        return hit
    }

    private func rebuildIfNeeded(_ records: [VideoRecord]) {
        guard builtFor != VideoRecord.archiveFactsGeneration else { return }
        var ids: [UUID: VideoRecord] = [:]
        var paths: [String: VideoRecord] = [:]
        var digests: [String: VideoRecord] = [:]
        ids.reserveCapacity(records.count)
        paths.reserveCapacity(records.count)
        for rec in records {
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
        // Read after the pass: marking rows tracked moves nothing, and a stamp
        // taken now can never be older than what was read.
        builtFor = VideoRecord.archiveFactsGeneration
        rebuildCount += 1
    }
}
