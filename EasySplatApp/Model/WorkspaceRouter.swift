import AppKit
import EasySplatCore
import Foundation

enum WorkspaceRoute: Equatable, Sendable {
    case gallery
    case stage
}

enum LaunchRouteState: Equatable, Sendable {
    case undecided
    case awaitingLibrary
    case decided
}

enum WorkspaceRouter {
    nonisolated static let recentProjectLimit = 8

    nonisolated static func showsProject(_ viewState: AppModel.ViewState) -> Bool {
        viewState != .home
    }

    nonisolated static func launchRoute(hasProjects: Bool) -> WorkspaceRoute {
        hasProjects ? .gallery : .stage
    }

    nonisolated static func representedURL(route: WorkspaceRoute, projectURL: URL?) -> URL? {
        route == .stage ? projectURL : nil
    }

    nonisolated static func windowTitle(
        route: WorkspaceRoute,
        viewState: AppModel.ViewState,
        hasProject: Bool,
        hasCaptureInput: Bool,
        stageTitle: @autoclosure () -> String,
        draftTitle: @autoclosure () -> String
    ) -> String {
        guard route == .stage else { return "EasySplat" }
        if hasProject || viewState == .processing { return stageTitle() }
        if viewState == .home, hasCaptureInput { return draftTitle() }
        return "EasySplat"
    }
}

extension AppModel {
    func presentStage() {
        launchRouteState = .decided
        if workspaceScreen == .gallery { workspaceScreen = .capture }
    }

    var canShowGallery: Bool {
        !isNavigationLocked
    }

    var galleryRefusal: String? {
        guard !canShowGallery else { return nil }
        if isRunActive, currentRunOrigin == .fresh, currentProjectURL == nil, !isStopping {
            return "Available when the project is saved."
        }
        return Self.runInProgressRefusal
    }

    var hasPendingInputs: Bool {
        !pendingVideoURLs.isEmpty || !pendingPhotoURLs.isEmpty || pendingDataset != nil
    }

    var canReturnToCapture: Bool {
        hasPendingInputs && (workspaceRoute == .gallery || viewState != .home) && !isNavigationLocked
    }

    @discardableResult
    func returnToCapture() -> Bool {
        guard canReturnToCapture, flushPendingNotesSave() else { return false }
        if isRunActive { leaveActiveRunWorkspace() } else { reset() }
        launchRouteState = .decided
        workspaceScreen = .capture
        return true
    }

    @discardableResult
    func showGallery() -> Bool {
        guard canShowGallery else { return false }
        if workspaceRoute == .gallery {
            launchRouteState = .decided
            return true
        }
        guard flushPendingNotesSave() else { return false }
        if let currentProjectURL {
            gallerySelection = ProjectListPresentation.selectionID(for: currentProjectURL)
        }
        if isRunActive {
            leaveActiveRunWorkspace()
        } else {
            reset()
        }
        launchRouteState = .decided
        workspaceScreen = .gallery
        refreshProjectSummariesInBackground()
        return true
    }

    func prepareLaunchRoute() {
        guard launchRouteState == .undecided else {
            refreshProjectSummariesInBackground()
            return
        }
        launchRouteState = .awaitingLibrary
        refreshProjectSummariesInBackground()
    }

    func resolvePendingLaunchRoute() {
        guard launchRouteState == .awaitingLibrary else { return }
        launchRouteState = .decided
        workspaceScreen = WorkspaceRouter.launchRoute(hasProjects: !projectSummaries.isEmpty) == .gallery ? .gallery : .capture
    }

    var isLaunchRoutePending: Bool {
        launchRouteState == .awaitingLibrary
    }

    func projectReference(at url: URL) -> ProjectReference? {
        if let displayedProject, ProjectSummary.hasSameLocation(currentProjectURL, url) { return displayedProject }
        let key = ProjectSummary.canonicalURL(for: url)
        return switchableProjects.first { $0.url == url || $0.selectionID == key }?.reference
    }

    func checkProjectLocation(_ project: ProjectReference?, at url: URL) -> Bool {
        guard let project, ProjectFolderID(at: url) != project.folder || !project.matchesOutput(at: url) else { return true }
        presentChangedProject()
        return false
    }

    func presentChangedProject() {
        actionFailure = .init(title: "Couldn’t open project", message: "The project changed. Reopen it and try again.")
        refreshProjectSummariesInBackground()
    }

    @discardableResult
    func openProject(_ project: ProjectSummary) -> Bool {
        guard canOpenProject(project), checkProjectLocation(project.reference, at: project.url) else { return false }
        if isActiveRunProject(project.url)
            || ProjectSummary.hasSameLocation(backgroundRunProjectURL, project.url) {
            return showActiveRun()
        }
        if isRunActive {
            return viewProjectDuringRun(at: project.url)
        }
        if project.status == .failed, project.hasPreviousResultHint {
            return viewPreviousResult(at: project.url)
        }
        return resumeProject(at: project.url, expected: project.reference)
    }

    func canOpenProject(_ project: ProjectSummary) -> Bool {
        guard !isNavigationLocked, !project.isRunningElsewhere else { return false }
        guard isRunActive else { return true }
        return isActiveRunProject(project.url) || project.status == .ready || project.hasPreviousResultHint
    }

    @discardableResult
    func openProjectBundle(at projectURL: URL) -> Bool {
        guard !isNavigationLocked else { return false }
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL), workspaceRoute == .stage,
              let reference = displayedProject, reference.folder == ProjectFolderID(at: projectURL) else {
            return openBundleFromDisk(at: projectURL)
        }
        if viewState == .processing, reference.matchesOutput(at: projectURL) {
            markProjectOpened(at: projectURL)
            refreshProjectSummariesInBackground()
            return true
        }
        guard viewState == .viewer, case .current(.receiptBound(let current)) = resolvedPublishedResult,
              let stamp = SplatFileStamp(fileAt: ProjectPaths(root: projectURL).outputSplatURL) else {
            return openBundleFromDisk(at: projectURL)
        }

        // Open can change the file's provenance attribute. Verify the result
        // before replacing a live camera or discarding a crop in progress.
        cancelProjectViewing()
        let token = UUID()
        let task = Task { [weak self, original = current.publishedResult] in
            guard let self else { return }
            let resolved = try? await resolvePublishedResult(at: projectURL)
            guard !Task.isCancelled, isCurrentProjectOpen(token) else { return }
            projectOpenFlight = nil
            guard workspaceScreen == .viewer, displayedProject == reference,
                  !isNavigationLocked, ProjectSummary.hasSameLocation(currentProjectURL, projectURL) else { return }
            guard case .current(.receiptBound(let fresh)) = resolved,
                  fresh.publishedResult.receipt == original.receipt,
                  fresh.publishedResult.outputEvidence == original.outputEvidence,
                  fresh.liveProject.projectID == reference.id,
                  fresh.liveProject.viewerPreferences == currentViewerPreferences,
                  fresh.liveProject.title == pendingProjectTitle,
                  (fresh.liveProject.notes ?? "") == currentProjectNotes,
                  fresh.liveProject.requestedRunOptions == currentRunOptions,
                  ProjectFolderID(at: projectURL) == reference.folder,
                  SplatFileStamp(fileAt: fresh.publishedResult.outputURL) == stamp else {
                _ = openBundleFromDisk(at: projectURL)
                return
            }
            displayedProject?.output = stamp
            markProjectOpened(at: projectURL)
            refreshProjectSummariesInBackground()
        }
        projectOpenFlight = ProjectOpenFlight(token: token, task: task)
        return true
    }

    private func openBundleFromDisk(at projectURL: URL) -> Bool {
        let folder = ProjectFolderID(at: projectURL)
        let key = ProjectSummary.canonicalURL(for: projectURL)
        if let summary = switchableProjects.first(where: {
            $0.reference.folder == folder && ($0.url == projectURL || $0.selectionID == key)
        }) {
            if summary.isRunningElsewhere {
                actionFailure = .init(title: "Couldn’t open project", message: Self.runningElsewhereRefusal)
                refreshProjectSummariesInBackground()
                return false
            }
            // File > Open selects the bundle on disk. Finder can update file
            // attributes while the panel is open, invalidating the gallery stamp.
            if summary.reference.matchesOutput(at: projectURL) { return openProject(summary) }
        }
        if isActiveRunProject(projectURL)
            || ProjectSummary.hasSameLocation(backgroundRunProjectURL, projectURL) {
            return showActiveRun()
        }
        if isRunActive {
            return viewProjectDuringRun(at: projectURL)
        }
        return resumeProject(at: projectURL, preferPreviousOnFailure: true)
    }

    var recentProjectsForSwitching: [ProjectSummary] {
        ProjectListPresentation.recentProjects(
            switchableProjects,
            excluding: currentProjectURL,
            limit: WorkspaceRouter.recentProjectLimit
        )
    }

    var stageTitle: String {
        guard let projectURL = currentProjectURL else {
            return pendingProjectTitle ?? Self.newCaptureTitle
        }
        return projectTitle(at: projectURL)
    }

    func projectTitle(at projectURL: URL) -> String {
        if let title = projectTitlesByPlainPath[ProjectSummary.plainPath(projectURL)] { return title }
        if let title = projectTitlesByID[ProjectSummary.canonicalURL(for: projectURL)] { return title }
        // A bundle opened from Finder can live outside the gallery.
        if ProjectSummary.hasSameLocation(currentProjectURL, projectURL) {
            if let title = pendingProjectTitle ?? displayedResultLiveProject?.title, !title.isEmpty { return title }
        } else if let backgroundRun, ProjectSummary.hasSameLocation(backgroundRun.projectURL, projectURL),
                  let title = backgroundRun.presentation.pendingProjectTitle, !title.isEmpty {
            return title
        }
        return projectURL.deletingPathExtension().lastPathComponent
    }

    nonisolated static let newCaptureTitle = "New Splat"

    var isRunOffStage: Bool {
        isRunActive && (backgroundRun != nil || workspaceRoute == .gallery)
    }
}
