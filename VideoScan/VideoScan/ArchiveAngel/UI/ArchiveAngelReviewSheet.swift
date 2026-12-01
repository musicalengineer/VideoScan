// ArchiveAngelReviewSheet.swift
// Archive Angel — Stage 2: "Recommended To Be Archived"
// (archive_angel_design.md, retired — git show f82bbd69^:docs/archive_angel_design.md §6). One row per prepared candidate with
// the WHY lines, the companions that were made (and why the others were
// not), an editable archive name, date and notes, and a checkbox. Promote
// hands the selection to ArchiveAngelPromoter → the existing Promote job.
// Cancel keeps the batch (edits persisted). Discard deletes the buffer.

import SwiftUI
import VideoScanCore

/// `.sheet(item:)` payload — id = the plan id so re-presenting the same
/// batch is a no-op for SwiftUI.
struct ArchiveAngelReviewRequest: Identifiable {
    var id: UUID { plan.id }
    let plan: ArchiveAngelPlan

    /// THE way to open Review: on the batch's plan.json, the one truth every
    /// view saves its edits to (Codex #420 F1). When it cannot be read, the
    /// cached batch — WITHOUT any "Archive anyway" tick, which may have been
    /// revoked since (Codex #421 F1): a flawed row asks again. One small
    /// JSON file, read on the click.
    static func fromDisk(_ cached: ArchiveAngelPlan) -> ArchiveAngelReviewRequest {
        if let onDisk = try? ArchiveAngelPlanStore.load(batchDir: cached.batchDir) {
            return ArchiveAngelReviewRequest(plan: onDisk)
        }
        var fallback = cached
        for i in fallback.entries.indices { fallback.entries[i].archiveAnyway = nil }
        return ArchiveAngelReviewRequest(plan: fallback)
    }
}

struct ArchiveAngelReviewSheet: View {
    @EnvironmentObject var model: VideoScanModel
    /// Forwarded to ArchiveAngelPromoter.promote(plan:model:center:) — intentional.
    // vs-lint:disable-next vs-env-object-unused
    @EnvironmentObject var fileOpsCenter: MediaFileOperationsCenter
    @Environment(\.dismiss) private var dismiss

    @State var plan: ArchiveAngelPlan
    @StateObject private var promoter = ArchiveAngelPromoter()
    @State private var showDiscardConfirm = false
    @State private var showRejected = false
    @State private var expandedWhy: Set<UUID> = []
    /// Rick 2026-09-10: a batch that mixed promoted, failed and ready rows
    /// "was very busy, hard to tell which were already archived, rejected".
    /// Only the rows still waiting on a decision show by default.
    @State private var showSettled = false
    /// "Copies…" on a row (S4): Show Copies… presented over this sheet.
    @State private var copiesRequest: ArchiveAngelShowCopiesRequest?
    /// The pre-Promote fixity stat is running (codex #1659).
    @State private var verifyingFixity = false
    /// A Clear is in flight (QA follow-up 2026-09-24): it is async and the
    /// sheet stays open until it lands, so Promote and a second Discard
    /// are disabled meanwhile. The promoter's batch claim is the real
    /// guard; this keeps the buttons from offering what it would refuse.
    @State private var discarding = false
    /// What each row's copies say about its date (Rick 2026-09-27) —
    /// computed once in `.onAppear` (one catalog pass), never in the body.
    @State private var copyChoices: [UUID: PromoteCopiesDateChoice] = [:]
    /// The machine's own date proposal per row ("Promote undated").
    @State private var machineDates: [UUID: String] = [:]
    /// Rows whose one-line copies date the person opened with "change".
    @State private var expandedDates: Set<UUID> = []

    init(plan: ArchiveAngelPlan) {
        _plan = State(initialValue: plan)
    }

    private var isPromoting: Bool { plan.status == .promoting }
    private var isDone: Bool { plan.status == .promoted }
    private var readyEntries: [ArchiveAngelPlan.Entry] { plan.entries.filter { $0.status == .ready } }
    private var settledEntries: [ArchiveAngelPlan.Entry] { plan.entries.filter { $0.status != .ready } }
    private var visibleEntries: [ArchiveAngelPlan.Entry] { showSettled ? plan.entries : readyEntries }
    private var selectedCount: Int { plan.selectedEntries.count }
    private var deselectedCount: Int { readyEntries.count - selectedCount }
    /// Each ready row's issues, as the Promote sheet reads them (DECISIONS
    /// 2026-11-30); a selected flawed row waits for its own tick. O(rows).
    private var issues: PromoteIssues {
        PromoteIssues(recordIDs: readyEntries.flatMap(ArchiveAngelPromoter.rowRecordIDs), store: fileOpsCenter.issueRuns,
                      record: { model.record(forID: $0) })
    }
    private var issuesBlock: Bool { ArchiveAngelPromoter.issuesBlockPromote(plan: plan, issues: issues) }
    private var promoteDisabled: Bool {
        model.isReadOnly || isPromoting || verifyingFixity || discarding || unansweredDates > 0 || issuesBlock
    }
    private var promoteHelp: String { issuesBlock ? ArchiveAngelPromoter.issuesBlockHelp : "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            list
            Divider()
            footer
        }
        .frame(minWidth: 820, idealWidth: 900, minHeight: 520, idealHeight: 640)
        .onAppear {
            // Rows follow catalog renames (Rick 2026-09-10): Show in
            // Catalog → rename → back here shows the new name.
            if !ArchiveAngelPromoter.followRenames(plan: &plan, model: model).isEmpty {
                ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
            }
            loadCopyDates()
        }
        .sheet(item: $copiesRequest) { request in
            ArchiveAngelShowCopiesView(request: request)
        }
        .alert("Discard this batch?", isPresented: $showDiscardConfirm) {
            Button("Discard", role: .destructive) { discard() }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("The prepared companions in the buffer are deleted. Nothing in the catalog or the archive changes — the Angel can run again later.")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Recommended To Be Archived")
                    .font(.system(size: 16, weight: .semibold))
                Text("Considered \(plan.consideredCount) · prepared \(plan.entries.count) of \(plan.requestedCount) requested · \(Self.dateText(plan.createdAt))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !readyEntries.isEmpty, !isPromoting, !isDone {
                Button("Select all") { setAll(true) }
                Button("Select none") { setAll(false) }
            }
        }
        .buttonStyle(.link)
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: Rows

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let issues = self.issues
                ForEach(visibleEntries) { entry in
                    row(entry, files: ArchiveAngelRowIssues.files(of: entry, in: issues))
                    Divider()
                }
                if !settledEntries.isEmpty {
                    settledLine
                }
                if plan.entries.isEmpty {
                    Text("The Angel found nothing to recommend. \(rejectedLine)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(16)
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ entry: ArchiveAngelPlan.Entry, files: [(label: String?, issues: PromoteIssues.Entry)]) -> some View {
        let idx = plan.entries.firstIndex(where: { $0.id == entry.id })
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                if entry.status == .ready, let idx {
                    Toggle("", isOn: $plan.entries[idx].selected)
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                        .disabled(isPromoting || isDone)
                } else {
                    // A row the USER skipped is not a casualty — grey
                    // turn-arrow, never the red octagon of a failure
                    // (Rick 2026-09-13).
                    Image(systemName: Self.settledSymbol(entry.status))
                        .foregroundStyle(Self.settledColor(entry.status))
                        .frame(width: 16)
                        .help(entry.skipNote ?? entry.failure ?? entry.status.rawValue)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(entry.filename)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(Self.durationText(entry.durationSeconds)) · \(MediaBytes.display(entry.sizeBytes))")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Copies…") { copiesRequest = model.archiveAngel.copies(of: entry.id) }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                            .help("Show Copies — which of this recording's copies is the original (read-only)")
                            .accessibilityIdentifier("archiveAngel.row.showCopies")
                        ArchiveAngelRowActions(entry: entry, beforeNavigate: { keepAndClose() })
                        scoreBadge(entry.score)
                    }
                    if let failure = entry.failure {
                        Text(failure)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if entry.status == .skipped, let skipNote = entry.skipNote {
                        Text(skipNote)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let rel = entry.promotedRelPath {
                        Text("→ \(rel)")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.green)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    companionChips(entry)
                    if let proof = entry.balancedCopyProof {
                        // REPORT ONLY (2026-11-18): the proof decides nothing here.
                        Label(proof.line, systemImage: "rectangle.on.rectangle")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .help("Report only — this check changes nothing that is promoted or offered for the Trash."
                                  + (proof.detail.isEmpty ? "" : "\n" + proof.detail.replacingOccurrences(of: " | ", with: "\n")))
                            .accessibilityIdentifier("archiveAngel.row.balancedCopyProof")
                    }
                    if entry.status == .ready, let idx {
                        ArchiveAngelRowIssues(files: files, archiveAnyway: $plan.entries[idx].archiveAnyway,
                                              disabled: isPromoting || isDone)
                        editors(idx, entry: entry)
                    }
                    whyDisclosure(entry)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(entry.status == .failed ? Color.red.opacity(0.06) : Color.clear)
        .opacity(entry.status == .ready && !entry.selected ? 0.55 : 1)
    }

    /// "5 promoted · 3 skipped · 1 failed — Show" under the ready rows.
    private var settledLine: some View {
        let promoted = settledEntries.filter { $0.status == .promoted }.count
        let failed = settledEntries.filter { $0.status == .failed }.count
        let skipped = settledEntries.filter { $0.status == .skipped }.count
        let other = settledEntries.count - promoted - failed - skipped
        var parts: [String] = []
        if promoted > 0 { parts.append("\(promoted) already promoted") }
        if skipped > 0 { parts.append("\(skipped) skipped") }
        if failed > 0 { parts.append("\(failed) failed") }
        if other > 0 { parts.append("\(other) still preparing") }
        return HStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .foregroundStyle(.secondary)
            Text(parts.joined(separator: " · "))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Button(showSettled ? "Hide" : "Show") { showSettled.toggle() }
                .buttonStyle(.link)
                .font(.system(size: 11))
                .accessibilityIdentifier("archiveAngel.showSettled")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Icon/colour for a row that is no longer awaiting a decision.
    static func settledSymbol(_ status: ArchiveAngelPlan.EntryStatus) -> String {
        switch status {
        case .promoted: return "checkmark.seal.fill"
        case .skipped: return "arrow.uturn.forward.circle"
        default: return "xmark.octagon.fill"
        }
    }

    static func settledColor(_ status: ArchiveAngelPlan.EntryStatus) -> Color {
        switch status {
        case .promoted: return .green
        case .skipped: return .secondary
        default: return .red
        }
    }

    private func scoreBadge(_ score: Int) -> some View {
        Text("\(score)")
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(0.18)))
            .help("Evidence points — the number only orders the list; the Why lines are the reasons.")
    }

    private func companionChips(_ entry: ArchiveAngelPlan.Entry) -> some View {
        HStack(spacing: 6) {
            chip("Original", state: .done, note: "Copied source → archive at Promote; never buffered")
            ForEach(entry.steps) { step in
                chip(step.kind.label, state: step.state, note: step.note)
            }
            if entry.isOriginalOnly {
                Text("original only")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
            }
        }
    }

    private func chip(_ label: String, state: ArchiveAngelPlan.StepState, note: String) -> some View {
        let color: Color = {
            switch state {
            case .done: return .green
            case .skipped: return .secondary
            case .failed: return .red
            case .pending: return .yellow
            }
        }()
        let symbol: String = {
            switch state {
            case .done: return "checkmark.circle.fill"
            case .skipped: return "minus.circle"
            case .failed: return "xmark.circle.fill"
            case .pending: return "clock"
            }
        }()
        return HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9))
            Text(label).font(.system(size: 10))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().stroke(color.opacity(0.5), lineWidth: 1))
        .help(note.isEmpty ? label : "\(label): \(note)")
    }

    private func editors(_ idx: Int, entry: ArchiveAngelPlan.Entry) -> some View {
        let ext = (entry.filename as NSString).pathExtension
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("archive name")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .trailing)
                TextField("stem", text: stemBinding(idx, ext: ext))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(maxWidth: 320)
                    .disabled(isPromoting || isDone)
                if !ext.isEmpty {
                    Text(".\(ext.lowercased())")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Text("date")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("YYYY-MM-DD or YYYY", text: dateBinding(idx))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(maxWidth: 150)
                    .disabled(isPromoting || isDone)
                Text(dateGuidance(entry.proposedDate))
                    .font(.system(size: 10))
                    .foregroundStyle(ArchiveAngelPromoter.dateHint(from: entry.proposedDate) == nil
                                     && !(entry.proposedDate ?? "").isEmpty ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            // Facts inherited from another copy of the recording (S4 fix):
            // stamped on Promote, never over the file's own values.
            let inherited = ArchiveAngelFamilyFacts.reviewLine(entry)
            copiesDateRow(idx, entry: entry)
            if !inherited.isEmpty {
                Label(inherited, systemImage: "arrow.triangle.branch")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.leading, 98)
                    .help("This file has none of its own; another copy carries it. Promote writes it onto this file (a date you type above wins).")
                    .accessibilityIdentifier("archiveAngel.row.inherited")
            }
            HStack(spacing: 8) {
                Text("notes")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .trailing)
                TextField("optional — appended to the record's notes", text: $plan.entries[idx].userNotes)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .disabled(isPromoting || isDone)
            }
        }
    }

    private func whyDisclosure(_ entry: ArchiveAngelPlan.Entry) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedWhy.contains(entry.id) },
            set: { if $0 { expandedWhy.insert(entry.id) } else { expandedWhy.remove(entry.id) } }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(entry.evidence.enumerated()), id: \.offset) { _, line in
                    HStack(spacing: 6) {
                        Text(line.line).font(.system(size: 11))
                        Text("+\(line.points)")
                            .font(.system(size: 10, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.leading, 4)
            .padding(.top, 2)
        } label: {
            Text(entry.evidence.first?.line ?? "Why")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: Footer

    private var rejectedLine: String {
        plan.rejectedTotal == 0 ? "" : "\(plan.rejectedTotal) rejected as junk or ineligible."
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("\(readyEntries.count) recommended · \(deselectedCount) deselected · \(MediaBytes.display(plan.bytesToCopy)) to copy")
                    .font(.system(size: 12))
                if plan.rejectedTotal > 0 {
                    Text("· \(plan.rejectedTotal) rejected")
                        .font(.system(size: 12))
                    Button(showRejected ? "Hide" : "Show") { showRejected.toggle() }
                        .buttonStyle(.link)
                        .font(.system(size: 12))
                }
                if plan.overflow > 0 {
                    Text("· \(plan.overflow) more would qualify")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if showRejected {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(plan.rejected.sorted { $0.value > $1.value }, id: \.key) { reason, n in
                        Text("\(n) · \(reason)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 8)
            }
            if let report = plan.report {
                Text(report.summary)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(report.failed.isEmpty ? Color.green : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isPromoting, let job = promoter.job {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(job.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            HStack {
                if !isDone && !isPromoting {
                    Button("Discard batch…", role: .destructive) { showDiscardConfirm = true }
                        .disabled(model.isReadOnly || discarding || verifyingFixity)
                }
                Spacer()
                if isDone {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    // Rick 2026-09-09: "Cancel makes me feel like it might
                    // undo what just happened" — it never did; it is Close.
                    // Never modal over a running promote (Rick 2026-09-20):
                    // the job lives in Media File Operations; Close only
                    // closes the sheet.
                    Button("Close") { keepAndClose() }
                        .keyboardShortcut(.cancelAction)
                        .help("Closes the sheet and keeps the batch — nothing is undone. The remaining rows stay ready under the Archive tab.")
                    if selectedCount == 0 && !isPromoting {
                        // A greyed "Promote 0" after a promote reads as stuck.
                        Button("Done") { keepAndClose() }
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("archiveAngel.done")
                    } else {
                        if unansweredDates > 0 {
                            Text("Choose a date for \(unansweredDates) row\(unansweredDates == 1 ? "" : "s") above")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.orange)
                        }
                        Button("Promote \(selectedCount)") { promote() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(promoteDisabled)
                            .help(promoteHelp)
                            .accessibilityIdentifier("archiveAngel.promote")
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: Actions

    private func setAll(_ on: Bool) {
        for i in plan.entries.indices where plan.entries[i].status == .ready {
            plan.entries[i].selected = on
        }
    }

    private func keepAndClose() {
        // Never save the sheet's copy over a Clear that is landing: it
        // would write the batch back as ready over its .discarded plan.
        if !discarding { ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote") }
        dismiss()
    }

    private func discard() {
        // ONE clear verb (curation Phase 2, 2026-09-19): the angelCleared
        // ledger lines for the undecided rows (half a skip), the plan saved
        // .discarded before anything is deleted, the catalogued companions
        // retired (codex #1572), the folder removed, the log line.
        // Async (codex #1714 R3): the plan read and save run off the main
        // actor; the sheet closes once the decision has landed.
        guard !discarding, !verifyingFixity, !isPromoting else { return }
        discarding = true
        let snapshot = plan
        Task { @MainActor in
            defer { discarding = false }
            let outcome = await model.clearArchiveAngelBatch(snapshot, reason: "discarded by you in the review sheet")
            // `cleared`, not `refusal == nil`: a failed plan save is an error
            // with no refusal, and the sheet's copy must not claim a decision
            // that did not persist (codex review 2026-09-20 #2).
            if outcome.cleared { plan.status = .discarded }
            dismiss()
        }
    }

    /// Stat the rows' whole-file fixity off the main actor first (codex
    /// #1659: only copies whose digest still describes the file may lend
    /// Rick's facts), then promote in the same main-actor turn.
    private func promote() {
        model.archiveAngel.noteInteraction()   // Angel Checks wait while you work (QA MAJOR-2)
        guard !verifyingFixity, !discarding, !issuesBlock else { return }
        verifyingFixity = true
        Task { @MainActor in
            let fresh = await ArchiveAngelPromoter.verifiedFixity(for: plan, catalog: model)
            verifyingFixity = false
            runPromote(freshFixity: fresh)
        }
    }

    private func runPromote(freshFixity: Set<UUID>) {
        for i in plan.entries.indices where plan.entries[i].status == .ready && plan.entries[i].selected {
            let note = plan.entries[i].userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty, let rec = model.record(forID: plan.entries[i].id) {
                // Idempotent (audit P2): a retry after "nothing to promote"
                // used to append the same note again.
                let merged = Self.mergedNotes(existing: rec.userNotes, adding: note)
                if merged != rec.userNotes {
                    rec.userNotes = merged
                    let line = "Archive Angel: review note carried to \(rec.filename)'s catalog notes"
                    model.log(line); appLog.write(line)
                }
            }
        }
        // Phase 1 attention memory: a ready row left unchecked at Promote
        // is a pass on it, the same as Skip — noted ONCE per batch and row.
        Self.noteUncheckedAtPromote(plan: &plan, model: model)
        var working = plan
        let job = fileOpsCenter.startedByUser { center in
            promoter.promote(plan: &working, model: model, center: center, freshFixity: freshFixity) { settled in
                plan = settled
            }
        }
        plan = working
        if job == nil {
            model.log("Archive Angel: nothing was started — " + (working.log.last ?? "see the batch log"))
            return
        }
        // Rick 2026-09-20: "while a promotion is ongoing, the app is locked
        // up in a modal block … there should be a way for this to be in
        // the MFO window." The promote IS an MFO job; the promoter saves
        // the plan at every step and the model offers "Archived — what
        // next?" when it lands, so this sheet has no job left here.
        model.log("Archive Angel: Promote is running in Media File Operations — closing the review; "
                  + "the batch returns to the Archive tab when it lands")
        dismiss()
    }

    /// The unchecked-at-Promote pass, idempotent per (batch, row): every
    /// ready row that is not selected AND has no `uncheckedNotedAt` yet
    /// gets the stamp and one `angelSkipped` ledger line (reason
    /// "unchecked"). A retried Promote (identity refused, nothing to
    /// promote, a failed job) finds the stamp and emits nothing (codex
    /// 2026-09-20 #7).
    ///
    /// ORDER (codex #1714 R2, 2026-09-23): the stamped plan is SAVED FIRST
    /// and the ledger hears of the decision only once that save succeeded.
    /// The old order — stamp in memory, ledger line, then a save whose
    /// failure was ignored — left the stamp only in this sheet: close and
    /// reopen, and the same unchecked row was noted again (codex's probe:
    /// ledger 1 → 2 for one decision), pushing it toward the 90-day rest
    /// rule twice. On a failed save nothing is stamped, nothing is written
    /// to the ledger, and a retry (or a reopen) notes it exactly once. A
    /// crash between the save and the ledger line loses that one line —
    /// the under-count, never the double count.
    /// `save` is the test seam (production: the fsync'd plan store).
    /// Returns the ids noted this time. Main actor; the production path.
    @MainActor
    @discardableResult
    static func noteUncheckedAtPromote(plan: inout ArchiveAngelPlan, model: VideoScanModel,
                                       at now: Date = Date(),
                                       save: (ArchiveAngelPlan) -> Bool = {
                                           ArchiveAngelPlanStore.saveLogged($0, context: "review/promote (unchecked noted)")
                                       }) -> [UUID] {
        var stamped = plan
        var noted: [UUID] = []
        for i in stamped.entries.indices
        where stamped.entries[i].status == .ready && !stamped.entries[i].selected
            && stamped.entries[i].uncheckedNotedAt == nil {
            stamped.entries[i].uncheckedNotedAt = now
            noted.append(stamped.entries[i].id)
        }
        guard !noted.isEmpty else { return [] }
        guard save(stamped) else {
            let line = "Archive Angel: \(noted.count) unchecked row(s) of \(plan.batchID) NOT noted as passed — "
                + "plan.json could not be saved; the next Promote will note them"
            model.log(line)
            appLog.write(line)
            return []
        }
        plan = stamped
        model.ledgerAngelAttention(.angelSkipped, recordIDs: noted, batchID: plan.batchID, reason: "unchecked", at: now)
        return noted
    }

    /// The catalog notes with `adding` appended once — never a second time.
    /// Line-exact (codex #1572): "Grandma birthday" inside "Not Grandma
    /// birthday" is a different note and must still be added.
    nonisolated static func mergedNotes(existing: String, adding: String) -> String {
        let add = adding.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !add.isEmpty else { return existing }
        let lines = existing.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(add) { return existing }
        return existing.isEmpty ? add : existing + "\n" + add
    }

    // MARK: Bindings + text

    private func stemBinding(_ idx: Int, ext: String) -> Binding<String> {
        Binding(
            get: { (plan.entries[idx].proposedName as NSString).deletingPathExtension },
            set: { newStem in
                let cleaned = newStem.replacingOccurrences(of: "/", with: "-")
                plan.entries[idx].proposedName = ext.isEmpty ? cleaned : "\(cleaned).\(ext)"
                plan.entries[idx].userEditedName = true
            })
    }

    private func dateBinding(_ idx: Int) -> Binding<String> {
        Binding(get: { plan.entries[idx].proposedDate ?? "" },
                set: {
                    plan.entries[idx].proposedDate = $0.isEmpty ? nil : $0
                    // Typed by the person (codex r1 #4): Rick's date, whatever its value.
                    plan.entries[idx].proposedDateSource = $0.isEmpty ? nil : .typed
                })
    }

    private func dateGuidance(_ typed: String?) -> String {
        guard let typed, !typed.isEmpty else { return "undated → Undated folder" }
        guard let hint = ArchiveAngelPromoter.dateHint(from: typed) else { return "not a date I understand" }
        return "→ \(hint.filenamePrefix)"
    }

    static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: d)
    }

    static func durationText(_ s: Double) -> String { ArchiveAngelScorer.durationText(s) }
}

// Split from the struct body (type-length lint): same file, so the
// private @State above stays reachable (≈ C++ member functions defined
// outside the class body).
extension ArchiveAngelReviewSheet {

    // MARK: Dates from copies (Rick 2026-09-27)

    /// Selected ready rows whose copies disagree and are not answered yet.
    private var unansweredDates: Int {
        plan.entries.filter { $0.status == .ready && $0.selected
            && ArchiveAngelReviewDates.needsAnswer($0, choice: copyChoices[$0.id]) }.count
    }

    /// ONE catalog pass for every ready row; pre-selects a single known date.
    private func loadCopyDates() {
        let ready = plan.entries.filter { $0.status == .ready }
        let targets = ready.compactMap { model.record(forID: $0.id) }
        let gathered = PromoteCopyDates.gather(for: targets, records: model.records)
        var choices: [UUID: PromoteCopiesDateChoice] = [:]
        var changed = false
        for i in plan.entries.indices where plan.entries[i].status == .ready {
            let entry = plan.entries[i]
            guard let rec = model.record(forID: entry.id), rec.userDate == nil else { continue }
            let machine = ArchiveAngelNaming.proposedDate(
                fromFilenamePrefix: ArchivePathResolver.facts(for: rec).dateHint.filenamePrefix)
            machineDates[entry.id] = machine
            let list = ArchiveAngelReviewDates.candidates(entry: entry, gathered: gathered[entry.id] ?? [],
                                                          volumeOf: { model.record(forID: $0)?.volumeName ?? "" })
            let choice = PromoteCopyDates.decide(list)
            guard choice != .noCopyDates else { continue }
            choices[entry.id] = choice
            let before = plan.entries[i]
            ArchiveAngelReviewDates.applyPreselection(choice, to: &plan.entries[i], machineDefault: machine)
            if plan.entries[i] != before { changed = true }
        }
        copyChoices = choices
        if changed { ArchiveAngelPlanStore.saveLogged(plan, context: "review/copies date") }
    }

    @ViewBuilder
    private func copiesDateRow(_ idx: Int, entry: ArchiveAngelPlan.Entry) -> some View {
        let choice = copyChoices[entry.id]
        let asking = ArchiveAngelReviewDates.needsAnswer(entry, choice: choice) || expandedDates.contains(entry.id)
        if let choice, choice != .noCopyDates {
            VStack(alignment: .leading, spacing: 3) {
                if asking {
                    Text("Its copies say different things (or only estimate) — which date?")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.orange)
                    ForEach(Self.askList(choice)) { d in
                        HStack(spacing: 6) {
                            Button("Use \(UserDateEntry.friendlyDisplay(d.date))") {
                                ArchiveAngelReviewDates.use(d, on: &plan.entries[idx])
                                expandedDates.remove(entry.id)
                            }
                            .font(.system(size: 11))
                            .disabled(isPromoting || isDone)
                            .accessibilityIdentifier("archiveAngel.row.copyDate.use")
                            Text(PromoteCopyDates.askRowText(d))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    HStack(spacing: 8) {
                        Button("Enter a date…") {
                            ArchiveAngelReviewDates.enterDate(on: &plan.entries[idx])
                            expandedDates.remove(entry.id)
                        }
                        Button(machineDates[entry.id].map { "Use the file's own date (\($0))" } ?? "Promote undated") {
                            ArchiveAngelReviewDates.decline(on: &plan.entries[idx], machineDefault: machineDates[entry.id])
                            expandedDates.remove(entry.id)
                        }
                    }
                    .font(.system(size: 11))
                    .disabled(isPromoting || isDone)
                } else if let line = ArchiveAngelReviewDates.line(entry, choice: choice, machineDefault: machineDates[entry.id]) {
                    HStack(spacing: 6) {
                        Label(line, systemImage: "calendar.badge.checkmark")
                            .font(.system(size: 11))
                        Button("change") { expandedDates.insert(entry.id) }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                            .disabled(isPromoting || isDone)
                    }
                }
            }
            .padding(.leading, 98)
        }
    }

    private static func askList(_ choice: PromoteCopiesDateChoice) -> [PromoteCopyDate] {
        switch choice {
        case .ask(let list): return list
        case .preselected(let d, _): return [d]
        case .noCopyDates: return []
        }
    }
}
