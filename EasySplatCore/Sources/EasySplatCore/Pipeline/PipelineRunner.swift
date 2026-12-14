import Darwin
import Dispatch
import Foundation

package enum ProjectRunLeaseBorrowError: Error, Equatable {
    case alreadyClaimed
    case released
}

package final class ProjectRunLeaseOwner: @unchecked Sendable {
    private enum State {
        case idle(ProjectRunLease, wasClaimed: Bool)
        case borrowed(ProjectRunLease, releaseRequested: Bool)
        case operating(ProjectRunLease, count: Int, releaseRequested: Bool, wasClaimed: Bool)
        case released
    }

    private let lock = NSLock()
    private var state: State

    private init(lease: ProjectRunLease) { self.state = .idle(lease, wasClaimed: false) }
    deinit { discard() }

    package static func acquire(projectURL: URL) throws -> ProjectRunLeaseOwner {
        ProjectRunLeaseOwner(lease: try ProjectRunLease.acquire(projectURL: projectURL))
    }

    package static func acquire(projectURL: URL, registryURL: URL) throws -> ProjectRunLeaseOwner {
        ProjectRunLeaseOwner(lease: try ProjectRunLease.acquire(projectURL: projectURL, registryURL: registryURL))
    }

    fileprivate func claimBorrow(for projectURL: URL) throws -> ProjectRunLeaseBorrow {
        let ownedLease: ProjectRunLease = try lock.withLock {
            switch state {
            case .released, .borrowed(_, releaseRequested: true), .operating(_, _, releaseRequested: true, _):
                throw ProjectRunLeaseBorrowError.released
            case .idle(_, wasClaimed: true), .borrowed(_, releaseRequested: false), .operating(_, _, releaseRequested: false, _):
                throw ProjectRunLeaseBorrowError.alreadyClaimed
            case .idle(let lease, wasClaimed: false):
                state = .borrowed(lease, releaseRequested: false)
                return lease
            }
        }
        do {
            try ownedLease.withLockedProjectRootDescriptor { descriptor in
                var held = stat()
                var named = stat()
                guard Darwin.fstat(descriptor, &held) == 0, Darwin.lstat(projectURL.path, &named) == 0,
                      held.st_mode & S_IFMT == S_IFDIR, named.st_mode & S_IFMT == S_IFDIR,
                      held.st_dev == named.st_dev, held.st_ino == named.st_ino, held.st_uid == named.st_uid else {
                    throw ProjectRunLeaseError.unsafeProject
                }
            }
            return ProjectRunLeaseBorrow(owner: self, lease: ownedLease)
        } catch {
            endBorrow()
            throw error
        }
    }

    package func withLockedProjectRootDescriptor<Result>(_ operation: (Int32) throws -> Result) throws -> Result {
        let ownedLease = try beginDescriptorOperation()
        defer { endDescriptorOperation() }
        return try ownedLease.withLockedProjectRootDescriptor(operation)
    }

    package func withValidatedProjectRootDescriptor<Result>(_ operation: (Int32) throws -> Result) throws -> Result {
        let ownedLease = try beginDescriptorOperation()
        defer { endDescriptorOperation() }
        return try ownedLease.withValidatedProjectRootDescriptor(operation)
    }

    package func discard() {
        let ownedLease: ProjectRunLease? = lock.withLock {
            switch state {
            case .idle(let lease, _):
                state = .released
                return lease
            case .borrowed(let lease, _):
                state = .borrowed(lease, releaseRequested: true)
                return nil
            case .operating(let lease, let count, _, let wasClaimed):
                state = .operating(lease, count: count, releaseRequested: true, wasClaimed: wasClaimed)
                return nil
            case .released:
                return nil
            }
        }
        ownedLease?.release()
    }

    package func release() { discard() }

    fileprivate func endBorrow() {
        let ownedLease: ProjectRunLease? = lock.withLock {
            guard case .borrowed(let lease, let releaseRequested) = state else { return nil }
            if releaseRequested {
                state = .released
                return lease
            }
            state = .idle(lease, wasClaimed: true)
            return nil
        }
        ownedLease?.release()
    }

    private func beginDescriptorOperation() throws -> ProjectRunLease {
        try lock.withLock {
            switch state {
            case .released, .borrowed(_, releaseRequested: true), .operating(_, _, releaseRequested: true, _):
                throw ProjectRunLeaseBorrowError.released
            case .borrowed(_, releaseRequested: false):
                throw ProjectRunLeaseBorrowError.alreadyClaimed
            case .idle(let lease, let wasClaimed):
                state = .operating(lease, count: 1, releaseRequested: false, wasClaimed: wasClaimed)
                return lease
            case .operating(let lease, let count, false, let wasClaimed):
                state = .operating(lease, count: count + 1, releaseRequested: false, wasClaimed: wasClaimed)
                return lease
            }
        }
    }

    private func endDescriptorOperation() {
        let ownedLease: ProjectRunLease? = lock.withLock {
            guard case .operating(let lease, let count, let releaseRequested, let wasClaimed) = state else {
                preconditionFailure("descriptor operation count underflow")
            }
            if count > 1 {
                state = .operating(lease, count: count - 1, releaseRequested: releaseRequested, wasClaimed: wasClaimed)
                return nil
            }
            if releaseRequested {
                state = .released
                return lease
            }
            state = .idle(lease, wasClaimed: wasClaimed)
            return nil
        }
        ownedLease?.release()
    }
}

private final class ProjectRunLeaseBorrow {
    fileprivate let lease: ProjectRunLease
    private let owner: ProjectRunLeaseOwner
    private let lock = NSLock()
    private var ended = false

    fileprivate init(owner: ProjectRunLeaseOwner, lease: ProjectRunLease) {
        self.owner = owner
        self.lease = lease
    }

    deinit { end() }

    fileprivate func end() {
        let shouldEnd = lock.withLock { () -> Bool in
            guard !ended else { return false }
            ended = true
            return true
        }
        if shouldEnd { owner.endBorrow() }
    }
}

private enum PipelineRunLeaseHandle {
    case owned(ProjectRunLease)
    case borrowed(ProjectRunLeaseBorrow)

    var lease: ProjectRunLease {
        switch self {
        case .owned(let lease): lease
        case .borrowed(let borrow): borrow.lease
        }
    }

    func finish() {
        switch self {
        case .owned(let lease): lease.release()
        case .borrowed(let borrow): borrow.end()
        }
    }
}

public final class PipelineRunner: @unchecked Sendable {
    private struct DevelopmentStop: Error {}

    private struct PreparedCompletedPublication {
        let geometry: GeometryArtifact
        let training: TrainingArtifact
        let datasetDerivation: MsplatDatasetDerivationArtifact
    }

    public struct Tooling {
        public var colmap: ColmapRunner
        public var msplat: MsplatRunner
        public var da3Sfm: Da3SfmRunning
        public var trainingResourceObserver: any TrainingResourceObserving
        let checkCancellation: @Sendable () throws -> Void
        let colmapGPUSupport: (@Sendable (URL) -> Bool)?
        let validateVideoInputs: @Sendable (ProjectMetadata, ProjectPaths) throws -> Void
        let prepareRuntimeInputLease: @Sendable (ProjectMetadata, ProjectPaths, ResolvedPairingPolicy?) throws -> RuntimeInputSnapshotLease
        package var metadataWriter: PipelineMetadataWriter
        package var publishedResultPairOperations: PublishedResultPairOperations
        package var makePublicationID: @Sendable () -> UUID
        package var publicationDate: @Sendable () -> Date
        package var persistPreparedTrainingManifest: DescriptorBoundPreparedTrainingManifestPersistence
        package var completedTrainingOutputEvidence: @Sendable (URL) throws -> ValidatedPlyArtifactEvidence
        package var trainingFilesystemOperations: TrainingFilesystemOperations
        package var projectRunLeaseRegistryURL: @Sendable () throws -> URL
        package var projectRunLeaseDidAcquire: @Sendable () -> Void

        public init(
            colmap: ColmapRunner = ColmapRunner(),
            msplat: MsplatRunner = MsplatRunner(),
            da3Sfm: Da3SfmRunning = Da3SfmRunner(),
            trainingResourceObserver: any TrainingResourceObserving = LiveTrainingResourceObserver()
        ) {
            self.init(
                colmap: colmap, msplat: msplat, da3Sfm: da3Sfm,
                trainingResourceObserver: trainingResourceObserver,
                checkCancellation: { try Task.checkCancellation() }
            )
        }

        public init(runner: SubprocessRunning) {
            self.init(
                colmap: ColmapRunner(runner: runner),
                msplat: MsplatRunner(runner: runner),
                da3Sfm: Da3SfmRunner(runner: runner),
                trainingResourceObserver: LiveTrainingResourceObserver(),
                checkCancellation: { try Task.checkCancellation() }
            )
        }

        init(
            runner: SubprocessRunning,
            checkCancellation: @escaping @Sendable () throws -> Void = { try Task.checkCancellation() },
            colmapGPUSupport: (@Sendable (URL) -> Bool)? = nil,
            trainingResourceObserver: any TrainingResourceObserving = LiveTrainingResourceObserver(),
            validateVideoInputs: @escaping @Sendable (ProjectMetadata, ProjectPaths) throws -> Void = {
                try VideoInputReceiptValidator.validateFiles(metadata: $0, paths: $1)
            },
            prepareRuntimeInputLease: @escaping @Sendable (ProjectMetadata, ProjectPaths, ResolvedPairingPolicy?) throws -> RuntimeInputSnapshotLease = {
                try RuntimeInputSnapshotLease.prepare(metadata: $0, paths: $1, pairingPolicy: $2)
            },
            metadataWriter: @escaping PipelineMetadataWriter = { _, _, _, _ in },
            publishedResultPairOperations: PublishedResultPairOperations = .system(),
            makePublicationID: @escaping @Sendable () -> UUID = UUID.init,
            publicationDate: @escaping @Sendable () -> Date = Date.init,
            persistPreparedTrainingManifest: @escaping DescriptorBoundPreparedTrainingManifestPersistence = {
                data, artifact, evidence, expectedSourceIdentity, paths, projectRootDescriptor in
                try TrainingArtifactStore.persistPreparedManifest(
                    data, artifact: artifact, validatedOutputEvidence: evidence,
                    expectedSourceIdentity: expectedSourceIdentity, paths: paths,
                    projectRootDescriptor: projectRootDescriptor
                )
            },
            completedTrainingOutputEvidence: @escaping @Sendable (URL) throws -> ValidatedPlyArtifactEvidence = {
                try ProjectArtifactValidator.validatedPlyEvidence(at: $0)
            },
            trainingFilesystemOperations: TrainingFilesystemOperations = .live,
            projectRunLeaseRegistryURL: @escaping @Sendable () throws -> URL = ProjectRunLease.defaultRegistryURL,
            projectRunLeaseDidAcquire: @escaping @Sendable () -> Void = {}
        ) {
            self.init(
                colmap: ColmapRunner(runner: runner),
                msplat: MsplatRunner(runner: runner),
                da3Sfm: Da3SfmRunner(runner: runner),
                trainingResourceObserver: trainingResourceObserver,
                checkCancellation: checkCancellation,
                colmapGPUSupport: colmapGPUSupport,
                validateVideoInputs: validateVideoInputs,
                prepareRuntimeInputLease: prepareRuntimeInputLease,
                metadataWriter: metadataWriter,
                publishedResultPairOperations: publishedResultPairOperations,
                makePublicationID: makePublicationID,
                publicationDate: publicationDate,
                persistPreparedTrainingManifest: persistPreparedTrainingManifest,
                completedTrainingOutputEvidence: completedTrainingOutputEvidence,
                trainingFilesystemOperations: trainingFilesystemOperations,
                projectRunLeaseRegistryURL: projectRunLeaseRegistryURL,
                projectRunLeaseDidAcquire: projectRunLeaseDidAcquire
            )
        }

        private init(
            colmap: ColmapRunner,
            msplat: MsplatRunner,
            da3Sfm: Da3SfmRunning,
            trainingResourceObserver: any TrainingResourceObserving,
            checkCancellation: @escaping @Sendable () throws -> Void,
            colmapGPUSupport: (@Sendable (URL) -> Bool)? = nil,
            validateVideoInputs: @escaping @Sendable (ProjectMetadata, ProjectPaths) throws -> Void = {
                try VideoInputReceiptValidator.validateFiles(metadata: $0, paths: $1)
            },
            prepareRuntimeInputLease: @escaping @Sendable (ProjectMetadata, ProjectPaths, ResolvedPairingPolicy?) throws -> RuntimeInputSnapshotLease = {
                try RuntimeInputSnapshotLease.prepare(metadata: $0, paths: $1, pairingPolicy: $2)
            },
            metadataWriter: @escaping PipelineMetadataWriter = { _, _, _, _ in },
            publishedResultPairOperations: PublishedResultPairOperations = .system(),
            makePublicationID: @escaping @Sendable () -> UUID = UUID.init,
            publicationDate: @escaping @Sendable () -> Date = Date.init,
            persistPreparedTrainingManifest: @escaping DescriptorBoundPreparedTrainingManifestPersistence = {
                data, artifact, evidence, expectedSourceIdentity, paths, projectRootDescriptor in
                try TrainingArtifactStore.persistPreparedManifest(
                    data, artifact: artifact, validatedOutputEvidence: evidence,
                    expectedSourceIdentity: expectedSourceIdentity, paths: paths,
                    projectRootDescriptor: projectRootDescriptor
                )
            },
            completedTrainingOutputEvidence: @escaping @Sendable (URL) throws -> ValidatedPlyArtifactEvidence = {
                try ProjectArtifactValidator.validatedPlyEvidence(at: $0)
            },
            trainingFilesystemOperations: TrainingFilesystemOperations = .live,
            projectRunLeaseRegistryURL: @escaping @Sendable () throws -> URL = ProjectRunLease.defaultRegistryURL,
            projectRunLeaseDidAcquire: @escaping @Sendable () -> Void = {}
        ) {
            self.colmap = colmap
            self.msplat = msplat
            self.da3Sfm = da3Sfm
            self.trainingResourceObserver = trainingResourceObserver
            self.checkCancellation = checkCancellation
            self.colmapGPUSupport = colmapGPUSupport
            self.validateVideoInputs = validateVideoInputs
            self.prepareRuntimeInputLease = prepareRuntimeInputLease
            self.metadataWriter = metadataWriter
            self.publishedResultPairOperations = publishedResultPairOperations
            self.makePublicationID = makePublicationID
            self.publicationDate = publicationDate
            self.persistPreparedTrainingManifest = persistPreparedTrainingManifest
            self.completedTrainingOutputEvidence = completedTrainingOutputEvidence
            self.trainingFilesystemOperations = trainingFilesystemOperations
            self.projectRunLeaseRegistryURL = projectRunLeaseRegistryURL
            self.projectRunLeaseDidAcquire = projectRunLeaseDidAcquire
        }
    }

    public enum TrainingPreviewPolicy: String, Sendable, Equatable {
        case disabled, enabled
    }

    public enum RunIntent: String, Sendable, Equatable {
        case resume, retrain
    }

    package enum PlanChange: Sendable {
        case options(RequestedRunOptions)
        case trainingMemory(Int64)

        package func apply(to metadata: inout ProjectMetadata) {
            switch self {
            case .options(let options):
                metadata.requestedRunOptions = options
                metadata.trainingMemoryRecovery = nil
                metadata.trainingMemoryRetryBudgetBytes = nil
                metadata.trainingMemoryRetrySourceBudgetBytes = nil
            case .trainingMemory(let bytes):
                metadata.trainingMemoryRetryBudgetBytes = max(metadata.trainingMemoryRetryBudgetBytes ?? 0, bytes)
                metadata.trainingMemoryRetrySourceBudgetBytes = nil
            }
        }
    }

    public struct PipelineConfig: Sendable {
        public var toolchain: ToolchainPaths
        public var developmentOverrides: DevelopmentOverrides
        public var hardwareProfile: HardwareProfile?
        public var resolvedRunPlan: ResolvedRunPlan?
        public var prePipelineDurationSeconds: TimeInterval
        public var prePipelineStartedAt: Date?
        public var trainingPreviewPolicy: TrainingPreviewPolicy
        public var runIntent: RunIntent
        package var planChange: PlanChange?
        public var restartIncompatibleTraining: Bool
        package var borrowedProjectRunLeaseOwner: ProjectRunLeaseOwner?

        public init(
            toolchain: ToolchainPaths,
            developmentOverrides: DevelopmentOverrides = .none,
            hardwareProfile: HardwareProfile? = nil,
            resolvedRunPlan: ResolvedRunPlan? = nil,
            prePipelineDurationSeconds: TimeInterval = 0,
            prePipelineStartedAt: Date? = nil,
            trainingPreviewPolicy: TrainingPreviewPolicy = .disabled,
            runIntent: RunIntent = .resume,
            restartIncompatibleTraining: Bool = false
        ) {
            self.toolchain = toolchain
            self.developmentOverrides = developmentOverrides
            self.hardwareProfile = hardwareProfile
            self.resolvedRunPlan = resolvedRunPlan
            self.prePipelineDurationSeconds = prePipelineDurationSeconds
            self.prePipelineStartedAt = prePipelineStartedAt
            self.trainingPreviewPolicy = trainingPreviewPolicy
            self.runIntent = runIntent
            self.restartIncompatibleTraining = restartIncompatibleTraining
            self.borrowedProjectRunLeaseOwner = nil
        }

        package func withBorrowedProjectRunLease(_ owner: ProjectRunLeaseOwner) -> PipelineConfig {
            var copy = self
            copy.borrowedProjectRunLeaseOwner = owner
            return copy
        }
    }

    let projectURL: URL
    let config: PipelineConfig
    let tooling: Tooling
    let powerAssertion: PowerAssertionManaging

    public init(
        projectURL: URL,
        config: PipelineConfig,
        tooling: Tooling = Tooling(),
        powerAssertion: PowerAssertionManaging = SystemPowerAssertion()
    ) {
        self.projectURL = projectURL
        self.config = config
        self.tooling = tooling
        self.powerAssertion = powerAssertion
    }

    public func run(
        resumeFrom lastCompletedStage: PipelineStage? = nil,
        initialPublicationBinding: InitialProjectPublicationBinding? = nil,
        events: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        try await runPipeline(
            resumeFrom: lastCompletedStage,
            freshPublicationAttestation: nil,
            initialPublicationBinding: initialPublicationBinding,
            events: events
        )
    }

    public func run(
        resumeFrom lastCompletedStage: PipelineStage? = nil,
        freshPublicationAttestation: FreshProjectPublicationAttestation,
        events: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        try await runPipeline(
            resumeFrom: lastCompletedStage,
            freshPublicationAttestation: freshPublicationAttestation,
            initialPublicationBinding: nil,
            events: events
        )
    }

    private func runPipeline(
        resumeFrom lastCompletedStage: PipelineStage?,
        freshPublicationAttestation: FreshProjectPublicationAttestation?,
        initialPublicationBinding: InitialProjectPublicationBinding?,
        events: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        let runLeaseHandle: PipelineRunLeaseHandle
        do {
            try Task.checkCancellation()
            runLeaseHandle = try acquireProjectRunLease()
        } catch {
            freshPublicationAttestation?.discard()
            throw error
        }

        let runLease = runLeaseHandle.lease
        defer { freshPublicationAttestation?.discard(); runLeaseHandle.finish() }
        try freshPublicationAttestation?.projectRunLeaseDidAcquire()
        try runLease.revalidateProjectRoot()
        if let initialPublicationBinding {
            try validateInitialPublicationBinding(initialPublicationBinding, runLease: runLease)
        }

        let idleSleepAssertion = powerAssertion.beginPreventingIdleSleep(reason: "EasySplat is processing a project")
        defer { idleSleepAssertion.release() }

        let paths = ProjectPaths(root: projectURL)
        let stageTiming = StageTimingTracker(
            initialImportDurationSeconds: config.prePipelineDurationSeconds,
            importStartedAt: config.prePipelineStartedAt
        )

        // load project.json before wiping logs so failed projects keep their crash trail
        var metadata = try loadAuthenticatedStartupMetadata(
            paths: paths, runLease: runLease, freshPublicationAttestation: freshPublicationAttestation
        )
        var lastDurableMetadata = metadata
        let resumingSavedWork = config.runIntent == .resume && (metadata.state.stage != .importInput || metadata.checkpoint != nil)
        let hadRunStartMarkerBefore = metadata.lastRunStartedAt != nil
        try PhotoInputReceiptValidator.validateFiles(metadata: metadata, paths: paths)
        try DatasetPoseSeedReceiptValidator.validateMetadata(metadata)
        var authenticatedDatasetSeed: ColmapTextModel?
        if let datasetPoseSeed = metadata.datasetPoseSeed {
            try DatasetPoseSeedReceiptValidator.validateFiles(receipt: datasetPoseSeed, projectRoot: projectURL)
            let seedModel = try ColmapModelReader.readText(modelDirectory: paths.importSeedURL)
            try DatasetPoseSeedReceiptValidator.validateClosure(
                receipt: datasetPoseSeed, photoReceipts: metadata.photoInputReceipts ?? [], seedModel: seedModel
            )
            if datasetPoseSeed.route == .seedTriangulate { authenticatedDatasetSeed = seedModel }
        }

        // Keep the saved options and checkpoint together until the new plan is ready.
        // A memory increase alone can continue from the same training checkpoint.
        var preparingNewPlan = config.runIntent == .retrain
        if case .options = config.planChange { preparingNewPlan = true }
        config.planChange?.apply(to: &metadata)
        var currentStage: PipelineStage = .importInput
        var activeSession: RunSession?

        func emitTerminalFailure(stage: PipelineStage, userMessage: String, debugMessage: String, error: Error) throws {
            _ = stageTiming.finish(stage)
            if let timing = stageTiming.consumeRecord(stage) {
                var timings = lastDurableMetadata.stageTimings ?? []
                timings.removeAll { $0.stage == stage }
                timings.append(StageTimingRecord(stage: stage, startedAt: timing.startedAt, durationSeconds: timing.durationSeconds))
                lastDurableMetadata.stageTimings = timings
            }
            var terminalMetadata = lastDurableMetadata
            terminalMetadata.state = PipelineState(stage: stage, lastError: userMessage)
            terminalMetadata.checkpoint = nil
            terminalMetadata.lastRunStartedAt = nil
            terminalMetadata.lastFailureAt = Date()
            terminalMetadata.recordTrainingMemoryFailure(error)
            lastDurableMetadata = try persistBoundMetadata(
                terminalMetadata, paths: paths, runLease: runLease, operation: .terminalFailure, stage: stage,
                originalProcessingFailure: PipelinePresentedProcessingFailure(userMessage: userMessage, technicalMessage: debugMessage)
            )
            let event = PipelineEvent.pipelineFailed(stage: stage, userMessage: userMessage, debugMessage: debugMessage)
            if let logger = activeSession?.logger { logger.emit(event) } else { events(event) }
        }

        do {
            if metadata.resolvedRunPlan?.densificationPolicy != nil
                || config.resolvedRunPlan?.densificationPolicy != nil
                || MsplatCheckpointValidator.hasSavedSplitPolicy(in: paths) {
                throw MsplatRunPolicyMismatchError()
            }
            if config.runIntent == .resume,
               metadata.state.stage == .trainSplat, metadata.state.lastError != nil,
               metadata.needsTrainingMemoryApproval, let recovery = metadata.trainingMemoryRecovery {
                currentStage = .trainSplat
                throw MsplatRasterMemoryBudgetExceeded(
                    iteration: recovery.iteration, requiredBytes: recovery.requiredBytes, budgetBytes: recovery.failedBudgetBytes
                )
            }
            try runLease.revalidateProjectRoot()
            let detectedHardware = config.hardwareProfile ?? .detect()
            try RunPlanResolver.validate(
                requestedOptions: metadata.requestedRunOptions, input: metadata.input, hardware: detectedHardware
            )
            let previousPlan = metadata.resolvedRunPlan
            let hardwarePlan = RunPlanResolver.resolve(
                requestedOptions: metadata.requestedRunOptions, input: metadata.input, hardware: detectedHardware,
                developmentOverrides: config.developmentOverrides,
                trainingMemoryRetryBudgetBytes: metadata.trainingMemoryRetryBudgetBytes,
                datasetImport: RunPlanResolver.DatasetImportContext(project: metadata)
            )
            let resolvedRunPlan: ResolvedRunPlan = {
                var plan = config.resolvedRunPlan ?? hardwarePlan
                if plan.geometryBackend == .importedPoses, plan.datasetGeometryRoute == .seedTriangulate {
                    plan.cameraInitializationRecipe = .importedSeedPerImageV1
                }
                if !metadata.input.hasVideos {
                    plan.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks =
                        hardwarePlan.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks
                }
                return plan
            }()
            try resolvedRunPlan.validate()
            let planChangedBeyondMemory = previousPlan.map { !$0.matchesExceptTrainingMemoryBudget(resolvedRunPlan) } ?? false
            let videoAnalysisNeedsRefresh = try videoFrameAnalysisRequiresRefresh(metadata: metadata, currentPlan: resolvedRunPlan)

            let completedGeometryForResume: GeometryArtifact? = try resolveCompletedGeometryForResume(
                metadata: metadata, paths: paths, lastCompletedStage: lastCompletedStage,
                resolvedRunPlan: resolvedRunPlan, previousPlan: previousPlan,
                planChangedBeyondMemory: planChangedBeyondMemory,
                videoAnalysisNeedsRefresh: videoAnalysisNeedsRefresh
            )
            try Task.checkCancellation()
            if config.restartIncompatibleTraining, completedGeometryForResume == nil {
                currentStage = .trainSplat
                throw MsplatTrainerChangedError()
            }

            let pendingPartialChoice = metadata.geometryRecovery?.partialSceneChoice
            let retainedPartialScene: ValidatedPartialSceneRecovery?
            if let choice = pendingPartialChoice {
                currentStage = .sfmMapping
                guard config.runIntent == .resume, previousPlan == resolvedRunPlan, !videoAnalysisNeedsRefresh else {
                    throw GeometryRecoveryState.ValidationError.bindingMismatch
                }
                if FileManager.default.fileExists(atPath: paths.geometryManifestURL.path) {
                    let published = try GeometryArtifactStore.load(
                        from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input
                    )
                    guard published.mapping.partialSceneAcceptance?.choice == choice else {
                        throw GeometryRecoveryState.ValidationError.bindingMismatch
                    }
                    retainedPartialScene = nil
                } else {
                    retainedPartialScene = try PartialSceneRecovery.validate(choice: choice, projectURL: projectURL)
                }
            } else {
                retainedPartialScene = nil
            }

            let publishedPartialWorkerExecution: GeometryWorkerExecutionArtifact?
            do { publishedPartialWorkerExecution = try PartialSceneRecovery.publishedWorkerExecution(projectURL: projectURL) }
            catch { currentStage = .sfmMapping; throw error }
            if let published = publishedPartialWorkerExecution {
                currentStage = .sfmMapping
                guard !videoAnalysisNeedsRefresh,
                      published.resolvedBudget == resolvedRunPlan.geometryWorkerBudget,
                      RunPlanResolver.safeResumeStage(
                          .sfmMapping, input: metadata.input, previousPlan: previousPlan, currentPlan: resolvedRunPlan
                      ) == .sfmMapping else {
                    throw GeometryRecoveryState.ValidationError.bindingMismatch
                }
            }
            if retainedPartialScene != nil || (publishedPartialWorkerExecution != nil && metadata.state.lastError != nil) {
                metadata.state = PipelineState(stage: .sfmMapping, lastError: nil)
            }
            if videoAnalysisNeedsRefresh { stageTiming.start(.importInput) }

            let inputLease = try prepareStartupRuntimeInputLease(
                metadata: metadata, paths: paths, pairingPolicy: resolvedRunPlan.pairingPolicy,
                freshPublicationAttestation: freshPublicationAttestation
            )
            defer { inputLease.discard() }
            if freshPublicationAttestation != nil {
                try reconcilePipelineStartupArtifacts(paths: paths, runLease: runLease)
            }
            try runLease.revalidateProjectRoot()
            try paths.ensureDirectories()
            if preparingNewPlan || metadata.pendingPublicationID == nil {
                metadata.pendingPublicationID = tooling.makePublicationID()
            }
            metadata.lastRunStartedAt = Date()
            if preparingNewPlan {
                metadata.createToViewerReadySeconds = nil
            } else {
                lastDurableMetadata = try persistBoundMetadata(
                    metadata, paths: paths, runLease: runLease, operation: .runStart, stage: .importInput
                )
            }

            var effectiveLastCompletedStage = RunPlanResolver.safeResumeStage(
                preparingNewPlan && [.trainSplat, .exportSplat, .done].contains(lastCompletedStage) ? .sfmMapping : lastCompletedStage,
                input: metadata.input,
                previousPlan: planChangedBeyondMemory ? previousPlan : resolvedRunPlan,
                currentPlan: resolvedRunPlan
            )
            let invalidatedUnprovenBackendRecovery = metadata.geometryRecovery.map {
                !$0.isBound(to: resolvedRunPlan.geometryBackend)
            } ?? false
            if invalidatedUnprovenBackendRecovery, let completed = effectiveLastCompletedStage {
                let stages = PipelineStage.allCases
                if (stages.firstIndex(of: completed) ?? 0) > (stages.firstIndex(of: .selectFrames) ?? 0) {
                    effectiveLastCompletedStage = .selectFrames
                }
            }
            if videoAnalysisNeedsRefresh { effectiveLastCompletedStage = .importInput }
            if config.restartIncompatibleTraining { effectiveLastCompletedStage = .sfmMapping }
            if retainedPartialScene != nil {
                effectiveLastCompletedStage = .sfmMatching
            } else if publishedPartialWorkerExecution != nil {
                let stages = PipelineStage.allCases
                if effectiveLastCompletedStage.flatMap(stages.firstIndex(of:)) ?? -1 < (stages.firstIndex(of: .sfmMapping) ?? 0) {
                    effectiveLastCompletedStage = .sfmMapping
                }
            }

            try runLease.revalidateProjectRoot()
            let refreshedVideoAnalysis = try await refreshVideoFrameAnalysisIfNeeded(
                metadata: metadata, currentPlan: resolvedRunPlan, inputLease: inputLease, paths: paths
            )
            var publishedRefreshedVideo = false
            defer { if !publishedRefreshedVideo { refreshedVideoAnalysis?.creationLedger.rollback() } }
            guard !videoAnalysisNeedsRefresh || refreshedVideoAnalysis != nil else {
                throw RuntimeInputSnapshotError.invalidMetadata
            }
            if let refreshedVideoAnalysis {
                metadata.videoInputReceipts = refreshedVideoAnalysis.receipts
                var candidate = metadata
                candidate.resolvedRunPlan = resolvedRunPlan
                try VideoInputReceiptValidator.validateFiles(metadata: candidate, paths: paths)
            }

            let initialColmapClosure = try retainedPartialScene?.workerExecution.colmapRuntimeClosure
                ?? publishedPartialWorkerExecution?.colmapRuntimeClosure
                ?? completedGeometryForResume?.workerExecution.colmapRuntimeClosure
                ?? tooling.colmap.captureRuntimeClosure(colmapPath: config.toolchain.colmap)
            try runLease.revalidateProjectRoot()
            let workerExecutionRecorder = try GeometryWorkerExecutionRecorder(
                paths: paths,
                budget: resolvedRunPlan.geometryWorkerBudget,
                runtimeClosure: initialColmapClosure,
                resumeAfter: effectiveLastCompletedStage,
                inputHasVideos: metadata.input.hasVideos,
                resetForPlanChange: planChangedBeyondMemory || refreshedVideoAnalysis != nil || invalidatedUnprovenBackendRecovery
            )
            let recoveredWorkerExec = workerExecutionRecorder.maximumSafeResumeBoundary != nil
            if recoveredWorkerExec {
                if config.restartIncompatibleTraining { currentStage = .trainSplat; throw MsplatTrainerChangedError() }
                if retainedPartialScene != nil || publishedPartialWorkerExecution != nil {
                    throw GeometryRecoveryState.ValidationError.bindingMismatch
                }
            }
            if let maxSafe = workerExecutionRecorder.maximumSafeResumeBoundary,
               let completed = effectiveLastCompletedStage,
               let completedIdx = PipelineStage.allCases.firstIndex(of: completed),
               let safeIdx = PipelineStage.allCases.firstIndex(of: maxSafe),
               completedIdx > safeIdx {
                effectiveLastCompletedStage = maxSafe
            }

            let invalidatedMatchingForPlanChange = planChangedBeyondMemory && effectiveLastCompletedStage == .sfmFeatures
            let resetDownstream = preparingNewPlan || planChangedBeyondMemory || refreshedVideoAnalysis != nil
                || recoveredWorkerExec || invalidatedUnprovenBackendRecovery
            if resetDownstream {
                try Task.checkCancellation()
                try runLease.revalidateProjectRoot()
                lastDurableMetadata = try persistResolvedPlanChange(
                    resolvedRunPlan, completedBoundary: effectiveLastCompletedStage,
                    metadata: &metadata, paths: paths, runLease: runLease
                )
                preparingNewPlan = false
                refreshedVideoAnalysis?.creationLedger.commit()
                publishedRefreshedVideo = true
            } else if metadata.resolvedRunPlan != resolvedRunPlan {
                metadata.resolvedRunPlan = resolvedRunPlan
                lastDurableMetadata = try persistBoundMetadata(
                    metadata, paths: paths, runLease: runLease, operation: .runStart, stage: .importInput
                )
            }
            try runLease.revalidateProjectRoot()
            try workerExecutionRecorder.commitRecoveryBaseline()
            if resetDownstream {
                try runLease.revalidateProjectRoot()
                try removeArtifactsDownstream(of: effectiveLastCompletedStage, paths: paths)
                try paths.ensureDirectories()
            }
            if let refreshedVideoAnalysis {
                let referenced = Set(refreshedVideoAnalysis.receipts.map(\.analysisArtifactPath))
                for removal in refreshedVideoAnalysis.supersededArtifactRemovals {
                    guard let rel = try? paths.projectRelativePath(for: removal.url), !referenced.contains(rel) else { continue }
                    _ = try? VideoFrameAnalysisArtifactStore.removeExpectedRegularFile(removal)
                }
                _ = stageTiming.finish(.importInput)
                if let timing = stageTiming.consumeRecord(.importInput) {
                    var timings = metadata.stageTimings ?? []
                    timings.removeAll { $0.stage == .importInput }
                    timings.append(StageTimingRecord(stage: .importInput, startedAt: timing.startedAt, durationSeconds: timing.durationSeconds))
                    metadata.stageTimings = timings
                    lastDurableMetadata = try persistBoundMetadata(
                        metadata, paths: paths, runLease: runLease, operation: .stageCompletion, stage: .importInput
                    )
                }
            }

            try runLease.revalidateProjectRoot()

            var trainingManifestWarning: String?
            let trainingManifestExists = FileManager.default.fileExists(atPath: paths.trainingManifestURL.path)
                || ((try? FileManager.default.destinationOfSymbolicLink(atPath: paths.trainingManifestURL.path)) != nil)
            if trainingManifestExists {
                do { _ = try TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths) }
                catch { trainingManifestWarning = error.localizedDescription }
            }

            let preserveTerminalPairRecovery = (metadata.state.lastError != nil && metadata.state.stage == .sfmMatching)
                ? try hasBoundTerminalPairRecovery(paths: paths, resolvedRunPlan: resolvedRunPlan) : false
            if preserveTerminalPairRecovery { effectiveLastCompletedStage = .sfmFeatures }
            if metadata.state.lastError != nil, metadata.geometryRecovery != nil,
               !preserveTerminalPairRecovery, retainedPartialScene == nil, publishedPartialWorkerExecution == nil {
                metadata.geometryRecovery = nil
                lastDurableMetadata = try persistBoundMetadata(
                    metadata, paths: paths, runLease: runLease, operation: .runStart, stage: .sfmMapping
                )
            }
            let metadataForResumeValidation = metadata

            try runLease.revalidateProjectRoot()
            // A resumed run still needs the logs for the work it is reusing.
            switch effectiveLastCompletedStage {
            case nil, .importInput, .extractFrames, .selectFrames:
                for log in [paths.colmapLogURL, paths.da3LogURL, paths.msplatLogURL] {
                    _ = unlink(log.path)
                }
            default:
                if config.runIntent == .retrain || config.restartIncompatibleTraining {
                    _ = unlink(paths.msplatLogURL.path)
                }
            }
            tooling.colmap.setWorkerExecutionObserver { try workerExecutionRecorder.record($0) }
            defer { tooling.colmap.setWorkerExecutionObserver(nil) }

            let logger = PipelineLogger(eventsURL: paths.eventsLogURL, logURL: paths.pipelineLogURL, emit: events)
            let hasInterruptionEvidence = metadata.checkpoint != nil || hadRunStartMarkerBefore
            let wasInterrupted = metadata.state.lastError == nil && metadata.state.stage != .done && hasInterruptionEvidence

            if metadata.state.lastError != nil, retainedPartialScene == nil, publishedPartialWorkerExecution == nil,
               !config.restartIncompatibleTraining {
                try runLease.revalidateProjectRoot()
                try cleanForRetry(
                    failedStage: metadata.state.stage, paths: paths, preservingPairGraphRecovery: preserveTerminalPairRecovery
                )
                try paths.ensureDirectories()
            }

            let session = RunSession(
                runner: self, paths: paths, runLease: runLease, stageTiming: stageTiming, logger: logger,
                metadata: metadata, lastDurableMetadata: lastDurableMetadata,
                metadataForResumeValidation: metadataForResumeValidation,
                detectedHardware: detectedHardware, resolvedRunPlan: resolvedRunPlan,
                inputLease: inputLease, authenticatedDatasetSeed: authenticatedDatasetSeed,
                initialColmapRuntimeClosure: initialColmapClosure,
                workerExecutionRecorder: workerExecutionRecorder,
                effectiveLastCompletedStage: effectiveLastCompletedStage,
                wasInterrupted: wasInterrupted,
                retainedPartialScene: retainedPartialScene,
                publishedPartialWorkerExecution: publishedPartialWorkerExecution,
                pendingPartialSceneChoice: pendingPartialChoice,
                trainingManifestWarning: trainingManifestWarning,
                invalidatedMatchingForPlanChange: invalidatedMatchingForPlanChange
            )
            activeSession = session
            defer {
                currentStage = session.currentStage
                lastDurableMetadata = session.lastDurableMetadata
            }
            try await session.execute()
        } catch is DevelopmentStop {
            return
        } catch is CancellationError {
            throw CancellationError()
        } catch where error is MsplatTrainerChangedError || error is MsplatRunPolicyMismatchError {
            let msg = failureMessages(for: error, stage: .trainSplat)
            events(.pipelineFailed(stage: .trainSplat, userMessage: msg.userMessage, debugMessage: msg.debugMessage))
            throw error
        } catch {
            let metaErr = error as? PipelineMetadataPersistenceFailure
            if activeSession?.didEmitFailure == true || metaErr?.terminalFailureWasPersisted == true { throw error }
            if let metaErr, metaErr.operation == .terminalFailure { throw metaErr }
            let failureStage = metaErr?.stage ?? activeSession?.currentStage ?? currentStage
            let msg = metaErr?.originalProcessingFailure.map { ($0.userMessage, $0.technicalMessage) }
                ?? failureMessages(for: error, stage: failureStage)
            // A transient input failure before resume must not turn the next
            // retry into a fresh import that discards a training checkpoint.
            if preparingNewPlan || (resumingSavedWork && failureStage == .importInput && error is RuntimeInputSnapshotError) {
                events(.pipelineFailed(stage: failureStage, userMessage: msg.0, debugMessage: msg.1))
                throw error
            }
            try emitTerminalFailure(stage: failureStage, userMessage: msg.0, debugMessage: msg.1, error: error)
            if let metaErr { throw metaErr.recordingPersistedTerminalFailure() }
            throw error
        }
    }

    private func resolveCompletedGeometryForResume(
        metadata: ProjectMetadata,
        paths: ProjectPaths,
        lastCompletedStage: PipelineStage?,
        resolvedRunPlan: ResolvedRunPlan,
        previousPlan: ResolvedRunPlan?,
        planChangedBeyondMemory: Bool,
        videoAnalysisNeedsRefresh: Bool
    ) throws -> GeometryArtifact? {
        guard config.runIntent == .resume, previousPlan != nil, !planChangedBeyondMemory, !videoAnalysisNeedsRefresh,
              let training = try? TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths),
              let geometry = try? GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input),
              (try? GeometryArtifactStore.requireRunPlanBinding(geometry, plan: resolvedRunPlan)) != nil else {
            return nil
        }
        // During training, state records the last completed stage (the camera solve).
        // A new COLMAP build must not invalidate that solve before we check the trainer.
        let interrupted = metadata.state.stage == .sfmMapping && lastCompletedStage == .sfmMapping
            && metadata.checkpoint?.stage == .trainSplat
        switch training.completionStatus {
        case .checkpointed:
            guard interrupted || config.restartIncompatibleTraining || metadata.state.stage == .trainSplat else { return nil }
        case .completed:
            guard !config.restartIncompatibleTraining,
                  interrupted || ([.trainSplat, .exportSplat, .done].contains(metadata.state.stage)
                    && [.trainSplat, .exportSplat, .done].contains(lastCompletedStage)),
                  training.matchesResolvedTrainingPlan(resolvedRunPlan, metadata: metadata) else { return nil }
        }
        let digest = try GeometryArtifactStore.manifestDigest(matching: geometry, at: paths.geometryManifestURL)
        return training.datasetDerivation.sourceGeometryManifestSHA256 == digest ? geometry : nil
    }

    private final class RunSession: @unchecked Sendable {
        let runner: PipelineRunner
        let paths: ProjectPaths
        let runLease: ProjectRunLease
        let stageTiming: StageTimingTracker
        let logger: PipelineLogger
        var metadata: ProjectMetadata
        var lastDurableMetadata: ProjectMetadata
        let metadataForResumeValidation: ProjectMetadata
        let detectedHardware: HardwareProfile
        let resolvedRunPlan: ResolvedRunPlan
        let inputLease: RuntimeInputSnapshotLease
        let authenticatedDatasetSeed: ColmapTextModel?
        let initialColmapRuntimeClosure: ColmapRuntimeClosureEvidence
        let workerExecutionRecorder: GeometryWorkerExecutionRecorder
        let effectiveLastCompletedStage: PipelineStage?
        let wasInterrupted: Bool
        let retainedPartialScene: ValidatedPartialSceneRecovery?
        let publishedPartialWorkerExecution: GeometryWorkerExecutionArtifact?
        let pendingPartialSceneChoice: PartialSceneRecoveryChoice?
        let trainingManifestWarning: String?
        let invalidatedMatchingForPlanChange: Bool

        var currentStage: PipelineStage = .importInput
        var runtimeInputReceiptDigest: String?
        var reranStageBeforeTraining = false
        var didWarnAboutCheckpointPersistence = false
        private(set) var didEmitFailure = false

        var resumeValidationMode: Bool { effectiveLastCompletedStage != nil }

        let emit: @Sendable (PipelineEvent) -> Void

        var videoClipIdentities: [VideoClipIdentity] = []
        var processingVideos: [RuntimeInputSnapshotLease.Snapshot] = []
        var selectedFrames: [URL] = []
        var selectedFrameManifest: [SelectedFrameMapping] = []
        var verifiedSelectedFrameIdentities: [String: SelectedFrameContentIdentity]?
        var resolvedFrameTargets: GlobalFrameTargets?
        var verifiedRawFrameManifest: ExtractedFrameManifest?
        var inspectedVideoSources: [FrameExtractionSource]?
        var shareCameraAcrossSelectedFrames = false
        var featureCameraInitialization: ColmapCameraInitializationReceipt!

        struct PendingRejection {
            let captureFailure: CaptureConnectionFailure
            let inspection: ColmapPairGraphInspection
        }

        struct MatchingState {
            var recoveryLevel: PairRecoveryLevel = .normal
            var attemptMode: PairAttemptMode = .policy
            var latestPreparedPairPlan: ColmapPairPlan?
            var latestPreparedRetrievalEvidence: PairGraphRetrievalAttemptEvidence?
            var latestCompletedPairPlan: ColmapPairPlan?
            var reuseSource: ColmapMatchReuseSource?
            var pairGraphAttempts: [PairGraphAttemptEvidence] = []
            var retrievalWasScheduled = false
            var attemptedPairConfigurations: Set<String> = []
            var acceptedPairGraphEvidence: PairGraphEvidence?
            var acceptedDa3PairGraphEvidence: PairGraphEvidence?
            var pendingRejection: PendingRejection?
            var durationSeconds = 0.0
            var pendingResetMessage: String?

            mutating func reset(pendingResetMessage: String?) {
                pairGraphAttempts.removeAll(keepingCapacity: true)
                attemptedPairConfigurations.removeAll(keepingCapacity: true)
                acceptedPairGraphEvidence = nil
                acceptedDa3PairGraphEvidence = nil
                retrievalWasScheduled = false
                durationSeconds = 0
                recoveryLevel = .normal
                attemptMode = .policy
                latestPreparedPairPlan = nil
                latestPreparedRetrievalEvidence = nil
                latestCompletedPairPlan = nil
                reuseSource = nil
                pendingRejection = nil
                self.pendingResetMessage = pendingResetMessage
            }
        }

        enum AcceptedGeometry {
            case da3(
                modelSubdirectory: String,
                pairEvidence: PairGraphEvidence,
                mapping: MappingArtifact,
                conditioning: GeometryConditioningAnalysis
            )
            case classical(
                pairEvidence: PairGraphEvidence,
                mapping: MappingArtifact,
                conditioning: GeometryConditioningAnalysis,
                partialRegistrationViewCount: Int?
            )
            case imported(
                pairEvidence: PairGraphEvidence,
                mapping: MappingArtifact,
                conditioning: GeometryConditioningAnalysis
            )

            var mapperLabel: String {
                switch self {
                case .da3: "da3-refined"
                case .classical: "colmap"
                case .imported: "imported-poses"
                }
            }

            var da3ModelSubdirectory: String? {
                if case .da3(let subdir, _, _, _) = self { return subdir }
                return nil
            }
        }

        var colmapExtractOptions: ColmapOptions!
        var colmapMatchOptions: ColmapOptions!
        var didRetryWithCpu = false
        var didRetryWithExactMatcher: Bool { colmapMatchOptions.descriptorMatcher == .exact }
        var matching = MatchingState()

        var geometryRecoveryImageNames: [String] = []
        var geometryRecoveryFramesDigest = ""
        var restoredGeometryRecovery: GeometryRecoveryState?
        var mappingAttemptCount = 0
        var acceptedGeometry: AcceptedGeometry?
        var canonicalPublicationByAttemptAndPath: [String: CanonicalModelPublicationArtifact] = [:]
        var mappingFallbackReasons: [String] = []
        var activeIncrementalCadence: IncrementalMappingCadenceArtifact
        var activeCadenceFallbackTrigger: MappingCadenceFallbackTrigger?
        var activeMapperGraphContext: ColmapMapperWorkerInvocationContext?
        var resumingInterruptedMapping = false
        var completedMappingThisAttempt = false

        init(
            runner: PipelineRunner, paths: ProjectPaths, runLease: ProjectRunLease,
            stageTiming: StageTimingTracker, logger: PipelineLogger,
            metadata: ProjectMetadata, lastDurableMetadata: ProjectMetadata,
            metadataForResumeValidation: ProjectMetadata, detectedHardware: HardwareProfile,
            resolvedRunPlan: ResolvedRunPlan, inputLease: RuntimeInputSnapshotLease,
            authenticatedDatasetSeed: ColmapTextModel?,
            initialColmapRuntimeClosure: ColmapRuntimeClosureEvidence,
            workerExecutionRecorder: GeometryWorkerExecutionRecorder,
            effectiveLastCompletedStage: PipelineStage?, wasInterrupted: Bool,
            retainedPartialScene: ValidatedPartialSceneRecovery?,
            publishedPartialWorkerExecution: GeometryWorkerExecutionArtifact?,
            pendingPartialSceneChoice: PartialSceneRecoveryChoice?,
            trainingManifestWarning: String?, invalidatedMatchingForPlanChange: Bool
        ) {
            self.runner = runner
            self.paths = paths
            self.runLease = runLease
            self.stageTiming = stageTiming
            self.logger = logger
            self.metadata = metadata
            self.lastDurableMetadata = lastDurableMetadata
            self.metadataForResumeValidation = metadataForResumeValidation
            self.detectedHardware = detectedHardware
            self.resolvedRunPlan = resolvedRunPlan
            self.inputLease = inputLease
            self.authenticatedDatasetSeed = authenticatedDatasetSeed
            self.initialColmapRuntimeClosure = initialColmapRuntimeClosure
            self.workerExecutionRecorder = workerExecutionRecorder
            self.effectiveLastCompletedStage = effectiveLastCompletedStage
            self.wasInterrupted = wasInterrupted
            self.retainedPartialScene = retainedPartialScene
            self.publishedPartialWorkerExecution = publishedPartialWorkerExecution
            self.pendingPartialSceneChoice = pendingPartialSceneChoice
            self.trainingManifestWarning = trainingManifestWarning
            self.invalidatedMatchingForPlanChange = invalidatedMatchingForPlanChange
            self.activeIncrementalCadence = resolvedRunPlan.incrementalMappingCadence
            self.emit = { event in
                switch event {
                case .stageStarted(let stage):
                    stageTiming.start(stage)
                    logger.emit(event)
                case .stageFinished(let stage):
                    logger.emit(event)
                    if let text = stageTiming.finish(stage) {
                        logger.emit(.stageLog(stage: stage, line: "Stage duration: \(text)", isError: false))
                    }
                default:
                    logger.emit(event)
                }
            }
        }

        func execute() async throws {
            if let trainingManifestWarning {
                emit(.stageLog(stage: .trainSplat, line: "Ignored an invalid training resume record: \(trainingManifestWarning)", isError: true))
            }
            if invalidatedMatchingForPlanChange {
                emit(.stageLog(stage: .sfmMatching, line: "Discarded stale image matches after reconstruction policy changed.", isError: false))
            }
            if wasInterrupted && metadataForResumeValidation.checkpoint?.stage == .sfmMatching {
                matching.pendingResetMessage = "Discarded partial image matches before resuming reconstruction."
            }

            videoClipIdentities = try VideoClipIdentityResolver.resolve(
                sourceSHA256s: inputLease.videos.map(\.sha256), pairingPolicy: resolvedRunPlan.pairingPolicy
            )
            processingVideos = videoClipIdentities.map { inputLease.videos[$0.sourceIndex] }
            runtimeInputReceiptDigest = inputLease.receiptDigest
            if wasInterrupted, let checkpoint = metadata.checkpoint {
                guard checkpoint.inputReceiptDigest == inputLease.receiptDigest else {
                    throw RuntimeInputSnapshotError.invalidMetadata
                }
                emit(.stageLog(
                    stage: checkpoint.stage,
                    line: "Recovered interrupted run checkpoint from \(checkpoint.updatedAt.formatted(date: .abbreviated, time: .standard)); validating resume outputs.",
                    isError: false
                ))
            }
            try Task.checkCancellation()

            if try shouldRunStage(.importInput) {
                currentStage = .importInput
                emit(.stageStarted(stage: .importInput))
                try writeCheckpoint(stage: .importInput, progress: 0, message: "Import started")
                try runner.importInputs(metadata: metadata, paths: paths) { fraction, message in
                    self.emit(.stageProgress(stage: .importInput, fraction: fraction, message: message))
                }
                try markStageComplete(.importInput)
                try stopIfRequested(after: .importInput)
            }

            let frameProfile = runner.frameExtractionProfile(for: resolvedRunPlan, detail: metadata.requestedRunOptions.detailProfile)
            if metadata.input.hasVideos, try shouldRunStage(.extractFrames) {
                try await runExtractFramesStage(frameProfile: frameProfile)
            }
            if (metadata.input.hasVideos || metadata.input.hasPhotos), try shouldRunStage(.selectFrames) {
                try await runSelectFramesStage(frameProfile: frameProfile)
            }
            try runner.cleanupRawFramesAfterDurableSelection(
                paths: paths, metadata: metadata, verifiedSelectedFrameIdentities: verifiedSelectedFrameIdentities
            )

            selectedFrames = try runner.loadImages(in: paths.framesSelectedURL)
            if selectedFrames.isEmpty { throw PipelineError.invalidInput }
            if selectedFrameManifest.isEmpty {
                selectedFrameManifest = (try? runner.loadSelectedFrameManifest(from: paths.framesSelectedManifestURL)) ?? []
            }
            if selectedFrames.count < RunPlanResolver.minimumReconstructionImageCount {
                throw PipelineError.insufficientInputImages(selectedFrames.count)
            }

            let importedCameraExpectations = try ImportedPoseCameraExpectations.resolve(
                metadata: metadata, paths: paths, plan: resolvedRunPlan,
                selectedFrameManifest: selectedFrameManifest, authenticatedSeed: authenticatedDatasetSeed
            )
            let sharedCameraRequested = importedCameraExpectations == nil && runner.da3SharedCameraPreference(
                input: metadata.input, cameraGrouping: resolvedRunPlan.cameraGrouping
            )
            let selectedUniformDims: SelectedImagePixelDimensions? = sharedCameraRequested
                ? try runner.selectedImageUniformPixelDimensions(selectedFrames) : nil
            shareCameraAcrossSelectedFrames = selectedUniformDims != nil
            if importedCameraExpectations == nil,
               resolvedRunPlan.cameraGrouping == .sameCameraAndLens, !shareCameraAcrossSelectedFrames {
                throw PipelineError.incompatibleSharedCameraDimensions
            }
            featureCameraInitialization = try importedCameraExpectations?.initializationReceipt
                ?? ColmapCameraInitializationReceipt.resolve(
                    recipe: resolvedRunPlan.cameraInitializationRecipe,
                    cameraModel: runner.cameraModel(
                        detailProfile: metadata.requestedRunOptions.detailProfile,
                        capturePath: resolvedRunPlan.capturePath,
                        lensProjection: resolvedRunPlan.lensProjection
                    ),
                    singleCamera: shareCameraAcrossSelectedFrames,
                    uniformDimensions: selectedUniformDims
                )

            let geometryMemorySampler = GeometryMemorySampler()
            geometryMemorySampler.start()
            defer { geometryMemorySampler.cancel() }
            try Task.checkCancellation()

            try await runGeometryStages(
                importedCameraExpectations: importedCameraExpectations,
                geometryMemorySampler: geometryMemorySampler
            )
            // Training reads the verified selected frames, never the full source copies.
            inputLease.discard()
            try stopIfRequested(after: .sfmMapping)

            if runner.config.developmentOverrides.skipTraining {
                metadata.lastRunStartedAt = nil
                lastDurableMetadata = try runner.persistBoundMetadata(
                    metadata, paths: paths, runLease: runLease, operation: .skipTrainingCompletion, stage: .sfmMapping
                )
                emit(.stageLog(stage: .sfmMapping, line: "Stopping after geometry by development override.", isError: false))
                return
            }

            let didRunTrainingStage = try shouldRunStage(.trainSplat)
            if didRunTrainingStage {
                try await runTrainSplatStage()
            }
            try Task.checkCancellation()

            let didRunExportStage = try shouldRunStage(.exportSplat) || didRunTrainingStage
            if didRunExportStage {
                currentStage = .exportSplat
                emit(.stageStarted(stage: .exportSplat))
                try writeCheckpoint(stage: .exportSplat, progress: 0, message: "Export started")
                emit(.stageProgress(stage: .exportSplat, fraction: -1.0, message: "Saving result"))
            }
            let publicationInputs = try runner.prepareCompletedPublication(
                metadata: metadata, resolvedRunPlan: resolvedRunPlan, paths: paths
            )
            var publishedResult = try runner.publishCompletedTrainingResult(
                metadata: metadata, resolvedRunPlan: resolvedRunPlan, inputs: publicationInputs, paths: paths, runLease: runLease
            )
            if didRunExportStage {
                let exportDurationText = finishStageTiming(.exportSplat)
                var completedTimings = metadata.stageTimings ?? []
                for receiptTiming in publishedResult.receipt.presentation.stageTimings {
                    completedTimings.removeAll { $0.stage == receiptTiming.stage }
                    completedTimings.append(receiptTiming)
                }
                completedTimings.sort { stageIndex($0.stage) < stageIndex($1.stage) }
                metadata.stageTimings = completedTimings
                publishedResult = try runner.recordPublishedStageTimings(
                    completedTimings, publishedResult: publishedResult, paths: paths, runLease: runLease
                )
                try writeCheckpoint(
                    stage: .exportSplat, progress: 1.0, message: "Exported splat.ply",
                    details: .exportSplat(ExportSplatCheckpoint(
                        outputPath: PublishedSplatReceipt.canonicalOutputPath,
                        sourcePath: "Training/msplat/splat.ply",
                        sizeBytes: Int64(publishedResult.outputEvidence.byteCount)
                    ))
                )
                try persistFinishedStage(.exportSplat, durationText: exportDurationText)
                try stopIfRequested(after: .exportSplat)
            }

            currentStage = .done
            lastDurableMetadata = try runner.finalizePublishedResult(
                metadata: &metadata, publishedResult: publishedResult, paths: paths, runLease: runLease, emit: emit
            )
            emit(.stageFinished(stage: .done))
        }

        private func stageIndex(_ stage: PipelineStage) -> Int {
            PipelineStage.allCases.firstIndex(of: stage) ?? 0
        }

        private func persistBestEffortCheckpoint(stage: PipelineStage) throws {
            do {
                try runLease.revalidateProjectRoot()
                try runner.tooling.metadataWriter(metadata, paths.metadataURL, .checkpoint, stage)
                try runLease.withLockedProjectRootDescriptor { descriptor in
                    try ProjectMetadataStore.savePreservingUserEditableFields(metadata, toProjectRootDescriptor: descriptor)
                }
                lastDurableMetadata = metadata
            } catch let leaseError as ProjectRunLeaseError {
                throw leaseError
            } catch {
                try runLease.revalidateProjectRoot()
                guard !didWarnAboutCheckpointPersistence else { return }
                didWarnAboutCheckpointPersistence = true
                emit(.stageLog(
                    stage: stage,
                    line: "Project progress could not be saved. EasySplat will retry at the next durable boundary.",
                    isError: true
                ))
            }
        }

        private func markStageForRerun(_ stage: PipelineStage, discardWorkerEvidence: Bool = false) throws -> Bool {
            guard stageIndex(stage) < stageIndex(.trainSplat) else { return true }
            if runner.config.restartIncompatibleTraining { throw MsplatTrainerChangedError() }
            guard retainedPartialScene == nil, publishedPartialWorkerExecution == nil else {
                throw GeometryRecoveryState.ValidationError.bindingMismatch
            }
            guard !reranStageBeforeTraining else { return true }
            try runLease.revalidateProjectRoot()
            reranStageBeforeTraining = true
            lastDurableMetadata = try runner.invalidateAcceptedArtifactsForGeometryRerun(
                startingAt: stage, metadata: &metadata, paths: paths, runLease: runLease
            )
            try runLease.revalidateProjectRoot()
            if discardWorkerEvidence { try workerExecutionRecorder.invalidate(startingAt: stage) }
            try paths.ensureDirectories()
            return true
        }

        private func writeCheckpoint(
            stage: PipelineStage, progress: Double? = nil, message: String? = nil, details: PipelineCheckpointDetails? = nil
        ) throws {
            metadata.checkpoint = PipelineCheckpoint(
                stage: stage, updatedAt: Date(), progressFraction: progress,
                message: message, inputReceiptDigest: runtimeInputReceiptDigest, details: details
            )
            try persistBestEffortCheckpoint(stage: stage)
        }

        private func shouldRunStage(_ stage: PipelineStage) throws -> Bool {
            try Task.checkCancellation()
            try runLease.revalidateProjectRoot()
            currentStage = stage
            let validationMetadata = resumeValidationMode ? metadataForResumeValidation : metadata
            func validateOutput() throws -> StageOutputStatus {
                let status = try runner.validateStageOutput(stage, paths: paths, metadata: validationMetadata)
                try Task.checkCancellation()
                return status
            }
            if stage == .sfmMapping, !reranStageBeforeTraining,
               FileManager.default.fileExists(atPath: paths.geometryManifestURL.path),
               try validateOutput() == .valid {
                if metadata.state.stage == .sfmMapping, metadata.checkpoint?.stage == .trainSplat {
                    return false
                }
                metadata.geometryRecovery = nil
                metadata.state = PipelineState(stage: .sfmMapping, lastError: nil)
                metadata.checkpoint = nil
                lastDurableMetadata = try runner.persistBoundMetadata(
                    metadata, paths: paths, runLease: runLease, operation: .stageCompletion, stage: .sfmMapping
                )
                emit(.stageLog(stage: .sfmMapping, line: "Recovered the completed camera reconstruction.", isError: false))
                return false
            }
            if stage == .trainSplat, runner.config.runIntent == .retrain { return true }
            guard let lastCompleted = effectiveLastCompletedStage else { return true }
            if stage == .exportSplat { return stageIndex(stage) > stageIndex(lastCompleted) }
            if stage == .trainSplat, !reranStageBeforeTraining,
               (try? TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths).completionStatus) == .completed {
                switch try validateOutput() {
                case .valid:
                    if stageIndex(lastCompleted) < stageIndex(stage) {
                        metadata.state = PipelineState(stage: stage, lastError: nil)
                        metadata.checkpoint = nil
                        lastDurableMetadata = try runner.persistBoundMetadata(
                            metadata, paths: paths, runLease: runLease, operation: .stageCompletion, stage: stage
                        )
                        emit(.stageLog(stage: stage, line: "Recovered the completed splat training result.", isError: false))
                    }
                    return false
                case .missing:
                    emit(.stageLog(stage: stage, line: "The completed training result is missing. Training will restart.", isError: true))
                case .corrupt(let reason):
                    emit(.stageLog(stage: stage, line: "The completed training result is invalid (\(reason)). Training will restart.", isError: true))
                }
                try runner.prepareCompletedTrainingRestart(
                    metadata: &metadata, lastDurableMetadata: &lastDurableMetadata, paths: paths, runLease: runLease
                )
                try runLease.revalidateProjectRoot()
                try paths.ensureDirectories()
                return true
            }
            if stage == .trainSplat, reranStageBeforeTraining { return true }
            if stageIndex(stage) <= stageIndex(lastCompleted) {
                switch try validateOutput() {
                case .valid: return false
                case .missing: return try markStageForRerun(stage, discardWorkerEvidence: true)
                case .corrupt(let reason):
                    if runner.config.restartIncompatibleTraining { throw MsplatTrainerChangedError() }
                    guard retainedPartialScene == nil, publishedPartialWorkerExecution == nil else {
                        throw GeometryRecoveryState.ValidationError.bindingMismatch
                    }
                    emit(.stageLog(stage: stage, line: "Detected partial/corrupt stage output for resume (\(reason)). Re-running \(stage.displayName).", isError: true))
                    try runner.cleanForRetry(failedStage: stage, paths: paths)
                    try paths.ensureDirectories()
                    return try markStageForRerun(stage, discardWorkerEvidence: true)
                }
            }
            return try markStageForRerun(stage)
        }

        private func recordFinishedStageTiming(_ stage: PipelineStage) {
            guard let timing = stageTiming.consumeRecord(stage) else { return }
            var timings = metadata.stageTimings ?? []
            timings.removeAll { $0.stage == stage }
            timings.append(StageTimingRecord(stage: stage, startedAt: timing.startedAt, durationSeconds: timing.durationSeconds))
            metadata.stageTimings = timings
        }

        private func suspendStageTimingForRetry(_ stage: PipelineStage) {
            if let durationText = stageTiming.finish(stage) {
                logger.emit(.stageLog(stage: stage, line: "Cumulative stage duration before retry: \(durationText)", isError: false))
            }
        }

        private func finishStageTiming(_ stage: PipelineStage) -> String? {
            let durationText = stageTiming.finish(stage)
            recordFinishedStageTiming(stage)
            return durationText
        }

        private func persistFinishedStage(_ stage: PipelineStage, durationText: String?) throws {
            metadata.state = PipelineState(stage: stage, lastError: nil)
            metadata.checkpoint = nil
            lastDurableMetadata = try runner.persistBoundMetadata(
                metadata, paths: paths, runLease: runLease, operation: .stageCompletion, stage: stage
            )
            logger.emit(.stageFinished(stage: stage))
            if let durationText {
                logger.emit(.stageLog(stage: stage, line: "Stage duration: \(durationText)", isError: false))
            }
        }

        private func markStageComplete(_ stage: PipelineStage) throws {
            try persistFinishedStage(stage, durationText: finishStageTiming(stage))
        }

        private func stopIfRequested(after stage: PipelineStage) throws {
            guard runner.config.developmentOverrides.stopAfterStage == stage else { return }
            metadata.lastRunStartedAt = nil
            lastDurableMetadata = try runner.persistBoundMetadata(
                metadata, paths: paths, runLease: runLease, operation: .developmentStop, stage: stage
            )
            emit(.stageLog(stage: stage, line: "Stopped after \(stage.displayName) by development override.", isError: false))
            throw DevelopmentStop()
        }

        private func emitFailure(stage: PipelineStage, userMessage: String, debugMessage: String, error: Error? = nil) throws {
            _ = stageTiming.finish(stage)
            recordFinishedStageTiming(stage)
            var terminal = lastDurableMetadata
            terminal.state = PipelineState(stage: stage, lastError: userMessage)
            terminal.checkpoint = nil
            terminal.lastRunStartedAt = nil
            terminal.lastFailureAt = Date()
            if let error { terminal.recordTrainingMemoryFailure(error) }
            lastDurableMetadata = try runner.persistBoundMetadata(
                terminal, paths: paths, runLease: runLease, operation: .terminalFailure, stage: stage,
                originalProcessingFailure: PipelinePresentedProcessingFailure(userMessage: userMessage, technicalMessage: debugMessage)
            )
            didEmitFailure = true
            emit(.pipelineFailed(stage: stage, userMessage: userMessage, debugMessage: debugMessage))
        }

        private func runExtractFramesStage(frameProfile: FrameExtractionProfile) async throws {
            currentStage = .extractFrames
            emit(.stageStarted(stage: .extractFrames))
            try writeCheckpoint(stage: .extractFrames, progress: 0, message: "Frame extraction started")
            emit(.stageLog(stage: .extractFrames, line: "Detail frame ceiling: \(frameProfile.targetCount).", isError: false))
            runner.removeIfExists(paths.framesRawManifestURL)
            try runner.resetDirectory(paths.framesRawURL)
            let extractor = FrameExtractor()
            guard inputLease.videos.map(\.projectRelativePath) == metadata.input.videoFiles else {
                throw PipelineError.invalidInput
            }
            let videos = processingVideos.map(\.projectRelativePath)
            let importedVideos = processingVideos.map(\.url)
            try inputLease.validate()
            guard let inputReceipts = metadata.videoInputReceipts, inputReceipts.count == inputLease.videos.count else {
                throw PipelineError.invalidInput
            }

            var sources: [FrameExtractionSource] = []
            sources.reserveCapacity(videos.count)
            for (index, file) in videos.enumerated() {
                try Task.checkCancellation()
                emit(.stageLog(stage: .extractFrames, line: "Inspecting \(URL(fileURLWithPath: file).lastPathComponent).", isError: false))
                try runLease.revalidateProjectRoot()
                sources.append(try await extractor.inspect(
                    importedVideos[index], receipt: inputReceipts[videoClipIdentities[index].sourceIndex]
                ))
            }
            inspectedVideoSources = sources

            var cumulativeDurations = [0.0]
            for src in sources { cumulativeDurations.append(cumulativeDurations.last! + src.keptDurationSeconds) }
            let totalDuration = cumulativeDurations.last ?? 0
            guard totalDuration.isFinite, totalDuration > 0 else { throw PipelineError.invalidInput }

            let retainedPhotoCount = inputLease.photoSelectionProjection?.canonicalReceipts.count ?? 0
            let videoTargetFrames: Int
            if retainedPhotoCount > 0 {
                videoTargetFrames = frameProfile.targetCount
            } else {
                guard let durationTarget = PipelineRunner.durationAwareVideoFrameTarget(
                    durations: sources.map(\.keptDurationSeconds), frameCeiling: frameProfile.targetCount,
                    analysisFrameRate: resolvedRunPlan.analysisFrameRate,
                    detail: metadata.requestedRunOptions.detailProfile
                ) else { throw PipelineError.invalidInput }
                videoTargetFrames = durationTarget
            }
            for (index, src) in sources.enumerated() {
                guard let trim = src.trim else { continue }
                emit(.stageLog(
                    stage: .extractFrames,
                    line: String(format: "Using %.3f-%.3f s of %@ (%.3f s of %.3f s).",
                                 trim.startSeconds, trim.endSeconds,
                                 URL(fileURLWithPath: videos[index]).lastPathComponent,
                                 trim.keptSeconds, src.durationSeconds),
                    isError: false
                ))
            }
            if videoTargetFrames < frameProfile.targetCount {
                emit(.stageLog(
                    stage: .extractFrames,
                    line: "Using up to \(videoTargetFrames) frames for \(String(format: "%.0f", ceil(totalDuration))) seconds of video.",
                    isError: false
                ))
            }

            let analysisPolicy = VideoFrameAnalysisPolicy(resolvedRunPlan: resolvedRunPlan)
            var analyses: [FrameExtractionAnalysis] = []
            analyses.reserveCapacity(sources.count)
            for (index, source) in sources.enumerated() {
                try Task.checkCancellation()
                let identity = videoClipIdentities[index]
                let receipt = inputReceipts[identity.sourceIndex]
                let artifact = try VideoFrameAnalysisArtifactStore.load(
                    from: try paths.resolveProjectRelativePath(receipt.analysisArtifactPath),
                    receipt: receipt, expectedPolicy: analysisPolicy,
                    expectedClipGroupID: identity.groupID, expectedSourceIndex: identity.sourceIndex,
                    projectPaths: paths
                )
                analyses.append(try artifact.frameExtractionAnalysis(source: source))
                emit(.stageLog(
                    stage: .extractFrames,
                    line: "Using verified frame analysis for \(URL(fileURLWithPath: receipt.projectRelativePath).lastPathComponent).",
                    isError: false
                ))
            }
            try workerExecutionRecorder.recordVideoSourceAnalysis(
                videoSourceCount: sources.count,
                snapshot: VideoSourceAnalysisConcurrencySnapshot(
                    startedAnalysisTaskCount: sources.count,
                    peakInFlightAnalysisTaskCount: min(sources.count, analysisPolicy.maximumConcurrentDecoders)
                )
            )
            emit(.stageProgress(stage: .extractFrames, fraction: 0.1, message: "Choosing frames"))
            let finalPlan = try runner.resolveGlobalFrameTargets(
                videos: analyses.map { VideoFrameAllocationInput(durationSeconds: $0.keptDurationSeconds, availableCandidateCount: $0.availableCandidateCount) },
                validPhotoCount: retainedPhotoCount,
                targetCount: videoTargetFrames,
                photoSelection: resolvedRunPlan.photoSelection
            )
            if finalPlan.totalTargetCount < videoTargetFrames {
                emit(.stageLog(
                    stage: .extractFrames,
                    line: "Using \(finalPlan.totalTargetCount) frames because only that many decoded frames produced valid analysis data.",
                    isError: true
                ))
            }
            resolvedFrameTargets = finalPlan
            let targets = finalPlan.videoTargets
            var extractedGroups: [[ExtractedFrameOutput]] = []
            var analysisOptions = FrameExtractionOptions(
                targetCount: videoTargetFrames, maxDimension: frameProfile.maxDimension,
                targetFPS: frameProfile.targetFPS, minDistanceRatio: frameProfile.minDistanceRatio,
                outputFormat: frameProfile.outputFormat
            )
            for (index, analysis) in analyses.enumerated() {
                try Task.checkCancellation()
                try runLease.revalidateProjectRoot()
                let perVideoTarget = targets[index]
                guard perVideoTarget > 0 else {
                    throw PipelineError.videoFrameBudgetTooSmall(required: videos.count, available: targets.reduce(0, +))
                }
                let sourceName = URL(fileURLWithPath: videos[index]).lastPathComponent
                emit(.stageLog(stage: .extractFrames, line: "Extracting \(perVideoTarget) frames from \(sourceName).", isError: false))
                let rawDir = runner.rawFramesDirectory(index: index, paths: paths)
                try runner.resetDirectory(rawDir)
                analysisOptions.targetCount = perVideoTarget
                let startDur = cumulativeDurations[index]
                let clipDur = sources[index].keptDurationSeconds
                try runLease.revalidateProjectRoot()
                let extracted = try await extractor.extractFrameOutputs(
                    from: analysis, targetCount: perVideoTarget, to: rawDir, options: analysisOptions
                ) { fraction, message in
                    self.emit(.stageProgress(stage: .extractFrames, fraction: 0.1 + 0.9 * (startDur + clipDur * fraction) / totalDuration, message: message))
                }
                extractedGroups.append(extracted)
                emit(.stageLog(stage: .extractFrames, line: "Wrote \(extracted.count) extracted frame(s) from \(sourceName).", isError: false))
                try writeCheckpoint(
                    stage: .extractFrames,
                    progress: 0.1 + 0.9 * cumulativeDurations[index + 1] / totalDuration,
                    message: "Extracted \(extracted.count) frames from \(sourceName)",
                    details: .extractFrames(ExtractFramesCheckpoint(
                        videoIndex: index, videoName: videoClipIdentities[index].groupID,
                        extractedCount: extracted.count, targetCount: perVideoTarget
                    ))
                )
            }
            verifiedRawFrameManifest = try ExtractedFrameManifestStore.persist(
                groups: extractedGroups, targetCounts: targets,
                sourceEvidence: processingVideos.map {
                    ExtractedFrameSourceEvidence(projectRelativePath: $0.projectRelativePath, byteCount: $0.byteCount, sha256: $0.sha256)
                },
                paths: paths
            )
            try inputLease.validate()
            try markStageComplete(.extractFrames)
            try stopIfRequested(after: .extractFrames)
        }

        private func runSelectFramesStage(frameProfile: FrameExtractionProfile) async throws {
            currentStage = .selectFrames
            emit(.stageStarted(stage: .selectFrames))
            try writeCheckpoint(stage: .selectFrames, progress: 0, message: "Frame selection started")
            try runner.resetDirectory(paths.framesSelectedURL)
            runner.removeIfExists(paths.framesSelectedManifestURL)
            var groups: [SelectedFrameGroup] = []

            if metadata.input.hasVideos {
                let manifest = try verifiedRawFrameManifest ?? ExtractedFrameManifestStore.loadVerified(
                    paths: paths,
                    expectedSourceEvidence: processingVideos.map {
                        ExtractedFrameSourceEvidence(projectRelativePath: $0.projectRelativePath, byteCount: $0.byteCount, sha256: $0.sha256)
                    },
                    maximumTotalFrames: frameProfile.targetCount
                )
                let frameGroups = try ExtractedFrameManifestStore.frameGroupsWithEvidence(from: manifest, paths: paths)
                let importedVideos = processingVideos.map(\.url)
                try inputLease.validate()
                let sources: [FrameExtractionSource]
                if let inspectedVideoSources {
                    sources = inspectedVideoSources
                } else {
                    let extractor = FrameExtractor()
                    guard let receipts = metadata.videoInputReceipts, receipts.count == importedVideos.count else {
                        throw PipelineError.invalidInput
                    }
                    var inspected: [FrameExtractionSource] = []
                    for (index, video) in importedVideos.enumerated() {
                        try runLease.revalidateProjectRoot()
                        inspected.append(try await extractor.inspect(video, receipt: receipts[videoClipIdentities[index].sourceIndex]))
                    }
                    inspectedVideoSources = inspected
                    sources = inspected
                }
                guard frameGroups.count == importedVideos.count, sources.count == importedVideos.count else {
                    throw PipelineError.invalidInput
                }
                for (index, rawOutputs) in frameGroups.enumerated() {
                    try Task.checkCancellation()
                    let snap = processingVideos[index]
                    groups.append(SelectedFrameGroup(
                        id: videoClipIdentities[index].groupID,
                        frames: rawOutputs.map(\.url),
                        isVideo: true,
                        videoSource: SelectedVideoSource(projectRelativePath: snap.projectRelativePath, sourceSHA256: snap.sha256, source: sources[index]),
                        videoOriginsByFileName: Dictionary(uniqueKeysWithValues: rawOutputs.map { ($0.url.lastPathComponent, $0.origin) })
                    ))
                }
            }

            if metadata.input.photosFolder != nil {
                if let projection = inputLease.photoSelectionProjection?.selecting(resolvedRunPlan.photoSelection) {
                    let photoTarget: Int = if metadata.input.hasVideos {
                        resolvedFrameTargets?.photoTarget ?? min(
                            projection.canonicalReceipts.count,
                            max(0, frameProfile.targetCount - groups.filter(\.isVideo).reduce(0) { $0 + $1.frames.count })
                        )
                    } else {
                        min(projection.canonicalReceipts.count, frameProfile.targetCount)
                    }
                    let selectedReceipts = try projection.project(targetCount: photoTarget)
                    let snapByPath = Dictionary(uniqueKeysWithValues: inputLease.photos.map { ($0.projectRelativePath, $0) })
                    var selectedPhotos: [URL] = []
                    var photoBindings: [String: SelectedInputSource] = [:]
                    for receipt in selectedReceipts {
                        guard let snap = snapByPath[receipt.projectRelativePath],
                              snap.sha256 == receipt.sha256, snap.byteCount == receipt.byteCount else {
                            throw PipelineError.invalidInput
                        }
                        selectedPhotos.append(snap.url)
                        photoBindings[snap.url.lastPathComponent] = SelectedInputSource(
                            projectRelativePath: snap.projectRelativePath, sha256: snap.sha256, photoRetainedRank: receipt.retainedRank
                        )
                    }
                    if !selectedPhotos.isEmpty {
                        let budgetProj: FrameBudgetProjection = switch projection.policy {
                        case .rankedPrefix: .rankedPrefix
                        case .evenlySpaced: .evenlySpaced
                        case .preserve: .preserve
                        }
                        groups.append(SelectedFrameGroup(
                            id: "photos", frames: selectedPhotos, isVideo: false,
                            budgetProjection: budgetProj, sourceBindingsByFileName: photoBindings
                        ))
                        emit(.stageLog(
                            stage: .selectFrames,
                            line: "Using \(selectedPhotos.count) of \(projection.artifact.acceptedCount) valid photos.",
                            isError: false
                        ))
                    }
                    let dupCount = projection.artifact.exactDuplicateCount + projection.artifact.companionDuplicateCount
                    if projection.artifact.unreadableCount > 0 || dupCount > 0 {
                        emit(.stageLog(
                            stage: .selectFrames,
                            line: "Skipped \(projection.artifact.unreadableCount) unreadable and \(dupCount) duplicate photo(s).",
                            isError: false
                        ))
                    }
                } else if !metadata.input.hasVideos || !inputLease.photos.isEmpty {
                    throw PipelineError.invalidInput
                }
            }

            let budgetedGroups = try runner.applyFrameBudget(
                to: groups, targetCount: frameProfile.targetCount, photoSelection: resolvedRunPlan.photoSelection
            )
            let beforeCount = groups.reduce(0) { $0 + $1.frames.count }
            let afterCount = budgetedGroups.reduce(0) { $0 + $1.frames.count }
            if afterCount < beforeCount {
                emit(.stageLog(
                    stage: .selectFrames,
                    line: "Applied \(metadata.requestedRunOptions.detailProfile.rawValue) frame budget: \(beforeCount) -> \(afterCount).",
                    isError: false
                ))
            }

            try inputLease.validate()
            let selection = try runner.copySelected(
                groups: budgetedGroups, to: paths.framesSelectedURL, manifestURL: paths.framesSelectedManifestURL,
                maxDimension: frameProfile.maxDimension, projectPaths: paths,
                datasetPreservesSourceBytes: metadata.input.isDataset,
                progress: { fraction, message in self.emit(.stageProgress(stage: .selectFrames, fraction: fraction, message: message)) }
            )
            selectedFrames = selection.frames
            selectedFrameManifest = selection.manifest
            verifiedSelectedFrameIdentities = selection.verifiedIdentities
            try inputLease.validate()

            let adjustedCount = selection.manifest.filter { ($0.lowLightExposureEV ?? 0) > 0 }.count
            if adjustedCount > 0 {
                emit(.stageLog(stage: .selectFrames, line: "Adjusted exposure for \(adjustedCount) safely underexposed selected frame(s).", isError: false))
            }
            try writeCheckpoint(
                stage: .selectFrames, progress: 1.0, message: "Selected \(selection.frames.count) frames",
                details: .selectFrames(SelectFramesCheckpoint(
                    groupsProcessed: budgetedGroups.count, selectedCount: selection.frames.count,
                    manifestPath: try paths.projectRelativePath(for: paths.framesSelectedManifestURL)
                ))
            )
            try markStageComplete(.selectFrames)
            try runner.cleanupRawFramesAfterDurableSelection(
                paths: paths, metadata: metadata, verifiedSelectedFrameIdentities: verifiedSelectedFrameIdentities
            )
            try stopIfRequested(after: .selectFrames)
        }

        private func prepareCanonicalTextCandidate(at url: URL, mappingAttemptOrdinal: Int) async throws -> CanonicalModelPublicationArtifact {
            try runLease.revalidateProjectRoot()
            let key = "\(mappingAttemptOrdinal):\(url.standardizedFileURL.path)"
            if let existing = canonicalPublicationByAttemptAndPath[key] { return existing }
            let hasBinary = ["cameras.bin", "images.bin", "points3D.bin"].allSatisfy {
                FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path)
            }
            let imagesTxt = url.appendingPathComponent("images.txt")
            if !hasBinary {
                _ = try ColmapTextModelNormalizer.normalizeImagesTxtIfNeeded(at: imagesTxt, checkCancellation: runner.tooling.checkCancellation)
            }
            let publication = try await runner.prepareTextSparseModelForCanonicalPublication(
                at: url, mappingAttemptOrdinal: mappingAttemptOrdinal, workerExecutionRecorder: workerExecutionRecorder
            )
            if hasBinary, try ColmapTextModelNormalizer.normalizeImagesTxtIfNeeded(at: imagesTxt, checkCancellation: runner.tooling.checkCancellation) {
                throw PipelineError.outputMissing
            }
            canonicalPublicationByAttemptAndPath[key] = publication
            return publication
        }

        private func recordMappingFallback(_ reason: String) {
            if !mappingFallbackReasons.contains(reason) { mappingFallbackReasons.append(reason) }
        }

        private func persistGeometryRecovery(pendingPairRecoveryLevel: PairGraphRecoveryLevel? = nil) throws {
            let backend = resolvedRunPlan.geometryBackend
            let usesClassicalPairGraph = backend == .colmap || backend == .importedPoses
            let ctx = usesClassicalPairGraph ? activeMapperGraphContext : nil
            let state = GeometryRecoveryState(
                selectedFramesDigest: geometryRecoveryFramesDigest,
                orderedImageNames: geometryRecoveryImageNames,
                activeBackend: backend,
                mappingAttemptCount: mappingAttemptCount,
                mappingFallbackReasons: mappingFallbackReasons,
                pendingPairRecoveryLevel: pendingPairRecoveryLevel,
                colmapComputeMode: usesClassicalPairGraph ? (colmapMatchOptions.useGPU ? .gpu : .cpu) : nil,
                plannedIncrementalCadence: backend == .colmap ? resolvedRunPlan.incrementalMappingCadence : nil,
                activeIncrementalCadence: backend == .colmap ? activeIncrementalCadence : nil,
                cadenceFallbackTrigger: backend == .colmap ? activeCadenceFallbackTrigger : nil,
                acceptedPairAttemptOrdinal: ctx?.pairGraphAttemptOrdinal,
                pairListDigest: ctx?.pairListDigest,
                matchingDatabaseDigest: ctx?.matchingDatabaseDigest,
                partialSceneChoice: pendingPartialSceneChoice
            )
            try state.validate()
            metadata.geometryRecovery = state
            try persistBestEffortCheckpoint(stage: .sfmMapping)
        }

        private func beginMappingAttempt(pendingPairRecoveryLevel: PairGraphRecoveryLevel? = nil) throws -> Int {
            if resumingInterruptedMapping {
                recordMappingFallback("interrupted mapping resumed")
                resumingInterruptedMapping = false
            }
            guard mappingAttemptCount < GeometryRecoveryState.maximumMappingAttemptCount else {
                throw GeometryRecoveryState.ValidationError.invalidMappingAttemptCount
            }
            if (resolvedRunPlan.geometryBackend == .colmap || resolvedRunPlan.geometryBackend == .importedPoses),
               matching.acceptedPairGraphEvidence == nil {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            if resolvedRunPlan.geometryBackend == .da3, matching.acceptedDa3PairGraphEvidence == nil {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            let ordinal = try workerExecutionRecorder.beginMappingAttempt()
            mappingAttemptCount += 1
            try persistGeometryRecovery(pendingPairRecoveryLevel: pendingPairRecoveryLevel)
            return ordinal
        }

        private func runGeometryStages(
            importedCameraExpectations: ImportedPoseCameraExpectations?,
            geometryMemorySampler: GeometryMemorySampler
        ) async throws {
            let featureWorkers = resolvedRunPlan.geometryWorkerBudget.featureExtractionWorkers
            let matchWorkers = resolvedRunPlan.geometryWorkerBudget.coupledMatchingWorkers
            colmapExtractOptions = runner.colmapOptionsForExtraction(workerCount: featureWorkers)
            colmapMatchOptions = runner.colmapOptionsForMatching(workerCount: matchWorkers)
            let preferGpu = runner.tooling.colmapGPUSupport?(runner.config.toolchain.colmap)
                ?? runner.shouldUseColmapGpu(colmapPath: runner.config.toolchain.colmap)
            colmapExtractOptions.useGPU = preferGpu
            colmapMatchOptions.useGPU = preferGpu
            colmapExtractOptions.maxNumFeatures = resolvedRunPlan.colmapMaximumFeatureCount
            colmapMatchOptions.maxNumFeatures = resolvedRunPlan.colmapMaximumFeatureCount
            colmapMatchOptions.maxNumMatches = resolvedRunPlan.colmapMaximumMatchCount

            geometryRecoveryImageNames = selectedFrames.map(\.lastPathComponent)
            geometryRecoveryFramesDigest = try GeometryArtifactStore.selectedFramesDigest(
                orderedImageNames: geometryRecoveryImageNames, projectPaths: paths
            )
            if let recovery = metadata.geometryRecovery {
                do {
                    try recovery.validateBinding(
                        expectedImageNames: geometryRecoveryImageNames,
                        expectedSelectedFramesDigest: geometryRecoveryFramesDigest,
                        expectedGeometryBackend: resolvedRunPlan.geometryBackend,
                        expectedPlannedIncrementalCadence: recovery.activeBackend == .colmap ? resolvedRunPlan.incrementalMappingCadence : nil
                    )
                    restoredGeometryRecovery = recovery
                } catch {
                    if retainedPartialScene != nil || publishedPartialWorkerExecution != nil { throw error }
                    metadata.geometryRecovery = nil
                    try persistBestEffortCheckpoint(stage: .sfmMapping)
                    restoredGeometryRecovery = nil
                    emit(.stageLog(stage: .sfmMapping, line: "Discarded stale reconstruction recovery data.", isError: true))
                }
            }
            let preservedAttemptCount = workerExecutionRecorder.maximumRecordedMappingAttemptOrdinal
            mappingAttemptCount = max(restoredGeometryRecovery?.mappingAttemptCount ?? 0, preservedAttemptCount)
            mappingFallbackReasons = restoredGeometryRecovery?.mappingFallbackReasons ?? []
            if restoredGeometryRecovery == nil, preservedAttemptCount > 0 {
                mappingFallbackReasons.append("mapping retry after failed run")
            }
            activeIncrementalCadence = restoredGeometryRecovery?.activeIncrementalCadence ?? resolvedRunPlan.incrementalMappingCadence
            activeCadenceFallbackTrigger = restoredGeometryRecovery?.cadenceFallbackTrigger
            if let r = restoredGeometryRecovery, let ord = r.acceptedPairAttemptOrdinal,
               let digest = r.pairListDigest, let dbDigest = r.matchingDatabaseDigest {
                activeMapperGraphContext = ColmapMapperWorkerInvocationContext(
                    pairGraphAttemptOrdinal: ord, pairListDigest: digest,
                    descriptorMatcher: resolvedRunPlan.normalDescriptorMatcher, matchingDatabaseDigest: dbDigest
                )
            }
            resumingInterruptedMapping = restoredGeometryRecovery != nil
                && metadata.checkpoint?.stage == .sfmMapping && mappingAttemptCount > 0
            if let r = restoredGeometryRecovery, (r.activeBackend == .colmap || r.activeBackend == .importedPoses) {
                switch r.colmapComputeMode {
                case .cpu: colmapExtractOptions.useGPU = false; colmapMatchOptions.useGPU = false
                case .gpu: break
                case nil: throw GeometryRecoveryState.ValidationError.invalidBackendFields
                }
                if let level = r.pendingPairRecoveryLevel { matching.recoveryLevel = PairRecoveryLevel(level) }
            }

            if let pending = retainedPartialScene {
                try runLease.revalidateProjectRoot()
                let retained = try PartialSceneRecovery.validate(choice: pending.choice, projectURL: runner.projectURL)
                guard retained.resolvedRunPlan == resolvedRunPlan,
                      retained.workerExecution == (try workerExecutionRecorder.validatedArtifact()) else {
                    throw GeometryRecoveryState.ValidationError.bindingMismatch
                }
                completedMappingThisAttempt = true
                currentStage = .sfmMapping
                emit(.stageStarted(stage: .sfmMapping))
                let canonical = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
                try runner.publishCanonicalSparseModel(from: canonical, at: paths.colmapSparseURL, preserveSiblingModels: true)
                matching.acceptedPairGraphEvidence = retained.pairEvidence
                acceptedGeometry = .classical(
                    pairEvidence: retained.pairEvidence,
                    mapping: retained.mapping,
                    conditioning: retained.conditioning,
                    partialRegistrationViewCount: nil
                )
                emit(.stageLog(
                    stage: .sfmMapping,
                    line: "Continuing with the retained scene; \(retained.choice.excludedImageNames.count) selected views remain outside it. The original mapper rejection and separate models are retained.",
                    isError: false
                ))
            } else if publishedPartialWorkerExecution != nil {
                guard try !shouldRunStage(.sfmMapping) else {
                    throw GeometryRecoveryState.ValidationError.bindingMismatch
                }
            } else if resolvedRunPlan.geometryBackend == .da3 {
                try await runDa3GeometryPipeline()
            } else {
                try await runClassicalGeometryPipeline(
                    importedCameraExpectations: importedCameraExpectations,
                    geometryMemorySampler: geometryMemorySampler
                )
            }

            try Task.checkCancellation()
            currentStage = .sfmMapping
            if acceptedGeometry != nil || !FileManager.default.fileExists(atPath: paths.geometryManifestURL.path) {
                try publishAcceptedGeometry(geometryMemorySampler: geometryMemorySampler)
            } else {
                let artifact = try GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths)
                try GeometryArtifactStore.requireRunPlanBinding(artifact, plan: resolvedRunPlan)
                if ViewEvidence.load(projectURL: paths.root) == nil {
                    runner.persistViewEvidence(paths: paths, selectedImageNames: selectedFrames.map(\.lastPathComponent), emit: emit)
                }
            }
            runner.removeMapperSnapshots(paths: paths)
            _ = geometryMemorySampler.stop()
            if completedMappingThisAttempt { try markStageComplete(.sfmMapping) }
            runner.tooling.colmap.setWorkerExecutionObserver(nil)
        }

        private func publishAcceptedGeometry(geometryMemorySampler: GeometryMemorySampler) throws {
            guard let acceptedGeometry else {
                throw PipelineError.geometryResidualsUnavailable("The current project has accepted geometry without solver provenance")
            }
            let currentManifest = (try? runner.loadSelectedFrameManifest(from: paths.framesSelectedManifestURL)) ?? selectedFrameManifest
            guard let peakBytes = geometryMemorySampler.sampledPeak() else {
                throw PipelineError.geometryResidualsUnavailable("Geometry-stage physical memory could not be measured")
            }
            let fallbackReason = mappingFallbackReasons.isEmpty ? nil : mappingFallbackReasons.joined(separator: "; ")
            let measuredPairGraph: PairGraphArtifact
            var measuredMapping: MappingArtifact
            let conditioningAnalysis: GeometryConditioningAnalysis
            let admittedViewCount: Int
            let requireStrongObservationCoverage: Bool

            if retainedPartialScene == nil {
                let finalClosure = try runner.tooling.colmap.captureRuntimeClosure(colmapPath: runner.config.toolchain.colmap)
                try workerExecutionRecorder.rebindColmapRuntimeClosure(finalClosure)
            }
            let workerExecution = try workerExecutionRecorder.validatedArtifact()

            switch acceptedGeometry {
            case let .da3(_, pairEvidence, mapping, conditioning):
                let pairPlan = try ColmapPairEstimator.validatedDa3RefinementPairPlan(
                    manifest: try Da3CoverageManifest.load(from: paths.da3CoverageManifestURL),
                    imageNames: selectedFrames.map(\.lastPathComponent), resolvedPlan: resolvedRunPlan
                )
                measuredPairGraph = try PairGraphEvidenceStore.da3PairGraphArtifact(
                    pairEvidence, expectedPlanBinding: PairGraphPlanBinding(resolvedRunPlan), expectedPairPlan: pairPlan
                )
                try PairGraphEvidenceStore.validateDa3WorkerExecution(
                    pairEvidence, expectedPlanBinding: PairGraphPlanBinding(resolvedRunPlan),
                    expectedPairPlan: pairPlan, workerExecution: workerExecution
                )
                measuredMapping = mapping
                conditioningAnalysis = conditioning
                admittedViewCount = selectedFrames.count
                requireStrongObservationCoverage = true
            case let .classical(pairEvidence, mapping, conditioning, partialRegistrationViewCount):
                measuredPairGraph = try pairEvidence.pairGraphArtifact()
                try PairGraphEvidenceStore.validateWorkerExecution(pairEvidence, workerExecution: workerExecution)
                measuredMapping = mapping
                conditioningAnalysis = conditioning
                admittedViewCount = partialRegistrationViewCount ?? pairEvidence.admittedViewCount ?? selectedFrames.count
                requireStrongObservationCoverage = false
            case let .imported(pairEvidence, mapping, conditioning):
                measuredPairGraph = try pairEvidence.pairGraphArtifact()
                try PairGraphEvidenceStore.validateWorkerExecution(pairEvidence, workerExecution: workerExecution)
                measuredMapping = mapping
                conditioningAnalysis = conditioning
                admittedViewCount = pairEvidence.admittedViewCount ?? selectedFrames.count
                requireStrongObservationCoverage = true
            }
            measuredMapping.attemptCount = mappingAttemptCount
            measuredMapping.fallbackReason = fallbackReason

            let canonicalModel = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
            try runner.requireTextSparseModelFiles(at: canonicalModel)
            if try ColmapTextModelNormalizer.normalizeImagesTxtIfNeeded(
                at: canonicalModel.appendingPathComponent("images.txt"), checkCancellation: runner.tooling.checkCancellation
            ) {
                emit(.stageLog(stage: .sfmMapping, line: "Normalized the published camera model before final verification.", isError: false))
            }
            let publishedConditioning = try runner.validatedConditionedGeometry(
                modelDirectory: canonicalModel,
                selectedFrames: selectedFrames,
                admittedViewCount: admittedViewCount,
                requireStrongObservationCoverage: requireStrongObservationCoverage
            )
            try runner.requirePublishedGeometry(publishedConditioning, matches: conditioningAnalysis, at: canonicalModel)
            try runner.persistMeasuredGeometryArtifact(
                metadata: &metadata, paths: paths, resolvedPlan: resolvedRunPlan, mapper: acceptedGeometry.mapperLabel,
                acceptedDa3ModelSubdirectory: acceptedGeometry.da3ModelSubdirectory,
                selectedFrames: selectedFrames, selectedFrameManifest: currentManifest,
                inputSnapshots: inputLease.validatedSnapshots(),
                peakMemoryBytes: peakBytes, pairGraph: measuredPairGraph, mapping: measuredMapping,
                workerExecution: workerExecution, acceptedAnalysis: publishedConditioning,
                currentMappingDurationSeconds: { self.stageTiming.elapsedSeconds(.sfmMapping) }
            )
            try writeCheckpoint(stage: .sfmMapping, progress: 1.0, message: "Camera mapping completed")
            runner.persistViewEvidence(
                paths: paths, selectedImageNames: selectedFrames.map(\.lastPathComponent),
                conditioning: publishedConditioning, emit: emit
            )
        }

        private func runDa3GeometryPipeline() async throws {
            let fm = FileManager.default
            let seedZero = paths.colmapSeedModelURL
            let sparseZero = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
            let da3ManifestURL = paths.da3CoverageManifestURL
            let da3Config = Da3SfmConfig(
                device: runner.da3DevicePreference(),
                modelSubdirectory: resolvedRunPlan.modelIdentifier,
                processResolution: resolvedRunPlan.geometryProcessResolution,
                maxPoints: runner.da3MaxPointsPreference(detailProfile: metadata.requestedRunOptions.detailProfile),
                cameraType: runner.da3CameraTypePreference(
                    detailProfile: metadata.requestedRunOptions.detailProfile,
                    capturePath: resolvedRunPlan.capturePath, lensProjection: resolvedRunPlan.lensProjection
                ),
                sharedCamera: shareCameraAcrossSelectedFrames,
                inputOrdering: resolvedRunPlan.inputOrdering,
                windowSize: max(4, resolvedRunPlan.chunkSize),
                windowOverlap: 0,
                coverageManifestPath: da3ManifestURL
            )

            func readDa3CoverageManifest() throws -> Da3CoverageManifest {
                guard fm.fileExists(atPath: da3ManifestURL.path) else {
                    emit(.stageLog(stage: currentStage, line: "DA3 coverage manifest was missing at \(da3ManifestURL.lastPathComponent).", isError: true))
                    throw PipelineError.outputMissing
                }
                let manifest: Da3CoverageManifest
                do { manifest = try Da3CoverageManifest.load(from: da3ManifestURL) }
                catch {
                    emit(.stageLog(stage: currentStage, line: "DA3 coverage manifest could not be decoded (\(error.localizedDescription)).", isError: true))
                    throw error
                }
                let issues = manifest.validationIssues(
                    selectedImageNames: selectedFrames.map(\.lastPathComponent),
                    expectedWindowSize: da3Config.windowSize, expectedWindowOverlap: da3Config.windowOverlap,
                    expectedInputOrdering: da3Config.inputOrdering, expectedProcessResolution: da3Config.processResolution,
                    expectedMaxPoints: da3Config.maxPoints, expectedCameraType: da3Config.cameraType,
                    expectedSharedCamera: da3Config.sharedCamera, expectedModelSubdirectory: da3Config.modelSubdirectory
                )
                if !issues.isEmpty {
                    emit(.stageLog(stage: currentStage, line: "DA3 coverage manifest was inconsistent: \(issues.joined(separator: "; ")).", isError: true))
                    throw PipelineError.outputMissing
                }
                guard let learnedPointCount = manifest.fusedSparsePointCount else { throw PipelineError.outputMissing }
                do {
                    try Da3LearnedPointInitializer.validate(
                        learnedPointsURL: seedZero.appendingPathComponent("learned_points3D.txt"),
                        expectedPointCount: learnedPointCount, maximumPointCount: da3Config.maxPoints
                    )
                    try PipelineRunner.requireDa3SeedCameraModel(at: seedZero, expectedCameraModel: da3Config.cameraType)
                } catch {
                    emit(.stageLog(stage: currentStage, line: "DA3 seed geometry was invalid (\(error.localizedDescription)).", isError: true))
                    throw error
                }
                emit(.stageLog(stage: currentStage, line: "DA3 coverage: \(manifest.summary).", isError: false))
                return manifest
            }

            if try shouldRunStage(.sfmFeatures) {
                currentStage = .sfmFeatures
                emit(.stageStarted(stage: .sfmFeatures))
                try writeCheckpoint(
                    stage: .sfmFeatures, progress: 0, message: "Depth Anything 3 SfM started",
                    details: .sfmFeatures(SfmFeaturesCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        imageCount: selectedFrames.count
                    ))
                )
                emit(.stageLog(stage: .sfmFeatures, line: "SfM backend: da3-mps.", isError: false))
                emit(.stageLog(
                    stage: .sfmFeatures,
                    line: "DA3 candidate: single batch, ordering=\(da3Config.inputOrdering.rawValue) model=\(da3Config.modelSubdirectory) device=\(da3Config.device) processRes=\(da3Config.processResolution) maxPoints=\(da3Config.maxPoints) sharedCamera=\(da3Config.sharedCamera) cameraType=\(da3Config.cameraType) views=\(da3Config.windowSize).",
                    isError: false
                ))
                runner.removeIfExists(paths.colmapDatabaseURL)
                try runner.resetDirectory(paths.colmapSeedURL)
                try runner.resetDirectory(paths.colmapSparseURL)
                try runner.resetDirectory(sparseZero)
                runner.removeIfExists(da3ManifestURL)

                let da3Log = ToolLogWriter(fileURL: paths.da3LogURL, toolName: "da3-mps")
                da3Log.beginSection(title: "sfm", metadata: [
                    "device": da3Config.device, "mode": "seed_refine", "images": paths.framesSelectedURL.path,
                    "processRes": "\(da3Config.processResolution)", "maxPoints": "\(da3Config.maxPoints)",
                    "sharedCamera": da3Config.sharedCamera ? "1" : "0", "cameraType": da3Config.cameraType,
                    "inputOrdering": da3Config.inputOrdering.rawValue, "windowSize": "\(da3Config.windowSize)",
                    "windowOverlap": "\(da3Config.windowOverlap)", "model": da3Config.modelSubdirectory,
                    "manifest": da3ManifestURL.path, "tool": runner.config.toolchain.da3.sfmTool.path,
                    "modelsDir": runner.config.toolchain.da3.models.path,
                ])
                emit(.stageLog(stage: .sfmFeatures, line: "DA3 tool log: \(paths.da3LogURL.lastPathComponent)", isError: false))
                emit(.stageLog(stage: .sfmFeatures, line: "DA3 coverage manifest: \(da3ManifestURL.lastPathComponent)", isError: false))
                emit(.stageProgress(stage: .sfmFeatures, fraction: 0.0, message: "Starting DA3 single-batch seed (\(selectedFrames.count) images)…"))
                try runLease.revalidateProjectRoot()
                try await runner.tooling.da3Sfm.run(
                    toolchain: runner.config.toolchain.da3, images: paths.framesSelectedURL, outSparse: seedZero, config: da3Config
                ) { line, isErr in
                    da3Log.append(stream: isErr ? "stderr" : "stdout", line: line)
                    let sanitized = PipelineRunner.sanitizeToolLogLine(line)
                    let effErr = PipelineRunner.normalizedToolLogIsError(sanitized, isError: isErr)
                    if PipelineRunner.shouldEmitToolLogLine(sanitized, isError: effErr) {
                        self.emit(.stageLog(stage: .sfmFeatures, line: sanitized, isError: effErr))
                    }
                }
                guard runner.sparseModelFilesExist(at: seedZero) else { throw PipelineError.outputMissing }
                _ = try readDa3CoverageManifest()
                if !fm.fileExists(atPath: paths.colmapDatabaseURL.path) {
                    fm.createFile(atPath: paths.colmapDatabaseURL.path, contents: Data())
                }
                try writeCheckpoint(
                    stage: .sfmFeatures, progress: 1.0, message: "DA3 aligned pose seed ready",
                    details: .sfmFeatures(SfmFeaturesCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        imageCount: selectedFrames.count
                    ))
                )
                try markStageComplete(.sfmFeatures)
                try stopIfRequested(after: .sfmFeatures)
            } else if runner.sparseModelFilesExist(at: seedZero), !fm.fileExists(atPath: paths.colmapDatabaseURL.path) {
                fm.createFile(atPath: paths.colmapDatabaseURL.path, contents: Data())
            }

            let seedManifest = try readDa3CoverageManifest()
            let imageNames = selectedFrames.map(\.lastPathComponent)
            let pairPlan = try ColmapPairEstimator.validatedDa3RefinementPairPlan(
                manifest: seedManifest, imageNames: imageNames, resolvedPlan: resolvedRunPlan
            )
            let pairPlanBinding = PairGraphPlanBinding(resolvedRunPlan)
            let restoredEvidence: PairGraphEvidence? = {
                guard fm.fileExists(atPath: paths.pairGraphEvidenceURL.path),
                      fm.fileExists(atPath: paths.workerExecutionURL.path) else { return nil }
                do {
                    let ev = try PairGraphEvidenceStore.loadVerifiedDa3Refinement(
                        from: paths.pairGraphEvidenceURL, expectedImageNames: imageNames,
                        expectedPlanBinding: pairPlanBinding, expectedPairPlan: pairPlan,
                        databaseURL: paths.colmapDatabaseURL, projectPaths: paths
                    )
                    let exec = try GeometryWorkerExecutionArtifactStore.load(
                        from: paths.workerExecutionURL, expectedBudget: resolvedRunPlan.geometryWorkerBudget, projectPaths: paths
                    )
                    try PairGraphEvidenceStore.validateDa3WorkerExecution(
                        ev, expectedPlanBinding: pairPlanBinding, expectedPairPlan: pairPlan, workerExecution: exec
                    )
                    return ev
                } catch {
                    if !(error is CancellationError) {
                        emit(.stageLog(stage: .sfmMatching, line: "Discarded incomplete DA3 matching evidence and restarted matching from FAISS.", isError: true))
                    }
                    return nil
                }
            }()

            if let restoredEvidence {
                matching.pendingResetMessage = nil
                matching.acceptedDa3PairGraphEvidence = restoredEvidence
                emit(.stageLog(stage: .sfmMatching, line: "Recovered verified DA3 image matches.", isError: false))
                try stopIfRequested(after: .sfmMatching)
            } else if try shouldRunStage(.sfmMatching) {
                try await runDa3MatchingStage(imageNames: imageNames, pairPlan: pairPlan, pairPlanBinding: pairPlanBinding)
            } else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }

            if try shouldRunStage(.sfmMapping) {
                completedMappingThisAttempt = true
                currentStage = .sfmMapping
                emit(.stageStarted(stage: .sfmMapping))
                guard runner.sparseModelFilesExist(at: seedZero) else { throw PipelineError.outputMissing }
                let refinementSeed = paths.colmapRefinementSeedModelURL
                defer { runner.removeIfExists(refinementSeed.deletingLastPathComponent()) }
                if try runner.prepareExternalRefinementSeed(
                    rawModelURL: seedZero, outputModelURL: refinementSeed, databaseURL: paths.colmapDatabaseURL,
                    checkCancellation: runner.tooling.checkCancellation
                ) {
                    emit(.stageLog(stage: .sfmMapping, line: "Prepared the DA3 refinement seed for the COLMAP feature database.", isError: false))
                }
                try writeCheckpoint(stage: .sfmMapping, progress: 0, message: "DA3 refinement started")
                try runLease.revalidateProjectRoot()
                let acceptance = try await runner.runSeededTriangulationMapping(
                    seedModelURL: refinementSeed, paths: paths, selectedFrames: selectedFrames,
                    capturePath: resolvedRunPlan.capturePath,
                    bundleOptions: ColmapBundleAdjustmentOptions(
                        maxNumIterations: resolvedRunPlan.refinementIterationLimit,
                        refineExtraParams: !["PINHOLE", "SIMPLE_PINHOLE"].contains(da3Config.cameraType)
                    ),
                    mapperLabel: "da3-refined", toolLogSectionTitle: "da3_refinement",
                    refinementLogNoun: "DA3 refinement", scoreLogLabel: "DA3 score",
                    beginMappingAttempt: { try self.runLease.revalidateProjectRoot(); return try self.beginMappingAttempt() },
                    currentMappingAttemptCount: { self.mappingAttemptCount },
                    prepareCanonicalTextCandidate: { try await self.prepareCanonicalTextCandidate(at: $0, mappingAttemptOrdinal: $1) },
                    emit: emit
                )
                guard let pairEvidence = matching.acceptedDa3PairGraphEvidence else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                acceptedGeometry = .da3(
                    modelSubdirectory: seedManifest.modelSubdirectory,
                    pairEvidence: pairEvidence,
                    mapping: acceptance.artifact,
                    conditioning: acceptance.conditioning
                )
                emit(.stageLog(stage: .sfmMapping, line: "DA3 aligned seed accepted after triangulation and bounded bundle adjustment.", isError: false))
            }
        }

        private func runDa3MatchingStage(
            imageNames: [String], pairPlan: ColmapPairPlan, pairPlanBinding: PairGraphPlanBinding
        ) async throws {
            currentStage = .sfmMatching
            emit(.stageStarted(stage: .sfmMatching))
            try writeCheckpoint(
                stage: .sfmMatching, progress: 0, message: "DA3 refinement matching started",
                details: .sfmMatching(SfmMatchingCheckpoint(
                    databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                    expectedPairs: nil, processedPairs: 0
                ))
            )
            let colmapToolLog = ToolLogWriter(fileURL: paths.colmapLogURL, toolName: "colmap")
            colmapToolLog.beginSection(title: "da3_refinement_matching", metadata: [
                "database": paths.colmapDatabaseURL.path,
                "images": paths.framesSelectedURL.path,
                "tool": runner.config.toolchain.colmap.path,
            ])
            let camEvidence = try PipelineRunner.colmapCameraGroupingEvidence(imageNames: imageNames, manifest: selectedFrameManifest)
            let camMode = PipelineRunner.colmapCameraGroupingMode(cameraGrouping: resolvedRunPlan.cameraGrouping, evidence: camEvidence)
            let reusesFeatures = (try? ColmapFeatureEvidenceStore.loadVerified(
                from: paths.colmapFeatureEvidenceURL, expectedImageNames: imageNames,
                expectedCameraEvidence: camEvidence, expectedCameraGroupingMode: camMode,
                expectedCameraInitializationReceipt: featureCameraInitialization,
                databaseURL: paths.colmapDatabaseURL, projectPaths: paths
            )) != nil
            if reusesFeatures {
                emit(.stageProgress(stage: .sfmMatching, fraction: 0.40, message: "Resuming image matching…"))
            } else {
                try workerExecutionRecorder.invalidate(startingAt: .sfmFeatures)
                for url in [
                    paths.colmapDatabaseURL,
                    URL(fileURLWithPath: paths.colmapDatabaseURL.path + "-wal"),
                    URL(fileURLWithPath: paths.colmapDatabaseURL.path + "-shm"),
                    URL(fileURLWithPath: paths.colmapDatabaseURL.path + "-journal"),
                    paths.colmapFeatureEvidenceURL,
                ] { try runner.removeItemIfPresent(url) }
                emit(.stageProgress(stage: .sfmMatching, fraction: 0.02, message: "Extracting local features…"))
                try runLease.revalidateProjectRoot()
                try await runner.tooling.colmap.runFeatureExtractor(
                    colmapPath: runner.config.toolchain.colmap, database: paths.colmapDatabaseURL,
                    imagePath: paths.framesSelectedURL, maxImageSize: resolvedRunPlan.colmapMaximumImageDimension,
                    cameraInitialization: featureCameraInitialization, options: colmapExtractOptions
                ) { line, isErr in colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line) }
                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                try ColmapFeatureDatabaseIdentityVerifier.verify(databaseURL: paths.colmapDatabaseURL, expectedImageNames: imageNames)
                let camReceipt = try ColmapCameraGroupingStore.normalize(
                    databaseURL: paths.colmapDatabaseURL, selectedImages: camEvidence, mode: camMode
                )
                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                try ColmapFeatureEvidenceStore.save(
                    ColmapFeatureEvidence(
                        selectedFramesDigest: try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: imageNames, projectPaths: paths),
                        imageNames: imageNames,
                        featureDatabaseDigest: try ColmapDatabaseDigester.digests(at: paths.colmapDatabaseURL).feature,
                        cameraGroupingReceipt: camReceipt, cameraInitializationReceipt: featureCameraInitialization
                    ),
                    to: paths.colmapFeatureEvidenceURL, projectPaths: paths
                )
            }
            runner.logKeypointStats(database: paths.colmapDatabaseURL, stage: .sfmMatching, emit: emit)
            try workerExecutionRecorder.invalidate(startingAt: .sfmMatching)
            try runner.removeItemIfPresent(paths.pairGraphEvidenceURL)
            try runner.removeItemIfPresent(paths.pairGraphRecoveryURL)
            if matching.pendingResetMessage != nil { try resetMatchingIfNeeded() }
            else { try ColmapDatabaseMatchStore.clearMatchingResults(at: paths.colmapDatabaseURL) }

            let matchListURL = paths.colmapSeedURL.appendingPathComponent("match_pairs.txt")
            try pairPlan.serializedData.write(to: matchListURL, options: .atomic)
            guard pairPlan.validates(try Data(contentsOf: matchListURL)) else { throw PipelineError.outputMissing }
            emit(.stageLog(stage: .sfmMatching, line: "DA3 refinement pair plan: \(pairPlan.localPairCount) local + \(pairPlan.loopRevisitPairCount) loop, sha256 \(pairPlan.sha256).", isError: false))

            var matchOpts = colmapMatchOptions!
            matchOpts.descriptorMatcher = .faiss
            try runLease.revalidateProjectRoot()
            let exec = try await runner.runDa3MatchesImporterWithOneShotExactRecovery(
                database: paths.colmapDatabaseURL, matchListPath: matchListURL, pairPlan: pairPlan,
                randomSeed: resolvedRunPlan.runSeed, options: matchOpts,
                onLog: { line, isErr in colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line) },
                emit: emit,
                onExactRecovery: { _ in
                    self.colmapMatchOptions.descriptorMatcher = .exact
                    self.recordMappingFallback("exact descriptor matching")
                }
            )
            let evidence = PairGraphEvidence(
                selectedFramesDigest: try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: imageNames, projectPaths: paths),
                imageNames: imageNames, pairingPolicy: resolvedRunPlan.pairingPolicy, planBinding: pairPlanBinding,
                attempts: exec.attempts,
                acceptedInspection: exec.acceptedInspection,
                matchingDurationSeconds: exec.matchingDurationSeconds,
                fallbackReasons: mappingFallbackReasons
            )
            let workerExec = try workerExecutionRecorder.validatedArtifact()
            try PairGraphEvidenceStore.validateDa3WorkerExecution(
                evidence, expectedPlanBinding: pairPlanBinding, expectedPairPlan: pairPlan, workerExecution: workerExec
            )
            try PairGraphEvidenceStore.saveDa3Refinement(
                evidence, expectedPlanBinding: pairPlanBinding, expectedPairPlan: pairPlan,
                to: paths.pairGraphEvidenceURL, projectPaths: paths
            )
            let published = try PairGraphEvidenceStore.loadVerifiedDa3Refinement(
                from: paths.pairGraphEvidenceURL, expectedImageNames: imageNames,
                expectedPlanBinding: pairPlanBinding, expectedPairPlan: pairPlan,
                databaseURL: paths.colmapDatabaseURL, projectPaths: paths
            )
            try PairGraphEvidenceStore.validateDa3WorkerExecution(
                published, expectedPlanBinding: pairPlanBinding, expectedPairPlan: pairPlan, workerExecution: workerExec
            )
            matching.acceptedDa3PairGraphEvidence = published
            try writeCheckpoint(
                stage: .sfmMatching, progress: 1.0, message: "DA3 refinement matching completed",
                details: .sfmMatching(SfmMatchingCheckpoint(
                    databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                    expectedPairs: pairPlan.pairs.count, processedPairs: exec.acceptedInspection.attemptedPairCount
                ))
            )
            try markStageComplete(.sfmMatching)
            try persistGeometryRecovery()
            try stopIfRequested(after: .sfmMatching)
        }

        private func resetMatchingIfNeeded() throws {
            guard let message = matching.pendingResetMessage else { return }
            try ColmapDatabaseMatchStore.clearMatchingResults(at: paths.colmapDatabaseURL)
            matching.pendingResetMessage = nil
            emit(.stageLog(stage: .sfmMatching, line: message, isError: false))
        }

        private func runClassicalGeometryPipeline(
            importedCameraExpectations: ImportedPoseCameraExpectations?,
            geometryMemorySampler: GeometryMemorySampler
        ) async throws {
            let selectedImageNames = selectedFrames.map(\.lastPathComponent)
            let selectedPairGroups = try PipelineRunner.colmapPairGroups(imageNames: selectedImageNames, manifest: selectedFrameManifest)
            let state = ClassicalSfmState(
                session: self, selectedImageNames: selectedImageNames, selectedPairGroups: selectedPairGroups,
                importedCameraExpectations: importedCameraExpectations, geometryMemorySampler: geometryMemorySampler
            )
            try await state.run()
        }

        private func runTrainSplatStage() async throws {
            currentStage = .trainSplat
            emit(.stageStarted(stage: .trainSplat))
            let detailProfile = metadata.effectiveDetailProfile
            try writeCheckpoint(
                stage: .trainSplat, progress: 0, message: "Splat training started",
                details: .trainSplat(TrainSplatCheckpoint(progressStep: nil, progressTotal: resolvedRunPlan.trainerIterationLimit))
            )
            try paths.ensureMutableTrainingDirectories()
            var savedTraining: TrainingArtifact?
            if FileManager.default.fileExists(atPath: paths.trainingManifestURL.path),
               let artifact = try? TrainingArtifactStore.load(from: paths.trainingManifestURL, projectPaths: paths),
               artifact.completionStatus == .checkpointed {
                let recovered = try runLease.withLockedProjectRootDescriptor { descriptor in
                    try MsplatCheckpointValidator.recoverResumeArtifact(paths: paths, projectRootDescriptor: descriptor, artifact: artifact)
                }
                let candidate = recovered ?? artifact
                if !runner.config.restartIncompatibleTraining,
                   candidate.detailProfile == detailProfile,
                   candidate.iterationLimit == resolvedRunPlan.trainerIterationLimit,
                   candidate.plateauWindow == resolvedRunPlan.plateauWindow,
                   candidate.cameraOrderSeed == resolvedRunPlan.runSeed {
                    savedTraining = candidate
                }
            }
            if let ceiling = metadata.trainingMemoryRetryBudgetBytes,
               metadata.trainingMemoryRetrySourceBudgetBytes == nil,
               let oldBudget = savedTraining?.memoryBudgetBytes, oldBudget < ceiling {
                metadata.trainingMemoryRetrySourceBudgetBytes = oldBudget
                lastDurableMetadata = try runner.persistBoundMetadata(
                    metadata, paths: paths, runLease: runLease, operation: .checkpoint, stage: .trainSplat
                )
            }
            if savedTraining != nil || metadata.trainingMemoryRecovery != nil {
                _ = try runner.trainingAdmission(
                    metadata: metadata, plan: resolvedRunPlan, hardware: detectedHardware,
                    checkpoint: savedTraining
                )
            }
            emit(.stageProgress(stage: .trainSplat, fraction: -1.0, message: "Checking photos"))
            let geometryArtifact = try GeometryArtifactStore.load(
                from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input
            )
            try runLease.revalidateProjectRoot()
            let preparedDataset = try await runner.prepareMsplatDataset(
                paths: paths, maxImageSize: resolvedRunPlan.maximumImageDimension,
                geometryArtifact: geometryArtifact, checkpointForDatasetReuse: savedTraining,
                verifiedSelectedFrameIdentities: verifiedSelectedFrameIdentities,
                progress: { _, msg in self.emit(.stageProgress(stage: .trainSplat, fraction: -1.0, message: msg)) }
            )
            let datasetURL = preparedDataset.url
            let datasetIdentity = preparedDataset.identity
            let datasetDerivation = preparedDataset.derivation
            let outputURL = paths.msplatOutputURL
            emit(.stageProgress(stage: .trainSplat, fraction: -1.0, message: "Training model with msplat"))

            let msplatToolLog = ToolLogWriter(fileURL: paths.msplatLogURL, toolName: "msplat")
            let msplatPath = runner.msplatToolPath()
            let msplatMetallibPath = runner.msplatMetallibPath()
            msplatToolLog.beginSection(title: "train", metadata: [
                "dataset": datasetURL.path, "output": outputURL.path, "tool": msplatPath.path,
            ])
            let cameraOrderSeed = resolvedRunPlan.runSeed
            var resume: (artifact: TrainingArtifact, checkpoint: MsplatCheckpointReceipt)?
            do {
                if runner.config.restartIncompatibleTraining {
                    let saved = try TrainingArtifactStore.load(from: paths.trainingManifestURL, projectPaths: paths)
                    guard saved.datasetDerivation.sourceGeometryManifestSHA256 == datasetDerivation.sourceGeometryManifestSHA256 else {
                        throw MsplatTrainerChangedError()
                    }
                    _ = try MsplatCheckpointValidator.validateResume(checkpointURL: paths.msplatCheckpointURL, artifact: saved)
                    try Task.checkCancellation()
                    let archive = try runLease.withLockedProjectRootDescriptor { descriptor in
                        try TrainingArtifactStore.archiveCheckpointedPayload(
                            paths: paths, projectRootDescriptor: descriptor, operations: runner.tooling.trainingFilesystemOperations
                        )
                    }
                    emit(.stageLog(
                        stage: .trainSplat,
                        line: "Kept incompatible training checkpoint in \(archive). Starting training again with the saved camera solve.",
                        isError: false
                    ))
                    resume = nil
                } else {
                    resume = try runner.validatedMsplatResume(
                        paths: paths, profile: detailProfile, cameraOrderSeed: cameraOrderSeed,
                        resolvedPlan: resolvedRunPlan, datasetIdentity: datasetIdentity, datasetDerivation: datasetDerivation
                    )
                }
            } catch let validationError as MsplatCheckpointValidationError
                where !runner.config.restartIncompatibleTraining && !preparedDataset.reusedCheckpointDataset {
                emit(.stageLog(
                    stage: .trainSplat,
                    line: "Saved training state could not be validated; restarting from reconstructed cameras. \(validationError.localizedDescription)",
                    isError: true
                ))
                let persisted = try runner.loadBoundMetadata(runLease: runLease)
                try runLease.withLockedProjectRootDescriptor { descriptor in
                    try TrainingArtifactStore.discardCheckpointedPayload(
                        paths: paths, projectRootDescriptor: descriptor, operations: runner.tooling.trainingFilesystemOperations
                    )
                }
                metadata = persisted
                resume = nil
            }

            var completedResult: MsplatTrainingResult?
            var completedAdmission: TrainingResourceAdmission?
            while completedResult == nil {
                try paths.ensureMutableTrainingDirectories()
                let (resourceAdmission, admittedBudget) = try runner.trainingAdmission(
                    metadata: metadata, plan: resolvedRunPlan, hardware: detectedHardware,
                    checkpoint: resume?.artifact
                )
                if let resume {
                    try Task.checkCancellation()
                    try runLease.withLockedProjectRootDescriptor { descriptor in
                        try MsplatCheckpointValidator.recordResumeTransition(
                            paths: paths, projectRootDescriptor: descriptor, artifact: resume.artifact,
                            msplatPath: msplatPath, metallibPath: msplatMetallibPath,
                            memoryBudgetBytes: admittedBudget, resourceAdmission: resourceAdmission
                        )
                    }
                }
                emit(.stageLog(
                    stage: .trainSplat,
                    line: "Training admitted \(ByteCountFormatter.string(fromByteCount: admittedBudget, countStyle: .memory)) from current unified-memory capacity.",
                    isError: false
                ))

                let previewPermit: TrainingPreviewPermit = runner.config.trainingPreviewPolicy == .enabled
                    ? TrainingPreviewAdmissionPolicy.evaluate(
                        admission: resourceAdmission, admittedTrainerBytes: admittedBudget,
                        physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                        memoryPressure: resourceAdmission.observation.memoryPressure
                    )
                    : .refused(.insufficientSurplus)
                let previewURL = previewPermit.isGranted ? paths.msplatPreviewURL : nil
                if runner.config.trainingPreviewPolicy == .enabled, let refusal = previewPermit.refusal {
                    emit(.stageLog(stage: .trainSplat, line: "Live preview withheld this run (\(refusal.rawValue)); training is unaffected.", isError: false))
                    emit(.trainingPreviewWithheld(reason: refusal.rawValue))
                }
                try? runner.removeTrainingPreviewPayload(paths: paths)

                let telemetry = TrainingTelemetryRecorder(
                    paths: paths, inputDigest: datasetIdentity.inputDigest, geometryDigest: datasetIdentity.geometryDigest,
                    iterationLimit: resolvedRunPlan.trainerIterationLimit, continuing: resume != nil
                )
                defer { if completedResult == nil { telemetry.flush() } }
                do {
                    try runLease.revalidateProjectRoot()
                    // Checkpoints already contain the fitted scales and rotations.
                    let sfmFisherPath = resume == nil ? geometryArtifact.pointFisher(in: paths)?.url : nil
                    try Task.checkCancellation()

                    let result = try await runner.tooling.msplat.runTrain(
                        msplatPath: msplatPath, metallibPath: msplatMetallibPath,
                        datasetPath: datasetURL, outputPath: outputURL, expectedIdentity: datasetIdentity,
                        sfmFisherPath: sfmFisherPath, checkpointPath: paths.msplatCheckpointURL,
                        resumeFrom: resume == nil ? nil : paths.msplatCheckpointURL,
                        savedCheckpoint: resume?.checkpoint, profile: detailProfile, seed: cameraOrderSeed,
                        iterationLimit: resolvedRunPlan.trainerIterationLimit, plateauWindow: resolvedRunPlan.plateauWindow,
                        memoryBudgetBytes: admittedBudget, previewPath: previewURL,
                        onProgress: { progress in
                            telemetry.record(progress)
                            self.emit(.trainingTelemetry(sample: TrainingProgressSample(progress)))
                            let fraction = Double(progress.iteration) / Double(progress.iterationLimit)
                            self.emit(.stageProgress(
                                stage: .trainSplat, fraction: fraction,
                                message: "Training splat, \(progress.iteration.formatted()) of \(progress.iterationLimit.formatted())"
                            ))
                        },
                        onCheckpoint: { receipt in
                            do {
                                try self.runner.persistMsplatCheckpoint(
                                    receipt, profile: detailProfile, cameraOrderSeed: cameraOrderSeed,
                                    resolvedPlan: self.resolvedRunPlan, resourceAdmission: resourceAdmission,
                                    datasetIdentity: datasetIdentity, datasetDerivation: datasetDerivation, paths: self.paths
                                )
                            } catch {
                                self.emit(.stageLog(
                                    stage: .trainSplat,
                                    line: "Could not record an intermediate training checkpoint: \(error.localizedDescription)",
                                    isError: true
                                ))
                            }
                        },
                        onRasterFallback: { fallback in
                            self.emit(.stageLog(
                                stage: .trainSplat,
                                line: "Exact raster fallback \(fallback.fallbackCount): \(fallback.intersectionCount.formatted()) intersections, \(ByteCountFormatter.string(fromByteCount: fallback.allocationBytes, countStyle: .memory)).",
                                isError: false
                            ))
                        },
                        onPreview: { receipt in
                            guard let previewURL else { return }
                            self.emit(.trainingPreviewPublished(
                                url: previewURL, iteration: receipt.iteration,
                                publication: receipt.publication, sceneBounds: receipt.sceneBounds
                            ))
                        },
                        onPreviewDisabled: { reason in
                            if previewURL != nil { self.emit(.trainingPreviewDisabled(reason: reason)) }
                        },
                        onLog: { line, isErr in
                            msplatToolLog.append(stream: isErr ? "stderr" : "stdout", line: line)
                            let trimmed = PipelineRunner.sanitizeToolLogLine(PipelineRunner.stripAnsiCodes(line))
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            let effErr = isErr && PipelineRunner.looksLikeErrorishLine(trimmed.lowercased())
                            if PipelineRunner.shouldEmitToolLogLine(trimmed, isError: effErr) {
                                self.emit(.stageLog(stage: .trainSplat, line: trimmed, isError: effErr))
                            }
                        }
                    )
                    telemetry.finish(holdout: result.holdoutEvaluation)
                    if let holdout = result.holdoutEvaluation { emit(.trainingHoldoutEvaluated(evaluation: holdout)) }
                    completedResult = result
                    completedAdmission = resourceAdmission
                } catch let rejection as MsplatResumeRejected where resume != nil {
                    if rejection.reason == .trainerChanged || preparedDataset.reusedCheckpointDataset {
                        throw MsplatTrainerChangedError()
                    }
                    emit(.stageLog(
                        stage: .trainSplat,
                        line: "Saved training state no longer matches this run; restarting from reconstructed cameras. \(rejection.localizedDescription)",
                        isError: true
                    ))
                    let persisted = try runner.loadBoundMetadata(runLease: runLease)
                    try runLease.withLockedProjectRootDescriptor { descriptor in
                        try TrainingArtifactStore.discardCheckpointedPayload(
                            paths: paths, projectRootDescriptor: descriptor, operations: runner.tooling.trainingFilesystemOperations
                        )
                    }
                    metadata = persisted
                    resume = nil
                } catch let interruption as MsplatTrainingInterrupted {
                    if interruption.checkpoint.generation == resume?.checkpoint.generation { throw CancellationError() }
                    try runner.persistMsplatCheckpoint(
                        interruption.checkpoint, profile: detailProfile, cameraOrderSeed: cameraOrderSeed,
                        resolvedPlan: resolvedRunPlan, resourceAdmission: resourceAdmission,
                        datasetIdentity: datasetIdentity, datasetDerivation: datasetDerivation, paths: paths
                    )
                    metadata = try runner.loadBoundMetadata(runLease: runLease)
                    throw CancellationError()
                }
            }

            guard let trainingResult = completedResult, let trainingAdmission = completedAdmission else {
                throw PipelineError.outputMissing
            }
            emit(.stageProgress(stage: .trainSplat, fraction: -1.0, message: "Checking trained splat"))
            let outputEvidence: ValidatedPlyArtifactEvidence
            do {
                outputEvidence = try ProjectArtifactValidator.validatedPlyEvidence(at: outputURL)
            } catch {
                throw PipelineError.outputMissing
            }
            let verifiedDerivation = try runner.currentMsplatDatasetDerivation(
                paths: paths, geometryArtifact: geometryArtifact, recorded: datasetDerivation.preparationKind,
                maxImageSize: resolvedRunPlan.maximumImageDimension
            )
            guard verifiedDerivation == datasetDerivation else {
                throw GeometryArtifactStore.Error.artifactDigestMismatch("training dataset")
            }
            let completedArtifact = try runner.persistMsplatCompletion(
                trainingResult, profile: detailProfile, cameraOrderSeed: cameraOrderSeed,
                resolvedPlan: resolvedRunPlan, resourceAdmission: trainingAdmission,
                datasetIdentity: datasetIdentity, datasetDerivation: datasetDerivation, paths: paths,
                verifiedOutputEvidence: outputEvidence
            )
            if let measuredBounds = completedArtifact.sceneBounds,
               !SplatSceneBoundsCalculator.matches(trainingResult.sceneBounds, measuredBounds) {
                emit(.stageLog(
                    stage: .trainSplat,
                    line: "Trainer-reported scene bounds differed from the validated PLY; the host measurement was retained.",
                    isError: false
                ))
            }
            metadata = try runner.loadBoundMetadata(runLease: runLease)
            metadata.trainingMemoryRecovery = nil
            metadata.trainingMemoryRetrySourceBudgetBytes = nil
            try writeCheckpoint(
                stage: .trainSplat, progress: 1.0, message: "msplat training completed",
                details: .trainSplat(TrainSplatCheckpoint(progressStep: trainingResult.completedIteration, progressTotal: trainingResult.iterationLimit))
            )
            try markStageComplete(.trainSplat)
            try stopIfRequested(after: .trainSplat)
        }

        private final class ClassicalSfmState: @unchecked Sendable {
            private enum MatchingRecoveryPhase: Equatable {
                case fresh
                case resumingPolicy(sidecarRecovered: Bool)
                case resumingExact
                case resumingTerminalExactInspection
                case recoveredAcceptedExact
                case restartingAfterInvalidState

                var forcesMatchingRun: Bool {
                    switch self {
                    case .resumingPolicy, .resumingExact, .resumingTerminalExactInspection, .restartingAfterInvalidState:
                        true
                    case .fresh, .recoveredAcceptedExact:
                        false
                    }
                }
            }

            unowned let s: RunSession
            let selectedImageNames: [String]
            let selectedPairGroups: [ColmapPairGroup]
            let importedCameraExpectations: ImportedPoseCameraExpectations?
            let geometryMemorySampler: GeometryMemorySampler

            var selectedFramesDigestCache: String?
            private var recoveryPhase: MatchingRecoveryPhase

            init(
                session: RunSession,
                selectedImageNames: [String],
                selectedPairGroups: [ColmapPairGroup],
                importedCameraExpectations: ImportedPoseCameraExpectations?,
                geometryMemorySampler: GeometryMemorySampler
            ) {
                self.s = session
                self.selectedImageNames = selectedImageNames
                self.selectedPairGroups = selectedPairGroups
                self.importedCameraExpectations = importedCameraExpectations
                self.geometryMemorySampler = geometryMemorySampler
                let isResumingPolicy =
                    (session.restoredGeometryRecovery?.activeBackend == .colmap
                        || session.restoredGeometryRecovery?.activeBackend == .importedPoses)
                    && session.restoredGeometryRecovery?.pendingPairRecoveryLevel != nil
                self.recoveryPhase = isResumingPolicy ? .resumingPolicy(sidecarRecovered: false) : .fresh
            }

            private var runner: PipelineRunner { s.runner }
            private var paths: ProjectPaths { s.paths }
            private var resolvedRunPlan: ResolvedRunPlan { s.resolvedRunPlan }

            func run() async throws {
                try reconcileRecoverySidecars()

                // colmap recovery ladder: GPU SIFT -> CPU fallback, FAISS failure -> exact matcher,
                // sparse retrieval drops -> widen pair level, still fragmented -> salvage dominant component
                var forceSfMRun = false
                var forceMatchingRun = false
                sfmAttemptLoop: while true {
                    while true {
                        do {
                            if !forceMatchingRun { try await runFeatures(force: forceSfMRun) }
                            try await runMatching(force: forceSfMRun || forceMatchingRun)
                            forceMatchingRun = false
                            forceSfMRun = false
                            if s.didRetryWithCpu {
                                s.emit(.stageLog(stage: .sfmMatching, line: "Retry on CPU succeeded.", isError: false))
                            }
                            break
                        } catch {
                            if error is CancellationError { throw error }
                            if s.retainedPartialScene != nil || s.publishedPartialWorkerExecution != nil { throw error }
                            try Task.checkCancellation()
                            if try retryWithCpuIfNeeded(error) {
                                forceSfMRun = s.currentStage == .sfmFeatures
                                forceMatchingRun = s.currentStage == .sfmMatching
                                continue
                            }
                            if !s.didRetryWithExactMatcher, let sourcePlan = s.matching.latestPreparedPairPlan,
                               let reason = DescriptorMatcherRecoveryPolicy.reason(
                                   for: error, currentMatcher: s.colmapMatchOptions.descriptorMatcher, scheduledPairCount: sourcePlan.pairs.count
                               ) {
                                s.colmapMatchOptions.descriptorMatcher = .exact
                                s.matching.attemptMode = .sameScheduleExact(sourcePlan, reason)
                                s.recordMappingFallback("exact descriptor matching")
                                try persistAttemptRecoveryIntent(
                                    mode: s.matching.attemptMode, activePlan: sourcePlan, activeRetrieval: s.matching.latestPreparedRetrievalEvidence
                                )
                                try runner.resetDirectory(paths.colmapSparseURL)
                                s.matching.acceptedPairGraphEvidence = nil
                                s.emit(.stageLog(stage: .sfmMatching, line: "FAISS matching failed (\(reason.rawValue)); preserving features and retrying with exact matching.", isError: true))
                                runner.emitColmapRetryDiagnostics(error, stage: .sfmMatching, emit: s.emit)
                                forceSfMRun = false; forceMatchingRun = true
                                continue
                            }
                            if let retrievalFailure = error as? VocabularyRetrievalExecutionFailure {
                                if try advancePairRecovery("Image retrieval could not run") {
                                    runner.emitColmapRetryDiagnostics(retrievalFailure.underlying, stage: .sfmMatching, emit: s.emit)
                                    forceSfMRun = false; forceMatchingRun = true
                                    continue
                                }
                                throw retrievalFailure.underlying
                            }
                            if error is DisconnectedVocabularyRetrievalEvidence {
                                if try advancePairRecovery("Image retrieval did not connect the scheduled pair graph") {
                                    runner.emitColmapRetryDiagnostics(error, stage: .sfmMatching, emit: s.emit)
                                    forceSfMRun = false; forceMatchingRun = true
                                    continue
                                }
                                let exec = try s.workerExecutionRecorder.validatedArtifact()
                                throw try CaptureRetrievalConnectionFailure(
                                    pairingPolicy: resolvedRunPlan.pairingPolicy,
                                    selectedViewCount: s.selectedFrames.count,
                                    attempts: exec.rejectedVocabularyRetrievalInvocations
                                )
                            }
                            let pairPlanningError = error as? ColmapPairPlanningError
                            if pairPlanningError == .repeatedAttempt,
                               try advancePairRecovery("Image retrieval repeated the previous pair graph") {
                                forceSfMRun = false; forceMatchingRun = true
                                continue
                            }
                            if (pairPlanningError == .disconnectedPairSchedule || pairPlanningError == .disconnectedVerifiedGraph),
                               try advancePairRecovery("Image matching did not produce a connected graph") {
                                runner.emitColmapRetryDiagnostics(error, stage: .sfmMatching, emit: s.emit)
                                forceSfMRun = false; forceMatchingRun = true
                                continue
                            }
                            if !s.didRetryWithExactMatcher, s.colmapMatchOptions.descriptorMatcher == .faiss,
                               pairPlanningError == .disconnectedVerifiedGraph,
                               PipelineRunner.nextPairRecoveryLevel(
                                   after: s.matching.recoveryLevel, imageCount: s.selectedFrames.count, pairingPolicy: resolvedRunPlan.pairingPolicy
                               ) == nil,
                               let sourcePlan = s.matching.latestCompletedPairPlan,
                               let exactReason = DescriptorMatcherRecoveryPolicy.reasonForRejectedGeometry(
                                   currentMatcher: s.colmapMatchOptions.descriptorMatcher,
                                   exhaustedFaissRetries: true, scheduledPairCount: sourcePlan.pairs.count
                               ) {
                                let nextMode = PairAttemptMode.sameScheduleExact(sourcePlan, exactReason)
                                s.colmapMatchOptions.descriptorMatcher = .exact
                                s.matching.attemptMode = nextMode
                                s.recordMappingFallback("exact descriptor matching")
                                try persistAttemptRecoveryIntent(
                                    mode: nextMode, activePlan: nextMode.planOverride ?? sourcePlan,
                                    activeRetrieval: s.matching.latestPreparedRetrievalEvidence
                                )
                                s.matching.acceptedPairGraphEvidence = nil
                                s.emit(.stageLog(stage: .sfmMatching, line: "The densest FAISS schedule did not pass. Retrying that complete schedule with exact descriptor matching.", isError: true))
                                forceSfMRun = false; forceMatchingRun = true
                                continue
                            }
                            if pairPlanningError == .disconnectedVerifiedGraph,
                               let pendingRejection = s.matching.pendingRejection {
                                let rejected = pendingRejection.inspection
                                if rejected.hasViableDominantVerifiedComponent,
                                   let lastIdx = s.matching.pairGraphAttempts.indices.last,
                                   s.matching.pairGraphAttempts[lastIdx].artifact.outcome == .rejected {
                                    s.matching.pairGraphAttempts[lastIdx].artifact.outcome = .completed
                                    let acceptedAttemptNum = s.matching.pairGraphAttempts[lastIdx].artifact.attemptNumber
                                    s.matching.pendingRejection = nil
                                    s.emit(.stageLog(
                                        stage: .sfmMatching,
                                        line: PipelineRunner.dominantComponentContinuationLine(
                                            componentViewCounts: rejected.verifiedGraph.components.map(\.count).sorted(by: >),
                                            selectedViewCount: s.selectedFrames.count
                                        ),
                                        isError: true
                                    ))
                                    try finalizeAcceptedPairGraph(rejected, acceptedAttemptNumber: acceptedAttemptNum)
                                    forceSfMRun = false; forceMatchingRun = false
                                    break
                                }
                                throw pendingRejection.captureFailure
                            }
                            throw error
                        }
                    }

                    try Task.checkCancellation()
                    let shouldRunMapping = try s.shouldRunStage(.sfmMapping)
                    if shouldRunMapping, resolvedRunPlan.geometryBackend == .importedPoses {
                        try await runImportedPoseMapping()
                        break sfmAttemptLoop
                    } else if shouldRunMapping {
                        if try await runColmapMappingAttempt() {
                            break sfmAttemptLoop
                        }
                        s.suspendStageTimingForRetry(.sfmMapping)
                        forceSfMRun = false
                        forceMatchingRun = true
                        continue sfmAttemptLoop
                    }
                    break sfmAttemptLoop
                }
            }

            private func selectedFramesDigest() throws -> String {
                if let cached = selectedFramesDigestCache { return cached }
                let digest = try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: selectedImageNames, projectPaths: paths)
                selectedFramesDigestCache = digest
                return digest
            }

            private func persistRecoveryIntentForCurrentAttempt(
                mode: PairAttemptMode,
                activePlan: ColmapPairPlan,
                activeRetrieval: PairGraphRetrievalAttemptEvidence?
            ) throws {
                if s.colmapMatchOptions.descriptorMatcher == .exact, let exactReason = mode.exactRecoveryReason {
                    try persistPairRecoveryIntent(
                        mode: .terminalExact, exactRecoveryReason: exactReason,
                        activePlan: activePlan, activeRetrieval: activeRetrieval
                    )
                } else if mode.isPolicyRecovery, s.colmapMatchOptions.descriptorMatcher == .faiss {
                    try persistPairRecoveryIntent(mode: .policy, activePlan: activePlan, activeRetrieval: activeRetrieval)
                } else {
                    try persistAttemptRecoveryIntent(mode: mode, activePlan: activePlan, activeRetrieval: activeRetrieval)
                }
            }

            private func persistAttemptRecoveryIntent(
                mode: PairAttemptMode, activePlan: ColmapPairPlan, activeRetrieval: PairGraphRetrievalAttemptEvidence? = nil
            ) throws {
                if mode.isPolicyRecovery, s.matching.pairGraphAttempts.isEmpty { return }
                try persistPairRecoveryIntent(
                    mode: mode.isPolicyRecovery ? .policy : .sameScheduleExact,
                    exactRecoveryReason: mode.exactRecoveryReason,
                    activePlan: activePlan, activeRetrieval: activeRetrieval
                )
            }

            private func persistPairRecoveryIntent(
                mode: PairGraphRecoveryMode,
                exactRecoveryReason: DescriptorMatcherRecoveryReason? = nil,
                activePlan: ColmapPairPlan,
                activeRetrieval: PairGraphRetrievalAttemptEvidence? = nil,
                phase: PairGraphRecoveryPhase = .matching
            ) throws {
                s.metadata.checkpoint = PipelineCheckpoint(
                    stage: .sfmMatching, updatedAt: Date(), progressFraction: 0,
                    message: "Image matching recovery pending",
                    inputReceiptDigest: s.runtimeInputReceiptDigest,
                    details: .sfmMatching(SfmMatchingCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        expectedPairs: phase == .matching ? activePlan.pairs.count : nil,
                        processedPairs: 0
                    ))
                )
                let state = PairGraphRecoveryState(
                    selectedFramesDigest: try selectedFramesDigest(),
                    imageNames: selectedImageNames, groups: selectedPairGroups,
                    pairingPolicy: resolvedRunPlan.pairingPolicy, planBinding: PairGraphPlanBinding(resolvedRunPlan),
                    mode: mode, exactRecoveryReason: exactRecoveryReason,
                    computeMode: s.colmapMatchOptions.useGPU ? .gpu : .cpu, phase: phase,
                    activeRecoveryLevel: s.matching.recoveryLevel.artifactValue,
                    activePlan: activePlan, activeRetrieval: activeRetrieval, attempts: s.matching.pairGraphAttempts,
                    matchingDurationSeconds: s.matching.durationSeconds, fallbackReasons: s.mappingFallbackReasons
                )
                try PairGraphRecoveryStore.save(state, to: paths.pairGraphRecoveryURL, projectPaths: paths)
                try s.persistGeometryRecovery(pendingPairRecoveryLevel: s.matching.recoveryLevel.artifactValue)
            }

            private func resetPairRecoveryState(message: String, logLine: String, removeRecoveryFile: Bool) throws {
                if removeRecoveryFile { try runner.removeItemIfPresent(paths.pairGraphRecoveryURL) }
                try runner.removeItemIfPresent(paths.pairGraphEvidenceURL)
                try s.workerExecutionRecorder.invalidate(startingAt: .sfmMatching)
                s.matching.reset(pendingResetMessage: message)
                s.colmapMatchOptions.descriptorMatcher = resolvedRunPlan.normalDescriptorMatcher
                recoveryPhase = .restartingAfterInvalidState
                try s.persistGeometryRecovery()
                s.emit(.stageLog(stage: .sfmMatching, line: logLine, isError: true))
            }

            private func reconcileRecoverySidecars() throws {
                let fm = FileManager.default
                let recoveryExists = fm.fileExists(atPath: paths.pairGraphRecoveryURL.path)
                    || ((try? fm.destinationOfSymbolicLink(atPath: paths.pairGraphRecoveryURL.path)) != nil)
                if recoveryExists {
                    recoveryPhase = .fresh
                    do {
                        let recovered = try PairGraphRecoveryStore.loadBound(
                            from: paths.pairGraphRecoveryURL, expectedImageNames: selectedImageNames,
                            expectedGroups: selectedPairGroups, projectPaths: paths
                        ).restoredRecovery()
                        if recovered.computeMode == .cpu {
                            s.colmapExtractOptions.useGPU = false
                            s.colmapMatchOptions.useGPU = false
                        }
                        let completedEvidence: PairGraphEvidence? = {
                            do {
                                return try PairGraphEvidenceStore.loadVerified(
                                    from: paths.pairGraphEvidenceURL, expectedImageNames: selectedImageNames,
                                    databaseURL: paths.colmapDatabaseURL, projectPaths: paths
                                )
                            } catch is CancellationError {
                                return nil
                            } catch { return nil }
                        }()
                        try Task.checkCancellation()
                        if let completedEvidence {
                            try PairGraphEvidenceStore.validateSchedule(
                                completedEvidence, resolvedPlan: resolvedRunPlan, groups: selectedPairGroups
                            )
                            guard evidenceCompletesPendingRecovery(completedEvidence, recovered: recovered)
                                || evidenceSupersedesPendingExactRecovery(completedEvidence, recovered: recovered)
                                || evidenceCompletesTerminalDominantAcceptance(completedEvidence, recovered: recovered) else {
                                throw PairGraphRecoveryStoreError.conflictingCompletedEvidence
                            }
                            try PairGraphEvidenceStore.validateWorkerExecution(
                                completedEvidence, workerExecution: try s.workerExecutionRecorder.validatedArtifact()
                            )
                            try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                            try restoreAcceptedPairEvidence(completedEvidence)
                            try s.persistGeometryRecovery()
                            try s.markStageComplete(.sfmMatching)
                            try runner.removeItemIfPresent(paths.pairGraphRecoveryURL)
                            recoveryPhase = .recoveredAcceptedExact
                        } else {
                            try restorePendingPairRecovery(recovered)
                            s.matching.acceptedPairGraphEvidence = nil
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch let e as PipelineMetadataPersistenceFailure { throw e }
                    catch PairGraphRecoveryStoreError.terminalExactRecovery { throw PairGraphRecoveryStoreError.terminalExactRecovery }
                    catch PairGraphRecoveryStoreError.conflictingCompletedEvidence { throw PairGraphRecoveryStoreError.conflictingCompletedEvidence }
                    catch {
                        try resetPairRecoveryState(
                            message: "Discarded inconsistent image-matching recovery data before resuming reconstruction.",
                            logLine: "Discarded inconsistent pair-graph recovery state and restarted matching from preserved features.",
                            removeRecoveryFile: true
                        )
                    }
                }

                if case .resumingPolicy(sidecarRecovered: false) = recoveryPhase {
                    do {
                        let prev = try PairGraphEvidenceStore.loadVerified(
                            from: paths.pairGraphEvidenceURL, expectedImageNames: selectedImageNames,
                            databaseURL: paths.colmapDatabaseURL, projectPaths: paths
                        )
                        try PairGraphEvidenceStore.validateSchedule(prev, resolvedPlan: resolvedRunPlan, groups: selectedPairGroups)
                        try restoreAcceptedPairEvidence(prev)
                        guard let pendingLevel = s.restoredGeometryRecovery?.pendingPairRecoveryLevel else {
                            throw PairGraphEvidenceStoreError.invalidEvidence
                        }
                        s.matching.recoveryLevel = PairRecoveryLevel(pendingLevel)
                        s.matching.attemptMode = .policy
                        s.colmapMatchOptions.descriptorMatcher = resolvedRunPlan.normalDescriptorMatcher
                        s.matching.latestPreparedPairPlan = nil
                        s.matching.latestCompletedPairPlan = nil
                        s.matching.acceptedPairGraphEvidence = nil
                        s.emit(.stageLog(stage: .sfmMatching, line: "Resuming the denser image-pair recovery graph.", isError: false))
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        try resetPairRecoveryState(
                            message: "Discarded inconsistent image-pair recovery data before resuming reconstruction.",
                            logLine: "Discarded inconsistent image-pair recovery data and restarted matching from preserved features.",
                            removeRecoveryFile: false
                        )
                    }
                }
            }

            private func restoreAcceptedPairEvidence(_ evidence: PairGraphEvidence) throws {
                guard evidence.planBinding == PairGraphPlanBinding(resolvedRunPlan),
                      let acceptedAttempt = evidence.attempts.last else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                let acceptedLevel = PairRecoveryLevel(acceptedAttempt.artifact.recoveryLevel)
                guard PipelineRunner.permitsAcceptedComponentShape(
                    evidence.acceptedInspection.componentViewCounts,
                    pairingPolicy: resolvedRunPlan.pairingPolicy, recoveryLevel: acceptedLevel
                ) else { throw PairGraphEvidenceStoreError.invalidEvidence }
                let acceptedPlan = try evidence.restoredPairPlan()
                let mapperCtx = try evidence.mapperWorkerInvocationContext()
                if let r = s.restoredGeometryRecovery, (r.activeBackend == .colmap || r.activeBackend == .importedPoses),
                   s.metadata.checkpoint?.stage == .sfmMapping {
                    try r.validatePairGraphBinding(
                        acceptedPairAttemptOrdinal: mapperCtx.pairGraphAttemptOrdinal,
                        pairListDigest: mapperCtx.pairListDigest, matchingDatabaseDigest: mapperCtx.matchingDatabaseDigest
                    )
                }
                s.matching.pairGraphAttempts = evidence.attempts
                s.matching.retrievalWasScheduled = evidence.retrievalWasScheduled
                s.matching.acceptedPairGraphEvidence = evidence
                s.activeMapperGraphContext = mapperCtx
                s.matching.durationSeconds = evidence.matchingDurationSeconds
                s.matching.recoveryLevel = acceptedLevel
                s.colmapMatchOptions.descriptorMatcher = acceptedAttempt.artifact.matcher
                s.matching.latestPreparedPairPlan = acceptedPlan
                if acceptedAttempt.artifact.matcher == .exact {
                    guard let reason = acceptedAttempt.artifact.exactRecoveryReason else {
                        throw PairGraphEvidenceStoreError.invalidEvidence
                    }
                    s.matching.attemptMode = .sameScheduleExact(acceptedPlan, reason)
                } else {
                    s.matching.attemptMode = .policy
                }
                for reason in evidence.fallbackReasons { s.recordMappingFallback(reason) }
            }

            private func restorePendingPairRecovery(_ recovered: RestoredPairGraphRecovery) throws {
                guard recovered.planBinding == PairGraphPlanBinding(resolvedRunPlan) else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
                if recovered.phase == .matching {
                    let level = PairRecoveryLevel(recovered.recoveryLevel)
                    var expectedPlan = try PipelineRunner.baseColmapPairPlan(
                        imageNames: selectedImageNames, groups: selectedPairGroups, resolvedPlan: resolvedRunPlan, recoveryLevel: level
                    )
                    if let req = try PipelineRunner.vocabularyRetrievalRequest(
                        imageNames: selectedImageNames, groups: selectedPairGroups, resolvedPlan: resolvedRunPlan, recoveryLevel: level
                    ) {
                        guard let retrieval = recovered.activeRetrieval,
                              retrieval.engine == resolvedRunPlan.retrievalEngine,
                              retrieval.queryImageNames == req.queryImageNames,
                              retrieval.queryStride == resolvedRunPlan.retrievalQueryStride,
                              retrieval.candidateCount == req.candidateCount,
                              retrieval.returnedNeighborCount == req.returnedNeighborCount,
                              retrieval.minimumFrameSeparation == req.minimumFrameSeparation else {
                            throw PairGraphRecoveryStoreError.invalidState
                        }
                        let lines = try PipelineRunner.validatedVocabularyRetrievalEvidence(
                            retrieval, request: req, imageNames: selectedImageNames, excluding: expectedPlan
                        )
                        expectedPlan = try expectedPlan.addingRetrievalPairLines(
                            lines, pairingPolicy: resolvedRunPlan.pairingPolicy, groups: selectedPairGroups,
                            requiresCrossClipRetrieval: resolvedRunPlan.requiresCrossClipRetrieval
                        )
                    } else if recovered.activeRetrieval != nil {
                        throw PairGraphRecoveryStoreError.invalidState
                    }
                    guard expectedPlan == recovered.activePlan else { throw PairGraphRecoveryStoreError.invalidState }
                }
                if recovered.computeMode == .cpu { s.colmapExtractOptions.useGPU = false; s.colmapMatchOptions.useGPU = false }
                s.matching.pairGraphAttempts = recovered.attempts
                s.matching.latestPreparedRetrievalEvidence = recovered.activeRetrieval
                s.matching.retrievalWasScheduled = recovered.retrievalWasScheduled
                s.matching.durationSeconds = recovered.matchingDurationSeconds
                s.matching.recoveryLevel = PairRecoveryLevel(recovered.recoveryLevel)
                for reason in recovered.fallbackReasons { s.recordMappingFallback(reason) }

                if recovered.phase == .preparing {
                    s.colmapMatchOptions.descriptorMatcher = recovered.mode == .policy ? resolvedRunPlan.normalDescriptorMatcher : .exact
                    s.matching.attemptMode = .policy
                    s.matching.latestPreparedPairPlan = nil
                    s.matching.latestCompletedPairPlan = nil
                    recoveryPhase = recovered.mode == .policy ? .resumingPolicy(sidecarRecovered: true) : .resumingExact
                    return
                }
                switch recovered.mode {
                case .policy:
                    s.colmapMatchOptions.descriptorMatcher = resolvedRunPlan.normalDescriptorMatcher
                    s.matching.attemptMode = .restoredPolicy(recovered.activePlan)
                    s.matching.latestPreparedPairPlan = recovered.activePlan
                    s.matching.latestCompletedPairPlan = nil
                    recoveryPhase = .resumingPolicy(sidecarRecovered: true)
                case .sameScheduleExact:
                    guard let reason = recovered.exactRecoveryReason else { throw PairGraphRecoveryStoreError.invalidState }
                    s.colmapMatchOptions.descriptorMatcher = .exact
                    s.matching.latestPreparedPairPlan = recovered.activePlan
                    s.matching.attemptMode = .sameScheduleExact(recovered.activePlan, reason)
                    recoveryPhase = .resumingExact
                case .terminalExact:
                    guard let reason = recovered.exactRecoveryReason else { throw PairGraphRecoveryStoreError.invalidState }
                    s.colmapMatchOptions.descriptorMatcher = .exact
                    s.matching.latestPreparedPairPlan = recovered.activePlan
                    s.matching.latestCompletedPairPlan = recovered.activePlan
                    s.matching.attemptMode = .sameScheduleExact(recovered.activePlan, reason)
                    recoveryPhase = .resumingTerminalExactInspection
                }
            }

            private func evidenceCompletesPendingRecovery(_ ev: PairGraphEvidence, recovered: RestoredPairGraphRecovery) -> Bool {
                guard recovered.phase == .matching, ev.attempts.count == recovered.attempts.count + 1,
                      ev.planBinding == recovered.planBinding, Array(ev.attempts.dropLast()) == recovered.attempts,
                      ev.retrievalWasScheduled == recovered.retrievalWasScheduled, ev.fallbackReasons == recovered.fallbackReasons,
                      let accepted = ev.attempts.last, ev.usedLocalVocabularyRetrieval == (accepted.retrieval != nil),
                      accepted.artifact.recoveryLevel == recovered.recoveryLevel, accepted.artifact.outcome == .completed,
                      accepted.retrieval == recovered.activeRetrieval, accepted.scheduledPairs == recovered.activePlan.pairs else {
                    return false
                }
                switch recovered.mode {
                case .policy: return accepted.artifact.matcher == .faiss
                case .sameScheduleExact:
                    return accepted.artifact.matcher == .exact && accepted.artifact.exactRecoveryReason == recovered.exactRecoveryReason
                case .terminalExact: return false
                }
            }

            private func evidenceCompletesTerminalDominantAcceptance(_ ev: PairGraphEvidence, recovered: RestoredPairGraphRecovery) -> Bool {
                guard recovered.phase == .matching, ev.attempts.count == recovered.attempts.count,
                      ev.planBinding == recovered.planBinding, ev.retrievalWasScheduled == recovered.retrievalWasScheduled,
                      ev.fallbackReasons == recovered.fallbackReasons,
                      let accepted = ev.attempts.last, let pending = recovered.attempts.last,
                      pending.artifact.outcome == .rejected, accepted.artifact.outcome == .completed,
                      Array(ev.attempts.dropLast()) == Array(recovered.attempts.dropLast()),
                      accepted.scheduledPairs == pending.scheduledPairs, accepted.retrieval == pending.retrieval,
                      ev.usedLocalVocabularyRetrieval == (accepted.retrieval != nil) else { return false }
                var restamped = pending.artifact
                restamped.outcome = .completed
                return accepted.artifact == restamped
            }

            private func evidenceSupersedesPendingExactRecovery(_ ev: PairGraphEvidence, recovered: RestoredPairGraphRecovery) -> Bool {
                guard recovered.mode == .sameScheduleExact, recovered.phase == .matching,
                      ev.planBinding == recovered.planBinding, ev.retrievalWasScheduled == recovered.retrievalWasScheduled,
                      let accepted = ev.attempts.last, let pending = recovered.attempts.last,
                      accepted.artifact.matcher == .faiss, accepted.artifact.exactRecoveryReason == nil,
                      accepted.artifact.outcome == .completed, accepted.artifact.attemptNumber == pending.artifact.attemptNumber,
                      accepted.artifact.recoveryLevel == recovered.recoveryLevel, accepted.scheduledPairs == recovered.activePlan.pairs,
                      accepted.retrieval == recovered.activeRetrieval, Array(ev.attempts.dropLast()) == Array(recovered.attempts.dropLast()) else {
                    return false
                }
                return true
            }

            private func runFeatures(force: Bool) async throws {
                if resolvedRunPlan.datasetGeometryRoute == .adoptDirect { return }
                try s.runLease.revalidateProjectRoot()
                guard try (force || s.shouldRunStage(.sfmFeatures)) else { return }
                s.currentStage = .sfmFeatures
                s.emit(.stageStarted(stage: .sfmFeatures))
                s.emit(.stageLog(stage: .sfmFeatures, line: "SfM backend: COLMAP mapper.", isError: false))
                try s.writeCheckpoint(
                    stage: .sfmFeatures, progress: 0, message: "COLMAP feature extraction started",
                    details: .sfmFeatures(SfmFeaturesCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        imageCount: s.selectedFrames.count
                    ))
                )
                let colmapToolLog = ToolLogWriter(fileURL: paths.colmapLogURL, toolName: "colmap")
                colmapToolLog.beginSection(title: "feature_extractor", metadata: [
                    "database": paths.colmapDatabaseURL.path, "images": paths.framesSelectedURL.path,
                    "tool": runner.config.toolchain.colmap.path, "useGPU": s.colmapExtractOptions.useGPU ? "1" : "0",
                    "featureExtractionWorkers": "\(s.colmapExtractOptions.extractThreads)",
                    "cameraInitializationRecipe": s.featureCameraInitialization.recipe.rawValue,
                ])
                s.emit(.stageLog(stage: .sfmFeatures, line: "COLMAP tool log: \(paths.colmapLogURL.lastPathComponent)", isError: false))

                try runner.prepareForClassicalFeatureExtraction(paths: paths)
                s.matching.reset(pendingResetMessage: nil)
                s.colmapMatchOptions.descriptorMatcher = resolvedRunPlan.normalDescriptorMatcher
                recoveryPhase = .fresh
                try s.persistGeometryRecovery()

                s.emit(.stageLog(
                    stage: .sfmFeatures,
                    line: s.colmapExtractOptions.useGPU ? "Using GPU for COLMAP feature extraction." : "Using CPU for COLMAP feature extraction.",
                    isError: false
                ))
                try s.runLease.revalidateProjectRoot()
                let featureProgress = ColmapFeatureProgressTracker()
                try await runner.tooling.colmap.runFeatureExtractor(
                    colmapPath: runner.config.toolchain.colmap, database: paths.colmapDatabaseURL,
                    imagePath: paths.framesSelectedURL, maxImageSize: resolvedRunPlan.colmapMaximumImageDimension,
                    cameraInitialization: s.featureCameraInitialization, options: s.colmapExtractOptions
                ) { line, isErr in
                    colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line)
                    let sanitized = PipelineRunner.sanitizeToolLogLine(line)
                    let effErr = PipelineRunner.normalizedToolLogIsError(sanitized, isError: isErr)
                    if PipelineRunner.shouldEmitToolLogLine(sanitized, isError: effErr) {
                        self.s.emit(.stageLog(stage: .sfmFeatures, line: sanitized, isError: effErr))
                    }
                    if let update = featureProgress.ingest(line) {
                        self.s.emit(.stageProgress(stage: .sfmFeatures, fraction: update.fraction, message: update.message))
                    }
                }
                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                try ColmapFeatureDatabaseIdentityVerifier.verify(
                    databaseURL: paths.colmapDatabaseURL, expectedImageNames: selectedImageNames
                )
                let camEvidence = try PipelineRunner.colmapCameraGroupingEvidence(
                    imageNames: selectedImageNames, manifest: s.selectedFrameManifest
                )
                if let importedCameraExpectations {
                    try ColmapCameraGroupingStore.applyImportedCalibration(
                        databaseURL: paths.colmapDatabaseURL, expected: importedCameraExpectations,
                        checkCancellation: runner.tooling.checkCancellation
                    )
                }
                let camReceipt = try ColmapCameraGroupingStore.normalize(
                    databaseURL: paths.colmapDatabaseURL, selectedImages: camEvidence,
                    mode: importedCameraExpectations != nil ? .preserveExisting : PipelineRunner.colmapCameraGroupingMode(
                        cameraGrouping: resolvedRunPlan.cameraGrouping, evidence: camEvidence
                    )
                )
                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                let featureDigest = try ColmapDatabaseDigester.digests(at: paths.colmapDatabaseURL).feature
                try ColmapFeatureEvidenceStore.save(
                    ColmapFeatureEvidence(
                        selectedFramesDigest: try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: selectedImageNames, projectPaths: paths),
                        imageNames: selectedImageNames, featureDatabaseDigest: featureDigest,
                        cameraGroupingReceipt: camReceipt, cameraInitializationReceipt: s.featureCameraInitialization
                    ),
                    to: paths.colmapFeatureEvidenceURL, projectPaths: paths
                )
                runner.logKeypointStats(database: paths.colmapDatabaseURL, emit: s.emit)
                try s.writeCheckpoint(
                    stage: .sfmFeatures, progress: 1.0, message: "COLMAP feature extraction completed",
                    details: .sfmFeatures(SfmFeaturesCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        imageCount: s.selectedFrames.count, cameraGroupingReceipt: camReceipt,
                        cameraInitializationReceipt: s.featureCameraInitialization, featureDatabaseDigest: featureDigest
                    ))
                )
                try s.markStageComplete(.sfmFeatures)
                try s.stopIfRequested(after: .sfmFeatures)
            }

            // local_vocab_retriever opens sqlite with immutable=1 so -wal files on disk are ignored unless sealed
            private func sealedInspection(schedule: ColmapPairSchedule, completion: ColmapPairAttemptCompletion) throws -> ColmapPairGraphInspection {
                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                return try ColmapPairGraphInspector(databaseURL: paths.colmapDatabaseURL).inspect(schedule: schedule, completion: completion)
            }

            private func finalizeAcceptedPairGraph(_ inspection: ColmapPairGraphInspection, acceptedAttemptNumber: Int) throws {
                let unmatched = inspection.isolatedViewCount - inspection.descriptorlessViewCount
                let componentCounts = inspection.verifiedGraph.components.map(\.count).sorted(by: >)
                let minorVerified = selectedImageNames.count - (componentCounts.first ?? 0) - inspection.isolatedViewCount
                if unmatched > 0 {
                    s.emit(.stageLog(stage: .sfmMatching, line: "\(unmatched) view\(unmatched == 1 ? "" : "s") had no verified overlap and may stay unregistered.", isError: false))
                }
                if inspection.descriptorlessViewCount > 0 {
                    s.emit(.stageLog(stage: .sfmMatching, line: "\(inspection.descriptorlessViewCount) view\(inspection.descriptorlessViewCount == 1 ? "" : "s") had no usable descriptors and may stay unregistered.", isError: false))
                }
                if minorVerified > 0 {
                    s.emit(.stageLog(stage: .sfmMatching, line: "\(minorVerified) view\(minorVerified == 1 ? "" : "s") matched only within small disconnected fragments and may stay unregistered.", isError: false))
                }

                let evidence = PairGraphEvidence(
                    selectedFramesDigest: try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: selectedImageNames, projectPaths: paths),
                    imageNames: selectedImageNames, pairingPolicy: resolvedRunPlan.pairingPolicy,
                    planBinding: PairGraphPlanBinding(resolvedRunPlan),
                    attempts: s.matching.pairGraphAttempts,
                    acceptedInspection: inspection,
                    matchingDurationSeconds: s.matching.durationSeconds, fallbackReasons: s.mappingFallbackReasons
                )
                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                try PairGraphEvidenceStore.save(evidence, to: paths.pairGraphEvidenceURL, projectPaths: paths)
                s.matching.acceptedPairGraphEvidence = evidence
                s.activeMapperGraphContext = try evidence.mapperWorkerInvocationContext()
                try s.persistGeometryRecovery()
                try s.writeCheckpoint(
                    stage: .sfmMatching, progress: 1, message: "Image matching completed",
                    details: .sfmMatching(SfmMatchingCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        expectedPairs: inspection.scheduledPairCount, processedPairs: inspection.attemptedPairCount
                    ))
                )
                try s.markStageComplete(.sfmMatching)
                try runner.removeItemIfPresent(paths.pairGraphRecoveryURL)
                try s.stopIfRequested(after: .sfmMatching)
            }

            private func runMatching(force: Bool) async throws {
                if resolvedRunPlan.datasetGeometryRoute == .adoptDirect { return }
                try s.runLease.revalidateProjectRoot()
                if case .recoveredAcceptedExact = recoveryPhase { recoveryPhase = .fresh; return }
                guard try (force || recoveryPhase.forcesMatchingRun || s.shouldRunStage(.sfmMatching)) else {
                    if s.matching.acceptedPairGraphEvidence == nil {
                        let ev = try PairGraphEvidenceStore.loadVerified(
                            from: paths.pairGraphEvidenceURL, expectedImageNames: selectedImageNames,
                            databaseURL: paths.colmapDatabaseURL, projectPaths: paths
                        )
                        try PairGraphEvidenceStore.validateSchedule(ev, resolvedPlan: resolvedRunPlan, groups: selectedPairGroups)
                        try restoreAcceptedPairEvidence(ev)
                    }
                    return
                }
                let inspectingTerminalExact = recoveryPhase == .resumingTerminalExactInspection
                recoveryPhase = .fresh

                s.currentStage = .sfmMatching
                s.emit(.stageStarted(stage: .sfmMatching))
                try s.writeCheckpoint(
                    stage: .sfmMatching, progress: 0, message: "COLMAP matching started",
                    details: .sfmMatching(SfmMatchingCheckpoint(
                        databasePath: try paths.projectRelativePath(for: paths.colmapDatabaseURL),
                        expectedPairs: nil, processedPairs: 0
                    ))
                )
                s.emit(.stageLog(stage: .sfmMatching, line: s.colmapMatchOptions.useGPU ? "Using GPU for image matching." : "Using CPU for image matching.", isError: false))
                let colmapToolLog = ToolLogWriter(fileURL: paths.colmapLogURL, toolName: "colmap")
                colmapToolLog.beginSection(title: "matching", metadata: [
                    "database": paths.colmapDatabaseURL.path, "tool": runner.config.toolchain.colmap.path,
                    "useGPU": s.colmapMatchOptions.useGPU ? "1" : "0",
                    "coupledMatchWorkers": "\(s.colmapMatchOptions.matchThreads)",
                    "vocabularyRetrievalWorkers": "\(resolvedRunPlan.geometryWorkerBudget.vocabularyRetrievalWorkers)",
                    "recovery": "\(s.matching.recoveryLevel.rawValue)", "matcher": s.colmapMatchOptions.descriptorMatcher.rawValue,
                ])
                s.emit(.stageLog(stage: .sfmMatching, line: "Tool log: \(paths.colmapLogURL.lastPathComponent)", isError: false))

                if inspectingTerminalExact {
                    guard let restoredPlan = s.matching.latestPreparedPairPlan else { throw PairGraphRecoveryStoreError.invalidState }
                    guard s.matching.pairGraphAttempts.last?.artifact.outcome == .rejected else {
                        throw PairGraphRecoveryStoreError.terminalExactRecovery
                    }
                    let restoredInspection: ColmapPairGraphInspection
                    do {
                        restoredInspection = try sealedInspection(
                            schedule: ColmapPairSchedule(imageNames: selectedImageNames, pairs: restoredPlan.pairs), completion: .succeeded
                        )
                    } catch is CancellationError { throw CancellationError() }
                    catch { throw PairGraphRecoveryStoreError.terminalExactRecovery }
                    guard restoredInspection.hasViableDominantVerifiedComponent,
                          let idx = s.matching.pairGraphAttempts.indices.last,
                          s.matching.pairGraphAttempts[idx].artifact.outcome == .rejected,
                          restoredInspection.scheduledPairCount == s.matching.pairGraphAttempts[idx].artifact.scheduledPairCount,
                          restoredInspection.attemptedPairCount == s.matching.pairGraphAttempts[idx].artifact.attemptedPairCount,
                          restoredInspection.rawMatchedPairCount == s.matching.pairGraphAttempts[idx].artifact.rawMatchedPairCount,
                          restoredInspection.spatiallyVerifiedPairCount == s.matching.pairGraphAttempts[idx].artifact.spatiallyVerifiedPairCount else {
                        throw PairGraphRecoveryStoreError.terminalExactRecovery
                    }
                    s.matching.pairGraphAttempts[idx].artifact.outcome = .completed
                    s.emit(.stageLog(
                        stage: .sfmMatching,
                        line: PipelineRunner.dominantComponentContinuationLine(
                            componentViewCounts: restoredInspection.verifiedGraph.components.map(\.count).sorted(by: >),
                            selectedViewCount: s.selectedFrames.count
                        ),
                        isError: true
                    ))
                    try finalizeAcceptedPairGraph(restoredInspection, acceptedAttemptNumber: s.matching.pairGraphAttempts[idx].artifact.attemptNumber)
                    return
                }

                let attemptNumber = s.matching.pairGraphAttempts.count + 1
                let attemptClock = ContinuousClock()
                let attemptStart = attemptClock.now
                let previousReuseSource = s.matching.reuseSource
                s.matching.reuseSource = nil
                s.matching.latestPreparedPairPlan = nil
                s.matching.latestCompletedPairPlan = nil
                let attemptMode = s.matching.attemptMode
                var retrievalEvidence: PairGraphRetrievalAttemptEvidence?
                var retrievalWasExecuted = false
                var pairPlan = try attemptMode.planOverride ?? PipelineRunner.baseColmapPairPlan(
                    imageNames: selectedImageNames, groups: selectedPairGroups,
                    resolvedPlan: resolvedRunPlan, recoveryLevel: s.matching.recoveryLevel
                )

                if attemptMode.planOverride == nil,
                   let request = try PipelineRunner.vocabularyRetrievalRequest(
                       imageNames: selectedImageNames, groups: selectedPairGroups,
                       resolvedPlan: resolvedRunPlan, recoveryLevel: s.matching.recoveryLevel
                   ) {
                    let result = try await runVocabularyRetrieval(
                        request: request, basePlan: pairPlan, attemptMode: attemptMode, attemptNumber: attemptNumber,
                        attemptClock: attemptClock, attemptStart: attemptStart, colmapToolLog: colmapToolLog
                    )
                    pairPlan = result.mergedPlan
                    retrievalEvidence = result.evidence
                    retrievalWasExecuted = true
                } else if attemptMode.planOverride != nil {
                    retrievalEvidence = s.matching.latestPreparedRetrievalEvidence ?? s.matching.pairGraphAttempts.last?.retrieval
                    retrievalWasExecuted = s.workerExecutionRecorder.hasSuccessfulVocabularyRetrieval(attemptOrdinal: attemptNumber)
                }

                s.matching.latestPreparedPairPlan = pairPlan
                s.matching.latestPreparedRetrievalEvidence = retrievalEvidence
                guard !pairPlan.pairs.isEmpty, pairPlan.isConnected else {
                    try s.workerExecutionRecorder.discardPairPreparationWithoutMatcher(attemptOrdinal: attemptNumber)
                    throw ColmapPairPlanningError.disconnectedPairSchedule
                }
                guard s.colmapMatchOptions.descriptorMatcher != .exact
                        || DescriptorMatcherRecoveryPolicy.permitsExactRecovery(scheduledPairCount: pairPlan.pairs.count) else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
                let attemptConfigKey = [
                    s.colmapMatchOptions.descriptorMatcher.rawValue,
                    s.colmapMatchOptions.useGPU ? "gpu" : "cpu",
                    pairPlan.sha256,
                    retrievalEvidence == nil ? "without-vocabulary-receipt" : "with-vocabulary-receipt",
                ].joined(separator: ":")
                guard s.matching.attemptedPairConfigurations.insert(attemptConfigKey).inserted else {
                    try s.workerExecutionRecorder.discardPairPreparationWithoutMatcher(attemptOrdinal: attemptNumber)
                    throw ColmapPairPlanningError.repeatedAttempt
                }

                let pairListURL = try runner.writeColmapPairPlan(pairPlan, attemptNumber: attemptNumber, paths: paths)
                let existingMatchers = s.workerExecutionRecorder.matchingInvocations(attemptOrdinal: attemptNumber)
                var reuseCompletedExactMatcher = false
                if s.colmapMatchOptions.descriptorMatcher == .exact {
                    guard let exactReason = attemptMode.exactRecoveryReason, existingMatchers.count <= 1 else {
                        throw PairGraphRecoveryStoreError.conflictingCompletedEvidence
                    }
                    if let existing = existingMatchers.first {
                        let b = existing.pairExecution
                        guard existing.command == .matchesImporter, b?.descriptorMatcher == .exact,
                              b?.attemptOrdinal == attemptNumber, b?.scheduledPairCount == pairPlan.pairs.count,
                              b?.pairListDigest == pairPlan.sha256, b?.exactRecoveryReason == exactReason,
                              b?.retrievalRequestDigest == retrievalEvidence.map(PairGraphEvidenceStore.retrievalRequestDigest),
                              b?.retrievalOutputDigest == retrievalEvidence.map(PairGraphEvidenceStore.retrievalOutputDigest) else {
                            throw PairGraphRecoveryStoreError.conflictingCompletedEvidence
                        }
                        if existing.succeeded {
                            reuseCompletedExactMatcher = true
                        } else {
                            let partial = try? sealedInspection(
                                schedule: ColmapPairSchedule(imageNames: selectedImageNames, pairs: pairPlan.pairs), completion: .failed
                            )
                            s.matching.pairGraphAttempts.append(PairGraphAttemptEvidence(
                                artifact: PairMatchingAttemptArtifact(
                                    attemptNumber: attemptNumber, matcher: .exact, recoveryLevel: s.matching.recoveryLevel.artifactValue,
                                    outcome: .failed, exactRecoveryReason: exactReason, scheduledPairCount: pairPlan.pairs.count,
                                    attemptedPairCount: partial?.attemptedPairCount ?? 0,
                                    rawMatchedPairCount: partial?.rawMatchedPairCount ?? 0,
                                    spatiallyVerifiedPairCount: partial?.spatiallyVerifiedPairCount ?? 0,
                                    durationSeconds: 0
                                ),
                                scheduledPairs: pairPlan.pairs,
                                retrievalState: retrievalEvidence.map(PairGraphAttemptEvidence.RetrievalState.prepared) ?? .none
                            ))
                            try persistPairRecoveryIntent(
                                mode: .terminalExact, exactRecoveryReason: exactReason,
                                activePlan: pairPlan, activeRetrieval: retrievalEvidence
                            )
                            throw PairGraphRecoveryStoreError.terminalExactRecovery
                        }
                    }
                } else {
                    try s.workerExecutionRecorder.discardUnacceptedMatcherInvocation(attemptOrdinal: attemptNumber)
                }

                try persistAttemptRecoveryIntent(mode: attemptMode, activePlan: pairPlan, activeRetrieval: retrievalEvidence)
                try runner.removeItemIfPresent(paths.pairGraphEvidenceURL)

                let schedule = ColmapPairSchedule(imageNames: selectedImageNames, pairs: pairPlan.pairs)
                let pairContext = ColmapPairWorkerInvocationContext.matchesImporter(
                    attemptOrdinal: attemptNumber, descriptorMatcher: s.colmapMatchOptions.descriptorMatcher,
                    scheduledPairCount: pairPlan.pairs.count, pairListDigest: pairPlan.sha256,
                    exactRecoveryReason: attemptMode.exactRecoveryReason,
                    retrievalRequestDigest: retrievalEvidence.map(PairGraphEvidenceStore.retrievalRequestDigest),
                    retrievalOutputDigest: retrievalEvidence.map(PairGraphEvidenceStore.retrievalOutputDigest)
                )
                s.emit(.stageLog(
                    stage: .sfmMatching,
                    line: "Pair graph: \(pairPlan.localPairCount) local, \(pairPlan.retrievalPairCount) retrieval, \(pairPlan.loopRevisitPairCount) revisit (\(pairPlan.pairs.count) total).",
                    isError: false
                ))

                var reuseInspection: ColmapPairGraphInspection?
                if let source = previousReuseSource, s.matching.recoveryLevel == .expanded, attemptMode.isPolicyRecovery,
                   s.colmapMatchOptions.descriptorMatcher == .faiss, s.matching.pendingResetMessage == nil,
                   source.attemptOrdinal == attemptNumber - 1 {
                    do {
                        reuseInspection = try await runner.runExpandedColmapMatchReuse(
                            source: source, schedule: schedule, paths: paths, colmapToolLog: colmapToolLog,
                            randomSeed: resolvedRunPlan.runSeed, options: s.colmapMatchOptions,
                            pairContext: pairContext, runtimeClosure: s.initialColmapRuntimeClosure,
                            revalidateProjectRoot: { try self.s.runLease.revalidateProjectRoot() }, emit: s.emit
                        )
                    } catch {
                        try s.workerExecutionRecorder.discardUnacceptedMatcherInvocation(attemptOrdinal: attemptNumber)
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        try s.runLease.revalidateProjectRoot()
                        s.emit(.stageLog(stage: .sfmMatching, line: "Expanded match reuse failed: \(error.localizedDescription) Matching the full schedule.", isError: false))
                    }
                }

                if reuseInspection != nil {
                    try ColmapDatabaseDurability.syncParentDirectory(of: paths.colmapDatabaseURL)
                } else if !reuseCompletedExactMatcher {
                    if s.matching.pendingResetMessage == nil { try ColmapDatabaseMatchStore.clearMatchingResults(at: paths.colmapDatabaseURL) }
                    else { try s.resetMatchingIfNeeded() }
                }

                let reuseSourcePolicy: ColmapRunner.MatchingPolicy?
                let reuseSourceFeatureDigest: String?
                if runner.config.developmentOverrides.reuseExpandedColmapMatches,
                   s.matching.recoveryLevel == .normal, attemptMode.isPolicyRecovery,
                   s.colmapMatchOptions.descriptorMatcher == .faiss,
                   PipelineRunner.nextPairRecoveryLevel(after: .normal, imageCount: selectedImageNames.count, pairingPolicy: resolvedRunPlan.pairingPolicy) == .expanded,
                   let featEv = try? ColmapFeatureEvidenceStore.load(from: paths.colmapFeatureEvidenceURL, projectPaths: paths),
                   featEv.imageNames == selectedImageNames,
                   (try? runner.tooling.colmap.captureRuntimeClosure(colmapPath: runner.config.toolchain.colmap)) == s.initialColmapRuntimeClosure {
                    reuseSourcePolicy = try? ColmapRunner.matchingPolicy(randomSeed: resolvedRunPlan.runSeed, options: s.colmapMatchOptions)
                    reuseSourceFeatureDigest = featEv.featureDatabaseDigest
                } else {
                    reuseSourcePolicy = nil
                    reuseSourceFeatureDigest = nil
                }

                let inspection: ColmapPairGraphInspection
                do {
                    if reuseInspection == nil, !reuseCompletedExactMatcher {
                        try s.runLease.revalidateProjectRoot()
                        try await runner.runColmapMatcherAttempt(
                            colmapToolLog: colmapToolLog, expectedPairs: pairPlan.pairs.count,
                            invokeMatcher: { onLog in
                                try self.s.runLease.revalidateProjectRoot()
                                try await self.runner.tooling.colmap.runMatchesImporter(
                                    colmapPath: self.runner.config.toolchain.colmap,
                                    database: self.paths.colmapDatabaseURL, matchListPath: pairListURL,
                                    matchType: "pairs", randomSeed: self.resolvedRunPlan.runSeed,
                                    options: self.s.colmapMatchOptions, pairContext: pairContext,
                                    expectedRuntimeClosure: reuseSourceFeatureDigest == nil ? nil : self.s.initialColmapRuntimeClosure,
                                    onLog: onLog
                                )
                            },
                            emit: s.emit
                        )
                    }
                    inspection = try reuseInspection ?? sealedInspection(schedule: schedule, completion: .succeeded)
                } catch let matcherError {
                    if matcherError is CancellationError || Task.isCancelled {
                        let completedExact = s.colmapMatchOptions.descriptorMatcher == .exact
                            && s.workerExecutionRecorder.matchingInvocations(attemptOrdinal: attemptNumber).contains(where: \.succeeded)
                        if !completedExact {
                            try s.workerExecutionRecorder.discardUnacceptedMatcherInvocation(attemptOrdinal: attemptNumber)
                        }
                        throw CancellationError()
                    }
                    let duration = PipelineRunner.durationInSeconds(attemptClock.now - attemptStart)
                    let partial = try? sealedInspection(schedule: schedule, completion: .failed)
                    s.matching.pairGraphAttempts.append(PairGraphAttemptEvidence(
                        artifact: PairMatchingAttemptArtifact(
                            attemptNumber: attemptNumber, matcher: s.colmapMatchOptions.descriptorMatcher,
                            recoveryLevel: s.matching.recoveryLevel.artifactValue, outcome: .failed,
                            exactRecoveryReason: attemptMode.exactRecoveryReason, scheduledPairCount: pairPlan.pairs.count,
                            attemptedPairCount: partial?.attemptedPairCount ?? 0,
                            rawMatchedPairCount: partial?.rawMatchedPairCount ?? 0,
                            spatiallyVerifiedPairCount: partial?.spatiallyVerifiedPairCount ?? 0, durationSeconds: duration
                        ),
                        scheduledPairs: pairPlan.pairs,
                        retrievalState: retrievalEvidence.map { retrievalWasExecuted ? .executed($0) : .prepared($0) } ?? .none
                    ))
                    s.matching.durationSeconds += duration
                    try persistRecoveryIntentForCurrentAttempt(mode: attemptMode, activePlan: pairPlan, activeRetrieval: retrievalEvidence)
                    throw matcherError
                }

                let allowMinor = PipelineRunner.allowsMinorVerifiedComponents(
                    pairingPolicy: resolvedRunPlan.pairingPolicy, recoveryLevel: s.matching.recoveryLevel
                )
                let accepted = inspection.hasAcceptableDominantVerifiedComponent(allowMinorVerifiedComponents: allowMinor)
                let duration = PipelineRunner.durationInSeconds(attemptClock.now - attemptStart)
                let attemptArtifact = PairMatchingAttemptArtifact(
                    attemptNumber: attemptNumber, matcher: s.colmapMatchOptions.descriptorMatcher,
                    recoveryLevel: s.matching.recoveryLevel.artifactValue, outcome: accepted ? .completed : .rejected,
                    exactRecoveryReason: attemptMode.exactRecoveryReason,
                    scheduledPairCount: inspection.scheduledPairCount, attemptedPairCount: inspection.attemptedPairCount,
                    rawMatchedPairCount: inspection.rawMatchedPairCount,
                    spatiallyVerifiedPairCount: inspection.spatiallyVerifiedPairCount, durationSeconds: duration
                )
                s.matching.pairGraphAttempts.append(PairGraphAttemptEvidence(
                    artifact: attemptArtifact, scheduledPairs: pairPlan.pairs,
                    retrievalState: retrievalEvidence.map { retrievalWasExecuted ? .executed($0) : .prepared($0) } ?? .none
                ))
                s.matching.durationSeconds += duration
                s.matching.latestCompletedPairPlan = pairPlan
                if accepted {
                    s.matching.pendingRejection = nil
                } else {
                    s.matching.pendingRejection = RunSession.PendingRejection(
                        captureFailure: try CaptureConnectionFailure(
                            pairingPolicy: resolvedRunPlan.pairingPolicy, selectedViewCount: selectedImageNames.count,
                            attempt: attemptArtifact, connectedComponentCount: inspection.connectedComponentCount,
                            isolatedViewCount: inspection.isolatedViewCount, descriptorlessViewCount: inspection.descriptorlessViewCount,
                            componentViewCounts: inspection.verifiedGraph.components.map(\.count),
                            degreeP10: inspection.degreeP10, degreeMedian: inspection.degreeMedian, degreeP90: inspection.degreeP90
                        ),
                        inspection: inspection
                    )
                }
                guard accepted else {
                    if let reuseSourcePolicy, reuseSourceFeatureDigest == inspection.featureDatabaseDigest, inspection.connectedComponentCount > 1 {
                        s.matching.reuseSource = ColmapMatchReuseSource(
                            attemptOrdinal: attemptNumber, schedule: schedule,
                            digests: ColmapDatabaseDigests(feature: inspection.featureDatabaseDigest, matching: inspection.matchingDatabaseDigest),
                            policy: reuseSourcePolicy
                        )
                    }
                    try persistRecoveryIntentForCurrentAttempt(mode: attemptMode, activePlan: pairPlan, activeRetrieval: retrievalEvidence)
                    s.emit(.stageLog(
                        stage: .sfmMatching,
                        line: "Pair graph remained disconnected (\(inspection.connectedComponentCount) components, \(inspection.isolatedViewCount) isolated views).",
                        isError: true
                    ))
                    throw ColmapPairPlanningError.disconnectedVerifiedGraph
                }
                try finalizeAcceptedPairGraph(inspection, acceptedAttemptNumber: attemptNumber)
            }

            private func runVocabularyRetrieval(
                request: VocabularyRetrievalRequest,
                basePlan: ColmapPairPlan,
                attemptMode: PairAttemptMode,
                attemptNumber: Int,
                attemptClock: ContinuousClock,
                attemptStart: ContinuousClock.Instant,
                colmapToolLog: ToolLogWriter
            ) async throws -> (mergedPlan: ColmapPairPlan, evidence: PairGraphRetrievalAttemptEvidence) {
                let vocabWorkers = resolvedRunPlan.geometryWorkerBudget.vocabularyRetrievalWorkers
                let levelSlug = s.matching.recoveryLevel.artifactValue.rawValue
                let queryListURL = try runner.writeVocabularyQueryList(
                    request.queryImageNames, recoveryLevel: s.matching.recoveryLevel.artifactValue, paths: paths
                )
                let imageGroupListURL = try request.imageGroupContract.map {
                    try runner.writeVocabularyImageGroupList($0, recoveryLevel: s.matching.recoveryLevel.artifactValue, paths: paths)
                }
                let outputURL = paths.colmapSeedURL.appendingPathComponent("retrieval_pairs_\(levelSlug).txt")
                let excludedURL = basePlan.pairs.isEmpty ? nil : try runner.writeColmapPairList(
                    basePlan.pairLines, fileName: "retrieval_exclusions_\(levelSlug).txt", paths: paths
                )
                runner.removeIfExists(outputURL)
                s.emit(.stageProgress(stage: .sfmMatching, fraction: 0, message: "Finding revisited views"))
                s.matching.retrievalWasScheduled = true
                let recoveryPlan = try s.matching.pairGraphAttempts.last.map {
                    try ColmapPairPlan.persisted(imageNames: selectedImageNames, scheduledPairs: $0.scheduledPairs)
                } ?? basePlan
                try persistPairRecoveryIntent(
                    mode: attemptMode.isPolicyRecovery ? .policy : .sameScheduleExact,
                    activePlan: recoveryPlan, phase: .preparing
                )
                let reqDigest = PairGraphEvidenceStore.retrievalRequestDigest(
                    engine: resolvedRunPlan.retrievalEngine, queryImageNames: request.queryImageNames,
                    queryStride: resolvedRunPlan.retrievalQueryStride, candidateCount: request.candidateCount,
                    returnedNeighborCount: request.returnedNeighborCount, minimumFrameSeparation: request.minimumFrameSeparation,
                    candidatePolicy: request.imageGroupContract?.policy, imageGroupListDigest: request.imageGroupContract?.digest
                )
                let imageGroupList = imageGroupListURL.flatMap { url in
                    request.imageGroupContract.map { ColmapImageGroupListInput(url: url, digest: $0.digest) }
                }
                func invokeRetriever() async throws {
                    try s.runLease.revalidateProjectRoot()
                    try await runner.tooling.colmap.runLocalVocabularyRetriever(
                        colmapPath: runner.config.toolchain.colmap, database: paths.colmapDatabaseURL,
                        outputPairListPath: outputURL, queryImageListPath: queryListURL,
                        excludedPairListPath: excludedURL, imageGroupList: imageGroupList,
                        options: try ColmapVocabularyRetrievalOptions(
                            candidateCount: request.candidateCount, returnedNeighborCount: request.returnedNeighborCount,
                            minimumFrameSeparation: request.minimumFrameSeparation, queryStride: resolvedRunPlan.retrievalQueryStride,
                            threadCount: vocabWorkers, memoryBudgetBytes: resolvedRunPlan.geometryWorkerBudget.retrievalMemoryBudgetBytes
                        ),
                        pairContext: .vocabularyRetriever(
                            attemptOrdinal: attemptNumber, descriptorMatcher: s.colmapMatchOptions.descriptorMatcher,
                            requestDigest: reqDigest, outputURL: outputURL
                        ),
                        environment: runner.colmapWorkerEnvironment(workerCount: vocabWorkers),
                        onLog: { line, isErr in colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line) }
                    )
                }

                try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                do {
                    try await invokeRetriever()
                } catch let firstErr {
                    if firstErr is CancellationError || Task.isCancelled { throw CancellationError() }
                    guard let rErr = firstErr as? ColmapRunnerError, case .failed = rErr else { throw firstErr }
                    runner.emitColmapRetryDiagnostics(firstErr, stage: .sfmMatching, emit: s.emit)
                    try ColmapDatabaseDurability.seal(at: paths.colmapDatabaseURL)
                    do {
                        try await invokeRetriever()
                    } catch let secondErr {
                        if secondErr is CancellationError || Task.isCancelled { throw CancellationError() }
                        guard let secondRErr = secondErr as? ColmapRunnerError, case .failed = secondRErr else { throw secondErr }
                        s.matching.latestPreparedPairPlan = basePlan
                        try s.workerExecutionRecorder.discardPairPreparationWithoutMatcher(attemptOrdinal: attemptNumber)
                        throw VocabularyRetrievalExecutionFailure(underlying: secondRErr)
                    }
                }

                let validatedRetrieval: PairGraphRetrievalAttemptEvidence
                let mergedPlan: ColmapPairPlan
                do {
                    validatedRetrieval = try PipelineRunner.validatedVocabularyRetrievalContract(
                        runner.readGeneratedPairLines(from: outputURL),
                        engine: resolvedRunPlan.retrievalEngine, queryStride: resolvedRunPlan.retrievalQueryStride,
                        request: request, imageNames: selectedImageNames, excluding: basePlan
                    )
                    mergedPlan = try basePlan.addingRetrievalPairLines(
                        validatedRetrieval.directedPairLines, pairingPolicy: resolvedRunPlan.pairingPolicy,
                        groups: selectedPairGroups, requiresCrossClipRetrieval: resolvedRunPlan.requiresCrossClipRetrieval
                    )
                } catch {
                    s.matching.latestPreparedPairPlan = basePlan
                    try s.workerExecutionRecorder.discardPairPreparationWithoutMatcher(attemptOrdinal: attemptNumber)
                    throw error
                }
                guard !mergedPlan.pairs.isEmpty, mergedPlan.isConnected else {
                    s.matching.latestPreparedPairPlan = mergedPlan
                    try s.workerExecutionRecorder.rejectCompletedVocabularyRetrieval(
                        pairAttemptOrdinal: attemptNumber, planBinding: PairGraphPlanBinding(resolvedRunPlan),
                        recoveryLevel: s.matching.recoveryLevel.artifactValue, imageNames: selectedImageNames,
                        groups: selectedPairGroups, retrieval: validatedRetrieval,
                        durationSeconds: PipelineRunner.durationInSeconds(attemptClock.now - attemptStart)
                    )
                    throw DisconnectedVocabularyRetrievalEvidence(evidence: validatedRetrieval)
                }
                return (mergedPlan, validatedRetrieval)
            }

            private func retryWithCpuIfNeeded(_ error: Error) throws -> Bool {
                guard !s.didRetryWithCpu, s.colmapMatchOptions.descriptorMatcher == .faiss,
                      s.colmapExtractOptions.useGPU || s.colmapMatchOptions.useGPU,
                      let colmapError = error as? ColmapRunnerError,
                      runner.colmapErrorIndicatesGpuFailure(colmapError) else { return false }
                s.didRetryWithCpu = true
                s.colmapExtractOptions.useGPU = false
                s.colmapMatchOptions.useGPU = false
                s.recordMappingFallback("CPU recovery after GPU failure")
                if let activePlan = s.matching.latestPreparedPairPlan, s.colmapMatchOptions.descriptorMatcher == .exact {
                    try persistAttemptRecoveryIntent(
                        mode: s.matching.attemptMode, activePlan: activePlan, activeRetrieval: s.matching.latestPreparedRetrievalEvidence
                    )
                } else if let activePlan = s.matching.latestPreparedPairPlan, !s.matching.pairGraphAttempts.isEmpty {
                    try persistPairRecoveryIntent(mode: .policy, activePlan: activePlan, activeRetrieval: s.matching.latestPreparedRetrievalEvidence)
                } else {
                    try s.persistGeometryRecovery(pendingPairRecoveryLevel: s.matching.recoveryLevel.artifactValue)
                }
                s.emit(.stageLog(stage: s.currentStage, line: "COLMAP GPU failed or unsupported; retrying on CPU.", isError: true))
                return true
            }

            private func advancePairRecovery(_ reason: String) throws -> Bool {
                guard let next = PipelineRunner.nextPairRecoveryLevel(
                    after: s.matching.recoveryLevel, imageCount: s.selectedFrames.count, pairingPolicy: resolvedRunPlan.pairingPolicy
                ), s.colmapMatchOptions.descriptorMatcher == .faiss else { return false }
                guard let recoverySourcePlan = s.matching.latestCompletedPairPlan ?? s.matching.latestPreparedPairPlan else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                s.matching.recoveryLevel = next
                s.matching.attemptMode = .policy
                s.matching.latestPreparedPairPlan = nil
                s.matching.latestPreparedRetrievalEvidence = nil
                s.matching.latestCompletedPairPlan = nil
                s.matching.acceptedPairGraphEvidence = nil
                s.recordMappingFallback(reason)
                if next == .maximum, s.selectedFrames.count <= 250 { s.recordMappingFallback("exhaustive pair graph") }
                try persistPairRecoveryIntent(mode: .policy, activePlan: recoverySourcePlan, phase: .preparing)
                s.emit(.stageLog(stage: s.currentStage, line: "\(reason). Retrying with a denser pair graph.", isError: true))
                return true
            }

            private func runImportedPoseMapping() async throws {
                s.completedMappingThisAttempt = true
                s.currentStage = .sfmMapping
                s.emit(.stageStarted(stage: .sfmMapping))
                if resolvedRunPlan.datasetGeometryRoute == .adoptDirect {
                    guard let datasetPoseSeed = s.metadata.datasetPoseSeed, datasetPoseSeed.route == .adoptDirect else {
                        try s.emitFailure(
                            stage: .sfmMapping,
                            userMessage: "The imported dataset's geometry is missing.",
                            debugMessage: "The adoptDirect route requires metadata.datasetPoseSeed bound to adoptDirect, which was absent at the mapping stage."
                        )
                        throw PipelineError.invalidInput
                    }
                    let stagedSeed = try runner.finalizeImportedPoseSeed(
                        receipt: datasetPoseSeed, paths: paths, selectedFrameManifest: s.selectedFrameManifest,
                        checkCancellation: runner.tooling.checkCancellation,
                        onLog: { self.s.emit(.stageLog(stage: .sfmMapping, line: $0, isError: false)) }
                    )
                    let sparseZero = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
                    try runner.resetDirectory(paths.colmapSparseURL)
                    try FileManager.default.moveItem(at: stagedSeed, to: sparseZero)
                    runner.removeIfExists(stagedSeed.deletingLastPathComponent())
                    try s.writeCheckpoint(stage: .sfmMapping, progress: 0.5, message: "Adopting imported geometry")
                    try runner.requireTextSparseModelFiles(at: sparseZero)
                    if try ColmapTextModelNormalizer.normalizeImagesTxtIfNeeded(
                        at: sparseZero.appendingPathComponent("images.txt"), checkCancellation: runner.tooling.checkCancellation
                    ) {
                        s.emit(.stageLog(stage: .sfmMapping, line: "Normalized the adopted camera model (added missing POINTS2D lines).", isError: false))
                    }
                    let conditioning = try runner.validatedConditionedGeometry(
                        modelDirectory: sparseZero, selectedFrames: s.selectedFrames, requireStrongObservationCoverage: true
                    )
                    let score = ReconstructionScorer.applyingExpectedTotalImages(
                        ReconstructionScorer.parseSparseTextModel(at: sparseZero, expectedTotalImages: s.selectedFrames.count)
                            ?? ReconstructionScore(registeredImages: 0, totalImages: 0, meanReprojectionError: nil),
                        expectedTotalImages: s.selectedFrames.count
                    )
                    s.emit(.stageLog(stage: .sfmMapping, line: "Adopted-model score: \(ReconstructionScorer.summary(score)).", isError: false))
                    guard ReconstructionScorer.isAcceptable(score, capturePath: resolvedRunPlan.capturePath),
                          score.registeredImages == conditioning.residuals.registeredViewCount,
                          score.registeredImages == s.selectedFrames.count else {
                        throw PipelineError.lowQualityReconstruction(score, mapper: "imported-adopted")
                    }
                    guard let adoptedPeakBytes = geometryMemorySampler.sampledPeak() else {
                        throw PipelineError.geometryResidualsUnavailable("Geometry-stage physical memory could not be measured")
                    }
                    let adoptedManifest = (try? runner.loadSelectedFrameManifest(from: paths.framesSelectedManifestURL))
                        ?? s.selectedFrameManifest
                    try runner.persistImportedGeometryArtifact(
                        metadata: &s.metadata, paths: paths, resolvedPlan: resolvedRunPlan, receipt: datasetPoseSeed,
                        selectedFrames: s.selectedFrames, selectedFrameManifest: adoptedManifest,
                        inputSnapshots: s.inputLease.validatedSnapshots(),
                        peakMemoryBytes: adoptedPeakBytes,
                        colmapRuntimeClosure: s.initialColmapRuntimeClosure,
                        acceptedAnalysis: conditioning,
                        currentMappingDurationSeconds: { self.s.stageTiming.elapsedSeconds(.sfmMapping) }
                    )
                    try s.writeCheckpoint(stage: .sfmMapping, progress: 1.0, message: "Imported geometry adopted")
                    s.emit(.stageLog(stage: .sfmMapping, line: "Imported dataset geometry adopted directly.", isError: false))
                } else {
                    guard resolvedRunPlan.datasetGeometryRoute == .seedTriangulate else {
                        try s.emitFailure(
                            stage: .sfmMapping,
                            userMessage: "This dataset's geometry can't be reconstructed.",
                            debugMessage: "The importedPoses backend reached the mapping stage without a recognized dataset geometry route."
                        )
                        throw PipelineError.invalidInput
                    }
                    guard let datasetPoseSeed = s.metadata.datasetPoseSeed else {
                        try s.emitFailure(
                            stage: .sfmMapping,
                            userMessage: "The imported dataset's pose seed is missing.",
                            debugMessage: "The importedPoses backend requires metadata.datasetPoseSeed, which was absent at the mapping stage."
                        )
                        throw PipelineError.invalidInput
                    }
                    let stagedSeed = try runner.finalizeImportedPoseSeed(
                        receipt: datasetPoseSeed, paths: paths, selectedFrameManifest: s.selectedFrameManifest,
                        importedCameraExpectations: importedCameraExpectations,
                        checkCancellation: runner.tooling.checkCancellation,
                        onLog: { self.s.emit(.stageLog(stage: .sfmMapping, line: $0, isError: true)) }
                    )
                    let refinementSeed = paths.colmapRefinementSeedModelURL
                    defer {
                        runner.removeIfExists(refinementSeed.deletingLastPathComponent())
                        runner.removeIfExists(stagedSeed.deletingLastPathComponent())
                    }
                    if try runner.prepareExternalRefinementSeed(
                        rawModelURL: stagedSeed, outputModelURL: refinementSeed, databaseURL: paths.colmapDatabaseURL,
                        checkCancellation: runner.tooling.checkCancellation
                    ) {
                        s.emit(.stageLog(stage: .sfmMapping, line: "Prepared the imported pose seed for the COLMAP feature database.", isError: false))
                    }
                    try s.writeCheckpoint(stage: .sfmMapping, progress: 0, message: "Imported pose refinement started")
                    try s.runLease.revalidateProjectRoot()
                    let acceptance = try await runner.runSeededTriangulationMapping(
                        seedModelURL: refinementSeed, paths: paths, selectedFrames: s.selectedFrames,
                        capturePath: resolvedRunPlan.capturePath,
                        bundleOptions: ColmapBundleAdjustmentOptions(
                            maxNumIterations: resolvedRunPlan.refinementIterationLimit,
                            refineFocalLength: false, refinePrincipalPoint: false, refineExtraParams: false, refineExtrinsics: false
                        ),
                        mapperLabel: "imported-poses", toolLogSectionTitle: "imported_pose_refinement",
                        refinementLogNoun: "imported-pose refinement", scoreLogLabel: "Imported-pose score",
                        beginMappingAttempt: { try self.s.runLease.revalidateProjectRoot(); return try self.s.beginMappingAttempt() },
                        currentMappingAttemptCount: { self.s.mappingAttemptCount },
                        prepareCanonicalTextCandidate: { try await self.s.prepareCanonicalTextCandidate(at: $0, mappingAttemptOrdinal: $1) },
                        emit: s.emit
                    )
                    guard let pairEvidence = s.matching.acceptedPairGraphEvidence else {
                        throw PairGraphEvidenceStoreError.invalidEvidence
                    }
                    s.acceptedGeometry = .imported(
                        pairEvidence: pairEvidence,
                        mapping: acceptance.artifact,
                        conditioning: acceptance.conditioning
                    )
                    s.emit(.stageLog(stage: .sfmMapping, line: "Imported pose seed accepted after triangulation and bounded bundle adjustment.", isError: false))
                }
            }

            private func runColmapMappingAttempt() async throws -> Bool {
                s.completedMappingThisAttempt = true
                s.currentStage = .sfmMapping
                s.emit(.stageStarted(stage: .sfmMapping))
                try runner.resetDirectory(paths.colmapSparseURL)
                try s.writeCheckpoint(stage: .sfmMapping, progress: 0, message: "Camera mapping started")
                let colmapToolLog = ToolLogWriter(fileURL: paths.colmapLogURL, toolName: "colmap")
                colmapToolLog.beginSection(title: "mapper", metadata: [
                    "database": paths.colmapDatabaseURL.path, "images": paths.framesSelectedURL.path,
                    "output": paths.colmapSparseURL.path, "tool": runner.config.toolchain.colmap.path,
                ])
                s.emit(.stageLog(stage: .sfmMapping, line: "Tool log: \(paths.colmapLogURL.lastPathComponent)", isError: false))

                var mappingSucceeded = false
                var lastMappingError: Error?
                var selectedMappedModel: MappedSparseModelCandidate?
                var selectedMappedModelTextIsCanonical = false

                func evaluateMapping(
                    mappingAttemptOrdinal: Int,
                    acceptedRefinementInvocationCount: Int,
                    cadence: IncrementalMappingCadenceArtifact,
                    permitViablePartialRegistration: Bool = false
                ) async throws -> Bool {
                    s.emit(.stageProgress(stage: .sfmMapping, fraction: 0.96, message: "Checking camera solve"))
                    try s.runLease.revalidateProjectRoot()
                    let modelDirs = try runner.mappedSparseModelDirectories(in: paths.colmapSparseURL)
                    let memberships = try ColmapSparseModelMembershipReader(
                        databaseURL: paths.colmapDatabaseURL, selectedImageNames: selectedImageNames
                    ).read(modelDirectories: modelDirs.map(\.url), checkCancellation: runner.tooling.checkCancellation)
                    let membershipByOrder = Dictionary(uniqueKeysWithValues: memberships.models.map { ($0.modelOrder, $0.imageIDs) })

                    var candidates: [MappedSparseModelCandidate] = []
                    var publicationByOrder: [Int: CanonicalModelPublicationArtifact] = [:]
                    var conditioningByOrder: [Int: GeometryConditioningAnalysis] = [:]
                    var firstError: Error?
                    for model in modelDirs {
                        try Task.checkCancellation()
                        do {
                            guard let membership = membershipByOrder[model.order] else { throw PipelineError.outputMissing }
                            let publication = try await s.prepareCanonicalTextCandidate(
                                at: model.url, mappingAttemptOrdinal: mappingAttemptOrdinal
                            )
                            let conditioning = try runner.validatedConditionedGeometry(
                                modelDirectory: model.url, selectedFrames: s.selectedFrames,
                                minimumRegisteredViewCount: membership.count, requireStrongObservationCoverage: false
                            )
                            try s.runLease.revalidateProjectRoot()
                            let report = try await runner.tooling.colmap.runModelAnalyzer(
                                colmapPath: runner.config.toolchain.colmap, modelPath: model.url, environment: [:]
                            )
                            try Task.checkCancellation()
                            try GeometryModelSnapshot.validate(conditioning.modelSnapshot, at: model.url)
                            for line in report.split(separator: "\n", omittingEmptySubsequences: false) {
                                colmapToolLog.append(stream: "stdout", line: String(line))
                            }
                            let score = ReconstructionScorer.applyingExpectedTotalImages(
                                ReconstructionScorer.parseModelAnalyzerOutput(report),
                                expectedTotalImages: s.selectedFrames.count
                            )
                            guard score.registeredImages == membership.count,
                                  conditioning.residuals.registeredViewCount == membership.count else {
                                throw PipelineError.geometryRegisteredImagesMismatch
                            }
                            publicationByOrder[model.order] = publication
                            conditioningByOrder[model.order] = conditioning
                            candidates.append(MappedSparseModelCandidate(url: model.url, order: model.order, score: score))
                        } catch {
                            if error is CancellationError { throw error }
                            try Task.checkCancellation()
                            if firstError == nil { firstError = error }
                            let reason = error is PipelineError
                                ? runner.failureMessages(for: error, stage: .sfmMapping).debugMessage
                                : "The model could not be inspected."
                            s.emit(.stageLog(stage: .sfmMapping, line: "Rejected COLMAP model \(model.order). \(PipelineRunner.sanitizeToolLogLine(reason))", isError: true))
                        }
                    }
                    guard !candidates.isEmpty else { throw firstError ?? PipelineError.outputMissing }
                    let residualValidatedOrders = Set(candidates.map(\.order))
                    let ranked = PipelineRunner.rankedMappedSparseModels(candidates, capturePath: resolvedRunPlan.capturePath)
                    guard !ranked.isEmpty else { throw PipelineError.outputMissing }

                    var preferredValidationErr: Error?
                    var preferredLowScore: ReconstructionScore?
                    var preferredFragmentation: MappingFragmentationEvidence?
                    let admittedViewCount = s.matching.acceptedPairGraphEvidence?.admittedViewCount ?? s.selectedFrames.count
                    let admittedImageIDs = s.matching.acceptedPairGraphEvidence?.dominantComponentImageNames().map { names in
                        Set(memberships.imageNamesByID.compactMap { names.contains($1) ? $0 : nil })
                    }

                    for selected in ranked {
                        let score = selected.score
                        let strictOK = ReconstructionScorer.isAcceptable(
                            score, admittedTotalImages: admittedViewCount, capturePath: resolvedRunPlan.capturePath
                        )
                        let viablePartial = !strictOK && permitViablePartialRegistration && ReconstructionScorer.isViablePartialRegistration(
                            score, admittedTotalImages: admittedViewCount, capturePath: resolvedRunPlan.capturePath
                        )
                        guard strictOK || viablePartial else {
                            if preferredLowScore == nil { preferredLowScore = score }
                            continue
                        }
                        let modelLabel = String(selected.order)
                        do {
                            guard let pub = publicationByOrder[selected.order],
                                  let cond = conditioningByOrder[selected.order] else { throw PipelineError.outputMissing }
                            try GeometryModelSnapshot.validate(cond.modelSnapshot, at: selected.url)
                            if let frag = PipelineRunner.mappingFragmentationEvidence(
                                selected: selected, candidates: candidates, memberships: memberships.models,
                                residualValidatedModelOrders: residualValidatedOrders,
                                totalSelectedViewCount: s.selectedFrames.count, admittedImageIDs: admittedImageIDs
                            ) {
                                if preferredFragmentation == nil { preferredFragmentation = frag }
                                s.emit(.stageLog(
                                    stage: .sfmMapping,
                                    line: "Rejected COLMAP model \(modelLabel): it omitted \(frag.omittedRecoverableViewCount) views that reconstructed in credible sibling models (\(frag.selectedRegisteredViewCount)/\(frag.credibleUnionRegisteredViewCount) selected/union).",
                                    isError: true
                                ))
                                continue
                            }
                            s.emit(.stageProgress(stage: .sfmMapping, fraction: 0.99, message: "Validating camera solve"))
                            if score.registeredImages < score.totalImages {
                                s.emit(.stageLog(
                                    stage: .sfmMapping,
                                    line: "Placed \(score.registeredImages) of \(score.totalImages) photos for training.",
                                    isError: viablePartial
                                ))
                            }
                            guard let pairEvidence = s.matching.acceptedPairGraphEvidence else {
                                throw PairGraphEvidenceStoreError.invalidEvidence
                            }
                            s.emit(.stageLog(stage: .sfmMapping, line: "Selected COLMAP model \(modelLabel) (\(score.registeredImages)/\(score.totalImages) registered views).", isError: false))
                            s.emit(.stageLog(stage: .sfmMapping, line: "Reconstruction score (colmap): \(ReconstructionScorer.summary(score)).", isError: false))
                            selectedMappedModel = selected
                            selectedMappedModelTextIsCanonical = true
                            let mapping = MappingArtifact(
                                modelCount: memberships.modelCount,
                                largestModelRegisteredViewCount: memberships.largestModelRegisteredViewCount,
                                secondLargestModelRegisteredViewCount: memberships.secondLargestModelRegisteredViewCount,
                                unionRegisteredViewCount: memberships.unionRegisteredViewCount,
                                attemptCount: s.mappingAttemptCount,
                                acceptedMappingAttemptOrdinal: mappingAttemptOrdinal,
                                acceptedRefinementKind: .incrementalGlobal,
                                acceptedRefinementInvocationCount: acceptedRefinementInvocationCount,
                                plannedIncrementalCadence: resolvedRunPlan.incrementalMappingCadence,
                                incrementalCadence: cadence,
                                cadenceFallbackTrigger: s.activeCadenceFallbackTrigger,
                                canonicalModelPublication: pub,
                                fallbackReason: nil
                            )
                            runner.warnIfWeakAcceptedSolve(score: score, mapper: "colmap", emit: s.emit)
                            s.acceptedGeometry = .classical(
                                pairEvidence: pairEvidence,
                                mapping: mapping,
                                conditioning: cond,
                                partialRegistrationViewCount: viablePartial ? score.registeredImages : nil
                            )
                            return true
                        } catch {
                            if error is CancellationError { throw error }
                            try Task.checkCancellation()
                            if preferredValidationErr == nil {
                                preferredValidationErr = PipelineRunner.normalizedUnusableSparseModelError(error)
                            }
                            s.emit(.stageLog(stage: .sfmMapping, line: "Rejected COLMAP model \(modelLabel) because its measured geometry did not pass validation; trying the next reconstruction candidate.", isError: true))
                        }
                    }

                    if let preferredFragmentation { lastMappingError = PipelineError.fragmentedReconstruction(preferredFragmentation) }
                    else if let preferredValidationErr { lastMappingError = preferredValidationErr }
                    else if let preferredLowScore { lastMappingError = PipelineError.lowQualityReconstruction(preferredLowScore, mapper: "colmap") }
                    else { lastMappingError = PipelineError.outputMissing }
                    return false
                }

                mappingAttemptLoop: while true {
                    let cadence = s.activeIncrementalCadence
                    let mappingProgress = ColmapMappingProgressTracker(totalImages: s.selectedFrames.count)
                    lastMappingError = nil
                    selectedMappedModel = nil
                    selectedMappedModelTextIsCanonical = false
                    s.acceptedGeometry = nil
                    mappingSucceeded = false

                    guard let pairEvidence = s.matching.acceptedPairGraphEvidence else {
                        throw PairGraphEvidenceStoreError.invalidEvidence
                    }
                    let mapperContext = try pairEvidence.mapperWorkerInvocationContext()
                    s.activeMapperGraphContext = mapperContext
                    let mappingAttemptOrdinal = try s.beginMappingAttempt()
                    try runner.resetDirectory(paths.colmapSparseURL)
                    let imageNamesByID = (ColmapDatabaseProgressPoller(databasePath: paths.colmapDatabaseURL).readImageRecords() ?? [:])
                        .mapValues(\.name)
                    s.emit(.sfmMappingAttemptStarted(attempt: mappingAttemptOrdinal, totalImageCount: s.selectedFrames.count))
                    let liveSnapshots = runner.startMapperSnapshotWatcher(
                        paths: paths, attempt: mappingAttemptOrdinal, totalImageCount: s.selectedFrames.count, emit: s.emit,
                        diagnostic: { colmapToolLog.append(stream: "easysplat", line: $0) }
                    )
                    do {
                        try s.runLease.revalidateProjectRoot()
                        try runner.removeItemIfPresent(paths.sfmFisherURL)
                        var mapperEnv = ["EASYSPLAT_EXPORT_POINTS3D_FISHER": paths.sfmFisherURL.path]
                        if s.activeCadenceFallbackTrigger != nil {
                            mapperEnv["EASYSPLAT_DISABLE_METAL_GLOBAL_SFM"] = "1"
                            colmapToolLog.append(stream: "easysplat", line: "Cadence fallback: using the incremental mapper.")
                        }
                        try await runner.tooling.colmap.runMapper(
                            colmapPath: runner.config.toolchain.colmap, database: paths.colmapDatabaseURL,
                            imagePath: paths.framesSelectedURL, outputPath: paths.colmapSparseURL,
                            environment: mapperEnv,
                            mapperOptions: try ColmapMapperOptions(
                                globalFramesRatio: cadence.globalFramesRatio, globalPointsRatio: cadence.globalPointsRatio,
                                localMaxRefinements: cadence.localMaxRefinements, globalMaxRefinements: cadence.globalMaxRefinements,
                                globalMaxNumIterations: resolvedRunPlan.refinementIterationLimit,
                                localMaxNumIterations: cadence.localMaxNumIterations,
                                localFunctionTolerance: cadence.localFunctionTolerance,
                                globalFunctionTolerance: cadence.globalFunctionTolerance,
                                localImageCount: cadence.localImageCount, randomSeed: resolvedRunPlan.runSeed,
                                refineFocalLength: true
                            ),
                            mapperContext: mapperContext, snapshots: liveSnapshots?.options
                        ) { line, isErr in
                            colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line)
                            let sanitized = PipelineRunner.sanitizeToolLogLine(line)
                            let effErr = PipelineRunner.normalizedToolLogIsError(sanitized, isError: isErr)
                            if PipelineRunner.shouldEmitToolLogLine(sanitized, isError: effErr) {
                                self.s.emit(.stageLog(stage: .sfmMapping, line: sanitized, isError: effErr))
                            }
                            if let update = mappingProgress.ingest(line) {
                                self.s.emit(.stageProgress(stage: .sfmMapping, fraction: update.fraction, message: update.message))
                            }
                            for reg in mappingProgress.ingestRegistrations(line, attempt: mappingAttemptOrdinal, imageNamesByID: imageNamesByID) {
                                self.s.emit(.sfmImageRegistered(registration: reg))
                            }
                        }
                        await liveSnapshots?.watcher.stop()
                    } catch {
                        await liveSnapshots?.watcher.stop()
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        lastMappingError = PipelineRunner.normalizedUnusableSparseModelError(error)
                    }

                    if lastMappingError == nil {
                        func runEvaluation(permitPartial: Bool) async throws -> Bool {
                            do {
                                return try await evaluateMapping(
                                    mappingAttemptOrdinal: mappingAttemptOrdinal,
                                    acceptedRefinementInvocationCount: mappingProgress.globalRefinementInvocationCount,
                                    cadence: cadence,
                                    permitViablePartialRegistration: permitPartial
                                )
                            } catch {
                                if error is CancellationError || Task.isCancelled {
                                    try s.workerExecutionRecorder.recordMapperEvaluation(
                                        mappingAttemptOrdinal: mappingAttemptOrdinal,
                                        evaluation: ColmapMapperEvaluationEvidence(status: .interrupted, fallbackTrigger: nil)
                                    )
                                    throw CancellationError()
                                }
                                lastMappingError = PipelineRunner.normalizedUnusableSparseModelError(error)
                                return false
                            }
                        }
                        mappingSucceeded = try await runEvaluation(permitPartial: false)
                        if !mappingSucceeded, let pipelineError = lastMappingError as? PipelineError,
                           case .lowQualityReconstruction(let rejectedScore, _) = pipelineError,
                           PipelineRunner.mappingCadenceFallbackTrigger(after: lastMappingError) == nil
                               || IncrementalMappingCadencePolicy.fallbackCadence(
                                   planned: resolvedRunPlan.incrementalMappingCadence, active: cadence, existingTrigger: s.activeCadenceFallbackTrigger
                               ) == nil,
                           PipelineRunner.nextPairRecoveryLevel(
                               after: s.matching.recoveryLevel, imageCount: s.selectedFrames.count, pairingPolicy: resolvedRunPlan.pairingPolicy
                           ) == nil || s.colmapMatchOptions.descriptorMatcher != .faiss,
                           ReconstructionScorer.isViablePartialRegistration(
                               rejectedScore, admittedTotalImages: s.matching.acceptedPairGraphEvidence?.admittedViewCount ?? s.selectedFrames.count,
                               capturePath: resolvedRunPlan.capturePath
                           ) {
                            mappingSucceeded = try await runEvaluation(permitPartial: true)
                        }
                        let evaluation = ColmapMapperEvaluationEvidence(
                            status: mappingSucceeded ? .accepted : (lastMappingError is PipelineError ? .rejected : .failed),
                            fallbackTrigger: mappingSucceeded ? nil : PipelineRunner.mappingCadenceFallbackTrigger(after: lastMappingError)
                        )
                        try s.workerExecutionRecorder.recordMapperEvaluation(
                            mappingAttemptOrdinal: mappingAttemptOrdinal, evaluation: evaluation
                        )
                    }

                    if mappingSucceeded { break mappingAttemptLoop }
                    guard let trigger = PipelineRunner.mappingCadenceFallbackTrigger(after: lastMappingError),
                          let fallbackCadence = IncrementalMappingCadencePolicy.fallbackCadence(
                              planned: resolvedRunPlan.incrementalMappingCadence, active: cadence,
                              existingTrigger: s.activeCadenceFallbackTrigger
                          ) else { break mappingAttemptLoop }

                    let verifiedEvidence = try PairGraphEvidenceStore.loadVerified(
                        from: paths.pairGraphEvidenceURL, expectedImageNames: selectedImageNames,
                        databaseURL: paths.colmapDatabaseURL, projectPaths: paths
                    )
                    try PairGraphEvidenceStore.validateSchedule(verifiedEvidence, resolvedPlan: resolvedRunPlan, groups: selectedPairGroups)
                    try PairGraphEvidenceStore.validateWorkerExecution(verifiedEvidence, workerExecution: try s.workerExecutionRecorder.validatedArtifact())
                    let verifiedCtx = try verifiedEvidence.mapperWorkerInvocationContext()
                    guard verifiedCtx == mapperContext else { throw PairGraphEvidenceStoreError.invalidEvidence }
                    s.matching.acceptedPairGraphEvidence = verifiedEvidence
                    s.activeMapperGraphContext = verifiedCtx
                    s.activeIncrementalCadence = fallbackCadence
                    s.activeCadenceFallbackTrigger = trigger
                    s.recordMappingFallback(trigger.diagnosticReason)
                    try s.persistGeometryRecovery()
                    try runner.resetDirectory(paths.colmapSparseURL)
                    s.emit(.stageLog(stage: .sfmMapping, line: "Retrying camera placement with the incremental mapper.", isError: true))
                }

                if !mappingSucceeded {
                    let recoveryReason: String? = if let pe = lastMappingError as? PipelineError, case .fragmentedReconstruction = pe {
                        "Camera mapping split recoverable views across separate models"
                    } else if PipelineRunner.shouldRecoverPairGraph(after: lastMappingError) {
                        "Reconstruction coverage was below the acceptance gate"
                    } else { nil }
                    if let recoveryReason, try advancePairRecovery(recoveryReason) {
                        return false
                    }
                    let terminalError = lastMappingError ?? PipelineError.lowQualityReconstruction(
                        .init(registeredImages: 0, totalImages: 0, meanReprojectionError: nil), mapper: nil
                    )
                    let msg = runner.failureMessages(for: terminalError, stage: .sfmMapping)
                    try s.emitFailure(stage: .sfmMapping, userMessage: msg.userMessage, debugMessage: msg.debugMessage)
                    throw terminalError
                }

                guard let selectedMappedModel else { throw PipelineError.outputMissing }
                try Task.checkCancellation()
                try runner.publishCanonicalSparseModel(from: selectedMappedModel.url, at: paths.colmapSparseURL)
                let canonicalModel = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
                let converted: Bool
                if selectedMappedModelTextIsCanonical {
                    try runner.requireTextSparseModelFiles(at: canonicalModel)
                    converted = false
                } else {
                    try s.runLease.revalidateProjectRoot()
                    converted = try await runner.ensureTextSparseModelFiles(at: canonicalModel, prepareConditioning: true)
                }
                if converted {
                    s.emit(.stageLog(stage: .sfmMapping, line: "Converted sparse model to COLMAP text format for training compatibility.", isError: false))
                }
                // FIXME: some sparse writers drop the blank POINTS2D line on 0-obs images and wreck naive parsers
                if try ColmapTextModelNormalizer.normalizeImagesTxtIfNeeded(at: canonicalModel.appendingPathComponent("images.txt")) {
                    s.emit(.stageLog(stage: .sfmMapping, line: "Normalized COLMAP model (added missing POINTS2D lines to images.txt).", isError: false))
                }
                return true
            }
        }
    }

    private func acquireProjectRunLease() throws -> PipelineRunLeaseHandle {
        if let owner = config.borrowedProjectRunLeaseOwner {
            return .borrowed(try owner.claimBorrow(for: projectURL))
        }
        let lease = try ProjectRunLease.acquire(projectURL: projectURL, registryURL: tooling.projectRunLeaseRegistryURL())
        tooling.projectRunLeaseDidAcquire()
        return .owned(lease)
    }

    private func cancellationFlag() -> @Sendable () -> Bool {
        let check = tooling.checkCancellation
        return { (try? check()) == nil }
    }

    private func prepareCompletedPublication(
        metadata: ProjectMetadata, resolvedRunPlan: ResolvedRunPlan, paths: ProjectPaths
    ) throws -> PreparedCompletedPublication {
        let geometry = try GeometryArtifactStore.load(
            from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input
        )
        let training = try TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths)
        let derivation = try currentMsplatDatasetDerivation(
            paths: paths, geometryArtifact: geometry, recorded: training.datasetDerivation.preparationKind,
            maxImageSize: resolvedRunPlan.maximumImageDimension
        )
        guard derivation == training.datasetDerivation else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("training dataset")
        }
        return PreparedCompletedPublication(geometry: geometry, training: training, datasetDerivation: derivation)
    }

    private func publishCompletedTrainingResult(
        metadata: ProjectMetadata, resolvedRunPlan: ResolvedRunPlan, inputs: PreparedCompletedPublication,
        paths: ProjectPaths, runLease: ProjectRunLease
    ) throws -> ValidatedPublishedResult {
        guard let publicationID = metadata.pendingPublicationID else {
            throw PublishedResultPairError.publicationConflict("the current run has no durable publication identity")
        }
        let shouldCancel = cancellationFlag()
        return try runLease.withValidatedProjectRootDescriptor { descriptor in
            try PublishedResultPublisher.publishCompletedTraining(
                metadata: metadata, resolvedRunPlan: resolvedRunPlan, geometry: inputs.geometry,
                paths: paths, projectRootDescriptor: descriptor, publicationID: publicationID,
                publishedAt: tooling.publicationDate(), expectedDatasetDerivation: inputs.datasetDerivation,
                pairOperations: tooling.publishedResultPairOperations, shouldCancel: shouldCancel,
                persistPreparedManifest: tooling.persistPreparedTrainingManifest
            )
        }
    }

    private func recordPublishedStageTimings(
        _ stageTimings: [StageTimingRecord], publishedResult: ValidatedPublishedResult,
        paths: ProjectPaths, runLease: ProjectRunLease
    ) throws -> ValidatedPublishedResult {
        guard let generation = publishedResult.generation else {
            throw PublishedResultPairError.publicationConflict("the validated result has no bound publication generation")
        }
        let shouldCancel = cancellationFlag()
        return try runLease.withValidatedProjectRootDescriptor { descriptor in
            try PublishedResultPairStore.recordStageTimings(
                stageTimings, expectedGeneration: generation, projectPaths: paths,
                projectRootDescriptor: descriptor, operations: tooling.publishedResultPairOperations, shouldCancel: shouldCancel
            )
        }
    }

    private func finalizePublishedResult(
        metadata: inout ProjectMetadata, publishedResult: ValidatedPublishedResult,
        paths: ProjectPaths, runLease: ProjectRunLease, emit: @Sendable (PipelineEvent) -> Void
    ) throws -> ProjectMetadata {
        metadata.state = PipelineState(stage: .done, lastError: nil)
        metadata.lastRunStartedAt = nil
        metadata.pendingPublicationID = nil
        let persisted = try persistFinalMetadataForCurrentPublishedResult(
            metadata, expected: publishedResult, paths: paths, runLease: runLease
        )
        do {
            try retireCompletedTrainingForCurrentPublication(
                paths: paths, publishedResult: publishedResult, projectID: persisted.id, runLease: runLease
            )
        } catch let leaseError as ProjectRunLeaseError {
            throw leaseError
        } catch {
            emit(.stageLog(stage: .done, line: "Could not remove disposable training files: \(error.localizedDescription)", isError: true))
        }
        return persisted
    }

    private func persistFinalMetadataForCurrentPublishedResult(
        _ metadata: ProjectMetadata, expected: ValidatedPublishedResult, paths: ProjectPaths, runLease: ProjectRunLease
    ) throws -> ProjectMetadata {
        guard let generation = expected.generation else {
            throw PublishedResultPairError.publicationConflict("the validated result has no bound publication generation")
        }
        let shouldCancel = cancellationFlag()
        var persistedMetadata: ProjectMetadata?
        let committed = try runLease.withValidatedProjectRootDescriptor { descriptor in
            try PublishedResultPairStore.commitReceiptBoundStateIf(
                projectPaths: paths, projectRootDescriptor: descriptor, expectedGeneration: generation,
                operations: tooling.publishedResultPairOperations, shouldCancel: shouldCancel,
                afterValidation: {
                    persistedMetadata = try self.persistRequiredMetadata(
                        metadata, paths: paths, runLease: runLease, operation: .finalCompletion, stage: .done,
                        publishedGeometryDigest: expected.receipt.lineage.trainingGeometryDigest
                    )
                }
            )
        }
        guard committed, let persistedMetadata else {
            throw PublishedResultPairError.publicationConflict("the canonical result changed before final completion")
        }
        return persistedMetadata
    }

    private func retireCompletedTrainingForCurrentPublication(
        paths: ProjectPaths, publishedResult: ValidatedPublishedResult, projectID: UUID, runLease: ProjectRunLease
    ) throws {
        guard publishedResult.receipt.projectID == projectID, let generation = publishedResult.generation else {
            throw PublishedResultPairError.publicationConflict("the validated result has no bound publication generation")
        }
        let committed = try runLease.withValidatedProjectRootDescriptor { descriptor in
            try PublishedResultPairStore.commitReceiptBoundStateIf(
                projectPaths: paths, projectRootDescriptor: descriptor, expectedGeneration: generation,
                operations: tooling.publishedResultPairOperations, shouldCancel: { false },
                afterValidation: {
                    try self.removeDisposableCompletedTrainingPayload(
                        paths: paths, projectRootDescriptor: descriptor,
                        publishedResult: publishedResult, operations: self.tooling.trainingFilesystemOperations
                    )
                }
            )
        }
        guard committed else {
            throw PublishedResultPairError.publicationConflict("the canonical result changed before training cleanup")
        }
    }

    private func reconcilePipelineStartupArtifacts(paths: ProjectPaths, runLease: ProjectRunLease) throws {
        let shouldCancel = cancellationFlag()
        let cleanup = try runLease.withValidatedProjectRootDescriptor { descriptor in
            try PublishedResultPairStore.reconcileIfPresent(
                projectPaths: paths, projectRootDescriptor: descriptor,
                operations: tooling.publishedResultPairOperations, shouldCancel: shouldCancel
            )
            return try TrainingArtifactStore.reconcileDisposableCompletedPayloadForPipelineStartup(
                paths: paths, projectRootDescriptor: descriptor,
                publishedResultOperations: tooling.publishedResultPairOperations,
                trainingOperations: tooling.trainingFilesystemOperations, shouldCancel: shouldCancel
            )
        }
        switch cleanup {
        case .noTraining, .noJournal, .completed: break
        case .requiresPublishedResult, .deferredConflict: throw TrainingArtifactStoreError.invalidManifest
        }
    }

    private func validateInitialPublicationBinding(_ binding: InitialProjectPublicationBinding, runLease: ProjectRunLease) throws {
        try runLease.withLockedProjectRootDescriptor { descriptor in
            try binding.validate(projectURL: projectURL, projectRootDescriptor: descriptor)
        }
    }

    private func loadAuthenticatedStartupMetadata(
        paths: ProjectPaths, runLease: ProjectRunLease, freshPublicationAttestation: FreshProjectPublicationAttestation?
    ) throws -> ProjectMetadata {
        if let freshPublicationAttestation {
            let metadata = try loadBoundMetadata(runLease: runLease)
            try freshPublicationAttestation.consume(projectURL: projectURL, metadata: metadata)
            return metadata
        }
        try reconcilePipelineStartupArtifacts(paths: paths, runLease: runLease)
        let metadata = try loadBoundMetadata(runLease: runLease)
        try tooling.validateVideoInputs(metadata, paths)
        // A retrain interrupted in an older version has no saved camera basis.
        // Remember which geometry the edits belong to before replacing the pair.
        guard metadata.state.stage != .done, metadata.viewerPreferences.retainedCapture == nil,
              FileManager.default.fileExists(atPath: paths.outputSplatReceiptURL.path) else { return metadata }
        return try runLease.withValidatedProjectRootDescriptor { descriptor in
            guard case .available(let previous) = try PublishedResultPairStore.resolve(
                projectPaths: paths, projectRootDescriptor: descriptor, shouldCancel: cancellationFlag()
            ), previous.receipt.projectID == metadata.id else { return metadata }
            return try ProjectMetadataStore.update(atProjectRootDescriptor: descriptor) { current in
                guard current.id == metadata.id else { throw ProjectMetadataStore.SaveError.projectChanged }
                current.viewerPreferences.retainedCapture = .init(
                    geometryDigest: previous.receipt.lineage.trainingGeometryDigest,
                    opening: nil, up: nil, crop: nil, carriesWholeScene: nil
                )
            }
        }
    }

    @discardableResult
    private func persistBoundMetadata(
        _ metadata: ProjectMetadata, paths: ProjectPaths, runLease: ProjectRunLease,
        operation: PipelineMetadataWriteOperation, stage: PipelineStage,
        originalProcessingFailure: PipelinePresentedProcessingFailure? = nil
    ) throws -> ProjectMetadata {
        try persistRequiredMetadata(
            metadata, paths: paths, runLease: runLease, operation: operation,
            stage: stage, originalProcessingFailure: originalProcessingFailure
        )
    }

    private func loadBoundMetadata(runLease: ProjectRunLease) throws -> ProjectMetadata {
        try runLease.withLockedProjectRootDescriptor { descriptor in
            try ProjectMetadataStore.load(fromProjectRootDescriptor: descriptor)
        }
    }

    private func prepareCompletedTrainingRestart(
        metadata: inout ProjectMetadata, lastDurableMetadata: inout ProjectMetadata,
        paths: ProjectPaths, runLease: ProjectRunLease
    ) throws {
        metadata.state = PipelineState(stage: .trainSplat, lastError: nil)
        metadata.checkpoint = nil
        lastDurableMetadata = try persistBoundMetadata(
            metadata, paths: paths, runLease: runLease, operation: .runStart, stage: .trainSplat
        )
        try runLease.withLockedProjectRootDescriptor { descriptor in
            try TrainingArtifactStore.discardCompletedPayload(
                paths: paths, projectRootDescriptor: descriptor, operations: tooling.trainingFilesystemOperations
            )
        }
    }

    @discardableResult
    package func persistRequiredMetadata(
        _ metadata: ProjectMetadata, paths: ProjectPaths, runLease: ProjectRunLease? = nil,
        operation: PipelineMetadataWriteOperation, stage: PipelineStage,
        originalProcessingFailure: PipelinePresentedProcessingFailure? = nil,
        publishedGeometryDigest: String? = nil,
        beforeCommit: () throws -> Void = {}
    ) throws -> ProjectMetadata {
        do {
            try tooling.metadataWriter(metadata, paths.metadataURL, operation, stage)
        } catch {
            throw PipelineMetadataPersistenceFailure(
                operation: operation, stage: stage, persistenceError: error,
                originalProcessingFailure: originalProcessingFailure
            )
        }
        try beforeCommit()
        do {
            if let runLease {
                try runLease.withLockedProjectRootDescriptor { descriptor in
                    try ProjectMetadataStore.savePreservingUserEditableFields(
                        metadata, toProjectRootDescriptor: descriptor, publishedGeometryDigest: publishedGeometryDigest
                    )
                }
            } else {
                try ProjectMetadataStore.savePreservingUserEditableFields(
                    metadata, to: paths.metadataURL, publishedGeometryDigest: publishedGeometryDigest
                )
            }
            return metadata
        } catch {
            throw PipelineMetadataPersistenceFailure(
                operation: operation, stage: stage, persistenceError: error,
                originalProcessingFailure: originalProcessingFailure
            )
        }
    }

    func prepareStartupRuntimeInputLease(
        metadata: ProjectMetadata, paths: ProjectPaths, pairingPolicy: ResolvedPairingPolicy?,
        freshPublicationAttestation: FreshProjectPublicationAttestation?
    ) throws -> RuntimeInputSnapshotLease {
        let lease = try tooling.prepareRuntimeInputLease(metadata, paths, pairingPolicy)
        do {
            try lease.validate()
            try freshPublicationAttestation?.completeConsumption()
            return lease
        } catch {
            lease.discard()
            throw error
        }
    }
}
