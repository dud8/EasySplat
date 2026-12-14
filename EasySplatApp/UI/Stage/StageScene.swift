import Combine
import CoreGraphics
import EasySplatCore
import Foundation
import MetalSplatter
import Observation
import simd

@MainActor
@Observable
final class StageHoverState {
    var frameName: String?
}

struct StageSplatSource: Equatable {
    var url: URL
    var configuration: SplatViewerSceneConfiguration
    var reloadToken: Int = 0
    var isPrevious = false
    var retainedCapture: ViewerPreferences.RetainedCapture?

    static func viewerBounds(_ bounds: SplatSceneBounds?) -> ViewerSceneBounds? {
        guard let bounds, bounds.radius.isFinite, bounds.radius > 0,
              bounds.center.x.isFinite, bounds.center.y.isFinite, bounds.center.z.isFinite else {
            return nil
        }
        return ViewerSceneBounds(
            center: SIMD3<Float>(Float(bounds.center.x), Float(bounds.center.y), Float(bounds.center.z)),
            radius: Float(bounds.radius)
        )
    }
}

struct StageFocusContext: Equatable {
    var preference: ViewerFocusPreference?
    var leveling: ViewerLeveling?
    var automaticLeveling: ViewerLeveling?
    var openingView: ViewerOpeningView?
}

enum StageViewerEdit: Equatable {
    case focus(ViewerFocusPreference)
    case leveling(ViewerLeveling?)
    case automaticLeveling(ViewerLeveling?)
    case openingView(ViewerOpeningView?)
}

enum StageSplatPresence: Equatable {
    case none
    case preview
    case final
    case finalFailed
}

struct StageLivePreview: Equatable {
    var url: URL
    var publication: Int
    var bounds: ViewerSceneBounds
}

enum StageBinding: Equatable {
    case none
    case finishedProject(URL)
    case liveRun(URL)

    var projectURL: URL? {
        switch self {
        case .none: nil
        case .finishedProject(let url), .liveRun(let url): url
        }
    }
}

@MainActor
final class StageScene: ObservableObject {
    let viewport: ViewportModel

    @Published private(set) var binding: StageBinding = .none
    @Published private(set) var frames: [StageFrame] = [] {
        didSet { indexFrames() }
    }
    // derived from frames in its didSet, so they never disagree with it and need no publish of their own
    private(set) var frameStandings: [String: StageFrameStanding] = [:]
    private(set) var typicalFrameAspect: CGFloat = StageFilmstripMetrics.fallbackAspectRatio
    @Published private(set) var canShowCameras = false
    @Published private var cameraVisibility = StageTuning.showsCamerasWhileSolving
    @Published private var pointVisibility = StageTuning.showsPointsWhileSolving
    @Published var cameraTintMode: StageCameraTintMode = .uniform {
        didSet {
            guard cameraTintMode != oldValue else { return }
            refreshOverlay()
        }
    }
    @Published var renderMode: SplatRenderMode = .splat {
        didSet { viewport.renderMode = renderMode }
    }
    @Published private var filmstripVisible = false
    @Published var selectedFrameName: String? {
        didSet {
            guard selectedFrameName != oldValue else { return }
            viewport.selectedCameraID = selectedFrameName.flatMap { frame(named: $0)?.cameraID }
            updateFrustumImages()
        }
    }
    let hoverState = StageHoverState()
    var hoveredFrameName: String? { hoverState.frameName }
    @Published private(set) var lockedFrame: StageFrame?
    @Published private(set) var previewNotice: StagePreviewNotice?
    @Published private(set) var telemetry: TrainingTelemetry?
    @Published private(set) var usesTrainingIntrinsics = false
    @Published private(set) var splatPresence: StageSplatPresence = .none
    @Published private(set) var isFocusAvailable = false
    @Published private(set) var isFocusOn = false
    @Published private(set) var focusBounds: SplatFocusBounds?
    // guide-only handle/drag fields live in editMode so hover/drag redraws never wake SwiftUI;
    // mode and draft changes emit objectWillChange explicitly before mutating
    var editMode: StageEditMode = .none
    var splatCountState: SplatCountState = .unavailable
    #if DEBUG
    var testingSplatCount: Int?
    #endif
    @Published var traceTable: SplatTraceTable?
    @Published var sessionFocus: ViewerFocusPreference?
    @Published var sessionLevel: ViewerLevel?
    @Published var sessionOpeningViewOverride: OpeningViewOverride = .inherited
    // read only by the guide and its fade, so it stays out of SwiftUI
    var levelGridFade: LevelGridFade?
    var onViewerEdit: ((URL, StageViewerEdit) -> Void)?
    var traceTableTask: Task<Void, Never>?
    weak var cleanupUndoManager: UndoManager?
    var pendingUndo: StageCleanupSnapshot?
    var cropUndoTokens: [StageUndoToken] = []
    var rotationUndoTokens: [StageUndoToken] = []

    var isHalted: Bool { choreography.isHalted }
    var isOpeningProject: Bool {
        switch splatLoad {
        case .finalPreparing(let showsPoster, _), .finalLoading(let showsPoster): showsPoster
        case .idle, .preview, .finalFailed: false
        }
    }
    var isLoadingFinalSplat: Bool {
        switch splatLoad {
        case .finalPreparing, .finalLoading: true
        case .idle, .preview, .finalFailed: false
        }
    }
    var isEditingCrop: Bool {
        if case .crop = editMode { return true }
        return false
    }
    var cropDraft: SplatFocusBounds? {
        if case .crop(let edit) = editMode { return edit.draft }
        return nil
    }
    var activeCropHandle: SplatCropHandle? {
        if case .crop(let edit) = editMode { return edit.activeHandle }
        return nil
    }
    var hoveredCropHandle: SplatCropHandle? {
        if case .crop(let edit) = editMode { return edit.hoveredHandle }
        return nil
    }
    var cropEditStart: StageCropEditStart? {
        if case .crop(let edit) = editMode { return edit.start }
        return nil
    }
    var cropDrag: StageCropDrag? {
        if case .crop(let edit) = editMode { return edit.drag }
        return nil
    }
    var isEditingRotation: Bool {
        if case .rotation = editMode { return true }
        return false
    }
    var rotationDraft: ViewerLevel? {
        if case .rotation(let edit) = editMode { return edit.draft }
        return nil
    }
    var activeRotationAxis: SplatRotationAxis? {
        if case .rotation(let edit) = editMode { return edit.activeAxis }
        return nil
    }
    var hoveredRotationAxis: SplatRotationAxis? {
        if case .rotation(let edit) = editMode { return edit.hoveredAxis }
        return nil
    }
    var rotationEditStart: StageRotationEditStart? {
        if case .rotation(let edit) = editMode { return edit.start }
        return nil
    }
    var rotationDrag: StageRotationDrag? {
        if case .rotation(let edit) = editMode { return edit.drag }
        return nil
    }
    var shownSplatCount: Int? {
        switch splatCountState {
        case .unavailable, .failed: nil
        case .counting(_, _, let lastKnown, _): lastKnown
        case .ready(_, let shown, _): shown
        }
    }
    var totalSplatCount: Int? {
        switch splatCountState {
        case .unavailable: nil
        case .counting(_, let total, _, _), .ready(_, _, let total), .failed(_, let total): total
        }
    }
    var countedFilter: SplatFilter? {
        switch splatCountState {
        case .unavailable: nil
        case .counting(let filter, _, _, _), .ready(let filter, _, _), .failed(let filter, _): filter
        }
    }
    var cropCountTask: Task<Void, Never>? {
        if case .counting(_, _, _, let task) = splatCountState { return task }
        return nil
    }
    var levelGridActivity: Date? { levelGridFade?.activity }
    var focusContext = StageFocusContext() {
        didSet {
            guard focusContext != oldValue else { return }
            syncFocus()
        }
    }
    var onFocusModeChanged: ((URL, ViewerFocusPreference.Mode) -> Void)?
    var onPreviewLoadFailed: ((String) -> Void)?
    // set while a pipeline run holds the machine, so cleanup counts leave it most of the cores
    var isPipelineRunActive = false
    // the main window can't be seen; mapper snapshots wait and only the newest is shown on wake
    var isDormant = false {
        didSet { if !isDormant, oldValue { wake() } }
    }

    var showsFilmstrip: Bool {
        get { filmstripVisible }
        set {
            if !newValue { dismissUnplacedPhoto() }
            filmstripChoice = FilmstripChoice(projectURL: binding.projectURL, shows: newValue)
            syncFilmstrip()
        }
    }

    nonisolated static func defaultShowsFilmstrip(isLiveRun: Bool, trainingHasStarted: Bool) -> Bool {
        isLiveRun && !trainingHasStarted
    }

    nonisolated static func isTrainingOrLater(_ stage: PipelineStage?) -> Bool {
        switch stage {
        case .trainSplat, .exportSplat, .done: true
        default: false
        }
    }

    var showsCameras: Bool {
        get { cameraVisibility }
        set { apply(.userSetCameras(newValue)) }
    }

    var showsPoints: Bool {
        get { pointVisibility }
        set { apply(.userSetPoints(newValue)) }
    }

    var reducesMotion: Bool {
        get { viewport.reducesMotion }
        set { viewport.reducesMotion = newValue }
    }

    private(set) var choreography = StageChoreography()
    private var store: LiveRunStore?
    private var storeObservation: AnyCancellable?
    private var lockObservation: AnyCancellable?
    private var tracked = TrackedStoreState()
    // Combine @Published fires on willSet, so reading store.state inside sink returns the old
    // value while this cached snapshot has the new one
    private var liveState: LiveRunState?
    var bindToken = 0

    private var frameNames: [String] = []
    private var imageURLs: [String: URL] = [:]
    private var exactComparisonURLs: [String: URL] = [:]
    private var projectData: StageProjectData?
    private var overlaySource: SparseSceneSnapshot?
    private var overlay: ViewerOverlayScene?
    private var overlayBounds: ViewerSceneBounds?
    private var pendingRawSnapshot: PendingSnapshot = .none
    private var framesNeedRebuild = false
    private var cameraIDsByName: [String: Int] = [:]
    private var frameIndexByName: [String: Int] = [:]
    private var frameIndexByCameraID: [Int: Int] = [:]

    private var livePreview: StageLivePreview?
    private var finalSplat: StageSplatSource?
    var finalSceneBounds: ViewerSceneBounds? { finalSplat?.configuration.bounds }
    private var splatLoad: SplatLoadState = .idle
    private var previewHasAppeared = false
    private var trainingHasStarted = false
    private var frameSources: [String: StageFrameSource] = [:]
    private var filmstripChoice: FilmstripChoice?

    private struct FilmstripChoice {
        var projectURL: URL?
        var shows: Bool
    }
    private var placementMoveCount = 0
    private var preLockPose: (pose: ViewerCameraPose, verticalFOV: Float, orbitDistance: Float)?
    var automaticLevelBaseline: ViewerLevel?
    private var finalOpeningDirection: SIMD3<Float>?
    private var userDirectedCamera = false

    private var hasFramedPreview = false
    var focusPhase: StageFocusPhase = .none

    struct PreviewFocus {
        var bounds: SplatFocusBounds?
        var home: ViewerOpeningCamera?
        var sceneUp: SIMD3<Float>
    }

    struct LiveFocusData {
        var source: SplatFocusSource?
        var captureOpening: ViewerOpeningCamera?
        var sceneUp: SIMD3<Float>
        var splat: PreviewLoadRequest
        var override: Bool?
    }

    enum StageFocusPhase {
        case none
        case previewLoading(task: Task<Void, Never>)
        case previewLoaded(PreviewFocus?)
        case held(LiveFocusData)
        case live(LiveFocusData)
    }

    enum OpeningViewOverride: Equatable {
        case inherited
        case cleared
        case custom(ViewerOpeningCamera)
    }

    enum PendingSnapshot: Equatable {
        case none
        case show(framesCamera: Bool)
    }

    enum SplatLoadState {
        case idle
        case preview(publication: Int)
        case finalPreparing(showsPoster: Bool, task: Task<Void, Never>)
        case finalLoading(showsPoster: Bool)
        case finalFailed

        var showsPoster: Bool {
            switch self {
            case .finalPreparing(let shows, _), .finalLoading(let shows): shows
            case .idle, .preview, .finalFailed: false
            }
        }
    }

    var focusSource: SplatFocusSource? {
        switch focusPhase {
        case .live(let data), .held(let data): data.source
        case .none, .previewLoading, .previewLoaded: nil
        }
    }
    var focusCaptureOpening: ViewerOpeningCamera? {
        switch focusPhase {
        case .live(let data), .held(let data): data.captureOpening
        case .none, .previewLoading, .previewLoaded: nil
        }
    }
    var focusSceneUp: SIMD3<Float> {
        switch focusPhase {
        case .live(let data), .held(let data): data.sceneUp
        case .previewLoaded(let preview): preview?.sceneUp ?? ViewerSceneLevel.canonicalUp
        case .none, .previewLoading: ViewerSceneLevel.canonicalUp
        }
    }
    var isFocusLive: Bool {
        if case .live = focusPhase { return true }
        return false
    }
    var focusOverride: Bool? {
        get {
            switch focusPhase {
            case .live(let data), .held(let data): data.override
            case .none, .previewLoading, .previewLoaded: nil
            }
        }
        set {
            switch focusPhase {
            case .live(var data):
                data.override = newValue
                focusPhase = .live(data)
            case .held(var data):
                data.override = newValue
                focusPhase = .held(data)
            case .none, .previewLoading, .previewLoaded:
                break
            }
        }
    }
    private var previewFocus: PreviewFocus? {
        if case .previewLoaded(let focus) = focusPhase { return focus }
        return nil
    }
    var isCleanupSuspended = false {
        didSet {
            guard isCleanupSuspended != oldValue else { return }
            syncFocus()
        }
    }
    private var dataTask: Task<Void, Never>?
    private var frameListTask: Task<Void, Never>?
    private var thumbnailTasks: [Int: Task<Void, Never>] = [:]
    private var imagedCameraIDs: Set<Int> = []
    private var stripHoveredFrameName: String?
    private var viewportHoveredFrameName: String?

    private struct TrackedStoreState {
        var runID: Int?
        var attempt = 0
        var rawRevision = 0
        var canonicalRevision = 0
        var registeredNamesRevision = 0
        var outcome: LiveRunOutcome?
        var stage: PipelineStage?
    }

    init(viewport: ViewportModel = ViewportModel()) {
        self.viewport = viewport
        viewport.onCameraHover = { [weak self] id in self?.handleCameraHover(id) }
        viewport.onCameraClick = { [weak self] id in self?.handleCameraClick(id) }
        viewport.onUserCameraMove = { [weak self] in self?.dismissUnplacedPhoto() }
        viewport.onLoadStateChanged = { [weak self] state in self?.handleLoadState(state) }
        viewport.canSetOrbitPivot = { [weak self] in
            self?.isEditingCrop != true && self?.isEditingRotation != true
        }
        lockObservation = viewport.$lockedCamera
            .map { $0?.id }
            .removeDuplicates()
            .sink { [weak self] id in self?.handleLockChanged(id) }
    }

    func bind(toFinishedProject url: URL, splat: StageSplatSource? = nil) {
        switch binding {
        case .liveRun(let current) where current == url && !choreography.isHalted && splat?.isPrevious != true:
            if let splat { finalSplat = splat }
            finishLiveRunIfReady()
            return
        case .finishedProject(let current) where current == url
            && (finalSplat?.isPrevious == true) == (splat?.isPrevious == true):
            guard let splat, splat != finalSplat else { return }
            let previous = finalSplat
            finalSplat = splat
            if let previous, previous.url == splat.url, previous.reloadToken == splat.reloadToken,
               splatPresence == .final, !isLoadingFinalSplat {
                updateFinalCamera()
                reorientCropDraftUprightIfNeeded()
                if case .rotation(var edit) = editMode, edit.drag != nil {
                    edit.drag = nil
                    edit.hoveredAxis = nil
                    edit.pendingUndo = nil
                    editMode = .rotation(edit)
                }
                refreshGuide()
                return
            }
            let hadSplat = previous != nil
            if !hadSplat {
                choreography = .finishedProject(hasSplat: true)
                syncVisibility()
                syncHalted()
                syncSplatPresence()
            }
            loadFinalSplat(splat, preserveCamera: hadSplat, showsPoster: !hadSplat && splatPresence != .final)
            return
        default:
            break
        }
        resetBinding()
        binding = .finishedProject(url)
        finalSplat = splat
        syncFilmstrip()
        choreography = .finishedProject(hasSplat: splat != nil)
        syncVisibility()
        syncHalted()
        syncSplatPresence()
        if let splat {
            loadFinalSplat(splat, preserveCamera: false, showsPoster: true)
        }
        // The working cameras and training log belong to the latest attempt.
        if splat?.isPrevious != true {
            loadProjectData(url, framesCameraWithoutSplat: splat == nil)
        }
    }

    func bindToLiveRun(store: LiveRunStore, projectURL: URL) {
        if case .liveRun(let current) = binding, current == projectURL, self.store === store {
            return
        }
        var retainsSplat = false
        if case .finishedProject(let current) = binding, Self.isSameProject(current, projectURL),
           splatPresence == .final {
            retainsSplat = true
        }
        resetBinding(keepingSplat: retainsSplat)
        choreography = StageChoreography(retainingPreviousSplat: retainsSplat)
        syncSplatPresence()
        binding = .liveRun(projectURL)
        syncFilmstrip()
        self.store = store
        syncVisibility()
        loadFrameList(projectURL)
        storeObservation = store.$state.sink { [weak self] state in
            self?.storeDidChange(state)
        }
    }

    func unbind() {
        resetBinding()
    }

    func updateLivePreview(_ preview: StageLivePreview?, notice: StagePreviewNotice?) {
        guard case .liveRun = binding else { return }
        if previewNotice != notice { previewNotice = notice }
        apply(.previewNoticeChanged(notice))
        guard let preview, preview != livePreview else { return }
        let isNewPublication = preview.publication != livePreview?.publication
        livePreview = preview
        loadPreviewFocusIfNeeded()
        if isNewPublication {
            apply(.previewPublished(publication: preview.publication))
        }
    }

    private func loadPreviewFocusIfNeeded() {
        guard case .liveRun(let url) = binding, case .none = focusPhase else { return }
        let token = bindToken
        let task = Task { [weak self] in
            let loaded = await Self.offMain { StageProjectData.loadOpening(projectURL: url) }
            guard let self, !Task.isCancelled, token == bindToken, case .liveRun = binding else { return }
            guard case .previewLoading = focusPhase else { return }
            guard let resolved = loaded ?? nil else {
                focusPhase = .previewLoaded(nil)
                return
            }
            let preference = effectiveFocusPreference
            let bounds = resolved.focus.flatMap { source in
                SplatFocus.isOnByDefault(preference: preference, source: source)
                    ? SplatFocus.bounds(source: source, preference: preference)
                    : nil
            }
            let sceneUp = ViewerSceneLevel.up(cameras: resolved.cameras, canonicalUp: resolved.canonicalUp)
            let home = effectiveOpeningView ?? resolved.opening()
            guard bounds != nil || home != nil else {
                focusPhase = .previewLoaded(nil)
                return
            }
            focusPhase = .previewLoaded(PreviewFocus(bounds: bounds, home: home, sceneUp: sceneUp))
            syncFocus()
            framePreviewIfUntouched()
        }
        focusPhase = .previewLoading(task: task)
    }

    private func framePreviewIfUntouched() {
        guard !hasFramedPreview, previewFocus?.home != nil, splatPresence == .preview,
              !choreography.isFinished else { return }
        hasFramedPreview = true
        guard !hasUserMovedCamera else { return }
        viewport.flyToOpening(duration: StageTuning.openingSettleDuration)
        notePlacement()
    }

    func frame(named name: String) -> StageFrame? {
        frameIndexByName[name].map { frames[$0] }
    }

    func frame(forCameraID id: Int) -> StageFrame? {
        frameIndexByCameraID[id].map { frames[$0] }
    }

    func position(of name: String) -> Int? {
        frameIndexByName[name]
    }

    func displayName(of frame: StageFrame) -> String {
        StageFrameSource.displayName(of: frame, source: frameSources[frame.name])
    }

    var stillsAreVideoFrames: Bool {
        !frameSources.isEmpty && frameSources.values.allSatisfy {
            if case .video = $0 { return true }
            return false
        }
    }

    var unplacedSelection: StageFrame? {
        guard lockedFrame == nil, let name = selectedFrameName,
              let frame = frame(named: name), frame.cameraID == nil else { return nil }
        return frame
    }

    func dismissUnplacedPhoto() {
        if unplacedSelection != nil { selectedFrameName = nil }
    }

    var canSelectFrame: Bool { !isEditingCrop && !isEditingRotation }

    func activateFrame(named name: String) {
        guard canSelectFrame else { return }
        if frame(named: name)?.cameraID == nil, viewport.lockTargetCameraID != nil {
            // keep this before leaveLock or it flashes the 3D splat before showing the unplaced photo card
            selectedFrameName = name
            leaveLock()
        }
        selectedFrameName = name
        if frame(named: name)?.cameraID != nil {
            lockToFrame(named: name)
        }
    }

    func selectAdjacentFrame(by delta: Int) {
        let visible = frames
        guard !visible.isEmpty, delta != 0 else { return }
        let current = selectedFrameName.flatMap { name in visible.firstIndex { $0.name == name } }
        let next = current.map { max(0, min(visible.count - 1, $0 + delta)) }
            ?? (delta > 0 ? 0 : visible.count - 1)
        guard next != current else { return }
        activateFrame(named: visible[next].name)
    }

    @discardableResult
    func lockToFrame(
        named name: String,
        duration: TimeInterval = ViewportModel.defaultFlightDuration
    ) -> Bool {
        guard canSelectFrame, let id = frame(named: name)?.cameraID else { return false }
        if viewport.lockTargetCameraID == nil, let state = viewport.renderer?.cameraState {
            preLockPose = (state.pose, state.verticalFOV, state.distance)
        }
        userDirectedCamera = true
        if selectedFrameName != name { selectedFrameName = name }
        return viewport.lock(toCameraID: id, duration: duration)
    }

    func unlock() {
        viewport.unlock()
    }

    static let lockReturnDuration = Theme.Motion.CameraMove.answer.duration

    func leaveLock() {
        viewport.unlock()
        if let preLockPose {
            viewport.fly(
                to: preLockPose.pose,
                verticalFOV: preLockPose.verticalFOV,
                duration: Self.lockReturnDuration,
                orbitDistance: preLockPose.orbitDistance
            )
        } else {
            viewport.flyToOpening(duration: Self.lockReturnDuration, curve: Theme.Motion.CameraMove.answer.curve)
        }
        preLockPose = nil
    }

    @discardableResult
    func stepCamera(by delta: Int) -> Bool {
        let cameraFrames = frames.filter { $0.cameraID != nil }
        guard delta != 0, let first = cameraFrames.first, let last = cameraFrames.last else { return false }
        let duration = ViewportModel.defaultStepDuration
        if let current = viewport.lockTargetCameraID,
           let index = cameraFrames.firstIndex(where: { $0.cameraID == current }) {
            let next = max(0, min(cameraFrames.count - 1, index + delta))
            guard next != index else { return false }
            return lockToFrame(named: cameraFrames[next].name, duration: duration)
        }
        if let selected = selectedFrameName, cameraFrames.contains(where: { $0.name == selected }) {
            return lockToFrame(named: selected, duration: duration)
        }
        return lockToFrame(named: (delta > 0 ? first : last).name, duration: duration)
    }

    func hoverFrame(named name: String?) {
        stripHoveredFrameName = name
        syncHover()
    }

    func toggleFocus() {
        guard isFocusAvailable, !isEditingCrop else { return }
        let next = !isFocusOn
        focusOverride = next
        syncFocus()
        if let url = binding.projectURL {
            onFocusModeChanged?(url, next ? .on : .off)
        }
    }

    func syncFocus() {
        if case .held = focusPhase { return }
        if !isFocusLive, let preview = previewFocus {
            syncPreviewFocus(preview)
            return
        }
        let preference = effectiveFocusPreference
        let bounds = isFocusLive ? SplatFocus.bounds(source: focusSource, preference: preference) : nil
        let opacity = preference?.effectiveMinimumOpacity ?? 0
        let percentile = preference?.effectiveLargestSplatPercentile ?? 1
        let hasThresholds = isFocusLive && (opacity > 0 || percentile < 1)
        let isAvailable = bounds != nil || hasThresholds
        let isOn = isAvailable && (isEditingCrop || (focusOverride ?? SplatFocus.isOnByDefault(
            preference: preference,
            source: focusSource,
            hasThresholds: hasThresholds
        )))
        if isFocusAvailable != isAvailable { isFocusAvailable = isAvailable }
        if isFocusOn != isOn { isFocusOn = isOn }
        if focusBounds != bounds { focusBounds = bounds }

        let maximumTrace = isOn ? (traceTable?.maximumTrace(for: percentile) ?? .infinity) : .infinity
        let thresholdOpacity = isOn ? opacity : 0
        let crop = isEditingCrop ? cropDraft : (isOn ? bounds : nil)
        let suspended = isCleanupSuspended && !isEditingCrop
        let filter = suspended ? SplatFilter.none : SplatCleanupFilter.filter(
            crop: crop,
            isEditing: isEditingCrop,
            minimumOpacity: thresholdOpacity,
            maximumTrace: maximumTrace
        )
        // The photo wipe temporarily reveals the background on the canvas.
        // Counts, exports and shares still use the user's cleanup.
        let settled = SplatCleanupFilter.filter(
            crop: crop,
            isEditing: false,
            minimumOpacity: thresholdOpacity,
            maximumTrace: maximumTrace
        )
        if viewport.filter != filter { viewport.filter = filter }
        let settledOverride: SplatFilter? = settled == filter ? nil : settled
        if viewport.settledFilter != settledOverride { viewport.settledFilter = settledOverride }
        if viewport.leveling != effectiveLevel { viewport.leveling = effectiveLevel }

        let opening = effectiveOpeningView
        let framing: ViewportFraming? = bounds != nil || opening != nil
            ? ViewportFraming(
                home: opening ?? focusCaptureOpening,
                fitRegion: isOn ? bounds?.framingSphere : nil,
                fitOutline: isOn ? bounds.flatMap {
                    SplatExportSubject.make(focus: $0, convergence: nil, sceneBounds: nil, sceneUp: focusSceneUp)?.points
                } ?? [] : []
            )
            : nil
        if viewport.framingOverride != framing { viewport.framingOverride = framing }
        let region = isEditingCrop ? cropDraft : bounds
        let subject = isFocusLive || focusCaptureOpening != nil
            ? SplatExportSubject.make(
                focus: region,
                convergence: focusCaptureOpening.flatMap(ViewerCaptureOpening.subjectRegion(of:)),
                sceneBounds: nil,
                sceneUp: focusSceneUp
            )
            : nil
        if viewport.exportSubject != subject { viewport.exportSubject = subject }
        scheduleSplatCount(settled)
    }

    private func syncPreviewFocus(_ preview: PreviewFocus) {
        let filter = SplatCleanupFilter.filter(
            crop: preview.bounds, isEditing: false, minimumOpacity: 0, maximumTrace: .infinity
        )
        if viewport.filter != filter { viewport.filter = filter }
        if viewport.settledFilter != nil { viewport.settledFilter = nil }
        let framing = ViewportFraming(
            home: preview.home,
            fitRegion: preview.bounds?.framingSphere,
            fitOutline: preview.bounds.flatMap {
                SplatExportSubject.make(focus: $0, convergence: nil, sceneBounds: nil, sceneUp: preview.sceneUp)?.points
            } ?? []
        )
        if viewport.framingOverride != framing { viewport.framingOverride = framing }
    }

    private func resetFocus() {
        if case .previewLoading(let task) = focusPhase { task.cancel() }
        focusPhase = .none
        hasFramedPreview = false
        endCropEditing(commit: false)
        endRotationEditing(commit: false)
        resetCleanupSession()
        syncFocus()
    }

    func handleCameraHover(_ id: Int?) {
        viewportHoveredFrameName = id.flatMap { frame(forCameraID: $0)?.name }
        syncHover()
        updateFrustumImages()
    }

    func handleCameraClick(_ id: Int) {
        guard let name = frame(forCameraID: id)?.name else { return }
        lockToFrame(named: name)
    }

    func handleLockChanged(_ id: Int?) {
        let locked = id.flatMap { frame(forCameraID: $0) }
        if lockedFrame != locked { lockedFrame = locked }
        if let locked, selectedFrameName != locked.name {
            selectedFrameName = locked.name
        }
        updateFrustumImages()
    }

    func handleLoadState(_ state: SplatViewerLoadState) {
        switch state {
        case .loading:
            break
        case .ready:
            switch splatLoad {
            case .preview(let publication):
                apply(.previewReady(publication: publication))
                framePreviewIfUntouched()
            case .finalLoading:
                setSplatLoad(.idle)
                releaseHeldFocus()
                syncFocus()
                loadTraceTable()
                apply(.finalReady)
                if case .liveRun(let url) = binding, choreography.isFinished {
                    settleIntoFinishedProject(url)
                }
            case .idle, .finalPreparing, .finalFailed:
                break
            }
        case .failed(let message):
            switch splatLoad {
            case .preview:
                setSplatLoad(.idle)
                apply(.splatLoadFailed)
                onPreviewLoadFailed?(message)
            case .finalLoading:
                setSplatLoad(.finalFailed)
                releaseHeldFocus()
                syncFocus()
                apply(.splatLoadFailed)
            case .idle, .finalPreparing, .finalFailed:
                break
            }
        }
    }

    private func storeDidChange(_ state: LiveRunState) {
        guard case .liveRun = binding else { return }
        if let runID = tracked.runID, runID != state.runID, state.outcome == .running {
            restartLiveRun()
        }
        guard state.outcome != nil else {
            if tracked.outcome == .running { apply(.runHalted) }
            tracked.outcome = nil
            return
        }
        liveState = state
        let previous = tracked
        tracked.runID = state.runID

        if state.stage != previous.stage {
            tracked.stage = state.stage
            if !trainingHasStarted, Self.isTrainingOrLater(state.stage) {
                trainingHasStarted = true
                syncFilmstrip()
            }
            if frameNames.isEmpty, ProcessingView.showsStage(stage: state.stage), let url = binding.projectURL {
                loadFrameList(url)
            }
        }

        if state.mappingAttempt != previous.attempt {
            tracked.attempt = state.mappingAttempt
            if state.mappingAttempt > 0 {
                if frameNames.isEmpty, let url = binding.projectURL { loadFrameList(url) }
                apply(.mappingAttemptStarted(state.mappingAttempt))
            }
        }
        if state.canonicalRevision != previous.canonicalRevision {
            tracked.canonicalRevision = state.canonicalRevision
            tracked.rawRevision = state.rawSnapshotRevision
            if state.canonicalScene != nil, choreography.geometry != .canonical {
                apply(.canonicalSceneArrived)
            }
        } else if state.rawSnapshotRevision != previous.rawRevision {
            tracked.rawRevision = state.rawSnapshotRevision
            if let snapshot = state.rawSnapshot {
                apply(.rawSnapshotPresented(attempt: snapshot.attempt))
            }
        }
        if state.registeredNamesRevision != previous.registeredNamesRevision {
            tracked.registeredNamesRevision = state.registeredNamesRevision
            setFramesNeedRebuild()
        }
        if state.outcome != previous.outcome {
            tracked.outcome = state.outcome
            switch state.outcome {
            case .failed:
                apply(.runHalted)
            case .finished:
                finishLiveRunIfReady()
            case .running, nil:
                break
            }
            syncHalted()
        }
    }

    private func restartLiveRun() {
        guard case .liveRun(let url) = binding, let store else { return }
        let observedStore = store
        resetBinding()
        binding = .liveRun(url)
        syncFilmstrip()
        self.store = observedStore
        syncVisibility()
        loadFrameList(url)
        storeObservation = observedStore.$state.dropFirst().sink { [weak self] state in
            self?.storeDidChange(state)
        }
    }

    private func finishLiveRunIfReady() {
        guard case .liveRun = binding, liveState?.outcome == .finished,
              finalSplat != nil, !choreography.isFinished else { return }
        apply(.finalResultAvailable(userMovedCamera: hasUserMovedCamera))
    }

    private func settleIntoFinishedProject(_ url: URL) {
        storeObservation = nil
        store = nil
        liveState = nil
        binding = .finishedProject(url)
        syncFilmstrip()
        syncHalted()
        loadProjectData(url, framesCameraWithoutSplat: false)
    }

    private func apply(_ input: StageChoreography.Input) {
        for command in choreography.apply(input) {
            perform(command)
        }
        syncHalted()
        syncSplatPresence()
    }

    private func perform(_ command: StageChoreography.Command) {
        switch command {
        case .clearOverlay:
            pendingRawSnapshot = .none
            showOverlay(source: nil, orientation: Self.identity)

        case .showRawSnapshot(let framesCamera):
            guard let snapshot = liveState?.rawSnapshot else { return }
            if isDormant {
                let alreadyFrames: Bool = if case .show(let pending) = pendingRawSnapshot { pending } else { false }
                pendingRawSnapshot = .show(framesCamera: framesCamera || alreadyFrames)
                return
            }
            pendingRawSnapshot = .none
            showOverlay(source: snapshot.scene, orientation: Self.identity)
            if framesCamera { frameCamera() }

        case .showCanonical(let turnsUpright):
            guard let state = liveState, let canonical = state.canonicalScene else { return }
            pendingRawSnapshot = .none
            let rotation = state.sourceToCanonical ?? Self.identity
            if turnsUpright {
                showOverlay(source: canonical, orientation: rotation.inverse)
                let framing = currentOverlay.flatMap { overlay in
                    overlayBounds.map { bounds in
                        StageFraming.pose(
                            fitting: overlay,
                            robustBounds: bounds,
                            orientation: Self.identity,
                            verticalFOV: viewport.cameraFraming.verticalFOV,
                            aspectRatio: viewport.cameraFraming.aspectRatio
                        )
                    }
                }
                viewport.setOverlayOrientation(
                    Self.identity,
                    duration: StageTuning.uprightTurnDuration,
                    flyingTo: choreography.hasSplat ? nil : framing,
                    verticalFOV: nil
                )
                notePlacement()
            } else {
                showOverlay(source: canonical, orientation: Self.identity)
                if !choreography.hasSplat { frameCamera() }
            }

        case .setVisibility:
            syncVisibility()

        case .loadPreview(let publication):
            guard let preview = livePreview, preview.publication == publication else { return }
            setSplatLoad(.preview(publication: publication))
            viewport.load(
                splatURL: preview.url,
                kind: .preview,
                sceneConfiguration: SplatViewerSceneConfiguration(bounds: preview.bounds),
                reloadToken: publication,
                preserveCamera: true
            )

        case .unloadSplat:
            setSplatLoad(.idle)
            viewport.unloadSplat()

        case .loadFinal:
            guard let splat = finalSplat else { return }
            loadFinalSplat(splat, preserveCamera: true, showsPoster: false)

        case .settleToOpeningCamera:
            viewport.flyToOpening(duration: StageTuning.openingSettleDuration)
            notePlacement()
        }
    }

    private func wake() {
        guard case .show(let framesCamera) = pendingRawSnapshot else { return }
        pendingRawSnapshot = .none
        guard isLiveRun, choreography.geometry == .raw else { return }
        perform(.showRawSnapshot(framesCamera: framesCamera))
    }

    private static func levelingDirection(
        defaultOpening: ViewerOpeningCamera?,
        configuration: SplatViewerSceneConfiguration,
        hasSavedOpening: Bool
    ) -> SIMD3<Float>? {
        defaultOpening?.forward
            ?? configuration.openingDirection
            ?? (hasSavedOpening ? SIMD3<Float>(0, 0, -1) : nil)
    }

    private func loadFinalSplat(_ splat: StageSplatSource, preserveCamera: Bool, showsPoster: Bool) {
        let token = bindToken
        let projectURL = splat.isPrevious ? nil : binding.projectURL
        let liveCameras = overlay.map { Self.isIdentity($0.modelOrientation) ? $0.cameras : [] } ?? []
        if case .finalPreparing(_, let previousTask) = splatLoad { previousTask.cancel() }
        let task = Task { [weak self] in
            let loaded = await Self.offMain {
                projectURL.flatMap { StageProjectData.loadOpening(projectURL: $0) }
            }
            guard let self, !Task.isCancelled, token == bindToken, finalSplat == splat else { return }
            let resolved = loaded ?? nil
            let capture = resolved ?? ViewerCaptureOpening(
                cameras: liveCameras, canonicalUp: splat.retainedCapture?.up ?? ViewerSceneLevel.canonicalUp
            )
            let cameras = capture.cameras
            let opening = splat.isPrevious ? splat.configuration.openingCamera
                : capture.opening(stored: splat.configuration.openingCamera)
            let saved = prepareFocus(
                for: splat,
                source: resolved?.focus ?? SplatFocusSource(retained: splat.retainedCapture),
                captureOpening: opening,
                sceneUp: ViewerSceneLevel.up(cameras: cameras, canonicalUp: capture.canonicalUp)
            )
            let defaultOpening = opening ?? splat.configuration.openingCamera
            let loadedOpening = saved ?? defaultOpening
            let levelingAxis = Self.levelingDirection(
                defaultOpening: defaultOpening,
                configuration: splat.configuration,
                hasSavedOpening: saved != nil
            )
            finalOpeningDirection = levelingAxis
            if isLiveRun {
                levelFreshResult(cameras: cameras, frame: Self.levelingFrame(
                    openingDirection: levelingAxis,
                    isFlipped: splat.configuration.isViewOnlyFlipActive
                ))
            }
            setSplatLoad(.finalLoading(showsPoster: showsPoster))
            viewport.load(
                splatURL: splat.url,
                kind: .final,
                sceneConfiguration: splat.configuration.withOpeningCamera(
                    loadedOpening,
                    levelingDirection: levelingAxis
                ),
                reloadToken: splat.reloadToken,
                preserveCamera: preserveCamera
            )
        }
        setSplatLoad(.finalPreparing(showsPoster: showsPoster, task: task))
    }

    // Reconfigure the displayed splat in place. Reset View also uses this camera
    // when no crop or custom framing overrides the original opening.
    func updateFinalCamera() {
        guard let splat = finalSplat, splatPresence == .final else { return }
        let capture = focusCaptureOpening ?? splat.configuration.openingCamera
        let saved = effectiveOpeningView
        finalOpeningDirection = Self.levelingDirection(
            defaultOpening: capture,
            configuration: splat.configuration,
            hasSavedOpening: saved != nil
        )
        viewport.load(
            splatURL: splat.url,
            sceneConfiguration: splat.configuration.withOpeningCamera(
                saved ?? capture,
                levelingDirection: finalOpeningDirection
            ),
            reloadToken: splat.reloadToken,
            preserveCamera: true
        )
    }

    private func prepareFocus(
        for splat: StageSplatSource,
        source: SplatFocusSource?,
        captureOpening: ViewerOpeningCamera?,
        sceneUp: SIMD3<Float>
    ) -> ViewerOpeningCamera? {
        let request = PreviewLoadRequest(url: splat.url, reloadToken: splat.reloadToken)
        let previousRequest: PreviewLoadRequest? = switch focusPhase {
        case .live(let data), .held(let data): data.splat
        case .none, .previewLoading, .previewLoaded: nil
        }
        let override: Bool?
        if request != previousRequest {
            override = nil
            endCropEditing(commit: false)
            endRotationEditing(commit: false)
            resetCleanupSession()
        } else {
            override = focusOverride
        }
        let data = LiveFocusData(
            source: source,
            captureOpening: captureOpening,
            sceneUp: sceneUp,
            splat: request,
            override: override
        )
        viewport.leveling = effectiveLevel
        guard splatPresence == .none else {
            focusPhase = .held(data)
            return nil
        }
        focusPhase = .live(data)
        syncFocus()
        return effectiveOpeningView
    }

    private func releaseHeldFocus() {
        if case .held(let data) = focusPhase {
            focusPhase = .live(data)
        }
    }

    private static func isIdentity(_ rotation: simd_quatf) -> Bool {
        abs(simd_normalize(rotation).real) > 0.99999
    }

    private func setSplatLoad(_ next: SplatLoadState) {
        let oldOpening = isOpeningProject
        let oldLoading = isLoadingFinalSplat
        let nextOpening = next.showsPoster
        let nextLoading: Bool = switch next {
        case .finalPreparing, .finalLoading: true
        case .idle, .preview, .finalFailed: false
        }
        if oldOpening != nextOpening || oldLoading != nextLoading {
            objectWillChange.send()
        }
        splatLoad = next
    }

    private static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    private var currentOverlay: ViewerOverlayScene? { overlay }

    var splatSpaceCameras: [ViewerOverlayCamera] {
        guard let overlay, Self.isIdentity(overlay.modelOrientation) else { return [] }
        return overlay.cameras
    }

    var isLiveRun: Bool {
        if case .liveRun = binding { return true }
        return false
    }

    static func levelingFrame(openingDirection: SIMD3<Float>?, isFlipped: Bool) -> (flip: simd_quatf, heading: SIMD3<Float>) {
        let heading = ViewerCameraState.stableHorizontalHeading(for: openingDirection ?? SIMD3(0, 0, -1))
        return (isFlipped ? simd_quatf(angle: .pi, axis: heading) : identity, heading)
    }

    var levelingFrame: (flip: simd_quatf, heading: SIMD3<Float>)? {
        if viewport.hasSplat, let renderer = viewport.renderer { return renderer.levelingFrame }
        guard let configuration = finalSplat?.configuration else { return nil }
        return Self.levelingFrame(
            openingDirection: finalOpeningDirection
                ?? configuration.levelingDirection
                ?? configuration.openingCamera?.forward
                ?? configuration.openingDirection,
            isFlipped: configuration.isViewOnlyFlipActive
        )
    }

    private func showOverlay(source: SparseSceneSnapshot?, orientation: simd_quatf) {
        overlaySource = source
        let next = source.map {
            StageOverlayBuilder.overlay(from: $0, tintMode: cameraTintMode, modelOrientation: orientation)
        }
        overlay = next
        // the robust bounds sort tens of thousands of samples, so work them out once per scene
        overlayBounds = next.flatMap { ViewerOverlayGeometry.robustBounds(of: $0) }
        cameraIDsByName = StageOverlayBuilder.cameraIDs(of: next)
        viewport.setOverlay(next, bounds: overlayBounds)
        let hasCameras = !(next?.cameras.isEmpty ?? true)
        if canShowCameras != hasCameras { canShowCameras = hasCameras }
        syncVisibility()
        rebuildFrames()
    }

    private func refreshOverlay() {
        guard let source = overlaySource else { return }
        let next = StageOverlayBuilder.overlay(
            from: source,
            tintMode: cameraTintMode,
            modelOrientation: overlay?.modelOrientation ?? Self.identity
        )
        overlay = next
        viewport.setOverlay(next, bounds: overlayBounds)
    }

    private func frameCamera() {
        guard let overlay, let overlayBounds else { return }
        let framing = viewport.cameraFraming
        let pose = StageFraming.pose(
            fitting: overlay,
            robustBounds: overlayBounds,
            orientation: overlay.modelOrientation,
            verticalFOV: framing.verticalFOV,
            aspectRatio: framing.aspectRatio
        )
        viewport.fly(to: pose, verticalFOV: nil, duration: 0)
        notePlacement()
    }

    private func notePlacement() {
        placementMoveCount = viewport.userCameraMoveCount
        userDirectedCamera = false
    }

    private var hasUserMovedCamera: Bool {
        userDirectedCamera || viewport.userCameraMoveCount != placementMoveCount
    }

    private func syncVisibility() {
        let cameras = choreography.showsCameras
        let points = choreography.showsPoints
        if cameraVisibility != cameras { cameraVisibility = cameras }
        if pointVisibility != points { pointVisibility = points }
        var options = viewport.overlayOptions
        options.showsCameras = cameras
        options.showsPoints = points
        if options != viewport.overlayOptions { viewport.overlayOptions = options }
    }

    private var lastSyncedHalted = false

    private func syncHalted() {
        let halted = choreography.isHalted
        if lastSyncedHalted != halted {
            objectWillChange.send()
            lastSyncedHalted = halted
        }
    }

    private func syncSplatPresence() {
        let isFinalFailed: Bool = if case .finalFailed = splatLoad { true } else { false }
        let presence: StageSplatPresence = switch choreography.splat {
        case .preview(_, true): .preview
        case .finalReady: .final
        default: choreography.retainsPreviousSplat ? .final : isFinalFailed ? .finalFailed : .none
        }
        if presence == .preview, !previewHasAppeared {
            previewHasAppeared = true
            syncFilmstrip()
        }
        if splatPresence != presence { splatPresence = presence }
    }

    private static func isSameProject(_ a: URL?, _ b: URL?) -> Bool {
        guard let b else { return a == nil }
        return ProjectSummary.hasSameLocation(a, b)
    }

    private func syncFilmstrip() {
        if let choice = filmstripChoice, finalSplat?.isPrevious == true || !Self.isSameProject(choice.projectURL, binding.projectURL) {
            filmstripChoice = nil
        }
        let shown = filmstripChoice?.shows
            ?? Self.defaultShowsFilmstrip(
                isLiveRun: isLiveRun,
                trainingHasStarted: trainingHasStarted || previewHasAppeared
            )
        if filmstripVisible != shown { filmstripVisible = shown }
    }

    private func syncHover() {
        let name = stripHoveredFrameName ?? viewportHoveredFrameName
        if hoverState.frameName != name { hoverState.frameName = name }
    }

    private func setFramesNeedRebuild() {
        guard !framesNeedRebuild else { return }
        framesNeedRebuild = true
        // a burst of registrations lands in one turn; assemble the frames once after it
        Task { @MainActor [weak self] in
            guard let self, framesNeedRebuild else { return }
            rebuildFrames()
        }
    }

    private func indexFrames() {
        frameIndexByName = Dictionary(frames.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        frameIndexByCameraID = Dictionary(
            frames.enumerated().compactMap { index, frame in frame.cameraID.map { ($0, index) } },
            uniquingKeysWith: { a, _ in a }
        )
        frameStandings = StageFrameStanding.standings(of: frames)
        typicalFrameAspect = StageFilmstrip.typicalAspectRatio(of: frames)
    }

    private func rebuildFrames() {
        framesNeedRebuild = false
        let source: StageRegistrationSource
        let scene = overlaySource
        switch binding {
        case .none:
            source = .none
        case .finishedProject:
            guard let projectData else { return }
            if let evidence = projectData.evidence {
                source = .evidence(evidence)
            } else {
                source = projectData.scene == nil ? .none : .acceptedModel
            }
        case .liveRun:
            let state = liveState
            if choreography.geometry == .canonical {
                source = state?.viewEvidence.map(StageRegistrationSource.evidence) ?? .acceptedModel
            } else if let state, state.mappingAttempt > 0, let store {
                source = .liveMapping(registered: store.registeredNameSet)
            } else {
                source = .none
            }
        }
        let next = StageFrameAssembler.assemble(
            names: frameNames,
            registration: source,
            scene: scene,
            cameraIDsByName: cameraIDsByName,
            imageURLs: imageURLs,
            exactComparisonURLs: exactComparisonURLs
        )
        guard next != frames else { return }
        frames = next
        if let selected = selectedFrameName {
            viewport.selectedCameraID = frame(named: selected)?.cameraID
        }
        if let locked = lockedFrame {
            let refreshed = locked.cameraID.flatMap { frame(forCameraID: $0) }
            if refreshed != lockedFrame { lockedFrame = refreshed }
        }
    }

    private func loadFrameList(_ url: URL) {
        let token = bindToken
        frameListTask?.cancel()
        frameListTask = Task { [weak self] in
            guard let list = await Self.offMain({ StageProjectData.loadFrameList(projectURL: url) }),
                  let self, !Task.isCancelled, token == bindToken else { return }
            guard projectData == nil else { return }
            frameNames = list.names
            imageURLs = list.imageURLs
            frameSources = list.sources
            rebuildFrames()
        }
    }

    private func loadProjectData(_ url: URL, framesCameraWithoutSplat: Bool) {
        let token = bindToken
        dataTask?.cancel()
        dataTask = Task { [weak self] in
            let data = await Self.offMain { StageProjectData.load(projectURL: url, isCancelled: { Task.isCancelled }) }
            guard let self, !Task.isCancelled, token == bindToken else { return }
            guard let data = data ?? nil else { return }
            projectData = data
            frameListTask?.cancel()
            frameNames = data.orderedNames
            imageURLs = data.imageURLs
            frameSources = data.frameSources
            exactComparisonURLs = data.exactComparisonURLs
            telemetry = data.telemetry
            usesTrainingIntrinsics = data.usesTrainingIntrinsics
            if data.scene != nil || overlaySource == nil {
                showOverlay(source: data.scene, orientation: Self.identity)
            } else {
                rebuildFrames()
            }
            if framesCameraWithoutSplat, finalSplat == nil { frameCamera() }
        }
    }

    private static func offMain<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T? {
        let task = Task.detached(priority: .userInitiated) { work() }
        let value = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return Task.isCancelled ? nil : value
    }

    // only upload frustum thumbnails for hovered/selected/locked cams or big shoots eat VRAM alive
    private func updateFrustumImages() {
        var wanted: [Int: URL] = [:]
        for name in [viewportHoveredFrameName, stripHoveredFrameName, selectedFrameName, lockedFrame?.name] {
            guard let name, let frame = frame(named: name), let id = frame.cameraID,
                  let url = frame.comparisonImageURL ?? frame.imageURL else { continue }
            wanted[id] = url
        }
        for id in imagedCameraIDs where wanted[id] == nil {
            viewport.setFrustumImage(nil, forCameraID: id)
        }
        imagedCameraIDs = imagedCameraIDs.filter { wanted[$0] != nil }
        for (id, task) in thumbnailTasks where wanted[id] == nil {
            task.cancel()
            thumbnailTasks[id] = nil
        }
        for (id, url) in wanted where !imagedCameraIDs.contains(id) && thumbnailTasks[id] == nil {
            let pixels = StageTuning.frustumThumbnailPixels
            thumbnailTasks[id] = Task { [weak self] in
                let image = await StageThumbnails.image(at: url, maxPixelSize: pixels, lane: .single)
                guard let self, !Task.isCancelled else { return }
                thumbnailTasks[id] = nil
                guard let image else { return }
                imagedCameraIDs.insert(id)
                viewport.setFrustumImage(image, forCameraID: id)
            }
        }
    }

    private func resetBinding(keepingSplat: Bool = false) {
        bindToken &+= 1
        dataTask?.cancel()
        dataTask = nil
        if case .finalPreparing(_, let task) = splatLoad { task.cancel() }
        setSplatLoad(.idle)
        frameListTask?.cancel()
        frameListTask = nil
        for task in thumbnailTasks.values { task.cancel() }
        thumbnailTasks = [:]
        imagedCameraIDs = []
        storeObservation = nil
        store = nil
        liveState = nil
        tracked = TrackedStoreState()
        choreography = StageChoreography()
        syncHalted()
        if keepingSplat {
            viewport.unlock()
            viewport.setOverlay(nil)
        } else {
            viewport.reset()
        }
        projectData = nil
        overlaySource = nil
        overlay = nil
        overlayBounds = nil
        pendingRawSnapshot = .none
        framesNeedRebuild = false
        cameraIDsByName = [:]
        frameNames = []
        imageURLs = [:]
        exactComparisonURLs = [:]
        livePreview = nil
        finalSplat = nil
        placementMoveCount = viewport.userCameraMoveCount
        userDirectedCamera = false
        preLockPose = nil
        finalOpeningDirection = nil
        stripHoveredFrameName = nil
        viewportHoveredFrameName = nil
        binding = .none
        if !frames.isEmpty { frames = [] }
        canShowCameras = false
        selectedFrameName = nil
        if hoverState.frameName != nil { hoverState.frameName = nil }
        lockedFrame = nil
        previewNotice = nil
        telemetry = nil
        usesTrainingIntrinsics = false
        previewHasAppeared = false
        trainingHasStarted = false
        frameSources = [:]
        resetFocus()
        if splatPresence != .none { splatPresence = .none }
        syncVisibility()
    }

    #if DEBUG
    func setFinalFocusForTesting(source: SplatFocusSource, splatCount: Int? = nil) {
        choreography = .finishedProject(hasSplat: true)
        _ = choreography.apply(.finalReady)
        syncSplatPresence()
        testingSplatCount = splatCount
        focusPhase = .live(LiveFocusData(
            source: source,
            captureOpening: nil,
            sceneUp: ViewerSceneLevel.canonicalUp,
            splat: PreviewLoadRequest(url: nil, reloadToken: 0),
            override: nil
        ))
        syncFocus()
    }
    #endif
}
