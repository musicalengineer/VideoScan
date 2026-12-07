// IssuesReviewTests.swift — the first review of Issues stage 2
// (2026-11-30), one test per finding, each seen red before its fix.
//
//   1  a tool's own trouble ("Cannot allocate memory") was read as the
//      file's refusal → a red "Could not be read"
//   2  a non-zero exit with no words left the file tallied as checked
//   3  a report card's sentence could carry a path into an issue
//   4  a folder NAMED like a drive complaint hid a truly broken file
//   6  a stored checkMedia run could be older than the card shown below it
//   7  yellow TEXT is unreadable on a light background: a dot a row
//   8  "N checked:" counted files that were refused or failed
// (Finding 5 — the headline when a detector failed — is Core's:
// IssuesListTests.)

import Foundation
import Testing
@_spi(Testing) import VideoScanCore
@testable import VideoScan

struct IssuesReviewFindingsTests {
    typealias J = IssuesCheckJobFixture
    typealias F = SoundGradeFixture
    typealias P = IssuesProbeRulesTests

    @Test("1: ffprobe's own trouble is a tool failure, never the file's refusal — no issue, no colour", arguments: [
        "Cannot allocate memory", "/Volumes/Synthetic/a.mov: Too many open files", "pipe:: Bad file descriptor",
        "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x1] error reading header", "something nobody has seen before",
    ])
    func toolTroubleIsNotARefusal(stderr: String) {
        let header = IssuesProbe.classify(P.result(stderr: stderr + "\n", exit: 1))
        guard case .toolFailed(let reason) = header else { Issue.record("\(stderr) → \(header)"); return }
        #expect(!reason.contains("/") && !reason.contains("0x"), "no path or pointer in a reason: \(reason)")
        let answer = J.answer(header: header)
        #expect(answer.runs[0].detector == "structure" && answer.runs[0].issues.isEmpty)
        #expect(IssueList(runs: answer.runs).worst == nil && IssueList(runs: answer.runs).issues.isEmpty)
    }

    @Test("1: only words that blame the file's CONTENTS are a refusal (the one classifier Verify uses)", arguments: [
        "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x1] moov atom not found", "/Volumes/Synthetic/a.avi: Invalid data found when processing input",
        "[matroska @ 0x1] Could not find codec parameters for stream 0", "/Volumes/Synthetic/a.mkv: End of file",
    ])
    func contentComplaintsAreRefusals(stderr: String) {
        #expect(IssuesProbe.classify(P.result(stderr: stderr + "\n", exit: 1)) == .refused(exitStatus: 1, stderr: stderr + "\n"))
        #expect(VerifyVideoRules.stderrBlamesContent(stderr, wasLossy: false))
    }

    @Test("2: a non-zero exit with no words fails the WHOLE file — it is not tallied as checked with 'Not applicable: sound'")
    func silentExitFailsTheFile() {
        for stderr in ["", "\n", "   \n"] {
            let header = IssuesProbe.classify(P.result(stderr: stderr, exit: 1))
            #expect(header == .toolFailed(reason: "ffprobe exited 1 and gave no reason"))
            let runs = J.answer(header: header).runs
            #expect(IssuesCheckJob.everyDetectorFailed(runs) != nil)
            #expect(!IssueList(runs: runs).checkedLine.contains("Not applicable: sound"))
            #expect(IssueList(runs: runs).headline == "Could not be checked")
        }
    }

    @Test("3: no issue sentence ever holds a path — not from a report card's own words, not from the structure detector")
    func noPathInASentence() {
        let stderr = "/Volumes/Synthetic/1998 Christmas/clip.mkv: End of file\n"
        // Since 2026-12-07 (Codex #547 r3 #2) the reason is read with the path
        // removed, so a NEW card no longer carries one; a card stored before
        // that still does, and the adapter must not show it.
        #expect(VerifyVideoRules.unopenableDetail(fromProbeStderr: stderr, wasLossy: false) == "End of file")
        let detail = "/Volumes/Synthetic/1998 Christmas/clip.mkv: End of file"
        let card = CheckMediaRules.unopenableCard(detail: detail, sizeBytes: 1_000, at: F.when)
        #expect(card.checks.contains { $0.sentence.contains("/Volumes/") }, "the stored card really does carry the path (the finding)")
        let run = CheckMediaIssueAdapter.run(card, fileSizeBytes: 1_000)
        #expect(run.issues.count == 1 && run.worst == .broken)
        for issue in run.issues {
            let shown = [issue.sentence, issue.fix ?? ""] + issue.evidence.map(\.value)
            for text in shown {
                #expect(!text.contains("/") && !text.contains("Synthetic") && !text.contains("clip.mkv"), "\(text)")
            }
            #expect(issue.sentence == "It can't be opened: End of file.")
        }
        // The same words through the structure detector.
        let structure = J.answer(header: IssuesProbe.classify(P.result(stderr: stderr, exit: 1))).runs[0]
        #expect(structure.issues.map(\.sentence) == ["Could not be read: End of file"])
        #expect(structure.issues.allSatisfy { issue in !issue.evidence.contains { $0.value.contains("/") } })
    }

    /// GH #547 round 4 CHANGED the first half (Codex cycle #435 #1): the
    /// drive vetoes are read on the RAW words, because removing a path once
    /// removed a real "Input/output error" (its slash reads as a path). The
    /// price, taken on purpose: a folder NAMED like a drive complaint now
    /// makes a broken file "not checked" (the tool's trouble) instead of a
    /// refusal — a missed verdict, never a false one.
    @Test("4: a folder NAMED like a drive complaint is read as one (no verdict, never a false one); a real drive complaint is still a tool failure")
    func pathIsNotPartOfTheComplaint() {
        let broken = "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x1] moov atom not found\n"
            + "/Volumes/Synthetic/No Such File Yet/Permission Denied/clip.mov: Invalid data found when processing input\n"
        guard case .toolFailed = IssuesProbe.classify(P.result(stderr: broken, exit: 1)) else {
            Issue.record("a veto in the raw words must refuse a verdict"); return
        }
        let plain = "/Volumes/Synthetic/1998/clip.mov: Invalid data found when processing input\n"
        #expect(IssuesProbe.classify(P.result(stderr: plain, exit: 1)) == .refused(exitStatus: 1, stderr: plain))
        // …and the other way: a folder named like a content complaint does not make a missing drive a broken file.
        let gone = "/Volumes/Synthetic/moov atom not found/End of File/clip.mov: No such file or directory\n"
        guard case .toolFailed = IssuesProbe.classify(P.result(stderr: gone, exit: 1)) else {
            Issue.record("a missing file under a folder named like a content complaint was read as a refusal"); return
        }
    }

    @Test("6: the list shows the report card as it is NOW — a card re-run after the check replaces the stored run's rows")
    func currentCardWins() {
        let frozen = MediaCheck(kind: .freeze, verdict: .problem, sentence: "The picture is frozen the whole way through.")
        let old = MediaReportCard(tier: .quick, checkedAt: F.when, fileSizeBytes: 1_000, headline: "h", checks: [frozen])
        let stored = J.answer(request: J.request(card: old)).runs
        #expect(IssueList(runs: stored).issues.map(\.issue.sentence) == [frozen.sentence])
        let ok = MediaCheck(kind: .freeze, verdict: .ok, sentence: "No frozen stretches.")
        let newer = MediaReportCard(tier: .full, checkedAt: F.when.addingTimeInterval(3_600), fileSizeBytes: 1_000,
                                    headline: "h", checks: [ok])
        let now = IssuesSectionModel.currentRuns(stored: stored, card: newer, fileSizeBytes: 1_000)
        #expect(IssueList(runs: now).issues.isEmpty, "the stale row is gone")
        #expect(now.first { $0.detector == "checkMedia" } == CheckMediaIssueAdapter.run(newer, fileSizeBytes: 1_000))
        #expect(now.filter { $0.detector != "checkMedia" } == stored.filter { $0.detector != "checkMedia" })
        // The same card, or no card on the row: the stored runs as they are.
        #expect(IssuesSectionModel.currentRuns(stored: stored, card: old, fileSizeBytes: 1_000) == stored)
        #expect(IssuesSectionModel.currentRuns(stored: stored, card: nil, fileSizeBytes: 1_000) == stored)
        // A file nothing has checked stays "Not checked yet": a card alone does not make a list.
        #expect(IssuesSectionModel.currentRuns(stored: [], card: newer, fileSizeBytes: 1_000).isEmpty)
        // Checked with no card then; a card made since is shown.
        let later = IssuesSectionModel.currentRuns(stored: J.runs(), card: old, fileSizeBytes: 1_000)
        #expect(IssueList(runs: later).issues.map(\.issue.sentence) == [frozen.sentence])
    }

    @Test("7: a row's colour is a dot; its words are in the primary colour (yellow text is unreadable on a light background)")
    func colourIsADotNotTheText() throws {
        let view = SourceTree.strippingComments(try SourceTree.appSource(named: "IssuesSectionView.swift"))
        let row = try #require(view.range(of: "private func issueRow("))
        let body = String(view[row.upperBound...])
        #expect(body.contains("Circle()") && body.contains(".fill(IssuesSectionModel.color(row.severity)"), "the row has no dot")
        #expect(!view.contains(".foregroundStyle(IssuesSectionModel.color("), "a severity colour is still used as a text colour")
        let detail = SourceTree.strippingComments(try SourceTree.appSource(named: "IssuesCheckJob.swift"))
        #expect(!detail.contains(".foregroundStyle(Self.color("), "the job's detail still colours its words")
    }

    @Test("8: 'N checked' counts the files that were checked — not the ones refused, failed or stopped")
    func checkedCountsOnlyChecked() {
        #expect(IssuesCheckJob.summary([.checked(J.runs()), .refused("x"), .failed("y"), .cancelled])
                == "1 checked: 0 with issues, 1 with none found; 1 not checked, 1 failed, 1 stopped" + J.prelim)
        #expect(IssuesCheckJob.summary([.refused("x"), .refused("y")]) == "0 checked; 2 not checked")
        #expect(IssuesCheckJob.summary([.checked(J.runs()), .checked(J.runs(.success(F.report(.c, [F.hum]))))])
                == "2 checked: 1 with issues (1 significant), 1 with none found" + J.prelim)
    }
}
