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
    /// named the FIELD, `entries[field]!` was nil, and the tree load
    /// crashed. Now the entry filed under each key is the one judged: both
    /// are older than the pull, both are logged under their keys and
    /// retired, and the misfiled one's reason records what it called itself.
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
        #expect(effective.entries.isEmpty)
        #expect(effective.retired.map(\.familySearchID) == ["WWWW-111", "mmmm-222"])
        #expect(effective.retired.map(\.reason) == [
            "superseded by a full pull dated 1970-01-01T00:03:20Z",
            "superseded by a full pull dated 1970-01-01T00:03:20Z; filed under mmmm-222, the entry named itself MMMM-222",
        ])
        #expect(log.lines.count == 2)
        #expect(log.lines.first?.hasPrefix("[fs-refresh] retired overlay for Person WWWW-111 (WWWW-111)") == true)
        #expect(log.lines.last?.hasPrefix("[fs-refresh] retired overlay for Person MMMM-222 (mmmm-222)") == true)
        // What was recorded on disk is what was returned.
        #expect(store.load() == effective)
    }

    /// What "retired" does to a curated entry, on disk: it leaves `entries`
    /// and is appended to `retired` in the SAME overlay.json with its name,
    /// its apply date and every fact — value and `before` — unchanged,
    /// plus when and why. A cleared fact (nil value) stays a cleared fact.
    /// Read back from the file's bytes, not from the returned value.
    /// Not kept, by the existing design: the entry's undo history.
    @Test func aRetiredEntryKeepsEveryFactValueForValueInTheFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("person-overlay-retired-kept-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PersonFactOverlayStore(directory: dir)
        let facts: [String: PersonFactOverlay.Fact] = [
            "birthDate": .init(value: "12 MAR 1929", before: "1928"),
            "birthPlace": .init(value: "Cork, Ireland", before: "Boston"),
            "deathPlace": .init(value: nil, before: "Pittsfield"),
            "marriageDate:MMMM-222": .init(value: "1951", before: "1950"),
            "surname": .init(value: "Dünn", before: nil),
        ]
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = .init(familySearchID: "WWWW-111", displayName: "Walter Dunn",
                                            appliedAt: Date(timeIntervalSince1970: 100), facts: facts)
        overlay.entries["VVVV-777"] = .init(familySearchID: "VVVV-777", displayName: "Vera Kent",
                                            appliedAt: Date(timeIntervalSince1970: 250),
                                            facts: ["birthDate": .init(value: "1930", before: nil)])
        try overlay.encoded().write(to: store.fileURL)

        _ = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                            now: Date(timeIntervalSince1970: 300))
        let onDisk = try PersonFactOverlay.decode(Data(contentsOf: store.fileURL))
        #expect(onDisk.entries == ["VVVV-777": overlay.entries["VVVV-777"]], "the newer entry is untouched")
        #expect(onDisk.retired == [PersonFactOverlay.RetiredEntry(
            familySearchID: "WWWW-111", displayName: "Walter Dunn",
            appliedAt: Date(timeIntervalSince1970: 100), facts: facts,
            retiredAt: Date(timeIntervalSince1970: 300),
            reason: "superseded by a full pull dated 1970-01-01T00:03:20Z")])
        // A viewer (cannot write) applies none of it and leaves the file alone.
        try overlay.encoded().write(to: store.fileURL)
        let before = try Data(contentsOf: store.fileURL)
        let viewed = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: false)
        #expect(Array(viewed.entries.keys) == ["VVVV-777"])
        #expect(try Data(contentsOf: store.fileURL) == before)
    }
}

// MARK: - Superseded is decided by KEY (review of 054bcc0ca, 2026-12-04)
//
// The reviewer's two red tests, adopted as written. They pin
// `superseded(byPullAt:)` against the file's own contract ("an overlay can
// never fight a fresh pull"; "entries older than that pull are superseded:
// never applied"): the entry filed under a key is the one judged, by its own
// date, whatever its `familySearchID` field says.

struct PersonFactOverlaySupersedeByKeyTests {

    private func store() throws -> (PersonFactOverlayStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reviewer-night-h-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (PersonFactOverlayStore(directory: dir), dir)
    }

    /// An entry filed under Walter's KEY whose `familySearchID` field was
    /// mistyped by hand, applied BEFORE the newest full pull. It is
    /// superseded, so the tree must show the pull's birth place (Boston).
    /// On 054bcc0ca it is left in `entries` and still applied (Cork).
    @Test func aSupersededEntryWhoseFieldWasMistypedIsNotApplied() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = .init(familySearchID: "WWWW-11", displayName: "Walter Dunn",
                                            appliedAt: Date(timeIntervalSince1970: 100),
                                            facts: ["birthPlace": .init(value: "Cork", before: "Boston")])
        try overlay.encoded().write(to: store.fileURL)

        let effective = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                                        now: Date(timeIntervalSince1970: 300))
        let (graph, report) = C.graph.applyingFactOverlay(effective)
        #expect(graph.person(familySearchID: "WWWW-111")?.birthPlace == "Boston",
                "a fact older than the newest full pull is still laid over the tree")
        #expect(report.fieldsChanged == 0)
        #expect(effective.entries.isEmpty, "the superseded entry was not retired")
    }

    /// Two entries name the same ID in their FIELD; only the misfiled one is
    /// older than the pull. `superseded` returns the field, so the FRESH
    /// entry filed under that key is the one retired (and the log line says
    /// an entry applied AFTER the pull was superseded by it).
    @Test func aFreshEntryIsNotRetiredBecauseAnotherEntryNamesItsID() throws {
        let (store, dir) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = .init(familySearchID: "WWWW-111", displayName: "Walter Dunn",
                                            appliedAt: Date(timeIntervalSince1970: 300),      // newer than the pull
                                            facts: ["birthPlace": .init(value: "Cork", before: "Boston")])
        overlay.entries["wwww-111"] = .init(familySearchID: "WWWW-111", displayName: "Walter Dunn (old)",
                                            appliedAt: Date(timeIntervalSince1970: 100),      // older than the pull
                                            facts: ["birthPlace": .init(value: "Lee", before: "Boston")])
        try overlay.encoded().write(to: store.fileURL)

        let effective = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                                        now: Date(timeIntervalSince1970: 400))
        #expect(effective.entries["WWWW-111"]?.facts["birthPlace"]?.value == "Cork",
                "an entry applied after the newest pull was retired")
        #expect(effective.entries["wwww-111"] == nil, "the entry older than the pull was kept")
    }
}

// MARK: - Codex #429 on 054bcc0ca (2026-12-04): its two P1 inputs
//
// Same root cause as the reviewer's tests above (superseded by FIELD). The
// first three were RED on 054bcc0ca. The last is a KNOWN ISSUE, older than
// this branch: `RetiredEntry` has no slot for an entry's undo history, and
// one ID slot where a misfiled entry has two (its key and its field), so a
// retired entry is not recorded whole. Closing it changes overlay.json's
// stored format, which is Rick's to approve.

struct PersonFactOverlayCodex429Tests {

    private func store(_ tag: String) throws -> PersonFactOverlayStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("person-overlay-codex429-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return PersonFactOverlayStore(directory: dir)
    }

    private func entry(_ field: String, at seconds: TimeInterval, _ facts: [String: String],
                       history: [PersonFactOverlay.Snapshot] = []) -> PersonFactOverlay.Entry {
        .init(familySearchID: field, displayName: "Person \(field)", appliedAt: Date(timeIntervalSince1970: seconds),
              facts: facts.mapValues { .init(value: $0, before: nil) }, history: history)
    }

    /// P1-1: an entry NEWER than the pull is never retired, whatever another
    /// entry's field says — after a save and a reload it equals its original
    /// value, undo history included. The two older entries are retired
    /// under their own keys.
    @Test func aCorrectionNewerThanThePullSurvivesWholeWhateverOtherEntriesNameIt() throws {
        let store = try store("fresh")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let earlier = PersonFactOverlay.Snapshot(appliedAt: Date(timeIntervalSince1970: 250),
                                                 facts: ["birthDate": .init(value: "1930", before: "1882")])
        let fresh = entry("MMMM-222", at: 300, ["birthDate": "1931"], history: [earlier])
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = entry("MMMM-222", at: 100, ["birthDate": "1900"])
        overlay.entries["MMMM-222"] = fresh
        overlay.entries["vvvv-777"] = entry("VVVV-777", at: 100, ["birthDate": "1920"])
        try overlay.encoded().write(to: store.fileURL)

        let effective = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                                        now: Date(timeIntervalSince1970: 400))
        let reloaded = store.load()
        #expect(reloaded.entries == ["MMMM-222": fresh], "the correction newer than the pull changed on disk")
        #expect(effective.entries == ["MMMM-222": fresh])
        #expect(reloaded.retired.map(\.familySearchID) == ["WWWW-111", "vvvv-777"])
    }

    /// P1-1, two-entry variant: both older than the pull, each naming
    /// another ID in its field. Each is retired under ITS OWN key with its
    /// own name, date and facts; neither is recorded under the other's.
    @Test func twoMisfiledOldEntriesAreEachRetiredUnderTheirOwnKey() throws {
        let store = try store("two")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = entry("MMMM-222", at: 100, ["birthDate": "1900"])
        overlay.entries["MMMM-222"] = entry("VVVV-777", at: 100, ["birthDate": "1931"])
        try overlay.encoded().write(to: store.fileURL)

        _ = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                            now: Date(timeIntervalSince1970: 400))
        let reloaded = store.load()
        #expect(reloaded.entries.isEmpty)
        let reason = "superseded by a full pull dated 1970-01-01T00:03:20Z"
        #expect(reloaded.retired == [
            .init(familySearchID: "MMMM-222", displayName: "Person VVVV-777", appliedAt: Date(timeIntervalSince1970: 100),
                  facts: ["birthDate": .init(value: "1931", before: nil)], retiredAt: Date(timeIntervalSince1970: 400),
                  reason: reason + "; filed under MMMM-222, the entry named itself VVVV-777"),
            .init(familySearchID: "WWWW-111", displayName: "Person MMMM-222", appliedAt: Date(timeIntervalSince1970: 100),
                  facts: ["birthDate": .init(value: "1900", before: nil)], retiredAt: Date(timeIntervalSince1970: 400),
                  reason: reason + "; filed under WWWW-111, the entry named itself MMMM-222"),
        ])
    }

    /// P1-2: a stale entry filed under Walter's key (its field names Mae)
    /// is not APPLIED — with a writable store, and with one that cannot
    /// write, where the file is also left byte for byte as it was.
    @Test func aStaleMisfiledEntryIsNotAppliedWritableOrNot() throws {
        for canWrite in [true, false] {
            let store = try store("stale-\(canWrite)")
            defer { try? FileManager.default.removeItem(at: store.directory) }
            var overlay = PersonFactOverlay()
            overlay.entries["WWWW-111"] = entry("MMMM-222", at: 100, ["birthPlace": "Cork"])
            try overlay.encoded().write(to: store.fileURL)
            let before = try Data(contentsOf: store.fileURL)

            let effective = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: canWrite,
                                            now: Date(timeIntervalSince1970: 400))
            let (graph, report) = OverlayCharacterizationFixtures.graph.applyingFactOverlay(effective)
            #expect(graph.person(familySearchID: "WWWW-111")?.birthPlace == "Boston", "canWrite \(canWrite)")
            #expect(report.fieldsChanged == 0, "canWrite \(canWrite)")
            if !canWrite {
                #expect(try Data(contentsOf: store.fileURL) == before, "a store that cannot write changed the file")
            }
        }
    }

    /// KNOWN ISSUE (older than this branch; needs a format change Rick
    /// approves): a retired entry is not recorded WHOLE. Its facts, name
    /// and apply date are kept; its undo history has nowhere to go and is
    /// gone from the file after the save. When `RetiredEntry` can hold it,
    /// this test starts passing and the `withKnownIssue` comes off.
    @Test func aRetiredEntrysUndoHistoryIsStillInTheFile() throws {
        let store = try store("history")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let earlier = PersonFactOverlay.Snapshot(appliedAt: Date(timeIntervalSince1970: 50),
                                                 facts: ["birthPlace": .init(value: "ONLY-IN-HISTORY", before: "Boston")])
        var overlay = PersonFactOverlay()
        overlay.entries["WWWW-111"] = entry("WWWW-111", at: 100, ["birthPlace": "Cork"], history: [earlier])
        try overlay.encoded().write(to: store.fileURL)
        #expect(try String(contentsOf: store.fileURL, encoding: .utf8).contains("ONLY-IN-HISTORY"))

        _ = store.effective(newestPullAt: Date(timeIntervalSince1970: 200), canWrite: true,
                            now: Date(timeIntervalSince1970: 400))
        let saved = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(saved.contains("Cork"), "the retired entry's fact is kept")
        withKnownIssue("RetiredEntry has no slot for an entry's undo history (format change: Rick's)") {
            #expect(saved.contains("ONLY-IN-HISTORY"))
        }
    }
}
