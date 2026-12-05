//
//  FeaturedVideos.swift
//  VideoScan
//
//  HAND-PICKED PEOPLE-TAB VIDEOS (Rick 2026-10-04, GH #272): "this is the
//  introductory People tab which will have a few videos per person, maybe
//  10, that are definitely that person." The automatic tag tiers put Donna
//  in a 1947 film, so the People tab leads with videos a person PICKED:
//  right-click a video (Catalog, Archive, or the People panel) ▸ Show in
//  People tab ▸ Donna.
//
//  STORAGE: the person's profile.json (`POIProfile.featuredVideos`) — the
//  People tab is the source of truth for the inner circle. Each pick keeps
//  the record id, its path + size, its filename and its whole-file SHA-256,
//  so it is found again after a rename or a move (id, then the SHA-256, then
//  path + size — `resolveOne`); a promoted pick shows its
//  PROVEN archive copy. The sampled `v1:` content hash is kept for the
//  record but never used to find a pick: it can match a different video
//  (GH #327, Rick 2026-10-23) — a pick with no other identity is reported
//  not found, never bound to a guess. Every write reloads
//  the profile from disk first, so a pick never overwrites an edit made
//  elsewhere, and posts `FeaturedVideos.changed` so the People panel
//  refreshes.
//

import SwiftUI
import VideoScanCore

/// One hand-picked video on a person's People-tab page.
struct FeaturedVideo: Codable, Equatable, Hashable, Sendable {
    var recordID: UUID
    var path: String
    var filename: String
    /// The SAMPLED `v1:` signature at pick time. Kept in the profile for
    /// the record; never used to find the pick again (GH #327).
    var contentHash: String?
    var addedAt: Date
    /// The whole-file SHA-256 at pick time (GH #327, Rick 2026-10-23) —
    /// the only content identity a pick is re-found by. nil for picks made
    /// before it was stored, or of a file with no full hash yet.
    var fullDigest: String? = nil
    /// The file's size at pick time — with the path, the identity a moved
    /// row is re-found by. nil for older picks.
    var sizeBytes: Int64? = nil
}

enum FeaturedVideos {

    /// Decode a stored pick list ROW BY ROW (codex 2026-10-04 P1): a row this
    /// build can't read — or a value that isn't a list at all — is kept
    /// verbatim in `quarantined` and written back, never dropped, so one bad
    /// row can't make the next save erase every pick.
    static func decodeRows(_ raw: JSONValue?) -> (readable: [FeaturedVideo], quarantined: [JSONValue]) {
        guard let raw else { return ([], []) }
        guard case .array(let rows) = raw else { return ([], [raw]) }
        var readable: [FeaturedVideo] = []
        var quarantined: [JSONValue] = []
        for row in rows {
            if let data = try? JSONEncoder().encode(row),
               let pick = try? JSONDecoder().decode(FeaturedVideo.self, from: data) {
                readable.append(pick)
            } else {
                quarantined.append(row)
            }
        }
        return (readable, quarantined)
    }

    /// Posted after a pick is added or removed (object: the profile uuid).
    static let changed = Notification.Name("VideoScan.featuredVideosChanged")

    /// The pick's size agrees with the row's (or the pick predates sizes).
    static func sameSize(_ pick: FeaturedVideo, _ rec: VideoRecord) -> Bool {
        pick.sizeBytes.map { $0 == rec.sizeBytes } ?? true
    }

    /// The pick's own whole-file SHA-256, when it carries one.
    static func digest(of pick: FeaturedVideo) -> String? {
        pick.fullDigest.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The row a record is SHOWN as on a page: its proven archive copy when
    /// it has one, else itself (`resolveOne`'s last step). O(1).
    /// A promote link is not followed when both rows have a stored digest
    /// and they differ: a working source re-hashed as other bytes is no
    /// longer the video its archive copy holds (Codex 2026-12-04, P1-1).
    @MainActor
    static func shownRow(of rec: VideoRecord, in model: VideoScanModel) -> VideoRecord {
        guard !model.isArchiveCopy(rec), let copy = model.provenArchivedCopy(of: rec) else { return rec }
        if let mine = VideoScanModel.storedFullDigest(rec), let theirs = VideoScanModel.storedFullDigest(copy), mine != theirs { return rec }
        return copy
    }

    /// What a pick list CHECKS, as two sets (the rules, GH #371 round 3):
    ///   * the whole-file SHA-256 of every pick that carries one — a row is
    ///     that pick's video exactly when it STORES that digest;
    ///   * the ONE row of every pick that carries none (`ownRow`) — that row
    ///     and no other; it lends its digest to no twin.
    @MainActor
    private struct Checked {
        var digests: Set<String> = []
        var rows: Set<ObjectIdentifier> = []

        func holds(_ rec: VideoRecord) -> Bool {
            if rows.contains(ObjectIdentifier(rec)) { return true }
            return VideoScanModel.storedFullDigest(rec).map(digests.contains) ?? false
        }
    }

    @MainActor
    private static func checked(by picks: [FeaturedVideo], in model: VideoScanModel) -> Checked {
        var out = Checked()
        for pick in picks {
            if let content = digest(of: pick) {
                out.digests.insert(content)
            } else if let row = ownRow(of: pick, content: nil, in: model) {
                out.rows.insert(ObjectIdentifier(row))
            }
        }
        return out
    }

    /// Is each of `recs` picked? THE rule of the Show in People tab toggle
    /// (GH #371) — its checkmark, its add and its removal all ask it, so
    /// they cannot disagree: the row STORES a pick's whole-file SHA-256, or
    /// it is the one row a pick without a digest resolves to. An unproven
    /// row is never a digest pick's video, by id or by path.
    /// Each pick is looked up ONCE for all of `recs`, through the model's
    /// FeaturedPickCatalog: O(picks + recs) dictionary lookups, no pass over
    /// the catalog (rule 5 — this is asked while a menu is built).
    /// (For Rick: ObjectIdentifier ≈ the object's address used as a set key.)
    @MainActor
    static func featured(_ recs: [VideoRecord], in picks: [FeaturedVideo], model: VideoScanModel) -> [Bool] {
        let page = checked(by: picks, in: model)
        return recs.map { page.holds($0) }
    }

    /// Add or remove `recs` in a pick list; returns how many picks changed.
    /// A record already checked (`featured`) is not added again, and a row
    /// with a removal marker is never picked. Removal is
    /// `removePicks(resolvingTo:)` on exactly these records — no path, no
    /// promote link, no stand-in (GH #371).
    @MainActor
    static func apply(_ recs: [VideoRecord], on: Bool, to picks: inout [FeaturedVideo], in model: VideoScanModel) -> Int {
        guard on else { return removePicks(resolvingTo: recs, from: &picks, in: model) }
        var page = checked(by: picks, in: model)
        var count = 0
        for rec in recs where !rec.isPurged && !page.holds(rec) {
            let mine = VideoScanModel.storedFullDigest(rec)
            if let mine { page.digests.insert(mine) } else { page.rows.insert(ObjectIdentifier(rec)) }
            picks.append(FeaturedVideo(
                recordID: rec.id, path: rec.fullPath, filename: rec.filename,
                contentHash: rec.contentHash.isEmpty ? nil : rec.contentHash, addedAt: Date(),
                fullDigest: mine, sizeBytes: rec.sizeBytes))
            count += 1
        }
        return count
    }

    /// The same for a FAMILY's page (FamilyGroup.swift).
    @MainActor @discardableResult
    static func set(_ recs: [VideoRecord], on: Bool, forFamily familyUUID: UUID, in model: VideoScanModel) -> Bool {
        guard var family = FamilyGroupStore.load(familyUUID) else {
            appLog.write("People tab: could not find that family — nothing changed")
            return false
        }
        let count = apply(recs, on: on, to: &family.featuredVideos, in: model)
        guard count > 0 else { return true }
        do {
            try FamilyGroupStore.save(family)
        } catch {
            appLog.write("People tab: could not save \(family.name)'s page — \(error.localizedDescription)")
            return false
        }
        appLog.write("People tab: \(on ? "added" : "removed") \(count) video(s) "
            + "\(on ? "to" : "from") \(family.name)'s page (\(family.featuredVideos.count) now)")
        NotificationCenter.default.post(name: Self.changed, object: familyUUID)
        return true
    }

    /// Add (`on`) or remove the records from the person's page. Reloads
    /// the profile from disk, mutates, saves; false (and a log line) when
    /// the profile is gone or the save failed. `model` is the catalog the
    /// picks are resolved against (`featured`).
    @MainActor @discardableResult
    static func set(_ recs: [VideoRecord], on: Bool, for profileUUID: UUID, in model: VideoScanModel) -> Bool {
        guard var profile = POIProfile.listAll().first(where: { $0.uuid == profileUUID }) else {
            appLog.write("People tab: could not find that person's profile — nothing changed")
            return false
        }
        let count = apply(recs, on: on, to: &profile.featuredVideos, in: model)
        guard count > 0 else { return true }
        do {
            try profile.save(writingFeaturedVideos: true)
        } catch {
            appLog.write("People tab: could not save \(PersonLogName.of(profile: profile))'s page — \(error.localizedDescription)")
            return false
        }
        appLog.write("People tab: \(on ? "added" : "removed") \(count) video(s) "
            + "\(on ? "to" : "from") \(PersonLogName.of(profile: profile))'s page (\(profile.featuredVideos.count) now)")
        NotificationCenter.default.post(name: Self.changed, object: profileUUID)
        return true
    }

    /// Remove the picks of the videos `recs` ARE — the strictest use
    /// (Codex 2026-12-04). A pick goes when, and only when,
    ///   * it carries a digest AND one of `recs` STORES that digest, or
    ///   * it carries none AND its one row (`ownRow`: id, else path + size)
    ///     is one of `recs`.
    /// Nothing else: not the row a pick is shown as, not a path, not a
    /// promote link. A pick of digest A is never removed by acting on bytes
    /// B, whatever id, path or archive link the two share. Returns how many
    /// were removed.
    @MainActor @discardableResult
    static func removePicks(resolvingTo recs: [VideoRecord], from picks: inout [FeaturedVideo],
                            in model: VideoScanModel) -> Int {
        let before = picks.count
        let rows = Set(recs.map { ObjectIdentifier($0) })
        let digests = Set(recs.compactMap { VideoScanModel.storedFullDigest($0) })
        picks.removeAll { pick in
            if let content = digest(of: pick) { return digests.contains(content) }
            return ownRow(of: pick, content: nil, in: model).map { rows.contains(ObjectIdentifier($0)) } ?? false
        }
        return before - picks.count
    }

    /// The People page's removal: `removePicks(resolvingTo:)` on the saved
    /// profile, then save, log and notify, like `set(_:on:for:)`.
    @MainActor @discardableResult
    static func remove(resolvingTo recs: [VideoRecord], for profileUUID: UUID, in model: VideoScanModel) -> Bool {
        guard var profile = POIProfile.listAll().first(where: { $0.uuid == profileUUID }) else {
            appLog.write("People tab: could not find that person's profile — nothing changed")
            return false
        }
        let count = removePicks(resolvingTo: recs, from: &profile.featuredVideos, in: model)
        guard count > 0 else { return true }
        do {
            try profile.save(writingFeaturedVideos: true)
        } catch {
            appLog.write("People tab: could not save \(PersonLogName.of(profile: profile))'s page — \(error.localizedDescription)")
            return false
        }
        appLog.write("People tab: removed \(count) video(s) from \(PersonLogName.of(profile: profile))'s page (\(profile.featuredVideos.count) now)")
        NotificationCenter.default.post(name: Self.changed, object: profileUUID)
        return true
    }

    /// The records behind a person's picks, in pick order. A pick whose
    /// video has a Master Archive copy shows the archive copy. Picks that
    /// can no longer be found are skipped (and counted).
    @MainActor
    static func resolve(_ profile: POIProfile, in model: VideoScanModel) -> (videos: [VideoRecord], missing: Int) {
        resolve(profile.featuredVideos, in: model)
    }

    @MainActor
    static func resolve(_ picks: [FeaturedVideo], in model: VideoScanModel) -> (videos: [VideoRecord], missing: Int) {
        var out: [VideoRecord] = []
        var seen: Set<UUID> = []
        var missing = 0
        for pick in picks {
            guard let found = resolveOne(pick, in: model) else { missing += 1; continue }
            if seen.insert(found.id).inserted { out.append(found) }
        }
        return (out, missing)
    }

    /// The record ONE pick SHOWS on a page, or nil when no row is its video
    /// right now: the pick's own row (`ownRow`), with that row's proven
    /// archive copy standing in (GH #327) — for a pick that carries a digest,
    /// only a copy that stores that digest. nil is not "deleted": the pick
    /// stays in profile.json untouched (nothing prunes it; the page counts it
    /// under "can't be found in the catalog right now") and shows again when
    /// a row proves its bytes. Dictionary lookups only
    /// (`VideoScanModel.featuredPickCatalog`), found or not.
    @MainActor
    static func resolveOne(_ pick: FeaturedVideo, in model: VideoScanModel) -> VideoRecord? {
        let content = digest(of: pick)
        guard let row = ownRow(of: pick, content: content, in: model) else { return nil }
        let shown = shownRow(of: row, in: model)
        if let content, VideoScanModel.storedFullDigest(shown) != content { return row }
        return shown
    }

    /// THE row a pick is (GH #371 round 3 — an unproven row is never a
    /// digest pick's content):
    ///   A. a pick that CARRIES a digest: a live row that STORES it — the
    ///      row with the pick's id when it does, else the first live row
    ///      that does. No id-only and no path leg: a row whose hash was
    ///      cleared, or a fresh row at the old path, is not it until Full
    ///      Hashes proves it.
    ///   B. a pick with NO digest (made before its file was hashed): the
    ///      live row with its id, else the live row at its path when the
    ///      size agrees — exactly one row. KNOWN LIMIT, inherent to a pick
    ///      with no content identity: a same-size file put at that path
    ///      under a new id is taken for it.
    /// Rows with a removal marker are never it (rows are never deleted).
    @MainActor
    private static func ownRow(of pick: FeaturedVideo, content: String?, in model: VideoScanModel) -> VideoRecord? {
        let catalog = model.featuredPickCatalog
        let records = model.records
        let byID = catalog.record(id: pick.recordID, in: records).flatMap { $0.isPurged ? nil : $0 }
        if let content {
            if let byID, VideoScanModel.storedFullDigest(byID) == content { return byID }
            return catalog.record(digest: content, in: records)
        }
        if let byID { return byID }
        return catalog.record(path: pick.path, in: records).flatMap { !$0.isPurged && sameSize(pick, $0) ? $0 : nil }
    }
}

/// "Show in People tab ▸ Donna / Dan / …" — one submenu for every
/// right-click menu that offers it (Catalog, Archive, People panel).
struct ShowInPeopleTabMenu: View {
    let records: [VideoRecord]
    /// The catalog the picks are resolved against (a plain reference, not
    /// observed).
    let model: VideoScanModel

    var body: some View {
        Menu("Show in People tab") {
            let families = FamilyGroupStore.listAll()
            Section("Families") {
                ForEach(families) { family in
                    let allIn = !records.isEmpty
                        && FeaturedVideos.featured(records, in: family.featuredVideos, model: model).allSatisfy { $0 }
                    Toggle(family.name, isOn: Binding(
                        get: { allIn },
                        set: { FeaturedVideos.set(records, on: $0, forFamily: family.uuid, in: model) }))
                }
                // Rick 2026-10-09: "Thanksgiving at the Hudsons' — New Family →
                // Hudson Family", without a trip to the People tab.
                Button("New Family\u{2026}") { Self.addToNewFamily(records, in: model) }
            }
            let profiles = POIProfile.listAll().sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            let labels = PersonPickerNames.labels(profiles)
            if profiles.isEmpty {
                Text("No people in the People tab yet")
            } else {
                ForEach(profiles, id: \.uuid) { profile in
                    let allIn = !records.isEmpty
                        && FeaturedVideos.featured(records, in: profile.featuredVideos, model: model).allSatisfy { $0 }
                    Toggle(labels[profile.uuid] ?? profile.displayName, isOn: Binding(
                        get: { allIn },
                        set: { FeaturedVideos.set(records, on: $0, for: profile.uuid, in: model) }))
                }
            }
        }
        .disabled(records.isEmpty)
    }

    /// Ask for a family name, create the family card (People tab), and put
    /// these videos on its page. A modal NSAlert with a text field, because
    /// a menu item can't host a SwiftUI text field and this menu is shared
    /// by several right-click menus (no host state to wire).
    @MainActor
    static func addToNewFamily(_ records: [VideoRecord], in model: VideoScanModel) {
        let alert = NSAlert()
        alert.messageText = "New Family"
        alert.informativeText = "Name the family, for example \u{201C}Hudson Family\u{201D}. "
            + "It gets a card in the People tab, and \(records.count == 1 ? "this video goes" : "these \(records.count) videos go") on its page."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Family name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let existing = FamilyGroupStore.listAll().first(where: {
            $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }) {
            FeaturedVideos.set(records, on: true, forFamily: existing.uuid, in: model)
            return
        }
        let group = FamilyGroup(name: name)
        do {
            try FamilyGroupStore.save(group)
            appLog.write("People: added family \(name) from a right-click")
        } catch {
            appLog.write("People: could not add family \(name) — \(error.localizedDescription)")
            return
        }
        FeaturedVideos.set(records, on: true, forFamily: group.uuid, in: model)
    }
}
