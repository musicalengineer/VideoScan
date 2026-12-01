// PromoteJobIssuesGateTests.swift
// One Issues standard for every path to the archive (DECISIONS 2026-11-30),
// AT THE JOB: the real PromoteToArchiveJob against a sandbox archive refuses
// a significant or broken file that arrives without its per-file "Archive
// anyway (I know this file)" — whoever built the plan — before anything is
// written, and promotes it when acknowledged; not checked, an unreadable
// store, a check that could not be made and minor issues are never refused.
// The sound measurement is canned (PromoteIntegrityHarness), as in
// PromoteSoundGateJobTests. Sandbox only (`test_*`), never /Volumes or App Support.
//
// RED before the gate (2026-11-30): the two flawed cases promoted / logged
// nothing; the sheet-tick table returned nothing.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

private typealias F = IssuesStandardFixture
private typealias H = PromoteIntegrityHarness
private typealias S = MasterArchiveTestSupport

// MARK: - 5. The Promote job

@Suite("Issues gaps — the Promote JOB refuses a flawed file nobody acknowledged; unknown never blocks", .serialized)
@MainActor
struct PromoteJobIssuesGateTests {

    static let brokenSentence = "The movie header is missing: the file cannot be opened"

    /// One file with a current fingerprint, its stored runs, one job run to the end.
    static func promote(_ label: String, seed: UInt64, runs: [DetectorRun]?, acknowledged: Bool,
                        storeGiven: Bool = true) async throws
        -> (job: PromoteToArchiveJob, rec: VideoRecord, sb: MasterArchiveTestSupport.Sandbox, model: VideoScanModel, before: ArchiveSnapshot.State) {
        let (sb, model) = try H.setup(label)
        let a = try H.source(sb, model, name: "test_\(label).mov", seed: seed)
        try PromoteSoundGateJobTests.fingerprint(a, computedAt: Date())
        let store = IssueRunStore()
        if let runs { store.set(runs, for: CatalogCommit.digest(of: a)) }
        let before = ArchiveSnapshot.take(sb)
        let job = try H.job(model, ids: [a.id]) { if acknowledged { $0.acknowledgedFlawed = [a.id] } }
        if storeGiven { job.issueRuns = store }
        job.start()
        await job.task?.value
        await job.completionTask?.value
        await PromoteSoundGateJobTests.consoleSettled()
        return (job, a, sb, model, before)
    }

    static var brokenRuns: [DetectorRun] {
        [F.run([F.issue(.broken, brokenSentence, fix: "Rebuild the movie")]), F.run(IssueDetectors.sound)]
    }

    @Test("REFUSED: a broken file with no acknowledgement — the words carry the stored sentence, the fix and the tick's name; nothing is written")
    func flawedWithoutAcknowledgementIsRefused() async throws {
        let r = try await Self.promote("ig_refused", seed: 901, runs: Self.brokenRuns, acknowledged: false)
        defer { r.sb.cleanup() }
        let o = try PromoteSoundGateJobTests.expectRefused(r.job, r.rec, code: "issues-unacknowledged", r.sb, r.model, before: r.before)
        #expect(o.detail.contains(Self.brokenSentence), "\(o.detail)")
        #expect(o.detail.contains("Archive anyway (I know this file)"), "\(o.detail)")
        #expect(o.detail.contains("Rebuild the movie"), "\(o.detail)")
        #expect(PromoteSoundGateJobTests.lines(r.model, "refused [issues-unacknowledged]").allSatisfy { !$0.contains("test_ig_refused") },
                "the persistent line names no file")
    }

    @Test("PROMOTED: the same broken file, acknowledged per file — and its OUTCOME line says it was archived as it is")
    func flawedAcknowledgedIsPromoted() async throws {
        let r = try await Self.promote("ig_acked", seed: 902, runs: Self.brokenRuns, acknowledged: true)
        defer { r.sb.cleanup() }
        let o = try #require(H.outcome(r.job, r.rec.id))
        #expect(o.kind == .promoted, "\(o.kind) — \(o.detail)")
        #expect(r.model.masterArchiveCopy(of: r.rec) != nil)
        #expect(PromoteSoundGateJobTests.lines(r.model, "ISSUES OUTCOME").contains {
            $0.contains("broken, acknowledged — archived as it is on your “Archive anyway (I know this file)” tick")
        }, "\(PromoteSoundGateJobTests.lines(r.model, "ISSUES"))")
    }

    @Test("ISOLATION: not checked, a store that could not read, a check that could not be made, minor issues — all PROMOTED without any tick")
    func unknownNeverBlocks() async throws {
        let cases: [(String, UInt64, [DetectorRun]?, Bool)] = [
            ("ig_notchecked", 903, nil, true),
            ("ig_nostore", 904, Self.brokenRuns, false),     // no store handed over: the job reads the (unloaded) keeper — unknown
            ("ig_couldnot", 905, [F.run(IssueDetectors.structure, outcome: .failed(reason: "the drive did not answer"))], true),
            ("ig_minor", 906, [F.run([F.issue(.minor, F.minorA)]), F.run(IssueDetectors.sound)], true),
        ]
        for (label, seed, runs, storeGiven) in cases {
            let r = try await Self.promote(label, seed: seed, runs: runs, acknowledged: false, storeGiven: storeGiven)
            defer { r.sb.cleanup() }
            let o = try #require(H.outcome(r.job, r.rec.id))
            #expect(o.kind == .promoted, "\(label): \(o.kind) — \(o.detail)")
        }
    }

    @Test("LOGIC: the sheet's one tick acknowledges each flawed file it lists, by id; no tick, nothing")
    func sheetTickIsPerFile() {
        let a = UUID(), b = UUID(), c = UUID()
        let issues = PromoteIssues(byRecord: [
            a: .init(standing: F.flawedBroken, section: IssuesSectionModel(list: IssueList(runs: []), storedKnown: true)),
            b: .init(standing: F.minor, section: IssuesSectionModel(list: IssueList(runs: []), storedKnown: true)),
            c: .init(standing: .notChecked, section: IssuesSectionModel(list: IssueList(runs: []), storedKnown: true)),
        ])
        #expect(issues.acknowledgement(tick: true) == [a])
        #expect(issues.acknowledgement(tick: false).isEmpty)
        #expect(issues.unacknowledgedFlawed(among: [c, b, a], acknowledged: []) == [a])
        #expect(issues.unacknowledgedFlawed(among: [c, b, a], acknowledged: [a]).isEmpty)
    }
}
