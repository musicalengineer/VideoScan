// ArchiveAngelPromoter.swift
// Archive Angel — Stage 2 executor (archive_angel_design.md, retired — git show f82bbd69^:docs/archive_angel_design.md §6).
//
// The review sheet IS the confirmation, so this goes straight from the
// reviewed plan to the existing Promote job (buildPromotePlan →
// startPromote) — never through `requestPromote`, which would present a
// second confirmation sheet. Before anything is enqueued every selected
// original is re-identified against the catalog and the disk (codex
// #1239 guardrail 1): a file that changed since preparation is refused
// row by row, never silently promoted. Buffer companions are deleted
// only after the Promote job reports the original AND every intended
// companion landed (guardrail 2); anything else keeps its buffer folder
// and its reason.

import Foundation
import Combine
import VideoScanCore

@MainActor
final class ArchiveAngelPromoter: ObservableObject {

    /// The Promote job this promoter launched (nil until `promote` runs).
    @Published private(set) var job: PromoteToArchiveJob?
    private var watchers: [AnyCancellable] = []

    /// Promoters with a promote in flight, kept alive until they settle
    /// (audit #3): the view that made one can go away mid-promote — the
    /// Archive tab's list drops a batch the moment it reads `.promoting` —
    /// and settling must not go with it.
    private static var inFlight: [UUID: ArchiveAngelPromoter] = [:]

    // MARK: Pure rules

    /// "1994-11-24" → .day, "1994-11"/"November 1994" → .month, "1994" → .year,
    /// "1990s" → .decade; nil for empty or unparseable text (an unparseable
    /// string is NOT an override — same rule as the promote sheet).
    nonisolated static func dateHint(from raw: String?) -> ArchiveDateHint? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let hint = ArchiveDateEntry.parse(trimmed)?.hint { return hint }
        // "1990-1999" — the decade folder's own spelling.
        let parts = trimmed.split(separator: "-").map(String.init)
        if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]),
           a % 10 == 0, b == a + 9, (1800...2200).contains(a) {
            return .decade(startYear: a)
        }
        return nil
    }

    /// Whose date a row's proposed date is (codex r1 #4): the row's EXPLICIT
    /// source, set where the value was set — never inferred from equality
    /// with a machine date. A copy's date (with the copy named), a date the
    /// person typed, or nil for the machine's own proposal (placement only —
    /// never written as a user date). An older plan without a source is the
    /// machine's.
    nonisolated static func dateSource(entry: ArchiveAngelPlan.Entry, hint: ArchiveDateHint?) -> ArchiveDateSource? {
        guard hint != nil else { return nil }
        switch entry.proposedDateSource {
        case .typed?: return .typed
        case .fromCopy?:
            guard let fact = entry.inheritedDate else { return .typed }
            return .copy(filename: fact.fromFilename, known: fact.confidence == UserDateConfidence.known.rawValue)
        case .machine?, nil: return nil
        }
    }

    /// Role label for a companion's naming row in the archive manifest.
    nonisolated static func roleLabel(for kind: ArchiveAngelPlan.StepKind) -> String? {
        switch kind {
        case .accessCopy: return "Access copy"
        case .losslessCopy: return "Lossless copy"
        case .balanceAudio: return "Balanced audio"
        case .verifyAudio: return nil
        }
    }

    /// The stem the archive filename should carry, or nil to keep the
    /// file's own stem. The extension is never part of the title.
    nonisolated static func archiveTitle(from proposedName: String) -> String? {
        let stem = (proposedName as NSString).deletingPathExtension
        return VideoScanModel.normalizedTitle(stem)
    }

    /// Identity re-check for one entry. nil = the original is exactly what
    /// was prepared; otherwise the precise refusal reason.
    static func identityProblem(for entry: ArchiveAngelPlan.Entry, model: any AngelCatalog,
                                fileManager fm: FileManager = .default) -> String? {
        guard let rec = model.record(forID: entry.id) else {
            return "The catalog record is gone — was the file purged or the volume removed?"
        }
        if !VideoScanModel.samePath(rec.fullPath, entry.sourcePath) {
            // followRenames() runs first; reaching here means the file at
            // the record's new path is not the one that was prepared.
            return "The record now points at \(rec.fullPath) but that file is not the one prepared "
                + "(size or content hash differ) — discard the row or prepare again"
        }
        guard fm.fileExists(atPath: entry.sourcePath) else {
            return "Source file not found at \(entry.sourcePath)"
        }
        // attributesOfItem is lstat: a symlinked source (~/Movies → the
        // Projects volume after the 8/31 move) measured 62 bytes and was
        // refused as "size changed". Measure the file the link points at.
        let resolved = URL(fileURLWithPath: entry.sourcePath).resolvingSymlinksInPath().path
        let attrs = (try? fm.attributesOfItem(atPath: resolved)) ?? [:]
        let sizeNow = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        if sizeNow != entry.sizeBytes {
            return "Source size changed since preparation (\(entry.sizeBytes) → \(sizeNow) bytes)"
        }
        if rec.sizeBytes != entry.sizeBytes {
            return "Catalog size differs from the prepared size (\(entry.sizeBytes) vs \(rec.sizeBytes) bytes)"
        }
        if !entry.sourceContentHash.isEmpty, !rec.contentHash.isEmpty,
           entry.sourceContentHash != rec.contentHash {
            return "Content hash changed since preparation — the file was rewritten"
        }
        return nil
    }

    /// Companion outcomes that are intended for promotion: done, with a
    /// catalog record and a file still present in the buffer — or, for an
    /// existing companion the Angel reused (S4: an already-balanced copy),
    /// still present where it lives.
    static func promotableCompanions(of entry: ArchiveAngelPlan.Entry, in plan: ArchiveAngelPlan,
                                     fileManager fm: FileManager = .default) -> [ArchiveAngelPlan.StepOutcome] {
        entry.steps.filter { step in
            guard step.state == .done, step.recordID != nil else { return false }
            if let rel = step.outputRelPath {
                return fm.fileExists(atPath: URL(fileURLWithPath: plan.batchDir).appendingPathComponent(rel).path)
            }
            if let existing = step.existingPath { return fm.fileExists(atPath: existing) }
            return false
        }
    }

    // MARK: Landed

    /// Did THIS record's promote reach the archive? Its own promote link
    /// (an archive copy promoted from it — Promote writes one for a copy
    /// AND for an adoption) or the record itself lies inside the Master
    /// Archive. Never `isArchived`: its content-hash fallback is for
    /// display and worklists, and says yes when identical bytes reached the
    /// archive from ANOTHER batch — recovery then kept facts it should undo
    /// and deleted a buffer it should keep (GH #288, N1016-F2).
    /// Asked through the Angel's seams (AngelCatalog + AngelArchive), not
    /// the concrete model, so the COUPLING ratchet does not grow (10/7
    /// codex batch).
    static func landedInArchive(_ id: UUID, model: any AngelCatalog & AngelArchive) -> Bool {
        guard let rec = model.record(forID: id) else { return false }
        return model.masterArchiveCopy(of: rec) != nil || model.isInsideMasterArchive(path: rec.fullPath)
    }

    /// What landed of one entry's companions. THE companion rule for both
    /// the normal `settle` (landed = the job's outcomes) and the quit
    /// recovery (landed = the catalog) — one function so the two cannot
    /// drift again (GH #288, N1016-F1). Every companion the entry made
    /// (done, with a catalog record) must land before its buffer may go.
    struct CompanionLanding {
        var access = 0, lossless = 0, balanced = 0
        /// Companions that did not land, in step order.
        var missing: [ArchiveAngelPlan.StepOutcome] = []
        var allLanded: Bool { missing.isEmpty }
        var landedCount: Int { access + lossless + balanced }
    }

    static func companionLanding(of entry: ArchiveAngelPlan.Entry, landed: (UUID) -> Bool) -> CompanionLanding {
        var result = CompanionLanding()
        for step in entry.steps where step.state == .done {
            guard let companionID = step.recordID else { continue }
            guard landed(companionID) else { result.missing.append(step); continue }
            switch step.kind {
            case .accessCopy: result.access += 1
            case .losslessCopy: result.lossless += 1
            case .balanceAudio: result.balanced += 1
            case .verifyAudio: break
            }
        }
        return result
    }

    // MARK: Promote

    /// Re-check identities, build the promote plan, start the job. Mutates
    /// `plan` (refused rows → .failed with reason; status → .promoting)
    /// and saves it. Returns the job, or nil when nothing could start
    /// (no master archive, nothing selected) — the plan then says why.
    @discardableResult
    /// `freshFixity`: records whose whole-file fixity a stat confirmed just
    /// before this call (`verifiedFixity`, off the main actor — codex
    /// #1659). Only they may lend through a digest match; empty = none.
    func promote(plan: inout ArchiveAngelPlan, model: VideoScanModel,
                 center: MediaFileOperationsCenter, freshFixity: Set<UUID> = [],
                 onFinished: @escaping @MainActor (ArchiveAngelPlan) -> Void) -> PromoteToArchiveJob? {
        // THE BATCH IS CLAIMED FIRST (QA follow-up 2026-09-24). Clear reads
        // and saves plan.json off the main actor while it holds the batch
        // (codex #1714 R3), and the sheet only closes once it lands — so
        // Promote could start on a batch being discarded, stamping facts
        // and saving a .promoting plan over the .discarded one. An atomic
        // claim (not isLive-then-begin) makes the two exclusive. Refused:
        // nothing stamped, nothing saved, the plan untouched, the other
        // holder's claim left as it was. Held through setup and handed to
        // the job on start; every early return below releases it.
        let claimedDir = plan.batchDir
        guard ArchiveAngelLiveBatches.claim(claimedDir) else {
            let line = "Archive Angel: Promote refused — this batch is being cleared or worked on right now; "
                + "nothing was changed (\((claimedDir as NSString).lastPathComponent))"
            model.log(line)
            appLog.write(line)
            return nil
        }
        var claimHandedToJob = false
        defer { if !claimHandedToJob { ArchiveAngelLiveBatches.end(claimedDir) } }
        guard model.masterArchiveRootPath != nil else {
            Self.note("Archive Angel: Promote refused — no Master Archive designated", plan: &plan, model: model)
            ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
            return nil
        }
        // A catalog rename since preparation is followed, not refused
        // (Rick 2026-09-10); only a changed file is refused below.
        for line in Self.followRenames(plan: &plan, model: model) { model.log(line); appLog.write(line) }
        guard Self.settlePreviousUndo(plan: &plan, catalog: model) else { return nil }

        let selection = Self.gatherSelected(plan: &plan, catalog: model, freshFixity: freshFixity,
                                            isDateReadOnly: { model.isDateReadOnly($0) })
        guard !selection.ids.isEmpty, var promotePlan = model.buildPromotePlan(recordIDs: selection.ids) else {
            Self.note("Archive Angel: Promote — nothing to promote", plan: &plan, model: model)
            for line in Self.settleStampedFacts(plan: &plan, landed: { _ in false }, catalog: model, ledger: model) {
                Self.note(line, plan: &plan, model: model)
            }
            ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
            return nil
        }
        selection.carry(into: &promotePlan)
        // Each row's own "Archive anyway (I know this file)" — the job
        // refuses a flawed file without it (PromoteToArchiveJob+Issues).
        promotePlan.acknowledgedFlawed = Self.acknowledgedFlawed(plan)
        Self.noteSkips(promotePlan.skipped, plan: &plan, catalog: model)
        guard Self.journalAndAnnounce(plan: &plan, promotePlan: promotePlan, intended: selection.intended,
                                      catalog: model) else { return nil }

        let job = center.startPromote(plan: promotePlan, model: model)
        job.ledgerActor = .angel   // Media Ledger: "archived … (Archive Angel)"
        self.job = job
        var snapshot = plan
        let planID = plan.id, liveDir = claimedDir, intended = selection.intended
        claimHandedToJob = true            // the claim taken above is now the job's; the watcher ends it
        Self.inFlight[planID] = self
        watch(job) { [weak self] in
            guard let self, let job = self.job, !job.state.isActive else { return }
            self.watchers.removeAll()
            Self.settle(plan: &snapshot, job: job, intended: intended, model: model)
            ArchiveAngelLiveBatches.end(liveDir)
            Self.inFlight[planID] = nil
            onFinished(snapshot)
        }
        return job
    }

    /// The row's words when Promote's sound gate refused the original
    /// (PromoteSoundGate.Code): nil for every other refusal. Pure.
    nonisolated static func soundRefusalWords(code: String?, detail: String) -> String? {
        guard let code, let sound = PromoteSoundGate.Code(rawValue: code) else { return nil }
        switch sound {
        case .noTrack, .silent, .pairHalf: return "Needs your OK: no sound — \(detail)"
        // sound-damaged covers real damage, a reference movie and a sound
        // that needs rebuilding; the gate's detail names which (Rick 2026-11-25).
        case .damaged: return "Sound not usable as it stands — \(detail)"
        case .unchecked: return "Could not check the sound — \(detail)"
        }
    }

    /// What the row says, and what the log says, for an original that did
    /// not land: the sound gate's words when it refused, else the reason.
    nonisolated static func notPromotedWords(code: String?, why: String) -> (failure: String, logged: String) {
        if let sound = soundRefusalWords(code: code, detail: why) { return (sound, sound) }
        return ("Original not promoted: \(why)", "original not promoted: \(why)")
    }

    /// A previous attempt's rollback still pending (codex #1654 P1-4):
    /// never stamp over an undo that is not yet durable (codex #1659) —
    /// re-stamping the same value would let a later re-apply undo it.
    /// false = the undo is still being saved; the plan says so, is saved,
    /// and Promote does not start. Through the Angel's seams, like
    /// `landedInArchive`.
    /// The files of the rows the person ticked "Archive anyway (I know this
    /// file)" on, among those Promote will send (selected and ready) — carried into
    /// the promote plan's `acknowledgedFlawed`, which the JOB checks per
    /// file (DECISIONS 2026-11-30). Pure.
    /// A row's files as Promote sends them: the original, then each
    /// companion the batch made (done, with a catalog record). Pure — the
    /// buffer's files are checked at Promote (promotableCompanions).
    static func rowRecordIDs(_ entry: ArchiveAngelPlan.Entry) -> [UUID] {
        [entry.id] + entry.steps.filter { $0.state == .done }.compactMap(\.recordID)
    }

    /// The row's files with how the row names them (nil = the original;
    /// "Access copy", … for a companion). Pure.
    static func rowFiles(_ entry: ArchiveAngelPlan.Entry) -> [(id: UUID, label: String?)] {
        [(entry.id, nil)] + entry.steps.filter { $0.state == .done }.compactMap { step in
            step.recordID.map { ($0, roleLabel(for: step.kind) ?? "Companion") }
        }
    }

    static func acknowledgedFlawed(_ plan: ArchiveAngelPlan) -> Set<UUID> {
        // The row's tick covers each of the row's files, by its own id
        // (Codex #418 F5: a companion is sent and checked too).
        Set(plan.entries.filter { $0.status == .ready && $0.selected && $0.archiveAnyway == true }.flatMap(rowRecordIDs))
    }

    /// Promote waits while a row it would send is significant or broken
    /// and not acknowledged — the Promote sheet's rule (PromoteIssues),
    /// per row. Not checked and unknown never wait. Pure.
    static let issuesBlockHelp = "A selected file has a significant or broken issue — tick its "
        + "“\(PromoteIssuesAcknowledgeToggle.label)”, or untick the file."

    static func issuesBlockPromote(plan: ArchiveAngelPlan, issues: PromoteIssues) -> Bool {
        let sending = plan.entries.filter { $0.status == .ready && $0.selected }.flatMap(rowRecordIDs)
        return !issues.unacknowledgedFlawed(among: sending, acknowledged: acknowledgedFlawed(plan)).isEmpty
    }

    static func settlePreviousUndo(plan: inout ArchiveAngelPlan,
                                   catalog: any AngelCatalog & AngelArchive & AngelLedger) -> Bool {
        if hasAwaitingRestores(plan), let disk = try? ArchiveAngelPlanStore.load(batchDir: plan.batchDir) {
            // Entries the acknowledged save already cleared on disk are done.
            for i in plan.entries.indices {
                let onDisk = disk.entries.first { $0.id == plan.entries[i].id }?.stampedFacts ?? []
                let left = (plan.entries[i].stampedFacts ?? []).filter { $0.awaitingSave != true || onDisk.contains($0) }
                plan.entries[i].stampedFacts = left.isEmpty ? nil : left
            }
        }
        guard hasPendingRestores(plan) else { return true }
        for line in settleStampedFacts(plan: &plan, landed: { landedInArchive($0, model: catalog) },
                                       catalog: catalog, ledger: catalog) {
            note(line, plan: &plan, catalog: catalog)
        }
        guard hasAwaitingRestores(plan) else { return true }
        note("Archive Angel: Promote not started — the previous attempt's undo is still being saved to the catalog; "
             + "press Promote again in a moment", plan: &plan, catalog: catalog)
        ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
        return false
    }

    /// What the selected, ready rows hand to the Promote job: the record
    /// ids (each original, then its promotable companions), the archive
    /// title, date and date source each carries (a companion inherits its
    /// original's), the companions' role labels, and original → companion
    /// ids for the settle.
    struct PromoteSelection {
        var ids: [UUID] = []
        var titles: [UUID: String] = [:]
        var dates: [UUID: ArchiveDateHint] = [:]
        var sources: [UUID: ArchiveDateSource] = [:]
        var roles: [UUID: String] = [:]
        var intended: [UUID: [UUID]] = [:]   // original → companion record ids

        func carry(into promotePlan: inout ArchivePromotePlan) {
            promotePlan.archiveTitles = titles
            promotePlan.archiveDateOverrides = dates
            promotePlan.archiveDateSources = sources
            promotePlan.roleLabels = roles
        }
    }

    /// Every selected, ready row: identity re-checked (a changed original
    /// is refused — the row fails with the reason), its names, dates and
    /// companions gathered, and the family's facts stamped onto it.
    static func gatherSelected(plan: inout ArchiveAngelPlan, catalog: any AngelCatalog, freshFixity: Set<UUID>,
                               isDateReadOnly: (VideoRecord) -> Bool) -> PromoteSelection {
        var selection = PromoteSelection()
        // Rick's hand-entered facts ride the promote (S4 fix — the retired
        // Helper's rule): built lazily, one family index per Promote.
        var familyIndex: ArchiveAngelCopyFamily.Index?
        for i in plan.entries.indices where plan.entries[i].selected && plan.entries[i].status == .ready {
            let entry = plan.entries[i]
            if let problem = identityProblem(for: entry, model: catalog) {
                plan.entries[i].status = .failed
                plan.entries[i].failure = problem
                note("Archive Angel: refused \(entry.filename) — \(problem)", plan: &plan, catalog: catalog)
                continue
            }
            let companionIDs = addRow(entry, in: plan, to: &selection)
            stampFamilyFacts(entry: i, companionIDs: companionIDs, plan: &plan, catalog: catalog,
                             freshFixity: freshFixity, isDateReadOnly: isDateReadOnly, familyIndex: &familyIndex)
        }
        return selection
    }

    /// One row into the selection: the original and its promotable
    /// companions, each companion carrying the original's title, date and
    /// date source, plus its own role label. Returns the companion ids.
    static func addRow(_ entry: ArchiveAngelPlan.Entry, in plan: ArchiveAngelPlan,
                    to s: inout PromoteSelection) -> [UUID] {
        s.ids.append(entry.id)
        if let t = archiveTitle(from: entry.proposedName) { s.titles[entry.id] = t }
        let hint = dateHint(from: entry.proposedDate)
        if let hint { s.dates[entry.id] = hint }
        let source = dateSource(entry: entry, hint: hint)
        if let source { s.sources[entry.id] = source }
        var companionIDs: [UUID] = []
        for step in promotableCompanions(of: entry, in: plan) {
            guard let cid = step.recordID else { continue }
            s.ids.append(cid)
            companionIDs.append(cid)
            if let hint { s.dates[cid] = hint }
            if let source { s.sources[cid] = source }
            if let t = s.titles[entry.id] { s.titles[cid] = t }
            if let role = roleLabel(for: step.kind) { s.roles[cid] = role }
        }
        s.intended[entry.id] = companionIDs
        return companionIDs
    }

    /// Stamp the family's date / place / attestations onto the original
    /// and its companions before the job reads them (the manifest row
    /// carries them). Never over a record's own value. Identity relatives
    /// only; what is replaced is kept on the row so a promote that never
    /// lands is undone (QA on S4).
    static func stampFamilyFacts(entry i: Int, companionIDs: [UUID], plan: inout ArchiveAngelPlan,
                                 catalog: any AngelCatalog, freshFixity: Set<UUID>,
                                 isDateReadOnly: (VideoRecord) -> Bool,
                                 familyIndex: inout ArchiveAngelCopyFamily.Index?) {
        let entry = plan.entries[i]
        guard let original = catalog.record(forID: entry.id) else { return }
        let index = familyIndex ?? ArchiveAngelCopyFamily.Index(catalog: catalog)
        familyIndex = index
        let relatives = ArchiveAngelFamilyFacts.relatives(of: original, index: index, catalog: catalog,
                                                          fresh: freshFixity)
        let companions = companionIDs.compactMap { catalog.record(forID: $0) }
        let stamped = ArchiveAngelFamilyFacts.stamp(entry: entry, original: original,
                                                    companions: companions, relatives: relatives,
                                                    isDateReadOnly: isDateReadOnly)
        if !stamped.facts.isEmpty {
            plan.entries[i].stampedFacts = (plan.entries[i].stampedFacts ?? []) + stamped.facts
        }
        for line in stamped.lines { note(line, plan: &plan, catalog: catalog) }
    }

    /// Rows Promote itself refuses (already archived, purged, offline…):
    /// an original's row fails with the reason; a companion is noted.
    static func noteSkips(_ skipped: [(id: UUID, filename: String, reason: ArchivePromotePlan.Skip)],
                          plan: inout ArchiveAngelPlan, catalog: any AngelCatalog) {
        for skip in skipped {
            let reason = VideoScanModel.skipReasonLabel(skip.reason)
            if let i = plan.entries.firstIndex(where: { $0.id == skip.id }) {
                plan.entries[i].status = .failed
                plan.entries[i].failure = "Promote skipped it: \(reason)"
                note("Archive Angel: \(skip.filename) — Promote skipped it: \(reason)", plan: &plan, catalog: catalog)
            } else {
                note("Archive Angel: companion \(skip.filename) skipped by Promote — \(reason)", plan: &plan, catalog: catalog)
            }
        }
    }

    /// The plan IS the rollback journal (stampedFacts): no durable journal,
    /// no promote (codex #1654 P1-4). Saved as `.promoting`; on failure the
    /// status is restored and every stamp undone in this same main-actor
    /// turn, before any debounced catalog save (false = refused, nothing
    /// copied). On success the start line is noted and saved.
    static func journalAndAnnounce(plan: inout ArchiveAngelPlan, promotePlan: ArchivePromotePlan,
                                   intended: [UUID: [UUID]], catalog: any AngelCatalog) -> Bool {
        let statusBefore = plan.status
        plan.status = .promoting
        let originals = intended.count, companions = intended.values.reduce(0) { $0 + $1.count }
        let startLine = "Archive Angel: Promote started — \(originals) original(s) + \(companions) companion(s), "
            + "\(promotePlan.skipped.count) skipped by Promote, \(ByteCountFormatter.string(fromByteCount: plan.bytesToCopy, countStyle: .file)) to copy"
        guard ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote") else {
            plan.status = statusBefore
            let restored = plan.entries.reduce(0) { n, e in
                n + ArchiveAngelFamilyFacts.restore(e.stampedFacts ?? [], record: { catalog.record(forID: $0) }).count
            }
            for i in plan.entries.indices { plan.entries[i].stampedFacts = nil }
            note("Archive Angel: Promote refused — the batch's plan.json (its rollback journal) could not be saved; "
                 + "\(restored) inherited value(s) undone, nothing copied", plan: &plan, catalog: catalog)
            return false
        }
        note(startLine, plan: &plan, catalog: catalog)
        ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
        return true
    }

    /// Fold the Promote job's per-file outcomes back into the plan.
    static func settle(plan: inout ArchiveAngelPlan, job: PromoteToArchiveJob,
                       intended: [UUID: [UUID]], model: VideoScanModel) {
        // Keyed by RECORD, never filename (audit P0 #2, 2026-09-19): two
        // rows both named 00000.MTS used to take each other's outcome — a
        // failed one marked promoted with the other's path and its buffer
        // deleted — and same-named companions collided the same way.
        var landed: [UUID: String] = [:]      // record → relPath
        var problems: [UUID: String] = [:]    // record → reason
        var refusalCodes: [UUID: String] = [:]   // record → Promote's refusal code
        for o in job.outcomes {
            guard let id = o.recordID else { continue }
            switch o.kind {
            case .promoted, .adopted: landed[id] = o.detail
            case .skipped, .failed:
                problems[id] = o.detail
                refusalCodes[id] = o.refusalCode
            }
        }
        var report = plan.report ?? ArchiveAngelPlan.Report()
        for i in plan.entries.indices where plan.entries[i].status == .ready && plan.entries[i].selected {
            let entry = plan.entries[i]
            guard intended[entry.id] != nil else { continue }   // never enqueued
            guard let rel = landed[entry.id] else {
                let why = problems[entry.id] ?? Self.terminalReason(job)
                // The Angel cannot ask (Rick 2026-11-10): a file Promote's
                // sound gate refused is reported in the Angel's own words,
                // never promoted, its buffer kept.
                let words = Self.notPromotedWords(code: refusalCodes[entry.id], why: why)
                plan.entries[i].failure = words.failure
                Self.note("Archive Angel: \(entry.filename) — \(words.logged)", plan: &plan, model: model)
                report.failed.append(entry.filename)
                continue
            }
            let made = Self.companionLanding(of: entry, landed: { landed[$0] != nil })
            if let missing = made.missing.last, let companionID = missing.recordID {
                plan.entries[i].failure = "\(missing.kind.label) not promoted: \(problems[companionID] ?? Self.terminalReason(job))"
            }
            plan.entries[i].promotedRelPath = rel
            let landedLine = "Archive Angel: \(entry.filename) → \(rel)"
                + (made.allLanded ? " with \(made.landedCount) companion(s)" : " — " + (plan.entries[i].failure ?? "companion missing"))
            Self.note(landedLine, plan: &plan, model: model)
            if made.allLanded {
                plan.entries[i].status = .promoted
                plan.entries[i].failure = nil
                report.promotedOriginals += 1
                report.accessCopies += made.access
                report.losslessCopies += made.lossless
                report.balancedAudio += made.balanced
                if entry.companionsMade.isEmpty { report.originalOnly.append(entry.filename) }
                ArchiveAngelPlanStore.removeEntryFolder(plan, entry: entry)
            } else {
                // Original landed, a companion did not: the row stays
                // reviewable with its buffer intact so a retry can finish.
                report.failed.append(entry.filename)
            }
        }
        // The user's own skips are part of the batch's story, kept apart
        // from `failed` (Rick 2026-09-13): "3 skipped", never "3 failed".
        let skipped = plan.entries.filter { $0.status == .skipped }.map(\.filename)
        report.skippedByUser = skipped.isEmpty ? nil : skipped
        // Inherited facts: kept (and ledgered) where the record landed,
        // undone where it did not — refused, cancelled, failed (QA on S4).
        for line in Self.settleStampedFacts(plan: &plan, landed: { landed[$0] != nil }, catalog: model, ledger: model) {
            Self.note(line, plan: &plan, model: model)
        }
        plan.report = report
        plan.status = plan.readyCount == 0 ? .promoted : .ready
        plan.finishedAt = Date()
        Self.note("Archive Angel: " + report.summary, plan: &plan, model: model)
        ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
    }

    /// Batches left `.promoting` that nothing in this app is promoting — a
    /// quit or crash mid-promote (audit #3). The Promote job writes the
    /// catalog itself, so the catalog is the truth: a row whose original
    /// AND every companion landed (`landedInArchive`, `companionLanding` —
    /// the same rules as the normal settle) is promoted and its buffer
    /// folder removed; the rest go back to ready, saying why, buffer kept,
    /// so Promote can be pressed again. Before this they stayed
    /// `.promoting` forever: hidden from the Archive tab, their rows
    /// reserved from every later batch, their gigabytes kept.
    @discardableResult
    static func settleStrandedPromotions(bufferRoot: URL, model: VideoScanModel) -> [String] {
        var lines: [String] = []
        let landed: (UUID) -> Bool = { Self.landedInArchive($0, model: model) }
        for var plan in ArchiveAngelPlanStore.listBatches(bufferRoot: bufferRoot)
            where plan.status != .promoting && !ArchiveAngelLiveBatches.isLive(plan.batchDir) && Self.hasPendingRestores(plan) {
            // codex #1654 P1-4: rollback entries a crash or a failed
            // catalog save left behind are re-applied (compare-before-restore
            // makes this idempotent), then cleared once the catalog is saved.
            let undone = Self.settleStampedFacts(plan: &plan, landed: landed, catalog: model, ledger: model)
            for line in undone { Self.note(line, plan: &plan, model: model) }
            ArchiveAngelPlanStore.saveLogged(plan, context: "pending restore")
            lines.append(contentsOf: undone)
        }
        for var plan in ArchiveAngelPlanStore.listBatches(bufferRoot: bufferRoot)
            where plan.status == .promoting && !ArchiveAngelLiveBatches.isLive(plan.batchDir) {
            lines.append(Self.settleStranded(plan: &plan, landed: landed, catalog: model, ledger: model))
        }
        return lines
    }

    /// One stranded batch, settled against the catalog and saved. Returns
    /// the summary line.
    private static func settleStranded(plan: inout ArchiveAngelPlan, landed: (UUID) -> Bool,
                                       catalog: any AngelCatalog, ledger: any AngelLedger) -> String {
        var promoted = 0, back = 0
        for i in plan.entries.indices where plan.entries[i].status == .ready {
            let entry = plan.entries[i]
            if let why = Self.strandedShortfall(of: entry, landed: landed) {
                plan.entries[i].failure = why
                back += 1
                continue
            }
            plan.entries[i].status = .promoted
            plan.entries[i].failure = nil
            ArchiveAngelPlanStore.removeEntryFolder(plan, entry: entry)
            promoted += 1
        }
        let undone = Self.settleStampedFacts(plan: &plan, landed: landed, catalog: catalog, ledger: ledger)
        for line in undone { Self.note(line, plan: &plan, catalog: catalog) }
        plan.status = plan.readyCount == 0 ? .promoted : .ready
        plan.finishedAt = plan.finishedAt ?? Date()
        let line = "Archive Angel: settled an interrupted promote in \((plan.batchDir as NSString).lastPathComponent) — "
            + "\(promoted) archived, \(back) back to ready"
        Self.note(line, plan: &plan, catalog: catalog)
        ArchiveAngelPlanStore.saveLogged(plan, context: "review/promote")
        return line
    }

    /// Why a stranded row is NOT promoted (nil = its original and every
    /// companion landed, so its buffer may go).
    static func strandedShortfall(of entry: ArchiveAngelPlan.Entry, landed: (UUID) -> Bool) -> String? {
        guard landed(entry.id) else {
            return "Promote was interrupted before this file reached the archive — promote again."
        }
        guard let missing = Self.companionLanding(of: entry, landed: landed).missing.first else { return nil }
        return "\(missing.kind.label) not promoted: Promote was interrupted before it reached the archive — "
            + "its buffer is kept; promote again."
    }

    /// The stat just before Promote stamps (codex #1659): the selected
    /// ready rows and every copy a digest could join them to, checked
    /// against the files NOW, off the main actor. Pass the result to
    /// `promote(…, freshFixity:)` in the same main-actor turn it returns.
    static func verifiedFixity(for plan: ArchiveAngelPlan, catalog: any AngelCatalog) async -> Set<UUID> {
        let targets = plan.entries.filter { $0.selected && $0.status == .ready }
            .compactMap { catalog.record(forID: $0.id) }
        guard !targets.isEmpty else { return [] }
        return await ArchiveAngelFixityCheck.verify(targets: targets, index: ArchiveAngelCopyFamily.Index(catalog: catalog),
                                                    catalog: catalog)
    }

    /// Settle what Promote stamped from the family (QA on S4; durability
    /// codex #1654 P1-4, non-blocking codex #1659 P2). For a record that
    /// `landed`: keep it, write the Media Ledger's dateSet / placeSet line
    /// by the angel, drop the entry. For one that did not: restore the old
    /// value (only if still ours) and KEEP the entry, marked `awaitingSave`,
    /// in the plan (the caller saves the plan — the journal is on disk
    /// before anything else happens). An acknowledged catalog save is then
    /// started OFF the main actor; only when it confirms the restored values
    /// are on disk are those entries removed from the plan on disk
    /// (`acknowledgeRestores`). A crash or a failed save leaves them; every
    /// later settle (Archive-tab refresh, a relaunch) re-applies them
    /// idempotently and tries again. Returns the log lines.
    static func settleStampedFacts(plan: inout ArchiveAngelPlan, landed: (UUID) -> Bool,
                                   catalog: any AngelCatalog, ledger: any AngelLedger) -> [String] {
        var lines: [String] = []
        var awaiting: [ArchiveAngelPlan.StampedFact] = []
        for i in plan.entries.indices {
            guard let facts = plan.entries[i].stampedFacts, !facts.isEmpty else { continue }
            let pending = facts.filter { $0.awaitingSave == true }
            let fresh = facts.filter { $0.awaitingSave != true }
            let kept = fresh.filter { landed($0.recordID) }
            var undo = fresh.filter { !landed($0.recordID) }
            for f in kept {
                guard let r = catalog.record(forID: f.recordID) else { continue }
                switch f.field {
                case .date: ledger.noteUserDateEdited(r, by: .angel)
                case .place: ledger.noteUserPlaceEdited(r, by: .angel)
                case .attestations: break
                }
            }
            if !undo.isEmpty {
                let restored = ArchiveAngelFamilyFacts.restore(undo, record: { catalog.record(forID: $0) })
                lines.append("Archive Angel: \(plan.entries[i].filename) — not promoted: undid \(undo.count) inherited fact(s) "
                             + "on \(restored.count) record(s)")
                for k in undo.indices { undo[k].awaitingSave = true }
            }
            if !pending.isEmpty {
                // A restore not yet acknowledged on disk (a crash, a failed
                // save): apply again — a no-op where it already holds.
                let redone = ArchiveAngelFamilyFacts.restore(pending, record: { catalog.record(forID: $0) })
                if !redone.isEmpty {
                    lines.append("Archive Angel: \(plan.entries[i].filename) — re-applied \(redone.count) pending undo(s) after an interrupted save")
                }
            }
            let stillPending = pending + undo
            plan.entries[i].stampedFacts = stillPending.isEmpty ? nil : stillPending
            awaiting += stillPending
        }
        guard !awaiting.isEmpty else { return lines }
        lines.append("Archive Angel: saving the restored values to the catalog — the undo journal stays in the batch until that save is confirmed")
        let batchDir = plan.batchDir
        Task { @MainActor in
            _ = await acknowledgeRestores(batchDir: batchDir, facts: awaiting, catalog: catalog)
        }
        return lines
    }

    /// Await a durable catalog save (off the main actor), then remove the
    /// acknowledged undo entries from the plan ON DISK. False = not saved;
    /// the entries stay for the next settle. Logged either way.
    @discardableResult
    static func acknowledgeRestores(batchDir: String, facts: [ArchiveAngelPlan.StampedFact],
                                    catalog: any AngelCatalog) async -> Bool {
        let batch = (batchDir as NSString).lastPathComponent
        guard await catalog.saveCatalogAcknowledged() else {
            catalog.angelLog("Archive Angel: \(batch) — the catalog could not be saved; the undo journal is KEPT and re-applied at the next settle")
            return false
        }
        guard var plan = try? ArchiveAngelPlanStore.load(batchDir: batchDir) else {
            catalog.angelLog("Archive Angel: \(batch) — restored values are saved, but the batch's plan could not be re-read to clear its undo journal (re-applying it later is harmless)")
            return true
        }
        let acked = facts
        for i in plan.entries.indices {
            guard var list = plan.entries[i].stampedFacts else { continue }
            list.removeAll { f in f.awaitingSave == true && acked.contains(f) }
            plan.entries[i].stampedFacts = list.isEmpty ? nil : list
        }
        let saved = ArchiveAngelPlanStore.saveLogged(plan, context: "undo journal acknowledged")
        catalog.angelLog("Archive Angel: \(batch) — restored values are on disk; undo journal "
                         + (saved ? "cleared" : "could not be cleared yet (harmless: re-applying is a no-op)"))
        return true
    }

    /// A plan (not in flight) with rollback entries still pending — the
    /// catalog save after a restore failed, or the app stopped first.
    static func hasPendingRestores(_ plan: ArchiveAngelPlan) -> Bool {
        plan.entries.contains { !($0.stampedFacts ?? []).isEmpty }
    }

    /// Undo entries restored in memory but not yet acknowledged on disk.
    static func hasAwaitingRestores(_ plan: ArchiveAngelPlan) -> Bool {
        plan.entries.contains { ($0.stampedFacts ?? []).contains { $0.awaitingSave == true } }
    }

    /// The promoter's ONE log verb (audit P2, Rick 2026-09-19 "tests and
    /// LOGGING … for any actions"): the console, videoscan.log, and the
    /// batch's own plan log — never one without the others.
    static func note(_ line: String, plan: inout ArchiveAngelPlan, model: VideoScanModel) {
        model.log(line)
        appLog.write(line)
        plan.log.append(line)
    }

    /// The same verb through the seam: `angelLog` is console + videoscan.log
    /// (AppConformances), then the plan log.
    static func note(_ line: String, plan: inout ArchiveAngelPlan, catalog: any AngelCatalog) {
        catalog.angelLog(line)
        plan.log.append(line)
    }

    private static func terminalReason(_ job: PromoteToArchiveJob) -> String {
        switch job.state {
        case .failed(let message): return message
        case .cancelled: return "promotion cancelled"
        case .cancelling: return "promotion cancelling"
        case .finished: return "no outcome recorded"
        case .running: return "still running"
        }
    }

    private func watch<J: MediaFileOperationJob>(_ job: J, onChange: @escaping @MainActor () -> Void) {
        watchers.removeAll()
        let c = job.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                onChange()
            }
        watchers.append(c)
        DispatchQueue.main.async(execute: onChange)   // may already be terminal (refused)
    }
}
