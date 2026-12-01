// PromoteToArchiveJob+Issues.swift
// ONE SENTENCE: the Promote job's own check of the Issues standard
// (DECISIONS 2026-11-30) — a significant or broken file is not written to
// the archive unless the person acknowledged THAT file ("Archive anyway (I
// know this file)"), whichever view built the plan. The sheets ask; this is
// what makes the asking unskippable, as the sound gate is for sound.
//
// What it reads: the file's standing through ArchiveReadiness's ONE door,
// from the store the sheet and the Inspector read (handed over by
// `startPromote`); a job built without one reads the catalog's own keeper —
// never "no issues". What it never does: refuse on unknown. Not checked,
// partly checked, could not check, minor and an unreadable store all pass
// (unknown is not broken), exactly as before this gate.
//
// WHICH bytes: the ones Promote PROVED (Codex #418 F1) — called from
// `provenBytesGuards` right after the digest proof and before the sound
// gate, so a file replaced since its fingerprint is judged as it is now.
// Before anything is written: no destination and no journal intent exist
// yet; the caller releases the digest claim, as for a sound refusal.
//
// NOT here (declined, Codex #418 F2, the sound gate's own precedent — Codex
// #280 F6): the manifest-adoption and journal-reconcile legs register bytes
// an earlier run ALREADY placed in the archive; refusing would leave an
// archived file unindexed.
//
// Logs: a refusal goes out through the job's one REFUSED line (code
// `issues-unacknowledged`, no file name); an acknowledged file gets one
// "ISSUES ACKNOWLEDGED" line (the condition, no name) — the per-file record
// of the person's word. It claims nothing about archiving: later guards may
// still refuse the file (Codex #418 F9).
//
// COST: one O(1) store lookup per file. (For Rick: a guard clause at the
// top of the per-file loop body — `if (!acked && flawed) return refuse;`.)

import Combine
import Foundation
import os
import VideoScanCore

extension PromoteToArchiveJob {

    /// nil = go on; a Refusal = this file is not written (nothing was).
    func issuesAcknowledgementRefusal(source: VideoRecord, provenDigest: String,
                                      model: VideoScanModel) -> Refusal? {
        let standing = ArchiveReadiness.issuesStanding(of: source, provenDigest: provenDigest, store: issuesStore(model))
        guard standing.isFlawed, let worst = standing.worstLine else { return nil }
        let condition = standing.conditionName
        if plan.acknowledgedFlawed.contains(source.id) {
            let line = "ISSUES ACKNOWLEDGED \(currentOpLabel): \(condition) — let through on your "
                + "“\(PromoteIssuesAcknowledgeToggle.label)” tick"
            model.log("Promote: \(line)")
            appLog.write("promote \(line)")
            promoteLog.notice("promote \(line, privacy: .public)")
            return nil
        }
        return Refusal(code: .issuesUnacknowledged, kind: .failed,
                       detail: Self.issuesRefusalWords(worst: worst, count: standing.lines.count, fixes: standing.fixes),
                       logFacts: "a \(condition) issue, not acknowledged; nothing written")
    }

    /// The refusal's words: the stored sentence, the fix where there is one,
    /// and the tick that lets it through. Pure.
    static func issuesRefusalWords(worst: ArchiveReadiness.IssueLine, count: Int, fixes: [String]) -> String {
        let more = count > 1 ? " (and \(count - 1) more)" : ""
        let fix = fixes.first.map { ", or \($0) first" } ?? ""
        return "Not promoted — this file has a \(worst.severity == .broken ? "broken" : "significant") issue: "
            + "\(worst.sentence)\(more). Tick “\(PromoteIssuesAcknowledgeToggle.label)” to archive it as it is\(fix)."
    }

    /// The store this job reads: the one handed over, else a reader over
    /// the catalog's own keeper (made once per job).
    private func issuesStore(_ model: VideoScanModel) -> IssueRunStore {
        if let issueRuns { return issueRuns }
        let reader = IssueRunStore()
        reader.adopt(keeper: model.issueStore, changes: Empty().eraseToAnyPublisher())
        issueRuns = reader
        return reader
    }
}
