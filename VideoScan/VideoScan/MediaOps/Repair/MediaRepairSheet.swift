import AppKit
import SwiftUI

// MARK: - "Repair…" — the one door (Rick 2026-10-08)
//
// "Make a fixed copy of this damaged file next to it, and show me what
// changed."
//
// Top to bottom: the ORANGE "Recommended action" banner (what Verify
// found, the fix in one line); the plan — one checkbox per fix, ticked at
// the app's recommendation, changeable; what happens to picture and sound
// (copied or re-encoded, the expected change); where the copy goes (beside
// the original, or — when the original's drive is protected — a folder
// the person chooses, never a protected one); then the GREEN "Repair Now".
// While it runs and after, the sheet shows the job's progress and the
// before → after card. The same job is in the operations window.
//
// Presented with `.sheet(item:)`. Nothing here writes a file; the job does.

struct MediaRepairSheetRequest: Identifiable {
    let id = UUID()
    let record: VideoRecord
    /// This session's sound diagnosis (Verify full tier / Verify Audio).
    let audioDiagnosis: AudioVerifyDiagnosis?
    /// Hand off to Verify… (after this sheet starts dismissing).
    /// Swift 6: a catalog action a SwiftUI sheet fires — main-actor by type.
    let onVerify: @MainActor () -> Void
    /// Select a row in the catalog (after Link Repaired Copy…).
    var onSelectRecord: (UUID) -> Void = { _ in }
    /// The sound file for "Add its sound from another file", when the
    /// caller already looked (the Verify job's banner, Get Info). nil = the
    /// sheet looks for it itself, for a picture with no sound.
    var soundSource: MediaRepairSoundSource?
}

struct MediaRepairSheet: View {
    @EnvironmentObject private var fileOpsCenter: MediaFileOperationsCenter
    @EnvironmentObject private var model: VideoScanModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    let request: MediaRepairSheetRequest

    @State private var selection: MediaRepairSelection
    @State private var picture: PictureLoad = .notNeeded
    @State private var chosenFolder: URL?
    @State private var folderRefusal: String?
    @State private var job: MediaRepairJob?
    /// Repair Now's dedicated Balance Audio job (raw DV / several sound
    /// tracks — MediaRepairNow.dedicatedBalance).
    @State private var balanceJob: BalanceAudioJob?
    /// The add-sound step's sound file (Rick 2026-10-10): the request's,
    /// else this sheet's own lookup.
    @State private var soundSource: MediaRepairSoundSource?

    enum PictureLoad: Equatable {
        case notNeeded, loading
        /// `keptFrames` = pictures the fix keeps (counted for files with
        /// sound, so the sound can be checked against the shorter picture).
        case ready(MediaRepairPicturePlan, keptFrames: Int?)
        /// Counting the kept pictures (files with sound): 0…1.
        case checking(Double)
        case refused(String)

        var isReady: Bool { if case .ready = self { return true }; return false }
    }

    init(request: MediaRepairSheetRequest) {
        self.request = request
        _soundSource = State(initialValue: request.soundSource)
        _selection = State(initialValue: MediaRepairSelection(offers: Self.offers(for: request,
                                                                                  soundSource: request.soundSource)))
    }

    private var record: VideoRecord { request.record }
    private var card: MediaReportCard? {
        record.mediaReportCard.flatMap { $0.isCurrent(forSizeBytes: record.sizeBytes) ? $0 : nil }
    }
    private var balance: MediaRepairBalanceInput? { MediaRepairBalanceInput(diagnosis: request.audioDiagnosis) }
    /// The plan Repair Now runs. Remove repeated frames rides it only once
    /// its check has finished (the other fixes never wait for it).
    private var recipe: MediaRepairRecipe {
        selection.effectiveRecipe(balance: balance, soundFile: soundSource?.measured?.audio.fullPath,
                                  pictureReady: picture.isReady)
    }

    /// What Repair Now starts.
    private var repairNow: MediaRepairNow {
        selection.repairNow(balance: balance, soundFile: soundSource?.measured?.audio.fullPath,
                            pictureReady: picture.isReady)
    }

    private var isRunning: Bool { job != nil || balanceJob != nil }

    /// Every fix: the card's earned ones first (ticked), then "More
    /// repairs", each available or not with the reason.
    static func offers(for request: MediaRepairSheetRequest,
                       soundSource: MediaRepairSoundSource?) -> [MediaRepairOffer] {
        let r = request.record
        let card = r.mediaReportCard.flatMap { $0.isCurrent(forSizeBytes: r.sizeBytes) ? $0 : nil }
        return MediaRepairPlan.allOffers(for: card, sound: MediaRepairSoundFacts(diagnosis: request.audioDiagnosis),
                                         soundExpected: MediaRepairPlan.soundExpected(for: r),
                                         hasPicture: r.streamType == .videoAndAudio || r.streamType == .videoOnly,
                                         hasSound: r.streamType == .videoAndAudio || r.streamType == .audioOnly,
                                         soundSource: soundSource)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Repair").font(.title2.weight(.semibold)).accessibilityIdentifier("repair.title")
            Text(record.filename).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let job {
                        MediaRepairRunningView(job: job)
                    } else if let balanceJob {
                        MediaRepairBalanceRunningView(job: balanceJob)
                    } else {
                        planBody
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 280, maxHeight: 520)
            buttons
        }
        .padding(24)
        .frame(width: 640)
        // Keyed on the value (GH #552 review): a record re-dated while this
        // sheet is open — the operations window can host it — runs the gate
        // again and rebuilds the plan, instead of "Not looked for…" for good.
        // (`.task(id:)` ≈ cancel-and-restart the coroutine when the key changes.)
        .task(id: MediaRepairPlan.soundExpected(for: record)) {
            await loadSoundSource()
            await loadPicturePlan()
        }
    }

    // MARK: Plan

    @ViewBuilder
    private var planBody: some View {
        if let card {
            MediaRepairBanner(advice: MediaRepairAdvice.advice(for: card, offers: selection.offers,
                                                              balance: balance, sourceName: record.filename))
        } else {
            Label("Not verified yet. Verify the file first and Repair will recommend what to fix — or re-wrap it losslessly below.",
                  systemImage: "info.circle")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        GroupBox("What Repair will do") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(selection.offers.filter { $0.answers != nil }) { offer in fixRow(offer) }
                if selection.offers.allSatisfy({ $0.answers == nil }) {
                    Text("Nothing is ticked yet — Verify recommends what this file needs.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                DisclosureGroup("More repairs") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(selection.offers.filter { $0.answers == nil }) { offer in fixRow(offer) }
                    }
                    .padding(.top, 6)
                }
                .font(.callout)
                .accessibilityIdentifier("repair.moreRepairs")
                Text(selection.isRecommendation ? "Ticked: VideoScan's recommendation." : "You changed the recommendation.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        streamsBox
        destinationBox
        MediaRepairLifecycleSection(record: record, onSelectRecord: request.onSelectRecord)
        if repairNow != .dedicatedBalance { manualStepsBox }
    }

    private var manualStepsBox: some View {
        DisclosureGroup("The same steps by hand (for reference)") {
            ForEach(MediaRepairAdvice.manualSteps(recipe, sourceName: record.filename), id: \.self) { step in
                Text(step).font(.callout.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
    }

    private func fixRow(_ offer: MediaRepairOffer) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(offer.fix.title, isOn: Binding(get: { selection.isOn(offer.fix) && (offer.fix != .removeRepeatedFrames || picture.isReady) },
                                                  set: { selection.set(offer.fix, on: $0) }))
                .disabled(!offer.isAvailable || pictureRefusal(for: offer.fix) != nil)
                .accessibilityIdentifier("repair.fix.\(offer.fix.rawValue)")
            Text(fixDetail(offer))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
        }
    }

    /// Under each checkbox: why it can't run, else what it does — naming
    /// the sound file for Add sound.
    private func fixDetail(_ offer: MediaRepairOffer) -> String {
        if let why = pictureRefusal(for: offer.fix) ?? offer.unavailableReason { return why }
        if offer.fix == .addSound, let p = soundSource?.measured {
            return "From \(p.audio.filename) (\(p.audio.volume)) \u{2014} \(p.reason). " + offer.fix.explanation
        }
        return offer.fix.explanation
    }

    private func pictureRefusal(for fix: MediaRepairFix) -> String? {
        guard fix == .removeRepeatedFrames else { return nil }
        switch picture {
        case .refused(let why): return why
        case .loading: return "Reading the picture's frame rate…"
        case .checking(let f): return "Checking the sound lines up with the cleaned-up picture\u{2026} \(Int((f * 100).rounded()))%"
        default: return nil
        }
    }

    private var streamsBox: some View {
        let plan: MediaRepairPicturePlan? = { if case .ready(let p, _) = picture { return p }; return nil }()
        let lines = MediaRepairSelection.streamLines(recipe, picture: plan)
            + (repairNow == .dedicatedBalance ? [] : recipe.skipped.map { "Not in this pass — \($0.fix.title): \($0.reason)." })
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(lines, id: \.self) { Text($0).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }
    }

    // MARK: Destination

    private var outputName: String {
        if repairNow == .dedicatedBalance, let shape = request.audioDiagnosis?.balanceAnalysis?.shape {
            return MediaRepairOutput.dedicatedBalanceFileName(sourcePath: record.fullPath,
                                                              containerFormat: shape.containerFormat)
        }
        return MediaRepairOutput.fileName(sourcePath: record.fullPath, recipe: recipe, audioCodec: record.audioCodec)
    }

    private var destination: MediaRepairOutput.Destination {
        MediaRepairOutput.destination(sourcePath: record.fullPath, fileName: outputName,
                                      protectionNote: protectionNote(record.fullPath),
                                      workspace: MediaRepairOutput.defaultWorkspace)
    }

    private func protectionNote(_ path: String) -> String? {
        let label = model.archiveVolumeProtection()?.label ?? "the archive volume"
        return model.bulkDeleteRefusal(forPath: path).map { VideoScanModel.bulkDeleteRefusalNote($0, volume: label) }
    }

    /// The one file this run will create; nil = a folder must be chosen.
    private var outputURL: URL? {
        switch destination {
        case .beside(let url): return url
        case .ask: return chosenFolder?.appendingPathComponent(outputName)
        }
    }

    @ViewBuilder
    private var destinationBox: some View {
        switch destination {
        case .beside(let url):
            Text("The repaired copy will be saved as \(url.lastPathComponent), beside the original. The original is never changed.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        case .ask(_, _, let why):
            VStack(alignment: .leading, spacing: 6) {
                Text(why).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Choose Folder\u{2026}") { chooseFolder() }
                        .accessibilityIdentifier("repair.chooseFolder")
                    if let url = outputURL { Text(url.path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle) }
                }
                if let folderRefusal { Text(folderRefusal).font(.callout).foregroundStyle(.red) }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = chosenFolder ?? MediaRepairOutput.defaultWorkspace
        panel.prompt = "Save Here"
        panel.message = "Choose where to save the repaired copy of \(record.filename)"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let candidate = folder.appendingPathComponent(outputName)
        folderRefusal = MediaRepairOutput.refusal(forChosen: candidate, sourcePath: record.fullPath,
                                                  isProtected: { protectionNote($0) })
            ?? (MediaRepairEngine.isFamilyArchivePath(candidate.path) ? "That drive is the family archive — choose a folder on another drive." : nil)
        chosenFolder = folderRefusal == nil ? folder : nil
    }

    // MARK: Buttons

    private var canRun: Bool {
        !isRunning && repairNow != .nothing && outputURL != nil
    }

    private var buttons: some View {
        HStack {
            if !isRunning {
                Button("Cancel") { dismiss() }.keyboardShortcut(.escape)
                if card == nil {
                    Button(CatalogRowMenuText.verify(count: 1)) {
                        VerifyAudioDismissHandoff.perform(dismiss: { dismiss() }, action: request.onVerify)
                    }
                    .accessibilityIdentifier("repair.verifyFirst")
                }
            }
            Spacer()
            if isRunning {
                Button("Show Operations") { MediaFileOperationsWindowOpener.openBehindMain(openWindow) }
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Repair Now") { start() }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canRun)
                    .accessibilityIdentifier("repair.repairNow")
            }
        }
        .controlSize(.large)
    }

    private func start() {
        guard let output = outputURL else { return }
        if repairNow == .dedicatedBalance {
            startDedicatedBalance(output: output)
            return
        }
        let besideOriginal: Bool = { if case .beside = destination { return true }; return false }()
        let fixes = Array(selection.chosen)
        let plannedFrames: Int? = { if case .ready(_, let n) = picture { return n }; return nil }()
        _ = model.noteMissingFileForUserAction(record)
        job = fileOpsCenter.startedByUser { center in
            center.startRepair(record: record, fixes: fixes, output: output,
                               besideOriginal: besideOriginal, model: model,
                               plannedPictureFrames: plannedFrames,
                               addingSound: soundSource?.measured?.audio)
        }
        MediaFileOperationsWindowOpener.openBehindMain(openWindow)
    }

    /// The one Balance Audio engine (startBalanceAudio, as Verify Audio's
    /// and Archive Angel's buttons call it), writing to THIS sheet's
    /// destination — beside the original, or the chosen folder when the
    /// original is protected (the job's publish fallback stays in that
    /// folder). A refused duplicate dispatch returns nil: the sheet stays
    /// on its plan and the log carries the refusal line.
    private func startDedicatedBalance(output: URL) {
        guard let diagnosis = request.audioDiagnosis else { return }
        _ = model.noteMissingFileForUserAction(record)
        balanceJob = fileOpsCenter.startedByUser { center in
            center.startBalanceAudio(record: record, fromDiagnosis: diagnosis, model: model,
                                     plannedOutput: output)
        }
        MediaFileOperationsWindowOpener.openBehindMain(openWindow)
    }

    // MARK: The sound file for a picture with none (Rick 2026-10-10)

    /// Only for a file that lacks sound it should have — the SAME value the
    /// plan above was built with (MediaRepairPlan.soundExpected, GH #552), so
    /// "Looking for its sound file…" is on screen exactly when this runs —
    /// and only when the caller didn't already look: one catalog pass on
    /// main, the decision off it (SoundCopyFinder.loadSoundSource). The plan
    /// is rebuilt with the answer — ticked only on a measured length match.
    /// A present card never hides the live answer (Codex round 3,
    /// 2026-10-24): a verified silent track by today's date is looked for too.
    /// Runs again when the value changes (the task's id): the plan is then
    /// rebuilt either way, so a file re-dated out of — or into — "missing
    /// sound it should have" never keeps the other answer's plan.
    private func loadSoundSource() async {
        if soundSource == nil, MediaRepairPlan.soundExpected(for: record) {
            soundSource = await SoundCopyFinder.loadSoundSource(recordID: record.id, model: model)
        }
        selection = Self.replanned(selection, for: request, soundSource: soundSource)
    }

    /// The selection for today's plan: `current` untouched (the person's
    /// ticks kept) when the offers are the same, else the new plan at its
    /// recommendation. Pure; the tests call it.
    static func replanned(_ current: MediaRepairSelection, for request: MediaRepairSheetRequest,
                          soundSource: MediaRepairSoundSource?) -> MediaRepairSelection {
        let offers = Self.offers(for: request, soundSource: soundSource)
        return offers == current.offers ? current : MediaRepairSelection(offers: offers)
    }

    // MARK: The picture plan (header only, off the main actor)

    /// Only when Verify found repeated frames (the fix is offered and
    /// earned). Runs in this sheet's `.task`: closing the sheet cancels the
    /// task, which kills ffmpeg (ProcessRunner's cancellation handler).
    private func loadPicturePlan() async {
        guard selection.offers.contains(where: { $0.fix == .removeRepeatedFrames && $0.answers != nil && $0.isAvailable }) else {
            picture = .notNeeded
            return
        }
        picture = .loading
        let key = MediaRepairKeptFrameCache.Key(recordID: record.id, sizeBytes: record.sizeBytes)
        picture = await Self.planPicture(path: record.fullPath, durationSeconds: record.durationSeconds,
                                         cacheKey: key, cache: .shared,
                                         onChecking: { f in
                                             // A late progress hop never overwrites the answer.
                                             switch picture {
                                             case .loading, .checking: picture = .checking(f)
                                             default: break
                                             }
                                         })
        if case .refused = picture { selection.set(.removeRepeatedFrames, on: false) }
    }

    /// The justified plan, then — for a file with sound — the kept-picture
    /// count (from this session's cache, else one read-only decode with
    /// progress) and the sound-lines-up check.
    static func planPicture(path: String, durationSeconds: Double, cacheKey: MediaRepairKeptFrameCache.Key,
                            cache: MediaRepairKeptFrameCache,
                            ffmpegPath: String = ToolLocator.ffmpegPath,
                            onChecking: @escaping @MainActor (Double) -> Void) async -> PictureLoad {
        do {
            let summary = try await MediaRepairProbe.summary(path: path, control: nil)
            guard let facts = summary.picture else { return .refused("This file has no picture.") }
            let plan: MediaRepairPicturePlan
            switch MediaRepairPicturePlan.justify(facts) {
            case .success(let p): plan = p
            case .failure(let refusal): return .refused(refusal.reason)
            }
            let sound = summary.streams.filter { $0.codecType == "audio" }.map(\.durationSeconds)
            guard !sound.isEmpty else { return .ready(plan, keptFrames: nil) }
            let kept: Int
            if let cached = cache.count(for: cacheKey) {
                kept = cached
            } else {
                onChecking(0)
                kept = try await MediaRepairProbe.keptFrameCount(
                    path: path, control: nil, durationSeconds: durationSeconds, ffmpegPath: ffmpegPath,
                    progress: { f in Task { @MainActor in onChecking(f) } })
                try Task.checkCancellation()
                cache.store(kept, for: cacheKey)
            }
            if let why = MediaRepairSoundAlignment.refusal(soundDurations: sound, keptFrames: kept, rate: plan.rate) {
                return .refused("Not available: \(why).")
            }
            return .ready(plan, keptFrames: kept)
        } catch {
            if Task.isCancelled || error is CancellationError { return .refused("Stopped.") }
            return .refused("The picture couldn't be read (\(error.localizedDescription)).")
        }
    }
}

/// The sheet after Repair Now: the job's progress, then how it ended.
struct MediaRepairRunningView: View {
    @ObservedObject var job: MediaRepairJob

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if job.state.isActive {
                ProgressView(value: job.fraction)
                Text(job.subtitle).font(.callout).foregroundStyle(.secondary)
                Text("You can close this window — the repair keeps going in the operations window.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let comparison = job.comparison {
                MediaRepairComparisonView(comparison: comparison)
                revealButton
            } else {
                Label(job.subtitle, systemImage: Self.icon(job.state))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                revealButton
            }
        }
        .accessibilityIdentifier("repair.running")
    }

    @ViewBuilder
    private var revealButton: some View {
        if case .repaired(let url, _)? = job.outcome {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }

    static func icon(_ state: MediaFileOperationState) -> String {
        switch state {
        case .finished: return "checkmark.circle"
        case .cancelled: return "stop.circle"
        default: return "exclamationmark.triangle"
        }
    }
}

/// The sheet after Repair Now started the dedicated Balance Audio job.
struct MediaRepairBalanceRunningView: View {
    @ObservedObject var job: BalanceAudioJob

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if job.state.isActive {
                ProgressView(value: job.fraction)
                Text(job.subtitle).font(.callout).foregroundStyle(.secondary)
                Text("You can close this window \u{2014} the balance keeps going in the operations window.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Label(job.subtitle, systemImage: MediaRepairRunningView.icon(job.state))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if let url = job.publishedURL {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        }
        .accessibilityIdentifier("repair.running")
    }
}

/// The repair lifecycle, behind the same door (Rick 2026-10-08): link a
/// copy repaired with another tool, or confirm a repaired copy that sounds
/// right. Same model calls the row menu used; nothing new is decided here.
struct MediaRepairLifecycleSection: View {
    @EnvironmentObject private var model: VideoScanModel
    @Environment(\.dismiss) private var dismiss
    let record: VideoRecord
    let onSelectRecord: (UUID) -> Void

    /// Link Repaired Copy… — for a file whose sound Verify called damaged
    /// (the menu item's old condition), not itself a repaired copy.
    private var canLink: Bool {
        record.derivedFrom == nil && !CatalogRowMenuRules.damagedAudio([record]).isEmpty
    }

    /// Confirm — this file IS a repaired copy awaiting "Sounds Good".
    private var canConfirm: Bool {
        record.isAwaitingConfirmation && record.derivedFrom.flatMap { model.record(forID: $0) } != nil
    }

    var body: some View {
        if canLink || canConfirm {
            GroupBox("Repaired copies") {
                VStack(alignment: .leading, spacing: 8) {
                    if canConfirm {
                        Button(CatalogRowMenuText.confirmRepairs(count: 1)) {
                            _ = model.confirmRepairs(repairIDs: [record.id])
                            dismiss()
                        }
                        .accessibilityIdentifier("catalog.row.confirmRepair")
                        Text("You've listened and it sounds right: keep this repaired copy as the one to use. The original is hidden from the everyday view — never deleted — and your tags, notes, people and ratings carry over.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if canLink {
                        Button("Link Repaired Copy\u{2026}") { link() }
                            .accessibilityIdentifier("catalog.row.linkRepairedCopy")
                        Text("Already repaired this file with another tool? Pick that file and it joins the catalog as this one's repaired copy — then confirm it when it sounds right.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
    }

    /// Pick the externally repaired file and adopt it (GH #132 P4 — the
    /// handler that lived in the row menu, unchanged). Failures alert
    /// with the model's message and change nothing.
    private func link() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose the repaired copy of \(record.filename)"
        panel.prompt = "Link Repaired Copy"
        panel.directoryURL = URL(fileURLWithPath: record.directory, isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let originalID = record.id
        Task { @MainActor in
            do {
                let newRec = try await model.adoptExternalRepair(originalID: originalID, fileURL: url)
                onSelectRecord(newRec.id)
                dismiss()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn't Link the Repaired Copy"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }
}
