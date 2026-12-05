import CryptoKit
import Darwin
import Foundation

package struct TrainingFilesystemOperations: Sendable {
    package static let live = Self()
}

package enum CompletedTrainingCleanupAuthorization: Sendable, Equatable {
    case deferred
    case unavailable
    case published(ValidatedPublishedResult)
}

package enum CompletedTrainingCleanupReconciliation: Sendable, Equatable {
    case noTraining
    case noJournal
    case completed
    case requiresPublishedResult
    case deferredConflict
}

package struct PreparedTrainingManifestSourceIdentity: Sendable, Equatable {
    package let device: dev_t
    package let inode: ino_t
    package let byteCount: off_t
    package let owner: uid_t
    package let mode: mode_t
    package let linkCount: nlink_t
    package let modifiedSeconds: time_t
    package let modifiedNanoseconds: Int64
    package let changedSeconds: time_t
    package let changedNanoseconds: Int64

    init(_ st: stat) {
        device = st.st_dev
        inode = st.st_ino
        byteCount = st.st_size
        owner = st.st_uid
        mode = st.st_mode
        linkCount = st.st_nlink
        modifiedSeconds = st.st_mtimespec.tv_sec
        modifiedNanoseconds = Int64(st.st_mtimespec.tv_nsec)
        changedSeconds = st.st_ctimespec.tv_sec
        changedNanoseconds = Int64(st.st_ctimespec.tv_nsec)
    }

    package func matches(_ st: stat) -> Bool {
        PreparedTrainingManifestSourceIdentity(st) == self
    }
}

public enum TrainingArtifactStore {
    private static let maximumBytes = 1_048_576
    private static let resumeTransitionLeaf = ".resume-transition.json"
    private static let maximumResumeTransitionBytes = 8 * 1_024

    final class CheckpointResumeFiles {
        private let paths: ProjectPaths
        private let sourceManifest: Data

        var sourceManifestSHA256: String {
            SHA256.hash(data: sourceManifest).map { String(format: "%02x", $0) }.joined()
        }

        init?(
            paths: ProjectPaths,
            projectRootDescriptor: Int32,
            artifact: TrainingArtifact
        ) throws {
            let resolved = try TrainingArtifactStore.resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
            let data = try BoundedFileReader.readRegularFile(
                at: resolved.trainingManifestURL,
                maximumBytes: maximumBytes
            )
            guard try JSONDecoder().decode(TrainingArtifact.self, from: data) == artifact else {
                throw TrainingArtifactStoreError.invalidManifest
            }
            var st = stat()
            if Darwin.lstat(resolved.msplatCheckpointURL.path, &st) != 0 {
                if errno == ENOENT { return nil }
                throw TrainingArtifactStoreError.invalidManifest
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
                throw TrainingArtifactStoreError.invalidManifest
            }
            self.paths = resolved
            self.sourceManifest = data
        }

        func readTransition() throws -> Data? {
            let url = paths.msplatCheckpointURL.appendingPathComponent(resumeTransitionLeaf)
            do {
                return try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumResumeTransitionBytes)
            } catch where BoundedFileReader.isMissingFileError(error) {
                return nil
            }
        }

        func recordTransition(_ data: Data) throws {
            try verifyCheckpointRoot()
            guard data.count <= maximumResumeTransitionBytes else {
                throw TrainingArtifactStoreError.invalidManifest
            }
            let url = paths.msplatCheckpointURL.appendingPathComponent(resumeTransitionLeaf)
            try writePrivateAtomic(data, to: url)
        }

        func verifyCheckpointRoot() throws {
            var st = stat()
            guard Darwin.lstat(paths.msplatCheckpointURL.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid() else {
                throw TrainingArtifactStoreError.invalidManifest
            }
        }

        func persistRecoveredArtifact(_ artifact: TrainingArtifact) throws {
            try verifyCheckpointRoot()
            let current = try BoundedFileReader.readRegularFile(
                at: paths.trainingManifestURL,
                maximumBytes: maximumBytes
            )
            guard current == sourceManifest else {
                throw TrainingArtifactStoreError.invalidManifest
            }
            try TrainingArtifactStore.persist(artifact, paths: paths)
        }
    }

    public static func load(from url: URL, projectPaths: ProjectPaths) throws -> TrainingArtifact {
        let artifact = try loadManifest(from: url, projectPaths: projectPaths)
        try validateArtifact(artifact, projectPaths: projectPaths)
        return artifact
    }

    static func loadManifest(from url: URL, projectPaths: ProjectPaths) throws -> TrainingArtifact {
        try validateManifestLocation(url, projectPaths: projectPaths)
        let data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes)
        guard !data.isEmpty else { throw TrainingArtifactStoreError.invalidManifest }
        let artifact = try JSONDecoder().decode(TrainingArtifact.self, from: data)
        try validateManifest(artifact, projectPaths: projectPaths)
        return artifact
    }

    public static func save(_ artifact: TrainingArtifact, to url: URL, projectPaths: ProjectPaths) throws {
        try save(artifact, to: url, projectPaths: projectPaths, operations: .live)
    }

    package static func save(
        _ artifact: TrainingArtifact,
        to url: URL,
        projectPaths: ProjectPaths,
        operations _: TrainingFilesystemOperations
    ) throws {
        try validateManifestLocation(url, projectPaths: projectPaths)
        try validateArtifact(artifact, projectPaths: projectPaths)
        let data = try encodedManifestData(artifact, projectPaths: projectPaths)
        try FileManager.default.createDirectory(at: projectPaths.trainingURL, withIntermediateDirectories: true)
        try writePrivateAtomic(data, to: url)
    }

    public static func persist(_ artifact: TrainingArtifact, paths: ProjectPaths) throws {
        try persist(artifact, paths: paths, operations: .live)
    }

    package static func persist(
        _ artifact: TrainingArtifact,
        paths: ProjectPaths,
        operations: TrainingFilesystemOperations
    ) throws {
        try save(artifact, to: paths.trainingManifestURL, projectPaths: paths, operations: operations)
    }

    package static func encodedManifestData(
        _ artifact: TrainingArtifact,
        projectPaths: ProjectPaths
    ) throws -> Data {
        try validateManifest(artifact, projectPaths: projectPaths)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(artifact)
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw TrainingArtifactStoreError.invalidManifest
        }
        return data
    }

    package static func encodedManifestData(
        _ artifact: TrainingArtifact,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32
    ) throws -> Data {
        let resolved = try resolveDescriptorPaths(projectPaths, descriptor: projectRootDescriptor)
        return try encodedManifestData(artifact, projectPaths: resolved)
    }

    package static func validateManifest(
        _ artifact: TrainingArtifact,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32
    ) throws {
        let resolved = try resolveDescriptorPaths(projectPaths, descriptor: projectRootDescriptor)
        try validateManifest(artifact, projectPaths: resolved)
    }

    package static func persistPreparedManifest(
        _ data: Data,
        artifact: TrainingArtifact,
        paths: ProjectPaths
    ) throws {
        let outputURL = try paths.resolveProjectRelativePath(artifact.outputPath ?? "")
        let evidence = try ProjectArtifactValidator.validatedPlyEvidence(at: outputURL)
        try persistPreparedManifest(data, artifact: artifact, validatedOutputEvidence: evidence, paths: paths)
    }

    package static func persistPreparedManifest(
        _ data: Data,
        artifact: TrainingArtifact,
        validatedOutputEvidence: ValidatedPlyArtifactEvidence,
        paths: ProjectPaths,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        var st = stat()
        guard Darwin.lstat(paths.trainingManifestURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1 else {
            throw TrainingArtifactStoreError.invalidManifest
        }
        try persistPreparedManifest(
            data,
            artifact: artifact,
            validatedOutputEvidence: validatedOutputEvidence,
            expectedSourceIdentity: PreparedTrainingManifestSourceIdentity(st),
            paths: paths,
            operations: operations
        )
    }

    package static func persistPreparedManifest(
        _ data: Data,
        artifact: TrainingArtifact,
        validatedOutputEvidence: ValidatedPlyArtifactEvidence,
        expectedSourceIdentity: PreparedTrainingManifestSourceIdentity,
        paths: ProjectPaths,
        operations _: TrainingFilesystemOperations = .live
    ) throws {
        try validateManifestLocation(paths.trainingManifestURL, projectPaths: paths)
        try validateManifest(artifact, projectPaths: paths)
        try validateCompletedOutput(artifact, evidence: validatedOutputEvidence)
        guard artifact.outputPath == "Output/splat.ply",
              data == (try encodedManifestData(artifact, projectPaths: paths)) else {
            throw TrainingArtifactStoreError.invalidManifest
        }
        var st = stat()
        guard Darwin.lstat(paths.trainingManifestURL.path, &st) == 0,
              expectedSourceIdentity.matches(st) else {
            throw TrainingArtifactStoreError.invalidManifest
        }
        try writePrivateAtomic(data, to: paths.trainingManifestURL)
    }

    package static func persistPreparedManifest(
        _ data: Data,
        artifact: TrainingArtifact,
        validatedOutputEvidence: ValidatedPlyArtifactEvidence,
        expectedSourceIdentity: PreparedTrainingManifestSourceIdentity,
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        let resolved = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        try persistPreparedManifest(
            data,
            artifact: artifact,
            validatedOutputEvidence: validatedOutputEvidence,
            expectedSourceIdentity: expectedSourceIdentity,
            paths: resolved,
            operations: operations
        )
    }

    package static func removeDisposableCompletedPayload(
        paths: ProjectPaths,
        publishedResult _: ValidatedPublishedResult,
        operations _: TrainingFilesystemOperations = .live,
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws {
        if shouldCancel() { throw CancellationError() }
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.msplatCheckpointURL.path) {
            try fm.removeItem(at: paths.msplatCheckpointURL)
        }
        let msplatDir = paths.trainingURL.appendingPathComponent("msplat", isDirectory: true)
        if fm.fileExists(atPath: msplatDir.path) {
            try fm.removeItem(at: msplatDir)
        }
    }

    package static func removeDisposableCompletedPayload(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        publishedResult: ValidatedPublishedResult,
        operations: TrainingFilesystemOperations = .live,
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws {
        let resolved = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        try removeDisposableCompletedPayload(
            paths: resolved,
            publishedResult: publishedResult,
            operations: operations,
            shouldCancel: shouldCancel
        )
    }

    package static func reconcileDisposableCompletedPayloadForPipelineStartup(
        paths: ProjectPaths,
        publishedResultOperations _: PublishedResultPairOperations,
        trainingOperations _: TrainingFilesystemOperations,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> CompletedTrainingCleanupReconciliation {
        if shouldCancel() { throw CancellationError() }
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.trainingURL.path) else { return .noTraining }
        try? fm.removeItem(at: paths.completedTrainingCleanupJournalURL)
        try? fm.removeItem(at: paths.checkpointDiscardCleanupJournalURL)
        return .noJournal
    }

    package static func reconcileDisposableCompletedPayloadForPipelineStartup(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        publishedResultOperations: PublishedResultPairOperations,
        trainingOperations: TrainingFilesystemOperations,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> CompletedTrainingCleanupReconciliation {
        let resolved = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        return try reconcileDisposableCompletedPayloadForPipelineStartup(
            paths: resolved,
            publishedResultOperations: publishedResultOperations,
            trainingOperations: trainingOperations,
            shouldCancel: shouldCancel
        )
    }

    package static func removePreviewPayload(
        paths: ProjectPaths,
        operations _: TrainingFilesystemOperations = .live
    ) throws {
        let fm = FileManager.default
        let msplatDir = paths.trainingURL.appendingPathComponent("msplat", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(atPath: msplatDir.path) else { return }
        for item in items where item == "preview.ply" || (item.hasPrefix(".preview.ply.preview.tmp.") && item.hasSuffix(".ply")) {
            try? fm.removeItem(at: msplatDir.appendingPathComponent(item))
        }
    }

    public static func discardCheckpointedArtifact(metadata: inout ProjectMetadata, paths: ProjectPaths) throws {
        try discardCheckpointedArtifact(metadata: &metadata, paths: paths, operations: .live)
    }

    package static func discardCheckpointedArtifact(
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        operations: TrainingFilesystemOperations
    ) throws {
        try discardCheckpointedPayload(paths: paths, operations: operations)
        try ProjectMetadataStore.savePreservingUserEditableFields(metadata, to: paths.metadataURL)
    }

    package static func discardCheckpointedPayload(
        paths: ProjectPaths,
        operations _: TrainingFilesystemOperations = .live
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.msplatCheckpointURL.path) {
            try fm.removeItem(at: paths.msplatCheckpointURL)
        }
        if fm.fileExists(atPath: paths.trainingManifestURL.path) {
            try fm.removeItem(at: paths.trainingManifestURL)
        }
    }

    static func archiveCheckpointedPayload(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        operations _: TrainingFilesystemOperations
    ) throws -> String {
        let resolved = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        let manifestData = try BoundedFileReader.readRegularFile(
            at: resolved.trainingManifestURL,
            maximumBytes: maximumBytes
        )
        let artifact = try JSONDecoder().decode(TrainingArtifact.self, from: manifestData)
        try validateManifest(artifact, projectPaths: resolved)
        guard artifact.completionStatus == .checkpointed else {
            throw TrainingArtifactStoreError.invalidManifest
        }

        let archiveLeaf = ".checkpoint-archive-\(UUID().uuidString.lowercased())"
        let archiveURL = resolved.root.appendingPathComponent(archiveLeaf, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: archiveURL, withIntermediateDirectories: false)
        try writePrivateAtomic(manifestData, to: archiveURL.appendingPathComponent("training_manifest.json"))
        try fm.moveItem(at: resolved.msplatCheckpointURL, to: archiveURL.appendingPathComponent("msplat", isDirectory: true))
        try fm.removeItem(at: resolved.trainingManifestURL)
        return archiveLeaf
    }

    package static func discardCheckpointedPayload(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        let resolved = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        try discardCheckpointedPayload(paths: resolved, operations: operations)
    }

    public static func discardCompletedArtifact(metadata: inout ProjectMetadata, paths: ProjectPaths) throws {
        try discardCompletedArtifact(metadata: &metadata, paths: paths, operations: .live)
    }

    package static func discardCompletedArtifact(
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        operations: TrainingFilesystemOperations
    ) throws {
        try discardCompletedPayload(paths: paths, operations: operations)
        try ProjectMetadataStore.savePreservingUserEditableFields(metadata, to: paths.metadataURL)
    }

    package static func discardCompletedPayload(
        paths: ProjectPaths,
        operations _: TrainingFilesystemOperations = .live
    ) throws {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: paths.trainingURL.path) else { return }
        for item in items {
            try fm.removeItem(at: paths.trainingURL.appendingPathComponent(item))
        }
    }

    package static func discardCompletedPayload(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        let resolved = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        try discardCompletedPayload(paths: resolved, operations: operations)
    }

    static func validateArtifact(_ artifact: TrainingArtifact, projectPaths: ProjectPaths) throws {
        try validateManifest(artifact, projectPaths: projectPaths)
        if artifact.completionStatus == .completed, let path = artifact.outputPath {
            try validateOutputBinding(artifact, outputURL: projectPaths.resolveProjectRelativePath(path))
        }
    }

    static func validateManifest(_ artifact: TrainingArtifact, projectPaths: ProjectPaths) throws {
        let sanctionedBudgets = RunPlanResolver.sanctionedTrainerBudgets(for: artifact.detailProfile)
        let derivation = artifact.datasetDerivation
        guard artifact.schemaVersion == TrainingArtifact.currentSchemaVersion,
              !artifact.trainerVersion.isEmpty,
              !artifact.runtimeVersion.isEmpty,
              isSHA256(artifact.trainerBuildDigest),
              isSHA256(artifact.inputDigest),
              isSHA256(artifact.geometryDigest),
              derivation.schemaVersion == MsplatDatasetDerivationArtifact.currentSchemaVersion,
              isSHA256(derivation.sourceGeometryManifestSHA256),
              isSHA256(derivation.sourceSelectedFramesDigest),
              derivation.maximumImageDimension > 0,
              !derivation.toolchainVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ["colmap", "imported"].contains(derivation.colmapProvenance.identifier),
              !derivation.colmapProvenance.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !derivation.colmapProvenance.revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isSHA256(derivation.colmapProvenance.payloadSHA256),
              !derivation.registeredImageNames.isEmpty,
              Set(derivation.registeredImageNames).count == derivation.registeredImageNames.count,
              derivation.registeredImageNames.allSatisfy(isSafeImageName),
              derivation.datasetInputDigest == artifact.inputDigest,
              derivation.datasetGeometryDigest == artifact.geometryDigest,
              sanctionedBudgets.contains(where: {
                  $0.iterations == artifact.iterationLimit && $0.plateau == artifact.plateauWindow
              }),
              artifact.completedIteration >= 0,
              artifact.completedIteration <= artifact.iterationLimit,
              artifact.gaussianCount > 0,
              artifact.elapsedSeconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
              artifact.peakMemoryBytes > 0,
              artifact.memoryBudgetBytes > 0,
              TrainingMemoryBudget.isValid(artifact.resourceAdmission),
              UInt64(exactly: artifact.memoryBudgetBytes).map({ $0 <= artifact.resourceAdmission.allowedTrainerBytes }) == true,
              artifact.rasterFallbackCount >= 0,
              artifact.rasterFallbackCount <= min(artifact.completedIteration, Int(UInt32.max)),
              artifact.rasterExactFallbackElapsedSeconds.isFinite,
              artifact.rasterExactFallbackElapsedSeconds >= 0,
              artifact.rasterExactBufferGrowthCount >= 0,
              artifact.rasterExactBufferGrowthCount <= artifact.rasterFallbackCount,
              artifact.rasterExactBufferBytesAdded >= 0,
              artifact.rasterReplayElapsedSeconds.isFinite,
              artifact.rasterReplayElapsedSeconds >= 0,
              artifact.rasterPeakExactIntersectionCapacity >= 0,
              artifact.rasterPeakExactIntersectionCapacity <= Int64(UInt32.max),
              (artifact.rasterExactBufferBytesAdded == 0
                  || 1 + ((artifact.rasterExactBufferBytesAdded - 1) / artifact.memoryBudgetBytes)
                      <= Int64(artifact.rasterExactBufferGrowthCount)),
              ((artifact.rasterFallbackCount == 0
                  && artifact.rasterExactFallbackElapsedSeconds == 0
                  && artifact.rasterExactBufferGrowthCount == 0
                  && artifact.rasterExactBufferBytesAdded == 0
                  && artifact.rasterReplayElapsedSeconds == 0
                  && artifact.rasterPeakExactIntersectionCapacity == 0)
               || (artifact.rasterFallbackCount > 0
                  && artifact.rasterExactFallbackElapsedSeconds > 0
                  && artifact.rasterExactBufferGrowthCount > 0
                  && artifact.rasterExactBufferBytesAdded > 0
                  && artifact.rasterReplayElapsedSeconds > 0
                  && artifact.rasterPeakExactIntersectionCapacity > 2_048)),
              artifact.droppedIntersectionCount == 0 else {
            throw TrainingArtifactStoreError.invalidManifest
        }

        switch artifact.completionStatus {
        case .checkpointed:
            guard let path = artifact.checkpointPath,
                  path == "Training/checkpoints/msplat",
                  let digest = artifact.checkpointDigest,
                  isSHA256(digest),
                  artifact.completedIteration < artifact.iterationLimit,
                  artifact.outputPath == nil,
                  artifact.outputSHA256 == nil,
                  artifact.outputBytes == nil,
                  artifact.elapsedSeconds == nil,
                  artifact.sceneBounds == nil else {
                throw TrainingArtifactStoreError.invalidManifest
            }
            _ = try projectPaths.resolveProjectRelativePath(path)
        case .completed:
            guard let path = artifact.outputPath,
                  path == "Training/msplat/splat.ply" || path == "Output/splat.ply",
                  let outputSHA256 = artifact.outputSHA256,
                  isSHA256(outputSHA256),
                  let outputBytes = artifact.outputBytes,
                  outputBytes > 0,
                  artifact.completedIteration > 0,
                  artifact.checkpointPath == nil,
                  artifact.checkpointDigest == nil,
                  artifact.sceneBounds?.isValid == true,
                  let elapsedSeconds = artifact.elapsedSeconds,
                  artifact.rasterExactFallbackElapsedSeconds <= elapsedSeconds,
                  artifact.rasterReplayElapsedSeconds <= elapsedSeconds else {
                throw TrainingArtifactStoreError.invalidManifest
            }
            _ = try projectPaths.resolveProjectRelativePath(path)
        }
    }

    static func validateOutputBinding(_ artifact: TrainingArtifact, outputURL: URL) throws {
        guard let evidence = try? ProjectArtifactValidator.validatedPlyEvidence(at: outputURL) else {
            throw TrainingArtifactStoreError.invalidManifest
        }
        try validateCompletedOutput(artifact, evidence: evidence)
    }

    package static func validateCompletedOutput(
        _ artifact: TrainingArtifact,
        evidence: ValidatedPlyArtifactEvidence
    ) throws {
        guard artifact.completionStatus == .completed,
              let expectedDigest = artifact.outputSHA256,
              let expectedBytes = artifact.outputBytes,
              expectedBytes > 0,
              evidence.vertexCount == artifact.gaussianCount,
              evidence.byteCount == UInt64(expectedBytes),
              evidence.sha256 == expectedDigest,
              let recordedBounds = artifact.sceneBounds,
              SplatSceneBoundsCalculator.matches(recordedBounds, evidence.sceneBounds) else {
            throw TrainingArtifactStoreError.invalidManifest
        }
    }

    public static func validateCompletedOutput(_ artifact: TrainingArtifact, at outputURL: URL) throws {
        try validateOutputBinding(artifact, outputURL: outputURL)
    }

    private static func resolveDescriptorPaths(_ paths: ProjectPaths, descriptor: Int32) throws -> ProjectPaths {
        let storageCount = (Int(MAXPATHLEN) + MemoryLayout<Darwin.flock>.stride - 1) / MemoryLayout<Darwin.flock>.stride
        var storage = [Darwin.flock](repeating: Darwin.flock(), count: storageCount)
        let status = storage.withUnsafeMutableBufferPointer { buf in
            Darwin.fcntl(descriptor, F_GETPATH, buf.baseAddress!)
        }
        guard status == 0 else { throw TrainingArtifactStoreError.invalidManifest }
        let bytes = storage.withUnsafeBytes { Array($0.prefix(Int(MAXPATHLEN))) }
        guard let end = bytes.firstIndex(of: 0), end > 1,
              let path = String(bytes: bytes[..<end], encoding: .utf8),
              path.hasPrefix("/") else {
            throw TrainingArtifactStoreError.invalidManifest
        }
        return ProjectPaths(root: URL(fileURLWithPath: path, isDirectory: true))
    }

    private static func writePrivateAtomic(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try data.write(to: tempURL, options: [])
        _ = Darwin.chmod(tempURL.path, 0o600)
        if Darwin.rename(tempURL.path, url.path) != 0 {
            throw TrainingArtifactStoreError.invalidManifest
        }
    }

    private static func validateManifestLocation(_ url: URL, projectPaths: ProjectPaths) throws {
        do {
            _ = try projectPaths.validateReservedProjectPath(url, relativePath: "Training/training_manifest.json")
        } catch {
            throw TrainingArtifactStoreError.invalidManifest
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isSafeImageName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        let url = URL(fileURLWithPath: name)
        guard url.lastPathComponent == name else { return false }
        return ["jpg", "jpeg", "png"].contains(url.pathExtension.lowercased())
    }
}

public enum TrainingArtifactStoreError: Error, LocalizedError {
    case invalidManifest

    public var errorDescription: String? {
        "Training manifest is invalid or incompatible with this run."
    }
}
