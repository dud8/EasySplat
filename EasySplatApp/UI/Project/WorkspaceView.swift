import AppKit
import Metal
import EasySplatCore
import SwiftUI

struct WorkspaceView: View {
    @ObservedObject var shell: WindowShellState

    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var captureSelection: Set<CaptureItem> = []
    @State private var isCaptureTargeted = false
    @State private var shownScreen: Screen?

    private var inspector: StageInspectorState { shell.inspector }

    enum Screen: Equatable {
        case capture
        case opening
        case project
    }

    private var screen: Screen {
        switch model.viewState {
        case .home: .capture
        case .opening: .opening
        case .processing, .viewer: .project
        }
    }

    private var hasInspector: Bool {
        switch model.viewState {
        case .home, .processing: false
        case .opening, .viewer: true
        }
    }

    private var projectScene: StageScene? {
        guard screen == .project, let projectURL = model.currentProjectURL else { return nil }
        return shell.stage.scene(for: projectURL)
    }

    private var bar: StageBarContent? {
        switch model.viewState {
        case .home: model.hasPendingInputs ? .capture : nil
        case .processing: .run
        case .opening, .viewer: nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            canvasAndInspector(animation: Self.screenAnimation(from: shownScreen, to: screen))
            if let scene = projectScene {
                StageFramesPaneSlot(scene: scene)
            }
            StageBottomBar(content: bar, captureSelection: $captureSelection)
        }
        .captureDropTarget(isTargeted: $isCaptureTargeted, isEnabled: bar == .capture, onDropBatch: model.captureDropHandler)
        .environmentObject(inspector)
        .onChange(of: model.hasPendingInputs ? model.draftID : nil) { captureSelection = [] }
        .onChange(of: hasInspector, initial: true) { _, available in
            inspector.setAvailable(available)
        }
        .onChange(of: screen, initial: true) { _, next in
            shownScreen = next
            if next != .capture { captureSelection = [] }
            if next != .project { shell.stage.release() }
        }
        .onChange(of: openingSplatURL, initial: true) { _, url in
            guard let url, let device = MTLCreateSystemDefaultDevice() else {
                if model.viewState != .viewer { MetalKitSceneRenderer.releasePrefetch() }
                return
            }
            MetalKitSceneRenderer.prefetch(url, device: device)
        }
        .onDisappear {
            inspector.setAvailable(false)
            shell.stage.release()
            if model.viewState != .viewer { MetalKitSceneRenderer.releasePrefetch() }
        }
    }

    private func canvasAndInspector(animation: Animation?) -> some View {
        StageInspectorColumn(
            inspector: inspector,
            hasInspector: hasInspector,
            stage: shell.stage,
            sceneID: projectScene.map(ObjectIdentifier.init)
        ) {
            ZStack {
                switch screen {
                case .capture:
                    HomeView(selection: $captureSelection)
                        .id(model.draftID)
                        .transition(.opacity)
                case .opening:
                    OpeningSplatView()
                        .transition(.opacity)
                case .project:
                    projectStage
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(animation, value: model.viewState)
        }
    }

    private var openingSplatURL: URL? {
        guard model.viewState == .opening, let projectURL = model.currentProjectURL else { return nil }
        return ProjectPaths(root: projectURL).outputSplatURL
    }

    @ViewBuilder
    private var projectStage: some View {
        if let projectURL = model.currentProjectURL, let scene = projectScene {
            VStack(spacing: 0) {
                if model.viewState == .viewer {
                    ResultInfoBar(
                        controls: ResultStageControls.shared(for: scene),
                        controller: scene.viewport.controller
                    )
                }
                ZStack {
                    StageViewportLayer(
                        scene: scene,
                        viewport: scene.viewport,
                        projectURL: projectURL
                    )
                    // bind off Color.clear, not the MTKView host, or AppKit retains the scene
                    Color.clear.stageScene(scene, projectURL: projectURL, model: model)
                    chrome(scene: scene)
                }
            }
            .id(ObjectIdentifier(scene))
        } else {
            chrome(scene: nil)
        }
    }

    @ViewBuilder
    private func chrome(scene: StageScene?) -> some View {
        ZStack {
            switch model.viewState {
            case .viewer:
                if let scene {
                    ViewerView(scene: scene, shell: shell)
                        .transition(.opacity)
                }
            default:
                ProcessingView(scene: scene)
                    .transition(.opacity)
            }
        }
    }

    nonisolated static func showsViewport(
        viewState: AppModel.ViewState,
        stage: PipelineStage?,
        splatPresence: StageSplatPresence = .none
    ) -> Bool {
        switch viewState {
        case .viewer: true
        case .processing: ProcessingView.showsStage(stage: stage, splatPresence: splatPresence)
        case .home, .opening: false
        }
    }

    nonisolated static func screenAnimationTiming(from shown: Screen?, to next: Screen) -> Theme.Motion.Timing? {
        if shown == .capture, next == .project { return nil }
        return Theme.Motion.timing(.dissolve, reduceMotion: false)
    }

    static func screenAnimation(from shown: Screen?, to next: Screen) -> Animation? {
        screenAnimationTiming(from: shown, to: next)?.animation
    }
}

enum StageBarContent: Equatable {
    case capture
    case run
}

private struct StageBottomBar: View {
    let content: StageBarContent?
    @Binding var captureSelection: Set<CaptureItem>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MotionMirror(
            value: content != nil,
            animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)
        ) { isShown in
            VStack(spacing: 0) {
                if isShown, let shown = content ?? lastContent {
                    bar(shown)
                        .transition(Theme.Motion.revealTransition(edge: .bottom, reduceMotion: reduceMotion))
                }
            }
            .clipped()
        }
        .onChange(of: content) { _, next in
            if let next { lastContent = next }
        }
        .onAppear { lastContent = content }
    }

    @State private var lastContent: StageBarContent?

    @ViewBuilder
    private func bar(_ content: StageBarContent) -> some View {
        Group {
            switch content {
            case .capture: CaptureStageBar(selection: $captureSelection)
            case .run: RunFooter()
            }
        }
        .transaction(value: content) { $0.animation = nil }
    }
}

private struct StageInspectorColumn<Content: View>: View {
    @ObservedObject var inspector: StageInspectorState
    let hasInspector: Bool
    // hold StageSceneSlot rather than StageScene; SwiftUI .inspector captures closures inside
    // NSToolbar/NSSplitView that outlive the stage
    let stage: StageSceneSlot
    let sceneID: ObjectIdentifier?
    @ViewBuilder let content: Content

    private var isPresented: Binding<Bool> {
        let inspector = inspector
        return Binding(
            get: { inspector.isAvailable && inspector.isPresented },
            set: { shown in
                guard shown != inspector.isPresented else { return }
                inspector.setPresented(shown)
            }
        )
    }

    var body: some View {
        content
            .inspector(isPresented: isPresented) {
                inspectorContent
                    .inspectorColumnWidth(
                        min: StageInspectorMetrics.minimumWidth,
                        ideal: StageInspectorMetrics.idealWidth,
                        max: StageInspectorMetrics.maximumWidth
                    )
            }
    }

    @ViewBuilder
    private var inspectorContent: some View {
        if hasInspector, let scene = stage.scene, ObjectIdentifier(scene) == sceneID {
            ResultInspector(controls: ResultStageControls.shared(for: scene))
        } else {
            Color.clear
        }
    }
}

private struct StageFramesPaneSlot: View {
    @ObservedObject var scene: StageScene
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isShown: Bool {
        guard !scene.frames.isEmpty else { return false }
        guard model.viewState == .processing else { return scene.showsFilmstrip }
        return ProcessingView.showsFramesPane(
            stage: model.stage,
            splatPresence: scene.splatPresence,
            sceneShowsFilmstrip: scene.showsFilmstrip
        )
    }

    var body: some View {
        MotionMirror(value: isShown, animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)) { shown in
            VStack(spacing: 0) {
                if shown {
                    StageFilmstripPane(scene: scene)
                        .transition(Theme.Motion.revealTransition(edge: .bottom, reduceMotion: reduceMotion))
                }
            }
            .clipped()
        }
    }
}

private struct StageViewportLayer: View {
    @ObservedObject var scene: StageScene
    let viewport: ViewportModel
    let projectURL: URL

    @EnvironmentObject private var model: AppModel
    @Environment(\.stageContentReady) private var stageContentReady

    @State private var reportedLoad: ResultReadiness?

    private struct ResultReadiness: Equatable {
        var isViewer: Bool
        var presence: StageSplatPresence
        var outputURL: URL?
    }

    private var readiness: ResultReadiness {
        ResultReadiness(
            isViewer: model.viewState == .viewer,
            presence: scene.splatPresence,
            outputURL: model.displayedOutputURL
        )
    }

    private var isVisible: Bool {
        WorkspaceView.showsViewport(
            viewState: model.viewState,
            stage: model.stage,
            splatPresence: scene.splatPresence
        )
    }

    var body: some View {
        ZStack {
            if isVisible {
                ViewportView(model: viewport)
                    .background(Color.black)
                    .transition(.opacity)
                    .task(id: readiness) {
                        guard readiness.isViewer, readiness.presence == .final else { return }
                        // The gallery can still own focus while the canvas is attaching.
                        await Task.yield()
                        guard !Task.isCancelled, model.workspaceRoute == .stage,
                              let window = viewport.view.window, window.attachedSheet == nil,
                              let responder = window.firstResponder,
                              responder !== viewport.view, !(responder is NSText), !(responder is NSControl)
                        else { return }
                        window.makeFirstResponder(viewport.view)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(Theme.Motion.dissolve, value: isVisible)
        .onChange(of: readiness, initial: true) { _, state in
            reportReadiness(state)
        }
    }

    private func reportReadiness(_ state: ResultReadiness) {
        let isReady = state.isViewer && (state.presence == .final || state.presence == .finalFailed)
        guard isReady else {
            reportedLoad = nil
            return
        }
        guard state != reportedLoad else { return }
        reportedLoad = state
        switch state.presence {
        case .final:
            stageContentReady()
            if let outputURL = state.outputURL {
                model.resultViewerDidBecomeReady(projectURL: projectURL, outputURL: outputURL)
            }
        case .finalFailed:
            stageContentReady()
        case .none, .preview:
            break
        }
    }
}

private struct OpeningSplatView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        StagePoster(projectURL: model.currentProjectURL)
            .accessibilityIdentifier("workspace.opening")
    }
}
