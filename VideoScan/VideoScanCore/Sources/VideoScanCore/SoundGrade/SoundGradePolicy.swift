// SoundGradePolicy.swift (VideoScanCore)
// ONE SENTENCE: every number the Sound Quality grade is judged by — and the
// few the spectrum trackers measure by — in one versioned value, so a change
// of policy is data and a stored grade can be told from a current one.
//
// Design: docs/design/sound_grade.md §4 (the rules table). These are FIRST
// values, to be tuned on real files Rick names (§10) before the background
// pass grades the corpus.
//
// VERSIONING (the AVSyncPolicy pattern): `version` names the DEFAULT values.
// SoundGradePolicyTests pins every default to the version, so changing a
// default — or adding a field — without bumping the version is a red test.
// `identity` is what a stored grade is keyed by: "v1" for the current
// defaults, otherwise the version plus every value.
//
// ONE TABLE (`fields`): each threshold is a property AND one row of `fields`
// (name + key path). Decoding, encoding and `identity` all walk that table,
// so a field cannot be in one and missing from another. Decoding tolerates
// an absent key (it keeps the default): a policy written before a field
// existed still loads (the concern GH #542 raises for AVSyncPolicy).
//
// (For Rick: a key path ≈ a C++ pointer-to-member, `&Policy::clipMinor`;
// the table is an array of {name, pointer-to-member}.)

import Foundation

public struct SoundGradePolicy: Sendable, Equatable, Codable {
    /// Bump when a DEFAULT below changes or a field is added
    /// (SoundGradePolicyTests pins them).
    public static let currentVersion = 1

    public var version: Int = SoundGradePolicy.currentVersion

    // MARK: What counts as sound

    /// A stretch at or above this level (RMS, dBFS) is "sounding": the
    /// programme floor Check Media and the Promote gate already use (−60).
    public var programmeFloorDBFS: Double = -60
    /// Below this a stretch is digital silence: it is not part of the noise
    /// floor estimate (a muted gap is not a quiet background).
    public var digitalSilenceDBFS: Double = -90
    /// Less sounding time than this cannot be graded.
    public var minSoundingSeconds: Double = 1

    // MARK: Clipping (§4: > 0.01 % of sounding seconds minor, > 1 % major)

    public var clipMinorFraction: Double = 0.0001
    public var clipMajorFraction: Double = 0.01

    // MARK: Hum (§4: line ≥ 20 dB over neighbours; within 30 / 12 dB of programme)

    /// The strongest mains line must stand this far over its neighbours.
    public var humLineMinDB: Double = 20
    /// A harmonic counts as part of the hum when it stands this far over
    /// its neighbours; the 1st or 2nd must, or there is no hum.
    public var humHarmonicMinDB: Double = 10
    /// Hum is steady: the line must show in at least this share of the
    /// 2-second hum frames (a bass note comes and goes).
    public var humMinPresence: Double = 0.6
    /// Hum this close to the programme level (dB under it) is minor…
    public var humMinorWithinDB: Double = 30
    /// …and this close is major.
    public var humMajorWithinDB: Double = 12

    // MARK: Noise floor (§4: estimate < 30 dB minor, < 15 dB major)

    /// The share of frames taken as "the quietest" and "the loudest".
    public var noisePercentile: Double = 0.10
    public var noiseMinorSNRDB: Double = 30
    public var noiseMajorSNRDB: Double = 15
    /// The quiet frames must be at least this flat (0…1) to be called noise:
    /// hiss is flat; a held chord or room tone is not (design §2).
    public var noiseMinFlatness: Double = 0.4
    /// A noise floor needs a programme above it. When the LOUD frames are
    /// at least this flat the sound itself is noise (rain, surf, applause,
    /// wind) and there is no noise-floor finding. Measured on the synthetic
    /// fixtures: speech peaks over hiss read 0.07–0.34 (hiss 35 … 0 dB under
    /// them), steady pink noise 0.76, white 0.95.
    public var noiseMaxLoudFlatness: Double = 0.6

    // MARK: Garbage / screech (§4: ≥ 2 s, or > 5 % of sounding time — major)

    /// A frame at or above this level (RMS, dBFS) is loud… (wrongly decoded
    /// PCM sits near full scale: uniform random samples read −4.8 dBFS. At
    /// the first value, −20, steady white noise at −15 dBFS — loud rain —
    /// read "Loud harsh noise for 30 s".)
    public var garbageLoudDBFS: Double = -9
    /// …and is garbage when its spectrum (300 Hz–4 kHz) is at least this flat…
    public var garbageFlatness: Double = 0.85
    /// …or at least this share of its energy lies above `garbageHighBandHz`.
    public var garbageHighBandFraction: Double = 0.5
    public var garbageHighBandHz: Double = 8_000
    /// A run shorter than this is a transient (a sibilant, a cymbal hit), not garbage.
    public var garbageMinRunSeconds: Double = 0.5
    public var garbageMajorSeconds: Double = 2
    public var garbageMajorFraction: Double = 0.05
    /// A loud, flat or top-heavy stretch is garbage only when it also stands
    /// out of the file: its level is at least this far (dB) over the file's
    /// own median frame level…
    public var garbageOverMedianDB: Double = 10
    /// …or it is at or above this level (RMS, dBFS): near full scale, where
    /// no programme sits for seconds at a time.
    public var garbageFullScaleDBFS: Double = -6

    // MARK: Crackle (§4: > 5 clicks a minute minor, > 60 major)

    public var crackleMinorPerMinute: Double = 5
    public var crackleMajorPerMinute: Double = 60

    // MARK: Dropouts, repeated blocks, timing jumps (§4: any minor; > 1 a minute or one ≥ 2 s major)

    public var breakMajorPerMinute: Double = 1
    public var breakMajorSeconds: Double = 2

    // MARK: The sound stops / one side stops (§4: quiet stretches ≥ 10 s — up to 2 % of the file a
    // shown fact, over 2 % minor, over 50 % major; Rick 2026-11-29: brief silence is tolerated)

    /// A quiet stretch at least this long is a finding. The continuity
    /// pass's own rule (QuietStretchTracker.minimumSeconds, 10 s) — the
    /// grader does not re-detect, so a lower number here finds nothing more.
    public var quietStretchMinSeconds: Double = 10
    /// Every channel quiet for more than this share of the file's length in
    /// all: minor. At or under it (72 s in an hour) the stretches are a
    /// shown fact and the grade is unaffected.
    public var soundStopsMinorFraction: Double = 0.02
    /// …and for more than this share: major.
    public var soundStopsMajorFraction: Double = 0.5
    /// One side quiet (the other carrying on) for more than this share: minor…
    public var oneSideStopsMinorFraction: Double = 0.02
    /// …and for more than this share: major.
    public var oneSideStopsMajorFraction: Double = 0.5

    // MARK: Balance (§4: sides differ 6–12 dB minor; beyond, or one side dead, major)

    public var balanceMinorDB: Double = 6
    public var balanceMajorDB: Double = 12

    // MARK: DC offset (§4: > 1 % of full scale minor, > 5 % major)

    public var dcMinorFraction: Double = 0.01
    public var dcMajorFraction: Double = 0.05

    // MARK: Very quiet (§4: integrated < −36 LUFS minor, < −50 major)

    public var quietMinorLUFS: Double = -36
    public var quietMajorLUFS: Double = -50

    // MARK: Over full scale (§4: true peak > 0 dBTP minor)

    public var truePeakMinorDBTP: Double = 0

    // MARK: Narrow bandwidth (§4: nothing above 5 kHz minor)

    /// "Nothing above f": the energy above f is this many dB under the total.
    public var bandwidthNegligibleDB: Double = 50
    public var narrowBandwidthHz: Double = 5_000

    // MARK: Facts, not faults

    /// Two channels that are not sample-identical but correlate at least
    /// this much are mono in stereo (an analog mono tape captured on two
    /// inputs) — a shown fact, never a finding.
    public var monoCorrelation: Double = 0.98

    public init() {}
    public static let `default` = SoundGradePolicy()

    // MARK: The one table

    /// A threshold by name (≈ C++: {const char*, double Policy::*}).
    typealias Field = (name: String, path: WritableKeyPath<SoundGradePolicy, Double> & Sendable)

    /// Every threshold, once, in a fixed order — `identity` spells the values
    /// out in this order, so only ever APPEND (with a version bump).
    static let fields: [Field] = [
        ("programmeFloorDBFS", \.programmeFloorDBFS), ("digitalSilenceDBFS", \.digitalSilenceDBFS),
        ("minSoundingSeconds", \.minSoundingSeconds),
        ("clipMinorFraction", \.clipMinorFraction), ("clipMajorFraction", \.clipMajorFraction),
        ("humLineMinDB", \.humLineMinDB), ("humHarmonicMinDB", \.humHarmonicMinDB),
        ("humMinPresence", \.humMinPresence), ("humMinorWithinDB", \.humMinorWithinDB),
        ("humMajorWithinDB", \.humMajorWithinDB),
        ("noisePercentile", \.noisePercentile), ("noiseMinorSNRDB", \.noiseMinorSNRDB),
        ("noiseMajorSNRDB", \.noiseMajorSNRDB), ("noiseMinFlatness", \.noiseMinFlatness),
        ("garbageLoudDBFS", \.garbageLoudDBFS), ("garbageFlatness", \.garbageFlatness),
        ("garbageHighBandFraction", \.garbageHighBandFraction), ("garbageHighBandHz", \.garbageHighBandHz),
        ("garbageMinRunSeconds", \.garbageMinRunSeconds), ("garbageMajorSeconds", \.garbageMajorSeconds),
        ("garbageMajorFraction", \.garbageMajorFraction),
        ("crackleMinorPerMinute", \.crackleMinorPerMinute), ("crackleMajorPerMinute", \.crackleMajorPerMinute),
        ("breakMajorPerMinute", \.breakMajorPerMinute), ("breakMajorSeconds", \.breakMajorSeconds),
        ("balanceMinorDB", \.balanceMinorDB), ("balanceMajorDB", \.balanceMajorDB),
        ("dcMinorFraction", \.dcMinorFraction), ("dcMajorFraction", \.dcMajorFraction),
        ("quietMinorLUFS", \.quietMinorLUFS), ("quietMajorLUFS", \.quietMajorLUFS),
        ("truePeakMinorDBTP", \.truePeakMinorDBTP),
        ("bandwidthNegligibleDB", \.bandwidthNegligibleDB), ("narrowBandwidthHz", \.narrowBandwidthHz),
        ("monoCorrelation", \.monoCorrelation),
        // Added by the stage-1 review (R1), before anything was stored:
        ("noiseMaxLoudFlatness", \.noiseMaxLoudFlatness),
        ("garbageOverMedianDB", \.garbageOverMedianDB), ("garbageFullScaleDBFS", \.garbageFullScaleDBFS),
        // Added by the second review (sound that stops), still before anything was stored:
        ("quietStretchMinSeconds", \.quietStretchMinSeconds),
        ("soundStopsMinorFraction", \.soundStopsMinorFraction),
        ("soundStopsMajorFraction", \.soundStopsMajorFraction),
        ("oneSideStopsMinorFraction", \.oneSideStopsMinorFraction),
        ("oneSideStopsMajorFraction", \.oneSideStopsMajorFraction),
    ]

    /// What a stored grade is keyed by: "v1" for the current defaults,
    /// otherwise "v<version>~" followed by every value in table order — a
    /// tuned policy has its own key. Default values under ANOTHER version
    /// number are spelled out too: this build cannot know that version's
    /// defaults, so it never lets them pass for them.
    public var identity: String {
        if self == SoundGradePolicy.default { return "v\(version)" }
        return "v\(version)~" + Self.fields.map { String(self[keyPath: $0.path]) }.joined(separator: ",")
    }

    // MARK: JSON (walks the table; an absent key keeps the default)

    /// A coding key made from a field's name (≈ a string map key).
    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if let stored = try container.decodeIfPresent(Int.self, forKey: Key("version")) { version = stored }
        for field in Self.fields {
            if let value = try container.decodeIfPresent(Double.self, forKey: Key(field.name)) {
                self[keyPath: field.path] = value
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(version, forKey: Key("version"))
        for field in Self.fields { try container.encode(self[keyPath: field.path], forKey: Key(field.name)) }
    }
}
