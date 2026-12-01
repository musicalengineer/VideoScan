// GRDBCatalogRepository+IssueRuns.swift (VideoScanCore/Store)
// `issue_runs` (schema v1.17, CatalogIssueRunRows.swift) on the GRDB
// handles. Raw SQL only (CatalogStoreSensorTests).
//
// The door is an UPSERT: `INSERT … ON CONFLICT (digest, detector) DO
// UPDATE`. That is an UPDATE of the existing row in place — never the
// conflict-resolution form of INSERT that deletes the row in the way
// first (CatalogStoreSensorTests forbids its spelling). Nothing here
// DELETEs.
//
// Which run stays when one is already stored is ONE rule,
// `IssueRunNeed.replacement`, shared with the session keeper: a failed run
// never replaces a good answer of the same version (`.keptEarlier`, no
// attempt counted); an older detector never replaces a newer row.
//
// Order inside the door (refuse before mutating): the run is derived and
// checked, the content is looked up, the stored row is read — and only then
// is the one statement run. Each refusal is a returned landing, not a
// throw, so one bad run never rolls back the rest of a batch; anything the
// engine itself refuses (a CHECK this code did not foresee) still throws
// and rolls the whole transaction back.
//
// Known and accepted (Codex #407, declined 2026-11-30): the READINGS take
// TEXT as GRDB gives it, which ends at a NUL. The door above never writes
// one (Codex #406), so such a row needs a hand with direct SQL access to
// catalog.sqlite — and that hand can as easily write a row that is simply
// valid. A reader cannot tell a forged valid row from a real one; adding
// byte-exact reads would guard one spelling of a forgery and leave the
// rest. Accidental damage (a flipped byte) lands in the cases the reader
// does handle: JSON that no longer decodes, or a key that no longer
// matches its report — shown as failed, analyzed again.
//
// Memory: the whole-table reading is a cursor (one row at a time); the
// per-content reading returns at most one row per detector (a handful).
//
// (For Rick: two DAO reads and one upsert; `?` placeholders are bound
// parameters, never string-spliced values.)

import Foundation
import GRDB

// MARK: - Readings (both handles)

extension GRDBRecordHandle {

    private static var issueRunColumns: String {
        "digest, detector, detector_version, policy, outcome, worst, issue_count, summary, attempts, report, analyzed_at"
    }

    private static func issueRunReading(_ row: Row) -> CatalogRow.IssueRunReading {
        CatalogRow.IssueRunReading(digest: row[0], detector: row[1], detectorVersion: row[2], policy: row[3], outcome: row[4],
                                   worst: row[5], issueCount: row[6], summary: row[7], attempts: row[8], report: row[9],
                                   analyzedAt: row[10])
    }

    func issueRuns(_ visit: (CatalogRow.IssueRunReading) throws -> Void) throws {
        let cursor = try Row.fetchCursor(db, sql: "SELECT \(Self.issueRunColumns) FROM issue_runs ORDER BY digest, detector")
        while let row = try cursor.next() { try visit(Self.issueRunReading(row)) }
    }

    func issueRuns(digest: String) throws -> [CatalogRow.IssueRunReading] {
        // Only a whole-file digest is ever bound (Codex #406 F1): text binds NUL-terminated.
        guard let key = CatalogRow.IssueRunColumns.key(forDigest: digest) else { return [] }
        let statement = try db.cachedStatement(sql: "SELECT \(Self.issueRunColumns) FROM issue_runs WHERE digest = ? ORDER BY detector")
        return try Row.fetchAll(statement, arguments: [key]).map(Self.issueRunReading)
    }
}

extension GRDBReader: CatalogIssueRunReading {}

// MARK: - The door (the transaction)

extension GRDBTransaction: CatalogIssueRunWriting {

    func recordIssueRun(_ run: DetectorRun, digest: String) throws -> CatalogRow.IssueRunLanding {
        let columns: CatalogRow.IssueRunColumns
        do {
            columns = try CatalogRow.IssueRunColumns(run: run, digest: digest)
        } catch let refusal as IssueRunUnstorable {
            return .unstorable(refusal.words)
        }
        let held = try db.cachedStatement(sql: "SELECT 1 FROM content WHERE digest = ?")
        guard try Row.fetchOne(held, arguments: [columns.digest]) != nil else { return .contentMissing }
        let before = try db.cachedStatement(sql: "SELECT detector_version, outcome, attempts FROM issue_runs WHERE digest = ? AND detector = ?")
        let stored = try Row.fetchOne(before, arguments: [columns.digest, columns.detector]).map {
            IssueRunNeed.Stored(version: $0[0], outcome: $0[1], attempts: $0[2])
        }
        // The one replacement rule (IssueRunNeed.replacement). Whether the
        // stored row can be READ is asked only when it decides — a run that
        // says less than a same-version row's outcome column (an unreadable
        // row says nothing: `.failed`).
        var storedStanding = stored.map { IssueRunNeed.Standing(outcomeState: $0.outcome, detector: columns.detector) } ?? .failed
        let newStanding = IssueRunNeed.Standing(outcomeState: columns.outcome, detector: columns.detector)
        if let stored, newStanding < storedStanding, stored.version == columns.detectorVersion {
            let held = try issueRuns(digest: columns.digest).first { $0.detector == columns.detector }
            if held?.decoded(using: JSONDecoder()).readable != true { storedStanding = .failed }
        }
        switch IssueRunNeed.replacement(storedVersion: stored?.version, stored: storedStanding,
                                        newVersion: columns.detectorVersion, new: newStanding) {
        case .olderVersion: return .olderVersion(stored: stored?.version ?? columns.detectorVersion)
        case .keepEarlier: return .keptEarlier
        case .store: break
        }
        let attempts = IssueRunNeed.attempts(replacing: stored, withVersion: columns.detectorVersion)
        let upsert = try db.cachedStatement(sql: """
            INSERT INTO issue_runs (digest, detector, detector_version, policy, outcome, worst, issue_count, summary, attempts, report, analyzed_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (digest, detector) DO UPDATE
               SET detector_version = excluded.detector_version, policy = excluded.policy, outcome = excluded.outcome,
                   worst = excluded.worst, issue_count = excluded.issue_count, summary = excluded.summary,
                   attempts = excluded.attempts, report = excluded.report, analyzed_at = excluded.analyzed_at
            """)
        try upsert.execute(arguments: [columns.digest, columns.detector, columns.detectorVersion, columns.policy, columns.outcome,
                                       columns.worst, columns.issueCount, columns.summary, attempts, columns.report, columns.analyzedAt])
        return .recorded(attempts: attempts)
    }
}
