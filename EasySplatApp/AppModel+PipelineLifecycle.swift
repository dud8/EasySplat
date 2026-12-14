import AppKit
import EasySplatCore
import Foundation
import os

private enum ProjectTrashDisposition { case completed, scheduled, failed }
private enum PipelineExecutionOutcome { case completed, stoppedForDebugOverride, failedOutputMissing }

extension AppModel {
    func isCurrentTaskToken(_ taskToken: UUID?) -> Bool { currentTaskToken == taskToken }

    func cancelCurrentProject(deleteProject: Bool, exitIntent: ExitIntent = .none, window: NSWindow? = nil) {
        switch activeTask {
        case .idle, .failedBackgroundRun:
            return
        case .openingPreviousResult(_, let task, _):
            if exitIntent != .none { registerExitIntent(exitIntent, window: window) }
            task?.cancel()
            return
        case .running(var session):
            session.stopConfirmationToken = nil
            if exitIntent != .none { registerExitIntent(exitIntent, window: window) }
            if case .stopping = session.phase {
                activeTask = .running(session)
                session.task?.cancel()
                scheduleForcedExitIfNeeded()
                return
            }
            let fromBackground: Bool
            if case .background = session.placement { fromBackground = true } else { fromBackground = false }
            let isOpening: Bool
            let pendingURL: URL?
            if case .preflight(let url) = session.phase {
                pendingURL = url
                isOpening = url != nil || (viewState == .opening && !fromBackground)
            } else {
                pendingURL = nil
                isOpening = viewState == .opening && !fromBackground
            }
            if isOpening {
                session.phase = .stopping(action: .keepProject, fromBackground: fromBackground, wasOpening: pendingURL != nil)
                activeTask = .running(session)
                session.task?.cancel()
                scheduleForcedExitIfNeeded()
                return
            }
            let isSetup = runWorkspaceProjectURL == nil
            let action: StopAction = isSetup ? .keepProject : (deleteProject ? .deleteProject : .keepProject)
            session.phase = .stopping(action: action, fromBackground: fromBackground, wasOpening: false)
            activeTask = .running(session)
            let title: String
            let detail: String?
            if isSetup {
                title = "Stopping setup…"
                detail = "No project has been created."
            } else if deleteProject {
                title = "Stopping and moving to Trash…"
                detail = "Waiting for the current step to stop safely…"
            } else if isTrainingStageActive {
                title = "Saving training checkpoint…"
                detail = nil
            } else {
                title = "Saving progress…"
                detail = "Keeping completed work and stopping at a safe point…"
            }
            runActivity = .stopping(title: title, stage: stage)
            statusDetail = detail
            session.task?.cancel()
            scheduleForcedExitIfNeeded()
        }
    }

    @discardableResult
    func moveProjectToTrash(at projectURL: URL, expected: ProjectReference? = nil) -> Bool {
        switch requestProjectTrashMove(at: projectURL, expected: expected) {
        case .completed, .scheduled: true
        case .failed: false
        }
    }

    private func requestProjectTrashMove(
        at projectURL: URL, expected: ProjectReference? = nil, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil
    ) -> ProjectTrashDisposition {
        guard projectMutationRefusal(for: projectURL) == nil else { return .failed }
        if let timingTask = cancelResultViewerTiming() {
            deferredProjectMutationTask = Task { [weak self, timingTask] in
                await timingTask.value
                guard let self else { return }
                self.deferredProjectMutationTask = nil
                let moved = self.moveProjectToTrashNow(at: projectURL, expected: expected, projectRunLeaseOwner: nil)
                guard self.exitIntent != .none else { return }
                if moved { self.resumeDeferredExit() } else { self.abortPendingExitAfterStopFailure() }
            }
            return .scheduled
        }
        return moveProjectToTrashNow(at: projectURL, expected: expected, projectRunLeaseOwner: projectRunLeaseOwner) ? .completed : .failed
    }

    @discardableResult
    private func moveProjectToTrashNow(
        at projectURL: URL, expected: ProjectReference?, projectRunLeaseOwner suppliedOwner: AppProjectRunLeaseOwner?
    ) -> Bool {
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
        do {
            // The confirmation may have been open while Finder replaced the bundle.
            try validateProject(expected, under: leaseOwner)
            guard expected?.matchesOutput(at: projectURL) != false else { throw ProjectMetadataStore.SaveError.projectChanged }
            if ProjectSummary.hasSameLocation(pendingNotesSave?.url, projectURL) {
                guard flushPendingNotesSave(projectRunLeaseOwner: leaseOwner) else { return false }
            }
            try projectTrashHandler(projectURL)
        } catch ProjectMetadataStore.SaveError.projectChanged {
            actionFailure = .init(title: "Couldn’t move project to Trash", message: "The project changed. Reopen it and try again.")
            refreshProjectSummariesInBackground()
            return false
        } catch {
            let message = "The project stayed in place. Check its permissions."
            if !ownsRunStatus {
                runActivity = .failed(RunFailure(
                    message: "Couldn’t move project to Trash",
                    details: String(reflecting: error),
                    retry: .none,
                    stage: nil,
                    origin: currentRunOrigin
                ))
                statusDetail = message
            }
            actionFailure = ActionFailurePresentation(title: "Couldn’t move project to Trash", message: message)
            refreshProjectSummariesInBackground()
            return false
        }
        let trashedID = ProjectSummary.canonicalURL(for: projectURL)
        projectSummaries.removeAll { $0.url == projectURL || $0.selectionID == trashedID }
        if case .failedBackgroundRun = activeTask,
           ProjectSummary.hasSameLocation(backgroundRun?.projectURL, projectURL) {
            activeTask = .idle
            resetRunState()
        }
        if ProjectSummary.hasSameLocation(currentProjectURL, projectURL) {
            if backgroundRun != nil {
                clearWorkspacePresentation()
                settleSavedNotesState()
                restoreBackgroundRun()
            } else {
                reset(projectRunLeaseOwner: leaseOwner)
                workspaceScreen = .capture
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
            runActivity = .failed(RunFailure(
                message: error.localizedDescription,
                details: String(reflecting: error),
                retry: .none,
                stage: nil,
                origin: currentRunOrigin
            ))
            statusDetail = detail
        }
        presentPendingNotesSaveFailureIfNeeded(at: projectURL)
    }

    var exitConfirmationPresentation: ExitConfirmationPresentation {
        let isOpening = pendingRunProjectURL != nil || (viewState == .opening && backgroundRun == nil)
        let projectExists = runWorkspaceProjectURL != nil && !isOpening
        return ExitConfirmationPresentation(
            title: projectExists && isRunOffStage ? "Stop “\(runWorkspaceTitle)”?" : ProcessingView.stopDialogTitle,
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

    func requestExit(_ intent: ExitIntent, window: NSWindow? = nil) -> NSApplication.TerminateReply {
        if hasConfirmedExports || deferredProjectMutationTask != nil || isStopping {
            registerExitIntent(intent, window: window)
            return .terminateLater
        }
        guard isRunActive, let token = currentTaskToken else { return .terminateNow }
        let decision = presentExitConfirmation()
        guard decision != .cancel else { return .terminateCancel }
        // The run can finish inside the alert's nested event loop.
        guard isRunActive else { return .terminateNow }
        guard isCurrentTaskToken(token) else { return .terminateCancel }
        cancelCurrentProject(deleteProject: decision == .delete, exitIntent: intent, window: window)
        return .terminateLater
    }

    func resumeDeferredExit() {
        guard !hasConfirmedExports, deferredProjectMutationTask == nil else { return }
        switch pendingExit {
        case .none: break
        case .quit: resumeDeferredQuit?()
        case .closeWindow(let box, _, _):
            let window = box.window
            pendingExit = .none
            window?.performClose(nil)
        }
    }

    func registerExitIntent(_ intent: ExitIntent, window: NSWindow? = nil) {
        guard intent != .none else { return }
        if case .quit = pendingExit, intent == .closeWindow { return }
        let existingTask = pendingExit.forcedExitTask
        switch intent {
        case .none:
            return
        case .quit:
            pendingExit = .quit(forcedExitTask: existingTask)
        case .closeWindow:
            guard let window else {
                pendingExit.forcedExitTask?.cancel()
                pendingExit = .none
                return
            }
            pendingExit = .closeWindow(WeakWindowBox(window), bypassArmed: false, forcedExitTask: existingTask)
        }
        if isStopping { scheduleForcedExitIfNeeded() }
    }

    func consumeWindowCloseBypass(for window: NSWindow) -> Bool {
        guard case .closeWindow(let box, let bypassArmed, let task) = pendingExit,
              bypassArmed, box.window === window else { return false }
        task?.cancel()
        pendingExit = .none
        return true
    }

    func scheduleForcedExitIfNeeded() {
        guard exitIntent != .none else { return }
        pendingExit.forcedExitTask?.cancel()
        let intent = exitIntent
        let targetWindow = pendingCloseWindow
        let task = Task { [weak self, weak window = targetWindow] in
            try? await Task.sleep(nanoseconds: Self.forcedExitTimeoutNanoseconds)
            await MainActor.run {
                guard !Task.isCancelled, let self, self.stopAction != nil else { return }
                self.forceFinalizeExit(intent: intent, window: window)
            }
        }
        switch pendingExit {
        case .none:
            task.cancel()
        case .quit:
            pendingExit = .quit(forcedExitTask: task)
        case .closeWindow(let box, let bypassArmed, _):
            pendingExit = .closeWindow(box, bypassArmed: bypassArmed, forcedExitTask: task)
        }
    }

    func cancelForcedExitIfNeeded() {
        switch pendingExit {
        case .none: break
        case .quit(let task):
            task?.cancel()
            pendingExit = .quit(forcedExitTask: nil)
        case .closeWindow(let box, let bypassArmed, let task):
            task?.cancel()
            pendingExit = .closeWindow(box, bypassArmed: bypassArmed, forcedExitTask: nil)
        }
    }

    func abortPendingExitAfterStopFailure() {
        let rejectedQuit: Bool
        if case .quit = pendingExit { rejectedQuit = true } else { rejectedQuit = false }
        pendingExit.forcedExitTask?.cancel()
        pendingExit = .none
        if rejectedQuit { replyToTerminationRequest(false) }
    }

    func forceFinalizeExit(intent: ExitIntent, window: NSWindow?) {
        guard !hasConfirmedExports else { return }
        pendingExit.forcedExitTask?.cancel()
        switch intent {
        case .none: return
        case .quit:
            pendingExit = .none
            replyToTerminationRequest(true)
        case .closeWindow:
            guard let window else { pendingExit = .none; return }
            pendingExit = .closeWindow(WeakWindowBox(window), bypassArmed: true, forcedExitTask: nil)
            window.performClose(nil)
            // Disarm if performClose did not route through windowShouldClose (e.g. sheet attached or already closed).
            if case .closeWindow(let box, let armed, _) = pendingExit, armed, box.window === window {
                pendingExit = .none
            }
        }
    }

    func finalizeExitIfNeeded() {
        cancelForcedExitIfNeeded()
        guard !hasConfirmedExports else { return }
        switch pendingExit {
        case .none: break
        case .quit:
            pendingExit = .none
            replyToTerminationRequest(true)
        case .closeWindow(let box, _, _):
            guard let window = box.window else {
                pendingExit = .none
                return
            }
            pendingExit = .closeWindow(box, bypassArmed: true, forcedExitTask: nil)
            window.performClose(nil)
            if case .closeWindow(let currentBox, let armed, _) = pendingExit, armed, currentBox.window === window {
                pendingExit = .none
            }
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
        var debugStopped = false
        // swift defers run LIFO, release goes first!
        defer { projectRunLeaseOwner?.release() }
        defer { finishRun(taskToken: taskToken, projectRunLeaseOwner: projectRunLeaseOwner, debugStopped: debugStopped) }
        guard !Task.isCancelled else { return nil }

        reset(projectRunLeaseOwner: projectRunLeaseOwner)
        pendingProjectTitle = title
        runPhotosFolderName = photoURLs.flatMap(CaptureWall.commonFolderName)
        workspaceScreen = .processing
        phaseStartedAt = Date()
        runActivity = .preflight(step: .preparingProject, progress: nil)
        statusDetail = nil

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
            let requestedOptions = input.isDataset
                ? HomeView.automaticOptions(keeping: requestedRunOptions, resourcePolicy: requestedRunOptions.resourcePolicy)
                : requestedRunOptions
            try RunPlanResolver.validate(requestedOptions: requestedOptions, input: input, hardware: hardwareProfile)
            let developmentOverrides = AppConfig.currentDevelopmentOverrides
            var resolvedRunPlan = RunPlanResolver.resolve(
                requestedOptions: requestedOptions, input: input,
                hardware: hardwareProfile, developmentOverrides: developmentOverrides
            )

            let idleSleepAssertion = powerAssertion.beginPreventingIdleSleep(reason: "EasySplat is preparing and processing a project")
            defer { idleSleepAssertion.release() }

            if input.isDataset {
                runActivity = .preflight(step: .checkingDataset, progress: nil); statusDetail = nil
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
                    progress: makeStageProgressHandler(taskToken: taskToken, step: .checkingDataset)
                )
                preparedPhotoInput = datasetPhotoInput
                try RunPlanResolver.validatePhotoSelection(validPhotoCount: datasetPhotoInput.summary.validPhotoCount, resolvedPlan: resolvedRunPlan, input: input)
            } else if input.hasPhotos {
                runActivity = .preflight(step: .checkingPhotos, progress: nil); statusDetail = nil
                let reservedFrames = RunPlanResolver.minimumReservedVideoFrameCount(keyframeBudget: resolvedRunPlan.keyframeBudget, videoCount: input.videoFiles.count)
                let photoBudget = resolvedRunPlan.photoSelection == .automatic ? resolvedRunPlan.keyframeBudget : max(1, resolvedRunPlan.keyframeBudget - reservedFrames)
                let reserveBytes = Self.atomicReserveBytes(for: resolvedRunPlan)
                let limits = Self.photoLimits(for: resolvedRunPlan)
                let onPhotoProgress = makeStageProgressHandler(taskToken: taskToken, step: .checkingPhotos)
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
                runActivity = .preflight(step: .checkingVideos, progress: nil); statusDetail = nil
                preparedVideoInput = try await videoInputPreflight.prepare(
                    videoURLs: input.videoFiles.map(URL.init(fileURLWithPath:)),
                    trims: videoTrims,
                    stagingParent: projectBaseDirectory(),
                    requiredAtomicWorkspaceReserveBytes: Self.atomicReserveBytes(for: resolvedRunPlan),
                    analysisPolicy: VideoFrameAnalysisPolicy(resolvedRunPlan: resolvedRunPlan),
                    pairingPolicy: resolvedRunPlan.pairingPolicy,
                    progress: makeStageProgressHandler(taskToken: taskToken, step: .checkingVideos)
                )
            }

            guard isCurrentTaskToken(taskToken) else { return nil }
            let capabilityRequest = try resolvedRunPlan.toolchainCapabilityRequest()
            guard let toolchain = try await resolveToolchain(request: capabilityRequest, taskToken: taskToken) else { return nil }

            runActivity = .preflight(step: .preparingProject, progress: nil); statusDetail = nil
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

            let initialPublicationBinding = try publication.publishForAuthenticatedStartup()
            let projectURL = initialPublicationBinding.projectURL
            displayedProject = ProjectFolderID(at: projectURL).map { ProjectReference(id: projectID, folder: $0) }
            projectPublication = nil
            currentInput = inputAdoption.input
            do {
                projectRunLeaseOwner = try acquireAppProjectRunLeaseOwner(at: projectURL)
            } catch {
                // A second window or process may already own the published project.
                guard let retained = try? ProjectMetadataStore.load(from: ProjectPaths(root: projectURL).metadataURL),
                      retained.id == projectID else {
                    presentUnsavedProjectState(details: [failureTechnicalDetails(for: error)])
                    refreshProjectSummariesInBackground()
                    return nil
                }
                presentSavedSetupFailure(error, at: projectURL, message: "Project saved. Setup couldn’t start.")
                return nil
            }

            inputAdoption.videoInputIntegrityHandoff?.discard()
            currentProjectURL = projectURL
            currentRunOptions = requestedOptions
            markProjectOpened(at: projectURL)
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
            let outcome = try await executePipelineAndInstall(
                projectURL: projectURL, config: config, resumeFrom: nil,
                initialPublicationBinding: initialPublicationBinding, taskToken: taskToken,
                leaseOwner: projectRunLeaseOwner, timingBoundary: timingBoundary
            )
            if outcome == .stoppedForDebugOverride { debugStopped = true }
            return outcome == .completed ? toolchain : nil
        } catch is CancellationError {
            return nil
        } catch let error as RunPlanResolver.ValidationError where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return nil }
            presentValidationFailure(error, details: "Preflight stopped before preparing tools or creating a project.")
        } catch let failure as PhotoInputPreflightFailure where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return nil }
            presentPhotoPreflightFailure(failure)
        } catch let failure as VideoInputPreflightFailure where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return nil }
            let p = Self.videoPreflightFailurePresentation(failure)
            runActivity = .failed(RunFailure(message: p.title, details: p.details, retry: .none, stage: nil, origin: currentRunOrigin))
            statusDetail = nil; workspaceScreen = .processing
        } catch let error as DatasetInputError where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return nil }
            let message = error.localizedDescription
            runActivity = .failed(RunFailure(message: message, details: message, retry: .none, stage: nil, origin: currentRunOrigin))
            statusDetail = nil; workspaceScreen = .processing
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
        runActivity = .preflight(step: .preparingTools, progress: nil); statusDetail = nil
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
    ) async throws -> PipelineExecutionOutcome {
        let runner = pipelineRunnerFactory(projectURL, config)
        let forwarder = EventForwarder(model: self, taskToken: taskToken)
        setRunnerExecuting(true, projectURL: projectURL, taskToken: taskToken)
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
        guard isCurrentTaskToken(taskToken) else { return .failedOutputMissing }

        #if DEBUG
        let overrides = config.developmentOverrides
        if overrides.stopAfterStage != nil || overrides.skipTraining,
           let saved = try? ProjectMetadataStore.load(from: ProjectPaths(root: projectURL).metadataURL),
           saved.state.stage != .done, saved.state.lastError == nil,
           saved.state.stage == overrides.stopAfterStage || (overrides.skipTraining && saved.state.stage == .sfmMapping) {
            return .stoppedForDebugOverride
        }
        #endif

        let installedResult: InstalledCurrentPublishedResult
        do {
            installedResult = try await installFinishedRunResult(at: projectURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            presentOutputMissingFailure(projectURL: projectURL, projectRunLeaseOwner: leaseOwner)
            await refreshPreviousResultAvailability(at: projectURL)
            return .failedOutputMissing
        }
        guard isCurrentTaskToken(taskToken) else { return .failedOutputMissing }
        if backgroundRun != nil { return .completed }
        prepareViewerTiming(for: installedResult, projectURL: projectURL, boundary: timingBoundary)
        guard isCurrentTaskToken(taskToken) else { return .failedOutputMissing }
        workspaceScreen = .viewer
        refreshProjectSummariesInBackground()
        return .completed
    }

    private func makeStageProgressHandler(taskToken: UUID?, step: PreflightStep) -> @Sendable (Double, String) -> Void {
        let lastBucket = OSAllocatedUnfairLock<(bucket: Double, sentOne: Bool)?>(initialState: nil)
        return { [weak self] fraction, message in
            guard fraction.isFinite else { return }
            let value = min(1, max(0, fraction))
            let bucket = (value * 100).rounded()
            let shouldSend = lastBucket.withLock { state -> Bool in
                if let state {
                    if value == 1 {
                        if state.sentOne { return false }
                    } else if bucket <= state.bucket {
                        return false
                    }
                }
                state = (bucket: bucket, sentOne: value == 1)
                return true
            }
            guard shouldSend else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isCurrentTaskToken(taskToken),
                      case .preflight(let currentStep, let previous) = self.runActivity,
                      currentStep == step, self.stopAction == nil else { return }
                if let previous, (value * 100).rounded() <= (previous * 100).rounded(), value != 1 { return }
                self.runActivity = .preflight(step: step, progress: value)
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
        let recovery = Self.validationRecovery(for: error)
        runActivity = .failed(RunFailure(
            message: message,
            details: details,
            retry: recovery.map(FailureRetry.recover) ?? .none,
            stage: nil,
            origin: currentRunOrigin
        ))
        statusDetail = nil; workspaceScreen = .processing
    }

    private func presentPhotoPreflightFailure(_ failure: PhotoInputPreflightFailure) {
        if case .unsupportedSpherical(let issue) = failure.issue {
            let p = Self.unsupportedSphericalMediaPresentation(issue)
            runActivity = .failed(RunFailure(message: p.title, details: p.details, retry: .none, stage: nil, origin: currentRunOrigin))
            statusDetail = nil; workspaceScreen = .processing
            return
        }
        if case .accessDenied(let relativePath) = failure.issue {
            let p = Self.accessDeniedPresentation(name: relativePath)
            runActivity = .failed(RunFailure(message: p.title, details: p.details, retry: .none, stage: nil, origin: currentRunOrigin))
            statusDetail = nil; workspaceScreen = .processing
            return
        }
        let validationError: RunPlanResolver.ValidationError? = switch failure.issue {
        case .noValidPhotos: .noValidPhotos
        case .useAllExceedsBudget(let selected, let maximum): .photoSelectionExceedsSafeLimit(selected: selected, maximum: maximum)
        default: nil
        }
        if let validationError {
            let message = validationError.localizedDescription
            let recovery = Self.validationRecovery(for: validationError)
            runActivity = .failed(RunFailure(
                message: message,
                details: "Preflight stopped before preparing tools or creating a project.",
                retry: recovery.map(FailureRetry.recover) ?? .none,
                stage: nil,
                origin: currentRunOrigin
            ))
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
            runActivity = .failed(RunFailure(
                message: message,
                details: String(describing: failure.issue),
                retry: .none,
                stage: nil,
                origin: currentRunOrigin
            ))
        }
        statusDetail = nil; workspaceScreen = .processing
    }

    private func clearStoppingPhaseAfterFailure() {
        guard case .running(var session) = activeTask, case .stopping = session.phase else { return }
        session.phase = .preflight(pendingProjectURL: nil)
        activeTask = .running(session)
    }

    @discardableResult
    private func presentRuntimeFailure(
        _ error: Error, projectURL: URL?, runnerStarted: Bool, projectRunLeaseOwner: AppProjectRunLeaseOwner?,
        createFallback: String, openFallback: String, idleStatusDetail: String? = nil
    ) -> Bool {
        let wasPreparingTools: Bool
        let wasPreflightOrIdle: Bool
        let priorStage = stage
        let priorTitle = statusTitle
        switch runActivity {
        case .preflight(.preparingTools, _):
            wasPreparingTools = true
            wasPreflightOrIdle = true
        case .preflight, .idle, .openingPreviousResult:
            wasPreparingTools = false
            wasPreflightOrIdle = true
        case .stage, .verifyingResult, .stopping, .failed:
            wasPreparingTools = false
            wasPreflightOrIdle = false
        }
        let priorDetails = errorDetails
        let stopFailureCopy = stopAction.map { stopFailurePresentation(for: $0) }
        if stopFailureCopy != nil {
            clearStoppingPhaseAfterFailure()
            abortPendingExitAfterStopFailure()
        }
        configureRuntimeRecovery(for: error)
        let fallbackMessage = if !runnerStarted && wasPreparingTools {
            toolchainPreparationFailureMessage(for: error)
        } else if projectURL == nil { createFallback } else { openFallback }
        let metadataFailure = error as? PipelineMetadataPersistenceFailure
        let failureMessage = metadataFailure?.originalProcessingFailure?.userMessage
            ?? lastError ?? stopFailureCopy?.detail ?? fallbackMessage
        let resolvedRetry: FailureRetry
        if case .failed(let existing) = runActivity {
            resolvedRetry = existing.retry
        } else {
            resolvedRetry = .resume
        }
        let resolvedStage = stage ?? priorStage

        if let metadataFailure {
            if !metadataFailure.terminalFailureWasPersisted,
               !(currentRunOrigin == .retrain && metadataFailure.operation == .runStart), let projectURL {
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
        } else if !runnerStarted, currentRunOrigin == .fresh, let projectURL,
                  !persistProjectFailureOrPresentUnsaved(
                    failureMessage, stage: nil, at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner,
                    primaryFailureDescription: String(reflecting: error)
                  ) {
            return false
        }

        let envDetails = failureTechnicalDetails(for: error)
        let existingDetails = errorDetails ?? priorDetails
        let combinedDetails = (existingDetails.map { $0.isEmpty ? envDetails : $0 + "\n\n" + envDetails }) ?? envDetails
        let titleOverride: String?
        if let stopFailureCopy {
            titleOverride = stopFailureCopy.title
            statusDetail = stopFailureCopy.detail
        } else if wasPreflightOrIdle || lastError != nil {
            titleOverride = nil
            if wasPreflightOrIdle { statusDetail = runnerStarted ? nil : idleStatusDetail }
        } else {
            titleOverride = priorTitle
        }
        runActivity = .failed(RunFailure(
            message: failureMessage,
            details: combinedDetails,
            retry: resolvedRetry,
            stage: resolvedStage,
            origin: currentRunOrigin,
            titleOverride: titleOverride
        ))
        workspaceScreen = .processing
        refreshProjectSummariesInBackground()
        return true
    }

    private func presentSavedSetupFailure(_ error: Error, at projectURL: URL, message: String) {
        let failure = stopAction == .deleteProject ? "Couldn’t move project to Trash" : message
        if stopAction != nil {
            clearStoppingPhaseAfterFailure()
            abortPendingExitAfterStopFailure()
        }
        currentProjectURL = projectURL
        currentRunOptions = requestedRunOptions
        clearPendingInputs()
        runActivity = .failed(RunFailure(
            message: failure,
            details: failureTechnicalDetails(for: error),
            retry: .resume,
            stage: nil,
            origin: currentRunOrigin
        ))
        statusDetail = (error as? ProjectRunLeaseError)?.localizedDescription
        workspaceScreen = .processing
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
        expected: ProjectReference? = nil,
        retrainProfile: DetailProfile? = nil,
        retryChange: PipelineRunner.PlanChange? = nil,
        projectRunLeaseOwner suppliedProjectRunLeaseOwner: AppProjectRunLeaseOwner? = nil,
        restartIncompatibleTraining: Bool = false,
        preferPreviousOnFailure: Bool = false
    ) async {
        var projectRunLeaseOwner = suppliedProjectRunLeaseOwner
        var debugStopped = false
        defer { projectRunLeaseOwner?.release() }
        guard isCurrentTaskToken(taskToken) else { return }
        defer { finishRun(taskToken: taskToken, projectRunLeaseOwner: projectRunLeaseOwner, debugStopped: debugStopped) }
        guard !Task.isCancelled, checkProjectLocation(expected, at: url) else { return }

        clearPendingRunProjectURL(taskToken: taskToken)
        reset(projectRunLeaseOwner: projectRunLeaseOwner)
        currentProjectURL = url
        workspaceScreen = .opening(url)
        phaseStartedAt = Date()
        runActivity = .preflight(step: .preparingProject, progress: nil)
        statusDetail = nil
        var runnerStarted = false

        do {
            // project.json can sit on a slow or cloud-backed volume; keep the first read off main
            let loader = Task.detached(priority: .userInitiated) { () throws -> (ProjectFolderID?, ProjectMetadata) in
                let folder = ProjectFolderID(at: url)
                try Task.checkCancellation()
                return (folder, try ProjectMetadataStore.load(from: ProjectPaths(root: url).metadataURL))
            }
            let (folder, loadedMetadata) = try await withTaskCancellationHandler {
                try await loader.value
            } onCancel: {
                loader.cancel()
            }
            var metadata = loadedMetadata
            try Task.checkCancellation()
            guard isCurrentTaskToken(taskToken) else { return }
            guard let folder, expected == nil || (folder == expected?.folder && metadata.id == expected?.id) else {
                throw ProjectMetadataStore.SaveError.projectChanged
            }
            let selected = ProjectReference(id: metadata.id, folder: folder)
            displayedProject = selected
            pendingProjectTitle = metadata.title
            currentRunOptions = metadata.requestedRunOptions
            currentInput = metadata.input

            let retryingRetrain: Bool
            if case .options(let options) = retryChange {
                currentRunOptions = options
                retryingRetrain = metadata.state.stage == .done
            } else {
                retryingRetrain = false
            }
            let retraining = retrainProfile != nil || retryingRetrain
            if retryingRetrain {
                try await preservePublishedResultForRetraining(at: url, under: projectRunLeaseOwner)
            }
            let resolvedResult: ResolvedPublishedResult? = (retraining || restartIncompatibleTraining)
                ? nil : try await resolvePublishedResult(at: url)
            guard isCurrentTaskToken(taskToken), !Task.isCancelled else { return }
            guard folder == ProjectFolderID(at: url) else { throw ProjectMetadataStore.SaveError.projectChanged }
            // Finder can open a bundle before the gallery has indexed it.
            if preferPreviousOnFailure, metadata.state.lastError != nil,
               let resolvedResult, case .previous = resolvedResult,
               installResolvedPublishedResult(resolvedResult, projectURL: url, latestMetadata: metadata) {
                markProjectOpened(at: url)
                workspaceScreen = .viewer
                return
            }
            if let resolvedResult, case .current = resolvedResult,
               installResolvedPublishedResult(resolvedResult, projectURL: url, latestMetadata: metadata),
               let outputURL = outputPlyURL {
                guard isCurrentTaskToken(taskToken) else { return }
                markProjectOpened(at: url)
                let installed = InstalledCurrentPublishedResult(
                    outputURL: outputURL, metadata: metadata, publishedResult: displayedPublishedResult
                )
                prepareViewerTiming(for: installed, projectURL: url, boundary: nil)
                guard isCurrentTaskToken(taskToken) else { return }
                workspaceScreen = .viewer
                refreshProjectSummariesInBackground()
                return
            }

            if projectRunLeaseOwner == nil { projectRunLeaseOwner = try acquireAppProjectRunLeaseOwner(at: url) }
            guard let projectRunLeaseOwner else { throw ProjectRunLeaseBorrowError.released }
            metadata = try projectRunLeaseOwner.withLockedProjectRootDescriptor { descriptor in
                try folder.validate(descriptor)
                let latest = try ProjectMetadataStore.load(fromProjectRootDescriptor: descriptor)
                guard latest.id == selected.id else { throw ProjectMetadataStore.SaveError.projectChanged }
                return latest
            }
            markProjectOpened(at: url)

            var change = retryChange
            if let retrainProfile {
                change = .options(retrainOptions(
                    retrainProfile, from: metadata.requestedRunOptions, input: metadata.input,
                    photoCount: metadata.photoInputReceipts?.count ?? 0
                ).options)
            }
            change?.apply(to: &metadata)
            if !retraining, !restartIncompatibleTraining,
               metadata.state.stage == .trainSplat, metadata.state.lastError != nil,
               metadata.needsTrainingMemoryApproval, let recovery = metadata.trainingMemoryRecovery {
                let tail = await Self.pipelineLogTailOffMain(projectURL: url)
                try Task.checkCancellation()
                guard isCurrentTaskToken(taskToken) else { return }
                currentRunOptions = metadata.requestedRunOptions; currentInput = metadata.input
                runActivity = .stage(.trainSplat, substep: nil, progress: nil); logLines = tail
                configureRasterMemoryRecovery(requiredBytes: recovery.requiredBytes, failedBudgetBytes: recovery.failedBudgetBytes, options: metadata.requestedRunOptions)
                await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
                guard isCurrentTaskToken(taskToken) else { return }
                workspaceScreen = .processing; refreshProjectSummariesInBackground()
                return
            }

            try Task.checkCancellation()
            let requestedOptions = metadata.requestedRunOptions
            currentRunOptions = requestedOptions; currentInput = metadata.input
            workspaceScreen = .processing; refreshProjectSummariesInBackground()

            let developmentOverrides = AppConfig.currentDevelopmentOverrides
            try RunPlanResolver.validate(requestedOptions: requestedOptions, input: metadata.input, hardware: hardwareProfile)
            let resolvedRunPlan = RunPlanResolver.resolve(
                requestedOptions: requestedOptions, input: metadata.input,
                hardware: hardwareProfile, developmentOverrides: developmentOverrides,
                trainingMemoryRetryBudgetBytes: metadata.trainingMemoryRetryBudgetBytes,
                datasetImport: RunPlanResolver.DatasetImportContext(project: metadata)
            )
            if let photos = metadata.photoInputReceipts {
                // The input lease verifies these files. Other files in the folder aren't inputs.
                try RunPlanResolver.validatePhotoSelection(validPhotoCount: photos.count, resolvedPlan: resolvedRunPlan, input: metadata.input)
            }
            guard isCurrentTaskToken(taskToken) else { return }
            let capabilityRequest = try resolvedRunPlan.toolchainCapabilityRequest()
            let previousLines = await Self.pipelineLogTailOffMain(projectURL: url)
            try Task.checkCancellation()
            guard isCurrentTaskToken(taskToken) else { return }
            var resumedLog: [String] = []
            if !previousLines.isEmpty {
                resumedLog.reserveCapacity(previousLines.count + 3)
                resumedLog.append("========== PREVIOUS LOG (from Logs/pipeline.log) ==========")
                resumedLog += previousLines.map { "[previous] \($0)" }
            }
            resumedLog.append("========== NEW LOG START (current run) ==========")
            resumedLog.append("Resumed project")
            // one console publish instead of one per line
            logLines = resumedLog
            errorLogLines = resumedLog.filter { isTracebackLine($0) }

            let idleSleepAssertion = powerAssertion.beginPreventingIdleSleep(reason: "EasySplat is preparing and resuming a project")
            defer { idleSleepAssertion.release() }

            guard let toolchain = try await resolveToolchain(request: capabilityRequest, taskToken: taskToken) else { return }
            let stageToResume = RunPlanResolver.safeResumeStage(
                retraining ? .sfmMapping : resumeStage(from: metadata),
                input: metadata.input, previousPlan: metadata.resolvedRunPlan, currentPlan: resolvedRunPlan
            )
            var config = pipelineConfig(
                toolchain: toolchain, resolvedRunPlan: resolvedRunPlan, developmentOverrides: developmentOverrides,
                runIntent: retraining ? .retrain : .resume,
                restartIncompatibleTraining: restartIncompatibleTraining, projectRunLeaseOwner: projectRunLeaseOwner
            )
            config.planChange = change
            runnerStarted = true
            // Reused stages predate this session. Their recorded durations cover the full run.
            let outcome = try await executePipelineAndInstall(
                projectURL: url, config: config, resumeFrom: stageToResume,
                initialPublicationBinding: nil, taskToken: taskToken,
                leaseOwner: projectRunLeaseOwner, timingBoundary: nil
            )
            if outcome == .stoppedForDebugOverride { debugStopped = true }
        } catch is CancellationError {
            return
        } catch ProjectMetadataStore.SaveError.projectChanged where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return }
            clearWorkspacePresentation()
            launchRouteState = .decided
            workspaceScreen = .gallery
            presentChangedProject()
        } catch let error as RunPlanResolver.ValidationError where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return }
            presentValidationFailure(error, details: "Resume preflight stopped before preparing tools or changing project files.")
            statusDetail = "The saved project and its checkpoint are unchanged."
            await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
            guard isCurrentTaskToken(taskToken) else { return }
            workspaceScreen = .processing; refreshProjectSummariesInBackground()
        } catch let error as ProjectRunLeaseError where !runnerStarted {
            guard isCurrentTaskToken(taskToken) else { return }
            presentProjectMutationFailure(error, fallbackTitle: "Couldn’t resume this project", details: String(reflecting: error))
            await refreshPreviousResultAvailability(at: url, expectedTaskToken: taskToken)
            guard isCurrentTaskToken(taskToken) else { return }
            workspaceScreen = .processing; refreshProjectSummariesInBackground()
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
            withRunWorkspace { workspaceScreen = .processing; refreshProjectSummariesInBackground() }
        }
    }

    // nonisolated async, so the read and sanitize run on the cooperative pool
    private nonisolated static func pipelineLogTailOffMain(projectURL: URL) async -> [String] {
        loadPipelineLogTail(projectURL: projectURL)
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
        discardFinishedBackgroundRun()
        if notesSaved {
            settleSavedNotesState()
            actionFailure = nil
        }
    }

    func resetRunState() {
        runActivity = .idle(title: "Ready")
        runClocks = RunClocks()
        trainingTimeEstimate.reset(); lastPipelineEventAt = nil
        logLines = []; errorLogLines = []
        lastProgressLogAt = .distantPast; lastProgressLogStage = nil
        lastTrainingImagesBucket = -1; lastTrainingSparseBucket = -1; lastTrainingStepsBucket = -1
        lastStageLogAt = .distantPast; lastStageLogMessage = ""; lastStageLogStage = nil
        lastToolchainMilestoneMessage = ""; toolchainDownloadBucketByLabel = [:]
        clearTrainingPreview(); runPhotosFolderName = nil
    }

    func clearWorkspacePresentation() {
        cancelProjectViewing()
        currentStageTimings = []; currentCreateToViewerReadySeconds = nil
        currentRunOptions = nil; currentInput = nil; currentProjectNotes = ""
        clearResolvedPublishedResult()
        currentProjectURL = nil; pendingProjectTitle = nil
        cancelSharing()
    }

    func installFinishedRunResult(at projectURL: URL) async throws -> InstalledCurrentPublishedResult {
        let started = Date()
        runActivity = .verifyingResult(previousStage: stage, previousTitle: statusTitle)
        lastPipelineEventAt = started
        let installed = try await resolveAndInstallCurrentPublishedResult(at: projectURL)
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        appendLogLine("[Finishing] Result verified in \(seconds) s")
        return installed
    }

    func finishRun(taskToken: UUID?, projectRunLeaseOwner: AppProjectRunLeaseOwner?, debugStopped: Bool = false) {
        switch activeTask {
        case .idle, .failedBackgroundRun:
            return
        case .openingPreviousResult(let token, _, _):
            guard token == taskToken else { return }
            activeTask = .idle
            return
        case .running(let session):
            guard session.token == taskToken else { return }
            let projectURL = runWorkspaceProjectURL
            if case .stopping(let action, let fromBackground, let wasOpening) = session.phase {
                let runProject = fromBackground ? backgroundRun?.presentation.displayedProject : displayedProject
                activeTask = .idle
                onRunLifecycleEvent?(.ended(outcome: .stopped, projectURL: projectURL))
                completeStop(
                    action: action,
                    wasOpening: wasOpening,
                    ranInBackground: fromBackground,
                    projectURL: projectURL,
                    runProject: runProject,
                    projectRunLeaseOwner: projectRunLeaseOwner
                )
                return
            }
            if debugStopped {
                let fromBackground: Bool
                if case .background = session.placement { fromBackground = true } else { fromBackground = false }
                activeTask = .idle
                onRunLifecycleEvent?(.ended(outcome: .stopped, projectURL: projectURL))
                completeDebugStop(ranInBackground: fromBackground, projectURL: projectURL, projectRunLeaseOwner: projectRunLeaseOwner)
                return
            }
            let outcome: RunStatusPresenter.RunOutcome
            if let lastError, !lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                outcome = .failed
            } else if stage == .done {
                outcome = .finished
            } else {
                outcome = .stopped
            }
            if case .background(let presentation) = session.placement {
                if lastError == nil {
                    activeTask = .idle
                    resetRunState()
                } else {
                    activeTask = .failedBackgroundRun(presentation)
                }
            } else {
                activeTask = .idle
            }
            onRunLifecycleEvent?(.ended(outcome: outcome, projectURL: projectURL))
            if currentProjectURL == nil, let lastError, errorLogLines.isEmpty {
                appendLogLine("[err] \(lastError)", isError: true)
                if let errorDetails, errorDetails != lastError {
                    appendLogLine(errorDetails, isError: true)
                }
            }
            refreshProjectSummariesInBackground()
        }
    }

    func presentOutputMissingFailure(projectURL: URL, projectRunLeaseOwner: AppProjectRunLeaseOwner? = nil) {
        withRunWorkspace {
            let message = "Processing failed. Expected outputs were missing."
            let details = "The run finished, but EasySplat could not find a valid output PLY file."
            runActivity = .failed(RunFailure(message: message, details: details, retry: .resume, stage: nil, origin: currentRunOrigin))
            statusDetail = nil
            clearResolvedPublishedResult()
            currentRunOptions = nil; currentInput = nil
            guard persistProjectFailureOrPresentUnsaved(
                message, stage: nil, at: projectURL, projectRunLeaseOwner: projectRunLeaseOwner,
                primaryFailureDescription: details
            ) else { return }
            appendLogLine("[err] \(message)", isError: true)
            workspaceScreen = .processing; refreshProjectSummariesInBackground()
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
        clearStoppingPhaseAfterFailure()
        abortPendingExitAfterStopFailure()
        runActivity = .failed(RunFailure(
            message: message,
            details: details.joined(separator: "\n"),
            retry: .resume,
            stage: nil,
            origin: currentRunOrigin
        ))
        statusDetail = nil; workspaceScreen = .processing
    }

    func acquireAppProjectRunLeaseOwner(at projectURL: URL) throws -> AppProjectRunLeaseOwner {
        try AppProjectRunLeaseOwner(projectURL: projectURL, acquire: projectRunLeaseOwnerAcquirer)
    }

    func validateProject(_ expected: ProjectReference?, under owner: AppProjectRunLeaseOwner) throws {
        try owner.withLockedProjectRootDescriptor { descriptor in
            guard let expected else { return }
            try expected.folder.validate(descriptor)
            guard try projectMetadataDescriptorLoader(descriptor).id == expected.id else {
                throw ProjectMetadataStore.SaveError.projectChanged
            }
        }
    }

    @discardableResult
    func updateProjectMetadata(
        at projectURL: URL, expected: ProjectReference? = nil, leaseOwner suppliedLeaseOwner: AppProjectRunLeaseOwner? = nil,
        mutation: @escaping ProjectMetadataMutation
    ) throws -> ProjectMetadata {
        let acquiredLeaseOwner = suppliedLeaseOwner == nil ? try acquireAppProjectRunLeaseOwner(at: projectURL) : nil
        defer { acquiredLeaseOwner?.release() }
        guard let leaseOwner = suppliedLeaseOwner ?? acquiredLeaseOwner else { throw ProjectRunLeaseBorrowError.released }
        let project = expected ?? (ProjectSummary.hasSameLocation(currentProjectURL, projectURL) ? displayedProject : nil)
        return try leaseOwner.withLockedProjectRootDescriptor { descriptor in
            try project?.folder.validate(descriptor)
            return try projectMetadataUpdater(descriptor) { metadata in
                if let project, metadata.id != project.id { throw ProjectMetadataStore.SaveError.projectChanged }
                try mutation(&metadata)
            }
        }
    }

    func presentProjectMutationFailure(_ error: Error?, fallbackTitle: String, details: String? = nil) {
        let title: String
        let detail: String
        if let leaseError = error as? ProjectRunLeaseError {
            title = leaseError.localizedDescription
            detail = "The project was not changed. Try again when processing finishes."
        } else {
            title = fallbackTitle
            detail = "The project was not changed. Check folder permissions and try again."
        }
        runActivity = .failed(RunFailure(message: title, details: details, retry: .resume, stage: nil, origin: currentRunOrigin))
        statusDetail = detail
        if viewState == .viewer { actionFailure = ActionFailurePresentation(title: title, message: detail) }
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
        // on Low Power or when the Mac is hot the trainer skips writing previews for the whole run
        let previewPolicy: PipelineRunner.TrainingPreviewPolicy = SystemConditions.isConstrainedNow ? .disabled : .enabled
        let config = PipelineRunner.PipelineConfig(
            toolchain: toolchain, developmentOverrides: developmentOverrides, hardwareProfile: hardwareProfile,
            resolvedRunPlan: resolvedRunPlan, prePipelineDurationSeconds: prePipelineDurationSeconds, prePipelineStartedAt: prePipelineStartedAt,
            trainingPreviewPolicy: previewPolicy, runIntent: runIntent, restartIncompatibleTraining: restartIncompatibleTraining
        )
        return projectRunLeaseOwner?.borrowingLease(in: config) ?? config
    }

    private func completeStop(
        action: StopAction,
        wasOpening: Bool,
        ranInBackground: Bool,
        projectURL: URL?,
        runProject: ProjectReference?,
        projectRunLeaseOwner: AppProjectRunLeaseOwner?
    ) {
        let retainedFailure = actionFailure
        defer { if actionFailure == nil { actionFailure = retainedFailure } }
        if wasOpening {
            refreshProjectSummariesInBackground(); finalizeExitIfNeeded()
            return
        }
        if ranInBackground { resetRunState() }
        if action == .deleteProject, let projectURL {
            switch requestProjectTrashMove(at: projectURL, expected: runProject, projectRunLeaseOwner: projectRunLeaseOwner) {
            case .completed: finalizeExitIfNeeded()
            case .scheduled: break
            case .failed: abortPendingExitAfterStopFailure()
            }
            return
        }
        if !ranInBackground { reset(projectRunLeaseOwner: projectRunLeaseOwner); workspaceScreen = .capture }
        refreshProjectSummariesInBackground()
        if !ranInBackground, action == .keepProject, let projectURL, exitIntent == .none {
            gallerySelection = ProjectListPresentation.selectionID(for: projectURL)
            launchRouteState = .decided; workspaceScreen = .gallery
        }
        finalizeExitIfNeeded()
    }

    private func completeDebugStop(ranInBackground: Bool, projectURL: URL?, projectRunLeaseOwner: AppProjectRunLeaseOwner?) {
        let retainedFailure = actionFailure
        defer { if actionFailure == nil { actionFailure = retainedFailure } }
        if ranInBackground {
            resetRunState()
        } else {
            reset(projectRunLeaseOwner: projectRunLeaseOwner)
            workspaceScreen = .capture
        }
        refreshProjectSummariesInBackground()
        if !ranInBackground, let projectURL, exitIntent == .none {
            gallerySelection = ProjectListPresentation.selectionID(for: projectURL)
            launchRouteState = .decided; workspaceScreen = .gallery
        }
        finalizeExitIfNeeded()
    }
}

// batch event bursts from msplat so the UI stays responsive. progress for one stage collapses
// to its latest value and drains at most every flushInterval; stage edges and failure go next turn
private final class EventForwarder: @unchecked Sendable {
    static let flushInterval: TimeInterval = 0.1
    static let constrainedFlushInterval: TimeInterval = 0.5
    static let hiddenFlushInterval: TimeInterval = 1.0

    static let maximumBufferedNonErrorStageLogs = 256

    private enum DrainSchedule {
        case idle
        case delayed
        case urgent
    }

    private weak var model: AppModel?
    private let taskToken: UUID?
    private let lock = NSLock()
    private var pending: [PipelineEvent] = []
    private var progressSlot: Int?
    private var telemetrySlot: Int?
    private var nonErrorStageLogCount = 0
    private var drainSchedule: DrainSchedule = .idle
    private var drainGeneration: UInt64 = 0
    private var lastFlush = ContinuousClock.now

    init(model: AppModel, taskToken: UUID?) { self.model = model; self.taskToken = taskToken }

    func handle(_ event: PipelineEvent) {
        let isUrgent: Bool
        switch event {
        case .stageStarted, .stageFinished, .pipelineFailed: isUrgent = true
        default: isUrgent = false
        }
        lock.lock()
        switch event {
        case .stageProgress(let stage, _, _):
            if let slot = progressSlot, case .stageProgress(let slotStage, _, _) = pending[slot], slotStage == stage {
                pending[slot] = event
            } else {
                progressSlot = pending.count
                pending.append(event)
            }
        case .trainingTelemetry:
            if let slot = telemetrySlot, case .trainingTelemetry = pending[slot] {
                pending[slot] = event
            } else {
                telemetrySlot = pending.count
                pending.append(event)
            }
        case .stageLog(_, let line, let isError):
            if Self.isPreservedStageLog(line, isError: isError) {
                pending.append(event)
            } else {
                if nonErrorStageLogCount >= Self.maximumBufferedNonErrorStageLogs {
                    dropOldestNonErrorStageLogs(count: Self.maximumBufferedNonErrorStageLogs / 2)
                }
                pending.append(event)
                nonErrorStageLogCount += 1
            }
        default:
            if isUrgent {
                progressSlot = nil
                telemetrySlot = nil
            }
            pending.append(event)
        }
        let scheduleUrgent: Bool
        let scheduleDelayed: Bool
        switch (isUrgent, drainSchedule) {
        case (true, .idle), (true, .delayed):
            drainSchedule = .urgent
            scheduleUrgent = true
            scheduleDelayed = false
        case (false, .idle):
            drainSchedule = .delayed
            scheduleUrgent = false
            scheduleDelayed = true
        case (true, .urgent), (false, .delayed), (false, .urgent):
            scheduleUrgent = false
            scheduleDelayed = false
        }
        let generation = drainGeneration
        let sinceLastFlush = ContinuousClock.now - lastFlush
        lock.unlock()

        if scheduleUrgent {
            Task { @MainActor in self.flush() }
        } else if scheduleDelayed {
            Task { @MainActor in
                let delay = Self.currentInterval() - sinceLastFlush / .seconds(1)
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                self.flush(generation: generation)
            }
        }
    }

    @MainActor
    private static func currentInterval() -> TimeInterval {
        let conditions = SystemConditions.shared
        guard conditions.isMainWindowVisible else { return hiddenFlushInterval }
        return conditions.isConstrained ? constrainedFlushInterval : flushInterval
    }

    @MainActor
    func flush() {
        deliver(takePendingBatch(generation: nil))
    }

    @MainActor
    private func flush(generation: UInt64) {
        deliver(takePendingBatch(generation: generation))
    }

    @MainActor
    private func deliver(_ batch: [PipelineEvent]) {
        for event in batch {
            guard let model, model.isCurrentTaskToken(taskToken) else { return }
            model.handle(event: event)
        }
    }

    private static func isPreservedStageLog(_ line: String, isError: Bool) -> Bool {
        if isError { return true }
        let trimmed = line.drop(while: { $0.isWhitespace || $0.isNewline })
        if trimmed.range(of: "traceback (most recent call last):", options: [.caseInsensitive, .anchored]) != nil
            || trimmed.range(of: "during handling of the above exception", options: [.caseInsensitive, .anchored]) != nil {
            return true
        }
        return (trimmed.hasPrefix("File \"") || line.hasPrefix("  File \"")) && line.contains(", line ")
    }

    private func dropOldestNonErrorStageLogs(count: Int) {
        var remaining = count
        var rebuilt: [PipelineEvent] = []
        rebuilt.reserveCapacity(pending.count - min(count, nonErrorStageLogCount))
        var nextProgressSlot: Int?
        var nextTelemetrySlot: Int?
        for (index, event) in pending.enumerated() {
            if remaining > 0,
               case .stageLog(_, let line, let isError) = event,
               !Self.isPreservedStageLog(line, isError: isError) {
                remaining -= 1
                nonErrorStageLogCount -= 1
                continue
            }
            if index == progressSlot { nextProgressSlot = rebuilt.count }
            if index == telemetrySlot { nextTelemetrySlot = rebuilt.count }
            rebuilt.append(event)
        }
        pending = rebuilt
        progressSlot = nextProgressSlot
        telemetrySlot = nextTelemetrySlot
    }

    // a delayed drain overtaken by an urgent one finds a newer generation and leaves the queue alone
    private func takePendingBatch(generation: UInt64?) -> [PipelineEvent] {
        lock.lock()
        defer { lock.unlock() }
        if let generation, generation != drainGeneration { return [] }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        progressSlot = nil
        telemetrySlot = nil
        nonErrorStageLogCount = 0
        drainSchedule = .idle
        drainGeneration &+= 1
        lastFlush = .now
        return batch
    }
}

private final class ProgressForwarder: @unchecked Sendable {
    private weak var model: AppModel?
    private let taskToken: UUID?
    private let lastBucket = OSAllocatedUnfairLock<(bucket: Double, sentOne: Bool)?>(initialState: nil)

    init(model: AppModel, taskToken: UUID?) { self.model = model; self.taskToken = taskToken }

    func update(fraction: Double, message: String) {
        guard fraction.isFinite else { return }
        if fraction >= 0 {
            let value = min(1, max(0, fraction))
            let bucket = (value * 100).rounded()
            let shouldSend = lastBucket.withLock { state -> Bool in
                if let state {
                    if value == 1 {
                        if state.sentOne { return false }
                    } else if bucket <= state.bucket {
                        return false
                    }
                }
                state = (bucket: bucket, sentOne: value == 1)
                return true
            }
            guard shouldSend else { return }
        }
        Task { @MainActor in
            guard let model, model.isCurrentTaskToken(taskToken),
                  case .preflight(.preparingTools, let currentProgress) = model.runActivity,
                  model.stopAction == nil, currentProgress.map({ fraction >= $0 }) ?? true else { return }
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
