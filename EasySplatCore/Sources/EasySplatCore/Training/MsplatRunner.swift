import Foundation

public enum MsplatStopReason: String, Sendable, Equatable {
    case iterationLimit = "iteration_limit"
    case plateau
}

public enum MsplatResumeRejectionReason: String, CaseIterable, Sendable, Equatable {
    case trainerChanged = "trainer_changed"
    case inputChanged = "input_changed"
    case geometryChanged = "geometry_changed"
    case runContractChanged = "run_contract_changed"
}

public struct MsplatResumeRejected: Error, LocalizedError, Sendable, Equatable {
    public let reason: MsplatResumeRejectionReason

    public init(reason: MsplatResumeRejectionReason) {
        self.reason = reason
    }

    public var errorDescription: String? {
        "The saved training checkpoint no longer matches this training run."
    }
}

public struct MsplatTrainingProgress: Sendable, Equatable {
    public let iteration: Int
    public let iterationLimit: Int
    public let gaussianCount: Int
    public let elapsedSeconds: Double
    public let iterationsPerSecond: Double
    public let etaSeconds: Double
    public let loss: Double?
    public let lossIteration: Int?
}

public struct MsplatPreviewReceipt: Sendable, Equatable {
    public let iteration: Int
    public let publication: Int
    public let previewGaussianCount: Int
    public let sourceGaussianCount: Int
    public let bytes: Int64
    public let sha256: String
    public let sceneBounds: SplatSceneBounds

    public init(
        iteration: Int,
        publication: Int,
        previewGaussianCount: Int,
        sourceGaussianCount: Int,
        bytes: Int64,
        sha256: String,
        sceneBounds: SplatSceneBounds
    ) {
        self.iteration = iteration
        self.publication = publication
        self.previewGaussianCount = previewGaussianCount
        self.sourceGaussianCount = sourceGaussianCount
        self.bytes = bytes
        self.sha256 = sha256
        self.sceneBounds = sceneBounds
    }
}

public struct MsplatRasterFallback: Sendable, Equatable {
    public let iteration: Int
    public let fallbackCount: Int
    public let intersectionCount: Int64
    public let allocationBytes: Int64

    public init(
        iteration: Int,
        fallbackCount: Int,
        intersectionCount: Int64,
        allocationBytes: Int64
    ) {
        self.iteration = iteration
        self.fallbackCount = fallbackCount
        self.intersectionCount = intersectionCount
        self.allocationBytes = allocationBytes
    }
}

public struct MsplatRasterMemoryBudgetExceeded: Error, LocalizedError, Sendable, Equatable {
    public let iteration: Int
    public let requiredBytes: Int64
    public let budgetBytes: Int64
    public let intersectionCount: Int64?

    public init(
        iteration: Int,
        requiredBytes: Int64,
        budgetBytes: Int64,
        intersectionCount: Int64? = nil
    ) {
        self.iteration = iteration
        self.requiredBytes = requiredBytes
        self.budgetBytes = budgetBytes
        self.intersectionCount = intersectionCount
    }

    public var errorDescription: String? {
        "Training needed more unified memory than this run allowed."
    }
}

public struct MsplatRasterResourceLimitExceeded: Error, LocalizedError, Sendable, Equatable {
    public let iteration: Int
    public let requiredBytes: Int64
    public let maximumBufferBytes: Int64
    public let intersectionCount: Int64?

    public init(
        iteration: Int,
        requiredBytes: Int64,
        maximumBufferBytes: Int64,
        intersectionCount: Int64? = nil
    ) {
        self.iteration = iteration
        self.requiredBytes = requiredBytes
        self.maximumBufferBytes = maximumBufferBytes
        self.intersectionCount = intersectionCount
    }

    public var errorDescription: String? {
        "This scene exceeded Metal's maximum size for one training buffer."
    }
}

public struct MsplatMetalAllocationUnavailable: Error, LocalizedError, Sendable, Equatable {
    public let iteration: Int
    public let requestedBytes: Int64
    public let currentAllocatedBytes: Int64
    public let requiredBytes: Int64
    public let budgetBytes: Int64
    public let recommendedWorkingSetBytes: Int64
    public let maximumBufferBytes: Int64
    public let intersectionCount: Int64?

    public init(
        iteration: Int,
        requestedBytes: Int64,
        currentAllocatedBytes: Int64,
        requiredBytes: Int64,
        budgetBytes: Int64,
        recommendedWorkingSetBytes: Int64,
        maximumBufferBytes: Int64,
        intersectionCount: Int64? = nil
    ) {
        self.iteration = iteration
        self.requestedBytes = requestedBytes
        self.currentAllocatedBytes = currentAllocatedBytes
        self.requiredBytes = requiredBytes
        self.budgetBytes = budgetBytes
        self.recommendedWorkingSetBytes = recommendedWorkingSetBytes
        self.maximumBufferBytes = maximumBufferBytes
        self.intersectionCount = intersectionCount
    }

    public var errorDescription: String? {
        "Training could not reserve unified memory. Close other demanding apps, then try again."
    }
}

public struct MsplatHoldoutEvaluation: Sendable, Equatable, Codable {
    public enum Status: String, Sendable, Equatable, Codable {
        case ok
        case empty
        case partial
    }

    public struct View: Sendable, Equatable, Codable {
        public let index: Int
        public let name: String
        public let psnr: Double
    }

    public let iteration: Int
    public let cameraCount: Int
    public let evaluatedCount: Int
    public let isFullSet: Bool
    public let status: Status
    public let cameraSetSHA256: String
    public let meanPSNR: Double?
    public let views: [View]
    public let failure: String?
}

public struct MsplatTrainingResult: Sendable, Equatable {
    public let profile: DetailProfile
    public let iterationLimit: Int
    public let plateauWindow: Int
    public let completedIteration: Int
    public let stopReason: MsplatStopReason
    public let gaussianCount: Int
    public let elapsedSeconds: Double
    public let peakMemoryBytes: Int64
    public let memoryBudgetBytes: Int64
    public let rasterFallbackCount: Int
    public let rasterExactFallbackElapsedSeconds: Double
    public let rasterExactBufferGrowthCount: Int
    public let rasterExactBufferBytesAdded: Int64
    public let rasterReplayElapsedSeconds: Double
    public let rasterPeakExactIntersectionCapacity: Int64
    public let droppedIntersectionCount: Int
    public let sceneBounds: SplatSceneBounds
    public let outputBytes: Int64
    public let inputDigest: String
    public let geometryDigest: String
    public let trainerBuildDigest: String
    public let latestCheckpoint: MsplatCheckpointReceipt?
    public var holdoutEvaluation: MsplatHoldoutEvaluation? = nil
}

public final class MsplatRunner: Sendable {
    static let trainerVersion = "1.1.3 (git 106499b)"
    static let runtimeVersion = "native-metal-cli-v2"

    private let runner: SubprocessRunning

    public init(runner: SubprocessRunning = SubprocessRunner()) {
        self.runner = runner
    }

    public func runTrain(
        msplatPath: URL,
        metallibPath: URL,
        datasetPath: URL,
        outputPath: URL,
        expectedIdentity: MsplatDatasetIdentity,
        sfmFisherPath: URL? = nil,
        checkpointPath requestedCheckpointPath: URL? = nil,
        resumeFrom: URL? = nil,
        savedCheckpoint: MsplatCheckpointReceipt? = nil,
        profile: DetailProfile,
        seed: UInt64,
        iterationLimit: Int? = nil,
        plateauWindow: Int? = nil,
        memoryBudgetBytes: Int64,
        previewPath: URL? = nil,
        previewIntervalSeconds: Int? = nil,
        onProgress: @escaping @Sendable (MsplatTrainingProgress) -> Void = { _ in },
        onCheckpoint: @escaping @Sendable (MsplatCheckpointReceipt) -> Void = { _ in },
        onRasterFallback: @escaping @Sendable (MsplatRasterFallback) -> Void = { _ in },
        onPreview: @escaping @Sendable (MsplatPreviewReceipt) -> Void = { _ in },
        onPreviewDisabled: @escaping @Sendable (String) -> Void = { _ in },
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws -> MsplatTrainingResult {
        let fm = FileManager.default
        guard memoryBudgetBytes > 0 else {
            throw MsplatEventProtocolError("training memory budget must be positive")
        }
        let checkpointPath = requestedCheckpointPath
            ?? outputPath.deletingLastPathComponent().appendingPathComponent("checkpoint")
        let stagingOutputPath = outputPath.deletingLastPathComponent()
            .appendingPathComponent(".\(outputPath.lastPathComponent).\(UUID().uuidString).training.tmp.ply")

        func failLaunch(_ detail: String) -> SubprocessFailure {
            SubprocessFailure(
                tool: "msplat", command: "train", exitCode: -1,
                terminationReason: .exit, stdoutTail: "", stderrTail: detail
            )
        }
        guard fm.isExecutableFile(atPath: msplatPath.path) else {
            throw failLaunch("easysplat-train is not executable: \(msplatPath.path)")
        }
        guard fm.fileExists(atPath: datasetPath.path) else {
            throw failLaunch("Dataset path does not exist: \(datasetPath.path)")
        }

        try fm.createDirectory(at: outputPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: checkpointPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        let removeStaging = {
            if fm.fileExists(atPath: stagingOutputPath.path)
                || (try? fm.destinationOfSymbolicLink(atPath: stagingOutputPath.path)) != nil {
                try? fm.removeItem(at: stagingOutputPath)
            }
        }
        removeStaging()
        defer { removeStaging() }

        if let resumeFrom {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resumeFrom.path, isDirectory: &isDir), isDir.boolValue else {
                throw MsplatEventProtocolError("requested resume checkpoint does not exist")
            }
        }

        let contract = try MsplatProfileContract(profile: profile, iterationLimit: iterationLimit, plateauWindow: plateauWindow)
        var arguments = [
            "--dataset", datasetPath.path,
            "--output", stagingOutputPath.path,
            "--profile", contract.argument,
            "--iteration-limit", String(contract.iterationLimit),
            "--plateau-window", String(contract.plateauWindow),
            "--checkpoint", checkpointPath.path,
            "--seed", String(seed),
            "--expected-input-digest", expectedIdentity.inputDigest,
            "--expected-geometry-digest", expectedIdentity.geometryDigest,
            "--memory-budget-bytes", String(memoryBudgetBytes),
            "--events-fd", "1",
            "--metallib", metallibPath.path,
        ]
        if let resumeFrom { arguments += ["--resume", resumeFrom.path] }
        if let savedCheckpoint {
            guard resumeFrom != nil, savedCheckpoint.memoryBudgetBytes > 0 else {
                throw MsplatEventProtocolError("invalid saved training memory budget")
            }
            if savedCheckpoint.memoryBudgetBytes > memoryBudgetBytes {
                let required = max(savedCheckpoint.peakMemoryBytes, savedCheckpoint.payloadBytes,
                                   savedCheckpoint.rasterExactBufferBytesAdded)
                guard required <= memoryBudgetBytes else {
                    throw TrainingResourceAdmissionError.insufficientAvailableMemoryForResume(
                        requiredBytes: required, availableBytes: memoryBudgetBytes
                    )
                }
            }
            arguments += ["--resume-from-memory-budget-bytes", String(savedCheckpoint.memoryBudgetBytes)]
        }

        if let previewPath {
            let previewStandard = previewPath.standardizedFileURL.resolvingSymlinksInPath()
            if previewStandard == outputPath.standardizedFileURL.resolvingSymlinksInPath() {
                throw MsplatEventProtocolError("preview path collides with the final output")
            }
            for (tree, name) in [(checkpointPath, "the checkpoint directory"), (datasetPath, "the dataset")] {
                let root = tree.standardizedFileURL.resolvingSymlinksInPath()
                if previewStandard == root || previewStandard.pathComponents.starts(with: root.pathComponents) {
                    throw MsplatEventProtocolError("preview path collides with \(name)")
                }
            }
            try fm.createDirectory(at: previewPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            arguments += ["--preview-output", previewPath.path]
            if let previewIntervalSeconds {
                arguments += ["--preview-interval-seconds", String(previewIntervalSeconds)]
            }
        } else if previewIntervalSeconds != nil {
            throw MsplatEventProtocolError("preview interval requires a preview path")
        }

        let events = MsplatEventStream(
            contract: contract, seed: seed, memoryBudgetBytes: memoryBudgetBytes,
            expectedIdentity: expectedIdentity, checkpointURL: checkpointPath,
            resumeRequested: resumeFrom != nil, savedCheckpoint: savedCheckpoint,
            onProgress: onProgress, onCheckpoint: onCheckpoint,
            onRasterFallback: onRasterFallback, onPreview: onPreview,
            onPreviewDisabled: onPreviewDisabled
        )

        let fisherEnvKey = "EASYSPLAT_SFM_FISHER_PATH"
        var trainEnv: [String: String] = [:]
        if let sfmFisherPath { trainEnv[fisherEnvKey] = sfmFisherPath.path }

        onLog("EasySplat: running native splat training", false)
        let result: SubprocessResult
        do {
            result = try await runner.runAsync(
                msplatPath.path, arguments,
                currentDirectory: datasetPath.deletingLastPathComponent(),
                environment: trainEnv, removingEnvironmentKeys: [fisherEnvKey],
                onStdout: { line in
                    events.consume(line)
                    onLog(line, false)
                },
                onStderr: { onLog($0, true) }
            )
        } catch is CancellationError {
            let interruption: MsplatTrainingInterrupted?
            do {
                interruption = try events.finishInterruption()
            } catch {
                onLog("Could not validate the training checkpoint after Stop. \(error.localizedDescription)", true)
                throw CancellationError()
            }
            if let interruption { throw interruption }
            throw CancellationError()
        } catch {
            throw failLaunch("Failed to launch easysplat-train: \(error)")
        }

        if events.consumedLineCount == 0 {
            for line in result.stdout.split(whereSeparator: \.isNewline) {
                events.consume(String(line))
            }
        }
        // native trainer exit codes: 78 = bad resume contract, 75 = out of memory, 71 = Metal alloc failed
        if let rejection = try events.finishResumeRejection() {
            guard result.exitCode == 78, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("resume_rejected must terminate with configuration status 78")
            }
            throw rejection
        }
        if let memoryFailure = try events.finishMemoryBudgetFailure() {
            guard result.exitCode == 75, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("raster_memory_budget_exceeded must terminate with temporary-failure status 75")
            }
            throw memoryFailure
        }
        if let resourceFailure = try events.finishResourceLimitFailure() {
            guard result.exitCode == 75, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("raster_resource_limit_exceeded must terminate with temporary-failure status 75")
            }
            throw resourceFailure
        }
        if let allocationFailure = try events.finishMetalAllocationFailure() {
            guard result.exitCode == 71, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("metal_allocation_unavailable must terminate with operating-system status 71")
            }
            throw allocationFailure
        }
        guard result.exitCode == 0 else {
            throw SubprocessFailure(
                tool: "msplat", command: "train", exitCode: result.exitCode,
                terminationReason: result.terminationReason,
                stdoutTail: TextTails.tailLines(result.stdout, limit: 40),
                stderrTail: TextTails.tailLines(result.stderr, limit: 40)
            )
        }

        let completion = try events.finish()
        try validateAndPublishOutput(staging: stagingOutputPath, destination: outputPath, completion: completion)
        return completion
    }

    private func validateAndPublishOutput(
        staging: URL,
        destination: URL,
        completion: MsplatTrainingResult
    ) throws {
        let fm = FileManager.default
        guard let values = try? staging.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = (try? fm.attributesOfItem(atPath: staging.path))?[.size] as? NSNumber,
              size.int64Value > 0 else {
            throw MsplatEventProtocolError("event stream completed without a published output")
        }
        guard size.int64Value == completion.outputBytes else {
            throw MsplatEventProtocolError("event output size \(completion.outputBytes) does not match file size \(size.int64Value)")
        }
        switch ProjectArtifactValidator.validatePlyFile(at: staging) {
        case .valid: break
        case .missing: throw MsplatEventProtocolError("event stream completed without a published output")
        case .corrupt(let reason): throw MsplatEventProtocolError("published output is invalid: \(reason)")
        }
        guard let header = ProjectArtifactValidator.readPlyHeader(at: staging),
              header.vertexCount == completion.gaussianCount else {
            throw MsplatEventProtocolError("published output does not match the completed Gaussian count")
        }
        let exists = fm.fileExists(atPath: destination.path)
            || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil
        if exists {
            guard let existing = try? destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  existing.isRegularFile == true, existing.isSymbolicLink != true else {
                throw MsplatEventProtocolError("existing output is not a regular file")
            }
            _ = try fm.replaceItemAt(destination, withItemAt: staging, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
    }
}

private struct MsplatProfileContract: Sendable {
    let profile: DetailProfile
    let argument: String
    let iterationLimit: Int
    let plateauWindow: Int

    init(profile: DetailProfile, iterationLimit requestedLimit: Int? = nil, plateauWindow requestedWindow: Int? = nil) throws {
        self.profile = profile
        let defaults: (String, Int, Int) = switch profile {
        case .fast: ("fast", 3_000, 400)
        case .balanced: ("balanced", 7_000, 800)
        case .highDetail: ("high-detail", 15_000, 1_500)
        }
        argument = defaults.0
        iterationLimit = requestedLimit ?? defaults.1
        plateauWindow = requestedWindow ?? defaults.2
        guard iterationLimit > 0, plateauWindow > 0, plateauWindow <= iterationLimit else {
            throw MsplatEventProtocolError("training budget is invalid")
        }
    }
}

private struct MsplatNativeEvent: Decodable {
    let event: String
    let schemaVersion: Int
    let sequence: UInt64
    let version: String?
    let trainerBuildDigest: String?
    let inputDigest: String?
    let geometryDigest: String?
    let profile: String?
    let seed: UInt64?
    let iteration: Int?
    let iterationLimit: Int?
    let plateauWindow: Int?
    let cameraCount: Int?
    let initialGaussianCount: Int?
    let gaussianCount: Int?
    let peakMemoryBytes: Int64?
    let memoryBudgetBytes: Int64?
    let elapsedSeconds: Double?
    let iterationsPerSecond: Double?
    let etaSeconds: Double?
    let loss: Double?
    let lossIteration: Int?
    let lastImprovementIteration: Int?
    let outputBytes: Int64?
    let stopReason: String?
    let reason: String?
    let resumed: Bool?
    let checkpointSchema: Int?
    let payloadSchema: Int?
    let checkpointGeneration: String?
    let checkpointPayloadSHA256: String?
    let checkpointPayloadBytes: Int64?
    let checkpointIteration: Int?
    let signal: Int?
    let cameraIndex: Int?
    let firstOverflowIteration: Int?
    let fallbackCount: Int?
    let rasterFallbackCount: Int?
    let rasterExactFallbackElapsedSeconds: Double?
    let rasterExactBufferGrowthCount: Int?
    let rasterExactBufferBytesAdded: Int64?
    let rasterReplayElapsedSeconds: Double?
    let rasterPeakExactIntersectionCapacity: Int64?
    let droppedIntersectionCount: Int?
    let intersectionCount: Int64?
    let allocationBytes: Int64?
    let currentAllocatedBytes: Int64?
    let requestedBytes: Int64?
    let requiredBytes: Int64?
    let budgetBytes: Int64?
    let maximumBufferBytes: Int64?
    let recommendedWorkingSetBytes: Int64?
    let sceneCenter: [Double]?
    let sceneRadius: Double?
    let previewSchema: Int?
    let previewPublication: Int?
    let previewGaussianCount: Int?
    let sourceGaussianCount: Int?
    let previewBytes: Int64?
    let previewSHA256: String?
    let holdoutCameraCount: Int?
    let holdoutEvaluated: Int?
    let fullSet: Bool?
    let holdoutCameraSetSHA256: String?
    let holdoutViews: [HoldoutView]?
    let status: String?
    let holdoutPSNR: Double?
    let holdoutPSNRIteration: Int?
    let failure: String?

    struct HoldoutView: Decodable {
        let index: Int
        let name: String
        let psnr: Double
        static let fields: Set<String> = ["index", "name", "psnr"]
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case event
        case schemaVersion = "schema_version"
        case sequence
        case version
        case trainerBuildDigest = "trainer_build_digest"
        case inputDigest = "input_digest"
        case geometryDigest = "geometry_digest"
        case profile
        case seed
        case iteration
        case iterationLimit = "iteration_limit"
        case plateauWindow = "plateau_window"
        case cameraCount = "camera_count"
        case initialGaussianCount = "initial_gaussian_count"
        case gaussianCount = "gaussian_count"
        case peakMemoryBytes = "peak_memory_bytes"
        case memoryBudgetBytes = "memory_budget_bytes"
        case elapsedSeconds = "elapsed_seconds"
        case iterationsPerSecond = "iterations_per_second"
        case etaSeconds = "eta_seconds"
        case loss
        case lossIteration = "loss_iteration"
        case lastImprovementIteration = "last_improvement_iteration"
        case outputBytes = "output_bytes"
        case stopReason = "stop_reason"
        case reason
        case resumed
        case checkpointSchema = "checkpoint_schema"
        case payloadSchema = "payload_schema"
        case checkpointGeneration = "checkpoint_generation"
        case checkpointPayloadSHA256 = "checkpoint_payload_sha256"
        case checkpointPayloadBytes = "checkpoint_payload_bytes"
        case checkpointIteration = "checkpoint_iteration"
        case signal
        case cameraIndex = "camera_index"
        case firstOverflowIteration = "first_overflow_iteration"
        case fallbackCount = "fallback_count"
        case rasterFallbackCount = "raster_fallback_count"
        case rasterExactFallbackElapsedSeconds = "raster_exact_fallback_elapsed_seconds"
        case rasterExactBufferGrowthCount = "raster_exact_buffer_growth_count"
        case rasterExactBufferBytesAdded = "raster_exact_buffer_bytes_added"
        case rasterReplayElapsedSeconds = "raster_replay_elapsed_seconds"
        case rasterPeakExactIntersectionCapacity = "raster_peak_exact_intersection_capacity"
        case droppedIntersectionCount = "dropped_intersection_count"
        case intersectionCount = "intersection_count"
        case allocationBytes = "allocation_bytes"
        case currentAllocatedBytes = "current_allocated_bytes"
        case requestedBytes = "requested_bytes"
        case requiredBytes = "required_bytes"
        case budgetBytes = "budget_bytes"
        case maximumBufferBytes = "max_buffer_bytes"
        case recommendedWorkingSetBytes = "recommended_working_set_bytes"
        case sceneCenter = "scene_center"
        case sceneRadius = "scene_radius"
        case previewSchema = "preview_schema"
        case previewPublication = "preview_publication"
        case previewGaussianCount = "preview_gaussian_count"
        case sourceGaussianCount = "source_gaussian_count"
        case previewBytes = "preview_bytes"
        case previewSHA256 = "preview_sha256"
        case holdoutCameraCount = "holdout_camera_count"
        case holdoutEvaluated = "holdout_evaluated"
        case fullSet = "full_set"
        case holdoutCameraSetSHA256 = "holdout_camera_set_sha256"
        case holdoutViews = "holdout_views"
        case status
        case holdoutPSNR = "holdout_psnr"
        case holdoutPSNRIteration = "holdout_psnr_iteration"
        case failure
    }

    private static let allKnownKeys = Set(CodingKeys.allCases.map(\.rawValue))
    private static let envelopeKeys: Set<String> = ["event", "schema_version", "sequence"]
    private static let recoveryKeys: Set<String> = [
        "dropped_intersection_count", "raster_exact_buffer_bytes_added",
        "raster_exact_buffer_growth_count", "raster_exact_fallback_elapsed_seconds",
        "raster_fallback_count", "raster_peak_exact_intersection_capacity",
        "raster_replay_elapsed_seconds",
    ]
    private static let allowedFieldsByEvent: [String: Set<String>] = [
        "resume_rejected": ["reason"],
        "started": recoveryKeys.union([
            "camera_count", "checkpoint_schema", "geometry_digest", "initial_gaussian_count",
            "input_digest", "iteration", "iteration_limit", "memory_budget_bytes", "payload_schema",
            "plateau_window", "profile", "resumed", "seed", "trainer_build_digest", "version",
        ]),
        "checkpoint_loaded": recoveryKeys.union([
            "checkpoint_generation", "checkpoint_payload_bytes", "checkpoint_payload_sha256",
            "gaussian_count", "geometry_digest", "input_digest", "iteration",
            "memory_budget_bytes", "peak_memory_bytes", "profile", "seed",
            "trainer_build_digest", "version",
        ]),
        "checkpoint_completed": recoveryKeys.union([
            "checkpoint_generation", "checkpoint_payload_bytes", "checkpoint_payload_sha256",
            "gaussian_count", "geometry_digest", "input_digest", "iteration",
            "memory_budget_bytes", "peak_memory_bytes", "profile", "seed",
            "trainer_build_digest", "version",
        ]),
        "progress": [
            "elapsed_seconds", "eta_seconds", "gaussian_count", "iteration", "iteration_limit",
            "iterations_per_second", "loss", "loss_iteration",
        ],
        "preview_published": [
            "iteration", "preview_bytes", "preview_gaussian_count", "preview_publication",
            "preview_schema", "preview_sha256", "scene_center", "scene_radius", "source_gaussian_count",
        ],
        "preview_disabled": ["iteration", "reason"],
        "early_stop": ["iteration", "last_improvement_iteration", "loss", "loss_iteration", "plateau_window", "reason"],
        "raster_replay": ["budget_bytes", "camera_index", "first_overflow_iteration", "intersection_count", "iteration", "required_bytes"],
        "raster_fallback": recoveryKeys.union(["allocation_bytes", "fallback_count", "intersection_count", "iteration"])
            .subtracting(["dropped_intersection_count", "raster_fallback_count"]),
        "raster_memory_budget_exceeded": ["allocation_bytes", "budget_bytes", "intersection_count", "iteration", "required_bytes"],
        "raster_resource_limit_exceeded": ["allocation_bytes", "intersection_count", "iteration", "max_buffer_bytes", "required_bytes"],
        "metal_allocation_unavailable": [
            "budget_bytes", "current_allocated_bytes", "intersection_count", "iteration",
            "max_buffer_bytes", "recommended_working_set_bytes", "requested_bytes", "required_bytes",
        ],
        "cancellation_requested": ["iteration", "signal"],
        "cancelled": recoveryKeys.union([
            "checkpoint_generation", "checkpoint_iteration", "checkpoint_payload_sha256",
            "geometry_digest", "input_digest", "iteration", "memory_budget_bytes",
        ]),
        "holdout_eval": [
            "failure", "full_set", "holdout_camera_count", "holdout_camera_set_sha256",
            "holdout_evaluated", "holdout_psnr", "holdout_views", "iteration", "status",
        ],
        "completed": recoveryKeys.union([
            "elapsed_seconds", "gaussian_count", "geometry_digest", "holdout_camera_count",
            "holdout_psnr", "holdout_psnr_iteration", "input_digest", "iteration", "iteration_limit",
            "memory_budget_bytes", "output_bytes", "peak_memory_bytes", "plateau_window",
            "profile", "scene_center", "scene_radius", "seed", "stop_reason",
            "trainer_build_digest", "version",
        ]),
    ]

    // closed-world JSONL check is tedious, but the C++ trainer kept renaming fields between builds
    // and breaking checkpoints hours later; fail right away if a stray printf leaks onto stdout
    static func decodeClosedSchema(from data: Data) throws -> Self {
        let json = try JSONSerialization.jsonObject(with: data)
        guard let object = json as? [String: Any],
              let eventName = object["event"] as? String else {
            throw MsplatEventProtocolError("event record must be a JSON object with an event type")
        }
        let keys = Set(object.keys)
        let unknown = keys.subtracting(allKnownKeys).sorted()
        guard unknown.isEmpty else {
            throw MsplatEventProtocolError("event \(eventName) contains unknown fields: \(unknown.joined(separator: ", "))")
        }
        guard let eventFields = allowedFieldsByEvent[eventName] else {
            throw MsplatEventProtocolError("event type \(eventName) is not valid during training")
        }
        if eventName == "holdout_eval", let views = object["holdout_views"] as? [Any] {
            for view in views {
                guard let record = view as? [String: Any], Set(record.keys) == HoldoutView.fields else {
                    throw MsplatEventProtocolError("event holdout_eval contains a malformed view record")
                }
            }
        }
        let misplaced = keys.subtracting(envelopeKeys.union(eventFields)).sorted()
        guard misplaced.isEmpty else {
            throw MsplatEventProtocolError(
                "event \(eventName) contains fields from another event: \(misplaced.joined(separator: ", "))"
            )
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

private final class MsplatEventStream: @unchecked Sendable {
    private let lock = NSLock()
    private let contract: MsplatProfileContract
    private let seed: UInt64
    private let memoryBudgetBytes: Int64
    private let expectedIdentity: MsplatDatasetIdentity
    private let checkpointURL: URL
    private let savedCheckpoint: MsplatCheckpointReceipt?
    private let resumeRequested: Bool
    private let onProgress: @Sendable (MsplatTrainingProgress) -> Void
    private let onCheckpoint: @Sendable (MsplatCheckpointReceipt) -> Void
    private let onRasterFallback: @Sendable (MsplatRasterFallback) -> Void
    private let onPreview: @Sendable (MsplatPreviewReceipt) -> Void
    private let onPreviewDisabled: @Sendable (String) -> Void
    private var nextSequence: UInt64 = 1
    private var started = false
    private var completed = false
    private var cancelled = false
    private var cancellationIteration: Int?
    private var startIteration = 0
    private var lastIteration = 0
    private var earlyStopIteration: Int?
    private var cameraCount = 0
    private var inputDigest = ""
    private var geometryDigest = ""
    private var trainerBuildDigest = ""
    private var lastPeakMemoryBytes: Int64 = 0
    private var latestCheckpoint: MsplatCheckpointReceipt?
    private var lineCount = 0
    private var failure: Error?
    private var result: MsplatTrainingResult?
    private var resumeRejection: MsplatResumeRejected?
    private var memoryBudgetFailure: MsplatRasterMemoryBudgetExceeded?
    private var resourceLimitFailure: MsplatRasterResourceLimitExceeded?
    private var metalAllocationFailure: MsplatMetalAllocationUnavailable?
    private var recovery = RasterRecoveryMetrics.zero
    private var lastPreviewPublication = 0
    private var holdoutEvaluation: MsplatHoldoutEvaluation?

    init(
        contract: MsplatProfileContract,
        seed: UInt64,
        memoryBudgetBytes: Int64,
        expectedIdentity: MsplatDatasetIdentity,
        checkpointURL: URL,
        resumeRequested: Bool,
        savedCheckpoint: MsplatCheckpointReceipt? = nil,
        onProgress: @escaping @Sendable (MsplatTrainingProgress) -> Void,
        onCheckpoint: @escaping @Sendable (MsplatCheckpointReceipt) -> Void,
        onRasterFallback: @escaping @Sendable (MsplatRasterFallback) -> Void,
        onPreview: @escaping @Sendable (MsplatPreviewReceipt) -> Void,
        onPreviewDisabled: @escaping @Sendable (String) -> Void
    ) {
        self.contract = contract
        self.seed = seed
        self.memoryBudgetBytes = memoryBudgetBytes
        self.expectedIdentity = expectedIdentity
        self.checkpointURL = checkpointURL
        self.savedCheckpoint = savedCheckpoint
        self.resumeRequested = resumeRequested
        self.onProgress = onProgress
        self.onCheckpoint = onCheckpoint
        self.onRasterFallback = onRasterFallback
        self.onPreview = onPreview
        self.onPreviewDisabled = onPreviewDisabled
    }

    var consumedLineCount: Int { lock.withLock { lineCount } }

    func consume(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            lineCount += 1
            guard failure == nil else { return }
            do {
                let event = try MsplatNativeEvent.decodeClosedSchema(from: Data(trimmed.utf8))
                let effect = try accept(event)
                if let progress = effect?.progress { onProgress(progress) }
                if let checkpoint = effect?.checkpoint { onCheckpoint(checkpoint) }
                if let rasterFallback = effect?.rasterFallback { onRasterFallback(rasterFallback) }
                if let preview = effect?.preview { onPreview(preview) }
                if let previewDisabled = effect?.previewDisabled { onPreviewDisabled(previewDisabled) }
            } catch {
                failure = error is MsplatEventProtocolError
                    ? error
                    : MsplatEventProtocolError("event record is invalid: \(error.localizedDescription)")
            }
        }
    }

    func finish() throws -> MsplatTrainingResult {
        try lock.withLock {
            if let failure { throw failure }
            guard started else { throw MsplatEventProtocolError("event stream is missing started") }
            guard completed, let result else { throw MsplatEventProtocolError("event stream is missing completed") }
            return result
        }
    }

    func finishResumeRejection() throws -> MsplatResumeRejected? { try lock.withLock { if let failure { throw failure }; return resumeRejection } }
    func finishMemoryBudgetFailure() throws -> MsplatRasterMemoryBudgetExceeded? { try lock.withLock { if let failure { throw failure }; return memoryBudgetFailure } }
    func finishResourceLimitFailure() throws -> MsplatRasterResourceLimitExceeded? { try lock.withLock { if let failure { throw failure }; return resourceLimitFailure } }
    func finishMetalAllocationFailure() throws -> MsplatMetalAllocationUnavailable? { try lock.withLock { if let failure { throw failure }; return metalAllocationFailure } }

    func finishInterruption() throws -> MsplatTrainingInterrupted? {
        let evidence: (Int, MsplatCheckpointReceipt, MsplatCheckpointExpectation)? = try lock.withLock {
            if let failure { throw failure }
            guard cancelled, let latestCheckpoint else { return nil }
            return (
                latestCheckpoint.iteration,
                latestCheckpoint,
                MsplatCheckpointExpectation(
                    trainerVersion: MsplatRunner.trainerVersion,
                    trainerBuildDigest: latestCheckpoint.trainerBuildDigest,
                    profile: contract.argument,
                    iterationLimit: contract.iterationLimit,
                    plateauWindow: contract.plateauWindow,
                    seed: seed,
                    cameraCount: cameraCount,
                    inputDigest: inputDigest,
                    geometryDigest: geometryDigest,
                    memoryBudgetBytes: latestCheckpoint.memoryBudgetBytes
                )
            )
        }
        guard let evidence else { return nil }
        try MsplatCheckpointValidator.validate(checkpointURL: checkpointURL, receipt: evidence.1, expectation: evidence.2)
        return MsplatTrainingInterrupted(completedIteration: evidence.0, checkpoint: evidence.1)
    }

    private func accept(_ event: MsplatNativeEvent) throws -> AcceptedEffect? {
        guard event.schemaVersion == 2 else { throw MsplatEventProtocolError("event schema must be 2") }
        guard event.sequence == nextSequence else {
            throw MsplatEventProtocolError("event sequence \(event.sequence) does not match expected \(nextSequence)")
        }
        nextSequence += 1
        guard !completed, !cancelled, resumeRejection == nil,
              memoryBudgetFailure == nil, resourceLimitFailure == nil, metalAllocationFailure == nil else {
            throw MsplatEventProtocolError("event arrived after a terminal event")
        }

        switch event.event {
        case "resume_rejected":
            guard resumeRequested, !started, event.sequence == 1,
                  let raw = event.reason, let reason = MsplatResumeRejectionReason(rawValue: raw) else {
                throw MsplatEventProtocolError("resume_rejected is invalid or unsolicited")
            }
            resumeRejection = MsplatResumeRejected(reason: reason)
            return nil

        case "started":
            guard !started, event.sequence == 1,
                  event.version == MsplatRunner.trainerVersion,
                  let iteration = event.iteration, iteration >= 0, iteration < contract.iterationLimit,
                  let eventCameraCount = event.cameraCount, eventCameraCount > 0,
                  event.initialGaussianCount.map({ $0 > 0 }) == true,
                  event.resumed == resumeRequested,
                  event.memoryBudgetBytes == memoryBudgetBytes,
                  event.checkpointSchema == 3,
                  event.payloadSchema == 2 || event.payloadSchema == 4,
                  let eventInputDigest = event.inputDigest,
                  let eventGeometryDigest = event.geometryDigest,
                  let eventTrainerBuildDigest = event.trainerBuildDigest,
                  isSHA256(eventInputDigest), isSHA256(eventGeometryDigest), isSHA256(eventTrainerBuildDigest),
                  eventInputDigest == expectedIdentity.inputDigest,
                  eventGeometryDigest == expectedIdentity.geometryDigest,
                  let startedFallbackCount = event.rasterFallbackCount,
                  validRasterFallbackCount(startedFallbackCount, through: iteration),
                  resumeRequested || iteration == 0 else {
                throw MsplatEventProtocolError("event started identity or run contract does not match the prepared dataset")
            }
            try validateContract(event)
            startIteration = iteration
            lastIteration = iteration
            cameraCount = eventCameraCount
            inputDigest = eventInputDigest
            geometryDigest = eventGeometryDigest
            trainerBuildDigest = eventTrainerBuildDigest
            let startedMetrics = try recoveryMetrics(from: event, fallbackCount: startedFallbackCount)
            if !resumeRequested, startedMetrics != .zero {
                throw MsplatEventProtocolError("fresh training started with raster recovery history")
            }
            recovery = startedMetrics
            started = true
            return nil

        case "raster_replay":
            guard started,
                  let prefix = event.iteration, prefix >= lastIteration, prefix < contract.iterationLimit,
                  event.firstOverflowIteration == prefix + 1,
                  let cam = event.cameraIndex, cam >= 0, cam < cameraCount,
                  let intersections = event.intersectionCount, intersections > 2_048,
                  event.budgetBytes == memoryBudgetBytes,
                  let req = event.requiredBytes, req > 0, req <= memoryBudgetBytes else {
                throw MsplatEventProtocolError("event raster_replay record is invalid")
            }
            return nil

        case "raster_fallback":
            guard started,
                  let iteration = event.iteration, iteration >= lastIteration, iteration <= contract.iterationLimit,
                  let fallbackCount = event.fallbackCount, fallbackCount > recovery.fallbackCount,
                  validRasterFallbackCount(fallbackCount, through: iteration),
                  let intersections = event.intersectionCount, intersections > 2_048,
                  let allocBytes = event.allocationBytes, allocBytes > 0, allocBytes <= memoryBudgetBytes else {
                throw MsplatEventProtocolError("event raster_fallback record is invalid")
            }
            let metrics = try recoveryMetrics(from: event, fallbackCount: fallbackCount)
            guard metrics.isAtLeast(recovery) else {
                throw MsplatEventProtocolError("event raster_fallback metrics decreased")
            }
            recovery = metrics
            return AcceptedEffect(rasterFallback: MsplatRasterFallback(
                iteration: iteration, fallbackCount: fallbackCount,
                intersectionCount: intersections, allocationBytes: allocBytes
            ))

        case "raster_memory_budget_exceeded":
            guard let iteration = event.iteration,
                  validFailureIteration(iteration, sequence: event.sequence),
                  let req = event.requiredBytes, req > memoryBudgetBytes,
                  event.budgetBytes == memoryBudgetBytes,
                  event.intersectionCount.map({ $0 > 0 }) ?? true else {
                throw MsplatEventProtocolError("event raster_memory_budget_exceeded record is invalid")
            }
            memoryBudgetFailure = MsplatRasterMemoryBudgetExceeded(
                iteration: iteration, requiredBytes: req,
                budgetBytes: memoryBudgetBytes, intersectionCount: event.intersectionCount
            )
            return nil

        case "raster_resource_limit_exceeded":
            guard let iteration = event.iteration,
                  validFailureIteration(iteration, sequence: event.sequence),
                  let req = event.requiredBytes,
                  let maxBuf = event.maximumBufferBytes, maxBuf > 0, req > maxBuf,
                  event.intersectionCount.map({ $0 > 0 }) ?? true else {
                throw MsplatEventProtocolError("event raster_resource_limit_exceeded record is invalid")
            }
            resourceLimitFailure = MsplatRasterResourceLimitExceeded(
                iteration: iteration, requiredBytes: req,
                maximumBufferBytes: maxBuf, intersectionCount: event.intersectionCount
            )
            return nil

        case "metal_allocation_unavailable":
            guard let iteration = event.iteration,
                  validFailureIteration(iteration, sequence: event.sequence),
                  let reqBytes = event.requestedBytes, reqBytes > 0,
                  let curAlloc = event.currentAllocatedBytes, curAlloc >= 0,
                  let totalReq = event.requiredBytes,
                  case let (sum, overflow) = curAlloc.addingReportingOverflow(reqBytes), !overflow, totalReq == sum,
                  event.budgetBytes == memoryBudgetBytes,
                  let recWorkingSet = event.recommendedWorkingSetBytes, recWorkingSet > 0,
                  let maxBuf = event.maximumBufferBytes, maxBuf > 0, reqBytes <= maxBuf,
                  event.intersectionCount.map({ $0 > 0 }) ?? true else {
                throw MsplatEventProtocolError("event metal_allocation_unavailable record is invalid")
            }
            metalAllocationFailure = MsplatMetalAllocationUnavailable(
                iteration: iteration, requestedBytes: reqBytes, currentAllocatedBytes: curAlloc,
                requiredBytes: totalReq, budgetBytes: memoryBudgetBytes,
                recommendedWorkingSetBytes: recWorkingSet, maximumBufferBytes: maxBuf,
                intersectionCount: event.intersectionCount
            )
            return nil

        case "checkpoint_loaded", "checkpoint_completed":
            guard started else { throw MsplatEventProtocolError("checkpoint event arrived before started") }
            let receipt = try checkpointReceipt(from: event)
            let receiptMetrics = RasterRecoveryMetrics(receipt: receipt)
            if event.event == "checkpoint_loaded" {
                guard resumeRequested, latestCheckpoint == nil,
                      receipt.iteration == startIteration, receiptMetrics == recovery else {
                    throw MsplatEventProtocolError("checkpoint_loaded does not match requested resume")
                }
            } else if latestCheckpoint == nil {
                guard !resumeRequested, receipt.iteration == 0, receiptMetrics == recovery else {
                    throw MsplatEventProtocolError("initial checkpoint_completed is invalid")
                }
            } else {
                guard receipt.iteration > latestCheckpoint!.iteration,
                      receipt.iteration < contract.iterationLimit,
                      receiptMetrics.isAtLeast(RasterRecoveryMetrics(receipt: latestCheckpoint!)),
                      receiptMetrics == recovery else {
                    throw MsplatEventProtocolError("checkpoint iterations are not strictly increasing")
                }
            }
            guard receipt.peakMemoryBytes >= lastPeakMemoryBytes else {
                throw MsplatEventProtocolError("checkpoint peak memory decreased")
            }
            lastPeakMemoryBytes = receipt.peakMemoryBytes
            if event.event == "checkpoint_loaded", let savedCheckpoint {
                guard receipt.generation == savedCheckpoint.generation,
                      receipt.iteration == savedCheckpoint.iteration,
                      receipt.payloadSHA256 == savedCheckpoint.payloadSHA256,
                      receipt.payloadBytes == savedCheckpoint.payloadBytes,
                      receipt.gaussianCount == savedCheckpoint.gaussianCount else {
                    throw MsplatEventProtocolError("loaded checkpoint differs from the validated generation")
                }
                latestCheckpoint = savedCheckpoint
                return nil
            }
            latestCheckpoint = receipt
            return AcceptedEffect(checkpoint: receipt)

        case "progress":
            guard started,
                  let iteration = event.iteration, let limit = event.iterationLimit,
                  let gaussianCount = event.gaussianCount, let elapsed = event.elapsedSeconds,
                  let rate = event.iterationsPerSecond, let eta = event.etaSeconds,
                  iteration > lastIteration, iteration <= contract.iterationLimit,
                  limit == contract.iterationLimit, gaussianCount > 0,
                  finiteNonNegative(elapsed), finiteNonNegative(rate), finiteNonNegative(eta) else {
                throw MsplatEventProtocolError("event progress record is invalid")
            }
            switch (event.loss, event.lossIteration) {
            case (nil, nil): break
            case let (loss?, lossIteration?) where loss.isFinite && lossIteration > 0 && lossIteration <= iteration: break
            default: throw MsplatEventProtocolError("event progress loss evidence is invalid")
            }
            lastIteration = iteration
            return AcceptedEffect(progress: MsplatTrainingProgress(
                iteration: iteration, iterationLimit: limit, gaussianCount: gaussianCount,
                elapsedSeconds: elapsed, iterationsPerSecond: rate, etaSeconds: eta,
                loss: event.loss, lossIteration: event.lossIteration
            ))

        case "preview_published":
            guard started, event.previewSchema == 1,
                  let iteration = event.iteration, let publication = event.previewPublication,
                  let previewCount = event.previewGaussianCount, let sourceCount = event.sourceGaussianCount,
                  let bytes = event.previewBytes, let sha256 = event.previewSHA256,
                  iteration > 0, iteration <= contract.iterationLimit, publication > lastPreviewPublication,
                  previewCount > 0, sourceCount > 0, previewCount <= sourceCount,
                  bytes > 0, isSHA256(sha256),
                  let center = event.sceneCenter, center.count == 3, center.allSatisfy(\.isFinite),
                  let radius = event.sceneRadius, radius.isFinite, radius > 0 else {
                throw MsplatEventProtocolError("event preview_published record is invalid")
            }
            lastPreviewPublication = publication
            return AcceptedEffect(preview: MsplatPreviewReceipt(
                iteration: iteration, publication: publication,
                previewGaussianCount: previewCount, sourceGaussianCount: sourceCount,
                bytes: bytes, sha256: sha256,
                sceneBounds: SplatSceneBounds(center: .init(x: center[0], y: center[1], z: center[2]), radius: radius)
            ))

        case "preview_disabled":
            guard started, let iteration = event.iteration,
                  iteration > 0, iteration <= contract.iterationLimit,
                  let reason = event.reason, !reason.isEmpty else {
                throw MsplatEventProtocolError("event preview_disabled record is invalid")
            }
            return AcceptedEffect(previewDisabled: reason)

        case "early_stop":
            guard started, earlyStopIteration == nil,
                  event.reason == MsplatStopReason.plateau.rawValue,
                  event.plateauWindow == contract.plateauWindow,
                  let iteration = event.iteration, iteration >= lastIteration, iteration <= contract.iterationLimit,
                  let lastImprovement = event.lastImprovementIteration,
                  lastImprovement >= 0, lastImprovement <= iteration,
                  iteration - lastImprovement >= contract.plateauWindow,
                  let loss = event.loss, loss.isFinite, loss >= 0,
                  event.lossIteration == iteration else {
                throw MsplatEventProtocolError("event early_stop record is invalid")
            }
            lastIteration = iteration
            earlyStopIteration = iteration
            return nil

        case "cancellation_requested":
            guard started, cancellationIteration == nil,
                  let iteration = event.iteration, iteration >= lastIteration, iteration <= contract.iterationLimit,
                  event.signal.map({ $0 > 0 }) == true else {
                throw MsplatEventProtocolError("event cancellation_requested record is invalid")
            }
            cancellationIteration = iteration
            return nil

        case "cancelled":
            guard started, let requestedAt = cancellationIteration,
                  let iteration = event.iteration, iteration >= requestedAt,
                  let checkpoint = latestCheckpoint,
                  event.checkpointIteration == checkpoint.iteration,
                  event.checkpointGeneration == checkpoint.generation,
                  event.checkpointPayloadSHA256 == checkpoint.payloadSHA256,
                  event.inputDigest == inputDigest,
                  event.geometryDigest == geometryDigest,
                  event.memoryBudgetBytes == memoryBudgetBytes,
                  event.rasterFallbackCount == checkpoint.rasterFallbackCount,
                  event.droppedIntersectionCount == 0 else {
                throw MsplatEventProtocolError("event cancelled record has no matching checkpoint")
            }
            let cancelledMetrics = try recoveryMetrics(from: event, fallbackCount: checkpoint.rasterFallbackCount)
            guard cancelledMetrics == RasterRecoveryMetrics(receipt: checkpoint) else {
                throw MsplatEventProtocolError("event cancelled raster metrics are not durable")
            }
            cancellationIteration = iteration
            cancelled = true
            return nil

        case "holdout_eval":
            // TODO: double check if holdout_views can arrive out of order when one view errors mid-eval
            holdoutEvaluation = try acceptHoldoutEvaluation(event)
            return nil

        case "completed":
            guard started,
                  let iteration = event.iteration, let gaussianCount = event.gaussianCount,
                  let elapsed = event.elapsedSeconds, let peakMemoryBytes = event.peakMemoryBytes,
                  let outputBytes = event.outputBytes,
                  let center = event.sceneCenter, center.count == 3, center.allSatisfy(\.isFinite),
                  let radius = event.sceneRadius, radius.isFinite, radius > 0,
                  let rawStop = event.stopReason, let stopReason = MsplatStopReason(rawValue: rawStop),
                  iteration >= lastIteration, iteration > 0, iteration <= contract.iterationLimit,
                  gaussianCount > 0, finiteNonNegative(elapsed),
                  peakMemoryBytes > 0, peakMemoryBytes >= lastPeakMemoryBytes, outputBytes > 0 else {
                throw MsplatEventProtocolError("event completed record is invalid")
            }
            try validateContract(event)
            try validateIdentity(event)
            guard event.memoryBudgetBytes == memoryBudgetBytes,
                  let completedFallbackCount = event.rasterFallbackCount,
                  completedFallbackCount == recovery.fallbackCount,
                  event.droppedIntersectionCount == 0 else {
                throw MsplatEventProtocolError("event completed raster evidence is incomplete or unsafe")
            }
            let completedMetrics = try recoveryMetrics(from: event, fallbackCount: completedFallbackCount)
            guard completedMetrics.isAtLeast(recovery),
                  completedMetrics.exactFallbackElapsedSeconds <= elapsed,
                  completedMetrics.replayElapsedSeconds <= elapsed else {
                throw MsplatEventProtocolError("event completed raster metrics are inconsistent")
            }
            recovery = completedMetrics
            try validateCompletedHoldout(event, completedIteration: iteration)
            if stopReason == .iterationLimit && iteration != contract.iterationLimit {
                throw MsplatEventProtocolError("event iteration-limit completion stopped early")
            }
            if stopReason == .plateau && earlyStopIteration != iteration {
                throw MsplatEventProtocolError("event plateau completion has no matching early_stop")
            }
            if stopReason == .iterationLimit && earlyStopIteration != nil {
                throw MsplatEventProtocolError("event iteration-limit completion followed early_stop")
            }
            completed = true
            result = MsplatTrainingResult(
                profile: contract.profile,
                iterationLimit: contract.iterationLimit,
                plateauWindow: contract.plateauWindow,
                completedIteration: iteration,
                stopReason: stopReason,
                gaussianCount: gaussianCount,
                elapsedSeconds: elapsed,
                peakMemoryBytes: peakMemoryBytes,
                memoryBudgetBytes: memoryBudgetBytes,
                rasterFallbackCount: recovery.fallbackCount,
                rasterExactFallbackElapsedSeconds: recovery.exactFallbackElapsedSeconds,
                rasterExactBufferGrowthCount: recovery.exactBufferGrowthCount,
                rasterExactBufferBytesAdded: recovery.exactBufferBytesAdded,
                rasterReplayElapsedSeconds: recovery.replayElapsedSeconds,
                rasterPeakExactIntersectionCapacity: recovery.peakExactIntersectionCapacity,
                droppedIntersectionCount: 0,
                sceneBounds: SplatSceneBounds(center: ScenePoint3D(x: center[0], y: center[1], z: center[2]), radius: radius),
                outputBytes: outputBytes,
                inputDigest: inputDigest,
                geometryDigest: geometryDigest,
                trainerBuildDigest: trainerBuildDigest,
                latestCheckpoint: latestCheckpoint,
                holdoutEvaluation: holdoutEvaluation
            )
            return nil

        default:
            throw MsplatEventProtocolError("event type \(event.event) is not valid during training")
        }
    }

    private func validFailureIteration(_ iteration: Int, sequence: UInt64) -> Bool {
        started ? (iteration >= lastIteration && iteration <= contract.iterationLimit) : (sequence == 1 && iteration == 0)
    }

    private func acceptHoldoutEvaluation(_ event: MsplatNativeEvent) throws -> MsplatHoldoutEvaluation {
        let invalid = MsplatEventProtocolError("event holdout_eval record is invalid")
        guard started, holdoutEvaluation == nil,
              let iteration = event.iteration, iteration > 0, iteration >= lastIteration, iteration <= contract.iterationLimit,
              let cameraCount = event.holdoutCameraCount, cameraCount > 0,
              let evaluated = event.holdoutEvaluated, evaluated >= 0, evaluated <= cameraCount,
              event.fullSet == (evaluated == cameraCount),
              let rawStatus = event.status, let status = MsplatHoldoutEvaluation.Status(rawValue: rawStatus),
              let digest = event.holdoutCameraSetSHA256, digest.hasPrefix("sha256:"),
              isSHA256(String(digest.dropFirst("sha256:".count))),
              let rawViews = event.holdoutViews, rawViews.count == evaluated else {
            throw invalid
        }
        var indices = Set<Int>()
        let views = try rawViews.map { view -> MsplatHoldoutEvaluation.View in
            guard view.index >= 0, view.index < cameraCount, indices.insert(view.index).inserted,
                  SparseSceneSnapshot.isPlainFileName(view.name), view.psnr.isFinite else {
                throw invalid
            }
            return MsplatHoldoutEvaluation.View(index: view.index, name: view.name, psnr: view.psnr)
        }
        let hasFailure = event.failure.map { !$0.isEmpty } ?? false
        guard event.failure.map({ !$0.isEmpty }) ?? true,
              (status == .partial) == hasFailure,
              (event.holdoutPSNR != nil) == (evaluated > 0),
              event.holdoutPSNR.map(\.isFinite) ?? true,
              status != .ok || event.holdoutPSNR != nil,
              status != .empty || event.holdoutPSNR == nil else {
            throw invalid
        }
        return MsplatHoldoutEvaluation(
            iteration: iteration, cameraCount: cameraCount, evaluatedCount: evaluated,
            isFullSet: evaluated == cameraCount, status: status, cameraSetSHA256: digest,
            meanPSNR: event.holdoutPSNR, views: views, failure: event.failure
        )
    }

    private func validateCompletedHoldout(_ event: MsplatNativeEvent, completedIteration: Int) throws {
        let reported = (event.holdoutPSNR, event.holdoutPSNRIteration, event.holdoutCameraCount)
        switch (reported, holdoutEvaluation) {
        case ((nil, nil, nil), nil): return
        case ((nil, nil, nil), let evaluation?) where evaluation.meanPSNR == nil && evaluation.iteration == completedIteration: return
        case ((let psnr?, let iter?, let count?), let evaluation?)
            where evaluation.iteration == completedIteration && psnr == evaluation.meanPSNR && iter == evaluation.iteration && count == evaluation.cameraCount:
            return
        default:
            throw MsplatEventProtocolError("event completed held-out evidence does not match holdout_eval")
        }
    }

    private func checkpointReceipt(from event: MsplatNativeEvent) throws -> MsplatCheckpointReceipt {
        guard let iteration = event.iteration, iteration >= 0, iteration < contract.iterationLimit,
              let generation = event.checkpointGeneration, generation.count == 73,
              let payloadSHA256 = event.checkpointPayloadSHA256, isSHA256(payloadSHA256),
              let payloadBytes = event.checkpointPayloadBytes, payloadBytes > 0,
              let gaussianCount = event.gaussianCount, gaussianCount > 0,
              let peakMemoryBytes = event.peakMemoryBytes, peakMemoryBytes > 0,
              event.memoryBudgetBytes == memoryBudgetBytes,
              let fallbackCount = event.rasterFallbackCount, validRasterFallbackCount(fallbackCount, through: iteration),
              event.droppedIntersectionCount == 0,
              event.version == MsplatRunner.trainerVersion,
              event.profile == contract.argument, event.seed == seed,
              event.inputDigest == inputDigest, event.geometryDigest == geometryDigest,
              event.trainerBuildDigest == trainerBuildDigest else {
            throw MsplatEventProtocolError("checkpoint event record is invalid")
        }
        let metrics = try recoveryMetrics(from: event, fallbackCount: fallbackCount)
        return MsplatCheckpointReceipt(
            iteration: iteration, generation: generation, payloadSHA256: payloadSHA256,
            payloadBytes: payloadBytes, gaussianCount: gaussianCount,
            peakMemoryBytes: peakMemoryBytes, memoryBudgetBytes: memoryBudgetBytes,
            rasterFallbackCount: fallbackCount,
            rasterExactFallbackElapsedSeconds: metrics.exactFallbackElapsedSeconds,
            rasterExactBufferGrowthCount: metrics.exactBufferGrowthCount,
            rasterExactBufferBytesAdded: metrics.exactBufferBytesAdded,
            rasterReplayElapsedSeconds: metrics.replayElapsedSeconds,
            rasterPeakExactIntersectionCapacity: metrics.peakExactIntersectionCapacity,
            droppedIntersectionCount: 0,
            inputDigest: inputDigest, geometryDigest: geometryDigest, trainerBuildDigest: trainerBuildDigest
        )
    }

    private func validateContract(_ event: MsplatNativeEvent) throws {
        guard event.profile == contract.argument, event.seed == seed,
              event.iterationLimit == contract.iterationLimit, event.plateauWindow == contract.plateauWindow else {
            throw MsplatEventProtocolError("event profile, seed, or budget does not match the request")
        }
    }

    private func validateIdentity(_ event: MsplatNativeEvent) throws {
        guard event.version == MsplatRunner.trainerVersion,
              event.inputDigest == inputDigest,
              event.geometryDigest == geometryDigest,
              event.trainerBuildDigest == trainerBuildDigest else {
            throw MsplatEventProtocolError("event identity does not match started")
        }
    }

    private func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func finiteNonNegative(_ value: Double) -> Bool { value.isFinite && value >= 0 }

    private func validRasterFallbackCount(_ count: Int, through iteration: Int) -> Bool {
        count >= 0 && count <= min(iteration, Int(UInt32.max))
    }

    private func recoveryMetrics(from event: MsplatNativeEvent, fallbackCount: Int) throws -> RasterRecoveryMetrics {
        guard let exactFallback = event.rasterExactFallbackElapsedSeconds,
              let growthCount = event.rasterExactBufferGrowthCount,
              let addedBytes = event.rasterExactBufferBytesAdded,
              let replay = event.rasterReplayElapsedSeconds,
              let peakCap = event.rasterPeakExactIntersectionCapacity else {
            throw MsplatEventProtocolError("event raster recovery evidence is incomplete")
        }
        let metrics = RasterRecoveryMetrics(
            fallbackCount: fallbackCount, exactFallbackElapsedSeconds: exactFallback,
            exactBufferGrowthCount: growthCount, exactBufferBytesAdded: addedBytes,
            replayElapsedSeconds: replay, peakExactIntersectionCapacity: peakCap
        )
        guard metrics.isValid,
              metrics.exactBufferBytesAdded == 0
                || 1 + ((metrics.exactBufferBytesAdded - 1) / memoryBudgetBytes) <= Int64(metrics.exactBufferGrowthCount) else {
            throw MsplatEventProtocolError("event raster recovery evidence is inconsistent")
        }
        return metrics
    }

    private struct RasterRecoveryMetrics: Equatable {
        static let zero = RasterRecoveryMetrics(
            fallbackCount: 0, exactFallbackElapsedSeconds: 0, exactBufferGrowthCount: 0,
            exactBufferBytesAdded: 0, replayElapsedSeconds: 0, peakExactIntersectionCapacity: 0
        )
        let fallbackCount: Int
        let exactFallbackElapsedSeconds: Double
        let exactBufferGrowthCount: Int
        let exactBufferBytesAdded: Int64
        let replayElapsedSeconds: Double
        let peakExactIntersectionCapacity: Int64

        init(
            fallbackCount: Int, exactFallbackElapsedSeconds: Double,
            exactBufferGrowthCount: Int, exactBufferBytesAdded: Int64,
            replayElapsedSeconds: Double, peakExactIntersectionCapacity: Int64
        ) {
            self.fallbackCount = fallbackCount
            self.exactFallbackElapsedSeconds = exactFallbackElapsedSeconds
            self.exactBufferGrowthCount = exactBufferGrowthCount
            self.exactBufferBytesAdded = exactBufferBytesAdded
            self.replayElapsedSeconds = replayElapsedSeconds
            self.peakExactIntersectionCapacity = peakExactIntersectionCapacity
        }

        init(receipt: MsplatCheckpointReceipt) {
            self.init(
                fallbackCount: receipt.rasterFallbackCount,
                exactFallbackElapsedSeconds: receipt.rasterExactFallbackElapsedSeconds,
                exactBufferGrowthCount: receipt.rasterExactBufferGrowthCount,
                exactBufferBytesAdded: receipt.rasterExactBufferBytesAdded,
                replayElapsedSeconds: receipt.rasterReplayElapsedSeconds,
                peakExactIntersectionCapacity: receipt.rasterPeakExactIntersectionCapacity
            )
        }

        var isValid: Bool {
            fallbackCount >= 0
                && exactFallbackElapsedSeconds.isFinite && exactFallbackElapsedSeconds >= 0
                && exactBufferGrowthCount >= 0 && exactBufferGrowthCount <= fallbackCount
                && exactBufferBytesAdded >= 0
                && replayElapsedSeconds.isFinite && replayElapsedSeconds >= 0
                && peakExactIntersectionCapacity >= 0 && peakExactIntersectionCapacity <= Int64(UInt32.max)
                && ((fallbackCount == 0 && exactFallbackElapsedSeconds == 0 && exactBufferGrowthCount == 0
                    && exactBufferBytesAdded == 0 && replayElapsedSeconds == 0 && peakExactIntersectionCapacity == 0)
                  || (fallbackCount > 0 && exactFallbackElapsedSeconds > 0 && exactBufferGrowthCount > 0
                    && exactBufferBytesAdded > 0 && replayElapsedSeconds > 0 && peakExactIntersectionCapacity > 2_048))
        }

        func isAtLeast(_ prior: Self) -> Bool {
            fallbackCount >= prior.fallbackCount
                && exactFallbackElapsedSeconds >= prior.exactFallbackElapsedSeconds
                && exactBufferGrowthCount >= prior.exactBufferGrowthCount
                && exactBufferBytesAdded >= prior.exactBufferBytesAdded
                && replayElapsedSeconds >= prior.replayElapsedSeconds
                && peakExactIntersectionCapacity >= prior.peakExactIntersectionCapacity
        }
    }

    private struct AcceptedEffect {
        let progress: MsplatTrainingProgress?
        let checkpoint: MsplatCheckpointReceipt?
        let rasterFallback: MsplatRasterFallback?
        let preview: MsplatPreviewReceipt?
        let previewDisabled: String?

        init(
            progress: MsplatTrainingProgress? = nil,
            checkpoint: MsplatCheckpointReceipt? = nil,
            rasterFallback: MsplatRasterFallback? = nil,
            preview: MsplatPreviewReceipt? = nil,
            previewDisabled: String? = nil
        ) {
            self.progress = progress
            self.checkpoint = checkpoint
            self.rasterFallback = rasterFallback
            self.preview = preview
            self.previewDisabled = previewDisabled
        }
    }
}

private struct MsplatEventProtocolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { "Native trainer event protocol error: \(message)" }
}
