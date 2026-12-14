import Combine
import EasySplatCore
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var shell: WindowShellState
    @ObservedObject private var system = SystemAppearance.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showLaunchProgress = false
    @State private var gallerySearchHasText = false

    nonisolated static let unifiedToolbarHeight: CGFloat = 52

    private var actionFailureIsPresented: Binding<Bool> {
        Binding(
            get: { model.actionFailure != nil },
            set: { if !$0 { model.actionFailure = nil } }
        )
    }

    private var reportIsPresented: Binding<Bool> {
        Binding(
            get: { model.reportProjectURL != nil },
            set: { if !$0 { model.closeReport() } }
        )
    }

    var body: some View {
        NavigationStack {
            routes
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { toolbar }
                .toolbar(removing: .title)
                .navigationTitle(windowTitle)
        }
        .windowAppearance(routeAppearance)
        .frame(
            minWidth: shell.windowMinimum.width,
            minHeight: shell.windowMinimum.height - shell.windowTopInset
        )
        .overlay { OpenTransitionOverlay(controller: shell.openTransition) }
        .environment(\.stageContentReady, StageContentReadyAction { [weak shell] in
            shell?.openTransition.finish()
        })
        .environment(\.stagePosterFrame, StagePosterFrameAction { [weak shell] frame in
            shell?.openTransition.landingRect = frame
        })
        .background(WindowAccessor(model: model))
        .task(id: model.switchableProjects.filter(\.isRunningElsewhere).map(\.url)) {
            await model.watchOtherRuns()
        }
        .fileImporter(
            isPresented: $model.inputImporter.isPresented,
            allowedContentTypes: InputImporterState.contentTypes,
            allowsMultipleSelection: true,
            onCompletion: { result in
                guard let mode = model.inputImporter.consume() else { return }
                model.handleInputImporterResult(result, mode: mode, failureMessage: "Couldn’t choose input")
            },
            onCancellation: { _ = model.inputImporter.consume() }
        )
        .onChange(of: model.viewState) { _, state in
            guard model.workspaceRoute == .stage, state == .home || state == .processing else { return }
            shell.openTransition.finish()
        }
        .onReceive(shell.gallery.$searchText.map { !$0.isEmpty }.removeDuplicates()) { hasText in
            gallerySearchHasText = hasText
        }
        .onChange(of: model.workspaceRoute) { _, route in
            if route != .stage {
                shell.stage.release()
                MetalKitSceneRenderer.releasePrefetch()
            }
        }
        .onChange(of: model.splatOpenRequests) { _, requests in
            guard !requests.isEmpty else { return }
            model.splatOpenRequests.removeAll()
            requests.forEach(StandaloneSplatWindowPresenter.shared.present)
            model.pruneInputAccess()
        }
        .sheet(isPresented: reportIsPresented) {
            if let projectURL = model.reportProjectURL {
                ProjectReportHost(model: model, projectURL: projectURL)
                    .id(projectURL)
                    .followsSystemAppearance()
            }
        }
        .alert(
            model.actionFailure?.title ?? "Action failed",
            isPresented: actionFailureIsPresented
        ) {
            Button("OK") {
                model.actionFailure = nil
            }
        } message: {
            if let message = model.actionFailure?.message {
                Text(message)
            }
        }
    }

    @ViewBuilder
    private var routes: some View {
        ZStack {
            if model.isLaunchRoutePending {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Opening projects")
                    .opacity(showLaunchProgress ? 1 : 0)
                    .task {
                        do { try await Task.sleep(for: .seconds(Theme.Motion.dissolveDuration)) }
                        catch { return }
                        showLaunchProgress = true
                    }
            } else {
                switch model.workspaceRoute {
                case .gallery:
                    GalleryView(state: shell.gallery, actions: galleryActions)
                        .environment(\.colorScheme, system.colorScheme)
                        .transition(.opacity)
                case .stage:
                    WorkspaceView(shell: shell)
                        .transition(.opacity)
                }
            }
        }
        .animation(
            Self.routeAnimationTiming(
                posterInFlight: shell.openTransition.flight != nil,
                reduceMotion: reduceMotion
            )?.animation,
            value: model.workspaceRoute
        )
    }

    nonisolated static func routeAnimationTiming(posterInFlight: Bool, reduceMotion: Bool) -> Theme.Motion.Timing? {
        if posterInFlight, let travel = Theme.Motion.timing(.travel, reduceMotion: reduceMotion) {
            return travel
        }
        return Theme.Motion.timing(.dissolve, reduceMotion: reduceMotion)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if !model.isLaunchRoutePending {
            StageBackToolbarItem(model: model)
            switch model.workspaceRoute {
            case .gallery:
                GalleryToolbar(
                    state: shell.gallery,
                    actions: galleryActions,
                    model: model,
                    showsSearch: model.projectSummaries.count >= GalleryMetrics.searchThreshold || gallerySearchHasText
                )
            case .stage:
                StageToolbar(model: model, shell: shell)
            }
        }
    }

    private var routeAppearance: NSAppearance? {
        guard !model.isLaunchRoutePending, model.workspaceRoute == .stage else { return nil }
        return Theme.stageAppearance
    }

    private var windowTitle: String {
        WorkspaceRouter.windowTitle(
            route: model.workspaceRoute,
            viewState: model.viewState,
            hasProject: model.currentProjectURL != nil,
            hasCaptureInput: model.hasPendingInputs,
            stageTitle: model.stageTitle,
            draftTitle: model.draftTitle ?? model.suggestedDraftTitle
        )
    }

    private var galleryActions: GalleryActions {
        GalleryActions(
            willOpen: { [reduceMotion, shell, model] _, origin in
                guard !reduceMotion else { return }
                shell.openTransition.begin(origin: origin)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    if model.workspaceRoute == .gallery { shell.openTransition.finish() }
                }
            },
            cancelOpen: { [shell] in
                shell.openTransition.cancel()
            },
            newSplat: { [model] in
                model.beginNewSplat(choosingInputs: true)
            },
            addInputs: { [model, draftID = model.draftID] batch in
                guard model.draftID == draftID, model.workspaceRoute == .gallery, !model.isNavigationLocked else { return }
                model.addDroppedInputs(batch)
            }
        )
    }
}

private struct ProjectReportHost: View {
    @ObservedObject var model: AppModel
    let projectURL: URL
    @State private var storedNotes = ""
    @State private var notesProject: ProjectReference?
    @State private var confirmDiscard = false

    private var isOpenProject: Bool {
        ProjectSummary.hasSameLocation(model.currentProjectURL, projectURL)
    }

    var body: some View {
        ReportSheet(
            projectURL: projectURL,
            notes: Binding(
                get: { storedNotes },
                set: { text in
                    model.scheduleNotesSave(at: projectURL, project: notesProject, replacing: storedNotes, with: text)
                    storedNotes = text
                }
            ),
            notesStatus: model.notesSaveState,
            onLoadNotes: { notes, project in
                notesProject = project
                storedNotes = notes
                if isOpenProject { model.currentProjectNotes = notes }
            },
            onDone: {
                model.closeReport()
                confirmDiscard = model.pendingNotesSave != nil
            }
        )
        .interactiveDismissDisabled(model.pendingNotesSave != nil)
        .confirmationDialog("Discard unsaved notes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) {
                model.discardPendingNotesSave()
                model.closeReport()
            }
            Button("Keep Editing", role: .cancel) {}
        }
    }
}
