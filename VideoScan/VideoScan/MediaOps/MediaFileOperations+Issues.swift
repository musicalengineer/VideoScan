// MediaFileOperations+Issues.swift
// MediaFileOperationsCenter's "Check for Issues" dispatch (design
// docs/design/issues.md §8.5; it replaced Check Sound Quality's). Same shape
// as the other verbs: snapshot the rows, refuse a duplicate loudly, add the
// job, write the START line. The job (IssuesCheckJob) does the rest; nothing
// here touches a file or the catalog.

import Foundation
import VideoScanCore

extension MediaFileOperationsCenter {

    /// The menu's door: the rows to check, snapshotted here on the main actor
    /// (a VideoRecord is a class and not Sendable), as ONE job. Each row's
    /// stored Check Media report card rides along (a value copy) for the
    /// checkMedia detector. `selected` is the whole selection the menu was
    /// opened on: the rows in it that the menu's rule left out (a removed
    /// row, a drive that is not connected) are named in the log, not dropped
    /// silently. O(selection), once per click.
    @discardableResult
    func startIssuesCheck(records: [VideoRecord], selected: [VideoRecord] = []) -> IssuesCheckJob? {
        let chosen = Set(records.map(\.id))
        let notEligible = selected.lazy.filter { !chosen.contains($0.id) }.map(\.filename)
        var cards: [UUID: MediaReportCard] = [:]
        for record in records {
            if let card = record.mediaReportCard { cards[record.id] = card }
        }
        return startIssuesCheck(files: records.map { AVSyncSide(record: $0) }, cards: cards,
                                notEligible: Array(notEligible))
    }

    /// Start ONE job for `files`. Files already being checked are left out;
    /// nil (and a "refused" log line) when nothing is left. Every row left
    /// out of a job that does start — `notEligible` (the menu's rule) and the
    /// ones already being checked — is named in ONE log line. `asked`: who
    /// asked (Archive Angel's Prepare asks as the background pass does).
    /// `checker` / `stat` / `vouch` are test seams; production passes nil.
    @discardableResult
    func startIssuesCheck(files: [AVSyncSide], cards: [UUID: MediaReportCard] = [:], notEligible: [String] = [],
                          asked: SoundIssueAdapter.Asked = .byHand,
                          checker: IssuesCheckJob.Checker? = nil,
                          stat: AVSyncJob.Stat? = nil, vouch: AVSyncJob.Vouch? = nil) -> IssuesCheckJob? {
        guard !files.isEmpty else {
            appLog.write("check for issues refused: no file was given; nothing was started")
            return nil
        }
        // One pass over the live jobs' items, not one per selected file.
        let busy = Set(jobs.lazy.compactMap { $0 as? IssuesCheckJob }.filter { $0.state.isActive }
            .flatMap { $0.items.map(\.file.recordID) })
        let fresh = files.filter { !busy.contains($0.recordID) }
        guard !fresh.isEmpty else {
            appLog.write("check for issues refused: the selected file(s) are already being checked; nothing was started")
            return nil
        }
        let job = IssuesCheckJob(files: fresh, store: issueRuns, soundGrades: soundGrades, cards: cards, asked: asked,
                                 gatesFor: { [weak self] paths in self?.gatePlan(forPaths: paths) ?? [] },
                                 checker: checker, stat: stat ?? AVSyncJob.realStat, vouch: vouch ?? IssuesCheckJob.realVouch)
        guard add(job) else { return nil }
        job.start()
        let withCards = fresh.count { cards[$0.recordID] != nil }
        appLog.write(Self.startSummaryLine(verb: job.kind.logVerb, title: job.title,
                                           plan: Self.issuesCheckPlan(files: fresh, storedCards: withCards,
                                                                      policy: job.policy)))
        let alreadyBusy = files.lazy.filter { busy.contains($0.recordID) }.map(\.filename)
        if let line = Self.issuesCheckLeftOutLine(notEligible: notEligible, busy: Array(alreadyBusy)) {
            appLog.write(line)
        }
        return job
    }

    /// The one line naming the selected rows a start left out, or nil when
    /// it left none out: "check for issues: 3 selected file(s) left out —
    /// 2 removed or not on a connected drive (a.mov; b.mov); 1 already being
    /// checked (c.mov)". At most three names a group.
    nonisolated static func issuesCheckLeftOutLine(notEligible: [String], busy: [String]) -> String? {
        let groups = [(notEligible, "removed or not on a connected drive"), (busy, "already being checked")]
            .filter { !$0.0.isEmpty }
        guard !groups.isEmpty else { return nil }
        let parts = groups.map { names, why in
            let more = names.count > 3 ? "; and \(names.count - 3) more" : ""
            return "\(names.count) \(why) (\(names.prefix(3).joined(separator: "; "))\(more))"
        }
        return "check for issues: \(notEligible.count + busy.count) selected file(s) left out \u{2014} "
            + parts.joined(separator: "; ")
    }

    /// The START line's plan clause: what will be read and which detectors
    /// (with their versions) will judge it.
    nonisolated static func issuesCheckPlan(files: [AVSyncSide], storedCards: Int, policy: SoundGradePolicy) -> String {
        let list = files.prefix(3).map(\.filename).joined(separator: "; ")
        let more = files.count > 3 ? "; and \(files.count - 3) more" : ""
        return "issues of \(files.count) file(s) \u{2014} \(list)\(more) "
            + "(structure v\(StructureDetector.version) policy \(StructurePolicy.default.identity), "
            + "sound v\(SoundGradeReport.currentAnalyzerVersion) policy \(policy.identity), "
            + "Verify v\(CheckMediaIssueAdapter.version) on \(storedCards) stored report card(s); "
            + "one header probe and one decode of the sound each; reads only)"
    }
}
