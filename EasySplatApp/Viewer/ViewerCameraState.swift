import Foundation
import simd

struct ViewerOpeningCamera: Equatable, Sendable {
    let eye: SIMD3<Float>
    let forward: SIMD3<Float>
    let up: SIMD3<Float>
    let verticalFOVRadians: Float
    var orbitDistance: Float? = nil
    var subject: [SIMD3<Float>] = []
}

struct ViewerCameraPose: Equatable, Sendable {
    var eye: SIMD3<Float>
    var forward: SIMD3<Float>
    var up: SIMD3<Float>
}

struct ViewerClipPlanes: Equatable, Sendable {
    let near: Float
    let far: Float
}

struct ViewerCameraState: Equatable, Sendable {
    private static let defaultOpeningDirection = SIMD3<Float>(0, 0, -1)
    private static let defaultVerticalFOV = Float(65 * Double.pi / 180)
    private static let minimumPitchClearance: Float = 0.001
    private static let minimumRadius: Float = 1e-12
    private static let maximumRadius = Float.greatestFiniteMagnitude / 100_000
    private static let maximumCoordinateMagnitude = Float.greatestFiniteMagnitude / 16
    private static let minimumFOV: Float = 0.001
    private static let maximumFOV = Float.pi - minimumFOV
    private static let maximumViewportDimension: CGFloat = 1_000_000
    private static let scrollZoomCoefficient: Float = 0.02
    private static let keyboardZoomFactor: Float = 0.85
    private static let maximumZoomOutFromFit: Float = 32
    // past this a very wide window narrows the vertical field instead of stretching the edges
    static let maximumHorizontalFOV: Float = 110 * .pi / 180

    private(set) var target: SIMD3<Float>
    private(set) var yaw: Float
    private(set) var pitch: Float
    private(set) var roll: Float
    private(set) var distance: Float
    private(set) var sceneCenter: SIMD3<Float>
    private(set) var sceneRadius: Float
    private(set) var openingDirection: SIMD3<Float>
    private(set) var viewportSize: CGSize
    private(set) var verticalFOV: Float
    private(set) var interactionRevision: UInt64

    private var homeTarget: SIMD3<Float>
    private var framingMode: FramingMode = .manual

    private struct FitSubject: Equatable, Sendable {
        var region: ViewerSceneBounds?
        var points: [SIMD3<Float>] = []
    }

    private enum FramingMode: Equatable, Sendable {
        case manual
        case automaticFit(FitSubject)
        case automaticOpening(ViewerOpeningCamera)
    }
    private var homeCamera: ViewerOpeningCamera?

    init(
        target: SIMD3<Float> = .zero,
        sceneRadius: Float = 1,
        openingDirection: SIMD3<Float> = SIMD3<Float>(0, 0, -1),
        viewportSize: CGSize = CGSize(width: 1, height: 1),
        verticalFOV: Float = Float(65 * Double.pi / 180),
        yaw: Float? = nil,
        pitch: Float? = nil,
        roll: Float = 0,
        distance: Float? = nil,
        interactionRevision: UInt64 = 0
    ) {
        let safeTarget = Self.isRepresentablePosition(target) ? target : .zero
        let safeRadius = Self.sanitizedRadius(sceneRadius)
        let safeViewport = Self.sanitizedViewport(viewportSize)
        let safeVerticalFOV = Self.sanitizedFOV(verticalFOV)
        let opening = Self.orientation(for: openingDirection)
        let safeYaw = yaw.flatMap(Self.sanitizedYaw) ?? opening.yaw
        let safePitch = pitch.flatMap(Self.sanitizedPitch) ?? opening.pitch

        self.target = safeTarget
        self.yaw = safeYaw
        self.pitch = safePitch
        self.roll = roll.isFinite ? roll : 0
        self.sceneCenter = safeTarget
        self.sceneRadius = safeRadius
        self.openingDirection = opening.direction
        self.viewportSize = safeViewport
        self.verticalFOV = safeVerticalFOV
        self.interactionRevision = interactionRevision
        self.homeTarget = safeTarget
        self.framingMode = distance == nil ? .automaticFit(FitSubject()) : .manual
        self.homeCamera = nil

        let fitted = Self.fittedDistance(
            radius: safeRadius,
            verticalFOV: safeVerticalFOV,
            viewportSize: safeViewport
        )
        self.distance = Self.clampedDistance(
            distance.flatMap { $0.isFinite ? $0 : nil } ?? fitted,
            radius: safeRadius
        )
    }

    /// The vertical field the free camera draws with: `verticalFOV`, narrowed only when the window is so
    /// wide that the horizontal field would pass `maximumHorizontalFOV`. `verticalFOV` stays as stored.
    var effectiveVerticalFOV: Float {
        Self.effectiveVerticalFOV(verticalFOV, viewportSize: viewportSize)
    }

    var horizontalFOV: Float {
        Self.horizontalFOV(verticalFOV: effectiveVerticalFOV, viewportSize: viewportSize)
    }

    var fittedDistance: Float {
        fittedDistance(radius: sceneRadius, verticalFOV: verticalFOV)
    }

    var framing: (verticalFOV: Float, aspectRatio: Float) {
        let size = Self.sanitizedViewport(viewportSize)
        return (effectiveVerticalFOV, Float(size.width / size.height))
    }

    var projectionMatrix: simd_float4x4 { projectionMatrix(clampsWideField: true) }

    /// unclamped only for flights into and out of a photo's letterbox, which shows its whole field
    func projectionMatrix(clampsWideField: Bool) -> simd_float4x4 {
        let aspect = Float(max(viewportSize.width / viewportSize.height, 0.001))
        let clip = clipPlanes
        return matrix_perspective_right_hand(
            fovyRadians: clampsWideField ? effectiveVerticalFOV : verticalFOV,
            aspectRatio: aspect,
            nearZ: clip.near,
            farZ: clip.far
        )
    }

    var panWorldUnitsPerPixel: Float {
        Self.saturatedFloat(
            2 * Double(distance)
                * tan(Double(effectiveVerticalFOV) / 2)
                / Double(viewportSize.height)
        )
    }

    var clipPlanes: ViewerClipPlanes {
        let near = max(sceneRadius * 1e-4, distance * 1e-3)
        let cameraToSceneCenter = Self.distance(
            from: target,
            offsetBy: -forwardDirection * distance,
            to: sceneCenter
        )
        let far = Self.saturatedFloat(
            max(
                cameraToSceneCenter + 4 * Double(sceneRadius),
                8 * Double(sceneRadius),
                Double(near) * 1_000
            )
        )
        return ViewerClipPlanes(near: near, far: far)
    }

    var forwardDirection: SIMD3<Float> {
        Self.forwardDirection(yaw: yaw, pitch: pitch)
    }

    var rightDirection: SIMD3<Float> {
        let right = SIMD3<Float>(cos(yaw), 0, sin(yaw))
        let up = simd_normalize(simd_cross(right, forwardDirection))
        return right * cos(roll) + up * sin(roll)
    }

    var upDirection: SIMD3<Float> {
        simd_normalize(simd_cross(rightDirection, forwardDirection))
    }

    var cameraPosition: SIMD3<Float> {
        let position = target - forwardDirection * distance
        return Self.isFinite(position) ? position : target
    }

    var pose: ViewerCameraPose {
        ViewerCameraPose(eye: cameraPosition, forward: forwardDirection, up: upDirection)
    }

    mutating func updateViewportSize(_ size: CGSize) {
        let safeSize = Self.sanitizedViewport(size)
        guard safeSize != viewportSize else { return }
        viewportSize = safeSize
        switch framingMode {
        case .automaticFit(let subject):
            if let region = subject.region {
                fit(region: region, subject: subject.points, recordsInteraction: false)
            } else {
                distance = fittedDistance
            }
        case .automaticOpening(let opening):
            // dont clobber homeCamera on window resize or Reset breaks
            let home = homeCamera
            _ = applyOpeningCamera(opening, ifInteractionRevisionMatches: interactionRevision)
            homeCamera = home
        case .manual:
            break
        }
    }

    mutating func orbit(deltaYaw: Float, deltaPitch: Float) {
        guard deltaYaw.isFinite, deltaPitch.isFinite else { return }
        let rotated = rotatedLookDelta(deltaYaw: deltaYaw, deltaPitch: deltaPitch)
        let nextYaw = Self.sanitizedYaw(yaw + rotated.yaw) ?? yaw
        let nextPitch = Self.sanitizedPitch(pitch + rotated.pitch) ?? pitch
        guard nextYaw != yaw || nextPitch != pitch else { return }
        yaw = nextYaw
        pitch = nextPitch
        recordInteraction()
    }

    mutating func freeLook(deltaYaw: Float, deltaPitch: Float) {
        guard deltaYaw.isFinite, deltaPitch.isFinite else { return }
        let rotated = rotatedLookDelta(deltaYaw: deltaYaw, deltaPitch: deltaPitch)
        let nextYaw = Self.sanitizedYaw(yaw + rotated.yaw) ?? yaw
        let nextPitch = Self.sanitizedPitch(pitch + rotated.pitch) ?? pitch
        guard nextYaw != yaw || nextPitch != pitch else { return }
        let position = cameraPosition
        let nextForward = Self.forwardDirection(yaw: nextYaw, pitch: nextPitch)
        let nextTarget = position + nextForward * distance
        guard Self.isRepresentablePosition(nextTarget) else { return }
        yaw = nextYaw
        pitch = nextPitch
        target = nextTarget
        recordInteraction()
    }

    // rotate mouse deltas by camera roll so upside-down orbit doesnt feel backwards
    private func rotatedLookDelta(deltaYaw: Float, deltaPitch: Float) -> (yaw: Float, pitch: Float) {
        guard roll != 0 else { return (deltaYaw, deltaPitch) }
        let cosine = cos(roll)
        let sine = sin(roll)
        return (
            deltaYaw * cosine - deltaPitch * sine,
            deltaYaw * sine + deltaPitch * cosine
        )
    }

    mutating func clearRoll() {
        if case .automaticOpening(let opening) = framingMode {
            let forward = Self.orientation(for: opening.forward).direction
            framingMode = .automaticOpening(ViewerOpeningCamera(
                eye: opening.eye,
                forward: forward,
                up: ViewerCaptureOpening.levelUp(
                    for: forward,
                    sceneUp: SIMD3<Float>(0, 1, 0),
                    fallback: opening.up
                ),
                verticalFOVRadians: opening.verticalFOVRadians,
                orbitDistance: opening.orbitDistance,
                subject: opening.subject
            ))
        }
        guard roll != 0 else { return }
        roll = 0
    }

    mutating func flyTranslate(_ delta: SIMD3<Float>) {
        guard Self.isFinite(delta), delta != .zero else { return }
        let nextTarget = target + delta
        guard Self.isRepresentablePosition(nextTarget) else { return }
        let range = Self.distance(from: nextTarget, offsetBy: .zero, to: sceneCenter)
        if range > Double(sceneRadius) * 10_000 {
            let currentRange = Self.distance(from: target, offsetBy: .zero, to: sceneCenter)
            guard range < currentRange else { return }
        }
        target = nextTarget
        recordInteraction()
    }

    mutating func pan(screenDelta: SIMD2<Float>) {
        guard screenDelta.x.isFinite, screenDelta.y.isFinite else { return }
        let scale = panWorldUnitsPerPixel
        let translation = rightDirection * (-screenDelta.x * scale)
            + upDirection * (screenDelta.y * scale)
        let nextTarget = target + translation
        guard Self.isFinite(translation), translation != .zero,
              Self.isRepresentablePosition(nextTarget) else { return }
        target = nextTarget
        recordInteraction()
    }

    mutating func zoomIn(anchoredAt pointer: CGPoint? = nil) {
        zoom(by: Self.keyboardZoomFactor, anchoredAt: pointer)
    }

    mutating func zoomOut(anchoredAt pointer: CGPoint? = nil) {
        zoom(by: 1 / Self.keyboardZoomFactor, anchoredAt: pointer)
    }

    mutating func zoomByScroll(delta: Float, anchoredAt pointer: CGPoint? = nil) {
        guard delta.isFinite else { return }
        // A wheel can deliver a whole page in one event.
        let step = -log(Self.keyboardZoomFactor)
        zoom(byExponent: min(step, max(-step, delta * Self.scrollZoomCoefficient)), anchoredAt: pointer)
    }

    mutating func zoomByPinch(magnification: Float, anchoredAt pointer: CGPoint? = nil) {
        guard magnification.isFinite else { return }
        zoom(byExponent: -magnification, anchoredAt: pointer)
    }

    static let fitMargin: Float = 1.1

    mutating func fit(region: ViewerSceneBounds? = nil, subject: [SIMD3<Float>] = []) {
        fit(region: region, subject: subject, recordsInteraction: true)
    }

    private mutating func fit(region: ViewerSceneBounds?, subject: [SIMD3<Float>], recordsInteraction: Bool) {
        let framing = Self.fitFraming(region: region, sceneCenter: sceneCenter, sceneRadius: sceneRadius)
        let sphereDistance = fittedDistance(radius: framing.radius, verticalFOV: verticalFOV)
        let subjectDistance = region == nil ? nil : Self.distanceShowing(
            subject,
            from: framing.center,
            forward: forwardDirection,
            right: rightDirection,
            up: upDirection,
            tangents: fitTangents
        )
        let nextDistance = Self.clampedDistance(subjectDistance ?? sphereDistance, radius: sceneRadius)
        if target != framing.center || distance != nextDistance {
            target = framing.center
            distance = nextDistance
            if recordsInteraction { recordInteraction() }
        }
        framingMode = .automaticFit(FitSubject(region: region, points: subject))
    }

    private var fitTangents: SIMD2<Float> {
        SIMD2(tan(horizontalFOV / 2), tan(effectiveVerticalFOV / 2)) / Self.fitMargin
    }

    static func distanceShowing(
        _ subject: [SIMD3<Float>],
        from pivot: SIMD3<Float>,
        forward: SIMD3<Float>,
        right: SIMD3<Float>,
        up: SIMD3<Float>,
        tangents: SIMD2<Float>
    ) -> Float? {
        guard tangents.x > 0, tangents.y > 0, tangents.x.isFinite, tangents.y.isFinite else { return nil }
        var required: Float?
        for point in subject where isFinite(point) {
            let offset = point - pivot
            let across = max(abs(simd_dot(offset, right)) / tangents.x, abs(simd_dot(offset, up)) / tangents.y)
            let needed = across - simd_dot(offset, forward)
            guard needed.isFinite else { continue }
            required = max(required ?? needed, needed)
        }
        guard let required, required > 0 else { return nil }
        return required
    }

    static func fitFraming(
        region: ViewerSceneBounds?,
        sceneCenter: SIMD3<Float>,
        sceneRadius: Float
    ) -> ViewerSceneBounds {
        guard let region, isRepresentablePosition(region.center),
              region.radius.isFinite, region.radius > 0 else {
            return ViewerSceneBounds(center: sceneCenter, radius: sceneRadius)
        }
        return ViewerSceneBounds(center: region.center, radius: min(region.radius, sceneRadius))
    }

    mutating func reset(to home: ViewerOpeningCamera?) {
        if let home { homeCamera = home }
        reset()
    }

    mutating func reset() {
        if let homeCamera {
            let previous = self
            let applied = applyOpeningCamera(homeCamera, ifInteractionRevisionMatches: interactionRevision)
            if self != previous { recordInteraction() }
            if applied { framingMode = .automaticOpening(homeCamera) }
            return
        }
        let opening = Self.orientation(for: openingDirection)
        let nextDistance = fittedDistance
        if target != homeTarget
            || yaw != opening.yaw
            || pitch != opening.pitch
            || roll != 0
            || distance != nextDistance
        {
            target = homeTarget
            yaw = opening.yaw
            pitch = opening.pitch
            roll = 0
            distance = nextDistance
            recordInteraction()
        }
        framingMode = .automaticFit(FitSubject())
    }

    mutating func adoptLeveling(
        openingDirection nextOpeningDirection: SIMD3<Float>,
        homeCamera nextHomeCamera: ViewerOpeningCamera?
    ) {
        openingDirection = Self.orientation(for: nextOpeningDirection).direction
        homeCamera = nextHomeCamera
        framingMode = .manual
    }

    mutating func clearHomeCamera(
        openingDirection nextOpeningDirection: SIMD3<Float>,
        homeTarget nextHomeTarget: SIMD3<Float>
    ) {
        homeCamera = nil
        if case .automaticOpening = framingMode {
            framingMode = .manual
        }
        openingDirection = Self.orientation(for: nextOpeningDirection).direction
        if Self.isRepresentablePosition(nextHomeTarget) {
            homeTarget = nextHomeTarget
        }
    }

    @discardableResult
    mutating func applyViewOnlyPose(
        target nextTarget: SIMD3<Float>,
        forwardDirection nextForwardDirection: SIMD3<Float>,
        openingDirection nextOpeningDirection: SIMD3<Float>,
        upDirection: SIMD3<Float>? = nil,
        openingCamera: ViewerOpeningCamera? = nil
    ) -> Bool {
        guard Self.isRepresentablePosition(nextTarget),
              Self.isUsableDirection(nextForwardDirection),
              Self.isUsableDirection(nextOpeningDirection) else {
            return false
        }

        let nextView = Self.orientation(for: nextForwardDirection)
        let nextOpening = Self.orientation(for: nextOpeningDirection)
        let nextRoll: Float
        if let upDirection {
            guard let roll = Self.roll(forward: nextView.direction, up: upDirection) else { return false }
            nextRoll = roll
        } else {
            nextRoll = 0
        }
        let preservedFramingMode: FramingMode = if case .automaticFit(let subject) = framingMode,
            subject.region == nil, subject.points.isEmpty {
            .automaticFit(subject)
        } else {
            .manual
        }

        target = nextTarget
        yaw = nextView.yaw
        pitch = nextView.pitch
        roll = nextRoll
        openingDirection = nextOpening.direction
        homeCamera = openingCamera
        recordInteraction()
        framingMode = preservedFramingMode
        return true
    }

    static func stableHorizontalHeading(for direction: SIMD3<Float>) -> SIMD3<Float> {
        let represented = orientation(for: direction).direction
        let horizontal = SIMD3<Float>(represented.x, 0, represented.z)
        let lengthSquared = simd_length_squared(horizontal)
        guard lengthSquared.isFinite, lengthSquared > 0 else {
            return SIMD3<Float>(0, 0, -1)
        }
        return horizontal / sqrt(lengthSquared)
    }

    static func canRepresentSceneBounds(center: SIMD3<Float>, radius: Float) -> Bool {
        isRepresentablePosition(center) && isRepresentableRadius(radius)
    }

    @discardableResult
    mutating func applyBounds(
        center: SIMD3<Float>,
        radius: Float,
        openingDirection: SIMD3<Float>?,
        ifInteractionRevisionMatches expectedRevision: UInt64
    ) -> Bool {
        guard interactionRevision == expectedRevision,
              Self.isRepresentablePosition(center),
              Self.isRepresentableRadius(radius)
        else { return false }

        let opening = Self.orientation(for: openingDirection ?? Self.defaultOpeningDirection)
        target = center
        homeTarget = center
        sceneCenter = center
        sceneRadius = Self.sanitizedRadius(radius)
        self.openingDirection = opening.direction
        yaw = opening.yaw
        pitch = opening.pitch
        roll = 0
        homeCamera = nil
        distance = fittedDistance
        framingMode = .automaticFit(FitSubject())
        return true
    }

    @discardableResult
    mutating func adoptBoundsPreservingView(
        center: SIMD3<Float>,
        radius: Float,
        openingDirection: SIMD3<Float>?
    ) -> Bool {
        guard Self.isRepresentablePosition(center), Self.isRepresentableRadius(radius) else {
            return false
        }
        let opening = Self.orientation(for: openingDirection ?? Self.defaultOpeningDirection)
        let nextRadius = Self.sanitizedRadius(radius)
        guard let nextTarget = Self.rebasedTarget(
            target,
            fromCenter: sceneCenter,
            fromRadius: sceneRadius,
            toCenter: center,
            toRadius: nextRadius
        ) else { return false }
        let relativeDistance = Double(distance) / Double(sceneRadius)
        let scaledDistance = Self.saturatedFloat(relativeDistance * Double(nextRadius))

        target = nextTarget
        homeTarget = center
        sceneCenter = center
        sceneRadius = nextRadius
        distance = Self.clampedDistance(scaledDistance, radius: nextRadius)
        self.openingDirection = opening.direction
        homeCamera = nil
        framingMode = .manual
        return true
    }

    @discardableResult
    mutating func applyOpeningCamera(
        _ camera: ViewerOpeningCamera,
        ifInteractionRevisionMatches expectedRevision: UInt64
    ) -> Bool {
        guard Self.isRepresentablePosition(camera.eye),
              Self.isUsableDirection(camera.forward),
              let nextRoll = Self.roll(forward: camera.forward, up: camera.up),
              camera.verticalFOVRadians.isFinite,
              camera.verticalFOVRadians > Self.minimumFOV,
              camera.verticalFOVRadians < Self.maximumFOV else { return false }
        let opening = Self.orientation(for: camera.forward)
        let orbitDistance = camera.orbitDistance.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let depth = orbitDistance ?? simd_dot(sceneCenter - camera.eye, opening.direction)
        let framedDepth = orbitDistance.map { distance in
            let pivot = camera.eye + opening.direction * distance
            let up = simd_normalize(camera.up - simd_dot(camera.up, opening.direction) * opening.direction)
            let drawnFOV = Self.effectiveVerticalFOV(camera.verticalFOVRadians, viewportSize: viewportSize)
            let tangents = SIMD2(
                tan(Self.horizontalFOV(verticalFOV: drawnFOV, viewportSize: viewportSize) / 2),
                tan(drawnFOV / 2)
            ) / Self.fitMargin
            if let shown = Self.distanceShowing(
                camera.subject,
                from: pivot,
                forward: opening.direction,
                right: simd_normalize(simd_cross(opening.direction, up)),
                up: up,
                tangents: tangents
            ) {
                return shown
            }
            let radius = distance * sin(camera.verticalFOVRadians / 2) / Self.fitMargin
            return max(distance, fittedDistance(radius: radius, verticalFOV: camera.verticalFOVRadians))
        } ?? depth
        let nextDistance = Self.clampedDistance(
            framedDepth.isFinite && framedDepth > 0 ? framedDepth : sceneRadius,
            radius: sceneRadius
        )
        let nextTarget = orbitDistance.map { camera.eye + opening.direction * $0 }
            ?? camera.eye + opening.direction * nextDistance
        guard Self.isRepresentablePosition(nextTarget) else { return false }
        homeCamera = camera
        guard interactionRevision == expectedRevision else { return false }
        target = nextTarget
        homeTarget = nextTarget
        openingDirection = opening.direction
        yaw = opening.yaw
        pitch = opening.pitch
        roll = nextRoll
        distance = nextDistance
        verticalFOV = camera.verticalFOVRadians
        framingMode = .automaticOpening(camera)
        return true
    }

    @discardableResult
    mutating func applyPose(
        _ pose: ViewerCameraPose,
        verticalFOV nextVerticalFOV: Float? = nil
    ) -> Bool {
        guard Self.isRepresentablePosition(pose.eye),
              Self.isUsableDirection(pose.forward),
              let nextRoll = Self.roll(forward: pose.forward, up: pose.up) else { return false }
        if let nextVerticalFOV {
            guard nextVerticalFOV.isFinite,
                  nextVerticalFOV > Self.minimumFOV,
                  nextVerticalFOV < Self.maximumFOV else { return false }
        }
        let view = Self.orientation(for: pose.forward)
        let depth = simd_dot(sceneCenter - pose.eye, view.direction)
        let nextDistance = Self.clampedDistance(
            depth.isFinite && depth > 0 ? depth : distance,
            radius: sceneRadius
        )
        let nextTarget = pose.eye + view.direction * nextDistance
        guard Self.isRepresentablePosition(nextTarget) else { return false }
        target = nextTarget
        yaw = view.yaw
        pitch = view.pitch
        roll = nextRoll
        distance = nextDistance
        if let nextVerticalFOV {
            verticalFOV = nextVerticalFOV
        }
        recordInteraction()
        return true
    }

    func pose(aimingAt pivot: SIMD3<Float>) -> ViewerCameraPose? {
        let eye = cameraPosition
        let offset = pivot - eye
        let length = simd_length(offset)
        guard Self.isRepresentablePosition(pivot), length.isFinite, length > sceneRadius * 1e-6 else { return nil }
        let forward = offset / length
        let side = simd_cross(forward, SIMD3<Float>(0, 1, 0))
        let up: SIMD3<Float>
        if simd_length_squared(side) > 1e-8 {
            let levelRight = simd_normalize(side)
            let levelUp = simd_cross(levelRight, forward)
            let right = levelRight * cos(roll) + levelUp * sin(roll)
            up = simd_cross(right, forward)
        } else {
            up = upDirection - simd_dot(upDirection, forward) * forward
        }
        guard simd_length_squared(up) > 1e-8 else { return nil }
        return ViewerCameraPose(eye: eye, forward: forward, up: simd_normalize(up))
    }

    @discardableResult
    mutating func aim(atPivot pivot: SIMD3<Float>) -> Bool {
        guard let pose = pose(aimingAt: pivot), applyPose(pose) else { return false }
        return setOrbitDistance(simd_distance(pivot, pose.eye))
    }

    @discardableResult
    mutating func setOrbitDistance(_ value: Float) -> Bool {
        guard value.isFinite, value > 0 else { return false }
        let eye = cameraPosition
        let next = Self.clampedDistance(value, radius: sceneRadius)
        let nextTarget = eye + forwardDirection * next
        guard Self.isRepresentablePosition(nextTarget) else { return false }
        target = nextTarget
        distance = next
        framingMode = .manual
        return true
    }

    @discardableResult
    mutating func adoptSceneExtentPreservingView(
        center: SIMD3<Float>,
        radius: Float,
        openingDirection nextOpeningDirection: SIMD3<Float>? = nil,
        homeCamera nextHomeCamera: ViewerOpeningCamera? = nil
    ) -> Bool {
        guard Self.isRepresentablePosition(center), Self.isRepresentableRadius(radius) else {
            return false
        }
        let eye = cameraPosition
        let nextRadius = Self.sanitizedRadius(radius)
        let nextDistance = Self.clampedDistance(distance, radius: nextRadius)
        let nextTarget = eye + forwardDirection * nextDistance
        guard Self.isRepresentablePosition(nextTarget) else { return false }
        target = nextTarget
        distance = nextDistance
        homeTarget = center
        sceneCenter = center
        sceneRadius = nextRadius
        if let nextOpeningDirection {
            openingDirection = Self.orientation(for: nextOpeningDirection).direction
        }
        homeCamera = nextHomeCamera
        framingMode = .manual
        return true
    }

    static func roll(forward: SIMD3<Float>, up: SIMD3<Float>) -> Float? {
        guard isUsableDirection(forward), isUsableDirection(up) else { return nil }
        let view = orientation(for: forward)
        let right = SIMD3<Float>(cos(view.yaw), 0, sin(view.yaw))
        let baseUp = simd_normalize(simd_cross(right, view.direction))
        let desiredRight = simd_cross(view.direction, simd_normalize(up))
        guard simd_length_squared(desiredRight) > 1e-8 else { return nil }
        return atan2(simd_dot(desiredRight, baseUp), simd_dot(desiredRight, right))
    }

    func targetPlanePoint(at viewportPoint: CGPoint) -> SIMD3<Float>? {
        guard viewportPoint.x.isFinite, viewportPoint.y.isFinite else { return nil }
        let width = Float(viewportSize.width)
        let height = Float(viewportSize.height)
        let normalizedX = 2 * Float(viewportPoint.x) / width - 1
        let normalizedY = 1 - 2 * Float(viewportPoint.y) / height
        guard normalizedX.isFinite, normalizedY.isFinite else { return nil }

        let direction = forwardDirection
            + rightDirection * (normalizedX * tan(horizontalFOV / 2))
            + upDirection * (normalizedY * tan(effectiveVerticalFOV / 2))
        let lengthSquared = simd_length_squared(direction)
        guard lengthSquared.isFinite, lengthSquared > 1e-12 else { return nil }
        let ray = direction / sqrt(lengthSquared)
        let denominator = simd_dot(ray, forwardDirection)
        guard denominator.isFinite, abs(denominator) > 1e-6 else { return nil }
        let rayDistance = simd_dot(target - cameraPosition, forwardDirection) / denominator
        guard rayDistance.isFinite, rayDistance > 0 else { return nil }
        let point = cameraPosition + ray * rayDistance
        return Self.isFinite(point) ? point : nil
    }

    private mutating func zoom(byExponent exponent: Float, anchoredAt pointer: CGPoint?) {
        let boundedExponent = max(-80, min(80, exponent))
        zoom(by: exp(boundedExponent), anchoredAt: pointer)
    }

    private mutating func zoom(by factor: Float, anchoredAt pointer: CGPoint?) {
        guard factor.isFinite, factor > 0 else { return }
        let maximumDistance = max(distance, fittedDistance * Self.maximumZoomOutFromFit)
        let requestedDistance = distance > maximumDistance / factor
            ? maximumDistance
            : distance * factor
        let nextDistance = Self.clampedDistance(requestedDistance, radius: sceneRadius)
        guard nextDistance != distance else { return }

        let anchorBefore = pointer.flatMap { targetPlanePoint(at: $0) }
        distance = nextDistance
        if let pointer,
           let anchorBefore,
           let anchorAfter = targetPlanePoint(at: pointer) {
            let correction = anchorBefore - anchorAfter
            let correctedTarget = target + correction
            if Self.isFinite(correction), Self.isRepresentablePosition(correctedTarget) {
                target = correctedTarget
            }
        }
        recordInteraction()
    }

    private mutating func recordInteraction() {
        interactionRevision &+= 1
        framingMode = .manual
    }

    private func fittedDistance(radius: Float, verticalFOV: Float) -> Float {
        Self.fittedDistance(radius: radius, verticalFOV: verticalFOV, viewportSize: Self.sanitizedViewport(viewportSize))
    }

    private static func fittedDistance(
        radius: Float,
        verticalFOV: Float,
        viewportSize: CGSize
    ) -> Float {
        let verticalFOV = effectiveVerticalFOV(verticalFOV, viewportSize: viewportSize)
        let horizontalFOV = horizontalFOV(
            verticalFOV: verticalFOV,
            viewportSize: viewportSize
        )
        let limitingHalfFOV = min(horizontalFOV, verticalFOV) / 2
        let distance = fitMargin * radius / sin(limitingHalfFOV)
        return clampedDistance(distance, radius: radius)
    }

    private static func effectiveVerticalFOV(_ verticalFOV: Float, viewportSize: CGSize) -> Float {
        let size = sanitizedViewport(viewportSize)
        let aspect = Float(size.width / size.height)
        return min(verticalFOV, 2 * atan(tan(maximumHorizontalFOV / 2) / aspect))
    }

    private static func horizontalFOV(verticalFOV: Float, viewportSize: CGSize) -> Float {
        let aspect = Float(viewportSize.width / viewportSize.height)
        return 2 * atan(tan(verticalFOV / 2) * aspect)
    }

    private static func clampedDistance(_ value: Float, radius: Float) -> Float {
        let minimum = radius * 0.001
        let maximum = radius * 10_000
        guard value.isFinite else { return maximum }
        return max(minimum, min(maximum, value))
    }

    private static func rebasedTarget(
        _ target: SIMD3<Float>,
        fromCenter: SIMD3<Float>,
        fromRadius: Float,
        toCenter: SIMD3<Float>,
        toRadius: Float
    ) -> SIMD3<Float>? {
        let scale = Double(toRadius) / Double(fromRadius)
        let components = [
            Double(toCenter.x) + (Double(target.x) - Double(fromCenter.x)) * scale,
            Double(toCenter.y) + (Double(target.y) - Double(fromCenter.y)) * scale,
            Double(toCenter.z) + (Double(target.z) - Double(fromCenter.z)) * scale,
        ]
        guard components.allSatisfy({
            $0.isFinite && abs($0) <= Double(maximumCoordinateMagnitude)
        })
        else { return nil }
        return SIMD3<Float>(Float(components[0]), Float(components[1]), Float(components[2]))
    }

    private static func distance(
        from target: SIMD3<Float>,
        offsetBy offset: SIMD3<Float>,
        to sceneCenter: SIMD3<Float>
    ) -> Double {
        let x = Double(target.x) + Double(offset.x) - Double(sceneCenter.x)
        let y = Double(target.y) + Double(offset.y) - Double(sceneCenter.y)
        let z = Double(target.z) + Double(offset.z) - Double(sceneCenter.z)
        return hypot(hypot(x, y), z)
    }

    private static func saturatedFloat(_ value: Double) -> Float {
        guard value.isFinite else { return .greatestFiniteMagnitude }
        return Float(min(Double(Float.greatestFiniteMagnitude), max(0, value)))
    }

    private static func sanitizedRadius(_ radius: Float) -> Float {
        guard radius.isFinite, radius > 0 else { return 1 }
        return max(minimumRadius, min(maximumRadius, radius))
    }

    private static func isRepresentableRadius(_ radius: Float) -> Bool {
        radius.isFinite && radius >= minimumRadius && radius <= maximumRadius
    }

    static func sanitizedViewport(_ size: CGSize) -> CGSize {
        func sanitizedDimension(_ value: CGFloat) -> CGFloat {
            guard value.isFinite, value > 0 else { return 1 }
            return max(1, min(maximumViewportDimension, value))
        }
        return CGSize(
            width: sanitizedDimension(size.width),
            height: sanitizedDimension(size.height)
        )
    }

    private static func sanitizedFOV(_ value: Float) -> Float {
        guard value.isFinite, value > 0 else { return defaultVerticalFOV }
        return max(minimumFOV, min(maximumFOV, value))
    }

    private static func forwardDirection(yaw: Float, pitch: Float) -> SIMD3<Float> {
        let cosinePitch = cos(pitch)
        return SIMD3<Float>(
            sin(yaw) * cosinePitch,
            sin(pitch),
            -cos(yaw) * cosinePitch
        )
    }

    private static func sanitizedYaw(_ value: Float) -> Float? {
        guard value.isFinite else { return nil }
        var wrapped = value.truncatingRemainder(dividingBy: 2 * .pi)
        if wrapped > .pi {
            wrapped -= 2 * .pi
        } else if wrapped < -.pi {
            wrapped += 2 * .pi
        }
        return wrapped == -0 ? 0 : wrapped
    }

    private static func sanitizedPitch(_ value: Float) -> Float? {
        guard value.isFinite else { return nil }
        let limit = Float.pi / 2 - minimumPitchClearance
        return max(-limit, min(limit, value))
    }

    private static func orientation(
        for rawDirection: SIMD3<Float>
    ) -> (direction: SIMD3<Float>, yaw: Float, pitch: Float) {
        let normalized: SIMD3<Float>
        let largestComponent = max(abs(rawDirection.x), abs(rawDirection.y), abs(rawDirection.z))
        if isFinite(rawDirection), largestComponent.isFinite, largestComponent > 0 {
            let scaled = rawDirection / largestComponent
            let scaledLengthSquared = simd_length_squared(scaled)
            normalized = scaled / sqrt(scaledLengthSquared)
        } else {
            normalized = defaultOpeningDirection
        }

        let horizontalLength = hypot(normalized.x, normalized.z)
        let yaw = horizontalLength > 1e-5
            ? atan2(normalized.x, -normalized.z)
            : 0
        let limit = Float.pi / 2 - minimumPitchClearance
        let pitch = max(-limit, min(limit, asin(max(-1, min(1, normalized.y)))))
        let cosinePitch = cos(pitch)
        let representableDirection = SIMD3<Float>(
            sin(yaw) * cosinePitch,
            sin(pitch),
            -cos(yaw) * cosinePitch
        )
        return (representableDirection, yaw, pitch)
    }

    private static func isFinite(_ vector: SIMD3<Float>) -> Bool {
        vector.x.isFinite && vector.y.isFinite && vector.z.isFinite
    }

    private static func isUsableDirection(_ vector: SIMD3<Float>) -> Bool {
        guard isFinite(vector) else { return false }
        let largestComponent = max(abs(vector.x), abs(vector.y), abs(vector.z))
        return largestComponent.isFinite && largestComponent > 0
    }

    private static func isRepresentablePosition(_ vector: SIMD3<Float>) -> Bool {
        isFinite(vector)
            && max(abs(vector.x), abs(vector.y), abs(vector.z)) <= maximumCoordinateMagnitude
    }
}
