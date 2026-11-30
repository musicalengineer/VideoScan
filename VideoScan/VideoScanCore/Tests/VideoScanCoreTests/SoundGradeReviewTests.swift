// SoundGradeReviewTests.swift — the stage-1 review's tests for Sound Grade
// (review of d6a1268aa..5801a7efb, 2026-11-29). The first nine (R1–R9) were
// the reviewer's RED tests: each failed on the code as reviewed and names
// the file:line it pinned then; the fixes turned them green. The rest were
// added with the fixes. Uses SoundGradeSignals.swift.

import Foundation
import Testing
@testable import VideoScanCore

private enum Review {
    /// Pink (1/f) noise at an RMS level — Paul Kellet's economy filter over the suite's seeded white.
    static func pink(seconds: Double, seed: UInt64, dBFS: Double) -> [Float] {
        var b0: Float = 0, b1: Float = 0, b2: Float = 0
        let out = SoundSynth.white(seconds: seconds, seed: seed, amplitude: 1).map { x -> Float in
            b0 = 0.99765 * b0 + x * 0.0990460
            b1 = 0.96300 * b1 + x * 0.2965164
            b2 = 0.57000 * b2 + x * 1.0526913
            return b0 + b1 + b2 + x * 0.1848
        }
        return SoundSynth.atLevel(out, dBFS: dBFS)
    }

    /// A policy that judges a clip of any length: the 12 s rate fixtures test the MEASUREMENT at each rate,
    /// not policy v2's "30 s of sound before a background is judged".
    static var anyLength: SoundGradePolicy {
        var policy = SoundGradePolicy()
        policy.minJudgeSeconds = 0
        return policy
    }

    static func graded(_ x: [Float], rate: Int = SoundSynth.rate, channels: Int = 1, policy: SoundGradePolicy = .default)
        -> (spectrum: SoundSpectrumResult, report: SoundQualityReport) {
        var m = SoundMeasurements(durationSeconds: Double(x.count / channels) / Double(rate), channelCount: channels,
                                  sampleRate: rate, relation: channels == 1 ? .notEnough : .independent)
        let r = SoundFixtures.analyse(x, channels: channels, rate: rate)
        m.adopt(r)
        return (r, SoundQualityGrader.grade(m, policy: policy))
    }
}

struct SoundGradeReviewTests {

    // R1 — SoundQualityGrader.swift:121-123 (noiseFloor) with SoundSpectrumTrackers.swift:603-608 (noiseFact):
    // "loudest tenth − quietest tenth" is small for ANY steady sound, and a broadband one is "flat",
    // so rain / surf / applause / a waterfall was graded C as "Steady hiss" (the noise-floor finding's v1 words).
    @Test("steady broadband programme (rain, surf, applause) is not a noise-floor fault",
          arguments: [-25.0, -35.0])
    func steadyBroadbandProgrammeIsNotHiss(dBFS: Double) {
        let rain = Review.pink(seconds: 30, seed: 1, dBFS: dBFS)
        let report = Review.graded(rain).report
        #expect(!report.findings.contains { $0.kind == .noiseFloor }, "\(report.findings.map(\.sentence))")
        #expect(report.grade != .c, "\(report.sentence)")
    }

    // R2 — SoundSpectrum.swift:52-53 / SoundSpectrumTrackers.swift:48-49,73: the frame is 4 096 SAMPLES at
    // every rate (85 ms at 48 kHz, 512 ms at 8 kHz), so "the quietest tenth of frames" is a different thing
    // at each rate: the same sound gets a different signal-to-noise estimate and a different letter.
    @Test("the same sound at 48 kHz and at 8 kHz gets the same noise estimate and the same findings")
    func sameSoundSameAnswerAtAnotherRate() throws {
        let hissy = SoundSynth.mixed(SoundFixtures.speech, SoundSynth.hiss(seconds: SoundFixtures.seconds, seed: 31, dBFS: -52))
        let band = SoundSynth.lowPassed(hissy, cutoffHz: 3_500)             // identical content in both
        let at8k = stride(from: 0, to: band.count, by: 6).map { band[$0] }  // 48 kHz → 8 kHz
        let wide = Review.graded(band), narrow = Review.graded(at8k, rate: 8_000)
        let a = try #require(wide.spectrum.noise), b = try #require(narrow.spectrum.noise)
        #expect(abs(a.snrDB - b.snrDB) <= 3, "48 kHz \(a.snrDB) dB, 8 kHz \(b.snrDB) dB")
        #expect(wide.report.findings.map(\.kind) == narrow.report.findings.map(\.kind),
                "48 kHz \(wide.report.findings.map(\.sentence)); 8 kHz \(narrow.report.findings.map(\.sentence))")
    }

    // R3 — SoundSpectrum.swift:216-217 with SoundQualityGrader.swift:52: under two hops (4 096 samples:
    // 85 ms at 48 kHz, 0.51 s at 8 kHz) no frame closes, soundingSeconds is 0, and a LOUD clip is
    // reported "not graded: silent throughout". The honest reason is tooShort.
    @Test("a loud clip shorter than one frame is 'too short', never 'silent throughout'",
          arguments: [(8_000, 0.5), (48_000, 0.08)])
    func shortLoudClipIsNotSilent(rate: Int, seconds: Double) {
        let tone = (0..<Int(seconds * Double(rate))).map { Float(0.5 * sin(2 * .pi * 440 * Double($0) / Double(rate))) }
        let (spectrum, report) = Review.graded(tone, rate: rate)
        #expect(spectrum.channels[0].rmsDBFS > -12, "it is loud: \(spectrum.channels[0].rmsDBFS) dBFS")
        #expect(report.notGraded == .tooShort, "said: \(report.sentence)")
    }

    // R4 — SoundGradeReport.swift:256-258: `!=` makes a row written by a NEWER analyzer stale in this
    // build, so an older build re-measures and overwrites it, and the newer build then re-measures again.
    // Design §6: stale is "a report from an OLDER analyzerVersion"; "newest analyzer wins".
    @Test("a row a newer analyzer wrote is not stale in this build (an older build must not re-measure over it)")
    func newerAnalyzerRowIsNotStale() {
        let row = SoundGradeReport(analyzerVersion: SoundGradeReport.currentAnalyzerVersion + 1,
                                   policyIdentity: SoundGradePolicy.default.identity,
                                   quality: SoundQualityReport(grade: .a), analyzedAt: Date(timeIntervalSince1970: 0))
        #expect(!row.isStale())
    }

    // R5 — SoundQualityGrader.swift:40-45: with `spectrum == nil` hum, hiss, garbage and bandwidth were
    // never looked for, yet the report says "A: nothing found" (hard rule 1: a shown fact from evidence).
    // SoundQualityGraderTests.withoutSpectrum currently pins the A.
    @Test("no spectrum measured is not 'A: nothing found'")
    func unmeasuredIsNotA() {
        let m = SoundMeasurements(durationSeconds: 60, soundingSeconds: 50, channelCount: 1, sampleRate: 48_000,
                                  channels: [SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3)])
        #expect(m.spectrum == nil)
        #expect(SoundQualityGrader.grade(m).grade != .a, "said: \(SoundQualityGrader.grade(m).sentence)")
    }

    // R6 — SoundQualityGrader.swift:189: "one side dead" is judged by the WHOLE-FILE RMS against the
    // programme floor, so a sparse file (an hour with a minute of talk: −42 dBFS − 10·log10(60) ≈ −60)
    // whose sides are half a dB apart reads "The right channel is silent" — grade C.
    @Test("a quiet stereo file whose sides are 0.5 dB apart has no dead channel")
    func nearFloorPairIsNotDead() {
        var m = SoundMeasurements(durationSeconds: 3_600, soundingSeconds: 60, channelCount: 2, sampleRate: 48_000,
                                  channels: [SoundChannelLevel(rmsDBFS: -59.8, peakDBFS: -20),
                                             SoundChannelLevel(rmsDBFS: -60.3, peakDBFS: -20)],
                                  relation: .independent, correlation: 0.9)
        m.spectrum = SoundSpectrumResult(analyzedSeconds: 3_600, soundingSeconds: 60)
        let report = SoundQualityGrader.grade(m)
        #expect(!report.findings.contains { $0.kind == .balance }, "\(report.findings.map(\.sentence))")
    }

    // R7 — SoundGradeReport.swift:130 (Severity), SoundMeasurements.swift:58 (SoundChannelRelation):
    // closed String enums inside the stored JSON. One value a newer analyzer adds fails the WHOLE row in
    // this build, though the file header promises "an older build reading a newer row".
    @Test("a row holding a severity or a channel relation this build does not know still decodes")
    func newerClosedEnumsStillDecode() {
        let finding = Data(#"{"kind":"hum","severity":"info","sentence":"A faint hum","evidence":[]}"#.utf8)
        #expect(throws: Never.self) { _ = try JSONDecoder().decode(SoundFinding.self, from: finding) }

        var object = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(SoundMeasurements()))) as? [String: Any] ?? [:]
        object["relation"] = "midSide"
        let measurements = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        #expect(throws: Never.self) { _ = try JSONDecoder().decode(SoundMeasurements.self, from: measurements) }
    }

    // R8 — SoundQualityGrader.swift:212: `max(by:)` over |dcOffset| with a NaN in channel 1 stops on the
    // NaN (every comparison is false), so a real 20 % offset on channel 2 makes no finding.
    @Test("a NaN DC offset on one channel does not hide a real offset on another")
    func nanOffsetDoesNotHideARealOne() {
        let m = SoundMeasurements(durationSeconds: 60, soundingSeconds: 50, channelCount: 2, sampleRate: 48_000,
                                  channels: [SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3, dcOffset: .nan),
                                             SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3, dcOffset: 0.2)],
                                  relation: .independent, spectrum: SoundSpectrumResult(soundingSeconds: 50))
        #expect(SoundQualityGrader.grade(m).findings.contains { $0.kind == .dcOffset })
    }

    // R9 — SoundSpectrum.swift:76 with :96-98: more than 32 channels is "clamped", but the interleaved
    // feed then strides by 32 over 34-channel data, so every channel reads a mix of all of them.
    @Test("34 channels declared: channel 1's level is channel 1's, not a smear of the others")
    func channelsBeyondTheCapAreSkippedNotSmeared() {
        let frames = 48_000, count = 34
        var x = [Float](repeating: 0, count: frames * count)
        for i in 0..<frames { x[i * count] = Float(0.5 * sin(2 * .pi * 440 * Double(i) / 48_000)) }   // channel 1 only
        let spectrum = SoundSpectrum(channels: count, sampleRate: 48_000)
        spectrum.feed(interleaved: x)
        let r = spectrum.finish()
        #expect(abs(r.channels[0].rmsDBFS + 9.03) < 0.1, "channel 1 reads \(r.channels[0].rmsDBFS) dBFS")
        #expect(r.channels[1].rmsDBFS == SoundDB.floor, "channel 2 is silent; it reads \(r.channels[1].rmsDBFS) dBFS")
    }

    // MARK: Added with the fixes

    /// The rates family media comes in (8 kHz telephone-grade to 96 kHz).
    static let rates = [8_000, 16_000, 22_050, 32_000, 44_100, 48_000, 96_000]

    /// 12 s of speech (plus whatever is mixed in) holding nothing above 3.5 kHz, so every rate can carry it.
    static func bandLimited(adding extra: [Float]) -> [Float] {
        let n = 12 * SoundSynth.rate
        return SoundSynth.lowPassed(SoundSynth.mixed(Array(SoundFixtures.speech.prefix(n)), Array(extra.prefix(n))),
                                    cutoffHz: 3_500)
    }

    // R2 — the same sound, properly resampled, at every rate: hiss 44 dB under the speech peaks (no noise
    // finding), about 16 dB under (minor) and a few dB under (policy v2: steady sound — a fact, no finding).
    // Judged at any length (see `Review.anyLength`): the fixture is 12 s.
    @Test("the same sound at 8, 16, 22.05, 32, 44.1, 48 and 96 kHz: the same findings, the noise estimate within 3 dB",
          arguments: [-52.0, -24.0, -10.0])
    func sameSoundAtEveryRate(hissDBFS: Double) throws {
        let band = Self.bandLimited(adding: SoundSynth.hiss(seconds: 12, seed: 31, dBFS: hissDBFS))
        let reference = Review.graded(band, policy: Review.anyLength)
        let expected = try #require(reference.spectrum.noise)
        #expect(reference.report.findings.map(\.kind) == (hissDBFS == -24 ? [.noiseFloor, .narrowBandwidth] : [.narrowBandwidth]),
                "estimate \(expected.snrDB) dB: \(reference.report.findings.map(\.sentence))")
        #expect(reference.report.facts.contains { $0.kind == SoundFact.steadySound } == (hissDBFS == -10))
        for rate in Self.rates {
            let at = Review.graded(SoundSynth.resampled(band, to: rate), rate: rate, policy: Review.anyLength)
            let noise = try #require(at.spectrum.noise)
            #expect(abs(noise.snrDB - expected.snrDB) <= 3, "\(rate) Hz: \(noise.snrDB) dB, 48 kHz \(expected.snrDB) dB")
            #expect(at.report.findings.map(\.kind) == reference.report.findings.map(\.kind),
                    "\(rate) Hz: \(at.report.findings.map(\.sentence))")
            #expect(at.report.findings.map(\.severity) == reference.report.findings.map(\.severity))
            #expect(at.report.facts.map(\.kind) == reference.report.facts.map(\.kind), "\(rate) Hz: \(at.report.facts)")
            #expect(abs(at.spectrum.soundingSeconds - reference.spectrum.soundingSeconds) <= 0.5,
                    "\(rate) Hz: sounding \(at.spectrum.soundingSeconds) s, 48 kHz \(reference.spectrum.soundingSeconds) s")
            print(String(format: "SoundGrade rates: hiss %.0f dBFS at %d Hz (frame %d): estimate %.1f dB, quiet flatness %.2f, %@",
                         hissDBFS, rate, SoundSpectrum.frameSize(sampleRate: rate), noise.snrDB, noise.quietFlatness,
                         at.report.sentence))
        }
    }

    @Test("hum 20 dB under speech reads the same at every rate: the same family, level and finding")
    func humAtEveryRate() throws {
        let level = SoundSynth.rmsDB(SoundFixtures.speech)
        let band = Self.bandLimited(adding: SoundSynth.hum(seconds: 12, mainsHz: 60, dBFS: level - 20))
        let reference = Review.graded(band)
        let expected = try #require(reference.spectrum.hum)
        #expect(reference.report.findings.map(\.kind) == [.hum, .narrowBandwidth])
        for rate in Self.rates {
            let at = Review.graded(SoundSynth.resampled(band, to: rate), rate: rate)
            let hum = try #require(at.spectrum.hum, "\(rate) Hz")
            #expect(hum.mainsHz == 60 && abs(hum.underProgrammeDB - expected.underProgrammeDB) <= 2,
                    "\(rate) Hz: \(hum.underProgrammeDB) dB under, 48 kHz \(expected.underProgrammeDB)")
            #expect(at.report.findings.map(\.kind) == [.hum, .narrowBandwidth], "\(rate) Hz: \(at.report.findings.map(\.sentence))")
            #expect(at.report.findings.map(\.severity) == reference.report.findings.map(\.severity))
        }
    }

    // R1 — steady broadband programme at every level a recording sits at: no noise floor, no garbage, A.
    static func steady(_ colour: String, dBFS: Double) -> [Float] {
        switch colour {
        case "pink": return Review.pink(seconds: 30, seed: 1, dBFS: dBFS)                       // rain, surf
        case "white": return SoundSynth.hiss(seconds: 30, seed: 2, dBFS: dBFS)                  // a waterfall
        default:                                                                              // applause: white to 8 kHz
            return SoundSynth.atLevel(SoundSynth.lowPassed(SoundSynth.hiss(seconds: 30, seed: 3, dBFS: -20), cutoffHz: 8_000),
                                      dBFS: dBFS)
        }
    }

    @Test("steady pink, white and band-limited noise at −35, −25 and −15 dBFS is A: no noise floor, no garbage",
          arguments: ["pink", "white", "white to 8 kHz"], [-35.0, -25.0, -15.0])
    func steadyNoiseIsProgramme(colour: String, dBFS: Double) throws {
        let (spectrum, report) = Review.graded(Self.steady(colour, dBFS: dBFS))
        #expect(report.grade == .a && report.findings.isEmpty, "\(report.findings.map(\.sentence))")
        #expect(spectrum.garbage == SoundGarbage(), "\(spectrum.garbage)")
        // The measurement is still there to see: tenths a few dB apart, noise-like top to bottom.
        let noise = try #require(spectrum.noise)
        #expect(noise.snrDB < 5 && noise.quietFlatness >= 0.7)
        #expect((noise.loudFlatness ?? 0) >= SoundGradePolicy.default.noiseMaxLoudFlatness, "loud flatness \(String(describing: noise.loudFlatness))")
    }

    @Test("three seconds of full-scale random samples is still C — inside speech, inside music, inside steady rain",
          arguments: ["speech", "music", "rain"])
    func fullScaleGarbageIsStillC(programme: String) throws {
        let bed = programme == "speech" ? SoundFixtures.speech
            : programme == "music" ? SoundFixtures.music : Review.pink(seconds: 24, seed: 1, dBFS: -25)
        let report = Review.graded(SoundSynth.replacing(bed, at: 8, with: SoundSynth.white(seconds: 3, seed: 41, amplitude: 1))).report
        #expect(report.grade == .c)
        let finding = try #require(report.findings.first { $0.kind == .garbage }, "\(report.findings.map(\.sentence))")
        #expect(finding.severity == .major && finding.sentence.contains("at 0:08"), "\(finding.sentence)")
        #expect(!report.findings.contains { $0.kind == .noiseFloor }, "\(report.findings.map(\.sentence))")
    }

    @Test("a whole file of full-scale random samples (wrongly decoded PCM) is C: garbage from start to end")
    func wholeFileOfGarbageIsC() throws {
        let report = Review.graded(SoundSynth.white(seconds: 12, seed: 52, amplitude: 1)).report
        let finding = try #require(report.findings.first { $0.kind == .garbage }, "\(report.sentence)")
        #expect(report.grade == .c && finding.sentence.hasPrefix("Loud harsh noise for 1"), "\(finding.sentence)")
    }

    // R1's other half. Policy v2 (2026-11-30): the fixture is 36 s (a background is judged from 30 s of sound);
    // noise is minor only; and hiss within 10 dB of the speech peaks leaves no quiet parts — the report says
    // "steady sound", a fact, where v1 said major. The loud frames still read as programme (not noise-like)
    // in every case: the loud-flatness gate is not what silences the last two.
    @Test("hiss under speech: 15 dB under the peaks is a noise-floor finding; 5 and 0 dB under are 'steady sound' (a fact)",
          arguments: [(15.0, true), (5.0, false), (0.0, false)])
    func hissUnderSpeechIsStillAFloor(under: Double, found: Bool) throws {
        let loud = try #require(SoundFixtures.analyse(SoundFixtures.longSpeech).noise).loudLevelDBFS
        let mix = SoundSynth.mixed(SoundFixtures.longSpeech,
                                   SoundSynth.hiss(seconds: SoundFixtures.longSeconds, seed: 31, dBFS: loud - under))
        let (spectrum, report) = Review.graded(mix)
        #expect(report.findings.first { $0.kind == .noiseFloor }?.severity == (found ? .minor : nil),
                "\(report.findings.map(\.sentence))")
        #expect(report.facts.contains { $0.kind == SoundFact.steadySound } == !found, "\(report.facts)")
        #expect((spectrum.noise?.loudFlatness ?? 1) < 0.4, "loud flatness \(String(describing: spectrum.noise?.loudFlatness))")
    }

    // The review's test-quality item: speech whose pauses are ROOM TONE (pink), not digital zero. What it
    // reads is pinned as measured, not as wished. Policy v2 (2026-11-30, from the first corpus survey): the
    // minor line moved from 30 dB to 20 dB, so the −45 dBFS tone this test pinned as B (29 dB spread) is now
    // A; a tone at −33 dBFS (about 17 dB under the speech peaks) is B. Pink noise reads 0.76 flat in the
    // voice band; flatness cannot tell room tone from hiss (band-limited white hiss reads 0.57–0.94). The
    // fixture is 36 s: a background is judged from 30 s of sound.
    @Test("CALIBRATION PIN (policy v2): speech over pink room tone — a 29 dB spread reads A, about 17 dB reads B (minor)",
          arguments: [(-45.0, SoundGrade.a), (-33.0, SoundGrade.b)])
    func speechOverRoomTone(toneDBFS: Double, grade: SoundGrade) throws {
        let tone = Review.pink(seconds: SoundFixtures.longSeconds, seed: 5, dBFS: toneDBFS)
        let (spectrum, report) = Review.graded(SoundSynth.mixed(SoundFixtures.longSpeech, tone))
        let noise = try #require(spectrum.noise)
        print(String(format: "SoundGrade room tone at %.0f dBFS: estimate %.1f dB (quiet %.1f, loud %.1f dBFS), quiet flatness %.2f, loud flatness %.2f — %@",
                     toneDBFS, noise.snrDB, noise.quietLevelDBFS, noise.loudLevelDBFS, noise.quietFlatness,
                     noise.loudFlatness ?? -1, report.sentence))
        #expect(report.grade == grade, "\(report.sentence)")
        #expect(abs(noise.snrDB - (-16.7 - toneDBFS)) <= 1.5, "estimate \(noise.snrDB)")
        #expect(abs(noise.quietFlatness - 0.76) <= 0.05 && (noise.loudFlatness ?? 1) < 0.2)
        #expect(report.findings.map(\.kind) == (grade == .b ? [.noiseFloor] : []))
        #expect(report.findings.allSatisfy { $0.severity == .minor })
    }
}
