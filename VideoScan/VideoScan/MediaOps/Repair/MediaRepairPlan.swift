import Foundation

// MARK: - Repair… — which fixes a report card earns (Rick 2026-10-08)
//
// Get Info → Verify → Repair. Verify writes the card; Repair reads it and
// offers the fixes its rows earn. Pure: no SwiftUI, no model, no disk —
// the menu, the sheet and the tests all ask these functions.
//
// Design: docs/archive/design/check_media_and_menu_cleanup_2026_10_07.md §9.

/// The fixes Repair… can run. Raw values are the `derivationKind` the
/// new record carries — never rename one. (A Swift enum with String raw
/// values ≈ a C++ `enum class` plus its to_string table in one place.)
enum MediaRepairFix: String, CaseIterable, Sendable, Identifiable {
    /// `ffmpeg -map 0 -c copy` into a new file: same packets, interleaved.
    case remux
    /// `mpdecimate` + re-time to the real frame rate (a re-encode).
    case removeRepeatedFrames
    /// The existing Balance Audio job (GH #116), re-homed here.
    case balanceAudio
    /// The existing Rebuild Audio Track job (GH #128), re-homed here.
    case rebuildAudio
    /// A picture with no sound gets its sound from another file: the
    /// Combine engine's stream-copy mux (Rick 2026-10-10). Its own pass —
    /// MediaRepairRecipe+AddSound.swift.
    case addSound

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remux: return "Re-wrap without re-encoding (lossless remux)"
        case .removeRepeatedFrames: return "Remove repeated frames"
        case .balanceAudio: return "Balance Audio"
        case .rebuildAudio: return "Rebuild Audio Track"
        case .addSound: return "Add its sound from another file"
        }
    }

    /// What it does, in family words — shown under the button.
    var explanation: String {
        switch self {
        case .remux:
            return "Copies every picture and sound packet, unchanged, into a new file with sound and picture stored side by side. Nothing is re-encoded; VideoScan then proves every stream is identical."
        case .removeRepeatedFrames:
            return "Drops the stored copies of the same picture and re-times the real frames at their true rate, keeping the sound as it is. The picture has to be re-encoded (H.264 at a high-quality setting, CRF 16) — a new file, the original is never changed."
        case .balanceAudio:
            return "Copies the live sound channel to both speakers in a new file; the picture is copied exactly."
        case .rebuildAudio:
            return "Re-checks the sound and, when the damage is an old or unreadable sound format, writes a copy with the same picture and the sound converted to a modern lossless format."
        case .addSound:
            return "Copies the picture exactly and adds the sound from the matching sound file into a new QuickTime file. Nothing is re-encoded; the original and the sound file are never changed."
        }
    }

    /// The card row this fix answers.
    var answers: MediaCheckKind {
        switch self {
        case .remux: return .layout
        case .removeRepeatedFrames: return .distinctFrames
        case .balanceAudio, .rebuildAudio, .addSound: return .sound
        }
    }

    /// The full-tier rows Verify must re-run on the output to judge this
    /// fix (the quick tier already covers layout and repeated frames).
    var needsSoundPass: Bool { self == .balanceAudio || self == .rebuildAudio }
}

/// One fix offered on a card.
struct MediaRepairOffer: Equatable, Sendable, Identifiable {
    let fix: MediaRepairFix
    /// The card row this fix answers; nil = always available (remux).
    let answers: MediaCheckKind?
    /// nil = can run now; otherwise why not, in plain words.
    let unavailableReason: String?

    var id: MediaRepairFix { fix }
    var isAvailable: Bool { unavailableReason == nil }
}

/// What this session's sound diagnosis (Verify's full tier or Verify
/// Audio) says the sound fixes can do. Plain flags so the plan's tests
/// need no diagnosis.
struct MediaRepairSoundFacts: Equatable, Sendable {
    /// A channel-imbalance finding with the balance analysis attached.
    var canBalance = false
    /// An old sound format, or a track that could not be decoded.
    var canRebuild = false
    /// A diagnosis exists this session at all.
    var measured = false

    init(canBalance: Bool = false, canRebuild: Bool = false, measured: Bool = false) {
        self.canBalance = canBalance
        self.canRebuild = canRebuild
        self.measured = measured
    }

    init(diagnosis: AudioVerifyDiagnosis?) {
        guard let diagnosis else { return }
        measured = true
        for finding in diagnosis.findings {
            switch finding {
            case .channelImbalance: canBalance = diagnosis.balanceAnalysis != nil
            case .unsupportedCodec: canRebuild = true
            default: break
            }
        }
    }
}

/// How Repair… shows in the row menu.
enum MediaRepairMenuState: Equatable {
    /// No current card: the sheet offers Verify first (or a lossless re-wrap).
    case verifyFirst
    /// The card has `count` fixes for its problems.
    case ready(count: Int)
    case disabled(help: String)

    var isEnabled: Bool {
        if case .disabled = self { return false }
        return true
    }

    var help: String {
        switch self {
        case .verifyFirst: return "Not verified yet — Repair offers a Verify first so it can recommend what to fix (or a lossless re-wrap now). Your original is never changed."
        case .ready(count: 0): return "Link a copy you repaired yourself, or confirm a repaired copy that sounds right."
        case .ready: return "Show this file's report card and the fixes it offers. Every fix writes a NEW file; your original is never changed."
        case .disabled(let why): return why
        }
    }
}

enum MediaRepairPlan {

    /// Repair…'s disabled help when the only thing the last Verify noted
    /// was the missing sound and the plan stood down because that sound is
    /// not expected (GH #552 review): "found nothing to repair" would be
    /// false over a card that carries the no-sound warning. Names no year —
    /// the cutoff is SoundPresencePolicy's. (Wording: Rick's to rule on.)
    static let silentFilmNothingToRepairHelp =
        "Nothing to repair \u{2014} the last Verify noted the missing sound, and this file's date makes a silent film normal."

    static let protectedSoundReason =
        "This file is on a protected drive, and this fix writes its copy next to the original — copy the file somewhere else first."

    /// The fixes `card` earns, in card order, then remux as always
    /// available when no row asked for it. O(rows).
    /// `soundExpected` = the file lacks sound it should have, decided by the
    /// CALLER from the live assessment (SoundPresencePolicy.lacksExpectedSound;
    /// MediaRepairPlan.soundExpected(for:) for a record) — never re-derived
    /// here: the card's no-sound row only says WHERE Add sound sits, this
    /// says WHETHER it is earned (GH #552). No default: every caller says.
    /// `soundSource` = the sound file found for a picture with none (nil =
    /// not looked for; the add-sound offer then says so and can't run).
    static func offers(for card: MediaReportCard, sound: MediaRepairSoundFacts, soundExpected: Bool,
                       originalProtected: Bool, soundSource: MediaRepairSoundSource? = nil) -> [MediaRepairOffer] {
        var offers = card.checks.compactMap {
            offer(for: $0, sound: sound, soundExpected: soundExpected,
                  originalProtected: originalProtected, soundSource: soundSource)
        }
        if !offers.contains(where: { $0.fix == .remux }) {
            offers.append(MediaRepairOffer(fix: .remux, answers: nil, unavailableReason: nil))
        }
        return offers
    }

    /// The fix one row earns, if any.
    static func offer(for check: MediaCheck, sound: MediaRepairSoundFacts, soundExpected: Bool,
                      originalProtected: Bool, soundSource: MediaRepairSoundSource? = nil) -> MediaRepairOffer? {
        switch (check.kind, check.verdict) {
        case (.sound, .warning) where CheckMediaRules.isNoSoundRow(check):
            // The policy's "No sound" row earns Add sound only while the
            // live assessment still stands behind it (GH #552: a film since
            // re-dated before 1980 earns nothing — and no other sound fix,
            // there is no track). Ticked only on a measured length match
            // (MediaRepairSoundSource.unavailableReason).
            guard soundExpected else { return nil }
            return MediaRepairOffer(fix: .addSound, answers: .sound,
                                    unavailableReason: MediaRepairSoundSource.unavailableReason(soundSource, soundExpected: true)
                                        ?? (originalProtected ? protectedSoundReason : nil))
        case (.layout, .problem), (.layout, .warning):
            return MediaRepairOffer(fix: .remux, answers: .layout, unavailableReason: nil)
        case (.distinctFrames, .problem):
            return MediaRepairOffer(fix: .removeRepeatedFrames, answers: .distinctFrames, unavailableReason: nil)
        case (.sound, .problem) where sound.canRebuild || !sound.measured:
            // Unmeasured this session: the existing Repair Damaged Audio
            // path re-checks first and only rebuilds the format class.
            return soundOffer(.rebuildAudio, originalProtected: originalProtected)
        case (.sound, .notRun) where sound.canRebuild
                || (!sound.measured && CheckMediaRules.isSoundNotDecodedRow(check)):
            // The sound track could not be decoded (GH #468: not stored as
            // damaged, so no red row keeps this door open). This session's
            // diagnosis says so, or — after a relaunch — the card's own Sound
            // row does. Rebuild is how to find out whether it decodes; it
            // writes a new file and fails loudly when it cannot.
            return soundOffer(.rebuildAudio, originalProtected: originalProtected)
        case (.sound, .warning) where sound.canBalance:
            return soundOffer(.balanceAudio, originalProtected: originalProtected)
        default:
            return nil
        }
    }

    private static func soundOffer(_ fix: MediaRepairFix, originalProtected: Bool) -> MediaRepairOffer {
        MediaRepairOffer(fix: fix, answers: .sound,
                         unavailableReason: originalProtected ? protectedSoundReason : nil)
    }

    /// Every fix, for the sheet's "More repairs": the ones the card earned
    /// (ticked by default) first, then the rest — each available or not,
    /// with the reason in plain words. A fix nothing asked for is offered
    /// only where it can't hurt a file that plays properly: remux always,
    /// rebuilt sound when there is sound, balance only with a channel
    /// measurement; removing repeated frames never (it would cut real
    /// stills). O(rows).
    static func allOffers(for card: MediaReportCard?, sound: MediaRepairSoundFacts, soundExpected: Bool,
                          hasPicture: Bool, hasSound: Bool,
                          soundSource: MediaRepairSoundSource? = nil) -> [MediaRepairOffer] {
        let earned = card.map {
            offers(for: $0, sound: sound, soundExpected: soundExpected, originalProtected: false, soundSource: soundSource)
        } ?? [MediaRepairOffer(fix: .remux, answers: nil, unavailableReason: nil)]
        let present = Set(earned.map(\.fix))
        let more = MediaRepairRecipe.order.filter { !present.contains($0) }.map {
            MediaRepairOffer(fix: $0, answers: nil,
                             unavailableReason: moreRepairsReason($0, card: card, sound: sound,
                                                                  soundExpected: soundExpected,
                                                                  hasPicture: hasPicture, hasSound: hasSound,
                                                                  soundSource: soundSource))
        }
        return earned + more
    }

    static func moreRepairsReason(_ fix: MediaRepairFix, card: MediaReportCard?, sound: MediaRepairSoundFacts,
                                  soundExpected: Bool, hasPicture: Bool, hasSound: Bool,
                                  soundSource: MediaRepairSoundSource? = nil) -> String? {
        switch fix {
        case .remux: return nil
        case .removeRepeatedFrames:
            guard hasPicture else { return "This file has no picture." }
            return card == nil
                ? "Verify the file first — only Verify can tell repeated frames from real stills."
                : "Verify didn't find repeated frames; removing them from this file would cut real still moments."
        case .rebuildAudio:
            return hasSound ? nil : "This file has no sound."
        case .balanceAudio:
            guard hasSound else { return "This file has no sound." }
            return sound.canBalance ? nil : "Needs a full Verify that measures each sound channel first."
        case .addSound:
            return MediaRepairSoundSource.moreRepairsReason(soundSource, soundExpected: soundExpected,
                                                            hasPicture: hasPicture, hasSound: hasSound)
        }
    }

    /// Repair… in the row menu. `card` is the record's card (nil = never
    /// verified); a card for a different file size is stale = no card.
    /// `lifecycle` = the sheet has a Link / Confirm action for this file,
    /// which keeps the item enabled even when there is nothing to fix.
    /// `soundExpected`: as for `offers` — the caller's one value.
    static func menuState(card: MediaReportCard?, fileSizeBytes: Int64, sound: MediaRepairSoundFacts,
                          soundExpected: Bool,
                          reachable: Bool, selectionCount: Int, lifecycle: Bool = false) -> MediaRepairMenuState {
        guard selectionCount == 1 else {
            return .disabled(help: "Repair works on one file at a time — select a single file.")
        }
        guard reachable else {
            return .disabled(help: "The file's drive isn't connected.")
        }
        guard let card, card.isCurrent(forSizeBytes: fileSizeBytes) else { return .verifyFirst }
        let fixes = offers(for: card, sound: sound, soundExpected: soundExpected, originalProtected: false)
            .filter { $0.answers != nil }
        if fixes.isEmpty {
            if lifecycle { return .ready(count: 0) }
            // The card DID note the missing sound; the plan stood down on it.
            if !soundExpected, card.checks.contains(where: CheckMediaRules.isNoSoundRow) {
                return .disabled(help: silentFilmNothingToRepairHelp)
            }
            return .disabled(help: "The last Verify found nothing to repair — the file plays properly. Run a full Verify to look deeper.")
        }
        return .ready(count: fixes.count)
    }
}
