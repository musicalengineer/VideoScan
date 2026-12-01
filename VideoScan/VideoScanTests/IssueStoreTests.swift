// IssueStoreTests.swift — Issues stage 3: the catalog-backed store of each
// detector's latest answer per content (IssueStore; schema v1.17
// `issue_runs`; design docs/design/issues.md §6; Rick approved the table
// 2026-11-30).
//
// Dimensions (CLAUDE.md rule 8, a catalog writer):
//   LOGIC      the projection (detector order, any letter case, a content
//              nothing looked at has NO runs), stored / needs, the words of
//              each refusal, the seam: a session-memory `IssueRunStoring`
//              and this one answer the same calls the same way.
//   TRUTH      what is read back equals the run that was written — through
//              the store, through a relaunch (a NEW model on the same
//              files), and for the byte copy (same digest, another row);
//              worst / issue_count / summary / attempts in the table are the
//              run's own, never passed.
//   WRITER     a run recorded inside the 2 s debounce window of a record
//              edit (both survive the relaunch); during a job's write hold
//              (REFUSED, nothing written, lands after release); across a
//              role flip master → viewer → master (refused as viewer, still
//              READABLE as viewer, lands back on the master); every case
//              relaunched.
//   ISOLATION  an unattached or unloaded store shows nothing and asks for no
//              work; a poisoned row (a report that is not JSON) shows as a
//              FAILED run with one log line, is asked for again, and a fresh
//              run repairs it; a content catalog.sqlite does not hold, an
//              older detector's run and a run the table cannot hold are each
//              refused with a logged reason while the rest of the batch
//              lands; a batch that stores nothing commits nothing; an older
//              load snapshot never replaces newer committed state.
//   SCALE      100k stored rows: load (read + decode + index), 100k lookups
//              and a batch of 1,000 writes, each inside a stated budget.
//   SENSOR     the store holds no SQL and adds no model extension; its one
//              door names the table; nothing else in the app writes a run.
//   MEDIA      N/A — no media is opened (a run is a value a detector made).
//
// Suites (filter by SUITE): IssueStoreLogicTests · IssueStoreTruthTests ·
// IssueStoreScaleTests · IssueStoreSensorTests
// Synthetic names, digests and sentences only.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private let lookedAt = Date(timeIntervalSince1970: 1_796_000_000.5)     // 2026-11-30

private func hex(_ n: Int) -> String { String(format: "%064x", n) }

private func issue(_ severity: IssueSeverity, _ n: Int = 0) -> MediaIssue {
    MediaIssue(kind: "structure.synthetic\(n)", severity: severity, sentence: "Synthetic finding \(n): ends at 19:27",
               evidence: [IssueEvidence(label: "Media length", value: "19:27")], whereSeconds: [Double(n) + 0.5],
               fix: severity == .minor ? "Balance Audio" : nil)
}

private func run(_ detector: String = "structure", version: Int = 1, _ severities: [IssueSeverity] = [],
                 outcome: DetectorRun.Outcome = .looked, summary: String? = nil) -> DetectorRun {
    DetectorRun(detector: detector, version: version, policy: "v\(version)", outcome: outcome, summary: summary,
                issues: severities.enumerated().map { issue($0.element, $0.offset) }, analyzedAt: lookedAt)
}

private func loaded(_ digest: String, _ run: DetectorRun, attempts: Int = 1, readable: Bool = true) -> IssueStore.Loaded {
    IssueStore.Loaded(digest: digest, decoded: CatalogRow.IssueRunDecoded(run: run, attempts: attempts, readable: readable))
}

/// A store attached to a door that takes every write and stores nothing —
/// for the pure projection tests, where `needs` must see a session that
/// CAN store (an unattached store asks for no work). The repository is
/// never opened.
@MainActor
private func writableStore() -> IssueStore {
    let store = IssueStore()
    store.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issue-store-logic"), writeRefusal: { nil }, commit: { _, _ in nil }))
    return store
}

/// What a view or the verb does with the seam — never knowing which store.
@MainActor
private func exerciseSeam(_ store: any IssueRunStoring, digest: String) -> [[DetectorRun]] {
    var seen: [[DetectorRun]] = [store.runs(for: digest)]
    _ = store.set([run("structure", version: 1, [.broken]), run("sound", version: 2, [.minor], summary: "B")], for: digest)
    seen.append(store.runs(for: digest.uppercased()))
    _ = store.set([run("structure", version: 2, [])], for: digest)
    seen.append(store.runs(for: digest))
    return seen
}

// MARK: - LOGIC

@Suite("Issue store — logic")
@MainActor
struct IssueStoreLogicTests {

    @Test("an unattached store (a JSON session) shows nothing, asks for no work, refuses a record and says why")
    func unattachedShowsNothingAndRefuses() {
        let store = IssueStore()
        var lines: [String] = []
        store.note = { lines.append($0) }
        #expect(store.runs(for: hex(1)).isEmpty)
        #expect(store.isKnown, "no catalog is behind it: there are no stored results to be unread")
        #expect(store.stored(for: hex(1), detector: "structure") == nil)
        #expect(!store.needs("structure", currentVersion: 1, for: hex(1)), "an unloaded store never asks for work it cannot see was done")
        #expect(store.writeRefusal == "the catalog is not open for writing in this session")
        #expect(store.record(run(), for: hex(1)) == .refused("the catalog is not open for writing in this session"))
        #expect(store.set([run()], for: hex(1)) == "the catalog is not open for writing in this session")
        #expect(store.runs(for: hex(1)).isEmpty, "a refused run never shows")
        #expect(lines.contains { $0.hasPrefix("REFUSED record 1 run") })
        #expect(store.record([]).isEmpty)
    }

    @Test("the projection: a content's runs in detector order, by digest in any letter case; a content nothing looked at has none")
    func projection() {
        let store = IssueStore()
        let sound = run("sound", version: 2, [.minor], summary: "B"), structure = run("structure", version: 1, [.broken])
        #expect(store.apply([loaded(hex(1), sound), loaded(hex(1), structure), loaded(hex(2), structure)], takenAt: store.commitEpoch))
        #expect(store.runs(for: hex(1)) == [sound, structure])
        #expect(store.runs(for: hex(1).uppercased()) == [sound, structure])
        #expect(store.runs(for: hex(2)) == [structure])
        #expect(store.runs(for: hex(3)).isEmpty, "not checked yet — never 'no issues'")
        #expect(store.contentCount == 2)
        #expect(store.isLoaded)
        #expect(store.isKnown, "the table has been read: empty now means not checked")
    }

    @Test("stored and needs follow Core's rule over what the projection holds")
    func storedAndNeeds() {
        let store = writableStore()
        store.apply([loaded(hex(1), run("structure", version: 2)),
                     loaded(hex(2), run("structure", version: 2, outcome: .failed(reason: "timed out")), attempts: 2),
                     loaded(hex(3), run("structure", version: 2, outcome: .failed(reason: "timed out")), attempts: 3)],
                    takenAt: store.commitEpoch)
        #expect(store.stored(for: hex(2), detector: "structure") == IssueRunNeed.Stored(version: 2, outcome: "failed", attempts: 2))
        #expect(store.stored(for: hex(1), detector: "sound") == nil)
        #expect(!store.needs("structure", currentVersion: 2, for: hex(1)))
        #expect(store.needs("structure", currentVersion: 3, for: hex(1)), "a newer detector version looks again")
        #expect(store.needs("sound", currentVersion: 1, for: hex(1)), "no row for that detector")
        #expect(store.needs("structure", currentVersion: 2, for: hex(2)), "failed twice: once more")
        #expect(!store.needs("structure", currentVersion: 2, for: hex(3)), "failed three times: given up at this version")
        #expect(store.needs("structure", currentVersion: 2, for: hex(9)), "never looked at")
    }

    @Test("ISOLATION: unreadable rows are counted, shown as the failed stand-in, and each said once — not once per load")
    func unreadableSaidOnce() {
        let store = writableStore()
        store.currentVersions = ["sound": 2]
        var lines: [String] = []
        store.note = { lines.append($0) }
        let stored = run("sound", version: 2, outcome: .failed(reason: CatalogRow.IssueRunReading.unreadableReason))
        // What shows: the reason, and — because the rule WILL ask (failed once at this build's version) — the promise.
        let stand = run("sound", version: 2, outcome: .failed(reason: "the stored result could not be read; eligible to be checked again (Analyze \u{25B8} Issues \u{25B8} Run now, or Check for Issues)"))
        let rows = [loaded(hex(1), stored, readable: false), loaded(hex(2), run("sound", version: 2))]
        #expect(store.apply(rows, takenAt: store.commitEpoch))
        #expect(store.apply(rows, takenAt: store.commitEpoch))
        #expect(store.unreadable == 1)
        #expect(store.entries(for: hex(1)).first?.readable == false)
        #expect(store.runs(for: hex(1)) == [stand])
        #expect(store.needs("sound", currentVersion: 2, for: hex(1)), "it is analyzed again")
        #expect(lines.filter { $0.contains("could not be read") }.count == 1)
        // A row the rule has given up on, or a newer build's, promises nothing.
        store.apply([loaded(hex(1), stored, attempts: 3, readable: false)], takenAt: store.commitEpoch)
        #expect(store.runs(for: hex(1)) == [stored], "three failures at this version: no promise")
        store.currentVersions = ["sound": 1]
        store.apply([loaded(hex(1), stored, attempts: 1, readable: false)], takenAt: store.commitEpoch)
        #expect(store.runs(for: hex(1)) == [stored], "a newer version's row: this build will not redo it")
        store.currentVersions = [:]
        #expect(store.runs(for: hex(1)) == [stored], "a detector this build does not have")
    }

    @Test("needs is false whenever the answer could not be stored: not loaded, or the session refuses writes — and true again when it can")
    func needsFollowsWhatTheSessionCanStore() {
        var refusal: String? = nil
        let store = IssueStore()
        store.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issue-store-logic"), writeRefusal: { refusal }, commit: { _, _ in nil }))
        #expect(!store.needs("structure", currentVersion: 1, for: hex(1)), "attached, not loaded")
        store.apply([], takenAt: store.commitEpoch)
        #expect(store.needs("structure", currentVersion: 1, for: hex(1)))
        refusal = "the catalog can't save (held — a test job); try again when that job finishes"
        #expect(!store.needs("structure", currentVersion: 1, for: hex(1)), "held: the door would refuse the answer")
        refusal = nil
        #expect(store.needs("structure", currentVersion: 1, for: hex(1)))
    }

    @Test("the words of each refusal name the content by a short prefix and never a path")
    func refusalWords() {
        let item = IssueStore.Item(digest: hex(0xabcdef), run: run("sound", version: 2))
        #expect(IssueStore.words(.contentMissing, item).contains("is not in catalog.sqlite"))
        #expect(IssueStore.words(.contentMissing, item).contains(String(hex(0xabcdef).prefix(12))))
        #expect(IssueStore.words(.olderVersion(stored: 5), item) == "catalog.sqlite already holds an answer from sound version 5, newer than this version 2")
        #expect(IssueStore.words(.unstorable("the run has no detector name"), item) == "the run has no detector name")
    }

    @Test("the seam with a session-memory store: empty, then both detectors in order, then the newer run replaces its own detector's")
    func theSeamOnASessionStore() {
        let seen = exerciseSeam(SessionIssueRuns(), digest: hex(7))
        #expect(seen[0].isEmpty)
        #expect(seen[1].map(\.detector) == ["sound", "structure"])
        #expect(seen[2].map(\.version) == [2, 2])
        #expect(seen[2].last?.issues.isEmpty == true)
    }
}

// MARK: - TRUTH + WRITER + ISOLATION on catalog.sqlite

@MainActor
private func launch(_ scene: CutoverScene) async throws {
    try await scene.launchOnSQLite()
    try #require(scene.model.catalogCutover.isSQLiteAuthority, "the scene launched on catalog.sqlite")
    // The launch started its own load in the background. This one CANCELS it
    // (a cancelled load applies nothing and says nothing), so when it returns
    // no load of the launch is still in flight to race the test.
    #expect(await scene.model.issueStore.load() == nil)
    #expect(scene.model.issueStore.isKnown)
}

/// Quit and launch again: the store closed, a NEW model on the same folder
/// runs the launch — nothing in memory survives from the first session.
@MainActor
private func relaunch(_ scene: CutoverScene, from model: VideoScanModel) async throws -> VideoScanModel {
    if let committer = model.catalogCutover.committer { await committer.repository.close() }
    let sandbox = scene.sandbox
    let fresh = VideoScanModel(logDirectory: sandbox.logs)
    fresh.catalogStore = CatalogStore(directory: sandbox.catalogDir)
    fresh.mediaLedger = MediaLedger(directory: sandbox.root.appendingPathComponent("ledger", isDirectory: true))
    fresh.records = fresh.loadCatalogAtLaunch()
    try #require(fresh.catalogCutover.isSQLiteAuthority, "the relaunch opened catalog.sqlite")
    #expect(await fresh.issueStore.load() == nil)
    return fresh
}

@MainActor
private func close(_ model: VideoScanModel) async {
    if let committer = model.catalogCutover.committer { await committer.repository.close() }
}

@MainActor
private func digest(_ scene: CutoverScene, _ shape: PoisonedCatalogFixture.Shape) throws -> String {
    try #require(CatalogCommit.digest(of: try scene.record(shape)))
}

@MainActor
private func table(_ model: VideoScanModel, _ digest: String) async throws -> [CatalogRow.IssueRunReading] {
    let repository = try #require(model.catalogCutover.committer?.repository)
    return try await repository.read { try $0.issueRuns(digest: digest) }
}

@Suite("Issue store — truth and the writer cases on catalog.sqlite", .serialized)
@MainActor
struct IssueStoreTruthTests {

    @Test("TRUTH: a fresh catalog has no runs; a recorded run reads back equal — from the store, for the byte copy, from the table's derived columns — and again after a relaunch")
    func aRunReadsBackEqualAndSurvivesRelaunch() async throws {
        let scene = try CutoverScene.make("issues_truth"); defer { scene.cleanup() }
        try await launch(scene)
        let shared = try digest(scene, .curatedConflictA)
        #expect(try digest(scene, .curatedConflictB) == shared, "the fixture's two rows are byte copies")
        let store = scene.model.issueStore
        #expect(store.contentCount == 0, "nothing has been looked at")
        #expect(store.needs("sound", currentVersion: 2, for: shared))
        let sound = run("sound", version: 2, [.note, .minor, .significant], summary: "B")
        let structure = run("structure", version: 1, outcome: .notApplicable(reason: "no picture or sound"))
        #expect(store.record(sound, for: shared) == .recorded(attempts: 1))
        #expect(store.set([structure], for: shared.uppercased()) == nil)
        #expect(store.runs(for: shared) == [sound, structure])
        // The OTHER row's list: asked by its own record's digest.
        #expect(store.runs(for: try #require(CatalogCommit.digest(of: try scene.record(.curatedConflictB)))) == [sound, structure])
        #expect(store.runs(for: try digest(scene, .healthy)).isEmpty, "no other content gained a run")
        #expect(!store.needs("sound", currentVersion: 2, for: shared))
        let rows = try await table(scene.model, shared)
        #expect(rows.map(\.detector) == ["sound", "structure"])
        #expect(rows.first?.worst == "significant")
        #expect(rows.first?.issueCount == 2, "notes are not counted")
        #expect(rows.first?.summary == "B")
        #expect(rows.first?.attempts == 1)
        #expect(rows.first?.analyzedAt == 1_796_000_000)
        #expect(rows.last?.outcome == "notApplicable")
        #expect(rows.last?.worst == nil)
        let log = scene.sandbox.catalogLogText()
        #expect(log.contains("Issues: OUTCOME record 1 run: 1 stored for 1 content, 0 refused"), "\(log.suffix(600))")
        #expect(log.contains("via issues"), "the committer's own OUTCOME line names the table")

        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: shared) == [sound, structure], "equal to the last field after close and reopen")
        #expect(fresh.issueStore.contentCount == 1)
        #expect(fresh.issueStore.unreadable == 0)
        await close(fresh)
    }

    @Test("a newer run replaces its detector's row (one row, never two); attempts climb on a failure at the same version; an older detector's run is refused with words")
    func replaceAttemptsAndOlderVersion() async throws {
        let scene = try CutoverScene.make("issues_replace"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let failed = run("sound", version: 2, outcome: .failed(reason: "the decode stopped early"))
        #expect(store.record(failed, for: d) == .recorded(attempts: 1))
        #expect(store.record(failed, for: d) == .recorded(attempts: 2))
        #expect(store.needs("sound", currentVersion: 2, for: d))
        #expect(store.record(failed, for: d) == .recorded(attempts: 3))
        #expect(!store.needs("sound", currentVersion: 2, for: d), "three failures at this version: given up")
        #expect(store.needs("sound", currentVersion: 3, for: d), "the next version looks again")
        let v3 = run("sound", version: 3, [.minor], summary: "B")
        #expect(store.record(v3, for: d) == .recorded(attempts: 1))
        #expect(try await table(scene.model, d).count == 1, "replaced, never a second row")
        let generation = try #require(scene.model.catalogCutover.committer?.knownGeneration)
        let stale = store.record(run("sound", version: 2, []), for: d)
        #expect(stale == .refused("catalog.sqlite already holds an answer from sound version 3, newer than this version 2"))
        #expect(scene.model.catalogCutover.committer?.knownGeneration == generation, "a batch that stores nothing commits nothing")
        #expect(store.runs(for: d) == [v3])
        #expect(scene.sandbox.catalogLogText().contains("Issues: REFUSED sound v2 for content \(d.prefix(12))…"))
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: d) == [v3])
        #expect(fresh.issueStore.stored(for: d, detector: "sound") == IssueRunNeed.Stored(version: 3, outcome: "looked", attempts: 1))
        await close(fresh)
    }

    @Test("the seam on the catalog-backed store answers exactly as the session-memory one does, and it is in catalog.sqlite afterwards")
    func theSeamOnTheCatalogStore() async throws {
        let scene = try CutoverScene.make("issues_seam"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let onCatalog = exerciseSeam(scene.model.issueStore, digest: d)
        let inMemory = exerciseSeam(SessionIssueRuns(), digest: d)
        #expect(onCatalog == inMemory)
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: d) == inMemory[2])
        await close(fresh)
    }

    @Test("WRITER: a run recorded inside the 2 s debounce window of a record edit — both land, both survive the relaunch")
    func insideTheDebounceWindow() async throws {
        let scene = try CutoverScene.make("issues_debounce"); defer { scene.cleanup() }
        try await launch(scene)
        let healthy = try scene.record(.healthy)
        let d = try digest(scene, .healthy)
        healthy.userNotes = "typed just before the detector finished"
        scene.model.saveCatalogDebounced()
        let committer = try #require(scene.model.catalogCutover.committer)
        #expect(committer.isBusy, "the edit is waiting on the debounce timer")
        let written = run("structure", version: 2, [.broken])
        #expect(scene.model.issueStore.record(written, for: d) == .recorded(attempts: 1))
        #expect(committer.blockedReason == nil, "the side-table commit did not block the record commit")
        #expect(scene.model.saveCatalogNow(), "the edit inside the window still commits")
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: d) == [written])
        #expect(fresh.records.first { $0.id == healthy.id }?.userNotes == "typed just before the detector finished")
        await close(fresh)
    }

    @Test("WRITER: during a job's write hold the run is REFUSED with the hold's words, nothing is written and nothing shows; after release it lands and survives the relaunch")
    func duringAWriteHold() async throws {
        let scene = try CutoverScene.make("issues_hold"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let written = run("structure", version: 2, [.significant])
        #expect(await scene.model.catalogStore.holdWrites(reason: "a test job", owner: CatalogWriteHoldOwner()) == .taken)
        let held = store.record(written, for: d)
        guard case .refused(let words) = held else { Issue.record("expected a refusal, got \(held)"); return }
        #expect(words.contains("held — a test job"))
        #expect(store.writeRefusal != nil)
        #expect(store.runs(for: d).isEmpty, "a refused run never shows")
        #expect(try await table(scene.model, d).isEmpty, "nothing written")
        #expect(scene.sandbox.catalogLogText().contains("Issues: REFUSED record 1 run"))
        scene.model.catalogStore.releaseWriteHold()
        #expect(store.record(written, for: d) == .recorded(attempts: 1))
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: d) == [written])
        await close(fresh)
    }

    @Test("WRITER: across a role flip — the master records, the viewer is refused (nothing written) yet still READS, the master again replaces; the relaunch shows the master's last run")
    func acrossAViewerMasterFlip() async throws {
        let scene = try CutoverScene.make("issues_flip"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let first = run("structure", version: 1, [.broken])
        #expect(store.record(first, for: d) == .recorded(attempts: 1))
        scene.model.updateReadOnlyFacts { $0.viewerRole = true }
        let refused = store.record(run("structure", version: 2, []), for: d)
        guard case .refused(let words) = refused else { Issue.record("expected a refusal, got \(refused)"); return }
        #expect(words.contains("viewer"))
        #expect(try await table(scene.model, d).map(\.detectorVersion) == [1], "the viewer wrote nothing")
        #expect(store.runs(for: d) == [first], "and the viewer still reads what the table holds")
        #expect(await store.load() == nil, "a viewer can load")
        #expect(store.runs(for: d) == [first])
        scene.model.updateReadOnlyFacts { $0.viewerRole = false }
        let second = run("structure", version: 2, [])
        #expect(store.record(second, for: d) == .recorded(attempts: 1))
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: d) == [second])
        await close(fresh)
    }

    @Test("ISOLATION: a poisoned row (a report that is not JSON) shows as a FAILED run with one log line, never a crash; its neighbour is untouched; it is asked for again and a fresh run repairs it — through a relaunch")
    func poisonedReport() async throws {
        let scene = try CutoverScene.make("issues_poison"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy), other = try digest(scene, .curatedConflictA)
        let store = scene.model.issueStore
        let good = run("structure", version: 2, [.broken])
        #expect(store.record([.init(digest: d, run: good), .init(digest: other, run: good)]) == [.recorded(attempts: 1), .recorded(attempts: 1)])
        try scene.execSQL("UPDATE issue_runs SET report = '{\"detector\": 42, not json' WHERE digest = '\(d)';")
        #expect(await store.load() == nil)
        #expect(store.unreadable == 1)
        let shown = try #require(store.runs(for: d).first)
        #expect(shown.outcome == .failed(reason: "the stored result could not be read; eligible to be checked again (Analyze \u{25B8} Issues \u{25B8} Run now, or Check for Issues)"),
                "structure v2 is this build's version and the row had not failed: the rule will ask again, so the words say so")
        #expect(shown.detector == "structure")
        #expect(shown.version == 2)
        #expect(shown.issues.isEmpty, "an unreadable row never shows a verdict")
        #expect(store.runs(for: other) == [good], "the neighbour is untouched")
        #expect(store.needs("structure", currentVersion: 2, for: d), "it is analyzed again")
        #expect(await store.load() == nil)
        let said = scene.sandbox.catalogLogText().components(separatedBy: "could not be read — shown as failed").count - 1
        #expect(said == 1, "said once, not per load")
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.unreadable == 1, "still there after a relaunch — nothing rewrote it silently")
        #expect(fresh.issueStore.record(good, for: d) == .recorded(attempts: 1), "the stored row said 'looked': the repair is attempt 1")
        #expect(fresh.issueStore.runs(for: d) == [good])
        #expect(await fresh.issueStore.load() == nil)
        #expect(fresh.issueStore.unreadable == 0)
        await close(fresh)
    }

    @Test("ISOLATION: a content catalog.sqlite does not hold, and a run the table cannot hold, are each refused with a logged reason — and the rest of the batch still lands")
    func strangersAreRefusedAndTheRestLands() async throws {
        let scene = try CutoverScene.make("issues_missing"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let good = run("structure", version: 2, [.minor])
        let outcomes = store.record([.init(digest: hex(0xdead), run: good), .init(digest: d, run: run("sound", version: 0)),
                                     .init(digest: d, run: run("", version: 1)), .init(digest: d, run: good)])
        #expect(outcomes.count == 4)
        guard case .refused(let missing) = outcomes[0] else { Issue.record("expected a refusal, got \(outcomes[0])"); return }
        #expect(missing.contains("is not in catalog.sqlite"))
        guard case .refused(let badVersion) = outcomes[1] else { Issue.record("expected a refusal, got \(outcomes[1])"); return }
        #expect(badVersion.contains("version 0"))
        guard case .refused(let noName) = outcomes[2] else { Issue.record("expected a refusal, got \(outcomes[2])"); return }
        #expect(noName.contains("no detector name"))
        #expect(outcomes[3] == .recorded(attempts: 1))
        #expect(store.runs(for: d) == [good])
        #expect(store.runs(for: hex(0xdead)).isEmpty)
        #expect(!store.needs("structure", currentVersion: 2, for: hex(0xdead)), "refused as not in catalog.sqlite: not asked for again this session")
        #expect(!store.needs("structure", currentVersion: 2, for: hex(0xdead).uppercased()))
        #expect(store.needs("structure", currentVersion: 2, for: hex(0xfeed)), "a content the door has not refused is still asked for")
        #expect(await store.load() == nil)
        #expect(store.needs("structure", currentVersion: 2, for: hex(0xdead)), "a fresh read of the table asks again")
        let log = scene.sandbox.catalogLogText()
        #expect(log.contains("Issues: REFUSED structure v2 for content \(hex(0xdead).prefix(12))… — content"))
        #expect(log.contains("Issues: OUTCOME record 4 runs: 1 stored for 1 content, 3 refused"))
        #expect(scene.model.catalogCutover.committer?.blockedReason == nil, "a refused run never blocks the catalog")

        // A batch of strangers only: nothing commits, each keeps its own reason.
        let generation = try #require(scene.model.catalogCutover.committer?.knownGeneration)
        let none = store.record([.init(digest: hex(0xbeef), run: good), .init(digest: d, run: run("sound", version: 0))])
        #expect(none.count == 2)
        guard case .refused(let first) = none[0], case .refused(let second) = none[1] else { Issue.record("expected refusals, got \(none)"); return }
        #expect(first.contains("is not in catalog.sqlite"))
        #expect(second.contains("version 0"))
        #expect(scene.model.catalogCutover.committer?.knownGeneration == generation, "no commit")
        #expect(store.set([good], for: hex(0xbeef))?.contains("is not in catalog.sqlite") == true, "the seam says why")
        #expect(scene.model.catalogCutover.committer?.blockedReason == nil)
        await close(scene.model)
    }

    // MARK: Codex cycle #406

    @Test("Codex #406 F1: a digest with an embedded NUL (the binding would cut it to another content's digest) is refused with words, overwrites nothing, shows nothing — and the valid run beside it lands")
    func codex406ANulSuffixedDigestIsRefused() async throws {
        let scene = try CutoverScene.make("issues_c406_f1"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy), other = try digest(scene, .curatedConflictA)
        let store = scene.model.issueStore
        let old = run("structure", version: 1, [.broken]), good = run("sound", version: 3, [.minor], summary: "B")
        #expect(store.record(old, for: d) == .recorded(attempts: 1))
        let forged = d + "\u{0}missing"
        let outcomes = store.record([.init(digest: forged, run: run("structure", version: 2, [])),
                                     .init(digest: d, run: run("structure\u{0}other", version: 2, [])),
                                     .init(digest: other, run: good)])
        #expect(outcomes.count == 3)
        guard case .refused(let words) = outcomes[0] else { Issue.record("expected a refusal, got \(outcomes[0])"); return }
        #expect(words.contains("is not a whole-file SHA-256"))
        guard case .refused(let detectorWords) = outcomes[1] else { Issue.record("expected a refusal, got \(outcomes[1])"); return }
        #expect(detectorWords.contains("NUL"))
        #expect(outcomes[2] == .recorded(attempts: 1))
        #expect(store.runs(for: d) == [old], "the stored answer is the one shown")
        #expect(store.runs(for: forged).isEmpty, "nothing is shown under a key that is not a digest")
        #expect(try await table(scene.model, d).map(\.detectorVersion) == [1], "the table's row was not overwritten")
        #expect(store.runs(for: other) == [good])
        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.runs(for: d) == [old])
        await close(fresh)
    }

    @Test("Codex #406 F2: a failed row whose attempts sit at the integer limit — the run that replaces it is stored (the count saturates), the run beside it lands, and the catalog still takes writes")
    func codex406AttemptsAtTheIntegerLimit() async throws {
        let scene = try CutoverScene.make("issues_c406_f2"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy), other = try digest(scene, .curatedConflictA)
        let store = scene.model.issueStore
        let failed = run("sound", version: 2, outcome: .failed(reason: "timed out"))
        #expect(store.record(failed, for: d) == .recorded(attempts: 1))
        try scene.execSQL("UPDATE issue_runs SET attempts = 9223372036854775807;")
        #expect(await store.load() == nil)
        #expect(!store.needs("sound", currentVersion: 2, for: d), "far past three: given up at this version")
        #expect(store.record([.init(digest: d, run: failed), .init(digest: other, run: failed)]) == [.recorded(attempts: Int.max), .recorded(attempts: 1)])
        #expect(scene.model.catalogCutover.committer?.blockedReason == nil)
        #expect(store.record(run("sound", version: 3), for: d) == .recorded(attempts: 1), "the catalog still takes writes")
        await close(scene.model)
    }

    @Test("ISOLATION: a load snapshot taken before a commit never replaces the newer committed state; a re-attach clears the projection until the next load")
    func anOlderLoadSnapshotNeverWins() async throws {
        let scene = try CutoverScene.make("issues_load"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let old = run("structure", version: 1, [.broken]), new = run("structure", version: 2, [])
        _ = store.record(old, for: d)
        let takenAt = store.commitEpoch                       // a load reads here (the v1 run)…
        _ = store.record(new, for: d)                          // …a detector commits v2 while it is suspended…
        #expect(store.apply([loaded(d, old)], takenAt: takenAt) == false, "…and its older snapshot is not applied")
        #expect(store.runs(for: d) == [new])
        store.attach(try #require(store.backing))
        #expect(store.runs(for: d).isEmpty)
        #expect(!store.needs("structure", currentVersion: 2, for: d), "not loaded: no work is asked for on a guess")
        #expect(await store.load() == nil)
        #expect(store.runs(for: d) == [new])
        await close(scene.model)
    }
}

// MARK: - SCALE

@Suite("Issue store — SCALE (100k rows)", .serialized)
@MainActor
struct IssueStoreScaleTests {

    /// 100k contents each with one stored structure run (every 20th with an
    /// issue), planted with SQL; then the store's three costs, on a real
    /// catalog.sqlite through the real committer:
    ///   load     the one whole-table read + decode + index   budget 10 s
    ///   lookup   100k `runs(for:)` (the table column's cost)  budget 2 s
    ///   write    1,000 runs in one batch, with read-back      budget 5 s
    /// (Debug. Measured 2026-11-30 on the M5 Ultra: 0.43 s, 0.16 s, 0.09 s.)
    /// An O(n) lookup would be 10^10 steps; a commit per run would be 1,000
    /// fsyncs.
    @Test(.timeLimit(.minutes(5)))
    func hundredThousandRows() async throws {
        let scene = try CutoverScene.make("issues_scale"); defer { scene.cleanup() }
        try await launch(scene)
        let n = 100_000
        let clean = try CatalogRow.IssueRunColumns(run: run("structure", version: 2), digest: hex(1)).report
        let flawed = try CatalogRow.IssueRunColumns(run: run("structure", version: 2, [.broken, .note]), digest: hex(1)).report
        #expect(!clean.contains("'") && !flawed.contains("'"), "the fixtures splice into SQL as literals")
        try scene.execSQL("""
            BEGIN;
            WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < \(n))
            INSERT INTO content (digest, byte_count, first_seen_at, first_seen_how)
            SELECT printf('%064x', n + 16777216), 100, 1700000000, 'rescan' FROM seq;
            WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM seq WHERE n < \(n))
            INSERT INTO issue_runs (digest, detector, detector_version, policy, outcome, worst, issue_count, attempts, report, analyzed_at)
            SELECT printf('%064x', n + 16777216), 'structure', 2, 'v2', 'looked',
                   CASE WHEN n % 20 = 0 THEN 'broken' END, CASE WHEN n % 20 = 0 THEN 1 ELSE 0 END, 1,
                   CASE WHEN n % 20 = 0 THEN '\(flawed)' ELSE '\(clean)' END, 1796000000 FROM seq;
            COMMIT;
            """)
        let store = scene.model.issueStore
        let clock = ContinuousClock()
        var words: String? = "not run"
        let load = await clock.measure { words = await store.load() }
        #expect(words == nil)
        #expect(store.contentCount == n)
        #expect(store.unreadable == 0)

        var withIssues = 0, runs = 0
        let lookup = clock.measure {
            for i in 1...n {
                let found = store.runs(for: hex(i + 16_777_216))
                runs += found.count
                if found.first?.worst != nil { withIssues += 1 }
            }
        }
        #expect(runs == n)
        #expect(withIssues == n / 20)

        let batch = (1...1_000).map { IssueStore.Item(digest: hex($0 * 97 + 16_777_216), run: run("sound", version: 3, $0 % 10 == 0 ? [.minor] : [], summary: "A")) }
        var outcomes: [IssueStore.RecordOutcome] = []
        let write = clock.measure { outcomes = store.record(batch) }
        #expect(outcomes.count == 1_000)
        #expect(outcomes.allSatisfy { $0 == .recorded(attempts: 1) })
        #expect(store.runs(for: hex(97 + 16_777_216)).map(\.detector) == ["sound", "structure"])
        print("[issue-store] 100k rows: load \(load), 100k lookups \(lookup), 1,000-run batch \(write)")
        #expect(load < .seconds(10))
        #expect(lookup < .seconds(2))
        #expect(write < .seconds(5))

        let fresh = try await relaunch(scene, from: scene.model)
        #expect(fresh.issueStore.contentCount == n, "and the relaunch reads them all back")
        #expect(fresh.issueStore.runs(for: hex(97 + 16_777_216)).map(\.detector) == ["sound", "structure"])
        await close(fresh)
    }
}

// MARK: - REVIEW 2026-11-30 (reviewer agent) — written against 6523bc695

@Suite("Issue store — REVIEW 2026-11-30", .serialized)
@MainActor
struct IssueStoreReviewTests {

    /// Pins IssueStore.swift:155-159 (`attachAndLoad` is the ONLY load) and
    /// CatalogCommitter.swift:619-651 (`reopen` tells no store). Reopen is
    /// what the committer asks for after "another writer committed
    /// generation N": the table may hold rows this session never saw, and
    /// the projection — "a read-only projection of the whole table" — is not
    /// read again until the next launch.
    @Test("REVIEW: after Catalog ▸ Reopen the projection is the table — a row another writer stored shows, and is not asked for again")
    func afterReopenTheProjectionIsTheTable() async throws {
        let scene = try CutoverScene.make("issues_review_reopen"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let committer = try #require(scene.model.catalogCutover.committer)
        // Drain the launch's own unstructured load (attachAndLoad's Task) so it cannot read the row planted below.
        try await Task.sleep(for: .milliseconds(500))
        let foreign = run("structure", version: 2, [.broken])
        let report = try CatalogRow.IssueRunColumns(run: foreign, digest: d).report
        try #require(!report.contains("'"))
        try scene.execSQL("""
            INSERT INTO issue_runs (digest, detector, detector_version, policy, outcome, worst, issue_count, attempts, report, analyzed_at)
            VALUES ('\(d)', 'structure', 2, 'v2', 'looked', 'broken', 1, 1, '\(report)', 1796000000);
            """)
        try await Task.sleep(for: .milliseconds(300))
        try #require(store.runs(for: d).isEmpty, "precondition: no load of this session has seen the other writer's row")
        committer.block("another writer committed generation 9 (this session expected 8) — reopen the catalog")
        await committer.reopen(at: scene.databaseURL)
        try #require(committer.blockedReason == nil, "the reopen left the catalog writable: \(committer.blockedReason ?? "")")
        try #require(try await table(scene.model, d).map(\.detectorVersion) == [2], "the table holds the other writer's row")
        for _ in 0..<100 where store.runs(for: d).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.runs(for: d) == [foreign], "the table holds a BROKEN verdict; the store still says 'not checked yet'")
        #expect(!store.needs("structure", currentVersion: 2, for: d), "and asks for the analysis again")
        await close(scene.model)
    }

    /// Pins IssueStore.swift:247-250: `needs` asks only `isLoaded`. In a
    /// session that cannot store a run (viewer, read-only, blocked) it still
    /// says "yes, analyze" for every unchecked file — work whose answer is
    /// then refused at the door, every pass, for the whole session.
    /// Review item 2b: after a write whose commit could not be confirmed the
    /// store claimed "Nothing was written." Here the door stores the run and
    /// THEN reports a failure (what an unknown COMMIT result looks like from
    /// above): the store must not claim either way, and must read the table
    /// again so what shows is what the table holds.
    @Test("a write whose commit is not confirmed: the log says the runs MAY not have been stored, never 'Nothing was written', and the table is read again — the stored run shows")
    func anUnconfirmedCommitIsNotClaimedEitherWay() async throws {
        let scene = try CutoverScene.make("issues_review_unconfirmed"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let committer = try #require(scene.model.catalogCutover.committer)
        let store = IssueStore()
        var lines: [String] = []
        store.note = { lines.append($0) }
        store.attach(IssueRunCatalogBacking(repository: committer.repository, writeRefusal: { nil }, commit: { what, body in
            _ = committer.commitSideTables(what, via: .issues, body)
            return "the commit could not be confirmed"
        }))
        #expect(await store.load() == nil)
        let written = run("structure", version: 2, [.broken])
        #expect(store.record(written, for: d) == .refused("the commit could not be confirmed"))
        #expect(lines.contains { $0.contains("may not have been stored") && $0.contains("read again") }, "\(lines)")
        #expect(!lines.contains { $0.contains("Nothing was written") }, "a claim that cannot be known: \(lines)")
        for _ in 0..<100 where store.runs(for: d).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(store.runs(for: d) == [written], "the table holds it, so it shows")
        #expect(try await table(scene.model, d).count == 1)
        await close(scene.model)
    }

    /// Review item 6: the load is one held task; a newer load cancels the
    /// older, which applies nothing and says nothing.
    @Test("two loads at once: the newer cancels the older — the older says 'superseded', logs nothing, and the store ends loaded with the table's rows")
    func aNewerLoadCancelsTheOlder() async throws {
        let scene = try CutoverScene.make("issues_review_cancel"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        let written = run("structure", version: 2, [.minor])
        #expect(store.record(written, for: d) == .recorded(attempts: 1))
        var lines: [String] = []
        store.note = { lines.append($0) }
        let older = Task { @MainActor in await store.load() }
        await Task.yield()                                   // the older load is now suspended in its read
        let newer = await store.load()
        let olderWords = await older.value
        #expect(newer == nil)
        #expect(olderWords == nil || olderWords == IssueStore.superseded, "\(olderWords ?? "nil")")
        #expect(store.isKnown)
        #expect(store.runs(for: d) == [written])
        #expect(lines.isEmpty, "a superseded load is not a failure: \(lines)")
        store.attach(try #require(store.backing))           // a re-attach: nothing is known until the next load
        #expect(!store.isKnown)
        #expect(await store.load() == nil)
        #expect(store.isKnown)
        await close(scene.model)
    }

    @Test("REVIEW: a session that cannot store a run asks for no analysis (viewer)")
    func aViewerAsksForNoWork() async throws {
        let scene = try CutoverScene.make("issues_review_viewer"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        #expect(store.needs("structure", currentVersion: 2, for: d), "the master asks")
        scene.model.updateReadOnlyFacts { $0.viewerRole = true }
        try #require(store.writeRefusal != nil, "the viewer cannot store a run")
        #expect(!store.needs("structure", currentVersion: 2, for: d), "asked for an analysis whose answer the door will refuse")
        scene.model.updateReadOnlyFacts { $0.viewerRole = false }
        await close(scene.model)
    }

    /// Pins IssueStore.swift:185-188: a load that FAILS leaves `isLoaded`
    /// false for the session, so `needs` is false for every file — the
    /// background check is off until relaunch — and the one log line says
    /// only "files show as not checked". (The give-up line at :183 does say
    /// it.) Nothing retries.
    @Test("REVIEW: a failed load says in the log that no background check will be asked for")
    func aFailedLoadSaysBackgroundChecksStop() async throws {
        let scene = try CutoverScene.make("issues_review_loadfail"); defer { scene.cleanup() }
        try await launch(scene)
        let d = try digest(scene, .healthy)
        let store = scene.model.issueStore
        var lines: [String] = []
        store.note = { lines.append($0) }
        store.attach(try #require(store.backing))
        await close(scene.model)                                   // the read now throws
        try #require(await store.load() != nil, "the load failed")
        #expect(!store.isLoaded)
        #expect(!store.isKnown, "the seam says so: a view must not show 'Not checked yet'")
        #expect(!store.needs("structure", currentVersion: 2, for: d), "no work is asked for — for the rest of the session")
        #expect(lines.contains { $0.contains("no background check") }, "the log never says the background check is off: \(lines)")
    }

    /// Measures IssueStore.swift:207-221 alone: `apply` runs on the MAIN
    /// actor and is O(rows). `hundredThousandRows` times read + decode +
    /// apply together against 10 s (measured 0.43 s), so it would still pass
    /// with seconds of main-actor work. 100k contents × 3 detectors.
    @Test("REVIEW: apply (the main-actor share of the launch load) at 300k rows stays under 250 ms", .timeLimit(.minutes(2)))
    func applyOnTheMainActorAtThreeHundredThousandRows() {
        let store = IssueStore()
        let detectors = [run("checkMedia", version: 1), run("sound", version: 3, summary: "A"), run("structure", version: 2)]
        var rows: [IssueStore.Loaded] = []
        rows.reserveCapacity(300_000)
        for n in 1...100_000 {
            let d = hex(n + 16_777_216)
            for r in detectors { rows.append(loaded(d, n % 50 == 0 ? run(r.detector, version: r.version, [.broken, .note]) : r)) }
        }
        var applied = false
        let took = ContinuousClock().measure { applied = store.apply(rows, takenAt: store.commitEpoch) }
        #expect(applied)
        #expect(store.contentCount == 100_000)
        print("[issue-store-review] apply of 300k rows on the main actor: \(took)")
        #expect(took < .milliseconds(250), "the main actor was held for \(took)")
    }
}

// MARK: - SENSOR

@Suite("Issue store — sensors")
@MainActor
struct IssueStoreSensorTests {

    @Test("the store holds no SQL, imports no database library and adds no model extension; its one door names the table; one place records a run")
    func theStoreHoldsNoSQL() throws {
        let store = try SourceTree.appCode(named: "Issues/IssueStore.swift")
        #expect(!store.isEmpty)
        // "import " + "GRDB": spelled apart so this file never reads as a GRDB importer (CatalogStoreSensorTests).
        for token in ["extension VideoScanModel", "import " + "GRDB", "INSERT ", "UPDATE ", "DELETE ", "SELECT ", "writeBlocking", "sqlite3"] {
            #expect(!store.contains(token), "IssueStore.swift contains \(token)")
        }
        #expect(store.contains("commitSideTables(what, via: .issues, body)"), "the one door")
        #expect(store.components(separatedBy: "commitSideTables(").count - 1 == 1)
        #expect(store.components(separatedBy: "recordIssueRun(").count - 1 == 1, "one place records a run")
        #expect(store.contains("final class IssueStore: ObservableObject, IssueRunStoring"), "it IS the seam's catalog-backed implementation")
    }

    @Test("nothing else in the app records a run or names the issues side table: IssueStore is the only writer of issue_runs")
    func nothingElseWritesARun() throws {
        var writers: [String] = [], doors: [String] = [], sql: [String] = []
        for source in SourceTree.appSources {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            if code.contains("recordIssueRun(") { writers.append(source.relative) }
            if code.contains("via: .issues") { doors.append(source.relative) }
            if code.contains("issue_runs") || code.contains("av_sync_results") { sql.append(source.relative) }
        }
        #expect(writers == ["Issues/IssueStore.swift"], "\(writers)")
        #expect(doors == ["Issues/IssueStore.swift"], "\(doors)")
        #expect(sql.isEmpty, "the app names a table only through Core's doors: \(sql)")
    }

    @Test("the side-table door has an issues case, the model holds ONE store as a stored property (no extension), and the launch attaches and loads it")
    func theWiring() throws {
        let committer = try SourceTree.appCode(named: "Catalog/CatalogCommitter.swift")
        #expect(committer.contains("case issues\n"))
        let model = try SourceTree.appCode(named: "Model/VideoScanModel.swift")
        #expect(model.components(separatedBy: "IssueStore()").count - 1 == 1)
        #expect(model.contains("let issueStore = IssueStore()"))
        let flip = try SourceTree.appCode(named: "Catalog/CatalogAuthorityFlip.swift")
        #expect(flip.contains("issueStore.attachAndLoad(committer)"), "one call: the log sink, the committer's door, the one load")
        #expect(flip.components(separatedBy: "issueStore.").count - 1 == 1, "attached in exactly one place")
    }
}
