import Foundation
import Metal
import MetalKit
import os
import SplatIO

public class SplatRenderer {
    private final class SceneReadAbortState: @unchecked Sendable {
        private let lock = NSLock()
        private var aborted = false

        var shouldAbort: Bool {
            lock.withLock { aborted }
        }

        func abort() {
            lock.withLock {
                aborted = true
            }
        }
    }

    enum InitializationError: LocalizedError, Sendable, Equatable {
        case invalidConfiguration(String)
        case shaderLibraryUnavailable(String)
        case missingShaderFunction(String)
        case renderPipelineUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration(let reason):
                "The viewer renderer configuration is invalid: \(reason)"
            case .shaderLibraryUnavailable(let reason):
                "The viewer shader library could not be loaded: \(reason)"
            case .missingShaderFunction(let name):
                "The viewer shader library is missing \(name)."
            case .renderPipelineUnavailable(let reason):
                "The viewer render pipeline could not be created: \(reason)"
            }
        }
    }

    public enum ViewerMemoryAdmissionError: LocalizedError, Sendable, Equatable {
        case invalidBudget(Int)
        case invalidSplatCapacity(Int)
        case arithmeticOverflow(pointCount: Int)
        case budgetExceeded(pointCount: Int, requiredBytes: Int, budgetBytes: Int)
        case permanentCapacityExceeded(
            pointCount: Int,
            requiredBytes: Int,
            maximumRecoverableBytes: Int
        )

        public var errorDescription: String? {
            switch self {
            case .invalidBudget(let bytes):
                return "The viewer memory budget is invalid (\(bytes) bytes)."
            case .invalidSplatCapacity(let pointCount):
                return "The viewer splat capacity is invalid (\(pointCount) splats)."
            case .arithmeticOverflow(let pointCount):
                return "The splat count is too large to calculate a safe viewer working set (\(pointCount))."
            case .budgetExceeded(let pointCount, let requiredBytes, let budgetBytes):
                let required = ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: requiredBytes),
                    countStyle: .memory
                )
                let available = ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: budgetBytes),
                    countStyle: .memory
                )
                return "This splat needs about \(required) to open, but \(available) is available to the viewer (\(pointCount) splats)."
            case .permanentCapacityExceeded(
                let pointCount,
                let requiredBytes,
                let maximumRecoverableBytes
            ):
                let required = ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: requiredBytes),
                    countStyle: .memory
                )
                let maximum = ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: maximumRecoverableBytes),
                    countStyle: .memory
                )
                return "This splat needs about \(required) to open, beyond this Mac’s viewer capacity of \(maximum) (\(pointCount) splats)."
            }
        }
    }

    /// How splats are ordered before alpha compositing.
    ///
    /// Both options are distances, which is why the older `sortByDistance` flag was
    /// ambiguous. They differ in the iso-surface: Euclidean distance is spherical and
    /// invariant under rotation about the camera centre, while forward depth is planar
    /// and is what correct compositing requires.
    ///
    /// Neither is exact for extended overlapping splats, which have no single correct
    /// order; forward depth matches how the trainer's rasterizer keys its intersections,
    /// so it is the trainer-aligned choice rather than a physically exact one, and it
    /// measures better on static images.
    ///
    /// Euclidean is chosen by interactive callers because its rotation invariance hides a
    /// sort that has fallen behind the camera. The invariance is real but narrow: it holds
    /// for a rotation about the eye and for nothing else, so it does not survive an orbit,
    /// which moves the camera position. Callers whose dominant motion is a look-around
    /// rather than an orbit have the stronger reason to prefer it. Measurements live in the
    /// engineering log, not here.
    /// Deliberately without a default. A caller that did not think about ordering used to
    /// get Euclidean silently, and the mip-NeRF 360 benchmark harness was such a caller for
    /// its entire history -- every figure it produced was scored against a reference that
    /// sorts by view depth, using radial order, which is worth 0.28 to 1.33 dB depending on
    /// the scene. Requiring the argument is what turns that into a build error.
    public enum SortOrdering: Sendable {
        /// Euclidean distance from the camera position. Rotation-invariant.
        case euclideanCameraDistance
        /// Projection onto the camera forward axis. Correct for compositing.
        case cameraForwardDepth
    }

    public enum ViewerMemoryModel {
        /// PLY decoding, command buffers, the drawable, and framework bookkeeping are not
        /// proportional to point count, so retain a fixed margin in every admission decision.
        public static let fixedReserveBytes = 64 * 1_024 * 1_024

        /// During a full-SH camera sort, all of these allocations coexist: encoded geometry,
        /// 16 packed SH RGB triplets, the published and replacement index buffers, and the
        /// radix sorter's two packed-key arrays. The production reader admits against this
        /// worst-case representation before it knows whether a PLY uses SH0 or SH3.
        public static let bytesPerFullSphericalHarmonicSplat =
            MemoryLayout<Splat>.stride
            + SHDegree.payloadCount * MemoryLayout<PackedHalf3>.stride
            + 2 * MemoryLayout<IndexType>.stride
            + 2 * MemoryLayout<SplatPackedSortKey>.stride

        public static func requiredBytes(
            forPointCount pointCount: Int,
            additionalWorkingSetBytes: Int = 0
        ) throws -> Int {
            guard pointCount >= 0 else {
                throw ViewerMemoryAdmissionError.arithmeticOverflow(pointCount: pointCount)
            }
            guard additionalWorkingSetBytes >= 0 else {
                throw ViewerMemoryAdmissionError.invalidBudget(additionalWorkingSetBytes)
            }
            let variable = pointCount.multipliedReportingOverflow(
                by: bytesPerFullSphericalHarmonicSplat
            )
            guard !variable.overflow else {
                throw ViewerMemoryAdmissionError.arithmeticOverflow(pointCount: pointCount)
            }
            let total = fixedReserveBytes.addingReportingOverflow(variable.partialValue)
            guard !total.overflow else {
                throw ViewerMemoryAdmissionError.arithmeticOverflow(pointCount: pointCount)
            }
            let withDecoder = total.partialValue.addingReportingOverflow(additionalWorkingSetBytes)
            guard !withDecoder.overflow else {
                throw ViewerMemoryAdmissionError.arithmeticOverflow(pointCount: pointCount)
            }
            return withDecoder.partialValue
        }

        public static func admit(
            pointCount: Int,
            budgetBytes: Int,
            additionalWorkingSetBytes: Int = 0
        ) throws {
            guard budgetBytes >= 0 else {
                throw ViewerMemoryAdmissionError.invalidBudget(budgetBytes)
            }
            let requiredBytes = try requiredBytes(
                forPointCount: pointCount,
                additionalWorkingSetBytes: additionalWorkingSetBytes
            )
            guard requiredBytes <= budgetBytes else {
                throw ViewerMemoryAdmissionError.budgetExceeded(
                    pointCount: pointCount,
                    requiredBytes: requiredBytes,
                    budgetBytes: budgetBytes
                )
            }
        }
    }

    public static func isRetryableLoadError(_ error: Swift.Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if let memoryError = error as? ViewerMemoryAdmissionError {
            switch memoryError {
            case .budgetExceeded:
                return true
            case .invalidBudget,
                 .invalidSplatCapacity,
                 .arithmeticOverflow,
                 .permanentCapacityExceeded:
                return false
            }
        }
        if error is ReadError
            || error is SplatEncodingError
            || error is SplatRenderEncodingValidationError
            || error is InitializationError {
            return false
        }
        if error is SplatSPZSceneReader.Error {
            return SplatSPZSceneReader.isRetryableReadError(error)
        }
        return SplatPLYSceneReader.isRetryableReadError(error)
    }

    private enum ReadError: LocalizedError {
        case incomplete
        case callbackWithoutActiveRead
        case failureWithoutError

        var errorDescription: String? {
            switch self {
            case .incomplete:
                "Splat reader returned before completing"
            case .callbackWithoutActiveRead:
                "Splat reader callback arrived without an active read"
            case .failureWithoutError:
                "Splat reader failed without an error"
            }
        }
    }

    private enum SplatEncodingError: LocalizedError {
        case invalidAdditionalCapacity(Int)
        case mixedColorEncodings
        case sphericalHarmonicCapacityOverflow
        case sharedSceneIsReadOnly

        var errorDescription: String? {
            switch self {
            case .sharedSceneIsReadOnly:
                "A splat scene shared between renderers cannot be changed in place."
            case .invalidAdditionalCapacity(let count):
                "Additional splat capacity cannot be negative (\(count))."
            case .mixedColorEncodings:
                "A splat scene cannot mix full spherical-harmonic and fixed-color points."
            case .sphericalHarmonicCapacityOverflow:
                "The spherical-harmonic coefficient buffer is too large."
            }
        }
    }

    public enum SortFailure: LocalizedError, Sendable, Equatable {
        case orderBufferAllocationFailed(String)
        case sceneResetAllocationFailed(String)

        public var errorDescription: String? {
            switch self {
            case .orderBufferAllocationFailed(let detail):
                "Could not allocate a sorted splat-order buffer: \(detail)"
            case .sceneResetAllocationFailed(let detail):
                "Could not allocate empty splat scene storage: \(detail)"
            }
        }
    }

    private struct SortCamera: Equatable {
        let position: SIMD3<Float>
        let forward: SIMD3<Float>
    }

    private struct SortContext {
        let generation: UInt64
        let camera: SortCamera
        let ordering: SortOrdering
        let splatBuffer: MTLBuffer
        let splatCount: Int
        let startedAt: Date
        let orderBufferCapacityLimit: Int?
        let scratch: SortScratch
        /// The ring slot this sort fills, and its buffer when that can be rewritten in place.
        let orderSlot: Int
        let reusableOrder: MetalBuffer<IndexType>?
    }

    enum Constants {
        // Keep in sync with Shaders.metal : maxViewCount
        static let maxViewCount = 2
        static let renderFrontToBack = true
        /// Idle time after the last sort before its scratch is handed back.
        static let sortScratchIdleRelease: TimeInterval = 3
    }

    /// Fixed for the lifetime of the renderer: the caller owns which policy its use case
    /// needs, the renderer owns how it is executed. Not mutable per render, so a frame
    /// can never be composited under an ordering the published sort did not use.
    public let sortOrdering: SortOrdering

    private static let log =
        Logger(subsystem: Bundle.module.bundleIdentifier ?? "MetalSplatter",
               category: "SplatRenderer")

    public struct CameraDescriptor {
        public var projectionMatrix: simd_float4x4
        public var viewMatrix: simd_float4x4
        public var screenSize: SIMD2<Int>

        public init(projectionMatrix: simd_float4x4, viewMatrix: simd_float4x4, screenSize: SIMD2<Int>) {
            self.projectionMatrix = projectionMatrix
            self.viewMatrix = viewMatrix
            self.screenSize = screenSize
        }
    }

    // Keep in sync with Shaders.metal : BufferIndex
    enum BufferIndex: NSInteger {
        case uniforms          = 0
        case splat             = 1
        case order             = 2
        case sphericalHarmonic = 3
        case renderSettings    = 4
    }

    enum SHDegree: UInt32 {
        case sh0 = 0
        case sh3 = 3

        // Full-SH payload: one raw DC RGB triplet followed by 15 higher-order triplets.
        static let payloadCount = 16
    }

    // Keep in sync with Shaders.metal : Uniforms
    struct Uniforms {
        var projectionMatrix: matrix_float4x4
        var viewMatrix: matrix_float4x4
        var cameraWorldPosition: MTLPackedFloat3
        var sphericalHarmonicDegree: UInt32
        var screenSize: SIMD2<UInt32> // Size of screen in pixels
        var inverseViewProjectionMatrix: matrix_float4x4
    }

    // Keep in sync with Shaders.metal : UniformsArray
    struct UniformsArray {
        // maxViewCount = 2, so we have 2 entries
        var uniforms0: Uniforms
        var uniforms1: Uniforms

        // The 256 byte aligned size of our uniform structure
        static var alignedSize: Int { (MemoryLayout<UniformsArray>.size + 0xFF) & -0x100 }

        mutating func setUniforms(index: Int, _ uniforms: Uniforms) {
            switch index {
            case 0: uniforms0 = uniforms
            case 1: uniforms1 = uniforms
            default: break
            }
        }
    }

    struct PackedHalf3 {
        var x: Float16
        var y: Float16
        var z: Float16
    }

    struct PackedRGBHalf4 {
        var r: Float16
        var g: Float16
        var b: Float16
        var a: Float16
    }

    // Keep in sync with Shaders.metal : Splat
    struct Splat {
        var position: MTLPackedFloat3
        var color: PackedRGBHalf4
        var covA: MTLPackedFloat3
        var covB: MTLPackedFloat3
    }

    /// One entry of the sorter's working array: an order-preserving image of the depth key
    /// in the high half, the splat index in the low half. Named so the viewer's memory
    /// admission can size the two scratch arrays without reaching into the sorter.
    typealias SplatPackedSortKey = UInt64

    struct RenderSceneSnapshot {
        let splatBuffer: MTLBuffer
        let splatCount: Int
        let orderBuffer: MTLBuffer
        let sphericalHarmonicCoefficientBuffer: MTLBuffer
        let sphericalHarmonicDegree: SHDegree
    }

    var pipelineState: MTLRenderPipelineState
    let ellipsoidPipelineState: MTLRenderPipelineState
    let pointPipelineState: MTLRenderPipelineState
    var depthState: MTLDepthStencilState
    public let maxViewCount: Int
    public let maxSimultaneousRenders: Int

    /// Read at each `render`, like the cameras passed to it.
    public var renderMode: SplatRenderMode = .splat
    /// Applied in every mode; the loaded scene is never modified.
    public var filter: SplatFilter = .none
    /// Camera-space depth mapped to the near and far ends of the `.depth` ramp.
    public var depthNear: Float = 0.1
    public var depthFar: Float = 10
    /// Side of a `.points` square, in render-target pixels.
    public var pointSize: Float = 2.5

    public var onSortStart: (() -> Void)?
    public var onSortComplete: ((TimeInterval) -> Void)?
    public var onSortFailure: ((SortFailure) -> Void)?
    public var onSortSuccess: (() -> Void)?
    var onSortSnapshotCapturedForTesting: ((MTLBuffer) -> Void)?

    /// The currently published draw order, copied out under the sort lock. Used by the
    /// temporal-ordering tests to compare a displayed frame against a freshly sorted
    /// reference; there is no other way to observe what a frame would actually composite.
    func orderSnapshotForTesting() -> [IndexType] {
        withSortStateLock {
            let count = orderBuffer.count
            guard count > 0 else { return [] }
            return Array(UnsafeBufferPointer(start: orderBuffer.values, count: count))
        }
    }

    /// Installs a draw order directly, bypassing the sorter. The counterpart to
    /// `orderSnapshotForTesting`, and only useful with it: the image-space temporal gate
    /// records what each frame published while the camera moves, then renders those
    /// recordings afterwards. Doing the rendering inside the moving loop is what made the
    /// first version of that gate measure its own scheduling latency rather than the
    /// picture, so replaying has to be possible after the fact.
    func publishOrderForTesting(_ order: [IndexType]) throws {
        let published = try makeOrderBuffer(
            device: splatBuffer.device,
            count: order.count,
            maximumCapacity: sortedOrderBufferCapacityLimit,
            fill: { destination in
                for index in 0..<order.count { destination[index] = order[index] }
            }
        )
        withSortStateLock {
            orderBuffer = published
            publishedSortCamera = nil
        }
    }

    var onSortWorkerBufferBoundForTesting: ((MTLBuffer) -> Void)?

    // dynamicUniformBuffers contains maxSimultaneousRenders uniforms buffers,
    // which we round-robin through, one per render; this is managed by switchToNextDynamicBuffer.
    // uniforms = the i'th buffer (where i = uniformBufferIndex, which varies from 0 to maxSimultaneousRenders-1)
    var dynamicUniformBuffers: MTLBuffer
    var uniformBufferOffset = 0
    var uniformBufferIndex = 0
    var uniforms: UnsafeMutablePointer<UniformsArray>

    // cameraWorldPosition and Forward vectors are the latest mean camera position across all viewports
    var cameraWorldPosition: SIMD3<Float> = .zero
    var cameraWorldForward: SIMD3<Float> = .init(x: 0, y: 0, z: -1)

    typealias IndexType = UInt32
    // splatBuffer contains one entry for each gaussian splat
    var splatBuffer: MetalBuffer<Splat>
    // Full-SH scenes store raw DC plus 15 basis-major RGB triplets per splat. SH0 scenes keep this nil.
    var sphericalHarmonicCoefficientBuffer: MetalBuffer<PackedHalf3>?
    var sphericalHarmonicDegree: SHDegree = .sh0
    private let emptySphericalHarmonicCoefficientBuffer: MetalBuffer<PackedHalf3>
    // orderBuffer indexes into splatBuffer, and is sorted by distance
    var orderBuffer: MetalBuffer<IndexType>

    public var splatCount: Int { withSortStateLock { splatBuffer.count } }

    /// The published scene, for counting or listing the rows a filter keeps off the
    /// render thread.
    public func selectionSource() -> SplatSelectionSource {
        withSortStateLock {
            SplatSelectionSource(
                buffer: splatBuffer.count > 0 ? splatBuffer.buffer : nil,
                splatCount: splatBuffer.count
            )
        }
    }

    var sorting = false
    private let sortStateLock = NSLock()
    private var sceneGeneration: UInt64 = 0
    private var lastScheduledSortCamera: SortCamera?
    // The camera the published order was sorted for; nil while the order is unsorted.
    private var publishedSortCamera: SortCamera?
    private var sortCompletionCount: UInt64 = 0
    private var lastSortCompletionFailure: SortFailure?
    private var sortCompletionWaiters: [CheckedContinuation<SortFailure?, Never>] = []
    var sortedOrderBufferCapacityLimit: Int?

    // Sorting via Accelerate

    // Sorting on CPU
    // Scratch for the radix sort, kept between frames so a turn does not reallocate 26 MB
    // per frame. Neither array carries meaning across sorts, since the keys are rebuilt in
    // index order every time.
    final class SortScratch {
        var keys: [UInt64] = []
        var values: [UInt64] = []
        var histograms: [Int] = []
        // Order buffers the sorts take turns filling, one more than the frames that can be
        // in flight, so the one being written is neither published nor still read by the GPU.
        var orders: [MetalBuffer<IndexType>?] = []
        var ordersLastDrawnInFrame: [UInt64] = []
        var nextOrder = 0
    }
    // Only the one running sort touches the arrays; the order ring is changed under the sort
    // state lock.
    let sortScratch = SortScratch()
    private var renderedFrameCount: UInt64 = 0
    private var scratchRelease: DispatchWorkItem?

    private let maximumSplatCount: Int?
    private let maximumWorkingSetBytes: Int?
    private let maximumRecoverableWorkingSetBytes: Int
    private var readFailure: Error?
    private var readAbortState: SceneReadAbortState?
    private var pendingSplatBuffer: MetalBuffer<Splat>?
    private var pendingSphericalHarmonicCoefficientBuffer: MetalBuffer<PackedHalf3>?
    private var pendingSphericalHarmonicDegree: SHDegree = .sh0
    private var readFinished = false
    /// Set once this renderer's splat storage is also drawn by another renderer;
    /// from then on it is never written in place.
    private var sharesSceneStorage = false

    public convenience init(device: MTLDevice,
                            colorFormat: MTLPixelFormat,
                            depthFormat: MTLPixelFormat,
                            stencilFormat: MTLPixelFormat,
                            sampleCount: Int,
                            maxViewCount: Int,
                            maxSimultaneousRenders: Int,
                            sortOrdering: SortOrdering,
                            maximumWorkingSetBytes: Int? = nil,
                            maximumRecoverableWorkingSetBytes: Int? = nil) throws {
        try self.init(
            device: device,
            colorFormat: colorFormat,
            depthFormat: depthFormat,
            stencilFormat: stencilFormat,
            sampleCount: sampleCount,
            maxViewCount: maxViewCount,
            maxSimultaneousRenders: maxSimultaneousRenders,
            maximumSplatCount: nil,
            sortOrdering: sortOrdering,
            maximumWorkingSetBytes: maximumWorkingSetBytes,
            maximumRecoverableWorkingSetBytes: maximumRecoverableWorkingSetBytes
        )
    }

    init(device: MTLDevice,
         colorFormat: MTLPixelFormat,
         depthFormat: MTLPixelFormat,
         stencilFormat: MTLPixelFormat,
         sampleCount: Int,
         maxViewCount: Int,
         maxSimultaneousRenders: Int,
         maximumSplatCount: Int?,
         sortOrdering: SortOrdering,
         maximumWorkingSetBytes: Int? = nil,
         maximumRecoverableWorkingSetBytes: Int? = nil) throws {
        self.sortOrdering = sortOrdering
        guard maxViewCount >= 1 else {
            throw InitializationError.invalidConfiguration("maxViewCount must be at least 1 (\(maxViewCount)).")
        }
        guard maxSimultaneousRenders >= 1 else {
            throw InitializationError.invalidConfiguration("maxSimultaneousRenders must be at least 1 (\(maxSimultaneousRenders)).")
        }
        self.maxViewCount = min(maxViewCount, Constants.maxViewCount)
        self.maxSimultaneousRenders = maxSimultaneousRenders
        if let maximumSplatCount, maximumSplatCount <= 0 {
            throw ViewerMemoryAdmissionError.invalidSplatCapacity(maximumSplatCount)
        }
        if let maximumWorkingSetBytes, maximumWorkingSetBytes < 0 {
            throw ViewerMemoryAdmissionError.invalidBudget(maximumWorkingSetBytes)
        }
        if let maximumRecoverableWorkingSetBytes, maximumRecoverableWorkingSetBytes < 0 {
            throw ViewerMemoryAdmissionError.invalidBudget(maximumRecoverableWorkingSetBytes)
        }
        self.maximumWorkingSetBytes = maximumWorkingSetBytes
        let devicePointCapacity = min(
            MetalBuffer<Splat>.maxCapacity(for: device),
            MetalBuffer<PackedHalf3>.maxCapacity(for: device) / SHDegree.payloadCount,
            MetalBuffer<IndexType>.maxCapacity(for: device)
        )
        let pointCapacity = min(maximumSplatCount ?? devicePointCapacity, devicePointCapacity)
        self.maximumSplatCount = pointCapacity
        let bufferBoundWorkingSetBytes = try ViewerMemoryModel.requiredBytes(
            forPointCount: pointCapacity
        )
        self.maximumRecoverableWorkingSetBytes = min(
            maximumRecoverableWorkingSetBytes ?? bufferBoundWorkingSetBytes,
            bufferBoundWorkingSetBytes
        )
        if let maximumWorkingSetBytes,
           maximumWorkingSetBytes > self.maximumRecoverableWorkingSetBytes {
            throw ViewerMemoryAdmissionError.invalidBudget(maximumWorkingSetBytes)
        }

        let uniformBufferLength = UniformsArray.alignedSize.multipliedReportingOverflow(by: maxSimultaneousRenders)
        guard !uniformBufferLength.overflow, uniformBufferLength.partialValue > 0,
              let dynamicUniformBuffers = device.makeBuffer(length: uniformBufferLength.partialValue,
                                                            options: .storageModeShared) else {
            throw InitializationError.renderPipelineUnavailable("Could not allocate uniform buffer.")
        }
        self.dynamicUniformBuffers = dynamicUniformBuffers
        self.dynamicUniformBuffers.label = "Uniform Buffers"
        self.uniforms = UnsafeMutableRawPointer(dynamicUniformBuffers.contents()).bindMemory(to: UniformsArray.self, capacity: 1)

        self.splatBuffer = try MetalBuffer(device: device, maximumCapacity: pointCapacity)
        self.sphericalHarmonicCoefficientBuffer = nil
        self.emptySphericalHarmonicCoefficientBuffer = try MetalBuffer(device: device)
        self.orderBuffer = try MetalBuffer(device: device)
        self.sortedOrderBufferCapacityLimit = nil

        let library = try Self.makeShaderLibrary(device: device)
        let buildPipeline = { [maxViewCount = self.maxViewCount] (fragmentFunctionName: String) in
            try Self.buildRenderPipelineWithDevice(device: device,
                                                   library: library,
                                                   fragmentFunctionName: fragmentFunctionName,
                                                   colorFormat: colorFormat,
                                                   depthFormat: depthFormat,
                                                   stencilFormat: stencilFormat,
                                                   sampleCount: sampleCount,
                                                   maxViewCount: maxViewCount)
        }
        pipelineState = try buildPipeline("splatFragmentShader")
        ellipsoidPipelineState = try buildPipeline("splatEllipsoidFragmentShader")
        pointPipelineState = try buildPipeline("splatPointFragmentShader")

        let depthStateDescriptor = MTLDepthStencilDescriptor()
        // Every splat is drawn at z = 0 and nothing writes depth, so no test could reject one.
        // .always says so, and stays valid on a target with no depth attachment.
        depthStateDescriptor.depthCompareFunction = MTLCompareFunction.always
        depthStateDescriptor.isDepthWriteEnabled = false
        guard let depthState = device.makeDepthStencilState(descriptor: depthStateDescriptor) else {
            throw InitializationError.renderPipelineUnavailable("Could not create depth-stencil state.")
        }
        self.depthState = depthState
    }

    public func reset() {
        do {
            let emptySplats = try MetalBuffer<Splat>(
                device: splatBuffer.device,
                maximumCapacity: maximumSplatCount
            )
            let emptyOrder = try makeOrderBuffer(
                device: splatBuffer.device,
                count: 0,
                maximumCapacity: nil,
                fill: { _ in }
            )
            withSortStateLock {
                splatBuffer = emptySplats
                sharesSceneStorage = false
                sphericalHarmonicCoefficientBuffer = nil
                sphericalHarmonicDegree = .sh0
                orderBuffer = emptyOrder
                sceneGeneration &+= 1
                lastScheduledSortCamera = nil
                publishedSortCamera = nil
            }
        } catch {
            recordSortFailure(.sceneResetAllocationFailed(error.localizedDescription))
        }
    }

    /// Draws the splats `source` has loaded without reading or copying them: each
    /// renderer keeps its own order, uniforms, and sort state over one immutable
    /// splat and coefficient storage. Both must use the same device. A later read or
    /// reset on either renderer replaces its own storage rather than writing into it.
    public func adoptScene(of source: SplatRenderer) throws {
        guard source !== self else { return }
        let captured = source.withSortStateLock {
            source.sharesSceneStorage = true
            return (
                splats: source.splatBuffer,
                coefficients: source.sphericalHarmonicCoefficientBuffer,
                degree: source.sphericalHarmonicDegree
            )
        }
        guard captured.splats.device === splatBuffer.device else {
            throw SplatEncodingError.sharedSceneIsReadOnly
        }
        if let maximumSplatCount, captured.splats.count > maximumSplatCount {
            throw ViewerMemoryAdmissionError.invalidSplatCapacity(captured.splats.count)
        }
        let count = captured.splats.count
        let identityOrder = try makeOrderBuffer(
            device: captured.splats.device,
            count: count,
            maximumCapacity: nil,
            fill: { destination in
                for index in 0..<count { destination[index] = UInt32(index) }
            }
        )
        withSortStateLock { sharesSceneStorage = true }
        publishScene(
            splats: captured.splats,
            sphericalHarmonics: captured.coefficients,
            degree: captured.degree,
            order: identityOrder
        )
    }

    public func readPLY(from url: URL) throws {
        try readPLY(from: url, shouldCancel: { false })
    }

    public func readPLY(
        from url: URL,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws {
        try readSplatScene(from: url, shouldCancel: shouldCancel)
    }

    /// Reads any container ``SplatSceneReaderFactory`` recognises, choosing the reader
    /// from the file rather than assuming PLY.
    public func readSplatScene(
        from url: URL,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws {
        let reader = try SplatSceneReaderFactory.reader(
            for: url,
            validatesRenderEncoding: false,
            maximumDecodingWorkingSetBytes: maximumWorkingSetBytes ?? maximumRecoverableWorkingSetBytes
        )
        try readScene(shouldCancel: shouldCancel) { delegate, shouldStop in
            reader.read(to: delegate, shouldCancel: shouldStop)
        }
    }

    func readScene(
        shouldCancel: @escaping @Sendable () -> Bool,
        using read: (
            _ delegate: SplatSceneReaderDelegate,
            _ shouldStop: @escaping @Sendable () -> Bool
        ) -> Void
    ) throws {
        readFailure = nil
        readFinished = false
        let readAbortState = SceneReadAbortState()
        self.readAbortState = readAbortState
        let pendingSplatBuffer = try MetalBuffer<Splat>(
            device: splatBuffer.device,
            maximumCapacity: maximumSplatCount
        )
        self.pendingSplatBuffer = pendingSplatBuffer
        self.pendingSphericalHarmonicCoefficientBuffer = nil
        self.pendingSphericalHarmonicDegree = .sh0
        defer {
            self.pendingSplatBuffer = nil
            self.pendingSphericalHarmonicCoefficientBuffer = nil
            self.pendingSphericalHarmonicDegree = .sh0
            self.readFailure = nil
            self.readFinished = false
            self.readAbortState = nil
        }

        let shouldStop: @Sendable () -> Bool = {
            shouldCancel() || readAbortState.shouldAbort
        }
        read(self, shouldStop)
        if let readFailure {
            throw readFailure
        }
        if shouldCancel() {
            throw CancellationError()
        }
        guard readFinished else {
            throw ReadError.incomplete
        }

        let count = pendingSplatBuffer.count
        let identityOrder = try makeOrderBuffer(
            device: pendingSplatBuffer.device,
            count: count,
            maximumCapacity: nil,
            fill: { destination in
                for start in stride(from: 0, to: count, by: 4096) {
                    if shouldCancel() { throw CancellationError() }
                    for index in start..<min(start + 4096, count) {
                        destination[index] = UInt32(index)
                    }
                }
            }
        )
        if shouldCancel() { throw CancellationError() }
        withSortStateLock { sharesSceneStorage = false }
        publishScene(
            splats: pendingSplatBuffer,
            sphericalHarmonics: pendingSphericalHarmonicCoefficientBuffer,
            degree: pendingSphericalHarmonicDegree,
            order: identityOrder
        )
    }

    static func makeShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
        let library: MTLLibrary
        do {
            library = try device.makeDefaultLibrary(bundle: Bundle.module)
        } catch let bundledLibraryError {
            // SwiftPM does not always build a default .metallib for `.metal` files included as
            // resources, which causes `makeDefaultLibrary(bundle:)` to fail at runtime.
            // Fall back to compiling from the packaged shader source.
            guard let shaderURL = Bundle.module.url(forResource: "Shaders", withExtension: "metal") else {
                throw InitializationError.shaderLibraryUnavailable(
                    bundledLibraryError.localizedDescription
                )
            }
            do {
                let source = try String(contentsOf: shaderURL, encoding: .utf8)
                library = try device.makeLibrary(source: source, options: nil)
            } catch {
                throw InitializationError.shaderLibraryUnavailable(error.localizedDescription)
            }
        }
        return library
    }

    /// Every pipeline shares the vertex stage, formats, and blend state; only the
    /// fragment stage differs.
    static func buildRenderPipelineWithDevice(device: MTLDevice,
                                              library: MTLLibrary,
                                              fragmentFunctionName: String,
                                              colorFormat: MTLPixelFormat,
                                              depthFormat: MTLPixelFormat,
                                              stencilFormat: MTLPixelFormat,
                                              sampleCount: Int,
                                              maxViewCount: Int) throws -> MTLRenderPipelineState {
        guard let vertexFunction = library.makeFunction(name: "splatVertexShader") else {
            throw InitializationError.missingShaderFunction("splatVertexShader")
        }
        guard let fragmentFunction = library.makeFunction(name: fragmentFunctionName) else {
            throw InitializationError.missingShaderFunction(fragmentFunctionName)
        }

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "RenderPipeline \(fragmentFunctionName)"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction

        pipelineDescriptor.rasterSampleCount = sampleCount

        let colorAttachment = pipelineDescriptor.colorAttachments[0]!
        colorAttachment.pixelFormat = colorFormat
        colorAttachment.isBlendingEnabled = true
        colorAttachment.rgbBlendOperation = .add
        colorAttachment.alphaBlendOperation = .add
        if Constants.renderFrontToBack {
            colorAttachment.sourceRGBBlendFactor = .oneMinusDestinationAlpha
            colorAttachment.sourceAlphaBlendFactor = .oneMinusDestinationAlpha
            colorAttachment.destinationRGBBlendFactor = .one
            colorAttachment.destinationAlphaBlendFactor = .one
        } else {
            colorAttachment.sourceRGBBlendFactor = .one
            colorAttachment.sourceAlphaBlendFactor = .one
            colorAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            colorAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        pipelineDescriptor.colorAttachments[0] = colorAttachment

        pipelineDescriptor.depthAttachmentPixelFormat = depthFormat
        pipelineDescriptor.stencilAttachmentPixelFormat = stencilFormat

        pipelineDescriptor.maxVertexAmplificationCount = maxViewCount

        do {
            return try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        } catch {
            throw InitializationError.renderPipelineUnavailable(error.localizedDescription)
        }
    }

    public func ensureAdditionalCapacity(_ pointCount: Int) throws {
        try withSortStateLock {
            guard !sharesSceneStorage else { throw SplatEncodingError.sharedSceneIsReadOnly }
            guard pointCount >= 0 else {
                throw SplatEncodingError.invalidAdditionalCapacity(pointCount)
            }
            let targetCount = splatBuffer.count.addingReportingOverflow(pointCount)
            guard !targetCount.overflow else {
                throw SplatEncodingError.sphericalHarmonicCapacityOverflow
            }
            try splatBuffer.ensureCapacity(targetCount.partialValue)
            if let sphericalHarmonicCoefficientBuffer {
                try sphericalHarmonicCoefficientBuffer.ensureCapacity(
                    Self.sphericalHarmonicCoefficientCount(for: targetCount.partialValue)
                )
            }
            if targetCount.partialValue <= Int(UInt32.max),
               orderBuffer.count == splatBuffer.count,
               targetCount.partialValue <= orderBuffer.maxCapacity,
               publishedSortCamera == nil,
               !sorting,
               !sortScratch.orders.contains(where: { $0?.buffer === orderBuffer.buffer }) {
                try orderBuffer.ensureCapacity(targetCount.partialValue)
            }
        }
    }

    public func add(_ point: SplatScenePoint) throws {
        let validated = try SplatRenderEncodingValidator.encode(point)
        let encoded = Splat(validated)
        try withSortStateLock {
            guard !sharesSceneStorage else { throw SplatEncodingError.sharedSceneIsReadOnly }
            try Self.validateColorEncoding(
                usesFullSphericalHarmonics: validated.sphericalHarmonics != nil,
                existingPointCount: splatBuffer.count,
                degree: sphericalHarmonicDegree
            )
            let newCount = splatBuffer.count + 1
            guard newCount <= Int(UInt32.max) else {
                throw SortFailure.orderBufferAllocationFailed("The scene contains too many splats to index.")
            }
            try splatBuffer.ensureCapacity(newCount, geometricGrowth: true)
            let canAppendOrder =
                orderBuffer.capacity >= newCount
                && orderBuffer.count == splatBuffer.count
                && publishedSortCamera == nil
                && !sorting
                && !sortScratch.orders.contains(where: { $0?.buffer === orderBuffer.buffer })
            let nextOrder: MetalBuffer<IndexType>?
            if canAppendOrder {
                nextOrder = nil
            } else {
                let orderCapacity = Self.geometricOrderCapacity(
                    current: orderBuffer.capacity,
                    minimum: newCount,
                    maximum: orderBuffer.maxCapacity
                )
                let buffer = try MetalBuffer<IndexType>(
                    device: splatBuffer.device,
                    capacity: orderCapacity,
                    maximumCapacity: nil
                )
                let destination = buffer.values
                for index in 0..<newCount { destination[index] = UInt32(index) }
                buffer.count = newCount
                nextOrder = buffer
            }
            var coefficients = sphericalHarmonicCoefficientBuffer
            var degree = sphericalHarmonicDegree
            try Self.appendSphericalHarmonics(
                payload: validated.sphericalHarmonics,
                existingPointCount: splatBuffer.count,
                targetPointCapacity: splatBuffer.capacity,
                device: splatBuffer.device,
                maximumCoefficientCount: try maximumSphericalHarmonicCoefficientCount(),
                buffer: &coefficients,
                degree: &degree
            )
            sphericalHarmonicCoefficientBuffer = coefficients
            sphericalHarmonicDegree = degree
            splatBuffer.append(encoded)
            if let nextOrder {
                orderBuffer = nextOrder
            } else {
                orderBuffer.append(UInt32(newCount - 1))
            }
            sceneGeneration &+= 1
            lastScheduledSortCamera = nil
            publishedSortCamera = nil
        }
    }

    public func willRender(viewportCameras: [CameraDescriptor]) {
        let camera = Self.sortCamera(for: viewportCameras)
        cameraWorldPosition = camera.position
        cameraWorldForward = camera.forward
        resortIndicesIfCameraChanged(camera)
    }

    private static func sortCamera(for viewportCameras: [CameraDescriptor]) -> SortCamera {
        guard !viewportCameras.isEmpty else {
            return SortCamera(position: .zero, forward: .init(x: 0, y: 0, z: -1))
        }
        var positionSum = SIMD3<Float>.zero
        var forwardSum = SIMD3<Float>.zero
        for viewportCamera in viewportCameras {
            let inverseView = viewportCamera.viewMatrix.inverse
            positionSum += inverseView.columns.3.xyz
            forwardSum += (inverseView * SIMD4<Float>(x: 0, y: 0, z: -1, w: 0)).xyz
        }
        let count = Float(viewportCameras.count)
        let position = positionSum / count
        let forwardMean = forwardSum / count
        let forwardLengthSquared = forwardMean.lengthSquared
        let forward: SIMD3<Float>
        if forwardLengthSquared.isFinite && forwardLengthSquared > 1e-12 {
            forward = forwardMean / sqrt(forwardLengthSquared)
        } else {
            forward = .init(x: 0, y: 0, z: -1)
        }
        let finitePosition = position.x.isFinite && position.y.isFinite && position.z.isFinite
            ? position
            : .zero
        return SortCamera(position: finitePosition, forward: forward)
    }

    private func switchToNextDynamicBuffer() {
        uniformBufferIndex = (uniformBufferIndex + 1) % maxSimultaneousRenders
        uniformBufferOffset = UniformsArray.alignedSize * uniformBufferIndex
        uniforms = UnsafeMutableRawPointer(dynamicUniformBuffers.contents() + uniformBufferOffset).bindMemory(to: UniformsArray.self, capacity: 1)
    }

    private func updateUniforms(
        forViewportCameras viewportCameras: [CameraDescriptor],
        sphericalHarmonicDegree: SHDegree,
        needsInverseViewProjection: Bool
    ) {
        for (i, viewportCamera) in viewportCameras.prefix(maxViewCount).enumerated() {
            let inverseView = viewportCamera.viewMatrix.inverse
            let cameraPosition = inverseView.columns.3.xyz
            let inverseViewProjection = needsInverseViewProjection
                ? Self.finiteInverseViewProjection(inverseView * viewportCamera.projectionMatrix.inverse)
                : matrix_float4x4()
            let uniforms = Uniforms(projectionMatrix: viewportCamera.projectionMatrix,
                                    viewMatrix: viewportCamera.viewMatrix,
                                    cameraWorldPosition: MTLPackedFloat3Make(
                                        cameraPosition.x,
                                        cameraPosition.y,
                                        cameraPosition.z
                                    ),
                                    sphericalHarmonicDegree: sphericalHarmonicDegree.rawValue,
                                    screenSize: SIMD2(
                                        x: UInt32(clamping: viewportCamera.screenSize.x),
                                        y: UInt32(clamping: viewportCamera.screenSize.y)
                                    ),
                                    inverseViewProjectionMatrix: inverseViewProjection)
            self.uniforms.pointee.setUniforms(index: i, uniforms)
        }
    }

    private static func finiteInverseViewProjection(_ matrix: matrix_float4x4) -> matrix_float4x4 {
        let finiteLimit = SIMD4<Float>(repeating: .greatestFiniteMagnitude)
        let (x, y, z, w) = matrix.columns
        guard all(simd_abs(x) .<= finiteLimit), all(simd_abs(y) .<= finiteLimit),
              all(simd_abs(z) .<= finiteLimit), all(simd_abs(w) .<= finiteLimit) else {
            return matrix_float4x4()
        }
        return matrix
    }

    public func render(viewportCameras: [CameraDescriptor], to renderEncoder: MTLRenderCommandEncoder) {
        guard let capturedScene = captureRenderScene() else { return }
        render(
            viewportCameras: viewportCameras,
            capturedScene: capturedScene,
            to: renderEncoder
        )
    }

    func captureRenderScene() -> RenderSceneSnapshot? {
        withSortStateLock {
            guard splatBuffer.count != 0 else { return nil }
            renderedFrameCount &+= 1
            if let slot = sortScratch.orders.firstIndex(where: { $0?.buffer === orderBuffer.buffer }) {
                sortScratch.ordersLastDrawnInFrame[slot] = renderedFrameCount
            }
            return RenderSceneSnapshot(
                splatBuffer: splatBuffer.buffer,
                splatCount: splatBuffer.count,
                orderBuffer: orderBuffer.buffer,
                sphericalHarmonicCoefficientBuffer:
                    sphericalHarmonicCoefficientBuffer?.buffer
                    ?? emptySphericalHarmonicCoefficientBuffer.buffer,
                sphericalHarmonicDegree: sphericalHarmonicDegree
            )
        }
    }

    func render(
        viewportCameras: [CameraDescriptor],
        capturedScene: RenderSceneSnapshot,
        to renderEncoder: MTLRenderCommandEncoder
    ) {
        let activeCameras = viewportCameras.prefix(maxViewCount)
        guard !activeCameras.isEmpty,
              !activeCameras.allSatisfy({ $0.screenSize.x <= 0 || $0.screenSize.y <= 0 }) else {
            return
        }

        let mode = renderMode
        // Copied into the command stream, so settings need no slot in the uniform ring.
        var settings = RenderSettings(
            mode: mode,
            filter: filter,
            depthNear: depthNear,
            depthFar: depthFar,
            pointSize: pointSize
        )
        switchToNextDynamicBuffer()
        updateUniforms(
            forViewportCameras: viewportCameras,
            sphericalHarmonicDegree: capturedScene.sphericalHarmonicDegree,
            needsInverseViewProjection: settings.cropEnabled != 0 && settings.cropAnalyticClip != 0 && mode != .points
        )

        renderEncoder.pushDebugGroup("Draw Splat Model")
        switch mode {
        case .splat, .albedo, .depth:
            renderEncoder.setRenderPipelineState(pipelineState)
        case .ellipsoids:
            renderEncoder.setRenderPipelineState(ellipsoidPipelineState)
        case .points:
            renderEncoder.setRenderPipelineState(pointPipelineState)
        }

        renderEncoder.setDepthStencilState(depthState)

        renderEncoder.setVertexBuffer(dynamicUniformBuffers, offset: uniformBufferOffset, index: BufferIndex.uniforms.rawValue)
        renderEncoder.setFragmentBuffer(dynamicUniformBuffers, offset: uniformBufferOffset, index: BufferIndex.uniforms.rawValue)
        renderEncoder.setVertexBytes(
            &settings,
            length: MemoryLayout<RenderSettings>.stride,
            index: BufferIndex.renderSettings.rawValue
        )
        renderEncoder.setFragmentBytes(
            &settings,
            length: MemoryLayout<RenderSettings>.stride,
            index: BufferIndex.renderSettings.rawValue
        )
        renderEncoder.setVertexBuffer(
            capturedScene.splatBuffer,
            offset: 0,
            index: BufferIndex.splat.rawValue
        )
        renderEncoder.setFragmentBuffer(
            capturedScene.splatBuffer,
            offset: 0,
            index: BufferIndex.splat.rawValue
        )
        renderEncoder.setVertexBuffer(
            capturedScene.orderBuffer,
            offset: 0,
            index: BufferIndex.order.rawValue
        )
        renderEncoder.setVertexBuffer(
            capturedScene.sphericalHarmonicCoefficientBuffer,
            offset: 0,
            index: BufferIndex.sphericalHarmonic.rawValue
        )

        renderEncoder.drawPrimitives(type: .triangleStrip,
                                     vertexStart: 0,
                                     vertexCount: 4,
                                     instanceCount: capturedScene.splatCount)

        renderEncoder.popDebugGroup()
    }

    /// Re-sorts against the last camera shown, whether or not it changed.
    public func resortIndices() {
        resortIndicesOnCPU(camera: currentSortCamera, force: true)
    }

    /// Starts a fresh sort for the supplied cameras, including when the sort keys are unchanged.
    public func resortIndices(for viewportCameras: [CameraDescriptor]) {
        resortIndicesOnCPU(camera: Self.sortCamera(for: viewportCameras), force: true)
    }

    /// Retained spelling from when the renderer offered a second, vDSP-backed sort. There
    /// is one sorter now, so this and `resortIndices` are the same call.
    public func resortIndicesOnCPU() {
        resortIndices()
    }

    private var currentSortCamera: SortCamera {
        SortCamera(position: cameraWorldPosition, forward: cameraWorldForward)
    }

    private func resortIndicesIfCameraChanged(_ camera: SortCamera) {
        resortIndicesOnCPU(camera: camera, force: false)
    }

    private func resortIndicesOnCPU(camera: SortCamera, force: Bool) {
        guard let context = beginSort(camera: camera, force: force) else { return }
        launchSort(context)
    }

    /// Returns once the published order was sorted for `viewportCameras`, sorting for them
    /// if it was not. A `render` with the same cameras then composites in that order until
    /// another camera is sorted on this renderer. A sort already running is waited out
    /// rather than dropped, so this never races the interactive path for the sorter.
    public func prepareSortedOrder(for viewportCameras: [CameraDescriptor]) async throws {
        enum Step {
            case ready
            case wait(UInt64)
            case sort(SortContext, UInt64)
        }
        let camera = Self.sortCamera(for: viewportCameras)
        while true {
            try Task.checkCancellation()
            let step: Step = withSortStateLock {
                guard splatBuffer.count > 0 else { return .ready }
                let ticket = sortCompletionCount
                if sorting { return .wait(ticket) }
                if let publishedSortCamera, sortsIdentically(publishedSortCamera, camera) {
                    return .ready
                }
                return .sort(makeSortContextLocked(camera: camera), ticket)
            }
            switch step {
            case .ready:
                return
            case .wait(let ticket):
                _ = await sortCompletion(after: ticket)
            case .sort(let context, let ticket):
                launchSort(context)
                if let failure = await sortCompletion(after: ticket) {
                    throw failure
                }
            }
        }
    }

    private func sortCompletion(after ticket: UInt64) async -> SortFailure? {
        await withCheckedContinuation { (continuation: CheckedContinuation<SortFailure?, Never>) in
            let completed: SortFailure?? = withSortStateLock {
                guard sortCompletionCount == ticket else { return .some(lastSortCompletionFailure) }
                sortCompletionWaiters.append(continuation)
                return .none
            }
            if let completed {
                continuation.resume(returning: completed)
            }
        }
    }

    private func sortsIdentically(_ a: SortCamera, _ b: SortCamera) -> Bool {
        switch sortOrdering {
        case .euclideanCameraDistance: a.position == b.position
        case .cameraForwardDepth: a.forward == b.forward
        }
    }

    private func sortsNearlyIdentically(_ a: SortCamera, _ b: SortCamera) -> Bool {
        switch sortOrdering {
        case .euclideanCameraDistance:
            let scale = max(1, max(a.position.lengthSquared, b.position.lengthSquared))
            return (a.position - b.position).lengthSquared <= 1e-10 * scale
        case .cameraForwardDepth:
            return (a.forward - b.forward).lengthSquared <= 1e-8
        }
    }

    private func launchSort(_ context: SortContext) {
        onSortSnapshotCapturedForTesting?(context.splatBuffer)
        onSortStart?()

        Task(priority: .high) { [self, context] in
            // Swapped out rather than copied: a second reference to either array, even a
            // captured one, turns the first write into a full copy of it every sort.
            var packedKeys: [UInt64] = []
            var packedScratch: [UInt64] = []
            var sortHistograms: [Int] = []
            swap(&packedKeys, &context.scratch.keys)
            swap(&packedScratch, &context.scratch.values)
            swap(&sortHistograms, &context.scratch.histograms)
            if packedKeys.count != context.splatCount {
                packedKeys = [UInt64](repeating: 0, count: context.splatCount)
            }
            if packedScratch.count != context.splatCount {
                packedScratch = [UInt64](repeating: 0, count: context.splatCount)
            }
            let splatValues = sortSplatValues(for: context)
            let camera = context.camera
            let ordering = context.ordering
            // Always built in index order rather than reusing the previous frame's
            // permutation: the radix pass never inspects the index half of a key, so equal
            // depths keep the order they were built in, and a canonical starting order is
            // what makes the published sequence reproducible. Each key depends only on its
            // own splat, so the chunks fill in parallel without changing that.
            packedKeys.withUnsafeMutableBufferPointer { keys in
                guard let keysBase = keys.baseAddress else { return }
                SplatDepthRadixSort.forEachChunk(count: context.splatCount) { indices in
                    for index in indices {
                        let splatPosition = splatValues[index].position
                        let splatPositionUnpacked = SIMD3<Float>(splatPosition.x, splatPosition.y, splatPosition.z)
                        let depth: Float
                        switch ordering {
                        case .euclideanCameraDistance:
                            depth = (splatPositionUnpacked - camera.position).lengthSquared
                        case .cameraForwardDepth:
                            depth = dot(splatPositionUnpacked, camera.forward)
                        }
                        keysBase[index] = SplatDepthRadixSort.pack(key: depth, index: UInt32(index))
                    }
                }
            }

            packedKeys.withUnsafeMutableBufferPointer { keys in
                packedScratch.withUnsafeMutableBufferPointer { scratch in
                    guard let keysBase = keys.baseAddress, let scratchBase = scratch.baseAddress
                    else { return }
                    SplatDepthRadixSort.sort(
                        keysBase,
                        scratch: scratchBase,
                        count: context.splatCount,
                        histograms: &sortHistograms
                    )
                }
            }

            let sortedOrder = Result { () throws -> MetalBuffer<IndexType> in
                let order = try context.reusableOrder ?? makeOrderBuffer(
                    device: context.splatBuffer.device,
                    count: context.splatCount,
                    maximumCapacity: context.orderBufferCapacityLimit,
                    fill: { _ in }
                )
                // The radix sorts front to back; a back-to-front renderer reads the same
                // array from the other end.
                let destination = order.values
                let count = context.splatCount
                packedKeys.withUnsafeBufferPointer { sorted in
                    guard let sortedBase = sorted.baseAddress else { return }
                    SplatDepthRadixSort.forEachChunk(count: count) { positions in
                        if Constants.renderFrontToBack {
                            for position in positions {
                                destination[position] = SplatDepthRadixSort.index(of: sortedBase[position])
                            }
                        } else {
                            for position in positions {
                                destination[position] =
                                    SplatDepthRadixSort.index(of: sortedBase[count - 1 - position])
                            }
                        }
                    }
                }
                order.count = count
                return order
            }
            // Returned before the sorter is released, on both paths. Losing it to a failed
            // allocation would make the next sort reallocate 26 MB on a 1.6M-splat scene,
            // which is the worst moment to do it: the failure that got here was itself an
            // allocation failure.
            swap(&packedKeys, &context.scratch.keys)
            swap(&packedScratch, &context.scratch.values)
            swap(&sortHistograms, &context.scratch.histograms)
            switch sortedOrder {
            case .success(let order):
                finishSort(context, publishedOrder: order, failure: nil)
            case .failure(let error):
                finishSort(
                    context,
                    publishedOrder: nil,
                    failure: .orderBufferAllocationFailed(error.localizedDescription)
                )
            }
        }
    }

    private func beginSort(camera: SortCamera, force: Bool) -> SortContext? {
        withSortStateLock {
            guard !sorting else { return nil }
            guard splatBuffer.count > 0 else { return nil }
            if !force, let previous = lastScheduledSortCamera, sortsNearlyIdentically(previous, camera) {
                return nil
            }
            return makeSortContextLocked(camera: camera)
        }
    }

    /// Claims the sorter and its scratch. Call with the sort state lock held and no sort
    /// running.
    private func makeSortContextLocked(camera: SortCamera) -> SortContext {
        sorting = true
        lastScheduledSortCamera = camera
        scratchRelease?.cancel()
        scratchRelease = nil
        let order = claimOrderSlotLocked(count: splatBuffer.count)
        return SortContext(
            generation: sceneGeneration,
            camera: camera,
            ordering: sortOrdering,
            splatBuffer: splatBuffer.buffer,
            splatCount: splatBuffer.count,
            startedAt: Date(),
            orderBufferCapacityLimit: sortedOrderBufferCapacityLimit,
            scratch: sortScratch,
            orderSlot: order.slot,
            reusableOrder: order.buffer
        )
    }

    /// The next ring slot that is not the published order. Its buffer is offered for reuse
    /// only when every frame that drew it has finished: callers hold at most
    /// `maxSimultaneousRenders` frames in flight, so a frame that many captures back is done.
    /// Otherwise the sort allocates a fresh buffer and the old one lives on in the command
    /// buffers still reading it.
    private func claimOrderSlotLocked(count: Int) -> (slot: Int, buffer: MetalBuffer<IndexType>?) {
        let ring = sortScratch
        let size = maxSimultaneousRenders + 1
        if ring.orders.count != size {
            ring.orders = Array(repeating: nil, count: size)
            ring.ordersLastDrawnInFrame = Array(repeating: 0, count: size)
            ring.nextOrder = 0
        }
        var fallback: Int?
        var free: Int?
        for step in 0..<size {
            let slot = (ring.nextOrder + step) % size
            if let buffer = ring.orders[slot], buffer.buffer === orderBuffer.buffer { continue }
            if fallback == nil { fallback = slot }
            let drawn = ring.ordersLastDrawnInFrame[slot]
            if drawn == 0 || renderedFrameCount &- drawn >= UInt64(maxSimultaneousRenders) {
                free = slot
                break
            }
        }
        let slot = free ?? fallback ?? ring.nextOrder % size
        ring.nextOrder = (slot + 1) % size
        guard free != nil, let buffer = ring.orders[slot], buffer.count == count,
              sortedOrderBufferCapacityLimit.map({ max(1, count) <= $0 }) ?? true else {
            return (slot, nil)
        }
        return (slot, buffer)
    }

    /// Hands back the sorter's scratch arrays and the order buffers not on screen. The next
    /// sort allocates them again. Does nothing while a sort runs.
    public func releaseSortScratch() {
        withSortStateLock {
            guard !sorting else { return }
            scratchRelease?.cancel()
            scratchRelease = nil
            sortScratch.keys = []
            sortScratch.values = []
            sortScratch.histograms = []
            for slot in sortScratch.orders.indices
            where sortScratch.orders[slot]?.buffer !== orderBuffer.buffer {
                sortScratch.orders[slot] = nil
            }
        }
    }

    private func finishSort(
        _ context: SortContext,
        publishedOrder: MetalBuffer<IndexType>?,
        failure: SortFailure?
    ) {
        let release = DispatchWorkItem { [weak self] in
            self?.releaseSortScratch()
        }
        let (isCurrentGeneration, waiters) = withSortStateLock {
            let isCurrent = context.generation == sceneGeneration
            if isCurrent, let publishedOrder {
                orderBuffer = publishedOrder
                publishedSortCamera = context.camera
                if sortScratch.orders.indices.contains(context.orderSlot) {
                    sortScratch.orders[context.orderSlot] = publishedOrder
                }
            }
            sorting = false
            scratchRelease?.cancel()
            scratchRelease = release
            sortCompletionCount &+= 1
            lastSortCompletionFailure = isCurrent ? failure : nil
            let waiters = sortCompletionWaiters
            sortCompletionWaiters = []
            return (isCurrent, waiters)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + Constants.sortScratchIdleRelease,
            execute: release
        )

        if isCurrentGeneration, let failure {
            recordSortFailure(failure)
        } else if isCurrentGeneration, publishedOrder != nil {
            onSortSuccess?()
        }
        onSortComplete?(-context.startedAt.timeIntervalSinceNow)
        let completionFailure = isCurrentGeneration ? failure : nil
        for waiter in waiters {
            waiter.resume(returning: completionFailure)
        }
    }

    private func sortSplatValues(for context: SortContext) -> UnsafeMutablePointer<Splat> {
        onSortWorkerBufferBoundForTesting?(context.splatBuffer)
        return UnsafeMutableRawPointer(context.splatBuffer.contents())
            .bindMemory(to: Splat.self, capacity: context.splatCount)
    }

    /// `fill` receives the buffer's base pointer and must write exactly `count` indices.
    ///
    /// It takes the whole range rather than one index at a time because appending element by
    /// element reloads the buffer's `values` and `count` through a class reference on every
    /// iteration, and the optimizer cannot hoist either. On a 1.64M-splat scene that loop
    /// cost 27 ms of a 35 ms sort -- more than the sort itself -- against about one for the
    /// same bytes written through a local pointer.
    private func makeOrderBuffer(
        device: MTLDevice,
        count: Int,
        maximumCapacity: Int?,
        fill: (UnsafeMutablePointer<IndexType>) throws -> Void
    ) throws -> MetalBuffer<IndexType> {
        guard count <= Int(UInt32.max) else {
            throw SortFailure.orderBufferAllocationFailed("The scene contains too many splats to index.")
        }
        let buffer = try MetalBuffer<IndexType>(
            device: device,
            capacity: max(1, count),
            maximumCapacity: maximumCapacity
        )
        try fill(buffer.values)
        buffer.count = count
        return buffer
    }

    private func recordSortFailure(_ failure: SortFailure) {
        Self.log.error("Failed to update splat ordering: \(failure.localizedDescription)")
        onSortFailure?(failure)
    }

    private func withSortStateLock<T>(_ body: () throws -> T) rethrows -> T {
        sortStateLock.lock()
        defer { sortStateLock.unlock() }
        return try body()
    }

    private func publishScene(
        splats: MetalBuffer<Splat>,
        sphericalHarmonics: MetalBuffer<PackedHalf3>?,
        degree: SHDegree,
        order: MetalBuffer<IndexType>
    ) {
        withSortStateLock {
            splatBuffer = splats
            sphericalHarmonicCoefficientBuffer = sphericalHarmonics
            sphericalHarmonicDegree = degree
            orderBuffer = order
            sceneGeneration &+= 1
            lastScheduledSortCamera = nil
            publishedSortCamera = nil
        }
    }

    private static func geometricOrderCapacity(current: Int, minimum: Int, maximum: Int) -> Int {
        let limit = min(maximum, Int(UInt32.max))
        guard minimum <= limit else { return minimum }
        let doubled = current.multipliedReportingOverflow(by: 2)
        let grown = doubled.overflow ? limit : min(doubled.partialValue, limit)
        return max(minimum, grown)
    }

    private static func appendSphericalHarmonics(
        payload: SplatRenderSphericalHarmonics?,
        existingPointCount: Int,
        targetPointCapacity: Int,
        device: MTLDevice,
        maximumCoefficientCount: Int?,
        buffer: inout MetalBuffer<PackedHalf3>?,
        degree: inout SHDegree
    ) throws {
        if payload != nil, buffer == nil {
            guard existingPointCount == 0 else {
                throw SplatEncodingError.mixedColorEncodings
            }
            let capacity = try sphericalHarmonicCoefficientCount(for: targetPointCapacity)
            let newBuffer = try MetalBuffer<PackedHalf3>(
                device: device,
                capacity: max(1, capacity),
                maximumCapacity: maximumCoefficientCount
            )
            buffer = newBuffer
            degree = .sh3
        }

        guard let buffer else { return }
        let requiredCount = try sphericalHarmonicCoefficientCount(for: existingPointCount + 1)
        try buffer.ensureCapacity(requiredCount, geometricGrowth: true)
        if let payload {
            writeSphericalHarmonics(payload, to: buffer.values + buffer.count)
            buffer.count += SplatRenderSphericalHarmonics.coefficientCount
        } else {
            throw SplatEncodingError.mixedColorEncodings
        }
    }

    private static func writeSphericalHarmonics(
        _ payload: SplatRenderSphericalHarmonics,
        to destination: UnsafeMutablePointer<PackedHalf3>
    ) {
        for index in 0..<SplatRenderSphericalHarmonics.coefficientCount {
            let coefficient = payload[index]
            destination[index] = PackedHalf3(
                x: Float16(coefficient.x),
                y: Float16(coefficient.y),
                z: Float16(coefficient.z)
            )
        }
    }

    private static func validateColorEncoding(
        usesFullSphericalHarmonics: Bool,
        existingPointCount: Int,
        degree: SHDegree
    ) throws {
        guard existingPointCount > 0 else { return }
        guard usesFullSphericalHarmonics == (degree == .sh3) else {
            throw SplatEncodingError.mixedColorEncodings
        }
    }

    private func maximumSphericalHarmonicCoefficientCount() throws -> Int? {
        guard let maximumSplatCount else { return nil }
        return try Self.sphericalHarmonicCoefficientCount(for: maximumSplatCount)
    }

    private static func sphericalHarmonicCoefficientCount(for splatCount: Int) throws -> Int {
        let result = splatCount.multipliedReportingOverflow(by: SHDegree.payloadCount)
        guard !result.overflow else {
            throw SplatEncodingError.sphericalHarmonicCapacityOverflow
        }
        return result.partialValue
    }
}

extension SplatRenderer: SplatSceneReaderDelegate {
    public func didStartReading(withPointCount pointCount: UInt32) {
        _ = didStartReading(withPointCount: pointCount, additionalWorkingSetBytes: 0)
    }

    public func didStartReading(
        withPointCount pointCount: UInt32,
        additionalWorkingSetBytes: Int
    ) -> Bool {
        Self.log.info("Will read \(pointCount) points")
        guard let pendingSplatBuffer else {
            recordReadFailure(ReadError.callbackWithoutActiveRead)
            return false
        }
        do {
            let requiredBytes = try ViewerMemoryModel.requiredBytes(
                forPointCount: Int(pointCount),
                additionalWorkingSetBytes: additionalWorkingSetBytes
            )
            guard requiredBytes <= maximumRecoverableWorkingSetBytes else {
                throw ViewerMemoryAdmissionError.permanentCapacityExceeded(
                    pointCount: Int(pointCount),
                    requiredBytes: requiredBytes,
                    maximumRecoverableBytes: maximumRecoverableWorkingSetBytes
                )
            }
            if let maximumWorkingSetBytes {
                try ViewerMemoryModel.admit(
                    pointCount: Int(pointCount),
                    budgetBytes: maximumWorkingSetBytes,
                    additionalWorkingSetBytes: additionalWorkingSetBytes
                )
            }
            try pendingSplatBuffer.ensureCapacity(Int(pointCount))
            return true
        } catch {
            recordReadFailure(error)
            return false
        }
    }

    public func didRead(points: [SplatIO.SplatScenePoint]) {
        guard readFailure == nil else { return }
        guard let pendingSplatBuffer else {
            recordReadFailure(ReadError.callbackWithoutActiveRead)
            return
        }
        do {
            guard !points.isEmpty else { return }
            let existingCount = pendingSplatBuffer.count
            let targetCount = existingCount.addingReportingOverflow(points.count)
            guard !targetCount.overflow else {
                throw SplatEncodingError.sphericalHarmonicCapacityOverflow
            }
            try pendingSplatBuffer.ensureCapacity(targetCount.partialValue, geometricGrowth: true)
            let targetPointCapacity = pendingSplatBuffer.capacity
            let maxSHCount = try maximumSphericalHarmonicCoefficientCount()
            if let existingSHBuffer = pendingSphericalHarmonicCoefficientBuffer {
                let requiredSHCount = try Self.sphericalHarmonicCoefficientCount(for: targetCount.partialValue)
                try existingSHBuffer.ensureCapacity(requiredSHCount, geometricGrowth: true)
            }
            let splatDestination = pendingSplatBuffer.values + existingCount
            var shBuffer = pendingSphericalHarmonicCoefficientBuffer
            var shDegree = pendingSphericalHarmonicDegree
            var existingSHCount = shBuffer?.count ?? 0
            var shDestination = shBuffer.map { $0.values + existingSHCount }
            var addedCount = 0
            defer {
                pendingSplatBuffer.count = existingCount + addedCount
                if let shBuffer {
                    shBuffer.count = existingSHCount + addedCount * SHDegree.payloadCount
                }
                pendingSphericalHarmonicCoefficientBuffer = shBuffer
                pendingSphericalHarmonicDegree = shDegree
            }
            for point in points {
                let validated = try SplatRenderEncodingValidator.encode(point)
                let encoded = Splat(validated)
                try Self.validateColorEncoding(
                    usesFullSphericalHarmonics: validated.sphericalHarmonics != nil,
                    existingPointCount: existingCount + addedCount,
                    degree: shDegree
                )
                if let payload = validated.sphericalHarmonics {
                    if shBuffer == nil {
                        let capacity = try Self.sphericalHarmonicCoefficientCount(for: targetPointCapacity)
                        let newBuffer = try MetalBuffer<PackedHalf3>(
                            device: pendingSplatBuffer.device,
                            capacity: max(1, capacity),
                            maximumCapacity: maxSHCount
                        )
                        shBuffer = newBuffer
                        shDegree = .sh3
                        existingSHCount = 0
                        shDestination = newBuffer.values
                    }
                    if let destination = shDestination {
                        Self.writeSphericalHarmonics(payload, to: destination)
                        shDestination = destination + SHDegree.payloadCount
                    }
                } else if shBuffer != nil {
                    throw SplatEncodingError.mixedColorEncodings
                }
                splatDestination[addedCount] = encoded
                addedCount += 1
            }
        } catch {
            recordReadFailure(error)
        }
    }

    public func didFinishReading() {
        readFinished = true
        Self.log.info("Finished reading points")
    }

    public func didFailReading(withError error: Error?) {
        recordReadFailure(error ?? ReadError.failureWithoutError)
    }

    private func recordReadFailure(_ error: Error) {
        guard readFailure == nil else { return }
        readFailure = error
        readAbortState?.abort()
        Self.log.error("Failed to read points: \(error.localizedDescription)")
    }
}

extension SplatRenderer.Splat {
    init(_ encoding: SplatRenderEncoding) {
        let color = encoding.colorOpacity
        let covA = encoding.covarianceA
        let covB = encoding.covarianceB
        self.init(
            position: MTLPackedFloat3Make(
                encoding.position.x,
                encoding.position.y,
                encoding.position.z
            ),
            color: SplatRenderer.PackedRGBHalf4(
                r: Float16(color.x),
                g: Float16(color.y),
                b: Float16(color.z),
                a: Float16(color.w)
            ),
            covA: MTLPackedFloat3Make(covA.x, covA.y, covA.z),
            covB: MTLPackedFloat3Make(covB.x, covB.y, covB.z)
        )
    }
}

protocol MTLIndexTypeProvider {
    static var asMTLIndexType: MTLIndexType { get }
}

extension UInt32: MTLIndexTypeProvider {
    static var asMTLIndexType: MTLIndexType { .uint32 }
}
extension UInt16: MTLIndexTypeProvider {
    static var asMTLIndexType: MTLIndexType { .uint16 }
}

extension Array where Element == SIMD3<Float> {
    var mean: SIMD3<Float>? {
        guard !isEmpty else { return nil }
        return reduce(.zero, +) / Float(count)
    }
}

private extension SIMD3 where Scalar: BinaryFloatingPoint, Scalar.RawSignificand: FixedWidthInteger {
    var normalized: SIMD3<Scalar> {
        self / Scalar(sqrt(lengthSquared))
    }

    var lengthSquared: Scalar {
        x*x + y*y + z*z
    }

    func vector4(w: Scalar) -> SIMD4<Scalar> {
        SIMD4<Scalar>(x: x, y: y, z: z, w: w)
    }

    static func random(in range: Range<Scalar>) -> SIMD3<Scalar> {
        Self(x: Scalar.random(in: range), y: .random(in: range), z: .random(in: range))
    }
}

private extension SIMD4 where Scalar: BinaryFloatingPoint {
    var xyz: SIMD3<Scalar> {
        .init(x: x, y: y, z: z)
    }
}
