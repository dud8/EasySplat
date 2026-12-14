import CoreGraphics
import Foundation
import simd

enum SplatRotationAxis: Int, CaseIterable, Hashable, Sendable {
    case pitch
    case roll
    case yaw

    var title: String {
        switch self {
        case .pitch: "Tilt forward"
        case .roll: "Tilt sideways"
        case .yaw: "Turn"
        }
    }

    func ringBasis(heading: SIMD3<Float>) -> (u: SIMD3<Float>, v: SIMD3<Float>, normal: SIMD3<Float>) {
        let up = SIMD3<Float>(0, 1, 0)
        let h = SplatRotationGizmo.normalizedHorizontal(heading)
        let right = simd_normalize(simd_cross(h, up))
        switch self {
        case .pitch:
            return (u: h, v: up, normal: right)
        case .roll:
            return (u: up, v: right, normal: h)
        case .yaw:
            return (u: right, v: -h, normal: up)
        }
    }

    func direction(heading: SIMD3<Float>) -> SIMD3<Float> {
        ringBasis(heading: heading).normal
    }
}

struct SplatRotationAngles: Equatable, Sendable {
    var pitchDegrees: Float
    var rollDegrees: Float
    var yawDegrees: Float

    static let zero = SplatRotationAngles(pitchDegrees: 0, rollDegrees: 0, yawDegrees: 0)

    init(pitchDegrees: Float = 0, rollDegrees: Float = 0, yawDegrees: Float = 0) {
        self.pitchDegrees = Self.normalizedZero(pitchDegrees)
        self.rollDegrees = Self.normalizedZero(rollDegrees)
        self.yawDegrees = Self.normalizedZero(yawDegrees)
    }

    init(_ level: ViewerLevel) {
        self.init(
            pitchDegrees: level.pitchDegrees,
            rollDegrees: level.rollDegrees,
            yawDegrees: level.yawDegrees
        )
    }

    var viewerLevel: ViewerLevel {
        ViewerLevel(
            pitchDegrees: pitchDegrees,
            rollDegrees: rollDegrees,
            yawDegrees: yawDegrees
        )
    }

    static func normalizedZero(_ value: Float) -> Float {
        guard value.isFinite else { return 0 }
        return abs(value) < 1e-4 ? 0 : value
    }
}

enum SplatRotationGizmo {
    static let snapDegrees: Float = 15
    static let ringSegments = 96
    static let horizonSegments = 72
    static let faceOnCosineThreshold: Float = 0.25
    static let minimumPolarRadiusPoints: Float = 12
    static let fallbackPointsPerRadian: Float = 140
    static let minimumPointsPerRadian: Float = 80
    static let maximumDepthFraction: Float = 0.65
    static let backHemisphereHitPenalty: CGFloat = 6
    static let subjectViewportMargin: CGFloat = 0.11

    struct Frame: Equatable, Sendable {
        var center: SIMD3<Float>
        var radius: Float
        var heading: SIMD3<Float>
    }

    struct Hit: Equatable, Sendable {
        var axis: SplatRotationAxis
        var point: SIMD3<Float>
        var ringAngle: Float
        var screenDistance: CGFloat
        var isFrontHemisphere: Bool
    }

    struct DragStart: Equatable, Sendable {
        enum Tracking: Equatable, Sendable {
            case polar(screenCenter: CGPoint, sign: Float, startAngle: Float)
            case tangent(screenDirection: SIMD2<Float>, pointsPerRadian: Float)
        }

        var axis: SplatRotationAxis
        var frame: Frame
        var startAngles: SplatRotationAngles
        var startPoint: CGPoint
        var grabPoint: SIMD3<Float>
        var grabRingAngle: Float
        var displayEye: SIMD3<Float>
        var tracking: Tracking
    }

    struct DragUpdate: Equatable, Sendable {
        var angles: SplatRotationAngles
        var rawDeltaRadians: Float
        var appliedRadians: Float
        var isSnapped: Bool
    }

    struct ActiveDragVisual: Equatable, Sendable {
        var axis: SplatRotationAxis
        var grabRingAngle: Float
        var appliedRadians: Float
        var isSnapped: Bool
    }

    static func normalizedHorizontal(_ heading: SIMD3<Float>) -> SIMD3<Float> {
        let flat = SIMD3<Float>(heading.x, 0, heading.z)
        let length = simd_length(flat)
        guard length.isFinite, length > 1e-6 else { return SIMD3<Float>(0, 0, -1) }
        return flat / length
    }

    static func wrappedRadians(_ radians: Float) -> Float {
        guard radians.isFinite else { return 0 }
        var a = radians.truncatingRemainder(dividingBy: 2 * .pi)
        if a <= -.pi { a += 2 * .pi }
        if a > .pi { a -= 2 * .pi }
        return a
    }

    static func wrappedDegrees(_ degrees: Float) -> Float {
        guard degrees.isFinite else { return 0 }
        var a = degrees.truncatingRemainder(dividingBy: 360)
        if a <= -180 { a += 360 }
        if a > 180 { a -= 360 }
        return abs(a) < 1e-4 ? 0 : a
    }

    static func snappedDegrees(_ degrees: Float, step: Float = snapDegrees) -> Float {
        guard degrees.isFinite, step > 0 else { return 0 }
        return wrappedDegrees((degrees / step).rounded() * step)
    }

    static func rotation(
        pitchDegrees: Float,
        rollDegrees: Float,
        yawDegrees: Float,
        heading: SIMD3<Float>
    ) -> simd_quatf {
        SplatLevelingMath.rotation(
            pitchDegrees: pitchDegrees,
            rollDegrees: rollDegrees,
            yawDegrees: yawDegrees,
            heading: normalizedHorizontal(heading)
        )
    }

    static func rotation(_ angles: SplatRotationAngles, heading: SIMD3<Float>) -> simd_quatf {
        rotation(
            pitchDegrees: angles.pitchDegrees,
            rollDegrees: angles.rollDegrees,
            yawDegrees: angles.yawDegrees,
            heading: heading
        )
    }

    // should have stored a quaternion from the start
    static func decompose(
        _ rotation: simd_quatf,
        heading: SIMD3<Float>,
        near reference: SplatRotationAngles = .zero
    ) -> SplatRotationAngles {
        let q = simd_normalize(rotation)
        let h = normalizedHorizontal(heading)
        let up = SIMD3<Float>(0, 1, 0)
        let right = simd_normalize(simd_cross(h, up))
        let xAxis = right
        let yAxis = up
        let zAxis = -h

        let rx = q.act(xAxis)
        let ry = q.act(yAxis)
        let rz = q.act(zAxis)

        let sinR = max(-1 as Float, min(1 as Float, -simd_dot(rx, yAxis)))
        let toDegrees: Float = 180 / .pi

        if abs(sinR) >= 1 - 1e-6 {
            let refYaw = reference.yawDegrees * .pi / 180
            let rollDeg: Float = sinR > 0 ? 90 : -90
            let pitchRad: Float
            if sinR > 0 {
                let diff = atan2(-simd_dot(ry, zAxis), simd_dot(ry, xAxis))
                pitchRad = wrappedRadians(refYaw - diff)
            } else {
                let sum = atan2(simd_dot(ry, zAxis), -simd_dot(ry, xAxis))
                pitchRad = wrappedRadians(sum - refYaw)
            }
            return SplatRotationAngles(
                pitchDegrees: wrappedDegrees(pitchRad * toDegrees),
                rollDegrees: rollDeg,
                yawDegrees: wrappedDegrees(reference.yawDegrees)
            )
        }

        let rA = asin(sinR)
        let pA = atan2(-simd_dot(rz, yAxis), simd_dot(ry, yAxis))
        let yA = atan2(-simd_dot(rx, zAxis), simd_dot(rx, xAxis))
        let branchA = SplatRotationAngles(
            pitchDegrees: wrappedDegrees(pA * toDegrees),
            rollDegrees: wrappedDegrees(rA * toDegrees),
            yawDegrees: wrappedDegrees(yA * toDegrees)
        )

        let branchB = SplatRotationAngles(
            pitchDegrees: wrappedDegrees(branchA.pitchDegrees + 180),
            rollDegrees: wrappedDegrees(180 - branchA.rollDegrees),
            yawDegrees: wrappedDegrees(branchA.yawDegrees + 180)
        )

        func distanceSquared(_ a: SplatRotationAngles, _ b: SplatRotationAngles) -> Float {
            let dp = wrappedDegrees(a.pitchDegrees - b.pitchDegrees)
            let dr = wrappedDegrees(a.rollDegrees - b.rollDegrees)
            let dy = wrappedDegrees(a.yawDegrees - b.yawDegrees)
            return dp * dp + dr * dr + dy * dy
        }

        return distanceSquared(branchB, reference) + 1e-3 < distanceSquared(branchA, reference)
            ? branchB
            : branchA
    }

    static func frame(
        subjectDisplayCenter: SIMD3<Float>,
        fallbackDisplayCenter: SIMD3<Float>,
        displayEye: SIMD3<Float>,
        displayForward: SIMD3<Float>,
        verticalFOV: Float,
        viewSize: CGSize,
        heading: SIMD3<Float>,
        projectDisplay: (SIMD3<Float>) -> CGPoint?
    ) -> Frame? {
        guard viewSize.width > 0, viewSize.height > 0,
              verticalFOV.isFinite, verticalFOV > 0.01, verticalFOV < .pi - 0.01 else {
            return nil
        }
        let forwardLength = simd_length(displayForward)
        guard forwardLength.isFinite, forwardLength > 1e-6 else { return nil }
        let forward = displayForward / forwardLength

        let center: SIMD3<Float>
        let subjectDepth = simd_dot(subjectDisplayCenter - displayEye, forward)
        if subjectDepth > 1e-4,
           let projected = projectDisplay(subjectDisplayCenter),
           projected.x >= viewSize.width * subjectViewportMargin,
           projected.x <= viewSize.width * (1 - subjectViewportMargin),
           projected.y >= viewSize.height * subjectViewportMargin,
           projected.y <= viewSize.height * (1 - subjectViewportMargin) {
            center = subjectDisplayCenter
        } else {
            center = fallbackDisplayCenter
        }

        let depth = max(simd_dot(center - displayEye, forward), simd_distance(center, displayEye) * 0.5)
        guard depth.isFinite, depth > 1e-4 else { return nil }

        let minDimension = min(viewSize.width, viewSize.height)
        let targetPoints = min(
            max(minDimension * ViewerGuideStyle.ringRadiusViewportFraction, ViewerGuideStyle.ringMinimumRadiusPoints),
            ViewerGuideStyle.ringMaximumRadiusPoints
        )
        let halfHeightWorld = depth * tan(verticalFOV * 0.5)
        let rawRadius = Float(targetPoints / (viewSize.height * 0.5)) * halfHeightWorld
        let radius = min(max(rawRadius, 1e-4), depth * maximumDepthFraction)
        guard radius.isFinite, radius > 0 else { return nil }

        return Frame(center: center, radius: radius, heading: normalizedHorizontal(heading))
    }

    static func hitTest(
        point: CGPoint,
        frame: Frame,
        displayEye: SIMD3<Float>,
        hitRadius: CGFloat = ViewerGuideStyle.ringHitRadiusPoints,
        projectDisplay: (SIMD3<Float>) -> CGPoint?
    ) -> Hit? {
        let toEye = displayEye - frame.center
        let toEyeLength = simd_length(toEye)
        let eyeDirection = toEyeLength > 1e-6 ? toEye / toEyeLength : SIMD3<Float>(0, 0, 1)

        var bestHit: Hit?
        var bestScore = CGFloat.infinity

        for axis in SplatRotationAxis.allCases {
            let basis = axis.ringBasis(heading: frame.heading)
            let count = ringSegments
            var previous3D = ringPoint(frame: frame, basis: basis, angle: 0)
            var previous2D = projectDisplay(previous3D)

            for step in 1...count {
                let t0 = Float(step - 1) / Float(count) * 2 * .pi
                let t1 = Float(step) / Float(count) * 2 * .pi
                let current3D = ringPoint(frame: frame, basis: basis, angle: t1)
                let current2D = projectDisplay(current3D)
                defer {
                    previous3D = current3D
                    previous2D = current2D
                }
                guard let a = previous2D, let b = current2D else { continue }
                let (distance, fraction) = pointToSegmentDistance(point: point, a: a, b: b)
                guard distance <= hitRadius else { continue }

                let angle = t0 + (t1 - t0) * Float(fraction)
                let hit3D = ringPoint(frame: frame, basis: basis, angle: angle)
                let radial = simd_normalize(hit3D - frame.center)
                let isFront = simd_dot(radial, eyeDirection) >= -0.05
                let score = distance + (isFront ? 0 : backHemisphereHitPenalty)
                if score < bestScore {
                    bestScore = score
                    bestHit = Hit(
                        axis: axis,
                        point: hit3D,
                        ringAngle: angle,
                        screenDistance: distance,
                        isFrontHemisphere: isFront
                    )
                }
            }
        }
        return bestHit
    }

    static func beginDrag(
        hit: Hit,
        frame: Frame,
        startAngles: SplatRotationAngles,
        startPoint: CGPoint,
        displayEye: SIMD3<Float>,
        projectDisplay: (SIMD3<Float>) -> CGPoint?
    ) -> DragStart {
        let basis = hit.axis.ringBasis(heading: frame.heading)
        let normal = basis.normal
        let toEye = displayEye - frame.center
        let toEyeLength = simd_length(toEye)
        let viewDir = toEyeLength > 1e-6 ? toEye / toEyeLength : SIMD3<Float>(0, 0, 1)
        let viewDot = simd_dot(viewDir, normal)
        let screenCenter = projectDisplay(frame.center) ?? startPoint

        let startOffsetX = Float(startPoint.x - screenCenter.x)
        let startOffsetY = Float(startPoint.y - screenCenter.y)
        let startRadius = hypot(startOffsetX, startOffsetY)
        let usesPolar = abs(viewDot) >= faceOnCosineThreshold && startRadius >= minimumPolarRadiusPoints
        let tracking: DragStart.Tracking
        if usesPolar {
            let polarSign: Float = viewDot > 0 ? -1 : 1
            let startPolarAngle = atan2(startOffsetY, startOffsetX)
            tracking = .polar(screenCenter: screenCenter, sign: polarSign, startAngle: startPolarAngle)
        } else {
            let inPlane = viewDir - viewDot * normal
            let frontDir = simd_length(inPlane) > 1e-5 ? simd_normalize(inPlane) : basis.u
            let frontTangent3D = simd_normalize(simd_cross(normal, frontDir))
            let anchor = frame.center + frontDir * frame.radius
            let sampleSpan: Float = 0.25
            let screenTangent: SIMD2<Float>
            let pointsPerRadian: Float
            if let a = projectDisplay(anchor),
               let b = projectDisplay(anchor + frontTangent3D * (frame.radius * sampleSpan)) {
                let delta = SIMD2<Float>(Float(b.x - a.x), Float(b.y - a.y))
                let len = simd_length(delta)
                if len.isFinite, len > 2 {
                    screenTangent = delta / len
                    pointsPerRadian = max(len / sampleSpan, minimumPointsPerRadian)
                } else {
                    screenTangent = fallbackTangent(center: frame.center, tangent3D: frontTangent3D, radius: frame.radius, projectDisplay: projectDisplay)
                    pointsPerRadian = fallbackPointsPerRadian
                }
            } else {
                screenTangent = fallbackTangent(center: frame.center, tangent3D: frontTangent3D, radius: frame.radius, projectDisplay: projectDisplay)
                pointsPerRadian = fallbackPointsPerRadian
            }
            tracking = .tangent(screenDirection: screenTangent, pointsPerRadian: pointsPerRadian)
        }

        return DragStart(
            axis: hit.axis,
            frame: frame,
            startAngles: startAngles,
            startPoint: startPoint,
            grabPoint: hit.point,
            grabRingAngle: hit.ringAngle,
            displayEye: displayEye,
            tracking: tracking
        )
    }

    static func updateDrag(
        start: DragStart,
        currentPoint: CGPoint,
        previousRawDeltaRadians: Float,
        previousAngles: SplatRotationAngles,
        shift: Bool
    ) -> DragUpdate {
        let rawDeltaRadians: Float
        switch start.tracking {
        case .polar(let screenCenter, let polarSign, let startPolarAngle):
            let dx = Float(currentPoint.x - screenCenter.x)
            let dy = Float(currentPoint.y - screenCenter.y)
            if hypot(dx, dy) < minimumPolarRadiusPoints {
                rawDeltaRadians = previousRawDeltaRadians
            } else {
                let currentPolar = atan2(dy, dx)
                let wrapped = wrappedRadians((currentPolar - startPolarAngle) * polarSign)
                let step = wrappedRadians(wrapped - previousRawDeltaRadians)
                rawDeltaRadians = previousRawDeltaRadians + step
            }
        case .tangent(let screenDirection, let pointsPerRadian):
            let travel = SIMD2<Float>(
                Float(currentPoint.x - start.startPoint.x),
                Float(currentPoint.y - start.startPoint.y)
            )
            let projected = simd_dot(travel, screenDirection) / pointsPerRadian
            rawDeltaRadians = projected.isFinite ? projected : previousRawDeltaRadians
        }

        let rawDegrees = rawDeltaRadians * 180 / .pi
        let startA = start.startAngles
        let isPureRoll = abs(startA.yawDegrees) < 0.05
        let isPurePitch = abs(startA.yawDegrees) < 0.05 && abs(startA.rollDegrees) < 0.05
        let isFlippedPurePitch = abs(startA.yawDegrees) < 0.05 && abs(abs(startA.rollDegrees) - 180) < 0.05

        let appliedDegrees: Float
        if shift {
            switch start.axis {
            case .yaw:
                let snapped = snappedDegrees(startA.yawDegrees + rawDegrees)
                appliedDegrees = wrappedDegrees(snapped - startA.yawDegrees)
            case .roll where isPureRoll:
                let snapped = snappedDegrees(startA.rollDegrees + rawDegrees)
                appliedDegrees = wrappedDegrees(snapped - startA.rollDegrees)
            case .pitch where isPurePitch:
                let snapped = snappedDegrees(startA.pitchDegrees + rawDegrees)
                appliedDegrees = wrappedDegrees(snapped - startA.pitchDegrees)
            case .pitch where isFlippedPurePitch:
                let snapped = snappedDegrees(startA.pitchDegrees - rawDegrees)
                appliedDegrees = wrappedDegrees(startA.pitchDegrees - snapped)
            default:
                appliedDegrees = snappedDegrees(rawDegrees)
            }
        } else {
            appliedDegrees = rawDegrees
        }

        let appliedRadians = appliedDegrees * .pi / 180
        let nextAngles: SplatRotationAngles

        switch start.axis {
        case .yaw:
            nextAngles = SplatRotationAngles(
                pitchDegrees: startA.pitchDegrees,
                rollDegrees: startA.rollDegrees,
                yawDegrees: steppedWrapped(startA.yawDegrees + appliedDegrees)
            )
        case .roll where isPureRoll:
            nextAngles = SplatRotationAngles(
                pitchDegrees: startA.pitchDegrees,
                rollDegrees: steppedWrapped(startA.rollDegrees + appliedDegrees),
                yawDegrees: 0
            )
        case .pitch where isPurePitch:
            nextAngles = SplatRotationAngles(
                pitchDegrees: steppedWrapped(startA.pitchDegrees + appliedDegrees),
                rollDegrees: 0,
                yawDegrees: 0
            )
        case .pitch where isFlippedPurePitch:
            nextAngles = SplatRotationAngles(
                pitchDegrees: steppedWrapped(startA.pitchDegrees - appliedDegrees),
                rollDegrees: 180,
                yawDegrees: 0
            )
        default:
            let startQuat = rotation(startA, heading: start.frame.heading)
            let deltaQuat = simd_quatf(angle: appliedRadians, axis: start.axis.direction(heading: start.frame.heading))
            let composed = simd_normalize(deltaQuat * startQuat)
            let decomposed = decompose(composed, heading: start.frame.heading, near: previousAngles)
            nextAngles = SplatRotationAngles(
                pitchDegrees: steppedWrapped(decomposed.pitchDegrees),
                rollDegrees: steppedWrapped(decomposed.rollDegrees),
                yawDegrees: steppedWrapped(decomposed.yawDegrees)
            )
        }

        return DragUpdate(
            angles: nextAngles,
            rawDeltaRadians: rawDeltaRadians,
            appliedRadians: appliedRadians,
            isSnapped: shift
        )
    }

    static func buildGuide(
        frame: Frame,
        displayEye: SIMD3<Float>,
        modelMatrix: simd_float4x4,
        hoveredAxis: SplatRotationAxis?,
        activeDrag: ActiveDragVisual?,
        accentColor: SIMD4<Float>
    ) -> ViewerGuide {
        let inverse = modelMatrix.inverse
        func back(_ displayPoint: SIMD3<Float>) -> SIMD3<Float> {
            let p = inverse * SIMD4<Float>(displayPoint, 1)
            return SIMD3<Float>(p.x, p.y, p.z)
        }

        let toEye = displayEye - frame.center
        let toEyeLength = simd_length(toEye)
        let eyeDir = toEyeLength > 1e-6 ? toEye / toEyeLength : SIMD3<Float>(0, 0, 1)

        var segments: [ViewerGuide.Segment] = []
        var handles: [ViewerGuide.Handle] = []

        let horizonRadius = frame.radius * 0.5
        let h = frame.heading
        let right = simd_normalize(simd_cross(h, SIMD3<Float>(0, 1, 0)))
        for step in 0..<horizonSegments {
            let t0 = Float(step) / Float(horizonSegments) * 2 * .pi
            let t1 = Float(step + 1) / Float(horizonSegments) * 2 * .pi
            let a = frame.center + right * (cos(t0) * horizonRadius) - h * (sin(t0) * horizonRadius)
            let b = frame.center + right * (cos(t1) * horizonRadius) - h * (sin(t1) * horizonRadius)
            segments.append(ViewerGuide.Segment(a: back(a), b: back(b), tone: .grid))
        }
        let crossHalf = horizonRadius * 0.35
        segments.append(ViewerGuide.Segment(
            a: back(frame.center - right * crossHalf),
            b: back(frame.center + right * crossHalf),
            tone: .grid
        ))
        segments.append(ViewerGuide.Segment(
            a: back(frame.center - h * crossHalf),
            b: back(frame.center + h * crossHalf),
            tone: .grid
        ))

        let focusedAxis = activeDrag?.axis ?? hoveredAxis
        let orderedAxes = SplatRotationAxis.allCases.sorted { lhs, rhs in
            (lhs == focusedAxis ? 1 : 0) < (rhs == focusedAxis ? 1 : 0)
        }

        for axis in orderedAxes {
            let basis = axis.ringBasis(heading: frame.heading)
            let frontTone: ViewerGuide.Tone
            let backTone: ViewerGuide.Tone
            if activeDrag?.axis == axis {
                frontTone = .ringActive
                backTone = .ringActiveBack
            } else if activeDrag != nil {
                frontTone = .ringMutedFront
                backTone = .ringMutedBack
            } else if hoveredAxis == axis {
                frontTone = .ringHoverFront
                backTone = .ringHoverBack
            } else if hoveredAxis != nil {
                frontTone = .ringMutedFront
                backTone = .ringMutedBack
            } else {
                frontTone = .ringFront
                backTone = .ringBack
            }

            var backArc: [ViewerGuide.Segment] = []
            var frontArc: [ViewerGuide.Segment] = []
            backArc.reserveCapacity(ringSegments)
            frontArc.reserveCapacity(ringSegments)

            for step in 0..<ringSegments {
                let t0 = Float(step) / Float(ringSegments) * 2 * .pi
                let t1 = Float(step + 1) / Float(ringSegments) * 2 * .pi
                let a = ringPoint(frame: frame, basis: basis, angle: t0)
                let b = ringPoint(frame: frame, basis: basis, angle: t1)
                let mid = ringPoint(frame: frame, basis: basis, angle: (t0 + t1) * 0.5)
                let isFront = simd_dot(simd_normalize(mid - frame.center), eyeDir) >= 0
                let segment = ViewerGuide.Segment(a: back(a), b: back(b), tone: isFront ? frontTone : backTone)
                if isFront {
                    frontArc.append(segment)
                } else {
                    backArc.append(segment)
                }
            }
            segments.append(contentsOf: backArc)
            segments.append(contentsOf: frontArc)
        }

        if let drag = activeDrag {
            let basis = drag.axis.ringBasis(heading: frame.heading)
            if drag.isSnapped {
                let snapRad = snapDegrees * .pi / 180
                let offset = drag.appliedRadians.truncatingRemainder(dividingBy: snapRad)
                let tickBase = drag.grabRingAngle + offset
                let tickCount = Int((360 / snapDegrees).rounded())
                for index in 0..<tickCount {
                    let angle = tickBase + Float(index) * snapRad
                    let isCardinal = index % 6 == 0
                    let inner: Float = isCardinal ? 0.91 : 0.95
                    let radial = basis.u * cos(angle) + basis.v * sin(angle)
                    let a = frame.center + radial * (frame.radius * inner)
                    let b = frame.center + radial * frame.radius
                    segments.append(ViewerGuide.Segment(
                        a: back(a),
                        b: back(b),
                        tone: isCardinal ? .ringHoverFront : .ringHoverBack
                    ))
                }
            }

            let startRadial = basis.u * cos(drag.grabRingAngle) + basis.v * sin(drag.grabRingAngle)
            segments.append(ViewerGuide.Segment(
                a: back(frame.center + startRadial * (frame.radius * 0.90)),
                b: back(frame.center + startRadial * (frame.radius * 1.04)),
                tone: .ringHoverFront
            ))

            let currentAngle = drag.grabRingAngle + drag.appliedRadians
            let currentRadial = basis.u * cos(currentAngle) + basis.v * sin(currentAngle)
            let currentPoint = frame.center + currentRadial * frame.radius
            handles.append(ViewerGuide.Handle(position: back(currentPoint), isSquare: false, isActive: true))
        }

        return ViewerGuide(
            segments: segments,
            handles: handles,
            gridOpacity: ViewerGuideStyle.rotationHorizonOpacity,
            accentColor: accentColor
        )
    }

    private static func steppedWrapped(_ degrees: Float) -> Float {
        let wrapped = wrappedDegrees(degrees)
        let stepped = SplatLevelingMath.stepped(wrapped)
        return abs(stepped) < 1e-4 ? 0 : stepped
    }

    private static func ringPoint(
        frame: Frame,
        basis: (u: SIMD3<Float>, v: SIMD3<Float>, normal: SIMD3<Float>),
        angle: Float
    ) -> SIMD3<Float> {
        frame.center + (basis.u * cos(angle) + basis.v * sin(angle)) * frame.radius
    }

    private static func fallbackTangent(
        center: SIMD3<Float>,
        tangent3D: SIMD3<Float>,
        radius: Float,
        projectDisplay: (SIMD3<Float>) -> CGPoint?
    ) -> SIMD2<Float> {
        if let a = projectDisplay(center),
           let b = projectDisplay(center + tangent3D * radius) {
            let delta = SIMD2<Float>(Float(b.x - a.x), Float(b.y - a.y))
            let len = simd_length(delta)
            if len.isFinite, len > 2 { return delta / len }
        }
        return SIMD2<Float>(1, 0)
    }

    private static func pointToSegmentDistance(
        point: CGPoint,
        a: CGPoint,
        b: CGPoint
    ) -> (distance: CGFloat, fraction: CGFloat) {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lengthSq = abx * abx + aby * aby
        guard lengthSq > 1e-9 else {
            return (hypot(point.x - a.x, point.y - a.y), 0)
        }
        let rawT = ((point.x - a.x) * abx + (point.y - a.y) * aby) / lengthSq
        let t = min(max(rawT, 0), 1)
        let cx = a.x + t * abx
        let cy = a.y + t * aby
        return (hypot(point.x - cx, point.y - cy), t)
    }
}
