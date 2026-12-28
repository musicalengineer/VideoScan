// SoundSpectrumTests.swift — the spectrum trackers on synthetic PCM
// (SoundGradeSignals.swift): what they must find (hum of either mains
// family at several levels, hiss, three seconds of garbage, a 4 kHz
// ceiling) and what they must NOT (a bass note beside a mains frequency,
// cymbals, sibilants, a dense mix with no pauses), plus the streaming
// contract: any chunking gives the same answer, and poisoned input (silence,
// DC, NaN, a few samples) gives finite numbers.
// Design: docs/design/issues.md §SG-2 (the trackers), §10 stage 1.

import Foundation
import Testing
@testable import VideoScanCore

/// The hum rule's measurement half (the grader adds "how close to the
/// programme"): a line that stands and is steady.
private func standsAsHum(_ hum: SoundHum?, _ policy: SoundGradePolicy = .default) -> Bool {
    guard let hum else { return false }
    return hum.lineDB >= policy.humLineMinDB && hum.presentFraction >= policy.humMinPresence
}

struct SoundSpectrumTests {

    // MARK: Clean programme

    @Test("clean speech-like sound: no hum, a healthy noise estimate, no garbage, full bandwidth")
    func cleanSpeech() throws {
        let r = SoundFixtures.analyse(SoundFixtures.speech)
        #expect(!standsAsHum(r.hum), "hum: \(String(describing: r.hum))")
        let noise = try #require(r.noise)
        // Healthy: at least 5 dB clear of the minor line — and its quiet frames are not noise-like.
        #expect(noise.snrDB >= SoundGradePolicy.default.noiseMinorSNRDB + 5, "snr \(noise.snrDB)")
        #expect(noise.quietFlatness < SoundGradePolicy.default.noiseMinFlatness, "flatness \(noise.quietFlatness)")
        #expect(r.garbage.totalSeconds == 0 && r.garbage.runs == 0)
        let band = try #require(r.bandwidth)
        #expect(band.ceilingHz > 6_000, "ceiling \(band.ceilingHz)")
        #expect(abs(r.analyzedSeconds - SoundFixtures.seconds) < 0.1)
        #expect(r.soundingSeconds > 0.5 * SoundFixtures.seconds && r.soundingSeconds < SoundFixtures.seconds,
                "sounding \(r.soundingSeconds): the pauses are not sounding time")
        #expect(r.channels.count == 1)
        #expect(abs(r.channels[0].rmsDBFS - SoundSynth.rmsDB(SoundFixtures.speech)) < 0.05)
        #expect(abs(r.channels[0].peakDBFS - SoundDB.fromAmplitude(Double(SoundSynth.peak(SoundFixtures.speech)))) < 0.01)
    }

    @Test("music-like sound with no pauses: no hum, no garbage, and its quiet frames are tonal, not hiss")
    func cleanMusic() throws {
        let r = SoundFixtures.analyse(SoundFixtures.music)
        #expect(!standsAsHum(r.hum), "hum: \(String(describing: r.hum))")
        #expect(r.garbage.totalSeconds == 0)
        let noise = try #require(r.noise)
        #expect(noise.quietFlatness < SoundGradePolicy.default.noiseMinFlatness,
                "flatness \(noise.quietFlatness): a held chord is not a noise floor")
        #expect(abs(r.soundingSeconds - r.analyzedSeconds) < 0.2, "it never pauses")
    }

    // MARK: Hum

    @Test("mains hum alone: found, the right family, the hum IS the programme", arguments: [50, 60])
    func humAlone(mains: Int) throws {
        let hum = SoundSynth.hum(seconds: 20, mainsHz: Double(mains), dBFS: -30)
        let found = try #require(SoundFixtures.analyse(hum).hum)
        #expect(found.mainsHz == mains)
        #expect(found.lineDB >= 40, "line \(found.lineDB)")
        #expect(found.harmonics >= 5, "harmonics \(found.harmonics)")
        #expect(abs(found.levelDBFS + 30) < 1.5, "level \(found.levelDBFS)")
        #expect(abs(found.underProgrammeDB) < 1.5, "under \(found.underProgrammeDB)")
        #expect(found.presentFraction >= 0.95)
        #expect(found.channel == 0)
    }

    @Test("mains hum under speech: found with the right family and its level against the programme",
          arguments: [50, 60], [10.0, 20.0, 28.0])
    func humUnderSpeech(mains: Int, under: Double) throws {
        let speechLevel = SoundSynth.rmsDB(SoundFixtures.speech)
        let hum = SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: Double(mains), dBFS: speechLevel - under)
        let mix = SoundSynth.mixed(SoundFixtures.speech, hum)
        let truth = SoundSynth.rmsDB(mix) - SoundSynth.rmsDB(hum)
        let r = SoundFixtures.analyse(mix)
        let found = try #require(r.hum)
        #expect(standsAsHum(found), "line \(found.lineDB) dB, present \(found.presentFraction)")
        #expect(found.mainsHz == mains)
        // Under speech some harmonics are masked by the voice, so the hum's
        // level reads a little low (further under) — never more than 4 dB off.
        #expect(abs(found.underProgrammeDB - truth) <= 4, "under \(found.underProgrammeDB), truth \(truth)")
    }

    @Test("a single steady mains-frequency tone with no harmonics is still hum", arguments: [50.0, 60.0])
    func pureSineHum(hz: Double) throws {
        let mix = SoundSynth.mixed(SoundFixtures.speech, SoundSynth.sine(seconds: SoundFixtures.seconds, hz: hz, dBFS: -40))
        let found = try #require(SoundFixtures.analyse(mix).hum)
        #expect(standsAsHum(found) && found.mainsHz == Int(hz) && found.harmonics == 1)
    }

    @Test("mains off its nominal frequency by a tape's speed error (±0.7 %) is still found",
          arguments: [59.6, 60.4, 49.7, 50.3])
    func humOffSpeed(hz: Double) throws {
        let mix = SoundSynth.mixed(SoundFixtures.speech, SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: hz, dBFS: -38))
        let found = try #require(SoundFixtures.analyse(mix).hum)
        #expect(standsAsHum(found) && found.mainsHz == Int(hz.rounded()))
    }

    @Test("a bass note beside a mains frequency is NOT hum (55 Hz and 62 Hz in music)", arguments: [55.0, 62.0])
    func bassNoteIsNotHum(bassHz: Double) {
        let r = SoundFixtures.analyse(SoundSynth.music(seconds: SoundFixtures.seconds, seed: 21, bassHz: bassHz))
        #expect(!standsAsHum(r.hum), "\(bassHz) Hz bass read as hum: \(String(describing: r.hum))")
    }

    @Test("a sustained bass drone beside a mains frequency is NOT hum (steady, but the wrong frequency)",
          arguments: [55.0, 62.0])
    func droneIsNotHum(hz: Double) {
        let drone = SoundSynth.mixed(SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: hz, dBFS: -24),
                                     SoundFixtures.speech)
        let r = SoundFixtures.analyse(drone)
        #expect(!standsAsHum(r.hum), "\(hz) Hz drone read as hum: \(String(describing: r.hum))")
    }

    @Test("hum on one channel of a stereo pair is found on that channel")
    func humOnOneChannel() throws {
        let hum = SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: 60, dBFS: -40)
        let stereo = SoundSynth.interleaved(SoundFixtures.speech, SoundSynth.mixed(SoundFixtures.speech, hum))
        let found = try #require(SoundFixtures.analyse(stereo, channels: 2).hum)
        #expect(standsAsHum(found) && found.channel == 1 && found.mainsHz == 60)
    }

    @Test("an inverted stereo pair is still measured (the channels are read one by one, never summed)")
    func invertedPair() throws {
        let left = SoundSynth.mixed(SoundFixtures.speech, SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: 50, dBFS: -40))
        let stereo = SoundSynth.interleaved(left, SoundSynth.scaled(left, by: -1))
        let r = SoundFixtures.analyse(stereo, channels: 2)
        #expect(standsAsHum(r.hum) && r.hum?.mainsHz == 50)
        #expect(r.soundingSeconds > 10)
    }

    // MARK: Known limits (pinned, so a later fix or a regression shows here)

    @Test("KNOWN LIMIT: a bass note pulsed at exactly 60 Hz through a whole piece reads as mains hum")
    func mainsPitchedBassReadsAsHum() {
        // Nothing in the measure tells a steady 60 Hz bass with harmonics from
        // mains: same frequency, same harmonic series, present in every 2 s
        // frame. Equal-tempered notes at A = 440 miss both mains bands by more
        // than 1 Hz (B♭1 58.3, B1 61.7, G1 49.0), so real music rarely lands here.
        let r = SoundFixtures.analyse(SoundSynth.music(seconds: SoundFixtures.seconds, seed: 21, bassHz: 60))
        #expect(standsAsHum(r.hum), "if this now reads as not-hum the limit is gone: update the report and this test")
    }

    @Test("KNOWN LIMIT: hum 20 dB under bass-heavy music is not found (the bass around it masks the line)")
    func humUnderBassIsMissed() {
        let mix = SoundSynth.mixed(SoundFixtures.music, SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: 60, dBFS: -34))
        #expect(!standsAsHum(SoundFixtures.analyse(mix).hum))
    }

    @Test("KNOWN LIMIT: steady hiss under music that never pauses is not measured (no quiet frame shows the floor)")
    func hissUnderContinuousMusicIsMissed() throws {
        let mix = SoundSynth.mixed(SoundFixtures.music, SoundSynth.hiss(seconds: SoundFixtures.seconds, seed: 9, dBFS: -39))
        let noise = try #require(SoundFixtures.analyse(mix).noise)
        #expect(noise.quietFlatness < SoundGradePolicy.default.noiseMinFlatness,
                "the quietest frames are still music, so the estimate is not called noise")
    }

    // MARK: Noise floor

    @Test("white hiss under speech: the signal-to-noise estimate is within 3 dB, and the floor reads as flat",
          arguments: [10.0, 20.0, 35.0])
    func hissUnderSpeech(snr: Double) throws {
        let loud = try #require(SoundFixtures.analyse(SoundFixtures.speech).noise).loudLevelDBFS
        let hiss = SoundSynth.hiss(seconds: SoundFixtures.seconds, seed: 31, dBFS: loud - snr)
        let noise = try #require(SoundFixtures.analyse(SoundSynth.mixed(SoundFixtures.speech, hiss)).noise)
        #expect(abs(noise.snrDB - snr) <= 3, "estimate \(noise.snrDB), truth \(snr)")
        #expect(abs(noise.quietLevelDBFS - (loud - snr)) <= 1.5, "floor \(noise.quietLevelDBFS)")
        #expect(noise.quietFlatness >= 0.8, "flatness \(noise.quietFlatness)")
    }

    // MARK: Garbage

    @Test("three seconds of full-scale random samples inside speech: about 3 s of garbage, at its place")
    func garbageInsideSpeech() {
        let garbage = SoundSynth.white(seconds: 3, seed: 41, amplitude: 1)
        let r = SoundFixtures.analyse(SoundSynth.replacing(SoundFixtures.speech, at: 8, with: garbage))
        #expect(abs(r.garbage.totalSeconds - 3) <= 0.15, "total \(r.garbage.totalSeconds)")
        #expect(abs(r.garbage.longestSeconds - 3) <= 0.15)
        #expect(abs(r.garbage.longestStartSeconds - 8) <= 0.1, "start \(r.garbage.longestStartSeconds)")
        #expect(r.garbage.runs == 1 && r.garbage.firstStartSeconds.count == 1)
        #expect(abs((r.garbage.firstStartSeconds.first ?? 0) - 8) <= 0.1)
    }

    // Review R1 changed this fixture: it was peak 0.9 (−8.7 dBFS) inside music at −14 dBFS, which the first
    // loud line (−20 dBFS) called garbage. Garbage now has to stand out of the file — near full scale, or
    // 10 dB over the file's median — so the same stretch (peak 1.0, −7.8 dBFS) sits in quieter music (−24).
    @Test("three seconds of top-heavy noise (not flat, nearly all above 8 kHz) is garbage too")
    func topHeavyGarbage() {
        let garbage = SoundSynth.topHeavyNoise(seconds: 3, seed: 42, amplitude: 1)
        #expect(abs(SoundSynth.rmsDB(garbage) + 7.8) < 0.1, "level \(SoundSynth.rmsDB(garbage))")
        let quietMusic = SoundSynth.atLevel(SoundFixtures.music, dBFS: -24)
        let r = SoundFixtures.analyse(SoundSynth.replacing(quietMusic, at: 12, with: garbage))
        #expect(abs(r.garbage.totalSeconds - 3) <= 0.15, "total \(r.garbage.totalSeconds)")
        #expect(abs(r.garbage.longestStartSeconds - 12) <= 0.1)
    }

    @Test("KNOWN LIMIT: the same top-heavy stretch only 6 dB over LOUD music, and short of full scale, is not called garbage")
    func harshStretchOverLoudMusicIsMissed() {
        // −7.8 dBFS over music whose median frame is about −14: neither 10 dB over the file nor at −6 dBFS.
        // The price of not calling loud steady noise (rain at −15 dBFS) garbage; calibrate on real files.
        let garbage = SoundSynth.topHeavyNoise(seconds: 3, seed: 42, amplitude: 1)
        let r = SoundFixtures.analyse(SoundSynth.replacing(SoundFixtures.music, at: 12, with: garbage))
        #expect(r.garbage.totalSeconds == 0, "if this now reads as garbage the limit is gone: update the report and this test")
    }

    @Test("garbage must stand out of the file: steady white noise is not garbage until it sits at full scale",
          arguments: [(-15.0, false), (-8.0, false), (-6.5, false), (-5.5, true), (-4.77, true)])
    func steadyLoudNoise(dBFS: Double, garbage: Bool) {
        // Its own median: never "10 dB over the file". From −6 dBFS up nothing tells it from wrongly decoded PCM.
        let r = SoundFixtures.analyse(SoundSynth.hiss(seconds: 10, seed: 48, dBFS: dBFS))
        #expect((r.garbage.totalSeconds > 9.5) == garbage, "\(dBFS) dBFS: \(r.garbage)")
        if !garbage { #expect(r.garbage == SoundGarbage()) }
    }

    @Test("a quiet file's garbage need not reach full scale: 3 s of noise at −8 dBFS inside speech is far over the file")
    func garbageWellOverAQuietFile() {
        let noise = SoundSynth.hiss(seconds: 3, seed: 49, dBFS: -8)
        let r = SoundFixtures.analyse(SoundSynth.replacing(SoundFixtures.speech, at: 8, with: noise))
        #expect(abs(r.garbage.totalSeconds - 3) <= 0.15 && r.garbage.runs == 1, "\(r.garbage)")
        // …and the same noise at −12 dBFS is under the loud line: not garbage at any distance from the file.
        let softer = SoundSynth.hiss(seconds: 3, seed: 49, dBFS: -12)
        #expect(SoundFixtures.analyse(SoundSynth.replacing(SoundFixtures.speech, at: 8, with: softer)).garbage.totalSeconds == 0)
    }

    @Test("two stretches of garbage: both counted, the longer one named, the first few listed")
    func twoStretches() {
        var x = SoundSynth.replacing(SoundFixtures.speech, at: 4, with: SoundSynth.white(seconds: 1, seed: 43, amplitude: 1))
        x = SoundSynth.replacing(x, at: 15, with: SoundSynth.white(seconds: 2.5, seed: 44, amplitude: 1))
        let g = SoundFixtures.analyse(x).garbage
        #expect(g.runs == 2 && abs(g.totalSeconds - 3.5) <= 0.3)
        #expect(abs(g.longestSeconds - 2.5) <= 0.15 && abs(g.longestStartSeconds - 15) <= 0.1)
        #expect(g.firstStartSeconds.count == 2 && abs(g.firstStartSeconds[0] - 4) <= 0.1)
    }

    @Test("a loud noise burst shorter than the minimum run is a transient, not garbage")
    func shortBurst() {
        let x = SoundSynth.replacing(SoundFixtures.speech, at: 6, with: SoundSynth.white(seconds: 0.2, seed: 45, amplitude: 1))
        #expect(SoundFixtures.analyse(x).garbage.totalSeconds == 0)
    }

    @Test("quiet hiss alone is not garbage: garbage is loud")
    func quietNoiseIsNotGarbage() {
        let r = SoundFixtures.analyse(SoundSynth.hiss(seconds: 10, seed: 46, dBFS: -40))
        #expect(r.garbage.totalSeconds == 0)
    }

    @Test("garbage on the right channel only is found there")
    func garbageOnOneChannel() {
        let right = SoundSynth.replacing(SoundFixtures.speech, at: 8, with: SoundSynth.white(seconds: 3, seed: 47, amplitude: 1))
        let r = SoundFixtures.analyse(SoundSynth.interleaved(SoundFixtures.speech, right), channels: 2)
        #expect(r.garbage.channel == 1 && abs(r.garbage.totalSeconds - 3) <= 0.15)
    }

    // Review R1 raised the loud line to −9 dBFS, over this fixture's −14: it would now pass on level alone.
    // What the test is FOR is the shape (cymbals are neither flat nor top-heavy for half a second), so it
    // also runs under a policy whose loud and full-scale lines are the old −20 dBFS: level out of the way.
    @Test("bright music with a cymbal on every beat is NOT garbage, though it is loud")
    func cymbalsAreNotGarbage() {
        var byShapeAlone = SoundGradePolicy()
        byShapeAlone.garbageLoudDBFS = -20
        byShapeAlone.garbageFullScaleDBFS = -20
        #expect(SoundSynth.rmsDB(SoundFixtures.brightMusic) > byShapeAlone.garbageLoudDBFS + 3)
        #expect(SoundSynth.peak(SoundFixtures.brightMusic) < 1)
        for policy in [byShapeAlone, .default] {
            let r = SoundFixtures.analyse(SoundFixtures.brightMusic, policy: policy)
            #expect(r.garbage.totalSeconds == 0 && r.garbage.runs == 0, "garbage \(r.garbage)")
            #expect(!standsAsHum(r.hum))
        }
        // The level really is out of the way under that policy: white noise at this music's level is garbage there.
        let noise = SoundFixtures.analyse(SoundSynth.hiss(seconds: 10, seed: 50, dBFS: -14), policy: byShapeAlone)
        #expect(noise.garbage.totalSeconds > 9.5)
    }

    // MARK: Bandwidth

    @Test("music cut off at 4 kHz: the ceiling reads about 4 kHz; the same music uncut reads far higher")
    func bandwidth() throws {
        let narrow = try #require(SoundFixtures.analyse(SoundSynth.lowPassed(SoundFixtures.tapeMusic, cutoffHz: 4_000)).bandwidth)
        // "About": the ceiling is where the energy ABOVE falls to −50 dB of the total, so it sits a little
        // inside a brick wall's edge (here 3.69 kHz for a 4 kHz cut). ±10 %.
        #expect(narrow.ceilingHz >= 3_600 && narrow.ceilingHz <= 4_400, "ceiling \(narrow.ceilingHz)")
        #expect(narrow.rolloff99Hz <= narrow.ceilingHz)
        let wide = try #require(SoundFixtures.analyse(SoundFixtures.brightMusic).bandwidth)
        #expect(wide.ceilingHz > 15_000, "ceiling \(wide.ceilingHz)")
        #expect(wide.rolloff99Hz > 0 && wide.rolloff99Hz <= wide.ceilingHz)
    }

    @Test("an 8 kHz ceiling at 44.1 kHz reads 8 kHz: bins follow the sample rate")
    func bandwidthAtAnotherRate() throws {
        // A 48 kHz render played as 44.1 kHz: every frequency scales by 44.1/48.
        let cut = SoundSynth.lowPassed(SoundFixtures.tapeMusic, cutoffHz: 8_000 * 48_000 / 44_100)
        let band = try #require(SoundFixtures.analyse(cut, rate: 44_100).bandwidth)
        #expect(band.ceilingHz >= 7_600 && band.ceilingHz <= 8_500, "ceiling \(band.ceilingHz)")
    }

    // MARK: Streaming contract

    @Test("the same stereo signal fed in any chunk size — even splitting a frame — gives the identical result",
          arguments: [1, 7, 333, 4_096, 4_097, 100_001])
    func chunkSizes(chunk: Int) {
        let stereo = Self.chunkSignal
        let whole = SoundFixtures.analyse(stereo, channels: 2, chunk: stereo.count)
        #expect(whole.hum != nil && whole.noise != nil && whole.bandwidth != nil, "the signal exercises every tracker")
        #expect(SoundFixtures.analyse(stereo, channels: 2, chunk: chunk) == whole)
    }

    /// 8 s of stereo: speech + hum left, music + a second of garbage right.
    static let chunkSignal: [Float] = {
        let n = 8 * SoundSynth.rate
        let left = SoundSynth.mixed(Array(SoundFixtures.speech.prefix(n)), SoundSynth.hum(seconds: 8, mainsHz: 60, dBFS: -36))
        let right = SoundSynth.replacing(Array(SoundFixtures.music.prefix(n)), at: 3,
                                         with: SoundSynth.white(seconds: 1, seed: 51, amplitude: 1))
        return SoundSynth.interleaved(left, right)
    }()

    @Test("planar and 32-bit integer input give the same result as interleaved Float")
    func inputForms() {
        // 16-bit values: exact in Float and in s32, so the three forms carry the same samples.
        var rng = SplitMix64(seed: 61)
        let frames = 3 * SoundSynth.rate
        let left = (0..<frames).map { i in Int32((sin(Double(i) * 0.05) * 9_000).rounded() + Double(Int(rng.unit() * 2_000) - 1_000)) << 16 }
        let right = (0..<frames).map { i in Int32((sin(Double(i) * 0.011) * 12_000).rounded()) << 16 }
        let scale = Float(1.0 / 2_147_483_648.0)
        let l = left.map { Float($0) * scale }, r = right.map { Float($0) * scale }
        let reference = SoundFixtures.analyse(SoundSynth.interleaved(l, r), channels: 2)
        #expect(reference.analyzedSeconds > 2.9)

        let planar = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate)
        planar.feed(planar: [Array(l.prefix(1_000)), Array(r.prefix(1_000))])
        planar.feed(planar: [Array(l.dropFirst(1_000)), Array(r.dropFirst(1_000))])
        #expect(planar.finish() == reference)

        var s32 = [Int32](repeating: 0, count: 2 * frames)
        for i in 0..<frames { s32[2 * i] = left[i]; s32[2 * i + 1] = right[i] }
        let integer = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate)
        s32.withUnsafeBufferPointer { all in
            integer.feed(interleavedS32: UnsafeBufferPointer(rebasing: all[0..<20_000]))
            integer.feed(interleavedS32: UnsafeBufferPointer(rebasing: all[20_000...]))
        }
        #expect(integer.finish() == reference)
    }

    @Test("a frame is sized by time: the power of two nearest 85 ms at each rate, hopped by half (review R2)")
    func frameFollowsTheRate() {
        let expected = [8_000: 512, 11_025: 1_024, 16_000: 1_024, 22_050: 2_048, 32_000: 2_048, 44_100: 4_096,
                        48_000: 4_096, 88_200: 8_192, 96_000: 8_192, 192_000: 16_384, 384_000: 32_768]
        for (rate, frame) in expected {
            #expect(SoundSpectrum.frameSize(sampleRate: rate) == frame, "\(rate) Hz")
            let milliseconds = 1_000 * Double(frame) / Double(rate)
            #expect(milliseconds >= 60 && milliseconds <= 121, "\(rate) Hz: \(milliseconds) ms")
            let spectrum = SoundSpectrum(channels: 1, sampleRate: rate)
            #expect(spectrum.frameSize == frame && spectrum.hopSize == frame / 2)
        }
        // The ends: never under 64 samples, never over 32 768 (which bounds the memory).
        #expect(SoundSpectrum.frameSize(sampleRate: 1) == 64 && SoundSpectrum.frameSize(sampleRate: 0) == 64)
        #expect(SoundSpectrum.frameSize(sampleRate: -5) == 64)
        #expect(SoundSpectrum.frameSize(sampleRate: 768_000) == 32_768 && SoundSpectrum.frameSize(sampleRate: .max) == 32_768)
    }

    @Test("finish is the end: asking twice gives the same answer")
    func finishTwice() {
        let spectrum = SoundSpectrum(channels: 1, sampleRate: SoundSynth.rate)
        spectrum.feed(interleaved: Array(SoundFixtures.speech.prefix(5 * SoundSynth.rate)))
        let first = spectrum.finish()
        #expect(first.analyzedSeconds > 4.8)
        #expect(spectrum.finish() == first)
    }
}

/// Poisoned input: nothing here may crash, and every number must be finite
/// (the result is stored as JSON, which has no NaN or infinity).
struct SoundSpectrumIsolationTests {

    private func expectFinite(_ r: SoundSpectrumResult, _ note: Comment) throws {
        let data = try JSONEncoder().encode(r)   // throws on NaN or ±infinity
        #expect(try JSONDecoder().decode(SoundSpectrumResult.self, from: data) == r, note)
    }

    @Test("digital silence: nothing measured, nothing sounding, every level the floor, no NaN",
          arguments: [1, 2])
    func silence(channels: Int) throws {
        let r = SoundFixtures.analyse([Float](repeating: 0, count: 5 * SoundSynth.rate * channels), channels: channels)
        try expectFinite(r, "silence")
        #expect(r.soundingSeconds == 0 && abs(r.analyzedSeconds - 5) < 0.1)
        #expect(r.hum == nil && r.noise == nil && r.bandwidth == nil)
        #expect(r.garbage == SoundGarbage())
        #expect(r.channels.count == channels)
        #expect(r.channels.allSatisfy { $0.rmsDBFS == SoundDB.floor && $0.peakDBFS == SoundDB.floor })
    }

    @Test("nothing fed at all, and less than one frame: an empty, finite result")
    func tooShort() throws {
        let empty = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate).finish()
        try expectFinite(empty, "nothing fed")
        #expect(empty.analyzedSeconds == 0 && empty.soundingSeconds == 0 && empty.channels.count == 2)

        let few = SoundFixtures.analyse(SoundSynth.sine(seconds: 0.05, hz: 440, dBFS: -12))
        try expectFinite(few, "2 400 samples")
        #expect(few.analyzedSeconds == 0 && few.hum == nil && few.noise == nil && few.bandwidth == nil)
        #expect(abs(few.channels[0].rmsDBFS + 12) < 0.1, "the levels still cover every sample fed")
    }

    @Test("a constant (pure DC) and a full-scale square wave: finite, and neither is hum or garbage-by-NaN")
    func degenerateSignals() throws {
        let dc = SoundFixtures.analyse([Float](repeating: 0.5, count: 6 * SoundSynth.rate))
        try expectFinite(dc, "DC")
        #expect(dc.hum == nil)
        let square = (0..<(6 * SoundSynth.rate)).map { i -> Float in (i / 400) % 2 == 0 ? 1 : -1 }   // 60 Hz square
        try expectFinite(SoundFixtures.analyse(square), "square")
        let tone = SoundFixtures.analyse(SoundSynth.sine(seconds: 6, hz: 1_000, dBFS: -3.02))
        try expectFinite(tone, "full-scale tone")
        #expect(tone.garbage.totalSeconds == 0, "a loud pure tone is neither flat nor top-heavy")
    }

    @Test("NaN and infinite samples do not poison the result: their blocks read as silence")
    func nonFiniteSamples() throws {
        var x = Array(SoundFixtures.speech.prefix(10 * SoundSynth.rate))
        x[100_000] = .nan
        x[200_000] = .infinity
        x[200_001] = -.infinity
        let r = SoundFixtures.analyse(x)
        try expectFinite(r, "NaN and infinity inside speech")
        #expect(r.noise != nil && r.bandwidth != nil, "the rest of the file is still measured")
        #expect(r.garbage.totalSeconds == 0)
    }

    @Test("odd shapes: 1 Hz sample rate, 0 channels, 40 channels, 8 kHz and 96 kHz — no crash, finite")
    func oddShapes() throws {
        try expectFinite(SoundFixtures.analyse(Array(SoundFixtures.speech.prefix(48_000)), rate: 1), "1 Hz")
        let none = SoundSpectrum(channels: 0, sampleRate: 48_000)
        none.feed(interleaved: [0.1, 0.2, 0.3])
        #expect(none.channelCount == 1, "clamped to at least one channel")
        try expectFinite(none.finish(), "0 channels")
        let many = SoundSpectrum(channels: 40, sampleRate: 48_000)
        #expect(many.channelCount == SoundSpectrum.maxChannels && many.streamChannels == 40)
        many.feed(interleaved: [Float](repeating: 0.25, count: 40 * 10_000))
        try expectFinite(many.finish(), "40 channels")
        // Review R9: past the cap the stream's real width is still what a frame is stepped by — also when a
        // chunk splits a frame (35 channels: a tone on channel 2 only, fed whole and in 7-sample pieces).
        var wide = [Float](repeating: 0, count: 35 * 12_000)
        for i in 0..<12_000 { wide[i * 35 + 1] = Float(0.25 * sin(Double(i) * 0.3)); wide[i * 35 + 34] = 0.9 }
        let whole = SoundFixtures.analyse(wide, channels: 35, chunk: wide.count)
        #expect(whole.channels.count == 32 && abs(whole.channels[1].rmsDBFS + 15.05) < 0.1)
        #expect(whole.channels[0].rmsDBFS == SoundDB.floor && whole.channels[2].rmsDBFS == SoundDB.floor)
        #expect(SoundFixtures.analyse(wide, channels: 35, chunk: 7) == whole)
        for rate in [8_000, 96_000] {
            let r = SoundFixtures.analyse(Array(SoundFixtures.speech.prefix(6 * 48_000)), rate: rate)
            try expectFinite(r, "rate \(rate)")
            #expect((r.bandwidth?.ceilingHz ?? 0) <= Double(rate) / 2)
        }
    }

    // The review's test-quality item: `stateBytes` was a formula over constants, so "it did not grow" could
    // not fail. It now reads the allocator (malloc_size of every block) and every array's real capacity; the
    // signal has garbage runs, hum and every level, so each tracker that could keep a list is exercised.
    // (The hour-long run is in SoundGradeScaleTests.)
    //
    // Which reading judges what (HeapBytes, SoundSpectrumTrackers.swift):
    //   * "nothing grew" and every BOUND: `stateBytes`, what the process HOLDS. Only this sees room a buffer
    //     was given beyond its count.
    //   * a comparison of TWO trackers: `askedBytes`, a formula over the buffers' counts rounded as the
    //     allocator rounds a request. Two trackers' held bytes differ by whichever freed block each drew.
    @Test("memory is O(1) in the stream's length: the heap held after 2 s and after 60 s of busy stereo is the same")
    func boundedState() {
        let spectrum = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate)
        let empty = spectrum.stateBytes
        var block = SoundSpectrumTests.chunkSignal                        // 8 s: speech + hum | music + garbage
        for burst in 0..<6 {                                              // six more garbage runs, at six levels
            let noise = SoundSynth.white(seconds: 0.6, seed: UInt64(70 + burst), amplitude: 1 - Float(burst) * 0.1)
            for (i, x) in noise.enumerated() { block[2 * (burst * SoundSynth.rate + i)] = x }
        }
        spectrum.feed(interleaved: Array(block.prefix(2 * 2 * SoundSynth.rate)))
        let early = spectrum.stateBytes
        for _ in 0..<8 { spectrum.feed(interleaved: block) }
        #expect(spectrum.finish().garbage.runs >= 8, "the stream really did keep making runs")
        #expect(spectrum.stateBytes == early && early == empty, "no buffer grew: \(empty) → \(early) → \(spectrum.stateBytes) bytes")
        #expect(empty > 2 * spectrum.frameSize * 4 && empty < 600_000,
                "stereo at 48 kHz: at least a frame a channel, under 600 KB held in all (SoundSpectrum.swift: 466 KB)")
        let asked = spectrum.askedBytes
        #expect(asked > 2 * spectrum.frameSize * 4 && empty >= asked,
                "what is held is never less than what was asked for: \(empty) held, \(asked) asked")
    }

    // The bound (18 MB = 18 432 KB; KB = 1 024 bytes) is on what is HELD, the allocator's slack and all. The
    // 2 048 KB staging array of these trackers is the one buffer the allocator may hand a larger freed block
    // to whole, and that block is under twice the request: at most 2 048 KB more, 17 613 KB at 768 kHz.
    // The comparison of the two trackers is on what they ASKED for. On held bytes it was two draws from the
    // allocator's freed blocks (384 kHz +192 KB, 768 kHz +1 696 KB: over the 1 024 KB allowed), red on 5
    // nights of 15 with nothing in the tracker changed; `allocatorSlackIsNotTheTrackers` makes the allocator
    // do it on purpose.
    @Test("the documented worst-case memory holds: 32 channels at 384 kHz stay under 18 MB; the measure is the allocator's")
    func worstCaseMemory() {
        let worst = SoundSpectrum(channels: 64, sampleRate: 384_000)
        #expect(worst.frameSize == 32_768 && worst.channelCount == 32)
        let higher = SoundSpectrum(channels: 64, sampleRate: 768_000)
        #expect(worst.stateBytes < 18 * 1_024 * 1_024 && higher.stateBytes < 18 * 1_024 * 1_024,
                "held, the allocator's slack and all: \(worst.stateBytes) and \(higher.stateBytes) bytes (SoundSpectrum.swift: 15 053 and 15 565 KB asked)")
        #expect(higher.frameSize == worst.frameSize, "a higher rate does not get a longer frame")
        #expect(higher.askedBytes <= worst.askedBytes + 1_024 * 1_024,
                "a higher rate does not get a longer frame: only the decimator's carry is longer (\(worst.askedBytes) → \(higher.askedBytes) bytes)")
        #expect(worst.stateBytes >= worst.askedBytes && higher.stateBytes >= higher.askedBytes,
                "what is held is never less than what was asked for")
        // The measure is real: a block reports what malloc holds, which is never less than what was asked for.
        let block = Block<Float>(count: 1_000)
        #expect(block.bytes >= 4_000 && block.bytes < 8_192)
        print("SoundSpectrum memory, asked: stereo 48 kHz \(SoundSpectrum(channels: 2, sampleRate: 48_000).askedBytes / 1_024) KB, "
              + "mono 48 kHz \(SoundSpectrum(channels: 1, sampleRate: 48_000).askedBytes / 1_024) KB, "
              + "32 ch 48 kHz \(SoundSpectrum(channels: 32, sampleRate: 48_000).askedBytes / 1_024) KB, "
              + "32 ch 384 kHz \(worst.askedBytes / 1_024) KB, 32 ch 768 kHz \(higher.askedBytes / 1_024) KB; "
              + "held: \(worst.stateBytes / 1_024) KB and \(higher.stateBytes / 1_024) KB")
    }

    // Regression for the red nights above, at the allocator's ceiling. The largest freed block libmalloc
    // hands back whole to the staging array's request (2 113 536 bytes as it rounds it) is one page under
    // twice that: 4 210 688 bytes; 4 227 072 is refused (measured, macOS 27.3, one process per size). It is
    // left with the allocator just before a tracker is made. Alone, every time: the same tracker holds
    // 15 414 816 bytes, then 17 511 968; at 768 kHz 18 036 256 — the most these trackers can be made to hold,
    // and under the bound. Beside other tests another thread may take the block first or leave a smaller one,
    // so that slack appeared is printed, not asserted: what the allocator does with its free blocks is not
    // this module's contract.
    @Test("allocator slack is not the tracker's: a freed 4 MB block handed back whole to the 2 MB staging array breaks neither the bound nor the comparison")
    func allocatorSlackIsNotTheTrackers() {
        let worst = SoundSpectrum(channels: 64, sampleRate: 384_000)
        func leaveAFreedBlock() {
            let bait = Block<Float>(count: 1_052_672)                     // 4 210 688 bytes, freed on return
            #expect(bait.bytes >= 4_210_688)
        }
        leaveAFreedBlock()
        let again = SoundSpectrum(channels: 64, sampleRate: 384_000)
        #expect(again.askedBytes == worst.askedBytes, "the same tracker twice: \(worst.askedBytes) then \(again.askedBytes) bytes")
        leaveAFreedBlock()
        let higher = SoundSpectrum(channels: 64, sampleRate: 768_000)
        #expect(higher.askedBytes <= worst.askedBytes + 1_024 * 1_024, "a higher rate does not get a longer frame")
        #expect(again.stateBytes < 18 * 1_024 * 1_024 && higher.stateBytes < 18 * 1_024 * 1_024,
                "held, the allocator's slack and all: \(again.stateBytes) and \(higher.stateBytes) bytes")
        #expect(again.stateBytes >= again.askedBytes && higher.stateBytes >= higher.askedBytes,
                "what is held is never less than what was asked for")
        print("SoundSpectrum allocator slack: held beyond asked \((worst.stateBytes - worst.askedBytes) / 1_024) KB plain, "
              + "\((again.stateBytes - again.askedBytes) / 1_024) KB and \((higher.stateBytes - higher.askedBytes) / 1_024) KB "
              + "after a freed 4 MB block was left with the allocator (alone: 0, then 2048 and 2048)")
    }

    @Test("the two heap readings: a small fresh buffer holds exactly what was asked; room an array did not ask for shows in held alone")
    func heapReadings() {
        // Under the allocator's large sizes a block IS its size class: the two readings agree to the byte.
        // This is also what holds `HeapBytes.arrayHeader` to Swift's real array header.
        let block = Block<Double>(count: 500)
        #expect(block.heap.held == block.bytes && block.heap.asked == block.bytes && block.bytes >= 4_000)
        for count in [2, 400, 640] {                                      // the trackers' own small tables
            let table = HeapBytes(array: [Int](repeating: 0, count: count))
            #expect(table.held == table.asked && table.asked >= count * 8, "\(count) Ints: \(table)")
        }
        #expect(HeapBytes(array: [Float]()) == HeapBytes())
        // An array that grew, or was given room: held follows the capacity, asked the count — which is why
        // a bound is held on `held` (a tracker whose staging array reserved four times its count asks for
        // the same 15 053 KB and holds 21 197).
        var grown = [Float](repeating: 0, count: 100)
        let before = HeapBytes(array: grown)
        grown.reserveCapacity(10_000)
        let after = HeapBytes(array: grown)
        #expect(after.asked == before.asked && after.held >= 40_000 && before.held < 1_000, "\(before) → \(after)")
        #expect(before + after == HeapBytes(held: before.held + after.held, asked: 2 * before.asked))
    }

    @Test("raw s32le bytes with no alignment give the same result as aligned Int32 samples")
    func rawBytes() {
        var rng = SplitMix64(seed: 62)
        let frames = 2 * SoundSynth.rate
        let samples = (0..<(2 * frames)).map { i in
            Int32(truncatingIfNeeded: Int((sin(Double(i / 2) * (i % 2 == 0 ? 0.05 : 0.011)) * 0.4 + (rng.unit() - 0.5) * 0.1) * 2_147_483_647))
        }
        let reference = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate)
        samples.withUnsafeBufferPointer { reference.feed(interleavedS32: $0) }
        #expect(reference.finish().analyzedSeconds > 1.9 && reference.finish().soundingSeconds > 1.9)

        // The same samples as little-endian bytes, one byte into a buffer: every sample is misaligned.
        var bytes = [UInt8](repeating: 0xAA, count: 1 + samples.count * 4 + 3)
        for (i, sample) in samples.enumerated() {
            let u = UInt32(bitPattern: sample)
            for b in 0..<4 { bytes[1 + 4 * i + b] = UInt8((u >> (8 * UInt32(b))) & 0xFF) }
        }
        let raw = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate)
        bytes.withUnsafeBytes { all in
            let cut = 1 + 4 * 30_001                                 // a piece may end mid-frame (whole samples)
            raw.feed(s32le: UnsafeRawBufferPointer(rebasing: all[1..<cut]))
            raw.feed(s32le: UnsafeRawBufferPointer(rebasing: all[cut...]))   // …and carry 3 stray bytes: ignored
            raw.feed(s32le: UnsafeRawBufferPointer(rebasing: all[0..<0]))
        }
        #expect(raw.finish() == reference.finish())
    }
}
