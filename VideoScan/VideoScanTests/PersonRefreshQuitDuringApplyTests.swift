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

import AppKit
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
            makeCoordinator: { target, facts, _, writes in
                PersonRefreshCoordinator(
                    target: target, root: layout.refreshRoot, overlayStore: layout.overlayStore, installedFacts: facts,
                    locator: FamilySearchToolLocator(overridePath: layout.tool.path, candidatePaths: []),
                    launcher: AF.SilentLauncher(), pollInterval: .milliseconds(20), sink: sink,
                    writesInFlight: writes)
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

        let quit = Task { @MainActor in
            await AppDelegate.personRefreshQuitReply(rig.center, tell: { _, _ in Issue.record("quit was cancelled") })
        }
        hold.release()
        #expect(await quit.value == .terminateNow)  // the delegate replies here; then the process is gone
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
        let quit = Task { @MainActor in
            await AppDelegate.personRefreshQuitReply(rig.center, tell: { _, _ in Issue.record("quit was cancelled") })
        }
        hold.release()
        #expect(await quit.value == .terminateNow)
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

    /// The immediate `.terminateNow` route is not taken while a refresh is
    /// writing (behavioural, through the delegate's own decision).
    @Test func theImmediateQuitWaitsForAPersonRefreshWrite() async throws {
        let rig = try QuitRig("routes")
        defer { rig.layout.remove() }
        #expect(AppDelegate.quitMayTerminateImmediately(vlmActive: false, personRefresh: rig.center, catalogNeedsNoQuestion: { true }))
        let hold = AF.WriteHold()
        let (coordinator, keys) = try await rig.atReview(mode: hold.mode)
        let applying = Task { @MainActor in await coordinator.apply(selectedFieldKeys: keys) }
        await hold.waitUntilHeld()
        let immediate = AppDelegate.quitMayTerminateImmediately(vlmActive: false, personRefresh: rig.center,
                                                                catalogNeedsNoQuestion: { true })
        #expect(!immediate, "the immediate quit ignores a refresh that is writing")
        hold.release()
        _ = await applying.value
        #expect(AppDelegate.quitMayTerminateImmediately(vlmActive: false, personRefresh: rig.center, catalogNeedsNoQuestion: { true }))
        #expect(!AppDelegate.quitMayTerminateImmediately(vlmActive: true, personRefresh: rig.center, catalogNeedsNoQuestion: { true }))
        #expect(!AppDelegate.quitMayTerminateImmediately(vlmActive: false, personRefresh: rig.center, catalogNeedsNoQuestion: { false }))
    }

    /// Source pin (sensor lane): finishQuit's use of `personRefreshQuitReply`
    /// and the launch wiring — a private method of a live NSApplication
    /// delegate has no seam a test can drive.
    @Test func finishQuitAndLaunchUseTheRefreshQuitReply() throws {
        let app = try SourceTree.appCode(named: "App/VideoScanApp.swift")
        let finish = try #require(app.components(separatedBy: "private func finishQuit()").dropFirst().first?
            .components(separatedBy: "\n    }\n").first)
        #expect(finish.contains("await Self.personRefreshQuitReply(personRefreshCenter) == .terminateNow"), "finishQuit settles the write")
        #expect(app.contains("appDelegate.personRefreshCenter = PersonRefreshCenter.shared"), "the app wires the center")
    }
}

// MARK: - Codex cycle #438 on the #560 branch

/// One barrier a worker thread enters and waits at (C++: a pair of
/// semaphores). `waitEntered` returns once the worker is parked inside it.
private final class Barrier: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
    func park() { entered.signal(); released.wait() }
    func waitEntered() async {
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { self.entered.wait(); k.resume() }
        }
    }
    func release() { released.signal() }
}

private func orderChange(_ value: String) -> PersonRefreshChange {
    PersonRefreshChange(field: .birthDate, label: "Birth date", old: "1928", new: value)
}

private func orderEntry(_ value: String, at: Date) -> PersonRefreshAudit.Entry {
    PersonRefreshAudit.Entry(at: at, action: .applied, familySearchID: "WWWW-111", person: "Walter",
                             changes: PersonRefreshAudit.applyChanges([orderChange(value)]), source: nil)
}

@Suite("Refresh from FamilySearch — Codex #438 on #560: quit timeout, journal order", .serialized)
@MainActor
struct PersonRefreshCodex438Tests {

    /// #438-2: the worker is held AFTER overlay.json is published (at its
    /// journal step) past the quit's bound. Quit is cancelled — never a
    /// terminate with a write registered — and the person is told why.
    @Test func aWriteStillRegisteredAtTheDeadlineCancelsTheQuit() async throws {
        let rig = try QuitRig("timeout")
        defer { rig.layout.remove() }
        let store = rig.layout.overlayStore
        let hold = AF.WriteHold(holdWhen: { store.load().entries["WWWW-111"] != nil })
        let (coordinator, keys) = try await rig.atReview(mode: hold.mode)
        let applying = Task { @MainActor in await coordinator.apply(selectedFieldKeys: keys) }
        await hold.waitUntilHeld()             // published; the journal step is held
        var told: [String] = []
        let reply = await AppDelegate.personRefreshQuitReply(rig.center, deadline: 0.3, tell: { told.append($0 + " | " + $1) })
        #expect(reply == .terminateCancel, "quit terminated with a family-tree write still registered")
        #expect(told.count == 1, "the person was not told why the quit did not happen")
        #expect(told.first?.contains("still finishing") == true, "\(told)")
        hold.release()
        #expect(await applying.value)
        #expect(rig.journal.count == 1)
        // Quit again once it is done: nothing to wait for, nothing to say.
        let again = await AppDelegate.personRefreshQuitReply(rig.center, deadline: 0.3, tell: { told.append($0 + " | " + $1) })
        #expect(again == .terminateNow)
        #expect(told.count == 1)
    }

    /// #438-3: Apply A publishes and is parked in its journal step (the
    /// callback is the barrier); an Undo runs meanwhile. The journal must
    /// list the writes in the order the overlay took them, so its replay
    /// names what overlay.json actually holds — now and after relaunch.
    @Test func theJournalListsTheWritesInTheOrderTheOverlayTookThem() async throws {
        let layout = try AF.layout(tag: "quit560-order438")
        defer { layout.remove() }
        let store = layout.overlayStore, dir = layout.refreshRoot, fsid = "WWWW-111"
        let t0 = Date(), t1 = t0.addingTimeInterval(1), t2 = t0.addingTimeInterval(2)
        let seedR = orderEntry("R", at: t0), entryA = orderEntry("A", at: t1)
        let seeded = await PersonRefreshCoordinator.writeOverlayThenJournal(
            store, now: t0, journalDirectory: dir, mode: { .full },
            { overlay -> Bool? in overlay.record([orderChange("R")], familySearchID: fsid, displayName: "Walter", at: t0); return true },
            journal: { _ in seedR })
        #expect(seeded.journal == .written)

        let barrier = Barrier()
        let applyA = Task.detached {
            await PersonRefreshCoordinator.writeOverlayThenJournal(
                store, now: t1, journalDirectory: dir, mode: { .full },
                { overlay -> Bool? in overlay.record([orderChange("A")], familySearchID: fsid, displayName: "Walter", at: t1); return true },
                journal: { _ in barrier.park(); return entryA })
        }
        await barrier.waitEntered()            // A is published and parked before its journal line
        let undo = Task { @MainActor in
            await PersonRefreshCoordinator.undoLast(familySearchID: fsid, personName: "Walter", overlayStore: store,
                                                    journalDirectory: dir, sink: PersonRefreshNoteSink(videoscanLog: { _ in }),
                                                    now: t2, mode: { .full })
        }
        // The Undo's chance to run while A is parked (it finishes at once if nothing orders it after A).
        _ = await AF.waitUntil(1) { PersonRefreshAudit.entries(directory: dir, log: { _ in }).count >= 3 }
        barrier.release()
        _ = await applyA.value
        _ = await undo.value

        let journal = PersonRefreshAudit.entries(directory: dir, log: { _ in })
        let onDisk = store.load().entries[fsid]?.facts["birthDate"]?.value
        let replayed = PersonRefreshHistory.current(journal)[fsid]?.changes.first?.after
        #expect(journal.map(\.action) == [.applied, .applied, .undone], "journal order: \(journal.map(\.action))")
        #expect(onDisk == "R")
        #expect(replayed == onDisk, "the journal's replay says \(replayed ?? "nil"), overlay.json holds \(onDisk ?? "nil")")
        // TRUTH (from the reviewer's red test): what the card states after a
        // relaunch is what the overlay applies.
        let card = PersonRefreshCenter(root: dir, overlayStore: store).summary(for: fsid)
        #expect(card?.changes.first?.after == onDisk,
                "the card states \(card?.changes.first?.after ?? "nil") while the tree shows \(onDisk ?? "nil")")
    }
}
