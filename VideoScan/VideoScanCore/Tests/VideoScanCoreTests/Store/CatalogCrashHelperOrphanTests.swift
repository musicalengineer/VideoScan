// CatalogCrashHelperOrphanTests.swift
// GH #556 (2026-12-06): `catalog-crash-helper commit-loop` was `while true`
// with no exit. When the test that spawned it died between the spawn and its
// SIGKILL (a lane timeout, a crash), the helper was reparented to launchd and
// committed forever — one orphan wrote a 220 GB scratch catalog on the M4
// over eleven days.
//
//   LOGIC      the helper is spawned by an INTERMEDIATE process that waits
//              for the first commit and then exits; the helper must be gone
//              within seconds and say why. Second bound: a commit ceiling
//              ends the loop by itself.
//   ISOLATION  one temp folder per test. A red run leaves no orphan: the
//              test SIGKILLs the one pid it spawned (and only after the
//              kernel says that pid is still catalog-crash-helper).
//   SCALE / MEDIA  N/A.
//
// For Rick: the intermediate is `/bin/sh -c '<helper> … & echo $! > pidfile'`
// — fork/exec a child that forks a grandchild and exits, the classic way a
// process ends up with ppid 1.

import Foundation
import Testing
@testable import VideoScanCore

@Suite("catalog-crash-helper — never outlives its parent, never loops forever (GH #556)", .serialized)
struct CatalogCrashHelperOrphanTests {

    /// The intermediate: start the helper in the background, record its pid,
    /// wait (bounded, 60 s) for its first COMMITTED line, exit. $1 helper,
    /// $2 catalog, $3 helper output, $4 pid file.
    static let intermediateScript = #"""
        "$1" commit-loop "$2" > "$3" 2>&1 &
        echo $! > "$4"
        n=0
        while ! grep -q '^COMMITTED ' "$3" 2>/dev/null; do
          n=$((n+1))
          if [ "$n" -gt 1200 ]; then exit 9; fi
          sleep 0.05
        done
        exit 0
        """#

    @Test("RED→GREEN #556: the helper's parent exits while it is committing — the helper is gone within 5 s and says why",
          .timeLimit(.minutes(3)))
    func helperExitsWhenItsParentDies() async throws {
        let helper = try #require(HardKillChild.helperURL(),
                                  "catalog-crash-helper was not built beside the test bundle (swift build builds every target)")
        let scene = try ImporterScene.make(healthyRows: 20)
        defer { scene.remove() }
        let imported = await scene.run()
        _ = try #require(imported.outcome.reconciliation, Comment(rawValue: "\(imported.outcome)"))

        let output = scene.directory.appendingPathComponent("orphan-helper.log")
        let pidFile = scene.directory.appendingPathComponent("orphan-helper.pid")
        let intermediate = try HardKillChild.start(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", Self.intermediateScript, "sh", helper.path, scene.databaseURL.path, output.path, pidFile.path],
            output: scene.directory.appendingPathComponent("intermediate.log"))
        // Whatever happens below, the helper this test started does not survive it.
        defer { Self.killHelperIfAlive(pidFile: pidFile, helper: helper) }

        let status = try await Self.waitForExit(intermediate.pid, seconds: 90)
        #expect(status == 0, "the intermediate saw no commit (exit \(status)): \(Self.lines(output).suffix(3))")
        let pid = try #require(Self.pid(in: pidFile), "the intermediate recorded no helper pid")
        #expect(Self.lines(output).contains { $0.hasPrefix("COMMITTED ") }, "the helper was committing when its parent exited")

        // The parent is gone. One commit may be in flight; then the helper must stop.
        let gone = await Self.waitUntil(seconds: 5) { !Self.isAlive(pid) }
        let tail = Self.lines(output).suffix(2)
        #expect(gone, "catalog-crash-helper \(pid) is still committing 5 s after its parent exited: \(tail)")
        #expect(Self.lines(output).last?.hasPrefix("STOPPED parent gone") == true, "\(tail)")

        // What it left is a catalog, not a wreck: it stopped BETWEEN commits.
        #expect(try CatalogHardKillTests.integrityCheck(scene.databaseURL) == ["ok"])
    }

    @Test("RED→GREEN #556: the second bound — a commit ceiling ends the loop by itself (exit 7), parent alive",
          .timeLimit(.minutes(3)))
    func commitCeilingEndsTheLoop() async throws {
        let helper = try #require(HardKillChild.helperURL(),
                                  "catalog-crash-helper was not built beside the test bundle (swift build builds every target)")
        let scene = try ImporterScene.make(healthyRows: 20)
        defer { scene.remove() }
        let imported = await scene.run()
        _ = try #require(imported.outcome.reconciliation, Comment(rawValue: "\(imported.outcome)"))

        let output = scene.directory.appendingPathComponent("ceiling-helper.log")
        let child = try HardKillChild.start(helper, arguments: ["commit-loop", scene.databaseURL.path, "3"], output: output)
        var reaped = false
        defer { if !reaped { kill(child.pid, SIGKILL); var s: Int32 = 0; waitpid(child.pid, &s, 0) } }

        let status = try await Self.waitForExit(child.pid, seconds: 90)
        reaped = true
        let lines = Self.lines(output)
        #expect(status == 7, "exit \(status): \(lines.suffix(3))")
        #expect(lines.filter { $0.hasPrefix("COMMITTED ") }.count == 3, "\(lines)")
        #expect(lines.last?.hasPrefix("STOPPED ceiling") == true, "\(lines.suffix(2))")
    }

    // MARK: - Process plumbing

    static func lines(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    static func pid(in file: URL) -> pid_t? {
        (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// `kill(pid, 0)` sends nothing; ESRCH means no such process. (The helper
    /// is a grandchild reparented to launchd, which reaps it at once, so it
    /// does not linger as a zombie.)
    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }

    static func waitUntil(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// Reap a direct child and return its exit code (128 + signal when it
    /// died of one). On the deadline the child is SIGKILLed, reaped, and the
    /// wait throws.
    static func waitForExit(_ pid: pid_t, seconds: Double) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(seconds)
        var status: Int32 = 0
        while Date() < deadline {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                let signal = status & 0x7f
                return signal == 0 ? (status >> 8) & 0xff : 128 + signal
            }
            if waited == -1 && errno != EINTR { throw FixtureFailure(words: "waitpid(\(pid)): \(String(cString: strerror(errno)))") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        kill(pid, SIGKILL)
        waitpid(pid, &status, 0)
        throw FixtureFailure(words: "process \(pid) did not exit within \(seconds) s")
    }

    /// Cleanup for a red run: SIGKILL the helper this test started — only
    /// that pid, and only while the kernel still names it as the helper
    /// binary (a recycled pid is never signalled).
    static func killHelperIfAlive(pidFile: URL, helper: URL) {
        guard let pid = pid(in: pidFile), pid > 1, isAlive(pid) else { return }
        var buffer = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        guard length > 0 else { return }
        guard let name = String(bytes: buffer.prefix(length).map { UInt8(bitPattern: $0) }, encoding: .utf8) else { return }
        let path = URL(fileURLWithPath: name).resolvingSymlinksInPath().path
        guard path == helper.resolvingSymlinksInPath().path else { return }
        kill(pid, SIGKILL)
    }
}
