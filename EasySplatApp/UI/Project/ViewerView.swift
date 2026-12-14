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
        "\(coverage.registered.formatted()) of \(coverage.total.formatted()) photos placed"
    }

    nonisolated static func partialCoverageMessage(
        _ coverage: (registered: Int, total: Int, separateGroupViewCount: Int)
    ) -> String {
        if coverage.separateGroupViewCount > 1 {
            return "\(coverage.separateGroupViewCount.formatted()) photos form a separate group. To include them, start a New Splat with photos that bridge the two areas."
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
        case .interrupted, .trainerChanged:
            "Run interrupted. Showing the previous result."
        }
    }
}

// observes only the controls and the model; the canvas below observes the scene
private struct ResultChrome: View {
    @EnvironmentObject private var model: AppModel
    let stage: StageScene
    let shell: WindowShellState
    @Environment(\.stageContentReady) private var stageContentReady
    @ObservedObject var controls: ResultStageControls
    let viewport: ViewportModel

    var body: some View {
        let canExportOutput = model.displayedOutputURL != nil && model.canExportStage
        let isPreparingShare = model.isPreparingShare
        let isRenderingVideo = model.shareVideoProgress != nil
        let isShowingPreviousResult = model.isShowingPreviousResult
        ResultCanvas(
            stage: stage,
            shell: shell,
            controls: controls,
            viewport: viewport,
            isUnavailable: isUnavailable,
            projectURL: model.currentProjectURL,
            partialCoverage: model.resultPartialCoverage.map { ResultCoverage($0) }
        )
        .toolbar {
            ResultToolbar(
                model: model,
                controls: controls,
                state: controls.toolbar,
                viewport: controls.weakViewport,
                canExportOutput: canExportOutput,
                isPreparingShare: isPreparingShare,
                isRenderingVideo: isRenderingVideo,
                isShowingPreviousResult: isShowingPreviousResult
            )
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
        .onChange(of: model.currentProjectURL) { _, _ in
            controls.alert = nil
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
        model.clearShareStatus()
    }

    private var isUnavailable: Bool {
        model.displayedOutputURL == nil || model.currentProjectURL == nil
            || !model.hasResolvedViewerPresentation
    }
}

private struct ResultCoverage: Equatable {
    var registered: Int
    var total: Int
    var separateGroupViewCount: Int

    init(_ coverage: (registered: Int, total: Int, separateGroupViewCount: Int)) {
        registered = coverage.registered
        total = coverage.total
        separateGroupViewCount = coverage.separateGroupViewCount
    }

    var tuple: (registered: Int, total: Int, separateGroupViewCount: Int) {
        (registered, total, separateGroupViewCount)
    }
}

private struct ResultCanvas: View {
    @ObservedObject var stage: StageScene
    let shell: WindowShellState
    @ObservedObject var controls: ResultStageControls
    let viewport: ViewportModel
    let isUnavailable: Bool
    let projectURL: URL?
    let partialCoverage: ResultCoverage?
    @State private var openedForCrop = false

    var body: some View {
        canvas
            .onChange(of: subtitle, initial: true) { [shell] _, subtitle in
                shell.stageSubtitle = subtitle
            }
            .onChange(of: stage.isEditingCrop) { [shell] _, editing in
                let inspector = shell.inspector
                if editing {
                    guard !inspector.isPresented else { return }
                    inspector.setPresented(true, remember: false)
                    openedForCrop = inspector.isPresented
                } else if openedForCrop {
                    openedForCrop = false
                    // a toggle during the edit is the user's choice; leave it
                    if !inspector.rememberedVisibility { inspector.setPresented(false, remember: false) }
                }
            }
            .onDisappear { [shell] in
                guard openedForCrop else { return }
                openedForCrop = false
                if !shell.inspector.rememberedVisibility { shell.inspector.setPresented(false, remember: false) }
            }
    }

    private var subtitle: StageSubtitle? {
        if stage.isLoadingFinalSplat, !stage.isOpeningProject {
            return StageSubtitle(ViewerOpeningLine.text)
        }
        if let coverage = partialCoverage?.tuple {
            return StageSubtitle(
                ViewerView.placedSubtitle(coverage),
                help: ViewerView.partialCoverageMessage(coverage),
                isWarning: true
            )
        }
        return nil
    }

    @ViewBuilder
    private var canvas: some View {
        if isUnavailable {
            unavailable
        } else {
            ZStack {
                Color.clear
                    .overlay(alignment: .topLeading) {
                        ComparisonLayer(controls: controls, viewport: viewport)
                    }
                if stage.shownSplatCount == 0, stage.isFocusOn, !stage.isEditingCrop,
                   !controls.isComparing, stage.unplacedSelection == nil, !stage.isOpeningProject {
                    EmptyStateView(message: ExportRequestError.nothingKept.localizedDescription, actionTitle: "Show All") {
                        controls.toggleFocus()
                    }
                }
                if let frame = stage.unplacedSelection {
                    UnplacedPhoto(frame: frame, name: stage.displayName(of: frame)) { [weak stage] in
                        stage?.dismissUnplacedPhoto()
                    }
                    .id(frame.imageURL)
                    .transition(.opacity)
                }
                if stage.isOpeningProject {
                    StagePoster(projectURL: projectURL)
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

// the only result view that follows the viewport's publishes
private struct ComparisonLayer: View {
    @ObservedObject var controls: ResultStageControls
    @ObservedObject var viewport: ViewportModel

    var body: some View {
        if controls.isComparing, let frame = controls.lockFrame, let rect = viewport.lockedImageRect {
            PhotoComparison(
                controls: controls,
                wipe: controls.wipe,
                frame: frame,
                rect: rect,
                isInverted: viewport.isLockedCameraInverted,
                isHoldingPhoto: controls.isHoldingPhoto
            )
        }
    }
}

struct ResultInfoBar: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var controls: ResultStageControls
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
            let outcome = model.previousResultAttemptOutcome ?? .failed
            CanvasInfoBar(
                systemImage: "arrow.uturn.backward",
                message: ViewerView.previousResultBanner(for: outcome),
                actionTitle: outcome.actionTitle,
                action: {
                    guard model.isShowingPreviousResult, let url = model.currentProjectURL,
                          let project = model.displayedProject else { return }
                    controls.commitFocusedFields()
                    model.resumeProject(at: url, expected: project, restartIncompatibleTraining: outcome == .trainerChanged)
                }
            )
            .disabled(!model.canStartRun || model.isPreparingShare || model.isShareSheetActive
                || controls.toolbar.isEditingCrop || controls.toolbar.isEditingRotation)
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
    let model: AppModel
    let controls: ResultStageControls
    let state: ResultToolbarSnapshot
    let viewport: WeakViewport
    let canExportOutput: Bool
    let isPreparingShare: Bool
    let isRenderingVideo: Bool
    let isShowingPreviousResult: Bool

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            ResultSubjectToggle(controls: controls, state: state)
            ResultDisplayMenu(controls: controls, state: state)
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItem(placement: .automatic) {
            ResultExportControl(
                model: model, viewport: viewport,
                isReady: state.canExportSplat && canExportOutput, canPublishView: state.canPublishView,
                isPreparingShare: isPreparingShare, isRenderingVideo: isRenderingVideo
            )
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        ToolbarItemGroup(placement: .automatic) {
            if !isShowingPreviousResult {
                ResultPhotosPaneButton(controls: controls, state: state)
            }
            StageInspectorToggle(identifier: "result.inspector")
        }
        ToolbarTrailingMargin()
    }
}

private struct ResultPhotosPaneButton: View {
    let controls: ResultStageControls
    let state: ResultToolbarSnapshot

    var body: some View {
        let controls = controls
        let noun = state.stillsAreVideoFrames ? "Frames" : "Photos"
        Button {
            controls.toggleFrames()
        } label: {
            Label(noun, systemImage: "rectangle.bottomthird.inset.filled")
        }
        .help("\(state.showsFilmstrip ? "Hide" : "Show") \(noun) (V)")
        .accessibilityValue(state.showsFilmstrip ? "Shown" : "Hidden")
        .accessibilityIdentifier("result.photos")
        .disabled(!state.canToggleFrames)
    }
}

private struct ResultSubjectToggle: View {
    let controls: ResultStageControls
    let state: ResultToolbarSnapshot

    var body: some View {
        let controls = controls
        let isOn = state.isFocusOn
        Button {
            _ = controls.toggleFocus()
        } label: {
            Label("Subject Only", systemImage: isOn ? "square.dashed.inset.filled" : "square.dashed")
                .contentTransition(.symbolEffect(.replace))
        }
        .disabled(!state.isFocusAvailable || state.isEditingCrop)
        .help(controls.scene != nil && !state.isFocusAvailable ? "Needs a capture that circles its subject" : "Subject Only (B)")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier("result.subject")
    }
}

private struct ResultDisplayMenu: View {
    let controls: ResultStageControls
    let state: ResultToolbarSnapshot

    var body: some View {
        let controls = controls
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
            .disabled(!state.canShowCameras)
            Toggle("Cameras by Error", isOn: Binding(
                get: { controls.showsCamerasByError },
                set: { controls.setCameras($0, byError: true) }
            ))
            .disabled(!state.canTintCamerasByError)
            Toggle("Sparse Points", isOn: Binding(
                get: { controls.scene?.showsPoints ?? false },
                set: { controls.scene?.showsPoints = $0 }
            ))
            .disabled(!state.canShowCameras)
        } label: {
            ViewMenuLabel()
        }
        .help("View")
        .accessibilityLabel("View")
        .accessibilityValue(state.renderMode.title)
        .accessibilityIdentifier("result.display")
    }
}

private struct ResultExportControl: View {
    let model: AppModel
    let viewport: WeakViewport
    let isReady: Bool
    let canPublishView: Bool
    let isPreparingShare: Bool
    let isRenderingVideo: Bool
    @State private var showsProgress = false

    var body: some View {
        ShareToolbarButton(toolbarState: toolbarState)
            .popover(isPresented: $showsProgress, arrowEdge: .bottom) {
                ShareVideoProgress(model: model)
            }
            .onChange(of: isRenderingVideo) { _, isRendering in
                if !isRendering { showsProgress = false }
            }
    }

    private var toolbarState: ShareToolbarState {
        if isRenderingVideo {
            return .showingProgress(onActivate: { _ in showsProgress = true })
        }
        if isPreparingShare && !showsProgress {
            return .busy
        }
        return isReady ? .ready(choices) : .disabled
    }

    private var choices: [ShareToolbarChoice] {
        let model = model
        let viewport = viewport
        let showProgress = $showsProgress
        func export(_ title: String, _ id: String, _ kind: ExportOptions.Kind) -> ShareToolbarChoice {
            ShareToolbarChoice(title: title, identifier: id) { _ in
                model.presentExport(kind)
                return true
            }
        }
        let splat = export("Export Splat…", "result.exportSplat", .splat)
        guard canPublishView else { return [splat] }
        return [
            splat,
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
                guard let live = viewport.value else { return false }
                model.requestCurrentSplatShare(from: anchor, viewport: live)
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
    @State private var area: CGSize = .zero

    static let maxPixelSize = 4_096
    static let pixelBucket = 256

    private struct LoadKey: Equatable {
        var url: URL?
        var pixels: Int
    }

    // the longest edge of the image area in pixels, in steps so a resize does not decode per frame
    private var pixels: Int {
        let longest = max(area.width, area.height) * displayScale
        guard longest.isFinite, longest > 0 else { return 0 }
        let bucket = CGFloat(Self.pixelBucket)
        return min(Self.maxPixelSize, Int((longest / bucket).rounded(.up)) * Self.pixelBucket)
    }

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
            .onGeometryChange(for: CGSize.self) { $0.size } action: { area = $0 }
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
        .task(id: LoadKey(url: frame.imageURL, pixels: pixels)) {
            let pixels = pixels
            guard let url = frame.imageURL, pixels > 0 else { return }
            if image != nil {
                // a resize: wait for the size to settle before decoding again
                try? await Task.sleep(for: Theme.Result.comparisonResizeSettle)
                guard !Task.isCancelled else { return }
            }
            let started = Date()
            // the view holds the only reference, so a large photo never crowds out the thumbnail cache
            let loaded = await ThumbnailDecodeQueue.shared.run(.interactive) {
                CaptureThumbnailLoader.downsampledImage(at: url, maxPixelSize: pixels)
            }
            guard !Task.isCancelled, let loaded else { return }
            if image == nil {
                withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) { image = loaded }
            } else {
                image = loaded
            }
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
                if let project = model.displayedResultLiveProject, let input = model.currentInput,
                   let limit = model.retrainOptions(
                       profile, from: project.requestedRunOptions, input: input, photoCount: project.retainedPhotoCount
                   ).subsetLimit {
                    GridRow {
                        Text("Photos:")
                        Text("Up to \(limit.formatted()) of \(project.retainedPhotoCount.formatted())")
                    }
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
