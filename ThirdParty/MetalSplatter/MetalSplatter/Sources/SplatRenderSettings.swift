import Foundation
import Metal
import simd

/// What a frame shows of each Gaussian. Every mode reads the same scene buffers, so
/// switching costs nothing beyond the next frame.
public enum SplatRenderMode: Sendable, Equatable, CaseIterable {
    /// Full spherical-harmonic colour with Gaussian falloff.
    case splat
    /// The view-independent DC colour, with the alpha and footprint of `splat`.
    case albedo
    /// Each Gaussian as an opaque 1-sigma ellipse in DC colour with a darker rim.
    case ellipsoids
    /// Camera-space depth between `depthNear` and `depthFar`, bright near and dark far,
    /// composited with Gaussian alpha into an expected-depth image.
    case depth
    /// An opaque square of `pointSize` pixels at each centre, in DC colour.
    case points

    var shaderValue: UInt32 {
        switch self {
        case .splat: 0
        case .albedo: 1
        case .ellipsoids: 2
        case .depth: 3
        case .points: 4
        }
    }
}

/// Display-time culling applied in every render mode. The loaded scene is never modified;
/// `SplatSelectionSource` evaluates the same rules on the CPU.
public struct SplatFilter: Sendable, Equatable {
    /// An oriented region in the scene's model space.
    public struct CropBox: Sendable, Equatable {
        /// What the box keeps, in its own axes.
        public enum Shape: UInt32, Sendable, Equatable, CaseIterable {
            case box = 0
            /// The ellipsoid inscribed in the box.
            case ellipsoid = 1
            /// The elliptic cylinder inscribed in the box, its axis along the box's Y.
            case cylinder = 2
        }

        public var isEnabled: Bool
        public var center: SIMD3<Float>
        public var halfExtents: SIMD3<Float>
        /// Box axes to model space.
        public var rotation: simd_quatf
        /// Alpha multiplier for splats outside the region while rendering. At 0 they are
        /// not drawn at all. A selection treats them as removed whatever this is.
        public var outsideAlphaScale: Float
        public var shape: Shape
        /// Width of the band outside the region over which alpha eases from 1 down to
        /// `outsideAlphaScale`, as a fraction of each half extent. 0 cuts hard.
        public var edgeSoftness: Float
        /// Judges each splat by how far it reaches toward the nearest surface: this
        /// many standard deviations of its spread along the surface's outward normal
        /// past its centre. A long splat lying along the edge stays; one pointing
        /// across it fades with its reach. 0 judges the centre.
        public var footprintSigmas: Float

        /// Integrate the Gaussian along each visible ray at a sharp boundary.
        public var analyticClipping: Bool = false

        public init(
            isEnabled: Bool = true,
            center: SIMD3<Float>,
            halfExtents: SIMD3<Float>,
            rotation: simd_quatf = simd_quatf(real: 1, imag: .zero),
            outsideAlphaScale: Float = 0,
            shape: Shape = .box,
            edgeSoftness: Float = 0,
            footprintSigmas: Float = 0,
            analyticClipping: Bool = false
        ) {
            self.isEnabled = isEnabled
            self.center = center
            self.halfExtents = halfExtents
            self.rotation = rotation
            self.outsideAlphaScale = outsideAlphaScale
            self.shape = shape
            self.edgeSoftness = edgeSoftness
            self.footprintSigmas = footprintSigmas
            self.analyticClipping = analyticClipping
        }

        public static let disabled = CropBox(
            isEnabled: false,
            center: .zero,
            halfExtents: SIMD3<Float>(repeating: 1)
        )
    }

    public var cropBox: CropBox
    /// Splats whose stored opacity is below this are removed. Stored opacity is the
    /// post-sigmoid alpha in [0, 1].
    public var minimumOpacity: Float
    /// Splats whose 3D covariance trace (xx + yy + zz, squared model units) is above this
    /// are removed.
    public var maximumCovarianceTrace: Float

    public init(
        cropBox: CropBox = .disabled,
        minimumOpacity: Float = 0,
        maximumCovarianceTrace: Float = .infinity
    ) {
        self.cropBox = cropBox
        self.minimumOpacity = minimumOpacity
        self.maximumCovarianceTrace = maximumCovarianceTrace
    }

    public static let none = SplatFilter()
}

/// The extent of a crop selection. At a sharp analytic edge, both extents
/// retain whole rows whose three-sigma bounds can intersect the region.
public enum SplatCropExtent: Sendable, Equatable {
    /// Everything the crop leaves visible: the region and its fading band.
    case visible
    /// Only splats inside the region itself, none from the band.
    case core
}

/// The filter in the exact form both the shader and the CPU evaluate.
struct ResolvedSplatFilter {
    /// Keeps a degenerate extent from dividing by zero; far below any scene's scale.
    static let minimumCropExtent: Float = 1e-12
    /// Above this the band would reach past any representable scene.
    static let maximumEdgeSoftness: Float = 1e6
    static let maximumFootprintSigmas: Float = 16

    var cropEnabled: Bool
    var cropRotation: simd_float3x3
    var cropCenter: SIMD3<Float>
    var cropHalfExtents: SIMD3<Float>
    var cropOutsideAlphaScale: Float
    var cropShape: SplatFilter.CropBox.Shape
    var cropEdgeSoftness: Float
    var cropFootprintSigmas: Float
    var cropAnalyticClip: Bool
    var minimumOpacity: Float
    var maximumCovarianceTrace: Float

    init(_ filter: SplatFilter) {
        let box = filter.cropBox
        let quaternionLength = simd_length(box.rotation.vector)
        let rotation = quaternionLength.isFinite && quaternionLength > 1e-8
            ? simd_float3x3(simd_quatf(vector: box.rotation.vector / quaternionLength))
            : matrix_identity_float3x3
        let geometryIsFinite = box.center.allFinite && box.halfExtents.allFinite
        cropEnabled = box.isEnabled && geometryIsFinite
        cropRotation = rotation.transpose
        cropCenter = geometryIsFinite ? box.center : .zero
        cropHalfExtents = geometryIsFinite ? simd_abs(box.halfExtents) : .zero
        cropOutsideAlphaScale = box.outsideAlphaScale.isNaN ? 0 : min(max(box.outsideAlphaScale, 0), 1)
        cropShape = box.shape
        cropEdgeSoftness = box.edgeSoftness.isNaN ? 0 : min(max(box.edgeSoftness, 0), Self.maximumEdgeSoftness)
        let sigmas = box.footprintSigmas.isNaN ? 0 : min(max(box.footprintSigmas, 0), Self.maximumFootprintSigmas)
        cropFootprintSigmas = sigmas
        cropAnalyticClip = box.analyticClipping && cropEdgeSoftness == 0
        minimumOpacity = filter.minimumOpacity.isNaN
            ? 0
            : min(max(filter.minimumOpacity, 0), .greatestFiniteMagnitude)
        // Finite stand-in for "no limit": the shader is compiled with fast math, which
        // may assume no comparison ever sees an infinity.
        let trace = filter.maximumCovarianceTrace
        maximumCovarianceTrace = trace.isNaN || trace >= .greatestFiniteMagnitude
            ? .greatestFiniteMagnitude
            : trace
    }

    /// The shader's `passesFilters`. Splats past the crop's band are removed whatever
    /// the outside alpha; `extent` decides about the band itself.
    @inline(__always)
    func keeps(_ splat: SplatRenderer.Splat, extent: SplatCropExtent = .visible) -> Bool {
        if Float(splat.color.a) < minimumOpacity {
            return false
        }
        let trace = Float(splat.covA.x) + Float(splat.covB.x) + Float(splat.covB.z)
        if trace > maximumCovarianceTrace {
            return false
        }
        if cropEnabled {
            let position = SIMD3<Float>(splat.position.x, splat.position.y, splat.position.z)
            let offset = position - cropCenter
            let local = cropRotation * offset
            let covariance = SplatCovariance(
                a: SIMD3<Float>(Float(splat.covA.x), Float(splat.covA.y), Float(splat.covA.z)),
                b: SIMD3<Float>(Float(splat.covB.x), Float(splat.covB.y), Float(splat.covB.z))
            )
            if cropAnalyticClip {
                // A PLY/SPZ row is indivisible. Keep possible contributors on both
                // sides of the surface for both selection extents. Ignore edit ghosts.
                return analyticLowerDistance(local, offset: offset, covariance: covariance) < 1
            }
            switch cropPlacement(local, covariance: covariance) {
            case .inside: break
            case .band: if extent == .core { return false }
            case .outside: return false
            }
        }
        return true
    }

    enum CropPlacement { case inside, band, outside }

    /// A splat's 3D covariance in model space: (xx, xy, xz) and (yy, yz, zz).
    struct SplatCovariance {
        var a: SIMD3<Float>
        var b: SIMD3<Float>

        /// The variance along the unit model-space direction `d`.
        @inline(__always)
        func variance(along d: SIMD3<Float>) -> Float {
            let row = SIMD3<Float>(
                a.x * d.x + a.y * d.y + a.z * d.z,
                a.y * d.x + b.x * d.y + b.y * d.z,
                a.z * d.x + b.y * d.y + b.z * d.z
            )
            return max(simd_dot(d, row), 0)
        }
    }

    /// Lower bound on the crop distance over the three-sigma ellipsoid. The
    /// closest corner of its crop-aligned bounding box bounds all three shapes,
    /// including a needle tangent to a curved side. Mirrors analyticBounds.
    private func analyticLowerDistance(_ local: SIMD3<Float>, offset: SIMD3<Float>, covariance: SplatCovariance) -> Float {
        let axes = cropRotation.transpose
        let h = simd_max(cropHalfExtents, SIMD3(repeating: Self.minimumCropExtent))
        let q = simd_abs(local) / h
        // Round the box outward even when off-diagonal products nearly cancel.
        let epsilon = 8 * Float.ulpOfOne
        let guardVariance = epsilon * max(0, covariance.a.x + covariance.b.x + covariance.b.z)
        func halfWidth(_ axis: SIMD3<Float>) -> Float {
            3 * (covariance.variance(along: axis) + guardVariance).squareRoot()
        }
        var p = SIMD3(halfWidth(axes[0]), halfWidth(axes[1]), halfWidth(axes[2])) / h
        let rotationError = simd_abs(cropRotation[0]) * abs(offset.x)
            + simd_abs(cropRotation[1]) * abs(offset.y) + simd_abs(cropRotation[2]) * abs(offset.z)
        p += epsilon * (q + p + 1 + rotationError / h)
        return shapeDistance(simd_max(q - p, .zero))
    }

    /// The original hard box: a component-wise test against the half extents.
    var isHardBox: Bool {
        cropShape == .box && cropEdgeSoftness <= 0 && cropFootprintSigmas <= 0
    }

    /// Where a box-local position falls. Mirrors `cropAlphaScale` in the shader.
    @inline(__always)
    func cropPlacement(_ local: SIMD3<Float>, covariance: SplatCovariance? = nil) -> CropPlacement {
        if isHardBox {
            return any(simd_abs(local) .> cropHalfExtents) ? .outside : .inside
        }
        let distance = cropFootprintDistance(local, covariance: covariance)
        if distance <= 1 { return .inside }
        guard cropEdgeSoftness > 0 else { return .outside }
        return (distance - 1) / cropEdgeSoftness >= 1 ? .outside : .band
    }

    /// The alpha multiplier the shader applies at a box-local position.
    func cropAlphaScale(_ local: SIMD3<Float>, covariance: SplatCovariance? = nil) -> Float {
        if isHardBox {
            return any(simd_abs(local) .> cropHalfExtents) ? cropOutsideAlphaScale : 1
        }
        let distance = cropFootprintDistance(local, covariance: covariance)
        if distance <= 1 { return 1 }
        let t = cropEdgeSoftness > 0 ? (distance - 1) / cropEdgeSoftness : 1
        if t >= 1 { return cropOutsideAlphaScale }
        let fade = t * t * (3 - 2 * t)
        return 1 + (cropOutsideAlphaScale - 1) * fade
    }

    /// `cropDistance` of the splat's far side: for each surface the shape is the
    /// most of, the centre's distance plus the splat's reach along that surface's
    /// outward normal, in the same half-extent units. Mirrors the shader.
    @inline(__always)
    func cropFootprintDistance(_ local: SIMD3<Float>, covariance: SplatCovariance?) -> Float {
        guard let covariance, cropFootprintSigmas > 0 else { return cropDistance(local) }
        let h = simd_max(cropHalfExtents, SIMD3(repeating: Self.minimumCropExtent))
        let q = simd_abs(local) / h
        // Model-space directions of the box's axes: rows of the model-to-box matrix.
        let axes = cropRotation.transpose
        func reach(_ boxDirection: SIMD3<Float>) -> Float {
            cropFootprintSigmas * covariance.variance(along: axes * boxDirection).squareRoot()
        }
        switch cropShape {
        case .box:
            return max(
                q.x + reach(SIMD3(1, 0, 0)) / h.x,
                max(q.y + reach(SIMD3(0, 1, 0)) / h.y, q.z + reach(SIMD3(0, 0, 1)) / h.z)
            )
        case .ellipsoid:
            let gradient = local / (h * h)
            let length = simd_length(gradient)
            guard length > Self.minimumCropExtent else { return cropDistance(local) }
            let radial = simd_length(q)
            // Moving along the normal changes the normalised radius by |gradient| / radial per unit.
            return radial + reach(gradient / length) * length / max(radial, Self.minimumCropExtent)
        case .cylinder:
            let flat = SIMD2(local.x / (h.x * h.x), local.z / (h.z * h.z))
            let flatLength = simd_length(flat)
            let radial = simd_length(SIMD2(q.x, q.z))
            let side = flatLength > Self.minimumCropExtent && radial > Self.minimumCropExtent
                ? radial + reach(SIMD3(flat.x, 0, flat.y) / flatLength) * flatLength / radial
                : radial + reach(SIMD3(1, 0, 0)) / h.x
            return max(side, q.y + reach(SIMD3(0, 1, 0)) / h.y)
        }
    }

    /// 1 on the region's surface, below 1 inside, scaled per axis by the half extents.
    @inline(__always)
    func cropDistance(_ local: SIMD3<Float>) -> Float {
        shapeDistance(simd_abs(local) / simd_max(cropHalfExtents, SIMD3(repeating: Self.minimumCropExtent)))
    }

    private func shapeDistance(_ q: SIMD3<Float>) -> Float {
        switch cropShape {
        case .box: return simd_reduce_max(q)
        case .ellipsoid: return simd_length(q)
        case .cylinder: return max(simd_length(SIMD2(q.x, q.z)), q.y)
        }
    }
}

extension SplatRenderer {
    // Keep in sync with Shaders.metal : RenderSettings
    struct RenderSettings {
        var cropRotation: simd_float3x3
        var cropCenter: SIMD3<Float>
        var cropHalfExtents: SIMD3<Float>
        var cropOutsideAlphaScale: Float
        var minimumOpacity: Float
        var maximumCovarianceTrace: Float
        var depthNear: Float
        var depthFar: Float
        var pointSize: Float
        var renderMode: UInt32
        var cropEnabled: UInt32
        var cropShape: UInt32
        var cropEdgeSoftness: Float
        var cropFootprintSigmas: Float
        var cropAnalyticClip: UInt32

        init(
            mode: SplatRenderMode,
            filter: SplatFilter,
            depthNear: Float,
            depthFar: Float,
            pointSize: Float
        ) {
            let resolved = ResolvedSplatFilter(filter)
            let rawNear = depthNear.isFinite ? depthNear : 0
            let near = min(rawNear, Float.greatestFiniteMagnitude.nextDown)
            let far: Float
            if depthFar.isFinite && depthFar > near && (depthFar - near).isFinite {
                far = depthFar
            } else {
                let step = max(1, abs(near) * 1e-6)
                let candidate = near + step
                far = candidate.isFinite && candidate > near && (candidate - near).isFinite
                    ? candidate
                    : near.nextUp
            }
            cropRotation = resolved.cropRotation
            cropCenter = resolved.cropCenter
            cropHalfExtents = resolved.cropHalfExtents
            cropOutsideAlphaScale = resolved.cropOutsideAlphaScale
            minimumOpacity = resolved.minimumOpacity
            maximumCovarianceTrace = resolved.maximumCovarianceTrace
            self.depthNear = near
            self.depthFar = far
            self.pointSize = pointSize.isFinite ? max(pointSize, 0) : 2.5
            renderMode = mode.shaderValue
            cropEnabled = resolved.cropEnabled ? 1 : 0
            cropShape = resolved.cropShape.rawValue
            cropEdgeSoftness = resolved.cropEdgeSoftness
            cropFootprintSigmas = resolved.cropFootprintSigmas
            cropAnalyticClip = resolved.cropAnalyticClip ? 1 : 0
        }
    }
}

/// Which splat rows survive a filter, as a bitmap over the rows of the file that was read.
public struct SplatSelection: Sendable, Equatable {
    /// Rows in the scene.
    public let totalCount: Int
    /// Rows that survive.
    public let count: Int
    let words: [UInt64]

    public func contains(_ row: Int) -> Bool {
        guard row >= 0, row < totalCount else { return false }
        return words[row >> 6] & (1 << UInt64(row & 63)) != 0
    }

    /// Surviving rows in ascending order.
    public func sortedIndices() -> [UInt32] {
        var indices: [UInt32] = []
        indices.reserveCapacity(count)
        for (wordIndex, word) in words.enumerated() {
            var remaining = word
            while remaining != 0 {
                let bit = remaining.trailingZeroBitCount
                indices.append(UInt32(wordIndex << 6 + bit))
                remaining &= remaining - 1
            }
        }
        return indices
    }
}

/// A fixed snapshot of a published scene for CPU-side filtering, safe to use from any
/// thread while the renderer keeps drawing. Splat `i` is row `i` of the file that was
/// read. A later load does not affect a snapshot already taken.
public struct SplatSelectionSource: @unchecked Sendable {
    private let buffer: MTLBuffer?
    public let splatCount: Int

    init(buffer: MTLBuffer?, splatCount: Int) {
        self.buffer = buffer
        self.splatCount = splatCount
    }

    /// The storage this snapshot reads. Renderers that adopt one scene read the same
    /// storage, so it identifies the scene for per-scene caches. Nil for an empty scene.
    public var sceneStorage: AnyObject? { buffer.map { $0 as AnyObject } }

    /// How many cores a scan uses unless told otherwise.
    public static var defaultMaximumWorkers: Int {
        max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
    }

    /// How many splats `filter` keeps. Runs off the caller's executor, split across up to
    /// `maximumWorkers` cores, and honours cancellation.
    public func survivorCount(
        for filter: SplatFilter,
        cropExtent: SplatCropExtent = .visible,
        maximumWorkers: Int = SplatSelectionSource.defaultMaximumWorkers
    ) async throws -> Int {
        let cancellation = ScanCancellation()
        return try await withTaskCancellationHandler {
            try scan(filter, cropExtent: cropExtent, recordingInto: nil, maximumWorkers: maximumWorkers, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// The rows `filter` keeps. Runs off the caller's executor and honours cancellation.
    public func survivors(
        for filter: SplatFilter,
        cropExtent: SplatCropExtent = .visible
    ) async throws -> SplatSelection {
        let cancellation = ScanCancellation()
        return try await withTaskCancellationHandler {
            var words = [UInt64](repeating: 0, count: (splatCount + 63) / 64)
            let count = try words.withUnsafeMutableBufferPointer {
                try scan(
                    filter,
                    cropExtent: cropExtent,
                    recordingInto: $0,
                    maximumWorkers: Self.defaultMaximumWorkers,
                    cancellation: cancellation
                )
            }
            return SplatSelection(totalCount: splatCount, count: count, words: words)
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Covariance traces (xx + yy + zz) at each of `fractions`, by the same sum the
    /// filter compares against `maximumCovarianceTrace`: the value at fraction `f` is
    /// the smallest trace that at least `f` of the splats do not exceed. Runs off the
    /// caller's executor and honours cancellation.
    public func covarianceTraceQuantiles(at fractions: [Float]) async throws -> [Float] {
        guard let buffer, splatCount > 0 else { return fractions.map { _ in 0 } }
        let splats = UnsafeRawPointer(buffer.contents())
            .bindMemory(to: SplatRenderer.Splat.self, capacity: splatCount)
        let count = splatCount
        let ranks = fractions.map { fraction in
            let clamped = fraction.isNaN ? 1 : min(max(fraction, 0), 1)
            let rank = Int((Double(clamped) * Double(count)).rounded(.up)) - 1
            return min(max(rank, 0), count - 1)
        }
        guard let lowestRank = ranks.min() else { return [] }
        var traces = [Float](repeating: 0, count: count)
        let chunk = 1 << 16
        var start = 0
        while start < count {
            try Task.checkCancellation()
            let end = min(start + chunk, count)
            for row in start..<end {
                let splat = splats[row]
                let trace = Float(splat.covA.x) + Float(splat.covB.x) + Float(splat.covB.z)
                traces[row] = trace.isNaN ? .greatestFiniteMagnitude : trace
            }
            start = end
        }
        try Task.checkCancellation()
        // Only ranks from the lowest requested one up are read, so put that rank in place
        // and sort just the rows above it. Every read value matches a full sort.
        traces.withUnsafeMutableBufferPointer { traces in
            Self.select(rank: lowestRank, in: traces)
            var tail = UnsafeMutableBufferPointer(rebasing: traces[lowestRank...])
            tail.sort()
        }
        try Task.checkCancellation()
        return ranks.map { traces[$0] }
    }

    /// Moves the `rank`-th smallest value to `rank`, with nothing larger before it and
    /// nothing smaller after it. Three-way partitions keep runs of equal values linear.
    private static func select(rank: Int, in values: UnsafeMutableBufferPointer<Float>) {
        var low = 0
        var high = values.count - 1
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        while low < high {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let pivot = values[low + Int((seed >> 33) % UInt64(high - low + 1))]
            var less = low
            var index = low
            var greater = high
            while index <= greater {
                let value = values[index]
                if value < pivot {
                    values.swapAt(less, index)
                    less += 1
                    index += 1
                } else if value > pivot {
                    values.swapAt(index, greater)
                    greater -= 1
                } else {
                    index += 1
                }
            }
            if rank < less {
                high = less - 1
            } else if rank > greater {
                low = greater + 1
            } else {
                return
            }
        }
    }

    private func scan(
        _ filter: SplatFilter,
        cropExtent: SplatCropExtent,
        recordingInto words: UnsafeMutableBufferPointer<UInt64>?,
        maximumWorkers: Int,
        cancellation: ScanCancellation
    ) throws -> Int {
        guard let buffer, splatCount > 0 else { return 0 }
        if cancellation.isCancelled { throw CancellationError() }
        let resolved = ResolvedSplatFilter(filter)
        let splats = UnsafeRawPointer(buffer.contents())
            .bindMemory(to: SplatRenderer.Splat.self, capacity: splatCount)
        let total = splatCount
        // Each worker takes whole 64K-row chunks, so ranges start on a multiple of 64 rows
        // and no two workers ever touch the same word of `words`.
        let chunk = 1 << 16
        let chunks = (total + chunk - 1) / chunk
        let workers = max(1, min(maximumWorkers, chunks))
        let chunksPerWorker = (chunks + workers - 1) / workers
        var counts = [Int](repeating: 0, count: workers)
        counts.withUnsafeMutableBufferPointer { counts in
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                var count = 0
                var start = worker * chunksPerWorker * chunk
                let stop = min(total, (worker + 1) * chunksPerWorker * chunk)
                while start < stop, !cancellation.isCancelled {
                    let end = min(start + chunk, stop)
                    for row in start..<end where resolved.keeps(splats[row], extent: cropExtent) {
                        count += 1
                        words?[row >> 6] |= 1 << UInt64(row & 63)
                    }
                    start = end
                }
                counts[worker] = count
            }
        }
        if cancellation.isCancelled { throw CancellationError() }
        return counts.reduce(0, +)
    }
}

/// Set from a task's cancellation handler and read by the workers of a scan.
final class ScanCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// A splat near a ray: how far along the ray its centre lies, and its stored opacity.
public struct SplatRayHit: Sendable, Equatable {
    public var depth: Float
    public var opacity: Float

    public init(depth: Float, opacity: Float) {
        self.depth = depth
        self.opacity = opacity
    }
}

extension SplatSelectionSource {
    /// The splats `filter` keeps whose centres lie in the cone of half-angle
    /// `atan(coneTangent)` around the ray, further along it than `minimumDepth` and at
    /// least `minimumOpacity` opaque, in no particular order. `direction` must be unit
    /// length. The scan is split across cores.
    public func hits(
        alongRayFrom origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        coneTangent: Float,
        minimumDepth: Float = 0,
        minimumOpacity: Float,
        filter: SplatFilter = .none
    ) throws -> [SplatRayHit] {
        guard let buffer, splatCount > 0, coneTangent.isFinite, coneTangent > 0,
              minimumDepth.isFinite, minimumOpacity.isFinite,
              origin.allFinite, direction.allFinite else { return [] }
        try Task.checkCancellation()
        let resolved = ResolvedSplatFilter(filter)
        let filters = resolved.minimumOpacity > 0 || resolved.cropEnabled
            || resolved.maximumCovarianceTrace < .greatestFiniteMagnitude
        let splats = UnsafeRawPointer(buffer.contents())
            .bindMemory(to: SplatRenderer.Splat.self, capacity: splatCount)
        let count = splatCount
        let tangentSquared = coneTangent * coneTangent
        let near = max(minimumDepth, 0)
        let chunk = 1 << 15
        let chunks = (count + chunk - 1) / chunk
        let cancellation = ScanCancellation()
        var parts = [[SplatRayHit]](repeating: [], count: chunks)
        parts.withUnsafeMutableBufferPointer { parts in
            DispatchQueue.concurrentPerform(iterations: chunks) { index in
                if cancellation.isCancelled { return }
                if Task.isCancelled {
                    cancellation.cancel()
                    return
                }
                var found: [SplatRayHit] = []
                let end = min(count, (index + 1) * chunk)
                for row in (index * chunk)..<end {
                    let position = splats[row].position
                    let vx = position.x - origin.x
                    let vy = position.y - origin.y
                    let vz = position.z - origin.z
                    let t = vx * direction.x + vy * direction.y + vz * direction.z
                    guard t > near else { continue }
                    let offAxis = vx * vx + vy * vy + vz * vz - t * t
                    guard offAxis <= tangentSquared * t * t else { continue }
                    let splat = splats[row]
                    let opacity = Float(splat.color.a)
                    guard opacity >= minimumOpacity, !filters || resolved.keeps(splat) else { continue }
                    found.append(SplatRayHit(depth: t, opacity: opacity))
                }
                parts[index] = found
            }
        }
        if cancellation.isCancelled { throw CancellationError() }
        try Task.checkCancellation()
        return parts.flatMap { $0 }
    }
}

private extension SIMD3 where Scalar == Float {
    var allFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
}
