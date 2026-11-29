// SoundGradeEngineTests.swift — Sound Grade stage 2 (docs/design/sound_grade.md):
// the spectrum trackers ride Check Media's ONE sound decode, the report maps
// to Core's SoundMeasurements, and SoundGradeProbe grades a real file.
//
// Fixtures: SoundFaultMatrix's ffmpeg-made files (the 5-container matrix) and
// PCM made in the test for the analyzer alone.

import Foundation
import Testing
import VideoScanCore
@testable import VideoScan

enum SoundGradeTestPCM {
    /// Interleaved s32le stereo: a moving two-tone programme, plus optional
    /// mains hum (fundamental and two harmonics), `humDB` under full scale.
    static func stereo(seconds: Double, rate: Int = 48_000, humHz: Double? = nil, humDB: Double = -30,
                       clipGain: Double = 1) -> Data {
        let n = Int(seconds * Double(rate))
        var out = [Int32](repeating: 0, count: n * 2)
        let hum = pow(10, humDB / 20)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            var l = 0.25 * sin(2 * .pi * 220 * t) * (0.6 + 0.4 * sin(2 * .pi * 0.7 * t)) + 0.1 * sin(2 * .pi * 1_320 * t)
            var r = 0.25 * sin(2 * .pi * 330 * t) * (0.6 + 0.4 * sin(2 * .pi * 0.5 * t)) + 0.1 * sin(2 * .pi * 990 * t)
            if let humHz {
                let h = hum * (sin(2 * .pi * humHz * t) + 0.5 * sin(2 * .pi * 2 * humHz * t) + 0.3 * sin(2 * .pi * 3 * humHz * t))
                l += h; r += h
            }
            l = max(-1, min(1, l * clipGain)); r = max(-1, min(1, r * clipGain))
            out[2 * i] = Int32(max(-2_147_483_647, min(2_147_483_647, l * 2_147_483_647)))
            out[2 * i + 1] = Int32(max(-2_147_483_647, min(2_147_483_647, r * 2_147_483_647)))
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Through the analyzer in chunks of `chunk` bytes (not frame-aligned on purpose).
    static func analyze(_ data: Data, chunk: Int, rate: Int = 48_000) -> SoundContinuityReport {
        var analyzer = SoundContinuityAnalyzer(channels: 2, sampleRate: rate)
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunk, data.count)
            analyzer.consume(data.subdata(in: offset..<end))
            offset = end
        }
        return analyzer.finish()
    }
}

@Suite("Sound Grade — the spectrum trackers ride the one sound decode")
struct SoundGradeAnalyzerTests {
    typealias PCM = SoundGradeTestPCM

    @Test("60 Hz hum under programme: the continuity report carries the hum, with its mains frequency")
    func humRidesTheDecode() throws {
        let report = PCM.analyze(PCM.stereo(seconds: 20, humHz: 60, humDB: -30), chunk: 65_537)
        let spectrum = try #require(report.spectrum, "the continuity report carries no spectrum result")
        let hum = try #require(spectrum.hum, "no hum measured: \(spectrum)")
        #expect(hum.mainsHz == 60)
        #expect(abs(spectrum.analyzedSeconds - 20) < 0.1)
        #expect(spectrum.channels.count == 2)
    }

    @Test("a clean programme: a spectrum result with no hum and no garbage")
    func cleanProgramme() throws {
        let spectrum = try #require(PCM.analyze(PCM.stereo(seconds: 20), chunk: 4_096).spectrum)
        #expect(spectrum.hum == nil, "\(String(describing: spectrum.hum))")
        #expect(spectrum.garbage.totalSeconds == 0)
    }

    @Test("the result does not depend on how the pipe chunks the samples")
    func chunkingDoesNotMatter() {
        let data = PCM.stereo(seconds: 8, humHz: 50, humDB: -28)
        let a = PCM.analyze(data, chunk: 7), b = PCM.analyze(data, chunk: 65_536), c = PCM.analyze(data, chunk: data.count)
        #expect(a.spectrum != nil)
        #expect(a.spectrum == b.spectrum && b.spectrum == c.spectrum)
        #expect(a == b && b == c, "the whole continuity report must be chunk-independent")
    }

    @Test("clipped frames are counted (the share that is clipped, not only the number of runs)")
    func clippedFramesCounted() {
        let report = PCM.analyze(PCM.stereo(seconds: 5, clipGain: 8), chunk: 65_536)
        #expect(report.levels.clipRuns.occurrences > 0)
        // 8× gain flat-tops most of the 220/330 Hz programme.
        #expect(report.levels.clippedFrames > 48_000, "\(report.levels.clippedFrames) frames")
        #expect(PCM.analyze(PCM.stereo(seconds: 5), chunk: 65_536).levels.clippedFrames == 0)
    }
}

@Suite("Sound Grade — the continuity report as the grader's measurements")
struct SoundGradeMeasurementsTests {
    typealias PCM = SoundGradeTestPCM

    @Test("every fact the grader reads is carried over")
    func mapping() {
        var report = PCM.analyze(PCM.stereo(seconds: 10, clipGain: 8), chunk: 65_536)
        report.dropouts.note(3.5); report.longestDropoutSeconds = 0.05
        report.repeatedBlocks.note(4); report.clicks.note(1); report.clicks.note(2)
        report.timingJumps.note(6); report.largestTimingJumpSeconds = 0.25
        report.levels.loudness = LoudnessSummary(integratedLUFS: -19.5, rangeLU: 6, truePeakDBFS: 0.4)
        let m = SoundGradeProbe.measurements(from: report, sampleRate: 48_000)
        #expect(m.hasSound && !m.decodeStoppedEarly)
        #expect(abs(m.durationSeconds - 10) < 0.01 && m.channelCount == 2 && m.sampleRate == 48_000)
        #expect(m.integratedLUFS == -19.5 && m.truePeakDBTP == 0.4)
        #expect(abs(m.clippedSeconds - Double(report.levels.clippedFrames) / 48_000) < 1e-9 && m.clippedSeconds > 1)
        #expect(m.clipping.count == report.levels.clipRuns.occurrences)
        #expect(m.dropouts.count == 1 && m.dropouts.longestSeconds == 0.05 && m.dropouts.firstSeconds == [3.5])
        #expect(m.repeatedBlocks.count == 1 && m.clicks.count == 2)
        #expect(m.timingJumps.count == 1 && m.timingJumps.longestSeconds == 0.25)
        #expect(m.relation == .independent)
        #expect(m.spectrum == report.spectrum && m.spectrum != nil)
        #expect(m.channels.count == 2 && m.soundingSeconds > 9)
    }

    @Test("the channel relation maps one to one", arguments: [
        (ChannelRelation.Kind.identical, SoundChannelRelation.identical), (.inverted, .inverted),
        (.independent, .independent), (.notEnough, .notEnough)])
    func relation(_ pair: (ChannelRelation.Kind, SoundChannelRelation)) {
        var report = SoundContinuityReport()
        report.levels.channels = pair.0
        #expect(SoundGradeProbe.measurements(from: report, sampleRate: 48_000).relation == pair.1)
    }

    @Test("a graph ffmpeg rebuilt partway is not a whole decode")
    func reconfiguredIsNotWhole() {
        var report = SoundContinuityReport()
        report.graphReconfigured = true
        #expect(SoundGradeProbe.measurements(from: report, sampleRate: 48_000).decodeStoppedEarly)
    }
}

@Suite("Sound Grade — one real file, graded (media matrix)", .serialized)
struct SoundGradeProbeTests {
    typealias M = SoundFaultMatrix

    static func grade(_ fault: M.Fault, _ c: M.Container, in dir: URL) async throws -> SoundGradeReport {
        let path = try M.generate(fault, c, into: dir)
        defer { try? FileManager.default.removeItem(atPath: path) }
        return try await SoundGradeProbe.grade(path: path).get()
    }

    /// The matrix's healthy programme tops out at 1.3 kHz (a true "nothing
    /// above 1.4 kHz" finding); a full-range file adds partials to 9 kHz.
    static let bright = "+0.02*sin(2*PI*3300*t)+0.01*sin(2*PI*6500*t)+0.005*sin(2*PI*9100*t)"
    static let healthy = M.Fault(name: "healthy, full range", expr: "\(M.left)\(bright)|\(M.right)\(bright)", expect: .clean)

    @Test("the matrix's own healthy file is true to its content: B, nothing above 1.4 kHz, and nothing else",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable))
    func narrowFixtureSaysSo() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = try await Self.grade(M.healthy, .mov, in: dir)
        #expect(report.quality.grade == .b && report.quality.findings.map(\.kind) == [.narrowBandwidth],
                "\(report.quality.findings.map(\.sentence))")
    }

    static let hummy = M.Fault(
        name: "mains hum under programme",
        expr: "\(M.left)+0.03*sin(2*PI*60*t)+0.015*sin(2*PI*120*t)+0.01*sin(2*PI*180*t)"
            + "|\(M.right)+0.03*sin(2*PI*60*t)+0.015*sin(2*PI*120*t)+0.01*sin(2*PI*180*t)", expect: .missed)

    @Test("a healthy file is graded A with no findings, in every container",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)))
    func healthy() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        for c in M.Container.allCases {
            let report = try await Self.grade(Self.healthy, c, in: dir)
            #expect(report.quality.grade == .a, "\(c.rawValue): \(report.quality.sentence) \(report.quality.findings)")
            #expect(report.analyzerVersion == SoundGradeReport.currentAnalyzerVersion)
            #expect(report.policyIdentity == SoundGradePolicy.default.identity)
        }
    }

    @Test("each fault is graded with its finding, in every container",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)), arguments: [
            ("mains hum under programme", SoundFindingKind.hum),
            ("clipped", .clipping),
            ("left channel dead all through", .balance),
            ("one channel inverted", .invertedChannel),
            ("DC offset", .dcOffset),
            ("50 ms dropout on both channels", .dropouts),
            ("very quiet programme (-50 dBFS)", .veryQuiet)])
    func fault(_ name: String, _ kind: SoundFindingKind) async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = try #require(([Self.hummy] + M.faults).first { $0.name == name })
        for c in M.Container.allCases where !fault.skip.contains(c) {
            let report = try await Self.grade(fault, c, in: dir)
            #expect(report.quality.findings.contains { $0.kind == kind },
                    "\(name) / \(c.rawValue): \(report.quality.sentence) — \(report.quality.findings.map(\.sentence))")
            #expect(report.quality.grade != .a && report.quality.grade != nil, "\(name) / \(c.rawValue)")
        }
    }

    @Test("no sound track: not graded, and says so", .enabled(if: VerifyAudioTestMedia.toolsAvailable))
    func noSound() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = try #require(M.faults.first { $0.name == "no sound track" })
        let report = try await Self.grade(fault, .mov, in: dir)
        #expect(report.quality.grade == nil && report.quality.notGraded == .noSound)
    }

    @Test("digital silence all through: not graded", .enabled(if: VerifyAudioTestMedia.toolsAvailable))
    func silent() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = try #require(M.faults.first { $0.name == "silent all through (digital zero)" })
        let report = try await Self.grade(fault, .mkv, in: dir)
        #expect(report.quality.grade == nil && report.quality.notGraded == .silent)
    }

    @Test("a file cut off partway is a failure with the reason in words, never a grade",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable))
    func cutOff() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = try #require(M.faults.first { $0.name == "file cut off at 60 % of its bytes" })
        let path = try M.generate(fault, .mkv, into: dir)
        let result = try await SoundGradeProbe.grade(path: path)
        guard case .failure(let skip) = result else {
            Issue.record("a cut-off file was graded: \(result)"); return
        }
        #expect(!skip.reason.isEmpty)
    }
}
