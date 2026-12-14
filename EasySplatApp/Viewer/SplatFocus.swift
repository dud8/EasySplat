import EasySplatCore
import Foundation
import MetalSplatter
import simd

enum SplatCaptureGeometry: Equatable, Sendable {
    case inwardOrbit(center: SIMD3<Float>, radius: Float, up: SIMD3<Float>)
    case outward

    var isInwardOrbit: Bool {
        if case .inwardOrbit = self { return true }
        return false
    }
}

struct SplatCaptureClassification: Equatable, Sendable {
    var geometry: SplatCaptureGeometry
    var cameraCount: Int
    var convergence: SIMD3<Float>?
    var aimedFraction: Float = 0
    var azimuthCoverageDegrees: Float = 0
    var centroidOffsetRatio: Float = .infinity
    var medianDistance: Float = 0
    var isRequested = false
}

enum SplatCaptureClassifier {
    static let minimumCameraCount = 5
    static let maximumAxisMissRatio: Float = 0.25
    static let minimumAimedFraction: Float = 0.7
    static let minimumAzimuthCoverageDegrees: Float = 120
    static let maximumCentroidOffsetRatio: Float = 1
    static let minimumHorizontalShare: Float = 0.05

    struct Camera: Equatable, Sendable {
        var position: SIMD3<Float>
        var forward: SIMD3<Float>
    }

    static func classify(
        _ snapshot: SparseSceneSnapshot,
        up: SIMD3<Float>,
        requestedPath: CapturePath = .automatic
    ) -> SplatCaptureClassification {
        classify(
            cameras: snapshot.cameras.map { Camera(position: $0.position, forward: $0.forward) },
            up: up,
            requestedPath: requestedPath
        )
    }

    static func classify(
        cameras: [Camera],
        up: SIMD3<Float>,
        requestedPath: CapturePath = .automatic
    ) -> SplatCaptureClassification {
        let usable = cameras.filter {
            isFinite($0.position) && isFinite($0.forward) && simd_length_squared($0.forward) > 1e-12
        }.map { Camera(position: $0.position, forward: simd_normalize($0.forward)) }
        var result = SplatCaptureClassification(geometry: .outward, cameraCount: usable.count)
        let upLength = simd_length(up)
        guard upLength.isFinite, upLength > 1e-6 else { return result }
        let up = up / upLength
        switch requestedPath {
        case .walkthrough, .largeArea:
            result.isRequested = true
            return result
        case .automatic, .orbit:
            break
        }
        let isRequestedOrbit = requestedPath == .orbit
        guard usable.count >= (isRequestedOrbit ? ViewerCaptureOpening.minimumCameraCount : minimumCameraCount),
              var point = ViewerCaptureOpening.convergencePoint(
                origins: usable.map(\.position),
                directions: usable.map(\.forward)
              ) else { return result }

        var aimed = usable.filter { isAimed($0, at: point) }
        if aimed.count >= ViewerCaptureOpening.minimumCameraCount, aimed.count < usable.count,
           let refit = ViewerCaptureOpening.convergencePoint(
            origins: aimed.map(\.position),
            directions: aimed.map(\.forward)
           ) {
            point = refit
            aimed = usable.filter { isAimed($0, at: point) }
        }
        let distances = aimed.map { simd_distance($0.position, point) }.sorted()
        result.convergence = point
        result.aimedFraction = Float(aimed.count) / Float(usable.count)
        result.azimuthCoverageDegrees = azimuthCoverage(of: aimed.map(\.position), around: point, up: up)
        if !distances.isEmpty {
            let median = distances[distances.count / 2]
            let centroid = aimed.map(\.position).reduce(.zero, +) / Float(aimed.count)
            result.medianDistance = median
            result.centroidOffsetRatio = median > 0 ? simd_distance(centroid, point) / median : .infinity
        }
        let measuredOrbit = result.aimedFraction >= minimumAimedFraction
            && result.azimuthCoverageDegrees >= minimumAzimuthCoverageDegrees
            && result.centroidOffsetRatio <= maximumCentroidOffsetRatio
        if isRequestedOrbit {
            result.isRequested = true
            if result.medianDistance <= 0 {
                let all = usable.map { simd_distance($0.position, point) }.sorted()
                result.medianDistance = all[all.count / 2]
            }
        }
        guard (measuredOrbit || isRequestedOrbit), result.medianDistance > 0 else { return result }
        result.geometry = .inwardOrbit(center: point, radius: result.medianDistance, up: up)
        return result
    }

    static func isAimed(_ camera: Camera, at point: SIMD3<Float>) -> Bool {
        let offset = point - camera.position
        let along = simd_dot(offset, camera.forward)
        guard along > 0 else { return false }
        let distance = simd_length(offset)
        let miss = simd_length(offset - along * camera.forward)
        return miss <= maximumAxisMissRatio * distance
    }

    static func azimuthCoverage(of positions: [SIMD3<Float>], around point: SIMD3<Float>, up: SIMD3<Float>) -> Float {
        let (e1, e2) = basis(perpendicularTo: up)
        var angles: [Float] = []
        for position in positions {
            let offset = position - point
            let horizontal = offset - simd_dot(offset, up) * up
            guard simd_length(horizontal) > minimumHorizontalShare * simd_length(offset) else { continue }
            angles.append(atan2(simd_dot(horizontal, e2), simd_dot(horizontal, e1)))
        }
        guard angles.count >= 2 else { return 0 }
        angles.sort()
        var widestGap = angles[0] + 2 * .pi - angles[angles.count - 1]
        for index in 1..<angles.count {
            widestGap = max(widestGap, angles[index] - angles[index - 1])
        }
        return (2 * .pi - widestGap) * 180 / .pi
    }

    static func basis(perpendicularTo up: SIMD3<Float>) -> (SIMD3<Float>, SIMD3<Float>) {
        let seed: SIMD3<Float> = abs(up.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 0, 1)
        let e1 = simd_normalize(seed - simd_dot(seed, up) * up)
        return (e1, simd_cross(up, e1))
    }

    private static func isFinite(_ v: SIMD3<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }
}

struct SplatFocusBounds: Equatable, Sendable {
    static let defaultEdgeSoftness: Float = 0.15

    var shape: SplatFilter.CropBox.Shape
    var center: SIMD3<Float>
    var halfExtents: SIMD3<Float>
    var rotation: simd_quatf
    var edgeSoftness: Float
    var footprintSigmas: Float = Self.defaultFootprintSigmas
    static let defaultFootprintSigmas: Float = 3

    init(
        shape: SplatFilter.CropBox.Shape = .cylinder,
        center: SIMD3<Float>,
        halfExtents: SIMD3<Float>,
        rotation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
        edgeSoftness: Float = Self.defaultEdgeSoftness
    ) {
        self.shape = shape
        self.center = center
        self.halfExtents = halfExtents
        self.rotation = rotation
        self.edgeSoftness = edgeSoftness
    }

    init(
        cylinderAround axisPoint: SIMD3<Float>,
        up: SIMD3<Float>,
        radius: Float,
        bottom: Float,
        top: Float,
        edgeSoftness: Float = Self.defaultEdgeSoftness
    ) {
        let upLength = simd_length(up)
        let unitUp = upLength.isFinite && upLength > 1e-6 ? up / upLength : SIMD3<Float>(0, 1, 0)
        self.init(
            shape: .cylinder,
            center: axisPoint + unitUp * ((bottom + top) / 2),
            halfExtents: SIMD3(radius, (top - bottom) / 2, radius),
            rotation: SplatCropEditing.baseRotation(forUp: unitUp),
            edgeSoftness: edgeSoftness
        )
    }

    init?(region: ViewerFocusRegion) {
        guard region.isValid else { return nil }
        let shape: SplatFilter.CropBox.Shape = switch region.shape {
        case .box: .box
        case .ellipsoid: .ellipsoid
        case .cylinder: .cylinder
        }
        self.init(
            shape: shape,
            center: SIMD3<Float>(region.center),
            halfExtents: SIMD3<Float>(region.halfExtents),
            rotation: simd_normalize(simd_quatf(vector: SIMD4<Float>(region.rotation))),
            edgeSoftness: Float(region.edgeSoftness)
        )
        guard isUsable else { return nil }
    }

    var region: ViewerFocusRegion {
        let shape: ViewerFocusRegion.Shape = switch self.shape {
        case .box: .box
        case .ellipsoid: .ellipsoid
        case .cylinder: .cylinder
        }
        return ViewerFocusRegion(
            shape: shape,
            center: SIMD3<Double>(center),
            halfExtents: SIMD3<Double>(halfExtents),
            rotation: SIMD4<Double>(rotation.vector),
            edgeSoftness: Double(edgeSoftness)
        )
    }

    var isUsable: Bool {
        let q = rotation.vector
        let values = [center.x, center.y, center.z, halfExtents.x, halfExtents.y, halfExtents.z, edgeSoftness, q.x, q.y, q.z, q.w]
        return values.allSatisfy(\.isFinite)
            && simd_length_squared(q) > 1e-12
            && halfExtents.x > 0 && halfExtents.y > 0 && halfExtents.z > 0
            && edgeSoftness >= 0
    }

    var cropBox: SplatFilter.CropBox {
        SplatFilter.CropBox(
            center: center,
            halfExtents: halfExtents,
            rotation: rotation,
            outsideAlphaScale: 0,
            shape: shape,
            edgeSoftness: edgeSoftness,
            footprintSigmas: footprintSigmas,
            analyticClipping: edgeSoftness <= 0
        )
    }

    var framingSphere: ViewerSceneBounds {
        let radius: Float = switch shape {
        case .box: simd_length(halfExtents)
        case .ellipsoid: simd_reduce_max(halfExtents)
        case .cylinder: simd_length(SIMD2(max(halfExtents.x, halfExtents.z), halfExtents.y))
        }
        return ViewerSceneBounds(center: center, radius: radius)
    }

    func contains(_ point: SIMD3<Float>) -> Bool {
        let local = rotation.inverse.act(point - center)
        let q = simd_abs(local) / simd_max(halfExtents, SIMD3(repeating: 1e-12))
        return switch shape {
        case .box: simd_reduce_max(q) <= 1
        case .ellipsoid: simd_length(q) <= 1
        case .cylinder: max(simd_length(SIMD2(q.x, q.z)), q.y) <= 1
        }
    }
}

enum SplatFocusBoundsEstimator {
    static let margin: Float = 1.15
    static let candidateReach: Float = 0.75
    static let maximumRadiusShare: Float = 0.8
    static let minimumObservingCameras = 3
    static let minimumPointCount = 20
    static let minimumSurfaceShare: Float = 0.25
    static let minimumSubjectShare: Float = 0.5
    static let maximumObservingCameras = 500

    struct ProjectingCamera: Sendable {
        var worldToCamera: simd_float3x3
        var position: SIMD3<Float>
        var focal: SIMD2<Float>
        var principal: SIMD2<Float>
        var size: SIMD2<Float>

        init(_ view: SparseSceneSnapshot.View) {
            let k = view.intrinsics
            worldToCamera = simd_float3x3(view.orientation.inverse)
            position = view.position
            focal = SIMD2(Float(k.fx), Float(k.fy))
            principal = SIMD2(Float(k.cx), Float(k.cy))
            size = SIMD2(Float(k.width), Float(k.height))
        }
    }

    /// Every camera, or an even spread of `maximumObservingCameras` of them with the
    /// observation threshold scaled down to match.
    static func observingCameras(_ cameras: [SparseSceneSnapshot.View]) -> (cameras: [ProjectingCamera], minimum: Int) {
        let count = cameras.count
        guard count > maximumObservingCameras else {
            return (cameras.map(ProjectingCamera.init), minimumObservingCameras)
        }
        let sampled = (0..<maximumObservingCameras).map { ProjectingCamera(cameras[$0 * count / maximumObservingCameras]) }
        let scaled = (Float(minimumObservingCameras) * Float(maximumObservingCameras) / Float(count)).rounded(.up)
        return (sampled, max(1, Int(scaled)))
    }

    static func bounds(
        snapshot: SparseSceneSnapshot,
        classification: SplatCaptureClassification
    ) -> SplatFocusBounds? {
        guard case let .inwardOrbit(center, orbitRadius, up) = classification.geometry else { return nil }
        let cameras = snapshot.cameras
        guard !cameras.isEmpty, orbitRadius > 0 else { return nil }
        let subjectRadius = convergenceSphereRadius(cameras: cameras, center: center, fallback: orbitRadius)
        let cameraReach = horizontalCameraDistance(cameras: cameras, center: center, up: up) ?? orbitRadius
        let maximumRadius = max(maximumRadiusShare * cameraReach, subjectRadius)
        let observers = observingCameras(cameras)

        var heights: [Float] = []
        var radii: [Float] = []
        for position in snapshot.pointPositions {
            let offset = position - center
            guard offset.x.isFinite, offset.y.isFinite, offset.z.isFinite,
                  simd_length(offset) <= candidateReach * orbitRadius,
                  observingCameraCount(position, cameras: observers.cameras, minimum: observers.minimum)
                    >= observers.minimum else { continue }
            let height = simd_dot(offset, up)
            heights.append(height)
            radii.append(simd_length(offset - height * up))
        }

        let coreRadius = margin * subjectRadius
        let core = zip(heights, radii).filter { $0.1 <= coreRadius }.map { $0.0 }
        guard core.count >= minimumPointCount else {
            return SplatFocusBounds(
                cylinderAround: center, up: up, radius: min(coreRadius, maximumRadius),
                bottom: -coreRadius, top: coreRadius
            )
        }
        let sorted = core.sorted()
        let step = subjectRadius / 20
        let bottom = (supportSurface(heights: sorted, binWidth: step).map { $0 - 2 * step }
            ?? quantile(sorted, 0.02) - 2 * step)
        let top = max(quantile(sorted, 0.995) + 3 * step, coreRadius)

        let raised = zip(heights, radii).filter { $0.0 > bottom + 4 * step && $0.1 <= 1.5 * subjectRadius }.map { $0.1 }
        let raisedReach = raised.count >= minimumPointCount ? margin * quantile(raised.sorted(), 0.95) : 0
        let radius = raisedReach > 0
            ? min(max(raisedReach, minimumSubjectShare * coreRadius), maximumRadius)
            : min(coreRadius, maximumRadius)
        guard top > bottom else { return nil }
        return SplatFocusBounds(cylinderAround: center, up: up, radius: radius, bottom: bottom, top: top)
    }

    static func convergenceSphereRadius(
        cameras: [SparseSceneSnapshot.View],
        center: SIMD3<Float>,
        fallback: Float
    ) -> Float {
        let radii = cameras.compactMap { camera -> Float? in
            let intrinsics = camera.intrinsics
            guard intrinsics.width > 0, intrinsics.height > 0, intrinsics.fx > 0, intrinsics.fy > 0 else { return nil }
            let shortSide = intrinsics.width < intrinsics.height
                ? 2 * atan(Double(intrinsics.width) / (2 * intrinsics.fx))
                : intrinsics.verticalFOVRadians
            let radius = simd_distance(camera.position, center) * Float(sin(shortSide / 2)) / ViewerCameraState.fitMargin
            return radius.isFinite && radius > 0 ? radius : nil
        }.sorted()
        guard !radii.isEmpty else { return fallback / 3 }
        return radii[radii.count / 2]
    }

    static func horizontalCameraDistance(
        cameras: [SparseSceneSnapshot.View],
        center: SIMD3<Float>,
        up: SIMD3<Float>
    ) -> Float? {
        let distances = cameras.map { camera -> Float in
            let offset = camera.position - center
            return simd_length(offset - simd_dot(offset, up) * up)
        }.filter { $0.isFinite && $0 > 0 }.sorted()
        return distances.isEmpty ? nil : distances[distances.count / 2]
    }

    /// Counts cameras whose picture holds `point`, stopping once `minimum` is reached.
    static func observingCameraCount(_ point: SIMD3<Float>, cameras: [ProjectingCamera], minimum: Int) -> Int {
        var count = 0
        for camera in cameras {
            let local = camera.worldToCamera * (point - camera.position)
            guard local.z > 1e-6 else { continue }
            let pixel = camera.focal * (SIMD2(local.x, local.y) / local.z) + camera.principal
            if pixel.x >= 0, pixel.y >= 0, pixel.x <= camera.size.x, pixel.y <= camera.size.y {
                count += 1
                if count >= minimum { return count }
            }
        }
        return count
    }

    static func supportSurface(heights: [Float], binWidth: Float) -> Float? {
        guard heights.count >= minimumPointCount, binWidth > 0,
              let low = heights.first, let high = heights.last, high > low else { return nil }
        let middle = quantile(heights, 0.5)
        var best: (count: Int, height: Float)?
        var start = 0
        for end in heights.indices {
            while heights[end] - heights[start] > 2 * binWidth { start += 1 }
            let count = end - start + 1
            let height = (heights[start] + heights[end]) / 2
            guard height <= middle else { continue }
            if count > (best?.count ?? 0) { best = (count, height) }
        }
        guard let best, Float(best.count) >= minimumSurfaceShare * Float(heights.count) else { return nil }
        return best.height
    }

    static func quantile(_ sorted: [Float], _ q: Float) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let position = min(max(q, 0), 1) * Float(sorted.count - 1)
        let lower = Int(position)
        let upper = min(lower + 1, sorted.count - 1)
        let fraction = position - Float(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
    }
}

struct SplatCaptureSupport: Equatable, Sendable {
    var cameraCount: Int
    var placedFraction: Float
    var neighbourGapDegrees: Float

    static let minimumCameraCount = 40
    static let minimumPlacedFraction: Float = 0.8
    static let maximumNeighbourGapDegrees: Float = 8
    // only the median gap is used, so an even spread of this many directions measures it
    static let maximumMeasuredDirections = 512

    var carriesWholeScene: Bool {
        cameraCount >= Self.minimumCameraCount
            && placedFraction >= Self.minimumPlacedFraction
            && neighbourGapDegrees <= Self.maximumNeighbourGapDegrees
    }

    static func neighbourGapDegrees(
        at index: Int,
        in directions: [SIMD3<Float>],
        stoppingAtDegrees floorDegrees: Float? = nil
    ) -> Float {
        let direction = directions[index]
        let stopCos = floorDegrees.map { cos($0 * .pi / 180) }
        var closest: Float = -1
        for (other, candidate) in directions.enumerated() where other != index && candidate != .zero {
            closest = max(closest, simd_dot(direction, candidate))
            if let stopCos, closest >= stopCos { break }
        }
        return acos(min(max(closest, -1), 1)) * 180 / .pi
    }

    static func measure(
        positions: [SIMD3<Float>],
        around center: SIMD3<Float>,
        photoCount: Int?
    ) -> SplatCaptureSupport {
        let directions = positions.compactMap { position -> SIMD3<Float>? in
            let offset = position - center
            let length = simd_length(offset)
            guard length.isFinite, length > 1e-6 else { return nil }
            return offset / length
        }
        let measured = min(directions.count, maximumMeasuredDirections)
        let nearest = (0..<measured).map {
            neighbourGapDegrees(at: $0 * directions.count / measured, in: directions)
        }.sorted()
        let total = max(photoCount ?? positions.count, positions.count)
        return SplatCaptureSupport(
            cameraCount: positions.count,
            placedFraction: total > 0 ? Float(positions.count) / Float(total) : 0,
            neighbourGapDegrees: nearest.isEmpty ? 180 : nearest[nearest.count / 2]
        )
    }
}

struct SplatFocusSource: Equatable, Sendable {
    static let pointLimit = 20_000

    enum Geometry: Equatable, Sendable {
        case outward
        case inwardOrbit(bounds: SplatFocusBounds?, carriesWholeScene: Bool)
    }

    let geometry: Geometry

    var isInwardOrbit: Bool {
        if case .inwardOrbit = geometry { return true }
        return false
    }

    var derivedBounds: SplatFocusBounds? {
        if case .inwardOrbit(let bounds, _) = geometry { return bounds }
        return nil
    }

    var carriesWholeScene: Bool {
        if case .inwardOrbit(_, let carriesWholeScene) = geometry { return carriesWholeScene }
        return false
    }

    init(geometry: Geometry) {
        self.geometry = geometry
    }

    init(classification: SplatCaptureClassification, derivedBounds: SplatFocusBounds?, support: SplatCaptureSupport? = nil) {
        if classification.geometry.isInwardOrbit {
            self.geometry = .inwardOrbit(
                bounds: derivedBounds,
                carriesWholeScene: support?.carriesWholeScene == true
            )
        } else {
            self.geometry = .outward
        }
    }

    init?(retained: ViewerPreferences.RetainedCapture?) {
        guard let crop = retained?.crop, let bounds = SplatFocusBounds(region: crop) else { return nil }
        self.geometry = .inwardOrbit(
            bounds: bounds,
            carriesWholeScene: retained?.carriesWholeScene == true
        )
    }

    static func resolve(
        snapshot: SparseSceneSnapshot,
        up: SIMD3<Float>,
        requestedPath: CapturePath,
        photoCount: Int? = nil
    ) -> SplatFocusSource {
        let classification = SplatCaptureClassifier.classify(snapshot, up: up, requestedPath: requestedPath)
        let support: SplatCaptureSupport? = if case let .inwardOrbit(center, _, _) = classification.geometry {
            SplatCaptureSupport.measure(
                positions: snapshot.cameras.map(\.position),
                around: center,
                photoCount: photoCount
            )
        } else {
            nil
        }
        return SplatFocusSource(
            classification: classification,
            derivedBounds: SplatFocusBoundsEstimator.bounds(snapshot: snapshot, classification: classification),
            support: support
        )
    }

    static func photoCount(projectURL: URL) -> Int? {
        let views = ViewEvidence.load(projectURL: projectURL)?.views ?? []
        return views.isEmpty ? nil : views.count
    }

    static func load(projectURL: URL) -> SplatFocusSource? {
        guard let snapshot = SparseSceneSnapshot.load(projectURL: projectURL, maxPointCount: pointLimit) else {
            return nil
        }
        let paths = ProjectPaths(root: projectURL)
        let requestedPath = (try? ProjectMetadataStore.load(from: paths.metadataURL))?
            .requestedRunOptions.capturePath ?? .automatic
        let geometry = (try? BoundedFileReader.readRegularFile(at: paths.geometryManifestURL, maximumBytes: 1 << 20))
            .flatMap { try? JSONDecoder().decode(GeometryArtifact.self, from: $0) }
        let cameras = StageOverlayBuilder.overlay(from: snapshot, tintMode: .uniform, includesPoints: false).cameras
        let up = ViewerSceneLevel.up(cameras: cameras, canonicalUp: StageProjectData.canonicalUp(geometry))
        return resolve(
            snapshot: snapshot,
            up: up,
            requestedPath: requestedPath,
            photoCount: photoCount(projectURL: projectURL)
        )
    }
}

enum SplatFocus {
    static func bounds(source: SplatFocusSource?, preference: ViewerFocusPreference?) -> SplatFocusBounds? {
        preference?.region.flatMap(SplatFocusBounds.init(region:)) ?? source?.derivedBounds
    }

    static func isOnByDefault(
        preference: ViewerFocusPreference?,
        source: SplatFocusSource?,
        hasThresholds: Bool = false
    ) -> Bool {
        let hasRegion = bounds(source: source, preference: preference) != nil
        guard hasRegion || hasThresholds else { return false }
        switch preference?.mode ?? .automatic {
        case .automatic:
            guard hasRegion, let source,
                  case .inwardOrbit(_, let carriesWholeScene) = source.geometry else { return false }
            return preference?.region != nil || !carriesWholeScene
        case .on: return true
        case .off: return false
        }
    }

    static func filter(_ base: SplatFilter, cropping bounds: SplatFocusBounds?) -> SplatFilter {
        var filter = base
        filter.cropBox = bounds?.cropBox ?? .disabled
        return filter
    }
}
