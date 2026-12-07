// PeopleStoreGapsTests.swift
// GH #564 — three gaps left after #550 (People store).
//
//   1. The Inspector's Family Tags picker read every profile.json from a
//      property `body` reads (rule 5). SENSOR: its source names no disk
//      reader and reads the in-memory roster — RED before the fix.
//   2. A viewer sync swap that threw half way posted no PeopleStoreChange:
//      CatalogSyncTests.swift, `aSwapThatThrowsHalfWayStillPostsThePeopleChange`.
//   3. POIProfile.listAll() persisted a minted uuid with no ViewerWriteGuard,
//      and listAll runs on every app activation through the roster. On a
//      viewer it must not write — RED before the fix.
//
// Suites (filter by SUITE): InspectorFamilyTagsSourceSensorTests,
// ListAllViewerWriteGuardTests

import Foundation
import os
import Testing
@testable import VideoScan

@Suite("GH #564 — source sensor: the Inspector's Family Tags picker names no disk reader")
struct InspectorFamilyTagsSourceSensorTests {

    /// RED before the fix: `people` was
    /// `PersonPickerNames.options(POIProfile.listAll())`, evaluated by body.
    @Test func theFamilyTagsViewNamesNoDiskReaderAndReadsTheRoster() throws {
        let code = try SourceTree.strippingComments(SourceTree.appSource(named: "InspectorFamilyTagsView.swift"))
        let start = try #require(code.range(of: "struct InspectorFamilyTagsView"))
        let view = String(code[start.lowerBound...])
        #expect(view.contains("var body: some View"), "the sensor must be reading the view")
        for reader in ["listAll(", "POIProfile.load(", "FamilyGroupStore.load(", "FileManager", "contentsOf"] {
            #expect(!view.contains(reader), "InspectorFamilyTagsView names a disk reader: \(reader)")
        }
        #expect(view.contains("PeopleTabMenuRoster.shared"), "the picker reads the in-memory roster")
        #expect(view.contains("snapshot.pickerOptions"), "the picker shows the roster's options")
    }
}

/// Refusal lines captured from the process-wide ViewerModeCenter.
private final class RefusalLines: Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [String]())
    func append(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

// serialized: both tests flip the process-wide ViewerModeCenter role.
@Suite("GH #564 — listAll's minted-uuid write goes through ViewerWriteGuard", .serialized)
struct ListAllViewerWriteGuardTests {

    /// A pre-uuid profile.json (no `uuid` key) in a uuid-named folder of the
    /// per-process test POI store — the one case listAll writes. Unique name
    /// so parallel suites sharing the store cannot collide.
    private struct Legacy {
        let name: String
        let folder: URL
        let bytes: Data
        var profileURL: URL { folder.appendingPathComponent("profile.json") }
        func cleanup() { try? FileManager.default.removeItem(at: folder) }
    }

    private func makeLegacy(_ tag: String) throws -> Legacy {
        let name = "\(tag)\(UUID().uuidString.prefix(8))"
        let folder = POIStorage.storeDir.appendingPathComponent(POIStorage.folderName(for: UUID()), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try JSONSerialization.data(withJSONObject: ["name": name, "referencePath": folder.path],
                                               options: [.sortedKeys])
        try bytes.write(to: folder.appendingPathComponent("profile.json"))
        return Legacy(name: name, folder: folder, bytes: bytes)
    }

    private static func hasUUIDKey(_ url: URL) throws -> Bool {
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return obj?["uuid"] != nil
    }

    /// RED before the fix: listAll wrote the minted uuid into the viewer's
    /// synced People folder (and logged no refusal).
    @Test func aViewersListAllDoesNotWriteTheMintedUUID() throws {
        let legacy = try makeLegacy("ViewerLegacy")
        defer { legacy.cleanup() }
        let lines = RefusalLines()
        ViewerModeCenter.shared.reset(sink: { lines.append($0) })
        ViewerModeCenter.shared.install(.viewer(masterHostname: "RicksM4.local"))
        defer { ViewerModeCenter.shared.reset() }

        let listed = POIProfile.listAll()

        let mine = try #require(listed.first { $0.name == legacy.name })
        #expect(try Data(contentsOf: legacy.profileURL) == legacy.bytes, "a viewer's listAll rewrote profile.json")
        #expect(!mine.uuidPersisted, "a refused write leaves the uuid unpersisted (the anchor stays name-based)")
        #expect(mine.kinshipAnchor == .profileName(legacy.name))
        #expect(lines.all.contains { $0.hasPrefix("\(ViewerWriteGuard.logPrefix) POIProfile.save") },
                "the refusal is logged: \(lines.all)")
    }

    /// The control: on the master the same fixture IS written — so the
    /// viewer's untouched bytes above are a measurement, not a dead fixture.
    @Test func theMastersListAllStillPersistsTheMintedUUID() throws {
        let legacy = try makeLegacy("MasterLegacy")
        defer { legacy.cleanup() }
        let lines = RefusalLines()
        ViewerModeCenter.shared.reset(sink: { lines.append($0) })
        defer { ViewerModeCenter.shared.reset() }

        let listed = POIProfile.listAll()

        let mine = try #require(listed.first { $0.name == legacy.name })
        #expect(try Self.hasUUIDKey(legacy.profileURL))
        #expect(mine.uuidPersisted)
        #expect(lines.all.isEmpty)
    }
}
