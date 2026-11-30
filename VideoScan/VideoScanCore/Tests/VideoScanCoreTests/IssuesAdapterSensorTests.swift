// IssuesAdapterSensorTests.swift — what must stay true of the Issues
// adapters and the list whatever they become (docs/design/issues.md §4, §7;
// hard rules 1 and 4): an adapter REPEATS what its analyzer said and never
// judges a number itself (one engine per verdict), nothing is declared
// "checked" without Rick's ruling, and the list's words never say "No
// issues" for a file nothing looked at.

import Foundation
import Testing
@testable import VideoScanCore

struct IssuesAdapterSensorTests {
    typealias S = IssuesSound
    typealias C = IssuesCard

    static func source(_ name: String) throws -> String {
        try #require(try IssuesStructureSensorTests.sources().first { $0.name == name }?.code, "\(name) not found")
    }

    @Test("SENSOR: the adapters do not grade — no grader, no policy threshold, no measured level is read in them")
    func adaptersDoNotJudge() throws {
        let forbidden = ["SoundQualityGrader", "SoundGradePolicy", "integratedLUFS", "rmsDBFS", "truePeakDBTP",
                         "soundingSeconds", "MediaFacts", "CheckMediaRules", "StructureDetector"]
        for name in ["SoundIssueAdapter.swift", "CheckMediaIssueAdapter.swift"] {
            let code = try Self.source(name)
            for word in forbidden { #expect(!code.contains(word), "\(name) mentions \(word)") }
        }
    }

    @Test("SENSOR: nothing is declared checked in source without a ruling (design §7: empty today)")
    func nothingDeclaredChecked() throws {
        let code = try Self.source("IssueList.swift")
        #expect(code.contains("public static let checkedThrough: [String: Int] = [:]"),
                "a declared version is Rick's ruling: add the DECISIONS line, then change this constant and this test")
        #expect(IssueDetectors.checkedThrough.isEmpty)
    }

    @Test("SENSOR: the list has no words that claim a clean file: only 'No issues found', and only after a run that looked")
    func noCleanClaimWithoutARun() throws {
        let code = try Self.source("IssueList.swift")
        #expect(code.components(separatedBy: "\"No issues found\"").count == 2, "the words are written once")
        #expect(!code.contains("\"No issues\"") && !code.contains("\"Clean\"") && !code.contains("\"OK\""))
        #expect(code.contains("\"Not checked yet\""))
    }

    @Test("TRUTH: every sentence an adapter shows is a sentence its analyzer wrote (or one of the adapter's two fixed ones)")
    func everySentenceIsTheAnalyzers() {
        let reports = [S.graded { $0.channels = SoundGradeCases.sides(-20, SoundDB.floor) },
                       S.graded { $0.spectrum?.hum = SoundGradeCases.hum(under: 5) },
                       S.graded { $0.clippedSeconds = 30 }, S.report(nil, notGraded: .silent), S.report(.a)]
        for report in reports {
            let said = Set(report.quality.findings.map(\.sentence) + report.quality.facts.map(\.sentence))
            for issue in SoundIssueAdapter.run(report).issues {
                #expect(said.contains(issue.sentence) || issue.sentence == SoundIssueAdapter.noSoundSentence, "\(issue.sentence)")
            }
        }
        let card = C.card([C.ok, C.frozen, C.repeats, C.unopenable])
        let rows = Set(card.checks.map(\.sentence))
        #expect(CheckMediaIssueAdapter.run(card).issues.allSatisfy { rows.contains($0.sentence) })
    }

    @Test("TRUTH: every number in a sound issue's sentence is in that issue's evidence (the grader's own rows)")
    func soundNumbersAreEvidence() throws {
        let reports = [S.graded { $0.channels = SoundGradeCases.sides(-20, -29) },
                       S.graded { $0.spectrum?.hum = SoundGradeCases.hum(under: 5) },
                       S.graded { $0.clippedSeconds = 30 }]
        var checked = 0
        for report in reports {
            for issue in SoundIssueAdapter.run(report).issues where issue.severity != .note {
                #expect(!issue.evidence.isEmpty, "\(issue.kind) shows no numbers")
                #expect(issue.evidence.map(\.value) == report.quality.findings.first { "sound.\($0.kind.rawValue)" == issue.kind }?
                    .evidence.map(\.value))
                checked += 1
            }
        }
        #expect(checked >= 3)
    }
}
