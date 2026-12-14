import AppKit
import Combine
import CoreGraphics
import MetalKit
import MetalSplatter
import simd
import SwiftUI

enum ViewportSplatKind: Sendable, Equatable {
    case final
    case preview
}

enum ViewportLoadState: Equatable {
    case empty
    case loading
    case ready
    case failed(String)
}

struct ViewportDepthRange: Equatable, Sendable {
    var near: Float
    var far: Float

    static func automatic(centerDepth: Float, radius: Float) -> ViewportDepthRange {
        let radius = radius.isFinite && radius > 0 ? radius : 1
        let depth = centerDepth.isFinite ? centerDepth : radius
        let minimumNear = radius * 1e-3
        let near = max(depth - radius, minimumNear)
        let far = max(depth + radius, near + radius * 1e-2)
        return ViewportDepthRange(near: near, far: far)
    }
}

struct ViewportFraming: Equatable, Sendable {
    var home: ViewerOpeningCamera?
    var fitRegion: ViewerSceneBounds?
    var fitOutline: [SIMD3<Float>] = []
}

struct ViewportRenderSettings: Equatable, Sendable {
    static let defaultPointSizePoints: Float = 1.25

    var renderMode: SplatRenderMode = .splat
    var filter: SplatFilter = .none
    /// Side of a Points-mode square, in points; the renderer scales it to its pixels.
    var pointSizePoints: Float = ViewportRenderSettings.defaultPointSizePoints
}

struct ViewportLockedCamera: Equatable, Sendable {
    var id: Int
    var imageRect: CGRect?
    var isInverted: Bool
}

@MainActor
final class ViewportModel: ObservableObject {
    static let defaultFlightDuration = Theme.Motion.CameraMove.answer.duration
    static let defaultStepDuration = Theme.Motion.CameraMove.answer.duration

    @Published private(set) var loadState: ViewportLoadState = .empty
    @Published private(set) var hoveredCameraID: Int?
    @Published private(set) var lockedCamera: ViewportLockedCamera?
    var lockedCameraID: Int? { lockedCamera?.id }
    var lockedImageRect: CGRect? { lockedCamera?.imageRect }
    var isLockedCameraInverted: Bool { lockedCamera?.isInverted ?? false }
    @Published var overlayOptions = ViewerOverlayOptions() {
        didSet { renderer?.setOverlayOptions(overlayOptions) }
    }
    @Published var selectedCameraID: Int? {
        didSet { renderer?.setSelectedCameraID(selectedCameraID) }
    }
    private(set) var overlayScene: ViewerOverlayScene?

    @Published var renderMode: SplatRenderMode = .splat {
        didSet { pushRenderSettings() }
    }
    @Published var filter: SplatFilter = .none {
        didSet { pushRenderSettings() }
    }
    @Published var pointSizePoints: Float = ViewportRenderSettings.defaultPointSizePoints {
        didSet { pushRenderSettings() }
    }
    var leveling = ViewerLevel.level {
        didSet { renderer?.setLeveling(leveling) }
    }

    func setLeveling(_ level: ViewerLevel, followingRotation: Bool) {
        renderer?.setLeveling(level, followingRotation: followingRotation)
        if leveling != level {
            leveling = level
        }
    }
    var settledFilter: SplatFilter?
    var exportFilter: SplatFilter { settledFilter ?? filter }
    var exportSubject: SplatExportSubject?
    var guideProvider: (@MainActor (ViewerGuideContext) -> ViewerGuide?)? {
        didSet {
            renderer?.overlayRenderer.guideProvider = guideProvider
            requestDraw()
        }
    }
    var handleTarget: ((CGPoint) -> Bool)?
    var onHandleDrag: ((ViewerHandleDragPhase, CGPoint, ViewerKeyboardModifiers) -> Void)?
    var onPointerHover: ((CGPoint?) -> Void)?
    var canSetOrbitPivot: (() -> Bool)?
    var framingOverride: ViewportFraming? {
        didSet {
            guard framingOverride != oldValue else { return }
            refreshCaptureOpening()
        }
    }
    var depthRange: ViewportDepthRange? { renderer?.appliedDepthRange }

    private(set) var userCameraMoveCount = 0

    var reducesMotion = false
    var onCameraHover: ((Int?) -> Void)?
    var onCameraClick: ((Int) -> Void)?
    var onUserCameraMove: (() -> Void)?
    var onLoadStateChanged: ((SplatViewerLoadState) -> Void)?
    var onKeyCommand: ((ViewerStageKey, ViewerKeyPhase) -> Bool)?

    let controller = SplatViewerController()
    let view: InteractiveMTKView
    private(set) var renderer: MetalKitSceneRenderer?
    private(set) var coordinator = MetalKitSceneView.Coordinator()

    private struct LoadRequest {
        var url: URL
        var kind: ViewportSplatKind
        var configuration: SplatViewerSceneConfiguration
        var reloadToken: Int
    }

    private enum LoadSlot {
        case none
        case active(LoadRequest)
        case deferredUntilAttach(LoadRequest)
    }

    private let releasesResourcesWhenUnhosted: Bool
    private var initializationFailureMessage: String?
    private var loadSlot: LoadSlot = .none
    private var unloadToken = 0
    private var hosts: [WeakHost] = []
    private var captureOpeningMemo: (cameras: [ViewerOverlayCamera], camera: ViewerOpeningCamera?)?
    private var observers: Set<AnyCancellable> = []

    private struct WeakHost {
        weak var view: NSView?
    }

    init(releasesResourcesWhenUnhosted: Bool = false) {
        self.releasesResourcesWhenUnhosted = releasesResourcesWhenUnhosted
        view = InteractiveMTKView(frame: .zero, device: nil)
        configureCoordinator()
        guard let device = MTLCreateSystemDefaultDevice() else {
            failInitialization("Metal is not available on this Mac.")
            return
        }
        view.device = device
        guard let renderer = MetalKitSceneRenderer(view) else {
            failInitialization("Failed to initialize Metal renderer.")
            return
        }
        self.renderer = renderer
        coordinator.renderer = renderer
        controller.renderer = renderer
        renderer.onSortFailure = { [weak controller] message in
            controller?.recordSortFailure(message)
        }
        renderer.onSortSuccess = { [weak controller] in
            controller?.recordSortSuccess()
        }
        renderer.onCameraHoverChanged = { [weak self] id in
            self?.publishHover(id)
        }
        renderer.onCameraLockChanged = { [weak self] id, rect in
            self?.publishLock(id: id, rect: rect)
        }
        renderer.onOrbitPivotSettled = { [weak self] point in
            self?.showPivotMarker(at: point)
        }
        renderer.setSuspended(.noWindow, true)
        view.delegate = renderer
        wireInput()
        // guides read Increase Contrast each time they are built, so a redraw picks it up
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.requestDraw()
            }
            .store(in: &observers)
    }

    var hasSplat: Bool { renderer?.model != nil }

    var cameraFraming: (verticalFOV: Float, aspectRatio: Float) {
        guard let state = renderer?.cameraState else {
            return (Float(Constants.fovy.radians), 1)
        }
        let framing = state.framing
        let aspect = framing.aspectRatio
        return (framing.verticalFOV, aspect.isFinite && aspect > 0 ? aspect : 1)
    }

    func load(
        splatURL: URL,
        kind: ViewportSplatKind = .final,
        sceneConfiguration: SplatViewerSceneConfiguration,
        reloadToken: Int = 0,
        preserveCamera: Bool = false
    ) {
        let request = LoadRequest(
            url: splatURL,
            kind: kind,
            configuration: sceneConfiguration.preservingCamera(preserveCamera),
            reloadToken: reloadToken
        )
        loadSlot = .active(request)
        refreshCaptureOpening()
        submit(request)
    }

    @discardableResult
    func retryFailedLoad() -> Bool {
        guard controller.retryFailedLoad(),
              case .active(let lastLoadRequest) = loadSlot else { return false }
        submit(lastLoadRequest)
        return true
    }

    func unloadSplat() {
        cancelOrbitPick()
        loadSlot = .none
        let current = controller.sceneConfiguration
        unloadToken &+= 1
        coordinator.requestLoad(
            url: nil,
            reloadToken: unloadToken,
            loadAttemptRevision: controller.loadAttemptRevision,
            configuration: SplatViewerSceneConfiguration(
                openingDirection: current.openingDirection,
                isViewOnlyFlipActive: current.isViewOnlyFlipActive
            )
        )
    }

    func reset() {
        MetalKitSceneView.cancelLoads(of: coordinator)
        cancelOrbitPick()
        coordinator.onLoadStateChanged = nil
        coordinator = MetalKitSceneView.Coordinator()
        configureCoordinator()
        controller.resetForEmptyViewport()
        loadSlot = .none
        overlayScene = nil
        selectedCameraID = nil
        framingOverride = nil
        leveling = .level
        settledFilter = nil
        exportSubject = nil
        guideProvider = nil
        captureOpeningMemo = nil
        renderer?.resetToEmpty()
        publishHover(nil)
        publishLock(id: nil, rect: nil)
        if loadState != .empty {
            loadState = .empty
        }
    }

    func setOverlay(_ scene: ViewerOverlayScene?, bounds: ViewerSceneBounds? = nil) {
        overlayScene = scene
        renderer?.setOverlay(scene, bounds: bounds)
        refreshCaptureOpening()
    }

    private func refreshCaptureOpening() {
        guard case .active(let request) = loadSlot, request.kind == .final else {
            renderer?.homeCameraOverride = framingOverride?.home
            renderer?.setCaptureOpeningCamera(nil)
            renderer?.setSubjectRegion(framingOverride?.fitRegion, outline: framingOverride?.fitOutline ?? [])
            return
        }
        renderer?.homeCameraOverride = framingOverride?.home
        if let framingOverride {
            renderer?.setSubjectRegion(framingOverride.fitRegion, outline: framingOverride.fitOutline)
        }
        if request.configuration.openingCamera != nil {
            renderer?.setCaptureOpeningCamera(nil)
        }
        guard let scene = overlayScene, Self.isIdentity(scene.modelOrientation) else { return }
        let capture = captureOpening(for: scene.cameras)
        if let framingOverride {
            renderer?.setSubjectRegion(framingOverride.fitRegion, outline: framingOverride.fitOutline)
        } else {
            renderer?.setSubjectRegion(capture.flatMap(ViewerCaptureOpening.subjectRegion(of:)))
        }
        renderer?.setCaptureOpeningCamera(request.configuration.openingCamera == nil ? capture : nil)
    }

    // choosing the opening photo is quadratic in the camera count and the same cameras come
    // back from load, setOverlay and every framing change
    private func captureOpening(for cameras: [ViewerOverlayCamera]) -> ViewerOpeningCamera? {
        if let memo = captureOpeningMemo, memo.cameras == cameras {
            return memo.camera
        }
        let camera = ViewerCaptureOpening.camera(from: cameras)
        captureOpeningMemo = (cameras, camera)
        return camera
    }

    private static func isIdentity(_ rotation: simd_quatf) -> Bool {
        abs(simd_normalize(rotation).real) > 0.99999
    }

    func setFrustumImage(_ image: CGImage?, forCameraID id: Int) {
        renderer?.setFrustumImage(image, forCameraID: id)
    }

    func setOverlayOrientation(
        _ orientation: simd_quatf,
        duration: TimeInterval = Theme.Motion.CameraMove.settle.duration,
        flyingTo pose: ViewerCameraPose? = nil,
        verticalFOV: Float? = nil
    ) {
        cancelOrbitPick()
        overlayScene?.modelOrientation = orientation
        renderer?.setOverlayOrientation(
            orientation,
            duration: effective(duration),
            flyingTo: pose,
            verticalFOV: verticalFOV
        )
    }

    func fly(
        to pose: ViewerCameraPose,
        verticalFOV: Float? = nil,
        duration: TimeInterval = ViewportModel.defaultFlightDuration
    ) {
        cancelOrbitPick()
        renderer?.fly(to: pose, verticalFOV: verticalFOV, duration: effective(duration))
    }

    func fly(to pose: ViewerCameraPose, verticalFOV: Float?, duration: TimeInterval, orbitDistance: Float) {
        cancelOrbitPick()
        renderer?.fly(to: pose, verticalFOV: verticalFOV, duration: effective(duration), orbitDistance: orbitDistance)
    }

    func flyToOpening(duration: TimeInterval, curve: Theme.Motion.Curve) {
        cancelOrbitPick()
        renderer?.flyToHome(duration: effective(duration), curve: curve)
    }

    func flyToOpening(duration: TimeInterval = Theme.Motion.CameraMove.settle.duration) {
        flyToOpening(duration: duration, curve: Theme.Motion.CameraMove.settle.curve)
    }

    var lockTargetCameraID: Int? { renderer?.lockTargetCameraID }

    @discardableResult
    func lock(
        toCameraID id: Int,
        duration: TimeInterval = ViewportModel.defaultFlightDuration
    ) -> Bool {
        cancelOrbitPick()
        return renderer?.lock(toCameraID: id, duration: effective(duration)) ?? false
    }

    func unlock() {
        renderer?.unlock(duration: effective(Theme.Motion.CameraMove.settle.duration))
    }

    @discardableResult
    func stepLockedCamera(
        by delta: Int,
        duration: TimeInterval = ViewportModel.defaultStepDuration
    ) -> Bool {
        cancelOrbitPick()
        return renderer?.stepLockedCamera(by: delta, duration: effective(duration)) ?? false
    }

    func cameraPose(forCameraID id: Int) -> (pose: ViewerCameraPose, verticalFOV: Float)? {
        renderer?.cameraPose(forCameraID: id)
    }

    func fit() {
        cancelOrbitPick()
        controller.fitToView(duration: effective(Theme.Motion.CameraMove.answer.duration))
    }

    static let pivotDuration = Theme.Motion.CameraMove.answer.duration
    private var pivotTask: Task<Void, Never>?
    private lazy var pivotMarker = ViewerPivotMarker()

    var userOrbitPivot: SIMD3<Float>? { renderer?.userOrbitPivot }

    func setOrbitPivot(at point: CGPoint) {
        guard let renderer, hasSplat, !renderer.isTrainingPreview,
              renderer.lockedPinhole == nil, renderer.lockTargetCameraID == nil,
              canSetOrbitPivot?() ?? true,
              let splat = renderer.modelRenderer as? SplatRenderer,
              let projectionState = splatProjection,
              let ray = splatRay(at: point), let eye = splatEye else { return }
        let projection = renderer.viewportCamera.projection
        let tangent = ViewerSurfacePick.coneTangent(
            projectionYScale: projection.columns.1.y,
            viewHeight: renderer.cameraState.viewportSize.height
        )
        let source = splat.selectionSource()
        let modelID = ObjectIdentifier(splat)
        let filter = renderer.renderSettings.filter
        let near = renderer.cameraState.clipPlanes.near
        cancelOrbitPick()
        let pick = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil as SIMD3<Float>? }
            return try? ViewerSurfacePick.surfacePoint(
                in: source, eye: eye, direction: ray.direction,
                coneTangent: tangent, minimumDepth: near, filter: filter
            )
        }
        pivotTask = Task { [weak self] in
            let picked = await withTaskCancellationHandler {
                await pick.value
            } onCancel: {
                pick.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.pivotTask = nil
            guard let picked, let renderer = self.renderer, !renderer.isTrainingPreview,
                  renderer.lockTargetCameraID == nil, renderer.renderSettings.filter == filter,
                  self.canSetOrbitPivot?() ?? true,
                  let current = renderer.modelRenderer as? SplatRenderer, ObjectIdentifier(current) == modelID,
                  let currentProjection = self.splatProjection,
                  currentProjection.viewSize == projectionState.viewSize,
                  currentProjection.viewProjection == projectionState.viewProjection else { return }
            if renderer.setOrbitPivot(splatPoint: picked, duration: self.effective(Self.pivotDuration)) {
                self.recordUserCameraMove()
            }
        }
    }

    private func cancelOrbitPick() {
        pivotTask?.cancel()
        pivotTask = nil
    }

    private func showPivotMarker(at point: SIMD3<Float>) {
        guard let location = viewPoint(ofSplatPoint: point) else { return }
        pivotMarker.show(at: location, in: view)
    }

    func requestDraw() {
        renderer?.requestDraw()
    }

    var splatProjection: (viewProjection: simd_float4x4, viewSize: CGSize)? {
        guard let renderer, renderer.lockedPinhole == nil else { return nil }
        let camera = renderer.viewportCamera
        let size = renderer.cameraState.viewportSize
        guard size.width > 0, size.height > 0 else { return nil }
        return (camera.projection * camera.view, size)
    }

    func splatRay(at point: CGPoint) -> SplatRay? {
        guard let projection = splatProjection else { return nil }
        return SplatRay(through: point, viewSize: projection.viewSize, inverseViewProjection: projection.viewProjection.inverse)
    }

    func viewPoint(ofSplatPoint point: SIMD3<Float>) -> CGPoint? {
        guard let projection = splatProjection else { return nil }
        return Self.viewPoint(of: point, viewProjection: projection.viewProjection, viewSize: projection.viewSize)
    }

    nonisolated static func viewPoint(of point: SIMD3<Float>, viewProjection: simd_float4x4, viewSize: CGSize) -> CGPoint? {
        let clip = viewProjection * SIMD4<Float>(point, 1)
        guard clip.w > 1e-6, clip.x.isFinite, clip.y.isFinite else { return nil }
        let ndc = SIMD2<Float>(clip.x, clip.y) / clip.w
        return CGPoint(
            x: CGFloat(ndc.x + 1) / 2 * viewSize.width,
            y: CGFloat(1 - ndc.y) / 2 * viewSize.height
        )
    }

    var splatEye: SIMD3<Float>? {
        guard let renderer else { return nil }
        let view = renderer.viewportCamera.view
        let determinant = simd_determinant(view)
        guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
        let eye = view.inverse * SIMD4<Float>(0, 0, 0, 1)
        guard eye.w.isFinite, abs(eye.w) > 1e-6 else { return nil }
        let result = SIMD3<Float>(eye.x, eye.y, eye.z) / eye.w
        return result.x.isFinite && result.y.isFinite && result.z.isFinite ? result : nil
    }

    var currentSplatSpaceCamera: ViewerOpeningCamera? {
        guard let renderer, hasSplat else { return nil }
        let state = renderer.cameraState
        return renderer.splatSpaceCamera(state.pose, verticalFOV: state.verticalFOV, orbitDistance: state.distance)
    }

    var viewOnlyModelMatrix: simd_float4x4 { renderer?.viewOnlyModelMatrix ?? matrix_identity_float4x4 }

    func resetCamera() {
        cancelOrbitPick()
        controller.resetCamera(duration: effective(Theme.Motion.CameraMove.answer.duration))
    }

    func attach(to host: NSView) {
        hosts.removeAll { $0.view == nil || $0.view === host }
        hosts.append(WeakHost(view: host))
        install(in: host)
        if case .deferredUntilAttach(let restoredLoadRequest) = loadSlot {
            loadSlot = .active(restoredLoadRequest)
            submit(restoredLoadRequest)
        }
    }

    func detach(from host: NSView) {
        hosts.removeAll { $0.view == nil || $0.view === host }
        guard view.superview === host else { return }
        if let next = hosts.last?.view {
            install(in: next)
            return
        }
        view.removeFromSuperview()
        if releasesResourcesWhenUnhosted {
            let pending: LoadRequest? = switch loadSlot {
            case .active(let request), .deferredUntilAttach(let request): request
            case .none: nil
            }
            reset()
            if let pending {
                loadSlot = .deferredUntilAttach(pending)
            }
        }
    }

    private func install(in host: NSView) {
        guard view.superview !== host else { return }
        let window = view.window
        let wasFocused = window?.firstResponder === view
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        if wasFocused, let window, view.window === window, window.firstResponder !== view {
            window.makeFirstResponder(view)
        }
    }

    private func submit(_ request: LoadRequest) {
        setKind(request.kind)
        coordinator.requestLoad(
            url: request.url,
            reloadToken: request.reloadToken,
            loadAttemptRevision: controller.loadAttemptRevision,
            configuration: request.configuration
        )
    }

    private func setKind(_ kind: ViewportSplatKind) {
        guard let renderer else { return }
        let isPreview = kind == .preview
        guard renderer.isTrainingPreview != isPreview else { return }
        if isPreview {
            renderer.setMovementInput([], isSprinting: false, isSlow: false)
        }
        renderer.isTrainingPreview = isPreview
    }

    private func pushRenderSettings() {
        renderer?.renderSettings = ViewportRenderSettings(
            renderMode: renderMode,
            filter: filter,
            pointSizePoints: pointSizePoints
        )
    }

    private func recordUserCameraMove() {
        cancelOrbitPick()
        userCameraMoveCount &+= 1
        onUserCameraMove?()
    }

    private func effective(_ duration: TimeInterval) -> TimeInterval {
        reducesMotion ? 0 : max(0, duration)
    }

    private func failInitialization(_ message: String) {
        initializationFailureMessage = message
        coordinator.scheduleInitializationFailure(message)
    }

    private func configureCoordinator() {
        coordinator.renderer = renderer
        coordinator.controller = controller
        coordinator.interactiveView = view
        coordinator.onLoadStateChanged = { [weak self] state in
            self?.handleLoadState(state)
        }
        if let initializationFailureMessage {
            coordinator.scheduleInitializationFailure(initializationFailureMessage)
        }
    }

    private func handleLoadState(_ state: SplatViewerLoadState) {
        let next: ViewportLoadState = switch state {
        case .loading: .loading
        case .ready: renderer?.model == nil ? .empty : .ready
        case .failed(let message): .failed(message)
        }
        if loadState != next {
            loadState = next
        }
        onLoadStateChanged?(state)
    }

    private func publishHover(_ id: Int?) {
        if hoveredCameraID != id {
            hoveredCameraID = id
        }
        onCameraHover?(id)
    }

    private func publishLock(id: Int?, rect: CGRect?) {
        let next = id.map {
            ViewportLockedCamera(
                id: $0,
                imageRect: rect,
                isInverted: renderer?.isLockedCameraInverted ?? false
            )
        }
        if lockedCamera != next {
            lockedCamera = next
        }
    }

    private func wireInput() {
        view.onOrbit = { [weak self] deltaX, deltaY in
            self?.recordUserCameraMove()
            self?.renderer?.orbit(deltaX: Float(deltaX), deltaY: Float(deltaY))
        }
        view.onScrollZoom = { [weak self] delta, point in
            self?.recordUserCameraMove()
            self?.renderer?.zoomByScroll(delta: Float(delta), anchoredAt: point)
        }
        view.onMagnify = { [weak self] magnification, point in
            self?.recordUserCameraMove()
            self?.renderer?.zoomByPinch(magnification: Float(magnification), anchoredAt: point)
        }
        view.onPan = { [weak self] deltaX, deltaY in
            self?.recordUserCameraMove()
            self?.renderer?.pan(deltaX: Float(deltaX), deltaY: Float(deltaY))
        }
        view.onFreeLook = { [weak self] deltaX, deltaY in
            self?.recordUserCameraMove()
            self?.renderer?.freeLook(deltaX: Float(deltaX), deltaY: Float(deltaY))
        }
        view.onKeyboardCommand = { [weak self] command, isRepeat in
            guard let self, !Self.ignoresRepeat(of: command, isRepeat: isRepeat) else { return }
            recordUserCameraMove()
            perform(command)
        }
        view.onMovementInputChanged = { [weak self] keys, isSprinting, isSlow in
            guard let self else { return }
            if !keys.isEmpty {
                recordUserCameraMove()
            }
            renderer?.setMovementInput(keys, isSprinting: isSprinting, isSlow: isSlow)
            coordinator.setContinuousInteraction(!keys.isEmpty)
        }
        view.onStageKey = { [weak self] key, phase in
            self?.onKeyCommand?(key, phase) ?? false
        }
        view.onInteractionActivity = { [weak self] in
            self?.cancelOrbitPick()
            self?.coordinator.recordInteraction()
        }
        view.onPointerMoved = { [weak self] point in
            self?.renderer?.updateHover(at: point)
            self?.onPointerHover?(point)
        }
        view.handleTarget = { [weak self] point in
            self?.handleTarget?(point) ?? false
        }
        view.onHandleDrag = { [weak self] phase, point, modifiers in
            self?.onHandleDrag?(phase, point, modifiers)
        }
        view.clickTarget = { [weak self] point in
            self?.renderer?.pickCamera(at: point) != nil
        }
        view.onClick = { [weak self] point in
            guard let self, let id = renderer?.pickCamera(at: point) else { return }
            onCameraClick?(id)
        }
        view.onDoubleClick = { [weak self] point in
            self?.setOrbitPivot(at: point)
        }
        view.onWindowChanged = { [weak self] window in
            if window == nil { self?.cancelOrbitPick() }
            self?.setDrawingSuspended(.noWindow, window == nil)
        }
        view.onVisibilityChanged = { [weak self] isVisible in
            self?.setDrawingSuspended(.hidden, !isVisible)
        }
        view.onGeometryChanged = { [weak self] in
            self?.renderer?.viewGeometryDidChange()
        }
    }

    private func setDrawingSuspended(_ reason: MetalKitSceneRenderer.SuspensionReason, _ on: Bool) {
        guard let renderer else { return }
        let wasSuspended = renderer.isDrawingSuspended
        renderer.setSuspended(reason, on)
        if wasSuspended, !renderer.isDrawingSuspended {
            coordinator.resumeLoads()
        }
    }

    // holding F or R would otherwise restart the eased flight on every key repeat
    private static func ignoresRepeat(of command: ViewerKeyboardCommand, isRepeat: Bool) -> Bool {
        isRepeat && (command == .fit || command == .reset)
    }

    private func perform(_ command: ViewerKeyboardCommand) {
        let orbitStep: Float = 16
        let panStep: Float = 12
        switch command {
        case .orbit(let horizontal, let vertical):
            renderer?.orbit(
                deltaX: Float(horizontal) * orbitStep,
                deltaY: Float(vertical) * orbitStep
            )
        case .pan(let horizontal, let vertical):
            renderer?.pan(
                deltaX: Float(horizontal) * panStep,
                deltaY: Float(vertical) * panStep
            )
        case .zoomIn:
            renderer?.keyboardZoomIn()
        case .zoomOut:
            renderer?.keyboardZoomOut()
        case .fit:
            fit()
        case .reset:
            resetCamera()
        }
    }
}

struct ViewportView: NSViewRepresentable {
    let model: ViewportModel
    var onUpdate: ((ViewportModel) -> Void)? = nil

    func makeNSView(context: Context) -> ViewportHostView {
        let host = ViewportHostView()
        host.model = model
        model.attach(to: host)
        onUpdate?(model)
        return host
    }

    func updateNSView(_ host: ViewportHostView, context: Context) {
        if host.model !== model {
            host.model?.detach(from: host)
            host.model = model
            model.attach(to: host)
        }
        onUpdate?(model)
    }

    static func dismantleNSView(_ host: ViewportHostView, coordinator: ()) {
        host.model?.detach(from: host)
        host.model = nil
    }
}

final class ViewportHostView: NSView {
    weak var model: ViewportModel?
}
