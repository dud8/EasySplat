import SwiftUI

@MainActor
final class WindowShellState: ObservableObject {
    @Published private(set) var titleRenameRequest = 0
    @Published var stageSubtitle: StageSubtitle?
    // the main window's minimum for the screen it's on, and the toolbar height above RootView;
    // AppDelegate.applyScreenFit keeps both in step with contentMinSize
    @Published var windowMinimum: CGSize = AppDelegate.mainWindowMinimumSize
    @Published var windowTopInset: CGFloat = RootView.unifiedToolbarHeight
    let openTransition = OpenTransitionController()
    let inspector: StageInspectorState
    let stage = StageSceneSlot()
    let gallery = GalleryState()

    init(inspector: StageInspectorState = StageInspectorState()) {
        self.inspector = inspector
    }

    func beginRename() {
        titleRenameRequest += 1
    }
}

struct StageSubtitle: Equatable {
    var text: String
    var help: String?
    var isWarning = false

    init(_ text: String, help: String? = nil, isWarning: Bool = false) {
        self.text = text
        self.help = help
        self.isWarning = isWarning
    }
}

struct StageContentReadyAction: Sendable {
    let action: @MainActor @Sendable () -> Void

    @MainActor
    func callAsFunction() {
        action()
    }
}

struct StagePosterFrameAction: Sendable {
    let action: @MainActor @Sendable (CGRect?) -> Void

    @MainActor
    func callAsFunction(_ frame: CGRect?) {
        action(frame)
    }
}

extension EnvironmentValues {
    @Entry var stageContentReady = StageContentReadyAction { }
    @Entry var stagePosterFrame = StagePosterFrameAction { _ in }
}
