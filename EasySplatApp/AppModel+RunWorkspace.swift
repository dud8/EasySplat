import EasySplatCore
import Foundation

struct WorkspacePresentation {
    var viewState: AppModel.ViewState
    var currentProjectURL: URL?
    var outputPlyURL: URL?
    var currentOutputPlyInfo: OutputPlyInfo?
    var currentStageTimings: [StageTimingRecord]
    var currentCreateToViewerReadySeconds: TimeInterval?
    var currentRunOptions: RequestedRunOptions?
    var currentInput: InputSpec?
    var currentProjectNotes: String
    var currentViewerPreferences: ViewerPreferences
    var resolvedPublishedResult: ResolvedPublishedResult?
    var hasValidatedPreviousResult: Bool
    var previousResultAttemptOutcome: PreviousResultAttemptOutcome?
    var notesSaveState: AppModel.NotesSaveState
}

struct BackgroundRunWorkspace {
    var presentation: WorkspacePresentation
    var projectURL: URL? { presentation.currentProjectURL }
}

extension AppModel {
    nonisolated static let runInProgressRefusal = "Available after the current splat finishes."
    nonisolated static let runningProjectRefusal = "Stop this splat to change it."
    nonisolated static let runningElsewhereRefusal = "This project is running in another copy of EasySplat."

    var activeRunProjectURL: URL? { isRunActive ? runWorkspaceProjectURL : nil }

    var runWorkspaceProjectURL: URL? {
        backgroundRun?.projectURL ?? pendingRunProjectURL ?? currentProjectURL
    }

    var backgroundRunProjectURL: URL? { backgroundRun?.projectURL }
    var isRunInBackground: Bool { backgroundRun != nil }
    var isViewingActiveRun: Bool { isRunActive && backgroundRun == nil }

    func isActiveRunProject(_ projectURL: URL) -> Bool {
        ProjectSummary.hasSameLocation(activeRunProjectURL, projectURL)
    }

    var canLeaveActiveRun: Bool {
        isRunActive
            && backgroundRun == nil
            && isRunBackgroundable
            && stopAction == nil
            && currentProjectURL != nil
            && viewState == .processing
            && deferredProjectMutationTask == nil
    }

    var isNavigationLocked: Bool {
        guard hasActiveWork else { return false }
        if deferredProjectMutationTask != nil { return true }
        return backgroundRun == nil && !canLeaveActiveRun
    }

    var canStartRun: Bool { !hasActiveWork }
    var runStartRefusal: String? { canStartRun ? nil : Self.runInProgressRefusal }

    func projectMutationRefusal(for projectURL: URL) -> String? {
        if isActiveRunProject(projectURL) { return Self.runningProjectRefusal }
        if projectSummaries.contains(where: { $0.isRunningElsewhere && ProjectSummary.hasSameLocation(projectURL, $0.url) }) {
            return Self.runningElsewhereRefusal
        }
        return isNavigationLocked ? Self.runInProgressRefusal : nil
    }

    func beginRunTask(origin: RunOrigin, opening projectURL: URL? = nil) -> UUID {
        discardFinishedBackgroundRun()
        let token = UUID()
        currentTaskToken = token
        currentRunOrigin = origin
        pendingRunProjectURL = projectURL
        isRunActive = true
        return token
    }

    func discardFinishedBackgroundRun() {
        guard backgroundRun != nil, !isRunActive else { return }
        backgroundRun = nil
        resetRunState()
    }

    func setRunnerExecuting(_ isExecuting: Bool, taskToken: UUID?) {
        guard isCurrentTaskToken(taskToken) else { return }
        isRunBackgroundable = isExecuting
    }

    @discardableResult
    func showActiveRun() -> Bool {
        guard backgroundRun != nil else {
            guard isViewingActiveRun else { return false }
            presentStage()
            return true
        }
        guard flushPendingNotesSave() else { return false }
        cancelProjectViewing()
        cancelResultViewerTiming()
        clearWorkspacePresentation()
        notesSaveState = .idle
        restoreBackgroundRun()
        presentStage()
        return true
    }

    @discardableResult
    func viewProjectDuringRun(at projectURL: URL) -> Bool {
        guard isRunActive, !isNavigationLocked, !isActiveRunProject(projectURL) else { return false }
        guard flushPendingNotesSave() else { return false }
        leaveActiveRunWorkspace()
        let token = UUID()
        projectViewingToken = token
        currentProjectURL = projectURL
        viewState = .opening
        projectViewingTask = Task { [weak self] in
            await self?.openProjectForViewing(at: projectURL, token: token)
        }
        return true
    }

    func leaveActiveRunWorkspace() {
        if backgroundRun == nil {
            backgroundRun = BackgroundRunWorkspace(presentation: captureWorkspacePresentation())
        }
        cancelResultViewerTiming()
        clearWorkspacePresentation()
        notesSaveState = .idle
    }

    func restoreBackgroundRun() {
        guard let background = backgroundRun else { return }
        backgroundRun = nil
        applyWorkspacePresentation(background.presentation)
        if isTrainingPreviewAvailable { acceptTrainingPreviewUnderCurrentMemoryPressure() }
    }

    func cancelProjectViewing() {
        projectViewingTask?.cancel()
        projectViewingTask = nil
        projectViewingToken = nil
    }

    private func openProjectForViewing(at projectURL: URL, token: UUID) async {
        defer {
            if projectViewingToken == token {
                projectViewingTask = nil
                projectViewingToken = nil
            }
        }
        do {
            let resolved = try await resolvePublishedResult(at: projectURL)
            guard isCurrentProjectViewing(token, projectURL) else { return }
            switch resolved {
            case .current, .previous: break
            case .unavailable: throw ProjectViewingError.unavailable
            }
            let metadata = try ProjectMetadataStore.load(from: ProjectPaths(root: projectURL).metadataURL)
            guard installResolvedPublishedResult(resolved, projectURL: projectURL, latestMetadata: metadata) else {
                throw ProjectViewingError.unavailable
            }
            markProjectOpened(at: projectURL)
            guard isCurrentProjectViewing(token, projectURL) else { return }
            viewState = .viewer
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentProjectViewing(token, projectURL) else { return }
            clearWorkspacePresentation()
            if backgroundRun != nil { restoreBackgroundRun() } else { viewState = .home }
            actionFailure = ActionFailurePresentation(
                title: "Couldn’t open project",
                message: "EasySplat couldn’t verify this splat. The project was not changed."
            )
        }
    }

    private func isCurrentProjectViewing(_ token: UUID, _ projectURL: URL) -> Bool {
        projectViewingToken == token && ProjectSummary.hasSameLocation(currentProjectURL, projectURL)
    }

    // dont yield inside body
    func withRunWorkspace<Result>(_ body: () throws -> Result) rethrows -> Result {
        guard let background = backgroundRun else { return try body() }
        workspaceSwapDepth += 1
        defer { workspaceSwapDepth -= 1 }
        let foreground = captureWorkspacePresentation()
        applyWorkspacePresentation(background.presentation)
        defer {
            if backgroundRun != nil {
                backgroundRun?.presentation = captureWorkspacePresentation()
            }
            applyWorkspacePresentation(foreground)
        }
        return try body()
    }

    func withWorkspace(of projectURL: URL, _ body: () -> Void) {
        if ProjectSummary.hasSameLocation(backgroundRun?.projectURL, projectURL) {
            withRunWorkspace(body)
        } else {
            body()
        }
    }

    func captureWorkspacePresentation() -> WorkspacePresentation {
        WorkspacePresentation(
            viewState: viewState,
            currentProjectURL: currentProjectURL,
            outputPlyURL: outputPlyURL,
            currentOutputPlyInfo: currentOutputPlyInfo,
            currentStageTimings: currentStageTimings,
            currentCreateToViewerReadySeconds: currentCreateToViewerReadySeconds,
            currentRunOptions: currentRunOptions,
            currentInput: currentInput,
            currentProjectNotes: currentProjectNotes,
            currentViewerPreferences: currentViewerPreferences,
            resolvedPublishedResult: resolvedPublishedResult,
            hasValidatedPreviousResult: hasValidatedPreviousResult,
            previousResultAttemptOutcome: previousResultAttemptOutcome,
            notesSaveState: notesSaveState
        )
    }

    func applyWorkspacePresentation(_ presentation: WorkspacePresentation) {
        viewState = presentation.viewState
        currentProjectURL = presentation.currentProjectURL
        outputPlyURL = presentation.outputPlyURL
        currentOutputPlyInfo = presentation.currentOutputPlyInfo
        currentStageTimings = presentation.currentStageTimings
        currentCreateToViewerReadySeconds = presentation.currentCreateToViewerReadySeconds
        currentRunOptions = presentation.currentRunOptions
        currentInput = presentation.currentInput
        currentProjectNotes = presentation.currentProjectNotes
        currentViewerPreferences = presentation.currentViewerPreferences
        resolvedPublishedResult = presentation.resolvedPublishedResult
        hasValidatedPreviousResult = presentation.hasValidatedPreviousResult
        previousResultAttemptOutcome = presentation.previousResultAttemptOutcome
        notesSaveState = presentation.notesSaveState
    }
}

private enum ProjectViewingError: Error { case unavailable }
