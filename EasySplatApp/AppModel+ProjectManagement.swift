import EasySplatCore
import Foundation
import OSLog

private let projectLibraryLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.easysplat.app",
    category: "ProjectLibrary"
)

private final class SynchronizedAppValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Value
    init(_ value: Value) { storedValue = value }
    var value: Value { lock.withLock { storedValue } }
    func set(_ value: Value) { lock.withLock { storedValue = value } }
}

struct RunTimingBoundary: Sendable {
    struct Sample: Sendable, Equatable { let wallClock: Date; let monotonicSeconds: TimeInterval }
    let startedAt: Date
    private let elapsed: @Sendable () -> TimeInterval

    static func capture() -> RunTimingBoundary {
        let clock = ContinuousClock()
        let start = clock.now
        return RunTimingBoundary(startedAt: Date()) {
            let c = (clock.now - start).components
            return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
        }
    }

    static func capture(sample: @escaping @Sendable () -> Sample) -> RunTimingBoundary {
        let started = sample()
        return RunTimingBoundary(startedAt: started.wallClock) { sample().monotonicSeconds - started.monotonicSeconds }
    }

    func elapsedSeconds() -> TimeInterval {
        let seconds = elapsed()
        return (seconds.isFinite && seconds >= 0) ? seconds : 0
    }
}

struct PendingResultViewerTiming: Sendable {
    enum Phase: Sendable, Equatable { case awaitingViewerReady, updatingReceipt }
    let generationID: UUID
    let projectID: UUID
    let projectURL: URL
    let outputURL: URL
    let expectedPublicationID: UUID
    let expectedGeneration: PublishedResultGeneration?
    let boundary: RunTimingBoundary?
    var firstReadyElapsedSeconds: TimeInterval?
    var phase: Phase
}

private struct ResultViewerTimingCommitRequest: Sendable {
    let generationID: UUID
    let projectID: UUID
    let projectURL: URL
    let outputURL: URL
    let expectedPublicationID: UUID
    let expectedGeneration: PublishedResultGeneration?
    let elapsedSeconds: TimeInterval
    let isMetadataHealing: Bool
}

private enum ResultViewerTimingWorkerResult: Sendable { case recorded(ProjectMetadata), retired }
private enum ResultViewerTimingCommitError: Error { case invalidProjectState }

extension AppModel {
    func prepareResultViewerTiming(
        projectID: UUID, projectURL: URL, outputURL: URL,
        expectedPublicationID: UUID? = nil, expectedGeneration: PublishedResultGeneration? = nil, boundary: RunTimingBoundary
    ) {
        cancelResultViewerTiming()
        guard let expectedPublicationID,
              outputURL.standardizedFileURL.path == ProjectPaths(root: projectURL).outputSplatURL.standardizedFileURL.path else { return }
        pendingResultViewerTiming = PendingResultViewerTiming(
            generationID: UUID(), projectID: projectID, projectURL: projectURL, outputURL: outputURL,
            expectedPublicationID: expectedPublicationID, expectedGeneration: expectedGeneration,
            boundary: boundary, firstReadyElapsedSeconds: nil, phase: .awaitingViewerReady
        )
    }

    func prepareResultViewerTimingMetadataHealing(
        projectID: UUID, projectURL: URL, outputURL: URL,
        expectedPublicationID: UUID, expectedGeneration: PublishedResultGeneration? = nil, elapsedSeconds: TimeInterval
    ) {
        guard elapsedSeconds.isFinite, elapsedSeconds >= 0,
              outputURL.standardizedFileURL.path == ProjectPaths(root: projectURL).outputSplatURL.standardizedFileURL.path else { return }
        cancelResultViewerTiming()
        pendingResultViewerTiming = PendingResultViewerTiming(
            generationID: UUID(), projectID: projectID, projectURL: projectURL, outputURL: outputURL,
            expectedPublicationID: expectedPublicationID, expectedGeneration: expectedGeneration,
            boundary: nil, firstReadyElapsedSeconds: elapsedSeconds, phase: .awaitingViewerReady
        )
    }

    func resultViewerDidBecomeReady(projectURL: URL, outputURL: URL) {
        guard viewState == .viewer, !isShowingPreviousResult,
              ProjectSummary.hasSameLocation(currentProjectURL, projectURL),
              ProjectSummary.hasSameLocation(outputPlyURL, outputURL),
              var pending = pendingResultViewerTiming,
              ProjectSummary.hasSameLocation(pending.projectURL, projectURL),
              ProjectSummary.hasSameLocation(pending.outputURL, outputURL),
              pending.phase == .awaitingViewerReady, resultViewerTimingTask == nil else { return }
        let elapsedSeconds: TimeInterval
        if let recorded = pending.firstReadyElapsedSeconds { elapsedSeconds = recorded }
        else if let boundary = pending.boundary { elapsedSeconds = boundary.elapsedSeconds(); pending.firstReadyElapsedSeconds = elapsedSeconds }
        else { pendingResultViewerTiming = nil; return }
        pending.phase = .updatingReceipt
        pendingResultViewerTiming = pending

        let request = ResultViewerTimingCommitRequest(
            generationID: pending.generationID, projectID: pending.projectID, projectURL: pending.projectURL,
            outputURL: pending.outputURL, expectedPublicationID: pending.expectedPublicationID,
            expectedGeneration: pending.expectedGeneration, elapsedSeconds: elapsedSeconds, isMetadataHealing: pending.boundary == nil
        )
        let metadataLoader = projectMetadataDescriptorLoader
        let metadataUpdater = projectMetadataUpdater
        let leaseAcquirer = projectRunLeaseOwnerAcquirer
        let receiptUpdater = resultViewerTimingReceiptUpdater
        let pairOperations = resultViewerTimingPairOperations
        resultViewerTimingTask = Task.detached(priority: .utility) { [weak self] in
            let result = Self.performResultViewerTimingCommit(
                request: request, metadataLoader: metadataLoader, metadataUpdater: metadataUpdater,
                leaseAcquirer: leaseAcquirer, receiptUpdater: receiptUpdater, pairOperations: pairOperations
            )
            await self?.finishResultViewerTimingCommit(result, generationID: request.generationID)
        }
    }

    nonisolated private static func performResultViewerTimingCommit(
        request: ResultViewerTimingCommitRequest, metadataLoader: ProjectMetadataDescriptorLoader,
        metadataUpdater: ProjectMetadataUpdater, leaseAcquirer: ProjectRunLeaseOwnerAcquirer,
        receiptUpdater: ResultViewerTimingReceiptUpdater, pairOperations: PublishedResultPairOperations
    ) -> ResultViewerTimingWorkerResult {
        do {
            let leaseOwner = try AppProjectRunLeaseOwner(projectURL: request.projectURL, acquire: leaseAcquirer)
            defer { leaseOwner.release() }
            return try leaseOwner.withValidatedProjectRootDescriptor { descriptor in
                guard request.outputURL.standardizedFileURL.path == ProjectPaths(root: request.projectURL).outputSplatURL.standardizedFileURL.path else {
                    return .retired
                }
                guard let metadata = try? loadResultViewerTimingMetadata(descriptor: descriptor, loader: metadataLoader),
                      isCurrentResultViewerTimingMetadata(metadata, projectID: request.projectID),
                      let resolvedRunPlan = metadata.resolvedRunPlan else { return .retired }
                if let recorded = metadata.createToViewerReadySeconds, recorded != request.elapsedSeconds { return .retired }
                let elapsedSeconds = request.elapsedSeconds
                guard elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return .retired }

                let projectPaths = ProjectPaths(root: request.projectURL)
                let committedGeneration: PublishedResultGeneration
                var allowingFirstViewerTimingTransition = false
                if request.isMetadataHealing {
                    guard !Task.isCancelled else { return .retired }
                    if let expectedGeneration = request.expectedGeneration {
                        guard try PublishedResultPairStore.commitReceiptBoundStateIf(
                            projectPaths: projectPaths, projectRootDescriptor: descriptor,
                            expectedGeneration: expectedGeneration, expectedViewerReadySeconds: elapsedSeconds,
                            operations: pairOperations, shouldCancel: { Task.isCancelled }, afterValidation: {}
                        ) else { return .retired }
                        committedGeneration = expectedGeneration
                    } else {
                        guard let result = try PublishedResultPublisher.resolveCompletedTraining(
                            metadata: metadata, resolvedRunPlan: resolvedRunPlan, paths: projectPaths,
                            projectRootDescriptor: descriptor, pairOperations: pairOperations, shouldCancel: { Task.isCancelled }
                        ), !Task.isCancelled,
                              result.receipt.projectID == request.projectID,
                              result.receipt.publicationID == request.expectedPublicationID,
                              result.receipt.presentation.createToViewerReadySeconds == elapsedSeconds,
                              let generation = result.generation else { return .retired }
                        committedGeneration = generation
                    }
                } else {
                    do {
                        let result = try receiptUpdater(
                            elapsedSeconds, request.expectedPublicationID, request.expectedGeneration,
                            projectPaths, descriptor, pairOperations, { Task.isCancelled }
                        )
                        guard result.receipt.projectID == request.projectID,
                              result.receipt.publicationID == request.expectedPublicationID,
                              result.receipt.presentation.createToViewerReadySeconds == elapsedSeconds,
                              let generation = result.generation else { return .retired }
                        committedGeneration = generation
                    } catch is CancellationError {
                        guard let predecessor = request.expectedGeneration,
                              try PublishedResultPairStore.commitReceiptBoundStateIf(
                                projectPaths: projectPaths, projectRootDescriptor: descriptor,
                                expectedGeneration: predecessor, expectedViewerReadySeconds: elapsedSeconds,
                                allowingFirstViewerTimingTransition: true, operations: pairOperations,
                                shouldCancel: { false }, afterValidation: {}
                              ) else { return .retired }
                        committedGeneration = predecessor
                        allowingFirstViewerTimingTransition = true
                    } catch {
                        return .retired
                    }
                }

                for attempt in 0..<2 {
                    do {
                        let committedMetadata = SynchronizedAppValue<ProjectMetadata?>(nil)
                        let committed = try PublishedResultPairStore.commitReceiptBoundStateIf(
                            projectPaths: projectPaths, projectRootDescriptor: descriptor,
                            expectedGeneration: committedGeneration, expectedViewerReadySeconds: elapsedSeconds,
                            allowingFirstViewerTimingTransition: allowingFirstViewerTimingTransition,
                            operations: pairOperations, shouldCancel: { false },
                            afterValidation: {
                                committedMetadata.set(try metadataUpdater(descriptor) { current in
                                    guard isCurrentResultViewerTimingMetadata(current, projectID: request.projectID) else {
                                        throw ResultViewerTimingCommitError.invalidProjectState
                                    }
                                    if let recorded = current.createToViewerReadySeconds {
                                        guard recorded == elapsedSeconds else { throw ResultViewerTimingCommitError.invalidProjectState }
                                    } else {
                                        current.createToViewerReadySeconds = elapsedSeconds
                                    }
                                })
                            }
                        )
                        guard committed, let metadata = committedMetadata.value,
                              isCurrentResultViewerTimingMetadata(metadata, projectID: request.projectID),
                              metadata.createToViewerReadySeconds == elapsedSeconds else { return .retired }
                        return .recorded(metadata)
                    } catch ResultViewerTimingCommitError.invalidProjectState {
                        return .retired
                    } catch {
                        if attempt == 1 { return .retired }
                    }
                }
                return .retired
            }
        } catch {
            return .retired
        }
    }

    nonisolated private static func loadResultViewerTimingMetadata(descriptor: Int32, loader: ProjectMetadataDescriptorLoader) throws -> ProjectMetadata {
        do {
            if Task.isCancelled { throw CancellationError() }
            return try loader(descriptor)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return try loader(descriptor)
        }
    }

    nonisolated private static func isCurrentResultViewerTimingMetadata(_ metadata: ProjectMetadata, projectID: UUID) -> Bool {
        metadata.id == projectID && metadata.state.stage == .done && metadata.state.lastError == nil
            && metadata.checkpoint == nil && metadata.lastRunStartedAt == nil && metadata.pendingPublicationID == nil
    }

    private func finishResultViewerTimingCommit(_ result: ResultViewerTimingWorkerResult, generationID: UUID) {
        guard pendingResultViewerTiming?.generationID == generationID else { return }
        resultViewerTimingTask = nil; pendingResultViewerTiming = nil
        if case .recorded(let metadata) = result {
            currentCreateToViewerReadySeconds = metadata.createToViewerReadySeconds
            refreshProjectSummariesInBackground()
        }
    }

    @discardableResult
    func cancelResultViewerTiming() -> Task<Void, Never>? {
        let task = resultViewerTimingTask
        task?.cancel(); resultViewerTimingTask = nil; pendingResultViewerTiming = nil
        return task
    }

    @discardableResult
    func beginNewSplat(choosingInputs: Bool = false) -> Bool {
        guard !isNavigationLocked, flushPendingNotesSave() else { return false }
        if choosingInputs {
            inputImporter.present(.replace)
        } else {
            if isRunActive { leaveActiveRunWorkspace() } else { reset() }
            clearPendingInputs()
            viewState = .home
            presentStage()
        }
        return true
    }

    func presentReport(for projectURL: URL) {
        guard reportProjectURL == nil, flushPendingNotesSave() else { return }
        notesSaveState = .idle
        reportProjectURL = projectURL
    }

    func closeReport() {
        guard flushPendingNotesSave() else { return }
        reportProjectURL = nil
    }

    var stageReportProjectURL: URL? {
        guard workspaceRoute == .stage, viewState == .viewer, outputPlyURL != nil else { return nil }
        return currentProjectURL
    }

    func startFromPendingSelection(timingBoundary: RunTimingBoundary? = nil) {
        let timingBoundary = timingBoundary ?? .capture()
        guard !hasActiveWork, let inputSpec = buildInputSpec(), stagedTrimRefusal == nil else { return }
        let photoURLs = pendingPhotoURLs
        let videoTrims = stagedVideoTrims
        let datasetInputSource = pendingDataset?.inputSource
        let title = projectTitle(for: inputSpec)
        let token = beginRunTask(origin: .fresh)
        currentTask = Task {
            await startProject(
                input: inputSpec, videoTrims: videoTrims, photoURLs: photoURLs,
                datasetInputSource: datasetInputSource, title: title, taskToken: token, timingBoundary: timingBoundary
            )
        }
    }

    @discardableResult
    func resumeProject(at url: URL, restartIncompatibleTraining: Bool = false) -> Bool {
        guard !hasActiveWork else { return false }
        let timingTask = cancelResultViewerTiming()
        let boundary = RunTimingBoundary.capture()
        if let timingTask {
            let token = beginRunTask(origin: .resume, opening: url)
            currentTask = Task { [self, timingTask] in
                await timingTask.value
                guard !Task.isCancelled, isCurrentTaskToken(token) else {
                    if isCurrentTaskToken(token) { finishRun(taskToken: token, projectRunLeaseOwner: nil) }
                    return
                }
                guard flushPendingNotesSave() else { finishRun(taskToken: token, projectRunLeaseOwner: nil); return }
                await resumeProjectTask(at: url, taskToken: token, timingBoundary: boundary, restartIncompatibleTraining: restartIncompatibleTraining)
            }
            return true
        }
        guard flushPendingNotesSave() else { return false }
        let token = beginRunTask(origin: .resume, opening: url)
        currentTask = Task {
            await resumeProjectTask(at: url, taskToken: token, timingBoundary: boundary, restartIncompatibleTraining: restartIncompatibleTraining)
        }
        return true
    }

    @discardableResult
    func retrainProject(at url: URL, profile: DetailProfile) -> Bool {
        runWithProjectLease(origin: .retrain, at: url, leaseErrorTitle: "Couldn’t retrain the splat") { token, leaseOwner, boundary in
            await self.beginRetrainWithLease(at: url, profile: profile, taskToken: token, leaseOwner: leaseOwner, timingBoundary: boundary)
        }
    }

    private func retryProject(at projectURL: URL, applying recovery: RunValidationRecovery) -> Bool {
        let hardwareProfile = self.hardwareProfile
        return runWithProjectLease(
            origin: .resume, at: projectURL, leaseErrorTitle: "Couldn’t update project options",
            prepareUnderLease: { [weak self] leaseOwner in
                guard let self else { return }
                _ = try self.updateProjectMetadata(at: projectURL, leaseOwner: leaseOwner) { metadata in
                    Self.applyValidationRecovery(recovery, to: &metadata, hardware: hardwareProfile)
                }
            }
        ) { token, leaseOwner, boundary in
            await self.resumeProjectTask(at: projectURL, taskToken: token, projectRunLeaseOwner: leaseOwner, timingBoundary: boundary)
        }
    }

    private func runWithProjectLease(
        origin: RunOrigin, at url: URL, leaseErrorTitle: String,
        prepareUnderLease: ((AppProjectRunLeaseOwner) throws -> Void)? = nil,
        run: @escaping @MainActor (UUID, AppProjectRunLeaseOwner, RunTimingBoundary) async -> Void
    ) -> Bool {
        guard !hasActiveWork else { return false }
        let timingTask = cancelResultViewerTiming()
        let boundary = RunTimingBoundary.capture()
        if let timingTask {
            let token = beginRunTask(origin: origin, opening: url)
            currentTask = Task { [self, timingTask] in
                await timingTask.value
                guard !Task.isCancelled, isCurrentTaskToken(token) else {
                    if isCurrentTaskToken(token) { finishRun(taskToken: token, projectRunLeaseOwner: nil) }
                    return
                }
                guard flushPendingNotesSave() else { finishRun(taskToken: token, projectRunLeaseOwner: nil); return }
                var leaseOwner: AppProjectRunLeaseOwner?
                var transferred = false
                defer { if !transferred { leaseOwner?.release() } }
                do {
                    let acquired = try acquireAppProjectRunLeaseOwner(at: url)
                    leaseOwner = acquired
                    try prepareUnderLease?(acquired)
                } catch {
                    presentProjectMutationFailure(error, fallbackTitle: leaseErrorTitle)
                    finishRun(taskToken: token, projectRunLeaseOwner: nil)
                    return
                }
                guard let leaseOwner, isCurrentTaskToken(token) else { return }
                transferred = true
                await run(token, leaseOwner, boundary)
            }
            return true
        }
        guard flushPendingNotesSave() else { return false }
        var leaseOwner: AppProjectRunLeaseOwner?
        var transferred = false
        defer { if !transferred { leaseOwner?.release() } }
        do {
            let acquired = try acquireAppProjectRunLeaseOwner(at: url)
            leaseOwner = acquired
            try prepareUnderLease?(acquired)
        } catch {
            presentProjectMutationFailure(error, fallbackTitle: leaseErrorTitle)
            return false
        }
        guard let leaseOwner else { return false }
        let token = beginRunTask(origin: origin, opening: url)
        currentTask = Task { [leaseOwner] in await run(token, leaseOwner, boundary) }
        transferred = true
        return true
    }

    private func beginRetrainWithLease(
        at url: URL, profile: DetailProfile, taskToken: UUID, leaseOwner: AppProjectRunLeaseOwner, timingBoundary: RunTimingBoundary
    ) async {
        do {
            _ = try await preservePublishedResultForRetraining(at: url)
            try Task.checkCancellation()
            guard isCurrentTaskToken(taskToken) else { leaseOwner.release(); return }
        } catch is CancellationError {
            leaseOwner.release(); finishRun(taskToken: taskToken, projectRunLeaseOwner: nil); return
        } catch {
            leaseOwner.release()
            actionFailure = ActionFailurePresentation(
                title: "Couldn’t retrain the splat",
                message: "EasySplat couldn’t keep a copy of the current splat. Nothing was changed."
            )
            finishRun(taskToken: taskToken, projectRunLeaseOwner: nil)
            return
        }

        do {
            _ = try updateProjectMetadata(at: url, leaseOwner: leaseOwner) { [defaultResourcePolicy] metadata in
                metadata.requestedRunOptions.detailProfile = profile
                metadata.requestedRunOptions.resourcePolicy = defaultResourcePolicy
                metadata.trainingMemoryRecovery = nil
                metadata.trainingMemoryRetryBudgetBytes = nil
                metadata.trainingMemoryRetrySourceBudgetBytes = nil
            }
        } catch {
            leaseOwner.release()
            presentProjectMutationFailure(error, fallbackTitle: "Couldn’t update project options")
            finishRun(taskToken: taskToken, projectRunLeaseOwner: nil)
            return
        }
        guard isCurrentTaskToken(taskToken) else { leaseOwner.release(); return }
        await resumeProjectTask(at: url, taskToken: taskToken, bypassFinishedOutput: true, projectRunLeaseOwner: leaseOwner, timingBoundary: timingBoundary)
    }

    static func validationRecovery(for error: RunPlanResolver.ValidationError) -> RunValidationRecovery? {
        switch error {
        case .continuousMixedInputUnsupported: .useUnordered
        case .fastDetailRequired: .useFast
        case .highDetailRequiresMoreMemory: .useBalanced
        case .noValidPhotos, .insufficientValidPhotos: nil
        case .photoSelectionExceedsSafeLimit: .useAutomaticPhotoSelection
        }
    }

    static func rasterMemoryRecovery(
        requestedOptions: RequestedRunOptions, currentBudgetBytes: Int64, requiredBytes: Int64? = nil, hardware: HardwareProfile
    ) -> RunValidationRecovery? {
        let largerBudgets = [
            TrainingMemoryBudget.resolve(hardware: hardware, resourcePolicy: .automatic),
            TrainingMemoryBudget.resolve(hardware: hardware, resourcePolicy: .maximumPerformance),
        ].filter { $0 > currentBudgetBytes && $0 >= (requiredBytes ?? 0) }.sorted()
        return largerBudgets.first.map { .useMoreTrainingMemory($0) } ?? rasterResourceRecovery(requestedOptions: requestedOptions)
    }

    static func rasterResourceRecovery(requestedOptions: RequestedRunOptions) -> RunValidationRecovery? {
        switch requestedOptions.detailProfile {
        case .highDetail: .useBalanced
        case .balanced: .useFastForMemory
        case .fast: nil
        }
    }

    func configureRuntimeRecovery(for error: Error) {
        let options = currentRunOptions ?? requestedRunOptions
        if let mismatch = error as? MsplatRunPolicyMismatchError {
            setRuntimeFailure(mismatch.localizedDescription, recovery: nil, retryAllowed: false); return
        }
        if error is MsplatTrainerChangedError {
            setRuntimeFailure(Self.trainerRestartFailureMessage, recovery: .restartIncompatibleTraining, retryAllowed: true); return
        }
        if let admissionError = error as? TrainingResourceAdmissionError {
            let message: String
            switch admissionError {
            case .invalidObservation:
                message = "Current memory availability could not be verified. Try again."
            case .staleObservation:
                message = "Memory availability changed before training could start. Try again."
            case let .insufficientAvailableMemory(requiredBytes, availableBytes),
                 let .insufficientAvailableMemoryForResume(requiredBytes, availableBytes):
                let required = Self.formattedTrainingMemory(requiredBytes)
                let available = Self.formattedTrainingMemory(availableBytes)
                if requiredBytes == 1 {
                    message = "Free memory by closing other demanding apps, then try again."
                } else if required == available {
                    message = "Training needs more than the \(available) available. Close other demanding apps."
                } else {
                    message = "\(required) needed, \(available) available. Close other demanding apps."
                }
            }
            setRuntimeFailure(message, recovery: nil, retryAllowed: true); return
        }
        if error is MsplatMetalAllocationUnavailable {
            setRuntimeFailure("Training couldn’t get enough memory. Quit other demanding apps, then try again.", recovery: nil, retryAllowed: true); return
        }
        if error is MsplatRasterResourceLimitExceeded {
            let recovery = Self.rasterResourceRecovery(requestedOptions: options)
            let message: String = switch recovery {
            case .useBalanced: "This scene is too large for the graphics memory at this quality. Try Standard."
            case .useFastForMemory: "This scene is too large for the graphics memory at this quality. Try Draft."
            case nil: "This scene is too large for the graphics memory, even at Draft quality."
            case .restartIncompatibleTraining, .useMoreTrainingMemory, .useUnordered, .useFast, .useAutomaticPhotoSelection:
                preconditionFailure("Unexpected recovery for a raster resource limit")
            }
            setRuntimeFailure(message, recovery: recovery, retryAllowed: recovery != nil); return
        }
        guard let memoryError = error as? MsplatRasterMemoryBudgetExceeded else { return }
        configureRasterMemoryRecovery(requiredBytes: memoryError.requiredBytes, failedBudgetBytes: memoryError.budgetBytes, options: options)
    }

    private func setRuntimeFailure(_ message: String, recovery: RunValidationRecovery?, retryAllowed: Bool) {
        validationRecovery = recovery; failureRetryAllowed = retryAllowed
        lastError = message; statusTitle = message; statusDetail = nil
    }

    func configureRasterMemoryRecovery(requiredBytes: Int64, failedBudgetBytes: Int64, options: RequestedRunOptions) {
        let recovery = Self.rasterMemoryRecovery(
            requestedOptions: options, currentBudgetBytes: failedBudgetBytes, requiredBytes: requiredBytes, hardware: hardwareProfile
        )
        let required = Self.formattedTrainingMemory(requiredBytes)
        let budget = Self.formattedTrainingMemory(failedBudgetBytes)
        let message = recovery == nil ? "Training needs \(required), above this Mac’s limit." : "\(required) needed. This run allowed \(budget)."
        setRuntimeFailure(message, recovery: recovery, retryAllowed: recovery != nil)
    }

    private static func formattedTrainingMemory(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    nonisolated private static func applyValidationRecovery(_ recovery: RunValidationRecovery, to metadata: inout ProjectMetadata, hardware: HardwareProfile) {
        if case .useMoreTrainingMemory(let budgetBytes) = recovery {
            guard budgetBytes > 0 else { return }
            metadata.trainingMemoryRetryBudgetBytes = max(metadata.trainingMemoryRetryBudgetBytes ?? 0, budgetBytes)
            metadata.trainingMemoryRetrySourceBudgetBytes = nil
            return
        }
        let previousOptions = metadata.requestedRunOptions
        recovery.apply(to: &metadata.requestedRunOptions)
        if !RunPlanResolver.supports(resourcePolicy: metadata.requestedRunOptions.resourcePolicy, memoryGB: hardware.memoryGB) {
            metadata.requestedRunOptions.resourcePolicy = .automatic
        }
        if metadata.requestedRunOptions != previousOptions {
            metadata.trainingMemoryRecovery = nil
            metadata.trainingMemoryRetryBudgetBytes = nil
            metadata.trainingMemoryRetrySourceBudgetBytes = nil
        }
    }

    @discardableResult
    func applyValidationRecovery(_ recovery: RunValidationRecovery, projectURL: URL?) -> Bool {
        let fallbackTitle: String
        if case .useMoreTrainingMemory(let budgetBytes) = recovery {
            fallbackTitle = "Couldn’t update the training plan"
            guard projectURL != nil, budgetBytes > 0 else { presentProjectMutationFailure(nil, fallbackTitle: fallbackTitle); return false }
        } else {
            fallbackTitle = "Couldn’t update project options"
        }
        if let projectURL {
            do {
                _ = try updateProjectMetadata(at: projectURL) { [hardwareProfile] metadata in
                    Self.applyValidationRecovery(recovery, to: &metadata, hardware: hardwareProfile)
                }
            } catch {
                presentProjectMutationFailure(error, fallbackTitle: fallbackTitle)
                return false
            }
            return true
        }
        recovery.apply(to: &requestedRunOptions)
        if !RunPlanResolver.supports(resourcePolicy: requestedRunOptions.resourcePolicy, memoryGB: hardwareProfile.memoryGB) {
            requestedRunOptions.resourcePolicy = .automatic
        }
        return true
    }

    func editInputsAfterFailure() {
        guard !hasActiveWork, currentProjectURL == nil, lastError != nil else { return }
        reset()
        viewState = .home
        presentStage()
    }

    func retryAfterFailure() {
        guard failureRetryAllowed else { return }
        if let projectURL = currentProjectURL {
            if validationRecovery == .restartIncompatibleTraining {
                resumeProject(at: projectURL, restartIncompatibleTraining: true)
            } else if let recovery = validationRecovery {
                guard retryProject(at: projectURL, applying: recovery) else { return }
                validationRecovery = nil
            } else {
                resumeProject(at: projectURL)
            }
        } else {
            if let recovery = validationRecovery {
                guard applyValidationRecovery(recovery, projectURL: nil) else { return }
                validationRecovery = nil
            }
            startFromPendingSelection()
        }
    }

    static let trainerRestartFailureMessage = "This version can’t resume training. Your checkpoint will be kept."

    func refreshProjectSummaries() {
        projectSummaryRefreshTask?.cancel(); projectSummaryRefreshTask = nil
        do {
            projectSummaries = try Self.loadProjectSummaries(
                from: projectBaseDirectory(), currentProjectURL: activeRunProjectURL, isRunActive: isRunActive
            )
            resolvePendingLaunchRoute()
        } catch {
            presentProjectLibraryFailure(error)
        }
    }

    func refreshProjectSummariesInBackground() {
        projectSummaryRefreshTask?.cancel()
        let base = projectBaseDirectory()
        let activeProjectURL = activeRunProjectURL
        let runIsActive = isRunActive
        projectSummaryRefreshTask = Task { [weak self] in
            let load = Task.detached(priority: .utility) {
                try Self.loadProjectSummaries(from: base, currentProjectURL: activeProjectURL, isRunActive: runIsActive)
            }
            let result = await withTaskCancellationHandler { await load.result } onCancel: { load.cancel() }
            guard !Task.isCancelled, let self else { return }
            projectSummaryRefreshTask = nil
            switch result {
            case .success(let summaries): projectSummaries = summaries; resolvePendingLaunchRoute()
            case .failure(let error): presentProjectLibraryFailure(error)
            }
        }
    }

    func watchOtherRuns() async {
        let projects = projectSummaries.filter(\.isRunningElsewhere).map(\.url)
        guard !projects.isEmpty else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            let released = await Task.detached(priority: .utility) {
                projects.contains { !ProjectRunLease.isLocked(at: $0) }
            }.value
            if released, !Task.isCancelled {
                refreshProjectSummariesInBackground()
                return
            }
        }
    }

    private func presentProjectLibraryFailure(_ error: Error) {
        projectLibraryLogger.error("Could not read projects: \(String(reflecting: error), privacy: .private)")
        if isLaunchRoutePending { launchRouteState = .decided; workspaceRoute = .gallery }
        guard actionFailure == nil else { return }
        let failure = error as NSError
        let needsDocumentsAccess = failure.domain == NSCocoaErrorDomain
            && (failure.code == NSFileReadNoPermissionError || failure.code == NSFileWriteNoPermissionError)
        actionFailure = ActionFailurePresentation(
            title: "Couldn’t read projects",
            message: needsDocumentsAccess ? "Check Documents access in System Settings." : error.localizedDescription
        )
    }

    nonisolated private static func loadProjectSummaries(from base: URL, currentProjectURL: URL?, isRunActive: Bool) throws -> [ProjectSummary] {
        _ = ProjectPublicationTransaction.reconcile(in: base)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let contents = try FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        )

        var summaries: [ProjectSummary] = []
        for url in contents where AppDelegate.isProjectBundle(url) {
            try Task.checkCancellation()
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let snapshot: ProjectArtifactSnapshot?
            let metadata: ProjectMetadata
            do {
                let loaded = try ProjectArtifactSnapshotStore.load(projectURL: url, validationDepth: .quick)
                snapshot = loaded; metadata = loaded.metadata
            } catch {
                guard let currentMetadata = try? ProjectMetadataStore.load(from: ProjectPaths(root: url).metadataURL) else {
                    projectLibraryLogger.notice("Skipping unreadable project at \(url.path, privacy: .private): \(String(describing: error), privacy: .public)")
                    continue
                }
                snapshot = nil; metadata = currentMetadata
            }
            let outputURL = snapshot.flatMap { readyOutputURLOnDisk(projectURL: url, snapshot: $0, validationDepth: .quick) }
            let outputExists = outputURL != nil
            let isActive = ProjectSummary.hasSameLocation(currentProjectURL, url) && isRunActive
            let hasInterruptionEvidence = metadata.checkpoint != nil || metadata.lastRunStartedAt != nil
            let couldBeRunning = !isActive && metadata.state.stage != .done && metadata.state.lastError == nil
            let runningElsewhere = couldBeRunning && ProjectRunLease.isLocked(at: url)
            let isInterrupted = couldBeRunning && !runningElsewhere && !outputExists && hasInterruptionEvidence
            let status: ProjectStatus = if isActive || runningElsewhere { .inProgress }
            else if outputExists { .ready }
            else if metadata.state.lastError != nil || metadata.state.stage == .done { .failed }
            else { .inProgress }
            summaries.append(ProjectSummary(
                id: metadata.id, title: metadata.title, url: url, createdAt: metadata.createdAt, status: status,
                hasPreviousResultHint: PublishedResultResolver.hasQuickPreviousResultHint(projectURL: url, metadata: metadata),
                isActive: isActive, isInterrupted: isInterrupted, checkpointUpdatedAt: metadata.checkpoint?.updatedAt,
                stageTimings: metadata.stageTimings ?? [], createToViewerReadySeconds: metadata.createToViewerReadySeconds,
                input: metadata.input, requestedRunOptions: metadata.requestedRunOptions,
                lastOpenedAt: LastOpenedSidecar.load(from: ProjectPaths(root: url).lastOpenedSidecarURL),
                lastRunStartedAt: metadata.lastRunStartedAt, lastFailureAt: metadata.lastFailureAt,
                splatCount: outputExists ? snapshot?.trainingArtifact?.gaussianCount : nil,
                failedStage: status == .failed && metadata.state.lastError != nil ? metadata.state.stage : nil,
                isRunningElsewhere: runningElsewhere
            ))
        }
        return summaries.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.url.path < $1.url.path
        }
    }

    func projectBaseDirectory() -> URL {
        if let projectBaseURL { return projectBaseURL }
        if Self.isHostedByXCTest { return Self.unitTestProjectLibraryURL }
        let fm = FileManager.default
        return (fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
            .appendingPathComponent("EasySplat Projects", isDirectory: true)
    }

    func resumeStage(from metadata: ProjectMetadata) -> PipelineStage? {
        guard metadata.state.lastError == nil else {
            let stages = PipelineStage.allCases
            guard let index = stages.firstIndex(of: metadata.state.stage), index > 0 else { return nil }
            return stages[index - 1]
        }
        return metadata.state.stage
    }

    func outputFileState(at url: URL) -> (exists: Bool, isDirectory: Bool) {
        var isDirectory = ObjCBool(false)
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        return (exists, isDirectory.boolValue)
    }

    func readyOutputURL(projectURL: URL, metadata: ProjectMetadata? = nil, validationDepth: ProjectArtifactValidationDepth) -> URL? {
        Self.readyOutputURLOnDisk(projectURL: projectURL, metadata: metadata, validationDepth: validationDepth)
    }

    nonisolated static func readyOutputURLOnDisk(
        projectURL: URL, metadata: ProjectMetadata? = nil, validationDepth: ProjectArtifactValidationDepth
    ) -> URL? {
        let snapshotDepth: ProjectArtifactSnapshotStore.ValidationDepth = validationDepth == .quick ? .quick : .full
        guard let snapshot = try? ProjectArtifactSnapshotStore.load(projectURL: projectURL, validationDepth: snapshotDepth) else { return nil }
        return readyOutputURLOnDisk(projectURL: projectURL, snapshot: snapshot, validationDepth: validationDepth)
    }

    nonisolated private static func readyOutputURLOnDisk(
        projectURL: URL, snapshot: ProjectArtifactSnapshot, validationDepth: ProjectArtifactValidationDepth
    ) -> URL? {
        guard snapshot.metadata.state.stage == .done, snapshot.metadata.state.lastError == nil,
              let trainingArtifact = snapshot.trainingArtifact,
              trainingArtifact.completionStatus == .completed, trainingArtifact.outputPath == "Output/splat.ply" else { return nil }
        let outputURL = ProjectPaths(root: projectURL).outputSplatURL
        switch validationDepth {
        case .quick:
            guard ProjectArtifactValidator.validatePlyFile(at: outputURL, depth: .quick) == .valid else { return nil }
        case .full:
            do { try TrainingArtifactStore.validateCompletedOutput(trainingArtifact, at: outputURL) } catch { return nil }
        }
        return outputURL
    }

    func validatedFinishedOutputURL(projectURL: URL) async throws -> URL? {
        let validator = finishedOutputValidator
        let task = Task.detached(priority: .userInitiated) { validator(projectURL) }
        return try await withTaskCancellationHandler {
            let outputURL = await task.value
            try Task.checkCancellation()
            return outputURL
        } onCancel: { task.cancel() }
    }

    func freeDiskSpaceBytes() -> Int64? {
        try? ProjectPaths.availableCapacity(at: projectBaseDirectory())
    }

    static let recommendedFreeSpaceBytes: Int64 = 8 * 1024 * 1024 * 1024
    static let notesAutoSaveDelay: TimeInterval = 0.5

    func scheduleNotesSave(at url: URL, to text: String) {
        notesSaveTask?.cancel()
        pendingNotesSave = (url: url, text: text)
        notesSaveState = .saving
        notesSaveTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(AppModel.notesAutoSaveDelay * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.notesSaveTask = nil
            self?.flushPendingNotesSave()
        }
    }

    @discardableResult
    func flushPendingNotesSave(projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) -> Bool {
        notesSaveTask?.cancel(); notesSaveTask = nil
        guard let pending = pendingNotesSave else { return true }
        do {
            _ = try persistProjectNotes(at: pending.url, text: pending.text, projectRunLeaseOwner: projectRunLeaseOwner)
            if ProjectSummary.hasSameLocation(currentProjectURL, pending.url) { currentProjectNotes = pending.text }
            pendingNotesSave = nil; notesSaveState = .saved
            return true
        } catch {
            presentNotesSaveFailure(projectURL: pending.url)
            return false
        }
    }

    func markProjectOpened(at url: URL, at moment: Date = Date()) {
        try? LastOpenedSidecar.save(moment, to: ProjectPaths(root: url).lastOpenedSidecarURL)
    }

    @discardableResult
    func updateProjectNotes(at url: URL, to text: String) -> Bool {
        do {
            let didChange = try persistProjectNotes(at: url, text: text)
            if ProjectSummary.hasSameLocation(currentProjectURL, url) {
                currentProjectNotes = text
                notesSaveState = .saved
            }
            return didChange
        } catch {
            presentNotesSaveFailure(projectURL: url)
            return false
        }
    }

    private func persistProjectNotes(at url: URL, text: String, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) throws -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let newNotes: String? = trimmed.isEmpty ? nil : text
        let didChange = SynchronizedAppValue(false)
        _ = try updateProjectMetadata(at: url, leaseOwner: projectRunLeaseOwner) { metadata in
            guard metadata.notes != newNotes else { return }
            metadata.notes = newNotes; didChange.set(true)
        }
        return didChange.value
    }

    private func presentNotesSaveFailure(projectURL: URL) {
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL)
                || pendingNotesSave.map({ ProjectSummary.hasSameLocation($0.url, projectURL) }) == true else { return }
        let message = "The last edit isn’t saved. Check free space and folder permissions."
        notesSaveState = .failed(message)
        if !ProjectSummary.hasSameLocation(reportProjectURL, projectURL) {
            actionFailure = ActionFailurePresentation(title: "Couldn’t save notes", message: message)
        }
    }

    func presentPendingNotesSaveFailureIfNeeded(at projectURL: URL) {
        guard let pendingNotesSave, ProjectSummary.hasSameLocation(pendingNotesSave.url, projectURL) else { return }
        presentNotesSaveFailure(projectURL: projectURL)
    }

    @discardableResult
    func renameProject(at url: URL, to newTitle: String) -> Bool {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        actionFailure = nil
        if let refusal = projectMutationRefusal(for: url) {
            actionFailure = ActionFailurePresentation(title: "Couldn’t rename project", message: refusal)
            return false
        }
        do {
            let didChange = SynchronizedAppValue(false)
            _ = try updateProjectMetadata(at: url) { metadata in
                guard metadata.title != trimmed else { return }
                metadata.title = trimmed; didChange.set(true)
            }
            guard didChange.value else { return false }
            if let index = projectSummaries.firstIndex(where: { ProjectSummary.hasSameLocation($0.url, url) }) {
                projectSummaries[index].title = trimmed
            }
            refreshProjectSummariesInBackground()
            return true
        } catch {
            actionFailure = ActionFailurePresentation(
                title: "Couldn’t rename project",
                message: "The project name wasn’t changed. Check folder permissions and try again."
            )
            return false
        }
    }

    @discardableResult
    func updateViewerUprightFlip(at projectURL: URL, isActive: Bool) throws -> ProjectMetadata {
        try updateProjectMetadata(at: projectURL) { $0.viewerPreferences.isUprightFlipActive = isActive }
    }

    @discardableResult
    func updateViewerFocus(at projectURL: URL, mode: ViewerFocusPreference.Mode) throws -> ProjectMetadata {
        try updateProjectMetadata(at: projectURL) { metadata in
            var focus = metadata.viewerPreferences.focus ?? ViewerFocusPreference()
            focus.mode = mode
            metadata.viewerPreferences.focus = focus
        }
    }

    func applyViewerFocus(_ mode: ViewerFocusPreference.Mode, forProjectAt projectURL: URL) {
        saveViewerChange(at: projectURL) { try updateViewerFocus(at: projectURL, mode: mode) }
    }
}
