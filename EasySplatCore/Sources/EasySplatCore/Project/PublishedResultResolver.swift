import CryptoKit
import Darwin
import Foundation
import simd

package struct PublishedOpeningCamera: Sendable, Equatable {
    package let eye: SIMD3<Float>
    package let forward: SIMD3<Float>
    package let up: SIMD3<Float>
    package let verticalFOVRadians: Float
}

package struct PublishedResultLiveProject: Sendable, Equatable {
    package let projectID: UUID
    package let title: String
    package let notes: String?
    package let requestedRunOptions: RequestedRunOptions
    package let retainedPhotoCount: Int
    package let viewerPreferences: ViewerPreferences

    package init(metadata: ProjectMetadata, original: ValidatedPublishedResult? = nil) {
        projectID = metadata.id
        title = metadata.title
        notes = metadata.notes
        requestedRunOptions = metadata.requestedRunOptions
        retainedPhotoCount = metadata.photoInputReceipts?.count ?? 0
        if let original {
            viewerPreferences = metadata.viewerPreferences.resolvingLegacyOpeningView(
                publicationID: original.receipt.publicationID,
                outputSHA256: original.outputEvidence.sha256
            )
        } else {
            viewerPreferences = metadata.viewerPreferences
        }
    }
}

package struct ReceiptBoundProjectSnapshot: Sendable, Equatable {
    package let snapshot: ProjectArtifactSnapshot
    package let trainingManifestData: Data
    package let geometryManifestDigest: String
    package let openingCamera: PublishedOpeningCamera?

    package init(
        snapshot: ProjectArtifactSnapshot,
        trainingManifestData: Data,
        geometryManifestDigest: String,
        openingCamera: PublishedOpeningCamera? = nil
    ) {
        self.snapshot = snapshot
        self.trainingManifestData = trainingManifestData
        self.geometryManifestDigest = geometryManifestDigest
        self.openingCamera = openingCamera
    }

    package static func == (lhs: ReceiptBoundProjectSnapshot, rhs: ReceiptBoundProjectSnapshot) -> Bool {
        snapshotsEqual(lhs.snapshot, rhs.snapshot)
            && lhs.trainingManifestData == rhs.trainingManifestData
            && lhs.geometryManifestDigest == rhs.geometryManifestDigest
    }
}

package struct ReceiptBoundSnapshotLoadOperations: @unchecked Sendable {
    package var geometryManifestSHA256: @Sendable (Data) -> String
    package var afterGeometryManifestValidation: @Sendable () throws -> Void

    package static func system() -> Self {
        Self(
            geometryManifestSHA256: { data in
                SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            },
            afterGeometryManifestValidation: {}
        )
    }
}

package struct ReceiptBoundCurrentPublishedResult: Sendable, Equatable {
    package let publishedResult: ValidatedPublishedResult
    package let snapshot: ProjectArtifactSnapshot
    package let liveProject: PublishedResultLiveProject
    package var openingCamera: PublishedOpeningCamera? = nil

    package var presentation: PublishedResultPresentation {
        publishedResult.receipt.presentation
    }

    package static func == (lhs: ReceiptBoundCurrentPublishedResult, rhs: ReceiptBoundCurrentPublishedResult) -> Bool {
        lhs.publishedResult == rhs.publishedResult
            && snapshotsEqual(lhs.snapshot, rhs.snapshot)
            && lhs.liveProject == rhs.liveProject
    }
}

package struct LegacyCurrentPublishedResult: Sendable, Equatable {
    package let outputURL: URL
    package let snapshot: ProjectArtifactSnapshot
    package let liveProject: PublishedResultLiveProject

    package static func == (lhs: LegacyCurrentPublishedResult, rhs: LegacyCurrentPublishedResult) -> Bool {
        lhs.outputURL == rhs.outputURL
            && snapshotsEqual(lhs.snapshot, rhs.snapshot)
            && lhs.liveProject == rhs.liveProject
    }
}

package enum CurrentPublishedResult: Sendable, Equatable {
    case receiptBound(ReceiptBoundCurrentPublishedResult)
    case legacy(LegacyCurrentPublishedResult)
}

package struct PreviousPublishedResult: Sendable, Equatable {
    package let publishedResult: ValidatedPublishedResult
    package let liveProject: PublishedResultLiveProject

    package var presentation: PublishedResultPresentation {
        publishedResult.receipt.presentation
    }
}

package enum PublishedResultResolverUnavailability: Sendable, Equatable {
    case noPublishedResult
    case invalidPublishedResult
    case publicationConflict
    case projectMismatch
    case bindingMismatch
    case latestAttemptNotViewable
    case currentProjectInvalid
    case projectChanged
}

package enum ResolvedPublishedResult: Sendable, Equatable {
    case current(CurrentPublishedResult)
    case previous(PreviousPublishedResult)
    case unavailable(PublishedResultResolverUnavailability)
}

package enum PublishedResultPreservationError: Error, Equatable {
    case currentResultUnavailable
}

package struct PublishedLegacyResultIdentity: Sendable, Equatable {
    package let outputDirectory: PublishedResolverFileIdentity
    package let outputPly: PublishedResolverFileIdentity

    fileprivate func namesSameLegacyCandidate(as other: PublishedLegacyResultIdentity) -> Bool {
        outputDirectory == other.outputDirectory && outputPly == other.outputPly
    }
}

package struct PublishedResolverFileIdentity: Sendable, Equatable {
    package let device: UInt64
    package let inode: UInt64
    package let size: Int64
    package let owner: UInt32
    package let mode: UInt32
    package let linkCount: UInt64
    package let modifiedSeconds: Int64
    package let modifiedNanoseconds: Int64
    package let changedSeconds: Int64
    package let changedNanoseconds: Int64

    init(_ status: stat) {
        device = UInt64(bitPattern: Int64(status.st_dev))
        inode = UInt64(status.st_ino)
        size = Int64(status.st_size)
        owner = UInt32(status.st_uid)
        mode = UInt32(status.st_mode)
        linkCount = UInt64(status.st_nlink)
        modifiedSeconds = Int64(status.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(status.st_mtimespec.tv_nsec)
        changedSeconds = Int64(status.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(status.st_ctimespec.tv_nsec)
    }
}

package enum PublishedResultFallbackState: Sendable, Equatable {
    case absent
    case legacy(PublishedLegacyResultIdentity)
    case blocked
    case conflict
}

extension ProjectArtifactSnapshotStore {
    package static func loadReceiptBoundFull(
        projectURL: URL,
        outputEvidence: ValidatedPlyArtifactEvidence,
        operations: ReceiptBoundSnapshotLoadOperations = .system()
    ) throws -> ReceiptBoundProjectSnapshot {
        try PublishedResultResolver.loadReceiptBoundSnapshot(
            projectURL: projectURL,
            outputEvidence: outputEvidence,
            operations: operations
        )
    }
}

package struct PublishedResultResolverOperations: @unchecked Sendable {
    package var pairOperations: PublishedResultPairOperations
    package var authorizePair: (
        ProjectPaths,
        PublishedResultPairOperations,
        @escaping @Sendable () -> Bool,
        (ValidatedPublishedResult) throws -> ResolvedPublishedResult
    ) throws -> ResolvedPublishedResult?
    package var loadMetadata: (URL) throws -> ProjectMetadata
    fileprivate var snapshotLoader: SnapshotLoader
    package var loadReceiptBoundSnapshot: (URL, ValidatedPlyArtifactEvidence) throws -> ReceiptBoundProjectSnapshot {
        get {
            switch snapshotLoader {
            case .default:
                return { try ProjectArtifactSnapshotStore.loadReceiptBoundFull(projectURL: $0, outputEvidence: $1) }
            case .custom(let loader):
                return loader
            }
        }
        set { snapshotLoader = .custom(newValue) }
    }
    package var loadLegacySnapshot: (URL) throws -> ProjectArtifactSnapshot
    package var inspectFallbackState: (ProjectPaths) throws -> PublishedResultFallbackState

    fileprivate enum SnapshotLoader {
        case `default`
        case custom((URL, ValidatedPlyArtifactEvidence) throws -> ReceiptBoundProjectSnapshot)
    }

    package init(
        pairOperations: PublishedResultPairOperations,
        authorizePair: @escaping (
            ProjectPaths,
            PublishedResultPairOperations,
            @escaping @Sendable () -> Bool,
            (ValidatedPublishedResult) throws -> ResolvedPublishedResult
        ) throws -> ResolvedPublishedResult?,
        loadMetadata: @escaping (URL) throws -> ProjectMetadata,
        loadReceiptBoundSnapshot: @escaping (URL, ValidatedPlyArtifactEvidence) throws -> ReceiptBoundProjectSnapshot,
        loadLegacySnapshot: @escaping (URL) throws -> ProjectArtifactSnapshot,
        inspectFallbackState: @escaping (ProjectPaths) throws -> PublishedResultFallbackState
    ) {
        self.pairOperations = pairOperations
        self.authorizePair = authorizePair
        self.loadMetadata = loadMetadata
        self.snapshotLoader = .custom(loadReceiptBoundSnapshot)
        self.loadLegacySnapshot = loadLegacySnapshot
        self.inspectFallbackState = inspectFallbackState
    }

    private init(
        pairOperations: PublishedResultPairOperations,
        authorizePair: @escaping (
            ProjectPaths,
            PublishedResultPairOperations,
            @escaping @Sendable () -> Bool,
            (ValidatedPublishedResult) throws -> ResolvedPublishedResult
        ) throws -> ResolvedPublishedResult?,
        loadMetadata: @escaping (URL) throws -> ProjectMetadata,
        snapshotLoader: SnapshotLoader,
        loadLegacySnapshot: @escaping (URL) throws -> ProjectArtifactSnapshot,
        inspectFallbackState: @escaping (ProjectPaths) throws -> PublishedResultFallbackState
    ) {
        self.pairOperations = pairOperations
        self.authorizePair = authorizePair
        self.loadMetadata = loadMetadata
        self.snapshotLoader = snapshotLoader
        self.loadLegacySnapshot = loadLegacySnapshot
        self.inspectFallbackState = inspectFallbackState
    }

    package static func system() -> Self {
        Self(
            pairOperations: .system(),
            authorizePair: { paths, pairOperations, shouldCancel, evaluate in
                var decision: ResolvedPublishedResult?
                let result = try PublishedResultPairStore.commitResolvedResultIf(
                    projectPaths: paths,
                    operations: pairOperations,
                    shouldCancel: shouldCancel,
                    matches: { pair in
                        decision = try evaluate(pair)
                        return true
                    },
                    afterCommit: { _ in }
                )
                guard result != nil else { return nil }
                guard let decision else {
                    throw PublishedResultResolverSemanticFailure()
                }
                return decision
            },
            loadMetadata: { try ProjectMetadataStore.load(from: $0) },
            snapshotLoader: .default,
            loadLegacySnapshot: {
                try ProjectArtifactSnapshotStore.load(projectURL: $0, validationDepth: .full)
            },
            inspectFallbackState: {
                try PublishedResultResolver.inspectFallbackState(paths: $0)
            }
        )
    }
}

package enum PublishedResultResolver {
    private static let maximumStabilityAttempts = 3
    private static let maximumManifestBytes = 1_048_576

    package static func resolve(
        projectURL: URL,
        operations: PublishedResultResolverOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        allowLegacyCurrent: Bool = true
    ) throws -> ResolvedPublishedResult {
        if shouldCancel() { throw CancellationError() }
        let paths = ProjectPaths(root: projectURL)
        let initialFallback = try operations.inspectFallbackState(paths)
        do {
            if let result = try operations.authorizePair(
                paths,
                operations.pairOperations,
                shouldCancel,
                { try resolveStablePair($0, paths: paths, operations: operations) }
            ) {
                return result
            }
            return try resolveFallback(
                paths: paths,
                operations: operations,
                initialFallback: initialFallback,
                allowLegacy: false
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch is PublishedResultResolverSemanticFailure {
            return .unavailable(.currentProjectInvalid)
        } catch let error as PublishedResultPairError {
            switch error {
            case .publicationConflict:
                return try resolveFallback(
                    paths: paths,
                    operations: operations,
                    initialFallback: initialFallback,
                    allowLegacy: allowLegacyCurrent
                )
            case .unsafeOutput, .invalidSource:
                return .unavailable(.invalidPublishedResult)
            case .persistence:
                throw error
            }
        }
    }

    package static func hasQuickPreviousResultHint(projectURL: URL, metadata: ProjectMetadata) -> Bool {
        quickPreviousResultHint(projectURL: projectURL, metadata: metadata).hint
    }

    // isSettled is false when the receipt or output could not be read, as opposed to being absent or invalid
    package static func quickPreviousResultHint(projectURL: URL, metadata: ProjectMetadata) -> (hint: Bool, isSettled: Bool) {
        guard latestAttemptKind(metadata) == .previous else { return (false, true) }
        let paths = ProjectPaths(root: projectURL)
        let receipt: PublishedSplatReceipt
        do {
            receipt = try PublishedSplatReceiptStore.load(projectPaths: paths)
        } catch let error as PublishedSplatReceiptStoreError {
            switch error {
            case .missing, .tooLarge, .malformed, .unsupportedSchemaVersion, .invalidReceipt, .unsafePath, .unsafeFile:
                return (false, true)
            case .unreadableFile, .unstableFile:
                return (false, false)
            }
        } catch {
            return (false, false)
        }
        guard receipt.projectID == metadata.id,
              receipt.outputPath == PublishedSplatReceipt.canonicalOutputPath,
              receipt.outputEvidence.byteCount <= UInt64(Int64.max) else {
            return (false, true)
        }
        var st = stat()
        guard Darwin.lstat(paths.outputSplatURL.path, &st) == 0 else {
            return (false, errno == ENOENT || errno == ENOTDIR)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              st.st_nlink == 1,
              st.st_size == off_t(receipt.outputEvidence.byteCount) else {
            return (false, true)
        }
        return (true, true)
    }

    package static func preserveCurrentResultForRetraining(
        projectURL: URL,
        publicationID: UUID = UUID(),
        publishedAt: Date = Date(),
        pairOperations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws -> ValidatedPublishedResult {
        if shouldCancel() { throw CancellationError() }
        var resolverOps = PublishedResultResolverOperations.system()
        resolverOps.pairOperations = pairOperations
        let initial = try resolve(
            projectURL: projectURL,
            operations: resolverOps,
            shouldCancel: shouldCancel,
            allowLegacyCurrent: false
        )
        switch initial {
        case .current(.receiptBound(let current)):
            return current.publishedResult
        case .previous(let previous):
            return previous.publishedResult
        case .unavailable, .current(.legacy):
            break
        }

        let paths = ProjectPaths(root: projectURL)
        var preparedSnapshot: ReceiptBoundProjectSnapshot?
        var preparedEvidence: ValidatedPlyArtifactEvidence?
        do {
            return try PublishedResultPairStore.backfillLegacyReceipt(
                projectPaths: paths,
                operations: pairOperations,
                shouldCancel: shouldCancel,
                makeReceipt: { evidence, recoveredReceipt in
                    let snapshot = try ProjectArtifactSnapshotStore.loadReceiptBoundFull(
                        projectURL: projectURL,
                        outputEvidence: evidence
                    )
                    guard let plan = snapshot.snapshot.metadata.resolvedRunPlan,
                          let geometry = snapshot.snapshot.geometryArtifact,
                          let training = snapshot.snapshot.trainingArtifact else {
                        throw PublishedResultPreservationError.currentResultUnavailable
                    }
                    preparedSnapshot = snapshot
                    preparedEvidence = evidence
                    let candidate = try PublishedSplatReceiptFactory.make(
                        metadata: snapshot.snapshot.metadata,
                        resolvedRunPlan: plan,
                        geometry: geometry,
                        geometryManifestDigest: snapshot.geometryManifestDigest,
                        reboundTraining: training,
                        reboundTrainingManifestData: snapshot.trainingManifestData,
                        outputEvidence: evidence,
                        projectPaths: paths,
                        publicationID: recoveredReceipt?.publicationID ?? publicationID,
                        publishedAt: recoveredReceipt?.publishedAt ?? publishedAt
                    )
                    guard recoveredReceipt == nil || recoveredReceipt == candidate else {
                        throw PublishedResultPairError.publicationConflict(
                            "the interrupted legacy receipt does not match the current project"
                        )
                    }
                    return candidate
                },
                beforeCommit: {
                    guard let preparedSnapshot, let preparedEvidence else {
                        throw PublishedResultPreservationError.currentResultUnavailable
                    }
                    let current = try ProjectArtifactSnapshotStore.loadReceiptBoundFull(
                        projectURL: projectURL,
                        outputEvidence: preparedEvidence
                    )
                    guard try metadataAuthorityData(current.snapshot.metadata)
                            == metadataAuthorityData(preparedSnapshot.snapshot.metadata),
                          current.snapshot.geometryArtifact == preparedSnapshot.snapshot.geometryArtifact,
                          current.snapshot.trainingArtifact == preparedSnapshot.snapshot.trainingArtifact,
                          current.trainingManifestData == preparedSnapshot.trainingManifestData,
                          current.geometryManifestDigest == preparedSnapshot.geometryManifestDigest else {
                        throw PublishedResultPreservationError.currentResultUnavailable
                    }
                }
            )
        } catch let error as PublishedResultPairError {
            switch error {
            case .unsafeOutput, .invalidSource:
                throw PublishedResultPreservationError.currentResultUnavailable
            case .persistence:
                throw error
            case .publicationConflict:
                break
            }
            switch try resolve(projectURL: projectURL, operations: resolverOps, shouldCancel: shouldCancel) {
            case .current(.receiptBound(let current)):
                return current.publishedResult
            case .previous(let previous):
                return previous.publishedResult
            case .current(.legacy), .unavailable:
                throw error
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch where isSemanticProjectStateError(error) {
            throw PublishedResultPreservationError.currentResultUnavailable
        }
    }
}

private extension PublishedResultResolver {
    enum LatestAttemptKind: Equatable {
        case current, previous, unavailable
    }

    static func resolveStablePair(
        _ pair: ValidatedPublishedResult,
        paths: ProjectPaths,
        operations: PublishedResultResolverOperations
    ) throws -> ResolvedPublishedResult {
        for _ in 0..<maximumStabilityAttempts {
            do {
                let before = try operations.loadMetadata(paths.metadataURL)
                let beforeAuthority = try metadataAuthorityData(before)
                let kind = latestAttemptKind(before)
                let receiptBoundSnapshot: ReceiptBoundProjectSnapshot? = switch kind {
                case .current:
                    switch operations.snapshotLoader {
                    case .default:
                        try loadReceiptBoundSnapshot(
                            projectURL: paths.root,
                            outputEvidence: pair.outputEvidence,
                            operations: .system(),
                            knownMetadata: before
                        )
                    case .custom(let loader):
                        try loader(paths.root, pair.outputEvidence)
                    }
                case .previous, .unavailable:
                    nil
                }

                let after = try operations.loadMetadata(paths.metadataURL)
                guard try metadataAuthorityData(after) == beforeAuthority else { continue }
                if let receiptBoundSnapshot,
                   try metadataAuthorityData(receiptBoundSnapshot.snapshot.metadata) != beforeAuthority {
                    continue
                }
                guard pair.receipt.projectID == after.id else {
                    return .unavailable(.projectMismatch)
                }

                let liveProject = PublishedResultLiveProject(metadata: after, original: pair)
                switch kind {
                case .current:
                    guard let receiptBoundSnapshot,
                          let geometry = receiptBoundSnapshot.snapshot.geometryArtifact,
                          let training = receiptBoundSnapshot.snapshot.trainingArtifact,
                          let plan = after.resolvedRunPlan else {
                        return .unavailable(.currentProjectInvalid)
                    }
                    let expected: PublishedSplatReceipt
                    do {
                        expected = try PublishedSplatReceiptFactory.makeAdoptionCandidate(
                            existing: pair.receipt,
                            metadata: after,
                            resolvedRunPlan: plan,
                            geometry: geometry,
                            geometryManifestDigest: receiptBoundSnapshot.geometryManifestDigest,
                            reboundTraining: training,
                            reboundTrainingManifestData: receiptBoundSnapshot.trainingManifestData,
                            outputEvidence: pair.outputEvidence,
                            projectPaths: paths
                        )
                    } catch is PublishedSplatReceiptFactoryError {
                        return .unavailable(.bindingMismatch)
                    }
                    guard PublishedSplatReceiptFactory.isBound(pair.receipt, to: expected) else {
                        return .unavailable(.bindingMismatch)
                    }
                    let stableSnapshot = ProjectArtifactSnapshot(
                        metadata: after,
                        geometryArtifact: geometry,
                        trainingArtifact: training
                    )
                    return .current(.receiptBound(ReceiptBoundCurrentPublishedResult(
                        publishedResult: pair,
                        snapshot: stableSnapshot,
                        liveProject: liveProject,
                        openingCamera: receiptBoundSnapshot.openingCamera
                    )))
                case .previous:
                    return .previous(PreviousPublishedResult(publishedResult: pair, liveProject: liveProject))
                case .unavailable:
                    return .unavailable(.latestAttemptNotViewable)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where isSemanticProjectStateError(error) {
                return .unavailable(.currentProjectInvalid)
            }
        }
        return .unavailable(.projectChanged)
    }

    static func resolveFallback(
        paths: ProjectPaths,
        operations: PublishedResultResolverOperations,
        initialFallback: PublishedResultFallbackState?,
        allowLegacy: Bool
    ) throws -> ResolvedPublishedResult {
        let fallback = try operations.inspectFallbackState(paths)
        switch fallback {
        case .absent:
            return .unavailable(.noPublishedResult)
        case .blocked:
            return .unavailable(.invalidPublishedResult)
        case .conflict:
            return .unavailable(.publicationConflict)
        case .legacy(let identity):
            guard allowLegacy,
                  case .legacy(let initialIdentity) = initialFallback,
                  initialIdentity.namesSameLegacyCandidate(as: identity) else {
                return .unavailable(.invalidPublishedResult)
            }
            return try resolveStableLegacy(identity: identity, paths: paths, operations: operations)
        }
    }

    static func resolveStableLegacy(
        identity: PublishedLegacyResultIdentity,
        paths: ProjectPaths,
        operations: PublishedResultResolverOperations
    ) throws -> ResolvedPublishedResult {
        for _ in 0..<maximumStabilityAttempts {
            let beforeState: PublishedResultFallbackState
            do {
                beforeState = try operations.inspectFallbackState(paths)
            } catch is CancellationError {
                throw CancellationError()
            } catch where isSemanticProjectStateError(error) {
                return .unavailable(.invalidPublishedResult)
            }
            guard beforeState == .legacy(identity) else {
                return .unavailable(.projectChanged)
            }

            let before: ProjectMetadata
            let beforeAuthority: Data
            do {
                before = try operations.loadMetadata(paths.metadataURL)
                beforeAuthority = try metadataAuthorityData(before)
            } catch is CancellationError {
                throw CancellationError()
            } catch where isSemanticProjectStateError(error) {
                return .unavailable(.currentProjectInvalid)
            }
            guard latestAttemptKind(before) == .current else {
                let after = try operations.loadMetadata(paths.metadataURL)
                if (try? metadataAuthorityData(after)) == beforeAuthority {
                    return .unavailable(.latestAttemptNotViewable)
                }
                continue
            }

            let snapshot: ProjectArtifactSnapshot
            do {
                snapshot = try operations.loadLegacySnapshot(paths.root)
            } catch is CancellationError {
                throw CancellationError()
            } catch where isSemanticProjectStateError(error) {
                return .unavailable(.currentProjectInvalid)
            }
            let after = try operations.loadMetadata(paths.metadataURL)
            let afterState = try operations.inspectFallbackState(paths)
            guard afterState == .legacy(identity) else {
                return .unavailable(.projectChanged)
            }
            guard (try? metadataAuthorityData(after)) == beforeAuthority,
                  (try? metadataAuthorityData(snapshot.metadata)) == beforeAuthority else {
                continue
            }
            guard latestAttemptKind(after) == .current,
                  snapshot.trainingArtifact?.completionStatus == .completed,
                  snapshot.trainingArtifact?.outputPath == PublishedSplatReceipt.canonicalOutputPath else {
                return .unavailable(.currentProjectInvalid)
            }
            let stableSnapshot = ProjectArtifactSnapshot(
                metadata: after,
                geometryArtifact: snapshot.geometryArtifact,
                trainingArtifact: snapshot.trainingArtifact
            )
            return .current(.legacy(LegacyCurrentPublishedResult(
                outputURL: paths.outputSplatURL,
                snapshot: stableSnapshot,
                liveProject: PublishedResultLiveProject(metadata: after)
            )))
        }
        return .unavailable(.projectChanged)
    }

    static func latestAttemptKind(_ metadata: ProjectMetadata) -> LatestAttemptKind {
        switch metadata.lifecycleState {
        case .completed:
            return .current
        case .failed, .running:
            return .previous
        case .interrupted(_, let checkpoint, let pendingPublicationID):
            return (checkpoint != nil || pendingPublicationID != nil) ? .previous : .unavailable
        case .idle:
            return .unavailable
        }
    }

    static func metadataAuthorityData(_ metadata: ProjectMetadata) throws -> Data {
        var authority = metadata
        authority.title = ""
        authority.notes = nil
        authority.viewerPreferences = ViewerPreferences()
        authority.createToViewerReadySeconds = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(authority)
    }

    static func loadReceiptBoundSnapshot(
        projectURL: URL,
        outputEvidence: ValidatedPlyArtifactEvidence,
        operations: ReceiptBoundSnapshotLoadOperations,
        knownMetadata: ProjectMetadata? = nil
    ) throws -> ReceiptBoundProjectSnapshot {
        let paths = ProjectPaths(root: projectURL)
        let initialMetadata = try knownMetadata ?? ProjectMetadataStore.load(from: paths.metadataURL)
        let geometryData = try BoundedFileReader.readRegularFile(
            at: paths.geometryManifestURL,
            maximumBytes: GeometryArtifactStore.maximumManifestBytes
        )
        let geometryEnvelope = try JSONDecoder().decode(
            PublishedResolverGeometrySchemaVersionEnvelope.self,
            from: geometryData
        )
        guard geometryEnvelope.schemaVersion == GeometryArtifact.currentSchemaVersion else {
            throw GeometryArtifactStore.Error.invalidSchema(geometryEnvelope.schemaVersion)
        }
        let fullGeometry = try JSONDecoder().decode(GeometryArtifact.self, from: geometryData)
        let geometryAnalysis = try GeometryArtifactStore.validate(
            fullGeometry,
            projectPaths: paths,
            input: initialMetadata.input
        )
        guard let plan = initialMetadata.resolvedRunPlan else {
            throw ProjectArtifactSnapshotError.artifactWithoutResolvedPlan
        }
        do {
            try GeometryArtifactStore.requireRunPlanBinding(fullGeometry, plan: plan)
        } catch {
            throw ProjectArtifactSnapshotError.geometryPlanMismatch
        }
        try operations.afterGeometryManifestValidation()

        try TrainingArtifactStore.validateManifestLocation(
            paths.trainingManifestURL,
            projectPaths: paths
        )
        let trainingData = try BoundedFileReader.readRegularFile(
            at: paths.trainingManifestURL,
            maximumBytes: maximumManifestBytes
        )
        let training = try TrainingArtifactStore.decodeAndValidateManifest(
            trainingData,
            projectPaths: paths
        )
        try TrainingArtifactStore.validateCompletedOutput(training, evidence: outputEvidence)
        guard training.detailProfile == initialMetadata.requestedRunOptions.detailProfile,
              training.matchesResolvedTrainingPlan(plan, metadata: initialMetadata) else {
            throw ProjectArtifactSnapshotError.trainingPlanMismatch
        }
        guard training.datasetDerivation.sourceSelectedFramesDigest == fullGeometry.selectedFramesDigest,
              training.datasetDerivation.registeredImageNames == geometryAnalysis.residuals.registeredImageNames else {
            throw ProjectArtifactSnapshotError.trainingGeometryMismatch
        }
        guard initialMetadata.isCompleted,
              training.completionStatus == .completed,
              training.outputPath == PublishedSplatReceipt.canonicalOutputPath else {
            throw ProjectArtifactSnapshotError.invalidFinishedTraining
        }
        let canonicalManifestData = try TrainingArtifactStore.encodedManifestData(training, projectPaths: paths)
        guard trainingData == canonicalManifestData else {
            throw ProjectArtifactSnapshotError.invalidFinishedTraining
        }
        let finalMetadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        guard try metadataAuthorityData(finalMetadata) == metadataAuthorityData(initialMetadata) else {
            throw ProjectArtifactSnapshotError.invalidFinishedTraining
        }
        let geometryManifestDigest = operations.geometryManifestSHA256(geometryData)
        guard geometryManifestDigest == training.datasetDerivation.sourceGeometryManifestSHA256 else {
            throw ProjectArtifactSnapshotError.trainingGeometryMismatch
        }
        return ReceiptBoundProjectSnapshot(
            snapshot: ProjectArtifactSnapshot(
                metadata: finalMetadata,
                geometryArtifact: fullGeometry,
                trainingArtifact: training
            ),
            trainingManifestData: canonicalManifestData,
            geometryManifestDigest: geometryManifestDigest,
            openingCamera: openingCamera(geometry: fullGeometry, analysis: geometryAnalysis, plan: plan)
        )
    }

    static func openingCamera(
        geometry: GeometryArtifact,
        analysis: GeometryConditioningAnalysis,
        plan: ResolvedRunPlan
    ) -> PublishedOpeningCamera? {
        let orderedInput: Bool = switch plan.pairingPolicy {
        case .unorderedRetrieval, .segmentedMixed: false
        case .orderedContinuous, .orderedOrbit, .orderedWalkthrough, .orderedLargeArea: true
        }
        guard let camera = CanonicalOrientationEstimator.selectOpeningCamera(
            cameras: analysis.residuals.cameraSamples,
            orderedImageNames: geometry.orderedImageNames,
            orderedInput: orderedInput
        ), let verticalFOV = camera.verticalFOVRadians,
           verticalFOV.isFinite, verticalFOV > 0, verticalFOV < .pi else { return nil }
        let q = geometry.canonicalOrientation.sourceToCanonicalQuaternionWXYZ
            ?? CanonicalQuaternionWXYZ(w: 1, x: 0, y: 0, z: 0)
        let rotation = simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w)
        func canonical(_ vector: OrientationVector3) -> SIMD3<Float> {
            let rotated = rotation.act(SIMD3<Double>(vector.x, vector.y, vector.z))
            return SIMD3<Float>(Float(rotated.x), Float(rotated.y), Float(rotated.z))
        }
        let eye = canonical(camera.centerInWorld)
        let forward = canonical(camera.forwardInWorld)
        let up = canonical(camera.imageUpInWorld)
        guard [eye, forward, up].allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else {
            return nil
        }
        return PublishedOpeningCamera(eye: eye, forward: forward, up: up, verticalFOVRadians: Float(verticalFOV))
    }

    static func inspectFallbackState(paths: ProjectPaths) throws -> PublishedResultFallbackState {
        var outputSt = stat()
        if Darwin.lstat(paths.outputURL.path, &outputSt) != 0 {
            return errno == ENOENT ? .absent : .blocked
        }
        guard (outputSt.st_mode & S_IFMT) == S_IFDIR,
              outputSt.st_uid == getuid(),
              (outputSt.st_mode & 0o022) == 0 else {
            return .blocked
        }
        var receiptSt = stat()
        if Darwin.lstat(paths.outputSplatReceiptURL.path, &receiptSt) == 0 || errno != ENOENT {
            return .blocked
        }
        var plySt = stat()
        if Darwin.lstat(paths.outputSplatURL.path, &plySt) != 0 {
            return errno == ENOENT ? .absent : .blocked
        }
        guard (plySt.st_mode & S_IFMT) == S_IFREG,
              plySt.st_uid == getuid(),
              plySt.st_nlink == 1,
              plySt.st_size > 0 else {
            return .blocked
        }
        return .legacy(PublishedLegacyResultIdentity(
            outputDirectory: PublishedResolverFileIdentity(outputSt),
            outputPly: PublishedResolverFileIdentity(plySt)
        ))
    }
}

private struct PublishedResultResolverSemanticFailure: Error {}

private struct PublishedResolverGeometrySchemaVersionEnvelope: Decodable {
    let schemaVersion: Int
}

private func isSemanticProjectStateError(_ error: Error) -> Bool {
    if error is PublishedResultResolverSemanticFailure
        || error is ProjectMetadataStore.LoadError
        || error is ProjectMetadataStore.SaveError
        || error is ProjectArtifactSnapshotError
        || error is ProjectArtifactError
        || error is ProjectPathError
        || error is GeometryArtifactStore.Error
        || error is TrainingArtifactStoreError
        || error is PublishedSplatReceiptFactoryError
        || error is DecodingError
        || error is EncodingError {
        return true
    }
    if BoundedFileReader.isMissingFileError(error) { return true }
    if let cocoaError = error as? CocoaError {
        return cocoaError.code == .fileReadNoSuchFile || cocoaError.code == .fileNoSuchFile
    }
    return false
}

private func snapshotsEqual(_ lhs: ProjectArtifactSnapshot, _ rhs: ProjectArtifactSnapshot) -> Bool {
    encodedMetadata(lhs.metadata) == encodedMetadata(rhs.metadata)
        && lhs.geometryArtifact == rhs.geometryArtifact
        && lhs.trainingArtifact == rhs.trainingArtifact
}

private func encodedMetadata(_ metadata: ProjectMetadata) -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try? encoder.encode(metadata)
}
