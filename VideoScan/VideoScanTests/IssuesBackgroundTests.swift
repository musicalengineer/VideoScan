// IssuesBackgroundTests.swift — Issues stage 4: the background pass
// (IssuesBackgroundJob, `AnalyzeCycler.issues`; docs/design/issues.md §6,
// §9 stage 4, §10). The pass runs on a sandbox catalog.sqlite through the
// real IssueStore; the engine is the verb's seam with canned measurements
// (the real ffprobe / ffmpeg run in IssuesBackgroundMediaTests).
//
// Dimensions (CLAUDE.md rule 8, a catalog writer):
//   LOGIC      need-driven selection (what is current is not read; a second
//              pass reads nothing); headers first, then sound smallest
//              first; batch boundaries (never one generation a run); the
//              consent guard; unreachable is not an attempt; audio-only
//              gets no sound decode; a failed file is retried up to the
//              limit and then left with its failed row.
//   TRUTH      the Catalog cell equals the Inspector's list for the same
//              digest; after a relaunch the column shows the same and
//              nothing is analysed again; a byte copy is read once.
//   WRITER     a pass inside the 2 s debounce window of a record edit;
//              during a job's write hold (waits, then stores); across a
//              role flip (refused as a viewer: said, nothing written; the
//              master's next pass stores) — each relaunched.
//   ISOLATION  an unknown store refuses the pass; an unreadable stored row
//              is checked again and repaired; a file that disappears
//              mid-pass keeps no run; a missing tool refuses the pass.
//   SENSOR     one engine (no second measuring path), no media write, no
//              SQL, the registry row and its wiring.
//   SCALE      planning 100,000 records inside a stated budget.
//
// Suites (filter by SUITE): IssuesBackgroundJobTests ·
// IssuesBackgroundWriterTests · IssuesBackgroundScaleTests ·
// IssuesBackgroundSensorTests
// Synthetic names, digests and sentences only.

import Combine
import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private typealias J = IssuesCheckJobFixture
private typealias F = SoundGradeFixture

/// Every request the engine was handed, in order.
private final class RequestLog: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var requests: [IssuesProbe.Request] = []
    func add(_ request: IssuesProbe.Request) { lock.lock(); requests.append(request); lock.unlock() }
    var all: [IssuesProbe.Request] { lock.lock(); defer { lock.unlock() }; return requests }
    func names(listens: Bool) -> [String] { all.filter { $0.listens == listens }.map { ($0.path as NSString).lastPathComponent } }
}

/// The engine with canned measurements: what `IssuesProbe.check` does with a
/// request, minus the two processes. A name with no entry is a clean movie
/// graded A; `headers` replaces a file's probe.
private func engine(_ log: RequestLog, headers: [String: IssuesProbe.Header] = [:],
                    sounds: [String: J.Sound] = [:]) -> IssuesCheckJob.Checker {
    { request, _, progress in
        log.add(request)
        progress(nil)
        let name = (request.path as NSString).lastPathComponent
        let header = headers[name] ?? .facts(J.facts())
        var sound: J.Sound?
        if case .facts(let facts) = header, request.listens,
           SoundIssueAdapter.decodes(isAudioOnly: facts.video == nil, asked: request.asked) {
            sound = sounds[name] ?? .success(F.report(.a))
        }
        return IssuesProbe.answer(header: header, sound: sound, request: request, now: F.when)
    }
}

private let silent = IssuesProbe.Header.toolFailed(reason: IssuesProbe.driveSilentReason())

@MainActor
private struct Session {
    let scene: CutoverScene
    let model: VideoScanModel
    let views = IssueRunStore()

    init(_ scene: CutoverScene, _ model: VideoScanModel) async {
        self.scene = scene
        self.model = model
        views.adopt(keeper: model.issueStore, changes: model.issueStore.changes)
        views.follow(rows: model.issueStore.rowChanges, stored: { [model] in model.issueStore.storedDigests },
                     sortKeys: IssueSortKeyBoard())
        #expect(await model.issueStore.load() == nil)
    }

    var store: IssueStore { model.issueStore }

    /// A pass over the session's records with the canned engine. Every file
    /// is "on disk" at its catalogued size unless `missing` names it.
    func job(_ log: RequestLog = RequestLog(), headers: [String: IssuesProbe.Header] = [:], sounds: [String: J.Sound] = [:],
             missing: Set<String> = []) -> IssuesBackgroundJob {
        let job = IssuesBackgroundJob(store: model.issueStore, records: { [model] in model.records })
        job.checker = engine(log, headers: headers, sounds: sounds)
        let sizes = Dictionary(model.records.map { ($0.fullPath, $0.sizeBytes) }, uniquingKeysWith: { a, _ in a })
        job.stat = { path in
            guard !missing.contains((path as NSString).lastPathComponent), let size = sizes[path] else { return nil }
            return AVSyncJob.FileStamp(size: size, modified: F.when)
        }
        job.vouch = { _ in true }
        job.volumeOnline = { _ in true }
        job.toolsRefusal = { nil }
        job.tickMilliseconds = 20
        job.note = { [model] line in model.log("Issues (background): " + line) }
        return job
    }

    @discardableResult
    func run(_ job: IssuesBackgroundJob) async -> IssuesBackgroundJob {
        job.start()
        await job.task?.value
        return job
    }

    func plan() -> IssuesBackgroundPlan { IssuesBackgroundPlanner.plan(records: model.records, store: model.issueStore) }

    func table(_ digest: String) async throws -> [CatalogRow.IssueRunReading] {
        let repository = try #require(model.catalogCutover.committer?.repository)
        return try await repository.read { try $0.issueRuns(digest: digest) }
    }

    var generation: Int { model.catalogCutover.committer?.knownGeneration ?? -1 }

    func close() async {
        if let committer = model.catalogCutover.committer { await committer.repository.close() }
    }
}

@MainActor
private func launch(_ label: String) async throws -> Session {
    let scene = try CutoverScene.make(label)
    try await scene.launchOnSQLite()
    try #require(scene.model.catalogCutover.isSQLiteAuthority, "the scene launched on catalog.sqlite")
    return await Session(scene, scene.model)
}

/// Quit and launch again: a NEW model on the same catalog.
@MainActor
private func relaunch(_ session: Session) async throws -> Session {
    await session.close()
    let sandbox = session.scene.sandbox
    let fresh = VideoScanModel(logDirectory: sandbox.logs)
    fresh.catalogStore = CatalogStore(directory: sandbox.catalogDir)
    fresh.mediaLedger = MediaLedger(directory: sandbox.root.appendingPathComponent("ledger", isDirectory: true))
    fresh.records = fresh.loadCatalogAtLaunch()
    try #require(fresh.catalogCutover.isSQLiteAuthority, "the relaunch opened catalog.sqlite")
    return await Session(session.scene, fresh)
}

@MainActor
private func digest(_ session: Session, _ shape: PoisonedCatalogFixture.Shape) throws -> String {
    try #require(CatalogCommit.digest(of: try session.scene.record(shape)))
}

@MainActor
private func name(_ session: Session, _ shape: PoisonedCatalogFixture.Shape) throws -> String {
    try session.scene.record(shape).filename
}

private func words(_ state: MediaFileOperationState) -> String {
    switch state {
    case .finished(let summary): summary
    case .failed(let message): message
    default: "\(state)"
    }
}

// MARK: - LOGIC + TRUTH + ISOLATION

@Suite("Issues in the background — the pass", .serialized)
@MainActor
struct IssuesBackgroundJobTests {

    @Test("LOGIC + TRUTH: every due content is read — headers first, then the sound — a byte copy once; the cell equals the Inspector's list; a second pass and a relaunch read nothing")
    func aPassThenNothingIsDue() async throws {
        let session = try await launch("issues_bg_pass"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let healthy = try digest(session, .healthy), shared = try digest(session, .curatedConflictA)
        #expect(try digest(session, .curatedConflictB) == shared, "the fixture's two rows are byte copies")
        #expect(plan.items.count >= 2 && plan.current == 0)
        #expect(plan.items.first { $0.digest == shared }?.copies.count == 2, "ONE content, two rows")
        #expect(plan.items.allSatisfy { $0.due.header && $0.due.sound && $0.due.detectors == ["structure", "sound"] })

        let log = RequestLog()
        let clippedName = try name(session, .healthy)
        let job = await session.run(session.job(log, sounds: [clippedName: .success(F.report(.b, [F.hiss]))]))
        guard case .finished(let summary) = job.state else { Issue.record("expected finished: \(job.state)"); return }
        #expect(job.totals.planned == plan.items.count && job.totals.done == plan.items.count && job.fraction == 1)
        #expect(job.totals.checked == plan.items.count && job.totals.withIssues == 1 && job.totals.failed == 0)
        #expect(summary.hasPrefix("\(plan.items.count) checked: 1 with issues, \(plan.items.count - 1) with none found, 0 not applicable; 0 failed; 0 skipped unreachable"), "\(summary)")

        // ONE engine call a content a round, every one in the background, headers before any sound.
        let requests = log.all
        #expect(requests.count == plan.items.count * 2 && job.headerReads == plan.items.count && job.soundReads == plan.items.count)
        #expect(requests.allSatisfy { $0.asked == .inBackground })
        #expect(requests.prefix(plan.items.count).allSatisfy { !$0.listens } && requests.suffix(plan.items.count).allSatisfy(\.listens))
        let copies = Set([try name(session, .curatedConflictA), try name(session, .curatedConflictB)])
        #expect(log.names(listens: false).filter(copies.contains).count == 1, "a second copy with the same digest is not analysed again")
        #expect(log.names(listens: true).filter(copies.contains).count == 1)

        // TRUTH: the Catalog cell is the Inspector's list for the same digest — for the copy too.
        let list = session.views.list(for: healthy)
        #expect(list.issues.map(\.issue.sentence) == [F.hiss] && list.summary(of: "sound") == "B")
        let cell = CatalogIssuesCellModel(list: list, isKnown: session.views.isKnown, hasDigest: true)
        #expect(cell.dot == .yellow && cell.text == "1" && cell.help.hasPrefix(IssuesSectionModel(list: list).headline))
        #expect(session.views.cell(for: shared).dot == .grey)
        #expect(session.views.sortKeys.key(for: healthy) < session.views.sortKeys.key(for: shared))
        #expect(try await session.table(shared).map(\.detector) == ["sound", "structure"])

        // A second pass: nothing is due, nothing is read, nothing is written.
        let generation = session.generation
        let again = RequestLog()
        let second = await session.run(session.job(again))
        #expect(again.all.isEmpty && second.totals.planned == 0 && second.totals.alreadyCurrent == plan.items.count)
        #expect(session.generation == generation && second.batchesWritten == 0)
        #expect(words(second.state).hasPrefix("0 checked"))

        // After a relaunch the column shows the same without re-analysis.
        let fresh = try await relaunch(session)
        #expect(CatalogIssuesCellModel(list: fresh.views.list(for: healthy), isKnown: fresh.views.isKnown, hasDigest: true) == cell)
        #expect(fresh.views.sortKeys.key(for: healthy) == session.views.sortKeys.key(for: healthy))
        #expect(fresh.plan().items.isEmpty, "nothing is due after the relaunch")
        let none = RequestLog()
        await fresh.run(fresh.job(none))
        #expect(none.all.isEmpty)
        let text = session.scene.sandbox.catalogLogText()
        #expect(text.contains("Issues (background): START \u{2014} \(plan.items.count) content(s) without a current answer"), "\(text.suffix(900))")
        #expect(text.contains("Issues (background): OUTCOME \u{2014} \(plan.items.count) checked: 1 with issues"))
        await fresh.close()
    }

    @Test("LOGIC: runs are stored in batches — one catalog generation a batch, never one a run")
    func batches() async throws {
        let session = try await launch("issues_bg_batches"); defer { session.scene.cleanup() }
        let contents = session.plan().items.count
        let before = session.generation
        let job = session.job()
        job.batch = IssueBackfillRules.BatchRule(files: 2, seconds: 3_600)
        await session.run(job)
        let files = contents * 2                                  // a header answer and a sound answer each
        #expect(job.batchesWritten == (files + 1) / 2, "\(job.batchesWritten) batches for \(files) file answers")
        #expect(session.generation - before == job.batchesWritten, "one generation a batch")
        #expect(job.batchesWritten < contents * 3, "fewer generations than runs")
        // The default rule: a small pass is ONE write at the end.
        let fresh = try await launch("issues_bg_batches_default"); defer { fresh.scene.cleanup() }
        let one = await fresh.run(fresh.job())
        #expect(one.batchesWritten == 1 && one.totals.checked == contents)
        await session.close(); await fresh.close()
    }

    @Test("Rick 2026-11-30: an audio-only file gets the structure check only — its sound is never decoded in the background")
    func audioOnlyIsNotDecoded() async throws {
        let session = try await launch("issues_bg_audio_only"); defer { session.scene.cleanup() }
        let d = try digest(session, .healthy), file = try name(session, .healthy)
        let log = RequestLog()
        let job = await session.run(session.job(log, headers: [file: .facts(J.facts(J.audioOnlyJSON))]))
        #expect(log.names(listens: false).filter { $0 == file }.count == 1)
        #expect(!log.names(listens: true).contains(file), "no second read: the header round settled its sound")
        let runs = session.store.runs(for: d)
        #expect(runs.first { $0.detector == "sound" }?.outcome == .notApplicable(reason: "audio-only: structure check only"))
        #expect(runs.first { $0.detector == "structure" }?.outcome == .looked)
        #expect(!session.store.needs("sound", currentVersion: SoundGradeReport.currentAnalyzerVersion, for: d))
        #expect(job.totals.checked == job.totals.planned)
        await session.close()
    }

    @Test("a grade Rick asked for by hand is never replaced by the background's 'structure check only' — only a detector that is DUE has its run stored")
    func aByHandGradeIsNotReplaced() async throws {
        let session = try await launch("issues_bg_by_hand"); defer { session.scene.cleanup() }
        let d = try digest(session, .healthy), file = try name(session, .healthy)
        // By hand: the audio-only file was graded B (the verb's engine, asked by hand).
        let byHand = IssuesProbe.answer(header: .facts(J.facts(J.audioOnlyJSON)), sound: .success(F.report(.b, [F.hiss])),
                                        request: J.request(file), now: F.when)
        let graded = try #require(byHand.runs.first { $0.detector == "sound" })
        #expect(graded.outcome == .looked && graded.summary == "B")
        #expect(session.store.record(graded, for: d) == .recorded(attempts: 1))
        // Only the structure detector is due for it now.
        #expect(session.plan().items.first { $0.digest == d }?.due.detectors == ["structure"])
        let log = RequestLog()
        await session.run(session.job(log, headers: [file: .facts(J.facts(J.audioOnlyJSON))]))
        #expect(log.all.filter { ($0.path as NSString).lastPathComponent == file }.count == 1)
        let runs = session.store.runs(for: d)
        #expect(runs.first { $0.detector == "sound" } == graded, "the by-hand grade stays: \(runs.map(\.outcome))")
        #expect(runs.first { $0.detector == "structure" }?.outcome == .looked)
        #expect(session.views.list(for: d).summary(of: "sound") == "B")
        await session.close()
    }

    @Test("a by-hand grade stored WHILE the pass runs is not replaced either: what is due is asked again when the batch is written")
    func aByHandGradeStoredMidPassStays() async throws {
        let session = try await launch("issues_bg_by_hand_mid"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let every = Dictionary(session.model.records.map { ($0.filename, IssuesProbe.Header.facts(J.facts(J.audioOnlyJSON))) },
                               uniquingKeysWith: { a, _ in a })
        let latch = try await J.latch()
        let job = session.job()
        let canned = engine(RequestLog(), headers: every)
        let gate = J.held(latch)
        let first = RequestCounter()
        job.checker = { request, control, progress in
            if first.bump() == 1 { _ = try await gate(request, control, progress) }
            return try await canned(request, control, progress)
        }
        job.start()
        try await waitUntil { job.headerReads == 1 }
        // While the pass is inside its first read, Rick grades every file by hand.
        let graded = try #require(IssuesProbe.answer(header: .facts(J.facts(J.audioOnlyJSON)), sound: .success(F.report(.b, [F.hiss])),
                                                     request: J.request(), now: F.when).runs.first { $0.detector == "sound" })
        for item in plan.items { #expect(session.store.record(graded, for: item.digest) == .recorded(attempts: 1)) }
        await latch.signal()
        await job.task?.value
        for item in plan.items {
            let runs = session.store.runs(for: item.digest)
            #expect(runs.first { $0.detector == "sound" } == graded, "\(runs.map(\.outcome))")
            #expect(runs.first { $0.detector == "structure" }?.outcome == .looked)
        }
        await session.close()
    }

    @Test("the consent guard: the first three header probes on a volume all time out — the volume is left, said once, and NOTHING is stored")
    func silentVolumeStoresNothing() async throws {
        let session = try await launch("issues_bg_silent"); defer { session.scene.cleanup() }
        let plan = session.plan()
        try #require(plan.items.count >= 3, "the fixture has at least three live contents")
        let every = Dictionary(session.model.records.map { ($0.filename, silent) }, uniquingKeysWith: { a, _ in a })
        let before = session.generation
        let log = RequestLog()
        let job = await session.run(session.job(log, headers: every))
        #expect(log.all.count == 3 && log.all.allSatisfy { !$0.listens }, "three probes, then the volume is left: \(log.all.count)")
        #expect(session.store.contentCount == 0 && session.generation == before && job.batchesWritten == 0, "nothing recorded")
        #expect(job.totals.volumeSilent == plan.items.count && job.totals.failed == 0 && job.totals.checked == 0)
        #expect(job.totals.done == plan.items.count)
        for item in plan.items { #expect(session.store.needs("structure", currentVersion: StructureDetector.version, for: item.digest)) }
        let said = "the volume did not answer (macOS may be waiting for permission to read it)"
        #expect(job.problems.filter { $0.words.contains(said) }.count == 1)
        #expect(job.lanes.first?.phase == .silent)
        #expect(words(job.state).contains("\(plan.items.count) not read: \(said)"))
        let text = session.scene.sandbox.catalogLogText()
        #expect(text.components(separatedBy: "Issues (background): drive Fixture: \(said)").count - 1 == 1, "said once")
        await session.close()
    }

    @Test("the consent guard: two silences, then an answer — the volume is alive; the two are stored as failed attempts and the pass goes on")
    func twoSilencesThenAnAnswer() async throws {
        let session = try await launch("issues_bg_alive"); defer { session.scene.cleanup() }
        let plan = session.plan()
        try #require(plan.items.count >= 3)
        // Header order is path order: the first two files by path stay silent.
        let ordered = plan.items.compactMap { $0.copies.first }.sorted { $0.path < $1.path }
        let quiet = Dictionary(ordered.prefix(2).map { ($0.filename, silent) }, uniquingKeysWith: { a, _ in a })
        let job = await session.run(session.job(headers: quiet))
        #expect(job.totals.volumeSilent == 0 && job.lanes.first?.phase == .finished)
        // Codex #417-7: a released file goes through the copy fallback — a content with a byte copy is read
        // there (and checked); only a content with no other copy is stored as a failed attempt.
        let single = ordered.prefix(2).filter { file in plan.items.first { $0.digest == file.digest }?.copies.count == 1 }
        #expect(job.totals.failed == single.count && job.totals.checked == plan.items.count - single.count, "\(words(job.state))")
        for file in ordered.prefix(2) {
            let d = try #require(file.digest)
            if single.contains(file) {
                #expect(session.store.stored(for: d, detector: "structure") == .init(version: StructureDetector.version, outcome: "failed", attempts: 1))
                #expect(session.views.cell(for: d).dot == nil, "a failed check is never 'none found'")
            } else {
                #expect(session.store.stored(for: d, detector: "structure")?.outcome == "looked", "read at its byte copy")
            }
        }
        try #require(!single.isEmpty, "the guard's failed-attempt path is still exercised")
        await session.close()
    }

    @Test("unreachable is not an attempt: a volume that is not mounted, and a file missing at its path, are counted and store nothing")
    func unreachableIsNotAnAttempt() async throws {
        let session = try await launch("issues_bg_unreachable"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let before = session.generation
        // 1. The drive is not connected: nothing is read at all.
        let offline = session.job()
        offline.volumeOnline = { _ in false }
        let log = RequestLog()
        offline.checker = engine(log)
        await session.run(offline)
        #expect(log.all.isEmpty && session.generation == before && session.store.contentCount == 0)
        #expect(offline.totals.driveNotConnected == plan.items.count && offline.totals.skippedUnreachable == plan.items.count)
        #expect(offline.totals.failed == 0 && offline.totals.done == plan.items.count)
        #expect(words(offline.state).contains("\(plan.items.count) skipped unreachable"))

        // 2. The drive is there; one file is not at its path.
        let gone = try name(session, .healthy), d = try digest(session, .healthy)
        let job = await session.run(session.job(missing: [gone]))
        #expect(job.totals.missing == 1 && job.totals.checked == plan.items.count - 1 && job.totals.failed == 0)
        #expect(session.store.runs(for: d).isEmpty, "no run, no attempt")
        #expect(session.store.needs("structure", currentVersion: StructureDetector.version, for: d), "still due on the next pass")
        #expect(job.problems.contains { $0.name == gone && $0.words.contains("is not reachable") })
        await session.close()
    }

    @Test("a content is read at ANY copy that can be read: when the first copy is missing (or changed) the pass reads the byte copy — once")
    func anotherCopyIsReadWhenTheFirstCannotBe() async throws {
        let session = try await launch("issues_bg_other_copy"); defer { session.scene.cleanup() }
        let shared = try digest(session, .curatedConflictA)
        let copies = try #require(session.plan().items.first { $0.digest == shared }?.copies.map(\.filename))
        #expect(copies.count == 2)
        let log = RequestLog()
        let job = await session.run(session.job(log, missing: [copies[0]]))
        #expect(!log.all.contains { ($0.path as NSString).lastPathComponent == copies[0] }, "the missing copy is never opened")
        #expect(log.names(listens: false).filter { $0 == copies[1] }.count == 1 && log.names(listens: true).filter { $0 == copies[1] }.count == 1)
        #expect(job.totals.missing == 0 && job.totals.checked == job.totals.planned, "\(words(job.state))")
        #expect(session.store.runs(for: shared).count == 2 && session.views.cell(for: shared).dot == .grey)
        // Every copy unreadable: counted once, nothing stored, still due.
        let fresh = try await launch("issues_bg_no_copy"); defer { fresh.scene.cleanup() }
        let none = await fresh.run(fresh.job(missing: Set(copies)))
        #expect(none.totals.missing == 1 && fresh.store.runs(for: shared).isEmpty)
        #expect(none.totals.done == none.totals.planned)
        await session.close(); await fresh.close()
    }

    @Test("ISOLATION: a file that disappears mid-pass keeps no run; a drive that goes away stops its lane and nothing is an attempt")
    func disappearsMidPass() async throws {
        let session = try await launch("issues_bg_vanish"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let victim = try name(session, .healthy), d = try digest(session, .healthy)
        // The stat before the read answers; the one after it does not (the file went away during the read).
        let job = session.job()
        let sizes = Dictionary(session.model.records.map { ($0.fullPath, $0.sizeBytes) }, uniquingKeysWith: { a, _ in a })
        let asked = RequestCounter()
        job.stat = { path in
            guard let size = sizes[path] else { return nil }
            // Two stats before the read (the gate, the stamp), then the one after it.
            if (path as NSString).lastPathComponent == victim, asked.bump() > 2 { return nil }
            return AVSyncJob.FileStamp(size: size, modified: F.when)
        }
        await session.run(job)
        #expect(job.totals.changed == 1 && job.totals.failed == 0 && job.totals.checked == plan.items.count - 1)
        #expect(session.store.runs(for: d).isEmpty, "a file that changed while it was read keeps no run")

        // The drive goes away after the first file: its lane stops; the rest wait for a pass with it connected.
        let fresh = try await launch("issues_bg_drive_left"); defer { fresh.scene.cleanup() }
        let leaving = fresh.job()
        let reads = RequestCounter()
        leaving.stat = { path in
            guard let size = sizes[path], reads.bump() <= 3 else { return nil }      // the first file's three stats only
            return AVSyncJob.FileStamp(size: size, modified: F.when)
        }
        leaving.volumeOnline = { _ in reads.count <= 3 }
        let before = fresh.generation
        await fresh.run(leaving)
        #expect(leaving.lanes.first?.phase == .disconnected)
        #expect(leaving.totals.driveNotConnected == plan.items.count - 1 && leaving.totals.failed == 0)
        #expect(fresh.store.contentCount == 1 && fresh.generation == before + 1, "only the file read before the drive left is stored")
        await session.close(); await fresh.close()
    }

    @Test("Codex #409 F1: a file that is gone between the gate and the read is never a failed attempt (the stat after the gate and the stat after the read both answer nothing)")
    func goneBetweenTheGateAndTheRead() async throws {
        let session = try await launch("issues_bg_gone_after_gate"); defer { session.scene.cleanup() }
        let victim = try name(session, .healthy), d = try digest(session, .healthy)
        let job = session.job(headers: [victim: .toolFailed(reason: "the file could not be read: the drive may be unavailable")])
        let sizes = Dictionary(session.model.records.map { ($0.fullPath, $0.sizeBytes) }, uniquingKeysWith: { a, _ in a })
        let asked = RequestCounter()
        job.stat = { path in
            guard let size = sizes[path] else { return nil }
            // original → nil → nil: there for the gate, gone for the baseline and after the read.
            if (path as NSString).lastPathComponent == victim, asked.bump() > 1 { return nil }
            return AVSyncJob.FileStamp(size: size, modified: F.when)
        }
        await session.run(job)
        #expect(session.store.runs(for: d).isEmpty, "a missing file keeps no run and burns no attempt: \(session.store.runs(for: d).map(\.outcome))")
        #expect(job.totals.failed == 0 && job.totals.missing + job.totals.changed == 1, "\(words(job.state))")
        #expect(session.store.needs("structure", currentVersion: StructureDetector.version, for: d))
        await session.close()
    }

    @Test("Codex #409 F1: a file REPLACED during the read (same size, same modification time) keeps no run — the stamp its digest was taken under must still vouch for it after the read")
    func replacedDuringTheRead() async throws {
        let session = try await launch("issues_bg_replaced"); defer { session.scene.cleanup() }
        let victim = try name(session, .healthy), d = try digest(session, .healthy)
        let job = session.job()
        // Size and modification time never change; the identity the digest was taken under does, during the read.
        let vouched = RequestCounter()
        job.vouch = { side in side.filename != victim || vouched.bump() <= 1 }
        await session.run(job)
        #expect(vouched.count >= 2, "the vouch is asked again after the read")
        #expect(session.store.runs(for: d).isEmpty, "bytes that were not the digest's keep no run: \(session.store.runs(for: d).map(\.detector))")
        #expect(job.totals.changed == 1 && job.totals.failed == 0)
        #expect(job.totals.checked == job.totals.planned - 1)
        await session.close()
    }

    @Test("Codex #409 F4: ONE attempt a detector a content a pass — two answers of one content in the same batch do not take a failure from two attempts to four")
    func oneAttemptAPass() async throws {
        let session = try await launch("issues_bg_one_attempt"); defer { session.scene.cleanup() }
        let rec = try session.scene.record(.healthy), d = try digest(session, .healthy)
        // A report card whose checks did not run: the Verify detector's answer for it is FAILED.
        let idle = MediaCheck(kind: .freeze, verdict: .notRun(reason: "not asked"), sentence: "Not run.", evidence: [], fix: "")
        rec.mediaReportCard = MediaReportCard(tier: .full, checkedAt: F.when, fileSizeBytes: rec.sizeBytes, headline: "h", checks: [idle])
        let failed = CheckMediaIssueAdapter.run(try #require(rec.mediaReportCard), fileSizeBytes: rec.sizeBytes)
        #expect(failed.outcome == .failed(reason: "the report card's checks did not run"))
        #expect(session.store.record(failed, for: d) == .recorded(attempts: 1))
        #expect(session.store.record(failed, for: d) == .recorded(attempts: 2))
        // Both rounds answer for this content (the card rides with each) and land in ONE batch.
        let job = await session.run(session.job())
        #expect(job.batchesWritten == 1)
        #expect(session.store.stored(for: d, detector: "checkMedia")?.attempts == IssueRunNeed.attemptLimit,
                "one pass is one attempt: \(String(describing: session.store.stored(for: d, detector: "checkMedia")))")
        #expect(session.store.runs(for: d).count == 3)
        await session.close()
    }

    @Test("Codex #409 F5: Stop ends a pass that is waiting for a volume another job holds — it does not wait for that job")
    func stopWhileWaitingForAVolume() async throws {
        let session = try await launch("issues_bg_stop_gate"); defer { session.scene.cleanup() }
        let busy = AsyncSemaphore(limit: 1)
        try await busy.wait()                                   // another job holds the drive
        let log = RequestLog()
        let job = session.job(log)
        job.gatesFor = { path in
            [MediaVolumeGate(root: MediaVolumeGatePolicy.volumeRoot(forPath: path), label: "Fixture", semaphore: busy)]
        }
        job.start()
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.all.isEmpty && job.state == .running, "waiting for the gate")
        job.cancel()
        try await waitUntil { !job.state.isActive }
        #expect(job.state == .cancelled, "ended while the other job still held the drive: \(job.state)")
        #expect(log.all.isEmpty && session.store.contentCount == 0)
        await busy.signal()
        await job.task?.value
        await session.close()
    }

    @Test("Codex #410 F3: nothing is written while the stored runs are being read again — what is due is asked of a projection that is current")
    func nothingIsWrittenDuringAReload() async throws {
        let session = try await launch("issues_bg_reload"); defer { session.scene.cleanup() }
        // The store's own flag: up the moment a reload starts, down when it has landed.
        session.store.reload()
        #expect(session.store.isLoading, "a reload in flight is said at once")
        #expect(await session.store.load() == nil)
        #expect(!session.store.isLoading)
        // The pass holds its batch (and its lanes) while a reload is in flight.
        let before = session.generation
        let reloading = RequestCounter()                       // 0 = in flight
        let job = session.job()
        job.storeIsReloading = { reloading.count < 1 }
        job.batch = IssueBackfillRules.BatchRule(files: 1, seconds: 3_600)
        job.start()
        try await waitUntil { job.subtitle.hasPrefix("Waiting for the catalog") }
        #expect(job.subtitle.contains("the stored results are being read again"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(session.generation == before && session.store.contentCount == 0 && job.batchesWritten == 0)
        reloading.bump()
        await job.task?.value
        #expect(job.totals.checked == job.totals.planned && job.totals.notStored == 0)
        // The production wiring: a pass asks its own store.
        let source = try SourceTree.appCode(named: "Issues/IssuesBackgroundJob.swift")
        #expect(source.contains("storeIsReloading = { [weak store] in store?.isLoading ?? false }"))
        #expect(source.contains("return store.isLoaded && !storeIsReloading() ? nil"))
        await session.close()
    }

    @Test("a failed file is retried on later passes up to the attempt limit, then left with its failed row")
    func failedIsRetriedThenLeft() async throws {
        let session = try await launch("issues_bg_retries"); defer { session.scene.cleanup() }
        let file = try name(session, .healthy), d = try digest(session, .healthy)
        let broken = [file: IssuesProbe.Header.toolFailed(reason: "ffprobe exited 1 and gave no reason")]
        for attempt in 1...IssueRunNeed.attemptLimit {
            let log = RequestLog()
            let job = await session.run(session.job(log, headers: broken))
            #expect(log.all.map { ($0.path as NSString).lastPathComponent }.filter { $0 == file }.count == 1,
                    "one try a pass (the header round settles the sound too)")
            #expect(session.store.stored(for: d, detector: "structure")?.attempts == attempt)
            #expect(session.store.stored(for: d, detector: "sound")?.attempts == attempt)
            #expect(job.totals.failed == 1)
            #expect(job.problems.contains { $0.name == file && $0.words.contains("ffprobe exited 1") })
        }
        let log = RequestLog()
        let last = await session.run(session.job(log, headers: broken))
        #expect(log.all.isEmpty && last.totals.planned == 0, "given up at this version: not read again")
        #expect(session.store.stored(for: d, detector: "structure") == .init(version: StructureDetector.version, outcome: "failed",
                                                                            attempts: IssueRunNeed.attemptLimit))
        #expect(session.views.cell(for: d).text == "\u{2014}")
        await session.close()
    }

    @Test("ISOLATION: an unknown store, a session that cannot store, and a missing tool each REFUSE the pass — nothing is read")
    func refusals() async throws {
        let log = RequestLog()
        // The table has not been read.
        let unread = IssueStore()
        unread.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issues-bg"), writeRefusal: { nil },
                                             commit: { _, _ in nil }))
        let first = IssuesBackgroundJob(store: unread, records: { [] })
        first.checker = engine(log); first.toolsRefusal = { nil }
        first.start(); await first.task?.value
        #expect(first.wasRefused && words(first.state).contains("have not been read"))
        // No catalog behind the store.
        let second = IssuesBackgroundJob(store: IssueStore(), records: { [] })
        second.checker = engine(log); second.toolsRefusal = { nil }
        second.start(); await second.task?.value
        #expect(second.wasRefused && words(second.state).contains("the catalog is not open for writing in this session"))
        // The tools are missing: a refusal, never a failed attempt on every file.
        let session = try await launch("issues_bg_refusals"); defer { session.scene.cleanup() }
        let third = session.job(log)
        third.toolsRefusal = { "ffprobe was not found \u{2014} install it with Homebrew (brew install ffmpeg)" }
        await session.run(third)
        #expect(third.wasRefused && words(third.state).contains("ffprobe was not found"))
        #expect(log.all.isEmpty && session.store.contentCount == 0)
        #expect(words(third.state).hasSuffix("Nothing was read or stored."))
        await session.close()
    }

    @Test("ISOLATION: a poisoned stored report is checked again and repaired by the pass; its neighbours are not read again")
    func poisonedRowIsRepaired() async throws {
        let session = try await launch("issues_bg_poison"); defer { session.scene.cleanup() }
        await session.run(session.job())
        let d = try digest(session, .healthy), file = try name(session, .healthy)
        try session.scene.execSQL("UPDATE issue_runs SET report = '{\"detector\": 42, not json' WHERE digest = '\(d)' AND detector = 'structure';")
        #expect(await session.store.load() == nil)
        #expect(session.store.unreadable == 1)
        let plan = session.plan()
        #expect(plan.items.map(\.digest) == [d] && plan.items.first?.due.detectors == ["structure"])
        let log = RequestLog()
        let job = await session.run(session.job(log))
        #expect(log.all.map { ($0.path as NSString).lastPathComponent } == [file] && log.all.first?.listens == false)
        #expect(job.totals.checked == 1)
        #expect(await session.store.load() == nil)
        #expect(session.store.unreadable == 0 && session.views.cell(for: d).dot == .grey)
        await session.close()
    }

    @Test("it is ONE Media File Operation: the Analyze row starts it through the Center, a second start is refused, Stop ends it with what was checked stored")
    func oneJobThroughTheCenter() async throws {
        let session = try await launch("issues_bg_center"); defer { session.scene.cleanup() }
        let center = MediaFileOperationsCenter()
        let runner = AnalyzeRunner(model: session.model, orchestrator: nil, center: center)
        #expect(!runner.isRunning(.issues))
        // Stop: a pass held inside its first read.
        let latch = try await J.latch()
        let held = session.job()
        held.checker = J.held(latch)
        #expect(center.add(held))
        held.start()
        try await waitUntil { held.headerReads == 1 }
        #expect(runner.isRunning(.issues) && runner.activeIntegrityJob(for: .issues) === held)
        #expect(CatalogFreshnessSnapshot.jobRunning(in: center).contains(.issues))
        let refused = center.startIssuesBackground(model: session.model)
        #expect(refused.wasRefused && words(refused.state).contains("already running"))
        #expect(!runner.runNow(.issues, source: "test"), "the row's Run now is refused while a pass runs")
        runner.pause(.issues)
        #expect(held.isPaused)
        runner.resume(.issues)
        runner.stop(.issues)
        await latch.signal()
        await held.task?.value
        #expect(held.state == .cancelled && held.subtitle.hasPrefix("Stopped"))
        // Stopped inside its first read: nothing was answered, so nothing is stored and every content is "not reached".
        #expect(session.store.contentCount == 0 && held.batchesWritten == 0)
        #expect(held.totals.stopped == held.totals.planned && held.totals.checked == 0 && held.totals.failed == 0)
        #expect(held.subtitle.contains("\(held.totals.planned) not reached"))
        #expect(held.kind == .checkIssues && held.kind.writesCatalog)
        #expect(AnalyzeCycler.issues.isPausable && !AnalyzeCycler.issues.autoRunsToday && AnalyzeCycler.jobBacked.contains(.issues))
        await session.close()
    }
}

// MARK: - Stop and Pause

@Suite("Issues in the background — Stop and Pause", .serialized)
@MainActor
struct IssuesBackgroundStopPauseTests {

    @Test("Stop in the middle of the sound round with a batch waiting: what is complete is stored (one batch), then the pass stops — no sound run of the read that was cut")
    func stopMidSoundRoundStoresWhatIsComplete() async throws {
        let session = try await launch("issues_bg_stop_sound"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let latch = try await J.latch()
        let log = RequestLog()
        let canned = engine(log)
        let gate = J.held(latch)
        let job = session.job()
        // Every header answers; the FIRST sound read waits until the test lets it go.
        job.checker = { request, control, progress in
            if request.listens { _ = try await gate(request, control, progress) }
            return try await canned(request, control, progress)
        }
        let before = session.generation
        job.start()
        try await waitUntil { job.soundReads == 1 }
        #expect(job.headerReads == plan.items.count && job.batchesWritten == 0, "the header answers are still waiting for their batch")
        #expect(session.store.contentCount == 0 && session.generation == before)
        job.cancel()
        await job.task?.value
        await latch.signal()
        #expect(job.state == .cancelled)
        #expect(job.batchesWritten == 1 && session.generation == before + 1, "the deliberate rule: flush what is complete, then stop")
        for item in plan.items {
            #expect(session.store.runs(for: item.digest).map(\.detector) == ["structure"], "the header answer is kept; no sound run")
            #expect(session.store.needs("sound", currentVersion: SoundGradeReport.currentAnalyzerVersion, for: item.digest), "still due")
        }
        #expect(job.totals.checked == plan.items.count && job.totals.notStored == 0, "\(job.subtitle)")
        #expect(session.scene.sandbox.catalogLogText().contains("Issues (background): OUTCOME stopped at "))
        await session.close()
    }

    @Test("Pause takes effect between files: the read in flight finishes, no further file is opened and nothing more is asked of the drive until Resume — then the pass finishes")
    func pauseBetweenFiles() async throws {
        let session = try await launch("issues_bg_pause"); defer { session.scene.cleanup() }
        let plan = session.plan()
        try #require(plan.items.count >= 2)
        let latch = try await J.latch()
        let log = RequestLog()
        let canned = engine(log)
        let gate = J.held(latch)
        let first = RequestCounter()
        let job = session.job()
        job.checker = { request, control, progress in
            if first.bump() == 1 { _ = try await gate(request, control, progress) }
            return try await canned(request, control, progress)
        }
        job.start()
        try await waitUntil { job.headerReads == 1 }
        #expect(job.canPause)
        job.pause()
        #expect(job.isPaused && job.subtitle.hasPrefix("Pausing after the current file"))
        await latch.signal()                                   // the read in flight finishes
        try await Task.sleep(for: .milliseconds(600))
        #expect(job.headerReads == 1 && log.all.count == 1, "paused: no second file was opened (\(log.all.count))")
        #expect(job.state == .running && job.isPaused && session.store.contentCount == 0, "nothing is written while paused before a batch is due")
        job.pause()                                            // idempotent
        job.resume()
        #expect(!job.isPaused)
        await job.task?.value
        guard case .finished = job.state else { Issue.record("expected finished: \(job.state)"); return }
        #expect(job.totals.checked == plan.items.count && log.all.count == plan.items.count * 2)
        await session.close()
    }
}

private final class RequestCounter: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var n = 0
    @discardableResult func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
    for _ in 0..<500 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("the condition never became true")
}

// MARK: - WRITER

@Suite("Issues in the background — the catalog-writer cases", .serialized)
@MainActor
struct IssuesBackgroundWriterTests {

    @Test("WRITER: a pass inside the 2 s debounce window of a record edit — the runs and the edit both land, both survive the relaunch")
    func insideTheDebounceWindow() async throws {
        let session = try await launch("issues_bg_debounce"); defer { session.scene.cleanup() }
        let healthy = try session.scene.record(.healthy), d = try digest(session, .healthy)
        healthy.userNotes = "typed while the pass was running"
        session.model.saveCatalogDebounced()
        let committer = try #require(session.model.catalogCutover.committer)
        #expect(committer.isBusy, "the edit is waiting on the debounce timer")
        let job = await session.run(session.job())
        #expect(job.totals.checked == job.totals.planned && job.totals.notStored == 0)
        #expect(committer.blockedReason == nil)
        #expect(session.model.saveCatalogNow(), "the edit inside the window still commits")
        let kept = session.store.runs(for: d)
        let fresh = try await relaunch(session)
        #expect(fresh.store.runs(for: d) == kept && kept.count == 2)
        #expect(fresh.model.records.first { $0.id == healthy.id }?.userNotes == "typed while the pass was running")
        await fresh.close()
    }

    @Test("WRITER: during a job's write hold the pass WAITS (nothing written, said on the row); after release its batch lands and survives the relaunch")
    func duringAWriteHold() async throws {
        let session = try await launch("issues_bg_hold"); defer { session.scene.cleanup() }
        let d = try digest(session, .healthy)
        let before = session.generation
        // The hold lands after the pass started (a start under a hold is a refusal, tested below).
        let latch = try await J.latch()
        let job = session.job()
        let log = RequestLog()
        let canned = engine(log)
        let gate = J.held(latch)
        let first = RequestCounter()
        job.checker = { request, control, progress in
            if first.bump() == 1 { _ = try await gate(request, control, progress) }
            return try await canned(request, control, progress)
        }
        job.batch = IssueBackfillRules.BatchRule(files: 1, seconds: 3_600)
        job.start()
        try await waitUntil { job.headerReads == 1 }
        #expect(await session.model.catalogStore.holdWrites(reason: "a test job", owner: CatalogWriteHoldOwner()) == .taken)
        await latch.signal()
        try await waitUntil { job.subtitle.hasPrefix("Waiting for the catalog") }
        #expect(job.subtitle.contains("held \u{2014} a test job"))
        #expect(session.generation == before && session.store.contentCount == 0, "nothing written during the hold")
        #expect(job.state == .running)
        session.model.catalogStore.releaseWriteHold()
        await job.task?.value
        guard case .finished = job.state else { Issue.record("expected finished: \(job.state)"); return }
        #expect(job.totals.notStored == 0 && job.totals.checked == job.totals.planned)
        let kept = session.store.runs(for: d)
        #expect(kept.count == 2)
        #expect(!session.scene.sandbox.catalogLogText().contains("Issues: REFUSED record"), "the pass never asks a held store to write")

        // A pass started under a hold is refused with the hold's words.
        #expect(await session.model.catalogStore.holdWrites(reason: "another job", owner: CatalogWriteHoldOwner()) == .taken)
        let refused = await session.run(session.job())
        #expect(refused.wasRefused && words(refused.state).contains("held \u{2014} another job"))
        session.model.catalogStore.releaseWriteHold()
        let fresh = try await relaunch(session)
        #expect(fresh.store.runs(for: d) == kept)
        await fresh.close()
    }

    @Test("WRITER: across a role flip — a pass caught as a viewer stores nothing and says so; back on the master the next pass stores; the relaunch shows it")
    func acrossAViewerMasterFlip() async throws {
        let session = try await launch("issues_bg_flip"); defer { session.scene.cleanup() }
        let d = try digest(session, .healthy)
        let before = session.generation
        let latch = try await J.latch()
        let job = session.job()
        let canned = engine(RequestLog())
        let gate = J.held(latch)
        let first = RequestCounter()
        job.checker = { request, control, progress in
            if first.bump() == 1 { _ = try await gate(request, control, progress) }
            return try await canned(request, control, progress)
        }
        job.storeWaitLimit = 0.3
        job.start()
        try await waitUntil { job.headerReads == 1 }
        session.model.updateReadOnlyFacts { $0.viewerRole = true }
        await latch.signal()
        await job.task?.value
        guard case .failed(let message) = job.state else { Issue.record("expected the pass to stop: \(job.state)"); return }
        #expect(message.contains("the catalog would not take the results") && message.contains("viewer"))
        #expect(job.totals.notStored == 1 && message.contains("1 file(s) were read and NOT STORED"))
        #expect(session.generation == before, "the viewer wrote nothing")
        #expect(try await session.table(d).isEmpty)
        #expect(session.store.runs(for: d).isEmpty && session.views.cell(for: d) == .notChecked, "nothing is shown as stored")
        // A viewer cannot start one either.
        let asViewer = await session.run(session.job())
        #expect(asViewer.wasRefused && words(asViewer.state).contains("viewer"))

        session.model.updateReadOnlyFacts { $0.viewerRole = false }
        let master = await session.run(session.job())
        #expect(master.totals.checked == master.totals.planned && master.totals.notStored == 0)
        let kept = session.store.runs(for: d)
        #expect(kept.count == 2)
        let fresh = try await relaunch(session)
        #expect(fresh.store.runs(for: d) == kept)
        #expect(fresh.views.cell(for: d).dot == .grey)
        await fresh.close()
    }
}

// MARK: - SCALE

@Suite("Issues in the background — scale")
@MainActor
struct IssuesBackgroundScaleTests {

    @Test("SCALE: planning 100,000 records (50,000 contents, two copies each) takes under 3 s and reads no file",
          .timeLimit(.minutes(2)))
    func planningAHundredThousand() {
        let n = 100_000
        let records: [VideoRecord] = (0..<n).map { i in
            let r = VideoRecord()
            r.filename = "clip\(i).mov"
            r.fullPath = "/Volumes/Synthetic\(i % 4)/dir\(i % 311)/clip\(i).mov"
            r.sizeBytes = Int64(1_000 + i % 977)
            let content = i / 2
            r.sizeBytes = Int64(1_000 + content % 977)
            r.contentFixity = ContentFixity(digest: String(format: "%064x", content), byteCount: r.sizeBytes,
                                            stamp: FileIdentityStamp(device: 1, inode: UInt64(i), size: r.sizeBytes, mtimeNs: 0))
            return r
        }
        let store = IssueStore()
        store.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issues-bg-scale"), writeRefusal: { nil },
                                            commit: { _, _ in nil }))
        // A third of the contents already have current answers.
        var rows: [IssueStore.Loaded] = []
        for content in stride(from: 0, to: n / 2, by: 3) {
            for detector in ["sound", "structure"] {
                let run = DetectorRun(detector: detector, version: IssueDetectors.currentVersions[detector] ?? 1, policy: "v",
                                      outcome: .looked, analyzedAt: F.when)
                rows.append(.init(digest: String(format: "%064x", content), decoded: .init(run: run, attempts: 1, readable: true)))
            }
        }
        store.apply(rows, takenAt: store.commitEpoch)
        var plan = IssuesBackgroundPlan()
        let took = ContinuousClock().measure { plan = IssuesBackgroundPlanner.plan(records: records, store: store) }
        print("[issues-background-scale] planning 100k records (50k contents) took \(took)")
        #expect(took < .seconds(3), "planning 100k records took \(took)")
        let current = (n / 2 + 2) / 3
        #expect(plan.current == current && plan.items.count == n / 2 - current && plan.noDigest == 0)
        #expect(plan.items.allSatisfy { $0.copies.count == 2 && $0.due.header && $0.due.sound })
    }
}

// MARK: - SENSOR

@Suite("Issues in the background — sensors")
@MainActor
struct IssuesBackgroundSensorTests {

    @Test("ONE engine (rule 4): the pass reads through the verb's seam with the background flag — no second measuring path anywhere in the app")
    func oneEngine() throws {
        let job = try SourceTree.appCode(named: "Issues/IssuesBackgroundJob.swift")
        #expect(job.contains("var checker: IssuesCheckJob.Checker = IssuesCheckJob.realChecker"))
        #expect(job.contains("asked: .inBackground"))
        #expect(job.contains("IssuesCheckJob.preflight(file, stat: stat, vouch: vouch)"), "the verb's own gates before a read")
        #expect(job.contains("IssuesCheckJob.unchanged(file, since: before.stamp, stat: stat, vouch: vouch)"), "and its check after")
        for token in ["ProcessRunner", "SoundGradeProbe", "StructureDetector.run", "CheckMediaIssueAdapter.run",
                      "CheckMediaProbe", "AudioPCMDecoder", "IssuesProbe.header("] {
            #expect(!job.contains(token), "IssuesBackgroundJob.swift contains \(token): the engine is IssuesProbe.check, through the verb's seam")
        }
        // Across the app: ONE call of the engine, ONE caller of the sound decode for Issues, ONE header probe.
        var checkCalls: [String] = [], gradeCalls: [String] = [], detectorCalls: [String] = []
        for source in SourceTree.appSources {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            if code.contains("IssuesProbe.check(") { checkCalls.append(source.relative) }
            if code.contains("SoundGradeProbe.grade(") { gradeCalls.append(source.relative) }
            if code.contains("StructureDetector.run(") { detectorCalls.append(source.relative) }
        }
        #expect(checkCalls.map { ($0 as NSString).lastPathComponent } == ["IssuesCheckJob.swift"],
                "the one call of the engine is the verb's seam (realChecker): \(checkCalls)")
        #expect(detectorCalls.map { ($0 as NSString).lastPathComponent } == ["IssuesProbe.swift"], "\(detectorCalls)")
        #expect(gradeCalls.map { ($0 as NSString).lastPathComponent }.sorted().contains("IssuesProbe.swift"))
        #expect(!gradeCalls.contains { $0.hasSuffix("IssuesBackgroundJob.swift") })
        let probe = try SourceTree.appCode(named: "MediaOps/Issues/IssuesProbe.swift")
        #expect(probe.contains("SoundIssueAdapter.decodes(isAudioOnly: facts.video == nil, asked: request.asked)"),
                "the audio-only rule is the engine's, asked by the request")
    }

    @Test("the pass writes only issue_runs, through the store's one door: no SQL, no record write, no media write, no model extension")
    func writesOnlyThroughTheStore() throws {
        let job = try SourceTree.appCode(named: "Issues/IssuesBackgroundJob.swift")
        #expect(job.components(separatedBy: "store.record(").count - 1 == 1, "ONE store call a batch")
        for token in ["commitSideTables", "recordIssueRun", "issue_runs\"", "import " + "GRDB", "saveCatalog", "extension VideoScanModel",
                      "removeItem", "moveItem", "trashItem", "createFile", ".write(to:", "FileHandle(forWriting", "copyItem",
                      "setAttributes", "store.set(", ".userNotes", ".mediaReportCard ="] {
            #expect(!job.contains(token), "IssuesBackgroundJob.swift contains \(token)")
        }
        #expect(job.contains("guard IssueBackfillRules.stores(run, due: due) else { return false }"), "what is due is asked when the batch is written")
        #expect(job.contains("guard storeIsClear else { return false }"), "a held store is never asked to write")
        #expect(MediaFileOperationKind.checkIssues.writesCatalog)
    }

    @Test("the registry: Issues is the last row, started by hand like its peers, an MFO job the runner starts, pauses and stops")
    func registryAndWiring() throws {
        #expect(AnalyzeCycler.allCases.last == .issues)
        #expect(AnalyzeCycler.issues.rawValue == "issues" && AnalyzeCycler.issues.title == "Issues")
        #expect(!AnalyzeCycler.issues.autoRunsToday && AnalyzeCycler.issues.defaultSchedule == .manual)
        #expect(AnalyzeCycler.soundPrints.defaultSchedule == .manual && AnalyzeCycler.fullHashes.defaultSchedule == .manual,
                "the peers it follows")
        #expect(AnalyzeCycler.issues.isJobBacked && !AnalyzeCycler.issues.isIntegrity && AnalyzeCycler.issues.isPausable)
        #expect(AnalyzeCycler.integrityJobs == [.filePresence, .fullHashes, .soundPrints, .integrity], "the integrity band is unchanged")
        #expect(AnalyzeCoverageReport.coverageUnknown.contains(.issues))
        #expect(AnalyzeRowStateRule.state(for: .issues, live: .init(), remaining: 0, offlineRemaining: 0, coverageKnown: false,
                                          schedule: .manual) == .manual(detail: "Run now checks every file without a current answer"))
        // The Catalog Status band does not judge Issues: no row, never stale, and Update never runs it.
        #expect(!AnalyzeCycler.issues.isJudgedForFreshness && AnalyzeCycler.allCases.filter { !$0.isJudgedForFreshness } == [.issues])
        let rows = CatalogFreshnessRows.rows(report: AnalyzeCoverageReport(), facts: CatalogFreshnessFacts(), running: [])
        #expect(!rows.contains { $0.kind == "issues" } && rows.count == AnalyzeCycler.allCases.count - 1)
        #expect(!FreshnessPolicy.summarize(rows, now: Date()).staleKinds.contains("issues"))
        // Asked for by name it is a step like any other, before the final check.
        #expect(CatalogStatusUpdateQueue.plan([.issues, .fullHashes]) == [.fullHashes, .issues, .integrity])
        let runner = try SourceTree.appCode(named: "Analyze/AnalyzeRunner.swift")
        #expect(runner.contains("c.startIssuesBackground(model: model)"))
        #expect(runner.contains("case .issues: return job is IssuesBackgroundJob"))
        let job = try SourceTree.appCode(named: "Issues/IssuesBackgroundJob.swift")
        #expect(job.contains("IssuesBackgroundJob(store: model.issueStore"))
        #expect(job.contains("$0.state.isActive && $0 is IssuesBackgroundJob"), "one pass at a time")
    }
}


// MARK: - REVIEW 2026-11-30 (the reviewer's tests: red on 2a6778e97, green since)

@Suite("Issues in the background — review 2026-11-30", .serialized)
@MainActor
struct IssuesBackgroundReviewTests {

    @Test("RED IssuesBackgroundJob.swift:639 (and :627) — a volume left in the SOUND round lists its held files twice: a content then read and STORED at its copy on another drive is still counted 'not read', and is missing from 'checked'")
    func aContentReadAtAnotherCopyIsNotCountedUnread() async throws {
        let session = try await launch("issues_review_left_twice"); defer { session.scene.cleanup() }
        let shared = try digest(session, .curatedConflictA)
        let twins = try #require(session.plan().items.first { $0.digest == shared }?.copies)
        try #require(twins.count == 2 && twins[0].filename != twins[1].filename)
        // The second copy lives on another drive.
        let moved = try #require(session.model.records.first { $0.id == twins[1].recordID })
        moved.fullPath = "/Volumes/OtherDrive/\(moved.filename)"
        let plan = session.plan()
        let n = plan.items.count
        try #require(plan.items.first { $0.digest == shared }?.copies.first?.recordID == twins[0].recordID, "the first drive's copy is read first")
        // Every file on the first drive runs to the probe's deadline; the other drive answers.
        let quiet = Dictionary(session.model.records.filter { $0.id != moved.id }.map { ($0.filename, silent) },
                               uniquingKeysWith: { a, _ in a })
        let job = session.job(headers: quiet)
        job.silenceLimit = n + 1          // every header probe is held; the volume is left on the first read of the sound round
        await session.run(job)
        #expect(session.store.runs(for: shared).count == 2, "read and stored at the copy on the other drive")
        #expect(job.totals.checked == 1, "a stored content is a checked one: \(words(job.state))")
        #expect(job.totals.volumeSilent == n - 1, "a content that was read is not 'not read': \(words(job.state))")
        let left = job.problems.first { $0.words.contains(IssueBackfillRules.volumeSilentWords) }?.words ?? ""
        #expect(left.contains("\(n) file(s) there were left"), "each file is listed once: \(left)")
        await session.close()
    }

    @Test("RED IssuesBackgroundJob.swift:573 — the tool fails on the first copy while its drive is there: the readable byte copy is never tried and the CONTENT takes a failed attempt (three passes and it is given up)")
    func aToolFailureOnOneCopyTriesTheByteCopy() async throws {
        let session = try await launch("issues_review_tool_copy"); defer { session.scene.cleanup() }
        let shared = try digest(session, .curatedConflictA)
        let copies = try #require(session.plan().items.first { $0.digest == shared }?.copies.map(\.filename))
        try #require(copies.count == 2 && copies[0] != copies[1])
        let log = RequestLog()
        let bad = IssuesProbe.Header.toolFailed(reason: "ffprobe exited 1 and did not blame the file: Input/output error")
        await session.run(session.job(log, headers: [copies[0]: bad]))
        #expect(log.all.contains { ($0.path as NSString).lastPathComponent == copies[1] }, "the byte copy that can be read is opened")
        #expect(session.store.stored(for: shared, detector: "structure")?.outcome == "looked",
                "any copy's bytes are the content's: \(String(describing: session.store.stored(for: shared, detector: "structure")))")
        await session.close()
    }
}

// MARK: - Codex #417 (the whole module's review): each RED before its fix

@Suite("Issues in the background — Codex #417", .serialized)
@MainActor
struct IssuesBackgroundCodex417Tests {

    @Test("RED #417-7: a copy the consent guard held (it timed out) and then released goes through the copy fallback like any tool failure — the byte copy is read, no failed attempt is stored")
    func aReleasedTimeoutTriesTheByteCopy() async throws {
        let session = try await launch("issues_417_released_copy"); defer { session.scene.cleanup() }
        let shared = try digest(session, .curatedConflictA)
        let plan = session.plan()
        let copies = try #require(plan.items.first { $0.digest == shared }?.copies)
        try #require(copies.count == 2 && copies[0].filename != copies[1].filename)
        // Another content is read after the first copy (header order is path order): its answer releases the hold.
        let later = plan.items.filter { $0.digest != shared }.compactMap { $0.copies.first?.path }.filter { $0 > copies[0].path }
        try #require(!later.isEmpty, "a file after the held copy answers")
        let log = RequestLog()
        let job = await session.run(session.job(log, headers: [copies[0].filename: silent]))
        #expect(log.all.contains { ($0.path as NSString).lastPathComponent == copies[1].filename }, "the byte copy is opened")
        #expect(session.store.stored(for: shared, detector: "structure")?.outcome == "looked",
                "\(String(describing: session.store.stored(for: shared, detector: "structure")))")
        #expect(session.store.stored(for: shared, detector: "sound")?.outcome == "looked", "the sound was not settled by the timeout")
        #expect(job.totals.failed == 0, "\(words(job.state))")
        await session.close()
    }

    @Test("RED #417-8: a decode slot freed while another lane waits goes to THAT lane (FIFO) — a lane cannot take it back between polls")
    func aFreedSlotGoesToTheWaitingLane() async throws {
        let session = try await launch("issues_417_fifo"); defer { session.scene.cleanup() }
        // Two volumes: lane A holds two contents, lane B one; all copies of a content on one volume.
        let digests = session.plan().items.map(\.digest).sorted()
        try #require(digests.count >= 3, "three contents: \(digests.count)")
        var lane: [String: String] = [:]
        for (offset, d) in digests.enumerated() { lane[d] = offset == 1 ? "LaneB" : "LaneA" }
        for record in session.model.records {
            guard let d = CatalogCommit.digest(of: record), let root = lane[d] else { continue }
            record.fullPath = "/Volumes/\(root)/\(record.filename)"
        }
        let latch = try await J.latch()
        let log = RequestLog()
        let canned = engine(log)
        let gate = J.held(latch)
        let order = SoundOrder()
        let job = session.job()
        job.maxDecodes = 1
        // Lane B's stat is slow, so lane A takes the only slot first and lane B queues behind it.
        let base = job.stat
        job.stat = { path in
            if path.contains("/LaneB/") { usleep(150_000) }
            return base(path)
        }
        job.checker = { request, control, progress in
            if request.listens {
                // The first sound read holds the only slot until the test lets it go.
                if order.add(request.path) == 1 { _ = try await gate(request, control, progress) }
            }
            return try await canned(request, control, progress)
        }
        job.start()
        try await waitUntil { job.soundReads == 1 }
        try await Task.sleep(for: .milliseconds(400))       // the other lane is waiting for the slot by now
        await latch.signal()
        await job.task?.value
        let roots = order.all.map { MediaVolumeGatePolicy.volumeRoot(forPath: $0) }
        try #require(roots.count >= 3 && roots[0] == "/Volumes/LaneA", "\(roots)")
        #expect(roots[1] == "/Volumes/LaneB", "the slot freed by the first read went to the lane that was waiting: \(roots)")
        await session.close()
    }

    @Test("#417-6: the quit wait stops the pass, reaps a read whose child IGNORES SIGTERM (SIGKILL after the grace), and stores what was already answered", .timeLimit(.minutes(1)))
    func quitSettlesThePassAndItsChild() async throws {
        let session = try await launch("issues_417_quit"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let pidFile = session.scene.sandbox.root.appendingPathComponent("issues-417-child.pid")
        let center = MediaFileOperationsCenter()
        let job = session.job()
        job.maxDecodes = 1
        let canned = engine(RequestLog())
        job.checker = { request, control, progress in
            if request.listens {
                // A sound read whose tool ignores SIGTERM (exec keeps the ignored disposition) and never ends by itself.
                _ = await ProcessRunner.runProcess(executable: "/bin/sh",
                                                   arguments: ["-c", "trap '' TERM; echo $$ > '\(pidFile.path)'; exec sleep 120"])
                try Task.checkCancellation()
            }
            return try await canned(request, control, progress)
        }
        #expect(center.add(job))
        job.start()
        func childPID() -> pid_t? {
            (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        try await waitUntil { childPID() != nil }
        let pid = try #require(childPID())
        #expect(kill(pid, 0) == 0, "the child is running")
        #expect(job.batchesWritten == 0 && session.store.contentCount == 0, "the header answers are still waiting for their batch")
        center.stopAllForQuit()
        let started = Date()
        let left = await center.waitForIssuesBackgroundToSettle(deadline: MediaFileOperationsCenter.issuesBackgroundQuitDeadline)
        #expect(left == nil, "settled within the bound: \(left ?? "")")
        #expect(Date().timeIntervalSince(started) >= ProcessRunner.defaultKillGraceSeconds - 1, "it waited out the SIGTERM grace")
        #expect(job.state == .cancelled)
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "the child that ignored SIGTERM is gone")
        for item in plan.items {
            #expect(session.store.runs(for: item.digest).contains { $0.detector == "structure" }, "the answered headers were stored")
        }
        await session.close()
    }

    @Test("RED #420-2: the catalog door keeps a MEASURED sound answer when a later run of the same version only says 'not applicable' (or failed)")
    func theDoorKeepsAMeasurement() async throws {
        let session = try await launch("issues_420_door"); defer { session.scene.cleanup() }
        let d = try digest(session, .healthy)
        let measured = DetectorRun(detector: "sound", version: SoundGradeReport.currentAnalyzerVersion, policy: "v3", outcome: .looked,
                                   summary: "C", issues: [MediaIssue(kind: "sound.synthetic", severity: .significant, sentence: "Synthetic")],
                                   analyzedAt: F.when)
        #expect(session.store.record(measured, for: d) == .recorded(attempts: 1))
        let skipped = DetectorRun(detector: "sound", version: measured.version, policy: "v3",
                                  outcome: .notApplicable(reason: "audio-only: structure check only"), analyzedAt: F.when.addingTimeInterval(60))
        #expect(session.store.record(skipped, for: d) == .keptEarlier)
        #expect(session.store.runs(for: d).first { $0.detector == "sound" } == measured)
        await session.close()
    }

    @Test("RED #420-7: a timeout held through the header round and released in the sound round moves to its byte copy ONCE — that copy is decoded once")
    func aReleasedFallbackIsReadOnce() async throws {
        let session = try await launch("issues_420_requeue"); defer { session.scene.cleanup() }
        let shared = try digest(session, .curatedConflictA)
        // The shared content's two copies become the largest files (in memory: size and fixity together, so the
        // digest rule still names them), so another content is decoded first and its answer releases the hold.
        let largest = session.model.records.map(\.sizeBytes).max() ?? 0
        for record in session.model.records where CatalogCommit.digest(of: record) == shared {
            record.sizeBytes = largest + 1_000
            record.contentFixity = ContentFixity(digest: shared, byteCount: largest + 1_000,
                                                 stamp: FileIdentityStamp(device: 1, inode: 1, size: largest + 1_000, mtimeNs: 0))
        }
        let plan = session.plan()
        let copies = try #require(plan.items.first { $0.digest == shared }?.copies)
        try #require(copies.count == 2)
        let smaller = plan.items.filter { $0.digest != shared }.compactMap(\.copies.first).filter { $0.sizeBytes < copies[0].sizeBytes }
        try #require(!smaller.isEmpty, "a smaller file is decoded first")
        // Every HEADER probe times out (held, none released in round 1); every sound read answers.
        let log = RequestLog()
        let canned = engine(log)
        let job = session.job()
        job.silenceLimit = plan.items.count + 2
        job.checker = { request, control, progress in
            if !request.listens {
                log.add(request)
                return IssuesProbe.answer(header: silent, sound: nil, request: request, now: F.when)
            }
            return try await canned(request, control, progress)
        }
        await session.run(job)
        let decodes = log.names(listens: true).filter { $0 == copies[1].filename }.count
        #expect(decodes == 1, "the byte copy is decoded once, not in the current group AND the follow-up: \(log.names(listens: true))")
        #expect(session.store.stored(for: shared, detector: "sound")?.outcome == "looked")
        await session.close()
    }

    @Test("RED #420-9: the Quit Anyway route's settle step (the helper the delegate awaits before replying) stops the pass, waits for the batch and the child")
    func theQuitRouteSettlesThePass() async throws {
        let session = try await launch("issues_420_quit_route"); defer { session.scene.cleanup() }
        let plan = session.plan()
        let center = MediaFileOperationsCenter()
        let job = session.job()
        job.maxDecodes = 1
        let canned = engine(RequestLog())
        let started = RequestCounter()
        job.checker = { request, control, progress in
            if request.listens {
                started.bump()
                _ = await ProcessRunner.runProcess(executable: "/bin/sh", arguments: ["-c", "trap '' TERM; exec sleep 120"])
                try Task.checkCancellation()
            }
            return try await canned(request, control, progress)
        }
        #expect(center.add(job))
        job.start()
        try await waitUntil { started.count >= 1 }
        try await Task.sleep(for: .milliseconds(200))
        center.stopAllForQuit()
        #expect(AppDelegate.quitWaitsAfterStop(center, suspending: false), "the route waits while the pass is live")
        await AppDelegate.settleStoppedJobsForQuit(center, suspending: false)
        #expect(!center.hasActiveIssuesBackground && job.state == .cancelled, "settled before the delegate replies")
        for item in plan.items { #expect(session.store.runs(for: item.digest).contains { $0.detector == "structure" }) }
        // The "Finish this file, then quit" route awaits the same Issues settle in the delegate's own body.
        let app = try SourceTree.appCode(named: "App/VideoScanApp.swift")
        let body = try #require(app.components(separatedBy: "func applicationShouldTerminate").dropFirst().first?
            .components(separatedBy: "\n    }\n").first)
        #expect(body.contains("await Self.settleIssuesPassForQuit(center)"), "the finish-this-file route")
        #expect(body.contains("await Self.settleStoppedJobsForQuit(center, suspending: suspending)"), "the Quit Anyway route")
        // …and the Quit Anyway route WAITS by the same predicate this test exercised (Codex #423-3).
        #expect(body.contains("if Self.quitWaitsAfterStop(center, suspending: suspending) {"), "the route's own condition")
        await session.close()
    }

    @Test("RED #417-6: Quit waits (bounded) for the background Issues pass to settle — its last batch stored, its children escalated")
    func quitWaitsForTheIssuesPass() throws {
        let app = try SourceTree.appCode(named: "App/VideoScanApp.swift")
        #expect(app.contains("center.hasActiveIssuesBackground"), "the Quit Anyway path knows the pass is live")
        #expect(app.contains("center.waitForIssuesBackgroundToSettle("), "and waits for it, bounded")
        #expect(MediaFileOperationsCenter.issuesBackgroundQuitDeadline > ProcessRunner.defaultKillGraceSeconds,
                "the bound outlasts the SIGTERM → SIGKILL grace")
    }
}

/// The paths of the sound reads, in the order they began.
private final class SoundOrder: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var paths: [String] = []
    func add(_ path: String) -> Int { lock.lock(); defer { lock.unlock() }; paths.append(path); return paths.count }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return paths }
}
