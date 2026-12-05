import Testing
import Foundation
@testable import VideoScanCore

// GH #460 (2026-12-04): PersonFactOverlay.swift had three `dict[key]!`
// lookups. One test per site pins what the site did before the force unwrap
// was removed.
//
// Sites 1 and 2 took the key from the same dictionary's `keys`, so nil was
// unreachable; their tests pin the answers (which entry, which fact, a nil
// VALUE is a clear and not a missing key).
//
// Site 3 (`effective`) was NOT unreachable: `superseded(byPullAt:)` returns
// each entry's `familySearchID` FIELD, and the lookup was by dictionary KEY.
// `record` keeps the two equal, but overlay.json is a file a person can edit
// and the decoder does not compare them — an entry filed under another key
// crashed the tree load ("Unexpectedly found nil"). That is the red test.
// Synthetic people only (2026-08-03 privacy policy).

private typealias C = OverlayCharacterizationFixtures

/// A lock around the log lines (C++: a mutex-guarded std::vector<string>);
/// the store's `log` closure is @Sendable.
private final class OverlayKeyLookupLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.withLock { stored.append(line) } }
    var lines: [String] { lock.withLock { stored } }
}

struct PersonFactOverlayKeyLookupTests {

    private func entry(named fsid: String, at seconds: TimeInterval,
                       facts: [String: String?]) -> PersonFactOverlay.Entry {
        .init(familySearchID: fsid, displayName: "Person \(fsid)",
              appliedAt: Date(timeIntervalSince1970: seconds),
              facts: facts.mapValues { .init(value: $0, before: nil) })
    }

    // MARK: Site 1 — applyingFactOverlay: the entry filed under each key

    /// The person is found by the dictionary KEY and gets that key's facts,
    /// whatever the entry's own `familySearchID` field says; keys are taken
    /// in sorted order, and a key the tree does not carry is reported.
    @Test func applyUsesTheEntryFiledUnderEachKeyInKeyOrder() {
        var overlay = PersonFactOverlay()
        // Filed under Walter's ID, but the entry names Mae.
        overlay.entries["WWWW-111"] = entry(named: "MMMM-222", at: 0, facts: ["birthPlace": "Cork"])
        overlay.entries["ZZZZ-000"] = entry(named: "ZZZZ-000", at: 0, facts: ["birthPlace": "Nowhere"])
        overlay.entries["AAAA-000"] = entry(named: "AAAA-000", at: 0, facts: ["birthPlace": "Nowhere"])
        let (graph, report) = C.graph.applyingFactOverlay(overlay)
        #expect(graph.person(familySearchID: "WWWW-111")?.birthPlace == "Cork")
        #expect(graph.person(familySearchID: "MMMM-222")?.birthPlace == nil)
        #expect(report.peopleChanged == 1)
        #expect(report.fieldsChanged == 1)
        #expect(report.missingFamilySearchIDs == ["AAAA-000", "ZZZZ-000"])
    }

    // MARK: Site 2 — FactOverlayEdit.apply: the fact stored under each key

    /// Every key's own fact is applied once. A fact whose VALUE is nil is a
    /// clear (FamilySearch no longer records it), not a skipped key; an
    /// unknown key is ignored and not counted.
    @Test func eachKeyAppliesItsOwnFactAndANilValueIsAClear() {
        let g = C.graph
        var edit = GedcomFamilyGraph.FactOverlayEdit(people: g.people, families: g.familyTable)
        let changed = edit.apply([
            "birthPlace": .init(value: nil, before: "Boston"),        // clear
            "deathPlace": .init(value: "Lee", before: "Pittsfield"),
            "deathDate": .init(value: nil, before: "2008"),           // clear
            "birthDate": .init(value: "1928", before: nil),           // identical: no change
            "parents": .init(value: "@I9@", before: nil),             // unknown key
            "marriageDate:VVVV-777": .init(value: "1960", before: nil),
        ], toPersonID: "@I1@")
        #expect(changed == 4)
        let walter = edit.people["@I1@"]
        #expect(walter?.birthPlace == nil)
        #expect(walter?.deathPlace == "Lee")
        #expect(walter?.deathDate == nil)
        #expect(walter?.birthDate == "1928")
        #expect(edit.families["@F2@"]?.marriageDate == "1960")
        #expect(edit.lifeYearsChanged == ["@I1@"])
        #expect(!edit.indexStale)
    }

    // MARK: Site 3 — effective: the superseded entries' log lines

    /// The ordinary case, unchanged: a superseded entry is logged with its
    /// name, its ID and its fields in key order, then retired.
    @Test func aSupersededEntryIsLoggedWithItsFieldsAndRetired() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("person-overlay-key-ok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = OverlayKeyLookupLog()
        let store = PersonFactOverlayStore(directory: dir, log: { log.append($0) })
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = entry(named: "WWWW-111", at: 100, facts: ["deathDate": "2009", "birthDate": "1929"])
        try overlay.encoded().write(to: store.fileURL)

        let effective = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                                        now: Date(timeIntervalSince1970: 300))
        #expect(effective.entries.isEmpty)
        #expect(effective.retired.map(\.familySearchID) == ["WWWW-111"])
        #expect(log.lines == [
            "[fs-refresh] retired overlay for Person WWWW-111 (WWWW-111): applied 1970-01-01T00:01:40Z, "
                + "superseded by a full pull dated 1970-01-01T00:03:20Z; fields were birthDate, deathDate",
        ])
    }

    /// RED before #460: overlay.json holds an entry filed under a key that
    /// is not its `familySearchID` (hand-edited: lower case). `superseded`
    /// names the FIELD, `entries[field]!` was nil, and the tree load
    /// crashed. Now: no crash; the well-formed superseded entry beside it
    /// is still logged and retired; the misfiled one is said in one line
    /// and left where it is — exactly what `retire` already did with an ID
    /// it cannot find (`continue`).
    @Test func anEntryFiledUnderAnotherKeyDoesNotCrashTheSupersedeLog() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("person-overlay-key-misfiled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = OverlayKeyLookupLog()
        let store = PersonFactOverlayStore(directory: dir, log: { log.append($0) })
        var overlay = PersonFactOverlay()
        overlay.entries["mmmm-222"] = entry(named: "MMMM-222", at: 100, facts: ["birthDate": "1931"])
        overlay.entries["WWWW-111"] = entry(named: "WWWW-111", at: 100, facts: ["birthDate": "1929"])
        try overlay.encoded().write(to: store.fileURL)
        // The decoder accepts it: this is a state the file can be in.
        #expect(store.load().entries["mmmm-222"]?.familySearchID == "MMMM-222")

        let effective = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                                        now: Date(timeIntervalSince1970: 300))
        #expect(effective.retired.map(\.familySearchID) == ["WWWW-111"])
        #expect(Array(effective.entries.keys) == ["mmmm-222"], "the misfiled entry is left as found, not dropped")
        #expect(log.lines.count == 2)
        #expect(log.lines.contains { $0.hasPrefix("[fs-refresh] retired overlay for Person WWWW-111 (WWWW-111)") })
        #expect(log.lines.contains {
            $0 == "[fs-refresh] overlay.json has no entry filed under MMMM-222, which an entry older than the "
                + "full pull dated 1970-01-01T00:03:20Z names as its FamilySearch ID; that entry was not retired"
        })
        // What was recorded on disk is what was returned.
        #expect(store.load() == effective)
    }
}
