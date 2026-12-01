// ArchiveIssuesStandardSensorTests.swift
// SENSOR — one engine, one standard (DECISIONS 2026-11-30, Rick: "the same
// standards, the same checks, the same analysis for any workflow that
// archives"): no file under Archive/ or ArchiveAngel/ decides on issues
// except through ArchiveReadiness's issues standing (the one door,
// Archive/ArchiveReadiness+Issues.swift), and nothing there measures a file
// for issues except through the Check for Issues job — whose engine is
// IssuesProbe.check (IssuesBackgroundSensorTests holds that end).
//
// Reads source only (comments stripped). Synthetic nothing: no media.

import Foundation
import Testing
@testable import VideoScan

@Suite("SENSOR — every path to the archive reads issues through ArchiveReadiness and measures through the one engine")
struct ArchiveIssuesStandardSensorTests {

    static let door = "Archive/ArchiveReadiness+Issues.swift"

    /// Every Swift file under Archive/ and ArchiveAngel/.
    static var archivingSources: [(relative: String, url: URL)] {
        SourceTree.appSources.filter { $0.relative.hasPrefix("Archive/") || $0.relative.hasPrefix("ArchiveAngel/") }
    }

    @Test("ONE STANDARD: only ArchiveReadiness+Issues.swift reads stored issue runs or the list behind them")
    func oneStandard() throws {
        #expect(Self.archivingSources.count > 50, "the folders were found (\(Self.archivingSources.count) files)")
        // What deciding on issues directly would take: the stored runs, the
        // list over them, its severity, the column's cell, the table.
        let tokens = ["IssueList(", "IssueCell(", ".runs(for:", "DetectorRun", "IssueSeverity", "issue_runs",
                      ".knows(", "IssuesSectionModel.currentRuns", "issueStore."]
        var hits: [String] = []
        for source in Self.archivingSources where source.relative != Self.door {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            for token in tokens where code.contains(token) { hits.append("\(source.relative): \(token)") }
        }
        #expect(hits.isEmpty, "decide on issues through ArchiveReadiness.issuesStanding / issuesSection only: \(hits)")
        let door = try SourceTree.appCode(named: Self.door)
        #expect(door.contains("static func issuesStanding(list: IssueList, known: Bool) -> IssuesStanding"), "the one mapping")
        #expect(door.contains("IssuesSectionModel.currentRuns"), "the Inspector's own current list (its report card)")
    }

    @Test("ONE ENGINE: nothing under Archive/ or ArchiveAngel/ measures for issues; Prepare starts the Check for Issues job, as the background pass asks")
    func oneEngine() throws {
        let measuring = ["IssuesProbe.", "SoundGradeProbe", "StructureDetector", "SoundIssueAdapter.", "CheckMediaIssueAdapter",
                         "IssuesCheckJob(", "IssuesBackgroundJob"]
        var hits: [String] = [], starts: [String] = []
        for source in Self.archivingSources {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            for token in measuring where code.contains(token) { hits.append("\(source.relative): \(token)") }
            if code.contains("startIssuesCheck(") { starts.append(source.relative) }
        }
        #expect(hits.isEmpty, "measure through the Check for Issues job (IssuesProbe.check) only: \(hits)")
        #expect(starts == ["ArchiveAngel/Prepare/ArchiveAngelJob+Issues.swift"], "\(starts)")
        let prepare = try SourceTree.appCode(named: "ArchiveAngel/Prepare/ArchiveAngelJob+Issues.swift")
        #expect(prepare.contains("asked: .inBackground"), "Prepare asks as the background pass asks")
        #expect(prepare.contains("ArchiveReadiness.issuesStanding(of: $0, store: store)"), "and reads the answer through the door")
        let job = try SourceTree.appCode(named: "MediaOps/Issues/IssuesCheckJob.swift")
        #expect(job.contains("try await IssuesProbe.check(request, control: control, progress: progress)"), "the one engine")
        #expect(job.contains("policy: policy, asked: asked)"), "the job hands its `asked` to the engine's request")
    }

    @Test("ONE ORDER: both producers of a candidate set (the sweep, Prepare's walk) run the whole-set passes through applySetPasses, never by hand")
    func oneSetPassOrder() throws {
        for name in ["ArchiveAngel/Facade/VideoScanModel+ArchiveAngelSweep.swift", "ArchiveAngel/Prepare/ArchiveAngelJob.swift"] {
            let code = try SourceTree.appCode(named: name)
            #expect(code.contains("ArchiveAngelScorer.applySetPasses("), "\(name) runs the one ordered set pass")
            for token in ["markCleanerCopies(", "applyFamilyAttention(", "markArchivedFootage(", "applyCoverage("] {
                #expect(!code.contains(token), "\(name) calls \(token) by hand: the order is applySetPasses's")
            }
        }
    }

    @Test("the Angel's scorer reads the candidate's standing — never a store, never a file (no I/O in the scorer)")
    func scorerIsPure() throws {
        let scorer = try SourceTree.appCode(named: "ArchiveAngel/Recommend/ArchiveAngelScorer+Issues.swift")
        for token in ["IssueRunStore", "FileManager", "ProcessRunner", "@MainActor", "stat("] {
            #expect(!scorer.contains(token), "ArchiveAngelScorer+Issues.swift contains \(token)")
        }
        #expect(scorer.contains("c.issues"), "it reads the standing the projection carries")
    }
}
