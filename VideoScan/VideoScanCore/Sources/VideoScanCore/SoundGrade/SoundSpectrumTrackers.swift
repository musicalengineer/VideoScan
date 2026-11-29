// SoundSpectrumTrackers.swift (VideoScanCore)
// ONE SENTENCE: the parts SoundSpectrum is made of — the constants one
// stream is measured by (SpectrumPlan), the FFT and its scratch
// (SpectrumFFT), and one channel's trackers (ChannelSpectrum: level
// histogram, garbage runs, mean spectrum, hum).
//
// See SoundSpectrum.swift for how they fit and what the memory bound is.
// Buffers are fixed blocks allocated once (`Block`): the hot path is a
// handful of vDSP calls per hop on raw pointers, with no Swift array
// growth, copy or bounds check in it.

import Accelerate
import Foundation

/// A fixed, zeroed block of numbers freed with its owner
/// (≈ C++: std::unique_ptr<float[]> plus its length).
final class Block<Element: Numeric> {
    let pointer: UnsafeMutablePointer<Element>
    let count: Int

    init(count: Int) {
        self.count = max(count, 1)
        pointer = .allocate(capacity: self.count)
        pointer.initialize(repeating: 0, count: self.count)
    }

    deinit { pointer.deallocate() }

    var bytes: Int { count * MemoryLayout<Element>.stride }
}

// MARK: - The plan

/// One mains line to look for: the bins it may sit in and the bins either
/// side it is compared against (decimated-rate bins).
struct HumLine {
    /// 0 = the 50 Hz family, 1 = the 60 Hz family.
    let family: Int
    /// 1 = the fundamental … 6.
    let harmonic: Int
    let line: ClosedRange<Int>
    let lower: ClosedRange<Int>
    let upper: ClosedRange<Int>
}

/// Everything fixed for one stream: bin positions and thresholds.
struct SpectrumPlan {
    static let frame = SoundSpectrum.frameSize
    static let hop = SoundSpectrum.hopSize
    static let bins = frame / 2
    /// Bins averaged together before flatness is taken (a single
    /// periodogram bin of pure noise scatters by ±5 dB; 16 together do not).
    static let groupSize = 16
    /// The band flatness is read in: the voice band. It stops at 4 kHz so
    /// hiss still reads as flat on a source with little above that (a VHS
    /// linear track at slow speed, an 11 kHz capture, a low-bit-rate
    /// transcode) — measured: white noise cut at 3 kHz read 0.00 flat over
    /// 300 Hz–8 kHz, because the empty top of the band drags the geometric
    /// mean to nothing.
    static let flatnessBandHz = 300.0...4_000.0
    /// A band holding less than this share of a frame's energy says nothing
    /// about its shape (it is leakage and rounding, not sound).
    static let minBandShare: Float = 1e-4
    static let mainsHz = [50, 60]
    /// The hum search stops at the 6th harmonic of 60 Hz.
    static let humTopHz = 400.0
    /// Hum is searched at about this rate (so a 4 096-point frame is 2 s).
    static let humRateHz = 2_000
    /// A mains line may sit this far off nominal: 1 % (a tape's speed
    /// error), at least 1 Hz.
    static let humTolerance = 0.01
    /// Frames needed before the quietest and loudest tenths mean anything.
    static let minNoiseFrames = 20

    let sampleRate: Double
    let binHz: Double
    let silenceDB: Double
    let programmeDB: Double
    let loudDB: Double
    let garbageFlatness: Double
    let garbageHighFraction: Double
    let garbageMinFrames: Int
    let lowBin: Int
    let highBin: Int
    let flatFirstBin: Int
    let flatGroups: Int
    let noisePercentile: Double
    let noiseMinFlatness: Double
    /// "Negligible" as a share of the total energy.
    let negligibleShare: Double
    let humLineMinDB: Double
    let humHarmonicMinDB: Double
    let humMinPresence: Double
    /// Input samples per hum sample, and the low-pass run before dropping them.
    let decimation: Int
    let filter: [Float]
    let humBinHz: Double
    /// Empty: hum cannot be searched at this sample rate.
    let humLines: [HumLine]
    /// Hum bins kept (0 … just past 400 Hz).
    let humBins: Int

    init(sampleRate: Int, policy: SoundGradePolicy) {
        let rate = Double(sampleRate)
        self.sampleRate = rate
        binHz = rate / Double(Self.frame)
        silenceDB = policy.digitalSilenceDBFS
        programmeDB = policy.programmeFloorDBFS
        loudDB = policy.garbageLoudDBFS
        garbageFlatness = policy.garbageFlatness
        garbageHighFraction = policy.garbageHighBandFraction
        garbageMinFrames = max(1, Int((policy.garbageMinRunSeconds * rate / Double(Self.hop)).rounded(.up)))
        lowBin = Self.clampedBin(20 / binHz, upTo: Self.bins - 1, atLeast: 1)
        highBin = Self.clampedBin(policy.garbageHighBandHz / binHz, upTo: Self.bins)
        let top = min(Self.flatnessBandHz.upperBound, 0.9 * rate / 2)
        flatFirstBin = Self.clampedBin(Self.flatnessBandHz.lowerBound / binHz, upTo: Self.bins)
        flatGroups = max(0, (Self.clampedBin(top / binHz, upTo: Self.bins) - flatFirstBin) / Self.groupSize)
        noisePercentile = min(max(policy.noisePercentile, 0.001), 0.5)
        noiseMinFlatness = policy.noiseMinFlatness
        negligibleShare = pow(10, -abs(policy.bandwidthNegligibleDB) / 10)
        humLineMinDB = policy.humLineMinDB
        humHarmonicMinDB = policy.humHarmonicMinDB
        humMinPresence = policy.humMinPresence
        decimation = max(1, sampleRate / Self.humRateHz)
        filter = Self.lowPass(decimation: decimation)
        humBinHz = rate / Double(decimation) / Double(Self.frame)
        humBins = Self.clampedBin(Self.humTopHz / humBinHz, upTo: Self.bins)
        humLines = Self.lines(binHz: humBinHz, bins: humBins)
    }

    /// ceil(x) as a bin index inside 0…limit (x may be huge or not finite).
    private static func clampedBin(_ x: Double, upTo limit: Int, atLeast floor: Int = 0) -> Int {
        guard x.isFinite else { return limit }
        return Int(min(max(x.rounded(.up), Double(floor)), Double(limit)))
    }

    /// A Hann-windowed sinc cutting at the decimated Nyquist, unity gain at
    /// DC: flat to past 400 Hz, down 44 dB or more where anything would
    /// alias back under 400 Hz. 12 taps per output sample.
    private static func lowPass(decimation d: Int) -> [Float] {
        guard d > 1 else { return [1] }
        let taps = 12 * d + 1
        let mid = Double(taps - 1) / 2
        let cutoff = 0.5 / Double(d)   // cycles per input sample
        var h = (0..<taps).map { i -> Double in
            let t = Double(i) - mid
            let sinc = t == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * t) / (.pi * t)
            return sinc * 0.5 * (1 - cos(2 * .pi * Double(i) / Double(taps - 1)))
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        return h.map(Float.init)
    }

    /// Both families' six lines with their neighbour bands: the line may be
    /// 1 % (≥ 1 Hz) off nominal; the neighbours are the 3 Hz either side,
    /// starting 1 Hz clear of the line's band (a Hann main lobe is ±2 bins).
    /// Empty when the bins do not reach (a sample rate under ~1 kHz).
    private static func lines(binHz: Double, bins: Int) -> [HumLine] {
        func bin(_ hz: Double) -> Int { Int((hz / binHz).rounded()) }
        var out: [HumLine] = []
        for (family, mains) in mainsHz.enumerated() {
            for harmonic in 1...6 {
                let f = Double(mains * harmonic)
                let tolerance = max(1, humTolerance * f)
                let line = bin(f - tolerance)...bin(f + tolerance)
                let lower = bin(f - tolerance - 4)...bin(f - tolerance - 1)
                let upper = bin(f + tolerance + 1)...bin(f + tolerance + 4)
                guard lower.lowerBound >= 1, upper.upperBound < bins, lower.upperBound < line.lowerBound,
                      upper.lowerBound > line.upperBound else { return [] }
                out.append(HumLine(family: family, harmonic: harmonic, line: line, lower: lower, upper: upper))
            }
        }
        return out
    }
}

// MARK: - The FFT and its scratch

/// One 4 096-point real FFT plan with the buffers every channel shares.
final class SpectrumFFT {
    private static let log2n = vDSP_Length(12)
    private let setup: FFTSetup
    private let window = Block<Float>(count: SpectrumPlan.frame)
    private let windowed = Block<Float>(count: SpectrumPlan.frame)
    private let real = Block<Float>(count: SpectrumPlan.bins)
    private let imaginary = Block<Float>(count: SpectrumPlan.bins)
    private let groups = Block<Float>(count: SpectrumPlan.bins / SpectrumPlan.groupSize)
    private let logs = Block<Float>(count: SpectrumPlan.bins / SpectrumPlan.groupSize)
    private let ones = Block<Float>(count: SpectrumPlan.groupSize)
    /// |X|² per bin of the last transform, in vDSP's scale (2× the textbook DFT).
    let power = Block<Float>(count: SpectrumPlan.bins)
    /// Double scratch, one value per bin.
    let doubles = Block<Double>(count: SpectrumPlan.bins)
    let doubleLogs = Block<Double>(count: SpectrumPlan.bins)
    /// The decimator's output for one hop.
    let decimated = Block<Float>(count: SpectrumPlan.hop + 2)

    init(plan: SpectrumPlan) {
        // 4 096 is a power of two and the radix is supported: this cannot fail
        // short of no memory at all (≈ C++: a throwing `new` would too).
        guard let made = vDSP_create_fftsetup(Self.log2n, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("vDSP could not make a 4096-point FFT plan")
        }
        setup = made
        vDSP_hann_window(window.pointer, vDSP_Length(SpectrumPlan.frame), Int32(vDSP_HANN_DENORM))
        ones.pointer.update(repeating: 1, count: ones.count)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    var stateBytes: Int {
        window.bytes + windowed.bytes + real.bytes + imaginary.bytes + groups.bytes + logs.bytes + ones.bytes
            + power.bytes + doubles.bytes + doubleLogs.bytes + decimated.bytes
    }

    /// Hann window, forward FFT, |X|² into `power`.
    func transform(_ frame: UnsafePointer<Float>) {
        let n = vDSP_Length(SpectrumPlan.frame), half = vDSP_Length(SpectrumPlan.bins)
        vDSP_vmul(frame, 1, window.pointer, 1, windowed.pointer, 1, n)
        var split = DSPSplitComplex(realp: real.pointer, imagp: imaginary.pointer)
        windowed.pointer.withMemoryRebound(to: DSPComplex.self, capacity: SpectrumPlan.bins) {
            vDSP_ctoz($0, 2, &split, 1, half)
        }
        vDSP_fft_zrip(setup, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
        imaginary.pointer[0] = 0   // the packed format keeps the Nyquist term here
        vDSP_zvmags(&split, 1, power.pointer, 1, half)
    }

    /// The shape of the last transform: flatness (0…1) of the 300 Hz–4 kHz
    /// band in 16-bin groups, and the share of the energy above the high
    /// band's edge. A band holding almost none of the frame's energy reads 0.
    func shape(_ plan: SpectrumPlan) -> (flatness: Double, highFraction: Double) {
        var all: Float = 0
        vDSP_sve(power.pointer, 1, &all, vDSP_Length(SpectrumPlan.bins))
        guard all > 0, all.isFinite else { return (0, 0) }
        return (flatness(plan, all: all), highFraction(plan, all: all))
    }

    private func highFraction(_ plan: SpectrumPlan, all: Float) -> Double {
        guard plan.highBin < SpectrumPlan.bins else { return 0 }
        var body: Float = 0, high: Float = 0
        vDSP_sve(power.pointer + plan.lowBin, 1, &body, vDSP_Length(SpectrumPlan.bins - plan.lowBin))
        vDSP_sve(power.pointer + plan.highBin, 1, &high, vDSP_Length(SpectrumPlan.bins - plan.highBin))
        guard body >= SpectrumPlan.minBandShare * all else { return 0 }
        return Double(min(1, high / body))
    }

    private func flatness(_ plan: SpectrumPlan, all: Float) -> Double {
        let count = plan.flatGroups
        guard count >= 2 else { return 0 }
        // Sum each group of 16 bins: a boxcar "filter" stepped by its own length.
        vDSP_desamp(power.pointer + plan.flatFirstBin, vDSP_Stride(SpectrumPlan.groupSize), ones.pointer,
                    groups.pointer, vDSP_Length(count), vDSP_Length(SpectrumPlan.groupSize))
        var band: Float = 0
        vDSP_sve(groups.pointer, 1, &band, vDSP_Length(count))
        guard band >= SpectrumPlan.minBandShare * all else { return 0 }
        var tiny = band * 1e-12   // keeps log() off zero without moving a real value
        vDSP_vsadd(groups.pointer, 1, &tiny, groups.pointer, 1, vDSP_Length(count))
        var n = Int32(count)
        vvlogf(logs.pointer, groups.pointer, &n)
        var meanLog: Float = 0
        vDSP_meanv(logs.pointer, 1, &meanLog, vDSP_Length(count))
        let arithmetic = Double(band) / Double(count) + Double(tiny)
        return min(1, max(0, exp(Double(meanLog)) / arithmetic))
    }
}

// MARK: - Small trackers (plain values)

/// Frame levels in fixed 0.25 dB bins from −100 to 0 dBFS, with each bin's
/// summed level and flatness: percentiles with no sorting, the same answer
/// every run (≈ C++: three fixed arrays).
struct LevelHistogram {
    static let bottom = -100.0
    static let perDB = 4.0
    static let bins = 400

    private(set) var total = 0
    private var counts = [Int](repeating: 0, count: bins)
    private var levelSums = [Double](repeating: 0, count: bins)
    private var flatSums = [Double](repeating: 0, count: bins)

    mutating func add(level: Double, flatness: Double) {
        let index = min(Self.bins - 1, max(0, Int((level - Self.bottom) * Self.perDB)))
        counts[index] += 1
        levelSums[index] += level
        flatSums[index] += flatness
        total += 1
    }

    /// Mean level and flatness of the quietest (or loudest) `fraction` of frames.
    func mean(of fraction: Double, loudest: Bool) -> (level: Double, flatness: Double)? {
        guard total >= SpectrumPlan.minNoiseFrames else { return nil }
        let wanted = max(1, (Double(total) * fraction).rounded())
        var need = wanted, level = 0.0, flatness = 0.0
        for step in 0..<Self.bins where need > 0 {
            let i = loudest ? Self.bins - 1 - step : step
            guard counts[i] > 0 else { continue }
            let share = min(need, Double(counts[i])) / Double(counts[i])   // part of a bin, pro rata
            level += levelSums[i] * share
            flatness += flatSums[i] * share
            need -= min(need, Double(counts[i]))
        }
        return (level / wanted, flatness / wanted)
    }

    var stateBytes: Int { Self.bins * (MemoryLayout<Int>.stride + 2 * MemoryLayout<Double>.stride) }
}

/// Runs of garbage frames. A run shorter than the minimum is a transient
/// and is not counted at all.
struct GarbageRuns {
    static let kept = 5
    private var runStart = 0
    private var runLength = 0
    private(set) var totalFrames = 0
    private(set) var longestFrames = 0
    private(set) var longestStart = 0
    private(set) var runs = 0
    private(set) var firstStarts: [Int] = []

    mutating func observe(garbage: Bool, frame: Int, minFrames: Int) {
        guard garbage else { return close(minFrames: minFrames) }
        if runLength == 0 { runStart = frame }
        runLength += 1
    }

    /// Ends the open run (also at the end of the stream).
    mutating func close(minFrames: Int) {
        defer { runLength = 0 }
        guard runLength >= minFrames else { return }
        totalFrames += runLength
        runs += 1
        if firstStarts.count < Self.kept { firstStarts.append(runStart) }
        if runLength > longestFrames {
            longestFrames = runLength
            longestStart = runStart
        }
    }
}

/// What one family's lines came to.
struct HumEstimate {
    var mainsHz: Int
    var lineDB: Double
    var levelDBFS: Double
    var harmonics: Int
    var presentFraction: Double
    /// Sum of the standing harmonics' dB over neighbours: picks the family.
    var score: Double
}

/// Mains hum on one channel: the low-passed, decimated stream in 2-second
/// frames; per bin, the running sum of log power (→ the geometric mean).
final class HumTracker {
    private static let ceilingDB = 120.0
    private static let tiny = 1e-30

    private let carry: Block<Float>
    private var carried = 0
    private let frame = Block<Float>(count: SpectrumPlan.frame)
    private var filled = 0
    private let logSums: Block<Double>
    private var frames = 0
    /// Frames in which each family's fundamental or 2nd harmonic showed.
    private var present = [0, 0]

    init(plan: SpectrumPlan) {
        carry = Block(count: plan.filter.count + SpectrumPlan.hop + plan.decimation)
        logSums = Block(count: plan.humBins)
    }

    var stateBytes: Int { carry.bytes + frame.bytes + logSums.bytes }

    func consume(hop: UnsafePointer<Float>, plan: SpectrumPlan, fft: SpectrumFFT) {
        guard !plan.humLines.isEmpty else { return }
        let produced = decimate(hop, plan: plan, into: fft.decimated.pointer)
        var taken = 0
        while taken < produced {
            let n = min(produced - taken, SpectrumPlan.frame - filled)
            (frame.pointer + filled).update(from: fft.decimated.pointer + taken, count: n)
            filled += n
            taken += n
            guard filled == SpectrumPlan.frame else { continue }
            analyse(plan: plan, fft: fft)
            frame.pointer.update(from: frame.pointer + SpectrumPlan.hop, count: SpectrumPlan.hop)   // slide by half
            filled = SpectrumPlan.hop
        }
    }

    /// Low-pass and drop samples; what the filter has not reached yet waits
    /// in `carry` for the next hop. Returns how many samples came out.
    private func decimate(_ hop: UnsafePointer<Float>, plan: SpectrumPlan, into out: UnsafeMutablePointer<Float>) -> Int {
        let taps = plan.filter.count, d = plan.decimation
        (carry.pointer + carried).update(from: hop, count: SpectrumPlan.hop)
        carried += SpectrumPlan.hop
        guard carried >= taps else { return 0 }
        let produced = (carried - taps) / d + 1
        vDSP_desamp(carry.pointer, vDSP_Stride(d), plan.filter, out, vDSP_Length(produced), vDSP_Length(taps))
        let used = produced * d
        carry.pointer.update(from: carry.pointer + used, count: carried - used)   // overlap-safe (≈ memmove)
        carried -= used
        return produced
    }

    private func analyse(plan: SpectrumPlan, fft: SpectrumFFT) {
        var meanSquare: Float = 0
        vDSP_measqv(frame.pointer, 1, &meanSquare, vDSP_Length(SpectrumPlan.frame))
        guard meanSquare > 1e-10 else { return }   // under −100 dBFS: silence carries no hum evidence
        fft.transform(frame.pointer)
        let bins = vDSP_Length(plan.humBins)
        vDSP_vspdp(fft.power.pointer, 1, fft.doubles.pointer, 1, bins)
        for family in 0..<SpectrumPlan.mainsHz.count where shows(family: family, in: fft.doubles.pointer, plan: plan) {
            present[family] += 1
        }
        var tiny = Self.tiny
        vDSP_vsaddD(fft.doubles.pointer, 1, &tiny, fft.doubles.pointer, 1, bins)
        var n = Int32(plan.humBins)
        vvlog(fft.doubleLogs.pointer, fft.doubles.pointer, &n)
        vDSP_vaddD(fft.doubleLogs.pointer, 1, logSums.pointer, 1, logSums.pointer, 1, bins)
        frames += 1
    }

    /// In this one frame, does the family's fundamental or 2nd harmonic stand?
    private func shows(family: Int, in power: UnsafePointer<Double>, plan: SpectrumPlan) -> Bool {
        plan.humLines.contains { line in
            line.family == family && line.harmonic <= 2 && Self.over(power, line).dB >= plan.humHarmonicMinDB
        }
    }

    /// The line's strongest bin against the mean of its neighbour bands, dB.
    private static func over(_ power: UnsafePointer<Double>, _ line: HumLine) -> (dB: Double, peakBin: Int) {
        var peak = 0.0
        var index = vDSP_Length(0)
        vDSP_maxviD(power + line.line.lowerBound, 1, &peak, &index, vDSP_Length(line.line.count))
        var below = 0.0, above = 0.0
        vDSP_sveD(power + line.lower.lowerBound, 1, &below, vDSP_Length(line.lower.count))
        vDSP_sveD(power + line.upper.lowerBound, 1, &above, vDSP_Length(line.upper.count))
        let side = (below + above) / Double(line.lower.count + line.upper.count)
        let dB = 10 * log10((peak + tiny) / (side + tiny))
        return (min(ceilingDB, dB), line.line.lowerBound + Int(index))
    }

    /// The better family, nil when neither has a standing fundamental or
    /// 2nd harmonic (or nothing was heard).
    func estimate(plan: SpectrumPlan) -> HumEstimate? {
        guard frames > 0 else { return nil }
        // exp(mean log power) per bin: the geometric mean over the frames.
        var n = Int32(plan.humBins)
        var scale = 1 / Double(frames)
        let geometric = Block<Double>(count: plan.humBins)
        vDSP_vsmulD(logSums.pointer, 1, &scale, geometric.pointer, 1, vDSP_Length(plan.humBins))
        vvexp(geometric.pointer, geometric.pointer, &n)
        let families = (0..<SpectrumPlan.mainsHz.count).compactMap { family in
            self.family(family, geometric: geometric.pointer, plan: plan)
        }
        return families.max { $0.score < $1.score }
    }

    private func family(_ family: Int, geometric: UnsafePointer<Double>, plan: SpectrumPlan) -> HumEstimate? {
        var score = 0.0, best = 0.0, power = 0.0, standing = 0, low = false
        for line in plan.humLines where line.family == family {
            let (dB, peak) = Self.over(geometric, line)
            guard dB >= plan.humHarmonicMinDB else { continue }
            standing += 1
            score += dB
            best = max(best, dB)
            low = low || line.harmonic <= 2
            power += Self.linePower(geometric, peakBin: peak, bins: plan.humBins)
        }
        guard low else { return nil }
        return HumEstimate(mainsHz: SpectrumPlan.mainsHz[family], lineDB: best, levelDBFS: SoundDB.fromPower(power),
                           harmonics: standing, presentFraction: Double(present[family]) / Double(frames), score: score)
    }

    /// A sine's mean square from its Hann main lobe (the peak bin ± 2):
    /// Σ|X|² = 0.75·N²·(A²/2) in vDSP's scale, whatever the bin offset.
    private static func linePower(_ power: UnsafePointer<Double>, peakBin: Int, bins: Int) -> Double {
        let first = max(0, peakBin - 2), last = min(bins - 1, peakBin + 2)
        var sum = 0.0
        vDSP_sveD(power + first, 1, &sum, vDSP_Length(last - first + 1))
        return sum / (0.75 * Double(SpectrumPlan.frame) * Double(SpectrumPlan.frame))
    }
}

// MARK: - One channel

/// One channel's facts at the end of the stream.
struct ChannelSummary {
    var level: SoundChannelLevel
    var hum: SoundHum?
    var noise: SoundNoiseFloor?
    var garbage: SoundGarbage
    var bandwidth: SoundBandwidth?
}

/// Everything tracked for one channel.
final class ChannelSpectrum {
    private let frame = Block<Float>(count: SpectrumPlan.frame)
    private var hopsSeen = 0
    private var sumSquares = 0.0
    private var samples = 0
    private var peak: Float = 0
    private var histogram = LevelHistogram()
    private var soundingFrames = 0
    private var soundingPower = 0.0
    /// Summed power spectrum of the sounding frames.
    private let spectrumSum = Block<Double>(count: SpectrumPlan.bins)
    private var garbage = GarbageRuns()
    private let hum: HumTracker

    init(plan: SpectrumPlan) { hum = HumTracker(plan: plan) }

    var stateBytes: Int {
        frame.bytes + spectrumSum.bytes + histogram.stateBytes + hum.stateBytes
            + GarbageRuns.kept * MemoryLayout<Int>.stride
    }

    /// One hop of this channel's samples. A hop holding NaN or infinity is
    /// zeroed first: it reads as silence instead of poisoning every sum.
    /// Returns whether the frame it closed was at or above the programme floor.
    func consume(hop: UnsafeMutablePointer<Float>, plan: SpectrumPlan, fft: SpectrumFFT) -> Bool {
        let n = vDSP_Length(SpectrumPlan.hop)
        var squares: Float = 0
        vDSP_svesq(hop, 1, &squares, n)
        if !squares.isFinite {
            vDSP_vclr(hop, 1, n)
            squares = 0
        }
        var top: Float = 0
        vDSP_maxmgv(hop, 1, &top, n)
        sumSquares += Double(squares)
        samples += SpectrumPlan.hop
        peak = max(peak, top)

        frame.pointer.update(from: frame.pointer + SpectrumPlan.hop, count: SpectrumPlan.hop)
        (frame.pointer + SpectrumPlan.hop).update(from: hop, count: SpectrumPlan.hop)
        hopsSeen += 1
        hum.consume(hop: hop, plan: plan, fft: fft)
        return hopsSeen >= 2 ? analyse(frameIndex: hopsSeen - 2, plan: plan, fft: fft) : false
    }

    private func analyse(frameIndex: Int, plan: SpectrumPlan, fft: SpectrumFFT) -> Bool {
        var meanSquare: Float = 0
        vDSP_measqv(frame.pointer, 1, &meanSquare, vDSP_Length(SpectrumPlan.frame))
        let level = SoundDB.fromPower(Double(meanSquare))
        guard level >= plan.silenceDB else {
            garbage.observe(garbage: false, frame: frameIndex, minFrames: plan.garbageMinFrames)
            return false
        }
        fft.transform(frame.pointer)
        let shape = fft.shape(plan)
        histogram.add(level: level, flatness: shape.flatness)
        let sounding = level >= plan.programmeDB
        if sounding {
            soundingFrames += 1
            soundingPower += Double(meanSquare)
            let bins = vDSP_Length(SpectrumPlan.bins)
            vDSP_vspdp(fft.power.pointer, 1, fft.doubles.pointer, 1, bins)
            vDSP_vaddD(fft.doubles.pointer, 1, spectrumSum.pointer, 1, spectrumSum.pointer, 1, bins)
        }
        let isGarbage = level >= plan.loudDB
            && (shape.flatness >= plan.garbageFlatness || shape.highFraction >= plan.garbageHighFraction)
        garbage.observe(garbage: isGarbage, frame: frameIndex, minFrames: plan.garbageMinFrames)
        return sounding
    }

    // MARK: The end

    /// `tail`: the samples after the last whole hop — they count toward RMS
    /// and peak only. Nothing here changes the tracker.
    func summary(channel: Int, tail: UnsafePointer<Float>, tailCount: Int, plan: SpectrumPlan,
                 hopSeconds: Double) -> ChannelSummary {
        let programme = soundingFrames > 0 ? SoundDB.fromPower(soundingPower / Double(soundingFrames)) : SoundDB.floor
        return ChannelSummary(level: level(tail: tail, tailCount: tailCount),
                              hum: humFact(channel: channel, programme: programme, plan: plan),
                              noise: noiseFact(channel: channel, plan: plan),
                              garbage: garbageFact(channel: channel, plan: plan, hopSeconds: hopSeconds),
                              bandwidth: bandwidthFact(channel: channel, plan: plan))
    }

    private func level(tail: UnsafePointer<Float>, tailCount: Int) -> SoundChannelLevel {
        var squares: Float = 0, top: Float = 0
        if tailCount > 0 {
            vDSP_svesq(tail, 1, &squares, vDSP_Length(tailCount))
            vDSP_maxmgv(tail, 1, &top, vDSP_Length(tailCount))
        }
        let usable = squares.isFinite && top.isFinite
        let count = samples + (usable ? tailCount : 0)
        let total = sumSquares + (usable ? Double(squares) : 0)
        return SoundChannelLevel(rmsDBFS: count > 0 ? SoundDB.fromPower(total / Double(count)) : SoundDB.floor,
                                 peakDBFS: SoundDB.fromAmplitude(Double(max(peak, usable ? top : 0))))
    }

    private func humFact(channel: Int, programme: Double, plan: SpectrumPlan) -> SoundHum? {
        guard soundingFrames > 0, let found = hum.estimate(plan: plan) else { return nil }
        return SoundHum(channel: channel, mainsHz: found.mainsHz, lineDB: found.lineDB, levelDBFS: found.levelDBFS,
                        underProgrammeDB: max(0, programme - found.levelDBFS), harmonics: found.harmonics,
                        presentFraction: found.presentFraction)
    }

    private func noiseFact(channel: Int, plan: SpectrumPlan) -> SoundNoiseFloor? {
        guard soundingFrames > 0,
              let quiet = histogram.mean(of: plan.noisePercentile, loudest: false),
              let loud = histogram.mean(of: plan.noisePercentile, loudest: true) else { return nil }
        return SoundNoiseFloor(channel: channel, quietLevelDBFS: quiet.level, loudLevelDBFS: loud.level,
                               snrDB: loud.level - quiet.level, quietFlatness: quiet.flatness)
    }

    private func garbageFact(channel: Int, plan: SpectrumPlan, hopSeconds: Double) -> SoundGarbage {
        var runs = garbage   // a copy: closing the open run must not change the tracker
        runs.close(minFrames: plan.garbageMinFrames)
        // A frame stands for the hop at its centre: frame i covers hops i and i+1.
        func start(_ frame: Int) -> Double { (Double(frame) + 1) * hopSeconds }
        return SoundGarbage(channel: channel, totalSeconds: Double(runs.totalFrames) * hopSeconds,
                            longestSeconds: Double(runs.longestFrames) * hopSeconds,
                            longestStartSeconds: runs.runs > 0 ? start(runs.longestStart) : 0, runs: runs.runs,
                            firstStartSeconds: runs.firstStarts.map(start))
    }

    /// 99 % roll-off from the bottom, and the ceiling from the top: the
    /// highest frequency with more than a negligible share of energy above it.
    private func bandwidthFact(channel: Int, plan: SpectrumPlan) -> SoundBandwidth? {
        guard soundingFrames > 0 else { return nil }
        let first = plan.lowBin, count = SpectrumPlan.bins - plan.lowBin
        var total = 0.0
        vDSP_sveD(spectrumSum.pointer + first, 1, &total, vDSP_Length(count))
        guard total > 0, total.isFinite else { return nil }
        var rolloff = SpectrumPlan.bins - 1, ceiling = first
        var below = 0.0
        for bin in first..<SpectrumPlan.bins {
            below += spectrumSum.pointer[bin]
            if below >= 0.99 * total { rolloff = bin; break }
        }
        var above = 0.0
        for bin in stride(from: SpectrumPlan.bins - 1, through: first, by: -1) {
            above += spectrumSum.pointer[bin]
            if above >= plan.negligibleShare * total { ceiling = bin; break }
        }
        return SoundBandwidth(channel: channel, rolloff99Hz: Double(rolloff) * plan.binHz,
                              ceilingHz: Double(ceiling) * plan.binHz)
    }
}
