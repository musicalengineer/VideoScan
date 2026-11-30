// SoundGradeSignals.swift — synthetic PCM for the Sound Grade tests. No
// files, no ffmpeg: every signal is rendered here from a seeded generator
// (SplitMix64), so a run is repeatable to the sample.
//
//   speech  — syllables of a harmonic series under moving formants, the
//             pitch gliding (never parked on one frequency), short gaps
//             between syllables, a pause between phrases, the odd fricative.
//   music   — struck chords (harmonic tones with decaying envelopes) over a
//             bass note on every beat, with a soft hi-hat (decaying high-
//             passed noise) so it has the top end real music has; "bright"
//             music has that hat loud, like a cymbal. No pauses.
//   hum     — a mains fundamental and its harmonics to the 6th, steady.
//   white   — uniform random samples (hiss when quiet; what wrongly decoded
//             PCM sounds like at full scale).
// All mono Float in −1…1 at 48 kHz unless a rate is given.

import Accelerate
import Foundation
@testable import VideoScanCore

enum SoundSynth {
    static let rate = 48_000

    // MARK: Levels and mixing

    /// RMS level, dBFS.
    static func rmsDB(_ x: [Float]) -> Double {
        var meanSquare: Float = 0
        vDSP_measqv(x, 1, &meanSquare, vDSP_Length(x.count))
        return SoundDB.fromPower(Double(meanSquare))
    }

    static func peak(_ x: [Float]) -> Float {
        var p: Float = 0
        vDSP_maxmgv(x, 1, &p, vDSP_Length(x.count))
        return p
    }

    static func scaled(_ x: [Float], by gain: Float) -> [Float] {
        var out = [Float](repeating: 0, count: x.count)
        var g = gain
        vDSP_vsmul(x, 1, &g, &out, 1, vDSP_Length(x.count))
        return out
    }

    /// `x` scaled so its RMS is `dBFS`.
    static func atLevel(_ x: [Float], dBFS: Double) -> [Float] {
        scaled(x, by: Float(pow(10, (dBFS - rmsDB(x)) / 20)))
    }

    /// Sample-by-sample sum; the result is as long as the longer one.
    static func mixed(_ a: [Float], _ b: [Float]) -> [Float] {
        let (long, short) = a.count >= b.count ? (a, b) : (b, a)
        var out = long
        vDSP_vadd(long, 1, short, 1, &out, 1, vDSP_Length(short.count))
        return out
    }

    /// `x` with `patch` written over it from `seconds` on.
    static func replacing(_ x: [Float], at seconds: Double, with patch: [Float]) -> [Float] {
        var out = x
        let start = Int(seconds * Double(rate))
        out.replaceSubrange(start..<min(x.count, start + patch.count), with: patch.prefix(max(0, x.count - start)))
        return out
    }

    /// L R L R …
    static func interleaved(_ left: [Float], _ right: [Float]) -> [Float] {
        let n = min(left.count, right.count)
        var out = [Float](repeating: 0, count: 2 * n)
        out.withUnsafeMutableBufferPointer { o in
            guard let base = o.baseAddress else { return }
            var one: Float = 1
            vDSP_vsmul(left, 1, &one, base, 2, vDSP_Length(n))
            vDSP_vsmul(right, 1, &one, base + 1, 2, vDSP_Length(n))
        }
        return out
    }

    // MARK: Noise

    /// Uniform random samples in ±amplitude (RMS = amplitude / √3).
    static func white(seconds: Double, seed: UInt64, amplitude: Float, rate: Int = rate) -> [Float] {
        var rng = SplitMix64(seed: seed)
        return (0..<Int(seconds * Double(rate))).map { _ in amplitude * Float(2 * rng.unit() - 1) }
    }

    /// White noise at an RMS level.
    static func hiss(seconds: Double, seed: UInt64, dBFS: Double) -> [Float] {
        white(seconds: seconds, seed: seed, amplitude: Float(pow(10, dBFS / 20) * 3.0.squareRoot()))
    }

    /// Random samples through a first difference: almost all the energy at
    /// the top (what a sign or byte-order error leaves), peak-normalised.
    static func topHeavyNoise(seconds: Double, seed: UInt64, amplitude: Float) -> [Float] {
        let w = white(seconds: seconds, seed: seed, amplitude: 1)
        var out = [Float](repeating: 0, count: w.count)
        for i in 1..<w.count { out[i] = w[i] - w[i - 1] }
        return scaled(out, by: amplitude / max(peak(out), 1e-9))
    }

    /// Windowed-sinc low-pass (511 taps, Blackman: ≈ −74 dB stopband, a
    /// transition about 550 Hz wide at 48 kHz) — a brick wall for the
    /// bandwidth test.
    static func lowPassed(_ x: [Float], cutoffHz: Double) -> [Float] {
        let taps = 511
        let mid = Double(taps - 1) / 2
        let fc = cutoffHz / Double(rate)
        var kernel = [Float](repeating: 0, count: taps)
        var sum: Float = 0
        for i in 0..<taps {
            let t = Double(i) - mid
            let sinc = t == 0 ? 2 * fc : sin(2 * .pi * fc * t) / (.pi * t)
            let a = 2 * Double.pi * Double(i) / Double(taps - 1)
            kernel[i] = Float(sinc * (0.42 - 0.5 * cos(a) + 0.08 * cos(2 * a)))
            sum += kernel[i]
        }
        kernel = scaled(kernel, by: 1 / sum)
        let padded = [Float](repeating: 0, count: taps / 2) + x + [Float](repeating: 0, count: taps / 2)
        var out = [Float](repeating: 0, count: x.count)
        vDSP_conv(padded, 1, kernel, 1, &out, 1, vDSP_Length(x.count), vDSP_Length(taps))
        return out
    }

    /// `x` (48 kHz) at another sample rate: windowed-sinc interpolation
    /// (Hann, ±8 input samples, cutting at 12 kHz). It only interpolates —
    /// it does not band-limit for the new rate — so it is for signals that
    /// already hold nothing above 4 kHz (flat to 6 kHz; images are 44 kHz
    /// away, far down the stopband). The SAME sound at 8 … 96 kHz.
    static func resampled(_ x: [Float], to newRate: Int) -> [Float] {
        if newRate == rate { return x }
        let half = 8, cutoff = 0.25   // cycles per input sample
        let count = Int(Double(x.count) * Double(newRate) / Double(rate))
        var out = [Float](repeating: 0, count: count)
        x.withUnsafeBufferPointer { input in
            for n in 0..<count {
                let t = Double(n) * Double(rate) / Double(newRate)
                let centre = Int(t.rounded(.down))
                var sum = 0.0, weight = 0.0
                for k in max(0, centre - half + 1)...min(x.count - 1, centre + half) {
                    let d = t - Double(k)
                    let sinc = d == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * d) / (.pi * d)
                    let h = sinc * 0.5 * (1 + cos(.pi * d / Double(half)))
                    sum += h * Double(input[k])
                    weight += h
                }
                out[n] = Float(sum / (weight == 0 ? 1 : weight))
            }
        }
        return out
    }

    // MARK: Tones

    /// Adds `amplitude · sin(2π·hz·t + phase) · envelope[t]` into `out` at `start`.
    private static func addTone(_ out: inout [Float], start: Int, envelope: [Float], hz: Double, amplitude: Float,
                                phase: Float = 0) {
        let n = min(envelope.count, out.count - start)
        guard n > 0 else { return }
        var ramp = [Float](repeating: 0, count: n)
        var first = phase
        var step = Float(2 * Double.pi * hz / Double(rate))
        vDSP_vramp(&first, &step, &ramp, 1, vDSP_Length(n))
        var count = Int32(n)
        var tone = [Float](repeating: 0, count: n)
        vvsinf(&tone, ramp, &count)
        vDSP_vmul(tone, 1, envelope, 1, &ramp, 1, vDSP_Length(n))
        add(ramp, times: amplitude, into: &out, at: start)
    }

    /// out[start…] += x · gain (≈ C: a saxpy into the middle of a buffer).
    private static func add(_ x: [Float], times gain: Float, into out: inout [Float], at start: Int) {
        let n = min(x.count, out.count - start)
        guard n > 0 else { return }
        var g = gain
        out.withUnsafeMutableBufferPointer { o in
            guard let base = o.baseAddress else { return }
            vDSP_vsma(x, 1, &g, base + start, 1, base + start, 1, vDSP_Length(n))
        }
    }

    /// Mains hum: the fundamental and harmonics to the 6th (odd ones strong,
    /// as a transformer leaves them), steady, at an RMS level.
    static func hum(seconds: Double, mainsHz: Double, dBFS: Double) -> [Float] {
        let n = Int(seconds * Double(rate))
        let weights: [Float] = [1, 0.5, 0.63, 0.2, 0.25, 0.1]
        let flat = [Float](repeating: 1, count: n)
        var out = [Float](repeating: 0, count: n)
        for (k, weight) in weights.enumerated() {
            addTone(&out, start: 0, envelope: flat, hz: mainsHz * Double(k + 1), amplitude: weight, phase: Float(k) * 0.7)
        }
        return atLevel(out, dBFS: dBFS)
    }

    /// A steady sine at an RMS level.
    static func sine(seconds: Double, hz: Double, dBFS: Double) -> [Float] {
        var out = [Float](repeating: 0, count: Int(seconds * Double(rate)))
        addTone(&out, start: 0, envelope: [Float](repeating: 1, count: out.count), hz: hz, amplitude: 1)
        return atLevel(out, dBFS: dBFS)
    }

    // MARK: Speech-like

    /// One voiced syllable: harmonics of a gliding pitch under three formants.
    private static func addSyllable(_ out: inout [Float], at start: Int, count n: Int, rng: inout SplitMix64,
                                    topHz: Double, peak: Float) {
        let f0 = 95 + 60 * rng.unit(), glide = 0.8 + 0.4 * rng.unit()
        let formants = [(300 + 500 * rng.unit(), 120.0, 1.0), (900 + 1_400 * rng.unit(), 200.0, 0.5), (2_600 + 500 * rng.unit(), 300.0, 0.25)]
        // The pitch moves f0 → f0·glide across the syllable; phase is its running sum.
        var phase = [Float](repeating: 0, count: n)
        var p = 0.0
        for i in 0..<n {
            p += 2 * Double.pi * f0 * (1 + (glide - 1) * Double(i) / Double(n)) / Double(rate)
            phase[i] = Float(p)
        }
        var syllable = [Float](repeating: 0, count: n)
        var scratch = [Float](repeating: 0, count: n)
        var tone = [Float](repeating: 0, count: n)
        var count = Int32(n)
        let top = Int(topHz / (f0 * max(1, glide)))
        for h in 1...max(1, top) {
            let hz = Double(h) * f0
            var weight = 0.02
            for (centre, width, gain) in formants { weight += gain * exp(-pow((hz - centre) / width, 2) / 2) }
            var hf = Float(h)
            vDSP_vsmul(phase, 1, &hf, &scratch, 1, vDSP_Length(n))
            vvsinf(&tone, scratch, &count)
            add(tone, times: Float(weight / Double(h).squareRoot()), into: &syllable, at: 0)
        }
        // Raised-cosine envelope: the syllable swells and dies to nothing.
        for i in 0..<n {
            let e = sin(Double.pi * Double(i) / Double(n))
            syllable[i] *= Float(e * e)
        }
        let gain = peak * Float(0.5 + 0.5 * rng.unit()) / max(Self.peak(syllable), 1e-9)
        add(syllable, times: gain, into: &out, at: start)
    }

    /// A short "s": high-passed noise, well under the vowels.
    private static func addFricative(_ out: inout [Float], at start: Int, rng: inout SplitMix64) {
        let n = min(Int(0.08 * Double(rate)), out.count - start)
        guard n > 2 else { return }
        var previous: Float = 0
        for i in 0..<n {
            let x = Float(2 * rng.unit() - 1)
            let e = sin(Double.pi * Double(i) / Double(n))
            out[start + i] += 0.04 * (x - previous) * Float(e * e)
            previous = x
        }
    }

    /// Speech-like programme. `topHz` caps the harmonics; `fricatives` adds
    /// the high-frequency consonants a real voice has.
    static func speech(seconds: Double, seed: UInt64, topHz: Double = 6_000, fricatives: Bool = true,
                       peak: Float = 0.5) -> [Float] {
        var rng = SplitMix64(seed: seed)
        let total = Int(seconds * Double(rate))
        var out = [Float](repeating: 0, count: total)
        var at = Int(0.2 * Double(rate))
        var left = 0
        while at < total {
            if left == 0 {   // a pause between phrases
                at += Int((0.35 + 0.4 * rng.unit()) * Double(rate))
                left = 4 + Int(rng.unit() * 6)
            }
            if fricatives, rng.unit() < 0.3, at < total { addFricative(&out, at: at, rng: &rng); at += Int(0.08 * Double(rate)) }
            let n = min(Int((0.16 + 0.2 * rng.unit()) * Double(rate)), total - at)
            guard n > 0 else { break }
            addSyllable(&out, at: at, count: n, rng: &rng, topHz: topHz, peak: peak)
            at += n + Int((0.02 + 0.06 * rng.unit()) * Double(rate))
            left -= 1
        }
        return out
    }

    // MARK: Music-like

    /// A struck note: fast attack, exponential decay.
    private static func struck(seconds: Double, attack: Double, tau: Double) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { i in
            let t = Double(i) / Double(rate)
            return Float(min(1, t / attack) * exp(-t / tau))
        }
    }

    /// Music-like programme at an RMS level: chords struck on every beat
    /// (120 a minute) over a bass note at `bassHz`, and a noise burst on
    /// every beat — a soft hi-hat, or with `cymbals` a loud bright one. It
    /// never pauses.
    static func music(seconds: Double, seed: UInt64, bassHz: Double = 65.41, cymbals: Bool = false,
                      dBFS: Double = -14) -> [Float] {
        var rng = SplitMix64(seed: seed)
        let total = Int(seconds * Double(rate))
        var out = [Float](repeating: 0, count: total)
        let chordEnvelope = struck(seconds: 1.5, attack: 0.005, tau: 0.8)
        let bassEnvelope = struck(seconds: 0.5, attack: 0.01, tau: 0.6)
        let cymbalEnvelope = struck(seconds: 0.4, attack: 0.002, tau: 0.15)
        let roots = [0, 9, 5, 7], thirds = [4, 3, 4, 4]   // C  Am  F  G
        var beat = 0
        while beat * rate / 2 < total {
            let start = beat * rate / 2
            let chord = (beat / 4) % 4
            for semitone in [roots[chord], roots[chord] + thirds[chord], roots[chord] + 7] {
                let hz = 130.81 * pow(2, Double(semitone) / 12)
                for h in 1...6 {
                    addTone(&out, start: start, envelope: chordEnvelope, hz: hz * Double(h), amplitude: 0.3 / Float(h),
                            phase: Float(rng.unit() * 6.28))
                }
            }
            for (h, weight) in [Float(1), 0.5, 0.3, 0.2].enumerated() {
                addTone(&out, start: start, envelope: bassEnvelope, hz: bassHz * Double(h + 1), amplitude: weight)
            }
            addCymbal(&out, start: start, envelope: cymbalEnvelope, level: cymbals ? 0.12 : 0.03, rng: &rng)
            beat += 1
        }
        return atLevel(out, dBFS: dBFS)
    }

    /// Decaying noise through a double difference (bright: energy above 5 kHz).
    /// At level 0.12 it is about 6 dB under a chord at its onset.
    private static func addCymbal(_ out: inout [Float], start: Int, envelope: [Float], level: Float,
                                  rng: inout SplitMix64) {
        let n = min(envelope.count, out.count - start)
        var a: Float = 0, b: Float = 0
        for i in 0..<max(0, n) {
            let x = Float(2 * rng.unit() - 1)
            out[start + i] += level * (x - 2 * a + b) * envelope[i]
            b = a
            a = x
        }
    }
}

/// Signals several tests share, rendered once.
enum SoundFixtures {
    static let seconds = 24.0
    static let speech = SoundSynth.speech(seconds: seconds, seed: 11)
    /// Policy v2 judges a background (and "very quiet") only from 30 s of
    /// sound: the same speech, 36 s of it (its first 24 s are `speech`).
    static let longSeconds = 36.0
    static let longSpeech = SoundSynth.speech(seconds: longSeconds, seed: 11)
    static let music = SoundSynth.music(seconds: seconds, seed: 12)
    static let brightMusic = SoundSynth.music(seconds: seconds, seed: 13, cymbals: true)
    /// Bright music over a faint tape-like hiss (31 dB under it): broadband,
    /// so a low-pass leaves a clear edge to find.
    static let tapeMusic = SoundSynth.mixed(brightMusic, SoundSynth.hiss(seconds: seconds, seed: 14, dBFS: -45))

    /// One pass of SoundSpectrum over a whole signal, fed in `chunk`-sample pieces.
    static func analyse(_ samples: [Float], channels: Int = 1, rate: Int = SoundSynth.rate, chunk: Int = 48_000,
                        policy: SoundGradePolicy = .default) -> SoundSpectrumResult {
        let spectrum = SoundSpectrum(channels: channels, sampleRate: rate, policy: policy)
        samples.withUnsafeBufferPointer { all in
            var at = 0
            while at < all.count {
                let end = min(all.count, at + chunk)
                spectrum.feed(interleaved: UnsafeBufferPointer(rebasing: all[at..<end]))
                at = end
            }
        }
        return spectrum.finish()
    }

    /// The measurements a clean decode of `samples` would give: the spectrum
    /// result adopted, every other tracker reporting nothing.
    static func measurements(_ samples: [Float], channels: Int = 1) -> SoundMeasurements {
        var m = SoundMeasurements(durationSeconds: Double(samples.count / channels) / Double(SoundSynth.rate),
                                  channelCount: channels, sampleRate: SoundSynth.rate,
                                  relation: channels == 1 ? .notEnough : .independent)
        m.adopt(analyse(samples, channels: channels))
        return m
    }
}
