// AnalyzeCoverage.swift
// "x of y eligible · z%" for every cycler, from the stamps that exist
// TODAY (Phase A trial, 2026-10-02 — no new stamps, no engine changes):
//
//   Duplicates      dupAnalyzedAt
//   Footage         footage.scannedAt   — groups stamp only their MEMBERS,
//                                         a singleton has no stamp → the row
//                                         says "coverage unknown" honestly
//   Scene Captions  sceneCaptionDate / sceneCaptions (or the dossier pass
//                   stamp dossierProcessedAt — a pass that found no scene
//                   still ran)
//   OCR             no stamp of its own → dossierProcessedAt is the proxy;
//                   "n with text found" rides beside it
//   Transcribe      audioTranscriptDate / audioTranscript, or the dossier
//                   pass stamp — the batch treats a stamped file as analyzed
//                   and never transcribes it again, so a stamp with no
//                   transcript is observed, not "left"; it is counted apart
//                   (`secondary`: "analyzed without a transcript")
//   Correlate       pairs + unpaired video-only / audio-only (no %)
//   Signatures      contentHash present (contentHashAt is nil on legacy rows)
//   Embedded Dates  embeddedCreationDate present — a file with no tag can
//                   never be "covered"; the row says so
//   Date Inference  inferredRecordDate present, over records with no user date
//
// INTEGRITY ROWS (Catalog Status, 2026-10-16) ride the same pass:
//   File Presence   no per-record stamp — eligible/offline are tallied
//                   here (live rows by drive); "covered" comes from the
//                   last audit's catalog-audit.json (CatalogFreshnessRows)
//   Full Hashes     a stored whole-file SHA-256 (VideoScanModel
//                   .storedFullDigest) — a sampled `v1:` hash does NOT count
//   Sound Prints    audioFingerprint stamp present (fingerprinted or noAudio),
//                   or the file was tried 3 times by this engine with no
//                   print (GH #416 part 2) — observed, not "left"; counted
//                   apart as "gave up after 3 tries"
//
// DENOMINATOR = eligible AND reachable (design §5.5 revision): a record on
// a drive that is not connected is counted as "offline", a DRM / photo /
// out-of-scope / junk record as "not applicable", so 100% is reachable and
// means "everything I can see is current".
//
// Same contract as VolumeDashboard.swift: the view projects on the main
// actor (one pass, Sendable rows), this calculator runs in a detached task,
// the result is cached and read O(1) by every view body. Budgeted for 100k
// records (scale test: AnalyzeCoverageTests).
//
// MEMORY. One AnalyzeCoverageInput per active record: ~96 bytes of flags
// and dates plus the path string (~80 bytes average) ≈ 18 MB at 100k,
// freed when the compute ends. The report itself is a few hundred Ints.
//
// (For Rick: `nonisolated` + value types ≈ "no shared state, safe to run
// on any thread"; the `[String: Counts]` dictionaries ≈ std::unordered_map.)

import Foundation
import VideoScanCore

// MARK: - Input projection

/// The facts the coverage math needs from one record. Built on the main
/// actor (`VideoRecord` is main-actor bound), consumed off it.
struct AnalyzeCoverageInput: Sendable, Equatable {
    var fullPath: String
    var filename: String
    var streamTypeRaw: String
    var sizeBytes: Int64
    /// purged / set-aside / superseded — hidden cruft, out of every cycler.
    var isHidden: Bool
    /// lifecycleStage ∈ `LifecycleStage.dossierStages` — the dossier pool's
    /// gate (Cataloged / Workbench / In Triage / Archived since Rick's
    /// 2026-10-10 ruling).
    var lifecycleOK: Bool
    /// Its bytes could not be decoded and it has no dossier — its own
    /// needs-reformat flag, or another copy of the same content's
    /// (`DossierPoolStatus`, the batch's own skip rule). A batch skips it,
    /// so the dossier cyclers count it "not applicable" until it is retried.
    var awaitingReformat: Bool
    var isJunk: Bool
    var drmProtected: Bool
    var dupStamped: Bool
    var footageScannedAt: Date?
    var dossierStamped: Bool
    var hasCaptions: Bool
    var hasOCRText: Bool
    var hasTranscript: Bool
    var isPaired: Bool
    var hasHash: Bool
    var hasEmbeddedDate: Bool
    var hasInferredDate: Bool
    var hasUserDate: Bool
    /// A stored whole-file SHA-256 covering exactly the catalog's size.
    var hasFullDigest: Bool
    var fullDigestAt: Date?
    /// Fingerprint Sound's CURRENT stamp (fingerprinted or "no sound"):
    /// the planner's `need` said `.stamped` (GH #442 — a stale stamp is
    /// not one; the job reads that file again).
    var hasSoundStamp: Bool
    var soundStampAt: Date?
    /// No current stamp, but tried `AudioFingerprintAttempt.cap` times by
    /// this engine without a print — the plan skips it (GH #416 part 2).
    var soundGaveUp: Bool
    /// No digest at all: the job cannot key it, so it is not "left to do"
    /// for Sound Prints (the planner's `.noDigest`; GH #442). +1 byte a row.
    var soundNoDigest: Bool
    /// GH #402: this row's stored OCR date captions the verdict calls
    /// degenerate (`!!!!…`, written before the caption path refused them).
    /// Read-only count for the Catalog Status information line. One Int a
    /// row: +8 bytes, ≈ 0.8 MB more at 100k, freed with the inputs.
    var degenerateOCRDates: Int

    init(fullPath: String, filename: String = "", streamTypeRaw: String = StreamType.videoAndAudio.rawValue,
         sizeBytes: Int64 = 1, isHidden: Bool = false, lifecycleOK: Bool = true,
         awaitingReformat: Bool = false, isJunk: Bool = false,
         drmProtected: Bool = false, dupStamped: Bool = false, footageScannedAt: Date? = nil,
         dossierStamped: Bool = false, hasCaptions: Bool = false, hasOCRText: Bool = false,
         hasTranscript: Bool = false, isPaired: Bool = false, hasHash: Bool = false,
         hasEmbeddedDate: Bool = false, hasInferredDate: Bool = false, hasUserDate: Bool = false,
         hasFullDigest: Bool = false, fullDigestAt: Date? = nil,
         hasSoundStamp: Bool = false, soundStampAt: Date? = nil, soundGaveUp: Bool = false, soundNoDigest: Bool = false,
         degenerateOCRDates: Int = 0) {
        self.fullPath = fullPath
        self.degenerateOCRDates = degenerateOCRDates
        self.filename = filename.isEmpty ? (fullPath as NSString).lastPathComponent : filename
        self.streamTypeRaw = streamTypeRaw
        self.sizeBytes = sizeBytes
        self.isHidden = isHidden
        self.lifecycleOK = lifecycleOK
        self.awaitingReformat = awaitingReformat
        self.isJunk = isJunk
        self.drmProtected = drmProtected
        self.dupStamped = dupStamped
        self.footageScannedAt = footageScannedAt
        self.dossierStamped = dossierStamped
        self.hasCaptions = hasCaptions
        self.hasOCRText = hasOCRText
        self.hasTranscript = hasTranscript
        self.isPaired = isPaired
        self.hasHash = hasHash
        self.hasEmbeddedDate = hasEmbeddedDate
        self.hasInferredDate = hasInferredDate
        self.hasUserDate = hasUserDate
        self.hasFullDigest = hasFullDigest
        self.fullDigestAt = fullDigestAt
        self.hasSoundStamp = hasSoundStamp
        self.soundStampAt = soundStampAt
        self.soundGaveUp = soundGaveUp
        self.soundNoDigest = soundNoDigest
    }

    /// The dossier pool's gate, minus the Analysis Scope (applied by the
    /// calculator): admitted by stage, not awaiting reformat, not junk,
    /// not DRM.
    var inDossierPool: Bool { lifecycleOK && !awaitingReformat && !isJunk && !drmProtected }

    /// A file with bytes at a path — what Signatures, Full Hashes and
    /// Sound Prints can read at all.
    var hasBytes: Bool { sizeBytes > 0 && !fullPath.isEmpty }

    /// Sound Prints has its answer: a stamp, or it gave up after the cap
    /// (GH #416 part 2 — observed, never "left to analyze").
    var soundObserved: Bool { hasSoundStamp || soundGaveUp }

    /// Sound Prints is meant for this file: bytes at a path and a digest
    /// to key the print on — exactly the rows the planner can plan.
    var soundApplies: Bool { hasBytes && !soundNoDigest }

    /// 1 when this file counts in "N gave up after 3 tries", else 0.
    var soundGaveUpCount: Int { hasBytes && soundGaveUp ? 1 : 0 }

    /// 1 when this file has bytes but no digest (the note's "never hashed").
    var soundNoDigestCount: Int { hasBytes && soundNoDigest ? 1 : 0 }

    /// Project one live record. Main actor (the record lives there).
    /// `unreadable`: the pass's index (`project` builds it once).
    @MainActor
    init(record r: VideoRecord) { self.init(record: r, unreadable: .none) }

    @MainActor
    init(record r: VideoRecord, unreadable: UnreadableContentIndex) {
        let pool = DossierPoolStatus(r, unreadable: unreadable)
        // GH #442: the planner's own verdict, so the band counts what the
        // job would do (rule 4: one rule for one fact). O(1) a row.
        let sound = AudioFingerprintBackfillPlanner.need(r)
        let soundStamp: AudioFingerprintStamp? = { if case .stamped(let s) = sound { return s }; return nil }()
        self.init(fullPath: r.fullPath,
                  filename: r.filename,
                  streamTypeRaw: r.streamTypeRaw,
                  sizeBytes: r.sizeBytes,
                  isHidden: r.isPurged || r.isSetAside || r.isSuperseded,
                  lifecycleOK: pool != .retired,
                  awaitingReformat: pool == .awaitingReformat,
                  isJunk: r.mediaDisposition == .confirmedJunk,
                  drmProtected: r.drmProtected,
                  dupStamped: r.dupAnalyzedAt != nil,
                  footageScannedAt: r.footage?.scannedAt,
                  dossierStamped: r.dossierProcessedAt != nil,
                  hasCaptions: r.sceneCaptionDate != nil || !r.sceneCaptions.isEmpty,
                  hasOCRText: !r.ocrText.isEmpty || !r.usableOCRDates.isEmpty,   // GH #402
                  hasTranscript: r.audioTranscriptDate != nil || !(r.audioTranscript ?? "").isEmpty,
                  isPaired: r.pairedWith != nil,
                  hasHash: !r.contentHash.isEmpty,
                  hasEmbeddedDate: r.embeddedCreationDate != nil,
                  hasInferredDate: r.inferredRecordDate != nil,
                  hasUserDate: !(r.userDate ?? "").isEmpty,
                  hasFullDigest: VideoScanModel.storedFullDigest(r) != nil,
                  fullDigestAt: VideoScanModel.storedFullDigest(r) == nil ? nil : r.contentFixity?.computedAt,
                  hasSoundStamp: soundStamp != nil,
                  soundStampAt: soundStamp?.computedAt,
                  soundGaveUp: { if case .gaveUp = sound { return true }; return false }(),
                  soundNoDigest: sound == .noDigest,
                  // O(this row's OCR dates); rows without any skip the verdict.
                  degenerateOCRDates: r.ocrDateCandidates.count - r.usableOCRDates.count)
    }
}

/// Where each catalogued volume stands: its scan-target root and whether
/// it is connected right now. Built on the main actor from `scanTargets`.
struct AnalyzeVolumeFact: Sendable, Equatable, Hashable {
    var root: String
    var isReachable: Bool
    var isRetired: Bool
}

// MARK: - Result

/// Coverage for one cycler, catalog-wide or on one volume.
struct AnalyzeCoverageCounts: Sendable, Equatable {
    /// Eligible and on a connected drive — the denominator.
    var eligible = 0
    /// Of `eligible`, stamped/current.
    var covered = 0
    /// Eligible, but on a drive that is not connected.
    var offline = 0
    /// Active records this cycler does not apply to (DRM, photos, out of
    /// scope, junk, zero-byte, no video stream, …).
    var notApplicable = 0
    /// Newest stamp seen (any volume) — "last checked …".
    var newestStamp: Date?
    /// A secondary tally the row mentions ("n with text found", "n grouped").
    var secondary = 0

    var remaining: Int { max(0, eligible - covered) }
    var percent: Double { eligible > 0 ? Double(covered) / Double(eligible) * 100 : 100 }

    /// Count one record into the right bucket (and remember the newest
    /// stamp / the secondary tally).
    mutating func record(applies: Bool, reachable: Bool, covered: Bool, stamp: Date?, secondary: Bool) {
        if !applies {
            notApplicable += 1
        } else if !reachable {
            offline += 1
        } else {
            eligible += 1
            if covered { self.covered += 1 }
        }
        if secondary { self.secondary += 1 }
        if let stamp, newestStamp.map({ stamp > $0 }) ?? true { newestStamp = stamp }
    }

    /// "1,204 of 1,513 eligible · 80%"
    var line: String {
        guard eligible > 0 else { return "nothing eligible" }
        return "\(covered.formatted()) of \(eligible.formatted()) eligible · \(Self.percentText(percent))"
    }

    /// "12 offline · 3 not applicable" (empty when both are zero).
    var sideLine: String {
        var parts: [String] = []
        if offline > 0 { parts.append("\(offline.formatted()) offline") }
        if notApplicable > 0 { parts.append("\(notApplicable.formatted()) not applicable") }
        return parts.joined(separator: " · ")
    }

    static func percentText(_ p: Double) -> String {
        if p >= 100 { return "100%" }
        if p > 99 { return ">99%" }
        if p > 0 && p < 1 { return "<1%" }
        return String(format: "%.0f%%", p)
    }
}

/// Correlate is counted differently: pairs and the unpaired candidates.
struct AnalyzeCorrelateCounts: Sendable, Equatable {
    var pairs = 0
    var unpairedVideoOnly = 0
    var unpairedAudioOnly = 0
    var offlineCandidates = 0

    var unpaired: Int { unpairedVideoOnly + unpairedAudioOnly }

    /// "412 pairs · 13 video-only + 9 audio-only unpaired"
    var line: String {
        var s = "\(pairs.formatted()) pair\(pairs == 1 ? "" : "s")"
        if unpaired > 0 {
            s += " · \(unpairedVideoOnly.formatted()) video-only + \(unpairedAudioOnly.formatted()) audio-only unpaired"
        } else {
            s += " · nothing unpaired"
        }
        return s
    }
}

/// Everything the panel and the toolbar menu read. O(1) reads.
struct AnalyzeCoverageReport: Sendable, Equatable {
    var byCycler: [AnalyzeCycler: AnalyzeCoverageCounts] = [:]
    /// Per-volume breakdown for the cyclers with a volume scope, keyed by
    /// scan-target root; records under no known root fall under
    /// `AnalyzeCoverageCalculator.otherRoot`.
    var byVolume: [AnalyzeCycler: [String: AnalyzeCoverageCounts]] = [:]
    var correlate = AnalyzeCorrelateCounts()
    /// Active (non-hidden) records seen.
    var activeRecords = 0
    /// Rows marked Missing, split by whether another copy is present (the
    /// Catalog Status band's review items, Rick 2026-10-20).
    var missingCopies = MissingCopyCounts()
    /// GH #402: degenerate OCR date captions still stored on live rows
    /// (Catalog Status information line; read-only, nothing supersedes them yet).
    var degenerateOCRDates = 0
    /// Files Sound Prints gave up on after `AudioFingerprintAttempt.cap`
    /// tries by this engine (counted as covered — observed — and said apart).
    var soundGaveUp = 0
    /// Files with bytes but no digest at all: Sound Prints cannot key them
    /// (not applicable, said apart — GH #442). Full Hashes counts them too.
    var soundNoDigest = 0
    /// Connected files the dossier cyclers would analyze but whose bytes
    /// could not be decoded (`AnalyzeCoverageInput.awaitingReformat`): not
    /// "left" — a batch skips them — and said apart on the Content line.
    var cannotDecode = 0
    /// Catalog ▸ Tidy Catalog…'s live counts (Rick 2026-11-01; CatalogTidy.swift).
    var tidy = CatalogTidyCounts()
    /// Catalog Status's Content indicator (Rick 2026-11-03): per FILE, over
    /// the `contentAnalyzers` — eligible = a connected file at least one of
    /// them applies to; covered = every one that applies is stamped;
    /// offline = such a file on a drive not connected. "N left to analyze"
    /// is `remaining`. One counter, +0 bytes per record.
    var contentFiles = AnalyzeCoverageCounts()
    /// Live (non-hidden) records on a drive not connected now, by scan-target
    /// root (`otherRoot` for none) — the Files line names the drives. One
    /// entry per drive: a few dozen strings.
    var offlineFilesByRoot: [String: Int] = [:]
    /// When these counts were computed — a CAPTION ("counts as of …"),
    /// deliberately outside `==` below.
    var computedAt: Date = Date(timeIntervalSince1970: 0)

    /// Equality is the publish gate (AnalyzeCoverageSnapshot, and the
    /// freshness snapshot behind it): identical counts recomputed later
    /// are NOT a change, or every debounced pass would invalidate the
    /// Analyze menu and panel (codex cycle #80, P2). The caption keeps the
    /// time of the last real change. (For Rick: a hand-written operator==
    /// instead of the compiler's memberwise one.)
    static func == (lhs: AnalyzeCoverageReport, rhs: AnalyzeCoverageReport) -> Bool {
        lhs.byCycler == rhs.byCycler
            && lhs.byVolume == rhs.byVolume
            && lhs.correlate == rhs.correlate
            && lhs.activeRecords == rhs.activeRecords
            && lhs.missingCopies == rhs.missingCopies
            && lhs.degenerateOCRDates == rhs.degenerateOCRDates
            && lhs.soundGaveUp == rhs.soundGaveUp
            && lhs.soundNoDigest == rhs.soundNoDigest
            && lhs.cannotDecode == rhs.cannotDecode
            && lhs.tidy == rhs.tidy
            && lhs.contentFiles == rhs.contentFiles
            && lhs.offlineFilesByRoot == rhs.offlineFilesByRoot
    }

    /// Cyclers whose per-record stamp does not exist today, so the
    /// "x of y" line would be a guess. Footage (singletons carry nothing);
    /// File Presence (the audit keeps one run marker, not a stamp per row —
    /// its "covered" is supplied by CatalogFreshnessRows from that marker).
    /// Issues (stage 4): its answers are kept per CONTENT in issue_runs, read
    /// by the Issues column; this per-record pass does not count them.
    static let coverageUnknown: Set<AnalyzeCycler> = [.footage, .filePresence, .integrity, .issues]

    /// The analyzers whose stamps say "analyzed" — Catalog Status's Content
    /// counts. Embedded Dates and Inferred Dates are not here: a file whose
    /// camera wrote no date can never carry their stamp, so their "left" is
    /// not "not yet analyzed" (the line says so). Footage and Correlate keep
    /// no per-file stamp (coverageUnknown / pairs).
    static let contentAnalyzers: [AnalyzeCycler] = [.fullHashes, .soundPrints, .duplicates, .sceneCaptions,
                                                     .ocr, .transcribe, .fileSignatures]

    func counts(_ c: AnalyzeCycler) -> AnalyzeCoverageCounts { byCycler[c] ?? AnalyzeCoverageCounts() }

    /// Whether "x of y eligible · z%" is meaningful for this cycler.
    func coverageKnown(_ c: AnalyzeCycler) -> Bool { !Self.coverageUnknown.contains(c) }

    /// One-line summary for the toolbar menu row.
    func menuSummary(_ c: AnalyzeCycler, now: Date = Date()) -> String {
        if c == .correlate { return correlate.line }
        let k = counts(c)
        if c == .issues { return "by hand \u{2014} checks every file without a current answer" }
        if !coverageKnown(c) {
            var s = "\(k.secondary.formatted()) grouped"
            if let d = k.newestStamp { s += " · last run \(AnalyzeRowStateRule.relative(d, now: now))" }
            return s
        }
        if k.eligible == 0 { return "nothing eligible" }
        if k.remaining == 0 { return "current · \(k.covered.formatted()) of \(k.eligible.formatted())" }
        return "\(AnalyzeCoverageCounts.percentText(k.percent)) · \(k.remaining.formatted()) to go"
    }
}

// MARK: - The dossier cyclers' verdict on one file

/// Scene Captions, OCR and Transcribe are ONE engine (the dossier batch); this
/// is its rule for one file, the batch's own: the pool (stage, junk, DRM,
/// cannot decode — `DossierPoolStatus`), the Analysis Scope, never a photo,
/// and the streams. (For Rick: a small value computed once per row, like a
/// C++ struct of flags returned by a pure function.)
struct AnalyzeDossierVerdict: Sendable, Equatable {
    /// Scene Captions and OCR apply (a video stream).
    let video: Bool
    /// Transcribe applies (an audio stream).
    let audio: Bool
    /// The batch has its answer for Transcribe: a transcript, or the dossier
    /// pass ran — the batch's own "already analyzed", it never transcribes
    /// that file again (Rick 2026-11-06, "88 left").
    let transcribeObserved: Bool
    /// Transcribe applies and was observed WITHOUT a transcript (said apart).
    let withoutTranscript: Bool
    /// The batch would analyze it but its bytes could not be decoded
    /// (`awaitingReformat`): not left, said apart.
    let cannotDecode: Bool

    init(_ r: AnalyzeCoverageInput, scope: AnalysisScope) {
        let stream = StreamType(rawValue: r.streamTypeRaw) ?? .ffprobeFailed
        let hasVideo = stream == .videoAndAudio || stream == .videoOnly
        let hasAudio = stream == .videoAndAudio || stream == .audioOnly
        let isPhoto: Bool = {
            if case .photo = AnalysisScope.classify(streamTypeRaw: r.streamTypeRaw, filename: r.filename) { return true }
            return false
        }()
        let eligible = scope.includes(streamTypeRaw: r.streamTypeRaw, filename: r.filename) && !isPhoto
            && r.lifecycleOK && !r.isJunk && !r.drmProtected
        let applies = eligible && !r.awaitingReformat
        video = applies && hasVideo
        audio = applies && hasAudio
        transcribeObserved = r.hasTranscript || r.dossierStamped
        withoutTranscript = audio && r.dossierStamped && !r.hasTranscript
        cannotDecode = eligible && r.awaitingReformat && (hasVideo || hasAudio)
    }
}

// MARK: - Per-file tally (Catalog Status's Content indicator, 2026-11-03)

/// One FILE's view across the content analyzers, folded into two totals:
/// files with at least one counted analysis left (`contentFiles`), and live
/// files per drive not connected (`offlineByRoot`). begin → note per
/// cycler → end, once per record (≈ a per-row accumulator struct in C++).
/// Memory: two Bools, one Counts, one entry per offline drive.
struct AnalyzePerFileTally {
    private static let counted = Set(AnalyzeCoverageReport.contentAnalyzers)
    private var applies = false
    private var left = false
    private(set) var contentFiles = AnalyzeCoverageCounts()
    private(set) var offlineByRoot: [String: Int] = [:]

    mutating func begin() { applies = false; left = false }

    /// One cycler's verdict on this record; only the counted ones matter.
    mutating func note(_ c: AnalyzeCycler, applies a: Bool, covered: Bool) {
        guard a, Self.counted.contains(c) else { return }
        applies = true
        left = left || !covered
    }

    mutating func end(root: String, reachable: Bool) {
        contentFiles.record(applies: applies, reachable: reachable, covered: !left, stamp: nil, secondary: false)
        guard !reachable else { return }
        offlineByRoot[root, default: 0] += 1
    }
}

// MARK: - Calculator (pure)

enum AnalyzeCoverageCalculator {

    static let otherRoot = "(other)"

    // MARK: Projection (main actor side)

    /// One pass over the live records → Sendable rows. Hidden records
    /// (purged / set-aside / superseded) are dropped here; nothing else is.
    @MainActor
    static func project(_ records: [VideoRecord]) -> [AnalyzeCoverageInput] {
        var out: [AnalyzeCoverageInput] = []
        out.reserveCapacity(records.count)
        // Every row is evidence (hidden ones too): the batch builds the same.
        let unreadable = UnreadableContentIndex(records: records)
        for r in records where !(r.isPurged || r.isSetAside || r.isSuperseded) {
            out.append(AnalyzeCoverageInput(record: r, unreadable: unreadable))
        }
        return out
    }

    @MainActor
    static func volumeFacts(_ targets: [CatalogScanTarget]) -> [AnalyzeVolumeFact] {
        targets.compactMap { t in
            let root = VolumeDashboardCalculator.normalizedRoot(t.searchPath)
            guard !root.isEmpty else { return nil }
            return AnalyzeVolumeFact(root: root, isReachable: t.isReachable, isRetired: t.isRetired)
        }
    }

    // MARK: One file's content analyzers

    /// The content analyzers' verdict on ONE file, in `contentAnalyzers`
    /// order: does it apply, is its stamp present, the stamp's date where the
    /// row carries one, and the row's secondary tally. The catalog-wide count
    /// below and the File Journey's "Analyzed" tick both read this, so they
    /// cannot disagree (rule 4). Hashes, sound prints and signatures: anything
    /// with bytes. Duplicates: every active record. Captions, OCR, Transcribe:
    /// the dossier batch's own verdict. A non-escaping closure, so nothing is
    /// allocated per record (≈ a C++ template visitor).
    static func forEachContentAnalyzer(_ r: AnalyzeCoverageInput, dossier: AnalyzeDossierVerdict,
                                       _ body: (_ cycler: AnalyzeCycler, _ applies: Bool, _ covered: Bool,
                                                _ stamp: Date?, _ secondary: Bool) -> Void) {
        body(.fullHashes, r.hasBytes, r.hasFullDigest, r.fullDigestAt, false)
        body(.soundPrints, r.soundApplies, r.soundObserved, r.soundStampAt, false)
        body(.duplicates, true, r.dupStamped, nil, false)
        body(.sceneCaptions, dossier.video, r.hasCaptions || r.dossierStamped, nil, false)
        body(.ocr, dossier.video, r.dossierStamped, nil, r.hasOCRText)
        body(.transcribe, dossier.audio, dossier.transcribeObserved, nil, dossier.withoutTranscript)
        body(.fileSignatures, r.hasBytes, r.hasHash, nil, false)
    }

    // MARK: Entry point

    /// `volumes`: every scan target's root + reachability. `mountedRoots`:
    /// the kernel mount table (for records under no scan target — a
    /// `/Volumes/X` path is reachable iff X is mounted; anything else is
    /// treated as reachable, like `VolumeReachability` does for internal
    /// paths without a stat). `scope`: the dossier Analysis Scope.
    static func compute(inputs: [AnalyzeCoverageInput],
                        volumes: [AnalyzeVolumeFact],
                        mountedRoots: Set<String>,
                        scope: AnalysisScope,
                        now: Date = Date()) -> AnalyzeCoverageReport {
        var report = AnalyzeCoverageReport()
        report.computedAt = now
        report.activeRecords = inputs.count

        // Longest root first so "/Volumes/X9" never claims "/Volumes/X9-Matt"
        // (component-wise test) and a nested target wins over its parent.
        let roots = volumes.sorted { $0.root.count > $1.root.count }
        var reachableByRoot: [String: Bool] = [:]
        for v in roots { reachableByRoot[v.root] = v.isReachable && !v.isRetired }

        func rootAndReachability(_ path: String) -> (root: String, reachable: Bool) {
            for v in roots where VolumeDashboardCalculator.isUnder(path, root: v.root) {
                return (v.root, reachableByRoot[v.root] ?? false)
            }
            if path.hasPrefix("/Volumes/") {
                let name = path.dropFirst(9).prefix { $0 != "/" }
                return (otherRoot, mountedRoots.contains("/Volumes/" + name))
            }
            return (otherRoot, true)
        }

        var by: [AnalyzeCycler: AnalyzeCoverageCounts] = [:]
        var byVol: [AnalyzeCycler: [String: AnalyzeCoverageCounts]] = [:]
        for c in AnalyzeCycler.allCases { by[c] = AnalyzeCoverageCounts() }
        for c in AnalyzeCycler.allCases where c.hasVolumeScope { byVol[c] = [:] }
        var corr = AnalyzeCorrelateCounts()
        var pairedRecords = 0
        var perFile = AnalyzePerFileTally()

        /// Tally one record for one cycler — catalog-wide and, where the
        /// cycler has a volume scope, for its volume. `applies` = the cycler
        /// is meant for this record at all; `covered` = its stamp is present.
        func tally(_ c: AnalyzeCycler, root: String, reachable: Bool,
                   applies: Bool, covered: Bool, stamp: Date? = nil, secondary: Bool = false) {
            by[c, default: AnalyzeCoverageCounts()]
                .record(applies: applies, reachable: reachable, covered: covered, stamp: stamp, secondary: secondary)
            // Optional-chained subscript write: a no-op for cyclers with no
            // per-volume table (≈ `if (p) p->at(root).record(…)`).
            byVol[c]?[root, default: AnalyzeCoverageCounts()]
                .record(applies: applies, reachable: reachable, covered: covered, stamp: stamp, secondary: secondary)
            perFile.note(c, applies: applies, covered: covered)
        }

        for r in inputs {
            if r.isHidden { continue }
            report.degenerateOCRDates += r.degenerateOCRDates
            let (root, reachable) = rootAndReachability(r.fullPath)
            perFile.begin()
            let stream = StreamType(rawValue: r.streamTypeRaw) ?? .ffprobeFailed

            // Integrity (Catalog Status, 2026-10-16). Presence: every live
            // row is asked, by drive; nothing per row records the answer
            // (covered comes from the audit marker). Hashes and sound
            // prints: anything with bytes, like Signatures.
            tally(.filePresence, root: root, reachable: reachable, applies: true, covered: false)
            tally(.integrity, root: root, reachable: reachable, applies: true, covered: false)
            // Issues is NOT tallied here: its answers are per content, in issue_runs (coverageUnknown) — its
            // counts stay zero, so no sum over the kinds can read a file as "left" for want of one.
            report.soundGaveUp += r.soundGaveUpCount
            report.soundNoDigest += r.soundNoDigestCount

            // The seven content analyzers (hashes, sound prints, duplicates,
            // captions, OCR, transcribe, signatures): one rule per file,
            // shared with the File Journey's "Analyzed" tick.
            let dossier = AnalyzeDossierVerdict(r, scope: scope)
            forEachContentAnalyzer(r, dossier: dossier) { cycler, applies, covered, stamp, secondary in
                // "observed without a transcript" is counted on connected drives only.
                tally(cycler, root: root, reachable: reachable, applies: applies, covered: covered, stamp: stamp,
                      secondary: cycler == .transcribe ? (reachable && secondary) : secondary)
            }

            // Footage: only MEMBERS carry a stamp — tracked as `secondary`
            // (grouped) plus the newest run; `eligible`/`covered` are still
            // tallied so the per-volume disclosure can show "n grouped of m".
            tally(.footage, root: root, reachable: reachable, applies: true,
                  covered: r.footageScannedAt != nil, stamp: r.footageScannedAt,
                  secondary: r.footageScannedAt != nil)

            if reachable && dossier.cannotDecode { report.cannotDecode += 1 }

            // Correlate: pairs and the unpaired A/V-only candidates.
            if r.isPaired { pairedRecords += 1 }
            if stream.needsCorrelation && !r.isPaired {
                if !reachable { corr.offlineCandidates += 1 }
                else if stream == .videoOnly { corr.unpairedVideoOnly += 1 }
                else { corr.unpairedAudioOnly += 1 }
            }

            // Embedded dates: ffprobe-failed rows can't be probed.
            tally(.embeddedDates, root: root, reachable: reachable,
                  applies: stream != .ffprobeFailed && !r.fullPath.isEmpty, covered: r.hasEmbeddedDate)

            // Date inference: metadata only — reachability is irrelevant,
            // so every applicable record counts as reachable here.
            tally(.dateInference, root: root, reachable: true,
                  applies: !r.hasUserDate, covered: r.hasInferredDate)
            perFile.end(root: root, reachable: reachable)
        }
        corr.pairs = pairedRecords / 2
        report.contentFiles = perFile.contentFiles
        report.offlineFilesByRoot = perFile.offlineByRoot
        report.byCycler = by
        report.byVolume = byVol
        report.correlate = corr
        return report
    }
}
