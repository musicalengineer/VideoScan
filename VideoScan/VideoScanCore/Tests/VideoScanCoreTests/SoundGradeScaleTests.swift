// SoundGradeScaleTests.swift — the scale dimension of Sound Grade's Core
// half (design §11): one hour of 48 kHz stereo through the spectrum
// trackers and the grader inside a time budget, with state that does not
// grow.
//
// The hour is ten seconds of synthetic stereo (speech with hum on the left,
// music on the right) fed 360 times in 64 KB pieces — the size ffmpeg's
// pipe delivers — so the test holds 3.8 MB of PCM, not 1.4 GB, while the
// trackers do an hour's worth of FFTs (every frame is sounding: none is
// skipped as silence).
//
// How the bar is judged (the repo's rule, AVSyncScaleTests' pattern): the
// budget is asserted on the reference run (VIDEOSCAN_TIMING_STRICT=1, the
// nightly) and logged elsewhere (`expectWithinReferenceTimingBudget`).
// The design's whole-pipeline bar is 20 s per hour of sound on the M4 from
// SSD (decode included); this is the trackers' share of it. Measured
// 2026-11-29, Debug, M5 Ultra under load (1-minute load 8.4): 1.20 s for the
// hour (3 000× real time). The budget is 6 s — five times that, so the M4
// and a busy lane fit, and still under a third of the whole-pipeline bar.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("Sound Grade scale", .tags(.scale), .serialized)
struct SoundGradeScaleTests {

    @Test("one hour of 48 kHz stereo: analysed and graded within the budget, state does not grow",
          .tags(.quietMachine))
    func oneHour() throws {
        let seconds = 10
        let frames = seconds * SoundSynth.rate
        let left = SoundSynth.mixed(Array(SoundFixtures.speech.prefix(frames)),
                                    SoundSynth.hum(seconds: Double(seconds), mainsHz: 60, dBFS: -40))
        let block = SoundSynth.interleaved(left, Array(SoundFixtures.music.prefix(frames)))
        let piece = 16_384   // floats: 64 KB

        let spectrum = SoundSpectrum(channels: 2, sampleRate: SoundSynth.rate)
        let stateBefore = spectrum.stateBytes
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        let start = clock.now
        block.withUnsafeBufferPointer { all in
            for _ in 0..<360 {
                var at = 0
                while at < all.count {
                    let end = min(all.count, at + piece)
                    spectrum.feed(interleaved: UnsafeBufferPointer(rebasing: all[at..<end]))
                    at = end
                }
            }
        }
        let result = spectrum.finish()
        var measurements = SoundMeasurements(durationSeconds: 3_600, channelCount: 2, sampleRate: SoundSynth.rate,
                                             relation: .independent)
        measurements.adopt(result)
        let report = SoundQualityGrader.grade(measurements)
        let wall = clock.now - start

        print(String(format: "SoundGrade scale: 1 h of 48 kHz stereo analysed and graded in %.2f s (%.0f× real time), state %d KB",
                     TimingBudget.seconds(wall), 3_600 / TimingBudget.seconds(wall), stateBefore / 1_024))
        #expect(abs(result.analyzedSeconds - 3_600) < 0.1)
        #expect(result.hum?.mainsHz == 60 && result.hum?.channel == 0)
        #expect(report.grade == .b, "\(report.findings.map(\.sentence))")
        // stateBytes reads the allocator and the arrays' real capacity (not a formula): see boundedState.
        #expect(spectrum.stateBytes == stateBefore, "an hour in, no buffer has grown: \(stateBefore) → \(spectrum.stateBytes) bytes")
        expectWithinReferenceTimingBudget("SoundGrade spectrum + grade, 1 h 48 kHz stereo", measured: wall,
                                          budget: .seconds(6), loadBefore: loadBefore)
    }
}
