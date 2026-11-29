// SoundGradeMenuTests.swift — Analyze ▸ Check Sound Quality (docs/design/
// sound_grade.md §6, §8): which rows the item acts on and when it is enabled
// (plain values, CatalogRowMenuPlan), the menu-level start (records in, ONE
// job out), and the wiring sensors — the menu item, the line under the A/V
// sync line in Media Info and the Inspector, START / OUTCOME in the log, and
// nothing under MediaOps/SoundGrade writing the catalog.
//
// No ffmpeg: the real decode through this door is SoundGradeVerbMediaTests.

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

@MainActor
@Suite("Sound Grade — the row menu item (plan)")
struct SoundGradeMenuPlanTests {
    typealias R = CatalogRowMenuRules

    static func rec(_ stream: StreamType, _ i: Int = 0, state: RowMenuFixture.State = .active) -> VideoRecord {
        let r = RowMenuFixture.record(state, i)
        r.streamTypeRaw = stream.rawValue
        return r
    }

    @Test("the wording: no ellipsis — nothing is asked before the job starts")
    func wording() {
        #expect(CatalogRowMenuText.checkSoundQuality == "Check Sound Quality")
        #expect(CatalogRowMenuText.checkAVSync == "Check A/V Sync\u{2026}", "the A/V sync item is left exactly as it is")
        #expect(CatalogRowMenuText.checkSoundQualityHelp(enabled: true).contains("machine estimate")
                && CatalogRowMenuText.checkSoundQualityHelp(enabled: true).hasSuffix("changes nothing."))
        #expect(CatalogRowMenuText.checkSoundQualityHelp(enabled: false)
                == "No selected file has sound to check: a file needs a sound track and its drive connected.")
    }

    @Test("a live, reachable file with sound is a target; picture-only, unprobed and no-stream files are not")
    func needsSound() {
        for stream in CatalogRowMenuRulesTests.allStreams {
            let targets = R.soundGradeTargets([Self.rec(stream)], reachable: { _ in true })
            #expect(!targets.isEmpty == (stream == .videoAndAudio || stream == .audioOnly), "\(stream)")
        }
    }

    @Test("an unreachable file is not a target; a removed row is not a target")
    func needsLiveAndReachable() {
        let online = Self.rec(.videoAndAudio, 0), offline = Self.rec(.videoAndAudio, 1)
        let targets = R.soundGradeTargets([online, offline], reachable: { $0 == online.fullPath })
        #expect(targets.map(\.id) == [online.id])
        #expect(R.soundGradeTargets([Self.rec(.videoAndAudio, 2, state: .purged)], reachable: { _ in true }).isEmpty)
        #expect(R.soundGradeTargets([], reachable: { _ in true }).isEmpty, "nothing selected: the item is disabled")
    }

    @Test("the whole selection, in selection order — the files with sound, never just the first")
    func wholeSelection() {
        let recs = [Self.rec(.videoOnly, 0), Self.rec(.audioOnly, 1), Self.rec(.videoAndAudio, 2),
                    Self.rec(.noStreams, 3), Self.rec(.videoAndAudio, 4)]
        #expect(R.soundGradeTargets(recs, reachable: { _ in true }).map(\.filename) == ["clip1.mov", "clip2.mov", "clip4.mov"])
    }

    @Test("SCALE: a 100k select-all is one O(selection) pass")
    func scale() {
        let recs = (0..<100_000).map { Self.rec($0 % 4 == 0 ? .videoOnly : .videoAndAudio, $0) }
        let clock = ContinuousClock()
        var n = 0
        let elapsed = clock.measure { n = R.soundGradeTargets(recs, reachable: { _ in true }).count }
        #expect(n == 75_000)
        #expect(elapsed < .seconds(2), "100k rule pass took \(elapsed)")
    }

    @Test("the menu-level start: the records in, ONE job with one item each, keyed by each record's whole-file digest")
    func recordsBecomeOneJob() async throws {
        let center = MediaFileOperationsCenter()
        let a = Self.rec(.videoAndAudio, 0), b = Self.rec(.audioOnly, 1)
        for (i, r) in [a, b].enumerated() {
            r.sizeBytes = 1_000
            r.contentFixity = ContentFixity(digest: SoundGradeFixture.digest(40 + i), byteCount: 1_000,
                                            stamp: FileIdentityStamp(device: 1, inode: 40, size: 1_000, mtimeNs: 0))
        }
        let job = try #require(center.startSoundGrade(records: [a, b]))
        await job.task?.value
        #expect(center.jobs.count == 1 && job.items.count == 2)
        #expect(job.items.map(\.file.recordID) == [a.id, b.id])
        #expect(job.items.map(\.file.digest) == [CatalogCommit.digest(of: a), CatalogCommit.digest(of: b)])
        #expect(job.items.first?.file.digest == SoundGradeFixture.digest(40))
        // Nothing is on disk at /Volumes/T/…: the REAL stat refuses; nothing is read or kept.
        #expect(job.wasRefused && center.soundGrades.isEmpty)
        #expect(job.items.first?.outcome == .refused("clip0.mov is not reachable \u{2014} connect its drive"))
    }
}

@MainActor
@Suite("Sound Grade — the menu-level start names the rows it leaves out", .serialized)
struct SoundGradeMenuLeftOutTests {

    @Test("selected rows the menu's rule leaves out (no sound, not connected) are named in the log, once")
    func leftOutRowsAreLogged() async throws {
        let center = MediaFileOperationsCenter()
        let sounding = SoundGradeMenuPlanTests.rec(.videoAndAudio, 0), mute = SoundGradeMenuPlanTests.rec(.videoOnly, 1)
        let offline = SoundGradeMenuPlanTests.rec(.videoAndAudio, 2)
        let selection = [sounding, mute, offline]
        let targets = CatalogRowMenuRules.soundGradeTargets(selection, reachable: { $0 == sounding.fullPath })
        #expect(targets.map(\.id) == [sounding.id])
        let (job, _) = await expectingLog(
            .once(.hasPrefix("check sound quality: 2 selected file(s) left out \u{2014}"
                             + " 2 with no sound track or not on a connected drive (clip1.mov; clip2.mov)"))
        ) {
            let job = center.startSoundGrade(records: targets, selected: selection)
            await job?.task?.value
            return job
        }
        #expect(job?.items.map(\.file.recordID) == [sounding.id])
    }

    @Test("a start that leaves nothing out writes no such line")
    func nothingLeftOut() async throws {
        let center = MediaFileOperationsCenter()
        let a = SoundGradeMenuPlanTests.rec(.videoAndAudio, 0)
        _ = await expectingLog(.never(.contains("selected file(s) left out"))) {
            let job = center.startSoundGrade(records: [a], selected: [a])
            await job?.task?.value
        }
    }
}

struct SoundGradeWiringSensorTests {

    @Test("Analyze ▸ Check Sound Quality sits under Check A/V Sync…, acts on the plan's targets and starts ONE job")
    func menu() throws {
        let menu = try SourceTree.appSource(named: "CatalogRowContextMenu+FileOps.swift")
        let avSync = try #require(menu.range(of: "Button(CatalogRowMenuText.checkAVSync)"))
        let call = try #require(menu.range(of: "soundQualityItem(activeRecs: activeRecs)"), "the item is not in Analyze ▸")
        let transcribe = try #require(menu.range(of: "transcriptionItems(rec: rec)"))
        #expect(avSync.lowerBound < call.lowerBound && call.lowerBound < transcribe.lowerBound)
        #expect(menu.contains("Button(CatalogRowMenuText.checkSoundQuality)"))
        #expect(menu.contains("CatalogRowMenuRules.soundGradeTargets(activeRecs"))
        #expect(menu.contains(".disabled(targets.isEmpty)"), "no sound: disabled, not hidden")
        #expect(menu.contains(".accessibilityIdentifier(\"catalog.row.checkSoundQuality\")"))
        #expect(menu.components(separatedBy: "startSoundGrade(records: targets, selected: activeRecs)").count == 2,
                "one start, the whole selection — and the selection itself, so the rows left out are named in the log")
        // Check A/V Sync… is exactly as it was.
        #expect(menu.contains("avSyncRequest = AVSyncSheetRequest(recordIDs: activeRecs.map(\\.id))"))
        #expect(menu.contains(".accessibilityIdentifier(\"catalog.row.checkAVSync\")"))
    }

    @Test("Media Info and the Inspector show the one line under the A/V sync line, from the store, by digest")
    func line() throws {
        let inspector = try SourceTree.appSource(named: "InspectorPanel.swift")
        let inspectorSync = try #require(inspector.range(of: "AVSyncTimingLine(store: avSyncResults, digest: contentDigest"))
        let inspectorGrade = try #require(inspector.range(of: "SoundGradeLine(store: soundGrades, digest: contentDigest"))
        #expect(inspectorSync.lowerBound < inspectorGrade.lowerBound)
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
        let kind = MediaFileOperationKind.gradeSound
        #expect(kind.rawValue == "gradeSound" && kind.logVerb == "check sound quality" && kind.badgeText == "Sound Quality")
        #expect(kind.hasDetailView && !kind.writesCatalog)
        #expect(MediaFileOperationKind.all.last == kind)
        #expect(MediaFileOperationKind.notCatalogWriters.contains(kind))
    }

    @Test("the verb logs START and OUTCOME through the one sink")
    @MainActor
    func startAndOutcome() async throws {
        let center = MediaFileOperationsCenter()
        _ = await expectingLog(
            .once(.hasPrefix("check sound quality: clip.mov \u{2014} sound quality of 1 file(s)")),
            .once(.hasPrefix("check sound quality done: clip.mov \u{2014} A: nothing found")),
            .inOrder(.contains("sound quality of 1 file(s)"), .hasPrefix("check sound quality done: "))
        ) {
            let job = center.startSoundGrade(files: [SoundGradeJobFixture.file("clip.mov")],
                                             grader: SoundGradeJobFixture.grader(),
                                             stat: SoundGradeJobFixture.steadyStat, vouch: SoundGradeJobFixture.vouched)
            await job?.task?.value
        }
        let dispatch = SourceTree.strippingComments(try SourceTree.appSource(named: "MediaFileOperations+SoundGrade.swift"))
        #expect(dispatch.contains("guard add(job)"), "the Center writes OUTCOME only for a job it was given")
        #expect(dispatch.contains("Self.startSummaryLine(verb: job.kind.logVerb"))
        let job = SourceTree.strippingComments(try SourceTree.appSource(named: "SoundGradeJob.swift"))
        #expect(job.contains("appLog.write(Self.logLine("), "one line per file through the one sink")
        #expect(!job.contains("print(") && !job.contains("NSLog("))
    }

    @Test("nothing under MediaOps/SoundGrade writes the catalog, grows VideoScanModel or starts a process of its own")
    func boundaries() throws {
        let folder = SourceTree.appSources.filter { $0.relative.contains("MediaOps/SoundGrade/") }
        #expect(folder.map { ($0.relative as NSString).lastPathComponent }.sorted()
                == ["SoundGradeJob.swift", "SoundGradeProbe.swift", "SoundGradeResultStore.swift"])
        let others = ["MediaFileOperations+SoundGrade.swift", "SoundGradeLine.swift"].map { name in
            (name, (try? SourceTree.appSource(named: name)) ?? "")
        }
        let sources = folder.map { (($0.relative as NSString).lastPathComponent,
                                    (try? String(contentsOf: $0.url, encoding: .utf8)) ?? "") } + others
        let forbidden = ["extension VideoScanModel", "VideoScanModel", "commitSideTables", "CatalogCommit.commit",
                         "CatalogStore", "catalogStore", "scheduleSave", "sqlite3", "Process()", "FileManager.default.remove",
                         "trashItem", "FileHandle(forWritingTo", ".write(to:"]
        for (name, text) in sources {
            #expect(!text.isEmpty, "\(name) could not be read")
            let code = SourceTree.strippingComments(text)
            for token in forbidden {
                #expect(!code.contains(token), "\(name) contains \(token)")
            }
        }
    }
}
