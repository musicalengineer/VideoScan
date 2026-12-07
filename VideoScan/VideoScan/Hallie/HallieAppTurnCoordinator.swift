// HallieAppTurnCoordinator.swift
// App-only bridge from the floating chat window to QueryAST-v2 and the
// UI-neutral HallieTurnExecutor. Filesystem evidence stays off MainActor;
// catalog objects are projected into immutable snapshots in bounded batches.

import Foundation
import VideoScanCore

enum HallieAppTurnCoordinator {
    struct Translation: Sendable {
        let ast: ArchivistQueryAST
        let responderHost: String
    }

    struct TurnInterpretation: Sendable {
        let value: HallieTurnInterpretation
        let responderHost: String
    }

    struct SocialReply: Sendable {
        let value: HallieSocialConversation.Reply
        let responderHost: String
    }

    struct CapturedReferent: Sendable {
        let recordID: UUID?
        let temporalDate: ArchivistTemporalSelectionDateSnapshot?
        /// The selected row as a record dossier (2026-09-02), captured with
        /// the date so a `record` turn about "this video" needs no lookup.
        var selectedDossier: ArchivistRecordDossierSnapshot? = nil
        /// The model's per-RecordsVersion filename memo for a named file,
        /// and the version it is valid for; nil → the linear resolver.
        var recordIndex: ArchivistRecordReferenceIndex? = nil
        var recordsVersion: RecordsVersion? = nil
    }

    /// A clarification keeps the exact immutable evidence context used by
    /// the original turn. Selecting a stable ID never re-translates the text,
    /// re-resolves an alias, or changes which Catalog row "this" meant.
    struct PendingClarification: Sendable {
        let clarification: HallieTurnExecutor.Clarification
        let context: HallieTurnExecutor.Context
        let responderHost: String
        let capturedReferentID: UUID?
        /// The phrasing settings of the original turn, so a continued
        /// answer is phrased (or not) exactly as the first would have been.
        let composition: Composition

        /// The same pending question over a subset of its own choices
        /// (a typed reply that fits several). Nil if the subset is not
        /// drawn from this clarification.
        func narrowed(to subset: [HallieTurnExecutor.Candidate]) -> PendingClarification? {
            guard let narrowed = clarification.narrowed(to: subset) else { return nil }
            return PendingClarification(
                clarification: narrowed, context: context,
                responderHost: responderHost, capturedReferentID: capturedReferentID,
                composition: composition)
        }
    }

    /// Whether and with what this turn's answer may be phrased by the model.
    /// `enabled == false` (the default) never calls the composer.
    struct Composition: Sendable {
        let enabled: Bool
        let hosts: [String]
        let modelName: String
        let history: [HallieGroundedComposer.HistoryTurn]

        static let off = Composition(
            enabled: false, hosts: [], modelName: "", history: [])

        init(enabled: Bool, hosts: [String], modelName: String,
             history: [HallieGroundedComposer.HistoryTurn]) {
            self.enabled = enabled
            self.hosts = hosts
            self.modelName = modelName
            self.history = history
        }
    }

    struct Response: Sendable {
        /// `var` so a client can apply the pending kind word against its
        /// own conversation memory (HallieKindWords) before showing it.
        var result: HallieTurnExecutor.Result
        let responderHost: String
        let biographyPhoto: ArchivistBiographyPhoto?
        let capturedReferentID: UUID?
        let citations: [HallieTurnExecutor.Citation]
        let pendingClarification: PendingClarification?
        let playAfterAnswer: Bool
        /// The intent that was executed, for conversation memory. Nil for
        /// answers that ran no query (capability, follow-up media action,
        /// follow-up declines).
        let executedIntent: HallieTurnExecutor.Intent?
        /// The listening session to carry into the next turn while a family
        /// member is telling Hallie about someone; nil otherwise.
        var telling: HallieTellingMode.Session? = nil
        /// The name drill in progress ("let's practice names",
        /// HalliePronunciationDrillMode) to carry into the next turn; nil
        /// when none, or when this turn ended it.
        var drill: HalliePronunciationDrillMode.Session? = nil
        /// The variations picker's offer ("here are a few ways to say
        /// Latta", HalliePronunciationPicker) to carry into the next turn;
        /// nil when none, or when this turn resolved or dropped it.
        var picker: HalliePronunciationPicker.Offer? = nil
        /// When set, the voice says THIS instead of `prose`: text that
        /// already carries misaki `[Word](/phonemes/)` overrides (the offer
        /// spoken candidate by candidate). `pickerSpeechFallback` is the
        /// same for the Apple voice, which cannot read the override syntax.
        var pickerSpeech: String? = nil
        var pickerSpeechFallback: String? = nil
        /// Rick's kind word that MAY be said with this answer (a biography
        /// subject's line, or the user's own line in a greeting). Resolved
        /// off-main here; said — or dropped as already heard — by the
        /// client that owns the conversation memory, via
        /// `applyingKindWord(memory:)`. Never part of the facts.
        var kindWord: HallieKindWords.Offer? = nil
    }

    /// The responder label for turns that never reached a model.
    static let localResponder = "local (no model)"

    struct Dependencies: Sendable {
        /// Starts a local endpoint when appropriate and returns the effective
        /// routing order. Production rewrites this Mac's hostname to loopback
        /// so a loopback-only Ollama is reusable; remote hosts are unchanged.
        let startLocalBrain: @Sendable ([String]) async throws -> [String]
        let translateAST: @Sendable (
            String, [String], String
        ) async throws -> Translation
        let interpretTurn: @Sendable (
            String, [String], String
        ) async throws -> TurnInterpretation
        let composeConversation: @Sendable (
            HallieConversationKind,
            String,
            [HallieGroundedComposer.HistoryTurn],
            [String],
            String
        ) async -> SocialReply
        var loadProfiles: @Sendable () -> [HallieTurnExecutor.ProfileSnapshot]?
        let loadGraph: @Sendable () -> GedcomFamilyGraph?
        /// The pulls behind a compiled tree this version refused (live
        /// miss #8); consulted only when `loadGraph` returned nil. Default
        /// = none, so tests without a store never see a recompile offer.
        let loadNeedsRecompile: @Sendable () -> [URL]
        var loadCyberBrain: @Sendable () -> CyberBrainIndex?
        /// Durably record one told passage (HallieTellingMode). The default
        /// records nothing so tests never touch the real CyberBrain; live
        /// writes through CyberBrainWriter.
        var recordTestimony: @Sendable (CyberBrainWriter.Testimony) throws -> Void
        /// Durably record a photo caption ("this photo is me and Donna",
        /// 2026-08-26). Default records nothing; live writes through
        /// CyberBrainWriter.
        var recordPhotoCaption: @Sendable (CyberBrainWriter.PhotoCaption) throws -> Void
        /// Durably keep how a name is said ("Nathaniel is pronounced …",
        /// 2026-08-26). Default records nothing; live writes through
        /// CyberBrainWriter.setPronunciation or pronunciations.json.
        var recordPronunciation: @Sendable (PronunciationWrite) throws -> Void
        /// The name drill's sheet (2026-08-29): the judged status per name,
        /// loaded once per drill turn and saved explicitly after a change.
        /// Defaults keep everything in memory so tests never touch
        /// Hallie/pronunciation-drill.json; live reads and writes it.
        let loadDrillStore: @Sendable () -> PronunciationDrillStore
        let saveDrillStore: @Sendable (PronunciationDrillStore, PronunciationDrillManifest) throws -> Void
        /// What the voice currently has (people → file → shipped), so the
        /// sheet leaves out names already taught. Default = shipped table.
        let loadLexicon: @Sendable () -> HalliePronunciationLexicon
        /// Misaki's optional exemplar table for picker hints such as
        /// "rhymes with data". Injectable so tests and headless installs
        /// never depend on this Mac's helper bundle.
        let loadPronunciationGold: @Sendable () -> MisakiGoldLexicon
        /// Mark a photo as NOT showing a tree person (photo, GEDCOM ID,
        /// noted by, caption). Default does nothing; live writes the
        /// `.notof.json` sidecar through FamilyAssetStore.
        let excludePhoto: @Sendable (URL, String, String?, String?) throws -> Void
        /// Who "I" and "you" are (2026-08-18): the owner's name and the
        /// archivist's name from the `archivist.*` settings.
        let loadSpeakers: @Sendable () -> HallieTurnExecutor.Speakers
        let executeRequest: @Sendable (
            HallieTurnExecutor.Request, HallieTurnExecutor.Context
        ) async throws -> HallieTurnExecutor.Result
        let continueTurn: @Sendable (
            HallieTurnExecutor.Clarification,
            HallieTurnExecutor.CandidateID,
            HallieTurnExecutor.Context
        ) async throws -> HallieTurnExecutor.Result
        let resolveBiographyPhoto: @Sendable (String) -> ArchivistBiographyPhoto?
        /// Phrase an approved plan (plan, history, hosts, model) → outcome.
        /// The default never phrases; production wires HallieGroundedComposer
        /// over the translator's Ollama transport. Only called for
        /// composable plans (never help / capability / small talk / reset /
        /// declines / clarifications).
        let composeAnswer: @Sendable (
            HallieAnswerPlan, [HallieGroundedComposer.HistoryTurn], [String], String
        ) async -> HallieGroundedComposer.Outcome
        /// Rick's kind words (HallieKindWords). The default has none, so
        /// tests never read a real file; live reads the cached store.
        let loadKindWords: @Sendable () -> HallieKindWordsBook
        /// Who OWNS this app (2026-09-23) — distinct from `loadSpeakers`,
        /// which the web bridge swaps per session for a family member.
        /// `replacingSpeakers` passes this through unchanged. A greeting to
        /// the owner carries no kind word (Rick: "refrain from using the
        /// flattering things to me"). Default = `loadSpeakers` (on the
        /// desktop the speaker IS the owner), so tests that inject speakers
        /// never read real UserDefaults for the owner either.
        let loadAppOwner: @Sendable () -> HallieTurnExecutor.Speakers
        /// The brain the settings select for a turn (local model name in),
        /// for the `[hallie] turn brain=` line. Default nil: a test with
        /// stub dependencies asks no real brain, so it names none.
        var selectedBrainLabel: @Sendable (String) -> String? = { _ in nil }
        /// The family-asset centre this turn reads its photo store from and
        /// publishes its group-photo identity directory into (GH #514). An
        /// init parameter with NO default: whoever builds a Dependencies
        /// names its centre — a fresh one for a stub (so a test turn never
        /// writes the process-wide one), `.forNewModel()` in `makeLive`, the
        /// original's in a rebuilt copy. A default would silently fork one.
        let assetCenter: FamilyAssetConfigurationCenter

        init(
            assetCenter: FamilyAssetConfigurationCenter,
            startLocalBrain: @escaping @Sendable ([String]) async throws -> [String],
            translateAST: @escaping @Sendable (String, [String], String) async throws -> Translation,
            interpretTurn: (@Sendable (
                String, [String], String
            ) async throws -> TurnInterpretation)? = nil,
            composeConversation: (@Sendable (
                HallieConversationKind,
                String,
                [HallieGroundedComposer.HistoryTurn],
                [String],
                String
            ) async -> SocialReply)? = nil,
            loadProfiles: @escaping @Sendable () -> [HallieTurnExecutor.ProfileSnapshot]?,
            loadGraph: @escaping @Sendable () -> GedcomFamilyGraph?,
            loadNeedsRecompile: @escaping @Sendable () -> [URL] = { [] },
            loadCyberBrain: @escaping @Sendable () -> CyberBrainIndex? = { nil },
            recordTestimony: @escaping @Sendable (CyberBrainWriter.Testimony) throws -> Void = { _ in },
            recordPhotoCaption: @escaping @Sendable (CyberBrainWriter.PhotoCaption) throws -> Void = { _ in },
            recordPronunciation: @escaping @Sendable (PronunciationWrite) throws -> Void = { _ in },
            loadDrillStore: @escaping @Sendable () -> PronunciationDrillStore = { PronunciationDrillStore() },
            saveDrillStore: @escaping @Sendable (PronunciationDrillStore, PronunciationDrillManifest) throws -> Void = { _, _ in },
            loadLexicon: @escaping @Sendable () -> HalliePronunciationLexicon = { .shipped },
            loadPronunciationGold: @escaping @Sendable () -> MisakiGoldLexicon = { .empty },
            excludePhoto: @escaping @Sendable (URL, String, String?, String?) throws -> Void = { _, _, _, _ in },
            loadSpeakers: @escaping @Sendable () -> HallieTurnExecutor.Speakers = {
                HallieTurnExecutor.Speakers.fromDefaults()
            },
            executeRequest: @escaping @Sendable (
                HallieTurnExecutor.Request, HallieTurnExecutor.Context
            ) async throws -> HallieTurnExecutor.Result,
            continueTurn: @escaping @Sendable (
                HallieTurnExecutor.Clarification,
                HallieTurnExecutor.CandidateID,
                HallieTurnExecutor.Context
            ) async throws -> HallieTurnExecutor.Result,
            resolveBiographyPhoto: @escaping @Sendable (String) -> ArchivistBiographyPhoto?,
            composeAnswer: @escaping @Sendable (
                HallieAnswerPlan, [HallieGroundedComposer.HistoryTurn], [String], String
            ) async -> HallieGroundedComposer.Outcome = { plan, _, _, _ in
                .template(plan, note: "template: no composer configured")
            },
            loadKindWords: @escaping @Sendable () -> HallieKindWordsBook = { .empty },
            loadAppOwner: (@Sendable () -> HallieTurnExecutor.Speakers)? = nil
        ) {
            self.startLocalBrain = startLocalBrain
            self.translateAST = translateAST
            self.interpretTurn = interpretTurn ?? { question, hosts, model in
                let translation = try await translateAST(question, hosts, model)
                return TurnInterpretation(
                    value: .archive(translation.ast),
                    responderHost: translation.responderHost)
            }
            self.composeConversation = composeConversation ?? {
                kind, question, history, _, _ in
                let reply = await HallieSocialConversation.reply(
                    kind: kind, question: question, history: history,
                    modelCall: { _, _ in
                        throw NLTranslatorError.unreachable(
                            "no social conversation model configured")
                    })
                return SocialReply(value: reply, responderHost: localResponder)
            }
            self.loadProfiles = loadProfiles
            self.loadGraph = loadGraph
            self.loadNeedsRecompile = loadNeedsRecompile
            self.loadCyberBrain = loadCyberBrain
            self.recordTestimony = recordTestimony
            self.recordPhotoCaption = recordPhotoCaption
            self.recordPronunciation = recordPronunciation
            self.loadDrillStore = loadDrillStore
            self.saveDrillStore = saveDrillStore
            self.loadLexicon = loadLexicon
            self.loadPronunciationGold = loadPronunciationGold
            self.excludePhoto = excludePhoto
            self.loadSpeakers = loadSpeakers
            self.executeRequest = executeRequest
            self.continueTurn = continueTurn
            self.resolveBiographyPhoto = resolveBiographyPhoto
            self.composeAnswer = composeAnswer
            self.loadKindWords = loadKindWords
            self.loadAppOwner = loadAppOwner ?? loadSpeakers
            self.assetCenter = assetCenter
        }

        /// Real Application Support — or, in a test host, the shared
        /// per-process sandbox (QA follow-up 2026-09-24): `live` derives
        /// the CyberBrain, pronunciation and drill paths from it, so a test
        /// that touched `.live` used to reach Rick's real brain.
        static let productionApplicationSupportRoot = TestHostDetection.sandboxedApplicationSupportRoot(
            for: "HallieAppTurnCoordinator.Dependencies.live") ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first

        static let live = makeLive(
            productionApplicationSupportRoot,
            HallieLiveAssetStoreFactory {
                FamilyAssetConfigurationCenter.shared.snapshot().makeStore()
            })

        /// Production dependencies with injectable write roots for the
        /// viewer sensor. The app's singleton uses the same roots/stores as
        /// before; tests supply temporary ones and never name real support.
        static let makeLive: @Sendable (URL?, HallieLiveAssetStoreFactory) -> Dependencies = { applicationSupportRoot, makeAssetStore in
            let roots = HallieLiveDependencyRoots(
                applicationSupportRoot: applicationSupportRoot)
            var live = Dependencies(
            // GH #514: the app's turns publish group-photo identity where
            // the app's model does — `.shared` in the app, a private centre
            // in a unit-test process (the factory VideoScanModel uses).
            assetCenter: .forNewModel(),
            startLocalBrain: { hosts in
                _ = try await OllamaLocalServerBootstrap.shared
                    .ensureRunning(for: hosts)
                return OllamaLocalServerBootstrap
                    .routeLocalEndpointsToLoopback(hosts)
            },
            // Every model call resolves its brain HERE, per question, through
            // the one seam (HallieBrainResolver: Local by default, Cloud only
            // when chosen in Settings, never an automatic failover).
            translateAST: { question, hosts, modelName in
                let responder = HallieLiveResponderBox()
                let translator = try HallieBrainResolver.live.backend(
                    hosts: hosts, localModel: modelName,
                    onResponder: { responder.set($0) })
                let ast = try await translator.translateAST(question)
                return Translation(
                    ast: ast,
                    responderHost: responder.value ?? "unknown")
            },
            interpretTurn: { question, hosts, modelName in
                let responder = HallieLiveResponderBox()
                let brain = try HallieBrainResolver.live.backend(
                    hosts: hosts, localModel: modelName,
                    onResponder: { responder.set($0) })
                let value = try await brain.interpretTurn(question)
                return TurnInterpretation(
                    value: value,
                    responderHost: responder.value ?? "unknown")
            },
            composeConversation: { kind, question, history, hosts, modelName in
                let responder = HallieLiveResponderBox()
                let brain = Result {
                    try HallieBrainResolver.live.backend(
                        hosts: OllamaLocalServerBootstrap
                            .routeLocalEndpointsToLoopback(hosts),
                        localModel: modelName,
                        onResponder: { responder.set($0) })
                }
                let shared = HallieBrainHistoryPolicy.history(history, for: brain)
                let dataClass = HallieBrainHistoryPolicy.dataClass(.familyText, carrying: shared)
                let reply = await HallieSocialConversation.reply(
                    kind: kind, question: question,
                    history: shared,
                    modelCall: { system, user in
                        try await brain.get().composePlainText(
                            system: system, user: user, dataClass: dataClass)
                    })
                return SocialReply(
                    value: reply,
                    responderHost: reply.composedByModel
                        ? (responder.value ?? "unknown") : localResponder)
            },
            loadProfiles: {
                HallieShellCLI.profilesLoggingCause(
                    HallieShellCLI.loadProfilesReadOnly())?.map {
                        HallieTurnExecutor.ProfileSnapshot(
                            stableID: $0.id,
                            canonicalName: $0.name,
                            aliases: $0.aliases,
                            birthdate: $0.birthdate, note: $0.notes,
                            kinships: $0.kinships, sex: $0.sex, uuid: $0.uuid,
                            treeIdentity: $0.treeIdentity, deathdate: $0.deathdate,
                            surname: $0.surname, maidenName: $0.maidenName,
                            middleName: $0.middleName, suffix: $0.suffix,
                            notInFamilyTree: $0.notInFamilyTree,
                            treeIdentityUnreadable: $0.treeIdentityQuarantined != nil)
                    }
            },
            loadGraph: {
                // Promoted artifact only, one decode per process (codex #792).
                FamilyGraphSharedCache.shared.graph(
                    for: FamilyAssetConfigurationCenter.shared.snapshot(),
                    store: .app)
            },
            loadNeedsRecompile: {
                FamilyGraphSharedCache.shared.needsRecompile(
                    for: FamilyAssetConfigurationCenter.shared.snapshot(),
                    store: .app)
            },
            loadCyberBrain: {
                guard let root = roots.cyberBrain else { return nil }
                do {
                    return try CyberBrainIndex(
                        archive: CyberBrainLoader(rootURL: root).load())
                } catch CyberBrainError.missingArchive {
                    return nil
                } catch {
                    appLog.write("Hallie: CyberBrain unavailable — \(error.localizedDescription)")
                    return nil
                }
            },
            recordTestimony: { testimony in
                try ViewerWriteGuard.check("HallieAppTurnCoordinator.recordTestimony")
                guard let root = roots.cyberBrain else {
                    throw CyberBrainWriter.WriteError.unsafeRoot("Application Support unavailable")
                }
                let receipt = try CyberBrainWriter.record(testimony, rootURL: root)
                appLog.write("Hallie: kept testimony \(receipt.itemID) about \(PersonLogName.named(receipt.canonicalName)) "
                    + "(told by \(PersonLogName.named(testimony.speakerName)))")
            },
            recordPhotoCaption: { caption in
                try ViewerWriteGuard.check("HallieAppTurnCoordinator.recordPhotoCaption")
                guard let root = roots.cyberBrain else {
                    throw CyberBrainWriter.WriteError.unsafeRoot("Application Support unavailable")
                }
                let receipt = try CyberBrainWriter.record(caption: caption, rootURL: root)
                appLog.write("Hallie: kept photo caption \(receipt.itemID) for \(caption.subjects.count) people (\(caption.photoPath))")
            },
            recordPronunciation: { write in
                try recordPronunciationLive(
                    write, cyberBrainRootURL: roots.cyberBrain,
                    fileURL: roots.pronunciationFile)
            },
            loadDrillStore: {
                roots.drillFile.map { PronunciationDrillStore.load(from: $0) }
                    ?? PronunciationDrillStore()
            },
            saveDrillStore: { store, manifest in
                try ViewerWriteGuard.check("HallieAppTurnCoordinator.saveDrillStore")
                guard let drillFile = roots.drillFile else {
                    throw CyberBrainWriter.WriteError.unsafeRoot("Application Support unavailable")
                }
                try store.save(to: drillFile, manifest: manifest)
            },
            loadLexicon: {
                guard let pronunciationFile = roots.pronunciationFile else { return .shipped }
                return HalliePronunciationLexicon.resolved(
                    fileURL: pronunciationFile,
                    cyberBrainRootURL: roots.cyberBrain,
                    allowDefaultWrite: !ViewerModeCenter.shared.isViewer)
            },
            loadPronunciationGold: { .shared },
            excludePhoto: { photo, gedcomID, notedBy, caption in
                try ViewerWriteGuard.check("HallieAppTurnCoordinator.excludePhoto")
                let store = makeAssetStore()
                let sidecar = try store.excludePhoto(
                    photo, from: gedcomID, notedBy: notedBy, caption: caption)
                appLog.write("Hallie: photo marked not-of \(gedcomID) → \(sidecar.path)")
            },
            executeRequest: { request, context in
                try await HallieTurnExecutor.execute(request, context: context)
            },
            continueTurn: { clarification, selectedID, context in
                try await HallieTurnExecutor.continue(
                    pending: clarification,
                    selecting: selectedID,
                    context: context)
            },
            resolveBiographyPhoto: { canonicalName in
                guard case .loaded(let profiles) =
                        HallieShellCLI.loadProfilesReadOnly() else { return nil }
                return ArchivistBiographyPhoto.resolve(
                    personName: canonicalName,
                    profiles: profiles)
            },
            composeAnswer: { plan, history, hosts, modelName in
                // Same brain as translation; loopback-routed so an
                // already-running local Ollama is reused without a
                // demand-start. The plan's data class goes to the gate.
                let responder = HallieLiveResponderBox()
                let brain = Result {
                    try HallieBrainResolver.live.backend(
                        hosts: OllamaLocalServerBootstrap
                            .routeLocalEndpointsToLoopback(hosts),
                        localModel: modelName,
                        onResponder: { responder.set($0) })
                }
                let shared = HallieBrainHistoryPolicy.history(history, for: brain)
                let dataClass = HallieBrainHistoryPolicy.dataClass(plan.dataClass, carrying: shared)
                let composer = HallieGroundedComposer(
                    personaName: HallieCompositionSettings.personaName(),
                    modelCall: { system, user in
                        try await brain.get().composePlainText(
                            system: system, user: user, dataClass: dataClass)
                    })
                var outcome = await composer.compose(plan: plan, history: shared)
                // Name the brain that was asked, answered or not (2026-11-15).
                outcome.brain = HallieBrainLog.selectedLabel(localModel: modelName)
                outcome.responder = outcome.composedBy == .model ? responder.value : nil
                return outcome
            },
            loadKindWords: { HallieKindWordsStore.shared.book() },
            loadAppOwner: { HallieTurnExecutor.Speakers.fromDefaults() })
            live.selectedBrainLabel = { HallieBrainLog.selectedLabel(localModel: $0) }
            return live
        }
    }

    /// Resolve the question against conversation memory FIRST (no model),
    /// then translate the exact user question if nothing local applied,
    /// capture only the record projection required by the route, and execute
    /// through the same core as the shell. No literal-search fallback exists.
    @MainActor
    static func execute(
        question: String,
        records: [VideoRecord],
        referent: CapturedReferent,
        hosts: [String],
        modelName: String,
        playAfterAnswer: Bool = false,
        memory: HallieTurnExecutor.ConversationMemory = .init(),
        composeWithModel: Bool = false,
        history: [HallieGroundedComposer.HistoryTurn] = [],
        telling: HallieTellingMode.Session? = nil,
        drill: HalliePronunciationDrillMode.Session? = nil,
        picker: HalliePronunciationPicker.Offer? = nil,
        dependencies: Dependencies = .live
    ) async throws -> Response {
        try Task.checkCancellation()
        // One read of People and CyberBrain serves every guard in this turn
        // (#567); the next turn reads fresh.
        let dependencies = dependencies.readingIdentitySourcesOncePerTurn()

        // The variations picker ("here are a few ways to say Latta",
        // 2026-08-29) owns a number / "none of these" while its offer is
        // up, and "say Latta a few ways" opens it. Anything else steps out
        // of it (the drill or ordinary answering takes the turn).
        if let handled = pickerResponse(
            question: question, picker: picker, drill: drill, telling: telling,
            referent: referent, dependencies: dependencies) {
            return handled
        }
        // The name drill ("let's practice names", 2026-08-29) owns the turn
        // while it runs: judgements, corrections, skip, stop. A question
        // steps out of it and falls through.
        if let handled = drillResponse(
            question: question, drill: drill, telling: telling,
            referent: referent, dependencies: dependencies) {
            return handled
        }
        // "Nathaniel is pronounced …" is one word, one respelling; it is
        // kept and confirmed even mid-interview (the session rides through).
        if let handled = pronunciationResponse(
            question: question, telling: telling,
            referent: referent, dependencies: dependencies) {
            return handled
        }
        // Listening comes first: while a family member is telling Hallie
        // about someone, the turn is theirs to classify; a question ends
        // the telling and falls through to ordinary answering.
        if let handled = tellingResponse(
            question: question, telling: telling,
            referent: referent, dependencies: dependencies) {
            return handled
        }
        // "This photo is me and my family" right after a photo was shown is
        // a caption (and maybe a correction), never a search (2026-08-26).
        if let handled = photoCaptionResponse(
            question: question, memory: memory,
            referent: referent, dependencies: dependencies) {
            return handled
        }

        // THE FRONT DOOR (2026-09-21): everyday typos read as their words
        // and a leading greeting set aside, before any pre-model lane —
        // "Hi Hallie how areyou?" was a transcript search for "hi". The
        // typed `question` stays the transcript and the record-scope text.
        let door = try await frontDoorOffMain(question: question, dependencies: dependencies)
        for line in door.logLines { appLog.write(line) }
        let repair = HallieSpellingRecovery.repairRequestOpener(door.routingText)
        let routingQuestion = repair.text
        if let original = repair.originalWord,
           let replacement = repair.replacementWord {
            appLog.write(
                "Hallie: repaired request opener “\(original)” → “\(replacement)”")
        }

        // Identity sources are loaded lazily and off-main, only if the
        // resolver actually needs to ask "is 'matt' a person?".
        // Catalog-wide counts ("how many are archived") are answered from a
        // snapshot of the records this turn already holds; computed only
        // when the question is one of those (O(records), milliseconds).
        let catalogStats = HallieCatalogStats.detect(routingQuestion) != nil
            ? HallieCatalogStats.compute(records: records) : nil
        let classified = try await preTranslationOffMain(
            question: routingQuestion, playAfterAnswer: playAfterAnswer,
            memory: memory, catalogStats: catalogStats,
            selectedRecord: referent.recordID.map {
                HallieTurnExecutor.SelectedRecord(recordID: $0, date: referent.temporalDate)
            },
            dependencies: dependencies)
        try Task.checkCancellation()
        let preTranslation = classified.decision
        // One `[hallie-mode]` line per turn (design §3.3), beside the
        // general lane's `[hallie-general]`.
        appLog.write(classified.verdict.logLine(
            question: routingQuestion, forced: memory.forcedMode != nil))
        // `var`: the mode gate may switch a tree turn to the catalog when
        // the words ask for media (design §3.4 B, 2026-09-20).
        var turnMode = classified.verdict.mode

        let intent: HallieTurnExecutor.Intent
        let responderHost: String
        /// A mode-gate rewrite's basis note (design §3.4 B); nil otherwise.
        let gateNote: String?
        // Phrasing rides on the fleet the turn used: the demand-started /
        // loopback-routed hosts after a translation, the configured list for
        // a locally-resolved turn.
        var composeHosts = hosts
        switch preTranslation {
        case .answer(let result):
            // Help, capability, small talk, reset, follow-up actions and
            // declines: fixed wording by design; the composer is never asked.
            var response = Response(
                result: result,
                responderHost: localResponder,
                biographyPhoto: nil,
                capturedReferentID: referent.recordID,
                citations: Array(result.citations.prefix(25)),
                pendingClarification: nil,
                playAfterAnswer: false,
                executedIntent: nil)
            // "hi hallie": the greeting may carry the user's own kind word
            // (HallieKindWords). Profiles and the file are read off-main,
            // and only for a greeting.
            if HallieKindWords.isGreeting(result) {
                response.kindWord = await Task.detached(priority: .userInitiated) {
                    HallieKindWords.greetingOffer(
                        result: result,
                        speakers: dependencies.loadSpeakers(),
                        appOwner: dependencies.loadAppOwner(),
                        profiles: dependencies.loadProfiles(),
                        loadBook: dependencies.loadKindWords)
                }.value
            }
            return response

        case .run(let local):
            intent = local
            responderHost = localResponder
            gateNote = nil

        case .translate(let effectiveQuestion, let wantsPlay):
            let effectiveHosts: [String]
            do {
                effectiveHosts = try await dependencies.startLocalBrain(hosts)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Demand-start is an optimization, not the fleet gatekeeper. A
                // local executable/startup failure must still allow an
                // already-up remote host to answer through the established
                // failover path.
                appLog.write("Hallie: local Ollama demand-start failed; trying configured fleet — \(error.localizedDescription)")
                effectiveHosts = hosts
            }
            composeHosts = effectiveHosts
            // Which brain this question goes to, before anything is asked —
            // so a failure below is never a line without a model beside it.
            dependencies.announceTurnBrain(localModel: modelName)
            try Task.checkCancellation()
            // DETERMINISTIC ROUTING. Swift decides whether this turn is
            // general knowledge; the model is only ever handed one of the
            // two lanes, never the choice between them.
            let verdict = try await generalVerdictOffMain(
                question: effectiveQuestion, dependencies: dependencies)
            let interpretation: TurnInterpretation
            // A turn whose verb was peeled into a play intent is an archive
            // request by construction — "play donna at the cape" arrives
            // here as "donna at the cape", stripped of the one word that
            // made it a command. It never goes to the general lane.
            if let kind = verdict.kind, !wantsPlay {
                appLog.write(
                    "[hallie-general] lane=\(kind.rawValue) reason=\(verdict.reason) — “\(effectiveQuestion.prefix(120))”")
                interpretation = TurnInterpretation(
                    value: .conversation(kind), responderHost: localResponder)
            } else {
                interpretation = try await dependencies.interpretTurn(
                    effectiveQuestion, effectiveHosts, modelName)
            }
            try Task.checkCancellation()
            // THE SOCIAL BACKSTOP (2026-09-21): a catalog AST that names
            // nobody and no time, for a sentence addressed to Hallie or a
            // bare reaction with no archive word in it, is conversation —
            // "nice to meet you" is not a transcript search for those
            // words. Decided in Swift after the model's guess, and it
            // skips the archive re-check below: the guard already refused
            // every archive, media, family, date and typed-name cue, and
            // the loose is-this-a-person oracle (which reads "Real" and
            // "Nice" as surnames in a 39k-person tree) is exactly what
            // would send the sentence back to the catalog.
            var interpreted = interpretation.value
            var socialByShape: HallieSocialShapeGuard.Verdict?
            if case .archive(let ast) = interpreted, !wantsPlay,
               let verdict = try await socialShapeVerdictOffMain(
                   question: effectiveQuestion, ast: ast, dependencies: dependencies) {
                appLog.write(verdict.logLine(question: effectiveQuestion, ast: ast))
                socialByShape = verdict
                interpreted = .conversation(verdict.kind)
            }
            try Task.checkCancellation()
            let translatedAST: ArchivistQueryAST
            switch interpreted {
            case .archive(let ast):
                translatedAST = ast
                responderHost = interpretation.responderHost

            case .conversation(let kind):
                var requiresArchive = false
                if socialByShape == nil {
                    requiresArchive = try await conversationRequiresArchiveOffMain(
                        question: effectiveQuestion,
                        kind: kind,
                        dependencies: dependencies)
                }
                try Task.checkCancellation()
                if requiresArchive {
                    // False-social is the dangerous direction. Retry with the
                    // archive-only schema rather than letting free text answer
                    // a private-person or evidence question.
                    let translation = try await dependencies.translateAST(
                        effectiveQuestion, effectiveHosts, modelName)
                    translatedAST = translation.ast
                    responderHost = translation.responderHost
                } else {
                    let social = await dependencies.composeConversation(
                        kind, routingQuestion, history, effectiveHosts, modelName)
                    try Task.checkCancellation()
                    // THE BOUNDARY. A general answer may not assert
                    // anything about Rick's family, his media, or his
                    // archive; one that does is replaced, not edited.
                    let bounded = try await enforceGeneralBoundaryOffMain(
                        social.value, kind: kind, dependencies: dependencies)
                    let result = HallieSocialConversation.result(for: bounded)
                    return Response(
                        result: result,
                        responderHost: bounded.composedByModel
                            ? social.responderHost : localResponder,
                        biographyPhoto: nil,
                        capturedReferentID: referent.recordID,
                        citations: [],
                        pendingClarification: nil,
                        playAfterAnswer: false,
                        executedIntent: nil)
                }
            }
            // THE MODE GATE (design §3.4 B): the AST's family must agree
            // with what the sentence asked. Tree mode never executes a
            // catalog search; catalog mode never opens a biography by
            // accident; unknown keeps the AST as translated.
            switch HallieModeGate.reconcile(
                ast: translatedAST, mode: turnMode, question: effectiveQuestion,
                memory: memory, playAfterAnswer: wantsPlay) {
            case .keep:
                intent = HallieTurnExecutor.Intent(
                    originalQuestion: question, ast: translatedAST, playAfterAnswer: wantsPlay,
                    modeForce: classified.modeForce)
                gateNote = nil
            case .rewrite(let ast, let note):
                appLog.write("[hallie-mode] rewrite: \(note)")
                intent = HallieTurnExecutor.Intent(
                    originalQuestion: question, ast: ast, playAfterAnswer: wantsPlay,
                    modeForce: classified.modeForce)
                gateNote = note
            case .switchToCatalog(let note):
                // The words asked for media: the turn RUNS, in the catalog,
                // and the session follows it there (recordMode).
                appLog.write("[hallie-mode] switched tree→catalog for "
                    + HallieTurnExecutor.description(of: translatedAST))
                turnMode = .catalog
                intent = HallieTurnExecutor.Intent(
                    originalQuestion: question, ast: translatedAST, playAfterAnswer: wantsPlay,
                    modeForce: classified.modeForce)
                gateNote = note
            case .decline(let result):
                appLog.write("[hallie-mode] declined: \(result.queryDescription ?? "")")
                return Response(
                    result: result,
                    responderHost: responderHost,
                    biographyPhoto: nil,
                    capturedReferentID: referent.recordID,
                    citations: [],
                    pendingClarification: nil,
                    playAfterAnswer: false,
                    executedIntent: nil)
            }
        }
        let composition = Composition(
            enabled: composeWithModel,
            hosts: composeHosts,
            modelName: modelName,
            // Factual phrasing gets the current typed plan only. Social
            // history belongs exclusively to composeConversation above; it
            // must never bleed an uncited chat sentence into archive prose.
            history: [])

        let context = try await captureContext(
            ast: intent.ast,
            question: intent.originalQuestion,
            records: records,
            referent: referent,
            mode: turnMode,
            dependencies: dependencies)
        let request = HallieTurnExecutor.Request(intent: intent)
        return try await runOffMain(
            intent: intent,
            responderHost: responderHost,
            capturedReferentID: referent.recordID,
            context: context,
            playAfterAnswer: intent.playAfterAnswer,
            composition: composition,
            dependencies: dependencies) {
                let result = try await dependencies.executeRequest(request, context)
                // A mode-gate rewrite is visible in the basis line.
                guard let gateNote else { return result }
                return result.prefixingBasis(gateNote)
            }
    }

    /// Continue a typed ambiguity with the stable ID offered by the shared
    /// executor. The captured context and original intent remain unchanged;
    /// a second clarification stage is returned the same way as the first.
    static func `continue`(
        pending: PendingClarification,
        selecting candidateID: HallieTurnExecutor.CandidateID,
        history: [HallieGroundedComposer.HistoryTurn]? = nil,
        dependencies: Dependencies = .live
    ) async throws -> Response {
        let composition = history.map {
            Composition(enabled: pending.composition.enabled,
                        hosts: pending.composition.hosts,
                        modelName: pending.composition.modelName,
                        history: $0)
        } ?? pending.composition
        return try await runOffMain(
            intent: pending.clarification.intent,
            responderHost: pending.responderHost,
            capturedReferentID: pending.capturedReferentID,
            context: pending.context,
            playAfterAnswer: pending.clarification.intent.playAfterAnswer,
            composition: composition,
            selectedIdentity: candidateID,
            dependencies: dependencies) {
                try await dependencies.continueTurn(
                    pending.clarification,
                    candidateID,
                    pending.context)
            }
    }

    /// The front door's name oracle reads identity files, so it runs off
    /// the main actor — and the sources are loaded only if a token would
    /// otherwise be rewritten (a clean sentence reads nothing).
    private static func frontDoorOffMain(
        question: String,
        dependencies: Dependencies
    ) async throws -> HallieFrontDoor.Outcome {
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> HallieFrontDoor.Outcome in
            try Task.checkCancellation()
            var loaded: HallieTurnExecutor.Context?
            func sources() -> HallieTurnExecutor.Context {
                if let loaded { return loaded }
                let context = HallieTurnExecutor.Context(
                    profiles: dependencies.loadProfiles(),
                    graph: dependencies.loadGraph(),
                    cyberBrain: dependencies.loadCyberBrain())
                loaded = context
                return context
            }
            return HallieFrontDoor.prepare(question) {
                HallieFrontDoor.isProtectedName($0, context: sources())
            }
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func preTranslationOffMain(
        question: String,
        playAfterAnswer: Bool,
        memory: HallieTurnExecutor.ConversationMemory,
        catalogStats: HallieCatalogStats? = nil,
        selectedRecord: HallieTurnExecutor.SelectedRecord? = nil,
        dependencies: Dependencies
    ) async throws -> HallieTurnExecutor.Classified {
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> HallieTurnExecutor.Classified in
            try Task.checkCancellation()
            // Lazy identity sources: nothing is read from disk unless the
            // resolver asks about a name.
            var loaded: HallieTurnExecutor.Context?
            func sources() -> HallieTurnExecutor.Context {
                if let loaded { return loaded }
                let graph = dependencies.loadGraph()
                let context = HallieTurnExecutor.Context(
                    profiles: dependencies.loadProfiles(),
                    graph: graph,
                    needsRecompile: graph == nil ? dependencies.loadNeedsRecompile() : [],
                    cyberBrain: dependencies.loadCyberBrain(),
                    // Owner binding (2026-08-24 live spot-test): without it
                    // "trace MY maternal line" asks "whose line?" in the app
                    // while the shell answers. Same source as the full path.
                    speakers: dependencies.loadSpeakers())
                loaded = context
                return context
            }
            return HallieTurnExecutor.preTranslationClassified(
                question: question,
                playAfterAnswer: playAfterAnswer,
                memory: memory,
                isKnownPerson: { name in
                    HallieTurnExecutor.isKnownPerson(name, context: sources())
                },
                isInnerCircleName: { name in
                    HallieTurnExecutor.isInnerCircleName(name, context: sources())
                },
                catalogStats: catalogStats,
                rosterAnswer: { scope in
                    HallieTurnExecutor.PeopleTab.rosterAnswer(context: sources(), scope: scope)
                },
                lineageAnswer: { HallieLineageAnswer.answer($0, context: sources()) },
                relationshipsOverview: { HallieRelationshipsOverview.answer($0, context: sources()) },
                researchAnswer: { HallieResearchQuestion.answer($0, context: sources()) },
                selectedRecord: selectedRecord,
                // Exact-name and persona oracles (GH #184 items 4–5); same
                // lazy sources, so nothing is read unless a step asks.
                identity: HallieTurnExecutor.nameIdentity { sources() },
                // A "show me" offer names its tree person by id; a stale
                // id (renamed / recompiled) is refused, never fired.
                isTreePersonID: { sources().graph?.people[$0] != nil })
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func conversationRequiresArchiveOffMain(
        question: String,
        kind: HallieConversationKind,
        dependencies: Dependencies
    ) async throws -> Bool {
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> Bool in
            try Task.checkCancellation()
            let context = HallieTurnExecutor.Context(
                profiles: dependencies.loadProfiles(),
                graph: dependencies.loadGraph(),
                cyberBrain: dependencies.loadCyberBrain())
            return HallieConversationGuard.requiresArchive(
                question,
                kind: kind,
                isKnownPerson: {
                    HallieTurnExecutor.isKnownPerson($0, context: context)
                },
                isInnerCircleName: {
                    HallieTurnExecutor.isInnerCircleName($0, context: context)
                })
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// The social backstop's typed-name test needs the identity oracles;
    /// the sources are loaded lazily and only when the AST is a catalog
    /// shape that names nobody (the cheap test runs first, on the caller).
    private static func socialShapeVerdictOffMain(
        question: String,
        ast: ArchivistQueryAST,
        dependencies: Dependencies
    ) async throws -> HallieSocialShapeGuard.Verdict? {
        guard HallieSocialShapeGuard.isUnanchoredCatalogShape(ast) else { return nil }
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> HallieSocialShapeGuard.Verdict? in
            try Task.checkCancellation()
            var loaded: HallieTurnExecutor.Context?
            func sources() -> HallieTurnExecutor.Context {
                if let loaded { return loaded }
                let context = HallieTurnExecutor.Context(
                    profiles: dependencies.loadProfiles(),
                    graph: dependencies.loadGraph(),
                    cyberBrain: dependencies.loadCyberBrain())
                loaded = context
                return context
            }
            return HallieSocialShapeGuard.verdict(
                question: question, ast: ast,
                isKnownPerson: {
                    HallieTurnExecutor.isKnownPerson($0, context: sources())
                },
                isInnerCircleName: {
                    HallieTurnExecutor.isInnerCircleName($0, context: sources())
                })
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// The family-claim boundary needs the identity oracles, which read
    /// files; keep it off the main actor like its two siblings.
    ///
    /// `Task.detached` here ≈ handing the work to a different thread and
    /// awaiting its future — nothing of the UI actor comes along.
    private static func enforceGeneralBoundaryOffMain(
        _ reply: HallieSocialConversation.Reply,
        kind: HallieConversationKind,
        dependencies: Dependencies
    ) async throws -> HallieSocialConversation.Reply {
        guard reply.composedByModel else { return reply }
        let worker = TaskTreeScope.detached(priority: .userInitiated) {
            () throws -> HallieSocialConversation.Reply in
            try Task.checkCancellation()
            let context = HallieTurnExecutor.Context(
                profiles: dependencies.loadProfiles(),
                graph: dependencies.loadGraph(),
                cyberBrain: dependencies.loadCyberBrain())
            return HallieGeneralAnswerBoundary.enforce(
                reply,
                kind: kind,
                isFamilyName: {
                    HallieTurnExecutor.isFamilyReferenceName($0, context: context)
                },
                log: { appLog.write($0) })
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func generalVerdictOffMain(
        question: String,
        dependencies: Dependencies
    ) async throws -> HallieConversationGuard.GeneralVerdict {
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> HallieConversationGuard.GeneralVerdict in
            try Task.checkCancellation()
            var loaded: HallieTurnExecutor.Context?
            func sources() -> HallieTurnExecutor.Context {
                if let loaded { return loaded }
                let context = HallieTurnExecutor.Context(
                    profiles: dependencies.loadProfiles(),
                    graph: dependencies.loadGraph(),
                    cyberBrain: dependencies.loadCyberBrain())
                loaded = context
                return context
            }
            return HallieConversationGuard.generalVerdict(
                question,
                isKnownPerson: {
                    HallieTurnExecutor.isKnownPerson($0, context: sources())
                },
                isInnerCircleName: {
                    HallieTurnExecutor.isInnerCircleName($0, context: sources())
                })
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    @MainActor
    private static func captureContext(
        ast: ArchivistQueryAST,
        question: String,
        records: [VideoRecord],
        referent: CapturedReferent,
        mode: HallieMode = .unknown,
        dependencies: Dependencies
    ) async throws -> HallieTurnExecutor.Context {
        let selectedDate = referent.temporalDate
        let route = HallieTurnExecutor.route(ast)
        let presenceRecords: [ArchivistPresenceRecordSnapshot]
        let aggregateRecords: [ArchivistAggregateRecordSnapshot]
        var recordScope: HallieTurnExecutor.RecordScope = .noSelection
        switch route {
        case .presence, .cross, .event:
            presenceRecords = await ArchivistPresenceRecordSnapshot.capture(
                records)
            aggregateRecords = []
        case .aggregate:
            // The GH #182 fallback answers an unresolvable anchor that is a
            // person (or a tag-only name) with a PRESENCE search over these;
            // empty, it said "no videos tagged" about a tagged name.
            presenceRecords = await ArchivistPresenceRecordSnapshot.capture(
                records)
            aggregateRecords = await ArchivistAggregateRecordSnapshot.capture(
                records)
        case .record:
            // ONE record: the captured selection dossier, or a named file
            // resolved once here (memoised exact tiers when the model's
            // index came with the referent). No catalog-wide snapshot.
            presenceRecords = []
            aggregateRecords = []
            if case .record(let payload) = ast {
                recordScope = resolveRecordScope(
                    for: payload.reference, question: question, referent: referent, records: records)
            }
        case .temporal, .graph, .followUp, .capability,
             .help, .smalltalk, .conversation, .telling, .reset:
            presenceRecords = []
            aggregateRecords = []
        }
        try Task.checkCancellation()

        // "as a baby" needs a birth year: presence/cross turns that carry an
        // age phrase load the identity sources too; plain ones do not.
        let needsBirthYear = HallieTurnExecutor.needsBirthYearSources(ast)
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> HallieTurnExecutor.Context in
            try Task.checkCancellation()
            let profiles: [HallieTurnExecutor.ProfileSnapshot]?
            let graph: GedcomFamilyGraph?
            var needsRecompile: [URL] = []
            let cyberBrain: CyberBrainIndex?
            switch route {
            case .temporal, .aggregate:
                profiles = dependencies.loadProfiles()
                graph = nil
                cyberBrain = nil
            case .graph:
                profiles = dependencies.loadProfiles()
                graph = dependencies.loadGraph()
                if graph == nil { needsRecompile = dependencies.loadNeedsRecompile() }
                cyberBrain = dependencies.loadCyberBrain()
            case .presence, .cross, .event:
                // People + CyberBrain provide the closed vocabulary for safe
                // spelling recovery ("rick brren" → profile tag "Rick").
                // GEDCOM is larger and remains age-phrase-only here.
                profiles = dependencies.loadProfiles()
                // A photo ask needs the tree too: the portrait / photography
                // floor path resolves the person there (+PhotoAsk).
                graph = needsBirthYear || HallieTurnExecutor.isPhotoAsk(ast)
                    ? dependencies.loadGraph() : nil
                cyberBrain = dependencies.loadCyberBrain()
            case .record, .followUp, .capability, .help, .smalltalk,
                 .conversation, .telling, .reset:
                // A record turn reads ONE record's own fields (captured on
                // the main actor above); no identity source is loaded.
                profiles = []
                graph = nil
                cyberBrain = nil
            }
            // Derivable-but-unconfirmed identities (2026-08-29): an unpinned
            // profile the deriver is CERTAIN about bridges for this turn,
            // and the answer says "(taking Rick as …)". Pinned / stale /
            // colliding pins are untouched — they still fail closed.
            var assumed: [String: String] = [:]
            var bridgedProfiles = profiles
            if route == .graph, let graph, let snapshots = profiles {
                let speakers = dependencies.loadSpeakers()
                let result = TreeIdentityDeriver.assumingCertainPins(
                    snapshots: snapshots, graph: graph,
                    ownerName: speakers.ownerName,
                    ownerFamilySearchID: speakers.ownerFamilySearchID)
                bridgedProfiles = result.snapshots
                assumed = result.assumed
            }
            let context = HallieTurnExecutor.Context(
                presenceRecords: presenceRecords,
                aggregateRecords: aggregateRecords,
                profiles: bridgedProfiles,
                graph: graph,
                needsRecompile: needsRecompile,
                cyberBrain: cyberBrain,
                selectedTemporalDate: selectedDate,
                recordScope: recordScope,
                speakers: dependencies.loadSpeakers(),
                assumedTreeBridges: assumed,
                mode: mode)
            try Task.checkCancellation()
            return context
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// The record scope for one reference: "this video" is the dossier the
    /// chat window captured with the referent (no lookup); a named file is
    /// resolved against the records — through the model's memo when the
    /// referent carries one, else linearly. Once per turn, on the main actor.
    ///
    /// A tie among same-named files is an honest which-one (codex #987),
    /// with ONE exception: when the question itself said "this video" (a
    /// selection noun, `ArchivistRecordQuestion.mentionsSelection`) and the
    /// selected row is one of the tied files, the selection is the answer.
    @MainActor
    private static func resolveRecordScope(
        for reference: ArchivistQueryAST.Record.Reference,
        question: String,
        referent: CapturedReferent,
        records: [VideoRecord]
    ) -> HallieTurnExecutor.RecordScope {
        switch reference {
        case .currentSelection:
            return referent.selectedDossier.map { .resolved($0) } ?? .noSelection
        case .file(let name):
            let preferredID = ArchivistRecordQuestion.mentionsSelection(question) ? referent.recordID : nil
            let resolution: ArchivistRecordReferenceResolver.Resolution
            if let index = referent.recordIndex, let version = referent.recordsVersion {
                resolution = ArchivistRecordReferenceResolver.resolve(
                    file: name, in: records, index: index, version: version, preferredID: preferredID)
            } else {
                resolution = ArchivistRecordReferenceResolver.resolve(
                    file: name, in: records, preferredID: preferredID)
            }
            return HallieTurnExecutor.RecordScope(resolution)
        }
    }

    private static func runOffMain(
        intent: HallieTurnExecutor.Intent,
        responderHost: String,
        capturedReferentID: UUID?,
        context: HallieTurnExecutor.Context,
        playAfterAnswer: Bool,
        composition: Composition,
        selectedIdentity: HallieTurnExecutor.CandidateID? = nil,
        dependencies: Dependencies,
        operation: @escaping @Sendable () async throws
            -> HallieTurnExecutor.Result
    ) async throws -> Response {
        let ast = intent.ast
        let worker = TaskTreeScope.detached(priority: .userInitiated) {
            () async throws -> Response in
            try Task.checkCancellation()
            var result = try await operation()
            try Task.checkCancellation()
            // A turn that needed no translation ("tell me about …") but was
            // PHRASED by a model was recorded as "local (no model)" — the
            // 16:11:30 answer of 2026-11-15 was Cloud Sonnet's. The record
            // names whoever wrote the words.
            var responderHost = responderHost

            // Plan → phrase → verify, only after the deterministic answer is
            // complete and only for composable plans. The composer bounds its
            // own latency and returns the template on any failure, so this
            // await never blocks a ready answer past the budget.
            if composition.enabled {
                let plan = HallieAnswerPlan.derive(from: result)
                if plan.isComposable {
                    let outcome = await dependencies.composeAnswer(
                        plan, composition.history,
                        composition.hosts, composition.modelName)
                    result = result.applying(outcome)
                    responderHost = HallieBrainLog.recordedResponder(
                        turn: responderHost, composedByModel: outcome.composedBy == .model,
                        composer: outcome.responder)
                    appLog.write(HallieBrainLog.phrasedLine(
                        route: HallieTurnExecutor.label(result.route),
                        outcome: HallieTurnExecutor.label(result.outcome),
                        composedBy: outcome.composedBy.rawValue,
                        brain: outcome.brain, note: outcome.note,
                        dropped: outcome.dropped.count))
                    for line in HallieGroundedComposer.droppedLogLines(outcome.dropped, plan: plan) {
                        appLog.write(line)
                    }
                    for line in HallieGroundedComposer.verifyLogLines(outcome, plan: plan) {
                        appLog.write(line)
                    }
                }
            }
            try Task.checkCancellation()

            // Rick's kind word for the biography's subject (HallieKindWords),
            // resolved AFTER composition/verification so the verifier never
            // judges it, and BEFORE the gallery offer so "want to see them
            // all?" stays the last sentence (the anchor is today's prose).
            let kindWord = HallieKindWords.biographyOffer(
                result: result, ast: ast, selected: selectedIdentity,
                profiles: context.profiles, graph: context.graph,
                loadBook: dependencies.loadKindWords)

            let photo: ArchivistBiographyPhoto?
            if result.needsNoChoice,
               case .graph(let payload) = ast,
               payload.operation == .biography,
               let canonicalName = result.catalogPersonName {
                photo = dependencies.resolveBiographyPhoto(canonicalName)
                if photo == nil, result.outcome == .answered {
                    // The turn's own centre (GH #514): `.shared` for the
                    // app's `.live`, a private one for stub dependencies.
                    var assets = dependencies.assetCenter
                        .snapshot().makeStore()
                    if let graph = context.graph {
                        // Identity-aware group folders (2026-08-26): who
                        // "Rick" in RickDonnaBreenFamily is — the owner, by
                        // FamilySearch ID / CyberBrain / People-tab aliases —
                        // never a same-first-name relative. Published so the
                        // lineage and tree cards share the same reading.
                        let directory = FamilyAssetIdentityDirectory(
                            graph: graph, speakers: context.speakers,
                            cyberBrain: context.cyberBrain, profiles: context.profiles)
                        assets.identity = directory
                        dependencies.assetCenter.publishIdentity(directory)
                    }
                    let graphMatches = context.graph?.visiblePeople.filter {
                        $0.name.compare(
                            canonicalName,
                            options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                    } ?? []
                    // One decision for the picture beside a biography
                    // (HallieBiographyPhotoOffer): the family's file, the
                    // folder card, or nothing for someone who predates
                    // photography (Rick 2026-08-26).
                    let decision = HallieBiographyPhotoOffer.decide(
                        canonicalName: canonicalName, graphMatches: graphMatches, assets: assets)
                    if !decision.attachments.isEmpty {
                        result = result.adding(attachments: decision.attachments)
                    }
                    if let note = decision.suppressedNote {
                        appLog.write("[hallie] photo offer suppressed: \(PersonLogName.named(canonicalName, matches: graphMatches)) (\(note))")
                    }
                    if let error = decision.folderError {
                        // Photo presentation is optional.  Preserve the
                        // grounded biography and record why no request card
                        // was offered; never reinterpret the failed write.
                        appLog.write("Hallie: photo request unavailable for "
                            + "\(PersonLogName.named(canonicalName, matches: graphMatches)): \(error)")
                    }
                }
                // "I have 3 photos and 1 document of her in the archive —
                // want to see them all?" (HallieGalleryOffer, 2026-09-10):
                // one sentence and a one-candidate offer whose "yes"
                // resumes the gallery ask. Only for an answered biography
                // about ONE person with two or more files.
                if result.outcome == .answered, result.clarification == nil {
                    let graphMatches = context.graph?.visiblePeople.filter {
                        $0.name.compare(
                            canonicalName,
                            options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                    } ?? []
                    if let subject = HallieGalleryOffer.subject(
                        canonicalName: canonicalName, graphMatches: graphMatches,
                        profiles: context.profiles) {
                        // Same centre the identity above was published into.
                        let assets = dependencies.assetCenter.snapshot().makeStore()
                        let gallery: ArchivistProfileGallery?
                        if case .profile = subject {
                            gallery = HallieTurnExecutor.Dependencies.production
                                .resolveProfileGallery(canonicalName)
                        } else {
                            gallery = nil
                        }
                        result = HallieGalleryOffer.apply(
                            to: result, subject: subject, store: assets,
                            profileGallery: gallery, context: context)
                    }
                }
            } else {
                photo = nil
            }

            let pending = result.clarification.map {
                PendingClarification(
                    clarification: $0,
                    context: context,
                    responderHost: responderHost,
                    capturedReferentID: capturedReferentID,
                    composition: composition)
            }
            var response = Response(
                result: result,
                responderHost: responderHost,
                biographyPhoto: photo,
                capturedReferentID: capturedReferentID,
                citations: Array(result.citations.prefix(25)),
                pendingClarification: pending,
                playAfterAnswer: result.outcome == .answered
                    && result.clarification == nil
                    && playAfterAnswer,
                executedIntent: intent)
            response.kindWord = kindWord
            return response
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
