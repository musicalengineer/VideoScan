// SoundGradePolicy.swift (VideoScanCore)
// ONE SENTENCE: every number the Sound Quality grade is judged by — and the
// few the spectrum trackers measure by — in one versioned value, so a change
// of policy is data and a stored grade can be told from a current one.
//
// Design: docs/design/sound_grade.md §4 (the rules table).
//
// POLICY v3 (2026-11-30) — PRELIMINARY. v1 was first values. The first
// corpus survey (4,241 real family files, read-only) marked 70 % of them
// down, because several v1 rules fired on ordinary home-video sound: a
// loudness number alone, decoder overshoot under 1 dB, a few clipped
// milliseconds, a "noise floor" read from clips too short to hold one, a
// single 33 ms dropout. v2 retuned those rules from the surveyed numbers.
// v3 is v2 plus two lines found by checking v2's regrade by hand: "more than
// one break a minute" is major only from five breaks up (two short dropouts
// in a 3-second clip read major), and timing jumps that add up to a second
// are major whatever their count (a stream-copy concat leaves about 43 ms
// of extra sound at every join). It is still NOT calibrated against Rick's
// ears (§10): no grade here has been checked against a file he knows to be
// bad.
//
// VERSIONING (the AVSyncPolicy pattern): `version` names the DEFAULT values.
// SoundGradePolicyTests pins every default to the version, so changing a
// default — or adding a field — without bumping the version is a red test.
// `identity` is what a stored grade is keyed by: "v3" for the current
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
    public static let currentVersion = 3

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
    /// Less sounding time than this is graded, but the two rules that need
    /// material to judge by are not applied: the noise floor (a quiet tenth
    /// and a loud tenth of a 15-second clip are a few frames each) and very
    /// quiet (loudness alone is not a fault of a short clip). Survey: the
    /// median clip is 15 s. (v2)
    public var minJudgeSeconds: Double = 30

    // MARK: Clipping (§4: > 0.1 % of sounding seconds minor, > 1 % major)

    /// v2: 0.1 % (v1: 0.01 %, which fired on 258 surveyed files whose 99th
    /// percentile share was 0.05 % — a few clipped milliseconds).
    public var clipMinorFraction: Double = 0.001
    public var clipMajorFraction: Double = 0.01

    // MARK: Hum (§4: line ≥ 20 dB over neighbours; within 30 / 12 dB of programme; 10 s or more analysed)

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
    /// Hum is not judged on less analysed sound than this: a mains line
    /// cannot be resolved (or called steady) in a few seconds. (v2; v1 fired
    /// on 71 surveyed clips under 5 s.)
    public var humMinSeconds: Double = 10

    // MARK: Noise floor (§4: estimate < 20 dB and ≥ 10 dB minor; no major; 30 s of sound or more)

    /// The share of frames taken as "the quietest" and "the loudest".
    public var noisePercentile: Double = 0.10
    /// v2: 20 dB (v1: 30). There is NO major line in v2 (v1: 15 dB): no
    /// example of sound spoiled by hiss has been heard yet, so noise is
    /// minor only for now.
    public var noiseMinorSNRDB: Double = 20
    /// An estimate under this is not a noise floor at all: the loud tenth
    /// and the quiet tenth are this close, so the sound is steady (a tone,
    /// ambience, a music bed) and has no quiet parts to judge a background
    /// by — a shown fact, no finding. (v2)
    public var noiseSteadyRangeDB: Double = 10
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

    // MARK: Dropouts, repeated blocks, timing jumps (§4: two or more AND > 0.2 a minute, or one ≥ 0.5 s,
    // minor; five or more AND > 1 a minute, or one ≥ 2 s, or timing jumps of ≥ 1 s in all, major;
    // anything less a shown fact)

    /// v2 (v1: any break was minor — one 33 ms dropout, or the 5 ms timing
    /// jump of a camera pause point, made a B). Minor needs at least two
    /// AND more than this many a minute…
    public var breakMinorPerMinute: Double = 0.2
    /// …or one at least this long.
    public var breakMinorSeconds: Double = 0.5
    public var breakMajorPerMinute: Double = 1
    public var breakMajorSeconds: Double = 2
    /// v3: "more than `breakMajorPerMinute`" is major only from this many
    /// events up. A file counts as at least one minute, so without a floor
    /// two 89 ms dropouts in a 3-second clip read "more than one a minute"
    /// (major); two to four now fall to the minor rule. One of
    /// `breakMajorSeconds` or longer is major whatever the count.
    public var breakMajorMinCount: Double = 5
    /// v3, timing jumps only: every jump's size added up. At or over this
    /// the sound has drifted far enough against the picture to see (a
    /// stream-copy concat leaves about 43 ms at every join): major whatever
    /// the count. Not judged in a row that kept no total.
    public var timingJumpTotalMajorSeconds: Double = 1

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

    // MARK: Very quiet (§4: integrated < −36 LUFS a shown fact; < −50 LUFS with 30 s of sound minor; no major)

    /// Integrated loudness under this is said ("Quiet: −44.1 LUFS") and the
    /// grade is unaffected. Survey: the corpus median is −33 LUFS and its
    /// 10th percentile −51 — v1's "minor under −36" fired on 1,756 files.
    public var quietFactLUFS: Double = -36
    /// v2: under this AND `minJudgeSeconds` of sound is minor (v1: −36
    /// minor, −50 major). Never major.
    public var quietMinorLUFS: Double = -50

    // MARK: Over full scale (§4: true peak > +1 dBTP minor)

    /// v2: +1 dBTP (v1: 0, which fired on 649 files — the survey's 90th
    /// percentile is +0.1 dBTP: overs under 1 dB are ordinary decoder overshoot).
    public var truePeakMinorDBTP: Double = 1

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
    /// out in this order, so only ever APPEND (with a version bump). (v2
    /// removed two rows and appended six while nothing was stored yet; from
    /// the first stored grade on, append only.)
    static let fields: [Field] = [
        ("programmeFloorDBFS", \.programmeFloorDBFS), ("digitalSilenceDBFS", \.digitalSilenceDBFS),
        ("minSoundingSeconds", \.minSoundingSeconds),
        ("clipMinorFraction", \.clipMinorFraction), ("clipMajorFraction", \.clipMajorFraction),
        ("humLineMinDB", \.humLineMinDB), ("humHarmonicMinDB", \.humHarmonicMinDB),
        ("humMinPresence", \.humMinPresence), ("humMinorWithinDB", \.humMinorWithinDB),
        ("humMajorWithinDB", \.humMajorWithinDB),
        ("noisePercentile", \.noisePercentile), ("noiseMinorSNRDB", \.noiseMinorSNRDB),
        ("noiseMinFlatness", \.noiseMinFlatness),
        ("garbageLoudDBFS", \.garbageLoudDBFS), ("garbageFlatness", \.garbageFlatness),
        ("garbageHighBandFraction", \.garbageHighBandFraction), ("garbageHighBandHz", \.garbageHighBandHz),
        ("garbageMinRunSeconds", \.garbageMinRunSeconds), ("garbageMajorSeconds", \.garbageMajorSeconds),
        ("garbageMajorFraction", \.garbageMajorFraction),
        ("crackleMinorPerMinute", \.crackleMinorPerMinute), ("crackleMajorPerMinute", \.crackleMajorPerMinute),
        ("breakMajorPerMinute", \.breakMajorPerMinute), ("breakMajorSeconds", \.breakMajorSeconds),
        ("balanceMinorDB", \.balanceMinorDB), ("balanceMajorDB", \.balanceMajorDB),
        ("dcMinorFraction", \.dcMinorFraction), ("dcMajorFraction", \.dcMajorFraction),
        ("quietMinorLUFS", \.quietMinorLUFS), ("truePeakMinorDBTP", \.truePeakMinorDBTP),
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
        // Policy v2 (2026-11-30, the first corpus survey), still before anything was stored:
        ("minJudgeSeconds", \.minJudgeSeconds), ("quietFactLUFS", \.quietFactLUFS),
        ("noiseSteadyRangeDB", \.noiseSteadyRangeDB), ("humMinSeconds", \.humMinSeconds),
        ("breakMinorPerMinute", \.breakMinorPerMinute), ("breakMinorSeconds", \.breakMinorSeconds),
        // Policy v3 (2026-11-30, the first regrade checked by hand), still before anything was stored:
        ("breakMajorMinCount", \.breakMajorMinCount),
        ("timingJumpTotalMajorSeconds", \.timingJumpTotalMajorSeconds),
    ]

    /// What a stored grade is keyed by: "v3" for the current defaults,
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
