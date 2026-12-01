// CopyFamilyAssessor.swift
// Promote-Helper slice 1 (docs/promote_helper_plan.md, spec
// docs/promote-helper-workflow.md): given one copy family — every catalog
// record that is (or claims to be) the same recording — collapse the
// physical copies into distinct REPRESENTATIONS, decide which one is the
// original source master, pick the instance of it to promote, and list
// the actions that make sense. Pure and Sendable: the main actor projects
// `CopyFamilyInput`s from records (+ DuplicateKeeperPolicy for volume
// rank and human-metadata score); everything here is table-testable.
//
// THE DECISION IS LEXICOGRAPHIC (spec): 1 same complete recording incl.
// audio → 2 known original generation over derivatives → 3 reject
// damaged / truncated → 4 preserve native structure → 5 format
// sustainability → 6 drive reliability + human metadata ONLY among
// byte-identical instances. Size, resolution, bitrate never win alone.
//
// Roles (one per representation):
//   originalSource        native acquisition encoding (DV, DVCPRO, HDV
//                         MPEG-2, MJPEG, camera AVC/HEVC-from-device) or
//                         the lineage root — "promote this first"
//   presumedOriginal      no native codec in the family; the lineage root
//                         / lossless / oldest-stamped candidate — flagged
//                         UNCONFIRMED
//   byteIdenticalCopy     (instances, not a role) — same contentHash
//   preservationCompanion FFV1/lossless audio with provenance to the
//                         original — optional companion
//   editingDerivative     ProRes / DNxHD / DNxHR
//   accessCopy            HEVC / H.264 / AAC
//   unconfirmedVariant    damaged, truncated, duration off, provenance
//                         unknown lossless (the "37 GB FFV1" case)
//
// NOTE `ArchiveReadiness.formatRisk` is longevity advice; it is not a
// fidelity signal and is deliberately NOT consulted here.
//
// ISSUES (DECISIONS 2026-11-30, one standard for every path to the
// archive): rule 3's "damaged" is ArchiveReadiness's ONE issues standing,
// projected by the caller (`CopyFamilyInput.issues`) — the same answer the
// Archive Angel's copy chooser reads ("fewestIssues"). A significant or
// broken representation is set aside only for a complete, cleaner witness
// in the family (`IssuesStanding.isCleaner(than:)`); unknown and not checked
// are never a witness and never set aside. Kept as its own fact, because
// Issues does not cover it: a copy nothing can read at all (not playable,
// ffprobe failed, no streams) — the catalog's probe, as the Angel's floors.

import Foundation

// MARK: - Input

struct CopyFamilyInput: Sendable, Equatable, Identifiable {
    var id: UUID
    var fullPath: String
    var filename: String
    var sizeBytes: Int64
    var durationSeconds: Double
    var videoCodec: String
    var audioCodec: String
    var container: String
    var resolution: String
    var frameRate: String
    var scanType: String
    var audioChannels: String
    var audioSampleRate: String
    var bitDepth: String
    var streamTypeRaw: String
    var isPlayable: Bool
    /// Segmented content hash ("v1:…"); empty when never computed.
    var contentHash: String
    var derivedFrom: UUID?
    var derivationKind: String?
    var cleanupRecipeID: String?
    var embeddedCreationDate: Date?
    var originMake: String?
    /// "ok" / "damaged" / "" — from Verify Audio.
    var audioVerifyStatus: String
    /// Volume facts for rule 6 (built by the caller from DuplicateKeeperPolicy).
    var isReachable: Bool
    var isRetired: Bool
    var isMasterArchive: Bool
    var isArchiveCopy: Bool
    /// Higher = more reliable drive (DuplicateKeeperPolicy.precedenceScore).
    var volumeScore: Int
    /// DuplicateKeeperPolicy.humanMetadataScore.
    var humanScore: Int
    /// The file's issues, as ArchiveReadiness's ONE standing reads them
    /// (DECISIONS 2026-11-30) — the caller projects it; `.unknown` = not
    /// asked, which (like not checked) never counts against a copy.
    var issues: ArchiveReadiness.IssuesStanding = .unknown

    init(id: UUID = UUID(), fullPath: String, filename: String? = nil, sizeBytes: Int64 = 0,
         durationSeconds: Double = 0, videoCodec: String = "", audioCodec: String = "",
         container: String = "", resolution: String = "", frameRate: String = "",
         scanType: String = "", audioChannels: String = "", audioSampleRate: String = "",
         bitDepth: String = "", streamType: StreamType = .videoAndAudio, isPlayable: Bool = true,
         contentHash: String = "", derivedFrom: UUID? = nil, derivationKind: String? = nil,
         cleanupRecipeID: String? = nil, embeddedCreationDate: Date? = nil, originMake: String? = nil,
         audioVerifyStatus: String = "", isReachable: Bool = true, isRetired: Bool = false,
         isMasterArchive: Bool = false, isArchiveCopy: Bool = false,
         volumeScore: Int = 0, humanScore: Int = 0, issues: ArchiveReadiness.IssuesStanding = .unknown) {
        self.id = id
        self.fullPath = fullPath
        self.filename = filename ?? (fullPath as NSString).lastPathComponent
        self.sizeBytes = sizeBytes
        self.durationSeconds = durationSeconds
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.container = container
        self.resolution = resolution
        self.frameRate = frameRate
        self.scanType = scanType
        self.audioChannels = audioChannels
        self.audioSampleRate = audioSampleRate
        self.bitDepth = bitDepth
        self.streamTypeRaw = streamType.rawValue
        self.isPlayable = isPlayable
        self.contentHash = contentHash
        self.derivedFrom = derivedFrom
        self.derivationKind = derivationKind
        self.cleanupRecipeID = cleanupRecipeID
        self.embeddedCreationDate = embeddedCreationDate
        self.originMake = originMake
        self.audioVerifyStatus = audioVerifyStatus
        self.isReachable = isReachable
        self.isRetired = isRetired
        self.isMasterArchive = isMasterArchive
        self.isArchiveCopy = isArchiveCopy
        self.volumeScore = volumeScore
        self.humanScore = humanScore
        self.issues = issues
    }

    var streamType: StreamType { StreamType(rawValue: streamTypeRaw) ?? .ffprobeFailed }
}

// MARK: - Output

enum CopyRole: String, Sendable, Equatable, CaseIterable {
    case originalSource        = "Original source master"
    case presumedOriginal      = "Presumed original (unconfirmed)"
    /// A repair derivative of the original (Balance/Rebuild Audio, external
    /// repair, Clean Up): the PLAYABLE master — corrected audio/picture —
    /// while the original stays the untouched source. Both belong in the
    /// archive (2026-08-19, the Clip 01_balanced.mov case).
    case repairedCopy          = "Repaired copy"
    case preservationCompanion = "Preservation companion"
    case editingDerivative     = "Editing derivative"
    case accessCopy            = "Access copy"
    case unconfirmedVariant    = "Unconfirmed or partial variant"

    /// Display order: original first, then companions, then derivatives.
    var rank: Int {
        switch self {
        case .originalSource: return 0
        case .presumedOriginal: return 1
        case .repairedCopy: return 2
        case .preservationCompanion: return 3
        case .editingDerivative: return 4
        case .accessCopy: return 5
        case .unconfirmedVariant: return 6
        }
    }
    var isOriginal: Bool { self == .originalSource || self == .presumedOriginal }
}

/// One physical copy inside a representation.
struct CopyInstance: Sendable, Equatable, Identifiable {
    var id: UUID
    var fullPath: String
    var filename: String
    var sizeBytes: Int64
    var isReachable: Bool
    var isRetired: Bool
    var isMasterArchive: Bool
    var isArchiveCopy: Bool
    /// Instances sharing a non-empty contentHash get the same cluster;
    /// nil = no hash yet (candidate only).
    var byteCluster: String?
}

/// A distinct encoding of the recording.
struct CopyRepresentation: Sendable, Equatable, Identifiable {
    var id: String { signature }
    /// Human signature, e.g. "DV 720×480 29.97 interlaced · PCM 2ch 48 kHz · mov".
    var signature: String
    var role: CopyRole
    var instances: [CopyInstance]
    /// The instance to use if this representation is promoted (rule 6).
    var recommendedInstanceID: UUID?
    /// Why it got this role, in human words.
    var reason: String
    /// Representative facts for the table.
    var videoCodec: String
    var audioCodec: String
    var container: String
    var resolution: String
    var frameRate: String
    var durationSeconds: Double
    var sizeBytes: Int64
    /// True when EVERY instance shares one byte cluster (all proven-candidate identical).
    var instancesByteIdentical: Bool {
        let clusters = Set(instances.compactMap(\.byteCluster))
        return clusters.count == 1 && instances.allSatisfy { $0.byteCluster != nil }
    }
}

enum CopyFamilyAction: String, Sendable, Equatable, CaseIterable {
    case promoteRecommendedOriginal     = "Promote Recommended Original"
    case promoteOriginalAndRepaired     = "Promote Original + Repaired Copy"
    case chooseAnotherEquivalent        = "Choose Another Equivalent Copy…"
    case createAndPromoteCompanion      = "Create + Promote Lossless Companion"
    case promoteOriginalAndCompanion    = "Promote Original + Companion"
    case createAccessCopy               = "Create Access Copy"
    /// Diagnose the recommended copy's audio track (the retired Helper
    /// offered Balance Audio inline; since S4 the Archive Angel's prepare
    /// step verifies and balances). The catalog verb is Verify… since
    /// 2026-10-08 (Check Media… from 2026-10-07; it writes the same
    /// audioVerifyStatus this reads); the case name is kept so the
    /// vocabulary tests stay pinned. The raw value is display text, never
    /// persisted (the enum is not Codable), so it follows the verb.
    case verifyAudioFirst               = "Verify"
    /// Overlay action, never produced by the assessor itself: the retired
    /// Helper panel's HelperAudioActions.compose added it once a diagnosis
    /// said the track was fixable (2026-08-26). Nothing adds it since S4;
    /// kept so the action vocabulary (and its raw values) does not change.
    case balanceAudio                   = "Balance Audio"
}

struct CopyFamilyAssessment: Sendable, Equatable {
    var representations: [CopyRepresentation] = []
    var recommendedRepresentationID: String?
    var recommendedInstanceID: UUID?
    /// "12 locations → 4 distinct representations"
    var headline: String = ""
    /// The paragraph verdict.
    var summary: String = ""
    var actions: [CopyFamilyAction] = []
    var cautions: [String] = []
    var locationCount: Int = 0

    var recommendedRepresentation: CopyRepresentation? {
        representations.first { $0.id == recommendedRepresentationID }
    }
}

// MARK: - Assessor

enum CopyFamilyAssessor {

    /// Duration tolerance for "same complete recording": max(1 s, 1 %).
    static func durationsMatch(_ a: Double, _ b: Double) -> Bool {
        guard a > 0, b > 0 else { return true }     // unknown → cannot refute
        let tol = max(1.0, 0.01 * max(a, b))
        return abs(a - b) <= tol
    }

    /// Rule 3: a copy nothing can read — not playable, ffprobe failed, or no streams.
    static func isUnreadable(_ r: CopyFamilyInput) -> Bool {
        !r.isPlayable || r.streamType == .ffprobeFailed || r.streamType == .noStreams
    }

    /// Rule 1: the copy's duration is outside tolerance of the family's reference.
    static func isDurationOff(_ r: CopyFamilyInput, reference: Double) -> Bool {
        !durationsMatch(r.durationSeconds, reference)
    }

    /// Every copy has a content hash and all the hashes are the same. The
    /// ONE answer to "proven byte-identical" for both the instance election
    /// and the original's unproven-equivalence caution.
    static func provenByteIdentical(_ members: [CopyFamilyInput]) -> Bool {
        let hashes = Set(members.compactMap { $0.contentHash.isEmpty ? nil : $0.contentHash })
        return hashes.count == 1 && members.allSatisfy { !$0.contentHash.isEmpty }
    }

    // MARK: Codec classes (rule 2 evidence when lineage is absent)

    /// Native acquisition encodings — what a camera or deck wrote.
    static let nativeVideoCodecs: Set<String> = [
        "dvvideo", "dv", "dvcpro", "dvcprohd", "hdv", "mpeg2video", "mjpeg", "mjpega", "mpeg1video",
    ]
    static let preservationVideoCodecs: Set<String> = ["ffv1", "huffyuv", "utvideo", "v210", "rawvideo"]
    static let losslessAudioCodecs: Set<String> = ["pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be", "pcm_s32le",
                                                   "pcm_f32le", "flac", "alac", "pcm_u8", "pcm_mulaw"]
    static let editingVideoCodecs: Set<String> = ["prores", "prores_ks", "dnxhd", "dnxhr", "cineform", "apch", "apcn", "apcs", "apco"]
    static let accessVideoCodecs: Set<String> = ["hevc", "h265", "h264", "avc1", "vp9", "av1", "mpeg4", "wmv3", "vc1"]

    enum CodecClass: Sendable, Equatable { case native, preservation, editing, access, unknown }

    /// derivationKind values that mean "a REPAIR of the source" — the
    /// output is the same recording with a defect corrected, not a
    /// quality-reduced derivative. Balance/Rebuild write these; Clean Up
    /// stamps cleanupRecipeID instead (see isRepairDerivative).
    static let repairDerivationKinds: Set<String> = ["balanceAudio", "rebuildAudio", "externalRepair"]

    /// ONE predicate for "this member is a repair made from another copy",
    /// used by BOTH the repairedCopy classifier and the anchor election.
    /// The two used to disagree: a Clean Up output (no derivationKind,
    /// cleanupRecipeID stamped) classified as a Repaired copy but did not
    /// anchor its source, so the prepared original could still lose the
    /// election to an unproven better-drive twin (codex QA, 2026-08-20).
    static func isRepairDerivative(_ m: CopyFamilyInput) -> Bool {
        if let dk = m.derivationKind { return repairDerivationKinds.contains(dk) }
        return m.cleanupRecipeID != nil && m.derivedFrom != nil
    }

    static func codecClass(videoCodec: String, audioCodec: String, container: String, originMake: String?) -> CodecClass {
        let v = videoCodec.lowercased()
        let a = audioCodec.lowercased()
        let c = container.lowercased()
        if nativeVideoCodecs.contains(v) || v.hasPrefix("dv") { return .native }
        if preservationVideoCodecs.contains(v) { return .preservation }
        if editingVideoCodecs.contains(v) || v.hasPrefix("prores") || v.hasPrefix("dnx") { return .editing }
        if accessVideoCodecs.contains(v) || v.hasPrefix("h26") || v.hasPrefix("hevc") {
            // Camera-native AVC/HEVC: AVCHD (.mts/.m2ts) or a device stamp (iPhone, GoPro…)
            // with PCM/AC-3 — treat as native acquisition.
            if c == "mts" || c == "m2ts" || c == "m2t" { return .native }
            if let make = originMake, !make.isEmpty { return .native }
            if a.hasPrefix("pcm") || a == "ac3" { return .native }
            return .access
        }
        return .unknown
    }

    // MARK: Entry point

    /// The rule steps in order; each phase is a function below. The code
    /// order IS the spec (lexicographic), including the order cautions are
    /// appended in.
    static func assess(_ inputs: [CopyFamilyInput]) -> CopyFamilyAssessment {
        var out = CopyFamilyAssessment()
        out.locationCount = inputs.count
        guard !inputs.isEmpty else {
            out.headline = "No copies"
            out.summary = "Nothing to assess."
            return out
        }

        // Rule 1 — same complete recording: the family's reference duration is
        // the modal (most common) duration among playable members.
        let referenceDuration = modalDuration(inputs)

        // Repair anchors: the instances the user's repairs were MADE FROM.
        // 2026-08-19 incident: Rick balanced LaCie's Clip 01.dv, but rule 6
        // promoted the Projects twin (better drive, unproven audio) — the
        // copy he had prepared lost to the copy he had never even played.
        // The anchor is the prepared copy; it wins the instance election.
        let repairAnchors: Set<UUID> = Set(inputs.compactMap { m -> UUID? in
            Self.isRepairDerivative(m) ? m.derivedFrom : nil
        })

        let byID = Dictionary(inputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let generationOf: (CopyFamilyInput) -> Int = { generation(of: $0, in: byID) }
        var drafts = makeDrafts(inputs, referenceDuration: referenceDuration, anchors: repairAnchors)
        setAsideOnIssues(&drafts)

        // Rule 2/3 — choose the original representation.
        let election = electOriginal(drafts)
        out.cautions += election.cautions

        for d in drafts where d.hasExternalLineage {
            out.cautions.append("\(d.sig): derived from a file no longer in the catalog — its source cannot be checked.")
        }

        // Build representations with roles.
        var reps: [CopyRepresentation] = []
        for (i, d) in drafts.enumerated() {
            let assigned = assignRole(d, index: i, election: election, drafts: drafts,
                                      referenceDuration: referenceDuration)
            if let caution = assigned.caution { out.cautions.append(caution) }
            reps.append(makeRepresentation(d.sig, members: d.members, role: assigned.role, reason: assigned.reason,
                                           anchors: repairAnchors, generation: generationOf))
        }
        reps.sort { a, b in
            if a.role.rank != b.role.rank { return a.role.rank < b.role.rank }
            return a.signature < b.signature
        }
        out.representations = reps

        // Recommendation + headline.
        if let oi = election.index {
            let sig = drafts[oi].sig
            out.recommendedRepresentationID = sig
            out.recommendedInstanceID = reps.first { $0.id == sig }?.recommendedInstanceID
        }
        out.headline = "\(inputs.count) location\(inputs.count == 1 ? "" : "s") → \(reps.count) distinct representation\(reps.count == 1 ? "" : "s")"

        var audioNeedsWork = false
        if let oi = election.index {
            let original = originalCautions(drafts[oi].members, reps: reps, issues: drafts[oi].issues)
            out.cautions += original.cautions
            audioNeedsWork = original.audioNeedsWork
        }

        out.actions = actions(recommended: out.recommendedRepresentation, reps: reps, audioNeedsWork: audioNeedsWork)

        // Summary paragraph.
        out.summary = composeSummary(reps: reps, recommended: out.recommendedRepresentation, locations: inputs.count)
        return out
    }

    // MARK: Helpers

    static func modalDuration(_ inputs: [CopyFamilyInput]) -> Double {
        var buckets: [Int: (count: Int, sum: Double)] = [:]
        for r in inputs where r.isPlayable && r.durationSeconds > 0 {
            let key = Int((r.durationSeconds / 0.5).rounded())
            var b = buckets[key] ?? (0, 0)
            b.count += 1; b.sum += r.durationSeconds
            buckets[key] = b
        }
        guard let best = buckets.max(by: { $0.value.count != $1.value.count ? $0.value.count < $1.value.count : $0.key > $1.key }) else {
            return inputs.map(\.durationSeconds).max() ?? 0
        }
        return best.value.sum / Double(best.value.count)
    }

    static func signature(_ r: CopyFamilyInput) -> String {
        let v = r.videoCodec.isEmpty ? "no video" : r.videoCodec.uppercased()
        let geo = [r.resolution, r.frameRate.isEmpty ? "" : "\(r.frameRate) fps", scanWord(r.scanType)]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let a: String = {
            if r.audioCodec.isEmpty { return "no audio" }
            var parts = [r.audioCodec.uppercased()]
            if !r.audioChannels.isEmpty { parts.append("\(r.audioChannels)ch") }
            if !r.audioSampleRate.isEmpty { parts.append("\(r.audioSampleRate) Hz") }
            return parts.joined(separator: " ")
        }()
        let c = r.container.isEmpty ? "" : " · \(r.container.lowercased())"
        return "\(v)\(geo.isEmpty ? "" : " \(geo)") · \(a)\(c)"
    }

    static func scanWord(_ s: String) -> String {
        let l = s.lowercased()
        if l.isEmpty || l == "progressive" || l == "unknown" { return "" }
        return "interlaced"
    }

    static func makeRepresentation(_ sig: String, members: [CopyFamilyInput], role: CopyRole,
                                   reason: String, anchors: Set<UUID> = [],
                                   generation: (CopyFamilyInput) -> Int = { _ in 0 }) -> CopyRepresentation {
        // Byte clusters by contentHash; rule 6 picks the instance.
        let instances = members.map { m in
            CopyInstance(id: m.id, fullPath: m.fullPath, filename: m.filename, sizeBytes: m.sizeBytes,
                         isReachable: m.isReachable, isRetired: m.isRetired,
                         isMasterArchive: m.isMasterArchive, isArchiveCopy: m.isArchiveCopy,
                         byteCluster: m.contentHash.isEmpty ? nil : m.contentHash)
        }
        let rep = members[0]
        return CopyRepresentation(
            signature: sig, role: role, instances: instances,
            recommendedInstanceID: recommendedInstance(members, anchors: anchors, generation: generation)?.id,
            reason: reason,
            videoCodec: rep.videoCodec, audioCodec: rep.audioCodec, container: rep.container,
            resolution: rep.resolution, frameRate: rep.frameRate,
            durationSeconds: members.map(\.durationSeconds).max() ?? 0,
            sizeBytes: members.map(\.sizeBytes).max() ?? 0)
    }

    /// Rule 6 — among instances of ONE representation: online › not
    /// retired › not already an archive copy › the REPAIR ANCHOR (the copy
    /// the user's repairs were made from) › fewest and mildest issues (the
    /// one standing, in the Angel's copy order) › the earlier generation
    /// (Show Copies only; the Angel's seam passes none) › verified audio › then, ONLY
    /// when every instance is proven byte-identical, drive reliability
    /// before human metadata — otherwise the copies may differ in content
    /// (left-channel-only twin, 2026-08-19), so EVIDENCE outranks the
    /// drive: human metadata › audio state › volume.
    static func recommendedInstance(_ members: [CopyFamilyInput], anchors: Set<UUID> = [],
                                    generation: (CopyFamilyInput) -> Int = { _ in 0 }) -> CopyFamilyInput? {
        let provenIdentical = provenByteIdentical(members)
        return members.max { a, b in
            if a.isReachable != b.isReachable { return !a.isReachable }
            if a.isRetired != b.isRetired { return a.isRetired }
            if a.isArchiveCopy != b.isArchiveCopy { return a.isArchiveCopy }
            let aAnchor = anchors.contains(a.id), bAnchor = anchors.contains(b.id)
            if aAnchor != bAnchor { return !aAnchor }
            // Issues (the one standing), in the Angel's copy order
            // (fewestIssues: none, minor, not checked, significant, broken).
            // A total order on one key, so the answer never depends on the
            // order the copies arrive in (Codex #418 F4).
            if a.issues.sortKey != b.issues.sortKey { return a.issues.sortKey > b.issues.sortKey }
            // An earlier generation over a copy made from it (rule 2, per
            // record — Codex #421 F2: two generations can share an encoding).
            let ga = generation(a), gb = generation(b)
            if ga != gb { return ga > gb }
            // Only a stored "ok" counts ("unverified" — withdrawn, #518 — and
            // anything unreadable are never verified; StoredAudioStatus).
            let aAudio = StoredAudioStatus(a.audioVerifyStatus).isVerifiedOK
            let bAudio = StoredAudioStatus(b.audioVerifyStatus).isVerifiedOK
            if aAudio != bAudio { return !aAudio }
            if provenIdentical {
                if a.volumeScore != b.volumeScore { return a.volumeScore < b.volumeScore }
                if a.humanScore != b.humanScore { return a.humanScore < b.humanScore }
            } else {
                if a.humanScore != b.humanScore { return a.humanScore < b.humanScore }
                if a.volumeScore != b.volumeScore { return a.volumeScore < b.volumeScore }
            }
            return a.fullPath > b.fullPath
        }
    }

    static func composeSummary(reps: [CopyRepresentation], recommended: CopyRepresentation?, locations: Int) -> String {
        guard let rec = recommended else {
            return "No copy in this family can be confirmed as a complete, playable recording — nothing is recommended for promotion."
        }
        var s = "Recommended original: \(rec.signature)."
        if rec.instances.count > 1 {
            s += rec.instancesByteIdentical
                ? " \(rec.instances.count) byte-identical locations found (same content signature)."
                : " \(rec.instances.count) locations found; not all have a content signature yet, so equivalence is by metadata until Pair Compare proves it."
        }
        let companions = reps.filter { $0.role == .preservationCompanion }.count
        let editing = reps.filter { $0.role == .editingDerivative }.count
        let access = reps.filter { $0.role == .accessCopy }.count
        let unconfirmed = reps.filter { $0.role == .unconfirmedVariant }.count
        var tail: [String] = []
        if companions > 0 { tail.append("\(companions) preservation companion\(companions == 1 ? "" : "s")") }
        if editing > 0 { tail.append("\(editing) editing derivative\(editing == 1 ? "" : "s")") }
        if access > 0 { tail.append("\(access) access cop\(access == 1 ? "y" : "ies")") }
        if unconfirmed > 0 { tail.append("\(unconfirmed) unconfirmed variant\(unconfirmed == 1 ? "" : "s")") }
        if !tail.isEmpty { s += " Also present: " + tail.joined(separator: ", ") + "." }
        if rec.role == .presumedOriginal {
            s += " The original generation is presumed, not proven."
        } else {
            s += " Derivatives contain no information beyond the original; re-encoding cannot recover what the original recording lost."
        }
        return s
    }
}

// MARK: - Assessment phases (called by `assess`, in rule order)

extension CopyFamilyAssessor {

    /// One candidate representation: the copies that share an encoding
    /// signature (plus the damaged / duration-off split).
    fileprivate struct Draft {
        var sig: String
        var members: [CopyFamilyInput]
        var cls: CodecClass
        /// Nothing can read any of its copies (the catalog's probe).
        var unreadable: Bool
        var durationOff: Bool
        /// The issues of the instance it would offer (recommendedInstance).
        var issues: ArchiveReadiness.IssuesStanding
        /// Set aside on issues: the signature of a complete, cleaner
        /// representation of the same recording (nil = not set aside).
        var cleanerSig: String? = nil
        /// Its earliest member's generation: copies between it and a copy
        /// derived from nothing in the family (0 = such a copy).
        var generation: Int = 0
        var derivedFromSig: String?       // provenance INSIDE the family
        /// Every member says it was derived from something, and at least
        /// one names a record that is NOT in this family (purged from the
        /// catalog, or outside the walked family). Such a copy is not a
        /// provable lineage root: its parent existed once and is gone.
        /// A group that also holds a member with no derivedFrom at all
        /// is not flagged — that member is itself an unlineaged copy.
        var hasExternalLineage: Bool
    }

    /// The outcome of rules 2/3: which draft is the original, and why.
    fileprivate struct Election {
        var index: Int?
        var role: CopyRole = .originalSource
        var reason = ""
        var cautions: [String] = []
    }

    // Collapse into representations by encoding signature. Unreadable or
    // duration-off INSTANCES are split out of their encoding's group
    // (rules 1/3 are per copy, not per encoding) so a truncated DV does
    // not hide among the complete DVs.
    fileprivate static func groupSignature(_ r: CopyFamilyInput, referenceDuration: Double) -> String {
        var sig = signature(r)
        if isUnreadable(r) {
            sig += " — unreadable"
        } else if isDurationOff(r, reference: referenceDuration) {
            sig += " — duration differs"
        }
        return sig
    }

    fileprivate static func makeDrafts(_ inputs: [CopyFamilyInput], referenceDuration: Double,
                                       anchors: Set<UUID>) -> [Draft] {
        var groups: [String: [CopyFamilyInput]] = [:]
        var order: [String] = []
        for r in inputs {
            let sig = groupSignature(r, referenceDuration: referenceDuration)
            if groups[sig] == nil { order.append(sig) }
            groups[sig, default: []].append(r)
        }

        // Lineage: a representation whose members are derived FROM a member
        // of another representation is a derivative of it.
        let byID = Dictionary(inputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let idToSig: [UUID: String] = Dictionary(uniqueKeysWithValues: inputs.map {
            ($0.id, groupSignature($0, referenceDuration: referenceDuration))
        })

        return order.map { sig in
            let members = groups[sig]!
            let rep = members[0]
            let cls = codecClass(videoCodec: rep.videoCodec, audioCodec: rep.audioCodec,
                                 container: rep.container, originMake: rep.originMake)
            let unreadable = members.allSatisfy(isUnreadable)
            let durationOff = members.allSatisfy { isDurationOff($0, reference: referenceDuration) }
            let lineage = lineage(of: members, sig: sig, idToSig: idToSig)
            let everyMemberDerived = members.allSatisfy { $0.derivedFrom != nil }
            // The standing of the copy this representation would OFFER
            // (Codex #418 F7) — never a better twin's that is not offered.
            let offered = recommendedInstance(members, anchors: anchors,
                                              generation: { generation(of: $0, in: byID) })?.issues ?? .unknown
            var draft = Draft(sig: sig, members: members, cls: cls, unreadable: unreadable,
                              durationOff: durationOff, issues: offered, derivedFromSig: lineage.derivedSig,
                              hasExternalLineage: lineage.external && everyMemberDerived)
            draft.generation = members.map { generation(of: $0, in: byID) }.min() ?? 0
            return draft
        }
    }

    /// How many copies lie between `m` and a copy derived from nothing in
    /// the family, following each record's own `derivedFrom` (not its
    /// representation's, which several generations can share). Bounded by
    /// the family's size; a loop stops. Pure.
    fileprivate static func generation(of m: CopyFamilyInput, in byID: [UUID: CopyFamilyInput]) -> Int {
        var hops = 0
        var seen: Set<UUID> = [m.id]
        var parent = m.derivedFrom
        while let p = parent, let next = byID[p], seen.insert(p).inserted {
            hops += 1
            parent = next.derivedFrom
        }
        return hops
    }

    /// Rule 3 on issues: a significant or broken representation is set
    /// aside when another readable, complete-length one of the same
    /// recording is a CLEANER WITNESS (complete, strictly milder —
    /// IssuesStanding.isCleaner; the Angel's own test, Codex #415). The
    /// cleanest such witness is named. Unknown is never a witness. Pure.
    fileprivate static func setAsideOnIssues(_ drafts: inout [Draft]) {
        let readable = drafts.indices.filter { !drafts[$0].unreadable && !drafts[$0].durationOff }
        for i in drafts.indices where drafts[i].issues.isFlawed {
            let witnesses = readable.filter { $0 != i && drafts[$0].issues.isCleaner(than: drafts[i].issues) }
            let best = witnesses.min { drafts[$0].issues.sortKey < drafts[$1].issues.sortKey }
            drafts[i].cleanerSig = best.map { drafts[$0].sig }
        }
    }

    /// "<worst sentence> (and N more)" for a flawed standing. Pure.
    static func issueWords(_ s: ArchiveReadiness.IssuesStanding) -> String {
        guard let worst = s.worstLine else { return "" }
        return worst.sentence + (s.lines.count > 1 ? " (and \(s.lines.count - 1) more)" : "")
    }

    /// Where a group's members say they came from: the (last) other
    /// signature inside the family, and whether any parent is outside it.
    private static func lineage(of members: [CopyFamilyInput], sig: String,
                                idToSig: [UUID: String]) -> (derivedSig: String?, external: Bool) {
        var derivedSig: String? = nil
        var external = false
        for m in members {
            if let d = m.derivedFrom {
                if let s = idToSig[d], s != sig { derivedSig = s }
                else if idToSig[d] == nil { external = true }
            }
        }
        return (derivedSig, external)
    }

    // Rule 2/3 — choose the original representation.
    fileprivate static func electOriginal(_ drafts: [Draft]) -> Election {
        var e = Election()
        let healthy = drafts.indices.filter {
            !drafts[$0].unreadable && !drafts[$0].durationOff && drafts[$0].cleanerSig == nil
        }
        let rooted = healthy.filter { standsAsRoot(drafts[$0], in: drafts) }
        var lineageRoots = rooted
        // Setting a flawed original aside must never leave the recording
        // without a recommendation (Codex #419 F3: generations that share an
        // encoding collapse into one representation, so their links can form
        // a loop that no longer reaches the set-aside original). Then the
        // healthy representations of the EARLIEST generation are the
        // candidates (Codex #420 F2: never a descendant over its clean
        // parent), ranked as presumed originals.
        if lineageRoots.isEmpty, drafts.contains(where: { $0.cleanerSig != nil }) {
            let earliest = healthy.map { drafts[$0].generation }.min()
            lineageRoots = healthy.filter { drafts[$0].generation == earliest }
        }
        // A native copy derived from a record that is no longer in the
        // catalog is NOT "not derived from any other copy" — it cannot be
        // proven original (stage-0 triage R3, 2026-09-29), so it drops to
        // the presumed-original election below.
        let natives = rooted.filter { drafts[$0].cls == .native && !drafts[$0].hasExternalLineage }
        if let n = natives.first {
            e.index = n
            e.reason = "Native acquisition encoding (\(drafts[n].members[0].videoCodec.uppercased()) + \(drafts[n].members[0].audioCodec.uppercased())) and not derived from any other copy."
            if natives.count > 1 {
                e.cautions.append("More than one native encoding is present (\(natives.map { drafts[$0].sig }.joined(separator: "; "))). The first is recommended; compare them before promoting.")
            }
        } else if !lineageRoots.isEmpty {
            let ranked = rankPresumedRoots(lineageRoots, drafts)
            e.index = ranked.first
            e.role = .presumedOriginal
            if let r = ranked.first, drafts[r].hasExternalLineage {
                e.reason = "Derived from a file no longer in the catalog, so it cannot be proven to be the original; it is the copy with the best remaining evidence. Confirm before treating it as the master."
            } else {
                e.reason = "No native acquisition encoding in this family; this is the lineage root with the best evidence (others derive from it, lossless, or earliest stamp). Confirm before treating it as the master."
            }
            e.cautions.append("The original generation cannot be confirmed from metadata alone — the recommended copy is presumed, not proven.")
        }
        return e
    }

    /// A lineage root: derived from nothing in the family — or a copy made
    /// (through copies nothing can read or that are cut short) from a
    /// representation set aside on issues, which it stands in for: the
    /// cleaner witness of the recording (Codex #418 F6: three generations).
    /// Without a set-aside ancestor the answer is exactly as before. Pure.
    fileprivate static func standsAsRoot(_ d: Draft, in drafts: [Draft]) -> Bool {
        var parent = d.derivedFromSig
        var seen: Set<String> = [d.sig]
        while let sig = parent, seen.insert(sig).inserted {
            guard let p = drafts.first(where: { $0.sig == sig }) else { return false }
            if p.cleanerSig != nil { return true }
            guard p.unreadable || p.durationOff else { return false }
            parent = p.derivedFromSig
        }
        return parent == nil && d.derivedFromSig == nil
    }

    // No native codec: prefer a lineage root that others derive from,
    // then lossless, then oldest embedded stamp. Never by size.
    private static func rankPresumedRoots(_ lineageRoots: [Int], _ drafts: [Draft]) -> [Int] {
        let derivedTargets = Set(drafts.compactMap(\.derivedFromSig))
        return lineageRoots.sorted { a, b in
            let da = derivedTargets.contains(drafts[a].sig), db = derivedTargets.contains(drafts[b].sig)
            if da != db { return da }
            let la = drafts[a].cls == .preservation, lb = drafts[b].cls == .preservation
            if la != lb { return la }
            let ta = drafts[a].members.compactMap(\.embeddedCreationDate).min() ?? .distantFuture
            let tb = drafts[b].members.compactMap(\.embeddedCreationDate).min() ?? .distantFuture
            if ta != tb { return ta < tb }
            return drafts[a].sig < drafts[b].sig
        }
    }

    /// The role of draft `i`, with its reason and (rarely) a caution to add.
    fileprivate static func assignRole(_ d: Draft, index i: Int, election: Election, drafts: [Draft],
                                       referenceDuration: Double) -> (role: CopyRole, reason: String, caution: String?) {
        if i == election.index {
            return (election.role, election.reason, nil)
        } else if let cleaner = d.cleanerSig {
            return (.unconfirmedVariant,
                    "Flawed: \(issueWords(d.issues)) — a cleaner copy of this recording exists (\(cleaner)).", nil)
        } else if d.unreadable {
            return (.unconfirmedVariant, "Not playable or no readable streams — cannot be verified as the same recording.", nil)
        } else if d.durationOff {
            return (.unconfirmedVariant,
                    String(format: "Duration %.1f s differs from the family's %.1f s — truncated, extended, or a different cut.",
                           d.members[0].durationSeconds, referenceDuration),
                    nil)
        } else if let oi = election.index,
                  d.members.contains(where: Self.isRepairDerivative),
                  d.derivedFromSig == drafts[oi].sig || d.derivedFromSig == nil {
            // Repair derivative of the original (or of a member whose
            // signature matched the original's) — the corrected master.
            return (.repairedCopy, "Repair of the original (corrected audio/picture) — the playable master. Promote it WITH the original; Confirm Repair retires the original from everyday views.", nil)
        } else {
            return roleByCodecClass(d, election: election, drafts: drafts)
        }
    }

    private static func roleByCodecClass(_ d: Draft, election: Election,
                                         drafts: [Draft]) -> (role: CopyRole, reason: String, caution: String?) {
        switch d.cls {
        case .preservation:
            if d.derivedFromSig != nil, let oi = election.index, d.derivedFromSig == drafts[oi].sig {
                return (.preservationCompanion, "Lossless encoding generated directly from the original — a valid preservation companion.", nil)
            } else {
                return (.unconfirmedVariant,
                        "Lossless encoding but its provenance is missing — it may have been generated from a lossy copy, so it cannot be assumed equivalent to the original.",
                        "\(d.sig): lossless but provenance unknown — not promoted automatically.")
            }
        case .editing:
            return (.editingDerivative, "Mezzanine/editing codec; contains no information beyond the original.", nil)
        case .access:
            return (.accessCopy, "Compact lossy encoding for viewing; never a source master.", nil)
        case .native:
            return (.unconfirmedVariant, "Native encoding that is not the recommended original (see cautions).", nil)
        case .unknown:
            return (d.derivedFromSig != nil ? .accessCopy : .unconfirmedVariant,
                    d.derivedFromSig != nil ? "Derived from another copy in this family." : "Encoding could not be classified.",
                    nil)
        }
    }

    /// Cautions about the elected original's own copies, in order: unproven
    /// equivalence, then audio. `audioNeedsWork` puts Verify Audio first.
    fileprivate static func originalCautions(_ m: [CopyFamilyInput], reps: [CopyRepresentation],
                                             issues: ArchiveReadiness.IssuesStanding) -> (cautions: [String], audioNeedsWork: Bool) {
        var cautions: [String] = []
        // Issues (the one standing): a flawed original with no cleaner
        // witness is still the one to keep — said, never silent.
        if issues.isFlawed {
            let fix = issues.fixes.first.map { ", or \($0) first" } ?? ""
            cautions.append("The recommended original is flawed: \(issueWords(issues)) — no cleaner copy of this recording; "
                            + "archive it as it is\(fix).")
        }
        // Unproven equivalence caution: promoting one of several copies
        // that are NOT all proven byte-identical is a leap of faith —
        // Pair Compare is the proof (and would have caught the
        // left-channel-only twin).
        // For two or more copies, "not proven" is exactly the old inline
        // test (a hash missing, or two hashes differ), written the other way round.
        if m.count > 1, !provenByteIdentical(m) {
            cautions.append("The original's copies are NOT all proven byte-identical (missing or differing content signatures) — they can differ in audio even when the picture matches. Run Compare These Two Files… on the copy you intend to promote before trusting a twin.")
        }

        // Audio caution (rule 1 includes audio). A repair derivative in the
        // family answers it: the audio problem was already handled — the
        // repaired copy is the playable master (2026-08-19: the helper told
        // Rick to fix audio he had ALREADY balanced).
        var audioNeedsWork = false
        let hasAudio = m.contains { $0.streamType == .videoAndAudio || $0.streamType == .audioOnly }
        let verified = m.contains { StoredAudioStatus($0.audioVerifyStatus).isVerifiedOK }
        // "attention" (reference movie / needs rebuilding) is refused exactly as damage.
        let damagedAudio = m.contains { StoredAudioStatus($0.audioVerifyStatus).refusesLikeDamage }
        let repaired = reps.first { $0.role == .repairedCopy }
        if let repaired {
            cautions.append("Audio was already repaired into \(repaired.instances.first?.filename ?? "a repaired copy") — promote it together with the original (the original keeps its history; the repaired copy is the one to watch).")
        } else if damagedAudio {
            audioNeedsWork = true
            cautions.append("Verify reported a problem with the sound on the recommended original — repair it (Repair…) or choose another equivalent copy before promoting.")
        } else if hasAudio && !verified {
            audioNeedsWork = true
            cautions.append("Audio on the recommended original has not been verified — run Verify before promoting (bad or missing audio is the one thing that ruins a keeper).")
        }
        return (cautions, audioNeedsWork)
    }

    // Actions.
    fileprivate static func actions(recommended: CopyRepresentation?, reps: [CopyRepresentation],
                                    audioNeedsWork: Bool) -> [CopyFamilyAction] {
        var actions: [CopyFamilyAction] = []
        if let rec = recommended {
            let hasRepaired = reps.contains { $0.role == .repairedCopy }
            if hasRepaired {
                actions.append(.promoteOriginalAndRepaired)
            } else {
                actions.append(.promoteRecommendedOriginal)
            }
            if rec.instances.count > 1 { actions.append(.chooseAnotherEquivalent) }
            if audioNeedsWork {
                actions.insert(.verifyAudioFirst, at: 0)
            }
            let hasCompanion = reps.contains { $0.role == .preservationCompanion }
            if hasCompanion { actions.append(.promoteOriginalAndCompanion) }
            else if rec.role != .presumedOriginal { actions.append(.createAndPromoteCompanion) }
            if !reps.contains(where: { $0.role == .accessCopy }) { actions.append(.createAccessCopy) }
        }
        return actions
    }
}
