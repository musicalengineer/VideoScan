import Foundation

// MARK: - Check Media — the sound-continuity pass (I/O half)
//
// One ffmpeg run, through ProcessRunner (never a bare Process()):
//   ffmpeg -i <file> -map 0:a:0 -af asettb=1/sr,ashowinfo
//          -c:a pcm_s32le -f s32le pipe:1
// stdout = every decoded sample as raw s32le (exact for 16/24-bit sources;
// deterministic for float codecs), streamed chunk by chunk into
// SoundContinuityAnalyzer — never collected (`stdoutLimitBytes: 0`).
// stderr = one `ashowinfo` line per decoded frame (pts in samples), the
// timing check and the progress bar.
//
// ffmpeg exits 0 on a file whose tail is missing, so the pass is a
// measurement only when the samples it received cover the length the header
// states (GH #470), and only when ffmpeg did not rebuild the filter graph
// partway (GH #515: the sound's rate, format or layout changed — stated length
// or not); otherwise every row that rides this decode is "not run".
//
// Read-only on the media. Reads only the sound for mov/mp4 (the demuxer
// skips discarded picture samples by index); for mxf/mkv/avi it reads the
// whole file once.
//
// Memory: the analyzer's bound (≈ 0.4 MB, see SoundContinuity.swift) + one
// pipe chunk (≈ 64 KB) + ≤ 16 KB of collected stderr. The pipe gives
// back-pressure: ffmpeg blocks while a chunk is being analysed.

extension CheckMediaProbe {

    static func continuityArgs(input: String) -> [String] {
        ["-nostdin", "-hide_banner", "-v", "info", "-nostats",
         "-i", input,
         "-map", "0:a:0", "-vn", "-sn", "-dn",
         "-af", "asettb=1/sr,ashowinfo,ebur128=peak=true:framelog=quiet",
         "-c:a", "pcm_s32le", "-f", "s32le", "pipe:1"]
    }

    /// Decodes every sound sample once. A failure is that row's "not run"
    /// reason; only cancellation throws. `progress` gets the fraction when
    /// the file states a length; `alive` is called (about once per decoded
    /// second) while the decode moves and there is no new fraction to give —
    /// a caller's stall watchdog listens to both.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func soundContinuity(path: String, facts: MediaFacts, control: ProcessControl? = nil,
                                progress: (@Sendable (Double) -> Void)? = nil,
                                alive: (@Sendable () -> Void)? = nil) async throws
        -> Result<SoundContinuityReport, CheckMediaSkip> {
        let ffmpeg = ToolLocator.ffmpegPath
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else {
            return .failure(CheckMediaSkip(reason: "ffmpeg not found"))
        }
        guard let audio = facts.audio, let channels = audio.channels, let rate = audio.sampleRate,
              channels > 0, rate > 0 else {
            return .failure(CheckMediaSkip(reason: "the sound's channel count or sample rate is unknown"))
        }
        guard channels <= SoundContinuityAnalyzer.maxChannels else {
            return .failure(CheckMediaSkip(reason: "more than \(SoundContinuityAnalyzer.maxChannels) sound channels"))
        }
        let tally = SoundContinuityTally(channels: channels, sampleRate: rate)
        let meter = ProgressMeter(totalSeconds: audio.durationSeconds ?? facts.durationSeconds ?? 0,
                                  report: ProgressMeter.reporter(fraction: progress, alive: alive))
        let r = await ProcessRunner.runProcess(
            executable: ffmpeg, arguments: continuityArgs(input: path),
            stderrLine: { line in
                if let t = tally.consume(showInfoLine: line) { meter.note(t) }
            },
            stdoutData: { tally.consume($0) },
            stdoutLimitBytes: 0, stderrLimitBytes: 16 * 1024, control: control)
        try Task.checkCancellation()
        guard r.exitCode == 0 else {
            return .failure(CheckMediaSkip(reason: "ffmpeg could not decode the sound (exit \(r.exitCode))"))
        }
        // Exit 0 is not "decoded to the end" (GH #470): ffmpeg decodes what a
        // cut-short file still holds and stops. The samples that reached the
        // analyzer are held against the length the header states — the same
        // rule, tolerance and words as the Sound row's levels pass.
        let report = tally.finish()
        if let short = shortDecode(report: report, sampleRate: rate, statedSeconds: audio.statedSeconds) {
            return .failure(CheckMediaSkip(reason: short.reason))
        }
        return .success(report)
    }

    /// The continuity decode held against the stream's stated length: the
    /// short decode, or nil when it covered the stream (or the header states
    /// no length — then there is nothing to compare against). A pass whose
    /// filter graph ffmpeg rebuilt is never whole, stated length or not
    /// (GH #515 — the levels pass's rule, `AudioShortDecode.reconfigured`):
    /// the detectors read two differently-shaped streams as one (measured:
    /// a 48→96 kHz change read "564 jumps in the sound's timing", a
    /// stereo→mono change "Every sample decoded"). Pure.
    static func shortDecode(report: SoundContinuityReport, sampleRate: Int, statedSeconds: Double?) -> AudioShortDecode? {
        if report.graphReconfigured { return .reconfigured(statedSeconds: statedSeconds) }
        let decoded = Int64((report.seconds * Double(sampleRate)).rounded())
        guard let statedSeconds,
              let missing = AudioBalanceProbe.shortDecodeSeconds(decodedSamples: decoded, sampleRateHz: sampleRate,
                                                                 statedSeconds: statedSeconds) else { return nil }
        return AudioShortDecode(missingSeconds: missing, statedSeconds: statedSeconds)
    }

    /// Throttled progress: reports the fraction when it moves ≥ 0.5 %, and
    /// otherwise — the file states no length, or the decode is past it —
    /// reports nil ("alive, no fraction") once per `aliveEverySeconds` of
    /// decoded time, so a watchdog fed from here is kicked for as long as
    /// the decode moves. (Before: no report at all in those two cases, and a
    /// healthy long decode read as "Stalled" after five minutes.)
    /// (Lines arrive on one reader thread; the lock is belt and braces.)
    final class ProgressMeter: @unchecked Sendable {
        /// Decoded seconds between two "alive" reports. A decode runs
        /// hundreds of times real time, so this is many kicks a second of
        /// wall time and still far fewer than one per decoded frame.
        static let aliveEverySeconds = 1.0

        private let lock = NSLock()
        private let totalSeconds: Double
        private let report: (@Sendable (Double?) -> Void)?
        private var last = -1.0
        /// The decoded time of the last report of either kind.
        private var lastReportAt = 0.0

        init(totalSeconds: Double, report: (@Sendable (Double?) -> Void)?) {
            self.totalSeconds = totalSeconds
            self.report = report
        }

        /// One reporter from the two callbacks a caller may give; nil when
        /// it gave neither (then `note` does nothing).
        static func reporter(fraction: (@Sendable (Double) -> Void)?,
                             alive: (@Sendable () -> Void)?) -> (@Sendable (Double?) -> Void)? {
            if fraction == nil && alive == nil { return nil }
            return { f in
                if let f { fraction?(f) } else { alive?() }
            }
        }

        func note(_ seconds: Double) {
            guard let report else { return }
            let fraction: Double? = totalSeconds > 0 ? min(1, max(0, seconds / totalSeconds)) : nil
            lock.lock()
            let moved = fraction.map { $0 - last >= 0.005 } ?? false
            let alive = !moved && abs(seconds - lastReportAt) >= Self.aliveEverySeconds
            if moved, let fraction { last = fraction }
            if moved || alive { lastReportAt = seconds }
            lock.unlock()
            if moved { report(fraction) } else if alive { report(nil) }
        }
    }
}
