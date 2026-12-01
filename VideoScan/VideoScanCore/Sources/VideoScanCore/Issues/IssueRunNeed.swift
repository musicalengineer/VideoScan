// IssueRunNeed.swift (VideoScanCore/Issues)
// ONE SENTENCE: whether a detector must look at a content again, given the
// row `issue_runs` holds for it — and how many attempts the row that
// replaces it carries.
//
// Design: docs/design/issues.md §6 ("Needs re-analysis when: no row; or the
// row's detector_version is lower than the build's; or failed with fewer
// than 3 attempts at this version" — the sound-fingerprint backfill's rule,
// `AudioFingerprintBackfillPlanner.need` / `sound_attempts`).
// PURE: values in, a Bool or an Int out. The store's door
// (GRDBCatalogRepository+IssueRuns.swift) asks `attempts`; the background
// cycler (stage 4) asks `need`. One rule, one place, table-tested
// (IssueRunNeedTests).
//
// (For Rick: two free functions over a 3-field struct — no state.)

import Foundation

public enum IssueRunNeed {

    /// A failed look is retried until the row says this many attempts at
    /// one detector version; then that version gives up on the content.
    public static let attemptLimit = 3

    /// What `issue_runs` holds for one (content, detector), as far as the
    /// rule cares.
    public struct Stored: Sendable, Equatable {
        /// `detector_version`.
        public var version: Int
        /// `outcome`: "looked", "notApplicable" or "failed" (the state word).
        public var outcome: String
        /// `attempts`.
        public var attempts: Int

        public init(version: Int, outcome: String, attempts: Int) {
            self.version = version
            self.outcome = outcome
            self.attempts = attempts
        }

        var failed: Bool { outcome == "failed" }
    }

    /// True when the detector at `currentVersion` should look (again):
    ///   - nothing is stored; or
    ///   - what is stored came from a LOWER version; or
    ///   - it failed at THIS version fewer than `attemptLimit` times.
    /// A row from a HIGHER version (a newer build wrote it) is never redone
    /// by an older build, failed or not.
    public static func need(stored: Stored?, currentVersion: Int) -> Bool {
        guard let stored else { return true }
        if stored.version < currentVersion { return true }
        return stored.version == currentVersion && stored.failed && stored.attempts < attemptLimit
    }

    /// What becomes of a new run when one is already held for the same
    /// (content, detector).
    public enum Replacement: Sendable, Equatable {
        /// The new run is stored (replacing what was held, if anything).
        case store
        /// The earlier answer stays; the new run is not stored and no
        /// attempt is counted.
        case keepEarlier
        /// What is held came from a HIGHER detector version: never replaced.
        case olderVersion
    }

    /// How much a run says about the bytes: a FAILED run says nothing; a
    /// run that did NOT APPLY (or was deliberately not made — the
    /// background's "audio-only: structure check only") says only that; a
    /// run that LOOKED is a measurement. (For Rick: an ordered enum ≈ a C++
    /// enum class with operator<.)
    public enum Standing: Int, Sendable, Comparable {
        case failed = 0, notMeasured = 1, measured = 2
        public static func < (a: Standing, b: Standing) -> Bool { a.rawValue < b.rawValue }

        /// From an outcome's stored word ("looked", "notApplicable", "failed")
        /// and the detector. A look counts as a MEASUREMENT only for a
        /// detector whose answer is a function of the bytes alone
        /// (`bytesOnly`: sound) — for it, a later "not applicable" at the
        /// same version can only be a deliberate skip (the background's
        /// "audio-only: structure check only"). The others' answers also
        /// depend on more than the bytes, so a newer "not applicable" may be
        /// a correction and must replace: Verify reads the record's report
        /// card (a card for another size is "not applicable"); structure
        /// asks whether the PATH is an Avid media half (an unreadable MXF
        /// there is "not applicable", elsewhere "could not be read" — Codex
        /// #423-1).
        public init(outcomeState: String, detector: String) {
            switch outcomeState {
            case "looked": self = Self.bytesOnly.contains(detector) ? .measured : .notMeasured
            case "failed": self = .failed
            default: self = .notMeasured
            }
        }

        public static let bytesOnly: Set<String> = [IssueDetectors.sound]
    }

    /// THE ONE REPLACEMENT RULE — the catalog door and the session keeper
    /// (its writes AND its reconciliation against stored runs) all ask it
    /// (Rick's coordinator, 2026-11-30; Codex #420-2):
    ///   - nothing held → store;
    ///   - held by a HIGHER version → `olderVersion`;
    ///   - the SAME version, and the new run says LESS about the bytes than
    ///     what is held (`Standing`) → `keepEarlier`: "could not check"
    ///     never erases an answer, and "not applicable / not checked" never
    ///     erases a measurement, about the same bytes;
    ///   - otherwise → store. That includes a newer version's failure over
    ///     an older good answer: it must be recorded, or `need` (stored
    ///     version lower) would ask for it for ever and the three-attempt
    ///     limit would never be reached.
    /// `stored`: `.failed` also for a held row that cannot be read.
    public static func replacement(storedVersion: Int?, stored: Standing, newVersion: Int, new: Standing) -> Replacement {
        guard let storedVersion else { return .store }
        if storedVersion > newVersion { return .olderVersion }
        if storedVersion == newVersion, new < stored { return .keepEarlier }
        return .store
    }

    /// The `attempts` a row written by a run at `version` carries when it
    /// replaces `stored`: one more than the stored count when the stored row
    /// is a FAILED run at the same version, else 1. The count SATURATES at
    /// the integer limit (Codex #406 F2: `+ 1` on a stored Int.max — which
    /// the table's CHECK allows — trapped the writer; ≈ a checked add that
    /// clamps instead of aborting).
    public static func attempts(replacing stored: Stored?, withVersion version: Int) -> Int {
        guard let stored, stored.failed, stored.version == version else { return 1 }
        let (next, overflowed) = stored.attempts.addingReportingOverflow(1)
        return overflowed ? Int.max : max(1, next)
    }
}
