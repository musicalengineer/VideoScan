// PromoteIssueRows.swift
// ONE SENTENCE: one file's issues as every promote view shows them — the
// Inspector's rows (a dot in the severity's colour, the stored sentence,
// "preliminary") — so the Promote sheet and the Archive Angel's review sheet
// and Archive-tab rows say exactly the same thing (DECISIONS 2026-11-30).
// Nothing when the file has no issue worth a line.
//
// COST: O(rows of one file). (For Rick: a small reusable widget — like a
// shared Qt delegate both dialogs embed.)

import SwiftUI

struct PromoteIssueRows: View {
    let section: IssuesSectionModel

    var body: some View {
        if !section.rows.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(section.rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Circle()
                            .fill(IssuesSectionModel.color(row.severity) ?? Color.secondary.opacity(0.4))
                            .frame(width: 6, height: 6)
                            .accessibilityLabel(row.severity.rawValue)
                        Text(row.text)
                            .font(.system(size: 10))
                            .lineLimit(2)
                    }
                    .help(row.help)
                }
                if section.isPreliminary {
                    Text(IssuesSectionModel.preliminaryWord)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .help(IssuesSectionModel.preliminaryHelp)
                }
            }
            .accessibilityIdentifier("promote.issues")
        }
    }
}

/// The per-row "Archive anyway (I know this file)" the Archive Angel asks
/// for a significant or broken row (the Promote sheet's one tick, per row).
struct PromoteIssuesAcknowledgeToggle: View {
    @Binding var acknowledged: Bool
    var disabled = false

    static let label = "Archive anyway (I know this file)"

    var body: some View {
        Toggle(isOn: $acknowledged) {
            Text(Self.label).font(.system(size: 11))
        }
        .toggleStyle(.checkbox)
        .disabled(disabled)
        .help("This file has a significant or broken issue (listed above). Tick to archive it as it is — "
              + "promote only if you know what it is.")
        .accessibilityIdentifier("angel.archiveAnyway")
    }
}
