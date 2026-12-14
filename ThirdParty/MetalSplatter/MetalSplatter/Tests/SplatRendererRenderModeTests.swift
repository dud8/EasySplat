import Metal
import SplatIO
import simd
import QuartzCore
import XCTest
@testable import MetalSplatter

final class SplatRendererRenderModeTests: XCTestCase {

    // MARK: default path

    /// Compare the default mode with the shader baseline for the same geometry storage
    /// and projection. Compile both sources in the same way.
    func testDefaultModeIsBitIdenticalToTheBaselineShader() throws {
        let harness = try Harness()
        let current = try String(contentsOf: Self.shaderSourceURL, encoding: .utf8)
        let currentLibrary = try harness.device.makeLibrary(source: current, options: nil)
        let referenceLibrary = try harness.device.makeLibrary(source: Self.baselineShaderSource, options: nil)

        for (name, points) in [("SH0", Harness.cloud(count: 600)), ("SH3", Harness.directionalCloud(count: 600))] {
            let renderer = try harness.makeRenderer()
            try harness.load(renderer, points: points)
            let camera = Harness.camera(eye: SIMD3(0.4, 0.3, 3.2), target: .zero, size: SIMD2(160, 120))
            try harness.sort(renderer, for: camera)

            let production = try harness.render(renderer, camera: camera)
            renderer.pipelineState = try harness.pipeline(library: currentLibrary)
            let currentFrame = try harness.render(renderer, camera: camera)
            renderer.pipelineState = try harness.pipeline(library: referenceLibrary)
            let referenceFrame = try harness.render(renderer, camera: camera)

            XCTAssertGreaterThan(Harness.litPixelCount(production), 1_000, name)
            assertSameFrame(currentFrame, referenceFrame, "\(name): default path diverged from the baseline shader")
            assertSameFrame(production, referenceFrame, "\(name): bundled library diverged from the baseline shader")
        }
    }

    func testRenderSettingsMatchTheShaderLayout() {
        typealias Settings = SplatRenderer.RenderSettings
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropRotation), 0)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropCenter), 48)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropHalfExtents), 64)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropOutsideAlphaScale), 80)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.minimumOpacity), 84)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.maximumCovarianceTrace), 88)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.depthNear), 92)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.depthFar), 96)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.pointSize), 100)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.renderMode), 104)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropEnabled), 108)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropShape), 112)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropEdgeSoftness), 116)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropFootprintSigmas), 120)
        XCTAssertEqual(MemoryLayout<Settings>.offset(of: \.cropAnalyticClip), 124)
        XCTAssertEqual(MemoryLayout<Settings>.stride, 128)
        XCTAssertEqual(SplatRenderer.BufferIndex.renderSettings.rawValue, 4)
    }

    // MARK: modes

    func testAlbedoMatchesSplatForSH0AndDropsViewDependenceForSH3() throws {
        let harness = try Harness()
        let camera = Harness.camera(eye: SIMD3(0.6, -0.4, 3), target: .zero, size: SIMD2(96, 96))

        let sh0 = try harness.makeRenderer()
        try harness.load(sh0, points: Harness.cloud(count: 200))
        try harness.sort(sh0, for: camera)
        let sh0Splat = try harness.render(sh0, camera: camera)
        sh0.renderMode = .albedo
        assertSameFrame(try harness.render(sh0, camera: camera), sh0Splat, "SH0 albedo")

        let directional = Harness.directionalCloud(count: 200)
        let sh3 = try harness.makeRenderer()
        try harness.load(sh3, points: directional)
        try harness.sort(sh3, for: camera)
        let sh3Splat = try harness.render(sh3, camera: camera)
        sh3.renderMode = .albedo
        let sh3Albedo = try harness.render(sh3, camera: camera)
        XCTAssertGreaterThan(Harness.worstDifference(sh3Splat, sh3Albedo), 0.2)

        // Albedo of the full model is the same picture as the model reduced to its DC term.
        let dcOnly = try harness.makeRenderer()
        try harness.load(dcOnly, points: directional.map(Harness.droppingHigherOrderTerms))
        try harness.sort(dcOnly, for: camera)
        assertSameFrame(try harness.render(dcOnly, camera: camera), sh3Albedo, "DC-only model")
    }

    func testEllipsoidsAreOpaqueOneSigmaShapesWithADarkerRim() throws {
        let harness = try Harness()
        let size = SIMD2(129, 129)
        let camera = Harness.camera(eye: SIMD3(0, 0, 4), target: .zero, size: size)
        let renderer = try harness.makeRenderer()
        // Faint on purpose: the ellipse is drawn opaque whatever the stored alpha.
        try harness.load(renderer, points: [
            Harness.point(at: .zero, logScale: log(0.4), color: (200, 120, 40), opacityLogit: -1)
        ])

        renderer.renderMode = .ellipsoids
        let frame = try harness.render(renderer, camera: camera)
        let centre = Harness.pixel(frame, x: 64, y: 64, width: size.x)
        XCTAssertEqual(centre.a, 255)
        XCTAssertEqual(Int(centre.r), 200, accuracy: 1)
        XCTAssertEqual(Int(centre.g), 120, accuracy: 1)
        XCTAssertEqual(Int(centre.b), 40, accuracy: 1)

        let sigma = Harness.projectedSigma(scale: 0.4, depth: 4, camera: camera)
        let radius = (64...128).last { Harness.pixel(frame, x: $0, y: 64, width: size.x).a > 0 }! - 64
        XCTAssertEqual(Float(radius), sigma, accuracy: 1.5, "the ellipse must stop at 1 sigma")

        let rim = Harness.pixel(frame, x: 64 + radius, y: 64, width: size.x)
        XCTAssertEqual(rim.a, 255)
        XCTAssertLessThan(Int(rim.r), Int(centre.r) * 6 / 10)
        for x in (64 + radius + 1)...128 {
            XCTAssertEqual(Harness.pixel(frame, x: x, y: 64, width: size.x).a, 0)
        }

        renderer.renderMode = .splat
        let splat = try harness.render(renderer, camera: camera)
        XCTAssertGreaterThan(Harness.pixel(splat, x: 64 + radius + 3, y: 64, width: size.x).a, 0,
                             "a Gaussian reaches past 1 sigma; the ellipse is the clipped shape")
        XCTAssertLessThan(Harness.pixel(splat, x: 64, y: 64, width: size.x).a, 255)
    }

    func testDepthColoursByDistanceAndIgnoresStoredColour() throws {
        let harness = try Harness()
        let size = SIMD2(128, 64)
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        func scene(_ near: (UInt8, UInt8, UInt8), _ far: (UInt8, UInt8, UInt8)) -> [SplatScenePoint] {
            [
                Harness.point(at: SIMD3(-0.6, 0, -2), logScale: log(0.06), color: near, opacityLogit: 6),
                Harness.point(at: SIMD3(1.8, 0, -6), logScale: log(0.18), color: far, opacityLogit: 6),
            ]
        }
        func depthFrame(_ points: [SplatScenePoint]) throws -> [UInt8] {
            let renderer = try harness.makeRenderer()
            try harness.load(renderer, points: points)
            try harness.sort(renderer, for: camera)
            renderer.renderMode = .depth
            renderer.depthNear = 1.5
            renderer.depthFar = 7
            return try harness.render(renderer, camera: camera)
        }

        let first = try depthFrame(scene((255, 0, 0), (0, 0, 255)))
        let second = try depthFrame(scene((10, 200, 30), (250, 250, 250)))
        assertSameFrame(first, second, "depth must not depend on stored colour")

        let near = Harness.pixel(first, x: Harness.projectedPixel(SIMD3(-0.6, 0, -2), camera: camera).x, y: 32, width: size.x)
        let far = Harness.pixel(first, x: Harness.projectedPixel(SIMD3(1.8, 0, -6), camera: camera).x, y: 32, width: size.x)
        XCTAssertGreaterThan(near.a, 200)
        XCTAssertGreaterThan(far.a, 200)
        XCTAssertGreaterThan(near.luminance, far.luminance + 60)
    }

    func testPointsAreExactlySizedOpaqueSquares() throws {
        let harness = try Harness()
        let size = SIMD2(64, 64)
        // On the optical axis the centre lands on the corner shared by four pixels.
        let camera = Harness.camera(eye: SIMD3(0, 0, 3), target: .zero, size: size)
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: [
            Harness.point(at: .zero, logScale: log(0.8), color: (30, 160, 220), opacityLogit: -2)
        ])
        renderer.renderMode = .points

        for (pointSize, side) in [(Float(4), 4), (2, 2), (6, 6)] {
            renderer.pointSize = pointSize
            let frame = try harness.render(renderer, camera: camera)
            XCTAssertEqual(Harness.litPixelCount(frame), side * side, "point size \(pointSize)")
            let lo = 32 - side / 2
            for y in lo..<(lo + side) {
                for x in lo..<(lo + side) {
                    let pixel = Harness.pixel(frame, x: x, y: y, width: size.x)
                    XCTAssertEqual(pixel.a, 255)
                    XCTAssertEqual(Int(pixel.r), 30, accuracy: 1)
                    XCTAssertEqual(Int(pixel.g), 160, accuracy: 1)
                    XCTAssertEqual(Int(pixel.b), 220, accuracy: 1)
                }
            }
        }
    }

    // MARK: filters

    func testFiltersCullTheirSplatsInEveryMode() throws {
        let harness = try Harness()
        let size = SIMD2(160, 64)
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let faint = SIMD3<Float>(-1.2, 0, -4)
        let large = SIMD3<Float>(0, 0, -4)
        let kept = SIMD3<Float>(1.2, 0, -4)
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: [
            Harness.point(at: faint, logScale: log(0.05), color: (255, 255, 255), opacityLogit: -3),
            Harness.point(at: large, logScale: log(0.12), color: (255, 255, 255), opacityLogit: 6),
            Harness.point(at: kept, logScale: log(0.05), color: (255, 255, 255), opacityLogit: 6),
        ])
        try harness.sort(renderer, for: camera)
        let sigmoidMinusThree = 1 / (1 + exp(Float(3)))
        let largeTrace = 3 * 0.12 * Float(0.12)
        let rotatedBox = SplatFilter.CropBox(
            center: kept,
            halfExtents: SIMD3(0.3, 0.3, 0.3),
            rotation: simd_quatf(angle: .pi / 4, axis: SIMD3(0, 1, 0))
        )
        let cases: [(SplatFilter, [Bool])] = [
            (.none, [true, true, true]),
            (SplatFilter(minimumOpacity: sigmoidMinusThree + 0.01), [false, true, true]),
            (SplatFilter(maximumCovarianceTrace: largeTrace * 0.5), [true, false, true]),
            (SplatFilter(cropBox: rotatedBox), [false, false, true]),
        ]

        for mode in SplatRenderMode.allCases {
            renderer.renderMode = mode
            renderer.depthNear = 1
            renderer.depthFar = 8
            for (filter, expected) in cases {
                renderer.filter = filter
                let frame = try harness.render(renderer, camera: camera)
                for (position, visible) in zip([faint, large, kept], expected) {
                    let pixel = Harness.projectedPixel(position, camera: camera)
                    let alpha = Harness.pixel(frame, x: pixel.x, y: pixel.y, width: size.x).a
                    if visible {
                        XCTAssertGreaterThan(alpha, 0, "\(mode) \(filter) \(position)")
                    } else {
                        XCTAssertEqual(alpha, 0, "\(mode) \(filter) \(position)")
                    }
                }
            }
        }
    }

    func testGhostAlphaScalesOutsideSplats() throws {
        let harness = try Harness()
        let size = SIMD2(128, 64)
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let inside = SIMD3<Float>(-0.8, 0, -4)
        let outside = SIMD3<Float>(0.8, 0, -4)
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: [
            Harness.point(at: inside, logScale: log(0.06), color: (240, 240, 240), opacityLogit: 1),
            Harness.point(at: outside, logScale: log(0.06), color: (240, 240, 240), opacityLogit: 1),
        ])
        try harness.sort(renderer, for: camera)
        func alphas() throws -> (inside: Double, outside: Double) {
            let frame = try harness.render(renderer, camera: camera)
            let a = Harness.projectedPixel(inside, camera: camera)
            let b = Harness.projectedPixel(outside, camera: camera)
            return (Double(Harness.pixel(frame, x: a.x, y: a.y, width: size.x).a),
                    Double(Harness.pixel(frame, x: b.x, y: b.y, width: size.x).a))
        }

        for mode in [SplatRenderMode.splat, .points] {
            renderer.renderMode = mode
            renderer.filter = .none
            let plain = try alphas()
            renderer.filter = SplatFilter(cropBox: .init(
                center: inside, halfExtents: SIMD3(repeating: 0.4), outsideAlphaScale: 0.25
            ))
            let ghosted = try alphas()
            XCTAssertEqual(ghosted.inside, plain.inside, "\(mode)")
            XCTAssertEqual(ghosted.outside, plain.outside * 0.25, accuracy: 1.5, "\(mode)")
            XCTAssertGreaterThan(ghosted.outside, 0, "\(mode)")
        }
    }

    /// One splat per pixel at the centre of that pixel, drawn as 1-pixel points, so the
    /// lit pixels are exactly the splats the shader kept.
    func testSelectionMatchesWhatTheShaderCulls() async throws {
        let harness = try Harness()
        let size = SIMD2(64, 32)
        let depth: Float = 5
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let projection = camera.projectionMatrix
        var points: [SplatScenePoint] = []
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        func uniform() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float((state >> 40) & 0xFF_FFFF) / Float(0xFF_FFFF)
        }
        for row in 0..<size.y {
            for column in 0..<size.x {
                let ndc = SIMD2<Float>(
                    (Float(column) + 0.5) / Float(size.x) * 2 - 1,
                    1 - (Float(row) + 0.5) / Float(size.y) * 2
                )
                points.append(SplatScenePoint(
                    position: SIMD3(ndc.x * depth / projection[0][0], ndc.y * depth / projection[1][1], -depth),
                    normal: .zero,
                    color: .linearUInt8(255, 255, 255),
                    opacity: -4 + 8 * uniform(),
                    scale: SIMD3(log(0.01 + 0.2 * uniform()), log(0.01 + 0.05 * uniform()), log(0.01 + 0.1 * uniform())),
                    rotation: simd_quatf(angle: 6 * uniform(), axis: simd_normalize(SIMD3(uniform(), uniform(), 1)))
                ))
            }
        }
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: points)
        renderer.renderMode = .points
        renderer.pointSize = 1

        let source = renderer.selectionSource()
        XCTAssertEqual(source.splatCount, points.count)
        let traces = (0..<points.count).map { index -> Float in
            let splat = renderer.splatBuffer.values[index]
            return Float(splat.covA.x) + Float(splat.covB.x) + Float(splat.covB.z)
        }.sorted()
        let box = SplatFilter.CropBox(
            center: SIMD3(0.3, -0.1, -depth),
            halfExtents: SIMD3(0.9, 0.35, 0.5),
            rotation: simd_quatf(angle: 0.5, axis: SIMD3(0, 0, 1))
        )
        let quantiles = try await source.covarianceTraceQuantiles(at: [0.9, 0.95, 0.99])
        var filters = [
            SplatFilter.none,
            SplatFilter(minimumOpacity: 0.42),
            // Thresholds taken from the data, the way a percentile slider will pick them.
            SplatFilter(maximumCovarianceTrace: traces[traces.count * 9 / 10]),
            SplatFilter(cropBox: box),
            SplatFilter(cropBox: box, minimumOpacity: 0.2, maximumCovarianceTrace: traces[traces.count / 2]),
        ]
        filters += quantiles.map { SplatFilter(maximumCovarianceTrace: $0) }
        filters.append(SplatFilter(cropBox: box, minimumOpacity: 0.15, maximumCovarianceTrace: quantiles[1]))
        for filter in filters {
            renderer.filter = filter
            let frame = try harness.render(renderer, camera: camera)
            let selection = try await source.survivors(for: filter)
            let count = try await source.survivorCount(for: filter)
            XCTAssertEqual(count, selection.count)
            XCTAssertEqual(selection.totalCount, points.count)
            var lit = 0
            for index in 0..<points.count {
                let visible = Harness.pixel(frame, x: index % size.x, y: index / size.x, width: size.x).a > 0
                if visible { lit += 1 }
                XCTAssertEqual(selection.contains(index), visible, "\(filter) row \(index)")
            }
            XCTAssertEqual(lit, selection.count, "\(filter)")
            let indices = selection.sortedIndices()
            XCTAssertEqual(indices.count, selection.count)
            XCTAssertEqual(indices, indices.sorted())
            XCTAssertTrue(indices.allSatisfy { selection.contains(Int($0)) })
        }
        let all = try await source.survivors(for: .none)
        XCTAssertEqual(all.count, points.count)
        XCTAssertFalse(all.contains(points.count))
    }

    func testTraceQuantilesKeepAtLeastTheirShare() async throws {
        let harness = try Harness()
        let renderer = try harness.makeRenderer()
        let points = Harness.cloud(count: 5_000)
        try harness.load(renderer, points: points)
        let source = renderer.selectionSource()
        let shares: [Float] = [0, 0.25, 0.5, 0.9, 0.95, 0.999, 1]
        let quantiles = try await source.covarianceTraceQuantiles(at: shares)
        XCTAssertEqual(quantiles, quantiles.sorted())
        let traces = (0..<points.count).map { index -> Float in
            let splat = renderer.splatBuffer.values[index]
            return Float(splat.covA.x) + Float(splat.covB.x) + Float(splat.covB.z)
        }
        for (share, quantile) in zip(shares, quantiles) {
            let kept = try await source.survivorCount(for: SplatFilter(maximumCovarianceTrace: quantile))
            XCTAssertEqual(kept, traces.filter { $0 <= quantile }.count)
            XCTAssertGreaterThanOrEqual(Double(kept), (Double(share) * Double(points.count)).rounded(.up))
            let below = traces.filter { $0 < quantile }.count
            XCTAssertLessThan(Double(below), max(1, Double(share) * Double(points.count)), "share \(share)")
        }
        XCTAssertEqual(quantiles.last, traces.max())
    }

    /// Per-frame GPU time on a large scene with a crop and both thresholds on, against
    /// none. Prints the medians; asserts only that filtering does not cost more than
    /// drawing everything.
    func testFilteredFrameCostOnALargeScene() async throws {
        let count = Int(ProcessInfo.processInfo.environment["EASYSPLAT_FILTER_BENCH_COUNT"] ?? "") ?? 0
        try XCTSkipIf(count <= 0, "EASYSPLAT_FILTER_BENCH_COUNT is not set")
        let harness = try Harness()
        let renderer = try harness.makeRenderer()
        // Finer than the overlap fixture, so the frame is not bound by overdraw alone.
        let points = Harness.cloud(count: count).map { point -> SplatScenePoint in
            var point = point
            point.scale += SIMD3<Float>(repeating: log(0.15))
            return point
        }
        try renderer.readScene(shouldCancel: { false }) { delegate, _ in
            delegate.didStartReading(withPointCount: UInt32(points.count))
            for start in stride(from: 0, to: points.count, by: 1 << 16) {
                delegate.didRead(points: Array(points[start..<min(start + (1 << 16), points.count)]))
            }
            delegate.didFinishReading()
        }
        let source = renderer.selectionSource()
        XCTAssertEqual(source.splatCount, count)
        let quantiles = try await source.covarianceTraceQuantiles(at: [0.95])
        let cleaned = SplatFilter(
            cropBox: SplatFilter.CropBox(
                center: .zero,
                halfExtents: SIMD3(0.5, 0.6, 0.5),
                shape: .cylinder,
                edgeSoftness: 0.15,
                footprintSigmas: 1
            ),
            minimumOpacity: 0.15,
            maximumCovarianceTrace: quantiles[0]
        )
        // Every splat evaluated and kept: the filter's own cost.
        let passing = SplatFilter(
            cropBox: SplatFilter.CropBox(
                center: .zero, halfExtents: SIMD3(repeating: 100), shape: .cylinder, edgeSoftness: 0.15, footprintSigmas: 1
            ),
            minimumOpacity: 1e-6,
            maximumCovarianceTrace: 1e6
        )
        let camera = Harness.camera(eye: SIMD3(0, 0.4, 2.4), target: .zero, size: SIMD2(1600, 1000))
        try harness.sort(renderer, for: camera)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: camera.screenSize.x, height: camera.screenSize.y, mipmapped: false
        )
        descriptor.storageMode = .private
        descriptor.usage = [.renderTarget]
        let texture = try XCTUnwrap(harness.device.makeTexture(descriptor: descriptor))
        var times: [String: [Double]] = [:]
        for _ in 0..<12 {
            for (label, filter) in [("off", SplatFilter.none), ("on", cleaned), ("passing", passing)] {
                renderer.filter = filter
                let commandBuffer = try XCTUnwrap(harness.queue.makeCommandBuffer())
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                let encoder = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
                renderer.render(viewportCameras: [camera], to: encoder)
                encoder.endEncoding()
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                times[label, default: []].append(commandBuffer.gpuEndTime - commandBuffer.gpuStartTime)
            }
        }
        let start = CACurrentMediaTime()
        let kept = try await source.survivorCount(for: cleaned)
        let countSeconds = CACurrentMediaTime() - start
        func median(_ values: [Double]) -> Double { values.dropFirst(2).sorted()[(values.count - 2) / 2] }
        let off = median(times["off"]!)
        let on = median(times["on"]!)
        let passingTime = median(times["passing"]!)
        print(String(format: "filter bench %d splats: frame %.2f ms off, %.2f ms on, %.2f ms filtering but keeping all; count %.1f ms (%d kept)",
                     count, off * 1000, on * 1000, passingTime * 1000, countSeconds * 1000, kept))
        XCTAssertLessThan(on, off * 1.25)
    }

    func testSelectionHonoursCancellation() async throws {
        let harness = try Harness()
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: Harness.cloud(count: 100))
        let source = renderer.selectionSource()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await source.survivorCount(for: .none)
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled selection must not complete")
        } catch is CancellationError {
        }
    }

    // MARK: crop shapes and soft edges

    /// Splats along a line out of a rotated, anisotropic ellipsoid, drawn as 1-pixel
    /// points whose alpha is exactly the crop's alpha scale.
    func testSoftEdgeFadesMonotonicallyAndMatchesTheCPU() throws {
        let harness = try Harness()
        let size = SIMD2(96, 64)
        let depth: Float = 5
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let projection = camera.projectionMatrix
        let row = 32
        let points = (0..<size.x).map { column -> SplatScenePoint in
            let ndc = SIMD2<Float>(
                (Float(column) + 0.5) / Float(size.x) * 2 - 1,
                1 - (Float(row) + 0.5) / Float(size.y) * 2
            )
            return Harness.point(
                at: SIMD3(ndc.x * depth / projection[0][0], ndc.y * depth / projection[1][1], -depth),
                logScale: log(0.01),
                color: (255, 255, 255),
                opacityLogit: 6
            )
        }
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: points)
        renderer.renderMode = .points
        renderer.pointSize = 1
        let leftmost = points[0].position.x
        let box = SplatFilter.CropBox(
            center: SIMD3(leftmost, 0, -depth),
            halfExtents: SIMD3(0.9, 0.5, 0.3),
            rotation: simd_quatf(angle: 0.6, axis: SIMD3(0, 0, 1)),
            shape: .ellipsoid,
            edgeSoftness: 0.6
        )
        renderer.filter = SplatFilter(cropBox: box)
        let frame = try harness.render(renderer, camera: camera)
        let resolved = ResolvedSplatFilter(renderer.filter)

        var previous = 256
        var sawCore = false, sawBand = false, sawOutside = false
        for (column, point) in points.enumerated() {
            let alpha = Int(Harness.pixel(frame, x: column, y: row, width: size.x).a)
            let local = resolved.cropRotation * (point.position - resolved.cropCenter)
            let expected = resolved.cropAlphaScale(local)
            XCTAssertEqual(Double(alpha), Double(expected) * 255, accuracy: 1.5, "column \(column)")
            XCTAssertLessThanOrEqual(alpha, previous, "alpha must not rise moving out, column \(column)")
            previous = alpha
            switch resolved.cropPlacement(local) {
            case .inside: sawCore = true; XCTAssertEqual(alpha, 255)
            case .band: sawBand = true
            case .outside: sawOutside = true; XCTAssertEqual(alpha, 0)
            }
        }
        XCTAssertTrue(sawCore && sawBand && sawOutside, "the line must cross the core, the band, and beyond")
    }

    /// One splat per pixel, as in the selection test, against every shape with and
    /// without a soft edge.
    func testShapesAndSelectionExtentsMatchWhatTheShaderDraws() async throws {
        let harness = try Harness()
        let size = SIMD2(64, 48)
        let depth: Float = 5
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let projection = camera.projectionMatrix
        var points: [SplatScenePoint] = []
        for row in 0..<size.y {
            for column in 0..<size.x {
                let ndc = SIMD2<Float>(
                    (Float(column) + 0.5) / Float(size.x) * 2 - 1,
                    1 - (Float(row) + 0.5) / Float(size.y) * 2
                )
                // Depth varies across the grid so the regions are cut in 3D, not in a plane.
                let z = -depth + 0.8 * sin(Float(column) * 0.21) * cos(Float(row) * 0.17)
                points.append(Harness.point(
                    at: SIMD3(ndc.x * -z / projection[0][0], ndc.y * -z / projection[1][1], z),
                    logScale: log(0.01),
                    color: (255, 255, 255),
                    opacityLogit: 6
                ))
            }
        }
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: points)
        renderer.renderMode = .points
        renderer.pointSize = 1
        let source = renderer.selectionSource()
        let rotation = simd_quatf(angle: 0.7, axis: simd_normalize(SIMD3<Float>(0.3, 0.2, 1)))

        for shape in SplatFilter.CropBox.Shape.allCases {
            for softness: Float in [0, 0.35] {
                let filter = SplatFilter(cropBox: .init(
                    center: SIMD3(0.2, -0.1, -depth),
                    halfExtents: SIMD3(1.1, 0.45, 0.6),
                    rotation: rotation,
                    shape: shape,
                    edgeSoftness: softness
                ))
                renderer.filter = filter
                let frame = try harness.render(renderer, camera: camera)
                let visible = try await source.survivors(for: filter)
                let core = try await source.survivors(for: filter, cropExtent: .core)
                let resolved = ResolvedSplatFilter(filter)
                let label = "\(shape) softness \(softness)"
                XCTAssertGreaterThan(core.count, 40, label)
                XCTAssertLessThan(visible.count, points.count, label)
                if softness == 0 {
                    XCTAssertEqual(core, visible, label)
                } else {
                    XCTAssertGreaterThan(visible.count, core.count, label)
                }
                for index in 0..<points.count {
                    let alpha = Harness.pixel(frame, x: index % size.x, y: index / size.x, width: size.x).a
                    let local = resolved.cropRotation * (points[index].position - resolved.cropCenter)
                    let expected = resolved.cropAlphaScale(local)
                    if core.contains(index) {
                        XCTAssertEqual(alpha, 255, "\(label) row \(index)")
                    }
                    if alpha > 0 {
                        XCTAssertTrue(visible.contains(index), "\(label) row \(index) drawn but not selected")
                    }
                    // Within a rounding step of zero the shader may draw nothing.
                    if visible.contains(index), expected >= 0.02 {
                        XCTAssertGreaterThan(alpha, 0, "\(label) row \(index) selected but not drawn")
                    }
                    XCTAssertEqual(Double(alpha), Double(expected) * 255, accuracy: 1.5, "\(label) row \(index)")
                }
                if shape == .box, softness == 0 {
                    // The hard box keeps its original rule exactly.
                    let corner = resolved.cropHalfExtents
                    XCTAssertEqual(resolved.cropPlacement(corner), .inside)
                    XCTAssertEqual(resolved.cropPlacement(corner * 1.0001), .outside)
                }
            }
        }
    }

    func testCylinderKeepsItsAxisAndEllipsoidRoundsItsCorners() {
        let halfExtents = SIMD3<Float>(2, 1, 0.5)
        func placement(_ shape: SplatFilter.CropBox.Shape, _ local: SIMD3<Float>) -> ResolvedSplatFilter.CropPlacement {
            ResolvedSplatFilter(SplatFilter(cropBox: .init(
                center: .zero, halfExtents: halfExtents, shape: shape, edgeSoftness: 0.1
            ))).cropPlacement(local)
        }
        // Near a box corner: the box keeps it, the cylinder keeps it along its axis but
        // not across, the ellipsoid drops it.
        let nearTopCorner = SIMD3<Float>(0, 0.99, 0.49)
        XCTAssertEqual(placement(.box, nearTopCorner), .inside)
        XCTAssertEqual(placement(.cylinder, nearTopCorner), .inside)
        XCTAssertEqual(placement(.ellipsoid, nearTopCorner), .outside)
        let nearRimCorner = SIMD3<Float>(1.5, 0, 0.45)
        XCTAssertEqual(placement(.box, nearRimCorner), .inside)
        XCTAssertNotEqual(placement(.cylinder, nearRimCorner), .inside)
        // Along each axis all three agree, and the band sits just past the surface.
        for shape in SplatFilter.CropBox.Shape.allCases {
            for axis in 0..<3 {
                var direction = SIMD3<Float>.zero
                direction[axis] = halfExtents[axis]
                XCTAssertEqual(placement(shape, direction * 0.99), .inside, "\(shape) \(axis)")
                XCTAssertEqual(placement(shape, direction * 1.05), .band, "\(shape) \(axis)")
                XCTAssertEqual(placement(shape, direction * 1.11), .outside, "\(shape) \(axis)")
            }
        }
    }

    func testSoftCropKeepsItsCoreAndDropsBeyondItsBandInEveryMode() throws {
        let harness = try Harness()
        let size = SIMD2(160, 64)
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let inside = SIMD3<Float>(-1.2, 0, -4)
        let band = SIMD3<Float>(0, 0, -4)
        let beyond = SIMD3<Float>(1.2, 0, -4)
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: [inside, band, beyond].map {
            Harness.point(at: $0, logScale: log(0.05), color: (255, 255, 255), opacityLogit: 6)
        })
        try harness.sort(renderer, for: camera)
        // A cylinder along X through `inside`: `band` lies a quarter of its half length
        // past its end, `beyond` well past the band.
        let box = SplatFilter.CropBox(
            center: inside,
            halfExtents: SIMD3(0.4, 0.96, 0.4),
            rotation: simd_quatf(angle: -.pi / 2, axis: SIMD3(0, 0, 1)),
            shape: .cylinder,
            edgeSoftness: 0.5
        )
        let resolved = ResolvedSplatFilter(SplatFilter(cropBox: box))
        XCTAssertEqual(resolved.cropPlacement(resolved.cropRotation * (band - inside)), .band)
        XCTAssertEqual(resolved.cropPlacement(resolved.cropRotation * (beyond - inside)), .outside)

        for mode in SplatRenderMode.allCases {
            renderer.renderMode = mode
            renderer.depthNear = 1
            renderer.depthFar = 8
            renderer.filter = .none
            let plain = try harness.render(renderer, camera: camera)
            renderer.filter = SplatFilter(cropBox: box)
            let frame = try harness.render(renderer, camera: camera)
            func alpha(_ frame: [UInt8], _ position: SIMD3<Float>) -> UInt8 {
                let pixel = Harness.projectedPixel(position, camera: camera)
                return Harness.pixel(frame, x: pixel.x, y: pixel.y, width: size.x).a
            }
            XCTAssertEqual(alpha(frame, inside), alpha(plain, inside), "\(mode)")
            XCTAssertGreaterThan(alpha(frame, band), 0, "\(mode)")
            XCTAssertLessThan(alpha(frame, band), alpha(plain, band), "\(mode)")
            XCTAssertEqual(alpha(frame, beyond), 0, "\(mode)")
        }
    }

    /// A long splat near a cylinder's side is judged by how far it reaches across
    /// the side: lying along the edge it stays, pointing out through it it goes.
    func testFootprintIsJudgedAlongTheSurfaceNormal() {
        let resolved = ResolvedSplatFilter(SplatFilter(cropBox: .init(
            center: .zero, halfExtents: SIMD3(1, 1, 1), shape: .cylinder, edgeSoftness: 0.1, footprintSigmas: 3
        )))
        let near = SIMD3<Float>(0.8, 0, 0)
        // Variance 0.01 along one axis, almost none across it.
        let tangent = ResolvedSplatFilter.SplatCovariance(a: SIMD3(1e-6, 0, 0), b: SIMD3(1e-6, 0, 0.01))
        let radial = ResolvedSplatFilter.SplatCovariance(a: SIMD3(0.01, 0, 0), b: SIMD3(1e-6, 0, 1e-6))
        XCTAssertEqual(resolved.cropPlacement(near, covariance: tangent), .inside)
        XCTAssertEqual(resolved.cropPlacement(near, covariance: radial), .outside)
        XCTAssertEqual(resolved.cropPlacement(near), .inside)
        // Pointing up, the cap judges it; the side does not.
        let upright = ResolvedSplatFilter.SplatCovariance(a: SIMD3(1e-6, 0, 0), b: SIMD3(0.01, 0, 1e-6))
        XCTAssertEqual(resolved.cropPlacement(near, covariance: upright), .inside)
        XCTAssertEqual(resolved.cropPlacement(SIMD3(0, 0.8, 0), covariance: upright), .outside)
    }

    /// A large splat just inside the edge is judged by its reach and fades; a small
    /// one at the same distance is untouched, and the CPU agrees with what is drawn.
    func testFootprintFadesLargeSplatsNearTheEdge() async throws {
        let harness = try Harness()
        let size = SIMD2(128, 64)
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let small = SIMD3<Float>(-0.6, 0, -4)
        let large = SIMD3<Float>(0.6, 0, -4)
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: [
            Harness.point(at: small, logScale: log(0.01), color: (255, 255, 255), opacityLogit: 6),
            Harness.point(at: large, logScale: log(0.15), color: (255, 255, 255), opacityLogit: 6),
        ])
        renderer.renderMode = .points
        renderer.pointSize = 3
        // Both sit at 0.9 of the radius of a sphere around their own centre line.
        func filter(footprint: Float) -> SplatFilter {
            SplatFilter(cropBox: .init(
                center: SIMD3(0, 0, -4), halfExtents: SIMD3(repeating: 0.6 / 0.9),
                shape: .ellipsoid, edgeSoftness: 0.5, footprintSigmas: footprint
            ))
        }
        func alpha(_ frame: [UInt8], _ position: SIMD3<Float>) -> UInt8 {
            let pixel = Harness.projectedPixel(position, camera: camera)
            return Harness.pixel(frame, x: pixel.x, y: pixel.y, width: size.x).a
        }
        renderer.filter = filter(footprint: 0)
        let centres = try harness.render(renderer, camera: camera)
        XCTAssertEqual(alpha(centres, small), 255)
        XCTAssertEqual(alpha(centres, large), 255)

        renderer.filter = filter(footprint: 2)
        let reach = try harness.render(renderer, camera: camera)
        XCTAssertEqual(alpha(reach, small), 255)
        XCTAssertGreaterThan(alpha(reach, large), 0)
        XCTAssertLessThan(alpha(reach, large), 200)
        let source = renderer.selectionSource()
        let core = try await source.survivors(for: renderer.filter, cropExtent: .core)
        let visible = try await source.survivors(for: renderer.filter)
        XCTAssertEqual(core.sortedIndices(), [0])
        XCTAssertEqual(visible.sortedIndices(), [0, 1])

        renderer.filter = filter(footprint: 6)
        XCTAssertEqual(alpha(try harness.render(renderer, camera: camera), large), 0)
        let gone = try await source.survivors(for: renderer.filter)
        XCTAssertEqual(gone.sortedIndices(), [0])
    }

    func testDisabledSoftCropDrawsExactlyTheUnfilteredFrame() throws {
        let harness = try Harness()
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: Harness.cloud(count: 400))
        let camera = Harness.camera(eye: SIMD3(0.4, 0.3, 3.2), target: .zero, size: SIMD2(128, 96))
        try harness.sort(renderer, for: camera)
        let plain = try harness.render(renderer, camera: camera)
        renderer.filter = SplatFilter(cropBox: .init(
            isEnabled: false,
            center: .zero,
            halfExtents: SIMD3(repeating: 0.2),
            shape: .ellipsoid,
            edgeSoftness: 0.3
        ))
        assertSameFrame(try harness.render(renderer, camera: camera), plain, "a disabled crop must change nothing")
        // A region holding the whole scene with its band changes nothing either.
        renderer.filter = SplatFilter(cropBox: .init(
            center: .zero,
            halfExtents: SIMD3(repeating: 10),
            shape: .cylinder,
            edgeSoftness: 0.3
        ))
        assertSameFrame(try harness.render(renderer, camera: camera), plain, "an enclosing crop must change nothing")
    }

    func testAnalyticSelectionKeepsDegenerateNeedlesThatCanCrossTheCrop() {
        let rotation = simd_quatf(angle: .pi / 4, axis: SIMD3(0, 0, 1))
        let normal = rotation.act(SIMD3(1, 0, 0))
        let tangent = rotation.act(SIMD3(0, 1, 0))
        let position = normal * 1.2

        func needle(along axis: SIMD3<Float>) -> SplatRenderer.Splat {
            // The rank-one covariance has sigma 0.1 on axis and zero across it.
            let v = axis * 0.1
            return SplatRenderer.Splat(
                position: MTLPackedFloat3Make(position.x, position.y, position.z),
                color: .init(r: 1, g: 1, b: 1, a: 1),
                covA: MTLPackedFloat3Make(v.x * v.x, v.x * v.y, v.x * v.z),
                covB: MTLPackedFloat3Make(v.y * v.y, v.y * v.z, v.z * v.z)
            )
        }

        for shape in SplatFilter.CropBox.Shape.allCases {
            var crop = SplatFilter.CropBox(
                center: .zero, halfExtents: SIMD3(repeating: 1), rotation: rotation,
                outsideAlphaScale: 0.08, shape: shape, analyticClipping: true
            )
            let sharp = ResolvedSplatFilter(SplatFilter(cropBox: crop))
            XCTAssertTrue(sharp.keeps(needle(along: normal)), "\(shape)")
            XCTAssertTrue(sharp.keeps(needle(along: normal), extent: .core), "\(shape)")
            XCTAssertFalse(sharp.keeps(needle(along: tangent)), "\(shape)")
            crop.analyticClipping = false
            let legacy = ResolvedSplatFilter(SplatFilter(cropBox: crop))
            XCTAssertFalse(legacy.keeps(needle(along: normal)), "\(shape)")
        }
    }

    func testAnalyticCropCutsStraddlingSplatsAtTheProjectedShape() throws {
        let harness = try Harness()
        let renderer = try harness.makeRenderer()
        try harness.load(renderer, points: [Self.cropStraddler])
        let size = SIMD2(161, 121)
        let camera = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        let plain = try harness.render(renderer, camera: camera)
        let extents = SIMD3<Float>(0.72, 0.48, 0.36)
        let focal = Float(size.y) * camera.projectionMatrix[1][1] / 2

        // All three crops share the same bounding box. Minimize the radial distance
        // along the pixel ray to check their different silhouettes independently.
        func silhouetteDistance(
            x: Int,
            y: Int,
            shape: SplatFilter.CropBox.Shape
        ) -> Float {
            let ray = SIMD2(Float(x - size.x / 2), Float(y - size.y / 2)) / focal
            let qx = ray.x / extents.x
            let qy = ray.y / extents.y
            if shape == .box {
                return (4 - extents.z) * max(abs(qx), abs(qy))
            }
            let zWeight = 1 / (extents.z * extents.z)
            let radialWeight = qx * qx + (shape == .ellipsoid ? qy * qy : 0)
            var distance = 4 * zWeight / (radialWeight + zWeight)
            if shape == .cylinder {
                distance = min(distance, 1 / abs(qy))
            }
            let dz = (distance - 4) / extents.z
            return sqrt(radialWeight * distance * distance + dz * dz)
        }

        for shape in SplatFilter.CropBox.Shape.allCases {
            var crop = SplatFilter.CropBox(
                center: SIMD3(0, 0, -4), halfExtents: extents,
                shape: shape, analyticClipping: true
            )
            renderer.filter = SplatFilter(cropBox: crop)
            let clipped = try harness.render(renderer, camera: camera)
            crop.outsideAlphaScale = 0.08
            renderer.filter = SplatFilter(cropBox: crop)
            let ghosted = try harness.render(renderer, camera: camera)

            let interior = Harness.pixel(clipped, x: 94, y: 60, width: size.x).a
            let uncutInterior = Harness.pixel(plain, x: 94, y: 60, width: size.x).a
            let ghostInterior = Harness.pixel(ghosted, x: 94, y: 60, width: size.x).a
            XCTAssertGreaterThan(interior, 60, "\(shape)")
            XCTAssertLessThan(interior, uncutInterior, "\(shape)")
            XCTAssertEqual(
                Double(ghostInterior),
                Double(interior) + (Double(uncutInterior) - Double(interior)) * 0.08,
                accuracy: 1,
                "\(shape)"
            )
            let nearCorner = Harness.pixel(clipped, x: 96, y: 50, width: size.x).a
            if shape == .ellipsoid {
                XCTAssertEqual(nearCorner, 0)
            } else {
                XCTAssertGreaterThan(nearCorner, 0, "\(shape)")
            }
            let nearEastFace = Harness.pixel(clipped, x: 100, y: 60, width: size.x).a
            if shape == .box {
                XCTAssertGreaterThan(nearEastFace, 0)
            } else {
                XCTAssertEqual(nearEastFace, 0, "\(shape)")
            }

            var coveredOutside = 0
            var visibleOutside = 0
            var wrongGhostAlpha = 0
            for y in 0..<size.y {
                for x in 0..<size.x where silhouetteDistance(x: x, y: y, shape: shape) > 1 {
                    let uncut = Harness.pixel(plain, x: x, y: y, width: size.x).a
                    if uncut > 0 { coveredOutside += 1 }
                    if Harness.pixel(clipped, x: x, y: y, width: size.x).a > 0 { visibleOutside += 1 }
                    let ghost = Harness.pixel(ghosted, x: x, y: y, width: size.x).a
                    if abs(Double(ghost) - Double(uncut) * 0.08) > 1 { wrongGhostAlpha += 1 }
                }
            }
            XCTAssertGreaterThan(coveredOutside, 100, "\(shape)")
            XCTAssertEqual(visibleOutside, 0, "\(shape)")
            XCTAssertEqual(wrongGhostAlpha, 0, "\(shape)")

            crop.halfExtents = SIMD3(repeating: 10)
            crop.outsideAlphaScale = 0
            renderer.filter = SplatFilter(cropBox: crop)
            assertSameFrame(try harness.render(renderer, camera: camera), plain, "enclosed \(shape)")
        }

        renderer.filter = SplatFilter(cropBox: .init(
            center: SIMD3(0, 0, -4), halfExtents: extents, analyticClipping: true
        ))
        renderer.renderMode = .ellipsoids
        let ellipsoids = try harness.render(renderer, camera: camera)
        XCTAssertGreaterThan(Harness.pixel(ellipsoids, x: 94, y: 60, width: size.x).a, 0)
        XCTAssertEqual(Harness.pixel(ellipsoids, x: 105, y: 60, width: size.x).a, 0)

        renderer.renderMode = .points
        XCTAssertEqual(Harness.litPixelCount(try harness.render(renderer, camera: camera)), 0)
    }

    func testAnalyticCropClipsThePixelFilterBeyondAnEnclosedSplat() throws {
        let harness = try Harness()
        let renderer = try harness.makeRenderer()
        let size = SIMD2(161, 121)
        let center = SIMD3<Float>(0, 0, -4)
        let camera = Harness.camera(eye: .zero, target: center, size: size)
        try harness.load(renderer, points: [
            Harness.point(at: center, logScale: log(0.0002), color: (230, 150, 80), opacityLogit: 6)
        ])

        // The full three-sigma splat fits inside the box. The low-pass filter
        // still covers the next pixel, whose ray misses even the front face.
        let crop = SplatFilter(cropBox: .init(
            center: center, halfExtents: SIMD3(0.012, 0.2, 0.2), analyticClipping: true
        ))
        for mode in [SplatRenderMode.splat, .albedo, .depth] {
            renderer.renderMode = mode
            renderer.filter = .none
            let plain = try harness.render(renderer, camera: camera)
            renderer.filter = crop
            let clipped = try harness.render(renderer, camera: camera)

            let uncutCenter = Harness.pixel(plain, x: 80, y: 60, width: size.x).a
            XCTAssertGreaterThan(uncutCenter, 240, "\(mode)")
            XCTAssertEqual(Harness.pixel(clipped, x: 80, y: 60, width: size.x).a, uncutCenter, "\(mode)")
            XCTAssertGreaterThan(Harness.pixel(plain, x: 81, y: 60, width: size.x).a, 0, "\(mode)")
            XCTAssertEqual(Harness.pixel(clipped, x: 81, y: 60, width: size.x).a, 0, "\(mode)")
        }
    }

    func testAnalyticCropUsesEachAmplifiedCameraAndSupportsLetterboxing() throws {
        let harness = try Harness()
        let size = SIMD2(97, 73)
        let left = Harness.camera(eye: .zero, target: SIMD3(0, 0, -1), size: size)
        var right = Harness.camera(eye: SIMD3(0.45, 0.2, 0), target: SIMD3(0.4, 0.2, -1), size: size)
        right.projectionMatrix.columns.2.x = 0.12
        right.projectionMatrix.columns.2.y = -0.08
        var reverseZ = right
        reverseZ.projectionMatrix.columns.2.z = 0
        reverseZ.projectionMatrix.columns.3.z = 0.1

        let crop = SplatFilter(cropBox: .init(
            center: SIMD3(0, 0, -4), halfExtents: SIMD3(0.72, 0.48, 0.36),
            rotation: simd_quatf(angle: 0.35, axis: SIMD3(0, 0, 1)),
            shape: .ellipsoid, analyticClipping: true
        ))
        let mono = try harness.makeRenderer()
        try harness.load(mono, points: [Self.cropStraddler])
        mono.filter = crop
        let leftFrame = try harness.render(mono, camera: left)
        let rightFrame = try harness.render(mono, camera: right)
        let reverseFrame = try harness.render(mono, camera: reverseZ)
        XCTAssertGreaterThan(Harness.litPixelCount(leftFrame), 50)
        XCTAssertGreaterThan(Harness.worstDifference(leftFrame, rightFrame), 0.1)
        XCTAssertLessThanOrEqual(Harness.worstDifference(reverseFrame, rightFrame), 1.0 / 255)

        let targetSize = SIMD2(230, 120)
        let origins = [SIMD2(8, 13), SIMD2(122, 28)]
        func subframe(_ frame: [UInt8], origin: SIMD2<Int>) -> [UInt8] {
            (0..<size.y).flatMap { row in
                let start = ((row + origin.y) * targetSize.x + origin.x) * 4
                return frame[start..<(start + size.x * 4)]
            }
        }
        let letterbox = try harness.render(mono, cameras: [left], targetSize: targetSize, origins: [origins[0]])
        assertSameFrame(subframe(letterbox, origin: origins[0]), leftFrame, "offset viewport")
        XCTAssertEqual(Harness.litPixelCount(letterbox), Harness.litPixelCount(leftFrame))

        guard harness.device.supportsVertexAmplificationCount(2) else { return }
        let stereo = try harness.makeRenderer(maxViewCount: 2)
        try harness.load(stereo, points: [Self.cropStraddler])
        stereo.filter = crop
        let amplified = try harness.render(stereo, cameras: [left, reverseZ], targetSize: targetSize, origins: origins)
        assertSameFrame(subframe(amplified, origin: origins[0]), leftFrame, "left eye")
        assertSameFrame(subframe(amplified, origin: origins[1]), reverseFrame, "right eye")
    }

    private static var cropStraddler: SplatScenePoint {
        var point = Harness.point(at: SIMD3(0.95, 0, -4), logScale: 0, color: (230, 150, 80), opacityLogit: 6)
        point.scale = SIMD3(log(0.65), log(0.32), log(0.24))
        return point
    }

    // MARK: harness

    private func assertSameFrame(
        _ actual: [UInt8],
        _ expected: [UInt8],
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard actual.count == expected.count else {
            return XCTFail("\(message): frame sizes differ", file: file, line: line)
        }
        let differing = zip(actual, expected).filter { $0 != $1 }.count
        XCTAssertEqual(differing, 0, "\(message): \(differing) bytes differ", file: file, line: line)
    }

    private struct Pixel {
        let b: UInt8, g: UInt8, r: UInt8, a: UInt8
        var luminance: Double { 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b) }
    }

    private struct Harness {
        let device: MTLDevice
        let queue: MTLCommandQueue

        init() throws {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw XCTSkip("Metal is unavailable")
            }
            guard let queue = device.makeCommandQueue() else {
                throw XCTSkip("Metal could not create a command queue")
            }
            self.device = device
            self.queue = queue
        }

        func makeRenderer(maxViewCount: Int = 1) throws -> SplatRenderer {
            try SplatRenderer(
                device: device,
                colorFormat: .bgra8Unorm,
                depthFormat: .invalid,
                stencilFormat: .invalid,
                sampleCount: 1,
                maxViewCount: maxViewCount,
                maxSimultaneousRenders: 3,
                maximumSplatCount: nil,
                sortOrdering: .cameraForwardDepth
            )
        }

        func pipeline(library: MTLLibrary) throws -> MTLRenderPipelineState {
            try SplatRenderer.buildRenderPipelineWithDevice(
                device: device,
                library: library,
                fragmentFunctionName: "splatFragmentShader",
                colorFormat: .bgra8Unorm,
                depthFormat: .invalid,
                stencilFormat: .invalid,
                sampleCount: 1,
                maxViewCount: 1
            )
        }

        func load(_ renderer: SplatRenderer, points: [SplatScenePoint]) throws {
            for point in points {
                try renderer.add(point)
            }
        }

        /// Publishes the order for `camera` through the interactive path and waits for it.
        func sort(_ renderer: SplatRenderer, for camera: SplatRenderer.CameraDescriptor) throws {
            let done = DispatchSemaphore(value: 0)
            renderer.onSortComplete = { _ in done.signal() }
            defer { renderer.onSortComplete = nil }
            renderer.willRender(viewportCameras: [camera])
            XCTAssertEqual(done.wait(timeout: .now() + 60), .success, "sort did not finish")
        }

        func render(_ renderer: SplatRenderer, camera: SplatRenderer.CameraDescriptor) throws -> [UInt8] {
            try render(renderer, cameras: [camera], targetSize: camera.screenSize)
        }

        func render(
            _ renderer: SplatRenderer,
            cameras: [SplatRenderer.CameraDescriptor],
            targetSize: SIMD2<Int>,
            origins: [SIMD2<Int>]? = nil
        ) throws -> [UInt8] {
            let width = targetSize.x
            let height = targetSize.y
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            descriptor.storageMode = .shared
            descriptor.usage = [.renderTarget]
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            let encoder = try XCTUnwrap(commandBuffer.makeRenderCommandEncoder(descriptor: pass))
            if let origins {
                encoder.setViewports(zip(cameras, origins).map { camera, origin in
                    MTLViewport(
                        originX: Double(origin.x), originY: Double(origin.y),
                        width: Double(camera.screenSize.x), height: Double(camera.screenSize.y), znear: 0, zfar: 1
                    )
                })
            }
            if cameras.count > 1 {
                let mappings = cameras.indices.map {
                    MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32($0), renderTargetArrayIndexOffset: 0)
                }
                mappings.withUnsafeBufferPointer { encoder.setVertexAmplificationCount(cameras.count, viewMappings: $0.baseAddress) }
            }
            renderer.render(viewportCameras: cameras, to: encoder)
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            XCTAssertNil(commandBuffer.error)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            texture.getBytes(
                &pixels,
                bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
            return pixels
        }

        static func pixel(_ frame: [UInt8], x: Int, y: Int, width: Int) -> Pixel {
            let offset = (y * width + x) * 4
            return Pixel(b: frame[offset], g: frame[offset + 1], r: frame[offset + 2], a: frame[offset + 3])
        }

        static func litPixelCount(_ frame: [UInt8]) -> Int {
            stride(from: 3, to: frame.count, by: 4).reduce(0) { $0 + (frame[$1] > 0 ? 1 : 0) }
        }

        static func worstDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
            zip(a, b).reduce(0.0) { max($0, abs(Double($1.0) - Double($1.1)) / 255.0) }
        }

        static func camera(
            eye: SIMD3<Float>,
            target: SIMD3<Float>,
            size: SIMD2<Int>
        ) -> SplatRenderer.CameraDescriptor {
            let forward = simd_normalize(target - eye)
            let right = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
            let up = simd_cross(right, forward)
            let view = simd_float4x4(columns: (
                SIMD4<Float>(right.x, up.x, -forward.x, 0),
                SIMD4<Float>(right.y, up.y, -forward.y, 0),
                SIMD4<Float>(right.z, up.z, -forward.z, 0),
                SIMD4<Float>(-simd_dot(right, eye), -simd_dot(up, eye), simd_dot(forward, eye), 1)
            ))
            let scaleY = 1 / tan(Float(60) * .pi / 360)
            let aspect = Float(size.x) / Float(size.y)
            let near: Float = 0.1
            let far: Float = 100
            let projection = simd_float4x4(columns: (
                SIMD4<Float>(scaleY / aspect, 0, 0, 0),
                SIMD4<Float>(0, scaleY, 0, 0),
                SIMD4<Float>(0, 0, far / (near - far), -1),
                SIMD4<Float>(0, 0, far * near / (near - far), 0)
            ))
            return SplatRenderer.CameraDescriptor(projectionMatrix: projection, viewMatrix: view, screenSize: size)
        }

        static func projectedPixel(
            _ position: SIMD3<Float>,
            camera: SplatRenderer.CameraDescriptor
        ) -> (x: Int, y: Int) {
            let clip = camera.projectionMatrix * camera.viewMatrix * SIMD4<Float>(position, 1)
            let ndc = SIMD2<Float>(clip.x, clip.y) / clip.w
            return (Int((ndc.x + 1) / 2 * Float(camera.screenSize.x)),
                    Int((1 - ndc.y) / 2 * Float(camera.screenSize.y)))
        }

        /// Screen-space sigma of an isotropic splat on the optical axis, low-pass included.
        static func projectedSigma(scale: Float, depth: Float, camera: SplatRenderer.CameraDescriptor) -> Float {
            let focal = Float(camera.screenSize.x) * camera.projectionMatrix[0][0] / 2
            let sigma = focal * scale / depth
            return sqrt(sigma * sigma + 0.3)
        }

        static func point(
            at position: SIMD3<Float>,
            logScale: Float,
            color: (UInt8, UInt8, UInt8),
            opacityLogit: Float
        ) -> SplatScenePoint {
            SplatScenePoint(
                position: position,
                normal: .zero,
                color: .linearUInt8(color.0, color.1, color.2),
                opacity: opacityLogit,
                scale: SIMD3<Float>(repeating: logScale),
                rotation: simd_quatf(real: 1, imag: .zero)
            )
        }

        private static func generator(seed: UInt64) -> () -> Float {
            var state = seed
            return {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Float((state >> 40) & 0xFF_FFFF) / Float(0xFF_FFFF)
            }
        }

        /// Overlapping, anisotropic SH0 splats around the origin.
        static func cloud(count: Int) -> [SplatScenePoint] {
            let uniform = generator(seed: 0x9E37_79B9_7F4A_7C15)
            return (0..<count).map { _ in
                SplatScenePoint(
                    position: SIMD3(uniform() - 0.5, uniform() - 0.5, uniform() - 0.5) * 1.6,
                    normal: .zero,
                    color: .linearUInt8(UInt8(uniform() * 255), UInt8(uniform() * 255), UInt8(uniform() * 255)),
                    opacity: -1.5 + 4 * uniform(),
                    scale: SIMD3(log(0.02 + 0.08 * uniform()), log(0.02 + 0.08 * uniform()), log(0.01 + 0.03 * uniform())),
                    rotation: simd_quatf(angle: 6 * uniform(), axis: simd_normalize(SIMD3(uniform(), uniform(), uniform()) + 0.1))
                )
            }
        }

        /// SH3 splats whose higher-order terms swing colour strongly with view direction.
        static func directionalCloud(count: Int) -> [SplatScenePoint] {
            let uniform = generator(seed: 0xD1B5_4A32_D192_ED03)
            return cloud(count: count).map { point in
                var point = point
                point.color = .sphericalHarmonic(
                    (uniform() - 0.5) * 3,
                    (uniform() - 0.5) * 3,
                    (uniform() - 0.5) * 3,
                    (0..<45).map { _ in (uniform() - 0.5) * 2.4 }
                )
                return point
            }
        }

        static func droppingHigherOrderTerms(_ point: SplatScenePoint) -> SplatScenePoint {
            guard case let .sphericalHarmonic(r, g, b, _) = point.color else { return point }
            var point = point
            point.color = .firstOrderSphericalHarmonic(r, g, b)
            return point
        }
    }

    private static var shaderSourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Shaders.metal")
    }
}
