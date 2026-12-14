import CryptoKit
import Darwin
import Foundation

public struct ColmapBundleAdjustmentOptions: Sendable {
    public var maxNumIterations: Int
    public var refineFocalLength: Bool
    public var refinePrincipalPoint: Bool
    public var refineExtraParams: Bool
    public var refineExtrinsics: Bool

    public init(
        maxNumIterations: Int = 50,
        refineFocalLength: Bool = true,
        refinePrincipalPoint: Bool = false,
        refineExtraParams: Bool = false,
        refineExtrinsics: Bool = true
    ) {
        self.maxNumIterations = max(1, maxNumIterations)
        self.refineFocalLength = refineFocalLength
        self.refinePrincipalPoint = refinePrincipalPoint
        self.refineExtraParams = refineExtraParams
        self.refineExtrinsics = refineExtrinsics
    }
}

public enum ColmapMapperOptionsValidationError: Error, LocalizedError, Equatable {
    case invalidRatio(String)
    case invalidTolerance(String)
    case nonPositiveValue(String)
    case randomSeedOutOfRange

    public var errorDescription: String? {
        switch self {
        case .invalidRatio(let name): return "\(name) must be finite and greater than one."
        case .invalidTolerance(let name): return "\(name) must be finite and nonnegative."
        case .nonPositiveValue(let name): return "\(name) must be greater than zero."
        case .randomSeedOutOfRange: return "Mapper random seed must fit in a signed 32-bit integer."
        }
    }
}

enum ColmapMappingPolicy {
    static let minimumPairInlierCount = 15
    static let maximumAcceptedRecoverableViewLoss = 2
}

public struct ColmapMapperSnapshotOptions: Sendable, Equatable {
    public let directory: URL
    public let registrationInterval: Int

    public init(directory: URL, registrationInterval: Int) {
        self.directory = directory
        self.registrationInterval = max(1, registrationInterval)
    }
}

public struct ColmapMapperOptions: Sendable, Equatable {
    public let globalFramesRatio: Double
    public let globalPointsRatio: Double
    public let localMaxRefinements: Int
    public let globalMaxRefinements: Int
    public let globalMaxNumIterations: Int
    public let localMaxNumIterations: Int
    public let localFunctionTolerance: Double
    public let globalFunctionTolerance: Double
    public let localImageCount: Int
    public let randomSeed: Int32
    public let refineFocalLength: Bool

    public init(
        globalFramesRatio: Double,
        globalPointsRatio: Double,
        localMaxRefinements: Int,
        globalMaxRefinements: Int,
        globalMaxNumIterations: Int,
        localMaxNumIterations: Int = 10,
        localFunctionTolerance: Double = 0.001,
        globalFunctionTolerance: Double = 0.000_001,
        localImageCount: Int = 6,
        randomSeed: UInt64,
        refineFocalLength: Bool
    ) throws {
        guard globalFramesRatio.isFinite, globalFramesRatio > 1 else {
            throw ColmapMapperOptionsValidationError.invalidRatio("Global frame ratio")
        }
        guard globalPointsRatio.isFinite, globalPointsRatio > 1 else {
            throw ColmapMapperOptionsValidationError.invalidRatio("Global point ratio")
        }
        guard localMaxRefinements > 0 else {
            throw ColmapMapperOptionsValidationError.nonPositiveValue("Local refinement limit")
        }
        guard globalMaxRefinements > 0 else {
            throw ColmapMapperOptionsValidationError.nonPositiveValue("Global refinement limit")
        }
        guard globalMaxNumIterations > 0 else {
            throw ColmapMapperOptionsValidationError.nonPositiveValue("Global iteration limit")
        }
        guard localMaxNumIterations > 0 else {
            throw ColmapMapperOptionsValidationError.nonPositiveValue("Local iteration limit")
        }
        guard localFunctionTolerance.isFinite, localFunctionTolerance >= 0 else {
            throw ColmapMapperOptionsValidationError.invalidTolerance("Local function tolerance")
        }
        guard globalFunctionTolerance.isFinite, globalFunctionTolerance >= 0 else {
            throw ColmapMapperOptionsValidationError.invalidTolerance("Global function tolerance")
        }
        guard localImageCount > 0 else {
            throw ColmapMapperOptionsValidationError.nonPositiveValue("Local image count")
        }
        guard let randomSeed = Int32(exactly: randomSeed) else {
            throw ColmapMapperOptionsValidationError.randomSeedOutOfRange
        }

        self.globalFramesRatio = globalFramesRatio
        self.globalPointsRatio = globalPointsRatio
        self.localMaxRefinements = localMaxRefinements
        self.globalMaxRefinements = globalMaxRefinements
        self.globalMaxNumIterations = globalMaxNumIterations
        self.localMaxNumIterations = localMaxNumIterations
        self.localFunctionTolerance = localFunctionTolerance
        self.globalFunctionTolerance = globalFunctionTolerance
        self.localImageCount = localImageCount
        self.randomSeed = randomSeed
        self.refineFocalLength = refineFocalLength
    }
}

public enum ColmapVocabularyRetrievalOptionsValidationError: Error, LocalizedError, Equatable {
    case candidateCountOutOfRange
    case neighborCountOutOfRange
    case neighborCountExceedsCandidateCount
    case minimumFrameSeparationOutOfRange
    case queryStrideOutOfRange
    case threadCountOutOfRange
    case memoryBudgetOutOfRange

    public var errorDescription: String? {
        switch self {
        case .candidateCountOutOfRange: return "Vocabulary candidate count must be between 1 and 256."
        case .neighborCountOutOfRange: return "Vocabulary neighbor count must be between 1 and 64."
        case .neighborCountExceedsCandidateCount: return "Vocabulary neighbor count cannot exceed the candidate count."
        case .minimumFrameSeparationOutOfRange: return "Vocabulary frame separation must be between 0 and 1,000,000."
        case .queryStrideOutOfRange: return "Vocabulary query stride must be between 1 and 1,000,000."
        case .threadCountOutOfRange: return "Vocabulary retrieval thread count must be between 1 and 64."
        case .memoryBudgetOutOfRange: return "Vocabulary retrieval memory budget must be between 64 MiB and 256 GiB."
        }
    }
}

public struct ColmapVocabularyRetrievalOptions: Sendable, Equatable {
    public static let minimumMemoryBudgetBytes: Int64 = 64 * 1_048_576
    public static let maximumMemoryBudgetBytes: Int64 = 256 * 1_024 * 1_048_576
    public static let defaultMemoryBudgetBytes: Int64 = 2 * 1_024 * 1_048_576

    public let candidateCount: Int
    public let returnedNeighborCount: Int
    public let minimumFrameSeparation: Int
    public let queryStride: Int
    public let threadCount: Int
    public let memoryBudgetBytes: Int64

    public init(
        candidateCount: Int,
        returnedNeighborCount: Int,
        minimumFrameSeparation: Int,
        queryStride: Int,
        threadCount: Int,
        memoryBudgetBytes: Int64 = ColmapVocabularyRetrievalOptions.defaultMemoryBudgetBytes
    ) throws {
        guard (1...256).contains(candidateCount) else {
            throw ColmapVocabularyRetrievalOptionsValidationError.candidateCountOutOfRange
        }
        guard (1...64).contains(returnedNeighborCount) else {
            throw ColmapVocabularyRetrievalOptionsValidationError.neighborCountOutOfRange
        }
        guard returnedNeighborCount <= candidateCount else {
            throw ColmapVocabularyRetrievalOptionsValidationError.neighborCountExceedsCandidateCount
        }
        guard (0...1_000_000).contains(minimumFrameSeparation) else {
            throw ColmapVocabularyRetrievalOptionsValidationError.minimumFrameSeparationOutOfRange
        }
        guard (1...1_000_000).contains(queryStride) else {
            throw ColmapVocabularyRetrievalOptionsValidationError.queryStrideOutOfRange
        }
        guard (1...64).contains(threadCount) else {
            throw ColmapVocabularyRetrievalOptionsValidationError.threadCountOutOfRange
        }
        guard (Self.minimumMemoryBudgetBytes...Self.maximumMemoryBudgetBytes).contains(memoryBudgetBytes) else {
            throw ColmapVocabularyRetrievalOptionsValidationError.memoryBudgetOutOfRange
        }
        self.candidateCount = candidateCount
        self.returnedNeighborCount = returnedNeighborCount
        self.minimumFrameSeparation = minimumFrameSeparation
        self.queryStride = queryStride
        self.threadCount = threadCount
        self.memoryBudgetBytes = memoryBudgetBytes
    }
}

public struct ColmapOptions: Sendable {
    public var useGPU: Bool
    public var extractThreads: Int
    public var matchThreads: Int
    public var maxNumFeatures: Int?
    public var maxNumMatches: Int?
    public var descriptorMatcher: DescriptorMatcher
    public var environment: [String: String]

    public init(
        useGPU: Bool,
        extractThreads: Int,
        matchThreads: Int,
        maxNumFeatures: Int? = nil,
        maxNumMatches: Int? = nil,
        descriptorMatcher: DescriptorMatcher = .faiss,
        environment: [String: String] = [:]
    ) {
        self.useGPU = useGPU
        self.extractThreads = extractThreads
        self.matchThreads = matchThreads
        self.maxNumFeatures = maxNumFeatures
        self.maxNumMatches = maxNumMatches
        self.descriptorMatcher = descriptorMatcher
        self.environment = environment
    }
}

public enum ColmapMatchesImporterOptionsValidationError: Error, LocalizedError, Equatable {
    case randomSeedOutOfRange

    public var errorDescription: String? {
        "Two-view geometry random seed must fit in a signed 32-bit integer."
    }
}

public enum ColmapRunnerError: Error, LocalizedError {
    case failed(command: String, exitCode: Int32, terminationReason: Process.TerminationReason, stdoutTail: String, stderrTail: String)
    case executionEvidenceUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case let .failed(command, exitCode, terminationReason, _, _):
            return "Colmap failed: \(command) (exit \(exitCode), reason: \(terminationReason))"
        case .executionEvidenceUnavailable(let command):
            return "COLMAP did not expose verified launch evidence for \(command)."
        }
    }
}

public struct ColmapImageGroupListInput: Sendable, Equatable {
    public let url: URL
    public let digest: String

    public init(url: URL, digest: String) {
        self.url = url
        self.digest = digest
    }
}

public enum ColmapPairWorkerInvocationContext: Sendable, Equatable {
    case matchesImporter(
        attemptOrdinal: Int,
        descriptorMatcher: DescriptorMatcher,
        scheduledPairCount: Int,
        pairListDigest: String,
        exactRecoveryReason: DescriptorMatcherRecoveryReason? = nil,
        retrievalRequestDigest: String? = nil,
        retrievalOutputDigest: String? = nil,
        matchReuse: ColmapMatchReuseEvidence? = nil
    )
    case vocabularyRetriever(
        attemptOrdinal: Int,
        descriptorMatcher: DescriptorMatcher,
        requestDigest: String,
        outputURL: URL
    )

    public var attemptOrdinal: Int {
        switch self {
        case .matchesImporter(let attemptOrdinal, _, _, _, _, _, _, _),
             .vocabularyRetriever(let attemptOrdinal, _, _, _):
            attemptOrdinal
        }
    }

    public var descriptorMatcher: DescriptorMatcher {
        switch self {
        case .matchesImporter(_, let descriptorMatcher, _, _, _, _, _, _),
             .vocabularyRetriever(_, let descriptorMatcher, _, _):
            descriptorMatcher
        }
    }

    public var matchReuse: ColmapMatchReuseEvidence? {
        switch self {
        case .matchesImporter(_, _, _, _, _, _, _, let matchReuse):
            matchReuse
        case .vocabularyRetriever:
            nil
        }
    }

    public func withMatchReuse(_ matchReuse: ColmapMatchReuseEvidence?) -> Self? {
        switch self {
        case let .matchesImporter(
            attemptOrdinal,
            descriptorMatcher,
            scheduledPairCount,
            pairListDigest,
            exactRecoveryReason,
            retrievalRequestDigest,
            retrievalOutputDigest,
            _
        ):
            .matchesImporter(
                attemptOrdinal: attemptOrdinal,
                descriptorMatcher: descriptorMatcher,
                scheduledPairCount: scheduledPairCount,
                pairListDigest: pairListDigest,
                exactRecoveryReason: exactRecoveryReason,
                retrievalRequestDigest: retrievalRequestDigest,
                retrievalOutputDigest: retrievalOutputDigest,
                matchReuse: matchReuse
            )
        case .vocabularyRetriever:
            nil
        }
    }
}

public struct ColmapMapperWorkerInvocationContext: Sendable, Equatable {
    public let pairGraphAttemptOrdinal: Int
    public let pairListDigest: String
    public let descriptorMatcher: DescriptorMatcher
    public let matchingDatabaseDigest: String

    public init(
        pairGraphAttemptOrdinal: Int,
        pairListDigest: String,
        descriptorMatcher: DescriptorMatcher,
        matchingDatabaseDigest: String
    ) {
        self.pairGraphAttemptOrdinal = pairGraphAttemptOrdinal
        self.pairListDigest = pairListDigest
        self.descriptorMatcher = descriptorMatcher
        self.matchingDatabaseDigest = matchingDatabaseDigest
    }
}

public struct ColmapModelConversionWorkerInvocationContext: Sendable, Equatable {
    public let mappingAttemptOrdinal: Int
    public let projectRootURL: URL
    public let candidateProjectRelativePath: String
    public let inputProjectRelativePath: String
    public let outputProjectRelativePath: String
    public let inputURL: URL
    public let outputURL: URL

    public init(
        mappingAttemptOrdinal: Int,
        projectRootURL: URL,
        candidateProjectRelativePath: String,
        inputProjectRelativePath: String,
        outputProjectRelativePath: String,
        inputURL: URL,
        outputURL: URL
    ) {
        self.mappingAttemptOrdinal = mappingAttemptOrdinal
        self.projectRootURL = projectRootURL
        self.candidateProjectRelativePath = candidateProjectRelativePath
        self.inputProjectRelativePath = inputProjectRelativePath
        self.outputProjectRelativePath = outputProjectRelativePath
        self.inputURL = inputURL
        self.outputURL = outputURL
    }
}

public final class ColmapRunner: @unchecked Sendable {
    private static let inheritedThreadEnvironmentKeys = Set(
        GeometryWorkerExecutionArtifact.canonicalRemovedThreadEnvironmentKeys
    )
    private static let dynamicLoaderEnvironmentKeys: Set<String> = [
        "DYLD_FALLBACK_FRAMEWORK_PATH", "DYLD_FALLBACK_LIBRARY_PATH",
        "DYLD_FORCE_FLAT_NAMESPACE", "DYLD_FRAMEWORK_PATH", "DYLD_IMAGE_SUFFIX",
        "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_ROOT_PATH",
        "DYLD_SHARED_CACHE_DIR", "DYLD_SHARED_CACHE_DONT_VALIDATE",
        "DYLD_SHARED_REGION", "DYLD_USE_CLOSURES",
        "DYLD_VERSIONED_FRAMEWORK_PATH", "DYLD_VERSIONED_LIBRARY_PATH",
    ]
    private static let inheritedProcessEnvironmentKeys: Set<String> = {
        inheritedThreadEnvironmentKeys
            .union(dynamicLoaderEnvironmentKeys)
            .union(RuntimeEnvironment.current.keys.filter { $0.hasPrefix("DYLD_") })
    }()

    private let runner: SubprocessRunning
    private let observerLock = NSLock()
    private var workerExecutionObserver: (@Sendable (ColmapWorkerInvocationEvidence) throws -> Void)?

    public init(runner: SubprocessRunning = SubprocessRunner()) {
        self.runner = runner
    }

    public func captureRuntimeClosure(colmapPath: URL) throws -> ColmapRuntimeClosureEvidence {
        try runtimeClosure(for: colmapPath).evidence
    }

    public func setWorkerExecutionObserver(
        _ observer: (@Sendable (ColmapWorkerInvocationEvidence) throws -> Void)?
    ) {
        observerLock.withLock { workerExecutionObserver = observer }
    }

    private func runtimeClosure(for colmapPath: URL) throws -> (evidence: ColmapRuntimeClosureEvidence, executableSHA256: String) {
        let binURL = colmapPath.deletingLastPathComponent()
        let rootURL = binURL.deletingLastPathComponent()
        guard colmapPath.lastPathComponent == "colmap",
              binURL.lastPathComponent == "bin",
              rootURL.path != binURL.path else {
            throw ColmapRunnerError.executionEvidenceUnavailable("model_converter")
        }
        let openMPURL = rootURL.appendingPathComponent("lib/libomp.dylib")
        guard FileManager.default.isExecutableFile(atPath: colmapPath.path),
              let execSHA = try? GeometryArtifactStore.sha256(of: colmapPath),
              let ompSHA = try? GeometryArtifactStore.sha256(of: openMPURL),
              let evidence = ColmapRuntimeClosureEvidence.canonical(executableSHA256: execSHA, openMPSHA256: ompSHA) else {
            throw ColmapRunnerError.executionEvidenceUnavailable("model_converter")
        }
        return (evidence, execSHA)
    }

    // OpenMP + OpenBLAS + MKL spawn too many threads at once and thermal-throttle if env vars stay inherited
    private static func boundedWorkerEnvironment(_ environment: [String: String], workerCount: Int) -> [String: String] {
        var bounded = sanitizedNativeAutoEnvironment(environment)
        let value = "\(workerCount)"
        bounded["OMP_NUM_THREADS"] = value
        bounded["OPENBLAS_NUM_THREADS"] = value
        bounded["MKL_NUM_THREADS"] = value
        return bounded
    }

    private static func sanitizedNativeAutoEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { !inheritedThreadEnvironmentKeys.contains($0.key) && !$0.key.hasPrefix("DYLD_") }
    }

    private func recordWorkerExecution(
        command: ColmapWorkerCommandIdentity,
        threadPolicy: GeometryWorkerThreadPolicy,
        argvWorkerCount: Int?,
        pairContext: ColmapPairWorkerInvocationContext?,
        mapperExecution: ColmapMapperWorkerExecutionEvidence? = nil,
        modelConversion: ColmapModelConversionWorkerEvidence? = nil,
        result: SubprocessResult
    ) throws {
        guard let observer = observerLock.withLock({ workerExecutionObserver }) else { return }
        guard let receipt = result.environmentReceipt,
              receipt.removedKeys.isSuperset(of: Self.inheritedProcessEnvironmentKeys),
              receipt.removedKeys.subtracting(Self.inheritedProcessEnvironmentKeys)
                .isSubset(of: SubprocessRunner.ambientSensitiveEnvironmentKeys()) else {
            throw ColmapRunnerError.executionEvidenceUnavailable(command.rawValue)
        }
        let threadKeys = Self.inheritedThreadEnvironmentKeys
        let explicitThreadEnv = receipt.explicitOverrides.filter { threadKeys.contains($0.key) }
        let effectiveThreadEnv = receipt.effectiveValuesForControlledKeys.filter { threadKeys.contains($0.key) }
        let succeeded = result.exitCode == 0 && result.terminationReason == .exit

        let pairExecution: ColmapPairWorkerExecutionEvidence?
        switch pairContext {
        case nil:
            pairExecution = nil
        case let .matchesImporter(
            attemptOrdinal,
            descriptorMatcher,
            scheduledPairCount,
            pairListDigest,
            exactRecoveryReason,
            retrievalRequestDigest,
            retrievalOutputDigest,
            matchReuse
        ):
            pairExecution = ColmapPairWorkerExecutionEvidence(
                attemptOrdinal: attemptOrdinal,
                descriptorMatcher: descriptorMatcher,
                scheduledPairCount: scheduledPairCount,
                pairListDigest: pairListDigest,
                exactRecoveryReason: exactRecoveryReason,
                retrievalRequestDigest: retrievalRequestDigest,
                retrievalOutputDigest: retrievalOutputDigest,
                matchReuse: matchReuse
            )
        case let .vocabularyRetriever(
            attemptOrdinal,
            descriptorMatcher,
            requestDigest,
            outputURL
        ):
            let outputDigest: String?
            if succeeded {
                let output = try BoundedFileReader.readRegularFile(at: outputURL, maximumBytes: 64 * 1_024 * 1_024)
                guard let text = String(data: output, encoding: .utf8) else {
                    throw ColmapRunnerError.executionEvidenceUnavailable(command.rawValue)
                }
                outputDigest = PairGraphEvidenceStore.retrievalOutputDigest(
                    lines: text.split(whereSeparator: \.isNewline).map(String.init)
                )
            } else {
                outputDigest = nil
            }
            pairExecution = ColmapPairWorkerExecutionEvidence(
                attemptOrdinal: attemptOrdinal,
                descriptorMatcher: descriptorMatcher,
                scheduledPairCount: nil,
                pairListDigest: nil,
                exactRecoveryReason: nil,
                retrievalRequestDigest: requestDigest,
                retrievalOutputDigest: outputDigest,
                matchReuse: nil
            )
        }

        try observer(ColmapWorkerInvocationEvidence(
            command: command,
            mappingAttemptOrdinal: nil,
            threadPolicy: threadPolicy,
            argvWorkerCount: argvWorkerCount,
            explicitThreadEnvironment: explicitThreadEnv,
            removedThreadEnvironmentKeysSHA256: GeometryWorkerExecutionArtifact.canonicalRemovedThreadEnvironmentKeysSHA256,
            effectiveSanitizedThreadEnvironment: effectiveThreadEnv,
            pairExecution: pairExecution,
            mapperExecution: mapperExecution,
            modelConversion: modelConversion,
            exitStatus: result.exitCode,
            succeeded: succeeded
        ))
    }

    private func workerTerminationHandler(
        command: ColmapWorkerCommandIdentity,
        threadPolicy: GeometryWorkerThreadPolicy,
        argvWorkerCount: Int?,
        pairContext: ColmapPairWorkerInvocationContext? = nil,
        mapperExecution: ColmapMapperWorkerExecutionEvidence? = nil
    ) -> @Sendable (SubprocessResult) throws -> Void {
        { [self] result in
            try recordWorkerExecution(
                command: command, threadPolicy: threadPolicy, argvWorkerCount: argvWorkerCount,
                pairContext: pairContext, mapperExecution: mapperExecution, result: result
            )
        }
    }

    private func runCommand(
        _ colmapPath: URL,
        command: String,
        arguments: [String],
        environment: [String: String],
        onTermination: (@Sendable (SubprocessResult) throws -> Void)? = nil,
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws -> SubprocessResult {
        onLog("EasySplat: colmap argv: \(ToolLogWriter.commandLine(colmapPath, arguments))", false)
        let result: SubprocessResult
        if let onTermination {
            result = try await runner.runAsync(
                colmapPath.path, arguments, currentDirectory: nil,
                environment: environment, removingEnvironmentKeys: Self.inheritedProcessEnvironmentKeys,
                onTermination: onTermination,
                onStdout: { onLog($0, false) }, onStderr: { onLog($0, true) }
            )
        } else {
            result = try await runner.runAsync(
                colmapPath.path, arguments, currentDirectory: nil,
                environment: environment, removingEnvironmentKeys: Self.inheritedProcessEnvironmentKeys,
                onStdout: { onLog($0, false) }, onStderr: { onLog($0, true) }
            )
        }
        try checkResult(result, command: command)
        return result
    }

    public func runFeatureExtractor(
        colmapPath: URL,
        database: URL,
        imagePath: URL,
        maxImageSize: Int,
        cameraInitialization: ColmapCameraInitializationReceipt,
        options: ColmapOptions,
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        guard let initialization = cameraInitialization.validatedInitialization else {
            throw ColmapCameraInitializationReceipt.ResolutionError.invalidConfiguration
        }
        var args = [
            "feature_extractor",
            "--database_path", database.path,
            "--image_path", imagePath.path,
            "--ImageReader.single_camera", cameraInitialization.singleCamera ? "1" : "0",
            "--ImageReader.camera_model", cameraInitialization.cameraModel,
            "--FeatureExtraction.max_image_size", "\(maxImageSize)",
            "--FeatureExtraction.use_gpu", options.useGPU ? "1" : "0",
            "--FeatureExtraction.num_threads", "\(options.extractThreads)",
        ]
        switch initialization {
        case .colmapAutomatic:
            break
        case .importedSeedPerImageV1:
            args += ["--ImageReader.single_camera_per_image", "1"]
        case .sharedOpenCVFisheyeEquidistantDiagonal150V1:
            if let cameraParams = cameraInitialization.colmapCameraParameterArgument {
                args += ["--ImageReader.camera_params", cameraParams]
            }
        }
        if let maxFeatures = options.maxNumFeatures {
            args += ["--SiftExtraction.max_num_features", "\(maxFeatures)"]
        }
        _ = try await runCommand(
            colmapPath,
            command: "feature_extractor",
            arguments: args,
            environment: Self.boundedWorkerEnvironment(options.environment, workerCount: options.extractThreads),
            onTermination: workerTerminationHandler(command: .featureExtractor, threadPolicy: .bounded, argvWorkerCount: options.extractThreads),
            onLog: onLog
        )
    }

    struct MatchingPolicy: Equatable {
        let arguments: [String]
        let environment: [String: String]
    }

    static func matchingPolicy(randomSeed: UInt64, options: ColmapOptions) throws -> MatchingPolicy {
        guard let seed = Int32(exactly: randomSeed) else {
            throw ColmapMatchesImporterOptionsValidationError.randomSeedOutOfRange
        }
        var args = [
            "--EasySplat.require_empty_matching_results", "1",
            "--TwoViewGeometry.random_seed", "\(seed)",
            "--FeatureMatching.use_gpu", options.useGPU ? "1" : "0",
            "--FeatureMatching.num_threads", "\(options.matchThreads)",
        ]
        if let maxMatches = options.maxNumMatches {
            args += ["--FeatureMatching.max_num_matches", "\(maxMatches)"]
        }
        args += ["--SiftMatching.cpu_brute_force_matcher", options.descriptorMatcher == .exact ? "1" : "0"]
        return MatchingPolicy(
            arguments: args,
            environment: boundedWorkerEnvironment(options.environment, workerCount: options.matchThreads)
        )
    }

    public func runMatchesImporter(
        colmapPath: URL,
        database: URL,
        matchListPath: URL,
        matchType: String,
        randomSeed: UInt64,
        options: ColmapOptions,
        pairContext: ColmapPairWorkerInvocationContext? = nil,
        expectedRuntimeClosure: ColmapRuntimeClosureEvidence? = nil,
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        let policy = try Self.matchingPolicy(randomSeed: randomSeed, options: options)
        if let expectedRuntimeClosure {
            let current = try runtimeClosure(for: colmapPath).evidence
            guard current == expectedRuntimeClosure else {
                throw ColmapRunnerError.executionEvidenceUnavailable("matches_importer")
            }
        }
        if let pairContext {
            guard case .matchesImporter = pairContext else {
                throw ColmapRunnerError.executionEvidenceUnavailable("matches_importer")
            }
        }
        if let reuse = pairContext?.matchReuse {
            guard expectedRuntimeClosure != nil,
                  try GeometryArtifactStore.sha256(of: matchListPath) == reuse.importedPairListDigest else {
                throw ColmapRunnerError.executionEvidenceUnavailable("matches_importer")
            }
        }
        let args = [
            "matches_importer",
            "--database_path", database.path,
            "--match_list_path", matchListPath.path,
            "--match_type", matchType,
        ] + policy.arguments
        try ColmapDatabaseMatchStore.requireMatchingResultsEmpty(at: database)
        _ = try await runCommand(
            colmapPath,
            command: "matches_importer",
            arguments: args,
            environment: policy.environment,
            onTermination: workerTerminationHandler(
                command: .matchesImporter, threadPolicy: .bounded,
                argvWorkerCount: options.matchThreads, pairContext: pairContext
            ),
            onLog: onLog
        )
    }

    public func runLocalVocabularyRetriever(
        colmapPath: URL,
        database: URL,
        outputPairListPath: URL,
        queryImageListPath: URL?,
        excludedPairListPath: URL?,
        imageGroupList: ColmapImageGroupListInput? = nil,
        options: ColmapVocabularyRetrievalOptions,
        pairContext: ColmapPairWorkerInvocationContext,
        environment: [String: String] = [:],
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        guard case let .vocabularyRetriever(
            attemptOrdinal,
            _,
            requestDigest,
            outputURL
        ) = pairContext,
              isSHA256(requestDigest),
              attemptOrdinal > 0,
              outputURL == outputPairListPath,
              imageGroupList.map({ isSHA256($0.digest) }) ?? true else {
            throw ColmapRunnerError.executionEvidenceUnavailable("local_vocab_retriever")
        }
        var args = [
            "local_vocab_retriever",
            "--database_path", database.path,
            "--output_pair_list_path", outputPairListPath.path,
            "--num_images", "\(options.candidateCount)",
            "--returned_neighbor_count", "\(options.returnedNeighborCount)",
            "--minimum_frame_separation", "\(options.minimumFrameSeparation)",
            "--query_stride", "\(options.queryStride)",
            "--request_digest", requestDigest,
            "--num_visual_words", "512",
            "--max_features_per_image", "512",
            "--max_training_descriptors", "65536",
            "--num_iterations", "10",
            "--num_rounds", "1",
            "--num_checks", "64",
            "--num_threads", "\(options.threadCount)",
            "--memory_budget_bytes", "\(options.memoryBudgetBytes)",
        ]
        if let queryImageListPath { args += ["--query_image_list_path", queryImageListPath.path] }
        if let excludedPairListPath { args += ["--excluded_pair_list_path", excludedPairListPath.path] }
        if let imageGroupList {
            args += ["--image_group_list_path", imageGroupList.url.path, "--image_group_list_digest", imageGroupList.digest]
        }
        _ = try await runCommand(
            colmapPath,
            command: "local_vocab_retriever",
            arguments: args,
            environment: Self.boundedWorkerEnvironment(environment, workerCount: options.threadCount),
            onTermination: workerTerminationHandler(
                command: .localVocabularyRetriever, threadPolicy: .bounded,
                argvWorkerCount: options.threadCount, pairContext: pairContext
            ),
            onLog: onLog
        )
    }

    public func runMapper(
        colmapPath: URL,
        database: URL,
        imagePath: URL,
        outputPath: URL,
        environment: [String: String],
        mapperOptions: ColmapMapperOptions,
        mapperContext: ColmapMapperWorkerInvocationContext,
        emitSolverReports: Bool = false,
        snapshots: ColmapMapperSnapshotOptions? = nil,
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        var args = [
            "mapper",
            "--database_path", database.path,
            "--image_path", imagePath.path,
            "--output_path", outputPath.path,
            "--Mapper.ba_global_frames_ratio", "\(mapperOptions.globalFramesRatio)",
            "--Mapper.ba_global_points_ratio", "\(mapperOptions.globalPointsRatio)",
            "--Mapper.ba_local_max_refinements", "\(mapperOptions.localMaxRefinements)",
            "--Mapper.ba_global_max_refinements", "\(mapperOptions.globalMaxRefinements)",
            "--Mapper.ba_global_max_num_iterations", "\(mapperOptions.globalMaxNumIterations)",
            "--Mapper.ba_local_max_num_iterations", "\(mapperOptions.localMaxNumIterations)",
            "--Mapper.ba_local_function_tolerance", "\(mapperOptions.localFunctionTolerance)",
            "--Mapper.ba_global_function_tolerance", "\(mapperOptions.globalFunctionTolerance)",
            "--Mapper.ba_local_num_images", "\(mapperOptions.localImageCount)",
            "--Mapper.random_seed", "\(mapperOptions.randomSeed)",
            "--Mapper.min_num_matches", "\(ColmapMappingPolicy.minimumPairInlierCount)",
            "--Mapper.ba_refine_focal_length", mapperOptions.refineFocalLength ? "1" : "0",
        ]
        if emitSolverReports { args += ["--log_level", "1"] }

        let recordInvocation = workerTerminationHandler(
            command: .mapper,
            threadPolicy: .nativeAuto,
            argvWorkerCount: nil,
            mapperExecution: ColmapMapperWorkerExecutionEvidence(
                incrementalCadence: IncrementalMappingCadenceArtifact(
                    localMaxRefinements: mapperOptions.localMaxRefinements,
                    globalFramesRatio: mapperOptions.globalFramesRatio,
                    globalPointsRatio: mapperOptions.globalPointsRatio,
                    globalMaxRefinements: mapperOptions.globalMaxRefinements,
                    localMaxNumIterations: mapperOptions.localMaxNumIterations,
                    localFunctionTolerance: mapperOptions.localFunctionTolerance,
                    globalFunctionTolerance: mapperOptions.globalFunctionTolerance,
                    localImageCount: mapperOptions.localImageCount
                ),
                globalMaxNumIterations: mapperOptions.globalMaxNumIterations,
                randomSeed: mapperOptions.randomSeed,
                refineFocalLength: mapperOptions.refineFocalLength,
                minimumPairInlierCount: ColmapMappingPolicy.minimumPairInlierCount,
                pairGraphAttemptOrdinal: mapperContext.pairGraphAttemptOrdinal,
                pairListDigest: mapperContext.pairListDigest,
                descriptorMatcher: mapperContext.descriptorMatcher,
                matchingDatabaseDigest: mapperContext.matchingDatabaseDigest,
                evaluation: nil
            )
        )
        let env = Self.sanitizedNativeAutoEnvironment(environment)
        // snapshot flags are a custom addition in our colmap build. if someone swaps in upstream colmap
        // it throws a fit about unknown options and exits nonzero, just catch that gripe and retry
        // without snapshots
        if let snapshots {
            let snapshotArgs = args + [
                "--Mapper.snapshot_path", snapshots.directory.path,
                "--Mapper.snapshot_frames_freq", "\(snapshots.registrationInterval)",
            ]
            onLog("EasySplat: colmap argv: \(ToolLogWriter.commandLine(colmapPath, snapshotArgs))", false)
            let result = try await runner.runAsync(
                colmapPath.path, snapshotArgs, currentDirectory: nil,
                environment: env, removingEnvironmentKeys: Self.inheritedProcessEnvironmentKeys,
                onTermination: { result in
                    guard !Self.rejectedSnapshotOptions(result) else { return }
                    try recordInvocation(result)
                },
                onStdout: { onLog($0, false) }, onStderr: { onLog($0, true) }
            )
            guard Self.rejectedSnapshotOptions(result) else {
                try checkResult(result, command: "mapper")
                return
            }
            onLog("EasySplat: this COLMAP build rejected mapper snapshots; mapping without them.", false)
        }
        _ = try await runCommand(
            colmapPath, command: "mapper", arguments: args,
            environment: env, onTermination: recordInvocation, onLog: onLog
        )
    }

    static func rejectedSnapshotOptions(_ result: SubprocessResult) -> Bool {
        guard result.exitCode != 0 || result.terminationReason != .exit else { return false }
        let text = (result.stdout + "\n" + result.stderr).lowercased()
        return text.contains("snapshot")
            && (text.contains("unrecognised option") || text.contains("unrecognized option") || text.contains("unknown option"))
    }

    public func runPointTriangulator(
        colmapPath: URL,
        database: URL,
        imagePath: URL,
        inputPath: URL,
        outputPath: URL,
        environment: [String: String],
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        _ = try await runCommand(
            colmapPath,
            command: "point_triangulator",
            arguments: [
                "point_triangulator",
                "--database_path", database.path,
                "--image_path", imagePath.path,
                "--input_path", inputPath.path,
                "--output_path", outputPath.path,
            ],
            environment: Self.sanitizedNativeAutoEnvironment(environment),
            onTermination: workerTerminationHandler(command: .pointTriangulator, threadPolicy: .nativeAuto, argvWorkerCount: nil),
            onLog: onLog
        )
    }

    public func runBundleAdjuster(
        colmapPath: URL,
        inputPath: URL,
        outputPath: URL,
        environment: [String: String],
        bundleOptions: ColmapBundleAdjustmentOptions,
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: outputPath.path, isDirectory: &isDir) {
            if !isDir.boolValue {
                try fm.removeItem(at: outputPath)
                try fm.createDirectory(at: outputPath, withIntermediateDirectories: true)
            }
        } else {
            try fm.createDirectory(at: outputPath, withIntermediateDirectories: true)
        }

        _ = try await runCommand(
            colmapPath,
            command: "bundle_adjuster",
            arguments: [
                "bundle_adjuster",
                "--input_path", inputPath.path,
                "--output_path", outputPath.path,
                "--BundleAdjustment.refine_focal_length", bundleOptions.refineFocalLength ? "1" : "0",
                "--BundleAdjustment.refine_principal_point", bundleOptions.refinePrincipalPoint ? "1" : "0",
                "--BundleAdjustment.refine_extra_params", bundleOptions.refineExtraParams ? "1" : "0",
                "--BundleAdjustment.refine_rig_from_world", bundleOptions.refineExtrinsics ? "1" : "0",
                "--BundleAdjustment.refine_sensor_from_rig", bundleOptions.refineExtrinsics ? "1" : "0",
                "--BundleAdjustmentCeres.max_num_iterations", "\(max(1, bundleOptions.maxNumIterations))",
            ],
            environment: Self.sanitizedNativeAutoEnvironment(environment),
            onTermination: workerTerminationHandler(command: .bundleAdjuster, threadPolicy: .nativeAuto, argvWorkerCount: nil),
            onLog: onLog
        )
    }

    public func runModelAnalyzer(
        colmapPath: URL,
        modelPath: URL,
        environment: [String: String]
    ) async throws -> String {
        let result = try await runner.runAsync(
            colmapPath.path,
            ["model_analyzer", "--path", modelPath.path],
            currentDirectory: nil,
            environment: Self.sanitizedNativeAutoEnvironment(environment),
            removingEnvironmentKeys: Self.inheritedProcessEnvironmentKeys,
            onTermination: workerTerminationHandler(command: .modelAnalyzer, threadPolicy: .nativeAuto, argvWorkerCount: nil),
            onStdout: { _ in },
            onStderr: { _ in }
        )
        try checkResult(result, command: "model_analyzer")
        // model_analyzer prints normal stats to stderr even when it succeeds
        return [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public func runImageUndistorter(
        colmapPath: URL,
        imagePath: URL,
        inputPath: URL,
        outputPath: URL,
        maxImageSize: Int,
        environment: [String: String] = [:],
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        _ = try await runCommand(
            colmapPath,
            command: "image_undistorter",
            arguments: [
                "image_undistorter",
                "--image_path", imagePath.path,
                "--input_path", inputPath.path,
                "--output_path", outputPath.path,
                "--output_type", "COLMAP",
                "--copy_policy", "COPY",
                "--max_image_size", "\(max(1, maxImageSize))",
            ],
            environment: Self.sanitizedNativeAutoEnvironment(environment),
            onLog: onLog
        )
    }

    public func runModelConverter(
        colmapPath: URL,
        inputPath: URL,
        outputPath: URL,
        outputType: String = "TXT",
        environment: [String: String] = [:],
        modelConversionContext: ColmapModelConversionWorkerInvocationContext? = nil,
        onLog: @escaping @Sendable (String, Bool) -> Void
    ) async throws {
        try Task.checkCancellation()

        let onTermination: (@Sendable (SubprocessResult) throws -> Void)?
        if let context = modelConversionContext {
            guard inputPath.path == context.inputURL.path,
                  outputPath.path == context.outputURL.path,
                  outputType == "TXT" else {
                throw ColmapRunnerError.executionEvidenceUnavailable("model_converter")
            }
            let (_, executableSHA256) = try runtimeClosure(for: colmapPath)
            guard let sourceModelDigest = try Self.directoryModelDigest(
                at: context.inputURL,
                names: ["cameras.bin", "images.bin", "points3D.bin"]
            ),
                  let candidateIdentity = GeometryArtifactStore.modelCandidateIdentity(
                    mappingAttemptOrdinal: context.mappingAttemptOrdinal,
                    candidateProjectRelativePath: context.candidateProjectRelativePath,
                    sourceModelDigest: sourceModelDigest
                  ) else {
                throw ColmapRunnerError.executionEvidenceUnavailable("model_converter")
            }
            onTermination = { [self] result in
                let succeeded = result.exitCode == 0 && result.terminationReason == .exit
                let convertedDigest: String?
                if succeeded {
                    guard let digest = try Self.directoryModelDigest(
                        at: context.outputURL,
                        names: ["cameras.txt", "images.txt", "points3D.txt"]
                    ) else {
                        throw ColmapRunnerError.executionEvidenceUnavailable("model_converter")
                    }
                    convertedDigest = digest
                } else {
                    convertedDigest = nil
                }
                try recordWorkerExecution(
                    command: .modelConverter,
                    threadPolicy: .nativeAuto,
                    argvWorkerCount: nil,
                    pairContext: nil,
                    modelConversion: ColmapModelConversionWorkerEvidence(
                        executableComponentPath: "bin/colmap",
                        executableSHA256: executableSHA256,
                        candidateProjectRelativePath: context.candidateProjectRelativePath,
                        inputProjectRelativePath: context.inputProjectRelativePath,
                        outputProjectRelativePath: context.outputProjectRelativePath,
                        sourceModelDigest: sourceModelDigest,
                        convertedModelDigest: convertedDigest,
                        candidateIdentitySHA256: candidateIdentity
                    ),
                    result: result
                )
            }
        } else {
            onTermination = nil
        }

        _ = try await runCommand(
            colmapPath,
            command: "model_converter",
            arguments: [
                "model_converter",
                "--input_path", inputPath.path,
                "--output_path", outputPath.path,
                "--output_type", outputType,
            ],
            environment: Self.sanitizedNativeAutoEnvironment(environment),
            onTermination: onTermination,
            onLog: onLog
        )
    }

    private static func directoryModelDigest(at directory: URL, names: [String]) throws -> String? {
        var hashes: [String: String] = [:]
        for name in names {
            let fileURL = directory.appendingPathComponent(name)
            hashes[name] = try GeometryArtifactStore.sha256(of: fileURL)
        }
        return GeometryArtifactStore.modelClosureDigest(hashes, expectedNames: names)
    }

    private func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func checkResult(_ result: SubprocessResult, command: String) throws {
        guard result.exitCode == 0, result.terminationReason == .exit else {
            throw ColmapRunnerError.failed(
                command: command,
                exitCode: result.exitCode,
                terminationReason: result.terminationReason,
                stdoutTail: TextTails.tailLines(result.stdout, limit: 40),
                stderrTail: TextTails.tailLines(result.stderr, limit: 40)
            )
        }
    }
}
