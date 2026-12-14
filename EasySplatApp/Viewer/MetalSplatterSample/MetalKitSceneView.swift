import SwiftUI
import MetalKit
import AppKit
import Combine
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
    private enum ValidationState: Equatable {
        case valid(bounds: ViewerSceneBounds?)
        case invalid(SplatViewerConfigurationError)
    }

    private let validationState: ValidationState
    let openingDirection: SIMD3<Float>?
    let openingCamera: ViewerOpeningCamera?
    let levelingDirection: SIMD3<Float>?
    let isViewOnlyFlipActive: Bool
    let preservesCamera: Bool

    var bounds: ViewerSceneBounds? {
        if case .valid(let bounds) = validationState { return bounds }
        return nil
    }

    var validationError: SplatViewerConfigurationError? {
        if case .invalid(let error) = validationState { return error }
        return nil
    }

    init(
        bounds: ViewerSceneBounds? = nil,
        openingDirection: SIMD3<Float>? = nil,
        openingCamera: ViewerOpeningCamera? = nil,
        levelingDirection: SIMD3<Float>? = nil,
        isViewOnlyFlipActive: Bool = false,
        preservesCamera: Bool = false
    ) {
        self.preservesCamera = preservesCamera
        if let bounds,
           !ViewerCameraState.canRepresentSceneBounds(
               center: bounds.center,
               radius: bounds.radius
           ) {
            self.validationState = .invalid(.sceneBoundsOutsideSupportedRange)
        } else {
            self.validationState = .valid(bounds: bounds)
        }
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

    enum RequestStatus: Equatable {
        case idle
        case inFlight(PreviewLoadRequest)
        case handled(PreviewLoadRequest)
    }

    enum InteractionState: Equatable {
        case idle(since: Date?)
        case continuous
    }

    private(set) var pendingRequest: PreviewLoadRequest?
    private(set) var status: RequestStatus = .idle
    private(set) var interaction: InteractionState = .idle(since: nil)

    var inFlightRequest: PreviewLoadRequest? {
        if case .inFlight(let request) = status { return request }
        return nil
    }

    var lastHandledRequest: PreviewLoadRequest? {
        if case .handled(let request) = status { return request }
        return nil
    }

    var latestRequested: PreviewLoadRequest? {
        pendingRequest ?? inFlightRequest ?? lastHandledRequest
    }

    var lastInteractionAt: Date? {
        if case .idle(let date) = interaction { return date }
        return nil
    }

    var isContinuouslyInteracting: Bool {
        interaction == .continuous
    }

    mutating func setContinuousInteraction(_ active: Bool, now: Date) {
        if active {
            interaction = .continuous
        } else if case .continuous = interaction {
            interaction = .idle(since: now)
        }
    }

    mutating func request(_ request: PreviewLoadRequest) {
        pendingRequest = request
    }

    mutating func recordInteraction(now: Date) {
        guard case .idle = interaction else { return }
        interaction = .idle(since: now)
    }

    mutating func nextDecision(now: Date, idleDelay: TimeInterval = interactionIdleDelay) -> PreviewLoadDecision {
        if case .inFlight = status {
            return .none
        }

        guard let target = pendingRequest else {
            return .none
        }

        if case .handled(let handled) = status, handled == target {
            pendingRequest = nil
            return .none
        }

        switch interaction {
        case .continuous:
            return .deferLoad(idleDelay)
        case .idle(let lastInteractionAt):
            if let lastInteractionAt {
                let elapsed = now.timeIntervalSince(lastInteractionAt)
                if elapsed < idleDelay {
                    return .deferLoad(max(0, idleDelay - elapsed))
                }
            }
        }

        let forceReload: Bool = if case .handled(let last) = status {
            last.url == target.url
        } else {
            false
        }
        status = .inFlight(target)
        pendingRequest = nil
        return .start(request: target, forceReload: forceReload)
    }

    mutating func completeInFlight(cancelled: Bool = false) {
        guard case .inFlight(let completed) = status else { return }
        if cancelled {
            status = .idle
            return
        }
        status = .handled(completed)
        if pendingRequest == completed {
            pendingRequest = nil
        }
    }
}

@MainActor
final class SplatViewerController: ObservableObject {
    enum LoadPhase: Equatable {
        case empty
        case loading(hasRenderedContent: Bool)
        case ready(hasRenderedContent: Bool)
        case failed(message: String, retryable: Bool, hasRenderedContent: Bool)
    }

    private enum SceneConfigurationState {
        case none
        case prepared(SplatViewerSceneConfiguration, interactionRevision: UInt64)
        case active(SplatViewerSceneConfiguration, interactionRevision: UInt64)
    }

    @Published private(set) var loadPhase: LoadPhase = .empty
    @Published private(set) var loadAttemptRevision = 0
    @Published private(set) var sortFailureMessage: String?
    var renderer: MetalKitSceneRenderer?
    private var configurationState: SceneConfigurationState = .none

    var errorMessage: String? {
        if case .failed(let message, _, _) = loadPhase { return message }
        return nil
    }

    var isLoading: Bool {
        if case .loading(false) = loadPhase { return true }
        return false
    }

    var isUpdating: Bool {
        if case .loading(true) = loadPhase { return true }
        return false
    }

    var hasRenderedPreview: Bool {
        switch loadPhase {
        case .empty: false
        case .loading(let has), .ready(let has), .failed(_, _, let has): has
        }
    }

    var isLoadFailureRetryable: Bool {
        if case .failed(_, let retryable, _) = loadPhase { return retryable }
        return false
    }

    var sceneConfiguration: SplatViewerSceneConfiguration {
        switch configurationState {
        case .none: SplatViewerSceneConfiguration()
        case .prepared(let config, _), .active(let config, _): config
        }
    }

    var currentBounds: ViewerSceneBounds? {
        sceneConfiguration.bounds
    }

    func resetCamera(duration: TimeInterval = 0) {
        renderer?.resetCamera(duration: duration)
    }

    func fitToView(duration: TimeInterval = 0) {
        renderer?.fitToView(duration: duration)
    }

    var canRetryLoad: Bool {
        if case .failed(_, true, _) = loadPhase { return true }
        return false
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
        loadPhase = .loading(hasRenderedContent: hasRenderedPreview)
    }

    func recordLoadFailure(_ message: String, retryable: Bool = true) {
        loadPhase = .failed(
            message: message,
            retryable: retryable,
            hasRenderedContent: hasRenderedPreview
        )
    }

    func recordLoadSuccess(hasRenderedContent: Bool? = nil) {
        loadPhase = .ready(hasRenderedContent: hasRenderedContent ?? hasRenderedPreview)
    }

    @discardableResult
    func retryFailedLoad() -> Bool {
        guard canRetryLoad else { return false }
        loadPhase = hasRenderedPreview ? .ready(hasRenderedContent: true) : .empty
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
        configurationState = .prepared(
            configuration,
            interactionRevision: renderer?.interactionRevision ?? 0
        )
        if activate {
            _ = activatePreparedSceneConfiguration()
        }
    }

    func updateSceneConfiguration(_ configuration: SplatViewerSceneConfiguration) {
        let previous = sceneConfiguration
        guard previous != configuration else { return }
        let revision: UInt64
        let isActive: Bool
        switch configurationState {
        case .none:
            revision = renderer?.interactionRevision ?? 0
            isActive = false
        case .prepared(_, let storedRevision):
            revision = storedRevision
            isActive = false
        case .active(_, let storedRevision):
            revision = storedRevision
            isActive = true
        }
        if let validationError = configuration.validationError {
            configurationState = isActive
                ? .active(configuration, interactionRevision: revision)
                : .prepared(configuration, interactionRevision: revision)
            recordLoadFailure(validationError.localizedDescription, retryable: false)
            return
        }
        configurationState = isActive
            ? .active(configuration, interactionRevision: revision)
            : .prepared(configuration, interactionRevision: revision)
        guard isActive else { return }
        var nextRevision = revision
        if previous.isViewOnlyFlipActive != configuration.isViewOnlyFlipActive {
            renderer?.setViewOnlyFlipActive(configuration.isViewOnlyFlipActive)
            nextRevision = renderer?.interactionRevision ?? revision
            configurationState = .active(configuration, interactionRevision: nextRevision)
        }
        if configuration.bounds != nil,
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
        let configuration: SplatViewerSceneConfiguration
        let revision: UInt64
        switch configurationState {
        case .active:
            return true
        case .none:
            configuration = SplatViewerSceneConfiguration()
            revision = renderer?.interactionRevision ?? 0
        case .prepared(let prepared, let storedRevision):
            configuration = prepared
            revision = storedRevision
        }
        do {
            try configuration.validate()
        } catch {
            recordLoadFailure(error.localizedDescription, retryable: false)
            return false
        }
        guard let renderer else {
            configurationState = .active(configuration, interactionRevision: revision)
            return true
        }
        let accepted = renderer.activateSceneConfiguration(
            bounds: configuration.bounds,
            openingDirection: configuration.openingDirection,
            openingCamera: configuration.openingCamera,
            levelingDirection: configuration.levelingDirection,
            isViewOnlyFlipActive: configuration.isViewOnlyFlipActive,
            ifInteractionRevisionMatches: revision,
            preservingView: configuration.preservesCamera,
            requestDraw: requestDraw
        )
        guard accepted else {
            let error = SplatViewerConfigurationError.sceneBoundsOutsideSupportedRange
            recordLoadFailure(error.localizedDescription, retryable: false)
            return false
        }
        configurationState = .active(configuration, interactionRevision: revision)
        return true
    }

    func resetSceneConfiguration() {
        configurationState = .none
    }

    private func applyCurrentBoundsIfPossible() {
        guard case .active(let configuration, let revision) = configurationState,
              let bounds = configuration.bounds else { return }
        _ = renderer?.applyBounds(
            center: bounds.center,
            radius: bounds.radius,
            openingDirection: configuration.openingDirection,
            openingCamera: configuration.openingCamera,
            levelingDirection: configuration.levelingDirection,
            ifInteractionRevisionMatches: revision,
            preservingView: configuration.preservesCamera
        )
    }

    func resetForEmptyViewport() {
        loadPhase = .empty
        sortFailureMessage = nil
        resetSceneConfiguration()
    }
}

@MainActor
enum MetalKitSceneView {
    @MainActor
    final class Coordinator {
        private enum CoordinatorState {
            case active(
                loadTask: Task<Void, Never>?,
                deferredLoadTask: Task<Void, Never>?,
                scheduledEvaluationTask: Task<Void, Never>?
            )
            case initFailed(
                message: String,
                publicationTask: Task<Void, Never>?,
                publishedToControllerID: ObjectIdentifier?
            )
        }

        var renderer: MetalKitSceneRenderer?
        weak var controller: SplatViewerController?
        weak var interactiveView: InteractiveMTKView?
        var onLoadStateChanged: ((SplatViewerLoadState) -> Void)?
        private var state: CoordinatorState = .active(
            loadTask: nil,
            deferredLoadTask: nil,
            scheduledEvaluationTask: nil
        )
        var planner = PreviewReloadPlanner()
        private var sceneConfigurations: [PreviewLoadRequest: SplatViewerSceneConfiguration] = [:]
        private(set) var displayedRequest: PreviewLoadRequest?

        deinit {
            switch state {
            case .active(let loadTask, let deferredLoadTask, let scheduledEvaluationTask):
                loadTask?.cancel()
                deferredLoadTask?.cancel()
                scheduledEvaluationTask?.cancel()
            case .initFailed(_, let publicationTask, _):
                publicationTask?.cancel()
            }
        }

        fileprivate func cancelAllTasks() {
            switch state {
            case .active(let loadTask, let deferredLoadTask, let scheduledEvaluationTask):
                loadTask?.cancel()
                deferredLoadTask?.cancel()
                scheduledEvaluationTask?.cancel()
                state = .active(loadTask: nil, deferredLoadTask: nil, scheduledEvaluationTask: nil)
            case .initFailed(let message, let publicationTask, let publishedID):
                publicationTask?.cancel()
                state = .initFailed(
                    message: message,
                    publicationTask: nil,
                    publishedToControllerID: publishedID
                )
            }
        }

        func requestLoad(
            url: URL?,
            reloadToken: Int,
            loadAttemptRevision: Int = 0,
            configuration: SplatViewerSceneConfiguration
        ) {
            if case .initFailed(let message, _, _) = state {
                interactiveView?.setViewerLoadState(.failed(message))
                scheduleInitializationFailurePublication(message)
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
            if let inFlightRequest = planner.inFlightRequest,
               inFlightRequest.url != request.url,
               case .active(let loadTask, _, _) = state {
                loadTask?.cancel()
            }
            scheduleLoadEvaluation()
        }

        func recordInteraction() {
            planner.recordInteraction(now: Date())
            scheduleLoadEvaluation()
        }

        /// Drawing resumed: start the newest preview load that waited while it was suspended.
        func resumeLoads() {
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
            switch state {
            case .active(let loadTask, let deferredLoadTask, let scheduledEvaluationTask):
                loadTask?.cancel()
                deferredLoadTask?.cancel()
                scheduledEvaluationTask?.cancel()
                state = .initFailed(
                    message: message,
                    publicationTask: nil,
                    publishedToControllerID: nil
                )
            case .initFailed(let currentMessage, let publicationTask, let publishedID):
                if currentMessage != message {
                    publicationTask?.cancel()
                    state = .initFailed(
                        message: message,
                        publicationTask: nil,
                        publishedToControllerID: nil
                    )
                } else {
                    state = .initFailed(
                        message: currentMessage,
                        publicationTask: publicationTask,
                        publishedToControllerID: publishedID
                    )
                }
            }
            interactiveView?.setViewerLoadState(.failed(message))
            scheduleInitializationFailurePublication(message)
        }

        private func scheduleInitializationFailurePublication(_ message: String) {
            guard case .initFailed(let currentMessage, nil, let publishedID) = state,
                  currentMessage == message,
                  let controller else { return }
            let controllerID = ObjectIdentifier(controller)
            if publishedID == controllerID, controller.errorMessage == message {
                return
            }
            let task = Task { [weak self] in
                await Task.yield()
                guard let self else { return }
                guard case .initFailed(let activeMessage, _, let currentPublishedID) = self.state else {
                    return
                }
                self.state = .initFailed(
                    message: activeMessage,
                    publicationTask: nil,
                    publishedToControllerID: currentPublishedID
                )
                guard !Task.isCancelled,
                      activeMessage == message,
                      let controller = self.controller else {
                    return
                }
                let controllerID = ObjectIdentifier(controller)
                if currentPublishedID == controllerID,
                   controller.errorMessage == message {
                    return
                }
                controller.recordLoadFailure(message, retryable: false)
                self.state = .initFailed(
                    message: activeMessage,
                    publicationTask: nil,
                    publishedToControllerID: controllerID
                )
                self.onLoadStateChanged?(.failed(message))
            }
            state = .initFailed(
                message: message,
                publicationTask: task,
                publishedToControllerID: publishedID
            )
        }

        private func scheduleLoadEvaluation() {
            guard case .active(let loadTask, let deferredLoadTask, nil) = state else { return }
            let task = Task { [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                if case .active(let load, let deferred, _) = self.state {
                    self.state = .active(
                        loadTask: load,
                        deferredLoadTask: deferred,
                        scheduledEvaluationTask: nil
                    )
                }
                self.evaluateAndStartLoad()
            }
            state = .active(
                loadTask: loadTask,
                deferredLoadTask: deferredLoadTask,
                scheduledEvaluationTask: task
            )
        }

        private func evaluateAndStartLoad() {
            guard case .active = state, let renderer, let controller else { return }
            // a training preview nobody can see waits, and only the newest one decodes on
            // return; results and unloads never wait
            if renderer.isTrainingPreview, renderer.isDrawingSuspended, planner.inFlightRequest == nil,
               (planner.pendingRequest ?? planner.latestRequested)?.url != nil {
                return
            }
            switch planner.nextDecision(now: Date()) {
            case .none:
                return
            case .deferLoad(let delay):
                scheduleDeferredLoad(after: delay)
            case .start(let request, let forceReload):
                if case .active(let loadTask, let deferredLoadTask, let evalTask) = state {
                    deferredLoadTask?.cancel()
                    state = .active(
                        loadTask: loadTask,
                        deferredLoadTask: nil,
                        scheduledEvaluationTask: evalTask
                    )
                }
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
            // one sleeping task is enough: on waking it asks the planner again, which hands
            // back whatever wait is left after the latest interaction
            guard case .active(let loadTask, nil, let evalTask) = state else { return }
            let task = Task { [weak self] in
                let nanos = UInt64(max(0, delay) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled, let self else { return }
                if case .active(let load, _, let eval) = self.state {
                    self.state = .active(
                        loadTask: load,
                        deferredLoadTask: nil,
                        scheduledEvaluationTask: eval
                    )
                }
                self.evaluateAndStartLoad()
            }
            state = .active(
                loadTask: loadTask,
                deferredLoadTask: task,
                scheduledEvaluationTask: evalTask
            )
        }

        private func startLoad(
            request: PreviewLoadRequest,
            forceReload: Bool,
            renderer: MetalKitSceneRenderer,
            controller: SplatViewerController
        ) {
            guard case .active(_, let deferredTask, let evalTask) = state else { return }
            let configuration = sceneConfigurations[request] ?? SplatViewerSceneConfiguration()
            controller.prepareSceneConfiguration(
                configuration,
                activate: false
            )
            let keepsRenderedPreview = controller.hasRenderedPreview
            controller.beginLoadAttempt()
            interactiveView?.setViewerLoadState(keepsRenderedPreview ? .ready : .loading)
            onLoadStateChanged?(.loading)

            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    if case .active(_, let deferred, let eval) = self.state {
                        self.state = .active(
                            loadTask: nil,
                            deferredLoadTask: deferred,
                            scheduledEvaluationTask: eval
                        )
                    }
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
                    controller.recordLoadSuccess(hasRenderedContent: request.url != nil)
                    self.interactiveView?.setViewerLoadState(.ready)
                    self.onLoadStateChanged?(.ready)
                } catch {
                    guard !Task.isCancelled,
                          self.planner.latestRequested == request else {
                        return
                    }
                    let failureMessage = SplatViewerController.loadFailureMessage(for: error)
                    controller.recordLoadFailure(
                        failureMessage,
                        retryable: !(error is SplatViewerConfigurationError)
                            && SplatRenderer.isRetryableLoadError(error)
                    )
                    if controller.hasRenderedPreview {
                        self.interactiveView?.setViewerLoadState(.ready)
                    } else {
                        self.interactiveView?.setViewerLoadState(.failed(failureMessage))
                    }
                    self.onLoadStateChanged?(.failed(failureMessage))
                    print("Error loading model: \(error.localizedDescription)")
                }
            }
            state = .active(
                loadTask: task,
                deferredLoadTask: deferredTask,
                scheduledEvaluationTask: evalTask
            )
        }
    }

    static func cancelLoads(of coordinator: Coordinator) {
        coordinator.cancelAllTasks()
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
            interactiveView.onVisibilityChanged = nil
            interactiveView.onGeometryChanged = nil
            interactiveView.handleTarget = nil
            interactiveView.onHandleDrag = nil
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

enum ViewerHandleDragPhase: Equatable, Sendable {
    case began
    case changed
    case ended
}

final class InteractiveMTKView: MTKView {
    private struct PendingClick {
        let origin: NSPoint
        let isDoubleClick: Bool
    }

    private enum PointerState {
        case idle
        case handleDrag(button: Int, lastPoint: CGPoint)
        case cameraDrag(button: Int, mode: ViewerDragMode, lastLocation: NSPoint, pendingClick: PendingClick?)
    }

    var onOrbit: ((CGFloat, CGFloat) -> Void)?
    var onScrollZoom: ((CGFloat, CGPoint) -> Void)?
    var onMagnify: ((CGFloat, CGPoint) -> Void)?
    var onPan: ((CGFloat, CGFloat) -> Void)?
    var onFreeLook: ((CGFloat, CGFloat) -> Void)?
    /// The command and whether it came from key repeat.
    var onKeyboardCommand: ((ViewerKeyboardCommand, Bool) -> Void)?
    var onStageKey: ((ViewerStageKey, ViewerKeyPhase) -> Bool)?
    var onMovementInputChanged: ((Set<ViewerMovementKey>, Bool, Bool) -> Void)?
    var onInteractionActivity: (() -> Void)?
    var onPointerMoved: ((CGPoint?) -> Void)?
    var clickTarget: ((CGPoint) -> Bool)?
    var onClick: ((CGPoint) -> Void)?
    var onDoubleClick: ((CGPoint) -> Void)?
    var onWindowChanged: ((NSWindow?) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onGeometryChanged: (() -> Void)?
    var handleTarget: ((CGPoint) -> Bool)?
    var onHandleDrag: ((ViewerHandleDragPhase, CGPoint, ViewerKeyboardModifiers) -> Void)?

    private var pointerState: PointerState = .idle
    private var heldMovementKeys: Set<ViewerMovementKey> = []
    private var isSprintKeyHeld = false
    private var isSlowKeyHeld = false
    private var isHoldingSpace = false
    private var hoverTrackingArea: NSTrackingArea?
    private var visibilityObservation: AnyCancellable?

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
        onKeyboardCommand?(.fit, false)
    }

    @objc func resetSplatView(_ sender: Any?) {
        onKeyboardCommand?(.reset, false)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setViewerLoadState(_ state: SplatViewerLoadState) {
        let label = switch state {
        case .loading: "Loading"
        case .ready: "Ready"
        case .failed: "Failed"
        }
        setAccessibilityValue(label)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            clearHeldMovementInput()
        }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        guard case .idle = pointerState else { return }
        let point = viewerPoint(for: event)
        if !event.modifierFlags.contains(.control), handleTarget?(point) == true {
            window?.makeFirstResponder(self)
            onInteractionActivity?()
            pointerState = .handleDrag(button: event.buttonNumber, lastPoint: point)
            onHandleDrag?(.began, point, ViewerKeyboardModifiers(event.modifierFlags))
            return
        }
        let mode = ViewerPointerCommand.dragMode(
            forPrimaryButtonWith: ViewerKeyboardModifiers(event.modifierFlags)
        )
        let pendingClick: PendingClick?
        if mode == .orbit, event.clickCount >= 2, onDoubleClick != nil {
            pendingClick = PendingClick(origin: event.locationInWindow, isDoubleClick: true)
        } else if mode == .orbit, clickTarget?(point) == true {
            pendingClick = PendingClick(origin: event.locationInWindow, isDoubleClick: false)
        } else {
            pendingClick = nil
        }
        beginDrag(with: event, mode: mode, pendingClick: pendingClick)
    }

    override func mouseDragged(with event: NSEvent) {
        switch pointerState {
        case .handleDrag(let button, _) where button == event.buttonNumber:
            onInteractionActivity?()
            let point = viewerPoint(for: event)
            pointerState = .handleDrag(button: button, lastPoint: point)
            onHandleDrag?(.changed, point, ViewerKeyboardModifiers(event.modifierFlags))
        case .cameraDrag(let button, _, _, _) where button == event.buttonNumber:
            continueDrag(with: event)
        default:
            break
        }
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

    private func beginDrag(with event: NSEvent, mode: ViewerDragMode, pendingClick: PendingClick? = nil) {
        guard case .idle = pointerState else { return }
        window?.makeFirstResponder(self)
        onInteractionActivity?()
        pointerState = .cameraDrag(
            button: event.buttonNumber,
            mode: mode,
            lastLocation: event.locationInWindow,
            pendingClick: pendingClick
        )
    }

    private func continueDrag(with event: NSEvent) {
        guard case .cameraDrag(let button, let mode, let last, var pendingClick) = pointerState,
              button == event.buttonNumber else { return }
        onInteractionActivity?()
        let current = event.locationInWindow
        var leftClickSlop = false
        if let origin = pendingClick?.origin {
            guard hypot(current.x - origin.x, current.y - origin.y)
                    > ViewerOverlayStyle.clickSlopPoints else { return }
            pendingClick = nil
            leftClickSlop = true
        }
        // the event's own deltas keep coming when the pointer is pinned at a screen edge;
        // the location only stands in for the movement held back by the click slop, and for
        // devices that report no deltas
        var deltaX = event.deltaX
        var deltaY = -event.deltaY
        if leftClickSlop || (deltaX == 0 && deltaY == 0) {
            deltaX = current.x - last.x
            deltaY = current.y - last.y
        }
        pointerState = .cameraDrag(
            button: button,
            mode: mode,
            lastLocation: current,
            pendingClick: pendingClick
        )

        switch mode {
        case .pan:
            onPan?(deltaX, deltaY)
        case .freeLook:
            onFreeLook?(deltaX, AppPreferences.verticalLookDelta(deltaY))
        case .orbit:
            onOrbit?(deltaX, AppPreferences.verticalLookDelta(deltaY))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if let orbit = AppPreferences.scrollOrbitDelta(for: event) {
            guard orbit.width.isFinite, orbit.height.isFinite,
                  orbit.width != 0 || orbit.height != 0 else { return }
            onInteractionActivity?()
            onOrbit?(orbit.width, AppPreferences.verticalLookDelta(orbit.height))
            return
        }
        var delta = event.scrollingDeltaY
        guard delta.isFinite, delta != 0 else { return }
        if !event.hasPreciseScrollingDeltas {
            // a wheel reports lines, a trackpad points; one notch should zoom about as far
            // as a short swipe, and the camera still clamps each event to one zoom step
            let lines = min(abs(delta), Constants.wheelMaximumLinesPerEvent)
            delta = (delta < 0 ? -lines : lines) * Constants.wheelPointsPerLine
        }
        guard delta.isFinite, delta != 0 else { return }
        onInteractionActivity?()
        onScrollZoom?(delta, viewerPoint(for: event))
    }

    override func magnify(with event: NSEvent) {
        let magnification = event.magnification
        guard magnification.isFinite, magnification != 0 else { return }
        onInteractionActivity?()
        onMagnify?(magnification, viewerPoint(for: event))
    }

    override func mouseUp(with event: NSEvent) {
        let point = viewerPoint(for: event)
        switch pointerState {
        case .handleDrag(let button, _) where button == event.buttonNumber:
            onInteractionActivity?()
            pointerState = .idle
            onHandleDrag?(.ended, point, ViewerKeyboardModifiers(event.modifierFlags))
        case .cameraDrag(let button, _, _, let pendingClick) where button == event.buttonNumber:
            onInteractionActivity?()
            let released = event.locationInWindow
            pointerState = .idle
            if let pendingClick,
               hypot(released.x - pendingClick.origin.x, released.y - pendingClick.origin.y)
                <= ViewerOverlayStyle.clickSlopPoints {
                if pendingClick.isDoubleClick { onDoubleClick?(point) } else { onClick?(point) }
            }
        default:
            super.mouseUp(with: event)
            return
        }
        super.mouseUp(with: event)
    }

    private func finishCameraDrag(with event: NSEvent) {
        guard case .cameraDrag(let button, _, _, _) = pointerState,
              button == event.buttonNumber else { return }
        onInteractionActivity?()
        pointerState = .idle
    }

    private func finishInterruptedPointerInteraction() {
        let handlePoint: CGPoint? = if case .handleDrag(_, let lastPoint) = pointerState {
            lastPoint
        } else {
            nil
        }
        pointerState = .idle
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
        onKeyboardCommand?(command, event.isARepeat)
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

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onGeometryChanged?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onGeometryChanged?()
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
        // visibility first, so a window that arrives hidden never draws a frame
        visibilityObservation = window?.visibilityPublisher().sink { [weak self] isVisible in
            self?.onVisibilityChanged?(isVisible)
        }
        onWindowChanged?(window)
        onGeometryChanged?()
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
