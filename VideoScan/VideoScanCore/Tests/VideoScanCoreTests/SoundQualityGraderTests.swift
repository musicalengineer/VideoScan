// SoundQualityGraderTests.swift — the Sound Quality rules (design §4):
// every row of the table at, just below and just above each threshold; the
// worst-finding rule; the not-graded cases; facts that are not faults; the
// words; and the whole path from synthetic PCM through the spectrum
// trackers to a letter.

import Foundation
import Testing
@testable import VideoScanCore

/// One boundary: start from a clean file, change one number, expect one
/// finding of `kind` at `expected` severity (nil: no finding at all).
struct SoundGradeCase: Sendable, CustomTestStringConvertible {
    let name: String
    let kind: SoundFindingKind
    let expected: SoundFinding.Severity?
    let edit: @Sendable (inout SoundMeasurements, SoundGradePolicy) -> Void
    var testDescription: String { name }

    init(_ name: String, _ kind: SoundFindingKind, _ expected: SoundFinding.Severity?,
         _ edit: @escaping @Sendable (inout SoundMeasurements, SoundGradePolicy) -> Void) {
        self.name = name
        self.kind = kind
        self.expected = expected
        self.edit = edit
    }
}

enum SoundGradeCases {
    /// Ten minutes of stereo with nothing wrong: 500 s sounding of 600.
    static func clean() -> SoundMeasurements {
        let levels = [SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3), SoundChannelLevel(rmsDBFS: -20.5, peakDBFS: -3.2)]
        return SoundMeasurements(
            durationSeconds: 600, soundingSeconds: 500, channelCount: 2, sampleRate: 48_000, channels: levels,
            integratedLUFS: -20, truePeakDBTP: -1, relation: .independent, correlation: 0.6,
            spectrum: SoundSpectrumResult(
                analyzedSeconds: 600, soundingSeconds: 500, channels: levels,
                noise: SoundNoiseFloor(channel: 0, quietLevelDBFS: -62, loudLevelDBFS: -14, snrDB: 48, quietFlatness: 0.7),
                bandwidth: SoundBandwidth(channel: 0, rolloff99Hz: 7_000, ceilingHz: 16_000)))
    }

    static func hum(line: Double = 25, under: Double, present: Double = 0.95) -> SoundHum {
        SoundHum(channel: 0, mainsHz: 60, lineDB: line, levelDBFS: -20 - under, underProgrammeDB: under, harmonics: 3,
                 presentFraction: present)
    }

    static let clipping: [SoundGradeCase] = [
        .init("clipping: exactly 0.01 % of sounding time is not yet a finding", .clipping, nil) { m, p in
            m.clippedSeconds = p.clipMinorFraction * m.soundingSeconds },
        .init("clipping: just over 0.01 % is minor", .clipping, .minor) { m, p in
            m.clippedSeconds = p.clipMinorFraction * m.soundingSeconds + 0.001 },
        .init("clipping: just under 0.01 % is nothing", .clipping, nil) { m, p in
            m.clippedSeconds = p.clipMinorFraction * m.soundingSeconds - 0.001 },
        .init("clipping: exactly 1 % is still minor", .clipping, .minor) { m, p in
            m.clippedSeconds = p.clipMajorFraction * m.soundingSeconds },
        .init("clipping: just over 1 % is major", .clipping, .major) { m, p in
            m.clippedSeconds = p.clipMajorFraction * m.soundingSeconds + 0.001 },
    ]

    static let humCases: [SoundGradeCase] = [
        .init("hum: 30.1 dB under the programme is nothing", .hum, nil) { m, _ in m.spectrum?.hum = hum(under: 30.1) },
        .init("hum: exactly 30 dB under is minor", .hum, .minor) { m, _ in m.spectrum?.hum = hum(under: 30) },
        .init("hum: 29.9 dB under is minor", .hum, .minor) { m, _ in m.spectrum?.hum = hum(under: 29.9) },
        .init("hum: 12.1 dB under is still minor", .hum, .minor) { m, _ in m.spectrum?.hum = hum(under: 12.1) },
        .init("hum: exactly 12 dB under is major", .hum, .major) { m, _ in m.spectrum?.hum = hum(under: 12) },
        .init("hum: 11.9 dB under is major", .hum, .major) { m, _ in m.spectrum?.hum = hum(under: 11.9) },
        .init("hum: a line exactly 20 dB over its neighbours counts", .hum, .minor) { m, _ in
            m.spectrum?.hum = hum(line: 20, under: 20) },
        .init("hum: a line 19.9 dB over its neighbours does not", .hum, nil) { m, _ in
            m.spectrum?.hum = hum(line: 19.9, under: 5) },
        .init("hum: present in exactly 60 % of the file counts", .hum, .major) { m, _ in
            m.spectrum?.hum = hum(under: 5, present: 0.6) },
        .init("hum: present in 59 % does not (a bass note comes and goes)", .hum, nil) { m, _ in
            m.spectrum?.hum = hum(under: 5, present: 0.59) },
    ]

    static func noise(_ snr: Double, flatness: Double = 0.7, loudFlatness: Double? = nil) -> SoundNoiseFloor {
        SoundNoiseFloor(channel: 0, quietLevelDBFS: -14 - snr, loudLevelDBFS: -14, snrDB: snr, quietFlatness: flatness,
                        loudFlatness: loudFlatness)
    }

    static let noiseCases: [SoundGradeCase] = [
        .init("noise: an estimate of exactly 30 dB is nothing", .noiseFloor, nil) { m, _ in m.spectrum?.noise = noise(30) },
        .init("noise: 30.1 dB is nothing", .noiseFloor, nil) { m, _ in m.spectrum?.noise = noise(30.1) },
        .init("noise: 29.9 dB is minor", .noiseFloor, .minor) { m, _ in m.spectrum?.noise = noise(29.9) },
        .init("noise: exactly 15 dB is still minor", .noiseFloor, .minor) { m, _ in m.spectrum?.noise = noise(15) },
        .init("noise: 14.9 dB is major", .noiseFloor, .major) { m, _ in m.spectrum?.noise = noise(14.9) },
        .init("noise: quiet frames exactly 0.4 flat count as noise", .noiseFloor, .major) { m, _ in
            m.spectrum?.noise = noise(10, flatness: 0.4) },
        .init("noise: quiet frames 0.39 flat are programme, not a noise floor", .noiseFloor, nil) { m, _ in
            m.spectrum?.noise = noise(10, flatness: 0.39) },
        // Review R1: a noise floor needs a programme above it.
        .init("noise: loud frames 0.59 flat are programme over a floor — judged", .noiseFloor, .major) { m, _ in
            m.spectrum?.noise = noise(10, loudFlatness: 0.59) },
        .init("noise: loud frames exactly 0.6 flat — the sound IS noise (rain, surf): no finding", .noiseFloor, nil) { m, _ in
            m.spectrum?.noise = noise(2, flatness: 0.95, loudFlatness: 0.6) },
        .init("noise: loud frames 0.95 flat: no finding however close the tenths", .noiseFloor, nil) { m, _ in
            m.spectrum?.noise = noise(0.1, flatness: 0.95, loudFlatness: 0.95) },
        .init("noise: a row with no loud flatness recorded is judged without it", .noiseFloor, .minor) { m, _ in
            m.spectrum?.noise = noise(20, loudFlatness: nil) },
    ]

    static func garbage(longest: Double, total: Double) -> SoundGarbage {
        SoundGarbage(channel: 0, totalSeconds: total, longestSeconds: longest, longestStartSeconds: 42, runs: 1,
                     firstStartSeconds: [42])
    }

    static let garbageCases: [SoundGradeCase] = [
        .init("garbage: a run of 1.99 s is nothing", .garbage, nil) { m, _ in
            m.spectrum?.garbage = garbage(longest: 1.99, total: 1.99) },
        .init("garbage: a run of exactly 2 s is major", .garbage, .major) { m, _ in
            m.spectrum?.garbage = garbage(longest: 2, total: 2) },
        .init("garbage: short runs adding to exactly 5 % of sounding time are nothing", .garbage, nil) { m, p in
            m.spectrum?.garbage = garbage(longest: 1, total: p.garbageMajorFraction * m.soundingSeconds) },
        .init("garbage: short runs adding to just over 5 % are major", .garbage, .major) { m, p in
            m.spectrum?.garbage = garbage(longest: 1, total: p.garbageMajorFraction * m.soundingSeconds + 0.01) },
    ]

    static let crackleCases: [SoundGradeCase] = [
        .init("crackle: exactly 5 clicks a minute is nothing (50 in 10 min)", .crackle, nil) { m, _ in m.clicks.count = 50 },
        .init("crackle: 51 in 10 minutes is minor", .crackle, .minor) { m, _ in m.clicks.count = 51 },
        .init("crackle: 49 in 10 minutes is nothing", .crackle, nil) { m, _ in m.clicks.count = 49 },
        .init("crackle: exactly 60 a minute is still minor (600)", .crackle, .minor) { m, _ in m.clicks.count = 600 },
        .init("crackle: 601 in 10 minutes is major", .crackle, .major) { m, _ in m.clicks.count = 601 },
    ]

    /// The three break kinds share one rule; each is tried through its own field.
    static let breakFields: [(SoundFindingKind, String, WritableKeyPath<SoundMeasurements, SoundEvents> & Sendable)] = [
        (.dropouts, "dropouts", \.dropouts), (.repeatedBlocks, "repeated blocks", \.repeatedBlocks),
        (.timingJumps, "timing jumps", \.timingJumps),
    ]

    static let breakCases: [SoundGradeCase] = breakFields.flatMap { kind, name, path in
        [
            SoundGradeCase("\(name): none is nothing", kind, nil) { m, _ in m[keyPath: path] = SoundEvents() },
            SoundGradeCase("\(name): one is minor", kind, .minor) { m, _ in
                m[keyPath: path] = SoundEvents(count: 1, longestSeconds: 0.02, firstSeconds: [12]) },
            SoundGradeCase("\(name): exactly one a minute is still minor (10 in 10 min)", kind, .minor) { m, _ in
                m[keyPath: path] = SoundEvents(count: 10, longestSeconds: 0.02, firstSeconds: [12]) },
            SoundGradeCase("\(name): 11 in 10 minutes is major", kind, .major) { m, _ in
                m[keyPath: path] = SoundEvents(count: 11, longestSeconds: 0.02, firstSeconds: [12]) },
            SoundGradeCase("\(name): one lasting 1.99 s is minor", kind, .minor) { m, _ in
                m[keyPath: path] = SoundEvents(count: 1, longestSeconds: 1.99, firstSeconds: [12]) },
            SoundGradeCase("\(name): one lasting exactly 2 s is major", kind, .major) { m, _ in
                m[keyPath: path] = SoundEvents(count: 1, longestSeconds: 2, firstSeconds: [12]) },
        ]
    }

    static func quiet(_ count: Int, total: Double, longest: Double, at start: Double = 15) -> SoundQuietStretches {
        SoundQuietStretches(count: count, totalSeconds: total, longestSeconds: longest, longestStartSeconds: start,
                            firstStartSeconds: [start])
    }

    /// Review round 2, with Rick's three tiers (2026-11-29): the clean file is 600 s long, so 2 % is 12 s
    /// and half is 300 s. At or under 2 % there is no FINDING (it is a shown fact — `quietFactTier`).
    static let stopCases: [SoundGradeCase] = [
        .init("the sound stops: no quiet stretch is nothing", .soundStops, nil) { m, _ in
            m.quietStretches = SoundQuietStretches() },
        .init("the sound stops: stretches totalling exactly 2 % of the file are not a finding", .soundStops, nil) { m, _ in
            m.quietStretches = quiet(1, total: 12, longest: 12) },
        .init("the sound stops: just over 2 % is minor", .soundStops, .minor) { m, _ in
            m.quietStretches = quiet(1, total: 12.1, longest: 12.1) },
        .init("the sound stops: a stretch under 10 s is nothing, whatever the total (the pass reports none)",
              .soundStops, nil) { m, _ in m.quietStretches = quiet(9, total: 80, longest: 9.9) },
        .init("the sound stops: stretches totalling exactly half the file are still minor", .soundStops, .minor) { m, _ in
            m.quietStretches = quiet(2, total: 300, longest: 200) },
        .init("the sound stops: just over half the file is major", .soundStops, .major) { m, _ in
            m.quietStretches = quiet(2, total: 300.1, longest: 200) },
        .init("one side stops: no stretch on either side is nothing", .oneSideStops, nil) { m, _ in
            m.oneSidedQuiet = [SoundQuietStretches(), SoundQuietStretches()] },
        .init("one side stops: not measured is nothing", .oneSideStops, nil) { m, _ in m.oneSidedQuiet = [] },
        .init("one side stops: exactly 2 % of the file is not a finding", .oneSideStops, nil) { m, _ in
            m.oneSidedQuiet = [SoundQuietStretches(), quiet(1, total: 12, longest: 12)] },
        .init("one side stops: just over 2 % is minor", .oneSideStops, .minor) { m, _ in
            m.oneSidedQuiet = [SoundQuietStretches(), quiet(1, total: 12.1, longest: 12.1)] },
        .init("one side stops: a stretch under 10 s is nothing", .oneSideStops, nil) { m, _ in
            m.oneSidedQuiet = [quiet(9, total: 80, longest: 9.9), SoundQuietStretches()] },
        .init("one side stops: exactly half the file is still minor", .oneSideStops, .minor) { m, _ in
            m.oneSidedQuiet = [quiet(1, total: 300, longest: 300), SoundQuietStretches()] },
        .init("one side stops: just over half the file is major", .oneSideStops, .major) { m, _ in
            m.oneSidedQuiet = [SoundQuietStretches(), quiet(3, total: 300.1, longest: 150)] },
    ]

    static func sides(_ left: Double, _ right: Double) -> [SoundChannelLevel] {
        [SoundChannelLevel(rmsDBFS: left, peakDBFS: left + 12), SoundChannelLevel(rmsDBFS: right, peakDBFS: right + 12)]
    }

    static let balanceCases: [SoundGradeCase] = [
        .init("balance: sides 5.9 dB apart is nothing", .balance, nil) { m, _ in m.channels = sides(-20, -25.9) },
        .init("balance: exactly 6 dB apart is minor", .balance, .minor) { m, _ in m.channels = sides(-20, -26) },
        .init("balance: exactly 12 dB apart is still minor", .balance, .minor) { m, _ in m.channels = sides(-32, -20) },
        .init("balance: 12.1 dB apart is major", .balance, .major) { m, _ in m.channels = sides(-20, -32.1) },
        .init("balance: one side dead is minor — all the sound is there and Balance Audio fixes it (Rick 2026-11-29)", .balance, .minor) { m, _ in m.channels = sides(-20, SoundDB.floor) },
        .init("balance: one side under the programme floor is dead (minor)", .balance, .minor) { m, _ in m.channels = sides(-61, -20) },
        // Review R6: a side under the floor is dead only when it is also the major distance from the other.
        .init("balance: a side under the floor exactly 12 dB from the other is dead (minor)", .balance, .minor) { m, _ in
            m.channels = sides(-48.5, -60.5) },
        .init("balance: a side under the floor 11.5 dB from the other is quieter (minor), not dead", .balance, .minor) { m, _ in
            m.channels = sides(-49, -60.5) },
        .init("balance: both sides at the floor half a dB apart is nothing", .balance, nil) { m, _ in
            m.channels = sides(-59.8, -60.3) },
        .init("balance: dual mono has no balance to judge", .balance, nil) { m, _ in
            m.channels = sides(-20, -20); m.relation = .identical },
        .init("balance: 5.1 is not judged as a stereo pair", .balance, nil) { m, _ in
            m.channelCount = 6
            m.channels = sides(-20, -40) + sides(-30, -30) + sides(-50, -50) },
    ]

    static let otherCases: [SoundGradeCase] = [
        .init("inverted channel is major", .invertedChannel, .major) { m, _ in m.relation = .inverted; m.correlation = -1 },
        .init("independent channels are not inverted", .invertedChannel, nil) { m, _ in m.correlation = -0.2 },
        .init("DC offset: exactly 1 % of full scale is nothing", .dcOffset, nil) { m, _ in m.channels[0].dcOffset = 0.01 },
        .init("DC offset: 1.01 % is minor", .dcOffset, .minor) { m, _ in m.channels[1].dcOffset = 0.0101 },
        .init("DC offset: exactly 5 % is still minor", .dcOffset, .minor) { m, _ in m.channels[0].dcOffset = 0.05 },
        .init("DC offset: 5.01 % is major", .dcOffset, .major) { m, _ in m.channels[0].dcOffset = 0.0501 },
        .init("DC offset: −6 % is major (the sign does not matter)", .dcOffset, .major) { m, _ in m.channels[1].dcOffset = -0.06 },
        .init("very quiet: exactly −36 LUFS is nothing", .veryQuiet, nil) { m, _ in m.integratedLUFS = -36 },
        .init("very quiet: −36.1 LUFS is minor", .veryQuiet, .minor) { m, _ in m.integratedLUFS = -36.1 },
        .init("very quiet: exactly −50 LUFS is still minor", .veryQuiet, .minor) { m, _ in m.integratedLUFS = -50 },
        .init("very quiet: −50.1 LUFS is major", .veryQuiet, .major) { m, _ in m.integratedLUFS = -50.1 },
        .init("very quiet: loudness not measured is nothing", .veryQuiet, nil) { m, _ in m.integratedLUFS = nil },
        .init("over full scale: exactly 0 dBTP is nothing", .overFullScale, nil) { m, _ in m.truePeakDBTP = 0 },
        .init("over full scale: +0.1 dBTP is minor", .overFullScale, .minor) { m, _ in m.truePeakDBTP = 0.1 },
        .init("over full scale: +6 dBTP is still only minor", .overFullScale, .minor) { m, _ in m.truePeakDBTP = 6 },
        .init("over full scale: true peak not measured is nothing", .overFullScale, nil) { m, _ in m.truePeakDBTP = nil },
        .init("bandwidth: a ceiling at 5.1 kHz is nothing", .narrowBandwidth, nil) { m, _ in m.spectrum?.bandwidth?.ceilingHz = 5_100 },
        .init("bandwidth: nothing above exactly 5 kHz is minor", .narrowBandwidth, .minor) { m, _ in
            m.spectrum?.bandwidth?.ceilingHz = 5_000 },
        .init("bandwidth: nothing above 3.4 kHz is still only minor", .narrowBandwidth, .minor) { m, _ in
            m.spectrum?.bandwidth?.ceilingHz = 3_400 },
        .init("bandwidth: not measured is nothing", .narrowBandwidth, nil) { m, _ in m.spectrum?.bandwidth = nil },
    ]

    static let all: [SoundGradeCase] = clipping + humCases + noiseCases + garbageCases + crackleCases + breakCases
        + stopCases + balanceCases + otherCases
}

struct SoundQualityGraderTests {

    @Test("a file with nothing wrong is A, with no findings")
    func clean() {
        let report = SoundQualityGrader.grade(SoundGradeCases.clean())
        #expect(report.grade == .a && report.notGraded == nil && report.findings.isEmpty)
        #expect(report.sentence == "A: nothing found")
    }

    @Test("design §4, every row at, below and above its threshold", arguments: SoundGradeCases.all)
    func boundary(_ c: SoundGradeCase) {
        var m = SoundGradeCases.clean()
        c.edit(&m, .default)
        let report = SoundQualityGrader.grade(m)
        let found = report.findings.filter { $0.kind == c.kind }
        #expect(found.first?.severity == c.expected, "\(report.findings)")
        #expect(found.count == (c.expected == nil ? 0 : 1))
        #expect(report.findings.count == found.count, "one change, one finding: \(report.findings)")
        let grade: SoundGrade = c.expected == nil ? .a : (c.expected == .minor ? .b : .c)
        #expect(report.grade == grade)
        for finding in found {
            #expect(!finding.sentence.isEmpty && !finding.evidence.isEmpty, "a finding carries words and numbers")
        }
    }

    @Test("the table above reaches every finding kind this build knows, at both severities where the design has both")
    func everyKindCovered() {
        let reached = Set(SoundGradeCases.all.filter { $0.expected != nil }.map(\.kind))
        #expect(reached == Set(SoundFindingKind.known))
        let majors = Set(SoundGradeCases.all.filter { $0.expected == .major }.map(\.kind))
        // design §4: "—" in the Major column.
        #expect(Set(SoundFindingKind.known).subtracting(majors) == [.overFullScale, .narrowBandwidth])
        let minors = Set(SoundGradeCases.all.filter { $0.expected == .minor }.map(\.kind))
        // design §4: "—" in the Minor column.
        #expect(Set(SoundFindingKind.known).subtracting(minors) == [.garbage, .invertedChannel])
    }

    @Test("a tuned policy moves the line: the thresholds are data")
    func tunedPolicy() {
        var m = SoundGradeCases.clean()
        m.spectrum?.noise = SoundGradeCases.noise(25)
        #expect(SoundQualityGrader.grade(m).grade == .b)
        var lenient = SoundGradePolicy()
        lenient.noiseMinorSNRDB = 20
        #expect(SoundQualityGrader.grade(m, policy: lenient).grade == .a)
        var strict = SoundGradePolicy()
        strict.noiseMajorSNRDB = 26
        #expect(SoundQualityGrader.grade(m, policy: strict).grade == .c)
    }

    @Test("a rate is per minute of a file at least a minute long: one dropout in a ten-second clip is minor, not 'six a minute'")
    func shortFileRates() {
        func graded(_ edit: (inout SoundMeasurements) -> Void) -> SoundQualityReport {
            var m = SoundGradeCases.clean()
            m.durationSeconds = 10
            m.soundingSeconds = 9
            edit(&m)
            return SoundQualityGrader.grade(m)
        }
        #expect(graded { $0.dropouts = SoundEvents(count: 1, longestSeconds: 0.02) }.findings.map(\.severity) == [.minor])
        #expect(graded { $0.dropouts = SoundEvents(count: 2, longestSeconds: 0.02) }.findings.map(\.severity) == [.major])
        #expect(graded { $0.clicks.count = 5 }.grade == .a)
        #expect(graded { $0.clicks.count = 6 }.findings.map(\.severity) == [.minor])
        #expect(graded { $0.clicks.count = 60 }.findings.map(\.severity) == [.minor])
        #expect(graded { $0.clicks.count = 61 }.findings.map(\.severity) == [.major])
        #expect(graded { $0.clicks.count = 6 }.findings.first?.sentence == "Crackle: 6 clicks a minute (6 in all)")
    }

    // MARK: The worst-finding rule

    @Test("grade = the worst finding: minors only B; any major C; majors listed first, then the table's order")
    func worstFinding() {
        var m = SoundGradeCases.clean()
        m.integratedLUFS = -40                                   // minor
        m.truePeakDBTP = 0.5                                     // minor
        var report = SoundQualityGrader.grade(m)
        #expect(report.grade == .b)
        #expect(report.findings.map(\.kind) == [.veryQuiet, .overFullScale])

        m.relation = .inverted                                   // major
        m.clicks.count = 100                                     // minor
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == .c)
        #expect(report.findings.map(\.kind) == [.invertedChannel, .crackle, .veryQuiet, .overFullScale])
        #expect(report.findings.map(\.severity) == [.major, .minor, .minor, .minor])
        #expect(report.topFinding?.kind == .invertedChannel)
        #expect(report.sentence.hasPrefix("C: ") && report.sentence.hasSuffix("(and 3 more)"))
    }

    @Test("many majors are still C (there is nothing below it)")
    func manyMajors() {
        var m = SoundGradeCases.clean()
        m.relation = .inverted
        m.spectrum?.garbage = SoundGradeCases.garbage(longest: 30, total: 30)
        m.clippedSeconds = 50
        #expect(SoundQualityGrader.grade(m).grade == .c)
        #expect(SoundQualityGrader.grade(m).findings.count == 3)
    }

    // MARK: Not graded

    @Test("not graded: no sound track, digital silence, a decode that stopped early, under a second of sound")
    func notGraded() {
        var none = SoundGradeCases.clean()
        none.hasSound = false
        // Review R3: "silent" is said from the levels — no channel reaches the programme floor.
        var silent = SoundGradeCases.clean()
        silent.soundingSeconds = 0
        silent.channels = SoundGradeCases.sides(SoundDB.floor, -60.1)
        // No sounding time but a loud channel (a clip shorter than one frame): too short, never "silent".
        var loudButUnframed = SoundGradeCases.clean()
        loudButUnframed.soundingSeconds = 0
        var stopped = SoundGradeCases.clean()
        stopped.decodeStoppedEarly = true
        stopped.clicks.count = 5_000      // a fault measured on the part that was read
        var short = SoundGradeCases.clean()
        short.soundingSeconds = 0.99
        var enough = SoundGradeCases.clean()
        enough.soundingSeconds = 1

        let expectations: [(SoundMeasurements, SoundNotGraded?)] = [
            (none, .noSound), (silent, .silent), (stopped, .decodeStoppedEarly), (short, .tooShort), (enough, nil),
            (loudButUnframed, .tooShort),
            (SoundMeasurements(spectrum: SoundSpectrumResult()), .silent), (SoundMeasurements(hasSound: false), .noSound),
            (SoundMeasurements(), .notMeasured),
        ]
        for (m, reason) in expectations {
            let report = SoundQualityGrader.grade(m)
            #expect(report.notGraded == reason)
            #expect((report.grade == nil) == (reason != nil), "a letter exactly when graded")
            if reason != nil { #expect(report.findings.isEmpty, "no letter, no findings: \(report.findings)") }
        }
        // The strongest reason wins.
        var both = stopped
        both.soundingSeconds = 0
        both.channels = []
        #expect(SoundQualityGrader.grade(both).notGraded == .decodeStoppedEarly)
        both.hasSound = false
        #expect(SoundQualityGrader.grade(both).notGraded == .noSound)
    }

    // Review R5: this test used to pin "A" here. With no spectrum, hum, hiss, garbage and bandwidth were
    // never looked for, so "A: nothing found" was a fact with no evidence behind it.
    @Test("no spectrum (the trackers did not run): no letter — 'the sound was not fully measured'")
    func withoutSpectrum() {
        var m = SoundGradeCases.clean()
        m.spectrum = nil
        var report = SoundQualityGrader.grade(m)
        #expect(report.grade == nil && report.notGraded == .notMeasured && report.findings.isEmpty)
        #expect(report.sentence == "not graded: the sound was not fully measured")
        m.relation = .inverted                 // a fault another tracker found does not make a letter either
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == nil && report.notGraded == .notMeasured)
        // The stronger reasons still win.
        m.decodeStoppedEarly = true
        #expect(SoundQualityGrader.grade(m).notGraded == .decodeStoppedEarly)
        // The stored string is stable and round-trips.
        #expect(SoundNotGraded.notMeasured.rawValue == "notMeasured")
        #expect(SoundNotGraded(rawValue: "notMeasured") == .notMeasured)
    }

    @Test("poisoned numbers (NaN, infinity, negative time, missing channels) never crash and never invent a grade A fault-free")
    func poisoned() {
        var m = SoundGradeCases.clean()
        m.durationSeconds = 0                 // a rate over zero minutes
        m.clicks.count = 3
        m.dropouts.count = 1
        var report = SoundQualityGrader.grade(m)
        #expect(report.grade == .b || report.grade == .c)
        m = SoundGradeCases.clean()
        m.channels = []                       // stereo said, no levels given
        m.integratedLUFS = .nan
        m.truePeakDBTP = .infinity
        m.clippedSeconds = .nan
        m.spectrum?.noise = SoundGradeCases.noise(.nan)
        report = SoundQualityGrader.grade(m)
        #expect(report.grade != nil)
        #expect(report.findings.contains { $0.kind == .overFullScale })
        m = SoundGradeCases.clean()
        // No usable sounding time: never a letter. Which reason is said comes from the levels (review R3):
        // loud channels → too short; no level reaching the floor (or NaN levels) → silent.
        m.soundingSeconds = -.infinity
        #expect(SoundQualityGrader.grade(m).notGraded == .tooShort)
        m.soundingSeconds = .nan
        #expect(SoundQualityGrader.grade(m).notGraded == .tooShort)
        m.channels = [SoundChannelLevel(rmsDBFS: .nan, peakDBFS: .nan), SoundChannelLevel(rmsDBFS: -80, peakDBFS: -70)]
        #expect(SoundQualityGrader.grade(m).notGraded == .silent)
    }

    // MARK: Sound that stops (review round 2)

    @Test("the sound stops: the words name the longest stretch and where; several are counted")
    func soundStopsWords() throws {
        var m = SoundGradeCases.clean()
        m.quietStretches = SoundGradeCases.quiet(1, total: 15, longest: 15)
        var finding = try #require(SoundQualityGrader.grade(m).findings.first)
        #expect(finding.kind == .soundStops && finding.severity == .minor)
        #expect(finding.sentence == "The sound stops for 15 s at 0:15")
        #expect(finding.whereSeconds == [15])
        #expect(finding.evidence.map(\.label) == ["Stretches", "Longest", "In all", "Share of the file"])
        #expect(finding.evidence.map(\.value) == ["1", "15 s", "15 s", "2.5 %"])

        m.quietStretches = SoundQuietStretches(count: 3, totalSeconds: 42.4, longestSeconds: 20.04, longestStartSeconds: 75,
                                               firstStartSeconds: [9, 40, 75])
        finding = try #require(SoundQualityGrader.grade(m).findings.first)
        #expect(finding.sentence == "The sound stops for 20 s at 1:15 (3 stretches, 42 s in all)")
        #expect(finding.whereSeconds == [9, 40, 75])
    }

    @Test("one side stops: the words name the channel, the stretch and that the other carries on")
    func oneSideStopsWords() throws {
        var m = SoundGradeCases.clean()
        m.oneSidedQuiet = [SoundQuietStretches(), SoundGradeCases.quiet(1, total: 13, longest: 12, at: 9)]
        var finding = try #require(SoundQualityGrader.grade(m).findings.first)
        #expect(finding.kind == .oneSideStops && finding.severity == .minor)
        #expect(finding.sentence == "The right channel goes quiet for 12 s at 0:09 while the left carries on")
        #expect(finding.evidence.last == SoundEvidence("Channel", "right"))

        // Both sides have stretches: the one with more quiet time is named.
        m.oneSidedQuiet = [SoundGradeCases.quiet(2, total: 40, longest: 25, at: 100), SoundGradeCases.quiet(1, total: 12, longest: 12)]
        finding = try #require(SoundQualityGrader.grade(m).findings.first)
        #expect(finding.sentence == "The left channel goes quiet for 25 s at 1:40 while the right carries on (2 stretches, 40 s in all)")
        #expect(SoundQualityGrader.grade(m).findings.count == 1, "one finding, for the worse side")

        // More than a pair: no left/right.
        m.channelCount = 6
        m.oneSidedQuiet = Array(repeating: SoundQuietStretches(), count: 6)
        m.oneSidedQuiet[2] = SoundGradeCases.quiet(1, total: 30, longest: 30, at: 60)
        finding = try #require(SoundQualityGrader.grade(m).findings.first { $0.kind == .oneSideStops })
        #expect(finding.sentence == "Channel 3 goes quiet for 30 s at 1:00 while others carry on")
    }

    @Test("a quiet stretch with numbers that are not numbers makes words, never a trap")
    func quietStretchPoison() {
        var m = SoundGradeCases.clean()
        m.quietStretches = SoundQuietStretches(count: 1, totalSeconds: .nan, longestSeconds: .infinity,
                                               longestStartSeconds: .nan, firstStartSeconds: [])
        m.durationSeconds = 0
        // A share that is not a number is no finding (NaN compares false): it is still said, as a fact.
        let report = SoundQualityGrader.grade(m)
        #expect(report.findings.isEmpty && report.grade == .a)
        #expect(report.facts.map(\.sentence) == ["The sound stops for ? s at ?"])
        m.durationSeconds = 600
        m.quietStretches = SoundQuietStretches(count: 1, totalSeconds: .infinity, longestSeconds: 20, longestStartSeconds: .infinity)
        #expect(SoundQualityGrader.grade(m).findings.first?.sentence == "The sound stops for 20 s at ?")
        m.quietStretches = SoundQuietStretches(count: 1, totalSeconds: 500, longestSeconds: .nan)
        let none = SoundQualityGrader.grade(m)
        #expect(none.findings.isEmpty && none.facts.isEmpty, "a longest stretch that is not a number: nothing is said")
    }

    /// Rick 2026-11-29: "silence for brief periods, maybe 15–20 or even 30 seconds in a video that is 1 hour
    /// long" is tolerated — observed and recorded, the person informed, not marked down.
    @Test("the tolerated tier: 30 s quiet in an hour is A with the stretch as a shown fact; over half the file is C")
    func quietFactTier() {
        var m = SoundGradeCases.clean()
        m.durationSeconds = 3_600
        m.soundingSeconds = 3_400
        m.quietStretches = SoundGradeCases.quiet(1, total: 30, longest: 30, at: 15)
        var report = SoundQualityGrader.grade(m)
        #expect(report.grade == .a && report.findings.isEmpty && report.sentence == "A: nothing found")
        #expect(report.facts == [SoundFact(kind: "quietStretches", sentence: "The sound stops for 30 s at 0:15")])
        #expect(report.quietNotes == ["The sound stops for 30 s at 0:15"])

        m.quietStretches = SoundQuietStretches(count: 3, totalSeconds: 40, longestSeconds: 15, longestStartSeconds: 15,
                                               firstStartSeconds: [15, 900, 2_000])
        m.oneSidedQuiet = [SoundQuietStretches(), SoundGradeCases.quiet(1, total: 12, longest: 12, at: 9)]
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == .a && report.findings.isEmpty)
        #expect(report.facts.map(\.kind) == ["quietStretches", "oneSideQuietStretches"])
        #expect(report.quietNotes == ["The sound stops for 15 s at 0:15 (3 stretches, 40 s in all)",
                                      "The right channel goes quiet for 12 s at 0:09 while the left carries on"])

        // Exactly 2 % of an hour (72 s) is still the fact; a second more is B with the same words, and no fact.
        m.oneSidedQuiet = []
        m.quietStretches = SoundGradeCases.quiet(2, total: 72, longest: 40)
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == .a && report.facts.map(\.kind) == ["quietStretches"])
        m.quietStretches = SoundGradeCases.quiet(2, total: 73, longest: 40)
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == .b && report.facts.isEmpty && report.quietNotes.isEmpty)
        #expect(report.findings.map(\.sentence) == ["The sound stops for 40 s at 0:15 (2 stretches, 73 s in all)"])

        // More than half the file: C — every channel, and one side.
        m.quietStretches = SoundGradeCases.quiet(1, total: 1_801, longest: 1_801, at: 1_799)
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == .c && report.findings.first?.kind == .soundStops && report.findings.first?.severity == .major)
        m.quietStretches = SoundQuietStretches()
        m.oneSidedQuiet = [SoundGradeCases.quiet(1, total: 1_801, longest: 1_801, at: 1_799), SoundQuietStretches()]
        report = SoundQualityGrader.grade(m)
        #expect(report.grade == .c && report.findings.first?.kind == .oneSideStops)

        // A tuned policy moves the line: the shares are data.
        var strict = SoundGradePolicy()
        strict.soundStopsMinorFraction = 0
        m.oneSidedQuiet = []
        m.quietStretches = SoundGradeCases.quiet(1, total: 30, longest: 30)
        #expect(SoundQualityGrader.grade(m, policy: strict).grade == .b)
    }

    @Test("a file quiet from end to end is 'not graded: silent throughout', never 'the sound stops'")
    func whollyQuietIsSilent() {
        var m = SoundGradeCases.clean()
        m.soundingSeconds = 0
        m.channels = SoundGradeCases.sides(-90, -90)
        m.quietStretches = SoundGradeCases.quiet(1, total: 600, longest: 600, at: 0)
        let report = SoundQualityGrader.grade(m)
        #expect(report.grade == nil && report.notGraded == .silent && report.findings.isEmpty)
    }

    // MARK: Facts, not faults

    @Test("several sound tracks: a shown fact beside the channel fact, on a graded AND a not-graded report; never a finding")
    func trackFact() {
        var m = SoundGradeCases.clean()
        #expect(SoundQualityGrader.grade(m).facts.isEmpty, "one track: nothing to remark on")
        m.soundTrackCount = 2
        var report = SoundQualityGrader.grade(m)
        #expect(report.grade == .a && report.findings.isEmpty)
        #expect(report.facts == [SoundFact.firstTrack(of: 2)])
        #expect(report.sentence == "A: nothing found \u{00B7} track 1 of 2")
        m.relation = .identical
        #expect(SoundQualityGrader.grade(m).facts.map(\.kind) == [SoundFact.dualMono, SoundFact.firstTrackOnly])
        // A silent first track beside another one: the words must not read as "the file is silent".
        m.soundingSeconds = 0
        m.channels = SoundGradeCases.sides(-90, -90)
        m.soundTrackCount = 3
        report = SoundQualityGrader.grade(m)
        #expect(report.notGraded == .silent && report.facts == [SoundFact.firstTrack(of: 3)])
        #expect(report.sentence == "not graded: silent throughout \u{00B7} track 1 of 3")
        // No sound track at all: there is no "track 1".
        #expect(SoundQualityGrader.grade(SoundMeasurements(hasSound: false, soundTrackCount: 0)).facts.isEmpty)
    }

    @Test("dual mono, mono and mono-in-stereo are shown facts and never lower the grade")
    func facts() {
        var dual = SoundGradeCases.clean()
        dual.relation = .identical
        dual.correlation = 1
        var report = SoundQualityGrader.grade(dual)
        #expect(report.grade == .a && report.findings.isEmpty)
        #expect(report.facts.map(\.kind) == [SoundFact.dualMono])
        #expect(report.facts.first?.sentence == "Both channels carry the same sound (dual mono)")

        var mono = SoundGradeCases.clean()
        mono.channelCount = 1
        mono.channels = [SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3)]
        mono.relation = .notEnough
        mono.correlation = nil
        report = SoundQualityGrader.grade(mono)
        #expect(report.grade == .a && report.facts.map(\.kind) == [SoundFact.mono])

        var near = SoundGradeCases.clean()
        near.correlation = 0.98
        report = SoundQualityGrader.grade(near)
        #expect(report.grade == .a && report.facts.map(\.kind) == [SoundFact.monoInStereo])
        near.correlation = 0.979
        #expect(SoundQualityGrader.grade(near).facts.isEmpty, "ordinary stereo is not remarked on")
    }

    // MARK: Words

    @Test("the hum sentence is the design's example, word for word (§8)")
    func humWords() {
        var m = SoundGradeCases.clean()
        m.spectrum?.hum = SoundHum(channel: 0, mainsHz: 60, lineDB: 31, levelDBFS: -44, underProgrammeDB: 24.2,
                                   harmonics: 3, presentFraction: 0.97)
        let finding = SoundQualityGrader.grade(m).findings.first
        #expect(finding?.sentence == "Mains hum at 60 Hz, 24 dB under the programme, through the whole file")
        m.spectrum?.hum?.presentFraction = 0.7
        m.spectrum?.hum?.mainsHz = 50
        #expect(SoundQualityGrader.grade(m).findings.first?.sentence
                == "Mains hum at 50 Hz, 24 dB under the programme, in about 70 % of the file")
        #expect(finding?.whereSeconds == nil, "the whole file: nowhere in particular to listen")
        #expect(finding?.evidence.contains(SoundEvidence("Hum level", "-44.0 dBFS")) == true)
    }

    @Test("every sentence carries its numbers")
    func sentences() {
        var m = SoundGradeCases.clean()
        m.clippedSeconds = 7.5                                    // 1.5 % of 500 s
        m.clipping = SoundEvents(count: 40, firstSeconds: [3.2, 9])
        m.spectrum?.noise = SoundGradeCases.noise(22.4)
        m.spectrum?.garbage = SoundGarbage(channel: 1, totalSeconds: 3.4, longestSeconds: 3, longestStartSeconds: 42,
                                           runs: 2, firstStartSeconds: [42, 130])
        m.clicks = SoundEvents(count: 120, firstSeconds: [1, 2])   // 12 a minute
        m.dropouts = SoundEvents(count: 3, longestSeconds: 0.04, firstSeconds: [10, 20, 30])
        m.repeatedBlocks = SoundEvents(count: 1, firstSeconds: [75])
        m.timingJumps = SoundEvents(count: 2, longestSeconds: 2.5, firstSeconds: [100, 200])
        m.channels = SoundGradeCases.sides(-20, -29)
        m.channels[0].dcOffset = 0.021
        m.integratedLUFS = -41.3
        m.truePeakDBTP = 1.26
        m.spectrum?.bandwidth?.ceilingHz = 3_940
        let report = SoundQualityGrader.grade(m)
        let words = Dictionary(uniqueKeysWithValues: report.findings.map { ($0.kind, $0.sentence) })
        #expect(words[.clipping] == "Clipped sound for 7.5 s in all (1.5 % of the sound)")
        #expect(words[.noiseFloor] == "Steady hiss: the quiet parts are only 22 dB under the loud parts")
        #expect(words[.garbage] == "Loud harsh noise for 3.0 s at 0:42 on the right channel (3.4 s in all, 2 stretches)")
        #expect(words[.crackle] == "Crackle: 12 clicks a minute (120 in all)")
        #expect(words[.dropouts] == "3 dropouts to silence, the longest 40 ms")
        #expect(words[.repeatedBlocks] == "1 replayed stretch of sound")
        #expect(words[.timingJumps] == "2 jumps in the sound's timing, the longest 2.5 s")
        #expect(words[.balance] == "The right channel is 9 dB quieter than the left")
        #expect(words[.dcOffset] == "DC offset of 2.1 % of full scale on the left channel")
        #expect(words[.veryQuiet] == "Very quiet: -41.3 LUFS")
        #expect(words[.overFullScale] == "Peaks over full scale: +1.3 dBTP")
        #expect(words[.narrowBandwidth] == "No sound above 3.9 kHz")
        #expect(report.findings.count == 12)

        let found = Dictionary(uniqueKeysWithValues: report.findings.map { ($0.kind, $0) })
        #expect(found[.garbage]?.whereSeconds == [42, 130])
        #expect(found[.clipping]?.whereSeconds == [3.2, 9])
        #expect(found[.dropouts]?.whereSeconds == [10, 20, 30])
        #expect(found[.timingJumps]?.whereSeconds == [100, 200])
        #expect(found[.veryQuiet]?.whereSeconds == nil)
    }

    // Swift's Int(Double) TRAPS (kills the process) on NaN, infinity and out-of-range values, so these go
    // at the helpers directly: a red run here is a failed expectation, not a dead test host.
    @Test("no Double → Int conversion can trap: NaN, infinity and huge numbers are clamped or written as '?'")
    func numbersNeverTrap() {
        #expect(SoundNumber.int(.nan, in: 0...10, else: 7) == 7)
        #expect(SoundNumber.int(.infinity, in: 0...10, else: 7) == 10 && SoundNumber.int(-.infinity, in: 0...10, else: 7) == 0)
        #expect(SoundNumber.int(1e300, in: 0...10, else: 7) == 10 && SoundNumber.int(-1e300, in: -3...10, else: 7) == -3)
        #expect(SoundNumber.int(3.99, in: 0...10, else: 7) == 3 && SoundNumber.int(-3.99, in: -10...10, else: 7) == -3)
        #expect(SoundNumber.int(.infinity, in: Int.min...Int.max, else: 0) == 1 << 62)
        #expect(SoundNumber.int(-1e300, in: Int.min...Int.max, else: 0) == -(1 << 62))
        #expect(SoundNumber.int(.greatestFiniteMagnitude, in: 5...5, else: 0) == 5)

        #expect(SoundWords.whole(.nan) == "?" && SoundWords.whole(.infinity) == "?" && SoundWords.whole(-.infinity) == "?")
        #expect(SoundWords.whole(24.4) == "24" && SoundWords.whole(24.5) == "25" && SoundWords.whole(-0.4) == "0")
        #expect(SoundWords.whole(-7.6) == "-8")
        #expect(SoundWords.whole(1e300).count == 301 && SoundWords.whole(1e300).hasPrefix("1000000"))
        #expect(SoundWords.whole(-1e19) == "-10000000000000000000")
        #expect(SoundWords.whole(.greatestFiniteMagnitude).count == 309)

        // The sentences that used a bare Int(): hum's "about N % of the file", and every whole-dB number.
        var m = SoundGradeCases.clean()
        m.spectrum?.hum = SoundHum(channel: 0, mainsHz: 60, lineDB: .infinity, levelDBFS: -1e300, underProgrammeDB: -1e300,
                                   harmonics: .max, presentFraction: 0.7)
        #expect(SoundQualityGrader.grade(m).findings.first?.sentence.contains("in about 70 % of the file") == true)
        m.spectrum?.noise = SoundGradeCases.noise(-1e300)
        m.clicks.count = .max
        m.channels = SoundGradeCases.sides(1e300, -1e300)
        m.durationSeconds = 1e-300
        #expect(SoundQualityGrader.grade(m).grade == .c)

        #expect(SoundWords.clock(.nan) == "?" && SoundWords.clock(.infinity) == "?" && SoundWords.clock(42) == "0:42")
        #expect(SoundWords.clock(1e300) == SoundWords.clock(1e9) && SoundWords.clock(-1e300) == "0:00")
        m = SoundGradeCases.clean()
        m.spectrum?.garbage = SoundGarbage(channel: 0, totalSeconds: 1e300, longestSeconds: 1e300, longestStartSeconds: .nan, runs: .max)
        #expect(SoundQualityGrader.grade(m).findings.first?.sentence.contains(" at ? ") == true)

        // A poisoned policy cannot trap the trackers' set-up either.
        for bad in [Double.nan, .infinity, -.infinity, 1e300, -1e300] {
            var policy = SoundGradePolicy()
            for field in SoundGradePolicy.fields { policy[keyPath: field.path] = bad }
            let spectrum = SoundSpectrum(channels: 2, sampleRate: 48_000, policy: policy)
            spectrum.feed(interleaved: [Float](repeating: 0.25, count: 2 * 20_000))
            #expect(spectrum.finish().channels.count == 2)
            #expect(SoundQualityGrader.grade(SoundGradeCases.clean(), policy: policy).notGraded != .noSound)
        }
        for rate in [Int.min, -1, 0, 1, Int.max] { #expect(SoundSpectrum.frameSize(sampleRate: rate) >= 64) }
    }

    @Test("one side dead and an inverted pair say which and what")
    func deadAndInverted() {
        var m = SoundGradeCases.clean()
        m.channels = SoundGradeCases.sides(SoundDB.floor, -20)
        #expect(SoundQualityGrader.grade(m).findings.first?.sentence
            == "Right channel only: the left channel is silent. Balance Audio can fix this")
        #expect(SoundQualityGrader.grade(m).grade == .b)
        m = SoundGradeCases.clean()
        m.relation = .inverted
        #expect(SoundQualityGrader.grade(m).findings.first?.sentence
                == "One channel is inverted: the sound cancels when played in mono")
    }

    @Test("the graded report round-trips through JSON")
    func codable() throws {
        var m = SoundGradeCases.clean()
        m.spectrum?.hum = SoundGradeCases.hum(under: 20)
        m.spectrum?.garbage = SoundGradeCases.garbage(longest: 4, total: 4)
        m.relation = .identical
        let quality = SoundQualityGrader.grade(m)
        #expect(quality.grade == .c && quality.findings.count == 2 && quality.facts.count == 1)
        let report = SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity, quality: quality,
                                      analyzedAt: Date(timeIntervalSince1970: 1_796_000_000), measurements: m)
        let back = try JSONDecoder().decode(SoundGradeReport.self, from: JSONEncoder().encode(report))
        #expect(back == report)
    }
}

/// Synthetic PCM → SoundSpectrum → SoundQualityGrader: the letter a listener
/// would give each signal.
struct SoundGradeEndToEndTests {

    private func grade(_ samples: [Float], channels: Int = 1) -> SoundQualityReport {
        SoundQualityGrader.grade(SoundFixtures.measurements(samples, channels: channels))
    }

    private func kinds(_ report: SoundQualityReport) -> [SoundFindingKind] { report.findings.map(\.kind) }

    @Test("clean speech, clean music and bright music with cymbals are A")
    func cleanIsA() {
        for (name, signal) in [("speech", SoundFixtures.speech), ("music", SoundFixtures.music),
                               ("bright music", SoundFixtures.brightMusic)] {
            let report = grade(signal)
            #expect(report.grade == .a, "\(name): \(report.findings.map(\.sentence))")
            #expect(report.facts.map(\.kind) == [SoundFact.mono])
        }
    }

    @Test("hum 20 dB under speech is B; hum 6 dB under is C; hum 45 dB under is not a finding")
    func hum() {
        let level = SoundSynth.rmsDB(SoundFixtures.speech)
        func mix(_ under: Double) -> [Float] {
            SoundSynth.mixed(SoundFixtures.speech, SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: 60, dBFS: level - under))
        }
        let minor = grade(mix(20))
        #expect(minor.grade == .b && kinds(minor) == [.hum], "\(minor.findings.map(\.sentence))")
        #expect(minor.findings.first?.sentence.hasPrefix("Mains hum at 60 Hz, ") == true)
        #expect(minor.findings.first?.sentence.hasSuffix("through the whole file") == true)
        let major = grade(mix(6))
        #expect(major.grade == .c && kinds(major) == [.hum], "\(major.findings.map(\.sentence))")
        let faint = grade(mix(45))
        #expect(faint.grade == .a, "\(faint.findings.map(\.sentence))")
    }

    @Test("hum alone is C: the hum is all there is")
    func humAlone() {
        let report = grade(SoundSynth.hum(seconds: 20, mainsHz: 50, dBFS: -30))
        #expect(report.grade == .c && kinds(report).contains(.hum))
        #expect(report.findings.first { $0.kind == .hum }?.sentence.hasPrefix("Mains hum at 50 Hz, 0 dB under") == true)
    }

    @Test("a bass note at 55 or 62 Hz in music is not a hum finding", arguments: [55.0, 62.0])
    func bassNote(hz: Double) {
        let report = grade(SoundSynth.music(seconds: SoundFixtures.seconds, seed: 21, bassHz: hz))
        #expect(report.grade == .a, "\(report.findings.map(\.sentence))")
    }

    @Test("hiss: 20 dB under the speech peaks is B, 10 dB is C")
    func hiss() throws {
        let loud = try #require(SoundFixtures.analyse(SoundFixtures.speech).noise).loudLevelDBFS
        func mix(_ snr: Double) -> [Float] {
            SoundSynth.mixed(SoundFixtures.speech, SoundSynth.hiss(seconds: SoundFixtures.seconds, seed: 31, dBFS: loud - snr))
        }
        let minor = grade(mix(20))
        #expect(minor.grade == .b && kinds(minor) == [.noiseFloor], "\(minor.findings.map(\.sentence))")
        let major = grade(mix(10))
        #expect(major.grade == .c && kinds(major) == [.noiseFloor], "\(major.findings.map(\.sentence))")
    }

    @Test("three seconds of garbage inside speech is C, and the finding says where")
    func garbage() throws {
        let report = grade(SoundSynth.replacing(SoundFixtures.speech, at: 8, with: SoundSynth.white(seconds: 3, seed: 41, amplitude: 1)))
        #expect(report.grade == .c)
        let finding = try #require(report.findings.first { $0.kind == .garbage })
        #expect(finding.severity == .major)
        #expect(abs((finding.whereSeconds?.first ?? 0) - 8) <= 0.1)
        #expect(finding.sentence.contains("at 0:08"), "\(finding.sentence)")
    }

    @Test("music cut off at 4 kHz is B: narrow bandwidth, never worse")
    func narrow() {
        let report = grade(SoundSynth.lowPassed(SoundFixtures.tapeMusic, cutoffHz: 4_000))
        #expect(report.grade == .b && kinds(report) == [.narrowBandwidth], "\(report.findings.map(\.sentence))")
    }

    @Test("digital silence is not graded: silent")
    func silence() {
        let report = grade([Float](repeating: 0, count: 5 * SoundSynth.rate))
        #expect(report.grade == nil && report.notGraded == .silent && report.findings.isEmpty)
    }

    @Test("stereo: speech left and the same speech with hum right is B, hum named on the right channel")
    func stereo() {
        let hum = SoundSynth.hum(seconds: SoundFixtures.seconds, mainsHz: 60, dBFS: SoundSynth.rmsDB(SoundFixtures.speech) - 18)
        let report = grade(SoundSynth.interleaved(SoundFixtures.speech, SoundSynth.mixed(SoundFixtures.speech, hum)), channels: 2)
        #expect(report.grade == .b && kinds(report) == [.hum], "\(report.findings.map(\.sentence))")
        #expect(report.findings.first?.evidence.contains(SoundEvidence("Channel", "right")) == true)
    }
}
