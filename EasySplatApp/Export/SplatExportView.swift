import CoreGraphics
import Foundation
import MetalSplatter
import simd

struct SplatExportView: Sendable, Equatable {
    var pose: ViewerCameraPose
    var pivot: SIMD3<Float>
    var verticalFOV: Float
    var aspectRatio: Float
    var pointSize: CGSize
    var pixelSize: CGSize
    var modelMatrix: simd_float4x4
    var sceneCenter: SIMD3<Float>
    var sceneRadius: Float
    var renderMode: SplatRenderMode
    var filter: SplatFilter
    /// Points-mode square in view points; scaled to the export's pixels per view point.
    var pointSizePoints: Float
    var viewMatrix: simd_float4x4? = nil
    var clip: (near: Float, far: Float)? = nil
    var lockedFrustum: SplatTangentFrustum? = nil
    var subject: SplatExportSubject? = nil
    var usesDisplayUp: Bool = false

    static func == (lhs: SplatExportView, rhs: SplatExportView) -> Bool {
        lhs.pose == rhs.pose && lhs.pivot == rhs.pivot && lhs.verticalFOV == rhs.verticalFOV
            && lhs.aspectRatio == rhs.aspectRatio && lhs.pointSize == rhs.pointSize
            && lhs.pixelSize == rhs.pixelSize && lhs.modelMatrix == rhs.modelMatrix
            && lhs.sceneCenter == rhs.sceneCenter && lhs.sceneRadius == rhs.sceneRadius
            && lhs.renderMode == rhs.renderMode && lhs.filter == rhs.filter
            && lhs.pointSizePoints == rhs.pointSizePoints && lhs.viewMatrix == rhs.viewMatrix
            && lhs.clip?.near == rhs.clip?.near && lhs.clip?.far == rhs.clip?.far
            && lhs.lockedFrustum == rhs.lockedFrustum && lhs.subject == rhs.subject
            && lhs.usesDisplayUp == rhs.usesDisplayUp
    }

    static let up = SIMD3<Float>(0, 1, 0)

    static func verticalFOV(
        keeping verticalFOV: Float,
        from viewAspect: Float,
        into targetAspect: Float
    ) -> Float {
        guard viewAspect.isFinite, targetAspect.isFinite, viewAspect > 0, targetAspect > 0,
              targetAspect < viewAspect else {
            return verticalFOV
        }
        let halfHorizontal = atan(tan(verticalFOV / 2) * viewAspect)
        return 2 * atan(tan(halfHorizontal) / targetAspect)
    }

    func verticalFOV(forWidth width: Int, height: Int) -> Float {
        Self.verticalFOV(
            keeping: verticalFOV,
            from: aspectRatio,
            into: Float(width) / Float(max(height, 1))
        )
    }

    func clipPlanes(eye: SIMD3<Float>, distance: Float) -> (near: Float, far: Float) {
        let radius = max(sceneRadius, 1e-6)
        let near = max(radius * 1e-4, distance * 1e-3)
        let far = max(simd_distance(eye, sceneCenter) + 4 * radius, 8 * radius, near * 1_000)
        return (near, far)
    }

    func shot(
        pose: ViewerCameraPose,
        verticalFOV: Float,
        width: Int,
        height: Int,
        background: OffscreenSplatBackground
    ) -> (camera: OffscreenSplatCamera, options: OffscreenSplatRenderOptions) {
        let isLivePose = pose == self.pose
        let view = isLivePose ? viewMatrix ?? ViewerOverlayGeometry.viewMatrix(for: pose) * modelMatrix
            : ViewerOverlayGeometry.viewMatrix(for: pose) * modelMatrix
        let clip = isLivePose ? self.clip ?? clipPlanes(eye: pose.eye, distance: simd_distance(pose.eye, pivot))
            : clipPlanes(eye: pose.eye, distance: max(simd_distance(pose.eye, pivot), 1e-6))
        let center = view * SIMD4<Float>(sceneCenter, 1)
        let rawScale = pointSize.height.isFinite && pointSize.height > 0 ? Float(height) / Float(pointSize.height) : 1
        let exportPixelsPerPoint = rawScale.isFinite && rawScale > 0 ? min(max(rawScale, 0.25), 8) : 1
        var options = OffscreenSplatRenderOptions(
            renderMode: renderMode,
            filter: filter,
            depthRange: nil,
            pointSize: pointSizePoints * exportPixelsPerPoint,
            background: background
        )
        options.filter.cropBox.outsideAlphaScale = 0
        if renderMode == .depth {
            options.depthRange = .automatic(centerDepth: -center.z, radius: sceneRadius)
        }
        return (
            OffscreenSplatCamera(
                viewMatrix: view,
                verticalFOV: verticalFOV,
                nearZ: clip.near,
                farZ: clip.far,
                frustum: lockedFrustum
            ),
            options
        )
    }
}

extension SplatExportView {
    @MainActor
    init?(viewport: ViewportModel) {
        guard viewport.hasSplat, let renderer = viewport.renderer else { return nil }
        self.init(
            renderer: renderer,
            renderMode: viewport.renderMode,
            filter: viewport.exportFilter,
            pointSizePoints: viewport.pointSizePoints,
            subject: SplatExportSubject.pivoting(viewport.exportSubject, about: viewport.userOrbitPivot)
        )
    }

    @MainActor
    init?(
        renderer: MetalKitSceneRenderer,
        renderMode: SplatRenderMode,
        filter: SplatFilter,
        pointSizePoints: Float,
        subject: SplatExportSubject? = nil
    ) {
        let state = renderer.cameraState
        let camera = renderer.viewportCamera
        let model = renderer.viewOnlyModelMatrix
        let modelDeterminant = simd_determinant(model)
        guard modelDeterminant.isFinite, abs(modelDeterminant) > 1e-12 else { return nil }
        let composed = camera.view * model.inverse
        let composedDeterminant = simd_determinant(composed)
        guard composedDeterminant.isFinite, abs(composedDeterminant) > 1e-12 else { return nil }
        let world = composed.inverse
        let up = SIMD3<Float>(world.columns.1.x, world.columns.1.y, world.columns.1.z)
        let eye = SIMD3<Float>(world.columns.3.x, world.columns.3.y, world.columns.3.z)
        let forward = -SIMD3<Float>(world.columns.2.x, world.columns.2.y, world.columns.2.z)
        let upLength = simd_length(up)
        let forwardLength = simd_length(forward)
        let yScale = camera.projection.columns.1.y
        let xScale = camera.projection.columns.0.x
        guard yScale.isFinite, xScale.isFinite, yScale > 0, xScale > 0,
              eye.x.isFinite, eye.y.isFinite, eye.z.isFinite,
              forward.x.isFinite, forward.y.isFinite, forward.z.isFinite,
              forwardLength.isFinite, forwardLength > 1e-6,
              up.x.isFinite, up.y.isFinite, up.z.isFinite,
              upLength.isFinite, upLength > 1e-6 else { return nil }
        let pose = ViewerCameraPose(eye: eye, forward: forward, up: up / upLength)

        let center = state.sceneCenter
        var pivot = state.target
        let ahead = simd_dot(pivot - eye, forward)
        if !(ahead.isFinite && ahead > 0) || simd_length(simd_cross(pivot - eye, forward)) > ahead * 1e-3 {
            let depth = max(simd_dot(center - eye, forward), state.sceneRadius * 1e-3)
            pivot = eye + forward * depth
        }
        // the native size, not the drawable: that one shrinks while the camera moves
        let native = renderer.nativeDrawableSize
        let isLocked = renderer.lockedPinhole != nil
        let clip = isLocked ? renderer.lockedClipPlanes() : state.clipPlanes
        var pointSize = state.viewportSize
        var pixelSize = native.width > 0 ? native : state.viewportSize
        if let pinhole = renderer.lockedPinhole, native.width > 0, state.viewportSize.width > 0,
           let letterbox = ViewerOverlayGeometry.letterbox(
               viewSize: state.viewportSize,
               pixelsPerPoint: native.width / state.viewportSize.width,
               aspectRatio: pinhole.aspectRatio
           ) {
            pixelSize = CGSize(width: CGFloat(letterbox.pixelWidth), height: CGFloat(letterbox.pixelHeight))
            pointSize = letterbox.points.size
        }
        self.init(
            pose: pose,
            pivot: pivot,
            verticalFOV: isLocked ? 2 * atan(1 / yScale) : state.effectiveVerticalFOV,
            aspectRatio: yScale / xScale,
            pointSize: pointSize,
            pixelSize: pixelSize,
            modelMatrix: model,
            sceneCenter: center,
            sceneRadius: state.sceneRadius,
            renderMode: renderMode,
            filter: filter,
            pointSizePoints: pointSizePoints,
            viewMatrix: camera.view,
            clip: (clip.near, clip.far),
            lockedFrustum: renderer.lockedPinhole.flatMap {
                SplatTangentFrustum(projection: camera.projection, pictureAspect: $0.aspectRatio)
            },
            subject: subject ?? SplatExportSubject.make(
                focus: nil,
                convergence: renderer.subjectRegion,
                sceneBounds: ViewerSceneBounds(center: center, radius: state.sceneRadius),
                sceneUp: ViewerSceneLevel.canonicalUp
            ),
            usesDisplayUp: renderer.isViewOnlyFlipActive || !renderer.leveling.isLevel
        )
    }
}

struct SplatExportSubject: Sendable, Equatable {
    static let ringSamples = 16
    static let ringLatitudes: [Float] = [-1, -0.5, 0, 0.5, 1].map { $0 * .pi / 3 }

    var center: SIMD3<Float>
    var up: SIMD3<Float>
    var points: [SIMD3<Float>]
    var isFocusRegion = false

    static func pivoting(_ subject: SplatExportSubject?, about pivot: SIMD3<Float>?) -> SplatExportSubject? {
        guard let pivot, subject?.isFocusRegion != true,
              pivot.x.isFinite, pivot.y.isFinite, pivot.z.isFinite else { return subject }
        return SplatExportSubject(center: pivot, up: subject?.up ?? ViewerSceneLevel.canonicalUp, points: [pivot])
    }

    static func make(
        focus: SplatFocusBounds?,
        convergence: ViewerSceneBounds?,
        sceneBounds: ViewerSceneBounds?,
        sceneUp: SIMD3<Float>
    ) -> SplatExportSubject? {
        let length = simd_length(sceneUp)
        let up = length.isFinite && length > 1e-6 ? sceneUp / length : ViewerSceneLevel.canonicalUp
        if let focus, focus.isUsable {
            return SplatExportSubject(center: focus.center, up: up, points: outline(of: focus), isFocusRegion: true)
        }
        for sphere in [convergence, sceneBounds].compactMap({ $0 }) where isUsable(sphere) {
            let (e1, e2) = SplatCaptureClassifier.basis(perpendicularTo: up)
            let axes = simd_quatf(simd_float3x3(columns: (e2, up, e1)))
            return SplatExportSubject(
                center: sphere.center,
                up: up,
                points: ellipsoid(center: sphere.center, halfExtents: SIMD3(repeating: sphere.radius), rotation: axes)
            )
        }
        return nil
    }

    private static func outline(of region: SplatFocusBounds) -> [SIMD3<Float>] {
        let h = region.halfExtents
        switch region.shape {
        case .box:
            return (0..<8).map { corner in
                let sign = SIMD3<Float>(
                    corner & 1 == 0 ? -1 : 1,
                    corner & 2 == 0 ? -1 : 1,
                    corner & 4 == 0 ? -1 : 1
                )
                return region.center + region.rotation.act(sign * h)
            }
        case .cylinder:
            return [-h.y, h.y].flatMap { height in
                (0..<ringSamples).map { index in
                    let angle = 2 * Float.pi * Float(index) / Float(ringSamples)
                    let local = SIMD3(h.x * cos(angle), height, h.z * sin(angle))
                    return region.center + region.rotation.act(local)
                }
            }
        case .ellipsoid:
            return ellipsoid(center: region.center, halfExtents: h, rotation: region.rotation)
        }
    }

    private static func ellipsoid(
        center: SIMD3<Float>,
        halfExtents: SIMD3<Float>,
        rotation: simd_quatf
    ) -> [SIMD3<Float>] {
        var local: [SIMD3<Float>] = [SIMD3(0, 1, 0), SIMD3(0, -1, 0)]
        for latitude in ringLatitudes {
            for index in 0..<ringSamples {
                let angle = 2 * Float.pi * Float(index) / Float(ringSamples)
                local.append(SIMD3(cos(latitude) * cos(angle), sin(latitude), cos(latitude) * sin(angle)))
            }
        }
        return local.map { center + rotation.act($0 * halfExtents) }
    }

    private static func isUsable(_ sphere: ViewerSceneBounds) -> Bool {
        sphere.center.x.isFinite && sphere.center.y.isFinite && sphere.center.z.isFinite
            && sphere.radius.isFinite && sphere.radius > 0
    }

    static func transform(_ point: SIMD3<Float>, by matrix: simd_float4x4) -> SIMD3<Float> {
        let p = matrix * SIMD4<Float>(point, 1)
        return SIMD3(p.x, p.y, p.z) / (p.w != 0 ? p.w : 1)
    }

    static func direction(_ vector: SIMD3<Float>, by matrix: simd_float4x4) -> SIMD3<Float>? {
        let v = matrix * SIMD4<Float>(vector, 0)
        let d = SIMD3(v.x, v.y, v.z)
        let length = simd_length(d)
        return length.isFinite && length > 1e-6 ? d / length : nil
    }
}

enum SplatCameraMove: String, CaseIterable, Codable, Sendable {
    case orbit
    case swing
    case dollyIn

    static let swingAmplitude: Float = .pi / 6
    static let dollyFraction: Float = 0.35

    var loops: Bool { self != .dollyIn }

    func time(ofFrame index: Int, count: Int) -> Float {
        guard count > 1 else { return 0 }
        return loops
            ? Float(index) / Float(count)
            : Float(index) / Float(count - 1)
    }

    func pose(
        at t: Float,
        from start: ViewerCameraPose,
        pivot: SIMD3<Float>,
        up: SIMD3<Float> = SplatExportView.up
    ) -> ViewerCameraPose {
        var t = min(max(t, 0), 1)
        if loops, t == 1 { t = 0 }
        switch self {
        case .orbit:
            return Self.turn(start, about: pivot, axis: up, by: 2 * .pi * t)
        case .swing:
            return Self.turn(start, about: pivot, axis: up, by: Self.swingAmplitude * sin(2 * .pi * t))
        case .dollyIn:
            let eased = 0.5 - 0.5 * cos(.pi * t)
            var pose = start
            pose.eye = start.eye + (pivot - start.eye) * (Self.dollyFraction * eased)
            return pose
        }
    }

    private static func turn(
        _ pose: ViewerCameraPose,
        about pivot: SIMD3<Float>,
        axis: SIMD3<Float>,
        by angle: Float
    ) -> ViewerCameraPose {
        let wrapped = angle.truncatingRemainder(dividingBy: 2 * .pi)
        guard abs(wrapped) > 1e-6, abs(abs(wrapped) - 2 * .pi) > 1e-6 else { return pose }
        let rotation = simd_quatf(angle: wrapped, axis: simd_normalize(axis))
        return ViewerCameraPose(
            eye: pivot + rotation.act(pose.eye - pivot),
            forward: rotation.act(pose.forward),
            up: rotation.act(pose.up)
        )
    }
}

struct SplatCameraPath: Sendable, Equatable {
    static let framingMargin: Float = 0.04
    static let framingSamples = 128

    var move: SplatCameraMove
    var view: SplatExportView
    var verticalFOV: Float
    var start: ViewerCameraPose
    var pivot: SIMD3<Float>
    var axis: SIMD3<Float>

    init(move: SplatCameraMove, view: SplatExportView, width: Int, height: Int) {
        self.move = move
        verticalFOV = view.verticalFOV(forWidth: width, height: height)
        var view = view
        if view.lockedFrustum != nil {
            view.lockedFrustum = nil
            view.clip = nil
        }
        let model = view.modelMatrix
        let subject = view.subject ?? SplatExportSubject.make(
            focus: nil,
            convergence: nil,
            sceneBounds: ViewerSceneBounds(center: view.sceneCenter, radius: view.sceneRadius),
            sceneUp: ViewerSceneLevel.canonicalUp
        )
        if let subject {
            let pivot = SplatExportSubject.transform(subject.center, by: model)
            let axis = (view.usesDisplayUp || Self.hasNonIdentityRotation(model))
                ? SplatExportView.up
                : (SplatExportSubject.direction(subject.up, by: model) ?? SplatExportView.up)
            let points = subject.points.map { SplatExportSubject.transform($0, by: model) }
            self.pivot = pivot
            self.axis = axis
            start = Self.framedStart(
                move: move,
                from: view.pose,
                pivot: pivot,
                axis: axis,
                points: points,
                verticalFOV: verticalFOV,
                aspect: Float(width) / Float(max(height, 1))
            )
            if view.pivot != pivot {
                view.pivot = pivot
                view.clip = nil
            }
        } else {
            pivot = view.pivot
            axis = SplatExportView.up
            start = view.pose
        }
        self.view = view
    }

    private static func hasNonIdentityRotation(_ matrix: simd_float4x4) -> Bool {
        let c0 = SIMD3<Float>(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z)
        let c1 = SIMD3<Float>(matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z)
        let c2 = SIMD3<Float>(matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z)
        return simd_distance_squared(c0, SIMD3<Float>(1, 0, 0)) > 1e-8
            || simd_distance_squared(c1, SIMD3<Float>(0, 1, 0)) > 1e-8
            || simd_distance_squared(c2, SIMD3<Float>(0, 0, 1)) > 1e-8
    }

    func shot(at t: Float) -> (pose: ViewerCameraPose, verticalFOV: Float) {
        (move.pose(at: t, from: start, pivot: pivot, up: axis), verticalFOV)
    }

    static func framedStart(
        move: SplatCameraMove,
        from current: ViewerCameraPose,
        pivot: SIMD3<Float>,
        axis: SIMD3<Float>,
        points: [SIMD3<Float>],
        verticalFOV: Float,
        aspect: Float,
        margin: Float = framingMargin
    ) -> ViewerCameraPose {
        let offset = current.eye - pivot
        var distance = simd_length(offset)
        let outward = distance > 1e-6 && distance.isFinite ? offset / distance : -simd_normalize(current.forward)
        if !distance.isFinite { distance = 0 }
        let forward = -outward
        let up = ViewerCaptureOpening.levelUp(for: forward, sceneUp: axis, fallback: current.up)
        let unit = ViewerCameraPose(eye: pivot + outward, forward: forward, up: up)

        let tanY = tan(verticalFOV / 2) * (1 - margin)
        let tanX = tan(verticalFOV / 2) * max(aspect, 1e-3) * (1 - margin)
        var required: Float = 0
        if tanX > 0, tanY > 0, tanX.isFinite, tanY.isFinite {
            for index in 0...framingSamples {
                let t = Float(index) / Float(framingSamples)
                let pose = move.pose(at: t, from: unit, pivot: pivot, up: axis)
                let reach = simd_distance(pose.eye, pivot)
                guard reach > 1e-6 else { continue }
                let back = (pose.eye - pivot) / reach
                let right = simd_normalize(simd_cross(pose.forward, pose.up))
                let upward = simd_cross(right, pose.forward)
                for point in points {
                    let q = point - pivot
                    let depth = max(abs(simd_dot(q, right)) / tanX, abs(simd_dot(q, upward)) / tanY)
                    required = max(required, (simd_dot(q, back) + depth) / reach)
                }
            }
        }
        distance = max(distance, required.isFinite ? required : 0)
        guard distance > 1e-6 else { return current }
        return ViewerCameraPose(eye: pivot + outward * distance, forward: forward, up: up)
    }
}
