import CryptoKit
import Darwin
import EasySplatCore
import Foundation

enum ReportAssembler {
    static let maximumManifestBytes = 16 << 20
    static let maximumLogBytes = 8 << 20

    static func assemble(projectURL: URL, appVersion: String, hardware: String?) -> ProjectReport? {
        assembleWithNotes(projectURL: projectURL, appVersion: appVersion, hardware: hardware)?.report
    }

    static func assembleWithNotes(projectURL: URL, appVersion: String, hardware: String?) -> (report: ProjectReport, notes: String)? {
        let evidence = ViewEvidence.load(projectURL: projectURL)
        let paths = ProjectPaths(root: projectURL)
        guard let project: ProjectFile = decode(paths.metadataURL) else { return nil }
        let geometry: GeometryFile? = decode(paths.geometryManifestURL)
        let training: TrainingFile? = decode(paths.trainingManifestURL)
        let telemetry = TrainingTelemetry.load(projectURL: projectURL).flatMap { log -> TrainingTelemetry? in
            if let digest = training?.inputDigest, digest != log.inputDigest { return nil }
            if let digest = training?.geometryDigest, digest != log.geometryDigest { return nil }
            if let limit = training?.iterationLimit, limit != log.iterationLimit { return nil }
            return log
        }
        let receiptData = read(paths.outputSplatReceiptURL)
        let receipt = receiptData.flatMap { try? decoder.decode(ReceiptFile.self, from: $0) }
        let selected: [SelectedFrameFile] = decode(paths.framesSelectedManifestURL) ?? []
        let reconstruction = receipt?.presentation?.reconstruction

        let sourceNames = Dictionary(
            selected.compactMap { entry -> (String, String)? in
                guard let name = entry.outputFileName, let source = entry.sourceProjectRelativePath else { return nil }
                return (name, (source as NSString).lastPathComponent)
            },
            uniquingKeysWith: { first, _ in first }
        )

        let report = ProjectReport(
            identity: .init(
                title: project.title ?? projectURL.deletingPathExtension().lastPathComponent,
                projectID: project.id,
                createdAt: project.createdAt,
                appVersion: appVersion
            ),
            capture: capture(project: project, selected: selected, evidence: evidence, geometry: geometry, paths: paths),
            registration: registration(evidence: evidence, geometry: geometry, paths: paths, sourceNames: sourceNames),
            geometry: geometrySection(geometry: geometry, reconstruction: reconstruction, evidence: evidence),
            training: trainingSection(training: training, receipt: receipt, telemetry: telemetry, paths: paths),
            timing: timing(
                stages: project.stageTimings ?? receipt?.presentation?.stageTimings ?? [],
                wallClock: project.createToViewerReadySeconds ?? receipt?.presentation?.createToViewerReadySeconds,
                geometryPeak: geometry?.peakMemoryBytes,
                trainingPeak: training?.peakMemoryBytes
            ),
            settings: settings(project: project, receipt: receipt),
            provenance: provenance(
                geometry: geometry,
                training: training,
                receipt: receipt,
                receiptData: receiptData,
                hardware: hardware
            )
        )
        return (report, project.notes ?? "")
    }

    private static func capture(
        project: ProjectFile,
        selected: [SelectedFrameFile],
        evidence: ViewEvidence?,
        geometry: GeometryFile?,
        paths: ProjectPaths
    ) -> ProjectReport.Capture? {
        guard let input = project.input else { return nil }
        let photos = project.photoInputReceipts ?? []
        let videos = project.videoInputReceipts ?? []
        let selectedCount = evidence?.views.count
            ?? geometry?.totalViewCount
            ?? nonEmpty(selected.count)
            ?? nonEmpty(CaptureThumbnailLoader.stillImages(in: paths.framesSelectedURL).count)
        let photoSizes = photos.compactMap { receipt -> ProjectReport.PixelSize? in
            guard let width = receipt.pixelWidth, let height = receipt.pixelHeight else { return nil }
            return upright(width: width, height: height, orientation: receipt.orientation)
        }
        let videoSizes = videos.compactMap { receipt -> ProjectReport.PixelSize? in
            guard let width = receipt.pixelWidth, let height = receipt.pixelHeight else { return nil }
            let quarterTurn = abs(receipt.transformB ?? 0) > 0.5
            return quarterTurn ? .init(width: height, height: width) : .init(width: width, height: height)
        }
        let frameSizes = selected.compactMap { entry -> ProjectReport.PixelSize? in
            guard let width = entry.normalization?.outputPixelWidth,
                  let height = entry.normalization?.outputPixelHeight else { return nil }
            return .init(width: width, height: height)
        }
        let durations = videos.compactMap(\.durationSeconds)
        let used = videos.compactMap { receipt in
            receipt.trim.flatMap { trim in
                trim.endSeconds.flatMap { end in trim.startSeconds.map { end - $0 } }
            } ?? receipt.durationSeconds
        }
        let isTrimmed = videos.contains { $0.trim != nil } && used.count == durations.count
        let isMixed = input.kind == "mixed"
        let knownSources = isMixed && selected.count == selectedCount && selected.allSatisfy { $0.isVideo != nil }
        return ProjectReport.Capture(
            inputKind: input.kind,
            datasetFormat: input.datasetFormat,
            photoCount: input.kind == "video" ? nil : nonEmpty(photos.count),
            videoCount: ["video", "mixed"].contains(input.kind) ? nonEmpty(videos.count) ?? input.videoCount : nil,
            videoDurationSeconds: durations.isEmpty ? nil : durations.reduce(0, +),
            videoUsedSeconds: isTrimmed ? used.reduce(0, +) : nil,
            selectedFrameCount: selectedCount,
            inputResolution: mostCommon(input.kind == "video" ? videoSizes : photoSizes),
            frameResolution: mostCommon(frameSizes),
            selectedVideoFrameCount: knownSources ? selected.count(where: { $0.isVideo == true }) : nil,
            videoResolution: isMixed ? mostCommon(videoSizes) : nil
        )
    }

    private static func registration(
        evidence: ViewEvidence?,
        geometry: GeometryFile?,
        paths: ProjectPaths,
        sourceNames: [String: String]
    ) -> ProjectReport.Registration? {
        if let evidence, !evidence.views.isEmpty {
            let frames = evidence.views.map { view in
                ProjectReport.Frame(
                    name: view.imageName,
                    sourceName: sourceNames[view.imageName],
                    isRegistered: view.isRegistered,
                    meanResidualPixels: view.meanReprojectionError,
                    medianResidualPixels: view.medianReprojectionError,
                    unregisteredReason: view.isRegistered ? nil : (view.unregisteredReason ?? .unknown).rawValue
                )
            }
            return .init(
                registeredCount: evidence.registeredCount,
                totalCount: frames.count,
                source: "evidence",
                frames: frames
            )
        }
        guard let geometry,
              let names = geometry.orderedImageNames, !names.isEmpty,
              let modelPath = geometry.sourceModelPath,
              let directory = try? paths.resolveProjectRelativePath(modelPath),
              let model = try? SparseSceneSnapshot.load(modelDirectory: directory, maxPointCount: 0) else {
            return nil
        }
        let views = Dictionary(model.cameras.map { ($0.imageName, $0) }, uniquingKeysWith: { first, _ in first })
        let frames = names.map { name in
            let view = views[name]
            return ProjectReport.Frame(
                name: name,
                sourceName: sourceNames[name],
                isRegistered: view != nil,
                meanResidualPixels: view?.meanReprojectionError,
                medianResidualPixels: nil,
                unregisteredReason: nil
            )
        }
        return .init(
            registeredCount: frames.filter(\.isRegistered).count,
            totalCount: frames.count,
            source: "model",
            frames: frames
        )
    }

    private static func geometrySection(
        geometry: GeometryFile?,
        reconstruction: ReceiptFile.Reconstruction?,
        evidence: ViewEvidence?
    ) -> ProjectReport.Geometry? {
        let histogram = evidence.map { evidence in
            ProjectReport.Histogram(
                binWidthPixels: evidence.residualHistogram.binWidthPixels,
                upperBoundPixels: evidence.residualHistogram.upperBoundPixels,
                counts: evidence.residualHistogram.counts,
                overflowCount: evidence.residualHistogram.overflowCount
            )
        }
        let measurement = geometry?.pairGraph?.measurement
        let pairGraph = measurement.map {
            ProjectReport.PairGraph(
                attemptedPairCount: $0.attemptedPairCount,
                connectedComponentCount: $0.connectedComponentCount,
                componentViewCounts: $0.componentViewCounts,
                isolatedViewCount: $0.isolatedViewCount,
                degreeMedian: $0.degreeMedian
            )
        }
        let section = ProjectReport.Geometry(
            pointCount: geometry?.pointCount ?? reconstruction?.pointCount,
            observationCount: geometry?.observationCount ?? reconstruction?.observationCount,
            medianResidualPixels: finite(geometry?.medianPixelResidual ?? reconstruction?.medianPixelResidual),
            p90ResidualPixels: finite(geometry?.p90PixelResidual ?? reconstruction?.p90PixelResidual),
            cameraModel: geometry?.cameraModel ?? reconstruction?.cameraModel,
            histogram: histogram,
            pairGraph: pairGraph
        )
        return section == ProjectReport.Geometry() ? nil : section
    }

    private static func trainingSection(
        training: TrainingFile?,
        receipt: ReceiptFile?,
        telemetry: TrainingTelemetry?,
        paths: ProjectPaths
    ) -> ProjectReport.Training? {
        var series: [ProjectReport.Sample]?
        var source: String?
        if let telemetry, !telemetry.samples.isEmpty {
            series = telemetry.samples.map {
                .init(iteration: $0.iteration, loss: finite($0.loss), splatCount: $0.gaussianCount, elapsedSeconds: $0.elapsedSeconds)
            }
            source = "telemetry"
        } else if let logged = ReportTrainingLog.samples(in: paths.msplatLogURL, maximumBytes: maximumLogBytes),
                  !logged.isEmpty {
            series = logged
            source = "log"
        }
        let holdout = telemetry?.holdout.flatMap { holdout -> ProjectReport.HeldOut? in
            guard holdout.status != .empty, holdout.evaluatedCount > 0 else { return nil }
            return .init(
                meanPSNR: finite(holdout.meanPSNR),
                evaluatedCount: holdout.evaluatedCount,
                cameraCount: holdout.cameraCount,
                iteration: holdout.iteration,
                views: holdout.views.filter { $0.psnr.isFinite }.map { .init(name: $0.name, psnr: $0.psnr) }
            )
        }
        let header = ReportPlyHeader.read(at: paths.outputSplatURL)
        let section = ProjectReport.Training(
            iterationLimit: training?.iterationLimit ?? telemetry?.iterationLimit,
            completedIteration: training?.completedIteration ?? receipt?.presentation?.completedIteration,
            finalLoss: series?.last(where: { $0.loss != nil })?.loss,
            finalSplatCount: receipt?.outputEvidence?.gaussianCount ?? training?.gaussianCount ?? header?.vertexCount,
            shDegree: header?.shDegree,
            outputByteCount: receipt?.outputEvidence?.byteCount ?? training?.outputBytes,
            seriesSource: source,
            series: series,
            opacityResets: series == nil ? nil : ReportTrainingLog.opacityResets(in: paths.msplatLogURL, maximumBytes: maximumLogBytes),
            heldOut: holdout
        )
        return section == ProjectReport.Training() ? nil : section
    }

    private static func timing(
        stages records: [StageTimingFile],
        wallClock: Double?,
        geometryPeak: Int64?,
        trainingPeak: Int64?
    ) -> ProjectReport.Timing? {
        let order = PipelineStage.allCases.map(\.rawValue)
        var seconds: [String: Double] = [:]
        for record in records {
            guard let stage = record.stage, let duration = record.durationSeconds,
                  duration.isFinite, duration >= 0 else { continue }
            seconds[stage, default: 0] += duration
        }
        let stages = seconds
            .sorted { (order.firstIndex(of: $0.key) ?? .max) < (order.firstIndex(of: $1.key) ?? .max) }
            .map { ProjectReport.Stage(name: $0.key, seconds: $0.value) }
        guard !stages.isEmpty else { return nil }
        let phases = ReportPhase.allCases.compactMap { phase -> ProjectReport.Phase? in
            let matching = stages.filter { phase.stages.contains($0.name) }
            guard !matching.isEmpty else { return nil }
            return .init(name: phase.rawValue, seconds: matching.reduce(0) { $0 + $1.seconds })
        }
        return .init(
            phases: phases,
            stages: stages,
            totalSeconds: stages.reduce(0) { $0 + $1.seconds },
            wallClockSeconds: finite(wallClock),
            geometryPeakMemoryBytes: geometryPeak.flatMap { $0 > 0 ? $0 : nil },
            trainingPeakMemoryBytes: trainingPeak.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    private static func settings(project: ProjectFile, receipt: ReceiptFile?) -> ProjectReport.Settings? {
        let requested = project.requestedRunOptions ?? receipt?.presentation?.requestedRunOptions
        let plan = project.resolvedRunPlan ?? receipt?.presentation?.resolvedRunPlan
        guard requested != nil || plan != nil else { return nil }
        return .init(requested: requested, plan: plan)
    }

    private static func provenance(
        geometry: GeometryFile?,
        training: TrainingFile?,
        receipt: ReceiptFile?,
        receiptData: Data?,
        hardware: String?
    ) -> ProjectReport.Provenance? {
        let solver = geometry?.provenance?.solver
        let solverName: String? = solver.flatMap { solver in
            guard let version = solver.version else { return nil }
            let name = solver.identifier == "colmap" ? "COLMAP" : (solver.identifier ?? "")
            return [name, version].filter { !$0.isEmpty }.joined(separator: " ")
        } ?? (geometry?.solverVersion ?? receipt?.presentation?.reconstruction?.solverVersion).map(solverLabel)
        let section = ProjectReport.Provenance(
            solver: solverName,
            solverRevision: solver?.revision,
            trainer: training?.trainerVersion ?? receipt?.presentation?.trainerVersion,
            trainerRuntime: training?.runtimeVersion ?? receipt?.presentation?.runtimeVersion,
            toolchainVersion: geometry?.provenance?.toolchainVersion,
            hardware: hardware,
            outputSHA256: receipt?.outputEvidence?.sha256 ?? training?.outputSHA256,
            receiptSHA256: receiptData.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() },
            publicationID: receipt?.publicationID
        )
        return section == ProjectReport.Provenance() ? nil : section
    }

    // FIXME: remove this legacy "colmap; " stripper whenever v0.1 dies (never)
    private static func solverLabel(_ raw: String) -> String {
        guard let separator = raw.firstIndex(of: ";") else { return raw }
        let rest = raw[raw.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? raw : rest
    }

    private static func upright(width: Int, height: Int, orientation: Int?) -> ProjectReport.PixelSize {
        if let orientation, (5...8).contains(orientation) {
            return .init(width: height, height: width)
        }
        return .init(width: width, height: height)
    }

    private static func mostCommon(_ sizes: [ProjectReport.PixelSize]) -> ProjectReport.PixelSize? {
        var counts: [String: (size: ProjectReport.PixelSize, count: Int, first: Int)] = [:]
        for (index, size) in sizes.enumerated() {
            let key = "\(size.width)x\(size.height)"
            counts[key] = (size, (counts[key]?.count ?? 0) + 1, counts[key]?.first ?? index)
        }
        return counts.values.max { lhs, rhs in
            lhs.count != rhs.count ? lhs.count < rhs.count : lhs.first > rhs.first
        }?.size
    }

    private static func nonEmpty(_ count: Int) -> Int? { count > 0 ? count : nil }

    static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func read(_ url: URL) -> Data? {
        try? BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumManifestBytes)
    }

    private static func decode<T: Decodable>(_ url: URL) -> T? {
        read(url).flatMap { try? decoder.decode(T.self, from: $0) }
    }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = ReportDates.parse(text) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date")
        }
        return decoder
    }()
}

private enum ReportDates {
    static func parse(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        // ISO8601DateFormatter returns nil if there are more than 3 fractional digits
        if let dot = text.firstIndex(of: "."), let zone = text.lastIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }),
           zone > dot {
            let digits = text[text.index(after: dot)..<zone].prefix(3)
            return fractional.date(from: String(text[..<dot]) + "." + digits + String(text[zone...]))
        }
        return nil
    }
}

enum ReportPhase: String, CaseIterable, Sendable {
    case prepare, reconstruct, train, finish

    var stages: Set<String> {
        switch self {
        case .prepare: [PipelineStage.importInput, .extractFrames, .selectFrames].rawValues
        case .reconstruct: [PipelineStage.sfmFeatures, .sfmMatching, .sfmMapping].rawValues
        case .train: [PipelineStage.trainSplat].rawValues
        case .finish: [PipelineStage.exportSplat, .done].rawValues
        }
    }

    var title: String {
        switch self {
        case .prepare: ProcessingPhase.prepare.phrase
        case .reconstruct: ProcessingPhase.reconstruct.phrase
        case .train: ProcessingPhase.train.phrase
        case .finish: ProcessingPhase.finish.phrase
        }
    }
}

private extension Array where Element == PipelineStage {
    var rawValues: Set<String> { Set(map(\.rawValue)) }
}

private struct ProjectFile: Decodable {
    var notes: String?
    var id: String?
    var title: String?
    var createdAt: Date?
    var input: InputFile?
    var photoInputReceipts: [PhotoReceiptFile]?
    var videoInputReceipts: [VideoReceiptFile]?
    var requestedRunOptions: ProjectReport.Requested?
    var resolvedRunPlan: ProjectReport.Plan?
    var stageTimings: [StageTimingFile]?
    var createToViewerReadySeconds: Double?
}

private struct InputFile: Decodable {
    var kind: String
    var datasetFormat: String?
    var videoCount: Int?

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private struct Payload: Decodable {
        var files: [String]?
        var videos: [String]?
        var kind: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Empty input"))
        }
        let payload = try? container.decode(Payload.self, forKey: key)
        kind = key.stringValue
        datasetFormat = key.stringValue == "dataset" ? payload?.kind : nil
        videoCount = (payload?.files ?? payload?.videos)?.count
    }
}

private struct PhotoReceiptFile: Decodable {
    var pixelWidth: Int?
    var pixelHeight: Int?
    var orientation: Int?
}

private struct VideoReceiptFile: Decodable {
    struct Trim: Decodable {
        var startSeconds: Double?
        var endSeconds: Double?
    }

    var pixelWidth: Int?
    var pixelHeight: Int?
    var durationSeconds: Double?
    var transformB: Double?
    var trim: Trim?
}

private struct StageTimingFile: Decodable {
    var stage: String?
    var durationSeconds: Double?
}

private struct SelectedFrameFile: Decodable {
    struct Normalization: Decodable {
        var outputPixelWidth: Int?
        var outputPixelHeight: Int?
    }

    var outputFileName: String?
    var isVideo: Bool?
    var sourceProjectRelativePath: String?
    var normalization: Normalization?
}

private struct GeometryFile: Decodable {
    struct PairGraph: Decodable {
        struct Measurement: Decodable {
            var attemptedPairCount: Int?
            var connectedComponentCount: Int?
            var componentViewCounts: [Int]?
            var isolatedViewCount: Int?
            var degreeMedian: Int?
        }

        var measurement: Measurement?
    }

    struct Provenance: Decodable {
        struct Solver: Decodable {
            var identifier: String?
            var version: String?
            var revision: String?
        }

        var solver: Solver?
        var toolchainVersion: String?
    }

    var registeredViewCount: Int?
    var totalViewCount: Int?
    var pointCount: Int?
    var observationCount: Int?
    var medianPixelResidual: Double?
    var p90PixelResidual: Double?
    var peakMemoryBytes: Int64?
    var cameraModel: String?
    var solverVersion: String?
    var orderedImageNames: [String]?
    var sourceModelPath: String?
    var pairGraph: PairGraph?
    var provenance: Provenance?
}

private struct TrainingFile: Decodable {
    var inputDigest: String?
    var geometryDigest: String?
    var iterationLimit: Int?
    var completedIteration: Int?
    var gaussianCount: Int?
    var peakMemoryBytes: Int64?
    var trainerVersion: String?
    var runtimeVersion: String?
    var outputSHA256: String?
    var outputBytes: Int64?
}

private struct ReceiptFile: Decodable {
    struct OutputEvidence: Decodable {
        var byteCount: Int64?
        var gaussianCount: Int?
        var sha256: String?
    }

    struct Reconstruction: Decodable {
        var pointCount: Int?
        var observationCount: Int?
        var medianPixelResidual: Double?
        var p90PixelResidual: Double?
        var cameraModel: String?
        var solverVersion: String?
    }

    struct Presentation: Decodable {
        var requestedRunOptions: ProjectReport.Requested?
        var resolvedRunPlan: ProjectReport.Plan?
        var reconstruction: Reconstruction?
        var stageTimings: [StageTimingFile]?
        var trainerVersion: String?
        var runtimeVersion: String?
        var completedIteration: Int?
        var createToViewerReadySeconds: Double?
    }

    var publicationID: String?
    var outputEvidence: OutputEvidence?
    var presentation: Presentation?
}

private struct ReportPlyHeader: Equatable {
    var vertexCount: Int
    var shDegree: Int?

    static let maximumHeaderBytes = 64 << 10

    static func read(at url: URL) -> ReportPlyHeader? {
        guard let handle = try? BoundedFileReader.openRegularFile(at: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumHeaderBytes) else { return nil }
        return parse(data)
    }

    static func parse(_ data: Data) -> ReportPlyHeader? {
        guard let end = data.range(of: Data("end_header".utf8)),
              let text = String(data: data[..<end.lowerBound], encoding: .ascii) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.first == "ply",
              let vertexLine = lines.first(where: { $0.hasPrefix("element vertex ") }),
              let count = Int(vertexLine.split(separator: " ").last ?? ""), count > 0 else { return nil }
        let hasDC = lines.contains { $0.hasSuffix(" f_dc_0") }
        let restCount = lines.filter { $0.split(separator: " ").last?.hasPrefix("f_rest_") == true }.count
        let coefficients = restCount / 3 + 1
        let degree = Int(Double(coefficients).squareRoot().rounded()) - 1
        let isExact = (degree + 1) * (degree + 1) == coefficients && restCount % 3 == 0
        return ReportPlyHeader(vertexCount: count, shDegree: hasDC && isExact ? degree : nil)
    }
}

private enum ReportTrainingLog {
    private struct Progress: Decodable {
        var event: String?
        var iteration: Int?
        var gaussian_count: Int?
        var loss: Double?
        var elapsed_seconds: Double?
    }

    static func samples(in url: URL, maximumBytes: Int) -> [ProjectReport.Sample]? {
        guard let data = try? BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return samples(fromLog: text)
    }

    static func samples(fromLog text: String) -> [ProjectReport.Sample] {
        let session = text.components(separatedBy: " msplat train ===").last ?? text
        var byIteration: [Int: ProjectReport.Sample] = [:]
        let decoder = JSONDecoder()
        for line in session.split(whereSeparator: \.isNewline) where line.contains("\"event\":\"progress\"") {
            guard let brace = line.firstIndex(of: "{"),
                  let progress = try? decoder.decode(Progress.self, from: Data(line[brace...].utf8)),
                  progress.event == "progress",
                  let iteration = progress.iteration,
                  let count = progress.gaussian_count else { continue }
            byIteration[iteration] = .init(
                iteration: iteration,
                loss: ReportAssembler.finite(progress.loss),
                splatCount: count,
                elapsedSeconds: progress.elapsed_seconds
            )
        }
        return byIteration.values.sorted { $0.iteration < $1.iteration }
    }

    static func opacityResets(in url: URL, maximumBytes: Int) -> [Int]? {
        guard let data = try? BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return opacityResets(fromLog: text)
    }

    static func opacityResets(fromLog text: String) -> [Int]? {
        let marker = "Opacity reset at step "
        var steps: Set<Int> = []
        for session in text.components(separatedBy: " msplat train ===").dropFirst() {
            if !session.contains("\"resumed\":true") { steps = [] }
            for line in session.split(whereSeparator: \.isNewline) {
                guard let range = line.range(of: marker) else { continue }
                let digits = line[range.upperBound...].prefix { $0.isNumber }
                if let step = Int(digits) { steps.insert(step) }
            }
        }
        return steps.isEmpty ? nil : steps.sorted()
    }
}

enum ReportHardware {
    static func summaryLine() -> String? {
        let chip = sysctlString("machdep.cpu.brand_string")
        let memoryGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = "macOS \(os.majorVersion).\(os.minorVersion)" + (os.patchVersion > 0 ? ".\(os.patchVersion)" : "")
        return [chip, memoryGB > 0 ? "\(memoryGB) GB" : nil, system].compactMap { $0 }.joined(separator: ", ")
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}
