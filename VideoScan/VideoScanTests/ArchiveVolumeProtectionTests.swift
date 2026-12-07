// ArchiveVolumeProtectionTests.swift
//
// Rick, 2026-09-22: "the app should never offer to delete from
// FamilyArchive since it is almost read only except for dropping in
// videos, photos, promotions etc."
//
// Before this fix the bulk-verb choke point (`excludingMasterArchiveFiles`)
// protected only the Breen_Family_Archive TREE. Everything else on the
// same volume — MoviesExpansion, RecordingProjectArchives, Hallie,
// ancestry, loose scans at the volume root — could be offered and moved
// to the Trash by Delete Duplicates, Delete Confirmed Junk, ⌘⌫, Discard
// (Under Construction) and "Archived — what next?" → Move to Trash.
//
// Now the WHOLE volume that hosts the Master Archive is protected from
// every verb that removes files — and, since Rick's second ruling the
// same day ("For now we won't Remove anything from FamilyArchive"), from
// the catalog-only verbs too (Remove, Remove from Catalog, Tidy Catalog).
//
// Five dimensions (CLAUDE.md):
//   Logic     — every disk verb refuses a file at <volume>/MoviesExpansion
//   Scale     — the Delete Duplicates menu over 100k records stays in budget
//   Media     — n/a (no file is opened; the junk/prune paths use blobs)
//   Isolation — synthetic /Volumes paths, sandbox temp dirs, injected
//               UUID + mount-table probes (task-local, never global)
//   Sensor    — a source sensor pins every file-removal call site in the
//               app target to a reviewed list

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

// MARK: - Fixtures

@MainActor
private func record(_ path: String, group: UUID? = nil,
                    disposition: DuplicateDisposition = .none) -> VideoRecord {
    let r = VideoRecord()
    r.fullPath = path
    r.filename = (path as NSString).lastPathComponent
    r.directory = (path as NSString).deletingLastPathComponent
    r.sizeBytes = 1
    r.partialMD5 = "m"
    r.durationSeconds = 61
    if let group {
        r.duplicateGroupID = group
        r.duplicateDisposition = disposition
        r.duplicateConfidence = .high
    }
    return r
}

@MainActor
private func isolatedModel() -> VideoScanModel {
    let model = VideoScanModel()
    // Removed when the test ends (.scratchCleanup on the file's suites).
    let dir = (try? TestScratch.unique("test_archvol_"))
        ?? TestScratch.tempRoot.appendingPathComponent("test_archvol_\(UUID().uuidString)", isDirectory: true)
    model.catalogStore = CatalogStore(directory: dir)
    return model
}

/// "/Volumes/FamilyArchive" designated, no UUID recorded (the path is the
/// only identity — the tree-era default).
@MainActor
private func designateFamilyArchive(_ model: VideoScanModel, uuid: String? = nil,
                                    at volume: String = "/Volumes/FamilyArchive") {
    model.masterArchive = MasterArchiveDesignation(
        targetPath: volume, rootPath: volume + "/Breen_Family_Archive", volumeUUID: uuid)
}

private let onVolume = "/Volumes/FamilyArchive/MoviesExpansion/1994 Christmas.mov"
private let inTree = "/Volumes/FamilyArchive/Breen_Family_Archive/1990s/1994 Christmas.mov"
private let elsewhere = "/Volumes/CrucialX10/1994 Christmas.mov"
private let prefixTrap = "/Volumes/FamilyArchiveOld/1994 Christmas.mov"

@Suite("Archive volume protection — every disk verb", .serialized, .scratchCleanup)
@MainActor
struct ArchiveVolumeProtectionTests {

    // MARK: The choke point

    @Test func chokePointProtectsTheWholeArchiveVolume() {
        let model = isolatedModel()
        designateFamilyArchive(model)
        let recs = [record(onVolume), record(inTree), record(elsewhere), record(prefixTrap),
                    record("/Volumes/FamilyArchive/loose scan.tif"),
                    record("/Volumes/FamilyArchive/Hallie/voice.wav")]
        let kept = model.excludingMasterArchiveFiles(recs, verb: "Delete Confirmed Junk").map(\.fullPath)
        #expect(kept == [elsewhere, prefixTrap],
                "only files OFF the archive volume survive; '/Volumes/FamilyArchiveOld' is a different volume")
    }

    @Test func chokePointLogsTheVolumeLineAndKeepsTheTreeLine() async throws {
        let model = isolatedModel()
        designateFamilyArchive(model)
        _ = model.excludingMasterArchiveFiles([record(onVolume), record(inTree)], verb: "Delete Duplicates")
        try await Task.sleep(nanoseconds: 400_000_000)   // the console flushes every 0.15 s
        let text = model.dashboard.consoleLines.joined(separator: "\n")
        #expect(text.contains(VideoScanModel.masterArchiveRefusalLine(verb: "Delete Duplicates", count: 1)),
                "the tree file keeps its existing line (log format unchanged)")
        #expect(text.contains("Delete Duplicates: left 1 file(s) alone — they live on FamilyArchive, the Master Archive volume, which only archive actions may change."),
                "the new volume line names the volume — \(text)")
    }

    @Test func noDesignationLeavesEveryVerbUnchanged() {
        let model = isolatedModel()
        let recs = [record(onVolume), record(inTree), record(elsewhere)]
        #expect(model.excludingMasterArchiveFiles(recs, verb: "Delete Confirmed Junk").count == 3)
    }

    // MARK: Delete Duplicates — the menu, the selection, the per-file gate

    @Test func deleteDuplicatesMenuNeverListsTheArchiveVolumeSameVolumeMode() {
        let model = isolatedModel()
        designateFamilyArchive(model)
        let gA = UUID(), gB = UUID()
        model.records = [
            record("/Volumes/FamilyArchive/MoviesExpansion/a.mov", group: gA, disposition: .keep),
            record("/Volumes/FamilyArchive/MoviesExpansion/a copy.mov", group: gA, disposition: .extraCopy),
            record("/Volumes/CrucialX10/b.mov", group: gB, disposition: .keep),
            record("/Volumes/CrucialX10/b copy.mov", group: gB, disposition: .extraCopy),
        ]
        #expect(model.duplicateKeeperSettings.alsoCleanUpWorkingCopies == false)
        let menu = model.volumesWithDeletableDuplicates().map(\.path)
        #expect(menu == ["/Volumes/CrucialX10"], "FamilyArchive is never offered — \(menu)")
        #expect(model.duplicateDeletionSelection(onVolume: "/Volumes/FamilyArchive").targets.isEmpty,
                "and picking it anyway selects nothing")
    }

    @Test func deleteDuplicatesMenuNeverListsTheArchiveVolumeCrossVolumeMode() {
        let model = isolatedModel()
        designateFamilyArchive(model)
        let raid = CatalogScanTarget(searchPath: "/Volumes/Projects"); raid.isReachable = true
        let arch = CatalogScanTarget(searchPath: "/Volumes/FamilyArchive"); arch.isReachable = true
        model.scanTargets = [raid, arch]
        model.duplicateKeeperSettings.volumePrecedence = ["/Volumes/Projects", "/Volumes/FamilyArchive"]
        model.duplicateKeeperSettings.alsoCleanUpWorkingCopies = true
        let g = UUID()
        model.records = [
            record("/Volumes/Projects/a.mov", group: g, disposition: .keep),
            record("/Volumes/FamilyArchive/MoviesExpansion/a.mov", group: g, disposition: .extraCopy),
        ]
        #expect(model.volumesWithDeletableDuplicates().isEmpty)
        #expect(model.duplicateDeletionSelection(onVolume: "/Volumes/FamilyArchive").targets.isEmpty)
    }

    @Test func archiveVolumeFileStillServesAsTheKeeperForACopyElsewhere() {
        // Keeper side unchanged: protecting FamilyArchive's files never
        // stops them from being the surviving copy.
        let model = isolatedModel()
        designateFamilyArchive(model)
        let arch = CatalogScanTarget(searchPath: "/Volumes/FamilyArchive"); arch.isReachable = true
        let x10 = CatalogScanTarget(searchPath: "/Volumes/CrucialX10"); x10.isReachable = true
        model.scanTargets = [arch, x10]
        model.duplicateKeeperSettings.volumePrecedence = ["/Volumes/FamilyArchive", "/Volumes/CrucialX10"]
        model.duplicateKeeperSettings.alsoCleanUpWorkingCopies = true
        let g = UUID()
        let keeper = record("/Volumes/FamilyArchive/MoviesExpansion/a.mov", group: g, disposition: .keep)
        let extra = record("/Volumes/CrucialX10/a.mov", group: g, disposition: .extraCopy)
        model.records = [keeper, extra]
        let sel = model.duplicateDeletionSelection(onVolume: "/Volumes/CrucialX10")
        #expect(sel.targets.map(\.id) == [extra.id], "the X10 copy may go, its keeper on FamilyArchive stays — \(sel.skippedReasons)")
        #expect(model.volumesWithDeletableDuplicates().map(\.path) == ["/Volumes/CrucialX10"])
        #expect(model.bulkDeleteRefusal(keeper) == .archiveVolume, "…and the keeper itself is never deletable")
    }

    @Test func deleteDuplicatesRefusesAnArchiveVolumeFileAtDeleteTime() {
        // Planned BEFORE the designation (an old plan resumed, or the
        // archive designated mid-run): the per-file gate still refuses.
        let model = isolatedModel()
        let g = UUID()
        let keeper = record("/Volumes/FamilyArchive/MoviesExpansion/a.mov", group: g, disposition: .keep)
        let extra = record("/Volumes/FamilyArchive/MoviesExpansion/a copy.mov", group: g, disposition: .extraCopy)
        model.records = [keeper, extra]
        let entry = DeleteDuplicatesPlan.Entry(
            id: extra.id, path: extra.fullPath, filename: extra.filename, sizeBytes: 1,
            keeperID: keeper.id, keeperPath: keeper.fullPath, keeperFilename: keeper.filename,
            keeperStamp: nil)
        if case .authorized = model.authorizeDuplicateDeletion(entry: entry, volumePath: "/Volumes/FamilyArchive",
                                                               crossVolumeMode: false, stage: "before deletion") {
        } else {
            Issue.record("fixture: without a designation the pair is authorized")
        }
        designateFamilyArchive(model)
        switch model.authorizeDuplicateDeletion(entry: entry, volumePath: "/Volumes/FamilyArchive",
                                                crossVolumeMode: false, stage: "before deletion") {
        case .refuse(let note):
            #expect(note.contains("Master Archive"), "\(note)")
        default:
            Issue.record("an archive-volume file must be refused at delete time")
        }
    }

    // MARK: ⌘⌫, Discard, Delete Confirmed Junk

    @Test func trashShortcutPlanRefusesArchiveVolumeRows() {
        let model = isolatedModel()
        designateFamilyArchive(model)
        let a = record(onVolume), b = record(elsewhere)
        // Isolation (CLAUDE.md dimension 4): every drive is "connected".
        // With the real reachability probe, b (/Volumes/CrucialX10) was
        // refused .offlineVolume on any host without that drive — the
        // test passed on the M4 only because X10 happens to be mounted.
        // The archive predicate stays the model's real one.
        // ⌘⌫ selects catalog rows; since DECISIONS 2026-11-01 (contract) a
        // row the catalog does not hold is refused as changedInCatalog.
        model.records = [a, b]
        let plan = model.catalogTrashPlan(for: [a, b], isOffline: { _ in false })
        #expect(plan.refused.map(\.id) == [a.id])
        #expect(plan.refused.first?.reason == .masterArchive)
        #expect(plan.toTrash == [b.id])
    }

    @Test func trashShortcutPlanArchiveRefusalOutranksOffline() {
        // Poisoned state: every drive reads offline. The archive-volume
        // row must still be refused as .masterArchive (the stronger,
        // permanent reason), and the other row as .offlineVolume.
        let model = isolatedModel()
        designateFamilyArchive(model)
        let a = record(onVolume), b = record(elsewhere)
        model.records = [a, b]   // catalog rows (DECISIONS 2026-11-01 contract)
        let plan = model.catalogTrashPlan(for: [a, b], isOffline: { _ in true })
        #expect(plan.toTrash.isEmpty)
        #expect(plan.refused.map(\.reason) == [.masterArchive, .offlineVolume])
    }

    @Test func discardUnderConstructionLeavesArchiveVolumeFilesAlone() async {
        // The path does not exist, so even a regression trashes nothing
        // real; the record's state is what tells.
        let model = isolatedModel()
        designateFamilyArchive(model)
        let r = record("/Volumes/FamilyArchive/MoviesExpansion/test_archvol_missing_\(UUID().uuidString).mov")
        model.records = [r]
        #expect(await model.discardWorkbench([r]) == 0)
        #expect(r.purgedAt == nil, "the row stays active — nothing was discarded")
    }

    @Test func deleteConfirmedJunkLeavesArchiveVolumeFilesOnDisk() async throws {
        // Real files: the archive target is a sandbox folder (not under
        // /Volumes), so the protected region is that whole folder.
        let sb = try MasterArchiveTestSupport.makeSandbox("junk")
        defer { sb.cleanup() }
        let model = MasterArchiveTestSupport.makeModel(sb)
        try MasterArchiveTestSupport.initialize(model, in: sb)
        let expansion = sb.archiveVolume.appendingPathComponent("MoviesExpansion", isDirectory: true)
        try FileManager.default.createDirectory(at: expansion, withIntermediateDirectories: true)
        let protected = try MasterArchiveTestSupport.writeBlob(at: expansion.appendingPathComponent("test_keep.mov"), bytes: 1024, seed: 1)
        let loose = try MasterArchiveTestSupport.writeBlob(at: sb.archiveVolume.appendingPathComponent("test_loose.mov"), bytes: 1024, seed: 2)
        let control = try MasterArchiveTestSupport.writeBlob(at: sb.sources.appendingPathComponent("test_go.mov"), bytes: 1024, seed: 3)
        let recs = [protected, loose, control].map { MasterArchiveTestSupport.makeRecord(path: $0.path) }
        model.records = recs
        let result = await model.deleteConfirmedJunk(recs, mode: .permanent)
        #expect(result.succeeded == 1)
        #expect(FileManager.default.fileExists(atPath: protected.path))
        #expect(FileManager.default.fileExists(atPath: loose.path))
        #expect(!FileManager.default.fileExists(atPath: control.path))
        #expect(recs[0].purgedAt == nil && recs[1].purgedAt == nil)
    }

    // MARK: "Archived — what next?" → Move to Trash

    @Test func moveToTrashNeverOffersOrMovesAnArchiveVolumeCopy() async throws {
        let sb = try MasterArchiveTestSupport.makeSandbox("prune")
        defer { sb.cleanup() }
        let model = MasterArchiveTestSupport.makeModel(sb)
        model.mediaLedger = MediaLedger(directory: sb.root.appendingPathComponent("ledger", isDirectory: true))
        try MasterArchiveTestSupport.initialize(model, in: sb)
        let a = try MasterArchiveTestSupport.writeBlob(at: sb.sources.appendingPathComponent("test_prune_a.mov"),
                                                       bytes: 40 * 1024, seed: 7)
        let recA = MasterArchiveTestSupport.makeRecord(path: a.path, userDate: "1992")
        model.records = [recA]
        let job = try #require(await MasterArchiveTestSupport.promote(model, ids: [recA.id]))
        await job.completionTask?.value
        let archive = try #require(model.archivedCopy(of: recA))

        // A byte-identical copy on the archive VOLUME, outside the tree.
        let expansion = sb.archiveVolume.appendingPathComponent("MoviesExpansion", isDirectory: true)
        try FileManager.default.createDirectory(at: expansion, withIntermediateDirectories: true)
        let x = expansion.appendingPathComponent("test_prune_a.mov")
        try FileManager.default.copyItem(at: a, to: x)
        let recX = MasterArchiveTestSupport.makeRecord(path: x.path, userDate: "1992")
        let digest = try #require(archive.archiveFixity?.digest.lowercased())
        recX.contentFixity = ContentFixity.captured(path: x.path, digest: digest, byteCount: recX.sizeBytes)
        model.records.append(recX)
        let ids: Set<UUID> = [recA.id, recX.id]

        // FamilyArchive is never listed (2026-10-21 simple plan); the source is offered.
        let shown = await model.prunePlan(batch: ids, isOnline: { _ in true }).shown()
        #expect(!shown.items.flatMap(\.rows).contains { $0.id == recX.id }, "an archive-volume copy is never listed — \(shown)")
        #expect(shown.offeredIDs == [recA.id], "the source's copy still is")

        // Even when a caller insists (a stale sheet), nothing moves.
        var hooks = VideoScanModel.PruneVerifyHooks(shouldCancel: { false })
        hooks.removeFile = { try FileManager.default.removeItem(at: $0) }
        _ = await model.applyPrune(shown: shown, selected: [recX.id], batch: ids, batchID: "test-archvol", hooks: hooks)
        #expect(FileManager.default.fileExists(atPath: x.path))
        #expect(recX.purgedAt == nil)
    }

    // MARK: Scale — the menu stays O(records)

    @Test("100k-record Delete Duplicates menu stays within budget with an archive designated",
          .timeLimit(.minutes(1)))
    func menuScale100k() {
        let model = isolatedModel()
        designateFamilyArchive(model)
        let gArch = UUID(), gOther = UUID()
        var catalog: [VideoRecord] = []
        catalog.reserveCapacity(100_000)
        catalog.append(record("/Volumes/FamilyArchive/MoviesExpansion/keeper.mov", group: gArch, disposition: .keep))
        catalog.append(record("/Volumes/CrucialX9/keeper.mov", group: gOther, disposition: .keep))
        for i in 2..<100_000 {
            let onArch = i % 2 == 0
            catalog.append(record(onArch ? "/Volumes/FamilyArchive/MoviesExpansion/copy-\(i).mov"
                                         : "/Volumes/CrucialX9/copy-\(i).mov",
                                  group: onArch ? gArch : gOther, disposition: .extraCopy))
        }
        model.records = catalog
        let start = ContinuousClock.now
        let menu = model.volumesWithDeletableDuplicates()
        let elapsed = start.duration(to: .now)
        #expect(menu.map(\.path) == ["/Volumes/CrucialX9"])
        #expect(menu.first?.count == 49_999)
        #expect(elapsed < PerformanceLane.debugCeiling(.seconds(2)), "100k menu exceeded 2 s (scaled on a GitHub-hosted runner): \(elapsed)")
    }
}

// MARK: - Identity: UUID, remount, unresolvable designation

/// Injects the mount table and the volume-UUID probe for one scope
/// (task-local — never process-global; parallel suites cannot see it).
/// A path's UUID is its /Volumes root's (the real probe reads the file's
/// own volume the same way). Async since 2026-09-22: the snapshot is built
/// OFF the main thread, so identity tests await a forced rebuild inside the
/// probe scope — the task-local probes follow the awaited build.
@MainActor
private func withVolumes<T>(mounted: [String], uuids: [String: String],
                            _ body: () async throws -> T) async rethrows -> T {
    try await ArchiveVolumeProtection.$mountedVolumeRootsProbe.withValue({ mounted }) {
        try await MasterArchiveDesignation.$volumeUUIDProbe.withValue({ path in
            guard let root = ArchiveVolumeProtection.externalVolumeRoot(of: path) else { return "BOOT-UUID" }
            return uuids[root]
        }) {
            try await body()
        }
    }
}

@Suite("Archive volume protection — identity", .serialized, .scratchCleanup)
@MainActor
struct ArchiveVolumeProtectionIdentityTests {

    @Test func renamedMountIsStillProtectedByUUID() async {
        let model = isolatedModel()
        designateFamilyArchive(model, uuid: "UUID-ARCH")
        await withVolumes(mounted: ["/Volumes/FamilyArchive 1", "/Volumes/CrucialX10"],
                          uuids: ["/Volumes/FamilyArchive 1": "UUID-ARCH", "/Volumes/CrucialX10": "UUID-X10"]) {
            await model.refreshArchiveVolumeSnapshot(force: true)
            let recs = [record("/Volumes/FamilyArchive 1/MoviesExpansion/a.mov"),
                        record("/Volumes/FamilyArchive/MoviesExpansion/a.mov"),   // stale path: still refused
                        record("/Volumes/CrucialX10/a.mov"),
                        record("/Users/rickb/Movies/a.mov")]
            let kept = model.excludingMasterArchiveFiles(recs, verb: "Delete Duplicates").map(\.fullPath)
            #expect(kept == ["/Volumes/CrucialX10/a.mov", "/Users/rickb/Movies/a.mov"])
            let g = UUID()
            model.records = [record("/Volumes/FamilyArchive 1/x.mov", group: g, disposition: .keep),
                             record("/Volumes/FamilyArchive 1/x copy.mov", group: g, disposition: .extraCopy)]
            #expect(model.volumesWithDeletableDuplicates().isEmpty, "the renamed mount is never offered")
        }
    }

    @Test func unresolvableDesignationRefusesWhatItCannotProve() async {
        let model = isolatedModel()
        designateFamilyArchive(model, uuid: "UUID-ARCH")
        // The archive volume is NOT mounted anywhere.
        await withVolumes(mounted: ["/Volumes/CrucialX10", "/Volumes/NoUUID"],
                          uuids: ["/Volumes/CrucialX10": "UUID-X10"]) {
            let snap = await model.refreshArchiveVolumeSnapshot(force: true)
            #expect(snap == model.archiveVolumeProtection(), "the verbs read the cached build")
            #expect(snap?.isResolved == false)
            let x10 = record("/Volumes/CrucialX10/a.mov")          // proven another volume
            let noUUID = record("/Volumes/NoUUID/a.mov")           // cannot prove
            let gone = record("/Volumes/SomeOldDrive/a.mov")       // not mounted: cannot prove
            let boot = record("/Users/rickb/Movies/a.mov")         // boot disk is never the archive
            #expect(model.bulkDeleteRefusal(x10, volume: snap) == nil)
            #expect(model.bulkDeleteRefusal(noUUID, volume: snap) == .archiveVolumeUnprovable)
            #expect(model.bulkDeleteRefusal(gone, volume: snap) == .archiveVolumeUnprovable)
            #expect(model.bulkDeleteRefusal(boot, volume: snap) == nil)
            let kept = model.excludingMasterArchiveFiles([x10, noUUID, gone, boot], verb: "Delete Confirmed Junk")
            #expect(kept.map(\.id) == [x10.id, boot.id])
        }
    }

    @Test func resolvedByPathCostsOneProbeAndClearsOtherVolumes() {
        final class Counter: @unchecked Sendable { var n = 0 }
        let calls = Counter()
        let d = MasterArchiveDesignation(targetPath: "/Volumes/FamilyArchive",
                                         rootPath: "/Volumes/FamilyArchive/Breen_Family_Archive", volumeUUID: "U")
        let snap = ArchiveVolumeProtection.make(designation: d, mountedRoots: { Issue.record("no mount scan needed"); return [] },
                                                probe: { _ in calls.n += 1; return "U" })
        #expect(calls.n == 1)
        #expect(snap?.isResolved == true)
        #expect(snap?.verdict(forPath: "/Volumes/Anything/x.mov") == .clear)
        #expect(snap?.verdict(forPath: "/Volumes/FamilyArchive/x.mov") == .onArchiveVolume)
        #expect(snap?.verdict(forPath: "/Volumes/familyarchive/x.mov") == .onArchiveVolume, "case-insensitive, like the boot volume")
        #expect(snap?.verdict(forPath: "/Volumes/CrucialX10/../FamilyArchive/x.mov") == .onArchiveVolume, "'..' cannot smuggle it out")
    }

    @Test func removalTimeRecheckCatchesAVolumeMountedAfterTheSnapshot() throws {
        // Snapshot taken while the archive was offline and an unknown
        // mount looked "proven other"; at removal the file's own volume
        // reads back the archive's UUID.
        let d = MasterArchiveDesignation(targetPath: "/Volumes/FamilyArchive",
                                         rootPath: "/Volumes/FamilyArchive/Breen_Family_Archive", volumeUUID: "U")
        let snap = ArchiveVolumeProtection.make(designation: d, mountedRoots: { ["/Volumes/Other"] },
                                                probe: { $0.hasPrefix("/Volumes/Other") ? "O" : nil })
        let s = try #require(snap)
        #expect(s.verdict(forPath: "/Volumes/Other/a.mov") == .clear)
        #expect(s.verdictAtRemoval(path: "/Volumes/Other/a.mov", probe: { _ in "U" }) == .onArchiveVolume)
        #expect(s.verdictAtRemoval(path: "/Volumes/Other/a.mov", probe: { _ in "O" }) == .clear)
    }

    @Test func bootDiskArchiveProtectsItsFolderNotTheWholeBootDisk() {
        let d = MasterArchiveDesignation(targetPath: "/Users/rickb/ArchiveHere",
                                         rootPath: "/Users/rickb/ArchiveHere/Breen_Family_Archive", volumeUUID: "BOOT")
        let s = ArchiveVolumeProtection.make(designation: d, mountedRoots: { [] }, probe: { _ in "BOOT" })
        #expect(s?.verdict(forPath: "/Users/rickb/ArchiveHere/MoviesExpansion/a.mov") == .onArchiveVolume)
        #expect(s?.verdict(forPath: "/Users/rickb/Movies/a.mov") == .clear)
        #expect(s?.verdictAtRemoval(path: "/Users/rickb/Movies/a.mov", probe: { _ in "BOOT" }) == .clear,
                "the shared boot UUID must not protect the whole boot disk")
        #expect(s?.verdict(forPath: "/Users/rickb/ArchiveHereToo/a.mov") == .clear, "component-wise, not a string prefix")
    }

    /// Reversed by Rick's ruling, 2026-09-22: "For now we won't Remove
    /// anything from FamilyArchive." Remove from Catalog used to keep the
    /// tree-only rule (it never touches the disk); now the whole volume is
    /// refused to it too. See CatalogRemovalArchiveVolumeTests.
    @Test func catalogRemovalVerbsRefuseTheWholeArchiveVolume() {
        let model = isolatedModel()
        designateFamilyArchive(model)
        let vol = record(onVolume), tree = record(inTree), other = record(elsewhere)
        model.records = [vol, tree, other]
        #expect(model.purgeRecords(ids: [vol.id, tree.id, other.id]) == 1)
        #expect(vol.purgedAt == nil && tree.purgedAt == nil, "the volume and the tree both stay")
        #expect(other.purgedAt != nil)
    }

    @Test func junkEngineReChecksTheFilesOwnVolumeAtTheMomentOfRemoval() async throws {
        // The plan-time snapshot says "clear" (a boot-disk path, archive
        // offline); at the moment of removal the file's OWN volume reads
        // back the archive's UUID — as if FamilyArchive had been mounted
        // there since. The engine must refuse, name it, and move nothing.
        let dir = try TestScratch.unique("test_archvol_removal_")   // removed when the test ends
        let file = dir.appendingPathComponent("test_keep.mov")
        FileManager.default.createFile(atPath: file.path, contents: Data([1, 2, 3]))
        let model = isolatedModel()
        designateFamilyArchive(model, uuid: "UUID-ARCH")
        let r = record(file.path)
        model.records = [r]
        let dirPath = dir.path
        let result = await ArchiveVolumeProtection.$mountedVolumeRootsProbe.withValue({ [] }) {
            await MasterArchiveDesignation.$volumeUUIDProbe.withValue({ path in
                path.hasPrefix(dirPath) ? "UUID-ARCH" : nil
            }) {
                #expect(model.bulkDeleteRefusal(r) == nil, "fixture: plan time says clear")
                return await model.deleteConfirmedJunk([r], mode: .permanent)
            }
        }
        #expect(result.succeeded == 0)
        #expect(result.refused.count == 1)
        #expect(result.refused.first?.reason.contains("Master Archive volume") == true, "\(result.refused)")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(r.purgedAt == nil)
    }
}

// MARK: - Sensor: every file-removal call site is reviewed

@Suite("Archive volume protection — source sensor", .scratchCleanup)
struct ArchiveVolumeProtectionSourceSensor {

    /// The reviewed inventory (2026-09-22) of file-removal primitives —
    /// `trashItem(` / `removeItem(` / `unlink(` / `unlinkat(` /
    /// `removefile(` outside comment lines — per source file. Everything
    /// here removes the app's OWN files (partials, temp dirs, caches,
    /// staging, POI data, derivative outputs, archive-internal partials)
    /// EXCEPT the three that remove CATALOG files, each pinned below to
    /// the one bulk-delete rule:
    ///   VideoScanModel+JunkDelete.swift  (Junk, ⌘⌫, row Delete File,
    ///                                     Move to Trash) — choke point +
    ///                                     removal-time volume re-check
    ///   VideoScanModel+Workbench.swift   (Discard) — choke point
    ///   SignatureVerification.swift      (Delete Duplicates) — behind
    ///                                     authorizeDuplicateDeletion + the
    ///                                     removal-time volume re-check
    /// and one that may Trash a file the USER chose to replace:
    ///   DerivativeOutputPublish.swift    (Transcode "Replace") — only
    ///                                     after the new output exists, only
    ///                                     to the Trash, never on the archive
    ///                                     volume (bulkDeleteRefusal + UUID)
    /// Counts are EXACT (2026-09-22 follow-up): a site that disappears must
    /// be taken off the list too, so the list never silently grows slack
    /// that a new, unreviewed site could hide in.
    /// A NEW call site, or more of them in a file, fails here: if it can
    /// remove a catalog record's file, route it through
    /// `excludingMasterArchiveFiles` / `bulkDeleteRefusal` first; then
    /// update this list.
    static let reviewed: [String: Int] = [
        "VideoScan/People/AdaFaceEngine.swift": 1, "VideoScan/People/ArcFaceEngine.swift": 1,
        "VideoScan/ArchiveAngel/Prepare/ArchiveAngelJob.swift": 1, "VideoScan/ArchiveAngel/Prepare/ArchiveAngelPlan.swift": 2,
        // ArchivePromoteEngine 3 → 4 (codex 2026-10-02 #4, 1ab2274f): + removeCreatedDirectories —
        // unlinkat(AT_REMOVEDIR) (EMPTY dirs only; a file or symlink is ENOTDIR) of the folders
        // THIS copyVerifyPublish call mkdirat'ed (reported only on mkdirat == 0), re-walked
        // O_NOFOLLOW from the root, deepest first, only on .sourceChangedDuringCopy after the
        // partial is gone. Pre-existing folders and anything another writer put there survive.
        // The other three: this run's own .partial (removeContainedPartial; the publish defer)
        // and the just-published name when the parent-dir fsync fails.
        "VideoScan/Archive/ArchivePromoteEngine.swift": 4, "VideoScan/Media/AudioTranscriber.swift": 1,
        // NEW 1 (codex 2026-10-02 #4, moved here by ff6b0764): ArchivePromoteJournal.retract unlinks
        // 00_Index/.promote_journal.jsonl ONLY when this run's appendRetractable created it AND it
        // still holds exactly that one line, byte for byte — under ArchiveIndexLock. Index data
        // that this run wrote, never media.
        "VideoScan/Archive/ArchivePromoteJournal.swift": 1,
        "VideoScan/Archive/ArchiveIndexRename.swift": 3,   // 2026-09-25: only 00_Index/.rename_backups/<stamp> folders (refused-rename cleanup + keep-newest-20 prune) — never media or index files. 2026-09-27 (codex review of GH #204): +1 `abandon` — a backup folder THIS process just claimed and failed to finish; prune now removes only real dirs carrying our complete marker. 2026-09-27 (codex re-review #1): −2 — the refused-rename cleanup removes only its own folder, under the lock, and never the `.rename_backups/` folder itself
        // BundleExporter 1 → 2 (10/19): + its own half-made backup bundle folder on failure.
        // CatalogBackupSeal / CatalogViewerSnapshot (10/19): each its own VACUUM INTO temp file,
        // consumed by the rename on success — app data, never a catalog record's media.
        "VideoScan/MediaOps/BalanceAudioJob.swift": 1, "VideoScan/App/BundleExporter.swift": 2,
        "VideoScan/Catalog/CatalogBackupSeal.swift": 1, "VideoScan/Catalog/CatalogViewerSnapshot.swift": 1,
        // CatalogBackupRestore (GH #343): its own .restore-<uuid> work folder beside catalog.sqlite
        // (the staged backup copy; prefix-checked before the call). The safety copy of the catalog
        // reaches the Trash through MediaTrash.move, never this call.
        "VideoScan/Catalog/CatalogBackupRestore.swift": 1,
        "VideoScan/App/BundleImporter.swift": 2, "VideoScan/Media/CaptionRunner.swift": 2,
        // CatalogSync 3, re-reviewed (GH #564 Codex round): the viewer swap no longer deletes
        // .sync-previous up front or the staging dir at the end. Now: the OLDER .sync-previous,
        // only after the new one is in place; the staging dir when it holds ONLY data rsync'd from
        // the master (failed/refused sync, clean rollback — round 3); and the master's own
        // external-sources file.
        // Recovery folders are never removed automatically (Codex round 2).
        "VideoScan/Catalog/CatalogStore.swift": 1, "VideoScan/Catalog/CatalogSync.swift": 3,
        "VideoScan/Catalog/CatalogWriteError.swift": 1, "VideoScan/MediaOps/CleanupJob.swift": 4,
        // CombineOutputPublish.swift: 2 → 1 (fix/one-partial-registry,
        // 2026-09-22) → 0 (codex #1642, 2026-09-23): the placeholder
        // fallback and its unlink are gone; the no-clobber rename lives in
        // ExclusivePublish (PartialFileNaming.swift) and removePartial
        // delegates to PartialFileNaming.remove.
        "VideoScan/FamilyTree/CouplePortrait.swift": 2,
        // DerivativeOutputPublish 1 → 0 (GH #143): its Replace now reaches
        // the one Trash call, MediaTrash.move (below).
        "VideoScan/FamilyTree/FamilyAssetStore.swift": 2,
        "VideoScan/FamilyTree/FamilySearchPullCoordinator.swift": 6, "VideoScan/People/FindPersonJob.swift": 1,
        // Person refresh makes and frees its own per-launch temp scratch folder by identity
        // (unlinkat relative to verified descriptors; codex closing P1, 2026-11-24). Never a
        // catalog record's file: the tool's answer in the temp dir.
        "VideoScan/FamilyTree/PersonRefreshLaunchScratch.swift": 7,
        "VideoScan/Hallie/Voice/HallieNeuralSpeech.swift": 7, "VideoScan/Hallie/HalliePhotoImport.swift": 1,
        "VideoScan/Hallie/Voice/HalliePronunciationLexicon.swift": 1, "VideoScan/Hallie/Web/HallieWebPoster.swift": 3,
        "VideoScan/Hallie/Web/HallieWebProxy.swift": 3, "VideoScan/People/IdentifyFamilyModel.swift": 1,
        "VideoScan/Media/MediaPersonLinks.swift": 1,   // a method named unlink(personID:) — no file
        // NEW 1 (fix/one-partial-registry, 2026-09-22): the ONE removal of
        // `<stem>.<8 hex>.vs-partial.<ext>` files — unlink(2), so a directory
        // is refused (QA 3) — behind remove()'s is-a-partial name guard AND
        // its is-not-protected guard; used by Combine + Transcode for this
        // run's own partial and by the one stale sweep (not live, not
        // protected, regular file, > 24 h, each removal logged with size +
        // job). Never a final.
        // 1 → 3 (codex #1642, 2026-09-23):
        //  - dropProtectionMarker: unlinks `<partial>.keep` — the app's own
        //    marker, derived from a checked partial name — only AFTER the
        //    output was moved off the pattern (it protects nothing then);
        //  - ExclusivePublish.publishByLink: after link(2) gave OUR file its
        //    published name, drops the old partial name — only while lstat
        //    shows the same dev+ino (the data stays under the new name).
        "VideoScan/MediaOps/PartialFileNaming.swift": 3,
        "VideoScan/People/POIProfileFileStore.swift": 2, "VideoScan/People/POIStorage.swift": 1,
        "VideoScan/Media/PerceptualFingerprinter.swift": 1, "VideoScan/People/PersonEditSheet.swift": 1,
        "VideoScan/People/PersonFinderCompilation.swift": 7, "VideoScan/MediaOps/RebuildAudioJob.swift": 1,
        "VideoScan/People/RecipeGenderAgeGate.swift": 1,
        // ReformatJob.swift: 8 → 5 (2026-09-22): the output-name pre-delete,
        // the replacing publish and the delete-on-collision are gone.
        // 5 → 0 (fix/mfo-jobs-n1014, 10/7 codex batch): Reformat now
        // reserves an O_EXCL `.vs-partial` and removes it ONLY through
        // PartialFileNaming.remove (name-guarded, logged) — no direct call.
        // FootageSpectrumHelper 1 (2026-10-03, Compare Footage trial): the
        // 14-day prune of its own run folders under
        // ~/Library/Caches/VideoScan/spectrum/runs (UUID-named, canonical
        // parent re-checked) — app cache, never a catalog record's file.
        "VideoScan/MediaOps/FootageSpectrumHelper.swift": 1,
        // Family groups (2026-10-04, People tab). App-owned files only, never a
        // catalog record's file:
        //  - FamilyGroup.swift 2: moveToTrash Trashes the family's own
        //    POI/Families/<UUID>.json and its photo (photoURL is pinned to
        //    '<UUID>-photo.jpg', never a symlink — codex 10/4 P1-2).
        //  - FamilyEditSheet.swift 1: removes the temp copy it wrote from
        //    Apple Photos data (NSTemporaryDirectory, UUID-named).
        "VideoScan/People/FamilyGroup.swift": 2, "VideoScan/People/FamilyEditSheet.swift": 1,
        "VideoScan/MediaOps/RelocateEngine.swift": 1, "VideoScan/MediaOps/RescueFileCopier.swift": 3,
        "VideoScan/Media/ReviewThumbnailRenderer.swift": 1, "VideoScan/Volumes/ScanCheckpoint.swift": 1,
        "VideoScan/Volumes/ScanJobsStorage.swift": 2,   // SignatureVerification 1 → 0: Trash only (codex r1 F1)
        // Volume rescue 0 → 1 (2026-11-21) → 2 (Codex GH #501 r1 #1/#2):
        // RsyncStaging's two dirfd-relative unlinkat calls — the app's OWN
        // staged copy in `.videoscan-partial` (a regular file, reached
        // through the staging folder opened O_NOFOLLOW) after the final
        // name was found taken at the publish, and that folder itself with
        // AT_REMOVEDIR (empty only). Never a final name, never a catalog
        // record's file — a rescue never replaces or removes what is at a
        // destination name.
        "VideoScan/Volumes/VolumeCompare.swift": 2,
        // GH #143: THE one Trash call. Every media Trash door reaches it —
        // the engine's disk turn (Junk, ⌘⌫, Prune, Discard), Delete
        // Duplicates' quarantine step (DeleteDuplicatesJob.moveToTrash and
        // SignatureVerification's default — both 1 → 0 here), and
        // DerivativeOutputPublish's Replace — each behind its own gates. A
        // scratch folder under a test host.
        "VideoScan/MediaOps/MediaTrash.swift": 1,
        // 7 → 4 (2026-09-22): no pre-delete of the output name or of a
        // fixed-name partial. 4 → 0 (fix/one-partial-registry, same day):
        // this run's own reserved partial is removed through
        // PartialFileNaming.remove (name-guarded, logged, releases the
        // reservation) — see PartialRegistryCrossJobTests.
        "VideoScan/MediaOps/TrimJob.swift": 1,
        // 3 → 1 (2026-09-22, fix/combine-never-overwrites): the final-name
        // removals on failure / verify failure are gone (partials go through
        // CombineOutputPublish.removePartial); the one left removes this
        // pair's own freshly created `VS_<uuid>` staging dir.
        "VideoScan/MediaOps/VideoScanModel+Combine.swift": 1,
        // 2 → 1 (codex delete-engines F1, 2026-10-09): trashItem only; 1 → 0
        // (GH #143): the move is MediaTrash.move.
        // Workbench Discard 1 → 0 (GH #143): a door onto deleteConfirmedJunk.
        "VideoScan/Media/VideoScanModel+ProbeEngine.swift": 1,
        "VideoScanCore/AtomicFilePublish.swift": 2,
        // CyberBrainWriter.swift → CyberBrainWriter+Persistence.swift (7b919780, 2026-10-07):
        // the same 3 calls moved verbatim with the writer split — the temp file after a
        // failed write, the probe root, and a stale lock — none touches media.
        "VideoScanCore/CyberBrainWriter+Persistence.swift": 3,
        "VideoScanCore/FFmpegFrameRip.swift": 1, "VideoScanCore/FamilyGraphCompiledStore.swift": 5,
        "VideoScanCore/PreviewDiskCache.swift": 4,
    ]

    /// A second family of ways to make a file disappear, each with a
    /// reviewed reason per site (2026-09-22 follow-up, QA MINOR 4).
    struct Reviewed { let count: Int; let reason: String }

    /// `moveItem(` on a line that names a trash folder — a hand-rolled
    /// "delete" that the removal regex above cannot see.
    static let reviewedTrashMoves: [String: Reviewed] = [
        "VideoScan/App/BundleImporter.swift": Reviewed(count: 1, reason:
            "a POI bundle import moves the EXISTING POI folder aside into the POI trash dir (never rm -rf) before swapping the new one in; POI data under App Support, never catalog media"),
        "VideoScan/People/POIStorage.swift": Reviewed(count: 1, reason:
            "restores a POI folder FROM the POI trash (the undo direction); POI data under App Support, not media"),
    ]

    /// `NSWorkspace.recycle(` — none today.
    static let reviewedRecycles: [String: Reviewed] = [:]

    /// `rename(` / `renameat(` (or `renamex_np` / `renameatx_np` without
    /// RENAME_EXCL): these REPLACE whatever is at the destination.
    /// `RENAME_EXCL` renames are no-clobber and are not counted.
    static let reviewedClobberingRenames: [String: Reviewed] = [
        // CombineOutputPublish.swift: 1 → 0 (codex #1642, 2026-09-23). Its
        // placeholder fallback rename(2)d after an lstat check — a second
        // writer in that window was overwritten. No publish path renames
        // over anything now: ExclusivePublish uses RENAME_EXCL, link(2), or
        // refuses.
        "VideoScan/Archive/MediaLedger.swift": Reviewed(count: 1, reason:
            "publishes the ledger's own index mirror from its own partial (dirfd-relative); app data"),
        "VideoScan/Catalog/CatalogSync.swift": Reviewed(count: 1, reason:
            "GH #564: the viewer sync swap's DIRECTORY moves within its read-only mirror under App Support; rename(2) replaces at most an EMPTY dir a People reader re-created (non-empty is ENOTEMPTY → rollback); files go no-clobber (RENAME_EXCL); never media, never the archive, never RENAME_SWAP"),
        "VideoScan/People/POIStorage.swift": Reviewed(count: 1, reason:
            "swaps a POI folder symlink to a fresh temp link; the link is app data, the target is untouched"),
        // RescueFileCopier 1 → 0 (2026-11-21, rule 2): the "repair a
        // known-incomplete earlier copy" rename is GONE — a wrong-size file at
        // a destination name may be another volume's file; it is refused,
        // never replaced. The copier publishes only with RENAME_EXCL.
        "VideoScanCore/AtomicFilePublish.swift": Reviewed(count: 1, reason:
            "the app-wide atomic save for sidecars/stores (never RENAME_SWAP); callers publish app data, not catalogued media"),
        "VideoScanCore/CyberBrainWriter+Persistence.swift": Reviewed(count: 1, reason:
            "publishes CyberBrain's own knowledge file from its temp; app data (moved from CyberBrainWriter.swift with the 7b919780 split)"),
    ]

    /// No-clobber renames (`renamex_np` / `renameatx_np` WITH RENAME_EXCL)
    /// — never replace anything, so the clobbering scan above skips them;
    /// but they MOVE files, and a move inside the Master Archive tree is an
    /// archive write. Inventoried since Refile (2026-09-27) so a new mover
    /// cannot appear unreviewed. Refile's two are the ONE audited exception
    /// (ArchiveRefileAuthorization) — see ArchiveUpdateSensorTests.
    static let reviewedNoClobberRenames: [String: Reviewed] = [
        "VideoScan/Archive/ArchivePromoteEngine.swift": Reviewed(count: 1, reason:
            "Promote's publish: its own verified `.partial` → the final archive name, dirfd-relative; ADDS a file, never replaces"),
        "VideoScan/Archive/ArchiveRefile.swift": Reviewed(count: 2, reason:
            "Update… / Refile engine (Rick 2026-09-27): the ONE in-archive move — same volume, dirfd-relative, only while holding an ArchiveRefileAuthorization that covers exactly this move — and its rename BACK on any failure"),
        "VideoScan/MediaOps/PartialFileNaming.swift": Reviewed(count: 1, reason:
            "ExclusivePublish: a job's own `.vs-partial` → its final output name (Combine / Transcode / Reformat), outside the archive"),
        "VideoScan/People/POIStorage.swift": Reviewed(count: 2, reason:
            "POI folder moves under App Support (never media)"),
        "VideoScan/Catalog/CatalogSync.swift": Reviewed(count: 1, reason:
            "GH #564: the viewer sync swap's file moves within its read-only mirror under App Support; a taken name is refused (rollback), never replaced"),
        "VideoScan/App/CatalogRescueApply.swift": Reviewed(count: 1, reason:
            "GH #520: an applied quit rescue copy (catalog.recovery-*.json beside the catalog, App Support, never media) → catalog.applied-recovery-*.json; a taken name is refused, never replaced"),
        "VideoScan/MediaOps/RescueFileCopier.swift": Reviewed(count: 1, reason:
            "a verified rescue partial → a FREE destination name; its ONLY publish — a taken name is refused, never replaced (2026-11-21)"),
        "VideoScan/Volumes/VolumeCompare.swift": Reviewed(count: 1, reason:
            "rsync rescue's ONLY publish (RsyncStaging.publish): its own size-checked staged copy in `.videoscan-partial` → the destination name, dirfd-relative; EEXIST is refused, never replaced (Codex GH #501 r1 #2)"),
        // NEW (10/7 codex batch: fix/family-writes-n1012 added the helper;
        // fix/p1-relocate-witness-and-rulings had a private copy in
        // FamilyIdentityDecisions, now delegating here — one site, not two).
        "VideoScanCore/DamagedFileSetAside.swift": Reviewed(count: 1, reason:
            "moves an UNREADABLE hand-curated app file (photo not-of sidecar, identity rulings) aside to `<name>.damaged-<stamp>` beside itself before a rewrite — RENAME_EXCL, never replaces; family app data under App Support, never catalogued media or the archive"),
    ]

    /// `"-y"` — ffmpeg's "overwrite the output without asking".
    static let reviewedFFmpegOverwrites: [String: Reviewed] = [
        "VideoScan/MediaOps/Repair/MediaRepairCommand.swift": Reviewed(count: 1, reason: "remux writes only this run's reserved O_EXCL .vs-partial (MediaRepairPartial); published via ExclusivePublish, no-clobber"),
        "VideoScan/MediaOps/Repair/MediaRepairRecipe.swift": Reviewed(count: 1, reason: "Repair Now's one pass writes only this run's reserved O_EXCL .vs-partial; published via ExclusivePublish, no-clobber"),
        "VideoScan/MediaOps/Repair/MediaRepairAdvice.swift": Reviewed(count: 1, reason: "not an ffmpeg call: filters -y OUT of the human-readable command shown in the Repair sheet"),
        "VideoScan/MediaOps/BalanceAudioJob.swift": Reviewed(count: 1, reason: "writes its own .vs-partial; published with a non-clobbering moveItem + re-uniquify"),
        "VideoScan/Media/CaptionRunner.swift": Reviewed(count: 1, reason: "a frame PNG in its own temp folder"),
        "VideoScan/MediaOps/CleanupFFmpegEngine.swift": Reviewed(count: 1, reason: "renders into the job's scratch dir; CleanupJob publishes non-clobbering"),
        "VideoScan/MediaOps/CombineEngine.swift": Reviewed(count: 1, reason:
            "writes ONLY this run's O_EXCL-reserved `<stem>.<8 hex>.vs-partial.mov` (runMuxAndVerify passes partialURL, never the final name); -y just lets ffmpeg open the 0-byte reservation. Published by CombineOutputPublish with RENAME_EXCL (fix/combine-never-overwrites, 2026-09-22)"),
        "VideoScan/Hallie/Web/HallieWebPoster.swift": Reviewed(count: 1, reason: "poster frame in Hallie's own cache"),
        "VideoScan/Hallie/Web/HallieWebProxy.swift": Reviewed(count: 1, reason: "proxy clip in Hallie's own cache"),
        "VideoScan/Media/PerceptualFingerprinter.swift": Reviewed(count: 1, reason: "its own temp output"),
        "VideoScan/People/PersonFinderCompilation.swift": Reviewed(count: 3, reason: "clips / concat / chapters in the compilation's own output folder, named by the job"),
        "VideoScan/MediaOps/RebuildAudioJob.swift": Reviewed(count: 1, reason: "writes its own .vs-partial; published with a non-clobbering moveItem + re-uniquify"),
        "VideoScan/MediaOps/ReformatJob.swift": Reviewed(count: 1, reason: "writes its own timestamped .vs-partial; published with RENAME_EXCL"),
        "VideoScan/Media/ReviewThumbnailRenderer.swift": Reviewed(count: 1, reason: "a thumbnail PNG in its own temp"),
        "VideoScan/MediaOps/TranscodeJob+Args.swift": Reviewed(count: 3, reason: "writes ONLY this run's O_EXCL-reserved `<stem>.<8 hex>.vs-partial.<ext>` (TranscodeJob passes the reserved partialPath, never the final name); -y just lets ffmpeg open the 0-byte reservation. Published by DerivativeOutputPublish with RENAME_EXCL (fix/one-partial-registry, 2026-09-22)"),
        "VideoScan/MediaOps/TrimEngine.swift": Reviewed(count: 1, reason: "writes its own partial; TrimJob publishes non-clobbering"),
        "VideoScanCore/FFmpegFrameRip.swift": Reviewed(count: 1, reason: "a frame PNG in its own temp"),
    ]

    private static var projectDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// `text` without its comment lines (so an explainer mentioning a call
    /// is not the call).
    private static func codeOnly(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// Per-file match counts over non-comment lines. `stripStrings` blanks
    /// string literals first, so a log message saying "rename(2) failed"
    /// is not a call.
    private static func scan(_ pattern: String, stripStrings: Bool,
                             lineFilter: (String) -> Bool = { _ in true }) throws -> [String: Int] {
        let regex = try NSRegularExpression(pattern: pattern)
        let literal = try NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
        var found: [String: Int] = [:]
        // The app source root is walked RECURSIVELY (2026-09-22): the
        // Archive Angel moved into VideoScan/ArchiveAngel/<stage>/ and
        // VideoScan/ModelsUI/ was never scanned at all — a one-level scan
        // is blind to any subfolder. Keys are paths under the root
        // ("VideoScan/ArchiveAngel/Prepare/ArchiveAngelJob.swift").
        let dirs = [("VideoScan", "VideoScan", true),
                    ("VideoScanCore", "VideoScanCore/Sources/VideoScanCore", false)]
        for (label, rel, recursive) in dirs {
            let dir = projectDir.appendingPathComponent(rel)
            let names = try (recursive
                ? (FileManager.default.subpathsOfDirectory(atPath: dir.path))
                : FileManager.default.contentsOfDirectory(atPath: dir.path)).filter { $0.hasSuffix(".swift") }
            for name in names {
                let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                var n = 0
                for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                    var s = String(line)
                    if stripStrings {
                        s = literal.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                                             withTemplate: "\"\"")
                    }
                    guard lineFilter(s) else { continue }
                    n += regex.numberOfMatches(in: s, range: NSRange(s.startIndex..., in: s))
                }
                if n > 0 { found["\(label)/\(name)"] = n }
            }
        }
        return found
    }

    /// Exact equality both ways: every found site is reviewed at its
    /// count, and every reviewed file still has exactly that many.
    private static func expectExact(_ found: [String: Int], _ reviewed: [String: Int], what: String) {
        for file in Set(found.keys).union(reviewed.keys).sorted() {
            let n = found[file] ?? 0, pinned = reviewed[file] ?? 0
            #expect(n == pinned,
                    "\(file) has \(n) \(what) call(s), reviewed \(pinned). If it can remove or replace a catalog record's file, route it through excludingMasterArchiveFiles / bulkDeleteRefusal (the Master Archive volume rule), then update ArchiveVolumeProtectionSourceSensor with the count AND the reason.")
        }
    }

    @Test func noUnreviewedFileRemovalCallSite() throws {
        let found = try Self.scan(#"\b(trashItem|removeItem|unlink|unlinkat|removefile)\("#, stripStrings: false)
        #expect(found.count >= 40, "the scan found the sources — \(found.count) files")
        Self.expectExact(found, Self.reviewed, what: "file-removal")
    }

    @Test func noUnreviewedMoveIntoATrashFolder() throws {
        let found = try Self.scan(#"\bmoveItem\("#, stripStrings: true,
                                  lineFilter: { $0.lowercased().contains("trash") })
        Self.expectExact(found, Self.reviewedTrashMoves.mapValues(\.count), what: "move-into-trash")
    }

    @Test func noUnreviewedWorkspaceRecycle() throws {
        let found = try Self.scan(#"\brecycle\("#, stripStrings: true)
        Self.expectExact(found, Self.reviewedRecycles.mapValues(\.count), what: "NSWorkspace.recycle")
    }

    @Test func noUnreviewedClobberingRename() throws {
        let found = try Self.scan(#"\b(rename|renameat|renamex_np|renameatx_np)\("#, stripStrings: true,
                                  lineFilter: { !$0.contains("RENAME_EXCL") })
        #expect(!found.isEmpty, "the scan sees the known rename(2) sites")
        Self.expectExact(found, Self.reviewedClobberingRenames.mapValues(\.count), what: "clobbering rename")
    }

    @Test func noUnreviewedNoClobberRename() throws {
        let found = try Self.scan(#"\b(renamex_np|renameatx_np)\("#, stripStrings: true,
                                  lineFilter: { $0.contains("RENAME_EXCL") })
        Self.expectExact(found, Self.reviewedNoClobberRenames.mapValues(\.count), what: "no-clobber rename")
    }

    @Test func noUnreviewedFFmpegOverwriteFlag() throws {
        let found = try Self.scan(#""-y""#, stripStrings: false)
        #expect(found.count >= 10, "the scan sees the known ffmpeg -y sites — \(found.count)")
        Self.expectExact(found, Self.reviewedFFmpegOverwrites.mapValues(\.count), what: "ffmpeg -y")
    }

    @Test func everyReviewedEntryHasAReason() {
        let all = [Self.reviewedTrashMoves, Self.reviewedRecycles,
                   Self.reviewedClobberingRenames, Self.reviewedFFmpegOverwrites,
                   Self.reviewedNoClobberRenames]
        for table in all {
            for (file, entry) in table {
                #expect(entry.count >= 1 && entry.reason.count >= 10, "\(file): a reviewed entry needs a count and a reason")
            }
        }
    }

    @Test func theCatalogFileRemoversGoThroughTheOneRule() throws {
        let junk = try SourceTree.appSource(named: "VideoScanModel+JunkDelete.swift")
        // 2026-10-09: the choke point's excluded files become named holds
        // (one outcome per requested file), so the call is wrapped.
        // GH #143: one engine for every Trash door; the gate speaks with the
        // door's verb ("Delete Confirmed Junk", or "Discard" for Workbench).
        // 2026-10-12 (Cleanup, Rick's option b): only the per-run
        // FamilyArchive-junk tick box's rows skip the batch gate's
        // archive-volume half; every other row still goes through it.
        #expect(junk.contains("var mayGo = Set(excludingMasterArchiveFiles(requested.filter { !waived.contains(ObjectIdentifier($0)) },"))
        #expect(junk.contains("junkDeletionPreflight(requested, verb: reason.doorVerb, guard: fileGuard)"))
        #expect(junk.contains("archiveVolume.verdictAtRemoval(path: path, probe: uuidProbe)"),
                "the removal-time re-check sits in the detached pass")
        let bench = try SourceTree.appSource(named: "VideoScanModel+Workbench.swift")
        #expect(bench.contains("await deleteConfirmedJunk(requested, mode: .toTrash, reason: .workbench, guard: fileGuard)"))
        // 2026-10-12: the door verb is a table (Discard, Cleanup); every
        // other door still speaks as Delete Confirmed Junk.
        #expect(try SourceTree.appSource(named: "VideoScanModel+RemovalMarker.swift")
                    .contains("var doorVerb: String { Self.doorVerbs[self] ?? \"Delete Confirmed Junk\" }"))
        let dups = try SourceTree.appSource(named: "VideoScanModel+Duplicates.swift")
        #expect(dups.contains("switch bulkDeleteRefusal(rec, volume: archiveVolume)"),
                "authorizeDuplicateDeletion asks the one rule live")
        #expect(dups.contains("var targets = excludingMasterArchiveFiles(selection.targets, verb: \"Delete Duplicates\")"))
        let job = try SourceTree.appSource(named: "DeleteDuplicatesJob.swift")
        #expect(job.components(separatedBy: "model.authorizeDuplicateDeletion(").count - 1 >= 2,
                "dispatch AND resume re-check authorize every pair")
        let prune = try SourceTree.appSource(named: "VideoScanModel+PruneApply.swift")
        #expect(prune.contains("if let refusal = bulkDeleteRefusal(rec, volume: archiveVolume)"))
        let selection = try SourceTree.appSource(named: "VideoScanModel+TrashSelection.swift")
        #expect(selection.contains("self.bulkDeleteRefusal($0, volume: archiveVolume) != nil"))
        // 2026-09-22 follow-ups: the Delete Duplicates pair carries the
        // removal-time volume re-check; Transcode never deletes first.
        #expect(job.contains("archiveCheck: model.archiveRemovalCheck()"),
                "every Delete Duplicates pair carries the file's-own-volume re-check")
        let transcode = try SourceTree.appSource(named: "TranscodeJob.swift")
        #expect(!transcode.contains("removeItem(atPath: outputPath)"), "Transcode never clears its output name first")
        #expect(!transcode.contains("ReformatJob.atomicPublish"), "Transcode publishes through DerivativeOutputPublish")
        let publish = try SourceTree.appSource(named: "DerivativeOutputPublish.swift")
        let sweep = try #require(publish.range(of: "static func sweepStalePartials("))
        #expect(!publish.contains("removeItem("),
                "no removeItem here: a replaced file only ever goes to the Trash")
        #expect(publish[sweep.upperBound...].contains("PartialFileNaming.sweepStale(in: dir, job: \"transcode\""),
                "Transcode's stale sweep is the ONE shared sweep (fix/one-partial-registry)")
        #expect(!publish.contains("RENAME_SWAP)"))
        // codex #1642: Derivative's no-clobber rename IS the shared one.
        #expect(publish.contains("try ExclusivePublish.renameNoClobberDetailed(source, destination)"))
        #expect(!Self.codeOnly(publish).contains("renamex_np("), "no private rename — ExclusivePublish only")
    }

    /// Combine (fix/combine-never-overwrites, 2026-09-22) never removes or
    /// replaces a final output or a catalog file. Pin the SHAPE the counts
    /// above were reviewed against, so a count-neutral edit cannot move a
    /// removal out from behind its guard. Renamed from
    /// …AndPlaceholder (codex #1642, 2026-09-23): there is no placeholder
    /// and no rename over anything any more.
    @Test func combineOnlyEverRemovesItsOwnPartialsAndNeverRenamesOverAName() throws {
        let publish = try SourceTree.appSource(named: "CombineOutputPublish.swift")
        // removePartial: its own name guard, then the ONE shared removal
        // (fix/one-partial-registry, 2026-09-22) — no removeItem of its own.
        let removePartial = try #require(publish.range(of: "static func removePartial("))
        let nameGuard = try #require(publish.range(of: "guard isPartialName(url.lastPathComponent) else {",
                                                   range: removePartial.upperBound..<publish.endIndex))
        let delegate = try #require(publish.range(of: "try PartialFileNaming.remove(url)",
                                                  range: removePartial.upperBound..<publish.endIndex))
        #expect(!publish.contains("removeItem("))
        #expect(delegate.lowerBound > nameGuard.upperBound,
                "the removal sits behind removePartial's is-a-partial guard")
        // The sweep is the ONE shared sweep.
        let sweep = try #require(publish.range(of: "static func sweepStalePartials("))
        #expect(publish[sweep.upperBound...].contains("PartialFileNaming.sweepStale(in: folder, job: \"combine\""))
        // codex #1642: no placeholder, no bare rename, no unlink — Combine
        // publishes only through the shared ExclusivePublish.
        #expect(!publish.contains("renameViaPlaceholder"))
        #expect(!Self.codeOnly(publish).contains("unlink("))
        #expect(!Self.codeOnly(publish).contains("rename("))
        #expect(publish.contains("try ExclusivePublish.renameNoClobber(source, destination)"))
        // …and in the shared file: no removeItem (recursive on a directory)
        // — exactly one unlink of a partial, behind remove()'s name guard
        // (QA 3, 2026-09-22) and its protection guard (codex #1642); the
        // sweep skips live AND protected partials and removes via remove().
        let shared = try SourceTree.appSource(named: "PartialFileNaming.swift")
        let sharedRemove = try #require(shared.range(of: "static func remove(_ url: URL) throws -> Removal {"))
        let sharedGuard = try #require(shared.range(of: "guard isPartialName(url.lastPathComponent) else {",
                                                    range: sharedRemove.upperBound..<shared.endIndex))
        let protectGuard = try #require(shared.range(of: "guard !isProtected(url) else {",
                                                     range: sharedRemove.upperBound..<shared.endIndex))
        let sharedUnlink = try #require(shared.range(of: "unlink(url.path)"))
        #expect(!shared.contains("removeItem("))
        #expect(shared.components(separatedBy: "unlink(url.path)").count - 1 == 1)
        #expect(sharedUnlink.lowerBound > sharedGuard.upperBound && sharedUnlink.lowerBound > protectGuard.upperBound,
                "the one partial unlink sits behind remove()'s is-a-partial AND is-not-protected guards")
        // …and behind the identity guard (codex GH #500 r1 F1): a reserved
        // pathname that now holds a different file is never unlinked.
        let identityGuard = try #require(shared.range(of: "guard FileID(dev: DeviceID.from(st.st_dev), ino: UInt64(st.st_ino)) == reserved else {",
                                                      range: sharedRemove.upperBound..<shared.endIndex))
        #expect(sharedUnlink.lowerBound > identityGuard.upperBound)
        let sharedSweep = try #require(shared.range(of: "static func sweepStale("))
        let sweepBody = shared[sharedSweep.upperBound...]
        #expect(sweepBody.contains("if isLive(url) { continue }"))
        #expect(sweepBody.contains("if isProtected(url) { continue }"))
        #expect(sweepBody.contains("(attrs[.type] as? FileAttributeType) == .typeRegular"))
        #expect(sweepBody.contains("try remove(url)"))
        // keepUnpublished: the durable marker is written BEFORE any rename,
        // and the reservation is released only once the output is off the
        // pattern or marked; otherwise pinned.
        let keep = try #require(shared.range(of: "static func keepUnpublished("))
        let keepBody = shared[keep.upperBound...]
        let mark = try #require(keepBody.range(of: "let marked = writeProtectionMarker(for: partial)"))
        let firstRename = try #require(keepBody.range(of: "try renameNoClobber(partial.path, kept.path)"))
        #expect(mark.upperBound < firstRename.lowerBound)
        #expect(keepBody.contains("pin(partial)"))
        // ExclusivePublish: RENAME_EXCL, else link(2) — EEXIST handled before
        // any other link outcome — else refuse. The old partial name is
        // dropped only after the dev+ino re-check.
        let exclusive = try #require(shared.range(of: "enum ExclusivePublish {"))
        let exBody = shared[exclusive.upperBound...]
        #expect(exBody.contains("renamex_np(src, dst, UInt32(RENAME_EXCL))"))
        let linkCall = try #require(exBody.range(of: "let le = linkSyscall(source, destination)"))
        let eexist = try #require(exBody.range(of: "if le == EEXIST { return .taken(renameExclSupported: false) }"))
        #expect(eexist.lowerBound > linkCall.upperBound)
        let identity = try #require(exBody.range(of: "now.st_dev == mine.st_dev, now.st_ino == mine.st_ino"))
        let dropSource = try #require(exBody.range(of: "if unlink(source) != 0"))
        #expect(dropSource.lowerBound > identity.upperBound && identity.lowerBound > eexist.upperBound)
        // The model: ffmpeg writes the reserved partial; failures remove the
        // partial, never the output name.
        let model = try SourceTree.appSource(named: "VideoScanModel+Combine.swift")
        #expect(model.contains("outputPath: partialURL.path,"), "ffmpeg writes the partial, never outURL")
        #expect(!model.contains("removeItem(at: outURL)") && !model.contains("removeItem(atPath: outURL"))
        #expect(model.contains("let tempDir = tempBase.appendingPathComponent(\"VS_\\(UUID().uuidString)\")"),
                "the one removeItem in the model removes a staging dir this pair just created")
        for text in [publish, model, try SourceTree.appSource(named: "CombineEngine.swift"),
                     try SourceTree.appSource(named: "PartialFileNaming.swift")] {
            #expect(!text.contains("RENAME_SWAP)") && !text.contains("replaceItemAt(")
                    && !text.contains("replaceItem(at:"))
        }
    }
}
