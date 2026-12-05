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
//   ISOLATION a pick that resolves to nothing; a removed row.
//   SCALE     100k records, 1k selected, in budget; lost picks cost no pass
//             over the catalog (counted).
//   SENSOR    all four menus hand the catalog over; one rule, no optional
//             catalog; the digest is asked before the path.
// Review 2026-12-04 (r371_*): a byte-identical copy of a pick IS the pick;
// a stale id never lets the path beat the pick's own SHA-256; the Archive
// tab's menu agrees with the page; a menu build walks no catalog.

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
        _ = FeaturedVideos.apply(recs, on: false, to: &picks, in: m)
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
        let m = model([r])
        _ = FeaturedVideos.apply([r], on: true, to: &picks, in: m)
        #expect(FeaturedVideos.featured([r], in: picks, model: m) == [true])
        // The pick half of both actions (the disk write is FeaturedVideos.set, its own tests).
        #expect(FeaturedVideos.apply([r], on: false, to: &picks, in: m) == 1)
        #expect(FeaturedVideos.featured([r], in: picks, model: m) == [false])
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
    /// video's toggle, and a removed row's pick is never duplicated.
    @Test func anUnresolvablePickIsLeftAlone() {
        let a = rec("iso-reused.mov")
        let lost = FeaturedVideo(recordID: UUID(), path: "/Volumes/Gone/lost.mov", filename: "lost.mov",
                                 contentHash: nil, addedAt: Date())
        var picks = [lost, FeaturedVideo(recordID: a.id, path: a.fullPath, filename: a.filename, contentHash: nil, addedAt: Date())]
        a.fullPath = "/Volumes/test_T/iso-renamed-A.mov"
        let b = rec("iso-reused.mov")
        let m = model([a, b])

        #expect(FeaturedVideos.apply([b], on: false, to: &picks, in: m) == 0, "B's path is not A's pick")
        #expect(FeaturedVideos.featured([b], in: picks, model: m) == [false], "and no checkmark for it")
        #expect(picks.map(\.recordID) == [lost.recordID, a.id])

        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: m) == 0, "A's id already has a pick")
        #expect(FeaturedVideos.apply([a], on: false, to: &picks, in: m) == 1, "A's own toggle removes A's pick")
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

    /// SENSOR: all four right-click menus hand the toggle their catalog;
    /// there is ONE rule (no optional catalog, no path-accepting `matches`);
    /// a pick's own digest is asked before its path; no lookup walks the
    /// catalog.
    @Test func theMenusHandTheCatalogOverAndThereIsOneRule() throws {
        for (file, call) in [("CatalogRowContextMenu+Organize.swift", "ShowInPeopleTabMenu(records: selectedRecs, model: model)"),
                             ("PersonVideosSection.swift", "?? [], model: catalogModel)"),
                             ("ArchiveAngelMenuItems.swift", "ShowInPeopleTabMenu(records: [rec], model: model)"),
                             ("ArchiveView+Table.swift", "ShowInPeopleTabMenu(records: [rec], model: model)")] {
            #expect(try SourceTree.appSource(named: file).contains(call), "\(file) must pass its catalog to the toggle")
        }
        let source = try SourceTree.strippingComments(SourceTree.appSource(named: "FeaturedVideos.swift"))
        #expect(!source.contains("VideoScanModel?"), "the catalog is never optional: one rule, not two selected by nil")
        #expect(!source.contains("static func matches("), "no catalog-free second rule")
        #expect(source.contains("removePicks(resolvingTo: recs.map { shownRow(of: $0, in: model) }"),
                "the toggle's removal is removePicks(resolvingTo:)")
        // (the legs of a pick that carries a digest; a digestless pick has only id and path)
        let resolve = try #require(source.range(of: "let idDigest ="))
        let body = source[resolve.upperBound...]
        let byDigest = try #require(body.range(of: "catalog.record(digest:"))
        let byPath = try #require(body.range(of: "catalog.record(path:"))
        #expect(byDigest.lowerBound < byPath.lowerBound, "the pick's own SHA-256 is asked before its path")
        for walk in ["model.record(for", "model.records.", "in model.records", "records.first", "records.filter"] {
            #expect(!source.contains(walk), "no pick lookup walks the catalog (rule 5): \(walk)")
        }
        #expect(source.contains("model.featuredPickCatalog"), "every pick lookup goes through the model's one index")
        let index = try SourceTree.strippingComments(SourceTree.appSource(named: "FeaturedPickCatalog.swift"))
        #expect(!index.contains("static var") && !index.contains("catalogMutationRevision"),
                "the index is the model's (no process-global slot) and is not stamped by the every-save revision")
        #expect(try SourceTree.appSource(named: "VideoScanModel.swift").contains("featuredPickCatalog.invalidate()"), "records.didSet un-latches it")
    }

    // MARK: - Review of fix/night-f, 2026-12-04 (each seen red on 92f28d41c)

    private func rec(_ name: String, digest: String, size: Int64 = 4_096) -> VideoRecord {
        let r = rec(name)
        r.sizeBytes = size
        r.contentFixity = ContentFixity(digest: digest, byteCount: size,
                                        stamp: FileIdentityStamp(device: 1, inode: 2, size: size, mtimeNs: 3))
        return r
    }

    private func hex(_ n: Int) -> String { String(format: "%064x", n) }

    /// Identity is the whole-file SHA-256: a byte-identical copy of a picked
    /// video IS the picked video — checked, not added twice, shown once, and
    /// unchecking the copy takes the video off the page.
    @Test func r371_aByteIdenticalCopyOfAPickedVideoIsOnThePage() {
        let d = hex(0xA1)
        let a = rec("rv_dup_a.mov", digest: d), twin = rec("rv_dup_b.mov", digest: d)
        let m = model([a, twin])
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: m) == 1)
        #expect(FeaturedVideos.featured([twin], in: picks, model: m) == [true], "by SHA-256 the copy is the pick")
        #expect(FeaturedVideos.apply([twin], on: true, to: &picks, in: m) == 0, "no second pick of the same content")
        let shown = FeaturedVideos.resolve(picks, in: m).videos.compactMap { VideoScanModel.storedFullDigest($0) }
        #expect(Set(shown).count == shown.count, "the page shows one video once: \(shown.count) rows of \(Set(shown).count) content(s)")
        #expect(FeaturedVideos.apply([twin], on: false, to: &picks, in: m) == 1, "unchecking the copy unchecks the video")
        #expect(picks.isEmpty && FeaturedVideos.featured([a, twin], in: picks, model: m) == [false, false])
    }

    /// The pick's record id no longer answers (a rescan gave the file a fresh
    /// record); another video of equal size sits at the pick's old path; the
    /// picked video is still in the catalog under the pick's own SHA-256.
    /// The digest wins over the path.
    @Test func r371_aStaleIdNeverLetsThePathBeatThePicksOwnDigest() {
        let dA = hex(0xA), dB = hex(0xB)
        let a = rec("rv_reused.mov", digest: dA)
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: model([a])) == 1)
        #expect(picks.first?.fullDigest == dA, "precondition: the pick carries A's whole-file SHA-256")
        // Rescan: A moved (fresh record, same bytes); B, same size, other bytes, at A's old path.
        let a2 = rec("rv_moved_A.mov", digest: dA)
        let b = rec("rv_reused.mov", digest: dB)
        let m = model([a2, b])
        #expect(FeaturedVideos.resolve(picks, in: m).videos.map(\.filename) == ["rv_moved_A.mov"], "the page shows the picked content")
        #expect(FeaturedVideos.featured([a2, b], in: picks, model: m) == [true, false], "the checkmark is on the picked content")
        #expect(FeaturedVideos.apply([b], on: false, to: &picks, in: m) == 0, "unchecking B removes nothing")
        #expect(picks.count == 1, "A's pick survives")
        // The picked content is gone altogether: B at the old path is PROVEN other bytes — not shown, reported missing.
        let alone = model([b])
        #expect(FeaturedVideos.resolve(picks, in: alone).missing == 1, "a path hit whose digest differs is refused")
        // …while a row there with no hash yet is still re-found by path + size (nothing says it is another file).
        let unhashed = rec("rv_reused.mov")
        unhashed.sizeBytes = 4_096
        #expect(FeaturedVideos.resolve(picks, in: model([unhashed])).videos.map(\.id) == [unhashed.id])
    }

    /// A pick made before its file had a full hash, since promoted: the page
    /// shows the proven archive copy, and the Archive tab's menu on that very
    /// row (it hands its catalog over now) is checked, adds nothing, and
    /// unchecking takes the video off the page.
    @Test func r371_theArchiveTabMenuAgreesWithThePage() throws {
        let d = hex(0xC3)
        let source = rec("rv_arch_source.mov")
        source.sizeBytes = 4_096
        var picks = [FeaturedVideo(recordID: source.id, path: source.fullPath, filename: source.filename,
                                   contentHash: nil, addedAt: Date(), fullDigest: nil, sizeBytes: nil)]
        source.contentFixity = ContentFixity(digest: d, byteCount: 4_096, stamp: FileIdentityStamp(device: 1, inode: 2, size: 4_096, mtimeNs: 3))
        let copy = rec("1989-xx-xx_rv_arch_copy.mov")
        copy.sizeBytes = 4_096
        copy.derivedFrom = source.id
        copy.derivationKind = ArchivePromotion.derivationKind
        copy.archiveFixity = ArchiveFixity(digest: d, verifiedAt: Date(), sizeBytes: 4_096)
        let m = model([source, copy])
        #expect(FeaturedVideos.resolve(picks, in: m).videos.map(\.id) == [copy.id], "precondition: the page shows the archive copy")

        #expect(try SourceTree.appSource(named: "ArchiveView+Table.swift").contains("ShowInPeopleTabMenu(records: [rec], model: model)"),
                "the Archive tab must hand its catalog to the toggle")
        #expect(FeaturedVideos.featured([copy], in: picks, model: m) == [true], "Archive tab: the row on the page shows a checkmark")
        #expect(FeaturedVideos.apply([copy], on: true, to: &picks, in: m) == 0, "Archive tab: checking a video already on the page adds nothing")
        #expect(FeaturedVideos.apply([copy], on: false, to: &picks, in: m) == 1)
        #expect(FeaturedVideos.resolve(picks, in: m).videos.isEmpty, "Archive tab: unchecking takes the video off the page")
    }

    /// Hard rule 5: no O(records) work while a menu is built. Picks whose
    /// files left the catalog are the worst case (every lookup misses).
    /// COUNTED: after the index exists, asking again — any number of times,
    /// lost picks or not — does no pass over the catalog. The ratio is the
    /// reviewer's (machine load cancels); the count is the proof.
    @Test func r371_theMenuBodyDoesNoWholeCatalogScan() {
        let recs = (0..<20_000).map { rec("rv_s\($0).mov", digest: hex(1_000_000 + $0)) }
        let m = model(recs)
        let lost = (0..<10).map { FeaturedVideo(recordID: UUID(), path: "/Volumes/Gone/rv_lost\($0).mov", filename: "rv_lost\($0).mov",
                                                 contentHash: nil, addedAt: Date(), fullDigest: hex(9_000_000 + $0), sizeBytes: 4_096) }
        _ = FeaturedVideos.featured([recs[0]], in: [lost[0]], model: m)      // the index, built once (no picks, no lookup)
        let passes = m.featuredPickCatalog.rebuildCount
        #expect(passes == 1, "one pass builds the index")
        let one = ContinuousClock().measure { _ = FeaturedVideos.featured([recs[0]], in: [], model: m) }
        let withLost = ContinuousClock().measure {
            for _ in 0..<50 { #expect(FeaturedVideos.featured([recs[0]], in: lost, model: m) == [false]) }
        }
        #expect(m.featuredPickCatalog.rebuildCount == passes, "50 menu builds with 10 lost picks each: no pass over the catalog")
        #expect(withLost < one * 200 * 50 + .milliseconds(5), "50 toggles with 10 lost picks: \(withLost) vs \(one) for one without (20k-row catalog)")
        // …and it is rebuilt (once) when the catalog changes what a pick resolves to.
        let found = rec("rv_found.mov", digest: hex(9_000_000))
        m.records.append(found)
        #expect(FeaturedVideos.resolve(lost, in: m).videos.map(\.id) == [found.id])
        #expect(m.featuredPickCatalog.rebuildCount == passes + 1)
        found.removal = .removedFromCatalog(at: Date(), reason: .userRemoved)      // an in-place fact
        #expect(FeaturedVideos.resolve(lost, in: m).videos.isEmpty, "a removed row is no longer shown")
    }

    // MARK: - Round 2 (reviewer r2_, Codex cx_), 2026-12-04 (each seen red on e965386d0)

    /// Pins FeaturedVideos.swift:274-280. The id leg answers with the pick's
    /// own row even when that row carries a removal marker, so `rec != nil`
    /// skips the digest leg and the guard returns nil. Rows are never deleted
    /// (rule 2), so every pruned excess copy that was the picked row loses
    /// the pick although the same bytes are live in the catalog.
    @Test func r2_aPickWhoseOwnRowWasRemovedIsStillItsContent() {
        let d = hex(0xD1)
        let a = rec("r2_pruned_a.mov", digest: d), twin = rec("r2_kept_b.mov", digest: d)
        let m = model([a, twin])
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: m) == 1)
        a.removal = .removedFromCatalog(at: Date(), reason: .userRemoved)      // the excess copy was let go
        let page = FeaturedVideos.resolve(picks, in: m)
        #expect(page.videos.map(\.id) == [twin.id], "the picked content is still in the catalog: the page shows it")
        #expect(page.missing == 0, "and it is not reported missing")
        #expect(FeaturedVideos.featured([twin], in: picks, model: m) == [true], "the surviving copy is checked")
        #expect(FeaturedVideos.apply([twin], on: true, to: &picks, in: m) == 0, "no second pick of the same content")
    }

    /// Pins FeaturedVideos.swift:274. The id leg trusts the id: a row whose
    /// stored whole-file SHA-256 is no longer the pick's is shown as the pick.
    /// The path leg (line 278) refuses exactly this; the id leg does not.
    @Test func r2_anIdWhoseBytesChangedIsNotThePick() {
        let dA = hex(0xAA), dB = hex(0xBB)
        let a = rec("r2_inplace.mov", digest: dA)
        let m = model([a])
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: m) == 1)
        #expect(picks.first?.fullDigest == dA, "precondition")
        // Replaced in place and re-hashed by Full Hashes: same record, other bytes.
        a.contentFixity = ContentFixity(digest: dB, byteCount: 4_096, stamp: FileIdentityStamp(device: 1, inode: 2, size: 4_096, mtimeNs: 9))
        #expect(FeaturedVideos.resolve(picks, in: m).videos.isEmpty, "a row proven to be other bytes is not the pick")
        #expect(FeaturedVideos.featured([a], in: picks, model: m) == [false])
        // …and when the picked bytes are elsewhere in the catalog, they are the pick.
        let moved = rec("r2_moved_A.mov", digest: dA)
        m.records.append(moved)
        #expect(FeaturedVideos.resolve(picks, in: m).videos.map(\.id) == [moved.id], "the pick's own SHA-256 beats a stale id")
        #expect(FeaturedVideos.featured([a, moved], in: picks, model: m) == [false, true])
    }

    /// Pins FeaturedPickCatalog.swift:95. The stamp is catalogMutationRevision,
    /// which every saved in-place edit bumps (VideoScanModel.noteCatalogMutated:
    /// a star, a note, a scan-target republish) — not only "the records array
    /// changed" as the header says. The next menu build then walks the catalog
    /// inside ShowInPeopleTabMenu.body.
    @Test func r2_aSavedEditThatMovesNoPickFactCostsNoPassInTheMenu() {
        let recs = (0..<20_000).map { rec("r2_s\($0).mov", digest: hex(2_000_000 + $0)) }
        let m = model(recs)
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([recs[0]], on: true, to: &picks, in: m) == 1)
        _ = FeaturedVideos.featured([recs[1]], in: picks, model: m)
        let passes = m.featuredPickCatalog.rebuildCount
        recs[5].starRating = 4
        m.noteCatalogMutated()                         // what saveCatalogDebounced() does for that star
        _ = FeaturedVideos.featured([recs[1]], in: picks, model: m)       // the menu body
        #expect(m.featuredPickCatalog.rebuildCount == passes,
                "a star edit changes no id, path or digest: the menu must not walk 20k rows")
    }

    /// Codex P1-1 (a): the archive copy is picked; its working source is later
    /// re-hashed as OTHER bytes under the same record id. The promote link
    /// still joins the two rows — unticking the source must not follow it.
    @Test func cx_untickingARehashedSourceNeverRemovesItsArchiveCopysPick() {
        let dA = hex(0xA1), dB = hex(0xB1)
        let source = rec("cx_source.mov", digest: dA)
        let copy = rec("1990-xx-xx_cx_copy.mov")
        copy.sizeBytes = 4_096
        copy.derivedFrom = source.id
        copy.derivationKind = ArchivePromotion.derivationKind
        copy.archiveFixity = ArchiveFixity(digest: dA, verifiedAt: Date(), sizeBytes: 4_096)
        let m = model([source, copy])
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([copy], on: true, to: &picks, in: m) == 1)
        source.contentFixity = ContentFixity(digest: dB, byteCount: 4_096, stamp: FileIdentityStamp(device: 1, inode: 2, size: 4_096, mtimeNs: 9))
        #expect(FeaturedVideos.featured([source], in: picks, model: m) == [false])
        #expect(FeaturedVideos.apply([source], on: false, to: &picks, in: m) == 0)
        #expect(picks.count == 1 && picks.first?.fullDigest == dA)
    }

    /// Codex P1-1 (b): the pick carries digest A; its record now stores B.
    /// Unticking a separate copy of B is not an act on A's pick.
    @Test func cx_untickingACopyOfOtherBytesNeverRemovesThePick() {
        let dA = hex(0xA2), dB = hex(0xB2)
        let a = rec("cx_a.mov", digest: dA), other = rec("cx_other.mov", digest: dB)
        let m = model([a, other])
        var picks: [FeaturedVideo] = []
        #expect(FeaturedVideos.apply([a], on: true, to: &picks, in: m) == 1)
        a.contentFixity = ContentFixity(digest: dB, byteCount: 4_096, stamp: FileIdentityStamp(device: 1, inode: 2, size: 4_096, mtimeNs: 9))
        #expect(FeaturedVideos.featured([other], in: picks, model: m) == [false])
        #expect(FeaturedVideos.apply([other], on: false, to: &picks, in: m) == 0)
        #expect(picks.count == 1 && picks.first?.fullDigest == dA)
    }
}
