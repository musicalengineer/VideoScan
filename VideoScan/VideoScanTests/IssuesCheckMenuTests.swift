// IssuesCheckMenuTests.swift — Analyze ▸ Check for Issues (docs/design/
// issues.md §8; it replaced Check Sound Quality): which rows the item acts
// on and when it is enabled (plain values, CatalogRowMenuPlan), the
// menu-level start (records in, ONE job out, each row's stored report card
// with it), and the wiring sensors — the menu item, the Issues section first
// in the Inspector and above the report card in Get Info, the letter line
// where it was, START / OUTCOME in the log, and nothing under
// MediaOps/Issues or MediaOps/SoundGrade writing the catalog.
//
// No ffmpeg: the real probe and decode through this door is
// IssuesCheckVerbMediaTests.

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

@MainActor
@Suite("Check for Issues — the row menu item (plan)")
struct IssuesCheckMenuPlanTests {
    typealias R = CatalogRowMenuRules

    static func rec(_ stream: StreamType, _ i: Int = 0, state: RowMenuFixture.State = .active) -> VideoRecord {
        let r = RowMenuFixture.record(state, i)
        r.streamTypeRaw = stream.rawValue
        return r
    }

    @Test("the wording: no ellipsis — nothing is asked before the job starts; it says preliminary and that it changes nothing")
    func wording() {
        #expect(CatalogRowMenuText.checkForIssues == "Check for Issues")
        #expect(CatalogRowMenuText.checkAVSync == "Check A/V Sync\u{2026}", "the A/V sync item is left exactly as it is")
        let help = CatalogRowMenuText.checkForIssuesHelp(enabled: true)
        #expect(help.contains("machine estimate") && help.contains("Preliminary.") && help.hasSuffix("changes nothing."))
        #expect(help.contains("Issues in the Inspector and Get Info"))
        #expect(CatalogRowMenuText.checkForIssuesHelp(enabled: false)
                == "No selected file can be checked: a file needs its drive connected.")
    }

    @Test("every live, reachable file is a target, whatever its streams: the structure check applies to all of them")
    func everyStreamType() {
        for stream in CatalogRowMenuRulesTests.allStreams {
            #expect(R.issuesCheckTargets([Self.rec(stream)], reachable: { _ in true }).count == 1, "\(stream)")
        }
    }

    @Test("an unreachable file is not a target; a removed row is not a target")
    func needsLiveAndReachable() {
        let online = Self.rec(.videoAndAudio, 0), offline = Self.rec(.videoAndAudio, 1)
        let targets = R.issuesCheckTargets([online, offline], reachable: { $0 == online.fullPath })
        #expect(targets.map(\.id) == [online.id])
        #expect(R.issuesCheckTargets([Self.rec(.videoAndAudio, 2, state: .purged)], reachable: { _ in true }).isEmpty)
        #expect(R.issuesCheckTargets([], reachable: { _ in true }).isEmpty, "nothing selected: the item is disabled")
    }

    @Test("the whole selection, in selection order — never just the first")
    func wholeSelection() {
        let recs = [Self.rec(.videoOnly, 0), Self.rec(.audioOnly, 1), Self.rec(.videoAndAudio, 2),
                    Self.rec(.noStreams, 3), Self.rec(.videoAndAudio, 4)]
        #expect(R.issuesCheckTargets(recs, reachable: { _ in true }).map(\.filename)
                == ["clip0.mov", "clip1.mov", "clip2.mov", "clip3.mov", "clip4.mov"])
    }

    @Test("SCALE: a 100k select-all is one O(selection) pass")
    func scale() {
        let recs = (0..<100_000).map { Self.rec($0 % 4 == 0 ? .videoOnly : .videoAndAudio, $0, state: $0 % 10 == 0 ? .purged : .active) }
        let clock = ContinuousClock()
        var n = 0
        let elapsed = clock.measure { n = R.issuesCheckTargets(recs, reachable: { _ in true }).count }
        #expect(n == 90_000)
        #expect(elapsed < .seconds(2), "100k rule pass took \(elapsed)")
    }

    @Test("the menu-level start: the records in, ONE job with one item each, keyed by each record's whole-file digest")
    func recordsBecomeOneJob() async throws {
        let center = MediaFileOperationsCenter()
        let a = Self.rec(.videoAndAudio, 0), b = Self.rec(.videoOnly, 1)
        for (i, r) in [a, b].enumerated() {
            r.sizeBytes = 1_000
            r.contentFixity = ContentFixity(digest: SoundGradeFixture.digest(40 + i), byteCount: 1_000,
                                            stamp: FileIdentityStamp(device: 1, inode: 40, size: 1_000, mtimeNs: 0))
        }
        let job = try #require(center.startIssuesCheck(records: [a, b]))
        await job.task?.value
        #expect(center.jobs.count == 1 && job.items.count == 2)
        #expect(job.items.map(\.file.recordID) == [a.id, b.id])
        #expect(job.items.map(\.file.digest) == [CatalogCommit.digest(of: a), CatalogCommit.digest(of: b)])
        #expect(job.items.first?.file.digest == SoundGradeFixture.digest(40))
        // Nothing is on disk at /Volumes/T/…: the REAL stat refuses; nothing is read or kept.
        #expect(job.wasRefused && center.soundGrades.isEmpty && center.issueRuns.revision == 0)
        #expect(job.items.first?.outcome == .refused("clip0.mov is not reachable \u{2014} connect its drive"))
    }
}

@MainActor
@Suite("Check for Issues — the menu-level start names the rows it leaves out", .serialized)
struct IssuesCheckMenuLeftOutTests {

    @Test("selected rows the menu's rule leaves out (removed, not connected) are named in the log, once")
    func leftOutRowsAreLogged() async throws {
        let center = MediaFileOperationsCenter()
        let online = IssuesCheckMenuPlanTests.rec(.videoAndAudio, 0), purged = IssuesCheckMenuPlanTests.rec(.videoOnly, 1, state: .purged)
        let offline = IssuesCheckMenuPlanTests.rec(.videoAndAudio, 2)
        let selection = [online, purged, offline]
        let targets = CatalogRowMenuRules.issuesCheckTargets(selection, reachable: { $0 == online.fullPath })
        #expect(targets.map(\.id) == [online.id])
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check for issues: 2 selected file(s) left out \u{2014}"
                             + " 2 removed or not on a connected drive (clip1.mov; clip2.mov)"))
        ) {
            let job = center.startIssuesCheck(records: targets, selected: selection)
            await job?.task?.value
            return job
        }
        #expect(job?.items.map(\.file.recordID) == [online.id])
    }

    @Test("a start that leaves nothing out writes no such line")
    func nothingLeftOut() async throws {
        let center = MediaFileOperationsCenter()
        let a = IssuesCheckMenuPlanTests.rec(.videoAndAudio, 0)
        _ = await expectingLog(.never(.contains("selected file(s) left out"))) {
            let job = center.startIssuesCheck(records: [a], selected: [a])
            await job?.task?.value
        }
    }

    @Test("the START line counts the stored report cards that ride along: the rows that have one")
    func cardsAreCounted() async throws {
        let center = MediaFileOperationsCenter()
        let a = IssuesCheckMenuPlanTests.rec(.videoAndAudio, 0), b = IssuesCheckMenuPlanTests.rec(.videoAndAudio, 1)
        a.mediaReportCard = MediaReportCard(tier: .quick, checkedAt: SoundGradeFixture.when, fileSizeBytes: 1, headline: "h",
                                            checks: [])
        _ = await expectingLog(.once(.contains("Verify v1 on 1 stored report card(s);"))) {
            let job = center.startIssuesCheck(records: [a, b])
            await job?.task?.value
        }
    }
}

struct IssuesCheckWiringSensorTests {

    @Test("Analyze ▸ Check for Issues sits under Check A/V Sync…, acts on the plan's targets and starts ONE job; Check Sound Quality is gone")
    func menu() throws {
        let menu = try SourceTree.appSource(named: "CatalogRowContextMenu+FileOps.swift")
        let avSync = try #require(menu.range(of: "Button(CatalogRowMenuText.checkAVSync)"))
        let call = try #require(menu.range(of: "issuesCheckItem(activeRecs: activeRecs)"), "the item is not in Analyze ▸")
        let transcribe = try #require(menu.range(of: "transcriptionItems(rec: rec)"))
        #expect(avSync.lowerBound < call.lowerBound && call.lowerBound < transcribe.lowerBound)
        #expect(menu.contains("Button(CatalogRowMenuText.checkForIssues)"))
        #expect(menu.contains("CatalogRowMenuRules.issuesCheckTargets(activeRecs"))
        #expect(menu.contains(".disabled(targets.isEmpty)"), "nothing to check: disabled, not hidden")
        #expect(menu.contains(".accessibilityIdentifier(\"catalog.row.checkForIssues\")"))
        #expect(menu.components(separatedBy: "startIssuesCheck(records: targets, selected: activeRecs)").count == 2,
                "one start, the whole selection — and the selection itself, so the rows left out are named in the log")
        // REPLACES Check Sound Quality (rule 4: one verb, one engine): no second item, no second start, anywhere.
        for source in SourceTree.appSources {
            let code = SourceTree.strippingComments((try? String(contentsOf: source.url, encoding: .utf8)) ?? "")
            for gone in ["checkSoundQuality", "startSoundGrade", "SoundGradeJob", ".gradeSound", "\"Check Sound Quality\""] {
                #expect(!code.contains(gone), "\(source.relative) still mentions \(gone)")
            }
        }
        // Check A/V Sync… is exactly as it was.
        #expect(menu.contains("avSyncRequest = AVSyncSheetRequest(recordIDs: activeRecs.map(\\.id))"))
        #expect(menu.contains(".accessibilityIdentifier(\"catalog.row.checkAVSync\")"))
    }

    @Test("Issues is the Inspector's first section AND the dossier's first twist-down, above Technical (Rick 2026-11-30)")
    func inspectorSection() throws {
        let inspector = try SourceTree.appSource(named: "InspectorPanel.swift")
        let issues = try #require(inspector.range(of: "issuesSection(rec)"))
        for later in ["carrySection(rec)", "generalSection(rec)", "dossierSection(rec)"] {
            let other = try #require(inspector.range(of: later), "\(later) is not in the body")
            #expect(issues.lowerBound < other.lowerBound, "Issues must come before \(later)")
        }
        let sections = try SourceTree.appSource(named: "InspectorPanel+Sections.swift")
        #expect(sections.contains("inspectorSection(\"Issues\""))
        #expect(sections.contains("InspectorDossierView(record: rec, loader: fileDossiers, issues: issuesInput(rec))"))
        #expect(sections.contains("IssuesDossierInput(store: store, digest: contentDigest"))
        let dossier = try SourceTree.appSource(named: "FileDossierView.swift")
        let group = try #require(dossier.range(of: "IssuesDossierGroup(input: issues"))
        let layers = try #require(dossier.range(of: "ForEach(dossier.sections)"))
        #expect(group.lowerBound < layers.lowerBound, "Issues comes before Technical and the other groups")
        let view = try SourceTree.appSource(named: "IssuesSectionView.swift")
        #expect(view.contains("DisclosureGroup(isExpanded: $isExpanded)"), "a twist-down like the others")
        #expect(try SourceTree.appSource(named: "CatalogHelpers.swift").contains("issueRuns: fileOpsCenter.issueRuns"))
    }

    @Test("Get Info shows the same list above the report card, by the same digest")
    func getInfoList() throws {
        let info = try SourceTree.appSource(named: "MediaInfoSheet.swift")
        let list = try #require(info.range(of: "issuesList      //"), "the list is not in the sheet's body")
        let card = try #require(info.range(of: "DisclosureGroup(\"Report card\")"))
        #expect(list.lowerBound < card.lowerBound, "Issues sits above the report card")
        #expect(info.contains("IssuesSectionView(store: store, digest: request.contentDigest"))
        #expect(try SourceTree.appSource(named: "CatalogRowContextMenu+Media.swift").contains("issueRuns: fileOpsCenter.issueRuns"))
    }

    @Test("the list view does no O(records) work: one lookup by digest, and it reads no file, catalog or model")
    func viewIsCheap() throws {
        let view = SourceTree.strippingComments(try SourceTree.appSource(named: "IssuesSectionView.swift"))
        #expect(view.components(separatedBy: "store.runs(for: digest)").count == 2, "one lookup a render")
        #expect(!view.contains("store.list("), "the list is built from the one lookup, with the card as it is now")
        for token in ["VideoScanModel", "model.records", ".records", "FileManager", "catalogStore", "CatalogStore", "sqlite3",
                      "Process(", "URL(fileURLWithPath", ".task {", "Task {", "extension VideoScanModel"] {
            #expect(!view.contains(token), "IssuesSectionView.swift contains \(token)")
        }
        let store = SourceTree.strippingComments(try SourceTree.appSource(named: "IssueRunStore.swift"))
        #expect(!store.contains("IssueRunKeeping"), "stage 3 folded the seam onto Core's ONE protocol")
        #expect(store.contains("final class SessionIssueRuns: IssueRunStoring"))
        #expect(store.contains("func runs(for digest: String) -> [DetectorRun]"))
        #expect(store.contains("func set(_ runs: [DetectorRun], for digest: String) -> String?"))
        #expect(store.contains("init(keeper: any IssueRunStoring = SessionIssueRuns())"))
        let core = try String(contentsOf: SourceTree.appSourceRoot.deletingLastPathComponent()
            .appendingPathComponent("VideoScanCore/Sources/VideoScanCore/Issues/IssueRunStoring.swift"), encoding: .utf8)
        #expect(core.contains("public protocol IssueRunStoring: AnyObject"))
        #expect(core.contains("var isKnown: Bool { get }"))
    }

    @Test("the Sound Quality letter line stays where it was: under the A/V timing line, from its store, by digest")
    func letterLine() throws {
        let inspector = try SourceTree.appSource(named: "InspectorPanel.swift")
        let inspectorSync = try #require(inspector.range(of: "AVSyncTimingLine(store: avSyncResults, digest: contentDigest"))
        let inspectorGrade = try #require(inspector.range(of: "SoundGradeLine(store: soundGrades, digest: contentDigest"))
        let audio = try #require(inspector.range(of: "audioSection(rec)"))
        #expect(audio.lowerBound < inspectorSync.lowerBound && inspectorSync.lowerBound < inspectorGrade.lowerBound)
        let info = try SourceTree.appSource(named: "MediaInfoSheet.swift")
        let infoSync = try #require(info.range(of: "AVSyncTimingLine(store: store, digest: request.contentDigest)"))
        let infoGrade = try #require(info.range(of: "SoundGradeLine(store: store, digest: request.contentDigest)"))
        #expect(infoSync.lowerBound < infoGrade.lowerBound)
        #expect(try SourceTree.appSource(named: "CatalogRowContextMenu+Media.swift").contains("soundGrades: fileOpsCenter.soundGrades"))
        #expect(try SourceTree.appSource(named: "CatalogHelpers.swift").contains("soundGrades: fileOpsCenter.soundGrades"))
        let view = try SourceTree.appSource(named: "SoundGradeLine.swift")
        #expect(view.contains("store.entry(forDigest: digest)"), "looked up by the file's current digest")
        #expect(view.contains("**Sound quality:** \\(SoundGradeResultStore.line(for: entry.report))"))
        #expect(view.contains(".help(SoundGradeResultStore.help(for: entry))"))
        #expect(!SourceTree.strippingComments(view).contains("sync"), "Sound Sync is not shown in this stage")
    }

    @Test("the kind: a reading verb with its own detail, its log verb and badge, listed with every other kind")
    func kind() {
        let kind = MediaFileOperationKind.checkIssues
        #expect(kind.rawValue == "checkIssues" && kind.logVerb == "check for issues" && kind.badgeText == "Issues")
        #expect(kind.hasDetailView && kind.writesCatalog, "stage 3: one issue_runs commit per checked file")
        #expect(MediaFileOperationKind.all.last == kind)
        #expect(MediaFileOperationKind.catalogWriters.contains(kind))
        #expect(!MediaFileOperationKind.all.contains { $0.rawValue == "gradeSound" }, "the verb it replaced is gone")
    }

    @Test("the verb logs START and OUTCOME through the one sink")
    @MainActor
    func startAndOutcome() async throws {
        let center = MediaFileOperationsCenter()
        _ = await expectingLog(
            .once(.hasPrefix("check for issues: clip.mov \u{2014} issues of 1 file(s)")),
            .once(.hasPrefix("check for issues done: clip.mov \u{2014} No issues found \u{00B7} sound A")),
            .inOrder(.contains("issues of 1 file(s)"), .hasPrefix("check for issues done: "))
        ) {
            let job = center.startIssuesCheck(files: [IssuesCheckJobFixture.file("clip.mov")],
                                              checker: IssuesCheckJobFixture.checker(),
                                              stat: IssuesCheckJobFixture.steadyStat, vouch: IssuesCheckJobFixture.vouched)
            await job?.task?.value
        }
        let dispatch = SourceTree.strippingComments(try SourceTree.appSource(named: "MediaFileOperations+Issues.swift"))
        #expect(dispatch.contains("guard add(job)"), "the Center writes OUTCOME only for a job it was given")
        #expect(dispatch.contains("Self.startSummaryLine(verb: job.kind.logVerb"))
        let job = SourceTree.strippingComments(try SourceTree.appSource(named: "IssuesCheckJob.swift"))
        #expect(job.contains("appLog.write(Self.logLine("), "one line per file through the one sink")
        #expect(!job.contains("print(") && !job.contains("NSLog("))
    }

    @Test("ONE measuring path: the job's probe uses Check Media's header arguments and Sound Grade's decode, and judges nothing itself")
    func oneEngine() throws {
        let probe = SourceTree.strippingComments(try SourceTree.appSource(named: "IssuesProbe.swift"))
        #expect(probe.contains("CheckMediaProbe.headerArgs(input: path)"), "the header probe is Check Media's")
        #expect(probe.components(separatedBy: "SoundGradeProbe.grade(").count == 2, "one decode, Sound Grade's")
        #expect(probe.contains("StructureDetector.run(") && probe.contains("SoundIssueAdapter.run(")
                && probe.contains("CheckMediaIssueAdapter.run("), "the three detectors are Core's")
        for token in ["MediaIssue(", "IssueSeverity", ".broken", ".significant", "severity:"] {
            #expect(!probe.contains(token), "IssuesProbe.swift builds a verdict of its own: \(token)")
        }
        let job = SourceTree.strippingComments(try SourceTree.appSource(named: "IssuesCheckJob.swift"))
        #expect(!job.contains("MediaIssue(") && !job.contains("ffprobe\"") && !job.contains("ProcessRunner.runProcess"))
    }

    @Test("nothing under MediaOps/Issues or MediaOps/SoundGrade writes the catalog, grows VideoScanModel or starts a process of its own")
    func boundaries() throws {
        let issues = SourceTree.appSources.filter { $0.relative.contains("MediaOps/Issues/") }
        #expect(issues.map { ($0.relative as NSString).lastPathComponent }.sorted()
                == ["IssueRunStore.swift", "IssuesCheckJob.swift", "IssuesProbe.swift"])
        let sound = SourceTree.appSources.filter { $0.relative.contains("MediaOps/SoundGrade/") }
        #expect(sound.map { ($0.relative as NSString).lastPathComponent }.sorted()
                == ["SoundGradeProbe.swift", "SoundGradeResultStore.swift"])
        let others = ["MediaFileOperations+Issues.swift", "SoundGradeLine.swift", "IssuesSectionView.swift"].map { name in
            (name, (try? SourceTree.appSource(named: name)) ?? "")
        }
        let sources = (issues + sound).map { (($0.relative as NSString).lastPathComponent,
                                              (try? String(contentsOf: $0.url, encoding: .utf8)) ?? "") } + others
        let forbidden = ["extension VideoScanModel", "VideoScanModel", "commitSideTables", "CatalogCommit.commit",
                         "CatalogStore", "catalogStore", "scheduleSave", "sqlite3", "Process()", "FileManager.default.remove",
                         "trashItem", "FileHandle(forWritingTo", ".write(to:", "GRDB", "IssueStore", "issue_runs\""]
        for (name, text) in sources {
            #expect(!text.isEmpty, "\(name) could not be read")
            let code = SourceTree.strippingComments(text)
            for token in forbidden {
                #expect(!code.contains(token), "\(name) contains \(token)")
            }
        }
    }
}
