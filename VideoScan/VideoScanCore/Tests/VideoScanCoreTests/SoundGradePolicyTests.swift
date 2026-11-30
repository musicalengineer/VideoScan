// SoundGradePolicyTests.swift — Sound Grade's stored shapes, no signal:
// the policy's versioning (defaults pinned to the version; identity; JSON
// that tolerates a missing field) and the report's storage format (stable
// raw strings; a kind or reason a newer analyzer wrote still decodes).
// Design: docs/design/sound_grade.md §3–§4, §6–§7.

import Foundation
import Testing
@testable import VideoScanCore

/// Every stored Double property of a policy by name, read by reflection —
/// independent of the policy's own `fields` table, so the two check each other.
private func reflectedFields(_ policy: SoundGradePolicy) -> [String: Double] {
    var out: [String: Double] = [:]
    for child in Mirror(reflecting: policy).children {
        if let name = child.label, let value = child.value as? Double { out[name] = value }
    }
    return out
}

struct SoundGradePolicyTests {

    /// Policy v3, exactly (design §4; 2026-11-30, from the first corpus survey and its regrade checked by
    /// hand — preliminary). Change a
    /// default or add a field → bump `currentVersion` and this table together.
    /// What v2 changed from v1: clipMinorFraction 0.0001 → 0.001; truePeakMinorDBTP 0 → 1; noiseMinorSNRDB
    /// 30 → 20 and noiseMajorSNRDB removed (noise is minor only); quietMinorLUFS −36 → −50 and quietMajorLUFS
    /// removed (never major), with quietFactLUFS −36 for the shown fact; and the new minJudgeSeconds,
    /// noiseSteadyRangeDB, humMinSeconds, breakMinorPerMinute and breakMinorSeconds.
    /// What v3 added: breakMajorMinCount (the rate tier of major needs five events) and
    /// timingJumpTotalMajorSeconds (timing jumps of a second in all are major).
    static let version3: [String: Double] = [
        "programmeFloorDBFS": -60, "digitalSilenceDBFS": -90, "minSoundingSeconds": 1, "minJudgeSeconds": 30,
        "clipMinorFraction": 0.001, "clipMajorFraction": 0.01,
        "humLineMinDB": 20, "humHarmonicMinDB": 10, "humMinPresence": 0.6,
        "humMinorWithinDB": 30, "humMajorWithinDB": 12, "humMinSeconds": 10,
        "noisePercentile": 0.10, "noiseMinorSNRDB": 20, "noiseSteadyRangeDB": 10, "noiseMinFlatness": 0.4,
        "garbageLoudDBFS": -9, "garbageFlatness": 0.85, "garbageHighBandFraction": 0.5,
        "garbageHighBandHz": 8_000, "garbageMinRunSeconds": 0.5, "garbageMajorSeconds": 2,
        "garbageMajorFraction": 0.05,
        "crackleMinorPerMinute": 5, "crackleMajorPerMinute": 60,
        "breakMinorPerMinute": 0.2, "breakMinorSeconds": 0.5, "breakMajorPerMinute": 1, "breakMajorSeconds": 2,
        "balanceMinorDB": 6, "balanceMajorDB": 12,
        "dcMinorFraction": 0.01, "dcMajorFraction": 0.05,
        "quietFactLUFS": -36, "quietMinorLUFS": -50,
        "truePeakMinorDBTP": 1,
        "bandwidthNegligibleDB": 50, "narrowBandwidthHz": 5_000,
        "monoCorrelation": 0.98,
        // Review R1: a noise floor needs a programme above
        // it; garbage is near full scale or well over the file's own median (and its loud line rose from −20).
        "noiseMaxLoudFlatness": 0.6, "garbageOverMedianDB": 10, "garbageFullScaleDBFS": -6,
        // Review round 2: sound that stops. 10 s is the continuity
        // pass's own stretch length. Rick 2026-11-29: brief silence is tolerated — stretches totalling 2 % of
        // the file or less are a shown fact; over 2 % minor; over half the file major. Every channel, or one side.
        "quietStretchMinSeconds": 10,
        "soundStopsMinorFraction": 0.02, "soundStopsMajorFraction": 0.5,
        "oneSideStopsMinorFraction": 0.02, "oneSideStopsMajorFraction": 0.5,
        // Policy v3.
        "breakMajorMinCount": 5, "timingJumpTotalMajorSeconds": 1,
    ]

    @Test("the default policy is pinned to its version — change a default or add a field, bump the version")
    func pinned() {
        #expect(SoundGradePolicy.currentVersion == 3)
        #expect(SoundGradePolicy.default.version == 3)
        let actual = reflectedFields(.default)
        #expect(actual == Self.version3)
        for (name, value) in actual where Self.version3[name] != value {
            Issue.record("\(name): default \(value), pinned \(String(describing: Self.version3[name]))")
        }
        #expect(SoundGradePolicy.default.identity == "v3")
    }

    @Test("the fields table lists every threshold exactly once (decode, encode and identity walk it)")
    func tableIsComplete() {
        let names = SoundGradePolicy.fields.map(\.name)
        #expect(Set(names) == Set(reflectedFields(.default).keys))
        #expect(names.count == Set(names).count, "a name twice")
        for field in SoundGradePolicy.fields {
            #expect(SoundGradePolicy.default[keyPath: field.path] == Self.version3[field.name], "\(field.name)")
        }
    }

    @Test("identity: the version for the defaults, the version plus every value otherwise")
    func identity() {
        var tuned = SoundGradePolicy()
        tuned.noiseMinorSNRDB = 27
        #expect(tuned.identity.hasPrefix("v3~"))
        #expect(tuned.identity != SoundGradePolicy.default.identity)
        #expect(tuned.identity.contains("27.0"))
        var same = SoundGradePolicy()
        same.noiseMinorSNRDB = 27
        #expect(same.identity == tuned.identity)
        var other = SoundGradePolicy()
        other.noiseSteadyRangeDB = 27
        #expect(other.identity != tuned.identity, "the same number in another field is another policy")
        #expect(tuned.identity.split(separator: ",").count == SoundGradePolicy.fields.count)
    }

    @Test("identity: default values under another version number never pass for that version's defaults")
    func identityOfAnotherVersion() {
        var old = SoundGradePolicy()
        old.version = 1
        #expect(old.identity.hasPrefix("v1~"), "this build no longer holds version 1's defaults: spell the values out")
        var previous = SoundGradePolicy()
        previous.version = 2
        #expect(previous.identity.hasPrefix("v2~"), "v3's defaults under v2's number are not v2")
        var future = SoundGradePolicy()
        future.version = 4
        #expect(future.identity.hasPrefix("v4~"))
    }

    @Test("the policy round-trips through JSON")
    func codable() throws {
        var p = SoundGradePolicy()
        p.humMajorWithinDB = 9
        p.garbageMajorSeconds = 3.5
        let back = try JSONDecoder().decode(SoundGradePolicy.self, from: JSONEncoder().encode(p))
        #expect(back == p && back.identity == p.identity)
        let plain = try JSONDecoder().decode(SoundGradePolicy.self, from: JSONEncoder().encode(SoundGradePolicy.default))
        #expect(plain == .default && plain.identity == "v3")
    }

    @Test("the JSON carries the version and every field by name")
    func encodedKeys() throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SoundGradePolicy.default))
        let keys = Set((object as? [String: Any] ?? [:]).keys)
        #expect(keys == Set(Self.version3.keys).union(["version"]))
    }

    @Test("decoding JSON that lacks a field keeps that field's default (GH #542's concern)")
    func missingFieldDecodesToDefault() throws {
        let json = Data(#"{"version":3,"clipMinorFraction":0.5}"#.utf8)
        let p = try JSONDecoder().decode(SoundGradePolicy.self, from: json)
        var expected = SoundGradePolicy()
        expected.clipMinorFraction = 0.5
        #expect(p == expected)
        #expect(p.clipMajorFraction == 0.01 && p.humLineMinDB == 20 && p.narrowBandwidthHz == 5_000)

        let empty = try JSONDecoder().decode(SoundGradePolicy.self, from: Data("{}".utf8))
        #expect(empty == .default)

        // Every single field may be the missing one.
        let full = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SoundGradePolicy.default))
        let all = try #require(full as? [String: Any])
        for name in Self.version3.keys {
            var partial = all
            partial[name] = nil
            let decoded = try JSONDecoder().decode(SoundGradePolicy.self,
                                                   from: JSONSerialization.data(withJSONObject: partial))
            #expect(decoded == .default, "without \(name)")
        }
    }

    @Test("a policy written as v1 still decodes: the two fields v2 removed are ignored, and it is not taken for v2's defaults")
    func version1JSONStillDecodes() throws {
        let json = Data(#"{"version":1,"noiseMinorSNRDB":30,"noiseMajorSNRDB":15,"quietMinorLUFS":-36,"quietMajorLUFS":-50,"truePeakMinorDBTP":0,"clipMinorFraction":0.0001}"#.utf8)
        let p = try JSONDecoder().decode(SoundGradePolicy.self, from: json)
        #expect(p.version == 1 && p.noiseMinorSNRDB == 30 && p.quietMinorLUFS == -36 && p.truePeakMinorDBTP == 0)
        #expect(p.minJudgeSeconds == 30, "a field v1 did not have keeps this build's default")
        #expect(p.identity.hasPrefix("v1~") && p.identity != SoundGradePolicy.default.identity)
    }

    @Test("an unknown key in the JSON is ignored (a newer build's field)")
    func unknownKeyIgnored() throws {
        let json = Data(#"{"version":1,"someLaterThreshold":3,"dcMajorFraction":0.07}"#.utf8)
        let p = try JSONDecoder().decode(SoundGradePolicy.self, from: json)
        #expect(p.dcMajorFraction == 0.07 && p.dcMinorFraction == 0.01)
    }
}

struct SoundGradeReportTests {

    static func sampleReport() -> SoundGradeReport {
        let hum = SoundFinding(kind: .hum, severity: .minor,
                               sentence: "Mains hum at 60 Hz, 24 dB under the programme, through the whole file",
                               evidence: [SoundEvidence("Hum level", "-44.0 dBFS")])
        let garbage = SoundFinding(kind: .garbage, severity: .major, sentence: "Loud harsh noise for 3.0 s at 0:08",
                                   whereSeconds: [8.0])
        let quality = SoundQualityReport(grade: .c, findings: [garbage, hum],
                                         facts: [SoundFact(kind: SoundFact.dualMono, sentence: "Both channels carry the same sound (dual mono)")])
        var measurements = SoundMeasurements(durationSeconds: 60, soundingSeconds: 55, channelCount: 2, sampleRate: 48_000,
                                             channels: [SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3, dcOffset: 0.001),
                                                        SoundChannelLevel(rmsDBFS: -20, peakDBFS: -3)],
                                             integratedLUFS: -21, truePeakDBTP: -2.5, relation: .identical, correlation: 1)
        measurements.dropouts = SoundEvents(count: 2, longestSeconds: 0.04, firstSeconds: [3, 9])
        measurements.spectrum = SoundSpectrumResult(
            analyzedSeconds: 60, soundingSeconds: 55, channels: measurements.channels,
            hum: SoundHum(channel: 0, mainsHz: 60, lineDB: 31, levelDBFS: -44, underProgrammeDB: 24, harmonics: 3,
                          presentFraction: 0.97),
            noise: SoundNoiseFloor(channel: 0, quietLevelDBFS: -62, loudLevelDBFS: -14, snrDB: 48, quietFlatness: 0.2),
            garbage: SoundGarbage(channel: 1, totalSeconds: 3, longestSeconds: 3, longestStartSeconds: 8, runs: 1,
                                  firstStartSeconds: [8]),
            bandwidth: SoundBandwidth(channel: 0, rolloff99Hz: 6_000, ceilingHz: 15_500))
        return SoundGradeReport(policyIdentity: SoundGradePolicy.default.identity, quality: quality,
                                sync: SoundSyncReport(state: .notEnoughEvidence,
                                                      reasons: ["no original known", "no lip-sync measurement yet"]),
                                analyzedAt: Date(timeIntervalSince1970: 1_796_000_000), measurements: measurements)
    }

    @Test("the whole report round-trips through JSON")
    func codable() throws {
        let report = Self.sampleReport()
        let back = try JSONDecoder().decode(SoundGradeReport.self, from: JSONEncoder().encode(report))
        #expect(back == report)
        #expect(back.analyzerVersion == 2 && SoundGradeReport.currentAnalyzerVersion == 2)
        #expect(back.policyIdentity == "v3")

        let bare = SoundGradeReport(policyIdentity: "v1", quality: SoundQualityReport(grade: nil, notGraded: .silent),
                                    analyzedAt: Date(timeIntervalSince1970: 0))
        let bareBack = try JSONDecoder().decode(SoundGradeReport.self, from: JSONEncoder().encode(bare))
        #expect(bareBack == bare && bareBack.sync == nil && bareBack.measurements == nil)
    }

    @Test("the stored strings are pinned: finding kinds, reasons, grades, sync states, severities")
    func rawStrings() {
        #expect(SoundFindingKind.known.map(\.rawValue) == [
            "clipping", "hum", "noiseFloor", "garbage", "crackle", "dropouts", "repeatedBlocks", "timingJumps",
            "balance", "invertedChannel", "dcOffset", "veryQuiet", "overFullScale", "narrowBandwidth",
            "soundStops", "oneSideStops",
        ])
        #expect(SoundFact.firstTrackOnly == "firstTrackOnly")
        #expect(SoundFact.quietStretches == "quietStretches" && SoundFact.oneSideQuietStretches == "oneSideQuietStretches")
        // Policy v2's facts: observed, said, not marked down.
        #expect(SoundFact.quiet == "quiet" && SoundFact.steadySound == "steadySound")
        #expect(SoundFact.fewDropouts == "fewDropouts" && SoundFact.fewRepeatedBlocks == "fewRepeatedBlocks")
        #expect(SoundFact.fewTimingJumps == "fewTimingJumps")
        #expect(SoundNotGraded.names.map(\.1) == ["noSound", "silent", "decodeStoppedEarly", "tooShort", "notMeasured"])
        #expect(SoundGrade.allCases.map(\.rawValue) == ["A", "B", "C"])
        // design §7: CHECK (sync IN ('good','suspicious','intermittent','bad','notEnoughEvidence'))
        #expect(SoundSyncState.allCases.map(\.rawValue) == ["good", "suspicious", "intermittent", "bad", "notEnoughEvidence"])
        #expect(SoundFinding.Severity.allCases.map(\.rawValue) == ["minor", "major"])
        #expect(SoundChannelRelation.allCases.map(\.rawValue) == ["identical", "inverted", "independent", "notEnough"])
        #expect(SoundGrade.a < .b && SoundGrade.b < .c)
        #expect(SoundFinding.Severity.minor < .major)
    }

    @Test("a finding is stored as kind / severity / sentence / evidence / where")
    func findingKeys() throws {
        let finding = SoundFinding(kind: .garbage, severity: .major, sentence: "x", evidence: [SoundEvidence("a", "b")],
                                   whereSeconds: [8])
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(finding)) as? [String: Any]
        #expect(Set((object ?? [:]).keys) == ["kind", "severity", "sentence", "evidence", "where"])
        #expect(object?["kind"] as? String == "garbage")
        #expect(object?["severity"] as? String == "major")
    }

    @Test("a finding kind a newer analyzer wrote decodes as unknown and is written back unchanged")
    func unknownFindingKind() throws {
        let json = Data(#"{"kind":"wowAndFlutter","severity":"minor","sentence":"The pitch wobbles","evidence":[]}"#.utf8)
        let finding = try JSONDecoder().decode(SoundFinding.self, from: json)
        #expect(finding.kind == .unknown("wowAndFlutter"))
        #expect(finding.kind.rawValue == "wowAndFlutter")
        #expect(finding.severity == .minor && finding.sentence == "The pitch wobbles" && finding.whereSeconds == nil)
        let again = try JSONDecoder().decode(SoundFinding.self, from: JSONEncoder().encode(finding))
        #expect(again == finding)
        #expect(SoundFindingKind(rawValue: "hum") == .hum)
        for kind in SoundFindingKind.known { #expect(SoundFindingKind(rawValue: kind.rawValue) == kind) }
    }

    @Test("a whole report holding an unknown kind and an unknown not-graded reason still decodes")
    func unknownInsideReport() throws {
        var report = Self.sampleReport()
        report.quality.findings.append(SoundFinding(kind: .unknown("agcPumping"), severity: .major, sentence: "The level pumps"))
        let back = try JSONDecoder().decode(SoundGradeReport.self, from: JSONEncoder().encode(report))
        #expect(back.quality.findings.last?.kind == .unknown("agcPumping"))

        let json = Data(#"{"notGraded":"encryptedTrack","findings":[],"facts":[]}"#.utf8)
        let quality = try JSONDecoder().decode(SoundQualityReport.self, from: json)
        #expect(quality.grade == nil && quality.notGraded == .unknown("encryptedTrack"))
        #expect(quality.notGraded?.rawValue == "encryptedTrack")
        #expect(quality.sentence == "not graded: not graded (encryptedTrack)")
        for (reason, raw) in SoundNotGraded.names { #expect(SoundNotGraded(rawValue: raw) == reason) }
    }

    // MARK: Review R7 — every enum in the stored JSON is open

    @Test("a severity a newer analyzer wrote decodes as unknown, ranks with minor, and is written back unchanged")
    func unknownSeverity() throws {
        let json = Data(#"{"kind":"hum","severity":"info","sentence":"A faint hum","evidence":[]}"#.utf8)
        let finding = try JSONDecoder().decode(SoundFinding.self, from: json)
        #expect(finding.severity == .unknown("info") && finding.severity.rawValue == "info")
        #expect(finding.severity != .minor && finding.severity != .major, "never shown as a severity this build knows")
        #expect(finding.severity < .major && !(finding.severity < .minor) && !(SoundFinding.Severity.minor < finding.severity),
                "it sorts as minor: under major, level with minor")
        let data = try JSONEncoder().encode(finding)
        #expect((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["severity"] as? String == "info")
        #expect(try JSONDecoder().decode(SoundFinding.self, from: data) == finding)
        for severity in SoundFinding.Severity.allCases {
            #expect(SoundFinding.Severity(rawValue: severity.rawValue) == severity)
            let back = try JSONDecoder().decode(SoundFinding.Severity.self, from: JSONEncoder().encode(severity))
            #expect(back == severity)
        }
    }

    @Test("a channel relation a newer analyzer wrote decodes as notEnough; the known ones round-trip")
    func unknownRelation() throws {
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.sampleReport()))
                                  as? [String: Any])
        var measurements = try #require(object["measurements"] as? [String: Any])
        #expect(measurements["relation"] as? String == "identical")
        measurements["relation"] = "midSide"
        object["measurements"] = measurements
        let back = try JSONDecoder().decode(SoundGradeReport.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(back.measurements?.relation == .notEnough)
        var expected = Self.sampleReport()
        expected.measurements?.relation = .notEnough
        #expect(back == expected, "nothing else in the row is lost")
        for relation in SoundChannelRelation.allCases {
            #expect(try JSONDecoder().decode(SoundChannelRelation.self, from: JSONEncoder().encode(relation)) == relation)
        }
    }

    @Test("a sync state a newer analyzer wrote decodes as unknown, keeps its reasons, and is written back unchanged")
    func unknownSyncState() throws {
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.sampleReport()))
                                  as? [String: Any])
        object["sync"] = ["state": "driftingLate", "reasons": ["the sound falls 40 ms behind every minute"]]
        let data = try JSONSerialization.data(withJSONObject: object)
        let back = try JSONDecoder().decode(SoundGradeReport.self, from: data)
        #expect(back.sync?.state == .unknown("driftingLate"))
        #expect(!SoundSyncState.allCases.contains(try #require(back.sync?.state)), "never shown as a state this build knows")
        #expect(back.sync?.reasons == ["the sound falls 40 ms behind every minute"])
        #expect(back.quality == Self.sampleReport().quality, "the rest of the row still reads")
        let again = try JSONDecoder().decode(SoundGradeReport.self, from: JSONEncoder().encode(back))
        #expect(again == back && again.sync?.state.rawValue == "driftingLate")
        for state in SoundSyncState.allCases {
            #expect(SoundSyncState(rawValue: state.rawValue) == state)
            #expect(try JSONDecoder().decode(SoundSyncState.self, from: JSONEncoder().encode(state)) == state)
        }
    }

    @Test("a grade letter a newer analyzer wrote: the row decodes with NO letter, says so, and writes the letter back")
    func unknownGrade() throws {
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.sampleReport()))
                                  as? [String: Any])
        var quality = try #require(object["quality"] as? [String: Any])
        #expect(quality["grade"] as? String == "C")
        quality["grade"] = "D"
        object["quality"] = quality
        let back = try JSONDecoder().decode(SoundGradeReport.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(back.quality.grade == nil, "never shown as A, B or C")
        #expect(back.quality.unreadGrade == "D")
        #expect(back.quality.notGraded == .unknown("grade D"), "grade nil always comes with a reason")
        #expect(back.quality.sentence == "not graded here: a newer VideoScan graded this D")
        #expect(back.quality.findings == Self.sampleReport().quality.findings, "its findings still read")
        // Written back exactly as read: the letter, and no stand-in reason.
        let data = try JSONEncoder().encode(back)
        let written = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["quality"] as? [String: Any])
        #expect(written["grade"] as? String == "D" && written["notGraded"] == nil)
        #expect(try JSONDecoder().decode(SoundGradeReport.self, from: data) == back)
        // A known letter and a plain not-graded row are untouched by the hand-written coding.
        for grade in SoundGrade.allCases {
            let q = SoundQualityReport(grade: grade)
            let json = try JSONEncoder().encode(q)
            #expect(try JSONDecoder().decode(SoundQualityReport.self, from: json) == q)
            #expect((try JSONSerialization.jsonObject(with: json) as? [String: Any])?["grade"] as? String == grade.rawValue)
        }
        let silent = SoundQualityReport(grade: nil, notGraded: .silent)
        let json = try JSONEncoder().encode(silent)
        #expect(try JSONDecoder().decode(SoundQualityReport.self, from: json) == silent)
        #expect(Set(((try JSONSerialization.jsonObject(with: json) as? [String: Any]) ?? [:]).keys)
                == ["notGraded", "findings", "facts"])
    }

    @Test("a stored noise floor from before `loudFlatness` existed still decodes (the field is optional)")
    func noiseFloorWithoutLoudFlatness() throws {
        let old = Data(#"{"channel":0,"quietLevelDBFS":-62,"loudLevelDBFS":-14,"snrDB":48,"quietFlatness":0.7}"#.utf8)
        let noise = try JSONDecoder().decode(SoundNoiseFloor.self, from: old)
        #expect(noise == SoundNoiseFloor(channel: 0, quietLevelDBFS: -62, loudLevelDBFS: -14, snrDB: 48, quietFlatness: 0.7))
        #expect(noise.loudFlatness == nil)
        let new = SoundNoiseFloor(channel: 1, quietLevelDBFS: -40, loudLevelDBFS: -15, snrDB: 25, quietFlatness: 0.9,
                                  loudFlatness: 0.1)
        #expect(try JSONDecoder().decode(SoundNoiseFloor.self, from: JSONEncoder().encode(new)) == new)
    }

    @Test("stale: an older analyzer or another policy")
    func stale() {
        var report = Self.sampleReport()
        #expect(!report.isStale())
        report.analyzerVersion = 0
        #expect(report.isStale())
        report.analyzerVersion = SoundGradeReport.currentAnalyzerVersion
        var tuned = SoundGradePolicy()
        tuned.clipMajorFraction = 0.02
        #expect(report.isStale(against: tuned))
    }

    @Test("stale by analyzer version: older is stale, this one is not, a NEWER one is never stale here (review R4)",
          arguments: [(0, true), (SoundGradeReport.currentAnalyzerVersion, false),
                      (SoundGradeReport.currentAnalyzerVersion + 1, false)])
    func staleByAnalyzerVersion(version: Int, stale: Bool) {
        var report = Self.sampleReport()
        report.analyzerVersion = version
        #expect(report.isStale() == stale)
        // Another policy makes this analyzer's row stale; it cannot make a newer analyzer's row stale,
        // and an older analyzer's row is stale whatever the policy.
        var tuned = SoundGradePolicy()
        tuned.clipMajorFraction = 0.02
        #expect(report.isStale(against: tuned) == (version <= SoundGradeReport.currentAnalyzerVersion))
        report.policyIdentity = "v9"
        #expect(report.isStale() == (version <= SoundGradeReport.currentAnalyzerVersion))
    }

    @Test("the one-line summary: the letter and the worst finding, or why there is no letter")
    func summary() {
        #expect(SoundQualityReport(grade: .a).sentence == "A: nothing found")
        #expect(Self.sampleReport().quality.sentence == "C: Loud harsh noise for 3.0 s at 0:08 (and 1 more)")
        #expect(SoundQualityReport(grade: nil, notGraded: .silent).sentence == "not graded: silent throughout")
        #expect(SoundQualityReport(grade: nil, notGraded: .noSound).sentence == "not graded: no sound track")
    }

    @Test("only the first of several sound tracks heard: every one-line form says 'track 1 of N'")
    func trackNote() throws {
        let fact = SoundFact.firstTrack(of: 2)
        #expect(fact.kind == "firstTrackOnly" && fact.count == 2)
        #expect(fact.sentence == "Sound track 1 of 2 graded; the others were not listened to")
        #expect(SoundQualityReport(grade: .a, facts: [fact]).sentence == "A: nothing found \u{00B7} track 1 of 2")
        #expect(SoundQualityReport(grade: nil, notGraded: .silent, facts: [SoundFact.firstTrack(of: 3)]).sentence
                == "not graded: silent throughout \u{00B7} track 1 of 3")
        var quality = Self.sampleReport().quality
        #expect(quality.trackNote == nil)
        quality.facts.append(fact)
        #expect(quality.sentence == "C: Loud harsh noise for 3.0 s at 0:08 (and 1 more) \u{00B7} track 1 of 2")
        #expect(quality.withTrackNote("x") == "x \u{00B7} track 1 of 2")
        // The fact round-trips with its count; a row whose fact carries none still says so, without a number.
        let back = try JSONDecoder().decode(SoundQualityReport.self, from: JSONEncoder().encode(quality))
        #expect(back == quality && back.trackNote == "track 1 of 2")
        let bare = try JSONDecoder().decode(SoundFact.self, from: Data(#"{"kind":"firstTrackOnly","sentence":"s"}"#.utf8))
        #expect(bare.count == nil)
        #expect(SoundQualityReport(grade: .a, facts: [bare]).trackNote == "first track only")
    }

    @Test("measurements written before the quiet stretches and the track count existed still decode, to empty")
    func olderMeasurementsDecode() throws {
        var m = try #require(Self.sampleReport().measurements)
        m.quietStretches = SoundQuietStretches(count: 2, totalSeconds: 27, longestSeconds: 15, longestStartSeconds: 15,
                                               firstStartSeconds: [3, 15])
        m.oneSidedQuiet = [SoundQuietStretches(), SoundQuietStretches(count: 1, totalSeconds: 12, longestSeconds: 12,
                                                                      longestStartSeconds: 9, firstStartSeconds: [9])]
        m.silentPassages = 4
        m.soundTrackCount = 2
        let data = try JSONEncoder().encode(m)
        #expect(try JSONDecoder().decode(SoundMeasurements.self, from: data) == m, "the new fields round-trip")
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let added = ["quietStretches", "oneSidedQuiet", "silentPassages", "soundTrackCount"]
        for key in added { #expect(object[key] != nil, "\(key) is stored under its own name") }
        for key in added { object[key] = nil }
        let old = try JSONDecoder().decode(SoundMeasurements.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.quietStretches == SoundQuietStretches() && old.oneSidedQuiet.isEmpty)
        #expect(old.silentPassages == 0 && old.soundTrackCount == 1)
        var expected = m
        expected.quietStretches = SoundQuietStretches()
        expected.oneSidedQuiet = []
        expected.silentPassages = 0
        expected.soundTrackCount = 1
        #expect(old == expected, "everything else is read as before")
    }

    @Test("levels are finite: digital silence is the floor, never −infinity (JSON cannot hold it)")
    func finiteLevels() throws {
        #expect(SoundDB.fromPower(0) == SoundDB.floor && SoundDB.fromAmplitude(0) == SoundDB.floor)
        #expect(SoundDB.fromPower(.nan) == SoundDB.floor && SoundDB.fromPower(.infinity) == SoundDB.floor)
        #expect(SoundDB.fromPower(-1) == SoundDB.floor)
        #expect(abs(SoundDB.fromPower(0.5) + 3.0103) < 1e-3 && abs(SoundDB.fromAmplitude(0.5) + 6.0206) < 1e-3)
        #expect(SoundDB.fromPower(1e-30) == SoundDB.floor)
    }
}
