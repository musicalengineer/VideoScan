// MediaFileOperations+SoundGrade.swift
// MediaFileOperationsCenter's "Check Sound Quality" dispatch (design
// docs/design/sound_grade.md §6). Same shape as the other verbs: snapshot the
// rows, refuse a duplicate loudly, add the job, write the START line. The job
// (SoundGradeJob) does the rest; nothing here touches a file or the catalog.

import Foundation
import VideoScanCore

extension MediaFileOperationsCenter {

    /// The menu's door: the rows to check, snapshotted here on the main actor
    /// (a VideoRecord is a class and not Sendable), as ONE job. `selected` is
    /// the whole selection the menu was opened on: the rows in it that the
    /// menu's rule left out (no sound track, a removed row, a drive that is
    /// not connected) are named in the log, not dropped silently.
    /// O(selection), once per click.
    @discardableResult
    func startSoundGrade(records: [VideoRecord], selected: [VideoRecord] = []) -> SoundGradeJob? {
        let chosen = Set(records.map(\.id))
        let notEligible = selected.lazy.filter { !chosen.contains($0.id) }.map(\.filename)
        return startSoundGrade(files: records.map { AVSyncSide(record: $0) }, notEligible: Array(notEligible))
    }

    /// Start ONE job for `files`. Files already being checked are left out;
    /// nil (and a "refused" log line) when nothing is left. Every row left
    /// out of a job that does start — `notEligible` (the menu's rule) and the
    /// ones already being checked — is named in ONE log line. `grader` /
    /// `stat` / `vouch` are test seams; production passes nil.
    @discardableResult
    func startSoundGrade(files: [AVSyncSide], notEligible: [String] = [], grader: SoundGradeJob.Grader? = nil,
                         stat: AVSyncJob.Stat? = nil, vouch: AVSyncJob.Vouch? = nil) -> SoundGradeJob? {
        guard !files.isEmpty else {
            appLog.write("check sound quality refused: no file was given; nothing was started")
            return nil
        }
        // One pass over the live jobs' items, not one per selected file.
        let busy = Set(jobs.lazy.compactMap { $0 as? SoundGradeJob }.filter { $0.state.isActive }
            .flatMap { $0.items.map(\.file.recordID) })
        let fresh = files.filter { !busy.contains($0.recordID) }
        guard !fresh.isEmpty else {
            appLog.write("check sound quality refused: the selected file(s) are already being checked; nothing was started")
            return nil
        }
        let job = SoundGradeJob(files: fresh, store: soundGrades,
                                gatesFor: { [weak self] paths in self?.gatePlan(forPaths: paths) ?? [] },
                                grader: grader, stat: stat ?? AVSyncJob.realStat, vouch: vouch ?? AVSyncJob.realVouch)
        guard add(job) else { return nil }
        job.start()
        appLog.write(Self.startSummaryLine(verb: job.kind.logVerb, title: job.title,
                                           plan: Self.soundGradePlan(files: fresh, policy: job.policy)))
        let alreadyBusy = files.lazy.filter { busy.contains($0.recordID) }.map(\.filename)
        if let line = Self.soundGradeLeftOutLine(notEligible: notEligible, busy: Array(alreadyBusy)) {
            appLog.write(line)
        }
        return job
    }

    /// The one line naming the selected rows a start left out, or nil when
    /// it left none out: "check sound quality: 3 selected file(s) left out —
    /// 2 with no sound track or not on a connected drive (a.mov; b.mov);
    /// 1 already being checked (c.mov)". At most three names a group.
    nonisolated static func soundGradeLeftOutLine(notEligible: [String], busy: [String]) -> String? {
        let groups = [(notEligible, "with no sound track or not on a connected drive"), (busy, "already being checked")]
            .filter { !$0.0.isEmpty }
        guard !groups.isEmpty else { return nil }
        let parts = groups.map { names, why in
            let more = names.count > 3 ? "; and \(names.count - 3) more" : ""
            return "\(names.count) \(why) (\(names.prefix(3).joined(separator: "; "))\(more))"
        }
        return "check sound quality: \(notEligible.count + busy.count) selected file(s) left out \u{2014} "
            + parts.joined(separator: "; ")
    }

    /// The START line's plan clause.
    nonisolated static func soundGradePlan(files: [AVSyncSide], policy: SoundGradePolicy) -> String {
        let list = files.prefix(3).map(\.filename).joined(separator: "; ")
        let more = files.count > 3 ? "; and \(files.count - 3) more" : ""
        return "sound quality of \(files.count) file(s) \u{2014} \(list)\(more) "
            + "(analyzer v\(SoundGradeReport.currentAnalyzerVersion), policy \(policy.identity); "
            + "one decode of the sound each; reads only)"
    }
}
