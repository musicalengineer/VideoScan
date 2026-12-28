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

/// Two readings of the same buffers (≈ C++: a struct of two size_t with
/// operator+). Every owner sums its buffers ONCE into this, so the two
/// readings cannot list different buffers.
///   held  — what the allocator holds for them NOW: `malloc_size` of a
///           block, an array's real capacity. A reading of the process, not
///           a formula. "Nothing grew" is judged on it, on ONE tracker
///           before and after, and so is every BOUND: it alone sees a
///           buffer given room beyond its count.
///   asked — a FORMULA: each buffer's count × stride, rounded as the
///           allocator rounds a request of that size (`malloc_good_size`).
///           The same in every process of one build (a sanitizer build
///           rounds otherwise), so TWO TRACKERS are compared on it. It is
///           arithmetic on counts, not a reading of the process: never the
///           measure of a bound.
/// held ≥ asked. Beyond a buffer's own unused capacity, they differ when
/// the allocator hands a freed block larger than the request back whole
/// instead of splitting it. libmalloc does that above 2 048 KB, for a block
/// under twice the request (measured, macOS 27.3; KB = 1 024 bytes): the
/// 2 048 KB staging array of the 32-channel worst case can hold up to
/// 2 048 KB more than it asked for. Which freed block a tracker draws
/// depends on what the process freed earlier, not on the tracker, so two
/// trackers' held bytes are two draws — comparing them made
/// `worstCaseMemory` fail on some nights with nothing changed.
struct HeapBytes: Equatable {
    var held = 0
    var asked = 0

    /// Swift allocates an array's header (isa, reference counts, count,
    /// capacity: 32 bytes on a 64-bit platform) in one piece with its
    /// elements; the header is part of the request and of neither reading.
    static let arrayHeader = 32

    static func + (a: HeapBytes, b: HeapBytes) -> HeapBytes {
        HeapBytes(held: a.held + b.held, asked: a.asked + b.asked)
    }
}

extension HeapBytes {
    /// An array's element storage: its real capacity, and what a fresh
    /// request for `count` elements comes to (whole elements, as capacity is).
    init<Element>(array: [Element]) {
        let stride = MemoryLayout<Element>.stride
        let fresh = malloc_good_size(array.count * stride + Self.arrayHeader) - Self.arrayHeader
        self.init(held: array.capacity * stride, asked: array.isEmpty ? 0 : max(fresh, 0) / stride * stride)
    }
}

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

    /// What the allocator really holds for this block (at least count × stride).
    var bytes: Int { malloc_size(pointer) }

    var heap: HeapBytes {
        HeapBytes(held: bytes, asked: malloc_good_size(count * MemoryLayout<Element>.stride))
    }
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

/// Everything fixed for one stream: frame size, bin positions and thresholds.
struct SpectrumPlan {
    /// A level / flatness frame is sized by TIME, not by samples: the power
    /// of two nearest this long at the stream's rate (4 096 samples at 44.1
    /// and 48 kHz, 512 at 8 kHz, 8 192 at 96 kHz — 64 to 93 ms), hopped by
    /// half. "The quietest tenth of frames" is then the same thing at every
    /// rate: a 4 096-sample frame at 8 kHz is half a second long and never
    /// fits inside a pause in speech, so the same sound read 16 dB noisier
    /// there than at 48 kHz (review R2).
    static let frameSeconds = 0.085
    /// log2 of the smallest and largest frame: 64 samples (a rate so low
    /// there is nothing to resolve) to 32 768 (384 kHz; above that a frame
    /// is shorter in time, which bounds the memory — see SoundSpectrum.swift).
    static let frameLog2Range = 6...15
    /// The hum search has its own frame: 4 096 points at about 2 kHz (2 s).
    static let humLog2 = 12
    static let humFrame = 1 << humLog2
    static let humHop = humFrame / 2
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
    /// The flatness band stops where the sound stops: groups at the TOP of
    /// the band holding less than this share of the band's mean group
    /// (−50 dB: a filter's stopband, not a quiet formant) are left out.
    /// Without it the answer depended on how much of 300 Hz–4 kHz lay above
    /// the source's own ceiling: hiss on a sound cut at 3.5 kHz read 0.94
    /// flat at 8 kHz (band top 3.6 kHz) and 0.36 at 44.1 kHz (review R2).
    static let emptyGroupShare: Float = 1e-5
    static let mainsHz = [50, 60]
    /// The hum search stops at the 6th harmonic of 60 Hz.
    static let humTopHz = 400.0
    /// Hum is searched at about this rate (so its 4 096-point frame is 2 s).
    static let humRateHz = 2_000
    /// A mains line may sit this far off nominal: 1 % (a tape's speed
    /// error), at least 1 Hz.
    static let humTolerance = 0.01
    /// Frames needed before the quietest and loudest tenths mean anything.
    static let minNoiseFrames = 20

    let sampleRate: Double
    /// log2 of the level frame's length.
    let frameLog2: Int
    /// Samples per level frame (the FFT size), between frames, and bins.
    let frame: Int
    let hop: Int
    let bins: Int
    let binHz: Double
    let silenceDB: Double
    let programmeDB: Double
    let loudDB: Double
    let garbageOverMedianDB: Double
    let garbageFullScaleDB: Double
    let garbageFlatness: Double
    let garbageHighFraction: Double
    let garbageMinFrames: Int
    let lowBin: Int
    let highBin: Int
    let flatFirstBin: Int
    let flatGroups: Int
    let noisePercentile: Double
    let noiseMinFlatness: Double
    let noiseMaxLoudFlatness: Double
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
        frameLog2 = Self.frameLog2(sampleRate: sampleRate)
        let frame = 1 << frameLog2, hop = frame / 2, bins = frame / 2
        self.frame = frame
        self.hop = hop
        self.bins = bins
        binHz = rate / Double(frame)
        silenceDB = policy.digitalSilenceDBFS
        programmeDB = policy.programmeFloorDBFS
        loudDB = policy.garbageLoudDBFS
        garbageOverMedianDB = policy.garbageOverMedianDB
        garbageFullScaleDB = policy.garbageFullScaleDBFS
        garbageFlatness = policy.garbageFlatness
        garbageHighFraction = policy.garbageHighBandFraction
        // A minimum run that is not a number means nothing is called garbage (refuse, not guess).
        garbageMinFrames = SoundNumber.int((policy.garbageMinRunSeconds * rate / Double(hop)).rounded(.up),
                                           in: 1...Int(Int32.max), else: Int(Int32.max))
        lowBin = Self.clampedBin(20 / binHz, upTo: bins - 1, atLeast: 1)
        highBin = Self.clampedBin(policy.garbageHighBandHz / binHz, upTo: bins)
        let top = min(Self.flatnessBandHz.upperBound, 0.9 * rate / 2)
        flatFirstBin = Self.clampedBin(Self.flatnessBandHz.lowerBound / binHz, upTo: bins)
        flatGroups = max(0, (Self.clampedBin(top / binHz, upTo: bins) - flatFirstBin) / Self.groupSize)
        noisePercentile = min(max(policy.noisePercentile, 0.001), 0.5)
        noiseMinFlatness = policy.noiseMinFlatness
        noiseMaxLoudFlatness = policy.noiseMaxLoudFlatness
        negligibleShare = pow(10, -abs(policy.bandwidthNegligibleDB) / 10)
        humLineMinDB = policy.humLineMinDB
        humHarmonicMinDB = policy.humHarmonicMinDB
        humMinPresence = policy.humMinPresence
        decimation = max(1, sampleRate / Self.humRateHz)
        filter = Self.lowPass(decimation: decimation)
        humBinHz = rate / Double(decimation) / Double(Self.humFrame)
        humBins = Self.clampedBin(Self.humTopHz / humBinHz, upTo: Self.humFrame / 2)
        humLines = Self.lines(binHz: humBinHz, bins: humBins)
    }

    /// log2 of the level frame for a sample rate: the power of two nearest
    /// `frameSeconds` (nearest in ratio), inside `frameLog2Range`.
    static func frameLog2(sampleRate: Int) -> Int {
        let samples = frameSeconds * Double(max(sampleRate, 1))
        let nearest = log2(samples).rounded()   // finite: samples ≥ 0.085
        return SoundNumber.int(nearest, in: frameLog2Range, else: frameLog2Range.lowerBound)
    }

    /// ceil(x) as a bin index inside 0…limit (x may be huge or not finite).
    private static func clampedBin(_ x: Double, upTo limit: Int, atLeast floor: Int = 0) -> Int {
        guard x.isFinite else { return limit }
        return SoundNumber.int(x.rounded(.up), in: min(floor, limit)...limit, else: limit)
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
        func bin(_ hz: Double) -> Int { SoundNumber.int((hz / binHz).rounded(), in: -(1 << 30)...(1 << 30), else: -1) }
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

/// One real FFT plan of 2^log2n points with the scratch buffers its users
/// share. A stream has two: one the size of its level frame (shared by
/// every channel) and one of 4 096 points for the hum search.
final class SpectrumFFT {
    private let log2n: vDSP_Length
    /// Points per transform, and bins (half of it).
    let frame: Int
    let bins: Int
    private let setup: FFTSetup
    private let window: Block<Float>
    private let windowed: Block<Float>
    private let real: Block<Float>
    private let imaginary: Block<Float>
    private let groups: Block<Float>
    private let logs: Block<Float>
    private let ones = Block<Float>(count: SpectrumPlan.groupSize)
    /// |X|² per bin of the last transform, in vDSP's scale (2× the textbook DFT).
    let power: Block<Float>
    /// Double scratch, one value per bin.
    let doubles: Block<Double>
    let doubleLogs: Block<Double>

    init(log2n: Int) {
        self.log2n = vDSP_Length(log2n)
        frame = 1 << log2n
        bins = frame / 2
        window = Block(count: frame)
        windowed = Block(count: frame)
        real = Block(count: bins)
        imaginary = Block(count: bins)
        groups = Block(count: bins / SpectrumPlan.groupSize)
        logs = Block(count: bins / SpectrumPlan.groupSize)
        power = Block(count: bins)
        doubles = Block(count: bins)
        doubleLogs = Block(count: bins)
        // A power of two inside frameLog2Range and a supported radix: this
        // cannot fail short of no memory at all (≈ C++: a throwing `new` would too).
        guard let made = vDSP_create_fftsetup(self.log2n, FFTRadix(kFFTRadix2)) else {
            preconditionFailure("vDSP could not make a \(1 << log2n)-point FFT plan")
        }
        setup = made
        vDSP_hann_window(window.pointer, vDSP_Length(frame), Int32(vDSP_HANN_DENORM))
        ones.pointer.update(repeating: 1, count: ones.count)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    var heap: HeapBytes {
        window.heap + windowed.heap + real.heap + imaginary.heap + groups.heap + logs.heap + ones.heap
            + power.heap + doubles.heap + doubleLogs.heap
    }

    /// Hann window, forward FFT, |X|² into `power`.
    func transform(_ samples: UnsafePointer<Float>) {
        let n = vDSP_Length(frame), half = vDSP_Length(bins)
        vDSP_vmul(samples, 1, window.pointer, 1, windowed.pointer, 1, n)
        var split = DSPSplitComplex(realp: real.pointer, imagp: imaginary.pointer)
        windowed.pointer.withMemoryRebound(to: DSPComplex.self, capacity: bins) {
            vDSP_ctoz($0, 2, &split, 1, half)
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        imaginary.pointer[0] = 0   // the packed format keeps the Nyquist term here
        vDSP_zvmags(&split, 1, power.pointer, 1, half)
    }

    /// The shape of the last transform: flatness (0…1) of the 300 Hz–4 kHz
    /// band in 16-bin groups, and the share of the energy above the high
    /// band's edge. A band holding almost none of the frame's energy reads 0.
    func shape(_ plan: SpectrumPlan) -> (flatness: Double, highFraction: Double) {
        var all: Float = 0
        vDSP_sve(power.pointer, 1, &all, vDSP_Length(bins))
        guard all > 0, all.isFinite else { return (0, 0) }
        return (flatness(plan, all: all), highFraction(plan, all: all))
    }

    private func highFraction(_ plan: SpectrumPlan, all: Float) -> Double {
        guard plan.highBin < bins else { return 0 }
        var body: Float = 0, high: Float = 0
        vDSP_sve(power.pointer + plan.lowBin, 1, &body, vDSP_Length(bins - plan.lowBin))
        vDSP_sve(power.pointer + plan.highBin, 1, &high, vDSP_Length(bins - plan.highBin))
        guard body >= SpectrumPlan.minBandShare * all else { return 0 }
        return Double(min(1, high / body))
    }

    /// How many of the band's groups to read: the empty ones at the top
    /// are dropped (never fewer than two are kept).
    private func occupied(_ count: Int, band: Float) -> Int {
        let empty = band / Float(count) * SpectrumPlan.emptyGroupShare
        var used = count
        while used > 2, groups.pointer[used - 1] < empty { used -= 1 }
        return used
    }

    private func flatness(_ plan: SpectrumPlan, all: Float) -> Double {
        var count = plan.flatGroups
        guard count >= 2 else { return 0 }
        // Sum each group of 16 bins: a boxcar "filter" stepped by its own length.
        vDSP_desamp(power.pointer + plan.flatFirstBin, vDSP_Stride(SpectrumPlan.groupSize), ones.pointer,
                    groups.pointer, vDSP_Length(count), vDSP_Length(SpectrumPlan.groupSize))
        var band: Float = 0
        vDSP_sve(groups.pointer, 1, &band, vDSP_Length(count))
        guard band >= SpectrumPlan.minBandShare * all else { return 0 }
        count = occupied(count, band: band)
        vDSP_sve(groups.pointer, 1, &band, vDSP_Length(count))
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
        let index = SoundNumber.int((level - Self.bottom) * Self.perDB, in: 0...(Self.bins - 1), else: 0)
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

    /// The level half the counted frames lie under (its bin's centre); nil
    /// when no frame was counted.
    var median: Double? {
        guard total > 0 else { return nil }
        var seen = 0
        for i in 0..<Self.bins {
            seen += counts[i]
            if 2 * seen >= total { return Self.bottom + (Double(i) + 0.5) / Self.perDB }
        }
        return nil
    }

    /// The three tables (they are sized once and only indexed).
    var heap: HeapBytes { HeapBytes(array: counts) + HeapBytes(array: levelSums) + HeapBytes(array: flatSums) }
}

/// The garbage runs that count, taken together.
struct GarbageSummary {
    var totalFrames = 0
    var runs = 0
    var longestFrames = 0
    var longestStart = 0
    var firstStarts: [Int] = []
}

/// Runs of garbage frames. A run shorter than the minimum is a transient
/// and is not counted at all.
///
/// Whether a run COUNTS also depends on the file's median level, which is
/// only known at the end. So each run is filed by its own mean level, in
/// 0.25 dB steps upward from the loud line (the histogram's resolution; the
/// top step is open-ended), and the end sums the steps at or over the line
/// that applies. One fixed table: 64 steps × 10 numbers, whatever the file
/// holds (≈ C++: int table[64][10]).
struct GarbageRuns {
    static let kept = 5
    static let perDB = 4.0
    /// 16 dB above the loud line: past any level a policy's bars reach.
    static let steps = 64
    /// A step's slots: frames in all, runs, the longest run and its start,
    /// how many starts are kept, then the starts.
    private static let width = 5 + kept
    private static let total = 0, runCount = 1, longest = 2, longestAt = 3, startCount = 4, starts = 5

    private var runStart = 0
    private var runLength = 0
    private var runPower = 0.0
    private var table = [Int](repeating: 0, count: steps * width)

    var heap: HeapBytes { HeapBytes(array: table) }

    /// `power`: the frame's mean square (it sets the run's level).
    mutating func observe(garbage: Bool, power: Double, frame: Int, plan: SpectrumPlan) {
        guard garbage else { return close(plan: plan) }
        if runLength == 0 {
            runStart = frame
            runPower = 0
        }
        runLength += 1
        runPower += power
    }

    /// Ends the open run (also at the end of the stream) and files it.
    mutating func close(plan: SpectrumPlan) {
        defer { runLength = 0 }
        guard runLength >= plan.garbageMinFrames else { return }
        let over = SoundDB.fromPower(runPower / Double(runLength)) - plan.loudDB
        // The top step is open-ended: a run louder than the table reaches is filed there.
        let base = min(Self.step((over * Self.perDB).rounded(.down)), Self.steps - 1) * Self.width
        table[base + Self.total] += runLength
        table[base + Self.runCount] += 1
        if table[base + Self.startCount] < Self.kept {
            table[base + Self.starts + table[base + Self.startCount]] = runStart
            table[base + Self.startCount] += 1
        }
        if runLength > table[base + Self.longest] {
            table[base + Self.longest] = runLength
            table[base + Self.longestAt] = runStart
        }
    }

    /// A count of steps as a table index: 0 … steps (steps = past the table;
    /// not a number → past the table: nothing is guessed).
    private static func step(_ value: Double) -> Int {
        SoundNumber.int(value, in: 0...steps, else: steps)
    }

    /// Every filed run whose level is at least `over` dB above the loud
    /// line. A run inside the step the line cuts through is left out (a
    /// quarter of a dB at most, on the side of not calling it garbage).
    func summary(atLeast over: Double) -> GarbageSummary {
        var out = GarbageSummary()
        var first = Self.step((over * Self.perDB).rounded(.up))
        while first < Self.steps {
            let base = first * Self.width
            out.totalFrames += table[base + Self.total]
            out.runs += table[base + Self.runCount]
            if table[base + Self.longest] > out.longestFrames {
                out.longestFrames = table[base + Self.longest]
                out.longestStart = table[base + Self.longestAt]
            }
            out.firstStarts += (0..<table[base + Self.startCount]).map { table[base + Self.starts + $0] }
            first += 1
        }
        out.firstStarts = Array(out.firstStarts.sorted().prefix(Self.kept))
        return out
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

/// What the hum search shares between channels: its own 4 096-point FFT
/// and the decimator's output for one hop.
final class HumScratch {
    let fft = SpectrumFFT(log2n: SpectrumPlan.humLog2)
    let decimated: Block<Float>

    init(plan: SpectrumPlan) { decimated = Block(count: plan.hop + 2) }

    var heap: HeapBytes { fft.heap + decimated.heap }
}

/// Mains hum on one channel: the low-passed, decimated stream in 2-second
/// frames; per bin, the running sum of log power (→ the geometric mean).
final class HumTracker {
    private static let ceilingDB = 120.0
    private static let tiny = 1e-30

    private let carry: Block<Float>
    private var carried = 0
    private let frame = Block<Float>(count: SpectrumPlan.humFrame)
    private var filled = 0
    private let logSums: Block<Double>
    private var frames = 0
    /// Frames in which each family's fundamental or 2nd harmonic showed.
    private var present = [0, 0]

    init(plan: SpectrumPlan) {
        carry = Block(count: plan.filter.count + plan.hop + plan.decimation)
        logSums = Block(count: plan.humBins)
    }

    var heap: HeapBytes { carry.heap + frame.heap + logSums.heap + HeapBytes(array: present) }

    /// One hop (plan.hop samples) of the channel at the stream's rate. The
    /// decimated stream — and so the hum result — does not depend on how
    /// long a hop is.
    func consume(hop: UnsafePointer<Float>, plan: SpectrumPlan, scratch: HumScratch) {
        guard !plan.humLines.isEmpty else { return }
        let produced = decimate(hop, plan: plan, into: scratch.decimated.pointer)
        var taken = 0
        while taken < produced {
            let n = min(produced - taken, SpectrumPlan.humFrame - filled)
            (frame.pointer + filled).update(from: scratch.decimated.pointer + taken, count: n)
            filled += n
            taken += n
            guard filled == SpectrumPlan.humFrame else { continue }
            analyse(plan: plan, fft: scratch.fft)
            frame.pointer.update(from: frame.pointer + SpectrumPlan.humHop, count: SpectrumPlan.humHop)   // slide by half
            filled = SpectrumPlan.humHop
        }
    }

    /// Low-pass and drop samples; what the filter has not reached yet waits
    /// in `carry` for the next hop. Returns how many samples came out.
    private func decimate(_ hop: UnsafePointer<Float>, plan: SpectrumPlan, into out: UnsafeMutablePointer<Float>) -> Int {
        let taps = plan.filter.count, d = plan.decimation
        (carry.pointer + carried).update(from: hop, count: plan.hop)
        carried += plan.hop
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
        vDSP_measqv(frame.pointer, 1, &meanSquare, vDSP_Length(SpectrumPlan.humFrame))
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
        return sum / (0.75 * Double(SpectrumPlan.humFrame) * Double(SpectrumPlan.humFrame))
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
    private let frame: Block<Float>
    private var hopsSeen = 0
    private var sumSquares = 0.0
    private var samples = 0
    private var peak: Float = 0
    private var histogram = LevelHistogram()
    private var soundingFrames = 0
    private var soundingPower = 0.0
    /// Summed power spectrum of the sounding frames.
    private let spectrumSum: Block<Double>
    private var garbage = GarbageRuns()
    private let hum: HumTracker

    init(plan: SpectrumPlan) {
        frame = Block(count: plan.frame)
        spectrumSum = Block(count: plan.bins)
        hum = HumTracker(plan: plan)
    }

    var heap: HeapBytes { frame.heap + spectrumSum.heap + histogram.heap + hum.heap + garbage.heap }

    /// One hop of this channel's samples. A hop holding NaN or infinity is
    /// zeroed first: it reads as silence instead of poisoning every sum.
    /// Returns whether the frame it closed was at or above the programme floor.
    func consume(hop: UnsafeMutablePointer<Float>, plan: SpectrumPlan, fft: SpectrumFFT, hum scratch: HumScratch) -> Bool {
        let n = vDSP_Length(plan.hop)
        var squares: Float = 0
        vDSP_svesq(hop, 1, &squares, n)
        if !squares.isFinite {
            vDSP_vclr(hop, 1, n)
            squares = 0
        }
        var top: Float = 0
        vDSP_maxmgv(hop, 1, &top, n)
        sumSquares += Double(squares)
        samples += plan.hop
        peak = max(peak, top)

        frame.pointer.update(from: frame.pointer + plan.hop, count: plan.hop)
        (frame.pointer + plan.hop).update(from: hop, count: plan.hop)
        hopsSeen += 1
        hum.consume(hop: hop, plan: plan, scratch: scratch)
        return hopsSeen >= 2 ? analyse(frameIndex: hopsSeen - 2, plan: plan, fft: fft) : false
    }

    private func analyse(frameIndex: Int, plan: SpectrumPlan, fft: SpectrumFFT) -> Bool {
        var meanSquare: Float = 0
        vDSP_measqv(frame.pointer, 1, &meanSquare, vDSP_Length(plan.frame))
        let level = SoundDB.fromPower(Double(meanSquare))
        guard level >= plan.silenceDB else {
            garbage.observe(garbage: false, power: 0, frame: frameIndex, plan: plan)
            return false
        }
        fft.transform(frame.pointer)
        let shape = fft.shape(plan)
        histogram.add(level: level, flatness: shape.flatness)
        let sounding = level >= plan.programmeDB
        if sounding {
            soundingFrames += 1
            soundingPower += Double(meanSquare)
            let bins = vDSP_Length(plan.bins)
            vDSP_vspdp(fft.power.pointer, 1, fft.doubles.pointer, 1, bins)
            vDSP_vaddD(fft.doubles.pointer, 1, spectrumSum.pointer, 1, spectrumSum.pointer, 1, bins)
        }
        let isGarbage = level >= plan.loudDB
            && (shape.flatness >= plan.garbageFlatness || shape.highFraction >= plan.garbageHighFraction)
        garbage.observe(garbage: isGarbage, power: Double(meanSquare), frame: frameIndex, plan: plan)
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
                               snrDB: loud.level - quiet.level, quietFlatness: quiet.flatness,
                               loudFlatness: loud.flatness)
    }

    /// The runs that stand out of the file: at least `garbageOverMedianDB`
    /// over the median frame level, or at the near-full-scale line —
    /// whichever is lower. (Steady loud noise is its own median: it is
    /// programme, not garbage, until it sits at full scale.)
    private func garbageFact(channel: Int, plan: SpectrumPlan, hopSeconds: Double) -> SoundGarbage {
        var filed = garbage   // a copy: closing the open run must not change the tracker
        filed.close(plan: plan)
        let line = min(plan.garbageFullScaleDB, (histogram.median ?? .infinity) + plan.garbageOverMedianDB)
        let runs = filed.summary(atLeast: line - plan.loudDB)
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
        let first = plan.lowBin, count = plan.bins - plan.lowBin
        var total = 0.0
        vDSP_sveD(spectrumSum.pointer + first, 1, &total, vDSP_Length(count))
        guard total > 0, total.isFinite else { return nil }
        var rolloff = plan.bins - 1, ceiling = first
        var below = 0.0
        for bin in first..<plan.bins {
            below += spectrumSum.pointer[bin]
            if below >= 0.99 * total { rolloff = bin; break }
        }
        var above = 0.0
        for bin in stride(from: plan.bins - 1, through: first, by: -1) {
            above += spectrumSum.pointer[bin]
            if above >= plan.negligibleShare * total { ceiling = bin; break }
        }
        return SoundBandwidth(channel: channel, rolloff99Hz: Double(rolloff) * plan.binHz,
                              ceilingHz: Double(ceiling) * plan.binHz)
    }
}
