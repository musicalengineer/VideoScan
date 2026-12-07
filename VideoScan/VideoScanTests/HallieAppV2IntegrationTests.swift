import Foundation
import Testing
@testable import VideoScan

@MainActor
// serialized: one test poisons the Ollama hosts key (in memory, TestPreferences); one asserts a 100k-record wall-clock budget (red beside its siblings 2026-11-21)
@Suite("Hallie app QueryAST-v2 integration", .serialized)
struct HallieAppV2IntegrationTests {
    private enum FixtureError: Error {
        case translationFailed
    }

    private struct Invocation: Sendable {
        let ast: ArchivistQueryAST
        let presenceCount: Int
        let aggregateCount: Int
        let profiles: [HallieTurnExecutor.ProfileSnapshot]?
        let graphWasInjected: Bool
        let cyberBrainWasInjected: Bool
        let selectedDate: ArchivistTemporalSelectionDateSnapshot?
        /// What the coordinator captured for a `record` turn — the
        /// snapshot the executor will answer from (codex #976 item 8).
        var recordScope: HallieTurnExecutor.RecordScope = .noSelection
    }

    /// A mutex-backed recorder is the Swift equivalent of a small C++ test
    /// spy protected by `std::mutex`; coordinator dependencies run detached.
    private final class Recorder<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Value] = []

        func append(_ value: Value) {
            lock.withLock { storage.append(value) }
        }

        var values: [Value] {
            lock.withLock { storage }
        }
    }

    private actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var started = false

        func pause() async {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                started = true
            }
        }

        func waitUntilStarted() async {
            while !started { await Task.yield() }
        }

        func open() {
            continuation?.resume()
            continuation = nil
        }
    }

    private func astCases() -> [ArchivistQueryAST] {
        [
            .presence(.init(people: ["Donna"])),
            .temporal(.init(subject: "Donna", operation: .age,
                            reference: .currentSelection)),
            .aggregate(.init(operation: .coOccurrence,
                             anchorPeople: ["Donna"])),
            .graph(.init(people: ["Hallie Mae"], operation: .biography)),
            .event(.init(keywords: ["birthday"])),
            .cross(.init(people: ["Donna"], keywords: ["birthday"])),
            .record(.init(reference: .currentSelection, operations: [.people])),
        ]
    }

    private nonisolated static func fixtureResult(
        for ast: ArchivistQueryAST,
        citations: [HallieTurnExecutor.Citation] = [],
        catalogPersonName: String? = nil
    ) -> HallieTurnExecutor.Result {
        HallieTurnExecutor.Result(
            route: HallieTurnExecutor.route(ast),
            outcome: .answered,
            prose: "fixture answer",
            basisLine: "fixture basis",
            queryDescription: HallieTurnExecutor.description(of: ast),
            citations: citations,
            catalogPersonName: catalogPersonName)
    }

    private func fixtureGraph() -> GedcomFamilyGraph {
        GedcomFamilyGraph(gedcomText: """
        0 HEAD
        0 @I1@ INDI
        1 NAME Hallie Mae /Breen/
        0 TRLR
        """)
    }

    private func dependencies(
        ast: ArchivistQueryAST,
        recorder: Recorder<Invocation>,
        result: HallieTurnExecutor.Result? = nil,
        photo: ArchivistBiographyPhoto? = nil,
        profiles: [HallieTurnExecutor.ProfileSnapshot]? = [
            .init(stableID: "donna", canonicalName: "Donna"),
        ],
        graph: GedcomFamilyGraph? = nil,
        cyberBrain: CyberBrainIndex? = nil
    ) -> HallieAppTurnCoordinator.Dependencies {
        HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in hosts },
            translateAST: { question, hosts, modelName in
                #expect(question == "fixture question")
                #expect(hosts == ["fixture.invalid"])
                #expect(modelName == "fixture-model")
                return .init(ast: ast, responderHost: "fixture-host")
            },
            loadProfiles: { profiles },
            loadGraph: { graph },
            loadCyberBrain: { cyberBrain },
            executeRequest: { request, context in
                let receivedAST = request.intent.ast
                recorder.append(Invocation(
                    ast: receivedAST,
                    presenceCount: context.presenceRecords.count,
                    aggregateCount: context.aggregateRecords.count,
                    profiles: context.profiles,
                    graphWasInjected: context.graph != nil,
                    cyberBrainWasInjected: context.cyberBrain != nil,
                    selectedDate: context.selectedTemporalDate,
                    recordScope: context.recordScope))
                return result ?? Self.fixtureResult(for: receivedAST)
            },
            continueTurn: { clarification, selectedID, context in
                try await HallieTurnExecutor.continue(
                    pending: clarification, selecting: selectedID,
                    context: context)
            },
            resolveBiographyPhoto: { _ in photo })
    }

    private func productionSource(_ filename: String) throws -> String {
        // By NAME anywhere under VideoScan/VideoScan (feature folders, 2026-09-29).
        try SourceTree.appSource(named: filename)
    }

    private func slice(
        _ source: String,
        from start: String,
        through end: String
    ) throws -> String {
        let lower = try #require(source.range(of: start))
        let upper = try #require(
            source.range(of: end, range: lower.upperBound..<source.endIndex))
        return String(source[lower.lowerBound..<upper.lowerBound])
    }

    @Test func allSixASTRoutesPassThroughProductionCoordinatorSeam() async throws {
        let record = VideoRecord()
        record.fullPath = "/isolated/catalog/fixture.mov"
        record.filename = "fixture.mov"
        let selectedID = UUID()
        let selectedDate = ArchivistTemporalSelectionDateSnapshot.catalogCreation(
            recordID: selectedID,
            fullPath: "/isolated/catalog/selected.mov",
            date: Date(timeIntervalSince1970: 1_700_000_000))

        for ast in astCases() {
            let recorder = Recorder<Invocation>()
            let response = try await HallieAppTurnCoordinator.execute(
                question: "fixture question",
                records: [record],
                referent: .init(recordID: selectedID,
                                temporalDate: selectedDate),
                hosts: ["fixture.invalid"],
                modelName: "fixture-model",
                dependencies: dependencies(
                    ast: ast, recorder: recorder, graph: fixtureGraph()))

            #expect(recorder.values.count == 1)
            let invocation = try #require(recorder.values.first)
            #expect(invocation.ast == ast)
            #expect(response.result.route == HallieTurnExecutor.route(ast))
            #expect(response.responderHost == "fixture-host")
            #expect(response.capturedReferentID == selectedID)
            #expect(invocation.selectedDate == selectedDate)

            switch HallieTurnExecutor.route(ast) {
            case .presence, .cross, .event:
                // Cross and event run on the presence executor (person + spoken words
                // ANDed), so it captures presence snapshots too. People and
                // CyberBrain provide the bounded spelling vocabulary; GEDCOM
                // remains unloaded unless an age phrase needs a birth year.
                #expect(invocation.presenceCount == 1)
                #expect(invocation.aggregateCount == 0)
                #expect(invocation.profiles?.map(\.stableID) == ["donna"])
                #expect(!invocation.graphWasInjected)
            case .aggregate:
                // Presence snapshots too (2026-10-09): the GH #182 fallback
                // answers an unresolvable person anchor with a PRESENCE
                // search, which had been running over an empty list.
                #expect(invocation.presenceCount == 1)
                #expect(invocation.aggregateCount == 1)
                #expect(invocation.profiles?.map(\.stableID) == ["donna"])
                #expect(!invocation.graphWasInjected)
            case .temporal:
                #expect(invocation.presenceCount == 0)
                #expect(invocation.aggregateCount == 0)
                #expect(invocation.profiles?.map(\.stableID) == ["donna"])
                #expect(!invocation.graphWasInjected)
            case .graph:
                #expect(invocation.presenceCount == 0)
                #expect(invocation.aggregateCount == 0)
                #expect(invocation.profiles?.map(\.stableID) == ["donna"])
                #expect(invocation.graphWasInjected)
            case .record:
                // One record: nothing catalog-wide is captured — the
                // sensor for "a record turn never snapshots the catalog".
                #expect(invocation.presenceCount == 0)
                #expect(invocation.aggregateCount == 0)
                #expect(invocation.profiles?.isEmpty == true)
                #expect(!invocation.graphWasInjected)
            case .followUp, .capability, .help, .smalltalk,
                 .conversation, .telling, .reset:
                #expect(invocation.presenceCount == 0)
                #expect(invocation.aggregateCount == 0)
                #expect(invocation.profiles?.isEmpty == true)
                #expect(!invocation.graphWasInjected)
            }
        }
    }

    /// codex #976 item 8: the record SNAPSHOT captured with the referent
    /// — not just its id — reaches the executor's Context. "this video"
    /// carries the selected dossier verbatim; a named file is resolved
    /// through the model-style memo against the records handed in, and a
    /// missing path is a `pathNotFound` scope with the same-named offer.
    @Test func recordTurnsHandTheCapturedDossierToTheExecutorContext() async throws {
        let selected = VideoRecord()
        selected.fullPath = "/isolated/catalog/selected.mov"
        selected.filename = "selected.mov"
        selected.confirmedByUserPeople = [ConfirmedTag(name: "Donna", confirmedAt: Date(timeIntervalSince1970: 1))]
        let named = VideoRecord()
        named.fullPath = "/isolated/catalog/New Hampshire.mov"
        named.filename = "New Hampshire.mov"
        named.confirmedByUserPeople = [ConfirmedTag(name: "Rick", confirmedAt: Date(timeIntervalSince1970: 1))]
        let records = [selected, named]
        let dossier = ArchivistRecordDossierSnapshot(record: selected)
        let index = ArchivistRecordReferenceIndex()
        let referent = HallieAppTurnCoordinator.CapturedReferent(
            recordID: selected.id, temporalDate: nil,
            selectedDossier: dossier, recordIndex: index,
            recordsVersion: RecordsVersion(count: records.count, revision: 1))

        // "this video": the captured dossier, verbatim, no lookup.
        let selectionRecorder = Recorder<Invocation>()
        let selectionResponse = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: records, referent: referent,
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(
                ast: .record(.init(reference: .currentSelection, operations: [.people])),
                recorder: selectionRecorder))
        let selectionInvocation = try #require(selectionRecorder.values.first)
        #expect(selectionInvocation.recordScope == .resolved(dossier))
        if case .resolved(let received) = selectionInvocation.recordScope {
            #expect(received.id == selected.id)
            #expect(received.fullPath == "/isolated/catalog/selected.mov")
            #expect(received.confirmedPeople.map(\.name) == ["Donna"])
        }
        #expect(selectionResponse.capturedReferentID == selected.id)

        // A named file: resolved through the memo, snapshot of THAT record.
        let namedRecorder = Recorder<Invocation>()
        _ = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: records, referent: referent,
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(
                ast: .record(.init(reference: .file(name: "new hampshire.mov"), operations: [.people])),
                recorder: namedRecorder))
        let namedInvocation = try #require(namedRecorder.values.first)
        #expect(namedInvocation.recordScope == .resolved(ArchivistRecordDossierSnapshot(record: named)))
        #expect(index.rebuildCount == 1)

        // A path nobody has: pathNotFound with the same-named file offered.
        let pathRecorder = Recorder<Invocation>()
        _ = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: records, referent: referent,
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(
                ast: .record(.init(reference: .file(name: "/Volumes/Elsewhere/New Hampshire.mov"), operations: [.about])),
                recorder: pathRecorder))
        let pathInvocation = try #require(pathRecorder.values.first)
        #expect(pathInvocation.recordScope == .pathNotFound(
            path: "/Volumes/Elsewhere/New Hampshire.mov",
            sameName: [.init(id: named.id, filename: "New Hampshire.mov", fullPath: "/isolated/catalog/New Hampshire.mov")],
            sameNameTotal: 1))

        // No referent capture at all: "this video" is noSelection.
        let bareRecorder = Recorder<Invocation>()
        _ = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: records,
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(
                ast: .record(.init(reference: .currentSelection, operations: [.people])),
                recorder: bareRecorder))
        #expect(try #require(bareRecorder.values.first).recordScope == .noSelection)
    }

    @Test func graphAndPresenceRoutesCaptureCyberBrainIdentityVocabulary() async throws {
        let index = try CyberBrainIndex(archive: .init(
            archiveID: "fixture",
            displayName: "Fixture CyberBrain",
            people: [],
            sources: []))
        for ast in [
            ArchivistQueryAST.graph(.init(
                people: ["Donna"], operation: .biography)),
            ArchivistQueryAST.presence(.init(people: ["Donna"])),
        ] {
            let recorder = Recorder<Invocation>()
            _ = try await HallieAppTurnCoordinator.execute(
                question: "fixture question",
                records: [],
                referent: .init(recordID: nil, temporalDate: nil),
                hosts: ["fixture.invalid"],
                modelName: "fixture-model",
                dependencies: dependencies(
                    ast: ast,
                    recorder: recorder,
                    cyberBrain: index))
            let invocation = try #require(recorder.values.first)
            #expect(invocation.cyberBrainWasInjected)
        }
    }

    @Test func translationFailureNeverLoadsEvidenceOrExecutes() async {
        let calls = Recorder<String>()
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in
                calls.append("start")
                return hosts
            },
            translateAST: { _, _, _ in
                calls.append("translate")
                throw FixtureError.translationFailed
            },
            loadProfiles: {
                calls.append("profiles")
                return []
            },
            loadGraph: {
                calls.append("graph")
                return nil
            },
            executeRequest: { request, _ in
                calls.append("execute")
                return Self.fixtureResult(for: request.intent.ast)
            },
            continueTurn: { _, _, _ in
                calls.append("continue")
                throw FixtureError.translationFailed
            },
            resolveBiographyPhoto: { _ in
                calls.append("photo")
                return nil
            })

        // "please" makes this lexically not a name: a two-word utterance
        // with no sentence word is a legitimate lazy identity ask for the
        // bare-name road (GH #184 item 4), the same rule every other
        // pre-translation lane already follows. This sensor is about
        // evidence and execution after a FAILED translation.
        do {
            _ = try await HallieAppTurnCoordinator.execute(
                question: "fixture question, please", records: [],
                referent: .init(recordID: nil, temporalDate: nil),
                hosts: ["fixture.invalid"], modelName: "fixture-model",
                dependencies: dependencies)
            Issue.record("invalid translation unexpectedly executed")
        } catch FixtureError.translationFailed {
            // Swift Testing's typed catch is analogous to EXPECT_THROW.
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        #expect(calls.values == ["start", "translate"])
    }

    @Test func coordinatorCapsEvidenceAtExactlyTwentyFiveAndAttachesBiographyPhoto() async throws {
        let ast = ArchivistQueryAST.graph(.init(
            people: ["Hallie Mae Breen"], operation: .biography))
        let citations = (0..<30).map { index in
            HallieTurnExecutor.Citation(
                recordID: UUID(),
                fullPath: "/isolated/evidence/\(index).mov",
                filename: "\(index).mov",
                playbackSeconds: Double(index),
                bases: [])
        }
        let result = Self.fixtureResult(
            for: ast, citations: citations,
            catalogPersonName: "Hallie Mae Breen")
        let photo = ArchivistBiographyPhoto(
            profileStableID: "hallie",
            profileCanonicalName: "Hallie Mae Breen",
            fileURL: URL(fileURLWithPath: "/isolated/photo/hallie.png"),
            cropOffsetX: 0, cropOffsetY: 0, cropScale: 1)
        let recorder = Recorder<Invocation>()

        let response = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: [],
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(
                ast: ast, recorder: recorder, result: result,
                photo: photo, graph: fixtureGraph()))

        #expect(response.result.citations.count == 30)
        #expect(response.citations.count == 25)
        #expect(response.citations.map(\.recordID)
                == Array(citations.prefix(25)).map(\.recordID))
        #expect(response.biographyPhoto == photo)
    }

    @Test func coordinatorAttachesPhotoOnlyForBiographyOperation() async throws {
        let photo = ArchivistBiographyPhoto(
            profileStableID: "hallie",
            profileCanonicalName: "Hallie Mae Breen",
            fileURL: URL(fileURLWithPath: "/isolated/photo/hallie.png"),
            cropOffsetX: 0, cropOffsetY: 0, cropScale: 1)
        let cases: [(ArchivistQueryAST, Bool)] = [
            (.graph(.init(people: ["Hallie Mae Breen"],
                          operation: .biography)), true),
            (.graph(.init(people: ["Hallie Mae Breen"],
                          operation: .birth)), false),
            (.graph(.init(people: ["Hallie Mae Breen"],
                          operation: .death)), false),
            (.graph(.init(people: ["Hallie Mae Breen"],
                          operation: .kinship, relation: .children)), false),
        ]

        for (ast, expectsPhoto) in cases {
            let recorder = Recorder<Invocation>()
            let result = Self.fixtureResult(
                for: ast, catalogPersonName: "Hallie Mae Breen")
            let response = try await HallieAppTurnCoordinator.execute(
                question: "fixture question", records: [],
                referent: .init(recordID: nil, temporalDate: nil),
                hosts: ["fixture.invalid"], modelName: "fixture-model",
                dependencies: dependencies(
                    ast: ast, recorder: recorder, result: result,
                    photo: photo, graph: fixtureGraph()))

            if expectsPhoto {
                #expect(response.biographyPhoto == photo)
            } else {
                #expect(response.biographyPhoto == nil,
                        "birth/death/kinship must not attach biography art")
            }
        }
    }

    @Test func injectedStateIgnoresPoisonedDefaultsAndRealArchivePaths() async throws {
        // In memory only (TestPreferences): every read sees the poison; no plist is written.
        let hostsPoison = TestPreferences.begin([OllamaEndpoints.hostsKey: "poison.invalid"])
        defer { hostsPoison.end() }

        let ast = ArchivistQueryAST.graph(.init(
            people: ["Fixture Person"], operation: .biography))
        let recorder = Recorder<Invocation>()
        let record = VideoRecord()
        record.fullPath = "/isolated/not-real-catalog/fixture.mxf"
        record.filename = "fixture.mxf"
        let injectedProfiles = [HallieTurnExecutor.ProfileSnapshot(
            stableID: "fixture-profile", canonicalName: "Fixture Person")]

        let response = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: [record],
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(
                ast: ast, recorder: recorder,
                profiles: injectedProfiles, graph: fixtureGraph()))

        #expect(recorder.values.count == 1)
        let invocation = try #require(recorder.values.first)
        #expect(invocation.profiles == injectedProfiles)
        #expect(response.responderHost == "fixture-host")
        #expect(!response.result.prose.contains("poison.invalid"))
        #expect(!response.result.basisLine.contains("poison.invalid"))
    }

    @Test func capturedReferentSurvivesSelectionChangeDuringTranslation() async throws {
        let ast = ArchivistQueryAST.temporal(.init(
            subject: "Donna", operation: .age,
            reference: .currentSelection))
        let gate = Gate()
        let recorder = Recorder<Invocation>()
        let oldID = UUID()
        let newID = UUID()
        let oldDate = ArchivistTemporalSelectionDateSnapshot.catalogCreation(
            recordID: oldID, fullPath: "/isolated/old.mov",
            date: Date(timeIntervalSince1970: 1_600_000_000))
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in hosts },
            translateAST: { _, _, _ in
                await gate.pause()
                return .init(ast: ast, responderHost: "fixture-host")
            },
            loadProfiles: {
                [.init(stableID: "donna", canonicalName: "Donna")]
            },
            loadGraph: { nil },
            executeRequest: { request, context in
                let receivedAST = request.intent.ast
                recorder.append(Invocation(
                    ast: receivedAST,
                    presenceCount: context.presenceRecords.count,
                    aggregateCount: context.aggregateRecords.count,
                    profiles: context.profiles,
                    graphWasInjected: context.graph != nil,
                    cyberBrainWasInjected: context.cyberBrain != nil,
                    selectedDate: context.selectedTemporalDate,
                    recordScope: context.recordScope))
                return Self.fixtureResult(for: receivedAST)
            },
            continueTurn: { clarification, selectedID, context in
                try await HallieTurnExecutor.continue(
                    pending: clarification, selecting: selectedID,
                    context: context)
            },
            resolveBiographyPhoto: { _ in nil })

        var visibleSelectionID: UUID? = oldID
        let captured = HallieAppTurnCoordinator.CapturedReferent(
            recordID: visibleSelectionID,
            temporalDate: oldDate)
        let task = Task { @MainActor in
            try await HallieAppTurnCoordinator.execute(
                question: "fixture question", records: [],
                referent: captured, hosts: ["fixture.invalid"],
                modelName: "fixture-model", dependencies: dependencies)
        }
        await gate.waitUntilStarted()
        visibleSelectionID = newID
        await gate.open()

        let response = try await task.value
        let invocation = try #require(recorder.values.first)
        #expect(response.capturedReferentID == oldID)
        #expect(invocation.selectedDate == oldDate)
        #expect(visibleSelectionID == newID)
    }

    @Test func temporalClarificationTranslatesOnceAndPreservesIntentAndReferent() async throws {
        let translations = Recorder<String>()
        let selectedID = UUID()
        let selectedDate = ArchivistTemporalSelectionDateSnapshot.catalogCreation(
            recordID: selectedID, fullPath: "/isolated/original-selection.mov",
            date: Date(timeIntervalSince1970: 1_596_499_200)) // 2020-08-03 UTC
        let ast = ArchivistQueryAST.temporal(.init(
            subject: "Timmy", operation: .age,
            reference: .currentSelection))
        let profiles = [
            HallieTurnExecutor.ProfileSnapshot(
                stableID: "tim-senior", canonicalName: "Tim Breen",
                aliases: ["Timmy"],
                birthdate: Date(timeIntervalSince1970: 0)),
            HallieTurnExecutor.ProfileSnapshot(
                stableID: "tim-son", canonicalName: "Timothy Breen",
                aliases: ["Timmy"],
                birthdate: Date(timeIntervalSince1970: 965_779_200)),
        ]
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in hosts },
            translateAST: { question, _, _ in
                translations.append(question)
                return .init(ast: ast, responderHost: "fixture-host")
            },
            loadProfiles: { profiles },
            loadGraph: { nil },
            executeRequest: { request, context in
                try await HallieTurnExecutor.execute(request, context: context)
            },
            continueTurn: { clarification, selectedID, context in
                try await HallieTurnExecutor.continue(
                    pending: clarification, selecting: selectedID,
                    context: context)
            },
            resolveBiographyPhoto: { _ in nil })

        let first = try await HallieAppTurnCoordinator.execute(
            question: "How old was Timmy here?", records: [],
            referent: .init(recordID: selectedID,
                            temporalDate: selectedDate),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            playAfterAnswer: true, dependencies: dependencies)
        let pending = try #require(first.pendingClarification)
        #expect(first.result.outcome == .needsClarification)
        #expect(!first.playAfterAnswer)
        #expect(translations.values == ["How old was Timmy here?"])

        let answer = try await HallieAppTurnCoordinator.continue(
            pending: pending, selecting: .profileStableID("tim-son"),
            dependencies: dependencies)
        #expect(translations.values == ["How old was Timmy here?"])
        #expect(answer.result.outcome == .answered)
        #expect(answer.result.prose.contains("Timothy Breen"))
        #expect(answer.capturedReferentID == selectedID)
        #expect(answer.playAfterAnswer)
        #expect(answer.pendingClarification == nil)
    }

    @Test func graphTwoStageClarificationKeepsContextAndTranslatesOnce() async throws {
        let translations = Recorder<String>()
        let graph = GedcomFamilyGraph(gedcomText: """
        0 HEAD
        0 @I1@ INDI
        1 NAME Mary /Smith/
        1 BIRT
        2 DATE 1 JAN 1900
        0 @I2@ INDI
        1 NAME Mary /Smith/
        1 BIRT
        2 DATE 2 FEB 1920
        0 @I3@ INDI
        1 NAME Nancy /Jones/
        0 TRLR
        """)
        let ast = ArchivistQueryAST.graph(.init(
            people: ["Nan"], operation: .biography))
        let profiles = [
            HallieTurnExecutor.ProfileSnapshot(
                stableID: "mary", canonicalName: "Mary Smith",
                aliases: ["Nan"]),
            HallieTurnExecutor.ProfileSnapshot(
                stableID: "nancy", canonicalName: "Nancy Jones",
                aliases: ["Nan"]),
        ]
        let photo = ArchivistBiographyPhoto(
            profileStableID: "mary", profileCanonicalName: "Mary Smith",
            fileURL: URL(fileURLWithPath: "/isolated/mary.png"),
            cropOffsetX: 0, cropOffsetY: 0, cropScale: 1)
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in hosts },
            translateAST: { question, _, _ in
                translations.append(question)
                return .init(ast: ast, responderHost: "fixture-host")
            },
            loadProfiles: { profiles },
            loadGraph: { graph },
            executeRequest: { request, context in
                try await HallieTurnExecutor.execute(request, context: context)
            },
            continueTurn: { clarification, selectedID, context in
                try await HallieTurnExecutor.continue(
                    pending: clarification, selecting: selectedID,
                    context: context)
            },
            resolveBiographyPhoto: { canonical in
                canonical == "Mary Smith" ? photo : nil
            })

        // "Who was Nan?" is answered locally since e7d71578 (person-fact
        // lane: "Nan" is a People-tab alias) and GH #180 (1d5fa30b), so it
        // no longer exercises the translator. A phrasing outside that lane
        // keeps this test's point — ONE translation carried through both
        // continuations (fixture updated 2026-09-12).
        let first = try await HallieAppTurnCoordinator.execute(
            question: "What do you know about Nan?", records: [],
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies)
        let profilePending = try #require(first.pendingClarification)
        #expect(profilePending.clarification.stage == .profileIdentity)

        let second = try await HallieAppTurnCoordinator.continue(
            pending: profilePending, selecting: .profileStableID("mary"),
            dependencies: dependencies)
        let gedcomPending = try #require(second.pendingClarification)
        #expect(gedcomPending.clarification.stage == .gedcomPerson)
        #expect(second.biographyPhoto == nil)

        let answer = try await HallieAppTurnCoordinator.continue(
            pending: gedcomPending, selecting: .gedcomPersonID("@I2@"),
            dependencies: dependencies)
        #expect(translations.values == ["What do you know about Nan?"])
        #expect(answer.result.outcome == .answered)
        #expect(answer.result.prose.contains("2 February 1920"))
        #expect(answer.biographyPhoto == photo)
        #expect(answer.pendingClarification == nil)
        #expect(answer.responderHost == "fixture-host")
    }

    @Test func coordinatorCancellationStopsBeforeEvidenceExecution() async {
        let ast = ArchivistQueryAST.presence(.init(people: ["Donna"]))
        let gate = Gate()
        let calls = Recorder<String>()
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in
                calls.append("start")
                return hosts
            },
            translateAST: { _, _, _ in
                calls.append("translate")
                await gate.pause()
                return .init(ast: ast, responderHost: "fixture-host")
            },
            loadProfiles: {
                calls.append("profiles")
                return []
            },
            loadGraph: {
                calls.append("graph")
                return nil
            },
            executeRequest: { request, _ in
                calls.append("execute")
                return Self.fixtureResult(for: request.intent.ast)
            },
            continueTurn: { _, _, _ in
                calls.append("continue")
                throw FixtureError.translationFailed
            },
            resolveBiographyPhoto: { _ in nil })

        let task = Task { @MainActor in
            try await HallieAppTurnCoordinator.execute(
                question: "fixture question, please", records: [],
                referent: .init(recordID: nil, temporalDate: nil),
                hosts: ["fixture.invalid"], modelName: "fixture-model",
                dependencies: dependencies)
        }
        await gate.waitUntilStarted()
        task.cancel()
        await gate.open()

        do {
            _ = try await task.value
            Issue.record("cancelled coordinator executed evidence")
        } catch is CancellationError {
            // Expected: cancellation is checked immediately after translation.
        } catch {
            Issue.record("unexpected cancellation error: \(error)")
        }
        #expect(calls.values == ["start", "translate"])
    }

    @Test func localBrainStartupFailureStillUsesConfiguredFleet() async throws {
        let calls = Recorder<String>()
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { hosts in
                calls.append("start:\(hosts.joined(separator: ","))")
                throw FixtureError.translationFailed
            },
            translateAST: { _, _, _ in
                calls.append("translate")
                return .init(
                    ast: .presence(.init(people: ["Donna"])),
                    responderHost: "fixture-host")
            },
            loadProfiles: { [] },
            loadGraph: { nil },
            executeRequest: { request, _ in
                calls.append("execute")
                return Self.fixtureResult(for: request.intent.ast)
            },
            continueTurn: { _, _, _ in throw FixtureError.translationFailed },
            resolveBiographyPhoto: { _ in nil })

        _ = try await HallieAppTurnCoordinator.execute(
            question: "Where is Donna?", records: [],
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["RicksM4.local", "ricksm5.local"],
            modelName: "fixture-model", dependencies: dependencies)

        #expect(calls.values == [
            "start:RicksM4.local,ricksm5.local", "translate", "execute",
        ])
    }

    @Test func oneHundredThousandRecordCoordinatorBudgetAndYieldSensor() async throws {
        let record = VideoRecord()
        record.fullPath = "/isolated/scale/repeated.mov"
        record.filename = "repeated.mov"
        record.confirmedByUserPeople = [ConfirmedTag(
            name: "Donna", confirmedAt: Date(timeIntervalSince1970: 1_700_000_000))]
        let records = Array(repeating: record, count: 100_000)
        let ast = ArchivistQueryAST.presence(.init(people: ["Donna"]))
        let recorder = Recorder<Invocation>()

        let started = ContinuousClock.now
        let response = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: records,
            referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model",
            dependencies: dependencies(ast: ast, recorder: recorder))
        let elapsed = ContinuousClock.now - started

        let invocation = try #require(recorder.values.first)
        #expect(response.result.route == .presence)
        #expect(invocation.presenceCount == 100_000)
        #expect(elapsed < PerformanceLane.debugCeiling(.seconds(5)),
                "app capture+execute took \(elapsed) for 100k records")

        let presence = try productionSource("ArchivistPresenceExecutor.swift")
        let aggregate = try productionSource("ArchivistAggregateExecutor.swift")
        #expect(presence.contains("if start < records.count { await Task.yield() }"))
        #expect(aggregate.contains("if start < records.count { await Task.yield() }"))
    }

    /// Production-path sensor: an ordinary factual turn has one path from
    /// strict QueryAST-v2 translation to the same executor used by the shell.
    /// This intentionally fails if v1 translation or literal filtering is
    /// reintroduced ahead of that path.
    @Test func ordinaryChatTurnUsesOnlySharedV2Coordinator() throws {
        let chat = try productionSource("ArchivistChatWindow.swift")
        let ask = try slice(chat, from: "private func ask(_ text: String)",
                            through: "// MARK: Play")
        let coordinator = try productionSource("HallieAppTurnCoordinator.swift")

        #expect(ask.contains("HallieAppTurnCoordinator.execute("))
        #expect(!ask.contains("translator.translate("))
        #expect(!ask.contains("NLQuerySpec"))
        #expect(!ask.contains("searchIndex.filter"))
        #expect(!ask.contains("finishSearch("))
        #expect(!ask.contains("literally"))
        #expect(ask.contains("activeRequestTask?.cancel()"))
        #expect(ask.contains("guard !Task.isCancelled,"))
        #expect(ask.contains("activeRequestID == requestID"))

        #expect(coordinator.contains("translator.translateAST(question)"))
        #expect(coordinator.contains("HallieTurnExecutor.route(ast)"))
        #expect(coordinator.contains("HallieTurnExecutor.execute(request, context: context)"))
        #expect(coordinator.contains("dependencies.executeRequest(request, context)"))
        #expect(!coordinator.contains("translator.translate(question)"))
        #expect(!coordinator.contains("NLQueryComposer"))
        #expect(!coordinator.contains("searchIndex.filter"))
    }

    @Test func appClarificationChipsUseTypedContinuationNotAskText() throws {
        let chat = try productionSource("ArchivistChatWindow.swift")
        let ask = try slice(chat, from: "private func ask(_ text: String)",
                            through: "// MARK: Play")
        let commitWrapper = try slice(
            chat, from: "private func commitHallie(",
            through: "// MARK: Play")
        let commit = try productionSource("HallieResponseCommit.swift")
        #expect(commitWrapper.contains("HallieResponseCommit.apply("))
        #expect(commit.contains("action: .hallieIdentityChoice($0.id)"))
        // Clarification candidates never re-enter the ask pipeline by label;
        // only executor OFFERS (".ask(question:label:)") may become askText.
        #expect(!commit.contains("action: .askText($0.label"))
        #expect(!commit.contains("askText(candidate"))
        #expect(!commitWrapper.contains("action: .askText($0.label"))
        #expect(!commitWrapper.contains("askText(candidate"))
        #expect(commit.contains("response.pendingClarification"))
        #expect(chat.contains("HallieAppTurnCoordinator.continue("))
        // 2026-08-24: typed replies resolve through the shared deterministic
        // matcher (numbers, names, "the one born in 1785", yes) — pinned by
        // its own suite; here we only pin that the app routes through it.
        // 2026-08-29: the fuller reader — a discriminator fitting several
        // narrows the list, one fitting nobody is said (live miss #3).
        #expect(ask.contains("HallieTurnExecutor.clarificationReply("))
        #expect(ask.contains("continueHallie(pending: pending, selecting: selected)"))
        #expect(ask.contains("case .narrowed(let subset, let discriminator):"))
        #expect(ask.contains("case .unmatched(let discriminator):"))
        #expect(ask.contains("HallieTurnExecutor.unmatchedClarificationPreface(discriminator)"))
        #expect(ask.contains("I need the name so I don't guess."))
        // cf69d271 (2026-09-11): the typed decline moved to the shared
        // per-stage HallieClarificationDecline table; the window routes
        // through it instead of carrying the line (assertion updated
        // 2026-09-12).
        #expect(ask.contains("HallieClarificationDecline.matches(text)"))
        #expect(ask.contains("HallieClarificationDecline.reply(for: pending.clarification.stage)"))
        let decline = try productionSource("HallieClarificationDecline.swift")
        #expect(decline.contains("Okay — I won't guess which person you meant."))
    }

    /// codex #663 sensors on the photo-request card: the import is tracked
    /// and cancellable, runs off the main actor, and a follow-up that lands
    /// while Hallie is thinking is consumed when she frees up.
    @Test func photosImportIsTrackedDetachedAndFollowUpIsNotLost() throws {
        let card = try productionSource("HallieAttachmentView.swift")
        #expect(card.contains("@State private var importTask: Task<Void, Never>?"))
        #expect(card.contains("importTask?.cancel()"))
        #expect(card.contains(".onDisappear { importTask?.cancel() }"))
        #expect(card.contains("await HalliePhotoImport.run("))
        #expect(card.contains("loadTransferable(type: HalliePickedPhotoFile.self)"),
                "file representation, never a whole-asset Data load")
        #expect(!card.contains("loadTransferable(type: Data.self)"))
        #expect(card.contains("guard !Task.isCancelled else { return }"))
        let chat = try productionSource("ArchivistChatWindow.swift")
        #expect(chat.contains(".onChange(of: isThinking) { _, thinking in"))
        #expect(chat.contains("if !thinking { consumePendingAskRequest() }"))
    }

    @Test func interpretationFailureIsFailClosed() throws {
        let chat = try productionSource("ArchivistChatWindow.swift")
        let ask = try slice(chat, from: "private func ask(_ text: String)",
                            through: "// MARK: Play")
        let coordinator = try productionSource("HallieAppTurnCoordinator.swift")

        // 2026-08-25: the wording moved to HallieHelperFailure so the app
        // and shell agree, and so "unreachable" and "unusable answer" are
        // told apart instead of both blaming the network.
        #expect(ask.contains("HallieHelperFailure.message(for: error)"))
        #expect(ask.contains("HallieHelperFailure.basisLine"))
        #expect(ask.contains("lastMatches = []"))
        #expect(!ask.contains("archivistSearchRequest"))
        #expect(!ask.contains("applyQuery"))
        #expect(!coordinator.contains("try?"))
    }

    /// Exact selection means exactly one row. The captured UUID and temporal
    /// projection are created before translation, so a later table change
    /// cannot retarget the in-flight question.
    @Test func catalogPublishesExactSelectionAndTurnCapturesItBeforeAwait() throws {
        let content = try productionSource("ContentView.swift")
        let chat = try productionSource("ArchivistChatWindow.swift")
        let ask = try slice(chat, from: "private func ask(_ text: String)",
                            through: "// MARK: Play")

        #expect(content.contains("model.hallieCurrentSelectionID = selectedIDs.count == 1"))
        #expect(content.contains("model.hallieCurrentSelectionID = nil"))
        #expect(ask.contains("let selectedID = model.hallieCurrentSelectionID"))
        #expect(ask.contains("CapturedReferent("))
        #expect(ask.contains("recordID: selectedID"))
        #expect(ask.contains("temporalDate: selectedDate"))

        let capture = try #require(ask.range(of: "let referent ="))
        let awaitExecute = try #require(
            ask.range(of: "HallieAppTurnCoordinator.execute("))
        #expect(capture.lowerBound < awaitExecute.lowerBound)
    }

    /// Media-matrix execution is N/A for the metadata-only query executor.
    /// This pins the explicit terminal UI boundary: evidence must be shown
    /// before Play/Reveal can invoke media or Finder actions.
    @Test func boundedEvidenceHasExplicitPlayRevealBoundary() throws {
        let chat = try productionSource("ArchivistChatWindow.swift")
        let coordinator = try productionSource("HallieAppTurnCoordinator.swift")

        #expect(chat.contains("Evidence samples (up to 25; not all matches)"))
        // The Play / Reveal / Show-in-Catalog actions moved into
        // ArchivistCitationRow (colored, iconed) on 2026-08-17.
        let row = try productionSource("ArchivistCitationRow.swift")
        #expect(row.contains("actionButton(\"Play\""))
        #expect(row.contains("actionButton(\"Show in Finder\""))   // renamed 2026-08-24 (Rick)
        #expect(row.contains("actionButton(\"Show in Catalog\""))
        #expect(chat.contains("ArchivistCitationRow("))
        let commit = try productionSource("HallieResponseCommit.swift")
        #expect(commit.contains("let citations = response.citations"))
        #expect(coordinator.contains("citations: Array(result.citations.prefix(25))"))
        #expect(chat.contains("model.record(forID: citation.recordID)"))
        #expect(chat.contains("activateFileViewerSelecting"))
        #expect(!coordinator.contains("NSWorkspace"))
        #expect(!coordinator.contains("MediaOpener"))
        #expect(!coordinator.contains("AVPlayer"))
    }

    @Test func legacyPopoverIsClearlyQuickCatalogFilter() throws {
        let popover = try productionSource("ArchivistAskField.swift")
        #expect(popover.contains("Quick Catalog Filter"))
        #expect(!popover.contains("Text(\"Family Archivist\")"))
    }
}
