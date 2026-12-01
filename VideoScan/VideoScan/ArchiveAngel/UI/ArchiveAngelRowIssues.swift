// ArchiveAngelRowIssues.swift
// ONE SENTENCE: under each row the Archive Angel is about to promote (its
// review sheet, the Archive tab's "ready" rows), the issues of every file the
// row sends — the original and each companion the batch made (Codex #418 F5)
// — exactly as the Promote sheet shows them, and, when any of them is
// significant or broken, that row's own "Archive anyway (I know this file)"
// (DECISIONS 2026-11-30). The tick is stored on the plan row
// (`archiveAnyway`) and carried to the Promote job as each of the row's file
// ids; the job refuses a flawed file without it.
//
// COST: O(files of one row). Not checked and unknown show their headline and
// never ask.

import SwiftUI

struct ArchiveAngelRowIssues: View {
    /// The row's files (ArchiveAngelPromoter.rowFiles) with their issues;
    /// `label` nil = the original, else the companion's role.
    let files: [(label: String?, issues: PromoteIssues.Entry)]
    /// The plan row's `archiveAnyway`.
    @Binding var archiveAnyway: Bool?
    var disabled = false

    /// The row's files looked up in `issues`, in row order. Pure.
    static func files(of entry: ArchiveAngelPlan.Entry, in issues: PromoteIssues)
        -> [(label: String?, issues: PromoteIssues.Entry)] {
        ArchiveAngelPromoter.rowFiles(entry).compactMap { f in issues.byRecord[f.id].map { (f.label, $0) } }
    }

    var body: some View {
        ForEach(Array(files.enumerated()), id: \.offset) { _, file in
            if let label = file.label, !file.issues.section.rows.isEmpty {
                Text(label + ":").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            }
            PromoteIssueRows(section: file.issues.section)
        }
        if files.contains(where: { $0.issues.standing.isFlawed }) {
            PromoteIssuesAcknowledgeToggle(
                acknowledged: Binding(get: { archiveAnyway == true }, set: { archiveAnyway = $0 }),
                disabled: disabled)
        }
    }
}
