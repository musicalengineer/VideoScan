// DeleteDuplicatesTierAndSpeedTests.swift
// Rick's ruling, 2026-09-20 evening: "implement the single-read design,
// SSD parallelism and the copy-count tiering" — and, from his test drive
// the same night, a Pause that lets him quit cleanly and a Stop that
// keeps the rest for later.
//
//   1. SINGLE READ — the file that goes is moved first, hashed once in
//      quarantine; the keeper is never read; a rewrite between the hash
//      and the unlink is refused and put back; a keeper stamp change
//      between the hold and the hash is refused and put back.
//   2. SSD PARALLELISM — two SSD pairs overlap, HDD pairs never do, a
//      cancel with two in flight leaves both put back, never half.
//   3. COPY-COUNT TIER — ≥ 3 verified copies remain → permanent; exactly
//      2 (archive + keeper) → the Trash; no verified archive copy → left
//      alone before a byte is read; the toggle → the Trash for all; the
//      ledger line and the summary say which.
//   4. PAUSE / QUIT / STOP — paused at a boundary = quiet for quit;
//      pausing waits for the file in flight; "Finish this file, then
//      quit" lands the pair and the plan; Stop keeps the plan resumable.
//
// Everything lives under the process temp dir; the Trash step is routed
// into a scratch folder (DeleteDuplicatesTierFixtures).

import CryptoKit
import Darwin
import Foundation
import os
import Testing
import VideoScanCore
@testable import VideoScan

private func tempDir(_ label: String) -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("test_duptier_\(label)_\(UUID().uuidString.prefix(8))", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func write(_ url: URL, _ bytes: [UInt8]) {
    FileManager.default.createFile(atPath: url.path, contents: Data(bytes))
}

private func plainSHA256(_ url: URL) -> String {
    let data = (try? Data(contentsOf: url)) ?? Data()
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private let blockSize = FileHasher.segmentSize
private let fileSize = blockSize * 3

@MainActor
private func makeModel(_ dir: URL) -> VideoScanModel {
    let model = VideoScanModel()
    model.catalogStore = CatalogStore(directory: dir.appendingPathComponent("catalog", isDirectory: true))
    model.mediaLedger = MediaLedger(directory: dir.appendingPathComponent("ledger", isDirectory: true))
    return model
}

@MainActor
private func dupRecord(path: String, size: Int64, group: UUID, disposition: DuplicateDisposition) -> VideoRecord {
    let r = VideoRecord()
    r.fullPath = path
    r.filename = (path as NSString).lastPathComponent
    r.directory = (path as NSString).deletingLastPathComponent
    r.sizeBytes = size
    r.partialMD5 = "same"
    r.durationSeconds = 61
    r.duplicateGroupID = group
    r.duplicateDisposition = disposition
    r.duplicateConfidence = .high
    return r
}

/// Read counter + per-file barriers (thread-safe).
private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var blocks: [String: Int] = [:]
    private var opens: [String: Int] = [:]
    private var quarantines: [String] = []
    private var activeQuarantineHolds = 0
    private(set) var peakQuarantineOverlap = 0
    /// Seconds to hold inside `didQuarantine` (the injected slow step).
    var quarantineHold: TimeInterval = 0
    /// Block the FIRST read block of each of these basenames until released.
    var barrierFor: Set<String> = []
    private var barriers: [String: DispatchSemaphore] = [:]
    private var blockedOnce: Set<String> = []
    private var lastLabelPath: [String: String] = [:]
    var onFirstBlock: ((String) -> Void)?

    func blocks(_ label: String) -> Int { lock.withLock { blocks[label] ?? 0 } }
    func opens(of path: String) -> Int { lock.withLock { opens[path] ?? 0 } }
    var quarantineCount: Int { lock.withLock { quarantines.count } }
    var quarantinedNames: [String] { lock.withLock { quarantines.map { ($0 as NSString).lastPathComponent } } }

    func release(_ name: String) { lock.withLock { barriers[name] }?.signal() }
    func hasBlocked(_ name: String) -> Bool { lock.withLock { blockedOnce.contains(name) } }

    var hooks: SignatureVerification.Hooks {
        SignatureVerification.Hooks(
            shouldCancel: { Task.isCancelled },
            didReadBlock: { [self] label in
                lock.withLock { blocks[label, default: 0] += 1 }
            },
            didOpen: { [self] path in
                let name = (path as NSString).lastPathComponent
                let barrier: DispatchSemaphore? = lock.withLock {
                    opens[path, default: 0] += 1
                    guard barrierFor.contains(name), !blockedOnce.contains(name) else { return nil }
                    blockedOnce.insert(name)
                    let s = DispatchSemaphore(value: 0)
                    barriers[name] = s
                    return s
                }
                if let barrier {
                    onFirstBlock?(name)
                    barrier.wait()
                }
            },
            didQuarantine: { [self] path in
                let hold = quarantineHold
                lock.withLock {
                    quarantines.append(path)
                    activeQuarantineHolds += 1
                    peakQuarantineOverlap = max(peakQuarantineOverlap, activeQuarantineHolds)
                }
                if hold > 0 { Thread.sleep(forTimeInterval: hold) }
                lock.withLock { activeQuarantineHolds -= 1 }
            })
    }
}

@MainActor
private func consoleText(_ model: VideoScanModel) async -> String {
    try? await Task.sleep(nanoseconds: 400_000_000)
    return model.dashboard.consoleLines.joined(separator: "\n")
}

private func quarantineFolders(in dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        .filter { $0.hasPrefix(SignatureVerification.quarantineDirectoryPrefix) }
}

// MARK: - 3a. The tier rule (pure)

@Suite("Copy-count tier — the rule")
struct DeletionTierRuleTests {

    /// Copies on TWO drives (since 2026-10-03 an outright delete needs
    /// that; the one-drive rows are in DeleteDuplicatesTwoDrivesTests).
    private func facts(_ remaining: Int, archive: Bool) -> DeletionTierFacts {
        var f = DeletionTierFacts(remainingVerifiedCopies: remaining, hasVerifiedArchive: archive, unverifiedCopies: 0)
        f.countedDrives = [.init(key: "A", label: "LaCie"), .init(key: "B", label: "X9")]
        return f
    }

    /// KEEP ONE, TRASH ONLY (Rick 2026-10-09): one verified copy remaining
    /// is enough for the Trash; none leaves the file alone; nothing is ever
    /// decided permanent. The `archive` column only says whether the family
    /// has one ON RECORD — that must never change the verdict.
    @Test(arguments: [
        (0, false, DeletionTier?.none),
        (0, true, DeletionTier?.none),
        (1, false, DeletionTier?.some(.trash)),
        (1, true, DeletionTier?.some(.trash)),
        (2, false, DeletionTier?.some(.trash)),
        (3, true, DeletionTier?.some(.trash)),
        (4, false, DeletionTier?.some(.trash)),
    ])
    func tierTable(remaining: Int, archive: Bool, expected: DeletionTier?) {
        let d = DeletionTierDecision.decide(facts: facts(remaining, archive: archive))
        #expect(d.tier == expected, "\(remaining) remaining, archive \(archive) → \(d.reason)")
        #expect(d.remainingVerifiedCopies == remaining)
        if remaining < 1 { #expect(d.reason.hasPrefix("no verified copy would remain — left alone")) }
        if remaining >= 1 { #expect(d.reason.hasPrefix("to the Trash (")) }
    }

    /// The disk side: an archive copy counts only when it is there with
    /// the same size, the SAME digest AND a stamp-bound fixity that
    /// reproduces now (codex 1606 #1 — the digest on record alone is
    /// not current evidence); another copy only when its stored fixity
    /// reproduces and its digest is this one's; a keeper that IS the
    /// archive copy is counted once.
    @Test func gatherCountsOnlyCopiesThatHoldTheseBytes() throws {
        let dir = tempDir("gather"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<4_096).map { UInt8($0 % 7) }
        var other = bytes; other[100] ^= 0xFF
        let archiveOK = dir.appendingPathComponent("archive.mov"); write(archiveOK, bytes)
        let archiveOther = dir.appendingPathComponent("archive-other.mov"); write(archiveOther, other)
        let archiveUnaudited = dir.appendingPathComponent("archive-unaudited.mov"); write(archiveUnaudited, bytes)
        let copyOK = dir.appendingPathComponent("copy.mov"); write(copyOK, bytes)
        let copyStale = dir.appendingPathComponent("stale.mov"); write(copyStale, bytes)
        let digest = plainSHA256(archiveOK)
        let staleFixity = try #require(ContentFixity.captured(path: copyStale.path, digest: digest, byteCount: 4_096))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: copyStale.path)

        var c = DeletionTierCandidates()
        c.keeperLabel = "keeper on LaCieWorkspace"
        c.archiveCopies = [.init(path: archiveOK.path, digest: digest.uppercased(), sizeBytes: 4_096,
                                 fixity: ContentFixity.captured(path: archiveOK.path, digest: digest, byteCount: 4_096), label: "archive copy on FamilyArchive"),
                           .init(path: archiveOther.path, digest: plainSHA256(archiveOther), sizeBytes: 4_096, label: "archive copy on Projects"),
                           .init(path: dir.appendingPathComponent("offline.mov").path, digest: digest, sizeBytes: 4_096, label: "archive copy on MyBook"),
                           .init(path: archiveUnaudited.path, digest: digest, sizeBytes: 4_096, label: "archive copy on Pegasus")]
        c.otherCopies = [.init(path: copyOK.path, fixity: ContentFixity.captured(path: copyOK.path, digest: digest, byteCount: 4_096), label: "sibling copy.mov on SanDisk"),
                         .init(path: copyStale.path, fixity: staleFixity, label: "sibling stale.mov on SanDisk"),
                         .init(path: dir.appendingPathComponent("nofixity.mov").path, fixity: nil, label: "sibling nofixity.mov on M4drive")]
        let f = DeletionTierFacts.gather(c, digest: digest)
        #expect(f.hasVerifiedArchive)
        #expect(f.remainingVerifiedCopies == 3, "keeper + the one good archive copy + the one good copy")
        #expect(f.unverifiedCopies == 5)
        #expect(f.counted == ["keeper on LaCieWorkspace", "archive copy on FamilyArchive", "sibling copy.mov on SanDisk"])
        #expect(f.notCounted == ["archive copy on Projects holds different bytes", "archive copy on MyBook offline",
                                 "archive copy on Pegasus not verified now (no stamp-bound fixity — run Verify Archive Copies)",
                                 "sibling stale.mov on SanDisk changed since it was verified", "sibling nofixity.mov on M4drive not verified yet"])
        #expect(f.countsArchiveCopy && f.distinctDriveCount == 1, "one temp folder is one drive; the archive copy is among the counted")
        // " — on 1 drive" only where drive identity is readable (not on
        // GitHub's macOS VM, CI 2026-10-05); the decision below is the same.
        let onDrives = f.countedDrives.isEmpty ? "" : " — on 1 drive"
        #expect(f.summary == "3 verified remain: keeper on LaCieWorkspace, archive copy on FamilyArchive, sibling copy.mov on SanDisk\(onDrives); archive copy on Projects holds different bytes, archive copy on MyBook offline, archive copy on Pegasus not verified now (no stamp-bound fixity — run Verify Archive Copies), sibling stale.mov on SanDisk changed since it was verified, sibling nofixity.mov on M4drive not verified yet")
        let d = DeletionTierDecision.decide(facts: f)
        #expect(d.tier == .trash && d.reason == "to the Trash (\(f.summary))")

        var keeperIsArchive = DeletionTierCandidates()
        keeperIsArchive.keeperIsVerifiedArchive = true
        let g = DeletionTierFacts.gather(keeperIsArchive, digest: digest)
        #expect(g.hasVerifiedArchive && g.remainingVerifiedCopies == 1, "the keeper is counted once")
        #expect(g.counted == ["keeper (the archive copy)"])
        #expect(DeletionTierDecision.decide(facts: g).tier == .trash, "keep one: the keeper — the archive copy — is the one verified copy")
        // QA #2: a sibling that is a HARD LINK of the keeper is the same
        // inode — named, never counted.
        let keeperFile = dir.appendingPathComponent("keeper.mov"); write(keeperFile, bytes)
        let linked = dir.appendingPathComponent("linked.mov")
        try FileManager.default.linkItem(at: keeperFile, to: linked)
        var hardLink = DeletionTierCandidates()
        hardLink.keeperPath = keeperFile.path
        hardLink.otherCopies = [.init(path: linked.path, fixity: ContentFixity.captured(path: linked.path, digest: digest, byteCount: 4_096), label: "sibling linked.mov on X"),
                                .init(path: copyOK.path, fixity: ContentFixity.captured(path: copyOK.path, digest: digest, byteCount: 4_096), label: "sibling copy.mov on X")]
        let l = DeletionTierFacts.gather(hardLink, digest: digest)
        #expect(l.remainingVerifiedCopies == 2, "keeper + copy.mov; the link is the keeper")
        #expect(l.notCounted == ["sibling linked.mov on X is the same file as one already counted (hard link)"])
        // QA #3: a family member that is itself a row of this run is named, never counted.
        var inRun = DeletionTierCandidates()
        inRun.alsoInThisRun = ["sibling copy2.mov on SanDisk"]
        let r = DeletionTierFacts.gather(inRun, digest: digest)
        #expect(r.remainingVerifiedCopies == 1 && r.notCounted == ["sibling copy2.mov on SanDisk still to be decided in this run"])
        // No archive anywhere, two verified siblings — on one drive or two:
        // the Trash (Trash only, 2026-10-09).
        var noArchive = DeletionTierCandidates()
        noArchive.otherCopies = [.init(path: copyOK.path, fixity: ContentFixity.captured(path: copyOK.path, digest: digest, byteCount: 4_096), label: "sibling a"),
                                 .init(path: archiveOK.path, fixity: ContentFixity.captured(path: archiveOK.path, digest: digest, byteCount: 4_096), label: "sibling b")]
        let h = DeletionTierFacts.gather(noArchive, digest: digest)
        #expect(!h.hasVerifiedArchive && h.remainingVerifiedCopies == 3)
        #expect(DeletionTierDecision.decide(facts: h).tier == .trash, "three on one drive: the Trash")
        let twoDrives = DeletionTierFacts.gather(noArchive, digest: digest) { path, _ in
            path == copyOK.path ? .init(key: "B", label: "X9") : .init(key: "A", label: "LaCie")
        }
        #expect(twoDrives.distinctDriveCount == 2 && DeletionTierDecision.decide(facts: twoDrives).tier == .trash,
                "two drives are counted, never rewarded")
    }

    @Test func subtitleAndSummaryNameTheTrash() {
        var c = DeleteDuplicatesPlan.Counts()
        c.total = 10; c.deleted = 3; c.trashed = 2; c.freedBytes = 1_200_000_000; c.trashedBytes = 800_000_000
        // R7: bytes are MOVED TO THE TRASH, never "freed"; an older plan's
        // outright deletes (history) are said as such.
        let text = DeleteDuplicatesRate.subtitle(counts: c, rate: DeleteDuplicatesRate(), trashVolumes: ["SanDisk"])
        #expect(text == "checked 5 of 10 · 2 moved to the Trash · 3 deleted outright · 800 MB moved to the Trash of SanDisk · 1.2 GB deleted outright",
                Comment(rawValue: text))
        #expect(DeleteDuplicatesRate.movedText(counts: c, trashVolumes: []) == "800 MB moved to the Trash · 1.2 GB deleted outright")
        var permanentOnly = DeleteDuplicatesPlan.Counts(); permanentOnly.freedBytes = 1_000
        #expect(DeleteDuplicatesRate.movedText(counts: permanentOnly, trashVolumes: []) == "1 KB deleted outright")
        #expect(DeleteDuplicatesRate.subtitle(counts: c, rate: DeleteDuplicatesRate(), paused: true, trashVolumes: ["SanDisk"])
                == "Paused at 5 of 10 · 800 MB moved to the Trash of SanDisk · 1.2 GB deleted outright so far")
        #expect(DeleteDuplicatesRate.subtitle(counts: c, rate: DeleteDuplicatesRate(), pausing: true)
                == "Pausing — finishing the current file (6 of 10)")
    }

    @Test func rateDividesWallClockByPairsInFlight() {
        var r = DeleteDuplicatesRate()
        r.add(bytes: 100, seconds: 2, concurrency: 2)
        #expect(r.bytesPerSecond == 100, "two pairs sharing 2 s each count 1 s")
        r.add(bytes: 100, seconds: 1)
        #expect(r.bytesPerSecond == 100)
    }

    @Test func oldPlansDecodeWithNoTierAndTrashedRowsCountApart() throws {
        let json = """
        {"catalogLocation":"/c","createdAt":"2026-09-20T10:00:00Z","crossVolumeMode":false,"entries":[
         {"filename":"a.mov","id":"\(UUID().uuidString)","isWorkingCopy":false,"keeperFilename":"k","keeperID":"\(UUID().uuidString)",
          "keeperPath":"/k","note":"","path":"/Volumes/S/a.mov","sizeBytes":10,"status":"deleted"},
         {"filename":"b.mov","id":"\(UUID().uuidString)","isWorkingCopy":false,"keeperFilename":"k","keeperID":"\(UUID().uuidString)",
          "keeperPath":"/k","note":"","path":"/Volumes/S/b.mov","sizeBytes":20,"status":"pending"}],
         "id":"\(UUID().uuidString)","log":[],"resumeCount":0,"skippedBeforePlan":0,"summaryLine":"","volumeName":"S","volumePath":"/Volumes/S"}
        """
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var plan = try dec.decode(DeleteDuplicatesPlan.self, from: Data(json.utf8))
        #expect(plan.entries.allSatisfy { $0.tier == nil && $0.remainingVerifiedCopies == nil })
        #expect(plan.isResumable)
        plan.set(plan.entries[1].id, .trashed)
        plan.setTier(plan.entries[1].id, DeletionTierDecision(tier: .trash, remainingVerifiedCopies: 2, reason: "r"), trashVolume: "S")
        let c = plan.counts
        #expect(c.deleted == 1 && c.trashed == 1 && c.freedBytes == 10 && c.trashedBytes == 20 && c.removed == 2)
        #expect(plan.trashVolumes == ["S"])
        #expect(plan.entries[1].tierLabel == "Trash of S" && plan.entries[0].tierLabel == "—")
        #expect(DeleteDuplicatesPlan.EntryStatus.trashed.isSettled && DeleteDuplicatesPlan.EntryStatus.trashed.isRemoved)
    }

    @Test func preferTrashSettingRoundTripsThroughInjectedDefaults() throws {
        let suite = TestPreferences.suiteName("test.duptier.\(UUID().uuidString)")
        let defaults = try #require(TestPreferences.defaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DuplicateKeeperSettings.restored(from: defaults).preferTrashForEveryDuplicate == false, "DEFAULT OFF")
        var s = DuplicateKeeperSettings()
        s.preferTrashForEveryDuplicate = true
        s.save(to: defaults)
        #expect(DuplicateKeeperSettings.restored(from: defaults).preferTrashForEveryDuplicate == true)
    }
}

// MARK: - 1. The single-read gate

@Suite("Single read — confirm the keeper, move first, hash twice in quarantine")
struct SingleReadGateTests {

    private let size = FileHasher.segmentSize * 2 + 777

    /// GH #504 D3a / D4 (2026-11-21): the keeper is read ONCE, before
    /// anything moves, to confirm its stored fixity (unless the caller says
    /// this run already did); the held file is read TWICE in quarantine.
    @Test func holdConfirmsTheKeeperThenMovesBeforeReadingTheDuplicate() throws {
        let dir = tempDir("hold"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 251) }
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, bytes)
        let fixity = try #require(ContentFixity.captured(path: keeper.path, digest: plainSHA256(keeper), byteCount: Int64(size)))
        let probe = Probe()

        guard case .held(let hold) = SignatureVerification.holdForSingleRead(
            keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: copy.path, hooks: probe.hooks) else {
            Issue.record("expected a hold"); return
        }
        #expect(!FileManager.default.fileExists(atPath: copy.path), "moved before any read")
        #expect(FileManager.default.fileExists(atPath: hold.quarantinedPath))
        #expect(probe.blocks("quarantine") == 0 && probe.blocks("duplicate") == 0, "the duplicate is not read yet")
        #expect(probe.blocks("keeper") == 3 && probe.opens(of: keeper.path) == 1,
                "the keeper was read once, in full, to confirm its stored fixity (before the move: DedupeHashReadSeamSensorTests)")
        #expect(hold.baseline.hasChangeTime)

        guard case .verified(let ticket) = SignatureVerification.verifyHeld(hold, hooks: probe.hooks) else {
            Issue.record("expected verified"); return
        }
        #expect(probe.blocks("quarantine") == 6, "TWO full reads, in quarantine")
        #expect(probe.blocks("duplicate") == 0 && probe.blocks("keeper") == 3)
        #expect(probe.opens(of: keeper.path) == 1 && probe.opens(of: copy.path) == 0)
        #expect(ticket.hashedInQuarantine && !ticket.proof.keeperReadInFull)
        #expect(ticket.proof.fullHash == fixity.digest)

        #expect(SignatureVerification.deleteQuarantined(ticket, disposal: .trash, hooks: probe.hooks).trashedBytes == Int64(size))
        #expect(probe.blocks("quarantine") == 6, "the Trash step re-stats only — no third read")
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(quarantineFolders(in: dir).isEmpty)

        // A keeper this run has already confirmed is not read again.
        let copy2 = dir.appendingPathComponent("copy2.mov"); write(copy2, bytes)
        let again = Probe()
        guard case .held(let hold2) = SignatureVerification.holdForSingleRead(
            keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: copy2.path,
            keeperConfirmedThisRun: true, hooks: again.hooks) else {
            Issue.record("expected a hold"); return
        }
        guard case .verified = SignatureVerification.verifyHeld(hold2, hooks: again.hooks) else { Issue.record("expected verified"); return }
        #expect(again.blocks("keeper") == 0 && again.opens(of: keeper.path) == 0, "confirmed this run: stat only")
        #expect(again.blocks("quarantine") == 6)
    }

    /// D4: a stored keeper fixity that a fresh read CONTRADICTS is unusable —
    /// nothing moves, and the caller takes the two-file path.
    @Test func aStoredKeeperFixityAFreshReadContradictsIsUnusableAndNothingMoves() throws {
        let dir = tempDir("contradicted"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 251) }
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, bytes)
        // The keeper's own stamp, a digest of other bytes.
        let falseFixity = try #require(ContentFixity.captured(path: keeper.path, digest: String(repeating: "cd", count: 32),
                                                              byteCount: Int64(size)))
        let probe = Probe()
        var reread: ContentFixity?
        var hooks = probe.hooks
        hooks.didRereadKeeper = { reread = $0 }
        #expect(SignatureVerification.holdForSingleRead(keeperPath: keeper.path, keeperFixity: falseFixity,
                                                        duplicatePath: copy.path, hooks: hooks) == .keeperFixityUnusable)
        #expect(reread?.digest == plainSHA256(keeper), "the fresh read is reported, with the keeper's true digest")
        #expect(FileManager.default.fileExists(atPath: copy.path) && quarantineFolders(in: dir).isEmpty && probe.quarantineCount == 0,
                "refuse before mutating: nothing was moved")
        #expect(probe.blocks("keeper") == 3 && probe.blocks("quarantine") == 0 && probe.blocks("duplicate") == 0)
    }

    /// D3a at the gate: a Stop between the held file's two reads puts it back.
    @Test func aStopBetweenTheHeldFilesTwoReadsPutsItBackUnchanged() throws {
        let dir = tempDir("stopbetween"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 251) }
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, bytes)
        let fixity = try #require(ContentFixity.captured(path: keeper.path, digest: plainSHA256(keeper), byteCount: Int64(size)))
        let probe = Probe()
        guard case .held(let hold) = SignatureVerification.holdForSingleRead(
            keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: copy.path,
            keeperConfirmedThisRun: true, hooks: probe.hooks) else {
            Issue.record("expected a hold"); return
        }
        // Stop as soon as the first read of the held file is complete (3 blocks).
        var hooks = probe.hooks
        hooks.shouldCancel = { probe.blocks("quarantine") >= 3 }
        #expect(SignatureVerification.verifyHeld(hold, hooks: hooks) == .refused(.cancelled))
        #expect(probe.blocks("quarantine") == 3, "the second read never started")
        #expect((try? Data(contentsOf: copy)) == Data(bytes), "put back at its path, byte for byte")
        #expect(quarantineFolders(in: dir).isEmpty)
    }

    /// A rewrite through an open descriptor between the hash (e) and the
    /// unlink (g), mtime put back: the ctime moved, the unlink is refused
    /// and the file put back with the NEW bytes.
    @Test func rewriteBetweenHashAndUnlinkIsRefusedAndRestored() throws {
        let dir = tempDir("rewrite"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 13) }
        var other = bytes; other[size / 2] ^= 0xFF
        let wholeSecond = Date(timeIntervalSince1970: 1_600_000_000)
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, bytes)
        try FileManager.default.setAttributes([.modificationDate: wholeSecond], ofItemAtPath: copy.path)
        let fixity = try #require(ContentFixity.captured(path: keeper.path, digest: plainSHA256(keeper), byteCount: Int64(size)))
        let fd = open(copy.path, O_WRONLY); #expect(fd >= 0); defer { close(fd) }

        guard case .held(let hold) = SignatureVerification.holdForSingleRead(
            keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: copy.path),
              case .verified(let ticket) = SignatureVerification.verifyHeld(hold) else {
            Issue.record("expected a verified ticket"); return
        }
        let wrote = other.withUnsafeBytes { pwrite(fd, $0.baseAddress, other.count, 0) }
        #expect(wrote == other.count)
        try FileManager.default.setAttributes([.modificationDate: wholeSecond], ofItemAtPath: ticket.quarantinedPath)

        let result = SignatureVerification.deleteQuarantined(ticket, disposal: .permanent)
        #expect(result == .refused(.changedSinceVerification(copy.path)), "\(result)")
        #expect((try? Data(contentsOf: copy)) == Data(other), "put back holding the new bytes")
        #expect(quarantineFolders(in: dir).isEmpty)
    }

    /// The keeper's stamp changes between the hold (a) and the compare
    /// (f): refused, the held file put back untouched.
    @Test func keeperStampChangeBetweenHoldAndCompareIsRefusedAndRestored() throws {
        let dir = tempDir("keeperstamp"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 17) }
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, bytes)
        let fixity = try #require(ContentFixity.captured(path: keeper.path, digest: plainSHA256(keeper), byteCount: Int64(size)))

        guard case .held(let hold) = SignatureVerification.holdForSingleRead(
            keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: copy.path) else {
            Issue.record("expected a hold"); return
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
                                              ofItemAtPath: keeper.path)
        let result = SignatureVerification.verifyHeld(hold)
        #expect(result == .refused(.changedSinceVerification(keeper.path)), "\(result)")
        #expect((try? Data(contentsOf: copy)) == Data(bytes), "put back, untouched")
        #expect(quarantineFolders(in: dir).isEmpty)
    }

    @Test func contentThatDiffersIsRefusedAsNotADuplicateAndRestored() throws {
        let dir = tempDir("differs"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 19) }
        var other = bytes; other[size - 1] ^= 0x01
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, other)
        let fixity = try #require(ContentFixity.captured(path: keeper.path, digest: plainSHA256(keeper), byteCount: Int64(size)))
        let probe = Probe()
        guard case .held(let hold) = SignatureVerification.holdForSingleRead(
            keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: copy.path, hooks: probe.hooks) else {
            Issue.record("expected a hold"); return
        }
        #expect(SignatureVerification.verifyHeld(hold, hooks: probe.hooks) == .refused(.contentDiffers))
        #expect((try? Data(contentsOf: copy)) == Data(other))
        #expect(probe.blocks("keeper") == 3 && probe.opens(of: keeper.path) == 1, "only the confirming read (GH #504 D4)")
        #expect(probe.blocks("quarantine") == 3, "a first read that differs is the verdict: no second read")
    }

    @Test func noUsableFixityMovesNothingAndSizeMismatchRefusesBeforeMoving() throws {
        let dir = tempDir("nofix"); defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = (0..<size).map { UInt8($0 % 23) }
        let keeper = dir.appendingPathComponent("keeper.mov"); write(keeper, bytes)
        let copy = dir.appendingPathComponent("copy.mov"); write(copy, bytes)
        #expect(SignatureVerification.holdForSingleRead(keeperPath: keeper.path, keeperFixity: nil, duplicatePath: copy.path)
                == .keeperFixityUnusable)
        let stale = ContentFixity(digest: plainSHA256(keeper), byteCount: Int64(size),
                                  stamp: FileIdentityStamp(device: 1, inode: 2, size: Int64(size), mtimeNs: 3, ctimeNs: 4))
        #expect(SignatureVerification.holdForSingleRead(keeperPath: keeper.path, keeperFixity: stale, duplicatePath: copy.path)
                == .keeperFixityUnusable)
        #expect(FileManager.default.fileExists(atPath: copy.path) && quarantineFolders(in: dir).isEmpty)
        let short = dir.appendingPathComponent("short.mov"); write(short, Array(bytes.prefix(100)))
        let fixity = try #require(ContentFixity.captured(path: keeper.path, digest: plainSHA256(keeper), byteCount: Int64(size)))
        #expect(SignatureVerification.holdForSingleRead(keeperPath: keeper.path, keeperFixity: fixity, duplicatePath: short.path)
                == .refused(.contentDiffers))
        #expect(FileManager.default.fileExists(atPath: short.path) && quarantineFolders(in: dir).isEmpty)
    }
}

// MARK: - 2, 3b, 4. The job

@Suite("Delete Duplicates — tier, parallelism, pause/quit/stop", .serialized)
@MainActor
struct DeleteDuplicatesTierAndSpeedTests {

    private struct Rig {
        let dir: URL
        let root: URL
        let model: VideoScanModel
        let keeper: VideoRecord
        let copies: [VideoRecord]
        let bytes: [UInt8]
        func cleanup() { try? FileManager.default.removeItem(at: dir) }
    }

    /// keeper + `copies` identical extras; the keeper's stored fixity is
    /// optional (with it, every pair takes the single-read path).
    private func makeRig(_ label: String, copies n: Int, keeperFixity: Bool) -> Rig {
        let dir = tempDir(label)
        let root = dir.appendingPathComponent("plans", isDirectory: true)
        let bytes = (0..<fileSize).map { UInt8($0 % 199) }
        let keeperURL = dir.appendingPathComponent("keeper.mov"); write(keeperURL, bytes)
        let group = UUID()
        let model = makeModel(dir)
        let keeper = dupRecord(path: keeperURL.path, size: Int64(fileSize), group: group, disposition: .keep)
        if keeperFixity {
            keeper.contentFixity = ContentFixity.captured(path: keeperURL.path, digest: plainSHA256(keeperURL), byteCount: Int64(fileSize))
        }
        var copies: [VideoRecord] = []
        for i in 1...n {
            let c = dir.appendingPathComponent("copy\(i).mov"); write(c, bytes)
            copies.append(dupRecord(path: c.path, size: Int64(fileSize), group: group, disposition: .extraCopy))
        }
        model.records = [keeper] + copies
        return Rig(dir: dir, root: root, model: model, keeper: keeper, copies: copies, bytes: bytes)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, seconds: Double = 10) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline, !condition() { await Task.yield() }
    }

    // MARK: Tier

    /// Trash only (2026-10-09): three verified copies once earned an
    /// outright delete; the copy goes to the Trash, said on the row and the ledger.
    @Test func threeVerifiedCopiesRemainingGoToTheTrashWithTierOnTheLedger() async throws {
        let rig = makeRig("tier3", copies: 1, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)          // archive + sibling → 3 remain
        let probe = Probe()
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path,
                                      hooks: probe.hooks.withScratchTrash(in: rig.dir), planRoot: rig.root)
        job.start(); await job.task?.value

        let moved = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
        let volume = VolumeReachability.volumeName(forPath: rig.copies[0].fullPath)
        #expect(job.state == .finished(summary: "Moved 1 (\(moved)) to the Trash"), "\(job.state)")
        #expect(job.result.deleted == 1 && job.result.bytesFreed == 0)
        let plan = try #require(job.plan)
        #expect(plan.entries[0].status == .trashed && plan.entries[0].tier == .trash)
        #expect(plan.entries[0].remainingVerifiedCopies == 3 && plan.entries[0].hasVerifiedArchive == true)
        let reason = try #require(plan.entries[0].tierReason)
        #expect(reason.hasPrefix("to the Trash (3 verified remain: keeper on ")
                && reason.contains("archive copy on ") && reason.contains("sibling verified-sibling-of-keeper.mov on "),
                Comment(rawValue: reason))
        #expect(!FileManager.default.fileExists(atPath: rig.copies[0].fullPath))
        #expect(FileManager.default.fileExists(atPath: rig.dir.appendingPathComponent("Trash/copy1.mov").path),
                "in the (scratch) Trash — never unlinked")
        #expect(probe.blocks("keeper") == 3 && probe.blocks("quarantine") == 6 && probe.blocks("duplicate") == 0,
                "keeper once to confirm its stored fixity (D4), duplicate twice in quarantine (D3a), never at its path")
        await rig.model.mediaLedger.waitForPendingWrites()
        #expect(rig.model.mediaLedger.allEvents().filter { $0.event == .copyDeleted }.isEmpty, "Trash only")
        let events = rig.model.mediaLedger.allEvents().filter { $0.event == .copyTrashed }
        #expect(events.count == 1)
        #expect(events.first?.detail[MediaLedgerEvent.Detail.tier] == "trash")
        #expect(events.first?.detail[MediaLedgerEvent.Detail.remainingVerifiedCopies] == "3")
        #expect(events.first?.detail[MediaLedgerEvent.Detail.mode] == "trash")
        let console = await consoleText(rig.model)
        #expect(console.contains("Moved to the Trash of \(volume) (verified identical to keeper.mov): copy1.mov [keeper matched by stored fixity, not re-read] — 3 verified copies remain"))
    }

    @Test func exactlyArchiveAndKeeperRemainingGoesToTheTrash() async throws {
        let rig = makeRig("tier2", copies: 1, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper, withSibling: false)   // archive + keeper → 2 remain
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path,
                                      hooks: SignatureVerification.Hooks.live.withScratchTrash(in: rig.dir), planRoot: rig.root)
        job.start(); await job.task?.value

        let plan = try #require(job.plan)
        let volume = VolumeReachability.volumeName(forPath: rig.copies[0].fullPath)
        #expect(plan.entries[0].status == .trashed && plan.entries[0].tier == .trash, "\(plan.entries[0].status)")
        #expect(plan.entries[0].remainingVerifiedCopies == 2)
        #expect(plan.entries[0].trashedOnVolume == volume)
        #expect(plan.entries[0].note.contains("in the Trash of \(volume)"))
        #expect(plan.entries[0].tierLabel == "Trash of \(volume)")
        #expect(!FileManager.default.fileExists(atPath: rig.copies[0].fullPath))
        #expect(FileManager.default.fileExists(atPath: rig.dir.appendingPathComponent("Trash/copy1.mov").path), "moved into the (scratch) Trash")
        #expect(quarantineFolders(in: rig.dir).isEmpty)
        let waiting = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
        #expect(job.state == .finished(summary: "Moved 1 (\(waiting)) to the Trash"), "\(job.state)")
        #expect(job.result.deleted == 1 && job.result.bytesFreed == 0, "trashed counts as removed, not as freed")
        #expect(rig.model.duplicateStatus == "Moved 1 (\(waiting)) to the Trash")
        #expect(rig.copies[0].lifecycleStage == .trashed)
        await rig.model.mediaLedger.waitForPendingWrites()
        let events = rig.model.mediaLedger.allEvents().filter { $0.event == .copyTrashed }
        #expect(events.count == 1 && rig.model.mediaLedger.allEvents().filter { $0.event == .copyDeleted }.isEmpty)
        #expect(events.first?.detail[MediaLedgerEvent.Detail.tier] == "trash")
        #expect(events.first?.detail[MediaLedgerEvent.Detail.remainingVerifiedCopies] == "2")
        #expect(events.first?.detail[MediaLedgerEvent.Detail.mode] == "trash")
        let console = await consoleText(rig.model)
        #expect(console.contains("Moved to the Trash of \(volume) (verified identical to keeper.mov): copy1.mov"))
    }

    /// R5 revised (Rick 2026-10-09 evening — no ticks, pairs included): a
    /// group of exactly two copies has its extra moved by the bulk run, the
    /// keeper proven at the move; `preselected` is UI information only.
    @Test func aTwoCopyGroupsExtraIsTrashedByTheBulkRunKeeperProven() async throws {
        let rig = makeRig("keeperonly", copies: 1, keeperFixity: true); defer { rig.cleanup() }
        let probe = Probe()
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        job.start(); await job.task?.value

        let plan = try #require(job.plan)
        #expect(plan.entries[0].status == .trashed, "\(plan.entries[0].status): \(plan.entries[0].note)")
        #expect(plan.entries[0].groupCopyCount == 2 && !plan.entries[0].preselected, "information only — it gated nothing")
        #expect(plan.entries[0].tier == .trash && plan.entries[0].remainingVerifiedCopies == 1)
        #expect(!FileManager.default.fileExists(atPath: rig.copies[0].fullPath))
        #expect(FileManager.default.fileExists(atPath: rig.keeper.fullPath), "the keeper stays")
        #expect(quarantineFolders(in: rig.dir).isEmpty)
        #expect(probe.quarantineCount == 1, "proven in quarantine before it moved")
        #expect(job.result.deleted == 1 && job.runTally.held == 0)
    }

    /// The archive is not required: a keeper + one verified sibling is
    /// two remaining → the Trash; + two verified siblings is three — but
    /// the rig is ONE drive, so (2026-10-03) still the Trash, never an
    /// outright delete. An unverified sibling is named and does not count.
    @Test func verifiedSiblingsWithoutAnyArchiveCopyDecideTheTier() async throws {
        for (verifiedSiblings, expected) in [(1, DeletionTier.trash), (2, DeletionTier.trash)] {
            let rig = makeRig("nosiblings-\(verifiedSiblings)", copies: 1, keeperFixity: true); defer { rig.cleanup() }
            let group = rig.keeper.duplicateGroupID!
            for i in 0..<verifiedSiblings {
                let url = rig.dir.appendingPathComponent("sibling\(i).mov"); write(url, rig.bytes)
                let s = dupRecord(path: url.path, size: Int64(fileSize), group: group, disposition: .review)
                s.contentFixity = ContentFixity.captured(path: url.path, digest: plainSHA256(url), byteCount: Int64(fileSize))
                rig.model.records.append(s)
            }
            // Since sibling proving (2026-09-21) a sibling with no fixity is
            // READ when that could change the tier. Here it cannot: two (or
            // three) are already counted on this one drive, and a further
            // copy on the SAME drive still means the Trash (2026-10-03) — so
            // it is not read and is named "not verified yet". It never counts.
            var otherBytes = rig.bytes; otherBytes[7] ^= 0x5A
            let unverified = rig.dir.appendingPathComponent("unverified.mov"); write(unverified, otherBytes)
            rig.model.records.append(dupRecord(path: unverified.path, size: Int64(fileSize), group: group, disposition: .review))
            let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path,
                                          hooks: SignatureVerification.Hooks.live.withScratchTrash(in: rig.dir), planRoot: rig.root)
            job.start(); await job.task?.value

            let plan = try #require(job.plan)
            let row = plan.entries[0]
            #expect(row.tier == expected, "\(verifiedSiblings) verified siblings: \(row.status) — \(row.tierReason ?? "")")
            #expect(row.remainingVerifiedCopies == 1 + verifiedSiblings)
            #expect(row.hasVerifiedArchive == false && row.tierLabel.hasSuffix(" · not yet archived"))
            let reason = try #require(row.tierReason)
            #expect(reason.contains("keeper on ") && reason.contains("sibling sibling0.mov on ") && reason.contains("sibling unverified.mov on "))
            let unverifiedWords = "not verified yet)"
            #expect(job.runTally.siblingReads == 0, "a same-drive read that cannot change the tier")
            #expect(reason.contains("unverified.mov on") && reason.hasSuffix(unverifiedWords), Comment(rawValue: reason))
            #expect(!FileManager.default.fileExists(atPath: rig.copies[0].fullPath))
            #expect(FileManager.default.fileExists(atPath: rig.dir.appendingPathComponent("Trash/copy1.mov").path) == (expected == .trash))
        }
    }

    /// An archive copy holding OTHER bytes is named, never counted — and
    /// the keeper alone is enough: the copy goes to the Trash (keep one).
    @Test func anArchiveCopyHoldingDifferentBytesIsNamedAndTheKeeperAloneSuffices() async throws {
        let rig = makeRig("archiveother", copies: 1, keeperFixity: true); defer { rig.cleanup() }
        let (archive, _) = addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper, withSibling: false)
        var other = rig.bytes; other[10] ^= 0x55
        write(URL(fileURLWithPath: archive.fullPath), other)
        archive.archiveFixity = ArchiveFixity(digest: plainSHA256(URL(fileURLWithPath: archive.fullPath)), verifiedAt: Date(),
                                              sizeBytes: Int64(other.count))
        let probe = Probe()
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        job.start(); await job.task?.value

        let plan = try #require(job.plan)
        let reason = plan.entries[0].tierReason ?? ""
        #expect(plan.entries[0].status == .trashed, "\(plan.entries[0].status): \(reason)")
        #expect(reason.hasPrefix("to the Trash (1 verified remain: keeper on "), Comment(rawValue: reason))
        #expect(reason.contains("archive copy on ") && reason.contains("holds different bytes"), Comment(rawValue: reason))
        #expect(plan.entries[0].tier == .trash && plan.entries[0].remainingVerifiedCopies == 1 && plan.entries[0].hasVerifiedArchive == false)
        #expect(quarantineFolders(in: rig.dir).isEmpty)
        #expect(probe.quarantineCount == 1 && probe.blocks("quarantine") == 6, "the two reads of the copy, in quarantine (GH #504 D3a)")
    }

    /// QA #3: two pairs of ONE family in flight together must not count
    /// each other — both may go, so each sees archive + keeper = 2 → the
    /// Trash, never both permanent. (Three copies since GH #504 D4: the
    /// family's first pair confirms the keeper alone; the second and third
    /// are the two in flight together.)
    @Test func twoPairsOfOneFamilyDoNotCountEachOther() async throws {
        let rig = makeRig("twopairs", copies: 3, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper, withSibling: false)
        for c in rig.copies {
            c.contentFixity = ContentFixity.captured(path: c.fullPath, digest: plainSHA256(URL(fileURLWithPath: c.fullPath)),
                                                     byteCount: Int64(fileSize))
        }
        let probe = Probe()
        probe.quarantineHold = 0.3
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path,
                                      hooks: probe.hooks.withScratchTrash(in: rig.dir), planRoot: rig.root)
        job.mediaTechForPath = { _ in .ssd }
        job.start(); await job.task?.value

        #expect(job.peakInFlight == 2 && job.keeperReadWaits == 1, "two were in flight together, after the one confirming keeper read")
        let plan = try #require(job.plan)
        #expect(plan.entries.map(\.status) == [.trashed, .trashed, .trashed], "\(plan.entries.map(\.status))")
        #expect(plan.entries.allSatisfy { $0.tier == .trash && $0.remainingVerifiedCopies == 2 })
        #expect(plan.entries[0].tierReason?.contains("sibling copy2.mov on ") == true
                && plan.entries[0].tierReason?.contains("still to be decided in this run") == true,
                Comment(rawValue: plan.entries[0].tierReason ?? ""))
        #expect(FileManager.default.fileExists(atPath: rig.dir.appendingPathComponent("Trash/copy1.mov").path))
        #expect(FileManager.default.fileExists(atPath: rig.dir.appendingPathComponent("Trash/copy2.mov").path))
    }

    /// QA #4: the Trash rung moves the file from its ORIGINAL path (put
    /// back first), so Finder's Put Back lands it where it lived; the
    /// scratch Trash sees the public path, not a quarantine path.
    @Test func trashRungHandsTheOriginalPathToTheTrash() async throws {
        let rig = makeRig("putback", copies: 1, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper, withSibling: false)
        // Swift 6: the Trash seam runs on the disk thread, so the lock owns the list.
        let handed = OSAllocatedUnfairLock(initialState: [String]())
        var hooks = SignatureVerification.Hooks.live
        let scratch = scratchTrash(in: rig.dir)
        hooks.trashItem = { url in handed.withLock { $0.append(url.path) }; return try scratch(url) }
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: hooks, planRoot: rig.root)
        job.start(); await job.task?.value
        #expect(handed.withLock { $0 } == [rig.copies[0].fullPath], "the Trash is handed the public path")
        #expect(job.plan?.entries[0].status == .trashed && quarantineFolders(in: rig.dir).isEmpty)
    }

    /// "Prefer the Trash for every duplicate" no longer changes anything:
    /// every duplicate goes to the Trash (Trash only, 2026-10-09).
    @Test func thePreferTrashSettingNoLongerChangesAnything() async throws {
        let rig = makeRig("toggle", copies: 1, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)          // 3 remain — would be permanent
        rig.model.duplicateKeeperSettings.preferTrashForEveryDuplicate = true
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path,
                                      hooks: SignatureVerification.Hooks.live.withScratchTrash(in: rig.dir), planRoot: rig.root)
        job.start(); await job.task?.value
        let plan = try #require(job.plan)
        #expect(plan.entries[0].status == .trashed && plan.entries[0].tier == .trash)
        #expect(plan.entries[0].remainingVerifiedCopies == 3)
        #expect(plan.entries[0].tierReason?.hasPrefix("to the Trash (") == true
                && plan.entries[0].tierReason?.contains("by your setting") == false, Comment(rawValue: plan.entries[0].tierReason ?? ""))
        #expect(FileManager.default.fileExists(atPath: rig.dir.appendingPathComponent("Trash/copy1.mov").path))
    }

    /// The first pair of a keeper without a stored fixity reads it (path 1:
    /// twice, GH #504 D3a); the fixity that pair verified is fresh evidence
    /// for the run (D4), so no later pair reads the keeper again.
    @Test func keeperWithoutFixityIsReadByItsFirstPairOnlyThenNeverAgainThisRun() async throws {
        let rig = makeRig("firstpair", copies: 3, keeperFixity: false); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)
        let probe = Probe()
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        job.mediaTechForPath = { _ in .ssd }
        job.start(); await job.task?.value
        #expect(job.result.deleted == 3)
        #expect(probe.blocks("keeper") == 6, "the keeper is read twice by its first pair and never again, even on an SSD")
        #expect(probe.blocks("duplicate") == 3, "only the first pair reads its duplicate at its path")
        #expect(probe.blocks("quarantine") == 15, "first pair re-read (3) + two later pairs, each read twice in quarantine (12)")
        #expect(job.runTally.keeperRereads == 0, "the verified pair's fixity needs no confirming read")
    }

    // MARK: Parallelism

    @Test func twoSSDPairsOverlapAndHDDPairsNeverDo() async throws {
        for (tech, expectedPeak) in [(VolumeMediaTech.ssd, 2), (VolumeMediaTech.hdd, 1), (VolumeMediaTech.unknown, 1)] {
            let rig = makeRig("overlap-\(tech.rawValue)", copies: 3, keeperFixity: true); defer { rig.cleanup() }
            addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)
            let probe = Probe()
            probe.quarantineHold = 0.3          // the injected slow step: each pair sits 300 ms after its move
            let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
            job.mediaTechForPath = { _ in tech }
            job.start(); await job.task?.value
            #expect(job.result.deleted == 3, "\(tech)")
            #expect(job.peakInFlight == expectedPeak, "\(tech): peak in flight \(job.peakInFlight)")
            #expect(probe.peakQuarantineOverlap == expectedPeak, "\(tech): \(probe.peakQuarantineOverlap) quarantine holds overlapped")
            #expect(quarantineFolders(in: rig.dir).isEmpty)
            let plan = try #require(job.plan)
            #expect(plan.entries.allSatisfy { $0.status == .trashed })
        }
    }

    /// Three copies since GH #504 D4: the family's first pair confirms the
    /// keeper alone and goes; the second and third are the two in flight.
    @Test func cancelWithTwoInFlightPutsBothBackNeverHalf() async throws {
        let rig = makeRig("cancel2", copies: 3, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)
        let probe = Probe()
        probe.barrierFor = ["copy2.mov", "copy3.mov"]     // each blocks at its first open (the quarantine read)
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path,
                                      hooks: probe.hooks.withScratchTrash(in: rig.dir), planRoot: rig.root)
        job.mediaTechForPath = { _ in .ssd }
        job.start()
        await waitUntil { probe.hasBlocked("copy2.mov") && probe.hasBlocked("copy3.mov") }
        #expect(job.inFlightCount == 2 && job.peakInFlight == 2)
        #expect(!FileManager.default.fileExists(atPath: rig.copies[1].fullPath) && !FileManager.default.fileExists(atPath: rig.copies[2].fullPath),
                "both moved into quarantine")

        job.cancel()
        probe.release("copy2.mov"); probe.release("copy3.mov")
        await job.task?.value

        #expect(job.state == .cancelled)
        for c in rig.copies.dropFirst() {
            #expect(FileManager.default.fileExists(atPath: c.fullPath), "put back: \(c.filename)")
            #expect((try? Data(contentsOf: URL(fileURLWithPath: c.fullPath))) == Data(rig.bytes))
            #expect(c.duplicateDisposition == .extraCopy)
        }
        #expect(quarantineFolders(in: rig.dir).isEmpty, "no half-state left behind")
        let plan = try #require(job.plan)
        #expect(plan.entries.map(\.status) == [.trashed, .pending, .pending], "\(plan.entries.map(\.status))")
        #expect(plan.isResumable && job.result.deleted == 1, "only the first pair, which had settled, went")
    }

    // MARK: Pause / quit / stop

    @Test func pausedAtABoundaryIsQuietForQuitAndThePlanIsOnDisk() async throws {
        let rig = makeRig("pausedquiet", copies: 3, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)
        let center = MediaFileOperationsCenter()
        let probe = Probe()
        probe.barrierFor = ["copy1.mov"]
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        center.add(job)
        job.start()
        await waitUntil { probe.hasBlocked("copy1.mov") }

        // Pause mid-file: it is requested, not yet in effect.
        job.pause()
        #expect(job.isPaused && !job.isQuiescentForQuit && job.isMidPair)
        #expect(job.subtitle.hasPrefix("Pausing — finishing the current file (1 of 3)"), Comment(rawValue: job.subtitle))
        #expect(center.runningCount == 1, "mid-file it still counts")
        probe.release("copy1.mov")
        await waitUntil { job.isQuiescentForQuit }

        #expect(job.isQuiescentForQuit && job.state == .running && !job.isMidPair)
        #expect(job.subtitle.hasPrefix("Paused at 1 of 3 · "), Comment(rawValue: job.subtitle))
        #expect(center.runningCount == 0, "a paused, idle delete job is not a reason to warn on quit")
        #expect(center.activeCount == 1 && center.quiescentDeleteDuplicates.count == 1 && !center.hasDeleteDuplicatesMidPair)
        #expect(job.pausedForQuitLogLine == "delete duplicates paused at 1 of 3 — plan kept, resume at next launch")
        let plan = try #require(job.plan)
        let onDisk = try DeleteDuplicatesPlanStore.load(url: DeleteDuplicatesPlanStore.planURL(for: plan.id, root: rig.root))
        #expect(onDisk.isResumable && onDisk.entries.map(\.status) == [.trashed, .pending, .pending])
        #expect(!FileManager.default.fileExists(atPath: rig.copies[0].fullPath) && FileManager.default.fileExists(atPath: rig.copies[1].fullPath))

        job.resume()
        await job.task?.value
        #expect(job.result.deleted == 3)
    }

    @Test func finishThisFileThenQuitLandsThePairAndSuspendsThePlan() async throws {
        let rig = makeRig("finishquit", copies: 3, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)
        let center = MediaFileOperationsCenter()
        let probe = Probe()
        probe.barrierFor = ["copy1.mov"]
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        center.add(job)
        job.start()
        await waitUntil { probe.hasBlocked("copy1.mov") }
        #expect(center.hasDeleteDuplicatesMidPair && center.runningCount == 1)
        #expect(MediaFileOperationsCenter.quitInformativeText(running: 1, deleteDuplicatesActive: true, midPair: true)
                    .contains("Finish this file, then quit"))

        center.finishInFlightThenSuspendForQuit()
        #expect(job.quitRequested && job.finishInFlightForQuit && job.state == .cancelling)
        #expect(job.subtitle.hasPrefix("Finishing the current file, then quitting"), Comment(rawValue: job.subtitle))
        probe.release("copy1.mov")
        let settled = await center.waitForDeleteDuplicatesToSettle(deadline: 10)

        #expect(settled && job.state == .cancelled)
        #expect(job.subtitle.contains("Suspended for quit"), Comment(rawValue: job.subtitle))
        #expect(!FileManager.default.fileExists(atPath: rig.copies[0].fullPath), "the file in flight landed")
        #expect(FileManager.default.fileExists(atPath: rig.copies[1].fullPath) && FileManager.default.fileExists(atPath: rig.copies[2].fullPath))
        #expect(job.result.deleted == 1 && job.result.failed == 0)
        let plan = try #require(job.plan)
        let onDisk = try DeleteDuplicatesPlanStore.load(url: DeleteDuplicatesPlanStore.planURL(for: plan.id, root: rig.root))
        #expect(onDisk.finishedAt == nil && onDisk.outcome == nil && onDisk.entries.map(\.status) == [.trashed, .pending, .pending])
        #expect(rig.model.pendingDeleteDuplicatesResume?.id == plan.id, "offered to resume")
        #expect(quarantineFolders(in: rig.dir).isEmpty)
    }

    @Test func stopKeepsThePlanResumableByDefaultAndOffersItAtOnce() async throws {
        let rig = makeRig("stopkeep", copies: 3, keeperFixity: true); defer { rig.cleanup() }
        addVerifiedArchiveFamily(to: rig.model, keeper: rig.keeper)
        let probe = Probe()
        probe.barrierFor = ["copy2.mov"]
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        job.start()
        await waitUntil { probe.hasBlocked("copy2.mov") }

        job.cancel()                                      // the row's Stop, "keep the rest for later"
        #expect(job.stopKeepingPlan && !job.discardRequested && job.state == .cancelling)
        probe.release("copy2.mov")
        await job.task?.value

        #expect(job.state == .cancelled)
        #expect(job.subtitle == "Stopped — 1 moved to the Trash; 2 remaining kept for later (Resume in Media File Operations)", Comment(rawValue: job.subtitle))
        #expect(job.result.deleted == 1 && job.result.failed == 0, "nothing is counted as not done")
        #expect(FileManager.default.fileExists(atPath: rig.copies[1].fullPath), "the file in flight was put back")
        #expect(rig.copies[1].duplicateDisposition == .extraCopy)
        let plan = try #require(job.plan)
        let onDisk = try DeleteDuplicatesPlanStore.load(url: DeleteDuplicatesPlanStore.planURL(for: plan.id, root: rig.root))
        #expect(onDisk.finishedAt == nil && onDisk.outcome == nil, "still resumable")
        #expect(onDisk.entries.map(\.status) == [.trashed, .pending, .pending], "\(onDisk.entries.map(\.status))")
        #expect(onDisk.entries[1].note.contains("interrupted by Stop"))
        #expect(onDisk.log.contains { $0.hasPrefix("Suspended by Stop with 2 remaining") })
        #expect(!FileManager.default.fileExists(atPath: DeleteDuplicatesPlanStore.doneURL(for: plan.id, root: rig.root).path), "never filed as done")
        #expect(rig.model.pendingDeleteDuplicatesResume?.id == plan.id, "offered at once, not only at the next launch")
        let console = await consoleText(rig.model)
        #expect(console.contains("Stopped while verifying copy2.mov — put back"))
        #expect(console.contains("suspended for Stop: 1 moved to the Trash, 2 remaining — kept"))

        // And the resume picks up exactly there.
        let center = MediaFileOperationsCenter()
        let resumed = center.resumeDeleteDuplicates(plan: onDisk, model: rig.model, planRoot: rig.root)
        await resumed.task?.value
        #expect(resumed.result.deleted == 2 && resumed.plan?.outcome == "completed")
    }
}

// MARK: - Codex follow-up on 90a54fb0: P1 #4, P1 #5, P2 #6

@Suite("Delete Duplicates — codex follow-up P1 #4 / P1 #5 / P2 #6", .serialized)
@MainActor
struct DeleteDuplicatesCodexFollowupTests {

    private struct Rig {
        let dir: URL
        let root: URL
        let model: VideoScanModel
        let keeper: VideoRecord
        let copies: [VideoRecord]
        let bytes: [UInt8]
        func cleanup() { try? FileManager.default.removeItem(at: dir) }
    }

    /// keeper (+ archive family) and `copyBytes` extras — each entry is the
    /// bytes of one copy, so a look-alike can be placed anywhere.
    private func makeRig(_ label: String, copyBytes: [[UInt8]], keeperFixity: Bool, size: Int = fileSize) -> Rig {
        let dir = tempDir(label)
        let root = dir.appendingPathComponent("plans", isDirectory: true)
        let bytes = (0..<size).map { UInt8($0 % 197) }
        let keeperURL = dir.appendingPathComponent("keeper.mov"); write(keeperURL, bytes)
        let group = UUID()
        let model = makeModel(dir)
        let keeper = dupRecord(path: keeperURL.path, size: Int64(size), group: group, disposition: .keep)
        if keeperFixity {
            keeper.contentFixity = ContentFixity.captured(path: keeperURL.path, digest: plainSHA256(keeperURL), byteCount: Int64(size))
        }
        var copies: [VideoRecord] = []
        for (i, b) in copyBytes.enumerated() {
            let c = dir.appendingPathComponent("copy\(i + 1).mov"); write(c, b)
            copies.append(dupRecord(path: c.path, size: Int64(b.count), group: group, disposition: .extraCopy))
        }
        model.records = [keeper] + copies
        addVerifiedArchiveFamily(to: model, keeper: keeper)
        return Rig(dir: dir, root: root, model: model, keeper: keeper, copies: copies, bytes: bytes)
    }

    /// P1 #4: Stop lands EXACTLY between the quarantine-ticket save and
    /// phase 2 — no worker is running to cancel. Phase 2 must not start:
    /// the file is put back, the row is pending, nothing is unlinked.
    @Test func stopBetweenTheTicketSaveAndPhaseTwoPutsTheFileBack() async throws {
        for quit in [false, true] {
            let rig = makeRig("between-\(quit)", copyBytes: [], keeperFixity: true)
            defer { rig.cleanup() }
            let bytes = rig.bytes
            let c = rig.dir.appendingPathComponent("copy1.mov"); write(c, bytes)
            let copy = dupRecord(path: c.path, size: Int64(fileSize), group: rig.keeper.duplicateGroupID!, disposition: .extraCopy)
            rig.model.records.append(copy)
            let probe = Probe()
            let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
            job.testHookAfterQuarantineSaved = { [weak job] _ in
                if quit { job?.stopForQuit() } else { job?.cancel() }
            }
            job.start()
            await job.task?.value

            #expect(job.state == .cancelled, "\(quit ? "quit" : "stop"): \(job.state)")
            #expect(FileManager.default.fileExists(atPath: c.path), "\(quit ? "quit" : "stop"): put back, not unlinked")
            #expect((try? Data(contentsOf: c)) == Data(bytes))
            #expect(quarantineFolders(in: rig.dir).isEmpty)
            #expect(probe.blocks("quarantine") == 6, "the held file's two reads happened (GH #504 D3a); phase 2 did not")
            let plan = try #require(job.plan)
            #expect(plan.entries[0].status == .pending, "\(plan.entries[0].status): \(plan.entries[0].note)")
            #expect(plan.entries[0].quarantineDirectory == nil)
            #expect(plan.isResumable && job.result.deleted == 0)
            #expect(copy.duplicateDisposition == .extraCopy)
            let onDisk = try DeleteDuplicatesPlanStore.load(url: DeleteDuplicatesPlanStore.planURL(for: plan.id, root: rig.root))
            #expect(onDisk.entries[0].status == .pending && onDisk.outcome == nil)
        }
    }

    /// P1 #5: a crash left the file in quarantine with a valid ticket;
    /// before the resume, the pair's eligibility changed (keeper no longer
    /// the keeper / target re-marked Keep). The file is put back FIRST,
    /// then the row is refused / skipped — never stranded, and the plan
    /// is filed as usual.
    @Test func resumePutsAQuarantinedFileBackBeforeDecidingEligibility() async throws {
        for variant in ["keeperChanged", "targetKeep"] {
            let rig = makeRig("recover-\(variant)", copyBytes: [], keeperFixity: true)
            defer { rig.cleanup() }
            let c = rig.dir.appendingPathComponent("copy1.mov"); write(c, rig.bytes)
            let target = dupRecord(path: c.path, size: Int64(fileSize), group: rig.keeper.duplicateGroupID!, disposition: .extraCopy)
            rig.model.records.append(target)
            var e = DeleteDuplicatesPlan.Entry(id: target.id, path: target.fullPath, filename: target.filename, sizeBytes: target.sizeBytes,
                                               keeperID: rig.keeper.id, keeperPath: rig.keeper.fullPath, keeperFilename: rig.keeper.filename,
                                               keeperStamp: FileIdentityStamp.capture(path: rig.keeper.fullPath))
            var plan = DeleteDuplicatesPlan(volumePath: rig.dir.path, catalogLocation: rig.model.catalogStore.fileLocation,
                                            crossVolumeMode: false, skippedBeforePlan: 0, summaryLine: "", entries: [e])
            // The crash: the file sits in the folder the plan names, with the stamp the plan recorded.
            let qdir = rig.dir.appendingPathComponent(
                DeleteDuplicatesJob.quarantineDirectoryName(planID: plan.id, entryID: target.id), isDirectory: true)
            try FileManager.default.createDirectory(at: qdir, withIntermediateDirectories: false)
            try FileManager.default.moveItem(at: c, to: qdir.appendingPathComponent("copy1.mov"))
            let stamp = try #require(FileIdentityStamp.capture(path: qdir.appendingPathComponent("copy1.mov").path))
            plan.setQuarantined(target.id, directory: qdir.path, stamp: stamp)
            e = plan.entries[0]
            try DeleteDuplicatesPlanStore.save(plan, root: rig.root)

            // Eligibility changes between sessions.
            if variant == "keeperChanged" { rig.keeper.duplicateDisposition = .review } else { target.duplicateDisposition = .keep }

            let job = DeleteDuplicatesJob(model: rig.model, resuming: plan, planRoot: rig.root)
            job.start()
            await job.task?.value

            let after = try #require(job.plan)
            #expect(FileManager.default.fileExists(atPath: c.path), "\(variant): the file is back at its original path")
            #expect((try? Data(contentsOf: c)) == Data(rig.bytes))
            #expect(!FileManager.default.fileExists(atPath: qdir.path), "\(variant): the quarantine folder is gone")
            #expect(after.entries[0].quarantineDirectory == nil, "\(variant): the row no longer names a folder")
            if variant == "keeperChanged" {
                #expect(after.entries[0].status == .refused && after.entries[0].note.contains("no longer this file's keeper"),
                        "\(after.entries[0].status): \(after.entries[0].note)")
            } else {
                #expect(after.entries[0].status == .skipped && after.entries[0].note.contains("no longer marked as an extra copy"),
                        "\(after.entries[0].status): \(after.entries[0].note)")
                #expect(target.duplicateDisposition == .keep, "a re-marked keeper is never touched")
            }
            #expect(job.result.deleted == 0)
            #expect(FileManager.default.fileExists(
                atPath: DeleteDuplicatesPlanStore.doneURL(for: plan.id, root: rig.root).appendingPathComponent("plan.json").path),
                "\(variant): nothing stranded — the plan is filed as done")
            let console = await consoleText(rig.model)
            #expect(console.contains("Restored copy1.mov from"), variant == "keeperChanged" ? "keeperChanged" : "targetKeep")
        }
    }

    /// P1 #5, the other half: a quarantined file that CANNOT be put back
    /// (its stamp no longer matches the record) keeps the row naming its
    /// folder, and the plan is never filed under done/.
    @Test func aStrandedQuarantineKeepsThePlanOutOfDone() async throws {
        let rig = makeRig("stranded", copyBytes: [], keeperFixity: true); defer { rig.cleanup() }
        let c = rig.dir.appendingPathComponent("copy1.mov"); write(c, rig.bytes)
        let target = dupRecord(path: c.path, size: Int64(fileSize), group: rig.keeper.duplicateGroupID!, disposition: .extraCopy)
        rig.model.records.append(target)
        let entry = DeleteDuplicatesPlan.Entry(id: target.id, path: target.fullPath, filename: target.filename, sizeBytes: target.sizeBytes,
                                               keeperID: rig.keeper.id, keeperPath: rig.keeper.fullPath, keeperFilename: rig.keeper.filename,
                                               keeperStamp: FileIdentityStamp.capture(path: rig.keeper.fullPath))
        var plan = DeleteDuplicatesPlan(volumePath: rig.dir.path, catalogLocation: rig.model.catalogStore.fileLocation,
                                        crossVolumeMode: false, skippedBeforePlan: 0, summaryLine: "", entries: [entry])
        let qdir = rig.dir.appendingPathComponent(SignatureVerification.quarantineDirectoryPrefix + "recorded", isDirectory: true)
        try FileManager.default.createDirectory(at: qdir, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: c, to: qdir.appendingPathComponent("copy1.mov"))
        // The recorded stamp is not the file's: recovery must refuse to move it.
        plan.setQuarantined(target.id, directory: qdir.path,
                            stamp: FileIdentityStamp(device: 1, inode: 2, size: Int64(fileSize), mtimeNs: 3, ctimeNs: 4))
        try DeleteDuplicatesPlanStore.save(plan, root: rig.root)
        target.duplicateDisposition = .keep     // eligibility changed too — irrelevant to recovery

        let job = DeleteDuplicatesJob(model: rig.model, resuming: plan, planRoot: rig.root)
        job.start()
        await job.task?.value

        let after = try #require(job.plan)
        #expect(after.entries[0].status == .refused && after.entries[0].note.contains("left in quarantine"), "\(after.entries[0].note)")
        #expect(after.entries[0].quarantineDirectory == qdir.path, "the row still names where the file is")
        #expect(FileManager.default.fileExists(atPath: qdir.appendingPathComponent("copy1.mov").path), "left where it is, untouched")
        #expect(!FileManager.default.fileExists(atPath: DeleteDuplicatesPlanStore.doneURL(for: plan.id, root: rig.root).path),
                "a plan with a stranded row is never filed as done")
        #expect(FileManager.default.fileExists(atPath: DeleteDuplicatesPlanStore.planURL(for: plan.id, root: rig.root).path))
        let console = await consoleText(rig.model)
        #expect(console.contains("still in quarantine and could not be put back"))
    }

    /// GH #504 D2 (2026-11-21) — REVERSES codex follow-up P2 #6. A keeper
    /// without a stored fixity is read in full by its first pair; when that
    /// pair is REFUSED (a look-alike that differs past the head compare),
    /// the keeper's digest is NOT published: it came from a comparison that
    /// did not verify, and a stored keeper digest is removal authority for
    /// every later pair. The next pair reads the keeper again, verifies, and
    /// only then is the fixity stored; the pair after that is single-read.
    /// The price is one more keeper read per refused look-alike.
    @Test func refusedFirstPairPublishesNoKeeperFixityTheNextVerifiedPairDoes() async throws {
        // Past the 4 MiB head compare, so the look-alike costs a FULL read
        // of both files before it is refused (5 blocks, differing in the 5th).
        let size = blockSize * 5
        let bytes = (0..<size).map { UInt8($0 % 197) }
        var lookalike = bytes; lookalike[blockSize * 4 + 500] ^= 0x5A
        let rig = makeRig("refusedfirst", copyBytes: [lookalike, bytes, bytes], keeperFixity: false, size: size)
        defer { rig.cleanup() }
        let probe = Probe()
        let job = DeleteDuplicatesJob(model: rig.model, volumePath: rig.dir.path, hooks: probe.hooks, planRoot: rig.root)
        job.start(); await job.task?.value

        let plan = try #require(job.plan)
        #expect(plan.entries.map(\.status) == [.refused, .trashed, .trashed], "\(plan.entries.map(\.status))")
        #expect(probe.blocks("keeper") == 15, "the refused pair's read is not kept (5); the second pair reads the keeper again, twice because it verifies (10) — \(probe.blocks("keeper")) blocks")
        #expect(probe.opens(of: rig.keeper.fullPath) == 5, "head compare + one full read (refused pair), head compare + two full reads (verified pair) — \(probe.opens(of: rig.keeper.fullPath))")
        #expect(probe.blocks("duplicate") == 10, "the first two pairs read their file at its path")
        #expect(probe.blocks("quarantine") == 15, "the second pair's re-read in quarantine (5) + the third pair's two reads there (10)")
        #expect(plan.entries[1].keeperMatchedByStoredFixity != true, "the second pair read the keeper itself")
        #expect(plan.entries[2].keeperMatchedByStoredFixity == true, "the third pair stands on the fixity the second pair verified")
        let fixity = try #require(rig.keeper.contentFixity, "published by the pair that VERIFIED")
        #expect(fixity.stampMatches(path: rig.keeper.fullPath))
        #expect(fixity.digest == SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined())
        #expect(rig.copies[0].duplicateDisposition == .review)
    }
}
