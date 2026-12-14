import Darwin
import Foundation

public struct FinishedProjectAuthenticatedToolchain: Sendable {
    public let root: URL
    public let installation: ToolchainInstallationEvidence

    public init(root: URL, installation: ToolchainInstallationEvidence) {
        self.root = root
        self.installation = installation
    }
}

extension ProjectArtifactValidator {
    public static func validateFinishedProject(
        at projectURL: URL,
        expectedInput: FinishedProjectExpectedInput,
        context: FinishedProjectValidationContext = .currentReleaseHost(),
        authenticatedToolchain: FinishedProjectAuthenticatedToolchain
    ) async throws -> FinishedProjectArtifactEvidence {
        let initialInputSnapshot = try captureExpectedInputSnapshot(expectedInput)
        let initial = try await validateFinishedProject(
            at: projectURL,
            expectedInput: expectedInput,
            context: context,
            independentlyRederiveVideoFrames: true
        )
        try validateToolchainBinding(finishedProject: initial, installation: authenticatedToolchain.installation)
        let colmap = try authenticatedColmapURL(context: authenticatedToolchain, geometry: initial.geometryArtifact)
        try await reproduceRetainedTrainingDataset(
            projectURL: projectURL,
            geometryArtifact: initial.geometryArtifact,
            expectedDerivation: initial.trainingArtifact.datasetDerivation,
            expectedIdentity: MsplatDatasetIdentity(
                inputDigest: initial.trainingArtifact.inputDigest,
                geometryDigest: initial.trainingArtifact.geometryDigest
            ),
            resolvedRunPlan: initial.resolvedRunPlan,
            colmapURL: colmap,
            tooling: .init()
        )
        guard try ColmapRunner().captureRuntimeClosure(colmapPath: colmap)
                == initial.geometryArtifact.workerExecution.colmapRuntimeClosure else {
            throw FinishedProjectArtifactValidationError.invalidProject("the signed COLMAP runtime changed during replay")
        }

        let final = try await validateFinishedProject(
            at: projectURL,
            expectedInput: expectedInput,
            context: context,
            independentlyRederiveVideoFrames: true
        )
        try validateToolchainBinding(finishedProject: final, installation: authenticatedToolchain.installation)
        let currentInputSnapshot = try captureExpectedInputSnapshot(expectedInput)
        guard currentInputSnapshot == initialInputSnapshot else {
            throw FinishedProjectArtifactValidationError.invalidProject("the expected release input changed during signed dataset replay")
        }
        guard try canonicalMetadataData(final.metadata) == canonicalMetadataData(initial.metadata),
              final.requestedRunOptions == initial.requestedRunOptions,
              final.resolvedRunPlan == initial.resolvedRunPlan,
              final.toolchainRequest == initial.toolchainRequest,
              final.geometryArtifact == initial.geometryArtifact,
              final.trainingArtifact == initial.trainingArtifact,
              final.outputURL.standardizedFileURL == initial.outputURL.standardizedFileURL,
              final.outputEvidence == initial.outputEvidence else {
            throw FinishedProjectArtifactValidationError.invalidProject("the finished project changed during signed dataset replay")
        }
        return final
    }

    private static func authenticatedColmapURL(
        context: FinishedProjectAuthenticatedToolchain,
        geometry: GeometryArtifact
    ) throws -> URL {
        let root = context.root.standardizedFileURL.resolvingSymlinksInPath()
        let colmap = root.appendingPathComponent("bin/colmap").standardizedFileURL
        let runtimeClosure = geometry.workerExecution.colmapRuntimeClosure
        guard context.installation.toolchainVersion == geometry.provenance.toolchainVersion,
              context.installation.installedCriticalFileSHA256["bin/colmap"] == runtimeClosure.sha256(for: "bin/colmap"),
              FileManager.default.isExecutableFile(atPath: colmap.path),
              try GeometryArtifactStore.sha256(of: colmap) == runtimeClosure.sha256(for: "bin/colmap"),
              try ColmapRunner().captureRuntimeClosure(colmapPath: colmap) == runtimeClosure else {
            throw FinishedProjectArtifactValidationError.invalidProject("the dataset replay executable is not the signed geometry solver")
        }
        return colmap
    }

    private static func reproduceRetainedTrainingDataset(
        projectURL: URL,
        geometryArtifact: GeometryArtifact,
        expectedDerivation: MsplatDatasetDerivationArtifact,
        expectedIdentity: MsplatDatasetIdentity,
        resolvedRunPlan: ResolvedRunPlan,
        colmapURL: URL,
        tooling: PipelineRunner.Tooling
    ) async throws {
        let sourcePaths = ProjectPaths(root: projectURL)
        let scratchParent = FileManager.default.temporaryDirectory.appendingPathComponent(
            "EasySplat-finished-dataset-replay-\(UUID().uuidString)",
            isDirectory: true
        )
        let scratchRoot = scratchParent.appendingPathComponent("Replay.easysplatproj", isDirectory: true)
        let scratchPaths = ProjectPaths(root: scratchRoot)
        try FileManager.default.createDirectory(at: scratchParent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratchParent) }
        try scratchPaths.ensureDirectories()

        try copyReplayFile(from: sourcePaths.geometryManifestURL, to: scratchPaths.geometryManifestURL)
        if geometryArtifact.resolvedSource != .imported {
            try copyReplayFile(from: sourcePaths.colmapDatabaseURL, to: scratchPaths.colmapDatabaseURL)
        }
        let sourceModel = try sourcePaths.resolveProjectRelativePath(geometryArtifact.sourceModelPath)
        let scratchModel = try scratchPaths.resolveProjectRelativePath(geometryArtifact.sourceModelPath)
        try FileManager.default.createDirectory(at: scratchModel, withIntermediateDirectories: true)
        for name in ["cameras.txt", "images.txt", "points3D.txt"] {
            try copyReplayFile(
                from: sourceModel.appendingPathComponent(name),
                to: scratchModel.appendingPathComponent(name),
                expectedSHA256: geometryArtifact.modelHashes[name]
            )
        }
        for name in geometryArtifact.orderedImageNames {
            try copyReplayFile(
                from: sourcePaths.framesSelectedURL.appendingPathComponent(name),
                to: scratchPaths.framesSelectedURL.appendingPathComponent(name)
            )
        }
        if let initializer = geometryArtifact.learnedPointInitializer {
            let source = try sourcePaths.resolveProjectRelativePath(initializer.path)
            let dest = try scratchPaths.resolveProjectRelativePath(initializer.path)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try copyReplayFile(from: source, to: dest, expectedSHA256: initializer.sha256)
        }

        let root = colmapURL.deletingLastPathComponent().deletingLastPathComponent()
        let da3Root = root.appendingPathComponent("da3", isDirectory: true)
        let replayToolchain = ToolchainPaths(
            root: root,
            dataRoot: root,
            toolchainIdentity: geometryArtifact.provenance.toolchainVersion,
            colmap: colmapURL,
            msplat: root.appendingPathComponent("bin/easysplat-train"),
            metallib: root.appendingPathComponent("bin/default.metallib"),
            da3: Da3Toolchain(
                root: da3Root,
                sfmTool: da3Root.appendingPathComponent("bin/da3-sfm"),
                python: da3Root.appendingPathComponent("bin/python3"),
                models: da3Root.appendingPathComponent("models", isDirectory: true),
                modelBundle: da3Root.appendingPathComponent("models/da3-base"),
                smallModelBundle: da3Root.appendingPathComponent("models/da3-small")
            )
        )
        let runner = PipelineRunner(
            projectURL: scratchRoot,
            config: .init(
                toolchain: replayToolchain,
                developmentOverrides: DevelopmentOverrides(benchmarkSeed: 42),
                resolvedRunPlan: resolvedRunPlan
            ),
            tooling: tooling
        )
        let reproduced = try await runner.prepareMsplatDataset(
            paths: scratchPaths,
            maxImageSize: resolvedRunPlan.maximumImageDimension,
            geometryArtifact: geometryArtifact,
            progress: { _, _ in }
        )
        guard reproduced.identity == expectedIdentity, reproduced.derivation == expectedDerivation else {
            throw FinishedProjectArtifactValidationError.invalidProject("the retained training dataset cannot be reproduced by signed COLMAP")
        }

        let retained = try sourcePaths.resolveProjectRelativePath("Training/msplat_dataset")
        for name in expectedDerivation.registeredImageNames {
            try requireMatchingFile(retained.appendingPathComponent("images/\(name)"), reproduced.url.appendingPathComponent("images/\(name)"))
        }
        for name in ["cameras.bin", "images.bin", "points3D.bin", MsplatOrientationOverlay.fileName] {
            try requireMatchingFile(retained.appendingPathComponent("sparse/0/\(name)"), reproduced.url.appendingPathComponent("sparse/0/\(name)"))
        }
    }

    private static func requireMatchingFile(_ lhs: URL, _ rhs: URL) throws {
        guard try GeometryArtifactStore.sha256(of: lhs) == GeometryArtifactStore.sha256(of: rhs) else {
            throw FinishedProjectArtifactValidationError.invalidProject("the retained file \(lhs.lastPathComponent) differs from signed replay")
        }
    }

    private static func canonicalMetadataData(_ metadata: ProjectMetadata) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(metadata)
    }

    private static func copyReplayFile(from source: URL, to destination: URL, expectedSHA256: String? = nil) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: destination)
        if let expectedSHA256, try GeometryArtifactStore.sha256(of: destination) != expectedSHA256 {
            throw FinishedProjectArtifactValidationError.invalidProject("a replay source digest is not authenticated")
        }
    }
}
