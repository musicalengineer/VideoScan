import Foundation
import VideoScanCore

// MARK: - Diagnostic banners (Rick 2026-10-10)
//
// "After Verify on a picture with no sound, the summary says it as plain
// text. It should be a prominent diagnostic flag I can't miss."
//
// One value type for every surface that flags a file — the Verify job's
// row and detail, the report card, Get Info: a severity (info / warning /
// error), an SF Symbol, a bold headline, ONE line saying what to do next,
// and at most one action. DiagnosticBannerView draws it; this file only
// decides it. Pure: plain values in, a banner out — the tests pin it.
//
// Today only the sound check is wired ("No sound"); any Verify warning can
// build a banner the same way later (a builder per concern, like
// `noSound` below — not a growing switch).

/// How loud a banner is. (A Swift enum ≈ a C++ `enum class`.)
enum DiagnosticSeverity: Equatable, Sendable {
    case info, warning, error

    /// A report-card verdict's severity: problem → error, warning → warning.
    init?(verdict: MediaCheckVerdict) {
        switch verdict {
        case .problem: self = .error
        case .warning: self = .warning
        case .ok, .notRun: return nil
        }
    }
}

/// The one thing a banner's button does.
enum DiagnosticAction: Equatable, Sendable {
    /// Open the Repair sheet (the one repair door) with this prefill.
    case repair(MediaRepairPrefill)

    var title: String {
        switch self {
        case .repair: return CatalogRowMenuText.repair
        }
    }
}

struct DiagnosticBanner: Equatable, Sendable, Identifiable {
    /// Stable per concern ("sound.noSound"), so a list keeps its identity.
    let id: String
    let severity: DiagnosticSeverity
    let symbol: String
    let headline: String
    /// One line: what is known, and what to do next.
    let nextStep: String
    let action: DiagnosticAction?
}

// MARK: - "No sound"

extension DiagnosticBanner {

    static let noSoundID = "sound.noSound"
    static let noSoundHeadline = "No sound"
    static let noSoundSymbol = "speaker.slash.fill"
    static let noSoundUnknownStep = "No matching sound found yet \u{2014} Repair\u{2026} can look for one."

    /// The "No sound" banner for a file, or nil when the file has sound,
    /// is the picture half of a known pair, or is silent film from before
    /// 1980 (SoundPresencePolicy decided all three; this only reads it).
    /// A pair half whose card still carries the no-sound row gets the quiet
    /// `pairedSound` banner instead (GH #370).
    ///
    /// `card` = the file's Verify card (its Sound track row is the policy's
    /// row); `presence` = a LIVE assessment (Get Info's probe and the
    /// record's current date and pairing). When there is one, it decides —
    /// over a card written before the rule existed, and over a card whose
    /// no-sound row was true when Verify wrote it and is not any more: a file
    /// re-dated before 1980, or one a probe finds sound on (GH #370, Rick
    /// 2026-11-25: "the live assessment decides; the card row stays
    /// evidence"). With no live assessment (the Verify job's own row, whose
    /// card was written a moment ago), or one that is only the catalog's
    /// stream type saying "nothing to flag" against the card's row, the
    /// card's row decides. The rule is SoundPresencePolicy.lacksExpectedSound
    /// (Repair still reads the card's row itself: GH #370 follow-up).
    /// `advice` = where the sound is (SoundCopyFinder); nil = not looked up.
    static func noSound(recordID: UUID, card: MediaReportCard?, live: LiveSoundPresence?,
                        advice: SoundCopyAdvice?) -> DiagnosticBanner? {
        let presence = live?.deciding(over: card)
        let flagged = SoundPresencePolicy.lacksExpectedSound(card: card, live: live)
        // A Problem on the card is the worse news; the banner never hides
        // it (Codex round 2, 2026-10-24).
        guard flagged, (card?.verdict.rank ?? 0) < MediaCheckVerdict.problem.rank else { return nil }
        // Paired since Verify wrote its row (GH #370, Rick 2026-11-25): the
        // live assessment decides — the file still has no sound track of its
        // own, but its sound is known. The card row stays as evidence.
        // The pair answers the sound question only: when the card has any
        // other row worse than OK, no banner — the card's own headline,
        // which names that warning, shows instead (review 2026-11-25).
        if case .videoHalfOfPair(let soundFile)? = presence {
            let othersClean = card?.checks.allSatisfy {
                CheckMediaRules.isNoSoundRow($0) || $0.verdict.rank <= MediaCheckVerdict.ok.rank
            } ?? true
            return othersClean ? pairedSound(soundFile) : nil
        }
        return DiagnosticBanner(id: noSoundID, severity: .warning, symbol: noSoundSymbol,
                                headline: noSoundHeadline, nextStep: noSoundStep(advice),
                                action: .repair(MediaRepairPrefill(recordID: recordID, advice: advice)))
    }

    /// The same banner from the card alone (the Verify job's own row).
    static func noSound(recordID: UUID, card: MediaReportCard?, advice: SoundCopyAdvice?) -> DiagnosticBanner? {
        noSound(recordID: recordID, card: card, live: nil, advice: advice)
    }

    /// Get Info looks for where the sound is (and shows the lookup's row)
    /// whenever the live answer is a warning — and whenever the loud banner
    /// is the one SHOWN, which since review 2026-12-04 includes a card's
    /// no-sound row standing against a catalog field: a banner that says
    /// "No matching sound found yet" must have a lookup behind it.
    static func wantsSoundLookup(shown banner: DiagnosticBanner?, presence: SoundPresence) -> Bool {
        presence.isWarning || banner?.id == noSoundID
    }

    static let pairedSoundID = "sound.pairedSound"
    static let pairedSoundHeadline = "No sound track of its own"
    static let pairedSoundSymbol = "speaker.slash"

    /// The quiet (info) banner for a picture whose stored card says "No
    /// sound" but which is now the video half of a pair. No action: there
    /// is nothing to look for.
    static func pairedSound(_ soundFile: String) -> DiagnosticBanner {
        DiagnosticBanner(id: pairedSoundID, severity: .info, symbol: pairedSoundSymbol,
                         headline: pairedSoundHeadline,
                         nextStep: "Its sound comes from its pair, \(soundFile) \u{2014} play or combine the two together.",
                         action: nil)
    }

    /// The next step, from what the lookup found. Only a measured length
    /// match says "probably"; a "may be" asks for a full Verify first.
    static func noSoundStep(_ advice: SoundCopyAdvice?) -> String {
        switch advice {
        case .combine(let p)?:
            return "Its sound is probably \(p.audio.filename) (\(p.shortReason)). Use Repair\u{2026} to add it."
        case .maybeCombine(let p)?:
            return "Its sound may be \(p.audio.filename) (\(p.shortReason)). Run a full Verify first, then Repair\u{2026} can add it."
        case .watch(let c)?:
            return "A copy with sound is \(c.filename) (\(c.volume)) \u{2014} watch that one, or Repair\u{2026} can look for this one's sound."
        case .connect(let c)?:
            return "A copy with sound is on \(c.volume), which is not connected: \(c.filename)."
        case .none?, nil:
            return noSoundUnknownStep
        }
    }
}

// MARK: - The Verify job, counted

/// "2 of 5 have no sound" — the collapsed row's chip for a multi-file
/// Verify. Counted once from the job's items; O(items).
struct NoSoundSummary: Equatable {
    let affected: Int
    let total: Int

    init(affected: Int, total: Int) {
        self.affected = affected
        self.total = total
    }

    init(_ items: [CheckMediaItem]) {
        self.init(affected: items.filter { $0.hasNoSound }.count, total: items.count)
    }

    /// nil when no file is affected.
    var chipText: String? {
        guard affected > 0 else { return nil }
        return "\(affected) of \(total) \(affected == 1 ? "has" : "have") no sound"
    }
}

extension CheckMediaItem {

    /// The file's Verify card says it has no sound and should.
    var hasNoSound: Bool {
        if case .checked(let card) = outcome { return CheckMediaRules.hasNoSoundRow(card) }
        return false
    }

    /// This file's banner in the job's row / detail, if any.
    var banner: DiagnosticBanner? {
        guard case .checked(let card) = outcome else { return nil }
        return DiagnosticBanner.noSound(recordID: id, card: card, advice: soundAdvice)
    }
}
