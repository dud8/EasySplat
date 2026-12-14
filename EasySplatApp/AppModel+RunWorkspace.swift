import EasySplatCore
import Foundation

struct WorkspacePresentation {
    var workspaceScreen: AppModel.WorkspaceScreen
    var currentProjectURL: URL?
    var pendingProjectTitle: String?
    var displayedResult: AppModel.DisplayedResultState?
    var previousResultFallbackAvailable: Bool
    var currentStageTimings: [StageTimingRecord]
    var currentCreateToViewerReadySeconds: TimeInterval?
    var currentRunOptions: RequestedRunOptions?
    var currentInput: InputSpec?
    var currentProjectNotes: String
    var currentViewerPreferences: ViewerPreferences
    var displayedProject: ProjectReference?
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

    var runWorkspaceTitle: String {
        guard let url = runWorkspaceProjectURL else { return Self.newCaptureTitle }
        return projectTitle(at: url)
    }

    var backgroundRunProjectURL: URL? { backgroundRun?.projectURL }
    var isRunInBackground: Bool {
        if case .running(let session) = activeTask, case .background = session.placement { return true }
        return false
    }
    var isViewingActiveRun: Bool {
        if case .running(let session) = activeTask, case .foreground = session.placement { return true }
        return false
    }

    var isPipelineRun: Bool {
        isRunActive && (isRunInBackground || viewState == .processing)
    }

    var isRunOnStage: Bool {
        isViewingActiveRun && workspaceScreen == .processing
    }

    func isActiveRunProject(_ projectURL: URL) -> Bool {
        ProjectSummary.hasSameLocation(activeRunProjectURL, projectURL)
    }

    var canLeaveActiveRun: Bool {
        guard case .running(let session) = activeTask,
              case .foreground = session.placement,
              case .executing = session.phase,
              currentProjectURL != nil,
              workspaceScreen == .processing,
              deferredProjectMutationTask == nil else {
            return false
        }
        return true
    }

    var isNavigationLocked: Bool {
        guard hasActiveWork else { return false }
        if deferredProjectMutationTask != nil { return true }
        if case .openingPreviousResult = activeTask { return true }
        return !isRunInBackground && !canLeaveActiveRun
    }

    var canStartRun: Bool { !hasActiveWork }
    var runStartRefusal: String? { canStartRun ? nil : Self.runInProgressRefusal }

    func projectMutationRefusal(for projectURL: URL) -> String? {
        if isActiveRunProject(projectURL) { return Self.runningProjectRefusal }
        if switchableProjects.contains(where: \.isRunningElsewhere) {
            let plain = ProjectSummary.plainPath(projectURL)
            if switchableProjects.contains(where: {
                $0.isRunningElsewhere && ($0.url == projectURL || ProjectSummary.plainPath($0.url) == plain)
            }) {
                return Self.runningElsewhereRefusal
            }
            let key = ProjectSummary.canonicalURL(for: projectURL)
            if switchableProjects.contains(where: { $0.isRunningElsewhere && $0.selectionID == key }) {
                return Self.runningElsewhereRefusal
            }
        }
        return isNavigationLocked ? Self.runInProgressRefusal : nil
    }

    func beginRunTask(origin: RunOrigin, opening projectURL: URL? = nil) -> UUID {
        discardFinishedBackgroundRun()
        let token = UUID()
        activeTask = .running(RunSession(
            token: token,
            task: nil,
            origin: origin,
            phase: .preflight(pendingProjectURL: projectURL),
            placement: .foreground,
            stopConfirmationToken: nil
        ))
        onRunLifecycleEvent?(.started(origin: origin, projectURL: projectURL))
        return token
    }

    func beginPreviousResultOpenTask(projectURL: URL) -> UUID {
        discardFinishedBackgroundRun()
        let token = UUID()
        activeTask = .openingPreviousResult(token: token, task: nil, projectURL: projectURL)
        return token
    }

    func attachCurrentTask(_ task: Task<Void, Never>, token: UUID) {
        switch activeTask {
        case .openingPreviousResult(let current, _, let url) where current == token:
            activeTask = .openingPreviousResult(token: current, task: task, projectURL: url)
        case .running(var session) where session.token == token:
            session.task = task
            activeTask = .running(session)
        default:
            break
        }
    }

    func clearPendingRunProjectURL(taskToken: UUID?) {
        guard case .running(var session) = activeTask,
              session.token == taskToken,
              case .preflight = session.phase else { return }
        session.phase = .preflight(pendingProjectURL: nil)
        activeTask = .running(session)
    }

    func discardFinishedBackgroundRun() {
        guard case .failedBackgroundRun = activeTask else { return }
        activeTask = .idle
        resetRunState()
    }

    func setRunnerExecuting(_ isExecuting: Bool, projectURL: URL? = nil, taskToken: UUID?) {
        guard case .running(var session) = activeTask, session.token == taskToken else { return }
        guard case .stopping = session.phase else {
            if isExecuting {
                let target = projectURL ?? runWorkspaceProjectURL
                guard let target else { return }
                let wasExecutable = if case .executing = session.phase { true } else { false }
                session.phase = .executing(projectURL: target, isTraining: runActivity.stage == .trainSplat)
                activeTask = .running(session)
                if !wasExecutable { onRunLifecycleEvent?(.becameExecutable) }
            } else {
                session.phase = .preflight(pendingProjectURL: nil)
                activeTask = .running(session)
            }
            return
        }
    }

    func setRunnerTrainingActive(_ isTraining: Bool) {
        guard case .running(var session) = activeTask,
              case .executing(let projectURL, let wasTraining) = session.phase,
              wasTraining != isTraining else { return }
        session.phase = .executing(projectURL: projectURL, isTraining: isTraining)
        activeTask = .running(session)
    }

    @discardableResult
    func showActiveRun() -> Bool {
        switch activeTask {
        case .running(let session):
            if case .foreground = session.placement {
                presentStage()
                return true
            }
        case .failedBackgroundRun:
            break
        case .idle, .openingPreviousResult:
            return false
        }
        guard flushPendingNotesSave() else { return false }
        cancelProjectViewing()
        cancelResultViewerTiming()
        clearWorkspacePresentation()
        settleSavedNotesState()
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
        let task = Task { [weak self] in
            _ = await self?.openProjectForViewing(at: projectURL, token: token)
        }
        projectOpenFlight = ProjectOpenFlight(token: token, task: task)
        currentProjectURL = projectURL
        workspaceScreen = .opening(projectURL)
        return true
    }

    func leaveActiveRunWorkspace() {
        if case .running(var session) = activeTask, case .foreground = session.placement {
            session.placement = .background(captureWorkspacePresentation())
            activeTask = .running(session)
        }
        cancelResultViewerTiming()
        clearWorkspacePresentation()
        settleSavedNotesState()
    }

    func restoreBackgroundRun() {
        switch activeTask {
        case .running(var session):
            guard case .background(let presentation) = session.placement else { return }
            session.placement = .foreground
            activeTask = .running(session)
            applyWorkspacePresentation(presentation)
            if isTrainingPreviewAvailable { acceptTrainingPreviewUnderCurrentMemoryPressure() }
        case .failedBackgroundRun(let presentation):
            activeTask = .idle
            applyWorkspacePresentation(presentation)
            if isTrainingPreviewAvailable { acceptTrainingPreviewUnderCurrentMemoryPressure() }
        case .idle, .openingPreviousResult:
            return
        }
    }

    func cancelProjectViewing() {
        projectOpenFlight?.task.cancel()
        projectOpenFlight = nil
    }

    func isCurrentProjectOpen(_ token: UUID) -> Bool {
        projectOpenFlight?.token == token
    }

    private func openProjectForViewing(at projectURL: URL, token: UUID) async {
        defer {
            if projectOpenFlight?.token == token {
                projectOpenFlight = nil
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
            refreshProjectSummariesInBackground()
            guard isCurrentProjectViewing(token, projectURL) else { return }
            workspaceScreen = .viewer
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentProjectViewing(token, projectURL) else { return }
            clearWorkspacePresentation()
            if backgroundRun != nil { restoreBackgroundRun() } else { workspaceScreen = .capture }
            actionFailure = ActionFailurePresentation(
                title: "Couldn’t open project",
                message: "EasySplat couldn’t verify this splat. The project was not changed."
            )
        }
    }

    private func isCurrentProjectViewing(_ token: UUID, _ projectURL: URL) -> Bool {
        isCurrentProjectOpen(token) && ProjectSummary.hasSameLocation(currentProjectURL, projectURL)
    }

    // dont yield inside body
    func withRunWorkspace<Result>(_ body: () throws -> Result) rethrows -> Result {
        guard let background = backgroundRun else { return try body() }
        workspaceSwapDepth += 1
        defer { workspaceSwapDepth -= 1 }
        let foreground = captureWorkspacePresentation()
        applyWorkspacePresentation(background.presentation)
        defer {
            updateBackgroundPresentation(captureWorkspacePresentation())
            applyWorkspacePresentation(foreground)
        }
        return try body()
    }

    private func updateBackgroundPresentation(_ presentation: WorkspacePresentation) {
        switch activeTask {
        case .running(var session):
            guard case .background = session.placement else { return }
            session.placement = .background(presentation)
            activeTask = .running(session)
        case .failedBackgroundRun:
            activeTask = .failedBackgroundRun(presentation)
        case .idle, .openingPreviousResult:
            break
        }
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
            workspaceScreen: workspaceScreen,
            currentProjectURL: currentProjectURL,
            pendingProjectTitle: pendingProjectTitle,
            displayedResult: displayedResult,
            previousResultFallbackAvailable: previousResultFallbackAvailable,
            currentStageTimings: currentStageTimings,
            currentCreateToViewerReadySeconds: currentCreateToViewerReadySeconds,
            currentRunOptions: currentRunOptions,
            currentInput: currentInput,
            currentProjectNotes: currentProjectNotes,
            currentViewerPreferences: currentViewerPreferences,
            displayedProject: displayedProject
        )
    }

    func applyWorkspacePresentation(_ presentation: WorkspacePresentation) {
        workspaceScreen = presentation.workspaceScreen
        currentProjectURL = presentation.currentProjectURL
        pendingProjectTitle = presentation.pendingProjectTitle
        displayedResult = presentation.displayedResult
        previousResultFallbackAvailable = presentation.previousResultFallbackAvailable
        currentStageTimings = presentation.currentStageTimings
        currentCreateToViewerReadySeconds = presentation.currentCreateToViewerReadySeconds
        currentRunOptions = presentation.currentRunOptions
        currentInput = presentation.currentInput
        currentProjectNotes = presentation.currentProjectNotes
        currentViewerPreferences = presentation.currentViewerPreferences
        displayedProject = presentation.displayedProject
    }
}

private enum ProjectViewingError: Error { case unavailable }
