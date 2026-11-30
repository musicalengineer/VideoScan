// IssuesBackgroundMediaTests.swift — Issues stage 4, the media matrix
// through the REAL background pass (docs/design/issues.md §9 stage 4): real
// ffprobe and ffmpeg, the real stat and stamp check, the real IssueStore on
// a sandbox catalog.sqlite — and what the Catalog column then shows.
//
// Media matrix: SoundFaultMatrix's five containers (mov/prores+pcm,
// mp4/h264+aac, mkv/ffv1+pcm, mxf, avi), a healthy programme in each; the
// "clipped" fault; a picture with no sound track; an audio-only file
// (structure only, never decoded — Rick 2026-11-30); a file with no movie
// header; and a byte copy (one content, read once). Nothing of Rick's is
// read; the pass writes nothing beside the files (checked).

import Combine
import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

@MainActor
@Suite("Issues in the background — real ffmpeg (media matrix)", .serialized, .scratchCleanup)
struct IssuesBackgroundMediaTests {
    typealias M = SoundFaultMatrix

    private static func cell(_ views: IssueRunStore, _ rec: VideoRecord) -> CatalogIssuesCellModel {
        // The production path: what the table's cell builds for this row.
        CatalogIssuesCellModel(store: views, digest: CatalogCommit.digest(of: rec), card: rec.mediaReportCard, fileSizeBytes: rec.sizeBytes)
    }

    @Test("Rick 2026-11-30, in the engine itself: asked in the background, an audio-only file's sound is NOT decoded (no ffmpeg progress); asked by hand it is",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func theEngineDoesNotDecodeAudioOnlyInTheBackground() async throws {
        let dir = try TestScratch.unique("test_issues_bg_engine_")
        let wav = dir.appendingPathComponent("test_issues_bg_engine_audio_only.wav").path
        try CleanupTestMedia.runFFmpeg(
            ["-f", "lavfi", "-i", "aevalsrc=\(SoundGradeReview2TruthTests.left)|\(SoundGradeReview2TruthTests.right):s=48000:d=20",
             "-c:a", "pcm_s16le"], output: wav)
        let size = try #require(((try FileManager.default.attributesOfItem(atPath: wav))[.size] as? NSNumber)?.int64Value)
        // A decode reports fractions; the header probe alone reports one bare "alive" (nil).
        let background = FractionLog()
        let quiet = try await IssuesProbe.check(IssuesProbe.Request(path: wav, fileSizeBytes: size, card: nil, asked: .inBackground),
                                                progress: { background.add($0) })
        #expect(background.fractions.isEmpty, "the sound was decoded in the background: \(background.fractions.count) progress fractions")
        #expect(quiet.sound == nil && !quiet.driveDidNotAnswer)
        #expect(quiet.runs.first { $0.detector == "sound" }?.outcome == .notApplicable(reason: "audio-only: structure check only"))
        #expect(quiet.runs.first { $0.detector == "structure" }?.outcome == .looked)
        let byHand = FractionLog()
        let graded = try await IssuesProbe.check(IssuesProbe.Request(path: wav, fileSizeBytes: size, card: nil),
                                                 progress: { byHand.add($0) })
        #expect(!byHand.fractions.isEmpty && graded.sound != nil)
        #expect(graded.runs.first { $0.detector == "sound" }?.outcome == .looked)
        // A header-only call (the pass's first round) on a movie: structure alone, no decode, no sound run.
        let movie = try SoundFaultMatrix.generate(SoundGradeProbeTests.healthy, .mov, into: dir)
        let movieSize = try #require(((try FileManager.default.attributesOfItem(atPath: movie))[.size] as? NSNumber)?.int64Value)
        let header = FractionLog()
        let first = try await IssuesProbe.check(IssuesProbe.Request(path: movie, fileSizeBytes: movieSize, card: nil,
                                                                    asked: .inBackground, listens: false),
                                                progress: { header.add($0) })
        #expect(header.fractions.isEmpty && first.runs.map(\.detector) == ["structure"] && first.sound == nil)
    }

    @Test("the real pass over every container, a clipped file, a picture with no sound, an audio-only file, a file with no header and a byte copy — the stored runs, the column, and a relaunch",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(6)))
    func theMatrix() async throws {
        let scene = try CutoverScene.make("issues_bg_media"); defer { scene.cleanup() }
        try await scene.launchOnSQLite()
        try #require(scene.model.catalogCutover.isSQLiteAuthority)
        let dir = try TestScratch.unique("test_issues_bg_")
        let record = IssuesCheckVerbMediaTests.record

        var healthy: [VideoRecord] = []
        for container in M.Container.allCases {
            healthy.append(try record(try M.generate(SoundGradeProbeTests.healthy, container, into: dir), .videoAndAudio))
        }
        let clippedFault = try #require(M.faults.first { $0.name == "clipped" })
        let clipped = try record(try M.generate(clippedFault, .mov, into: dir), .videoAndAudio)
        let mute = try #require(M.faults.first { $0.name == "no sound track" })
        let noSound = try record(try M.generate(mute, .mov, into: dir), .videoOnly)
        let wav = dir.appendingPathComponent("test_issues_bg_audio_only.wav").path
        try CleanupTestMedia.runFFmpeg(
            ["-f", "lavfi", "-i", "aevalsrc=\(SoundGradeReview2TruthTests.left)|\(SoundGradeReview2TruthTests.right):s=48000:d=20",
             "-c:a", "pcm_s16le"], output: wav)
        let audioOnly = try record(wav, .audioOnly)
        // No movie header: an mp4 written by ffmpeg keeps its header (moov) last.
        let whole = try #require(healthy.first { $0.filename.hasSuffix(".mp4") })
        let cutURL = dir.appendingPathComponent("test_issues_bg_no_header.mp4")
        let bytes = try Data(contentsOf: URL(fileURLWithPath: whole.fullPath), options: .mappedIfSafe)
        try bytes.prefix(bytes.count / 2).write(to: cutURL)
        let noHeader = try record(cutURL.path, .videoAndAudio)
        // A byte copy of one healthy file: the same content under another name.
        let twinURL = dir.appendingPathComponent("test_issues_bg_twin.mov")
        let original = try #require(healthy.first { $0.filename.hasSuffix(".mov") })
        try FileManager.default.copyItem(atPath: original.fullPath, toPath: twinURL.path)
        let twin = try record(twinURL.path, .videoAndAudio)
        #expect(CatalogCommit.digest(of: twin) == CatalogCommit.digest(of: original))

        let mine = healthy + [clipped, noSound, audioOnly, noHeader, twin]
        scene.model.records.append(contentsOf: mine)
        #expect(scene.model.saveCatalogNow(), "the new rows' contents are in catalog.sqlite")
        let views = IssueRunStore()
        views.adopt(keeper: scene.model.issueStore, changes: scene.model.issueStore.changes)
        views.follow(rows: scene.model.issueStore.rowChanges,
                     stored: { [model = scene.model] in model.issueStore.storedDigests }, sortKeys: IssueSortKeyBoard())
        #expect(await scene.model.issueStore.load() == nil)
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let hashesBefore = mine.map { MFOVerbHarness.sha256($0.fullPath) }
        let contents = Set(mine.compactMap(CatalogCommit.digest(of:))).count
        #expect(contents == mine.count - 1, "the twin shares its original's content")

        // The REAL pass: the engine, the stat, the stamp check and the tools check are production's.
        let job = IssuesBackgroundJob(store: scene.model.issueStore, records: { [model = scene.model] in model.records })
        var lines: [String] = []
        job.note = { lines.append($0) }
        job.start()
        await job.task?.value
        guard case .finished(let summary) = job.state else { Issue.record("expected finished: \(job.state) — \(job.problems)"); return }
        // The fixture's own rows live on a volume that is not mounted: skipped, never an attempt.
        #expect(job.totals.planned == contents + job.totals.driveNotConnected, "\(summary)")
        #expect(job.totals.checked == contents && job.totals.failed == 0 && job.totals.notStored == 0, "\(summary) — \(job.problems)")
        #expect(job.headerReads == contents, "one header probe a content: the twin is not read")
        #expect(job.soundReads == contents - 2, "no second read for the audio-only file or the file with no header")
        #expect(lines.first?.hasPrefix("START \u{2014} ") == true && lines.last?.hasPrefix("OUTCOME \u{2014} ") == true)

        for rec in healthy + [twin] {
            let list = views.list(for: CatalogCommit.digest(of: rec))
            #expect(list.issues.isEmpty && list.headline == "No issues found", "\(rec.filename): \(list.issues.map(\.issue.sentence))")
            #expect(list.summary(of: "sound") == "A", "\(rec.filename)")
            #expect(list.checkedLine == "Checked: sound (v2), structure (v2). Not checked: picture.", "\(rec.filename)")
            #expect(Self.cell(views, rec) == CatalogIssuesCellModel(dot: .grey, text: "", help: "No issues found (preliminary)"), "\(rec.filename)")
        }
        let clippedList = views.list(for: CatalogCommit.digest(of: clipped))
        let finding = try #require(clippedList.issues.first { $0.issue.kind == "sound.clipping" },
                                   "\(clippedList.issues.map(\.issue.sentence))")
        // TRUTH: the stored issue is what a fresh measurement of the same bytes says.
        let fresh = try await SoundGradeProbe.grade(path: clipped.fullPath).get()
        #expect(finding.issue.sentence == fresh.quality.findings.first { $0.kind == .clipping }?.sentence)
        let clippedCell = Self.cell(views, clipped)
        #expect(clippedCell.dot == .yellow || clippedCell.dot == .orange)
        #expect(clippedCell.text == String(clippedList.count) && clippedCell.help.hasPrefix(clippedList.headline))

        let mutedList = views.list(for: CatalogCommit.digest(of: noSound))
        #expect(mutedList.checkedLine == "Checked: structure (v2). Not applicable: sound (video only: no sound track). Not checked: picture.")
        #expect(Self.cell(views, noSound).dot == .grey)

        let audioList = views.list(for: CatalogCommit.digest(of: audioOnly))
        #expect(audioList.checkedLine == "Checked: structure (v2). Not applicable: sound (audio-only: structure check only)."
                + " Not checked: picture.", "\(audioList.checkedLine)")
        #expect(audioList.summary(of: "sound") == nil, "never graded in the background")

        let headerless = views.list(for: CatalogCommit.digest(of: noHeader))
        #expect(headerless.issues.map(\.issue.kind) == ["structure.noMovieHeader"] && headerless.worst == .broken)
        #expect(Self.cell(views, noHeader).dot == .red && Self.cell(views, noHeader).text == "1")
        #expect(views.sortKeys.key(for: CatalogCommit.digest(of: noHeader)) < views.sortKeys.key(for: CatalogCommit.digest(of: clipped)))
        #expect(views.sortKeys.key(for: CatalogCommit.digest(of: clipped)) < views.sortKeys.key(for: CatalogCommit.digest(of: original)))

        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == filesBefore,
                "the pass writes nothing beside the files it reads")
        #expect(mine.map { MFOVerbHarness.sha256($0.fullPath) } == hashesBefore, "the media is read, never changed")

        // A second pass reads nothing; a relaunch shows the same column without re-analysis.
        let again = IssuesBackgroundJob(store: scene.model.issueStore, records: { [model = scene.model] in model.records })
        again.start()
        await again.task?.value
        #expect(again.headerReads == 0 && again.soundReads == 0 && again.totals.alreadyCurrent == contents)
        let cells = mine.map { Self.cell(views, $0) }
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
        let relaunched = VideoScanModel(logDirectory: scene.sandbox.logs)
        relaunched.catalogStore = CatalogStore(directory: scene.sandbox.catalogDir)
        relaunched.mediaLedger = MediaLedger(directory: scene.sandbox.root.appendingPathComponent("ledger", isDirectory: true))
        relaunched.records = relaunched.loadCatalogAtLaunch()
        let freshViews = IssueRunStore()
        freshViews.adopt(keeper: relaunched.issueStore, changes: relaunched.issueStore.changes)
        #expect(await relaunched.issueStore.load() == nil)
        let reloaded = mine.compactMap { rec in relaunched.records.first { $0.id == rec.id } }
        #expect(reloaded.count == mine.count)
        #expect(reloaded.map { Self.cell(freshViews, $0) } == cells, "the column after a relaunch is the column before it")
        if let committer = relaunched.catalogCutover.committer { await committer.repository.close() }
    }
}

/// The fractions a read reported (nil = "alive", not a fraction).
private final class FractionLog: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var seen: [Double] = []
    func add(_ fraction: Double?) {
        guard let fraction else { return }
        lock.lock(); seen.append(fraction); lock.unlock()
    }
    var fractions: [Double] { lock.lock(); defer { lock.unlock() }; return seen }
}
