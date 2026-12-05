import AppKit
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
        stageTitle: String,
        draftTitle: String
    ) -> String {
        guard route == .stage else { return "EasySplat" }
        if hasProject || viewState == .processing { return stageTitle }
        if viewState == .home, hasCaptureInput { return draftTitle }
        return "EasySplat"
    }
}

extension AppModel {
    func presentStage() {
        launchRouteState = .decided
        guard workspaceRoute != .stage else { return }
        workspaceRoute = .stage
    }

    var canShowGallery: Bool {
        !isNavigationLocked
    }

    var galleryRefusal: String? {
        canShowGallery ? nil : Self.runInProgressRefusal
    }

    @discardableResult
    func showGallery() -> Bool {
        guard canShowGallery else { return false }
        if workspaceRoute == .gallery {
            launchRouteState = .decided
            return true
        }
        guard flushPendingNotesSave() else { return false }
        if isRunActive {
            leaveActiveRunWorkspace()
        } else {
            reset()
        }
        viewState = .home
        launchRouteState = .decided
        workspaceRoute = .gallery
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
        workspaceRoute = WorkspaceRouter.launchRoute(hasProjects: !projectSummaries.isEmpty)
    }

    var isLaunchRoutePending: Bool {
        launchRouteState == .awaitingLibrary
    }

    @discardableResult
    func openProject(_ project: ProjectSummary) -> Bool {
        guard !isNavigationLocked else { return false }
        if isActiveRunProject(project.url)
            || ProjectSummary.hasSameLocation(backgroundRunProjectURL, project.url) {
            return showActiveRun()
        }
        if isRunActive {
            guard ProjectListPresentation.opensOnSelection(
                status: project.status,
                hasPreviousResultHint: project.hasPreviousResultHint
            ) else { return false }
            return viewProjectDuringRun(at: project.url)
        }
        if project.status == .failed, project.hasPreviousResultHint {
            return viewPreviousResult(at: project.url)
        }
        return resumeProject(at: project.url)
    }

    func canOpenProject(_ project: ProjectSummary) -> Bool {
        guard !isNavigationLocked else { return false }
        guard isRunActive else { return true }
        return isActiveRunProject(project.url)
            || ProjectListPresentation.opensOnSelection(
                status: project.status,
                hasPreviousResultHint: project.hasPreviousResultHint
            )
    }

    @discardableResult
    func openProjectBundle(at projectURL: URL) -> Bool {
        guard !isNavigationLocked else { return false }
        if ProjectSummary.hasSameLocation(currentProjectURL, projectURL),
           workspaceRoute == .stage,
           viewState != .home {
            return true
        }
        if let summary = projectSummaries.first(where: {
            ProjectSummary.hasSameLocation($0.url, projectURL)
        }) {
            return openProject(summary)
        }
        if isActiveRunProject(projectURL)
            || ProjectSummary.hasSameLocation(backgroundRunProjectURL, projectURL) {
            return showActiveRun()
        }
        if isRunActive {
            return viewProjectDuringRun(at: projectURL)
        }
        return resumeProject(at: projectURL)
    }

    var recentProjectsForSwitching: [ProjectSummary] {
        ProjectListPresentation.recentProjects(
            projectSummaries,
            excluding: currentProjectURL,
            limit: WorkspaceRouter.recentProjectLimit
        )
    }

    func addInputsFromLibrary(_ urls: [URL]) {
        let splats = urls.filter { SplatFileType.isViewable($0) }
        let inputs = urls.filter { !SplatFileType.isViewable($0) }
        splats.forEach(StandaloneSplatWindowPresenter.shared.present)
        guard !inputs.isEmpty, beginNewSplat() else { return }
        selectInputs(urls: inputs, mode: .append)
    }

    var stageTitle: String {
        guard let projectURL = currentProjectURL else {
            return pendingProjectTitle ?? Self.newCaptureTitle
        }
        if let summary = projectSummaries.first(where: {
            ProjectSummary.hasSameLocation($0.url, projectURL)
        }) {
            return summary.title
        }
        if let title = displayedResultLiveProject?.title, !title.isEmpty {
            return title
        }
        if let pendingProjectTitle { return pendingProjectTitle }
        return projectURL.deletingPathExtension().lastPathComponent
    }

    nonisolated static let newCaptureTitle = "New Splat"

    var isRunOffStage: Bool {
        isRunActive && (backgroundRun != nil || workspaceRoute == .gallery)
    }
}
