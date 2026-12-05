// AnalyzeReclaimableTests.swift
// The Storage tab's Reclaimable card arithmetic (Phase A trial, 2026-10-02).
//
// Five-dimension coverage (CLAUDE.md checklist):
//   Logic     — which extra copies count (same-drive keeper; cross-drive
//               only with the toggle AND only where the Delete planner's
//               cross-drive rule would take them — GH #263 item 2), bytes,
//               the verified-copies floor,
//               rows short of two, offline siblings, the knowledge line
//               (never checked / last checked / policy stale), and that
//               the survival rule QUOTES DeletionTierDecision's constants.
//   Scale     — 100k records, 2k dup groups, explicit budget.
//   Truth     — the card's count IS the Delete selection's, on a live model
//               in working-copy mode (AnalyzeReclaimableWorkingCopyRuleTests).
//   Isolation — pure functions; no filesystem, no defaults.
//   Sensor    — AnalyzePanelSensorTests.swift (source-level).
// Media matrix: N/A — catalog metadata only.
//
// Suites: AnalyzeReclaimableLogicTests · AnalyzeReclaimableWorkingCopyRuleTests ·
//         AnalyzeReclaimableScaleTests

import Foundation
import Testing
@testable import VideoScan

private let GB: Int64 = 1_073_741_824
private let mounted: Set<String> = ["/", "/Volumes/SanDisk", "/Volumes/LaCie"]

private func row(_ path: String, bytes: Int64 = GB, extra: Bool = false, keeper: Bool = false,
                 group: UUID? = nil, digest: Bool = false, checked: Date? = nil) -> ReclaimableInput {
    ReclaimableInput(fullPath: path, sizeBytes: bytes, isExtraCopy: extra, isKeeper: keeper,
                     groupID: group, hasUsableDigest: digest, dupAnalyzedAt: checked)
}

/// LaCie is listed above SanDisk; nothing else is known to the policy.
private let laCieFirst = DuplicateKeeperPolicy(precedence: ["LaCie", "SanDisk"], facts: [:])

private func compute(_ inputs: [ReclaimableInput], volume: String = "/Volumes/SanDisk",
                     crossMode: Bool = false, policy: DuplicateKeeperPolicy = laCieFirst,
                     now: Date = Date(timeIntervalSince1970: 100_000)) -> ReclaimableEstimate {
    ReclaimableCalculator.compute(inputs: inputs, volumeRoot: volume, mountedRoots: mounted,
                                  alsoCleanUpWorkingCopies: crossMode, workingCopyPolicy: policy, now: now)
}

@Suite("Reclaimable — which copies count")
struct AnalyzeReclaimableLogicTests {

    @Test func sameDriveExtraCopiesCountWithBytesAndVerifiedFloor() {
        let g = UUID()
        let e = compute([
            row("/Volumes/SanDisk/keep.mov", keeper: true, group: g, digest: true, checked: Date(timeIntervalSince1970: 90_000)),
            row("/Volumes/SanDisk/copy1.mov", bytes: 2 * GB, extra: true, group: g, checked: Date(timeIntervalSince1970: 95_000)),
            row("/Volumes/LaCie/copy2.mov", extra: true, group: g, digest: true),      // another drive — a verified sibling
            row("/Volumes/SanDisk/unrelated.mov", checked: Date(timeIntervalSince1970: 80_000)),
        ])
        #expect(e.copies == 1, "only the SanDisk extra copy is reclaimable here")
        #expect(e.bytes == 2 * GB)
        #expect(e.verifiedFloor == 2, "keeper + LaCie copy carry usable digests; the row itself does not")
        #expect(e.copiesShortOfTwo == 0)
        // ByteCountFormatter's own words for the size (decimal GB), then ours.
        #expect(e.headline == "\(ByteCountFormatter.string(fromByteCount: 2 * GB, countStyle: .file)) in 1 duplicate copy on this drive")
        #expect(e.headline.hasSuffix("in 1 duplicate copy on this drive"))
        #expect(e.copiesLine == "each has 2+ verified copies elsewhere")
        #expect(e.volumeFiles == 3)
        #expect(e.neverChecked == 0)
        #expect(e.lastChecked == Date(timeIntervalSince1970: 95_000))
    }

    @Test func crossDriveKeeperCountsOnlyWithTheWorkingCopiesToggle() {
        let g = UUID()
        let inputs = [
            row("/Volumes/LaCie/master.mov", keeper: true, group: g, digest: true),
            row("/Volumes/SanDisk/working.mov", extra: true, group: g),
        ]
        #expect(compute(inputs).copies == 0, "toggle off: the keeper is on another drive")
        let on = compute(inputs, crossMode: true)
        #expect(on.copies == 1)
        #expect(on.verifiedFloor == 1)
        #expect(on.copiesShortOfTwo == 0, "keep one: the verified keeper elsewhere is enough for the Trash")
        #expect(on.copiesLine == "each has 1+ verified copy elsewhere")
    }

    @Test func offlineSiblingsAreNotVerifiedAndAreReported() {
        let g = UUID()
        let e = compute([
            row("/Volumes/SanDisk/keep.mov", keeper: true, group: g, digest: true),
            row("/Volumes/SanDisk/copy.mov", extra: true, group: g),
            row("/Volumes/Gone/copy2.mov", extra: true, group: g, digest: true),   // drive not mounted
        ])
        #expect(e.copies == 1)
        #expect(e.verifiedFloor == 1, "the offline sibling's digest does not count")
        #expect(e.copiesWithOfflineSiblings == 1)
        #expect(e.copiesLine == "each has 1+ verified copy elsewhere", "keep one: the keeper alone is enough")
    }

    @Test func aRowWithItsOwnDigestDoesNotCountItself() {
        let g = UUID()
        let e = compute([
            row("/Volumes/SanDisk/keep.mov", keeper: true, group: g, digest: true),
            row("/Volumes/SanDisk/copy.mov", extra: true, group: g, digest: true),
        ])
        #expect(e.verifiedFloor == 1)
    }

    @Test func groupsWithoutAKeeperAreNotOffered() {
        let g = UUID()
        let e = compute([row("/Volumes/SanDisk/orphan.mov", extra: true, group: g)])
        #expect(e.copies == 0)
        #expect(e.verifiedFloor == nil)
        #expect(e.headline == "No duplicate copies to reclaim on this drive")
        #expect(e.copiesLine == "")
    }

    @Test func hiddenRowsAreNotInTheProjection() async {
        // The projection drops purged / set-aside / superseded rows before
        // the calculator sees them — proven on live records.
        await MainActor.run {
            let live = VideoRecord(); live.fullPath = "/Volumes/SanDisk/a.mov"
            let purged = VideoRecord(); purged.fullPath = "/Volumes/SanDisk/b.mov"; purged.purgedAt = Date()
            let aside = VideoRecord(); aside.fullPath = "/Volumes/SanDisk/c.mov"; aside.setAsideReason = "photo"
            let inputs = ReclaimableCalculator.project([live, purged, aside])
            #expect(inputs.map(\.fullPath) == ["/Volumes/SanDisk/a.mov"])
        }
    }

    @Test func knowledgeLineWords() {
        let now = Date(timeIntervalSince1970: 100_000)
        var e = ReclaimableEstimate()
        #expect(e.knowledgeLine(policyStale: false, now: now) == "Duplicate knowledge: nothing catalogued here")
        e.volumeFiles = 10
        e.neverChecked = 10
        #expect(e.knowledgeLine(policyStale: false, now: now) == "Duplicate knowledge: 10 files never checked")
        e.neverChecked = 3
        e.lastChecked = now.addingTimeInterval(-7_200)
        // The relative phrase ("2 hr. ago") is the system formatter's and
        // locale-dependent; pin the structure around it.
        let stale = e.knowledgeLine(policyStale: false, now: now)
        #expect(stale.hasPrefix("Duplicate knowledge: last checked "), "\(stale)")
        #expect(!stale.contains("current"), "never-checked files mean NOT current")
        #expect(stale.hasSuffix(" · 3 files never checked"), "\(stale)")
        e.neverChecked = 0
        let current = e.knowledgeLine(policyStale: false, now: now)
        #expect(current.hasPrefix("Duplicate knowledge: current · last checked "), "\(current)")
        let policy = e.knowledgeLine(policyStale: true, now: now)
        #expect(!policy.contains("current"), "a changed keeper policy means NOT current")
        #expect(policy.hasSuffix(" · keeper policy changed since the last check"), "\(policy)")
    }

    /// The card prints the RULE, quoted from the tier decision's constants
    /// — never a paraphrase that could drift from the code.
    @Test func survivalRuleQuotesDeletionTierDecision() {
        // Keep one, Trash only (2026-10-09).
        #expect(DeletionTierDecision.minimumForTrash == 1)
        #expect(ReclaimableEstimate.survivalRule == DeletionTierDecision.ruleSentence)
        #expect(ReclaimableEstimate.survivalRule.contains("at least one verified copy remains")
                && ReclaimableEstimate.survivalRule.contains("Nothing is ever deleted outright"))
    }

    @Test func internalFolderTargetIsItsOwnDrive() {
        let g = UUID()
        let e = compute([
            row("/Users/rick/Movies/keep.mov", keeper: true, group: g, digest: true),
            row("/Users/rick/Movies/copy.mov", extra: true, group: g),
        ], volume: "/Users/rick/Movies/")
        #expect(e.copies == 1)
        #expect(e.volumeFiles == 2)
    }
}

// MARK: - Working copies: the Delete planner's cross-drive rule (GH #263 item 2)

@Suite("Reclaimable — a working copy counts only when the Delete planner would take it (GH #263)")
struct AnalyzeReclaimableWorkingCopyRuleTests {

    private func pair(keeperOn drive: String, bytes: Int64 = GB) -> [ReclaimableInput] {
        let g = UUID()
        return [row("/Volumes/\(drive)/master.mov", keeper: true, group: g, digest: true),
                row("/Volumes/SanDisk/working-\(drive).mov", bytes: bytes, extra: true, group: g)]
    }

    /// The bug: with the toggle on, every working copy was counted. Three
    /// copies on SanDisk; the run would check one.
    @Test func onlyTheCopiesThePlannersRuleTakesAreCounted() {
        let inputs = pair(keeperOn: "LaCie", bytes: 2 * GB)      // listed above SanDisk: taken
            + pair(keeperOn: "X9", bytes: 3 * GB)                 // a drive the policy knows nothing about
            + pair(keeperOn: "Gone", bytes: 5 * GB)               // unknown too (and not mounted)
        let e = compute(inputs, crossMode: true)
        #expect(e.copies == 1, "the card counted \(e.copies) working copies; the Delete run would check 1")
        #expect(e.bytes == 2 * GB, "the card said \(e.bytes) bytes could come back; the run would check \(2 * GB)")
        #expect(e.volumeFiles == 3, "every row on the drive is still a file on the drive")
    }

    /// Each refusal of `crossVolumeVerdict`, by the verdict the planner gives.
    @Test func eachRefusalOfTheRuleCountsNothing() {
        typealias Facts = DuplicateKeeperPolicy.VolumeFacts
        let rows: [(why: DuplicateKeeperPolicy.CrossVolumeVerdict, policy: DuplicateKeeperPolicy)] = [
            (.keeperVolumeUnknown, DuplicateKeeperPolicy(precedence: ["SanDisk"], facts: [:])),
            (.keeperVolumeUnknown, .unconfigured),
            (.keeperNotHigherRanked, DuplicateKeeperPolicy(precedence: ["SanDisk", "LaCie"], facts: [:])),
            (.keeperRetired, DuplicateKeeperPolicy(precedence: ["LaCie", "SanDisk"],
                                                   facts: ["/Volumes/LaCie": Facts(isReachable: true, isRetired: true)])),
            (.keeperOffline, DuplicateKeeperPolicy(precedence: ["LaCie", "SanDisk"],
                                                   facts: ["/Volumes/LaCie": Facts(isReachable: false)])),
        ]
        let inputs = pair(keeperOn: "LaCie")
        for row in rows {
            // The fixture is what it claims: the planner's own verdict.
            #expect(row.policy.crossVolumeVerdict(extraPath: "/Volumes/SanDisk", volumeRoot: "/Volumes/SanDisk",
                                                  keeperPath: "/Volumes/LaCie/master.mov", keeperRoot: "/Volumes/LaCie") == row.why)
            let e = compute(inputs, crossMode: true, policy: row.policy)
            #expect(e.copies == 0 && e.bytes == 0, "\(row.why): the run would skip it, the card counted \(e.copies)")
            #expect(e.headline == "No duplicate copies to reclaim on this drive")
        }
    }

    /// The rule is about working copies only: a copy whose keeper is on the
    /// same drive counts whatever the policy says, in either mode.
    @Test func sameDriveCopiesDoNotConsultThePolicy() {
        let g = UUID()
        let inputs = [row("/Volumes/SanDisk/keep.mov", keeper: true, group: g, digest: true),
                      row("/Volumes/SanDisk/copy.mov", extra: true, group: g)]
        for crossMode in [false, true] {
            #expect(compute(inputs, crossMode: crossMode, policy: .unconfigured).copies == 1)
        }
    }

    /// Isolation: a group with poisoned state — two keepers, a keeper that
    /// is also marked an extra copy, a negative size — neither traps nor
    /// counts a copy the rule refuses.
    @Test func poisonedGroupsNeitherTrapNorOvercount() {
        let g = UUID(), h = UUID()
        let e = compute([
            row("/Volumes/X9/k1.mov", keeper: true, group: g, digest: true),
            row("/Volumes/Gone/k2.mov", keeper: true, group: g),                   // a second keeper, last one wins
            row("/Volumes/SanDisk/copy.mov", bytes: -5, extra: true, group: g),
            row("/Volumes/SanDisk/both.mov", extra: true, keeper: true, group: h), // keeper AND extra, on this drive
        ], crossMode: true)
        #expect(e.copies == 1 && e.bytes == 1 * GB, "only the same-drive row counts: \(e.copies) copies, \(e.bytes) bytes")
    }

    // MARK: Review 12/04 — the card against a live model

    @MainActor private func liveModel(crossMode: Bool, precedence: [String]) -> VideoScanModel {
        let model = VideoScanModel()
        model.catalogStore = CatalogStore(directory: TestScratch.reserved("test_reclaimable_"))
        model.scanTargets.removeAll()
        model.duplicateKeeperSettings.alsoCleanUpWorkingCopies = crossMode
        model.duplicateKeeperSettings.volumePrecedence = precedence
        return model
    }

    @MainActor private func liveRecord(_ path: String, _ g: UUID, _ d: DuplicateDisposition, size: Int64 = 10) -> VideoRecord {
        let r = VideoRecord()
        r.fullPath = path
        r.filename = (path as NSString).lastPathComponent
        r.directory = (path as NSString).deletingLastPathComponent
        r.sizeBytes = size
        r.duplicateGroupID = g
        r.duplicateDisposition = d
        r.duplicateConfidence = .high
        return r
    }

    /// Exactly what VolumeDetailPane.recompute() hands the calculator.
    @MainActor private func card(_ model: VideoScanModel, volume: String, mounted: Set<String>) -> ReclaimableEstimate {
        let hold = model.duplicateDeletionHoldRule()
        let crossMode = model.duplicateKeeperSettings.alsoCleanUpWorkingCopies
        return ReclaimableCalculator.compute(
            inputs: ReclaimableCalculator.project(model.records, leftAlone: { hold($0) != nil }),
            volumeRoot: volume, mountedRoots: mounted, alsoCleanUpWorkingCopies: crossMode,
            workingCopyPolicy: crossMode ? model.duplicateKeeperPolicy() : .unconfigured)
    }

    /// TRUTH (reviewer's red test): the card is drawn for a scan target's
    /// path, which can be a FOLDER of a drive. "Same drive" by root equality
    /// counted a copy whose keeper is elsewhere on that drive; the selection
    /// (keeper INSIDE the chosen path) does not take it, in either mode.
    @Test(.scratchCleanup, arguments: [false, true])
    @MainActor func aFolderTargetsCardCountsWhatTheSelectionTakes(crossMode: Bool) {
        let model = liveModel(crossMode: crossMode, precedence: ["test_X"])
        let g = UUID(), h = UUID()
        model.records = [liveRecord("/Volumes/test_X/Other/keep.mov", g, .keep),
                         liveRecord("/Volumes/test_X/Sub/copy.mov", g, .extraCopy),
                         liveRecord("/Volumes/test_X/Sub/deep/keep2.mov", h, .keep, size: 7),
                         liveRecord("/Volumes/test_X/Sub/copy2.mov", h, .extraCopy, size: 7)]
        let volume = "/Volumes/test_X/Sub"
        let selection = model.duplicateDeletionSelection(onVolume: volume)
        #expect(selection.targets.map(\.filename) == ["copy2.mov"], "fixture: only the copy whose keeper is inside the folder")
        let e = card(model, volume: volume, mounted: ["/", "/Volumes/test_X"])
        #expect(e.copies == selection.targets.count,
                "working-copy mode \(crossMode): the card says \(e.copies) cop(ies) / \(e.bytes) bytes; Delete Duplicates on \(volume) selects \(selection.targets.count)")
        #expect(e.bytes == 7)
    }

    /// TRUTH (reviewer's red test, made a behaviour test): the card's count
    /// reads OTHER drives' facts. When the keeper's drive goes away the
    /// number changes (1 → 0), so the value the pane recomputes on must
    /// move — and the pane must be listening to it.
    @Test(.scratchCleanup) @MainActor func aKeeperDriveGoingAwayReachesTheCard() throws {
        let model = liveModel(crossMode: true, precedence: ["test_Listed", "test_Working"])
        let listed = CatalogScanTarget(searchPath: "/Volumes/test_Listed")
        let working = CatalogScanTarget(searchPath: "/Volumes/test_Working")
        model.scanTargets = [listed, working]
        listed.isReachable = true
        working.isReachable = true
        let g = UUID()
        model.records = [liveRecord("/Volumes/test_Listed/a.mov", g, .keep),
                         liveRecord("/Volumes/test_Working/a.mov", g, .extraCopy)]
        let volume = "/Volumes/test_Working"
        let mounted: Set<String> = ["/", volume, "/Volumes/test_Listed"]
        #expect(card(model, volume: volume, mounted: mounted).copies == 1, "fixture: one working copy the planner takes")
        let before = VolumeDetailPane.workingCopyRuleKey(model)

        // What eject / an unmount notification does.
        listed.isReachable = false
        model.notifyTargetsChanged()
        #expect(!listed.isReachable, "fixture: the notification did not put the drive back")
        #expect(model.duplicateDeletionSelection(onVolume: volume).targets.isEmpty, "fixture: the run now takes nothing")
        #expect(card(model, volume: volume, mounted: mounted).copies == 0, "fixture: a fresh estimate agrees")
        #expect(VolumeDetailPane.workingCopyRuleKey(model) != before,
                "the keeper's drive went away and the card's number changed (1 → 0), but the value the pane recomputes on did not move")

        let pane = try SourceTree.appSource(named: "VolumeDetailPane.swift")
        #expect(pane.contains(".onChange(of: Self.workingCopyRuleKey(model)) { _, _ in recompute() }"),
                "the pane does not recompute on that value — the card would keep the old number")
    }

    /// The key moves for each thing the planner's rule reads, and only then.
    @Test(.scratchCleanup) @MainActor func theRecomputeKeyFollowsEveryFactTheRuleReads() {
        let model = liveModel(crossMode: true, precedence: ["test_A", "test_B"])
        let a = CatalogScanTarget(searchPath: "/Volumes/test_A"), b = CatalogScanTarget(searchPath: "/Volumes/test_B")
        model.scanTargets = [a, b]
        // Assigning the targets re-reads reachability (these paths do not
        // exist); the fixture says "both connected" afterwards.
        a.isReachable = true
        b.isReachable = true
        var last = VolumeDetailPane.workingCopyRuleKey(model)
        func moved(_ what: String, _ change: () -> Void) {
            change()
            let now = VolumeDetailPane.workingCopyRuleKey(model)
            #expect(now != last, "\(what) did not move the key")
            last = now
        }
        moved("another drive disconnecting") { a.isReachable = false }
        moved("another drive retired") { a.retiredAt = Date(timeIntervalSince1970: 1) }
        moved("another drive's role") { b.role = .backup }
        moved("the drive order") { model.duplicateKeeperSettings.volumePrecedence = ["test_B", "test_A"] }
        moved("a drive added") { model.scanTargets.append(CatalogScanTarget(searchPath: "/Volumes/test_C")) }
        #expect(VolumeDetailPane.workingCopyRuleKey(model) == last, "nothing changed: the key is stable")
        // The Master Archive designation is in the same descriptor.
        let plain = DuplicateKeeperPolicy(precedence: [], facts: ["/Volumes/test_A": .init()])
        let archive = DuplicateKeeperPolicy(precedence: [], facts: ["/Volumes/test_A": .init(isMasterArchive: true)])
        #expect(plain.electionDescriptor != archive.electionDescriptor)
        // Toggle off: no other drive's fact can change the number, so none moves the key.
        model.duplicateKeeperSettings.alsoCleanUpWorkingCopies = false
        let off = VolumeDetailPane.workingCopyRuleKey(model)
        #expect(off != last)
        b.isReachable = false
        #expect(VolumeDetailPane.workingCopyRuleKey(model) == off)
    }

    /// TRUTH: the number on the card is the number of rows the Delete step
    /// selects on that drive — the same model, the same settings.
    @Test(.scratchCleanup) @MainActor func theCardCountsWhatTheDeleteSelectionTakes() {
        let model = VideoScanModel()
        model.catalogStore = CatalogStore(directory: TestScratch.reserved("test_reclaimable_"))
        model.duplicateKeeperSettings.alsoCleanUpWorkingCopies = true
        model.duplicateKeeperSettings.volumePrecedence = ["test_Listed"]
        func record(_ path: String, _ g: UUID, _ d: DuplicateDisposition, size: Int64) -> VideoRecord {
            let r = VideoRecord()
            r.fullPath = path
            r.filename = (path as NSString).lastPathComponent
            r.directory = (path as NSString).deletingLastPathComponent
            r.sizeBytes = size
            r.duplicateGroupID = g
            r.duplicateDisposition = d
            r.duplicateConfidence = .high
            return r
        }
        let a = UUID(), b = UUID(), c = UUID()
        model.records = [
            record("/Volumes/test_Listed/a.mov", a, .keep, size: 10),
            record("/Volumes/test_Working/a.mov", a, .extraCopy, size: 10),      // keeper's drive listed: taken
            record("/Volumes/test_Unlisted/b.mov", b, .keep, size: 100),
            record("/Volumes/test_Working/b.mov", b, .extraCopy, size: 100),     // keeper's drive unknown: skipped
            record("/Volumes/test_Working/c.mov", c, .keep, size: 1_000),
            record("/Volumes/test_Working/c-copy.mov", c, .extraCopy, size: 1_000), // same drive: taken
        ]
        let volume = "/Volumes/test_Working"
        let selection = model.duplicateDeletionSelection(onVolume: volume)
        #expect(selection.targets.count == 2 && selection.crossVolumeCount == 1, "fixture: the planner takes two of the three")
        let hold = model.duplicateDeletionHoldRule()
        let e = ReclaimableCalculator.compute(
            inputs: ReclaimableCalculator.project(model.records, leftAlone: { hold($0) != nil }),
            volumeRoot: volume, mountedRoots: ["/", volume, "/Volumes/test_Listed", "/Volumes/test_Unlisted"],
            alsoCleanUpWorkingCopies: model.duplicateKeeperSettings.alsoCleanUpWorkingCopies,
            workingCopyPolicy: model.duplicateKeeperPolicy())
        #expect(e.copies == selection.targets.count,
                "the card says \(e.copies) copies; the Delete step selects \(selection.targets.count)")
        #expect(e.bytes == selection.targets.reduce(0) { $0 + $1.sizeBytes })
        #expect(model.volumesWithDeletableDuplicates().first { $0.path == volume }?.count == e.copies,
                "the card and the Duplicates menu agree")
    }
}

@Suite("Reclaimable — scale")
struct AnalyzeReclaimableScaleTests {

    /// 100k records, 2,000 groups of ~25 spread over 4 drives — under 1 s
    /// in Debug (two passes over the inputs, one dictionary of groups).
    @Test func hundredThousandRowsUnderBudget() {
        let groups = (0..<2_000).map { _ in UUID() }
        var inputs: [ReclaimableInput] = []
        inputs.reserveCapacity(100_000)
        let drives = ["/Volumes/SanDisk", "/Volumes/LaCie", "/Volumes/X9", "/Volumes/Gone"]
        for i in 0..<100_000 {
            // Even rows belong to a group; the group's FIRST member (the
            // one in 0..<2000) is its keeper, every later one an extra copy.
            let inGroup = i % 2 == 0
            let g = inGroup ? groups[i % groups.count] : nil
            inputs.append(row("\(drives[i % 4])/f\(i % 30)/clip\(i).mov",
                              bytes: Int64(1 + i % 9) * 100_000_000,
                              extra: inGroup && i >= groups.count,
                              keeper: inGroup && i < groups.count,
                              group: g, digest: i % 3 == 0,
                              checked: i % 4 == 0 ? nil : Date(timeIntervalSince1970: Double(i))))
        }
        let start = ContinuousClock.now
        let e = ReclaimableCalculator.compute(inputs: inputs, volumeRoot: "/Volumes/SanDisk",
                                              mountedRoots: ["/", "/Volumes/SanDisk", "/Volumes/LaCie", "/Volumes/X9"],
                                              alsoCleanUpWorkingCopies: true,
                                              workingCopyPolicy: DuplicateKeeperPolicy(
                                                  precedence: ["LaCie", "X9", "Gone", "SanDisk"], facts: [:]))
        let elapsed = ContinuousClock.now - start
        #expect(e.volumeFiles == 25_000)
        #expect(e.copies > 0)
        #expect(elapsed < PerformanceLane.debugCeiling(.milliseconds(1_000)),
                "reclaimable estimate took \(elapsed) for 100k records — over the 1 s budget")
    }

    /// GH #263 item 2 at scale: 50k working copies on SanDisk whose keepers
    /// are spread over three other drives — the planner's rule is asked once
    /// per keeper drive (memo), so the same 1 s budget holds.
    @Test func hundredThousandRowsOfWorkingCopiesUnderBudget() {
        var inputs: [ReclaimableInput] = []
        inputs.reserveCapacity(100_000)
        let keeperDrives = ["/Volumes/LaCie", "/Volumes/X9", "/Volumes/Gone"]
        for i in 0..<50_000 {
            let g = UUID()
            inputs.append(row("\(keeperDrives[i % 3])/f\(i % 30)/clip\(i).mov", keeper: true, group: g, digest: true))
            inputs.append(row("/Volumes/SanDisk/f\(i % 30)/clip\(i).mov", bytes: 1_000, extra: true, group: g))
        }
        // LaCie outranks SanDisk; X9 ranks below it; Gone is unknown.
        let policy = DuplicateKeeperPolicy(precedence: ["LaCie", "SanDisk", "X9"], facts: [:])
        let start = ContinuousClock.now
        let e = ReclaimableCalculator.compute(inputs: inputs, volumeRoot: "/Volumes/SanDisk",
                                              mountedRoots: ["/", "/Volumes/SanDisk", "/Volumes/LaCie", "/Volumes/X9"],
                                              alsoCleanUpWorkingCopies: true, workingCopyPolicy: policy)
        let elapsed = ContinuousClock.now - start
        #expect(e.volumeFiles == 50_000)
        #expect(e.copies == 16_667 && e.bytes == 16_667_000, "only the copies whose keeper is on LaCie: \(e.copies)")
        #expect(elapsed < PerformanceLane.debugCeiling(.milliseconds(1_000)),
                "reclaimable estimate took \(elapsed) for 100k records — over the 1 s budget")
    }
}
