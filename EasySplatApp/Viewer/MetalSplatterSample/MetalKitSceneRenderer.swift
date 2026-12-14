#if os(iOS) || os(macOS)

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

    private(set) var cameraState: ViewerCameraState
    private var sceneCenter: SIMD3<Float> = .zero
    private var sourceOpeningDirection = SIMD3<Float>(0, 0, -1)
    private var sourceOpeningCamera: ViewerOpeningCamera?
    private(set) var captureOpeningCamera: ViewerOpeningCamera?
    private(set) var subjectRegion: ViewerSceneBounds?
    private var subjectOutline: [SIMD3<Float>] = []
    private var isOpeningFromCapture = false
    private var splatFitRevision: UInt64?
    private(set) var isViewOnlyFlipActive = false
    private(set) var leveling = ViewerLevel.level

    private var heldMovementKeys: Set<ViewerMovementKey> = []
    private var isSprintKeyHeld = false
    private var isSlowKeyHeld = false
    private var lastFlightFrameTime: TimeInterval?
    private var flightElapsedTime: TimeInterval = 0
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
    var isTrainingPreview = false
    private var lastPreviewDrawTime: CFTimeInterval?
    private var deferredPreviewDraw: Task<Void, Never>?

    let overlayRenderer: OverlayRenderer
    private(set) var overlayOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private(set) var cameraAnimation: ViewerCameraAnimation?
    private enum Arrival {
        case home
        case fit
    }

    private var arrival: Arrival?
    private(set) var lockedPinhole: ViewerNormalizedPinhole?
    private var lockedExactPose: ViewerCameraPose?
    private(set) var lockedCameraID: Int?
    private(set) var isLockedCameraInverted = false
    private var pendingLockTargetInverted = false
    private var overlayFitRevision: UInt64?
    private var isSceneExtentEstablished = false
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

    var isDrawingSuspended = false {
        didSet {
            guard isDrawingSuspended != oldValue else { return }
            if isDrawingSuspended {
                advanceAnimations(now: .greatestFiniteMagnitude)
                updateHover(at: nil)
            }
            syncContinuousRendering()
            requestDraw()
        }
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
        metalKitView.depthStencilPixelFormat = MTLPixelFormat.depth32Float_stencil8
        metalKitView.sampleCount = 1
        metalKitView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        metalKitView.enableSetNeedsDisplay = true
        metalKitView.isPaused = true
        metalKitView.preferredFramesPerSecond = Constants.idleFramesPerSecond
        self.overlayRenderer = OverlayRenderer(
            device: device,
            colorFormat: metalKitView.colorPixelFormat,
            depthStencilFormat: metalKitView.depthStencilPixelFormat
        )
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

    private static var prefetched: (url: URL, device: any MTLDevice, task: Task<Void, Never>, renderer: SplatRenderer?)?

    static func prefetch(_ url: URL, device: any MTLDevice) {
        guard prefetched?.url != url else { return }
        releasePrefetch()
        let sendableDevice = SendableMetalDevice(value: device)
        let task = Task { @MainActor in
            let loaded = try? await SerialModelLoadExecutor.shared.perform { cancellation in
                try Self.decodedRenderer(
                    url: url,
                    device: sendableDevice.value,
                    colorFormat: .bgra8Unorm,
                    depthFormat: .depth32Float_stencil8,
                    sampleCount: 1,
                    isTrainingPreview: false,
                    cancellation: cancellation
                )
            }
            guard !Task.isCancelled, prefetched?.url == url else { return }
            prefetched?.renderer = loaded?.value
        }
        prefetched = (url, device, task, nil)
    }

    static func releasePrefetch(of url: URL? = nil) {
        guard let current = prefetched, url == nil || current.url == url else { return }
        current.task.cancel()
        prefetched = nil
    }

    private func loadSplatRenderer(from url: URL) async throws -> SplatRenderer {
        let device = SendableMetalDevice(value: self.device)
        let colorFormat = metalKitView.colorPixelFormat
        let depthFormat = metalKitView.depthStencilPixelFormat
        let sampleCount = metalKitView.sampleCount
        let isTrainingPreview = self.isTrainingPreview
        if !isTrainingPreview, let prefetch = Self.prefetched,
           prefetch.url == url, prefetch.device === device.value,
           colorFormat == .bgra8Unorm, depthFormat == .depth32Float_stencil8, sampleCount == 1 {
            await prefetch.task.value
            try Task.checkCancellation()
            if let current = Self.prefetched, current.url == url, current.device === device.value,
               let renderer = current.renderer, DecodedSplatRegistry.shared.renderer(for: url) === renderer {
                Self.releasePrefetch(of: url)
                return renderer
            }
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

    func retrySortOrdering() {
        (modelRenderer as? SplatRenderer)?.resortIndices()
    }

    func requestDraw() {
        guard metalKitView.isPaused, !isDrawingSuspended, !isEncodingFrame else { return }
        if isTrainingPreview {
            // TODO: make preview fps scale with splat count, hardcoded cap is kinda jank
            let now = CACurrentMediaTime()
            let minimumInterval = 1.0 / Double(Constants.trainingPreviewFramesPerSecond)
            if let lastPreviewDrawTime, now - lastPreviewDrawTime < minimumInterval {
                guard deferredPreviewDraw == nil else { return }
                let delay = minimumInterval - (now - lastPreviewDrawTime)
                deferredPreviewDraw = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard let self, !Task.isCancelled else { return }
                    self.deferredPreviewDraw = nil
                    self.requestDraw()
                }
                return
            }
            deferredPreviewDraw?.cancel()
            deferredPreviewDraw = nil
            lastPreviewDrawTime = now
        }
        metalKitView.draw()
    }

    func setMovementInput(
        _ keys: Set<ViewerMovementKey>,
        isSprinting: Bool,
        isSlow: Bool = false
    ) {
        guard !isTrainingPreview else { return }
        let wasFlying = !heldMovementKeys.isEmpty
        if !keys.isEmpty {
            interruptProgrammaticCamera()
        }
        heldMovementKeys = keys
        isSprintKeyHeld = isSprinting
        isSlowKeyHeld = isSlow
        if !wasFlying, !keys.isEmpty {
            lastFlightFrameTime = nil
            flightElapsedTime = 0
        } else if keys.isEmpty {
            flightElapsedTime = 0
        }
        syncContinuousRendering()
    }

    private func syncContinuousRendering() {
        let shouldRun = (!heldMovementKeys.isEmpty || cameraAnimation != nil)
            && !isDrawingSuspended
        guard shouldRun == metalKitView.isPaused else { return }
        if shouldRun {
            metalKitView.enableSetNeedsDisplay = false
            metalKitView.preferredFramesPerSecond = Constants.flightFramesPerSecond
            metalKitView.isPaused = false
        } else {
            metalKitView.isPaused = true
            metalKitView.enableSetNeedsDisplay = true
            metalKitView.preferredFramesPerSecond = Constants.idleFramesPerSecond
            requestDraw()
        }
    }

    nonisolated static func flightRampScale(elapsed: TimeInterval, dt: TimeInterval) -> Float {
        let duration = Constants.flightRampDuration
        guard duration > 0 else { return 1 }
        let progress = max(0, min(1, Float((elapsed + dt * 0.5) / duration)))
        let eased = progress * progress * (3 - 2 * progress)
        return Constants.flightRampMinimumScale + (1 - Constants.flightRampMinimumScale) * eased
    }

    func integrateFlight(now: TimeInterval) {
        guard !heldMovementKeys.isEmpty else { return }
        defer { lastFlightFrameTime = now }
        guard let lastFlightFrameTime else { return }
        let dt = Float(min(now - lastFlightFrameTime, Self.maximumFlightFrameDelta))
        guard dt > 0 else { return }

        let axes = heldMovementKeys.flightAxisVector
        guard axes != .zero else {
            flightElapsedTime = 0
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
        let ramp = Self.flightRampScale(elapsed: flightElapsedTime, dt: Double(dt))
        flightElapsedTime += Double(dt)
        let modifierMultiplier: Float = if isSlowKeyHeld && !isSprintKeyHeld {
            Constants.flightSlowMultiplier
        } else if isSprintKeyHeld && !isSlowKeyHeld {
            Constants.flightSprintMultiplier
        } else {
            1
        }
        let speed = cameraState.distance * Constants.flightSpeedPerSecond * modifierMultiplier * ramp
        cameraState.flyTranslate(direction * speed * dt)
    }

    func freeLook(deltaX: Float, deltaY: Float) {
        interruptProgrammaticCamera()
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
        let projectionMatrix = cameraState.projectionMatrix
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
        let activeLockID = lockedCameraID ?? cameraAnimation?.lockTargetID
        leveling = level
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
        isEncodingFrame = true
        defer { isEncodingFrame = false }
        let now = CACurrentMediaTime()
        integrateFlight(now: now)
        advanceAnimations(now: now)
        let drawsOverlay = overlayRenderer.hasVisibleContent
        guard modelRenderer != nil || drawsOverlay || hasPresentedContent else { return }

        _ = inFlightSemaphore.wait(timeout: DispatchTime.distantFuture)

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            inFlightSemaphore.signal()
            return
        }

        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { (_ commandBuffer)-> Swift.Void in
            semaphore.signal()
        }
        let camera = viewportCamera
        modelRenderer?.willRender(viewportCameras: [camera])

        if let renderPassDescriptor = view.currentRenderPassDescriptor,
           let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
            encodeScene(camera: camera, to: renderEncoder)
            renderEncoder.endEncoding()
            if let drawable = view.currentDrawable {
                commandBuffer.present(drawable)
            }
            hasPresentedContent = modelRenderer != nil || drawsOverlay
        }

        commandBuffer.commit()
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
        splat.pointSize = settings.pointSizePixels
        if let range = appliedDepthRange {
            splat.depthNear = range.near
            splat.depthFar = range.far
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        drawableSize = size
        cameraState.updateViewportSize(view.bounds.size)
        if lockedCameraID != nil {
            publishCameraLock()
        }
        requestDraw()
    }

    func orbit(deltaX: Float, deltaY: Float) {
        interruptProgrammaticCamera()
        cameraState.orbit(
            deltaYaw: deltaX * Constants.orbitSpeed,
            deltaPitch: deltaY * Constants.orbitSpeed
        )
        requestDraw()
    }

    func zoomByScroll(delta: Float, anchoredAt pointer: CGPoint?) {
        interruptProgrammaticCamera()
        cameraState.zoomByScroll(delta: delta, anchoredAt: userOrbitPivot == nil ? pointer : nil)
        requestDraw()
    }

    func zoomByPinch(magnification: Float, anchoredAt pointer: CGPoint?) {
        interruptProgrammaticCamera()
        cameraState.zoomByPinch(magnification: magnification, anchoredAt: userOrbitPivot == nil ? pointer : nil)
        requestDraw()
    }

    func keyboardZoomIn() {
        interruptProgrammaticCamera()
        cameraState.zoomIn()
        requestDraw()
    }

    func keyboardZoomOut() {
        interruptProgrammaticCamera()
        cameraState.zoomOut()
        requestDraw()
    }

    func pan(deltaX: Float, deltaY: Float) {
        interruptProgrammaticCamera()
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
        if cameraAnimation == nil {
            settleOnHome()
        } else {
            arrival = .home
        }
    }

    var lockTargetCameraID: Int? {
        lockedCameraID ?? cameraAnimation?.lockTargetID
    }

    var homeCameraOverride: ViewerOpeningCamera? {
        didSet {
            if homeCameraOverride == nil, sourceOpeningCamera == nil, captureOpeningCamera == nil {
                let dir = effectiveDirection(sourceOpeningDirection, flipped: isViewOnlyFlipActive, display: viewOnlyRotation)
                cameraState.clearHomeCamera(openingDirection: dir, homeTarget: sceneCenter)
            }
        }
    }

    private var homeCamera: ViewerOpeningCamera? {
        (homeCameraOverride ?? ViewerCaptureOpening.resetCamera(opened: sourceOpeningCamera, capture: captureOpeningCamera)).map {
            effectiveOpeningCamera($0, center: sceneCenter, flipped: isViewOnlyFlipActive, axisDirection: sourceOpeningDirection)
        }
    }

    private func settleOnHome() {
        arrival = nil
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
            if cameraAnimation != nil {
                arrival = .fit
                return
            }
        }
        settleOnFit(&cameraState)
        requestDraw()
    }

    private func settleOnFit(_ state: inout ViewerCameraState) {
        let display = viewOnlyModelMatrix
        let region = subjectRegion.map { region in
            ViewerSceneBounds(center: transformedPoint(region.center, by: display), radius: region.radius)
        }
        state.fit(region: region, subject: subjectOutline.map { transformedPoint($0, by: display) })
    }

    func setSubjectRegion(_ region: ViewerSceneBounds?, outline: [SIMD3<Float>] = []) {
        subjectRegion = region
        subjectOutline = region == nil ? [] : outline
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
            sourceOpeningCamera = nil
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
            sourceOpeningCamera = openingCamera
            isOpeningFromCapture = storedOpeningCamera == nil && openingCamera != nil
            splatFitRevision = nil
            isSceneExtentEstablished = true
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
        sourceOpeningCamera = openingCamera
        isOpeningFromCapture = storedOpeningCamera == nil && openingCamera != nil
        splatFitRevision = didFit ? cameraState.interactionRevision : nil
        isSceneExtentEstablished = true
        return didFit ? .fitted : .preservedView
    }

    func setCaptureOpeningCamera(_ camera: ViewerOpeningCamera?) {
        guard camera != captureOpeningCamera else { return }
        captureOpeningCamera = camera
        guard let camera, modelRenderer != nil, isSceneExtentEstablished,
              sourceOpeningCamera == nil || isOpeningFromCapture else { return }
        let effective = effectiveOpeningCamera(
            camera,
            center: sceneCenter,
            flipped: isViewOnlyFlipActive,
            axisDirection: sourceOpeningDirection
        )
        let revision = cameraState.interactionRevision
        let isUntouched = splatFitRevision == revision && lockedPinhole == nil && cameraAnimation == nil
        let applied = cameraState.applyOpeningCamera(
            effective,
            ifInteractionRevisionMatches: isUntouched ? revision : revision &+ 1
        )
        splatFitRevision = applied ? cameraState.interactionRevision : nil
        sourceOpeningCamera = camera
        isOpeningFromCapture = true
        requestDraw()
    }

    @discardableResult
    func setViewOnlyFlipActive(_ active: Bool) -> Bool {
        guard active != isViewOnlyFlipActive else { return true }
        let activeLockID = lockedCameraID ?? cameraAnimation?.lockTargetID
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
            opened: sourceOpeningCamera,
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

        let flippedUp: SIMD3<Float>? = (sourceOpeningCamera != nil && current.roll != 0 && leveling.isLevel)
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
        deferredPreviewDraw?.cancel()
        deferredPreviewDraw = nil
        cameraAnimation = nil
        chosenOrbitPivot = nil
        announcesPivotOnArrival = false
        heldMovementKeys = []
        isSprintKeyHeld = false
        isSlowKeyHeld = false
        lastFlightFrameTime = nil
        flightElapsedTime = 0
        lockedPinhole = nil
        lockedExactPose = nil
        lockedCameraID = nil
        isLockedCameraInverted = false
        pendingLockTargetInverted = false
        detachSortCallbacks(from: modelRenderer)
        modelRenderer = nil
        model = nil
        overlayRenderer.releaseResources()
        overlayOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        overlayFitRevision = nil
        isSceneExtentEstablished = false
        sceneCenter = .zero
        sourceOpeningDirection = SIMD3<Float>(0, 0, -1)
        sourceOpeningCamera = nil
        captureOpeningCamera = nil
        subjectRegion = nil
        subjectOutline = []
        homeCameraOverride = nil
        isOpeningFromCapture = false
        splatFitRevision = nil
        isViewOnlyFlipActive = false
        leveling = .level
        cameraState = ViewerCameraState(
            viewportSize: cameraState.viewportSize,
            verticalFOV: Float(Constants.fovy.radians)
        )
        syncContinuousRendering()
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

    func setOverlay(_ scene: ViewerOverlayScene?) {
        let previous = overlayRenderer.scene
        guard previous != scene else { return }
        overlayRenderer.setScene(scene)
        let orientation = simd_normalize(scene?.modelOrientation ?? simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))
        if let animation = cameraAnimation, let target = animation.toOrientation {
            if target != orientation {
                cameraAnimation?.fromOrientation = nil
                cameraAnimation?.toOrientation = nil
                overlayOrientation = orientation
                if animation.cameraPose == nil {
                    cameraAnimation = nil
                    syncContinuousRendering()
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
        let isUntouched = overlayFitRevision == revision
            || (overlayFitRevision == nil && !isSceneExtentEstablished)
        if allowFit, isUntouched, lockedPinhole == nil, cameraAnimation == nil,
           cameraState.applyBounds(
                center: center,
                radius: bounds.radius,
                openingDirection: overlayOpeningDirection(through: transform),
                ifInteractionRevisionMatches: revision
           ) {
            overlayFitRevision = cameraState.interactionRevision
            isSceneExtentEstablished = true
            return
        }
        if cameraState.adoptSceneExtentPreservingView(center: center, radius: bounds.radius) {
            isSceneExtentEstablished = true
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
            fromPose: cameraState.pose,
            toPose: pose,
            fromVerticalFOV: cameraState.verticalFOV,
            toVerticalFOV: fov,
            arrivalOrbitDistance: orbitDistance,
            curve: curve
        )
        syncContinuousRendering()
    }

    private var chosenOrbitPivot: SIMD3<Float>?
    private var announcesPivotOnArrival = false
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
        if cameraAnimation == nil {
            onOrbitPivotSettled?(point)
        } else {
            announcesPivotOnArrival = true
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
        let previousID = lockedCameraID ?? cameraAnimation?.lockTargetID
        let fromPinhole = lockedPinhole
        let fromPose = lockedExactPose ?? cameraState.pose
        let fromFOV = cameraState.verticalFOV
        stopAnimationInPlace()
        if lockedCameraID != nil {
            lockedCameraID = nil
            isLockedCameraInverted = false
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
        pendingLockTargetInverted = target.isInverted
        cameraAnimation = ViewerCameraAnimation(
            startTime: now,
            duration: duration,
            fromPose: fromPose,
            toPose: target.pose,
            fromVerticalFOV: fromFOV,
            toVerticalFOV: target.pinhole.verticalFOVRadians,
            fromPinhole: fromPinhole,
            toPinhole: fromPinhole == nil ? nil : target.pinhole,
            lockTargetID: id,
            lockTargetPinhole: target.pinhole,
            curve: Theme.Motion.CameraMove.answer.curve
        )
        overlayRenderer.hiddenCameraIDs = (previousID, id)
        syncContinuousRendering()
        return true
    }

    func unlock() {
        if cameraAnimation?.lockTargetID != nil {
            stopAnimationInPlace()
        }
        let wasLocked = lockedPinhole != nil || lockedCameraID != nil || isLockedCameraInverted
        lockedPinhole = nil
        lockedExactPose = nil
        lockedCameraID = nil
        isLockedCameraInverted = false
        pendingLockTargetInverted = false
        overlayRenderer.hiddenCameraIDs = (nil, nil)
        guard wasLocked else { return }
        publishCameraLock()
        requestDraw()
    }

    @discardableResult
    func stepLockedCamera(by delta: Int, duration: TimeInterval) -> Bool {
        guard delta != 0 else { return false }
        let cameras = overlayRenderer.cameras
        let usable = cameras.indices.filter { cameras[$0].intrinsics.isUsable }
        guard let first = usable.first, let last = usable.last else { return false }
        let lockedID = lockedCameraID ?? cameraAnimation?.lockTargetID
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
        cameraAnimation = ViewerCameraAnimation(
            startTime: now,
            duration: duration,
            fromPose: pose == nil ? nil : cameraState.pose,
            toPose: pose,
            fromVerticalFOV: cameraState.verticalFOV,
            toVerticalFOV: fov,
            fromOrientation: overlayOrientation,
            toOrientation: target,
            curve: Theme.Motion.CameraMove.settle.curve
        )
        syncContinuousRendering()
    }

    func advanceAnimations(now: TimeInterval) {
        guard let animation = cameraAnimation else { return }
        let t = animation.easedProgress(at: now)
        if let (from, to) = animation.cameraPose {
            let pose = t >= 1 ? to : ViewerCameraAnimation.interpolatedPose(from, to, t)
            if let fromPinhole = animation.fromPinhole, let toPinhole = animation.toPinhole {
                lockedPinhole = .interpolated(fromPinhole, toPinhole, t)
                lockedExactPose = pose
            }
            cameraState.applyPose(
                pose,
                verticalFOV: simd_mix(animation.fromVerticalFOV, animation.toVerticalFOV, t)
            )
        }
        if let from = animation.fromOrientation, let to = animation.toOrientation {
            overlayOrientation = t >= 1 ? to : simd_slerp(from, to, t)
        }
        guard animation.isFinished(at: now) else { return }
        cameraAnimation = nil
        if let distance = animation.arrivalOrbitDistance {
            cameraState.setOrbitDistance(distance)
        }
        if announcesPivotOnArrival {
            announcesPivotOnArrival = false
            if let pivot = userOrbitPivot { onOrbitPivotSettled?(pivot) }
        }
        if animation.lockTargetID == nil {
            switch arrival {
            case .home: settleOnHome()
            case .fit:
                arrival = nil
                settleOnFit(&cameraState)
            case nil: break
            }
        }
        if let id = animation.lockTargetID,
           let pose = animation.toPose,
           let pinhole = animation.lockTargetPinhole {
            let inverted = pendingLockTargetInverted
            pendingLockTargetInverted = false
            settleLock(cameraID: id, pose: pose, pinhole: pinhole, isInverted: inverted)
        } else {
            overlayRenderer.hiddenCameraIDs = (nil, nil)
        }
        if animation.toOrientation != nil {
            fitOverlayIfNeeded(allowFit: false)
        }
        syncContinuousRendering()
    }

    func interruptProgrammaticCamera() {
        stopAnimationInPlace()
        unlock()
    }

    private func stopAnimationInPlace() {
        arrival = nil
        announcesPivotOnArrival = false
        pendingLockTargetInverted = false
        guard let animation = cameraAnimation else { return }
        cameraAnimation = nil
        if let to = animation.toOrientation {
            overlayOrientation = to
            fitOverlayIfNeeded(allowFit: false)
        }
        overlayRenderer.hiddenCameraIDs = (lockedCameraID, nil)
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
        lockedPinhole = pinhole
        lockedExactPose = pose
        lockedCameraID = id
        isLockedCameraInverted = isInverted
        pendingLockTargetInverted = false
        cameraState.applyPose(pose, verticalFOV: pinhole.verticalFOVRadians)
        overlayRenderer.hiddenCameraIDs = (id, nil)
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
