import CryptoKit
import Darwin
import Foundation

package typealias PreparedTrainingManifestPersistence = @Sendable (
    Data,
    TrainingArtifact,
    ValidatedPlyArtifactEvidence,
    PreparedTrainingManifestSourceIdentity,
    ProjectPaths
) throws -> Void

package typealias DescriptorBoundPreparedTrainingManifestPersistence = @Sendable (
    Data,
    TrainingArtifact,
    ValidatedPlyArtifactEvidence,
    PreparedTrainingManifestSourceIdentity,
    ProjectPaths,
    Int32
) throws -> Void

private typealias OptionalDescriptorManifestPersistence = (
    Data,
    TrainingArtifact,
    ValidatedPlyArtifactEvidence,
    PreparedTrainingManifestSourceIdentity,
    ProjectPaths,
    Int32?
) throws -> Void

package enum PublishedResultPublisher {
    package static func recordFirstViewerReadyTiming(
        _ seconds: Double,
        publicationID: UUID,
        expectedGeneration: PublishedResultGeneration? = nil,
        paths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        pairOperations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        beforeLockedUpdate: @escaping @Sendable () -> Void = {}
    ) throws -> ValidatedPublishedResult {
        try PublishedResultPairStore.recordFirstViewerReadyTiming(
            seconds,
            expectedPublicationID: publicationID,
            expectedGeneration: expectedGeneration,
            projectPaths: paths,
            projectRootDescriptor: projectRootDescriptor,
            operations: pairOperations,
            shouldCancel: shouldCancel,
            beforeLockedUpdate: beforeLockedUpdate
        )
    }

    package static func resolveCompletedTraining(
        metadata: ProjectMetadata,
        resolvedRunPlan: ResolvedRunPlan,
        paths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        pairOperations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws -> ValidatedPublishedResult? {
        if shouldCancel() { throw CancellationError() }
        let resolvedPaths = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        let manifestData = try readBoundedFile(at: resolvedPaths.trainingManifestURL, maximumBytes: PublishedSplatReceiptStore.maximumBytes)
        let training = try JSONDecoder().decode(TrainingArtifact.self, from: manifestData)
        let geometryData = try readBoundedFile(at: resolvedPaths.geometryManifestURL, maximumBytes: GeometryArtifactStore.maximumManifestBytes)
        let geometry = try JSONDecoder().decode(GeometryArtifact.self, from: geometryData)
        guard geometry.schemaVersion == GeometryArtifact.currentSchemaVersion else {
            throw PublishedResultPairError.publicationConflict("the canonical geometry manifest has an unsupported schema")
        }
        let geometryDigest = sha256(geometryData)

        guard training.completionStatus == .completed,
              training.outputPath == PublishedSplatReceipt.canonicalOutputPath,
              geometryDigest == training.datasetDerivation.sourceGeometryManifestSHA256 else {
            return nil
        }
        guard case .available(let result) = try PublishedResultPairStore.resolve(
            projectPaths: resolvedPaths,
            projectRootDescriptor: projectRootDescriptor,
            operations: pairOperations,
            shouldCancel: shouldCancel
        ) else {
            return nil
        }
        if shouldCancel() { throw CancellationError() }
        let expected = try PublishedSplatReceiptFactory.makeAdoptionCandidate(
            existing: result.receipt,
            metadata: metadata,
            resolvedRunPlan: resolvedRunPlan,
            geometry: geometry,
            geometryManifestDigest: geometryDigest,
            reboundTraining: training,
            reboundTrainingManifestData: manifestData,
            outputEvidence: result.outputEvidence,
            projectPaths: resolvedPaths,
            projectRootDescriptor: projectRootDescriptor
        )
        guard PublishedSplatReceiptFactory.isBound(result.receipt, to: expected) else {
            return nil
        }
        return result
    }

    package static func publishCompletedTraining(
        metadata: ProjectMetadata,
        resolvedRunPlan: ResolvedRunPlan,
        geometry: GeometryArtifact,
        paths: ProjectPaths,
        publicationID: UUID,
        publishedAt: Date,
        expectedDatasetDerivation: MsplatDatasetDerivationArtifact? = nil,
        pairOperations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        beforePublish: @escaping @Sendable () -> Void = {},
        persistPreparedManifest: @escaping PreparedTrainingManifestPersistence = {
            data, artifact, evidence, expectedSourceIdentity, paths in
            try TrainingArtifactStore.persistPreparedManifest(
                data,
                artifact: artifact,
                validatedOutputEvidence: evidence,
                expectedSourceIdentity: expectedSourceIdentity,
                paths: paths
            )
        }
    ) throws -> ValidatedPublishedResult {
        try publishCompletedTrainingBound(
            metadata: metadata,
            resolvedRunPlan: resolvedRunPlan,
            geometry: geometry,
            paths: paths,
            projectRootDescriptor: nil,
            publicationID: publicationID,
            publishedAt: publishedAt,
            expectedDatasetDerivation: expectedDatasetDerivation,
            pairOperations: pairOperations,
            shouldCancel: shouldCancel,
            beforePublish: beforePublish
        ) { data, artifact, evidence, sourceID, paths, _ in
            try persistPreparedManifest(data, artifact, evidence, sourceID, paths)
        }
    }

    package static func publishCompletedTraining(
        metadata: ProjectMetadata,
        resolvedRunPlan: ResolvedRunPlan,
        geometry: GeometryArtifact,
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        publicationID: UUID,
        publishedAt: Date,
        expectedDatasetDerivation: MsplatDatasetDerivationArtifact? = nil,
        pairOperations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        beforePublish: @escaping @Sendable () -> Void = {},
        persistPreparedManifest: @escaping DescriptorBoundPreparedTrainingManifestPersistence = {
            data, artifact, evidence, expectedSourceIdentity, paths, projectRootDescriptor in
            try TrainingArtifactStore.persistPreparedManifest(
                data,
                artifact: artifact,
                validatedOutputEvidence: evidence,
                expectedSourceIdentity: expectedSourceIdentity,
                paths: paths,
                projectRootDescriptor: projectRootDescriptor
            )
        }
    ) throws -> ValidatedPublishedResult {
        try publishCompletedTrainingBound(
            metadata: metadata,
            resolvedRunPlan: resolvedRunPlan,
            geometry: geometry,
            paths: paths,
            projectRootDescriptor: projectRootDescriptor,
            publicationID: publicationID,
            publishedAt: publishedAt,
            expectedDatasetDerivation: expectedDatasetDerivation,
            pairOperations: pairOperations,
            shouldCancel: shouldCancel,
            beforePublish: beforePublish
        ) { data, artifact, evidence, sourceID, paths, descriptor in
            guard let descriptor else {
                throw PublishedResultPairError.publicationConflict("the project root descriptor was lost")
            }
            try persistPreparedManifest(data, artifact, evidence, sourceID, paths, descriptor)
        }
    }

    private static func publishCompletedTrainingBound(
        metadata: ProjectMetadata,
        resolvedRunPlan: ResolvedRunPlan,
        geometry: GeometryArtifact,
        paths: ProjectPaths,
        projectRootDescriptor: Int32?,
        publicationID: UUID,
        publishedAt: Date,
        expectedDatasetDerivation: MsplatDatasetDerivationArtifact?,
        pairOperations: PublishedResultPairOperations,
        shouldCancel: @escaping @Sendable () -> Bool,
        beforePublish: @escaping @Sendable () -> Void,
        persistPreparedManifest: OptionalDescriptorManifestPersistence
    ) throws -> ValidatedPublishedResult {
        if shouldCancel() { throw CancellationError() }
        guard metadata.pendingPublicationID == publicationID else {
            throw PublishedResultPairError.publicationConflict(
                "the proposed publication does not match the durable run identity"
            )
        }
        let resolvedPaths = try resolveDescriptorPaths(paths, descriptor: projectRootDescriptor)
        let sourceIdentity = try readSourceIdentity(at: resolvedPaths.trainingManifestURL)
        let manifestData = try readBoundedFile(at: resolvedPaths.trainingManifestURL, maximumBytes: PublishedSplatReceiptStore.maximumBytes)
        let persistedTraining = try JSONDecoder().decode(TrainingArtifact.self, from: manifestData)

        let geometryData = try readBoundedFile(at: resolvedPaths.geometryManifestURL, maximumBytes: GeometryArtifactStore.maximumManifestBytes)
        let diskGeometry = try JSONDecoder().decode(GeometryArtifact.self, from: geometryData)
        guard diskGeometry.schemaVersion == GeometryArtifact.currentSchemaVersion else {
            throw PublishedResultPairError.publicationConflict("the canonical geometry manifest has an unsupported schema")
        }
        let geometryDigest = sha256(geometryData)

        guard persistedTraining.completionStatus == .completed,
              persistedTraining.outputPath == "Training/msplat/splat.ply"
                || persistedTraining.outputPath == PublishedSplatReceipt.canonicalOutputPath else {
            throw PublishedResultPairError.invalidSource
        }
        if let expectedDatasetDerivation, persistedTraining.datasetDerivation != expectedDatasetDerivation {
            throw PublishedResultPairError.publicationConflict(
                "the completed training manifest no longer matches the validated dataset"
            )
        }
        guard diskGeometry == geometry,
              geometryDigest == persistedTraining.datasetDerivation.sourceGeometryManifestSHA256 else {
            throw PublishedResultPairError.publicationConflict(
                "the canonical geometry manifest changed before publication"
            )
        }

        var reboundTraining = persistedTraining
        reboundTraining.outputPath = PublishedSplatReceipt.canonicalOutputPath
        let reboundManifest = try TrainingArtifactStore.encodedManifestData(reboundTraining, projectPaths: resolvedPaths)

        func makeReceipt(evidence: ValidatedPlyArtifactEvidence) throws -> PublishedSplatReceipt {
            do {
                try TrainingArtifactStore.validateCompletedOutput(persistedTraining, evidence: evidence)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            return try PublishedSplatReceiptFactory.make(
                metadata: metadata,
                resolvedRunPlan: resolvedRunPlan,
                geometry: diskGeometry,
                geometryManifestDigest: geometryDigest,
                reboundTraining: reboundTraining,
                reboundTrainingManifestData: reboundManifest,
                outputEvidence: evidence,
                projectPaths: resolvedPaths,
                projectRootDescriptor: projectRootDescriptor,
                publicationID: publicationID,
                publishedAt: publishedAt
            )
        }

        func persistManifest(_ result: ValidatedPublishedResult) throws {
            try persistPreparedManifest(
                reboundManifest,
                reboundTraining,
                result.outputEvidence,
                sourceIdentity,
                resolvedPaths,
                projectRootDescriptor
            )
        }

        if let adopted = try PublishedResultPairStore.commitResolvedResultIf(
            projectPaths: resolvedPaths,
            projectRootDescriptor: projectRootDescriptor,
            operations: pairOperations,
            shouldCancel: shouldCancel,
            matches: { existing in
                guard existing.receipt.publicationID == publicationID else { return false }
                try TrainingArtifactStore.validateCompletedOutput(persistedTraining, evidence: existing.outputEvidence)
                let expected = try PublishedSplatReceiptFactory.makeAdoptionCandidate(
                    existing: existing.receipt,
                    metadata: metadata,
                    resolvedRunPlan: resolvedRunPlan,
                    geometry: diskGeometry,
                    geometryManifestDigest: geometryDigest,
                    reboundTraining: reboundTraining,
                    reboundTrainingManifestData: reboundManifest,
                    outputEvidence: existing.outputEvidence,
                    projectPaths: resolvedPaths,
                    projectRootDescriptor: projectRootDescriptor
                )
                return PublishedSplatReceiptFactory.isBound(existing.receipt, to: expected)
            },
            afterCommit: persistManifest
        ) {
            return adopted
        }

        guard persistedTraining.outputPath == "Training/msplat/splat.ply" else {
            throw PublishedResultPairError.publicationConflict(
                "the canonical training manifest does not match its receipt"
            )
        }
        if shouldCancel() { throw CancellationError() }
        beforePublish()
        if shouldCancel() { throw CancellationError() }

        return try PublishedResultPairStore.publish(
            sourceProjectRelativePath: "Training/msplat/splat.ply",
            projectPaths: resolvedPaths,
            projectRootDescriptor: projectRootDescriptor,
            operations: pairOperations,
            shouldCancel: shouldCancel,
            adoptExisting: { existing, proposed in
                existing.receipt.publicationID == publicationID
                    && PublishedSplatReceiptFactory.isBound(existing.receipt, to: proposed)
            },
            afterCommit: persistManifest,
            makeReceipt: makeReceipt
        )
    }

    private static func resolveDescriptorPaths(_ paths: ProjectPaths, descriptor: Int32?) throws -> ProjectPaths {
        guard let descriptor else { return paths }
        let storageCount = (Int(MAXPATHLEN) + MemoryLayout<Darwin.flock>.stride - 1) / MemoryLayout<Darwin.flock>.stride
        var storage = [Darwin.flock](repeating: Darwin.flock(), count: storageCount)
        let status = storage.withUnsafeMutableBufferPointer { buf in
            Darwin.fcntl(descriptor, F_GETPATH, buf.baseAddress!)
        }
        guard status == 0 else {
            throw PublishedResultPairError.publicationConflict("the project root descriptor could not be resolved")
        }
        let bytes = storage.withUnsafeBytes { Array($0.prefix(Int(MAXPATHLEN))) }
        guard let end = bytes.firstIndex(of: 0), end > 1,
              let path = String(bytes: bytes[..<end], encoding: .utf8),
              path.hasPrefix("/") else {
            throw PublishedResultPairError.publicationConflict("the project root descriptor is unsafe")
        }
        return ProjectPaths(root: URL(fileURLWithPath: path, isDirectory: true))
    }

    private static func readBoundedFile(at url: URL, maximumBytes: Int) throws -> Data {
        do {
            return try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes)
        } catch {
            throw PublishedResultPairError.publicationConflict("could not read \(url.lastPathComponent)")
        }
    }

    private static func readSourceIdentity(at url: URL) throws -> PreparedTrainingManifestSourceIdentity {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1 else {
            throw PublishedResultPairError.publicationConflict("the training manifest could not be inspected")
        }
        return PreparedTrainingManifestSourceIdentity(st)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
