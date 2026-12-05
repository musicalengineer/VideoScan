// BackgroundCatalogFixtures.swift — raw-SQL catalog fixtures for the
// Background suites (EraJobTests, JournalApplicationTests). It lives in
// Store/ because only Store folders may import GRDB (CatalogStoreSensorTests);
// the Background suites see plain functions.

import Foundation
import GRDB
import Testing
@testable import VideoScanCore

extension Trait where Self == ConditionTrait {
    /// On a test that builds a real EraJob (its canary rips a clip with
    /// ffmpeg at START): on a Mac with no ffmpeg/ffprobe the test is SKIPPED
    /// with these words instead of failing — a missing tool is the test
    /// environment, not a regression, so a red run means code (GH #488). The
    /// skip is counted and printed by every lane; it never reads as a pass.
    /// Only an ABSENT tool skips: tools that are here but refused by the
    /// production door make the test run and fail (EraFixture.missingMediaTools).
    /// (C++: GoogleTest's `GTEST_SKIP() << "ffmpeg not installed"` in SetUp.)
    static var needsMediaTools: Self {
        .enabled(Comment(rawValue: "ffmpeg/ffprobe are not on this Mac (looked at VS_FFMPEG_PATH / VS_FFPROBE_PATH and FFmpegLocator's "
                                   + "candidates): the test environment, not a regression — `brew install ffmpeg` (the repo's Brewfile)")) {
            EraFixture.missingMediaTools() == nil
        }
    }
}

enum EraFixture {
    static func hex(_ n: Int) -> String { String(format: "%064x", n) }

    struct File {
        var n: Int
        var path: String
        var duration: Double = 120
        var stream = "Video+Audio"
        var removed = false
        var userYear: String?
        var embedded: Int64?
        var inferred: Int64?
        /// The file row's own number when a content has several copies (default `n`).
        var fileN: Int?
    }

    /// A catalog.sqlite at schema 14 holding `files` (one content each).
    static func catalog(_ files: [File]) async throws -> StoreFixture {
        let fixture = try await StoreFixture.make(.grdb, generation: 0)
        try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try db.inTransaction {
                try db.execute(sql: "INSERT OR IGNORE INTO volumes (volume_uuid) VALUES ('')")
                for f in files {
                    try db.execute(sql: "INSERT OR IGNORE INTO content (digest, byte_count, first_seen_at, first_seen_how) VALUES (?, 100, 1700000000, 'rescan')",
                                   arguments: [hex(f.n)])
                    let dir = (f.path as NSString).deletingLastPathComponent
                    try db.execute(sql: """
                        INSERT INTO files (id, content_digest, volume_uuid, full_path, path_fold, filename, ext, directory, size_bytes,
                                           digest_computed_at, digest_source, stream_type, duration_s, lifecycle, archive_stage,
                                           volume_case_sensitive, embedded_created_at, embedded_created_source,
                                           removal_state, removal_since, removal_reason)
                        VALUES (?, ?, '', ?, ?, ?, 'mov', ?, 100, 1, 'archiveFixity', ?, ?, 'Cataloged', 'None', 0, ?, ?, ?, ?, ?)
                        """, arguments: [String(format: "00000000-0000-0000-0000-%012X", f.fileN ?? f.n), hex(f.n), f.path, f.path.lowercased(),
                                         (f.path as NSString).lastPathComponent, dir, f.stream, f.duration,
                                         f.embedded, f.embedded.map { _ in "creation_time" },
                                         f.removed ? "removedFromCatalog" : nil, f.removed ? 1 : nil, f.removed ? "test" : nil])
                    if let y = f.userYear {
                        try db.execute(sql: "INSERT INTO user_dates (digest, value, confidence) VALUES (?, ?, 'known')", arguments: [hex(f.n), y])
                    }
                    if let i = f.inferred {
                        try db.execute(sql: "INSERT INTO inferred_dates (digest, date_at, confidence, source) VALUES (?, ?, 0.5, 'folder-year')",
                                       arguments: [hex(f.n), i])
                    }
                }
                return .commit
            }
        }
        return fixture
    }

    /// One raw statement with text arguments (a test's poison or seed).
    static func execute(_ fixture: StoreFixture, _ sql: String, _ arguments: [String]) throws {
        try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try db.execute(sql: sql, arguments: StatementArguments(arguments))
        }
    }

    /// One integer a raw query answers (a test's read-back).
    static func count(_ fixture: StoreFixture, _ sql: String) throws -> Int {
        try DatabaseQueue(path: fixture.url.path).read { try Int.fetchOne($0, sql: sql) } ?? 0
    }

    /// `count` content rows hex(1)…hex(count), one transaction.
    static func seedContents(_ fixture: StoreFixture, count: Int) throws {
        try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try db.inTransaction {
                for n in 1...count {
                    try db.execute(sql: "INSERT INTO content (digest, byte_count, first_seen_at, first_seen_how) VALUES (?, 100, 1700000000, 'rescan')",
                                   arguments: [hex(n)])
                }
                return .commit
            }
        }
    }

    /// For contents hex(1)…hex(count): one `era.fused` row each (and
    /// `windowsPerEra` `era.yearRange` rows of the same run), raw INSERTs in
    /// one transaction — the MachineEraResolver scale seed. The rows are
    /// what EraJob writes (the no-update / no-delete triggers stay armed).
    static func seedFusedEras(_ fixture: StoreFixture, count: Int, windowsPerEra: Int = 0,
                              by: String = "machine:qwen3-vl-8b-4bit/era-v1/window-60s@r3") throws {
        try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try db.inTransaction {
                let sql = """
                    INSERT INTO provenance_assertions (subject_kind, subject_id, field, value, state, by, at, confidence, evidence_json)
                    VALUES ('content', ?, ?, ?, 'inferred', ?, 1762000000, 0.6, ?)
                    """
                for n in 1...count {
                    let lo = 1960 + n % 45
                    for w in 0..<windowsPerEra {
                        let start = Double(w * 60)
                        let frames = (0..<8).map { start + Double($0) * 7.5 }
                        try db.execute(sql: sql, arguments: [hex(n), "era.yearRange", "\(lo)-\(lo + 4)", by,
                                                             #"{"frameTimesS":\#(frames),"window":[\#(start),\#(start + 60)]}"#])
                    }
                    try db.execute(sql: sql, arguments: [hex(n), "era.fused", "\(lo)-\(lo + 4)", by,
                                                         #"{"validEraWindows":\#(windowsPerEra),"windows":[]}"#])
                }
                return .commit
            }
        }
    }

    /// The Results sheet's scale seed, for contents hex(1)…hex(count), by n % 10:
    /// 0–5 an `era.fused` (+ 2 window rows), 6–7 an `era.none`, 8 a give-up
    /// `era.none` (evidence gaveUp), 9 nothing. `at` = `now - n * 10`.
    static func seedEraVerdicts(_ fixture: StoreFixture, count: Int, now: Int64,
                                by: String = "machine:qwen3-vl-8b-4bit/era-v1/window-60s@r3") throws {
        try DatabaseQueue(path: fixture.url.path).inDatabase { db in
            try db.inTransaction {
                let sql = """
                    INSERT INTO provenance_assertions (subject_kind, subject_id, field, value, state, by, at, confidence, evidence_json)
                    VALUES ('content', ?, ?, ?, 'inferred', ?, ?, 0.5, ?)
                    """
                for n in 1...count {
                    let at = now - Int64(n) * 10
                    let lo = 1960 + n % 45
                    switch n % 10 {
                    case 0...5:
                        for w in 0..<2 {
                            try db.execute(sql: sql, arguments: [hex(n), "era.yearRange", "\(lo)-\(lo + 4)", by, at,
                                                                 #"{"frameTimesS":[\#(w * 60)],"window":[\#(w * 60),\#(w * 60 + 60)]}"#])
                        }
                        try db.execute(sql: sql, arguments: [hex(n), "era.fused", "\(lo)-\(lo + 4)", by, at, #"{"validEraWindows":2,"windows":[]}"#])
                    case 6, 7:
                        try db.execute(sql: sql, arguments: [hex(n), "era.none", "none", by, at, #"{"reason":"no era window passed the contract"}"#])
                    case 8:
                        try db.execute(sql: sql, arguments: [hex(n), "era.none", "none", by, at,
                                                             #"{"reason":"gave up after 3 tries: 8 of 8 frames would not decode","tries":3,"gaveUp":true}"#])
                    default:
                        break
                    }
                }
                return .commit
            }
        }
    }

    static func stateRoot() throws -> URL { try BackgroundFixtures.scratch("era") }

    /// The tool a test that builds a real EraJob cannot run without and this
    /// Mac does not have, in words (the tool, every place looked, how to
    /// install it); nil when ffmpeg and ffprobe are both found by
    /// FFmpegLocator — the one locator the job uses. ABSENCE only (review
    /// 2026-12-04): when both tools are here and the production door
    /// (SubprocessEnvironment.mediaTools) refuses for another reason — an
    /// override that is not the tool, a shadowed folder, a regression in the
    /// door — this is nil, the test RUNS and fails with the door's own words.
    /// The PATH the test process was started with does not decide it (GH #488).
    static func missingMediaTools(inheriting base: [String: String] = ProcessInfo.processInfo.environment,
                                  fileManager: FileManager = .default) -> String? {
        for (name, envVar, candidates) in [("ffmpeg", FFmpegLocator.ffmpegEnvVar, FFmpegLocator.ffmpegCandidates),
                                           ("ffprobe", FFmpegLocator.ffprobeEnvVar, FFmpegLocator.ffprobeCandidates)]
        where FFmpegLocator.locate(envVar: envVar, candidates: candidates, environment: base, fileManager: fileManager) == nil {
            let override = base[envVar].map { "\(envVar)=\($0) (not executable)" } ?? "\(envVar) (unset)"
            return "\(name) is not on this Mac — looked at \(override), \(candidates.joined(separator: ", ")); "
                + "install it with `brew install ffmpeg` (the repo's Brewfile) or set \(envVar)"
        }
        return nil
    }

    /// The worker's environment is built through the production door
    /// (`SubprocessEnvironment.mediaTools`, as `EraJob.setup` does), so the job
    /// finds ffmpeg however the test process was launched: `swift test` from a
    /// plain ssh session or launchd has no Homebrew on PATH (GH #488, the M4
    /// 2026-11-18: 12 tests failed "no ffmpeg on the worker's PATH" on a Mac
    /// that has ffmpeg). On a Mac with no ffmpeg at all `base` is kept as it
    /// is; the tests that need the tool carry `.needsMediaTools` and are
    /// skipped there in words.
    static func setup(_ fixture: StoreFixture, root: URL, jobID: JobID = JobID(), limit: Int? = nil, clipTimeout: Duration = .seconds(20),
                      log: URL? = nil, readable: @escaping @Sendable (String) -> Bool = { _ in true },
                      afterAppend: (@Sendable (Int) async -> Void)? = nil,
                      inheriting base: [String: String] = ProcessInfo.processInfo.environment,
                      fileManager: FileManager = .default) -> EraJob.Setup {
        var worker = ClipWorkerFixture.configuration(clipTimeout: clipTimeout, log: log)
        var environment = (try? SubprocessEnvironment.mediaTools(inheriting: base, fileManager: fileManager)) ?? base
        if let log { environment["FAKE_CLIP_LOG"] = log.path }
        worker.environment = environment
        return EraJob.Setup(jobID: jobID, catalogURL: fixture.url, stateRoot: root, worker: worker,
                            limit: limit, isReadable: readable, afterJournalAppend: afterAppend)
    }

    static func lines(_ root: URL) throws -> [ObservationLine] {
        let journal = ObservationJournal(directory: root.appendingPathComponent("journal", isDirectory: true))
        var out: [ObservationLine] = []
        for file in journal.dayFiles() {
            var offset = 0
            while true {
                let r = try journal.read(file: file, from: offset, maxLines: 4096)
                out += r.lines.compactMap { try? $0.result.get() }
                if r.lines.isEmpty { break }
                offset = r.nextOffset
            }
        }
        return out
    }
}

