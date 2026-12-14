import simd

enum ViewerOverlayLevelOfDetail {
    static let cloudFraction: Float = ViewerOverlayStyle.frustumDepthFraction
    static let spacingFraction: Float = 0.65
    static let minimumFraction: Float = 0.008
    static let maximumFraction: Float = 0.05

    static let denseCameraCount = 48

    struct LineStyle: Equatable {
        var widthPoints: Float
        var nearAlpha: Float
        var farAlpha: Float
    }

    static let sparseStyle = LineStyle(widthPoints: 1.15, nearAlpha: 0.68, farAlpha: 0.24)
    static let denseStyle = LineStyle(widthPoints: 0.85, nearAlpha: 0.42, farAlpha: 0.14)
    static let overSplatAlphaScale: Float = 0.60

    static let errorNeutralPixels: Float = 0.5
    static let errorAmberPixels: Float = 1.0
    static let errorRedPixels: Float = 2.0
    static let errorNeutralAlpha: Float = 0.20
    static let errorAmberAlpha: Float = 0.78
    static let errorRedAlpha: Float = 0.95
    static let errorWidthPoints: Float = 1.25

    static let eyeFadeStart: Float = 1.2
    static let eyeFadeEnd: Float = 3.0

    static let strutThresholdPoints: Float = 8
    static let pointThresholdPoints: Float = 4
    static let pointSizePoints: Float = 3
    static let sparsePointSizePoints: Float = 1.25
    static let pointAlphaGain: Float = 1.6

    static let hoverDepthFraction: Float = 0.032

    static func medianNearestNeighbourSpacing(_ positions: [SIMD3<Float>]) -> Float? {
        let finitePositions = positions.filter { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        guard finitePositions.count >= 2 else { return nil }
        var lower = finitePositions[0]
        var upper = lower
        for position in finitePositions.dropFirst() {
            lower = simd_min(lower, position)
            upper = simd_max(upper, position)
        }
        let span = upper - lower
        let axis: Int = if span.y >= span.x && span.y >= span.z { 1 } else if span.z >= span.x { 2 } else { 0 }
        let sorted = finitePositions.sorted { $0[axis] < $1[axis] }
        var nearest: [Float] = []
        nearest.reserveCapacity(sorted.count)
        for i in sorted.indices {
            var best = Float.infinity
            let ai = sorted[i][axis]
            for step in [-1, 1] {
                var j = i + step
                while j >= 0, j < sorted.count {
                    let da = sorted[j][axis] - ai
                    if da * da >= best { break }
                    let d = simd_distance_squared(sorted[i], sorted[j])
                    if d > 0 { best = min(best, d) }
                    j += step
                }
            }
            nearest.append(best)
        }
        let finite = nearest.filter(\.isFinite).sorted()
        guard !finite.isEmpty else { return nil }
        return sqrt(finite[finite.count / 2])
    }

    static func frustumDepth(cameras: [ViewerOverlayCamera]) -> Float? {
        guard let diagonal = ViewerOverlayGeometry.cameraCloudDiagonal(cameras), diagonal > 1e-6 else {
            return nil
        }
        var depth = diagonal * cloudFraction
        if let spacing = medianNearestNeighbourSpacing(cameras.map(\.position)) {
            depth = min(depth, spacing * spacingFraction)
        }
        return min(diagonal * maximumFraction, max(diagonal * minimumFraction, depth))
    }

    static func isDense(cameraCount: Int) -> Bool {
        cameraCount > denseCameraCount
    }

    static func lineStyle(cameraCount: Int, isOverSplat: Bool) -> LineStyle {
        var style = isDense(cameraCount: cameraCount) ? denseStyle : sparseStyle
        if isOverSplat {
            style.nearAlpha *= overSplatAlphaScale
            style.farAlpha *= overSplatAlphaScale
        }
        return style
    }

    static func errorAlpha(residual: Float?) -> Float {
        guard let residual, residual.isFinite, residual > errorNeutralPixels else { return errorNeutralAlpha }
        if residual < errorAmberPixels {
            let t = (residual - errorNeutralPixels) / (errorAmberPixels - errorNeutralPixels)
            return simd_mix(errorNeutralAlpha, errorAmberAlpha, t)
        }
        if residual < errorRedPixels {
            let t = (residual - errorAmberPixels) / (errorRedPixels - errorAmberPixels)
            return simd_mix(errorAmberAlpha, errorRedAlpha, t)
        }
        return errorRedAlpha
    }

    static func errorWidthPoints(residual: Float?, otherwise width: Float) -> Float {
        guard let residual, residual.isFinite, residual >= errorRedPixels else { return width }
        return errorWidthPoints
    }

    static func eyeFade(distance: Float, frustumDepth: Float) -> Float {
        guard distance.isFinite, frustumDepth.isFinite, frustumDepth > 0 else { return 1 }
        return simd_smoothstep(eyeFadeStart * frustumDepth, eyeFadeEnd * frustumDepth, distance)
    }

    static func hoverFrustumDepth(frustumDepth: Float, cloudDiagonal: Float?, cameraCount: Int) -> Float {
        guard isDense(cameraCount: cameraCount), let cloudDiagonal, cloudDiagonal.isFinite else {
            return frustumDepth
        }
        return max(frustumDepth, cloudDiagonal * hoverDepthFraction)
    }

    static func projectedImagePlaneWidthPixels(
        of frustum: ViewerOverlayFrustum,
        viewProjection: simd_float4x4,
        viewportPixels: SIMD2<Float>
    ) -> Float? {
        func screen(_ point: SIMD3<Float>) -> SIMD2<Float>? {
            let clip = viewProjection * SIMD4<Float>(point, 1)
            guard clip.w > 1e-6, clip.z >= 0 else { return nil }
            return SIMD2<Float>(clip.x, clip.y) / clip.w * viewportPixels / 2
        }
        guard let topLeft = screen(frustum.topLeft), let topRight = screen(frustum.topRight),
              let bottomRight = screen(frustum.bottomRight), let bottomLeft = screen(frustum.bottomLeft) else {
            return nil
        }
        let width = max(simd_distance(topLeft, topRight), simd_distance(bottomLeft, bottomRight))
        return width.isFinite ? width : nil
    }

    enum Tier: Equatable {
        case frustum
        case rectangle
        case point
    }

    static func tier(imagePlaneWidthPixels widthPixels: Float?, pixelsPerPoint: Float) -> Tier {
        guard let widthPixels else { return .frustum }
        let scale = max(1, pixelsPerPoint)
        if widthPixels < pointThresholdPoints * scale { return .point }
        if widthPixels < strutThresholdPoints * scale { return .rectangle }
        return .frustum
    }
}
