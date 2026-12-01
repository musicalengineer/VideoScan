// IssuesCatalogKeeperTests.swift — Issues stages 2 + 3 joined: the verb
// (IssuesCheckJob) and the views' store (IssueRunStore) with the catalog's
// `issue_runs` (IssueStore) as the keeper, as the app wires them at launch.
//
// Dimensions (CLAUDE.md rule 8; the verb is now a catalog writer):
//   TRUTH      the verb on a synthetic file → the Inspector's model → a
//              relaunch (a NEW model and a NEW center on the same catalog)
//              shows the same rows; a second copy with the same digest shows
//              them WITHOUT being analysed; one catalog generation per file.
//   WRITER     the verb's write inside the debounce window of a record edit;
//              during a job's write hold; across a role flip master → viewer
//              → master; every case relaunched. A refused store leaves the
//              check in the session view and the job's OUTCOME says so once.
//   ISOLATION  a content the catalog does not hold; a failed check in a
//              session that cannot store never hides a stored good answer;
//              a store that could not read its table shows "Issues: stored
//              results could not be read", never "Not checked yet"; an
//              unreadable stored row shows the need rule's words.
//   SENSOR     the launch adopts the catalog store; the job stores a file's
//              runs in one call; the old seam is gone.
//   LOGIC      the one replacement rule in the session keeper (version-aware).
//   MEDIA      IssuesCheckVerbMediaTests (stage 2) runs the real probe; here
//              the probe is the stage-2 fake, the catalog is real.
//
// Suites: IssuesCatalogKeeperTests · IssuesCatalogKeeperSensorTests
// Synthetic names, digests and sentences only.

import Foundation
import Testing
@testable import VideoScan
@_spi(Testing) import VideoScanCore

private typealias J = IssuesCheckJobFixture
private typealias F = SoundGradeFixture

@MainActor
private struct Session {
    let model: VideoScanModel
    let center = MediaFileOperationsCenter()

    /// What VideoScanApp's launch does: the views and the verb reach the catalog store.
    init(_ model: VideoScanModel) async {
        self.model = model
        center.issueRuns.adopt(keeper: model.issueStore, changes: model.issueStore.changes)
        #expect(await model.issueStore.load() == nil)
    }

    /// Run Check for Issues on `files` (the stage-2 fake probe) and wait for it.
    func check(_ files: [AVSyncSide], sounds: [String: J.Sound] = [:], calls: AVSyncPathLog? = nil) async throws -> IssuesCheckJob {
        let job = try #require(center.startIssuesCheck(files: files, checker: J.checker(sounds, calls: calls),
                                                       stat: J.steadyStat, vouch: J.vouched))
        await job.task?.value
        return job
    }

    /// The Inspector's Issues section for a content, as the view builds it.
    func section(_ digest: String?) -> IssuesSectionModel {
        IssuesSectionModel(list: IssueList(runs: center.issueRuns.runs(for: digest)), storedKnown: center.issueRuns.isKnown)
    }

    func table(_ digest: String) async throws -> [CatalogRow.IssueRunReading] {
        let repository = try #require(model.catalogCutover.committer?.repository)
        return try await repository.read { try $0.issueRuns(digest: digest) }
    }

    func close() async {
        if let committer = model.catalogCutover.committer { await committer.repository.close() }
    }
}

@MainActor
private func launch(_ scene: CutoverScene) async throws -> Session {
    try await scene.launchOnSQLite()
    try #require(scene.model.catalogCutover.isSQLiteAuthority, "the scene launched on catalog.sqlite")
    return await Session(scene.model)
}

/// Quit and launch again: a NEW model and a NEW center on the same catalog.
@MainActor
private func relaunch(_ scene: CutoverScene, from session: Session) async throws -> Session {
    await session.close()
    let sandbox = scene.sandbox
    let fresh = VideoScanModel(logDirectory: sandbox.logs)
    fresh.catalogStore = CatalogStore(directory: sandbox.catalogDir)
    fresh.mediaLedger = MediaLedger(directory: sandbox.root.appendingPathComponent("ledger", isDirectory: true))
    fresh.records = fresh.loadCatalogAtLaunch()
    try #require(fresh.catalogCutover.isSQLiteAuthority, "the relaunch opened catalog.sqlite")
    return await Session(fresh)
}

@MainActor
private func digest(_ scene: CutoverScene, _ shape: PoisonedCatalogFixture.Shape) throws -> String {
    try #require(CatalogCommit.digest(of: try scene.record(shape)))
}

@MainActor
private func summary(_ job: IssuesCheckJob) -> String {
    switch job.state {
    case .finished(let summary): summary
    case .failed(let message): message
    default: "\(job.state)"
    }
}

@Suite("Check for Issues with the catalog as the keeper", .serialized)
@MainActor
struct IssuesCatalogKeeperTests {

    @Test("TRUTH: the verb on a synthetic file → the Inspector's rows → a relaunch shows the SAME rows; the byte copy shows them without being analysed; one catalog generation per file, not per run")
    func theVerbsRowsSurviveARelaunchAndTheCopySharesThem() async throws {
        let scene = try CutoverScene.make("issues_keeper_truth"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let shared = try digest(scene, .curatedConflictA), other = try digest(scene, .healthy)
        let copyDigest = try #require(CatalogCommit.digest(of: try scene.record(.curatedConflictB)))
        try #require(copyDigest == shared, "the fixture's two rows are byte copies")
        #expect(session.section(shared).headline == "Not checked yet")
        let generation = try #require(scene.model.catalogCutover.committer?.knownGeneration)
        let calls = AVSyncPathLog()
        let job = try await session.check([J.file("clip.mov", digest: shared), J.file("other.mov", digest: other)],
                                          sounds: ["clip.mov": .success(F.report(.b, [F.hiss, F.hum]))], calls: calls)
        #expect(job.sessionOnlyFiles == 0)
        #expect(!summary(job).contains("NOT STORED"))
        #expect(scene.model.catalogCutover.committer?.knownGeneration == generation + 2, "two files, two generations — each file's runs in one")
        #expect(try await session.table(shared).map(\.detector) == ["sound", "structure"], "both runs of the file are in the table")
        let before = session.section(shared)
        #expect(before.rows.map(\.text) == [F.hiss, F.hum])
        #expect(before.isChecked)
        #expect(session.section(copyDigest) == before, "the copy's Inspector shows them")
        #expect(calls.all == ["clip.mov", "other.mov"], "and the copy was never read")

        let fresh = try await relaunch(scene, from: session)
        #expect(fresh.center.issueRuns.isKnown)
        #expect(fresh.section(shared) == before, "the same rows, headline, notes and 'Checked:' line after a relaunch")
        #expect(fresh.section(copyDigest) == before)
        #expect(fresh.center.issueRuns.runs(for: shared) == J.runs(.success(F.report(.b, [F.hiss, F.hum]))).sorted { $0.detector < $1.detector },
                "run for run, to the last field")
        #expect(fresh.section(other).headline == "No issues found")
        await fresh.close()
    }

    @Test("WRITER: the verb finishes inside the 2 s debounce window of a record edit — both land, both survive the relaunch")
    func insideTheDebounceWindow() async throws {
        let scene = try CutoverScene.make("issues_keeper_debounce"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let healthy = try scene.record(.healthy)
        let d = try digest(scene, .healthy)
        healthy.userNotes = "typed while the check ran"
        scene.model.saveCatalogDebounced()
        let committer = try #require(scene.model.catalogCutover.committer)
        #expect(committer.isBusy, "the edit is waiting on the debounce timer")
        let job = try await session.check([J.file("clip.mov", digest: d)], sounds: ["clip.mov": .success(F.report(.b, [F.hiss]))])
        #expect(job.sessionOnlyFiles == 0)
        #expect(committer.blockedReason == nil)
        #expect(scene.model.saveCatalogNow(), "the edit inside the window still commits")
        let before = session.section(d)
        let fresh = try await relaunch(scene, from: session)
        #expect(fresh.section(d) == before)
        #expect(fresh.section(d).rows.map(\.text) == [F.hiss])
        #expect(fresh.model.records.first { $0.id == healthy.id }?.userNotes == "typed while the check ran")
        await fresh.close()
    }

    @Test("WRITER: during a job's write hold the store is REFUSED — nothing is written, the check STILL SHOWS for this session, and the OUTCOME says so once; after release the verb stores it and the relaunch shows it")
    func duringAWriteHold() async throws {
        let scene = try CutoverScene.make("issues_keeper_hold"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let d = try digest(scene, .healthy), other = try digest(scene, .curatedConflictA)
        #expect(await scene.model.catalogStore.holdWrites(reason: "a test job", owner: CatalogWriteHoldOwner()) == .taken)
        let held = try await session.check([J.file("clip.mov", digest: d), J.file("b.mov", digest: other)],
                                           sounds: ["clip.mov": .success(F.report(.b, [F.hiss]))])
        #expect(held.sessionOnlyFiles == 2)
        let words = summary(held)
        #expect(words.components(separatedBy: "NOT STORED").count - 1 == 1, "said once, for both files: \(words)")
        #expect(words.contains("NOT STORED for 2 files: shown for this session only (the catalog can't save (held \u{2014} a test job)"), "\(words)")
        #expect(try await session.table(d).isEmpty, "nothing written")
        #expect(session.section(d).rows.map(\.text) == [F.hiss], "the check still shows")
        scene.model.catalogStore.releaseWriteHold()
        let again = try await session.check([J.file("clip.mov", digest: d)], sounds: ["clip.mov": .success(F.report(.b, [F.hiss]))])
        #expect(again.sessionOnlyFiles == 0)
        #expect(!summary(again).contains("NOT STORED"))
        #expect(try await session.table(d).count == 2)
        let before = session.section(d)
        let fresh = try await relaunch(scene, from: session)
        #expect(fresh.section(d) == before)
        #expect(fresh.section(other).headline == "Not checked yet", "the held file that was never stored is not claimed after the relaunch")
        await fresh.close()
    }

    @Test("WRITER: across a role flip — the master's check is stored; the viewer's is refused, shows for the session and says so once; the master's next check replaces; the relaunch shows the master's last")
    func acrossAViewerMasterFlip() async throws {
        let scene = try CutoverScene.make("issues_keeper_flip"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let d = try digest(scene, .healthy)
        _ = try await session.check([J.file("clip.mov", digest: d)], sounds: ["clip.mov": .success(F.report(.b, [F.hiss]))])
        #expect(session.section(d).rows.map(\.text) == [F.hiss])
        scene.model.updateReadOnlyFacts { $0.viewerRole = true }
        let viewer = try await session.check([J.file("clip.mov", digest: d)], sounds: ["clip.mov": .success(F.report(.b, [F.hum]))])
        #expect(viewer.sessionOnlyFiles == 1)
        #expect(summary(viewer).contains("NOT STORED for 1 file: shown for this session only ("), "\(summary(viewer))")
        #expect(summary(viewer).contains("viewer"))
        #expect(session.section(d).rows.map(\.text) == [F.hum], "the viewer sees the check it just ran")
        let stored = try await session.table(d).map { $0.decoded(using: JSONDecoder()).run }
        #expect(IssueList(runs: stored).issues.map(\.issue.sentence) == [F.hiss], "the table still holds the master's")
        scene.model.updateReadOnlyFacts { $0.viewerRole = false }
        _ = try await session.check([J.file("clip.mov", digest: d)], sounds: ["clip.mov": .success(F.report(.c, [F.hiss, F.hum]))])
        let before = session.section(d)
        #expect(before.rows.map(\.text) == [F.hiss, F.hum], "stored again: the session-only check is let go")
        let fresh = try await relaunch(scene, from: session)
        #expect(fresh.section(d) == before)
        await fresh.close()
    }

    @Test("ISOLATION: a content catalog.sqlite does not hold — the check shows for this session, the OUTCOME says why once, nothing is written and the catalog is not blocked")
    func aContentTheCatalogDoesNotHold() async throws {
        let scene = try CutoverScene.make("issues_keeper_missing"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let stranger = String(format: "%064x", 0xdead)
        let generation = try #require(scene.model.catalogCutover.committer?.knownGeneration)
        let job = try await session.check([J.file("clip.mov", digest: stranger)], sounds: ["clip.mov": .success(F.report(.b, [F.hiss]))])
        #expect(job.sessionOnlyFiles == 1)
        #expect(summary(job).contains("is not in catalog.sqlite"), "\(summary(job))")
        #expect(session.section(stranger).rows.map(\.text) == [F.hiss])
        #expect(scene.model.catalogCutover.committer?.knownGeneration == generation, "no commit")
        #expect(scene.model.catalogCutover.committer?.blockedReason == nil)
        await session.close()
    }

    @Test("ISOLATION: in a session that cannot store, a check that FAILED never hides the stored good answer (the one replacement rule, applied against what is stored)")
    func aFailedCheckInAViewerSessionKeepsTheStoredAnswerShowing() async throws {
        let scene = try CutoverScene.make("issues_keeper_failed"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let d = try digest(scene, .healthy)
        _ = try await session.check([J.file("clip.mov", digest: d)], sounds: ["clip.mov": .success(F.report(.b, [F.hiss]))])
        let good = session.center.issueRuns.runs(for: d)
        let sound = try #require(good.first { $0.detector == "sound" })
        let failed = DetectorRun(detector: "sound", version: sound.version, policy: sound.policy,
                                 outcome: .failed(reason: "the drive went away"), analyzedAt: sound.analyzedAt)
        // As the master: the door keeps the earlier answer; nothing to say.
        #expect(session.center.issueRuns.keep([failed], for: d) == .kept)
        #expect(session.center.issueRuns.runs(for: d) == good)
        #expect(try await session.table(d).first { $0.detector == "sound" }?.attempts == 1, "no attempt counted")
        // As a viewer: refused, kept for the session — and still the good answer shows.
        scene.model.updateReadOnlyFacts { $0.viewerRole = true }
        guard case .sessionOnly = session.center.issueRuns.keep([failed], for: d) else { Issue.record("expected sessionOnly"); return }
        #expect(session.center.issueRuns.runs(for: d) == good)
        #expect(session.section(d).rows.map(\.text) == [F.hiss])
        scene.model.updateReadOnlyFacts { $0.viewerRole = false }
        await session.close()
    }

    @Test("ISOLATION: when the stored results could not be read the section says so — never 'Not checked yet'; a check run now still shows")
    func storedResultsThatCouldNotBeRead() async throws {
        let scene = try CutoverScene.make("issues_keeper_unknown"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let d = try digest(scene, .healthy)
        #expect(session.section(d).headline == "Not checked yet", "known and empty")
        let store = scene.model.issueStore
        try scene.execSQL("ALTER TABLE issue_runs RENAME TO issue_runs_gone;")       // the next read of the table throws
        #expect(await store.load() != nil)
        #expect(!session.center.issueRuns.isKnown)
        #expect(session.section(d).headline == "Issues: stored results could not be read")
        #expect(session.section(d).headline == IssuesSectionModel.unknownHeadline)
        #expect(!session.section(d).isChecked)
        try scene.execSQL("ALTER TABLE issue_runs_gone RENAME TO issue_runs;")
        #expect(await store.load() == nil)
        #expect(session.section(d).headline == "Not checked yet")
        await session.close()
    }

    @Test("ISOLATION: an unreadable stored row shows the need rule's words for THIS build's detector version — promising a new look only where one will be asked for")
    func anUnreadableStoredRowShowsTheRulesWords() async throws {
        let scene = try CutoverScene.make("issues_keeper_unreadable"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let d = try digest(scene, .healthy), other = try digest(scene, .curatedConflictA)
        _ = try await session.check([J.file("clip.mov", digest: d), J.file("b.mov", digest: other)])
        try scene.execSQL("""
            UPDATE issue_runs SET report = 'not json' WHERE detector = 'structure';
            UPDATE issue_runs SET outcome = 'failed', attempts = 3 WHERE detector = 'structure' AND digest = '\(other)';
            """)
        #expect(await scene.model.issueStore.load() == nil)
        func structure(_ digest: String) -> DetectorRun.Outcome? {
            session.center.issueRuns.runs(for: digest).first { $0.detector == "structure" }?.outcome
        }
        #expect(structure(d) == .failed(reason: "the stored result could not be read; eligible to be checked again (Analyze \u{25B8} Issues \u{25B8} Run now, or Check for Issues)"))
        #expect(scene.model.issueStore.needs("structure", currentVersion: StructureDetector.version, for: d))
        #expect(structure(other) == .failed(reason: "the stored result could not be read"), "failed three times at this version: no promise")
        #expect(!scene.model.issueStore.needs("structure", currentVersion: StructureDetector.version, for: other))
        #expect(IssueDetectors.currentVersions["structure"] == StructureDetector.version)
        #expect(IssueDetectors.currentVersions["sound"] == SoundGradeReport.currentAnalyzerVersion)
        #expect(IssueDetectors.currentVersions["checkMedia"] == CheckMediaIssueAdapter.version)
        await session.close()
    }

    // MARK: Codex cycle #408

    /// F2: Stop and the stall watchdog end the job without the summary the
    /// notice rides on, so a file whose store was refused before the stop
    /// stayed in the session view with nothing in the log saying it was not
    /// stored.
    @Test("Codex #408 F2: a job that is STOPPED, or stalls, after a file's store was refused still says NOT STORED exactly once in the log",
          arguments: ["stop", "stall"])
    func aStoppedOrStalledJobStillSaysNotStored(_ ending: String) async throws {
        let scene = try CutoverScene.make("issues_c408_\(ending)"); defer { scene.cleanup() }
        let session = try await launch(scene)
        let d = try digest(scene, .healthy), other = try digest(scene, .curatedConflictA)
        scene.model.updateReadOnlyFacts { $0.viewerRole = true }
        let answers = J.checker(["clip.mov": .success(F.report(.b, [F.hiss]))])
        let checker: IssuesCheckJob.Checker = { request, control, progress in
            if request.path.hasSuffix("held.mov") { try await Task.sleep(for: .seconds(120)) }    // until cancelled
            return try await answers(request, control, progress)
        }
        let (job, _) = await expectingLog(
            .once(.contains("NOT STORED for 1 file: shown for this session only (")),
            waitingUpTo: .seconds(10)
        ) { () -> IssuesCheckJob? in
            let job = session.center.startIssuesCheck(files: [J.file("clip.mov", digest: d), J.file("held.mov", digest: other)],
                                                      checker: checker, stat: J.steadyStat, vouch: J.vouched)
            for _ in 0..<500 where job?.sessionOnlyFiles != 1 { try? await Task.sleep(for: .milliseconds(10)) }
            if ending == "stop" { job?.cancel() } else { job?.handleStall(silentFor: 99) }
            await job?.task?.value
            return job
        }
        let done = try #require(job)
        #expect(done.sessionOnlyFiles == 1)
        if ending == "stop" { #expect(done.state == .cancelled) } else {
            guard case .failed(let message) = done.state else { Issue.record("expected a stall failure, got \(done.state)"); return }
            #expect(message.hasPrefix("Stalled"))
            #expect(message.components(separatedBy: "NOT STORED").count - 1 == 1)
        }
        #expect(session.section(d).rows.map(\.text) == [F.hiss], "the refused check still shows")
        scene.model.updateReadOnlyFacts { $0.viewerRole = false }
        await session.close()
    }

    @Test("LOGIC: the session keeper follows the ONE replacement rule — a failed run never replaces a good answer of the same version; a newer version's failure does; an older detector's run never replaces a newer one")
    func theSessionKeeperFollowsTheOneRule() {
        let keeper = SessionIssueRuns()
        func run(_ version: Int, failed: Bool) -> DetectorRun {
            DetectorRun(detector: "sound", version: version, policy: "v\(version)", outcome: failed ? .failed(reason: "x") : .looked,
                        analyzedAt: F.when)
        }
        let d = String(format: "%064x", 9)
        #expect(keeper.isKnown)
        #expect(keeper.set([run(2, failed: false)], for: d) == nil)
        _ = keeper.set([run(2, failed: true)], for: d)
        #expect(keeper.runs(for: d) == [run(2, failed: false)], "same version: the good answer stays")
        _ = keeper.set([run(1, failed: false)], for: d.uppercased())
        #expect(keeper.runs(for: d) == [run(2, failed: false)], "an older detector's run does not replace it")
        _ = keeper.set([run(3, failed: true)], for: d)
        #expect(keeper.runs(for: d) == [run(3, failed: true)], "a newer version's failure is kept (it counts)")
        _ = keeper.set([run(3, failed: false)], for: d)
        #expect(keeper.runs(for: d.uppercased()) == [run(3, failed: false)])
    }
}

@Suite("Check for Issues with the catalog as the keeper — sensors")
@MainActor
struct IssuesCatalogKeeperSensorTests {

    @Test("the launch hands the views' store the catalog keeper; the job stores a file's runs in ONE call; there is one seam")
    func theWiring() throws {
        let app = try SourceTree.appCode(named: "App/VideoScanApp.swift")
        #expect(app.contains("fileOpsCenter.issueRuns.adopt(keeper: catalogModel.issueStore, changes: catalogModel.issueStore.changes)"))
        let job = try SourceTree.appCode(named: "MediaOps/Issues/IssuesCheckJob.swift")
        #expect(job.components(separatedBy: "store.keep(answer.runs, for: file.digest)").count - 1 == 1, "one store call a file")
        #expect(!job.contains("store.set("))
        for token in ["commitSideTables", "recordIssueRun", "issue_runs", "import " + "GRDB"] {
            #expect(!job.contains(token), "IssuesCheckJob.swift contains \(token): the store's one door writes")
        }
        var oldSeam: [String] = []
        for source in SourceTree.appSources {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            if code.contains("IssueRunKeeping") { oldSeam.append(source.relative) }
        }
        #expect(oldSeam.isEmpty, "\(oldSeam)")
        #expect(MediaFileOperationKind.checkIssues.writesCatalog)
    }
}
