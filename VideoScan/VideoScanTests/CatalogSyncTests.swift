// CatalogSyncTests.swift
// Tests for the read-only catalog-sync feature on feature/catalog-sync-readonly.
//
// Covers the seams the feature-dev agent surfaced:
//   - hostnameMatches (.local-insensitive, case-insensitive)
//   - mode resolution via injected HostnameSource
//   - computeManifestLines + sha256Hex (pure, stable output)
//   - verifyManifest (all four typed-error paths + happy path)
//   - CatalogStore.isReadOnly guard for saveNow + scheduleSave
//   - CatalogStoreObserver fire-once contract
//   - End-to-end sync round-trip via stub RsyncRunner
//   - Manifest-mismatch rejection: corrupt staging → live unchanged
//   - atomicSwap rotation: live → .sync-previous, staging → live
//
// Tests use Swift Testing (`import Testing`, @Test, #expect) to match the
// new-tests-go-here convention established by WorkbenchActionsTests.
//
// `// `#expect` ≈ EXPECT_TRUE in GoogleTest — non-fatal assertion,
// the test keeps running so a single run reports every failure in one pass.
//
// All I/O is confined to NSTemporaryDirectory() subdirectories named with
// a UUID. Nothing touches ~/Library/Application Support/VideoScan/.

import Testing
import Foundation
import CryptoKit
@testable import VideoScan

// MARK: - Test helpers

/// Stub hostname source — returns whatever string the test supplied.
private struct FixedHostname: HostnameSource {
    let value: String
    func currentHostname() -> String { value }
}

/// Stub rsync runner that mirrors a source directory tree into the
/// destination using `cp -R`. Used in place of /usr/bin/rsync so tests
/// don't need SSH or network. Tracks invocations for assertion.
private final class StubRsync: RsyncRunner, @unchecked Sendable {
    let sourceTree: URL
    let succeed: Bool
    var invocations: Int = 0
    /// Optional hook called after the copy, before returning. Lets a test
    /// corrupt the staging dir to simulate in-flight tampering.
    var postCopyHook: ((URL) -> Void)?

    init(sourceTree: URL, succeed: Bool = true) {
        self.sourceTree = sourceTree
        self.succeed = succeed
    }

    func run(args: [String], destDir: URL) async -> RsyncOutcome {
        invocations += 1
        if !succeed {
            return RsyncOutcome(succeeded: false, exitCode: 255,
                                stderr: "stub failure")
        }
        let fm = FileManager.default
        // Mirror semantics — wipe dest first, then copy each top-level
        // entry from source.
        try? fm.removeItem(at: destDir)
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        if let kids = try? fm.contentsOfDirectory(at: sourceTree,
                                                  includingPropertiesForKeys: nil) {
            for k in kids {
                let dest = destDir.appendingPathComponent(k.lastPathComponent)
                try? fm.copyItem(at: k, to: dest)
            }
        }
        postCopyHook?(destDir)
        return RsyncOutcome(succeeded: true, exitCode: 0, stderr: "")
    }
}

/// Observer that counts invocations of catalogStoreDidWrite.
@MainActor
private final class CountingObserver: CatalogStoreObserver {
    var fireCount: Int = 0
    func catalogStoreDidWrite(_ store: CatalogStore) {
        fireCount += 1
    }
}

@MainActor
private func scratchDir(_ tag: String = "sync") -> URL {
    TestScratch.reserved("videoscan_\(tag)_")
}

@MainActor
private func makePaths(under root: URL) -> CatalogSyncPaths {
    CatalogSyncPaths(
        liveDir: root.appendingPathComponent("live", isDirectory: true),
        stagingDir: root.appendingPathComponent("staging", isDirectory: true),
        previousDir: root.appendingPathComponent("previous", isDirectory: true),
        lastSyncFile: root.appendingPathComponent("last_sync.txt")
    )
}

/// Populate a "master" tree: catalog.json, catalog.json.prev, POI/face_1.jpg.
@MainActor
private func populateMasterTree(at url: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
    try Data("{\"version\":4,\"records\":[]}".utf8).write(
        to: url.appendingPathComponent("catalog.json"))
    try Data("{\"version\":4,\"records\":[],\"prev\":true}".utf8).write(
        to: url.appendingPathComponent("catalog.json.prev"))
    let poi = url.appendingPathComponent("POI", isDirectory: true)
    try fm.createDirectory(at: poi, withIntermediateDirectories: true)
    // Two POI files to exercise the recursive walk + sort order.
    try Data("fake-jpeg-bytes-A".utf8).write(
        to: poi.appendingPathComponent("face_a.jpg"))
    try Data("fake-jpeg-bytes-B".utf8).write(
        to: poi.appendingPathComponent("face_b.jpg"))
}

@MainActor
private func makeSync(paths: CatalogSyncPaths,
                      localHost: String,
                      masterHost: String,
                      runner: RsyncRunner) -> CatalogSync {
    try? FileManager.default.createDirectory(
        at: paths.liveDir, withIntermediateDirectories: true)
    return CatalogSync(
        paths: paths,
        hostnameSource: FixedHostname(value: localHost),
        rsyncRunner: runner,
        masterHostname: masterHost,
        remoteUser: "rickb",
        log: { _ in }
    )
}

// MARK: - Hostname matching

@Suite(.scratchCleanup)
@MainActor
struct HostnameMatchTests {

    @Test
    func identicalHostnamesMatch() {
        #expect(CatalogSync.hostnameMatches(
            local: "RicksM4.local", master: "RicksM4.local"))
    }

    @Test
    func bareLocalEquivalence() {
        // localizedName returns bare; defaultMasterHostname has .local.
        // Both directions must match.
        #expect(CatalogSync.hostnameMatches(
            local: "RicksM4", master: "RicksM4.local"))
        #expect(CatalogSync.hostnameMatches(
            local: "RicksM4.local", master: "RicksM4"))
    }

    @Test
    func caseInsensitive() {
        #expect(CatalogSync.hostnameMatches(
            local: "ricksm4.LOCAL", master: "RicksM4.local"))
    }

    @Test
    func clearlyDifferentHostsDoNotMatch() {
        #expect(!CatalogSync.hostnameMatches(
            local: "ricksmacbookpro.local", master: "RicksM4.local"))
        #expect(!CatalogSync.hostnameMatches(
            local: "intelmacbookpro", master: "RicksM4"))
    }

    @Test
    func emptyStringsDoNotMatchRealHost() {
        #expect(!CatalogSync.hostnameMatches(
            local: "", master: "RicksM4.local"))
    }
}

@Suite(.scratchCleanup)
@MainActor
struct ModeResolutionTests {

    @Test
    func viewerWhenHostnameDiffers() {
        let root = scratchDir("mode")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = StubRsync(sourceTree: root) // unused for mode check
        let sync = makeSync(paths: makePaths(under: root),
                            localHost: "ricksmacbookpro.local",
                            masterHost: "RicksM4.local",
                            runner: runner)
        #expect(sync.mode == .viewer)
        #expect(sync.isReadOnly == true)
    }

    @Test
    func masterWhenHostnameMatches() {
        let root = scratchDir("mode")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = StubRsync(sourceTree: root)
        let sync = makeSync(paths: makePaths(under: root),
                            localHost: "RicksM4",
                            masterHost: "RicksM4.local",
                            runner: runner)
        #expect(sync.mode == .master)
        #expect(sync.isReadOnly == false)
    }
}

// MARK: - The code default names the master (DECISIONS 2026-10-27)

/// 2026-11-02: the M4 ran as a second master twice (10/27 → 11/01, and
/// again today 16:26 → 17:4x) because its defaults key was missing and the
/// code default still named the M4. A missing key must mean "the Ultra is
/// the master" — the M4 becomes a viewer, the Ultra the master.
@Suite(.scratchCleanup)
@MainActor
struct DefaultMasterHostnameTests {

    private func emptyDefaults() -> UserDefaults {
        TestPreferences.defaults(suiteName: "test.default-master.\(UUID().uuidString)")!
    }

    @Test("the code default is the Ultra, the ruling of 2026-10-27")
    func theDefaultIsTheUltra() {
        #expect(CatalogSync.hostnameMatches(local: "RicksUltra", master: defaultMasterHostname))
        #expect(!CatalogSync.hostnameMatches(local: "RicksM4", master: defaultMasterHostname))
    }

    @Test("with no defaults key, the M4 launches as a viewer and the Ultra as the master")
    func missingKeyMakesTheM4AViewer() {
        let defaults = emptyDefaults()
        #expect(CatalogSync.launchMode(hostnameSource: FixedHostname(value: "RicksM4"), defaults: defaults) == .viewer)
        #expect(CatalogSync.launchMode(hostnameSource: FixedHostname(value: "RicksUltra.local"), defaults: defaults) == .master)
        #expect(CatalogSync.launchMode(hostnameSource: FixedHostname(value: "ricksm5"), defaults: defaults) == .viewer)
    }

    @Test("the defaults key still wins over the code default")
    func theKeyStillWins() {
        let defaults = emptyDefaults()
        defaults.set("RicksM4.local", forKey: CatalogSyncDefaultsKey.masterHostname)
        #expect(CatalogSync.launchMode(hostnameSource: FixedHostname(value: "RicksM4"), defaults: defaults) == .master)
        #expect(CatalogSync.launchMode(hostnameSource: FixedHostname(value: "RicksUltra"), defaults: defaults) == .viewer)
    }
}

// MARK: - sha256 + manifest computation

@Suite(.scratchCleanup)
@MainActor
struct ManifestComputeTests {

    @Test
    func sha256MatchesGoldenForKnownInput() throws {
        // Golden vector: SHA-256("abc") =
        //   ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
        // Confirmed via `echo -n abc | shasum -a 256`.
        let dir = scratchDir("sha")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: file)
        let hex = try CatalogSync.sha256Hex(of: file)
        #expect(hex ==
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test
    func sha256MatchesCryptoKitForBinaryBlob() throws {
        // Compare against a fresh CryptoKit hash of the same bytes — proves
        // the streaming-chunk implementation in CatalogSync produces the same
        // digest as a one-shot hash.
        let dir = scratchDir("sha")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bytes = Data(count: 3 * 1024 * 1024 + 17)  // span >2 chunks
        for i in 0..<bytes.count { bytes[i] = UInt8(i & 0xff) }
        let file = dir.appendingPathComponent("blob.bin")
        try bytes.write(to: file)
        let streamed = try CatalogSync.sha256Hex(of: file)
        let oneShot = SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }.joined()
        #expect(streamed == oneShot)
    }

    @Test
    func computeManifestLinesIsSortedAndCoversAllTargets() throws {
        let root = scratchDir("compute")
        defer { try? FileManager.default.removeItem(at: root) }
        try populateMasterTree(at: root)

        let lines = try CatalogSync.computeManifestLines(rootDir: root)

        // 4 files: catalog.json, catalog.json.prev, POI/face_a.jpg, POI/face_b.jpg
        #expect(lines.count == 4)

        // Sorted by relpath (NOT by hash — lines start with the hash, but
        // the sort key is the path after the two-space separator).
        let relpaths = lines.map { line -> String in
            if let sep = line.range(of: "  ") {
                return String(line[sep.upperBound...])
            }
            return line
        }
        #expect(relpaths == relpaths.sorted(),
                "computeManifestLines must return entries sorted by relpath")

        // Each line is "<64 hex>  <relpath>".
        for line in lines {
            guard let sep = line.range(of: "  ") else {
                Issue.record("line missing two-space separator: \(line)")
                continue
            }
            let hash = String(line[..<sep.lowerBound])
            #expect(hash.count == 64, "hash hex must be 64 chars: \(hash)")
            #expect(hash.allSatisfy { $0.isHexDigit })
        }

        // All four expected relpaths present.
        let paths = lines.compactMap { $0.split(separator: " ", maxSplits: 1,
                                                omittingEmptySubsequences: true).last }
            .map(String.init)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(paths.contains("catalog.json"))
        #expect(paths.contains("catalog.json.prev"))
        #expect(paths.contains("POI/face_a.jpg"))
        #expect(paths.contains("POI/face_b.jpg"))
    }

    @Test
    func computeManifestLinesIsStableAcrossInvocations() throws {
        let root = scratchDir("compute")
        defer { try? FileManager.default.removeItem(at: root) }
        try populateMasterTree(at: root)
        let first = try CatalogSync.computeManifestLines(rootDir: root)
        let second = try CatalogSync.computeManifestLines(rootDir: root)
        #expect(first == second)
    }
}

// MARK: - Manifest write + verify round-trip

@Suite(.scratchCleanup)
@MainActor
struct ManifestVerifyTests {

    /// Build a master-mode sync engine, populate the live dir, write a
    /// manifest. Returns the sync engine so tests can call verifyManifest.
    private func masterWithManifest(tag: String) throws -> (CatalogSync, URL) {
        let root = scratchDir(tag)
        let paths = makePaths(under: root)
        try populateMasterTree(at: paths.liveDir)
        let runner = StubRsync(sourceTree: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "RicksM4.local",
                            masterHost: "RicksM4.local",
                            runner: runner)
        sync.writeManifestIfMaster()
        return (sync, root)
    }

    @Test
    func writeAndVerifyRoundTripSucceeds() throws {
        let (sync, root) = try masterWithManifest(tag: "verify-happy")
        defer { try? FileManager.default.removeItem(at: root) }
        // Manifest should now exist next to catalog.json.
        let manifestURL = root.appendingPathComponent("live/manifest.sha256")
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))
        // And verify should pass for the dir it was written into.
        #expect(throws: Never.self) {
            try sync.verifyManifest(in: root.appendingPathComponent("live"))
        }
    }

    @Test
    func writeManifestIsNoOpOnViewer() throws {
        let root = scratchDir("verify-viewer")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        try populateMasterTree(at: paths.liveDir)
        let runner = StubRsync(sourceTree: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "ricksmacbookpro.local",
                            masterHost: "RicksM4.local",
                            runner: runner)
        sync.writeManifestIfMaster()
        let manifestURL = paths.liveDir.appendingPathComponent("manifest.sha256")
        #expect(!FileManager.default.fileExists(atPath: manifestURL.path),
                "viewer must not write manifest.sha256 — that's the master's job")
    }

    @Test
    func verifyThrowsMissingManifest() throws {
        let root = scratchDir("verify-missing")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        try populateMasterTree(at: paths.liveDir)
        // Don't call writeManifestIfMaster — manifest absent.
        let runner = StubRsync(sourceTree: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "RicksM4.local",
                            masterHost: "RicksM4.local",
                            runner: runner)
        #expect(throws: CatalogSync.ManifestVerifyError.missingManifest) {
            try sync.verifyManifest(in: paths.liveDir)
        }
    }

    @Test
    func verifyThrowsMalformedManifest() throws {
        let (sync, root) = try masterWithManifest(tag: "verify-malformed")
        defer { try? FileManager.default.removeItem(at: root) }
        let liveDir = root.appendingPathComponent("live")
        // Clobber the manifest with a garbage line — no double-space separator.
        let bad = "this-line-has-no-double-space-separator-at-all\n"
        try bad.write(to: liveDir.appendingPathComponent("manifest.sha256"),
                      atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) {
            try sync.verifyManifest(in: liveDir)
        }
        // And confirm it's the right typed error.
        do {
            try sync.verifyManifest(in: liveDir)
            Issue.record("expected verifyManifest to throw")
        } catch let err as CatalogSync.ManifestVerifyError {
            if case .malformedManifest = err {
                // expected
            } else {
                Issue.record("expected .malformedManifest, got \(err)")
            }
        } catch {
            Issue.record("expected ManifestVerifyError, got \(error)")
        }
    }

    @Test
    func verifyThrowsMissingFileWhenManifestEntryIsAbsent() throws {
        let (sync, root) = try masterWithManifest(tag: "verify-missing-file")
        defer { try? FileManager.default.removeItem(at: root) }
        let liveDir = root.appendingPathComponent("live")
        // Delete one of the files the manifest covers.
        try FileManager.default.removeItem(
            at: liveDir.appendingPathComponent("POI/face_a.jpg"))
        do {
            try sync.verifyManifest(in: liveDir)
            Issue.record("expected verifyManifest to throw")
        } catch let err as CatalogSync.ManifestVerifyError {
            if case .missingFile(let p) = err {
                #expect(p == "POI/face_a.jpg")
            } else {
                Issue.record("expected .missingFile, got \(err)")
            }
        } catch {
            Issue.record("expected ManifestVerifyError, got \(error)")
        }
    }

    @Test
    func verifyThrowsHashMismatchWhenFileWasTamperedWith() throws {
        let (sync, root) = try masterWithManifest(tag: "verify-mismatch")
        defer { try? FileManager.default.removeItem(at: root) }
        let liveDir = root.appendingPathComponent("live")
        // Overwrite one of the manifest-covered files with different bytes,
        // leaving the manifest in place.
        try Data("TAMPERED".utf8).write(
            to: liveDir.appendingPathComponent("POI/face_b.jpg"))
        do {
            try sync.verifyManifest(in: liveDir)
            Issue.record("expected verifyManifest to throw")
        } catch let err as CatalogSync.ManifestVerifyError {
            if case .hashMismatch(let p) = err {
                #expect(p == "POI/face_b.jpg")
            } else {
                Issue.record("expected .hashMismatch, got \(err)")
            }
        } catch {
            Issue.record("expected ManifestVerifyError, got \(error)")
        }
    }
}

// MARK: - CatalogStore read-only guard

@Suite(.scratchCleanup)
@MainActor
struct CatalogStoreReadOnlyTests {

    private func makeRecord(_ name: String) -> VideoRecord {
        let r = VideoRecord()
        r.filename = name
        r.fullPath = "/Volumes/Test/\(name)"
        return r
    }

    @Test
    func writableStorePersistsRecordsByDefault() throws {
        let dir = scratchDir("rw")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        #expect(store.isReadOnly == false, "default mode must be writable")
        store.saveNow(records: [makeRecord("a.mov")])
        #expect(FileManager.default.fileExists(atPath: store.fileLocation))
    }

    @Test
    func readOnlyStoreRefusesSaveNow() throws {
        let dir = scratchDir("ro-now")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        store.isReadOnly = true
        store.saveNow(records: [makeRecord("a.mov")])
        #expect(!FileManager.default.fileExists(atPath: store.fileLocation),
                "readOnly store must not write catalog.json")
    }

    @Test
    func readOnlyStoreRefusesScheduleSave() async throws {
        let dir = scratchDir("ro-sched")
        defer { try? FileManager.default.removeItem(at: dir) }
        // An injected 50 ms debounce (production: 2 s — this test used to
        // sleep 2.5 s). The wait is not a guess: a WRITABLE twin with the
        // same debounce is scheduled at the same moment, and once its
        // debounced save is on disk the read-only store's window has
        // passed too.
        let store = CatalogStore(directory: dir, saveDebounce: .milliseconds(50))
        let twinDir = scratchDir("ro-sched-twin")
        defer { try? FileManager.default.removeItem(at: twinDir) }
        let twin = CatalogStore(directory: twinDir, saveDebounce: .milliseconds(50))
        store.isReadOnly = true
        store.scheduleSave(records: [makeRecord("a.mov")])
        twin.scheduleSave(records: [makeRecord("a.mov")])
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: twin.fileLocation) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: twin.fileLocation),
                     "the writable twin's debounced save never landed — the wait proves nothing")
        try await Task.sleep(for: .milliseconds(100))        // one more window, for a late timer
        #expect(!FileManager.default.fileExists(atPath: store.fileLocation),
                "readOnly scheduleSave must not fire the debounced write")
    }

    @Test
    func readOnlyStoreRefusesWriteSnapshot() throws {
        // QA 2026-07-02 (fix/qa-minors): writeSnapshot(records:toPath:) was
        // the ONE write path missing the isReadOnly guard that saveNow /
        // scheduleSave / saveAsync all enforce — a read-only viewer could
        // still write catalog.pre-merge.* siblings via the scan-merge
        // tripwire. RED pre-guard: the snapshot lands on disk and the call
        // returns true.
        let dir = scratchDir("ro-snap")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        store.isReadOnly = true
        let snapPath = dir.appendingPathComponent("catalog.pre-merge.test.json").path
        let ok = store.writeSnapshot(records: [makeRecord("a.mov")], toPath: snapPath)
        #expect(!ok, "readOnly writeSnapshot must report failure so the tripwire degrades to no-prune")
        #expect(!FileManager.default.fileExists(atPath: snapPath),
                "readOnly store must not write snapshot siblings")
    }

    @Test
    func togglingReadOnlyOffReEnablesWrites() throws {
        let dir = scratchDir("ro-toggle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        store.isReadOnly = true
        store.saveNow(records: [makeRecord("a.mov")])
        #expect(!FileManager.default.fileExists(atPath: store.fileLocation))
        // Flip it back and the next save lands on disk.
        store.isReadOnly = false
        store.saveNow(records: [makeRecord("b.mov")])
        #expect(FileManager.default.fileExists(atPath: store.fileLocation))
    }

    @Test
    func readOnlyDoesNotClobberExistingFile() throws {
        // Start writable, save once. Flip to read-only. Save again with
        // different records. The on-disk file's mtime must NOT advance.
        let dir = scratchDir("ro-noclobber")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        store.saveNow(records: [makeRecord("first.mov")])
        let url = URL(fileURLWithPath: store.fileLocation)
        let mtime1 = try FileManager.default
            .attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        // No sleep for timestamp granularity (this used to wait 1.1 s): a
        // rewrite publishes a NEW file (temp + rename), so the inode changes
        // whatever the clock's resolution — compared below with the mtime.
        let inode1 = try FileManager.default
            .attributesOfItem(atPath: url.path)[.systemFileNumber] as? UInt64
        store.isReadOnly = true
        store.saveNow(records: [makeRecord("second.mov")])
        let mtime2 = try FileManager.default
            .attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        let inode2 = try FileManager.default
            .attributesOfItem(atPath: url.path)[.systemFileNumber] as? UInt64
        #expect(mtime1 == mtime2,
                "readOnly save must not rewrite the existing catalog.json")
        #expect(inode1 != nil && inode1 == inode2,
                "readOnly save must not replace the existing catalog.json")
        #expect(try String(contentsOf: url, encoding: .utf8).contains("first.mov"))
    }
}

// MARK: - CatalogStoreObserver hook

@Suite(.scratchCleanup)
@MainActor
struct CatalogStoreObserverTests {

    private func makeRecord(_ name: String) -> VideoRecord {
        let r = VideoRecord()
        r.filename = name
        r.fullPath = "/Volumes/Test/\(name)"
        return r
    }

    @Test
    func observerFiresOncePerSuccessfulWrite() throws {
        let dir = scratchDir("obs-once")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        let obs = CountingObserver()
        store.observer = obs
        store.saveNow(records: [makeRecord("a.mov")])
        #expect(obs.fireCount == 1)
    }

    @Test
    func observerFiresPerCall() throws {
        let dir = scratchDir("obs-multi")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        let obs = CountingObserver()
        store.observer = obs
        store.saveNow(records: [makeRecord("a.mov")])
        store.saveNow(records: [makeRecord("b.mov")])
        store.saveNow(records: [makeRecord("c.mov")])
        #expect(obs.fireCount == 3)
    }

    @Test
    func observerDoesNotFireWhenReadOnlyRefusesWrite() throws {
        let dir = scratchDir("obs-ro")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(directory: dir)
        store.isReadOnly = true
        let obs = CountingObserver()
        store.observer = obs
        store.saveNow(records: [makeRecord("a.mov")])
        #expect(obs.fireCount == 0,
                "observer is the post-write hook; if the write is refused the hook must not run")
    }
}

// MARK: - Off-main, coalesced manifest refresh (#161)

@Suite(.scratchCleanup)
@MainActor
struct ManifestRefreshOffMainTests {

    private func makeMaster(tag: String) throws -> (CatalogSync, CatalogSyncPaths, URL) {
        let root = scratchDir(tag)
        let paths = makePaths(under: root)
        try populateMasterTree(at: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "RicksM4.local",
                            masterHost: "RicksM4.local",
                            runner: StubRsync(sourceTree: paths.liveDir))
        return (sync, paths, root)
    }

    /// Sensor: the async path produces byte-identical output to the
    /// synchronous path, and `flushManifestRefresh` really waits for it.
    @Test
    func scheduledRefreshWritesSameManifestAsSyncPath() async throws {
        let (sync, paths, root) = try makeMaster(tag: "refresh-parity")
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestURL = paths.liveDir.appendingPathComponent("manifest.sha256")

        sync.writeManifestIfMaster()
        let syncText = try String(contentsOf: manifestURL, encoding: .utf8)
        try FileManager.default.removeItem(at: manifestURL)

        sync.scheduleManifestRefresh()
        await sync.flushManifestRefresh()
        let asyncText = try String(contentsOf: manifestURL, encoding: .utf8)
        #expect(asyncText == syncText)
        #expect(sync.manifestRefreshCount == 1)
    }

    /// Sensor: N rapid requests (one per debounced save) coalesce — at most
    /// two computations run (the in-flight one + one follow-up), and the
    /// manifest ends up describing the FINAL catalog.json.
    @Test
    func rapidRequestsCoalesceAndConvergeOnLatestContent() async throws {
        let (sync, paths, root) = try makeMaster(tag: "refresh-coalesce")
        defer { try? FileManager.default.removeItem(at: root) }
        let catalogURL = paths.liveDir.appendingPathComponent("catalog.json")

        for i in 0..<10 {
            try Data("{\"rev\": \(i)}".utf8).write(to: catalogURL)
            sync.scheduleManifestRefresh()
        }
        await sync.flushManifestRefresh()

        #expect(sync.manifestRefreshCount <= 2,
                "10 back-to-back requests must coalesce, got \(sync.manifestRefreshCount) computations")
        // Manifest must verify against the final tree — i.e. it was
        // computed AFTER the last write, not from a stale mid-burst state.
        #expect(throws: Never.self) { try sync.verifyManifest(in: paths.liveDir) }
    }

    @Test
    func scheduledRefreshIsNoOpOnViewer() async throws {
        let root = scratchDir("refresh-viewer")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        try populateMasterTree(at: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "ricksmacbookpro.local",
                            masterHost: "RicksM4.local",
                            runner: StubRsync(sourceTree: paths.liveDir))
        sync.scheduleManifestRefresh()
        await sync.flushManifestRefresh()
        #expect(sync.manifestRefreshCount == 0)
        #expect(!FileManager.default.fileExists(atPath: paths.liveDir.appendingPathComponent("manifest.sha256").path))
    }
}

// MARK: - End-to-end sync round-trip

@Suite(.scratchCleanup)
@MainActor
struct SyncRoundTripTests {

    /// Helper — recursively compute (relpath, sha256) for every regular
    /// file under root using the same logic the manifest uses. Lets the
    /// round-trip test assert byte-for-byte equivalence without trusting
    /// the very code under test (it walks with FileManager.enumerator,
    /// hashes with SHA256.hash, not the streaming impl).
    private func tree(at root: URL) throws -> [(String, String)] {
        let fm = FileManager.default
        var out: [(String, String)] = []
        guard let walker = fm.enumerator(at: root,
                                         includingPropertiesForKeys: [.isRegularFileKey],
                                         options: [.skipsHiddenFiles]) else { return [] }
        for case let url as URL in walker {
            let vals = try url.resourceValues(forKeys: [.isRegularFileKey])
            if vals.isRegularFile != true { continue }
            guard let rel = SourceTree.relativePath(url, under: root) else { continue }
            let data = try Data(contentsOf: url)
            let hash = SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }.joined()
            out.append((rel, hash))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    @Test
    func happyPathRsyncVerifyAndSwap() async throws {
        let root = scratchDir("rt-happy")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Build the "master" tree in a separate dir + write its manifest.
        let masterRoot = root.appendingPathComponent("master", isDirectory: true)
        try populateMasterTree(at: masterRoot)
        do {
            // Use a master-mode sync engine pointed at masterRoot to write
            // the manifest there.
            let masterPaths = CatalogSyncPaths(
                liveDir: masterRoot,
                stagingDir: root.appendingPathComponent("master-staging"),
                previousDir: root.appendingPathComponent("master-previous"),
                lastSyncFile: root.appendingPathComponent("master-last_sync.txt"))
            let masterSync = makeSync(paths: masterPaths,
                                      localHost: "RicksM4.local",
                                      masterHost: "RicksM4.local",
                                      runner: StubRsync(sourceTree: masterRoot))
            masterSync.writeManifestIfMaster()
        }

        // 2. Build a viewer-mode sync engine whose stub rsync mirrors
        //    masterRoot into the viewer's staging dir.
        let viewerPaths = makePaths(under: root)
        let runner = StubRsync(sourceTree: masterRoot)
        let viewer = makeSync(paths: viewerPaths,
                              localHost: "ricksmacbookpro.local",
                              masterHost: "RicksM4.local",
                              runner: runner)

        // 3. Sync.
        await viewer.syncFromMaster()

        // 4. The viewer's live dir should now match master byte-for-byte
        //    for everything covered by the manifest.
        let masterTree = try tree(at: masterRoot).filter {
            $0.0 != "manifest.sha256"  // manifest itself is allowed to differ in mtime
        }
        let liveTree = try tree(at: viewerPaths.liveDir).filter {
            $0.0 != "manifest.sha256"
        }
        #expect(masterTree.count == liveTree.count)
        #expect(masterTree.map { $0.0 } == liveTree.map { $0.0 })
        #expect(masterTree.map { $0.1 } == liveTree.map { $0.1 })

        // 5. Phase should be .synced.
        if case .synced = viewer.state.phase {
            // good
        } else {
            Issue.record("expected .synced phase, got \(viewer.state.phase)")
        }
        #expect(viewer.state.lastSuccessfulSync != nil)
        #expect(runner.invocations == 1)
    }

    @Test
    func manifestMismatchRejectsTheSwap() async throws {
        let root = scratchDir("rt-mismatch")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Master tree + manifest.
        let masterRoot = root.appendingPathComponent("master", isDirectory: true)
        try populateMasterTree(at: masterRoot)
        let masterPaths = CatalogSyncPaths(
            liveDir: masterRoot,
            stagingDir: root.appendingPathComponent("master-staging"),
            previousDir: root.appendingPathComponent("master-previous"),
            lastSyncFile: root.appendingPathComponent("master-last_sync.txt"))
        let masterSync = makeSync(paths: masterPaths,
                                  localHost: "RicksM4.local",
                                  masterHost: "RicksM4.local",
                                  runner: StubRsync(sourceTree: masterRoot))
        masterSync.writeManifestIfMaster()

        // 2. Pre-populate the viewer's live dir with "old, good" data so we
        //    can later prove the swap did NOT happen.
        let viewerPaths = makePaths(under: root)
        try FileManager.default.createDirectory(
            at: viewerPaths.liveDir, withIntermediateDirectories: true)
        let oldCatalog = viewerPaths.liveDir.appendingPathComponent("catalog.json")
        try Data("OLD-GOOD-CATALOG".utf8).write(to: oldCatalog)

        // 3. Stub rsync that mirrors master → staging, then corrupts one
        //    of the staged files before returning success.
        let runner = StubRsync(sourceTree: masterRoot)
        runner.postCopyHook = { staging in
            let target = staging.appendingPathComponent("POI/face_a.jpg")
            try? Data("CORRUPTED-IN-FLIGHT".utf8).write(to: target)
        }
        let viewer = makeSync(paths: viewerPaths,
                              localHost: "ricksmacbookpro.local",
                              masterHost: "RicksM4.local",
                              runner: runner)

        await viewer.syncFromMaster()

        // 4. Phase must be .failed.
        if case .failed(let reason) = viewer.state.phase {
            #expect(reason.contains("manifest verify failed"))
        } else {
            Issue.record("expected .failed phase, got \(viewer.state.phase)")
        }

        // 5. Live dir is UNCHANGED — old catalog is still there with its
        //    original contents.
        let after = try Data(contentsOf: oldCatalog)
        #expect(after == Data("OLD-GOOD-CATALOG".utf8),
                "swap must not have happened; last-good snapshot must be intact")

        // 6. lastSuccessfulSync must NOT have been bumped.
        #expect(viewer.state.lastSuccessfulSync == nil,
                "a failed sync must not advance lastSuccessfulSync")
    }

    @Test
    func rsyncFailureLeavesLiveDirUnchanged() async throws {
        let root = scratchDir("rt-rsyncfail")
        defer { try? FileManager.default.removeItem(at: root) }
        let viewerPaths = makePaths(under: root)
        try FileManager.default.createDirectory(
            at: viewerPaths.liveDir, withIntermediateDirectories: true)
        let oldCatalog = viewerPaths.liveDir.appendingPathComponent("catalog.json")
        try Data("OLD-GOOD-CATALOG".utf8).write(to: oldCatalog)

        let runner = StubRsync(sourceTree: root, succeed: false)
        let viewer = makeSync(paths: viewerPaths,
                              localHost: "ricksmacbookpro.local",
                              masterHost: "RicksM4.local",
                              runner: runner)
        await viewer.syncFromMaster()

        if case .failed = viewer.state.phase {
            // good
        } else {
            Issue.record("expected .failed phase on rsync failure, got \(viewer.state.phase)")
        }
        let after = try Data(contentsOf: oldCatalog)
        #expect(after == Data("OLD-GOOD-CATALOG".utf8))
    }

    @Test
    func syncIsNoOpInMasterMode() async throws {
        let root = scratchDir("rt-master")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        let runner = StubRsync(sourceTree: root)
        let master = makeSync(paths: paths,
                              localHost: "RicksM4.local",
                              masterHost: "RicksM4.local",
                              runner: runner)
        await master.syncFromMaster()
        #expect(runner.invocations == 0,
                "master must never rsync from itself")
    }

    // MARK: GH #564 — a swap that throws half way still says People changed

    /// Counts PeopleStoreChange on a centre of the test's own (no other
    /// suite's writes can reach it).
    private final class PeopleChangeCounter: @unchecked Sendable {
        let center = NotificationCenter()
        private let lock = NSLock()
        private var count = 0
        private var token: NSObjectProtocol?
        init() {
            token = center.addObserver(forName: PeopleStoreChange.notification, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.count += 1 }
            }
        }
        deinit { if let token { center.removeObserver(token) } }
        var posts: Int { lock.withLock { count } }
    }

    /// A master tree with its manifest, and a viewer over `root` whose swap
    /// makes every move with `move` and posts to `changes`. The
    /// viewer's live dir holds an old POI/ and an old catalog.json, so the
    /// swap replaces both (catalog.json first — a later POI fault must undo it).
    func viewerOverMaster(root: URL, move: @escaping CatalogSync.Move = CatalogSync.renameIntoPlace,
                          previousDir: URL? = nil, log: @escaping (String) -> Void = { _ in },
                          changes: NotificationCenter) throws -> (CatalogSync, CatalogSyncPaths) {
        let masterRoot = root.appendingPathComponent("master", isDirectory: true)
        try populateMasterTree(at: masterRoot)
        let masterPaths = CatalogSyncPaths(
            liveDir: masterRoot,
            stagingDir: root.appendingPathComponent("master-staging"),
            previousDir: root.appendingPathComponent("master-previous"),
            lastSyncFile: root.appendingPathComponent("master-last_sync.txt"))
        makeSync(paths: masterPaths, localHost: "RicksM4.local", masterHost: "RicksM4.local",
                 runner: StubRsync(sourceTree: masterRoot)).writeManifestIfMaster()

        let defaults = makePaths(under: root)
        let viewerPaths = CatalogSyncPaths(liveDir: defaults.liveDir, stagingDir: defaults.stagingDir,
                                           previousDir: previousDir ?? defaults.previousDir,
                                           lastSyncFile: defaults.lastSyncFile)
        let livePOI = viewerPaths.liveDir.appendingPathComponent("POI", isDirectory: true)
        try FileManager.default.createDirectory(at: livePOI, withIntermediateDirectories: true)
        try Data("OLD-FACE".utf8).write(to: livePOI.appendingPathComponent("face_old.jpg"))
        try Data("OLD-CATALOG".utf8).write(to: viewerPaths.liveDir.appendingPathComponent("catalog.json"))
        let viewer = CatalogSync(
            paths: viewerPaths,
            hostnameSource: FixedHostname(value: "ricksmacbookpro.local"),
            rsyncRunner: StubRsync(sourceTree: masterRoot),
            masterHostname: "RicksM4.local",
            remoteUser: "rickb",
            peopleChanges: changes,
            move: move,
            log: log)
        return (viewer, viewerPaths)
    }

    /// The staged POI/ (a path in the staging dir named POI).
    nonisolated static func isStagedPOI(_ url: URL) -> Bool {
        url.lastPathComponent == "POI" && url.deletingLastPathComponent().lastPathComponent == "staging"
    }

    /// The move of the staged POI/ into live fails — after catalog.json was
    /// replaced and the live POI/ was moved aside. Every other move is real.
    static let stagedPOIMoveInFails: CatalogSync.Move = { from, to in
        if isStagedPOI(from) { throw POSIXError(.EIO) }
        try CatalogSync.renameIntoPlace(from, to)
    }

    /// A People reader (POIStorage.storeDir's getter) re-creates the live
    /// POI/, empty, in the gap — every time, right before the move in.
    static let readerRecreatesLivePOI: CatalogSync.Move = { from, to in
        if isStagedPOI(from) { try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true) }
        try CatalogSync.renameIntoPlace(from, to)
    }

    /// RED before the fix (twice over): PeopleStoreChange was posted only
    /// after atomicSwap() returned, and the swap that failed half way left
    /// the live POI/ in .sync-previous. Now the failed swap rolls back —
    /// the last good POI/ and catalog.json are live — and, since the live
    /// set did change in between (a reader may have seen it), it posts.
    @Test
    func aSwapThatThrowsHalfWayRollsBackAndStillPostsThePeopleChange() async throws {
        let root = scratchDir("rt-swap-halfway")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(
            root: root, move: Self.stagedPOIMoveInFails, changes: changes.center)

        await viewer.syncFromMaster()

        if case .failed(let reason) = viewer.state.phase {
            #expect(reason.contains("swap failed"))
        } else {
            Issue.record("expected .failed phase, got \(viewer.state.phase)")
        }
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_old.jpg").path),
                "the last good People folder is live")
        #expect(!fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_a.jpg").path))
        #expect(try Data(contentsOf: paths.liveDir.appendingPathComponent("catalog.json")) == Data("OLD-CATALOG".utf8),
                "the catalog.json swapped before the fault was swapped back")
        #expect(changes.posts == 1,
                "the live set changed (and changed back) and PeopleStoreChange was posted \(changes.posts) time(s)")
    }

    /// The other side: a clean swap posts exactly once, on the centre it
    /// was handed (no double post from syncFromMaster and atomicSwap), and
    /// the old set becomes .sync-previous.
    @Test
    func aCleanSwapPostsThePeopleChangeOnce() async throws {
        let root = scratchDir("rt-swap-once")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(root: root, changes: changes.center)

        await viewer.syncFromMaster()

        #expect(viewer.state.isSynced, "expected .synced, got \(viewer.state.phase)")
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_a.jpg").path))
        #expect(!fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_old.jpg").path))
        #expect(fm.fileExists(atPath: paths.previousDir.appendingPathComponent("POI/face_old.jpg").path))
        #expect(!fm.fileExists(atPath: paths.stagingDir.path))
        #expect(changes.posts == 1)
    }

    /// A swap whose very first move (live catalog.json aside) fails never
    /// touched live: no post, and live and the previous generation are
    /// untouched. (Codex #5: moving live aside and back is NOT "nothing" —
    /// that case posts, `aReplacementThatFailsAndIsRestoredStillPosts`.)
    @Test
    func aSwapWhoseFirstMoveFailsPostsNothing() throws {
        let root = scratchDir("rt-swap-nomove")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        let fm = FileManager.default
        for dir in [paths.liveDir, paths.stagingDir, paths.previousDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("LIVE".utf8).write(to: paths.liveDir.appendingPathComponent("catalog.json"))
        try Data("STAGED".utf8).write(to: paths.stagingDir.appendingPathComponent("catalog.json"))
        try Data("PREVIOUS".utf8).write(to: paths.previousDir.appendingPathComponent("catalog.json"))
        let changes = PeopleChangeCounter()
        let sync = CatalogSync(
            paths: paths,
            hostnameSource: FixedHostname(value: "ricksmacbookpro.local"),
            rsyncRunner: StubRsync(sourceTree: root),
            masterHostname: "RicksM4.local",
            remoteUser: "rickb",
            peopleChanges: changes.center,
            // The live catalog.json cannot be moved aside: the first move.
            move: { from, to in
                if from.lastPathComponent == "catalog.json", from.deletingLastPathComponent().lastPathComponent == "live" {
                    throw POSIXError(.EIO)
                }
                try CatalogSync.renameIntoPlace(from, to)
            },
            log: { _ in })

        #expect(throws: (any Error).self) { try sync.atomicSwap() }
        #expect(try Data(contentsOf: paths.liveDir.appendingPathComponent("catalog.json")) == Data("LIVE".utf8))
        #expect(try Data(contentsOf: paths.previousDir.appendingPathComponent("catalog.json")) == Data("PREVIOUS".utf8))
        #expect(changes.posts == 0)
    }

    /// The move-in primitive itself: rename(2) replaces an EMPTY directory
    /// (what a reader's mkdir leaves) and refuses a non-empty one, moving
    /// nothing.
    @Test
    func renameIntoPlaceReplacesAnEmptyDirectoryAndRefusesAFullOne() throws {
        let root = scratchDir("rt-renameintoplace")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let src = root.appendingPathComponent("src", isDirectory: true)
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        let full = root.appendingPathComponent("full", isDirectory: true)
        for dir in [src, empty, full] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("NEW".utf8).write(to: src.appendingPathComponent("x"))
        try Data("KEEP".utf8).write(to: full.appendingPathComponent("y"))

        #expect(throws: POSIXError.self) { try CatalogSync.renameIntoPlace(src, full) }
        #expect(try Data(contentsOf: full.appendingPathComponent("y")) == Data("KEEP".utf8), "a full folder is never replaced")
        #expect(fm.fileExists(atPath: src.appendingPathComponent("x").path), "nothing moved")

        try CatalogSync.renameIntoPlace(src, empty)
        #expect(try Data(contentsOf: empty.appendingPathComponent("x")) == Data("NEW".utf8))
        #expect(!fm.fileExists(atPath: src.path))
    }
}

// MARK: - Atomic swap rotation

@Suite(.scratchCleanup)
@MainActor
struct AtomicSwapTests {

    @Test
    func swapMovesLiveToPreviousAndStagingToLive() throws {
        let root = scratchDir("swap")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        let fm = FileManager.default
        try fm.createDirectory(at: paths.liveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)

        // Pre-populate live with an "old" catalog.
        try Data("OLD".utf8).write(
            to: paths.liveDir.appendingPathComponent("catalog.json"))
        try Data("OLD-PREV".utf8).write(
            to: paths.liveDir.appendingPathComponent("catalog.json.prev"))
        // Pre-populate staging with a "new" catalog + matching manifest.
        try Data("NEW".utf8).write(
            to: paths.stagingDir.appendingPathComponent("catalog.json"))
        try Data("NEW-PREV".utf8).write(
            to: paths.stagingDir.appendingPathComponent("catalog.json.prev"))
        try Data("NEW-MANIFEST".utf8).write(
            to: paths.stagingDir.appendingPathComponent("manifest.sha256"))

        let runner = StubRsync(sourceTree: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "ricksmacbookpro.local",
                            masterHost: "RicksM4.local",
                            runner: runner)
        try sync.atomicSwap()

        // Live now has the new bytes.
        let liveCatalog = try Data(contentsOf:
            paths.liveDir.appendingPathComponent("catalog.json"))
        #expect(liveCatalog == Data("NEW".utf8))
        let liveManifest = try Data(contentsOf:
            paths.liveDir.appendingPathComponent("manifest.sha256"))
        #expect(liveManifest == Data("NEW-MANIFEST".utf8))

        // Previous holds the old bytes.
        let prevCatalog = try Data(contentsOf:
            paths.previousDir.appendingPathComponent("catalog.json"))
        #expect(prevCatalog == Data("OLD".utf8))

        // Staging dir is gone.
        #expect(!fm.fileExists(atPath: paths.stagingDir.path),
                "staging dir should be removed after a successful swap")
    }

    @Test
    func swapWipesPreviousFromPriorGeneration() throws {
        let root = scratchDir("swap-rot")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(under: root)
        let fm = FileManager.default
        try fm.createDirectory(at: paths.liveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.stagingDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.previousDir, withIntermediateDirectories: true)
        // Stale leftover from a previous swap that should be wiped.
        try Data("STALE-FROM-2-GENERATIONS-AGO".utf8).write(
            to: paths.previousDir.appendingPathComponent("catalog.json"))

        try Data("LIVE-NOW".utf8).write(
            to: paths.liveDir.appendingPathComponent("catalog.json"))
        try Data("STAGED-NEW".utf8).write(
            to: paths.stagingDir.appendingPathComponent("catalog.json"))

        let runner = StubRsync(sourceTree: paths.liveDir)
        let sync = makeSync(paths: paths,
                            localHost: "ricksmacbookpro.local",
                            masterHost: "RicksM4.local",
                            runner: runner)
        try sync.atomicSwap()

        // Previous now holds the prior LIVE-NOW, not the stale 2-generations-ago.
        let prev = try Data(contentsOf:
            paths.previousDir.appendingPathComponent("catalog.json"))
        #expect(prev == Data("LIVE-NOW".utf8),
                "previous must be reset to the just-prior live, not pile up generations")
    }
}

// MARK: - rsync argument construction (regression: master-offline space bug)
//
// Verified 2026-06-05: Apple's openrsync (protocol 29, default on
// macOS 26.x) space-splits the remote source path so a literal space
// in "/Users/rickb/Library/Application Support/VideoScan/" gets
// treated as two separate source paths and both fail with "No such
// file or directory" — manifesting in the UI as "master offline."
// The fix is to backslash-escape spaces in the remote root. These
// tests pin that escape into place so it can't silently regress.

@Suite(.scratchCleanup)
@MainActor
struct RsyncArgumentsSpaceEscapeTests {

    /// Build a CatalogSync configured as a viewer pointing at a typical
    /// master. We don't need a real runner — we just want to inspect
    /// the args. Pass through whatever path the test cares about as
    /// stagingDir.
    private func makeViewer(masterHost: String = "RicksM4.local") -> CatalogSync {
        let root = TestScratch.reserved("vs-rsync-args-test-")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = CatalogSyncPaths(
            liveDir: root.appendingPathComponent("live"),
            stagingDir: root.appendingPathComponent("staging"),
            previousDir: root.appendingPathComponent("previous"),
            lastSyncFile: root.appendingPathComponent("last_sync.txt")
        )
        return makeSync(
            paths: paths,
            localHost: "ricksm5.local",   // viewer
            masterHost: masterHost,
            runner: StubRsync(sourceTree: paths.liveDir)
        )
    }

    @Test
    func remoteSourcePathEscapesTheSpaceInApplicationSupport() {
        let sync = makeViewer()
        let staging = URL(fileURLWithPath: "/tmp/staging")
        let args = sync.rsyncArguments(stagingDir: staging)

        // The remote source is the argument that ends with VideoScan/
        // (and contains an @ for user@host:).
        guard let source = args.first(where: { $0.contains("@") && $0.hasSuffix("VideoScan/") }) else {
            Issue.record("Expected a remote source arg ending in VideoScan/")
            return
        }

        // Regression: openrsync space-splits without the escape. Pin
        // the backslash-escape into the args so future refactors can't
        // silently reintroduce the "master offline" bug.
        #expect(source.contains(#"Application\ Support"#),
                "Remote source must have a backslash-escaped space in \"Application Support\" so openrsync doesn't split the path: got \(source)")
        #expect(!source.contains("Application Support") || source.contains(#"Application\ Support"#),
                "Unescaped space must not appear in the remote source path")
    }

    @Test
    func remoteSourceTargetsMasterHostnameAndRemoteUser() {
        let sync = makeViewer(masterHost: "RicksM4.local")
        let staging = URL(fileURLWithPath: "/tmp/staging")
        let args = sync.rsyncArguments(stagingDir: staging)
        let source = args.first(where: { $0.contains("@") })
        #expect(source != nil)
        #expect(source?.hasPrefix("rickb@RicksM4.local:") == true,
                "Remote source must be rickb@<master>:; got \(source ?? "nil")")
    }

    @Test
    func sshOptionsIncludeBatchModeAndConnectTimeout() {
        // Tight reachability gate so a master-offline viewer doesn't
        // hang the launch; BatchMode so a missing key fails fast
        // instead of prompting.
        let sync = makeViewer()
        let args = sync.rsyncArguments(stagingDir: URL(fileURLWithPath: "/tmp/staging"))
        guard let dashE = args.firstIndex(of: "-e"), dashE + 1 < args.count else {
            Issue.record("Expected -e <ssh opts> in rsync args")
            return
        }
        let sshOpts = args[dashE + 1]
        #expect(sshOpts.contains("BatchMode=yes"))
        #expect(sshOpts.contains("ConnectTimeout="))
    }

    @Test
    func includesCatalogJsonAndManifestAndPoiTree() {
        let sync = makeViewer()
        let args = sync.rsyncArguments(stagingDir: URL(fileURLWithPath: "/tmp/staging"))
        #expect(args.contains("--include=catalog.json"))
        #expect(args.contains("--include=catalog.json.prev"))
        #expect(args.contains("--include=manifest.sha256"))
        #expect(args.contains("--include=POI/"))
        #expect(args.contains("--include=POI/**"))
        #expect(args.contains("--exclude=*"),
                "Excludes-all-else must come AFTER the includes so they win.")
    }

    @Test
    func stagingDestEndsWithTrailingSlash() {
        // rsync semantics: trailing slash on the source mirrors the
        // *contents*, not the directory itself. Same convention on
        // dest avoids the "VideoScan/VideoScan/" mistake.
        let sync = makeViewer()
        let staging = URL(fileURLWithPath: "/tmp/staging")
        let args = sync.rsyncArguments(stagingDir: staging)
        #expect(args.last == "/tmp/staging/")
    }
}

// MARK: - GH #564 review: a failed swap keeps the last good set live

extension SyncRoundTripTests {

    /// RED at CatalogSync.swift:1149-1155. The live POI/ is moved aside
    /// (1149) and, when the staged move (1155) throws, never moved back: the
    /// viewer is left with NO People folder although the last good one is
    /// sitting in .sync-previous. The branch's own test asserts that state
    /// as expected and then announces it to every People projection.
    /// Expected: a swap that fails leaves the last good set live.
    /// (The fault moved from a FileManager override to the `move` seam with
    /// the fix: every move of the swap now goes through it.)
    @Test
    func aSwapThatThrowsHalfWayLeavesTheLastGoodPeopleLive() async throws {
        let root = scratchDir("rev564-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(
            root: root, move: Self.stagedPOIMoveInFails, changes: changes.center)

        await viewer.syncFromMaster()

        #expect(!viewer.state.isSynced, "the fault must have fired")
        #expect(FileManager.default.fileExists(
                    atPath: paths.liveDir.appendingPathComponent("POI/face_old.jpg").path),
                "a failed swap must leave the last good People folder in place, not in .sync-previous")
    }

    /// RED at CatalogSync.swift:1135-1137. The retry begins by DELETING
    /// .sync-previous — which, after one half-failed swap, holds the only
    /// copy of the last good POI/. A second failure and the last good People
    /// folder exists nowhere on the viewer.
    /// Expected: the last good set survives any number of failed swaps.
    @Test
    func twoFailedSwapsInARowStillHoldTheLastGoodPeopleSomewhere() async throws {
        let root = scratchDir("rev564-twice")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(
            root: root, move: Self.stagedPOIMoveInFails, changes: changes.center)

        await viewer.syncFromMaster()
        await viewer.syncFromMaster()   // the 90 s auto-refresh, same fault

        #expect(!viewer.state.isSynced, "the fault must have fired")
        let fm = FileManager.default
        let live = fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_old.jpg").path)
        let previous = fm.fileExists(atPath: paths.previousDir.appendingPathComponent("POI/face_old.jpg").path)
        #expect(live || previous,
                "the last good People folder was deleted by the retry (live: \(live), .sync-previous: \(previous))")
    }

    /// RED at CatalogSync.swift:1149-1155. Between the two moves the live
    /// POI/ does not exist; a concurrent reader's `storeDir` getter recreates
    /// it empty, and `moveItem(staged -> live)` then fails with "file
    /// exists". A healthy sync becomes "swap failed" and the viewer shows an
    /// EMPTY People folder until the next sync.
    /// Expected: a reader cannot make the swap fail (no window in which the
    /// live folder is missing).
    @Test
    func aReaderRecreatingPOIBetweenTheTwoMovesDoesNotFailTheSwap() async throws {
        let root = scratchDir("rev564-reader")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(
            root: root, move: Self.readerRecreatesLivePOI, changes: changes.center)

        await viewer.syncFromMaster()

        #expect(viewer.state.isSynced, "expected .synced, got \(viewer.state.phase)")
        #expect(FileManager.default.fileExists(
                    atPath: paths.liveDir.appendingPathComponent("POI/face_a.jpg").path),
                "the master's People folder must be live after the sync")
    }
}

// MARK: - GH #564 Codex round: rollback that fails, the third move, publishing .sync-previous, posting

/// Log lines a CatalogSync wrote (its `log` sink), for assertions.
private final class SyncLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

/// An rsync that gets part way (creates the staging dir, writes a file)
/// and then fails — what a master going offline mid-sync looks like.
private struct PartialThenFailRsync: RsyncRunner {
    func run(args: [String], destDir: URL) async -> RsyncOutcome {
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try? Data("partial".utf8).write(to: destDir.appendingPathComponent("catalog.json"))
        return RsyncOutcome(succeeded: false, exitCode: 255, stderr: "ssh: connect to host: Host is down")
    }
}

/// A switch a test flips between syncs.
private final class RecoveryGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var open: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Every file named `name` anywhere under `root`.
private func filesNamed(_ name: String, under root: URL) -> [URL] {
    guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
    return walker.compactMap { $0 as? URL }.filter { $0.lastPathComponent == name }
}

extension SyncRoundTripTests {

    /// Codex P1 #1. RED before the fix: a rollback that could not put the
    /// old POI/ back left it in the staging dir, the next sync's rsync wiped
    /// it, and the log still said "the last good set stays live".
    @Test
    func aRollbackThatFailsKeepsTheOldGenerationOutOfTheNextSyncsReach() async throws {
        let root = scratchDir("c564-rollback-fails")
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = SyncLogLines()
        let (viewer, paths) = try viewerOverMaster(
            root: root,
            move: { from, to in
                // The staged POI/ cannot move in, and the old one cannot go back.
                if Self.isStagedPOI(from) || from.lastPathComponent.hasPrefix(".POI.old-") { throw POSIXError(.EIO) }
                try CatalogSync.renameIntoPlace(from, to)
            },
            log: { lines.append($0) }, changes: PeopleChangeCounter().center)

        await viewer.syncFromMaster()
        await viewer.syncFromMaster()   // the next sync: rsync mirrors (wipes) the staging dir

        #expect(!viewer.state.isSynced)
        let survivors = filesNamed("face_old.jpg", under: root).filter { !$0.path.contains("/staging/") }
        #expect(!survivors.isEmpty, "the old People folder was destroyed by the next sync")
        #expect(!lines.all.contains { $0.contains("last good set") && $0.contains("live") },
                "a rollback that failed must not claim the last good set is live: \(lines.all)")
        _ = paths
    }

    /// Codex P1 #2. RED before the fix: the third move (aside -> staged path)
    /// was outside the entry's rollback; when it threw, the entry stayed new
    /// while the earlier ones rolled back — a MIXED live set. Here a reader
    /// re-creates the staged path (empty) right after the move in.
    @Test
    func aThirdMoveThatMeetsARecreatedPathNeverLeavesLiveMixed() async throws {
        let root = scratchDir("c564-third-move")
        defer { try? FileManager.default.removeItem(at: root) }
        let (viewer, paths) = try viewerOverMaster(
            root: root,
            move: { from, to in
                try CatalogSync.renameIntoPlace(from, to)
                if Self.isStagedPOI(from) {
                    try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
                }
            },
            changes: PeopleChangeCounter().center)

        await viewer.syncFromMaster()

        let fm = FileManager.default
        let catalog = try Data(contentsOf: paths.liveDir.appendingPathComponent("catalog.json"))
        let oldPOI = fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_old.jpg").path)
        let newPOI = fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_a.jpg").path)
        let allOld = catalog == Data("OLD-CATALOG".utf8) && oldPOI && !newPOI
        let allNew = catalog != Data("OLD-CATALOG".utf8) && newPOI && !oldPOI
        #expect(allOld || allNew, "live is mixed: old catalog \(catalog == Data("OLD-CATALOG".utf8)), old POI \(oldPOI), new POI \(newPOI)")
    }

    /// Codex P1 #2, driven through the seam: the THIRD move (aside -> staged
    /// path) of POI/ fails. The entry's first two moves and catalog.json's
    /// three are undone: live is the whole old set again, nothing is left
    /// for a recovery folder, and the change is posted.
    @Test
    func aThirdMoveThatFailsRollsTheWholeEntryBack() async throws {
        let root = scratchDir("c564-third-fails")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(
            root: root,
            move: { from, to in
                if from.lastPathComponent.hasPrefix(".POI.old-"), Self.isStagedPOI(to) { throw POSIXError(.EIO) }
                try CatalogSync.renameIntoPlace(from, to)
            },
            changes: changes.center)

        await viewer.syncFromMaster()

        let fm = FileManager.default
        #expect(!viewer.state.isSynced)
        #expect(try Data(contentsOf: paths.liveDir.appendingPathComponent("catalog.json")) == Data("OLD-CATALOG".utf8))
        #expect(fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_old.jpg").path))
        #expect(!fm.fileExists(atPath: paths.liveDir.appendingPathComponent("POI/face_a.jpg").path))
        let recoveries = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasPrefix(CatalogSync.recoveryPrefix) }
        #expect(recoveries.isEmpty, "a clean rollback needs no recovery folder: \(recoveries)")
        #expect(changes.posts == 1)
    }

    /// Codex round 2, P1 #2. RED before the fix: recovery folders were
    /// pruned to the newest three. The old People folder went to the FIRST
    /// one; later failures (a reader having re-created an EMPTY live POI/)
    /// made recovery folders holding nothing, and the fourth pruned the only
    /// real copy. Seeded once; the rounds are a second apart so the first
    /// copy is the oldest by name.
    @Test
    func theOnlyOldCopySurvivesRepeatedFailedSwaps() async throws {
        let root = scratchDir("c564-recovery-keep")
        defer { try? FileManager.default.removeItem(at: root) }
        let (viewer, paths) = try viewerOverMaster(
            root: root,
            move: { from, to in
                // POI/ cannot move in, and the old one cannot go back.
                if Self.isStagedPOI(from) || from.lastPathComponent.hasPrefix(".POI.old-") { throw POSIXError(.EIO) }
                try CatalogSync.renameIntoPlace(from, to)
            },
            changes: PeopleChangeCounter().center)
        let livePOI = paths.liveDir.appendingPathComponent("POI", isDirectory: true)
        for round in 0..<4 {
            if round > 0 {
                try? await Task.sleep(for: .milliseconds(1_100))
                // A reader re-creates the live POI/, EMPTY.
                try FileManager.default.createDirectory(at: livePOI, withIntermediateDirectories: true)
            }
            await viewer.syncFromMaster()
        }
        let survivors = filesNamed("face_old.jpg", under: root).filter { !$0.path.contains("/staging/") }
        #expect(!survivors.isEmpty, "the only old People folder was deleted after repeated failed swaps")
    }

    /// Codex round 2, P1 #1. RED before the fix: when moving the staging dir
    /// to a recovery folder ALSO failed, the old generation stayed in the
    /// staging dir and the next sync's rsync reused (wiped) it. Now that
    /// staging dir is poisoned: the next sync retries the evacuation and
    /// refuses to rsync while it fails; once it works, the old copy is in a
    /// recovery folder.
    @Test
    func aStagingDirThatCouldNotBeEvacuatedIsNeverReused() async throws {
        let root = scratchDir("c564-poisoned")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = RecoveryGate()
        let (viewer, _) = try viewerOverMaster(
            root: root,
            move: { from, to in
                if Self.isStagedPOI(from) || from.lastPathComponent.hasPrefix(".POI.old-") { throw POSIXError(.EIO) }
                if to.lastPathComponent.hasPrefix(".sync-recovery-"), !gate.open { throw POSIXError(.EIO) }
                try CatalogSync.renameIntoPlace(from, to)
            },
            changes: PeopleChangeCounter().center)

        await viewer.syncFromMaster()   // swap, rollback AND evacuation fail
        await viewer.syncFromMaster()   // must not rsync over the old copy
        #expect(!filesNamed("face_old.jpg", under: root).isEmpty, "the next sync wiped the only old People folder")

        gate.open = true
        await viewer.syncFromMaster()   // evacuation now works
        let kept = filesNamed("face_old.jpg", under: root).filter { $0.path.contains("/.sync-recovery-") }
        #expect(!kept.isEmpty, "the old People folder is in a recovery folder")
    }

    /// Codex round 3. RED before the fix: the swap AND its rollback failed,
    /// and so did evacuating the staging dir AND writing the poison marker
    /// (the staging dir's parent had become unwritable). A relaunch — a
    /// fresh CatalogSync, no in-memory flag, no marker — rsync'd into that
    /// staging dir and deleted the retired generation. No reseeding.
    @Test
    func aRelaunchNeverRsyncsOverAStagingDirThatHoldsTheOldGeneration() async throws {
        let root = scratchDir("c564-relaunch")
        let fm = FileManager.default
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? fm.removeItem(at: root)
        }
        let rootPath = root.path
        let (viewer, paths) = try viewerOverMaster(
            root: root,
            move: { from, to in
                if Self.isStagedPOI(from) {
                    // From here on the parent of the staging dir is read-only:
                    // no recovery folder, no marker can be made.
                    try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: rootPath)
                    throw POSIXError(.EIO)
                }
                if from.lastPathComponent.hasPrefix(".POI.old-") { throw POSIXError(.EIO) }
                try CatalogSync.renameIntoPlace(from, to)
            },
            changes: PeopleChangeCounter().center)
        await viewer.syncFromMaster()
        #expect(!viewer.state.isSynced)

        // Relaunch: a fresh engine over the same folders.
        let relaunched = CatalogSync(
            paths: paths,
            hostnameSource: FixedHostname(value: "ricksmacbookpro.local"),
            rsyncRunner: StubRsync(sourceTree: root.appendingPathComponent("master", isDirectory: true)),
            masterHostname: "RicksM4.local",
            remoteUser: "rickb",
            log: { _ in })
        await relaunched.syncFromMaster()

        #expect(!relaunched.state.isSynced, "a staging dir holding an old generation must not be synced over")
        #expect(!filesNamed("face_old.jpg", under: root).isEmpty, "the relaunched sync's rsync deleted the retired generation")
    }

    /// The other side of round 3's rule ("a staging dir found at the start
    /// of a sync may hold an old generation"): the ordinary failures drop
    /// their staging dir, so they never make a recovery folder. An offline
    /// master, retried, leaves none; nor does a cleanly rolled-back swap
    /// followed by a good sync.
    @Test
    func ordinaryFailuresNeverMakeARecoveryFolder() async throws {
        let root = scratchDir("c564-no-spurious-recovery")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let paths = makePaths(under: root)
        let offline = CatalogSync(
            paths: paths, hostnameSource: FixedHostname(value: "ricksmacbookpro.local"),
            rsyncRunner: PartialThenFailRsync(), masterHostname: "RicksM4.local", remoteUser: "rickb", log: { _ in })
        for _ in 0..<3 { await offline.syncFromMaster() }
        #expect(!offline.state.isSynced)

        let gate = RecoveryGate()   // closed: the staged POI/ cannot move in (the rollback is clean)
        let (viewer, viewerPaths) = try viewerOverMaster(
            root: root.appendingPathComponent("v", isDirectory: true),
            move: { from, to in
                if Self.isStagedPOI(from), !gate.open { throw POSIXError(.EIO) }
                try CatalogSync.renameIntoPlace(from, to)
            },
            changes: PeopleChangeCounter().center)
        await viewer.syncFromMaster()
        #expect(!viewer.state.isSynced)
        gate.open = true
        await viewer.syncFromMaster()
        #expect(viewer.state.isSynced, "\(viewer.state.phase)")

        for dir in [root, viewerPaths.liveDir.deletingLastPathComponent()] {
            let recoveries = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(CatalogSync.recoveryPrefix) }
            #expect(recoveries.isEmpty, "spurious recovery folders in \(dir.path): \(recoveries)")
        }
    }

    /// Codex P1 #3. RED before the fix: .sync-previous was deleted (here: its
    /// files were, before the folder refused), the publish failure was only
    /// logged, the sync said "synced", and the generation just retired from
    /// live was left in the disposable staging dir.
    @Test
    func aPreviousThatCannotBeReplacedFailsTheSyncAndLosesNoGeneration() async throws {
        let root = scratchDir("c564-previous")
        let fm = FileManager.default
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        let previous = locked.appendingPathComponent("previous", isDirectory: true)
        try fm.createDirectory(at: previous, withIntermediateDirectories: true)
        try Data("PREVIOUS-GENERATION".utf8).write(to: previous.appendingPathComponent("catalog.json"))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? fm.removeItem(at: root)
        }
        let (viewer, paths) = try viewerOverMaster(root: root, previousDir: previous,
                                                   changes: PeopleChangeCounter().center)

        await viewer.syncFromMaster()

        #expect(!viewer.state.isSynced, "a .sync-previous that could not be kept is not a clean sync")
        #expect(try Data(contentsOf: previous.appendingPathComponent("catalog.json")) == Data("PREVIOUS-GENERATION".utf8),
                "the previous generation must survive")
        let retired = filesNamed("face_old.jpg", under: root).filter { !$0.path.hasPrefix(paths.stagingDir.path) }
        #expect(!retired.isEmpty, "the generation just retired from live must be kept out of the staging dir")
    }

    /// Codex P2 #5. RED before the fix: the live catalog.json was moved
    /// aside (a reader could see it missing) and put back after the staged
    /// one failed to move in — and nothing was posted, because no "step"
    /// had completed.
    @Test
    func aReplacementThatFailsAndIsRestoredStillPosts() async throws {
        let root = scratchDir("c564-post-restored")
        defer { try? FileManager.default.removeItem(at: root) }
        let changes = PeopleChangeCounter()
        let (viewer, paths) = try viewerOverMaster(
            root: root,
            move: { from, to in
                if from.lastPathComponent == "catalog.json", from.deletingLastPathComponent().lastPathComponent == "staging" {
                    throw POSIXError(.EIO)
                }
                try CatalogSync.renameIntoPlace(from, to)
            },
            changes: changes.center)

        await viewer.syncFromMaster()

        #expect(!viewer.state.isSynced)
        #expect(try Data(contentsOf: paths.liveDir.appendingPathComponent("catalog.json")) == Data("OLD-CATALOG".utf8))
        #expect(changes.posts == 1, "live was moved aside and back; PeopleStoreChange was posted \(changes.posts) time(s)")
    }
}
