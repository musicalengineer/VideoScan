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
        report.timingJumps.note(6); report.largestTimingJumpSeconds = 0.25; report.totalTimingJumpSeconds = 0.4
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
        #expect(m.timingJumpTotalSeconds == 0.4 && m.timingJudged, "the jumps' total, and timing judged unless said otherwise")
        #expect(m.relation == .independent)
        #expect(m.spectrum == report.spectrum && m.spectrum != nil)
        #expect(m.channels.count == 2 && m.soundingSeconds > 9)
        #expect(m.quietStretches == SoundQuietStretches() && m.silentPassages == 0, "nothing stopped in this file")
        #expect(m.oneSidedQuiet == [SoundQuietStretches(), SoundQuietStretches()])
    }

    /// Review round 2 (BLOCKER): the mapping dropped these, so sound that
    /// stopped was graded "A — nothing found".
    @Test("sound that stops is carried over: every channel quiet, one side quiet, and the silent passages")
    func quietStretchesMapping() {
        var report = SoundContinuityReport()
        report.seconds = 120
        report.allQuiet.note(start: 15, seconds: 15)
        report.allQuiet.note(start: 60, seconds: 27)
        report.oneSidedQuiet = [QuietLog(), QuietLog()]
        report.oneSidedQuiet[1].note(start: 9, seconds: 12)
        report.silentPassages = 3
        let m = SoundGradeProbe.measurements(from: report, sampleRate: 48_000)
        #expect(m.quietStretches == SoundQuietStretches(count: 2, totalSeconds: 42, longestSeconds: 27,
                                                        longestStartSeconds: 60, firstStartSeconds: [15, 60]))
        #expect(m.oneSidedQuiet == [SoundQuietStretches(),
                                    SoundQuietStretches(count: 1, totalSeconds: 12, longestSeconds: 12,
                                                        longestStartSeconds: 9, firstStartSeconds: [9])])
        #expect(m.silentPassages == 3)
    }

    @Test("the number of sound tracks is carried over, and more than one becomes the 'track 1 of N' fact")
    func trackCount() {
        let report = PCM.analyze(PCM.stereo(seconds: 5), chunk: 65_536)
        let one = SoundGradeProbe.measurements(from: report, sampleRate: 48_000)
        #expect(one.soundTrackCount == 1 && SoundQualityGrader.grade(one).facts.isEmpty)
        let two = SoundGradeProbe.measurements(from: report, sampleRate: 48_000, soundTracks: 2)
        #expect(two.soundTrackCount == 2)
        #expect(SoundQualityGrader.grade(two).facts == [SoundFact.firstTrack(of: 2)])
    }

    @Test("timing is not judged where the container's timestamps are inexact by design: ASF / WMV and RealMedia", arguments: [
        ("asf", false), ("rm", false), ("asf,rm", false),
        ("mov,mp4,m4a,3gp,3g2,mj2", true), ("matroska,webm", true), ("avi", true), ("mxf", true), ("dv", true),
        ("mpegts", true), ("mpeg", true), ("wav", true), ("", true),
        // A whole name, never a part of one: none of these is ASF or RealMedia.
        ("rmi", true), ("form", true), ("nsf", true), ("xasf,rmx", true)])
    func timingJudgedByFormat(_ format: String, _ judged: Bool) {
        #expect(SoundGradeProbe.timingIsJudged(formatName: format) == judged)
    }

    @Test("timing not judged is carried to the grader: 2,934 jittering 'jumps' make a fact, not a C")
    func timingNotJudgedIsCarried() {
        var report = PCM.analyze(PCM.stereo(seconds: 5), chunk: 65_536)
        for i in 0..<2_934 { report.timingJumps.note(Double(i) * 0.001) }
        report.largestTimingJumpSeconds = 0.04
        report.totalTimingJumpSeconds = 61.5
        let exact = SoundGradeProbe.measurements(from: report, sampleRate: 48_000)
        let judged = SoundQualityGrader.grade(exact)
        #expect(exact.timingJudged && judged.findings.first?.kind == .timingJumps && judged.grade == .c)
        let jittery = SoundGradeProbe.measurements(from: report, sampleRate: 48_000, timingJudged: false)
        #expect(!jittery.timingJudged && jittery.timingJumps.count == 2_934, "the count is kept; it is not judged")
        let quality = SoundQualityGrader.grade(jittery)
        // Whatever else this programme's own sound earns stays; only the timing finding goes.
        #expect(quality.findings == judged.findings.filter { $0.kind != .timingJumps }, "\(quality.findings.map(\.sentence))")
        #expect(quality.grade != .c)
        #expect(quality.facts.map(\.kind) == [SoundFact.timingNotJudged])
    }

    @Test("the analyzer's quiet log keeps when the first five stretches began, and no more")
    func quietLogKeepsFirstStarts() {
        var log = QuietLog()
        for i in 0..<8 { log.note(start: Double(i * 20), seconds: 10 + Double(i)) }
        #expect(log.stretches == 8 && log.firstStartSeconds == [0, 20, 40, 60, 80])
        #expect(log.longestSeconds == 17 && log.longestStartSeconds == 140)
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
            // Exact timestamps in every matrix container: timing is judged, and no jump adds to a total.
            #expect(report.measurements?.timingJudged == true, "\(c.rawValue)")
            #expect(report.measurements?.timingJumpTotalSeconds == 0, "\(c.rawValue): \(String(describing: report.measurements?.timingJumps))")
        }
    }

    /// ASF packet timestamps jitter by design (a real .wmv read "2,934 jumps in the sound's timing").
    @Test("a real .wmv (ASF): timing is not judged — the fact says so, there is no timing finding, the rest is graded",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func wmvTimingIsNotJudged() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("test_sg_timing.wmv").path
        try CleanupTestMedia.runFFmpeg(
            ["-f", "lavfi", "-i", "aevalsrc=\(M.left)\(Self.bright)|\(M.right)\(Self.bright):s=48000:d=30",
             "-c:a", "wmav2", "-b:a", "192k", "-f", "asf"], output: out)
        let facts = try await CheckMediaProbe.facts(path: out).get()
        #expect(facts.formatName.split(separator: ",").contains("asf"), "ffprobe calls it \(facts.formatName)")
        let report = try await SoundGradeProbe.grade(path: out).get()
        let m = try #require(report.measurements)
        #expect(!m.timingJudged)
        #expect(report.quality.grade != nil, "\(report.quality.sentence)")
        #expect(!report.quality.findings.contains { $0.kind == .timingJumps }, "\(report.quality.findings.map(\.sentence))")
        #expect(report.quality.facts.contains(SoundFact(kind: SoundFact.timingNotJudged,
                                                        sentence: "Timing not judged: this format's timestamps are not exact")))
        #expect(!report.quality.facts.contains { $0.kind == SoundFact.fewTimingJumps })
        // The sound detector's run carries it as a note, and so does the verb's log line.
        let run = SoundIssueAdapter.run(report)
        #expect(run.issues.contains { $0.severity == .note && $0.sentence == "Timing not judged: this format's timestamps are not exact" })
        #expect(IssuesCheckJob.logLine(file: IssuesCheckJobFixture.file("clip.wmv"), outcome: .checked([run]))
            .contains("Timing not judged: this format's timestamps are not exact"))
    }

    @Test("mains hum under programme is graded with a hum finding, in every container",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)))
    func humUnderProgramme() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        for c in M.Container.allCases {
            let report = try await Self.grade(Self.hummy, c, in: dir)
            #expect(report.quality.findings.contains { $0.kind == .hum },
                    "\(c.rawValue): \(report.quality.sentence) — \(report.quality.findings.map(\.sentence))")
        }
    }

    // MARK: The sound fault matrix, through Sound Grade
    //
    // Review round 2: the fault test named seven faults by hand, and the four
    // "sound stops" rows of the matrix were not among them — they were graded
    // "A — nothing found". The test is now driven by SoundFaultMatrix.faults
    // itself: a fault added to the matrix has no row below and fails until it
    // is given one.

    /// What Sound Grade says of one matrix fault.
    enum Expectation: Sendable, Equatable {
        /// Graded B or C, and this finding is among the reasons.
        case finding(SoundFindingKind)
        /// Policy v2: observed, said, not marked down — a letter, this shown
        /// fact (`SoundFact.kind`) among the facts, and no finding but the
        /// fixture's own narrow band.
        case fact(String)
        /// Said one way or the other: this finding (then B or C), or this
        /// fact (then no finding but the fixture's narrow band). For a
        /// fixture that sits on a policy line.
        case findingOrFact(SoundFindingKind, String)
        /// No letter, for this reason.
        case notGraded(SoundNotGraded)
        /// No report at all: the sound did not decode to its end.
        case failed
        /// NOT caught, by design: a letter with no finding but the fixture's
        /// own narrow band. The reason is part of the pin.
        case nothing(because: String)
    }

    struct Row: Sendable {
        let expect: Expectation
        var except: [M.Container: Expectation] = [:]
        init(_ expect: Expectation, except: [M.Container: Expectation] = [:]) {
            self.expect = expect
            self.except = except
        }
    }

    /// Fault name (SoundFaultMatrix.faults) → Sound Grade's outcome.
    static let expectations: [String: Row] = [
        "no sound track": Row(.notGraded(.noSound)),
        "silent all through (digital zero)": Row(.notGraded(.silent)),
        "under the floor all through (-70 dBFS)": Row(.notGraded(.silent)),
        "file cut off at 60 % of its bytes": Row(.failed),
        "sound half as long as the picture": Row(.nothing(
            because: "the sound that is there is whole and clean; its length against the picture is Check Media's"
                + " lengths row and Sound Sync (design §5), never the Sound Quality letter")),
        "10 % of the file's bytes zeroed, mid-file": Row(.failed, except: [.mov: .nothing(
            because: "KNOWN GAP, the same cell SoundFaultMatrix pins as missed: zeroed PCM in a .mov decodes to its"
                + " full length as a few seconds of exact digital silence — a 'silent passage', which the continuity"
                + " pass counts and never judges (a deliberate gap in an edit reads the same). The count is carried"
                + " (SoundMeasurements.silentPassages); no rule reads it")]),
        "left channel dead all through": Row(.finding(.balance)),
        "right channel dies halfway": Row(.finding(.oneSideStops)),
        "right channel out for 12 s mid-file": Row(.finding(.oneSideStops)),
        // Policy v2 (2026-11-30): one short dropout is said, with where, and not marked down.
        "50 ms dropout on both channels": Row(.fact(SoundFact.fewDropouts)),
        "clipped": Row(.finding(.clipping)),
        "DC offset": Row(.finding(.dcOffset)),
        "one channel inverted": Row(.finding(.invertedChannel)),
        // Policy v2 (2026-11-30): loudness alone is not a fault. Under −50 LUFS with 30 s of sound is the
        // "very quiet" finding; the matrix file is 30 s long, so which side of that line its sounding time
        // falls on depends on the container's last frame — either way the loudness is said.
        "very quiet programme (-50 dBFS)": Row(.findingOrFact(.veryQuiet, SoundFact.quiet)),
        // About −40 LUFS: over the −50 line — the `quiet` fact, grade unaffected.
        "hiss only (-40 dBFS noise)": Row(.fact(SoundFact.quiet)),
        "both channels die halfway": Row(.finding(.soundStops)),
        "both channels out for 12 s mid-file": Row(.finding(.soundStops)),
        "mains hum only (60 Hz, -26 dBFS)": Row(.finding(.hum)),
        "right channel out for 5 s (under the 10 s rule)": Row(.nothing(
            because: "the continuity pass counts a quiet stretch from 10 s (shorter is ordinary programme: a pause,"
                + " a breath); Sound Grade judges that pass's stretches and does not re-detect")),
    ]

    @Test("every sound fault in the matrix has a Sound Grade expectation, and none names a fault that is not there")
    func everyFaultHasAnExpectation() {
        let faults = M.faults.map(\.name)
        #expect(Set(faults).count == faults.count, "a fault name twice")
        for name in faults where Self.expectations[name] == nil {
            Issue.record("SoundFaultMatrix fault \"\(name)\" has no Sound Grade expectation: add a row to SoundGradeProbeTests.expectations")
        }
        for name in Self.expectations.keys where !faults.contains(name) {
            Issue.record("an expectation for \"\(name)\", which is not a fault in SoundFaultMatrix")
        }
        for (name, row) in Self.expectations {
            for expect in [row.expect] + Array(row.except.values) {
                if case .nothing(let because) = expect { #expect(because.count > 20, "\(name): a gap is pinned with its reason") }
            }
        }
    }

    @Test("every sound fault in the matrix, through Sound Grade, in every container it can be written to",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(5)), arguments: M.faults)
    func fault(_ fault: M.Fault) async throws {
        let row = try #require(Self.expectations[fault.name],
                               "no Sound Grade expectation for the matrix fault \"\(fault.name)\"")
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        for c in M.Container.allCases where !fault.skip.contains(c) {
            let path = try M.generate(fault, c, into: dir)
            defer { try? FileManager.default.removeItem(atPath: path) }
            let result = try await SoundGradeProbe.grade(path: path)
            Self.check(result, against: row.except[c] ?? row.expect, "\(fault.name) / \(c.rawValue)")
        }
    }

    @Test("the known gap is at least measured: zeroed bytes in a .mov are counted as a silent passage",
          .enabled(if: VerifyAudioTestMedia.toolsAvailable), .timeLimit(.minutes(2)))
    func zeroedMovIsCounted() async throws {
        let dir = try VerifyAudioTestMedia.makeScratchDir("sg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = try #require(M.faults.first { $0.name == "10 % of the file's bytes zeroed, mid-file" })
        let report = try await Self.grade(fault, .mov, in: dir)
        let m = try #require(report.measurements)
        #expect(m.silentPassages >= 1, "silent passages \(m.silentPassages), dropouts \(m.dropouts.count)")
        #expect(m.quietStretches == SoundQuietStretches(), "under the 10 s rule: not a 'sound stops' stretch")
    }

    static func check(_ result: Result<SoundGradeReport, CheckMediaSkip>, against want: Expectation, _ what: String) {
        guard case let .success(report) = result else {
            #expect(want == .failed, "\(what): no report (\(result)), wanted \(want)")
            return
        }
        let quality = report.quality
        let said = "\(what): \(quality.sentence) — \(quality.findings.map(\.sentence))"
        switch want {
        case .failed:
            Issue.record("\(said) — wanted no report: the sound cannot have decoded to its end")
        case .notGraded(let reason):
            #expect(quality.grade == nil && quality.notGraded == reason, "\(said)")
        case .finding(let kind):
            #expect(quality.findings.contains { $0.kind == kind }, "\(said)")
            #expect(quality.grade == .b || quality.grade == .c, "\(said)")
        case .findingOrFact(let kind, let fact):
            let found = quality.findings.contains { $0.kind == kind }, noted = quality.facts.contains { $0.kind == fact }
            #expect(found != noted, "\(said) — facts \(quality.facts.map(\.sentence)): a finding or a fact, never both or neither")
            #expect(quality.findings.allSatisfy { $0.kind == kind || $0.kind == .narrowBandwidth }, "\(said)")
        case .fact(let kind):
            #expect(quality.facts.contains { $0.kind == kind }, "\(said) — facts \(quality.facts.map(\.sentence))")
            #expect(quality.grade != nil && quality.findings.allSatisfy { $0.kind == .narrowBandwidth }, "\(said)")
        case .nothing:
            // The matrix's programme tops out at 1.3 kHz: its own narrow band is the only finding allowed.
            #expect(quality.grade != nil && quality.findings.allSatisfy { $0.kind == .narrowBandwidth }, "\(said)")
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
