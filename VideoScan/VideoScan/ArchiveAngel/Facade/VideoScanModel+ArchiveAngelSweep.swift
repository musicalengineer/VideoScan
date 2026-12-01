// VideoScanModel+ArchiveAngelSweep.swift
// The catalog's half of the Archive Angel's background sweep: the scorer
// inputs for every active record (AngelCatalog.archiveAngelSweepCandidates).
// Since S2 the façade (Facade/ArchiveAngel.swift) owns the evidence store,
// the sweep, its configuration, the launch trigger and the setting.

import Foundation
import os

private let coverageLog = Logger(subsystem: "Rick-Breen.VideoScan", category: "archiveAngel")

extension VideoScanModel {

    /// Scorer inputs for every active record. ONE keeper policy for the
    /// whole pass (it is the expensive part of the projection). Main actor,
    /// called by the sweep at plan time — never from a view body.
    func archiveAngelSweepCandidates() -> [ArchiveAngelCandidate] {
        let policy = duplicateKeeperPolicy()
        let active = pfActiveRecords(records)
        var out: [ArchiveAngelCandidate] = []
        out.reserveCapacity(active.count)
        // Rules v12: the buffer root is standardized ONCE per pass (QA v12 #4).
        let bufferPrefix = ArchiveAngelCandidate.bufferPrefix(archiveAngel.environment.bufferRoot)
        // Rules v17: the store the Inspector reads, once per pass (nil until the MFO center is attached).
        let issues = archiveAngel.issueRuns
        for r in active {
            out.append(ArchiveAngelCandidate.project(r, model: self, policy: policy, bufferPrefix: .some(bufferPrefix),
                                                     issues: issues))
        }
        let rules = archiveAngel.policy   // the recommendation policy (S3b: floors, signals, tables as data)
        // The ONE order of the whole-set passes (shared with Prepare's walk).
        // Rules v14: the event labels read the People tab's birthdays the
        // façade already holds (read off-main before this run).
        if let backlog = ArchiveAngelScorer.applySetPasses(&out, policy: rules, archivedGroups: archivedFootageGroupIDs(active),
                                                           birthdays: archiveAngel.familyBirthdays) {
            coverageLog.info("\(ArchiveAngelEvent.summaryLine(backlog), privacy: .public)")
        }
        return out
    }

    /// Rules v12: the footage groups (Likely or stronger) whose likely
    /// original is archived — by the SAME predicate the projection uses
    /// (`isArchivedOrVersionOfArchived`), asked once per distinct original
    /// (memoized), so the pass is O(n) with O(1) lookups. Main actor.
    func archivedFootageGroupIDs(_ active: [VideoRecord]) -> Set<UUID> {
        var archivedOriginal: [UUID: Bool] = [:]
        var groups = Set<UUID>()
        for r in active {
            guard let f = r.footage, f.confidence != .possible, !groups.contains(f.groupID) else { continue }
            let originalID = f.likelyOriginalID
            let archived: Bool
            if let known = archivedOriginal[originalID] {
                archived = known
            } else {
                archived = record(forID: originalID).map(isArchivedOrVersionOfArchived) ?? false
                archivedOriginal[originalID] = archived
            }
            if archived { groups.insert(f.groupID) }
        }
        return groups
    }
}
