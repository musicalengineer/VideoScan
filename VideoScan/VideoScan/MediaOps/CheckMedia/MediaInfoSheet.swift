import SwiftUI

// MARK: - "Get Info…" ⌘I (Rick 2026-10-08; was "Get Media Info…", and
// before that "Audio Info…")
//
// The facts sheet: container, every stream, and the last Verify
// verdict. Presentation only — it writes nothing. One header probe in
// `.task` (sub-second, off the main actor via the @concurrent probe);
// offline files show what the catalog already knows instead.
//
// Shares the MediaFacts model with Check Media and the card view with the
// Check Media job's detail — one model, two views.
//
// Presented with `.sheet(item:)`. Its two buttons hand off to other
// sheets AFTER this one starts dismissing (VerifyAudioDismissHandoff) —
// never a sheet chained on a sheet.

struct MediaInfoRequest: Identifiable {
    let id = UUID()
    let record: VideoRecord
    /// This session's Verify Audio / Check Media sound diagnosis, if any —
    /// carries the per-channel levels and the Balance / Rebuild offers.
    let audioDiagnosis: AudioVerifyDiagnosis?
    /// Swift 6: catalog actions a SwiftUI sheet fires — main-actor by type.
    let onCheckMedia: @MainActor () -> Void
    /// Opens the Repair sheet (the plan) — Get Info's banner buttons. The
    /// argument is the sound file the "No sound" banner found (nil = the
    /// sheet looks itself).
    var onRepair: ((MediaRepairSoundSource?) -> Void)?
    let onSoundDetails: (@MainActor () -> Void)?
    /// "A copy with sound is here" (Rick 2026-10-10): the lookup and its
    /// actions, supplied by the presenter (which owns the model). nil =
    /// the sheet still shows the no-sound warning, without the lookup.
    var soundCopy: SoundCopyHooks?
    /// Check A/V Sync's session results and this file's whole-file digest:
    /// the "Sound & picture timing" line (AVSyncTimingLine). nil = no line.
    var avSyncResults: AVSyncResultStore?
    /// The session's Sound Quality grades: the "Sound quality" line under
    /// it (SoundGradeLine), by the same digest. nil = no line.
    var soundGrades: SoundGradeResultStore?
    /// Check for Issues' runs: the Issues list above the report card
    /// (IssuesSectionView), by the same digest. nil = no list.
    var issueRuns: IssueRunStore?
    var contentDigest: String?
}

/// What Get Info needs to say where the sound is and act on it. Closures,
/// so the sheet itself never touches the catalog.
struct SoundCopyHooks {
    /// Gather on the main actor, decide off it (SoundCopyFinder.load).
    let load: @MainActor () async -> SoundCopyAdvice
    let reveal: (SoundCopyCandidate) -> Void
    let play: (SoundCopyCandidate) -> Void
    // Adding the sound is Repair…'s job (the banner's button) — the one
    // repair door, Rick's 10/8 ruling; there is no Combine button here.
}

struct MediaInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: MediaInfoRequest

    private enum Load {
        case loading
        case loaded(MediaFacts)
        case unavailable(String)
    }
    @State private var load: Load = .loading
    @State private var soundAdvice: SoundCopyAdvice?

    var body: some View {
        // Bound once per body pass: the live answer and the banner it gives.
        let live = liveSound
        let banner = noSoundBanner(live)
        VStack(alignment: .leading, spacing: 14) {
            Text("Media Information")
                .font(.title2.weight(.semibold))
                .accessibilityIdentifier("mediaInfo.title")
            Text(request.record.filename)
                .font(.body.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)

            verdictBox(live, banner: banner)
            soundSection(live, banner: banner)
            repairBanner(live)
            repairedCopyLine
            if let store = request.avSyncResults {
                AVSyncTimingLine(store: store, digest: request.contentDigest)
            }
            if let store = request.soundGrades {
                SoundGradeLine(store: store, digest: request.contentDigest)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    factsBody
                    issuesList      // above the report card (design issues §8.2)
                    if let card = request.record.mediaReportCard {
                        DisclosureGroup("Report card") {
                            MediaReportCardView(card: card).padding(.top, 6)
                        }
                        .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 260, maxHeight: 460)

            buttons
        }
        .padding(24)
        .frame(width: 640)
        .task {
            await loadFacts()
            await loadSoundAdvice()
        }
    }

    // MARK: Issues

    /// The same list the Inspector shows first, read O(1) by this file's
    /// digest. Its fix button hands off to Repair… like the banner's.
    @ViewBuilder
    private var issuesList: some View {
        if let store = request.issueRuns {
            VStack(alignment: .leading, spacing: 6) {
                Text("Issues").font(.callout.weight(.semibold))
                IssuesSectionView(store: store, digest: request.contentDigest,
                                  card: request.record.mediaReportCard, fileSizeBytes: request.record.sizeBytes,
                                  onFix: request.onRepair.map { repair in { _ in handOff { repair(nil) } } },
                                  font: .callout)
            }
            .accessibilityIdentifier("mediaInfo.issues")
        }
    }

    // MARK: Verdict line

    /// The verdict line. A file with no sound (and that should have it)
    /// gets the loud banner with Repair… instead of a plain headline (Rick
    /// 2026-10-10), whether or not it has been verified.
    @ViewBuilder
    private func verdictBox(_ live: LiveSoundPresence, banner: DiagnosticBanner?) -> some View {
        if let banner {
            VStack(alignment: .leading, spacing: 4) {
                DiagnosticBannerView(banner: banner, onAction: bannerHandler)
                if let card = request.record.mediaReportCard {
                    lastChecked(card).padding(.leading, 4)
                }
            }
            .accessibilityIdentifier("mediaInfo.verdict")
        } else if let card = request.record.mediaReportCard {
            // ONE value from the policy — verdict, words and quick-pass
            // together; this view only draws it (review 2026-12-04).
            let shown = SoundPresencePolicy.display(card: card, live: live)
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    // A Sound row stored before 2026-11-25 is shown in today's words.
                    Text(AudioTrouble.displaySoundSentence(shown.headline))
                        .font(.body.weight(.medium))
                    lastChecked(card)
                }
            } icon: {
                MediaVerdictIcon(verdict: shown.verdict, quickPassOnly: shown.isQuickPass)
            }
            .accessibilityIdentifier("mediaInfo.verdict")
        } else {
            Label("Not verified yet — Verify… looks for broken timing, damage and sound problems.",
                  systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// nil when this sheet can't open Repair (then the banner draws no button).
    private var bannerHandler: (@MainActor (DiagnosticAction) -> Void)? {
        guard request.onRepair != nil else { return nil }
        return { bannerAction($0) }
    }

    /// The banner's Repair…: hand off to the Repair sheet with the sound
    /// file the banner found.
    private func bannerAction(_ action: DiagnosticAction) {
        guard case .repair(let prefill) = action, let onRepair = request.onRepair else { return }
        handOff { onRepair(prefill.soundSource) }
    }

    private func lastChecked(_ card: MediaReportCard) -> some View {
        Text("Last checked \(card.checkedAt.formatted(date: .abbreviated, time: .shortened))\(card.isCurrent(forSizeBytes: request.record.sizeBytes) ? "" : " — the file has changed since")")
            .font(.callout).foregroundStyle(.secondary)
    }

    // MARK: Sound (Rick 2026-10-10)

    /// The "No sound" banner: the LIVE assessment decides (GH #370) — a card
    /// row written under an older date or pairing is evidence, not the
    /// verdict — with where the sound is once the lookup has answered.
    /// O(card rows).
    private func noSoundBanner(_ live: LiveSoundPresence) -> DiagnosticBanner? {
        let r = request.record
        let card = r.mediaReportCard.flatMap { $0.isCurrent(forSizeBytes: r.sizeBytes) ? $0 : nil }
        return DiagnosticBanner.noSound(recordID: r.id, card: card, live: live, advice: soundAdvice)
    }

    /// SoundPresencePolicy's answer and where its stream facts came from:
    /// the probe once it has read the header, else the catalog's stream
    /// type (which never calls a Verify card stale). O(1) — one date
    /// resolution and one pointer hop; nothing here scans the catalog.
    private var liveSound: LiveSoundPresence {
        var probed: MediaFacts?
        if case .loaded(let f) = load { probed = f }
        return CheckMediaRules.getInfoLiveSound(record: request.record, probed: probed)
    }

    /// The verdict line drawn above the sound note, when it is the card's
    /// line (no banner): the note does not repeat its first sentence.
    private func shownVerdictLine(_ live: LiveSoundPresence, banner: DiagnosticBanner?) -> SoundVerdictDisplay? {
        guard banner == nil, let card = request.record.mediaReportCard else { return nil }
        return SoundPresencePolicy.display(card: card, live: live)
    }

    /// The pair / silent-film note (quiet); for "No sound" (the banner
    /// above says it) only the lookup's Reveal / Play. Empty otherwise, and
    /// empty when the paired-sound banner above already says it (GH #370).
    @ViewBuilder
    private func soundSection(_ live: LiveSoundPresence, banner: DiagnosticBanner?) -> some View {
        let presence = live.presence
        if DiagnosticBanner.wantsSoundLookup(shown: banner, presence: presence) {
            soundAdviceRow
        } else if presence.headline != nil, banner?.id != DiagnosticBanner.pairedSoundID {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        // Not twice: when the verdict line above already
                        // starts with these words, only the reason is added.
                        if let headline = SoundPresencePolicy.soundNoteHeadline(presence, under: shownVerdictLine(live, banner: banner)) {
                            Text(headline).font(.body.weight(.medium))
                        }
                        if let why = presence.reason {
                            Text(why).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "speaker.slash").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("mediaInfo.sound")
            }
        }
    }

    @ViewBuilder
    private var soundAdviceRow: some View {
        switch soundAdvice {
        case nil:
            if request.soundCopy != nil {
                ProgressView("Looking for a copy with sound…").controlSize(.small)
            }
        case .some(let advice):
            if let candidate = advice.candidate {
                HStack(spacing: 8) {
                    Text(candidate.fullPath).font(.callout.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(candidate.fullPath)
                        .accessibilityIdentifier("mediaInfo.soundCopy")
                    Spacer()
                    soundAdviceButtons(advice)
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func soundAdviceButtons(_ advice: SoundCopyAdvice) -> some View {
        if let hooks = request.soundCopy {
            switch advice {
            case .watch(let c):
                Button("Reveal") { hooks.reveal(c) }
                Button("Play") { hooks.play(c) }
            case .combine(let p), .maybeCombine(let p):
                Button("Reveal") { hooks.reveal(p.audio) }
            case .connect:
                EmptyView()   // its drive is not connected — nothing to reveal yet
            case .none:
                EmptyView()
            }
        }
    }

    /// Runs once the probe has answered (or failed): the lookup is for the
    /// banner that will stay on screen.
    private func loadSoundAdvice() async {
        let live = liveSound
        guard DiagnosticBanner.wantsSoundLookup(shown: noSoundBanner(live), presence: live.presence),
              let hooks = request.soundCopy else { return }
        soundAdvice = await hooks.load()
    }

    /// The ORANGE "Recommended action" box with the GREEN button, when the
    /// current card has something Repair can fix (Rick 2026-10-08). The
    /// button opens the Repair sheet, which shows the plan before running.
    /// `live` = this sheet's one live sound assessment, the answer the No
    /// sound banner above was drawn from; the plan requires the value (GH
    /// #552). It changes nothing this box DRAWS: the call passes no sound
    /// file, so Add sound is never runnable here and never recommended.
    @ViewBuilder
    private func repairBanner(_ live: LiveSoundPresence) -> some View {
        let r = request.record
        if let card = r.mediaReportCard, card.isCurrent(forSizeBytes: r.sizeBytes), let onRepair = request.onRepair {
            let offers = MediaRepairPlan.offers(for: card, sound: MediaRepairSoundFacts(diagnosis: request.audioDiagnosis),
                                                soundExpected: SoundPresencePolicy.lacksExpectedSound(card: card, live: live),
                                                originalProtected: false)
            MediaRepairBanner(advice: MediaRepairAdvice.advice(for: card, offers: offers,
                                                              balance: MediaRepairBalanceInput(diagnosis: request.audioDiagnosis),
                                                              sourceName: r.filename),
                              buttonTitle: "Repair Now\u{2026}", action: { handOff { onRepair(nil) } })
        }
    }

    /// "Repaired copy: …" — the link Repair left on this file's card.
    @ViewBuilder
    private var repairedCopyLine: some View {
        if let link = request.record.mediaReportCard?.repairedCopy {
            Label("Repaired copy: \((link.path as NSString).lastPathComponent) (\(link.repairedAt.formatted(date: .abbreviated, time: .shortened)))",
                  systemImage: "checkmark.seal")
                .font(.callout)
                .foregroundStyle(.green)
                .help(link.path)
                .accessibilityIdentifier("mediaInfo.repairedCopy")
        }
    }

    private var buttons: some View {
        HStack {
            Button(CatalogRowMenuText.verify(count: 1)) { handOff(request.onCheckMedia) }
                .accessibilityIdentifier("mediaInfo.checkMedia")
            if let sound = request.onSoundDetails {
                Button("Sound Details\u{2026}") { handOff(sound) }
                    .accessibilityIdentifier("mediaInfo.soundDetails")
            }
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.escape)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
    }

    private func handOff(_ action: @escaping @MainActor () -> Void) {
        VerifyAudioDismissHandoff.perform(dismiss: { dismiss() }, action: action)
    }

    // MARK: Facts

    @ViewBuilder
    private var factsBody: some View {
        switch load {
        case .loading:
            ProgressView("Reading the file's header…").controlSize(.small)
        case .unavailable(let why):
            Text(why).font(.callout).foregroundStyle(.secondary)
            catalogFacts
        case .loaded(let facts):
            MediaFactsView(facts: facts, channelLevels: channelLevels)
        }
    }

    /// What the catalog scan recorded — for offline files.
    private var catalogFacts: some View {
        let r = request.record
        return MediaFactsSection(title: "From the catalog", rows: [
            ("Duration", r.duration), ("Video codec", r.videoCodec), ("Resolution", r.resolution),
            ("Frame rate", r.frameRate), ("Audio codec", r.audioCodec), ("Channels", r.audioChannels),
            ("Sample rate", r.audioSampleRate), ("Bit depth", r.bitDepth),
        ])
    }

    /// Per-channel loudness: this session's diagnosis, else the card's
    /// persisted sound row.
    private var channelLevels: [MediaEvidence] {
        Self.channelLevels(diagnosis: request.audioDiagnosis, card: request.record.mediaReportCard)
    }

    /// The rule behind `channelLevels`, pure so a test can load a saved card
    /// and ask what Media Info would show (#516).
    nonisolated static func channelLevels(diagnosis: AudioVerifyDiagnosis?, card: MediaReportCard?) -> [MediaEvidence] {
        if let channels = diagnosis?.balanceAnalysis?.evidenceChannels, !channels.isEmpty {
            return channels.enumerated().map { i, c in
                MediaEvidence(CheckMediaRules.channelName(i, of: channels.count), CheckMediaRules.levelText(c))
            }
        }
        return card?.check(.sound)?.evidence ?? []
    }

    private func loadFacts() async {
        let path = request.record.fullPath
        guard VolumeReachability.isReachable(path: path) else {
            load = .unavailable("The file's drive isn't connected — showing what the catalog recorded.")
            return
        }
        switch await CheckMediaProbe.facts(path: path) {
        case .success(let f): load = .loaded(f)
        case .failure(let e): load = .unavailable("Couldn't read the file (\(e.reason)) — showing what the catalog recorded.")
        }
    }
}

/// The facts, one section per container / stream.
struct MediaFactsView: View {
    let facts: MediaFacts
    var channelLevels: [MediaEvidence] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaFactsSection(title: "File", rows: MediaFactsRows.container(facts))
            ForEach(facts.streams) { s in
                MediaFactsSection(title: MediaFactsRows.title(s),
                                  rows: MediaFactsRows.stream(s) + (s.id == facts.audio?.id ? levelRows : []))
            }
        }
    }

    private var levelRows: [(String, String)] {
        channelLevels.map { ("Loudness — \($0.label)", $0.value) }
    }
}

struct MediaFactsSection: View {
    let title: String
    let rows: [(String, String)]

    var body: some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(rows.filter { !$0.1.isEmpty }.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(row.0).foregroundStyle(.secondary).frame(width: 190, alignment: .leading)
                        Text(row.1).font(.callout.monospaced()).textSelection(.enabled)
                    }
                    .font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }
}

/// The facts as labelled rows — pure, so the wording is testable. Empty
/// values are dropped by the section.
enum MediaFactsRows {
    typealias V = VerifyVideoRules

    static func container(_ f: MediaFacts) -> [(String, String)] {
        [("Container", f.formatLongName.isEmpty ? f.formatName : "\(f.formatLongName) (\(f.formatName))"),
         ("Duration", f.durationSeconds.map { "\(V.durationText($0)) (\(String(format: "%.3f", $0)) s)" } ?? ""),
         ("Size", f.sizeBytes.map { "\(V.sizeText($0)) (\(V.groupedInt(Int($0))) bytes)" } ?? ""),
         ("Implied bitrate", f.impliedBitRate.map(V.bitrateText) ?? ""),
         ("Encoder", f.encoder),
         ("Created", f.creationTime),
         ("Start time", f.startTimeSeconds.map { String(format: "%.3f s", $0) } ?? "")]
    }

    static func title(_ s: MediaStreamFacts) -> String {
        let kind = s.isAttachedPicture ? "cover picture" : s.kind.rawValue
        return "Stream \(s.index) — \(kind)"
    }

    static func stream(_ s: MediaStreamFacts) -> [(String, String)] {
        var rows: [(String, String)] = [
            ("Codec", [s.codec, s.profile.isEmpty ? "" : "(\(s.profile))"].filter { !$0.isEmpty }.joined(separator: " ")),
        ]
        switch s.kind {
        case .video: rows += picture(s)
        case .audio: rows += sound(s)
        default: break
        }
        rows += [("Duration", s.durationSeconds.map { String(format: "%.3f s", $0) } ?? ""),
                 ("Bitrate", s.bitRate.map(V.bitrateText) ?? ""),
                 ("Time base", s.timeBase),
                 ("Start time", s.startTimeSeconds.map { String(format: "%.3f s", $0) } ?? ""),
                 ("Created", s.creationTime)]
        return rows
    }

    private static func picture(_ s: MediaStreamFacts) -> [(String, String)] {
        let size = (s.width.flatMap { w in s.height.map { "\(w)×\($0)" } }) ?? ""
        return [("Resolution", size),
                ("Pixel shape (SAR)", s.sampleAspectRatio),
                ("Shown as (DAR)", s.displayAspectRatio),
                ("Pixel format", s.pixelFormat),
                ("Field order", s.fieldOrder),
                ("Frame rate (r_frame_rate)", rate(s.rFrameRateText, s.rFrameRate)),
                ("Frame rate (average)", rate(s.avgFrameRateText, s.avgFrameRate)),
                ("Frames", s.frameCount.map(V.groupedInt) ?? "")]
    }

    private static func sound(_ s: MediaStreamFacts) -> [(String, String)] {
        let channels = s.channels.map { n in s.channelLayout.isEmpty ? "\(n)" : "\(n) (\(s.channelLayout))" } ?? ""
        let depth = [s.bitDepth.map { "\($0)-bit" } ?? "", s.sampleFormat].filter { !$0.isEmpty }.joined(separator: ", ")
        return [("Sample rate", s.sampleRate.map { "\($0) Hz" } ?? ""),
                ("Channels", channels),
                ("Bit depth / format", depth),
                ("Samples", s.sampleCount.map { V.groupedInt(Int($0)) } ?? "")]
    }

    /// "90000/1 (90,000 fps)".
    static func rate(_ text: String, _ value: Double) -> String {
        guard !text.isEmpty, text != "0/0" else { return "" }
        return "\(text) (\(V.fpsText(value)) fps)"
    }
}
