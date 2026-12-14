import CryptoKit
import Darwin
import Foundation

public enum GeometryMeasurementCache {
    public static func persist(in directory: URL?) {
        ColmapResidualAnalyzer.MeasurementMemo.shared.persist(in: directory)
    }
}

enum ColmapResidualAnalyzer {
    enum Error: Swift.Error, LocalizedError, Equatable {
        case missingFile(String)
        case malformedTextFile(String)
        case malformedRecord(file: String, line: Int)
        case unsupportedCameraModel(String)
        case missingPoint(Int64)
        case duplicatePoint(Int64)
        case duplicateImage(Int)
        case duplicateImageName(String)
        case duplicateTrack(imageID: Int, point2DIndex: Int)
        case inconsistentTrack(pointID: Int64, imageID: Int, point2DIndex: Int)
        case nonPositiveDepthObservation(pointID: Int64, imageLine: Int)
        case unprojectableObservation(pointID: Int64, imageLine: Int)
        case noTrackedObservations

        var errorDescription: String? {
            switch self {
            case .missingFile(let name): "COLMAP model is missing \(name)."
            case .malformedTextFile(let name): "COLMAP model contains invalid UTF-8 in \(name)."
            case .malformedRecord(let file, let line): "COLMAP model has a malformed \(file) record at line \(line)."
            case .unsupportedCameraModel(let model): "COLMAP camera model \(model) is not supported for residual measurement."
            case .missingPoint(let id): "COLMAP observation references missing point \(id)."
            case .duplicatePoint(let id): "COLMAP model contains duplicate point ID \(id)."
            case .duplicateImage(let id): "COLMAP model contains duplicate image ID \(id)."
            case .duplicateImageName(let name): "COLMAP model contains duplicate image name \(name)."
            case .duplicateTrack(let imageID, let point2DIndex): "COLMAP track assigns image \(imageID) observation \(point2DIndex) more than once."
            case .inconsistentTrack(let pointID, let imageID, let point2DIndex): "COLMAP point \(pointID) and image \(imageID) observation \(point2DIndex) do not reference each other."
            case .nonPositiveDepthObservation(let pointID, let imageLine): "COLMAP point \(pointID) is not in front of the camera at images.txt line \(imageLine)."
            case .unprojectableObservation(let pointID, let imageLine): "COLMAP observation for point \(pointID) at images.txt line \(imageLine) cannot be projected."
            case .noTrackedObservations: "COLMAP model has no tracked observations with measurable pixel residuals."
            }
        }
    }

    struct Result: Sendable, Equatable, Codable {
        let registeredViewCount: Int
        let registeredImageNames: [String]
        let measuredImageNames: [String]
        let observationCountByImage: [String: Int]
        let cameraModel: String
        let cameraModelsByID: [Int: String]
        let cameraIDsByImageName: [String: Int]
        let cameraSamples: [OrientationCameraSample]
        let pointCount: Int
        let observationCount: Int
        let pointTrackTopologySHA256: String
        let meanPixelResidual: Double
        let medianPixelResidual: Double
        let p90PixelResidual: Double
        let provenance: String
    }

    private struct Point3 { let x, y, z: Double }
    private struct ObservationKey: Hashable { let imageID, point2DIndex: Int }
    private struct PointRecord { let position: Point3; let track: [ObservationKey] }
    private struct ParsedPoints { let records: [Int64: PointRecord]; let trackOwners: [ObservationKey: Int64] }
    private struct ParsedCameras {
        let records: [Int: Camera]
        let modelsByID: [Int: String]
        let verticalFOVsByID: [Int: Double]
        let firstModel: String
    }
    private struct Observation {
        let pointID: Int64
        let imageID: Int
        let point2DIndex: Int
        let pixelResidual: Double
        let cameraToPointDistance: Double
        let angularResidualRadians: Double
    }

    private struct Pose {
        let rotationWorldToCamera: OrientationMatrix3
        let translation: OrientationVector3

        init?(qw: Double, qx: Double, qy: Double, qz: Double, tx: Double, ty: Double, tz: Double) {
            let norm = sqrt(qw * qw + qx * qx + qy * qy + qz * qz)
            guard norm.isFinite, norm > 0, tx.isFinite, ty.isFinite, tz.isFinite else { return nil }
            let (w, x, y, z) = (qw / norm, qx / norm, qy / norm, qz / norm)
            rotationWorldToCamera = OrientationMatrix3(
                rows: OrientationVector3(x: 1 - 2 * (y * y + z * z), y: 2 * (x * y - z * w), z: 2 * (x * z + y * w)),
                OrientationVector3(x: 2 * (x * y + z * w), y: 1 - 2 * (x * x + z * z), z: 2 * (y * z - x * w)),
                OrientationVector3(x: 2 * (x * z - y * w), y: 2 * (y * z + x * w), z: 1 - 2 * (x * x + y * y))
            )
            translation = OrientationVector3(x: tx, y: ty, z: tz)
        }

        func cameraPoint(_ point: Point3) -> Point3? {
            let r = rotationWorldToCamera.applied(to: OrientationVector3(x: point.x, y: point.y, z: point.z))
            let p = Point3(x: r.x + translation.x, y: r.y + translation.y, z: r.z + translation.z)
            return p.x.isFinite && p.y.isFinite && p.z.isFinite ? p : nil
        }
    }

    private struct Camera {
        enum Lens {
            case pinhole
            case radial(k1: Double, k2: Double)
            case openCV(k1: Double, k2: Double, p1: Double, p2: Double, rational: (Double, Double, Double, Double)?)
            case fisheye(k1: Double, k2: Double, k3: Double, k4: Double, prism: (Double, Double, Double, Double)?)
            case fov(omega: Double)
        }

        let fx, fy, cx, cy: Double
        let lens: Lens

        var conservativeFocalLength: Double { min(fx, fy) }

        func project(_ point: Point3) -> (x: Double, y: Double)? {
            let x = point.x / point.z
            let y = point.y / point.z
            guard x.isFinite, y.isFinite else { return nil }
            let r2 = x * x + y * y
            let u, v: Double
            switch lens {
            case .pinhole:
                (u, v) = (x, y)
            case .radial(let k1, let k2):
                let scale = 1 + k1 * r2 + k2 * r2 * r2
                (u, v) = (x * scale, y * scale)
            case .openCV(let k1, let k2, let p1, let p2, let rational):
                var scale = 1 + k1 * r2 + k2 * r2 * r2
                if let (k3, k4, k5, k6) = rational {
                    let r4 = r2 * r2
                    let r6 = r4 * r2
                    scale = (scale + k3 * r6) / (1 + k4 * r2 + k5 * r4 + k6 * r6)
                }
                u = x * scale + 2 * p1 * x * y + p2 * (r2 + 2 * x * x)
                v = y * scale + p1 * (r2 + 2 * y * y) + 2 * p2 * x * y
            case .fisheye(let k1, let k2, let k3, let k4, let prism):
                let r = sqrt(r2)
                let theta = atan(r)
                let t2 = theta * theta
                let angleScale = r > 1e-12 ? theta / r : 1
                let scale = angleScale * (1 + t2 * (k1 + t2 * (k2 + t2 * (k3 + t2 * k4))))
                if let (p1, p2, sx, sy) = prism {
                    // The prism and tangential terms act on the equidistant image.
                    let a = x * angleScale, b = y * angleScale
                    u = x * scale + 2 * p1 * a * b + p2 * (t2 + 2 * a * a) + sx * t2
                    v = y * scale + 2 * p2 * a * b + p1 * (t2 + 2 * b * b) + sy * t2
                } else {
                    (u, v) = (x * scale, y * scale)
                }
            case .fov(let omega):
                // Match COLMAP's series at zero distortion and at the optical axis.
                let scale: Double
                if omega * omega < 1e-4 {
                    scale = 1 + omega * omega * (r2 / 3 - 1 / 12.0)
                } else {
                    let k = 2 * tan(omega / 2)
                    let r = sqrt(r2)
                    scale = r2 < 1e-4 ? k / omega * (1 - r2 * k * k / 3) : atan(k * r) / (omega * r)
                }
                (u, v) = (x * scale, y * scale)
            }
            let pixel = (fx * u + cx, fy * v + cy)
            return pixel.0.isFinite && pixel.1.isFinite ? pixel : nil
        }
    }

    static func analyze(modelDirectory: URL) throws -> Result {
        guard let snapshot = try? GeometryModelSnapshot.capture(in: modelDirectory) else {
            return try measure(modelDirectory: modelDirectory)
        }
        let key = MeasurementMemo.Key(modelHashes: snapshot.modelHashes, scope: .residualsOnly)
        if let cached = MeasurementMemo.shared.residuals(for: key) {
            try GeometryModelSnapshot.validate(snapshot, at: modelDirectory)
            return cached
        }
        let result = try measure(modelDirectory: modelDirectory)
        try GeometryModelSnapshot.validate(snapshot, at: modelDirectory)
        MeasurementMemo.shared.store(residuals: result, outcome: .notEvaluated, for: key)
        return result
    }

    private static func measure(modelDirectory: URL) throws -> Result {
        let stream = try ObservationStream(modelDirectory: modelDirectory)
        let statistics = ResidualStatistics(expectedCount: stream.expectedObservationCount)
        while let observation = try stream.next() {
            statistics.add(observation.pixelResidual)
        }
        return try makeResult(stream: stream, statistics: statistics)
    }

    final class MeasurementMemo: @unchecked Sendable {
        enum CacheScope: Hashable, Codable {
            case residualsOnly
            case conditioning(maxRayPairEvaluations: Int)

            var identityLine: String {
                switch self {
                case .residualsOnly:
                    "scope=residualsOnly"
                case .conditioning(let maxRayPairEvaluations):
                    "scope=conditioning:\(maxRayPairEvaluations)"
                }
            }
        }

        enum ConditioningOutcome {
            case notEvaluated
            case succeeded(GeometryConditioningMeasurement, viewSummary: ViewEvidence.ResidualSummary?)
            case failed(Swift.Error, viewSummary: ViewEvidence.ResidualSummary?)
        }

        struct Key: Hashable, Codable {
            var modelHashes: [String: String]
            var scope: CacheScope
        }

        private struct Entry: Codable {
            var key: Key
            var residuals: Result
            var outcome: ConditioningOutcome

            private enum CodingKeys: String, CodingKey {
                case key, residuals, measurement, viewResidualSummary
            }

            init(key: Key, residuals: Result, outcome: ConditioningOutcome) {
                self.key = key
                self.residuals = residuals
                self.outcome = outcome
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                key = try container.decode(Key.self, forKey: .key)
                residuals = try container.decode(Result.self, forKey: .residuals)
                let measurement = try container.decodeIfPresent(
                    GeometryConditioningMeasurement.self,
                    forKey: .measurement
                )
                let viewSummary = try container.decodeIfPresent(
                    ViewEvidence.ResidualSummary.self,
                    forKey: .viewResidualSummary
                )
                if let measurement {
                    outcome = .succeeded(measurement, viewSummary: viewSummary)
                } else if viewSummary != nil {
                    throw DecodingError.dataCorruptedError(
                        forKey: .viewResidualSummary,
                        in: container,
                        debugDescription: "Cached view residual summary requires a conditioning measurement."
                    )
                } else {
                    outcome = .notEvaluated
                }
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(key, forKey: .key)
                try container.encode(residuals, forKey: .residuals)
                switch outcome {
                case .notEvaluated:
                    break
                case let .succeeded(measurement, viewSummary):
                    try container.encode(measurement, forKey: .measurement)
                    try container.encodeIfPresent(viewSummary, forKey: .viewResidualSummary)
                case .failed:
                    throw EncodingError.invalidValue(
                        outcome,
                        EncodingError.Context(
                            codingPath: encoder.codingPath,
                            debugDescription: "Failed conditioning outcomes are cached in memory only."
                        )
                    )
                }
            }
        }

        static let shared = MeasurementMemo()
        static let capacity = 8
        static let persistedFormat = 2

        private let lock = NSLock()
        private var entries: [Entry] = []
        private var directory: URL?

        func persist(in directory: URL?) { lock.withLock { self.directory = directory } }
        func residuals(for key: Key) -> Result? {
            entry(for: key)?.residuals
        }
        func removeAll() { lock.withLock { entries.removeAll() } }

        fileprivate func conditioning(
            for key: Key,
            includeViewEvidence: Bool
        ) -> (Result, Swift.Result<GeometryConditioningMeasurement, Swift.Error>, ViewEvidence.ResidualSummary?)? {
            guard let entry = entry(for: key) else { return nil }
            switch entry.outcome {
            case .notEvaluated:
                return nil
            case let .succeeded(measurement, viewSummary):
                guard !includeViewEvidence || viewSummary != nil else { return nil }
                return (entry.residuals, .success(measurement), viewSummary)
            case let .failed(failure, viewSummary):
                guard !includeViewEvidence || viewSummary != nil else { return nil }
                return (entry.residuals, .failure(failure), viewSummary)
            }
        }

        fileprivate func store(
            residuals: Result,
            outcome: ConditioningOutcome,
            for key: Key
        ) {
            let entry = Entry(key: key, residuals: residuals, outcome: outcome)
            let isPersistable: Bool
            switch outcome {
            case .notEvaluated, .succeeded:
                isPersistable = true
            case .failed:
                isPersistable = false
            }
            let file = lock.withLock { () -> URL? in
                remember(entry)
                return isPersistable ? fileURL(for: key) : nil
            }
            guard let file else { return }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(entry).write(to: file, options: .atomic)
            } catch {
            }
        }

        private func entry(for key: Key) -> Entry? {
            let (found, file) = lock.withLock { (entries.first { $0.key == key }, fileURL(for: key)) }
            if let found { return found }
            guard let file,
                  let data = try? Data(contentsOf: file),
                  let stored = try? PropertyListDecoder().decode(Entry.self, from: data),
                  stored.key == key else { return nil }
            lock.withLock { remember(stored) }
            return stored
        }

        private func remember(_ entry: Entry) {
            entries.removeAll { $0.key == entry.key }
            entries.insert(entry, at: 0)
            if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
        }

        private func fileURL(for key: Key) -> URL? {
            guard let directory else { return nil }
            let identity = key.modelHashes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
                + "\n\(key.scope.identityLine)"
                + "\nformat=\(Self.persistedFormat)"
            let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            return directory.appendingPathComponent(name + ".plist")
        }
    }

    struct ViewResiduals: Sendable, Equatable {
        let residualsByImageName: [String: [Double]]
        let registeredImageNames: [String]
    }

    static func viewResiduals(modelDirectory: URL, checkCancellation: () throws -> Void = {}) throws -> ViewResiduals {
        let stream = try ObservationStream(modelDirectory: modelDirectory, checkCancellation: checkCancellation)
        var residualsByImageID: [Int: [Double]] = [:]
        while let observation = try stream.next(checkCancellation: checkCancellation) {
            residualsByImageID[observation.imageID, default: []].append(observation.pixelResidual)
        }
        var residualsByImageName: [String: [Double]] = [:]
        for (imageID, residuals) in residualsByImageID {
            guard let name = stream.registeredImageNamesByID[imageID] else { continue }
            residualsByImageName[name] = residuals
        }
        return ViewResiduals(
            residualsByImageName: residualsByImageName,
            registeredImageNames: stream.registeredImageNamesByID.values.sorted()
        )
    }

    static func cameraModels(modelDirectory: URL, checkCancellation: () throws -> Void = {}) throws -> [Int: String] {
        try parseCameras(at: modelDirectory.appendingPathComponent("cameras.txt"), checkCancellation: checkCancellation).modelsByID
    }

    static func analyzeConditioning(
        modelDirectory: URL,
        maximumRayPairEvaluations: Int = GeometryConditioningArtifact.defaultMaximumRayPairEvaluations,
        includeViewEvidence: Bool = false,
        checkCancellation: () throws -> Void = {}
    ) throws -> GeometryConditioningAnalysis {
        let analysis = try measureConditioning(
            modelDirectory: modelDirectory,
            maximumRayPairEvaluations: maximumRayPairEvaluations,
            includeViewEvidence: includeViewEvidence,
            checkCancellation: checkCancellation
        )
        return GeometryConditioningAnalysis(
            residuals: analysis.residuals,
            measurement: try analysis.measurement.get(),
            modelSnapshot: analysis.snapshot,
            maximumRayPairEvaluations: maximumRayPairEvaluations,
            viewResidualSummary: analysis.viewResidualSummary
        )
    }

    static func analyzeConvertedMappingModel(modelDirectory: URL, checkCancellation: () throws -> Void = {}) throws -> Result {
        try measureConditioning(
            modelDirectory: modelDirectory,
            maximumRayPairEvaluations: GeometryConditioningArtifact.defaultMaximumRayPairEvaluations,
            includeViewEvidence: true,
            checkCancellation: checkCancellation
        ).residuals
    }

    private struct ConditioningResult {
        let residuals: Result
        let measurement: Swift.Result<GeometryConditioningMeasurement, Swift.Error>
        let snapshot: GeometryModelSnapshot.Verified
        let viewResidualSummary: ViewEvidence.ResidualSummary?
    }

    private static func measureConditioning(
        modelDirectory: URL,
        maximumRayPairEvaluations: Int,
        includeViewEvidence: Bool,
        checkCancellation: () throws -> Void
    ) throws -> ConditioningResult {
        guard maximumRayPairEvaluations > 0 else {
            throw GeometryConditioningFailure.rayPairWorkLimitExceeded(maximum: maximumRayPairEvaluations)
        }
        try checkCancellation()
        let snapshot = try GeometryModelSnapshot.capture(in: modelDirectory, checkCancellation: checkCancellation)
        let key = MeasurementMemo.Key(
            modelHashes: snapshot.modelHashes,
            scope: .conditioning(maxRayPairEvaluations: maximumRayPairEvaluations)
        )
        if let (residuals, measurement, viewResidualSummary) = MeasurementMemo.shared.conditioning(
            for: key,
            includeViewEvidence: includeViewEvidence
        ) {
            try GeometryModelSnapshot.validate(snapshot, at: modelDirectory)
            return ConditioningResult(
                residuals: residuals,
                measurement: measurement,
                snapshot: snapshot,
                viewResidualSummary: includeViewEvidence ? viewResidualSummary : nil
            )
        }
        let stream = try ObservationStream(
            modelDirectory: modelDirectory,
            includeViewEvidence: includeViewEvidence,
            collectAngularResiduals: true,
            checkCancellation: checkCancellation
        )
        let statistics = ResidualStatistics(expectedCount: stream.expectedObservationCount)
        var cameraToPointDistances: [Double] = []
        cameraToPointDistances.reserveCapacity(stream.expectedObservationCount)
        while let observation = try stream.next(checkCancellation: checkCancellation) {
            statistics.add(observation.pixelResidual)
            cameraToPointDistances.append(observation.cameraToPointDistance)
        }
        let residuals = try makeResult(stream: stream, statistics: statistics, checkCancellation: checkCancellation)
        let measurement: Swift.Result<GeometryConditioningMeasurement, Swift.Error>
        do {
            measurement = .success(try stream.conditioningMeasurement(
                cameraToPointDistances: &cameraToPointDistances,
                maximumRayPairEvaluations: maximumRayPairEvaluations,
                checkCancellation: checkCancellation
            ))
        } catch let error as GeometryConditioningFailure {
            measurement = .failure(error)
        } catch let error as Error {
            measurement = .failure(error)
        }
        try checkCancellation()
        try GeometryModelSnapshot.validate(snapshot, at: modelDirectory)
        let viewResidualSummary = stream.viewResidualSummary(registeredImageNames: residuals.registeredImageNames)
        let outcome: MeasurementMemo.ConditioningOutcome
        switch measurement {
        case .success(let value):
            outcome = .succeeded(value, viewSummary: viewResidualSummary)
        case .failure(let error):
            outcome = .failed(error, viewSummary: viewResidualSummary)
        }
        MeasurementMemo.shared.store(residuals: residuals, outcome: outcome, for: key)
        return ConditioningResult(
            residuals: residuals,
            measurement: measurement,
            snapshot: snapshot,
            viewResidualSummary: viewResidualSummary
        )
    }

    private static func makeResult(
        stream: ObservationStream,
        statistics: ResidualStatistics,
        checkCancellation: () throws -> Void = {}
    ) throws -> Result {
        guard let summary = statistics.finish() else { throw Error.noTrackedObservations }
        let topologySHA256 = try stream.pointTrackTopologySHA256(checkCancellation: checkCancellation)
        let registeredImageNames = stream.registeredImageNamesByID.values.sorted()
        return Result(
            registeredViewCount: registeredImageNames.count,
            registeredImageNames: registeredImageNames,
            measuredImageNames: stream.observationCountByImage.keys.sorted(),
            observationCountByImage: stream.observationCountByImage,
            cameraModel: stream.cameraModel,
            cameraModelsByID: stream.cameraModelsByID,
            cameraIDsByImageName: stream.cameraIDsByImageName,
            cameraSamples: stream.cameraSamplesByID.keys.sorted().compactMap { stream.cameraSamplesByID[$0] },
            pointCount: stream.pointCount,
            observationCount: summary.count,
            pointTrackTopologySHA256: topologySHA256,
            meanPixelResidual: summary.mean,
            medianPixelResidual: summary.median,
            p90PixelResidual: summary.p90,
            provenance: "colmap-text-tracks-v1"
        )
    }

    private static func parseCameras(at url: URL, checkCancellation: () throws -> Void = {}) throws -> ParsedCameras {
        let reader = try makeReader(at: url, maximumBytes: ColmapTextFileLimits.cameras)
        var cameras: [Int: Camera] = [:]
        var modelsByID: [Int: String] = [:]
        var verticalFOVsByID: [Int: Double] = [:]
        var firstModel: String?
        var lineCount = 0
        while let rawLine = try nextLine(from: reader, checkCancellation: checkCancellation) {
            lineCount += 1
            if lineCount.isMultiple(of: 4_096) { try checkCancellation() }
            let line = rawLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            var fields = TokenScanner(line)
            guard let idField = fields.next(),
                  let modelField = fields.next(),
                  let widthField = fields.next(),
                  let heightField = fields.next(),
                  let id = Int(idField), id > 0,
                  let width = Int(widthField), width > 0,
                  let height = Int(heightField), height > 0,
                  cameras[id] == nil else {
                throw Error.malformedRecord(file: "cameras.txt", line: rawLine.number)
            }
            let model = String(modelField)
            var parameters: [Double] = []
            while let field = fields.next() {
                guard let parameter = Double(field), parameter.isFinite else {
                    throw Error.malformedRecord(file: "cameras.txt", line: rawLine.number)
                }
                parameters.append(parameter)
            }
            let parsed = try camera(model: model, parameters: parameters, width: width, height: height, lineNumber: rawLine.number)
            cameras[id] = parsed
            modelsByID[id] = model
            verticalFOVsByID[id] = 2 * atan(Double(height) / (2 * parsed.fy))
            if firstModel == nil { firstModel = model }
        }
        guard let firstModel else { throw Error.malformedRecord(file: "cameras.txt", line: 0) }
        return ParsedCameras(records: cameras, modelsByID: modelsByID, verticalFOVsByID: verticalFOVsByID, firstModel: firstModel)
    }

    private static func camera(model: String, parameters: [Double], width: Int, height: Int, lineNumber: Int) throws -> Camera {
        guard let spec = ColmapModelReader.cameraModels.first(where: { $0.name == model }) else {
            throw Error.unsupportedCameraModel(model)
        }
        guard parameters.count == spec.parameterCount,
              let intrinsics = try? SparseSceneSnapshot.makeIntrinsics(
                model: model, width: width, height: height, parameters: parameters
              ) else {
            throw Error.malformedRecord(file: "cameras.txt", line: lineNumber)
        }
        let d = intrinsics.distortion
        let lens: Camera.Lens
        switch model {
        case "SIMPLE_PINHOLE", "PINHOLE":
            lens = .pinhole
        case "SIMPLE_RADIAL", "RADIAL":
            lens = .radial(k1: d[0], k2: d.count == 2 ? d[1] : 0)
        case "OPENCV", "FULL_OPENCV":
            let rational = d.count == 8 ? (d[4], d[5], d[6], d[7]) : nil
            lens = .openCV(k1: d[0], k2: d[1], p1: d[2], p2: d[3], rational: rational)
        case "SIMPLE_RADIAL_FISHEYE", "RADIAL_FISHEYE":
            lens = .fisheye(k1: d[0], k2: d.count == 2 ? d[1] : 0, k3: 0, k4: 0, prism: nil)
        case "OPENCV_FISHEYE":
            lens = .fisheye(k1: d[0], k2: d[1], k3: d[2], k4: d[3], prism: nil)
        case "THIN_PRISM_FISHEYE":
            lens = .fisheye(k1: d[0], k2: d[1], k3: d[4], k4: d[5], prism: (d[2], d[3], d[6], d[7]))
        case "FOV":
            lens = .fov(omega: d[0])
        default:
            throw Error.unsupportedCameraModel(model)
        }
        return Camera(fx: intrinsics.fx, fy: intrinsics.fy, cx: intrinsics.cx, cy: intrinsics.cy, lens: lens)
    }

    private static func parsePoints(at url: URL, checkCancellation: () throws -> Void = {}) throws -> ParsedPoints {
        let reader = try makeReader(at: url, maximumBytes: ColmapTextFileLimits.points)
        var points: [Int64: PointRecord] = [:]
        var trackOwners: [ObservationKey: Int64] = [:]
        var lineCount = 0
        var trackPairCount = 0
        while let rawLine = try nextLine(from: reader, checkCancellation: checkCancellation) {
            lineCount += 1
            if lineCount.isMultiple(of: 4_096) { try checkCancellation() }
            let line = rawLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            var fields = TokenScanner(line)
            guard let idField = fields.next(),
                  let xField = fields.next(), let yField = fields.next(), let zField = fields.next(),
                  let rField = fields.next(), let gField = fields.next(), let bField = fields.next(),
                  let errorField = fields.next(),
                  let id = Int64(idField), id > 0,
                  let x = Double(xField), x.isFinite,
                  let y = Double(yField), y.isFinite,
                  let z = Double(zField), z.isFinite,
                  let r = Int(rField), (0...255).contains(r),
                  let g = Int(gField), (0...255).contains(g),
                  let b = Int(bField), (0...255).contains(b),
                  let error = Double(errorField), error.isFinite, error >= 0 else {
                throw Error.malformedRecord(file: "points3D.txt", line: rawLine.number)
            }
            guard points[id] == nil else { throw Error.duplicatePoint(id) }

            var track: [ObservationKey] = []
            while let imageIDField = fields.next() {
                guard let point2DIndexField = fields.next(),
                      let imageID = Int(imageIDField), imageID > 0,
                      let point2DIndex = Int(point2DIndexField), point2DIndex >= 0 else {
                    throw Error.malformedRecord(file: "points3D.txt", line: rawLine.number)
                }
                let key = ObservationKey(imageID: imageID, point2DIndex: point2DIndex)
                guard trackOwners[key] == nil else {
                    throw Error.duplicateTrack(imageID: imageID, point2DIndex: point2DIndex)
                }
                trackOwners[key] = id
                track.append(key)
                trackPairCount += 1
                if trackPairCount.isMultiple(of: 4_096) { try checkCancellation() }
            }
            guard !track.isEmpty else { throw Error.malformedRecord(file: "points3D.txt", line: rawLine.number) }
            points[id] = PointRecord(position: Point3(x: x, y: y, z: z), track: track)
        }
        return ParsedPoints(records: points, trackOwners: trackOwners)
    }

    private static func makeReader(at url: URL, maximumBytes: Int) throws -> BoundedUTF8LineReader {
        do {
            return try BoundedUTF8LineReader(
                at: url,
                maximumBytes: maximumBytes,
                maximumLineBytes: min(maximumBytes, ColmapTextFileLimits.maximumLine)
            )
        } catch BoundedUTF8LineReader.Error.cannotOpen(let name, let code) where code == ENOENT {
            throw Error.missingFile(name)
        }
    }

    private static func nextLine(
        from reader: BoundedUTF8LineReader,
        checkCancellation: () throws -> Void = {}
    ) throws -> BoundedUTF8LineReader.Line? {
        do {
            return try reader.next(checkCancellation: checkCancellation)
        } catch BoundedUTF8LineReader.Error.invalidUTF8(let name) {
            throw Error.malformedTextFile(name)
        }
    }

    // String.split on a giant points3D.txt blew up memory for no reason, hence the ugly byte scanner
    private struct TokenScanner {
        private let text: String
        private let utf8: String.UTF8View
        private var index: String.Index

        init(_ text: String) {
            self.text = text
            utf8 = text.utf8
            index = text.startIndex
        }

        mutating func next() -> Substring? {
            while index < text.endIndex, isWhitespace(at: index) { advanceIndex() }
            guard index < text.endIndex else { return nil }
            let start = index
            while index < text.endIndex, !isWhitespace(at: index) { advanceIndex() }
            return text[start..<index]
        }

        private func isWhitespace(at index: String.Index) -> Bool {
            let byte = utf8[index]
            return byte < 0x80 ? (byte == 0x20 || (0x09...0x0D).contains(byte)) : text[index].isWhitespace
        }

        private mutating func advanceIndex() {
            if utf8[index] < 0x80 {
                let next = utf8.index(after: index)
                if next < utf8.endIndex, utf8[next] >= 0x80 {
                    text.formIndex(after: &index)
                } else {
                    index = next
                }
            } else {
                text.formIndex(after: &index)
            }
        }
    }

    private final class ObservationStream {
        private struct Header {
            let imageID: Int
            let imageName: String
            let lineNumber: Int
            let camera: Camera
            let pose: Pose
        }

        private struct ViewResidualCollector {
            var values: [Double] = []
            var statistics: [String: ViewEvidence.ViewResidualStatistics] = [:]
            var histogram = ViewEvidence.ResidualHistogram.Accumulator()

            mutating func finalizeImage(named name: String) {
                guard !values.isEmpty else { return }
                statistics[name] = ViewEvidence.ViewResidualStatistics(values)
                for value in values { histogram.add(value) }
                values.removeAll(keepingCapacity: true)
            }
        }

        let pointCount: Int
        let expectedObservationCount: Int
        let cameraModel: String
        let cameraModelsByID: [Int: String]
        private(set) var registeredImageNamesByID: [Int: String] = [:]
        private(set) var cameraIDsByImageName: [String: Int] = [:]
        private(set) var observationCountByImage: [String: Int] = [:]
        private(set) var cameraSamplesByID: [Int: OrientationCameraSample] = [:]
        private var angularResidualByObservation: [ObservationKey: Double] = [:]
        private var viewResidualCollector: ViewResidualCollector?
        private let collectAngularResiduals: Bool

        private let reader: BoundedUTF8LineReader
        private let points: [Int64: PointRecord]
        private let cameras: [Int: Camera]
        private let verticalFOVsByID: [Int: Double]
        private var unverifiedTracks: [ObservationKey: Int64]
        private var registeredImageNames = Set<String>()
        private enum State {
            case awaitingImage
            case readingObservations(header: Header, fields: TokenScanner, lineNumber: Int, point2DIndex: Int)
            case finished
        }

        private var state: State = .awaitingImage
        private var scannedImageLineCount = 0
        private var scannedObservationTripleCount = 0

        init(
            modelDirectory: URL,
            includeViewEvidence: Bool = false,
            collectAngularResiduals: Bool = false,
            checkCancellation: () throws -> Void = {}
        ) throws {
            let parsedCameras = try ColmapResidualAnalyzer.parseCameras(
                at: modelDirectory.appendingPathComponent("cameras.txt"),
                checkCancellation: checkCancellation
            )
            let parsedPoints = try ColmapResidualAnalyzer.parsePoints(
                at: modelDirectory.appendingPathComponent("points3D.txt"),
                checkCancellation: checkCancellation
            )
            points = parsedPoints.records
            unverifiedTracks = parsedPoints.trackOwners
            pointCount = parsedPoints.records.count
            expectedObservationCount = parsedPoints.trackOwners.count
            reader = try ColmapResidualAnalyzer.makeReader(
                at: modelDirectory.appendingPathComponent("images.txt"),
                maximumBytes: ColmapTextFileLimits.images
            )
            cameras = parsedCameras.records
            verticalFOVsByID = parsedCameras.verticalFOVsByID
            cameraModelsByID = parsedCameras.modelsByID
            cameraModel = parsedCameras.firstModel
            self.collectAngularResiduals = collectAngularResiduals
            if includeViewEvidence { viewResidualCollector = ViewResidualCollector() }
        }

        func next(checkCancellation: () throws -> Void = {}) throws -> Observation? {
            while true {
                switch state {
                case .finished:
                    return nil
                case .awaitingImage:
                    guard try beginNextImage(checkCancellation: checkCancellation) else { return nil }
                case .readingObservations(let header, var fields, let observationLineNumber, let currentPoint2DIndex):
                    guard let observedXField = fields.next() else {
                        try finalizeCurrentImage(header: header)
                        state = .awaitingImage
                        continue
                    }
                    guard let observedYField = fields.next(),
                          let pointIDField = fields.next(),
                          let observedX = Double(observedXField), observedX.isFinite,
                          let observedY = Double(observedYField), observedY.isFinite,
                          let pointID = Int64(pointIDField), pointID >= -1 else {
                        throw Error.malformedRecord(file: "images.txt", line: observationLineNumber)
                    }
                    state = .readingObservations(
                        header: header,
                        fields: fields,
                        lineNumber: observationLineNumber,
                        point2DIndex: currentPoint2DIndex + 1
                    )
                    scannedObservationTripleCount += 1
                    if scannedObservationTripleCount.isMultiple(of: 4_096) { try checkCancellation() }
                    if pointID == -1 { continue }

                    let key = ObservationKey(imageID: header.imageID, point2DIndex: currentPoint2DIndex)
                    guard let point = points[pointID] else { throw Error.missingPoint(pointID) }
                    guard unverifiedTracks.removeValue(forKey: key) == pointID else {
                        throw Error.inconsistentTrack(pointID: pointID, imageID: header.imageID, point2DIndex: currentPoint2DIndex)
                    }
                    guard let cameraPoint = header.pose.cameraPoint(point.position) else {
                        throw Error.unprojectableObservation(pointID: pointID, imageLine: header.lineNumber)
                    }
                    guard cameraPoint.z > 1e-12 else {
                        throw Error.nonPositiveDepthObservation(pointID: pointID, imageLine: header.lineNumber)
                    }
                    guard let projected = header.camera.project(cameraPoint) else {
                        throw Error.unprojectableObservation(pointID: pointID, imageLine: header.lineNumber)
                    }
                    let residual = hypot(projected.x - observedX, projected.y - observedY)
                    guard residual.isFinite else {
                        throw Error.unprojectableObservation(pointID: pointID, imageLine: header.lineNumber)
                    }
                    observationCountByImage[header.imageName, default: 0] += 1
                    viewResidualCollector?.values.append(residual)
                    let angularResidual = collectAngularResiduals
                        ? atan(residual / header.camera.conservativeFocalLength)
                        : 0
                    if collectAngularResiduals {
                        angularResidualByObservation[key] = angularResidual
                    }
                    return Observation(
                        pointID: pointID,
                        imageID: header.imageID,
                        point2DIndex: currentPoint2DIndex,
                        pixelResidual: residual,
                        cameraToPointDistance: hypot(hypot(cameraPoint.x, cameraPoint.y), cameraPoint.z),
                        angularResidualRadians: angularResidual
                    )
                }
            }
        }

        private func beginNextImage(checkCancellation: () throws -> Void) throws -> Bool {
            while let rawLine = try nextImageLine(checkCancellation: checkCancellation) {
                let line = rawLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") { continue }
                var fields = TokenScanner(line)
                guard let idF = fields.next(),
                      let qwF = fields.next(), let qxF = fields.next(), let qyF = fields.next(), let qzF = fields.next(),
                      let txF = fields.next(), let tyF = fields.next(), let tzF = fields.next(),
                      let camF = fields.next(), let nameF = fields.next(),
                      let imageID = Int(idF), imageID > 0,
                      let qw = Double(qwF), let qx = Double(qxF), let qy = Double(qyF), let qz = Double(qzF),
                      let tx = Double(txF), let ty = Double(tyF), let tz = Double(tzF),
                      let cameraID = Int(camF), cameraID > 0, let camera = cameras[cameraID],
                      let pose = Pose(qw: qw, qx: qx, qy: qy, qz: qz, tx: tx, ty: ty, tz: tz) else {
                    throw Error.malformedRecord(file: "images.txt", line: rawLine.number)
                }
                let imageName = String(line[nameF.startIndex...])
                guard registeredImageNamesByID[imageID] == nil else { throw Error.duplicateImage(imageID) }
                guard registeredImageNames.insert(imageName).inserted else { throw Error.duplicateImageName(imageName) }
                guard let observations = try nextImageLine(checkCancellation: checkCancellation) else {
                    throw Error.malformedRecord(file: "images.txt", line: rawLine.number)
                }
                registeredImageNamesByID[imageID] = imageName
                cameraIDsByImageName[imageName] = cameraID
                let header = Header(imageID: imageID, imageName: imageName, lineNumber: rawLine.number, camera: camera, pose: pose)
                state = .readingObservations(
                    header: header,
                    fields: TokenScanner(observations.text),
                    lineNumber: observations.number,
                    point2DIndex: 0
                )
                return true
            }
            state = .finished
            if let (key, pointID) = unverifiedTracks.first {
                throw Error.inconsistentTrack(pointID: pointID, imageID: key.imageID, point2DIndex: key.point2DIndex)
            }
            return false
        }

        private func nextImageLine(checkCancellation: () throws -> Void) throws -> BoundedUTF8LineReader.Line? {
            let line = try ColmapResidualAnalyzer.nextLine(from: reader, checkCancellation: checkCancellation)
            if line != nil {
                scannedImageLineCount += 1
                if scannedImageLineCount.isMultiple(of: 4_096) { try checkCancellation() }
            }
            return line
        }

        private func finalizeCurrentImage(header: Header) throws {
            guard cameraSamplesByID[header.imageID] == nil else { throw Error.duplicateImage(header.imageID) }
            cameraSamplesByID[header.imageID] = OrientationCameraSample(
                imageName: header.imageName,
                rotationWorldToCamera: header.pose.rotationWorldToCamera,
                translation: header.pose.translation,
                trackedObservationCount: observationCountByImage[header.imageName] ?? 0,
                verticalFOVRadians: cameraIDsByImageName[header.imageName].flatMap { verticalFOVsByID[$0] }
            )
            viewResidualCollector?.finalizeImage(named: header.imageName)
        }

        func viewResidualSummary(registeredImageNames: [String]) -> ViewEvidence.ResidualSummary? {
            viewResidualCollector.map {
                ViewEvidence.ResidualSummary(
                    registeredImageNames: registeredImageNames,
                    statisticsByImageName: $0.statistics,
                    histogram: $0.histogram.finish()
                )
            }
        }

        private static let pointTopologyTag = Array("EasySplat COLMAP point-track point v1".utf8)
        private static let closureTopologyTag = Array("EasySplat COLMAP point-track closure v1".utf8)

        func pointTrackTopologySHA256(checkCancellation: () throws -> Void) throws -> String {
            guard case .finished = state, unverifiedTracks.isEmpty else { throw Error.noTrackedObservations }
            struct NamedObservation { let imageNameBytes: Data; let point2DIndex: UInt64 }

            var pointHashes: [Data] = []
            pointHashes.reserveCapacity(points.count)
            let imageNameBytesByID = registeredImageNamesByID.mapValues { Data($0.utf8) }
            var encodedObservationCount = 0
            for (pointOffset, (pointID, point)) in points.enumerated() {
                if pointOffset > 0, pointOffset.isMultiple(of: 4_096) { try checkCancellation() }
                var observations: [NamedObservation] = []
                observations.reserveCapacity(point.track.count)
                for key in point.track {
                    guard let imageNameBytes = imageNameBytesByID[key.imageID] else {
                        throw Error.inconsistentTrack(pointID: pointID, imageID: key.imageID, point2DIndex: key.point2DIndex)
                    }
                    observations.append(NamedObservation(imageNameBytes: imageNameBytes, point2DIndex: UInt64(key.point2DIndex)))
                    encodedObservationCount += 1
                    if encodedObservationCount.isMultiple(of: 4_096) { try checkCancellation() }
                }
                observations.sort {
                    $0.imageNameBytes != $1.imageNameBytes
                        ? $0.imageNameBytes.lexicographicallyPrecedes($1.imageNameBytes)
                        : $0.point2DIndex < $1.point2DIndex
                }
                var pointHasher = SHA256()
                Self.updateTopologyField(Self.pointTopologyTag, in: &pointHasher)
                Self.updateTopologyIntegerField(UInt64(observations.count), in: &pointHasher)
                for obs in observations {
                    Self.updateTopologyField(obs.imageNameBytes, in: &pointHasher)
                    Self.updateTopologyIntegerField(obs.point2DIndex, in: &pointHasher)
                }
                pointHashes.append(Data(pointHasher.finalize()))
            }
            guard encodedObservationCount == expectedObservationCount else { throw Error.noTrackedObservations }

            try checkCancellation()
            pointHashes.sort { $0.lexicographicallyPrecedes($1) }
            var closureHasher = SHA256()
            Self.updateTopologyField(Self.closureTopologyTag, in: &closureHasher)
            Self.updateTopologyIntegerField(UInt64(pointHashes.count), in: &closureHasher)
            Self.updateTopologyIntegerField(UInt64(encodedObservationCount), in: &closureHasher)
            for (index, pointHash) in pointHashes.enumerated() {
                if (index + 1).isMultiple(of: 4_096) { try checkCancellation() }
                Self.updateTopologyField(pointHash, in: &closureHasher)
            }
            return closureHasher.finalize().map { String(format: "%02x", $0) }.joined()
        }

        private static func updateTopologyField(_ bytes: [UInt8], in hasher: inout SHA256) {
            updateTopologyInteger(UInt64(bytes.count), in: &hasher)
            bytes.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        }

        private static func updateTopologyField(_ field: Data, in hasher: inout SHA256) {
            updateTopologyInteger(UInt64(field.count), in: &hasher)
            hasher.update(data: field)
        }

        private static func updateTopologyIntegerField(_ value: UInt64, in hasher: inout SHA256) {
            updateTopologyInteger(UInt64(MemoryLayout<UInt64>.size), in: &hasher)
            updateTopologyInteger(value, in: &hasher)
        }

        private static func updateTopologyInteger(_ value: UInt64, in hasher: inout SHA256) {
            var encoded = value.bigEndian
            withUnsafeBytes(of: &encoded) { hasher.update(bufferPointer: $0) }
        }

        func conditioningMeasurement(
            cameraToPointDistances: inout [Double],
            maximumRayPairEvaluations: Int,
            checkCancellation: () throws -> Void
        ) throws -> GeometryConditioningMeasurement {
            guard case .finished = state,
                  cameraToPointDistances.count == expectedObservationCount,
                  !cameraToPointDistances.isEmpty,
                  cameraSamplesByID.count == registeredImageNamesByID.count else {
                throw Error.noTrackedObservations
            }
            let orderedPointIDs = points.keys.sorted()
            var trackLengths: [Int] = []
            trackLengths.reserveCapacity(orderedPointIDs.count)
            for pointID in orderedPointIDs {
                guard let point = points[pointID] else { continue }
                let distinctCount = Set(point.track.map(\.imageID)).count
                guard distinctCount >= 2 else {
                    throw GeometryConditioningFailure.insufficientDistinctTrackViews(
                        pointID: pointID,
                        distinctViewCount: distinctCount
                    )
                }
                trackLengths.append(distinctCount)
            }

            let cameraCenters = cameraSamplesByID.keys.sorted().compactMap { cameraSamplesByID[$0]?.centerInWorld }
            // if someone stands in one spot spinning like a lighthouse colmap still calls it "registered"
            // with basically zero baseline and 3DGS turns it into flat soup, check ray parallax first!
            let medianDepth = Self.median(&cameraToPointDistances)
            var totalPairEvaluations = 0
            var cameraPairEvaluations = 0
            let centerMergeToleranceRatio = 1e-5
            let clusteredCenters = try Self.effectiveCameraCenters(
                cameraCenters,
                mergeTolerance: medianDepth * centerMergeToleranceRatio,
                maximumEvaluations: maximumRayPairEvaluations,
                totalEvaluationCount: &totalPairEvaluations,
                cameraEvaluationCount: &cameraPairEvaluations,
                checkCancellation: checkCancellation
            )
            let nearestBaselines: [Double]
            if let unmerged = clusteredCenters.unmergedNearestDistances {
                nearestBaselines = unmerged
            } else {
                nearestBaselines = try Self.pairwiseDistances(
                    clusteredCenters.centers,
                    mergeTolerance: nil,
                    maximumEvaluations: maximumRayPairEvaluations,
                    totalEvaluationCount: &totalPairEvaluations,
                    cameraEvaluationCount: &cameraPairEvaluations,
                    checkCancellation: checkCancellation
                ).nearestDistances
            }
            let baselineRatio = Self.nearestRankPercentile(nearestBaselines.map { $0 / medianDepth }, percentile: 0.10)
            let cameraEigenvalues = try Self.normalizedCovarianceEigenvalues(cameraCenters, winsorizeAtP99: false)
            let pointPositions = orderedPointIDs.compactMap { id -> OrientationVector3? in
                guard let p = points[id]?.position else { return nil }
                return OrientationVector3(x: p.x, y: p.y, z: p.z)
            }
            let pointEigenvalues = try Self.normalizedCovarianceEigenvalues(pointPositions, winsorizeAtP99: true)

            var pointCounts = [0, 0, 0]
            var observationCounts = [0, 0, 0]
            var numericallyConditionedPointCount = 0
            var numericallyConditionedObservationCount = 0
            var adaptiveThresholdDegrees: [Double] = []
            adaptiveThresholdDegrees.reserveCapacity(orderedPointIDs.count)
            var rayPairEvaluations = 0
            let fixedThresholds = [1.5, 2.0, 3.0].map { $0 * Double.pi / 180 }
            let (fixedThreshold0, fixedThreshold1, fixedThreshold2) = (fixedThresholds[0], fixedThresholds[1], fixedThresholds[2])
            let numericalAngularFloor = 0.05 * Double.pi / 180
            let residualUncertaintyMultiplier = 3.0
            var rays: [OrientationVector3] = []
            var angularResiduals: [Double] = []
            var fixedSupport0: [Bool] = []
            var fixedSupport1: [Bool] = []
            var fixedSupport2: [Bool] = []
            var adaptiveSupport: [Bool] = []

            func resetFlags(_ flags: inout [Bool], count: Int) {
                flags.removeAll(keepingCapacity: true)
                flags.append(contentsOf: repeatElement(false, count: count))
            }

            for (pointIndex, pointID) in orderedPointIDs.enumerated() {
                if pointIndex.isMultiple(of: 1_024) { try checkCancellation() }
                guard let point = points[pointID] else { continue }
                let position = OrientationVector3(x: point.position.x, y: point.position.y, z: point.position.z)
                let trackCount = point.track.count
                rays.removeAll(keepingCapacity: true)
                if rays.capacity < trackCount { rays.reserveCapacity(trackCount) }
                for key in point.track {
                    guard let center = cameraSamplesByID[key.imageID]?.centerInWorld,
                          let ray = (position - center).normalized else {
                        throw Error.unprojectableObservation(pointID: pointID, imageLine: 0)
                    }
                    rays.append(ray)
                }
                angularResiduals.removeAll(keepingCapacity: true)
                if angularResiduals.capacity < trackCount { angularResiduals.reserveCapacity(trackCount) }
                for key in point.track {
                    guard let r = angularResidualByObservation[key], r.isFinite, r >= 0 else {
                        throw Error.inconsistentTrack(pointID: pointID, imageID: key.imageID, point2DIndex: key.point2DIndex)
                    }
                    angularResiduals.append(r)
                }
                let adaptivePointThreshold = max(
                    numericalAngularFloor,
                    residualUncertaintyMultiplier * Self.nearestRankPercentile(angularResiduals, percentile: 0.90)
                )
                adaptiveThresholdDegrees.append(adaptivePointThreshold * 180 / Double.pi)
                resetFlags(&fixedSupport0, count: trackCount)
                resetFlags(&fixedSupport1, count: trackCount)
                resetFlags(&fixedSupport2, count: trackCount)
                resetFlags(&adaptiveSupport, count: trackCount)
                var maximumRaySeparation = 0.0
                for first in 1..<trackCount {
                    for second in 0..<first {
                        totalPairEvaluations += 1
                        rayPairEvaluations += 1
                        guard totalPairEvaluations <= maximumRayPairEvaluations else {
                            throw GeometryConditioningFailure.rayPairWorkLimitExceeded(maximum: maximumRayPairEvaluations)
                        }
                        if totalPairEvaluations.isMultiple(of: 4_096) { try checkCancellation() }
                        let separation = acos(min(1, max(0, abs(rays[first].dot(rays[second])))))
                        maximumRaySeparation = max(maximumRaySeparation, separation)
                        if separation >= fixedThreshold0 {
                            fixedSupport0[first] = true
                            fixedSupport0[second] = true
                            if separation >= fixedThreshold1 {
                                fixedSupport1[first] = true
                                fixedSupport1[second] = true
                                if separation >= fixedThreshold2 {
                                    fixedSupport2[first] = true
                                    fixedSupport2[second] = true
                                }
                            }
                        }
                        let pairThreshold = max(
                            numericalAngularFloor,
                            residualUncertaintyMultiplier * max(angularResiduals[first], angularResiduals[second])
                        )
                        if separation >= pairThreshold {
                            adaptiveSupport[first] = true
                            adaptiveSupport[second] = true
                        }
                    }
                }
                let count0 = fixedSupport0.count { $0 }
                if count0 > 0 { pointCounts[0] += 1 }
                observationCounts[0] += count0
                let count1 = fixedSupport1.count { $0 }
                if count1 > 0 { pointCounts[1] += 1 }
                observationCounts[1] += count1
                let count2 = fixedSupport2.count { $0 }
                if count2 > 0 { pointCounts[2] += 1 }
                observationCounts[2] += count2
                if maximumRaySeparation >= adaptivePointThreshold { numericallyConditionedPointCount += 1 }
                numericallyConditionedObservationCount += adaptiveSupport.count { $0 }
            }

            let sortedTracks = trackLengths.sorted()
            var trackLengthDoubles = sortedTracks.map(Double.init)
            let sortedViewObs = registeredImageNamesByID.keys.sorted()
                .compactMap { registeredImageNamesByID[$0] }
                .map { observationCountByImage[$0, default: 0] }
                .sorted()
            var viewObsDoubles = sortedViewObs.map(Double.init)
            let measurement = GeometryConditioningMeasurement(
                pointCount: points.count,
                observationCount: expectedObservationCount,
                positiveDepthObservationCount: cameraToPointDistances.count,
                stronglyMeasuredViewCount: observationCountByImage.values.count {
                    $0 >= GeometryArtifactStore.minimumLearnedObservationsPerView
                },
                registeredViewCount: registeredImageNamesByID.count,
                perViewObservationMinimum: sortedViewObs.first ?? 0,
                perViewObservationP10: Self.nearestRankPercentile(sortedViewObs, percentile: 0.10),
                perViewObservationMedian: Self.median(&viewObsDoubles),
                perViewObservationP90: Self.nearestRankPercentile(sortedViewObs, percentile: 0.90),
                distinctTrackLengthMinimum: sortedTracks.first ?? 0,
                distinctTrackLengthP10: Self.nearestRankPercentile(sortedTracks, percentile: 0.10),
                distinctTrackLengthMedian: Self.median(&trackLengthDoubles),
                distinctTrackLengthP90: Self.nearestRankPercentile(sortedTracks, percentile: 0.90),
                pointsAtLeast1Point5Degrees: pointCounts[0],
                pointsAtLeast2Degrees: pointCounts[1],
                pointsAtLeast3Degrees: pointCounts[2],
                observationsAtLeast1Point5Degrees: observationCounts[0],
                observationsAtLeast2Degrees: observationCounts[1],
                observationsAtLeast3Degrees: observationCounts[2],
                medianObservedDepth: medianDepth,
                cameraBaselineToMedianDepthRatio: baselineRatio,
                effectiveCameraCenterCount: clusteredCenters.centers.count,
                largestCameraCenterClusterSize: clusteredCenters.largestClusterSize,
                cameraCenterMergeToleranceToMedianDepthRatio: centerMergeToleranceRatio,
                numericallyConditionedPointCount: numericallyConditionedPointCount,
                numericallyConditionedObservationCount: numericallyConditionedObservationCount,
                adaptiveParallaxThresholdMedianDegrees: Self.median(&adaptiveThresholdDegrees),
                adaptiveParallaxThresholdP90Degrees: Self.nearestRankPercentile(adaptiveThresholdDegrees, percentile: 0.90),
                cameraCenterEigenvalues: cameraEigenvalues,
                pointEigenvalues: pointEigenvalues,
                cameraPairEvaluationCount: cameraPairEvaluations,
                rayPairEvaluationCount: rayPairEvaluations
            )
            guard measurement.positiveDepthObservationCount == measurement.observationCount else {
                throw Error.noTrackedObservations
            }
            let requiredStrongViews = Int(ceil(Double(measurement.registeredViewCount) * ReconstructionScorer.minimumRegisteredViewFraction))
            guard measurement.stronglyMeasuredViewCount >= requiredStrongViews else {
                throw GeometryConditioningFailure.insufficientViewSupport(measurement)
            }
            guard measurement.effectiveCameraCenterCount >= 3,
                  measurement.cameraBaselineToMedianDepthRatio > measurement.cameraCenterMergeToleranceToMedianDepthRatio else {
                throw GeometryConditioningFailure.collapsedCameraTrajectory(measurement)
            }
            guard measurement.numericallyConditionedPointCount * 2 >= measurement.pointCount else {
                throw GeometryConditioningFailure.insufficientParallax(measurement)
            }
            guard measurement.pointEigenvalues.count == 3, measurement.pointEigenvalues[1] >= 1e-8 else {
                throw GeometryConditioningFailure.degeneratePointDistribution(measurement)
            }
            return measurement
        }

        private struct DisjointSet {
            private var parents: [Int]
            private var sizes: [Int]

            init(count: Int) {
                parents = Array(0..<count)
                sizes = Array(repeating: 1, count: count)
            }

            mutating func root(of value: Int) -> Int {
                var current = value
                while parents[current] != current {
                    parents[current] = parents[parents[current]]
                    current = parents[current]
                }
                return current
            }

            mutating func merge(_ first: Int, _ second: Int) {
                var r1 = root(of: first)
                var r2 = root(of: second)
                guard r1 != r2 else { return }
                if sizes[r1] < sizes[r2] || (sizes[r1] == sizes[r2] && r1 > r2) { swap(&r1, &r2) }
                parents[r2] = r1
                sizes[r1] += sizes[r2]
            }
        }

        private static func effectiveCameraCenters(
            _ points: [OrientationVector3],
            mergeTolerance: Double,
            maximumEvaluations: Int,
            totalEvaluationCount: inout Int,
            cameraEvaluationCount: inout Int,
            checkCancellation: () throws -> Void
        ) throws -> (centers: [OrientationVector3], largestClusterSize: Int, unmergedNearestDistances: [Double]?) {
            guard !points.isEmpty, mergeTolerance.isFinite, mergeTolerance > 0 else {
                throw Error.noTrackedObservations
            }
            let result = try pairwiseDistances(
                points,
                mergeTolerance: mergeTolerance,
                maximumEvaluations: maximumEvaluations,
                totalEvaluationCount: &totalEvaluationCount,
                cameraEvaluationCount: &cameraEvaluationCount,
                checkCancellation: checkCancellation
            )
            var clusters = result.clusters!
            var membersByRoot: [Int: [OrientationVector3]] = [:]
            for index in points.indices {
                membersByRoot[clusters.root(of: index), default: []].append(points[index])
            }
            let largestClusterSize = membersByRoot.values.map(\.count).max() ?? 0
            let centers = membersByRoot.values.map(mean).sorted {
                if $0.x != $1.x { return $0.x < $1.x }
                if $0.y != $1.y { return $0.y < $1.y }
                return $0.z < $1.z
            }
            let unmerged = centers.count == points.count && result.nearestDistances.allSatisfy { $0.isFinite && $0 >= 0 }
                ? result.nearestDistances
                : nil
            return (centers, largestClusterSize, unmerged)
        }

        private static func pairwiseDistances(
            _ points: [OrientationVector3],
            mergeTolerance: Double?,
            maximumEvaluations: Int,
            totalEvaluationCount: inout Int,
            cameraEvaluationCount: inout Int,
            checkCancellation: () throws -> Void
        ) throws -> (nearestDistances: [Double], clusters: DisjointSet?) {
            var clusters = mergeTolerance.map { _ in DisjointSet(count: points.count) }
            guard points.count >= 2 else {
                return (mergeTolerance == nil ? [0] : [.infinity], clusters)
            }
            var nearest = Array(repeating: Double.infinity, count: points.count)
            for first in 1..<points.count {
                for second in 0..<first {
                    totalEvaluationCount += 1
                    cameraEvaluationCount += 1
                    guard totalEvaluationCount <= maximumEvaluations else {
                        throw GeometryConditioningFailure.rayPairWorkLimitExceeded(maximum: maximumEvaluations)
                    }
                    if totalEvaluationCount.isMultiple(of: 4_096) { try checkCancellation() }
                    let distance = (points[first] - points[second]).length
                    nearest[first] = min(nearest[first], distance)
                    nearest[second] = min(nearest[second], distance)
                    if let mergeTolerance, distance <= mergeTolerance {
                        clusters?.merge(first, second)
                    }
                }
            }
            if mergeTolerance == nil, !nearest.allSatisfy({ $0.isFinite && $0 >= 0 }) {
                throw Error.noTrackedObservations
            }
            return (nearest, clusters)
        }

        private static func median(_ values: inout [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            values.sort()
            return (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
        }

        private static func nearestRankPercentile<T: Comparable>(_ values: [T], percentile: Double) -> T {
            precondition(!values.isEmpty && (0...1).contains(percentile))
            let sorted = values.sorted()
            let rank = max(1, Int(ceil(percentile * Double(sorted.count))))
            return sorted[min(sorted.count - 1, rank - 1)]
        }

        private static func normalizedCovarianceEigenvalues(
            _ values: [OrientationVector3],
            winsorizeAtP99: Bool
        ) throws -> [Double] {
            guard !values.isEmpty else { throw Error.noTrackedObservations }
            let center = mean(values)
            let offsets = values.map { $0 - center }
            let radiusLimit = winsorizeAtP99 ? nearestRankPercentile(offsets.map(\.length), percentile: 0.99) : .infinity
            let bounded = offsets.map { offset -> OrientationVector3 in
                let length = offset.length
                guard winsorizeAtP99, radiusLimit > 0, length > radiusLimit else { return offset }
                return offset * (radiusLimit / length)
            }
            let boundedCenter = mean(bounded)
            var covariance = OrientationMatrix3(repeating: 0)
            for value in bounded {
                let o = value - boundedCenter
                let c = [o.x, o.y, o.z]
                for row in 0..<3 {
                    for col in 0..<3 { covariance[row, col] += c[row] * c[col] }
                }
            }
            let scale = 1 / Double(bounded.count)
            for row in 0..<3 {
                for col in 0..<3 { covariance[row, col] *= scale }
            }
            let eigenvalues = symmetricEigenvalues(covariance)
            let trace = eigenvalues.reduce(0, +)
            guard trace.isFinite, trace >= 0 else { throw Error.noTrackedObservations }
            return trace == 0 ? [0, 0, 0] : eigenvalues.map { max(0, $0) / trace }.sorted()
        }

        private static func mean(_ values: [OrientationVector3]) -> OrientationVector3 {
            values.reduce(.zero, +) / Double(values.count)
        }

        private static func symmetricEigenvalues(_ input: OrientationMatrix3) -> [Double] {
            var matrix = input
            for _ in 0..<32 {
                var p = 0, q = 1, largest = abs(matrix[0, 1])
                for pair in [(0, 2), (1, 2)] where abs(matrix[pair.0, pair.1]) > largest {
                    (p, q, largest) = (pair.0, pair.1, abs(matrix[pair.0, pair.1]))
                }
                if largest <= 1e-15 { break }
                let angle = 0.5 * atan2(2 * matrix[p, q], matrix[q, q] - matrix[p, p])
                let (c, s) = (cos(angle), sin(angle))
                let (app, aqq, apq) = (matrix[p, p], matrix[q, q], matrix[p, q])
                matrix[p, p] = c * c * app - 2 * s * c * apq + s * s * aqq
                matrix[q, q] = s * s * app + 2 * s * c * apq + c * c * aqq
                matrix[p, q] = 0
                matrix[q, p] = 0
                for i in 0..<3 where i != p && i != q {
                    let (aip, aiq) = (matrix[i, p], matrix[i, q])
                    matrix[i, p] = c * aip - s * aiq
                    matrix[p, i] = matrix[i, p]
                    matrix[i, q] = s * aip + c * aiq
                    matrix[q, i] = matrix[i, q]
                }
            }
            return [matrix[0, 0], matrix[1, 1], matrix[2, 2]].sorted()
        }
    }

    private final class ResidualStatistics {
        struct Summary { let count: Int; let mean, median, p90: Double }
        private var residuals: [Double] = []
        private var sum = 0.0

        init(expectedCount: Int) { residuals.reserveCapacity(expectedCount) }

        func add(_ residual: Double) {
            precondition(residual.isFinite)
            sum += residual
            residuals.append(residual)
        }

        func finish() -> Summary? {
            guard !residuals.isEmpty else { return nil }
            residuals.sort()
            let lower = (residuals.count - 1) / 2
            let upper = residuals.count / 2
            let p90Index = (residuals.count * 9 + 9) / 10 - 1
            return Summary(
                count: residuals.count,
                mean: sum / Double(residuals.count),
                median: (residuals[lower] + residuals[upper]) / 2,
                p90: residuals[p90Index]
            )
        }
    }
}
