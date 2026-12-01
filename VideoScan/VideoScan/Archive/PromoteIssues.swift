// PromoteIssues.swift
// ONE SENTENCE: what the Promote sheet shows of each selected file's issues
// before it writes, and whether the person must say "I know this file"
// first — read through ArchiveReadiness's ONE issues standing (DECISIONS
// 2026-11-30: "Promote shows a file's issues before it writes").
//
// One helper, three callers: the Promote sheet, and the Archive Angel's two
// promote views (its review sheet, the Archive tab's "ready" rows). A
// significant or broken file asks for "Archive anyway (I know this file)" —
// the sheet's one tick (which acknowledges each flawed file it lists, by
// id), or each Angel row's own — and nothing else: not checked, partly
// checked and unknown never block (unknown is not broken). The JOB enforces
// the same per file (PromoteToArchiveJob+Issues), so no caller can skip the
// question; its sound gate is unchanged.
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
        self.init(recordIDs: plan.entries.map(\.recordID), store: store, record: record)
    }

    /// The Archive Angel's door (its review sheet and the Archive tab's
    /// "ready" rows): the same answer for the records it is about to hand
    /// to the same job. O(ids).
    @MainActor
    init(recordIDs: [UUID], store: IssueRunStore?, record: (UUID) -> VideoRecord?) {
        var out: [UUID: Entry] = [:]
        for id in recordIDs {
            guard let rec = record(id) else { continue }
            out[id] = Entry(standing: ArchiveReadiness.issuesStanding(of: rec, store: store),
                            section: ArchiveReadiness.issuesSection(of: rec, store: store))
        }
        self.init(byRecord: out)
    }

    /// The flawed files among `ids` the person has not acknowledged, in
    /// `ids` order. Pure.
    func unacknowledgedFlawed(among ids: [UUID], acknowledged: Set<UUID>) -> [UUID] {
        ids.filter { byRecord[$0]?.standing.isFlawed == true && !acknowledged.contains($0) }
    }

    /// What the sheet's one tick acknowledges: every flawed file it lists,
    /// each by id (the job checks per file). Pure.
    func acknowledgement(tick: Bool) -> Set<UUID> {
        tick ? Set(byRecord.filter { $0.value.standing.isFlawed }.keys) : []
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
