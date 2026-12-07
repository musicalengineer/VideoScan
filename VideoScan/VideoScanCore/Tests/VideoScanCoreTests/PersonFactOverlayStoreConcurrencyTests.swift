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
