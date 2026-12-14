import CryptoKit
import Darwin
import Foundation

public struct MsplatCheckpointReceipt: Sendable, Equatable {
    public let iteration: Int
    public let generation: String
    public let payloadSHA256: String
    public let payloadBytes: Int64
    public let gaussianCount: Int
    public let peakMemoryBytes: Int64
    public let memoryBudgetBytes: Int64
    public let rasterRecovery: RasterRecoveryState
    public let droppedIntersectionCount: Int
    public let inputDigest: String
    public let geometryDigest: String
    public let trainerBuildDigest: String

    public var rasterFallbackCount: Int { rasterRecovery.fallbackCount }
    public var rasterExactFallbackElapsedSeconds: Double { rasterRecovery.exactFallbackElapsedSeconds }
    public var rasterExactBufferGrowthCount: Int { rasterRecovery.exactBufferGrowthCount }
    public var rasterExactBufferBytesAdded: Int64 { rasterRecovery.exactBufferBytesAdded }
    public var rasterReplayElapsedSeconds: Double { rasterRecovery.replayElapsedSeconds }
    public var rasterPeakExactIntersectionCapacity: Int64 { rasterRecovery.peakExactIntersectionCapacity }

    public init(
        iteration: Int,
        generation: String,
        payloadSHA256: String,
        payloadBytes: Int64,
        gaussianCount: Int,
        peakMemoryBytes: Int64,
        memoryBudgetBytes: Int64,
        rasterRecovery: RasterRecoveryState,
        droppedIntersectionCount: Int,
        inputDigest: String,
        geometryDigest: String,
        trainerBuildDigest: String
    ) {
        self.iteration = iteration
        self.generation = generation
        self.payloadSHA256 = payloadSHA256
        self.payloadBytes = payloadBytes
        self.gaussianCount = gaussianCount
        self.peakMemoryBytes = peakMemoryBytes
        self.memoryBudgetBytes = memoryBudgetBytes
        self.rasterRecovery = rasterRecovery
        self.droppedIntersectionCount = droppedIntersectionCount
        self.inputDigest = inputDigest
        self.geometryDigest = geometryDigest
        self.trainerBuildDigest = trainerBuildDigest
    }
}

struct CheckpointGeneration: Sendable, Equatable {
    let iteration: Int
    let manifestSHA256: String
    let rawValue: String

    init?(rawValue: String) {
        guard rawValue.count == 73 else { return nil }
        let bytes = Array(rawValue.utf8)
        guard bytes[8] == 45,
              bytes[0..<8].allSatisfy({ (48...57).contains($0) }),
              bytes[9...].allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let iteration = Int(rawValue.prefix(8)) else {
            return nil
        }
        self.iteration = iteration
        self.manifestSHA256 = String(rawValue.dropFirst(9))
        self.rawValue = rawValue
    }

    init(iteration: Int, manifestSHA256: String) {
        self.iteration = iteration
        self.manifestSHA256 = manifestSHA256
        self.rawValue = String(format: "%08d", iteration) + "-" + manifestSHA256
    }
}

public struct MsplatTrainingInterrupted: Error, Sendable, Equatable {
    public let completedIteration: Int
    public let checkpoint: MsplatCheckpointReceipt

    public init(completedIteration: Int, checkpoint: MsplatCheckpointReceipt) {
        self.completedIteration = completedIteration
        self.checkpoint = checkpoint
    }
}

struct MsplatCheckpointExpectation: Sendable {
    let trainerVersion: String
    let trainerBuildDigest: String
    let profile: String
    let iterationLimit: Int
    let plateauWindow: Int
    let seed: UInt64
    let cameraCount: Int
    let inputDigest: String
    let geometryDigest: String
    let memoryBudgetBytes: Int64
}

public struct MsplatTrainerChangedError: Error, LocalizedError, Sendable {
    public var errorDescription: String? {
        "Saved training cannot resume in this version of EasySplat. Your saved progress is unchanged."
    }
}

public struct MsplatRunPolicyMismatchError: Error, LocalizedError, Sendable {
    public var errorDescription: String? {
        "This version can’t train with the saved split policy. Use the version that created the project. Saved progress is unchanged."
    }
}

enum MsplatCheckpointValidator {
    private static let maximumManifestBytes = 4 * 1_024 * 1_024
    private static let maximumPayloadBytes: Int64 = 32 * 1_024 * 1_024 * 1_024
    private static let manifestKeys: Set<String> = [
        "backing_capacity", "best_camera_losses", "camera_count", "camera_draw_count",
        "dropped_intersection_count", "elapsed_seconds", "gaussian_count", "geometry_digest", "input_digest",
        "iteration", "iteration_limit", "last_improvement_iteration", "latest_loss",
        "latest_loss_iteration", "memory_budget_bytes", "payload_bytes", "payload_file", "payload_schema",
        "payload_sha256", "plateau_window", "profile", "schema_version", "seed",
        "raster_exact_buffer_bytes_added", "raster_exact_buffer_growth_count",
        "raster_exact_fallback_elapsed_seconds", "raster_fallback_count",
        "raster_peak_exact_intersection_capacity", "raster_replay_elapsed_seconds",
        "trainer_build_digest", "trainer_version",
    ]

    static func validate(
        checkpointURL: URL,
        receipt: MsplatCheckpointReceipt,
        expectation: MsplatCheckpointExpectation
    ) throws {
        try validate(
            checkpointURL: checkpointURL,
            receipt: receipt,
            expectation: expectation,
            preloaded: nil
        )
    }

    private static func validate(
        checkpointURL: URL,
        receipt: MsplatCheckpointReceipt,
        expectation: MsplatCheckpointExpectation,
        preloaded: (generation: String, data: Data, manifest: Manifest)?
    ) throws {
        guard let parsedGeneration = CheckpointGeneration(rawValue: receipt.generation),
              isSHA256(receipt.payloadSHA256),
              isSHA256(receipt.inputDigest),
              isSHA256(receipt.geometryDigest),
              isSHA256(receipt.trainerBuildDigest),
              receipt.inputDigest == expectation.inputDigest,
              receipt.geometryDigest == expectation.geometryDigest,
              receipt.trainerBuildDigest == expectation.trainerBuildDigest,
              receipt.iteration >= 0,
              receipt.payloadBytes > 0,
              receipt.payloadBytes <= maximumPayloadBytes,
              receipt.gaussianCount > 0,
              receipt.peakMemoryBytes > 0,
              receipt.memoryBudgetBytes == expectation.memoryBudgetBytes,
              receipt.rasterRecovery.isValid(throughIteration: receipt.iteration),
              receipt.rasterRecovery.fitsMemoryBudget(receipt.memoryBudgetBytes),
              receipt.droppedIntersectionCount == 0 else {
            throw MsplatCheckpointValidationError("checkpoint receipt is invalid")
        }

        let root = checkpointURL.standardizedFileURL
        try requireDirectory(root, name: "checkpoint root")
        let generationsURL = root.appendingPathComponent("generations", isDirectory: true)
        try requireDirectory(generationsURL, name: "checkpoint generations")
        let currentURL = root.appendingPathComponent("CURRENT")
        let currentData = try boundedData(from: currentURL, maximumBytes: 128)
        guard String(data: currentData, encoding: .utf8) == receipt.generation + "\n" else {
            throw MsplatCheckpointValidationError("checkpoint CURRENT does not match the event receipt")
        }

        let generationURL = generationsURL
            .appendingPathComponent(receipt.generation, isDirectory: true)
        try requireDirectory(generationURL, name: "checkpoint generation")
        let contents = try ProjectPaths.artifactEntries(in: generationURL)
        guard Set(contents.map(\.lastPathComponent)) == ["manifest.json", "state.msplat"] else {
            throw MsplatCheckpointValidationError("checkpoint generation has unexpected contents")
        }

        let manifestURL = generationURL.appendingPathComponent("manifest.json")
        let payloadURL = generationURL.appendingPathComponent("state.msplat")
        let manifestData = try boundedData(from: manifestURL, maximumBytes: maximumManifestBytes)
        let manifest: Manifest
        if let preloaded, preloaded.generation == receipt.generation, preloaded.data == manifestData {
            manifest = preloaded.manifest
        } else {
            guard let object = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
                  Set(object.keys) == manifestKeys else {
                throw MsplatCheckpointValidationError("checkpoint manifest keys do not match schema 3")
            }
            manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        }

        guard manifest.schemaVersion == 3,
              manifest.payloadSchema == 2 || manifest.payloadSchema == 4,
              manifest.trainerVersion == expectation.trainerVersion,
              manifest.trainerBuildDigest == expectation.trainerBuildDigest,
              manifest.profile == expectation.profile,
              manifest.iterationLimit == expectation.iterationLimit,
              manifest.plateauWindow == expectation.plateauWindow,
              manifest.seed == expectation.seed,
              manifest.cameraCount == expectation.cameraCount,
              manifest.cameraDrawCount == manifest.iteration,
              manifest.inputDigest == expectation.inputDigest,
              manifest.geometryDigest == expectation.geometryDigest,
              manifest.memoryBudgetBytes == expectation.memoryBudgetBytes,
              manifest.iteration >= 0,
              manifest.iteration < expectation.iterationLimit,
              manifest.iteration == receipt.iteration,
              manifest.gaussianCount == receipt.gaussianCount,
              manifest.rasterRecovery == receipt.rasterRecovery,
              manifest.rasterRecovery.isValid(throughIteration: manifest.iteration),
              manifest.rasterRecovery.fitsMemoryBudget(manifest.memoryBudgetBytes),
              manifest.droppedIntersectionCount == 0,
              manifest.gaussianCount > 0,
              manifest.backingCapacity >= manifest.gaussianCount,
              manifest.payloadFile == "state.msplat",
              manifest.payloadSHA256 == receipt.payloadSHA256,
              isSHA256(manifest.payloadSHA256),
              manifest.payloadBytes == receipt.payloadBytes,
              manifest.lastImprovementIteration >= 0,
              manifest.lastImprovementIteration <= max(manifest.iteration, 500),
              manifest.elapsedSeconds.isFinite,
              manifest.elapsedSeconds >= 0,
              manifest.rasterRecovery.fitsElapsedSeconds(manifest.elapsedSeconds),
              manifest.bestCameraLosses.count == expectation.cameraCount,
              manifest.bestCameraLosses.allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } ?? true }),
              manifest.latestLoss.map({ $0.value >= 0 && $0.iteration <= manifest.iteration }) ?? true else {
            throw MsplatCheckpointValidationError("checkpoint manifest does not match this training run")
        }

        let generationDigest = SHA256.hash(data: manifestData).hexString
        guard parsedGeneration == CheckpointGeneration(iteration: receipt.iteration, manifestSHA256: generationDigest) else {
            throw MsplatCheckpointValidationError("checkpoint generation name does not match its manifest")
        }

        let payloadValues = try payloadURL.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        guard payloadValues.isRegularFile == true,
              payloadValues.isSymbolicLink != true,
              Int64(payloadValues.fileSize ?? -1) == receipt.payloadBytes else {
            throw MsplatCheckpointValidationError("checkpoint payload is not an ordinary file of the declared size")
        }
        let actualPayloadDigest = try sha256(
            of: payloadURL,
            expectedBytes: receipt.payloadBytes
        )
        guard actualPayloadDigest == receipt.payloadSHA256 else {
            throw MsplatCheckpointValidationError("checkpoint payload hash does not match its receipt")
        }
    }

    static func validateResume(
        checkpointURL: URL,
        artifact: TrainingArtifact
    ) throws -> MsplatCheckpointReceipt {
        try validateResume(checkpointURL: checkpointURL, artifact: artifact, current: nil)
    }

    private static func validateResume(
        checkpointURL: URL,
        artifact: TrainingArtifact,
        current: (generation: String, data: Data, manifest: Manifest)?
    ) throws -> MsplatCheckpointReceipt {
        do {
            guard artifact.schemaVersion == TrainingArtifact.currentSchemaVersion,
                  artifact.completionStatus == .checkpointed,
                  artifact.trainerVersion == MsplatRunner.trainerVersion,
                  artifact.runtimeVersion == MsplatRunner.runtimeVersion,
                  artifact.checkpointPath == "Training/checkpoints/msplat",
                  artifact.outputPath == nil,
                  isSHA256(artifact.trainerBuildDigest),
                  isSHA256(artifact.inputDigest),
                  isSHA256(artifact.geometryDigest),
                  let recordedPayloadDigest = artifact.checkpointDigest,
                  isSHA256(recordedPayloadDigest),
                  artifact.completedIteration >= 0,
                  artifact.completedIteration < artifact.iterationLimit,
                  artifact.gaussianCount > 0,
                  artifact.peakMemoryBytes > 0,
                  artifact.memoryBudgetBytes > 0,
                  let artifactRecovery = RasterRecoveryState(
                      fallbackCount: artifact.rasterFallbackCount,
                      exactFallbackElapsedSeconds: artifact.rasterExactFallbackElapsedSeconds,
                      exactBufferGrowthCount: artifact.rasterExactBufferGrowthCount,
                      exactBufferBytesAdded: artifact.rasterExactBufferBytesAdded,
                      replayElapsedSeconds: artifact.rasterReplayElapsedSeconds,
                      peakExactIntersectionCapacity: artifact.rasterPeakExactIntersectionCapacity,
                      throughIteration: artifact.completedIteration,
                      memoryBudgetBytes: artifact.memoryBudgetBytes
                  ),
                  artifact.droppedIntersectionCount == 0,
                  artifact.sceneBounds == nil else {
                throw MsplatCheckpointValidationError("training manifest has no compatible resume record")
            }
            let peakMemoryBytes = artifact.peakMemoryBytes

            let loaded = try current ?? readResumeManifest(checkpointURL: checkpointURL)
            let (generation, _, manifest) = loaded
            let receipt = MsplatCheckpointReceipt(
                iteration: manifest.iteration,
                generation: generation,
                payloadSHA256: manifest.payloadSHA256,
                payloadBytes: manifest.payloadBytes,
                gaussianCount: manifest.gaussianCount,
                peakMemoryBytes: peakMemoryBytes,
                memoryBudgetBytes: manifest.memoryBudgetBytes,
                rasterRecovery: manifest.rasterRecovery,
                droppedIntersectionCount: 0,
                inputDigest: manifest.inputDigest,
                geometryDigest: manifest.geometryDigest,
                trainerBuildDigest: manifest.trainerBuildDigest
            )
            let profile: String
            switch artifact.detailProfile {
            case .fast: profile = "fast"
            case .balanced: profile = "balanced"
            case .highDetail: profile = "high-detail"
            }
            try validate(
                checkpointURL: checkpointURL,
                receipt: receipt,
                expectation: MsplatCheckpointExpectation(
                    trainerVersion: artifact.trainerVersion,
                    trainerBuildDigest: artifact.trainerBuildDigest,
                    profile: profile,
                    iterationLimit: artifact.iterationLimit,
                    plateauWindow: artifact.plateauWindow,
                    seed: artifact.cameraOrderSeed,
                    cameraCount: manifest.cameraCount,
                    inputDigest: artifact.inputDigest,
                    geometryDigest: artifact.geometryDigest,
                    memoryBudgetBytes: artifact.memoryBudgetBytes
                ),
                preloaded: loaded
            )
            guard receipt.iteration >= artifact.completedIteration,
                  receipt.rasterRecovery.isAtLeast(artifactRecovery),
                  receipt.iteration != artifact.completedIteration
                    || (
                        receipt.payloadSHA256 == recordedPayloadDigest
                            && receipt.rasterRecovery == artifactRecovery
                    ) else {
                throw MsplatCheckpointValidationError("checkpoint is older than its training manifest")
            }
            return receipt
        } catch let error as MsplatRunPolicyMismatchError {
            throw error
        } catch let error as MsplatCheckpointValidationError {
            throw error
        } catch {
            throw MsplatCheckpointValidationError(error.localizedDescription)
        }
    }

    static func recordResumeTransition(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        artifact: TrainingArtifact,
        msplatPath: URL,
        metallibPath: URL,
        memoryBudgetBytes: Int64,
        resourceAdmission: TrainingResourceAdmission
    ) throws {
        let buildDigest = try ToolchainManager.nativeTrainerBuildDigest(
            executable: msplatPath,
            metallib: metallibPath
        )
        guard buildDigest != artifact.trainerBuildDigest
            || memoryBudgetBytes != artifact.memoryBudgetBytes else { return }
        guard artifact.completionStatus == .checkpointed,
              memoryBudgetBytes >= artifact.minimumResumeBudgetBytes,
              validTransitionAdmission(
                  budget: memoryBudgetBytes, admission: resourceAdmission
              ),
              let files = try TrainingArtifactStore.CheckpointResumeFiles(
                  paths: paths, projectRootDescriptor: projectRootDescriptor, artifact: artifact
              ) else {
            throw MsplatResumeTransitionError("could not bind the admitted resume to saved training")
        }

        let checkpointURL = paths.msplatCheckpointURL
        try files.verifyCheckpointRoot()
        let current = try readResumeManifest(checkpointURL: checkpointURL)
        let source = try validateResume(checkpointURL: checkpointURL, artifact: artifact, current: current)
        let transition = ResumeTransition(
            schemaVersion: 1,
            sourceManifestSHA256: files.sourceManifestSHA256,
            sourceGeneration: source.generation,
            sourceCameraCount: current.manifest.cameraCount,
            trainerBuildDigest: buildDigest,
            memoryBudgetBytes: memoryBudgetBytes,
            resourceAdmission: resourceAdmission
        )
        try files.recordTransition(JSONEncoder().encode(transition))
    }

    private enum ResumeTransitionStatus {
        case none
        case awaitingTrainerAdvance
        case recoverable(TrainingArtifact, generation: String)
    }

    static func recoverResumeArtifact(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        artifact: TrainingArtifact
    ) throws -> TrainingArtifact? {
        guard artifact.completionStatus == .checkpointed else { return nil }
        do {
            guard let files = try TrainingArtifactStore.CheckpointResumeFiles(
                paths: paths, projectRootDescriptor: projectRootDescriptor, artifact: artifact
            ), let data = try files.readTransition() else { return nil }
            let checkpointURL = paths.msplatCheckpointURL
            switch try evaluateResumeTransition(
                data: data,
                files: files,
                checkpointURL: checkpointURL,
                artifact: artifact
            ) {
            case .none, .awaitingTrainerAdvance:
                return nil
            case .recoverable(let recovered, let generation):
                guard try readCurrentManifest(checkpointURL: checkpointURL).0 == generation else {
                    throw MsplatResumeTransitionError("the checkpoint changed during recovery")
                }
                try files.persistRecoveredArtifact(recovered)
                return recovered
            }
        } catch let error as MsplatRunPolicyMismatchError {
            throw error
        } catch let error as MsplatResumeTransitionError {
            throw error
        } catch {
            throw MsplatResumeTransitionError(error.localizedDescription)
        }
    }

    private static func evaluateResumeTransition(
        data: Data,
        files: TrainingArtifactStore.CheckpointResumeFiles,
        checkpointURL: URL,
        artifact: TrainingArtifact
    ) throws -> ResumeTransitionStatus {
        let transition = try JSONDecoder().decode(ResumeTransition.self, from: data)
        guard transition.sourceManifestSHA256 == files.sourceManifestSHA256 else { return .none }

        let current = try readResumeManifest(checkpointURL: checkpointURL)
        let (generation, _, manifest) = current
        guard manifest.trainerBuildDigest != artifact.trainerBuildDigest
            || manifest.memoryBudgetBytes != artifact.memoryBudgetBytes else {
            return .awaitingTrainerAdvance
        }
        guard transition.schemaVersion == 1,
              let sourceGeneration = CheckpointGeneration(rawValue: transition.sourceGeneration),
              sourceGeneration.iteration >= artifact.completedIteration,
              manifest.iteration > sourceGeneration.iteration,
              manifest.cameraCount == transition.sourceCameraCount,
              manifest.trainerBuildDigest == transition.trainerBuildDigest,
              manifest.memoryBudgetBytes == transition.memoryBudgetBytes,
              transition.memoryBudgetBytes >= artifact.minimumResumeBudgetBytes,
              validTransitionAdmission(
                  budget: transition.memoryBudgetBytes,
                  admission: transition.resourceAdmission
              ) else {
            throw MsplatResumeTransitionError("the checkpoint does not match the admitted resume")
        }

        var recovered = artifact
        recovered.trainerBuildDigest = transition.trainerBuildDigest
        recovered.memoryBudgetBytes = transition.memoryBudgetBytes
        recovered.resourceAdmission = transition.resourceAdmission
        let receipt = try validateResume(
            checkpointURL: checkpointURL, artifact: recovered, current: current
        )
        recovered.completedIteration = receipt.iteration
        recovered.checkpointDigest = receipt.payloadSHA256
        recovered.gaussianCount = receipt.gaussianCount
        recovered.rasterFallbackCount = receipt.rasterFallbackCount
        recovered.rasterExactFallbackElapsedSeconds = receipt.rasterExactFallbackElapsedSeconds
        recovered.rasterExactBufferGrowthCount = receipt.rasterExactBufferGrowthCount
        recovered.rasterExactBufferBytesAdded = receipt.rasterExactBufferBytesAdded
        recovered.rasterReplayElapsedSeconds = receipt.rasterReplayElapsedSeconds
        recovered.rasterPeakExactIntersectionCapacity = receipt.rasterPeakExactIntersectionCapacity
        return .recoverable(recovered, generation: generation)
    }

    private static func validTransitionAdmission(
        budget: Int64,
        admission: TrainingResourceAdmission
    ) -> Bool {
        TrainingMemoryBudget.isValid(admission)
            && budget > 0
            && UInt64(budget) <= admission.allowedTrainerBytes
    }

    private static func readResumeManifest(
        checkpointURL: URL
    ) throws -> (generation: String, data: Data, manifest: Manifest) {
        let (generation, data) = try readCurrentManifest(checkpointURL: checkpointURL)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MsplatCheckpointValidationError("checkpoint manifest is not an object")
        }
        if object["densification_policy"] != nil {
            throw MsplatRunPolicyMismatchError()
        }
        guard Set(object.keys) == manifestKeys else {
            throw MsplatCheckpointValidationError("checkpoint manifest keys do not match schema 3")
        }
        return (generation, data, try JSONDecoder().decode(Manifest.self, from: data))
    }

    static func hasSavedSplitPolicy(in paths: ProjectPaths) -> Bool {
        guard let checkpointURL = try? paths.resolveProjectRelativePath("Training/checkpoints/msplat"),
              let (_, data) = try? readCurrentManifest(checkpointURL: checkpointURL),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
        return object["densification_policy"] != nil
    }

    private static func readCurrentManifest(checkpointURL: URL) throws -> (String, Data) {
        let root = checkpointURL.standardizedFileURL
        try requireDirectory(root, name: "checkpoint root")
        let generationsURL = root.appendingPathComponent("generations", isDirectory: true)
        try requireDirectory(generationsURL, name: "checkpoint generations")
        let currentData = try boundedData(
            from: root.appendingPathComponent("CURRENT"),
            maximumBytes: 128
        )
        guard let current = String(data: currentData, encoding: .utf8),
              current.hasSuffix("\n"),
              current.dropLast().contains(where: { !$0.isNewline }),
              current.filter(\.isNewline).count == 1 else {
            throw MsplatCheckpointValidationError("checkpoint CURRENT is malformed")
        }
        let generation = String(current.dropLast())
        guard CheckpointGeneration(rawValue: generation) != nil else {
            throw MsplatCheckpointValidationError("checkpoint CURRENT generation is invalid")
        }
        let generationURL = generationsURL.appendingPathComponent(generation, isDirectory: true)
        try requireDirectory(generationURL, name: "checkpoint generation")
        let manifestURL = generationURL.appendingPathComponent("manifest.json")
        let manifestData = try boundedData(from: manifestURL, maximumBytes: maximumManifestBytes)
        return (generation, manifestData)
    }

    private static func boundedData(from url: URL, maximumBytes: Int) throws -> Data {
        try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes)
    }

    private static func requireDirectory(_ url: URL, name: String) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw MsplatCheckpointValidationError("\(name) is missing or unsafe")
        }
    }

    private static func sha256(of url: URL, expectedBytes: Int64) throws -> String {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw MsplatCheckpointValidationError("checkpoint payload could not be opened safely")
        }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_size == expectedBytes else {
            throw MsplatCheckpointValidationError("checkpoint payload changed before hashing")
        }
        var hasher = SHA256()
        var consumed: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_024 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else {
                throw MsplatCheckpointValidationError("checkpoint payload could not be read")
            }
            if count == 0 { break }
            consumed += Int64(count)
            guard consumed <= expectedBytes else {
                throw MsplatCheckpointValidationError("checkpoint payload grew while hashing")
            }
            buffer.withUnsafeBytes {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count)))
            }
        }
        guard consumed == expectedBytes else {
            throw MsplatCheckpointValidationError("checkpoint payload size changed while hashing")
        }
        return hasher.finalize().hexString
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    private struct ResumeTransition: Codable {
        let schemaVersion: Int
        let sourceManifestSHA256: String
        let sourceGeneration: String
        let sourceCameraCount: Int
        let trainerBuildDigest: String
        let memoryBudgetBytes: Int64
        let resourceAdmission: TrainingResourceAdmission
    }

    private struct Manifest: Decodable {
        let backingCapacity: Int
        let bestCameraLosses: [Double?]
        let cameraCount: Int
        let cameraDrawCount: Int
        let elapsedSeconds: Double
        let droppedIntersectionCount: Int
        let gaussianCount: Int
        let geometryDigest: String
        let inputDigest: String
        let iteration: Int
        let iterationLimit: Int
        let lastImprovementIteration: Int
        let latestLoss: MsplatLossSample?
        let memoryBudgetBytes: Int64
        let payloadBytes: Int64
        let payloadFile: String
        let payloadSchema: Int
        let payloadSHA256: String
        let plateauWindow: Int
        let profile: String
        let rasterRecovery: RasterRecoveryState
        let schemaVersion: Int
        let seed: UInt64
        let trainerBuildDigest: String
        let trainerVersion: String

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            backingCapacity = try container.decode(Int.self, forKey: .backingCapacity)
            bestCameraLosses = try container.decode([Double?].self, forKey: .bestCameraLosses)
            cameraCount = try container.decode(Int.self, forKey: .cameraCount)
            cameraDrawCount = try container.decode(Int.self, forKey: .cameraDrawCount)
            elapsedSeconds = try container.decode(Double.self, forKey: .elapsedSeconds)
            droppedIntersectionCount = try container.decode(Int.self, forKey: .droppedIntersectionCount)
            gaussianCount = try container.decode(Int.self, forKey: .gaussianCount)
            geometryDigest = try container.decode(String.self, forKey: .geometryDigest)
            inputDigest = try container.decode(String.self, forKey: .inputDigest)
            iteration = try container.decode(Int.self, forKey: .iteration)
            iterationLimit = try container.decode(Int.self, forKey: .iterationLimit)
            lastImprovementIteration = try container.decode(Int.self, forKey: .lastImprovementIteration)
            let rawLatestLoss = try container.decodeIfPresent(Double.self, forKey: .latestLoss)
            let rawLatestLossIteration = try container.decode(Int.self, forKey: .latestLossIteration)
            switch (rawLatestLoss, rawLatestLossIteration) {
            case (nil, 0):
                latestLoss = nil
            case let (value?, lossIteration):
                guard let sample = MsplatLossSample(value: value, iteration: lossIteration),
                      sample.value >= 0,
                      sample.iteration <= iteration else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .latestLoss,
                        in: container,
                        debugDescription: "checkpoint manifest latest loss evidence is inconsistent"
                    )
                }
                latestLoss = sample
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .latestLossIteration,
                    in: container,
                    debugDescription: "checkpoint manifest latest loss evidence is inconsistent"
                )
            }
            memoryBudgetBytes = try container.decode(Int64.self, forKey: .memoryBudgetBytes)
            payloadBytes = try container.decode(Int64.self, forKey: .payloadBytes)
            payloadFile = try container.decode(String.self, forKey: .payloadFile)
            payloadSchema = try container.decode(Int.self, forKey: .payloadSchema)
            payloadSHA256 = try container.decode(String.self, forKey: .payloadSHA256)
            plateauWindow = try container.decode(Int.self, forKey: .plateauWindow)
            profile = try container.decode(String.self, forKey: .profile)
            guard let recovery = RasterRecoveryState(
                fallbackCount: try container.decode(Int.self, forKey: .rasterFallbackCount),
                exactFallbackElapsedSeconds: try container.decode(Double.self, forKey: .rasterExactFallbackElapsedSeconds),
                exactBufferGrowthCount: try container.decode(Int.self, forKey: .rasterExactBufferGrowthCount),
                exactBufferBytesAdded: try container.decode(Int64.self, forKey: .rasterExactBufferBytesAdded),
                replayElapsedSeconds: try container.decode(Double.self, forKey: .rasterReplayElapsedSeconds),
                peakExactIntersectionCapacity: try container.decode(Int64.self, forKey: .rasterPeakExactIntersectionCapacity),
                throughIteration: iteration,
                memoryBudgetBytes: memoryBudgetBytes
            ) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .rasterFallbackCount,
                    in: container,
                    debugDescription: "checkpoint manifest raster recovery metrics are inconsistent"
                )
            }
            rasterRecovery = recovery
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            seed = try container.decode(UInt64.self, forKey: .seed)
            trainerBuildDigest = try container.decode(String.self, forKey: .trainerBuildDigest)
            trainerVersion = try container.decode(String.self, forKey: .trainerVersion)
        }

        enum CodingKeys: String, CodingKey {
            case backingCapacity = "backing_capacity"
            case bestCameraLosses = "best_camera_losses"
            case cameraCount = "camera_count"
            case cameraDrawCount = "camera_draw_count"
            case elapsedSeconds = "elapsed_seconds"
            case droppedIntersectionCount = "dropped_intersection_count"
            case gaussianCount = "gaussian_count"
            case geometryDigest = "geometry_digest"
            case inputDigest = "input_digest"
            case iteration
            case iterationLimit = "iteration_limit"
            case lastImprovementIteration = "last_improvement_iteration"
            case latestLoss = "latest_loss"
            case latestLossIteration = "latest_loss_iteration"
            case memoryBudgetBytes = "memory_budget_bytes"
            case payloadBytes = "payload_bytes"
            case payloadFile = "payload_file"
            case payloadSchema = "payload_schema"
            case payloadSHA256 = "payload_sha256"
            case plateauWindow = "plateau_window"
            case profile
            case rasterExactBufferBytesAdded = "raster_exact_buffer_bytes_added"
            case rasterExactBufferGrowthCount = "raster_exact_buffer_growth_count"
            case rasterExactFallbackElapsedSeconds = "raster_exact_fallback_elapsed_seconds"
            case rasterFallbackCount = "raster_fallback_count"
            case rasterPeakExactIntersectionCapacity = "raster_peak_exact_intersection_capacity"
            case rasterReplayElapsedSeconds = "raster_replay_elapsed_seconds"
            case schemaVersion = "schema_version"
            case seed
            case trainerBuildDigest = "trainer_build_digest"
            case trainerVersion = "trainer_version"
        }
    }
}

struct MsplatResumeTransitionError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        "Could not recover the saved training checkpoint. \(message)"
    }
}

struct MsplatCheckpointValidationError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        "Native trainer checkpoint validation failed: \(message)"
    }
}

private extension Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
