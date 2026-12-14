import CoreGraphics
import EasySplatCore
import Foundation
import MetalSplatter
import simd

enum SplatCropShape: String, CaseIterable, Sendable {
    case cylinder
    case box

    var title: String {
        switch self {
        case .cylinder: "Cylinder"
        case .box: "Box"
        }
    }

    init(_ shape: SplatFilter.CropBox.Shape) {
        self = shape == .cylinder ? .cylinder : .box
    }
}

enum SplatCropEdge: String, CaseIterable, Sendable {
    case sharp = "Sharp"
    case soft = "Soft"

    init(softness: Float) {
        self = softness <= 0 ? .sharp : .soft
    }

    var softness: Float {
        switch self {
        case .sharp: 0
        case .soft: SplatFocusBounds.defaultEdgeSoftness
        }
    }
}

enum SplatCropHandle: Hashable, Sendable {
    case center
    case radius
    case face(axis: Int, positive: Bool)
    case yaw

    static let cylinderTop = Self.face(axis: 1, positive: true)
    static let cylinderFloor = Self.face(axis: 1, positive: false)

    var isSquare: Bool {
        switch self {
        case .center, .yaw: false
        case .radius, .face: true
        }
    }
}

enum SplatCropEditing {
    static let yawSnapDegrees: Float = 15

    static func axes(of bounds: SplatFocusBounds) -> (x: SIMD3<Float>, y: SIMD3<Float>, z: SIMD3<Float>) {
        let rotation = simd_normalize(bounds.rotation)
        return (rotation.act(SIMD3(1, 0, 0)), rotation.act(SIMD3(0, 1, 0)), rotation.act(SIMD3(0, 0, 1)))
    }

    static func axis(_ index: Int, of bounds: SplatFocusBounds) -> SIMD3<Float> {
        let a = axes(of: bounds)
        return index == 0 ? a.x : index == 1 ? a.y : a.z
    }

    static func baseRotation(forUp up: SIMD3<Float>) -> simd_quatf {
        let length = simd_length(up)
        let u = length.isFinite && length > 1e-6 ? up / length : SIMD3<Float>(0, 1, 0)
        if u.y < -0.5 {
            let flipX = simd_quatf(angle: .pi, axis: SIMD3<Float>(1, 0, 0))
            return simd_normalize(simd_quatf(from: SIMD3<Float>(0, -1, 0), to: u) * flipX)
        }
        return simd_quatf(from: SIMD3<Float>(0, 1, 0), to: u)
    }

    static func effectiveUp(of bounds: SplatFocusBounds, upReference: SIMD3<Float>? = nil) -> SIMD3<Float> {
        let up = axes(of: bounds).y
        guard let upReference else { return up }
        let refLength = simd_length(upReference)
        guard refLength.isFinite, refLength > 1e-6 else { return up }
        return simd_dot(up, upReference / refLength) < -1e-4 ? -up : up
    }

    static func orientedUpright(_ bounds: SplatFocusBounds, relativeTo upReference: SIMD3<Float>) -> SplatFocusBounds {
        let refLength = simd_length(upReference)
        guard refLength.isFinite, refLength > 1e-6 else { return bounds }
        let up = axes(of: bounds).y
        guard simd_dot(up, upReference / refLength) < -1e-4 else { return bounds }
        var next = bounds
        var flipped = simd_normalize(simd_normalize(bounds.rotation) * simd_quatf(angle: .pi, axis: SIMD3<Float>(1, 0, 0)))
        if flipped.real < 0 { flipped = -flipped }
        next.rotation = flipped
        return next
    }

    static func yaw(of bounds: SplatFocusBounds) -> Float {
        let rotation = simd_normalize(bounds.rotation)
        let up = rotation.act(SIMD3(0, 1, 0))
        let base = baseRotation(forUp: up)
        let x = base.inverse.act(rotation.act(SIMD3(1, 0, 0)))
        return atan2(-x.z, x.x)
    }

    static func setting(yaw: Float, of bounds: SplatFocusBounds) -> SplatFocusBounds {
        guard yaw.isFinite else { return bounds }
        let up = axes(of: bounds).y
        var next = bounds
        next.rotation = simd_normalize(simd_quatf(angle: yaw, axis: up) * baseRotation(forUp: up))
        return next
    }

    static func snappedYaw(_ yaw: Float) -> Float {
        guard yaw.isFinite else { return 0 }
        let step = yawSnapDegrees * .pi / 180
        let snapped = (yaw / step).rounded() * step
        return wrappedAngle(snapped)
    }

    static func wrappedAngle(_ angle: Float) -> Float {
        guard angle.isFinite else { return 0 }
        var a = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if a <= -.pi { a += 2 * .pi }
        if a > .pi { a -= 2 * .pi }
        return a
    }

    static func converting(_ bounds: SplatFocusBounds, to shape: SplatCropShape) -> SplatFocusBounds {
        guard SplatCropShape(bounds.shape) != shape || bounds.shape == .ellipsoid else { return bounds }
        var next = bounds
        let h = bounds.halfExtents
        switch shape {
        case .box:
            let side = h.x * Float.pi.squareRoot() / 2
            next.halfExtents = SIMD3(side, h.y, side)
            next.shape = .box
        case .cylinder:
            let radius = (4 * h.x * h.z / .pi).squareRoot()
            next.halfExtents = SIMD3(radius, h.y, radius)
            next.shape = .cylinder
        }
        return next
    }

    static func movingFace(
        _ bounds: SplatFocusBounds,
        axis index: Int,
        positive: Bool,
        toOffset offset: Float,
        symmetric: Bool,
        minimumExtent: Float
    ) -> SplatFocusBounds {
        guard offset.isFinite else { return bounds }
        var next = bounds
        let axis = Self.axis(index, of: bounds)
        let sign: Float = positive ? 1 : -1
        let half = bounds.halfExtents[index]
        if symmetric {
            next.halfExtents[index] = max(minimumExtent, offset)
            return next
        }
        let span = max(2 * minimumExtent, offset + half)
        next.halfExtents[index] = span / 2
        next.center = bounds.center + axis * sign * (span / 2 - half)
        return next
    }

    static func settingRadius(_ bounds: SplatFocusBounds, to radius: Float, minimumExtent: Float) -> SplatFocusBounds {
        guard radius.isFinite else { return bounds }
        var next = bounds
        let r = max(minimumExtent, radius)
        next.halfExtents.x = r
        next.halfExtents.z = r
        return next
    }

    static func heights(
        of bounds: SplatFocusBounds,
        origin: SIMD3<Float>,
        upReference: SIMD3<Float>? = nil
    ) -> (floor: Float, top: Float) {
        let up = effectiveUp(of: bounds, upReference: upReference)
        let middle = simd_dot(bounds.center - origin, up)
        return (middle - bounds.halfExtents.y, middle + bounds.halfExtents.y)
    }

    static func settingHeights(
        _ bounds: SplatFocusBounds,
        floor: Float,
        top: Float,
        origin: SIMD3<Float>,
        minimumExtent: Float,
        upReference: SIMD3<Float>? = nil
    ) -> SplatFocusBounds {
        guard floor.isFinite, top.isFinite else { return bounds }
        let up = effectiveUp(of: bounds, upReference: upReference)
        let low = min(floor, top)
        let high = max(max(floor, top), low + 2 * minimumExtent)
        var next = bounds
        let current = simd_dot(bounds.center - origin, up)
        next.center = bounds.center + up * ((low + high) / 2 - current)
        next.halfExtents.y = (high - low) / 2
        return next
    }

    static func settingSize(_ bounds: SplatFocusBounds, axis: Int, to length: Float, minimumExtent: Float) -> SplatFocusBounds {
        guard length.isFinite else { return bounds }
        var next = bounds
        next.halfExtents[axis] = max(minimumExtent, length / 2)
        return next
    }

    static func moving(_ bounds: SplatFocusBounds, by offset: SIMD3<Float>) -> SplatFocusBounds {
        guard offset.x.isFinite, offset.y.isFinite, offset.z.isFinite else { return bounds }
        var next = bounds
        next.center += offset
        return next
    }

    static func handlePositions(of bounds: SplatFocusBounds, eye: SIMD3<Float>) -> [(SplatCropHandle, SIMD3<Float>)] {
        let a = axes(of: bounds)
        let c = bounds.center
        let h = bounds.halfExtents
        var handles: [(SplatCropHandle, SIMD3<Float>)] = [(.center, c)]
        switch SplatCropShape(bounds.shape) {
        case .cylinder:
            handles.append((.cylinderTop, c + a.y * h.y))
            handles.append((.cylinderFloor, c - a.y * h.y))
            handles.append((.radius, c + rimDirection(of: bounds, eye: eye) * h.x))
        case .box:
            for index in 0..<3 {
                let axis = index == 0 ? a.x : index == 1 ? a.y : a.z
                handles.append((.face(axis: index, positive: true), c + axis * h[index]))
                handles.append((.face(axis: index, positive: false), c - axis * h[index]))
            }
            handles.append((.yaw, c + a.y * h.y + a.z * h.z))
        }
        return handles
    }

    static func rimDirection(of bounds: SplatFocusBounds, eye: SIMD3<Float>) -> SIMD3<Float> {
        let a = axes(of: bounds)
        guard let toward = towardEye(of: bounds, eye: eye) else { return a.x }
        return simd_normalize(toward + simd_cross(toward, a.y))
    }

    static func towardEye(of bounds: SplatFocusBounds, eye: SIMD3<Float>) -> SIMD3<Float>? {
        let a = axes(of: bounds)
        let offset = eye - bounds.center
        let horizontal = offset - simd_dot(offset, a.y) * a.y
        let length = simd_length(horizontal)
        return length > 1e-6 && length.isFinite ? horizontal / length : nil
    }

    static func outline(of bounds: SplatFocusBounds, eye: SIMD3<Float>, rimSegments: Int = 72) -> [(SIMD3<Float>, SIMD3<Float>)] {
        let a = axes(of: bounds)
        let c = bounds.center
        let h = bounds.halfExtents
        var segments: [(SIMD3<Float>, SIMD3<Float>)] = []
        switch SplatCropShape(bounds.shape) {
        case .cylinder:
            for level: Float in [-1, 1] {
                let middle = c + a.y * (h.y * level)
                for step in 0..<rimSegments {
                    let t0 = Float(step) / Float(rimSegments) * 2 * .pi
                    let t1 = Float(step + 1) / Float(rimSegments) * 2 * .pi
                    segments.append((
                        middle + a.x * (cos(t0) * h.x) + a.z * (sin(t0) * h.z),
                        middle + a.x * (cos(t1) * h.x) + a.z * (sin(t1) * h.z)
                    ))
                }
            }
            let toward = towardEye(of: bounds, eye: eye) ?? a.z
            let side = simd_normalize(simd_cross(a.y, toward))
            for sign: Float in [-1, 1] {
                let rim = side * (sign * h.x)
                segments.append((c + rim - a.y * h.y, c + rim + a.y * h.y))
            }
        case .box:
            let corners = (0..<8).map { bits -> SIMD3<Float> in
                let sx: Float = bits & 1 == 0 ? -1 : 1
                let sy: Float = bits & 2 == 0 ? -1 : 1
                let sz: Float = bits & 4 == 0 ? -1 : 1
                return c + a.x * (sx * h.x) + a.y * (sy * h.y) + a.z * (sz * h.z)
            }
            for i in 0..<8 {
                for bit in [1, 2, 4] where i & bit == 0 {
                    segments.append((corners[i], corners[i | bit]))
                }
            }
        }
        return segments
    }
}

struct SplatRay: Equatable, Sendable {
    var origin: SIMD3<Float>
    var direction: SIMD3<Float>

    init?(through point: CGPoint, viewSize: CGSize, inverseViewProjection: simd_float4x4) {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let x = Float(2 * point.x / viewSize.width - 1)
        let y = Float(1 - 2 * point.y / viewSize.height)
        let near = inverseViewProjection * SIMD4<Float>(x, y, 0, 1)
        let far = inverseViewProjection * SIMD4<Float>(x, y, 0.5, 1)
        guard abs(near.w) > 1e-12, abs(far.w) > 1e-12 else { return nil }
        let a = SIMD3<Float>(near.x, near.y, near.z) / near.w
        let b = SIMD3<Float>(far.x, far.y, far.z) / far.w
        let d = b - a
        let length = simd_length(d)
        guard length.isFinite, length > 0, a.x.isFinite, a.y.isFinite, a.z.isFinite else { return nil }
        origin = a
        direction = d / length
    }

    init(origin: SIMD3<Float>, direction: SIMD3<Float>) {
        self.origin = origin
        self.direction = simd_normalize(direction)
    }
}

enum SplatGizmoMath {
    static let parallelCosine: Float = 0.97
    static let grazingCosine: Float = 0.08

    static func axisParameter(ray: SplatRay, point: SIMD3<Float>, axis: SIMD3<Float>) -> Float? {
        let u = simd_normalize(axis)
        let v = ray.direction
        let b = simd_dot(u, v)
        guard abs(b) < parallelCosine else { return nil }
        let w = point - ray.origin
        let d = simd_dot(u, w)
        let e = simd_dot(v, w)
        let denominator = 1 - b * b
        let t = (b * e - d) / denominator
        return t.isFinite ? t : nil
    }

    static func axisDisplacement(
        startRay: SplatRay,
        currentRay: SplatRay,
        startPoint: CGPoint,
        currentPoint: CGPoint,
        anchor: SIMD3<Float>,
        axis: SIMD3<Float>,
        limit: Float,
        project: (SIMD3<Float>) -> CGPoint?
    ) -> Float {
        let u = simd_normalize(axis)
        let displacement: Float
        if let start = axisParameter(ray: startRay, point: anchor, axis: u),
           let current = axisParameter(ray: currentRay, point: anchor, axis: u) {
            displacement = current - start
        } else {
            displacement = screenDisplacement(
                from: startPoint, to: currentPoint, anchor: anchor, axis: u, project: project
            )
        }
        guard displacement.isFinite else { return 0 }
        return min(max(displacement, -limit), limit)
    }

    static func screenDisplacement(
        from start: CGPoint,
        to current: CGPoint,
        anchor: SIMD3<Float>,
        axis: SIMD3<Float>,
        project: (SIMD3<Float>) -> CGPoint?
    ) -> Float {
        guard let a = project(anchor) else { return 0 }
        let delta = SIMD2<Float>(Float(current.x - start.x), Float(current.y - start.y))
        if let b = project(anchor + axis) {
            let screen = SIMD2<Float>(Float(b.x - a.x), Float(b.y - a.y))
            let pixelsPerUnit = simd_length(screen)
            if pixelsPerUnit > 4 {
                return simd_dot(delta, screen / pixelsPerUnit) / pixelsPerUnit
            }
        } else if let b = project(anchor - axis) {
            let screen = SIMD2<Float>(Float(a.x - b.x), Float(a.y - b.y))
            let pixelsPerUnit = simd_length(screen)
            if pixelsPerUnit > 4 {
                return simd_dot(delta, screen / pixelsPerUnit) / pixelsPerUnit
            }
        }
        return -delta.y / 200
    }

    static func planeIntersection(ray: SplatRay, point: SIMD3<Float>, normal: SIMD3<Float>) -> SIMD3<Float>? {
        let n = simd_normalize(normal)
        var denominator = simd_dot(ray.direction, n)
        let distance = simd_dot(point - ray.origin, n)
        if abs(denominator) < grazingCosine {
            denominator = denominator < 0 ? -grazingCosine : grazingCosine
            if distance * denominator < 0 { denominator = -denominator }
        }
        let t = distance / denominator
        guard t.isFinite, t > 0 else { return nil }
        return ray.origin + ray.direction * t
    }

    static func angle(about axis: SIMD3<Float>, center: SIMD3<Float>, from: SIMD3<Float>, to: SIMD3<Float>) -> Float? {
        let u = simd_normalize(axis)
        func flat(_ p: SIMD3<Float>) -> SIMD3<Float>? {
            let v = p - center
            let f = v - simd_dot(v, u) * u
            let length = simd_length(f)
            return length > 1e-9 && length.isFinite ? f / length : nil
        }
        guard let a = flat(from), let b = flat(to) else { return nil }
        return atan2(simd_dot(simd_cross(a, b), u), simd_dot(a, b))
    }
}

struct SplatTraceTable: Equatable, Sendable {
    static let lowestShare: Float = 0.9
    static let shareStep: Float = 0.001
    static let shares: [Float] = (0...100).map { lowestShare + Float($0) * shareStep }

    let splatCount: Int
    let thresholds: [Float]

    // the viewer and a poster that adopted its scene both ask; the sort over every splat runs once
    static func load(from source: SplatSelectionSource) async throws -> SplatTraceTable {
        let storage = source.sceneStorage
        if let storage, let cached = SplatTraceTableCache.shared.table(for: storage, splatCount: source.splatCount) {
            return cached
        }
        let thresholds = try await source.covarianceTraceQuantiles(at: shares)
        let table = SplatTraceTable(splatCount: source.splatCount, thresholds: thresholds)
        if let storage { SplatTraceTableCache.shared.store(table, for: storage) }
        return table
    }

    static func index(for percentile: Double) -> Int {
        guard percentile.isFinite else { return shares.count - 1 }
        let position = (Float(percentile) - lowestShare) / shareStep
        return min(max(Int(position.rounded()), 0), shares.count - 1)
    }

    func maximumTrace(for percentile: Double) -> Float {
        let index = Self.index(for: percentile)
        guard index < Self.shares.count - 1, index < thresholds.count else { return .infinity }
        return thresholds[index]
    }
}

private final class SplatTraceTableCache: @unchecked Sendable {
    static let shared = SplatTraceTableCache()
    static let capacity = 2

    // weak, so a released scene drops out and its storage can never be mistaken for a new one
    private struct Entry {
        weak var storage: AnyObject?
        let table: SplatTraceTable
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func table(for storage: AnyObject, splatCount: Int) -> SplatTraceTable? {
        lock.withLock {
            entries.first { $0.storage === storage && $0.table.splatCount == splatCount }?.table
        }
    }

    func store(_ table: SplatTraceTable, for storage: AnyObject) {
        lock.withLock {
            entries.removeAll { $0.storage == nil || $0.storage === storage }
            entries.insert(Entry(storage: storage, table: table), at: 0)
            if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
        }
    }
}

struct SplatCleanupFilter {
    static let editingOutsideAlpha: Float = 0.08

    static func filter(
        crop: SplatFocusBounds?,
        isEditing: Bool,
        minimumOpacity: Double,
        maximumTrace: Float
    ) -> SplatFilter {
        var filter = SplatFilter.none
        if let crop {
            var box = crop.cropBox
            if isEditing {
                if !box.analyticClipping {
                    box.edgeSoftness = 0
                    box.footprintSigmas = 0
                }
                box.outsideAlphaScale = editingOutsideAlpha
            }
            filter.cropBox = box
        }
        filter.minimumOpacity = Float(minimumOpacity.isFinite ? max(0, minimumOpacity) : 0)
        filter.maximumCovarianceTrace = maximumTrace
        return filter
    }

    static func settled(_ filter: SplatFilter, crop: SplatFocusBounds?) -> SplatFilter {
        var next = filter
        next.cropBox = crop?.cropBox ?? .disabled
        return next
    }
}

enum SplatCountText {
    static func shown(_ shown: Int, of total: Int) -> String {
        "\(shown.formatted()) of \(total.formatted())"
    }

    static func line(_ count: Int, of total: Int) -> String {
        "\(shown(count, of: total)) splats shown"
    }
}

enum SplatCropDragMapping {
    static let edgeOnPointsPerRadian: Float = 120

    struct Start {
        var handle: SplatCropHandle
        var region: SplatFocusBounds
        var point: CGPoint
        var ray: SplatRay
        var rim: SIMD3<Float>
    }

    static func region(
        from start: Start,
        to point: CGPoint,
        ray: SplatRay,
        option: Bool,
        shift: Bool,
        minimumExtent: Float,
        limit: Float,
        project: (SIMD3<Float>) -> CGPoint?
    ) -> SplatFocusBounds {
        let region = start.region
        let axes = SplatCropEditing.axes(of: region)
        func along(_ axis: SIMD3<Float>) -> Float {
            SplatGizmoMath.axisDisplacement(
                startRay: start.ray, currentRay: ray,
                startPoint: start.point, currentPoint: point,
                anchor: region.center, axis: axis, limit: limit, project: project
            )
        }
        switch start.handle {
        case .center:
            if option {
                return SplatCropEditing.moving(region, by: axes.y * along(axes.y))
            }
            guard let a = SplatGizmoMath.planeIntersection(ray: start.ray, point: region.center, normal: axes.y),
                  let b = SplatGizmoMath.planeIntersection(ray: ray, point: region.center, normal: axes.y) else {
                return region
            }
            var offset = b - a
            offset -= simd_dot(offset, axes.y) * axes.y
            let length = simd_length(offset)
            if length > limit { offset *= limit / length }
            return SplatCropEditing.moving(region, by: offset)
        case .radius:
            let moved = region.halfExtents.x + along(start.rim)
            return SplatCropEditing.settingRadius(region, to: moved, minimumExtent: minimumExtent)
        case .face(let index, let positive):
            let axis = SplatCropEditing.axis(index, of: region) * (positive ? 1 : -1)
            let offset = region.halfExtents[index] + along(axis)
            return SplatCropEditing.movingFace(
                region, axis: index, positive: positive, toOffset: offset,
                symmetric: option, minimumExtent: minimumExtent
            )
        case .yaw:
            let startYaw = SplatCropEditing.yaw(of: region)
            let top = region.center + axes.y * region.halfExtents.y
            var turn = Float(point.x - start.point.x) / edgeOnPointsPerRadian
            if abs(simd_dot(start.ray.direction, axes.y)) >= SplatGizmoMath.grazingCosine,
               abs(simd_dot(ray.direction, axes.y)) >= SplatGizmoMath.grazingCosine,
               let a = SplatGizmoMath.planeIntersection(ray: start.ray, point: top, normal: axes.y),
               let b = SplatGizmoMath.planeIntersection(ray: ray, point: top, normal: axes.y),
               let angle = SplatGizmoMath.angle(about: axes.y, center: top, from: a, to: b) {
                turn = angle
            }
            let yaw = SplatCropEditing.wrappedAngle(startYaw + turn)
            return SplatCropEditing.setting(yaw: shift ? SplatCropEditing.snappedYaw(yaw) : yaw, of: region)
        }
    }
}
