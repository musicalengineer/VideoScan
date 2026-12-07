// PersonFinderTypes.swift
// Pure value types used by PersonFinderModel and its UI.
//
// Extracted from PersonFinderModel.swift as step 1 of 6 in a planned
// decomposition. Pure code movement — no logic changes, no visibility
// changes, no conformance changes. See git log on
// refactor/personfinder-split for context.

import Foundation
import Vision
import CoreGraphics
import SwiftUI
import os

/// Same subsystem/category as PersonFinderModel+Identity.swift's logger
/// (file-private there), so identity-metadata events land in one place
/// in videoscan.log.
private let identityLog = Logger(
    subsystem: "Rick-Breen.VideoScan",
    category: "identity"
)

// MARK: - Perf accumulator

struct FramePerfAccumulator {
    var decodeMs: Double = 0
    var faceDetectMs: Double = 0
    var orientMs: Double = 0
    var matchMs: Double = 0
    var frameCount: Int = 0
    var skippedFrames: Int = 0
    var videoOpenMs: Double = 0

    mutating func addFrame(decode: Double, detect: Double, orient: Double, match: Double) {
        decodeMs += decode * 1000
        faceDetectMs += detect * 1000
        orientMs += orient * 1000
        matchMs += match * 1000
        frameCount += 1
    }

    var totalMs: Double { decodeMs + faceDetectMs + orientMs + matchMs }

    func summary(filename: String, wallMs: Double) -> String {
        let idle = wallMs - totalMs
        return String(format: """
            PERF %@ — %d frames in %.1fs wall \
            | decode %.0fms (%.0f%%) \
            | faceDetect %.0fms (%.0f%%) \
            | orient %.0fms (%.0f%%) \
            | match %.0fms (%.0f%%) \
            | idle/await %.0fms (%.0f%%) \
            | skipped %d | open %.0fms
            """,
            filename, frameCount, wallMs / 1000,
            decodeMs, wallMs > 0 ? decodeMs / wallMs * 100 : 0,
            faceDetectMs, wallMs > 0 ? faceDetectMs / wallMs * 100 : 0,
            orientMs, wallMs > 0 ? orientMs / wallMs * 100 : 0,
            matchMs, wallMs > 0 ? matchMs / wallMs * 100 : 0,
            idle, wallMs > 0 ? idle / wallMs * 100 : 0,
            skippedFrames, videoOpenMs)
    }
}

// MARK: - Settings

// MARK: - Recognition Engine Registry
//
// To add a new engine:
//   1. Add a case below.
//   2. Add a matching case in the `switch settings.recognitionEngine` block
//      inside `processOne(idx:)` further down in this file.
//   3. (Optional) Add per-engine memory/concurrency tuning to MemoryPressureMonitor.
//
// Each engine implements the same async contract:
//   (filePath, settings, callbacks) -> pfVideoResult?
// so the dispatcher and the rest of the pipeline (clipping, compilation,
// dashboards) stay engine-agnostic.

enum RecognitionEngine: String, CaseIterable, Identifiable {
    case vision  = "Vision (fast)"
    case arcface = "ArcFace (CoreML)"
    case adaface = "AdaFace (CoreML)"
    case hybrid  = "Hybrid (Vision + AdaFace fallback)"
    var id: String { rawValue }

    /// Deterministic migration for PERSISTED engine tokens (GH #144).
    /// dlib's registry seat was replaced by AdaFace on 2026-07-27, and
    /// hybrid's rawValue changed because the fallback engine is named in
    /// the token. Every decode-from-storage site must go through here
    /// instead of `RecognitionEngine(rawValue:)` so old plists/JSON land
    /// on a supported engine instead of silently vanishing.
    /// Returns nil for unknown/poisoned tokens — callers keep their
    /// existing fallback (`.vision`), exactly as before.
    static func migratePersisted(_ raw: String?) -> RecognitionEngine? {
        guard let raw else { return nil }
        if let current = RecognitionEngine(rawValue: raw) { return current }
        switch raw {
        // dlib was the "accurate second opinion" seat; AdaFace inherits it.
        case "dlib/Python (accurate)":          return .adaface
        // Same engine, renamed persistence token (fallback is now AdaFace).
        case "Hybrid (Vision + dlib fallback)": return .hybrid
        default:                                return nil
        }
    }

    var title: String {
        switch self {
        case .vision:  return "VISION"
        case .arcface: return "ARCFACE"
        case .adaface: return "ADAFACE"
        case .hybrid:  return "HYBRID"
        }
    }

    /// Prose-friendly mixed-case name without the parenthetical descriptor —
    /// "Vision" / "ArcFace" / "AdaFace" / "Hybrid". Used inline in summary
    /// sentences ("using algorithm: ArcFace") where the parenthetical from
    /// rawValue would create double-paren awkwardness or just noise.
    var displayName: String {
        switch self {
        case .vision:  return "Vision"
        case .arcface: return "ArcFace"
        case .adaface: return "AdaFace"
        case .hybrid:  return "Hybrid"
        }
    }

    /// Short label for compact UI / chip overlays.
    var shortLabel: String {
        switch self {
        case .vision:  return "VISION"
        case .arcface: return "ARCFACE"
        case .adaface: return "ADAFACE"
        case .hybrid:  return "HYBRID"
        }
    }

    var subtitle: String {
        switch self {
        case .vision:
            return "Built-in macOS detector for quick whole-library scans."
        case .arcface:
            return "ArcFace face identity model via CoreML — accurate, runs on ANE, fully local."
        case .adaface:
            return "AdaFace identity model via CoreML — quality-adaptive margin, strong on low-quality VHS-era faces, fully local."
        case .hybrid:
            return "VISION first; ADAFACE second look on videos VISION misses."
        }
    }

    var capabilitySummary: String {
        switch self {
        case .vision:  return "Fastest — Apple Neural Engine"
        case .arcface: return "Accurate — ArcFace on ANE (local CoreML)"
        case .adaface: return "Accurate on degraded footage — AdaFace on ANE (local CoreML)"
        case .hybrid:  return "Balanced — multi-engine fallback"
        }
    }

    var requirementsSummary: String {
        switch self {
        case .vision:  return "No extra dependencies"
        case .arcface: return "Requires w600k_r50.mlpackage in models/ directory"
        case .adaface: return "Requires adaface_ir50_webface4m.mlpackage in models/ directory"
        case .hybrid:  return "Uses AdaFace when its model is installed, otherwise VISION-only"
        }
    }

    var symbolName: String {
        switch self {
        case .vision:  return "video"
        case .arcface: return "brain"
        case .adaface: return "brain.head.profile"
        case .hybrid:  return "square.stack.3d.forward.dottedline"
        }
    }
}

struct PersonFinderSettings: Equatable {
    var personName: String = "Donna"
    /// The ACTIVE People-tab profile (2026-09-12, codex review): the durable
    /// identity behind `personName`, so quick-save, rejection sync, edit and
    /// delete never pick the wrong Richard. nil for settings written before
    /// this key existed; callers then fall back to the name only when it is
    /// unique in the gallery. Additive UserDefaults key.
    var activeProfileUUID: UUID? = nil
    var referencePath: String = ""
    var outputDir: String = ""          // empty → Desktop/<name>_clips
    var threshold: Float = 0.52
    var minFaceConfidence: Float = 0.55
    var frameStep: Int = 5
    var pad: Double = 2.0
    var minDuration: Double = 1.0
    var minPresenceSecs: Double = 5.0
    var requirePrimary: Bool = false
    var concurrency: Int = 8
    var skipBundles: Bool = false       // when true, skip .fcpbundle, .imovielibrary, etc.
    var skipCatalogBadFiles: Bool = true // skip audio-only, no-streams, ffprobe-failed from catalog
    var largestFaceOnly: Bool = false   // use only the largest detected face per reference photo
    var previewRate: Int = 5            // show preview every N sampled frames (1 = every frame)

    /// "Match Confidence Floor" — how many matched face observations a whole
    /// video needs (pfVideoResult.totalHits) before the person counts as
    /// FOUND in it. 1 = a single match is enough (the pre-2026-07 any-hit
    /// behavior, kept as the opt-out). Default 7 = the graded POI cycle-03
    /// operating point (balanced accuracy 0.615 vs 0.500 legacy, zero Donna
    /// misses in both grading rounds) — it exists to stop one drive-by
    /// look-alike frame from flagging a whole video. The decision logic is
    /// shared with the eval CLI via EvalPresenceRule; see
    /// PersonFinderModel.matchFloorDecision for the short-clip safeguard.
    var matchConfidenceFloor: Int = 7

    // Reference photo management
    var rejectedReferenceFiles: [String] = []  // filenames removed by user, excluded on reload

    // ArcFace engine
    /// Cosine similarity threshold (higher = stricter). CHOKE POINT for
    /// poisoned values (codex adversarial #42): the didSet clamps EVERY
    /// assignment — plist restore, POI profile apply, bundle import, eval
    /// CLI, UI — to the legal band. Struct didSet is safe here (the
    /// @Observable-kills-didSet gotcha applies to classes) and doesn't
    /// recurse on self-assignment. It does NOT fire for the default value,
    /// which is valid by construction.
    var arcfaceThreshold: Float = 0.40 {
        didSet { arcfaceThreshold = Self.clampCosineThreshold(arcfaceThreshold) }
    }

    /// EXPERIMENTAL: when true, warp each face to ArcFace's canonical 112x112
    /// via a 5-landmark similarity transform (norm_crop) before embedding,
    /// instead of the plain bounding-box crop. This is how the w600k_r50 model
    /// was trained, so it should improve match quality; falls back to the
    /// bbox crop when Vision can't recover landmarks. Off by default pending
    /// visual validation. See ArcFaceAlignment.
    var arcfaceLandmarkAlignment: Bool = false

    /// EXPERIMENTAL: number of concurrent ArcFace inference slots. 1 (default)
    /// = the long-standing serialized behavior (single global lock) that guards
    /// the MLE5 crash. >1 enables a pool of K individually-locked model
    /// instances for parallel inference (P0-1). Validate with the arcface
    /// stress scripts before raising in production. See ArcFacePredictor.
    var arcfaceInferenceConcurrency: Int = 1

    // AdaFace engine (GH #144 — replaced dlib's seat)
    /// Cosine similarity threshold for AdaFace matches (higher = stricter).
    /// AdaFace same-identity cosines run lower than ArcFace's on hard pairs;
    /// 0.30 is the literature-derived starting point (IR-50-class operating
    /// points sit around 0.25–0.40). Tune on the Donna eval before any
    /// default-engine promotion. See docs/design/adaface-plugin.md §4.
    /// Same didSet choke-point clamp as arcfaceThreshold above.
    var adafaceThreshold: Float = 0.30 {
        didSet { adafaceThreshold = Self.clampCosineThreshold(adafaceThreshold) }
    }

    var recognitionEngine: RecognitionEngine = .vision

    /// Threshold consumed by a given engine — the CoreML engines each use
    /// their own cosine threshold; Vision (and Hybrid's primary pass) uses
    /// the feature-print distance `threshold`. Cache keys and scan logs use
    /// this so rows are keyed by the knob that actually shaped them (#144).
    func thresholdForEngine(_ engine: RecognitionEngine) -> Float {
        switch engine {
        case .arcface:         return arcfaceThreshold
        case .adaface:         return adafaceThreshold
        case .vision, .hybrid: return threshold
        }
    }

    // MARK: - Persistence

    /// Swift 6: `UserDefaults` is not Sendable in this SDK, so a stored
    /// static handle is flagged; `.standard` is Foundation's own cached
    /// singleton, so a computed accessor is the same object with no storage.
    private static var defaults: UserDefaults { .standard }
    private static let prefix = "pf_"

    /// Restore settings from UserDefaults. Missing keys use struct defaults.
    /// The suite is injectable (defaulting to .standard) so persistence tests
    /// can run against a throwaway `UserDefaults(suiteName:)` and never touch
    /// the real prefs plist — same pattern as AnalysisScope.restored(from:).
    static func restored(from defaults: UserDefaults = Self.defaults) -> PersonFinderSettings {
        // Test hosts asked for the REAL suite get pristine defaults instead
        // — a UI-test app process must neither inherit Rick's saved search
        // settings nor depend on them (settings-pollution class; same
        // `defaults === .standard` guard as CaptionOrchestrator). Tests
        // that inject their own throwaway suite are unaffected.
        if TestEnvironment.isTestHost && defaults === UserDefaults.standard {
            return PersonFinderSettings()
        }
        var s = PersonFinderSettings()
        restoreStrings(&s, from: defaults)
        restoreNumericValues(&s, from: defaults)
        restoreBoolValues(&s, from: defaults)
        return s
    }

    /// Legal band for a cosine-similarity threshold restored from a plist.
    /// 0.05 floor: 0.0 (the poisoned-decode value) would match every face;
    /// 0.95 ceiling: nothing real ever matches above it. In-band values
    /// pass through untouched.
    static func clampCosineThreshold(_ v: Float) -> Float {
        min(max(v, 0.05), 0.95)
    }

    private static func restoreStrings(_ s: inout PersonFinderSettings, from defaults: UserDefaults) {
        let d = defaults; let p = prefix
        if let v = d.string(forKey: "\(p)personName") { s.personName = v }
        if let v = d.string(forKey: "\(p)activeProfileUUID") { s.activeProfileUUID = UUID(uuidString: v) }
        if let v = d.string(forKey: "\(p)referencePath") { s.referencePath = v }
        if let v = d.string(forKey: "\(p)outputDir") { s.outputDir = v }
        if let v = d.string(forKey: "\(p)recognitionEngine") {
            // migratePersisted maps legacy dlib/hybrid tokens onto their
            // replacement seats; garbage still degrades to .vision (#144).
            s.recognitionEngine = RecognitionEngine.migratePersisted(v) ?? .vision
        }
        if let rejected = d.stringArray(forKey: "\(p)rejectedReferenceFiles") { s.rejectedReferenceFiles = rejected }
    }

    private static func restoreNumericValues(_ s: inout PersonFinderSettings, from defaults: UserDefaults) {
        let d = defaults; let p = prefix
        if d.object(forKey: "\(p)threshold") != nil { s.threshold = d.float(forKey: "\(p)threshold") }
        if d.object(forKey: "\(p)minFaceConfidence") != nil { s.minFaceConfidence = d.float(forKey: "\(p)minFaceConfidence") }
        if d.object(forKey: "\(p)frameStep") != nil { s.frameStep = d.integer(forKey: "\(p)frameStep") }
        if d.object(forKey: "\(p)pad") != nil { s.pad = d.double(forKey: "\(p)pad") }
        if d.object(forKey: "\(p)minDuration") != nil { s.minDuration = d.double(forKey: "\(p)minDuration") }
        if d.object(forKey: "\(p)minPresenceSecs") != nil { s.minPresenceSecs = d.double(forKey: "\(p)minPresenceSecs") }
        if d.object(forKey: "\(p)concurrency") != nil { s.concurrency = d.integer(forKey: "\(p)concurrency") }
        if d.object(forKey: "\(p)previewRate") != nil { s.previewRate = max(1, d.integer(forKey: "\(p)previewRate")) }
        // Poisoned cosine thresholds (non-numeric decodes to 0.0 → every
        // face matches) are normalized by the properties' own didSet clamp
        // — the single choke point all assignment paths share (plist
        // restore here, POI applyProfile, bundle import, eval CLI, UI).
        if d.object(forKey: "\(p)arcfaceThreshold") != nil {
            s.arcfaceThreshold = d.float(forKey: "\(p)arcfaceThreshold")
        }
        if d.object(forKey: "\(p)adafaceThreshold") != nil {
            s.adafaceThreshold = d.float(forKey: "\(p)adafaceThreshold")
        }
        if d.object(forKey: "\(p)arcfaceInferenceConcurrency") != nil { s.arcfaceInferenceConcurrency = max(1, d.integer(forKey: "\(p)arcfaceInferenceConcurrency")) }
        // Clamp poisoned values (0, negatives, non-numeric → 0) back to the
        // legal minimum: 1 = any-hit. A bad plist must never disable matching.
        if d.object(forKey: "\(p)matchConfidenceFloor") != nil { s.matchConfidenceFloor = max(1, d.integer(forKey: "\(p)matchConfidenceFloor")) }
    }

    private static func restoreBoolValues(_ s: inout PersonFinderSettings, from defaults: UserDefaults) {
        let d = defaults; let p = prefix
        if d.object(forKey: "\(p)requirePrimary") != nil { s.requirePrimary = d.bool(forKey: "\(p)requirePrimary") }
        if d.object(forKey: "\(p)skipBundles") != nil { s.skipBundles = d.bool(forKey: "\(p)skipBundles") }
        if d.object(forKey: "\(p)skipCatalogBadFiles") != nil { s.skipCatalogBadFiles = d.bool(forKey: "\(p)skipCatalogBadFiles") }
        if d.object(forKey: "\(p)largestFaceOnly") != nil { s.largestFaceOnly = d.bool(forKey: "\(p)largestFaceOnly") }
        if d.object(forKey: "\(p)arcfaceLandmarkAlignment") != nil { s.arcfaceLandmarkAlignment = d.bool(forKey: "\(p)arcfaceLandmarkAlignment") }
    }

    /// Extract a POI profile from the current settings.
    func toProfile(coverImageFilename: String? = nil, notes: String = "", aliases: [String] = []) -> POIProfile {
        POIProfile(
            name: personName,
            referencePath: referencePath,
            rejectedFiles: rejectedReferenceFiles,
            engine: recognitionEngine.rawValue,
            visionThreshold: threshold,
            arcfaceThreshold: arcfaceThreshold,
            adafaceThreshold: adafaceThreshold,
            minFaceConfidence: minFaceConfidence,
            largestFaceOnly: largestFaceOnly,
            coverImageFilename: coverImageFilename,
            notes: notes,
            aliases: aliases
        )
    }

    /// Apply a POI profile to these settings.
    mutating func applyProfile(_ profile: POIProfile) {
        personName = profile.name
        activeProfileUUID = profile.uuid
        referencePath = profile.referencePath
        rejectedReferenceFiles = profile.rejectedFiles
        // migratePersisted: profile.json written before #144 may carry the
        // dlib or old-hybrid token — land on the replacement seat, never
        // silently keep the previous engine for a known-legacy token.
        if let eng = RecognitionEngine.migratePersisted(profile.engine) {
            recognitionEngine = eng
        }
        threshold = profile.visionThreshold
        arcfaceThreshold = profile.arcfaceThreshold
        adafaceThreshold = profile.adafaceThreshold
        minFaceConfidence = profile.minFaceConfidence
        largestFaceOnly = profile.largestFaceOnly
    }

    /// Save all settings to UserDefaults. Injectable suite for the same
    /// test-isolation reason as `restored(from:)`.
    func save(to defaults: UserDefaults = Self.defaults) {
        // Mirror of the restored(from:) gate: never WRITE the real prefs
        // plist from a test host (settings-pollution class).
        if TestEnvironment.isTestHost && defaults === UserDefaults.standard {
            return
        }
        let d = defaults
        let p = Self.prefix
        d.set(personName, forKey: "\(p)personName")
        d.set(activeProfileUUID?.uuidString, forKey: "\(p)activeProfileUUID")
        d.set(referencePath, forKey: "\(p)referencePath")
        d.set(outputDir, forKey: "\(p)outputDir")
        d.set(recognitionEngine.rawValue, forKey: "\(p)recognitionEngine")
        d.set(threshold, forKey: "\(p)threshold")
        d.set(minFaceConfidence, forKey: "\(p)minFaceConfidence")
        d.set(frameStep, forKey: "\(p)frameStep")
        d.set(pad, forKey: "\(p)pad")
        d.set(minDuration, forKey: "\(p)minDuration")
        d.set(minPresenceSecs, forKey: "\(p)minPresenceSecs")
        d.set(concurrency, forKey: "\(p)concurrency")
        d.set(requirePrimary, forKey: "\(p)requirePrimary")
        d.set(skipBundles, forKey: "\(p)skipBundles")
        d.set(skipCatalogBadFiles, forKey: "\(p)skipCatalogBadFiles")
        d.set(largestFaceOnly, forKey: "\(p)largestFaceOnly")
        d.set(arcfaceLandmarkAlignment, forKey: "\(p)arcfaceLandmarkAlignment")
        d.set(previewRate, forKey: "\(p)previewRate")
        d.set(arcfaceThreshold, forKey: "\(p)arcfaceThreshold")
        d.set(adafaceThreshold, forKey: "\(p)adafaceThreshold")
        d.set(arcfaceInferenceConcurrency, forKey: "\(p)arcfaceInferenceConcurrency")
        d.set(rejectedReferenceFiles, forKey: "\(p)rejectedReferenceFiles")
        d.set(matchConfidenceFloor, forKey: "\(p)matchConfidenceFloor")
    }
}

// MARK: - Identity metadata (POI priors)
//
// Small fixed palettes for the identity fields on POIProfile. The raw
// String value is what lands in profile.json, so renaming a case is a
// persistence-format change — don't do it casually.
//
// These feed pfIdentityCandidates (IdentityNarrowing.swift) as
// plausibility priors: sex mismatches demote, hair/eye matches boost.
// See that file's header for the scoring doctrine.

/// Binary by explicit design decision (Rick, 2026-07) — family archive
/// priors, not a demographic form. nil ⇒ not set / no filtering.
enum PersonSex: String, Codable, CaseIterable, Sendable {
    case female, male

    var label: String {
        switch self {
        case .female: return "Female"
        case .male:   return "Male"
        }
    }
}

/// Coarse hair-color palette. Scoring only ever BOOSTS on a match —
/// hair changes across decades (gold in 1979, gray in 2010) and old
/// B&W/faded footage lies about color, so a mismatch never penalizes.
enum HairColor: String, Codable, CaseIterable, Sendable {
    case blonde, brown, black, red, gray, white, bald

    var label: String {
        switch self {
        case .blonde: return "Blonde"
        case .brown:  return "Brown"
        case .black:  return "Black"
        case .red:    return "Red"
        case .gray:   return "Gray"
        case .white:  return "White"
        case .bald:   return "Bald"
        }
    }
}

/// Eye-color palette. Same boost-only rule as HairColor.
enum EyeColor: String, Codable, CaseIterable, Sendable {
    case blue, brown, green, hazel, gray

    var label: String {
        switch self {
        case .blue:  return "Blue"
        case .brown: return "Brown"
        case .green: return "Green"
        case .hazel: return "Hazel"
        case .gray:  return "Gray"
        }
    }
}

// MARK: - POI Profile (Person of Interest)

struct POIProfile: Codable, Identifiable, Equatable {
    /// The durable identity, as a String because every `ForEach`, drag id,
    /// dictionary and badge cache keyed on `id` when it was the lowercased
    /// name (before 2026-09-12). Equal to the storage folder name.
    var id: String { POIStorage.folderName(for: uuid) }
    /// The SHORT canonical name — what links to the family tree together
    /// with the family-name fields, and what every matcher resolves
    /// against. Not necessarily what the card shows: see `displayName`.
    var name: String
    var referencePath: String
    var rejectedFiles: [String] = []
    var engine: String = RecognitionEngine.vision.rawValue
    var visionThreshold: Float = 0.52
    var arcfaceThreshold: Float = 0.40
    var adafaceThreshold: Float = 0.30
    var minFaceConfidence: Float = 0.55
    var largestFaceOnly: Bool = false
    /// Filename of the best reference photo — used as the avatar in the People gallery.
    var coverImageFilename: String?
    /// Free-form notes about this person (relationship, how Rick knows them).
    /// Maiden names used to live here for want of a field — see `maidenName`.
    var notes: String = ""
    /// Alternate names / spellings that might appear in video filenames or metadata.
    /// The FIRST one is what the People tab shows (`displayName`, Rick's
    /// ruling 2026-09-12: "the first alias listed is usually the nickname
    /// most people use in the family").
    var aliases: [String] = []
    /// The videos Rick hand-picked for this person's People-tab page
    /// ("Show in People tab ▸ Donna", 2026-10-04) — about ten that are
    /// DEFINITELY them. Order = the order they were added.
    var featuredVideos: [FeaturedVideo] = []
    /// Pick rows this build could not read, kept verbatim and written back
    /// (same rule as `kinshipsQuarantined`).
    var featuredVideosQuarantined: [JSONValue] = []
    /// Videos hidden from this person's page (Rick 2026-10-24: "just don't
    /// show this video for this person"). Neutral: no claim about who is
    /// in it; tags and face matches are untouched. Keyed by whole-file
    /// SHA-256 (record id only where none). Same one writer as the picks
    /// (`PersonPageHides.set` → `save(writingFeaturedVideos: true)`).
    /// Additive: absent in older profile.json ⇒ [].
    var hiddenVideos: [HiddenVideo] = []
    /// Hidden rows this build could not read, kept verbatim and written back.
    var hiddenVideosQuarantined: [JSONValue] = []
    /// The folder this profile lived in before the uuid migration
    /// (2026-09-12) — audit only, so "what happened to X and when" can be
    /// answered from the JSON alone. nil for profiles created after.
    var legacyFolderName: String?
    // MARK: Family-name fields (2026-09-04, Rick: "should be easy to add last
    // names, maiden names etc, this will help the bios")
    //
    // `name` stays the SHORT name — what the family calls this person — and
    // is never renamed by any of this. These five fields are all additive and
    // all optional: absent in older profile.json ⇒ nil/[], and a blank one
    // typed in the sheet is normalized to nil on write, so blank is
    // indistinguishable from absent. See POINameForms.swift for the rules.
    /// Family name. Combines with a known given name to make exact-match
    /// spellings ("Tim" + "Breen" ⇒ "Tim Breen"). NEVER a spelling on its
    /// own — a bare "Breen" must resolve to nobody in particular.
    var surname: String?
    /// Birth surname, for the women in the tree whose records are filed under
    /// it. Rick's mother is Eileen Latta in the tree, Ma in the family, and a
    /// Breen by marriage; both full forms must reach the same profile.
    var maidenName: String?
    /// Middle name. Not shown in prose (the display name is a short name);
    /// it earns its keep in the matching forms and, later, in tree bridging —
    /// the GEDCOM knows "Richard Harding Breen Sr".
    var middleName: String?
    /// Generational suffix — Jr, Sr, III. Stored bare, no trailing period,
    /// the same spelling `GedcomFamilyGraph.nameSuffixes` and
    /// `FamilyAssetStore.groupFolderMatches` already use.
    var suffix: String?
    /// What the younger generations call this person — "Grampa", "Pops",
    /// "Grampa Dicky". DISPLAY ONLY, and deliberately so: a title is
    /// RELATIONAL (Rick's sons' "Dad" is Rick; Tim's "Dad" is their father),
    /// so making titles matchable would recreate the Mom/Ma collision that
    /// produced a wrong-person answer on 2026-09-03. A distinctive form Rick
    /// wants resolved belongs in `aliases`, which already works.
    var titles: [String] = []
    /// Cover photo crop: pan offset (normalized, 0 = centered).
    var coverCropOffsetX: Double = 0
    var coverCropOffsetY: Double = 0
    /// Cover photo crop: zoom scale (1.0 = fill, >1 = zoomed in).
    var coverCropScale: Double = 1.0
    /// Manual sort position in the People gallery (lower = further left).
    var sortOrder: Int = Int.max
    /// Date of birth. Used by pfIdentityCandidates to eliminate
    /// impossible identities (a person born 1994 cannot be in a video
    /// from 1991) and to age-match candidates against VLM scene
    /// descriptions like "baby ~1yr". nil ⇒ unknown, no filtering.
    /// Editable by hand in the POI profile JSON file.
    var birthdate: Date?
    /// Date of death, if applicable. Same logic as birthdate but on
    /// the upper end — a person who died in 2010 cannot be in a 2024
    /// video. nil ⇒ alive or unknown.
    var deathdate: Date?
    /// Sex, used by pfIdentityCandidates to demote (never eliminate)
    /// candidates when a VLM scene description clearly says the other
    /// ("a boy", "a woman"). nil ⇒ not set, no sex signal.
    var sex: PersonSex?
    /// Hair color prior — boost-only signal (a match raises plausibility,
    /// a mismatch never lowers it; hair changes across decades and
    /// B&W footage lies). nil ⇒ not set.
    var hairColor: HairColor?
    /// Eye color prior — same boost-only rule as hairColor.
    var eyeColor: EyeColor?
    /// Free-text identity notes ("blonde hair blue eyes, always wore
    /// glasses"). Stored for Rick's own reference and future evidence
    /// fusion — NOT consumed by any algorithm yet. Separate from `notes`
    /// (relationship / maiden name) on purpose.
    var identityNotes: String?
    /// Typed, local-only family relationships ("sibling of Rick"), never
    /// written to GEDCOM/FamilySearch (director decision 2026-08-27 —
    /// living relatives stay out of the tree). Inverses, gendered words
    /// and composed relations are derived by FamilyKinshipOverlay, not
    /// stored. Missing in older profile.json ⇒ [] (additive schema).
    var kinships: [Kinship] = []
    /// Kinship rows this build could not read (newer relation word, damaged
    /// JSON). Kept verbatim and written back on save so nothing is silently
    /// lost (codex #778). Never shown as facts.
    var kinshipsQuarantined: [JSONValue] = []
    /// Durable identity (2026-08-28). Since 2026-09-12 it is ALSO the
    /// storage-folder name and `id`; a rename changes neither. Other
    /// profiles' kinship rows anchor on it. Assigned on first load of an
    /// older profile.json and persisted by `load` / the uuid migration.
    var uuid: UUID = UUID()
    /// Whether `uuid` is known to be on disk (codex #799/#800). False only
    /// when a legacy profile's minted uuid could NOT be written (read-only
    /// folder, full disk). TRANSIENT — deliberately absent from CodingKeys
    /// so it is never serialized; a decoded profile starts `true` and the
    /// loader flips it on write failure. Anchor to such a profile through
    /// `kinshipAnchor`, never `.profile(id: uuid)` directly, or the id
    /// dangles after restart ("a removed profile").
    var uuidPersisted: Bool = true
    /// Durable pin to ONE family-tree person (design amendment 1, 2026-08-29):
    /// the only profile→tree identity the inference engine accepts. nil =
    /// not pinned (name matches are review SUGGESTIONS, never identity).
    /// Additive: absent in older profile.json ⇒ nil; saved explicitly.
    var treeIdentity: TreeIdentity?
    /// A `treeIdentity` this build could not read, kept verbatim and written
    /// back so a newer build's pin is never lost (fail closed: the overlay
    /// treats the profile as unbridged with a pin problem, never a name).
    var treeIdentityQuarantined: JSONValue?
    /// How `treeIdentity` came to be (2026-08-29, auto-derived identity):
    /// "derived: owner setting", "derived: tree root", "picked: Rick, 2026-08-29".
    /// Additive; nil for pins written before the field existed.
    var treeIdentityAttestation: String?
    /// Rick said this person is NOT on the family tree (a living relative
    /// FamilySearch never carries). "Show in Family Tree" stops asking
    /// which record they are. Additive; absent ⇒ false.
    var notInFamilyTree: Bool = false
    /// When the cover photo was last chosen here (2026-08-29, one photo per
    /// person). Compared with the Family Tree's choice: the later explicit
    /// choice shows in BOTH views. nil in older files ⇒ no claim.
    var photoChosenAt: Date?

    /// The anchor other profiles should store for THIS profile: the durable
    /// uuid when it is on disk, otherwise the name (upgraded automatically
    /// by `listAll` once the uuid persists). The only sanctioned way to
    /// mint a `.profile(id:)` anchor from a profile.
    var kinshipAnchor: KinshipAnchor {
        uuidPersisted ? .profile(id: uuid) : .profileName(name)
    }

    // MARK: Display name (2026-09-12)

    /// What the People tab, its menus and the Person Finder job title show:
    /// the first alias that is not blank, else the canonical name. Display
    /// ONLY — matching, resolution, logs, accessibility ids and file names
    /// keep using `name`, so "tell me about dad" and "rick" resolve exactly
    /// as they did before this existed.
    var displayName: String {
        Self.displayName(name: name, aliases: aliases)
    }

    /// The pure rule behind `displayName`, testable without a profile.
    static func displayName(name: String, aliases: [String]) -> String {
        for alias in aliases {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedName.isEmpty ? name : trimmedName
    }

    // MARK: Family-name derivations (2026-09-04)

    /// The family-name fields as the pure form builder sees them. `titles` is
    /// NOT passed: titles are display only and must never become a key.
    var nameForms: POINameForms {
        POINameForms(name: name, aliases: aliases, middleName: middleName,
                     surname: surname, maidenName: maidenName, suffix: suffix)
    }

    /// How a profile-derived answer names this person on FIRST mention —
    /// "Tim Breen", "Richard Breen Sr". Equal to `name` when no surname is
    /// set, so every existing profile's prose is byte-identical to today.
    /// This is NOT a rename: `name` remains the display/short name and
    /// everything else keeps using it ("Tim is 66 today").
    var displayFullName: String { nameForms.displayFullName }

    /// Exact-match spellings the family-name fields imply, offered to the
    /// resolver alongside `aliases`. Empty for every profile that has not
    /// filled a surname or maiden name in — checked here, before any string
    /// work, because resolution walks EVERY profile.
    var fullNameForms: [String] {
        guard surname != nil || maidenName != nil else { return [] }
        return nameForms.matchingForms
    }

    /// Blank ⇒ absent, applied once immediately before serialization so no
    /// "" can ever be written even if a caller assigned one directly.
    mutating func normalizeNameFields() {
        surname = POINameText.cleaned(surname)
        maidenName = POINameText.cleaned(maidenName)
        middleName = POINameText.cleaned(middleName)
        suffix = POINameText.cleanedSuffix(suffix)
        titles = POINameText.cleaned(titles)
    }

    // MARK: Codable — tolerate missing keys from older JSON files

    /// Explicit so the transient `uuidPersisted` stays out of profile.json.
    /// (C++: the serializer's field list, spelled out instead of reflected.)
    /// A new stored property MUST be added here or it silently won't save.
    enum CodingKeys: String, CodingKey {
        case name, referencePath, rejectedFiles, engine
        case visionThreshold, arcfaceThreshold, adafaceThreshold
        case minFaceConfidence, largestFaceOnly, coverImageFilename, notes, aliases
        case surname, maidenName, middleName, suffix, titles
        case coverCropOffsetX, coverCropOffsetY, coverCropScale, sortOrder
        case birthdate, deathdate, sex, hairColor, eyeColor, identityNotes
        case kinships, kinshipsQuarantined, uuid, treeIdentity, treeIdentityQuarantined
        case treeIdentityAttestation, notInFamilyTree
        case photoChosenAt
        case legacyFolderName
        case featuredVideos, featuredVideosQuarantined
        case hiddenVideos, hiddenVideosQuarantined
    }

    init(name: String, referencePath: String, rejectedFiles: [String] = [],
         engine: String = RecognitionEngine.vision.rawValue,
         visionThreshold: Float = 0.52, arcfaceThreshold: Float = 0.40,
         adafaceThreshold: Float = 0.30,
         minFaceConfidence: Float = 0.55, largestFaceOnly: Bool = false,
         coverImageFilename: String? = nil, notes: String = "", aliases: [String] = [],
         surname: String? = nil, maidenName: String? = nil, middleName: String? = nil,
         suffix: String? = nil, titles: [String] = [],
         coverCropOffsetX: Double = 0, coverCropOffsetY: Double = 0, coverCropScale: Double = 1.0,
         sortOrder: Int = Int.max, birthdate: Date? = nil, deathdate: Date? = nil,
         sex: PersonSex? = nil, hairColor: HairColor? = nil, eyeColor: EyeColor? = nil,
         identityNotes: String? = nil, kinships: [Kinship] = [],
         uuid: UUID = UUID(), treeIdentity: TreeIdentity? = nil) {
        self.name = name
        self.referencePath = referencePath
        self.rejectedFiles = rejectedFiles
        self.engine = engine
        self.visionThreshold = visionThreshold
        self.arcfaceThreshold = arcfaceThreshold
        self.adafaceThreshold = adafaceThreshold
        self.minFaceConfidence = minFaceConfidence
        self.largestFaceOnly = largestFaceOnly
        self.coverImageFilename = coverImageFilename
        self.notes = notes
        self.aliases = aliases
        // Blank in ⇒ absent stored, at every write point (the sheet, this
        // initializer, the decoder, and `write(profileJSONAt:)`).
        self.surname = POINameText.cleaned(surname)
        self.maidenName = POINameText.cleaned(maidenName)
        self.middleName = POINameText.cleaned(middleName)
        self.suffix = POINameText.cleanedSuffix(suffix)
        self.titles = POINameText.cleaned(titles)
        self.coverCropOffsetX = coverCropOffsetX
        self.coverCropOffsetY = coverCropOffsetY
        self.coverCropScale = coverCropScale
        self.sortOrder = sortOrder
        self.birthdate = birthdate
        self.deathdate = deathdate
        self.sex = sex
        self.hairColor = hairColor
        self.eyeColor = eyeColor
        self.identityNotes = identityNotes
        self.kinships = kinships
        self.uuid = uuid
        self.treeIdentity = treeIdentity
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name              = try c.decode(String.self, forKey: .name)
        referencePath     = try c.decode(String.self, forKey: .referencePath)
        rejectedFiles     = try c.decodeIfPresent([String].self, forKey: .rejectedFiles) ?? []
        engine            = try c.decodeIfPresent(String.self, forKey: .engine) ?? RecognitionEngine.vision.rawValue
        visionThreshold   = try c.decodeIfPresent(Float.self, forKey: .visionThreshold) ?? 0.52
        arcfaceThreshold  = try c.decodeIfPresent(Float.self, forKey: .arcfaceThreshold) ?? 0.40
        adafaceThreshold  = try c.decodeIfPresent(Float.self, forKey: .adafaceThreshold) ?? 0.30
        minFaceConfidence = try c.decodeIfPresent(Float.self, forKey: .minFaceConfidence) ?? 0.55
        largestFaceOnly   = try c.decodeIfPresent(Bool.self, forKey: .largestFaceOnly) ?? false
        coverImageFilename = try c.decodeIfPresent(String.self, forKey: .coverImageFilename)
        notes             = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        aliases           = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        // Hand-picked People-tab videos (2026-10-04). Tolerant: an unreadable
        // list degrades to empty rather than bricking the profile load.
        let picks = FeaturedVideos.decodeRows(Self.decodeIdentityField(JSONValue.self, forKey: .featuredVideos, from: c))
        featuredVideos    = picks.readable
        featuredVideosQuarantined = (Self.decodeIdentityField([JSONValue].self, forKey: .featuredVideosQuarantined, from: c) ?? [])
            + picks.quarantined
        // Hidden from the page (2026-10-24), row by row like the picks.
        let hides = PersonPageHides.decodeRows(Self.decodeIdentityField(JSONValue.self, forKey: .hiddenVideos, from: c))
        hiddenVideos = hides.readable
        hiddenVideosQuarantined = (Self.decodeIdentityField([JSONValue].self, forKey: .hiddenVideosQuarantined, from: c) ?? [])
            + hides.quarantined
        // Family-name fields (2026-09-04). decodeIfPresent so older files
        // load unchanged, and cleaned on the way in so a blank written by any
        // path — an older build, a hand-edited json — is absent, not "".
        surname           = POINameText.cleaned(try c.decodeIfPresent(String.self, forKey: .surname))
        maidenName        = POINameText.cleaned(try c.decodeIfPresent(String.self, forKey: .maidenName))
        middleName        = POINameText.cleaned(try c.decodeIfPresent(String.self, forKey: .middleName))
        suffix            = POINameText.cleanedSuffix(try c.decodeIfPresent(String.self, forKey: .suffix))
        titles            = POINameText.cleaned(try c.decodeIfPresent([String].self, forKey: .titles) ?? [])
        coverCropOffsetX  = try c.decodeIfPresent(Double.self, forKey: .coverCropOffsetX) ?? 0
        coverCropOffsetY  = try c.decodeIfPresent(Double.self, forKey: .coverCropOffsetY) ?? 0
        coverCropScale    = try c.decodeIfPresent(Double.self, forKey: .coverCropScale) ?? 1.0
        sortOrder         = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? Int.max
        birthdate         = try c.decodeIfPresent(Date.self, forKey: .birthdate)
        deathdate         = try c.decodeIfPresent(Date.self, forKey: .deathdate)
        // Identity metadata (2026-07) — all decodeIfPresent so profile.json
        // files written before the feature load unchanged. An unrecognized
        // rawValue (future palette addition) throws, so degrade that FIELD
        // to nil — a bad color must never brick a profile load — but log
        // the drop so a vanishing value is visible, not silent.
        sex               = Self.decodeIdentityField(PersonSex.self, forKey: .sex, from: c)
        hairColor         = Self.decodeIdentityField(HairColor.self, forKey: .hairColor, from: c)
        eyeColor          = Self.decodeIdentityField(EyeColor.self, forKey: .eyeColor, from: c)
        identityNotes     = try c.decodeIfPresent(String.self, forKey: .identityNotes)
        // Kinships (2026-08-27): absent in older files ⇒ []. Decoded ROW BY
        // ROW (codex #778): a row this build can't read is quarantined, not
        // dropped, so the readable rows stay usable and the odd one survives
        // the next save.
        let rows = Self.decodeIdentityField([JSONValue].self, forKey: .kinships, from: c) ?? []
        var readable: [Kinship] = []
        var quarantined = Self.decodeIdentityField([JSONValue].self, forKey: .kinshipsQuarantined, from: c) ?? []
        for row in rows {
            if let data = try? JSONEncoder().encode(row),
               let kinship = try? JSONDecoder().decode(Kinship.self, from: data) {
                readable.append(kinship)
            } else {
                identityLog.notice("POIProfile load: quarantined an unreadable kinship row (written by a newer app version?) — kept verbatim.")
                quarantined.append(row)
            }
        }
        kinships          = readable
        kinshipsQuarantined = quarantined
        uuid              = try c.decodeIfPresent(UUID.self, forKey: .uuid) ?? UUID()
        photoChosenAt     = try c.decodeIfPresent(Date.self, forKey: .photoChosenAt)
        // Pin (2026-08-29): decoded as raw JSON first so an unreadable pin is
        // quarantined, not dropped and not silently replaced by a name match.
        let rawPin = Self.decodeIdentityField(JSONValue.self, forKey: .treeIdentity, from: c)
        if let rawPin, let data = try? JSONEncoder().encode(rawPin),
           let pin = try? JSONDecoder().decode(TreeIdentity.self, from: data) {
            treeIdentity = pin
            treeIdentityQuarantined = nil
        } else {
            treeIdentity = nil
            treeIdentityQuarantined = rawPin ?? Self.decodeIdentityField(JSONValue.self, forKey: .treeIdentityQuarantined, from: c)
            if rawPin != nil {
                identityLog.notice("POIProfile load: quarantined an unreadable treeIdentity pin (written by a newer app version?) — kept verbatim, not used.")
            }
        }
        treeIdentityAttestation = try c.decodeIfPresent(String.self, forKey: .treeIdentityAttestation)
        notInFamilyTree = Self.decodeIdentityField(Bool.self, forKey: .notInFamilyTree, from: c) ?? false
        legacyFolderName = try c.decodeIfPresent(String.self, forKey: .legacyFolderName)
    }

    /// Lenient per-field decode for the identity enums. Replaces bare
    /// `try?` (which degraded silently): the load still succeeds with the
    /// field nil'd, but the drop leaves a notice in videoscan.log so a
    /// future-palette value disappearing on load can be diagnosed.
    /// Generic over the key type because the compiler-synthesized
    /// CodingKeys enum can't be named in another member's signature.
    private static func decodeIdentityField<T: Decodable, K: CodingKey>(
        _ type: T.Type,
        forKey key: K,
        from c: KeyedDecodingContainer<K>
    ) -> T? {
        do {
            return try c.decodeIfPresent(T.self, forKey: key)
        } catch {
            identityLog.notice("POIProfile load: dropped unrecognized '\(key.stringValue, privacy: .public)' value (written by a newer app version?) — field left unset. \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: File-based persistence
    //
    // Storage layout lives in POIStorage — each POI gets its own folder
    // under ~/Library/Application Support/VideoScan/POI/<UUID>/ holding
    // profile.json plus its reference photos. See POIStorage.swift.
    //
    // referencePath in the JSON is kept for backwards compatibility but
    // is ALWAYS rewritten on save to point at the POI's own folder, so
    // moving the user's home directory can't break things.

    /// Write profile.json into this profile's uuid folder. A rename is just
    /// this: the folder is named by `uuid`, so changing `name` changes
    /// nothing on disk but the JSON (Rick's ruling 2026-09-12). The file
    /// store still refuses a destination folder owned by another uuid.
    /// `writingFeaturedVideos` — ONLY the page writers (FeaturedVideos.set /
    /// .remove, PersonPageHides.set) pass true. Every other save keeps the
    /// person's page lists already on disk — the hand-picked videos
    /// (2026-10-04) and the hidden ones (2026-10-24): callers save in-memory
    /// copies that predate a pick or a hide, and must never wipe one.
    func save(writingFeaturedVideos: Bool = false) throws {
        // Remote viewer (Phase 1): POI/ is synced FROM the master; never
        // written here (the kinship attestations ride in profile.json).
        try ViewerWriteGuard.check("POIProfile.save")
        // A profile the migration could not move keeps its legacy folder and
        // refuses every write (codex review 2026-09-12): saving it into its
        // uuid folder could overwrite a same-uuid twin's biography or leave
        // a second folder without the photos.
        if let quarantine {
            throw POIProfileFileStore.Failure.quarantined(folder: quarantine.folder, reason: quarantine.reason)
        }
        let folder = POIStorage.folder(for: self)
        _ = try POIProfileFileStore.save(id: uuid, destination: folder, previous: nil,
            retire: { _ in }, write: { url, finalFolder in
                try self.write(profileJSONAt: url, folder: finalFolder,
                               writingFeaturedVideos: writingFeaturedVideos)
            })
    }

    /// COMPATIBILITY. Before 2026-09-12 a rename copied the folder to the
    /// new name and retired the old one; folders are keyed by uuid now, so
    /// this is `save()` and `oldName` is ignored. Always returns nil (there
    /// is no old folder left to fail to retire). Kept so call sites and
    /// tests that spell the rename this way keep compiling.
    @discardableResult
    func saveRenaming(from oldName: String?) throws -> String? {
        try save()
        return nil
    }

    /// Non-nil when this profile still lives in a pre-2026-09-12 name-keyed
    /// folder inside the store — one the uuid migration skipped. `folder` is
    /// that folder's name; `reason` comes from the audit file.
    var quarantine: (folder: String, reason: String)? {
        guard !referencePath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: referencePath, isDirectory: true).standardizedFileURL
        let store = POIStorage.storeDir.standardizedFileURL
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().path == store.resolvingSymlinksInPath().path,
              POIStorage.uuid(fromFolderName: url.lastPathComponent) == nil,
              FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return (url.lastPathComponent, POIStorage.quarantineReason(forLegacyFolder: url.lastPathComponent))
    }

    /// The ONE writer for profile.json (atomic replace). `save()` and the
    /// uuid persistence in `load` / `listAll` all go through here so a
    /// profile is never written two different ways. `folder` becomes the
    /// healed referencePath — the folder the JSON actually lives in, which
    /// for a not-yet-migrated legacy folder can differ from
    /// `POIStorage.folder(for:)`.
    private func write(profileJSONAt url: URL, folder: URL, writingFeaturedVideos: Bool = false) throws {
        // Keep referencePath in sync with actual location.
        var copy = self
        copy.referencePath = folder.path
        // Picks have ONE writer (FeaturedVideos.set). Anyone else carries the
        // on-disk list forward, so a stale copy can't erase a pick. An
        // unreadable file leaves this save's own list (no worse than before).
        if !writingFeaturedVideos, let data = try? Data(contentsOf: url),
           let onDisk = try? JSONDecoder().decode(POIProfile.self, from: data) {
            copy.featuredVideos = onDisk.featuredVideos
            copy.featuredVideosQuarantined = onDisk.featuredVideosQuarantined
            copy.hiddenVideos = onDisk.hiddenVideos
            copy.hiddenVideosQuarantined = onDisk.hiddenVideosQuarantined
        }
        // The single writer is also the single place blank collapses to
        // absent on disk (2026-09-04): "" and "   " never reach profile.json.
        copy.normalizeNameFields()
        let data = try JSONEncoder().encode(copy)
        try data.write(to: url, options: .atomic)
        PeopleStoreChange.post()   // GH #550: in-memory projections re-read
    }

    /// Load the profile stored in `folder` (its profile.json). The folder is
    /// authoritative for referencePath. A pre-uuid profile.json gets its
    /// minted uuid persisted right here; failure is logged, not thrown.
    static func load(at folder: URL) throws -> POIProfile {
        // Same settings-pollution gate as the file store, before any I/O.
        try POIProfileFileStore.guardRoot(folder.deletingLastPathComponent())
        let profileURL = folder.appendingPathComponent("profile.json")
        let data = try Data(contentsOf: profileURL)
        var profile = try JSONDecoder().decode(POIProfile.self, from: data)
        // Heal referencePath — its folder is implicit, always the POI's own folder.
        profile.referencePath = folder.path
        // First load of a pre-uuid profile.json: persist the freshly minted
        // uuid so kinship anchors written later stay durable across renames.
        // A LEGACY folder is written only once the migration has a verified
        // backup of the store (codex review 2026-09-12); until then the
        // original stays byte-identical and the anchor stays name-based.
        if !Self.hasUUIDKey(data) {
            guard Self.legacyWritePermitted(folder: folder) else {
                profile.uuidPersisted = false
                identityLog.notice("POIProfile load: not persisting a minted uuid for '\(profile.name, privacy: .public)' — its folder is pre-migration and no verified backup exists yet.")
                return profile
            }
            do {
                try ViewerWriteGuard.check("POIProfile.save")
                try profile.write(profileJSONAt: profileURL, folder: folder)
            } catch {
                profile.uuidPersisted = false
                identityLog.error("POIProfile load: could not persist the minted uuid for '\(profile.name, privacy: .public)' — anchors to it stay name-based. \(String(describing: error), privacy: .public)")
            }
        }
        return profile
    }

    /// May a read path write into `folder`? Always for a uuid-keyed folder
    /// (it is already the migrated shape); for a legacy folder only when
    /// `POIStorage.legacyWritesPermitted` says the store is backed up.
    private static func legacyWritePermitted(folder: URL) -> Bool {
        if POIStorage.uuid(fromFolderName: folder.lastPathComponent) != nil { return true }
        return POIStorage.legacyWritesPermitted(root: folder.deletingLastPathComponent())
    }

    /// Load by durable identity — the normal way since 2026-09-12.
    static func load(uuid: UUID) throws -> POIProfile {
        try load(at: POIStorage.folder(forUUID: uuid))
    }

    /// COMPATIBILITY lookup by short name: the uuid folder whose canonical
    /// name is `name` (case-insensitive), or — for a folder the migration
    /// has not moved yet, and for pre-2026-09-12 job descriptors that
    /// recorded the sanitized folder name — the legacy folder. Throws
    /// `CocoaError.fileNoSuchFile` when nobody has that name. Two people
    /// with one short name: the first found wins; prefer `load(uuid:)`.
    static func load(name: String) throws -> POIProfile {
        let wanted = PersonResolver.normalize(name)
        let wantedFolder = POIStorage.sanitize(name)
        // allPOIFolders runs the migrations first, so a legacy folder found
        // here is one the migration deliberately left in place.
        for folder in POIStorage.allPOIFolders() {
            if folder.lastPathComponent == wantedFolder {
                return try load(at: folder)
            }
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("profile.json")),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let stored = object["name"] as? String
            else { continue }
            if PersonResolver.normalize(stored) == wanted || POIStorage.sanitize(stored) == wantedFolder {
                return try load(at: folder)
            }
        }
        throw CocoaError(.fileNoSuchFile, userInfo: [
            NSLocalizedDescriptionKey: "No People profile named '\(name)'.",
        ])
    }

    private static func hasUUIDKey(_ data: Data) -> Bool {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["uuid"] != nil
    }

    /// Upgrade legacy `.profileName` kinship anchors to durable `.profile(id:)`
    /// anchors where the named profile exists in `profiles` (in memory; the
    /// upgraded form is written the next time that profile is saved). Names
    /// that match no profile are left as-is so the row still displays.
    ///
    /// Codex #791/#799: a uuid that was minted in memory but could NOT be
    /// written to disk (`uuidPersisted == false`, or listed in
    /// `unpersistedUUIDs`) is never anchored — the id would dangle after
    /// restart — so the row keeps its name anchor and gets another chance
    /// next launch. Both signals are honoured so a caller can't forget one.
    static func upgradingKinshipAnchors(_ profiles: [POIProfile],
                                        unpersistedUUIDs: Set<UUID> = []) -> [POIProfile] {
        let blocked = unpersistedUUIDs.union(profiles.filter { !$0.uuidPersisted }.map(\.uuid))
        // Every uuid a normalized name maps to. Only a UNIQUE match may be
        // upgraded: with two Richards (2026-09-12) a legacy "Richard" row
        // must stay name-keyed rather than become an arbitrary Richard's
        // uuid that a later save would persist as the wrong relationship
        // (codex review of c56bd2bc). Logged once per ambiguous name.
        var ownersByName: [String: [UUID]] = [:]
        for profile in profiles {
            ownersByName[PersonResolver.normalize(profile.name), default: []].append(profile.uuid)
        }
        return profiles.map { profile in
            var copy = profile
            copy.kinships = profile.kinships.map { row in
                guard case .profileName(let name) = row.relativeTo,
                      let owners = ownersByName[PersonResolver.normalize(name)] else { return row }
                guard owners.count == 1, let id = owners.first else {
                    Self.noteAmbiguousAnchorOnce(name: name, on: profile.name, count: owners.count)
                    return row
                }
                guard !blocked.contains(id) else { return row }
                var upgraded = row
                upgraded.relativeTo = .profile(id: id)
                return upgraded
            }
            return copy
        }
    }

    /// Ambiguous legacy anchors logged once per (row-owner, name) per process.
    ///
    /// LOCKED (fix/ci-red-4, 2026-09-26). `listAll()` — and so
    /// `upgradingKinshipAnchors` — runs on whatever thread calls it: the
    /// main actor (People UI, ValidationLabelStore via PersonNameGuard),
    /// the cooperative pool, catalog-tagging workers. CI run 36214064340's
    /// log shows this path on three different threads in one process. This
    /// used to be a `nonisolated(unsafe) static var Set` mutated with no
    /// lock: concurrent insert/contains on a Swift Set is undefined
    /// behaviour — the open-addressing table can be left with no free
    /// bucket and a later `contains` probes forever (an uninterruptible
    /// spin, on the main thread when the caller is the UI). C++ analogy:
    /// an unguarded function-static `std::unordered_set` hit from several
    /// threads. `OSAllocatedUnfairLock<State>` ≈ a mutex that owns the data
    /// it guards, so the set cannot be touched without the lock.
    private static let ambiguousAnchorsNoted = OSAllocatedUnfairLock(initialState: Set<String>())

    /// True the first time `key` is seen in this process (and records it).
    /// Internal for the concurrency regression test.
    static func firstAmbiguousAnchorNote(_ key: String) -> Bool {
        ambiguousAnchorsNoted.withLock { $0.insert(key).inserted }
    }

    private static func noteAmbiguousAnchorOnce(name: String, on owner: String, count: Int) {
        let key = owner.lowercased() + "→" + PersonResolver.normalize(name)
        // Check-and-insert is ONE locked step; the log call stays outside the
        // lock (never hold a lock across I/O).
        guard firstAmbiguousAnchorNote(key) else { return }
        identityLog.notice("POIProfile listAll: relationship on '\(owner, privacy: .public)' names '\(name, privacy: .public)', which \(count) profiles share — kept name-keyed, not upgraded to a uuid.")
    }

    /// Soft-delete the POI by moving its folder into ~/dev/VideoScan/.trash/.
    /// Project policy forbids unconditional removeItem on POI data — see
    /// POIStorage.trashPOIFolder for the rationale.
    ///
    /// Returns silently when the folder doesn't exist (idempotent). Throws
    /// only when the folder exists but the move-to-trash fails (e.g.
    /// permission denied on .trash/).
    static func delete(uuid: UUID, displayName: String) throws {
        let folder = POIStorage.folder(forUUID: uuid)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        if POIStorage.trashPOIFolder(uuid: uuid, displayName: displayName) == nil {
            throw NSError(
                domain: "POIProfile",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "Could not move \(folder.path) into .trash/"]
            )
        }
    }

    /// Soft-delete THIS profile's folder. A quarantined profile (still in
    /// a legacy folder the migration skipped) is refused: its uuid folder,
    /// if one exists, belongs to someone else.
    func delete() throws {
        if let quarantine {
            throw POIProfileFileStore.Failure.quarantined(folder: quarantine.folder, reason: quarantine.reason)
        }
        try Self.delete(uuid: uuid, displayName: displayName)
    }

    /// COMPATIBILITY: delete by short name (first profile with that name).
    /// Silent when nobody has the name, like the old folder-missing case.
    static func delete(name: String) throws {
        guard let profile = try? load(name: name) else { return }
        try profile.delete()
    }

    static func listAll() -> [POIProfile] {
        PeopleStoreReads.note("POIProfile.listAll")
        // Trigger both lazy migrations on first read (allPOIFolders does).
        let decoded = decodeProfilesTrackingLegacyUUIDs(in: POIStorage.allPOIFolders())
        // uuid migration (codex #791): a profile.json written before `uuid`
        // existed gets a fresh uuid on decode. Persist it NOW, through the
        // same atomic writer as save(), so the id other profiles anchor on
        // is the one on disk after restart — not a per-launch ephemeral.
        var unpersisted = Set<UUID>()
        // GH #564: a viewer never writes its synced People folder — and
        // listAll runs there on every app activation (PeopleTabMenuRoster).
        // The role is checked before EACH write (a lock and a Bool), so a
        // flip mid-loop stops the next one; refusals are counted and logged
        // as one notice, not a refusal plus an error per profile. Refused
        // uuids stay unpersisted, the anchors name-based, until the master
        // persists them and the next sync brings them over.
        var refusedOnViewer = 0
        for (profile, folder) in decoded.legacy {
            if ViewerModeCenter.shared.isViewer {
                unpersisted.insert(profile.uuid)
                refusedOnViewer += 1
                continue
            }
            // Never mutate a pre-migration folder without a verified backup
            // (codex review 2026-09-12) — the anchor stays name-based.
            guard legacyWritePermitted(folder: folder) else {
                unpersisted.insert(profile.uuid)
                identityLog.notice("POIProfile listAll: not persisting a minted uuid for '\(profile.name, privacy: .public)' — pre-migration folder, no verified backup.")
                continue
            }
            do {
                try profile.write(profileJSONAt: folder.appendingPathComponent("profile.json"),
                                  folder: folder)
                identityLog.notice("POIProfile listAll: persisted a minted uuid for '\(profile.name, privacy: .public)'.")
            } catch {
                unpersisted.insert(profile.uuid)
                identityLog.error("POIProfile listAll: could not persist the minted uuid for '\(profile.name, privacy: .public)' — kinship anchors to it stay name-based this launch. \(String(describing: error), privacy: .public)")
            }
        }
        if refusedOnViewer > 0 {
            identityLog.notice("POIProfile listAll: viewer — not persisting \(refusedOnViewer, privacy: .public) minted uuid(s); the master writes them.")
        }
        // The returned profiles CARRY the failure (codex #799): anyone
        // minting an anchor from them (the edit sheet's picker) goes through
        // `kinshipAnchor`, which falls back to the name for these.
        let profiles = decoded.profiles.map { profile -> POIProfile in
            guard unpersisted.contains(profile.uuid) else { return profile }
            var copy = profile
            copy.uuidPersisted = false
            return copy
        }
        return upgradingKinshipAnchors(profiles, unpersistedUUIDs: unpersisted)
    }

    /// Decode profile.json in each folder; corrupt/missing entries are
    /// skipped, referencePath is healed to the folder (authoritative).
    /// Read-only — never writes (cachedSnapshot relies on that).
    private static func decodeProfiles(in folders: [URL]) -> [POIProfile] {
        decodeProfilesTrackingLegacyUUIDs(in: folders).profiles
    }

    /// `decodeProfiles` plus the subset whose JSON had no `uuid` key (their
    /// in-memory uuid was minted by the decoder and is not yet on disk),
    /// each with the folder it was read from.
    private static func decodeProfilesTrackingLegacyUUIDs(in folders: [URL])
        -> (profiles: [POIProfile], legacy: [(POIProfile, URL)]) {
        var legacy: [(POIProfile, URL)] = []
        let profiles = folders.compactMap { folder -> POIProfile? in
            let profileURL = folder.appendingPathComponent("profile.json")
            guard let data = try? Data(contentsOf: profileURL),
                  var p = try? JSONDecoder().decode(POIProfile.self, from: data)
            else { return nil }
            p.referencePath = folder.path
            if !hasUUIDKey(data) { legacy.append((p, folder)) }
            return p
        }.sorted {
            // Manual drag order first, then what the card actually shows
            // (the display name, 2026-09-12), then the canonical name as a
            // stable tie-break for two people with one nickname.
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            let byDisplay = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            if byDisplay != .orderedSame { return byDisplay == .orderedAscending }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return (profiles, legacy)
    }

    // MARK: Read-only snapshot (no migration)

    /// Cache for `cachedSnapshot`: the profile.json modification dates seen
    /// last time, and what they decoded to. A plain static ≈ a C++ function
    /// static; main-actor only (every caller is UI).
    @MainActor private static var snapshotKey: [String: Date] = [:]
    @MainActor private static var snapshotValue: [POIProfile] = []

    /// Profiles as currently on disk WITHOUT triggering the legacy
    /// migration (which can copy photos) — for hint handlers that run on
    /// the main actor (Family Tree focus). Re-decodes only when a
    /// profile.json appeared, vanished, or changed; otherwise returns the
    /// cached array. `root` is injectable for tests (never the real store).
    @MainActor
    static func cachedSnapshot(root: URL = POIStorage.storeDir) -> [POIProfile] {
        let fm = FileManager.default
        let folders = ((try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".poi-rename-")
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        var key: [String: Date] = [:]
        for folder in folders {
            let url = folder.appendingPathComponent("profile.json")
            if let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate {
                key[url.path] = date
            }
        }
        if key == snapshotKey, !key.isEmpty { return snapshotValue }
        let value = decodeProfiles(in: folders)
        snapshotKey = key
        snapshotValue = value
        return value
    }

    /// Resolve the cover image to an NSImage by looking in the reference folder.
    /// Returns nil if no cover is set or the file doesn't exist.
    var coverImage: NSImage? {
        guard let filename = coverImageFilename else { return nil }
        let url = URL(fileURLWithPath: referencePath).appendingPathComponent(filename)
        // Card-sized and cached: this is drawn in PersonCard grids (see PortraitThumbnailCache).
        return PortraitThumbnailCache.thumbnail(at: url)
    }

    /// Same engine→threshold mapping as PersonFinderSettings.thresholdForEngine,
    /// for profile-driven cache restores (#144). Cosine thresholds are
    /// clamped HERE because this is the one path that reads the profile's
    /// raw stored values directly (a hand-edited/poisoned profile.json
    /// bypasses the PersonFinderSettings didSet choke point until
    /// applyProfile runs — codex adversarial #42).
    func thresholdForEngine(_ engine: RecognitionEngine) -> Float {
        switch engine {
        case .arcface:         return PersonFinderSettings.clampCosineThreshold(arcfaceThreshold)
        case .adaface:         return PersonFinderSettings.clampCosineThreshold(adafaceThreshold)
        case .vision, .hybrid: return visionThreshold
        }
    }

    /// Whether custom crop parameters have been set.
    var hasCoverCrop: Bool {
        coverCropScale != 1.0 || coverCropOffsetX != 0 || coverCropOffsetY != 0
    }

    /// List image filenames in the reference folder (for cover photo picking).
    /// profile.json lives in the same folder and is filtered out by the
    /// extension whitelist below — no explicit skip needed.
    var referenceImageFilenames: [String] {
        guard !referencePath.isEmpty else { return [] }
        let url = URL(fileURLWithPath: referencePath)
        let exts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tiff", "tif", "bmp"]
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil
        ) else { return [] }
        return contents
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .map { $0.lastPathComponent }
            .sorted()
    }

    /// Load an NSImage for a filename in the reference folder.
    func referenceImage(named filename: String) -> NSImage? {
        let url = URL(fileURLWithPath: referencePath).appendingPathComponent(filename)
        return NSImage(contentsOf: url)
    }

    /// Pick the best reference photo filename for the cover — highest confidence, frontal.
    static func bestCoverFilename(from faces: [ReferenceFace]) -> String? {
        faces.max { a, b in
            // Returns true when a is "less" than b, so max() picks the largest.
            // Prefer good quality, then highest confidence.
            if a.quality != b.quality {
                let rank: (ReferenceFace.Quality) -> Int = { q in
                    switch q { case .good: return 2; case .fair: return 1; case .poor: return 0 }
                }
                return rank(a.quality) < rank(b.quality)
            }
            return a.confidence < b.confidence
        }?.sourceFilename
    }
}

// MARK: - Job Status

enum ScanJobStatus: Equatable {
    case idle, loading, scanning, paused, done, cancelled
    case failed(String)

    var label: String {
        switch self {
        case .idle:       return "Idle"
        case .loading:    return "Loading reference…"
        case .scanning:   return "Scanning…"
        case .paused:     return "Paused"
        case .done:       return "Done"
        case .cancelled:  return "Stopped"
        case .failed(let msg): return "Error: \(msg)"
        }
    }

    var isActive: Bool {
        switch self { case .loading, .scanning, .paused: return true; default: return false }
    }
    var isIdle: Bool { self == .idle }
    var isDone: Bool { if case .done = self { return true }; if case .cancelled = self { return true }; return false }
    var isCompleted: Bool { if case .done = self { return true }; return false }
    var isTerminal: Bool { isDone || isFailed }
    var isPaused: Bool { self == .paused }
    var isFailed: Bool { if case .failed = self { return true }; return false }
}

// MARK: - Compilation

enum CompilationMode: String, CaseIterable, Identifiable {
    case singleVideo = "One video"
    case perBucket   = "Separate by codec/resolution"
    var id: String { rawValue }
}

struct CompilationSettings: Equatable {
    var mode: CompilationMode = .singleVideo
    var pad: Double = 2.0
    var concurrency: Int = 8

    // Swift 6: same reasoning as PersonFinderSettings.defaults above.
    private static var defaults: UserDefaults { .standard }
    private static let prefix = "comp_"

    static func restored() -> CompilationSettings {
        // Same test-host prefs gate as PersonFinderSettings above.
        if TestEnvironment.isTestHost { return CompilationSettings() }
        var s = CompilationSettings()
        let d = defaults; let p = prefix
        if let v = d.string(forKey: "\(p)mode"), let m = CompilationMode(rawValue: v) { s.mode = m }
        if d.object(forKey: "\(p)pad") != nil { s.pad = d.double(forKey: "\(p)pad") }
        if d.object(forKey: "\(p)concurrency") != nil { s.concurrency = d.integer(forKey: "\(p)concurrency") }
        return s
    }

    func save() {
        // Same test-host prefs gate as PersonFinderSettings above.
        if TestEnvironment.isTestHost { return }
        let d = Self.defaults; let p = Self.prefix
        d.set(mode.rawValue, forKey: "\(p)mode")
        d.set(pad, forKey: "\(p)pad")
        d.set(concurrency, forKey: "\(p)concurrency")
    }
}

enum CompilationStatus: Equatable {
    case idle
    case extracting
    case compiling
    case merging
    case done
    case failed(String)

    var isActive: Bool {
        switch self { case .extracting, .compiling, .merging: return true; default: return false }
    }

    var label: String {
        switch self {
        case .idle:       return ""
        case .extracting: return "Extracting clips…"
        case .compiling:  return "Building compilations…"
        case .merging:    return "Merging to single file…"
        case .done:       return "Complete"
        case .failed(let msg): return "Failed: \(msg)"
        }
    }
}

// MARK: - Reference Face

// Swift 6: a Vision observation is an immutable result object (Apple:
// "VNObservation … results of a request"; every property is read-only and
// `computeDistance` only reads), already shared across the scan task group
// since 2026-05; the SDK has not marked it Sendable yet. One retroactive
// conformance here instead of a wrapper type threaded through every
// `prints:` parameter.
extension VNFeaturePrintObservation: @retroactive @unchecked Sendable {}

/// All `let`; Sendable because every member is (CGImage is Sendable in
/// this SDK; the feature print by the conformance above).
struct ReferenceFace: Identifiable, Sendable {
    let id = UUID()
    let featurePrint: VNFeaturePrintObservation
    let thumbnail: CGImage              // 256×256 normalized crop
    let sourceFilename: String
    let confidence: Float
    let rollDeg: Double                 // head tilt in degrees
    let yawDeg: Double                  // left/right turn
    let pitchDeg: Double                // up/down tilt
    let faceAreaPct: Float              // face bbox as % of source image area

    enum Quality { case good, fair, poor }

    var quality: Quality {
        if confidence >= 0.80 && abs(yawDeg) < 30 && abs(rollDeg) < 25 { return .good }
        if confidence >= 0.60 { return .fair }   // confidence is the primary gate; angle is a bonus
        return .poor
    }

    var angleDescription: String {
        var parts: [String] = []
        if abs(yawDeg) < 15 { parts.append("frontal") } else if yawDeg < -15 { parts.append("left profile") } else { parts.append("right profile") }
        if abs(pitchDeg) > 20 { parts.append(pitchDeg > 0 ? "looking up" : "looking down") }
        if abs(rollDeg) > 20 { parts.append("tilted") }
        return parts.joined(separator: ", ")
    }
}

/// A reference photo that failed face detection — surfaced to the user.
struct ReferenceLoadFailure: Identifiable, Sendable {
    let id = UUID()
    let filename: String
    let reason: String
}

// MARK: - Clip Result (shown in results table)

struct ClipResult: Identifiable {
    let id = UUID()
    let videoFilename: String
    let videoPath: String
    let videoDuration: Double
    let presenceSecs: Double
    let segmentCount: Int
    let bestDistance: Float
    var clipFiles: [String]
    let outputDir: String

    // MARK: Identity plausibility (POI priors × dossier evidence)
    //
    // Computed AFTER the face-match pipeline by
    // PersonFinderModel.annotateIdentityPlausibility — never in a view
    // body (GH #104 rule). nil ⇒ not evaluated (no priors set, no
    // catalog evidence, or the annotate pass hasn't run yet).
    /// 0.0 = impossible (born after / died before the video's inferred
    /// date); higher = scene cues fit this person better. See
    /// IdentityNarrowing.swift for the scoring doctrine.
    var plausibility: Float?
    /// Human-readable explanation for the score — surfaced as a tooltip
    /// on the results row ("born 1983 — after video date 1981").
    var plausibilityReason: String?

    /// Sort key for the results table: unevaluated rows sort as neutral
    /// (0.5) so they sit between "likely" and "demoted" rows.
    var plausibilitySortKey: Float { plausibility ?? 0.5 }
}

// MARK: - Compiled Output (one per bucket — see docs/guides/compilation-bucketing.md)

struct CompiledOutput: Identifiable, Equatable, Hashable {
    let id = UUID()
    let path: String          // absolute path to the .mp4/.mov on disk
    let label: String         // shortLabel from CompatKey, e.g. "h264_1080p2997_aac48k_2ch"
    let clipCount: Int
    let durationSecs: Double
    let bytesOnDisk: Int64

    static func == (lhs: CompiledOutput, rhs: CompiledOutput) -> Bool {
        lhs.id == rhs.id
    }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - Internal data types

struct pfVideoResult: Sendable {
    let filename: String
    let filePath: String
    let durationSeconds: Double
    let fps: Double
    let totalHits: Int
    let segments: [pfSegment]
    /// Total face observations examined while sampling this video, regardless
    /// of identity match. Kept separate from totalHits so the evaluator can
    /// distinguish "no people" from "people, but not the target person."
    let facesDetected: Int
    /// The wall-clock watchdog ended this scan early — the result is
    /// PARTIAL and must NEVER be cached as complete (codex #290:
    /// pre-flag, a ceiling abort cached a partial no-hit forever).
    /// Retryable: the next run scans the file again.
    var watchdogAborted: Bool = false
    var clipFiles: [String] = []

    init(filename: String, filePath: String, durationSeconds: Double, fps: Double,
         totalHits: Int, segments: [pfSegment], facesDetected: Int = 0,
         watchdogAborted: Bool = false,
         clipFiles: [String] = []) {
        self.filename = filename
        self.filePath = filePath
        self.durationSeconds = durationSeconds
        self.fps = fps
        self.totalHits = totalHits
        self.segments = segments
        self.facesDetected = facesDetected
        self.watchdogAborted = watchdogAborted
        self.clipFiles = clipFiles
    }

    nonisolated var totalPresenceSecs: Double { segments.map { $0.endSecs - $0.startSecs }.reduce(0, +) }
}

struct pfSegment: Sendable {
    var startSecs: Double
    var endSecs: Double
    var bestDistance: Float
    var avgDistance: Float
    var duration: Double { endSecs - startSecs }
}
