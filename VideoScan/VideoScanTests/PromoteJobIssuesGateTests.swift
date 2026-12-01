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
        #expect(PromoteSoundGateJobTests.lines(r.model, "ISSUES ACKNOWLEDGED").contains {
            $0.contains("broken — let through on your “Archive anyway (I know this file)” tick")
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

    // MARK: Codex #418 — each seen red first

    /// Replace `rec`'s file with other bytes of the same size (a new stamp).
    static func replaceBytes(_ rec: VideoRecord, seed: UInt64) throws -> String {
        _ = try S.writeBlob(at: URL(fileURLWithPath: rec.fullPath), bytes: Int(rec.sizeBytes), seed: seed)
        return try #require(S.sha256(ofFile: rec.fullPath))
    }

    /// One file fingerprinted as A, then replaced by B; runs stored for A or B.
    static func promoteReplaced(_ label: String, seed: UInt64, brokenOn: String) async throws
        -> (job: PromoteToArchiveJob, rec: VideoRecord, sb: MasterArchiveTestSupport.Sandbox, model: VideoScanModel,
            before: ArchiveSnapshot.State) {
        let (sb, model) = try H.setup(label)
        let a = try H.source(sb, model, name: "test_\(label).mov", seed: seed)
        try PromoteSoundGateJobTests.fingerprint(a, computedAt: Date())
        let digestA = try #require(CatalogCommit.digest(of: a))
        let digestB = try Self.replaceBytes(a, seed: seed + 50)
        #expect(digestA != digestB)
        let store = IssueRunStore()
        store.set(Self.brokenRuns, for: brokenOn == "A" ? digestA : digestB)
        let before = ArchiveSnapshot.take(sb)
        let job = try H.job(model, ids: [a.id])
        job.issueRuns = store
        job.start()
        await job.task?.value
        await job.completionTask?.value
        await PromoteSoundGateJobTests.consoleSettled()
        return (job, a, sb, model, before)
    }

    @Test("REFUSED — Codex #418 F1: the file was replaced after its fingerprint by bytes known BROKEN; the gate judges the bytes Promote copies")
    func replacedByBrokenBytesIsRefused() async throws {
        let r = try await Self.promoteReplaced("ig_replaced_broken", seed: 911, brokenOn: "B")
        defer { r.sb.cleanup() }
        _ = try PromoteSoundGateJobTests.expectRefused(r.job, r.rec, code: "issues-unacknowledged", r.sb, r.model, before: r.before)
    }

    @Test("PROMOTED — Codex #418 F1: the OLD bytes were broken, the file was replaced by unchecked bytes; the new bytes do not inherit the refusal")
    func replacedOldBrokenDoesNotBlockNewBytes() async throws {
        let r = try await Self.promoteReplaced("ig_replaced_old", seed: 912, brokenOn: "A")
        defer { r.sb.cleanup() }
        let o = try #require(H.outcome(r.job, r.rec.id))
        #expect(o.kind == .promoted, "\(o.kind) — \(o.detail)")
    }

    @Test("Codex #418 F9: an acknowledged broken file that the SOUND gate then refuses — no line claims it was archived")
    func acknowledgedThenSoundRefusedClaimsNothing() async throws {
        let (sb, model) = try H.setup("ig_ack_silent"); defer { sb.cleanup() }
        let a = try H.source(sb, model, name: "test_ig_ack_silent.mov", seed: 913)
        try PromoteSoundGateJobTests.fingerprint(a, computedAt: Date())
        let store = IssueRunStore()
        store.set(Self.brokenRuns, for: CatalogCommit.digest(of: a))
        let before = ArchiveSnapshot.take(sb)
        let job = try H.job(model, ids: [a.id]) { $0.acknowledgedFlawed = [a.id] }
        job.issueRuns = store
        job.soundMeasure = S.measure(PromoteSoundGateJobTests.silentPair)
        job.start()
        await job.task?.value
        await job.completionTask?.value
        await PromoteSoundGateJobTests.consoleSettled()
        _ = try PromoteSoundGateJobTests.expectRefused(job, a, code: "sound-silent", sb, model, before: before)
        #expect(!model.dashboard.consoleLines.contains { $0.contains("archived as it is") },
                "\(PromoteSoundGateJobTests.lines(model, "ISSUES"))")
    }
}

