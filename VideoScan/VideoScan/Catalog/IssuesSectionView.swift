// IssuesSectionView.swift
// The "Issues" list of one file — the Inspector's first section and the
// same list in Get Info above the report card (docs/design/issues.md §8.1,
// §8.2): a header with the worst colour as a dot, the count and
// "preliminary"; one row per issue in its severity's colour, with its fix as
// a button where the app has that verb (otherwise the words); the facts
// under a "Notes" disclosure; and a last line saying which checks ran.
//
// TRUTH (rule 1): the rows are built from the runs kept for the file's
// CURRENT whole-file digest (IssueRunStore.runs(for:)) and from nothing
// else. A row's text IS the issue's sentence; its tooltip lists the issue's
// evidence rows unchanged (IssuesSectionModel, pure, tested). A file nothing
// has looked at reads "Not checked yet" — never "No issues".
//
// COST: one O(1) dictionary lookup by digest and one IssueList over that
// file's few runs per render. Nothing here is O(records), and nothing reads
// a file or the catalog. The view observes the store, so a check that
// finishes while the Inspector or the sheet is open appears without a
// re-select.
//
// COLOURS (design §2): broken red, significant orange, minor yellow — as a
// DOT beside each row, the words in the primary colour (yellow text cannot
// be read on a light background; review 2026-11-30); a note is secondary text. A file with no issue gets a grey dot, not a green one:
// "nothing found" by detectors that are still preliminary is not a clean
// bill of health.
//
// THE FIX BUTTON: an issue names its fix in words. Where the words are a
// verb the app has (`IssueFixVerbs.inApp`) and the host gave a handler, the
// row shows a button; it opens Repair… — the one repair door (Rick
// 2026-10-08) — where that verb is offered with its own proof. Anything
// else is shown as the words.
//
// (For Rick: `IssuesSectionModel` ≈ a plain const struct the view renders —
// a presenter; the SwiftUI view below holds no logic of its own.)

import SwiftUI
import VideoScanCore

/// The fix verbs the app can start today, and what the button says it does.
enum IssueFixVerbs {
    static let inApp: [String: String] = [
        "Balance Audio": "Opens Repair\u{2026}, where Balance Audio makes a balanced copy (the original is kept).",
    ]
}

/// What the section shows, as plain values.
struct IssuesSectionModel: Equatable {

    struct Row: Identifiable, Equatable {
        let id: Int
        let detector: String
        let severity: IssueSeverity
        /// The issue's sentence, unchanged.
        let text: String
        /// "Label: value" for each evidence row, unchanged and in order.
        let evidence: [String]
        /// "0:03, 1:01, 12:02" when the issue has places; nil otherwise. In the
        /// tooltip only: a sentence often says where already.
        let places: String?
        /// The verb, when the app has it: the row shows a button.
        let fixVerb: String?
        /// The fix as words, when it is not a verb the app has.
        let fixWords: String?
        let isPreliminary: Bool

        /// The tooltip: the numbers behind the sentence, where, and who said it.
        var help: String {
            var lines = evidence
            if let places { lines.append("Where: " + places) }
            lines.append("Found by: \(IssueDetectors.displayName(detector))" + (isPreliminary ? " (preliminary)" : ""))
            return lines.joined(separator: "\n")
        }
    }

    /// "3 issues", "No issues found", "Not checked yet"…
    let headline: String
    let worst: IssueSeverity?
    let isPreliminary: Bool
    let isChecked: Bool
    let rows: [Row]
    let notes: [Row]
    /// "Checked: sound (v2), structure (v2). Not checked: picture."
    let checkedLine: String

    static let preliminaryWord = "preliminary"
    static let preliminaryHelp = "These checks are new and have not been declared right yet: read each line as a "
        + "pointer to look or listen, not as a verdict."
    /// At most this many places are written out in a row's tooltip.
    static let maxPlaces = 5

    /// Shown instead of "Not checked yet" when the store could not read
    /// what is stored: nothing is known, so nothing is claimed.
    static let unknownHeadline = "Issues: stored results could not be read"

    /// `storedKnown`: false when the keeper could not read its table
    /// (`IssueRunStore.isKnown`). A list with runs shows as it is.
    init(list: IssueList, storedKnown: Bool = true, fixVerbs: Set<String> = Set(IssueFixVerbs.inApp.keys)) {
        headline = !storedKnown && !list.isChecked ? Self.unknownHeadline : list.headline
        worst = list.worst
        isPreliminary = list.isPreliminary
        isChecked = list.isChecked
        rows = list.issues.map { Self.row($0, fixVerbs: fixVerbs) }
        notes = list.notes.map { Self.row($0, fixVerbs: fixVerbs) }
        checkedLine = list.checkedLine
    }

    /// The header after the dot: "3 issues · preliminary".
    var header: String {
        isPreliminary ? "\(headline) \u{00B7} \(Self.preliminaryWord)" : headline
    }

    /// "Notes (2)".
    var notesTitle: String { "Notes (\(notes.count))" }

    static func row(_ row: IssueList.Row, fixVerbs: Set<String>) -> Row {
        let fix = row.issue.fix.flatMap { $0.isEmpty ? nil : $0 }
        let isVerb = fix.map(fixVerbs.contains) ?? false
        return Row(id: row.id, detector: row.detector, severity: row.issue.severity, text: row.issue.sentence,
                   evidence: row.issue.evidence.map { "\($0.label): \($0.value)" },
                   places: row.issue.places(limit: maxPlaces),
                   fixVerb: isVerb ? fix : nil, fixWords: isVerb ? nil : fix,
                   isPreliminary: row.isPreliminary)
    }

    /// The runs to show NOW: the stored ones, with the report card's run
    /// taken from the card as the record holds it at this moment. Verify can
    /// be run again after a check; the list must not show an older card's
    /// rows above the newer card (review 2026-11-30). A file nothing has
    /// checked stays "Not checked yet": a card alone does not make a list.
    /// Pure; O(rows of one card).
    static func currentRuns(stored: [DetectorRun], card: MediaReportCard?, fileSizeBytes: Int64) -> [DetectorRun] {
        guard !stored.isEmpty, let card else { return stored }
        let current = CheckMediaIssueAdapter.run(card, fileSizeBytes: fileSizeBytes)
        if let index = stored.firstIndex(where: { $0.detector == CheckMediaIssueAdapter.name }) {
            guard stored[index] != current else { return stored }
            var runs = stored
            runs[index] = current
            return runs
        }
        return stored + [current]
    }

    /// Broken red, significant orange, minor yellow; nil (no colour) for a
    /// note and for no issue at all.
    static func color(_ severity: IssueSeverity?) -> Color? {
        switch severity {
        case .broken: return .red
        case .significant: return .orange
        case .minor: return .yellow
        case .note, nil: return nil
        }
    }

    /// The colour's name, for accessibility and tests (a Color cannot be compared reliably).
    static func colorName(_ severity: IssueSeverity?) -> String {
        switch severity {
        case .broken: return "red"
        case .significant: return "orange"
        case .minor: return "yellow"
        case .note, nil: return "none"
        }
    }
}

/// The list itself, without a section title: the Inspector wraps it in its
/// "Issues" section; Get Info draws it under its own heading.
struct IssuesSectionView: View {
    @ObservedObject var store: IssueRunStore
    /// The selected file's whole-file digest (CatalogCommit.digest), nil = none.
    let digest: String?
    /// The record's report card as it is now, and the file's size: the
    /// card's rows are read from it at display time (never an older run's).
    var card: MediaReportCard?
    var fileSizeBytes: Int64 = 0
    /// Starts a fix verb (the host opens Repair…). nil = the fix is shown as words.
    var onFix: ((String) -> Void)?
    var font: Font = .system(size: 11)

    var body: some View {
        // O(1) by digest; the list is this one file's few runs.
        let runs = IssuesSectionModel.currentRuns(stored: store.runs(for: digest), card: card, fileSizeBytes: fileSizeBytes)
        // The column's own predicate (IssueRunStore.knows): one rule for what is shown as known.
        let model = IssuesSectionModel(list: IssueList(runs: runs), storedKnown: store.knows(digest))
        VStack(alignment: .leading, spacing: 5) {
            header(model)
            ForEach(model.rows) { row in
                issueRow(row)
            }
            if !model.notes.isEmpty {
                DisclosureGroup(model.notesTitle) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.notes) { note in
                            Text(note.text)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help(note.help)
                        }
                    }
                    .padding(.top, 2)
                }
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("issues.notes")
            }
            Text(model.checkedLine)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("issues.checked")
        }
        .font(font)
        .accessibilityIdentifier("issues.section")
    }

    private func header(_ model: IssuesSectionModel) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(IssuesSectionModel.color(model.worst) ?? Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
                .accessibilityLabel("Worst: \(IssuesSectionModel.colorName(model.worst))")
            Text(model.headline)
                .fontWeight(.semibold)
            if model.isPreliminary {
                Text(IssuesSectionModel.preliminaryWord)
                    .foregroundStyle(.secondary)
                    .help(IssuesSectionModel.preliminaryHelp)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("issues.header")
    }

    private func issueRow(_ row: IssuesSectionModel.Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // The colour is a dot; the words stay in the primary colour (yellow text cannot be read on white).
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Circle()
                    .fill(IssuesSectionModel.color(row.severity) ?? Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(row.severity.rawValue)
                Text(row.text)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .help(row.help)
            if let verb = row.fixVerb, let onFix {
                Button(verb + "\u{2026}") { onFix(verb) }
                    .buttonStyle(.link)
                    .help(IssueFixVerbs.inApp[verb] ?? "")
                    .accessibilityIdentifier("issues.fix")
            } else if let words = row.fixVerb ?? row.fixWords {
                Text("Fix: \(words)")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityIdentifier("issues.row")
    }
}
