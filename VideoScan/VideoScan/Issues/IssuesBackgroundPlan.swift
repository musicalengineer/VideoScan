// IssuesBackgroundPlan.swift
// The background Issues pass's plan and its counts (IssuesBackgroundJob.swift
// has the pass): which contents are due, from one pass over the live records
// with no I/O, and how a pass ended, counted per CONTENT.
//
// Design: docs/design/issues.md §6 (the need rule), §9 stage 4. Identity is
// the whole-file SHA-256 (rule 6): the rows holding the same bytes are ONE
// item with several copies.
//
// MEMORY: one item a content that is due (its digest, its copies' paths and
// names, ≈ 0.5 KB) ⇒ ≈ 50 MB at 100,000 contents; a report card rides as a
// reference to the record's own storage, not a copy.
//
// (For Rick: plain value types and one static planner — a POD plan built by
// a free function over the records.)

import Foundation
import VideoScanCore

// MARK: - Plan

/// One content that is due. Sendable values snapshotted on the main actor.
struct IssuesBackgroundItem: Sendable, Equatable {
    let digest: String
    /// The live rows holding this content, in path order (byte copies).
    var copies: [AVSyncSide]
    /// A stored Check Media report card of one of them, when there is one.
    var card: MediaReportCard?
    var due: IssueBackfillRules.Due
}

struct IssuesBackgroundPlan: Sendable, Equatable {
    var items: [IssuesBackgroundItem] = []
    /// Contents every detector already has a current answer for.
    var current = 0
    /// Live rows with no whole-file digest (Full Hashes first): no identity to key a run on.
    var noDigest = 0
}

@MainActor
enum IssuesBackgroundPlanner {

    /// One pass over the live records, no I/O. Active = not removed, not
    /// superseded, pointing at a file with a size (Fingerprint Sound's rule).
    static func plan(records: [VideoRecord], store: IssueStore,
                     versions: [String: Int] = IssueDetectors.currentVersions) -> IssuesBackgroundPlan {
        var plan = IssuesBackgroundPlan()
        var slot: [String: Int] = [:]
        var grouped: [IssuesBackgroundItem] = []
        for record in records where record.removal == nil && AudioFingerprintBackfillPlanner.isActive(record) {
            guard let digest = CatalogCommit.digest(of: record) else {
                plan.noDigest += 1
                continue
            }
            let copy = AVSyncSide(record: record)
            if let index = slot[digest] {
                grouped[index].copies.append(copy)
                if grouped[index].card == nil { grouped[index].card = record.mediaReportCard }
            } else {
                slot[digest] = grouped.count
                grouped.append(IssuesBackgroundItem(digest: digest, copies: [copy], card: record.mediaReportCard,
                                                    due: .init(header: false, sound: false, detectors: [])))
            }
        }
        for var item in grouped {
            item.due = IssueBackfillRules.due(hasCard: item.card != nil) { detector in
                store.needs(detector, currentVersion: versions[detector] ?? 0, for: item.digest)
            }
            guard item.due.any else {
                plan.current += 1
                continue
            }
            item.copies.sort { $0.path < $1.path }
            plan.items.append(item)
        }
        return plan
    }
}

// MARK: - Counts

/// How a pass ended, counted per CONTENT.
struct IssuesBackgroundTotals: Sendable, Equatable {
    var planned = 0
    /// Contents the pass has finished with, whatever the outcome ("N of M").
    var done = 0
    // Read back from the store for every content this pass stored a run for:
    var withIssues = 0
    var noneFound = 0
    /// No detector had anything to look at.
    var notApplicable = 0
    /// No detector could finish (a failed row is stored; tried again on a later pass, up to the limit).
    var failed = 0
    // Not attempts — nothing stored:
    var driveNotConnected = 0
    var missing = 0
    var changed = 0
    var volumeSilent = 0
    var stopped = 0
    /// Read, and the store would not take the answer.
    var notStored = 0
    // Said in the START line:
    var alreadyCurrent = 0
    var noDigest = 0

    var checked: Int { withIssues + noneFound + notApplicable }
    var skippedUnreachable: Int { driveNotConnected + missing }

    /// "120 checked: 4 with issues, 110 with none found, 6 with nothing to
    /// check; 2 failed; 30 skipped (drive not connected); …"
    var line: String {
        var parts = ["\(checked.formatted()) checked"
            + (checked > 0 ? ": \(withIssues.formatted()) with issues, \(noneFound.formatted()) with none found, "
                + "\(notApplicable.formatted()) not applicable" : "")]
        parts.append("\(failed.formatted()) failed")
        parts.append("\(skippedUnreachable.formatted()) skipped unreachable"
                     + (missing > 0 ? " (\(missing.formatted()) missing at its path)" : ""))
        if changed > 0 { parts.append("\(changed.formatted()) skipped: changed since hashed (run Full Hashes)") }
        if volumeSilent > 0 { parts.append("\(volumeSilent.formatted()) not read: \(IssueBackfillRules.volumeSilentWords)") }
        if notStored > 0 { parts.append("\(notStored.formatted()) NOT STORED") }
        if stopped > 0 { parts.append("\(stopped.formatted()) not reached") }
        return parts.joined(separator: "; ")
    }
}
