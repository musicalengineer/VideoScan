// IssuesColumnTests.swift — Issues stage 4: the Catalog table's "Issues"
// column (docs/design/issues.md §8.3; CatalogIssuesColumn.swift,
// IssueRunStore's sort keys).
//
// Dimensions (CLAUDE.md rule 8):
//   LOGIC      the cell from a content's runs (dot, count, tooltip); the
//              sort order through the table's own key path; a key changes
//              for exactly the content a commit rewrote.
//   TRUTH      the cell is the Inspector's list for the same digest; a
//              store that does not know what is stored shows a BLANK cell
//              with "stored results could not be read" — never "not
//              checked"; a file with no digest is blank and says why.
//   ISOLATION  an unreadable (poisoned) stored row is not "none found";
//              while the store is not known no content has a sort key.
//   SCALE      100,000 contents: rebuilding every key, and sorting 100,000
//              records by the column, each inside a stated budget; a cell
//              lookup is O(1).
//   SENSOR     the column is in both tables and their sort mapping; the
//              cell does no O(records) work; the launch wires the keys.
//   MEDIA      N/A — the column reads stored runs, never a file (the media
//              matrix runs through the pass, IssuesBackgroundMediaTests).
//
// Suites (filter by SUITE): IssuesColumnTests · IssuesColumnStoreTests ·
// IssuesColumnScaleTests · IssuesColumnSensorTests
// Synthetic names, digests and sentences only.

import Combine
import Foundation
import SwiftUI
import Testing
@testable import VideoScan
import VideoScanCore

private let lookedAt = Date(timeIntervalSince1970: 1_796_000_000)

private func hex(_ n: Int) -> String { String(format: "%064x", n) }

private func run(_ detector: String, _ severities: [IssueSeverity] = [], outcome: DetectorRun.Outcome = .looked,
                 version: Int = 2) -> DetectorRun {
    DetectorRun(detector: detector, version: version, policy: "v\(version)", outcome: outcome,
                issues: severities.enumerated().map {
                    MediaIssue(kind: "\(detector).synthetic\($0.offset)", severity: $0.element, sentence: "Synthetic finding \($0.offset)")
                }, analyzedAt: lookedAt)
}

/// A catalog row carrying a whole-file digest (what Full Hashes leaves).
private func record(_ name: String, digest: String?) -> VideoRecord {
    let r = VideoRecord()
    r.filename = name
    r.fullPath = "/Volumes/Synthetic/\(name)"
    r.sizeBytes = 1_000
    if let digest {
        r.contentFixity = ContentFixity(digest: digest, byteCount: 1_000,
                                        stamp: FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0))
    }
    return r
}

@Suite("Catalog Issues column — the cell and its sort key")
@MainActor
struct IssuesColumnTests {

    @Test("LOGIC + TRUTH: the cell is the Inspector's list for the same digest — its worst colour, its count, its headline")
    func cellEqualsTheInspectorsList() {
        let store = IssueRunStore()
        let runs = [run("structure", [.broken]), run("sound", [.minor, .note])]
        _ = store.keep(runs, for: hex(1))
        let list = store.list(for: hex(1))
        let inspector = IssuesSectionModel(list: list, storedKnown: store.isKnown)
        let cell = CatalogIssuesCellModel(list: list, isKnown: store.isKnown, hasDigest: true)
        #expect(cell.dot == .red && cell.text == "2")
        #expect(cell.text == String(inspector.rows.count), "the count is the Inspector's rows")
        #expect(inspector.worst == .broken)
        #expect(cell.help == "2 issues (preliminary)" && cell.help.hasPrefix(list.headline))
        #expect(store.cell(for: hex(1)) == IssueCell(list: list))
        // By digest in any letter case; a byte copy asks with the same digest.
        #expect(store.cell(for: hex(1).uppercased()) == store.cell(for: hex(1)))
    }

    @Test("LOGIC: yellow, orange, red; grey when a detector looked and found none; nothing at all when not checked")
    func dots() {
        let store = IssueRunStore()
        _ = store.keep([run("sound", [.minor])], for: hex(1))
        _ = store.keep([run("sound", [.significant])], for: hex(2))
        _ = store.keep([run("structure")], for: hex(3))
        func model(_ n: Int) -> CatalogIssuesCellModel {
            CatalogIssuesCellModel(list: store.list(for: hex(n)), isKnown: true, hasDigest: true)
        }
        #expect(model(1).dot == .yellow && model(1).text == "1")
        #expect(model(2).dot == .orange)
        #expect(model(3).dot == .grey && model(3).text.isEmpty && model(3).help == "No issues found (preliminary)")
        #expect(model(4).dot == nil && model(4).text.isEmpty && model(4).help == "Not checked yet")
        #expect(CatalogIssuesCellModel.color(.grey) != CatalogIssuesCellModel.color(.red))
    }

    @Test("TRUTH: an unknown store is a BLANK cell saying 'stored results could not be read'; no digest is blank and says why")
    func unknownAndNoDigest() {
        let empty = IssueList(runs: [])
        let unknown = CatalogIssuesCellModel(list: empty, isKnown: false, hasDigest: true)
        #expect(unknown == CatalogIssuesCellModel(dot: nil, text: "", help: "stored results could not be read"))
        #expect(!unknown.help.contains("Not checked"), "not known is never 'not checked'")
        let noDigest = CatalogIssuesCellModel(list: empty, isKnown: true, hasDigest: false)
        #expect(noDigest.dot == nil && noDigest.text.isEmpty && noDigest.help.contains("Full Hashes"))
        // Not known is blank whatever rows are still held (Codex #409 F2): only `IssueRunStore.knows` says known.
        let stale = CatalogIssuesCellModel(list: IssueList(runs: [run("structure")]), isKnown: false, hasDigest: true)
        #expect(stale.dot == nil && stale.text.isEmpty && stale.help == CatalogIssuesCellModel.unknownHelp)
    }

    @Test("ISOLATION: a content every detector failed on is a dash with its reason in the tooltip — never the grey of 'none found'")
    func nothingLooked() {
        let list = IssueList(runs: [run("structure", outcome: .failed(reason: "the stored result could not be read"))])
        let cell = CatalogIssuesCellModel(list: list, isKnown: true, hasDigest: true)
        #expect(cell.dot == nil && cell.text == "\u{2014}" && cell.help == "Could not be checked")
    }

    @Test("LOGIC: the table's own key path sorts worst first, then by count, files with none after, not checked last")
    func sortThroughTheKeyPath() throws {
        let board = IssueSortKeyBoard.shared
        // Digests no other test uses; the shared board is emptied of them afterwards.
        let base = 0x51A6E4_000
        let cells: [(String, [DetectorRun])] = [
            ("not-checked.mov", []),
            ("none.mov", [run("structure")]),
            ("minor-1.mov", [run("sound", [.minor])]),
            ("minor-3.mov", [run("sound", [.minor, .minor, .minor])]),
            ("significant.mov", [run("sound", [.significant])]),
            ("broken-1.mov", [run("structure", [.broken])]),
            ("broken-2.mov", [run("structure", [.broken, .minor])]),
        ]
        var records: [VideoRecord] = []
        for (offset, entry) in cells.enumerated() {
            let digest = hex(base + offset)
            board.set(entry.1.isEmpty ? nil : IssueCell(runs: entry.1).sortKey, for: digest)
            records.append(record(entry.0, digest: digest))
        }
        records.append(record("no-digest.mov", digest: nil))
        defer { for offset in cells.indices { board.set(nil, for: hex(base + offset)) } }

        let ascending = records.shuffled().sorted(using: [KeyPathComparator(\VideoRecord.issueSortKey),
                                                          KeyPathComparator(\VideoRecord.filename)])
        #expect(ascending.map(\.filename) == ["broken-2.mov", "broken-1.mov", "significant.mov", "minor-3.mov", "minor-1.mov",
                                              "none.mov", "no-digest.mov", "not-checked.mov"])
        #expect(records.last?.issueSortKey == IssueCell.notCheckedSortKey, "no digest: no identity, sorts as not checked")
        // The folder table maps the same column both ways.
        let column = try #require(FootageFolderSort.column(forRecord: \VideoRecord.issueSortKey))
        #expect(column.key == .issues)
        #expect(FootageFolderSort.sort(from: [KeyPathComparator(\VideoRecord.issueSortKey, order: .reverse)])
                == FootageFolders.Sort(key: .issues, ascending: false))
        var a = FootageFolders.SortKeys(), b = FootageFolders.SortKeys()
        a.issues = IssueCell(runs: [run("structure", [.broken])]).sortKey
        b.issues = IssueCell.notCheckedSortKey
        #expect(FootageFolders.Sort(key: .issues, ascending: true).precedes(a, b))
        #expect(FootageFolders.Sort(key: .issues).precedes(b, FootageFolders.SortKeys()), "a folder sorts after every file")
    }

    @Test("TRUTH: the sort key's fast path answers exactly as the one digest rule does — upper-case, archive fixity, another size, not hex")
    func fastPathEqualsTheDigestRule() throws {
        let board = IssueSortKeyBoard.shared
        let base = 0x51A6E5_000
        let canonical = hex(base)
        let key = IssueCell(runs: [run("structure", [.broken])]).sortKey
        board.set(key, for: canonical)
        defer { board.set(nil, for: canonical) }
        let stamp = FileIdentityStamp(device: 1, inode: 1, size: 1_000, mtimeNs: 0)
        func viaTheRule(_ r: VideoRecord) -> Int { board.key(for: CatalogCommit.digest(of: r)) }

        let plain = record("plain.mov", digest: canonical)
        // An upper-case stored digest (an old catalog's): the fixity as it decodes, not as init makes it.
        let upperJSON = try JSONEncoder().encode(ContentFixity(digest: canonical, byteCount: 1_000, stamp: stamp))
        let upperText = try #require(String(data: upperJSON, encoding: .utf8)).replacingOccurrences(of: canonical, with: canonical.uppercased())
        let upper = record("upper.mov", digest: nil)
        upper.contentFixity = try JSONDecoder().decode(ContentFixity.self, from: Data(upperText.utf8))
        #expect(upper.contentFixity?.digest == canonical.uppercased())
        let otherSize = record("other-size.mov", digest: canonical)
        otherSize.sizeBytes = 999
        let notHex = record("not-hex.mov", digest: String(repeating: "z", count: 64))
        let short = record("short.mov", digest: "abc123")
        let unchecked = record("unchecked.mov", digest: hex(base + 1))
        let archived = record("archived.mov", digest: nil)
        archived.archiveFixity = ArchiveFixity(digest: canonical.uppercased(), verifiedAt: lookedAt, sizeBytes: 1_000)
        let disagreeing = record("disagreeing.mov", digest: canonical)
        disagreeing.archiveFixity = ArchiveFixity(digest: hex(base + 2), verifiedAt: lookedAt, sizeBytes: 1_000)

        for r in [plain, upper, otherSize, notHex, short, unchecked, archived, disagreeing, record("none.mov", digest: nil)] {
            #expect(r.issueSortKey == viaTheRule(r), "\(r.filename)")
        }
        #expect(plain.issueSortKey == key && upper.issueSortKey == key && archived.issueSortKey == key)
        #expect(otherSize.issueSortKey == IssueCell.notCheckedSortKey && disagreeing.issueSortKey == IssueCell.notCheckedSortKey)
        #expect(IssueSortKeyBoard.isCanonicalDigest(canonical) && !IssueSortKeyBoard.isCanonicalDigest(canonical.uppercased()))
        #expect(!IssueSortKeyBoard.isCanonicalDigest(canonical + "0") && !IssueSortKeyBoard.isCanonicalDigest(""))
        for text in [canonical, canonical.uppercased(), "abc", String(repeating: "g", count: 64), String(repeating: "é", count: 32)] {
            #expect(IssueSortKeyBoard.isCanonicalDigest(text) == CatalogRecordDTO.isWholeFileDigest(text), "\(text)")
        }
    }

    @Test("LOGIC: a check the keeper refused (shown for this session) has its key — and only the changed content's key moves")
    func keysFollowSessionOnlyChecks() {
        // A keeper with no catalog behind it refuses every write: the checks show for this session only.
        let keeper = IssueStore()
        let store = IssueRunStore()
        store.adopt(keeper: keeper, changes: keeper.changes)
        store.follow(rows: keeper.rowChanges, stored: { keeper.storedDigests }, sortKeys: IssueSortKeyBoard())
        #expect(store.sortKeys.isEmpty)
        guard case .sessionOnly = store.keep([run("sound", [.minor])], for: hex(1)) else { Issue.record("expected session-only"); return }
        _ = store.keep([run("structure")], for: hex(2))
        let before = store.sortKeys.key(for: hex(2))
        #expect(store.sortKeys.key(for: hex(1)) == IssueCell(runs: [run("sound", [.minor])]).sortKey)
        _ = store.keep([run("structure", [.broken])], for: hex(1).uppercased())
        #expect(store.sortKeys.key(for: hex(1)) == IssueCell(runs: [run("sound", [.minor]), run("structure", [.broken])]).sortKey)
        #expect(store.sortKeys.key(for: hex(2)) == before)
        #expect(store.sortKeys.key(for: hex(3)) == IssueCell.notCheckedSortKey)
        #expect(store.sortKeys.key(for: nil) == IssueCell.notCheckedSortKey)
        #expect(store.sortKeys.count == 2)
    }
}

// MARK: - On catalog.sqlite

@MainActor
private func launch(_ scene: CutoverScene) async throws -> (IssueStore, IssueRunStore) {
    try await scene.launchOnSQLite()
    try #require(scene.model.catalogCutover.isSQLiteAuthority)
    let views = IssueRunStore()
    views.adopt(keeper: scene.model.issueStore, changes: scene.model.issueStore.changes)
    views.follow(rows: scene.model.issueStore.rowChanges,
                 stored: { [model = scene.model] in model.issueStore.storedDigests }, sortKeys: IssueSortKeyBoard())
    #expect(await scene.model.issueStore.load() == nil)
    return (scene.model.issueStore, views)
}

@MainActor
private func digest(_ scene: CutoverScene, _ shape: PoisonedCatalogFixture.Shape) throws -> String {
    try #require(CatalogCommit.digest(of: try scene.record(shape)))
}

@Suite("Catalog Issues column — keys follow the stored rows", .serialized)
@MainActor
struct IssuesColumnStoreTests {

    @Test("a commit moves the key of exactly the contents it rewrote; a reload rebuilds them all; the byte copy has its twin's key")
    func keysFollowTheStoredRows() async throws {
        let scene = try CutoverScene.make("issues_column_keys"); defer { scene.cleanup() }
        let (store, views) = try await launch(scene)
        let healthy = try digest(scene, .healthy), shared = try digest(scene, .curatedConflictA)
        #expect(views.sortKeys.isEmpty, "nothing stored: no content has a key")
        #expect(store.record(run("structure", [.broken]), for: healthy) == .recorded(attempts: 1))
        #expect(views.sortKeys.count == 1)
        #expect(views.sortKeys.key(for: healthy) == views.cell(for: healthy).sortKey)
        #expect(views.sortKeys.key(for: shared) == IssueCell.notCheckedSortKey)
        var changes: [IssueRowsChange] = []
        let watch = store.rowChanges.sink { changes.append($0) }
        #expect(store.record([.init(digest: shared, run: run("sound", [.minor, .minor]))]) == [.recorded(attempts: 1)])
        #expect(changes == [.contents([shared])], "invalidated by content, not wholesale")
        #expect(views.sortKeys.key(for: shared) == IssueCell(runs: [run("sound", [.minor, .minor])]).sortKey)
        // TRUTH: the other row holding the same bytes shows and sorts the same.
        let copy = try #require(CatalogCommit.digest(of: try scene.record(.curatedConflictB)))
        #expect(views.cell(for: copy) == views.cell(for: shared))
        #expect(views.sortKeys.key(for: copy) == views.sortKeys.key(for: shared))

        changes = []
        #expect(await store.load() == nil)
        #expect(changes == [.all])
        #expect(views.sortKeys.count == 2)
        #expect(views.sortKeys.key(for: healthy) == IssueCell(runs: [run("structure", [.broken])]).sortKey)
        watch.cancel()
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
    }

    @Test("ISOLATION: a poisoned stored report is not 'none found' in the column; a session-only check gives way to what is stored")
    func poisonedRowAndSessionOnly() async throws {
        let scene = try CutoverScene.make("issues_column_poison"); defer { scene.cleanup() }
        let (store, views) = try await launch(scene)
        let d = try digest(scene, .healthy)
        #expect(store.record(run("structure"), for: d) == .recorded(attempts: 1))
        #expect(views.cell(for: d).dot == .grey)
        try scene.execSQL("UPDATE issue_runs SET report = '{not json' WHERE digest = '\(d)';")
        #expect(await store.load() == nil)
        let cell = CatalogIssuesCellModel(list: views.list(for: d), isKnown: views.isKnown, hasDigest: true)
        #expect(cell.dot == nil && cell.text == "\u{2014}", "an unreadable row never reads as 'no issues'")
        #expect(cell.help == "Could not be checked")
        #expect(views.sortKeys.key(for: d) == views.cell(for: d).sortKey)
        #expect(views.sortKeys.key(for: d) > IssueCell(runs: [run("structure")]).sortKey, "after the files with none found")

        // A check the catalog refused shows for this session; a later stored answer replaces it.
        #expect(await scene.model.catalogStore.holdWrites(reason: "a test job", owner: CatalogWriteHoldOwner()) == .taken)
        guard case .sessionOnly = views.keep([run("structure", [.broken])], for: d) else {
            Issue.record("expected the keeper to refuse during the hold"); return
        }
        #expect(views.cell(for: d).dot == .red && views.sortKeys.key(for: d) < IssueCell.rankStride)
        scene.model.catalogStore.releaseWriteHold()
        #expect(store.record(run("structure", [.minor]), for: d) == .recorded(attempts: 1))
        #expect(views.cell(for: d).dot == .yellow, "what is stored now shows")
        #expect(views.sortKeys.key(for: d) == IssueCell(runs: [run("structure", [.minor])]).sortKey)
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
    }

    @Test("Codex #409 F2: a reload that FAILS after rows were read — the column goes blank ('stored results could not be read'), it does not keep saying 'No issues found'")
    func aFailedReloadBlanksTheColumn() async throws {
        let scene = try CutoverScene.make("issues_column_reload"); defer { scene.cleanup() }
        let (store, views) = try await launch(scene)
        let d = try digest(scene, .healthy)
        #expect(store.record(run("structure"), for: d) == .recorded(attempts: 1))
        #expect(CatalogIssuesCellModel(store: views, digest: d, card: nil, fileSizeBytes: 0).dot == .grey)
        // The catalog goes away under the store: the next read of the table fails.
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
        #expect(await store.load() != nil, "the reload failed")
        #expect(!views.isKnown)
        let cell = CatalogIssuesCellModel(store: views, digest: d, card: nil, fileSizeBytes: 0)
        #expect(cell == CatalogIssuesCellModel(dot: nil, text: "", help: CatalogIssuesCellModel.unknownHelp),
                "what was read before the failure is not shown as a fact: \(cell)")
        #expect(views.sortKeys.key(for: d) == IssueCell.notCheckedSortKey)
        // This session's OWN check of a content is a known measurement and still shows.
        guard case .sessionOnly = views.keep([run("sound", [.minor])], for: hex(77)) else { Issue.record("expected session-only"); return }
        #expect(CatalogIssuesCellModel(store: views, digest: hex(77), card: nil, fileSizeBytes: 0).dot == .yellow)
    }

    @Test("Codex #410 F2: after a failed reload a refused re-check shows ONLY its own runs — rows held from before the failure are never revived as known, seeded before it or after")
    func aRefusedRecheckNeverRevivesRowsFromBeforeAFailedReload() async throws {
        let scene = try CutoverScene.make("issues_column_revive"); defer { scene.cleanup() }
        let (store, views) = try await launch(scene)
        let early = try digest(scene, .healthy), late = try digest(scene, .curatedConflictA)
        #expect(store.record([.init(digest: early, run: run("structure")), .init(digest: late, run: run("structure"))])
                == [.recorded(attempts: 1), .recorded(attempts: 1)])
        // Seeded BEFORE the failure: a check the catalog refused during a hold, while the stored rows were known.
        #expect(await scene.model.catalogStore.holdWrites(reason: "a test job", owner: CatalogWriteHoldOwner()) == .taken)
        guard case .sessionOnly = views.keep([run("sound", [.minor])], for: early) else { Issue.record("expected session-only"); return }
        #expect(views.list(for: early).checks.map(\.detector) == ["sound", "structure"], "known: the stored run and this session's")
        scene.model.catalogStore.releaseWriteHold()
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
        #expect(await store.load() != nil && !views.isKnown)
        // Only this session's own measurement is still a fact.
        #expect(views.list(for: early).checks.map(\.detector) == ["sound"], "the stored row from before the failure is not shown as known")
        let earlyCell = CatalogIssuesCellModel(store: views, digest: early, card: nil, fileSizeBytes: 0)
        #expect(earlyCell.dot == .yellow && earlyCell.text == "1")
        // AFTER the failure: a re-check that could not finish, refused by the keeper.
        #expect(CatalogIssuesCellModel(store: views, digest: late, card: nil, fileSizeBytes: 0).help == CatalogIssuesCellModel.unknownHelp)
        guard case .sessionOnly = views.keep([run("structure", outcome: .failed(reason: "timed out"))], for: late) else {
            Issue.record("expected session-only"); return
        }
        let lateCell = CatalogIssuesCellModel(store: views, digest: late, card: nil, fileSizeBytes: 0)
        #expect(lateCell.dot == nil && lateCell.text == "\u{2014}" && lateCell.help == "Could not be checked",
                "the grey 'No issues found' of the row read before the failure came back: \(lateCell)")
        #expect(views.sortKeys.key(for: late) == IssueCell(runs: [run("structure", outcome: .failed(reason: "timed out"))]).sortKey)
    }

    @Test("Codex #409 F3: the cell is the Inspector's list as the Inspector builds it — the record's CURRENT report card included")
    func theCellUsesTheCurrentReportCard() async throws {
        let scene = try CutoverScene.make("issues_column_card"); defer { scene.cleanup() }
        let (store, views) = try await launch(scene)
        let rec = try scene.record(.healthy)
        let d = try digest(scene, .healthy)
        #expect(store.record(run("structure"), for: d) == .recorded(attempts: 1))
        let frozen = MediaCheck(kind: .freeze, verdict: .warning, sentence: "The picture is frozen for a stretch.",
                                evidence: [MediaEvidence("Stretches", "1")], fix: "")
        rec.mediaReportCard = MediaReportCard(tier: .full, checkedAt: lookedAt, fileSizeBytes: rec.sizeBytes, headline: "h", checks: [frozen])
        // The Inspector's own two steps.
        let inspector = IssueList(runs: IssuesSectionModel.currentRuns(stored: views.runs(for: d), card: rec.mediaReportCard,
                                                                       fileSizeBytes: rec.sizeBytes))
        #expect(inspector.count == 1 && inspector.worst == .minor)
        let cell = CatalogIssuesCellModel(store: views, digest: d, card: rec.mediaReportCard, fileSizeBytes: rec.sizeBytes)
        #expect(cell.dot == .yellow && cell.text == "1", "the column and the Inspector disagree: \(cell)")
        #expect(cell.help.hasPrefix(inspector.headline))
        // A card alone does not make a list: a file nothing has checked stays not checked.
        let other = try scene.record(.curatedConflictA)
        other.mediaReportCard = rec.mediaReportCard
        let unchecked = CatalogIssuesCellModel(store: views, digest: CatalogCommit.digest(of: other), card: other.mediaReportCard,
                                               fileSizeBytes: other.sizeBytes)
        #expect(unchecked.dot == nil && unchecked.help == "Not checked yet")
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
    }

    @Test("ISOLATION: while the store does not know what is stored, no content has a key and the cell is blank")
    func unknownStoreHasNoKeys() {
        let store = IssueStore()
        store.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issues-column"), writeRefusal: { nil },
                                            commit: { _, _ in nil }))
        let views = IssueRunStore()
        views.adopt(keeper: store, changes: store.changes)
        views.follow(rows: store.rowChanges, stored: { store.storedDigests }, sortKeys: IssueSortKeyBoard())
        #expect(!views.isKnown)
        #expect(views.sortKeys.isEmpty)
        let cell = CatalogIssuesCellModel(list: views.list(for: hex(1)), isKnown: views.isKnown, hasDigest: true)
        #expect(cell.help == CatalogIssuesCellModel.unknownHelp && cell.dot == nil && cell.text.isEmpty)
        // Once read, the keys appear.
        store.apply([IssueStore.Loaded(digest: hex(1), decoded: .init(run: run("structure", [.broken]), attempts: 1, readable: true))],
                    takenAt: store.commitEpoch)
        #expect(views.isKnown && views.sortKeys.key(for: hex(1)) < IssueCell.rankStride)
    }
}

@Suite("Catalog Issues column — scale")
@MainActor
struct IssuesColumnScaleTests {

    @Test("SCALE: 100,000 contents × 3 stored runs — every sort key rebuilt in under 3 s; 100,000 cell lookups under 2 s; 100,000 records sorted by the column under 3 s",
          .timeLimit(.minutes(3)))
    func hundredThousand() throws {
        let n = 100_000
        let store = IssueStore()
        store.attach(IssueRunCatalogBacking(repository: GRDBCatalogRepository(host: "issues-column-scale"), writeRefusal: { nil },
                                            commit: { _, _ in nil }))
        var rows: [IssueStore.Loaded] = []
        rows.reserveCapacity(n * 3)
        for i in 0..<n {
            let severities: [IssueSeverity] = i % 50 == 0 ? [.broken] : (i % 7 == 0 ? Array(repeating: .minor, count: 1 + i % 4) : [])
            for detector in ["checkMedia", "sound", "structure"] {
                rows.append(.init(digest: hex(i), decoded: .init(run: run(detector, detector == "sound" ? severities : []),
                                                                 attempts: 1, readable: true)))
            }
        }
        #expect(store.apply(rows, takenAt: store.commitEpoch))
        let board = IssueSortKeyBoard()
        let views = IssueRunStore()
        views.adopt(keeper: store, changes: store.changes)
        let clock = ContinuousClock()
        let rebuild = clock.measure {
            views.follow(rows: store.rowChanges, stored: { store.storedDigests }, sortKeys: board)
        }
        #expect(board.count == n)
        #expect(rebuild < .seconds(3), "rebuilding 100k sort keys took \(rebuild)")

        var dots = 0
        let lookups = clock.measure {
            for i in 0..<n where views.cell(for: hex(i)).dot != .grey { dots += 1 }
        }
        #expect(lookups < .seconds(2), "100k cell lookups took \(lookups)")
        #expect(dots > 0)

        // The table's key path reads the SHARED board: this test's digests only, taken off it afterwards.
        let shared = IssueSortKeyBoard.shared
        for i in 0..<n { shared.set(board.key(for: hex(i)), for: hex(i)) }
        defer { for i in 0..<n { shared.set(nil, for: hex(i)) } }
        var records = (0..<n).map { record("clip\($0).mov", digest: hex(($0 * 7_919) % n)) }
        let sort = clock.measure { records.sort(using: [KeyPathComparator(\VideoRecord.issueSortKey)]) }
        #expect(sort < .seconds(3), "sorting 100k records by the Issues column took \(sort)")
        print("[issues-column-scale] 100k contents: sort keys rebuilt in \(rebuild), 100k cell lookups in \(lookups), 100k records sorted by the column in \(sort)")
        #expect(records.first?.issueSortKey ?? .max < IssueCell.rankStride, "a broken file leads")
        #expect(records.last?.issueSortKey == IssueCell(runs: [run("structure")]).sortKey)
    }
}

@Suite("Catalog Issues column — sensors")
struct IssuesColumnSensorTests {

    @Test("the column is in both tables, in the sort mapping, and its cell reads the store by digest — nothing O(records) in a body")
    func theWiring() throws {
        let table = try SourceTree.appCode(named: "Catalog/CatalogContent+Table.swift")
        #expect(table.contains(#"TableColumn("Issues", value: \VideoRecord.issueSortKey)"#))
        #expect(table.contains("CatalogIssuesCell(store: fileOpsCenter.issueRuns, digest: CatalogCommit.digest(of: rec),"))
        #expect(table.contains("card: rec.mediaReportCard, fileSizeBytes: rec.sizeBytes)"), "the Inspector's two inputs")
        let folder = try SourceTree.appCode(named: "Catalog/CatalogContent+FolderTable.swift")
        #expect(folder.contains(#"TableColumn("Issues", value: \FootageFolderTableRow.issues)"#))
        #expect(folder.contains("issuesCell(rec)"))
        #expect(FootageFolderSort.columns.count == FootageFolders.SortKey.allCases.count, "every sort key has its column")
        #expect(Set(FootageFolders.Sort.comparators.keys) == Set(FootageFolders.SortKey.allCases))

        let column = try SourceTree.appCode(named: "Catalog/CatalogIssuesColumn.swift")
        for token in ["model.records", "for record in", ".filter {", "JSONDecoder", "FileManager", "extension VideoScanModel"] {
            #expect(!column.contains(token), "CatalogIssuesColumn.swift contains \(token)")
        }
        #expect(column.contains("IssuesSectionModel.currentRuns(stored: store.runs(for: digest), card: card, fileSizeBytes: fileSizeBytes)"),
                "the cell's one lookup, through the Inspector's own rule")
        #expect(column.contains("isKnown: store.knows(digest)"))
        let app = try SourceTree.appCode(named: "App/VideoScanApp.swift")
        #expect(app.contains("fileOpsCenter.issueRuns.follow(rows: catalogModel.issueStore.rowChanges,"))
        #expect(app.contains("sortKeys: .shared)"))
        // The sort key reads the board and nothing else: no store, no list, no JSON in a comparison.
        let key = try #require(column.range(of: "var issueSortKey: Int {"))
        let body = column[key.upperBound...].prefix(600)
        #expect(body.contains("let board = IssueSortKeyBoard.shared") && body.contains("board.key(for: CatalogCommit.digest(of: self))"))
        for token in ["IssueList", "issueRuns", "runs(for", "store."] { #expect(!body.contains(token), "the sort key reads \(token)") }
    }
}


// MARK: - REVIEW 2026-11-30 (the reviewer's tests: red on 2a6778e97, green since)

@Suite("Catalog Issues column — review 2026-11-30", .serialized)
@MainActor
struct IssuesColumnReviewTests {

    @Test("RED IssuesSectionView.swift:181 / IssueRunStore.swift:260 — after a reload that FAILS the column is blank, yet the Inspector's two steps still show the rows read before the failure for the same digest")
    func theInspectorAgreesWithABlankCell() async throws {
        let scene = try CutoverScene.make("issues_review_inspector"); defer { scene.cleanup() }
        let (store, views) = try await launch(scene)
        let d = try digest(scene, .healthy)
        #expect(store.record(run("structure"), for: d) == .recorded(attempts: 1))
        if let committer = scene.model.catalogCutover.committer { await committer.repository.close() }
        #expect(await store.load() != nil && !views.isKnown)
        let cell = CatalogIssuesCellModel(store: views, digest: d, card: nil, fileSizeBytes: 0)
        #expect(cell.help == CatalogIssuesCellModel.unknownHelp && cell.dot == nil)
        // IssuesSectionView.body, line for line.
        let runs = IssuesSectionModel.currentRuns(stored: views.runs(for: d), card: nil, fileSizeBytes: 0)
        let inspector = IssuesSectionModel(list: IssueList(runs: runs), storedKnown: views.isKnown)
        #expect(inspector.headline == IssuesSectionModel.unknownHeadline,
                "the Inspector says '\(inspector.headline)' where the column says '\(cell.help)'")
        #expect(!inspector.isChecked, "rows read before the failed reload are shown as a fact")
    }

    @Test("RED IssueRunStore.swift:281 — a session-only check evicted from the session keeper (cap 2,000) keeps its sort key: the row sorts as 'broken' while its cell is not checked")
    func anEvictedSessionCheckKeepsNoKey() {
        let keeper = IssueStore()
        let store = IssueRunStore()
        store.adopt(keeper: keeper, changes: keeper.changes)
        store.follow(rows: keeper.rowChanges, stored: { keeper.storedDigests }, sortKeys: IssueSortKeyBoard())
        for n in 1...(SessionIssueRuns.cap + 1) { _ = store.keep([run("structure", [.broken])], for: hex(n)) }
        #expect(store.cell(for: hex(1)) == .notChecked, "the oldest check was evicted")
        #expect(store.sortKeys.key(for: hex(1)) == store.cell(for: hex(1)).sortKey, "the key outlived the check it was made from")
        #expect(store.sortKeys.count == SessionIssueRuns.cap)
    }
}
