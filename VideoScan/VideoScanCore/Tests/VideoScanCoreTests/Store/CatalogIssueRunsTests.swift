// CatalogIssueRunsTests.swift
// Issues stage 3 in catalog.sqlite (schema v1.17 = version 18, migration
// `v13_issue_runs`; CatalogIssueRunsSchema.swift, CatalogIssueRunRows.swift,
// GRDBCatalogRepository+IssueRuns.swift). Rick approved `issue_runs`
// 2026-11-30 and `av_sync_results` 2026-11-28/29 (docs/DECISIONS.md).
//   LOGIC      — one row per (content, detector); a second run of the same
//                detector REPLACES the row in place (never a delete, never a
//                second row); another detector is another row; worst /
//                issue_count / summary are the run's; attempts climbs on a
//                failed run at the same version and resets otherwise; a run
//                from an OLDER detector version than the stored one is not
//                written; a digest in any case is the same content.
//   GUARDS     — the CHECKs, STRICT, the primary key and the foreign key
//                refuse what the DDL says they refuse; a content with a row
//                cannot be deleted; `av_sync_results` takes a pair row and
//                refuses a stranger digest.
//   ISOLATION  — a digest that is not content, a run with no detector name
//                or a version under 1 land NOTHING and say why (no throw, so
//                the rest of a batch still lands); a report that is not JSON
//                (STRICT cannot stop that) reads back verbatim and decodes as
//                a failed run, never a throw; a read-only open refuses.
//   TRUTH      — what is read back after close and reopen equals the run
//                that was written.
//   SCALE      — 100k contents × 3 detectors: written, read whole and
//                decoded, 1,000 per-content lookups, inside budgets.
// Migration: CatalogIssueRunsMigrationTests below (17 → 18 on a populated
// file keeps every row; fresh; reopen; the migration run twice).
// One condition per #expect. Synthetic digests and sentences only.

import Foundation
import GRDB
import Testing
@testable import VideoScanCore

private func hex(_ n: Int) -> String { String(format: "%064x", n) }

private let analyzedAt = Date(timeIntervalSince1970: 1_796_000_000)

private func issue(_ severity: IssueSeverity, _ n: Int = 0) -> MediaIssue {
    MediaIssue(kind: "structure.synthetic\(n)", severity: severity, sentence: "Synthetic finding \(n)",
               evidence: [IssueEvidence(label: "Length", value: "19:27")], whereSeconds: [Double(n)])
}

private func run(_ detector: String = "structure", version: Int = 1, _ severities: [IssueSeverity] = [],
                 outcome: DetectorRun.Outcome = .looked, summary: String? = nil, at: Date = analyzedAt) -> DetectorRun {
    DetectorRun(detector: detector, version: version, policy: "v\(version)", outcome: outcome, summary: summary,
                issues: severities.enumerated().map { issue($0.element, $0.offset) }, analyzedAt: at)
}

/// `count` content rows hex(1)…hex(count), raw (one transaction).
private func seedContent(_ url: URL, count: Int) throws {
    try DatabaseQueue(path: url.path).inDatabase { db in
        try db.inTransaction {
            let statement = try db.makeStatement(sql: "INSERT INTO content (digest, byte_count, first_seen_at, first_seen_how) VALUES (?, 100, 1700000000, 'rescan')")
            for n in 1...count { try statement.execute(arguments: [hex(n)]) }
            return .commit
        }
    }
}

private func openStore(_ fixture: StoreFixture) async throws -> GRDBCatalogRepository {
    let repository = GRDBCatalogRepository(host: "test-host", durability: .volatileForTests)
    let opened = await repository.open(at: fixture.url)
    try #require(opened == .readWrite)
    return repository
}

/// Collects what a write body returns (the body is `@Sendable`; the test
/// reads it only after the awaited write returns).
private final class LandingBox: @unchecked Sendable {
    var values: [CatalogRow.IssueRunLanding] = []
}

private func record(_ repository: GRDBCatalogRepository, _ items: [(Int, DetectorRun)]) async -> [CatalogRow.IssueRunLanding] {
    let box = LandingBox()
    let outcome = await repository.write(as: .ui) { tx in
        box.values = []
        for (n, run) in items { box.values.append(try tx.recordIssueRun(run, digest: hex(n))) }
    }
    if case .committed = outcome { return box.values }
    Issue.record("the write did not commit: \(outcome)")
    return []
}

private func rows(_ repository: GRDBCatalogRepository, _ n: Int) async throws -> [CatalogRow.IssueRunReading] {
    try await repository.read { try $0.issueRuns(digest: hex(n)) }
}

/// nil = accepted; else the engine's words.
private func refusal(_ url: URL, _ sql: String) -> String? {
    do {
        try DatabaseQueue(path: url.path).inDatabase { db in try db.execute(sql: sql) }
        return nil
    } catch {
        return ChecksRun.words(error)
    }
}

private func scalar(_ url: URL, _ sql: String) throws -> Int? {
    try DatabaseQueue(path: url.path).inDatabase { db in try Int.fetchOne(db, sql: sql) }
}

@Suite("CatalogIssueRuns")
struct CatalogIssueRunsTests {

    // MARK: - Logic

    @Test func aRunLandsAsOneRowWithItsDerivedColumnsAndReadsBackAsTheRun() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        let written = run("sound", version: 2, [.note, .minor, .significant], summary: "B")
        #expect(await record(repository, [(1, written)]) == [.recorded(attempts: 1)])
        let read = try await rows(repository, 1)
        #expect(read.count == 1)
        #expect(read.first?.detector == "sound")
        #expect(read.first?.detectorVersion == 2)
        #expect(read.first?.policy == "v2")
        #expect(read.first?.outcome == "looked")
        #expect(read.first?.worst == "significant")
        #expect(read.first?.issueCount == 2, "notes are not counted")
        #expect(read.first?.summary == "B")
        #expect(read.first?.attempts == 1)
        #expect(read.first?.analyzedAt == 1_796_000_000)
        #expect(read.first?.decoded(using: JSONDecoder()).run == written)
        #expect(try await rows(repository, 2).isEmpty, "a content nothing looked at has no row")
        await repository.close()
    }

    @Test func aSecondRunOfTheSameDetectorReplacesTheRowInPlaceAndAnotherDetectorIsAnotherRow() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 1)
        let repository = try await openStore(fixture)
        _ = await record(repository, [(1, run("structure", version: 1, [.broken]))])
        let firstRowID = try scalar(fixture.url, "SELECT rowid FROM issue_runs")
        _ = await record(repository, [(1, run("structure", version: 2, [])), (1, run("sound", version: 3, [.minor], summary: "B"))])
        let read = try await rows(repository, 1)
        #expect(read.map(\.detector) == ["sound", "structure"], "in detector order")
        #expect(read.last?.detectorVersion == 2)
        #expect(read.last?.worst == nil, "the newer version's clean run overwrote the broken one")
        #expect(read.last?.issueCount == 0)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM issue_runs") == 2)
        #expect(try scalar(fixture.url, "SELECT rowid FROM issue_runs WHERE detector = 'structure'") == firstRowID,
                "replaced in place (an UPDATE of the same row), never deleted and re-inserted")
        await repository.close()
    }

    @Test func attemptsClimbOnAFailedRunAtTheSameVersionAndResetOtherwise() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 1)
        let repository = try await openStore(fixture)
        let failed = run("sound", version: 2, outcome: .failed(reason: "timed out"))
        #expect(await record(repository, [(1, failed)]) == [.recorded(attempts: 1)])
        #expect(await record(repository, [(1, failed)]) == [.recorded(attempts: 2)])
        #expect(await record(repository, [(1, failed)]) == [.recorded(attempts: 3)])
        #expect(try await rows(repository, 1).first?.attempts == 3)
        #expect(await record(repository, [(1, run("sound", version: 2, [.minor]))]) == [.recorded(attempts: 4)],
                "the stored row was a failure at this version: the run that finally looked is the fourth attempt")
        #expect(await record(repository, [(1, failed)]) == [.keptEarlier], "the stored row is now a good answer of this version: a failure does not replace it")
        #expect(try await rows(repository, 1).first?.attempts == 4)
        #expect(await record(repository, [(1, run("sound", version: 3, outcome: .failed(reason: "timed out")))]) == [.recorded(attempts: 1)],
                "another version: reset")
        // Both in ONE transaction: the second sees the first.
        #expect(await record(repository, [(1, run("sound", version: 4, outcome: .failed(reason: "x"))),
                                          (1, run("sound", version: 4, outcome: .failed(reason: "y")))])
                == [.recorded(attempts: 1), .recorded(attempts: 2)])
        await repository.close()
    }

    @Test func aRunFromAnOlderDetectorVersionThanTheStoredOneIsNotWritten() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 1)
        let repository = try await openStore(fixture)
        let newer = run("structure", version: 3, [.significant])
        _ = await record(repository, [(1, newer)])
        #expect(await record(repository, [(1, run("structure", version: 2, []))]) == [.olderVersion(stored: 3)])
        #expect(try await rows(repository, 1).first?.decoded(using: JSONDecoder()).run == newer, "the newer answer is kept")
        #expect(await record(repository, [(1, run("structure", version: 3, []))]) == [.recorded(attempts: 1)],
                "the same version replaces (a fresh look wins)")
        await repository.close()
    }

    @Test func aFailedRunNeverReplacesAGoodAnswerOfTheSameVersionAndBumpsNoAttempts() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        let good = run("sound", version: 2, [.minor], summary: "B")
        let failed = run("sound", version: 2, outcome: .failed(reason: "the drive went away"))
        _ = await record(repository, [(1, good)])
        #expect(await record(repository, [(1, failed), (2, failed)]) == [.keptEarlier, .recorded(attempts: 1)],
                "the good answer stays; the content with no answer records the failure")
        let kept = try await rows(repository, 1)
        #expect(kept.first?.decoded(using: JSONDecoder()).run == good)
        #expect(kept.first?.attempts == 1, "attempts are not bumped")
        // A NEWER version's failure is recorded over the older good answer (else it is retried for ever).
        #expect(await record(repository, [(1, run("sound", version: 3, outcome: .failed(reason: "timed out")))]) == [.recorded(attempts: 1)])
        #expect(try await rows(repository, 1).first?.outcome == "failed")
        // A stored row that says 'looked' but cannot be READ is no good answer: the failure replaces it
        // (so the attempts are counted and the retries end).
        _ = await record(repository, [(2, good)])
        #expect(refusal(fixture.url, "UPDATE issue_runs SET report = 'not json' WHERE digest = '\(hex(2))'") == nil)
        #expect(await record(repository, [(2, failed)]) == [.recorded(attempts: 1)])
        #expect(await record(repository, [(2, failed)]) == [.recorded(attempts: 2)])
        await repository.close()
    }

    @Test func aDigestInAnyCaseIsTheSameContent() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 0xabc)
        let repository = try await openStore(fixture)
        let upper = hex(0xabc).uppercased()
        let box = LandingBox()
        _ = await repository.write(as: .ui) { tx in box.values = [try tx.recordIssueRun(run(), digest: upper)] }
        #expect(box.values == [.recorded(attempts: 1)])
        let read = try await repository.read { try $0.issueRuns(digest: upper) }
        #expect(read.map(\.digest) == [hex(0xabc)])
        await repository.close()
    }

    @Test func theWholeTableReadingVisitsEveryRowInDigestThenDetectorOrder() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 3)
        let repository = try await openStore(fixture)
        _ = await record(repository, [(2, run("structure")), (1, run("structure")), (2, run("sound")), (3, run("checkMedia"))])
        let all = try await repository.read { reader -> [String] in
            var out: [String] = []
            try reader.issueRuns { out.append("\($0.digest.suffix(1)):\($0.detector)") }
            return out
        }
        #expect(all == ["1:structure", "2:sound", "2:structure", "3:checkMedia"])
        await repository.close()
    }

    // MARK: - Isolation: what the door refuses, without a throw

    @Test func aDigestThatIsNotContentAndARunTheTableCannotHoldLandNothingAndTheRestOfTheBatchStillLands() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        let landings = await record(repository, [(99, run()), (1, run("", version: 1)), (1, run("sound", version: 0)), (2, run("structure", [.minor]))])
        #expect(landings.count == 4)
        #expect(landings.first == .contentMissing)
        guard case .unstorable(let noName)? = landings.dropFirst().first else { Issue.record("expected .unstorable, got \(landings)"); return }
        #expect(noName.contains("no detector name"))
        guard case .unstorable(let badVersion)? = landings.dropFirst(2).first else { Issue.record("expected .unstorable, got \(landings)"); return }
        #expect(badVersion.contains("version 0"))
        #expect(landings.last == .recorded(attempts: 1))
        #expect(try scalar(fixture.url, "SELECT count(*) FROM issue_runs") == 1)
        #expect(try await rows(repository, 99).isEmpty)
        await repository.close()
    }

    /// STRICT stops a wrong TYPE; nothing stops report text that is not
    /// JSON (the DDL has no json_valid CHECK, by design §6). The reader must
    /// cope: verbatim back, decoded as a failed run.
    @Test func aReportThatIsNotJSONReadsBackVerbatimAndDecodesAsAFailedRunAndNeverThrows() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        _ = await record(repository, [(1, run("structure", version: 2, [.broken])), (2, run("structure", version: 2, [.minor]))])
        #expect(refusal(fixture.url, "UPDATE issue_runs SET report = '{not json' WHERE digest = '\(hex(1))'") == nil)
        let read = try await rows(repository, 1)
        #expect(read.first?.report == "{not json")
        let decoded = try #require(read.first).decoded(using: JSONDecoder())
        #expect(!decoded.readable)
        #expect(decoded.run.outcome == .failed(reason: CatalogRow.IssueRunReading.unreadableReason))
        #expect(decoded.run.issues.isEmpty)
        #expect(try await rows(repository, 2).first?.decoded(using: JSONDecoder()).readable == true, "the neighbour is untouched")
        // A fresh run of the same detector repairs the row.
        #expect(await record(repository, [(1, run("structure", version: 2, [.broken]))]) == [.recorded(attempts: 1)])
        #expect(try await rows(repository, 1).first?.decoded(using: JSONDecoder()).readable == true)
        await repository.close()
        // The poisoned file itself still opens (bad JSON is not an integrity fault).
        #expect(refusal(fixture.url, "UPDATE issue_runs SET report = 'x'") == nil)
        let again = GRDBCatalogRepository(host: "test-host", durability: .volatileForTests)
        #expect(await again.open(at: fixture.url) == .readWrite)
        await again.close()
    }

    @Test func aReadOnlyOpenRefusesARun() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 1)
        let repository = GRDBCatalogRepository(host: "test-host", durability: .volatileForTests)
        let opened = await repository.openReadOnly(at: fixture.url, reason: "test: a viewer")
        guard case .readOnly = opened else { Issue.record("expected .readOnly, got \(opened)"); return }
        let outcome = await repository.write(as: .ui) { tx in _ = try tx.recordIssueRun(run(), digest: hex(1)) }
        guard case .refused = outcome else { Issue.record("expected .refused, got \(outcome)"); return }
        #expect(try await rows(repository, 1).isEmpty)
        await repository.close()
    }

    // MARK: - Codex cycle #406

    @Test func codex406ANulSuffixedDigestOrDetectorNeverReachesAnotherRow() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        let old = run("structure", version: 1, [.broken])
        _ = await record(repository, [(1, old)])
        let box = LandingBox()
        _ = await repository.write(as: .ui) { tx in
            box.values = [try tx.recordIssueRun(run("structure", version: 2, []), digest: hex(1) + "\u{0}missing"),
                          try tx.recordIssueRun(run("structure\u{0}other", version: 2, []), digest: hex(1)),
                          try tx.recordIssueRun(run("sound", version: 3, [.minor], summary: "B\u{0}C"), digest: hex(1)),
                          try tx.recordIssueRun(run("sound", version: 3, [.minor], summary: "B"), digest: hex(2))]
        }
        #expect(box.values.count == 4)
        for landing in box.values.prefix(3) {
            guard case .unstorable = landing else { Issue.record("expected .unstorable, got \(landing)"); continue }
        }
        #expect(box.values.last == .recorded(attempts: 1), "the valid neighbour lands")
        let kept = try await rows(repository, 1)
        #expect(kept.count == 1)
        #expect(kept.first?.decoded(using: JSONDecoder()).run == old, "the stored answer was not overwritten")
        let suffixed = hex(1) + "\u{0}x"
        #expect(try await repository.read { try $0.issueRuns(digest: suffixed) }.isEmpty, "a reading by something that is not a digest finds nothing")
        #expect(try await repository.read { try $0.issueRuns(digest: "not a digest") }.isEmpty)
        await repository.close()
    }

    @Test func codex406AnAttemptsCountAtTheIntegerLimitIsStoredAndNeverTraps() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        let failed = run("sound", version: 2, outcome: .failed(reason: "timed out"))
        _ = await record(repository, [(1, failed)])
        #expect(refusal(fixture.url, "UPDATE issue_runs SET attempts = 9223372036854775807") == nil, "the approved CHECK allows it")
        #expect(await record(repository, [(1, failed), (2, failed)]) == [.recorded(attempts: Int.max), .recorded(attempts: 1)])
        #expect(try await rows(repository, 1).first?.attempts == Int.max)
        #expect(await repository.write(as: .ui) { _ in } != .refused(reason: ""), "the catalog still takes writes")
        await repository.close()
    }

    // MARK: - Guards: the DDL itself

    @Test func theChecksStrictThePrimaryKeyAndTheForeignKeyHold() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        let repository = try await openStore(fixture)
        _ = await record(repository, [(1, run("structure", [.minor]))])
        await repository.close()
        func insert(_ digest: Int = 2, detector: String = "'sound'", version: String = "1", outcome: String = "'looked'", worst: String = "NULL",
                    count: String = "0", attempts: String = "1", report: String = "'{}'", at: String = "1") -> String? {
            refusal(fixture.url, """
                INSERT INTO issue_runs (digest, detector, detector_version, policy, outcome, worst, issue_count, attempts, report, analyzed_at)
                VALUES ('\(hex(digest))', \(detector), \(version), 'v1', \(outcome), \(worst), \(count), \(attempts), \(report), \(at))
                """)
        }
        #expect(insert(version: "0")?.contains("CHECK constraint failed") == true, "detector_version >= 1")
        #expect(insert(outcome: "'graded'")?.contains("CHECK constraint failed") == true, "outcome is one of three words")
        #expect(insert(worst: "'note'")?.contains("CHECK constraint failed") == true, "a note is never the worst")
        #expect(insert(worst: "'catastrophic'")?.contains("CHECK constraint failed") == true)
        #expect(insert(count: "-1")?.contains("CHECK constraint failed") == true, "issue_count >= 0")
        #expect(insert(attempts: "0")?.contains("CHECK constraint failed") == true, "attempts >= 1")
        #expect(insert(version: "'two'") != nil, "STRICT: detector_version is an INTEGER")
        #expect(insert(at: "'yesterday'") != nil, "STRICT: analyzed_at is an INTEGER")
        #expect(insert(report: "NULL")?.contains("NOT NULL constraint failed") == true)
        #expect(insert(7) == "FOREIGN KEY constraint failed", "a run is only ever stored for a content the catalog holds")
        #expect(insert(1, detector: "'structure'")?.contains("UNIQUE constraint failed") == true, "one row per (content, detector)")
        #expect(insert(worst: "'broken'", count: "3") == nil, "a well-formed row is accepted")
        #expect(refusal(fixture.url, "DELETE FROM content WHERE digest = '\(hex(1))'") == "FOREIGN KEY constraint failed", "a run pins its content")
        let plan = try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT digest FROM issue_runs WHERE worst = 'broken'").map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("issue_runs_worst") }, "the partial index serves 'which files are broken?': \(plan)")
    }

    @Test func avSyncResultsTakesAPairRowAndRefusesAStrangerAndADuplicate() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 2)
        func insert(_ processed: Int, _ original: Int, version: String = "1", policy: String = "'v1'") -> String? {
            refusal(fixture.url, """
                INSERT INTO av_sync_results (processed_digest, original_digest, policy, analyzer_version, report, measured_at)
                VALUES ('\(hex(processed))', '\(hex(original))', \(policy), \(version), '{}', '2026-11-30T12:00:00Z')
                """)
        }
        #expect(insert(1, 2) == nil)
        #expect(insert(1, 2)?.contains("UNIQUE constraint failed") == true, "one row per (processed, original, policy)")
        #expect(insert(1, 2, policy: "'v2'") == nil, "another policy is another row")
        #expect(insert(1, 9) == "FOREIGN KEY constraint failed")
        #expect(insert(9, 2) == "FOREIGN KEY constraint failed")
        #expect(insert(2, 1, version: "'one'") != nil, "STRICT: analyzer_version is an INTEGER")
        #expect(refusal(fixture.url, "DELETE FROM content WHERE digest = '\(hex(2))'") == "FOREIGN KEY constraint failed", "a pair result pins both contents")
    }

    // MARK: - Truth through a relaunch

    @Test func whatIsReadBackAfterCloseAndReopenEqualsWhatWasWritten() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        try seedContent(fixture.url, count: 3)
        let written: [(Int, DetectorRun)] = [
            (1, run("structure", version: 2, [.broken, .note])),
            (1, run("sound", version: 3, [.minor, .minor], summary: "B", at: Date(timeIntervalSince1970: 1_796_000_123.5))),
            (2, run("sound", version: 3, outcome: .notApplicable(reason: "audio-only: structure check only"))),
            (3, run("checkMedia", version: 1, outcome: .failed(reason: "the decode stopped early"))),
        ]
        let first = try await openStore(fixture)
        #expect(await record(first, written).count == 4)
        await first.close()
        let second = try await openStore(fixture)
        let decoder = JSONDecoder()
        for (n, expected) in written {
            let read = try await rows(second, n).map { $0.decoded(using: decoder) }
            #expect(read.first { $0.run.detector == expected.detector }?.run == expected)
        }
        #expect(try scalar(fixture.url, "SELECT count(*) FROM issue_runs WHERE worst = 'broken'") == 1, "countable without parsing JSON")
        #expect(try scalar(fixture.url, "SELECT count(*) FROM issue_runs WHERE summary = 'B'") == 1)
        await second.close()
    }

    // MARK: - Scale

    /// 100k contents × 3 detectors = 300k rows (the corpus is ~6k files; 50×
    /// headroom). Budgets (Debug): the write 60 s; the whole-table read WITH
    /// every report decoded 20 s (what the store's one load does, off the
    /// main thread); 1,000 per-content lookups 2 s — a scan per lookup
    /// would be minutes. Measured 2026-11-30 on the M5 Ultra under load 17:
    /// 8.7 s, 1.3 s, 0.02 s. Load-aware.
    @Test(.timeLimit(.minutes(6)), .tags(.quietMachine))
    func oneHundredThousandContentsThreeDetectorsInsideBudgets() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        let n = 100_000
        try seedContent(fixture.url, count: n)
        let repository = try await openStore(fixture)
        let clock = ContinuousClock()
        var outcome: CatalogWriteOutcome?
        let loadBeforeWrite = TimingBudget.sampleLoad()
        let write = await clock.measure {
            outcome = await repository.write(as: .ui) { tx in
                for i in 1...n {
                    let d = hex(i)
                    _ = try tx.recordIssueRun(run("structure", version: 2, i % 50 == 0 ? [.broken] : []), digest: d)
                    _ = try tx.recordIssueRun(run("sound", version: 3, i % 10 == 0 ? [.minor, .note] : [.note], summary: i % 10 == 0 ? "B" : "A"), digest: d)
                    _ = try tx.recordIssueRun(run("checkMedia", version: 1, outcome: .notApplicable(reason: "no report card")), digest: d)
                }
            }
        }
        #expect(outcome == .committed(generation: 1))
        var count = 0, unreadable = 0, issues = 0
        let loadBeforeRead = TimingBudget.sampleLoad()
        let reading = try await clock.measure {
            (count, unreadable, issues) = try await repository.read { reader -> (Int, Int, Int) in
                let decoder = JSONDecoder()
                var c = 0, u = 0, i = 0
                try reader.issueRuns { row in
                    let decoded = row.decoded(using: decoder)
                    c += 1
                    if !decoded.readable { u += 1 }
                    i += decoded.run.issueCount
                }
                return (c, u, i)
            }
        }
        #expect(count == 3 * n)
        #expect(unreadable == 0)
        #expect(issues == n / 50 + n / 10)
        let probe = (0..<1_000).map { hex(1 + $0 * 97) }
        var found = 0
        let loadBeforeLookup = TimingBudget.sampleLoad()
        let lookup = try await clock.measure {
            found = try await repository.read { reader in try probe.reduce(0) { $0 + (try reader.issueRuns(digest: $1).count) } }
        }
        print("[issue-runs] 100k × 3: write \(write), whole read + decode \(reading), 1,000 lookups \(lookup) (\(TimingBudget.loadDescription()))")
        #expect(found == 3_000)
        expectWithinTimingBudget("300k issue runs written", measured: write, budget: .seconds(60), loadBefore: loadBeforeWrite)
        expectWithinTimingBudget("300k issue runs read and decoded", measured: reading, budget: .seconds(20), loadBefore: loadBeforeRead)
        expectWithinTimingBudget("1,000 per-content issue-run lookups", measured: lookup, budget: .seconds(2), loadBefore: loadBeforeLookup)
        await repository.close()
    }
}

// MARK: - Migration 17 → 18

@Suite("CatalogIssueRunsMigration — v17 → v18 adds issue_runs and av_sync_results and changes nothing else", .serialized)
struct CatalogIssueRunsMigrationTests {

    /// Every migration before `v13_issue_runs`, the real statements.
    private static func seventeenMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration(CatalogBookkeepingSchema.migrationID, foreignKeyChecks: .immediate) { db in
            for statement in CatalogBookkeepingSchema.statements { try db.execute(sql: statement) }
            try db.execute(sql: "PRAGMA user_version = 7")
            try db.execute(sql: "INSERT INTO catalog_state (singleton, schema_version) VALUES (1, 7)")
            try db.execute(sql: "INSERT INTO generations (id, generation, saved_at, saved_from_host) VALUES (1, 0, 1, 'v1.16')")
            try db.execute(sql: "INSERT INTO generation_history (generation, committed_at, host, writer, files_live, files_total) VALUES (0, 1, 'v1.16', 'create', 0, 0)")
        }
        let later: [(String, [String])] = [
            (CatalogDataSchema.migrationID, CatalogDataSchema.statements),
            (CatalogLiveWritesSchema.migrationID, CatalogLiveWritesSchema.statements + CatalogLiveWritesSchema.versionBump),
            (CatalogPendingRowsSchema.migrationID, CatalogPendingRowsSchema.statements + CatalogPendingRowsSchema.versionBump),
            (CatalogCommitB22Schema.migrationID, CatalogCommitB22Schema.statements + CatalogCommitB22Schema.versionBump),
            (CatalogFolderKindSchema.migrationID, CatalogFolderKindSchema.statements + CatalogFolderKindSchema.versionBump),
            (CatalogDecisionTablesSchema.migrationID, CatalogDecisionTablesSchema.statements + CatalogDecisionTablesSchema.versionBump),
            (CatalogProvenanceRolesSchema.migrationID, CatalogProvenanceRolesSchema.statements + CatalogProvenanceRolesSchema.versionBump),
            (CatalogProvenanceAssertionsSchema.migrationID,
             CatalogProvenanceAssertionsSchema.statements + CatalogProvenanceAssertionsSchema.versionBump),
            (CatalogSoundAttemptsSchema.migrationID, CatalogSoundAttemptsSchema.statements + CatalogSoundAttemptsSchema.versionBump),
            (CatalogPublicMarksSchema.migrationID, CatalogPublicMarksSchema.statements + CatalogPublicMarksSchema.versionBump),
        ]
        for (id, statements) in later {
            migrator.registerMigration(id, foreignKeyChecks: .immediate) { db in
                for statement in statements { try db.execute(sql: statement) }
            }
        }
        migrator.registerMigration(CatalogAudioStatusSchema.migrationID, foreignKeyChecks: .immediate) { db in
            try CatalogAudioStatusSchema.run(db)
        }
        return migrator
    }

    /// A schema-17 file as the previous build left it, POPULATED: contents,
    /// and rows in the side tables the last four migrations added or rebuilt.
    private static func seventeenFixture(contents: Int) throws -> StoreFixture {
        let fixture = StoreFixture(kind: .grdb, directory: try StoreFixture.temporaryDirectory())
        let queue = try DatabaseQueue(path: fixture.url.path)
        try seventeenMigrator().migrate(queue)
        try queue.inDatabase { db in
            try db.inTransaction {
                for n in 1...contents {
                    let d = hex(n)
                    try db.execute(sql: "INSERT INTO content (digest, byte_count, first_seen_at, first_seen_how) VALUES (?, 100, 1700000000, 'rescan')", arguments: [d])
                    try db.execute(sql: "INSERT INTO media_checks (digest, kind, status, note, checked_at) VALUES (?, 'audio', ?, '', ?)",
                                   arguments: [d, ["ok", "damaged", "attention", "unverified"][n % 4], 1_790_000_000 + n])
                    try db.execute(sql: "INSERT INTO media_checks (digest, kind, status, note, checked_at, card) VALUES (?, 'reportCard', 'full', '', ?, ?)",
                                   arguments: [d, 1_790_000_000 + n, "{\"tier\":\"full\",\"n\":\(n)}"])
                    try db.execute(sql: "INSERT INTO public_marks (digest, is_public, decided_at) VALUES (?, ?, 1794000000)", arguments: [d, n % 2])
                    try db.execute(sql: "INSERT INTO provenance_roles (digest, role, decided_at) VALUES (?, 'master', 1700000000)", arguments: [d])
                    try db.execute(sql: "INSERT INTO sound_attempts (digest, engine_version, outcome, attempts, last_at) VALUES (?, 3, 'failed', 2, 1790000000)", arguments: [d])
                }
                return .commit
            }
        }
        try queue.close()
        try fixture.writeHighWater("0")
        return fixture
    }

    /// Every row of every user table but the two the migration is MEANT to
    /// touch (the migration ledger, and catalog_state's version), as text.
    private static func everyRow(_ url: URL) throws -> [String: [String]] {
        try DatabaseQueue(path: url.path).inDatabase { db in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'
                   AND name NOT IN ('grdb_migrations', 'catalog_state', 'issue_runs', 'av_sync_results')
                   AND name NOT LIKE 'content\\_text\\_fts%' ESCAPE '\\' ORDER BY name
                """)
            var out: [String: [String]] = [:]
            for table in tables {
                out[table] = try Row.fetchAll(db, sql: "SELECT * FROM \(table)").map { row in
                    row.databaseValues.map { "\($0)" }.joined(separator: "|")
                }.sorted()
            }
            return out
        }
    }

    private static func schemaRows(_ url: URL) throws -> [String] {
        try DatabaseQueue(path: url.path).inDatabase { db in
            try Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY type, name")
                .map { "\($0[0] as String):\($0[1] as String):\($0[2] as String) \($0[3] as String? ?? "")" }
        }
    }

    private static func open(_ url: URL) async -> CatalogOpenOutcome {
        let repository = GRDBCatalogRepository(host: "issue-runs", durability: .volatileForTests)
        let opened = await repository.open(at: url)
        await repository.close()
        return opened
    }

    private static func tableSQL(_ url: URL, _ name: String) throws -> String? {
        try DatabaseQueue(path: url.path).inDatabase { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = ?", arguments: [name])
        }
    }

    @Test("a POPULATED schema-17 file opens at 18: every existing row of every table is the row it was, both new tables are there and empty, integrity and foreign keys ok")
    func aPopulatedSeventeenFileMigratesWithEveryRowKept() async throws {
        let fixture = try Self.seventeenFixture(contents: 40)
        defer { fixture.remove() }
        let before = try Self.everyRow(fixture.url)
        let schemaBefore = try Self.schemaRows(fixture.url)
        try #require(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 17)
        try #require(try scalar(fixture.url, "SELECT count(*) FROM sqlite_master WHERE name IN ('issue_runs', 'av_sync_results')") == 0)
        try #require(before["content"]?.count == 40)
        try #require(before["media_checks"]?.count == 80)
        try #require(before["public_marks"]?.count == 40)

        #expect(await Self.open(fixture.url) == .readWrite)

        let after = try Self.everyRow(fixture.url)
        #expect(after.keys.sorted() == before.keys.sorted(), "no table went away, none appeared but the two")
        for (table, rows) in before {
            #expect(after[table] == rows, "\(table): a row changed")
        }
        #expect(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 18)
        #expect(try scalar(fixture.url, "PRAGMA user_version") == 18)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM issue_runs") == 0)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM av_sync_results") == 0)
        #expect(try Self.tableSQL(fixture.url, "issue_runs") == CatalogIssueRunsSchema.statements[0], "the approved DDL, verbatim")
        #expect(try Self.tableSQL(fixture.url, "issue_runs_worst") == CatalogIssueRunsSchema.statements[1])
        #expect(try Self.tableSQL(fixture.url, "av_sync_results") == CatalogIssueRunsSchema.statements[2])
        let schemaAfter = try Self.schemaRows(fixture.url)
        let added = Set(schemaAfter).subtracting(schemaBefore)
        #expect(Set(schemaBefore).subtracting(schemaAfter).isEmpty, "ADDITIVE: no earlier table, trigger, index or view changed")
        #expect(added.count == 3, "issue_runs, issue_runs_worst, av_sync_results (the two automatic primary-key indexes are sqlite_ internals): \(added.sorted())")
        let checks = try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            (try String.fetchAll(db, sql: "PRAGMA integrity_check"), try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").count)
        }
        #expect(checks.0 == ["ok"])
        #expect(checks.1 == 0)
        let recorded = try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        #expect(recorded.last == CatalogIssueRunsSchema.migrationID)
        #expect(recorded.count == 13)
    }

    @Test("the migrated file takes a run for a content it already held, and the run survives the next open")
    func theMigratedFileTakesARun() async throws {
        let fixture = try Self.seventeenFixture(contents: 3)
        defer { fixture.remove() }
        let repository = try await openStore(fixture)
        #expect(await record(repository, [(2, run("structure", version: 2, [.broken]))]) == [.recorded(attempts: 1)])
        await repository.close()
        let again = try await openStore(fixture)
        #expect(try await rows(again, 2).first?.worst == "broken")
        await again.close()
    }

    @Test("a fresh catalog is created at 18 with both tables, and a second open is a no-op: the ledger, every schema row and both versions unchanged")
    func aFreshCatalogIsEighteenAndReopensQuietly() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        #expect(try Self.tableSQL(fixture.url, "issue_runs") == CatalogIssueRunsSchema.statements[0])
        #expect(try Self.tableSQL(fixture.url, "av_sync_results") == CatalogIssueRunsSchema.statements[2])
        #expect(try scalar(fixture.url, "SELECT count(*) FROM sqlite_master WHERE name = 'sound_grades'") == 0, "sound_grades is NOT created: issue_runs replaced it")
        #expect(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 18)
        #expect(try scalar(fixture.url, "PRAGMA user_version") == 18)
        #expect(GRDBCatalogRepository.currentSchemaVersion == 18)
        let schema = try Self.schemaRows(fixture.url)
        let migrations = try scalar(fixture.url, "SELECT count(*) FROM grdb_migrations")
        #expect(migrations == 13)
        #expect(await Self.open(fixture.url) == .readWrite)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM grdb_migrations") == migrations)
        #expect(try Self.schemaRows(fixture.url) == schema)
        #expect(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 18)
    }

    @Test("a schema-18 catalog WITH runs, opened twice more: every row, the schema and both versions are unchanged")
    func anEighteenCatalogOpenedTwiceIsUnchanged() async throws {
        let fixture = try Self.seventeenFixture(contents: 5)
        defer { fixture.remove() }
        let repository = try await openStore(fixture)
        _ = await record(repository, [(1, run("structure", version: 2, [.broken])), (2, run("sound", version: 3, [.minor], summary: "B"))])
        await repository.close()
        func state() throws -> ([String: [String]], [String], [String], Int?, Int?) {
            (try Self.everyRow(fixture.url), try Self.schemaRows(fixture.url),
             try DatabaseQueue(path: fixture.url.path).inDatabase { db in
                 try Row.fetchAll(db, sql: "SELECT * FROM issue_runs ORDER BY digest, detector").map { $0.databaseValues.map { "\($0)" }.joined(separator: "|") }
             },
             try scalar(fixture.url, "SELECT schema_version FROM catalog_state"), try scalar(fixture.url, "PRAGMA user_version"))
        }
        let before = try state()
        try #require(before.2.count == 2)
        for _ in 0..<2 {
            #expect(await Self.open(fixture.url) == .readWrite)
            let after = try state()
            #expect(after.0 == before.0)
            #expect(after.1 == before.1)
            #expect(after.2 == before.2, "the runs are the rows they were")
            #expect(after.3 == 18)
            #expect(after.4 == 18)
        }
        #expect(try scalar(fixture.url, "SELECT count(*) FROM grdb_migrations") == 13)
    }

    @Test("the migration's statements run a second time by hand are REFUSED by the engine (the tables exist) — the ledger, not luck, is what makes a re-run a no-op")
    func theStatementsAreNotIdempotentByThemselves() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        #expect(refusal(fixture.url, CatalogIssueRunsSchema.statements[0])?.contains("already exists") == true)
        #expect(refusal(fixture.url, CatalogIssueRunsSchema.statements[2])?.contains("already exists") == true)
        #expect(await Self.open(fixture.url) == .readWrite, "and the file is as it was")
    }

    @Test("ISOLATION: a schema-17 file that already holds a table named issue_runs (a foreign hand) is not half-migrated: the open refuses, the file stays at 17, the stranger's table and every row are untouched")
    func aPreexistingTableRollsTheMigrationBackWhole() async throws {
        let fixture = try Self.seventeenFixture(contents: 4)
        defer { fixture.remove() }
        #expect(refusal(fixture.url, "CREATE TABLE issue_runs (x INTEGER) STRICT") == nil)
        #expect(refusal(fixture.url, "INSERT INTO issue_runs (x) VALUES (42)") == nil)
        let before = try Self.everyRow(fixture.url)
        let opened = await Self.open(fixture.url)
        #expect(opened != .readWrite, "\(opened)")
        #expect(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 17)
        #expect(try scalar(fixture.url, "PRAGMA user_version") == 17)
        #expect(try scalar(fixture.url, "SELECT x FROM issue_runs") == 42)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM sqlite_master WHERE name = 'av_sync_results'") == 0)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM grdb_migrations WHERE identifier = '\(CatalogIssueRunsSchema.migrationID)'") == 0)
        #expect(try Self.everyRow(fixture.url) == before)
    }

    @Test("an 18 file is refused in words by the gate a 17 build ran (an older build never writes around the tables)")
    func anEighteenFileIsRefusedByASeventeenBuild() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        defer { fixture.remove() }
        let words: String? = try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            do {
                try GRDBCatalogRepository.checkSchemaVersion(db, understands: CatalogAudioStatusSchema.schemaVersion)
                return nil
            } catch {
                return String(describing: error)
            }
        }
        #expect(words?.contains("schema version 18 is newer than this build understands (17) — open it with a newer VideoScan") == true, "\(words ?? "nil")")
    }

    // REVIEW 2026-11-30 (reviewer agent): the test above fails at the
    // migration's FIRST statement, so it passes even if the migration were
    // not one transaction. This one fails at the THIRD (after issue_runs and
    // its index were created), which is the case a rollback actually undoes.
    @Test("REVIEW: a stranger's av_sync_results fails the migration at its LAST create — issue_runs and its index are rolled back, the file stays at 17 and opens again once the stranger is gone")
    func aFailureAtTheLastStatementRollsBackTheFirstTwo() async throws {
        let fixture = try Self.seventeenFixture(contents: 4)
        defer { fixture.remove() }
        #expect(refusal(fixture.url, "CREATE TABLE av_sync_results (x INTEGER) STRICT") == nil)
        let before = try Self.everyRow(fixture.url)
        let schemaBefore = try Self.schemaRows(fixture.url)
        let opened = await Self.open(fixture.url)
        #expect(opened != .readWrite, "\(opened)")
        #expect(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 17)
        #expect(try scalar(fixture.url, "PRAGMA user_version") == 17)
        #expect(try scalar(fixture.url, "SELECT count(*) FROM sqlite_master WHERE name IN ('issue_runs', 'issue_runs_worst')") == 0,
                "the two statements that DID run were rolled back")
        #expect(try Self.schemaRows(fixture.url) == schemaBefore)
        #expect(try Self.everyRow(fixture.url) == before)
        #expect(refusal(fixture.url, "DROP TABLE av_sync_results") == nil)
        #expect(await Self.open(fixture.url) == .readWrite, "the same file migrates once the obstacle is gone")
        #expect(try scalar(fixture.url, "SELECT schema_version FROM catalog_state") == 18)
    }
}
