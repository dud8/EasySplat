import CoreGraphics
import EasySplatCore
import Foundation
import Metal
import MetalKit
import MetalSplatter
import simd

struct OffscreenSplatCamera: Sendable, Equatable {
    var viewMatrix: simd_float4x4
    var verticalFOV: Float
    var nearZ: Float
    var farZ: Float
    var frustum: SplatTangentFrustum? = nil

    func descriptor(width: Int, height: Int) -> SplatRenderer.CameraDescriptor {
        SplatRenderer.CameraDescriptor(
            projectionMatrix: projection(width: width, height: height),
            viewMatrix: viewMatrix,
            screenSize: SIMD2(width, height)
        )
    }

    func projection(width: Int, height: Int) -> simd_float4x4 {
        let aspect = Float(width) / Float(height)
        guard let frustum else {
            return matrix_perspective_right_hand(fovyRadians: verticalFOV, aspectRatio: aspect, nearZ: nearZ, farZ: farZ)
        }
        return frustum.fitted(toAspect: aspect).projection(near: nearZ, far: farZ)
    }
}

struct SplatTangentFrustum: Sendable, Equatable {
    var left: Float
    var right: Float
    var bottom: Float
    var top: Float
    var pictureAspect: Float

    init(left: Float, right: Float, bottom: Float, top: Float, pictureAspect: Float) {
        self.left = left
        self.right = right
        self.bottom = bottom
        self.top = top
        self.pictureAspect = pictureAspect
    }

    init?(projection p: simd_float4x4, pictureAspect: Float) {
        let xScale = p.columns.0.x
        let yScale = p.columns.1.y
        guard xScale.isFinite, yScale.isFinite, xScale > 0, yScale > 0,
              p.columns.2.x.isFinite, p.columns.2.y.isFinite,
              pictureAspect.isFinite, pictureAspect > 0 else { return nil }
        let x = p.columns.2.x
        let y = p.columns.2.y
        self.init(
            left: (x - 1) / xScale,
            right: (x + 1) / xScale,
            bottom: (y - 1) / yScale,
            top: (y + 1) / yScale,
            pictureAspect: pictureAspect
        )
    }

    func fitted(toAspect aspect: Float) -> SplatTangentFrustum {
        guard aspect.isFinite, aspect > 0, aspect != pictureAspect else { return self }
        let midX = (left + right) / 2
        let midY = (bottom + top) / 2
        if aspect > pictureAspect {
            let half = (right - left) * aspect / pictureAspect / 2
            return SplatTangentFrustum(left: midX - half, right: midX + half, bottom: bottom, top: top, pictureAspect: aspect)
        }
        let half = (top - bottom) * pictureAspect / aspect / 2
        return SplatTangentFrustum(left: left, right: right, bottom: midY - half, top: midY + half, pictureAspect: aspect)
    }

    func projection(near: Float, far: Float) -> simd_float4x4 {
        var p = matrix_perspective_right_hand(fovyRadians: 1, aspectRatio: 1, nearZ: near, farZ: far)
        p.columns.0.x = 2 / (right - left)
        p.columns.1.y = 2 / (top - bottom)
        p.columns.2.x = (right + left) / (right - left)
        p.columns.2.y = (top + bottom) / (top - bottom)
        return p
    }
}

extension OffscreenSplatCamera {
    @MainActor
    static func viewerOpening(
        for configuration: SplatViewerSceneConfiguration,
        size: CGSize,
        device: any MTLDevice,
        leveling: ViewerLevel = .level
    ) throws -> OffscreenSplatCamera {
        try configuration.validate()
        guard let bounds = configuration.bounds else {
            throw SplatViewerConfigurationError.missingAuthenticatedSceneBounds
        }
        let view = MTKView(frame: CGRect(origin: .zero, size: size), device: device)
        guard let renderer = MetalKitSceneRenderer(view) else {
            throw OffscreenSplatRenderError.metalUnavailable
        }
        renderer.mtkView(view, drawableSizeWillChange: size)
        renderer.setLeveling(leveling)
        guard renderer.activateSceneConfiguration(
            bounds: bounds,
            openingDirection: configuration.openingDirection,
            openingCamera: configuration.openingCamera,
            levelingDirection: configuration.levelingDirection,
            isViewOnlyFlipActive: configuration.isViewOnlyFlipActive,
            ifInteractionRevisionMatches: renderer.interactionRevision,
            requestDraw: false
        ) else {
            throw SplatViewerConfigurationError.sceneBoundsOutsideSupportedRange
        }
        let clip = renderer.cameraState.clipPlanes
        return OffscreenSplatCamera(
            viewMatrix: renderer.viewportCamera.view,
            verticalFOV: renderer.cameraState.verticalFOV,
            nearZ: clip.near,
            farZ: clip.far
        )
    }
}

enum OffscreenSplatBackground: Sendable, Equatable {
    case black
    case transparent
}

struct OffscreenSplatRenderOptions: Sendable, Equatable {
    var renderMode: SplatRenderMode = .splat
    var filter: SplatFilter = .none
    var depthRange: ViewportDepthRange?
    var pointSize: Float = 2.5
    var background: OffscreenSplatBackground = .black

    static let viewer = OffscreenSplatRenderOptions()
}

enum OffscreenSplatPixels {
    static func makeOpaque(_ base: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        for row in 0..<height {
            let line = (base + row * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for offset in stride(from: 3, to: width * 4, by: 4) {
                line[offset] = 255
            }
        }
    }

    static func unpremultiply(_ base: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        for row in 0..<height {
            let line = (base + row * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            var offset = 0
            let end = width * 4
            while offset < end {
                let alpha = UInt32(line[offset + 3])
                if alpha == 0 {
                    line[offset] = 0
                    line[offset + 1] = 0
                    line[offset + 2] = 0
                } else if alpha < 255 {
                    let half = alpha / 2
                    line[offset] = UInt8(min(255, (UInt32(line[offset]) * 255 + half) / alpha))
                    line[offset + 1] = UInt8(min(255, (UInt32(line[offset + 1]) * 255 + half) / alpha))
                    line[offset + 2] = UInt8(min(255, (UInt32(line[offset + 2]) * 255 + half) / alpha))
                }
                offset += 4
            }
        }
    }

    static func finish(
        _ base: UnsafeMutableRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        background: OffscreenSplatBackground
    ) {
        switch background {
        case .black: makeOpaque(base, width: width, height: height, bytesPerRow: bytesPerRow)
        case .transparent: unpremultiply(base, width: width, height: height, bytesPerRow: bytesPerRow)
        }
    }
}

struct OffscreenSplatFrame: @unchecked Sendable {
    let index: Int
    let width: Int
    let height: Int
    fileprivate let texture: any MTLTexture
    fileprivate let background: OffscreenSplatBackground

    func copy(into base: UnsafeMutableRawPointer, bytesPerRow: Int) {
        copyUnfinished(into: base, bytesPerRow: bytesPerRow)
        OffscreenSplatPixels.finish(
            base,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            background: background
        )
    }

    func copyUnfinished(into base: UnsafeMutableRawPointer, bytesPerRow: Int) {
        texture.getBytes(
            base,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
    }
}

enum OffscreenSplatRenderError: Error, Equatable, LocalizedError {
    case metalUnavailable
    case trainingInFlight
    case insufficientMemory(requiredBytes: Int, budgetBytes: Int)
    case invalidSize
    case closed
    case renderFailed(String)

    var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            "Metal is unavailable."
        case .trainingInFlight:
            "Training is in progress."
        case .insufficientMemory(let required, let budget):
            "The splat needs \(required) bytes; \(budget) are available."
        case .invalidSize:
            "The render size is outside the supported range."
        case .closed:
            "The render session is closed."
        case .renderFailed(let detail):
            detail
        }
    }

    var isMemoryRefusal: Bool {
        if case .insufficientMemory = self { return true }
        return false
    }
}

enum OffscreenSplatAdmission {
    static func budgetBytes(
        physicalMemoryBytes: UInt64,
        recommendedMaxWorkingSetBytes: UInt64,
        currentAllocatedBytes: UInt64,
        availableHostMemoryBytes: UInt64?,
        memoryPressure: MemoryPressureState
    ) -> Int {
        ViewerMemoryAdmissionPolicy.resolveBudgetBytes(
            physicalMemoryBytes: physicalMemoryBytes,
            recommendedMaxWorkingSetBytes: recommendedMaxWorkingSetBytes,
            currentAllocatedBytes: currentAllocatedBytes,
            availableHostMemoryBytes: availableHostMemoryBytes,
            memoryPressure: memoryPressure
        )
    }

    static func admit(splatCount: Int, budgetBytes: Int) throws {
        do {
            try SplatRenderer.ViewerMemoryModel.admit(
                pointCount: splatCount,
                budgetBytes: budgetBytes
            )
        } catch let error as SplatRenderer.ViewerMemoryAdmissionError {
            throw mapped(error)
        }
    }

    static func mapped(_ error: SplatRenderer.ViewerMemoryAdmissionError) -> Error {
        switch error {
        case .budgetExceeded(_, let required, let budget):
            OffscreenSplatRenderError.insufficientMemory(
                requiredBytes: required,
                budgetBytes: budget
            )
        case .arithmeticOverflow, .invalidBudget, .invalidSplatCapacity,
             .permanentCapacityExceeded:
            OffscreenSplatRenderError.insufficientMemory(
                requiredBytes: Int.max,
                budgetBytes: 0
            )
        }
    }

    static func liveBudget(device: any MTLDevice) -> (budget: Int, recoverable: Int) {
        let observation = try? LiveTrainingResourceObserver().observe()
        let installed = observation?.installedMemoryBytes
            ?? ProcessInfo.processInfo.physicalMemory
        let budget = budgetBytes(
            physicalMemoryBytes: installed,
            recommendedMaxWorkingSetBytes: device.recommendedMaxWorkingSetSize,
            currentAllocatedBytes: UInt64(max(0, device.currentAllocatedSize)),
            availableHostMemoryBytes: observation?.availableHostMemoryBytes,
            memoryPressure: observation?.memoryPressure ?? .unknown
        )
        let recoverable = ViewerMemoryAdmissionPolicy.resolveMaximumRecoverableBytes(
            physicalMemoryBytes: installed,
            recommendedMaxWorkingSetBytes: device.recommendedMaxWorkingSetSize
        )
        return (budget, recoverable)
    }
}

private struct OffscreenSplatBox: @unchecked Sendable {
    let renderer: SplatRenderer
}

final class OffscreenSplatRenderer: Sendable {
    static let maximumDimension = 8192

    private let device: any MTLDevice
    private let commandQueue: any MTLCommandQueue
    private let loadExecutor: SerialModelLoadExecutor
    private let isTrainingInFlight: @Sendable () async -> Bool

    init(
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(),
        isTrainingInFlight: @escaping @Sendable () async -> Bool = { false }
    ) throws {
        guard let device, let commandQueue = device.makeCommandQueue() else {
            throw OffscreenSplatRenderError.metalUnavailable
        }
        self.device = device
        self.commandQueue = commandQueue
        self.isTrainingInFlight = isTrainingInFlight
        loadExecutor = SerialModelLoadExecutor(
            queue: DispatchQueue(label: "com.easysplat.offscreen-load", qos: .utility)
        )
    }

    var metalDevice: any MTLDevice { device }

    func open(
        url: URL,
        expectedSplatCount: Int? = nil,
        permitsActiveTraining: Bool = false
    ) async throws -> OffscreenSplatSession {
        if !permitsActiveTraining, await isTrainingInFlight() {
            throw OffscreenSplatRenderError.trainingInFlight
        }
        try Task.checkCancellation()
        let device = self.device
        await DecodedSplatRegistry.shared.waitForDecode(of: url)
        try Task.checkCancellation()
        let loaded = try await loadExecutor.perform { cancellation in
            if let source = DecodedSplatRegistry.shared.renderer(for: url),
               let shared = try? Self.makeRenderer(device: device, budget: nil, recoverable: nil),
               (try? shared.adoptScene(of: source)) != nil {
                return OffscreenSplatBox(renderer: shared)
            }
            let (budget, recoverable) = OffscreenSplatAdmission.liveBudget(device: device)
            if let expectedSplatCount {
                try OffscreenSplatAdmission.admit(
                    splatCount: expectedSplatCount,
                    budgetBytes: budget
                )
            }
            do {
                let renderer = try Self.makeRenderer(device: device, budget: budget, recoverable: recoverable)
                try DecodedSplatRegistry.shared.decode(url, into: renderer, shouldCancel: { cancellation.isCancelled })
                return OffscreenSplatBox(renderer: renderer)
            } catch let error as SplatRenderer.ViewerMemoryAdmissionError {
                throw OffscreenSplatAdmission.mapped(error)
            }
        }
        try Task.checkCancellation()
        if let expectedSplatCount, loaded.renderer.splatCount != expectedSplatCount {
            throw CurrentSplatExportError.changedSource
        }
        return OffscreenSplatSession(
            box: loaded,
            device: device,
            commandQueue: commandQueue
        )
    }

    private static func makeRenderer(device: any MTLDevice, budget: Int?, recoverable: Int?) throws -> SplatRenderer {
        try SplatRenderer(
            device: device,
            colorFormat: .bgra8Unorm,
            depthFormat: .depth32Float_stencil8,
            stencilFormat: .depth32Float_stencil8,
            sampleCount: 1,
            maxViewCount: 1,
            maxSimultaneousRenders: 1,
            sortOrdering: .cameraForwardDepth,
            maximumWorkingSetBytes: budget,
            maximumRecoverableWorkingSetBytes: recoverable
        )
    }
}

actor OffscreenSplatSession {
    private var box: OffscreenSplatBox?
    private let device: any MTLDevice
    private let commandQueue: any MTLCommandQueue
    private var isRendering = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    let splatCount: Int

    fileprivate init(
        box: OffscreenSplatBox,
        device: any MTLDevice,
        commandQueue: any MTLCommandQueue
    ) {
        self.box = box
        self.device = device
        self.commandQueue = commandQueue
        splatCount = box.renderer.splatCount
    }

    func render(camera: OffscreenSplatCamera, width: Int, height: Int) async throws -> CGImage {
        try await render(camera: camera, width: width, height: height, options: .viewer)
    }

    func render(
        camera: OffscreenSplatCamera,
        width: Int,
        height: Int,
        filter: SplatFilter
    ) async throws -> CGImage {
        var options = OffscreenSplatRenderOptions.viewer
        options.filter = filter
        return try await render(camera: camera, width: width, height: height, options: options)
    }

    func render(
        camera: OffscreenSplatCamera,
        width: Int,
        height: Int,
        options: OffscreenSplatRenderOptions
    ) async throws -> CGImage {
        try Self.validate(width: width, height: height)
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        guard let box else { throw OffscreenSplatRenderError.closed }

        let descriptor = camera.descriptor(width: width, height: height)
        try await box.renderer.prepareSortedOrder(for: [descriptor])
        try Task.checkCancellation()
        guard self.box != nil else { throw OffscreenSplatRenderError.closed }

        let color = try makeTexture(.bgra8Unorm, width: width, height: height, storage: .shared)
        let depth = try makeTexture(
            .depth32Float_stencil8,
            width: width,
            height: height,
            storage: .memoryless
        )
        try await draw(box.renderer, descriptor: descriptor, options: options, color: color, depth: depth)
        return try Self.image(from: color, width: width, height: height, background: options.background)
    }

    func renderSequence(
        frameCount: Int,
        width: Int,
        height: Int,
        frame: @Sendable (Int) -> (camera: OffscreenSplatCamera, options: OffscreenSplatRenderOptions),
        deliver: @Sendable (OffscreenSplatFrame) async throws -> Void
    ) async throws {
        try Self.validate(width: width, height: height)
        guard frameCount > 0 else { return }
        await acquire()
        defer { release() }
        guard let box else { throw OffscreenSplatRenderError.closed }
        let renderer = OffscreenSplatBox(renderer: box.renderer)

        let color = try makeTexture(.bgra8Unorm, width: width, height: height, storage: .shared)
        let depth = try makeTexture(
            .depth32Float_stencil8,
            width: width,
            height: height,
            storage: .memoryless
        )
        func prepare(_ index: Int) -> Task<Void, Error> {
            let camera = frame(index).camera
            return Task {
                try await renderer.renderer.prepareSortedOrder(
                    for: [camera.descriptor(width: width, height: height)]
                )
            }
        }
        var pending = prepare(0)
        defer { pending.cancel() }
        for index in 0..<frameCount {
            try Task.checkCancellation()
            try await withTaskCancellationHandler {
                try await pending.value
            } onCancel: { [pending] in
                pending.cancel()
            }
            guard self.box != nil else { throw OffscreenSplatRenderError.closed }
            let (camera, options) = frame(index)
            let descriptor = camera.descriptor(width: width, height: height)
            let commandBuffer = try encode(
                box.renderer,
                descriptor: descriptor,
                options: options,
                color: color,
                depth: depth
            )
            if index + 1 < frameCount {
                pending = prepare(index + 1)
            }
            try await complete(commandBuffer)
            try await deliver(OffscreenSplatFrame(
                index: index,
                width: width,
                height: height,
                texture: color,
                background: options.background
            ))
        }
    }

    func selection(for filter: SplatFilter) async throws -> SplatSelection {
        guard let box else { throw OffscreenSplatRenderError.closed }
        return try await box.renderer.selectionSource().survivors(for: filter)
    }

    func traceTable() async throws -> SplatTraceTable {
        guard let box else { throw OffscreenSplatRenderError.closed }
        return try await SplatTraceTable.load(from: box.renderer.selectionSource())
    }

    private static func validate(width: Int, height: Int) throws {
        guard (1...OffscreenSplatRenderer.maximumDimension).contains(width),
              (1...OffscreenSplatRenderer.maximumDimension).contains(height) else {
            throw OffscreenSplatRenderError.invalidSize
        }
    }

    private func draw(
        _ renderer: SplatRenderer,
        descriptor: SplatRenderer.CameraDescriptor,
        options: OffscreenSplatRenderOptions,
        color: any MTLTexture,
        depth: any MTLTexture
    ) async throws {
        let commandBuffer = try encode(
            renderer,
            descriptor: descriptor,
            options: options,
            color: color,
            depth: depth
        )
        try await complete(commandBuffer)
    }

    private func complete(_ commandBuffer: any MTLCommandBuffer) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            commandBuffer.addCompletedHandler { _ in continuation.resume() }
            commandBuffer.commit()
        }
        if let error = commandBuffer.error {
            throw OffscreenSplatRenderError.renderFailed(error.localizedDescription)
        }
    }

    private func encode(
        _ renderer: SplatRenderer,
        descriptor: SplatRenderer.CameraDescriptor,
        options: OffscreenSplatRenderOptions,
        color: any MTLTexture,
        depth: any MTLTexture
    ) throws -> any MTLCommandBuffer {
        renderer.renderMode = options.renderMode
        renderer.filter = options.filter
        renderer.pointSize = options.pointSize
        if let range = options.depthRange {
            renderer.depthNear = range.near
            renderer.depthFar = range.far
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        // alpha must clear to 0 for transparent exports
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        pass.stencilAttachment.texture = depth
        pass.stencilAttachment.loadAction = .clear
        pass.stencilAttachment.storeAction = .dontCare

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw OffscreenSplatRenderError.renderFailed("Metal could not encode the render.")
        }
        renderer.render(viewportCameras: [descriptor], to: encoder)
        encoder.endEncoding()
        return commandBuffer
    }

    func close() {
        box = nil
    }

    private func acquire() async {
        guard isRendering else {
            isRendering = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            isRendering = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func makeTexture(
        _ format: MTLPixelFormat,
        width: Int,
        height: Int,
        storage: MTLStorageMode
    ) throws -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = .renderTarget
        descriptor.storageMode = storage
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw OffscreenSplatRenderError.renderFailed("Metal could not allocate the render target.")
        }
        return texture
    }

    private static func image(
        from texture: any MTLTexture,
        width: Int,
        height: Int,
        background: OffscreenSplatBackground
    ) throws -> CGImage {
        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { buffer in
            texture.getBytes(
                buffer.baseAddress!,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
            OffscreenSplatPixels.finish(
                buffer.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                background: background
            )
        }
        let alphaInfo: CGImageAlphaInfo = background == .black ? .noneSkipFirst : .first
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                        | alphaInfo.rawValue
                ),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw OffscreenSplatRenderError.renderFailed("The rendered pixels could not be wrapped.")
        }
        return image
    }
}
