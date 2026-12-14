import EasySplatCore
import Foundation
import simd

enum SplatLevelingMath {
    static let limitDegrees = Float(ViewerLeveling.limitDegrees)
    static let stepDegrees: Float = 0.1

    static func displayRotation(
        pitchDegrees: Float,
        rollDegrees: Float,
        yawDegrees: Float = 0,
        isFlipped: Bool = false,
        heading: SIMD3<Float>
    ) -> simd_quatf {
        let up = SIMD3<Float>(0, 1, 0)
        let flat = SIMD3<Float>(heading.x, 0, heading.z)
        let flatLengthSquared = simd_length_squared(flat)
        let horizontalHeading = flatLengthSquared.isFinite && flatLengthSquared > 1e-12
            ? flat / sqrt(flatLengthSquared)
            : SIMD3<Float>(0, 0, -1)
        let right = simd_normalize(simd_cross(horizontalHeading, up))
        let pitch = simd_quatf(angle: clamp(pitchDegrees) * .pi / 180, axis: right)
        let roll = simd_quatf(angle: clamp(rollDegrees) * .pi / 180, axis: horizontalHeading)
        let flip = isFlipped
            ? simd_quatf(angle: .pi, axis: horizontalHeading)
            : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        let yaw = simd_quatf(angle: clamp(yawDegrees) * .pi / 180, axis: up)
        return simd_normalize(yaw * flip * roll * pitch)
    }

    static func rotation(
        pitchDegrees: Float,
        rollDegrees: Float,
        yawDegrees: Float = 0,
        heading: SIMD3<Float>
    ) -> simd_quatf {
        displayRotation(
            pitchDegrees: pitchDegrees,
            rollDegrees: rollDegrees,
            yawDegrees: yawDegrees,
            isFlipped: false,
            heading: heading
        )
    }

    static func clamp(_ degrees: Float) -> Float {
        guard degrees.isFinite else { return 0 }
        return min(max(degrees, -limitDegrees), limitDegrees)
    }

    static func wrapped(_ degrees: Float) -> Float {
        guard degrees.isFinite else { return 0 }
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value == 0 ? 0 : value
    }

    static func stepped(_ degrees: Float) -> Float {
        let value = (clamp(degrees) / stepDegrees).rounded() * stepDegrees
        return value == 0 ? 0 : value
    }
}

struct ViewerLevel: Equatable, Sendable {
    var pitchDegrees: Float = 0
    var rollDegrees: Float = 0
    var yawDegrees: Float = 0

    static let level = ViewerLevel()

    var isLevel: Bool { pitchDegrees == 0 && rollDegrees == 0 && yawDegrees == 0 }

    init(pitchDegrees: Float = 0, rollDegrees: Float = 0, yawDegrees: Float = 0) {
        self.pitchDegrees = SplatLevelingMath.clamp(pitchDegrees)
        self.rollDegrees = SplatLevelingMath.clamp(rollDegrees)
        self.yawDegrees = SplatLevelingMath.clamp(yawDegrees)
    }

    init(_ preference: ViewerLeveling?) {
        guard let preference, preference.isValid else {
            self.init()
            return
        }
        self.init(
            pitchDegrees: Float(preference.pitchDegrees),
            rollDegrees: Float(preference.rollDegrees),
            yawDegrees: Float(preference.yawDegrees)
        )
    }

    var preference: ViewerLeveling? {
        isLevel ? nil : ViewerLeveling(
            pitchDegrees: Double(pitchDegrees),
            rollDegrees: Double(rollDegrees),
            yawDegrees: Double(yawDegrees)
        )
    }
}

extension ResolvedPublishedResult {
    var retainedCapture: ViewerPreferences.RetainedCapture? {
        guard case .previous(let previous) = self else { return nil }
        return previous.liveProject.viewerPreferences.captureForPreviousResult(
            geometryDigest: previous.publishedResult.receipt.lineage.trainingGeometryDigest
        )
    }

    var captureOpeningCamera: ViewerOpeningCamera? {
        switch self {
        case .current(.receiptBound(let current)):
            return current.openingCamera.map {
                ViewerOpeningCamera(eye: $0.eye, forward: $0.forward, up: $0.up, verticalFOVRadians: $0.verticalFOVRadians)
            }
        case .previous:
            return ViewerOpeningCamera(retainedCapture?.opening)
        case .current(.legacy), .unavailable:
            return nil
        }
    }
}

extension ViewerOpeningCamera {
    init?(_ view: ViewerOpeningView?, bounds: ViewerSceneBounds? = nil) {
        guard let view, view.isValid else { return nil }
        if let bounds {
            // Older scroll gestures could save the whole scene smaller than one pixel.
            let range = simd_distance(view.eye, SIMD3<Double>(bounds.center))
            guard range * tan(view.verticalFOVRadians / 2) <= Double(bounds.radius) * Double(ProjectPoster.previewSize.height) else {
                return nil
            }
        }
        let forward = simd_normalize(SIMD3<Float>(view.forward))
        var up = SIMD3<Float>(view.up)
        up = simd_normalize(up - simd_dot(up, forward) * forward)
        self.init(
            eye: SIMD3<Float>(view.eye),
            forward: forward,
            up: up,
            verticalFOVRadians: Float(view.verticalFOVRadians),
            orbitDistance: view.orbitDistance.map(Float.init)
        )
    }

    var storedView: ViewerOpeningView? {
        let view = ViewerOpeningView(
            eye: SIMD3<Double>(eye),
            forward: SIMD3<Double>(forward),
            up: SIMD3<Double>(up),
            verticalFOVRadians: Double(verticalFOVRadians),
            orbitDistance: orbitDistance.map(Double.init)
        )
        return view.isValid ? view : nil
    }
}
