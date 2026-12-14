import CoreGraphics
import simd

struct ViewerOverlayTransform: Equatable {
    var rotation: simd_float3x3
    var translation: SIMD3<Float>

    static let identity = ViewerOverlayTransform(
        rotation: matrix_identity_float3x3,
        translation: .zero
    )

    init(rotation: simd_float3x3, translation: SIMD3<Float>) {
        self.rotation = rotation
        self.translation = translation
    }

    init(orientation: simd_quatf, flip: simd_float4x4) {
        let flipRotation = simd_float3x3(
            SIMD3<Float>(flip.columns.0.x, flip.columns.0.y, flip.columns.0.z),
            SIMD3<Float>(flip.columns.1.x, flip.columns.1.y, flip.columns.1.z),
            SIMD3<Float>(flip.columns.2.x, flip.columns.2.y, flip.columns.2.z)
        )
        self.rotation = flipRotation * simd_float3x3(orientation)
        self.translation = SIMD3<Float>(flip.columns.3.x, flip.columns.3.y, flip.columns.3.z)
    }

    func applied(to point: SIMD3<Float>) -> SIMD3<Float> {
        rotation * point + translation
    }

    func appliedToDirection(_ direction: SIMD3<Float>) -> SIMD3<Float> {
        rotation * direction
    }

    var matrix: simd_float4x4 {
        simd_float4x4(columns: (
            SIMD4<Float>(rotation.columns.0, 0),
            SIMD4<Float>(rotation.columns.1, 0),
            SIMD4<Float>(rotation.columns.2, 0),
            SIMD4<Float>(translation, 1)
        ))
    }
}

struct ViewerOverlayFrustum: Equatable {
    var apex: SIMD3<Float>
    var topLeft: SIMD3<Float>
    var topRight: SIMD3<Float>
    var bottomRight: SIMD3<Float>
    var bottomLeft: SIMD3<Float>
}

struct ViewerLetterbox: Equatable {
    var points: CGRect
    var pixelX: Int
    var pixelY: Int
    var pixelWidth: Int
    var pixelHeight: Int
}

enum ViewerOverlayGeometry {
    static func frustum(for camera: ViewerOverlayCamera, depth: Float) -> ViewerOverlayFrustum {
        let k = camera.intrinsics
        func corner(_ u: Float, _ v: Float) -> SIMD3<Float> {
            let local = SIMD3<Float>((u - k.cx) / k.fx * depth, (v - k.cy) / k.fy * depth, depth)
            return camera.position + camera.orientation.act(local)
        }
        let width = Float(k.width)
        let height = Float(k.height)
        return ViewerOverlayFrustum(
            apex: camera.position,
            topLeft: corner(0, 0),
            topRight: corner(width, 0),
            bottomRight: corner(width, height),
            bottomLeft: corner(0, height)
        )
    }

    static func defaultFrustumDepth(for scene: ViewerOverlayScene) -> Float {
        defaultFrustumDepth(for: scene, bounds: robustBounds(of: scene))
    }

    static func defaultFrustumDepth(
        for scene: ViewerOverlayScene,
        bounds: @autoclosure () -> ViewerSceneBounds?
    ) -> Float {
        if let depth = ViewerOverlayLevelOfDetail.frustumDepth(cameras: scene.cameras) {
            return depth
        }
        if let bounds = bounds(), bounds.radius > 1e-6 {
            return 2 * bounds.radius * ViewerOverlayStyle.frustumDepthFraction
        }
        return 0.1
    }

    static func cameraCloudDiagonal(_ cameras: [ViewerOverlayCamera]) -> Float? {
        guard var lower = cameras.lazy.map(\.position).first(where: isFinite) else { return nil }
        var upper = lower
        for camera in cameras where isFinite(camera.position) {
            lower = simd_min(lower, camera.position)
            upper = simd_max(upper, camera.position)
        }
        let diagonal = simd_length(upper - lower)
        return diagonal.isFinite ? diagonal : nil
    }

    static let strayPointDistanceFactor: Float = 4

    static func robustBounds(
        of scene: ViewerOverlayScene,
        lowerPercentile: Float = 0.02,
        upperPercentile: Float = 0.98,
        maximumSamples: Int = 8_192
    ) -> ViewerSceneBounds? {
        var members = scene.cameras.map(\.position).filter(isFinite)
        if let positions = scene.points?.positions, !positions.isEmpty {
            let stride = max(1, positions.count / maximumSamples)
            var samples: [SIMD3<Float>] = []
            samples.reserveCapacity(positions.count / stride + 1)
            var index = 0
            while index < positions.count {
                if isFinite(positions[index]) { samples.append(positions[index]) }
                index += stride
            }
            members += core(of: samples, lowerPercentile: lowerPercentile, upperPercentile: upperPercentile)
        }
        guard var lower = members.first else { return nil }
        var upper = lower
        for member in members.dropFirst() {
            lower = simd_min(lower, member)
            upper = simd_max(upper, member)
        }
        let center = (lower + upper) / 2
        let reach = members.reduce(Float(0)) { max($0, simd_distance($1, center)) }
        guard isFinite(center) else { return nil }
        let radius = reach.isFinite && reach > 1e-6 ? reach : 1
        return ViewerSceneBounds(center: center, radius: radius)
    }

    static func core(
        of points: [SIMD3<Float>],
        lowerPercentile: Float,
        upperPercentile: Float
    ) -> [SIMD3<Float>] {
        guard !points.isEmpty else { return [] }
        let levels = [lowerPercentile, 0.5, upperPercentile]
        var xs = points.map(\.x)
        var ys = points.map(\.y)
        var zs = points.map(\.z)
        let qx = quantiles(&xs, levels)
        let qy = quantiles(&ys, levels)
        let qz = quantiles(&zs, levels)
        let median = SIMD3<Float>(qx[1], qy[1], qz[1])
        let lower = SIMD3<Float>(qx[0], qy[0], qz[0])
        let upper = SIMD3<Float>(qx[2], qy[2], qz[2])
        var distances = points.map { simd_distance($0, median) }
        let medianDistance = quantiles(&distances, [0.5])[0]
        let cutoff = medianDistance > 0 ? medianDistance * strayPointDistanceFactor : .infinity
        return points.filter { point in
            simd_distance(point, median) <= cutoff
                && all(point .>= lower) && all(point .<= upper)
        }
    }

    /// The values a full sort would put at `Int((count - 1) * q)` rounded, for each q, found by
    /// selection instead of sorting. Reorders `values`; NaN-free input only.
    static func quantiles(_ values: inout [Float], _ levels: [Float]) -> [Float] {
        guard !values.isEmpty else { return levels.map { _ in 0 } }
        let last = values.count - 1
        let ranks = levels.map { max(0, min(last, Int((Float(last) * $0).rounded()))) }
        var results = [Float](repeating: 0, count: ranks.count)
        values.withUnsafeMutableBufferPointer { buffer in
            // each selection leaves everything past its rank no smaller, so later ranks search from there
            var floor = 0
            for index in ranks.indices.sorted(by: { ranks[$0] < ranks[$1] }) {
                let rank = ranks[index]
                results[index] = select(buffer, rank: rank, from: floor)
                floor = rank
            }
        }
        return results
    }

    private static func select(_ buffer: UnsafeMutableBufferPointer<Float>, rank: Int, from lowest: Int) -> Float {
        var low = lowest
        var high = buffer.count - 1
        while low < high {
            let middle = low + (high - low) / 2
            if buffer[middle] < buffer[low] { buffer.swapAt(middle, low) }
            if buffer[high] < buffer[low] { buffer.swapAt(high, low) }
            if buffer[high] < buffer[middle] { buffer.swapAt(high, middle) }
            let pivot = buffer[middle]
            var i = low
            var j = high
            while i <= j {
                while buffer[i] < pivot { i += 1 }
                while pivot < buffer[j] { j -= 1 }
                if i <= j {
                    buffer.swapAt(i, j)
                    i += 1
                    j -= 1
                }
            }
            if rank <= j {
                high = j
            } else if rank >= i {
                low = i
            } else {
                break
            }
        }
        return buffer[rank]
    }

    // col 2 signs are picky; flipping one shifts or mirrors the photo overlay
    static func pinholeProjection(
        _ intrinsics: ViewerPinholeIntrinsics,
        near: Float,
        far: Float
    ) -> simd_float4x4 {
        let width = Float(intrinsics.width)
        let height = Float(intrinsics.height)
        let zs = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4<Float>(2 * intrinsics.fx / width, 0, 0, 0),
            SIMD4<Float>(0, 2 * intrinsics.fy / height, 0, 0),
            SIMD4<Float>(1 - 2 * intrinsics.cx / width, 2 * intrinsics.cy / height - 1, zs, -1),
            SIMD4<Float>(0, 0, zs * near, 0)
        ))
    }

    static func viewMatrix(for pose: ViewerCameraPose) -> simd_float4x4 {
        let forward = simd_normalize(pose.forward)
        let right = simd_normalize(simd_cross(forward, pose.up))
        let up = simd_cross(right, forward)
        let backward = -forward
        return simd_float4x4(columns: (
            SIMD4<Float>(right.x, up.x, backward.x, 0),
            SIMD4<Float>(right.y, up.y, backward.y, 0),
            SIMD4<Float>(right.z, up.z, backward.z, 0),
            SIMD4<Float>(
                -simd_dot(right, pose.eye),
                -simd_dot(up, pose.eye),
                -simd_dot(backward, pose.eye),
                1
            )
        ))
    }

    static func pose(
        of camera: ViewerOverlayCamera,
        through transform: ViewerOverlayTransform
    ) -> ViewerCameraPose {
        ViewerCameraPose(
            eye: transform.applied(to: camera.position),
            forward: simd_normalize(transform.appliedToDirection(camera.forward)),
            up: simd_normalize(transform.appliedToDirection(-camera.imageDown))
        )
    }

    static func isDisplayPoseInverted(
        _ pose: ViewerCameraPose,
        fallbackSceneUp: SIMD3<Float>? = nil
    ) -> Bool {
        let forward = simd_normalize(pose.forward)
        let horizontalLength = hypot(forward.x, forward.z)
        if horizontalLength > 1e-3,
           let roll = ViewerCameraState.roll(forward: forward, up: pose.up) {
            return abs(roll) > .pi / 2
        }
        if let fallbackSceneUp, isFinite(fallbackSceneUp), simd_length_squared(fallbackSceneUp) > 1e-8 {
            return fallbackSceneUp.y < 0
        }
        return pose.up.y < 0
    }

    static func lockedCamera(
        for camera: ViewerOverlayCamera,
        through transform: ViewerOverlayTransform,
        keepsDisplayUpright: Bool,
        fallbackSceneUp: SIMD3<Float>? = nil
    ) -> (pose: ViewerCameraPose, pinhole: ViewerNormalizedPinhole, isInverted: Bool) {
        let rawPose = pose(of: camera, through: transform)
        let rawPinhole = ViewerNormalizedPinhole(camera.intrinsics)
        guard keepsDisplayUpright,
              isDisplayPoseInverted(rawPose, fallbackSceneUp: fallbackSceneUp) else {
            return (rawPose, rawPinhole, false)
        }
        let uprightPose = ViewerCameraPose(
            eye: rawPose.eye,
            forward: rawPose.forward,
            up: -rawPose.up
        )
        return (uprightPose, rawPinhole.rotated180, true)
    }

    static func letterbox(
        viewSize: CGSize,
        pixelsPerPoint: CGFloat,
        aspectRatio: Float
    ) -> ViewerLetterbox? {
        guard viewSize.width > 0, viewSize.height > 0,
              pixelsPerPoint.isFinite, pixelsPerPoint > 0,
              aspectRatio.isFinite, aspectRatio > 0 else { return nil }
        let drawableWidth = (viewSize.width * pixelsPerPoint).rounded()
        let drawableHeight = (viewSize.height * pixelsPerPoint).rounded()
        guard drawableWidth > 0, drawableHeight > 0 else { return nil }
        let aspect = CGFloat(aspectRatio)
        var width = drawableWidth
        var height = drawableHeight
        if drawableWidth / drawableHeight > aspect {
            width = min(drawableWidth, (drawableHeight * aspect).rounded())
        } else {
            height = min(drawableHeight, (drawableWidth / aspect).rounded())
        }
        width = max(1, width)
        height = max(1, height)
        let x = ((drawableWidth - width) / 2).rounded(.down)
        let y = ((drawableHeight - height) / 2).rounded(.down)
        return ViewerLetterbox(
            points: CGRect(
                x: x / pixelsPerPoint,
                y: y / pixelsPerPoint,
                width: width / pixelsPerPoint,
                height: height / pixelsPerPoint
            ),
            pixelX: Int(x),
            pixelY: Int(y),
            pixelWidth: Int(width),
            pixelHeight: Int(height)
        )
    }

    static func pickRay(
        ndc: SIMD2<Float>,
        modelView: simd_float4x4,
        projection: simd_float4x4
    ) -> (origin: SIMD3<Float>, direction: SIMD3<Float>, forward: SIMD3<Float>)? {
        let xs = projection.columns.0.x
        let ys = projection.columns.1.y
        guard xs.isFinite, ys.isFinite, abs(xs) > 1e-12, abs(ys) > 1e-12 else { return nil }
        let viewDirection = SIMD4<Float>(
            (ndc.x + projection.columns.2.x) / xs,
            (ndc.y + projection.columns.2.y) / ys,
            -1,
            0
        )
        let inverse = modelView.inverse
        let origin = inverse * SIMD4<Float>(0, 0, 0, 1)
        let direction = inverse * viewDirection
        let forward = inverse * SIMD4<Float>(0, 0, -1, 0)
        let result = (
            SIMD3<Float>(origin.x, origin.y, origin.z),
            SIMD3<Float>(direction.x, direction.y, direction.z),
            simd_normalize(SIMD3<Float>(forward.x, forward.y, forward.z))
        )
        guard isFinite(result.0), isFinite(result.1), isFinite(result.2) else { return nil }
        return result
    }

    static func pick(
        origin: SIMD3<Float>,
        direction rawDirection: SIMD3<Float>,
        viewForward: SIMD3<Float>,
        frusta: ContiguousArray<ViewerOverlayFrustum>,
        isPickable: (Int) -> Bool,
        angularRadius: Float
    ) -> Int? {
        let lengthSquared = simd_length_squared(rawDirection)
        guard lengthSquared.isFinite, lengthSquared > 0 else { return nil }
        let direction = rawDirection / sqrt(lengthSquared)
        var best: (index: Int, distance: Float)?
        func consider(_ index: Int, _ distance: Float) {
            if best == nil || distance < best!.distance {
                best = (index, distance)
            }
        }
        for index in frusta.indices where isPickable(index) {
            let frustum = frusta[index]
            let edgeU = frustum.topRight - frustum.topLeft
            let edgeV = frustum.bottomLeft - frustum.topLeft
            let normal = simd_cross(edgeU, edgeV)
            let denominator = simd_dot(normal, direction)
            if abs(denominator) > 1e-12 {
                let t = simd_dot(normal, frustum.topLeft - origin) / denominator
                if t.isFinite, t > 0 {
                    let offset = origin + direction * t - frustum.topLeft
                    let u = simd_dot(offset, edgeU) / simd_length_squared(edgeU)
                    let v = simd_dot(offset, edgeV) / simd_length_squared(edgeV)
                    if u >= 0, u <= 1, v >= 0, v <= 1 {
                        consider(index, t)
                        continue
                    }
                }
            }
            let toApex = frustum.apex - origin
            let along = simd_dot(toApex, direction)
            let depth = simd_dot(toApex, viewForward)
            guard along > 0, depth > 0 else { continue }
            let perpendicular = simd_length(toApex - direction * along)
            if perpendicular <= angularRadius * depth {
                consider(index, along)
            }
        }
        return best?.index
    }

    static func isFinite(_ vector: SIMD3<Float>) -> Bool {
        vector.x.isFinite && vector.y.isFinite && vector.z.isFinite
    }
}

extension ViewerNormalizedPinhole {
    var rotated180: ViewerNormalizedPinhole {
        ViewerNormalizedPinhole(
            fx: fx,
            fy: fy,
            cx: 1 - cx,
            cy: 1 - cy,
            aspectRatio: aspectRatio
        )
    }
}
