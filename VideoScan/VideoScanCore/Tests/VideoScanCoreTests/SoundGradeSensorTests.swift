// SoundGradeSensorTests.swift — source sensors for Sound Grade's Core half
// (docs/design/sound_grade.md §3): the module is the files the design names,
// it is pure (no process, file, database, UI or clock), and every threshold
// the grader judges by is a policy field.

import Foundation
import Testing
@testable import VideoScanCore

/// Sensor: the Core half of Sound Grade stays pure (design §3: "pure, no
/// ffmpeg, no catalog") — it is the part stage 2's engine and stage 3's
/// store are built ON, so it may know neither.
struct SoundGradeSensorTests {

    /// Sources/VideoScanCore/SoundGrade/*.swift, comment lines removed.
    static func sources() throws -> [(name: String, code: String)] {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VideoScanCore/SoundGrade")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        return try files.map { url in
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            let code = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            return (url.lastPathComponent, code.joined(separator: "\n"))
        }
    }

    @Test("the module is the six files the design names (the sync judge comes in stage 5)")
    func files() throws {
        #expect(Set(try Self.sources().map(\.name)) == [
            "SoundGradePolicy.swift", "SoundMeasurements.swift", "SoundSpectrum.swift", "SoundSpectrumTrackers.swift",
            "SoundQualityGrader.swift", "SoundGradeReport.swift",
        ])
    }

    @Test("pure: no process, no file, no database, no UI, no clock; only the spectrum files use Accelerate")
    func pure() throws {
        // "import " + "GRDB": CatalogStoreSensorTests scans every file, tests
        // included, for that text in one piece — this file must not hold it.
        let forbidden = ["import " + "GRDB", "import AppKit", "import SwiftUI", "import AVFoundation", "Process(", "ffmpeg",
                         "ffprobe", "FileManager", "FileHandle", "URL(", "UserDefaults", "Date()", "DispatchQueue",
                         "Task {", "Task.detached", "extension VideoScanModel", "print("]
        for (name, code) in try Self.sources() {
            for word in forbidden { #expect(!code.contains(word), "\(name) mentions \(word)") }
            let usesAccelerate = code.contains("import Accelerate")
            #expect(usesAccelerate == name.hasPrefix("SoundSpectrum"), "\(name): Accelerate")
        }
    }

    @Test("every threshold lives in the policy: the grader holds no number of its own beyond formatting")
    func noStrayThresholds() throws {
        let grader = try #require(try Self.sources().first { $0.name == "SoundQualityGrader.swift" }).code
        // The rules section ends where the formatting helpers begin.
        let rules = try #require(grader.components(separatedBy: "struct SoundBreakWords").first)
        // Allowed literals: 0, 1, 2 (channel indices and pair size), 6 ("of 6"
        // harmonics), 60 (seconds a minute), 0.9 and 100 (the "whole file"
        // wording) — every dB, %, second and Hz bar must come from `p.`.
        let allowed: Set<String> = ["0", "1", "2", "6", "60", "0.9", "100"]
        let pattern = try NSRegularExpression(pattern: #"(?<![A-Za-z_.\d%])\d+(?:\.\d+)?(?![\d]*[A-Za-z_])"#)
        let text = rules as NSString
        var stray: Set<String> = []
        for match in pattern.matches(in: rules, range: NSRange(location: 0, length: text.length)) {
            let literal = text.substring(with: match.range)
            if !allowed.contains(literal) { stray.insert(literal) }
        }
        #expect(stray.isEmpty, "numbers in the rules that are not policy fields: \(stray.sorted())")
    }
}
