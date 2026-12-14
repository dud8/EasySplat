import CoreGraphics
import Metal
import os
import simd

struct OverlayFrame {
    var viewProjection: simd_float4x4
    var eyeInOverlay: SIMD3<Float>
    var viewportPixels: SIMD2<Float>
    var pixelsPerPoint: Float
}

@MainActor
final class OverlayRenderer {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "EasySplat",
        category: "OverlayRenderer"
    )
    private static let segmentsPerCamera = 8
    private static let styleRingSize = Constants.maxSimultaneousRenders
    // setVertexBytes is meant for small per-draw data
    private static let inlineVertexBytesLimit = 4_096

    private struct Uniforms {
        var viewProjection: simd_float4x4
        var viewportSize: SIMD2<Float>
        var pointSize: Float
        var antialiasWidth: Float
        var rimOpacity: Float = 0
    }

    private struct Segment {
        var a: SIMD4<Float>
        var b: SIMD4<Float>
    }

    private struct CameraStyle {
        var color: SIMD4<Float>
        var params: SIMD4<Float>
    }

    private struct Point {
        var x: Float
        var y: Float
        var z: Float
        var color: UInt32
    }

    private struct ImageVertex {
        var position: SIMD4<Float>
        var uv: SIMD4<Float>
    }

    private struct Pipelines {
        let lines: MTLRenderPipelineState
        let points: MTLRenderPipelineState
        let images: MTLRenderPipelineState
        let handles: MTLRenderPipelineState
        let depthState: MTLDepthStencilState
    }

    private struct GuideHandle {
        var position: SIMD4<Float>
        var color: SIMD4<Float>
    }

    private struct PipelineKey: Hashable {
        var device: ObjectIdentifier
        var colorFormat: MTLPixelFormat
        var depthStencilFormat: MTLPixelFormat
    }

    private enum PipelineWarmth {
        case warming(Task<Pipelines?, Never>)
        case ready(Pipelines)
        case failed
    }

    private enum PipelineState {
        case unresolved
        case ready(Pipelines)
        case failed
    }

    // one compile per device and format pair, shared by every viewer
    private static var pipelineCache: [PipelineKey: PipelineWarmth] = [:]

    let device: MTLDevice
    private let colorFormat: MTLPixelFormat
    private let depthStencilFormat: MTLPixelFormat
    private let pipelineKey: PipelineKey
    private var pipelineState: PipelineState = .unresolved

    private(set) var scene: ViewerOverlayScene?
    private(set) var frusta = ContiguousArray<ViewerOverlayFrustum>()
    private(set) var bounds: ViewerSceneBounds?
    private(set) var frustumDepth: Float = 0.1
    private var defaultFrustumDepth: Float = 0.1
    private var cloudDiagonal: Float?
    private var tintsByError = false
    private var cameraIndexByID: [Int: Int] = [:]
    private var segmentBuffer: MTLBuffer?
    private var segmentCount = 0
    private var pointBuffer: MTLBuffer?
    private(set) var pointCount = 0
    private var styleBuffers: [MTLBuffer] = []
    private var dotBuffers: [MTLBuffer] = []
    private var styleBufferIndex = 0
    private var guideBuffers: [MTLBuffer?] = []
    private var guideBufferIndex = 0
    private var textures: [Int: MTLTexture] = [:]

    var options = ViewerOverlayOptions() {
        didSet {
            if options.frustumDepth != oldValue.frustumDepth {
                rebuildFrusta()
            }
        }
    }
    var hoveredCameraID: Int?
    var selectedCameraID: Int?
    var isCameraHidden: ((Int) -> Bool)?
    var onPipelinesReady: (() -> Void)?

    init(device: MTLDevice, colorFormat: MTLPixelFormat, depthStencilFormat: MTLPixelFormat) {
        self.device = device
        self.colorFormat = colorFormat
        self.depthStencilFormat = depthStencilFormat
        pipelineKey = PipelineKey(
            device: ObjectIdentifier(device),
            colorFormat: colorFormat,
            depthStencilFormat: depthStencilFormat
        )
        if let warming = Self.warming(device: device, colorFormat: colorFormat, depthStencilFormat: depthStencilFormat) {
            Task { [weak self] in
                let result = await warming.value
                guard let self else { return }
                if let ready = result {
                    self.pipelineState = .ready(ready)
                    self.onPipelinesReady?()
                } else {
                    self.pipelineState = .failed
                }
            }
        }
    }

    var cameras: [ViewerOverlayCamera] { scene?.cameras ?? [] }

    var drawsCameras: Bool { options.showsCameras && segmentCount > 0 }

    var drawsPoints: Bool { options.showsPoints && pointCount > 0 }

    var guideProvider: (@MainActor (ViewerGuideContext) -> ViewerGuide?)?

    var hasVisibleContent: Bool { drawsCameras || drawsPoints || guideProvider != nil }

    func cameraIndex(forID id: Int) -> Int? { cameraIndexByID[id] }

    func isHidden(cameraID id: Int) -> Bool {
        isCameraHidden?(id) ?? false
    }

    func isAtEye(_ camera: ViewerOverlayCamera, eye: SIMD3<Float>) -> Bool {
        eyeFade(camera, eye: eye) <= 0
    }

    private func eyeFade(_ camera: ViewerOverlayCamera, eye: SIMD3<Float>) -> Float {
        ViewerOverlayLevelOfDetail.eyeFade(distance: simd_distance(camera.position, eye), frustumDepth: frustumDepth)
    }

    /// `bounds`, when given, is `ViewerOverlayGeometry.robustBounds(of: next)` worked out by the caller.
    func setScene(_ next: ViewerOverlayScene?, bounds precomputed: ViewerSceneBounds? = nil) {
        let previous = scene
        guard previous != next else { return }
        scene = next
        let pointsChanged = previous?.points != next?.points
        if pointsChanged {
            rebuildPoints(next?.points)
        }
        let camerasChanged = previous?.cameras != next?.cameras
        guard pointsChanged || camerasChanged else { return }
        if camerasChanged {
            cameraIndexByID = [:]
            for (index, camera) in (next?.cameras ?? []).enumerated() {
                cameraIndexByID[camera.id] = index
            }
            textures = textures.filter { cameraIndexByID[$0.key] != nil }
        }
        // a tint change keeps every position, so the bounds stand
        if pointsChanged || previous?.cameras.map(\.position) != next?.cameras.map(\.position) {
            let nextBounds = precomputed ?? next.flatMap { ViewerOverlayGeometry.robustBounds(of: $0) }
            bounds = nextBounds
            defaultFrustumDepth = next.map { ViewerOverlayGeometry.defaultFrustumDepth(for: $0, bounds: nextBounds) } ?? 0.1
            cloudDiagonal = next.flatMap { ViewerOverlayGeometry.cameraCloudDiagonal($0.cameras) }
        }
        tintsByError = next?.cameras.contains { $0.reprojectionError != nil } ?? false
        rebuildFrusta()
    }

    func setImage(_ image: CGImage?, forCameraID id: Int) {
        guard let image else {
            textures[id] = nil
            return
        }
        guard cameraIndexByID[id] != nil else { return }
        textures[id] = makeTexture(from: image)
    }

    // a shared texture filled from the CPU: no loader, no blit, nothing to wait on
    private func makeTexture(from image: CGImage) -> MTLTexture? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width <= 16_384, height <= 16_384,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            Self.log.error("Frustum image upload failed for a \(image.width)x\(image.height) image")
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let pixels = context.data, let texture = device.makeTexture(descriptor: descriptor) else {
            Self.log.error("Frustum image upload failed for a \(width)x\(height) image")
            return nil
        }
        // bitmap row 0 is the top of the picture, as the frustum quad expects
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: context.bytesPerRow
        )
        texture.label = "Overlay Frustum Image"
        return texture
    }

    func releaseResources() {
        scene = nil
        frusta = []
        bounds = nil
        cameraIndexByID = [:]
        segmentBuffer = nil
        segmentCount = 0
        pointBuffer = nil
        pointCount = 0
        styleBuffers = []
        dotBuffers = []
        guideBuffers = []
        textures = [:]
        hoveredCameraID = nil
        selectedCameraID = nil
    }

    private func rebuildPoints(_ points: ViewerOverlayPoints?) {
        pointBuffer = nil
        pointCount = 0
        guard let points, !points.positions.isEmpty else { return }
        let capacity = points.positions.count
        guard let buffer = device.makeBuffer(
            length: capacity * MemoryLayout<Point>.stride,
            options: .storageModeShared
        ) else {
            Self.log.error("Sparse point buffer allocation failed for \(capacity) points")
            return
        }
        buffer.label = "Overlay Points"
        let destination = buffer.contents().bindMemory(to: Point.self, capacity: capacity)
        var written = 0
        points.positions.withUnsafeBufferPointer { positions in
            points.colors.withUnsafeBufferPointer { colors in
                for index in 0..<positions.count {
                    let position = positions[index]
                    guard position.x.isFinite, position.y.isFinite, position.z.isFinite else {
                        continue
                    }
                    let rgb = index < colors.count ? colors[index] : SIMD3<UInt8>(255, 255, 255)
                    destination[written] = Point(
                        x: position.x,
                        y: position.y,
                        z: position.z,
                        color: UInt32(rgb.x) | UInt32(rgb.y) << 8 | UInt32(rgb.z) << 16 | 0xFF00_0000
                    )
                    written += 1
                }
            }
        }
        guard written > 0 else { return }
        pointBuffer = buffer
        pointCount = written
    }

    private func rebuildFrusta() {
        let cameras = scene?.cameras ?? []
        let requestedDepth = options.frustumDepth.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        frustumDepth = requestedDepth ?? defaultFrustumDepth
        frusta = ContiguousArray(cameras.map {
            ViewerOverlayGeometry.frustum(for: $0, depth: frustumDepth)
        })
        segmentBuffer = nil
        segmentCount = 0
        styleBuffers = []
        dotBuffers = []
        let usable = frusta.indices.filter { cameras[$0].intrinsics.isUsable }
        guard !usable.isEmpty else { return }
        var segments: [Segment] = []
        segments.reserveCapacity(usable.count * Self.segmentsPerCamera)
        for index in usable {
            segments += Self.segments(of: frusta[index], styleIndex: index)
        }
        guard let buffer = segments.withUnsafeBytes({ bytes in
            device.makeBuffer(
                bytes: bytes.baseAddress!,
                length: bytes.count,
                options: .storageModeShared
            )
        }) else { return }
        buffer.label = "Overlay Frustum Segments"
        segmentBuffer = buffer
        segmentCount = segments.count
        let styleLength = max(1, cameras.count) * MemoryLayout<CameraStyle>.stride
        let dotLength = max(1, cameras.count) * MemoryLayout<Point>.stride
        styleBuffers = (0..<Self.styleRingSize).compactMap { _ in
            device.makeBuffer(length: styleLength, options: .storageModeShared)
        }
        dotBuffers = (0..<Self.styleRingSize).compactMap { _ in
            device.makeBuffer(length: dotLength, options: .storageModeShared)
        }
        if styleBuffers.count != Self.styleRingSize || dotBuffers.count != Self.styleRingSize {
            styleBuffers = []
            dotBuffers = []
            segmentBuffer = nil
            segmentCount = 0
        }
    }

    private static func segments(of f: ViewerOverlayFrustum, styleIndex: Int) -> [Segment] {
        let tag = Float(styleIndex)
        func segment(_ a: SIMD3<Float>, _ b: SIMD3<Float>, strut: Bool) -> Segment {
            Segment(a: SIMD4<Float>(a, tag), b: SIMD4<Float>(b, strut ? 1 : 0))
        }
        return [
            segment(f.apex, f.topLeft, strut: true),
            segment(f.apex, f.topRight, strut: true),
            segment(f.apex, f.bottomRight, strut: true),
            segment(f.apex, f.bottomLeft, strut: true),
            segment(f.topLeft, f.topRight, strut: false),
            segment(f.topRight, f.bottomRight, strut: false),
            segment(f.bottomRight, f.bottomLeft, strut: false),
            segment(f.bottomLeft, f.topLeft, strut: false),
        ]
    }

    private var promotedHover: (index: Int, frustum: ViewerOverlayFrustum)? {
        guard let id = hoveredCameraID, let index = cameraIndexByID[id],
              cameras[index].intrinsics.isUsable else { return nil }
        let depth = ViewerOverlayLevelOfDetail.hoverFrustumDepth(
            frustumDepth: frustumDepth,
            cloudDiagonal: cloudDiagonal,
            cameraCount: cameras.count
        )
        guard depth > frustumDepth else { return nil }
        return (index, ViewerOverlayGeometry.frustum(for: cameras[index], depth: depth))
    }

    func encode(to encoder: MTLRenderCommandEncoder, frame: OverlayFrame, guideFrame: OverlayFrame? = nil) {
        guard hasVisibleContent, let pipelines = preparedPipelines() else { return }
        defer {
            if let guideFrame, let provider = guideProvider,
               let guide = provider(ViewerGuideContext(eye: guideFrame.eyeInOverlay, viewProjection: guideFrame.viewProjection)) {
                encodeGuide(guide, to: encoder, pipelines: pipelines, frame: guideFrame)
            }
        }
        var uniforms = Uniforms(
            viewProjection: frame.viewProjection,
            viewportSize: frame.viewportPixels,
            // a whole 2 px floor keeps 1x displays from shimmering between square sizes
            pointSize: max(2, ViewerOverlayLevelOfDetail.sparsePointSizePoints * max(1, frame.pixelsPerPoint)),
            antialiasWidth: 1
        )
        encoder.pushDebugGroup("Draw Overlay")
        encoder.setDepthStencilState(pipelines.depthState)

        if drawsPoints, let pointBuffer {
            encoder.setRenderPipelineState(pipelines.points)
            encoder.setVertexBuffer(pointBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: pointCount)
        }

        if drawsCameras, let segmentBuffer, let styled = writeStyles(frame: frame) {
            encodeImages(to: encoder, pipelines: pipelines, uniforms: &uniforms, eye: frame.eyeInOverlay)
            if styled.dotCount > 0 {
                var dotUniforms = uniforms
                dotUniforms.pointSize = ViewerOverlayLevelOfDetail.pointSizePoints * max(1, frame.pixelsPerPoint)
                encoder.setRenderPipelineState(pipelines.points)
                encoder.setVertexBuffer(styled.dots, offset: 0, index: 0)
                encoder.setVertexBytes(&dotUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&dotUniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: styled.dotCount)
            }
            let styleBuffer = styled.styles
            encoder.setRenderPipelineState(pipelines.lines)
            encoder.setVertexBuffer(segmentBuffer, offset: 0, index: 0)
            encoder.setVertexBuffer(styleBuffer, offset: 0, index: 1)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(
                type: .triangleStrip,
                vertexStart: 0,
                vertexCount: 4,
                instanceCount: segmentCount
            )
            if let promoted = styled.promoted {
                var segments = Self.segments(of: promoted.frustum, styleIndex: 0)
                var style = [promoted.style]
                segments.withUnsafeMutableBytes {
                    encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0)
                }
                style.withUnsafeMutableBytes {
                    encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1)
                }
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: segments.count)
            }
        }
        encoder.popDebugGroup()
    }

    private func encodeGuide(
        _ guide: ViewerGuide,
        to encoder: MTLRenderCommandEncoder,
        pipelines: Pipelines,
        frame: OverlayFrame
    ) {
        let pixelsPerPoint = max(1, frame.pixelsPerPoint)
        let increasedContrast = ViewerGuideStyle.increasesContrast
        var uniforms = Uniforms(
            viewProjection: frame.viewProjection,
            viewportSize: frame.viewportPixels,
            pointSize: ViewerGuideStyle.handleSizePoints * pixelsPerPoint,
            antialiasWidth: 1,
            rimOpacity: ViewerGuideStyle.rimOpacity
        )
        var styles = ViewerGuide.Tone.allCases.map { tone -> CameraStyle in
            var color = guide.color(for: tone, increasedContrast: increasedContrast)
            if tone == .grid { color.w *= max(0, min(1, guide.gridOpacity)) }
            return CameraStyle(
                color: color,
                params: SIMD4<Float>(
                    ViewerGuideStyle.lineWidthPoints(for: tone, increasedContrast: increasedContrast) * pixelsPerPoint / 2,
                    color.w > 0 ? 1 : 0,
                    0,
                    ViewerGuideStyle.usesButtCaps(for: tone) ? 1 : 0
                )
            )
        }
        let segments = guide.segments.map {
            Segment(a: SIMD4<Float>($0.a, Float($0.tone.rawValue)), b: SIMD4<Float>($0.b, 0))
        }
        let handles = guide.handles.map {
            GuideHandle(
                position: SIMD4<Float>($0.position, $0.isSquare ? 1 : 0),
                color: guide.color(for: $0.isActive ? .active : .handle, increasedContrast: increasedContrast)
            )
        }
        let segmentLength = segments.count * MemoryLayout<Segment>.stride
        let handleLength = handles.count * MemoryLayout<GuideHandle>.stride
        let ring = segmentLength > Self.inlineVertexBytesLimit || handleLength > Self.inlineVertexBytesLimit
            ? nextGuideBuffer(length: segmentLength + handleLength)
            : nil
        func bind<Element>(_ elements: [Element], at offset: Int) -> Bool {
            elements.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                if bytes.count <= Self.inlineVertexBytesLimit {
                    encoder.setVertexBytes(base, length: bytes.count, index: 0)
                    return true
                }
                guard let ring else { return false }
                ring.contents().advanced(by: offset).copyMemory(from: base, byteCount: bytes.count)
                encoder.setVertexBuffer(ring, offset: offset, index: 0)
                return true
            }
        }
        encoder.pushDebugGroup("Draw Guide")
        encoder.setDepthStencilState(pipelines.depthState)
        if !segments.isEmpty {
            encoder.setRenderPipelineState(pipelines.lines)
            if bind(segments, at: 0) {
                styles.withUnsafeMutableBytes {
                    encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1)
                }
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: segments.count)
            }
        }
        if !handles.isEmpty {
            encoder.setRenderPipelineState(pipelines.handles)
            if bind(handles, at: segmentLength) {
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: handles.count)
            }
        }
        encoder.popDebugGroup()
    }

    // grow-only, one slot per frame in flight like the style ring
    private func nextGuideBuffer(length: Int) -> MTLBuffer? {
        if guideBuffers.count != Self.styleRingSize {
            guideBuffers = Array(repeating: nil, count: Self.styleRingSize)
        }
        guideBufferIndex = (guideBufferIndex + 1) % Self.styleRingSize
        if let buffer = guideBuffers[guideBufferIndex], buffer.length >= length {
            return buffer
        }
        let capacity = max(length, 2 * (guideBuffers[guideBufferIndex]?.length ?? 0))
        guard let buffer = device.makeBuffer(length: capacity, options: .storageModeShared) else {
            guideBuffers[guideBufferIndex] = nil
            return nil
        }
        buffer.label = "Overlay Guide"
        guideBuffers[guideBufferIndex] = buffer
        return buffer
    }

    private func isHighlighted(_ id: Int) -> Bool {
        id == hoveredCameraID || id == selectedCameraID
    }

    private func encodeImages(
        to encoder: MTLRenderCommandEncoder,
        pipelines: Pipelines,
        uniforms: inout Uniforms,
        eye: SIMD3<Float>
    ) {
        var alpha = max(0, min(1, options.frustumImageAlpha))
        guard alpha > 0 else { return }
        guard let id = hoveredCameraID, !isHidden(cameraID: id),
              let index = cameraIndexByID[id],
              !isAtEye(cameras[index], eye: eye),
              let texture = textures[id] else { return }
        let f = promotedHover?.frustum ?? frusta[index]
        var vertices = [
            ImageVertex(position: SIMD4<Float>(f.topLeft, 1), uv: SIMD4<Float>(0, 0, 0, 0)),
            ImageVertex(position: SIMD4<Float>(f.topRight, 1), uv: SIMD4<Float>(1, 0, 0, 0)),
            ImageVertex(position: SIMD4<Float>(f.bottomLeft, 1), uv: SIMD4<Float>(0, 1, 0, 0)),
            ImageVertex(position: SIMD4<Float>(f.bottomRight, 1), uv: SIMD4<Float>(1, 1, 0, 0)),
        ]
        encoder.setRenderPipelineState(pipelines.images)
        vertices.withUnsafeMutableBytes { bytes in
            encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
        }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&alpha, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private struct WrittenStyles {
        var styles: MTLBuffer
        var dots: MTLBuffer
        var dotCount: Int
        var promoted: (frustum: ViewerOverlayFrustum, style: CameraStyle)?
    }

    private func writeStyles(frame: OverlayFrame) -> WrittenStyles? {
        typealias LOD = ViewerOverlayLevelOfDetail
        let cameras = self.cameras
        guard !cameras.isEmpty, styleBuffers.count == Self.styleRingSize,
              dotBuffers.count == Self.styleRingSize else { return nil }
        styleBufferIndex = (styleBufferIndex + 1) % Self.styleRingSize
        let buffer = styleBuffers[styleBufferIndex]
        let dotBuffer = dotBuffers[styleBufferIndex]
        let styles = buffer.contents().bindMemory(to: CameraStyle.self, capacity: cameras.count)
        let dots = dotBuffer.contents().bindMemory(to: Point.self, capacity: cameras.count)
        var dotCount = 0

        var nearest = Float.infinity
        var farthest: Float = 0
        for camera in cameras {
            let distance = simd_distance(camera.position, frame.eyeInOverlay)
            guard distance.isFinite else { continue }
            nearest = min(nearest, distance)
            farthest = max(farthest, distance)
        }
        let span = farthest - nearest
        let pixelsPerPoint = max(1, frame.pixelsPerPoint)
        let lineStyle = LOD.lineStyle(cameraCount: cameras.count, isOverSplat: options.isOverSplat)
        let highlightedHalfWidth = ViewerOverlayStyle.highlightedLineWidthPoints * pixelsPerPoint / 2
        let promoted = promotedHover
        var promotedStyle: CameraStyle?

        for (index, camera) in cameras.enumerated() {
            let fade = eyeFade(camera, eye: frame.eyeInOverlay)
            if isHidden(cameraID: camera.id) || !camera.intrinsics.isUsable || fade <= 0 {
                styles[index] = CameraStyle(color: .zero, params: .zero)
                continue
            }
            if isHighlighted(camera.id) {
                var color = options.highlightColor
                color.w *= fade
                let style = CameraStyle(color: color, params: SIMD4<Float>(highlightedHalfWidth, 1, 0, 0))
                if promoted?.index == index {
                    promotedStyle = style
                    styles[index] = CameraStyle(color: .zero, params: .zero)
                } else {
                    styles[index] = style
                }
                continue
            }
            var color = SIMD4<Float>(1, 1, 1, 1)
            if case .color(let tint) = camera.tint {
                color = tint
            }
            var widthPoints = lineStyle.widthPoints
            if tintsByError {
                color.w *= LOD.errorAlpha(residual: camera.reprojectionError)
                widthPoints = LOD.errorWidthPoints(residual: camera.reprojectionError, otherwise: widthPoints)
            } else {
                let distance = simd_distance(camera.position, frame.eyeInOverlay)
                let t: Float = span > 1e-6 && distance.isFinite
                    ? simd_smoothstep(nearest, farthest, distance)
                    : 0.5
                color.w *= simd_mix(lineStyle.nearAlpha, lineStyle.farAlpha, t)
            }
            color.w *= fade
            let width = LOD.projectedImagePlaneWidthPixels(
                of: frusta[index],
                viewProjection: frame.viewProjection,
                viewportPixels: frame.viewportPixels
            )
            switch LOD.tier(imagePlaneWidthPixels: width, pixelsPerPoint: pixelsPerPoint) {
            case .point:
                styles[index] = CameraStyle(color: .zero, params: .zero)
                let dot = simd_clamp(
                    SIMD4<Float>(color.x, color.y, color.z, color.w * LOD.pointAlphaGain),
                    .zero,
                    SIMD4<Float>(repeating: 1)
                ) * 255
                dots[dotCount] = Point(
                    x: camera.position.x,
                    y: camera.position.y,
                    z: camera.position.z,
                    color: UInt32(dot.x.rounded()) | UInt32(dot.y.rounded()) << 8
                        | UInt32(dot.z.rounded()) << 16 | UInt32(dot.w.rounded()) << 24
                )
                dotCount += 1
            case .rectangle:
                styles[index] = CameraStyle(color: color, params: SIMD4<Float>(widthPoints * pixelsPerPoint / 2, 1, 1, 0))
            case .frustum:
                styles[index] = CameraStyle(color: color, params: SIMD4<Float>(widthPoints * pixelsPerPoint / 2, 1, 0, 0))
            }
        }
        return WrittenStyles(
            styles: buffer,
            dots: dotBuffer,
            dotCount: dotCount,
            promoted: promoted.flatMap { hover in promotedStyle.map { (hover.frustum, $0) } }
        )
    }

    private func preparedPipelines() -> Pipelines? {
        switch pipelineState {
        case .ready(let ready):
            return ready
        case .failed:
            return nil
        case .unresolved:
            break
        }
        switch Self.pipelineCache[pipelineKey] {
        case .ready(let ready):
            pipelineState = .ready(ready)
            return ready
        case .failed:
            pipelineState = .failed
            return nil
        case .warming:
            // the first frames go without the overlay; onPipelinesReady asks for another
            return nil
        case nil:
            Self.warmPipelines(device: device, colorFormat: colorFormat, depthStencilFormat: depthStencilFormat)
            return nil
        }
    }

    /// Compiles the overlay library and pipelines off the main thread once per device and format pair.
    static func warmPipelines(device: MTLDevice, colorFormat: MTLPixelFormat, depthStencilFormat: MTLPixelFormat) {
        _ = warming(device: device, colorFormat: colorFormat, depthStencilFormat: depthStencilFormat)
    }

    // the task to wait on, or nil once the pipelines are settled either way
    private static func warming(
        device: MTLDevice,
        colorFormat: MTLPixelFormat,
        depthStencilFormat: MTLPixelFormat
    ) -> Task<Pipelines?, Never>? {
        let key = PipelineKey(device: ObjectIdentifier(device), colorFormat: colorFormat, depthStencilFormat: depthStencilFormat)
        switch pipelineCache[key] {
        case .warming(let task): return task
        case .ready, .failed: return nil
        case nil: break
        }
        let task = Task { @MainActor () -> Pipelines? in
            do {
                let ready = try await Self.makePipelines(
                    device: device,
                    colorFormat: colorFormat,
                    depthStencilFormat: depthStencilFormat
                )
                Self.pipelineCache[key] = .ready(ready)
                return ready
            } catch {
                Self.pipelineCache[key] = .failed
                Self.log.error("Overlay pipelines unavailable: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        pipelineCache[key] = .warming(task)
        return task
    }

    // the async Metal calls compile on Metal's own queue
    private static func makePipelines(
        device: MTLDevice,
        colorFormat: MTLPixelFormat,
        depthStencilFormat: MTLPixelFormat
    ) async throws -> Pipelines {
        let library = try await device.makeLibrary(source: OverlayShaders.source, options: nil)
        func pipeline(
            _ label: String,
            vertex: String,
            fragment: String
        ) async throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = label
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.rasterSampleCount = 1
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = colorFormat
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .sourceAlpha
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            descriptor.depthAttachmentPixelFormat = depthStencilFormat
            if depthStencilFormat == .depth32Float_stencil8
                || depthStencilFormat == .stencil8
                || depthStencilFormat == .x32_stencil8 {
                descriptor.stencilAttachmentPixelFormat = depthStencilFormat
            }
            return try await device.makeRenderPipelineState(descriptor: descriptor)
        }
        let depthDescriptor = MTLDepthStencilDescriptor()
        depthDescriptor.depthCompareFunction = .always
        depthDescriptor.isDepthWriteEnabled = false
        guard let depthState = device.makeDepthStencilState(descriptor: depthDescriptor) else {
            throw OverlayRendererError.depthStateUnavailable
        }
        return Pipelines(
            lines: try await pipeline("Overlay Lines", vertex: "overlayLineVertex", fragment: "overlayLineFragment"),
            points: try await pipeline("Overlay Points", vertex: "overlayPointVertex", fragment: "overlayPointFragment"),
            images: try await pipeline("Overlay Images", vertex: "overlayImageVertex", fragment: "overlayImageFragment"),
            handles: try await pipeline("Overlay Handles", vertex: "overlayHandleVertex", fragment: "overlayHandleFragment"),
            depthState: depthState
        )
    }
}

private enum OverlayRendererError: Error {
    case depthStateUnavailable
}
