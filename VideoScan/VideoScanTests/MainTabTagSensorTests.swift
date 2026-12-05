// MainTabTagSensorTests.swift
// Rick 2026-10-18: searching "elevator" found the archived Cape 1992
// videos, but "Show in Archive" opened Triage — ContentView switched to the
// bare tag `2`, which has been Triage since the 2026-08-19 renumbering
// (Archive is 4). `MainTab` names the tags; this sensor keeps the names and
// the tab strip's numbers in step, and keeps the archive door on the name.

import Foundation
import Testing
@testable import VideoScan

@Suite("Main window tabs — named tags match the tab strip")
struct MainTabTagSensorTests {

    private static var contentView: String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VideoScan/App/ContentView.swift")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    private static func stripTag(_ label: String) -> Int? {
        let pattern = "\\(\"\(label)\", \"[^\"]+\", (\\d+)\\)"
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = contentView
        guard let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return Int(text[r])
    }

    @Test("Archive's tag in the strip is MainTab.archive")
    func archiveTag() { #expect(Self.stripTag("Archive") == MainTab.archive.rawValue) }

    @Test("Triage's tag in the strip is MainTab.triage")
    func triageTag() { #expect(Self.stripTag("Triage") == MainTab.triage.rawValue) }

    @Test("Catalog's tag in the strip is MainTab.catalog")
    func catalogTag() { #expect(Self.stripTag("Catalog") == MainTab.catalog.rawValue) }

    @Test("Family Tree's tag in the strip is MainTab.familyTree")
    func familyTreeTag() { #expect(Self.stripTag("Family Tree") == MainTab.familyTree.rawValue) }

    @Test("Show in Archive switches by name, never by a bare number")
    func showInArchiveUsesTheName() {
        #expect(Self.contentView.contains("selectedTab = MainTab.archive.rawValue"))
    }

    // MARK: GH #334 — no bare tab number anywhere in the app

    /// Every app source file, as (path relative to the app folder, text).
    /// Worst case memory: the whole app source tree held at once, ~1,200
    /// files / ~20 MB of UTF-8 (measured 2026-12-04), for one test's life.
    private static var appSources: [(path: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VideoScan")
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var out: [(String, String)] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            out.append((String(url.path.dropFirst(root.path.count + 1)), text))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// `file:line` of every bare integer assigned to `selectedTab` or stored
    /// under the "selectedTab" key. Comment lines are skipped; `==` and the
    /// `@AppStorage … : Int = 0` declarations do not match.
    static func bareTabNumberSites(in sources: [(path: String, text: String)]) -> [String] {
        let patterns = [#"\bselectedTab\s*=\s*-?\d"#,
                        #"\.set\(\s*-?\d+\s*,\s*forKey:\s*"selectedTab""#]
        let regexes = patterns.compactMap { try? NSRegularExpression(pattern: $0) }
        var sites: [String] = []
        for (path, text) in sources {
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                let range = NSRange(line.startIndex..., in: line)
                if regexes.contains(where: { $0.firstMatch(in: line, range: range) != nil }) {
                    sites.append("\(path):\(index + 1)")
                }
            }
        }
        return sites
    }

    @Test("the sensor's patterns catch both bare forms and pass the named ones")
    func bareTabNumberPatterns() {
        // Spelled in two pieces so TestDefaultsWriteSensorTests does not read
        // these fixtures as a test writing the app's real preferences.
        let std = "UserDefaults" + ".standard"
        let bad = "selectedTab = 1\n    \(std).set(5, forKey: \"selectedTab\")\nselectedTab=4"
        let good = """
            selectedTab = MainTab.catalog.rawValue
            \(std).set(MainTab.familyTree.rawValue, forKey: "selectedTab")
            @AppStorage("selectedTab") private var selectedTab: Int = 0
            if selectedTab == 1 { }
            // selectedTab = 1
            defaults.set(destination.selectedTab, forKey: "selectedTab")
            """
        #expect(Self.bareTabNumberSites(in: [("bad.swift", bad)]) == ["bad.swift:1", "bad.swift:2", "bad.swift:3"])
        #expect(Self.bareTabNumberSites(in: [("good.swift", good)]).isEmpty)
    }

    @Test("no bare integer is assigned to selectedTab or stored under its key, in any app source")
    func noBareTabNumberIsAssigned() {
        let sources = Self.appSources
        #expect(sources.count > 500, "the walk found only \(sources.count) app sources — wrong root?")
        let sites = Self.bareTabNumberSites(in: sources)
        #expect(sites.isEmpty, "\(sites.count) bare tab number site(s): \(sites.joined(separator: ", "))")
    }

    @Test("Hallie's tab destinations are the named tags, and her table holds no bare number")
    func hallieDestinationsUseTheNames() {
        typealias Destination = HallieAppNavigation.Destination
        #expect(Destination.people.selectedTab == MainTab.people.rawValue)
        #expect(Destination.catalog.selectedTab == MainTab.catalog.rawValue)
        #expect(Destination.triage.selectedTab == MainTab.triage.rawValue)
        #expect(Destination.archive.selectedTab == MainTab.archive.rawValue)
        #expect(Destination.familyTree.selectedTab == MainTab.familyTree.rawValue)
        #expect(Destination.storage.selectedTab == MainTab.storage.rawValue)
        let text = Self.appSources.first { $0.path == "Hallie/HallieAppNavigation.swift" }?.text ?? ""
        #expect(!text.isEmpty)
        let bare = (try? NSRegularExpression(pattern: #"case \.\w+: return \d"#))?
            .numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? -1
        #expect(bare == 0, "\(bare) bare tab number(s) in HallieAppNavigation.Destination.selectedTab")
    }
}

@Suite("Archive search — the same search as the Catalog")
struct ArchiveSearchSharedSensorTests {

    private static var archiveView: String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VideoScan/Archive/ArchiveView.swift")
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    @Test("the Archive tab filters through the Catalog's search index (transcripts, captions, notes, places)")
    func archiveUsesTheSharedIndex() {
        #expect(Self.archiveView.contains("model.searchIndex.filter(records: byCategory, query: searchText)"))
    }

    @Test("a record found only by its transcript is found by the shared index")
    @MainActor
    func transcriptOnlyRecordIsFound() {
        let rec = VideoRecord()
        rec.filename = "cape-1992-edit.mov"
        rec.fullPath = "/Volumes/FamilyArchive/Breen_Family_Archive/30_Video/1990-1999/1992/cape-1992-edit.mov"
        rec.audioTranscript = "Here's the kitchen. Give them a ride in the elevator."
        let index = CatalogSearchIndex()
        index.rebuild(records: [rec])
        #expect(index.filter(records: [rec], query: "elevator").count == 1)
    }

    private static func capeItem() -> ArchiveTimelineItem {
        ArchiveTimelineItem(id: UUID(), title: "cape 1992 edit", archiveFilename: "1992-xx-xx_cape-1992-edit.mov",
                            relPath: "1990-1999/1992/1992-xx-xx_cape-1992-edit.mov", year: 1992, kind: .video,
                            durationSeconds: 600, peopleText: "", isVerified: true)
    }

    @Test("Show in Archive opens the timeline: a transcript-only match shows on it")
    func timelineShowsIndexedMatch() {
        let item = Self.capeItem()
        let tl = ArchiveTimeline.build(items: [item], matching: "elevator", indexed: [item.id])
        #expect(!tl.isEmpty)
    }

    @Test("the timeline without the index's ids still hides a non-match")
    func timelineHidesNonMatch() {
        let tl = ArchiveTimeline.build(items: [Self.capeItem()], matching: "elevator")
        #expect(tl.isEmpty)
    }

    @Test("the timeline's memo passes the Catalog's search index")
    func timelineUsesTheSharedIndex() {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VideoScan/Archive/ArchiveView+Timeline.swift")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        #expect(text.contains("indexed: indexedMatches(for: items)"))
    }
}
