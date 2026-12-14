import AppKit
import EasySplatCore
import Foundation

private enum ProjectTrashDisposition { case completed, scheduled, failed }

extension AppModel {
    func isCurrentTaskToken(_ taskToken: UUID?) -> Bool { currentTaskToken == taskToken }

    func cancelCurrentProject(deleteProject: Bool, exitIntent: ExitIntent = .none, window: NSWindow? = nil) {
        if exitIntent != .none { registerExitIntent(exitIntent, window: window) }

        if pendingRunProjectURL != nil || (viewState == .opening && backgroundRun == nil) {
            stopAction = .keepProject
            currentTask?.cancel()
            if currentTask == nil { completeStop() } else { scheduleForcedExitIfNeeded() }
            return
        }

        guard currentTask != nil else {
            if deleteProject, let projectURL = currentProjectURL {
                switch requestProjectTrashMove(at: projectURL) {
                case .completed: finalizeExitIfNeeded()
                case .scheduled: break
                case .failed: abortPendingExitAfterStopFailure()
                }
                return
            }
            currentTaskToken = nil
            isRunActive = false
            reset()
            viewState = .home
            refreshProjectSummariesInBackground()
            finalizeExitIfNeeded()
            return
        }

        let isSetup = runWorkspaceProjectURL == nil
        stopAction = isSetup ? .keepProject : (deleteProject ? .deleteProject : .keepProject)
        lastError = nil
        errorDetails = nil
        if isSetup {
            statusTitle = "Stopping setup…"
            statusDetail = "No project has been created."
        } else if deleteProject {
            statusTitle = "Stopping and moving to Trash…"
            statusDetail = "Waiting for the current step to stop safely…"
        } else if isTrainingStageActive {
            statusTitle = "Saving training checkpoint…"
            statusDetail = nil
        } else {
            statusTitle = "Saving progress…"
            statusDetail = "Keeping completed work and stopping at a safe point…"
        }
        progress = nil
        currentTask?.cancel()
        scheduleForcedExitIfNeeded()
    }

    @discardableResult
    func moveProjectToTrash(at projectURL: URL) -> Bool {
        switch requestProjectTrashMove(at: projectURL) {
        case .completed, .scheduled: true
        case .failed: false
        }
    }

    private func requestProjectTrashMove(at projectURL: URL, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) -> ProjectTrashDisposition {
        guard projectMutationRefusal(for: projectURL) == nil else { return .failed }
        if let timingTask = cancelResultViewerTiming() {
            deferredProjectMutationTask = Task { [weak self, timingTask] in
                await timingTask.value
                guard let self else { return }
                self.deferredProjectMutationTask = nil
                let moved = self.moveProjectToTrashNow(at: projectURL, projectRunLeaseOwner: nil)
                guard self.exitIntent != .none else { return }
                if moved { self.finalizeExitIfNeeded() } else { self.abortPendingExitAfterStopFailure() }
            }
            return .scheduled
        }
        return moveProjectToTrashNow(at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner) ? .completed : .failed
    }

    @discardableResult
    private func moveProjectToTrashNow(at projectURL: URL, projectRunLeaseOwner suppliedOwner: AppProjectRunLeaseOwner?) -> Bool {
        actionFailure = nil
        let acquiredOwner: AppProjectRunLeaseOwner?
        do {
            acquiredOwner = suppliedOwner == nil ? try acquireAppProjectRunLeaseOwner(at: projectURL) : nil
        } catch {
            presentTrashLeaseFailure(error, at: projectURL)
            return false
        }
        defer { acquiredOwner?.release() }
        guard let leaseOwner = suppliedOwner ?? acquiredOwner else {
            presentTrashLeaseFailure(ProjectRunLeaseError.unsafeProject, at: projectURL)
            return false
        }
        if ProjectSummary.hasSameLocation(currentProjectURL, projectURL) {
            guard flushPendingNotesSave(projectRunLeaseOwner: leaseOwner) else { return false }
        }
        do {
            try projectTrashHandler(projectURL)
        } catch {
            let message = "The project stayed in place. Check its permissions."
            if !ownsRunStatus {
                statusTitle = "Couldn’t move project to Trash"
                statusDetail = message
                lastError = statusTitle
                errorDetails = String(reflecting: error)
                progress = nil
            }
            actionFailure = ActionFailurePresentation(title: "Couldn’t move project to Trash", message: message)
            refreshProjectSummariesInBackground()
            return false
        }
        projectSummaries.removeAll { ProjectSummary.hasSameLocation($0.url, projectURL) }
        if ProjectSummary.hasSameLocation(backgroundRun?.projectURL, projectURL), !isRunActive {
            backgroundRun = nil
            resetRunState()
        }
        if ProjectSummary.hasSameLocation(currentProjectURL, projectURL) {
            if backgroundRun != nil {
                clearWorkspacePresentation()
                notesSaveState = .idle
                restoreBackgroundRun()
            } else {
                reset(projectRunLeaseOwner: leaseOwner)
                viewState = .home
            }
        }
        refreshProjectSummariesInBackground()
        return true
    }

    private var ownsRunStatus: Bool { isRunActive || backgroundRun != nil }

    private func presentTrashLeaseFailure(_ error: Error, at projectURL: URL) {
        let detail = "The project stayed in place. Try again when processing finishes."
        actionFailure = ActionFailurePresentation(title: "Couldn’t move project to Trash", message: detail)
        if !ownsRunStatus {
            statusTitle = error.localizedDescription
            statusDetail = detail
            lastError = statusTitle
            errorDetails = String(reflecting: error)
            progress = nil
        }
        presentPendingNotesSaveFailureIfNeeded(at: projectURL)
    }

    var exitConfirmationPresentation: ExitConfirmationPresentation {
        let isOpening = pendingRunProjectURL != nil || (viewState == .opening && backgroundRun == nil)
        let projectExists = runWorkspaceProjectURL != nil && !isOpening
        return ExitConfirmationPresentation(
            title: ProcessingView.stopDialogTitle,
            message: ProcessingView.stopDialogMessage(projectExists: projectExists),
            primaryActionTitle: ProcessingView.stopButtonTitle,
            destructiveActionTitle: projectExists ? ProcessingView.trashButtonTitle : nil
        )
    }

    func presentExitConfirmation() -> ExitDecision {
        if let exitDecisionOverride { return exitDecisionOverride() }
        let presentation = exitConfirmationPresentation
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = presentation.title
        if let message = presentation.message { alert.informativeText = message }
        let saveButton = alert.addButton(withTitle: presentation.primaryActionTitle)
        saveButton.keyEquivalent = "\r"
        if let destructiveTitle = presentation.destructiveActionTitle {
            let deleteButton = alert.addButton(withTitle: destructiveTitle)
            deleteButton.hasDestructiveAction = true
        }
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        let response = alert.runModal()
        if presentation.destructiveActionTitle == nil {
            return response == .alertFirstButtonReturn ? .save : .cancel
        }
        switch response {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .delete
        default: return .cancel
        }
    }

    func registerExitIntent(_ intent: ExitIntent, window: NSWindow? = nil) {
        guard exitIntent != .quit || intent != .closeWindow else { return }
        exitIntent = intent
        pendingCloseWindow = window
        if isStopping { scheduleForcedExitIfNeeded() }
    }

    func consumeWindowCloseBypass(for window: NSWindow) -> Bool {
        guard allowNextWindowClose, pendingCloseWindow === window else { return false }
        allowNextWindowClose = false
        pendingCloseWindow = nil
        exitIntent = .none
        return true
    }

    func scheduleForcedExitIfNeeded() {
        guard exitIntent != .none else { return }
        forcedExitTask?.cancel()
        let intent = exitIntent
        forcedExitTask = Task { [weak self, weak window = pendingCloseWindow] in
            try? await Task.sleep(nanoseconds: Self.forcedExitTimeoutNanoseconds)
            await MainActor.run {
                guard !Task.isCancelled, let self, self.stopAction != nil else { return }
                self.forceFinalizeExit(intent: intent, window: window)
            }
        }
    }

    func cancelForcedExitIfNeeded() { forcedExitTask?.cancel(); forcedExitTask = nil }

    func abortPendingExitAfterStopFailure() {
        cancelForcedExitIfNeeded()
        let rejectedQuit = exitIntent == .quit
        exitIntent = .none
        pendingCloseWindow = nil
        allowNextWindowClose = false
        if rejectedQuit { replyToTerminationRequest(false) }
    }

    func forceFinalizeExit(intent: ExitIntent, window: NSWindow?) {
        guard !hasConfirmedExports else { return }
        switch intent {
        case .none: return
        case .quit:
            exitIntent = .none; pendingCloseWindow = nil
            replyToTerminationRequest(true); NSApp.terminate(nil)
        case .closeWindow:
            if let window { allowNextWindowClose = true; window.performClose(nil) }
            else { exitIntent = .none; pendingCloseWindow = nil }
        }
    }

    func finalizeExitIfNeeded() {
        cancelForcedExitIfNeeded()
        guard !hasConfirmedExports else { return }
        switch exitIntent {
        case .none: break
        case .quit:
            exitIntent = .none; pendingCloseWindow = nil
            replyToTerminationRequest(true); NSApp.terminate(nil)
        case .closeWindow:
            if let window = pendingCloseWindow { allowNextWindowClose = true; window.performClose(nil) }
        }
    }

    @discardableResult
    func startProject(
        input: InputSpec,
        videoTrims: [VideoTrimRange?] = [],
        photoURLs: [URL]? = nil,
        datasetInputSource: DatasetInputSource? = nil,
        title: String,
        taskToken: UUID? = nil,
        timingBoundary: RunTimingBoundary? = nil
    ) async -> ToolchainPaths? {
        guard isCurrentTaskToken(taskToken) else { return nil }
        let timingBoundary = timingBoundary ?? .capture()
        var projectRunLeaseOwner: AppProjectRunLeaseOwner?
        // swift defers run LIFO, release goes first!
        defer { projectRunLeaseOwner?.release() }
        defer { finishRun(taskToken: taskToken, projectRunLeaseOwner: projectRunLeaseOwner) }
        guard !Task.isCancelled else { return nil }

        reset(projectRunLeaseOwner: projectRunLeaseOwner)
        pendingProjectTitle = title
        runPhotosFolderName = photoURLs.flatMap(CaptureWall.commonFolderName)
        viewState = .processing
        phaseStartedAt = Date()
        statusTitle = "Preparing project"
        statusDetail = nil
        progress = nil

        var preparedVideoInput: PreparedVideoInput?
        var preparedPhotoInput: PreparedPhotoInput?
        var preparedDatasetInput: PreparedDatasetInput?
        var projectPublication: ProjectPublicationTransaction?
        var emptyMixedPhotoInput = false
        var runnerStarted = false
        defer { preparedVideoInput?.discard() }
        defer { preparedPhotoInput?.discard() }
        defer { preparedDatasetInput?.discard() }
        defer { try? projectPublication?.abort() }

        do {
            let requestedOptions = requestedRunOptions
            try RunPlanResolver.validate(requestedOptions: requestedOptions, input: input, hardware: hardwareProfile)
            let developmentOverrides = AppConfig.currentDevelopmentOverrides
            var resolvedRunPlan = RunPlanResolver.resolve(
                requestedOptions: requestedOptions, input: input,
                hardware: hardwareProfile, developmentOverrides: developmentOverrides
            )

            let idleSleepAssertion = powerAssertion.beginPreventingIdleSleep(reason: "EasySplat is preparing and processing a project")
            defer { idleSleepAssertion.release() }

            if input.isDataset {
                statusTitle = "Checking dataset"; statusDetail = nil; progress = nil
                guard let datasetKind = input.datasetKind, let datasetInputSource else { throw DatasetInputError.unreadableDataset }
                let prepared = try await datasetInputPreflight(datasetInputSource, datasetKind, projectBaseDirectory())
                preparedDatasetInput = prepared
                resolvedRunPlan = RunPlanResolver.resolve(
                    requestedOptions: requestedOptions, input: input,
                    hardware: hardwareProfile, developmentOverrides: developmentOverrides,
                    datasetImport: RunPlanResolver.DatasetImportContext(
                        route: prepared.plan.route, imageCount: prepared.imageCount,
                        maximumImagePixelDimension: prepared.maximumImagePixelDimension
                    )
                )
                guard isCurrentTaskToken(taskToken) else { return nil }
                let datasetPhotoInput = try await PhotoInputPreflight.prepare(
                    photos: prepared.stagedImages.map(\.url),
                    stagingParent: projectBaseDirectory(),
                    photoSelection: resolvedRunPlan.photoSelection,
                    inputOrdering: resolvedRunPlan.inputOrdering,
                    keyframeBudget: resolvedRunPlan.keyframeBudget,
                    requiredAtomicWorkspaceReserveBytes: Self.atomicReserveBytes(for: resolvedRunPlan),
                    limits: Self.photoLimits(for: resolvedRunPlan),
                    progress: makeStageProgressHandler(taskToken: taskToken, title: "Checking dataset")
                )
                preparedPhotoInput = datasetPhotoInput
                try RunPlanResolver.validatePhotoSelection(validPhotoCount: datasetPhotoInput.summary.validPhotoCount, resolvedPlan: resolvedRunPlan, input: input)
            } else if input.hasPhotos {
                statusTitle = "Checking photos"; statusDetail = nil; progress = nil
                let reservedFrames = RunPlanResolver.minimumReservedVideoFrameCount(keyframeBudget: resolvedRunPlan.keyframeBudget, videoCount: input.videoFiles.count)
                let photoBudget = resolvedRunPlan.photoSelection == .automatic ? resolvedRunPlan.keyframeBudget : max(1, resolvedRunPlan.keyframeBudget - reservedFrames)
                let reserveBytes = Self.atomicReserveBytes(for: resolvedRunPlan)
                let limits = Self.photoLimits(for: resolvedRunPlan)
                let onPhotoProgress = makeStageProgressHandler(taskToken: taskToken, title: "Checking photos")
                do {
                    if let photoURLs {
                        preparedPhotoInput = try await PhotoInputPreflight.prepare(
                            photos: photoURLs, stagingParent: projectBaseDirectory(),
                            photoSelection: resolvedRunPlan.photoSelection, inputOrdering: resolvedRunPlan.inputOrdering,
                            keyframeBudget: photoBudget, requiredAtomicWorkspaceReserveBytes: reserveBytes,
                            limits: limits, progress: onPhotoProgress
                        )
                    } else if let photosFolder = input.photosFolder {
                        preparedPhotoInput = try await PhotoInputPreflight.prepare(
                            folder: URL(fileURLWithPath: photosFolder, isDirectory: true), stagingParent: projectBaseDirectory(),
                            photoSelection: resolvedRunPlan.photoSelection, inputOrdering: resolvedRunPlan.inputOrdering,
                            keyframeBudget: photoBudget, requiredAtomicWorkspaceReserveBytes: reserveBytes,
                            limits: limits, progress: onPhotoProgress
                        )
                    }
                } catch let failure as PhotoInputPreflightFailure where input.hasVideos && failure.issue == .noValidPhotos {
                    emptyMixedPhotoInput = true
                    preparedPhotoInput = nil
                }
                if let preparedPhotoInput {
                    try RunPlanResolver.validatePhotoSelection(validPhotoCount: preparedPhotoInput.summary.validPhotoCount, resolvedPlan: resolvedRunPlan, input: input)
                } else if emptyMixedPhotoInput {
                    try RunPlanResolver.validatePhotoSelection(validPhotoCount: 0, resolvedPlan: resolvedRunPlan, input: input)
                }
            }

            guard isCurrentTaskToken(taskToken) else { return nil }
            if input.hasVideos {
                statusTitle = "Checking videos"; statusDetail = nil; progress = nil
                preparedVideoInput = try await videoInputPreflight.prepare(
                    videoURLs: input.videoFiles.map(URL.init(fileURLWithPath:)),
                    trims: videoTrims,
                    stagingParent: projectBaseDirectory(),
                    requiredAtomicWorkspaceReserveBytes: Self.atomicReserveBytes(for: resolvedRunPlan),
                    analysisPolicy: VideoFrameAnalysisPolicy(resolvedRunPlan: resolvedRunPlan),
                    pairingPolicy: resolvedRunPlan.pairingPolicy,
                    progress: makeStageProgressHandler(taskToken: taskToken, title: "Checking videos")
                )
            }

            guard isCurrentTaskToken(taskToken) else { return nil }
            let capabilityRequest = try resolvedRunPlan.toolchainCapabilityRequest()
            guard let toolchain = try await resolveToolchain(request: capabilityRequest, taskToken: taskToken) else { return nil }

            statusTitle = "Preparing project"; statusDetail = nil; progress = nil
            try Task.checkCancellation()
            let projectID = UUID()
            let publication = try ProjectPublicationTransaction.begin(in: projectBaseDirectory(), title: title, projectID: projectID)
            projectPublication = publication
            let paths = ProjectPaths(root: publication.bundleURL)
            var inputAdoption = ProjectInputAdoption(requestedInput: input)
            defer { inputAdoption.videoInputIntegrityHandoff?.discard() }
            if let preparedVideoInput {
                try inputAdoption.adoptVideos(preparedVideoInput, into: paths)
                try publication.reached(.videoAdopted)
            }
            try Task.checkCancellation()
            if let preparedDatasetInput, let preparedPhotoInput {
                try inputAdoption.adoptDataset(preparedDatasetInput, into: paths, photoInput: preparedPhotoInput)
                try publication.reached(.photosAdopted)
            } else if let preparedPhotoInput {
                try inputAdoption.adoptPhotos(preparedPhotoInput, into: paths)
                try publication.reached(.photosAdopted)
            } else if emptyMixedPhotoInput {
                try inputAdoption.adoptEmptyMixedPhotoFolder(into: paths)
                try publication.reached(.photosAdopted)
            }
            try Task.checkCancellation()
            try paths.ensureDirectories()
            let metadata = ProjectMetadata(
                id: projectID, title: title, input: inputAdoption.input,
                videoInputReceipts: inputAdoption.videoInputReceipts,
                photoInputReceipts: inputAdoption.photoInputReceipts,
                photoSelectionReceipt: inputAdoption.photoSelectionReceipt,
                datasetPoseSeed: inputAdoption.datasetPoseSeed,
                requestedRunOptions: requestedOptions, resolvedRunPlan: resolvedRunPlan,
                viewerPreferences: ViewerPreferences(photosFolderName: runPhotosFolderName),
                lastRunStartedAt: Date()
            )
            try ProjectMetadataStore.save(metadata, to: paths.metadataURL)
            try publication.validateAndSeal(expectedMetadata: metadata)
            try Task.checkCancellation()

            let initialPublicationBinding: InitialProjectPublicationBinding
            do {
                let binding = try publication.publishForAuthenticatedStartup()
                projectRunLeaseOwner = try acquireAppProjectRunLeaseOwner(at: binding.projectURL)
                initialPublicationBinding = binding
            } catch let failure as PublishedProjectCleanupFailure {
                currentInput = inputAdoption.input
                throw failure
            } catch let startupFailure {
                do {
                    try publication.withdrawFailedPublication()
                } catch let withdrawalFailure {
                    let details = failureTechnicalDetails(for: startupFailure) + "\nCould not withdraw the project: \(String(reflecting: withdrawalFailure))"
                    guard let retainedURL = publication.visiblePublishedURL,
                          let retained = try? ProjectMetadataStore.load(from: ProjectPaths(root: retainedURL).metadataURL),
                          retained.id == projectID else {
                        presentUnsavedProjectState(details: [details])
                        failureRetryAllowed = false
                        refreshProjectSummariesInBackground()
                        return nil
                    }
                    projectPublication = nil
                    currentInput = retained.input
                    presentSavedSetupFailure(startupFailure, at: retainedURL, message: "Project saved. Setup couldn’t start.")
                    errorDetails = details
                    return nil
                }
                refreshProjectSummariesInBackground()
                throw startupFailure
            }

            let projectURL = initialPublicationBinding.projectURL
            inputAdoption.videoInputIntegrityHandoff?.discard()
            projectPublication = nil
            currentProjectURL = projectURL
            currentRunOptions = requestedOptions
            currentInput = inputAdoption.input
            clearPendingInputs()
            refreshProjectSummariesInBackground()

            try Task.checkCancellation()
            guard isCurrentTaskToken(taskToken) else { return nil }

            let config = pipelineConfig(
                toolchain: toolchain, resolvedRunPlan: resolvedRunPlan, developmentOverrides: developmentOverrides,
                prePipelineDurationSeconds: timingBoundary.elapsedSeconds(), prePipelineStartedAt: timingBoundary.startedAt,
                projectRunLeaseOwner: projectRunLeaseOwner
            )
            runnerStarted = true
            let completed = try await executePipelineAndInstall(
                projectURL: projectURL, config: config, resumeFrom: nil,
                initialPublicationBinding: initialPublicationBinding, taskToken: taskToken,
                leaseOwner: projectRunLeaseOwner, timingBoundary: timingBoundary
            )
            return completed ? toolchain : nil
        } catch is CancellationError {
            return nil
        } catch let error as RunPlanResolver.ValidationError {
            guard isCurrentTaskToken(taskToken) else { return nil }
            presentValidationFailure(error, details: "Preflight stopped before preparing tools or creating a project.")
        } catch let failure as PhotoInputPreflightFailure {
            guard isCurrentTaskToken(taskToken) else { return nil }
            presentPhotoPreflightFailure(failure)
        } catch let failure as VideoInputPreflightFailure {
            guard isCurrentTaskToken(taskToken) else { return nil }
            let p = Self.videoPreflightFailurePresentation(failure)
            lastError = p.title; statusTitle = p.title; statusDetail = nil
            errorDetails = p.details; progress = nil; failureRetryAllowed = false; viewState = .processing
        } catch let error as DatasetInputError {
            guard isCurrentTaskToken(taskToken) else { return nil }
            lastError = error.localizedDescription; statusTitle = error.localizedDescription
            statusDetail = nil; errorDetails = error.localizedDescription; progress = nil
            failureRetryAllowed = false; viewState = .processing
        } catch let failure as PublishedProjectCleanupFailure {
            guard isCurrentTaskToken(taskToken) else { return nil }
            projectPublication = nil
            presentSavedSetupFailure(failure.underlyingError, at: failure.projectURL, message: failure.localizedDescription)
        } catch {
            guard isCurrentTaskToken(taskToken) else { return nil }
            withRunWorkspace {
                _ = presentRuntimeFailure(
                    error, projectURL: currentProjectURL, runnerStarted: runnerStarted,
                    projectRunLeaseOwner: projectRunLeaseOwner,
                    createFallback: "Couldn’t create the project. Check free space and folder permissions.",
                    openFallback: "Processing stopped. Try again."
                )
            }
        }
        return nil
    }

    private func resolveToolchain(request: ToolchainCapabilityRequest, taskToken: UUID?) async throws -> ToolchainPaths? {
        statusTitle = "Preparing tools"; statusDetail = nil; progress = nil
        let forwarder = ProgressForwarder(model: self, taskToken: taskToken)
        let toolchain = try await toolchainManager.resolveToolchain(request: request) { fraction, message in
            forwarder.update(fraction: fraction, message: message)
        }
        return isCurrentTaskToken(taskToken) ? toolchain : nil
    }

    private func executePipelineAndInstall(
        projectURL: URL,
        config: PipelineRunner.PipelineConfig,
        resumeFrom: PipelineStage?,
        initialPublicationBinding: InitialProjectPublicationBinding?,
        taskToken: UUID?,
        leaseOwner: AppProjectRunLeaseOwner?,
        timingBoundary: RunTimingBoundary?
    ) async throws -> Bool {
        let runner = pipelineRunnerFactory(projectURL, config)
        let forwarder = EventForwarder(model: self, taskToken: taskToken)
        setRunnerExecuting(true, taskToken: taskToken)
        do {
            if let initialPublicationBinding {
                try await runner.run(resumeFrom: resumeFrom, initialPublicationBinding: initialPublicationBinding) { forwarder.handle($0) }
            } else {
                try await runner.run(resumeFrom: resumeFrom) { forwarder.handle($0) }
            }
        } catch {
            forwarder.flush()
            setRunnerExecuting(false, taskToken: taskToken)
            throw error
        }
        forwarder.flush()
        setRunnerExecuting(false, taskToken: taskToken)
        guard isCurrentTaskToken(taskToken) else { return false }

        let installedResult: InstalledCurrentPublishedResult
        do {
            installedResult = try await installFinishedRunResult(at: projectURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            presentOutputMissingFailure(projectURL: projectURL, projectRunLeaseOwner: leaseOwner)
            await refreshPreviousResultAvailability(at: projectURL)
            return false
        }
        guard isCurrentTaskToken(taskToken) else { return false }
        if backgroundRun != nil { return true }
        markProjectOpened(at: projectURL)
        prepareViewerTiming(for: installedResult, projectURL: projectURL, boundary: timingBoundary)
        guard isCurrentTaskToken(taskToken) else { return false }
        viewState = .viewer
        refreshProjectSummariesInBackground()
        return true
    }

    private func makeStageProgressHandler(taskToken: UUID?, title: String) -> @Sendable (Double, String) -> Void {
        { [weak self] fraction, message in
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentTaskToken(taskToken), self.stage == nil,
                      self.statusTitle == title, fraction.isFinite, self.stopAction == nil else { return }
                let value = min(1, max(0, fraction))
                if let previous = self.progress, (value * 100).rounded() <= (previous * 100).rounded(), value != 1 { return }
                self.progress = value
                self.statusDetail = message
            }
        }
    }

    private static func photoLimits(for plan: ResolvedRunPlan) -> PhotoInputPreflightLimits {
        PhotoInputPreflightLimits(
            maximumDecodedDimension: min(4_096, plan.maximumImageDimension),
            maximumConcurrentAnalyses: plan.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks
        )
    }

    private static func atomicReserveBytes(for plan: ResolvedRunPlan) -> Int64 {
        VideoInputPreflight.requiredAtomicWorkspaceReserveBytes(
            keyframeBudget: plan.keyframeBudget, maximumImageDimension: plan.maximumImageDimension,
            maximumFeatureCount: plan.colmapMaximumFeatureCount, maximumMatchCount: plan.colmapMaximumMatchCount,
            retrievalCandidateCount: plan.retrievalCandidateCount
        )
    }

    private func presentValidationFailure(_ error: RunPlanResolver.ValidationError, details: String) {
        let message = error.localizedDescription
        validationRecovery = Self.validationRecovery(for: error)
        failureRetryAllowed = validationRecovery != nil
        lastError = message; statusTitle = message; statusDetail = nil
        errorDetails = details; progress = nil; viewState = .processing
    }

    private func presentPhotoPreflightFailure(_ failure: PhotoInputPreflightFailure) {
        if case .unsupportedSpherical(let issue) = failure.issue {
            let p = Self.unsupportedSphericalMediaPresentation(issue)
            lastError = p.title; statusTitle = p.title; statusDetail = nil
            errorDetails = p.details; progress = nil; failureRetryAllowed = false; viewState = .processing
            return
        }
        if case .accessDenied(let relativePath) = failure.issue {
            let p = Self.accessDeniedPresentation(name: relativePath)
            lastError = p.title; statusTitle = p.title; statusDetail = nil
            errorDetails = p.details; progress = nil; failureRetryAllowed = false; viewState = .processing
            return
        }
        let validationError: RunPlanResolver.ValidationError? = switch failure.issue {
        case .noValidPhotos: .noValidPhotos
        case .useAllExceedsBudget(let selected, let maximum): .photoSelectionExceedsSafeLimit(selected: selected, maximum: maximum)
        default: nil
        }
        if let validationError {
            let message = validationError.localizedDescription
            validationRecovery = Self.validationRecovery(for: validationError)
            lastError = message; statusTitle = message
            errorDetails = "Preflight stopped before preparing tools or creating a project."
        } else {
            let message: String = switch failure.issue {
            case .folderUnavailable: "Choose the photos folder again."
            case .sourceChanged(let path): "\((path as NSString).lastPathComponent) changed. Choose it again."
            case .symbolicLink(let path): "Choose the original file for \((path as NSString).lastPathComponent)."
            case .unreadableEntry(let path): "Couldn’t read \((path as NSString).lastPathComponent)."
            case .copyFailed(let path): "Couldn’t copy \((path as NSString).lastPathComponent) to the project."
            case .tooManyPhotos(let maximum): "Choose up to \(maximum.formatted()) photos."
            case .totalBytesExceeded(let maximum): "Choose up to \(ReportFormat.fileSize(maximum)) of photos."
            case .insufficientSpace(let required, let available): Self.spaceNeeded(required: required, available: available)
            case .capacityUnavailable: "Couldn’t check free space on the project disk."
            case .traversalLimitExceeded: "Choose a smaller folder."
            case .stagingUnavailable: "Check write access to the projects folder."
            default: "Photos couldn’t be prepared."
            }
            lastError = message; statusTitle = message
            errorDetails = String(describing: failure.issue); validationRecovery = nil
        }
        statusDetail = nil; progress = nil; failureRetryAllowed = validationRecovery != nil; viewState = .processing
    }

    @discardableResult
    private func presentRuntimeFailure(
        _ error: Error, projectURL: URL?, runnerStarted: Bool, projectRunLeaseOwner: AppProjectRunLeaseOwner?,
        createFallback: String, openFallback: String, idleStatusDetail: String? = nil
    ) -> Bool {
        configureRuntimeRecovery(for: error)
        let stopFailureCopy = stopAction.map { stopFailurePresentation(for: $0) }
        if stopFailureCopy != nil { stopAction = nil; abortPendingExitAfterStopFailure() }
        let fallbackMessage = if statusTitle == "Preparing tools" {
            toolchainPreparationFailureMessage(for: error)
        } else if projectURL == nil { createFallback } else { openFallback }
        let metadataFailure = error as? PipelineMetadataPersistenceFailure
        let failureMessage = metadataFailure?.originalProcessingFailure?.userMessage
            ?? lastError ?? stopFailureCopy?.detail ?? fallbackMessage
        if lastError == nil { lastError = failureMessage }

        if let metadataFailure {
            if !metadataFailure.terminalFailureWasPersisted, let projectURL {
                do {
                    try persistProjectFailureChecked(
                        failureMessage, stage: metadataFailure.stage, at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner
                    )
                } catch {
                    presentUnsavedProjectState(details: [
                        "Pipeline metadata failure: \(metadataFailure.localizedDescription)",
                        "Fallback metadata failure: \(String(reflecting: error))",
                        metadataFailure.originalProcessingFailure.map {
                            "Original processing message: \($0.userMessage)\nOriginal technical details: \($0.technicalMessage)"
                        },
                    ].compactMap { $0 })
                    return false
                }
            }
        } else if !runnerStarted, let projectURL,
                  !persistProjectFailureOrPresentUnsaved(
                    failureMessage, stage: nil, at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner,
                    primaryFailureDescription: String(reflecting: error)
                  ) {
            return false
        }

        let envDetails = failureTechnicalDetails(for: error)
        errorDetails = (errorDetails.map { $0.isEmpty ? envDetails : $0 + "\n\n" + envDetails }) ?? envDetails
        if let stopFailureCopy {
            statusTitle = stopFailureCopy.title; statusDetail = stopFailureCopy.detail; progress = nil
        } else if statusTitle == "Preparing project" || statusTitle == "Preparing tools" || statusTitle == "Something went wrong" {
            statusTitle = lastError ?? "Something went wrong"
            statusDetail = runnerStarted ? nil : idleStatusDetail
            progress = nil
        }
        viewState = .processing
        refreshProjectSummariesInBackground()
        return true
    }

    private func presentSavedSetupFailure(_ error: Error, at projectURL: URL, message: String) {
        let failure = stopAction == .deleteProject ? "Couldn’t move project to Trash" : message
        if stopAction != nil { stopAction = nil; abortPendingExitAfterStopFailure() }
        currentProjectURL = projectURL
        currentRunOptions = requestedRunOptions
        clearPendingInputs()
        validationRecovery = nil
        failureRetryAllowed = true
        lastError = failure; statusTitle = failure
        statusDetail = (error as? ProjectRunLeaseError)?.localizedDescription
        progress = nil
        errorDetails = failureTechnicalDetails(for: error)
        viewState = .processing
        refreshProjectSummariesInBackground()
    }

    private static func videoPreflightFailurePresentation(_ failure: VideoInputPreflightFailure) -> (title: String, details: String) {
        if let issue = failure.rejectedVideos.lazy.compactMap({ r -> UnsupportedSphericalMediaIssue? in
            if case .unsupportedSpherical(let issue) = r.issue { return issue }; return nil
        }).first { return unsupportedSphericalMediaPresentation(issue) }
        if let denied = failure.rejectedVideos.first(where: { $0.issue == .accessDenied }) {
            return accessDeniedPresentation(name: denied.safeDisplayName)
        }
        let messages = failure.rejectedVideos.map { rejection in
            let message = videoPreflightIssueDescription(rejection)
            guard let details = rejection.technicalDetails, !details.isEmpty else { return message }
            return message + "\n" + details
        }
        let title = failure.rejectedVideos.first.map(videoPreflightIssueDescription) ?? "Choose a readable video."
        return (title, messages.joined(separator: "\n"))
    }

    private static func spaceNeeded(required: Int64, available: Int64) -> String {
        guard required < .max, required > 0, available >= 0 else { return "Choose fewer files." }
        return "\(ReportFormat.fileSize(required)) needed. \(ReportFormat.fileSize(available)) available."
    }

    private static func videoPreflightIssueDescription(_ rejection: VideoInputRejection) -> String {
        let name = rejection.safeDisplayName
        switch rejection.issue {
        case .noVideosSelected: return "Choose a video."
        case .sourceUnavailable, .accessDenied: return "Choose \(name) again."
        case .symbolicLink: return "Choose the original file for \(name)."
        case .notRegularFile, .unreadableMedia, .decodeFailed: return "Couldn’t read \(name)."
        case .emptyFile: return "\(name) is empty."
        case .noUsableVideoTrack: return "\(name) has no video track."
        case .duplicateSource(let first): return "Remove \(name). It duplicates video \(first + 1)."
        case .sourceChanged: return "\(name) changed. Choose it again."
        case .tooManyVideos(let maximum): return "Choose up to \(maximum.formatted()) videos."
        case .totalBytesExceeded(let maximum): return "Choose up to \(ReportFormat.fileSize(maximum)) of video."
        case .insufficientSpace(let required, let available): return spaceNeeded(required: required, available: available)
        case .invalidLimits: return "Couldn’t check the video limits."
        case .invalidTrim: return "Keep at least \(Int(VideoTrimRange.minimumKeptSeconds)) seconds of \(name)."
        case .stagingUnavailable: return "Check write access to the projects folder."
        case .capacityUnavailable: return "Couldn’t check free space on the project disk."
        case .copyFailed: return "Couldn’t copy \(name) to the project."
        case .unsupportedSpherical(let issue): return unsupportedSphericalMediaPresentation(issue).title
        }
    }

    static func accessDeniedPresentation(name: String) -> (title: String, details: String) {
        (
            title: "EasySplat can’t read your files. Choose them again.",
            details: "EasySplat can’t read “\(name)”.\nChoose your photos or video again, then start the splat."
        )
    }

    static func unsupportedSphericalMediaPresentation(_ issue: UnsupportedSphericalMediaIssue) -> (title: String, details: String) {
        (
            title: "360° and 180° media isn’t supported. Export flat views and try again.",
            details: "Detected standardized projection tag: \(issue.tag.rawValue)."
        )
    }

    func resumeProjectTask(
        at url: URL,
        taskToken: UUID? = nil,
        bypassFinishedOutput: Bool = false,
        projectRunLeaseOwner suppliedProjectRunLeaseOwner: AppProjectRunLeaseOwner? = nil,
        timingBoundary: RunTimingBoundary? = nil,
        restartIncompatibleTraining: Bool = false
    ) async {
        var projectRunLeaseOwner = suppliedProjectRunLeaseOwner
        defer { projectRunLeaseOwner?.release() }
        guard isCurrentTaskToken(taskToken) else { return }
        defer { finishRun(taskToken: taskToken, projectRunLeaseOwner: projectRunLeaseOwner) }
        guard !Task.isCancelled else { return }

        pendingRunProjectURL = nil
        reset(projectRunLeaseOwner: projectRunLeaseOwner)
        currentProjectURL = url
        viewState = .opening
        phaseStartedAt = Date()
        statusTitle = "Preparing project"; statusDetail = nil; progress = nil
        var runnerStarted = false

        do {
            let paths = ProjectPaths(root: url)
            var metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
            try Task.checkCancellation()
            currentRunOptions = metadata.requestedRunOptions
            currentInput = metadata.input

            let resolvedResult: ResolvedPublishedResult? = (bypassFinishedOutput || restartIncompatibleTraining)
                ? nil : try await resolvePublishedResult(at: url)
            if let resolvedResult, case .current = resolvedResult,
               installResolvedPublishedResult(resolvedResult, projectURL: url, latestMetadata: metadata),
               let outputURL = outputPlyURL {
                guard isCurrentTaskToken(taskToken) else { return }
                markProjectOpened(at: url)
                if case .current(.receiptBound(let current)) = resolvedResult, let generation = current.publishedResult.generation {
                    if let elapsed = current.presentation.createToViewerReadySeconds {
                        if metadata.createToViewerReadySeconds != elapsed {
                            prepareResultViewerTimingMetadataHealing(
                                projectID: metadata.id, projectURL: url, outputURL: outputURL,
                                expectedPublicationID: current.publishedResult.receipt.publicationID,
                                expectedGeneration: generation, elapsedSeconds: elapsed
                            )
                        }
                    } else if let timingBoundary {
                        prepareResultViewerTiming(
                            projectID: metadata.id, projectURL: url, outputURL: outputURL,
                            expectedPublicationID: current.publishedResult.receipt.publicationID,
                            expectedGeneration: generation, boundary: timingBoundary
                        )
                    }
                } else {
                    cancelResultViewerTiming()
                }
                guard isCurrentTaskToken(taskToken) else { return }
                viewState = .viewer
                refreshProjectSummariesInBackground()
                return
            }

            if projectRunLeaseOwner == nil { projectRunLeaseOwner = try acquireAppProjectRunLeaseOwner(at: url) }
            guard let projectRunLeaseOwner else { throw ProjectRunLeaseBorrowError.released }
            metadata = try projectRunLeaseOwner.withLockedProjectRootDescriptor { try ProjectMetadataStore.load(fromProjectRootDescriptor: $0) }

            if !bypassFinishedOutput, !restartIncompatibleTraining,
               metadata.state.stage == .trainSplat, metadata.state.lastError != nil,
               metadata.needsTrainingMemoryApproval, let recovery = metadata.trainingMemoryRecovery {
                currentRunOptions = metadata.requestedRunOptions; currentInput = metadata.input
                stage = .trainSplat; logLines = loadPipelineLogTail(projectURL: url)
                configureRasterMemoryRecovery(requiredBytes: recovery.requiredBytes, failedBudgetBytes: recovery.failedBudgetBytes, options: metadata.requestedRunOptions)
                await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
                guard isCurrentTaskToken(taskToken) else { return }
                markProjectOpened(at: url); viewState = .processing; refreshProjectSummariesInBackground()
                return
            }

            try Task.checkCancellation()
            currentRunOptions = metadata.requestedRunOptions; currentInput = metadata.input
            viewState = .processing; refreshProjectSummariesInBackground()

            let developmentOverrides = AppConfig.currentDevelopmentOverrides
            let requestedOptions = metadata.requestedRunOptions
            try RunPlanResolver.validate(requestedOptions: requestedOptions, input: metadata.input, hardware: hardwareProfile)
            let resolvedRunPlan = RunPlanResolver.resolve(
                requestedOptions: requestedOptions, input: metadata.input,
                hardware: hardwareProfile, developmentOverrides: developmentOverrides,
                trainingMemoryRetryBudgetBytes: metadata.trainingMemoryRetryBudgetBytes,
                datasetImport: RunPlanResolver.DatasetImportContext(project: metadata)
            )
            if metadata.input.photosFolder != nil {
                let importedPhotos = paths.importedPhotosURL
                if FileManager.default.fileExists(atPath: importedPhotos.path) {
                    try await validatePhotoSelection(input: metadata.input, resolvedRunPlan: resolvedRunPlan, folder: importedPhotos)
                } else if metadata.state.stage == .importInput {
                    try await validatePhotoSelection(input: metadata.input, resolvedRunPlan: resolvedRunPlan)
                }
            }
            guard isCurrentTaskToken(taskToken) else { return }
            let capabilityRequest = try resolvedRunPlan.toolchainCapabilityRequest()
            logLines = []; errorLogLines = []
            let previousLines = loadPipelineLogTail(projectURL: url)
            if !previousLines.isEmpty {
                appendLogLine("========== PREVIOUS LOG (from Logs/pipeline.log) ==========")
                for line in previousLines { appendLogLine("[previous] \(line)") }
            }
            appendLogLine("========== NEW LOG START (current run) ==========")
            appendLogLine("Resumed project")

            let idleSleepAssertion = powerAssertion.beginPreventingIdleSleep(reason: "EasySplat is preparing and resuming a project")
            defer { idleSleepAssertion.release() }

            guard let toolchain = try await resolveToolchain(request: capabilityRequest, taskToken: taskToken) else { return }
            let stageToResume = RunPlanResolver.safeResumeStage(
                bypassFinishedOutput ? .sfmMapping : resumeStage(from: metadata),
                input: metadata.input, previousPlan: metadata.resolvedRunPlan, currentPlan: resolvedRunPlan
            )
            let config = pipelineConfig(
                toolchain: toolchain, resolvedRunPlan: resolvedRunPlan, developmentOverrides: developmentOverrides,
                runIntent: bypassFinishedOutput ? .retrain : .resume,
                restartIncompatibleTraining: restartIncompatibleTraining, projectRunLeaseOwner: projectRunLeaseOwner
            )
            runnerStarted = true
            _ = try await executePipelineAndInstall(
                projectURL: url, config: config, resumeFrom: stageToResume,
                initialPublicationBinding: nil, taskToken: taskToken,
                leaseOwner: projectRunLeaseOwner, timingBoundary: timingBoundary
            )
        } catch is CancellationError {
            return
        } catch let error as RunPlanResolver.ValidationError {
            guard isCurrentTaskToken(taskToken) else { return }
            presentValidationFailure(error, details: "Resume preflight stopped before preparing tools or changing project files.")
            statusDetail = "The saved project and its checkpoint are unchanged."
            await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
            guard isCurrentTaskToken(taskToken) else { return }
            viewState = .processing; refreshProjectSummariesInBackground()
        } catch let error as VideoInputReceiptValidationError {
            guard isCurrentTaskToken(taskToken) else { return }
            lastError = "A saved video changed"; statusTitle = lastError!
            statusDetail = "Choose the original video again and start a new project."
            errorDetails = error.localizedDescription; progress = nil; failureRetryAllowed = false
            await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
            guard isCurrentTaskToken(taskToken) else { return }
            viewState = .processing; refreshProjectSummariesInBackground()
        } catch let error as ProjectRunLeaseError {
            guard isCurrentTaskToken(taskToken) else { return }
            presentProjectMutationFailure(error, fallbackTitle: "Couldn’t resume this project")
            errorDetails = String(reflecting: error); progress = nil
            await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
            guard isCurrentTaskToken(taskToken) else { return }
            viewState = .processing; refreshProjectSummariesInBackground()
        } catch {
            guard isCurrentTaskToken(taskToken) else { return }
            let shouldContinue = withRunWorkspace { () -> Bool in
                presentRuntimeFailure(
                    error, projectURL: url, runnerStarted: runnerStarted, projectRunLeaseOwner: projectRunLeaseOwner,
                    createFallback: "Couldn’t open this project. It was not changed.",
                    openFallback: runnerStarted ? "Processing stopped. Try again." : "Couldn’t open this project. It was not changed.",
                    idleStatusDetail: "The saved project and its checkpoint are unchanged."
                )
            }
            guard shouldContinue else { return }
            await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
            guard isCurrentTaskToken(taskToken) else { return }
            withRunWorkspace { viewState = .processing; refreshProjectSummariesInBackground() }
        }
    }

    private func toolchainPreparationFailureMessage(for error: Error) -> String {
        error is ToolchainManager.ToolchainError
            ? "EasySplat’s built-in tools are missing or damaged. Reinstall EasySplat."
            : "Couldn’t prepare the required tools."
    }

    private func failureTechnicalDetails(for error: Error) -> String {
        var lines = ["Underlying error: \(String(reflecting: error))"]
        if AppConfig.allowsDevelopmentOverrides { lines.append("Development builds resolve tools from EASYSPLAT_LOCAL_TOOLCHAIN_ROOT.") }
        return lines.joined(separator: "\n")
    }

    func reset(projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) {
        cancelForcedExitIfNeeded()
        cancelResultViewerTiming()
        resetRunState()
        let notesSaved = flushPendingNotesSave(projectRunLeaseOwner: projectRunLeaseOwner)
        clearWorkspacePresentation()
        backgroundRun = nil
        if notesSaved { notesSaveState = .idle; actionFailure = nil }
    }

    func resetRunState() {
        stage = nil; progress = nil; statusTitle = "Ready"; statusDetail = nil
        stageStartedAt = nil; phaseStartedAt = nil; runSubstep = nil
        trainingTimeEstimate.reset(); lastPipelineEventAt = nil
        logLines = []; errorLogLines = []
        lastProgressLogAt = .distantPast; lastProgressLogStage = nil
        lastTrainingImagesBucket = -1; lastTrainingSparseBucket = -1; lastTrainingStepsBucket = -1
        lastStageLogAt = .distantPast; lastStageLogMessage = ""; lastStageLogStage = nil
        lastToolchainMilestoneMessage = ""; toolchainDownloadBucketByLabel = [:]
        lastError = nil; errorDetails = nil; validationRecovery = nil; failureRetryAllowed = true
        clearTrainingPreview(); stopAction = nil; runPhotosFolderName = nil
    }

    func clearWorkspacePresentation() {
        cancelProjectViewing()
        outputPlyURL = nil; currentStageTimings = []; currentCreateToViewerReadySeconds = nil
        currentOutputPlyInfo = nil; currentRunOptions = nil; currentInput = nil; currentProjectNotes = ""
        clearResolvedPublishedResult()
        currentProjectURL = nil; pendingProjectTitle = nil
        cancelSharing(); shareStatusMessage = nil; shareStatusIsError = false
    }

    private func validatePhotoSelection(input: InputSpec, resolvedRunPlan: ResolvedRunPlan, folder overrideFolder: URL? = nil) async throws {
        guard let folderPath = input.photosFolder else { return }
        statusTitle = "Checking photos"; statusDetail = nil; progress = nil
        let folder = overrideFolder ?? URL(fileURLWithPath: folderPath, isDirectory: true)
        let inspectionTask = Task.detached(priority: .userInitiated) { try PhotoInputPreflight.inspect(folder: folder) }
        let summary = try await withTaskCancellationHandler { try await inspectionTask.value } onCancel: { inspectionTask.cancel() }
        try RunPlanResolver.validatePhotoSelection(validPhotoCount: summary.validPhotoCount, resolvedPlan: resolvedRunPlan, input: input)
    }

    func installFinishedRunResult(at projectURL: URL) async throws -> InstalledCurrentPublishedResult {
        let started = Date()
        runSubstep = RunSubstep(kind: .verifyingSplat)
        lastPipelineEventAt = started
        let installed = try await resolveAndInstallCurrentPublishedResult(at: projectURL)
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        appendLogLine("[Finishing] Result verified in \(seconds) s")
        return installed
    }

    func finishRun(taskToken: UUID?, projectRunLeaseOwner: AppProjectRunLeaseOwner?) {
        guard currentTaskToken == taskToken else { return }
        currentTask = nil; currentTaskToken = nil; isRunBackgroundable = false; isRunActive = false
        if stopAction != nil {
            completeStop(projectRunLeaseOwner: projectRunLeaseOwner)
        } else {
            pendingRunProjectURL = nil
            if currentProjectURL == nil, let lastError, errorLogLines.isEmpty {
                appendLogLine("[err] \(lastError)", isError: true)
                if let errorDetails, errorDetails != lastError {
                    appendLogLine(errorDetails, isError: true)
                }
            }
            if backgroundRun != nil, lastError == nil { backgroundRun = nil; resetRunState() }
            refreshProjectSummariesInBackground()
        }
    }

    func presentOutputMissingFailure(projectURL: URL, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) {
        withRunWorkspace {
            let message = "Processing failed. Expected outputs were missing."
            lastError = message; statusTitle = message; statusDetail = nil; progress = nil
            errorDetails = "The run finished, but EasySplat could not find a valid output PLY file."
            outputPlyURL = nil; currentOutputPlyInfo = nil; currentRunOptions = nil; currentInput = nil
            guard persistProjectFailureOrPresentUnsaved(
                message, stage: nil, at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner,
                primaryFailureDescription: errorDetails ?? message
            ) else { return }
            appendLogLine("[err] \(message)", isError: true)
            viewState = .processing; refreshProjectSummariesInBackground()
        }
    }

    @discardableResult
    private func persistProjectFailureChecked(_ message: String, stage: PipelineStage?, at projectURL: URL, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) throws -> ProjectMetadata {
        try updateProjectMetadata(at: projectURL, leaseOwner: projectRunLeaseOwner) { metadata in
            metadata.state = PipelineState(stage: stage ?? metadata.state.stage, lastError: message)
            metadata.checkpoint = nil; metadata.lastRunStartedAt = nil; metadata.lastFailureAt = Date()
        }
    }

    private func persistProjectFailureOrPresentUnsaved(
        _ message: String, stage: PipelineStage?, at projectURL: URL,
        projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil, primaryFailureDescription: String
    ) -> Bool {
        do {
            try persistProjectFailureChecked(message, stage: stage, at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner)
            return true
        } catch {
            presentUnsavedProjectState(details: ["Processing failure: \(primaryFailureDescription)", "Fallback metadata failure: \(String(reflecting: error))"])
            return false
        }
    }

    private func presentUnsavedProjectState(details: [String]) {
        let message = "Project state wasn’t saved. Free up disk space or check folder permissions."
        cancelForcedExitIfNeeded(); stopAction = nil; abortPendingExitAfterStopFailure()
        lastError = message; statusTitle = message; statusDetail = nil; progress = nil
        failureRetryAllowed = true; errorDetails = details.joined(separator: "\n"); viewState = .processing
    }

    func acquireAppProjectRunLeaseOwner(at projectURL: URL) throws -> AppProjectRunLeaseOwner {
        try AppProjectRunLeaseOwner(projectURL: projectURL, acquire: projectRunLeaseOwnerAcquirer)
    }

    @discardableResult
    func updateProjectMetadata(at projectURL: URL, leaseOwner suppliedLeaseOwner: AppProjectRunLeaseOwner? = nil, mutation: @escaping ProjectMetadataMutation) throws -> ProjectMetadata {
        let acquiredLeaseOwner = suppliedLeaseOwner == nil ? try acquireAppProjectRunLeaseOwner(at: projectURL) : nil
        defer { acquiredLeaseOwner?.release() }
        guard let leaseOwner = suppliedLeaseOwner ?? acquiredLeaseOwner else { throw ProjectRunLeaseBorrowError.released }
        return try leaseOwner.withLockedProjectRootDescriptor { try projectMetadataUpdater($0, mutation) }
    }

    func presentProjectMutationFailure(_ error: Error?, fallbackTitle: String) {
        if let leaseError = error as? ProjectRunLeaseError {
            statusTitle = leaseError.localizedDescription
            statusDetail = "The project was not changed. Try again when processing finishes."
        } else {
            statusTitle = fallbackTitle
            statusDetail = "The project was not changed. Check folder permissions and try again."
        }
        lastError = statusTitle
        if viewState == .viewer, let statusDetail { actionFailure = ActionFailurePresentation(title: statusTitle, message: statusDetail) }
    }

    func pipelineConfig(
        toolchain: ToolchainPaths,
        resolvedRunPlan: ResolvedRunPlan? = nil,
        developmentOverrides: DevelopmentOverrides = AppConfig.currentDevelopmentOverrides,
        prePipelineDurationSeconds: TimeInterval = 0,
        prePipelineStartedAt: Date? = nil,
        runIntent: PipelineRunner.RunIntent = .resume,
        restartIncompatibleTraining: Bool = false,
        projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil
    ) -> PipelineRunner.PipelineConfig {
        let config = PipelineRunner.PipelineConfig(
            toolchain: toolchain, developmentOverrides: developmentOverrides, hardwareProfile: hardwareProfile,
            resolvedRunPlan: resolvedRunPlan, prePipelineDurationSeconds: prePipelineDurationSeconds, prePipelineStartedAt: prePipelineStartedAt,
            trainingPreviewPolicy: .enabled, runIntent: runIntent, restartIncompatibleTraining: restartIncompatibleTraining
        )
        return projectRunLeaseOwner?.borrowingLease(in: config) ?? config
    }

    func completeStop(projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) {
        let retainedFailure = actionFailure
        defer { if actionFailure == nil { actionFailure = retainedFailure } }
        let action = stopAction
        stopAction = nil
        if pendingRunProjectURL != nil {
            pendingRunProjectURL = nil; refreshProjectSummariesInBackground(); finalizeExitIfNeeded()
            return
        }
        let projectURL = runWorkspaceProjectURL
        let ranInBackground = backgroundRun != nil
        if ranInBackground { backgroundRun = nil; resetRunState() }
        if action == .deleteProject, let projectURL {
            switch requestProjectTrashMove(at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner) {
            case .completed: finalizeExitIfNeeded()
            case .scheduled: break
            case .failed: abortPendingExitAfterStopFailure()
            }
            return
        }
        if !ranInBackground { reset(projectRunLeaseOwner: projectRunLeaseOwner); viewState = .home }
        refreshProjectSummariesInBackground()
        if !ranInBackground, action == .keepProject, projectURL != nil, exitIntent == .none {
            launchRouteState = .decided; workspaceRoute = .gallery
        }
        finalizeExitIfNeeded()
    }
}

// batch event bursts from msplat so the UI stays responsive
private final class EventForwarder: @unchecked Sendable {
    private weak var model: AppModel?
    private let taskToken: UUID?
    private let lock = NSLock()
    private var pending: [PipelineEvent] = []
    private var drainScheduled = false

    init(model: AppModel, taskToken: UUID?) { self.model = model; self.taskToken = taskToken }

    func handle(_ event: PipelineEvent) {
        lock.lock()
        pending.append(event)
        let shouldSchedule = !drainScheduled
        if shouldSchedule { drainScheduled = true }
        lock.unlock()
        guard shouldSchedule else { return }
        Task { @MainActor in self.flush() }
    }

    @MainActor
    func flush() {
        for event in takePendingBatch() {
            guard let model, model.isCurrentTaskToken(taskToken) else { return }
            model.handle(event: event)
        }
    }

    private func takePendingBatch() -> [PipelineEvent] {
        lock.lock()
        defer { lock.unlock() }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        drainScheduled = false
        return batch
    }
}

private final class ProgressForwarder: @unchecked Sendable {
    private weak var model: AppModel?
    private let taskToken: UUID?

    init(model: AppModel, taskToken: UUID?) { self.model = model; self.taskToken = taskToken }

    func update(fraction: Double, message: String) {
        Task { @MainActor in
            guard let model, model.isCurrentTaskToken(taskToken), model.statusTitle == "Preparing tools",
                  model.stopAction == nil, fraction.isFinite, model.progress.map({ fraction >= $0 }) ?? true else { return }
            model.handleToolchainProgress(fraction: fraction, message: message)
        }
    }
}

protocol PipelineRunning {
    func run(resumeFrom lastCompletedStage: PipelineStage?, events: @escaping @Sendable (PipelineEvent) -> Void) async throws
    func run(resumeFrom lastCompletedStage: PipelineStage?, initialPublicationBinding: InitialProjectPublicationBinding?, events: @escaping @Sendable (PipelineEvent) -> Void) async throws
}

extension PipelineRunning {
    func run(resumeFrom lastCompletedStage: PipelineStage?, initialPublicationBinding: InitialProjectPublicationBinding?, events: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        try await run(resumeFrom: lastCompletedStage, events: events)
    }
}

extension PipelineRunner: PipelineRunning {
    func run(resumeFrom lastCompletedStage: PipelineStage?, events: @escaping @Sendable (PipelineEvent) -> Void) async throws {
        try await run(resumeFrom: lastCompletedStage, initialPublicationBinding: nil, events: events)
    }
}
