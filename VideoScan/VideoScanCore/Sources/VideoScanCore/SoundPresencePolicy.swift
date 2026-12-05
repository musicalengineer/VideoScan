// SoundPresencePolicy.swift (VideoScanCore)
// THE one rule for "a picture with no sound track" (Rick 2026-10-10).
//
// Rick ran Verify and Get Info on Thanksgiving2009-DVD.m2v — an MPEG-2
// elementary stream from DVD authoring, picture only — and both said the
// file was fine. His ruling: missing sound is NOT fine for video newer
// than 1980; before 1980, silent home movies (8 mm / Super 8) are normal.
// An unknown date is treated as after 1980, and the words say so.
//
// Extended 2026-10-23 (Rick: "every file in archive has audio … only
// videos from 1980 and after should follow that rule"): a sound track that
// is THERE but measured silent (the full Verify's levels pass, every
// channel under the program floor) is judged by the same rule — before
// 1980 silent is normal, 1980 or later / undated it is a warning. The
// measurement comes from the stored report card, never from a guess.
//
// Two exceptions never read as broken:
//   * a known A/V half — a video-only file with a correlated sound partner
//     (the Correlate / Find Missing Audio pairing): "Video half of a pair —
//     its sound is in <file>";
//   * pre-1980 dated media: fine, "silent (normal for film before 1980)".
//
// Every surface that shows a health verdict asks THIS type — Verify's
// report card (CheckMediaRules), Get Info, Copies & Advice — so the rule
// lives in one place and the truth table is one test.
//
// Pure: plain values in, one value out. No I/O, no catalog. The record
// bridge at the bottom lifts the facts off a VideoRecord with the shared
// date ranking (RecordDateResolver — the same call ArchiveReadiness and
// the archive's placement use), O(1) per record.
//
// (For Rick: `enum` with associated values ≈ a C++ std::variant; each
// case carries only what its sentence needs.)

import Foundation

/// What the date and the pairing say about a file, minus its streams.
public struct SoundPresenceContext: Sendable, Equatable {
    /// The year the footage was recorded, as best the catalog knows. nil =
    /// unknown (treated as after 1980).
    public var recordedYear: Int?
    /// Where that year came from, for the WHY in the sentence.
    public var yearSource: RecordDateResolution.Source
    /// The filename of the correlated sound partner, when this is the
    /// picture half of a known A/V pair.
    public var soundPartnerName: String?

    public init(recordedYear: Int? = nil, yearSource: RecordDateResolution.Source = .none,
                soundPartnerName: String? = nil) {
        self.recordedYear = recordedYear
        self.yearSource = recordedYear == nil ? .none : yearSource
        self.soundPartnerName = soundPartnerName
    }

    /// Nothing known: no date, no partner.
    public static let unknown = SoundPresenceContext()
}

/// The policy's answer for one file.
public enum SoundPresence: Sendable, Equatable {
    /// The file has a sound track (or no picture) — nothing to say here.
    case notApplicable
    /// Picture only, but its sound lives in a correlated partner file.
    case videoHalfOfPair(soundFile: String)
    /// Picture only, dated before 1980 — silent film is normal.
    case silentFilmEra(year: Int, source: RecordDateResolution.Source)
    /// Picture only, dated 1980 or later, or undated — a WARNING.
    case noSound(year: Int?, source: RecordDateResolution.Source)
    /// A sound track that was decoded and measured silent, dated 1980 or
    /// later, or undated — a WARNING (2026-10-23).
    case silentTrack(year: Int?, source: RecordDateResolution.Source)

    /// The card verdict for the "Sound track" row. nil = leave the row as
    /// the sound checks wrote it (there IS a sound track to check).
    public var verdict: MediaCheckVerdict? {
        switch self {
        case .notApplicable: return nil
        case .videoHalfOfPair, .silentFilmEra: return .ok
        case .noSound, .silentTrack: return .warning
        }
    }

    public var isWarning: Bool { verdict == .warning }

    /// The one-line headline a person sees (Get Info, Verify, Copies &
    /// Advice). nil when there is nothing to say.
    public var headline: String? {
        switch self {
        case .notApplicable: return nil
        case .videoHalfOfPair(let file): return "Video half of a pair — its sound is in \(file)"
        case .silentFilmEra: return SoundPresencePolicy.silentFilmTitle
        case .noSound: return SoundPresencePolicy.noSoundTitle
        case .silentTrack: return SoundPresencePolicy.silentTrackTitle
        }
    }

    /// The WHY under the headline: which date, and where it came from.
    public var reason: String? {
        switch self {
        case .notApplicable:
            return nil
        case .videoHalfOfPair:
            return "Play or combine the two together."
        case .silentFilmEra(let year, let source):
            return "Dated \(year), from \(SoundPresencePolicy.words(for: source))."
        case .noSound(let year?, let source), .silentTrack(let year?, let source):
            return "It dates from \(year) (from \(SoundPresencePolicy.words(for: source))), "
                + "and home video after 1980 normally has sound."
        case .noSound(nil, _), .silentTrack(nil, _):
            return "Its date is unknown, so it is treated as after 1980, when home video normally has sound."
        }
    }

    /// The report card's "Sound track" row sentence: headline + the WHY.
    public var sentence: String? {
        guard let headline, let reason else { return nil }
        return "\(headline). \(reason)"
    }

    /// What to do about it ("" when nothing needs doing).
    public var fix: String {
        switch self {
        case .noSound: return SoundPresencePolicy.noSoundFix
        case .silentTrack: return SoundPresencePolicy.silentTrackFix
        default: return ""
        }
    }
}

/// A live sound assessment WITH where its stream facts came from. The
/// difference is a truth matter (review 2026-12-04): only a probe that read
/// the file can say a stored Verify card's "no sound track" row "no longer
/// matches this file". ONE direction is guarded, in `deciding(over:)`: a
/// catalog stream type that says "nothing to flag" does not overrule a card
/// carrying the no-sound row. The other direction is NOT guarded: a catalog
/// stream type that says "picture only" still overrules a card that found
/// sound, as it did before this type existed (awaits Rick's ruling, GH #370
/// follow-up; pinned as a known issue in GetInfoLiveSoundVerdictTests). The
/// date and the pairing are catalog facts either way, so a re-date or a
/// pairing decides on both bases.
/// (For Rick: a value tagged with its provenance — a struct holding the
/// answer plus an enum, so the compiler makes every caller say which.)
public struct LiveSoundPresence: Sendable, Equatable {
    public enum Basis: Sendable, Equatable {
        /// A probe read this file's streams just now.
        case probe
        /// No probe answered (offline, still loading, or a surface that
        /// never probes): the streams are the catalog's stored stream type.
        case catalog
    }

    public let presence: SoundPresence
    public let basis: Basis

    public init(_ presence: SoundPresence, basis: Basis) {
        self.presence = presence
        self.basis = basis
    }

    public static func probed(_ presence: SoundPresence) -> LiveSoundPresence { .init(presence, basis: .probe) }
    public static func fromCatalog(_ presence: SoundPresence) -> LiveSoundPresence { .init(presence, basis: .catalog) }

    /// The presence that decides over `card`, or nil when the CARD decides:
    /// the card carries the "no sound track" row, and the only thing saying
    /// otherwise is the catalog's stream type — nothing measured.
    public func deciding(over card: MediaReportCard?) -> SoundPresence? {
        if basis == .catalog, presence == .notApplicable,
           card?.checks.contains(where: SoundPresencePolicy.isNoSoundRow) == true { return nil }
        return presence
    }
}

/// What Get Info's verdict line draws: one value, decided in one place
/// (`SoundPresencePolicy.display`).
public struct SoundVerdictDisplay: Sendable, Equatable {
    /// The icon's verdict.
    public let verdict: MediaCheckVerdict
    /// The line beside it.
    public let headline: String
    /// A quick check that found nothing wrong: the grey tick, never the
    /// solid green one (MediaReportCard.isQuickPassOnly's rule).
    public let isQuickPass: Bool

    public init(verdict: MediaCheckVerdict, headline: String, isQuickPass: Bool) {
        self.verdict = verdict
        self.headline = headline
        self.isQuickPass = isQuickPass
    }
}

public enum SoundPresencePolicy {

    /// Media dated before this year may be silent (8 mm / Super 8 film).
    public static let silentFilmCutoffYear = 1980

    public static let noSoundTitle = "No sound — this copy has no audio track"
    public static let silentFilmTitle = "Silent (normal for film before 1980)"
    public static let silentTrackTitle = "No sound — the sound track is silent"
    public static let silentTrackFix =
        "Listen to confirm, then look for a copy with sound (Find Matching Audio) "
        + "or an earlier transfer of the same tape."
    public static let noSoundFix =
        "Watch a copy with sound instead (Get Info lists one when the catalog has it), "
        + "or combine this picture with its sound."

    /// THE rule. `hasPicture` / `hasSound` come from the probe when one
    /// ran (Verify, Get Info), else from the catalog's stream type.
    /// `soundMeasuredSilent`: the full check decoded the sound track and
    /// every channel was below the program floor (MediaReportCard
    /// .soundMeasuredSilent). Only meaningful when `hasSound`.
    public static func assess(hasPicture: Bool, hasSound: Bool, soundMeasuredSilent: Bool = false,
                              context: SoundPresenceContext) -> SoundPresence {
        guard hasPicture else { return .notApplicable }
        let silentTrack = hasSound && soundMeasuredSilent
        guard !hasSound || silentTrack else { return .notApplicable }
        if let partner = context.soundPartnerName, !partner.isEmpty {
            return .videoHalfOfPair(soundFile: partner)
        }
        if let year = context.recordedYear, year < silentFilmCutoffYear {
            return .silentFilmEra(year: year, source: context.yearSource)
        }
        return silentTrack
            ? .silentTrack(year: context.recordedYear, source: context.yearSource)
            : .noSound(year: context.recordedYear, source: context.yearSource)
    }

    /// Where a year came from, in family words.
    public static func words(for source: RecordDateResolution.Source) -> String {
        switch source {
        case .userDate: return "your date"
        case .embedded: return "the date stored in the file"
        case .inferred: return "the catalog's best guess"
        case .filename: return "its name"
        case .none: return "nowhere — it is undated"
        }
    }

    // MARK: Display guards (the sensor's subject)

    /// THE verdict line Get Info draws over a stored report card: the icon's
    /// verdict, the headline, and whether it is a quick pass — decided
    /// together, here, so a view cannot pair one card's icon with another
    /// rule's words (review 2026-12-04: a quick card re-dated to silent film
    /// was drawn with the full check's solid green tick).
    ///
    /// The rules, in order:
    /// * A card saved before the no-sound rule may say "Looks healthy" for a
    ///   picture with no sound: the live assessment wins over a stale
    ///   all-clear, never better than Warning.
    /// * A card whose silent track was judged with an older date is judged
    ///   again with today's (Codex P0 2026-10-24).
    /// * A card whose "no sound track" Warning the live assessment no longer
    ///   stands behind — re-dated before 1980, paired, or a probe that found
    ///   a sound track (GH #370, Rick 2026-11-25: the live assessment
    ///   decides; the card row stays evidence): the stored headline's sound
    ///   claim is replaced by today's words; whatever else it names is kept.
    /// * Damage (a Problem row) is never softened, and another row's Warning
    ///   always stands.
    /// * A QUICK card is never a clean bill: whenever the verdict shown is
    ///   OK it is a quick pass, with the quick pass's words (Rick 2026-10-07).
    public static func display(card: MediaReportCard, live: LiveSoundPresence) -> SoundVerdictDisplay {
        guard let presence = live.deciding(over: card) else {
            return SoundVerdictDisplay(verdict: card.verdict, headline: card.displayHeadline,
                                       isQuickPass: card.isQuickPassOnly)
        }
        let verdict = shownVerdict(card: card, presence: presence)
        let isQuickPass = card.tier == .quick && verdict == .ok
        return SoundVerdictDisplay(verdict: verdict,
                                   headline: isQuickPass ? MediaReportCard.quickPassHeadline
                                                         : shownHeadline(card: card, presence: presence),
                                   isQuickPass: isQuickPass)
    }

    /// `display`'s headline for a presence the caller PROBED (tests and
    /// callers that hold a probe answer). A view draws `display`, whole.
    public static func displayHeadline(card: MediaReportCard, presence: SoundPresence) -> String {
        display(card: card, live: .probed(presence)).headline
    }

    /// `display`'s verdict for a presence the caller PROBED. See above.
    public static func displayVerdict(card: MediaReportCard, presence: SoundPresence) -> MediaCheckVerdict {
        display(card: card, live: .probed(presence)).verdict
    }

    /// "Does this file lack sound it should have?" — the one answer behind
    /// Get Info's loud No sound banner and Repair's look for a sound file,
    /// so the two cannot disagree. The live assessment decides when there is
    /// one that can; a pair half is answered by its card's row (the pair
    /// explains the missing track, it does not supply one: Get Info shows
    /// the quiet pair banner, Repair still offers to combine); with no live
    /// answer the card's row decides.
    public static func lacksExpectedSound(card: MediaReportCard?, live: LiveSoundPresence?) -> Bool {
        let cardSaysNoSound = card?.checks.contains(where: isNoSoundRow) ?? false
        switch live?.deciding(over: card) {
        case nil, .videoHalfOfPair?: return cardSaysNoSound
        case let presence?: return presence.isWarning
        }
    }

    /// The headline of Get Info's quiet sound note (pair half, silent film)
    /// under the verdict line — nil when there is nothing to say or the
    /// verdict line `shown` above it already starts with those words (print
    /// it once; the note keeps its reason line).
    public static func soundNoteHeadline(_ presence: SoundPresence, under shown: SoundVerdictDisplay?) -> String? {
        guard !presence.isWarning, let headline = presence.headline else { return nil }
        if let shown, shown.headline.hasPrefix(headline) { return nil }
        return headline
    }

    private static func shownHeadline(card: MediaReportCard, presence: SoundPresence) -> String {
        if presence.isWarning, card.verdict.rank < MediaCheckVerdict.warning.rank {
            return (presence.headline ?? noSoundTitle) + "."
        }
        if let relaxed = relaxedSilentTrackVerdict(card: card, presence: presence),
           relaxed.rank < card.verdict.rank, let headline = presence.headline {
            return headline + "."
        }
        // The stored headline names the missing track first whenever that
        // row is the worst news on the card ("<title>." or "<title>. Also to
        // look at: …"); under a Problem headline there is nothing to replace.
        if staleNoTrackVerdict(card: card, presence: presence) != nil, card.headline.hasPrefix(noSoundTitle) {
            return (presence.headline ?? staleNoTrackHeadline) + String(card.headline.dropFirst(noSoundTitle.count))
        }
        return card.displayHeadline
    }

    private static func shownVerdict(card: MediaReportCard, presence: SoundPresence) -> MediaCheckVerdict {
        if presence.isWarning, card.verdict.rank < MediaCheckVerdict.warning.rank { return .warning }
        return relaxedSilentTrackVerdict(card: card, presence: presence)
            ?? staleNoTrackVerdict(card: card, presence: presence)
            ?? card.verdict
    }

    /// True for the policy's own "no sound track" Warning row on a card (the
    /// row `SoundPresence.noSound` writes). The one test of it: Verify's
    /// rules, the banner, Repair and the display guards all ask here.
    public static func isNoSoundRow(_ check: MediaCheck) -> Bool {
        check.kind == .sound && check.verdict == .warning && check.sentence.hasPrefix(noSoundTitle)
    }

    /// Why a stored "no sound track" row has no answer once a probe finds a
    /// sound track on the file.
    public static let staleNoTrackReason = "the last Verify found no sound track, which no longer matches this file"
    /// What replaces "No sound — this copy has no audio track" in that
    /// card's headline.
    public static let staleNoTrackHeadline = MediaReportCard.soundNotCheckedLead + staleNoTrackReason

    /// The card's verdict with a stale "no sound track" Warning re-judged by
    /// `presence` (GH #370). nil when the card has no such row or the live
    /// answer is still a warning. Pair half / silent film: the row is OK.
    /// A file a PROBE finds sound on (`LiveSoundPresence.deciding` lets no
    /// catalog field through to here as "has sound"): the row is "not run" —
    /// that sound was never checked — and, as for any full check with no
    /// answer about the sound (GH #470), the card is never shown as OK.
    /// Another row's Warning or Problem always stands.
    static func staleNoTrackVerdict(card: MediaReportCard, presence: SoundPresence) -> MediaCheckVerdict? {
        guard !presence.isWarning, let row = card.check(.sound), isNoSoundRow(row) else { return nil }
        let live = presence.verdict ?? .notRun(reason: staleNoTrackReason)
        let others = card.checks.filter { $0.kind != .sound }.map(\.verdict)
        let worst = (others + [live]).max { $0.rank < $1.rank } ?? live
        if presence.verdict == nil, worst.rank <= MediaCheckVerdict.ok.rank { return live }
        return worst
    }

    /// The card's verdict with its Sound row re-judged by `presence`, when
    /// the card MEASURED a silent track, the row is no worse than Warning,
    /// and the live answer is no longer a warning. nil otherwise.
    static func relaxedSilentTrackVerdict(card: MediaReportCard, presence: SoundPresence) -> MediaCheckVerdict? {
        guard card.soundMeasuredSilent == true, !presence.isWarning, let live = presence.verdict,
              let row = card.check(.sound), row.verdict.rank <= MediaCheckVerdict.warning.rank else { return nil }
        let others = card.checks.filter { $0.kind != .sound }.map(\.verdict) + [live]
        return others.max { $0.rank < $1.rank }
    }
}

// MARK: - Record bridge

extension VideoRecord {

    /// The date and pairing facts the policy reads, lifted off this record.
    /// O(1): one RecordDateResolver call and one pointer hop to the partner.
    public var soundPresenceContext: SoundPresenceContext {
        let r = RecordDateResolver.resolve(userDate: userDate,
                                           userDateConfidence: userDateConfidence,
                                           embeddedCreationDate: embeddedCreationDate,
                                           originMake: originMake,
                                           originModel: originModel,
                                           originEncoder: originEncoder,
                                           inferredRecordDate: inferredRecordDate,
                                           inferredDateConfidence: inferredDateConfidence,
                                           inferredDateRange: inferredDateRange,
                                           filename: filename.isEmpty ? nil : filename)
        return SoundPresenceContext(recordedYear: r.year, yearSource: r.source,
                                    soundPartnerName: soundPartner?.filename)
    }

    /// The correlated partner that carries this picture's sound: a live
    /// (not removed) audio-only record paired with this one.
    public var soundPartner: VideoRecord? {
        guard let p = pairedWith, p.purgedAt == nil, p.streamType == .audioOnly else { return nil }
        return p
    }

    /// The stored full Verify measured this file's sound track silent: a
    /// FULL card for this file's current size (the card is keyed by content
    /// SHA-256 in the store; the size guard is the card's own staleness
    /// rule). False when not measured — absence of a measurement is never
    /// read as silence. O(1).
    public var soundMeasuredSilent: Bool {
        guard let card = mediaReportCard, card.tier == .full,
              card.isCurrent(forSizeBytes: sizeBytes) else { return false }
        return card.soundMeasuredSilent == true
    }

    /// The policy's answer from the catalog's stream type plus the stored
    /// sound measurement (2026-10-23): "no track" or "silent track", judged
    /// against the record's CURRENT date. The Archive tab's yellow mark. O(1).
    public var measuredSoundPresence: SoundPresence {
        let s = streamType
        return SoundPresencePolicy.assess(hasPicture: s == .videoOnly || s == .videoAndAudio,
                                          hasSound: s == .videoAndAudio || s == .audioOnly,
                                          soundMeasuredSilent: soundMeasuredSilent,
                                          context: soundPresenceContext)
    }

    /// The policy's answer from the catalog's own stream type (no probe).
    public var catalogSoundPresence: SoundPresence {
        let s = streamType
        return SoundPresencePolicy.assess(hasPicture: s == .videoOnly || s == .videoAndAudio,
                                          hasSound: s == .videoAndAudio || s == .audioOnly,
                                          context: soundPresenceContext)
    }
}
