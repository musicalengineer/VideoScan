// SoundMeasurements.swift (VideoScanCore)
// ONE SENTENCE: every number one decode of a file's sound yields — the facts
// the grader judges, with no judgement in them.
//
// Design: docs/design/sound_grade.md §2–§3. Who fills what (stage 2):
//   * the app's continuity pass (SoundContinuity.swift / SoundLevels.swift):
//     dropouts, repeated blocks, timing jumps (with their total), clicks
//     (MediaEventLog → SoundEvents), quiet stretches — every channel, and one side while the
//     other carries on (QuietLog → SoundQuietStretches) — clipping, DC
//     offset, channel relation, EBU R128 loudness and true peak;
//   * the probe: how many sound tracks the file holds (one is decoded), and
//     whether the container's timestamps are exact enough to judge timing by;
//   * SoundSpectrum, riding the same decode: per-channel RMS and peak,
//     sounding time, hum, noise floor, garbage, bandwidth.
// Nothing here opens a file: it is a plain value (≈ a C++ POD of results).
//
// STORED AS JSON (inside SoundGradeReport). The rule for a later version:
// a field ADDED after analyzer v1 is Optional (or decoded with a default),
// so a row an older analyzer wrote still decodes and can be shown as "from
// an earlier analyzer" (design §6). JSON cannot hold ±infinity or NaN, so
// every level here is finite: `SoundDB.floor` (−150 dBFS) stands for digital
// silence.

import Foundation

/// dB helpers shared by the trackers and the grader.
public enum SoundDB {
    /// The level that stands for digital silence (JSON has no −infinity).
    public static let floor: Double = -150

    /// 10·log10 of a mean-square (power) value, floored.
    public static func fromPower(_ power: Double) -> Double {
        guard power > 0, power.isFinite else { return floor }
        return max(floor, 10 * log10(power))
    }

    /// 20·log10 of an amplitude, floored.
    public static func fromAmplitude(_ amplitude: Double) -> Double {
        guard amplitude > 0, amplitude.isFinite else { return floor }
        return max(floor, 20 * log10(amplitude))
    }
}

/// Double → Int that cannot trap. Swift's `Int(x)` is a runtime trap — the
/// process dies — when x is NaN, infinite or outside Int's range (≈ C++:
/// undefined behaviour on the same cast, made a guaranteed abort). A stored
/// number or a policy value can be any of those, so every such conversion in
/// this module goes through here.
public enum SoundNumber {
    /// The widest span used: every Double inside it converts exactly.
    static let widest = -0x1p62...0x1p62

    /// `value` truncated toward zero and held inside `range`; `fallback`
    /// when it is not a number.
    public static func int(_ value: Double, in range: ClosedRange<Int>, else fallback: Int) -> Int {
        guard !value.isNaN else { return fallback }
        let low = max(Double(range.lowerBound), widest.lowerBound), high = min(Double(range.upperBound), widest.upperBound)
        return min(max(Int(min(max(value, low), high)), range.lowerBound), range.upperBound)
    }
}

/// One channel's levels over the whole stream.
public struct SoundChannelLevel: Codable, Sendable, Equatable {
    /// RMS level, dBFS (a full-scale sine reads −3.01).
    public var rmsDBFS: Double
    /// Highest sample magnitude, dBFS.
    public var peakDBFS: Double
    /// Mean of the samples as a fraction of full scale (signed).
    public var dcOffset: Double

    public init(rmsDBFS: Double, peakDBFS: Double, dcOffset: Double = 0) {
        self.rmsDBFS = rmsDBFS
        self.peakDBFS = peakDBFS
        self.dcOffset = dcOffset
    }
}

/// How the first two channels relate (the app's ChannelRelation.Kind).
public enum SoundChannelRelation: String, Codable, Sendable, CaseIterable {
    /// Sample-identical: mono stored as stereo (dual mono).
    case identical
    /// One is the other upside down: mono playback cancels.
    case inverted
    case independent
    /// One channel, or too little sound to say.
    case notEnough

    /// A relation a newer analyzer wrote (say "midSide") reads as
    /// `.notEnough` — "cannot say" — instead of failing the whole stored
    /// row: no rule and no fact is drawn from `.notEnough`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SoundChannelRelation(rawValue: raw) ?? .notEnough
    }
}

/// A counted kind of event: how many, the longest, and the first few times
/// (the app's MediaEventLog plus a longest length).
public struct SoundEvents: Codable, Sendable, Equatable {
    public var count: Int
    /// The longest single event, seconds (0 where a kind has no length).
    public var longestSeconds: Double
    /// When the first few happened (seconds from the start).
    public var firstSeconds: [Double]

    public init(count: Int = 0, longestSeconds: Double = 0, firstSeconds: [Double] = []) {
        self.count = count
        self.longestSeconds = longestSeconds
        self.firstSeconds = firstSeconds
    }
}

/// Stretches where the sound stays under the programme floor for long
/// enough to be heard as "the sound stopped" (the continuity pass's
/// QuietStretchTracker: 10 s or more under −60 dBFS). Used twice: for every
/// channel quiet together, and per channel for one side quiet while another
/// carries sound. The grader judges these numbers; it never re-detects.
public struct SoundQuietStretches: Codable, Sendable, Equatable {
    public var count: Int
    /// All stretches together, seconds.
    public var totalSeconds: Double
    public var longestSeconds: Double
    /// When the longest one began.
    public var longestStartSeconds: Double
    /// When the first few began (seconds from the start).
    public var firstStartSeconds: [Double]

    public init(count: Int = 0, totalSeconds: Double = 0, longestSeconds: Double = 0,
                longestStartSeconds: Double = 0, firstStartSeconds: [Double] = []) {
        self.count = count
        self.totalSeconds = totalSeconds
        self.longestSeconds = longestSeconds
        self.longestStartSeconds = longestStartSeconds
        self.firstStartSeconds = firstStartSeconds
    }
}

// MARK: - Spectrum results (SoundSpectrum fills these)

/// Mains hum: the better of the 50 Hz and 60 Hz families.
public struct SoundHum: Codable, Sendable, Equatable {
    /// The channel it was strongest on (0-based).
    public var channel: Int
    /// 50 or 60.
    public var mainsHz: Int
    /// The strongest hum line over its neighbouring bins, dB.
    public var lineDB: Double
    /// The hum's own level (its standing harmonics together), dBFS.
    public var levelDBFS: Double
    /// How far under the programme level the hum sits, dB (0 = the hum IS the sound).
    public var underProgrammeDB: Double
    /// How many of the six harmonics stand over their neighbours.
    public var harmonics: Int
    /// The share of 2-second hum frames the line shows in (steadiness), 0…1.
    public var presentFraction: Double

    public init(channel: Int, mainsHz: Int, lineDB: Double, levelDBFS: Double, underProgrammeDB: Double,
                harmonics: Int, presentFraction: Double) {
        self.channel = channel
        self.mainsHz = mainsHz
        self.lineDB = lineDB
        self.levelDBFS = levelDBFS
        self.underProgrammeDB = underProgrammeDB
        self.harmonics = harmonics
        self.presentFraction = presentFraction
    }
}

/// The noise floor: the quietest frames against the loudest.
public struct SoundNoiseFloor: Codable, Sendable, Equatable {
    public var channel: Int
    /// Mean level of the quietest share of frames, dBFS.
    public var quietLevelDBFS: Double
    /// Mean level of the loudest share of frames, dBFS.
    public var loudLevelDBFS: Double
    /// loud − quiet: a signal-to-noise estimate needing no reference, dB.
    public var snrDB: Double
    /// Spectral flatness (0…1) of the quiet frames: hiss ≈ 1, tones ≈ 0.
    public var quietFlatness: Double
    /// Spectral flatness (0…1) of the LOUD frames. A noise floor needs a
    /// programme above it: when the loudest frames are noise-like too, the
    /// sound IS the noise (rain, surf, applause, wind) and the estimate
    /// above says nothing about a floor. Optional: added after the first
    /// rows' shape (nil = not recorded; the estimate is judged without it).
    public var loudFlatness: Double?

    public init(channel: Int, quietLevelDBFS: Double, loudLevelDBFS: Double, snrDB: Double, quietFlatness: Double,
                loudFlatness: Double? = nil) {
        self.channel = channel
        self.quietLevelDBFS = quietLevelDBFS
        self.loudLevelDBFS = loudLevelDBFS
        self.snrDB = snrDB
        self.quietFlatness = quietFlatness
        self.loudFlatness = loudFlatness
    }
}

/// Loud frames that are spectrally flat or top-heavy, in runs.
public struct SoundGarbage: Codable, Sendable, Equatable {
    public var channel: Int
    /// All runs together, seconds.
    public var totalSeconds: Double
    public var longestSeconds: Double
    public var longestStartSeconds: Double
    public var runs: Int
    /// When the first few runs began.
    public var firstStartSeconds: [Double]

    public init(channel: Int = 0, totalSeconds: Double = 0, longestSeconds: Double = 0,
                longestStartSeconds: Double = 0, runs: Int = 0, firstStartSeconds: [Double] = []) {
        self.channel = channel
        self.totalSeconds = totalSeconds
        self.longestSeconds = longestSeconds
        self.longestStartSeconds = longestStartSeconds
        self.runs = runs
        self.firstStartSeconds = firstStartSeconds
    }
}

/// Where the sound's energy stops.
public struct SoundBandwidth: Codable, Sendable, Equatable {
    public var channel: Int
    /// 99 % of the energy lies below this, Hz.
    public var rolloff99Hz: Double
    /// The hard ceiling: the energy above this is negligible, Hz.
    public var ceilingHz: Double

    public init(channel: Int, rolloff99Hz: Double, ceilingHz: Double) {
        self.channel = channel
        self.rolloff99Hz = rolloff99Hz
        self.ceilingHz = ceilingHz
    }
}

/// What SoundSpectrum read from one stream. Each fact names the channel it
/// was worst on; nil means it could not be measured (too little sound).
public struct SoundSpectrumResult: Codable, Sendable, Equatable {
    /// The time the frames cover, seconds.
    public var analyzedSeconds: Double
    /// The time some channel was at or above the programme floor, seconds.
    public var soundingSeconds: Double
    /// RMS and peak per channel over the whole stream (dcOffset is not measured here: 0).
    public var channels: [SoundChannelLevel]
    public var hum: SoundHum?
    public var noise: SoundNoiseFloor?
    public var garbage: SoundGarbage
    public var bandwidth: SoundBandwidth?

    public init(analyzedSeconds: Double = 0, soundingSeconds: Double = 0, channels: [SoundChannelLevel] = [],
                hum: SoundHum? = nil, noise: SoundNoiseFloor? = nil, garbage: SoundGarbage = SoundGarbage(),
                bandwidth: SoundBandwidth? = nil) {
        self.analyzedSeconds = analyzedSeconds
        self.soundingSeconds = soundingSeconds
        self.channels = channels
        self.hum = hum
        self.noise = noise
        self.garbage = garbage
        self.bandwidth = bandwidth
    }
}

// MARK: - All of one decode

public struct SoundMeasurements: Codable, Sendable, Equatable {
    /// False: the file has no sound track (not analyzed at all).
    public var hasSound: Bool
    /// True: the decode stopped before the end, or the sound changed shape
    /// partway (#470, #515) — the numbers cover only part of the file.
    public var decodeStoppedEarly: Bool
    public var durationSeconds: Double
    /// The time some channel was at or above the programme floor.
    public var soundingSeconds: Double
    public var channelCount: Int
    public var sampleRate: Int
    /// Per channel: RMS, peak, DC offset.
    public var channels: [SoundChannelLevel]
    /// EBU R128 integrated loudness, LUFS; nil when not measured.
    public var integratedLUFS: Double?
    /// True peak, dBTP; nil when not measured.
    public var truePeakDBTP: Double?
    /// Time spent in clipped runs (≥ 3 samples pinned at full scale), seconds.
    public var clippedSeconds: Double
    /// The clipped runs: count and first times.
    public var clipping: SoundEvents
    public var relation: SoundChannelRelation
    /// Correlation of the first two channels (−1…1); nil for mono.
    public var correlation: Double?
    public var dropouts: SoundEvents
    public var repeatedBlocks: SoundEvents
    public var timingJumps: SoundEvents
    public var clicks: SoundEvents
    /// nil when the spectrum trackers did not run.
    public var spectrum: SoundSpectrumResult?
    // Added after the first rows' shape — each decodes to its default when
    // the key is absent (see `init(from:)`), so an older row still loads.
    /// Stretches where EVERY channel was quiet: the sound stops.
    public var quietStretches: SoundQuietStretches
    /// Per channel: stretches where it was quiet while another channel
    /// carried sound. Empty when not measured; an all-zero entry for a
    /// channel with no such stretch (or one that never sounds at all — that
    /// is the balance rule's finding).
    public var oneSidedQuiet: [SoundQuietStretches]
    /// Passages of exact digital silence of 2 s or more on every channel
    /// (often a deliberate gap in an edit). A number only: no rule reads it.
    public var silentPassages: Int
    /// How many sound tracks the file holds. Only the FIRST is decoded, so
    /// every number here is about track 1; more than one is a shown fact.
    public var soundTrackCount: Int
    /// False: the container's packet timestamps are inexact by design (ASF /
    /// WMV, RealMedia — they jitter by more than the continuity pass's 2 ms
    /// slack), so a "timing jump" there is the format, not a fault: timing
    /// jumps are not judged and the report says so. Dropouts and replayed
    /// stretches are read from the samples and are judged all the same.
    /// True in a row written before this field existed.
    public var timingJudged: Bool
    /// Every timing jump's size added up (each taken as a positive length),
    /// seconds. One 21 ms step is nothing; two at every join of a file
    /// assembled by stream-copy concat add up to seconds of drift between
    /// the sound and the picture. nil in a row written before this field
    /// existed: the total was not kept, and nothing is said or judged of it.
    public var timingJumpTotalSeconds: Double?

    public init(hasSound: Bool = true, decodeStoppedEarly: Bool = false, durationSeconds: Double = 0,
                soundingSeconds: Double = 0, channelCount: Int = 0, sampleRate: Int = 0,
                channels: [SoundChannelLevel] = [], integratedLUFS: Double? = nil, truePeakDBTP: Double? = nil,
                clippedSeconds: Double = 0, clipping: SoundEvents = SoundEvents(),
                relation: SoundChannelRelation = .notEnough, correlation: Double? = nil,
                dropouts: SoundEvents = SoundEvents(), repeatedBlocks: SoundEvents = SoundEvents(),
                timingJumps: SoundEvents = SoundEvents(), clicks: SoundEvents = SoundEvents(),
                spectrum: SoundSpectrumResult? = nil, quietStretches: SoundQuietStretches = SoundQuietStretches(),
                oneSidedQuiet: [SoundQuietStretches] = [], silentPassages: Int = 0, soundTrackCount: Int = 1,
                timingJudged: Bool = true, timingJumpTotalSeconds: Double? = nil) {
        self.hasSound = hasSound
        self.decodeStoppedEarly = decodeStoppedEarly
        self.durationSeconds = durationSeconds
        self.soundingSeconds = soundingSeconds
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.channels = channels
        self.integratedLUFS = integratedLUFS
        self.truePeakDBTP = truePeakDBTP
        self.clippedSeconds = clippedSeconds
        self.clipping = clipping
        self.relation = relation
        self.correlation = correlation
        self.dropouts = dropouts
        self.repeatedBlocks = repeatedBlocks
        self.timingJumps = timingJumps
        self.clicks = clicks
        self.spectrum = spectrum
        self.quietStretches = quietStretches
        self.oneSidedQuiet = oneSidedQuiet
        self.silentPassages = silentPassages
        self.soundTrackCount = soundTrackCount
        self.timingJudged = timingJudged
        self.timingJumpTotalSeconds = timingJumpTotalSeconds
    }

    /// Takes what the spectrum trackers measured on the same decode: the
    /// sounding time, each channel's RMS and peak (a DC offset already set
    /// by its own tracker is kept), and the spectrum facts.
    public mutating func adopt(_ result: SoundSpectrumResult) {
        soundingSeconds = result.soundingSeconds
        channels = result.channels.enumerated().map { index, level in
            SoundChannelLevel(rmsDBFS: level.rmsDBFS, peakDBFS: level.peakDBFS,
                              dcOffset: index < channels.count ? channels[index].dcOffset : 0)
        }
        spectrum = result
    }
}

// MARK: - JSON: a key added later may be absent

extension SoundMeasurements {
    /// Hand-written only so that the fields added after the first shape
    /// decode to their defaults from a row that lacks them; encoding stays
    /// the compiler's (every key, by the property's name). (≈ C++: reading a
    /// struct from an older file version and zero-filling the new members.)
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            hasSound: try c.decode(Bool.self, forKey: .hasSound),
            decodeStoppedEarly: try c.decode(Bool.self, forKey: .decodeStoppedEarly),
            durationSeconds: try c.decode(Double.self, forKey: .durationSeconds),
            soundingSeconds: try c.decode(Double.self, forKey: .soundingSeconds),
            channelCount: try c.decode(Int.self, forKey: .channelCount),
            sampleRate: try c.decode(Int.self, forKey: .sampleRate),
            channels: try c.decode([SoundChannelLevel].self, forKey: .channels),
            integratedLUFS: try c.decodeIfPresent(Double.self, forKey: .integratedLUFS),
            truePeakDBTP: try c.decodeIfPresent(Double.self, forKey: .truePeakDBTP),
            clippedSeconds: try c.decode(Double.self, forKey: .clippedSeconds),
            clipping: try c.decode(SoundEvents.self, forKey: .clipping),
            relation: try c.decode(SoundChannelRelation.self, forKey: .relation),
            correlation: try c.decodeIfPresent(Double.self, forKey: .correlation),
            dropouts: try c.decode(SoundEvents.self, forKey: .dropouts),
            repeatedBlocks: try c.decode(SoundEvents.self, forKey: .repeatedBlocks),
            timingJumps: try c.decode(SoundEvents.self, forKey: .timingJumps),
            clicks: try c.decode(SoundEvents.self, forKey: .clicks),
            spectrum: try c.decodeIfPresent(SoundSpectrumResult.self, forKey: .spectrum))
        try decodeLaterFields(from: c)
    }

    /// The fields added after the first shape: absent → the default.
    private mutating func decodeLaterFields(from c: KeyedDecodingContainer<CodingKeys>) throws {
        if let stored = try c.decodeIfPresent(SoundQuietStretches.self, forKey: .quietStretches) { quietStretches = stored }
        if let stored = try c.decodeIfPresent([SoundQuietStretches].self, forKey: .oneSidedQuiet) { oneSidedQuiet = stored }
        if let stored = try c.decodeIfPresent(Int.self, forKey: .silentPassages) { silentPassages = stored }
        if let stored = try c.decodeIfPresent(Int.self, forKey: .soundTrackCount) { soundTrackCount = stored }
        if let stored = try c.decodeIfPresent(Bool.self, forKey: .timingJudged) { timingJudged = stored }
        timingJumpTotalSeconds = try c.decodeIfPresent(Double.self, forKey: .timingJumpTotalSeconds)
    }
}
