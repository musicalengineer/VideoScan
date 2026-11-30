// StructurePolicy.swift (VideoScanCore/Issues)
// ONE SENTENCE: every number the `structure` detector judges a header by, in
// one versioned value, so a change of policy is data and a stored run can be
// told from a current one.
//
// Design: docs/design/issues.md §5 (the rules table). The values are the
// ones that survived the hand check of the 6,029-file header survey; they
// are PRELIMINARY until Rick declares the detector checked (§7).
//
// VERSIONING (the SoundGradePolicy pattern, much smaller): `version` names
// the DEFAULT values; IssuesStructurePolicyTests pins every default, so a
// changed default or a new field without a version bump is a red test.
// `identity` is what a stored run is keyed by: "v2" for the defaults,
// otherwise the version plus every value.
//
// (For Rick: a key path ≈ a C++ pointer-to-member, `&Policy::cutShortMinSeconds`;
// `fields` is an array of {name, pointer-to-member} that `identity` walks.)

import Foundation

public struct StructurePolicy: Sendable, Equatable {
    /// Bump when a DEFAULT below changes or a field is added.
    /// v2 (2026-11-30): + bitRateMinStatedSeconds, − variableRateMinFraction.
    public static let currentVersion = 2
    public static let `default` = StructurePolicy()

    public var version: Int = StructurePolicy.currentVersion

    // MARK: Recording cut short (timecode track longer than the media)

    /// The timecode track must describe at least this much more than the media…
    public var cutShortMinSeconds: Double = 2
    /// …and at least this share of the media's length more.
    public var cutShortMinFraction: Double = 0.05

    // MARK: Unfinished header (frame count × frame length under the stated length)

    /// The frames described must cover less than this share of the stated length.
    public var unfinishedMaxFraction: Double = 0.5
    /// A stated length under this is too short to judge.
    public var unfinishedMinStatedSeconds: Double = 10

    // MARK: Picture and sound end apart

    public var endApartMinSeconds: Double = 0.5
    /// Share of the longer of the two lengths.
    public var endApartMinFraction: Double = 0.01
    /// Over this the issue is significant, else minor.
    public var endApartSignificantSeconds: Double = 5

    // MARK: Impossible timing

    /// Frames ÷ length above this is not a frame rate (and a stated rate
    /// above it is not used to judge anything).
    public var impossibleFramesPerSecond: Double = 240
    /// A stream or container bit rate above this (bits/s) is not a bit rate.
    public var impossibleBitsPerSecond: Double = 2_000_000_000
    /// A bit rate is only judged when the container or stream that states
    /// it also states at least this length (a rate over microseconds is a
    /// division, not a measurement).
    public var bitRateMinStatedSeconds: Double = 1

    // MARK: Reference movie (a QuickTime file whose media is elsewhere)

    public var referenceMaxBytes: Double = 1_000_000
    public var referenceMinSeconds: Double = 60

    // MARK: Notes

    /// Sound starting later than this after the picture is worth a note (45 ms:
    /// the late-sound end of the broadcast lip-sync window, as Sound Sync uses).
    public var soundLateMinSeconds: Double = 0.045
    /// An average rate under this is a slideshow, not a movie.
    public var slideshowMaxFramesPerSecond: Double = 1

    public init() {}

    /// Every threshold, by name (computed: a key path is not Sendable, so
    /// this is not a stored global).
    static var fields: [(name: String, path: KeyPath<StructurePolicy, Double>)] {
        [("cutShortMinSeconds", \.cutShortMinSeconds), ("cutShortMinFraction", \.cutShortMinFraction),
         ("unfinishedMaxFraction", \.unfinishedMaxFraction),
         ("unfinishedMinStatedSeconds", \.unfinishedMinStatedSeconds),
         ("endApartMinSeconds", \.endApartMinSeconds), ("endApartMinFraction", \.endApartMinFraction),
         ("endApartSignificantSeconds", \.endApartSignificantSeconds),
         ("impossibleFramesPerSecond", \.impossibleFramesPerSecond),
         ("impossibleBitsPerSecond", \.impossibleBitsPerSecond),
         ("bitRateMinStatedSeconds", \.bitRateMinStatedSeconds),
         ("referenceMaxBytes", \.referenceMaxBytes), ("referenceMinSeconds", \.referenceMinSeconds),
         ("soundLateMinSeconds", \.soundLateMinSeconds),
         ("slideshowMaxFramesPerSecond", \.slideshowMaxFramesPerSecond)]
    }

    /// "v2" for the defaults; otherwise the version plus every value, so two
    /// different policies never share an identity.
    public var identity: String {
        if self == StructurePolicy() { return "v\(version)" }
        let values = Self.fields.map { "\($0.name)=\(self[keyPath: $0.path])" }
        return "v\(version)[" + values.joined(separator: ",") + "]"
    }
}
