// CatalogIssueRunRows.swift (VideoScanCore/Store)
// Issues in catalog.sqlite (schema v1.17, 2026-11-30,
// CatalogIssueRunsSchema.swift): the values that cross the seam, and the
// seam's two halves.
//
// One sentence: "keep each detector's latest answer for a content, and give
// it back exactly as it was written."
//
// Truth rules:
//   * the RUN is what is stored (`report`, the DetectorRun JSON) and what is
//     read back. `worst`, `issue_count`, `summary`, `outcome`, the version
//     and the date columns are DERIVED from that one run here
//     (`IssueRunColumns`), by the one writer — never passed in separately,
//     so a column cannot say one thing and the report another;
//   * a row this build cannot read (report text that is not a DetectorRun,
//     or that names another detector or version than its own key) is never
//     dropped and never read as "no issues": it reads back as a FAILED run
//     for that detector and version (`IssueRunReading.unreadableReason`), so
//     it displays, and `IssueRunNeed` decides whether it is analyzed again
//     (not after three real failures at this version, nor a newer version's
//     row) — the words promise a new look only where the rule will ask;
//   * a NEWER build's row displays: an unknown detector name is a name, an
//     unknown severity is a note, an unknown outcome is failed
//     (MediaIssue.swift's tolerant decoding).
//
// Memory: one row at a time through the cursor reading; a report is a few
// hundred bytes (a clean run ≈ 150) and at most a few KB.
//
// (For Rick: a DTO pair — the struct the writer serializes and the struct
// the reader hydrates — plus the DAO interface a C++ repository would
// declare in its header.)

import Foundation

/// Why a run cannot be stored at all (said before any SQL runs).
public struct IssueRunUnstorable: Error, Sendable, Equatable, CustomStringConvertible {
    public let words: String
    public var description: String { words }
}

extension CatalogRow {

    /// What one run stores in `issue_runs`, every column derived from it
    /// (all but `attempts`, which depends on the row it replaces).
    public struct IssueRunColumns: Sendable, Equatable {
        public var digest: String
        public var detector: String
        public var detectorVersion: Int
        public var policy: String
        /// "looked" / "notApplicable" / "failed".
        public var outcome: String
        /// "minor" / "significant" / "broken"; nil = no issue (notes never count).
        public var worst: String?
        public var issueCount: Int
        public var summary: String?
        /// The DetectorRun as JSON, keys sorted (stable text for one run).
        public var report: String
        /// Whole unix seconds (the DDL's unit); the exact date is in `report`.
        public var analyzedAt: Int64

        /// The key a digest is stored and looked up by: lowercase, and only
        /// when it IS a whole-file SHA-256 (64 hex characters, `content`'s
        /// own CHECK); nil otherwise. Codex #406 F1: SQLite text is bound
        /// NUL-terminated, so `d + "\0x"` reached SQL as `d` — another
        /// content's key. Nothing that is not a digest reaches a statement.
        public static func key(forDigest digest: String) -> String? {
            let lower = digest.lowercased()
            return CatalogRecordDTO.isWholeFileDigest(lower) ? lower : nil
        }

        /// Throws `IssueRunUnstorable` — and nothing is written — for a
        /// digest that is not a whole-file SHA-256; a run with no detector
        /// name, a version under 1 (the table's CHECK), a date that is not a
        /// number, or a value JSON cannot carry (NaN); and a detector,
        /// policy or summary holding a NUL, which the binding would cut
        /// short (Codex #406 F1) — a column must never hold less than the
        /// run says. (`report` is JSON: a NUL inside a sentence is escaped
        /// there and binds whole.)
        public init(run: DetectorRun, digest: String) throws {
            guard let key = Self.key(forDigest: digest) else {
                throw IssueRunUnstorable(words: "'\(digest.prefix(12).filter { !$0.isNewline && $0 != "\0" })…' is not a whole-file SHA-256 (64 hex characters)")
            }
            for (name, value) in [("detector name", run.detector), ("policy", run.policy), ("summary", run.summary ?? "")]
            where value.unicodeScalars.contains("\0") {
                throw IssueRunUnstorable(words: "the run's \(name) holds a NUL character, which the catalog cannot store whole")
            }
            let name = run.detector.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name == run.detector else {
                throw IssueRunUnstorable(words: name.isEmpty ? "the run has no detector name"
                                                             : "the detector name '\(run.detector)' has leading or trailing space")
            }
            guard run.version >= 1 else {
                throw IssueRunUnstorable(words: "detector '\(run.detector)' says version \(run.version); a version is 1 or more")
            }
            let seconds = run.analyzedAt.timeIntervalSince1970.rounded(.down)
            guard seconds.isFinite, abs(seconds) < 1e15 else {
                throw IssueRunUnstorable(words: "detector '\(run.detector)' gave a date that is not a time")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(run), let text = String(data: data, encoding: .utf8) else {
                throw IssueRunUnstorable(words: "the run of detector '\(run.detector)' could not be written as JSON (a number that is not finite?)")
            }
            self.digest = key
            self.detector = run.detector
            self.detectorVersion = run.version
            self.policy = run.policy
            self.outcome = run.outcome.state
            self.worst = run.worst?.rawValue
            self.issueCount = run.issueCount
            self.summary = run.summary
            self.report = text
            self.analyzedAt = Int64(seconds)
        }
    }

    /// One stored `issue_runs` row as read back, verbatim.
    public struct IssueRunReading: Sendable, Equatable {
        public var digest: String
        public var detector: String
        public var detectorVersion: Int
        public var policy: String
        public var outcome: String
        public var worst: String?
        public var issueCount: Int
        public var summary: String?
        public var attempts: Int
        public var report: String
        public var analyzedAt: Int64

        public init(digest: String, detector: String, detectorVersion: Int, policy: String, outcome: String, worst: String?,
                    issueCount: Int, summary: String?, attempts: Int, report: String, analyzedAt: Int64) {
            self.digest = digest
            self.detector = detector
            self.detectorVersion = detectorVersion
            self.policy = policy
            self.outcome = outcome
            self.worst = worst
            self.issueCount = issueCount
            self.summary = summary
            self.attempts = attempts
            self.report = report
            self.analyzedAt = analyzedAt
        }

        /// The failure a row this build cannot read is shown as. It says
        /// only what is known. Whether the row will be analyzed again is the
        /// need rule's to say (`unreadableWords`): not for a row that failed
        /// three times at this version, nor for a newer version's row.
        public static let unreadableReason = "the stored result could not be read"

        /// How to have such a row checked again. Nothing runs by itself: the
        /// background pass is started by hand (Codex #417-10).
        public static let eligibleWords = "eligible to be checked again (Analyze \u{25B8} Issues \u{25B8} Run now, or Check for Issues)"

        /// The sentence for an unreadable row where the detector's current
        /// version is known: the reason, plus — ONLY when `IssueRunNeed.need`
        /// says this row is due — that it is eligible to be checked again and
        /// how; or, in a session that cannot store a run (`cannotStore`: the
        /// session's words), that a new check cannot be stored here. Never a
        /// promise that anything will run (Codex #417-10).
        public static func unreadableWords(stored: IssueRunNeed.Stored, currentVersion: Int, cannotStore: String? = nil) -> String {
            guard IssueRunNeed.need(stored: stored, currentVersion: currentVersion) else { return unreadableReason }
            if let cannotStore { return unreadableReason + "; a new check cannot be stored in this session (\(cannotStore))" }
            return unreadableReason + "; " + eligibleWords
        }

        /// The run this row holds. Never throws: an unreadable report is a
        /// failed run of this row's detector and version, with no issues,
        /// carrying the row's attempts only if the row itself says 'failed'
        /// (else 0: nothing of this version's three tries is spent).
        /// `decoder`: one per pass (the load makes one for the whole table).
        public func decoded(using decoder: JSONDecoder) -> IssueRunDecoded {
            if let run = try? decoder.decode(DetectorRun.self, from: Data(report.utf8)),
               run.detector == detector, run.version == detectorVersion {
                return IssueRunDecoded(run: run, attempts: attempts, readable: true)
            }
            let stand = DetectorRun(detector: detector, version: detectorVersion, policy: policy,
                                    outcome: .failed(reason: Self.unreadableReason),
                                    analyzedAt: Date(timeIntervalSince1970: TimeInterval(analyzedAt)))
            // The stand-in is a failure of THIS reading, not of the detector:
            // only a row whose own outcome column says 'failed' has spent
            // attempts. A look that succeeded (on any try) and was then
            // poisoned has spent none, so the need rule always asks again.
            return IssueRunDecoded(run: stand, attempts: outcome == "failed" ? attempts : 0, readable: false)
        }
    }

    /// A stored row as the app holds it: the run, its attempts, and whether
    /// the report could be read.
    public struct IssueRunDecoded: Sendable, Equatable {
        public var run: DetectorRun
        /// The row's `attempts`; 0 for an unreadable row that was not a failure.
        public var attempts: Int
        /// False: `run` is the failed stand-in, not what a detector wrote.
        public var readable: Bool

        public init(run: DetectorRun, attempts: Int, readable: Bool) {
            self.run = run
            self.attempts = attempts
            self.readable = readable
        }

        /// What `IssueRunNeed` is asked with. An unreadable row is asked
        /// about as a failed one: the rule, not this value, says whether it
        /// is analyzed again.
        public var stored: IssueRunNeed.Stored {
            IssueRunNeed.Stored(version: run.version, outcome: run.outcome.state, attempts: attempts)
        }
    }

    /// What `recordIssueRun` did. Only `.recorded` wrote anything; the
    /// others write nothing and do not throw, so the rest of a batch lands.
    public enum IssueRunLanding: Sendable, Equatable {
        /// The row now holds this run; `attempts` is what it carries.
        case recorded(attempts: Int)
        /// The digest is not a stored `content` row (the foreign key).
        case contentMissing
        /// The stored row came from a HIGHER detector version: a newer
        /// answer is never overwritten by an older detector's.
        case olderVersion(stored: Int)
        /// The run FAILED and the stored row is a good, readable answer of
        /// the same detector version: the earlier answer stays, attempts
        /// are not bumped (`IssueRunNeed.replacement`).
        case keptEarlier
        /// The run itself cannot be stored (`IssueRunUnstorable`'s words).
        case unstorable(String)
    }
}

/// What the app reads of `issue_runs` (every row, any writer).
public protocol CatalogIssueRunReading {
    /// Every row, in (digest, detector) order, one at a time (the primary
    /// key's own order: no sort, nothing held).
    func issueRuns(_ visit: (CatalogRow.IssueRunReading) throws -> Void) throws
    /// The rows of one content (any letter case), in detector order.
    /// O(log n) through the primary key.
    func issueRuns(digest: String) throws -> [CatalogRow.IssueRunReading]
}

/// The one writer, inside one `write` / `writeBlocking`.
public protocol CatalogIssueRunWriting: CatalogIssueRunReading {
    /// Store `run` as the latest answer of its detector for `digest`:
    /// INSERT, or UPDATE of the existing (digest, detector) row in place —
    /// never a DELETE. `attempts` follows `IssueRunNeed.attempts`.
    func recordIssueRun(_ run: DetectorRun, digest: String) throws -> CatalogRow.IssueRunLanding
}
