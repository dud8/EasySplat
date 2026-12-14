import Foundation
import simd

public struct SparseSceneSnapshot: Sendable, Equatable, Codable {
    public enum Frame: String, Sendable, Equatable, Codable {
        case raw
        case canonical
    }

    public struct Intrinsics: Sendable, Equatable, Codable {
        public let model: String
        public let width: Int
        public let height: Int
        public let fx: Double
        public let fy: Double
        public let cx: Double
        public let cy: Double
        public let distortion: [Double]

        public var verticalFOVRadians: Double { 2 * atan(Double(height) / (2 * fy)) }
    }

    public struct View: Sendable, Equatable, Codable {
        public let imageID: Int
        public let imageName: String
        public let position: SIMD3<Float>
        public let orientation: simd_quatf
        public let intrinsics: Intrinsics
        public let observationCount: Int
        public var meanReprojectionError: Double?

        public init(
            imageID: Int,
            imageName: String,
            position: SIMD3<Float>,
            orientation: simd_quatf,
            intrinsics: Intrinsics,
            observationCount: Int,
            meanReprojectionError: Double? = nil
        ) {
            self.imageID = imageID
            self.imageName = imageName
            self.position = position
            self.orientation = orientation
            self.intrinsics = intrinsics
            self.observationCount = observationCount
            self.meanReprojectionError = meanReprojectionError
        }

        public var forward: SIMD3<Float> { orientation.act(SIMD3<Float>(0, 0, 1)) }
        public var up: SIMD3<Float> { orientation.act(SIMD3<Float>(0, -1, 0)) }
        public var right: SIMD3<Float> { orientation.act(SIMD3<Float>(1, 0, 0)) }

        private enum CodingKeys: String, CodingKey {
            case imageID, imageName, position, orientation, intrinsics
            case observationCount, meanReprojectionError
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            imageID = try container.decode(Int.self, forKey: .imageID)
            imageName = try container.decode(String.self, forKey: .imageName)
            position = try container.decode(SIMD3<Float>.self, forKey: .position)
            orientation = simd_quatf(
                vector: try container.decode(SIMD4<Float>.self, forKey: .orientation)
            )
            intrinsics = try container.decode(Intrinsics.self, forKey: .intrinsics)
            observationCount = try container.decode(Int.self, forKey: .observationCount)
            meanReprojectionError = try container.decodeIfPresent(
                Double.self,
                forKey: .meanReprojectionError
            )
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(imageID, forKey: .imageID)
            try container.encode(imageName, forKey: .imageName)
            try container.encode(position, forKey: .position)
            try container.encode(orientation.vector, forKey: .orientation)
            try container.encode(intrinsics, forKey: .intrinsics)
            try container.encode(observationCount, forKey: .observationCount)
            try container.encodeIfPresent(meanReprojectionError, forKey: .meanReprojectionError)
        }
    }

    public enum LoadError: Error, LocalizedError, Equatable {
        case malformedModel(String)
        case unsafeImageName(String)
        case invalidOrientation

        public var errorDescription: String? {
            switch self {
            case .malformedModel(let file):
                return "The sparse model file \(file) could not be read."
            case .unsafeImageName(let name):
                return "The sparse model names an image outside the selected frames: \(name)."
            case .invalidOrientation:
                return "The canonical orientation is not a proper rotation."
            }
        }
    }

    public let frame: Frame
    public let cameras: [View]
    public let pointPositions: ContiguousArray<SIMD3<Float>>
    public let pointColors: ContiguousArray<SIMD3<UInt8>>
    public let pointErrors: ContiguousArray<Float>?
    public let sourcePointCount: Int

    public var pointCount: Int { pointPositions.count }

    public init(
        frame: Frame,
        cameras: [View],
        pointPositions: ContiguousArray<SIMD3<Float>>,
        pointColors: ContiguousArray<SIMD3<UInt8>>,
        pointErrors: ContiguousArray<Float>?,
        sourcePointCount: Int
    ) {
        precondition(pointPositions.count == pointColors.count)
        precondition(pointErrors.map { $0.count == pointPositions.count } ?? true)
        self.frame = frame
        self.cameras = cameras
        self.pointPositions = pointPositions
        self.pointColors = pointColors
        self.pointErrors = pointErrors
        self.sourcePointCount = sourcePointCount
    }

    public func applying(
        canonicalOrientation: CanonicalOrientationArtifact
    ) throws -> SparseSceneSnapshot {
        try applying(sourceToCanonical: Self.sourceToCanonical(canonicalOrientation))
    }

    public func applying(sourceToCanonical rotation: simd_quatd) -> SparseSceneSnapshot {
        guard frame == .raw else { return self }
        let rotation = simd_normalize(rotation)
        let single = simd_quatf(vector: SIMD4<Float>(rotation.vector))
        let matrix = simd_float3x3(single)
        var positions = ContiguousArray<SIMD3<Float>>()
        positions.reserveCapacity(pointPositions.count)
        for point in pointPositions {
            positions.append(matrix * point)
        }
        let views = cameras.map { view in
            View(
                imageID: view.imageID,
                imageName: view.imageName,
                position: matrix * view.position,
                orientation: simd_normalize(single * view.orientation),
                intrinsics: view.intrinsics,
                observationCount: view.observationCount,
                meanReprojectionError: view.meanReprojectionError
            )
        }
        return SparseSceneSnapshot(
            frame: .canonical,
            cameras: views,
            pointPositions: positions,
            pointColors: pointColors,
            pointErrors: pointErrors,
            sourcePointCount: sourcePointCount
        )
    }

    static func sourceToCanonical(
        _ orientation: CanonicalOrientationArtifact
    ) throws -> simd_quatd {
        switch orientation.status {
        case .unresolved:
            guard orientation.sourceToCanonicalQuaternionWXYZ == nil else {
                throw LoadError.invalidOrientation
            }
            return simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        case .verified, .axisAlignedSignUnverified:
            guard let q = orientation.sourceToCanonicalQuaternionWXYZ,
                  q.isCanonicalUnitRotation else {
                throw LoadError.invalidOrientation
            }
            return simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w)
        }
    }

    public static func load(
        modelDirectory: URL,
        maxPointCount: Int? = nil
    ) throws -> SparseSceneSnapshot {
        let hasBinary = ["cameras.bin", "images.bin", "points3D.bin"].allSatisfy {
            FileManager.default.fileExists(
                atPath: modelDirectory.appendingPathComponent($0).path
            )
        }
        if hasBinary {
            return try BinaryModel.read(
                modelDirectory: modelDirectory,
                maxPointCount: maxPointCount
            )
        }
        let model = try ColmapModelReader.readText(modelDirectory: modelDirectory)
        return try SparseSceneSnapshot(model: model, maxPointCount: maxPointCount)
    }

    public static func load(
        projectURL: URL,
        maxPointCount: Int? = nil
    ) -> SparseSceneSnapshot? {
        let paths = ProjectPaths(root: projectURL)
        guard let geometry = try? loadGeometryManifest(paths: paths),
              let modelDirectory = try? paths.resolveProjectRelativePath(
                  geometry.sourceModelPath
              ),
              let raw = try? load(modelDirectory: modelDirectory, maxPointCount: maxPointCount),
              let canonical = try? raw.applying(
                  canonicalOrientation: geometry.canonicalOrientation
              ) else {
            return nil
        }
        guard let evidence = ViewEvidence.load(projectURL: projectURL) else {
            return canonical
        }
        let errors = Dictionary(
            evidence.views.compactMap { view in
                view.meanReprojectionError.map { (view.imageName, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let views = canonical.cameras.map { view -> View in
            var view = view
            view.meanReprojectionError = errors[view.imageName]
            return view
        }
        return SparseSceneSnapshot(
            frame: canonical.frame,
            cameras: views,
            pointPositions: canonical.pointPositions,
            pointColors: canonical.pointColors,
            pointErrors: canonical.pointErrors,
            sourcePointCount: canonical.sourcePointCount
        )
    }

    static func loadGeometryManifest(paths: ProjectPaths) throws -> GeometryArtifact {
        let data = try BoundedFileReader.readRegularFile(
            at: paths.geometryManifestURL,
            maximumBytes: GeometryArtifactStore.maximumManifestBytes
        )
        return try JSONDecoder().decode(GeometryArtifact.self, from: data)
    }

    init(model: ColmapTextModel, maxPointCount: Int?) throws {
        let camerasByID = Dictionary(
            model.cameras.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var views: [View] = []
        views.reserveCapacity(model.images.count)
        for image in model.images.sorted(by: { $0.id < $1.id }) {
            guard let camera = camerasByID[image.cameraID] else {
                throw LoadError.malformedModel("cameras.txt")
            }
            views.append(try Self.makeView(
                imageID: image.id,
                imageName: image.name,
                pose: image.pose,
                camera: (camera.model, camera.width, camera.height, camera.parameters),
                observationCount: image.observations.reduce(0) {
                    $0 + ($1.point3DID >= 0 ? 1 : 0)
                }
            ))
        }
        var sampler = EvenSampler(sourceCount: model.points.count, maximumCount: maxPointCount)
        var positions = ContiguousArray<SIMD3<Float>>()
        var colors = ContiguousArray<SIMD3<UInt8>>()
        var errors = ContiguousArray<Float>()
        positions.reserveCapacity(sampler.keptCount)
        colors.reserveCapacity(sampler.keptCount)
        errors.reserveCapacity(sampler.keptCount)
        for point in model.points where sampler.keepNext() {
            positions.append(SIMD3<Float>(Float(point.x), Float(point.y), Float(point.z)))
            colors.append(SIMD3<UInt8>(
                UInt8(clamping: point.red),
                UInt8(clamping: point.green),
                UInt8(clamping: point.blue)
            ))
            errors.append(Float(point.error))
        }
        self.init(
            frame: .raw,
            cameras: views,
            pointPositions: positions,
            pointColors: colors,
            pointErrors: errors,
            sourcePointCount: model.points.count
        )
    }

    static func makeView(
        imageID: Int,
        imageName: String,
        pose: DatasetPoseConvention.ColmapPose,
        camera: (model: String, width: Int, height: Int, parameters: [Double]),
        observationCount: Int
    ) throws -> View {
        guard Self.isPlainFileName(imageName) else {
            throw LoadError.unsafeImageName(imageName)
        }
        let cameraFromWorld = simd_quatd(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw)
        let norm = simd_length(cameraFromWorld.vector)
        guard norm.isFinite, norm > 0,
              pose.tx.isFinite, pose.ty.isFinite, pose.tz.isFinite else {
            throw LoadError.malformedModel("images")
        }
        let worldFromCamera = simd_normalize(cameraFromWorld).conjugate
        let center = -worldFromCamera.act(SIMD3<Double>(pose.tx, pose.ty, pose.tz))
        return View(
            imageID: imageID,
            imageName: imageName,
            position: SIMD3<Float>(center),
            orientation: simd_quatf(vector: SIMD4<Float>(worldFromCamera.vector)),
            intrinsics: try makeIntrinsics(
                model: camera.model,
                width: camera.width,
                height: camera.height,
                parameters: camera.parameters
            ),
            observationCount: observationCount
        )
    }

    static func makeIntrinsics(
        model: String,
        width: Int,
        height: Int,
        parameters: [Double]
    ) throws -> Intrinsics {
        let singleFocal: Set<String> = [
            "SIMPLE_PINHOLE", "SIMPLE_RADIAL", "RADIAL",
            "SIMPLE_RADIAL_FISHEYE", "RADIAL_FISHEYE",
        ]
        guard width > 0, height > 0, parameters.allSatisfy(\.isFinite) else {
            throw LoadError.malformedModel("cameras")
        }
        if singleFocal.contains(model) {
            guard parameters.count >= 3, parameters[0] > 0 else {
                throw LoadError.malformedModel("cameras")
            }
            return Intrinsics(
                model: model, width: width, height: height,
                fx: parameters[0], fy: parameters[0],
                cx: parameters[1], cy: parameters[2],
                distortion: Array(parameters.dropFirst(3))
            )
        }
        guard parameters.count >= 4, parameters[0] > 0, parameters[1] > 0 else {
            throw LoadError.malformedModel("cameras")
        }
        return Intrinsics(
            model: model, width: width, height: height,
            fx: parameters[0], fy: parameters[1],
            cx: parameters[2], cy: parameters[3],
            distortion: Array(parameters.dropFirst(4))
        )
    }

    static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.hasPrefix(".")
            && !name.contains("/")
            && !name.contains("\\")
            && !name.utf8.contains(0)
            && !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
    }
}

struct EvenSampler {
    let sourceCount: Int
    let keptCount: Int
    private var index = 0
    private var kept = 0
    private var nextTarget = 0

    init(sourceCount: Int, maximumCount: Int?) {
        self.sourceCount = sourceCount
        keptCount = min(sourceCount, max(0, maximumCount ?? sourceCount))
    }

    mutating func keepNext() -> Bool {
        defer { index += 1 }
        guard kept < keptCount else { return false }
        if keptCount == sourceCount { kept += 1; return true }
        nextTarget = Int((Int64(kept) * Int64(sourceCount)) / Int64(keptCount))
        guard index == nextTarget else { return false }
        kept += 1
        return true
    }
}

private enum BinaryModel {
    static func read(modelDirectory: URL, maxPointCount: Int?) throws -> SparseSceneSnapshot {
        let cameras = try data("cameras.bin", in: modelDirectory)
        let images = try data("images.bin", in: modelDirectory)
        let points = try data("points3D.bin", in: modelDirectory)

        let camerasByID: [Int: (String, Int, Int, [Double])] = try cameras.withUnsafeBytes { rawBuffer in
            var reader = Reader(buffer: rawBuffer, name: "cameras.bin")
            var parsed: [Int: (String, Int, Int, [Double])] = [:]
            let cameraCount = try reader.count(minimumElementBytes: 24)
            for _ in 0..<cameraCount {
                let id = Int(try reader.uint32())
                let modelID = Int(try reader.int32())
                guard let width = Int(exactly: try reader.uint64()),
                      let height = Int(exactly: try reader.uint64()),
                      let model = ColmapModelReader.cameraModels.first(where: { $0.id == modelID }) else {
                    throw SparseSceneSnapshot.LoadError.malformedModel("cameras.bin")
                }
                var parameters: [Double] = []
                for _ in 0..<model.parameterCount { parameters.append(try reader.double()) }
                parsed[id] = (model.name, width, height, parameters)
            }
            try reader.requireEnd()
            return parsed
        }

        var views: [SparseSceneSnapshot.View] = try images.withUnsafeBytes { rawBuffer in
            var reader = Reader(buffer: rawBuffer, name: "images.bin")
            var parsed: [SparseSceneSnapshot.View] = []
            let imageCount = try reader.count(minimumElementBytes: 4 + 56 + 4 + 1 + 8)
            parsed.reserveCapacity(imageCount)
            for _ in 0..<imageCount {
                let id = Int(try reader.uint32())
                let pose = DatasetPoseConvention.ColmapPose(
                    qw: try reader.double(), qx: try reader.double(),
                    qy: try reader.double(), qz: try reader.double(),
                    tx: try reader.double(), ty: try reader.double(), tz: try reader.double()
                )
                let cameraID = Int(try reader.uint32())
                let name = try reader.cString()
                let observationCount = try reader.count(minimumElementBytes: 24)
                var tracked = 0
                for _ in 0..<observationCount {
                    try reader.skip(16)
                    if try reader.uint64() != UInt64.max { tracked += 1 }
                }
                guard let camera = camerasByID[cameraID] else {
                    throw SparseSceneSnapshot.LoadError.malformedModel("images.bin")
                }
                parsed.append(try SparseSceneSnapshot.makeView(
                    imageID: id,
                    imageName: name,
                    pose: pose,
                    camera: camera,
                    observationCount: tracked
                ))
            }
            try reader.requireEnd()
            return parsed
        }
        views.sort { $0.imageID < $1.imageID }

        let (pointCount, positions, colors, errors) = try points.withUnsafeBytes { rawBuffer in
            var reader = Reader(buffer: rawBuffer, name: "points3D.bin")
            let pointCount = try reader.count(minimumElementBytes: 8 + 24 + 3 + 8 + 8)
            var sampler = EvenSampler(sourceCount: pointCount, maximumCount: maxPointCount)
            var positions = ContiguousArray<SIMD3<Float>>()
            var colors = ContiguousArray<SIMD3<UInt8>>()
            var errors = ContiguousArray<Float>()
            guard sampler.keptCount > 0 else {
                if maxPointCount.map({ $0 > 0 }) ?? true {
                    try reader.requireEnd()
                }
                return (pointCount, positions, colors, errors)
            }
            positions.reserveCapacity(sampler.keptCount)
            colors.reserveCapacity(sampler.keptCount)
            errors.reserveCapacity(sampler.keptCount)
            for _ in 0..<pointCount {
                try reader.skip(8)
                let x = try reader.double()
                let y = try reader.double()
                let z = try reader.double()
                let red = try reader.uint8()
                let green = try reader.uint8()
                let blue = try reader.uint8()
                let error = try reader.double()
                let trackLength = try reader.count(minimumElementBytes: 8)
                try reader.skip(trackLength * 8)
                guard sampler.keepNext() else { continue }
                positions.append(SIMD3<Float>(Float(x), Float(y), Float(z)))
                colors.append(SIMD3<UInt8>(red, green, blue))
                errors.append(Float(error))
            }
            try reader.requireEnd()
            return (pointCount, positions, colors, errors)
        }

        return SparseSceneSnapshot(
            frame: .raw,
            cameras: views,
            pointPositions: positions,
            pointColors: colors,
            pointErrors: errors,
            sourcePointCount: pointCount
        )
    }

    private static func data(_ name: String, in directory: URL) throws -> Data {
        let url = directory.appendingPathComponent(name)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= ColmapModelReader.maximumFileBytes else {
            throw SparseSceneSnapshot.LoadError.malformedModel(name)
        }
        return try Data(contentsOf: url, options: [.mappedIfSafe])
    }

    private struct Reader {
        let buffer: UnsafeRawBufferPointer
        let name: String
        var offset = 0

        init(buffer: UnsafeRawBufferPointer, name: String) {
            self.buffer = buffer
            self.name = name
        }

        private var failure: SparseSceneSnapshot.LoadError { .malformedModel(name) }

        mutating func skip(_ count: Int) throws {
            guard count >= 0, count <= buffer.count - offset else { throw failure }
            offset += count
        }

        mutating func uint8() throws -> UInt8 {
            guard offset < buffer.count else { throw failure }
            defer { offset += 1 }
            return buffer[offset]
        }

        mutating func uint32() throws -> UInt32 { UInt32(littleEndian: try fixed()) }
        mutating func int32() throws -> Int32 { Int32(littleEndian: try fixed()) }
        mutating func uint64() throws -> UInt64 { UInt64(littleEndian: try fixed()) }
        mutating func double() throws -> Double { Double(bitPattern: try uint64()) }

        mutating func cString() throws -> String {
            var bytes: [UInt8] = []
            while true {
                let byte = try uint8()
                if byte == 0 { break }
                bytes.append(byte)
                guard bytes.count <= 4096 else { throw failure }
            }
            guard let string = String(bytes: bytes, encoding: .utf8) else { throw failure }
            return string
        }

        mutating func count(minimumElementBytes: Int) throws -> Int {
            let declared = try uint64()
            let remaining = UInt64(buffer.count - offset)
            guard declared <= remaining / UInt64(minimumElementBytes) else { throw failure }
            return Int(declared)
        }

        func requireEnd() throws {
            guard offset == buffer.count else { throw failure }
        }

        private mutating func fixed<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size
            guard size <= buffer.count - offset else { throw failure }
            let value = buffer.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += size
            return value
        }
    }
}
