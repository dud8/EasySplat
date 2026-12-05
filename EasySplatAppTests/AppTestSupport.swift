import CoreGraphics
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import EasySplatApp
@testable import EasySplatCore

func makeAppTestTrainingResourceAdmission(
    resourcePolicy: ResourcePolicy = .automatic
) -> TrainingResourceAdmission {
    let gibibyte: UInt64 = 1_073_741_824
    let pageSize: UInt64 = 16_384
    let available = 56 * gibibyte
    let clock = TrainingResourceClockEvidence(
        wallClock: Date(timeIntervalSince1970: 1_721_234_567),
        monotonicTicks: 123_456_789,
        machTimebaseNumerator: 125,
        machTimebaseDenominator: 3,
        bootTimeSeconds: 1_721_200_000,
        bootTimeMicroseconds: 123_456
    )
    let observation = TrainingResourceObservation(
        clock: clock,
        installedMemoryBytes: 64 * gibibyte,
        availableHostMemoryBytes: available,
        availableHostMemorySource: .machVMFreeInactive,
        kernelAvailableMemoryPercentage: nil,
        hostPages: HostMemoryPageEvidence(
            pageSizeBytes: pageSize,
            freePageCount: available / pageSize,
            inactivePageCount: 0, speculativePageCount: 0, purgeablePageCount: 0, compressedPageCount: 0
        ),
        memoryPressure: .normal,
        memoryPressureSource: .kernelMemorystatus,
        metalRecommendedWorkingSetBytes: 60 * gibibyte,
        metalCurrentAllocatedBytes: gibibyte
    )
    return try! TrainingMemoryBudget.admit(
        observation: observation,
        resourcePolicy: resourcePolicy,
        freshnessReference: clock
    )
}

func makeMockToolchainPaths() -> ToolchainPaths {
    let da3Root = URL(fileURLWithPath: "/mock/da3")
    return ToolchainPaths(
        root: URL(fileURLWithPath: "/tmp/toolchain"),
        dataRoot: URL(fileURLWithPath: "/tmp/toolchain"),
        toolchainIdentity: "local-toolchain",
        colmap: URL(fileURLWithPath: "/mock/colmap"),
        msplat: URL(fileURLWithPath: "/mock/easysplat-train"),
        metallib: URL(fileURLWithPath: "/mock/default.metallib"),
        da3: Da3Toolchain(
            root: da3Root,
            sfmTool: da3Root.appendingPathComponent("bin/easysplat_da3_sfm"),
            python: da3Root.appendingPathComponent("python/bin/python3"),
            models: da3Root.appendingPathComponent("models"),
            modelBundle: da3Root.appendingPathComponent("models/da3-base.safetensors"),
            smallModelBundle: da3Root.appendingPathComponent("models/da3-small.safetensors")
        )
    )
}

final class MockToolchainManager: ToolchainManaging {
    func resolveToolchain(
        request: ToolchainCapabilityRequest,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> ToolchainPaths {
        makeMockToolchainPaths()
    }
}

struct FailingToolchainManager: ToolchainManaging {
    let message: String
    func resolveToolchain(
        request: ToolchainCapabilityRequest,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> ToolchainPaths {
        throw NSError(domain: "FailingToolchainManager", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

final class MockPipelineRunner: PipelineRunning {
    private let projectURL: URL
    private let config: PipelineRunner.PipelineConfig

    init(projectURL: URL, config: PipelineRunner.PipelineConfig) {
        self.projectURL = projectURL
        self.config = config
    }

    func run(
        resumeFrom lastCompletedStage: PipelineStage?,
        events: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        events(.stageStarted(stage: .importInput))
        events(.stageFinished(stage: .importInput))

        let paths = ProjectPaths(root: projectURL)
        var metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        let outputURL = paths.outputSplatURL
        try FileManager.default.createDirectory(at: paths.outputURL, withIntermediateDirectories: true)
        try writeMinimalAppPly(at: outputURL)
        let training = try makeCompletedAppTrainingArtifact(for: outputURL, metadata: metadata)
        metadata.state = PipelineState(stage: .done, lastError: nil)
        try ProjectMetadataStore.save(metadata, to: paths.metadataURL)
        try persistCompletedAppTestArtifacts(metadata: metadata, paths: paths, trainingArtifact: training)
    }
}

final class BlockingPipelineRunner: PipelineRunning {
    func run(
        resumeFrom lastCompletedStage: PipelineStage?,
        events: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        events(.stageStarted(stage: .trainSplat))
        while true {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

func passingAppVideoPreflight() -> VideoInputPreflight {
    VideoInputPreflight(
        limits: .init(
            maximumVideoCount: 64,
            maximumTotalBytes: 1_073_741_824,
            minimumFreeSpaceReserveBytes: 0,
            maximumConcurrentDecoders: 2
        ),
        availableCapacity: { _ in Int64.max },
        analyze: { _, _ in
            let candidates: [TimedFrameCandidate] = (0..<3).map { i in
                TimedFrameCandidate(
                    frameIndex: i,
                    timestampSeconds: Double(i) / 2,
                    candidate: SmartFrameCandidate(
                        index: i, sharpness: 1, brightness: 0.5, clippedFraction: 0, motionScore: 0, dHash: UInt64(i)
                    ),
                    presentationTime: CMTime(value: Int64(i * 15), timescale: 30)
                )
            }
            return VideoInputAnalysisEvidence(
                trackID: 1, pixelWidth: 64, pixelHeight: 48, durationSeconds: 1,
                nominalFrameRate: 30, isHDR: false, decodedFrameCount: 3, preferredTransform: .identity,
                candidates: candidates, hadRepairedTimestamps: false, trim: nil
            )
        }
    )
}

func writeMinimalAppPly(at url: URL, vertexCount: Int = 1) throws {
    let count = max(1, vertexCount)
    let body = (0..<count).map { _ in "0 0 0 1 1 1 -4 -4 -4 1 1 0 0 0" }.joined(separator: "\n")
    let text = """
    ply
    format ascii 1.0
    element vertex \(count)
    property float x
    property float y
    property float z
    property float f_dc_0
    property float f_dc_1
    property float f_dc_2
    property float scale_0
    property float scale_1
    property float scale_2
    property float opacity
    property float rot_0
    property float rot_1
    property float rot_2
    property float rot_3
    end_header
    \(body)
    """
    try text.write(to: url, atomically: true, encoding: .utf8)
    guard Darwin.chmod(url.path, 0o600) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

func makeCompletedAppTrainingArtifact(
    for outputURL: URL,
    metadata: ProjectMetadata
) throws -> TrainingArtifact {
    let evidence = try ProjectArtifactValidator.validatedPlyEvidence(at: outputURL)
    let plan = metadata.resolvedRunPlan ?? RunPlanResolver.resolve(
        requestedOptions: metadata.requestedRunOptions,
        input: metadata.input,
        hardware: HardwareProfile(memoryGB: 48, cpuCount: 16, gpuWorkingSetGB: 36),
        developmentOverrides: .none
    )
    return TrainingArtifact(
        schemaVersion: TrainingArtifact.currentSchemaVersion,
        trainerVersion: "msplat-app-test",
        runtimeVersion: "runtime-app-test",
        trainerBuildDigest: String(repeating: "0", count: 64),
        inputDigest: String(repeating: "a", count: 64),
        geometryDigest: String(repeating: "b", count: 64),
        datasetDerivation: MsplatDatasetDerivationArtifact(
            sourceGeometryManifestSHA256: String(repeating: "c", count: 64),
            sourceSelectedFramesDigest: String(repeating: "d", count: 64),
            preparationKind: .direct,
            maximumImageDimension: plan.maximumImageDimension,
            toolchainVersion: "2.0.0",
            colmapProvenance: GeometryComponentProvenance(
                identifier: "colmap",
                version: "4.1.1",
                revision: String(repeating: "f", count: 40),
                payloadSHA256: String(repeating: "e", count: 64)
            ),
            registeredImageNames: (1...3).map { String(format: "frame_%06d.jpg", $0) },
            datasetInputDigest: String(repeating: "a", count: 64),
            datasetGeometryDigest: String(repeating: "b", count: 64)
        ),
        detailProfile: metadata.requestedRunOptions.detailProfile,
        iterationLimit: plan.trainerIterationLimit,
        plateauWindow: plan.plateauWindow,
        cameraOrderSeed: plan.runSeed,
        completedIteration: plan.trainerIterationLimit,
        checkpointPath: nil,
        checkpointDigest: nil,
        outputPath: "Output/splat.ply",
        outputSHA256: evidence.sha256,
        outputBytes: Int64(evidence.byteCount),
        gaussianCount: evidence.vertexCount,
        elapsedSeconds: 1,
        peakMemoryBytes: 1_024,
        memoryBudgetBytes: plan.trainerMemoryBudgetBytes,
        resourceAdmission: makeAppTestTrainingResourceAdmission(resourcePolicy: metadata.requestedRunOptions.resourcePolicy),
        rasterFallbackCount: 0,
        rasterExactFallbackElapsedSeconds: 0,
        rasterExactBufferGrowthCount: 0,
        rasterExactBufferBytesAdded: 0,
        rasterReplayElapsedSeconds: 0,
        rasterPeakExactIntersectionCapacity: 0,
        droppedIntersectionCount: 0,
        sceneBounds: evidence.sceneBounds,
        completionStatus: .completed
    )
}

func persistCompletedAppTestArtifacts(
    metadata suppliedMetadata: ProjectMetadata,
    paths: ProjectPaths,
    trainingArtifact suppliedTrainingArtifact: TrainingArtifact
) throws {
    var metadata = suppliedMetadata
    let plan = metadata.resolvedRunPlan ?? RunPlanResolver.resolve(
        requestedOptions: metadata.requestedRunOptions,
        input: metadata.input,
        hardware: HardwareProfile(memoryGB: 48, cpuCount: 16, gpuWorkingSetGB: 36),
        developmentOverrides: .none
    )
    metadata.resolvedRunPlan = plan
    if suppliedTrainingArtifact.completionStatus == .completed,
       metadata.state.stage == .done,
       metadata.state.lastError == nil {
        metadata.checkpoint = nil
        metadata.lastRunStartedAt = nil
    }
    try ProjectMetadataStore.save(metadata, to: paths.metadataURL)

    let importedInput = paths.originalsURL.appendingPathComponent("fixture.mov")
    if !FileManager.default.fileExists(atPath: importedInput.path) {
        try Data("authenticated app-test input".utf8).write(to: importedInput, options: .atomic)
    }

    let imageNames = (1...3).map { String(format: "frame_%06d.jpg", $0) }
    for (index, name) in imageNames.enumerated() {
        try Data("selected frame \(index + 1)".utf8).write(
            to: paths.framesSelectedURL.appendingPathComponent(name), options: .atomic
        )
    }

    let modelURL = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
    try FileManager.default.createDirectory(at: modelURL, withIntermediateDirectories: true)
    var points: [(x: Double, y: Double, z: Double)] = []
    for idx in 0..<25 {
        let px = Double(idx % 5 - 2) * 0.75
        let py = (Double(idx / 5) - 2.0) * 0.75
        points.append((px, py, 12.0))
    }
    var pointTracks = Array(repeating: [String](), count: points.count)
    let images = imageNames.enumerated().flatMap { offset, name -> [String] in
        let imageID = offset + 1
        let cx = (Double(offset) - 1) * 2
        let obs = points.enumerated().map { pIdx, pt in
            let x = 500 * (pt.0 - cx) / pt.2 + 320
            let y = 500 * pt.1 / pt.2 + 240
            pointTracks[pIdx].append("\(imageID) \(pIdx)")
            return "\(x) \(y) \(pIdx + 1)"
        }.joined(separator: " ")
        return ["\(imageID) 1 0 0 0 \(-cx) 0 0 1 \(name)", obs]
    }.joined(separator: "\n") + "\n"
    let pointRows = points.enumerated().map { idx, pt in
        "\(idx + 1) \(pt.0) \(pt.1) \(pt.2) 255 255 255 0 " + pointTracks[idx].joined(separator: " ")
    }.joined(separator: "\n") + "\n"
    let usesSharedFisheye = plan.cameraInitializationRecipe == .sharedOpenCVFisheyeEquidistantDiagonal150V1
    let cameraModel = usesSharedFisheye ? "OPENCV_FISHEYE" : "SIMPLE_PINHOLE"
    let fisheyeF = hypot(320.0, 240.0) / (75.0 * .pi / 180.0)
    let cameraLine = usesSharedFisheye
        ? "1 OPENCV_FISHEYE 640 480 \(fisheyeF) \(fisheyeF) 320 240 0 0 0 0\n"
        : "1 SIMPLE_PINHOLE 640 480 500 320 240\n"

    var modelHashes: [String: String] = [:]
    for (name, content) in ["cameras.txt": cameraLine, "images.txt": images, "points3D.txt": pointRows] {
        let data = Data(content.utf8)
        try data.write(to: modelURL.appendingPathComponent(name), options: .atomic)
        modelHashes[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    let pairDigest = String(repeating: "d", count: 64)
    let featDigest = String(repeating: "e", count: 64)
    let matchDigest = String(repeating: "f", count: 64)
    let components = [
        ColmapRuntimeClosureEvidence.Component(toolchainRelativePath: "bin/colmap", sha256: String(repeating: "a", count: 64)),
        ColmapRuntimeClosureEvidence.Component(toolchainRelativePath: "lib/libomp.dylib", sha256: String(repeating: "b", count: 64)),
    ]
    guard let runtimeDigest = ColmapRuntimeClosureEvidence.closureDigest(for: components),
          let modelClosureDigest = GeometryArtifactStore.modelClosureDigest(
              modelHashes, expectedNames: ["cameras.txt", "images.txt", "points3D.txt"]
          ) else {
        throw CocoaError(.fileReadCorruptFile)
    }

    let workerEvidence = makeWorkerEvidence(
        plan: plan,
        runtimeClosure: ColmapRuntimeClosureEvidence(components: components, closureSHA256: runtimeDigest),
        pairDigest: pairDigest,
        matchDigest: matchDigest,
        videoCount: metadata.input.videoFiles.count
    )
    _ = try GeometryWorkerExecutionArtifactStore.save(
        workerEvidence,
        to: GeometryWorkerExecutionArtifactStore.canonicalURL(for: paths),
        expectedBudget: plan.geometryWorkerBudget,
        projectPaths: paths
    )
    let analysis = try ColmapResidualAnalyzer.analyzeConditioning(
        modelDirectory: modelURL,
        maximumRayPairEvaluations: GeometryConditioningArtifact.defaultMaximumRayPairEvaluations
    )
    let retrievalScheduled = PairGraphRetrievalScheduling.isRequired(
        pairingPolicy: plan.pairingPolicy,
        selectedFrameCount: imageNames.count,
        requiresCrossClipRetrieval: plan.requiresCrossClipRetrieval
    )
    let pairGraph = PairGraphArtifact.measured(PairGraphMeasurement(
        pairingPolicy: plan.pairingPolicy, scheduledPairCount: 3, attemptedPairCount: 3,
        rawMatchedPairCount: 3, spatiallyVerifiedPairCount: 3, localPairCount: 3,
        retrievalPairCount: 0, loopRevisitPairCount: 0, connectedComponentCount: 1,
        isolatedViewCount: 0, componentViewCounts: [3], articulationViewCount: 0,
        biconnectedBlockCount: 1, largestBiconnectedBlockViewCount: 3, secondLargestBiconnectedBlockViewCount: 0,
        degreeP10: 2, degreeMedian: 2, degreeP90: 2,
        matcherAttempts: [PairMatchingAttemptArtifact(
            attemptNumber: 1, matcher: .faiss, recoveryLevel: .normal, outcome: .completed,
            scheduledPairCount: 3, attemptedPairCount: 3, rawMatchedPairCount: 3,
            spatiallyVerifiedPairCount: 3, durationSeconds: 0.01
        )],
        pairListDigest: pairDigest, featureDatabaseDigest: featDigest,
        matchingDatabaseDigest: matchDigest, matchingDurationSeconds: 0.01
    ), retrievalWasScheduled: retrievalScheduled)

    let groupingReceipt: ColmapCameraGroupingReceipt
    switch plan.cameraGrouping {
    case .mixedCamerasOrLenses:
        if metadata.input.videoFiles.isEmpty {
            groupingReceipt = ColmapCameraGroupingReceipt(
                mode: .preserveExisting,
                cameraCountBefore: imageNames.count,
                cameraCountAfter: imageNames.count,
                groupedVideoSourceCount: 0,
                groups: []
            )
        } else {
            let videoCount = metadata.input.videoFiles.count
            let baseMemberCount = imageNames.count / videoCount
            let remainder = imageNames.count % videoCount
            let groups = (0..<videoCount).map { index in
                ColmapCameraGroupReceipt(
                    sourceGroupID: "video-\(index + 1)",
                    memberCount: baseMemberCount + (index < remainder ? 1 : 0),
                    canonicalCameraID: Int64(index + 1)
                )
            }
            groupingReceipt = ColmapCameraGroupingReceipt(
                mode: .videoSourceGroups,
                cameraCountBefore: imageNames.count,
                cameraCountAfter: groups.count,
                groupedVideoSourceCount: videoCount,
                groups: groups
            )
        }
    case .automatic, .sameCameraAndLens:
        groupingReceipt = ColmapCameraGroupingReceipt(
            mode: .allSelectedImagesShared,
            cameraCountBefore: 3,
            cameraCountAfter: 1,
            groupedVideoSourceCount: metadata.input.videoFiles.count,
            groups: [ColmapCameraGroupReceipt(sourceGroupID: "all-selected-images", memberCount: 3, canonicalCameraID: 1)]
        )
    }
    let initReceipt = usesSharedFisheye
        ? try ColmapCameraInitializationReceipt.resolve(
            recipe: plan.cameraInitializationRecipe, cameraModel: cameraModel,
            singleCamera: true, uniformDimensions: SelectedImagePixelDimensions(width: 640, height: 480)
        )
        : ColmapCameraInitializationReceipt(
            recipe: plan.cameraInitializationRecipe, cameraModel: cameraModel,
            singleCamera: groupingReceipt.mode == .allSelectedImagesShared, pixelWidth: nil, pixelHeight: nil,
            diagonalFieldOfViewDegrees: nil, cameraParameters: nil, priorFocalLength: false
        )

    let geometry = GeometryArtifact(
        schemaVersion: GeometryArtifact.currentSchemaVersion,
        solverVersion: "colmap; COLMAP 4.1.1", runtimeVersion: "easysplat-app-test", modelVersion: "none",
        inputDigest: try GeometryArtifactStore.inputDigest(projectPaths: paths),
        selectedFramesDigest: try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: imageNames, projectPaths: paths),
        orderedImageNames: imageNames, orderedImageTimestamps: [0, 0.5, 1],
        sourceModelPath: "SfM/colmap/sparse/0", poseConvention: "world-to-camera",
        quaternionOrder: "wxyz", handedness: "right-handed", scaleType: "arbitrary-sim3",
        cameraModel: cameraModel, cameraGrouping: plan.cameraGrouping,
        cameraGroupingReceipt: groupingReceipt, cameraInitializationReceipt: initReceipt,
        featureDatabaseDigest: featDigest, registeredViewCount: 3, totalViewCount: 3,
        observationCount: analysis.residuals.observationCount, pointCount: analysis.residuals.pointCount,
        residualProvenance: analysis.residuals.provenance,
        medianPixelResidual: analysis.residuals.medianPixelResidual,
        p90PixelResidual: analysis.residuals.p90PixelResidual,
        conditioning: GeometryConditioningArtifact(sourceModelClosureSHA256: modelClosureDigest, measurement: analysis.measurement),
        timings: ["sfmMapping": 0.01, "orientation_estimation_seconds": 0.001],
        peakMemoryBytes: 1_024, modelHashes: modelHashes,
        provenance: GeometryProvenance(
            toolchainVersion: "2.0.0",
            solver: GeometryComponentProvenance(
                identifier: "colmap", version: "4.1.1",
                revision: String(repeating: "f", count: 40), payloadSHA256: runtimeDigest
            ),
            runtime: nil, model: nil
        ),
        workerExecution: workerEvidence, pairGraph: pairGraph,
        mapping: MappingArtifact(
            modelCount: 1, largestModelRegisteredViewCount: 3, secondLargestModelRegisteredViewCount: 0,
            unionRegisteredViewCount: 3, attemptCount: 1, acceptedMappingAttemptOrdinal: 1,
            acceptedRefinementKind: .incrementalGlobal, acceptedRefinementInvocationCount: 1,
            incrementalCadence: plan.incrementalMappingCadence,
            canonicalModelPublication: CanonicalModelPublicationArtifact(kind: .directText, sourceModelHashes: modelHashes, conversion: nil),
            fallbackReason: nil
        ),
        canonicalOrientation: .unresolved(openingViewDirection: CanonicalDirection(x: 0, y: 0, z: 1))
    )
    try GeometryArtifactStore.persist(geometry, metadata: &metadata, paths: paths)

    var training = suppliedTrainingArtifact
    let geoDigest = try GeometryArtifactStore.manifestDigest(matching: geometry, at: paths.geometryManifestURL)
    training.inputDigest = geometry.inputDigest
    training.geometryDigest = modelClosureDigest
    training.detailProfile = metadata.requestedRunOptions.detailProfile
    training.iterationLimit = plan.trainerIterationLimit
    training.plateauWindow = plan.plateauWindow
    training.cameraOrderSeed = plan.runSeed
    training.resourceAdmission = makeAppTestTrainingResourceAdmission(resourcePolicy: metadata.requestedRunOptions.resourcePolicy)
    training.memoryBudgetBytes = min(max(1, training.memoryBudgetBytes), plan.trainerMemoryBudgetBytes)
    training.datasetDerivation.sourceGeometryManifestSHA256 = geoDigest
    training.datasetDerivation.sourceSelectedFramesDigest = geometry.selectedFramesDigest
    training.datasetDerivation.registeredImageNames = imageNames
    training.datasetDerivation.datasetInputDigest = training.inputDigest
    training.datasetDerivation.datasetGeometryDigest = training.geometryDigest
    try TrainingArtifactStore.persist(training, paths: paths)
}

private func makeWorkerEvidence(
    plan: ResolvedRunPlan,
    runtimeClosure: ColmapRuntimeClosureEvidence,
    pairDigest: String,
    matchDigest: String,
    videoCount: Int
) -> GeometryWorkerExecutionArtifact {
    let env = { (w: Int) in ["OMP_NUM_THREADS": "\(w)", "OPENBLAS_NUM_THREADS": "\(w)", "MKL_NUM_THREADS": "\(w)"] }
    let removed = GeometryWorkerExecutionArtifact.canonicalRemovedThreadEnvironmentKeysSHA256
    return GeometryWorkerExecutionArtifact(
        colmapRuntimeClosure: runtimeClosure,
        resolvedBudget: plan.geometryWorkerBudget,
        featureExtractionInvocations: [ColmapWorkerInvocationEvidence(
            command: .featureExtractor, mappingAttemptOrdinal: nil, threadPolicy: .bounded,
            argvWorkerCount: plan.geometryWorkerBudget.featureExtractionWorkers,
            explicitThreadEnvironment: env(plan.geometryWorkerBudget.featureExtractionWorkers),
            removedThreadEnvironmentKeysSHA256: removed,
            effectiveSanitizedThreadEnvironment: env(plan.geometryWorkerBudget.featureExtractionWorkers),
            exitStatus: 0, succeeded: true
        )],
        matchingInvocations: [ColmapWorkerInvocationEvidence(
            command: .matchesImporter, mappingAttemptOrdinal: nil, threadPolicy: .bounded,
            argvWorkerCount: plan.geometryWorkerBudget.coupledMatchingWorkers,
            explicitThreadEnvironment: env(plan.geometryWorkerBudget.coupledMatchingWorkers),
            removedThreadEnvironmentKeysSHA256: removed,
            effectiveSanitizedThreadEnvironment: env(plan.geometryWorkerBudget.coupledMatchingWorkers),
            pairExecution: ColmapPairWorkerExecutionEvidence(
                attemptOrdinal: 1, descriptorMatcher: .faiss, scheduledPairCount: 3, pairListDigest: pairDigest
            ),
            exitStatus: 0, succeeded: true
        )],
        vocabularyRetrievalInvocations: [],
        mappingAndRefinementInvocations: [
            ColmapWorkerInvocationEvidence(
                command: .mapper, mappingAttemptOrdinal: 1, threadPolicy: .nativeAuto,
                argvWorkerCount: nil, explicitThreadEnvironment: [:], removedThreadEnvironmentKeysSHA256: removed,
                effectiveSanitizedThreadEnvironment: [:],
                mapperExecution: ColmapMapperWorkerExecutionEvidence(
                    incrementalCadence: plan.incrementalMappingCadence, globalMaxNumIterations: 75,
                    randomSeed: Int32(plan.runSeed), refineFocalLength: true,
                    minimumPairInlierCount: ColmapMappingPolicy.minimumPairInlierCount,
                    pairGraphAttemptOrdinal: 1, pairListDigest: pairDigest, descriptorMatcher: .faiss,
                    matchingDatabaseDigest: matchDigest,
                    evaluation: ColmapMapperEvaluationEvidence(status: .accepted, fallbackTrigger: nil)
                ),
                exitStatus: 0, succeeded: true
            ),
            ColmapWorkerInvocationEvidence(
                command: .modelAnalyzer, mappingAttemptOrdinal: 1, threadPolicy: .nativeAuto,
                argvWorkerCount: nil, explicitThreadEnvironment: [:], removedThreadEnvironmentKeysSHA256: removed,
                effectiveSanitizedThreadEnvironment: [:], exitStatus: 0, succeeded: true
            ),
        ],
        videoSourceAnalysis: VideoSourceAnalysisExecutionEvidence(
            videoSourceCount: videoCount,
            startedAnalysisTaskCount: videoCount,
            peakInFlightAnalysisTaskCount: videoCount == 0 ? 0 : 1
        )
    )
}
