// PromoteToArchiveSheet+Readiness.swift
// The archival-readiness section of the Promote confirmation sheet (Rick
// 2026-08-16): summary counters (audio first), one line per file, and the
// "Archive anyway (I know this file)" override for un-probeable files —
// and, rules v17 (DECISIONS 2026-11-30), for significant or broken ones:
// each file's issues are listed under its line (the Inspector's rows, same
// colours, "preliminary") before Promote writes. Everything here reads the
// plan's precomputed entries and one store lookup per file — O(selection),
// never O(records).

import SwiftUI

extension PromoteToArchiveSheet {

    @ViewBuilder
    var readinessSection: some View {
        let plan = request.plan
        let issues = promoteIssues
        if !plan.entries.isEmpty {
            GroupBox("Archival readiness (preserve as-is — assess, record, never alter)") {
                VStack(alignment: .leading, spacing: 6) {
                    // Counters — audio first, then format, then date, then un-probeable.
                    // The five audio counters are a partition: every selected
                    // file is in exactly one (ArchiveReadiness.SoundBucket).
                    HStack(spacing: 12) {
                        counter(plan.audioProblemCount, "audio problem", color: .red, icon: "waveform.badge.exclamationmark")
                        counter(plan.audioUnbalancedCount, "one-sided audio", color: .orange, icon: "speaker.wave.1")
                        counter(plan.audioNotVerifiedCount, "audio checked at promote", color: .secondary, icon: "waveform")
                        counter(plan.audioNotedCount, "audio note", color: .secondary, icon: "text.bubble")
                        counter(plan.audioFineCount, "audio fine", color: .green, icon: "checkmark.circle")
                    }
                    .font(.system(size: 11))
                    HStack(spacing: 12) {
                        counter(plan.atRiskFormatCount, "at-risk format", color: .orange, icon: "film")
                        counter(plan.dateWarningCount, "undated / low-confidence", color: .secondary, icon: "calendar.badge.exclamationmark")
                        counter(plan.unprobeableCount, "un-probeable", color: .red, icon: "xmark.octagon")
                        counter(issues.flawedCount, "significant or broken issue", color: .orange, icon: "exclamationmark.triangle")
                    }
                    .font(.system(size: 11))

                    Divider()

                    // Per-file lines (bounded list; the selection is what the user chose).
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(plan.entries) { entry in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.filename)
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(entry.readiness.sheetLine(dateLabel: entry.dateHint.filenamePrefix))
                                        .font(.system(size: 11))
                                        .foregroundColor(Self.lineColor(entry.readiness))
                                    // First (most important — audio-first) warning, if any.
                                    if let first = entry.readiness.warnings.first {
                                        Text(first)
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                            .lineLimit(2)
                                    }
                                    if let found = issues.byRecord[entry.recordID] {
                                        issueRows(found.section)
                                    }
                                }
                                .padding(.vertical, 1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: min(220, CGFloat(plan.entries.count) * 44 + 8))

                    if plan.unprobeableCount > 0 || issues.flawedCount > 0 {
                        Divider()
                        Toggle(isOn: $overrideUnprobeable) {
                            Text("Archive anyway (I know this file)")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .toggleStyle(.checkbox)
                        .help(PromoteIssues.acknowledgementHelp(unprobeable: plan.unprobeableCount, flawed: issues.flawedCount))
                        .accessibilityIdentifier("promote.overrideUnprobeable")
                        Text("Two things stop a promotion: an un-probeable file, and missing, silent or damaged sound (checked when you promote). A file with a significant or broken issue waits for this tick. Everything else is a note for later — the original is always preserved byte-for-byte.")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
        }
    }

    /// Red only for what stops a promotion (un-probeable, or sound the
    /// gate refuses); green when there is nothing to say AND the sound is
    /// in the "fine" bucket — a layout note, an accepted silence or an
    /// unchecked track is never green, whatever the warnings list holds.
    static func lineColor(_ r: ArchiveReadiness) -> Color {
        if r.blocking { return .red }
        switch r.sound.bucket {
        case .refused: return .red
        case .fine: return r.warnings.isEmpty ? .green : .secondary
        case .noted, .unbalanced, .notChecked: return .secondary
        }
    }

    /// One file's issues: the Inspector's rows — a dot in the severity's
    /// colour, the sentence, "preliminary" — and nothing when the file has
    /// none worth a line (a clean file says nothing new here).
    @ViewBuilder
    private func issueRows(_ section: IssuesSectionModel) -> some View {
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

    private func counter(_ n: Int, _ label: String, color: Color, icon: String) -> some View {
        Label("\(n) \(label)", systemImage: icon)
            .foregroundColor(n == 0 ? .secondary : color)
            .opacity(n == 0 ? 0.6 : 1)
    }
}
