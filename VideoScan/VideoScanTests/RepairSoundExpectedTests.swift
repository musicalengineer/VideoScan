// RepairSoundExpectedTests.swift
// GH #552: Repair's sheet, plan and row menu take ONE soundExpected value
// from the live sound assessment (Rick 2026-11-25), as Get Info does.
// Fixtures: DiagnosticBannerFixtures and GetInfoLiveSoundVerdictTests
// (DiagnosticBannerTests.swift).

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

// MARK: - Repair as it was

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

    /// One cell of the table: a record, its card, and both gates.
    struct Cell {
        let record: VideoRecord
        let card: MediaReportCard?
        let label: String
        /// Picture only, dated before 1980, not a pair half, a card carrying the no-sound row.
        let isRedatedFilm: Bool
        let lookedBefore: Bool
        let looksNow: Bool
    }

    static let sources: [(String, MediaRepairSoundSource?)] =
        [("not looked for", nil), ("measured prefill", .measured(DiagnosticBannerFixtures.pair(delta: 0.03)))]
    static let facts: [(String, MediaRepairSoundFacts)] =
        [("no diagnosis", MediaRepairSoundFacts()),
         ("measured, can balance and rebuild", MediaRepairSoundFacts(canBalance: true, canRebuild: true, measured: true))]

    static func cards() -> [(String, MediaReportCard?)] {
        let timing = MediaCheck(kind: .timestamps, verdict: .warning, sentence: "The timing jumps in 3 places.")
        let cut = MediaCheck(kind: .truncation, verdict: .problem, sentence: "The file is cut short.")
        let apart = MediaCheck(kind: .layout, verdict: .problem, sentence: "Sound and picture are stored apart.")
        var silentTrack = G.verified(nil)
        silentTrack.soundMeasuredSilent = true
        // Both on one FULL card: with a catalog stream type that says "has sound", dated 1975, the
        // measured silence alone makes the live answer silent film — and the row still earned Add sound.
        var rowAndSilent = G.verified(G.noSound1990)
        rowAndSilent.soundMeasuredSilent = true
        return [("no card", nil), ("sound fine", G.verified(nil)), ("silent film row", G.verified(G.film1975)),
                ("pair row", G.verified(.videoHalfOfPair(soundFile: "test_reel.wav"))),
                ("no-sound row", G.verified(G.noSound1990)), ("no-sound row, quick", G.verified(G.noSound1990, tier: .quick)),
                ("no-sound row + warning", G.verified(G.noSound1990, extra: [timing])),
                ("no-sound row + problem", G.verified(G.noSound1990, extra: [cut])),
                ("no-sound row + layout problem", G.verified(G.noSound1990, extra: [apart])),
                ("no-sound row + measured silent", rowAndSilent),
                ("measured silent track", silentTrack)]
    }

    /// Caller 3 — the row menu: one fix fewer in a film cell, else identical.
    static func checkMenu(_ c: Cell, _ factLabel: String, _ sound: MediaRepairSoundFacts) {
        let before = RepairBefore552.menuState(card: c.card, fileSizeBytes: c.record.sizeBytes, sound: sound,
                                               reachable: true, selectionCount: 1)
        let now = Self.menu(c.record, sound: sound)
        let said = "menu: \(c.label) / \(factLabel): \(before) -> \(now)"
        guard c.isRedatedFilm else {
            #expect(now == before, Comment(rawValue: said))
            return
        }
        guard case .ready(let n) = before, n >= 1 else {
            Issue.record("fixture: the menu used to count Add sound — \(said)")
            return
        }
        // Nothing left = disabled — and never with "Verify found nothing": it found the missing sound.
        #expect(n > 1 ? now == .ready(count: n - 1) : now == .disabled(help: MediaRepairPlan.silentFilmNothingToRepairHelp),
                Comment(rawValue: said))
    }

    /// Caller 2a — the plan's earned offers: only Add sound goes, in a film cell.
    static func checkPlan(_ c: Cell, _ factLabel: String, _ sound: MediaRepairSoundFacts) {
        guard let card = c.card else { return }
        for (sourceLabel, source) in sources {
            let before = RepairBefore552.offers(for: card, sound: sound, originalProtected: false, soundSource: source)
            let now = MediaRepairPlan.offers(for: card, sound: sound, soundExpected: c.looksNow,
                                             originalProtected: false, soundSource: source)
            let said = "offers: \(c.label) / \(factLabel) / \(sourceLabel)"
            if c.isRedatedFilm {
                #expect(before.contains { $0.fix == .addSound && $0.answers == .sound }, "fixture: \(said)")
                #expect(now == before.filter { $0.fix != .addSound }, "only Add sound goes, nothing takes its place — \(said)")
            } else {
                #expect(now == before, Comment(rawValue: said))
            }
        }
    }

    /// Caller 2b — allOffers as the sheet builds it (earned + More repairs).
    /// Returns true when only the WORDS of a More-repairs line changed.
    static func checkSheet(_ c: Cell) throws -> Bool {
        let stream = c.record.streamType
        var wordsOnly = false
        for (sourceLabel, source) in sources {
            let before = RepairBefore552.allOffers(for: c.card, sound: MediaRepairSoundFacts(),
                                                   hasPicture: stream == .videoAndAudio || stream == .videoOnly,
                                                   hasSound: stream == .videoAndAudio || stream == .audioOnly, soundSource: source)
            let now = Self.sheetOffers(c.record, source: source)
            let said = "\(c.label) / \(sourceLabel)"
            #expect(Set(now.map(\.fix)) == Set(MediaRepairFix.allCases) && now.count == before.count, "sheet: \(said)")
            for o in now {
                let old = try #require(before.first { $0.fix == o.fix })
                // "Looking" is on screen only while the sheet's lookup will run.
                if o.unavailableReason == MediaRepairSoundSource.notLookedForReason {
                    #expect(c.looksNow && source == nil, "says Looking, nothing looks: \(said)")
                }
                if c.isRedatedFilm, o.fix == .addSound {
                    #expect(old.answers == .sound && o.answers == nil, "sheet: no longer a fix this card earned: \(said)")
                    #expect(!MediaRepairSelection(offers: now).chosen.contains(.addSound), "sheet: not ticked: \(said)")
                    let hasSound = stream == .videoAndAudio || stream == .audioOnly
                    #expect(o.isAvailable == (source != nil && !hasSound),
                            "a measured match can still be ticked by hand (never onto a file with sound): \(said)")
                } else if o.unavailableReason != old.unavailableReason {
                    // Same offer, new words: the old line said Looking and nothing looked, before or now.
                    #expect(Shape(o) == Shape(old) && o.fix == .addSound
                                && old.unavailableReason == MediaRepairSoundSource.notLookedForReason
                                && o.unavailableReason == MediaRepairSoundSource.notExpectedReason
                                && !c.lookedBefore && !c.looksNow, "sheet words: \(said): \(o.unavailableReason ?? "nil")")
                    wordsOnly = true
                } else {
                    #expect(Shape(o) == Shape(old), "sheet: \(o.fix.rawValue) in \(said)")
                }
            }
        }
        return wordsOnly
    }

    static func cell(_ stream: StreamType, _ year: String, partner: VideoRecord?, _ cardLabel: String,
                     _ card: MediaReportCard?) -> Cell {
        let r = G.pictureOnly(year: year, streamType: stream)
        r.pairedWith = partner
        r.mediaReportCard = card
        var isFilm = false
        if case .silentFilmEra = r.measuredSoundPresence { isFilm = card.map(CheckMediaRules.hasNoSoundRow) ?? false }
        return Cell(record: r, card: card,
                    label: "\(stream.rawValue) / \(year.isEmpty ? "undated" : year) / \(partner == nil ? "alone" : "paired") / \(cardLabel)",
                    isRedatedFilm: isFilm, lookedBefore: RepairBefore552.needsSound(r, card: card),
                    looksNow: MediaRepairPlan.soundExpected(for: r))
    }

    @Test("RED #552: old vs new over stream type x date x pair x card shape x caller — Repair changes ONLY for a re-dated silent film, only towards offering less, and there the sheet, the plan and the menu agree")
    func repairChangesOnlyForARedatedSilentFilm() throws {
        let partner = VideoRecord()
        partner.filename = "test_reel.wav"
        partner.streamTypeRaw = StreamType.audioOnly.rawValue
        var seen = Set<String>(), filmCells = Set<String>(), wordsOnly = Set<String>(), cells = 0
        for stream in [StreamType.videoOnly, .videoAndAudio, .audioOnly, .ffprobeFailed, .noStreams] {
            for year in ["1975", "1990", ""] {
                for pair in [nil, partner] {
                    for (cardLabel, card) in Self.cards() {
                        let c = Self.cell(stream, year, partner: pair, cardLabel, card)
                        cells += 1
                        seen.insert(String(describing: c.record.measuredSoundPresence).prefix { $0 != "(" }.description)
                        if c.isRedatedFilm { filmCells.insert(c.label) }
                        // Caller 1 — the sheet's lookup gate.
                        #expect(c.looksNow == (c.isRedatedFilm ? false : c.lookedBefore), "gate: \(c.label)")
                        #expect(!c.isRedatedFilm || c.lookedBefore, "fixture: Repair used to look here: \(c.label)")
                        for (factLabel, sound) in Self.facts {
                            Self.checkMenu(c, factLabel, sound)
                            Self.checkPlan(c, factLabel, sound)
                        }
                        if try Self.checkSheet(c) { wordsOnly.insert(c.label) }
                    }
                }
            }
        }
        #expect(cells == 330)
        #expect(seen == ["notApplicable", "videoHalfOfPair", "silentFilmEra", "noSound", "silentTrack"],
                "the table reaches every live answer: \(seen.sorted())")
        // 1975 x alone x a card carrying the row: picture only x the six such cards, plus picture-and-sound
        // x the one card that ALSO measured the track silent (the only way a file with sound is silent film).
        let film = "/ 1975 / alone / no-sound row"
        #expect(filmCells.count == 7 && filmCells.allSatisfy { $0.contains(film) }
                    && filmCells.filter { $0.hasPrefix(StreamType.videoOnly.rawValue) }.count == 6
                    && filmCells.contains("\(StreamType.videoAndAudio.rawValue) \(film) + measured silent"),
                "\(filmCells.sorted())")
        // Only the More-repairs line changed: picture-only files Repair never looked for used to say
        // "Looking". Picture only x (dated 1975, or paired at any date) x the five cards WITHOUT the row
        // = (2 + 1 + 1) x 5.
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
        // Get Info's Recommended-action box (MediaInfoSheet.repairBanner) passes its live answer because the
        // plan requires one — but it passes no sound file, so what the box DRAWS does not depend on it:
        // Add sound is never runnable there, and nothing is recommended for this card either way.
        for expected in [SoundPresencePolicy.lacksExpectedSound(card: card, live: live), true] {
            let offers = MediaRepairPlan.offers(for: card, sound: MediaRepairSoundFacts(), soundExpected: expected,
                                                originalProtected: false)
            #expect(MediaRepairAdvice.advice(for: card, offers: offers, balance: nil, sourceName: r.filename) == .none,
                    "soundExpected \(expected)")
        }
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

    // MARK: Review of 9440d3d1f (2026-12-04)

    // The plan stood down on the no-sound row, and the menu's disabled help
    // then read "The last Verify found nothing to repair — the file plays
    // properly" over a card whose last Verify DID write the no-sound warning.
    @Test("REVIEW RED: Repair…'s disabled help never says Verify found nothing over a card that carries the no-sound row")
    func disabledRepairHelpNeverSaysVerifyFoundNothingOverANoSoundRow() throws {
        let r = G.pictureOnly(year: "1975")
        let card = G.verified(G.noSound1990)
        r.mediaReportCard = card
        try #require(CheckMediaRules.hasNoSoundRow(card) && card.isCurrent(forSizeBytes: r.sizeBytes))
        let state = Self.menu(r)
        try #require(!state.isEnabled, "fixture: the plan stood down, nothing else to fix: \(state)")
        #expect(!state.help.contains("found nothing to repair"), Comment(rawValue: state.help))
        #expect(state.help == MediaRepairPlan.silentFilmNothingToRepairHelp)
        #expect(state.help.contains("noted the missing sound") && !state.help.contains("1980"),
                "true to the card, and no year that is not read from the policy")
        // A card that really is clean keeps the old line; so does a silent-film card Verified today (no such row).
        for clean in [G.verified(nil), G.verified(G.film1975)] {
            r.mediaReportCard = clean
            #expect(Self.menu(r).help.contains("found nothing to repair"), "\(Self.menu(r))")
        }
        // With a Link / Confirm action the door stays open, as for any card with nothing to fix.
        r.mediaReportCard = card
        #expect(MediaRepairPlan.menuState(card: card, fileSizeBytes: r.sizeBytes, sound: MediaRepairSoundFacts(),
                                          soundExpected: false, reachable: true, selectionCount: 1, lifecycle: true) == .ready(count: 0))
    }

    // The sheet's lookup ran once: a record re-dated while Repair was open
    // (the operations window can host the sheet) kept the other date's plan.
    @Test("REVIEW RED: a record re-dated while the Repair sheet is open gets today's plan — the lookup task is keyed on soundExpected, and the same plan keeps the person's ticks")
    func aRedateWhileTheSheetIsOpenRebuildsThePlan() throws {
        let r = G.pictureOnly(year: "1975")
        r.mediaReportCard = G.verified(G.noSound1990, extra: [MediaCheck(kind: .layout, verdict: .problem, sentence: "Sound and picture are stored apart.")])
        let request = MediaRepairSheetRequest(record: r, audioDiagnosis: nil, onVerify: {})
        var open = MediaRepairSelection(offers: MediaRepairSheet.offers(for: request, soundSource: nil))   // init
        try #require(open.offers.first { $0.fix == .addSound }?.unavailableReason == MediaRepairSoundSource.notExpectedReason)
        open.set(.remux, on: false)                                                                        // the person's own tick
        // Nothing changed: the same value back, ticks kept.
        #expect(MediaRepairSheet.replanned(open, for: request, soundSource: nil) == open)
        // Re-dated to 1990 with the sheet open: the task's id flips, the lookup runs, the plan is today's.
        r.userDate = "1990"
        try #require(MediaRepairPlan.soundExpected(for: r))
        let p = F.pair(delta: 0.03)
        let now = MediaRepairSheet.replanned(open, for: request, soundSource: .measured(p))
        #expect(now.chosen == [.addSound, .remux], "today's recommendation: \(now.chosen)")
        // …and back to 1975: Add sound is no longer earned, the found file stays available by hand.
        r.userDate = "1975"
        let back = MediaRepairSheet.replanned(now, for: request, soundSource: .measured(p))
        #expect(back.chosen == [.remux] && back.offers.first { $0.fix == .addSound }?.answers == nil, "\(back.chosen)")
        // SENSOR: the task is keyed on the value, and its lookup always replans.
        let sheet = try SourceTree.appCode(named: "MediaRepairSheet.swift")
        #expect(sheet.contains(".task(id: MediaRepairPlan.soundExpected(for: record)) {"))
        #expect(sheet.contains("selection = Self.replanned(selection, for: request, soundSource: soundSource)"))
        #expect(!sheet.contains(".task {"), "an un-keyed task is back")
    }

    // MARK: SENSOR

    @Test("SENSOR: Repair's three readers call the one function; none of them reads the card's no-sound row itself")
    func theThreeReadersTakeTheOneValue() throws {
        let sheet = try SourceTree.appCode(named: "MediaRepairSheet.swift")
        #expect(sheet.contains("if soundSource == nil, MediaRepairPlan.soundExpected(for: record) {"))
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
