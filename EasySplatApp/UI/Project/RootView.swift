import EasySplatCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var shell: WindowShellState
    @ObservedObject private var system = SystemAppearance.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
            set: { if !$0 { model.reportProjectURL = nil } }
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
            minWidth: AppDelegate.mainWindowMinimumSize.width,
            minHeight: AppDelegate.mainWindowMinimumSize.height - Self.unifiedToolbarHeight
        )
        .overlay { OpenTransitionOverlay(controller: shell.openTransition) }
        .environment(\.stageContentReady, StageContentReadyAction { [weak shell] in
            shell?.openTransition.finish()
        })
        .environment(\.stagePosterFrame, StagePosterFrameAction { [weak shell] frame in
            shell?.openTransition.landingRect = frame
        })
        .background(WindowAccessor())
        .onChange(of: model.viewState) { _, state in
            guard model.workspaceRoute == .stage, state == .home || state == .processing else { return }
            shell.openTransition.finish()
        }
        .onChange(of: model.workspaceRoute) { _, route in
            if route != .stage { shell.stage.release() }
        }
        .onChange(of: model.splatOpenRequests) { _, requests in
            guard !requests.isEmpty else { return }
            model.splatOpenRequests.removeAll()
            requests.forEach(StandaloneSplatWindowPresenter.shared.present)
        }
        .sheet(isPresented: reportIsPresented) {
            if let projectURL = model.reportProjectURL {
                ProjectReportHost(model: model, projectURL: projectURL)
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
                Color.clear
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
                GalleryToolbar(state: shell.gallery, actions: galleryActions, model: model)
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
            hasCaptureInput: !model.pendingVideoURLs.isEmpty || !model.pendingPhotoURLs.isEmpty
                || model.pendingDataset != nil,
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
            newSplat: { [model] in
                model.beginNewSplat(choosingInputs: true)
            },
            addInputs: { [model] urls in
                model.addInputsFromLibrary(urls)
            }
        )
    }
}

private struct ProjectReportHost: View {
    @ObservedObject var model: AppModel
    let projectURL: URL
    @State private var storedNotes: String?

    private var isOpenProject: Bool {
        ProjectSummary.hasSameLocation(model.currentProjectURL, projectURL)
    }

    private var notes: Binding<String> {
        if isOpenProject {
            return Binding(
                get: { model.currentProjectNotes },
                set: { [model, projectURL] in
                    model.currentProjectNotes = $0
                    model.scheduleNotesSave(at: projectURL, to: $0)
                }
            )
        }
        return Binding(
            get: { storedNotes ?? "" },
            set: { [model, projectURL] in
                storedNotes = $0
                model.updateProjectNotes(at: projectURL, to: $0)
            }
        )
    }

    var body: some View {
        ReportSheet(
            projectURL: projectURL,
            notes: notes,
            notesStatus: isOpenProject ? model.notesSaveState : .idle,
            onDone: { model.reportProjectURL = nil }
        )
        .task(id: projectURL) {
            guard !isOpenProject, storedNotes == nil else { return }
            let metadataURL = ProjectPaths(root: projectURL).metadataURL
            let notes = await Task.detached(priority: .userInitiated) {
                (try? ProjectMetadataStore.load(from: metadataURL))?.notes
            }.value
            if storedNotes == nil { storedNotes = notes ?? "" }
        }
    }
}
