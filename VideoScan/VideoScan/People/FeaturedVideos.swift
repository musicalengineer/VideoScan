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
//  so it is found again after a rename or a move; a promoted pick shows its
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

    /// Is `pick` a pick OF `rec`, asked without a catalog? Its record id, or
    /// its whole-file SHA-256. Never the path (GH #371: another video can sit
    /// at a pick's old path) and never the sampled hash (GH #327). Path +
    /// size is a way to FIND a pick's record again (`resolveOne`, which
    /// knows whether the id still answers first), not a way to recognise one.
    static func matches(_ pick: FeaturedVideo, _ rec: VideoRecord) -> Bool {
        if pick.recordID == rec.id { return true }
        if let digest = pick.fullDigest, !digest.isEmpty, digest == VideoScanModel.storedFullDigest(rec) { return true }
        return false
    }

    /// The pick's size agrees with the row's (or the pick predates sizes).
    static func sameSize(_ pick: FeaturedVideo, _ rec: VideoRecord) -> Bool {
        pick.sizeBytes.map { $0 == rec.sizeBytes } ?? true
    }

    /// The row a record is SHOWN as on a page: its proven archive copy when
    /// it has one, else itself (`resolveOne`'s last step). O(1).
    @MainActor
    static func shownRow(of rec: VideoRecord, in model: VideoScanModel) -> VideoRecord {
        if !model.isArchiveCopy(rec), let copy = model.provenArchivedCopy(of: rec) { return copy }
        return rec
    }

    /// Is each of `recs` on the page these picks make? THE rule of the Show
    /// in People tab toggle (GH #371) — its checkmark, its add and its
    /// removal all ask this, so they cannot disagree:
    ///   * with the catalog (`model`): a pick RESOLVES to the record's row —
    ///     the inverse of what the page shows (`resolveOne`: id, then path +
    ///     size, then whole-file SHA-256, then the proven archive copy). A
    ///     pick of video A, renamed, is never taken for video B that now sits
    ///     at A's old path, because A's id still answers first;
    ///   * without one: `matches` (id or whole-file SHA-256).
    /// Each pick is resolved ONCE for all of `recs`: O(picks + recs) lookups
    /// (≤ ~10 picks a person), plus resolveOne's rare whole-catalog digest
    /// scan for a pick found neither by id nor by path.
    /// (For Rick: ObjectIdentifier ≈ the object's address used as a set key.)
    @MainActor
    static func featured(_ recs: [VideoRecord], in picks: [FeaturedVideo], model: VideoScanModel?) -> [Bool] {
        guard let model else { return recs.map { rec in picks.contains { matches($0, rec) } } }
        let shown = Set(picks.compactMap { resolveOne($0, in: model) }.map { ObjectIdentifier($0) })
        return recs.map { shown.contains(ObjectIdentifier(shownRow(of: $0, in: model))) }
    }

    /// Add or remove `recs` in a pick list; returns how many picks changed.
    /// Removal with the catalog is `removePicks(resolvingTo:)` on the rows
    /// the records are shown as — never a path match (GH #371). A record
    /// whose own id already has a pick is never added twice, even when that
    /// pick cannot be resolved (a removed row).
    @MainActor
    static func apply(_ recs: [VideoRecord], on: Bool, to picks: inout [FeaturedVideo],
                      in model: VideoScanModel? = nil) -> Int {
        guard on else {
            guard let model else {
                let before = picks.count
                picks.removeAll { pick in recs.contains { matches(pick, $0) } }
                return before - picks.count
            }
            return removePicks(resolvingTo: recs.map { shownRow(of: $0, in: model) }, from: &picks, in: model)
        }
        // Each existing pick is resolved once; the two sets follow the adds.
        var pickedIDs = Set(picks.map(\.recordID))
        var shown = Set((model.map { m in picks.compactMap { resolveOne($0, in: m) } } ?? []).map { ObjectIdentifier($0) })
        var count = 0
        for rec in recs where !pickedIDs.contains(rec.id) {
            if let model {
                guard shown.insert(ObjectIdentifier(shownRow(of: rec, in: model))).inserted else { continue }
            } else if picks.contains(where: { matches($0, rec) }) {
                continue
            }
            pickedIDs.insert(rec.id)
            picks.append(FeaturedVideo(
                recordID: rec.id, path: rec.fullPath, filename: rec.filename,
                contentHash: rec.contentHash.isEmpty ? nil : rec.contentHash, addedAt: Date(),
                fullDigest: VideoScanModel.storedFullDigest(rec), sizeBytes: rec.sizeBytes))
            count += 1
        }
        return count
    }

    /// The same for a FAMILY's page (FamilyGroup.swift).
    @MainActor @discardableResult
    static func set(_ recs: [VideoRecord], on: Bool, forFamily familyUUID: UUID, in model: VideoScanModel?) -> Bool {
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
    /// picks are resolved against (`featured`); nil only where there is none.
    @MainActor @discardableResult
    static func set(_ recs: [VideoRecord], on: Bool, for profileUUID: UUID, in model: VideoScanModel?) -> Bool {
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

    /// Remove every pick that RESOLVES (`resolveOne`: id, then path + size,
    /// then whole-file SHA-256, then the proven archive copy) to one of
    /// `recs` — the inverse of what the page shows, so a pick of another
    /// video that merely shares an old path is never touched (Codex round 2,
    /// 2026-10-24). Returns how many were removed.
    @MainActor @discardableResult
    static func removePicks(resolvingTo recs: [VideoRecord], from picks: inout [FeaturedVideo],
                            in model: VideoScanModel) -> Int {
        let before = picks.count
        picks.removeAll { pick in
            guard let shown = resolveOne(pick, in: model) else { return false }
            return recs.contains { $0 === shown }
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

    /// The record ONE pick shows, or nil when it can't be found: its id,
    /// then its path when the size agrees, then its whole-file SHA-256;
    /// then that record's proven archive copy stands in.
    @MainActor
    static func resolveOne(_ pick: FeaturedVideo, in model: VideoScanModel) -> VideoRecord? {
        var rec = model.record(forID: pick.recordID)
        if rec == nil, let atPath = model.record(forPath: pick.path), sameSize(pick, atPath) { rec = atPath }
        if rec == nil, let digest = pick.fullDigest, !digest.isEmpty {
            // Rare fallback (renamed AND re-scanned): ≤ ~10 picks a person.
            // The whole-file SHA-256 only — a sampled hash may be another video.
            rec = model.records.first { !$0.isPurged && VideoScanModel.storedFullDigest($0) == digest }
        }
        guard let found = rec, !found.isPurged else { return nil }
        // Only a PROVEN archive copy stands in for the pick (GH #327): a
        // sampled `v1:` match may be a different video.
        if !model.isArchiveCopy(found), let copy = model.provenArchivedCopy(of: found) { return copy }
        return found
    }
}

/// "Show in People tab ▸ Donna / Dan / …" — one submenu for every
/// right-click menu that offers it (Catalog, Archive, People panel).
struct ShowInPeopleTabMenu: View {
    let records: [VideoRecord]
    /// The catalog the picks are resolved against (a plain reference, not
    /// observed). nil = the caller has not handed one over: the toggle then
    /// goes by record id and whole-file SHA-256 only (`FeaturedVideos.matches`).
    var model: VideoScanModel?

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
    static func addToNewFamily(_ records: [VideoRecord], in model: VideoScanModel?) {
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
