// PromoteIssues.swift
// ONE SENTENCE: what the Promote sheet shows of each selected file's issues
// before it writes, and whether the person must say "I know this file"
// first — read through ArchiveReadiness's ONE issues standing (DECISIONS
// 2026-11-30: "Promote shows a file's issues before it writes").
//
// What it is NOT: a gate in the Promote JOB. The job writes exactly what it
// wrote before (its sound gate is unchanged). A significant or broken file
// asks for the sheet's existing acknowledgement — the "Archive anyway (I know
// this file)" tick the sheet already uses for an un-probeable file — and
// nothing else: not checked, partly checked and unknown never block (unknown
// is not broken).
//
// TRUTH: the rows are the Inspector's rows (IssuesSectionModel over the same
// IssueList): the same sentences, the same colours, the same "preliminary".
//
// COST: O(selection) — one O(1) store lookup and one small list per file.
// Built in the sheet's body from the plan's entries, never O(records).
//
// (For Rick: a plain value computed from the plan, like a report struct the
// dialog renders; the store is read once per entry.)

import SwiftUI
import VideoScanCore

struct PromoteIssues: Equatable {

    struct Entry: Equatable {
        let standing: ArchiveReadiness.IssuesStanding
        /// The Inspector's rows for this file.
        let section: IssuesSectionModel
    }

    /// Record → its issues. Entries with no record are absent.
    let byRecord: [UUID: Entry]

    /// Files with a significant or broken issue — what asks for the tick.
    var flawedCount: Int { byRecord.values.count { $0.standing.isFlawed } }

    /// Files with minor issues only — shown, never asked about.
    var minorCount: Int {
        byRecord.values.count { if case .minorOnly = $0.standing { true } else { false } }
    }

    init(byRecord: [UUID: Entry]) {
        self.byRecord = byRecord
    }

    /// The sheet's door: each plan entry's record, read through the store
    /// the Inspector reads. O(selection).
    @MainActor
    init(plan: ArchivePromotePlan, store: IssueRunStore?, record: (UUID) -> VideoRecord?) {
        var out: [UUID: Entry] = [:]
        for entry in plan.entries {
            guard let rec = record(entry.recordID) else { continue }
            out[entry.recordID] = Entry(standing: ArchiveReadiness.issuesStanding(of: rec, store: store),
                                        section: ArchiveReadiness.issuesSection(of: rec, store: store))
        }
        self.init(byRecord: out)
    }

    /// Confirm waits for the tick: an un-probeable file, or (rules v17) a
    /// significant or broken one. Pure.
    static func blocks(unprobeable: Int, flawed: Int, acknowledged: Bool) -> Bool {
        (unprobeable > 0 || flawed > 0) && !acknowledged
    }

    /// The tick's help text: what it covers, counted.
    static func acknowledgementHelp(unprobeable: Int, flawed: Int) -> String {
        var parts: [String] = []
        if unprobeable > 0 {
            parts.append("\(unprobeable) file(s) could not be probed (no decodable streams). The archive would hold bytes nobody has decoded")
        }
        if flawed > 0 {
            parts.append("\(flawed) file(s) have a significant or broken issue (listed above). Archived as they are")
        }
        return parts.joined(separator: ". ") + " — promote only if you know what they are."
    }
}
