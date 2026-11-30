// MediaIssue.swift (VideoScanCore/Issues)
// ONE SENTENCE: the value types of "Issues" — one problem a detector found
// in a file (`MediaIssue`), and one detector's whole answer for that file
// with its version stamp (`DetectorRun`).
//
// Design: docs/design/issues.md §2 (severities), §3 (shape), §7 (versions).
// PURE: values only. No storage here (the `issue_runs` table is stage 3 and
// needs Rick's approval); a run's JSON is what that table will hold, so the
// decoding is tolerant: a build that reads a NEWER build's row must still
// show it (an unknown severity reads as a note, an unknown outcome as
// failed) rather than lose the whole list.
//
// (For Rick: `DetectorRun` ≈ a struct holding a std::vector<MediaIssue> and
// the detector's version stamp; a file's "list" is the concatenation of its
// runs. `Outcome` ≈ a std::variant<Looked, NotApplicable{reason}, Failed{reason}>.)

import Foundation

/// How bad an issue is (design §2). Ordered: note < minor < significant < broken.
public enum IssueSeverity: String, Codable, Sendable, Equatable, CaseIterable, Comparable {
    /// A fact, not a fault: shown under the issues, never counted, never coloured.
    case note
    /// Usable; you should know (yellow).
    case minor
    /// Usable, clearly flawed (orange).
    case significant
    /// The file cannot be used as it is (red).
    case broken

    private var rank: Int {
        switch self {
        case .note: 0
        case .minor: 1
        case .significant: 2
        case .broken: 3
        }
    }

    public static func < (a: IssueSeverity, b: IssueSeverity) -> Bool { a.rank < b.rank }

    /// Tolerant: a severity a newer build invented reads as a note here (it
    /// is shown, uncounted and uncoloured) instead of failing the whole run.
    public init(from decoder: any Decoder) throws {
        let word = try decoder.singleValueContainer().decode(String.self)
        self = IssueSeverity(rawValue: word) ?? .note
    }
}

/// One number behind a sentence: "Media length" / "19:27".
public struct IssueEvidence: Codable, Sendable, Equatable {
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

/// One problem (or, at `.note`, one fact) a detector found in a file.
public struct MediaIssue: Codable, Sendable, Equatable {
    /// Open vocabulary: "structure.cutShort", "sound.dropouts". An unknown
    /// kind still displays (its sentence carries the meaning).
    public var kind: String
    public var severity: IssueSeverity
    /// What is wrong, in words, with its numbers. Never holds a path.
    public var sentence: String
    /// The numbers behind the sentence (every number in it is here).
    public var evidence: [IssueEvidence]
    /// Places in the file to jump to, when the issue has a place.
    public var whereSeconds: [Double]?
    /// The verb that repairs it, when there is one ("Balance Audio").
    public var fix: String?

    public init(kind: String, severity: IssueSeverity, sentence: String, evidence: [IssueEvidence] = [],
                whereSeconds: [Double]? = nil, fix: String? = nil) {
        self.kind = kind
        self.severity = severity
        self.sentence = sentence
        self.evidence = evidence
        self.whereSeconds = whereSeconds
        self.fix = fix
    }
}

/// One detector's answer for one file, stamped with the detector's version
/// and policy so a stored answer can be told from a current one (design §7).
public struct DetectorRun: Codable, Sendable, Equatable {
    public enum Outcome: Codable, Sendable, Equatable {
        private enum CodingKeys: String, CodingKey { case state, reason }

        /// The detector looked; `issues` is what it found (possibly nothing).
        case looked
        /// Not this detector's business (an Avid media half, an audio-only file…).
        case notApplicable(reason: String)
        /// It tried and could not finish (a timeout, a decode that stopped).
        case failed(reason: String)

        /// The state word alone: what the `issue_runs.outcome` column holds.
        public var state: String {
            switch self {
            case .looked: "looked"
            case .notApplicable: "notApplicable"
            case .failed: "failed"
            }
        }

        private var reason: String? {
            switch self {
            case .looked: nil
            case .notApplicable(let reason), .failed(let reason): reason
            }
        }

        /// `{"state": "notApplicable", "reason": "…"}`.
        public func encode(to encoder: any Encoder) throws {
            var box = encoder.container(keyedBy: CodingKeys.self)
            try box.encode(state, forKey: .state)
            try box.encodeIfPresent(reason, forKey: .reason)
        }

        /// Tolerant: a state a newer build invented reads as failed (so this
        /// build looks again rather than showing "no issues").
        public init(from decoder: any Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            let state = try box.decode(String.self, forKey: .state)
            let reason = try box.decodeIfPresent(String.self, forKey: .reason) ?? ""
            switch state {
            case "looked": self = .looked
            case "notApplicable": self = .notApplicable(reason: reason)
            case "failed": self = .failed(reason: reason)
            default: self = .failed(reason: "unknown outcome: \(state)")
            }
        }
    }

    /// "sound", "structure", "checkMedia", later "sync", "picture".
    public var detector: String
    public var version: Int
    /// The detector's policy identity ("v2").
    public var policy: String
    public var outcome: Outcome
    /// A short sortable value where the detector has one (sound: "B").
    public var summary: String?
    public var issues: [MediaIssue]
    public var analyzedAt: Date

    public init(detector: String, version: Int, policy: String, outcome: Outcome, summary: String? = nil,
                issues: [MediaIssue] = [], analyzedAt: Date) {
        self.detector = detector
        self.version = version
        self.policy = policy
        self.outcome = outcome
        self.summary = summary
        self.issues = issues
        self.analyzedAt = analyzedAt
    }

    /// The worst severity among the issues; nil when there is none. Notes
    /// never count: a run of notes has no worst.
    public var worst: IssueSeverity? {
        issues.lazy.map(\.severity).filter { $0 != .note }.max()
    }

    /// How many issues; notes are not counted.
    public var issueCount: Int {
        issues.count { $0.severity != .note }
    }
}
