import Combine
import EasySplatCore
import SwiftUI

extension View {
    func stageScene(_ scene: StageScene, projectURL: URL?, model: AppModel) -> some View {
        modifier(StageSceneHost(model: model, scene: scene, projectURL: projectURL))
    }
}

private struct StageSceneHost: ViewModifier {
    @ObservedObject var model: AppModel
    let scene: StageScene
    let projectURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Target: Equatable {
        case none
        case liveRun(URL)
        case finishedProject(URL)
    }

    private var target: Target {
        guard let projectURL else { return .none }
        return model.isActiveRunProject(projectURL) ? .liveRun(projectURL) : .finishedProject(projectURL)
    }

    private var splat: StageSplatSource? {
        projectURL.flatMap { model.stageSplatSource(forProjectAt: $0) }
    }

    private struct LiveInput: Equatable {
        var preview: StageLivePreview?
        var notice: StagePreviewNotice?
    }

    private var liveInput: LiveInput {
        LiveInput(preview: model.stageLivePreview, notice: model.stagePreviewNotice)
    }

    private var focusContext: StageFocusContext {
        StageFocusContext(
            preference: model.currentViewerPreferences.focus,
            leveling: model.currentViewerPreferences.leveling,
            automaticLeveling: model.currentViewerPreferences.automaticLeveling,
            openingView: model.currentViewerPreferences.openingView
        )
    }

    func body(content: Content) -> some View {
        content
            .environmentObject(scene)
            .onAppear {
                let model = self.model
                scene.onPreviewLoadFailed = { [weak model] reason in
                    model?.releaseTrainingPreview(reason: reason)
                }
                scene.onFocusModeChanged = { [weak model] url, mode in
                    model?.applyViewerFocus(mode, forProjectAt: url)
                }
                scene.onViewerEdit = { [weak model] url, edit in
                    model?.applyViewerEdit(edit, forProjectAt: url)
                }
                bind()
            }
            .onChange(of: focusContext) {
                scene.focusContext = focusContext
            }
            .onChange(of: target) { bind() }
            .onChange(of: splat) {
                if case .finishedProject(let url) = target {
                    scene.bind(toFinishedProject: url, splat: splat)
                }
            }
            .onChange(of: liveInput) {
                scene.updateLivePreview(liveInput.preview, notice: liveInput.notice)
            }
            .onChange(of: reduceMotion, initial: true) {
                scene.reducesMotion = reduceMotion
            }
            .onChange(of: model.isRunActive, initial: true) {
                scene.isPipelineRunActive = model.isRunActive
            }
            .onReceive(SystemConditions.shared.$isMainWindowVisible.removeDuplicates()) { visible in
                scene.isDormant = !visible
            }
            .onDisappear {
                scene.onPreviewLoadFailed = nil
                scene.onFocusModeChanged = nil
                scene.onViewerEdit = nil
                scene.unbind()
            }
    }

    private func bind() {
        scene.focusContext = focusContext
        scene.isDormant = !SystemConditions.shared.isMainWindowVisible
        switch target {
        case .none:
            scene.unbind()
        case .liveRun(let url):
            scene.bindToLiveRun(store: model.liveRun, projectURL: url)
            scene.updateLivePreview(liveInput.preview, notice: liveInput.notice)
        case .finishedProject(let url):
            scene.bind(toFinishedProject: url, splat: splat)
        }
    }
}
