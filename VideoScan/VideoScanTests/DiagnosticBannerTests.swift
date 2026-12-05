// DiagnosticBannerTests.swift
// "No sound" as a flag Rick can't miss, and Repair… as its one door
// (Rick 2026-10-10).
//
//   LOGIC   the banner from a card: sound / no sound / may-be / pair half /
//           pre-1980; the Get Info guard over a stale card; the multi-file
//           count chip; the Repair prefill carrying the candidate into the
//           plan, the selection and the recipe (ticked ONLY on a measured
//           length match; a may-be is unticked with "run a full Verify
//           first"); the add-sound proof on tallies.
//   The real-ffmpeg media matrix and the Verify → Repair sensor are in
//   DiagnosticBannerMediaTests.swift.

import Foundation
import SwiftUI
import Testing
import VideoScanCore
@testable import VideoScan

// MARK: - Shared values

enum DiagnosticBannerFixtures {

    static let pictureID = UUID()

    static func candidate(_ name: String = "Thanksgiving2009-Blu-ray.ac3", seconds: Double = 5422,
                          path: String? = nil) -> SoundCopyCandidate {
        SoundCopyCandidate(id: UUID(), filename: name, fullPath: path ?? "/Volumes/RAID/Thanksgiving/\(name)",
                           volume: "RAID", durationSeconds: seconds, isArchiveCopy: false,
                           electionKey: DuplicateKeeperPolicy.ElectionKey(availability: 2, precedence: 1,
                                                                          humanMetadata: 0, technical: 0, path: ""),
                           relation: "sound file")
    }

    /// A same-folder sound file: measured (length delta) or a may-be (nil).
    static func pair(delta: Double?, audio: SoundCopyCandidate = candidate()) -> SoundPairCandidate {
        SoundPairCandidate(audio: audio, sameFolder: true, sameFootage: false, sameNameStart: true, lengthDelta: delta)
    }

    /// A Verify card whose Sound track row is what SoundPresencePolicy
    /// writes for `presence` (the CheckMediaRules row), or a sound-pass row.
    static func card(_ presence: SoundPresence?) -> MediaReportCard {
        let soundRow: MediaCheck
        if let presence, let verdict = presence.verdict, let sentence = presence.sentence {
            soundRow = MediaCheck(kind: .sound, verdict: verdict, sentence: sentence, fix: presence.fix)
        } else {
            soundRow = MediaCheck(kind: .sound, verdict: .ok, sentence: "The sound plays at a healthy level on every channel.")
        }
        return MediaReportCard(tier: .full, checkedAt: Date(), fileSizeBytes: 1, headline: "",
                               checks: [MediaCheck(kind: .decode, verdict: .ok, sentence: "Every frame decoded cleanly."),
                                        soundRow])
    }

    static let noSound2009 = SoundPresence.noSound(year: 2009, source: .filename)
}

// MARK: - The banner from a card

@Suite("Diagnostic banner — No sound from a card")
struct DiagnosticBannerNoSoundTests {

    typealias F = DiagnosticBannerFixtures

    @Test func aFileWithSoundGetsNoBanner() {
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: F.card(nil), advice: nil) == nil)
    }

    @Test func noSoundIsAYellowWarningWithTheSymbolHeadlineAndRepair() throws {
        let b = try #require(DiagnosticBanner.noSound(recordID: F.pictureID, card: F.card(F.noSound2009), advice: nil))
        #expect(b.severity == .warning)
        #expect(b.symbol == "speaker.slash.fill")
        #expect(b.headline == "No sound")
        #expect(b.nextStep == "No matching sound found yet \u{2014} Repair\u{2026} can look for one.")
        #expect(b.action == .repair(MediaRepairPrefill(recordID: F.pictureID, soundSource: nil)))
        #expect(b.action?.title == "Repair\u{2026}")
        #expect(DiagnosticSeverity.warning.tint == .yellow)
        #expect(DiagnosticSeverity.warning.symbolColor == .black, "never yellow-on-white text: black symbol on the yellow badge")
    }

    @Test func aMeasuredMatchNamesTheFileAndCarriesIt() throws {
        let p = F.pair(delta: 0.03)
        let b = try #require(DiagnosticBanner.noSound(recordID: F.pictureID, card: F.card(F.noSound2009),
                                                      advice: .combine(p)))
        #expect(b.nextStep == "Its sound is probably Thanksgiving2009-Blu-ray.ac3 (same folder, same length). Use Repair\u{2026} to add it.")
        #expect(b.action == .repair(MediaRepairPrefill(recordID: F.pictureID, soundSource: .measured(p))))
    }

    @Test func aMaybeAsksForAFullVerifyFirst() throws {
        let p = F.pair(delta: nil)
        let b = try #require(DiagnosticBanner.noSound(recordID: F.pictureID, card: F.card(F.noSound2009),
                                                      advice: .maybeCombine(p)))
        #expect(b.nextStep.hasPrefix("Its sound may be Thanksgiving2009-Blu-ray.ac3 (same folder, length not measured yet)."))
        #expect(b.nextStep.contains("Run a full Verify first"))
        #expect(!b.nextStep.contains("probably"))
        #expect(b.action == .repair(MediaRepairPrefill(recordID: F.pictureID, soundSource: .maybe(p))))
    }

    @Test func pairHalfAndPre1980GetNoBanner() {
        let pair = F.card(.videoHalfOfPair(soundFile: "test_A01.mxf"))
        let film = F.card(.silentFilmEra(year: 1972, source: .userDate))
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: pair, advice: nil) == nil)
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: film, advice: nil) == nil)
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: film,
                                         live: .probed(.silentFilmEra(year: 1972, source: .userDate)), advice: nil) == nil)
    }

    /// GH #370 (Rick 2026-11-25): Verify wrote the no-sound row, THEN the
    /// file was paired with its sound. The live assessment decides: the
    /// banner stops saying "No sound" and says where the sound is; the
    /// stored row stays on the card as evidence.
    @Test func aPairedPictureSaysItsSoundComesFromItsPair() throws {
        let card = F.card(F.noSound2009)
        #expect(CheckMediaRules.hasNoSoundRow(card), "fixture: the card still carries the no-sound row")
        let b = try #require(DiagnosticBanner.noSound(recordID: F.pictureID, card: card,
                                                      live: .probed(.videoHalfOfPair(soundFile: "test_A01.wav")), advice: nil))
        #expect(b.severity == .info, "not the yellow warning")
        #expect(b.id == DiagnosticBanner.pairedSoundID)
        #expect(b.headline == "No sound track of its own")
        #expect(b.nextStep == "Its sound comes from its pair, test_A01.wav \u{2014} play or combine the two together.")
        #expect(b.action == nil, "nothing to repair: the sound is known")
        #expect(CheckMediaRules.hasNoSoundRow(card), "the card row is evidence; nothing rewrote it")
    }

    @Test func aPairedPictureWhoseCardNeverSaidNoSoundKeepsTheQuietNote() {
        let pairCard = F.card(.videoHalfOfPair(soundFile: "test_A01.wav"))
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: pairCard,
                                         live: .probed(.videoHalfOfPair(soundFile: "test_A01.wav")), advice: nil) == nil)
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: nil,
                                         live: .probed(.videoHalfOfPair(soundFile: "test_A01.wav")), advice: nil) == nil)
    }

    /// REVIEW (GH #370, reviewer 2026-11-25) — pins DiagnosticBanner.swift:85.
    /// The paired-sound banner REPLACES Media Info's verdict line
    /// (MediaInfoSheet.verdictBox). When the card carries another Warning
    /// (here: timestamps), an info banner downgrades the visible verdict
    /// from Warning to Info and hides that warning behind the collapsed
    /// Report card. The pair answers the sound question only; it must never
    /// soften a non-sound warning.
    @Test func thePairedSoundBannerNeverHidesAnotherWarning() {
        var card = F.card(F.noSound2009)
        card.checks.append(MediaCheck(kind: .timestamps, verdict: .warning,
                                      sentence: "The timing jumps in 3 places."))
        #expect(CheckMediaRules.hasNoSoundRow(card), "fixture: the no-sound row is on the card")
        let b = DiagnosticBanner.noSound(recordID: F.pictureID, card: card,
                                         live: .probed(.videoHalfOfPair(soundFile: "test_A01.wav")), advice: nil)
        // Either no banner (the card's own headline, which names the other
        // warning, shows) or a banner no quieter than the card's worst row.
        if let b {
            #expect(b.severity != .info, "an info banner over a card with a Warning row understates the file")
        }
    }

    /// Get Info over a card written before the rule (no no-sound row):
    /// the live assessment still raises the banner.
    @Test func theLiveAssessmentWinsOverAStaleCard() {
        let stale = MediaReportCard(tier: .full, checkedAt: Date(), fileSizeBytes: 1,
                                    headline: CheckMediaRules.fullPassHeadline,
                                    checks: [.notRun(.sound, because: "this file has no sound track")])
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: stale, advice: nil) == nil)
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: stale, live: .probed(F.noSound2009), advice: nil) != nil)
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: nil, live: .probed(F.noSound2009), advice: nil) != nil,
                "never verified: still flagged")
    }

    @Test func aCopyWithSoundIsNamedAndRepairStillLooks() throws {
        let watch = F.candidate("Thanksgiving2009-ProRes.mov")
        let b = try #require(DiagnosticBanner.noSound(recordID: F.pictureID, card: F.card(F.noSound2009),
                                                      advice: .watch(watch)))
        #expect(b.nextStep.contains("Thanksgiving2009-ProRes.mov (RAID)"))
        #expect(b.action == .repair(MediaRepairPrefill(recordID: F.pictureID, soundSource: nil)),
                "a copy to watch is not a sound file to add; the Repair sheet looks itself")
    }

    @Test func verdictsMapToSeverities() {
        #expect(DiagnosticSeverity(verdict: .problem) == .error)
        #expect(DiagnosticSeverity(verdict: .warning) == .warning)
        #expect(DiagnosticSeverity(verdict: .ok) == nil)
        #expect(DiagnosticSeverity(verdict: .notRun(reason: "x")) == nil)
    }
}

// MARK: - Get Info's verdict box: the live assessment decides (GH #370, remainder)

/// Rick 2026-11-25 on GH #370: "live assessment decides; the card row stays
/// evidence". The paired case shipped in bc88aa3e7. This is the rest: a
/// picture-only file Verified while dated 1990 (the card carries the no-sound
/// Warning row), then RE-DATED to 1975. The banner ORed the stored row with
/// the live answer, and the verdict line under it read the stored headline
/// and icon — both kept saying "No sound".
///
/// `box` is MediaInfoSheet.verdictBox as values: the banner when there is
/// one, else the headline and the icon's verdict (the sensor below pins that
/// the sheet makes exactly these calls). TRUTH in both directions; LOGIC for
/// another warning and a Problem on the card; ISOLATION: a card and a live
/// answer that contradict each other. Scale / media matrix: N/A (one card,
/// no decode — the real-file matrix is SoundPresenceMediaMatrixTests).
@MainActor
@Suite("Get Info verdict box — the live sound assessment decides (GH #370)")
struct GetInfoLiveSoundVerdictTests {

    typealias F = DiagnosticBannerFixtures

    /// A full Verify card as CheckMediaRules writes it for a picture-only
    /// file: the policy's Sound row for `stored`, the headline from the rows.
    static func verified(_ stored: SoundPresence?, tier: MediaReportCard.Tier = .full,
                         extra: [MediaCheck] = []) -> MediaReportCard {
        var card = F.card(stored)
        card.checks += extra
        return MediaReportCard(tier: tier, checkedAt: card.checkedAt, fileSizeBytes: 1,
                               headline: CheckMediaRules.headline(checks: card.checks, tier: tier,
                                                                  hasSound: stored == nil, timing: nil),
                               checks: card.checks)
    }

    struct Box {
        let banner: DiagnosticBanner?
        let headline: String
        let verdict: MediaCheckVerdict
        let isQuickPass: Bool
    }

    /// `basis`: .probe = Get Info's probe answered; .catalog = it has not
    /// (offline, still loading) and the streams are the catalog's field.
    static func box(_ card: MediaReportCard, live: SoundPresence, basis: LiveSoundPresence.Basis = .probe) -> Box {
        box(card, LiveSoundPresence(live, basis: basis))
    }

    static func box(_ card: MediaReportCard, _ live: LiveSoundPresence) -> Box {
        let shown = SoundPresencePolicy.display(card: card, live: live)
        return Box(banner: DiagnosticBanner.noSound(recordID: F.pictureID, card: card, live: live, advice: nil),
                   headline: shown.headline, verdict: shown.verdict, isQuickPass: shown.isQuickPass)
    }

    static func pictureOnly(year: String, streamType: StreamType = .videoOnly) -> VideoRecord {
        let r = VideoRecord()
        r.filename = "test_reel.m2v"
        r.fullPath = "/Volumes/test_Archive/test_reel.m2v"
        r.streamTypeRaw = streamType.rawValue
        r.sizeBytes = 1
        r.userDate = year
        return r
    }

    static let noSound1990 = SoundPresence.noSound(year: 1990, source: .userDate)
    static let film1975 = SoundPresence.silentFilmEra(year: 1975, source: .userDate)

    @Test("RED #370 TRUTH: Verified dated 1990, re-dated 1975 — no banner, and the line and icon say what today's date says")
    func aRedatedSilentFilmFollowsTheLiveAssessment() throws {
        let card = Self.verified(Self.noSound1990)
        try #require(card.headline == "No sound — this copy has no audio track." && card.verdict == .warning,
                      "fixture: the stored card says No sound")
        let shown = Self.box(card, live: Self.film1975)
        #expect(shown.banner == nil, "the stored row raised the yellow No sound banner over a live 'silent film, 1975'")
        #expect(shown.headline == "Silent (normal for film before 1980).", Comment(rawValue: shown.headline))
        #expect(shown.verdict == .ok, "the icon follows today's date")
        #expect(CheckMediaRules.hasNoSoundRow(card), "the card row is evidence; nothing rewrote it")
    }

    @Test("RED #370 TRUTH: the same on a real record — Get Info's own presence call, the date Rick typed")
    func aRedatedRecordFollowsItsCurrentDate() throws {
        let r = Self.pictureOnly(year: "1990")
        let before = CheckMediaRules.getInfoLiveSound(record: r, probed: nil)
        r.mediaReportCard = Self.verified(before.presence)
        try #require(before == .fromCatalog(Self.noSound1990)
                        && Self.box(Self.verified(before.presence), before).banner?.id == DiagnosticBanner.noSoundID,
                      "fixture: dated 1990 it is flagged")
        r.userDate = "1975"
        let live = CheckMediaRules.getInfoLiveSound(record: r, probed: nil)
        #expect(live == .fromCatalog(Self.film1975), "the date is a catalog fact: a re-date decides without a probe")
        let card = r.mediaReportCard ?? Self.verified(nil)
        let shown = Self.box(card, live)
        #expect(shown.banner == nil && shown.verdict == .ok && shown.headline == "Silent (normal for film before 1980).",
                "banner \(shown.banner?.headline ?? "none") · \(shown.verdict.word) · \(shown.headline)")
        // …and back again: the date decides in the other direction too.
        r.userDate = "1990"
        let again = Self.box(card, CheckMediaRules.getInfoLiveSound(record: r, probed: nil))
        #expect(again.banner?.id == DiagnosticBanner.noSoundID && again.verdict == .warning)
    }

    @Test("RED #370 TRUTH: the card says No sound, a PROBE finds a sound track — no banner, never 'No sound', never OK on a row nobody checked")
    func aLiveSoundTrackOverridesAStoredNoSound() {
        let card = Self.verified(Self.noSound1990)
        let shown = Self.box(card, live: .notApplicable, basis: .probe)
        #expect(shown.banner == nil, "a file with sound must not carry the No sound banner")
        #expect(!shown.headline.contains("No sound"), Comment(rawValue: shown.headline))
        #expect(shown.headline == "Sound not checked — the last Verify found no sound track, which no longer matches this file.",
                Comment(rawValue: shown.headline))
        if case .notRun = shown.verdict {} else {
            Issue.record("the sound that is there was never checked: not \(shown.verdict.word)")
        }
    }

    @Test("TRUTH, the reverse: the card says the sound is fine (or silent film), the live assessment says no sound — the loud banner and a warning")
    func aLiveNoSoundOverridesAStoredAllClear() throws {
        for (label, card) in [("sound was fine", Self.verified(nil)), ("silent film, 1975", Self.verified(Self.film1975))] {
            try #require(card.verdict == .ok && !CheckMediaRules.hasNoSoundRow(card), "fixture \(label): the card is an all-clear")
            let shown = Self.box(card, live: Self.noSound1990)
            #expect(shown.banner?.id == DiagnosticBanner.noSoundID && shown.banner?.severity == .warning, "\(label)")
            #expect(shown.verdict == .warning, "\(label)")
            #expect(shown.headline == "No sound — this copy has no audio track.", "\(label): \(shown.headline)")
        }
    }

    @Test("RED #370 LOGIC: another warning on the card stays — the line drops only the sound claim it no longer stands behind")
    func anotherWarningSurvivesTheRedate() throws {
        let timing = MediaCheck(kind: .timestamps, verdict: .warning, sentence: "The timing jumps in 3 places.")
        let card = Self.verified(Self.noSound1990, extra: [timing])
        try #require(card.headline.hasPrefix("No sound — this copy has no audio track. Also to look at: "),
                      "fixture: \(card.headline)")
        let shown = Self.box(card, live: Self.film1975)
        #expect(shown.banner == nil)
        #expect(shown.verdict == .warning, "the timing warning is still a warning")
        #expect(shown.headline == "Silent (normal for film before 1980). Also to look at: "
                + MediaCheckKind.timestamps.title.lowercased() + ".", Comment(rawValue: shown.headline))
    }

    @Test("LOGIC: a Problem on the card is never softened by a re-date; agreeing answers change nothing")
    func aProblemAndAnAgreementAreLeftAlone() {
        let cut = MediaCheck(kind: .truncation, verdict: .problem, sentence: "The file is cut short.")
        let broken = Self.verified(Self.noSound1990, extra: [cut])
        let shown = Self.box(broken, live: Self.film1975)
        #expect(shown.banner == nil && shown.verdict == .problem && shown.headline == broken.displayHeadline)
        // Stored and live agree (still 1990): the loud banner, the card's own words.
        let card = Self.verified(Self.noSound1990)
        let same = Self.box(card, live: Self.noSound1990)
        #expect(same.banner?.id == DiagnosticBanner.noSoundID && same.verdict == .warning && same.headline == card.headline)
        // No live assessment at all (the Verify job's own row): the card just written decides.
        #expect(DiagnosticBanner.noSound(recordID: F.pictureID, card: card, advice: nil)?.id == DiagnosticBanner.noSoundID)
    }

    @Test("SENSOR: Get Info hands its live assessment, with its basis, to the banner; the verdict line is ONE value from the policy that the view only draws")
    func getInfoPassesTheLiveAssessment() throws {
        let code = try SourceTree.appCode(named: "MediaInfoSheet.swift")
        #expect(code.contains("DiagnosticBanner.noSound(recordID: r.id, card: card, live: live, advice: soundAdvice)"))
        #expect(code.contains("let shown = SoundPresencePolicy.display(card: card, live: live)"))
        // Bound once per body pass, then handed down.
        #expect(code.contains("let live = liveSound\n        let banner = noSoundBanner(live)\n        VStack"))
        #expect(code.components(separatedBy: "liveSound").count - 1 == 3, "liveSound: its definition, the body's one binding, the lookup task")
        #expect(code.contains("Text(AudioTrouble.displaySoundSentence(shown.headline))"))
        #expect(code.contains("MediaVerdictIcon(verdict: shown.verdict, quickPassOnly: shown.isQuickPass)"))
        #expect(code.contains("CheckMediaRules.getInfoLiveSound(record: request.record, probed: probed)"))
        // The three are never recombined in the view (review 2026-12-04).
        for own in ["displayVerdict(", "displayHeadline(", "isQuickPassOnly", "card.displayHeadline"] {
            #expect(!code.contains(own), "MediaInfoSheet builds its verdict line itself: \(own)")
        }
    }

    // MARK: Review 2026-12-04 (the reviewer's red tests, adopted)

    // A QUICK card is never drawn as the solid green "healthy" tick (Rick
    // 2026-10-07, MediaReportCard.isQuickPassOnly). On fe3b4cf5a the policy
    // lifted the stale row to OK and the sheet's own expression
    // (`shown == card.verdict && card.isQuickPassOnly`) came out false.
    @Test("REVIEW RED: a QUICK-check card re-dated to silent film is a quick pass — grey tick, quick-pass words — exactly as if Verified today",
          arguments: [LiveSoundPresence.Basis.probe, .catalog])
    func aQuickCardRedatedToSilentFilmIsNotASolidGreenTick(basis: LiveSoundPresence.Basis) throws {
        let stored = Self.verified(Self.noSound1990, tier: .quick)
        try #require(stored.tier == .quick && stored.verdict == .warning && CheckMediaRules.hasNoSoundRow(stored))
        let live = LiveSoundPresence(Self.film1975, basis: basis)
        let shown = SoundPresencePolicy.display(card: stored, live: live)
        #expect(!(shown.verdict == .ok && !shown.isQuickPass),
                "a quick check that never decoded the file is drawn with the solid green tick")
        #expect(shown.verdict == .ok && shown.isQuickPass && shown.headline == MediaReportCard.quickPassHeadline,
                "\(shown)")
        // The same file Verified (quick) TODAY, dated 1975: the same value.
        let fresh = Self.verified(Self.film1975, tier: .quick)
        try #require(fresh.isQuickPassOnly)
        #expect(shown == SoundPresencePolicy.display(card: fresh, live: live), "re-dated and re-verified must read the same")
        #expect(Self.box(stored, live).banner == nil)
        // A quick card with another warning is not a pass of any kind; a FULL card is never a quick pass.
        let timing = MediaCheck(kind: .timestamps, verdict: .warning, sentence: "The timing jumps in 3 places.")
        let mixed = SoundPresencePolicy.display(card: Self.verified(Self.noSound1990, tier: .quick, extra: [timing]), live: live)
        #expect(mixed.verdict == .warning && !mixed.isQuickPass)
        let full = SoundPresencePolicy.display(card: Self.verified(Self.noSound1990), live: live)
        #expect(full.verdict == .ok && !full.isQuickPass)
    }

    @Test("LOGIC: for every card and every live answer the quick-pass flag is exactly 'a quick card shown as OK' — an untouched quick pass still reads as one",
          arguments: [MediaReportCard.Tier.quick, .full])
    func theQuickPassFlagFollowsTheVerdictShown(tier: MediaReportCard.Tier) {
        let stored: [SoundPresence?] = [nil, Self.film1975, Self.noSound1990, .videoHalfOfPair(soundFile: "test_reel.wav")]
        let lives: [SoundPresence] = [.notApplicable, Self.film1975, Self.noSound1990, .videoHalfOfPair(soundFile: "test_reel.wav")]
        for s in stored {
            let card = Self.verified(s, tier: tier)
            for p in lives {
                for basis in [LiveSoundPresence.Basis.probe, .catalog] {
                    let shown = SoundPresencePolicy.display(card: card, live: LiveSoundPresence(p, basis: basis))
                    #expect(shown.isQuickPass == (tier == .quick && shown.verdict == .ok), "\(String(describing: s)) / \(p) / \(basis): \(shown)")
                    if shown.isQuickPass { #expect(shown.headline == MediaReportCard.quickPassHeadline) }
                    if s == p || (s == nil && p == .notApplicable) {
                        #expect(shown == SoundVerdictDisplay(verdict: card.verdict, headline: card.displayHeadline,
                                                             isQuickPass: card.isQuickPassOnly),
                                "card and live agree: the card's own line (\(p), \(basis))")
                    }
                }
            }
        }
    }

    // No probe ran (file offline / still loading): the "live" streams are
    // the CATALOG's stream_type field. "which no longer matches this file"
    // is then a statement nothing measured — the card decides.
    @Test("REVIEW RED: with no probe, a catalog field alone never says the Verify card 'no longer matches this file' — the card decides",
          arguments: [StreamType.ffprobeFailed, .noStreams, .videoAndAudio])
    func withNoProbeTheCardIsNotCalledStale(streamType: StreamType) throws {
        let r = Self.pictureOnly(year: "1990", streamType: streamType)
        let card = Self.verified(Self.noSound1990)
        r.mediaReportCard = card
        try #require(card.isCurrent(forSizeBytes: r.sizeBytes))
        let live = CheckMediaRules.getInfoLiveSound(record: r, probed: nil)   // what the sheet holds before/without a probe
        try #require(live == .fromCatalog(.notApplicable), "fixture: the catalog field says there is nothing to flag")
        let shown = Self.box(card, live)
        #expect(!shown.headline.contains("no longer matches this file"),
                "nothing was probed (catalog stream type '\(streamType.rawValue)'), yet the line reads: \(shown.headline)")
        #expect(shown.headline == card.headline && shown.verdict == .warning && !shown.isQuickPass, "the card's own line")
        #expect(shown.banner?.id == DiagnosticBanner.noSoundID, "and the card's own banner, as when there is no live answer at all")
        // The same answer from a real probe DOES overrule the card.
        let probed = Self.box(card, .probed(.notApplicable))
        #expect(probed.banner == nil && probed.headline.contains("no longer matches this file"))
        // And the catalog still decides what it knows first-hand: a card with no such row is untouched.
        let clean = Self.verified(nil)
        #expect(Self.box(clean, live).headline == clean.displayHeadline && Self.box(clean, live).banner == nil)
    }

    @Test("WORDS: the quiet sound note under the verdict line does not repeat its first sentence")
    func theSoundNoteIsNotPrintedTwice() {
        let pair = SoundPresence.videoHalfOfPair(soundFile: "test_reel.wav")
        let timing = MediaCheck(kind: .timestamps, verdict: .warning, sentence: "The timing jumps in 3 places.")
        func line(_ card: MediaReportCard, _ p: SoundPresence) -> SoundVerdictDisplay {
            SoundPresencePolicy.display(card: card, live: .probed(p))
        }
        // Re-dated: the verdict line says "Silent (normal for film before 1980)." — the note adds only its reason.
        #expect(SoundPresencePolicy.soundNoteHeadline(Self.film1975, under: line(Self.verified(Self.noSound1990), Self.film1975)) == nil)
        #expect(SoundPresencePolicy.soundNoteHeadline(Self.film1975,
                    under: line(Self.verified(Self.noSound1990, extra: [timing]), Self.film1975)) == nil)
        #expect(SoundPresencePolicy.soundNoteHeadline(pair, under: line(Self.verified(Self.noSound1990, extra: [timing]), pair)) == nil)
        // Verified today (the line is the full pass's), a quick pass, or no card: the note says it, once.
        #expect(SoundPresencePolicy.soundNoteHeadline(Self.film1975, under: line(Self.verified(Self.film1975), Self.film1975))
                    == SoundPresencePolicy.silentFilmTitle)
        #expect(SoundPresencePolicy.soundNoteHeadline(Self.film1975,
                    under: line(Self.verified(Self.noSound1990, tier: .quick), Self.film1975)) == SoundPresencePolicy.silentFilmTitle)
        #expect(SoundPresencePolicy.soundNoteHeadline(Self.film1975, under: nil) == SoundPresencePolicy.silentFilmTitle)
        #expect(SoundPresencePolicy.soundNoteHeadline(pair, under: nil) == pair.headline)
        // Nothing to note: a file with sound; a warning (the banner says it).
        #expect(SoundPresencePolicy.soundNoteHeadline(.notApplicable, under: nil) == nil)
        #expect(SoundPresencePolicy.soundNoteHeadline(Self.noSound1990, under: nil) == nil)
    }

    @Test("SENSOR: the sound note asks the policy whether the verdict line already said it")
    func theSoundNoteAsksThePolicy() throws {
        let code = try SourceTree.appCode(named: "MediaInfoSheet.swift")
        #expect(code.contains("SoundPresencePolicy.soundNoteHeadline(presence, under: shownVerdictLine(live, banner: banner))"))
    }

    // MARK: Review round 2 (2026-12-04)

    // The new cell from c277d809f: the card has the no-sound row, no probe
    // answered, the catalog says nothing to flag — the card decides and the
    // loud banner shows. The lookup and its row were still gated on the raw
    // presence, so the banner said "No matching sound found yet" for good.
    @Test("REVIEW RED: whenever the loud No sound banner is the one shown, Get Info looks for the sound — also when only the card says so")
    func theShownBannerHasALookupBehindIt() throws {
        let r = Self.pictureOnly(year: "1990", streamType: .videoAndAudio)
        let card = Self.verified(Self.noSound1990)
        r.mediaReportCard = card
        let live = CheckMediaRules.getInfoLiveSound(record: r, probed: nil)
        let banner = DiagnosticBanner.noSound(recordID: r.id, card: card, live: live, advice: nil)
        try #require(banner?.id == DiagnosticBanner.noSoundID && !live.presence.isWarning && banner?.nextStep == DiagnosticBanner.noSoundUnknownStep,
                     "fixture: the card's banner over a catalog 'nothing to flag'")
        #expect(DiagnosticBanner.wantsSoundLookup(shown: banner, presence: live.presence))
        // Unchanged everywhere else: a live warning looks (banner or not — a Problem card hides the banner);
        // a pair half, a silent film and a file with sound do not.
        #expect(DiagnosticBanner.wantsSoundLookup(shown: nil, presence: Self.noSound1990))
        let pair = SoundPresence.videoHalfOfPair(soundFile: "test_reel.wav")
        #expect(!DiagnosticBanner.wantsSoundLookup(shown: DiagnosticBanner.noSound(recordID: r.id, card: card, live: .probed(pair), advice: nil),
                                                   presence: pair))
        #expect(!DiagnosticBanner.wantsSoundLookup(shown: nil, presence: Self.film1975))
        #expect(!DiagnosticBanner.wantsSoundLookup(shown: nil, presence: .notApplicable))
        // SENSOR: both gates in the sheet ask it — the row under the banner and the lookup task.
        let code = try SourceTree.appCode(named: "MediaInfoSheet.swift")
        #expect(code.contains("if DiagnosticBanner.wantsSoundLookup(shown: banner, presence: presence) {"))
        #expect(code.contains("guard DiagnosticBanner.wantsSoundLookup(shown: noSoundBanner(live), presence: live.presence),"))
        #expect(!code.contains("presence.isWarning") && !code.contains("soundPresence"), "a gate on the raw presence is back")
    }

    // The reviewer's test, adopted as a KNOWN ISSUE. LiveSoundPresence
    // .deciding guards one direction only. The mirror cell — the catalog's
    // stream type says picture-only, the FULL card decoded the sound and
    // measured it not silent — still lets the catalog field overrule the
    // card (Warning, "No sound — this copy has no audio track.", the loud
    // banner), with nothing probed. The behaviour predates the type; whether
    // the card should decide there awaits Rick's ruling (GH #370 follow-up).
    // withKnownIssue fails the day the issue stops being recorded.
    @Test("KNOWN ISSUE (awaits Rick's ruling, #370 follow-up): a catalog stream type alone overrules a FULL card that measured sound on the file")
    func aCatalogFieldNeverOverrulesACardThatMeasuredSound() {
        var card = Self.verified(nil)
        card.soundMeasuredSilent = false          // the levels pass heard programme on a channel
        let catalog = LiveSoundPresence.fromCatalog(Self.noSound1990)
        withKnownIssue("awaits Rick's ruling, #370 follow-up: the catalog field overrules a card that measured sound") {
            let shown = SoundPresencePolicy.display(card: card, live: catalog)
            #expect(shown == SoundVerdictDisplay(verdict: .ok, headline: card.displayHeadline, isQuickPass: false),
                    "nothing was probed, yet the line reads: \(shown.verdict.word) — \(shown.headline)")
            #expect(!SoundPresencePolicy.lacksExpectedSound(card: card, live: catalog),
                    "the loud No sound banner, from a catalog field against a decoded sound track")
        }
        // Control (green): a PROBE that finds no sound track does overrule the card.
        let probed = SoundPresencePolicy.display(card: card, live: .probed(Self.noSound1990))
        #expect(probed.verdict == .warning && probed.headline == SoundPresencePolicy.noSoundTitle + ".")
    }
}

// MARK: - The Verify job's count chip

@Suite("Diagnostic banner — Verify job count")
struct NoSoundSummaryTests {

    typealias F = DiagnosticBannerFixtures

    static func item(_ outcome: CheckMediaItem.Outcome) -> CheckMediaItem {
        CheckMediaItem(id: UUID(), filename: "test_clip", outcome: outcome)
    }

    @Test func countsOnlyCheckedFilesWithTheNoSoundRow() {
        let items = [Self.item(.checked(F.card(F.noSound2009))), Self.item(.checked(F.card(nil))),
                     Self.item(.checked(F.card(F.noSound2009))), Self.item(.failed("unreadable")),
                     Self.item(.checked(F.card(.silentFilmEra(year: 1970, source: .userDate))))]
        let s = NoSoundSummary(items)
        #expect(s == NoSoundSummary(affected: 2, total: 5))
        #expect(s.chipText == "2 of 5 have no sound")
        #expect(items.filter { $0.banner != nil }.count == 2, "each affected item has its own banner")
    }

    @Test func singularAndNone() {
        #expect(NoSoundSummary(affected: 1, total: 5).chipText == "1 of 5 has no sound")
        #expect(NoSoundSummary(affected: 0, total: 5).chipText == nil)
        #expect(NoSoundSummary([Self.item(.waiting), Self.item(.cancelled)]).chipText == nil)
    }
}

// MARK: - Repair… carries the candidate

@Suite("Repair add sound — prefill, plan and recipe")
struct MediaRepairAddSoundPlanTests {

    typealias F = DiagnosticBannerFixtures

    private func offer(_ source: MediaRepairSoundSource?) -> MediaRepairOffer? {
        MediaRepairPlan.offers(for: F.card(F.noSound2009), sound: MediaRepairSoundFacts(), soundExpected: true,
                               originalProtected: false, soundSource: source).first { $0.fix == .addSound }
    }

    @Test func aMeasuredCandidateIsTickedAndBecomesTheRecipe() throws {
        let p = F.pair(delta: 0.03)
        let prefill = MediaRepairPrefill(recordID: F.pictureID, advice: .combine(p))
        let o = try #require(offer(prefill.soundSource))
        #expect(o.isAvailable && o.answers == .sound)
        let sel = MediaRepairSelection(offers: [o])
        #expect(sel.chosen == [.addSound], "ticked: a measured length match")
        let recipe = sel.recipe(balance: nil, soundFile: prefill.soundSource?.measured?.audio.fullPath)
        #expect(recipe.applied == [.addSound])
        #expect(recipe.addedSoundPath == p.audio.fullPath)
        #expect(recipe.fileExtension(sourceExtension: "m2v", audioCodec: "") == "mov")
        let args = recipe.ffmpegArgs(input: "/x/test_pic.m2v", output: "/x/test_pic_repaired.mov", picture: nil)
        #expect(args == CombineEngine.buildArgs(videoPath: "/x/test_pic.m2v", audioPath: p.audio.fullPath,
                                                outputPath: "/x/test_pic_repaired.mov", technique: .streamCopy,
                                                withProgress: true, progressPipe: "pipe:2"),
                "the Combine engine's own mux")
        #expect(args.contains("-c:v") && args.contains("copy") && !args.contains("libx264"), "nothing re-encoded")
        #expect(args.last == "/x/test_pic_repaired.mov")
        #expect(MediaRepairSelection.streamLines(recipe, picture: nil)
                .contains("Sound: added from Thanksgiving2009-Blu-ray.ac3 \u{2014} copied exactly, not re-encoded. The sound file is only read."))
    }

    @Test func aMaybeIsShownUntickedWithRunAFullVerifyFirst() throws {
        let o = try #require(offer(.maybe(F.pair(delta: nil))))
        #expect(!o.isAvailable)
        #expect(o.unavailableReason?.contains("run a full Verify first") == true)
        var sel = MediaRepairSelection(offers: [o])
        #expect(sel.chosen.isEmpty)
        sel.set(.addSound, on: true)
        #expect(sel.chosen.isEmpty, "can't be ticked by hand either")
    }

    @Test func nothingFoundOrNotLookedForCannotRun() {
        #expect(offer(.notFound)?.unavailableReason == MediaRepairSoundSource.notFoundReason)
        #expect(offer(nil)?.unavailableReason == MediaRepairSoundSource.notLookedForReason)
        #expect(offer(nil)?.answers == .sound, "still counts for the menu: Repair… opens and looks")
    }

    @Test func addSoundIsItsOwnPass() {
        let both = MediaRepairRecipe(fixes: [.addSound, .remux, .rebuildAudio], balance: nil, soundFile: "/x/test_s.ac3")
        #expect(both.applied == [.addSound])
        #expect(both.skipped.map(\.fix) == [.remux, .rebuildAudio])
        #expect(both.skipped.allSatisfy { $0.reason == MediaRepairRecipe.addSoundAloneReason })
        let noFile = MediaRepairRecipe(fixes: [.addSound, .remux], balance: nil)
        #expect(noFile.applied == [.remux])
        #expect(noFile.skipped.first?.fix == .addSound)
        #expect(noFile.addedSoundPath == nil)
    }

    @Test func moreRepairsNeverAddsSoundToAFileThatHasIt() {
        let r = MediaRepairPlan.allOffers(for: nil, sound: MediaRepairSoundFacts(), soundExpected: false,
                                          hasPicture: true, hasSound: true, soundSource: .measured(F.pair(delta: 0)))
        #expect(r.first { $0.fix == .addSound }?.unavailableReason == "This file already has sound.")
    }

    @Test func theFreeSpaceCheckCountsTheSoundFile() {
        let recipe = MediaRepairRecipe(fixes: [.addSound], balance: nil, soundFile: "/x/test_s.ac3")
        let need = MediaRepairEngine.requiredFreeBytes(recipe: recipe, sourceBytes: 1_000, durationSeconds: 10,
                                                       addedSoundBytes: 500)
        #expect(need == 1_500 + MediaRepairEngine.headroomBytes)
    }

    @Test func anUnreachableSoundFileIsRefusedBeforeAnyWrite() {
        var facts = MediaRepairPreflightFacts()
        facts.addedSoundExists = false
        let req = MediaRepairRequest(sourcePath: "/x/test_pic.m2v", sourceSizeBytes: 1, sourceDurationSeconds: 1,
                                     output: URL(fileURLWithPath: "/x/test_pic_repaired.mov"),
                                     recipe: MediaRepairRecipe(fixes: [.addSound], balance: nil, soundFile: "/y/test_s.ac3"),
                                     outputProtectionNote: nil, archiveCheck: nil)
        #expect(MediaRepairEngine.refusal(req, facts: facts)?.hasPrefix("The sound file isn't reachable") == true)
    }

    // MARK: The proof, on tallies

    private func tally(_ i: Int, _ type: String, _ codec: String, packets: Int, bytes: Int64, ticks: Int64 = 0) -> MediaStreamTally {
        MediaStreamTally(index: i, codecType: type, codec: codec, secondsPerTick: 1.0 / 90_000, sampleRate: nil,
                         packets: packets, bytes: bytes, durationTicks: ticks)
    }

    @Test func theProofIsThePictureUntouchedPlusTheSoundTrack() {
        // Measured 2026-10-10 on a 6 s m2v + ac3: the same bytes and frames;
        // the sound's ticks differ (1/90000 in the .ac3, 1/44100 in the .mov).
        let pic = [tally(0, "video", "mpeg2video", packets: 180, bytes: 289_955)]
        let snd = [MediaStreamTally(index: 0, codecType: "audio", codec: "ac3", secondsPerTick: 1.0 / 90_000,
                                    sampleRate: 44_100, packets: 173, bytes: 144_612, durationTicks: 542_182)]
        let good = [tally(0, "video", "mpeg2video", packets: 180, bytes: 289_955),
                    MediaStreamTally(index: 1, codecType: "audio", codec: "ac3", secondsPerTick: 1.0 / 44_100,
                                     sampleRate: 44_100, packets: 173, bytes: 144_612, durationTicks: 265_728)]
        guard case .identical = MediaRepairParity.compareAddedSound(picture: pic, sound: snd, output: good) else {
            Issue.record("the measured m2v + ac3 mux must pass"); return
        }
        let changedPicture = [tally(0, "video", "mpeg2video", packets: 179, bytes: 289_955), good[1]]
        let noSound = [good[0]]
        let wrongCodec = [good[0], tally(1, "audio", "aac", packets: 173, bytes: 144_612)]
        let cutSound = [good[0], tally(1, "audio", "ac3", packets: 173, bytes: 144_000)]
        for bad in [changedPicture, noSound, wrongCodec, cutSound] {
            if case .identical = MediaRepairParity.compareAddedSound(picture: pic, sound: snd, output: bad) {
                Issue.record("must fail: \(bad)")
            }
        }
    }
}

// MARK: - Repair takes ONE soundExpected value (GH #552)

/// Repair as it read the stored card before GH #552 — the sheet's gate, the
/// plan and the row menu, copied VERBATIM from c8bce72ba so the table below
/// compares real old behaviour with new, not a restatement of the new rule.
enum RepairBefore552 {

    static func needsSound(_ rec: VideoRecord, card: MediaReportCard?) -> Bool {
        rec.measuredSoundPresence.isWarning || (card.map(CheckMediaRules.hasNoSoundRow) ?? false)
    }

    static func unavailableReason(_ source: MediaRepairSoundSource?) -> String? {
        switch source {
        case nil: return MediaRepairSoundSource.notLookedForReason
        case .notFound?: return MediaRepairSoundSource.notFoundReason
        case .maybe(let p)?:
            return "Its sound may be \(p.audio.filename) (\(p.shortReason)) \u{2014} run a full Verify first, so this picture's length can be measured."
        case .measured?: return nil
        }
    }

    static func offers(for card: MediaReportCard, sound: MediaRepairSoundFacts,
                       originalProtected: Bool, soundSource: MediaRepairSoundSource? = nil) -> [MediaRepairOffer] {
        var offers = card.checks.compactMap {
            offer(for: $0, sound: sound, originalProtected: originalProtected, soundSource: soundSource)
        }
        if !offers.contains(where: { $0.fix == .remux }) {
            offers.append(MediaRepairOffer(fix: .remux, answers: nil, unavailableReason: nil))
        }
        return offers
    }

    static func offer(for check: MediaCheck, sound: MediaRepairSoundFacts,
                      originalProtected: Bool, soundSource: MediaRepairSoundSource? = nil) -> MediaRepairOffer? {
        switch (check.kind, check.verdict) {
        case (.sound, .warning) where CheckMediaRules.isNoSoundRow(check):
            return MediaRepairOffer(fix: .addSound, answers: .sound,
                                    unavailableReason: unavailableReason(soundSource)
                                        ?? (originalProtected ? MediaRepairPlan.protectedSoundReason : nil))
        case (.layout, .problem), (.layout, .warning):
            return MediaRepairOffer(fix: .remux, answers: .layout, unavailableReason: nil)
        case (.distinctFrames, .problem):
            return MediaRepairOffer(fix: .removeRepeatedFrames, answers: .distinctFrames, unavailableReason: nil)
        case (.sound, .problem) where sound.canRebuild || !sound.measured:
            return soundOffer(.rebuildAudio, originalProtected: originalProtected)
        case (.sound, .notRun) where sound.canRebuild
                || (!sound.measured && CheckMediaRules.isSoundNotDecodedRow(check)):
            return soundOffer(.rebuildAudio, originalProtected: originalProtected)
        case (.sound, .warning) where sound.canBalance:
            return soundOffer(.balanceAudio, originalProtected: originalProtected)
        default:
            return nil
        }
    }

    private static func soundOffer(_ fix: MediaRepairFix, originalProtected: Bool) -> MediaRepairOffer {
        MediaRepairOffer(fix: fix, answers: .sound,
                         unavailableReason: originalProtected ? MediaRepairPlan.protectedSoundReason : nil)
    }

    static func allOffers(for card: MediaReportCard?, sound: MediaRepairSoundFacts,
                          hasPicture: Bool, hasSound: Bool,
                          soundSource: MediaRepairSoundSource? = nil) -> [MediaRepairOffer] {
        let earned = card.map { offers(for: $0, sound: sound, originalProtected: false, soundSource: soundSource) }
            ?? [MediaRepairOffer(fix: .remux, answers: nil, unavailableReason: nil)]
        let present = Set(earned.map(\.fix))
        let more = MediaRepairRecipe.order.filter { !present.contains($0) }.map {
            MediaRepairOffer(fix: $0, answers: nil,
                             unavailableReason: moreRepairsReason($0, card: card, sound: sound,
                                                                  hasPicture: hasPicture, hasSound: hasSound,
                                                                  soundSource: soundSource))
        }
        return earned + more
    }

    static func moreRepairsReason(_ fix: MediaRepairFix, card: MediaReportCard?, sound: MediaRepairSoundFacts,
                                  hasPicture: Bool, hasSound: Bool,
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
            guard hasPicture else { return "This file has no picture." }
            guard !hasSound else { return "This file already has sound." }
            return unavailableReason(soundSource)
        }
    }

    static func menuState(card: MediaReportCard?, fileSizeBytes: Int64, sound: MediaRepairSoundFacts,
                          reachable: Bool, selectionCount: Int, lifecycle: Bool = false) -> MediaRepairMenuState {
        guard selectionCount == 1 else {
            return .disabled(help: "Repair works on one file at a time — select a single file.")
        }
        guard reachable else {
            return .disabled(help: "The file's drive isn't connected.")
        }
        guard let card, card.isCurrent(forSizeBytes: fileSizeBytes) else { return .verifyFirst }
        let fixes = offers(for: card, sound: sound, originalProtected: false).filter { $0.answers != nil }
        if fixes.isEmpty {
            return lifecycle ? .ready(count: 0)
                : .disabled(help: "The last Verify found nothing to repair — the file plays properly. Run a full Verify to look deeper.")
        }
        return .ready(count: fixes.count)
    }
}

/// GH #552 (Rick 2026-11-25: the LIVE sound assessment decides, not the
/// stored Verify card). Repair read the card's no-sound row in three places —
/// the sheet's lookup gate, the plan, the row menu — so a silent film
/// re-dated before 1980 read "Silent (normal for film before 1980)" in Get
/// Info while Repair looked for, offered and advertised its missing sound.
/// All three now take ONE value, MediaRepairPlan.soundExpected(for:).
///
/// LOGIC + ISOLATION: the old-vs-new table (cards and live answers that
/// contradict each other in every combination). TRUTH: Get Info and Repair
/// agree; nothing says "Looking" unless a lookup runs. SENSOR: the three
/// readers call the one function. Scale / media matrix: N/A (O(card rows) on
/// one record, no decode; the plan's real-file run is
/// DiagnosticBannerVerifySensorTests).
@MainActor
@Suite("Repair — the sheet, the plan and the row menu take one soundExpected value (GH #552)")
struct RepairSoundExpectedTests {

    typealias F = DiagnosticBannerFixtures
    typealias G = GetInfoLiveSoundVerdictTests

    /// What MediaRepairSheet.init builds for a request (and what stays on
    /// screen when its lookup does not run).
    static func sheetOffers(_ r: VideoRecord, source: MediaRepairSoundSource? = nil) -> [MediaRepairOffer] {
        let request = MediaRepairSheetRequest(record: r, audioDiagnosis: nil, onVerify: {}, soundSource: source)
        return MediaRepairSheet.offers(for: request, soundSource: request.soundSource)
    }

    static func menu(_ r: VideoRecord, sound: MediaRepairSoundFacts = MediaRepairSoundFacts()) -> MediaRepairMenuState {
        MediaRepairPlan.menuState(card: r.mediaReportCard, fileSizeBytes: r.sizeBytes, sound: sound,
                                  soundExpected: MediaRepairPlan.soundExpected(for: r),
                                  reachable: true, selectionCount: 1)
    }

    struct Shape: Equatable {
        let fix: MediaRepairFix
        let answers: MediaCheckKind?
        let available: Bool
        init(_ o: MediaRepairOffer) { fix = o.fix; answers = o.answers; available = o.isAvailable }
    }

    // MARK: (1) Old against new, every caller

    @Test("RED #552: old vs new over stream type x date x pair x card shape x caller — Repair changes ONLY for a re-dated silent film, only towards offering less, and there the sheet, the plan and the menu agree")
    func repairChangesOnlyForARedatedSilentFilm() throws {
        let partner = VideoRecord()
        partner.filename = "test_reel.wav"
        partner.streamTypeRaw = StreamType.audioOnly.rawValue
        let timing = MediaCheck(kind: .timestamps, verdict: .warning, sentence: "The timing jumps in 3 places.")
        let cut = MediaCheck(kind: .truncation, verdict: .problem, sentence: "The file is cut short.")
        let apart = MediaCheck(kind: .layout, verdict: .problem, sentence: "Sound and picture are stored apart.")
        var silentTrack = G.verified(nil)
        silentTrack.soundMeasuredSilent = true
        let cards: [(String, MediaReportCard?)] = [
            ("no card", nil), ("sound fine", G.verified(nil)), ("silent film row", G.verified(G.film1975)),
            ("pair row", G.verified(.videoHalfOfPair(soundFile: "test_reel.wav"))),
            ("no-sound row", G.verified(G.noSound1990)), ("no-sound row, quick", G.verified(G.noSound1990, tier: .quick)),
            ("no-sound row + warning", G.verified(G.noSound1990, extra: [timing])),
            ("no-sound row + problem", G.verified(G.noSound1990, extra: [cut])),
            ("no-sound row + layout problem", G.verified(G.noSound1990, extra: [apart])),
            ("measured silent track", silentTrack),
        ]
        let sources: [(String, MediaRepairSoundSource?)] = [("not looked for", nil), ("measured prefill", .measured(F.pair(delta: 0.03)))]
        let facts: [(String, MediaRepairSoundFacts)] = [("no diagnosis", MediaRepairSoundFacts()),
                                                        ("measured, can balance and rebuild", MediaRepairSoundFacts(canBalance: true, canRebuild: true, measured: true))]
        var seen = Set<String>(), filmCells = Set<String>(), wordsOnly = Set<String>(), cells = 0
        for stream in [StreamType.videoOnly, .videoAndAudio, .audioOnly, .ffprobeFailed, .noStreams] {
            for year in ["1975", "1990", ""] {
                for paired in [false, true] {
                    for (label, card) in cards {
                        let r = G.pictureOnly(year: year, streamType: stream)
                        if paired { r.pairedWith = partner }
                        r.mediaReportCard = card
                        let live = r.measuredSoundPresence
                        seen.insert(String(describing: live).prefix { $0 != "(" }.description)
                        let cell = "\(stream.rawValue) / \(year.isEmpty ? "undated" : year) / \(paired ? "paired" : "alone") / \(label)"
                        cells += 1
                        let hasRow = card.map(CheckMediaRules.hasNoSoundRow) ?? false
                        var isFilm = false
                        if case .silentFilmEra = live { isFilm = hasRow }
                        if isFilm { filmCells.insert(cell) }
                        let hasPicture = stream == .videoAndAudio || stream == .videoOnly
                        let hasSound = stream == .videoAndAudio || stream == .audioOnly

                        // Caller 1 — the sheet's lookup gate.
                        let lookedBefore = RepairBefore552.needsSound(r, card: card), looksNow = MediaRepairPlan.soundExpected(for: r)
                        #expect(looksNow == (isFilm ? false : lookedBefore), "gate: \(cell)")
                        if isFilm { #expect(lookedBefore, "fixture: Repair used to look here: \(cell)") }

                        for (factLabel, sound) in facts {
                            // Caller 3 — the row menu.
                            let menuBefore = RepairBefore552.menuState(card: card, fileSizeBytes: r.sizeBytes, sound: sound,
                                                                       reachable: true, selectionCount: 1)
                            let menuNow = Self.menu(r, sound: sound)
                            if isFilm, case .ready(let n) = menuBefore {
                                // One fix fewer — the sound one; nothing left = disabled, like any clean card.
                                #expect(n >= 1 && (n > 1 ? menuNow == .ready(count: n - 1) : !menuNow.isEnabled),
                                        "menu: \(cell) / \(factLabel): \(menuBefore) -> \(menuNow)")
                            } else {
                                #expect(!isFilm, "fixture: the menu used to count Add sound: \(cell)")
                                #expect(menuNow == menuBefore, "menu: \(cell) / \(factLabel): \(menuBefore) -> \(menuNow)")
                            }
                            for (sourceLabel, source) in sources {
                                // Caller 2a — the plan's earned offers.
                                guard let card else { continue }
                                let before = RepairBefore552.offers(for: card, sound: sound, originalProtected: false, soundSource: source)
                                let now = MediaRepairPlan.offers(for: card, sound: sound, soundExpected: looksNow,
                                                                 originalProtected: false, soundSource: source)
                                if isFilm {
                                    #expect(before.contains { $0.fix == .addSound && $0.answers == .sound }, "fixture: \(cell)")
                                    #expect(now == before.filter { $0.fix != .addSound },
                                            "offers: only Add sound goes, nothing takes its place: \(cell) / \(factLabel) / \(sourceLabel)")
                                } else {
                                    #expect(now == before, "offers: \(cell) / \(factLabel) / \(sourceLabel)")
                                }
                            }
                        }
                        for (sourceLabel, source) in sources {
                            // Caller 2b — allOffers as the sheet builds it (earned + More repairs).
                            let before = RepairBefore552.allOffers(for: card, sound: MediaRepairSoundFacts(), hasPicture: hasPicture,
                                                                   hasSound: hasSound, soundSource: source)
                            let now = Self.sheetOffers(r, source: source)
                            let where_ = "\(cell) / \(sourceLabel)"
                            #expect(Set(now.map(\.fix)) == Set(MediaRepairFix.allCases) && now.count == before.count, "sheet: \(where_)")
                            for o in now {
                                let old = try #require(before.first { $0.fix == o.fix })
                                // "Looking" is on screen only while the sheet's lookup will run.
                                if o.unavailableReason == MediaRepairSoundSource.notLookedForReason {
                                    #expect(looksNow && source == nil, "says Looking, nothing looks: \(where_)")
                                }
                                if isFilm, o.fix == .addSound {
                                    #expect(old.answers == .sound && o.answers == nil, "sheet: no longer a fix this card earned: \(where_)")
                                    #expect(!MediaRepairSelection(offers: now).chosen.contains(.addSound), "sheet: not ticked: \(where_)")
                                    #expect(o.isAvailable == (source != nil), "a measured match can still be ticked by hand: \(where_)")
                                    continue
                                }
                                #expect(Shape(o) == Shape(old), "sheet: \(o.fix.rawValue) in \(where_)")
                                guard o.unavailableReason != old.unavailableReason else { continue }
                                // Words only, same offer: the old line said Looking and nothing looked, before or now.
                                #expect(o.fix == .addSound && old.unavailableReason == MediaRepairSoundSource.notLookedForReason
                                            && o.unavailableReason == MediaRepairSoundSource.notExpectedReason
                                            && !lookedBefore && !looksNow, "sheet words: \(where_): \(o.unavailableReason ?? "nil")")
                                wordsOnly.insert(cell)
                            }
                        }
                    }
                }
            }
        }
        #expect(cells == 300)
        #expect(seen == ["notApplicable", "videoHalfOfPair", "silentFilmEra", "noSound", "silentTrack"],
                "the table reaches every live answer: \(seen.sorted())")
        // videoOnly x 1975 x alone x the five cards that carry the row.
        #expect(filmCells.count == 5 && filmCells.allSatisfy { $0.hasPrefix("\(StreamType.videoOnly.rawValue) / 1975 / alone / no-sound row") },
                "\(filmCells.sorted())")
        // Cells where only the More-repairs line changed: picture-only files Repair never looked for
        // (silent film or a pair half whose card has no no-sound row, or no card) used to say "Looking".
        // Picture only x (dated 1975, or paired at any date) x the five cards WITHOUT the row = (2 + 1 + 1) x 5.
        #expect(wordsOnly.count == 20 && wordsOnly.allSatisfy { $0.hasPrefix(StreamType.videoOnly.rawValue) },
                "\(wordsOnly.count): \(wordsOnly.sorted())")
        #expect(wordsOnly.isDisjoint(with: filmCells))
    }

    // MARK: (2) The reviewer's test (round 2 of #370), adopted

    @Test("RED #552: when Repair will not look for sound (re-dated silent film), its plan does not list Add sound as 'Looking for its sound file…' and the menu does not count it",
          arguments: [MediaReportCard.Tier.full, .quick])
    func repairNeverSaysLookingWhenItWillNotLook(tier: MediaReportCard.Tier) throws {
        let r = G.pictureOnly(year: "1975")
        let card = G.verified(G.noSound1990, tier: tier)
        r.mediaReportCard = card
        try #require(CheckMediaRules.hasNoSoundRow(card) && card.isCurrent(forSizeBytes: r.sizeBytes))
        #expect(!MediaRepairPlan.soundExpected(for: r), "one of the changed cells: the sheet does not look")

        // Exactly what the sheet's init builds, and what stays on screen
        // because loadSoundSource() returns at its guard.
        let addSound = try #require(Self.sheetOffers(r).first { $0.fix == .addSound })
        #expect(addSound.unavailableReason != MediaRepairSoundSource.notLookedForReason,
                "the sheet says '\(MediaRepairSoundSource.notLookedForReason)' and no lookup will ever run")
        #expect(addSound.unavailableReason == MediaRepairSoundSource.notExpectedReason)
        #expect(addSound.answers == nil,
                "Get Info says silent film is normal; the plan still lists Add sound as a fix this card earned")

        // The row menu's help: "Show this file's report card and the fixes it offers."
        #expect(Self.menu(r) != .ready(count: 1), "the menu counts Add sound as a fix for a file Get Info calls a normal silent film")
        #expect(!Self.menu(r).isEnabled)

        // Control: dated 1990 the same card looks, says so, and the menu counts it.
        r.userDate = "1990"
        #expect(MediaRepairPlan.soundExpected(for: r))
        let looking = try #require(Self.sheetOffers(r).first { $0.fix == .addSound })
        #expect(looking.unavailableReason == MediaRepairSoundSource.notLookedForReason && looking.answers == .sound)
        #expect(Self.menu(r) == .ready(count: 1))
    }

    // MARK: (3) Get Info and Repair agree

    // Since fe3b4cf5a Get Info said "Silent (normal for film before 1980)"
    // and Repair still went looking for this file's missing sound.
    @Test("RED #552 TRUTH: Get Info and Repair answer 'does this file lack sound it should have' the same way for a re-dated silent film — the sheet's gate, the plan and the menu")
    func getInfoAndRepairAgreeOnARedatedSilentFilm() throws {
        let r = G.pictureOnly(year: "1990")
        let card = G.verified(G.noSound1990)
        r.mediaReportCard = card
        func getInfoFlags() -> Bool {
            G.box(card, CheckMediaRules.getInfoLiveSound(record: r, probed: nil)).banner?.id == DiagnosticBanner.noSoundID
        }
        func repairEarnsSound() -> Bool { Self.sheetOffers(r).contains { $0.fix == .addSound && $0.answers != nil } }
        try #require(getInfoFlags() && MediaRepairPlan.soundExpected(for: r) && repairEarnsSound() && Self.menu(r) == .ready(count: 1),
                     "fixture: dated 1990, both flag it and Repair looks for its sound")
        r.userDate = "1975"
        let live = CheckMediaRules.getInfoLiveSound(record: r, probed: nil)
        try #require(live.presence == G.film1975)
        #expect(!getInfoFlags())
        let said = "Get Info: \(SoundPresencePolicy.display(card: card, live: live).headline)"
        #expect(MediaRepairPlan.soundExpected(for: r) == getInfoFlags(), "\(said) — Repair: looks for sound")
        #expect(repairEarnsSound() == getInfoFlags(), "\(said) — Repair: Add sound is a fix this card earned")
        #expect(Self.menu(r).isEnabled == getInfoFlags(), "\(said) — Repair…: \(Self.menu(r))")
        // Get Info's own Recommended-action box asks with the same live answer it drew the banner from.
        let recommended = MediaRepairPlan.offers(for: card, sound: MediaRepairSoundFacts(),
                                                 soundExpected: SoundPresencePolicy.lacksExpectedSound(card: card, live: live),
                                                 originalProtected: false)
        #expect(!recommended.contains { $0.fix == .addSound })
        // A pair half is unchanged: the card's row decides, Repair still offers to combine.
        let partner = VideoRecord()
        partner.filename = "test_reel.wav"
        partner.streamTypeRaw = StreamType.audioOnly.rawValue
        r.pairedWith = partner
        #expect(MediaRepairPlan.soundExpected(for: r) && repairEarnsSound() && Self.menu(r) == .ready(count: 1),
                "a pair half dated 1975 with the no-sound row: still Add sound")
    }

    // MARK: (4) The prefill

    @Test("RED #552: a file re-dated to 1975 while its Verify row is still up does not open Repair with Add sound ticked — the row's measured match stays available under More repairs")
    func aRedatedFileDoesNotOpenRepairWithAddSoundTicked() throws {
        let r = G.pictureOnly(year: "1990")
        let card = G.verified(G.noSound1990)
        r.mediaReportCard = card
        // The Verify job's row: its banner is built from the card alone and carries the measured match.
        let item = CheckMediaItem(id: r.id, filename: r.filename, outcome: .checked(card), soundAdvice: .combine(F.pair(delta: 0.03)))
        guard case .repair(let prefill)? = item.banner?.action, prefill.soundSource?.measured != nil else {
            Issue.record("fixture: the row's banner carries a measured prefill: \(String(describing: item.banner))"); return
        }
        // MediaRepairLaunchHost.open -> MediaRepairSheet.init.
        func opened() -> MediaRepairSelection { MediaRepairSelection(offers: Self.sheetOffers(r, source: prefill.soundSource)) }
        try #require(opened().chosen == [.addSound], "fixture: dated 1990 the prefill opens Repair with Add sound ticked")
        r.userDate = "1975"
        let sel = opened()
        #expect(!sel.chosen.contains(.addSound), "Get Info says silent film is normal; Repair opens with Add sound ticked")
        #expect(sel.chosen.isEmpty && sel.isRecommendation, "nothing is recommended: \(sel.chosen)")
        let add = try #require(sel.offers.first { $0.fix == .addSound })
        #expect(add.answers == nil && add.isAvailable, "the measured match is still there for a person who knows better")
        r.userDate = "1990"
        #expect(opened().chosen == [.addSound], "and back: the date decides in both directions")
    }

    // MARK: SENSOR

    @Test("SENSOR: Repair's three readers call the one function; none of them reads the card's no-sound row itself")
    func theThreeReadersTakeTheOneValue() throws {
        let sheet = try SourceTree.appCode(named: "MediaRepairSheet.swift")
        #expect(sheet.contains("guard soundSource == nil, MediaRepairPlan.soundExpected(for: record) else { return }"))
        #expect(sheet.contains("soundExpected: MediaRepairPlan.soundExpected(for: r),"))
        let menu = try SourceTree.appCode(named: "CatalogRowContextMenu+Media.swift")
        #expect(menu.contains("soundExpected: MediaRepairPlan.soundExpected(for: rec),"))
        let info = try SourceTree.appCode(named: "MediaInfoSheet.swift")
        #expect(info.contains("soundExpected: SoundPresencePolicy.lacksExpectedSound(card: card, live: live),"))
        let plan = try SourceTree.appCode(named: "MediaRepairPlan.swift")
        for own in ["hasNoSoundRow", "measuredSoundPresence", "lacksExpectedSound", "soundExpected: Bool = "] {
            #expect(!plan.contains(own) && !sheet.contains(own), "Repair decides soundExpected a second time: \(own)")
        }
        let bridge = try SourceTree.appCode(named: "MediaRepairAddSound.swift")
        #expect(bridge.contains("SoundPresencePolicy.lacksExpectedSound(card: card, live: .fromCatalog(record.measuredSoundPresence))"))
        #expect(bridge.components(separatedBy: "lacksExpectedSound(").count - 1 == 1)
    }
}
