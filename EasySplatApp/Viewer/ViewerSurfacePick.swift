import CoreGraphics
import Foundation
import MetalSplatter
import simd

enum ViewerSurfacePick {
    static let coneRadiusPoints: Float = 6
    static let minimumOpacity: Float = 0.15
    static let surfaceCoverage: Float = 0.5
    static let minimumCoverage: Float = 0.3
    static let minimumNeighbours = 2
    static let supportWindow: Float = 0.03

    static func surfaceDepth(_ hits: [SplatRayHit]) -> Float? {
        let sorted = hits
            .filter { $0.depth.isFinite && $0.depth > 0 && $0.opacity.isFinite && $0.opacity > 0 }
            .sorted { $0.depth < $1.depth }
        guard !sorted.isEmpty else { return nil }
        let supported = supported(sorted)
        let layer = supported.isEmpty ? sorted : supported

        var transmittance: Float = 1
        var coverage: [Float] = []
        coverage.reserveCapacity(layer.count)
        for hit in layer {
            transmittance *= 1 - min(hit.opacity, 0.999)
            coverage.append(1 - transmittance)
        }
        let total = coverage.last ?? 0
        guard total >= minimumCoverage else { return nil }
        let target = total >= surfaceCoverage ? surfaceCoverage : total * 0.5
        guard let index = coverage.firstIndex(where: { $0 >= target }) else { return nil }
        guard index > 0 else { return layer[0].depth }
        let before = coverage[index - 1], after = coverage[index]
        let fraction = after > before ? (target - before) / (after - before) : 1
        return layer[index - 1].depth + (layer[index].depth - layer[index - 1].depth) * fraction
    }

    private static func supported(_ sorted: [SplatRayHit]) -> [SplatRayHit] {
        var result: [SplatRayHit] = []
        var low = 0, high = 0
        for (index, hit) in sorted.enumerated() {
            let window = hit.depth * supportWindow
            while sorted[low].depth < hit.depth - window { low += 1 }
            if high < index { high = index }
            while high + 1 < sorted.count, sorted[high + 1].depth <= hit.depth + window { high += 1 }
            if high - low >= minimumNeighbours { result.append(hit) }
        }
        return result
    }

    static func coneTangent(projectionYScale: Float, viewHeight: CGFloat) -> Float {
        guard projectionYScale.isFinite, projectionYScale > 0, viewHeight > 0 else { return 0 }
        return coneRadiusPoints * 2 / (projectionYScale * Float(viewHeight))
    }

    static func surfacePoint(
        in source: SplatSelectionSource,
        eye: SIMD3<Float>,
        direction: SIMD3<Float>,
        coneTangent: Float,
        minimumDepth: Float,
        filter: SplatFilter
    ) throws -> SIMD3<Float>? {
        let hits = try source.hits(
            alongRayFrom: eye,
            direction: direction,
            coneTangent: coneTangent,
            minimumDepth: minimumDepth,
            minimumOpacity: minimumOpacity,
            filter: filter
        )
        return surfaceDepth(hits).map { eye + direction * $0 }
    }
}
