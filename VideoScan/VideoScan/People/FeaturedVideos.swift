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

    /// Does `pick` refer to `rec`? Id; then path + size (a pick saved
    /// before sizes were stored matches on its path); then the whole-file
    /// SHA-256. Never the sampled hash (GH #327).
    static func matches(_ pick: FeaturedVideo, _ rec: VideoRecord) -> Bool {
        if pick.recordID == rec.id { return true }
        if pick.path == rec.fullPath, sameSize(pick, rec) { return true }
        if let digest = pick.fullDigest, !digest.isEmpty, digest == VideoScanModel.storedFullDigest(rec) { return true }
        return false
    }

    /// The pick's size agrees with the row's (or the pick predates sizes).
    static func sameSize(_ pick: FeaturedVideo, _ rec: VideoRecord) -> Bool {
        pick.sizeBytes.map { $0 == rec.sizeBytes } ?? true
    }

    static func isFeatured(_ rec: VideoRecord, in profile: POIProfile) -> Bool {
        isFeatured(rec, in: profile.featuredVideos)
    }

    static func isFeatured(_ rec: VideoRecord, in picks: [FeaturedVideo]) -> Bool {
        picks.contains { matches($0, rec) }
    }

    /// Add or remove `recs` in a pick list; returns how many changed.
    static func apply(_ recs: [VideoRecord], on: Bool, to picks: inout [FeaturedVideo]) -> Int {
        var count = 0
        for rec in recs {
            let present = isFeatured(rec, in: picks)
            if on, !present {
                picks.append(FeaturedVideo(
                    recordID: rec.id, path: rec.fullPath, filename: rec.filename,
                    contentHash: rec.contentHash.isEmpty ? nil : rec.contentHash, addedAt: Date(),
                    fullDigest: VideoScanModel.storedFullDigest(rec), sizeBytes: rec.sizeBytes))
                count += 1
            } else if !on, present {
                picks.removeAll { matches($0, rec) }
                count += 1
            }
        }
        return count
    }

    /// The same for a FAMILY's page (FamilyGroup.swift).
    @MainActor @discardableResult
    static func set(_ recs: [VideoRecord], on: Bool, forFamily familyUUID: UUID) -> Bool {
        guard var family = FamilyGroupStore.load(familyUUID) else {
            appLog.write("People tab: could not find that family — nothing changed")
            return false
        }
        let count = apply(recs, on: on, to: &family.featuredVideos)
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
    /// the profile is gone or the save failed.
    @MainActor @discardableResult
    static func set(_ recs: [VideoRecord], on: Bool, for profileUUID: UUID) -> Bool {
        guard var profile = POIProfile.listAll().first(where: { $0.uuid == profileUUID }) else {
            appLog.write("People tab: could not find that person's profile — nothing changed")
            return false
        }
        let count = apply(recs, on: on, to: &profile.featuredVideos)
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
///
/// The body reads `roster.snapshot` and nothing else (GH #550): the people,
/// the families and their picks are held in memory by PeopleTabMenuRoster,
/// which re-reads the People folder when a writer says it changed. No disk
/// read and no sort happens here, however often the menu is drawn.
struct ShowInPeopleTabMenu: View {
    let records: [VideoRecord]
    @ObservedObject private var roster: PeopleTabMenuRoster

    /// `roster` — the app's by default; a test hands in its own.
    init(records: [VideoRecord], roster: PeopleTabMenuRoster? = nil) {
        self.records = records
        self.roster = roster ?? .shared
    }

    var body: some View {
        let snapshot = roster.snapshot
        Menu("Show in People tab") {
            Section("Families") {
                ForEach(snapshot.families) { family in
                    let allIn = Self.allFeatured(records, in: family.featuredVideos)
                    Toggle(family.name, isOn: Binding(
                        get: { allIn },
                        set: { FeaturedVideos.set(records, on: $0, forFamily: family.uuid) }))
                }
                // Rick 2026-10-09: "Thanksgiving at the Hudsons' — New Family →
                // Hudson Family", without a trip to the People tab.
                Button("New Family\u{2026}") { Self.addToNewFamily(records) }
            }
            if snapshot.people.isEmpty {
                // Only once the folder has been read: an unread roster knows
                // nothing, and must not say there is nobody.
                if snapshot.isLoaded { Text("No people in the People tab yet") }
            } else {
                ForEach(snapshot.people) { person in
                    let allIn = Self.allFeatured(records, in: person.featuredVideos)
                    Toggle(person.label, isOn: Binding(
                        get: { allIn },
                        set: { FeaturedVideos.set(records, on: $0, for: person.uuid) }))
                }
            }
        }
        .disabled(records.isEmpty)
    }

    /// The tick: every selected video is already on that page.
    static func allFeatured(_ records: [VideoRecord], in picks: [FeaturedVideo]) -> Bool {
        !records.isEmpty && records.allSatisfy { FeaturedVideos.isFeatured($0, in: picks) }
    }

    /// Ask for a family name, create the family card (People tab), and put
    /// these videos on its page. A modal NSAlert with a text field, because
    /// a menu item can't host a SwiftUI text field and this menu is shared
    /// by several right-click menus (no host state to wire).
    @MainActor
    static func addToNewFamily(_ records: [VideoRecord]) {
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
            FeaturedVideos.set(records, on: true, forFamily: existing.uuid)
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
        FeaturedVideos.set(records, on: true, forFamily: group.uuid)
    }
}
