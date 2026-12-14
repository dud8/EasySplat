import AppKit
import CoreGraphics
import Foundation
import MetalKit
import MetalSplatter
import SplatIO
import simd
import XCTest
@testable import EasySplatApp
@testable import EasySplatCore

final class SplatCleanupTests: XCTestCase {
    private let cylinder = SplatFocusBounds(
        cylinderAround: SIMD3(0.2, -0.1, 0.3),
        up: SIMD3(0, 1, 0),
        radius: 0.8,
        bottom: -0.4,
        top: 0.6
    )

    private var box: SplatFocusBounds {
        let converted = SplatCropEditing.converting(cylinder, to: .box)
        return SplatCropEditing.setting(yaw: 30 * .pi / 180, of: converted)
    }

    func testAxisParameterAndNearParallelDragFallback() throws {
        let ray = SplatRay(origin: SIMD3(2, 0.5, 5), direction: SIMD3(0, 0, -1))
        let t = try XCTUnwrap(SplatGizmoMath.axisParameter(ray: ray, point: .zero, axis: SIMD3(1, 0, 0)))
        XCTAssertEqual(t, 2, accuracy: 1e-5)

        let parallel = SplatRay(origin: SIMD3(0, 3, 0.01), direction: SIMD3(0, -1, 0.001))
        XCTAssertNil(SplatGizmoMath.axisParameter(ray: parallel, point: .zero, axis: SIMD3(0, 1, 0)))

        let eye = SIMD3<Float>(0.2, 5, 0.3001)
        func downRay(_ pt: CGPoint) -> SplatRay {
            SplatRay(origin: eye, direction: SIMD3(Float(pt.x - 200) * 0.001, -1, Float(pt.y - 200) * 0.001))
        }
        let project: (SIMD3<Float>) -> CGPoint? = { p in
            CGPoint(x: 200 + CGFloat(p.x - eye.x) * 100, y: 200 + CGFloat(p.z - eye.z) * 100)
        }
        let start = SplatCropDragMapping.Start(
            handle: .cylinderTop, region: cylinder, point: CGPoint(x: 200, y: 200),
            ray: downRay(CGPoint(x: 200, y: 200)), rim: SIMD3(1, 0, 0)
        )
        XCTAssertEqual(
            SplatCropDragMapping.region(
                from: start, to: start.point, ray: start.ray, option: false, shift: false,
                minimumExtent: 1e-3, limit: 10, project: project
            ),
            cylinder
        )
        let moved = SplatCropDragMapping.region(
            from: start, to: CGPoint(x: 200, y: 160), ray: downRay(CGPoint(x: 200, y: 160)),
            option: false, shift: false, minimumExtent: 1e-3, limit: 10, project: project
        )
        XCTAssertTrue(moved.isUsable)
        let top = SplatCropEditing.heights(of: moved, origin: .zero).top
        XCTAssertGreaterThan(top, SplatCropEditing.heights(of: cylinder, origin: .zero).top)
        XCTAssertLessThan(top, 2)
    }

    func testFaceRadiusYawAndShapeConversions() {
        let region = box
        let axis0 = SplatCropEditing.axis(0, of: region)
        let eye = region.center + SIMD3(0, 0.5, 4)
        let faceStart = startDrag(.face(axis: 0, positive: true), region: region, through: region.center + axis0 * region.halfExtents.x, eye: eye)
        let movedFace = drag(faceStart, to: region.center + axis0 * (region.halfExtents.x + 0.3), eye: eye)
        XCTAssertLessThan(
            simd_distance(region.center - axis0 * region.halfExtents.x, movedFace.center - axis0 * movedFace.halfExtents.x),
            1e-3
        )
        XCTAssertEqual(movedFace.halfExtents.x, region.halfExtents.x + 0.15, accuracy: 2e-3)

        let axis2 = SplatCropEditing.axis(2, of: region)
        let symEye = region.center + SIMD3(3, 1, 0.5)
        let symStart = startDrag(.face(axis: 2, positive: false), region: region, through: region.center - axis2 * region.halfExtents.z, eye: symEye)
        let symMoved = drag(symStart, to: region.center - axis2 * (region.halfExtents.z + 0.2), eye: symEye, option: true)
        XCTAssertLessThan(simd_distance(symMoved.center, region.center), 1e-4)
        XCTAssertEqual(symMoved.halfExtents.z, region.halfExtents.z + 0.2, accuracy: 2e-3)

        let clamped = SplatCropEditing.movingFace(cylinder, axis: 1, positive: true, toOffset: -5, symmetric: false, minimumExtent: 0.01)
        XCTAssertEqual(clamped.halfExtents.y, 0.01, accuracy: 1e-6)
        XCTAssertTrue(clamped.isUsable)

        let rim = SplatCropEditing.rimDirection(of: cylinder, eye: eye)
        let rimStart = startDrag(.radius, region: cylinder, through: cylinder.center + rim * cylinder.halfExtents.x, eye: eye)
        let rimMoved = drag(rimStart, to: cylinder.center + rim * 1.1, eye: eye)
        XCTAssertEqual(rimMoved.halfExtents.x, 1.1, accuracy: 2e-3)
        XCTAssertEqual(rimMoved.halfExtents.x, rimMoved.halfExtents.z)

        let a = SplatCropEditing.axes(of: region)
        let top = region.center + a.y * region.halfExtents.y
        let yawEye = top + SIMD3(0.5, 3, 2)
        let handle = top + a.z * region.halfExtents.z
        let yawStart = startDrag(.yaw, region: region, through: handle, eye: yawEye)
        let turned = simd_quatf(angle: 0.2, axis: a.y).act(handle - top) + top
        let snapped = drag(yawStart, to: turned, eye: yawEye, shift: true)
        XCTAssertEqual(SplatCropEditing.yaw(of: snapped) * 180 / .pi, 45, accuracy: 1e-3)

        let asBox = SplatCropEditing.converting(cylinder, to: .box)
        let cylVol = Float.pi * cylinder.halfExtents.x * cylinder.halfExtents.z * 2 * cylinder.halfExtents.y
        let boxVol = 8 * asBox.halfExtents.x * asBox.halfExtents.y * asBox.halfExtents.z
        XCTAssertEqual(boxVol, cylVol, accuracy: cylVol * 1e-5)
        XCTAssertEqual(SplatCropEditing.converting(asBox, to: .cylinder).halfExtents.x, cylinder.halfExtents.x, accuracy: 1e-5)
    }

    func testInspectorDimensionsAndFilterConstruction() {
        let origin = cylinder.center
        for dimension in CropDimension.dimensions(for: .box) {
            let value = dimension.value(of: box, origin: origin)
            let updated = dimension.setting(value + (dimension.isAngle ? 10 : 0.25), of: box, origin: origin, minimumExtent: 1e-3)
            XCTAssertEqual(dimension.value(of: updated, origin: origin), value + (dimension.isAngle ? 10 : 0.25), accuracy: 1e-3)
        }
        XCTAssertEqual(CropDimension.step(forScale: 2), 0.01)
        XCTAssertEqual(CropDimension.step(forScale: 30), 0.1, accuracy: 1e-9)

        let editing = SplatCleanupFilter.filter(crop: cylinder, isEditing: true, minimumOpacity: 0.1, maximumTrace: 2)
        XCTAssertFalse(editing.cropBox.analyticClipping)
        XCTAssertEqual(editing.cropBox.edgeSoftness, 0)
        XCTAssertEqual(editing.cropBox.outsideAlphaScale, SplatCleanupFilter.editingOutsideAlpha)

        let settled = SplatCleanupFilter.filter(crop: cylinder, isEditing: false, minimumOpacity: 0.1, maximumTrace: 2)
        XCTAssertEqual(settled.cropBox, cylinder.cropBox)
        XCTAssertEqual(settled.minimumOpacity, 0.1, accuracy: 1e-7)
        XCTAssertEqual(SplatCleanupFilter.filter(crop: nil, isEditing: false, minimumOpacity: 0, maximumTrace: .infinity), .none)
    }

    @MainActor
    func testStageSceneCropEdgeUsesDraftAndSettledFiltersWithUndo() throws {
        let viewport = ViewportModel()
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = viewport.view
        let undo = try XCTUnwrap(window.undoManager)
        undo.groupsByEvent = false

        let scene = StageScene(viewport: viewport)
        scene.focusSource = SplatFocusSource(
            classification: SplatCaptureClassification(
                geometry: .inwardOrbit(center: .zero, radius: 2, up: SIMD3(0, 1, 0)),
                cameraCount: 8
            ),
            derivedBounds: cylinder
        )
        scene.isFocusLive = true
        scene.splatPresence = .final
        scene.syncFocus()

        XCTAssertEqual(viewport.filter.cropBox.edgeSoftness, SplatFocusBounds.defaultEdgeSoftness)
        XCTAssertFalse(viewport.filter.cropBox.analyticClipping)
        XCTAssertTrue(scene.beginCropEditing())

        undo.beginUndoGrouping()
        scene.chooseCropEdge(.sharp)
        undo.endUndoGrouping()
        XCTAssertEqual(scene.displayedCrop?.edgeSoftness, 0)
        XCTAssertTrue(viewport.filter.cropBox.analyticClipping)
        XCTAssertEqual(viewport.filter.cropBox.outsideAlphaScale, SplatCleanupFilter.editingOutsideAlpha)
        let settled = try XCTUnwrap(viewport.settledFilter)
        XCTAssertTrue(settled.cropBox.analyticClipping)
        XCTAssertEqual(settled.cropBox.outsideAlphaScale, 0)

        undo.undo()
        XCTAssertEqual(scene.displayedCrop, cylinder)
        XCTAssertFalse(viewport.filter.cropBox.analyticClipping)
        undo.redo()
        XCTAssertTrue(viewport.filter.cropBox.analyticClipping)

        undo.beginUndoGrouping()
        scene.endCropEditing(commit: true)
        undo.endUndoGrouping()
        XCTAssertEqual(scene.effectiveFocusPreference?.region?.edgeSoftness, 0)
        XCTAssertEqual(viewport.filter, settled)
    }

    func testTraceTablePercentilesMatchSurvivorCounts() async throws {
        let thresholds = SplatTraceTable.shares.map { $0 * 10 }
        let table = SplatTraceTable(splatCount: 1000, thresholds: thresholds)
        XCTAssertEqual(table.maximumTrace(for: 1), .infinity)
        XCTAssertEqual(table.maximumTrace(for: 0.95), thresholds[50])
        XCTAssertEqual(SplatTraceTable.index(for: 0.9504), 50)
        XCTAssertEqual(SplatTraceTable.index(for: .nan), SplatTraceTable.shares.count - 1)

        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let renderer = try SplatRenderer(
            device: device, colorFormat: .bgra8Unorm, depthFormat: .invalid, stencilFormat: .invalid,
            sampleCount: 1, maxViewCount: 1, maxSimultaneousRenders: 1, sortOrdering: .cameraForwardDepth
        )
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        func uniform() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float((state >> 40) & 0xFF_FFFF) / Float(0xFF_FFFF)
        }
        let count = 2_000
        try renderer.ensureAdditionalCapacity(count)
        for _ in 0..<count {
            try renderer.add(SplatScenePoint(
                position: SIMD3(uniform() - 0.5, uniform() - 0.5, uniform() - 0.5) * 2,
                normal: .zero,
                color: .linearUInt8(200, 200, 200),
                opacity: -4 + 8 * uniform(),
                scale: SIMD3(log(0.005 + 0.1 * uniform()), log(0.005 + 0.05 * uniform()), log(0.005 + 0.02 * uniform())),
                rotation: simd_quatf(angle: 6 * uniform(), axis: simd_normalize(SIMD3(uniform(), uniform(), 1)))
            ))
        }
        let source = renderer.selectionSource()
        let loaded = try await SplatTraceTable.load(from: source)
        XCTAssertEqual(loaded.splatCount, count)
        for percentile in [0.9, 0.95, 1.0] {
            let filter = SplatCleanupFilter.filter(
                crop: cylinder, isEditing: false, minimumOpacity: 0.15, maximumTrace: loaded.maximumTrace(for: percentile)
            )
            let shown = try await source.survivorCount(for: filter)
            let exported = try await source.survivors(for: filter)
            XCTAssertEqual(shown, exported.count)
        }
    }

    @MainActor
    func testLevelingComposesPitchThenRollAndMatchesOverlayTransform() throws {
        let heading = SIMD3<Float>(0, 0, -1)
        let pitch = SplatLevelingMath.rotation(pitchDegrees: 6, rollDegrees: 0, heading: heading)
        let roll = SplatLevelingMath.rotation(pitchDegrees: 0, rollDegrees: 4, heading: heading)
        let both = SplatLevelingMath.rotation(pitchDegrees: 6, rollDegrees: 4, heading: heading)
        let p = SIMD3<Float>(0.3, 0.7, -0.2)
        XCTAssertLessThan(simd_distance(both.act(p), roll.act(pitch.act(p))), 1e-6)
        XCTAssertEqual(SplatLevelingMath.clamp(240), 180)
        XCTAssertEqual(SplatLevelingMath.stepped(6.04), 6, accuracy: 1e-5)

        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 200, height: 100), device: device)
        let renderer = try XCTUnwrap(MetalKitSceneRenderer(view))
        renderer.mtkView(view, drawableSizeWillChange: CGSize(width: 200, height: 100))
        XCTAssertTrue(renderer.activateSceneConfiguration(
            bounds: ViewerSceneBounds(center: SIMD3(0.5, 0, -1), radius: 2),
            openingDirection: SIMD3(0, 0, -1),
            isViewOnlyFlipActive: true,
            ifInteractionRevisionMatches: renderer.interactionRevision,
            requestDraw: false
        ))
        renderer.setLeveling(ViewerLevel(pitchDegrees: 6, rollDegrees: -3))
        let model = renderer.viewOnlyModelMatrix
        let overlay = renderer.overlayTransform
        let testPt = SIMD3<Float>(0.9, 0.4, -1.3)
        let splat = model * SIMD4<Float>(testPt, 1)
        let drawn = overlay.rotation * testPt + overlay.translation
        XCTAssertLessThan(simd_distance(SIMD3(splat.x, splat.y, splat.z), drawn), 1e-5)

        let rotation = simd_float4x4(simd_quatf(angle: 0.1, axis: SIMD3(1, 0, 0)))
        for seg in StageScene.levelGrid(center: SIMD3(0, 1, 0), radius: 2, modelMatrix: rotation, steps: 16) {
            let a = rotation * SIMD4<Float>(seg.a, 1)
            XCTAssertEqual(a.y, (rotation * SIMD4<Float>(0, 1, 0, 1)).y, accuracy: 1e-5)
        }
        let start = Date()
        XCTAssertEqual(StageScene.gridOpacity(since: start, now: start.addingTimeInterval(0.5)), 1)
        XCTAssertEqual(StageScene.gridOpacity(since: start, now: start.addingTimeInterval(5)), 0)
    }

    private func startDrag(_ handle: SplatCropHandle, region: SplatFocusBounds, through point: SIMD3<Float>, eye: SIMD3<Float>) -> SplatCropDragMapping.Start {
        SplatCropDragMapping.Start(
            handle: handle, region: region, point: Self.screen(point, eye: eye),
            ray: SplatRay(origin: eye, direction: point - eye), rim: SplatCropEditing.rimDirection(of: region, eye: eye)
        )
    }

    private func drag(_ start: SplatCropDragMapping.Start, to point: SIMD3<Float>, eye: SIMD3<Float>, option: Bool = false, shift: Bool = false) -> SplatFocusBounds {
        SplatCropDragMapping.region(
            from: start, to: Self.screen(point, eye: eye), ray: SplatRay(origin: eye, direction: point - eye),
            option: option, shift: shift, minimumExtent: 1e-3, limit: 10, project: { Self.screen($0, eye: eye) }
        )
    }

    private static func screen(_ p: SIMD3<Float>, eye: SIMD3<Float>) -> CGPoint {
        let v = p - eye
        let depth = max(abs(v.z), 1e-3)
        return CGPoint(x: 400 + CGFloat(v.x / depth) * 400, y: 300 - CGFloat(v.y / depth) * 400)
    }
}
