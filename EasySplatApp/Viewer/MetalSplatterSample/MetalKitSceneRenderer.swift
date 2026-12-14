#if os(iOS) || os(macOS)

import Combine
import Foundation
import EasySplatCore
import Metal
import MetalKit
import MetalSplatter
import os
import QuartzCore
import simd
import SwiftUI

private struct SendableMetalDevice: @unchecked Sendable {
    let value: any MTLDevice
}

private struct SendableSplatRenderer: @unchecked Sendable {
    let value: SplatRenderer
}

private enum SceneBoundsApplicationResult: Equatable {
    case fitted
    case preservedView
    case rejected
}

enum PreparedViewerModelLoad {
    case unchanged
    case replacement(model: ModelIdentifier?, renderer: SplatRenderer?)
}

enum ViewerMemoryAdmissionPolicy {
    private static let mebibyte: UInt64 = 1_048_576
    private static let physicalMemoryUsePercent: UInt64 = 65
    private static let recommendedWorkingSetUsePercent: UInt64 = 80

    private static func scaled(_ value: UInt64, numerator: UInt64, denominator: UInt64) -> UInt64 {
        let whole = (value / denominator) * numerator
        let remainder = ((value % denominator) * numerator) / denominator
        return whole.addingReportingOverflow(remainder).overflow ? UInt64.max : whole + remainder
    }

    static func resolveBudgetBytes(
        physicalMemoryBytes: UInt64,
        recommendedMaxWorkingSetBytes: UInt64,
        currentAllocatedBytes: UInt64,
        availableHostMemoryBytes: UInt64? = nil,
        memoryPressure: MemoryPressureState = .normal
    ) -> Int {
        let maximumRecoverableBytes = UInt64(
            resolveMaximumRecoverableBytes(
                physicalMemoryBytes: physicalMemoryBytes,
                recommendedMaxWorkingSetBytes: recommendedMaxWorkingSetBytes
            )
        )
        guard maximumRecoverableBytes > currentAllocatedBytes else { return 0 }
        let metalCapacity = maximumRecoverableBytes - currentAllocatedBytes

        let availableHostMemory = min(
            availableHostMemoryBytes ?? physicalMemoryBytes,
            physicalMemoryBytes
        )
        let hostReserve = min(
            availableHostMemory,
            max(512 * mebibyte, physicalMemoryBytes / 20)
        )
        let unpressuredHostCapacity = availableHostMemory - hostReserve
        let hostCapacity: UInt64 = switch memoryPressure {
        case .normal:
            unpressuredHostCapacity
        case .warning:
            scaled(unpressuredHostCapacity, numerator: 3, denominator: 5)
        case .critical:
            UInt64.zero
        case .unknown:
            scaled(unpressuredHostCapacity, numerator: 4, denominator: 5)
        }

        return Int(clamping: min(min(metalCapacity, hostCapacity), UInt64(Int.max)))
    }

    static func resolveMaximumRecoverableBytes(
        physicalMemoryBytes: UInt64,
        recommendedMaxWorkingSetBytes: UInt64
    ) -> Int {
        let physicalLimit = scaled(
            physicalMemoryBytes,
            numerator: physicalMemoryUsePercent,
            denominator: 100
        )
        let deviceLimit = recommendedMaxWorkingSetBytes > 0
            ? scaled(
                recommendedMaxWorkingSetBytes,
                numerator: recommendedWorkingSetUsePercent,
                denominator: 100
            )
            : UInt64.max
        return Int(clamping: min(physicalLimit, deviceLimit))
    }
}

final class ModelLoadCancellationToken: @unchecked Sendable {
    private enum State {
        case active
        case cancelled
        case completed
    }

    private let lock = NSLock()
    private var state = State.active

    var isCancelled: Bool {
        lock.withLock { state == .cancelled }
    }

    func cancel() {
        lock.withLock {
            if state == .active {
                state = .cancelled
            }
        }
    }

    func checkCancellation() throws {
        if isCancelled {
            throw CancellationError()
        }
    }

    fileprivate func complete() throws {
        try lock.withLock {
            guard state == .active else {
                throw CancellationError()
            }
            state = .completed
        }
    }
}

struct SerialModelLoadExecutor: @unchecked Sendable {
    static let shared = SerialModelLoadExecutor(
        queue: DispatchQueue(label: "com.easysplat.model-load", qos: .userInitiated)
    )

    private let queue: DispatchQueue

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (ModelLoadCancellationToken) throws -> Value
    ) async throws -> Value {
        let cancellation = ModelLoadCancellationToken()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        try cancellation.checkCancellation()
                        let value = try operation(cancellation)
                        try cancellation.complete()
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

@MainActor
class MetalKitSceneRenderer: NSObject, MTKViewDelegate {
    private static let log =
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "EasySplat",
               category: "MetalKitSceneRenderer")

    let metalKitView: MTKView
    let device: MTLDevice
    let commandQueue: MTLCommandQueue

    var model: ModelIdentifier?
    var modelRenderer: (any ModelRenderer)?
    var onSortFailure: ((String) -> Void)?
    var onSortSuccess: (() -> Void)?

    let inFlightSemaphore = DispatchSemaphore(value: Constants.maxSimultaneousRenders)

    struct LockedCamera {
        let id: Int
        let pose: ViewerCameraPose
        let pinhole: ViewerNormalizedPinhole
        let isInverted: Bool
    }

    private enum OpeningCameraSource {
        case none
        case explicit(ViewerOpeningCamera)
        case capture(ViewerOpeningCamera)

        var camera: ViewerOpeningCamera? {
            switch self {
            case .none: nil
            case .explicit(let camera), .capture(let camera): camera
            }
        }

        var isFromCapture: Bool {
            if case .capture = self { return true }
            return false
        }
    }

    private struct SubjectRegion {
        var bounds: ViewerSceneBounds
        var outline: [SIMD3<Float>]
    }

    private enum SceneExtentState {
        case unestablished
        case established(autoFit: AutoFit?)

        struct AutoFit: Equatable {
            enum Source: Equatable {
                case splat
                case overlay
            }
            let source: Source
            let revision: UInt64
        }

        var isEstablished: Bool {
            if case .established = self { return true }
            return false
        }

        func fitRevision(for source: AutoFit.Source) -> UInt64? {
            if case .established(let autoFit?) = self, autoFit.source == source {
                return autoFit.revision
            }
            return nil
        }
    }

    private struct ActiveFlight {
        var keys: Set<ViewerMovementKey>
        var isSprinting: Bool
        var isSlow: Bool
        var lastFrameTime: TimeInterval?
        var elapsedTime: TimeInterval
    }

    private enum ScaleMode {
        case resting
        case interactive(scale: CGFloat, underBudgetFrames: Int, settleWork: DispatchWorkItem?)
    }

    private enum RenderHealth {
        case healthy
        case failing(
            consecutive: Int,
            retriesUsed: Int,
            lastRetryAt: CFTimeInterval?,
            retryWork: DispatchWorkItem?,
            noticed: Bool
        )
    }

    private enum DrawableRetryState {
        case ready
        case missed(count: Int, retriesUsed: Int, retryWork: DispatchWorkItem?)
    }

    private enum PreviewMode {
        case final
        case preview(lastDrawAt: CFTimeInterval?, deferredDraw: Task<Void, Never>?)
    }

    private enum PrefetchState {
        case loading(url: URL, device: any MTLDevice, task: Task<Void, Never>)
        case ready(url: URL, device: any MTLDevice, renderer: SplatRenderer)

        var url: URL {
            switch self {
            case .loading(let url, _, _), .ready(let url, _, _): url
            }
        }
    }

    private(set) var cameraState: ViewerCameraState
    private var sceneCenter: SIMD3<Float> = .zero
    private var sourceOpeningDirection = SIMD3<Float>(0, 0, -1)
    private var openingCameraSource: OpeningCameraSource = .none
    private(set) var captureOpeningCamera: ViewerOpeningCamera?
    private var subject: SubjectRegion?
    var subjectRegion: ViewerSceneBounds? { subject?.bounds }
    private var sceneExtent: SceneExtentState = .unestablished
    private(set) var isViewOnlyFlipActive = false
    private(set) var leveling = ViewerLevel.level

    private var activeFlight: ActiveFlight?
    private static let maximumFlightFrameDelta: TimeInterval = 0.1

    var pan: SIMD2<Float> {
        let displacement = cameraState.target - sceneCenter
        return SIMD2<Float>(
            simd_dot(displacement, cameraState.rightDirection),
            simd_dot(displacement, cameraState.upDirection)
        )
    }

    var interactionRevision: UInt64 { cameraState.interactionRevision }

    private(set) var drawableSize: CGSize = .zero
    /// The drawable the view would have at its backing scale; exports size against this.
    private(set) var nativeDrawableSize: CGSize = .zero
    /// drawableSize over nativeDrawableSize.
    private(set) var renderScale: CGFloat = 1
    private var lastViewSize: CGSize = .zero
    private var isAssigningDrawableSize = false
    private var scaleMode: ScaleMode = .resting
    private var restingScaleCeiling: CGFloat = 1
    // seconds per frame at native resolution, so a scale change does not need a new estimate
    private var gpuFullFrameEMA: Double = 0
    private var gpuFrameEMA: Double { gpuFullFrameEMA * Double(renderScale * renderScale) }
    private var lastCameraInputTime: CFTimeInterval?
    private var isConstrained = false
    private var conditionObservers: Set<AnyCancellable> = []
    private var drawPendingAfterCompletion = false
    private var drawableState: DrawableRetryState = .ready
    private var renderHealth: RenderHealth = .healthy
    private var previewMode: PreviewMode = .final

    var isTrainingPreview: Bool {
        get {
            if case .preview = previewMode { return true }
            return false
        }
        set {
            guard newValue != isTrainingPreview else { return }
            if case .preview(_, let deferredDraw) = previewMode {
                deferredDraw?.cancel()
            }
            previewMode = newValue ? .preview(lastDrawAt: nil, deferredDraw: nil) : .final
            refreshDrawableSize()
        }
    }

    let overlayRenderer: OverlayRenderer
    private(set) var overlayOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private(set) var cameraAnimation: ViewerCameraAnimation?
    private(set) var cameraLock: LockedCamera?

    var lockedPinhole: ViewerNormalizedPinhole? {
        cameraLock?.pinhole ?? cameraAnimation?.poseTrack?.pinhole?.current.pinhole
    }

    private var lockedExactPose: ViewerCameraPose? {
        cameraLock?.pose ?? cameraAnimation?.poseTrack?.pinhole?.current.pose
    }

    var lockedCameraID: Int? { cameraLock?.id }

    var isLockedCameraInverted: Bool { cameraLock?.isInverted ?? false }

    private var hasPresentedContent = false
    private var isEncodingFrame = false
    var onCameraLockChanged: ((Int?, CGRect?) -> Void)?
    var onCameraHoverChanged: ((Int?) -> Void)?

    var renderSettings = ViewportRenderSettings() {
        didSet {
            guard renderSettings != oldValue else { return }
            requestDraw()
        }
    }
    private(set) var appliedDepthRange: ViewportDepthRange?

    enum SuspensionReason: Hashable, Sendable {
        case noWindow
        case hidden
    }

    private var suspensionReasons: Set<SuspensionReason> = []
    var isDrawingSuspended: Bool { !suspensionReasons.isEmpty }

    func setSuspended(_ reason: SuspensionReason, _ on: Bool) {
        let wasSuspended = isDrawingSuspended
        if on {
            suspensionReasons.insert(reason)
        } else {
            suspensionReasons.remove(reason)
        }
        guard isDrawingSuspended != wasSuspended else { return }
        if isDrawingSuspended {
            advanceAnimations(now: .greatestFiniteMagnitude)
            updateHover(at: nil)
        }
        syncContinuousRendering()
        requestDraw()
    }

    init?(_ metalKitView: MTKView) {
        guard let device = metalKitView.device else { return nil }
        self.device = device
        guard let queue = self.device.makeCommandQueue() else { return nil }
        self.commandQueue = queue
        self.metalKitView = metalKitView
        self.drawableSize = metalKitView.drawableSize
        self.cameraState = ViewerCameraState(
            viewportSize: metalKitView.bounds.size,
            verticalFOV: Float(Constants.fovy.radians)
        )
        // keep bgra8Unorm here: MetalSplatter already outputs sRGB values from the fragment shader,
        // so switching to bgra8Unorm_srgb double-encodes gamma
        metalKitView.colorPixelFormat = MTLPixelFormat.bgra8Unorm
        metalKitView.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // splats draw at z = 0 with no depth writes and the overlay tests .always, so a depth
        // target would only cost memory (over 100 MB at 6K)
        metalKitView.depthStencilPixelFormat = .invalid
        metalKitView.sampleCount = 1
        metalKitView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        metalKitView.enableSetNeedsDisplay = true
        metalKitView.isPaused = true
        // the renderer sizes the drawable itself, see refreshDrawableSize()
        metalKitView.autoResizeDrawable = false
        (metalKitView.layer as? CAMetalLayer)?.allowsNextDrawableTimeout = true
        self.overlayRenderer = OverlayRenderer(
            device: device,
            colorFormat: metalKitView.colorPixelFormat,
            depthStencilFormat: metalKitView.depthStencilPixelFormat
        )
        self.isConstrained = SystemConditions.shared.isConstrained
        super.init()
        overlayRenderer.onPipelinesReady = { [weak self] in
            self?.requestDraw()
        }
        overlayRenderer.isCameraHidden = { [weak self] id in
            self?.isCameraHidden(id) ?? false
        }
        observeConditions()
        refreshDrawableSize()
    }

    private func isCameraHidden(_ id: Int) -> Bool {
        cameraLock?.id == id || (cameraAnimation?.hides(cameraID: id) ?? false)
    }

    private func observeConditions() {
        let conditions = SystemConditions.shared
        conditions.$isConstrained
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] constrained in
                // the publisher fires before the stored value changes, so keep the one it sent
                guard let self else { return }
                isConstrained = constrained
                if constrained,
                   case .interactive(let scale, _, let settleWork) = scaleMode,
                   scale > Constants.constrainedInteractiveScale {
                    scaleMode = .interactive(
                        scale: Constants.constrainedInteractiveScale,
                        underBudgetFrames: 0,
                        settleWork: settleWork
                    )
                }
                refreshDrawableSize()
                if !metalKitView.isPaused {
                    metalKitView.preferredFramesPerSecond = continuousFramesPerSecond()
                }
            }
            .store(in: &conditionObservers)
        conditions.$memoryPressure
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] pressure in
                guard let self else { return }
                if pressure >= .warning {
                    (modelRenderer as? SplatRenderer)?.releaseSortScratch()
                } else if case .failing = renderHealth {
                    resetRenderFailureBackoff()
                    requestDraw()
                }
            }
            .store(in: &conditionObservers)
        NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)
            .sink { [weak self] notification in
                guard let self, let window = notification.object as? NSWindow,
                      window === metalKitView.window, !metalKitView.isPaused else { return }
                metalKitView.preferredFramesPerSecond = continuousFramesPerSecond()
            }
            .store(in: &conditionObservers)
    }

    func prepareModelLoad(
        _ model: ModelIdentifier?,
        forceReload: Bool = false
    ) async throws -> PreparedViewerModelLoad {
        if !forceReload, model == self.model {
            return .unchanged
        }
        switch model {
        case .gaussianSplat(let url):
            let splat = try await loadSplatRenderer(from: url)
            return .replacement(model: model, renderer: splat)
        case .none:
            return .replacement(model: nil, renderer: nil)
        }
    }

    func sortForFirstFrame(of prepared: PreparedViewerModelLoad) async {
        guard case .replacement(_, let splat?) = prepared else { return }
        let camera = viewportCamera
        nonisolated(unsafe) let sorting = splat
        try? await sorting.prepareSortedOrder(for: [SplatRenderer.CameraDescriptor(
            projectionMatrix: camera.projection,
            viewMatrix: camera.view,
            screenSize: camera.screenSize
        )])
    }

    func commitPreparedModelLoad(_ prepared: PreparedViewerModelLoad) {
        guard case .replacement(let model, let renderer) = prepared else {
            requestDraw()
            return
        }

        if let renderer {
            installSortCallbacks(on: renderer)
        }
        detachSortCallbacks(from: modelRenderer)
        if renderer !== (modelRenderer as? SplatRenderer) {
            // a different scene costs differently; measure it afresh
            gpuFullFrameEMA = 0
            resetRenderHealth(notifyingSuccess: true)
            if restingScaleCeiling < 1 {
                restingScaleCeiling = 1
                refreshDrawableSize()
            }
        }
        modelRenderer = renderer
        self.model = model
        if case .gaussianSplat(let url)? = model {
            Self.releasePrefetch(of: url)
        }
        if renderer == nil {
            fitOverlayIfNeeded()
        }
        requestDraw()
    }

    private static var prefetched: PrefetchState?
    private static var prefetchMemoryObserver: (any NSObjectProtocol)?

    static func prefetch(_ url: URL, device: any MTLDevice) {
        if prefetchMemoryObserver == nil {
            prefetchMemoryObserver = NotificationCenter.default.addObserver(
                forName: SystemConditions.memoryPressureDidChange,
                object: nil,
                queue: .main
            ) { notification in
                let level = notification.userInfo?["level"] as? Int ?? 0
                guard level >= SystemConditions.MemoryPressure.warning.rawValue else { return }
                MainActor.assumeIsolated {
                    Self.releasePrefetch()
                }
            }
        }
        guard SystemConditions.memoryPressureNow < .warning else {
            releasePrefetch()
            return
        }
        guard prefetched?.url != url else { return }
        releasePrefetch()
        let sendableDevice = SendableMetalDevice(value: device)
        let task = Task { @MainActor in
            await DecodedSplatRegistry.shared.waitForDecode(of: url)
            guard !Task.isCancelled, case .loading(let activeURL, _, _) = prefetched, activeURL == url else { return }
            let loaded = try? await SerialModelLoadExecutor.shared.perform { cancellation in
                try Self.decodedRenderer(
                    url: url,
                    device: sendableDevice.value,
                    colorFormat: .bgra8Unorm,
                    depthFormat: .invalid,
                    sampleCount: 1,
                    isTrainingPreview: false,
                    cancellation: cancellation
                )
            }
            guard !Task.isCancelled, case .loading(let activeURL, let activeDevice, _) = prefetched,
                  activeURL == url else { return }
            if let renderer = loaded?.value {
                prefetched = .ready(url: activeURL, device: activeDevice, renderer: renderer)
            } else {
                prefetched = nil
            }
        }
        prefetched = .loading(url: url, device: device, task: task)
    }

    static func releasePrefetch(of url: URL? = nil) {
        guard let current = prefetched, url == nil || current.url == url else { return }
        if case .loading(_, _, let task) = current {
            task.cancel()
        }
        prefetched = nil
    }

    private func loadSplatRenderer(from url: URL) async throws -> SplatRenderer {
        let device = SendableMetalDevice(value: self.device)
        let colorFormat = metalKitView.colorPixelFormat
        let depthFormat = metalKitView.depthStencilPixelFormat
        let sampleCount = metalKitView.sampleCount
        let isTrainingPreview = self.isTrainingPreview
        if !isTrainingPreview,
           colorFormat == .bgra8Unorm, depthFormat == .invalid, sampleCount == 1 {
            if case .loading(let prefetchedURL, let prefetchedDevice, let task) = Self.prefetched,
               prefetchedURL == url, prefetchedDevice === device.value {
                await task.value
                try Task.checkCancellation()
            }
            if case .ready(let readyURL, let readyDevice, let renderer) = Self.prefetched,
               readyURL == url, readyDevice === device.value,
               DecodedSplatRegistry.shared.renderer(for: url) === renderer {
                Self.releasePrefetch(of: url)
                return renderer
            }
        }
        if !isTrainingPreview {
            await DecodedSplatRegistry.shared.waitForDecode(of: url)
            try Task.checkCancellation()
        }
        let loaded = try await SerialModelLoadExecutor.shared.perform { cancellation in
            try Self.decodedRenderer(
                url: url,
                device: device.value,
                colorFormat: colorFormat,
                depthFormat: depthFormat,
                sampleCount: sampleCount,
                isTrainingPreview: isTrainingPreview,
                cancellation: cancellation
            )
        }
        return loaded.value
    }

    nonisolated private static func decodedRenderer(
        url: URL,
        device: any MTLDevice,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        sampleCount: Int,
        isTrainingPreview: Bool,
        cancellation: ModelLoadCancellationToken
    ) throws -> SendableSplatRenderer {
        let hostObservation = try? LiveTrainingResourceObserver().observe()
        let installedMemoryBytes = hostObservation?.installedMemoryBytes
            ?? ProcessInfo.processInfo.physicalMemory
        // if the memory probe flakes out during training assume the worst, otherwise the
        // viewer grabs unified memory out from under msplat and macOS swaps everything to death
        let observedPressure = hostObservation?.memoryPressure
            ?? (isTrainingPreview ? .unknown : .normal)
        let maximumWorkingSetBytes = ViewerMemoryAdmissionPolicy.resolveBudgetBytes(
            physicalMemoryBytes: installedMemoryBytes,
            recommendedMaxWorkingSetBytes: device.recommendedMaxWorkingSetSize,
            currentAllocatedBytes: UInt64(max(0, device.currentAllocatedSize)),
            availableHostMemoryBytes: hostObservation?.availableHostMemoryBytes,
            memoryPressure: observedPressure
        )
        let maximumRecoverableWorkingSetBytes =
            ViewerMemoryAdmissionPolicy.resolveMaximumRecoverableBytes(
                physicalMemoryBytes: installedMemoryBytes,
                recommendedMaxWorkingSetBytes: device.recommendedMaxWorkingSetSize
            )

        let splat = try SplatRenderer(
            device: device,
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: depthFormat,
            sampleCount: sampleCount,
            maxViewCount: 1,
            maxSimultaneousRenders: Constants.maxSimultaneousRenders,
            sortOrdering: .cameraForwardDepth,
            maximumWorkingSetBytes: maximumWorkingSetBytes,
            maximumRecoverableWorkingSetBytes: maximumRecoverableWorkingSetBytes
        )
        guard !isTrainingPreview else {
            try splat.readPLY(from: url, shouldCancel: { cancellation.isCancelled })
            return SendableSplatRenderer(value: splat)
        }
        if let source = DecodedSplatRegistry.shared.renderer(for: url),
           (try? splat.adoptScene(of: source)) != nil {
            DecodedSplatRegistry.shared.transferRegistration(for: url, from: source, to: splat)
            return SendableSplatRenderer(value: splat)
        }
        try DecodedSplatRegistry.shared.decode(url, into: splat, shouldCancel: { cancellation.isCancelled })
        return SendableSplatRenderer(value: splat)
    }

    private func reportSortFailure(_ message: String) {
        onSortFailure?(message)
    }

    private func reportSortSuccess() {
        onSortSuccess?()
    }

    private func installSortCallbacks(on renderer: SplatRenderer) {
        renderer.onSortComplete = { [weak self, weak renderer] _ in
            Task { @MainActor [weak self, weak renderer] in
                guard let self, let renderer,
                      (self.modelRenderer as? SplatRenderer) === renderer else { return }
                self.requestDraw()
            }
        }
        renderer.onSortFailure = { [weak self, weak renderer] failure in
            let message = failure.localizedDescription
            Task { @MainActor [weak self, weak renderer] in
                guard let self, let renderer,
                      (self.modelRenderer as? SplatRenderer) === renderer else { return }
                self.reportSortFailure(message)
            }
        }
        renderer.onSortSuccess = { [weak self, weak renderer] in
            Task { @MainActor [weak self, weak renderer] in
                guard let self, let renderer,
                      (self.modelRenderer as? SplatRenderer) === renderer else { return }
                self.reportSortSuccess()
            }
        }
    }

    private func detachSortCallbacks(from renderer: (any ModelRenderer)?) {
        guard let renderer = renderer as? SplatRenderer else { return }
        renderer.onSortComplete = nil
        renderer.onSortFailure = nil
        renderer.onSortSuccess = nil
    }

    private func resetRenderHealth(notifyingSuccess: Bool) {
        guard case .failing(_, _, _, let retryWork, let noticed) = renderHealth else { return }
        retryWork?.cancel()
        renderHealth = .healthy
        if notifyingSuccess && noticed {
            reportSortSuccess()
        }
    }

    private func resetRenderFailureBackoff() {
        guard case .failing(let consecutive, _, _, let retryWork, let noticed) = renderHealth else { return }
        retryWork?.cancel()
        renderHealth = .failing(
            consecutive: consecutive,
            retriesUsed: 0,
            lastRetryAt: nil,
            retryWork: nil,
            noticed: noticed
        )
    }

    private func resetDrawableState() {
        if case .missed(_, _, let retryWork) = drawableState {
            retryWork?.cancel()
        }
        drawableState = .ready
    }

    private func resetDrawableRetries() {
        guard case .missed(let count, _, let retryWork) = drawableState else { return }
        retryWork?.cancel()
        drawableState = .missed(count: count, retriesUsed: 0, retryWork: nil)
    }

    func retrySortOrdering() {
        resetRenderFailureBackoff()
        (modelRenderer as? SplatRenderer)?.resortIndices()
    }

    /// Marks the view for one draw in the next display pass, so any number of requests in
    /// one run-loop turn cost one frame with the newest camera and settings.
    func requestDraw() {
        guard metalKitView.isPaused, !isDrawingSuspended, !isEncodingFrame else { return }
        resetDrawableRetries()
        queueDraw()
    }

    private func queueDraw() {
        guard metalKitView.isPaused, !isDrawingSuspended, !isEncodingFrame else { return }
        if case .preview(let lastPreviewDrawTime, let deferredPreviewDraw) = previewMode {
            let now = CACurrentMediaTime()
            let framesPerSecond = isUserInteracting(now: now) && !isConstrained
                ? Constants.trainingPreviewInteractiveFramesPerSecond
                : Constants.trainingPreviewFramesPerSecond
            let minimumInterval = max(
                1.0 / Double(framesPerSecond),
                Constants.trainingPreviewFrameTimeMultiple * gpuFrameEMA
            )
            if let lastPreviewDrawTime, now - lastPreviewDrawTime < minimumInterval {
                guard deferredPreviewDraw == nil else { return }
                let delay = minimumInterval - (now - lastPreviewDrawTime)
                let task = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, !Task.isCancelled,
                          case .preview(let drawTime, _) = self.previewMode else { return }
                    self.previewMode = .preview(lastDrawAt: drawTime, deferredDraw: nil)
                    self.queueDraw()
                }
                previewMode = .preview(lastDrawAt: lastPreviewDrawTime, deferredDraw: task)
                return
            }
            deferredPreviewDraw?.cancel()
            previewMode = .preview(lastDrawAt: now, deferredDraw: nil)
        }
        if case .missed(let count, let retriesUsed, let retryWork) = drawableState {
            retryWork?.cancel()
            drawableState = .missed(count: count, retriesUsed: retriesUsed, retryWork: nil)
        }
        metalKitView.needsDisplay = true
    }

    // a missed drawable keeps a frame owed: the first retry follows the empty frame, later ones
    // back off. each try can block the main thread waiting on the layer, so a few is the limit;
    // after that the next request, visibility or geometry change, or present picks it up.
    // while the display link runs its next frame is the retry, so nothing is charged
    private func scheduleDrawableRetry() {
        guard metalKitView.isPaused,
              case .missed(let count, let retriesUsed, let existingWork) = drawableState,
              retriesUsed < Constants.drawableRetryAttempts else { return }
        let nextRetries = retriesUsed + 1
        guard nextRetries > 1 else {
            drawableState = .missed(count: count, retriesUsed: nextRetries, retryWork: nil)
            queueDraw()
            return
        }
        guard existingWork == nil else { return }
        let delay = Constants.drawableRetryInterval * pow(2, Double(nextRetries - 2))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard case .missed(let currentCount, let currentRetries, _) = self.drawableState,
                      currentCount > 0 else { return }
                self.drawableState = .missed(count: currentCount, retriesUsed: currentRetries, retryWork: nil)
                self.queueDraw()
            }
        }
        drawableState = .missed(count: count, retriesUsed: nextRetries, retryWork: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func isUserInteracting(now: CFTimeInterval) -> Bool {
        guard activeFlight == nil else { return true }
        return lastCameraInputTime.map { now - $0 < Constants.trainingPreviewInteractionWindow } ?? false
    }

    func setMovementInput(
        _ keys: Set<ViewerMovementKey>,
        isSprinting: Bool,
        isSlow: Bool = false
    ) {
        guard !isTrainingPreview else { return }
        if !keys.isEmpty {
            interruptProgrammaticCamera()
            chosenOrbitPivot = nil
            if var flight = activeFlight {
                flight.keys = keys
                flight.isSprinting = isSprinting
                flight.isSlow = isSlow
                activeFlight = flight
            } else {
                activeFlight = ActiveFlight(
                    keys: keys,
                    isSprinting: isSprinting,
                    isSlow: isSlow,
                    lastFrameTime: nil,
                    elapsedTime: 0
                )
            }
        } else {
            activeFlight = nil
        }
        syncContinuousRendering()
    }

    private func syncContinuousRendering() {
        let shouldRun = (activeFlight != nil || cameraAnimation != nil)
            && !isDrawingSuspended
        guard shouldRun == metalKitView.isPaused else { return }
        if shouldRun {
            metalKitView.enableSetNeedsDisplay = false
            metalKitView.isPaused = false
            // the rate follows the scale the flight draws at, so pick the scale first
            beginInteractiveScale()
            metalKitView.preferredFramesPerSecond = continuousFramesPerSecond()
        } else {
            metalKitView.isPaused = true
            metalKitView.enableSetNeedsDisplay = true
            // requestDraw is dropped when this stops inside draw(in:), so reset here: a miss on
            // that last frame then still gets its retries from frameCompleted
            resetDrawableRetries()
            requestDraw()
        }
    }

    /// A whole divisor of the display's refresh closest to the target rate, so every frame is
    /// held for the same number of refreshes (144 Hz flies at 72, 165 Hz at 55, 75 Hz at 75),
    /// lowered further while the GPU cannot keep up.
    private func continuousFramesPerSecond() -> Int {
        let refresh = max(1, metalKitView.window?.screen?.maximumFramesPerSecond ?? Constants.flightFramesPerSecond)
        let target = isConstrained ? Constants.constrainedFlightFramesPerSecond : Constants.flightFramesPerSecond
        var divisor = max(1, Int((Double(refresh) / Double(target)).rounded()))
        if gpuFrameEMA > 0 {
            let frameTime = max(
                1.0 / Double(Constants.maximumFlightFramesPerSecond),
                Constants.flightFrameTimeHeadroom * gpuFrameEMA
            )
            let governor = max(1, Int(1 / frameTime))
            while refresh / divisor > governor, divisor < refresh {
                divisor += 1
            }
        }
        return max(1, refresh / divisor)
    }

    nonisolated static func flightRampScale(elapsed: TimeInterval, dt: TimeInterval) -> Float {
        let duration = Constants.flightRampDuration
        guard duration > 0 else { return 1 }
        let progress = max(0, min(1, Float((elapsed + dt * 0.5) / duration)))
        let eased = progress * progress * (3 - 2 * progress)
        return Constants.flightRampMinimumScale + (1 - Constants.flightRampMinimumScale) * eased
    }

    func integrateFlight(now: TimeInterval) {
        guard var flight = activeFlight else { return }
        defer { activeFlight = flight }
        let previousFrameTime = flight.lastFrameTime
        flight.lastFrameTime = now
        guard let previousFrameTime else { return }
        let dt = Float(min(now - previousFrameTime, Self.maximumFlightFrameDelta))
        guard dt > 0 else { return }

        let axes = flight.keys.flightAxisVector
        guard axes != .zero else {
            flight.elapsedTime = 0
            return
        }
        let flightUp: SIMD3<Float> = cameraState.roll == 0
            ? SIMD3<Float>(0, 1, 0)
            : simd_quatf(angle: -cameraState.roll, axis: cameraState.forwardDirection)
                .act(SIMD3<Float>(0, 1, 0))
        let worldDirection = cameraState.rightDirection * axes.x
            + flightUp * axes.y
            + cameraState.forwardDirection * axes.z
        let lengthSquared = simd_length_squared(worldDirection)
        guard lengthSquared.isFinite, lengthSquared > 0 else { return }
        let direction = lengthSquared > 1
            ? worldDirection / sqrt(lengthSquared)
            : worldDirection
        let ramp = Self.flightRampScale(elapsed: flight.elapsedTime, dt: Double(dt))
        flight.elapsedTime += Double(dt)
        let modifierMultiplier: Float = if flight.isSlow && !flight.isSprinting {
            Constants.flightSlowMultiplier
        } else if flight.isSprinting && !flight.isSlow {
            Constants.flightSprintMultiplier
        } else {
            1
        }
        let speed = cameraState.distance * Constants.flightSpeedPerSecond * modifierMultiplier * ramp
        cameraState.flyTranslate(direction * speed * dt)
    }

    func freeLook(deltaX: Float, deltaY: Float) {
        guard deltaX.isFinite, deltaY.isFinite, deltaX != 0 || deltaY != 0 else { return }
        interruptProgrammaticCamera()
        chosenOrbitPivot = nil
        noteCameraInput()
        cameraState.freeLook(
            deltaYaw: deltaX * Constants.orbitSpeed,
            deltaPitch: deltaY * Constants.orbitSpeed
        )
        requestDraw()
    }

    // training cams always have tiny garbage floaters right in front of the lens, pushing near out clips them
    nonisolated static func lockedNearPlane(
        base: Float,
        far: Float,
        sceneRadius: Float,
        subjectInView: (depth: Float, radius: Float)?
    ) -> Float {
        var near = max(base, 0.01 * sceneRadius)
        if let subject = subjectInView {
            let nearestDepth = subject.depth - subject.radius
            if nearestDepth.isFinite, nearestDepth > 0 {
                near = max(near, 0.2 * nearestDepth)
            }
        }
        guard near.isFinite, near > 0 else { return base }
        return min(near, far * 0.01)
    }

    private var lockedViewMatrix: simd_float4x4 {
        ViewerOverlayGeometry.viewMatrix(for: lockedExactPose ?? cameraState.pose) * viewOnlyModelMatrix
    }

    func lockedClipPlanes(view: simd_float4x4? = nil) -> ViewerClipPlanes {
        let view = view ?? lockedViewMatrix
        let clip = cameraState.clipPlanes
        let near = Self.lockedNearPlane(
            base: clip.near,
            far: clip.far,
            sceneRadius: cameraState.sceneRadius,
            subjectInView: subjectRegion.map { region in
                let center = view * SIMD4<Float>(region.center, 1)
                return (depth: -center.z, radius: region.radius)
            }
        )
        return ViewerClipPlanes(near: near, far: clip.far)
    }

    // a photo's letterbox shows its whole field, so flights into and out of one skip the wide-window clamp
    private var freeCameraDrawsStoredFOV: Bool {
        cameraAnimation?.drawsStoredFOV == true
    }

    var viewportCamera: ModelRenderer.CameraMatrices {
        if let lockedPinhole, let letterbox = activeLetterbox {
            let view = lockedViewMatrix
            let clip = lockedClipPlanes(view: view)
            return (
                projection: lockedPinhole.projection(near: clip.near, far: clip.far),
                view: view,
                screenSize: SIMD2(x: letterbox.pixelWidth, y: letterbox.pixelHeight)
            )
        }
        let projectionMatrix = cameraState.projectionMatrix(clampsWideField: !freeCameraDrawsStoredFOV)
        let viewMatrix = lookAtMatrix(
            eye: cameraState.cameraPosition,
            right: cameraState.rightDirection,
            up: cameraState.upDirection,
            forward: cameraState.forwardDirection
        )
        let modelMatrix = viewOnlyModelMatrix

        return (projection: projectionMatrix,
                view: viewMatrix * modelMatrix,
                screenSize: SIMD2(
                    x: max(1, Int(drawableSize.width)),
                    y: max(1, Int(drawableSize.height))
                ))
    }

    var viewOnlyModelMatrix: matrix_float4x4 {
        guard isViewOnlyFlipActive || !leveling.isLevel else { return matrix_identity_float4x4 }
        return matrix4x4_translation(sceneCenter.x, sceneCenter.y, sceneCenter.z)
            * viewOnlyRotation
            * matrix4x4_translation(-sceneCenter.x, -sceneCenter.y, -sceneCenter.z)
    }

    var viewOnlyRotation: matrix_float4x4 {
        displayRotationMatrix(
            for: sourceOpeningDirection,
            flipped: isViewOnlyFlipActive,
            level: leveling
        )
    }

    private func displayRotationMatrix(
        for openingDirection: SIMD3<Float>,
        flipped: Bool,
        level: ViewerLevel
    ) -> matrix_float4x4 {
        guard flipped || !level.isLevel else { return matrix_identity_float4x4 }
        return matrix_float4x4(SplatLevelingMath.displayRotation(
            pitchDegrees: level.pitchDegrees,
            rollDegrees: level.rollDegrees,
            yawDegrees: level.yawDegrees,
            isFlipped: flipped,
            heading: ViewerCameraState.stableHorizontalHeading(for: openingDirection)
        ))
    }

    private func effectiveDirection(
        _ direction: SIMD3<Float>,
        flipped: Bool,
        display: matrix_float4x4
    ) -> SIMD3<Float> {
        (flipped || !leveling.isLevel) ? transformedDirection(direction, by: display) : direction
    }

    func setLeveling(_ level: ViewerLevel, followingRotation: Bool = false) {
        guard level != leveling else { return }
        let previousDisplay = viewOnlyRotation
        let activeLockID = lockTargetCameraID
        leveling = level
        chosenOrbitPivot = nil
        let nextDisplay = viewOnlyRotation
        let effectiveDirection = effectiveDirection(sourceOpeningDirection, flipped: isViewOnlyFlipActive, display: nextDisplay)
        let nextHomeCamera = homeCamera
        if let activeLockID {
            stopAnimationInPlace()
            cameraState.adoptLeveling(
                openingDirection: effectiveDirection,
                homeCamera: nextHomeCamera
            )
            if !settleLock(onCameraID: activeLockID) {
                unlock()
            }
            return
        }
        if lockedPinhole == nil {
            if followingRotation {
                interruptProgrammaticCamera()
                let delta = nextDisplay * previousDisplay.transpose
                let current = cameraState
                let nextTarget = sceneCenter + transformedVector(
                    current.target - sceneCenter,
                    by: delta
                )
                let nextForward = transformedDirection(current.forwardDirection, by: delta)
                _ = cameraState.applyViewOnlyPose(
                    target: nextTarget,
                    forwardDirection: nextForward,
                    openingDirection: effectiveDirection,
                    upDirection: nil,
                    openingCamera: nextHomeCamera
                )
            } else {
                cameraState.adoptLeveling(
                    openingDirection: effectiveDirection,
                    homeCamera: nextHomeCamera
                )
                if !level.isLevel, cameraState.roll != 0 {
                    cameraState.clearRoll()
                }
            }
        }
        requestDraw()
    }

    func clearCameraRoll() {
        guard lockedPinhole == nil, cameraState.roll != 0 else { return }
        cameraState.clearRoll()
        requestDraw()
    }

    var levelingFrame: (flip: simd_quatf, heading: SIMD3<Float>) {
        let heading = ViewerCameraState.stableHorizontalHeading(for: sourceOpeningDirection)
        let flip = isViewOnlyFlipActive ? simd_quatf(angle: .pi, axis: heading) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        return (flip, heading)
    }

    func splatSpaceCamera(_ pose: ViewerCameraPose, verticalFOV: Float, orbitDistance: Float?) -> ViewerOpeningCamera {
        guard isViewOnlyFlipActive || !leveling.isLevel else {
            return ViewerOpeningCamera(
                eye: pose.eye,
                forward: sanitizedDirection(pose.forward),
                up: sanitizedDirection(pose.up),
                verticalFOVRadians: verticalFOV,
                orbitDistance: orbitDistance
            )
        }
        let inverse = viewOnlyRotation.transpose
        return ViewerOpeningCamera(
            eye: sceneCenter + transformedVector(pose.eye - sceneCenter, by: inverse),
            forward: transformedDirection(pose.forward, by: inverse),
            up: isViewOnlyFlipActive
                ? -transformedDirection(pose.up, by: inverse)
                : transformedDirection(pose.up, by: inverse),
            verticalFOVRadians: verticalFOV,
            orbitDistance: orbitDistance
        )
    }

    private func lookAtMatrix(
        eye: SIMD3<Float>,
        right: SIMD3<Float>,
        up: SIMD3<Float>,
        forward: SIMD3<Float>
    ) -> matrix_float4x4 {
        let backward = -forward
        return matrix_float4x4(columns: (
            SIMD4<Float>(right.x, up.x, backward.x, 0),
            SIMD4<Float>(right.y, up.y, backward.y, 0),
            SIMD4<Float>(right.z, up.z, backward.z, 0),
            SIMD4<Float>(
                -simd_dot(right, eye),
                -simd_dot(up, eye),
                -simd_dot(backward, eye),
                1
            )
        ))
    }

    func draw(in view: MTKView) {
        // never wait on the GPU on the main thread: with every frame slot taken, skip this
        // one and draw again when a frame completes (a no-op while the display link runs)
        guard inFlightSemaphore.wait(timeout: .now()) == .success else {
            drawPendingAfterCompletion = true
            return
        }
        isEncodingFrame = true
        defer { isEncodingFrame = false }
        let now = CACurrentMediaTime()
        integrateFlight(now: now)
        advanceAnimations(now: now)
        let drawsOverlay = overlayRenderer.hasVisibleContent
        guard modelRenderer != nil || drawsOverlay || hasPresentedContent else {
            inFlightSemaphore.signal()
            return
        }
        guard let renderPassDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else {
            inFlightSemaphore.signal()
            switch drawableState {
            case .ready:
                drawableState = .missed(count: 1, retriesUsed: 0, retryWork: nil)
            case .missed(let count, let retriesUsed, let retryWork):
                drawableState = .missed(count: count + 1, retriesUsed: retriesUsed, retryWork: retryWork)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, case .missed = self.drawableState else { return }
                self.scheduleDrawableRetry()
            }
            return
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            inFlightSemaphore.signal()
            return
        }

        let semaphore = inFlightSemaphore
        let encodedScale = renderScale
        let measuresModel = modelRenderer != nil
        commandBuffer.addCompletedHandler { [weak self] commandBuffer in
            semaphore.signal()
            let gpuTime = commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
            let error: (any Error)? = commandBuffer.status == .error
                ? commandBuffer.error ?? MTLCommandBufferError(.internal)
                : nil
            Task { @MainActor [weak self] in
                self?.frameCompleted(
                    gpuTime: measuresModel ? gpuTime : 0,
                    scale: encodedScale,
                    error: error
                )
            }
        }
        let camera = viewportCamera
        modelRenderer?.willRender(viewportCameras: [camera])
        encodeScene(camera: camera, to: renderEncoder)
        renderEncoder.endEncoding()
        commandBuffer.present(drawable)
        hasPresentedContent = modelRenderer != nil || drawsOverlay
        resetDrawableState()
        commandBuffer.commit()
    }

    private func frameCompleted(gpuTime: CFTimeInterval, scale: CGFloat, error: (any Error)?) {
        if let error {
            handleRenderFailure(error)
        } else {
            resetRenderHealth(notifyingSuccess: true)
            recordGPUFrame(seconds: gpuTime, scale: scale)
        }
        if drawPendingAfterCompletion {
            drawPendingAfterCompletion = false
            if case .missed = drawableState {
                scheduleDrawableRetry()
            } else {
                queueDraw()
            }
        }
    }

    private func handleRenderFailure(_ error: any Error) {
        Self.log.error("Viewer frame failed on the GPU: \(error.localizedDescription, privacy: .public)")
        let previousConsecutive: Int
        let previousRetries: Int
        let previousLastRetry: CFTimeInterval?
        let existingRetryWork: DispatchWorkItem?
        let previousNoticed: Bool
        switch renderHealth {
        case .healthy:
            previousConsecutive = 0
            previousRetries = 0
            previousLastRetry = nil
            existingRetryWork = nil
            previousNoticed = false
        case .failing(let consecutive, let retriesUsed, let lastRetryAt, let retryWork, let noticed):
            previousConsecutive = consecutive
            previousRetries = retriesUsed
            previousLastRetry = lastRetryAt
            existingRetryWork = retryWork
            previousNoticed = noticed
        }
        let consecutive = previousConsecutive + 1
        var noticed = previousNoticed
        var retriesUsed = previousRetries
        var lastRetryAt = previousLastRetry
        var retryWork = existingRetryWork
        if case .interactive(let scale, _, _) = scaleMode,
           let lower = Constants.interactiveScales.first(where: { $0 < scale }) {
            setInteractiveScale(lower)
        }
        if let commandBufferError = error as? MTLCommandBufferError, commandBufferError.code == .outOfMemory {
            (modelRenderer as? SplatRenderer)?.releaseSortScratch()
            if let lower = Constants.interactiveScales.first(where: { $0 < restingScaleCeiling }) {
                restingScaleCeiling = lower
                refreshDrawableSize()
            }
        }
        if consecutive >= Constants.renderFailuresBeforeNotice, !noticed {
            noticed = true
            renderHealth = .failing(
                consecutive: consecutive,
                retriesUsed: retriesUsed,
                lastRetryAt: lastRetryAt,
                retryWork: retryWork,
                noticed: true
            )
            reportSortFailure(error.localizedDescription)
        }
        if retriesUsed < Constants.renderFailureRetryAttempts {
            let delay = Constants.renderFailureRetryInterval * pow(2, Double(retriesUsed))
            let now = CACurrentMediaTime()
            let wait = lastRetryAt.map { delay - (now - $0) } ?? 0
            if wait <= 0 {
                retriesUsed += 1
                lastRetryAt = now
                renderHealth = .failing(
                    consecutive: consecutive,
                    retriesUsed: retriesUsed,
                    lastRetryAt: lastRetryAt,
                    retryWork: retryWork,
                    noticed: noticed
                )
                queueDraw()
                return
            } else if retryWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        guard case .failing(let c, let r, _, _, let n) = self.renderHealth else { return }
                        self.renderHealth = .failing(
                            consecutive: c,
                            retriesUsed: r,
                            lastRetryAt: nil,
                            retryWork: nil,
                            noticed: n
                        )
                        guard r < Constants.renderFailureRetryAttempts else { return }
                        self.renderHealth = .failing(
                            consecutive: c,
                            retriesUsed: r + 1,
                            lastRetryAt: CACurrentMediaTime(),
                            retryWork: nil,
                            noticed: n
                        )
                        self.queueDraw()
                    }
                }
                retryWork = work
                renderHealth = .failing(
                    consecutive: consecutive,
                    retriesUsed: retriesUsed,
                    lastRetryAt: lastRetryAt,
                    retryWork: work,
                    noticed: noticed
                )
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
                return
            }
        }
        renderHealth = .failing(
            consecutive: consecutive,
            retriesUsed: retriesUsed,
            lastRetryAt: lastRetryAt,
            retryWork: retryWork,
            noticed: noticed
        )
    }

    private func recordGPUFrame(seconds: CFTimeInterval, scale: CGFloat) {
        guard seconds.isFinite, seconds > 0, scale > 0 else { return }
        let fullFrame = seconds / Double(scale * scale)
        gpuFullFrameEMA = gpuFullFrameEMA == 0
            ? fullFrame
            : gpuFullFrameEMA + Constants.gpuFrameTimeSmoothing * (fullFrame - gpuFullFrameEMA)
        guard case .interactive(let interactiveScale, let underBudgetFrames, let settleWork) = scaleMode else {
            return
        }
        let target = preferredInteractiveScale()
        if target < interactiveScale {
            setInteractiveScale(target)
        } else if target > interactiveScale {
            let nextFrames = underBudgetFrames + 1
            if nextFrames >= Constants.interactiveScaleStepUpFrames {
                setInteractiveScale(target)
            } else {
                scaleMode = .interactive(
                    scale: interactiveScale,
                    underBudgetFrames: nextFrames,
                    settleWork: settleWork
                )
            }
        } else if underBudgetFrames != 0 {
            scaleMode = .interactive(
                scale: interactiveScale,
                underBudgetFrames: 0,
                settleWork: settleWork
            )
        }
    }

    func encodeScene(
        camera: ModelRenderer.CameraMatrices,
        to encoder: MTLRenderCommandEncoder
    ) {
        let letterbox = lockedPinhole == nil ? nil : activeLetterbox
        if let letterbox {
            encoder.setViewport(MTLViewport(
                originX: Double(letterbox.pixelX),
                originY: Double(letterbox.pixelY),
                width: Double(letterbox.pixelWidth),
                height: Double(letterbox.pixelHeight),
                znear: 0,
                zfar: 1
            ))
            encoder.setScissorRect(MTLScissorRect(
                x: letterbox.pixelX,
                y: letterbox.pixelY,
                width: letterbox.pixelWidth,
                height: letterbox.pixelHeight
            ))
        }
        applyRenderSettings(camera: camera)
        modelRenderer?.render(viewportCameras: [camera], to: encoder)
        guard overlayRenderer.hasVisibleContent else { return }
        let isOverSplat = modelRenderer != nil && renderSettings.renderMode != .points
        if overlayRenderer.options.isOverSplat != isOverSplat {
            overlayRenderer.options.isOverSplat = isOverSplat
        }
        let modelView = camera.view * simd_float4x4(overlayOrientation)
        let eye = modelView.inverse * SIMD4<Float>(0, 0, 0, 1)
        let splatEye = camera.view.inverse * SIMD4<Float>(0, 0, 0, 1)
        overlayRenderer.encode(to: encoder, frame: OverlayFrame(
            viewProjection: camera.projection * modelView,
            eyeInOverlay: SIMD3<Float>(eye.x, eye.y, eye.z),
            viewportPixels: SIMD2<Float>(Float(camera.screenSize.x), Float(camera.screenSize.y)),
            pixelsPerPoint: Float(pixelsPerPoint)
        ), guideFrame: OverlayFrame(
            viewProjection: camera.projection * camera.view,
            eyeInOverlay: SIMD3<Float>(splatEye.x, splatEye.y, splatEye.z),
            viewportPixels: SIMD2<Float>(Float(camera.screenSize.x), Float(camera.screenSize.y)),
            pixelsPerPoint: Float(pixelsPerPoint)
        ))
    }

    func applyRenderSettings(camera: ModelRenderer.CameraMatrices) {
        let settings = renderSettings
        if settings.renderMode == .depth {
            let center = camera.view * SIMD4<Float>(cameraState.sceneCenter, 1)
            appliedDepthRange = ViewportDepthRange.automatic(
                centerDepth: -center.z,
                radius: cameraState.sceneRadius
            )
        } else {
            appliedDepthRange = nil
        }
        guard let splat = modelRenderer as? SplatRenderer else { return }
        splat.renderMode = settings.renderMode
        splat.filter = settings.filter
        splat.pointSize = settings.pointSizePoints * Float(pixelsPerPoint)
        if let range = appliedDepthRange {
            splat.depthNear = range.near
            splat.depthFar = range.far
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        guard !isAssigningDrawableSize else { return }
        refreshDrawableSize()
    }

    /// The view's frame, backing scale or window changed.
    func viewGeometryDidChange() {
        if metalKitView.inLiveResize {
            beginInteractiveScale()
        }
        if refreshDrawableSize() {
            resetRenderFailureBackoff()
        } else if case .missed = drawableState {
            requestDraw()
        }
    }

    /// Sizes the drawable from the view's bounds and backing scale. Still frames are native
    /// unless the Mac is short of memory, constrained, or showing a training preview, where a
    /// pixel budget caps them; moving frames also follow the measured GPU time. Returns
    /// whether anything changed (and a frame was requested).
    @discardableResult
    func refreshDrawableSize() -> Bool {
        let view = metalKitView
        let viewSize = view.bounds.size
        guard viewSize.width.isFinite, viewSize.height.isFinite,
              viewSize.width > 0, viewSize.height > 0 else {
            nativeDrawableSize = .zero
            drawableSize = .zero
            lastViewSize = .zero
            renderScale = 1
            return false
        }
        let rawBacking = view.window?.backingScaleFactor ?? view.layer?.contentsScale ?? 2
        let backing = rawBacking.isFinite && rawBacking > 0 ? rawBacking : 2
        let rawNativeWidth = viewSize.width * backing
        let rawNativeHeight = viewSize.height * backing
        guard rawNativeWidth.isFinite, rawNativeHeight.isFinite,
              rawNativeWidth > 0, rawNativeHeight > 0 else {
            nativeDrawableSize = .zero
            drawableSize = .zero
            lastViewSize = .zero
            renderScale = 1
            return false
        }
        let native = CGSize(
            width: max(1, rawNativeWidth.rounded()),
            height: max(1, rawNativeHeight.rounded())
        )
        let pixels = native.width * native.height
        guard pixels.isFinite, pixels > 0 else {
            nativeDrawableSize = .zero
            drawableSize = .zero
            lastViewSize = .zero
            renderScale = 1
            return false
        }
        nativeDrawableSize = native
        let stillScale = min(restingScaleCeiling, restPixelBudget.map { min(1, sqrt($0 / pixels)) } ?? 1)
        let dimensionLimit = Constants.maximumDrawableDimension / max(native.width, native.height)
        let scale: CGFloat
        if case .interactive(let interactiveScale, _, _) = scaleMode {
            scale = min(
                min(stillScale, min(1, sqrt(Constants.maximumDrawablePixels / pixels))) * interactiveScale,
                dimensionLimit
            )
        } else {
            scale = min(stillScale, dimensionLimit)
        }
        let target = CGSize(
            width: max(1, (native.width * scale).rounded(.down)),
            height: max(1, (native.height * scale).rounded(.down))
        )
        renderScale = sqrt((target.width * target.height) / (native.width * native.height))
        guard target != drawableSize || viewSize != lastViewSize else { return false }
        if view.drawableSize != target {
            isAssigningDrawableSize = true
            view.drawableSize = target
            isAssigningDrawableSize = false
        }
        drawableSize = target
        lastViewSize = viewSize
        cameraState.updateViewportSize(viewSize)
        if lockedCameraID != nil {
            publishCameraLock()
        }
        requestDraw()
        return true
    }

    private var restPixelBudget: CGFloat? {
        let isLowMemory = SystemConditions.isLowMemoryMachine
        guard isLowMemory || isConstrained || isTrainingPreview else { return nil }
        var budget = Constants.maximumDrawablePixels
        if isLowMemory {
            budget = min(budget, Constants.lowMemoryDrawablePixels)
        }
        if isTrainingPreview {
            budget = min(budget, Constants.trainingPreviewDrawablePixels)
        }
        if isConstrained {
            budget *= Constants.constrainedDrawablePixelShare
        }
        return budget
    }

    /// The camera is moving: frames may draw smaller until it has been still for
    /// `interactionSettleDelay`. The scale is chosen here, stepped from measured GPU time,
    /// and restored on settle, never per event.
    func beginInteractiveScale() {
        guard !isDrawingSuspended, modelRenderer != nil else { return }
        if case .resting = scaleMode {
            scaleMode = .interactive(
                scale: preferredInteractiveScale(),
                underBudgetFrames: 0,
                settleWork: nil
            )
            refreshDrawableSize()
        }
        armSettle()
    }

    private func noteCameraInput() {
        lastCameraInputTime = CACurrentMediaTime()
        beginInteractiveScale()
    }

    private func armSettle() {
        guard case .interactive(let scale, let underBudgetFrames, let previousWork) = scaleMode else {
            return
        }
        previousWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.settleInteractiveScale() }
        }
        scaleMode = .interactive(
            scale: scale,
            underBudgetFrames: underBudgetFrames,
            settleWork: work
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.interactionSettleDelay, execute: work)
    }

    private func settleInteractiveScale() {
        guard case .interactive(let scale, let underBudgetFrames, _) = scaleMode else { return }
        scaleMode = .interactive(scale: scale, underBudgetFrames: underBudgetFrames, settleWork: nil)
        if !metalKitView.isPaused || metalKitView.inLiveResize {
            armSettle()
            return
        }
        scaleMode = .resting
        refreshDrawableSize()
    }

    private func setInteractiveScale(_ scale: CGFloat) {
        guard case .interactive(let currentScale, _, let settleWork) = scaleMode else { return }
        scaleMode = .interactive(scale: scale, underBudgetFrames: 0, settleWork: settleWork)
        guard scale != currentScale else { return }
        refreshDrawableSize()
        if !metalKitView.isPaused {
            metalKitView.preferredFramesPerSecond = continuousFramesPerSecond()
        }
    }

    /// The largest of the interactive scales whose predicted GPU time fits in
    /// `interactiveFrameBudgetShare` of a refresh interval.
    private func preferredInteractiveScale() -> CGFloat {
        let ceiling = isConstrained ? Constants.constrainedInteractiveScale : 1
        let candidates = Constants.interactiveScales.filter { $0 <= ceiling }
        guard gpuFullFrameEMA > 0, nativeDrawableSize.width > 0, nativeDrawableSize.height > 0 else {
            return candidates.first ?? 1
        }
        let pixels = nativeDrawableSize.width * nativeDrawableSize.height
        let stillScale = restPixelBudget.map { min(1, sqrt($0 / pixels)) } ?? 1
        let base = Double(min(stillScale, min(1, sqrt(Constants.maximumDrawablePixels / pixels))))
        let refresh = max(1, metalKitView.window?.screen?.maximumFramesPerSecond ?? Constants.flightFramesPerSecond)
        // flights and camera animations are paced near 60 whatever the display; a paused drag draws per event
        let target = isConstrained ? Constants.constrainedFlightFramesPerSecond : Constants.flightFramesPerSecond
        let rate = metalKitView.isPaused ? refresh : min(refresh, target)
        let budget = Constants.interactiveFrameBudgetShare / Double(rate)
        return candidates.first { candidate in
            let drawn = base * Double(candidate)
            return gpuFullFrameEMA * drawn * drawn < budget
        } ?? candidates.last ?? 1
    }

    func orbit(deltaX: Float, deltaY: Float) {
        guard deltaX.isFinite, deltaY.isFinite, deltaX != 0 || deltaY != 0 else { return }
        interruptProgrammaticCamera()
        noteCameraInput()
        cameraState.orbit(
            deltaYaw: deltaX * Constants.orbitSpeed,
            deltaPitch: deltaY * Constants.orbitSpeed
        )
        requestDraw()
    }

    func zoomByScroll(delta: Float, anchoredAt pointer: CGPoint?) {
        guard delta.isFinite, delta != 0 else { return }
        interruptProgrammaticCamera()
        noteCameraInput()
        cameraState.zoomByScroll(delta: delta, anchoredAt: userOrbitPivot == nil ? pointer : nil)
        requestDraw()
    }

    func zoomByPinch(magnification: Float, anchoredAt pointer: CGPoint?) {
        guard magnification.isFinite, magnification != 0 else { return }
        interruptProgrammaticCamera()
        noteCameraInput()
        cameraState.zoomByPinch(magnification: magnification, anchoredAt: userOrbitPivot == nil ? pointer : nil)
        requestDraw()
    }

    func keyboardZoomIn() {
        interruptProgrammaticCamera()
        noteCameraInput()
        cameraState.zoomIn()
        requestDraw()
    }

    func keyboardZoomOut() {
        interruptProgrammaticCamera()
        noteCameraInput()
        cameraState.zoomOut()
        requestDraw()
    }

    func pan(deltaX: Float, deltaY: Float) {
        guard deltaX.isFinite, deltaY.isFinite, deltaX != 0 || deltaY != 0 else { return }
        interruptProgrammaticCamera()
        chosenOrbitPivot = nil
        noteCameraInput()
        cameraState.pan(screenDelta: SIMD2<Float>(deltaX, -deltaY))
        requestDraw()
    }

    func resetCamera(duration: TimeInterval = 0) {
        interruptProgrammaticCamera()
        guard duration > 0 else {
            settleOnHome()
            return
        }
        flyToHome(duration: duration, curve: Theme.Motion.CameraMove.answer.curve)
    }

    var homeFraming: (pose: ViewerCameraPose, verticalFOV: Float) {
        var state = cameraState
        state.reset(to: homeCamera)
        return (state.pose, state.verticalFOV)
    }

    func flyToHome(duration: TimeInterval, curve: Theme.Motion.Curve = Theme.Motion.CameraMove.settle.curve) {
        let home = homeFraming
        fly(to: home.pose, verticalFOV: home.verticalFOV, duration: duration, curve: curve)
        if var animation = cameraAnimation {
            animation.arrival = .home
            cameraAnimation = animation
        } else {
            settleOnHome()
        }
    }

    var lockTargetCameraID: Int? {
        cameraLock?.id ?? cameraAnimation?.lockTargetID
    }

    var homeCameraOverride: ViewerOpeningCamera? {
        didSet {
            if homeCameraOverride == nil, openingCameraSource.camera == nil, captureOpeningCamera == nil {
                let dir = effectiveDirection(sourceOpeningDirection, flipped: isViewOnlyFlipActive, display: viewOnlyRotation)
                cameraState.clearHomeCamera(openingDirection: dir, homeTarget: sceneCenter)
            }
        }
    }

    private var homeCamera: ViewerOpeningCamera? {
        (homeCameraOverride ?? ViewerCaptureOpening.resetCamera(opened: openingCameraSource.camera, capture: captureOpeningCamera)).map {
            effectiveOpeningCamera($0, center: sceneCenter, flipped: isViewOnlyFlipActive, axisDirection: sourceOpeningDirection)
        }
    }

    private func settleOnHome() {
        cameraState.reset(to: homeCamera)
        requestDraw()
    }

    func fitToView(duration: TimeInterval = 0) {
        interruptProgrammaticCamera()
        var fitted = cameraState
        settleOnFit(&fitted)
        if duration > 0, fitted.pose != cameraState.pose || fitted.verticalFOV != cameraState.verticalFOV {
            fly(
                to: fitted.pose,
                verticalFOV: fitted.verticalFOV,
                duration: duration,
                orbitDistance: fitted.distance,
                curve: Theme.Motion.CameraMove.answer.curve
            )
            if var animation = cameraAnimation {
                animation.arrival = .fit
                cameraAnimation = animation
                return
            }
        }
        settleOnFit(&cameraState)
        requestDraw()
    }

    private func settleOnFit(_ state: inout ViewerCameraState) {
        let display = viewOnlyModelMatrix
        let region = subject.map { region in
            ViewerSceneBounds(center: transformedPoint(region.bounds.center, by: display), radius: region.bounds.radius)
        }
        state.fit(region: region, subject: (subject?.outline ?? []).map { transformedPoint($0, by: display) })
    }

    func setSubjectRegion(_ region: ViewerSceneBounds?, outline: [SIMD3<Float>] = []) {
        subject = region.map { SubjectRegion(bounds: $0, outline: outline) }
    }

    @discardableResult
    func applyBounds(
        center: SIMD3<Float>,
        radius: Float,
        openingDirection: SIMD3<Float>?,
        openingCamera: ViewerOpeningCamera? = nil,
        levelingDirection: SIMD3<Float>? = nil,
        ifInteractionRevisionMatches expectedRevision: UInt64,
        preservingView: Bool = false
    ) -> Bool {
        let result = applyBoundsWithoutDrawing(
            center: center,
            radius: radius,
            openingDirection: openingDirection,
            openingCamera: openingCamera,
            levelingDirection: levelingDirection,
            ifInteractionRevisionMatches: expectedRevision,
            preservingView: preservingView
        )
        if result != .rejected, let id = lockedCameraID {
            if !settleLock(onCameraID: id) {
                unlock()
            }
            return result == .fitted
        }
        requestDraw()
        return result == .fitted
    }

    @discardableResult
    func activateSceneConfiguration(
        bounds: ViewerSceneBounds?,
        openingDirection: SIMD3<Float>?,
        openingCamera: ViewerOpeningCamera? = nil,
        levelingDirection: SIMD3<Float>? = nil,
        isViewOnlyFlipActive: Bool,
        ifInteractionRevisionMatches expectedRevision: UInt64,
        preservingView: Bool = false,
        requestDraw shouldRequestDraw: Bool = true
    ) -> Bool {
        let previousFlipState = self.isViewOnlyFlipActive
        self.isViewOnlyFlipActive = isViewOnlyFlipActive
        let result: SceneBoundsApplicationResult
        if let bounds {
            result = applyBoundsWithoutDrawing(
                center: bounds.center,
                radius: bounds.radius,
                openingDirection: openingDirection,
                openingCamera: openingCamera,
                levelingDirection: levelingDirection,
                ifInteractionRevisionMatches: expectedRevision,
                preservingView: preservingView
            )
        } else {
            let sourceDirection = sanitizedDirection(levelingDirection ?? openingDirection)
            let display = displayRotationMatrix(
                for: sourceDirection,
                flipped: isViewOnlyFlipActive,
                level: leveling
            )
            let effectiveDirection = effectiveDirection(sourceDirection, flipped: isViewOnlyFlipActive, display: display)
            let current = cameraState
            cameraState = ViewerCameraState(
                target: current.target,
                sceneRadius: current.sceneRadius,
                openingDirection: effectiveDirection,
                viewportSize: current.viewportSize,
                verticalFOV: current.verticalFOV,
                yaw: current.yaw,
                pitch: current.pitch,
                roll: current.roll,
                distance: current.distance,
                interactionRevision: current.interactionRevision
            )
            sourceOpeningDirection = sourceDirection
            openingCameraSource = .none
            result = .preservedView
        }
        guard result != .rejected else {
            self.isViewOnlyFlipActive = previousFlipState
            return false
        }
        if let id = lockedCameraID {
            if !settleLock(onCameraID: id, requestDraw: shouldRequestDraw) {
                unlock()
            }
            return true
        }
        if shouldRequestDraw {
            requestDraw()
        }
        return true
    }

    private func applyBoundsWithoutDrawing(
        center: SIMD3<Float>,
        radius: Float,
        openingDirection: SIMD3<Float>?,
        openingCamera: ViewerOpeningCamera? = nil,
        levelingDirection: SIMD3<Float>? = nil,
        ifInteractionRevisionMatches expectedRevision: UInt64,
        preservingView: Bool = false
    ) -> SceneBoundsApplicationResult {
        let storedOpeningCamera = openingCamera
        let openingCamera = openingCamera ?? captureOpeningCamera
        let sourceDirection = sanitizedDirection(levelingDirection ?? openingCamera?.forward ?? openingDirection)
        let display = displayRotationMatrix(
            for: sourceDirection,
            flipped: isViewOnlyFlipActive,
            level: leveling
        )
        let effectiveDirection = effectiveDirection(sourceDirection, flipped: isViewOnlyFlipActive, display: display)
        if preservingView {
            guard cameraState.adoptSceneExtentPreservingView(
                center: center,
                radius: radius,
                openingDirection: effectiveDirection,
                homeCamera: openingCamera.map {
                    effectiveOpeningCamera(
                        $0,
                        center: center,
                        flipped: isViewOnlyFlipActive,
                        axisDirection: sourceDirection
                    )
                }
            ) else { return .rejected }
            sceneCenter = center
            sourceOpeningDirection = sourceDirection
            openingCameraSource = openingCamera.map { storedOpeningCamera == nil ? .capture($0) : .explicit($0) } ?? .none
            sceneExtent = .established(autoFit: nil)
            return .preservedView
        }
        let didFit = cameraState.applyBounds(
            center: center,
            radius: radius,
            openingDirection: effectiveDirection,
            ifInteractionRevisionMatches: expectedRevision
        )
        if !didFit {
            guard cameraState.adoptBoundsPreservingView(
                center: center,
                radius: radius,
                openingDirection: effectiveDirection
            ) else {
                return .rejected
            }
        }
        if let openingCamera {
            let applied = cameraState.applyOpeningCamera(
                effectiveOpeningCamera(
                    openingCamera,
                    center: center,
                    flipped: isViewOnlyFlipActive,
                    axisDirection: sourceDirection
                ),
                ifInteractionRevisionMatches: expectedRevision
            )
            if didFit && !applied { return .rejected }
        }
        sceneCenter = center
        sourceOpeningDirection = sourceDirection
        openingCameraSource = openingCamera.map { storedOpeningCamera == nil ? .capture($0) : .explicit($0) } ?? .none
        sceneExtent = .established(autoFit: didFit ? .init(source: .splat, revision: cameraState.interactionRevision) : nil)
        return didFit ? .fitted : .preservedView
    }

    func setCaptureOpeningCamera(_ camera: ViewerOpeningCamera?) {
        guard camera != captureOpeningCamera else { return }
        captureOpeningCamera = camera
        guard let camera, modelRenderer != nil, sceneExtent.isEstablished,
              openingCameraSource.camera == nil || openingCameraSource.isFromCapture else { return }
        let effective = effectiveOpeningCamera(
            camera,
            center: sceneCenter,
            flipped: isViewOnlyFlipActive,
            axisDirection: sourceOpeningDirection
        )
        let revision = cameraState.interactionRevision
        let isUntouched = sceneExtent.fitRevision(for: .splat) == revision && lockedPinhole == nil && cameraAnimation == nil
        let applied = cameraState.applyOpeningCamera(
            effective,
            ifInteractionRevisionMatches: isUntouched ? revision : revision &+ 1
        )
        sceneExtent = .established(autoFit: applied ? .init(source: .splat, revision: cameraState.interactionRevision) : nil)
        openingCameraSource = .capture(camera)
        requestDraw()
    }

    @discardableResult
    func setViewOnlyFlipActive(_ active: Bool) -> Bool {
        guard active != isViewOnlyFlipActive else { return true }
        let activeLockID = lockTargetCameraID
        if activeLockID != nil {
            stopAnimationInPlace()
        } else {
            interruptProgrammaticCamera()
        }
        let previousDisplay = displayRotationMatrix(
            for: sourceOpeningDirection,
            flipped: isViewOnlyFlipActive,
            level: leveling
        )
        let nextDisplay = displayRotationMatrix(
            for: sourceOpeningDirection,
            flipped: active,
            level: leveling
        )
        let rotation = nextDisplay * previousDisplay.transpose
        let current = cameraState
        let transformedOffset = transformedVector(
            current.target - sceneCenter,
            by: rotation
        )
        let transformedTarget = sceneCenter + transformedOffset
        let transformedForward = transformedDirection(
            current.forwardDirection,
            by: rotation
        )
        let effectiveDirection = effectiveDirection(sourceOpeningDirection, flipped: active, display: nextDisplay)
        let nextHomeCamera = (homeCameraOverride ?? ViewerCaptureOpening.resetCamera(
            opened: openingCameraSource.camera,
            capture: captureOpeningCamera
        )).map {
            effectiveOpeningCamera(
                $0,
                center: sceneCenter,
                flipped: active,
                axisDirection: sourceOpeningDirection
            )
        }

        if let activeLockID {
            isViewOnlyFlipActive = active
            cameraState.adoptLeveling(
                openingDirection: effectiveDirection,
                homeCamera: nextHomeCamera
            )
            if !settleLock(onCameraID: activeLockID) {
                unlock()
            }
            return true
        }

        let flippedUp: SIMD3<Float>? = (openingCameraSource.camera != nil && current.roll != 0 && leveling.isLevel)
            ? -transformedDirection(current.upDirection, by: rotation)
            : nil
        guard cameraState.applyViewOnlyPose(
            target: transformedTarget,
            forwardDirection: transformedForward,
            openingDirection: effectiveDirection,
            upDirection: flippedUp,
            openingCamera: nextHomeCamera
        ) else { return false }

        isViewOnlyFlipActive = active
        requestDraw()
        return true
    }

    private func effectiveOpeningCamera(
        _ camera: ViewerOpeningCamera,
        center: SIMD3<Float>,
        flipped: Bool,
        axisDirection: SIMD3<Float>? = nil
    ) -> ViewerOpeningCamera {
        let axis = axisDirection ?? camera.forward
        let display = displayRotationMatrix(
            for: axis,
            flipped: flipped,
            level: leveling
        )
        let subject = camera.subject.map { center + transformedVector($0 - center, by: display) }
        let eye = center + transformedVector(camera.eye - center, by: display)
        let forward = transformedDirection(camera.forward, by: display)
        // negate up when flipped since rotating camera.up by the flip matrix flips the camera upside down
        let rawUp = flipped
            ? -transformedDirection(camera.up, by: display)
            : transformedDirection(camera.up, by: display)
        let up = leveling.isLevel
            ? rawUp
            : ViewerCaptureOpening.levelUp(
                for: forward,
                sceneUp: SIMD3<Float>(0, 1, 0),
                fallback: rawUp
            )
        return ViewerOpeningCamera(
            eye: eye,
            forward: forward,
            up: up,
            verticalFOVRadians: camera.verticalFOVRadians,
            orbitDistance: camera.orbitDistance,
            subject: subject
        )
    }

    private func transformedPoint(_ point: SIMD3<Float>, by matrix: matrix_float4x4) -> SIMD3<Float> {
        let transformed = matrix * SIMD4<Float>(point, 1)
        return SIMD3<Float>(transformed.x, transformed.y, transformed.z)
    }

    private func sanitizedDirection(_ direction: SIMD3<Float>?) -> SIMD3<Float> {
        let candidate = direction ?? SIMD3<Float>(0, 0, -1)
        let largest = max(abs(candidate.x), abs(candidate.y), abs(candidate.z))
        guard candidate.x.isFinite,
              candidate.y.isFinite,
              candidate.z.isFinite,
              largest.isFinite,
              largest > 0 else {
            return SIMD3<Float>(0, 0, -1)
        }
        let scaled = candidate / largest
        return scaled / sqrt(simd_length_squared(scaled))
    }

    private func transformedDirection(
        _ direction: SIMD3<Float>,
        by matrix: matrix_float4x4
    ) -> SIMD3<Float> {
        let transformed = matrix * SIMD4<Float>(direction.x, direction.y, direction.z, 0)
        return sanitizedDirection(SIMD3<Float>(transformed.x, transformed.y, transformed.z))
    }

    private func transformedVector(
        _ vector: SIMD3<Float>,
        by matrix: matrix_float4x4
    ) -> SIMD3<Float> {
        let transformed = matrix * SIMD4<Float>(vector.x, vector.y, vector.z, 0)
        return SIMD3<Float>(transformed.x, transformed.y, transformed.z)
    }

    func resetToEmpty() {
        if case .preview(_, let deferredDraw) = previewMode {
            deferredDraw?.cancel()
            previewMode = .preview(lastDrawAt: nil, deferredDraw: nil)
        }
        resetRenderHealth(notifyingSuccess: false)
        resetDrawableState()
        drawPendingAfterCompletion = false
        hasPresentedContent = false
        if case .interactive(_, _, let settleWork) = scaleMode {
            settleWork?.cancel()
        }
        scaleMode = .resting
        restingScaleCeiling = 1
        gpuFullFrameEMA = 0
        lastCameraInputTime = nil
        cameraAnimation = nil
        chosenOrbitPivot = nil
        activeFlight = nil
        cameraLock = nil
        detachSortCallbacks(from: modelRenderer)
        modelRenderer = nil
        model = nil
        overlayRenderer.releaseResources()
        overlayOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        sceneExtent = .unestablished
        sceneCenter = .zero
        sourceOpeningDirection = SIMD3<Float>(0, 0, -1)
        openingCameraSource = .none
        captureOpeningCamera = nil
        subject = nil
        homeCameraOverride = nil
        isViewOnlyFlipActive = false
        leveling = .level
        cameraState = ViewerCameraState(
            viewportSize: cameraState.viewportSize,
            verticalFOV: Float(Constants.fovy.radians)
        )
        syncContinuousRendering()
        refreshDrawableSize()
        onCameraHoverChanged?(nil)
        publishCameraLock()
        requestDraw()
    }

    var pixelsPerPoint: CGFloat {
        let width = cameraState.viewportSize.width
        if drawableSize.width > 0, width > 0 {
            return drawableSize.width / width
        }
        return metalKitView.window?.backingScaleFactor ?? 1
    }

    var overlayTransform: ViewerOverlayTransform {
        ViewerOverlayTransform(orientation: overlayOrientation, flip: viewOnlyModelMatrix)
    }

    var activeLetterbox: ViewerLetterbox? {
        guard let lockedPinhole,
              var letterbox = ViewerOverlayGeometry.letterbox(
                viewSize: cameraState.viewportSize,
                pixelsPerPoint: pixelsPerPoint,
                aspectRatio: lockedPinhole.aspectRatio
              ) else { return nil }
        let maximumWidth = Int(drawableSize.width)
        let maximumHeight = Int(drawableSize.height)
        if maximumWidth > 0, maximumHeight > 0 {
            letterbox.pixelX = min(letterbox.pixelX, maximumWidth - 1)
            letterbox.pixelY = min(letterbox.pixelY, maximumHeight - 1)
            letterbox.pixelWidth = max(1, min(letterbox.pixelWidth, maximumWidth - letterbox.pixelX))
            letterbox.pixelHeight = max(1, min(letterbox.pixelHeight, maximumHeight - letterbox.pixelY))
        }
        return letterbox
    }

    var lockedImageRect: CGRect? {
        lockedCameraID == nil ? nil : activeLetterbox?.points
    }

    func setOverlay(_ scene: ViewerOverlayScene?, bounds: ViewerSceneBounds? = nil) {
        let previous = overlayRenderer.scene
        guard previous != scene else { return }
        overlayRenderer.setScene(scene, bounds: bounds)
        let orientation = simd_normalize(scene?.modelOrientation ?? simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
        if let animation = cameraAnimation, let target = animation.orientationTrack?.to {
            if target != orientation {
                cameraAnimation?.orientationTrack = nil
                overlayOrientation = orientation
                if animation.poseTrack == nil {
                    stopAnimationInPlace()
                }
            }
        } else {
            overlayOrientation = orientation
        }

        if let id = lockedCameraID {
            if !settleLock(onCameraID: id) {
                unlock()
            }
        } else if let id = cameraAnimation?.lockTargetID, overlayRenderer.cameraIndex(forID: id) == nil {
            stopAnimationInPlace()
            unlock()
        }
        if let hovered = overlayRenderer.hoveredCameraID,
           overlayRenderer.cameraIndex(forID: hovered) == nil {
            updateHover(at: nil)
        }
        if overlayRenderer.selectedCameraID.map({ overlayRenderer.cameraIndex(forID: $0) == nil }) == true {
            overlayRenderer.selectedCameraID = nil
        }
        fitOverlayIfNeeded()
        requestDraw()
    }

    func setOverlayOptions(_ options: ViewerOverlayOptions) {
        guard options != overlayRenderer.options else { return }
        overlayRenderer.options = options
        if !options.showsCameras {
            updateHover(at: nil)
        }
        if overlayRenderer.bounds != nil {
            fitOverlayIfNeeded(allowFit: false)
        }
        requestDraw()
    }

    func setSelectedCameraID(_ id: Int?) {
        guard overlayRenderer.selectedCameraID != id else { return }
        overlayRenderer.selectedCameraID = id
        requestDraw()
    }

    func setFrustumImage(_ image: CGImage?, forCameraID id: Int) {
        overlayRenderer.setImage(image, forCameraID: id)
        if id == overlayRenderer.hoveredCameraID || id == overlayRenderer.selectedCameraID {
            requestDraw()
        }
    }

    func fitOverlayIfNeeded(allowFit: Bool = true) {
        guard modelRenderer == nil, let bounds = overlayRenderer.bounds else { return }
        let transform = overlayTransform
        let center = transform.applied(to: bounds.center)
        guard ViewerCameraState.canRepresentSceneBounds(center: center, radius: bounds.radius) else {
            return
        }
        let revision = cameraState.interactionRevision
        let isUntouched: Bool = switch sceneExtent {
        case .unestablished:
            true
        case .established(let autoFit):
            autoFit?.source == .overlay && autoFit?.revision == revision
        }
        if allowFit, isUntouched, lockedPinhole == nil, cameraAnimation == nil,
           cameraState.applyBounds(
                center: center,
                radius: bounds.radius,
                openingDirection: overlayOpeningDirection(through: transform),
                ifInteractionRevisionMatches: revision
           ) {
            sceneExtent = .established(autoFit: .init(source: .overlay, revision: cameraState.interactionRevision))
            return
        }
        if cameraState.adoptSceneExtentPreservingView(center: center, radius: bounds.radius) {
            sceneExtent = .established(autoFit: sceneExtent.fitRevision(for: .overlay).map { .init(source: .overlay, revision: $0) })
        }
    }

    private func overlayOpeningDirection(through transform: ViewerOverlayTransform) -> SIMD3<Float>? {
        let cameras = overlayRenderer.cameras
        guard !cameras.isEmpty else { return nil }
        var sum = SIMD3<Float>.zero
        for camera in cameras {
            sum += transform.appliedToDirection(camera.forward)
        }
        let mean = sum / Float(cameras.count)
        let length = simd_length(mean)
        guard length.isFinite, length > 0.35 else { return nil }
        return mean / length
    }

    func pickCamera(at point: CGPoint) -> Int? {
        guard overlayRenderer.drawsCameras, point.x.isFinite, point.y.isFinite else { return nil }
        let rect = activeLetterbox?.points
            ?? CGRect(origin: .zero, size: cameraState.viewportSize)
        guard rect.width > 0, rect.height > 0, rect.contains(point) else { return nil }
        let ndc = SIMD2<Float>(
            Float(2 * (point.x - rect.minX) / rect.width - 1),
            Float(1 - 2 * (point.y - rect.minY) / rect.height)
        )
        let camera = viewportCamera
        let modelView = camera.view * simd_float4x4(overlayOrientation)
        guard let ray = ViewerOverlayGeometry.pickRay(
            ndc: ndc,
            modelView: modelView,
            projection: camera.projection
        ) else { return nil }
        let angularRadius = ViewerOverlayStyle.pickRadiusPoints * 2
            / (abs(camera.projection.columns.1.y) * Float(rect.height))
        let renderer = overlayRenderer
        let cameras = renderer.cameras
        let index = ViewerOverlayGeometry.pick(
            origin: ray.origin,
            direction: ray.direction,
            viewForward: ray.forward,
            frusta: renderer.frusta,
            isPickable: { index in
                cameras[index].intrinsics.isUsable && !renderer.isHidden(cameraID: cameras[index].id)
            },
            angularRadius: angularRadius
        )
        return index.map { cameras[$0].id }
    }

    func updateHover(at point: CGPoint?) {
        let id = point.flatMap { pickCamera(at: $0) }
        guard id != overlayRenderer.hoveredCameraID else { return }
        overlayRenderer.hoveredCameraID = id
        onCameraHoverChanged?(id)
        requestDraw()
    }

    private var transformedCameraSceneUp: SIMD3<Float>? {
        ViewerSceneLevel.cameraUp(overlayRenderer.cameras).map {
            overlayTransform.appliedToDirection($0)
        }
    }

    private func lockedTarget(
        forCameraID id: Int
    ) -> (pose: ViewerCameraPose, pinhole: ViewerNormalizedPinhole, isInverted: Bool)? {
        guard let index = overlayRenderer.cameraIndex(forID: id) else { return nil }
        let camera = overlayRenderer.cameras[index]
        guard camera.intrinsics.isUsable else { return nil }
        return ViewerOverlayGeometry.lockedCamera(
            for: camera,
            through: overlayTransform,
            keepsDisplayUpright: isViewOnlyFlipActive || !leveling.isLevel,
            fallbackSceneUp: transformedCameraSceneUp
        )
    }

    func cameraPose(forCameraID id: Int) -> (pose: ViewerCameraPose, verticalFOV: Float)? {
        lockedTarget(forCameraID: id).map { ($0.pose, $0.pinhole.verticalFOVRadians) }
    }

    func fly(
        to pose: ViewerCameraPose,
        verticalFOV: Float? = nil,
        duration: TimeInterval,
        orbitDistance: Float? = nil,
        curve: Theme.Motion.Curve = Theme.Motion.CameraMove.answer.curve,
        now: TimeInterval = CACurrentMediaTime()
    ) {
        interruptProgrammaticCamera()
        let fov = verticalFOV ?? cameraState.verticalFOV
        guard duration > 0, !isDrawingSuspended else {
            cameraState.applyPose(pose, verticalFOV: fov)
            if let orbitDistance { cameraState.setOrbitDistance(orbitDistance) }
            requestDraw()
            return
        }
        cameraAnimation = ViewerCameraAnimation(
            startTime: now,
            duration: duration,
            poseTrack: ViewerCameraAnimation.PoseTrack(
                from: cameraState.pose,
                to: pose,
                fromVerticalFOV: cameraState.verticalFOV,
                toVerticalFOV: fov,
                pinhole: nil,
                drawsStoredFOV: false
            ),
            orientationTrack: nil,
            arrival: orbitDistance.map { .orbitDistance($0, pivotToAnnounce: nil) } ?? .none,
            curve: curve
        )
        syncContinuousRendering()
    }

    private var chosenOrbitPivot: SIMD3<Float>?
    var onOrbitPivotSettled: ((SIMD3<Float>) -> Void)?

    var userOrbitPivot: SIMD3<Float>? {
        guard let pivot = chosenOrbitPivot, lockedPinhole == nil else { return nil }
        let display = viewOnlyModelMatrix * SIMD4<Float>(pivot, 1)
        let gap = simd_distance(SIMD3(display.x, display.y, display.z), cameraState.target)
        return gap <= max(cameraState.distance, cameraState.sceneRadius) * 1e-4 ? pivot : nil
    }

    @discardableResult
    func setOrbitPivot(splatPoint point: SIMD3<Float>, duration: TimeInterval) -> Bool {
        let display4 = viewOnlyModelMatrix * SIMD4<Float>(point, 1)
        let display = SIMD3(display4.x, display4.y, display4.z)
        guard let pose = cameraState.pose(aimingAt: display) else { return false }
        fly(
            to: pose,
            duration: duration,
            orbitDistance: simd_distance(display, pose.eye),
            curve: Theme.Motion.CameraMove.answer.curve
        )
        chosenOrbitPivot = point
        if var animation = cameraAnimation,
           case .orbitDistance(let distance, _) = animation.arrival {
            animation.arrival = .orbitDistance(distance, pivotToAnnounce: point)
            cameraAnimation = animation
        } else {
            onOrbitPivotSettled?(point)
        }
        return true
    }

    @discardableResult
    func lock(
        toCameraID id: Int,
        duration: TimeInterval,
        now: TimeInterval = CACurrentMediaTime()
    ) -> Bool {
        guard let target = lockedTarget(forCameraID: id) else { return false }
        let previousID = lockTargetCameraID
        let fromPinhole = lockedPinhole
        let fromPose = lockedExactPose ?? cameraState.pose
        // from a free camera the flight starts at the field it draws
        let fromFOV = fromPinhole != nil || freeCameraDrawsStoredFOV
            ? cameraState.verticalFOV
            : cameraState.effectiveVerticalFOV
        stopAnimationInPlace()
        if cameraLock != nil {
            cameraLock = nil
            publishCameraLock()
        }
        guard duration > 0, !isDrawingSuspended else {
            settleLock(
                cameraID: id,
                pose: target.pose,
                pinhole: target.pinhole,
                isInverted: target.isInverted
            )
            return true
        }
        let pinholeTransition = fromPinhole.map {
            ViewerCameraAnimation.PinholeTransition(
                from: $0,
                to: target.pinhole,
                current: (pose: fromPose, pinhole: $0)
            )
        }
        cameraAnimation = ViewerCameraAnimation(
            startTime: now,
            duration: duration,
            poseTrack: ViewerCameraAnimation.PoseTrack(
                from: fromPose,
                to: target.pose,
                fromVerticalFOV: fromFOV,
                toVerticalFOV: target.pinhole.verticalFOVRadians,
                pinhole: pinholeTransition,
                drawsStoredFOV: false
            ),
            orientationTrack: nil,
            arrival: .lock(
                id: id,
                pinhole: target.pinhole,
                isInverted: target.isInverted,
                previousHiddenID: previousID
            ),
            curve: Theme.Motion.CameraMove.answer.curve
        )
        syncContinuousRendering()
        return true
    }

    func unlock(duration: TimeInterval = 0) {
        if cameraAnimation?.lockTargetID != nil {
            stopAnimationInPlace()
        }
        let wasLocked = cameraLock != nil
        let showedLetterbox = cameraLock != nil
        cameraLock = nil
        chosenOrbitPivot = nil
        guard wasLocked else { return }
        publishCameraLock()
        let drawnFOV = cameraState.effectiveVerticalFOV
        if showedLetterbox, cameraAnimation == nil, duration > 0, !isDrawingSuspended,
           cameraState.verticalFOV > drawnFOV + 1e-4 {
            // narrow from the photo's whole field to what the free camera draws on this wide window
            let pose = cameraState.pose
            cameraAnimation = ViewerCameraAnimation(
                startTime: CACurrentMediaTime(),
                duration: duration,
                poseTrack: ViewerCameraAnimation.PoseTrack(
                    from: pose,
                    to: pose,
                    fromVerticalFOV: cameraState.verticalFOV,
                    toVerticalFOV: drawnFOV,
                    pinhole: nil,
                    drawsStoredFOV: true
                ),
                orientationTrack: nil,
                arrival: .none,
                curve: Theme.Motion.CameraMove.settle.curve
            )
            syncContinuousRendering()
            return
        }
        requestDraw()
    }

    @discardableResult
    func stepLockedCamera(by delta: Int, duration: TimeInterval) -> Bool {
        guard delta != 0 else { return false }
        let cameras = overlayRenderer.cameras
        let usable = cameras.indices.filter { cameras[$0].intrinsics.isUsable }
        guard let first = usable.first, let last = usable.last else { return false }
        let lockedID = lockTargetCameraID
        if let lockedID,
           let index = overlayRenderer.cameraIndex(forID: lockedID),
           let position = usable.firstIndex(of: index) {
            let next = max(0, min(usable.count - 1, position + delta))
            guard next != position else { return false }
            return lock(toCameraID: cameras[usable[next]].id, duration: duration)
        }
        if let selected = overlayRenderer.selectedCameraID,
           overlayRenderer.cameraIndex(forID: selected) != nil {
            return lock(toCameraID: selected, duration: duration)
        }
        return lock(toCameraID: cameras[delta > 0 ? first : last].id, duration: duration)
    }

    func setOverlayOrientation(
        _ orientation: simd_quatf,
        duration: TimeInterval,
        flyingTo pose: ViewerCameraPose? = nil,
        verticalFOV: Float? = nil,
        now: TimeInterval = CACurrentMediaTime()
    ) {
        let target = simd_normalize(orientation)
        interruptProgrammaticCamera()
        let fov = verticalFOV ?? cameraState.verticalFOV
        guard duration > 0, !isDrawingSuspended else {
            overlayOrientation = target
            if let pose {
                cameraState.applyPose(pose, verticalFOV: fov)
            }
            fitOverlayIfNeeded(allowFit: false)
            requestDraw()
            return
        }
        let poseTrack = pose.map {
            ViewerCameraAnimation.PoseTrack(
                from: cameraState.pose,
                to: $0,
                fromVerticalFOV: cameraState.verticalFOV,
                toVerticalFOV: fov,
                pinhole: nil,
                drawsStoredFOV: false
            )
        }
        cameraAnimation = ViewerCameraAnimation(
            startTime: now,
            duration: duration,
            poseTrack: poseTrack,
            orientationTrack: ViewerCameraAnimation.OrientationTrack(
                from: overlayOrientation,
                to: target
            ),
            arrival: .none,
            curve: Theme.Motion.CameraMove.settle.curve
        )
        syncContinuousRendering()
    }

    func advanceAnimations(now: TimeInterval) {
        guard var animation = cameraAnimation else { return }
        let t = animation.easedProgress(at: now)
        if var poseTrack = animation.poseTrack {
            let pose = t >= 1 ? poseTrack.to : ViewerCameraAnimation.interpolatedPose(poseTrack.from, poseTrack.to, t)
            if var pinhole = poseTrack.pinhole {
                let interpolated = ViewerNormalizedPinhole.interpolated(pinhole.from, pinhole.to, t)
                pinhole.current = (pose: pose, pinhole: interpolated)
                poseTrack.pinhole = pinhole
                animation.poseTrack = poseTrack
                cameraAnimation = animation
            }
            cameraState.applyPose(
                pose,
                verticalFOV: simd_mix(poseTrack.fromVerticalFOV, poseTrack.toVerticalFOV, t)
            )
        }
        if let orientationTrack = animation.orientationTrack {
            overlayOrientation = t >= 1 ? orientationTrack.to : simd_slerp(orientationTrack.from, orientationTrack.to, t)
        }
        guard animation.isFinished(at: now) else { return }
        cameraAnimation = nil
        switch animation.arrival {
        case .none:
            break
        case .home:
            settleOnHome()
        case .fit:
            settleOnFit(&cameraState)
        case .orbitDistance(let distance, let pivotToAnnounce):
            cameraState.setOrbitDistance(distance)
            if pivotToAnnounce != nil, let pivot = userOrbitPivot {
                onOrbitPivotSettled?(pivot)
            }
        case .lock(let id, let pinhole, let isInverted, _):
            if let pose = animation.poseTrack?.to {
                settleLock(cameraID: id, pose: pose, pinhole: pinhole, isInverted: isInverted)
            }
        }
        if animation.orientationTrack != nil {
            fitOverlayIfNeeded(allowFit: false)
        }
        syncContinuousRendering()
    }

    func interruptProgrammaticCamera() {
        stopAnimationInPlace()
        chosenOrbitPivot = nil
        unlock()
    }

    private func stopAnimationInPlace() {
        guard let animation = cameraAnimation else { return }
        cameraAnimation = nil
        if let to = animation.orientationTrack?.to {
            overlayOrientation = to
            fitOverlayIfNeeded(allowFit: false)
        }
        syncContinuousRendering()
    }

    @discardableResult
    private func settleLock(onCameraID id: Int, requestDraw shouldRequestDraw: Bool = true) -> Bool {
        guard let target = lockedTarget(forCameraID: id) else { return false }
        settleLock(
            cameraID: id,
            pose: target.pose,
            pinhole: target.pinhole,
            isInverted: target.isInverted,
            requestDraw: shouldRequestDraw
        )
        return true
    }

    private func settleLock(
        cameraID id: Int,
        pose: ViewerCameraPose,
        pinhole: ViewerNormalizedPinhole,
        isInverted: Bool,
        requestDraw shouldRequestDraw: Bool = true
    ) {
        cameraLock = LockedCamera(
            id: id,
            pose: pose,
            pinhole: pinhole,
            isInverted: isInverted
        )
        cameraState.applyPose(pose, verticalFOV: pinhole.verticalFOVRadians)
        if overlayRenderer.hoveredCameraID == id {
            overlayRenderer.hoveredCameraID = nil
            onCameraHoverChanged?(nil)
        }
        publishCameraLock()
        if shouldRequestDraw {
            requestDraw()
        }
    }

    private func publishCameraLock() {
        onCameraLockChanged?(lockedCameraID, lockedImageRect)
    }
}

#endif
