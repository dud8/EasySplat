import simd

struct ViewerCaptureOpening: Sendable {
    var cameras: [ViewerOverlayCamera] = []
    var canonicalUp: SIMD3<Float>? = ViewerSceneLevel.canonicalUp
    var focus: SplatFocusSource?
    var prefersSupportedOpening = true

    static let minimumCameraCount = 3
    static let minimumConditioning: Float = 0.02
    static let hullMargin: Float = 1
    static let fieldOfViewRange: ClosedRange<Float> = 0.35...1.3
    static let oneSidedResultant: Float = 0.3

    func opening(stored: ViewerOpeningCamera? = nil) -> ViewerOpeningCamera? {
        if let capture = Self.camera(
            from: cameras, canonicalUp: canonicalUp, preferSupported: prefersSupportedOpening
        ) { return capture }
        guard let stored else { return nil }
        let up = ViewerSceneLevel.up(cameras: cameras, canonicalUp: canonicalUp)
        return ViewerOpeningCamera(
            eye: stored.eye,
            forward: stored.forward,
            up: Self.levelUp(for: simd_normalize(stored.forward), sceneUp: up, fallback: stored.up),
            verticalFOVRadians: min(
                max(stored.verticalFOVRadians, Self.fieldOfViewRange.lowerBound),
                Self.fieldOfViewRange.upperBound
            ),
            orbitDistance: stored.orbitDistance
        )
    }

    static func camera(
        from cameras: [ViewerOverlayCamera],
        canonicalUp: SIMD3<Float>? = ViewerSceneLevel.canonicalUp,
        preferSupported: Bool = true
    ) -> ViewerOpeningCamera? {
        let usable = cameras.filter { camera in
            camera.intrinsics.isUsable
                && isFinite(camera.position)
                && isFinite(camera.forward)
                && simd_length_squared(camera.forward) > 0
        }
        guard usable.count >= minimumCameraCount else { return nil }
        let origins = usable.map(\.position)
        guard let raw = convergencePoint(origins: origins, directions: usable.map { simd_normalize($0.forward) }) else {
            return nil
        }
        let target = clampedIntoHull(raw, of: origins)
        let sceneUp = ViewerSceneLevel.up(cameras: usable, canonicalUp: canonicalUp)
        guard let index = bestPhotoIndex(
            cameras: usable, target: target, sceneUp: sceneUp, preferSupported: preferSupported
        ) else { return nil }
        let chosen = usable[index]
        let forward = simd_normalize(chosen.forward)
        let depth = simd_dot(target - chosen.position, forward)
        guard depth.isFinite, depth > 0 else { return nil }
        return ViewerOpeningCamera(
            eye: chosen.position,
            forward: forward,
            up: levelUp(for: forward, sceneUp: sceneUp, fallback: -chosen.imageDown),
            verticalFOVRadians: min(
                max(chosen.intrinsics.verticalFOVRadians, fieldOfViewRange.lowerBound),
                fieldOfViewRange.upperBound
            ),
            orbitDistance: depth
        )
    }

    static func bestPhotoIndex(
        cameras: [ViewerOverlayCamera],
        target: SIMD3<Float>,
        sceneUp: SIMD3<Float>,
        preferSupported: Bool = true
    ) -> Int? {
        let up = simd_normalize(sceneUp)
        let axes = cameras.map { simd_normalize($0.forward) }
        let direction = directionScores(axes: axes, up: up)
        let errors = cameras.compactMap { $0.reprojectionError.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        let medianError = errors.isEmpty ? nil : max(median(errors), 1e-3)
        let degree = Float.pi / 180
        let directions: [SIMD3<Float>] = preferSupported ? cameras.map {
            let offset = $0.position - target
            let distance = simd_length(offset)
            return distance.isFinite && distance > 1e-6 ? offset / distance : .zero
        } : []

        var best: (index: Int, score: Float)?
        for (index, camera) in cameras.enumerated() {
            guard let offCentre = imageOffset(of: target, in: camera) else { continue }
            let level = levelUp(for: axes[index], sceneUp: up, fallback: -camera.imageDown)
            let roll = acos(min(max(simd_dot(simd_normalize(-camera.imageDown), level), -1), 1))
            let error: Float = if let medianError, let own = camera.reprojectionError, own.isFinite {
                own / medianError
            } else {
                1
            }
            var score = error + direction[index] / (10 * degree) + offCentre / 0.1 + roll / (3 * degree)
            guard score.isFinite, score < best?.score ?? .infinity else { continue }
            // An isolated angle can fit one photo beautifully and break up on the first drag.
            if preferSupported {
                let gap = SplatCaptureSupport.neighbourGapDegrees(
                    at: index,
                    in: directions,
                    stoppingAtDegrees: SplatCaptureSupport.maximumNeighbourGapDegrees
                )
                score += max(0, gap - SplatCaptureSupport.maximumNeighbourGapDegrees) / 10
            }
            if score < best?.score ?? .infinity { best = (index, score) }
        }
        return best?.index
    }

    static func imageOffset(of point: SIMD3<Float>, in camera: ViewerOverlayCamera) -> Float? {
        let local = camera.orientation.inverse.act(point - camera.position)
        guard local.z > 1e-6 else { return nil }
        let k = camera.intrinsics
        let u = k.fx * local.x / local.z + k.cx
        let v = k.fy * local.y / local.z + k.cy
        let width = Float(k.width), height = Float(k.height)
        guard u >= 0, u <= width, v >= 0, v <= height else { return nil }
        return simd_length(SIMD2(u - width / 2, v - height / 2)) / (0.5 * simd_length(SIMD2(width, height)))
    }

    static func representativeIndex(
        origins: [SIMD3<Float>],
        axes: [SIMD3<Float>],
        target: SIMD3<Float>,
        up: SIMD3<Float> = ViewerSceneLevel.canonicalUp
    ) -> Int? {
        guard !axes.isEmpty, origins.count == axes.count else { return nil }
        let scores = directionScores(
            axes: axes.map { simd_length_squared($0) > 0 ? simd_normalize($0) : $0 },
            up: simd_normalize(up)
        )
        return scores.indices.min { scores[$0] < scores[$1] }
    }

    private static func directionScores(axes: [SIMD3<Float>], up: SIMD3<Float>) -> [Float] {
        let elevations = axes.map { asin(min(max(simd_dot($0, up), -1), 1)) }
        let headings = axes.map { axis -> SIMD3<Float> in
            let flat = axis - simd_dot(axis, up) * up
            return simd_length_squared(flat) > 1e-8 ? simd_normalize(flat) : .zero
        }
        let sum = headings.reduce(.zero, +) / Float(max(headings.count, 1))
        let resultant = simd_length(sum)
        let mean = resultant >= oneSidedResultant ? sum / resultant : nil
        let middle = median(elevations)
        return axes.indices.map { index in
            var score = abs(elevations[index] - middle)
            if let mean, headings[index] != .zero {
                score += 0.5 * acos(min(max(simd_dot(headings[index], mean), -1), 1))
            }
            return score.isFinite ? score : .infinity
        }
    }

    static func subjectRegion(of opening: ViewerOpeningCamera) -> ViewerSceneBounds? {
        guard let distance = opening.orbitDistance, distance.isFinite, distance > 0,
              opening.verticalFOVRadians.isFinite, opening.verticalFOVRadians > 0 else { return nil }
        let target = opening.eye + simd_normalize(opening.forward) * distance
        let radius = distance * sin(opening.verticalFOVRadians / 2) / ViewerCameraState.fitMargin
        guard isFinite(target), radius.isFinite, radius > 0 else { return nil }
        return ViewerSceneBounds(center: target, radius: radius)
    }

    static func resetCamera(
        opened: ViewerOpeningCamera?,
        capture: ViewerOpeningCamera?
    ) -> ViewerOpeningCamera? {
        opened ?? capture
    }

    static func convergencePoint(
        origins: [SIMD3<Float>],
        directions: [SIMD3<Float>]
    ) -> SIMD3<Float>? {
        guard origins.count == directions.count, origins.count >= 2 else { return nil }
        var a = simd_double3x3(0)
        var b = SIMD3<Double>.zero
        for (origin, direction) in zip(origins, directions) {
            let d = simd_normalize(SIMD3<Double>(direction))
            let projector = matrix_identity_double3x3 - simd_double3x3(
                columns: (d * d.x, d * d.y, d * d.z)
            )
            a += projector
            b += projector * SIMD3<Double>(origin)
        }
        a = a * (1 / Double(origins.count))
        b = b * (1 / Double(origins.count))
        let determinant = simd_determinant(a)
        guard determinant.isFinite, determinant > Double(minimumConditioning) else { return nil }
        let point = simd_inverse(a) * b
        let result = SIMD3<Float>(Float(point.x), Float(point.y), Float(point.z))
        return isFinite(result) ? result : nil
    }

    static func clampedIntoHull(_ point: SIMD3<Float>, of origins: [SIMD3<Float>]) -> SIMD3<Float> {
        guard var low = origins.first else { return point }
        var high = low
        for origin in origins.dropFirst() {
            low = simd_min(low, origin)
            high = simd_max(high, origin)
        }
        let extent = high - low
        let margin = SIMD3<Float>(repeating: simd_reduce_max(extent)) * hullMargin
        return simd_clamp(point, low - margin, high + margin)
    }

    static func levelUp(
        for forward: SIMD3<Float>,
        sceneUp: SIMD3<Float> = ViewerSceneLevel.canonicalUp,
        fallback: SIMD3<Float>
    ) -> SIMD3<Float> {
        let level = sceneUp - simd_dot(sceneUp, forward) * forward
        if simd_length_squared(level) > 1e-4 { return simd_normalize(level) }
        let other = fallback - simd_dot(fallback, forward) * forward
        return simd_length_squared(other) > 1e-8 ? simd_normalize(other) : SIMD3<Float>(0, 0, -1)
    }

    private static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        return values.sorted()[values.count / 2]
    }

    private static func isFinite(_ v: SIMD3<Float>) -> Bool {
        v.x.isFinite && v.y.isFinite && v.z.isFinite
    }
}

enum ViewerSceneLevel {
    static let canonicalUp = SIMD3<Float>(0, 1, 0)
    static let maximumDisagreementDegrees: Float = 60
    static let minimumAgreement: Float = 0.3

    static func up(cameras: [ViewerOverlayCamera], canonicalUp: SIMD3<Float>?) -> SIMD3<Float> {
        let canonical = canonicalUp.flatMap(normalized)
        guard let voted = cameraUp(cameras) else { return canonical ?? Self.canonicalUp }
        guard let canonical else { return voted }
        let agreement = simd_dot(canonical, voted)
        return agreement >= cos(maximumDisagreementDegrees * .pi / 180) ? canonical : voted
    }

    static func cameraUp(_ cameras: [ViewerOverlayCamera]) -> SIMD3<Float>? {
        let ups = cameras.map { -$0.imageDown }.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        guard !ups.isEmpty else { return nil }
        let mean = ups.reduce(.zero, +) / Float(ups.count)
        let length = simd_length(mean)
        guard length.isFinite, length >= minimumAgreement else { return nil }
        return mean / length
    }

    private static func normalized(_ v: SIMD3<Float>) -> SIMD3<Float>? {
        let length = simd_length(v)
        guard length.isFinite, length > 1e-6 else { return nil }
        return v / length
    }
}
