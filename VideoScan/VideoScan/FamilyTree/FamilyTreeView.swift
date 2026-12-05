import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// Family Tree tab.
///
/// Driven by `FamilyTreeLiveModel`: when a GEDCOM exists in the authorized
/// 40_Family_Tree/GEDCOM directory the canvas shows the real graph (selected
/// person centred, 3 generations up, 2 down). With no
/// .ged the original demo tree stays, behind a banner that says so.
///
/// Photos chosen here (NSOpenPanel / Apple Photos / Adjust) are written as
/// THE choice for the person (`People/<FSID>/chosen-photo.json`, one photo
/// per person shared with the People tab — 2026-08-29) and shown at once
/// through a session override; `FamilyAssetPortrait` reads the store
/// through `PersonPhotoResolver` (choice › bridged profile cover › derived).
/// Nothing here writes to the catalog, POI profiles, Apple Photos, or
/// FamilySearch.
struct FamilyTreeView: View, Equatable {
    // `@StateObject` ≈ the view owns this object for its lifetime (created
    // once, survives re-renders) — unlike `@State` for plain values.
    @StateObject private var model: FamilyTreeLiveModel
    /// The catalog, held WITHOUT observing it (GH #307). As an
    /// `@EnvironmentObject` every one of VideoScanModel's ~90 published
    /// changes (a promote, CatalogSync, an Archive Angel pass, a cache
    /// count) re-ran this body, which rebuilt every card and with it any
    /// open right-click menu — the menu flickered and could not be used.
    /// The tree needs the catalog for two actions (Hallie's ask, the Walk's
    /// console line) and for `catalogSourceRevision`, which the parent
    /// hands in as a value. (C++: a plain pointer, not a registered observer.)
    private let catalogModel: VideoScanModel
    /// `FamilyTreeView.sourceRevision(of:)`, computed by the parent — which
    /// already observes the catalog — so this view re-runs only when the
    /// string itself changes.
    private let catalogSourceRevision: String
    /// Which tree model this view was built around, for `==` (the
    /// StateObject itself must not be read outside a body). nil = the view
    /// owns its own, which lives in the StateObject storage either way.
    private let modelIdentity: ObjectIdentifier?
    @Environment(\.openWindow) private var openWindow
    private let usesInjectedModel: Bool
    @State private var zoom: Double = FamilyTreeZoomMath.default
    /// Pinch bookkeeping: the zoom when the gesture began (the gesture
    /// reports a multiplier relative to its start, not a delta).
    @State private var zoomStart: Double?
    /// Canvas viewport, kept for "Fit" (⌥⌘0) — the fit scale is pure math
    /// on the scene size and this; no layout re-run.
    @State private var canvasViewport: CGSize = .zero
    /// The tree is the primary view (Rick 2026-08-29): the sidebar hides
    /// (⌥⌘S) so a long line fits; the choice is saved explicitly to
    /// `preferences`. `revealedForSearch` is the ⌘F peek while hidden —
    /// it lasts until the search field loses focus and is never saved.
    @State private var isSidebarVisible: Bool
    @State private var sidebarRevealedForSearch = false
    /// Canvas appearance (Donna, 2026-08-30): the tree was pinned dark, so
    /// there was no way to read it under a lamp without burning a lot of
    /// ink to print it either. Saved explicitly to `preferences`, like the
    /// sidebar choice. `systemColorScheme` is consulted only when the
    /// preference is `.system`.
    @State private var appearance: FamilyTreeAppearance
    @Environment(\.colorScheme) private var systemColorScheme
    /// `@FocusState` ≈ a two-way flag for "does this control have keyboard
    /// focus"; setting it true moves the focus.
    @FocusState private var searchFocused: Bool
    private let preferences: UserDefaults
    /// Export line… state: photos on/off (view-local) and the last error.
    @State private var exportIncludesPhotos = true
    @State private var exportError: String?
    @State private var selectedPhotoItem: PhotosPickerItem?
    /// Apple Photos picker, presented from the card's context menu / the
    /// inspector's camera menu (2026-08-28: the photo buttons left the
    /// inspector so its width goes to genealogy). `.photosPicker(isPresented:)`
    /// is the programmatic form of the `PhotosPicker` button.
    @State private var showApplePhotosPicker = false
    /// The Verify report and the Walk Tree sheet share ONE `.sheet(item:)`
    /// (2026-09-27): two `.sheet(isPresented:)` side by side race each
    /// other's dismiss animation (project_chained_sheet_antipattern).
    @State private var toolSheet: FamilyTreeToolSheet?
    /// This view's size, so the Walk Tree sheet can size itself to the
    /// window instead of running off it (Rick 2026-09-27).
    @State private var toolSheetHostSize: CGSize = .zero
    /// The Get Family Tree coordinator is owned by the app-wide center, not
    /// this view, so closing the sheet no longer kills the file watcher
    /// (2026-08-25: a 2 h pull finished into a file nobody was watching).
    /// `@ObservedObject` ≈ observe-but-don't-own; the singleton owns itself.
    @ObservedObject private var pullCenter = FamilySearchPullCenter.shared
    /// People-tab identity banner + "Not right?" sheet (2026-08-29).
    @ObservedObject private var identityCenter = TreeIdentityCenter.shared
    @State private var identityPickTarget: TreeIdentityPickTarget?
    @State private var showPullSheet = false
    /// Archivist Notes draft + last save error (view-local, not persisted).
    @State private var draftNote = ""
    @State private var noteError: String?
    /// Edit… / Remove… / Move to… on one note (2026-09-29). One
    /// `.sheet(item:)`: non-nil = the sheet is up, holding the row as it
    /// was when the menu was opened.
    @State private var noteCorrectionTarget: FamilyTreeNoteCorrectionTarget?
    /// "Said as" editor: the name word being edited, its draft respelling,
    /// and the last save error (view-local).
    @State private var editingPronunciationWord: String?
    @State private var draftSaidAs = ""
    @State private var pronunciationError: String?
    /// Adjust Photo… sheet. `.sheet(item:)` shows it while this is non-nil
    /// (the item-binding form, per the chained-sheet note in memory).
    @State private var adjustSource: FamilyPhotoAdjustSource?
    @State private var adjustError: String?
    /// Research Person… (2026-08-29). `.sheet(item:)` shows the research
    /// pane while this is non-nil; a refusal (living person, demo tree)
    /// goes to the alert instead.
    @State private var researchTarget: ResearchTarget?
    @State private var researchRefusal: String?
    /// Bumped when the Research pane closes, so the Documents panel's
    /// "Research" line re-counts confirmed findings.
    @State private var researchRevision = 0
    /// Add document… (2026-09-20): the person the sheet is for, and the
    /// last add/remove failure shown under the inspector's Documents list.
    @State private var documentAddTarget: FamilyDocumentAddTarget?
    @State private var documentsError: String?
    /// "I found a record…" (GH #230): the person the bring-back sheet is for.
    @State private var foundRecordTarget: RecordFinderFoundTarget?
    /// Refresh from FamilySearch… (2026-09-21). The center owns the refresh
    /// in flight (so closing the tab never kills the watcher); the review
    /// sheet is shown while `refreshReview` is non-nil — `.sheet(item:)`.
    @ObservedObject private var refreshCenter = PersonRefreshCenter.shared
    @State private var refreshReview: PersonRefreshCoordinator?
    /// The refresh whose review sheet already opened by itself once, so a
    /// Cancel on the sheet is not answered by the sheet reopening.
    @State private var autoPresentedRefreshID: UUID?

    // Cross-tab navigation. Both tabs share state via @AppStorage so a
    // right-click in either place can drop the other a hint.
    @AppStorage("selectedTab") private var selectedTab: Int = 0
    @AppStorage("ftHighlightedPersonName") private var incomingHighlight: String = ""
    @AppStorage("ftHighlightedPersonID") private var incomingPersonID: String = ""
    /// Hallie's "Open in Family Tree: the Breens" offer drops a surname here;
    /// it becomes the sidebar search text and is cleared once applied.
    @AppStorage("ftIncomingSearchText") private var incomingSearchText: String = ""
    /// Hallie's "Get Family Tree…" chip: a fresh token per request so the
    /// same ask twice presents the sheet twice.
    @AppStorage("ftGetFamilyTreeRequest") private var getFamilyTreeRequest: String = ""
    @AppStorage(HallieTurnExecutor.Speakers.ownerDefaultsKey)
    private var ownerSetting = HallieTurnExecutor.Speakers.defaultOwnerName
    @AppStorage(HallieTurnExecutor.Speakers.archivistNameDefaultsKey)
    private var archivistSetting = HallieTurnExecutor.Speakers.defaultArchivistName
    @AppStorage(HallieTurnExecutor.Speakers.archivistPersonNameDefaultsKey)
    private var archivistPersonSetting = ""
    @AppStorage(HallieTurnExecutor.Speakers.ownerFamilySearchIDDefaultsKey)
    private var ownerPinSetting = ""

    init(model: FamilyTreeLiveModel? = nil, catalog: VideoScanModel, preferences: UserDefaults = .standard) {
        usesInjectedModel = model != nil
        _model = StateObject(wrappedValue: model ?? FamilyTreeLiveModel())
        modelIdentity = model.map(ObjectIdentifier.init)
        catalogModel = catalog
        catalogSourceRevision = "injected"   // unused: the injected seam never reloads
        self.preferences = preferences
        _isSidebarVisible = State(initialValue: FamilyTreeSidebarPreference.load(from: preferences))
        _appearance = State(initialValue: FamilyTreeAppearancePreference.load(from: preferences))
    }

    /// Production: the model is owned by ContentView and outlives this
    /// view, so switching tabs and back keeps the loaded tree (no demo
    /// flash, no reload). Unlike `init(model:)` — the test seam — this
    /// model is still configured from the production source and reloads
    /// when the source revision changes.
    /// Test sensor: which initialiser built this view.
    var usesInjectedModelForTesting: Bool { usesInjectedModel }

    init(sharedModel: FamilyTreeLiveModel, catalog: VideoScanModel, sourceRevision: String,
         preferences: UserDefaults = .standard) {
        usesInjectedModel = false
        _model = StateObject(wrappedValue: sharedModel)
        modelIdentity = ObjectIdentifier(sharedModel)
        catalogModel = catalog
        catalogSourceRevision = sourceRevision
        self.preferences = preferences
        // `State(initialValue:)` ≈ member initializer for @State storage;
        // it is read once when the view is first created.
        _isSidebarVisible = State(initialValue: FamilyTreeSidebarPreference.load(from: preferences))
        _appearance = State(initialValue: FamilyTreeAppearancePreference.load(from: preferences))
    }

    /// GH #307: ContentView observes the catalog and rebuilds this view's
    /// inputs on every catalog change. SwiftUI's own field-by-field diff
    /// cannot prove this view unchanged (its property wrappers carry
    /// closures), so without this it re-ran the whole tree — every card,
    /// every open right-click menu — measured as one rebuild of every card
    /// per catalog publish (FamilyTreeCardInvalidationSensorTests). With `.equatable()` at the call site, a parent
    /// pass with the same inputs is skipped; the view's own state
    /// (`model`, the centers, `@State`) still updates it as before.
    /// (C++: an operator== the framework calls to skip a redraw.)
    static func == (lhs: FamilyTreeView, rhs: FamilyTreeView) -> Bool {
        lhs.modelIdentity == rhs.modelIdentity
            && lhs.catalogModel === rhs.catalogModel
            && lhs.catalogSourceRevision == rhs.catalogSourceRevision
            && lhs.usesInjectedModel == rhs.usesInjectedModel
            && lhs.preferences === rhs.preferences
    }

    /// Every surface in this view reads from here. Resolving once per body
    /// pass keeps "which grey is this?" in one place instead of nine.
    private var palette: FamilyTreePalette {
        FamilyTreePalette.palette(for: effectiveScheme)
    }

    private var effectiveScheme: FamilyTreeEffectiveScheme {
        FamilyTreeAppearancePreference.resolve(appearance,
                                               systemIsDark: systemColorScheme == .dark)
    }

    /// The banner stack above the split view. Pulled out of `body`
    /// because the compiler gave up type-checking the combined VStack
    /// expression under the nightly analysis flags ("unable to type-check
    /// this expression in reasonable time", GH #171, 2026-09-08). Pure
    /// extraction: same views, same order, same modifiers.
    @ViewBuilder
    private var statusBanners: some View {
        if !model.needsRecompile.isEmpty {
            // codex #826: the demo tree is on screen only because the
            // loader refused to demote N pulls to one file — say that,
            // not "no GEDCOM found".
            EmptyView()
        } else if case .loaded(live: false) = model.loadState {
            demoBanner
        } else if model.loadState == .unavailable {
            unavailableBanner
        }
        if let readOnly = model.readOnlyBanner {
            readOnlyBanner(readOnly)
        }
        if let phase = model.loadPhase, model.loadState == .loading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(phase).font(.system(size: 12))
                Spacer()
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        if !model.needsRecompile.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                if ViewerModeCenter.shared.isViewer {
                    // Remote viewer (Phase 1): the tree is compiled on the
                    // master; this build cannot read that generation. No
                    // Recompile here — the fix is on the master, then a sync.
                    Text(FamilyTreeViewerBanner.compiledElsewhereText())
                        .font(.system(size: 12))
                    Spacer()
                } else if model.isRecompiling {
                    // 2026-09-03: while the compile runs the banner used
                    // to keep saying "none compiled" beside a greyed-out
                    // button, which is what "pressing Recompile does
                    // nothing" looked like. It takes ~30 s on the real
                    // pulls; say so, and show a spinner.
                    ProgressView().controlSize(.small)
                    Text("Recompiling \(model.needsRecompile.count) pulls — about half a minute. Leave the app open.")
                        .font(.system(size: 12))
                    Spacer()
                } else {
                    Text("\(model.needsRecompile.count) pulls on disk, none compiled — the compiled tree was built by an older version.")
                        .font(.system(size: 12))
                    Spacer()
                    Button("Recompile") { Task { await model.recompile() } }
                        .disabled(model.isRecompiling)
                }
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.10))
        }
        if let warning = model.loadWarning {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(warning).font(.system(size: 12))
                Spacer()
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.10))
        }
    }

    /// Refresh from FamilySearch… — the non-blocking strip for the refresh
    /// in flight, and the last Undo's sentence. Separate from
    /// `statusBanners` so neither expression outgrows the type checker.
    @ViewBuilder
    private var personRefreshBanners: some View {
        if let refresh = refreshCenter.coordinator, refresh.phase != .idle {
            PersonRefreshBanner(
                coordinator: refresh,
                onReview: { refreshReview = refresh },
                onCancel: { refreshCenter.cancel() },
                onUndo: {
                    let target = refresh.target
                    refreshCenter.dismiss()
                    undoPersonRefresh(target)
                },
                onDismiss: { refreshCenter.dismiss() })
        }
        if let notice = refreshCenter.notice {
            HStack(spacing: 8) {
                Image(systemName: "arrow.uturn.backward.circle")
                Text(notice).font(.system(size: 12))
                Spacer()
                Button("Dismiss") { refreshCenter.notice = nil }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.08))
        }
    }

    /// Right-click → Refresh from FamilySearch…: hand the person to the
    /// center, which writes the Terminal script and starts watching.
    private func startPersonRefresh(for personID: String) {
        guard model.isEnabled(.personRefresh) else { return }
        guard let target = model.personRefreshTarget(for: personID) else { return }
        let model = self.model
        autoPresentedRefreshID = nil
        let authority = model.writeAuthority
        refreshCenter.begin(target: target, installedFacts: {
            model.personFacts(familySearchID: target.familySearchID)
        }, writeMode: { authority.mode })
    }

    private func undoPersonRefresh(_ target: PersonRefreshCoordinator.Target) {
        guard model.isEnabled(.personRefresh) else { return }
        // Undo's overlay write runs off the main actor; reload only after it lands.
        Task {
            _ = await refreshCenter.undoLast(familySearchID: target.familySearchID, personName: target.personName)
            await model.reloadAfterPersonRefresh(selecting: target.personID)
        }
    }

    /// The review sheet opens by itself ONCE when the file has been read —
    /// after the work, never over it.
    private func autoPresentRefreshReview() {
        guard let refresh = refreshCenter.coordinator, case .ready = refresh.phase,
              refreshReview == nil, autoPresentedRefreshID != refresh.id else { return }
        autoPresentedRefreshID = refresh.id
        refreshReview = refresh
    }

    @ViewBuilder
    private func refreshReviewSheet(_ refresh: PersonRefreshCoordinator) -> some View {
        if case .ready(let diff) = refresh.phase {
            PersonRefreshReviewSheet(
                coordinator: refresh, diff: diff,
                previousRefresh: refreshCenter.summary(for: refresh.target.familySearchID),
                onApplied: {
                    refreshReview = nil
                    refreshCenter.noteApplied()
                    let personID = refresh.target.personID
                    Task { await model.reloadAfterPersonRefresh(selecting: personID) }
                },
                onClose: { refreshReview = nil })
        } else {
            // The phase moved on (applied / cancelled) while the sheet was
            // up; nothing left to review.
            Button("Close") { refreshReview = nil }
                .padding(20)
        }
    }

    /// Sidebar · canvas · inspector, with the sidebar slide.
    private var splitContent: some View {
        HSplitView {
            // Hidden sidebar = the canvas takes its width. HSplitView
            // is not a NavigationSplitView, so this is a plain
            // conditional child with a slide transition.
            if isSidebarVisible || sidebarRevealedForSearch {
                sidebar
                    .frame(minWidth: 220, idealWidth: 250, maxWidth: 310)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            treeCanvas
                .frame(minWidth: 620)

            inspector
                .frame(minWidth: 300, idealWidth: 340, maxWidth: 420)
        }
        .animation(.easeInOut(duration: 0.2), value: isSidebarVisible)
        .animation(.easeInOut(duration: 0.2), value: sidebarRevealedForSearch)
    }

    var body: some View {
        // Three stages instead of one 14-modifier chain: under the nightly
        // analysis flags the compiler gave up type-checking the single
        // expression ("unable to type-check this expression in reasonable
        // time", GH #171). Same modifiers, same order.
        withLifecycle(withSheets(withChrome(rootStack)))
    }

    private var rootStack: some View {
        VStack(spacing: 0) {
            statusBanners
            personRefreshBanners
            splitContent
        }
    }

    /// Stage 1: shortcut carriers, search-focus peek.
    private func withChrome<V: View>(_ view: V) -> some View {
        view
            // Shortcut carriers: zero-size, invisible buttons whose only job is
            // the key equivalent (the visible toolbar buttons live inside the
            // canvas header, which is rebuilt in chain mode). ⌘0 is taken
            // app-wide by Window › Main Window, so Fit is ⌥⌘0.
            .background {
                Group {
                    Button("") { toggleSidebar() }
                        .keyboardShortcut("s", modifiers: [.command, .option])
                    Button("") { revealSearch() }
                        .keyboardShortcut("f", modifiers: [.command])
                    Button("") { zoom = FamilyTreeZoomMath.zoomIn(zoom) }
                        .keyboardShortcut("=", modifiers: [.command])
                    Button("") { zoom = FamilyTreeZoomMath.zoomIn(zoom) }
                        .keyboardShortcut("+", modifiers: [.command])
                    Button("") { zoom = FamilyTreeZoomMath.zoomOut(zoom) }
                        .keyboardShortcut("-", modifiers: [.command])
                    Button("") { fitToViewport() }
                        .keyboardShortcut("0", modifiers: [.command, .option])
                }
                .buttonStyle(.plain)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
            .onChange(of: searchFocused) { _, focused in
                // The ⌘F peek ends when focus leaves the field.
                if !focused, sidebarRevealedForSearch { sidebarRevealedForSearch = false }
            }
            .alert("Export failed", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } })) {
                Button("OK", role: .cancel) { exportError = nil }
            } message: {
                Text(exportError ?? "")
            }
    }

    @ViewBuilder private func toolSheetView(_ sheet: FamilyTreeToolSheet) -> some View {
        switch sheet {
        case .verify:
            if let report = model.verification {
                FamilyTreeVerifyReportView(report: report) { personID in
                    model.select(personID)
                    toolSheet = nil
                }
            }
        case .walk(let start):
            // "Walk Tree…" (2026-09-27): one sheet with its own stages. A
            // `start` (a card's right-click) skips setup and walks at once.
            FamilyTreeWalkSheet(model: model, hostSize: toolSheetHostSize, start: start) {
                toolSheet = nil
            }
        }
    }

    /// The one way into the Walk Tree sheet — the toolbar (nil = setup) and
    /// a card's right-click (walk from that person at once).
    private func presentWalk(_ start: FamilyTreeWalkStart?) {
        FamilyTreeWalkCenter.shared.consoleLog = { [weak catalogModel] line in catalogModel?.log(line) }
        toolSheet = .walk(start)
    }

    /// Stage 2: window background, colour scheme, every sheet and alert.
    private func withSheets<V: View>(_ view: V) -> some View {
        view
            .background(palette.window)
            .preferredColorScheme(effectiveScheme == .dark ? .dark : .light)
            .onChange(of: selectedPhotoItem) { _, item in
                importApplePhoto(item)
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { toolSheetHostSize = $0 }
            .sheet(item: $toolSheet) { sheet in toolSheetView(sheet) }
            .photosPicker(isPresented: $showApplePhotosPicker,
                          selection: $selectedPhotoItem, matching: .images)
            .sheet(item: $adjustSource) { source in
                FamilyPhotoAdjustSheet(
                    source: source,
                    onSaved: { cropped, url in
                        // The crop wins on the card immediately (session
                        // override) and on relaunch (recorded as THE choice).
                        model.setPhotoOverride(cropped, for: source.personID)
                        appLog.write("Family Tree: saved card photo \(url.lastPathComponent) for \(source.assetPerson.logName)")
                        do {
                            try FamilyPhotoAdjustSheet.recordChoice(url, source: source)
                            model.notePhotoChoiceWritten()
                            adjustError = nil
                        } catch {
                            adjustError = "Crop saved, but not recorded as the chosen photo: \(error.localizedDescription)"
                        }
                        adjustSource = nil
                    },
                    onCancel: { adjustSource = nil })
            }
            .sheet(item: $researchTarget) { target in
                ResearchPersonSheet(
                    model: ResearchPersonModel(
                        subject: target.subject,
                        // People/<FSID>/research/ under the family assets root.
                        store: ResearchStore(
                            peopleRoot: FamilyAssetConfigurationCenter.shared.snapshot().makeStore().peopleDirectory),
                        fetcher: URLSessionResearchFetcher(),
                        speakerName: model.noteAuthor,
                        record: { try model.recordTestimony($0) }),
                    onClose: {
                        researchTarget = nil
                        researchRevision &+= 1
                    })
            }
            .alert("Can't research this person", isPresented: Binding(
                get: { researchRefusal != nil },
                set: { if !$0 { researchRefusal = nil } })) {
                Button("OK", role: .cancel) { researchRefusal = nil }
            } message: {
                Text(researchRefusal ?? "")
            }
            .sheet(item: $documentAddTarget) { target in documentAddSheet(target) }
            .sheet(item: $foundRecordTarget) { target in foundRecordSheet(target) }
            .sheet(item: $noteCorrectionTarget) { target in
                FamilyTreeNoteCorrectionSheet(model: model, target: target) {
                    noteCorrectionTarget = nil
                }
            }
            .sheet(item: $refreshReview) { refresh in refreshReviewSheet(refresh) }
            .sheet(item: $identityPickTarget) { target in
                TreeIdentityPickerSheet(target: target, center: identityCenter,
                                        profiles: POIProfile.cachedSnapshot(),
                                        onPinned: { candidate in
                                            identityPickTarget = nil
                                            identityCenter.showBanner(.pinned, profileName: target.profile.name,
                                                                      candidate: candidate)
                                            _ = model.focus(onID: candidate.personID)
                                        },
                                        onDismiss: { identityPickTarget = nil })
            }
            .sheet(isPresented: $showPullSheet, onDismiss: { pullCenter.dismissIfSettled() }) {
                // The coordinator is created in presentGetFamilyTree() before the
                // flag flips, so this `if let` only guards the impossible case.
                if let coordinator = pullCenter.coordinator {
                    FamilySearchPullSheet(
                        coordinator: coordinator,
                        onInstalled: { _ in Task { await model.loadFromDisk() } },
                        onForget: {
                            showPullSheet = false
                            pullCenter.forget()
                        })
                }
            }
    }

    /// Stage 3: the appearance task and the incoming-highlight observers.
    private func withLifecycle<V: View>(_ view: V) -> some View {
        view
            .task(id: [sourceRevision, ownerSetting, archivistSetting,
                       archivistPersonSetting, ownerPinSetting]) {
                let revision = sourceRevision
                await model.prepareForAppearance(
                    revision: revision,
                    source: usesInjectedModel ? nil : FamilyAssetConfigurationCenter.shared.snapshot())
                guard !Task.isCancelled else { return }
                handleIncomingHighlight()
            }
            .onChange(of: incomingHighlight) { _, _ in handleIncomingHighlight() }
            .onChange(of: incomingPersonID) { _, _ in handleIncomingHighlight() }
            .onChange(of: incomingSearchText) { _, _ in handleIncomingHighlight() }
            .onChange(of: model.loadState) { _, _ in handleIncomingHighlight() }
            .onChange(of: refreshCenter.revision) { _, _ in autoPresentRefreshReview() }
            .onChange(of: getFamilyTreeRequest) { _, token in
                guard !token.isEmpty else { return }
                getFamilyTreeRequest = ""
                presentGetFamilyTree()
            }
    }


    /// If the People tab (or Hallie) dropped a name into AppStorage, find the
    /// matching person on this tree, select them, and clear the hint so it
    /// doesn't fire again next time. A dropped surname becomes the sidebar
    /// search text and selects the first person carrying it.
    private func handleIncomingHighlight() {
        // Wait for the graph: a hint that arrives before the load finishes
        // is picked up again by the loadState onChange.
        guard case .loaded = model.loadState else { return }
        if !incomingPersonID.isEmpty {
            if !model.focus(onID: incomingPersonID) {
                // GEDCOM pointers are file-local. Never guess by display name
                // if an action's exact pointer is absent after a new export —
                // but say so, don't leave the default person on screen.
                model.reportMissingRecord(id: incomingPersonID,
                                          displayName: incomingHighlight)
            }
            incomingPersonID = ""
            incomingHighlight = ""
            return
        }
        if !incomingSearchText.isEmpty {
            let text = incomingSearchText.trimmingCharacters(in: .whitespaces)
            model.searchText = text
            model.focus(onName: text, profiles: POIProfile.cachedSnapshot())
            incomingSearchText = ""
        }
        guard !incomingHighlight.isEmpty else { return }
        // People-tab names are profile names ("Rick"); the profiles carry
        // the aliases that bridge them to the tree ("Richard Breen"). The
        // snapshot is a read-only cache — listAll() can run a legacy
        // migration (photo copies) and this runs on the main actor.
        model.focus(onName: incomingHighlight, profiles: POIProfile.cachedSnapshot())
        incomingHighlight = ""
    }

    /// Build (or re-surface) the coordinator against whatever GEDCOM
    /// directory this session resolved (archive when one is designated,
    /// Application Support when not) so a downloaded tree always lands where
    /// the tab reads from. A pull already in flight comes back as the SAME
    /// coordinator — the sheet reopens onto it.
    private func presentGetFamilyTree() {
        guard model.isEnabled(.familySearchPull) else { return }
        let authority = model.writeAuthority
        pullCenter.begin(gedcomDirectory: model.originalsDirectory, writeMode: { authority.mode })
        showPullSheet = true
    }

    // MARK: Banner

    private var demoBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.yellow)
            Text("Demo tree — add a GEDCOM file to the 40_Family_Tree/GEDCOM folder")
                .font(.system(size: 12))
                .lineLimit(1)
            Spacer()
            // The badge performs the fix: the fastest way out of the demo
            // tree is to go and fetch a real one.
            Button {
                presentGetFamilyTree()
            } label: {
                Label("Get Family Tree", systemImage: "arrow.down.circle")
            }
            .controlSize(.small)
            Button("Reveal folder") {
                model.revealOriginalsFolder()
            }
            .controlSize(.small)
            Button {
                Task { await model.loadFromDisk() }
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.yellow.opacity(0.10))
    }

    private var unavailableBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .foregroundStyle(.orange)
            Text(model.unavailableReason
                 ?? "Family Tree is unavailable until the designated Master Archive is connected and its identity is verified.")
                .font(.system(size: 12))
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    /// The read-only state (DECISIONS 2026-11-01): the tree is shown, every
    /// writer is off. Same orange style as the refusal banner; the text is
    /// the model's (`readOnlyBanner`), never composed here.
    private func readOnlyBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 12))
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
        .accessibilityIdentifier("ft.readOnlyBanner")
    }

    private var sourceRevision: String {
        usesInjectedModel ? "injected" : catalogSourceRevision
    }

    /// Where the tree's files come from, as one comparable string: archive
    /// root, online, identity, read-only. A change reloads the tree. The
    /// parent computes it on each of its own passes and passes it in, so
    /// a catalog change that leaves these four alone never reaches the
    /// tree (GH #307).
    static func sourceRevision(of catalog: VideoScanModel) -> String {
        [
            catalog.masterArchiveRootPath ?? "fallback",
            catalog.isMasterArchiveOnline ? "online" : "offline",
            catalog.masterArchiveIdentityMismatch ?? "identity-ok",
            catalog.isReadOnly ? "readonly" : "readwrite",
        ].joined(separator: "|")
    }

    // MARK: Identity banner (People-tab focus)

    /// Three lines (2026-08-29 layout fix — the one-row form elided the
    /// FSID and crowded the controls at a 560 px sidebar):
    ///   1. "Rick is Richard Harding Breen Jr (b. 1959)" — wraps, never elides
    ///   2. the FamilySearch ID, monospaced, with a copy button — never elided
    ///   3. trailing controls: [OK / Undo] · Not right? · ⊗
    /// Semantic fonts (.callout / .caption) follow the system text size.
    private func identityBanner(_ banner: TreeIdentityCenter.Banner) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: banner.kind == .using ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                Text(banner.headline)
                    .font(.callout)
                    // `.fixedSize(horizontal: false, vertical: true)` ≈ "take
                    // the width you're given, grow as tall as you need" — the
                    // SwiftUI way to say "wrap instead of truncate".
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ft.identityBanner.headline")
            }
            HStack(spacing: 6) {
                Text(banner.candidate.code)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    // The identifier is the one thing that must never be
                    // cut short; it is short enough to always fit at 400 px.
                    .fixedSize()
                    .accessibilityIdentifier("ft.identityBanner.code")
                Button {
                    copyToPasteboard(banner.candidate.code)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy \(banner.candidate.code)")
                .accessibilityLabel("Copy FamilySearch ID")
                .accessibilityIdentifier("ft.identityBanner.copy")
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if banner.kind == .using {
                    Button("OK") { identityCenter.dismissBanner() }
                        .controlSize(.small)
                    Button("Undo") { undoIdentityPin(banner) }
                        .controlSize(.small)
                }
                Button("Not right?") { changeIdentityPin(banner) }
                    .buttonStyle(.link)
                    .controlSize(.small)
                    .accessibilityIdentifier("ft.identityBanner.notRight")
                Button {
                    identityCenter.dismissBanner()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ft.identityBanner")
    }

    private func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func profileNamed(_ name: String) -> POIProfile? {
        POIProfile.cachedSnapshot().first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func undoIdentityPin(_ banner: TreeIdentityCenter.Banner) {
        guard model.isEnabled(.identityPin) else { return }
        guard let profile = profileNamed(banner.profileName) else { return }
        identityCenter.unpin(profile)
        identityCenter.dismissBanner()
    }

    private func changeIdentityPin(_ banner: TreeIdentityCenter.Banner) {
        guard model.isEnabled(.identityPin) else { return }
        guard let profile = profileNamed(banner.profileName) else { return }
        identityPickTarget = TreeIdentityPickTarget(
            profile: profile, candidates: [banner.candidate], mode: .changePin, current: banner.candidate)
    }

    // MARK: Sidebar

    /// "Verify Tree" beside Get Tree (Rick, 2026-08-30), with a red count
    /// of entries needing review.
    ///
    /// Only shown for a live tree: there is nothing to verify about the
    /// demo data, and a badge on a fake tree would be noise. The count is
    /// findings a HUMAN must judge — errors and reviews — not the
    /// informational ones, because a badge you cannot act on is a badge you
    /// learn to ignore.
    @ViewBuilder private var verifyRow: some View {
        if model.isLive {
            HStack(spacing: 8) {
                Button {
                    Task { await model.verifyTree() }
                } label: {
                    Label(model.isVerifying ? "Verifying…" : "Verify Tree",
                          systemImage: "checkmark.shield")
                }
                .controlSize(.small)
                .disabled(model.isVerifying)

                Button {
                    presentWalk(nil)
                } label: {
                    Label("Walk Tree…", systemImage: "figure.walk.circle")
                }
                .controlSize(.small)
                .help("Decorate everyone (line, generations, age at death, birth region) and run the consistency checks")
                .accessibilityIdentifier("ft.walkTree")

                if let report = model.verification {
                    if report.needingReview > 0 {
                        Button {
                            toolSheet = .verify
                        } label: {
                            Text("\(report.needingReview)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.red))
                        }
                        .buttonStyle(.plain)
                        .help("\(report.needingReview) entries need review — click to read them")
                    } else {
                        Label("Clean", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                }
                Spacer()
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Label("Family Tree", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.title2.weight(.semibold))
                    // "Show me some memories…" (2026-10-01; GH #236): the AI
                    // sparkle beside the title. Inert until clicked; the card
                    // gathers off the main actor (FamilyTreeMemoriesButton).
                    FamilyTreeMemoriesButton(model: model)
                    Spacer()
                }
                // Rick 2026-10-30: the export date of each GEDCOM pull the
                // tree uses, directly under the title, above the photo. Two
                // quiet caption lines; ingest date and file names in the
                // tooltip. Computed once per load, never here.
                FamilyTreePullDatesView(pullDates: model.pullDates)
            }
            // The two people who joined the trees, framed under the title
            // at sidebar width. Per-user; see CouplePortrait.swift.
            CouplePortraitView(placement: .familyTree, height: 240)
                .frame(maxWidth: .infinity)
            // Person of the Day (2026-10-01): one ancestor a day, chosen in
            // Core off the main actor; click focuses them in the tree. Draws
            // nothing until the day's pick is made (a few seconds after the
            // tree loads) and nothing on the demo tree.
            PersonOfTheDayCard(model: model)
            // Full-width button on its own row; turns into a live status
            // (spinner / ready / problem) while a download is in flight.
            FamilySearchPullButtonRow(status: pullCenter.status) {
                presentGetFamilyTree()
            }

            verifyRow

            Picker("People shown", selection: $model.showsBookmarkedPeopleOnly) {
                Text("All people").tag(false)
                Text(model.bookmarkListIsAvailable
                     ? "Bookmarks (\(model.bookmarkedPeopleCount))" : "Bookmarks").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("ft.peopleScope")

            TextField("Search names or a FamilySearch ID (ABCD-123)", text: $model.searchText)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                // Return picks the first match; ↑/↓ walk the list without
                // leaving the field. `.onKeyPress` returning `.handled` ≈
                // "consumed, don't pass to the next responder".
                .onSubmit { model.selectFirstFiltered() }
                .onKeyPress(.upArrow) { model.selectPrevious(); return .handled }
                .onKeyPress(.downArrow) { model.selectNext(); return .handled }
            // Honest miss for "Show X in Family Tree" / Hallie hints: the
            // name is already in the field above; say so instead of leaving
            // the default person looking like the answer.
            if let notice = model.focusMissNotice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("ft.focusMissNotice")
            }
            // Identity line after a People-tab focus: who this profile IS
            // on the tree, with the way out if the computer got it wrong.
            if let banner = identityCenter.banner, banner.candidate.personID == model.selectedID {
                identityBanner(banner)
            }

            Divider()

            // The search loosened up (fuzzy fallback): say so above the
            // list so nobody takes a close match for an exact one.
            if let caption = model.searchCaption {
                Text(caption)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("ft.searchCaption")
            }

            // `ScrollViewReader` ≈ a handle that lets code scroll to a row by
            // id; the ids are the ForEach ids (person.id).
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        if model.showsBookmarkedPeopleOnly && model.bookmarkListIsAvailable
                            && model.filteredPeople.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(model.bookmarkedPeopleCount == 0
                                     ? "No bookmarks in this tree" : "No matching bookmarks")
                                    .font(.headline)
                                Text(model.bookmarkedPeopleCount == 0
                                     ? "Right-click a person’s tree card and choose Bookmark to find them here later."
                                     : "Try another name or clear the search to see all bookmarked people.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("ft.bookmarksEmptyState")
                        }
                        ForEach(model.filteredPeople) { person in
                            Button {
                                model.select(person.id)
                            } label: {
                                FamilyTreeSidebarRow(
                                    person: person,
                                    isSelected: model.selectedID == person.id
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                // `.focusable()` lets the list itself take keyboard focus
                // (click it, then use the arrows). Focus ring is hidden so
                // the dark sidebar doesn't grow a blue border.
                .focusable()
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { model.selectPrevious(); return .handled }
                .onKeyPress(.downArrow) { model.selectNext(); return .handled }
                // Keep the selected row visible whether the change came from
                // a keypress, a card click, or the People tab.
                .onChange(of: model.selectedID) { _, id in
                    guard let id, model.selectedFilteredIndex != nil else { return }
                    proxy.scrollTo(id, anchor: .center)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                statRow("People", "\(model.peopleCount)")
                statRow("Showing", "\(model.filteredPeople.count)")
                statRow("Source", model.isLive ? "GEDCOM" : "Demo")
            }
            .font(.system(size: 12))
        }
        .padding(14)
        .background(palette.panel)
    }

    // MARK: Canvas

    private var canvasTitle: String {
        if model.isLive {
            if let name = model.selectedPerson?.name {
                return "\(name) — 3 generations up, 2 down"
            }
            return "Family tree"
        }
        return "Breen / Hudson media tree (demo)"
    }

    private var treeCanvas: some View {
        // Floating glass toolbar (Liquid Glass refresh, Rick 2026-10-04): no
        // bar — the controls float over the canvas and the tree scrolls
        // UNDER them, so the glass refracts real content. The canvas gets a
        // top content margin so it starts below the controls.
        ZStack(alignment: .top) {
            canvasContent
                .contentMargins(.top, Self.floatingToolbarInset, for: .scrollContent)
            VSGlassContainer(spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    toggleSidebar()
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .vsGlassButtonStyle()
                .help(isSidebarVisible ? "Hide the sidebar (⌥⌘S)" : "Show the sidebar (⌥⌘S)")
                .accessibilityIdentifier("ft.toggleSidebar")
                Text(model.lineChain?.title ?? canvasTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .vsGlassCapsule()
                Spacer()
                if let chain = model.lineChain {
                    Button {
                        zoom = FamilyTreeZoomMath.fitWidthScale(
                            content: FamilyTreeLineChainMetrics.contentSize(cardCount: chain.cards.count),
                            viewport: canvasViewport)
                    } label: {
                        Label("Fit line", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .vsGlassButtonStyle()
                    .help("Scale the line to the canvas width (⌥⌘0)")
                    Menu {
                        Button("Export as PDF…") { exportLine(format: .pdf) }
                        Button("Export as PNG (2×)…") { exportLine(format: .png) }
                        Divider()
                        Button("Print line…") {
                            do { try FamilyTreeLineExporter.printLine(exportSpec(chain)) }
                            catch { exportError = error.localizedDescription }
                        }
                        Divider()
                        Toggle("Include photos", isOn: $exportIncludesPhotos)
                    } label: {
                        Label("Export line", systemImage: "square.and.arrow.up")
                    }
                    .menuStyle(.button)
                    .vsGlassButtonStyle()
                    .fixedSize()
                    .help("Save or print this line as a strip: names, years, places, photos")
                    .accessibilityIdentifier("ft.exportLine")
                    Button {
                        model.showFullTree()
                    } label: {
                        Label("Show full tree", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .vsGlassButtonStyle()
                } else {
                    if model.isLive {
                        // Back to the first root (Rick) after wandering up
                        // the tree (2026-08-28).
                        Button {
                            model.focusHome()
                            zoom = FamilyTreeZoomMath.default
                        } label: {
                            Label("Home", systemImage: "house")
                        }
                        .vsGlassButtonStyle()
                        .help("Focus the tree's root person")
                    }
                    Button {
                        if !model.isLive { model.select(FamilyTreeDemoData.rootID) }
                        zoom = FamilyTreeZoomMath.default
                    } label: {
                        Label("Center", systemImage: "scope")
                    }
                    .vsGlassButtonStyle()
                    Button {
                        fitToViewport()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .vsGlassButtonStyle()
                    .help("Fit the tree to the canvas (⌥⌘0)")
                }
                // Zoom: buttons (⌘− / ⌘+), slider, pinch on the canvas —
                // one glass capsule so the slider has backing over the tree.
                HStack(spacing: 8) {
                    Button { zoom = FamilyTreeZoomMath.zoomOut(zoom) } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .help("Zoom out (⌘−)")
                    Slider(value: $zoom, in: FamilyTreeZoomMath.range)
                        .frame(width: 130)
                    Button { zoom = FamilyTreeZoomMath.zoomIn(zoom) } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .help("Zoom in (⌘+)")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .vsGlassCapsule()

                // Donna, 2026-08-30. Beside zoom because it is the same
                // kind of control: how the tree is presented, not what it
                // contains.
                Menu {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(FamilyTreeAppearance.allCases) { option in
                            Label(option.label, systemImage: option.symbol).tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Image(systemName: effectiveScheme == .dark ? "moon.fill" : "sun.max.fill")
                }
                .menuStyle(.button)
                .vsGlassButtonStyle()
                .fixedSize()
                .help("Light or dark tree. Printing a line is always on white — see Export line.")
                .onChange(of: appearance) { _, choice in
                    FamilyTreeAppearancePreference.save(choice, to: preferences)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            }
        }
        // Viewport for Fit: the whole canvas column (the floating controls
        // overlap its top ~58 pt — an overestimate the fit padding absorbs). One place, both
        // modes, so the value is never stale after a sidebar toggle.
        .background {
            GeometryReader { proxy in
                Color.clear
                    // `initial: true` ≈ fire once on appear as well as on change.
                    .onChange(of: proxy.size, initial: true) { _, newSize in
                        canvasViewport = newSize
                    }
            }
        }
        // A chain starts at 1:1 (cards are readable); leaving it goes back
        // to the tree's comfortable default.
        .onChange(of: model.lineChain?.title) { _, title in
            zoom = title == nil ? FamilyTreeZoomMath.default : 1.0
        }
    }

    /// The tree or the line chain, under the floating toolbar.
    @ViewBuilder private var canvasContent: some View {
        if let chain = model.lineChain {
            // Chain mode: O(path length) cards, no tree layout at all.
            FamilyTreeLineChainView(
                chain: chain,
                selectedID: model.selectedID,
                zoom: zoom,
                onSelect: { model.select($0) })
            .gesture(magnifyGesture)
            .background(
                LinearGradient(
                    colors: [
                        palette.canvasTop,
                        palette.canvasBottom
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        } else {
            treeScroll
        }
    }

    /// Top content margin so the canvas starts below the floating glass
    /// controls (≈ control height + the 10 pt padding either side).
    private static let floatingToolbarInset: CGFloat = 58

    // MARK: Canvas navigation (sidebar, zoom, fit, export)

    /// Trackpad pinch. `magnification` is a multiplier from the pinch's
    /// start, so the zoom at gesture start is remembered and re-applied.
    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if zoomStart == nil { zoomStart = zoom }
                zoom = FamilyTreeZoomMath.clamp((zoomStart ?? zoom) * value.magnification)
            }
            .onEnded { _ in zoomStart = nil }
    }

    private func toggleSidebar() {
        isSidebarVisible.toggle()
        sidebarRevealedForSearch = false
        FamilyTreeSidebarPreference.save(isSidebarVisible, to: preferences)
        appLog.write("Family Tree: sidebar \(isSidebarVisible ? "shown" : "hidden")")
    }

    /// ⌘F: focus the search field; when the sidebar is hidden, peek it
    /// open until the field loses focus (the saved preference is untouched).
    private func revealSearch() {
        if !isSidebarVisible { sidebarRevealedForSearch = true }
        // The field has to exist before it can take focus: defer one turn
        // of the run loop when it is being inserted right now.
        DispatchQueue.main.async { searchFocused = true }
    }

    /// ⌥⌘0: fit the tree scene, or the active line by width.
    private func fitToViewport() {
        if let chain = model.lineChain {
            zoom = FamilyTreeZoomMath.fitWidthScale(
                content: FamilyTreeLineChainMetrics.contentSize(cardCount: chain.cards.count),
                viewport: canvasViewport)
        } else {
            zoom = FamilyTreeZoomMath.fitScale(content: model.scene.size, viewport: canvasViewport)
        }
    }

    /// The person card, built in its own function.
    ///
    /// Not style: this initialiser takes seventeen arguments, and inside
    /// the canvas's ForEach the whole thing is one ViewBuilder expression
    /// the type-checker could not solve in reasonable time once two more
    /// were added (2026-08-30). Same cliff that took out
    /// VolumeTableTotalsFooter this morning. Keep it out of line.
    @ViewBuilder
    private func personCard(_ card: FamilyTreeCard) -> some View {
        FamilyTreePersonCard(
                card: card,
                isSelected: card.person.id == model.selectedID,
                onSelect: { model.select(card.person.id) },
                onPickPhoto: { pickPhotoFile(for: card.person.id) },
                onApplePhoto: {
                    model.select(card.person.id)
                    showApplePhotosPicker = true
                },
                onAdjustPhoto: {
                    model.select(card.person.id)
                    presentAdjustPhoto(for: card.person)
                },
                canAdjustPhoto: model.isLive,
                portraitProfile: model.bridgedProfile(for: card.person.id),
                photoRevision: model.photoRevision,
                canHide: card.person.familySearchID != nil,
                isHidden: model.isSuppressedRecord(card.person.id),
                onToggleHidden: {
                    model.setRecordHidden(!model.isSuppressedRecord(card.person.id),
                                          personID: card.person.id,
                                          note: "Hidden from the Family Tree by Rick.")
                },
                isBookmarked: model.isBookmarked(card.person.id),
                onToggleBookmark: { model.toggleBookmark(card.person.id) },
                canWalkTree: model.isLive,
                onWalkTree: { toMap in
                    presentWalk(FamilyTreeWalkStart(personID: card.person.id, toMap: toMap))
                },
                childrenOf: { model.children(of: card.person.id) },
                onSelectPerson: { model.select($0) },
                researchLinksFor: { model.researchLinks(for: card.person.id) },
                onAskHallie: { name in
                    catalogModel.archivistAskRequest = "tell me about \(name)"
                    openWindow(id: "archivist")
                },
                onShowInPeople: { name in
                    showInPeopleTab(named: name)
                },
                detailedRecordText: { model.metadataText(for: card.person.id) },
                onResearch: { presentResearch(for: card.person.id) },
                documentCount: model.documentCount(for: card.person.id),
                onAddDocument: { presentAddDocument(for: card.person.id) },
                onFoundRecord: { presentFoundRecord(for: card.person.id) },
                canRefreshFromFamilySearch: model.isLive && card.person.familySearchID != nil,
                onRefreshFromFamilySearch: { startPersonRefresh(for: card.person.id) },
                hasFamilySearchRefresh: refreshCenter.hasRefresh(for: card.person.familySearchID),
                onUndoFamilySearchRefresh: {
                    if let target = model.personRefreshTarget(for: card.person.id) { undoPersonRefresh(target) }
                },
                familySearchRefreshSummary: refreshCenter.summary(for: card.person.familySearchID),
                // One dictionary lookup on the model (#229) — never a resolve here.
                birthFlag: model.birthFlag(for: card.person.id),
                writesEnabled: model.accessMode.allowsWrites
            )
    }

    private func exportSpec(_ chain: FamilyTreeLineChain) -> FamilyTreeLineExportSpec {
        FamilyTreeLineExportSpec(
            chain: chain,
            includePhotos: exportIncludesPhotos,
            photo: { model.photo(for: $0) })
    }

    private func exportLine(format: UTType) {
        guard let chain = model.lineChain else { return }
        FamilyTreeLineExporter.exportViaPanel(exportSpec(chain), format: format) { result in
            if case .failure(let error)? = result {
                exportError = error.localizedDescription
            }
        }
    }

    /// Id of the 1×1 invisible marker that sits on the focused card's
    /// on-screen point; `ScrollViewReader.scrollTo` targets it.
    private static let focusAnchorID = "ft.canvas.focusAnchor"

    /// Where the focused card is drawn, in the (post-zoom) scroll content.
    private var focusAnchorPoint: CGPoint? {
        guard let id = model.selectedID,
              let card = model.scene.cards.first(where: { $0.person.id == id }) else { return nil }
        return FamilyTreeCanvasFocus.anchorPoint(cardPosition: card.position, zoom: zoom)
    }

    /// Bring the focused card to the middle of the viewport. Deferred one
    /// run-loop turn so the freshly rebuilt scene has been laid out first
    /// (2026-08-29: People → Show in Family Tree landed on a scene whose
    /// root sat far outside the top-left viewport — an "empty" canvas).
    private func scrollToFocus(_ reader: ScrollViewProxy, animated: Bool) {
        guard focusAnchorPoint != nil else { return }
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeInOut(duration: 0.25)) {
                    reader.scrollTo(Self.focusAnchorID, anchor: .center)
                }
            } else {
                reader.scrollTo(Self.focusAnchorID, anchor: .center)
            }
        }
    }

    private var treeScroll: some View {
            GeometryReader { proxy in
                let size = model.scene.size == .zero
                    ? CGSize(width: 600, height: 400) : model.scene.size
                // `ScrollViewReader` ≈ a handle to scroll programmatically;
                // the canvas never did this before, so a big tree opened
                // on its top-left corner instead of on the selected person.
                ScrollViewReader { reader in
                ScrollView([.horizontal, .vertical]) {
                    ZStack {
                        treeLines
                        ForEach(model.scene.cards) { card in
                            personCard(card)
                            .position(card.position)
                        }
                        if model.scene.cards.isEmpty, case .loaded = model.loadState {
                            Text("Select a person in the sidebar")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(zoom, anchor: .center)
                    .frame(width: size.width * zoom, height: size.height * zoom)
                    // Invisible scroll target on the focused card's drawn
                    // point. Placed OUTSIDE the scaleEffect so scrollTo's
                    // geometry matches what is on screen (scaleEffect is a
                    // paint-time transform; layout frames stay unscaled).
                    .overlay(alignment: .topLeading) {
                        if let point = focusAnchorPoint {
                            Color.clear
                                .frame(width: 1, height: 1)
                                .position(point)
                                .id(Self.focusAnchorID)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(40)
                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                }
                .gesture(magnifyGesture)
                .background(
                    LinearGradient(
                        colors: [
                            palette.canvasTop,
                            palette.canvasBottom
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .onAppear { scrollToFocus(reader, animated: false) }
                .onChange(of: model.selectedID) { _, _ in scrollToFocus(reader, animated: true) }
                // A relayout with the same selection (install / reload /
                // generation cap change) moves the card; follow it.
                .onChange(of: model.scene.size) { _, _ in scrollToFocus(reader, animated: false) }
                .onChange(of: zoom) { _, _ in scrollToFocus(reader, animated: false) }
                }
            }
    }

    private var treeLines: some View {
        Path { path in
            for edge in model.scene.edges {
                switch edge.kind {
                case .spouse:
                    path.move(to: edge.from)
                    path.addLine(to: edge.to)
                case .child:
                    elbow(&path, edge.from, edge.to)
                }
            }
        }
        .stroke(palette.connector, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
    }

    /// Down from the parent anchor, across, down to the child's top edge.
    private func elbow(_ path: inout Path, _ start: CGPoint, _ end: CGPoint) {
        let midY = (start.y + end.y) / 2
        path.move(to: start)
        path.addLine(to: CGPoint(x: start.x, y: midY))
        path.addLine(to: CGPoint(x: end.x, y: midY))
        path.addLine(to: end)
    }

    // MARK: Inspector

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let person = model.selectedPerson {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(model.isLive ? "GEDCOM Person" : "Demo Person")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            // The photo actions moved to right-click /
                            // double-click on the card (Rick 2026-08-28);
                            // this small menu is the discoverable fallback.
                            photoMenu(for: person)
                        }

                        Text(person.name)
                            .font(.system(size: 15, weight: .semibold))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)

                        // Born 1615 (Plymouth, Massachusetts)
                        // Died 1690, age 75 (Sudbury, Massachusetts Bay Colony)
                        if let life = model.selectedLife, !life.lines.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(life.lines, id: \.self) { line in
                                    Text(line)
                                        .font(.system(size: 12.5))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        } else if let years = person.years {
                            Text(years)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("No dates recorded")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 10) {
                            if let surname = person.surname {
                                Text(surname)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            copyableID(model.isLive ? "GEDCOM" : "Ref", person.reference)
                            if let fsID = model.selectedFamilySearchID {
                                copyableID("FS", fsID)
                            }
                        }
                        // GH #198: when the facts above came from a
                        // FamilySearch refresh, say so, with the diffs.
                        if let summary = refreshCenter.summary(for: model.selectedFamilySearchID) {
                            PersonRefreshSummaryView(summary: summary)
                        }
                        if let adjustError {
                            Text(adjustError)
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(14)
                    .background(panelBackground)
                    // Rick, 2026-09-07: "can you make that text in the upper
                    // left of Family Tree for an individual copyable, right
                    // click -> copy person's detailed record." The whole
                    // identity block, not just the two id chips beside it —
                    // the name, the Born/Died lines with their places, and
                    // everything else the app holds. Same text the card's
                    // context menu copies.
                    .contextMenu {
                        if let record = model.metadataText(for: person.id) {
                            Button("Copy person's detailed record", systemImage: "doc.on.doc") {
                                copyToPasteboard(record)
                            }
                        }
                    }

                    if !model.lineOptions.isEmpty {
                        FamilyTreeLineToRow(options: model.lineOptions) { anchorID in
                            model.showLine(to: anchorID)
                        }
                        .padding(14)
                        .background(panelBackground)
                    } else if let caption = model.anchorsCaption {
                        // Stale owner FamilySearch ID (codex #707): say why
                        // there is no "Line to" row instead of guessing root.
                        Text(caption)
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(14)
                            .background(panelBackground)
                    }

                    if model.isLive {
                        FamilyTreeWalkDecorationPanel(personID: person.id)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(panelBackground)
                            // Reads decorations.json off the main actor once
                            // per installed tree (O(1) lookups after).
                            .task(id: model.peopleCount) {
                                await FamilyTreeWalkCenter.shared.ensureLoaded(for: model.walkGraph)
                            }
                    }

                    if !model.selectedRelatives.isEmpty {
                        relativesPanel(model.selectedRelatives)
                    }
                }

                if model.isLive, model.selectedPerson != nil {
                    archivistNotesPanel
                    documentsPanelIfReadable
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("FamilySearch Lookup")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    FamilySearchMatchCard(match: .notConnected)
                }
                .padding(14)
                .background(panelBackground)

                crestsPaneIfReadable

                VStack(alignment: .leading, spacing: 8) {
                    Text("Notes")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(model.isLive
                         ? "Names and dates come straight from your GEDCOM file and are shown as recorded. Saved family photos are read from 40_Family_Tree/People; photos chosen here are kept for this session only."
                         : "This is a clearly labeled placeholder tree. Add a .ged export to 40_Family_Tree/GEDCOM and reload to see your own family.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .background(panelBackground)
            }
            .padding(14)
        }
        .background(palette.sidebar)
    }

    // MARK: Archivist Notes

    /// What the family knowledge file says about the selected person, and
    /// a box to add to it. Rows come from `model.selectedNotes` (resolved
    /// once per selection in the model); nothing here touches the brain.
    private var archivistNotesPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Archivist Notes")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                // Off by default; when on, removed / moved notes and earlier
                // wordings show struck through (forensic genealogy: nothing
                // is erased, it is only hidden).
                Toggle("Show corrections", isOn: $model.showsNoteCorrections)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10))
                    .help("Show notes that were removed, moved to another person, or reworded")
                Button {
                    Task { await model.loadCyberBrain() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Re-read the family knowledge file (after telling Hallie something)")
            }

            saidAsRow

            if model.selectedNotes.isEmpty {
                Text(model.notesStatus ?? "Nothing recorded about this person yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.selectedNotes) { note in
                    // Read-only: no correction menu (nil hides it).
                    FamilyTreeNoteRow(note: note, onCorrect: model.isEnabled(.note) ? { mode in
                        noteCorrectionTarget = FamilyTreeNoteCorrectionTarget(note: note, mode: mode)
                    } : nil)
                }
            }
            // Rows computed once per selection by the model (only while the
            // switch is on) — nothing is derived here.
            if model.showsNoteCorrections {
                ForEach(model.selectedCorrections) { line in
                    FamilyTreeNoteCorrectionLineView(line: line)
                }
            }

            Divider()

            if model.noteDraftIsForAnotherPerson, let owner = model.noteDraftOwner {
                draftOwnerWarning(owner)
            }
            Text("Note about \(draftHeaderName)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            // `TextEditor` ≈ NSTextView bound to a String; `$draftNote` is a
            // two-way binding (think reference to the @State storage).
            TextEditor(text: $draftNote)
                .font(.system(size: 12))
                .frame(minHeight: 60, maxHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(palette.overlayInk.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 5))

            HStack {
                if let noteError {
                    Text(noteError)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                Spacer()
                Button("Add note to \(draftButtonName)") { saveDraftNote() }
                    .masterOnly()
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(draftNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || !model.isEnabled(.note))
            }
            Text("Saved to the family knowledge file as \(model.noteAuthor); Hallie can answer from it right away. Your GEDCOM is never changed.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(panelBackground)
        // `.onChange` ≈ an observer on the model's selection: a new person
        // closes the editor so a draft never lands on the wrong name.
        .onChange(of: model.selectedID) { _, _ in
            editingPronunciationWord = nil
            pronunciationError = nil
        }
        // The draft's owner is captured by the model when typing starts
        // (empty → non-empty) and dropped when the box is emptied; only
        // those edges publish, not every keystroke.
        .onChange(of: draftNote.isEmpty) { _, isEmpty in
            model.noteDraftChanged(isEmpty: isEmpty)
        }
    }

    /// Full name + years of whoever the draft is about (the owner once
    /// typing started, else the person on screen) — "John Robert Latta
    /// (1835–1911)".
    private var draftHeaderName: String {
        if let owner = model.noteDraftOwner {
            return owner.years.map { "\(owner.name) (\($0))" } ?? owner.name
        }
        guard let person = model.selectedPerson else { return "this person" }
        return person.years.map { "\(person.name) (\($0))" } ?? person.name
    }

    /// First name + surname for the button — "John Latta".
    private var draftButtonName: String {
        if let owner = model.noteDraftOwner { return owner.shortName }
        guard let id = model.selectedID, let person = model.treePerson(id: id) else { return "this person" }
        return FamilyTreeNoteDraftOwner.shortName(person)
    }

    /// Orange line when the selection moved away from the draft's person.
    private func draftOwnerWarning(_ owner: FamilyTreeNoteDraftOwner) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("This note is about \(owner.name) — you're now viewing \(model.selectedPerson?.name ?? "someone else")")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Save to \(owner.shortName)") { saveDraftNote() }
                    .masterOnly()
                    .controlSize(.small)
                    .disabled(draftNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Discard") {
                    draftNote = ""
                    noteError = nil
                    model.discardNoteDraft()
                }
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: Said as (pronunciations)

    /// One chip per word of the name; click to say how it is pronounced.
    /// Saved on the person's CyberBrain record next to their aliases and
    /// used by Hallie's voice on the very next answer.
    private var saidAsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A WRAPPING row, not an HStack (Rick's screenshot, 2026-09-07).
            // One capsule per name word is fine for "Mary Catherine
            // O'Connor" and catastrophic for "John Johannes Lord Viscount
            // Strangford, High Sheriff of Essex, Assistant to King Henry VIII
            // Smythe": sixteen capsules in a ~300pt inspector were squeezed
            // until each label wrapped to one character per line, and the row
            // read as a bar chart.
            FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                Text("Said as")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                ForEach(model.selectedPronunciations) { chip in
                    Button { if model.isEnabled(.pronunciation) { beginEditingPronunciation(chip) } } label: {
                        HStack(spacing: 4) {
                            Text(chip.word)
                            if let said = chip.saidAs {
                                Text("· \(said)").foregroundStyle(.secondary)
                                Image(systemName: "pencil").font(.system(size: 8))
                            }
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((chip.isSet ? Color.cyan : palette.overlayInk).opacity(0.12))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(chip.isSet
                          ? "Hallie says \(chip.word) as \(chip.saidAs ?? "") — click to change"
                          : chip.inherited.map { "Hallie says \(chip.word) as \($0) (family default) — click to set it for this person" }
                            ?? "Click to tell Hallie how to say \(chip.word)")
                }
            }
            if let word = editingPronunciationWord {
                pronunciationEditor(word: word)
            }
        }
    }

    private func pronunciationEditor(word: String) -> some View {
        let chip = model.selectedPronunciations.first { $0.word == word }
        let draft = draftSaidAs.trimmingCharacters(in: .whitespaces)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("How do you say \(word)?")
                    .font(.system(size: 11))
                // `$draftSaidAs` is a two-way binding to the @State string.
                TextField("", text: $draftSaidAs, prompt: Text("nuh-THAN-yul"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .frame(maxWidth: 170)
                    .onSubmit {
                        guard Self.allowsPronunciationSubmit() else {
                            ViewerWriteGuard.refuse("FamilyTreeView.submitPronunciation")
                            return
                        }
                        savePronunciation(word)
                    }
                Button {
                    // Preview through the same voice Hallie answers with
                    // (Bella when installed): the draft respelling itself, or
                    // the word as she currently says it.
                    HallieSpeaker.shared.speak(
                        Self.pronunciationPreviewText(word: word, draft: draft))
                } label: {
                    Label("Say it", systemImage: "play.fill")
                }
                .controlSize(.small)
                .disabled(!Self.allowsPronunciationPreview())
                .help("Hear it")
                Button("Save") { savePronunciation(word) }
                    .masterOnly()
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(draft.isEmpty)
                if chip?.isSet == true {
                    Button("Remove") { removePronunciation(word) }
                        .masterOnly()
                        .controlSize(.small)
                }
                Button("Cancel") {
                    editingPronunciationWord = nil
                    pronunciationError = nil
                }
                .controlSize(.small)
            }
            if let pronunciationError {
                Text(pronunciationError)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(palette.overlayInk.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    static func allowsPronunciationSubmit(
        viewerMode: Bool = ViewerModeCenter.shared.isViewer
    ) -> Bool {
        !viewerMode
    }

    /// Preview is deliberately read-only and remains available to a viewer.
    /// Keeping this policy on the button gives the sensor a production seam;
    /// Save and Return use the separate submit policy above.
    static func allowsPronunciationPreview(
        viewerMode: Bool = ViewerModeCenter.shared.isViewer
    ) -> Bool {
        _ = viewerMode
        return true
    }

    static func pronunciationPreviewText(word: String, draft: String) -> String {
        let trimmed = draft.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? word : trimmed
    }

    private func beginEditingPronunciation(_ chip: FamilyTreePronunciationChip) {
        editingPronunciationWord = chip.word
        draftSaidAs = chip.effective ?? ""
        pronunciationError = nil
    }

    private func savePronunciation(_ word: String) {
        let draft = draftSaidAs.trimmingCharacters(in: .whitespaces)
        guard !draft.isEmpty else { return }
        do {
            try model.setPronunciation(word: word, saidAs: draft)
            editingPronunciationWord = nil
            pronunciationError = nil
        } catch {
            pronunciationError = error.localizedDescription
        }
    }

    private func removePronunciation(_ word: String) {
        do {
            try model.setPronunciation(word: word, saidAs: nil)
            editingPronunciationWord = nil
            pronunciationError = nil
        } catch {
            pronunciationError = error.localizedDescription
        }
    }

    /// Right-click → Research Person…: the privacy guard decides between
    /// the pane (deceased tree record) and a refusal (living, no dates,
    /// demo tree). Nothing goes online until Run is pressed in the pane.
    private func presentResearch(for id: String) {
        guard model.isEnabled(.research) else { return }
        switch ResearchEligibility.evaluate(model.treePerson(id: id)) {
        case .eligible(let subject):
            model.select(id)
            researchTarget = ResearchTarget(subject: subject)
        case .refused(let reason):
            researchRefusal = reason
        }
    }

    /// Saves on the draft's OWNER (captured when typing started), never on
    /// whoever is selected now.
    private func saveDraftNote() {
        let text = draftNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // A draft that outlived its owner (tree reloaded) belongs to the
        // person on screen — the header already says who that is.
        if model.noteDraftOwner == nil { model.noteDraftChanged(isEmpty: false) }
        do {
            try model.saveNoteDraft(text)
            draftNote = ""
            noteError = nil
        } catch {
            noteError = error.localizedDescription
        }
    }

    private func relativesPanel(_ relatives: FamilyTreeRelatives) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Relatives")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            relativeGroup("Parents", relatives.parents, icon: "arrow.up")
            if !model.selectedMarriages.isEmpty {
                // Live tree: one row per recorded marriage, with the MARR
                // year when the family has one ("m. 1952").
                marriagesGroup(model.selectedMarriages)
            } else {
                relativeGroup("Spouses", relatives.spouses, icon: "heart")
            }
            relativeGroup(relatives.children.count > 1
                          ? "Children (\(relatives.children.count))" : "Children",
                          relatives.children, icon: "arrow.down")
            relativeGroup("Siblings", relatives.siblings, icon: "arrow.left.arrow.right")
        }
        .padding(14)
        .background(panelBackground)
    }

    @ViewBuilder
    private func relativeGroup(_ title: String, _ people: [FamilyTreePersonSummary],
                               icon: String) -> some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                ForEach(people) { person in
                    Button {
                        model.select(person.id)
                    } label: {
                        HStack(spacing: 6) {
                            Text(person.name)
                                .font(.system(size: 12))
                            if let years = person.years {
                                Text(years)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// Spouses with the marriage year beside each ("m. 1952"). A family
    /// with no named spouse still lists its marriage so the date isn't lost.
    @ViewBuilder
    private func marriagesGroup(_ marriages: [FamilyTreeMarriage]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Spouses", systemImage: "heart")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            ForEach(marriages) { marriage in
                Button {
                    if let spouse = marriage.spouse { model.select(spouse.id) }
                } label: {
                    HStack(spacing: 6) {
                        Text(marriage.spouse?.name ?? "(spouse not recorded)")
                            .font(.system(size: 12))
                            .foregroundStyle(marriage.spouse == nil ? .secondary : .primary)
                        if let years = marriage.spouse?.years {
                            Text(years)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let married = marriage.marriedYear {
                            Text("m. \(married)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(marriage.spouse == nil)
            }
        }
    }

    // MARK: Small pieces

    /// Camera menu in the inspector header: the same three photo actions
    /// that live on the card's right-click, for anyone who never right-clicks.
    private func photoMenu(for person: FamilyTreePersonSummary) -> some View {
        Menu {
            Button("Pick a photo…") { pickPhotoFile(for: person.id) }
            Button("Apple Photos…") {
                model.select(person.id)
                showApplePhotosPicker = true
            }
            Button("Adjust Photo…") { presentAdjustPhoto(for: person) }
                .disabled(!model.isLive)
            Divider()
            Button("Add document…") { presentAddDocument(for: person.id) }
                .disabled(!model.isLive)
            Button("I found a record…") { presentFoundRecord(for: person.id) }
                .disabled(!model.isLive)
            Button("Refresh from FamilySearch…") { startPersonRefresh(for: person.id) }
                .disabled(!model.isLive || person.familySearchID == nil)
            if refreshCenter.hasRefresh(for: person.familySearchID) {
                Button("Undo last refresh for this person") {
                    if let target = model.personRefreshTarget(for: person.id) { undoPersonRefresh(target) }
                }
            }
        } label: {
            Image(systemName: "camera")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        // Read-only state: every item here writes.
        .disabled(!model.accessMode.allowsWrites)
        .help(model.accessMode.allowsWrites
              ? "Pick, import or adjust this person's card photo (also right-click or double-click the card)"
              : FamilyTreeWriteGate.bannerText)
    }

    /// "FS  G7XY-ABC" in monospace with a copy button — small on purpose;
    /// the pane's width belongs to the genealogy text.
    private func copyableID(_ label: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Copy \(value)")
        }
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.system(.body, design: .monospaced))
        }
    }

    private func readOnlyField(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(palette.overlayInk.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }

    private var panelBackground: some ShapeStyle {
        palette.panelOverlay
    }

    // MARK: Photos

    private func pickPhotoFile(for personID: String) {
        guard model.isEnabled(.photo) else { return }
        model.select(personID)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.prompt = "Choose Photo"
        panel.message = "Choose a portrait or reference photo for this Family Tree person"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Decode bounded (≤ 2048 px) via ImageIO, off the main actor. An
        // 8000×6000 scan never becomes a 190 MB bitmap in this process;
        // `Task.detached` ≈ std::async on a background queue.
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                CropRenderer.boundedImage(at: url)
            }.value
            guard let image else {
                adjustError = "Couldn't read \(url.lastPathComponent) as an image."
                return
            }
            persistPhotoChoice(image, for: personID, source: PersonPhotoChoiceSource.treePick)
        }
    }

    /// A picked/imported photo IS the choice for this person (2026-08-29:
    /// it used to be a session override the next tab switch threw away).
    /// The card updates now (override); the bounded decode is written as
    /// JPEG into People/<FSID>/ off the main actor and recorded as the
    /// choice, which the People tab then shows too. A refused write
    /// (read-only / offline archive, demo tree) keeps the override for the
    /// session and says so.
    private func persistPhotoChoice(_ image: CGImage, for personID: String, source: String) {
        guard model.isEnabled(.photo) else { return }
        model.setPhotoOverride(image, for: personID)
        guard let assetPerson = model.assetPerson(for: personID) else { return }
        // A LIVE store: every write re-reads the published authority, so a
        // revocation while this runs refuses the write (codex #190 F2).
        let store = FamilyAssetConfigurationCenter.shared.makeLiveStore()
        // The MODEL's authority, live, carried into the detached write (#198 F2).
        let authority = model.writeAuthority
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                guard let data = CropRenderer.jpegData(image, quality: 0.92) else {
                    return .failure(FamilyAssetStore.StoreError.sourceIsNotARegularImage(store.peopleDirectory))
                }
                do {
                    return .success(try authority.withWrite(.photo, path: "Pick a photo (choose)") {
                        try store.choosePhoto(data, fileExtension: "jpg", for: assetPerson, source: source)
                    })
                } catch {
                    return .failure(error)
                }
            }.value
            switch outcome {
            case .success:
                adjustError = nil
                model.notePhotoChoiceWritten()
            case .failure(let error):
                adjustError = "Photo shown for this session only — not saved: \(error.localizedDescription)"
            }
        }
    }

    /// Build the Adjust sheet's source: this session's override if the user
    /// just picked one, else the first non-card photo in People/<person>/.
    /// Decoding is bounded to 2048 px (≈ 16 MB) by ImageIO before any
    /// bitmap exists, and happens off the main actor. No NSImage, no TIFF.
    private func presentAdjustPhoto(for person: FamilyTreePersonSummary) {
        guard model.isEnabled(.photo) else { return }
        guard let assetPerson = model.assetPerson(for: person.id) else {
            adjustError = "Adjust Photo works on people from your GEDCOM."
            return
        }
        // Live: the Adjust sheet records its choice later, through this store.
        let store = FamilyAssetConfigurationCenter.shared.makeLiveStore()
        let originalURL = store.originalPhotoURL(for: assetPerson)
        let override = model.photoOverrideSource(for: person.id)
        Task {
            let image: CGImage?
            if let override {
                image = override
            } else if let originalURL {
                image = await Task.detached(priority: .userInitiated) {
                    CropRenderer.boundedImage(at: originalURL)
                }.value
            } else {
                image = nil
            }
            guard let image else {
                adjustError = "No photo yet — use Pick a photo or Apple Photos first (right-click the card)."
                return
            }
            adjustError = nil
            adjustSource = FamilyPhotoAdjustSource(
                personID: person.id, personName: person.name,
                assetPerson: assetPerson, image: image, originalURL: originalURL,
                makeStore: { store }, writeAuthority: { [model = self.model] in model.writeAuthority })
        }
    }

    private func importApplePhoto(_ item: PhotosPickerItem?) {
        guard model.isEnabled(.photo) else { return }
        guard let item, let targetID = model.selectedID else { return }
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let data else { return nil }
                return CropRenderer.boundedImage(data: data)
            }.value
            guard let image else {
                selectedPhotoItem = nil
                return
            }
            persistPhotoChoice(image, for: targetID, source: PersonPhotoChoiceSource.treeApplePhotos)
            selectedPhotoItem = nil
        }
    }

    /// Drop a hint to the People tab and switch over to it.
    private func showInPeopleTab(named name: String) {
        UserDefaults.standard.set(name, forKey: "peopleHighlightedPOIName")
        selectedTab = MainTab.people.rawValue
    }

    // MARK: Documents (2026-09-20)

    /// The inspector's Documents section. Rows are `model.selectedDocuments`
    /// (read once per selection, off the main actor, each row carrying its
    /// owner); nothing here touches the store. The research key is decided
    /// for ONE person by the same privacy guard as Research Person… (a
    /// living person gets no Research line); the panel reads the dossier
    /// itself, off the main actor.
    /// Read-only state: documents and crests live in the asset store, which
    /// is not read (the banner says why) — the panels are left out.
    @ViewBuilder private var documentsPanelIfReadable: some View {
        if model.accessMode.allowsWrites { documentsPanel }
    }

    @ViewBuilder private var crestsPaneIfReadable: some View {
        if model.accessMode.allowsWrites {
            FamilyCrestsPane(makeStore: { FamilyCrestsPane.writerStore() },
                             writeAuthority: { [model = self.model] in model.writeAuthority })
                .padding(14)
                .background(panelBackground)
        }
    }

    private var documentsPanel: some View {
        let researchKey: String? = model.selectedID.flatMap { id in
            if case .eligible(let subject) = ResearchEligibility.evaluate(model.treePerson(id: id)) {
                return subject.key
            }
            return nil
        }
        return FamilyTreeDocumentsPanel(
            documents: model.selectedDocuments,
            isLoading: model.isLoadingSelectedDocuments,
            errorText: documentsError,
            researchKey: researchKey,
            researchStore: {
                ResearchStore(peopleRoot: FamilyAssetConfigurationCenter.shared.snapshot().makeStore().peopleDirectory)
            },
            researchRevision: researchRevision,
            onAdd: {
                if let id = model.selectedID { presentAddDocument(for: id) }
            },
            onRemove: { removeDocument($0) },
            onOpenResearch: {
                if let id = model.selectedID { presentResearch(for: id) }
            })
        .padding(14)
        .background(panelBackground)
    }

    /// The Add document… sheet body; a success drops the model's memo for
    /// that person so the list and the card chip re-read at once.
    private func documentAddSheet(_ target: FamilyDocumentAddTarget) -> some View {
        FamilyDocumentAddSheet(
            target: target,
            writeAuthority: { [model = self.model] in model.writeAuthority },
            onAdded: { _ in
                documentsError = nil
                model.noteDocumentsChanged(for: target.id)
                documentAddTarget = nil
            },
            onCancel: { documentAddTarget = nil })
    }

    /// The "I found a record…" sheet. Any outcome that touched disk (filed,
    /// rolled back, mixed) re-reads THAT person's documents and the notes
    /// pane. It never closes the sheet — the sheet shows the outcome and
    /// Rick closes it with Done — so a late answer cannot dismiss a sheet
    /// opened for someone else (QA 2026-10-01 P3-6).
    private func foundRecordSheet(_ target: RecordFinderFoundTarget) -> some View {
        RecordFinderFoundSheet(
            target: target,
            speakerName: model.noteAuthor,
            writeAuthority: { [model = self.model] in model.writeAuthority },
            record: model.cyberBrainRecorder(),
            onFiled: { outcome in
                model.noteDocumentsChanged(for: target.id)
                if outcome.isSuccess { documentsError = nil }
                Task { await model.loadCyberBrain() }
            },
            onCancel: { foundRecordTarget = nil })
    }

    private func presentFoundRecord(for personID: String) {
        guard model.isEnabled(.document) else { return }
        model.select(personID)
        guard let person = model.treePerson(id: personID),
              let assetPerson = model.assetPerson(for: personID) else {
            documentsError = "Records can be filed for people from your GEDCOM."
            return
        }
        documentsError = nil
        foundRecordTarget = RecordFinderFoundTarget(
            id: personID,
            subject: ResearchSubject(person: person),
            assetPerson: assetPerson,
            links: model.researchLinks(for: personID, logMenuOpen: false))
    }

    private func presentAddDocument(for personID: String) {
        guard model.isEnabled(.document) else { return }
        model.select(personID)
        guard let assetPerson = model.assetPerson(for: personID) else {
            documentsError = "Documents can be added to people from your GEDCOM."
            return
        }
        documentsError = nil
        documentAddTarget = FamilyDocumentAddTarget(
            id: personID, personName: assetPerson.name, assetPerson: assetPerson)
    }

    /// The model does the removal THROUGH THE ROW — owner and folder as
    /// captured when the row was read — and refuses if the row no longer
    /// belongs to the person shown (codex 1593 #9). This only carries the
    /// outcome to the inspector.
    private func removeDocument(_ row: PersonDocumentRow) {
        Task { documentsError = await model.removeDocument(row) }
    }
}

/// The Family Tree tab's tool sheets, presented through one `.sheet(item:)`.
/// A single shared id: switching from one to the other replaces the sheet
/// instead of racing a dismiss against a present.
enum FamilyTreeToolSheet: Identifiable {
    case verify
    /// nil = the setup step; set = walk from one person at once.
    case walk(FamilyTreeWalkStart?)
    var id: String { "familyTree.toolSheet" }
}
