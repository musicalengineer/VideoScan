// SoundSpectrum.swift (VideoScanCore)
// ONE SENTENCE: the spectrum trackers that ride one streamed decode of a
// file's sound — feed PCM in chunks of any size, read hum, noise floor,
// garbage and bandwidth at the end.
//
// Design: docs/design/issues.md §SG-2 (what each tracker is for), §11
// (performance). Pure: no ffmpeg, no file, no catalog. Stage 2 feeds it from
// the app's one sound decode (SoundContinuityAnalyzer's s32le pipe chunks →
// `feed(interleavedS32:)`).
//
// HOW IT WORKS
//   * Every channel is read on its own (never summed: an inverted pair would
//     cancel). A frame is sized by TIME — the power of two nearest 85 ms at
//     the stream's rate: 4 096 samples at 44.1 and 48 kHz, 512 at 8 kHz,
//     8 192 at 96 kHz — so the same sound gives the same answer at every
//     sample rate (review R2). Samples are staged into hops of half a
//     frame; every hop closes one frame (Hann window, 50 % overlap, vDSP
//     real FFT). Frames sit at fixed sample positions, so the result does
//     not depend on how the caller chunked the input.
//   * Per frame: level (RMS), spectral flatness in 300 Hz–4 kHz, share of
//     energy above 8 kHz. A frame under the digital-silence floor is not
//     transformed at all.
//       - NOISE FLOOR: a fixed-bin histogram of frame levels (0.25 dB bins)
//         with each bin's summed flatness beside it gives the mean level of
//         the quietest and loudest 10 % and the flatness of the quiet ones —
//         deterministic percentiles with no sorting and no growing list.
//         A noise floor needs a programme above it, so the LOUD frames'
//         flatness is kept too: steady broadband sound (rain, surf) is
//         noise top to bottom and is not a noise-floor fault (review R1).
//       - GARBAGE: frames that are loud AND (flat OR top-heavy), in runs —
//         kept only when the run stands out of the file (well over its
//         median frame level) or sits near full scale, which is judged at
//         the end, when the median is known: the runs are filed by level
//         in a fixed table, so nothing grows.
//       - BANDWIDTH: the mean power spectrum of the sounding frames.
//   * HUM needs finer bins than an 85 ms frame gives (11.7 Hz: 50 and 60 Hz
//     would share a bin). So each channel is also low-passed and decimated
//     to about 2 kHz (vDSP_desamp, windowed sinc) and transformed in
//     4 096-point frames there — sized by time too: 2 s windows, 0.5 Hz
//     bins, on an FFT plan of its own. Per bin the
//     GEOMETRIC mean over frames is kept (the mean of the log), so loud
//     programme passing through a bin does not hide a steady line and a
//     bass note that comes and goes does not make one.
//
// MEMORY (independent of the file's length — the tests `boundedState` and
// `worstCaseMemory` hold it, reading the allocator, not a formula). With
// F = the frame's samples: per channel 10·F bytes (half a frame of staging,
// one frame, the mean spectrum) plus the decimator's carry (≈ 2·F bytes),
// one hum frame and the hum log sums (≈ 23 KB), the level histogram
// (≈ 10 KB) and the garbage table (5 KB); shared scratch ≈ 23·F bytes plus
// the hum FFT's (≈ 100 KB) and the three conversion buffers (96 KB).
// Measured — what the allocator sets aside for the requests (`askedBytes`),
// the same in every process:
//   48 kHz (F = 4 096): 91 KB a channel + 285 KB shared; stereo 466 KB;
//                       the 32-channel cap 3.2 MB.
//   WORST CASE, 384 kHz (F = 32 768, the largest frame): 439 KB a channel
//                       + 1 MB shared; 32 channels 15 053 KB (14.7 MB).
//                       The tests hold it under 18 MB.
//   Above 384 kHz the frame gets no longer; only the decimator's carry
//   follows the rate (13 floats a channel per 2 kHz): 768 kHz is 16 KB a
//   channel more, 15 565 KB (15.2 MB) for 32 channels.
// What the process HOLDS (`stateBytes`) can be more, by the allocator's
// doing: above 2 MB libmalloc may hand a larger freed block back whole, and
// the 32-channel worst case's staging array (2 MB) is such a request — seen
// up to +1.7 MB. (The "16.4 MB" this comment gave until 2026-12-28 was that:
// 14.7 + 1.7, measured beside other tests.) See `HeapBytes`.
// Nothing is buffered beyond one frame.
//
// A class, not a struct: it owns an FFT plan that must be destroyed once
// (≈ a C++ object with a destructor; do not copy it, do not share it across
// threads — the caller serialises, as SoundContinuityTally does with a lock).
//
// Changing how anything here is measured changes stored grades: bump
// `SoundGradeReport.currentAnalyzerVersion`.

import Accelerate
import Foundation

public final class SoundSpectrum {
    /// More channels than this are ignored (the continuity pass's own cap).
    public static let maxChannels = 32

    /// Samples per frame (the FFT size) at a sample rate: the power of two
    /// nearest 85 ms — 4 096 at 44.1 and 48 kHz, 512 at 8 kHz, 8 192 at 96 kHz.
    public static func frameSize(sampleRate: Int) -> Int { 1 << SpectrumPlan.frameLog2(sampleRate: sampleRate) }

    /// Samples per frame and between frames (half a frame) for this stream.
    public let frameSize: Int
    public let hopSize: Int

    /// The channels analysed: the stream's first 32 at most.
    public let channelCount: Int
    /// The channels the stream HOLDS: what an interleaved frame is stepped
    /// by. Past 32 they differ — the extra channels are skipped, never read
    /// as if they were the next frame's first ones.
    public let streamChannels: Int
    public let sampleRate: Int

    private let plan: SpectrumPlan
    private let fft: SpectrumFFT
    private let humScratch: HumScratch
    private var channels: [ChannelSpectrum]
    /// One hop per channel, planar: channel c at [c·hop ..< (c+1)·hop].
    private var staging: [Float]
    /// Frames (one sample per channel) staged so far in the open hop.
    private var staged = 0
    /// The channel the next interleaved sample belongs to (a chunk may end mid-frame).
    private var phase = 0
    private var hops = 0
    private var soundingFrames = 0
    private var converted: [Float]
    /// Aligned home for raw s32le bytes on their way to `converted`.
    private var integers: [Int32]

    /// `channels` is what the stream holds (at least 1); the first 32 are
    /// analysed. `sampleRate` is clamped to ≥ 1; the policy supplies the
    /// floors and the garbage and hum thresholds.
    public init(channels: Int, sampleRate: Int, policy: SoundGradePolicy = .default) {
        streamChannels = max(channels, 1)
        channelCount = min(streamChannels, Self.maxChannels)
        self.sampleRate = max(sampleRate, 1)
        let plan = SpectrumPlan(sampleRate: self.sampleRate, policy: policy)
        self.plan = plan
        frameSize = plan.frame
        hopSize = plan.hop
        fft = SpectrumFFT(log2n: plan.frameLog2)
        humScratch = HumScratch(plan: plan)
        self.channels = (0..<channelCount).map { _ in ChannelSpectrum(plan: plan) }
        staging = [Float](repeating: 0, count: channelCount * plan.hop)
        converted = [Float](repeating: 0, count: 8_192)
        integers = [Int32](repeating: 0, count: 8_192)
    }

    // MARK: Feeding

    /// Interleaved Float PCM (−1…1). Any length: a chunk may end mid-frame.
    public func feed(interleaved samples: UnsafeBufferPointer<Float>) {
        guard let base = samples.baseAddress else { return }
        var at = 0
        while at < samples.count, phase != 0 {   // finish the frame the last chunk split
            put(base[at])
            at += 1
        }
        let whole = (samples.count - at) / streamChannels
        stageInterleaved(base + at, frames: whole)
        at += whole * streamChannels
        while at < samples.count {
            put(base[at])
            at += 1
        }
    }

    public func feed(interleaved samples: [Float]) {
        samples.withUnsafeBufferPointer { feed(interleaved: $0) }
    }

    /// Interleaved signed 32-bit PCM (ffmpeg's s32le, host byte order),
    /// scaled to −1…1.
    public func feed(interleavedS32 samples: UnsafeBufferPointer<Int32>) {
        guard let base = samples.baseAddress else { return }
        var scale = Float(1.0 / 2_147_483_648.0)
        var at = 0
        while at < samples.count {
            let n = min(converted.count, samples.count - at)
            converted.withUnsafeMutableBufferPointer { out in
                guard let o = out.baseAddress else { return }
                vDSP_vflt32(base + at, 1, o, 1, vDSP_Length(n))
                vDSP_vsmul(o, 1, &scale, o, 1, vDSP_Length(n))
                feed(interleaved: UnsafeBufferPointer(start: o, count: n))
            }
            at += n
        }
    }

    /// Raw interleaved signed 32-bit little-endian PCM — ffmpeg's s32le pipe
    /// bytes as they arrive. The bytes carry NO alignment promise (a `Data`
    /// slice can start anywhere), so they are copied into an aligned buffer
    /// first (≈ C++: memcpy into an int32_t array, never a reinterpret_cast
    /// of the byte pointer). Whole samples are read; 1–3 bytes left over at
    /// the end are ignored — the caller frames its bytes.
    public func feed(s32le bytes: UnsafeRawBufferPointer) {
        let total = bytes.count / MemoryLayout<Int32>.size
        var at = 0
        while at < total {
            let n = min(integers.count, total - at)
            let piece = UnsafeRawBufferPointer(rebasing: bytes[(at * 4)..<((at + n) * 4)])
            integers.withUnsafeMutableBytes { $0.copyMemory(from: piece) }
            #if _endian(big)
            for i in 0..<n { integers[i] = Int32(littleEndian: integers[i]) }
            #endif
            integers.withUnsafeBufferPointer { feed(interleavedS32: UnsafeBufferPointer(rebasing: $0[0..<n])) }
            at += n
        }
    }

    /// One array per channel, all the same length (the shortest of the
    /// analysed ones wins; arrays past the cap are not read; a call with
    /// fewer arrays than analysed channels is ignored).
    public func feed(planar samples: [[Float]]) {
        guard samples.count >= channelCount, let frames = samples.prefix(channelCount).map(\.count).min() else { return }
        var done = 0
        while done < frames {
            let n = min(frames - done, hopSize - staged)
            for c in 0..<channelCount {
                samples[c].withUnsafeBufferPointer { source in
                    if let s = source.baseAddress { copy(s + done, stride: 1, count: n, into: c) }
                }
            }
            advance(by: n)
            done += n
        }
    }

    /// One sample of a split frame (a channel past the cap is skipped).
    private func put(_ x: Float) {
        if phase < channelCount { staging[phase * hopSize + staged] = x }
        phase += 1
        if phase == streamChannels {
            phase = 0
            advance(by: 1)
        }
    }

    /// Whole interleaved frames into the staging hops, closing each as it fills.
    private func stageInterleaved(_ source: UnsafePointer<Float>, frames: Int) {
        var done = 0
        while done < frames {
            let n = min(frames - done, hopSize - staged)
            for c in 0..<channelCount {
                copy(source + done * streamChannels + c, stride: streamChannels, count: n, into: c)
            }
            advance(by: n)
            done += n
        }
    }

    /// `count` samples at `stride` into one channel's open hop (×1.0: a
    /// strided copy, bit-exact — ≈ C: cblas_scopy).
    private func copy(_ source: UnsafePointer<Float>, stride: Int, count: Int, into channel: Int) {
        var one: Float = 1
        let offset = channel * hopSize + staged
        staging.withUnsafeMutableBufferPointer { out in
            guard let o = out.baseAddress else { return }
            vDSP_vsmul(source, vDSP_Stride(stride), &one, o + offset, 1, vDSP_Length(count))
        }
    }

    private func advance(by frames: Int) {
        staged += frames
        if staged == hopSize {
            closeHop()
            staged = 0
        }
    }

    /// A full hop for every channel: one more frame each.
    private func closeHop() {
        var anySounding = false
        staging.withUnsafeMutableBufferPointer { out in
            guard let o = out.baseAddress else { return }
            for c in 0..<channelCount {
                let sounding = channels[c].consume(hop: o + c * hopSize, plan: plan, fft: fft, hum: humScratch)
                anySounding = anySounding || sounding
            }
        }
        hops += 1
        if anySounding { soundingFrames += 1 }
    }

    // MARK: Result

    /// What the stream held. Samples after the last whole hop (under half a
    /// frame: < 47 ms) count toward each channel's RMS and peak only. Asking
    /// again gives the same answer; feeding may continue.
    public func finish() -> SoundSpectrumResult {
        let hopSeconds = Double(hopSize) / Double(sampleRate)
        var summaries: [ChannelSummary] = []
        staging.withUnsafeBufferPointer { tail in
            guard let t = tail.baseAddress else { return }
            for c in 0..<channelCount {
                summaries.append(channels[c].summary(channel: c, tail: t + c * hopSize, tailCount: staged,
                                                     plan: plan, hopSeconds: hopSeconds))
            }
        }
        return SoundSpectrumResult(
            analyzedSeconds: hops >= 2 ? Double(hops) * hopSeconds : 0,
            soundingSeconds: Double(soundingFrames) * hopSeconds,
            channels: summaries.map(\.level),
            hum: SpectrumReduce.hum(summaries, plan: plan),
            noise: SpectrumReduce.noise(summaries, plan: plan),
            garbage: SpectrumReduce.garbage(summaries),
            bandwidth: SpectrumReduce.bandwidth(summaries))
    }

    /// Both readings of every buffer the trackers declare (`HeapBytes`,
    /// SoundSpectrumTrackers.swift); a new buffer must be added to its
    /// owner's `heap`.
    var heap: HeapBytes {
        HeapBytes(staging) + HeapBytes(converted) + HeapBytes(integers) + fft.heap + humScratch.heap
            + channels.reduce(HeapBytes()) { $0 + $1.heap }
    }

    /// Bytes of heap this tracker holds NOW, as the allocator and the
    /// arrays report them — `malloc_size` of every fixed block and the real
    /// capacity of every array, not a formula — so a buffer that grew with
    /// the stream would show (the tests compare it before and after an
    /// hour, on the same tracker). Above 2 MB it can include slack that is
    /// the allocator's, not the tracker's: never judge a bound on it, nor
    /// compare two trackers by it — that is `askedBytes`.
    var stateBytes: Int { heap.held }

    /// What the allocator sets aside for these buffers when it has nothing
    /// larger lying free (`malloc_good_size` of every request): the
    /// tracker's own memory, the same in every process. The documented
    /// bound is on this.
    var askedBytes: Int { heap.asked }
}

// MARK: - Which channel's fact is reported

/// Each fact is reported for the channel it is worst on.
enum SpectrumReduce {
    /// The hum that stands (line and steadiness) closest under its
    /// programme; when none stands, the strongest line (shown, not judged).
    static func hum(_ all: [ChannelSummary], plan: SpectrumPlan) -> SoundHum? {
        let found = all.compactMap(\.hum)
        let standing = found.filter { $0.lineDB >= plan.humLineMinDB && $0.presentFraction >= plan.humMinPresence }
        if let worst = standing.min(by: { $0.underProgrammeDB < $1.underProgrammeDB }) { return worst }
        return found.max { $0.lineDB < $1.lineDB }
    }

    /// The lowest estimate among channels that have a noise floor to judge
    /// (quiet frames noise-like under loud frames that are not); when none
    /// has, the lowest of all (shown, not judged).
    static func noise(_ all: [ChannelSummary], plan: SpectrumPlan) -> SoundNoiseFloor? {
        let found = all.compactMap(\.noise)
        let noisy = found.filter {
            $0.quietFlatness >= plan.noiseMinFlatness && !(($0.loudFlatness ?? 0) >= plan.noiseMaxLoudFlatness)
        }
        return (noisy.isEmpty ? found : noisy).min { $0.snrDB < $1.snrDB }
    }

    /// The channel with the most garbage (the first, when none has any).
    static func garbage(_ all: [ChannelSummary]) -> SoundGarbage {
        var worst = SoundGarbage()
        for summary in all where summary.garbage.totalSeconds > worst.totalSeconds { worst = summary.garbage }
        return worst
    }

    /// The widest channel: the sound is narrow only when every channel is.
    static func bandwidth(_ all: [ChannelSummary]) -> SoundBandwidth? {
        var widest: SoundBandwidth?
        for band in all.compactMap(\.bandwidth) where band.ceilingHz > (widest?.ceilingHz ?? -1) { widest = band }
        return widest
    }
}
