// ArchiveIssuesGapsSensorTests.swift
// SENSOR — one Issues standard for every path to the archive
// (DECISIONS 2026-11-30): every caller of the Promote job passes the
// per-file acknowledgement through; the job reads the standing through
// ArchiveReadiness's door and refuses before anything is written; both of
// the Archive Angel's promote UIs show the issues and ask; Show Copies…
// projects the same standing and decides on it.
//
// Reads source only (comments stripped). No media.

import Foundation
import Testing
@testable import VideoScan

@Suite("SENSOR — every Promote caller passes the issues acknowledgement; the Angel and Show Copies read the one standing")
struct ArchiveIssuesGapsSensorTests {

    static let definition = "MediaOps/MediaFileOperations+Promote.swift"

    @Test("every caller of startPromote(plan:) sets the plan's acknowledgedFlawed; the center hands the job its store")
    func everyPromoteCallerPassesTheAcknowledgement() throws {
        var callers: [String] = []
        for source in SourceTree.appSources where source.relative != Self.definition {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            guard code.contains("startPromote(plan:") else { continue }
            callers.append(source.relative)
            #expect(code.contains("acknowledgedFlawed ="), "\(source.relative) starts Promote without passing the acknowledgement")
        }
        #expect(Set(callers) == ["Archive/PromoteToArchiveSheet.swift", "ArchiveAngel/Promote/ArchiveAngelPromoter.swift"],
                "a new caller of the Promote job: it must pass acknowledgedFlawed — \(callers)")
        let center = try SourceTree.appCode(named: Self.definition)
        #expect(center.contains("job.issueRuns = issueRuns"), "the job reads the store the sheet and the Inspector read")
    }

    @Test("the job refuses through ONE gate, before the copy, reading the standing through the door")
    func theJobGate() throws {
        // Codex #418 F1: on the PROVEN bytes — beside the sound gate, after the digest proof.
        let guards = try SourceTree.appCode(named: "Archive/PromoteToArchiveJob+Guards.swift")
        #expect(guards.contains("issuesAcknowledgementRefusal(source: source, provenDigest: digest, model: model)"),
                "the issues gate judges the digest Promote proved")
        let gate = try SourceTree.appCode(named: "Archive/PromoteToArchiveJob+Issues.swift")
        #expect(gate.contains("ArchiveReadiness.issuesStanding(of: source, provenDigest: provenDigest, store:"), "through the one door")
        #expect(gate.contains("plan.acknowledgedFlawed.contains(source.id)"), "per file")
        for token in ["FileManager", "Process(", "ProcessRunner"] {
            #expect(!gate.contains(token), "the gate reads, never touches a file: \(token)")
        }
    }

    @Test("both of the Angel's promote UIs show each row's issues and wait for its tick")
    func angelUIsShowAndAsk() throws {
        for name in ["ArchiveAngel/UI/ArchiveAngelReviewSheet.swift", "ArchiveAngel/UI/ArchiveAngelReadyDisclosure.swift"] {
            let code = try SourceTree.appCode(named: name)
            #expect(code.contains("ArchiveAngelRowIssues(files:"), "\(name) shows each row's files' issues and asks per row")
            #expect(code.contains("archiveAnyway: $plan.entries[idx].archiveAnyway"), "\(name) stores the tick on the plan row")
            #expect(code.contains("ArchiveAngelPromoter.issuesBlockPromote("), "\(name) waits for the tick")
        }
        let rowView = try SourceTree.appCode(named: "ArchiveAngel/UI/ArchiveAngelRowIssues.swift")
        #expect(rowView.contains("PromoteIssueRows(section:"), "the Promote sheet's rows, the same view")
        #expect(rowView.contains("PromoteIssuesAcknowledgeToggle("), "the same tick, per row")
        let sheet = try SourceTree.appCode(named: "Archive/PromoteToArchiveSheet+Readiness.swift")
        #expect(sheet.contains("PromoteIssueRows("), "the Promote sheet shows the same rows")
        let promoter = try SourceTree.appCode(named: "ArchiveAngel/Promote/ArchiveAngelPromoter.swift")
        #expect(promoter.contains("promotePlan.acknowledgedFlawed = Self.acknowledgedFlawed(plan)"))
    }

    @Test("Show Copies… projects ArchiveReadiness's standing and decides on it (no 'damaged' logic of its own)")
    func showCopiesReadsTheDoor() throws {
        let projection = try SourceTree.appCode(named: "ArchiveAngel/Review/ArchiveAngelShowCopies.swift")
        #expect(projection.contains("issues: ArchiveReadiness.issuesStanding(of: r, store: issues)"))
        let facade = try SourceTree.appCode(named: "ArchiveAngel/Facade/ArchiveAngel+ShowCopies.swift")
        #expect(facade.contains("issues: issueRuns"), "the façade hands Show Copies the store the Angel reads")
        let assessor = try SourceTree.appCode(named: "Archive/CopyFamilyAssessor.swift")
        #expect(assessor.contains("isCleaner(than:"), "a flawed copy loses only to a complete, cleaner witness")
        #expect(!assessor.contains("var damaged"), "no 'damaged' judgement of its own")
    }

    @Test("Codex #419 F1: Review opens with the Archive-tab rows' CURRENT batch (their ticks), never a cached copy")
    func reviewOpensWithTheRowsBatch() throws {
        let strip = try SourceTree.appCode(named: "ArchiveAngel/UI/ArchiveAngelStrip.swift")
        #expect(strip.contains("openReview: { reviewRequest = ArchiveAngelReviewRequest.fromDisk($0) }"),
                "the strip opens Review with the batch the disclosure hands over")
        let disclosure = try SourceTree.appCode(named: "ArchiveAngel/UI/ArchiveAngelReadyDisclosure.swift")
        #expect(disclosure.contains("let openReview: (ArchiveAngelPlan) -> Void"))
        #expect(disclosure.contains("openReview(plan)"), "the disclosure hands over its own, current plan")
        // Codex #420 F1: and EVERY way into Review reads plan.json.
        var direct: [String] = []
        for source in SourceTree.appSources where source.relative != "ArchiveAngel/UI/ArchiveAngelReviewSheet.swift" {
            let code = SourceTree.strippingComments(try String(contentsOf: source.url, encoding: .utf8))
            if code.contains("ArchiveAngelReviewRequest(plan:") { direct.append(source.relative) }
        }
        #expect(direct.isEmpty, "open Review through ArchiveAngelReviewRequest.fromDisk: \(direct)")
    }
}

