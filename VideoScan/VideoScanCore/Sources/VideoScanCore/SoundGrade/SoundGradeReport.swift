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
//   * `SoundFindingKind` and `SoundNotGraded` decode a raw string they do
//     not know into `.unknown("…")` instead of failing the whole report;
//   * a field added later is Optional (see SoundMeasurements.swift).
// The raw strings below are the storage format: never rename one.
//
// (For Rick: `enum … case unknown(String)` ≈ a C++ enum plus a fallback
// std::string in a std::variant — an open set that still switches cleanly.)
//
// Why these two enums are NOT `RawRepresentable`: that protocol brings its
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
    public enum Severity: String, Codable, Sendable, CaseIterable, Comparable {
        /// A listener would notice (B).
        case minor
        /// It spoils the sound (C).
        case major
        public static func < (l: Severity, r: Severity) -> Bool { l == .minor && r == .major }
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

/// A shown fact that is not a fault (dual mono, mono in stereo): it never
/// lowers the grade. `kind` is a plain string so a newer fact still decodes.
public struct SoundFact: Codable, Sendable, Equatable {
    public static let mono = "mono"
    public static let dualMono = "dualMono"
    public static let monoInStereo = "monoInStereo"

    public var kind: String
    public var sentence: String
    public init(kind: String, sentence: String) {
        self.kind = kind
        self.sentence = sentence
    }
}

/// Sound Quality for one file: the letter, or why there is none.
public struct SoundQualityReport: Codable, Sendable, Equatable {
    /// nil when not graded.
    public var grade: SoundGrade?
    /// Set exactly when `grade` is nil.
    public var notGraded: SoundNotGraded?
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

    /// "A: nothing found" / "B: <top finding>" / "not graded: silent throughout".
    public var sentence: String {
        guard let grade else { return "not graded: " + (notGraded?.words ?? "not analyzed") }
        guard let top = topFinding else { return "\(grade.rawValue): nothing found" }
        let more = findings.count - 1
        return "\(grade.rawValue): \(top.sentence)" + (more > 0 ? " (and \(more) more)" : "")
    }
}

/// Sound Sync. The raw strings are the `sound_grades.sync` column's values (§7).
public enum SoundSyncState: String, Codable, Sendable, CaseIterable {
    case good
    case suspicious
    case intermittent
    case bad
    case notEnoughEvidence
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
    public static let currentAnalyzerVersion = 1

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
