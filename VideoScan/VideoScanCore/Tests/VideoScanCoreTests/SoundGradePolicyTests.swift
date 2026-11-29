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

    /// Policy v1, exactly (design §4). Change a default or add a field → bump
    /// `currentVersion` and this table together.
    static let version1: [String: Double] = [
        "programmeFloorDBFS": -60, "digitalSilenceDBFS": -90, "minSoundingSeconds": 1,
        "clipMinorFraction": 0.0001, "clipMajorFraction": 0.01,
        "humLineMinDB": 20, "humHarmonicMinDB": 10, "humMinPresence": 0.6,
        "humMinorWithinDB": 30, "humMajorWithinDB": 12,
        "noisePercentile": 0.10, "noiseMinorSNRDB": 30, "noiseMajorSNRDB": 15, "noiseMinFlatness": 0.4,
        "garbageLoudDBFS": -20, "garbageFlatness": 0.85, "garbageHighBandFraction": 0.5,
        "garbageHighBandHz": 8_000, "garbageMinRunSeconds": 0.5, "garbageMajorSeconds": 2,
        "garbageMajorFraction": 0.05,
        "crackleMinorPerMinute": 5, "crackleMajorPerMinute": 60,
        "breakMajorPerMinute": 1, "breakMajorSeconds": 2,
        "balanceMinorDB": 6, "balanceMajorDB": 12,
        "dcMinorFraction": 0.01, "dcMajorFraction": 0.05,
        "quietMinorLUFS": -36, "quietMajorLUFS": -50,
        "truePeakMinorDBTP": 0,
        "bandwidthNegligibleDB": 50, "narrowBandwidthHz": 5_000,
        "monoCorrelation": 0.98,
    ]

    @Test("the default policy is pinned to its version — change a default or add a field, bump the version")
    func pinned() {
        #expect(SoundGradePolicy.currentVersion == 1)
        #expect(SoundGradePolicy.default.version == 1)
        let actual = reflectedFields(.default)
        #expect(actual == Self.version1)
        for (name, value) in actual where Self.version1[name] != value {
            Issue.record("\(name): default \(value), pinned \(String(describing: Self.version1[name]))")
        }
        #expect(SoundGradePolicy.default.identity == "v1")
    }

    @Test("the fields table lists every threshold exactly once (decode, encode and identity walk it)")
    func tableIsComplete() {
        let names = SoundGradePolicy.fields.map(\.name)
        #expect(Set(names) == Set(reflectedFields(.default).keys))
        #expect(names.count == Set(names).count, "a name twice")
        for field in SoundGradePolicy.fields {
            #expect(SoundGradePolicy.default[keyPath: field.path] == Self.version1[field.name], "\(field.name)")
        }
    }

    @Test("identity: the version for the defaults, the version plus every value otherwise")
    func identity() {
        var tuned = SoundGradePolicy()
        tuned.noiseMinorSNRDB = 27
        #expect(tuned.identity.hasPrefix("v1~"))
        #expect(tuned.identity != SoundGradePolicy.default.identity)
        #expect(tuned.identity.contains("27.0"))
        var same = SoundGradePolicy()
        same.noiseMinorSNRDB = 27
        #expect(same.identity == tuned.identity)
        var other = SoundGradePolicy()
        other.noiseMajorSNRDB = 27
        #expect(other.identity != tuned.identity, "the same number in another field is another policy")
        #expect(tuned.identity.split(separator: ",").count == SoundGradePolicy.fields.count)
    }

    @Test("identity: default values under another version number never pass for that version's defaults")
    func identityOfAnotherVersion() {
        var old = SoundGradePolicy()
        old.version = 0
        #expect(old.identity.hasPrefix("v0~"), "this build cannot know version 0's defaults: spell the values out")
        var future = SoundGradePolicy()
        future.version = 2
        #expect(future.identity.hasPrefix("v2~"))
    }

    @Test("the policy round-trips through JSON")
    func codable() throws {
        var p = SoundGradePolicy()
        p.humMajorWithinDB = 9
        p.garbageMajorSeconds = 3.5
        let back = try JSONDecoder().decode(SoundGradePolicy.self, from: JSONEncoder().encode(p))
        #expect(back == p && back.identity == p.identity)
        let plain = try JSONDecoder().decode(SoundGradePolicy.self, from: JSONEncoder().encode(SoundGradePolicy.default))
        #expect(plain == .default && plain.identity == "v1")
    }

    @Test("the JSON carries the version and every field by name")
    func encodedKeys() throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SoundGradePolicy.default))
        let keys = Set((object as? [String: Any] ?? [:]).keys)
        #expect(keys == Set(Self.version1.keys).union(["version"]))
    }

    @Test("decoding JSON that lacks a field keeps that field's default (GH #542's concern)")
    func missingFieldDecodesToDefault() throws {
        let json = Data(#"{"version":1,"clipMinorFraction":0.5}"#.utf8)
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
        for name in Self.version1.keys {
            var partial = all
            partial[name] = nil
            let decoded = try JSONDecoder().decode(SoundGradePolicy.self,
                                                   from: JSONSerialization.data(withJSONObject: partial))
            #expect(decoded == .default, "without \(name)")
        }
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
        #expect(back.analyzerVersion == 1 && SoundGradeReport.currentAnalyzerVersion == 1)
        #expect(back.policyIdentity == "v1")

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
        ])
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

    @Test("levels are finite: digital silence is the floor, never −infinity (JSON cannot hold it)")
    func finiteLevels() throws {
        #expect(SoundDB.fromPower(0) == SoundDB.floor && SoundDB.fromAmplitude(0) == SoundDB.floor)
        #expect(SoundDB.fromPower(.nan) == SoundDB.floor && SoundDB.fromPower(.infinity) == SoundDB.floor)
        #expect(SoundDB.fromPower(-1) == SoundDB.floor)
        #expect(abs(SoundDB.fromPower(0.5) + 3.0103) < 1e-3 && abs(SoundDB.fromAmplitude(0.5) + 6.0206) < 1e-3)
        #expect(SoundDB.fromPower(1e-30) == SoundDB.floor)
    }
}
