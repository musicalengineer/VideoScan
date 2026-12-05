// CatalogStoreOpenVerdictTests.swift
// GH #387, Rick 2026-10-26 (docs/DECISIONS.md): a refused catalog open never
// deletes a journal file, and the open checks (version, integrity, foreign
// keys) run inside the writer's first BEGIN IMMEDIATE with the normal busy
// timeout — so the lock that admits the file is the lock that writes it.
// One test per Codex #144 finding (docs/archive/reviews/codex/codex-review-store-durability-third-2026-10-25.md);
// the red/green table is in the commit.
//
// Lives under Tests/…/Store/ because it opens the same file with plain GRDB
// queues (the sensor allows `import GRDB` only here and in Sources/…/Store/).
// One condition per #expect.
//
// Suite (filter by SUITE): CatalogStoreOpenVerdictTests

import CSQLiteCloseGuard
import Foundation
import GRDB
import SQLite3
import Testing
@testable import VideoScanCore

@Suite("CatalogStoreOpenVerdict — the open's checks hold the writer's lock; a refusal deletes nothing")
struct CatalogStoreOpenVerdictTests {

    /// Another program's connection, kept open across the open under test
    /// (for Rick: a mutex-guarded pointer to a second sqlite3* handle).
    private final class OtherConnection: @unchecked Sendable {
        private let lock = NSLock()
        private var queue: DatabaseQueue?
        private var sidecars: [String: UInt64] = [:]
        func keep(_ q: DatabaseQueue, sidecars found: [String: UInt64]) { lock.withLock { queue = q; sidecars = found } }
        var kept: DatabaseQueue? { lock.withLock { queue } }
        var sidecarsWhenOpened: [String: UInt64] { lock.withLock { sidecars } }
        func close() throws { try lock.withLock { try queue?.close(); queue = nil } }
    }

    /// `-wal` / `-shm` beside `url` by suffix → inode (absent ones omitted).
    private static func sidecarInodes(_ url: URL) -> [String: UInt64] {
        var found: [String: UInt64] = [:]
        for suffix in ["-wal", "-shm"] {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path + suffix)
            if let inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value { found[suffix] = inode }
        }
        return found
    }

    /// A current catalog in WAL mode whose last closer left nothing beside
    /// it (a `sqlite3` shell, a `cp` of the file alone) — optionally stamped
    /// `version`. The -wal must be empty before it is taken away.
    private static func walFixtureWithoutSidecars(version: Int? = nil) async throws -> StoreFixture {
        let fixture = try await StoreFixture.make(.grdb, generation: 1)
        let queue = try DatabaseQueue(path: fixture.url.path)
        try queue.inDatabase { db in
            if let version {
                try db.execute(sql: "UPDATE catalog_state SET schema_version = \(version) WHERE singleton = 1")
                try db.execute(sql: "PRAGMA user_version = \(version)")
            }
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try queue.close()
        let fm = FileManager.default
        for suffix in ["-wal", "-shm"] where fm.fileExists(atPath: fixture.url.path + suffix) {
            let size = (try fm.attributesOfItem(atPath: fixture.url.path + suffix)[.size] as? NSNumber)?.intValue ?? -1
            try #require(suffix == "-shm" || size == 0, "the -wal holds \(size) bytes — the checkpoint did not empty it")
            try fm.removeItem(atPath: fixture.url.path + suffix)   // the fixture's own temp dir
        }
        return fixture
    }

    // MARK: - #144-1 (P1): a refusal never removes a sidecar another connection is using

    /// Codex's recipe: the file had no sidecars when the open began; another
    /// connection opens it during the open, commits without checkpointing and
    /// stays connected; the open then refuses. Its `-wal` and `-shm` are that
    /// connection's live state — a refusal that removes either separates the
    /// WAL from its index under a live writer (sqlite.org/wal.html).
    @Test func foreignSidecarsSurviveARefusal() async throws {
        let fixture = try await Self.walFixtureWithoutSidecars()
        defer { fixture.remove() }
        let url = fixture.url
        let newer = GRDBCatalogRepository.currentSchemaVersion + 1
        let other = OtherConnection()
        let repository = GRDBCatalogRepository(host: "foreign-sidecars", durability: .volatileForTests)
        await repository.injectAdmittedHook {
            let queue = try DatabaseQueue(path: url.path)
            try queue.write { db in
                try db.execute(sql: "UPDATE catalog_state SET schema_version = \(newer) WHERE singleton = 1")
                try db.execute(sql: "PRAGMA user_version = \(newer)")
            }
            other.keep(queue, sidecars: Self.sidecarInodes(url))
        }
        let outcome = await repository.open(at: url)
        guard case .refused(let words) = outcome else {
            Issue.record("expected .refused for a schema another connection raised mid-open, got \(outcome)")
            await repository.close()
            try other.close()
            return
        }
        #expect(words.contains("schema version \(newer) is newer"), Comment(rawValue: words))
        let opened = other.sidecarsWhenOpened
        try #require(opened.keys.contains("-wal") && opened.keys.contains("-shm"), "the other connection made no sidecars: \(opened)")
        let now = Self.sidecarInodes(url)
        #expect(now["-shm"] == opened["-shm"], "the live -shm was removed or replaced under the other connection: \(opened) → \(now)")
        #expect(now["-wal"] == opened["-wal"], "the live -wal was removed or replaced under the other connection: \(opened) → \(now)")
        let seen = try await other.kept?.read { try Int.fetchOne($0, sql: "SELECT schema_version FROM catalog_state WHERE singleton = 1") }
        #expect(seen == newer, "the other connection lost its own commit")
        try other.close()
        await repository.close()
    }

    // MARK: - #144-2 (P1): a foreign-key violation landing after the checks never reaches a writer

    /// Codex's recipe: a current catalog; between the checks and the first
    /// write, another connection (foreign keys OFF) adds a row whose
    /// reference dangles. Version unchanged. The open must refuse in the
    /// foreign_key_check's words, never publish a writer.
    @Test func aForeignKeyViolationAfterTheChecksIsRefused() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 1)
        defer { fixture.remove() }
        let url = fixture.url
        let repository = GRDBCatalogRepository(host: "fk-after-checks", durability: .volatileForTests)
        await repository.injectAdmittedHook {
            var configuration = Configuration()
            configuration.foreignKeysEnabled = false
            let other = try DatabaseQueue(path: url.path, configuration: configuration)
            try other.write { db in
                try db.execute(sql: "CREATE TABLE admission_fk_probe (generation INTEGER REFERENCES generations(id))")
                try db.execute(sql: "INSERT INTO admission_fk_probe VALUES (999)")
            }
            try other.close()
        }
        let outcome = await repository.open(at: url)
        guard case .refused(let words) = outcome else {
            Issue.record("expected .refused for a foreign-key violation added after the checks, got \(outcome)")
            await repository.close()
            return
        }
        #expect(words.contains("foreign_key_check"), Comment(rawValue: words))
        let wrote = await repository.write(as: .ui) { _ in }
        #expect(wrote == .refused(reason: "not open"), "a refused open left something writable: \(wrote)")
        await repository.close()
    }

    // MARK: - #144-3 (P2): a refused open never checkpoints committed frames into the main file

    /// A crash image: a newer-schema catalog whose last transaction is
    /// committed in its `-wal` and not yet checkpointed (the writer died, or
    /// the file was copied with its WAL). No other connection is open, so the
    /// refusing connection would be the LAST to close — and SQLite's close
    /// checkpoints the WAL into the main file and then deletes the WAL.
    private static func newerSchemaCrashImage() async throws -> (StoreFixture, Int) {
        let source = try await StoreFixture.make(.grdb, generation: 1)
        defer { source.remove() }
        let newer = GRDBCatalogRepository.currentSchemaVersion + 1
        let image = StoreFixture(kind: .grdb, directory: try StoreFixture.temporaryDirectory())
        let writer = try DatabaseQueue(path: source.url.path)
        try writer.inDatabase { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "UPDATE catalog_state SET schema_version = \(newer) WHERE singleton = 1")
            try db.execute(sql: "PRAGMA user_version = \(newer)")
        }
        // Copied while the writer is still open: the main file without the
        // commit, the -wal with it — what a crash leaves.
        try FileManager.default.copyItem(at: source.url, to: image.url)
        try FileManager.default.copyItem(atPath: source.url.path + "-wal", toPath: image.url.path + "-wal")
        try writer.close()
        let walSize = (try FileManager.default.attributesOfItem(atPath: image.url.path + "-wal")[.size] as? NSNumber)?.intValue ?? 0
        try #require(walSize > 0, "the crash image's -wal is empty")
        return (image, newer)
    }

    @Test func aRefusedOpenLeavesCommittedFramesInTheirWAL() async throws {
        let (fixture, newer) = try await Self.newerSchemaCrashImage()
        defer { fixture.remove() }
        let mainBefore = try Data(contentsOf: fixture.url)
        let walBefore = try Data(contentsOf: URL(fileURLWithPath: fixture.url.path + "-wal"))
        let repository = GRDBCatalogRepository(host: "crash-image", durability: .volatileForTests)
        let outcome = await repository.open(at: fixture.url)
        guard case .refused(let words) = outcome else {
            Issue.record("expected .refused for a newer schema committed in the -wal, got \(outcome)")
            await repository.close()
            return
        }
        #expect(words.contains("schema version \(newer) is newer"), Comment(rawValue: words))
        await repository.close()
        let mainAfter = try Data(contentsOf: fixture.url)
        #expect(mainAfter == mainBefore, "the refused open checkpointed the -wal into the main file (\(mainBefore.count) → \(mainAfter.count) bytes, or same size with pages rewritten)")
        let walAfter = try? Data(contentsOf: URL(fileURLWithPath: fixture.url.path + "-wal"))
        #expect(walAfter == walBefore, "the -wal holding the committed transaction was removed or rewritten (\(walBefore.count) → \(walAfter?.count ?? -1) bytes)")
    }

    // MARK: - #151-1 (P1): close protection is in place before the first schema read

    /// Codex #151-1's recipe: a crash image whose last COMMITTED transaction
    /// (in the -wal, not checkpointed) wrote malformed schema SQL. The very
    /// first statement that reads the schema — `PRAGMA synchronous`, before
    /// the checks — fails SQLITE_CORRUPT and GRDB closes the writer at once.
    /// As the last connection, an unprotected close checkpoints the frames
    /// into the main file and removes the -wal.
    private static func malformedSchemaCrashImage() async throws -> StoreFixture {
        let source = try await StoreFixture.make(.grdb, generation: 1)
        defer { source.remove() }
        let image = StoreFixture(kind: .grdb, directory: try StoreFixture.temporaryDirectory())
        let writer = try DatabaseQueue(path: source.url.path)
        try writer.inDatabase { db in
            // The table's schema row reaches the MAIN file (checkpoint), then
            // one more commit stays in the -wal without touching that row.
            try db.execute(sql: "CREATE TABLE malformed_probe (x INTEGER)")
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "INSERT INTO malformed_probe VALUES (1)")
        }
        try FileManager.default.copyItem(at: source.url, to: image.url)
        try FileManager.default.copyItem(atPath: source.url.path + "-wal", toPath: image.url.path + "-wal")
        try writer.close()
        // Apple's SQLite refuses writable_schema edits (defensive mode), so
        // the schema SQL is broken in the main file's bytes: same length, ')'
        // → '(' — a parse error when the schema is read. Main-file pages
        // carry no checksum; the -wal's frames do, so the -wal is untouched
        // and must not hold a copy of that row.
        let good = Data("CREATE TABLE malformed_probe (x INTEGER)".utf8)
        let bad = Data("CREATE TABLE malformed_probe (x INTEGER(".utf8)
        var main = try Data(contentsOf: image.url)
        let wal = try Data(contentsOf: URL(fileURLWithPath: image.url.path + "-wal"))
        try #require(!wal.isEmpty, "the crash image's -wal is empty")
        try #require(wal.range(of: good) == nil, "the -wal holds a copy of the schema row; the patch would be shadowed")
        let found = try #require(main.range(of: good), "the schema row is not in the main file")
        try #require(main.range(of: good, in: found.upperBound..<main.count) == nil, "the schema row appears twice")
        main.replaceSubrange(found, with: bad)
        try main.write(to: image.url)
        return image
    }

    @Test func aMalformedSchemaCrashImageIsRefusedWithItsFramesInTheirWAL() async throws {
        let fixture = try await Self.malformedSchemaCrashImage()
        defer { fixture.remove() }
        let mainBefore = try Data(contentsOf: fixture.url)
        let walBefore = try Data(contentsOf: URL(fileURLWithPath: fixture.url.path + "-wal"))
        let repository = GRDBCatalogRepository(host: "malformed-image", durability: .volatileForTests)
        let outcome = await repository.open(at: fixture.url)
        await repository.close()
        guard case .refused = outcome else {
            Issue.record("expected .refused for a malformed schema, got \(outcome)")
            return
        }
        let mainAfter = try Data(contentsOf: fixture.url)
        #expect(mainAfter == mainBefore, "the refused open checkpointed the -wal into the main file")
        let walAfter = try? Data(contentsOf: URL(fileURLWithPath: fixture.url.path + "-wal"))
        #expect(walAfter == walBefore, "the -wal was removed or rewritten (\(walBefore.count) → \(walAfter?.count ?? -1) bytes)")
        #expect(FileManager.default.fileExists(atPath: fixture.url.path + "-shm"), "the -shm the open made was removed")
    }

    // MARK: - #144-4 (P2): a briefly locked healthy catalog is waited for, not refused

    /// A healthy current catalog in rollback-journal mode, held under
    /// `BEGIN EXCLUSIVE` by another connection for a second. The open must
    /// wait (the store's 5 s busy timeout) and open read-write.
    @Test(.tags(.quietMachine)) func aBrieflyLockedCatalogIsWaitedFor() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 1)
        defer { fixture.remove() }
        let setup = try DatabaseQueue(path: fixture.url.path)
        try setup.inDatabase { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            _ = try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE")
        }
        try setup.close()
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let blocker = try DatabaseQueue(path: fixture.url.path, configuration: configuration)
        try blocker.inDatabase { db in try db.execute(sql: "BEGIN EXCLUSIVE") }
        let hold: Duration = .seconds(1)
        let release = Task.detached {
            try await Task.sleep(for: hold)
            try blocker.inDatabase { db in try db.execute(sql: "COMMIT") }
        }
        let clock = ContinuousClock()
        let started = clock.now
        let repository = GRDBCatalogRepository(host: "briefly-locked", durability: .volatileForTests)
        let outcome = await repository.open(at: fixture.url)
        let waited = clock.now - started
        try await release.value
        try blocker.close()
        #expect(outcome == .readWrite, "a catalog locked for \(hold) was not waited for: \(outcome)")
        #expect(waited >= .milliseconds(500), "the open did not wait for the lock (\(waited))")
        await repository.close()
    }

    // MARK: - GH #390: a published session's writer has its close protection lifted

    /// What one connection would do at close, read back from the engine:
    /// SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE and SQLITE_FCNTL_PERSIST_WAL. Both
    /// calls QUERY when handed a negative value (sqlite.org/c3ref/
    /// c_dbconfig_defensive.html, c_fcntl_begin_atomic_write.html); nothing
    /// is changed. The file control answers only once the connection has
    /// the file open, which any connection that ran a statement has.
    private struct CloseProtection: Equatable, Sendable {
        var noCheckpointOnClose: Int32
        var persistWAL: Int32
        static let off = CloseProtection(noCheckpointOnClose: 0, persistWAL: 0)
        static let on = CloseProtection(noCheckpointOnClose: 1, persistWAL: 1)

        static func read(_ db: Database) throws -> CloseProtection {
            let connection = try #require(db.sqliteConnection)
            var noCheckpoint: Int32 = -99
            let configCode = videoscan_sqlite3_no_ckpt_on_close(UnsafeMutableRawPointer(connection), -1, &noCheckpoint)
            try #require(configCode == SQLITE_OK, "sqlite3_db_config query failed: \(configCode)")
            var persist: Int32 = -1
            let controlCode = sqlite3_file_control(connection, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
            try #require(controlCode == SQLITE_OK, "SQLITE_FCNTL_PERSIST_WAL query failed: \(controlCode)")
            return CloseProtection(noCheckpointOnClose: noCheckpoint, persistWAL: persist)
        }
    }

    /// The session's pool. The store keeps it private and has no door that
    /// hands out the writer connection (`writerPragmas` reports pragmas
    /// only), and Store/ is not changed for a test — so the stored property
    /// is read by reflection, after the open returned and with nothing else
    /// using the repository. (For Rick: reading a private member through
    /// RTTI; Mirror ≈ a debugger's view of the object's fields.)
    private static func pool(of repository: GRDBCatalogRepository) throws -> DatabasePool {
        let child = Mirror(reflecting: repository).children.first { $0.label == "pool" }
        return try #require(child?.value as? DatabasePool, "GRDBCatalogRepository no longer stores its pool as `pool`")
    }

    /// The probe is not blind, and production's own switch is what moves
    /// it: on a WAL connection, `OpenVerdict.setCloseProtection(on: true)`
    /// reads back 1 / 1 and `on: false` reads back 0 / 0. Without this, a
    /// probe that always answered 0 would make the test below pass.
    ///
    /// Measured here and NOT asserted (2026-12-04, macOS 27's libsqlite3):
    /// a connection nobody armed reads PERSIST_WAL = 1 — Apple's build keeps
    /// the WAL by default — so `on: false` leaves the writer at 0, which is
    /// stock SQLite's default and not this build's. Only NO_CKPT_ON_CLOSE is
    /// 0 on every build; that half of "fresh" is asserted.
    @Test func theCloseProtectionSwitchIsReadBackFromTheEngine() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 1)
        defer { fixture.remove() }
        let queue = try DatabaseQueue(path: fixture.url.path)
        let (fresh, armed, lifted) = try await queue.writeWithoutTransaction { db -> (CloseProtection, CloseProtection, CloseProtection) in
            _ = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master")   // the file is open
            let fresh = try CloseProtection.read(db)
            try GRDBCatalogRepository.OpenVerdict.setCloseProtection(db, on: true)
            let armed = try CloseProtection.read(db)
            try GRDBCatalogRepository.OpenVerdict.setCloseProtection(db, on: false)
            return (fresh, armed, try CloseProtection.read(db))
        }
        try queue.close()
        #expect(fresh.noCheckpointOnClose == 0, "a plain connection checkpoints at close: \(fresh)")
        #expect(armed == .on)
        #expect(lifted == .off)
    }

    /// GH #390: the read-write writer is armed (no checkpoint, no delete at
    /// close) as its first act and stays armed for the whole open, so a
    /// REFUSED open leaves the file and its sidecars as found (#151-1). A
    /// PUBLISHED session's writer must have both switches off again
    /// (`liftCloseProtection`). Opened the way the app's launch does —
    /// `GRDBCatalogRepository()` (archival durability), `open(at:
    /// requiringLatch: true)` beside a catalog.cutover — once on an existing
    /// catalog and once creating a new one. Red when `liftCloseProtection`
    /// does nothing (1 / 1 on the writer); all other Catalog tests stayed
    /// green with that mutation, which is why this one exists.
    @Test func aPublishedSessionsWriterHasItsCloseProtectionLifted() async throws {
        let existing = try await StoreFixture.make(.grdb, generation: 2, durability: .archival)
        defer { existing.remove() }
        let created = StoreFixture(kind: .grdb, directory: try StoreFixture.temporaryDirectory())
        defer { created.remove() }
        for (name, fixture) in [("existing", existing), ("new", created)] {
            try Data("switched\n".utf8).write(to: fixture.directory.appendingPathComponent(SQLiteCatalogReader.latchFileName))
            let repository = GRDBCatalogRepository()
            let outcome = await repository.open(at: fixture.url, requiringLatch: true)
            try #require(outcome == .readWrite, "\(name): \(outcome)")
            let pool = try Self.pool(of: repository)
            let atPublish = try await pool.writeWithoutTransaction { db in try CloseProtection.read(db) }
            #expect(atPublish == .off, "\(name): the published writer still has its open-time close protection: \(atPublish)")
            // A commit does not bring it back. A reader was never armed:
            // it checkpoints at close as any connection does (its
            // PERSIST_WAL is the engine build's default, not asserted).
            try #require(await repository.write(as: .ui) { _ in } != .refused(reason: "not open"))
            let afterWrite = try await pool.writeWithoutTransaction { db in try CloseProtection.read(db) }
            #expect(afterWrite == .off, "\(name): after a commit: \(afterWrite)")
            let reader = try await pool.read { db in try CloseProtection.read(db) }
            #expect(reader.noCheckpointOnClose == 0, "\(name): a reader connection: \(reader)")
            await repository.close()
        }
    }

    /// The case the review of 4ed7123db found uncovered: `settle` can
    /// publish a read-WRITE pool in `.readOnly` MODE — here a high-water
    /// sidecar above the catalog's generation (restoredBelowHighWater); the
    /// poisoned-witness and high-water-write-failed endings take the same
    /// path. The pool still has a real writer connection, armed first thing
    /// like any other, and the session IS published, so `finishOpen` lifts
    /// its close protection exactly as for `.readWrite`. Pinned as
    /// production does it today: 0 / 0 on the writer. (A pool that was
    /// opened read-only — a sealed file, a folder that is not writable — has
    /// no verdict, was never armed, and is not this case.)
    @Test func aSessionPublishedReadOnlyOnAReadWritePoolIsLiftedToo() async throws {
        let fixture = try await StoreFixture.make(.grdb, generation: 2, durability: .archival)
        defer { fixture.remove() }
        try Data("switched\n".utf8).write(to: fixture.directory.appendingPathComponent(SQLiteCatalogReader.latchFileName))
        try Data("9\n".utf8).write(to: fixture.highWaterURL)            // this Mac "already wrote" generation 9
        let repository = GRDBCatalogRepository()
        let outcome = await repository.open(at: fixture.url, requiringLatch: true)
        guard case .readOnly(let reason) = outcome else {
            Issue.record("expected .readOnly for a catalog below its high-water, got \(outcome)")
            await repository.close()
            return
        }
        #expect(reason.contains("restoredBelowHighWater"), Comment(rawValue: reason))
        let pool = try Self.pool(of: repository)
        let (writer, canWrite) = try await pool.writeWithoutTransaction { db in
            (try CloseProtection.read(db), try Bool.fetchOne(db, sql: "PRAGMA query_only") == false && !db.configuration.readonly)
        }
        #expect(canWrite, "this is the read-write pool, published in read-only mode")
        #expect(writer == .off, "the read-only-mode session's writer kept its open-time close protection: \(writer)")
        #expect(await repository.write(as: .ui) { _ in } != .committed(generation: 3), "the session is read-only")
        await repository.close()
        #expect(fixture.highWaterText() == "9", "the planted witness was not touched")
    }
}
