// PeopleStoreGapsTests.swift
// GH #564 — three gaps left after #550 (People store).
//
//   1. The Inspector's Family Tags picker read every profile.json from a
//      property `body` reads (rule 5). SENSOR (unblocked, so the lane runs
//      it): PeopleStoreWriterSensorTests in PeopleRosterReloadTests.swift,
//      `theInspectorFamilyTagsPickerReadsTheRosterNotTheDisk`.
//   2. A viewer sync swap that threw half way posted no PeopleStoreChange
//      (and, review: left no live POI/): CatalogSyncTests.swift,
//      SyncRoundTripTests.
//   3. POIProfile.listAll() persisted a minted uuid with no ViewerWriteGuard,
//      and listAll runs on every app activation through the roster. On a
//      viewer it must not write — RED before the fix.
//
// Suite (filter by SUITE): ListAllViewerWriteGuardTests

import Foundation
import os
import Testing
@testable import VideoScan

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
    /// synced People folder. The role flips BEFORE the fixture exists, so no
    /// master-mode listAll in a parallel suite can persist it first.
    @Test func aViewersListAllDoesNotWriteTheMintedUUID() throws {
        let lines = RefusalLines()
        ViewerModeCenter.shared.reset(sink: { lines.append($0) })
        ViewerModeCenter.shared.install(.viewer(masterHostname: "RicksM4.local"))
        defer { ViewerModeCenter.shared.reset() }
        let legacy = try makeLegacy("ViewerLegacy")
        defer { legacy.cleanup() }

        let listed = POIProfile.listAll()

        let mine = try #require(listed.first { $0.name == legacy.name })
        #expect(try Data(contentsOf: legacy.profileURL) == legacy.bytes, "a viewer's listAll rewrote profile.json")
        #expect(!mine.uuidPersisted, "a refused write leaves the uuid unpersisted (the anchor stays name-based)")
        #expect(mine.kinshipAnchor == .profileName(legacy.name))
        // One role check before the loop, one notice: no write was attempted,
        // so no per-profile refusal line.
        #expect(!lines.all.contains { $0.contains("POIProfile") }, "per-profile refusals: \(lines.all)")
    }

    /// Codex P1 #4. RED before the fix: listAll read the role ONCE before its
    /// loop, so a master that became a viewer mid-loop (here: from the first
    /// write's own PeopleStoreChange) still wrote every later profile.
    @Test func aRoleFlipInsideTheLoopStopsTheLaterWrites() throws {
        let lines = RefusalLines()
        ViewerModeCenter.shared.reset(sink: { lines.append($0) })
        defer { ViewerModeCenter.shared.reset() }
        let first = try makeLegacy("FlipA")
        defer { first.cleanup() }
        let second = try makeLegacy("FlipB")
        defer { second.cleanup() }
        // Any People write flips this process to a viewer, synchronously.
        let token = NotificationCenter.default.addObserver(
            forName: PeopleStoreChange.notification, object: nil, queue: nil) { _ in
            ViewerModeCenter.shared.install(.viewer(masterHostname: "RicksM4.local"))
        }
        defer { NotificationCenter.default.removeObserver(token) }

        _ = POIProfile.listAll()

        let written = try [first, second].filter { try Self.hasUUIDKey($0.profileURL) }
        #expect(written.count <= 1, "both profiles were written although the role flipped after the first write")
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
