import EasySplatCore
import Foundation

struct InstalledCurrentPublishedResult {
    let outputURL: URL
    let metadata: ProjectMetadata
    let publishedResult: ValidatedPublishedResult?
}

extension AppModel {
    @discardableResult
    func viewPreviousResult(at projectURL: URL) -> Bool {
        guard !hasActiveWork else { return false }
        let failedRetrain = currentRunOrigin == .retrain && viewState == .processing
            && hasValidatedPreviousResult && ProjectSummary.hasSameLocation(currentProjectURL, projectURL)
        let timingTask = cancelResultViewerTiming()
        let token = beginPreviousResultOpenTask(projectURL: projectURL)
        let task = Task { [self] in
            if let timingTask { await timingTask.value }
            guard !Task.isCancelled, isCurrentTaskToken(token) else {
                if isCurrentTaskToken(token) { finishRun(taskToken: token, projectRunLeaseOwner: nil) }
                return
            }
            guard flushPendingNotesSave() else {
                finishRun(taskToken: token, projectRunLeaseOwner: nil)
                return
            }
            await openPreviousResultTask(at: projectURL, taskToken: token, allowCurrent: failedRetrain)
        }
        attachCurrentTask(task, token: token)
        return true
    }

    private func openPreviousResultTask(at projectURL: URL, taskToken: UUID, allowCurrent: Bool) async {
        defer { finishRun(taskToken: taskToken, projectRunLeaseOwner: nil) }
        guard !Task.isCancelled, isCurrentTaskToken(taskToken) else { return }
        let trainerChanged = viewState == .processing && validationRecovery == .restartIncompatibleTraining
            && ProjectSummary.hasSameLocation(currentProjectURL, projectURL)
        reset()
        currentProjectURL = projectURL
        workspaceScreen = .opening(projectURL)
        runActivity = .openingPreviousResult
        runClocks.statusDetail = nil

        do {
            let resolved = try await resolvePublishedResult(at: projectURL)
            guard isCurrentTaskToken(taskToken) else { return }
            // A retrain that failed before saving its plan left the last result current.
            if case .current = resolved, !allowCurrent { throw PreviousResultOpenError.unavailable }
            let metadata = try ProjectMetadataStore.load(from: ProjectPaths(root: projectURL).metadataURL)
            guard installResolvedPublishedResult(
                resolved,
                projectURL: projectURL,
                latestMetadata: metadata,
                previousOutcomeOverride: trainerChanged ? .trainerChanged : nil
            ) else {
                throw PreviousResultOpenError.unavailable
            }
            markProjectOpened(at: projectURL)
            guard isCurrentTaskToken(taskToken) else { return }
            workspaceScreen = .viewer
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentTaskToken(taskToken) else { return }
            clearResolvedPublishedResult()
            currentProjectURL = nil
            workspaceScreen = .capture
            actionFailure = ActionFailurePresentation(
                title: "Previous splat unavailable",
                message: "EasySplat couldn’t verify the previous result. Run the project again."
            )
        }
    }

    func resolvePublishedResult(at projectURL: URL) async throws -> ResolvedPublishedResult {
        let resolver = publishedResultResolver
        let worker = Task.detached(priority: .userInitiated) {
            try? PublishedResultPairStore.recoverInterruptedPublication(at: projectURL)
            try Task.checkCancellation()
            return try resolver(projectURL)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
        }
    }

    func preservePublishedResultForRetraining(at projectURL: URL, under owner: AppProjectRunLeaseOwner?) async throws {
        let preserver = publishedResultPreserver
        let previous = isShowingPreviousResult
        let publication = displayedPublicationID
        let stored = stageSplatSource(forProjectAt: projectURL)?.configuration.openingCamera
        let worker = Task.detached(priority: .userInitiated) { () -> (UUID, ViewerPreferences.RetainedCapture)? in
            let result = try preserver(projectURL)
            if let publication, publication != result.receipt.publicationID {
                throw ProjectMetadataStore.SaveError.projectChanged
            }
            guard !previous else { return nil }
            let capture = StageProjectData.loadOpening(projectURL: projectURL)
            let up = capture.map { ViewerSceneLevel.up(cameras: $0.cameras, canonicalUp: $0.canonicalUp) }
            let camera = (capture ?? ViewerCaptureOpening()).opening(stored: stored)
            return (result.receipt.projectID, ViewerPreferences.RetainedCapture(
                geometryDigest: result.receipt.lineage.trainingGeometryDigest,
                opening: camera?.storedView, up: up,
                crop: capture?.focus?.derivedBounds?.region,
                carriesWholeScene: capture?.focus?.carriesWholeScene
            ))
        }
        let retained = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        guard let (projectID, capture) = retained else { return }
        try updateProjectMetadata(at: projectURL, leaseOwner: owner) { metadata in
            guard metadata.id == projectID else { throw ProjectMetadataStore.SaveError.projectChanged }
            guard metadata.state.stage == .done else { return }
            metadata.viewerPreferences.retainedCapture = capture
        }
    }

    func resolveAndInstallCurrentPublishedResult(at projectURL: URL) async throws -> InstalledCurrentPublishedResult {
        let result = try await resolvePublishedResult(at: projectURL)
        guard case .current = result else { throw CurrentPublishedResultInstallError.unavailable }
        let metadata = try ProjectMetadataStore.load(from: ProjectPaths(root: projectURL).metadataURL)
        let installedOutputURL: URL? = withRunWorkspace {
            installResolvedPublishedResult(result, projectURL: projectURL, latestMetadata: metadata) ? outputPlyURL : nil
        }
        guard let outputURL = installedOutputURL else { throw CurrentPublishedResultInstallError.unavailable }
        let publishedResult: ValidatedPublishedResult? = switch result {
        case .current(.receiptBound(let current)): current.publishedResult
        case .current(.legacy), .previous, .unavailable: nil
        }
        return InstalledCurrentPublishedResult(outputURL: outputURL, metadata: metadata, publishedResult: publishedResult)
    }

    func prepareViewerTiming(
        for installed: InstalledCurrentPublishedResult,
        projectURL: URL,
        boundary: RunTimingBoundary?
    ) {
        guard let publishedResult = installed.publishedResult,
              let generation = publishedResult.generation else {
            cancelResultViewerTiming()
            return
        }
        let publicationID = publishedResult.receipt.publicationID
        if let elapsedSeconds = publishedResult.receipt.presentation.createToViewerReadySeconds {
            if installed.metadata.createToViewerReadySeconds != elapsedSeconds {
                prepareResultViewerTimingMetadataHealing(
                    projectID: installed.metadata.id,
                    projectURL: projectURL,
                    outputURL: installed.outputURL,
                    expectedPublicationID: publicationID,
                    expectedGeneration: generation,
                    elapsedSeconds: elapsedSeconds
                )
            } else {
                cancelResultViewerTiming()
            }
        } else if let boundary {
            prepareResultViewerTiming(
                projectID: installed.metadata.id,
                projectURL: projectURL,
                outputURL: installed.outputURL,
                expectedPublicationID: publicationID,
                expectedGeneration: generation,
                boundary: boundary
            )
        } else {
            cancelResultViewerTiming()
        }
    }

    @discardableResult
    func installResolvedPublishedResult(
        _ result: ResolvedPublishedResult,
        projectURL: URL,
        latestMetadata: ProjectMetadata,
        previousOutcomeOverride: PreviousResultAttemptOutcome? = nil
    ) -> Bool {
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL) else { return false }
        let outputURL: URL
        let liveProject: PublishedResultLiveProject
        let presentation: PublishedResultPresentation?
        let snapshot: ProjectArtifactSnapshot?
        let evidence: ValidatedPlyArtifactEvidence?
        let isPrevious: Bool

        switch result {
        case .current(.receiptBound(let current)):
            outputURL = current.publishedResult.outputURL
            liveProject = current.liveProject
            presentation = current.presentation
            snapshot = current.snapshot
            evidence = current.publishedResult.outputEvidence
            isPrevious = false
        case .current(.legacy(let legacy)):
            outputURL = legacy.outputURL
            liveProject = legacy.liveProject
            presentation = nil
            snapshot = legacy.snapshot
            evidence = nil
            isPrevious = false
        case .previous(let previous):
            outputURL = previous.publishedResult.outputURL
            liveProject = previous.liveProject
            presentation = previous.presentation
            snapshot = nil
            evidence = previous.publishedResult.outputEvidence
            isPrevious = true
        case .unavailable:
            return false
        }

        let paths = ProjectPaths(root: projectURL)
        guard liveProject.projectID == latestMetadata.id,
              let folder = ProjectFolderID(at: projectURL), let stamp = SplatFileStamp(fileAt: outputURL),
              ProjectSummary.hasSameLocation(outputURL, paths.outputSplatURL) else { return false }
        let outputInfo: OutputPlyInfo?
        if let evidence, evidence.byteCount <= UInt64(Int64.max) {
            outputInfo = OutputPlyInfo(vertexCount: evidence.vertexCount, sizeBytes: Int64(evidence.byteCount))
        } else {
            outputInfo = OutputPlyInfo.load(from: paths.outputSplatURL)
        }
        displayedProject = ProjectReference(id: liveProject.projectID, folder: folder, output: stamp)
        if isPrevious {
            let outcome = previousOutcomeOverride ?? (latestMetadata.state.lastError == nil ? .interrupted : .failed)
            displayedResult = .previous(resolved: result, outputURL: paths.outputSplatURL, outputInfo: outputInfo, outcome: outcome)
        } else {
            displayedResult = .current(resolved: result, outputURL: paths.outputSplatURL, outputInfo: outputInfo)
        }
        previousResultFallbackAvailable = false
        pendingProjectTitle = latestMetadata.title
        currentRunOptions = presentation?.requestedRunOptions ?? snapshot?.metadata.requestedRunOptions
        currentInput = latestMetadata.input
        currentStageTimings = presentation?.stageTimings ?? snapshot?.metadata.stageTimings ?? []
        currentCreateToViewerReadySeconds = presentation?.createToViewerReadySeconds
            ?? snapshot?.metadata.createToViewerReadySeconds
        currentProjectNotes = liveProject.notes ?? ""
        currentViewerPreferences = liveProject.viewerPreferences
        if !isPrevious { scheduleProjectPoster(for: projectURL) }
        return true
    }

    func clearResolvedPublishedResult() {
        displayedProject = nil
        displayedResult = nil
        previousResultFallbackAvailable = false
        currentViewerPreferences = ViewerPreferences()
    }

    func refreshPreviousResultAvailability(at projectURL: URL, expectedTaskToken: UUID? = nil) async {
        if let expectedTaskToken, !isCurrentTaskToken(expectedTaskToken) { return }
        let result: ResolvedPublishedResult
        do {
            result = try await resolvePublishedResult(at: projectURL)
        } catch {
            if let expectedTaskToken, !isCurrentTaskToken(expectedTaskToken) { return }
            withWorkspace(of: projectURL) {
                guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL) else { return }
                previousResultFallbackAvailable = false
            }
            return
        }
        if let expectedTaskToken, !isCurrentTaskToken(expectedTaskToken) { return }
        withWorkspace(of: projectURL) {
            guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL) else { return }
            switch result {
            case .previous:
                previousResultFallbackAvailable = true
            case .current:
                // Setup failed before the new plan was saved. A normal resume
                // would just reopen the result that the other button shows.
                previousResultFallbackAvailable = currentRunOrigin == .retrain
                if previousResultFallbackAvailable,
                   case .failed(var failure) = runActivity,
                   case .resume = failure.retry,
                   currentRunOptions != nil {
                    failure.retry = .recover(.retryRetrain)
                    runActivity = .failed(failure)
                }
            case .unavailable:
                previousResultFallbackAvailable = false
            }
        }
    }
}

private enum PreviousResultOpenError: Error { case unavailable }
private enum CurrentPublishedResultInstallError: Error { case unavailable }
