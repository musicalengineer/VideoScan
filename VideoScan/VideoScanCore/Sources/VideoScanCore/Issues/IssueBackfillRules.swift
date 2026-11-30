// IssueBackfillRules.swift (VideoScanCore/Issues)
// ONE SENTENCE: the pure rules of the background Issues pass — which reads a
// content is due, in which order, which of an answer's runs are stored, when
// a batch is written, and when a volume that does not answer is left alone.
//
// Design: docs/design/issues.md §6 (the need rule), §9 stage 4 (the cycler),
// §10 (audio-only: structure only). The pass itself is the app's
// IssuesBackgroundJob; the measuring is IssuesProbe.check, the verb's own
// (hard rule 4). Nothing here reads a file, a clock or a catalog.
//
// THE VOLUME THAT DOES NOT ANSWER (learned from the survey of 2026-11-30):
// on a fresh build macOS can hold every ffprobe behind a consent dialog
// nobody has answered; each header probe then ends at its 30 s deadline. A
// probe that got no answer says nothing about the FILE, so while a volume
// has not answered once in this pass its unanswered files are HELD, not
// stored: `limit` in a row from the start → the volume is left for this
// pass and nothing is recorded for them (not a failed attempt). One answer
// first → the volume is alive; a held file was then a real failure and is
// released to be stored, and later silences are ordinary failures.
//
// (For Rick: a namespace of free functions plus one three-state machine,
// `VolumeSilenceGuard` — a struct with a `mutating` step, like a small
// class with one method that returns what to do next.)

import Foundation

public enum IssueBackfillRules {

    // MARK: What one content is due

    /// The reads one content is due in a pass.
    public struct Due: Sendable, Equatable {
        /// A header probe: the structure detector is due, or a stored
        /// report card has no current checkMedia run.
        public var header: Bool
        /// The sound detector is due (a header probe, then — unless the file
        /// turns out audio-only — one decode of the sound).
        public var sound: Bool
        /// The detectors behind the two flags: a run is stored only for one
        /// that is still due when the batch is written (`stores`).
        public var detectors: Set<String>

        public var any: Bool { header || sound }

        public init(header: Bool, sound: Bool, detectors: Set<String>) {
            self.header = header
            self.sound = sound
            self.detectors = detectors
        }
    }

    /// `needs(detector)` is the store's answer (IssueRunNeed.need over what
    /// is stored — false when the session cannot store). A report card is
    /// due only when the content has one.
    public static func due(hasCard: Bool, needs: (String) -> Bool) -> Due {
        var detectors: Set<String> = []
        if needs(IssueDetectors.structure) { detectors.insert(IssueDetectors.structure) }
        if needs(IssueDetectors.sound) { detectors.insert(IssueDetectors.sound) }
        if hasCard, needs(IssueDetectors.checkMedia) { detectors.insert(IssueDetectors.checkMedia) }
        return Due(header: detectors.contains(IssueDetectors.structure) || detectors.contains(IssueDetectors.checkMedia),
                   sound: detectors.contains(IssueDetectors.sound), detectors: detectors)
    }

    /// Whether a run of an answer is handed to the store: only when its
    /// detector is DUE — asked of the store again at the moment the batch is
    /// written, not when the pass was planned. So:
    ///   - a detector that has given up on a content (three failures at this
    ///     version) gains no fourth attempt from a pass made for another;
    ///   - an answer that is already current is never replaced by the
    ///     background's — above all a sound grade Rick asked for BY HAND on
    ///     an audio-only file, which the background would answer "structure
    ///     check only" (Rick 2026-11-30: by hand, such a file is graded).
    public static func stores(_ run: DetectorRun, due: Set<String>) -> Bool {
        due.contains(run.detector)
    }

    // MARK: Order

    /// One read, as far as the order cares.
    public struct Ordered: Sendable, Equatable {
        public var index: Int
        public var path: String
        public var sizeBytes: Int64

        public init(index: Int, path: String, sizeBytes: Int64) {
            self.index = index
            self.path = path
            self.sizeBytes = sizeBytes
        }
    }

    /// Header probes in path order (neighbours on a disk are read together).
    public static func headerOrder(_ items: [Ordered]) -> [Int] {
        items.sorted { ($0.path, $0.index) < ($1.path, $1.index) }.map(\.index)
    }

    /// Sound decodes smallest file first (the cost of a decode grows with
    /// the file), path as the tie-break: the column fills quickly.
    public static func soundOrder(_ items: [Ordered]) -> [Int] {
        items.sorted { ($0.sizeBytes, $0.path, $0.index) < ($1.sizeBytes, $1.path, $1.index) }.map(\.index)
    }

    // MARK: Batches

    /// Runs are stored in batches — one catalog generation a batch, never
    /// one a run: when `files` files' runs are waiting, or `seconds` have
    /// passed since the last write with anything waiting.
    public struct BatchRule: Sendable, Equatable {
        public var files: Int
        public var seconds: Double

        public init(files: Int = 25, seconds: Double = 30) {
            self.files = max(1, files)
            self.seconds = seconds
        }

        public func isDue(pendingFiles: Int, secondsSinceLastWrite: Double) -> Bool {
            guard pendingFiles > 0 else { return false }
            return pendingFiles >= files || secondsSinceLastWrite >= seconds
        }
    }

    // MARK: The volume that does not answer

    public static let volumeSilentWords = "the volume did not answer (macOS may be waiting for permission to read it)"

    /// One volume's state in one pass.
    public struct VolumeSilenceGuard: Sendable, Equatable {

        public enum Step: Sendable, Equatable {
            /// Store this file's runs (and, first, those of the files held so far).
            case store(releaseHeld: Bool)
            /// Keep this file's runs aside: the volume has not answered yet.
            case hold
            /// Leave the volume for this pass; nothing held is stored.
            case stopVolume
        }

        /// How many unanswered probes in a row, from the first, leave the volume.
        public let limit: Int
        public private(set) var answered = false
        public private(set) var silentInARow = 0
        public private(set) var stopped = false

        public init(limit: Int = 3) {
            self.limit = max(1, limit)
        }

        /// One header probe ended. `driveDidNotAnswer`: it ran to its
        /// deadline without a word (IssuesProbe.Answer.driveDidNotAnswer).
        public mutating func note(driveDidNotAnswer: Bool) -> Step {
            if stopped { return .stopVolume }
            if answered { return .store(releaseHeld: false) }
            guard driveDidNotAnswer else {
                answered = true
                let hadHeld = silentInARow > 0
                silentInARow = 0
                return .store(releaseHeld: hadHeld)
            }
            silentInARow += 1
            if silentInARow >= limit {
                stopped = true
                return .stopVolume
            }
            return .hold
        }
    }
}
