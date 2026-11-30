// CatalogIssueRunsSchema.swift (VideoScanCore/Store)
// Schema v1.17, migration `v13_issue_runs`. Rick approved `issue_runs`
// 2026-11-30 (docs/DECISIONS.md "Issues: the issue_runs table is approved";
// DDL docs/design/issues.md §6) and `av_sync_results` 2026-11-28/29
// (DECISIONS "Sound Grade's tables are approved"; DDL
// docs/design/sound_grade.md §7). `sound_grades` is NOT created:
// `issue_runs` replaced it (DECISIONS 2026-11-29 "Issues").
// ADDITIVE ONLY — two new tables and one partial index, together so the
// schema version is raised ONCE, to 18, and a build that does not know the
// tables refuses the file instead of writing around them. No earlier table,
// trigger, index or CHECK changes. Verbatim in
// docs/design/catalog_sqlite_schema_v1.sql §22 (CatalogDataSchemaTests diffs
// the two).
//
// `issue_runs` — one row per CONTENT (whole-file SHA-256) per DETECTOR:
// what that detector found, and with which version.
//   * a newer run of the same detector REPLACES the row in place (an
//     UPDATE through the upsert door); nothing here is ever deleted;
//   * `worst`, `issue_count`, `summary` are DERIVED from the run by the one
//     writer (CatalogIssueRunRows.swift) so SQL can sort, filter and count
//     without parsing `report`;
//   * `report` is the DetectorRun JSON. The DDL has no json_valid CHECK (as
//     approved), so the reader copes with text that is not JSON.
// `av_sync_results` — one row per (processed, original, policy): the pair
// result of the audio/video sync analysis. Created here; its reader and
// writer come with that feature (no door yet — nothing writes it).
//
// Cost: two CREATE TABLEs and one CREATE INDEX on empty tables — no row of
// any existing table is read or written; O(1) whatever the catalog's size.
//
// (For Rick: `PRIMARY KEY (digest, detector)` is a std::map keyed by the
// pair; the partial index is a second map holding only the rows that have
// an issue, so "which files are broken?" never walks the clean ones.)

enum CatalogIssueRunsSchema {

    /// Names are permanent: renaming one re-runs it.
    static let migrationID = "v13_issue_runs"

    /// `catalog_state.schema_version` once this migration has run.
    static let schemaVersion = 18

    static let statements: [String] = [
        """
        CREATE TABLE issue_runs (
          digest            TEXT NOT NULL REFERENCES content(digest) ON DELETE RESTRICT,
          detector          TEXT NOT NULL,                        -- 'sound', 'structure', 'checkMedia', …
          detector_version  INTEGER NOT NULL CHECK (detector_version >= 1),
          policy            TEXT NOT NULL,                        -- the detector's policy identity
          outcome           TEXT NOT NULL CHECK (outcome IN ('looked','notApplicable','failed')),
          worst             TEXT CHECK (worst IN ('minor','significant','broken')),  -- NULL: no issue
          issue_count       INTEGER NOT NULL DEFAULT 0 CHECK (issue_count >= 0),     -- notes are not counted
          summary           TEXT,                                 -- sound: 'A' / 'B' / 'C'
          attempts          INTEGER NOT NULL DEFAULT 1 CHECK (attempts >= 1),
          report            TEXT NOT NULL,                        -- DetectorRun JSON (issues, evidence, the detector's numbers)
          analyzed_at       INTEGER NOT NULL,
          PRIMARY KEY (digest, detector)
        ) STRICT
        """,
        """
        CREATE INDEX issue_runs_worst ON issue_runs(worst) WHERE worst IS NOT NULL
        """,
        """
        CREATE TABLE av_sync_results (
          processed_digest  TEXT NOT NULL REFERENCES content(digest),
          original_digest   TEXT NOT NULL REFERENCES content(digest),
          policy            TEXT NOT NULL,
          analyzer_version  INTEGER NOT NULL,
          report            TEXT NOT NULL,                       -- AVSyncReport JSON
          measured_at       TEXT NOT NULL,
          PRIMARY KEY (processed_digest, original_digest, policy)
        ) STRICT
        """,
    ]

    /// Run after `statements`, inside the same migration.
    static let versionBump: [String] = [
        "UPDATE catalog_state SET schema_version = \(schemaVersion) WHERE singleton = 1",
        "PRAGMA user_version = \(schemaVersion)",
    ]
}
