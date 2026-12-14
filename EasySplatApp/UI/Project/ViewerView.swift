import AppKit
import EasySplatCore
import MetalSplatter
import SwiftUI

// dont put StageScene in .environmentObject; NSToolbar items retain it past window close
struct ViewerView: View {
    let scene: StageScene
    let shell: WindowShellState

    var body: some View {
        ResultChrome(
            stage: scene,
            shell: shell,
            controls: ResultStageControls.shared(for: scene),
            viewport: scene.viewport
        )
    }

    nonisolated static func partialCoverageSummary(
        registeredViewCount: Int,
        totalViewCount: Int,
        builtFromPartialAcceptance: Bool,
        componentViewCounts: [Int]?
    ) -> (registered: Int, total: Int, separateGroupViewCount: Int)? {
        guard builtFromPartialAcceptance,
              totalViewCount > 0,
              registeredViewCount > 0,
              registeredViewCount <= totalViewCount else {
            return nil
        }
        let separateGroup = componentViewCounts?.dropFirst().first ?? 0
        return (registeredViewCount, totalViewCount, separateGroup > 1 ? separateGroup : 0)
    }

    nonisolated static func placedSubtitle(
        _ coverage: (registered: Int, total: Int, separateGroupViewCount: Int)
    ) -> String {
        "\(coverage.registered) of \(coverage.total) photos placed"
    }

    nonisolated static func partialCoverageMessage(
        _ coverage: (registered: Int, total: Int, separateGroupViewCount: Int)
    ) -> String {
        if coverage.separateGroupViewCount > 1 {
            return "\(coverage.separateGroupViewCount) photos form a separate group. To include them, start a New Splat with photos that bridge the two areas."
        }
        return "To include the rest, start a New Splat with more overlapping photos."
    }

    nonisolated static let uprightHint = "This splat may be upside down."

    nonisolated static func totalDurationSeconds(
        createToViewerReadySeconds: TimeInterval?,
        stageTimings: [StageTimingRecord]
    ) -> TimeInterval? {
        createToViewerReadySeconds ?? stageTimings.totalDurationSeconds
    }

    nonisolated static let previousResultBanner =
        "Retrain failed. Showing the previous result."
    nonisolated static func previousResultBanner(
        for outcome: PreviousResultAttemptOutcome
    ) -> String {
        switch outcome {
        case .failed:
            previousResultBanner
        case .interrupted:
            "Run interrupted. Showing the previous result."
        }
    }
}

private struct ResultChrome: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var stage: StageScene
    let shell: WindowShellState
    @Environment(\.stageContentReady) private var stageContentReady
    @ObservedObject var controls: ResultStageControls
    @ObservedObject var viewport: ViewportModel

    var body: some View {
        canvas
            .toolbar {
                ResultToolbar(model: model, controls: controls, viewport: WeakViewport(viewport))
            }
            .alert(item: $controls.alert) { alert in
                Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("OK")))
            }
            .alert(
                "Couldn’t share",
                isPresented: shareFailureIsPresented,
                presenting: model.shareStatusMessage
            ) { [model] _ in
                Button("OK") { Self.clearShareFailure(model) }
            } message: { message in
                Text(message)
            }
            .sheet(isPresented: $controls.isRetrainSheetPresented) {
                RetrainSheet(model: model) { controls.isRetrainSheetPresented = false }
            }
            .exportCommands(model: model, viewport: viewport)
            .onAppear { controls.activate() }
            .onDisappear { [shell] in
                controls.deactivate()
                shell.stageSubtitle = nil
            }
            .onChange(of: subtitle, initial: true) { [shell] _, subtitle in
                shell.stageSubtitle = subtitle
            }
            .onChange(of: model.currentProjectURL) { _, _ in
                controls.alert = nil
            }
            .onChange(of: stage.isEditingCrop) { [shell] _, editing in
                if editing, !shell.inspector.isPresented { shell.inspector.setPresented(true) }
            }
            .onChange(of: isUnavailable, initial: true) { _, unavailable in
                if unavailable { stageContentReady() }
            }
    }

    private var shareFailureIsPresented: Binding<Bool> {
        let model = model
        return Binding(
            get: { model.shareStatusIsError && model.shareStatusMessage != nil },
            set: { if !$0 { Self.clearShareFailure(model) } }
        )
    }

    private static func clearShareFailure(_ model: AppModel) {
        model.shareStatusMessage = nil
        model.shareStatusIsError = false
    }

    private var subtitle: StageSubtitle? {
        if stage.isLoadingFinalSplat, !stage.isOpeningProject {
            return StageSubtitle(ViewerOpeningLine.text)
        }
        if let coverage = model.resultPartialCoverage {
            return StageSubtitle(
                ViewerView.placedSubtitle(coverage),
                help: ViewerView.partialCoverageMessage(coverage),
                isWarning: true
            )
        }
        return nil
    }

    private var isUnavailable: Bool {
        model.displayedOutputURL == nil || model.currentProjectURL == nil
            || !model.hasResolvedViewerPresentation
    }

    @ViewBuilder
    private var canvas: some View {
        if isUnavailable {
            unavailable
        } else {
            ZStack {
                Color.clear
                    .overlay(alignment: .topLeading) {
                        if controls.isComparing, let frame = controls.lockFrame, let rect = viewport.lockedImageRect {
                            PhotoComparison(
                                controls: controls,
                                frame: frame,
                                rect: rect,
                                isInverted: viewport.isLockedCameraInverted
                            )
                        }
                    }
                if let frame = stage.unplacedSelection {
                    UnplacedPhoto(frame: frame, name: stage.displayName(of: frame)) { [weak stage] in
                        stage?.selectedFrameName = nil
                    }
                    .transition(.opacity)
                }
                if stage.isOpeningProject {
                    StagePoster(projectURL: model.currentProjectURL)
                        .transition(.opacity)
                }
                ViewerLoadStatus(controller: viewport.controller) {
                    viewport.retryFailedLoad()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Theme.Motion.dissolve, value: stage.isOpeningProject)
            .animation(Theme.Motion.dissolve, value: stage.unplacedSelection?.name)
        }
    }

    private var unavailable: some View {
        CanvasUnavailableView(title: SplatViewerController.openFailureTitle)
    }
}

struct ResultInfoBar: View {
    @EnvironmentObject private var model: AppModel
    let controls: ResultStageControls
    @ObservedObject var controller: SplatViewerController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isUprightHintDismissed = false

    private enum Notice: Hashable {
        case previousResult
        case uprightHint
        case sortFailure
    }

    private var notice: Notice? {
        if model.isShowingPreviousResult { return .previousResult }
        if showsUprightHint { return .uprightHint }
        return controller.sortFailureMessage == nil ? nil : .sortFailure
    }

    var body: some View {
        MotionMirror(value: notice, animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)) { shown in
            VStack(spacing: 0) {
                if let shown {
                    ZStack {
                        content(shown)
                            .id(shown)
                            .transition(.opacity)
                    }
                    .animation(Theme.Motion.dissolve, value: shown)
                    .transition(Theme.Motion.revealTransition(edge: .top, reduceMotion: reduceMotion))
                }
            }
            .clipped()
        }
        .onChange(of: model.currentProjectURL) { _, _ in
            isUprightHintDismissed = false
        }
    }

    @ViewBuilder
    private func content(_ notice: Notice) -> some View {
        switch notice {
        case .previousResult:
            CanvasInfoBar(
                systemImage: "arrow.uturn.backward",
                message: ViewerView.previousResultBanner(for: model.previousResultAttemptOutcome ?? .failed)
            )
            .accessibilityIdentifier("result.previousResultBanner")
        case .uprightHint:
            CanvasInfoBar(
                message: ViewerView.uprightHint,
                actionTitle: "Flip Upright",
                action: { [controls, model] in controls.setUprightFlip(true, model: model) },
                onDismiss: { isUprightHintDismissed = true }
            )
            .accessibilityIdentifier("result.uprightHint")
        case .sortFailure:
            ViewerSortFailureNotice(controller: controller)
        }
    }

    private var showsUprightHint: Bool {
        !isUprightHintDismissed
            && model.resultOrientationStatus == .unresolved
            && !model.resultHasStoredOpeningCamera
            && model.resultAllowsUprightFlip
            && !model.currentViewerPreferences.isUprightFlipActive
    }
}

@MainActor
final class WeakViewport {
    weak var value: ViewportModel?

    init(_ value: ViewportModel?) {
        self.value = value
    }
}

private struct ResultToolbar: ToolbarContent {
    @ObservedObject var model: AppModel
    @ObservedObject var controls: ResultStageControls
    let viewport: WeakViewport

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            ResultSubjectToggle(controls: controls)
            ResultDisplayMenu(controls: controls)
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItem(placement: .automatic) {
            ResultExportControl(model: model, viewport: viewport)
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItemGroup(placement: .automatic) {
            ResultPhotosPaneButton(controls: controls)
            StageInspectorToggle(identifier: "result.inspector")
        }
        ToolbarTrailingMargin()
    }
}

private struct ResultPhotosPaneButton: View {
    @ObservedObject var controls: ResultStageControls

    var body: some View {
        let scene = controls.scene
        let noun = scene?.stillsAreVideoFrames == true ? "Frames" : "Photos"
        Button {
            controls.toggleFrames()
        } label: {
            Label(noun, systemImage: "rectangle.bottomthird.inset.filled")
        }
        .help("\(scene?.showsFilmstrip == true ? "Hide" : "Show") \(noun) (V)")
        .accessibilityValue(scene?.showsFilmstrip == true ? "Shown" : "Hidden")
        .accessibilityIdentifier("result.photos")
    }
}

private struct ResultSubjectToggle: View {
    @ObservedObject var controls: ResultStageControls

    var body: some View {
        let controls = controls
        let scene = controls.scene
        let isOn = scene?.isFocusOn ?? false
        Button {
            _ = controls.toggleFocus()
        } label: {
            Label("Subject Only", systemImage: isOn ? "square.dashed.inset.filled" : "square.dashed")
                .contentTransition(.symbolEffect(.replace))
        }
        .disabled(scene?.isFocusAvailable != true || scene?.isEditingCrop == true)
        .help(scene?.isFocusAvailable == false ? "Needs a capture that circles its subject" : "Subject Only (B)")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier("result.subject")
    }
}

private struct ResultDisplayMenu: View {
    @ObservedObject var controls: ResultStageControls

    var body: some View {
        let controls = controls
        let scene = controls.scene
        let mode = scene?.renderMode ?? .splat
        Menu {
            Picker("Mode", selection: Binding(
                get: { controls.scene?.renderMode ?? .splat },
                set: { controls.setRenderMode($0) }
            )) {
                ForEach(ViewerStageKey.modeOrder, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Toggle("Cameras", isOn: Binding(
                get: { controls.scene?.showsCameras ?? false },
                set: { controls.setCameras($0, byError: false) }
            ))
            .disabled(scene?.canShowCameras != true)
            Toggle("Cameras by Error", isOn: Binding(
                get: { controls.showsCamerasByError },
                set: { controls.setCameras($0, byError: true) }
            ))
            .disabled(!controls.canTintCamerasByError)
            Toggle("Sparse Points", isOn: Binding(
                get: { controls.scene?.showsPoints ?? false },
                set: { controls.scene?.showsPoints = $0 }
            ))
            .disabled(scene?.canShowCameras != true)
        } label: {
            ViewMenuLabel()
        }
        .help("View")
        .accessibilityLabel("View")
        .accessibilityValue(mode.title)
        .accessibilityIdentifier("result.display")
    }
}

private struct ResultExportControl: View {
    @ObservedObject var model: AppModel
    let viewport: WeakViewport
    @State private var showsProgress = false

    var body: some View {
        let renderingVideo = model.shareVideoProgress != nil
        ShareToolbarButton(
            isEnabled: renderingVideo || (model.displayedOutputURL != nil && model.canExportStage),
            isBusy: model.isPreparingShare && !showsProgress,
            choices: renderingVideo ? [] : choices,
            onActivate: { _ in showsProgress = true }
        )
        .popover(isPresented: $showsProgress, arrowEdge: .bottom) {
            ShareVideoProgress(model: model)
        }
        .onChange(of: model.shareVideoProgress == nil) { _, isDone in
            if isDone { showsProgress = false }
        }
    }

    private var choices: [ShareToolbarChoice] {
        let model = model
        let viewport = viewport
        let showProgress = $showsProgress
        let canExport = model.canExportStage
        func export(_ title: String, _ id: String, _ kind: ExportOptions.Kind) -> ShareToolbarChoice {
            ShareToolbarChoice(title: title, identifier: id, isEnabled: canExport, latches: false) { _ in
                model.presentExport(kind)
                return true
            }
        }
        return [
            export("Export Splat…", "result.exportSplat", .splat),
            export("Export Video…", "result.exportVideo", .video),
            export("Export Image…", "result.exportImage", .image),
            ShareToolbarChoice(title: "Share Image…", identifier: "result.shareImage", startsGroup: true) { anchor in
                guard let live = viewport.value, let view = SplatExportView(viewport: live) else { return false }
                model.requestCurrentImageShare(from: anchor, view: view)
                return true
            },
            ShareToolbarChoice(title: "Share Video…", identifier: "result.shareVideo") { anchor in
                guard let live = viewport.value, let view = SplatExportView(viewport: live) else { return false }
                model.requestCurrentVideoShare(from: anchor, view: view)
                guard model.shareVideoProgress != nil else { return false }
                showProgress.wrappedValue = true
                return true
            },
            ShareToolbarChoice(title: "Share Splat File…", identifier: "result.shareSplat") { anchor in
                model.requestCurrentSplatShare(from: anchor)
                return true
            },
        ]
    }
}

private struct UnplacedPhoto: View {
    let frame: StageFrame
    let name: String
    let onDismiss: () -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    static let maxPixelSize = 2_560

    var body: some View {
        VStack(spacing: Theme.Spacing.medium) {
            Group {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .transition(.opacity)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(Self.reason(frame))
                .font(.system(size: Theme.FontSize.body))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .padding(Theme.Spacing.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 4).onChanged { _ in onDismiss() })
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(Self.reason(frame))
        .accessibilityAddTraits(.isImage)
        .accessibilityIdentifier("result.unplacedPhoto")
        .task(id: frame.imageURL) {
            guard let url = frame.imageURL else { return }
            let started = Date()
            let loaded = await StageThumbnails.image(at: url, maxPixelSize: Self.maxPixelSize)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) { image = loaded }
        }
    }

    nonisolated static func reason(_ frame: StageFrame) -> String {
        guard let reason = frame.failureReason, reason != .unknown else { return "Not placed" }
        let phrase = StageFrame.reasonPhrase(reason)
        return phrase.prefix(1).uppercased() + phrase.dropFirst()
    }
}

private struct ShareVideoProgress: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: Theme.Spacing.medium) {
            ProgressView(value: model.shareVideoProgress ?? 0)
                .progressViewStyle(.linear)
                .frame(width: 160)
                .accessibilityLabel("Rendering video")
            Button("Cancel") { model.cancelSharing() }
                .controlSize(.small)
        }
        .padding(Theme.Spacing.medium)
    }
}

struct RetrainSheet: View {
    @ObservedObject var model: AppModel
    let dismiss: () -> Void
    @State private var profile: DetailProfile = .balanced

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Sheet.margin) {
            Text("Retrain “\(model.stageTitle)”")
                .font(.system(size: Theme.FontSize.lede, weight: .semibold))
                .lineLimit(2)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Theme.Sheet.labelSpacing, verticalSpacing: Theme.Sheet.rowSpacing) {
                GridRow {
                    Text("Quality:")
                        .gridColumnAlignment(.trailing)
                        .accessibilityHidden(true)
                    Picker("Quality", selection: $profile) {
                        ForEach([DetailProfile.fast, .balanced, .highDetail], id: \.self) { detail in
                            Text(RunOptionLabels.detailLabel(detail))
                                .tag(detail)
                                .disabled(!RunPlanResolver.supports(detail: detail, memoryGB: model.hardwareProfile.memoryGB))
                        }
                    }
                    .sheetPopUp()
                    .accessibilityLabel("Quality")
                    .accessibilityIdentifier("result.retrainDetail")
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Retrain") {
                    dismiss()
                    if let projectURL = model.currentProjectURL {
                        model.retrainProject(at: projectURL, profile: profile)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canRetrainResult)
                .accessibilityIdentifier("result.retrainConfirm")
            }
        }
        .padding(Theme.Sheet.margin)
        .frame(width: Theme.Result.retrainSheetWidth)
        .onAppear { profile = model.resultRetrainProfile }
    }
}
