import Foundation
import simd

struct ViewerNormalizedPinhole: Equatable {
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float
    var aspectRatio: Float

    init(_ intrinsics: ViewerPinholeIntrinsics) {
        let width = Float(intrinsics.width)
        let height = Float(intrinsics.height)
        fx = intrinsics.fx / width
        fy = intrinsics.fy / height
        cx = intrinsics.cx / width
        cy = intrinsics.cy / height
        aspectRatio = width / height
    }

    init(fx: Float, fy: Float, cx: Float, cy: Float, aspectRatio: Float) {
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
        self.aspectRatio = aspectRatio
    }

    var verticalFOVRadians: Float { 2 * atan(1 / (2 * fy)) }

    func projection(near: Float, far: Float) -> simd_float4x4 {
        let zs = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4<Float>(2 * fx, 0, 0, 0),
            SIMD4<Float>(0, 2 * fy, 0, 0),
            SIMD4<Float>(1 - 2 * cx, 2 * cy - 1, zs, -1),
            SIMD4<Float>(0, 0, zs * near, 0)
        ))
    }

    static func interpolated(
        _ a: ViewerNormalizedPinhole,
        _ b: ViewerNormalizedPinhole,
        _ t: Float
    ) -> ViewerNormalizedPinhole {
        ViewerNormalizedPinhole(
            fx: simd_mix(a.fx, b.fx, t),
            fy: simd_mix(a.fy, b.fy, t),
            cx: simd_mix(a.cx, b.cx, t),
            cy: simd_mix(a.cy, b.cy, t),
            aspectRatio: simd_mix(a.aspectRatio, b.aspectRatio, t)
        )
    }
}

struct ViewerCameraAnimation {
    var startTime: TimeInterval
    var duration: TimeInterval
    var fromPose: ViewerCameraPose?
    var toPose: ViewerCameraPose?
    var fromVerticalFOV: Float
    var toVerticalFOV: Float
    var fromPinhole: ViewerNormalizedPinhole?
    var toPinhole: ViewerNormalizedPinhole?
    var fromOrientation: simd_quatf?
    var toOrientation: simd_quatf?
    var lockTargetID: Int?
    var lockTargetPinhole: ViewerNormalizedPinhole?
    var arrivalOrbitDistance: Float?
    var curve: Theme.Motion.Curve = Theme.Motion.CameraMove.settle.curve

    func easedProgress(at now: TimeInterval) -> Float {
        guard duration > 0 else { return 1 }
        return Float(curve.progress((now - startTime) / duration))
    }

    func isFinished(at now: TimeInterval) -> Bool {
        duration <= 0 || now - startTime >= duration
    }

    var cameraPose: (from: ViewerCameraPose, to: ViewerCameraPose)? {
        guard let fromPose, let toPose else { return nil }
        return (fromPose, toPose)
    }

    static func interpolatedPose(
        _ a: ViewerCameraPose,
        _ b: ViewerCameraPose,
        _ t: Float
    ) -> ViewerCameraPose {
        let rotation = simd_slerp(orientation(of: a), orientation(of: b), t)
        return ViewerCameraPose(
            eye: simd_mix(a.eye, b.eye, SIMD3<Float>(repeating: t)),
            forward: rotation.act(SIMD3<Float>(0, 0, -1)),
            up: rotation.act(SIMD3<Float>(0, 1, 0))
        )
    }

    static func orientation(of pose: ViewerCameraPose) -> simd_quatf {
        let forward = simd_normalize(pose.forward)
        let right = simd_normalize(simd_cross(forward, pose.up))
        let up = simd_cross(right, forward)
        return simd_normalize(simd_quatf(simd_float3x3(right, up, -forward)))
    }
}
