// SoundQualityGrader.swift (VideoScanCore)
// ONE SENTENCE: measurements + policy → the Sound Quality letter, as a pure
// function: the worst finding decides (none A, any minor B, any major C).
//
// Design: docs/design/sound_grade.md §4 — the table below is that table,
// one rule per row, in its order. A rule looks at the numbers and returns
// one finding or nothing; it never sees another rule's result. Adding a
// check later is one more rule in `rules` (and its tracker and tests).
//
// POLICY v2 (2026-11-30, from the first corpus survey; preliminary — see
// SoundGradePolicy.swift): what v1 marked down on ordinary home-video sound
// is now OBSERVED, SAID AND NOT MARKED DOWN — a shown fact beside the
// letter: a quiet file, a steady sound with no quiet parts, a stray short
// break. A fact is made by the same test its rule uses, so a thing is
// either a finding or a fact, never both.
//
// How each boundary is read (pinned by SoundQualityGraderTests):
//   "> x"  strictly over   — clipping, crackle, DC offset, true peak (+1 dBTP),
//                            garbage's share, a break rate (minor and major),
//                            balance's major, the quiet stretches' share of
//                            the file
//   "< x"  strictly under  — the noise estimate against its minor line (20 dB)
//                            and against the steady line (under 10 dB: steady
//                            sound, no finding); loudness (−36 LUFS the fact,
//                            −50 LUFS the finding); a quiet tenth under the
//                            programme floor (not judged)
//   "within x dB", "≥ x", "nothing above x" — inclusive: hum, a hum line,
//                            a 2 s run or break (major), a 0.5 s break
//                            (minor), "two or more" breaks (minor), "five or
//                            more" (major by rate), timing jumps of 1 s in
//                            all (major), balance's minor,
//                            bandwidth, a 10 s quiet stretch, 30 s of sound
//                            (noise floor and very quiet are judged), 10 s
//                            analysed (hum is judged)
// A rate is "per minute of the file" with the file counted as at least one
// minute, so two dropouts in a ten-second clip are "more than one a minute",
// not "twelve a minute" — and, since policy v3, minor: the rate tier of
// major needs five breaks. One short dropout anywhere is a fact.
//
// POLICY v3 (2026-11-30, the regrade checked by hand): timing jumps also
// carry their TOTAL (", 86 ms in all"; a second or more in all is major),
// and are NOT JUDGED where the container's timestamps are inexact by design
// (`SoundMeasurements.timingJudged` false: ASF / WMV, RealMedia) — one fact
// says so in place of a count that would be the format's, not the file's.
// A number that is NaN compares false every way: it makes no finding (and
// no fact drawn from a comparison).
//
// Not a probability and not a gate (design §1): a ranking aid whose every
// letter lists the measured facts behind it.

import Foundation

public enum SoundQualityGrader {

    /// One row of the rules table.
    typealias Rule = @Sendable (SoundMeasurements, SoundGradePolicy) -> SoundFinding?

    /// Design §4, top to bottom. Findings of one severity are listed in this order.
    static let rules: [Rule] = [
        clipping, hum, noiseFloor, garbage, crackle,
        { breaks($0, $1, SoundBreakWords.dropouts) },
        { breaks($0, $1, SoundBreakWords.repeatedBlocks) },
        { breaks($0, $1, SoundBreakWords.timingJumps) },
        soundStops, oneSideStops,
        balance, invertedChannel, dcOffset, veryQuiet, overFullScale, narrowBandwidth,
    ]

    public static func grade(_ m: SoundMeasurements, policy: SoundGradePolicy = .default) -> SoundQualityReport {
        // "Not graded" is about track 1 too: a silent first track beside a second one must say so.
        if let reason = notGraded(m, policy) {
            return SoundQualityReport(grade: nil, notGraded: reason, facts: m.hasSound ? trackFacts(m) : [])
        }
        let found = rules.compactMap { $0(m, policy) }
        let findings = found.filter { $0.severity == .major } + found.filter { $0.severity == .minor }
        let grade: SoundGrade = findings.first.map { $0.severity == .major ? .c : .b } ?? .a
        return SoundQualityReport(grade: grade, findings: findings,
                                  facts: channelFacts(m, policy) + quietFacts(m, policy) + breakFacts(m, policy)
                                      + loudnessFacts(m, policy) + steadyFacts(m, policy) + trackFacts(m))
    }

    /// The strongest reason first. `!(x > 0)` is also true for NaN.
    static func notGraded(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundNotGraded? {
        if !m.hasSound { return .noSound }
        if m.decodeStoppedEarly { return .decodeStoppedEarly }
        // No spectrum: hum, hiss, garbage and bandwidth were never looked for (and the sounding time
        // is theirs to measure), so neither a letter nor "silent" would be evidence (hard rule 1).
        if m.spectrum == nil { return .notMeasured }
        if !(m.soundingSeconds > 0) { return isSilent(m, p) ? .silent : .tooShort }
        if m.soundingSeconds < p.minSoundingSeconds { return .tooShort }
        return nil
    }

    /// "Silent throughout" is said from the levels, not from the sounding
    /// time alone: a clip shorter than one analysis frame has no sounding
    /// time however loud it is. Silent = no channel's RMS reaches the
    /// programme floor (no levels at all: nothing was heard).
    static func isSilent(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> Bool {
        !m.channels.contains { $0.rmsDBFS >= p.programmeFloorDBFS }
    }

    /// Only the first sound track is decoded: with more than one, the
    /// letter is track 1's and the report says so (hard rule 1).
    static func trackFacts(_ m: SoundMeasurements) -> [SoundFact] {
        m.soundTrackCount > 1 ? [SoundFact.firstTrack(of: m.soundTrackCount)] : []
    }

    /// Shown, never graded: most VHS and DV family tape is mono.
    static func channelFacts(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> [SoundFact] {
        if m.channelCount == 1 { return [SoundFact(kind: SoundFact.mono, sentence: "One channel (mono)")] }
        if m.relation == .identical {
            return [SoundFact(kind: SoundFact.dualMono, sentence: "Both channels carry the same sound (dual mono)")]
        }
        if m.channelCount == 2, m.relation == .independent, let correlation = m.correlation, correlation >= p.monoCorrelation {
            return [SoundFact(kind: SoundFact.monoInStereo,
                              sentence: "Both channels carry nearly the same sound (mono in stereo)")]
        }
        return []
    }

    // MARK: Shared pieces

    /// A value that is worse the higher it goes: over `major` → major, over
    /// `minor` → minor, else nothing (NaN: nothing).
    static func severity(_ value: Double, over minor: Double, _ major: Double) -> SoundFinding.Severity? {
        if value > major { return .major }
        if value > minor { return .minor }
        return nil
    }

    /// The file's length in minutes for a rate, at least one.
    static func minutes(_ m: SoundMeasurements) -> Double { max(1, m.durationSeconds / 60) }

    private static func whereHeard(_ seconds: [Double]) -> [Double]? { seconds.isEmpty ? nil : seconds }

    // MARK: The rules (design §4, one row each)

    /// Clipped runs in > 0.1 % of sounding seconds; > 1 % major.
    static func clipping(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let severity = severity(m.clippedSeconds, over: p.clipMinorFraction * m.soundingSeconds,
                                      p.clipMajorFraction * m.soundingSeconds) else { return nil }
        let share = m.clippedSeconds / m.soundingSeconds
        return SoundFinding(
            kind: .clipping, severity: severity,
            sentence: "Clipped sound for \(SoundWords.length(m.clippedSeconds)) in all (\(SoundWords.percent(share)) of the sound)",
            evidence: [SoundEvidence("Clipped", SoundWords.length(m.clippedSeconds)),
                       SoundEvidence("Share of the sound", SoundWords.percent(share)),
                       SoundEvidence("Clipped runs", "\(m.clipping.count)")],
            whereSeconds: whereHeard(m.clipping.firstSeconds))
    }

    /// A hum line ≥ 20 dB over its neighbours, steady, within 30 dB of the
    /// programme; within 12 dB major. Not judged on under 10 s of analysed
    /// sound: too short to resolve a mains line.
    static func hum(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let spectrum = m.spectrum, spectrum.analyzedSeconds >= p.humMinSeconds, let hum = spectrum.hum,
              hum.lineDB >= p.humLineMinDB, hum.presentFraction >= p.humMinPresence,
              hum.underProgrammeDB <= p.humMinorWithinDB else { return nil }
        let span = hum.presentFraction >= 0.9 ? "through the whole file"
                                              : "in about \(SoundWords.whole(hum.presentFraction * 100)) % of the file"
        return SoundFinding(
            kind: .hum, severity: hum.underProgrammeDB <= p.humMajorWithinDB ? .major : .minor,
            sentence: "Mains hum at \(hum.mainsHz) Hz, \(SoundWords.whole(hum.underProgrammeDB)) dB under the programme, \(span)",
            evidence: [SoundEvidence("Mains", "\(hum.mainsHz) Hz"),
                       SoundEvidence("Line over neighbours", SoundWords.dB(hum.lineDB)),
                       SoundEvidence("Hum level", SoundWords.level(hum.levelDBFS, "dBFS")),
                       SoundEvidence("Under the programme", SoundWords.dB(hum.underProgrammeDB)),
                       SoundEvidence("Harmonics", "\(hum.harmonics) of 6"),
                       SoundEvidence("Present", SoundWords.percent(hum.presentFraction))]
                + SoundWords.channelEvidence(hum.channel, m))
    }

    /// The noise estimate, when there is something to judge a background by:
    /// 30 s of sound or more (the quiet tenth and the loud tenth of a short
    /// clip are a handful of frames each), and a quiet tenth that is itself
    /// sound — under the programme floor it is a gap, not a background.
    static func judgedNoise(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundNoiseFloor? {
        guard let noise = m.spectrum?.noise, m.soundingSeconds >= p.minJudgeSeconds,
              noise.quietLevelDBFS >= p.programmeFloorDBFS else { return nil }
        return noise
    }

    /// Signal-to-noise estimate < 20 dB, the quiet frames noise-like. MINOR
    /// ONLY (policy v2): no example of sound spoiled by hiss has been heard
    /// yet, so there is no major tier until one is.
    /// A noise floor needs a programme above it: when the loud frames are
    /// noise-like too, the sound IS noise (rain, surf, applause) and there
    /// is no finding. And it needs quiet parts: an estimate under 10 dB is
    /// steady sound (`steadyFacts`), not a floor. A row with no loud
    /// flatness recorded is judged without it.
    static func noiseFloor(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let noise = judgedNoise(m, p), noise.snrDB >= p.noiseSteadyRangeDB, noise.snrDB < p.noiseMinorSNRDB,
              noise.quietFlatness >= p.noiseMinFlatness,
              !((noise.loudFlatness ?? 0) >= p.noiseMaxLoudFlatness) else { return nil }
        return SoundFinding(
            kind: .noiseFloor, severity: .minor,
            sentence: "Background noise: the quiet parts are only \(SoundWords.whole(noise.snrDB)) dB under the loud parts",
            evidence: [SoundEvidence("Signal-to-noise estimate", SoundWords.dB(noise.snrDB)),
                       SoundEvidence("Quietest tenth", SoundWords.level(noise.quietLevelDBFS, "dBFS")),
                       SoundEvidence("Loudest tenth", SoundWords.level(noise.loudLevelDBFS, "dBFS")),
                       SoundEvidence("Flatness of the quiet parts", String(format: "%.2f", noise.quietFlatness))]
                + (noise.loudFlatness.map { [SoundEvidence("Flatness of the loud parts", String(format: "%.2f", $0))] } ?? [])
                + SoundWords.channelEvidence(noise.channel, m))
    }

    /// Steady sound — the loud tenth under 10 dB over the quiet tenth: a
    /// tone, ambience, a music bed. Whatever its spectrum, it has no quiet
    /// parts to judge a background by, and the report says so instead of
    /// staying silent about a check it could not make.
    static func steadyFacts(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> [SoundFact] {
        guard let noise = judgedNoise(m, p), noise.snrDB < p.noiseSteadyRangeDB else { return [] }
        return [SoundFact(kind: SoundFact.steadySound,
                          sentence: "Steady sound throughout: no quiet parts to judge the background noise by")]
    }

    /// ≥ 2 s loud and flat or top-heavy, or > 5 % of sounding time: major. No minor.
    static func garbage(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let g = m.spectrum?.garbage,
              g.longestSeconds >= p.garbageMajorSeconds || g.totalSeconds > p.garbageMajorFraction * m.soundingSeconds
        else { return nil }
        let side = m.channelCount == 2 ? " on the \(SoundWords.channel(g.channel, of: 2)) channel" : ""
        let more = g.runs > 1 ? " (\(SoundWords.seconds(g.totalSeconds)) in all, \(g.runs) stretches)" : ""
        return SoundFinding(
            kind: .garbage, severity: .major,
            sentence: "Loud harsh noise for \(SoundWords.seconds(g.longestSeconds)) at \(SoundWords.clock(g.longestStartSeconds))\(side)\(more)",
            evidence: [SoundEvidence("Longest stretch", SoundWords.seconds(g.longestSeconds)),
                       SoundEvidence("In all", SoundWords.seconds(g.totalSeconds)),
                       SoundEvidence("Share of the sound", SoundWords.percent(g.totalSeconds / m.soundingSeconds)),
                       SoundEvidence("Stretches", "\(g.runs)")]
                + SoundWords.channelEvidence(g.channel, m),
            whereSeconds: whereHeard(g.firstStartSeconds))
    }

    /// > 5 clicks a minute; > 60 major.
    static func crackle(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        let count = Double(m.clicks.count), minutes = minutes(m)
        guard let severity = severity(count, over: p.crackleMinorPerMinute * minutes, p.crackleMajorPerMinute * minutes)
        else { return nil }
        return SoundFinding(
            kind: .crackle, severity: severity,
            sentence: "Crackle: \(SoundWords.whole(count / minutes)) clicks a minute (\(m.clicks.count) in all)",
            evidence: [SoundEvidence("Clicks", "\(m.clicks.count)"),
                       SoundEvidence("A minute", String(format: "%.1f", count / minutes))],
            whereSeconds: whereHeard(m.clicks.firstSeconds))
    }

    /// One kind of break as counted in one file: how many and how long,
    /// and — for the kind that keeps one — every break's length added up.
    struct BreakTally {
        let events: SoundEvents
        /// nil: this kind keeps no total, or the row was stored before it did.
        let total: Double?

        /// The total when there is one to say: a positive, finite length.
        var saidTotal: Double? {
            guard let total, total > 0, total.isFinite else { return nil }
            return total
        }
    }

    /// The kind's tally in this file; nil when the kind is NOT JUDGED here
    /// (timing jumps where the container's timestamps are inexact by design).
    static func tally(_ words: SoundBreakWords, _ m: SoundMeasurements) -> BreakTally? {
        if let judged = words.judged, !m[keyPath: judged] { return nil }
        return BreakTally(events: m[keyPath: words.path], total: words.total.flatMap { m[keyPath: $0] })
    }

    /// How bad one kind of break is, on its own count. Major: five or more
    /// AND more than one a minute; or one of 2 s or longer; or (timing
    /// jumps) a second or more in all. Minor: two or more AND more than 0.2
    /// a minute, or one of 0.5 s or longer. nil: fewer and shorter than that
    /// (one 33 ms dropout, the 5 ms jump of a camera pause point) — a shown
    /// fact (`breakFacts`).
    static func breakSeverity(_ tally: BreakTally, _ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding.Severity? {
        let events = tally.events, count = Double(events.count), minutes = minutes(m)
        let often = count >= p.breakMajorMinCount && count > p.breakMajorPerMinute * minutes
        let addsUp = tally.total.map { $0 >= p.timingJumpTotalMajorSeconds } ?? false
        if often || events.longestSeconds >= p.breakMajorSeconds || addsUp { return .major }
        let several = events.count >= 2 && count > p.breakMinorPerMinute * minutes
        return several || events.longestSeconds >= p.breakMinorSeconds ? .minor : nil
    }

    /// "3 dropouts to silence, the longest 40 ms" — the finding's words and
    /// the fact's; a kept total follows: ", 86 ms in all".
    static func breakSentence(_ tally: BreakTally, _ words: SoundBreakWords) -> String {
        let events = tally.events
        let longest = events.longestSeconds > 0 ? ", the longest \(SoundWords.length(events.longestSeconds))" : ""
        let inAll = tally.saidTotal.map { ", \(SoundWords.length($0)) in all" } ?? ""
        return "\(events.count) \(events.count == 1 ? words.one : words.many)\(longest)\(inAll)"
    }

    /// Dropouts, repeated blocks, timing jumps — each on its own count (see `breakSeverity`).
    static func breaks(_ m: SoundMeasurements, _ p: SoundGradePolicy, _ words: SoundBreakWords) -> SoundFinding? {
        guard let tally = tally(words, m), tally.events.count >= 1, let severity = breakSeverity(tally, m, p)
        else { return nil }
        return SoundFinding(
            kind: words.kind, severity: severity, sentence: breakSentence(tally, words),
            evidence: [SoundEvidence("Count", "\(tally.events.count)"),
                       SoundEvidence("Longest", SoundWords.length(tally.events.longestSeconds))]
                + (tally.saidTotal.map { [SoundEvidence("In all", SoundWords.length($0))] } ?? []),
            whereSeconds: whereHeard(tally.events.firstSeconds))
    }

    /// The breaks that are heard but are no finding: the same sentence plus
    /// where ("1 dropout to silence, the longest 33 ms, at 12:03") — a fact
    /// has no `where` of its own, so the place is in the words. A kind that
    /// was not judged says that instead, jumps counted or not: a check that
    /// was not made is named, never passed over.
    static func breakFacts(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> [SoundFact] {
        [SoundBreakWords.dropouts, .repeatedBlocks, .timingJumps].compactMap { words in
            guard let tally = tally(words, m) else { return words.notJudged }
            guard tally.events.count >= 1, breakSeverity(tally, m, p) == nil else { return nil }
            return SoundFact(kind: words.fact,
                             sentence: breakSentence(tally, words) + SoundWords.at(tally.events.firstSeconds))
        }
    }

    // MARK: Sound that stops (three tiers — Rick 2026-11-29)
    //
    // Brief silence is tolerated: "maybe 15–20 or even 30 seconds in a video
    // that is 1 hour long" is observed and recorded, the person informed,
    // and the file not marked down. So a quiet stretch (the continuity
    // pass's: 10 s or more) is judged by how much of the file all such
    // stretches take together:
    //   total ≤ 2 % of the file    a shown FACT — the grade is unaffected
    //   total > 2 % and ≤ 50 %     minor
    //   total > 50 %               major
    // The same three tiers for every channel quiet together and for one side
    // quiet while the other carries on; the sentence is the same in each
    // tier. A share that is not a number (a file of no length) is a fact.

    /// What was heard, in words, before it is judged.
    struct QuietObservation {
        let sentence: String
        let evidence: [SoundEvidence]
        let whereSeconds: [Double]?
        /// The stretches' total as a share of the file's length.
        let share: Double
    }

    /// Every channel quiet together for 10 s or more. A file quiet from end
    /// to end never gets here — it is "not graded: silent throughout".
    static func soundStopsObservation(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> QuietObservation? {
        let quiet = m.quietStretches
        guard quiet.count >= 1, quiet.longestSeconds >= p.quietStretchMinSeconds else { return nil }
        return QuietObservation(
            sentence: "The sound stops for \(SoundWords.wholeSeconds(quiet.longestSeconds)) at "
                + SoundWords.clock(quiet.longestStartSeconds) + SoundWords.stretches(quiet),
            evidence: SoundWords.quietEvidence(quiet, m),
            whereSeconds: whereHeard(quiet.firstStartSeconds),
            share: quiet.totalSeconds / m.durationSeconds)
    }

    /// One channel quiet for 10 s or more while another carries on — the
    /// channel with the most such time. (A channel that never sounds at all
    /// has no stretch here: that is balance's "silent" finding.)
    static func oneSideStopsObservation(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> QuietObservation? {
        let heard = m.oneSidedQuiet.indices.filter {
            m.oneSidedQuiet[$0].count >= 1 && m.oneSidedQuiet[$0].longestSeconds >= p.quietStretchMinSeconds
        }
        guard let worst = heard.max(by: { m.oneSidedQuiet[$0].totalSeconds < m.oneSidedQuiet[$1].totalSeconds })
        else { return nil }
        let quiet = m.oneSidedQuiet[worst], sides = m.oneSidedQuiet.count
        let who = sides == 2 ? "The \(SoundWords.channel(worst, of: 2)) channel" : "Channel \(worst + 1)"
        let other = sides == 2 ? "the \(SoundWords.channel(1 - worst, of: 2)) carries on" : "others carry on"
        return QuietObservation(
            sentence: "\(who) goes quiet for \(SoundWords.wholeSeconds(quiet.longestSeconds)) at "
                + "\(SoundWords.clock(quiet.longestStartSeconds)) while \(other)" + SoundWords.stretches(quiet),
            evidence: SoundWords.quietEvidence(quiet, m) + [SoundEvidence("Channel", SoundWords.channel(worst, of: sides))],
            whereSeconds: whereHeard(quiet.firstStartSeconds),
            share: quiet.totalSeconds / m.durationSeconds)
    }

    /// The sound stops: over 2 % of the file minor, over 50 % major.
    static func soundStops(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let heard = soundStopsObservation(m, p),
              let severity = severity(heard.share, over: p.soundStopsMinorFraction, p.soundStopsMajorFraction)
        else { return nil }
        return SoundFinding(kind: .soundStops, severity: severity, sentence: heard.sentence, evidence: heard.evidence,
                            whereSeconds: heard.whereSeconds)
    }

    /// One side stops: over 2 % of the file minor, over 50 % major.
    static func oneSideStops(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let heard = oneSideStopsObservation(m, p),
              let severity = severity(heard.share, over: p.oneSideStopsMinorFraction, p.oneSideStopsMajorFraction)
        else { return nil }
        return SoundFinding(kind: .oneSideStops, severity: severity, sentence: heard.sentence, evidence: heard.evidence,
                            whereSeconds: heard.whereSeconds)
    }

    /// The tolerated tier: quiet stretches that are heard but are no finding
    /// (2 % of the file or less in all) — shown, recorded, never graded.
    static func quietFacts(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> [SoundFact] {
        var facts: [SoundFact] = []
        if let heard = soundStopsObservation(m, p), soundStops(m, p) == nil {
            facts.append(SoundFact(kind: SoundFact.quietStretches, sentence: heard.sentence))
        }
        if let heard = oneSideStopsObservation(m, p), oneSideStops(m, p) == nil {
            facts.append(SoundFact(kind: SoundFact.oneSideQuietStretches, sentence: heard.sentence))
        }
        return facts
    }

    /// A stereo pair's sides 6–12 dB apart is minor; further apart, major.
    /// One side dead is minor: the fix is one verb and loses nothing.
    /// Dual mono has no balance; more than two channels are not a pair.
    /// "Dead" is a side under the programme floor AND at least the major
    /// distance from the other: the levels are whole-file RMS, so a sparse
    /// file (an hour holding a minute of talk) sits near the floor on BOTH
    /// sides, and half a dB between them is not a dead channel.
    static func balance(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard m.channelCount == 2, m.channels.count >= 2, m.relation != .identical else { return nil }
        let levels = [m.channels[0].rmsDBFS, m.channels[1].rmsDBFS]
        let quiet = levels[0] <= levels[1] ? 0 : 1, loud = 1 - quiet
        guard levels[loud] >= p.programmeFloorDBFS else { return nil }
        let evidence = [SoundEvidence("Left", SoundWords.level(levels[0], "dBFS")),
                        SoundEvidence("Right", SoundWords.level(levels[1], "dBFS"))]
        let apart = levels[loud] - levels[quiet]
        if levels[quiet] < p.programmeFloorDBFS, apart >= p.balanceMajorDB {
            // Minor, not major (Rick 2026-11-29): all the sound is there and
            // Balance Audio repairs it; C is for sound that is spoiled.
            let side = SoundWords.channel(loud, of: 2)
            return SoundFinding(
                kind: .balance, severity: .minor,
                sentence: "\(side.prefix(1).uppercased() + side.dropFirst()) channel only: the "
                    + "\(SoundWords.channel(quiet, of: 2)) channel is silent. Balance Audio can fix this",
                evidence: evidence)
        }
        guard apart >= p.balanceMinorDB else { return nil }
        return SoundFinding(
            kind: .balance, severity: apart > p.balanceMajorDB ? .major : .minor,
            sentence: "The \(SoundWords.channel(quiet, of: 2)) channel is \(SoundWords.whole(apart)) dB quieter than the \(SoundWords.channel(loud, of: 2))",
            evidence: evidence + [SoundEvidence("Apart", SoundWords.dB(apart))])
    }

    /// One channel upside down: mono playback cancels. Major.
    static func invertedChannel(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard m.relation == .inverted else { return nil }
        return SoundFinding(
            kind: .invertedChannel, severity: .major,
            sentence: "One channel is inverted: the sound cancels when played in mono",
            evidence: [SoundEvidence("Correlation", m.correlation.map { String(format: "%.2f", $0) } ?? "not measured")])
    }

    /// > 1 % of full scale on any channel; > 5 % major. A channel whose
    /// offset is not a number is left out of the search for the worst: NaN
    /// compares false every way, so `max` would stop on it and hide a real
    /// offset on another channel.
    static func dcOffset(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        let measured = m.channels.indices.filter { m.channels[$0].dcOffset.isFinite }
        guard let worst = measured.max(by: { abs(m.channels[$0].dcOffset) < abs(m.channels[$1].dcOffset) }),
              let severity = severity(abs(m.channels[worst].dcOffset), over: p.dcMinorFraction, p.dcMajorFraction)
        else { return nil }
        let offset = abs(m.channels[worst].dcOffset)
        let side = m.channels.count > 1 ? " on the \(SoundWords.channel(worst, of: m.channels.count)) channel" : ""
        return SoundFinding(kind: .dcOffset, severity: severity,
                            sentence: "DC offset of \(SoundWords.percent(offset)) of full scale\(side)",
                            evidence: [SoundEvidence("Offset", SoundWords.percent(offset))]
                                + SoundWords.channelEvidence(worst, m))
    }

    /// Integrated loudness < −50 LUFS on a file with 30 s of sound or more.
    /// Minor; never major. Loudness alone is not a fault (the corpus median
    /// is −33 LUFS): anything less is at most the `quiet` fact.
    static func veryQuiet(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let loudness = m.integratedLUFS, loudness < p.quietMinorLUFS, m.soundingSeconds >= p.minJudgeSeconds
        else { return nil }
        return SoundFinding(kind: .veryQuiet, severity: .minor,
                            sentence: "Very quiet: \(SoundWords.level(loudness, "LUFS"))",
                            evidence: [SoundEvidence("Integrated loudness", SoundWords.level(loudness, "LUFS"))])
    }

    /// Integrated loudness < −36 LUFS that is not the finding above: said
    /// ("Quiet: −44.1 LUFS"), never graded.
    static func loudnessFacts(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> [SoundFact] {
        guard let loudness = m.integratedLUFS, loudness < p.quietFactLUFS, veryQuiet(m, p) == nil else { return [] }
        return [SoundFact(kind: SoundFact.quiet, sentence: "Quiet: \(SoundWords.level(loudness, "LUFS"))")]
    }

    /// True peak > +1 dBTP (an over under 1 dB is ordinary decoder
    /// overshoot). Minor; never major.
    static func overFullScale(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let peak = m.truePeakDBTP, peak > p.truePeakMinorDBTP else { return nil }
        let text = String(format: "%+.1f dBTP", peak)
        return SoundFinding(kind: .overFullScale, severity: .minor, sentence: "Peaks over full scale: \(text)",
                            evidence: [SoundEvidence("True peak", text)])
    }

    /// Nothing above 5 kHz. Minor; never major.
    static func narrowBandwidth(_ m: SoundMeasurements, _ p: SoundGradePolicy) -> SoundFinding? {
        guard let band = m.spectrum?.bandwidth, band.ceilingHz <= p.narrowBandwidthHz else { return nil }
        return SoundFinding(kind: .narrowBandwidth, severity: .minor,
                            sentence: "No sound above \(SoundWords.kHz(band.ceilingHz))",
                            evidence: [SoundEvidence("Ceiling", SoundWords.kHz(band.ceilingHz)),
                                       SoundEvidence("Roll-off", SoundWords.kHz(band.rolloff99Hz))])
    }
}

/// The three break kinds differ only in their field, their nouns and the
/// name of the fact they make when they are too few to be a finding — and
/// timing jumps alone keep a total and can be "not judged".
struct SoundBreakWords: Sendable {
    let kind: SoundFindingKind
    /// The `SoundFact.kind` of the tolerated tier.
    let fact: String
    let path: KeyPath<SoundMeasurements, SoundEvents> & Sendable
    let one: String
    let many: String
    /// Where the kind's total is kept; nil for a kind that keeps none.
    var total: (KeyPath<SoundMeasurements, Double?> & Sendable)?
    /// The flag that says whether this kind is judged in a file, and the
    /// fact said when it is not; nil for a kind that is always judged.
    var judged: (KeyPath<SoundMeasurements, Bool> & Sendable)?
    var notJudged: SoundFact?

    static let dropouts = SoundBreakWords(kind: .dropouts, fact: SoundFact.fewDropouts, path: \.dropouts,
                                          one: "dropout to silence", many: "dropouts to silence")
    static let repeatedBlocks = SoundBreakWords(kind: .repeatedBlocks, fact: SoundFact.fewRepeatedBlocks,
                                                path: \.repeatedBlocks,
                                                one: "replayed stretch of sound", many: "replayed stretches of sound")
    static let timingJumps = SoundBreakWords(
        kind: .timingJumps, fact: SoundFact.fewTimingJumps, path: \.timingJumps,
        one: "jump in the sound's timing", many: "jumps in the sound's timing",
        total: \SoundMeasurements.timingJumpTotalSeconds, judged: \SoundMeasurements.timingJudged,
        notJudged: SoundFact(kind: SoundFact.timingNotJudged,
                             sentence: "Timing not judged: this format's timestamps are not exact"))
}

/// The few formatting rules the sentences share.
enum SoundWords {
    /// "24" — a whole number of dB, clicks a minute, per cent. "?" for a
    /// number that is not one; a number too large for an Int is still
    /// written out in full (it never traps).
    static func whole(_ value: Double) -> String {
        guard value.isFinite else { return "?" }
        let rounded = value.rounded()
        guard abs(rounded) < 1e15 else { return String(format: "%.0f", rounded) }
        return String(SoundNumber.int(rounded, in: -1_000_000_000_000_000...1_000_000_000_000_000, else: 0))
    }

    /// "0:42", "1:02:03" — AVSyncWords' clock, which converts with a bare
    /// Int(): a time that is not a number reads "?", and one past any
    /// file's length is held at a billion seconds before it gets there.
    static func clock(_ seconds: Double) -> String {
        seconds.isFinite ? AVSyncWords.clock(min(max(seconds, 0), 1e9)) : "?"
    }

    /// "31.0 dB"
    static func dB(_ value: Double) -> String { String(format: "%.1f dB", value) }

    /// "-44.0 dBFS", "-41.3 LUFS"
    static func level(_ value: Double, _ unit: String) -> String { String(format: "%.1f \(unit)", value) }

    /// "7.5 s"
    static func seconds(_ value: Double) -> String { String(format: "%.1f s", value) }

    /// "15 s" — a quiet stretch is measured in 100 ms blocks; tenths would
    /// claim more than that.
    static func wholeSeconds(_ value: Double) -> String { "\(whole(value)) s" }

    /// " (3 stretches, 42 s in all)" when there is more than one; else "".
    static func stretches(_ quiet: SoundQuietStretches) -> String {
        quiet.count > 1 ? " (\(quiet.count) stretches, \(wholeSeconds(quiet.totalSeconds)) in all)" : ""
    }

    /// The numbers behind a quiet-stretch finding.
    static func quietEvidence(_ quiet: SoundQuietStretches, _ m: SoundMeasurements) -> [SoundEvidence] {
        [SoundEvidence("Stretches", "\(quiet.count)"),
         SoundEvidence("Longest", wholeSeconds(quiet.longestSeconds)),
         SoundEvidence("In all", wholeSeconds(quiet.totalSeconds)),
         SoundEvidence("Share of the file", percent(quiet.totalSeconds / m.durationSeconds))]
    }

    /// ", at 12:03" / ", at 1:01, 5:00" — where the first few were heard
    /// (the trackers keep the first five); "" when no time was kept.
    static func at(_ seconds: [Double]) -> String {
        seconds.isEmpty ? "" : ", at " + seconds.map(clock).joined(separator: ", ")
    }

    /// "40 ms" under a second, "2.5 s" from there.
    static func length(_ value: Double) -> String {
        value < 1 ? String(format: "%.0f ms", value * 1_000) : seconds(value)
    }

    /// "1.5 %"; two decimals under 1 % ("0.02 %").
    static func percent(_ fraction: Double) -> String {
        let percent = fraction * 100
        return String(format: abs(percent) < 1 ? "%.2f %%" : "%.1f %%", percent)
    }

    /// "3.9 kHz"
    static func kHz(_ hz: Double) -> String { String(format: "%.1f kHz", hz / 1_000) }

    /// "left" / "right" for a pair, "3" beyond.
    static func channel(_ index: Int, of count: Int) -> String {
        count == 2 ? (index == 0 ? "left" : "right") : "\(index + 1)"
    }

    /// Names the channel a fact was read on — nothing to name for mono.
    static func channelEvidence(_ index: Int, _ m: SoundMeasurements) -> [SoundEvidence] {
        m.channelCount > 1 ? [SoundEvidence("Channel", channel(index, of: m.channelCount))] : []
    }
}
