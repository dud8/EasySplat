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

public struct MsplatLossSample: Sendable, Equatable {
    public let value: Double
    public let iteration: Int

    public init?(value: Double, iteration: Int) {
        guard value.isFinite, iteration > 0 else { return nil }
        self.value = value
        self.iteration = iteration
    }
}

public struct MsplatTrainingProgress: Sendable, Equatable {
    public let iteration: Int
    public let iterationLimit: Int
    public let gaussianCount: Int
    public let elapsedSeconds: Double
    public let iterationsPerSecond: Double
    public let etaSeconds: Double
    public let lossSample: MsplatLossSample?

    public var loss: Double? { lossSample?.value }
    public var lossIteration: Int? { lossSample?.iteration }

    public init(
        iteration: Int,
        iterationLimit: Int,
        gaussianCount: Int,
        elapsedSeconds: Double,
        iterationsPerSecond: Double,
        etaSeconds: Double,
        lossSample: MsplatLossSample? = nil
    ) {
        self.iteration = iteration
        self.iterationLimit = iterationLimit
        self.gaussianCount = gaussianCount
        self.elapsedSeconds = elapsedSeconds
        self.iterationsPerSecond = iterationsPerSecond
        self.etaSeconds = etaSeconds
        self.lossSample = lossSample
    }
}

public struct MsplatResumeRequest: Sendable, Equatable {
    public let directory: URL
    public let checkpoint: MsplatCheckpointReceipt?

    public init(directory: URL, checkpoint: MsplatCheckpointReceipt? = nil) {
        self.directory = directory
        self.checkpoint = checkpoint
    }
}

public struct MsplatPreviewRequest: Sendable, Equatable {
    public let outputPath: URL
    public let intervalSeconds: Int?

    public init(outputPath: URL, intervalSeconds: Int? = nil) {
        self.outputPath = outputPath
        self.intervalSeconds = intervalSeconds
    }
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

        public init(index: Int, name: String, psnr: Double) {
            self.index = index
            self.name = name
            self.psnr = psnr
        }
    }

    public enum Outcome: Sendable, Equatable {
        case ok(meanPSNR: Double, views: [View])
        case empty
        case partial(meanPSNR: Double?, views: [View], failure: String)
    }

    public let iteration: Int
    public let cameraCount: Int
    public let cameraSetSHA256: String
    public let outcome: Outcome

    public var evaluatedCount: Int { views.count }
    public var isFullSet: Bool { evaluatedCount == cameraCount }

    public var status: Status {
        switch outcome {
        case .ok: .ok
        case .empty: .empty
        case .partial: .partial
        }
    }

    public var meanPSNR: Double? {
        switch outcome {
        case .ok(let meanPSNR, _): meanPSNR
        case .empty: nil
        case .partial(let meanPSNR, _, _): meanPSNR
        }
    }

    public var views: [View] {
        switch outcome {
        case .ok(_, let views): views
        case .empty: []
        case .partial(_, let views, _): views
        }
    }

    public var failure: String? {
        switch outcome {
        case .ok, .empty: nil
        case .partial(_, _, let failure): failure
        }
    }

    public init?(
        iteration: Int,
        cameraCount: Int,
        cameraSetSHA256: String,
        outcome: Outcome
    ) {
        guard Self.isValid(
            iteration: iteration,
            cameraCount: cameraCount,
            cameraSetSHA256: cameraSetSHA256,
            outcome: outcome
        ) else {
            return nil
        }
        self.iteration = iteration
        self.cameraCount = cameraCount
        self.cameraSetSHA256 = cameraSetSHA256
        self.outcome = outcome
    }

    enum CodingKeys: String, CodingKey {
        case iteration
        case cameraCount
        case evaluatedCount
        case isFullSet
        case status
        case cameraSetSHA256
        case meanPSNR
        case views
        case failure
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let iteration = try container.decode(Int.self, forKey: .iteration)
        let cameraCount = try container.decode(Int.self, forKey: .cameraCount)
        let evaluatedCount = try container.decode(Int.self, forKey: .evaluatedCount)
        let isFullSet = try container.decode(Bool.self, forKey: .isFullSet)
        let status = try container.decode(Status.self, forKey: .status)
        let cameraSetSHA256 = try container.decode(String.self, forKey: .cameraSetSHA256)
        let meanPSNR = try container.decodeIfPresent(Double.self, forKey: .meanPSNR)
        let views = try container.decode([View].self, forKey: .views)
        let failure = try container.decodeIfPresent(String.self, forKey: .failure)

        guard views.count == evaluatedCount,
              isFullSet == (evaluatedCount == cameraCount) else {
            throw DecodingError.dataCorruptedError(
                forKey: .evaluatedCount,
                in: container,
                debugDescription: "Holdout evaluation counts do not match views"
            )
        }

        let outcome: Outcome
        switch status {
        case .ok:
            guard failure == nil, let meanPSNR else {
                throw DecodingError.dataCorruptedError(
                    forKey: .status,
                    in: container,
                    debugDescription: "Holdout status ok requires meanPSNR and no failure"
                )
            }
            outcome = .ok(meanPSNR: meanPSNR, views: views)
        case .empty:
            guard failure == nil, meanPSNR == nil, views.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .status,
                    in: container,
                    debugDescription: "Holdout status empty forbids views, meanPSNR, and failure"
                )
            }
            outcome = .empty
        case .partial:
            guard let failure else {
                throw DecodingError.dataCorruptedError(
                    forKey: .failure,
                    in: container,
                    debugDescription: "Holdout status partial requires failure"
                )
            }
            outcome = .partial(meanPSNR: meanPSNR, views: views, failure: failure)
        }

        guard let validated = Self(
            iteration: iteration,
            cameraCount: cameraCount,
            cameraSetSHA256: cameraSetSHA256,
            outcome: outcome
        ) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Holdout evaluation invariants failed"
                )
            )
        }
        self = validated
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(iteration, forKey: .iteration)
        try container.encode(cameraCount, forKey: .cameraCount)
        try container.encode(evaluatedCount, forKey: .evaluatedCount)
        try container.encode(isFullSet, forKey: .isFullSet)
        try container.encode(status, forKey: .status)
        try container.encode(cameraSetSHA256, forKey: .cameraSetSHA256)
        try container.encodeIfPresent(meanPSNR, forKey: .meanPSNR)
        try container.encode(views, forKey: .views)
        try container.encodeIfPresent(failure, forKey: .failure)
    }

    private static func isValid(
        iteration: Int,
        cameraCount: Int,
        cameraSetSHA256: String,
        outcome: Outcome
    ) -> Bool {
        let prefix = "sha256:"
        guard iteration > 0,
              cameraCount > 0,
              cameraSetSHA256.hasPrefix(prefix) else {
            return false
        }
        let digest = cameraSetSHA256.dropFirst(prefix.count)
        guard digest.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return false
        }

        let views: [View]
        switch outcome {
        case .ok(let meanPSNR, let evaluatedViews):
            guard meanPSNR.isFinite, !evaluatedViews.isEmpty else { return false }
            views = evaluatedViews
        case .empty:
            return true
        case .partial(let meanPSNR, let evaluatedViews, let failure):
            guard !failure.isEmpty,
                  meanPSNR.map(\.isFinite) ?? true,
                  meanPSNR == nil || !evaluatedViews.isEmpty else {
                return false
            }
            views = evaluatedViews
        }

        guard views.count <= cameraCount else { return false }
        var indices = Set<Int>()
        for view in views {
            guard view.index >= 0,
                  view.index < cameraCount,
                  indices.insert(view.index).inserted,
                  SparseSceneSnapshot.isPlainFileName(view.name),
                  view.psnr.isFinite else {
                return false
            }
        }
        return true
    }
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
    public let rasterRecovery: RasterRecoveryState
    public let droppedIntersectionCount: Int
    public let sceneBounds: SplatSceneBounds
    public let outputBytes: Int64
    public let inputDigest: String
    public let geometryDigest: String
    public let trainerBuildDigest: String
    public let latestCheckpoint: MsplatCheckpointReceipt?
    public var holdoutEvaluation: MsplatHoldoutEvaluation? = nil

    public var rasterFallbackCount: Int { rasterRecovery.fallbackCount }
    public var rasterExactFallbackElapsedSeconds: Double { rasterRecovery.exactFallbackElapsedSeconds }
    public var rasterExactBufferGrowthCount: Int { rasterRecovery.exactBufferGrowthCount }
    public var rasterExactBufferBytesAdded: Int64 { rasterRecovery.exactBufferBytesAdded }
    public var rasterReplayElapsedSeconds: Double { rasterRecovery.replayElapsedSeconds }
    public var rasterPeakExactIntersectionCapacity: Int64 { rasterRecovery.peakExactIntersectionCapacity }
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
        let resume: MsplatResumeRequest?
        if let resumeFrom {
            resume = MsplatResumeRequest(directory: resumeFrom, checkpoint: savedCheckpoint)
        } else if savedCheckpoint != nil {
            throw MsplatEventProtocolError("invalid saved training memory budget")
        } else {
            resume = nil
        }
        let preview: MsplatPreviewRequest?
        if let previewPath {
            preview = MsplatPreviewRequest(outputPath: previewPath, intervalSeconds: previewIntervalSeconds)
        } else if previewIntervalSeconds != nil {
            throw MsplatEventProtocolError("preview interval requires a preview path")
        } else {
            preview = nil
        }
        return try await runTrain(
            msplatPath: msplatPath,
            metallibPath: metallibPath,
            datasetPath: datasetPath,
            outputPath: outputPath,
            expectedIdentity: expectedIdentity,
            sfmFisherPath: sfmFisherPath,
            checkpointPath: requestedCheckpointPath,
            resume: resume,
            profile: profile,
            seed: seed,
            iterationLimit: iterationLimit,
            plateauWindow: plateauWindow,
            memoryBudgetBytes: memoryBudgetBytes,
            preview: preview,
            onProgress: onProgress,
            onCheckpoint: onCheckpoint,
            onRasterFallback: onRasterFallback,
            onPreview: onPreview,
            onPreviewDisabled: onPreviewDisabled,
            onLog: onLog
        )
    }

    public func runTrain(
        msplatPath: URL,
        metallibPath: URL,
        datasetPath: URL,
        outputPath: URL,
        expectedIdentity: MsplatDatasetIdentity,
        sfmFisherPath: URL? = nil,
        checkpointPath requestedCheckpointPath: URL? = nil,
        resume: MsplatResumeRequest? = nil,
        profile: DetailProfile,
        seed: UInt64,
        iterationLimit: Int? = nil,
        plateauWindow: Int? = nil,
        memoryBudgetBytes: Int64,
        preview: MsplatPreviewRequest? = nil,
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

        if let resume {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resume.directory.path, isDirectory: &isDir), isDir.boolValue else {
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
        if let resume {
            arguments += ["--resume", resume.directory.path]
            if let savedCheckpoint = resume.checkpoint {
                guard savedCheckpoint.memoryBudgetBytes > 0 else {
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
        }

        if let preview {
            let previewStandard = preview.outputPath.standardizedFileURL.resolvingSymlinksInPath()
            if previewStandard == outputPath.standardizedFileURL.resolvingSymlinksInPath() {
                throw MsplatEventProtocolError("preview path collides with the final output")
            }
            for (tree, name) in [(checkpointPath, "the checkpoint directory"), (datasetPath, "the dataset")] {
                let root = tree.standardizedFileURL.resolvingSymlinksInPath()
                if previewStandard == root || previewStandard.pathComponents.starts(with: root.pathComponents) {
                    throw MsplatEventProtocolError("preview path collides with \(name)")
                }
            }
            try fm.createDirectory(at: preview.outputPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            arguments += ["--preview-output", preview.outputPath.path]
            if let intervalSeconds = preview.intervalSeconds {
                arguments += ["--preview-interval-seconds", String(intervalSeconds)]
            }
        }

        let events = MsplatEventStream(
            contract: contract, seed: seed, memoryBudgetBytes: memoryBudgetBytes,
            expectedIdentity: expectedIdentity, checkpointURL: checkpointPath,
            resumeRequested: resume != nil, savedCheckpoint: resume?.checkpoint,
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
        func subprocessFailure() -> SubprocessFailure {
            SubprocessFailure(
                tool: "msplat", command: "train", exitCode: result.exitCode,
                terminationReason: result.terminationReason,
                stdoutTail: TextTails.tailLines(result.stdout, limit: 40),
                stderrTail: TextTails.tailLines(result.stderr, limit: 40)
            )
        }
        // native trainer exit codes: 78 = bad resume contract, 75 = out of memory, 71 = Metal alloc failed
        switch try events.outcome() {
        case .resumeRejected(let rejection):
            guard result.exitCode == 78, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("resume_rejected must terminate with configuration status 78")
            }
            throw rejection
        case .memoryBudgetExceeded(let memoryFailure):
            guard result.exitCode == 75, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("raster_memory_budget_exceeded must terminate with temporary-failure status 75")
            }
            throw memoryFailure
        case .resourceLimitExceeded(let resourceFailure):
            guard result.exitCode == 75, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("raster_resource_limit_exceeded must terminate with temporary-failure status 75")
            }
            throw resourceFailure
        case .metalAllocationUnavailable(let allocationFailure):
            guard result.exitCode == 71, result.terminationReason == .exit else {
                throw MsplatEventProtocolError("metal_allocation_unavailable must terminate with operating-system status 71")
            }
            throw allocationFailure
        case .awaitingStart:
            guard result.exitCode == 0 else { throw subprocessFailure() }
            throw MsplatEventProtocolError("event stream is missing started")
        case .running, .cancelled:
            guard result.exitCode == 0 else { throw subprocessFailure() }
            throw MsplatEventProtocolError("event stream is missing completed")
        case .completed(let completion):
            guard result.exitCode == 0 else { throw subprocessFailure() }
            try validateAndPublishOutput(staging: stagingOutputPath, destination: outputPath, completion: completion)
            return completion
        }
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
    enum Outcome {
        case awaitingStart
        case running
        case completed(MsplatTrainingResult)
        case cancelled(iteration: Int, checkpoint: MsplatCheckpointReceipt, expectation: MsplatCheckpointExpectation)
        case resumeRejected(MsplatResumeRejected)
        case memoryBudgetExceeded(MsplatRasterMemoryBudgetExceeded)
        case resourceLimitExceeded(MsplatRasterResourceLimitExceeded)
        case metalAllocationUnavailable(MsplatMetalAllocationUnavailable)
    }

    private struct RunningState {
        let startIteration: Int
        var lastIteration: Int
        var earlyStopIteration: Int?
        var cancellationRequestedAt: Int?
        let cameraCount: Int
        let inputDigest: String
        let geometryDigest: String
        let trainerBuildDigest: String
        var lastPeakMemoryBytes: Int64
        var latestCheckpoint: MsplatCheckpointReceipt?
        var recovery: RasterRecoveryState
        var lastPreviewPublication: Int
        var holdoutEvaluation: MsplatHoldoutEvaluation?
    }

    private enum Phase {
        case awaitingStart
        case running(RunningState)
        case completed(MsplatTrainingResult)
        case cancelled(iteration: Int, checkpoint: MsplatCheckpointReceipt, expectation: MsplatCheckpointExpectation)
        case resumeRejected(MsplatResumeRejected)
        case memoryBudgetExceeded(MsplatRasterMemoryBudgetExceeded)
        case resourceLimitExceeded(MsplatRasterResourceLimitExceeded)
        case metalAllocationUnavailable(MsplatMetalAllocationUnavailable)
        case protocolFailed(Error)
    }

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
    private var lineCount = 0
    private var phase: Phase = .awaitingStart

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
        let effect: AcceptedEffect? = lock.withLock {
            lineCount += 1
            if case .protocolFailed = phase { return nil }
            do {
                let event = try MsplatNativeEvent.decodeClosedSchema(from: Data(trimmed.utf8))
                return try accept(event)
            } catch {
                phase = .protocolFailed(
                    error is MsplatEventProtocolError
                        ? error
                        : MsplatEventProtocolError("event record is invalid: \(error.localizedDescription)")
                )
                return nil
            }
        }
        if let progress = effect?.progress { onProgress(progress) }
        if let checkpoint = effect?.checkpoint { onCheckpoint(checkpoint) }
        if let rasterFallback = effect?.rasterFallback { onRasterFallback(rasterFallback) }
        if let preview = effect?.preview { onPreview(preview) }
        if let previewDisabled = effect?.previewDisabled { onPreviewDisabled(previewDisabled) }
    }

    func outcome() throws -> Outcome {
        try lock.withLock {
            switch phase {
            case .awaitingStart:
                return .awaitingStart
            case .running:
                return .running
            case .completed(let result):
                return .completed(result)
            case .cancelled(let iteration, let checkpoint, let expectation):
                return .cancelled(iteration: iteration, checkpoint: checkpoint, expectation: expectation)
            case .resumeRejected(let rejection):
                return .resumeRejected(rejection)
            case .memoryBudgetExceeded(let failure):
                return .memoryBudgetExceeded(failure)
            case .resourceLimitExceeded(let failure):
                return .resourceLimitExceeded(failure)
            case .metalAllocationUnavailable(let failure):
                return .metalAllocationUnavailable(failure)
            case .protocolFailed(let error):
                throw error
            }
        }
    }

    func finishInterruption() throws -> MsplatTrainingInterrupted? {
        let evidence: (MsplatCheckpointReceipt, MsplatCheckpointExpectation)? = try lock.withLock {
            switch phase {
            case .protocolFailed(let error):
                throw error
            case .cancelled(_, let checkpoint, let expectation):
                return (checkpoint, expectation)
            case .awaitingStart, .running, .completed, .resumeRejected,
                 .memoryBudgetExceeded, .resourceLimitExceeded, .metalAllocationUnavailable:
                return nil
            }
        }
        guard let evidence else { return nil }
        try MsplatCheckpointValidator.validate(checkpointURL: checkpointURL, receipt: evidence.0, expectation: evidence.1)
        return MsplatTrainingInterrupted(completedIteration: evidence.0.iteration, checkpoint: evidence.0)
    }

    private func accept(_ event: MsplatNativeEvent) throws -> AcceptedEffect? {
        guard event.schemaVersion == 2 else { throw MsplatEventProtocolError("event schema must be 2") }
        guard event.sequence == nextSequence else {
            throw MsplatEventProtocolError("event sequence \(event.sequence) does not match expected \(nextSequence)")
        }
        nextSequence += 1
        switch phase {
        case .awaitingStart, .running:
            break
        case .completed, .cancelled, .resumeRejected,
             .memoryBudgetExceeded, .resourceLimitExceeded,
             .metalAllocationUnavailable, .protocolFailed:
            throw MsplatEventProtocolError("event arrived after a terminal event")
        }

        switch event.event {
        case "resume_rejected":
            guard case .awaitingStart = phase,
                  resumeRequested, event.sequence == 1,
                  let raw = event.reason, let reason = MsplatResumeRejectionReason(rawValue: raw) else {
                throw MsplatEventProtocolError("resume_rejected is invalid or unsolicited")
            }
            phase = .resumeRejected(MsplatResumeRejected(reason: reason))
            return nil

        case "started":
            guard case .awaitingStart = phase,
                  event.sequence == 1,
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
                  resumeRequested || iteration == 0 else {
                throw MsplatEventProtocolError("event started identity or run contract does not match the prepared dataset")
            }
            try validateContract(event)
            let startedRecovery = try recoveryState(from: event, fallbackCount: startedFallbackCount, through: iteration)
            if !resumeRequested, startedRecovery != .none {
                throw MsplatEventProtocolError("fresh training started with raster recovery history")
            }
            phase = .running(RunningState(
                startIteration: iteration,
                lastIteration: iteration,
                earlyStopIteration: nil,
                cancellationRequestedAt: nil,
                cameraCount: eventCameraCount,
                inputDigest: eventInputDigest,
                geometryDigest: eventGeometryDigest,
                trainerBuildDigest: eventTrainerBuildDigest,
                lastPeakMemoryBytes: 0,
                latestCheckpoint: nil,
                recovery: startedRecovery,
                lastPreviewPublication: 0,
                holdoutEvaluation: nil
            ))
            return nil

        case "raster_replay":
            guard case .running(let state) = phase,
                  let prefix = event.iteration, prefix >= state.lastIteration, prefix < contract.iterationLimit,
                  event.firstOverflowIteration == prefix + 1,
                  let cam = event.cameraIndex, cam >= 0, cam < state.cameraCount,
                  let intersections = event.intersectionCount, intersections > 2_048,
                  event.budgetBytes == memoryBudgetBytes,
                  let req = event.requiredBytes, req > 0, req <= memoryBudgetBytes else {
                throw MsplatEventProtocolError("event raster_replay record is invalid")
            }
            return nil

        case "raster_fallback":
            guard case .running(var state) = phase,
                  let iteration = event.iteration, iteration >= state.lastIteration, iteration <= contract.iterationLimit,
                  let fallbackCount = event.fallbackCount, fallbackCount > state.recovery.fallbackCount,
                  let intersections = event.intersectionCount, intersections > 2_048,
                  let allocBytes = event.allocationBytes, allocBytes > 0, allocBytes <= memoryBudgetBytes else {
                throw MsplatEventProtocolError("event raster_fallback record is invalid")
            }
            let updated = try recoveryState(from: event, fallbackCount: fallbackCount, through: iteration)
            guard updated.isAtLeast(state.recovery) else {
                throw MsplatEventProtocolError("event raster_fallback metrics decreased")
            }
            state.recovery = updated
            phase = .running(state)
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
            phase = .memoryBudgetExceeded(MsplatRasterMemoryBudgetExceeded(
                iteration: iteration, requiredBytes: req,
                budgetBytes: memoryBudgetBytes, intersectionCount: event.intersectionCount
            ))
            return nil

        case "raster_resource_limit_exceeded":
            guard let iteration = event.iteration,
                  validFailureIteration(iteration, sequence: event.sequence),
                  let req = event.requiredBytes,
                  let maxBuf = event.maximumBufferBytes, maxBuf > 0, req > maxBuf,
                  event.intersectionCount.map({ $0 > 0 }) ?? true else {
                throw MsplatEventProtocolError("event raster_resource_limit_exceeded record is invalid")
            }
            phase = .resourceLimitExceeded(MsplatRasterResourceLimitExceeded(
                iteration: iteration, requiredBytes: req,
                maximumBufferBytes: maxBuf, intersectionCount: event.intersectionCount
            ))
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
            phase = .metalAllocationUnavailable(MsplatMetalAllocationUnavailable(
                iteration: iteration, requestedBytes: reqBytes, currentAllocatedBytes: curAlloc,
                requiredBytes: totalReq, budgetBytes: memoryBudgetBytes,
                recommendedWorkingSetBytes: recWorkingSet, maximumBufferBytes: maxBuf,
                intersectionCount: event.intersectionCount
            ))
            return nil

        case "checkpoint_loaded", "checkpoint_completed":
            guard case .running(var state) = phase else {
                throw MsplatEventProtocolError("checkpoint event arrived before started")
            }
            let receipt = try checkpointReceipt(from: event, state: state)
            if event.event == "checkpoint_loaded" {
                guard resumeRequested, state.latestCheckpoint == nil,
                      receipt.iteration == state.startIteration, receipt.rasterRecovery == state.recovery else {
                    throw MsplatEventProtocolError("checkpoint_loaded does not match requested resume")
                }
            } else if let previous = state.latestCheckpoint {
                guard receipt.iteration > previous.iteration,
                      receipt.iteration < contract.iterationLimit,
                      receipt.rasterRecovery.isAtLeast(previous.rasterRecovery),
                      receipt.rasterRecovery == state.recovery else {
                    throw MsplatEventProtocolError("checkpoint iterations are not strictly increasing")
                }
            } else {
                guard !resumeRequested, receipt.iteration == 0, receipt.rasterRecovery == state.recovery else {
                    throw MsplatEventProtocolError("initial checkpoint_completed is invalid")
                }
            }
            guard receipt.peakMemoryBytes >= state.lastPeakMemoryBytes else {
                throw MsplatEventProtocolError("checkpoint peak memory decreased")
            }
            state.lastPeakMemoryBytes = receipt.peakMemoryBytes
            if event.event == "checkpoint_loaded", let savedCheckpoint {
                guard receipt.generation == savedCheckpoint.generation,
                      receipt.iteration == savedCheckpoint.iteration,
                      receipt.payloadSHA256 == savedCheckpoint.payloadSHA256,
                      receipt.payloadBytes == savedCheckpoint.payloadBytes,
                      receipt.gaussianCount == savedCheckpoint.gaussianCount else {
                    throw MsplatEventProtocolError("loaded checkpoint differs from the validated generation")
                }
                state.latestCheckpoint = savedCheckpoint
                phase = .running(state)
                return nil
            }
            state.latestCheckpoint = receipt
            phase = .running(state)
            return AcceptedEffect(checkpoint: receipt)

        case "progress":
            guard case .running(var state) = phase,
                  let iteration = event.iteration, let limit = event.iterationLimit,
                  let gaussianCount = event.gaussianCount, let elapsed = event.elapsedSeconds,
                  let rate = event.iterationsPerSecond, let eta = event.etaSeconds,
                  iteration > state.lastIteration, iteration <= contract.iterationLimit,
                  limit == contract.iterationLimit, gaussianCount > 0,
                  finiteNonNegative(elapsed), finiteNonNegative(rate), finiteNonNegative(eta) else {
                throw MsplatEventProtocolError("event progress record is invalid")
            }
            let lossSample: MsplatLossSample?
            switch (event.loss, event.lossIteration) {
            case (nil, nil):
                lossSample = nil
            case let (loss?, lossIteration?):
                guard let sample = MsplatLossSample(value: loss, iteration: lossIteration),
                      sample.iteration <= iteration else {
                    throw MsplatEventProtocolError("event progress loss evidence is invalid")
                }
                lossSample = sample
            default:
                throw MsplatEventProtocolError("event progress loss evidence is invalid")
            }
            state.lastIteration = iteration
            phase = .running(state)
            return AcceptedEffect(progress: MsplatTrainingProgress(
                iteration: iteration, iterationLimit: limit, gaussianCount: gaussianCount,
                elapsedSeconds: elapsed, iterationsPerSecond: rate, etaSeconds: eta,
                lossSample: lossSample
            ))

        case "preview_published":
            guard case .running(var state) = phase,
                  event.previewSchema == 1,
                  let iteration = event.iteration, let publication = event.previewPublication,
                  let previewCount = event.previewGaussianCount, let sourceCount = event.sourceGaussianCount,
                  let bytes = event.previewBytes, let sha256 = event.previewSHA256,
                  iteration > 0, iteration <= contract.iterationLimit, publication > state.lastPreviewPublication,
                  previewCount > 0, sourceCount > 0, previewCount <= sourceCount,
                  bytes > 0, isSHA256(sha256),
                  let center = event.sceneCenter, center.count == 3, center.allSatisfy(\.isFinite),
                  let radius = event.sceneRadius, radius.isFinite, radius > 0 else {
                throw MsplatEventProtocolError("event preview_published record is invalid")
            }
            state.lastPreviewPublication = publication
            phase = .running(state)
            return AcceptedEffect(preview: MsplatPreviewReceipt(
                iteration: iteration, publication: publication,
                previewGaussianCount: previewCount, sourceGaussianCount: sourceCount,
                bytes: bytes, sha256: sha256,
                sceneBounds: SplatSceneBounds(center: .init(x: center[0], y: center[1], z: center[2]), radius: radius)
            ))

        case "preview_disabled":
            guard case .running = phase,
                  let iteration = event.iteration,
                  iteration > 0, iteration <= contract.iterationLimit,
                  let reason = event.reason, !reason.isEmpty else {
                throw MsplatEventProtocolError("event preview_disabled record is invalid")
            }
            return AcceptedEffect(previewDisabled: reason)

        case "early_stop":
            guard case .running(var state) = phase,
                  state.earlyStopIteration == nil,
                  event.reason == MsplatStopReason.plateau.rawValue,
                  event.plateauWindow == contract.plateauWindow,
                  let iteration = event.iteration, iteration >= state.lastIteration, iteration <= contract.iterationLimit,
                  let lastImprovement = event.lastImprovementIteration,
                  lastImprovement >= 0, lastImprovement <= iteration,
                  iteration - lastImprovement >= contract.plateauWindow,
                  let loss = event.loss, loss.isFinite, loss >= 0,
                  event.lossIteration == iteration else {
                throw MsplatEventProtocolError("event early_stop record is invalid")
            }
            state.lastIteration = iteration
            state.earlyStopIteration = iteration
            phase = .running(state)
            return nil

        case "cancellation_requested":
            guard case .running(var state) = phase,
                  state.cancellationRequestedAt == nil,
                  let iteration = event.iteration, iteration >= state.lastIteration, iteration <= contract.iterationLimit,
                  event.signal.map({ $0 > 0 }) == true else {
                throw MsplatEventProtocolError("event cancellation_requested record is invalid")
            }
            state.cancellationRequestedAt = iteration
            phase = .running(state)
            return nil

        case "cancelled":
            guard case .running(let state) = phase,
                  let requestedAt = state.cancellationRequestedAt,
                  let iteration = event.iteration, iteration >= requestedAt,
                  let checkpoint = state.latestCheckpoint,
                  event.checkpointIteration == checkpoint.iteration,
                  event.checkpointGeneration == checkpoint.generation,
                  event.checkpointPayloadSHA256 == checkpoint.payloadSHA256,
                  event.inputDigest == state.inputDigest,
                  event.geometryDigest == state.geometryDigest,
                  event.memoryBudgetBytes == memoryBudgetBytes,
                  event.rasterFallbackCount == checkpoint.rasterFallbackCount,
                  event.droppedIntersectionCount == 0 else {
                throw MsplatEventProtocolError("event cancelled record has no matching checkpoint")
            }
            let cancelledRecovery = try recoveryState(
                from: event,
                fallbackCount: checkpoint.rasterFallbackCount,
                through: checkpoint.iteration
            )
            guard cancelledRecovery == checkpoint.rasterRecovery else {
                throw MsplatEventProtocolError("event cancelled raster metrics are not durable")
            }
            let expectation = MsplatCheckpointExpectation(
                trainerVersion: MsplatRunner.trainerVersion,
                trainerBuildDigest: checkpoint.trainerBuildDigest,
                profile: contract.argument,
                iterationLimit: contract.iterationLimit,
                plateauWindow: contract.plateauWindow,
                seed: seed,
                cameraCount: state.cameraCount,
                inputDigest: state.inputDigest,
                geometryDigest: state.geometryDigest,
                memoryBudgetBytes: checkpoint.memoryBudgetBytes
            )
            phase = .cancelled(iteration: iteration, checkpoint: checkpoint, expectation: expectation)
            return nil

        case "holdout_eval":
            guard case .running(var state) = phase else {
                throw MsplatEventProtocolError("event holdout_eval record is invalid")
            }
            state.holdoutEvaluation = try acceptHoldoutEvaluation(event, state: state)
            phase = .running(state)
            return nil

        case "completed":
            guard case .running(var state) = phase,
                  let iteration = event.iteration, let gaussianCount = event.gaussianCount,
                  let elapsed = event.elapsedSeconds, let peakMemoryBytes = event.peakMemoryBytes,
                  let outputBytes = event.outputBytes,
                  let center = event.sceneCenter, center.count == 3, center.allSatisfy(\.isFinite),
                  let radius = event.sceneRadius, radius.isFinite, radius > 0,
                  let rawStop = event.stopReason, let stopReason = MsplatStopReason(rawValue: rawStop),
                  iteration >= state.lastIteration, iteration > 0, iteration <= contract.iterationLimit,
                  gaussianCount > 0, finiteNonNegative(elapsed),
                  peakMemoryBytes > 0, peakMemoryBytes >= state.lastPeakMemoryBytes, outputBytes > 0 else {
                throw MsplatEventProtocolError("event completed record is invalid")
            }
            try validateContract(event)
            try validateIdentity(event, against: state)
            guard event.memoryBudgetBytes == memoryBudgetBytes,
                  let completedFallbackCount = event.rasterFallbackCount,
                  completedFallbackCount == state.recovery.fallbackCount,
                  event.droppedIntersectionCount == 0 else {
                throw MsplatEventProtocolError("event completed raster evidence is incomplete or unsafe")
            }
            let completedRecovery = try recoveryState(from: event, fallbackCount: completedFallbackCount, through: iteration)
            guard completedRecovery.isAtLeast(state.recovery),
                  completedRecovery.fitsElapsedSeconds(elapsed) else {
                throw MsplatEventProtocolError("event completed raster metrics are inconsistent")
            }
            state.recovery = completedRecovery
            try validateCompletedHoldout(event, completedIteration: iteration, evaluation: state.holdoutEvaluation)
            if stopReason == .iterationLimit && iteration != contract.iterationLimit {
                throw MsplatEventProtocolError("event iteration-limit completion stopped early")
            }
            if stopReason == .plateau && state.earlyStopIteration != iteration {
                throw MsplatEventProtocolError("event plateau completion has no matching early_stop")
            }
            if stopReason == .iterationLimit && state.earlyStopIteration != nil {
                throw MsplatEventProtocolError("event iteration-limit completion followed early_stop")
            }
            phase = .completed(MsplatTrainingResult(
                profile: contract.profile,
                iterationLimit: contract.iterationLimit,
                plateauWindow: contract.plateauWindow,
                completedIteration: iteration,
                stopReason: stopReason,
                gaussianCount: gaussianCount,
                elapsedSeconds: elapsed,
                peakMemoryBytes: peakMemoryBytes,
                memoryBudgetBytes: memoryBudgetBytes,
                rasterRecovery: state.recovery,
                droppedIntersectionCount: 0,
                sceneBounds: SplatSceneBounds(center: ScenePoint3D(x: center[0], y: center[1], z: center[2]), radius: radius),
                outputBytes: outputBytes,
                inputDigest: state.inputDigest,
                geometryDigest: state.geometryDigest,
                trainerBuildDigest: state.trainerBuildDigest,
                latestCheckpoint: state.latestCheckpoint,
                holdoutEvaluation: state.holdoutEvaluation
            ))
            return nil

        default:
            throw MsplatEventProtocolError("event type \(event.event) is not valid during training")
        }
    }

    private func validFailureIteration(_ iteration: Int, sequence: UInt64) -> Bool {
        switch phase {
        case .running(let state):
            return iteration >= state.lastIteration && iteration <= contract.iterationLimit
        case .awaitingStart:
            return sequence == 1 && iteration == 0
        default:
            return false
        }
    }

    private func acceptHoldoutEvaluation(_ event: MsplatNativeEvent, state: RunningState) throws -> MsplatHoldoutEvaluation {
        let invalid = MsplatEventProtocolError("event holdout_eval record is invalid")
        guard state.holdoutEvaluation == nil,
              let iteration = event.iteration, iteration > 0, iteration >= state.lastIteration, iteration <= contract.iterationLimit,
              let cameraCount = event.holdoutCameraCount, cameraCount > 0,
              let evaluated = event.holdoutEvaluated, evaluated >= 0, evaluated <= cameraCount,
              event.fullSet == (evaluated == cameraCount),
              let rawStatus = event.status, let status = MsplatHoldoutEvaluation.Status(rawValue: rawStatus),
              let digest = event.holdoutCameraSetSHA256,
              let rawViews = event.holdoutViews, rawViews.count == evaluated else {
            throw invalid
        }
        let views = rawViews.map { MsplatHoldoutEvaluation.View(index: $0.index, name: $0.name, psnr: $0.psnr) }
        let outcome: MsplatHoldoutEvaluation.Outcome
        switch status {
        case .ok:
            guard event.failure == nil, let meanPSNR = event.holdoutPSNR else { throw invalid }
            outcome = .ok(meanPSNR: meanPSNR, views: views)
        case .empty:
            guard event.failure == nil, event.holdoutPSNR == nil, views.isEmpty else { throw invalid }
            outcome = .empty
        case .partial:
            guard let failure = event.failure, !failure.isEmpty else { throw invalid }
            outcome = .partial(meanPSNR: event.holdoutPSNR, views: views, failure: failure)
        }
        guard let evaluation = MsplatHoldoutEvaluation(
            iteration: iteration,
            cameraCount: cameraCount,
            cameraSetSHA256: digest,
            outcome: outcome
        ) else {
            throw invalid
        }
        return evaluation
    }

    private func validateCompletedHoldout(
        _ event: MsplatNativeEvent,
        completedIteration: Int,
        evaluation: MsplatHoldoutEvaluation?
    ) throws {
        let reported = (event.holdoutPSNR, event.holdoutPSNRIteration, event.holdoutCameraCount)
        switch (reported, evaluation) {
        case ((nil, nil, nil), nil): return
        case ((nil, nil, nil), let evaluation?)
            where (!evaluation.isFullSet || evaluation.status != .ok) && evaluation.iteration == completedIteration:
            return
        case ((let psnr?, let iter?, let count?), let evaluation?)
            where evaluation.isFullSet && evaluation.status == .ok && evaluation.iteration == completedIteration &&
                psnr == evaluation.meanPSNR && iter == evaluation.iteration && count == evaluation.cameraCount:
            return
        default:
            throw MsplatEventProtocolError("event completed held-out evidence does not match holdout_eval")
        }
    }

    private func checkpointReceipt(from event: MsplatNativeEvent, state: RunningState) throws -> MsplatCheckpointReceipt {
        guard let iteration = event.iteration, iteration >= 0, iteration < contract.iterationLimit,
              let generation = event.checkpointGeneration, generation.count == 73,
              let payloadSHA256 = event.checkpointPayloadSHA256, isSHA256(payloadSHA256),
              let payloadBytes = event.checkpointPayloadBytes, payloadBytes > 0,
              let gaussianCount = event.gaussianCount, gaussianCount > 0,
              let peakMemoryBytes = event.peakMemoryBytes, peakMemoryBytes > 0,
              event.memoryBudgetBytes == memoryBudgetBytes,
              let fallbackCount = event.rasterFallbackCount,
              event.droppedIntersectionCount == 0,
              event.version == MsplatRunner.trainerVersion,
              event.profile == contract.argument, event.seed == seed,
              event.inputDigest == state.inputDigest, event.geometryDigest == state.geometryDigest,
              event.trainerBuildDigest == state.trainerBuildDigest else {
            throw MsplatEventProtocolError("checkpoint event record is invalid")
        }
        let recovery = try recoveryState(from: event, fallbackCount: fallbackCount, through: iteration)
        return MsplatCheckpointReceipt(
            iteration: iteration, generation: generation, payloadSHA256: payloadSHA256,
            payloadBytes: payloadBytes, gaussianCount: gaussianCount,
            peakMemoryBytes: peakMemoryBytes, memoryBudgetBytes: memoryBudgetBytes,
            rasterRecovery: recovery,
            droppedIntersectionCount: 0,
            inputDigest: state.inputDigest, geometryDigest: state.geometryDigest, trainerBuildDigest: state.trainerBuildDigest
        )
    }

    private func validateContract(_ event: MsplatNativeEvent) throws {
        guard event.profile == contract.argument, event.seed == seed,
              event.iterationLimit == contract.iterationLimit, event.plateauWindow == contract.plateauWindow else {
            throw MsplatEventProtocolError("event profile, seed, or budget does not match the request")
        }
    }

    private func validateIdentity(_ event: MsplatNativeEvent, against state: RunningState) throws {
        guard event.version == MsplatRunner.trainerVersion,
              event.inputDigest == state.inputDigest,
              event.geometryDigest == state.geometryDigest,
              event.trainerBuildDigest == state.trainerBuildDigest else {
            throw MsplatEventProtocolError("event identity does not match started")
        }
    }

    private func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func finiteNonNegative(_ value: Double) -> Bool { value.isFinite && value >= 0 }

    private func recoveryState(
        from event: MsplatNativeEvent,
        fallbackCount: Int,
        through iteration: Int
    ) throws -> RasterRecoveryState {
        guard let exactFallback = event.rasterExactFallbackElapsedSeconds,
              let growthCount = event.rasterExactBufferGrowthCount,
              let addedBytes = event.rasterExactBufferBytesAdded,
              let replay = event.rasterReplayElapsedSeconds,
              let peakCap = event.rasterPeakExactIntersectionCapacity else {
            throw MsplatEventProtocolError("event raster recovery evidence is incomplete")
        }
        guard let recovery = RasterRecoveryState(
            fallbackCount: fallbackCount,
            exactFallbackElapsedSeconds: exactFallback,
            exactBufferGrowthCount: growthCount,
            exactBufferBytesAdded: addedBytes,
            replayElapsedSeconds: replay,
            peakExactIntersectionCapacity: peakCap,
            throughIteration: iteration,
            memoryBudgetBytes: memoryBudgetBytes
        ) else {
            throw MsplatEventProtocolError("event raster recovery evidence is inconsistent")
        }
        return recovery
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
