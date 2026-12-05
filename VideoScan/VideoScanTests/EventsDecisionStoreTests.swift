// EventsDecisionStoreTests.swift
// Events v1 — LOGIC for Rick's decisions (plan §3, §7): keyed by content,
// they survive a regrouped suggestion, a rerun and a rescan that moved a
// drive; rejecting a category is not rejecting a membership; a dismissed
// suggestion returns only when its facts move; a NEWER store version is
// read-only and never empty; a decision kind this build cannot read is
// written back unchanged. Every store here lives in a per-test temp
// folder. Media matrix: not applicable.

import Foundation
import Testing
@testable import VideoScan
import VideoScanCore

@Suite("Events — decisions", .serialized)
@MainActor
struct EventsDecisionStoreTests {

    private typealias F = EventsFixture

    /// A store in a fresh temp folder, LOADED (missing file → empty,
    /// writable): a write before load() is refused (QA P1-b).
    private func store(_ tag: String, publisher: EventsDecisionPublisher = .atomic) async throws -> EventsDecisionStore {
        let s = EventsDecisionStore(directory: try F.scratchDirectory(tag), publisher: publisher)
        #expect(await s.load() == .missing)
        return s
    }

    /// Counts publishes; the bytes go to the real file so a reload works.
    private final class PublishCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func publisher() -> EventsDecisionPublisher {
            EventsDecisionPublisher { [self] data, url, previous in
                lock.withLock { n += 1 }
                try EventsDecisionPublisher.atomic.publish(data, url, previous)
            }
        }
    }

    @Test("many changes before the save runs are ONE publish; a batch is one change; a change after it lands is the next publish")
    func savesAreCoalesced() async throws {
        let counter = PublishCounter()
        let store = try await store("coalesce", publisher: counter.publisher())
        // Twenty single decisions and one 45-pair batch, no await between them.
        for i in 0..<20 { store.record(.categoryRejected(range: ContentRange(contentKey: "sha-\(i)"), category: "Birthday")) }
        var pairs: [EventDecision] = []
        for i in 0..<10 { for j in (i + 1)..<10 { pairs.append(.differentOccasions(a: ContentRange(contentKey: "p\(i)"), b: ContentRange(contentKey: "p\(j)"))) } }
        #expect(store.record(pairs))
        #expect(store.decisionCount == 65)
        #expect(await store.save())
        #expect(counter.count == 1, "one publish for the whole burst, got \(counter.count)")
        // The file holds everything, in order.
        let again = EventsDecisionStore(directory: store.directory)
        #expect(await again.load() == .loaded && again.decisionCount == 65)
        #expect(again.decisions == store.decisions)
        // A change after the publish is the next one — exactly one more.
        store.record(.categoryRejected(range: ContentRange(contentKey: "sha-late"), category: "Christmas"))
        #expect(await store.save())
        #expect(counter.count == 2)
        #expect(store.record([]) == false, "an empty batch is not a change")
        #expect(await store.save() && counter.count == 2, "nothing changed: nothing published")
    }

    @Test("a write before load() is refused with a reason, and the file is untouched")
    func writeBeforeLoadIsRefused() async throws {
        let store = EventsDecisionStore(directory: try F.scratchDirectory("preload-refuse"))
        #expect(store.isReadOnly && store.writeRefusal == "decisions not loaded yet" && store.problem == "decisions not loaded yet")
        #expect(!store.record(.categoryRejected(range: ContentRange(contentKey: "x"), category: "Birthday")))
        #expect(store.confirm(name: "x", categories: [], members: []) == nil)
        #expect(await store.save() == false)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(await store.load() == .missing)
        #expect(store.isWritable && store.problem == nil)
    }

    /// Two captioned birthday clips, one folder, one day: one suggestion.
    private var party: [EventsRow] {
        [F.row("/Volumes/Tapes/June98/cake.mov", key: "sha-cake", caption: "A cake with lit candles.", userDate: F.iso(1998, 6, 5)),
         F.row("/Volumes/Tapes/June98/song.mov", key: "sha-song", transcript: "happy birthday dear Matt", userDate: F.iso(1998, 6, 5))]
    }

    @Test("a confirmed event survives the suggestion being regrouped under another key")
    func confirmSurvivesRegroupedSuggestionIDs() async throws {
        let store = try await store("regroup")
        let first = F.plan(party)
        let s = try #require(first.suggestions.first)
        #expect(s.key == "Birthday|sha-cake")
        let event = try #require(store.confirm(name: "Matt's 8th", categories: s.categories, members: s.members.map(\.range)))
        // A new clip with a smaller content key joins the run: the key moves.
        let rows = party + [F.row("/Volumes/Tapes/June98/arrive.mov", key: "sha-arrive", caption: "Party hats on the table.",
                                  userDate: F.iso(1998, 6, 5))]
        let second = F.plan(rows, decisions: store.snapshot())
        #expect(second.confirmed.map(\.id) == [event.id])
        #expect(second.confirmed[0].name == "Matt's 8th")
        #expect(Set(second.confirmed[0].members.map(\.filename)) == ["cake.mov", "song.mov"])
        #expect(second.confirmed[0].members.allSatisfy { $0.state == .accepted })
        // The settled members leave the queue; the newcomer is what is left to review.
        #expect(second.suggestions.flatMap(\.members).map(\.filename) == ["arrive.mov"])
        #expect(second.suggestions[0].key == "Birthday|sha-arrive")
        #expect(second.leftOut[.settled] == 2)
    }

    @Test("'different occasions' survives a rerun that would otherwise merge the two")
    func differentOccasionsSurvivesRerun() async throws {
        let store = try await store("different")
        #expect(F.plan(party).suggestions.count == 1, "they merge on their own")
        store.record(.differentOccasions(a: ContentRange(contentKey: "sha-cake"), b: ContentRange(contentKey: "sha-song")))
        let plan = F.plan(party, decisions: store.snapshot())
        #expect(plan.suggestions.count == 2, "\(plan.suggestions.map(\.name))")
        #expect(plan.questions.isEmpty, "the question is answered")
    }

    @Test("rejecting a category for a recording is not rejecting its membership of a confirmed event")
    func rejectCategoryIsNotRejectMembership() async throws {
        let store = try await store("category")
        let s = try #require(F.plan(party).suggestions.first)
        let event = try #require(store.confirm(name: s.name, categories: s.categories, members: s.members.map(\.range)))
        store.record(.categoryRejected(range: ContentRange(contentKey: "sha-song"), category: "Birthday"))
        let d = store.snapshot()
        #expect(d.members(of: event.id).map(\.contentKey).sorted() == ["sha-cake", "sha-song"], "still a member")
        #expect(d.categoryRejected.contains(EventsCategoryKey("sha-song", "Birthday")))
        // The other way round: a rejected membership says nothing about the category.
        store.setMember(event: event.id, range: ContentRange(contentKey: "sha-cake"), verdict: .rejected)
        let d2 = store.snapshot()
        #expect(d2.members(of: event.id).map(\.contentKey) == ["sha-song"])
        #expect(!d2.categoryRejected.contains(EventsCategoryKey("sha-cake", "Birthday")))
        #expect(F.plan(party, decisions: d2).confirmed[0].members.map(\.filename) == ["song.mov"])
    }

    @Test("a dismissed suggestion stays away on the same facts and returns when a member or evidence line changes")
    func dismissedComesBackOnlyWhenFactsChange() async throws {
        let store = try await store("dismiss")
        let s = try #require(F.plan(party).suggestions.first)
        store.record(.suggestionDismissed(key: s.key, facts: s.facts))
        let same = F.plan(party, decisions: store.snapshot())
        #expect(same.suggestions.isEmpty && same.leftOut[.dismissed] == 2)
        // A third recording joins: the facts moved, the suggestion is back.
        let more = party + [F.row("/Volumes/Tapes/June98/gifts.mov", key: "sha-z", caption: "Wrapping paper and party hats.",
                                  userDate: F.iso(1998, 6, 5))]
        let changed = F.plan(more, decisions: store.snapshot())
        #expect(changed.suggestions.count == 1 && changed.suggestions[0].members.count == 3)
        #expect(changed.suggestions[0].key == s.key, "same key, new facts")
    }

    @Test("decisions keyed by content survive a rescan that moved the drive")
    func decisionsKeyedByContentSurviveRescanPathChange() async throws {
        let store = try await store("rescan")
        let s = try #require(F.plan(party).suggestions.first)
        let event = try #require(store.confirm(name: "Matt's 8th", categories: s.categories, members: s.members.map(\.range)))
        let moved = [F.row("/Volumes/NewDrive/1998/June/cake.mov", key: "sha-cake", caption: "A cake with lit candles.", userDate: F.iso(1998, 6, 5)),
                     F.row("/Volumes/NewDrive/1998/June/song.mov", key: "sha-song", transcript: "happy birthday dear Matt", userDate: F.iso(1998, 6, 5))]
        let plan = F.plan(moved, decisions: store.snapshot())
        #expect(plan.confirmed.map(\.id) == [event.id])
        #expect(Set(plan.confirmed[0].members.map(\.path)) == ["/Volumes/NewDrive/1998/June/cake.mov", "/Volumes/NewDrive/1998/June/song.mov"])
        #expect(plan.suggestions.isEmpty)
        // A member whose content is not in the catalog now keeps its place, as a placeholder.
        let gone = F.plan([moved[0]], decisions: store.snapshot())
        #expect(gone.confirmed[0].members.map(\.filename).sorted() == ["(not in the catalog now)", "cake.mov"])
    }

    // MARK: - GH #329: a membership recorded before its event was merged

    private func keys(_ s: EventsDecisionSnapshot, _ id: UUID) -> [String] { s.members(of: id).map(\.contentKey).sorted() }

    /// THE regression (red before the fix): members(of: survivor) missed the
    /// merged-away folder's members. Through the store's own writers, then
    /// saved and read back by a fresh store (the relaunch).
    @Test("GH #329: a membership recorded BEFORE its event was merged belongs to the survivor — and still does after a save and a reload")
    func membershipRecordedBeforeTheMergeBelongsToTheSurvivor() async throws {
        let store = try await store("merge-before")
        let gone = try #require(store.confirm(name: "Synthetic Dup", categories: [], members: [ContentRange(contentKey: "sha-x")]))
        let live = try #require(store.confirm(name: "Synthetic Christmas", categories: [], members: [ContentRange(contentKey: "sha-y")]))
        #expect(store.merge(gone.id, into: live.id))

        func check(_ s: EventsDecisionStore, _ when: String) {
            let snap = s.snapshot()
            #expect(keys(snap, live.id) == ["sha-x", "sha-y"], "\(when): the survivor holds both")
            #expect(keys(snap, gone.id) == ["sha-x", "sha-y"], "\(when): the merged-away id answers for the survivor")
            #expect(snap.folders(containing: "sha-x") == [live.id], "\(when): 'In folders:' names the survivor")
            #expect(snap.isSettled("sha-x"), "\(when): settled, out of the suggestion queue")
            #expect(snap.liveEvents.map(\.id) == [live.id], "\(when)")
            #expect(Set(snap.accepted.keys) == [live.id], "\(when): nothing is left keyed under the merged-away event")
        }
        check(store, "in memory")
        // Nothing is rewritten or dropped: the folder row is kept (dismissed,
        // with its note) and the stream still holds the original decision.
        #expect(store.event(id: gone.id)?.state == .dismissed)
        #expect(store.decisions.contains(.member(eventID: gone.id, range: ContentRange(contentKey: "sha-x"), verdict: .accepted)))
        #expect(await store.save())
        let relaunched = EventsDecisionStore(directory: store.directory)
        #expect(await relaunched.load() == .loaded)
        #expect(relaunched.decisions == store.decisions, "the stream is read back whole, in order")
        check(relaunched, "after the reload")
    }

    /// TRUTH: the app's fold and Core's (the catalog import and its
    /// verification) read ONE saved stream to the same members.
    @Test("GH #329 TRUTH: the app's fold of the saved file equals Core's foldedMembers of the same bytes")
    func theAppFoldEqualsCoresFoldOfTheSameFile() async throws {
        let store = try await store("merge-truth")
        let a = try #require(store.confirm(name: "Synthetic A", categories: [], members: [ContentRange(contentKey: "sha-1"), ContentRange(contentKey: "sha-2")]))
        let b = try #require(store.confirm(name: "Synthetic B", categories: [], members: [ContentRange(contentKey: "sha-3")]))
        let c = try #require(store.confirm(name: "Synthetic C", categories: [], members: [ContentRange(contentKey: "sha-4")]))
        #expect(store.removeMembers([ContentRange(contentKey: "sha-2")], from: a.id))
        #expect(store.merge(a.id, into: b.id))
        #expect(store.merge(b.id, into: c.id))
        #expect(store.addMembers([ContentRange(contentKey: "sha-5")], to: a.id), "a late add under the merged-away id")
        #expect(await store.save())

        let core = try JSONDecoder().decode(EventsDecisionsJSON.self, from: Data(contentsOf: store.fileURL))
        let coreFold = Set(core.foldedMembers().map { "\($0.eventID.lowercased())|\($0.contentKey)" })
        let snap = store.snapshot()
        var appFold = Set<String>()
        for id in [a.id, b.id, c.id] where snap.effectiveEvent(id) == id {
            for r in snap.members(of: id) { appFold.insert("\(id.uuidString.lowercased())|\(r.contentKey)") }
        }
        #expect(appFold == coreFold)
        #expect(keys(snap, c.id) == ["sha-1", "sha-3", "sha-4", "sha-5"], "the chain A → B → C lands in C, without the removed sha-2")
    }

    @Test("GH #329 LOGIC: the last verdict on a range in the surviving event stands, whichever folder it was said in, before or after the merge")
    func verdictOrderAcrossAMerge() {
        let from = EventRecord(name: "Synthetic From", categories: []), into = EventRecord(name: "Synthetic Into", categories: [])
        let other = EventRecord(name: "Synthetic Other", categories: [])
        let x = ContentRange(contentKey: "sha-x"), y = ContentRange(contentKey: "sha-y"), z = ContentRange(contentKey: "sha-z")
        func fold(_ d: [EventDecision]) -> EventsDecisionSnapshot { EventsDecisionSnapshot(events: [from, into, other], decisions: d) }
        let merge = EventDecision.merged(from: from.id, into: into.id)

        // Rejected from the survivor AFTER it was accepted in the other: out.
        var s = fold([.member(eventID: from.id, range: x, verdict: .accepted), .member(eventID: into.id, range: x, verdict: .rejected), merge])
        #expect(keys(s, into.id).isEmpty)
        // Accepted in the other AFTER the survivor's rejection: in.
        s = fold([.member(eventID: into.id, range: x, verdict: .rejected), .member(eventID: from.id, range: x, verdict: .accepted), merge])
        #expect(keys(s, into.id) == ["sha-x"])
        // A removal said before the merge still removes; one said after it, under either id, does too.
        s = fold([.member(eventID: from.id, range: x, verdict: .accepted), .member(eventID: from.id, range: y, verdict: .accepted),
                  .member(eventID: from.id, range: y, verdict: .rejected), merge,
                  .member(eventID: into.id, range: z, verdict: .accepted), .member(eventID: from.id, range: z, verdict: .rejected)])
        #expect(keys(s, into.id) == ["sha-x"])
        #expect(s.rejected[into.id]?.contains(y) == true, "the rejection is carried too: the planner does not suggest it again")
        // ISOLATION: a folder that is no part of the merge is untouched, and a merge into itself is nothing.
        s = fold([.member(eventID: other.id, range: x, verdict: .accepted), .member(eventID: from.id, range: y, verdict: .accepted),
                  merge, .merged(from: other.id, into: other.id)])
        #expect(keys(s, other.id) == ["sha-x"] && keys(s, into.id) == ["sha-y"])
        #expect(Set(s.folders(containing: "sha-x")) == [other.id])
        // A merge whose survivor was itself merged away earlier or later lands at the end of the chain.
        s = fold([.member(eventID: from.id, range: x, verdict: .accepted), .merged(from: into.id, into: other.id), merge])
        #expect(keys(s, other.id) == ["sha-x"] && s.liveEvents.map(\.id) == [other.id])
        // A merge cycle (never written by the store) ends, and loses no accepted range.
        s = fold([.member(eventID: from.id, range: x, verdict: .accepted), merge, .merged(from: into.id, into: from.id)])
        #expect(Set([from.id, into.id].flatMap { keys(s, $0) }) == ["sha-x"])
    }

    @Test("GH #329 SCALE: 100k membership decisions over 1,000 folders, half of them merged afterwards, fold in budget")
    func mergeFoldAtScale() {
        let events = (0..<1_000).map { EventRecord(name: "Synthetic \($0)", categories: []) }
        var decisions: [EventDecision] = []
        decisions.reserveCapacity(100_500)
        for i in 0..<100_000 {
            decisions.append(.member(eventID: events[i % 1_000].id, range: ContentRange(contentKey: "sha-\(i)"), verdict: .accepted))
        }
        for i in 0..<500 { decisions.append(.merged(from: events[i].id, into: events[i + 500].id)) }
        var snap = EventsDecisionSnapshot.empty
        let took = ContinuousClock().measure { snap = EventsDecisionSnapshot(events: events, decisions: decisions) }
        #expect(snap.liveEvents.count == 500)
        #expect(snap.members(of: events[500].id).count == 200, "each survivor holds its own 100 and the merged-away folder's 100")
        #expect(snap.liveEvents.reduce(0) { $0 + snap.members(of: $1.id).count } == 100_000, "no membership is invisible")
        #expect(took < .seconds(4), "100k decisions folded in \(took) (Debug budget 4 s)")
    }

    // MARK: - GH #329 review (2026-12-04): the open policy question, and the app-vs-Core evidence

    /// Reviewer's finding, through the store's own verbs: a file is in two
    /// folders; it is removed from one; that folder is merged into the
    /// other. With the two-pass fold the survivor LOSES its own member (the
    /// removal said in Dup lands on Keep) — the mirror of the case
    /// `verdictOrderAcrossAMerge` pins. Which of the two is right is Rick's
    /// to rule (awaits Rick's ruling, #329); until then this is recorded as
    /// a KNOWN ISSUE, so the suite stays green and the day it stops failing
    /// is reported. Do not merge this branch before the ruling.
    @Test("GH #329 OPEN: merging a folder in never removes the survivor's own member — KNOWN ISSUE, awaits Rick's ruling")
    func r329_mergingAFolderInNeverRemovesTheSurvivorsOwnMember() async throws {
        let store = try await store("rv329")
        let x = ContentRange(contentKey: "sha-x"), y = ContentRange(contentKey: "sha-y")
        let keep = try #require(store.confirm(name: "Synthetic Keep", categories: [], members: [x]))
        let dup = try #require(store.confirm(name: "Synthetic Dup", categories: [], members: [x, y]))
        #expect(store.removeMembers([x], from: dup.id), "x leaves Dup only; a file may be in several folders")
        #expect(store.snapshot().members(of: keep.id) == [x], "precondition: Keep still holds x")
        #expect(store.merge(dup.id, into: keep.id))
        withKnownIssue("awaits Rick's ruling, #329") {
            #expect(store.snapshot().members(of: keep.id) == [x, y], "Keep holds its own x and Dup's y")
            #expect(store.snapshot().isSettled("sha-x"), "x does not go back to the suggestion queue")
        }
    }

    /// Differential (reviewer's, green): the app's fold and Core's over
    /// random streams — chains, cycles, self-merges, merges of unknown
    /// events, verdict flips on both sides of a merge, ranges.
    @Test("GH #329 TRUTH (fuzz): the app's fold equals Core's foldedMembers over 2,000 random streams")
    func r329_appFoldEqualsCoreFoldOverRandomStreams() throws {
        var rng = SystemRandomNumberGenerator()
        let ids = (0..<5).map { _ in UUID() }
        let ranges = [ContentRange(contentKey: "sha-1"), ContentRange(contentKey: "sha-2"), ContentRange(contentKey: "sha-3"),
                      ContentRange(contentKey: "sha-1", start: 1.5, end: 9), ContentRange(contentKey: "sha-2", start: 0, end: 2)]
        for round in 0..<2_000 {
            var stream: [EventDecision] = []
            for _ in 0..<Int.random(in: 1...14, using: &rng) {
                if Int.random(in: 0..<4, using: &rng) == 0 {
                    stream.append(.merged(from: ids[Int.random(in: 0..<5, using: &rng)], into: ids[Int.random(in: 0..<5, using: &rng)]))
                } else {
                    stream.append(.member(eventID: ids[Int.random(in: 0..<5, using: &rng)], range: ranges[Int.random(in: 0..<5, using: &rng)],
                                          verdict: Bool.random(using: &rng) ? .accepted : .rejected))
                }
            }
            let snap = EventsDecisionSnapshot(events: [], decisions: stream)
            var app = Set<String>()
            for (e, set) in snap.accepted {
                for r in set.subtracting(snap.rejected[e] ?? []) {
                    app.insert("\(e.uuidString.lowercased())|\(r.contentKey)|\(r.start.map { "\($0)" } ?? "-")|\(r.end.map { "\($0)" } ?? "-")")
                }
            }
            let data = try JSONEncoder().encode(EventsDecisionFile(decisions: stream))
            let core = Set(try EventsDecisionsJSON.decode(data).foldedMembers().map {
                "\($0.eventID.lowercased())|\($0.contentKey)|\($0.start.map { "\($0)" } ?? "-")|\($0.end.map { "\($0)" } ?? "-")"
            })
            if app != core {
                Issue.record("round \(round): app \(app.sorted()) != core \(core.sorted()) for \(stream)")
                return
            }
        }
    }

    @Test("a file from a newer VideoScan loads what it holds and refuses every write — never treated as empty")
    func newerStoreVersionIsReadOnlyNotEmpty() async throws {
        let store = try await store("newer")
        let eventID = UUID()
        let json = """
        {"storeVersion": 2, "savedAt": "2026-10-14T12:00:00Z",
         "events": [{"id": "\(eventID.uuidString)", "name": "Ma's 60th", "categories": ["Birthday"], "state": "confirmed",
                     "createdAt": "2026-10-14T12:00:00Z", "updatedAt": "2026-10-14T12:00:00Z", "range": {"start": 1, "end": 2}}],
         "decisions": [{"kind": "member", "eventID": "\(eventID.uuidString)", "range": {"contentKey": "sha-1"}, "verdict": "accepted"},
                       {"kind": "rangeAdjusted", "range": {"contentKey": "sha-1", "start": 10, "end": 20}}]}
        """
        try json.write(to: store.fileURL, atomically: true, encoding: .utf8)
        let before = try Data(contentsOf: store.fileURL)
        let outcome = await store.load()
        guard case .readOnly(let why) = outcome else { Issue.record("expected read-only, got \(outcome)"); return }
        #expect(why.contains("newer VideoScan") && why.contains("store version 2"))
        #expect(store.isReadOnly && store.eventCount == 1 && store.decisionCount == 2, "what it holds is read")
        #expect(store.snapshot().members(of: eventID).map(\.contentKey) == ["sha-1"])
        #expect(store.confirm(name: "x", categories: ["Birthday"], members: []) == nil)
        #expect(!store.record(.differentOccasions(a: ContentRange(contentKey: "a"), b: ContentRange(contentKey: "b"))))
        #expect(!store.renameEvent(eventID, to: "y") && !store.setState(eventID, .dismissed))
        #expect(await store.save() == false)
        #expect(try Data(contentsOf: store.fileURL) == before, "the bytes are untouched")
        #expect(!FileManager.default.fileExists(atPath: store.previousURL.path), "no .prev either — nothing was written")
    }

    @Test("a decision kind this build cannot read is kept verbatim across a save; the previous file is kept as .prev")
    func unknownDecisionKindIsPreservedOnSave() async throws {
        let store = try await store("unknown")
        let json = """
        {"storeVersion": 1, "savedAt": "2026-10-14T12:00:00Z", "events": [],
         "decisions": [{"kind": "rangeAdjusted", "range": {"contentKey": "sha-1", "start": 10.5, "end": 20}, "by": "rick"}]}
        """
        try json.write(to: store.fileURL, atomically: true, encoding: .utf8)
        let original = try Data(contentsOf: store.fileURL)
        #expect(await store.load() == .loaded)
        #expect(!store.isReadOnly && store.decisionCount == 1)
        guard case .unknown(let kind, let payload) = store.decisions[0] else { Issue.record("not preserved"); return }
        #expect(kind == "rangeAdjusted" && payload["by"] == .string("rick"))
        store.record(.differentOccasions(a: ContentRange(contentKey: "a"), b: ContentRange(contentKey: "b")))
        #expect(await store.save())
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any]
        let decisions = try #require(saved?["decisions"] as? [[String: Any]])
        #expect(decisions.count == 2)
        #expect(decisions[0]["kind"] as? String == "rangeAdjusted" && decisions[0]["by"] as? String == "rick")
        #expect((decisions[0]["range"] as? [String: Any])?["start"] as? Double == 10.5)
        #expect(decisions[1]["kind"] as? String == "differentOccasions")
        #expect(saved?["storeVersion"] as? Int == 1)
        #expect(try Data(contentsOf: store.previousURL) == original, ".prev holds the file as it was")
        // Reload round-trips both.
        let again = EventsDecisionStore(directory: store.directory)
        #expect(await again.load() == .loaded && again.decisionCount == 2)
        #expect(again.decisions[0] == store.decisions[0])
    }
}
