import AppKit
import EasySplatCore
import Foundation
import os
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

struct ResultViewerTimingTarget: Sendable {
    let generationID: UUID
    let projectID: UUID
    let projectURL: URL
    let outputURL: URL
    let expectedPublicationID: UUID
    let expectedGeneration: PublishedResultGeneration?
}

enum ResultViewerTimingMode: Sendable {
    case measure(RunTimingBoundary)
    case heal(TimeInterval)
}

enum ResultViewerTimingState {
    case idle
    case awaitingReady(target: ResultViewerTimingTarget, mode: ResultViewerTimingMode)
    case committing(target: ResultViewerTimingTarget, mode: ResultViewerTimingMode, elapsedSeconds: TimeInterval, task: Task<Void, Never>)

    var generationID: UUID? {
        switch self {
        case .idle: nil
        case .awaitingReady(let target, _), .committing(let target, _, _, _): target.generationID
        }
    }

    var task: Task<Void, Never>? {
        if case .committing(_, _, _, let task) = self { return task }
        return nil
    }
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

// every file a summary is read from; any change misses the cache
private struct ProjectSummaryStamp: Sendable, Equatable {
    let folder: ProjectFolderID
    let files: [SplatFileStamp?]

    init(folder: ProjectFolderID, projectURL: URL) {
        let paths = ProjectPaths(root: projectURL)
        self.folder = folder
        files = [
            paths.metadataURL, paths.geometryManifestURL, paths.trainingManifestURL,
            paths.outputSplatURL, paths.outputSplatReceiptURL, paths.lastOpenedSidecarURL,
            ProjectPoster.recordURL(for: projectURL),
        ].map(SplatFileStamp.init(fileAt:))
    }
}

// the parts of a summary that come from the bundle's files, before run state is applied
private struct ProjectSummaryRecord: Sendable {
    let reference: ProjectReference
    let title: String
    let createdAt: Date
    let stage: PipelineStage
    let hasError: Bool
    let outputExists: Bool
    let hasPreviousResultHint: Bool
    let lastRunCompletedAt: Date
    let lastActivityAt: Date
    let stageTimings: [StageTimingRecord]
    let createToViewerReadySeconds: TimeInterval?
    let input: InputSpec?
    let requestedRunOptions: RequestedRunOptions?
    let lastOpenedAt: Date?
    let splatCount: Int?
    let rowAccessibilityID: String
    let actionAccessibilityID: String
    let posterFallback: [URL]
}

private struct CachedProjectSummary: Sendable {
    let stamp: ProjectSummaryStamp
    let record: ProjectSummaryRecord
}

private struct LaunchLibraryBatch: Sendable {
    let summaries: [ProjectSummary]
    let remaining: [URL]
}

extension AppModel {
    func prepareResultViewerTiming(
        projectID: UUID, projectURL: URL, outputURL: URL,
        expectedPublicationID: UUID? = nil, expectedGeneration: PublishedResultGeneration? = nil, boundary: RunTimingBoundary
    ) {
        cancelResultViewerTiming()
        guard let expectedPublicationID,
              outputURL.standardizedFileURL.path == ProjectPaths(root: projectURL).outputSplatURL.standardizedFileURL.path else { return }
        resultViewerTiming = .awaitingReady(
            target: ResultViewerTimingTarget(
                generationID: UUID(), projectID: projectID, projectURL: projectURL, outputURL: outputURL,
                expectedPublicationID: expectedPublicationID, expectedGeneration: expectedGeneration
            ),
            mode: .measure(boundary)
        )
    }

    func prepareResultViewerTimingMetadataHealing(
        projectID: UUID, projectURL: URL, outputURL: URL,
        expectedPublicationID: UUID, expectedGeneration: PublishedResultGeneration? = nil, elapsedSeconds: TimeInterval
    ) {
        guard elapsedSeconds.isFinite, elapsedSeconds >= 0,
              outputURL.standardizedFileURL.path == ProjectPaths(root: projectURL).outputSplatURL.standardizedFileURL.path else { return }
        cancelResultViewerTiming()
        resultViewerTiming = .awaitingReady(
            target: ResultViewerTimingTarget(
                generationID: UUID(), projectID: projectID, projectURL: projectURL, outputURL: outputURL,
                expectedPublicationID: expectedPublicationID, expectedGeneration: expectedGeneration
            ),
            mode: .heal(elapsedSeconds)
        )
    }

    func resultViewerDidBecomeReady(projectURL: URL, outputURL: URL) {
        guard viewState == .viewer, !isShowingPreviousResult,
              ProjectSummary.hasSameLocation(currentProjectURL, projectURL),
              ProjectSummary.hasSameLocation(outputPlyURL, outputURL),
              case .awaitingReady(let target, let mode) = resultViewerTiming,
              ProjectSummary.hasSameLocation(target.projectURL, projectURL),
              ProjectSummary.hasSameLocation(target.outputURL, outputURL) else { return }
        let elapsedSeconds: TimeInterval
        let isMetadataHealing: Bool
        switch mode {
        case .heal(let recorded):
            elapsedSeconds = recorded
            isMetadataHealing = true
        case .measure(let boundary):
            elapsedSeconds = boundary.elapsedSeconds()
            isMetadataHealing = false
        }

        let request = ResultViewerTimingCommitRequest(
            generationID: target.generationID, projectID: target.projectID, projectURL: target.projectURL,
            outputURL: target.outputURL, expectedPublicationID: target.expectedPublicationID,
            expectedGeneration: target.expectedGeneration, elapsedSeconds: elapsedSeconds, isMetadataHealing: isMetadataHealing
        )
        let metadataLoader = projectMetadataDescriptorLoader
        let metadataUpdater = projectMetadataUpdater
        let leaseAcquirer = projectRunLeaseOwnerAcquirer
        let receiptUpdater = resultViewerTimingReceiptUpdater
        let pairOperations = resultViewerTimingPairOperations
        let task = Task.detached(priority: .utility) { [weak self] in
            let result = Self.performResultViewerTimingCommit(
                request: request, metadataLoader: metadataLoader, metadataUpdater: metadataUpdater,
                leaseAcquirer: leaseAcquirer, receiptUpdater: receiptUpdater, pairOperations: pairOperations
            )
            await self?.finishResultViewerTimingCommit(result, generationID: request.generationID)
        }
        resultViewerTiming = .committing(target: target, mode: mode, elapsedSeconds: elapsedSeconds, task: task)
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
        guard resultViewerTiming.generationID == generationID else { return }
        resultViewerTiming = .idle
        if case .recorded(let metadata) = result {
            currentCreateToViewerReadySeconds = metadata.createToViewerReadySeconds
            refreshProjectSummariesInBackground()
        }
    }

    @discardableResult
    func cancelResultViewerTiming() -> Task<Void, Never>? {
        let task = resultViewerTiming.task
        task?.cancel()
        resultViewerTiming = .idle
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
            launchRouteState = .decided
            workspaceScreen = .capture
        }
        return true
    }

    func presentReport(for projectURL: URL) {
        guard reportProjectURL == nil, checkProjectLocation(projectReference(at: projectURL), at: projectURL),
              flushPendingNotesSave() else { return }
        settleSavedNotesState()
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
        guard !hasActiveWork, !isScanningInputs, let inputSpec = buildInputSpec(), stagedTrimRefusal == nil else { return }
        let photoURLs = pendingPhotoURLs
        let videoTrims = stagedVideoTrims
        let datasetInputSource = pendingDataset?.inputSource
        let title = projectTitle(for: inputSpec)
        let token = beginRunTask(origin: .fresh)
        let task = Task<Void, Never> {
            _ = await startProject(
                input: inputSpec, videoTrims: videoTrims, photoURLs: photoURLs,
                datasetInputSource: datasetInputSource, title: title, taskToken: token, timingBoundary: timingBoundary
            )
        }
        attachCurrentTask(task, token: token)
    }

    @discardableResult
    func resumeProject(
        at url: URL, expected: ProjectReference? = nil,
        restartIncompatibleTraining: Bool = false, preferPreviousOnFailure: Bool = false
    ) -> Bool {
        guard !hasActiveWork else { return false }
        let timingTask = cancelResultViewerTiming()
        if timingTask == nil, !flushPendingNotesSave() { return false }
        let token = beginRunTask(origin: restartIncompatibleTraining ? .retrain : .resume, opening: url)
        let task = Task {
            if let timingTask {
                await timingTask.value
                guard !Task.isCancelled, isCurrentTaskToken(token) else {
                    if isCurrentTaskToken(token) { finishRun(taskToken: token, projectRunLeaseOwner: nil) }
                    return
                }
                guard flushPendingNotesSave() else { finishRun(taskToken: token, projectRunLeaseOwner: nil); return }
            }
            await resumeProjectTask(
                at: url, taskToken: token, expected: expected,
                restartIncompatibleTraining: restartIncompatibleTraining, preferPreviousOnFailure: preferPreviousOnFailure
            )
        }
        attachCurrentTask(task, token: token)
        return true
    }

    @discardableResult
    func retrainProject(at url: URL, profile: DetailProfile) -> Bool {
        runWithProjectLease(origin: .retrain, at: url, leaseErrorTitle: "Couldn’t retrain the splat") { token, leaseOwner in
            await self.beginRetrainWithLease(at: url, profile: profile, taskToken: token, leaseOwner: leaseOwner)
        }
    }

    private func retryProject(at projectURL: URL, applying recovery: RunValidationRecovery) -> Bool {
        let origin: RunOrigin
        let change: PipelineRunner.PlanChange
        if case .useMoreTrainingMemory(let bytes) = recovery {
            origin = .resume
            change = .trainingMemory(bytes)
        } else {
            // A failed preflight can be the second step of a quality change.
            guard var options = currentRunOptions else { return false }
            recovery.apply(to: &options, memoryGB: hardwareProfile.memoryGB)
            origin = .retrain
            change = .options(options)
        }
        return runWithProjectLease(origin: origin, at: projectURL, leaseErrorTitle: "Couldn’t update project options") { token, leaseOwner in
            await self.resumeProjectTask(
                at: projectURL, taskToken: token, expected: self.displayedProject, retryChange: change,
                projectRunLeaseOwner: leaseOwner
            )
        }
    }

    private func runWithProjectLease(
        origin: RunOrigin, at url: URL, leaseErrorTitle: String,
        run: @escaping @MainActor (UUID, AppProjectRunLeaseOwner) async -> Void
    ) -> Bool {
        guard !hasActiveWork else { return false }
        let timingTask = cancelResultViewerTiming()
        if let timingTask {
            let token = beginRunTask(origin: origin, opening: url)
            let task = Task { [self, timingTask] in
                await timingTask.value
                guard !Task.isCancelled, isCurrentTaskToken(token) else {
                    if isCurrentTaskToken(token) { finishRun(taskToken: token, projectRunLeaseOwner: nil) }
                    return
                }
                guard flushPendingNotesSave() else { finishRun(taskToken: token, projectRunLeaseOwner: nil); return }
                let leaseOwner: AppProjectRunLeaseOwner
                do {
                    leaseOwner = try acquireAppProjectRunLeaseOwner(at: url)
                } catch {
                    presentProjectMutationFailure(error, fallbackTitle: leaseErrorTitle)
                    finishRun(taskToken: token, projectRunLeaseOwner: nil)
                    return
                }
                await run(token, leaseOwner)
            }
            attachCurrentTask(task, token: token)
            return true
        }
        guard flushPendingNotesSave() else { return false }
        let leaseOwner: AppProjectRunLeaseOwner
        do {
            leaseOwner = try acquireAppProjectRunLeaseOwner(at: url)
        } catch {
            presentProjectMutationFailure(error, fallbackTitle: leaseErrorTitle)
            return false
        }
        let token = beginRunTask(origin: origin, opening: url)
        let task = Task { [leaseOwner] in await run(token, leaseOwner) }
        attachCurrentTask(task, token: token)
        return true
    }

    private func beginRetrainWithLease(
        at url: URL, profile: DetailProfile, taskToken: UUID, leaseOwner: AppProjectRunLeaseOwner
    ) async {
        do {
            try validateProject(displayedProject, under: leaseOwner)
            guard displayedProject?.matchesOutput(at: url) != false else { throw ProjectMetadataStore.SaveError.projectChanged }
            try await preservePublishedResultForRetraining(at: url, under: leaseOwner)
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

        await resumeProjectTask(at: url, taskToken: taskToken, retrainProfile: profile, projectRunLeaseOwner: leaseOwner)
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
        if error is DatasetPoseSeedReceiptValidationError || error is PhotoInputReceiptValidationError
            || error is VideoInputReceiptValidationError {
            let message = if error is DatasetPoseSeedReceiptValidationError || currentInput?.isDataset == true {
                "Saved dataset files are missing or changed. Choose the original dataset again."
            } else if error is PhotoInputReceiptValidationError {
                "Saved photos are missing or changed. Choose the original photos again."
            } else {
                "A saved video is missing or changed. Choose the original video again."
            }
            setRuntimeFailure(message, recovery: nil, retryAllowed: false)
            return
        }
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
            case .retryRetrain, .restartIncompatibleTraining, .useMoreTrainingMemory, .useUnordered, .useFast, .useAutomaticPhotoSelection:
                preconditionFailure("Unexpected recovery for a raster resource limit")
            }
            setRuntimeFailure(message, recovery: recovery, retryAllowed: recovery != nil); return
        }
        guard let memoryError = error as? MsplatRasterMemoryBudgetExceeded else { return }
        configureRasterMemoryRecovery(requiredBytes: memoryError.requiredBytes, failedBudgetBytes: memoryError.budgetBytes, options: options)
    }

    private func setRuntimeFailure(_ message: String, recovery: RunValidationRecovery?, retryAllowed: Bool) {
        let retry: FailureRetry = if let recovery {
            retryAllowed ? .recover(recovery) : .none
        } else {
            retryAllowed ? .resume : .none
        }
        runActivity = .failed(RunFailure(
            message: message,
            details: errorDetails,
            retry: retry,
            stage: stage,
            origin: currentRunOrigin
        ))
        statusDetail = nil
    }

    func configureRasterMemoryRecovery(requiredBytes: Int64, failedBudgetBytes: Int64, options: RequestedRunOptions) {
        let recovery = Self.rasterMemoryRecovery(
            requestedOptions: options, currentBudgetBytes: failedBudgetBytes, requiredBytes: requiredBytes, hardware: hardwareProfile
        )
        let required = Self.formattedTrainingMemory(requiredBytes)
        let budget = Self.formattedTrainingMemory(failedBudgetBytes)
        let message: String
        if recovery == nil {
            message = "Training needs \(required), above this Mac’s limit."
        } else if required == budget {
            message = "Training needs more than the \(budget) allowed for this run."
        } else {
            message = "\(required) needed. This run allowed \(budget)."
        }
        setRuntimeFailure(message, recovery: recovery, retryAllowed: recovery != nil)
    }

    private static func formattedTrainingMemory(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    func editInputsAfterFailure() {
        guard !hasActiveWork, currentProjectURL == nil, lastError != nil else { return }
        reset()
        launchRouteState = .decided
        workspaceScreen = .capture
    }

    func retryAfterFailure() {
        guard failureRetryAllowed else { return }
        if let projectURL = currentProjectURL {
            if validationRecovery == .restartIncompatibleTraining {
                resumeProject(at: projectURL, expected: displayedProject, restartIncompatibleTraining: true)
            } else if let recovery = validationRecovery {
                _ = retryProject(at: projectURL, applying: recovery)
            } else {
                resumeProject(at: projectURL, expected: displayedProject)
            }
        } else {
            if let recovery = validationRecovery {
                if case .useMoreTrainingMemory = recovery {
                    presentProjectMutationFailure(nil, fallbackTitle: "Couldn’t update the training plan")
                    return
                }
                recovery.apply(to: &requestedRunOptions, memoryGB: hardwareProfile.memoryGB)
                if case .failed(var failure) = runActivity {
                    failure.retry = .resume
                    runActivity = .failed(failure)
                }
            }
            startFromPendingSelection()
        }
    }

    static let trainerRestartFailureMessage = "This version can’t resume training. Your checkpoint will be kept."

    nonisolated static let launchSummaryBatchCount = 24

    func refreshProjectSummaries() {
        projectSummaryRefreshTask?.cancel()
        libraryScanState = lastLibraryScanAt.map(LibraryScanState.loaded) ?? .neverScanned
        do {
            finishLibraryScan(try Self.loadProjectSummaries(from: projectBaseDirectory(), active: activeRunProjectURL))
        } catch {
            presentProjectLibraryFailure(error)
        }
    }

    func refreshProjectSummariesInBackground() {
        projectSummaryRefreshTask?.cancel()
        refreshRecentExternalProjects(rereading: false)
        let base = projectBaseDirectory()
        let active = activeRunProjectURL
        // until the first full read lands the gallery may hold only the launch batch; a restart keeps that pace
        let previousScan = lastLibraryScanAt
        let isLaunch = isLaunchRoutePending || previousScan == nil
        let task = Task<Void, Never> { [weak self] in
            await self?.loadProjectLibrary(from: base, active: active, isLaunch: isLaunch)
        }
        libraryScanState = .scanning(isLaunch: isLaunch, task: task, lastCompletedAt: previousScan)
    }

    // at launch the newest bundles go up first so the window doesnt wait on the whole library
    private func loadProjectLibrary(from base: URL, active: URL?, isLaunch: Bool) async {
        let priority: TaskPriority = isLaunch ? .userInitiated : .utility
        guard isLaunch else {
            let result = await Self.readLibrary(priority: priority) {
                try Self.loadProjectSummaries(from: base, active: active)
            }
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let summaries): finishLibraryScan(summaries)
            case .failure(let error):
                libraryScanState = lastLibraryScanAt.map(LibraryScanState.loaded) ?? .neverScanned
                presentProjectLibraryFailure(error)
            }
            return
        }
        let first = await Self.readLibrary(priority: priority) {
            try Self.loadLaunchBatch(from: base, active: active)
        }
        guard !Task.isCancelled else { return }
        let batch: LaunchLibraryBatch
        switch first {
        case .success(let value): batch = value
        case .failure(let error):
            libraryScanState = lastLibraryScanAt.map(LibraryScanState.loaded) ?? .neverScanned
            presentProjectLibraryFailure(error)
            return
        }
        guard !batch.remaining.isEmpty else {
            finishLibraryScan(batch.summaries)
            return
        }
        // a first batch with nothing readable waits for the rest, like a library of only broken bundles
        if !batch.summaries.isEmpty {
            if batch.summaries != projectSummaries { projectSummaries = batch.summaries }
            resolvePendingLaunchRoute()
        }
        let rest = await Self.readLibrary(priority: priority) {
            let summaries = try Self.finishedSummaries(
                batch.summaries + Self.readSummaries(batch.remaining, active: active, recover: true)
            )
            Self.pruneSummaryCache(under: base, keeping: summaries)
            return summaries
        }
        guard !Task.isCancelled else { return }
        switch rest {
        case .success(let summaries): finishLibraryScan(summaries)
        case .failure(let error):
            libraryScanState = lastLibraryScanAt.map(LibraryScanState.loaded) ?? .neverScanned
            presentProjectLibraryFailure(error)
        }
    }

    private func finishLibraryScan(_ summaries: [ProjectSummary]) {
        let isFirstScan = lastLibraryScanAt == nil
        libraryScanState = .loaded(Date())
        // the first complete list always publishes; Spotlight waits for it before diffing
        if isFirstScan || summaries != projectSummaries { projectSummaries = summaries }
        resolvePendingLaunchRoute()
    }

    nonisolated private static func readLibrary<Value: Sendable>(
        priority: TaskPriority, _ body: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, any Error> {
        let load = Task.detached(priority: priority) { try body() }
        return await withTaskCancellationHandler { await load.result } onCancel: { load.cancel() }
    }

    private static var recentProjectDocuments: (urls: [URL], readAt: ContinuousClock.Instant)?
    nonisolated static let recentProjectDocumentsLifetime: Duration = .seconds(60)

    // bookmark resolution behind recentDocumentURLs can touch slow volumes, so reuse the last read
    private func recentProjectDocumentURLs(rereading: Bool) -> [URL] {
        let now = ContinuousClock.now
        if !rereading, let cached = Self.recentProjectDocuments, now - cached.readAt < Self.recentProjectDocumentsLifetime {
            return cached.urls
        }
        let urls = NSDocumentController.shared.recentDocumentURLs.filter(AppDelegate.isProjectBundle)
        Self.recentProjectDocuments = (urls, now)
        return urls
    }

    // Finder can open bundles anywhere. Let macOS track moves and availability.
    // Reading a removable disk must not delay the gallery or write to closed projects.
    func refreshRecentExternalProjects(rereading: Bool = true) {
        guard !Self.isHostedByXCTest else { return }
        externalProjectRefreshTask?.cancel()
        let urls = recentProjectDocumentURLs(rereading: rereading)
        guard !urls.isEmpty else {
            externalProjectRefreshTask = nil
            if !recentExternalProjects.isEmpty { recentExternalProjects = [] }
            return
        }
        let base = projectBaseDirectory()
        let active = activeRunProjectURL
        externalProjectRefreshTask = Task { [weak self] in
            let load = Task.detached(priority: .utility) {
                let external = urls.filter { !ProjectSummary.hasSameLocation(base, $0.deletingLastPathComponent()) }
                return try Self.readProjectSummaries(external, active: active, recover: false)
            }
            let result = await withTaskCancellationHandler { await load.result } onCancel: { load.cancel() }
            guard !Task.isCancelled, let self else { return }
            externalProjectRefreshTask = nil
            let external = (try? result.get()) ?? []
            if external != recentExternalProjects { recentExternalProjects = external }
        }
    }

    func watchOtherRuns() async {
        let projects = switchableProjects.filter(\.isRunningElsewhere).map(\.url)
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
        if isLaunchRoutePending { launchRouteState = .decided; workspaceScreen = .gallery }
        guard actionFailure == nil else { return }
        let failure = error as NSError
        let needsDocumentsAccess = failure.domain == NSCocoaErrorDomain
            && (failure.code == NSFileReadNoPermissionError || failure.code == NSFileWriteNoPermissionError)
        actionFailure = ActionFailurePresentation(
            title: "Couldn’t read projects",
            message: needsDocumentsAccess ? "Check Documents access in System Settings." : error.localizedDescription
        )
    }

    nonisolated private static let summaryCache = OSAllocatedUnfairLock(initialState: [URL: CachedProjectSummary]())

    nonisolated private static func listProjectBundles(in base: URL) throws -> [URL] {
        _ = ProjectPublicationTransaction.reconcile(in: base)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return try FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).filter(AppDelegate.isProjectBundle)
    }

    nonisolated private static func loadProjectSummaries(from base: URL, active: URL?) throws -> [ProjectSummary] {
        let summaries = try readProjectSummaries(listProjectBundles(in: base), active: active, recover: true)
        pruneSummaryCache(under: base, keeping: summaries)
        return summaries
    }

    nonisolated private static func loadLaunchBatch(from base: URL, active: URL?) throws -> LaunchLibraryBatch {
        let bundles = try listProjectBundles(in: base)
        let newestFirst = bundles
            .map { (url: $0, modified: metadataModificationTime(of: $0)) }
            .sorted { $0.modified > $1.modified }
            .map(\.url)
        let first = Array(newestFirst.prefix(launchSummaryBatchCount))
        return LaunchLibraryBatch(
            summaries: try readProjectSummaries(first, active: active, recover: true),
            remaining: Array(newestFirst.dropFirst(launchSummaryBatchCount))
        )
    }

    nonisolated private static func metadataModificationTime(of projectURL: URL) -> Double {
        var info = stat()
        guard lstat(ProjectPaths(root: projectURL).metadataURL.path, &info) == 0 else { return 0 }
        return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    // renamed, trashed and moved bundles leave entries behind
    nonisolated private static func pruneSummaryCache(under base: URL, keeping summaries: [ProjectSummary]) {
        let basePath = ProjectSummary.canonicalURL(for: base).path
        let kept = Set(summaries.map(\.selectionID))
        summaryCache.withLock { cache in
            cache = cache.filter { key, _ in kept.contains(key) || key.deletingLastPathComponent().path != basePath }
        }
    }

    nonisolated private static func readProjectSummaries(
        _ contents: [URL], active: URL?, recover: Bool
    ) throws -> [ProjectSummary] {
        finishedSummaries(try readSummaries(contents, active: active, recover: recover))
    }

    nonisolated private static func finishedSummaries(_ summaries: [ProjectSummary]) -> [ProjectSummary] {
        var summaries = summaries
        for index in summaries.indices { summaries[index].titleDetail = nil }
        ProjectListPresentation.distinguishTitles(in: &summaries)
        return summaries.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.url.path < $1.url.path
        }
    }

    nonisolated private static func readSummaries(
        _ contents: [URL], active: URL?, recover: Bool
    ) throws -> [ProjectSummary] {
        var summaries: [ProjectSummary] = []
        let activeID = active.map(ProjectSummary.canonicalURL(for:))
        for url in contents where AppDelegate.isProjectBundle(url) {
            try Task.checkCancellation()
            guard let folder = ProjectFolderID(at: url) else { continue }
            let selectionID = ProjectSummary.canonicalURL(for: url)
            let isActive = activeID == selectionID
            if recover && !isActive { try? PublishedResultPairStore.recoverInterruptedPublication(at: url) }
            // stamp before reading, so a write that lands mid-read misses next time
            let stamp = ProjectSummaryStamp(folder: folder, projectURL: url)
            let record: ProjectSummaryRecord
            if let cached = summaryCache.withLock({ $0[selectionID] }), cached.stamp == stamp {
                record = cached.record
            } else {
                guard let fresh = readSummaryRecord(at: url, folder: folder, selectionID: selectionID) else {
                    summaryCache.withLock { _ = $0.removeValue(forKey: selectionID) }
                    continue
                }
                record = fresh.record
                // a read that failed on i/o leaves the stamps as they were, so keep it out and try again next scan
                summaryCache.withLock {
                    if fresh.isSettled { $0[selectionID] = CachedProjectSummary(stamp: stamp, record: fresh.record) }
                    else { _ = $0.removeValue(forKey: selectionID) }
                }
            }
            let state: ProjectState
            if isActive {
                state = .active
            } else if record.stage != .done && !record.hasError && ProjectRunLease.isLocked(at: url) {
                state = .runningElsewhere
            } else if record.outputExists {
                state = .ready
            } else if record.hasError || record.stage == .done {
                state = .failed(stage: record.hasError ? record.stage : nil, hasPreviousResult: record.hasPreviousResultHint)
            } else {
                // The saved stage can still describe the last completed step when training stops.
                state = .interrupted(hasPreviousResult: record.hasPreviousResultHint)
            }
            summaries.append(ProjectSummary(
                reference: record.reference, selectionID: selectionID,
                title: record.title, url: url, createdAt: record.createdAt, state: state,
                lastRunCompletedAt: record.lastRunCompletedAt,
                lastActivityAt: record.lastActivityAt,
                stageTimings: record.stageTimings, createToViewerReadySeconds: record.createToViewerReadySeconds,
                input: record.input, requestedRunOptions: record.requestedRunOptions,
                lastOpenedAt: record.lastOpenedAt,
                splatCount: record.splatCount,
                rowAccessibilityID: record.rowAccessibilityID,
                actionAccessibilityID: record.actionAccessibilityID,
                posterFallback: record.posterFallback
            ))
        }
        return summaries
    }

    // isSettled is false when a read failed rather than found the bundle missing or invalid
    nonisolated private static func readSummaryRecord(
        at url: URL, folder: ProjectFolderID, selectionID: URL
    ) -> (record: ProjectSummaryRecord, isSettled: Bool)? {
        let snapshot: ProjectArtifactSnapshot?
        let metadata: ProjectMetadata
        var isSettled = true
        do {
            let loaded = try ProjectArtifactSnapshotStore.load(projectURL: url, validationDepth: .quick)
            snapshot = loaded; metadata = loaded.metadata
        } catch {
            guard let currentMetadata = try? ProjectMetadataStore.load(from: ProjectPaths(root: url).metadataURL) else {
                projectLibraryLogger.notice("Skipping unreadable project at \(url.path, privacy: .private): \(String(describing: error), privacy: .public)")
                return nil
            }
            snapshot = nil; metadata = currentMetadata
            isSettled = error is ProjectArtifactSnapshotError
        }
        var outputURL: URL?
        if let snapshot {
            let output = readyOutput(projectURL: url, snapshot: snapshot, validationDepth: .quick)
            outputURL = output.url; isSettled = isSettled && output.isSettled
        }
        let outputExists = outputURL != nil
        let timings = metadata.stageTimings ?? []
        let latest = max(metadata.createdAt, metadata.checkpoint?.updatedAt ?? metadata.createdAt)
        let completed = timings.reduce(latest) { max($0, $1.startedAt.addingTimeInterval($1.durationSeconds)) }
        let previousResult = PublishedResultResolver.quickPreviousResultHint(projectURL: url, metadata: metadata)
        let lastOpened = LastOpenedSidecar.loadWithSettlement(from: ProjectPaths(root: url).lastOpenedSidecarURL)
        isSettled = isSettled && previousResult.isSettled && lastOpened.isSettled
        let record = ProjectSummaryRecord(
            reference: ProjectReference(id: metadata.id, folder: folder, output: outputURL.flatMap(SplatFileStamp.init(fileAt:))),
            title: displayTitle(metadata.title, projectURL: url),
            createdAt: metadata.createdAt,
            stage: metadata.state.stage,
            hasError: metadata.state.lastError != nil,
            outputExists: outputExists,
            hasPreviousResultHint: previousResult.hint,
            lastRunCompletedAt: completed,
            lastActivityAt: max(completed, metadata.lastRunStartedAt ?? completed, metadata.lastFailureAt ?? completed),
            stageTimings: timings, createToViewerReadySeconds: metadata.createToViewerReadySeconds,
            input: metadata.input, requestedRunOptions: metadata.requestedRunOptions,
            lastOpenedAt: lastOpened.date,
            splatCount: outputExists ? snapshot?.trainingArtifact?.gaussianCount : nil,
            rowAccessibilityID: ProjectListPresentation.rowAccessibilityIdentifier(selectionID: selectionID),
            actionAccessibilityID: ProjectListPresentation.actionAccessibilityIdentifier(selectionID: selectionID),
            posterFallback: GalleryPosterSource.fallbackMedia(projectURL: url, input: metadata.input)
        )
        return (record, isSettled)
    }

    // stored titles predate sanitising; show them clean without rewriting project.json
    nonisolated static func displayTitle(_ stored: String, projectURL: URL) -> String {
        let title = sanitizedTitle(stored)
        return title.isEmpty ? projectURL.deletingPathExtension().lastPathComponent : title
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
        readyOutput(projectURL: projectURL, snapshot: snapshot, validationDepth: validationDepth).url
    }

    // isSettled is false when the output could not be read, as opposed to being absent or invalid
    nonisolated private static func readyOutput(
        projectURL: URL, snapshot: ProjectArtifactSnapshot, validationDepth: ProjectArtifactValidationDepth
    ) -> (url: URL?, isSettled: Bool) {
        guard snapshot.metadata.state.stage == .done, snapshot.metadata.state.lastError == nil,
              let trainingArtifact = snapshot.trainingArtifact,
              trainingArtifact.completionStatus == .completed, trainingArtifact.outputPath == "Output/splat.ply" else { return (nil, true) }
        let outputURL = ProjectPaths(root: projectURL).outputSplatURL
        switch validationDepth {
        case .quick:
            var info = stat()
            if lstat(outputURL.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) != 0 {
                // reading an evicted file's header downloads it; the manifest already vouches for its size
                guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
                      trainingArtifact.outputBytes.map({ $0 == Int64(info.st_size) }) ?? true else { return (nil, true) }
            } else {
                switch ProjectArtifactValidator.validatePlyFile(at: outputURL, depth: .quick) {
                case .valid: break
                // fileExists also says no when the folder cant be searched
                case .missing: return (nil, lstat(outputURL.path, &info) != 0 && errno == ENOENT)
                // read failures land here too and cant be told apart from a bad file
                case .corrupt: return (nil, false)
                }
            }
        case .full:
            do { try TrainingArtifactStore.validateCompletedOutput(trainingArtifact, at: outputURL) } catch { return (nil, false) }
        }
        return (outputURL, true)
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

    static let recommendedFreeSpaceBytes: Int64 = 8 * 1024 * 1024 * 1024
    static let notesAutoSaveDelay: TimeInterval = 1.0

    func scheduleNotesSave(at url: URL, project: ProjectReference?, replacing previous: String, with text: String) {
        if case .pending(_, let existingTask) = notesSave { existingTask?.cancel() }
        // Compare against what the editor loaded, even after several keystrokes.
        let original = pendingNotesSave?.original ?? previous
        let save = PendingNotesSave(url: url, project: project, original: original, text: text)
        let task = Task<Void, Never> { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(AppModel.notesAutoSaveDelay * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.clearNotesSaveTask()
            _ = self?.flushPendingNotesSave()
        }
        notesSave = .pending(save, task: task)
    }

    private func clearNotesSaveTask() {
        if case .pending(let save, _) = notesSave {
            notesSave = .pending(save, task: nil)
        }
    }

    func settleSavedNotesState() {
        if case .saved = notesSave { notesSave = .idle }
    }

    func discardPendingNotesSave() {
        if case .pending(_, let task) = notesSave { task?.cancel() }
        notesSave = .idle
    }

    @discardableResult
    func flushPendingNotesSave(projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) -> Bool {
        if case .pending(_, let task) = notesSave {
            task?.cancel()
            clearNotesSaveTask()
        }
        guard let pending = pendingNotesSave else { return true }
        do {
            guard let project = pending.project else { throw ProjectMetadataStore.SaveError.projectChanged }
            _ = try persistProjectNotes(
                at: pending.url, text: pending.text, replacing: pending.original,
                expected: project, projectRunLeaseOwner: projectRunLeaseOwner
            )
            if ProjectSummary.hasSameLocation(currentProjectURL, pending.url) { currentProjectNotes = pending.text }
            notesSave = .saved
            return true
        } catch ProjectMetadataStore.SaveError.projectChanged {
            notesSave = .failed(pending, message: "The project changed. Copy your edits before reopening Project Info.")
            return false
        } catch {
            presentNotesSaveFailure(projectURL: pending.url, pending: pending)
            return false
        }
    }

    func markProjectOpened(at url: URL, at moment: Date = Date()) {
        try? LastOpenedSidecar.save(moment, to: ProjectPaths(root: url).lastOpenedSidecarURL)
        if !Self.isHostedByXCTest, !ProjectSummary.hasSameLocation(projectBaseDirectory(), url.deletingLastPathComponent()) {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            Self.recentProjectDocuments = nil
        }
    }

    @discardableResult
    func updateProjectNotes(at url: URL, to text: String) -> Bool {
        do {
            let didChange = try persistProjectNotes(at: url, text: text)
            if ProjectSummary.hasSameLocation(currentProjectURL, url) {
                currentProjectNotes = text
                notesSave = .saved
            }
            return didChange
        } catch {
            presentNotesSaveFailure(projectURL: url, pending: PendingNotesSave(url: url, project: nil, original: currentProjectNotes, text: text))
            return false
        }
    }

    private func persistProjectNotes(
        at url: URL, text: String, replacing original: String? = nil,
        expected: ProjectReference? = nil, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil
    ) throws -> Bool {
        let newNotes = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        let didChange = SynchronizedAppValue(false)
        _ = try updateProjectMetadata(at: url, expected: expected, leaseOwner: projectRunLeaseOwner) { metadata in
            guard metadata.notes != newNotes else { return }
            if let original, metadata.notes != original,
               metadata.notes != nil || !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ProjectMetadataStore.SaveError.projectChanged
            }
            metadata.notes = newNotes; didChange.set(true)
        }
        return didChange.value
    }

    private func presentNotesSaveFailure(projectURL: URL, pending: PendingNotesSave? = nil) {
        let activePending = pending ?? pendingNotesSave
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL)
                || activePending.map({ ProjectSummary.hasSameLocation($0.url, projectURL) }) == true else { return }
        let message = "The last edit isn’t saved. Check free space and folder permissions."
        if let activePending {
            notesSave = .failed(activePending, message: message)
        }
        if !ProjectSummary.hasSameLocation(reportProjectURL, projectURL) {
            actionFailure = ActionFailurePresentation(title: "Couldn’t save notes", message: message)
        }
    }

    func presentPendingNotesSaveFailureIfNeeded(at projectURL: URL) {
        guard let pendingNotesSave, ProjectSummary.hasSameLocation(pendingNotesSave.url, projectURL) else { return }
        presentNotesSaveFailure(projectURL: projectURL)
    }

    @discardableResult
    func renameProject(at url: URL, to newTitle: String, expected: ProjectReference? = nil, replacing original: String? = nil) -> Bool {
        let trimmed = Self.sanitizedTitle(newTitle)
        guard !trimmed.isEmpty else { return false }
        actionFailure = nil
        if let refusal = projectMutationRefusal(for: url) {
            actionFailure = ActionFailurePresentation(title: "Couldn’t rename project", message: refusal)
            return false
        }
        do {
            let didChange = SynchronizedAppValue(false)
            _ = try updateProjectMetadata(at: url, expected: expected) { metadata in
                guard metadata.title != trimmed else { return }
                // the editor started from the cleaned title the gallery shows
                if let original, metadata.title != original, Self.displayTitle(metadata.title, projectURL: url) != original {
                    throw ProjectMetadataStore.SaveError.projectChanged
                }
                metadata.title = trimmed; didChange.set(true)
            }
            guard didChange.value else { return false }
            if ProjectSummary.hasSameLocation(currentProjectURL, url) {
                pendingProjectTitle = trimmed
            }
            let key = ProjectSummary.canonicalURL(for: url)
            if let index = projectSummaries.firstIndex(where: { $0.url == url || $0.selectionID == key }) {
                projectSummaries[index].title = trimmed
            }
            refreshProjectSummariesInBackground()
            return true
        } catch ProjectMetadataStore.SaveError.projectChanged {
            actionFailure = .init(title: "Couldn’t rename project", message: "The project changed. Reopen it and try again.")
            refreshProjectSummariesInBackground()
            return false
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
        try editViewerPreferences(at: projectURL) { $0.isUprightFlipActive = isActive }
    }

    @discardableResult
    func updateViewerFocus(at projectURL: URL, mode: ViewerFocusPreference.Mode) throws -> ProjectMetadata {
        try editViewerPreferences(at: projectURL) { preferences in
            var focus = preferences.focus ?? ViewerFocusPreference()
            focus.mode = mode
            preferences.focus = focus
        }
    }

    func applyViewerFocus(_ mode: ViewerFocusPreference.Mode, forProjectAt projectURL: URL) {
        saveViewerChange(at: projectURL) { try updateViewerFocus(at: projectURL, mode: mode) }
    }
}
