import CoreGraphics
import EasySplatCore
import simd

enum StageCameraTintMode: Sendable, Equatable, CaseIterable {
    case uniform
    case reprojectionError
}

enum StageTuning {
    static let residualNeutralPixels: Double = 0.5
    static let residualAmberPixels: Double = 1.0
    static let residualRedPixels: Double = 2.0
    static let residualAmber = SIMD4<Float>(0xF5, 0x9E, 0x0B, 0xFF) / 255
    static let residualRed = SIMD4<Float>(0xEF, 0x44, 0x44, 0xFF) / 255
    static let residualNeutral = SIMD4<Float>(1, 1, 1, 1)

    static let uprightTurnDuration = Theme.Motion.CameraMove.settle.duration
    static let openingSettleDuration = Theme.Motion.CameraMove.settle.duration

    static let showsCamerasWhileSolving = true
    static let showsPointsWhileSolving = true
    static let showsCamerasOverSplat = false
    static let showsPointsOverSplat = false

    static let frustumThumbnailPixels = 256

    static let previewMemoryBoundaryBytes: UInt64 = 33 * 1_073_741_824 / 2
}

enum StageOverlayBuilder {
    static func overlay(
        from snapshot: SparseSceneSnapshot,
        tintMode: StageCameraTintMode,
        modelOrientation: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
        includesPoints: Bool = true
    ) -> ViewerOverlayScene {
        let cameras = snapshot.cameras.map { view in
            ViewerOverlayCamera(
                id: view.imageID,
                name: view.imageName,
                position: view.position,
                orientation: view.orientation,
                intrinsics: ViewerPinholeIntrinsics(
                    width: view.intrinsics.width,
                    height: view.intrinsics.height,
                    fx: Float(view.intrinsics.fx),
                    fy: Float(view.intrinsics.fy),
                    cx: Float(view.intrinsics.cx),
                    cy: Float(view.intrinsics.cy)
                ),
                tint: tintMode == .reprojectionError
                    ? tint(forResidual: view.meanReprojectionError)
                    : .standard,
                reprojectionError: tintMode == .reprojectionError ? view.meanReprojectionError.map(Float.init) : nil
            )
        }
        let points = includesPoints && snapshot.pointCount > 0
            ? ViewerOverlayPoints(positions: snapshot.pointPositions, colors: snapshot.pointColors)
            : nil
        return ViewerOverlayScene(
            cameras: cameras,
            points: points,
            modelOrientation: simd_normalize(modelOrientation)
        )
    }

    static func tint(forResidual residual: Double?) -> ViewerOverlayTint {
        guard let residual, residual.isFinite, residual > StageTuning.residualNeutralPixels else {
            return .standard
        }
        return .color(residualColor(residual))
    }

    static func residualColor(_ residual: Double) -> SIMD4<Float> {
        let neutral = StageTuning.residualNeutralPixels
        let amber = StageTuning.residualAmberPixels
        let red = StageTuning.residualRedPixels
        if residual <= neutral { return StageTuning.residualNeutral }
        if residual < amber {
            let t = Float((residual - neutral) / (amber - neutral))
            return simd_mix(StageTuning.residualNeutral, StageTuning.residualAmber, SIMD4(repeating: t))
        }
        if residual < red {
            let t = Float((residual - amber) / (red - amber))
            return simd_mix(StageTuning.residualAmber, StageTuning.residualRed, SIMD4(repeating: t))
        }
        return StageTuning.residualRed
    }

    static func cameraIDs(of scene: ViewerOverlayScene?) -> [String: Int] {
        Dictionary(
            (scene?.cameras ?? []).map { ($0.name, $0.id) },
            uniquingKeysWith: { first, _ in first }
        )
    }
}

enum StageFraming {
    static func pose(
        fitting bounds: ViewerSceneBounds,
        direction: SIMD3<Float>?,
        verticalFOV: Float,
        aspectRatio: Float
    ) -> ViewerCameraPose {
        var forward = direction.map(simd_normalize) ?? SIMD3<Float>(0, 0, -1)
        if !ViewerOverlayGeometry.isFinite(forward) || simd_length_squared(forward) < 0.5 {
            forward = SIMD3<Float>(0, 0, -1)
        }
        let fov = verticalFOV.isFinite && verticalFOV > 0.01 ? verticalFOV : Float.pi / 3
        let aspect = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 1
        let horizontal = 2 * atan(tan(fov / 2) * aspect)
        let distance = 1.1 * bounds.radius / sin(min(fov, horizontal) / 2)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var up = worldUp - simd_dot(worldUp, forward) * forward
        if simd_length_squared(up) < 1e-6 {
            up = SIMD3<Float>(0, 0, forward.y > 0 ? 1 : -1)
        }
        return ViewerCameraPose(
            eye: bounds.center - forward * distance,
            forward: forward,
            up: simd_normalize(up)
        )
    }

    static func meanViewingDirection(
        of scene: ViewerOverlayScene,
        orientation: simd_quatf
    ) -> SIMD3<Float>? {
        guard !scene.cameras.isEmpty else { return nil }
        var sum = SIMD3<Float>.zero
        for camera in scene.cameras {
            sum += orientation.act(camera.forward)
        }
        let mean = sum / Float(scene.cameras.count)
        let length = simd_length(mean)
        guard length.isFinite, length > 0.35 else { return nil }
        return mean / length
    }

    static func bounds(
        of scene: ViewerOverlayScene,
        orientation: simd_quatf
    ) -> ViewerSceneBounds? {
        ViewerOverlayGeometry.robustBounds(of: scene).map { bounds($0, orientation: orientation) }
    }

    // robust is the scene's un-oriented robustBounds(of:), so callers that already have it skip the sort
    static func bounds(_ robust: ViewerSceneBounds, orientation: simd_quatf) -> ViewerSceneBounds {
        ViewerSceneBounds(center: orientation.act(robust.center), radius: robust.radius)
    }

    static func pose(
        fitting scene: ViewerOverlayScene,
        orientation: simd_quatf,
        verticalFOV: Float,
        aspectRatio: Float
    ) -> ViewerCameraPose? {
        guard let robust = ViewerOverlayGeometry.robustBounds(of: scene) else { return nil }
        return pose(
            fitting: scene,
            robustBounds: robust,
            orientation: orientation,
            verticalFOV: verticalFOV,
            aspectRatio: aspectRatio
        )
    }

    static func pose(
        fitting scene: ViewerOverlayScene,
        robustBounds robust: ViewerSceneBounds,
        orientation: simd_quatf,
        verticalFOV: Float,
        aspectRatio: Float
    ) -> ViewerCameraPose {
        pose(
            fitting: bounds(robust, orientation: orientation),
            direction: meanViewingDirection(of: scene, orientation: orientation),
            verticalFOV: verticalFOV,
            aspectRatio: aspectRatio
        )
    }
}
