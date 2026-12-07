import Testing
import Foundation
@testable import VideoScanCore

// GH #560 (related, Codex cycle #433): `PersonFactOverlayStore.update` is a
// read-modify-write of overlay.json with no lock. An Undo from the
// right-click menu during another person's Apply runs two of them at once on
// two worker threads; the later save is built from a load that missed the
// earlier one's entry, and that entry is gone. The store now serializes every
// read-modify-write of its file (one lock; C++: a std::mutex around
// load → mutate → publish).
// Synthetic people only (2026-08-03 privacy policy).

@Suite("PersonFactOverlayStore — concurrent read-modify-writes (GH #560)")
struct PersonFactOverlayStoreConcurrencyTests {

    private static func change(_ value: String) -> PersonRefreshChange {
        PersonRefreshChange(field: .birthDate, label: "Birth date", old: nil, new: value)
    }

    /// Two writers, each recording its own people, at the same time: every
    /// person either writer recorded is in the file afterwards.
    @Test func twoConcurrentUpdatesLoseNothing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-concurrency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersonFactOverlayStore(directory: directory)
        let perWriter = 15
        let at = Date()
        let failures = ErrorBox()
        DispatchQueue.concurrentPerform(iterations: 2) { writer in
            for n in 0..<perWriter {
                do {
                    _ = try store.update { overlay -> Bool? in
                        overlay.record([Self.change("\(1900 + n)")], familySearchID: "W\(writer)-\(n)",
                                       displayName: "Writer \(writer) person \(n)", at: at)
                        return true
                    }
                } catch {
                    failures.add("\(error)")
                }
            }
        }
        #expect(failures.all.isEmpty, "\(failures.all)")
        let keys = try store.loadForUpdate().entries.keys
        #expect(keys.count == 2 * perWriter,
                "\(2 * perWriter - keys.count) of \(2 * perWriter) applies were lost to a concurrent save")
    }
}

/// Mutex-guarded error list (C++: std::mutex + std::vector<std::string>).
private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

// Codex cycle #438-1 on the #560 branch: two writers both found overlay.json
// unreadable. A set it aside; C then applied a GOOD overlay; B, resuming,
// moved C's good file to `.bad-*` without looking again — every refresh
// vanished from the tree. Detection and quarantine are now one critical
// section: the set-aside re-reads the file under the lock and moves it only
// if it is still unreadable.
@Suite("PersonFactOverlayStore — set-aside only what is still unreadable (Codex #438-1)")
struct PersonFactOverlaySetAsideRecheckTests {

    @Test func aSecondSetAsideAfterAGoodApplyMovesNothing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-setaside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersonFactOverlayStore(directory: directory)
        try Data("{ not json".utf8).write(to: store.fileURL)
        // A and B have both seen it unreadable.
        #expect(throws: PersonFactOverlayStore.UnreadableOverlay.self) { try store.loadForUpdate() }
        let keptByA = try store.setAsideUnreadable(at: Date(timeIntervalSince1970: 1_800_000_000))
        // C applies a good overlay.
        _ = try store.update { overlay -> Bool? in
            overlay.record([PersonRefreshChange(field: .birthDate, label: "Birth date", old: nil, new: "1929")],
                           familySearchID: "CCCC-333", displayName: "C", at: Date())
            return true
        }
        // B resumes its set-aside.
        #expect(throws: (any Error).self) { try store.setAsideUnreadable(at: Date(timeIntervalSince1970: 1_800_000_100)) }
        #expect(try store.loadForUpdate().entries.keys.sorted() == ["CCCC-333"], "C's good overlay was set aside")
        let bad = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".bad-") }
        #expect(bad == [keptByA.lastPathComponent], "\(bad)")
    }

    /// The set-aside of a file that is really unreadable still works.
    @Test func anUnreadableFileIsStillSetAside() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-setaside-ok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PersonFactOverlayStore(directory: directory)
        try Data("{ not json".utf8).write(to: store.fileURL)
        let kept = try store.setAsideUnreadable()
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(try Data(contentsOf: kept) == Data("{ not json".utf8))
    }
}

// Review of #560, finding 4: `effective(canWrite: true)` takes the store's
// write lock to record a retirement. A write holds that lock across a full
// fsync and the journal append; the main thread must never wait behind it.
// On the main thread `effective` only TRIES the lock: busy → the same
// overlay with the superseded entries still not applied, retirement not
// recorded this time, one log line.
@Suite("PersonFactOverlayStore — the main thread never waits on the write lock (review #560-4)")
struct PersonFactOverlayMainThreadTryLockTests {

    @MainActor
    @Test func aRetirementOnTheMainThreadDuringAWriteDoesNotWait() throws {
        #expect(Thread.isMainThread, "precondition: this test runs on the main thread")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("overlay-mainlock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lines = LockedLines()
        let store = PersonFactOverlayStore(directory: directory, log: { lines.add($0) })
        let old = Date(timeIntervalSince1970: 1_700_000_000), pull = Date(timeIntervalSince1970: 1_800_000_000)
        var seed = PersonFactOverlay()
        seed.record([PersonRefreshChange(field: .birthDate, label: "Birth date", old: nil, new: "1929")],
                    familySearchID: "OLDD-111", displayName: "Old", at: old)
        try store.save(seed)

        // A writer holds the lock, parked after its publish.
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let writer = Thread {
            _ = try? store.update({ overlay -> Bool? in
                overlay.record([PersonRefreshChange(field: .birthDate, label: "Birth date", old: nil, new: "1950")],
                               familySearchID: "NEWW-222", displayName: "New", at: pull.addingTimeInterval(10))
                return true
            }, afterPublish: { _ in entered.signal(); release.wait() })
        }
        writer.start()
        entered.wait()
        // Watchdog: if the main thread does wait on the lock, the writer is
        // let go after 1 s so the test fails instead of hanging.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { release.signal() }

        let shown = store.effective(newestPullAt: pull, canWrite: true)
        // Evidence it did not wait: had it waited (the watchdog lets the
        // writer go), it would have taken the lock and recorded the
        // retirement. Read the file while the writer is still parked.
        let onDisk = try store.loadForUpdate()
        release.signal()
        #expect(onDisk.retired.isEmpty && onDisk.entries["OLDD-111"] != nil,
                "the main thread took the write lock and recorded the retirement")
        #expect(shown.entries["OLDD-111"] == nil, "a superseded entry was applied")
        #expect(lines.all.contains { $0.contains("retirement not recorded this load") }, "\(lines.all)")

        // Off the main thread, with the lock free, the retirement is recorded.
        let done = DispatchSemaphore(value: 0)
        Thread { _ = store.effective(newestPullAt: pull, canWrite: true); done.signal() }.start()
        done.wait()
        #expect(try store.loadForUpdate().retired.map(\.familySearchID) == ["OLDD-111"])
        #expect(try store.loadForUpdate().entries.keys.sorted() == ["NEWW-222"])
    }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}
