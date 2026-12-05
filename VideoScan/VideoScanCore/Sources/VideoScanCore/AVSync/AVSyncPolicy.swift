// AVSyncPolicy.swift (VideoScanCore)
// ONE SENTENCE: every number the A/V sync verdict is judged by, in one
// versioned value, so a change of policy is data and a re-measure can tell
// an old verdict from a current one.
//
// Design: docs/design/issues.md §AV-4–§5. Sign convention (§2):
// s > 0 = the sound comes EARLY against the picture, s < 0 = LATE. People
// notice early sound sooner (ITU-R BT.1359: detectable at about +45 / −125 ms),
// so the in-sync band is asymmetric: −60 ms ≤ s ≤ +30 ms.
//
// VERSIONING: `version` names the DEFAULT values. A test pins the defaults to
// the version (AVSyncPolicyTests), so changing a default without bumping the
// version is a red test. `identity` is what a stored result is keyed by: the
// version for the defaults, the version plus every value otherwise — a hand-
// tuned policy never passes for the default one.
//
// (For Rick: a plain struct of named constants ≈ a C++ POD config struct with
// default member initialisers; `Codable` is free serialisation.)

import Foundation

public struct AVSyncPolicy: Sendable, Equatable, Codable {
    /// Bump when a DEFAULT below changes (AVSyncPolicyTests pins them).
    /// 2 (2026-11-28, GH #539): the scatter bounds below.
    public static let currentVersion = 2

    public var version: Int = AVSyncPolicy.currentVersion

    // MARK: Verdict thresholds (§4)

    /// Sound may come at most this early (s ≤ +earlyLimitMs) and still be in sync.
    public var earlyLimitMs: Double = 30
    /// Sound may come at most this late (s ≥ −lateLimitMs) and still be in sync.
    public var lateLimitMs: Double = 60
    /// A steady change of the shift across the file at or above this is drift.
    public var maxDriftMs: Double = 20
    /// Fewer measured windows than this → could not measure.
    public var minMeasuredWindows: Int = 3
    /// Less than this fraction of the windows measured → could not measure.
    public var minMeasuredFraction: Double = 0.30

    // MARK: Windows and search (§5)

    /// The correlation grid (seconds). 5 ms = 200 Hz.
    public var gridSeconds: Double = 0.005
    public var windowSeconds: Double = 20
    public var hopSeconds: Double = 10
    /// The sound search around the coarse (fingerprint) offset, ± ms.
    public var soundSearchMs: Double = 250
    /// The picture search around the window's sound lag, ± ms: the largest
    /// sound-vs-picture shift this can measure. Wider than the sound search
    /// because the coarse offset comes from the sound alone.
    public var pictureSearchMs: Double = 1_000
    /// The sound correlation is computed this far (± ms) so a repeat beyond
    /// the sound search — a metronome's beat every 500 ms — is seen and the
    /// window called ambiguous; the peak itself must still lie within
    /// `soundSearchMs`.
    public var soundAmbiguitySearchMs: Double = 1_000

    // MARK: Confidence (§5.4)

    /// A correlation peak below this (normalised, 0…1) is not a measurement.
    public var minPeak: Double = 0.30
    /// The best peak outside the main lobe ÷ the main peak above this is
    /// ambiguous (a repeating beat, a regular pattern of movement).
    public var maxSecondPeakRatio: Double = 0.80
    /// A window whose sound onset energy is below this carries no usable
    /// sound (silence or a steady tone). Units: mean onset strength per grid
    /// step, in log10-power steps (see AVSyncSignals.onsetEnvelope).
    public var minSoundActivity: Double = 0.002
    /// A window whose picture changes less than this carries no usable
    /// movement. Units: mean absolute grey-level change per second on the
    /// 32×18 thumbnail (0…255 per frame, divided by the frame interval).
    public var minPictureActivity: Double = 2.0

    // MARK: Across windows (§5.5)

    /// A window further than this many robust standard deviations from the
    /// median shift (and more than `outlierFloorMs` away) is set aside.
    public var outlierSigmas: Double = 4
    public var outlierFloorMs: Double = 20
    /// The windows agree when the robust spread (1.4826 × MAD) of their
    /// shifts around the verdict's model — one level (offset), a line
    /// (drift), two levels (jump) — is at most this; otherwise "the windows
    /// disagree" (review F1: a scatter is not "the same through the whole file").
    public var maxWindowSpreadMs: Double = 15
    /// A step is a jump only when larger than this many times the window
    /// jitter, larger than `minJumpMs`, and held for `jumpHoldWindows` on
    /// each side.
    public var jumpJitterFactor: Double = 2
    public var minJumpMs: Double = 20
    public var jumpHoldWindows: Int = 3

    // MARK: Scatter (GH #539)

    /// A window beyond the band may still be scatter when within this of the
    /// in-band windows' level — half a frame at 25 fps, the interpolation
    /// error #539 measured (15.5 ms).
    public var scatterAllowanceMs: Double = 20
    /// Scatter may be at most this share of the measured windows…
    public var maxScatterFraction: Double = 0.10
    /// …and at least one window when fewer than this many were measured.
    public var scatterSmallFileWindows: Int = 10

    public init() {}
    public static let `default` = AVSyncPolicy()

    /// Decoding by hand (GH #542): the synthesized decoder throws keyNotFound
    /// for a key the file does not have, so a policy saved before a field
    /// existed would not load. The rules of this one door (review 2026-12-04):
    ///   - a key the file does not have keeps the default declared above;
    ///   - a key that is present must hold a usable number: the wrong type or
    ///     `null` throws (never defaulted), and so does a value the analyzer
    ///     cannot run with — see `unusable` (a zero grid would trap there);
    ///   - a file from an OLDER version, once filled in with today's fields,
    ///     IS today's version: `version` becomes `currentVersion`, so its
    ///     identity is "v2" or "v2~values" — never "v1", the key of results
    ///     judged before those fields existed;
    ///   - a file from a NEWER version throws: its fields are not known here
    ///     and this build's defaults must not be labelled with its number;
    ///   - an unknown key is ignored.
    /// Encoding stays synthesized. A NEW FIELD NEEDS A LINE HERE (and a row in
    /// `unusable`) — AVSyncPolicyTests (everyFieldRoundTrips,
    /// anyMissingKeyTakesItsDefault) is red without it. The alternative that
    /// cannot drift — overlay the file on the encoded default and decode with
    /// the synthesized decoder — needs a second type with the same 25 fields
    /// (a type with its own init(from:) has no synthesized one), so the list
    /// lives here once, under those two tests.
    ///
    /// (For Rick: ≈ a C++ deserialiser that starts from the default-constructed
    /// struct, overwrites only the members the file names, then range-checks.)
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // `contains` then `decode`, not decodeIfPresent: that reads null as absent.
        func int(_ key: CodingKeys, _ fallback: Int) throws -> Int {
            c.contains(key) ? try c.decode(Int.self, forKey: key) : fallback
        }
        func number(_ key: CodingKeys, _ fallback: Double) throws -> Double {
            c.contains(key) ? try c.decode(Double.self, forKey: key) : fallback
        }
        func refuse(_ why: String) -> DecodingError {
            .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "AVSyncPolicy: " + why))
        }
        let d = AVSyncPolicy()
        let written = try int(.version, d.version)
        guard written <= AVSyncPolicy.currentVersion else {
            throw refuse("version \(written) is newer than this build's \(AVSyncPolicy.currentVersion)")
        }
        version = AVSyncPolicy.currentVersion
        earlyLimitMs = try number(.earlyLimitMs, d.earlyLimitMs)
        lateLimitMs = try number(.lateLimitMs, d.lateLimitMs)
        maxDriftMs = try number(.maxDriftMs, d.maxDriftMs)
        minMeasuredWindows = try int(.minMeasuredWindows, d.minMeasuredWindows)
        minMeasuredFraction = try number(.minMeasuredFraction, d.minMeasuredFraction)
        gridSeconds = try number(.gridSeconds, d.gridSeconds)
        windowSeconds = try number(.windowSeconds, d.windowSeconds)
        hopSeconds = try number(.hopSeconds, d.hopSeconds)
        soundSearchMs = try number(.soundSearchMs, d.soundSearchMs)
        pictureSearchMs = try number(.pictureSearchMs, d.pictureSearchMs)
        soundAmbiguitySearchMs = try number(.soundAmbiguitySearchMs, d.soundAmbiguitySearchMs)
        minPeak = try number(.minPeak, d.minPeak)
        maxSecondPeakRatio = try number(.maxSecondPeakRatio, d.maxSecondPeakRatio)
        minSoundActivity = try number(.minSoundActivity, d.minSoundActivity)
        minPictureActivity = try number(.minPictureActivity, d.minPictureActivity)
        outlierSigmas = try number(.outlierSigmas, d.outlierSigmas)
        outlierFloorMs = try number(.outlierFloorMs, d.outlierFloorMs)
        maxWindowSpreadMs = try number(.maxWindowSpreadMs, d.maxWindowSpreadMs)
        jumpJitterFactor = try number(.jumpJitterFactor, d.jumpJitterFactor)
        minJumpMs = try number(.minJumpMs, d.minJumpMs)
        jumpHoldWindows = try int(.jumpHoldWindows, d.jumpHoldWindows)
        scatterAllowanceMs = try number(.scatterAllowanceMs, d.scatterAllowanceMs)
        maxScatterFraction = try number(.maxScatterFraction, d.maxScatterFraction)
        scatterSmallFileWindows = try int(.scatterSmallFileWindows, d.scatterSmallFileWindows)
        if let why = unusable { throw refuse(why) }
    }

    /// Why the analyzer cannot run with these values, or nil. Checked where a
    /// policy comes in from a file; the limits are arithmetic, not taste: a
    /// length or a count below zero, a fraction outside 0…1, a number that is
    /// not finite, a grid, window or hop of zero, a window shorter than one
    /// grid step, or so many grid steps that the count does not fit an Int32
    /// (AVSyncAnalyzer turns seconds ÷ grid into array lengths).
    var unusable: String? {
        let atLeastZero: [(String, Double)] = [
            ("earlyLimitMs", earlyLimitMs), ("lateLimitMs", lateLimitMs), ("maxDriftMs", maxDriftMs),
            ("minMeasuredWindows", Double(minMeasuredWindows)), ("soundSearchMs", soundSearchMs),
            ("pictureSearchMs", pictureSearchMs), ("soundAmbiguitySearchMs", soundAmbiguitySearchMs),
            ("minSoundActivity", minSoundActivity), ("minPictureActivity", minPictureActivity),
            ("outlierSigmas", outlierSigmas), ("outlierFloorMs", outlierFloorMs),
            ("maxWindowSpreadMs", maxWindowSpreadMs), ("jumpJitterFactor", jumpJitterFactor), ("minJumpMs", minJumpMs),
            ("jumpHoldWindows", Double(jumpHoldWindows)), ("scatterAllowanceMs", scatterAllowanceMs),
            ("scatterSmallFileWindows", Double(scatterSmallFileWindows))]
        let fractions: [(String, Double)] = [
            ("minMeasuredFraction", minMeasuredFraction), ("maxScatterFraction", maxScatterFraction),
            ("minPeak", minPeak), ("maxSecondPeakRatio", maxSecondPeakRatio)]
        let aboveZero: [(String, Double)] = [
            ("gridSeconds", gridSeconds), ("windowSeconds", windowSeconds), ("hopSeconds", hopSeconds)]
        // In grid steps (÷ 0 gives inf or nan, refused by the first line below).
        let steps: [(String, Double)] = [
            ("windowSeconds", windowSeconds / gridSeconds), ("hopSeconds", hopSeconds / gridSeconds),
            ("soundSearchMs", soundSearchMs / 1_000 / gridSeconds), ("pictureSearchMs", pictureSearchMs / 1_000 / gridSeconds),
            ("soundAmbiguitySearchMs", soundAmbiguitySearchMs / 1_000 / gridSeconds)]
        if let bad = (atLeastZero + fractions + aboveZero).first(where: { !$0.1.isFinite }) { return "\(bad.0) is not a number" }
        if let bad = atLeastZero.first(where: { $0.1 < 0 }) { return "\(bad.0) is below zero" }
        if let bad = fractions.first(where: { $0.1 < 0 || $0.1 > 1 }) { return "\(bad.0) is not between 0 and 1" }
        if let bad = aboveZero.first(where: { $0.1 <= 0 }) { return "\(bad.0) must be above zero" }
        if windowSeconds < gridSeconds { return "windowSeconds is shorter than one grid step" }
        if let bad = steps.first(where: { !($0.1 < Double(Int32.max)) }) { return "\(bad.0) is too many grid steps" }
        return nil
    }

    /// The in-sync band (§4), inclusive.
    public func isInSync(shiftMs s: Double) -> Bool {
        s >= -lateLimitMs && s <= earlyLimitMs
    }

    /// What a stored result is keyed by: "v1" for the defaults, otherwise
    /// "v1~" followed by every value, so a tuned policy has its own key.
    public var identity: String {
        var defaults = AVSyncPolicy.default
        defaults.version = version
        if self == defaults { return "v\(version)" }
        let values: [Double] = [earlyLimitMs, lateLimitMs, maxDriftMs, Double(minMeasuredWindows), minMeasuredFraction,
                                gridSeconds, windowSeconds, hopSeconds, soundSearchMs, pictureSearchMs,
                                soundAmbiguitySearchMs, minPeak,
                                maxSecondPeakRatio, minSoundActivity, minPictureActivity, outlierSigmas,
                                outlierFloorMs, maxWindowSpreadMs, jumpJitterFactor, minJumpMs, Double(jumpHoldWindows),
                                scatterAllowanceMs, maxScatterFraction, Double(scatterSmallFileWindows)]
        return "v\(version)~" + values.map { String($0) }.joined(separator: ",")
    }
}
