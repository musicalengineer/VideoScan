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
