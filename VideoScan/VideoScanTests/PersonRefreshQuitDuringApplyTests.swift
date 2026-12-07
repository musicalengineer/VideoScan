// PersonRefreshQuitDuringApplyTests.swift
// GH #560 (Codex cycle #433): start a person-refresh Apply, then quit with
// nothing else running. Quit returned .terminateNow; the detached overlay
// write could publish overlay.json during shutdown while the main-actor
// continuation that writes the OUTCOME line and the journal entry never ran.
//
// A "terminate" here is: the quit path's own settle step runs to its end
// (that is where the delegate replies), and from then on the main actor
// never runs again — the test snapshots disk and log while BLOCKING the main
// thread, so a continuation still queued there is exactly as lost as it is
// in a process that has exited.
//
// Five dimensions (CLAUDE.md):
//   LOGIC      quit sees an Apply / Undo that is writing, waits for it, and
//              the delegate's quit route uses that wait
//   SAFETY     after the simulated terminate, overlay and journal agree and
//              the run has its one OUTCOME line; a published overlay has its
//              journal entry even if the main actor never comes back
//   ISOLATION  a failed (revoked) Apply leaves nothing registered, so quit
//              does not wait on a write that is over
//   RELAUNCH   a fresh center over the same folder shows the refresh
//   SCALE / MEDIA  n/a (one person, no media)

import Foundation
import Testing
@testable import VideoScan
@testable import VideoScanCore

private typealias AF = PersonRefreshAppFixtures

private let walter = "Refresh from FamilySearch: Walter James Dunn (WWWW-111) — "

@MainActor
private struct QuitRig {
    let layout: AF.Layout
    let model: FamilyTreeLiveModel
    let lines = AF.Lines()
    let center: PersonRefreshCenter

    init(_ tag: String) throws {
        let layout = try AF.layout(tag: "quit560-\(tag)")
        self.layout = layout
        model = FamilyTreeLiveModel(originalsDirectory: layout.gedcom)
        model.personRefreshOverlayStore = layout.overlayStore
        model.loadNow()
        let lines = self.lines
        let sink = PersonRefreshNoteSink(videoscanLog: { lines.append($0) })
        center = PersonRefreshCenter(
            root: layout.refreshRoot, overlayStore: layout.overlayStore,
            makeCoordinator: { target, facts, _ in
                PersonRefreshCoordinator(
                    target: target, root: layout.refreshRoot, overlayStore: layout.overlayStore, installedFacts: facts,
                    locator: FamilySearchToolLocator(overridePath: layout.tool.path, candidatePaths: []),
                    launcher: AF.SilentLauncher(), pollInterval: .milliseconds(20), sink: sink)
            })
    }

    /// Walter, begun through the center, at review; his writes asked of `mode`.
    func atReview(mode: @escaping @Sendable () -> FamilyTreeAccessMode) async throws -> (PersonRefreshCoordinator, Set<String>) {
        let model = self.model
        let target = try #require(model.personRefreshTarget(for: "@I1@"))
        let coordinator = center.begin(target: target, installedFacts: { model.personFacts(familySearchID: "WWWW-111") },
                                       writeMode: mode)
        guard case .waiting(let output) = coordinator.phase else { throw CancellationError() }
        try AF.onePerson().write(to: output, atomically: true, encoding: .utf8)
        #expect(await AF.waitUntil { if case .ready = coordinator.phase { true } else { false } })
        guard case .ready(let diff) = coordinator.phase else { throw CancellationError() }
        return (coordinator, Set(diff.changes.map(\.field.key)))
    }

    var overlayFacts: [String: PersonFactOverlay.Fact] { layout.overlayStore.load().entries["WWWW-111"]?.facts ?? [:] }
    var journal: [PersonRefreshAudit.Entry] { PersonRefreshAudit.entries(directory: layout.refreshRoot, log: { _ in }) }
    var outcomes: [String] { lines.all.filter { $0.contains(" — done:") || $0.contains(" — failed:") } }

    /// The process has gone: the main thread is BLOCKED (never yields) while
    /// it waits up to `seconds` for overlay.json to carry Walter, then for a
    /// grace period in which any work NOT needing the main actor may finish.
    func snapshotAfterExit(seconds: Double = 5, grace: Double = 0.5) -> (facts: [String: PersonFactOverlay.Fact],
                                                                        journal: [PersonRefreshAudit.Entry],
                                                                        outcomes: [String]) {
        let deadline = Date().addingTimeInterval(seconds)
        while overlayFacts.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let graceEnd = Date().addingTimeInterval(grace)
        while journal.isEmpty, Date() < graceEnd { Thread.sleep(forTimeInterval: 0.01) }
        return (overlayFacts, journal, outcomes)
    }
}

@Suite("Refresh from FamilySearch — quit during an Apply (GH #560)", .serialized)
@MainActor
struct PersonRefreshQuitDuringApplyTests {

    /// THE DEFECT: Apply writing, Cmd-Q with nothing else running. After the
    /// quit's settle step (where the delegate replies), overlay.json, the
    /// journal and the log agree — and a relaunch shows the refresh.
    @Test func quitDuringAnApplyWaitsAndOverlayJournalAndOutcomeAgree() async throws {
        let rig = try QuitRig("apply")
        defer { rig.layout.remove() }
        let hold = AF.WriteHold()
        let (coordinator, keys) = try await rig.atReview(mode: hold.mode)
        let applying = Task { @MainActor in await coordinator.apply(selectedFieldKeys: keys) }
        await hold.waitUntilHeld()
        let seen = rig.center.hasWriteInFlight
        #expect(seen, "quit cannot see the Apply that is writing, so it replies .terminateNow")

        let quit = Task { @MainActor in await AppDelegate.settlePersonRefreshWritesForQuit(rig.center) }
        hold.release()
        await quit.value                     // the delegate replies here; then the process is gone
        let after = rig.snapshotAfterExit()

        #expect(after.facts.keys.sorted() == ["birthDate", "deathPlace", "marriageDate:MMMM-222"],
                "the Apply's facts are in overlay.json: \(after.facts)")
        #expect(after.journal.count == 1, "overlay.json was published with no journal entry (no audit trail)")
        if let entry = after.journal.first {
            #expect(entry.action == .applied && entry.familySearchID == "WWWW-111")
            #expect(Dictionary(uniqueKeysWithValues: entry.changes.map { ($0.field, $0.after) })
                    == after.facts.mapValues(\.value), "the journal and the overlay tell different stories")
        }
        #expect(after.outcomes.count == 1, "the run has START and no OUTCOME: \(rig.lines.all)")
        #expect(after.outcomes.first?.hasPrefix(PersonRefreshNoteSink.tag + " " + walter + "done: 3 fields changed") == true,
                "\(after.outcomes)")

        _ = await applying.value
        #expect(!rig.center.hasWriteInFlight, "a finished Apply is still registered")
        // Relaunch: a fresh center over the same folder shows the refresh.
        let relaunched = PersonRefreshCenter(root: rig.layout.refreshRoot, overlayStore: rig.layout.overlayStore)
        #expect(relaunched.hasRefresh(for: "WWWW-111"))
        #expect(relaunched.summary(for: "WWWW-111")?.changes.count == 3)
    }

    /// The write ORDER: the journal entry is written beside the overlay on the
    /// same worker, so a published overlay has its entry even when the main
    /// actor never comes back (a quit that hit its bound, a hang). No center,
    /// no quit wait — only the ordering is judged.
    @Test func aPublishedOverlayHasItsJournalEntryEvenIfTheMainActorNeverReturns() async throws {
        let rig = try QuitRig("order")
        defer { rig.layout.remove() }
        let hold = AF.WriteHold()
        let (coordinator, keys) = try await rig.atReview(mode: hold.mode)
        let applying = Task { @MainActor in await coordinator.apply(selectedFieldKeys: keys) }
        await hold.waitUntilHeld()
        hold.release()
        let after = rig.snapshotAfterExit()  // main actor blocked from here on
        #expect(!after.facts.isEmpty, "precondition: the write landed")
        #expect(after.journal.count == 1, "overlay.json was published and its journal entry waits on the main actor")
        _ = await applying.value
        #expect(rig.journal.count == 1, "the journal entry was written twice")
        #expect(rig.outcomes.count == 1, "\(rig.lines.all)")
    }

    /// Undo from the right-click menu goes through the center: quit sees it too.
    @Test func quitSeesAnUndoThatIsWriting() async throws {
        let rig = try QuitRig("undo")
        defer { rig.layout.remove() }
        let (coordinator, keys) = try await rig.atReview(mode: { .full })
        #expect(await coordinator.apply(selectedFieldKeys: keys))
        #expect(!rig.center.hasWriteInFlight)

        let hold = AF.WriteHold()
        let undoing = Task { @MainActor in
            await rig.center.undoLast(familySearchID: "WWWW-111", personName: "Walter James Dunn", writeMode: hold.mode)
        }
        await hold.waitUntilHeld()
        let seen = rig.center.hasWriteInFlight
        #expect(seen, "quit cannot see the Undo that is writing")
        let quit = Task { @MainActor in await AppDelegate.settlePersonRefreshWritesForQuit(rig.center) }
        hold.release()
        await quit.value
        // Process gone: the Undo's overlay pop and its journal entry are both on disk.
        let deadline = Date().addingTimeInterval(5)
        while !rig.overlayFacts.isEmpty, Date() < deadline { usleep(10_000) }   // blocking: the main actor never yields
        #expect(rig.overlayFacts.isEmpty, "the Undo did not land")
        #expect(rig.journal.map(\.action) == [.applied, .undone], "the Undo popped the overlay with no journal entry")
        _ = await undoing.value
        #expect(!rig.center.hasWriteInFlight)
    }

    /// ISOLATION: an Apply that is refused at its write (the tree went
    /// read-only while it was held) is registered while it writes and
    /// unregistered when it fails — quit never waits on a write that is over.
    @Test func aFailedApplyIsRegisteredWhileWritingAndReleasedWhenItFails() async throws {
        let rig = try QuitRig("fail")
        defer { rig.layout.remove() }
        let hold = AF.WriteHold()
        let (coordinator, keys) = try await rig.atReview(mode: hold.mode)
        let applying = Task { @MainActor in await coordinator.apply(selectedFieldKeys: keys) }
        await hold.waitUntilHeld()
        let seen = rig.center.hasWriteInFlight
        #expect(seen)
        let names = rig.center.writesInFlight.names
        #expect(names.first?.contains("Walter James Dunn (WWWW-111)") == true,
                "the quit log line names who is writing: \(names)")
        hold.release(answering: .readOnly(.viewer))
        #expect(await applying.value == false)
        #expect(!rig.center.hasWriteInFlight, "a failed Apply is still registered; quit would wait out its bound")
        #expect(await rig.center.waitForWritesToSettle(deadline: 0.1))
        #expect(rig.overlayFacts.isEmpty)
        #expect(rig.journal.isEmpty, "a refused Apply wrote a journal entry")
        #expect(rig.outcomes.count == 1, "\(rig.lines.all)")
    }

    /// The delegate's routes use the wait: the immediate `.terminateNow`
    /// is not taken while a refresh is writing, and every `.terminateLater`
    /// route's common end (`finishQuit`) settles it before replying.
    @Test func theQuitRoutesWaitForAPersonRefreshWrite() throws {
        let app = try SourceTree.appCode(named: "App/VideoScanApp.swift")
        let shouldTerminate = try #require(app.components(separatedBy: "func applicationShouldTerminate").dropFirst().first?
            .components(separatedBy: "\n    }\n").first)
        let immediate = try #require(shouldTerminate.components(separatedBy: "\n").first { $0.contains("return .terminateNow }") && $0.contains("quitNeedsNoQuestion") })
        #expect(immediate.contains("!refreshWriting"), "the immediate quit ignores a refresh that is writing: \(immediate)")
        #expect(shouldTerminate.contains("personRefreshCenter?.hasWriteInFlight"), "the route asks the center")
        let finish = try #require(app.components(separatedBy: "private func finishQuit()").dropFirst().first?
            .components(separatedBy: "\n    }\n").first)
        #expect(finish.contains("await Self.settlePersonRefreshWritesForQuit(personRefreshCenter)"), "finishQuit settles the write")
        #expect(app.contains("appDelegate.personRefreshCenter = PersonRefreshCenter.shared"), "the app wires the center")
    }
}
