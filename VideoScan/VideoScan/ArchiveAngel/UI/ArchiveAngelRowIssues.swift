// ArchiveAngelRowIssues.swift
// ONE SENTENCE: under each row the Archive Angel is about to promote (its
// review sheet, the Archive tab's "ready" rows), the file's issues exactly as
// the Promote sheet shows them, and — for a significant or broken file — that
// row's own "Archive anyway (I know this file)" (DECISIONS 2026-11-30). The
// tick is stored on the plan row (`archiveAnyway`) and carried to the Promote
// job, which refuses a flawed file without it.
//
// COST: O(rows of one file). Not checked and unknown show their headline and
// never ask.

import SwiftUI

struct ArchiveAngelRowIssues: View {
    /// The row's issues (PromoteIssues.byRecord), nil = none known.
    let found: PromoteIssues.Entry?
    /// The plan row's `archiveAnyway`.
    @Binding var archiveAnyway: Bool?
    var disabled = false

    var body: some View {
        if let found {
            PromoteIssueRows(section: found.section)
            if found.standing.isFlawed {
                PromoteIssuesAcknowledgeToggle(
                    acknowledged: Binding(get: { archiveAnyway == true }, set: { archiveAnyway = $0 }),
                    disabled: disabled)
            }
        }
    }
}
