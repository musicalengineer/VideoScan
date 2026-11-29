// MediaFileOperations+SoundGrade.swift
// MediaFileOperationsCenter's "Check Sound Quality" dispatch (design
// docs/design/sound_grade.md §6). Same shape as the other verbs: snapshot the
// rows, refuse a duplicate loudly, add the job, write the START line. The job
// (SoundGradeJob) does the rest; nothing here touches a file or the catalog.

import Foundation
import VideoScanCore

extension MediaFileOperationsCenter {

    /// The menu's door: the selected rows, snapshotted here on the main actor
    /// (a VideoRecord is a class and not Sendable), as ONE job.
    @discardableResult
    func startSoundGrade(records: [VideoRecord]) -> SoundGradeJob? {
        startSoundGrade(files: records.map { AVSyncSide(record: $0) })
    }

    /// Start ONE job for `files`. Files already being checked are left out;
    /// nil (and a "refused" log line) when nothing is left. `grader` / `stat`
    /// / `vouch` are test seams; production passes nil.
    @discardableResult
    func startSoundGrade(files: [AVSyncSide], grader: SoundGradeJob.Grader? = nil,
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
        return job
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
