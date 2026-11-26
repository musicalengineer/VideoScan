import Foundation

// MARK: - Rescan field preservation
//
// Rick 2026-06-07: triggered "Update Catalog" rescan on LaCieWorkspace
// (after a successful rescue copy) and the dossier dial dropped from
// ~28% to <1%. Root cause: startTarget() does
//   records.removeAll { $0.fullPath.hasPrefix(target.searchPath) }
// then the fresh scan re-creates VideoRecord instances. Brand-new
// records have no dossier fields, no user-edit tags, no dispositions.
// The expensive Qwen + Whisper work — *hours* of compute per volume —
// would be silently lost on every routine rescan.
//
// This file adds a snapshot-and-restore pass. Before the removeAll,
// VideoScanModel captures the user-bearing fields keyed by fullPath.
// After the scan completes and produces targetRecords, the
// preservation helper merges the snapshotted fields back onto any
// new record whose fullPath was previously known. New paths land
// without preservation (no prior data to restore); paths that are
// no longer on disk drop out (the file genuinely went away).
//
// What we preserve (the irreplaceable bits):
//   Dossier channels    — captions, transcript, OCR text, OCR dates,
//                         inferredRecordDate, confidence, processed
//                         provenance.
//   User-edit fields    — detectedPeople, suspectedPeople,
//                         confirmedByUserPeople, rejectedPeople,
//                         mediaDisposition, lifecycleStage,
//                         archiveStage, starRating, junkScore, notes,
//                         tags, userNotes, userDate, userDateConfidence,
//                         userPlace, userPlaceConfidence, backupAttestations.
//   Archive provenance  — originalFullPath, originVolume,
//                         masterLocation. Stamped by Promote / move-
//                         adoption / Relocate, never by a scan, so a
//                         rescan can only ever lose them. Restored
//                         unconditionally: they describe WHERE the file
//                         came from / which archive it belongs to — a
//                         location association, true regardless of what
//                         the bytes look like today.
//   Archive fixity      — archiveFixity, restored CONDITIONALLY (see
//                         the identity guard below).
//
// 2026-09-02: archiveFixity was never in the list; a rescan of the
// archive volume dropped 28 fixity records' worth of provenance in
// Rick's catalog. The sidebar then showed every archive copy as
// unverified ("cataloged by rescan, not by Promote") and the only way
// back was Verify Copies re-reading every byte (one file is 73 GB).
// Same audit found originalFullPath / originVolume / masterLocation
// (Promote's self-contained "where did this come from" provenance) and
// userDate / userDateConfidence (Rick's hand-typed Estimated Date —
// which the Update Catalog sheet promises "stays with the file") were
// missing too.
//
// 2026-09-02 (codex #975, safety-critical): the first cut restored
// archiveFixity VERBATIM. That broke the field's contract — every UI
// reader (ArchiveView+Categories, InspectorPanel's Archived banner,
// VolumeDashboard's fixityVerified) treats ANY non-nil archiveFixity as
// "verified", so carrying it onto a fresh probe whose size or
// fingerprint no longer matches would keep the badge green over changed
// bytes. The contract now enforced here and in VerifyArchiveCopiesJob:
//
//     archiveFixity present  ⇒  verified for THESE bytes.
//
// So the fixity carries forward only while identity continuity holds:
// the fresh probe's sizeBytes equals fixity.sizeBytes, and — when both
// the pre-rescan record and the fresh probe carry a partialMD5 — the
// fingerprints agree. Any definite disagreement DROPS the fixity (the
// record goes honestly unverified; the 00_Index manifest still holds
// the expected digest, so "Verify copies…" can re-establish it after a
// full read-back). partialMD5 itself is snapshotted for COMPARISON ONLY
// — it is scan-derived and is never restored.
//
// 2026-09-02 (codex #983, the Verify-vs-rescan race): the snapshot is
// taken at scan START; a scan of the archive volume can run for hours,
// and Verify Archive Copies may clear a fixity (mismatch / missing) or
// restore one (GH #167 recovery) in that window. Applying the
// scan-start copy would RESURRECT a cleared fixity — a false green over
// bytes Verify just failed. So `applyPreservedFieldsAfterRescan` re-reads
// the pre-rescan record's LIVE archiveFixity at APPLY time (the old
// instance is still in `records` — apply runs before commitScanResults'
// sweep — found by path in one pass) and the identity guard runs on top
// of whatever is live. The snapshot copy is the fallback only when the
// old instance is already gone. Verify's half of the contract (path-
// resolved, conditional writes) lives in VerifyArchiveCopiesJob.
//
// 2026-10-18 (adversarial review #1, VOL-4): the same race hit EVERY
// preserved field, not just fixity — a note, star, date or Trash made
// while the scan ran was replaced by the scan-start copy at the merge.
// The merge now re-reads the WHOLE preserved set from the live record
// at the last moment before replacement
// (`reconcileLivePreservedFieldsBeforeReplacement`, ScanMerge), through
// this file's `apply(to:)`. The snapshot remains the fallback when the
// old instance is gone. Pinned by AdvRescanEditDuringScanTests.
//
// 2026-11-25 (GH #478, rule 6 — identity is the bytes, not the path): the
// map is keyed by PATH, so a different file at the same path (a re-export
// under the same name, another tape captured to the same filename) used to
// inherit the old footage's hand-entered date. Rick's date now carries only
// while the evidence does not say the bytes differ (`bytesDiffer`: a size
// change, or two partialMD5s that disagree — the fixity guard's evidence).
// When it does, the date stays on the EARLIER record, which the merge keeps
// as `replacedAtPath` history instead of purging it
// (`keepDatedRowsOfDifferentFiles`, ScanMerge), and one summary line says
// so. The rest of the preserved set is unchanged (notes, tags, analyzer
// stamps — Rick's ruling, GH #478).
//
// What we DON'T preserve (the scan re-derives these from disk):
//   filename, ext, size, sizeBytes, duration, durationSeconds,
//   container, videoCodec, resolution, frameRate, audioCodec,
//   audioChannels, audioSampleRate, timecode, dateCreatedRaw,
//   dateModifiedRaw, partialMD5, etc. — these reflect the file's
//   current bytes, so a rescan refreshing them is correct. Likewise the
//   PROBE DIAGNOSTIC lines inside `notes` (ffprobe stderr, scan-engine
//   diagnosis): the fresh probe's lines replace the previous scan's, while
//   `notes`' history lines (File Journey stamps, Combine, relink…) travel
//   (codex 2026-10-18 F2; MachineNote.isProbeDiagnostic / rescanMerged).

/// Snapshot of the fields a rescan must not destroy. One per record.
///
/// This is a `Sendable` value-type carrier: all stored properties are
/// themselves Sendable (the LifecycleStage / MediaDisposition /
/// ArchiveStage enums conform), so an instance can be stashed in
/// `pendingPreservedFields` and cross actor boundaries freely.
///
/// `init(from:)` and `apply(to:)` are the only members that touch a
/// `VideoRecord`. They are `@MainActor` because VideoRecord is moving
/// toward main-actor isolation — reading/writing its fields must happen
/// on the main actor. Both are invoked solely from the @MainActor
/// snapshot/apply helpers below, so the annotation is a runtime no-op
/// (the calls were already on the main actor); it just makes the
/// isolation explicit for the compiler.
// `@MainActor` on a method ≈ "this member may only run on the UI thread";
// the struct itself stays a plain Sendable value (like a POD that's safe
// to copy across threads — only these two accessors are pinned).
struct RescanPreservedFields: Sendable {

    /// What `apply(to:)` decided about the archive fixity record.
    /// (For Rick: a three-state result code — the caller counts `.dropped`
    /// so the merge can log ONE summary line instead of per-record spam.)
    enum FixityCarry: Equatable, Sendable {
        /// The snapshot carried no fixity — nothing to decide.
        case notApplicable
        /// Identity continuity held — the fixity was restored.
        case carried
        /// Definite size / fingerprint disagreement — NOT restored; the
        /// record is now honestly unverified.
        case dropped
    }

    // Dossier channels
    let sceneCaptions: [SceneCaption]
    let sceneCaptionModel: String?
    let sceneCaptionDate: Date?
    let audioTranscript: String?
    let audioTranscriptModel: String?
    let audioTranscriptDate: Date?
    let ocrDateCandidates: [SceneCaption]
    let ocrText: [SceneCaption]
    let inferredRecordDate: Date?
    let inferredDateConfidence: Float?
    let inferredDateSource: String?
    let inferredDateRange: InferredDateRange?     // GH #201
    let inferredDateReason: String?               // GH #201
    let dossierProcessedAt: Date?
    let dossierProcessedBy: String?

    // User-edit fields — manual tags, dispositions, ratings, notes.
    let detectedPeople: [String]
    let suspectedPeople: [String]
    let confirmedByUserPeople: [ConfirmedTag]
    let rejectedPeople: [String]
    let mediaDisposition: MediaDisposition
    let lifecycleStage: LifecycleStage
    let archiveStage: ArchiveStage
    let starRating: Int
    let junkScore: Int
    let notes: String
    // Workflow tags + user notes (2026-07-23) — user-authored, so a
    // rescan must never destroy them (same contract as notes above).
    let tags: [String]
    let userNotes: String
    /// The removal marker (GH #113 tombstone; GH #143 one "gone" shape).
    /// Without preservation, a same-path rescan silently resurrects the
    /// record as active. The whole marker travels — its state, reason and
    /// Trash path — not just the date.
    let removal: RemovalMarker?
    /// The marker's write counter travels with it (codex r2 F4): a door
    /// undoing its own write still recognises the marker as its own.
    let removalRevision: Int
    /// Where Audit Catalog last saw the file (codex r3 D5): the audit's one
    /// proof rule rests on it, and a rescan must not make a stamped row
    /// "never seen" again.
    let auditSeenOn: AuditSeenOn?
    /// Derived, for readers: when the row left.
    var purgedAt: Date? { removal?.since }

    /// Catalog-scope set-aside state (2026-07-15). Preserved so a rescan's
    /// fresh instance can NEVER silently resurrect a set-aside record into
    /// the default view (rescan-never-resurrects sensor) — only Tidy undo
    /// or an explicit "Put Back in Catalog" flips this field.
    let setAsideReason: String?

    /// Repair-lifecycle state (GH #132). Same sensor contract as
    /// setAsideReason: a rescan must NEVER resurrect a superseded
    /// original into the default view, and must never un-confirm a
    /// confirmed repair — only "Restore Original (Un-supersede)" flips
    /// supersededByID.
    let supersededByID: UUID?
    let repairConfirmedDate: Date?

    /// Derivation provenance (deep-test finding 1, GH #132, 2026-07-24):
    /// WITHOUT these, a routine rescan silently dropped every
    /// unconfirmed repair out of the awaiting-confirmation worklist
    /// forever (isAwaitingConfirmation needs derivedFrom + a repair
    /// derivationKind) and broke confirmed repairs' inspector links —
    /// the exact curated-state-loss class this file exists to prevent.
    /// The restored pointer VALUE can still be stale (the scan mints
    /// fresh ids) — finding 2's re-link pass in
    /// `applyPreservedFieldsAfterRescan` fixes that.
    let derivedFrom: UUID?
    let derivationKind: String?

    /// Master Archive fixity (2026-09-02): the whole-file SHA-256 that
    /// Promote stamps after read-back and Verify Archive Copies restores
    /// after re-reading every byte. A rescan of the archive volume
    /// produced fresh instances with archiveFixity == nil, so every
    /// verified copy silently became "unverified" (see header note).
    ///
    /// Restored CONDITIONALLY (codex #975): only when the fresh probe's
    /// bytes still look like the bytes this digest covered — see
    /// `fixityIdentityHolds`. Presence of this field MEANS verified, so
    /// a fixity that no longer describes the file must not survive.
    ///
    /// `var`, not `let` (codex #983, 2026-09-02): the merge overrides
    /// this with the pre-rescan record's LIVE value at apply time — a
    /// Verify Archive Copies run that cleared (or restored) the fixity
    /// while the scan was walking must not be undone by a snapshot taken
    /// before it ran. See `applyPreservedFieldsAfterRescan`.
    var archiveFixity: ArchiveFixity?

    /// The pre-rescan record's partialMD5, captured for COMPARISON ONLY
    /// (the fixity identity guard). Never written back — partialMD5 is
    /// scan-derived and the fresh probe's value always stands. Empty
    /// when the previous scan skipped hashing.
    let fixityIdentityMD5: String

    /// The pre-rescan record's reference size, for COMPARISON ONLY (GH #478:
    /// may Rick's date follow this path's fresh probe?). Never written back.
    /// See `identityReferenceSize`.
    let identitySizeBytes: Int64

    /// Promote's self-contained provenance on the archive copy (codex QA
    /// major b): where the file came from, so the copy can still say so
    /// after a retired-volume cleanup removes the source record. Also
    /// written by move-adoption and Relocate for renamed/moved files.
    /// Never written by a scan. Restored unconditionally — a history
    /// fact, not a claim about the current bytes.
    let originalFullPath: String?
    let originVolume: String?

    /// Which Master Archive holds this record's master ("Mac Studio SSD",
    /// the archive target path). Stamped on BOTH the source and the copy
    /// by Promote; "" = none. Restored unconditionally: it is a LOCATION
    /// ASSOCIATION (which archive this record belongs to), not a
    /// verification claim — the verification claim is `archiveFixity`.
    let masterLocation: String

    /// Rick's hand-entered Estimated Date (GH #117) + its confidence.
    /// User-edit class (same contract as notes/tags) — and Promote copies
    /// it onto the archive copy, so losing it on a rescan also loses the
    /// copy's archive date.
    let userDate: String?
    let userDateConfidence: String?

    /// Rick's hand-entered Place + its confidence (2026-09-12). Same
    /// user-edit contract as userDate: typed once, must survive every
    /// rescan (sensor: rescanNeverDropsRicksPlace).
    let userPlace: String?
    let userPlaceConfidence: String?

    /// The user's word on cloud / off-site copies (2026-09-12). Same
    /// user-edit contract: answered once, must survive every rescan
    /// (sensor: rescanNeverDropsAttestations).
    let backupAttestations: [BackupAttestation]

    /// Find Similar Footage (2026-09-23): the person's "same footage" /
    /// "not the same" answers — a user edit that must survive every
    /// rescan (spec: human answers override forever) — and the machine's
    /// last answer (a derived product like the dossier fields; the next
    /// run rewrites it). Record-id pointers inside both are re-linked by
    /// relinkLifecyclePointersAfterRescan when the rescan mints new ids.
    let footageDecisions: [FootageDecision]
    let footage: FootageMembership?

    /// Family Music (2026-09-23): Rick's explicit mark — a user edit, so it
    /// must survive every Update Catalog (sensor:
    /// familyMusicMarkSurvivesRescan). Holds no record-id pointers, so the
    /// relink pass has nothing to follow.
    let familyMusic: FamilyMusicInfo?

    /// GH #293: the kept perceptual fingerprint — a derived product of the
    /// BYTES, so it follows the file across a rescan only while the fresh
    /// probe reports the same size (else the next backfill recomputes it).
    let perceptualFingerprint: StoredPerceptualFingerprint?

    /// True if this snapshot carries anything worth restoring.
    /// Records that have only scan-derived data don't need to be in
    /// the snapshot map at all — caller can use this to filter and
    /// keep the map small.
    ///
    /// One rule group per concept the header lists (dossier product,
    /// people tags, curation, lifecycle state, archive provenance, Rick's
    /// answers, footage + music); `isWorthRestoring` is their OR. A new
    /// preserved field joins the group it belongs to, and the truth table in
    /// RescanWorthRestoringCharacterizationTests gets a row. (2026-10-25:
    /// split from one 36-term disjunction — the complexity gate's worst
    /// predicate — with no change to what is admitted.)
    var isWorthRestoring: Bool {
        carriesDossierProduct
            || carriesPeopleTags
            || carriesTriage
            || carriesLifecycleState
            || carriesArchiveProvenance
            || carriesUsersAnswers
            || carriesFootageOrMusic
    }

    /// Machine products of the dossier pass — hours of Qwen + Whisper per
    /// volume. A propagated / caught-up date lives on records that never
    /// had their own dossier pass (2026-09-12) — it must survive a rescan
    /// like every other machine product. Side fields (model names, dates,
    /// confidence, source, range, reason) do not count on their own: without
    /// their channel they describe nothing.
    var carriesDossierProduct: Bool {
        !sceneCaptions.isEmpty
            || !(audioTranscript ?? "").isEmpty
            || !ocrDateCandidates.isEmpty
            || !ocrText.isEmpty
            || dossierProcessedAt != nil
            || inferredRecordDate != nil
    }

    /// Who is in the footage — detected, suspected, confirmed, rejected.
    var carriesPeopleTags: Bool {
        !detectedPeople.isEmpty
            || !suspectedPeople.isEmpty
            || !confirmedByUserPeople.isEmpty
            || !rejectedPeople.isEmpty
    }

    /// Rick's triage: disposition, stage, stars, junk score, notes, tags.
    /// Each is compared against its blank default, not merely "set".
    var carriesTriage: Bool {
        mediaDisposition != .unreviewed
            || lifecycleStage != .cataloged
            || archiveStage != .none
            || starRating != 0
            || junkScore != 0
            || !notes.isEmpty
            || !tags.isEmpty
            || !userNotes.isEmpty
    }

    /// Removal marker, set-aside, and the repair lifecycle (superseded /
    /// confirmed / derived-from). A rescan must never resurrect or
    /// un-confirm any of these; only their own doors flip them.
    var carriesLifecycleState: Bool {
        purgedAt != nil
            || setAsideReason != nil
            || supersededByID != nil
            || repairConfirmedDate != nil
            || derivedFrom != nil
            || derivationKind != nil
    }

    /// Promote / Verify provenance: the fixity record (restored only under
    /// the identity guard — but its PRESENCE is reason enough to snapshot)
    /// and the where-did-this-come-from / which-archive fields.
    var carriesArchiveProvenance: Bool {
        archiveFixity != nil
            || originalFullPath != nil
            || originVolume != nil
            || !masterLocation.isEmpty
    }

    /// Rick's hand-entered date and place (with their confidences) and his
    /// word on off-site copies — typed once, must survive every rescan.
    var carriesUsersAnswers: Bool {
        userDate != nil
            || userDateConfidence != nil
            || userPlace != nil
            || userPlaceConfidence != nil
            || !backupAttestations.isEmpty
    }

    /// Find Similar Footage answers + membership, and the Family Music mark.
    var carriesFootageOrMusic: Bool {
        !footageDecisions.isEmpty
            || footage != nil
            || familyMusic != nil
    }

    /// GH #293: worth snapshotting for its kept perceptual fingerprint
    /// alone (an ffmpeg pass per file to recompute). Kept apart from
    /// `isWorthRestoring`: a derived product of the bytes, admitted on its
    /// own terms (same-size follow), not a curated fact.
    var carriesKeptFingerprint: Bool { perceptualFingerprint != nil }

    /// Codex r3 2026-10-16 F3 (D7): worth snapshotting for its removal
    /// history alone — a marker's write counter after mark → restore
    /// (revision 2 on an otherwise plain row: the audit's rollback
    /// ownership check must still see it), or the audit's where-seen stamp.
    /// A sibling of `isWorthRestoring` for the same reason as
    /// `carriesKeptFingerprint`.
    var carriesRemovalHistory: Bool { removalRevision > 0 || auditSeenOn != nil }

    @MainActor
    init(from rec: VideoRecord) {
        self.sceneCaptions = rec.sceneCaptions
        self.sceneCaptionModel = rec.sceneCaptionModel
        self.sceneCaptionDate = rec.sceneCaptionDate
        self.audioTranscript = rec.audioTranscript
        self.audioTranscriptModel = rec.audioTranscriptModel
        self.audioTranscriptDate = rec.audioTranscriptDate
        self.ocrDateCandidates = rec.ocrDateCandidates
        self.ocrText = rec.ocrText
        self.inferredRecordDate = rec.inferredRecordDate
        self.inferredDateConfidence = rec.inferredDateConfidence
        self.inferredDateSource = rec.inferredDateSource
        self.inferredDateRange = rec.inferredDateRange
        self.inferredDateReason = rec.inferredDateReason
        self.dossierProcessedAt = rec.dossierProcessedAt
        self.dossierProcessedBy = rec.dossierProcessedBy
        self.detectedPeople = rec.detectedPeople
        self.suspectedPeople = rec.suspectedPeople
        self.confirmedByUserPeople = rec.confirmedByUserPeople
        self.rejectedPeople = rec.rejectedPeople
        self.mediaDisposition = rec.mediaDisposition
        self.lifecycleStage = rec.lifecycleStage
        self.archiveStage = rec.archiveStage
        self.starRating = rec.starRating
        self.junkScore = rec.junkScore
        self.notes = rec.notes
        self.tags = rec.tags
        self.userNotes = rec.userNotes
        self.removal = rec.removal
        self.removalRevision = rec.removalRevision
        self.auditSeenOn = rec.auditSeenOn
        self.setAsideReason = rec.setAsideReason
        self.supersededByID = rec.supersededByID
        self.repairConfirmedDate = rec.repairConfirmedDate
        self.derivedFrom = rec.derivedFrom
        self.derivationKind = rec.derivationKind
        self.archiveFixity = rec.archiveFixity
        self.fixityIdentityMD5 = rec.partialMD5
        self.identitySizeBytes = Self.identityReferenceSize(of: rec)
        self.originalFullPath = rec.originalFullPath
        self.originVolume = rec.originVolume
        self.masterLocation = rec.masterLocation
        self.userDate = rec.userDate
        self.userDateConfidence = rec.userDateConfidence
        self.userPlace = rec.userPlace
        self.userPlaceConfidence = rec.userPlaceConfidence
        self.backupAttestations = rec.backupAttestations
        self.footageDecisions = rec.footageDecisions
        self.footage = rec.footage
        self.familyMusic = rec.familyMusic
        self.perceptualFingerprint = rec.perceptualFingerprint
    }

    // MARK: Fixity identity guard

    /// The rule, as a pure function so tests can pin every branch:
    /// a fixity record may follow a file across a rescan only while the
    /// fresh probe still looks like the bytes the digest covered.
    ///
    ///   * `fixity.sizeBytes` must equal the fresh probe's size — a size
    ///     change is a DEFINITE disagreement (truncation, re-encode,
    ///     overwrite), no matter what else matches.
    ///   * When BOTH the pre-rescan record and the fresh probe carry a
    ///     partialMD5, they must agree. Either side empty (hashing
    ///     skipped over SMB, or an older catalog) is "no evidence", not a
    ///     disagreement — size alone decides.
    ///
    /// Passing this does NOT re-verify the digest (only Verify Archive
    /// Copies reads every byte); it establishes that nothing observable
    /// says the bytes changed. Failing it means something definite does.
    static func fixityIdentityHolds(
        fixity: ArchiveFixity,
        freshSizeBytes: Int64,
        snapshotPartialMD5: String,
        freshPartialMD5: String
    ) -> Bool {
        guard fixity.sizeBytes == freshSizeBytes else { return false }
        if !snapshotPartialMD5.isEmpty, !freshPartialMD5.isEmpty,
           snapshotPartialMD5 != freshPartialMD5 {
            return false
        }
        return true
    }

    /// GH #478: does the rescan's evidence say the file now at this path is
    /// NOT the file the record described? Definite disagreement only: a size
    /// change (both sides known, > 0), or two partialMD5s that differ. Either
    /// side unknown is "no evidence", not a difference — the same rule as the
    /// fixity guard, minus the digest (a scan does not hash whole files).
    /// Pure. (For Rick: a free predicate, `bool bytesDiffer(...)`.)
    nonisolated static func bytesDiffer(oldSizeBytes: Int64, freshSizeBytes: Int64,
                                        oldPartialMD5: String, freshPartialMD5: String) -> Bool {
        if oldSizeBytes > 0, freshSizeBytes > 0, oldSizeBytes != freshSizeBytes { return true }
        return !oldPartialMD5.isEmpty && !freshPartialMD5.isEmpty && oldPartialMD5 != freshPartialMD5
    }

    /// The size the record's bytes are KNOWN to have: a verified fixity's
    /// (what Promote / Verify / Full Hashes read — archive fixity, then the
    /// whole-file hash), else the last scan's stat. A record's own
    /// `sizeBytes` can be stale; a digest's byte count cannot.
    @MainActor
    static func identityReferenceSize(of rec: VideoRecord) -> Int64 {
        rec.archiveFixity?.sizeBytes ?? rec.contentFixity?.byteCount ?? rec.sizeBytes
    }

    /// `bytesDiffer` for this snapshot against a concrete fresh record.
    @MainActor
    func isDifferentFile(from rec: VideoRecord) -> Bool {
        Self.bytesDiffer(oldSizeBytes: identitySizeBytes, freshSizeBytes: rec.sizeBytes,
                         oldPartialMD5: fixityIdentityMD5, freshPartialMD5: rec.partialMD5)
    }

    /// The guard applied to a concrete fresh record.
    @MainActor
    func fixityCarry(onto rec: VideoRecord) -> FixityCarry {
        guard let fixity = archiveFixity else { return .notApplicable }
        return Self.fixityIdentityHolds(fixity: fixity,
                                        freshSizeBytes: rec.sizeBytes,
                                        snapshotPartialMD5: fixityIdentityMD5,
                                        freshPartialMD5: rec.partialMD5)
            ? .carried : .dropped
    }

    /// Apply the snapshotted fields onto a freshly-scanned record.
    /// The new record's scan-derived fields (size, codec, etc.) are
    /// preserved as-is; only the dossier + user-edit fields are
    /// restored. `archiveFixity` is restored only when
    /// `fixityCarry(onto:)` says the bytes still match — otherwise the
    /// record's fixity is left/set nil (unverified). Returns that
    /// decision so the caller can count drops for ONE summary log line.
    @MainActor
    @discardableResult
    func apply(to rec: VideoRecord) -> FixityCarry {
        rec.sceneCaptions = self.sceneCaptions
        rec.sceneCaptionModel = self.sceneCaptionModel
        rec.sceneCaptionDate = self.sceneCaptionDate
        rec.audioTranscript = self.audioTranscript
        rec.audioTranscriptModel = self.audioTranscriptModel
        rec.audioTranscriptDate = self.audioTranscriptDate
        rec.ocrDateCandidates = self.ocrDateCandidates
        rec.ocrText = self.ocrText
        rec.inferredRecordDate = self.inferredRecordDate
        rec.inferredDateConfidence = self.inferredDateConfidence
        rec.inferredDateSource = self.inferredDateSource
        rec.inferredDateRange = self.inferredDateRange
        rec.inferredDateReason = self.inferredDateReason
        rec.dossierProcessedAt = self.dossierProcessedAt
        rec.dossierProcessedBy = self.dossierProcessedBy
        rec.detectedPeople = self.detectedPeople
        rec.suspectedPeople = self.suspectedPeople
        rec.confirmedByUserPeople = self.confirmedByUserPeople
        rec.rejectedPeople = self.rejectedPeople
        rec.mediaDisposition = self.mediaDisposition
        rec.lifecycleStage = self.lifecycleStage
        rec.archiveStage = self.archiveStage
        rec.starRating = self.starRating
        rec.junkScore = self.junkScore
        // `notes` is MACHINE text with two owners (codex 2026-10-18 F2): the
        // history lines travel; probe diagnostics are the scan's — the
        // fresh probe's replace the old ones (MachineNote.rescanMerged).
        rec.notes = MachineNote.rescanMerged(kept: self.notes, fresh: rec.notes)
        rec.tags = self.tags
        rec.userNotes = self.userNotes
        rec.removal = self.removal
        rec.removalRevision = self.removalRevision
        rec.auditSeenOn = self.auditSeenOn
        rec.setAsideReason = self.setAsideReason
        rec.supersededByID = self.supersededByID
        rec.repairConfirmedDate = self.repairConfirmedDate
        rec.derivedFrom = self.derivedFrom
        rec.derivationKind = self.derivationKind
        // Conditional: present ⇒ verified for THESE bytes. A fresh probe
        // arrives with nil; a move-adopted OLD instance still holds its
        // previous fixity, so the nil assignment on drop is load-bearing.
        let carry = fixityCarry(onto: rec)
        rec.archiveFixity = (carry == .carried) ? self.archiveFixity : nil
        // Unconditional: history + location association, not byte claims.
        rec.originalFullPath = self.originalFullPath
        rec.originVolume = self.originVolume
        rec.masterLocation = self.masterLocation
        // Rick's date follows the BYTES (GH #478): a different file at this
        // path gets none (the earlier record keeps it as history — the
        // merge's `keepDatedRowsOfDifferentFiles`). The nil is load-bearing:
        // the merge's live re-read may apply onto a record the snapshot pass
        // already wrote.
        let sameFile = !isDifferentFile(from: rec)
        rec.userDate = sameFile ? self.userDate : nil
        rec.userDateConfidence = sameFile ? self.userDateConfidence : nil
        rec.userPlace = self.userPlace
        rec.userPlaceConfidence = self.userPlaceConfidence
        rec.backupAttestations = self.backupAttestations
        rec.footageDecisions = self.footageDecisions
        rec.footage = self.footage
        rec.familyMusic = self.familyMusic
        rec.perceptualFingerprint = (perceptualFingerprint?.sizeBytes == rec.sizeBytes) ? perceptualFingerprint : nil
        return carry
    }
}

extension VideoScanModel {

    // MARK: - Snapshot helpers
    //
    // Snapshot is taken by startTarget() AND resumeTarget() when the scan
    // begins (resume re-verifies the full checkpoint list, so its
    // completion merge replaces re-seen records exactly like a fresh scan
    // — it needs the same snapshot); applied by the scan-complete codepath
    // in ScanExecution right before
    // commitScanResults performs the root-scoped replace (2026-07-02:
    // the old wipe-at-scan-start is gone — see VideoScanModel+ScanMerge).
    // The intermediate storage `pendingPreservedFields` is keyed by the
    // target's searchPath so two concurrent rescans of different volumes
    // don't collide.

    /// Snapshot dossier + user-edit fields for records under `target`,
    /// keyed by fullPath. Stash on the model so the post-scan merge
    /// can find them. Records that have nothing worth preserving are
    /// skipped to keep the map small.
    @MainActor
    func snapshotPreservedFieldsForRescan(of target: CatalogScanTarget) {
        var map: [String: RescanPreservedFields] = [:]
        var oldIDs: [String: UUID] = [:]
        for rec in records where PathScope.contains(rec.fullPath, within: target.searchPath) { // regression: codex C2
            // Every record's pre-rescan id — the re-link pass needs the
            // POINTER TARGETS too, which may carry nothing else worth
            // restoring (deep-test finding 2).
            oldIDs[rec.fullPath] = rec.id
            let snap = RescanPreservedFields(from: rec)
            if snap.isWorthRestoring || snap.carriesKeptFingerprint || snap.carriesRemovalHistory {
                map[rec.fullPath] = snap
            }
        }
        pendingPreservedFields[target.searchPath] = map
        pendingRescanOldIDs[target.searchPath] = oldIDs
    }

    /// Apply the snapshotted fields onto freshly-scanned records.
    /// Called by ScanExecution right after the scan completes, before
    /// `records.append(contentsOf: targetRecords)`. Returns the count
    /// of records that had preserved fields restored, for logging.
    /// Side effect: clears the snapshot for this target (the data is
    /// no longer needed since it's been merged into the new records).
    ///
    /// Fixity drops (identity guard failed) are counted and reported as
    /// ONE summary line per merge — never per-record spam (fa24921
    /// console etiquette); the first few names ride along so Rick can
    /// find them without grepping.
    @MainActor
    @discardableResult
    func applyPreservedFieldsAfterRescan(
        of target: CatalogScanTarget,
        onto targetRecords: [VideoRecord]
    ) -> Int {
        let oldIDs = pendingRescanOldIDs.removeValue(forKey: target.searchPath) ?? [:]
        var map = pendingPreservedFields.removeValue(forKey: target.searchPath) ?? [:]
        // LIVE fixity re-read (codex #983): the pre-rescan instances are
        // still in `records` here (apply precedes commitScanResults'
        // sweep). One O(records) pass — never a per-record linear scan —
        // collects the ones that matter: any record that has a snapshot,
        // plus any that CARRIES a fixity now (Verify may have restored one
        // onto a record that had nothing worth snapshotting at scan start).
        // Whatever is live wins over the scan-start copy; a record whose
        // old instance is already gone keeps the snapshot as the fallback.
        var fixityMovedDuringScan = 0
        for old in records where PathScope.contains(old.fullPath, within: target.searchPath) {
            if var snap = map[old.fullPath] {
                if snap.archiveFixity != old.archiveFixity {
                    fixityMovedDuringScan += 1
                    snap.archiveFixity = old.archiveFixity
                    map[old.fullPath] = snap
                }
            } else if old.archiveFixity != nil {
                fixityMovedDuringScan += 1
                map[old.fullPath] = RescanPreservedFields(from: old)
            }
        }
        var restored = 0
        var restoredPaths = Set<String>()
        var fixityDropped = 0
        var droppedSample: [String] = []
        for rec in targetRecords {
            guard let snap = map[rec.fullPath] else { continue }
            if snap.apply(to: rec) == .dropped {
                fixityDropped += 1
                if droppedSample.count < 5 { droppedSample.append(rec.filename) }
            }
            restored += 1
            restoredPaths.insert(rec.fullPath)
        }
        // For the merge's live-wins pass (adversarial 2026-10-18 #1): which
        // fresh records carry scan-start curated values that a later edit
        // (even a clear) must override at replacement time.
        pendingRescanRestoredPaths[PathScope.normalize(target.searchPath)] = restoredPaths
        if fixityDropped > 0 {
            let more = fixityDropped > droppedSample.count
                ? " … and \(fixityDropped - droppedSample.count) more" : ""
            let names = droppedSample.joined(separator: ", ") + more
            log("  ⚠ \(fixityDropped) fixity record(s) dropped: bytes changed since verification (\(names)) — these archive copies are now unverified; run Verify copies… on the Master Archive to re-establish them.")
            appLog.write("Rescan preservation: \(fixityDropped) archive fixity record(s) dropped under \(target.searchPath) — size/fingerprint changed since verification: \(names)")
        }
        if fixityMovedDuringScan > 0 {
            appLog.write("Rescan preservation: \(fixityMovedDuringScan) record(s) had their archive fixity changed while the scan ran (Verify Archive Copies) under \(target.searchPath) — the live value was carried, not the scan-start snapshot")
        }
        // Re-link runs even when the preservation map is EMPTY (QA m1,
        // 2026-07-24): pendingRescanOldIDs was captured for exactly this
        // case — pointer TARGETS often carry nothing worth restoring
        // themselves (an awaiting repair's original is a plain record),
        // yet records elsewhere in the catalog point at their pre-rescan
        // ids. The old early-return left those pointers dangling.
        // NOTE: must stay AFTER the apply loop — apply() restores the
        // pointer fields the relink then remaps.
        relinkLifecyclePointersAfterRescan(oldIDs: oldIDs,
                                           targetRecords: targetRecords)
        return restored
    }

    /// Re-link the repair-lifecycle pointers after a rescan (deep-test
    /// finding 2, GH #132). The scan merge mints FRESH record ids
    /// (only move-adoption preserves them), so a restored
    /// `supersededByID` / `derivedFrom` still holds the pointer
    /// target's PRE-RESCAN id and stops resolving — a superseded
    /// original stays safely hidden but "Show Repaired Copy in
    /// Catalog" breaks, and confirm can no longer find an awaiting
    /// repair's original.
    ///
    /// Mechanism: join the pre-rescan fullPath → oldID capture with the
    /// fresh instances (same fullPath) to build oldID → newID, then
    /// remap both pointers wherever the OLD id has a mapping — on the
    /// fresh instances AND on every record elsewhere in the catalog
    /// that points INTO the rescanned tree (repair on volume A,
    /// original on rescanned volume B). Pointers whose old id has no
    /// mapping are left alone: either the target lives outside the
    /// rescan (its id is unchanged and still resolves) or its file
    /// genuinely vanished (nothing to re-link). Identity mappings from
    /// move-adopted ids are harmless no-ops.
    /// Also run by the merge's live-wins pass (ScanMerge,
    /// `reconcileLivePreservedFieldsBeforeReplacement`) so a pointer edited
    /// while the scan ran is re-linked too — hence internal, not private.
    @MainActor
    func relinkLifecyclePointersAfterRescan(
        oldIDs: [String: UUID],
        targetRecords: [VideoRecord]
    ) {
        guard !oldIDs.isEmpty else { return }
        var oldToNew: [UUID: UUID] = [:]
        oldToNew.reserveCapacity(targetRecords.count)
        for rec in targetRecords {
            if let oldID = oldIDs[rec.fullPath] {
                oldToNew[oldID] = rec.id
            }
        }
        guard !oldToNew.isEmpty else { return }

        func relink(_ rec: VideoRecord) {
            if let sup = rec.supersededByID, let fresh = oldToNew[sup], fresh != sup {
                rec.supersededByID = fresh
            }
            if let src = rec.derivedFrom, let fresh = oldToNew[src], fresh != src {
                rec.derivedFrom = fresh
            }
            // Find Similar Footage: the person's answers name the OTHER
            // record by id (both sides hold one) — follow it to its new id.
            if rec.footageDecisions.contains(where: { oldToNew[$0.otherID] != nil }) {
                rec.footageDecisions = rec.footageDecisions.map { d in
                    guard let fresh = oldToNew[d.otherID] else { return d }
                    return FootageDecision(otherID: fresh, verdict: d.verdict, decidedAt: d.decidedAt)
                }
            }
            if var f = rec.footage, let fresh = oldToNew[f.likelyOriginalID], fresh != f.likelyOriginalID {
                f.likelyOriginalID = fresh
                rec.footage = f
            }
        }
        for rec in targetRecords { relink(rec) }
        // Records OUTSIDE the rescanned tree can point into it — the
        // old instances under the root are about to be replaced by the
        // merge, so touching them is harmless; everything else gets its
        // pointers fixed. One O(catalog) pass, pointer fields only.
        for rec in records { relink(rec) }

        // A confirm-undo batch armed before this rescan references the
        // PRE-RESCAN ids; after the instance swap its Undo would be a
        // silent no-op. Drop the stale banner — precisely, only when it
        // references a record this rescan replaced with a NEW id.
        if let batch = lastConfirmBatch,
           batch.snapshots.contains(where: { snap in
               (oldToNew[snap.repairID] ?? snap.repairID) != snap.repairID
                   || (oldToNew[snap.originalID] ?? snap.originalID) != snap.originalID
           }) {
            lastConfirmBatch = nil
        }
    }

    /// Discard the preservation snapshot WITHOUT restoring it.
    /// Called when something has gone wrong and we want to abandon
    /// the snapshot rather than rebuild records from it (e.g. the
    /// volume was retired mid-scan, or a programming bug means the
    /// new records aren't usable). Today only used as a defensive
    /// cleanup so the map doesn't grow unbounded.
    @MainActor
    func discardPreservedFieldsSnapshot(of target: CatalogScanTarget) {
        pendingPreservedFields.removeValue(forKey: target.searchPath)
        pendingRescanOldIDs.removeValue(forKey: target.searchPath)
        pendingRescanRestoredPaths.removeValue(forKey: PathScope.normalize(target.searchPath))
    }
}
