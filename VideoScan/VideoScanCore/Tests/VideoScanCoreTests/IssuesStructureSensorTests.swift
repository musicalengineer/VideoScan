// IssuesStructureSensorTests.swift — what must stay true of the `structure`
// detector whatever its rules become (docs/design/issues.md §3, §5; hard
// rule 1): it never shows a path, every number it says is in its evidence,
// and the module is pure.

import Foundation
import Testing
@testable import VideoScanCore

struct IssuesStructureSensorTests {

    /// Every number as it is written: "150", "3,742", "0.25", "19:27", "1:02:03".
    static func numbers(in text: String) throws -> Set<String> {
        let pattern = try NSRegularExpression(pattern: #"\d+(?:,\d{3})*(?:\.\d+)?(?::\d\d)*"#)
        let whole = NSRange(text.startIndex..., in: text)
        return Set(pattern.matches(in: text, range: whole).compactMap { Range($0.range, in: text).map { String(text[$0]) } })
    }

    static func runs() throws -> [(name: String, run: DetectorRun)] {
        try IssuesShapes.inputs().map { ($0.name, StructureDetector.run($0.input, now: IssuesProbe.now)) }
    }

    @Test("the shapes between them raise every kind the detector has (so the sensors below see them all)")
    func shapesCoverEveryKind() throws {
        let kinds = Set(try Self.runs().flatMap { $0.run.issues.map(\.kind) })
        #expect(kinds == ["structure.noMovieHeader", "structure.unreadable", "structure.cutShort",
                          "structure.unfinishedHeader", "structure.endApart", "structure.impossibleTiming",
                          "structure.referenceMovie", "structure.soundStartsLate",
                          "structure.soundTracks", "structure.slideshow"])
    }

    @Test("TRUTH: every number in a sentence is also in that issue's evidence")
    func everyNumberIsEvidence() throws {
        for (name, run) in try Self.runs() {
            for issue in run.issues {
                let said = try Self.numbers(in: issue.sentence)
                let shown = try Self.numbers(in: issue.evidence.map(\.value).joined(separator: " | "))
                #expect(said.isSubset(of: shown), "\(name) / \(issue.kind): \(said.subtracting(shown)) not in evidence")
                #expect(!issue.evidence.isEmpty || said.isEmpty)
            }
        }
    }

    @Test("SENSOR: no sentence, evidence value or reason ever holds a path", arguments: [
        "/Volumes/Synthetic Disk/Old Movies/clip one.mov: Invalid data found when processing input",
        "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x14f6a0b70] error opening /Volumes/Synthetic Disk/clip one.mov for input",
        "[NULL @ 0x600001234] Unable to find a suitable output format for '/Users/someone/Movies/clip.mov'",
        "Error opening input: /Volumes/Synthetic/a.mov: No such file or directory",
        "[in#0 @ 0x6000] Error opening input file /private/tmp/x y/clip.mxf.\nError opening input files: Invalid data",
        "[mov,mp4,m4a,3gp,3g2,mj2 @ 0x1] moov atom not found\n/Volumes/Synthetic/a.mov: Invalid data found",
        "\"/Volumes/Synthetic/a.mov\": could not find codec parameters",
        "relative/dir/clip.mov: Invalid data found when processing input",
        "~/Movies/clip.mov: Permission denied",
    ])
    func noPath(stderr: String) {
        for avid in [false, true] {
            let run = IssuesProbe.run(stderr: stderr, fork: 512, avid: avid)
            var shown = run.issues.flatMap { [$0.sentence] + $0.evidence.flatMap { [$0.label, $0.value] } }
            if case .notApplicable(let reason) = run.outcome { shown.append(reason) }
            if case .failed(let reason) = run.outcome { shown.append(reason) }
            #expect(!shown.isEmpty)
            for text in shown {
                #expect(!text.contains("/"), "a path (or part of one) in: \(text)")
                #expect(!text.contains("Synthetic") && !text.contains("clip") && !text.contains("0x"), "\(text)")
            }
        }
    }

    @Test("SENSOR: no shape's sentence holds a slash at all (rates are written in words, never as 30000/1001)")
    func noSlashAnywhere() throws {
        for (name, run) in try Self.runs() {
            for issue in run.issues {
                #expect(!issue.sentence.contains("/"), "\(name): \(issue.sentence)")
                #expect(!issue.sentence.isEmpty && !issue.kind.isEmpty && issue.kind.hasPrefix("structure."))
            }
        }
    }

    /// Sources/VideoScanCore/Issues/*.swift, comment lines removed.
    static func sources() throws -> [(name: String, code: String)] {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VideoScanCore/Issues")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        return try files.map { url in
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            let code = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            return (url.lastPathComponent, code.joined(separator: "\n"))
        }
    }

    @Test("SENSOR: the module is pure — no process, file, database, UI or clock of its own (design §3)")
    func pure() throws {
        // "import " + "GRDB": CatalogStoreSensorTests scans every file for that text in one piece.
        let forbidden = ["import " + "GRDB", "import AppKit", "import SwiftUI", "import AVFoundation", "Process(",
                         "FileManager", "FileHandle", "URL(", "UserDefaults", "Date()", "DispatchQueue", "Task {",
                         "Task.detached", "extension VideoScanModel", "print("]
        let sources = try Self.sources()
        // Stage 3 added the need rule and the store seam: both pure (the catalog side is in Store/ and the app).
        #expect(Set(sources.map(\.name)) == ["MediaIssue.swift", "StructureDetector.swift", "StructurePolicy.swift",
                                             "StructureWords.swift", "SoundIssueAdapter.swift",
                                             "CheckMediaIssueAdapter.swift", "IssueList.swift",
                                             "IssueRunNeed.swift", "IssueRunStoring.swift",
                                             // Stage 4: the Catalog column's cell and the background pass's rules — both pure.
                                             "IssueCell.swift", "IssueBackfillRules.swift",
                                             // 2026-11-30: how a finished header probe is read — one rule for the app and the survey; pure.
                                             "IssuesHeaderReading.swift"])
        for (name, code) in sources {
            for word in forbidden { #expect(!code.contains(word), "\(name) mentions \(word)") }
        }
    }
}
