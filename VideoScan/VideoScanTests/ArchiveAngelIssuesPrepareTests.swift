// ArchiveAngelIssuesPrepareTests.swift
// Archive Angel's Prepare checks its picks' issues with the ONE engine
// before it presents them (DECISIONS 2026-11-30), through the real
// ArchiveAngelJob and the real Check for Issues job (IssuesCheckJob) on a
// sandbox model — the engine itself is the verb's seam with canned answers
// (the real ffprobe / ffmpeg run in IssuesCheckVerbMediaTests).
//
//   LOGIC      a pick nothing has checked is checked (asked as the
//              background pass asks) and its answer is STORED where every
//              check is stored; a flawed only copy is prepared with its
//              issue in words; a flawed pick whose twin checks clean is
//              replaced by the twin and counted "A cleaner copy…"
//   ISOLATION  the store cannot say what is stored → nothing is checked, the
//              pick is prepared as before and says "Not checked for issues —
//              the stored results could not be read"; a tool that fails →
//              the pick stays, "Not checked for issues — structure could not
//              be checked"
//
// Synthetic names and bytes only (tiny placeholder files, never media).

import Combine
import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private typealias F = IssuesStandardFixture

/// A keeper that cannot say what is stored (a catalog whose table could not be read).
@MainActor
private final class UnknownKeeper: IssueRunStoring {
    var isKnown: Bool { false }
    func runs(for digest: String) -> [DetectorRun] { [] }
    func set(_ runs: [DetectorRun], for digest: String) -> String? { "the catalog is not open" }
}

/// Every request the engine was handed.
private final class Asked: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var requests: [IssuesProbe.Request] = []
    func add(_ r: IssuesProbe.Request) { lock.lock(); requests.append(r); lock.unlock() }
    var all: [IssuesProbe.Request] { lock.lock(); defer { lock.unlock() }; return requests }
}

@Suite("Archive Angel — Prepare checks its picks' issues with the one engine before presenting them", .serialized)
@MainActor
struct ArchiveAngelIssuesPrepareTests {

    struct Bench {
        let sb: MasterArchiveTestSupport.Sandbox
        let model: VideoScanModel
        let center: MediaFileOperationsCenter
        let buffer: URL
    }

    private func bench(_ label: String) throws -> Bench {
        let sb = try MasterArchiveTestSupport.makeSandbox(label)
        try FileManager.default.createDirectory(at: sb.archiveVolume, withIntermediateDirectories: true)
        let model = MasterArchiveTestSupport.makeModel(sb)
        model.mediaLedger = MediaLedger(directory: sb.root.appendingPathComponent("ledger", isDirectory: true))
        model.scanTargets = []
        model.previewSweep.stop()
        model.archiveAngel.sweep.stop()
        model.masterArchive = MasterArchiveDesignation(targetPath: sb.archiveVolume.path,
                                                       rootPath: sb.archiveRoot.path, volumeUUID: nil)
        let buffer = sb.root.appendingPathComponent("Buffer", isDirectory: true)
        try FileManager.default.createDirectory(at: buffer, withIntermediateDirectories: true)
        return Bench(sb: sb, model: model, center: MediaFileOperationsCenter(), buffer: buffer)
    }

    /// A placeholder file and the record a scan + Full Hashes would make of it.
    private func record(_ name: String, in b: Bench, digestByte: Character, group: UUID? = nil,
                        stars: Int = 3) throws -> VideoRecord {
        let url = b.sb.sources.appendingPathComponent(name)
        try Data(repeating: UInt8(ascii: "x"), count: 4_096).write(to: url)
        let r = MasterArchiveTestSupport.makeRecord(path: url.path, userDate: "1995", starRating: stars)
        r.durationSeconds = 600
        r.videoCodec = "h264"
        r.audioCodec = "aac"
        r.isPlayable = "Yes"
        r.duplicateGroupID = group
        r.duplicateGroupCount = group == nil ? 0 : 2
        let stamp = try #require(FileIdentityStamp.capture(path: url.path))
        r.contentFixity = ContentFixity(digest: String(repeating: digestByte, count: 64), byteCount: r.sizeBytes, stamp: stamp)
        return r
    }

    /// The engine with canned answers by file name; a name with no answer is clean.
    private func engine(_ asked: Asked, _ answers: [String: [DetectorRun]]) -> IssuesCheckJob.Checker {
        { request, _, progress in
            asked.add(request)
            progress(1)
            let name = (request.path as NSString).lastPathComponent
            return IssuesProbe.Answer(runs: answers[name] ?? [F.run(), F.run(IssueDetectors.sound)])
        }
    }

    private func run(_ b: Bench, count: Int = 1, explicit: [UUID]?, checker: @escaping IssuesCheckJob.Checker) async -> ArchiveAngelJob {
        let job = ArchiveAngelJob(model: b.model, center: b.center, count: count, makeLossless: false,
                                  bufferRoot: b.buffer, explicitRecordIDs: explicit)
        job.issuesCheckSeams = (checker, AVSyncJob.realStat, AVSyncJob.realVouch)
        job.provesBalancedCopiesOverride = false
        job.start()
        await job.task?.value
        return job
    }

    @Test("LOGIC: a pick nothing has checked is checked (background flag) and stored; a flawed only copy is prepared with its issue in words",
          .timeLimit(.minutes(3)))
    func flawedOnlyCopyIsCheckedAndSaysSo() async throws {
        let b = try bench("angel_issues_only"); defer { b.sb.cleanup() }
        let rec = try record("only_copy.mov", in: b, digestByte: "a")
        b.model.records = [rec]
        let asked = Asked()
        let flawed = [F.run(IssueDetectors.sound, [F.issue(.significant, F.oneSided, fix: "Balance Audio")])]
        let job = await run(b, explicit: [rec.id], checker: engine(asked, ["only_copy.mov": flawed]))
        #expect(asked.all.count == 1)
        #expect(asked.all.first?.asked == .inBackground, "asked as the background pass asks")
        #expect(b.center.issueRuns.runs(for: CatalogCommit.digest(of: rec)) == flawed, "stored where every check is stored")
        let entry = try #require(job.plan.entries.first { $0.id == rec.id }, "\(job.plan.log.suffix(6))")
        #expect(entry.evidence.map(\.line).contains("Only copy, and flawed: \(F.oneSided); archive as it is, or Balance Audio first · preliminary"),
                "\(entry.evidence.map(\.line))")
        #expect(!entry.evidence.contains { $0.line.hasPrefix("Not checked for issues") })
    }

    @Test("LOGIC: the walk's pick checks flawed and its byte twin checks clean → the twin is prepared, the flawed one counted 'A cleaner copy…'",
          .timeLimit(.minutes(3)))
    func flawedPickYieldsToCleanTwin() async throws {
        let b = try bench("angel_issues_twin"); defer { b.sb.cleanup() }
        let g = UUID()
        let starred = try record("starred.mov", in: b, digestByte: "b", group: g, stars: 3)
        starred.confirmedByUserPeople = []
        let twin = try record("twin.mov", in: b, digestByte: "c", group: g, stars: 2)
        b.model.records = [starred, twin]
        let asked = Asked()
        let job = await run(b, explicit: nil, checker: engine(asked, ["starred.mov": [F.run([F.issue(.broken, F.broken)])]]))
        let names = asked.all.map { ($0.path as NSString).lastPathComponent }
        #expect(Set(names) == ["starred.mov", "twin.mov"], "each pick checked once: \(names)")
        #expect(job.plan.entries.map(\.filename) == ["twin.mov"], "\(job.plan.log.suffix(8))")
        #expect(job.plan.rejected[ArchiveAngelRejection.cleanerCopyExists.rawValue] == 1, "\(job.plan.rejected)")
    }

    @Test("ISOLATION: the store cannot say what is stored → nothing is checked, the pick is prepared as before and says why",
          .timeLimit(.minutes(3)))
    func unknownStoreNeverBlocks() async throws {
        let b = try bench("angel_issues_unknown"); defer { b.sb.cleanup() }
        b.center.issueRuns.adopt(keeper: UnknownKeeper(), changes: Empty().eraseToAnyPublisher())
        let rec = try record("unknown.mov", in: b, digestByte: "d")
        b.model.records = [rec]
        let asked = Asked()
        let job = await run(b, explicit: [rec.id], checker: engine(asked, [:]))
        #expect(asked.all.isEmpty, "no check whose answer cannot be known")
        let entry = try #require(job.plan.entries.first { $0.id == rec.id }, "never rejected for unknown issues")
        #expect(entry.evidence.map(\.line).contains("Not checked for issues — the stored results could not be read"))
    }

    @Test("ISOLATION: the tool fails → the pick stays and says it was not checked for issues", .timeLimit(.minutes(3)))
    func toolFailureNeverBlocks() async throws {
        let b = try bench("angel_issues_tool"); defer { b.sb.cleanup() }
        let rec = try record("tool.mov", in: b, digestByte: "e")
        b.model.records = [rec]
        let asked = Asked()
        let failed = [F.run(outcome: .failed(reason: "ffprobe not found")),
                      F.run(IssueDetectors.sound, outcome: .failed(reason: "the file's header could not be read"))]
        let job = await run(b, explicit: [rec.id], checker: engine(asked, ["tool.mov": failed]))
        #expect(asked.all.count == 1)
        let entry = try #require(job.plan.entries.first { $0.id == rec.id }, "a tool failure is never a verdict")
        #expect(entry.evidence.map(\.line).contains("Not checked for issues — sound, structure could not be checked"),
                "\(entry.evidence.map(\.line))")
    }
}
