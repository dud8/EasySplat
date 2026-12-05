import Foundation
import simd
import XCTest
@testable import EasySplatApp

final class ViewerCameraAndBoundsTests: XCTestCase {
    private let fov65 = Float(65 * Double.pi / 180)

    func testSamplingCapsCountIncludesEndpointsAndHandlesSmallInputs() {
        let pointCount = 553_052
        let count = RobustSplatBounds.maximumFallbackSampleCount
        let indices = (0..<count).compactMap { RobustSplatBounds.sampleIndex(slot: $0, pointCount: pointCount) }
        XCTAssertEqual(indices.count, count)
        XCTAssertEqual(indices.first, 0)
        XCTAssertEqual(indices.last, pointCount - 1)
        XCTAssertEqual(Set(indices).count, count)

        XCTAssertEqual((0..<4).compactMap { RobustSplatBounds.sampleIndex(slot: $0, pointCount: 4) }, [0, 1, 2, 3])
        XCTAssertNil(RobustSplatBounds.sampleIndex(slot: 4, pointCount: 4))
        XCTAssertNil(RobustSplatBounds.sampleIndex(slot: 0, pointCount: 0))
    }

    func testBoundsUseMedianCenterAndRejectLowOpacityAndExtremeOutliers() throws {
        let basic = [
            sample(position: .init(0, 0, 0), physicalScale: .init(1, 2, 1)),
            sample(position: .init(2, 4, 6), physicalScale: .init(1, 1, 1)),
            sample(position: .init(4, 8, 12), physicalScale: .init(1, 1, 3)),
        ]
        let b1 = try XCTUnwrap(RobustSplatBounds.compute(samples: basic))
        XCTAssertEqual(b1.center, SIMD3<Float>(2, 4, 6))
        XCTAssertEqual(b1.radius, sqrt(56) + 9, accuracy: 1e-5)

        var withLowOpacity = (0..<8).map { sample(position: .init($0.isMultiple(of: 2) ? -1 : 1, 0, 0)) }
        withLowOpacity.append(contentsOf: (0..<100).map { _ in sample(position: .init(10_000, 10_000, 10_000), opacityLogit: -20) })
        let b2 = try XCTUnwrap(RobustSplatBounds.compute(samples: withLowOpacity))
        XCTAssertEqual(b2.center, .zero)
        XCTAssertEqual(b2.radius, 1.3, accuracy: 1e-5)

        let lowOnly = try XCTUnwrap(RobustSplatBounds.compute(samples: [
            sample(position: .init(-2, 0, 0), opacityLogit: -20),
            sample(position: .init(2, 0, 0), opacityLogit: -20),
        ]))
        XCTAssertEqual(lowOnly.radius, 2.3, accuracy: 1e-5)

        var sparse = (0..<1_000).map { sample(position: .init(Float($0 % 10) * 0.01, 0, 0)) }
        sparse.append(sample(position: .init(1_000_000, 0, 0)))
        XCTAssertLessThan(try XCTUnwrap(RobustSplatBounds.compute(samples: sparse)).radius, 1)

        let nanSample = SplatBoundsSample(position: .init(.nan, 0, 0), logScale: .zero, opacityLogit: 0)
        XCTAssertNil(RobustSplatBounds.compute(samples: [nanSample]))
        let underflow = SplatBoundsSample(position: .init(1_000, 0, 0), logScale: .init(repeating: -Float.greatestFiniteMagnitude), opacityLogit: 4)
        XCTAssertNil(RobustSplatBounds.compute(samples: [underflow]))
    }

    func testFitUsesNarrowerViewportFOVAndHandlesSanitization() {
        let wide = makeState(viewport: CGSize(width: 1_600, height: 900), radius: 5)
        let tall = makeState(viewport: CGSize(width: 700, height: 1_000), radius: 5)
        XCTAssertEqual(wide.distance, 1.1 * 5 / sin(fov65 / 2), accuracy: 1e-5)
        XCTAssertEqual(tall.distance, 1.1 * 5 / sin(tall.horizontalFOV / 2), accuracy: 1e-5)
        XCTAssertTrue((0.60...0.85).contains(projectedDiameterFraction(of: wide)))
        XCTAssertTrue((0.60...0.85).contains(projectedDiameterFraction(of: tall)))

        let invalid = ViewerCameraState(
            target: SIMD3<Float>(.nan, .infinity, -.infinity),
            sceneRadius: -.infinity,
            openingDirection: SIMD3<Float>(.nan, 0, 0),
            viewportSize: CGSize(width: -.infinity, height: .nan),
            verticalFOV: .infinity,
            yaw: .nan,
            pitch: .infinity,
            distance: -.infinity,
            interactionRevision: 12
        )
        assertVector(invalid.target, .zero)
        assertVector(invalid.openingDirection, SIMD3<Float>(0, 0, -1))
        XCTAssertTrue(invalid.yaw.isFinite && invalid.pitch.isFinite && invalid.distance.isFinite)
        XCTAssertGreaterThan(invalid.sceneRadius, 0)
    }

    func testPanFlyTranslateFreeLookAndOrbit() {
        var panState = makeState(viewport: CGSize(width: 1_000, height: 500), radius: 2)
        let origTarget = panState.target
        let scale = 2 * panState.distance * tan(panState.verticalFOV / 2) / 500
        panState.pan(screenDelta: SIMD2<Float>(10, 5))
        assertVector(panState.target, origTarget + SIMD3<Float>(-10 * scale, 5 * scale, 0), accuracy: 1e-5)

        var fly = makeState(target: SIMD3<Float>(1, 2, 3), radius: 4)
        fly.orbit(deltaYaw: 0.4, deltaPitch: -0.25)
        let t0 = fly.target
        let p0 = fly.cameraPosition
        let delta = SIMD3<Float>(0.5, -1.25, 2)
        fly.flyTranslate(delta)
        assertVector(fly.target, t0 + delta, accuracy: 1e-5)
        assertVector(fly.cameraPosition, p0 + delta, accuracy: 1e-5)

        var bounded = makeState(radius: 2)
        bounded.flyTranslate(SIMD3<Float>(19_999, 0, 0))
        let atEdge = bounded
        bounded.flyTranslate(SIMD3<Float>(2, 0, 0))
        XCTAssertEqual(bounded, atEdge)

        var looking = makeState(target: SIMD3<Float>(2, -1, 5), radius: 3)
        looking.orbit(deltaYaw: 0.3, deltaPitch: 0.1)
        var orbiting = looking
        let pos = looking.cameraPosition
        let tgt = looking.target
        looking.freeLook(deltaYaw: 0.4, deltaPitch: -0.2)
        orbiting.orbit(deltaYaw: 0.4, deltaPitch: -0.2)
        assertVector(looking.cameraPosition, pos, accuracy: 1e-4)
        assertVector(orbiting.target, tgt)
        XCTAssertEqual(looking.yaw, orbiting.yaw)
        XCTAssertEqual(looking.pitch, orbiting.pitch)

        let distBefore = looking.distance
        looking.updateViewportSize(CGSize(width: 400, height: 800))
        XCTAssertEqual(looking.distance, distBefore, accuracy: 1e-6)
    }

    func testZoomPointerAnchorClipPlanesFitAndReset() throws {
        var zoom = makeState(target: SIMD3<Float>(3, -2, 7), viewport: CGSize(width: 1_000, height: 600), radius: 4)
        zoom.orbit(deltaYaw: 0.35, deltaPitch: -0.2)
        let pointer = CGPoint(x: 780, y: 155)
        let before = try XCTUnwrap(zoom.targetPlanePoint(at: pointer))
        zoom.zoomByScroll(delta: -8, anchoredAt: pointer)
        assertVector(try XCTUnwrap(zoom.targetPlanePoint(at: pointer)), before, accuracy: 2e-5)

        var clip = makeState(radius: 20)
        clip.zoomByScroll(delta: 400)
        XCTAssertGreaterThan(clip.clipPlanes.far, clip.clipPlanes.near)

        var rolled = makeState(viewport: CGSize(width: 1_200, height: 800), radius: 25)
        let opening = ViewerOpeningCamera(
            eye: SIMD3(1, 2, 3),
            forward: simd_normalize(SIMD3(-0.34, -0.31, -0.89)),
            up: simd_normalize(SIMD3(-0.55, -0.66, 0.51)),
            verticalFOVRadians: 0.9,
            orbitDistance: 2.7
        )
        XCTAssertTrue(rolled.applyOpeningCamera(opening, ifInteractionRevisionMatches: rolled.interactionRevision))
        XCTAssertGreaterThan(abs(rolled.roll), 2)
        rolled.clearRoll()
        XCTAssertEqual(rolled.roll, 0)
        rolled.updateViewportSize(CGSize(width: 900, height: 700))
        XCTAssertEqual(rolled.roll, 0, accuracy: 1e-5)

        let center = SIMD3<Float>(2, 3, 4)
        let dir = simd_normalize(SIMD3<Float>(1, -0.25, -2))
        var resettable = makeState(target: center, radius: 6, opening: dir)
        let d0 = resettable.distance
        resettable.pan(screenDelta: SIMD2<Float>(120, -80))
        resettable.orbit(deltaYaw: 0.7, deltaPitch: 0.3)
        resettable.fit()
        assertVector(resettable.target, center, accuracy: 1e-6)
        XCTAssertEqual(resettable.distance, d0, accuracy: 1e-5)
        resettable.reset()
        assertVector(resettable.forwardDirection, dir, accuracy: 1e-5)
    }

    private func sample(
        position: SIMD3<Float>,
        physicalScale: SIMD3<Float> = .init(repeating: 0.1),
        opacityLogit: Float = 4
    ) -> SplatBoundsSample {
        SplatBoundsSample(
            position: position,
            logScale: SIMD3<Float>(log(physicalScale.x), log(physicalScale.y), log(physicalScale.z)),
            opacityLogit: opacityLogit
        )
    }

    private func makeState(
        target: SIMD3<Float> = .zero,
        viewport: CGSize = CGSize(width: 1_200, height: 800),
        radius: Float = 3,
        opening: SIMD3<Float> = SIMD3<Float>(0, 0, -1)
    ) -> ViewerCameraState {
        ViewerCameraState(
            target: target,
            sceneRadius: radius,
            openingDirection: opening,
            viewportSize: viewport,
            verticalFOV: fov65
        )
    }

    private func projectedDiameterFraction(of state: ViewerCameraState) -> Float {
        let limitingHalfFOV = min(state.horizontalFOV, state.verticalFOV) / 2
        return state.sceneRadius / (state.distance * tan(limitingHalfFOV))
    }

    private func assertVector(
        _ actual: SIMD3<Float>,
        _ expected: SIMD3<Float>,
        accuracy: Float = 1e-6,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(actual.x, expected.x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.z, expected.z, accuracy: accuracy, file: file, line: line)
    }
}
