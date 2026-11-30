// SoundGradeReport.swift (VideoScanCore)
// ONE SENTENCE: what is kept per file — the Sound Quality letter with the
// findings that produced it, the Sound Sync state with its reasons, and the
// analyzer and policy that judged them.
//
// Design: docs/design/sound_grade.md §1, §3, §6–§7. The grade is a RANKING
// AID derived from measured facts, never a probability: every grade lists
// its findings and every finding carries its numbers.
//
// STORED AS JSON. Two rules keep an older build reading a newer row:
//   * every enum in the stored JSON is OPEN: a raw string this build does
//     not know never fails the whole report, and is never shown as a value
//     this build does know —
//       SoundFindingKind, SoundNotGraded, SoundFinding.Severity,
//       SoundSyncState      → `.unknown("…")`, written back unchanged;
//       SoundGrade (a letter beyond A/B/C) → no letter here: the report
//                             decodes as not graded, keeps the letter in
//                             `unreadGrade` and writes it back unchanged;
//       SoundChannelRelation (SoundMeasurements.swift) → `.notEnough`;
//   * a field added later is Optional (see SoundMeasurements.swift).
// The raw strings below are the storage format: never rename one.
//
// (For Rick: `enum … case unknown(String)` ≈ a C++ enum plus a fallback
// std::string in a std::variant — an open set that still switches cleanly.)
//
// Why the open enums are NOT `RawRepresentable`: that protocol brings its
// own `==` (compare the raw values), and `rawValue` here looks itself up in
// a table with `==` — the two would call each other forever. So `rawValue`
// and `init(rawValue:)` are plain members and Codable is written by hand
// (one string in, one string out).

import Foundation

/// A / B / C. Ordered: A is best.
public enum SoundGrade: String, Codable, Sendable, CaseIterable, Comparable {
    /// Nothing found.
    case a = "A"
    /// A fault a listener would notice.
    case b = "B"
    /// A fault that spoils the sound.
    case c = "C"

    public static func < (l: SoundGrade, r: SoundGrade) -> Bool { l.rawValue < r.rawValue }
}

/// Why there is no letter.
public enum SoundNotGraded: Hashable, Sendable, Codable {
    /// The file has no sound track.
    case noSound
    /// Digital silence (or nothing above the programme floor) throughout.
    case silent
    /// The decode stopped before the end (#470): the numbers are partial.
    case decodeStoppedEarly
    /// Less sounding time than the policy needs.
    case tooShort
    /// The spectrum trackers did not run: hum, hiss, garbage and bandwidth
    /// were never looked for, so "nothing found" would not be evidence.
    case notMeasured
    /// A reason a newer analyzer wrote.
    case unknown(String)

    static let names: [(SoundNotGraded, String)] = [
        (.noSound, "noSound"), (.silent, "silent"), (.decodeStoppedEarly, "decodeStoppedEarly"),
        (.tooShort, "tooShort"), (.notMeasured, "notMeasured"),
    ]

    /// Never fails: a string this build does not know becomes `.unknown`.
    public init(rawValue: String) {
        self = Self.names.first { $0.1 == rawValue }?.0 ?? .unknown(rawValue)
    }

    public var rawValue: String {
        if case let .unknown(raw) = self { return raw }
        return Self.names.first { $0.0 == self }?.1 ?? ""
    }

    public var words: String {
        let table: [(SoundNotGraded, String)] = [
            (.noSound, "no sound track"), (.silent, "silent throughout"),
            (.decodeStoppedEarly, "the sound could not be read to the end"),
            (.tooShort, "too little sound to judge"),
            (.notMeasured, "the sound was not fully measured"),
        ]
        return table.first { $0.0 == self }?.1 ?? "not graded (\(rawValue))"
    }
}

/// What kind of fault a finding is. The raw string is what is stored.
public enum SoundFindingKind: Hashable, Sendable, Codable {
    case clipping
    case hum
    case noiseFloor
    case garbage
    case crackle
    case dropouts
    case repeatedBlocks
    case timingJumps
    /// Every channel quiet together for a long stretch: the sound stops.
    case soundStops
    /// One channel quiet for a long stretch while another carries on.
    case oneSideStops
    case balance
    case invertedChannel
    case dcOffset
    case veryQuiet
    case overFullScale
    case narrowBandwidth
    /// A kind a newer analyzer wrote; shown by its sentence, graded by its severity.
    case unknown(String)

    static let names: [(SoundFindingKind, String)] = [
        (.clipping, "clipping"), (.hum, "hum"), (.noiseFloor, "noiseFloor"), (.garbage, "garbage"),
        (.crackle, "crackle"), (.dropouts, "dropouts"), (.repeatedBlocks, "repeatedBlocks"),
        (.timingJumps, "timingJumps"), (.balance, "balance"), (.invertedChannel, "invertedChannel"),
        (.dcOffset, "dcOffset"), (.veryQuiet, "veryQuiet"), (.overFullScale, "overFullScale"),
        (.narrowBandwidth, "narrowBandwidth"),
        // Added by the second review (before anything was stored).
        (.soundStops, "soundStops"), (.oneSideStops, "oneSideStops"),
    ]

    /// Every kind this build knows.
    public static var known: [SoundFindingKind] { names.map(\.0) }

    /// Never fails: a string this build does not know becomes `.unknown`.
    public init(rawValue: String) {
        self = Self.names.first { $0.1 == rawValue }?.0 ?? .unknown(rawValue)
    }

    public var rawValue: String {
        if case let .unknown(raw) = self { return raw }
        return Self.names.first { $0.0 == self }?.1 ?? ""
    }
}

/// One labelled number behind a finding ("Hum level", "−42.0 dBFS").
public struct SoundEvidence: Codable, Sendable, Equatable {
    public var label: String
    public var value: String
    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

/// One fault, with its numbers.
public struct SoundFinding: Codable, Sendable, Equatable {
    /// Open, like `SoundFindingKind` (and not `RawRepresentable`, for the
    /// reason in the file header).
    public enum Severity: Hashable, Sendable, Codable, Comparable {
        /// A listener would notice (B).
        case minor
        /// It spoils the sound (C).
        case major
        /// A severity a newer analyzer wrote. It keeps its string, and it
        /// ranks with minor: this build never calls it major.
        case unknown(String)

        /// The severities this build knows (the grader makes no other).
        public static let allCases: [Severity] = [.minor, .major]

        /// Never fails: a string this build does not know becomes `.unknown`.
        public init(rawValue: String) {
            switch rawValue {
            case "minor": self = .minor
            case "major": self = .major
            default: self = .unknown(rawValue)
            }
        }

        public var rawValue: String {
            switch self {
            case .minor: return "minor"
            case .major: return "major"
            case .unknown(let raw): return raw
            }
        }

        private var rank: Int {
            if case .major = self { return 1 }
            return 0
        }

        /// Major is worse than everything else; minor and unknown rank together.
        public static func < (l: Severity, r: Severity) -> Bool { l.rank < r.rank }
    }

    public var kind: SoundFindingKind
    public var severity: Severity
    /// Plain words with the numbers in them.
    public var sentence: String
    public var evidence: [SoundEvidence]
    /// Where to listen (seconds from the start); nil when it is the whole file.
    public var whereSeconds: [Double]?

    public init(kind: SoundFindingKind, severity: Severity, sentence: String, evidence: [SoundEvidence] = [],
                whereSeconds: [Double]? = nil) {
        self.kind = kind
        self.severity = severity
        self.sentence = sentence
        self.evidence = evidence
        self.whereSeconds = whereSeconds
    }

    enum CodingKeys: String, CodingKey {
        case kind, severity, sentence, evidence
        case whereSeconds = "where"
    }
}

/// A shown fact that is not a fault (dual mono, mono in stereo, only the
/// first of several sound tracks heard, a brief quiet stretch, a quiet or
/// steady file, a stray dropout, timing that was not judged): it never
/// lowers the grade. `kind` is a
/// plain string so a newer fact still decodes.
public struct SoundFact: Codable, Sendable, Equatable {
    public static let mono = "mono"
    public static let dualMono = "dualMono"
    public static let monoInStereo = "monoInStereo"
    /// The file holds several sound tracks and only the first was decoded.
    public static let firstTrackOnly = "firstTrackOnly"
    /// Every channel quiet for a stretch, 2 % of the file or less in all:
    /// tolerated (Rick 2026-11-29) — said, never graded.
    public static let quietStretches = "quietStretches"
    /// One side quiet while the other carries on, 2 % of the file or less in all.
    public static let oneSideQuietStretches = "oneSideQuietStretches"

    // Policy v2 (2026-11-30): observed, said, not marked down.
    /// Integrated loudness under the policy's `quietFactLUFS` — and not the
    /// "very quiet" finding: loudness alone is not a fault.
    public static let quiet = "quiet"
    /// The loud and quiet tenths are close: a tone, ambience or a music bed
    /// has no quiet parts to judge a background noise by.
    public static let steadySound = "steadySound"
    /// Breaks too few and too short to be a finding (one 33 ms dropout in a
    /// long file), one kind each; the sentence says where.
    public static let fewDropouts = "fewDropouts"
    public static let fewRepeatedBlocks = "fewRepeatedBlocks"
    public static let fewTimingJumps = "fewTimingJumps"

    // Policy v3 (2026-11-30).
    /// The container's timestamps are inexact by design (ASF / WMV,
    /// RealMedia): timing jumps were not judged, and the report says so in
    /// place of a count that would be the format's, not the file's.
    public static let timingNotJudged = "timingNotJudged"

    /// The kinds `SoundQualityReport.logNotes` leaves out (see there).
    static let notLogged: Set<String> = [mono, dualMono, monoInStereo, firstTrackOnly]

    public var kind: String
    public var sentence: String
    /// The number a fact is about, where it has one (`firstTrackOnly`: how
    /// many sound tracks the file holds). Optional: absent in older rows.
    public var count: Int?
    public init(kind: String, sentence: String, count: Int? = nil) {
        self.kind = kind
        self.sentence = sentence
        self.count = count
    }

    /// "Sound track 1 of 3 graded; the others were not listened to".
    public static func firstTrack(of tracks: Int) -> SoundFact {
        SoundFact(kind: firstTrackOnly, sentence: "Sound track 1 of \(tracks) graded; the others were not listened to",
                  count: tracks)
    }
}

/// Sound Quality for one file: the letter, or why there is none.
public struct SoundQualityReport: Codable, Sendable, Equatable {
    /// nil when not graded.
    public var grade: SoundGrade?
    /// Set exactly when `grade` is nil.
    public var notGraded: SoundNotGraded?
    /// A stored letter this build does not know (a newer analyzer's "D"):
    /// `grade` is then nil and `notGraded` says so — it is never shown as
    /// A, B or C — and the letter is written back unchanged. Only decoding
    /// sets it.
    public private(set) var unreadGrade: String?
    /// Worst first; within a severity, in the order of the rules table.
    public var findings: [SoundFinding]
    public var facts: [SoundFact]

    public init(grade: SoundGrade?, notGraded: SoundNotGraded? = nil, findings: [SoundFinding] = [],
                facts: [SoundFact] = []) {
        self.grade = grade
        self.notGraded = notGraded
        self.findings = findings
        self.facts = facts
    }

    /// The worst finding (the tooltip's sentence), nil when there is none.
    public var topFinding: SoundFinding? { findings.first }

    /// "track 1 of 2" when the file holds several sound tracks and only the
    /// first was heard (the `firstTrackOnly` fact); nil otherwise. Every
    /// place that shows the grade in one line appends it — a letter for one
    /// track must not read as a letter for the file (hard rule 1).
    public var trackNote: String? {
        guard let fact = facts.first(where: { $0.kind == SoundFact.firstTrackOnly }) else { return nil }
        return fact.count.map { "track 1 of \($0)" } ?? "first track only"
    }

    /// What the one-line log record says after the findings ("noted: …"):
    /// every fact's sentence, in the report's order — a tolerated quiet
    /// stretch, a quiet or steady file, a stray break, timing not judged, a
    /// fact a newer analyzer wrote. Two kinds are left out: the channel
    /// shape (mono, dual mono, mono in stereo — what the file is, not
    /// something heard in it; the tooltip's "Also noted" shows it) and
    /// "first track only", which `withTrackNote` already says on the same
    /// line as " · track 1 of N".
    public var logNotes: [String] {
        facts.filter { !SoundFact.notLogged.contains($0.kind) }.map(\.sentence)
    }

    /// `words` followed by " · track 1 of N" when only the first of several
    /// tracks was heard.
    public func withTrackNote(_ words: String) -> String {
        trackNote.map { words + " \u{00B7} " + $0 } ?? words
    }

    /// "A: nothing found" / "B: <top finding>" / "not graded: silent
    /// throughout" — and " · track 1 of 2" after any of them.
    public var sentence: String {
        if let unreadGrade { return "not graded here: a newer VideoScan graded this \(unreadGrade)" }
        guard let grade else { return withTrackNote("not graded: " + (notGraded?.words ?? "not analyzed")) }
        guard let top = topFinding else { return withTrackNote("\(grade.rawValue): nothing found") }
        let more = findings.count - 1
        return withTrackNote("\(grade.rawValue): \(top.sentence)" + (more > 0 ? " (and \(more) more)" : ""))
    }
}

/// Sound Sync. The raw strings are the `sound_grades.sync` column's values (§7).
/// Open, like `SoundFindingKind`.
public enum SoundSyncState: Hashable, Sendable, Codable {
    case good
    case suspicious
    case intermittent
    case bad
    case notEnoughEvidence
    /// A state a newer analyzer wrote: shown as unknown, never as one above.
    case unknown(String)

    static let names: [(SoundSyncState, String)] = [
        (.good, "good"), (.suspicious, "suspicious"), (.intermittent, "intermittent"), (.bad, "bad"),
        (.notEnoughEvidence, "notEnoughEvidence"),
    ]

    /// Every state this build knows.
    public static var allCases: [SoundSyncState] { names.map(\.0) }

    /// Never fails: a string this build does not know becomes `.unknown`.
    public init(rawValue: String) {
        self = Self.names.first { $0.1 == rawValue }?.0 ?? .unknown(rawValue)
    }

    public var rawValue: String {
        if case let .unknown(raw) = self { return raw }
        return Self.names.first { $0.0 == self }?.1 ?? ""
    }
}

/// Stage 1 holds only the state and its reasons; the judge is stage 5.
public struct SoundSyncReport: Codable, Sendable, Equatable {
    public var state: SoundSyncState
    public var reasons: [String]
    public init(state: SoundSyncState, reasons: [String] = []) {
        self.state = state
        self.reasons = reasons
    }
}

/// What is stored per content (design §7: `sound_grades.report`).
public struct SoundGradeReport: Codable, Sendable, Equatable {
    /// Bump when the code — a tracker, the grader, the judge — changes in a
    /// way that could change a grade. A stored row from an older analyzer is
    /// stale and is re-measured (design §6).
    /// 2 (2026-11-30): the measurements gained the timing jumps' total and
    /// whether the container's timestamps are exact enough to judge timing
    /// by — a version 1 row has neither, so its timing-jump grade may differ.
    public static let currentAnalyzerVersion = 2

    public var analyzerVersion: Int
    /// SoundGradePolicy.identity of the policy that judged it.
    public var policyIdentity: String
    public var quality: SoundQualityReport
    /// nil until a sync judge has run.
    public var sync: SoundSyncReport?
    public var analyzedAt: Date
    /// The numbers the grade was derived from (for calibration and the
    /// detail view); nil when not kept.
    public var measurements: SoundMeasurements?

    public init(analyzerVersion: Int = SoundGradeReport.currentAnalyzerVersion, policyIdentity: String,
                quality: SoundQualityReport, sync: SoundSyncReport? = nil, analyzedAt: Date,
                measurements: SoundMeasurements? = nil) {
        self.analyzerVersion = analyzerVersion
        self.policyIdentity = policyIdentity
        self.quality = quality
        self.sync = sync
        self.analyzedAt = analyzedAt
        self.measurements = measurements
    }

    /// True when this row was written by an OLDER analyzer, or by this one
    /// under another policy: still shown, marked, and due a re-measure.
    /// A row a NEWER analyzer wrote is never stale here (design §6: "newest
    /// analyzer wins"): an older build must not re-measure over it — the
    /// newer build would then re-measure again, for ever. Its policy is not
    /// compared either: this build cannot know what a newer policy means.
    public func isStale(against policy: SoundGradePolicy = .default) -> Bool {
        if analyzerVersion != Self.currentAnalyzerVersion { return analyzerVersion < Self.currentAnalyzerVersion }
        return policyIdentity != policy.identity
    }
}

// MARK: - One string in, one string out

extension SoundNotGraded {
    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension SoundFindingKind {
    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension SoundFinding.Severity {
    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension SoundSyncState {
    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - A letter this build does not know

extension SoundQualityReport {
    enum CodingKeys: String, CodingKey {
        case grade, notGraded, findings, facts
    }

    /// The reason shown in place of a letter a newer analyzer wrote.
    static func unread(_ letter: String) -> SoundNotGraded { .unknown("grade " + letter) }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let letter = try container.decodeIfPresent(String.self, forKey: .grade)
        let known = letter.flatMap(SoundGrade.init(rawValue:))
        var reason = try container.decodeIfPresent(SoundNotGraded.self, forKey: .notGraded)
        var unread: String?
        if let letter, known == nil {
            unread = letter
            reason = reason ?? Self.unread(letter)
        }
        self.init(grade: known, notGraded: reason,
                  findings: try container.decodeIfPresent([SoundFinding].self, forKey: .findings) ?? [],
                  facts: try container.decodeIfPresent([SoundFact].self, forKey: .facts) ?? [])
        unreadGrade = unread
    }

    /// Writes back exactly what was read: an unread letter goes out as the
    /// letter, without the stand-in reason decoding gave it.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(grade?.rawValue ?? unreadGrade, forKey: .grade)
        let standIn = unreadGrade.map(Self.unread)
        if notGraded != standIn { try container.encodeIfPresent(notGraded, forKey: .notGraded) }
        try container.encode(findings, forKey: .findings)
        try container.encode(facts, forKey: .facts)
    }
}
