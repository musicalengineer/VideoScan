// PersonVideoRemovalTests.swift
// People tab ▸ right-click a video ▸ "Remove from Donna's Page" /
// "Donna Isn't in This Video" (Rick 2026-10-23).
//
//   LOGIC     the words; every name the person is known by; a confirmed tag
//             goes, a face match becomes Rejected; removing a pick keeps tags.
//   TRUTH     a row that stands for a source AND its archive copy changes
//             both, so the row cannot come straight back from the other one.
//   ISOLATION another person's tags on the same video are untouched.
//   SCALE     a person with 10k tagged videos, untagged in budget.
//   (Media matrix: not applicable — tags are catalog metadata, no file I/O.)
//
// GH #371 — Show in People tab ▸ uncheck (the toggle in the Catalog, Archive
// and People menus) follows the page's own rule, never a path match:
//   LOGIC     a video at another pick's old path: unchecking it leaves that
//             pick; checking it adds its own; a source and its proven archive
//             copy are one row for the toggle.
//   TRUTH     the checkmark is what the page shows (`featured`).
//   RELAUNCH  the profile / family file is reloaded and a fresh catalog asked.
//   ISOLATION a pick that resolves to nothing, and no catalog at all.
//   SCALE     100k records, 1k selected, in budget.
//   SENSOR    the menus hand the catalog over; `matches` reads no path.

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

@MainActor
@Suite("People tab — take a video off a person")
struct PersonVideoRemovalTests {

    private func rec(_ name: String) -> VideoRecord {
        let r = VideoRecord()
        r.fullPath = "/Volumes/test_T/\(name)"
        r.filename = name
        r.directory = "/Volumes/test_T"
        r.streamTypeRaw = StreamType.videoAndAudio.rawValue
        return r
    }

    private func donna() -> POIProfile {
        var p = POIProfile(name: "Donna", referencePath: "")
        p.aliases = ["Donna Breen", "donna", "  "]
        return p
    }

    private func model(_ recs: [VideoRecord]) -> VideoScanModel {
        let m = VideoScanModel()
        m.records = recs
        m.searchIndex.rebuild(records: recs)
        return m
    }

    @Test func theWords() {
        #expect(PersonVideoRemovalAction.removeFromPage.title("Donna") == "Remove from Donna\u{2019}s Page")
        #expect(PersonVideoRemovalAction.notInVideo.title("Donna") == "Donna Isn\u{2019}t in This Video")
        #expect(PersonVideoRemovalAction.removeFromPage.help("Donna").contains("Tags for Donna stay"))
        #expect(PersonVideoRemovalAction.notInVideo.help("Donna").contains("No file is changed"))
    }

    @Test func everyNameOnceInOrder() {
        #expect(PersonVideoRemoval.names(of: donna()) == ["Donna", "Donna Breen"],
                "display name = name here; the lowercase alias and the blank one collapse")
    }

    @Test func aRowStandsForItsSourceAndItsCopyEachOnce() {
        let a = rec("a.mov"), s = rec("s.mov"), c = rec("c.mov")
        #expect(PersonVideoRemoval.records(a, source: nil, copy: nil).map(\.filename) == ["a.mov"])
        #expect(PersonVideoRemoval.records(c, source: s, copy: nil).map(\.filename) == ["c.mov", "s.mov"])
        #expect(PersonVideoRemoval.records(s, source: nil, copy: c).map(\.filename) == ["s.mov", "c.mov"])
        #expect(PersonVideoRemoval.records(a, source: a, copy: a).count == 1)
    }

    @Test func isntInThisVideoClearsConfirmedAndRejectsAFaceMatchUnderEveryName() {
        let confirmed = rec("confirmed.mov")
        confirmed.confirmedByUserPeople = [ConfirmedTag(name: "Donna", confirmedAt: Date())]
        let byFace = rec("face.mov")
        byFace.detectedPeople = ["Donna Breen"]
        byFace.suspectedPeople = ["Donna"]
        let m = model([confirmed, byFace])
        let keys = PersonVideos.tagKeys(for: donna())

        PersonVideoRemoval.untag([confirmed, byFace], profile: donna(), model: m)

        for r in [confirmed, byFace] {
            #expect(PersonVideos.tier(of: r, keys: keys) == nil, "\(r.filename) no longer lists Donna")
        }
        #expect(confirmed.rejectedPeople.isEmpty, "removing your own confirmation is not a rejection")
        #expect(byFace.rejectedPeople.contains { $0.caseInsensitiveCompare("Donna Breen") == .orderedSame },
                "a face match is recorded as wrong so a scan does not re-add it")
        #expect(m.searchIndex.paths(forPersonNamesExactly: keys).isEmpty, "the People page's index agrees now")
    }

    @Test func aFoldedSourceAndCopyAreBothUntagged() {
        let source = rec("source.mov"), copy = rec("1987-xx-xx_copy.mov")
        for r in [source, copy] { r.detectedPeople = ["Donna"] }
        let m = model([source, copy])
        PersonVideoRemoval.untag(PersonVideoRemoval.records(copy, source: source, copy: nil), profile: donna(), model: m)
        let keys = PersonVideos.tagKeys(for: donna())
        #expect(PersonVideos.tier(of: source, keys: keys) == nil, "the source would otherwise bring the row back")
        #expect(PersonVideos.tier(of: copy, keys: keys) == nil)
    }

    /// Codex P1 (2026-10-24): an archive copy whose `derivedFrom` names a
    /// source nobody has, and a catalog source with the SAME whole-file
    /// SHA-256. The People page folds the source into the copy by digest
    /// (provenArchivedCopy), so removal must reach the source too — for
    /// the tags and for an old pick saved under the source's id/path.
    @Test func aSourceFoldedByDigestIsReachedToo() {
        let digest = String(repeating: "a1", count: 32)
        let stamp = FileIdentityStamp(device: 1, inode: 2, size: 4_096, mtimeNs: 3)
        let source = rec("source_by_digest.mov")
        source.sizeBytes = 4_096
        source.contentFixity = ContentFixity(digest: digest, byteCount: 4_096, stamp: stamp)
        let copy = rec("1988-xx-xx_copy.mov")
        copy.sizeBytes = 4_096
        copy.derivedFrom = UUID()   // a source row this catalog does not have
        copy.derivationKind = ArchivePromotion.derivationKind
        copy.archiveFixity = ArchiveFixity(digest: digest, verifiedAt: Date(), sizeBytes: 4_096)
        for r in [source, copy] { r.detectedPeople = ["Donna"] }
        let m = model([source, copy])
        #expect(PersonVideos.rows(for: donna(), in: m).map(\.id) == [copy.id], "precondition: one folded row")

        let recs = PersonVideoRemoval.rowRecords(copy, in: m)
        #expect(recs.contains { $0 === source }, "the digest-folded source belongs to the row")

        var picks: [FeaturedVideo] = [FeaturedVideo(recordID: source.id, path: source.fullPath, filename: source.filename,
                                                    contentHash: nil, addedAt: Date(), fullDigest: nil, sizeBytes: nil)]
        _ = FeaturedVideos.apply(recs, on: false, to: &picks)
        #expect(picks.isEmpty, "an old pick saved under the source is removed from the copy's row")

        PersonVideoRemoval.untag(recs, profile: donna(), model: m)
        m.searchIndex.rebuild(records: m.records)
        #expect(PersonVideos.rows(for: donna(), in: m).isEmpty, "the row does not come back from the source")
    }

    /// Codex round 2 (2026-10-24): removal must follow the page's own
    /// identity order (id, then path + size, then whole-file SHA-256). A
    /// pick of video A, renamed, whose OLD path now holds video B, still
    /// shows A; taking B off the page must leave A's pick alone.
    @Test func aReusedPathNeverRemovesAnotherVideosPick() {
        let a = rec("reused.mov")
        var picks = [FeaturedVideo(recordID: a.id, path: a.fullPath, filename: a.filename,
                                   contentHash: nil, addedAt: Date())]
        a.fullPath = "/Volumes/test_T/renamed-A.mov"
        let b = rec("reused.mov")
        b.detectedPeople = ["Donna"]
        let m = model([a, b])
        #expect(FeaturedVideos.resolve(picks, in: m).videos.map(\.id) == [a.id], "precondition: the pick shows A")
        #expect(PersonVideos.rows(for: donna(), in: m).map(\.id) == [b.id], "precondition: B is tagged")

        FeaturedVideos.removePicks(resolvingTo: PersonVideoRemoval.rowRecords(b, in: m), from: &picks, in: m)
        #expect(picks.map(\.recordID) == [a.id], "A's pick survives taking B off the page")

        FeaturedVideos.removePicks(resolvingTo: PersonVideoRemoval.rowRecords(a, in: m), from: &picks, in: m)
        #expect(picks.isEmpty, "taking A off removes A's pick")
    }

    @Test func anotherPersonOnTheSameVideoIsUntouched() {
        let r = rec("both.mov")
        r.confirmedByUserPeople = [ConfirmedTag(name: "Donna", confirmedAt: Date()),
                                   ConfirmedTag(name: "Dan", confirmedAt: Date())]
        r.detectedPeople = ["Donna", "Rick"]
        let m = model([r])
        PersonVideoRemoval.untag([r], profile: donna(), model: m)
        #expect(r.confirmedByUserPeople.map(\.name) == ["Dan"])
        #expect(r.detectedPeople == ["Rick"])
        #expect(!r.rejectedPeople.contains("Dan") && !r.rejectedPeople.contains("Rick"))
    }

    @Test func removeFromPageDropsOnlyThePick() {
        let r = rec("pick.mov")
        r.confirmedByUserPeople = [ConfirmedTag(name: "Donna", confirmedAt: Date())]
        var picks: [FeaturedVideo] = []
        _ = FeaturedVideos.apply([r], on: true, to: &picks)
        #expect(FeaturedVideos.featured([r], in: picks, model: nil) == [true])
        // The pick half of both actions (the disk write is FeaturedVideos.set, its own tests).
        #expect(FeaturedVideos.apply([r], on: false, to: &picks) == 1)
        #expect(FeaturedVideos.featured([r], in: picks, model: nil) == [false])
        #expect(r.confirmedByUserPeople.map(\.name) == ["Donna"], "the tag stays: it moves to 'More videos tagged'")
    }

    @Test func scale10kTaggedVideosInBudget() {
        let recs = (0..<10_000).map { i -> VideoRecord in
            let r = rec("v\(i).mov")
            r.detectedPeople = ["Donna"]
            return r
        }
        let m = model(recs)
        let elapsed = ContinuousClock().measure {
            PersonVideoRemoval.untag(recs, profile: donna(), model: m)
        }
        #expect(recs.allSatisfy { $0.detectedPeople.isEmpty })
        #expect(elapsed < .seconds(3), "10k records untagged in \(elapsed) (Debug budget 3 s)")
    }

    // MARK: - GH #371: Show in People tab ▸ uncheck follows the page, never a path

    /// A saved test person (sandbox POI store), fresh each test.
    private func savedPerson() throws -> POIProfile {
        let p = POIProfile(name: "Togglee\(UUID().uuidString.prefix(6))", referencePath: "")
        try p.save()
        return p
    }

    private func picksOnDisk(_ p: POIProfile) throws -> [FeaturedVideo] {
        try #require(POIProfile.listAll().first { $0.uuid == p.uuid }).featuredVideos
    }

    /// Video A is picked, then renamed (its record id kept); video B now
    /// sits at A's old path. `a` and `b` in a catalog, `p` with A's pick saved.
    private func reusedPathScene() throws -> (p: POIProfile, a: VideoRecord, b: VideoRecord, m: VideoScanModel) {
        let p = try savedPerson()
        let a = rec("reused.mov")
        let m = model([a])
        #expect(FeaturedVideos.set([a], on: true, for: p.uuid, in: m))
        a.fullPath = "/Volumes/test_T/renamed-A.mov"
        a.filename = "renamed-A.mov"
        let b = rec("reused.mov")
        m.records = [a, b]
        #expect(m.record(forPath: "/Volumes/test_T/reused.mov") === b, "precondition: B sits at A's old path")
        return (p, a, b, m)
    }

    /// THE regression (red before the fix): unchecking B removed A's pick.
    @Test func uncheckingAVideoAtAReusedPathLeavesTheOtherVideosPick() throws {
        let s = try reusedPathScene()
        #expect(FeaturedVideos.resolve(try picksOnDisk(s.p), in: s.m).videos.map(\.id) == [s.a.id], "precondition: the page shows A")

        #expect(FeaturedVideos.set([s.b], on: false, for: s.p.uuid, in: s.m))

        #expect(try picksOnDisk(s.p).map(\.recordID) == [s.a.id], "A's pick is still in the profile on disk")
        // RELAUNCH: the profile read again, a fresh catalog of the same rows.
        let relaunched = model([s.a, s.b])
        #expect(FeaturedVideos.resolve(try picksOnDisk(s.p), in: relaunched).videos.map(\.id) == [s.a.id], "and the page still shows A")

        #expect(FeaturedVideos.set([s.a], on: false, for: s.p.uuid, in: relaunched))
        #expect(try picksOnDisk(s.p).isEmpty, "unchecking A itself removes A's pick")
    }

    /// TRUTH: the checkmark says what the page shows — A is on it, B is not.
    @Test func theCheckmarkIsWhatThePageShows() throws {
        let s = try reusedPathScene()
        let picks = try picksOnDisk(s.p)
        #expect(FeaturedVideos.featured([s.a, s.b], in: picks, model: s.m) == [true, false],
                "B is not on the page: its menu must not show a checkmark for A's pick")
        #expect(FeaturedVideos.resolve(picks, in: s.m).videos.map(\.id) == [s.a.id], "the page agrees")
    }

    /// Checking B adds B's OWN pick beside A's; both survive the reload.
    @Test func checkingTheVideoAtAReusedPathAddsItsOwnPick() throws {
        let s = try reusedPathScene()
        #expect(FeaturedVideos.set([s.b], on: true, for: s.p.uuid, in: s.m))
        let picks = try picksOnDisk(s.p)
        #expect(picks.map(\.recordID) == [s.a.id, s.b.id])
        let relaunched = model([s.a, s.b])
        #expect(FeaturedVideos.resolve(picks, in: relaunched).videos.map(\.id) == [s.a.id, s.b.id])
        #expect(FeaturedVideos.featured([s.a, s.b], in: picks, model: relaunched) == [true, true])
        #expect(FeaturedVideos.set([s.b], on: true, for: s.p.uuid, in: relaunched))
        #expect(try picksOnDisk(s.p).count == 2, "checking twice adds nothing")
    }

    /// The same toggle on a FAMILY's page (its own file), reloaded.
    @Test func aFamilysPageFollowsTheSameRule() throws {
        let a = rec("fam-reused.mov")
        let m = model([a])
        let family = FamilyGroup(name: "Toggle Family \(UUID().uuidString.prefix(6))")
        try FamilyGroupStore.save(family)
        #expect(FeaturedVideos.set([a], on: true, forFamily: family.uuid, in: m))
        a.fullPath = "/Volumes/test_T/fam-renamed-A.mov"
        let b = rec("fam-reused.mov")
        m.records = [a, b]

        #expect(FeaturedVideos.set([b], on: false, forFamily: family.uuid, in: m))
        #expect(FamilyGroupStore.load(family.uuid)?.featuredVideos.map(\.recordID) == [a.id], "A's pick is still in the family file")
        #expect(FeaturedVideos.set([a], on: false, forFamily: family.uuid, in: m))
        #expect(FamilyGroupStore.load(family.uuid)?.featuredVideos.isEmpty == true)
    }

    /// A pick of a source shows its PROVEN archive copy: the toggle on either
    /// row is the same pick — checked on both, removed from either.
    @Test func aSourceAndItsProvenArchiveCopyAreOneRowForTheToggle() {
        let digest = String(repeating: "c3", count: 32)
        let source = rec("toggle_source.mov")
        source.sizeBytes = 4_096
        source.contentFixity = ContentFixity(digest: digest, byteCount: 4_096,
                                             stamp: FileIdentityStamp(device: 1, inode: 2, size: 4_096, mtimeNs: 3))
        let copy = rec("1989-xx-xx_toggle_copy.mov")
        copy.sizeBytes = 4_096
        copy.derivedFrom = source.id
        copy.derivationKind = ArchivePromotion.derivationKind
        copy.archiveFixity = ArchiveFixity(digest: digest, verifiedAt: Date(), sizeBytes: 4_096)
        let other = rec("toggle_other.mov")
        let m = model([source, copy, other])
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([source], on: true, to: &picks, in: m) == 1)
        #expect(FeaturedVideos.resolve(picks, in: m).videos.map(\.id) == [copy.id], "precondition: the page shows the archive copy")
        #expect(FeaturedVideos.featured([source, copy, other], in: picks, model: m) == [true, true, false])
        #expect(FeaturedVideos.apply([copy], on: true, to: &picks, in: m) == 0, "already on the page: no second pick")
        #expect(FeaturedVideos.apply([other], on: false, to: &picks, in: m) == 0)
        #expect(FeaturedVideos.apply([copy], on: false, to: &picks, in: m) == 1, "unchecked from the archive row")
        #expect(picks.isEmpty)
    }

    /// ISOLATION: a pick that resolves to nothing is left alone by another
    /// video's toggle; with NO catalog the toggle goes by id or whole-file
    /// SHA-256 and never by the path.
    @Test func anUnresolvablePickAndNoCatalogAtAll() {
        let a = rec("iso-reused.mov")
        let lost = FeaturedVideo(recordID: UUID(), path: "/Volumes/Gone/lost.mov", filename: "lost.mov",
                                 contentHash: nil, addedAt: Date())
        var picks = [lost, FeaturedVideo(recordID: a.id, path: a.fullPath, filename: a.filename, contentHash: nil, addedAt: Date())]
        a.fullPath = "/Volumes/test_T/iso-renamed-A.mov"
        let b = rec("iso-reused.mov")
        let m = model([a, b])

        #expect(FeaturedVideos.apply([b], on: false, to: &picks, in: m) == 0)
        #expect(FeaturedVideos.apply([b], on: false, to: &picks) == 0, "no catalog: B's path is not A's pick")
        #expect(FeaturedVideos.featured([b], in: picks, model: nil) == [false], "and no checkmark for it")
        #expect(picks.map(\.recordID) == [lost.recordID, a.id])

        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: m) == 0, "A's id already has a pick")
        #expect(FeaturedVideos.apply([a], on: false, to: &picks) == 1, "no catalog: A's own id removes A's pick")
        #expect(picks.map(\.recordID) == [lost.recordID], "the pick that resolves to nothing is kept, not swept")

        // A removed row's pick resolves to nothing: checking it again adds no duplicate.
        let removed = rec("iso-removed.mov")
        var one: [FeaturedVideo] = []
        let cat = model([removed])
        #expect(FeaturedVideos.apply([removed], on: true, to: &one, in: cat) == 1)
        removed.removal = .removedFromCatalog(at: Date(), reason: .userRemoved)
        #expect(FeaturedVideos.resolve(one, in: cat).missing == 1, "precondition: a removed row is not shown")
        #expect(FeaturedVideos.apply([removed], on: true, to: &one, in: cat) == 0)
        #expect(one.count == 1)
    }

    /// SCALE: the toggle's question for 1k selected rows in a 100k-row
    /// catalog — each pick resolved once, each row asked in O(1).
    @Test func scale100kCatalogThousandSelectedInBudget() {
        let recs = (0..<100_000).map { rec("s\($0).mov") }
        let m = model(recs)
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply(Array(recs[0..<10]), on: true, to: &picks, in: m) == 10)
        let selected = Array(recs[0..<1_000])
        _ = FeaturedVideos.featured([recs[0]], in: picks, model: m)        // the per-catalog indexes, built once
        var answers: [Bool] = []
        let asked = ContinuousClock().measure { answers = FeaturedVideos.featured(selected, in: picks, model: m) }
        #expect(answers.filter { $0 }.count == 10)
        #expect(asked < .milliseconds(500), "1k rows asked in \(asked) (Debug budget 500 ms)")
        let removed = ContinuousClock().measure {
            #expect(FeaturedVideos.apply(selected, on: false, to: &picks, in: m) == 10)
        }
        #expect(picks.isEmpty)
        #expect(removed < .milliseconds(500), "1k rows unchecked in \(removed) (Debug budget 500 ms)")
    }

    /// SENSOR: the right-click menus hand the toggle their catalog, and the
    /// catalog-free rule reads no path.
    @Test func theMenusHandTheCatalogOverAndMatchesReadsNoPath() throws {
        for (file, call) in [("CatalogRowContextMenu+Organize.swift", "ShowInPeopleTabMenu(records: selectedRecs, model: model)"),
                             ("PersonVideosSection.swift", "?? [], model: catalogModel)"),
                             ("ArchiveAngelMenuItems.swift", "ShowInPeopleTabMenu(records: [rec], model: model)")] {
            #expect(try SourceTree.appSource(named: file).contains(call), "\(file) must pass its catalog to the toggle")
        }
        let source = try SourceTree.strippingComments(SourceTree.appSource(named: "FeaturedVideos.swift"))
        let matches = try #require(source.range(of: "static func matches("))
        let rest = source[matches.upperBound...]
        let end = try #require(rest.range(of: "static func sameSize("))
        #expect(!rest[..<end.lowerBound].contains(".path"), "matches must never accept a path (GH #371)")
        #expect(source.contains("removePicks(resolvingTo: recs.map { shownRow(of: $0, in: model) }"),
                "the toggle's removal is removePicks(resolvingTo:)")
    }
}
