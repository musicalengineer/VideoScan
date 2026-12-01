// PromoteIssuesTests.swift
// Promote shows a file's issues before it writes (DECISIONS 2026-11-30),
// through ArchiveReadiness's ONE standing and the Inspector's rows; a
// significant or broken file asks for the sheet's existing "Archive anyway
// (I know this file)" tick — not checked and unknown never block. The
// Promote JOB enforces the same per file (PromoteJobIssuesGateTests); its
// sound gate is unchanged.
//
//   LOGIC      the block table (un-probeable × flawed × tick)
//   TRUTH      the rows are the stored sentences, colours and "preliminary"
//   ISOLATION  no store / an unknown store / no fingerprint → no block
//
// Synthetic names only; records in memory, no file is read.

import Combine
import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private typealias F = IssuesStandardFixture

@MainActor
private final class UnknownKeeper: IssueRunStoring {
    var isKnown: Bool { false }
    func runs(for digest: String) -> [DetectorRun] { [] }
    func set(_ runs: [DetectorRun], for digest: String) -> String? { "the catalog is not open" }
}

@Suite("Promote — the sheet shows each file's issues and asks 'I know this file' for a flawed one")
@MainActor
struct PromoteIssuesTests {

    private func record(_ name: String, digest: Character?) -> VideoRecord {
        let r = VideoRecord()
        r.filename = name
        r.fullPath = "/Volumes/Test/\(name)"
        r.sizeBytes = 1_000
        r.streamTypeRaw = StreamType.videoAndAudio.rawValue
        if let digest {
            let stamp = FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 1)
            r.contentFixity = ContentFixity(digest: String(repeating: digest, count: 64), byteCount: 1_000, stamp: stamp)
        }
        return r
    }

    private func plan(_ records: [VideoRecord]) -> ArchivePromotePlan {
        ArchivePromotePlan(rootPath: "/Volumes/Archive", entries: records.map {
            .init(recordID: $0.id, filename: $0.filename, sizeBytes: $0.sizeBytes, folder: "1990s/1995",
                  dateHint: .unknown, lowConfidenceDate: false, readiness: ArchiveReadiness.assess(record: $0))
        }, skipped: [], totalBytes: 0, freeBytesAtRoot: nil)
    }

    @Test("LOGIC: the tick is asked for an un-probeable or a flawed file, and the tick answers both; nothing else blocks")
    func blockTable() {
        #expect(!PromoteIssues.blocks(unprobeable: 0, flawed: 0, acknowledged: false))
        #expect(PromoteIssues.blocks(unprobeable: 1, flawed: 0, acknowledged: false))
        #expect(PromoteIssues.blocks(unprobeable: 0, flawed: 1, acknowledged: false))
        #expect(!PromoteIssues.blocks(unprobeable: 0, flawed: 1, acknowledged: true))
        #expect(!PromoteIssues.blocks(unprobeable: 2, flawed: 3, acknowledged: true))
        #expect(PromoteIssues.acknowledgementHelp(unprobeable: 0, flawed: 2).contains("2 file(s) have a significant or broken issue"))
    }

    @Test("TRUTH: a flawed file's rows are its stored sentences, coloured by severity, marked preliminary; a minor file shows, never blocks")
    func rowsAndCounts() {
        let store = IssueRunStore()
        let flawed = record("flawed.mov", digest: "a"), minor = record("minor.mov", digest: "b"), clean = record("clean.mov", digest: "c")
        store.set([F.run(IssueDetectors.sound, [F.issue(.significant, F.oneSided, fix: "Balance Audio"), F.issue(.minor, F.minorA)])],
                  for: CatalogCommit.digest(of: flawed))
        store.set([F.run([F.issue(.minor, F.minorB)])], for: CatalogCommit.digest(of: minor))
        store.set([F.run()], for: CatalogCommit.digest(of: clean))
        let all = [flawed, minor, clean]
        let issues = PromoteIssues(plan: plan(all), store: store, record: { id in all.first { $0.id == id } })
        #expect(issues.flawedCount == 1)
        #expect(issues.minorCount == 1)
        let rows = issues.byRecord[flawed.id]?.section.rows ?? []
        #expect(rows.map(\.text) == [F.oneSided, F.minorA])
        #expect(rows.map { IssuesSectionModel.colorName($0.severity) } == ["orange", "yellow"])
        #expect(issues.byRecord[flawed.id]?.section.isPreliminary == true)
        #expect(issues.byRecord[clean.id]?.section.rows.isEmpty == true)
        #expect(PromoteIssues.blocks(unprobeable: 0, flawed: issues.flawedCount, acknowledged: false))
    }

    @Test("ISOLATION: no store, an unknown store, no fingerprint, nothing checked → never blocks")
    func unknownNeverBlocks() {
        let unchecked = record("unchecked.mov", digest: "d"), noDigest = record("nodigest.mov", digest: nil)
        let all = [unchecked, noDigest]
        let p = plan(all)
        let find = { (id: UUID) in all.first { $0.id == id } }
        #expect(PromoteIssues(plan: p, store: nil, record: find).flawedCount == 0)
        #expect(PromoteIssues(plan: p, store: IssueRunStore(), record: find).flawedCount == 0)
        let unknown = IssueRunStore()
        unknown.adopt(keeper: UnknownKeeper(), changes: Empty().eraseToAnyPublisher())
        let issues = PromoteIssues(plan: p, store: unknown, record: find)
        #expect(issues.flawedCount == 0)
        #expect(issues.byRecord[unchecked.id]?.standing == .unknown)
        #expect(issues.byRecord[unchecked.id]?.section.headline == IssuesSectionModel.unknownHeadline)
    }
}
