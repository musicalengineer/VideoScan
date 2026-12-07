// FamilyAssetIdentityIsolationTests.swift
// GH #514 (follow-up to #511) — group-photo identity was still written into
// the process-wide FamilyAssetConfigurationCenter.shared by test-built
// models: FamilyTreeLiveModel.installSteps (every installed tree) and the
// Hallie turn coordinator's biography photo offer. Not a write-gate input,
// but the same class of cross-test leak: which tree's identity a later test
// read from `.shared` depended on test order.
//
// Fix: the tree model publishes into its own `configurationCenter` (private
// per model in a unit-test process unless one is injected, `.shared` in the
// app); a Hallie turn publishes into `Dependencies.assetCenter` (private per
// stub, `.shared` for the app's `.live`).
//
//   LOGIC      an installed tree's identity reaches the model's own centre;
//              a Hallie biography turn's reaches its dependencies' centre;
//              an injected centre receives the publish; dependencies
//              rebuilt for a web speaker keep their centre.
//   PRODUCTION the app process still publishes into `.shared` (the factory).
//   SCALE      100 models, a 300-person tree each: `.shared` untouched,
//              inside a budget.
//   ISOLATION  two models in one process do not see each other's identity;
//              a poisoned identity on one centre never reaches the next.
//   SENSOR     source pin: no app source publishes identity into `.shared`.
//   (media matrix: n/a — no media is opened.)
//
// Suites (filter by SUITE): FamilyAssetIdentityIsolationTests

import Foundation
import Testing
@testable import VideoScan

// serialized: every test compares `.shared` before and after its own work.
@Suite("GH #514 — a test-built model never publishes group-photo identity into the process-wide centre", .serialized)
@MainActor
struct FamilyAssetIdentityIsolationTests {

    private static func graph(_ given: String, people: Int = 1) -> GedcomFamilyGraph {
        var text = "0 HEAD\n"
        for index in 1...people {
            text += "0 @I\(index)@ INDI\n1 NAME \(given)\(index == 1 ? "" : "\(index)") /Gh514/\n"
        }
        return GedcomFamilyGraph(gedcomText: text + "0 TRLR\n")
    }

    private static func scratch(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gh514-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A tree model the way most suites build one: an injected originals
    /// directory, no centre named.
    private static func treeModel(_ dir: URL, centre: FamilyAssetConfigurationCenter? = nil) -> FamilyTreeLiveModel {
        FamilyTreeLiveModel(originalsDirectory: dir, pronunciationFallback: { .shipped },
                            profilesProvider: { [] }, configurationCenter: centre)
    }

    private static func givenNames(_ centre: FamilyAssetConfigurationCenter) -> Set<String> {
        Set((centre.snapshot().identity?.members ?? []).flatMap(\.givenTokens))
    }

    // MARK: LOGIC — RED before the fix

    /// RED before the fix: `installSteps` published the installed tree's
    /// identity into `.shared`.
    @Test func anInstalledTreeLeavesTheProcessCentreAlone() throws {
        let dir = try Self.scratch("tree")
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = FamilyAssetConfigurationCenter.shared.snapshot().identity

        let model = Self.treeModel(dir)
        model.install(graph: Self.graph("Zebulon"))

        #expect(model.configurationCenter !== FamilyAssetConfigurationCenter.shared,
                "a unit-test tree model must own its centre")
        #expect(Self.givenNames(model.configurationCenter).contains("zebulon"),
                "the model's own centre carries its tree's identity (truth kept)")
        #expect(FamilyAssetConfigurationCenter.shared.snapshot().identity == before,
                "a test-built tree model published its identity into .shared")
        #expect(!Self.givenNames(.shared).contains("zebulon"))
    }

    /// RED before the fix: both models wrote one slot, so the second tree's
    /// identity replaced the first's for every reader.
    @Test func twoModelsInOneProcessDoNotSeeEachOthersIdentity() throws {
        let dir = try Self.scratch("two")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = Self.treeModel(dir), b = Self.treeModel(dir)
        a.install(graph: Self.graph("Abernathy"))
        b.install(graph: Self.graph("Barnabas"))

        #expect(a.configurationCenter !== b.configurationCenter)
        #expect(Self.givenNames(a.configurationCenter) == ["abernathy"])
        #expect(Self.givenNames(b.configurationCenter) == ["barnabas"])

        // A tree taken away clears its own centre only.
        b.install(graph: nil)
        #expect(b.configurationCenter.snapshot().identity == nil)
        #expect(Self.givenNames(a.configurationCenter) == ["abernathy"])
    }

    /// RED before the fix: the biography photo offer published the turn's
    /// identity directory into `.shared`.
    @Test func aHallieBiographyTurnPublishesIntoItsOwnCentre() async throws {
        let before = FamilyAssetConfigurationCenter.shared.snapshot().identity
        let ast = ArchivistQueryAST.graph(.init(people: ["Quentin Gh514"], operation: .biography))
        let graph = Self.graph("Quentin")
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { $0 },
            translateAST: { _, _, _ in .init(ast: ast, responderHost: "fixture-host") },
            loadProfiles: { [] },
            loadGraph: { graph },
            executeRequest: { _, _ in
                HallieTurnExecutor.Result(
                    route: HallieTurnExecutor.route(ast), outcome: .answered, prose: "fixture answer",
                    basisLine: "fixture basis", queryDescription: HallieTurnExecutor.description(of: ast),
                    citations: [], catalogPersonName: "Quentin Gh514")
            },
            continueTurn: { clarification, selectedID, context in
                try await HallieTurnExecutor.continue(pending: clarification, selecting: selectedID, context: context)
            },
            resolveBiographyPhoto: { _ in nil })
        #expect(dependencies.assetCenter !== FamilyAssetConfigurationCenter.shared,
                "stub dependencies must own their centre")

        _ = try await HallieAppTurnCoordinator.execute(
            question: "fixture question", records: [], referent: .init(recordID: nil, temporalDate: nil),
            hosts: ["fixture.invalid"], modelName: "fixture-model", dependencies: dependencies)

        #expect(Self.givenNames(dependencies.assetCenter).contains("quentin"),
                "the turn's identity reaches the centre its dependencies name")
        #expect(FamilyAssetConfigurationCenter.shared.snapshot().identity == before,
                "a Hallie turn with stub dependencies published its identity into .shared")
        #expect(!Self.givenNames(.shared).contains("quentin"))
    }

    /// The web bridge rebuilds its dependencies per session; the copy must
    /// name the same centre, or a web turn would publish into a new one.
    @Test func dependenciesRebuiltForAWebSpeakerKeepTheirCentre() {
        let dependencies = HallieAppTurnCoordinator.Dependencies(
            assetCenter: FamilyAssetConfigurationCenter(),
            startLocalBrain: { $0 },
            translateAST: { _, _, _ in throw CancellationError() },
            loadProfiles: { nil },
            loadGraph: { nil },
            executeRequest: { _, _ in throw CancellationError() },
            continueTurn: { _, _, _ in throw CancellationError() },
            resolveBiographyPhoto: { _ in nil })
        let web = dependencies.replacingSpeakers(.fromDefaults())
        #expect(web.assetCenter === dependencies.assetCenter)
        #expect(dependencies.readingIdentitySourcesOncePerTurn().assetCenter === dependencies.assetCenter)
    }

    // MARK: LOGIC — injection

    @Test func anInjectedCentreReceivesThePublish() throws {
        let dir = try Self.scratch("inject")
        defer { try? FileManager.default.removeItem(at: dir) }
        let centre = FamilyAssetConfigurationCenter()
        let model = Self.treeModel(dir, centre: centre)
        #expect(model.configurationCenter === centre)
        model.install(graph: Self.graph("Ignatius"))
        #expect(Self.givenNames(centre) == ["ignatius"])
    }

    // MARK: PRODUCTION

    /// The app's one tree model and the app's Hallie turns still publish
    /// into `.shared`: both take the same factory VideoScanModel does.
    @Test func theAppProcessStillPublishesIntoTheSharedCentre() throws {
        #expect(FamilyAssetConfigurationCenter.forNewModel(isUnitTestProcess: false)
                === FamilyAssetConfigurationCenter.shared)
        let tree = try SourceTree.strippingComments(SourceTree.appSource(named: "FamilyTreeLiveModel.swift"))
        #expect(tree.contains("configurationCenter ?? .forNewModel()"))
        #expect(tree.contains("configurationCenter.publishIdentity(ready?.identity)"))
        let hallie = try SourceTree.strippingComments(SourceTree.appSource(named: "HallieAppTurnCoordinator.swift"))
        #expect(hallie.contains("assetCenter: .forNewModel(),"))
        #expect(hallie.contains("dependencies.assetCenter.publishIdentity(directory)"))
    }

    /// Review nit (round 2): the centre is an init parameter with no default.
    /// RED before: `var assetCenter = FamilyAssetConfigurationCenter()` — a
    /// Dependencies value built without naming a centre silently forked one,
    /// which is how the web bridge's rebuilt copy nearly lost the app's.
    @Test func aDependenciesValueCannotBeBuiltWithoutNamingItsCentre() throws {
        let hallie = try SourceTree.strippingComments(SourceTree.appSource(named: "HallieAppTurnCoordinator.swift"))
        #expect(!hallie.contains("assetCenter = FamilyAssetConfigurationCenter()"),
                "Dependencies.assetCenter still has a default that forks a centre")
        #expect(hallie.contains("assetCenter: FamilyAssetConfigurationCenter,"), "assetCenter is an init parameter")
        #expect(!hallie.contains("assetCenter: FamilyAssetConfigurationCenter ="), "…with no default value")
        let web = try SourceTree.strippingComments(SourceTree.appSource(named: "HallieWebBridge.swift"))
        #expect(web.contains("assetCenter: assetCenter"), "the web bridge's rebuilt copy passes the centre through init")
    }

    // MARK: SCALE

    @Test func oneHundredModelsWithThreeHundredPeopleLeaveTheProcessCentreAlone() throws {
        let dir = try Self.scratch("scale")
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = FamilyAssetConfigurationCenter.shared.snapshot().identity
        let graph = Self.graph("Scale", people: 300)
        let loadBefore = TimingBudget.sampleLoad()
        let clock = ContinuousClock()
        var models: [FamilyTreeLiveModel] = []
        let elapsed = clock.measure {
            for _ in 0..<100 {
                let model = Self.treeModel(dir)
                model.install(graph: graph)
                models.append(model)
            }
        }
        #expect(models.allSatisfy { $0.configurationCenter.snapshot().identity?.members.count == 300 })
        #expect(Set(models.map { ObjectIdentifier($0.configurationCenter) }).count == 100)
        #expect(FamilyAssetConfigurationCenter.shared.snapshot().identity == before)
        expectWithinTimingBudget("100 tree models, 300 people each", measured: elapsed,
                                 budget: .seconds(30), loadBefore: loadBefore)
    }

    // MARK: ISOLATION

    /// A stale identity on one model's centre never reaches a model built
    /// after it, nor that model's document store.
    @Test func aPoisonedIdentityNeverReachesTheNextModel() throws {
        let dir = try Self.scratch("poison")
        defer { try? FileManager.default.removeItem(at: dir) }
        let poisoned = Self.treeModel(dir)
        poisoned.install(graph: Self.graph("Poison", people: 5))
        #expect(poisoned.configurationCenter.snapshot().identity?.members.count == 5)

        let next = Self.treeModel(dir)
        #expect(next.configurationCenter.snapshot().identity == nil)
        #expect(next.configurationCenter.snapshot().makeStore().identity == nil)
        #expect(!Self.givenNames(.shared).contains("poison"))
    }

    // MARK: SENSOR — source pin

    /// No app source may publish identity into `.shared` by name. (The
    /// roots/authority publish has its own pin: GH #511.)
    @Test func noAppSourcePublishesIdentityIntoTheSharedCentre() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VideoScan", isDirectory: true)
        let pattern = try NSRegularExpression(pattern: #"\.shared\s*\.publishIdentity\("#)
        var offenders: [String] = []
        var scanned = 0
        let walker = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let text = SourceTree.strippingComments(try String(contentsOf: url, encoding: .utf8))
            if pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                offenders.append(url.lastPathComponent)
            }
        }
        #expect(scanned > 500, "the sensor must actually read the app sources (read \(scanned))")
        #expect(offenders.isEmpty, "publishes identity into FamilyAssetConfigurationCenter.shared: \(offenders)")
    }
}
