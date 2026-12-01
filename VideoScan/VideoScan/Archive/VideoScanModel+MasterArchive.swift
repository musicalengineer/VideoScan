// VideoScanModel+MasterArchive.swift
// Master Archive designation + Initialize + the promotion helpers the UI
// and the Promote job call on the main actor (design v2 —
// docs/archive_promotion_workflow.md §3, §4, §5.6).
//
//   Phase A: `initializeMasterArchive(at:)`, `clearMasterArchive()`,
//            the derived `masterArchiveTargetID` / `masterArchiveRootPath`.
//   Phase B: `masterArchiveCopy(of:)` / `promotionSource(of:)` (memoized
//            reverse index), `buildPromotePlan(for:)` (the confirmation
//            sheet's numbers), `requestPromote(recordIDs:)` (routes to the
//            sheet or the no-master alert), and `registerPromotedCopy(...)`
//            (the main-actor catalog step the job calls per file).
//
// The stored properties live in VideoScanModel.swift (extensions cannot
// add storage); the pure path/manifest rules live in MasterArchive.swift.

import Foundation
import os

private let masterArchiveLog = Logger(subsystem: "Rick-Breen.VideoScan",
                                      category: "masterArchive")

// MARK: - Provenance tag

/// The `VideoRecord.derivationKind` value stamped on every archive copy.
/// Additive — legacy derivation kinds ("trim", "rebuildAudio", …) are
/// untouched; the reverse index keys on this string.
enum ArchivePromotion {
    /// One definition, in VideoScanCore: the Date column reads it too
    /// (an archive copy shows its filed date).
    static let derivationKind = VideoRecord.archivePromotionDerivationKind
}

/// Initialize refusals (retired volume, scratch volume) — surfaced in the
/// sheet's error line. Filesystem errors propagate as CocoaError.
enum MasterArchiveError: Error, LocalizedError, Equatable {
    case refused(String)
    var errorDescription: String? {
        switch self { case .refused(let why): return why }
    }
}

// MARK: - UI payloads (model-driven sheets / alerts)

/// "Initialize as Master Archive…" sheet payload. `isNewTarget` is true
/// when the volume is not yet a scan target (the sheet's "Also add as
/// scan target" line is then always on).
struct MasterArchiveInitOffer: Identifiable, Equatable {
    let id = UUID()
    let targetPath: String
    let isNewTarget: Bool
    /// When the user got here from a refused Promote, re-offer that
    /// promotion after Initialize succeeds.
    var promoteAfterwards: [UUID] = []
}

/// The no-master refusal: which records the user tried to promote.
struct ArchivePromoteWithoutMaster: Identifiable, Equatable {
    let id = UUID()
    let recordIDs: [UUID]
}

/// The Promote confirmation sheet's payload — the plan the sheet renders
/// and the job executes.
struct ArchivePromoteRequest: Identifiable {
    let id = UUID()
    let plan: ArchivePromotePlan
}

/// Everything the confirmation sheet shows (spec §4): counts, bytes,
/// destination folders grouped, warnings, free-space verdict. Built once
/// on the main actor from the selection; pure value afterwards.
struct ArchivePromotePlan: Sendable {
    struct Entry: Sendable, Identifiable {
        var id: UUID { recordID }
        let recordID: UUID
        let filename: String
        let sizeBytes: Int64
        /// Destination folder (relative), before collision suffixing.
        let folder: String
        let dateHint: ArchiveDateHint
        let lowConfidenceDate: Bool
        /// Archival readiness (ArchiveReadiness, 2026-08-16): playable /
        /// audio / format / date + warnings. Computed once per plan entry.
        let readiness: ArchiveReadiness
    }
    enum Skip: Sendable, Equatable {
        case alreadyPromoted
        case isArchiveCopy
        case insideArchiveRoot
        case offline
        case purged

        /// True when the refusal is a settled fact about the record rather
        /// than a condition of the moment.
        ///
        /// Recommendation surfaces filter on THIS. `.offline` is excluded
        /// deliberately: a drive comes back, and testing reachability would
        /// mean a `stat` per record in a list that can run to thousands —
        /// the kind of O(records) work that must never reach a view body.
        /// The permanent four cost nothing but an index lookup.
        var isPermanent: Bool { self != .offline }
    }
    /// Archive-name overrides per record (Promote-Helper, Rick 2026-08-19):
    /// the slug used in that entry's destination filename in place of the
    /// original stem — "rename on the way to the archive; the master on
    /// disk is never touched". Absent/empty = keep the file's own stem.
    /// The date prefix and _NN collision suffix still apply.
    var archiveTitles: [UUID: String] = [:]
    /// Dates the reader typed on the promote sheet for entries the archive
    /// could not date itself (2026-08-31). Overrides the resolved hint,
    /// because a person who remembers 1947 knows more than an inference
    /// that found nothing. Absent means "no override" — NOT "undated".
    var archiveDateOverrides: [UUID: ArchiveDateHint] = [:]
    /// Whose date each override is (2026-09-27, PromoteDateChoice.swift):
    /// Rick's — typed, or taken from a copy's hand-entered date — is also
    /// written onto the archived copy's record. An override with NO source
    /// is placement-only (a machine proposal, e.g. the Angel's default).
    var archiveDateSources: [UUID: ArchiveDateSource] = [:]
    /// Display-only role labels ("Master", "Lossless Copy"…) for the
    /// naming rows in the confirmation sheet, set when the promote was
    /// launched from Assess Copies. Absent = the sheet shows filenames.
    var roleLabels: [UUID: String] = [:]
    let rootPath: String
    let entries: [Entry]
    let skipped: [(id: UUID, filename: String, reason: Skip)]
    let totalBytes: Int64
    let freeBytesAtRoot: Int64?
    /// "Archive anyway (I know this file)" — the user's explicit override
    /// that lets un-probeable entries through (Rick: never block except
    /// un-probeable, and even that within reason). Set by the sheet.
    var allowUnprobeable: Bool = false
    /// The files whose significant or broken issues the person acknowledged
    /// ("Archive anyway (I know this file)", per file — DECISIONS
    /// 2026-11-30). The JOB refuses a flawed file that is not in this set
    /// (PromoteToArchiveJob+Issues), whichever caller built the plan: the
    /// Promote sheet sets it from its tick, the Archive Angel from each
    /// row's own tick. Empty = nothing acknowledged.
    var acknowledgedFlawed: Set<UUID> = []

    // MARK: Readiness counters (O(selection))
    // The five audio counters are an exclusive partition of the selection
    // (Codex #300 F5): each entry's sound is in exactly one
    // ArchiveReadiness.SoundBucket, so they sum to `entries.count`.
    private func audioCount(_ bucket: ArchiveReadiness.SoundBucket) -> Int {
        entries.filter { $0.readiness.sound.bucket == bucket }.count
    }
    /// Promote measures it first (never checked, or the stored check does
    /// not describe this file).
    var audioNotVerifiedCount: Int { audioCount(.notChecked) }
    /// Sound Promote will refuse (damaged, silent, no stream, a video with
    /// no audio track and no accepting tag) — never a fact about the
    /// recording such as mono (Rick 2026-11-16).
    var audioProblemCount: Int { audioCount(.refused) }
    /// Sound on one side only / lopsided: passes, better balanced.
    var audioUnbalancedCount: Int { audioCount(.unbalanced) }
    /// Said, not a problem: a layout note (surround, two live tracks), or
    /// silence the owner's tag accepts.
    var audioNotedCount: Int { audioCount(.noted) }
    /// Checked and fine (plain, or mono).
    var audioFineCount: Int { audioCount(.fine) }
    var atRiskFormatCount: Int { entries.filter { if case .atRisk = $0.readiness.format { return true }; return false }.count }
    var dateWarningCount: Int { entries.filter { $0.readiness.date != .known }.count }
    var unprobeableCount: Int { entries.filter { $0.readiness.blocking }.count }

    var undatedCount: Int { entries.filter { $0.dateHint == .unknown }.count }
    var lowConfidenceCount: Int { entries.filter { $0.lowConfidenceDate }.count }
    var alreadyPromotedCount: Int {
        skipped.filter { $0.reason == .alreadyPromoted || $0.reason == .isArchiveCopy }.count
    }
    /// Folder → count, sorted by folder for the sheet's grouped list.
    var foldersGrouped: [(folder: String, count: Int)] {
        var counts: [String: Int] = [:]
        for e in entries { counts[e.folder, default: 0] += 1 }
        return counts.keys.sorted().map { ($0, counts[$0] ?? 0) }
    }
    /// Spec §5.2 — batch free-space check up front (10% headroom or 256 MB,
    /// whichever is larger, on top of the raw bytes).
    var requiredBytes: Int64 { totalBytes + max(totalBytes / 10, 256 << 20) }
    var hasEnoughFreeSpace: Bool {
        guard let free = freeBytesAtRoot else { return true }   // unknown → do not block
        return free >= requiredBytes
    }
}

// MARK: - Reverse index (memoized)

/// source-id → archive-copy record and copy-id → source-id, rebuilt at
/// most once per `RecordsVersion` (count catches add/remove,
/// `catalogMutationRevision` catches in-place stamps — see the model's
/// `promotionIndexVersion`, GH #481). Memory: two dictionaries of UUID → ref / UUID → UUID over the
/// promoted subset only — bytes per promoted record, not per record.
@MainActor
final class ArchivePromotionIndex {
    private var builtFor: RecordsVersion?
    private var copyBySource: [UUID: VideoRecord] = [:]
    private var copyByContentHash: [String: VideoRecord] = [:]
    private var copyByDupGroup: [UUID: VideoRecord] = [:]
    /// Full-file sha256 (lowercase) → archive copy. The ONE content key
    /// that proves identity (design #320); see `copy(withDigest:)`.
    private var copyByDigest: [String: VideoRecord] = [:]
    private var sourceByCopy: [UUID: UUID] = [:]
    /// Archive totals for the sidebar panel: promoted copies whose full-file
    /// fixity was recorded (i.e. verified at promotion), and their bytes.
    private(set) var verifiedCount = 0
    private(set) var verifiedBytes: Int64 = 0
    /// Copies present in the catalog WITHOUT a fixity record — should be
    /// zero; anything here was cataloged by rescan, not by Promote.
    private(set) var unverifiedCount = 0
    /// Rebuild counter, exposed for the scale test ("did N lookups do
    /// ONE rebuild?").
    private(set) var rebuildCount = 0

    func copy(ofSourceID id: UUID, in records: [VideoRecord], version: RecordsVersion) -> VideoRecord? {
        rebuildIfNeeded(records, version: version)
        return copyBySource[id]
    }

    /// Content-level fallback (Rick 2026-08-25: the MediaExpansion original
    /// of Mark's-birthday showed "not yet archived" while its byte-identical
    /// staging copy had been promoted and verified). Archived-ness is a
    /// property of the CONTENT, not of the path the promote happened to
    /// read. Two ways in, strongest first:
    ///   1. the record's segmented content hash equals an archive copy's;
    ///   2. the record sits in a High-confidence duplicate group whose
    ///      reasons include a hash match, and a member of that group is an
    ///      archive copy or was promoted.
    /// DISPLAY AND WORKLISTS ONLY. Nothing destructive keys off this — the
    /// delete paths stay full-verify gated (codex 8/12).
    func copy(ofContentOf rec: VideoRecord, in records: [VideoRecord], version: RecordsVersion) -> VideoRecord? {
        rebuildIfNeeded(records, version: version)
        if !rec.contentHash.isEmpty, let hit = copyByContentHash[rec.contentHash] { return hit }
        guard let group = rec.duplicateGroupID,
              rec.duplicateConfidence == .high,
              rec.duplicateReasons.localizedCaseInsensitiveContains("hash"),
              let hit = copyByDupGroup[group] else { return nil }
        return hit
    }

    /// The archive copy whose verified full-file sha256 is `digest`
    /// (lowercase hex), or nil. GH #190 at PLAN time (Rick 2026-10-07):
    /// a sibling of an archived file whose promote link was lost (its
    /// source record pruned) still carries the digest, and this finds it
    /// without reading a byte. O(1) after the per-version rebuild.
    func copy(withDigest digest: String, in records: [VideoRecord], version: RecordsVersion) -> VideoRecord? {
        rebuildIfNeeded(records, version: version)
        return copyByDigest[digest]
    }

    /// The full-file digest an archive copy is known by: the read-back
    /// digest Promote/Verify recorded, else its own fixity. sha256 only.
    nonisolated static func verifiedDigest(of rec: VideoRecord) -> String? {
        if let a = rec.archiveFixity, a.algorithm == ContentFixity.sha256, ArchiveDigestIndex.isSHA256(a.digest) {
            return a.digest.lowercased()
        }
        if let c = rec.contentFixity, c.algorithm == ContentFixity.sha256, ArchiveDigestIndex.isSHA256(c.digest) {
            return c.digest.lowercased()
        }
        return nil
    }

    func sourceID(ofCopyID id: UUID, in records: [VideoRecord], version: RecordsVersion) -> UUID? {
        rebuildIfNeeded(records, version: version)
        return sourceByCopy[id]
    }

    func invalidate() { builtFor = nil }

    struct Totals: Equatable {
        var verified: Int
        var verifiedBytes: Int64
        var unverified: Int
    }
    func totals(in records: [VideoRecord], version: RecordsVersion) -> Totals {
        rebuildIfNeeded(records, version: version)
        return Totals(verified: verifiedCount, verifiedBytes: verifiedBytes, unverified: unverifiedCount)
    }

    private func rebuildIfNeeded(_ records: [VideoRecord], version: RecordsVersion) {
        if builtFor == version { return }
        rebuildCount += 1
        copyBySource.removeAll(keepingCapacity: true)
        sourceByCopy.removeAll(keepingCapacity: true)
        copyByContentHash.removeAll(keepingCapacity: true)
        copyByDupGroup.removeAll(keepingCapacity: true)
        copyByDigest.removeAll(keepingCapacity: true)
        verifiedCount = 0; verifiedBytes = 0; unverifiedCount = 0
        for rec in records where rec.derivationKind == ArchivePromotion.derivationKind && !rec.isPurged {
            if rec.archiveFixity != nil {
                verifiedCount += 1
                verifiedBytes += rec.sizeBytes
            } else {
                unverifiedCount += 1
            }
            if !rec.contentHash.isEmpty { copyByContentHash[rec.contentHash] = rec }
            if let group = rec.duplicateGroupID { copyByDupGroup[group] = rec }
            if let digest = Self.verifiedDigest(of: rec) { copyByDigest[digest] = rec }
            guard let src = rec.derivedFrom else { continue }
            copyBySource[src] = rec
            sourceByCopy[rec.id] = src
        }
        // A promote SOURCE's dup group also points at its copy: the copy
        // itself often has no group yet (dup analysis ran before the promote).
        if !copyBySource.isEmpty {
            for rec in records where !rec.isPurged {
                guard let group = rec.duplicateGroupID, copyByDupGroup[group] == nil,
                      let copy = copyBySource[rec.id] else { continue }
                copyByDupGroup[group] = copy
            }
        }
        builtFor = version
    }
}

// MARK: - Model surface

extension VideoScanModel {

    // MARK: Designation

    /// The scan target designated as Master Archive (resolved by canonical
    /// path — target ids are per-launch and never persisted). nil when
    /// none or the target is gone.
    var masterArchiveTarget: CatalogScanTarget? {
        guard let path = masterArchive?.targetPath else { return nil }
        return scanTargets.first { Self.samePath($0.searchPath, path) }
    }

    /// Canonical path equality (standardized, trailing slash stripped).
    nonisolated static func samePath(_ a: String, _ b: String) -> Bool {
        PathScope.normalize(URL(fileURLWithPath: a).standardizedFileURL.path)
            == PathScope.normalize(URL(fileURLWithPath: b).standardizedFileURL.path)
    }

    /// Volume-identity refusal (codex R3 blocker 1): when the designation
    /// carries a volume UUID and its root path is reachable, the volume
    /// mounted there NOW must carry the SAME UUID. A different disk mounted
    /// at the same path (or a volume that no longer reports a UUID) is a
    /// hard refusal for every write path — Initialize on that path is fine
    /// (it re-designates), promotion is not. nil = identity OK / not
    /// checkable (no UUID recorded, or root offline).
    func masterArchiveIdentityRefusal() -> String? {
        guard let d = masterArchive, let expected = d.volumeUUID,
              FileManager.default.fileExists(atPath: d.rootPath) else { return nil }
        let current = MasterArchiveDesignation.volumeUUID(forPath: d.targetPath)
        guard current != expected else { return nil }
        let label = VolumeReachability.displayLabel(forPath: d.targetPath)
        let seen = current.map { "volume UUID \($0)" } ?? "a volume that reports no UUID"
        return "The volume mounted at \(label) (\(d.targetPath)) is NOT the Master Archive volume — it has \(seen), but the archive was initialized on volume UUID \(expected). Nothing will be written there. Connect the real archive volume, or re-run Initialize on this one to make it the master."
    }

    /// Volume-UUID-first re-resolution (codex QA R1 blocker 1 + R3
    /// blocker 1). Called at load, on every mount notification, and after
    /// an import. Outcomes:
    ///   - root reachable AND UUID matches (or no UUID recorded) → fine;
    ///   - root reachable but UUID differs → look for the REAL volume by
    ///     UUID under /Volumes and rehome to it; if it is not mounted, the
    ///     designation stays but `masterArchiveIdentityMismatch` is set
    ///     (the UI shows it; every write path refuses via
    ///     `masterArchiveIdentityRefusal`);
    ///   - root unreachable → look for the volume by UUID and rehome.
    func reresolveMasterArchiveMount() {
        defer { publishFamilyAssetConfiguration() }
        masterArchiveIdentityMismatch = nil
        guard let current = masterArchive, let uuid = current.volumeUUID else { return }
        let fm = FileManager.default
        let rootExists = fm.fileExists(atPath: current.rootPath)
        if rootExists, MasterArchiveDesignation.volumeUUID(forPath: current.targetPath) == uuid { return }
        // The stored target may be a folder inside a volume — recover the
        // volume-relative tail so a rename keeps the sub-folder.
        let mounts = (try? fm.contentsOfDirectory(atPath: "/Volumes")) ?? []
        for name in mounts {
            let mountPath = "/Volumes/\(name)"
            guard MasterArchiveDesignation.volumeUUID(forPath: mountPath) == uuid else { continue }
            let oldComps = URL(fileURLWithPath: current.targetPath).standardizedFileURL.pathComponents
            // "/Volumes/<old>/<tail…>" → keep <tail…> under the new mount.
            let tail = oldComps.count > 3 ? Array(oldComps[3...]) : []
            var newURL = URL(fileURLWithPath: mountPath, isDirectory: true)
            for comp in tail { newURL.appendPathComponent(comp) }
            let rehomed = current.rehomed(to: newURL.path)
            guard fm.fileExists(atPath: rehomed.rootPath),
                  !Self.samePath(rehomed.targetPath, current.targetPath) else { continue }
            masterArchive = rehomed
            noteCatalogRecordsMutated()
            saveCatalogDebounced()
            log("Master Archive volume found at \(rehomed.targetPath) (same volume UUID; was \(current.targetPath)).")
            // Designation moved → re-run the role pass (its M1 guards keep
            // the stale old-path target of THIS volume out of the queue).
            migrateVolumeRoles()
            masterArchiveLog.notice("rehomed master archive \(current.targetPath, privacy: .public) → \(rehomed.targetPath, privacy: .public)")
            return
        }
        if rootExists, let refusal = masterArchiveIdentityRefusal() {
            masterArchiveIdentityMismatch = refusal
            log("Master Archive: \(refusal)")
            masterArchiveLog.error("master archive identity mismatch at \(current.targetPath, privacy: .public)")
        }
    }

    /// The designated CatalogScanTarget's id, or nil.
    var masterArchiveTargetID: UUID? { masterArchiveTarget?.id }

    /// The master's scan target resolved by STABLE identity (codex R3
    /// major 8): canonical path first, then any target whose mounted
    /// volume carries the designation's UUID. nil = cannot be resolved —
    /// callers that need the retired/role state must REFUSE, not proceed
    /// (unknown state is not "not retired").
    func resolvedMasterArchiveTarget() -> CatalogScanTarget? {
        if let byPath = masterArchiveTarget { return byPath }
        guard let uuid = masterArchive?.volumeUUID else { return nil }
        return scanTargets.first { t in
            !t.searchPath.isEmpty && t.isReachable
                && MasterArchiveDesignation.volumeUUID(forPath: t.searchPath) == uuid
        }
    }

    /// `<target>/Breen_Family_Archive`, or nil when no master is set.
    var masterArchiveRootPath: String? { masterArchive?.rootPath }

    /// True when a Master Archive is designated AND its root folder is
    /// reachable right now (the promote job needs it online).
    var isMasterArchiveOnline: Bool {
        guard let root = masterArchiveRootPath else { return false }
        return FileManager.default.fileExists(atPath: root)
    }

    /// True when `target` is the designated Master Archive — drives the
    /// "Master Archive" chip on the volume row.
    func isMasterArchive(_ target: CatalogScanTarget) -> Bool {
        guard let path = masterArchive?.targetPath else { return false }
        return Self.samePath(target.searchPath, path)
    }

    /// Why a path may not become / serve as the Master Archive right now,
    /// or nil when it is fine. Retirement is `isRetired` (`retiredAt`),
    /// NEVER `role == .retired` (codex QA blocker 2 — two owners).
    func masterArchiveRefusal(forTargetPath path: String) -> String? {
        if let t = scanTargets.first(where: { Self.samePath($0.searchPath, path) }), t.isRetired {
            return "\(VolumeReachability.displayLabel(forPath: path)) is retired — reinstate it in the Volumes window before making it the Master Archive."
        }
        if CatalogScanTarget.isScratchVolumePath(path) {
            return "That's VideoScan's RAM-disk scratch volume — not a place for the archive."
        }
        return nil
    }

    /// What Initialize did — for the log line and the sheet's summary.
    struct MasterArchiveInitResult: Equatable {
        var createdPaths: [String] = []
        var addedScanTarget = false
        var rootPath: String
    }

    /// Initialize (spec §1 "one gesture"): designate `volumeOrFolderURL`
    /// as the Master Archive AND scaffold the tree + index files.
    /// Idempotent — re-running on an initialized volume creates nothing
    /// new and NEVER truncates the manifest (a hand-edited README stays
    /// too). Ensures a CatalogScanTarget exists (adds one for a
    /// never-seen volume) with role Archive; sets the designation; marks
    /// the catalog mutated and schedules a save.
    @discardableResult
    func initializeMasterArchive(at volumeOrFolderURL: URL) throws -> MasterArchiveInitResult {
        let targetPath = Self.canonicalDesignationPath(volumeOrFolderURL)
        // Read-only viewer (codex R3 blocker 2): no scaffold, no designation
        // — same refusal every other write path makes.
        if isReadOnly {
            log("Initialize Master Archive refused — this Mac is a read-only viewer of the catalog.")
            throw MasterArchiveError.refused("This Mac is a read-only viewer of the catalog — the Master Archive can only be initialized on the master Mac.")
        }
        if let refusal = masterArchiveRefusal(forTargetPath: targetPath) {
            throw MasterArchiveError.refused(refusal)
        }
        let rootURL = MasterArchiveLayout.rootURL(forTargetPath: targetPath)
        var result = MasterArchiveInitResult(rootPath: rootURL.path)

        result.createdPaths = try Self.scaffoldMasterArchive(rootURL: rootURL)

        // Scan target: add if never seen; either way it becomes role
        // Archive so the tree is cataloged like any volume.
        let target: CatalogScanTarget
        if let existing = scanTargets.first(where: { Self.samePath($0.searchPath, targetPath) }) {
            target = existing
        } else {
            target = CatalogScanTarget(searchPath: targetPath)
            scanTargets.append(target)
            persistScanTargets()
            result.addedScanTarget = true
        }
        // `.archive` is reserved for THE Master Archive and set only here
        // (taxonomy 2026-08-16) — never offered in a role picker.
        if target.role != .archive {
            target.role = .archive
        }
        // A target that was waiting in the reclassification queue (legacy
        // non-master Archive) is resolved by becoming the master.
        pendingRoleReclassifications.removeAll { $0 === target }
        persistScanDates()
        notifyTargetsChanged()
        refreshTargetReachability()

        let designation = MasterArchiveDesignation(
            targetPath: targetPath,
            rootPath: rootURL.path,
            volumeUUID: MasterArchiveDesignation.volumeUUID(forPath: targetPath))
        // Boot-disk folder or external volume, decided from the mount now
        // (codex #1642) so the snapshot is exact from the first moment.
        if ArchiveVolumeProtection.isProvenBootFolder(targetPath: designation.targetPath,
                                                      volumeUUID: designation.volumeUUID) {
            archiveVolumeSnapshotCache.provenBootFolder = designation
        }
        masterArchive = designation
        masterArchiveIdentityMismatch = nil
        noteCatalogRecordsMutated()
        saveCatalogDebounced()
        // Designation changed → a previous master (still `.archive`) is now
        // a non-master Archive → re-run the role pass so it is queued for
        // reclassification instead of waiting for the next launch (codex m3).
        migrateVolumeRoles()

        // Finder marker (best-effort; never fails Initialize).
        let badged = MasterArchiveIcon.apply(volumeOrFolderPath: targetPath, archiveRootPath: rootURL.path)
        if !badged.isEmpty { masterArchiveLog.info("initialize: Finder icon set on \(badged.count) path(s)") }

        let created = result.createdPaths.isEmpty
            ? "already initialized — nothing new created"
            : "created \(result.createdPaths.count) item(s)"
        log("Master Archive: \(rootURL.path) (\(created)\(result.addedScanTarget ? "; added as scan target" : "")).")
        masterArchiveLog.info("initialize: root=\(rootURL.path, privacy: .public) created=\(result.createdPaths.count) addedTarget=\(result.addedScanTarget)")
        return result
    }

    /// The path a designation is stored under: symlinks resolved
    /// (realpath) and the data-volume firmlink spelling folded back, so
    /// "/System/Volumes/Data/Volumes/FamilyArchive" or a symlink to it is
    /// stored as "/Volumes/FamilyArchive" (codex #1642). A path that does
    /// not resolve keeps its standardized spelling. One realpath on a path
    /// Rick just picked in an Open panel — the same cost as the UUID read
    /// Initialize already makes. Identity is still decided from the mount
    /// when the snapshot is built; this only keeps the stored text honest.
    nonisolated static func canonicalDesignationPath(_ url: URL) -> String {
        let standardized = PathScope.normalize(url.standardizedFileURL.path)
        if let id = ArchiveVolumeProtection.mountIdentityProbe(standardized) {
            return ArchiveVolumeProtection.canonical(id.resolvedPath)
        }
        return ArchiveVolumeProtection.canonical(standardized)
    }

    /// Import / bundle round-trip (codex QA blocker 1): a catalog.json or
    /// bundle carrying a designation seeds ours when we have none. An
    /// existing local designation is never overwritten silently — the
    /// user changes masters explicitly.
    func adoptImportedMasterArchive(_ imported: MasterArchiveDesignation?) {
        guard let imported, masterArchive == nil else { return }
        masterArchive = imported
        log("Adopted the imported Master Archive designation: \(imported.targetPath).")
        reresolveMasterArchiveMount()
        // Designation changed → the role picture changed (codex m3).
        migrateVolumeRoles()
    }

    /// Routes the catalog store's designation-guard lines (GH #167) through
    /// the one sink: console + catalog.log (`log`) and videoscan.log
    /// (`appLog`). Re-installed whenever `catalogStore` is swapped.
    func installDesignationAuditSink() {
        catalogStore.designationAudit = { [weak self] line in
            self?.log(line)
            appLog.write(line)
        }
    }

    /// v1 clear: forget the designation. The on-disk tree and its
    /// manifest are NOT touched (they are the archive; the app only
    /// forgets which volume it is). Records already promoted keep their
    /// links.
    func clearMasterArchive() {
        guard let current = masterArchive else { return }
        MasterArchiveIcon.remove(volumeOrFolderPath: current.targetPath, archiveRootPath: current.rootPath)
        // `.archive` means THE Master Archive; with no designation the
        // ex-master's role is meaningless — demote to Unassigned so it is
        // not mistaken for the master, and so it never lands in the
        // reclassification queue as a "legacy Archive" (codex m3).
        let exMaster = resolvedMasterArchiveTarget() ?? masterArchiveTarget
        // GH #167: the ONE path allowed to remove the designation from
        // catalog.json. Without this the store refuses the save.
        // The reason is logged persistently: no path (codex 2026-10-02 #7).
        catalogStore.authorizeDesignationClear(reason: "Clear Master Archive")
        masterArchive = nil
        if let t = exMaster, t.role == .archive {
            t.role = .unassigned
            pendingRoleReclassifications.removeAll { $0 === t }
            persistScanDates()
            notifyTargetsChanged()
        }
        noteCatalogRecordsMutated()
        saveCatalogDebounced()
        log("Master Archive designation cleared (files on disk untouched).")
        migrateVolumeRoles()
    }

    /// Filesystem-only scaffold — the tree + both index files. Pure
    /// function of `rootURL`; returns the paths it CREATED (empty on a
    /// second run). Never truncates or rewrites an existing file.
    /// Descriptor-relative (codex R3 blocker 3): the target directory is
    /// opened O_DIRECTORY|O_NOFOLLOW and everything below it is
    /// mkdirat/openat from that descriptor — a symlink standing in for
    /// the root, `00_Index`, a bucket, or an index file is REFUSED, never
    /// followed. Index files are created O_EXCL|O_NOFOLLOW, F_FULLFSYNC'd,
    /// and the index directory fsynced (failures throw).
    /// `nonisolated` so tests can drive it against a temp dir without a
    /// model. (≈ a free function; no shared state.)
    nonisolated static func scaffoldMasterArchive(rootURL: URL) throws -> [String] {
        var created: [String] = []
        let root = PathScope.normalize(rootURL.standardizedFileURL.path)
        let parent = (root as NSString).deletingLastPathComponent
        let rootName = (root as NSString).lastPathComponent
        let parentFD = try ArchivePromoteEngine.openDirectory(parent)
        defer { close(parentFD) }
        // Root folder: create-if-missing, then open through the parent fd.
        if ArchivePromoteEngine.FileIdentity.at(dirfd: parentFD, name: rootName) == nil {
            guard mkdirat(parentFD, rootName, 0o755) == 0 || errno == EEXIST else {
                throw ArchivePromoteEngine.Failure.createFailed(root, errno: errno)
            }
            created.append(root)
        }
        let rootFD = try ArchivePromoteEngine.descend(from: parentFD, components: [rootName],
                                                      create: false, displayRoot: parent)
        defer { close(rootFD) }
        // Buckets + index folder: mkdirat + openat(O_NOFOLLOW) each.
        for folder in [MasterArchiveLayout.indexFolder] + MasterArchiveLayout.buckets {
            let existed = ArchivePromoteEngine.FileIdentity.at(dirfd: rootFD, name: folder) != nil
            let fd = try ArchivePromoteEngine.descend(from: rootFD, components: [folder],
                                                      create: true, displayRoot: root)
            close(fd)
            if !existed { created.append(root + "/" + folder) }
        }
        guard ArchivePromoteEngine.barriers.fsync(rootFD) == 0 else {
            throw ArchivePromoteEngine.Failure.durabilityBarrierFailed("fsync on \(root)")
        }
        let indexFD = try ArchivePromoteEngine.descend(from: rootFD, components: [MasterArchiveLayout.indexFolder],
                                                       create: false, displayRoot: root)
        defer { close(indexFD) }
        if try ArchivePromoteEngine.createIndexFileIfMissing(
            indexFD: indexFD, name: MasterArchiveLayout.manifestFilename,
            contents: Data((MasterArchiveLayout.manifestHeader + "\n").utf8)) {
            created.append(MasterArchiveLayout.manifestURL(rootPath: root).path)
        }
        if try ArchivePromoteEngine.createIndexFileIfMissing(
            indexFD: indexFD, name: MasterArchiveLayout.readmeFilename,
            contents: Data(MasterArchiveLayout.readmeText.utf8)) {
            created.append(MasterArchiveLayout.readmeURL(rootPath: root).path)
        }
        return created
    }

    // MARK: Reverse index

    /// The promotion index's cache tag. GH #481: keyed on
    /// `catalogMutationRevision` — bumped by `records.didSet`, every catalog
    /// save and `notifyVolumeAggregatesStale` — not on
    /// `volumeAggregatesRevision`, which in-place writers such as Analyze
    /// Duplicates (dup groups) and the full-file hash writer (a copy's
    /// `contentFixity`) never bump; the filters read stale until an
    /// unrelated bulk mutation. Cost: one O(records) rebuild on the first
    /// lookup after a mutation, never one per lookup (MasterArchiveScaleTests).
    /// Every caller that hands the index a version uses this one, so two
    /// keys never alternate and thrash the rebuild.
    var promotionIndexVersion: RecordsVersion {
        RecordsVersion(count: records.count, revision: Int(truncatingIfNeeded: catalogMutationRevision))
    }

    /// The archive copy promoted from `record`, or nil. O(1) after the
    /// per-mutation rebuild — safe for inspector rows and filters.
    func masterArchiveCopy(of record: VideoRecord) -> VideoRecord? {
        archivePromotionIndex.copy(ofSourceID: record.id, in: records,
                                   version: promotionIndexVersion)
    }

    /// The archive copy that holds this record's CONTENT: the promote link
    /// when there is one, else a hash-backed identical copy (see
    /// `ArchivePromotionIndex.copy(ofContentOf:)`). Worklists and badges
    /// use this; the promote/verify/delete engines keep `masterArchiveCopy`.
    ///
    /// GH #294 item 1 (QA on b4c8d393): the full-digest leg
    /// (`identicalArchivedCopy`, index only — no stat, this runs over whole
    /// lists) sits second, so the badge and the to-do view agree with
    /// Promote's plan gate. A stale fingerprint can therefore hide a file
    /// from the to-do view that the plan would still hand to the job — the
    /// conservative direction. Consumers stay non-destructive (Tidy only
    /// tallies); recovery keeps `landedInArchive` (#288).
    func archivedCopy(of record: VideoRecord) -> VideoRecord? {
        masterArchiveCopy(of: record)
            ?? identicalArchivedCopy(of: record)
            ?? archivePromotionIndex.copy(ofContentOf: record, in: records,
                                          version: promotionIndexVersion)
    }

    /// The archive copy PROVEN to hold this record's content — for the
    /// surfaces that STATE it (GH #327, integrity_first §2 rule 4 / §5):
    /// the File Journey and its preservation ladder, the inspector's
    /// "Archived on … ✓" banner, the Archive doors. Two proofs only:
    ///   1. the promote link (the job read every byte and recorded the
    ///      copy's digest), or
    ///   2. this row's whole-file SHA-256 equals an archive copy's
    ///      verified digest (`identicalArchivedCopy`).
    /// `archivedCopy(of:)`'s third leg — an equal SAMPLED `v1:` signature
    /// or a "hash" duplicate group — is a worklist hint, never a copy
    /// verdict: three 1 MiB windows can agree on files that differ
    /// everywhere else. nil = not proven, which the surface says as
    /// "not archived / unknown", never as a guess. O(1).
    func provenArchivedCopy(of record: VideoRecord) -> VideoRecord? {
        masterArchiveCopy(of: record) ?? identicalArchivedCopy(of: record)
    }

    /// Sidebar totals: verified (fixity-recorded) archive copies + bytes,
    /// and any copies lacking fixity. O(1) after the per-mutation rebuild.
    var masterArchiveTotals: ArchivePromotionIndex.Totals {
        archivePromotionIndex.totals(in: records, version: promotionIndexVersion)
    }

    /// The source record an archive copy was promoted from, or nil when
    /// `record` is not an archive copy (or its source is gone).
    func promotionSource(of record: VideoRecord) -> VideoRecord? {
        guard isArchiveCopy(record), let src = record.derivedFrom else { return nil }
        return self.record(forID: src)
    }

    /// True when `record` IS a promoted archive copy.
    func isArchiveCopy(_ record: VideoRecord) -> Bool {
        record.derivationKind == ArchivePromotion.derivationKind
    }

    /// True when `record` IS a file of the Master Archive — a promoted copy,
    /// or anything whose path lies inside the archive root. Rick 2026-09-27:
    /// "once a file is in the archive… only I will update name/date, though
    /// the system may add metadata notes… archived elements mostly
    /// read-only." Date writers do not ask this directly: they ask the date
    /// seam `isDateReadOnly` (VideoScanModel+DateReadOnly.swift — this OR the
    /// Archived stage, Rick 2026-10-11); its date may still DONATE to other
    /// copies. Narrower than `isArchived`, which also counts a SOURCE whose
    /// content has a master copy — the source lives outside the archive and
    /// keeps its ordinary rules. O(1): a string compare and a prefix test.
    func isArchiveElement(_ record: VideoRecord) -> Bool {
        Self.isArchiveElement(record, root: masterArchiveRootPath)
    }

    /// The same rule with the root captured (a pass that asks it per row
    /// reads the root once — `DateReadOnlyRule`).
    static func isArchiveElement(_ record: VideoRecord, root: String?) -> Bool {
        record.derivationKind == ArchivePromotion.derivationKind || isInsideMasterArchive(path: record.fullPath, root: root)
    }

    /// True when `path` lies inside the Master Archive root — canonical,
    /// component-wise (codex QA major c), never a string prefix.
    func isInsideMasterArchive(path: String) -> Bool {
        Self.isInsideMasterArchive(path: path, root: masterArchiveRootPath)
    }

    /// The same question with the root captured — for a pass off the main
    /// actor (`BulkDeleteGate`, the catalog's size projections).
    nonisolated static func isInsideMasterArchive(path: String, root: String?) -> Bool {
        guard let root else { return false }
        // The catalog filter asks this once per record (2026-09-11). A
        // scanned path is already standardized, so one that does not even
        // start with the root string can only be inside it through a "."
        // or ".." segment; everything else skips the two URL parses.
        if !path.hasPrefix(root), !path.contains("/./"), !path.contains("/../") {
            return false
        }
        return ArchivePathResolver.isInside(path: path, root: root)
    }

    // MARK: Archive protection for bulk verbs

    /// What a bulk verb does to the files it is handed. Verbs that REMOVE
    /// files are refused the whole Master Archive VOLUME (Rick
    /// 2026-09-22: "the app should never offer to delete from
    /// FamilyArchive"). Since Rick's second ruling the same day ("For now
    /// we won't Remove anything from FamilyArchive") Remove from Catalog,
    /// Tidy Catalog and Remove (purge) pass `.catalogRemoval`: the tree
    /// AND the proven archive volume are refused. A file that is merely
    /// unprovable is refused only while the snapshot is PROVISIONAL (a
    /// rename / reconnect just happened — the renamed FamilyArchive could
    /// be exactly that drive, codex #1642): a transient "try again", no
    /// catalog write. Once the snapshot is built, an unprovable file (a
    /// network share, a drive with no UUID, the archive offline) is
    /// removable — the ruling is about FamilyArchive, and such a drive
    /// must not be blocked forever (QA 2026-09-22).
    /// No verb passes `.catalogOnly` today; it is kept for a verb that
    /// deliberately wants the tree-only rule again.
    /// The default is the stricter one, so a new caller that forgets to
    /// say is protected, not exposed.
    enum BulkVerbEffect: Sendable {
        case removesFiles
        case catalogRemoval
        case catalogOnly
    }

    /// Why a bulk verb must leave one record alone, or nil.
    enum BulkDeleteRefusal: Equatable, Sendable {
        /// A promoted archive copy, or a file inside Breen_Family_Archive.
        case archiveTree
        /// Elsewhere on the volume that hosts the Master Archive.
        case archiveVolume
        /// The archive volume is not connected and this file's drive
        /// cannot be proven to be a different one.
        case archiveVolumeUnprovable
        /// On a volume the person marked Read only (2026-10-03) — its name.
        case readOnlyVolume(String)
        /// Under the name of a volume marked Read only, where a DIFFERENT
        /// drive is mounted now: left alone, and said so.
        case readOnlyVolumeDifferentDrive(String)

        /// THE classification (codex #258 r2-1): is this refusal a HOLD — the
        /// file is simply left alone (a drive the person marked Read only) —
        /// rather than a judgment that something is wrong with the pair? A
        /// hold never marks the record Review and its copy is never counted
        /// as a survivor for another copy of the same run, WHEREVER the
        /// refusal was found: the selection, the copy's turn, the disk
        /// worker's physical check, the removal boundary.
        var leavesAlone: Bool {
            switch self {
            case .readOnlyVolume, .readOnlyVolumeDifferentDrive: return true
            case .archiveTree, .archiveVolume, .archiveVolumeUnprovable: return false
            }
        }
    }

    // The whole-volume snapshot, `archiveVolumeProtection()`, is cached
    // and rebuilt off the main thread — VideoScanModel+ArchiveVolumeSnapshot.swift.

    /// THE ONE RULE for "may a bulk verb act on this record?". `volume`
    /// is the verb's snapshot (pass the same one for every record of the
    /// verb); nil with `.removesFiles` builds one here (single-record
    /// callers). O(1) per record once the snapshot exists.
    ///
    /// Two halves, in this order: the Master Archive (its tree, and the
    /// volume that hosts it — read-only BY RULE), then the volumes the
    /// person marked Read only (2026-10-03; `.removesFiles` verbs only — a
    /// catalog-only removal touches no file).
    func bulkDeleteRefusal(_ r: VideoRecord, effect: BulkVerbEffect = .removesFiles,
                           volume: ArchiveVolumeProtection? = nil) -> BulkDeleteRefusal? {
        if masterArchive != nil, isArchiveCopy(r) { return .archiveTree }
        return bulkDeleteRefusal(forPath: r.fullPath, effect: effect, volume: volume)
    }

    /// The same rule for a bare PATH — a file that may or may not be in
    /// the catalog (Transcode's "Replace Existing" target, 2026-09-22).
    func bulkDeleteRefusal(forPath path: String, effect: BulkVerbEffect = .removesFiles,
                           volume: ArchiveVolumeProtection? = nil) -> BulkDeleteRefusal? {
        if masterArchive != nil, let refusal = masterArchiveRefusal(forPath: path, effect: effect, volume: volume) {
            return refusal
        }
        return readOnlyVolumeRefusal(forPath: path, effect: effect)
    }

    /// The Master Archive half of the gate (a designation exists).
    private func masterArchiveRefusal(forPath path: String, effect: BulkVerbEffect,
                                      volume: ArchiveVolumeProtection?) -> BulkDeleteRefusal? {
        if isInsideMasterArchive(path: path) { return .archiveTree }
        guard effect != .catalogOnly,
              let snapshot = volume ?? archiveVolumeProtection() else { return nil }
        switch snapshot.verdict(forPath: path) {
        case .clear: return nil
        case .onArchiveVolume: return .archiveVolume
        case .unprovable:
            // Catalog removal: transient while the snapshot is provisional
            // (codex #1642), allowed once the build could not tie the drive
            // to FamilyArchive (QA 2026-09-22 — not blocked forever).
            if effect == .catalogRemoval, !snapshot.isProvisional { return nil }
            return .archiveVolumeUnprovable
        }
    }

    /// The read-only half of the gate: a verb that REMOVES files is refused
    /// every file on a volume the person marked Read only. String work on
    /// a cached snapshot; nothing when no volume is marked.
    func readOnlyVolumeRefusal(forPath path: String, effect: BulkVerbEffect) -> BulkDeleteRefusal? {
        guard effect == .removesFiles, !hasNoReadOnlyVolumeMarks else { return nil }
        switch readOnlyVolumeProtection().verdict(forPath: path) {
        case nil: return nil
        case .readOnly(let name)?: return .readOnlyVolume(name)
        case .readOnlyDifferentDrive(let name)?: return .readOnlyVolumeDifferentDrive(name)
        }
    }

    // MARK: The same gate as a VALUE, for a pass off the main actor

    /// What the gate reads of one record — captured on the main actor (the
    /// record lives there), asked anywhere.
    struct BulkDeleteSubject: Sendable, Equatable {
        let path: String
        let isArchiveCopy: Bool
    }

    /// `bulkDeleteRefusal(_:effect:volume:)` with every input it reads
    /// captured ONCE, by value, on the main actor: whether a Master Archive
    /// is designated and its root, the archive-volume snapshot, and the
    /// read-only snapshot (nil when that half has nothing to say — no mark,
    /// or not a verb that removes files). `refusal(for:)` is then pure string
    /// work and may run on any thread (2026-10-04 perf: the steward's 100k
    /// per-record asks came off the main thread).
    ///
    /// The SAME two halves in the SAME order as the instance rule above,
    /// over the same leaf predicates (`isInsideMasterArchive(path:root:)`,
    /// `ArchiveVolumeProtection.verdict`, `ReadOnlyVolumeProtection.verdict`).
    /// Same inputs → same refusal, record for record: pinned by
    /// BulkDeleteGateEquivalenceTests across every effect and verdict. A
    /// change to the rule above must be made here too — that suite fails
    /// otherwise.
    struct BulkDeleteGate: Sendable {
        let hasMasterArchive: Bool
        let archiveRoot: String?
        let effect: BulkVerbEffect
        let volume: ArchiveVolumeProtection?
        let readOnly: ReadOnlyVolumeProtection?

        func refusal(for s: BulkDeleteSubject) -> BulkDeleteRefusal? {
            if hasMasterArchive {
                if s.isArchiveCopy { return .archiveTree }
                if VideoScanModel.isInsideMasterArchive(path: s.path, root: archiveRoot) { return .archiveTree }
                if effect != .catalogOnly, let snapshot = volume {
                    switch snapshot.verdict(forPath: s.path) {
                    case .clear: break
                    case .onArchiveVolume: return .archiveVolume
                    case .unprovable:
                        // As masterArchiveRefusal: allowed for a catalog
                        // removal once the snapshot is built.
                        if !(effect == .catalogRemoval && !snapshot.isProvisional) { return .archiveVolumeUnprovable }
                    }
                }
            }
            guard let readOnly else { return nil }
            switch readOnly.verdict(forPath: s.path) {
            case nil: return nil
            case .readOnly(let name)?: return .readOnlyVolume(name)
            case .readOnlyDifferentDrive(let name)?: return .readOnlyVolumeDifferentDrive(name)
            }
        }
    }

    /// The subject the gate reads for `r`.
    func bulkDeleteSubject(_ r: VideoRecord) -> BulkDeleteSubject {
        BulkDeleteSubject(path: r.fullPath, isArchiveCopy: isArchiveCopy(r))
    }

    /// Capture the gate for one pass. `volume` as for `bulkDeleteRefusal`
    /// (the verb's snapshot; nil builds one). O(targets), no disk.
    func bulkDeleteGate(effect: BulkVerbEffect = .removesFiles,
                        volume: ArchiveVolumeProtection? = nil) -> BulkDeleteGate {
        let hasArchive = masterArchive != nil
        let readOnlyHalfAsks = effect == .removesFiles && !hasNoReadOnlyVolumeMarks
        return BulkDeleteGate(hasMasterArchive: hasArchive,
                              archiveRoot: masterArchiveRootPath,
                              effect: effect,
                              volume: hasArchive && effect != .catalogOnly ? (volume ?? archiveVolumeProtection()) : nil,
                              readOnly: readOnlyHalfAsks ? readOnlyVolumeProtection() : nil)
    }

    /// The OFFER-side form of the rule: which of `recs` a verb that
    /// removes files may be offered for. Silent (a menu being built is not
    /// a refusal worth a console line); O(recs) after one snapshot.
    func recordsBulkVerbsMayRemove(_ recs: [VideoRecord]) -> [VideoRecord] {
        guard masterArchive != nil || !hasNoReadOnlyVolumeMarks, !recs.isEmpty else { return recs }
        let snapshot = archiveVolumeProtection()
        return recs.filter { bulkDeleteRefusal($0, volume: snapshot) == nil }
    }

    /// The Master Archive is app-managed: files under its tree leave ONLY
    /// through explicit archive actions (a future "Withdraw from Archive"
    /// that also updates the manifest), and since 2026-09-22 nothing
    /// anywhere on its VOLUME is removed by a bulk verb. Every bulk verb —
    /// Remove from Catalog, Delete Confirmed Junk, Delete Duplicates,
    /// ⌘⌫, Discard, Move to Trash, purge — filters through this (Rick
    /// 2026-08-17: "in archive master window we shouldn't be bulk
    /// deleting so we'll check volume role"). Returns the records that
    /// are safe to act on and logs what was protected, one line per kind.
    func excludingMasterArchiveFiles(_ recs: [VideoRecord], verb: String,
                                     effect: BulkVerbEffect = .removesFiles) -> [VideoRecord] {
        guard masterArchive != nil || !hasNoReadOnlyVolumeMarks, !recs.isEmpty else { return recs }
        let snapshot = effect != .catalogOnly ? archiveVolumeProtection() : nil
        var kept: [VideoRecord] = []
        kept.reserveCapacity(recs.count)
        var tree = 0, onVolume = 0, unprovable = 0
        var readOnly: [String: Int] = [:]
        for r in recs {
            switch bulkDeleteRefusal(r, effect: effect, volume: snapshot) {
            case nil: kept.append(r)
            case .archiveTree?: tree += 1
            case .archiveVolume?: onVolume += 1
            case .archiveVolumeUnprovable?: unprovable += 1
            case .readOnlyVolume(let name)?, .readOnlyVolumeDifferentDrive(let name)?: readOnly[name, default: 0] += 1
            }
        }
        for (name, count) in readOnly.sorted(by: { $0.key < $1.key }) {
            log(Self.readOnlyVolumeRefusalLine(verb: verb, count: count, volume: name))
        }
        let label = snapshot?.label ?? "the archive volume"
        if tree > 0 { log(Self.masterArchiveRefusalLine(verb: verb, count: tree)) }
        if onVolume > 0 { log(Self.masterArchiveVolumeRefusalLine(verb: verb, count: onVolume, volume: label)) }
        // A catalog removal only ever sees "unprovable" while the snapshot
        // is provisional: say it is transient, not "not connected".
        let pending = effect == .catalogRemoval && snapshot?.isProvisional == true
        if unprovable > 0 {
            log(pending ? Self.masterArchiveIdentityPendingLine(verb: verb, count: unprovable, volume: label)
                        : Self.masterArchiveUnprovableRefusalLine(verb: verb, count: unprovable, volume: label))
        }
        if onVolume + unprovable > 0 {
            masterArchiveLog.notice("bulk verb \(verb, privacy: .public): archive volume \(label, privacy: .public) protected \(onVolume) file(s), unprovable \(unprovable)")
        }
        if pending, unprovable > 0 {
            masterArchiveLog.notice("bulk verb \(verb, privacy: .public): \(unprovable) catalog removal(s) deferred — archive volume snapshot provisional (transient, no catalog write)")
        }
        return kept
    }

    /// The one sentence every bulk verb writes when it leaves Master
    /// Archive files alone (shared with the ⌘⌫ Trash plan, 2026-09-13, so
    /// the console reads the same whichever path refused).
    nonisolated static func masterArchiveRefusalLine(verb: String, count: Int) -> String {
        "\(verb): left \(count) file(s) alone — they live in the Master Archive, which only archive actions may change."
    }

    /// The same sentence for files elsewhere on the archive's volume.
    nonisolated static func masterArchiveVolumeRefusalLine(verb: String, count: Int, volume: String) -> String {
        "\(verb): left \(count) file(s) alone — they live on \(volume), the Master Archive volume, which only archive actions may change. "
            + Self.archiveJunkRouteSentence
    }

    /// The route as its own sentence, for the console summary line.
    nonisolated static let archiveJunkRouteSentence =
        "Junk you marked there goes through Triage ▸ Cleanup — tick “Unlock FamilyArchive for this run”."

    /// The one way junk leaves the Master Archive volume (Rick, 2026-10-14):
    /// Triage ▸ Cleanup's per-run unlock. Every refusal elsewhere says so,
    /// so the person is never left at a wall.
    nonisolated static let archiveJunkRoute =
        " (junk you marked there goes through Triage ▸ Cleanup — tick “Unlock FamilyArchive for this run”)"

    /// The same sentence for files on a volume the person marked Read
    /// only (2026-10-03) — the existing shape; the volume's name only.
    nonisolated static func readOnlyVolumeRefusalLine(verb: String, count: Int, volume: String) -> String {
        "\(verb): left \(count) file(s) alone — they live on \(volume), which you marked Read only."
    }

    /// Row / detail wording for a read-only verdict (the removal-time check).
    nonisolated static func readOnlyRefusalNote(_ verdict: ReadOnlyVolumeProtection.Verdict) -> String {
        switch verdict {
        case .readOnly(let name): return bulkDeleteRefusalNote(.readOnlyVolume(name), volume: name)
        case .readOnlyDifferentDrive(let name): return bulkDeleteRefusalNote(.readOnlyVolumeDifferentDrive(name), volume: name)
        }
    }

    /// …and for files whose drive cannot be told apart from it.
    /// `atRemoval` = the snapshot a removal-time check used: when it found
    /// the archive mounted, the drive was unreadable — never "not connected".
    nonisolated static func masterArchiveUnprovableRefusalLine(verb: String, count: Int, volume: String,
                                                               atRemoval: ArchiveVolumeProtection? = nil) -> String {
        if let atRemoval, atRemoval.isResolved || atRemoval.isProvisional {
            return "\(verb): left \(count) file(s) alone — \(archiveVolumeUnprovableNote(atRemoval))."
        }
        return "\(verb): left \(count) file(s) alone — \(volume), the Master Archive volume, is not connected, so VideoScan cannot prove their drive is not it."
    }

    /// …and for a catalog removal asked while the drive list is being
    /// re-read (a mount, unmount or rename a moment ago). Transient.
    nonisolated static func masterArchiveIdentityPendingLine(verb: String, count: Int, volume: String) -> String {
        "\(verb): left \(count) file(s) alone for now — the drive list is refreshing, so VideoScan cannot yet tell whether their drive is \(volume), the Master Archive volume. Nothing was changed; try again in a moment."
    }

    /// Row wording for an `.unprovable` verdict at a file's REMOVAL
    /// (`verdictAtRemoval`), which — unlike the string verdict — can be
    /// unprovable while the archive volume IS mounted: the file's own drive
    /// could not be read. "is not connected" only when the archive volume
    /// really was not found mounted (Rick 2026-10-11: 38 junk files held as
    /// "not connected" with FamilyArchive mounted).
    nonisolated static func archiveVolumeUnprovableNote(_ p: ArchiveVolumeProtection) -> String {
        if p.isProvisional && !p.isResolved {
            return "VideoScan is re-reading the drive list, so it cannot yet tell whether this drive is \(p.label), the Master Archive volume"
        }
        if p.isResolved {
            return "\(p.label), the Master Archive volume, is connected, but VideoScan could not read which drive this file is on — cannot prove it is not \(p.label)"
        }
        return bulkDeleteRefusalNote(.archiveVolumeUnprovable, volume: p.label)
    }

    /// Row/detail wording for one refused record (Delete Duplicates rows,
    /// Move to Trash holds, ⌘⌫). `volume` names the archive volume.
    nonisolated static func bulkDeleteRefusalNote(_ r: BulkDeleteRefusal, volume: String) -> String {
        switch r {
        case .archiveTree: return "lives in the Master Archive, which only archive actions may change"
        case .archiveVolume: return "lives on \(volume), the Master Archive volume, which only archive actions may change" + Self.archiveJunkRoute
        case .archiveVolumeUnprovable: return "\(volume), the Master Archive volume, is not connected — cannot prove this drive is not it"
        case .readOnlyVolume(let name): return "lives on \(name), which you marked Read only"
        case .readOnlyVolumeDifferentDrive(let name):
            return "is under \(name), which you marked Read only — a different drive is mounted there now, so it is left alone"
        }
    }

    // MARK: Promote — plan + routing

    /// Build the confirmation-sheet plan for `ids` (spec §4). Runs once
    /// THE ONE ANSWER to "would Promote refuse this record, and why?"
    ///
    /// Rick, 2026-09-16, after clicking a file the Archive view had just
    /// offered him: *"make sure the AA and the other recommendation file
    /// list in archive view does not recommend a file to promote then when
    /// you go to promote it, it says 'already promoted'. It is that
    /// simple."*
    ///
    /// It got un-simple because three surfaces each answered "is this
    /// already archived?" their own way:
    ///
    ///   buildPromotePlan / Archive categories  masterArchiveCopy(of:) != nil
    ///   ArchiveAngel.hardFloor                 isOnMasterArchive — the PATH
    ///   ArchiveAngel `archived`                isArchiveCopy || inside || copy
    ///
    /// The middle one is the trap: a promoted original STAYS WHERE IT IS
    /// and gains a linked copy, so "is this path inside the archive?"
    /// answers *no* for every file that has ever been promoted.
    ///
    /// So there is now one function, and the engine that does the refusing
    /// is the one that defines it. A recommender that forgets to call this
    /// is offering the user something Promote will throw back at them.
    ///
    /// O(1) per record after the promotion index's one rebuild per version;
    /// the only non-trivial step is the `.offline` reachability probe, which
    /// is why callers that run over whole lists filter on `isPermanent`.
    func promoteRefusal(_ rec: VideoRecord) -> ArchivePromotePlan.Skip? {
        if rec.isPurged { return .purged }
        if isArchiveCopy(rec) { return .isArchiveCopy }
        if isInsideMasterArchive(path: rec.fullPath) { return .insideArchiveRoot }
        if masterArchiveCopy(of: rec) != nil { return .alreadyPromoted }
        if !VolumeReachability.isReachable(path: rec.fullPath) { return .offline }
        // GH #190 at plan time: the same bytes are already archived (full
        // sha256) and the fingerprint still names this file. One stat per
        // selected record — O(selection), like the reachability probe.
        if identicalArchivedCopy(of: rec) != nil, let fixity = rec.contentFixity,
           Self.fingerprintStillNamesFile(fixity, now: FileIdentityStamp.capture(path: rec.fullPath)) {
            return .alreadyPromoted
        }
        return nil
    }

    /// The recommendation-surface form: would Promote refuse this for a
    /// reason that will still be true in five minutes? Cheap — no disk.
    /// The digest leg is asked without its stat: a recommender may hide a
    /// file whose fingerprint has since gone stale (conservative), but it
    /// must never offer one the plan then refuses.
    func promoteWouldRefusePermanently(_ rec: VideoRecord) -> Bool {
        if rec.isPurged { return true }
        if isArchiveCopy(rec) { return true }
        if isInsideMasterArchive(path: rec.fullPath) { return true }
        return masterArchiveCopy(of: rec) != nil || identicalArchivedCopy(of: rec) != nil
    }

    /// GH #190 at PLAN time (Rick 2026-10-07, a 73 GB tape capture): the
    /// archive copy holding exactly this record's bytes, proven by the
    /// record's OWN full-file sha256 equal to the copy's verified digest —
    /// never by the sampled `contentHash` or a dup group (design #320).
    ///
    /// Why it is needed: a copy promoted from a sibling whose record was
    /// later pruned keeps a dangling promote link, so `masterArchiveCopy`
    /// misses every surviving sibling and only the job's full read caught
    /// the duplicate (73 GB, 6½ minutes, after the sheet had offered it).
    ///
    /// Index only — no disk — so recommenders can ask it per record. The
    /// fingerprint may be older than the file; `promoteRefusal` adds the
    /// stat check before refusing. Byte counts must agree on all three
    /// sides (record, fingerprint, copy). An archive copy is never its own
    /// duplicate (it is refused as `.isArchiveCopy`).
    func identicalArchivedCopy(of rec: VideoRecord) -> VideoRecord? {
        guard !isArchiveCopy(rec), let fixity = rec.contentFixity,
              fixity.algorithm == ContentFixity.sha256,
              ArchiveDigestIndex.isSHA256(fixity.digest),
              fixity.byteCount == rec.sizeBytes,
              let copy = archivePromotionIndex.copy(withDigest: fixity.digest.lowercased(),
                                                    in: records, version: promotionIndexVersion),
              copy.id != rec.id,
              (copy.archiveFixity?.sizeBytes ?? copy.sizeBytes) == fixity.byteCount
        else { return nil }
        return copy
    }

    /// May a stored fingerprint still be taken as THIS file's bytes for a
    /// refusal? Same inode, size and mtime as when it was computed; the
    /// device number (renumbered on every remount) and ctime (moved by
    /// xattrs, tags, Spotlight) are not asked; a recorded volume UUID must
    /// still match. Weaker than the job's `describesFileNow` on purpose:
    /// this only ever says NO to a copy — nothing is written on its word —
    /// and the job still reads every byte of anything it does copy. Pure.
    nonisolated static func fingerprintStillNamesFile(_ fixity: ContentFixity,
                                                      now current: FileIdentityStamp?) -> Bool {
        guard let current else { return false }
        return fixity.stamp.describesSameFile(now: current, changeTime: .ignored, volume: .resumeAcrossRemount)
            && current.size == fixity.byteCount
    }

    /// What the sheet and the decisions log say after "already in the
    /// Master Archive": the archived file's path (and, for a digest match,
    /// the digest prefix). nil for other reasons. O(1).
    func promoteSkipDetail(recordID: UUID, reason: ArchivePromotePlan.Skip) -> String? {
        guard reason == .alreadyPromoted, let rec = record(forID: recordID) else { return nil }
        if let copy = masterArchiveCopy(of: rec) { return copy.fullPath }
        if let copy = identicalArchivedCopy(of: rec), let digest = rec.contentFixity?.digest {
            // GH #504 D4 — say what was actually compared. This is a refusal
            // to COPY, made from the file's STORED fingerprint and a stat; the
            // file was not read. Nothing is removed on it.
            return "\(copy.fullPath) — same stored fingerprint (sha256 \(digest.lowercased().prefix(12))…); this file was not re-read, nothing was copied and nothing was removed"
        }
        return nil
    }

    /// per user gesture on the main actor — O(selection), not O(records).
    func buildPromotePlan(recordIDs ids: [UUID]) -> ArchivePromotePlan? {
        guard let root = masterArchiveRootPath else { return nil }
        var entries: [ArchivePromotePlan.Entry] = []
        var skipped: [(id: UUID, filename: String, reason: ArchivePromotePlan.Skip)] = []
        var total: Int64 = 0
        for id in ids {
            guard let rec = record(forID: id) else { continue }
            if let refusal = promoteRefusal(rec) {
                skipped.append((id, rec.filename, refusal)); continue
            }
            let facts = ArchivePathResolver.facts(for: rec)
            entries.append(.init(recordID: rec.id,
                                 filename: rec.filename,
                                 sizeBytes: rec.sizeBytes,
                                 folder: ArchivePathResolver.folder(for: facts.streamType,
                                                                    hint: facts.dateHint),
                                 dateHint: facts.dateHint,
                                 lowConfidenceDate: facts.dateIsLowConfidence,
                                 readiness: ArchiveReadiness.assess(record: rec)))
            total += rec.sizeBytes
        }
        let free = Self.freeBytes(atPath: root)
        return ArchivePromotePlan(rootPath: root, entries: entries, skipped: skipped,
                                  totalBytes: total, freeBytesAtRoot: free)
    }

    /// Every plan-time skip becomes a durable decisions-log line AND a
    /// console line naming the file and the reason — so "I promoted five,
    /// four landed" is answerable from the logs, not from memory.
    private func recordPromoteSkips(_ plan: ArchivePromotePlan) {
        guard !plan.skipped.isEmpty else { return }
        let now = Date()
        var entries: [ArchivePromoteDecisions.Entry] = []
        for skip in plan.skipped {
            let rec = record(forID: skip.id)
            let detail = promoteSkipDetail(recordID: skip.id, reason: skip.reason)
            let reason = Self.skipReasonLabel(skip.reason)
            entries.append(.init(at: now, recordID: skip.id, filename: skip.filename,
                                 sourcePath: rec?.fullPath ?? "", decision: "skipped",
                                 reason: reason, detail: detail))
            log("promote: skipped \(skip.filename) — \(reason)\(detail.map { " (\($0))" } ?? "")")
        }
        let root = plan.rootPath
        let batch = entries
        Task.detached(priority: .utility) {
            _ = ArchivePromoteDecisions.record(batch, rootPath: root)
        }
    }

    nonisolated static func skipReasonLabel(_ reason: ArchivePromotePlan.Skip) -> String {
        switch reason {
        case .alreadyPromoted: return "already in the Master Archive"
        case .isArchiveCopy: return "is itself an archive copy"
        case .insideArchiveRoot: return "already lives inside the archive tree"
        case .purged: return "record is purged"
        case .offline: return "source volume offline"
        }
    }

    /// Entry point for every "Promote to Archive" gesture: no master →
    /// the alert with the fix-it button; master → the confirmation sheet.
    func requestPromote(recordIDs ids: [UUID],
                        archiveTitles: [UUID: String] = [:],
                        roleLabels: [UUID: String] = [:]) {
        guard !ids.isEmpty else { return }
        if isReadOnly {
            log("Promote refused — this Mac is a read-only viewer of the catalog.")
            return
        }
        guard masterArchive != nil else {
            pendingPromoteWithoutMaster = ArchivePromoteWithoutMaster(recordIDs: ids)
            return
        }
        if let refusal = masterArchiveIdentityRefusal() {
            masterArchiveIdentityMismatch = refusal
            log("Promote refused — \(refusal)")
            return
        }
        guard var plan = buildPromotePlan(recordIDs: ids) else { return }
        plan.archiveTitles = archiveTitles.compactMapValues { Self.normalizedTitle($0) }
        plan.roleLabels = roleLabels
        recordPromoteSkips(plan)
        pendingPromoteRequest = ArchivePromoteRequest(plan: plan)
    }

    /// Trim + nil-out an empty archive-name override.
    nonisolated static func normalizedTitle(_ t: String?) -> String? {
        guard let t else { return nil }
        let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// statfs-style free space for the volume holding `path`; nil when
    /// it cannot be determined (offline root).
    nonisolated static func freeBytes(atPath path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let free = attrs[.systemFreeSize] as? NSNumber else { return nil }
        return free.int64Value
    }

    // MARK: Promote — per-file catalog step (main actor)

    /// The main-actor half of one promotion (spec §5.6): create the
    /// linked archive record, stamp the source, announce the mutation.
    /// Called by PromoteToArchiveJob AFTER the file is verified, renamed
    /// into place, fsynced, and its manifest row appended — so a record
    /// never exists for a copy that is not fully on disk.
    ///
    /// The archive record IS the job's probe of the destination file
    /// (`probed`: fresh id, path, scan context, ffprobe metadata — the
    /// copy is byte-identical so the probe agrees with the source; the
    /// job probes BEFORE the manifest append because the row needs the
    /// copy's id). Curated fields (people, dates, notes, tags, captions,
    /// transcript) are copied from the source here. `contentHash` keeps
    /// the probe's SEGMENTED signature (the catalog-wide identity key —
    /// a full sha256 in that field would never match anything); the
    /// full-file sha256 lives in the manifest row and the Promote
    /// journey stamp. Returns the new record.
    @discardableResult
    func registerPromotedCopy(source: VideoRecord,
                              destinationURL: URL,
                              relativePath: String,
                              sha256: String,
                              probed copy: VideoRecord,
                              promotedAt: Date = Date(),
                              readiness: ArchiveReadiness? = nil,
                              sourceStamp: FileIdentityStamp? = nil) -> VideoRecord {
        // Self-contained provenance on the COPY (codex QA major b): the
        // source's id, path and volume live on this record, so a later
        // retired-volume cleanup that removes the source record leaves
        // the archive copy still able to say where it came from.
        copy.derivedFrom = source.id
        copy.derivationKind = ArchivePromotion.derivationKind
        copy.originalFullPath = source.fullPath
        copy.originVolume = source.volumeName
        // Full-file fixity — its OWN field (codex QA blocker 3), never
        // `contentHash` (the segmented candidate signature).
        copy.archiveFixity = ArchiveFixity(digest: sha256, verifiedAt: promotedAt,
                                           sizeBytes: copy.sizeBytes)
        // No `contentFixity` here (QA NIT 8, 2026-09-20): the read-back
        // hashed the `.partial` BEFORE the rename into place, and a rename
        // changes the inode's ctime, so no stat taken before that read can
        // equal one taken now. Verify Archive Copies writes it properly
        // (stat before and after its own read); until then the first
        // Delete Duplicates pair with this copy as keeper reads it once.
        // The SOURCE's promotion-time identity (codex follow-up 2026-09-20
        // #1): the promote read every byte of the source and the job
        // stat'ed it before and after that read; when the two stamps agree
        // the digest describes exactly the file that stamp names, so the
        // source gets a whole-file `contentFixity` bound to it. "Archived —
        // what next?" trusts the promotion original unread only while its
        // CURRENT stat reproduces this stamp (ctime included) — never on
        // the strength of a later archive audit. No stamp → no fixity →
        // the original is read in full before it may go.
        if let sourceStamp, sourceStamp.hasChangeTime, sourceStamp.size == copy.sizeBytes {
            source.contentFixity = ContentFixity(digest: sha256, byteCount: sourceStamp.size,
                                                 stamp: sourceStamp, computedAt: promotedAt)
        }
        copy.archivedAt = promotedAt
        copy.starRating = max(source.starRating, 3)
        copy.archiveStage = .masterAssigned
        copy.lifecycleStage = .archived
        copy.mediaDisposition = source.mediaDisposition == .unreviewed ? .important : source.mediaDisposition
        // People / dates / notes / tags carry over — same footage.
        copy.detectedPeople = source.detectedPeople
        copy.suspectedPeople = source.suspectedPeople
        copy.confirmedByUserPeople = source.confirmedByUserPeople
        copy.rejectedPeople = source.rejectedPeople
        copy.userDate = source.userDate
        copy.userDateConfidence = source.userDateConfidence
        copy.userPlace = source.userPlace
        copy.userPlaceConfidence = source.userPlaceConfidence
        // The family's word on cloud / off-site copies rides the promote
        // like the date and place (Rick 2026-09-12): same footage.
        copy.backupAttestations = BackupAttestation.normalized(source.backupAttestations)
        copy.inferredRecordDate = source.inferredRecordDate
        copy.inferredDateConfidence = source.inferredDateConfidence
        copy.inferredDateSource = source.inferredDateSource
        copy.inferredDateRange = source.inferredDateRange
        copy.inferredDateReason = source.inferredDateReason
        copy.userNotes = source.userNotes
        copy.tags = source.tags
        copy.sceneCaptions = source.sceneCaptions
        copy.sceneCaptionModel = source.sceneCaptionModel
        copy.sceneCaptionDate = source.sceneCaptionDate
        copy.ocrDateCandidates = source.ocrDateCandidates
        copy.ocrText = source.ocrText
        copy.audioTranscript = source.audioTranscript
        copy.audioTranscriptModel = source.audioTranscriptModel
        copy.audioTranscriptDate = source.audioTranscriptDate
        copy.dossierProcessedAt = source.dossierProcessedAt
        copy.dossierProcessedBy = source.dossierProcessedBy
        copy.avidClipName = source.avidClipName
        copy.avidTapeName = source.avidTapeName

        let stamp = ISO8601DateFormatter().string(from: promotedAt)
        let sourceNote = "Promote \(stamp): promoted to Master Archive as \(relativePath)"
        let readinessNote = readiness.map { " · readiness: \($0.summary)" } ?? ""
        // Rename provenance (Archive Helper, Rick 2026-08-19): when the
        // archive copy carries a NEW name, the old one — worthless as a
        // label, priceless as provenance — is recorded on the copy, with
        // whatever origin hints the probe captured ("appears to be from
        // iMovie"). The master on disk keeps its name.
        var renameNote = ""
        let copyStem = ((relativePath as NSString).lastPathComponent as NSString).deletingPathExtension
        let sourceStem = (source.filename as NSString).deletingPathExtension
        if !copyStem.hasSuffix(ArchivePathResolver.slug(from: sourceStem)) {
            renameNote = " · original filename: \(source.filename)"
            let origin = [source.originEncoder, source.originMake, source.originModel]
                .compactMap { $0 }.filter { !$0.isEmpty }
            if !origin.isEmpty {
                renameNote += " · appears to be from \(origin.joined(separator: " "))"
            }
        }
        let copyNote = "Promote \(stamp): promoted from \(source.fullPath) · sha256 \(sha256)\(readinessNote)\(renameNote)"
        source.notes = source.notes.isEmpty ? sourceNote : "\(source.notes)\n\(sourceNote)"
        copy.notes = copy.notes.isEmpty ? copyNote : "\(copy.notes)\n\(copyNote)"

        // Source: stays live; only its stage advances (spec §3).
        if source.archiveStage < .masterAssigned {
            source.archiveStage = .masterAssigned
        }
        if source.starRating < 3 { source.starRating = 3 }
        source.masterLocation = masterArchive?.targetPath ?? source.masterLocation
        copy.masterLocation = source.masterLocation

        placeRecord(copy, atPath: destinationURL.path, reason: "Promote: the archive copy replaced the older record at its path")
        searchIndex.update(copy)
        searchIndex.update(source)
        noteCatalogRecordsMutated()
        saveCatalogDebounced()

        masterArchiveLog.info("promote: \(source.filename, privacy: .public) → \(relativePath, privacy: .public) (copy \(copy.id.uuidString.prefix(8), privacy: .public))")
        return copy
    }

    /// Source-gone registration (codex R3 major 7): the archive copy is
    /// verified, in the manifest and on disk, but its SOURCE record has
    /// left the catalog (retired-volume cleanup, purge). The copy must
    /// STILL become a self-contained catalog record from journal/manifest
    /// provenance: `derivedFrom` keeps the (now unresolvable) source id,
    /// `originalFullPath` / `originVolume` come from the journal, fixity is
    /// the verified digest, dates/people/rating come from the manifest row
    /// when it has them. Returns the new record.
    @discardableResult
    func registerOrphanPromotedCopy(sourceID: UUID,
                                    sourcePath: String,
                                    destinationURL: URL,
                                    relativePath: String,
                                    sha256: String,
                                    probed copy: VideoRecord,
                                    manifestRow: [String]? = nil,
                                    promotedAt: Date = Date()) -> VideoRecord {
        copy.derivedFrom = sourceID
        copy.derivationKind = ArchivePromotion.derivationKind
        copy.originalFullPath = sourcePath
        copy.originVolume = VolumeReachability.volumeName(forPath: sourcePath)
        copy.archiveFixity = ArchiveFixity(digest: sha256, verifiedAt: promotedAt, sizeBytes: copy.sizeBytes)
        // No contentFixity at promote time — see registerPromotedCopy.
        copy.archivedAt = promotedAt
        copy.starRating = 3
        copy.archiveStage = .masterAssigned
        copy.lifecycleStage = .archived
        copy.mediaDisposition = .important
        copy.masterLocation = masterArchive?.targetPath ?? ""
        if let row = manifestRow, row.count >= 12 {
            // record_date "1992-07-15" / "1992-07-xx" / "1992-xx-xx" → a user
            // date at that precision ONLY when date_confidence says it is
            // Rick's (`user-known` / `user-estimated`) — the one rule Promote's
            // adopt path uses (GH #477; DATE-8). An "inferred 0.87" / "low
            // 0.41" / "" row is the machine's date: it never becomes his, or
            // the File Journey says "date set" and the Confirmed-date filter
            // counts it. The manifest keeps the filed date either way.
            let indexed = PromoteToArchiveJob.userDate(fromManifestFields: row)
            if let d = indexed.date, let c = UserDateEntry.canonicalize(d) {
                copy.userDate = c
                copy.userDateConfidence = indexed.confidence
            } else if !row[8].isEmpty, !row[9].hasPrefix("user-") {
                masterArchiveLog.notice("promote: orphan archive copy \(relativePath, privacy: .public) — the manifest's date \(row[8], privacy: .public) is the machine's ('\(row[9], privacy: .public)'), not set as a user date")
            }
            let people = row[10].split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !people.isEmpty { copy.detectedPeople = people }
            if let stars = Int(row[11]) { copy.starRating = max(3, stars) }
            // v3 trailing columns (Rick 2026-09-12): place, its confidence
            // and the backup attestations come back from the manifest —
            // a 12- or 13-column row simply yields none of them.
            let extra = ArchiveManifestCSV.placeAndAttestations(fromFields: row)
            if let place = extra.place {
                copy.userPlace = place
                copy.userPlaceConfidence = extra.confidence
            }
            copy.backupAttestations = extra.attestations
        }
        let stamp = ISO8601DateFormatter().string(from: promotedAt)
        let note = "Promote \(stamp): promoted from \(sourcePath) (source record \(sourceID.uuidString) no longer in the catalog) · sha256 \(sha256)"
        copy.notes = copy.notes.isEmpty ? note : "\(copy.notes)\n\(note)"

        placeRecord(copy, atPath: destinationURL.path, reason: "Promote: the orphan archive copy replaced the older record at its path")
        searchIndex.update(copy)
        noteCatalogRecordsMutated()
        saveCatalogDebounced()
        masterArchiveLog.notice("promote: cataloged orphan archive copy \(relativePath, privacy: .public) (source \(sourceID.uuidString.prefix(8), privacy: .public) gone)")
        return copy
    }
}
