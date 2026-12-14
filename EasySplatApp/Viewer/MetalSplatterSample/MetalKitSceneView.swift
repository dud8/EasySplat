import SwiftUI
import MetalKit
import AppKit
import MetalSplatter

struct PreviewLoadRequest: Hashable {
    let url: URL?
    let reloadToken: Int
    let loadAttemptRevision: Int

    init(url: URL?, reloadToken: Int, loadAttemptRevision: Int = 0) {
        self.url = url
        self.reloadToken = reloadToken
        self.loadAttemptRevision = loadAttemptRevision
    }
}

enum SplatViewerConfigurationError: Error, Equatable, LocalizedError {
    case missingAuthenticatedSceneBounds
    case sceneBoundsOutsideSupportedRange

    var errorDescription: String? {
        switch self {
        case .missingAuthenticatedSceneBounds:
            "This splat is missing authenticated scene bounds."
        case .sceneBoundsOutsideSupportedRange:
            "This splat’s scene bounds are outside the viewer’s supported range."
        }
    }
}

struct SplatViewerSceneConfiguration: Equatable {
    let bounds: ViewerSceneBounds?
    let openingDirection: SIMD3<Float>?
    let openingCamera: ViewerOpeningCamera?
    let levelingDirection: SIMD3<Float>?
    let isViewOnlyFlipActive: Bool
    let preservesCamera: Bool
    let validationError: SplatViewerConfigurationError?

    init(
        bounds: ViewerSceneBounds? = nil,
        openingDirection: SIMD3<Float>? = nil,
        openingCamera: ViewerOpeningCamera? = nil,
        levelingDirection: SIMD3<Float>? = nil,
        isViewOnlyFlipActive: Bool = false,
        preservesCamera: Bool = false
    ) {
        self.preservesCamera = preservesCamera
        let boundsError = bounds.flatMap { bounds in
            ViewerCameraState.canRepresentSceneBounds(
                center: bounds.center,
                radius: bounds.radius
            ) ? nil : SplatViewerConfigurationError.sceneBoundsOutsideSupportedRange
        }
        self.validationError = boundsError
        self.bounds = self.validationError == nil ? bounds : nil
        self.openingDirection = openingDirection
        self.openingCamera = openingCamera
        self.levelingDirection = levelingDirection
        self.isViewOnlyFlipActive = isViewOnlyFlipActive
    }

    func validate() throws {
        if let validationError {
            throw validationError
        }
    }

    func withOpeningCamera(
        _ camera: ViewerOpeningCamera?,
        levelingDirection: SIMD3<Float>? = nil
    ) -> SplatViewerSceneConfiguration {
        let nextLeveling = levelingDirection ?? self.levelingDirection
        guard (camera != openingCamera || nextLeveling != self.levelingDirection),
              validationError == nil else { return self }
        return SplatViewerSceneConfiguration(
            bounds: bounds,
            openingDirection: openingDirection,
            openingCamera: camera,
            levelingDirection: nextLeveling,
            isViewOnlyFlipActive: isViewOnlyFlipActive,
            preservesCamera: preservesCamera
        )
    }

    func preservingCamera(_ preserves: Bool) -> SplatViewerSceneConfiguration {
        guard preserves != preservesCamera, validationError == nil else { return self }
        return SplatViewerSceneConfiguration(
            bounds: bounds,
            openingDirection: openingDirection,
            openingCamera: openingCamera,
            levelingDirection: levelingDirection,
            isViewOnlyFlipActive: isViewOnlyFlipActive,
            preservesCamera: preserves
        )
    }
}

enum PreviewLoadDecision: Equatable {
    case none
    case deferLoad(TimeInterval)
    case start(request: PreviewLoadRequest, forceReload: Bool)
}

struct PreviewReloadPlanner {
    static let interactionIdleDelay: TimeInterval = 1.2

    private(set) var latestRequested: PreviewLoadRequest?
    private(set) var pendingRequest: PreviewLoadRequest?
    private(set) var inFlightRequest: PreviewLoadRequest?
    private(set) var lastHandledRequest: PreviewLoadRequest?
    private(set) var lastInteractionAt: Date?
    private(set) var isContinuouslyInteracting = false

    mutating func setContinuousInteraction(_ active: Bool, now: Date) {
        guard active != isContinuouslyInteracting else { return }
        isContinuouslyInteracting = active
        if !active {
            lastInteractionAt = now
        }
    }

    mutating func request(_ request: PreviewLoadRequest) {
        latestRequested = request
        pendingRequest = request
    }

    mutating func recordInteraction(now: Date) {
        lastInteractionAt = now
    }

    mutating func nextDecision(now: Date, idleDelay: TimeInterval = interactionIdleDelay) -> PreviewLoadDecision {
        guard inFlightRequest == nil else {
            return .none
        }

        guard let target = pendingRequest ?? latestRequested else {
            return .none
        }

        if lastHandledRequest == target {
            pendingRequest = nil
            return .none
        }

        if isContinuouslyInteracting {
            return .deferLoad(idleDelay)
        }

        if let lastInteractionAt {
            let elapsed = now.timeIntervalSince(lastInteractionAt)
            if elapsed < idleDelay {
                return .deferLoad(max(0, idleDelay - elapsed))
            }
        }

        inFlightRequest = target
        pendingRequest = nil
        let forceReload = lastHandledRequest?.url == target.url
        return .start(request: target, forceReload: forceReload)
    }

    mutating func completeInFlight(cancelled: Bool = false) {
        guard let inFlightRequest else { return }
        self.inFlightRequest = nil
        if cancelled {
            lastHandledRequest = nil
            pendingRequest = latestRequested
            return
        }
        lastHandledRequest = inFlightRequest

        if let latestRequested, latestRequested != inFlightRequest {
            pendingRequest = latestRequested
        } else if pendingRequest == inFlightRequest {
            pendingRequest = nil
        }
    }
}

@MainActor
final class SplatViewerController: ObservableObject {
    @Published var errorMessage: String? = nil
    @Published var isLoading: Bool = false
    @Published var isUpdating: Bool = false
    @Published var hasRenderedPreview: Bool = false
    @Published private(set) var loadAttemptRevision = 0
    @Published private(set) var sortFailureMessage: String?
    @Published private(set) var isLoadFailureRetryable = false
    private(set) var currentBounds: ViewerSceneBounds?
    var renderer: MetalKitSceneRenderer?
    private var boundsInteractionRevision: UInt64 = 0
    private(set) var sceneConfiguration = SplatViewerSceneConfiguration()
    private var isSceneConfigurationActive = false

    func resetCamera(duration: TimeInterval = 0) {
        renderer?.resetCamera(duration: duration)
    }

    func fitToView(duration: TimeInterval = 0) {
        renderer?.fitToView(duration: duration)
    }

    var canRetryLoad: Bool {
        errorMessage != nil && isLoadFailureRetryable && !isLoading && !isUpdating
    }

    nonisolated static func loadFailureMessage(for error: Error) -> String {
        if case .budgetExceeded? = error as? SplatRenderer.ViewerMemoryAdmissionError {
            return "There isn’t enough free memory to open this splat. Quit other apps, then try again."
        }
        return error.localizedDescription
    }

    var loadErrorTitle: String {
        hasRenderedPreview ? "Couldn’t update splat" : Self.openFailureTitle
    }

    nonisolated static let openFailureTitle = "Couldn’t open splat"

    func beginLoadAttempt() {
        recordLoadSuccess()
        if hasRenderedPreview {
            isLoading = false
            isUpdating = true
        } else {
            isLoading = true
            isUpdating = false
        }
    }

    func recordLoadFailure(_ message: String, retryable: Bool = true) {
        errorMessage = message
        isLoadFailureRetryable = retryable
    }

    func recordLoadSuccess() {
        errorMessage = nil
        isLoadFailureRetryable = false
    }

    @discardableResult
    func retryFailedLoad() -> Bool {
        guard canRetryLoad else { return false }
        errorMessage = nil
        loadAttemptRevision &+= 1
        return true
    }

    func recordSortFailure(_ message: String) {
        sortFailureMessage = message
    }

    func recordSortSuccess() {
        sortFailureMessage = nil
    }

    func retrySortOrdering() {
        renderer?.retrySortOrdering()
    }

    func prepareSceneConfiguration(
        _ configuration: SplatViewerSceneConfiguration,
        activate: Bool = true
    ) {
        sceneConfiguration = configuration
        currentBounds = configuration.bounds
        boundsInteractionRevision = renderer?.interactionRevision ?? 0
        isSceneConfigurationActive = false
        if activate {
            _ = activatePreparedSceneConfiguration()
        }
    }

    func updateSceneConfiguration(_ configuration: SplatViewerSceneConfiguration) {
        let previous = sceneConfiguration
        guard previous != configuration else { return }
        if let validationError = configuration.validationError {
            sceneConfiguration = configuration
            currentBounds = nil
            recordLoadFailure(validationError.localizedDescription, retryable: false)
            return
        }
        sceneConfiguration = configuration
        if let bounds = configuration.bounds {
            currentBounds = bounds
        } else if previous.bounds != nil {
            currentBounds = nil
        }
        guard isSceneConfigurationActive else { return }
        if previous.isViewOnlyFlipActive != configuration.isViewOnlyFlipActive {
            renderer?.setViewOnlyFlipActive(configuration.isViewOnlyFlipActive)
            boundsInteractionRevision = renderer?.interactionRevision ?? boundsInteractionRevision
        }
        if currentBounds != nil,
           previous.bounds != configuration.bounds
            || previous.openingDirection != configuration.openingDirection
            || previous.openingCamera != configuration.openingCamera
            || previous.levelingDirection != configuration.levelingDirection {
            applyCurrentBoundsIfPossible()
        }
    }

    func validatePreparedSceneConfiguration(for request: PreviewLoadRequest) throws {
        try sceneConfiguration.validate()
        if request.url != nil, currentBounds == nil {
            throw SplatViewerConfigurationError.missingAuthenticatedSceneBounds
        }
    }

    @discardableResult
    func activatePreparedSceneConfiguration(requestDraw: Bool = true) -> Bool {
        guard !isSceneConfigurationActive else { return true }
        do {
            try sceneConfiguration.validate()
        } catch {
            recordLoadFailure(error.localizedDescription, retryable: false)
            return false
        }
        guard let renderer else {
            isSceneConfigurationActive = true
            return true
        }
        let accepted = renderer.activateSceneConfiguration(
            bounds: currentBounds,
            openingDirection: sceneConfiguration.openingDirection,
            openingCamera: sceneConfiguration.openingCamera,
            levelingDirection: sceneConfiguration.levelingDirection,
            isViewOnlyFlipActive: sceneConfiguration.isViewOnlyFlipActive,
            ifInteractionRevisionMatches: boundsInteractionRevision,
            preservingView: sceneConfiguration.preservesCamera,
            requestDraw: requestDraw
        )
        guard accepted else {
            let error = SplatViewerConfigurationError.sceneBoundsOutsideSupportedRange
            recordLoadFailure(error.localizedDescription, retryable: false)
            return false
        }
        isSceneConfigurationActive = true
        return true
    }

    func resetSceneConfiguration() {
        currentBounds = nil
        isSceneConfigurationActive = false
    }

    private func applyCurrentBoundsIfPossible() {
        guard isSceneConfigurationActive, let bounds = currentBounds else { return }
        _ = renderer?.applyBounds(
            center: bounds.center,
            radius: bounds.radius,
            openingDirection: sceneConfiguration.openingDirection,
            openingCamera: sceneConfiguration.openingCamera,
            levelingDirection: sceneConfiguration.levelingDirection,
            ifInteractionRevisionMatches: boundsInteractionRevision,
            preservingView: sceneConfiguration.preservesCamera
        )
    }

    func resetForEmptyViewport() {
        errorMessage = nil
        isLoading = false
        isUpdating = false
        hasRenderedPreview = false
        sortFailureMessage = nil
        isLoadFailureRetryable = false
        sceneConfiguration = SplatViewerSceneConfiguration()
        resetSceneConfiguration()
    }
}

@MainActor
enum MetalKitSceneView {
    @MainActor
    final class Coordinator {
        var renderer: MetalKitSceneRenderer?
        weak var controller: SplatViewerController?
        weak var interactiveView: InteractiveMTKView?
        var onLoadStateChanged: ((SplatViewerLoadState) -> Void)?
        var loadTask: Task<Void, Never>?
        var deferredLoadTask: Task<Void, Never>?
        var scheduledEvaluationTask: Task<Void, Never>?
        var initializationFailureTask: Task<Void, Never>?
        private var initializationFailureMessage: String?
        private var initializationFailurePublicationControllerID: ObjectIdentifier?
        var planner = PreviewReloadPlanner()
        private var sceneConfigurations: [PreviewLoadRequest: SplatViewerSceneConfiguration] = [:]
        private(set) var displayedRequest: PreviewLoadRequest?

        deinit {
            loadTask?.cancel()
            deferredLoadTask?.cancel()
            scheduledEvaluationTask?.cancel()
            initializationFailureTask?.cancel()
        }

        func requestLoad(
            url: URL?,
            reloadToken: Int,
            loadAttemptRevision: Int = 0,
            configuration: SplatViewerSceneConfiguration
        ) {
            if let initializationFailureMessage {
                interactiveView?.setViewerLoadState(.failed)
                scheduleInitializationFailurePublication(initializationFailureMessage)
                return
            }
            let request = PreviewLoadRequest(
                url: url,
                reloadToken: reloadToken,
                loadAttemptRevision: loadAttemptRevision
            )
            sceneConfigurations[request] = configuration
            if displayedRequest != request,
               planner.lastHandledRequest != request,
               planner.inFlightRequest != request {
                interactiveView?.setViewerLoadState(
                    controller?.hasRenderedPreview == true ? .ready : .loading
                )
            }
            if displayedRequest == request, planner.inFlightRequest == nil {
                let configurationChanged = controller?.sceneConfiguration != configuration
                controller?.updateSceneConfiguration(configuration)
                if configurationChanged,
                   let controller,
                   controller.errorMessage == nil,
                   controller.hasRenderedPreview {
                    Task { [weak self] in
                        await Task.yield()
                        guard let self,
                              self.displayedRequest == request,
                              self.planner.latestRequested == request,
                              self.planner.inFlightRequest == nil,
                              self.controller?.errorMessage == nil else { return }
                        self.onLoadStateChanged?(.ready)
                    }
                }
            }
            planner.request(request)
            if let inFlightRequest = planner.inFlightRequest, inFlightRequest.url != request.url {
                loadTask?.cancel()
            }
            scheduleLoadEvaluation()
        }

        func recordInteraction() {
            planner.recordInteraction(now: Date())
            scheduleLoadEvaluation()
        }

        func setContinuousInteraction(_ active: Bool) {
            let wasActive = planner.isContinuouslyInteracting
            planner.setContinuousInteraction(active, now: Date())
            if wasActive, !active {
                scheduleLoadEvaluation()
            }
        }

        func scheduleInitializationFailure(_ message: String) {
            if initializationFailureMessage != message {
                initializationFailurePublicationControllerID = nil
                initializationFailureTask?.cancel()
                initializationFailureTask = nil
            }
            initializationFailureMessage = message
            interactiveView?.setViewerLoadState(.failed)
            scheduleInitializationFailurePublication(message)
        }

        private func scheduleInitializationFailurePublication(_ message: String) {
            guard initializationFailureTask == nil, let controller else { return }
            let controllerID = ObjectIdentifier(controller)
            if initializationFailurePublicationControllerID == controllerID,
               controller.errorMessage == message {
                return
            }
            initializationFailureTask = Task { [weak self] in
                await Task.yield()
                guard let self else { return }
                self.initializationFailureTask = nil
                guard !Task.isCancelled,
                      self.initializationFailureMessage == message,
                      let controller = self.controller else {
                    return
                }
                let controllerID = ObjectIdentifier(controller)
                if self.initializationFailurePublicationControllerID == controllerID,
                   controller.errorMessage == message {
                    return
                }
                controller.recordLoadFailure(message, retryable: false)
                controller.isLoading = false
                controller.isUpdating = false
                self.initializationFailurePublicationControllerID = controllerID
                self.onLoadStateChanged?(.failed(message))
            }
        }

        private func scheduleLoadEvaluation() {
            guard scheduledEvaluationTask == nil else { return }
            scheduledEvaluationTask = Task { [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                self.scheduledEvaluationTask = nil
                self.evaluateAndStartLoad()
            }
        }

        private func evaluateAndStartLoad() {
            guard let renderer, let controller else { return }
            switch planner.nextDecision(now: Date()) {
            case .none:
                return
            case .deferLoad(let delay):
                scheduleDeferredLoad(after: delay)
            case .start(let request, let forceReload):
                deferredLoadTask?.cancel()
                deferredLoadTask = nil
                let refreshesDisplayedModel = displayedRequest.map {
                    $0.url == request.url && $0.reloadToken != request.reloadToken
                } ?? false
                startLoad(
                    request: request,
                    forceReload: forceReload || refreshesDisplayedModel,
                    renderer: renderer,
                    controller: controller
                )
            }
        }

        private func scheduleDeferredLoad(after delay: TimeInterval) {
            deferredLoadTask?.cancel()
            deferredLoadTask = Task { [weak self] in
                guard let self else { return }
                let nanos = UInt64(max(0, delay) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                self.deferredLoadTask = nil
                self.evaluateAndStartLoad()
            }
        }

        private func startLoad(
            request: PreviewLoadRequest,
            forceReload: Bool,
            renderer: MetalKitSceneRenderer,
            controller: SplatViewerController
        ) {
            let configuration = sceneConfigurations[request] ?? SplatViewerSceneConfiguration()
            controller.prepareSceneConfiguration(
                configuration,
                activate: false
            )
            let keepsRenderedPreview = controller.hasRenderedPreview
            controller.beginLoadAttempt()
            interactiveView?.setViewerLoadState(keepsRenderedPreview ? .ready : .loading)
            onLoadStateChanged?(.loading)

            loadTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.loadTask = nil
                    self.planner.completeInFlight(cancelled: Task.isCancelled)
                    let retainedRequests = Set([
                        self.displayedRequest,
                        self.planner.latestRequested,
                        self.planner.pendingRequest,
                        self.planner.inFlightRequest,
                    ].compactMap { $0 })
                    self.sceneConfigurations = self.sceneConfigurations.filter {
                        retainedRequests.contains($0.key)
                    }
                    self.evaluateAndStartLoad()
                }
                do {
                    try controller.validatePreparedSceneConfiguration(for: request)
                    guard !Task.isCancelled else { return }
                    if let latestConfiguration = self.sceneConfigurations[request] {
                        controller.updateSceneConfiguration(latestConfiguration)
                    }
                    try controller.validatePreparedSceneConfiguration(for: request)
                    let requestedModel = request.url.map { ModelIdentifier.gaussianSplat($0) }
                    let preparedModel = try await renderer.prepareModelLoad(
                        requestedModel,
                        forceReload: forceReload
                    )
                    guard !Task.isCancelled,
                          self.planner.latestRequested == request else {
                        return
                    }
                    if let latestConfiguration = self.sceneConfigurations[request] {
                        controller.updateSceneConfiguration(latestConfiguration)
                    }
                    try controller.validatePreparedSceneConfiguration(for: request)
                    guard controller.activatePreparedSceneConfiguration(requestDraw: false) else {
                        throw SplatViewerConfigurationError.sceneBoundsOutsideSupportedRange
                    }
                    await renderer.sortForFirstFrame(of: preparedModel)
                    guard !Task.isCancelled, self.planner.latestRequested == request else { return }
                    if let latestConfiguration = self.sceneConfigurations[request] {
                        controller.updateSceneConfiguration(latestConfiguration)
                    }
                    try controller.validatePreparedSceneConfiguration(for: request)
                    renderer.commitPreparedModelLoad(preparedModel)
                    self.displayedRequest = request
                    controller.recordLoadSuccess()
                    controller.isLoading = false
                    controller.isUpdating = false
                    controller.hasRenderedPreview = request.url != nil
                    self.interactiveView?.setViewerLoadState(.ready)
                    self.onLoadStateChanged?(.ready)
                } catch {
                    guard !Task.isCancelled,
                          self.planner.latestRequested == request else {
                        return
                    }
                    controller.isLoading = false
                    controller.isUpdating = false
                    controller.recordLoadFailure(
                        SplatViewerController.loadFailureMessage(for: error),
                        retryable: !(error is SplatViewerConfigurationError)
                            && SplatRenderer.isRetryableLoadError(error)
                    )
                    if controller.hasRenderedPreview {
                        self.interactiveView?.setViewerLoadState(.ready)
                    } else {
                        self.interactiveView?.setViewerLoadState(.failed)
                    }
                    self.onLoadStateChanged?(.failed(error.localizedDescription))
                    print("Error loading model: \(error.localizedDescription)")
                }
            }
        }
    }

    static func cancelLoads(of coordinator: Coordinator) {
        coordinator.loadTask?.cancel()
        coordinator.deferredLoadTask?.cancel()
        coordinator.scheduledEvaluationTask?.cancel()
        coordinator.initializationFailureTask?.cancel()
    }

    static func tearDown(_ nsView: MTKView, coordinator: Coordinator) {
        coordinator.controller?.resetSceneConfiguration()
        cancelLoads(of: coordinator)
        if let interactiveView = nsView as? InteractiveMTKView {
            interactiveView.onOrbit = nil
            interactiveView.onScrollZoom = nil
            interactiveView.onMagnify = nil
            interactiveView.onPan = nil
            interactiveView.onFreeLook = nil
            interactiveView.onKeyboardCommand = nil
            interactiveView.onStageKey = nil
            interactiveView.onMovementInputChanged = nil
            interactiveView.onInteractionActivity = nil
            interactiveView.onPointerMoved = nil
            interactiveView.clickTarget = nil
            interactiveView.onClick = nil
            interactiveView.onDoubleClick = nil
            interactiveView.onWindowChanged = nil
        }
        if coordinator.controller?.renderer === coordinator.renderer {
            coordinator.controller?.renderer = nil
        }
        coordinator.renderer?.onSortFailure = nil
        coordinator.renderer?.onSortSuccess = nil
        nsView.delegate = nil
        coordinator.renderer = nil
        coordinator.interactiveView = nil
        coordinator.controller = nil
    }
}

enum SplatViewerAccessibilityLoadState: String {
    case loading = "Loading"
    case ready = "Ready"
    case failed = "Failed"
}

enum ViewerHandleDragPhase: Equatable, Sendable {
    case began
    case changed
    case ended
}

final class InteractiveMTKView: MTKView {
    var onOrbit: ((CGFloat, CGFloat) -> Void)?
    var onScrollZoom: ((CGFloat, CGPoint) -> Void)?
    var onMagnify: ((CGFloat, CGPoint) -> Void)?
    var onPan: ((CGFloat, CGFloat) -> Void)?
    var onFreeLook: ((CGFloat, CGFloat) -> Void)?
    var onKeyboardCommand: ((ViewerKeyboardCommand) -> Void)?
    var onStageKey: ((ViewerStageKey, ViewerKeyPhase) -> Bool)?
    var onMovementInputChanged: ((Set<ViewerMovementKey>, Bool, Bool) -> Void)?
    var onInteractionActivity: (() -> Void)?
    var onPointerMoved: ((CGPoint?) -> Void)?
    var clickTarget: ((CGPoint) -> Bool)?
    var onClick: ((CGPoint) -> Void)?
    var onDoubleClick: ((CGPoint) -> Void)?
    var onWindowChanged: ((NSWindow?) -> Void)?
    var handleTarget: ((CGPoint) -> Bool)?
    var onHandleDrag: ((ViewerHandleDragPhase, CGPoint, ViewerKeyboardModifiers) -> Void)?

    private var lastLocation: NSPoint?
    private var activePointerButton: Int?
    private var lastHandlePoint: CGPoint?
    private var activeDragMode: ViewerDragMode?
    private var pendingClickLocation: NSPoint?
    private var isPendingDoubleClick = false
    private var heldMovementKeys: Set<ViewerMovementKey> = []
    private var isSprintKeyHeld = false
    private var isSlowKeyHeld = false
    private var isHoldingSpace = false
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        configureInteractionSurface()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        configureInteractionSurface()
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    @objc func fitSplatToView(_ sender: Any?) {
        onKeyboardCommand?(.fit)
    }

    @objc func resetSplatView(_ sender: Any?) {
        onKeyboardCommand?(.reset)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setViewerLoadState(_ state: SplatViewerAccessibilityLoadState) {
        setAccessibilityValue(state.rawValue)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            clearHeldMovementInput()
        }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        guard activePointerButton == nil else { return }
        let point = viewerPoint(for: event)
        if !event.modifierFlags.contains(.control), handleTarget?(point) == true {
            window?.makeFirstResponder(self)
            onInteractionActivity?()
            activePointerButton = event.buttonNumber
            lastHandlePoint = point
            onHandleDrag?(.began, point, ViewerKeyboardModifiers(event.modifierFlags))
            return
        }
        let mode = ViewerPointerCommand.dragMode(
            forPrimaryButtonWith: ViewerKeyboardModifiers(event.modifierFlags)
        )
        beginDrag(with: event, mode: mode)
        if mode == .orbit, event.clickCount >= 2, onDoubleClick != nil {
            isPendingDoubleClick = true
            pendingClickLocation = event.locationInWindow
        } else if mode == .orbit, clickTarget?(viewerPoint(for: event)) == true {
            pendingClickLocation = event.locationInWindow
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard activePointerButton == event.buttonNumber else { return }
        if lastHandlePoint != nil {
            onInteractionActivity?()
            let point = viewerPoint(for: event)
            lastHandlePoint = point
            onHandleDrag?(.changed, point, ViewerKeyboardModifiers(event.modifierFlags))
            return
        }
        continueDrag(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        beginDrag(with: event, mode: ViewerPointerCommand.secondaryButtonDragMode)
    }

    override func rightMouseDragged(with event: NSEvent) {
        continueDrag(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        finishCameraDrag(with: event)
        super.rightMouseUp(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        beginDrag(with: event, mode: ViewerPointerCommand.middleButtonDragMode)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2 else {
            super.otherMouseDragged(with: event)
            return
        }
        continueDrag(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        finishCameraDrag(with: event)
        super.otherMouseUp(with: event)
    }

    private func beginDrag(with event: NSEvent, mode: ViewerDragMode) {
        guard activePointerButton == nil else { return }
        window?.makeFirstResponder(self)
        onInteractionActivity?()
        activePointerButton = event.buttonNumber
        lastLocation = event.locationInWindow
        activeDragMode = mode
        pendingClickLocation = nil
        isPendingDoubleClick = false
    }

    private func continueDrag(with event: NSEvent) {
        guard activePointerButton == event.buttonNumber, let last = lastLocation else { return }
        onInteractionActivity?()
        let current = event.locationInWindow
        if let origin = pendingClickLocation {
            guard hypot(current.x - origin.x, current.y - origin.y)
                    > ViewerOverlayStyle.clickSlopPoints else { return }
            pendingClickLocation = nil
        }
        let deltaX = current.x - last.x
        let deltaY = current.y - last.y
        lastLocation = current

        switch activeDragMode {
        case .pan:
            onPan?(deltaX, deltaY)
        case .freeLook:
            onFreeLook?(deltaX, AppPreferences.verticalLookDelta(deltaY))
        case .orbit, nil:
            onOrbit?(deltaX, AppPreferences.verticalLookDelta(deltaY))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        onInteractionActivity?()
        if let orbit = AppPreferences.scrollOrbitDelta(for: event) {
            onOrbit?(orbit.width, AppPreferences.verticalLookDelta(orbit.height))
            return
        }
        onScrollZoom?(event.scrollingDeltaY, viewerPoint(for: event))
    }

    override func magnify(with event: NSEvent) {
        onInteractionActivity?()
        onMagnify?(event.magnification, viewerPoint(for: event))
    }

    override func mouseUp(with event: NSEvent) {
        guard activePointerButton == event.buttonNumber else {
            super.mouseUp(with: event)
            return
        }
        onInteractionActivity?()
        let endedHandle = lastHandlePoint != nil
        let released = event.locationInWindow
        let isClick = pendingClickLocation.map {
            hypot(released.x - $0.x, released.y - $0.y) <= ViewerOverlayStyle.clickSlopPoints
        } ?? false
        let isDoubleClick = isPendingDoubleClick
        let point = viewerPoint(for: event)
        clearPointerInteraction()
        if endedHandle {
            onHandleDrag?(.ended, point, ViewerKeyboardModifiers(event.modifierFlags))
        } else if isClick {
            if isDoubleClick { onDoubleClick?(point) } else { onClick?(point) }
        }
        super.mouseUp(with: event)
    }

    private func finishCameraDrag(with event: NSEvent) {
        guard activePointerButton == event.buttonNumber else { return }
        onInteractionActivity?()
        clearPointerInteraction()
    }

    private func clearPointerInteraction() {
        activePointerButton = nil
        activeDragMode = nil
        lastLocation = nil
        lastHandlePoint = nil
        pendingClickLocation = nil
        isPendingDoubleClick = false
    }

    private func finishInterruptedPointerInteraction() {
        let handlePoint = lastHandlePoint
        clearPointerInteraction()
        if let handlePoint { onHandleDrag?(.ended, handlePoint, []) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        onPointerMoved?(viewerPoint(for: event))
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onPointerMoved?(nil)
        super.mouseExited(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let nonTraversalModifiers = event.modifierFlags.intersection([.command, .control, .option])
        if event.keyCode == 48, nonTraversalModifiers.isEmpty {
            if event.modifierFlags.contains(.shift) {
                window?.selectPreviousKeyView(nil)
            } else {
                window?.selectNextKeyView(nil)
            }
            return
        }

        // swallow key repeat or macOS plays that obnoxious NSBeep bonk while you fly
        if let movementKey = ViewerKeyboardCommand.resolveMovementKey(keyCode: event.keyCode),
           !ViewerKeyboardModifiers(event.modifierFlags).blocksMovement {
            guard !event.isARepeat else { return }
            onInteractionActivity?()
            let isShiftHeld = event.modifierFlags.contains(.shift)
            let isOptionHeld = event.modifierFlags.contains(.option)
            if heldMovementKeys.insert(movementKey).inserted
                || isShiftHeld != isSprintKeyHeld
                || isOptionHeld != isSlowKeyHeld {
                isSprintKeyHeld = isShiftHeld
                isSlowKeyHeld = isOptionHeld
                onMovementInputChanged?(heldMovementKeys, isSprintKeyHeld, isSlowKeyHeld)
            }
            return
        }

        guard let command = ViewerKeyboardCommand.resolve(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: ViewerKeyboardModifiers(event.modifierFlags)
        ) else {
            if let key = stageKey(for: event),
               onStageKey?(key, .down(isRepeat: event.isARepeat)) == true {
                if key == .holdPhoto {
                    isHoldingSpace = true
                }
                return
            }
            super.keyDown(with: event)
            return
        }
        onInteractionActivity?()
        onKeyboardCommand?(command)
    }

    override func keyUp(with event: NSEvent) {
        // dont gate keyUp on modifier flags or releasing shift before W leaves strafe stuck
        guard let movementKey = ViewerKeyboardCommand.resolveMovementKey(
            keyCode: event.keyCode
        ) else {
            if event.keyCode == ViewerStageKey.spaceKeyCode {
                isHoldingSpace = false
                if onStageKey?(.holdPhoto, .up) == true {
                    return
                }
            }
            super.keyUp(with: event)
            return
        }
        if heldMovementKeys.remove(movementKey) != nil {
            onMovementInputChanged?(heldMovementKeys, isSprintKeyHeld, isSlowKeyHeld)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let isShiftHeld = event.modifierFlags.contains(.shift)
        let isOptionHeld = event.modifierFlags.contains(.option)
        let blocksMovement = ViewerKeyboardModifiers(event.modifierFlags).blocksMovement
        if blocksMovement, isHoldingSpace {
            isHoldingSpace = false
            _ = onStageKey?(.holdPhoto, .up)
        }
        // AppKit drops keyUp events while Cmd is down, so clear held flight keys immediately
        let droppedKeys = blocksMovement && !heldMovementKeys.isEmpty
        if droppedKeys {
            heldMovementKeys.removeAll()
        }
        if droppedKeys || isShiftHeld != isSprintKeyHeld || isOptionHeld != isSlowKeyHeld {
            isSprintKeyHeld = isShiftHeld
            isSlowKeyHeld = isOptionHeld
            onMovementInputChanged?(heldMovementKeys, isSprintKeyHeld, isSlowKeyHeld)
        }
        super.flagsChanged(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didResignKeyNotification,
            object: nil
        )
        clearHeldMovementInput()
        finishInterruptedPointerInteraction()
        onWindowChanged?(window)
        guard let window else { return }
        if window.firstResponder === window {
            window.makeFirstResponder(self)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidResignKey(_:)),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        clearHeldMovementInput()
        finishInterruptedPointerInteraction()
    }

    private func clearHeldMovementInput() {
        if isHoldingSpace {
            isHoldingSpace = false
            _ = onStageKey?(.holdPhoto, .up)
        }
        guard !heldMovementKeys.isEmpty || isSprintKeyHeld || isSlowKeyHeld else { return }
        heldMovementKeys.removeAll()
        isSprintKeyHeld = false
        isSlowKeyHeld = false
        onMovementInputChanged?(heldMovementKeys, isSprintKeyHeld, isSlowKeyHeld)
    }

    private func stageKey(for event: NSEvent) -> ViewerStageKey? {
        ViewerStageKey.resolve(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: ViewerKeyboardModifiers(event.modifierFlags)
        )
    }

    private func viewerPoint(for event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x, y: bounds.height - local.y)
    }

    private func configureInteractionSurface() {
        focusRingType = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("result.viewer")
        setAccessibilityLabel("Interactive 3D splat viewer")
        setViewerLoadState(.loading)
        setAccessibilityChildren([])
    }

    override func accessibilityHelp() -> String? {
        Self.accessibilityHelp(scrollGesture: AppPreferences.viewerScrollGesture)
    }

    nonisolated static func accessibilityHelp(scrollGesture: AppPreferences.ScrollGesture) -> String {
        let zoom = switch scrollGesture {
        case .zoom: "Scroll or pinch zooms. "
        case .orbit: "Scrolling on a trackpad orbits; pinch or a scroll wheel zooms. "
        }
        return "Drag to orbit. Right-drag or Control-drag looks around. Option-drag pans. "
            + zoom
            + "Hold W, A, S, D to fly, E and Q to fly up and down, "
            + "Shift to fly faster, and Option to fly slower. Press F to fit or R to reset."
    }
}
