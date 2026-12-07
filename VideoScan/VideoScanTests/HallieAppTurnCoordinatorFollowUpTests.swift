import Foundation
import Testing
@testable import VideoScan

/// The app coordinator honours conversation memory BEFORE translation:
/// follow-ups, refinements, local family-tree shapes, and capability
/// questions never reach the model, and their answers still flow through the
/// same Response the chat window commits.
@MainActor
@Suite("Hallie app coordinator follow-ups", .serialized)
struct HallieAppTurnCoordinatorFollowUpTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ value: String) { lock.withLock { storage.append(value) } }
        var values: [String] { lock.withLock { storage } }
    }

    private func records() -> [VideoRecord] {
        (0..<3).map { index in
            let record = VideoRecord()
            // Index 2 is at the Cape: "play donna at the cape" must find a
            // cape video, now that a place word the translator dropped is put
            // back (HallieDroppedTopicWord, 2026-09-25).
            let name = index == 2 ? "donna_cape_\(index).mov" : "donna_\(index).mov"
            record.fullPath = "/isolated/199\(index)/\(name)"
            record.filename = name
            record.confirmedByUserPeople = [
                ConfirmedTag(name: "Donna", confirmedAt: Date(timeIntervalSince1970: 0)),
            ]
            return record
        }
    }

    private func dependencies(
        calls: Recorder,
        translation: ArchivistQueryAST = .presence(.init(people: ["donna"])),
        graph: GedcomFamilyGraph? = nil
    ) -> HallieAppTurnCoordinator.Dependencies {
        HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in calls.append("start"); return hosts },
            translateAST: { question, _, _ in
                calls.append("translate:\(question)")
                return .init(ast: translation, responderHost: "fixture-host")
            },
            loadProfiles: {
                calls.append("profiles")
                return [.init(stableID: "rick", canonicalName: "Rick")]
            },
            loadGraph: { calls.append("graph"); return graph },
            loadCyberBrain: { calls.append("cyberbrain"); return nil },
            executeRequest: { request, context in
                calls.append("execute:\(HallieTurnExecutor.description(of: request.intent.ast)) offset=\(request.intent.citationOffset)")
                return try await HallieTurnExecutor.execute(request, context: context)
            },
            continueTurn: { pending, id, context in
                try await HallieTurnExecutor.continue(pending: pending, selecting: id, context: context)
            },
            resolveBiographyPhoto: { _ in nil })
    }

    private func execute(
        _ question: String,
        memory: inout HallieTurnExecutor.ConversationMemory,
        calls: Recorder,
        translation: ArchivistQueryAST = .presence(.init(people: ["donna"])),
        graph: GedcomFamilyGraph? = nil
    ) async throws -> HallieAppTurnCoordinator.Response {
        let response = try await HallieAppTurnCoordinator.execute(
            question: question, records: records(),
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            memory: memory,
            dependencies: dependencies(calls: calls, translation: translation, graph: graph))
        memory.record(intent: response.executedIntent, result: response.result)
        return response
    }

    /// "when was this filmed" with a Catalog row selected is answered in
    /// the app's pre-translation lane from the captured referent's resolved
    /// date — no translate call, no identity loading (2026-09-01).
    @Test func selectionDateQuestionAnswersFromTheCapturedReferent() async throws {
        let calls = Recorder()
        let record = records()[0]
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let snapshot = ArchivistTemporalSelectionDateSnapshot.resolved(
            recordID: record.id, fullPath: record.fullPath,
            date: utc.date(from: DateComponents(year: 1994, month: 12, day: 25, hour: 12))!,
            source: .embedded, precision: .day, confidence: 0.95)

        let response = try await HallieAppTurnCoordinator.execute(
            question: "when was this filmed?", records: records(),
            referent: .init(recordID: record.id, temporalDate: snapshot),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            memory: .init(), dependencies: dependencies(calls: calls))

        #expect(response.result.prose == "This was filmed on 25 December 1994.")
        #expect(response.result.route == .temporal)
        #expect(response.capturedReferentID == record.id)
        #expect(!calls.values.contains { $0.hasPrefix("translate:") })

        // "how old was Timmy in this" is still the person-age path.
        let personAge = try await HallieAppTurnCoordinator.execute(
            question: "how old was Timmy in this?", records: records(),
            referent: .init(recordID: record.id, temporalDate: snapshot),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            memory: .init(),
            dependencies: dependencies(
                calls: calls,
                translation: .temporal(.init(subject: "Timmy", operation: .age,
                                             reference: .currentSelection))))
        #expect(calls.values.contains("translate:how old was Timmy in this?"))
        #expect(personAge.result.prose != "This was filmed on 25 December 1994.")

        // Nothing selected: the same words translate, as before.
        let none = try await HallieAppTurnCoordinator.execute(
            question: "when was this filmed?", records: records(),
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            memory: .init(),
            dependencies: dependencies(
                calls: calls,
                translation: .temporal(.init(subject: "this", operation: .age,
                                             reference: .currentSelection))))
        #expect(calls.values.contains("translate:when was this filmed?"))
        #expect(none.result.prose != "This was filmed on 25 December 1994.")
    }

    @Test func followUpsRunWithoutTranslationAndReturnMediaActions() async throws {
        var memory = HallieTurnExecutor.ConversationMemory()
        let calls = Recorder()

        let first = try await execute("how many videos of donna do we have?",
                                      memory: &memory, calls: calls)
        #expect(first.result.matchCount == 3)
        #expect(first.executedIntent != nil)
        // #567 (closed 2026-09-28): a question naming someone is checked
        // against People/CyberBrain before translation ("is donna a
        // person?", since 87a21a4d) — that read is the design. What the
        // known issue caught was the SECOND read by context capture; one
        // read now serves the whole turn.
        #expect(calls.values.filter { $0 == "profiles" }.count == 1, "\(calls.values)")
        #expect(calls.values.filter { $0 == "cyberbrain" }.count == 1, "\(calls.values)")
        #expect(calls.values.filter { !["graph", "profiles", "cyberbrain"].contains($0) }
                == ["start", "translate:how many videos of donna do we have?",
                    "execute:shape=presence offset=0"])
        let callsAfterFirstTurn = calls.values.count

        let play = try await execute("play one of them, say the first one",
                                     memory: &memory, calls: calls)
        #expect(play.result.route == .followUp)
        #expect(play.result.outcome == .answered)
        #expect(play.result.mediaAction?.kind == .play)
        #expect(play.result.mediaAction?.citations.map(\.filename) == ["donna_0.mov"])
        #expect(play.responderHost == HallieAppTurnCoordinator.localResponder)
        #expect(play.executedIntent == nil)
        #expect(play.playAfterAnswer == false)
        #expect(calls.values.count == callsAfterFirstTurn,
                "no start/translate/execute for a follow-up: \(calls.values)")

        let refined = try await execute("and in the 90s?", memory: &memory, calls: calls)
        #expect(refined.result.route == .presence)
        #expect(refined.result.matchCount == 3)
        #expect(refined.result.basisLine.contains("refining: donna · 1990–1999"))
        #expect(refined.responderHost == HallieAppTurnCoordinator.localResponder)
        #expect(calls.values.last == "execute:shape=presence offset=0")
        #expect(!calls.values.contains { $0.hasPrefix("translate:and") })
    }

    @Test func searchThenPlayTranslatesTheRemainderWithPlayIntent() async throws {
        var memory = HallieTurnExecutor.ConversationMemory()
        let calls = Recorder()
        let response = try await execute("play donna at the cape", memory: &memory, calls: calls)
        #expect(calls.values.contains("translate:donna at the cape"))
        #expect(response.playAfterAnswer == true)
        #expect(response.executedIntent?.playAfterAnswer == true)
        #expect(response.executedIntent?.originalQuestion == "play donna at the cape")
        // The fixture translator drops "cape"; the executor puts it back.
        #expect(response.result.citations.map(\.filename) == ["donna_cape_2.mov"])
    }

    @Test func capabilityAndFamilyTreeShapesNeverReachTheModel() async throws {
        var memory = HallieTurnExecutor.ConversationMemory()
        let calls = Recorder()
        let capability = try await execute("can we change donna's biography?",
                                           memory: &memory, calls: calls)
        #expect(capability.result.route == .capability)
        #expect(capability.result.offeredActions == [
            .ask(question: "who is Donna?", label: "Show what I have for Donna"),
        ])
        #expect(calls.values.isEmpty, "capability answers touch nothing: \(calls.values)")

        let graph = GedcomFamilyGraph(gedcomText: """
        0 HEAD
        0 @I1@ INDI
        1 NAME Donna /Breen/
        1 SEX F
        1 FAMS @F1@
        0 @I2@ INDI
        1 NAME Timothy /Breen/
        1 SEX M
        1 FAMC @F1@
        0 @F1@ FAM
        1 WIFE @I1@
        1 CHIL @I2@
        0 TRLR
        """)
        let tree = try await execute("show donna's family tree", memory: &memory,
                                     calls: calls, graph: graph)
        #expect(tree.result.route == .graph)
        #expect(tree.result.outcome == .answered)
        #expect(tree.result.prose.hasPrefix("The family tree records one child for Donna Breen, Timothy Breen."))
        #expect(tree.result.offeredActions == [.openFamilyTree(personName: "Donna Breen")])
        #expect(!calls.values.contains { $0.hasPrefix("translate:") })
        #expect(calls.values.contains("execute:shape=graph offset=0"))
    }
}
