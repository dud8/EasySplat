import EasySplatCore
import Foundation

struct GalleryCaption: Equatable {
    var lead: String
    var size: String? = nil
    var disambiguation: [String]
    var statusSentence: String

    var trailing: String? {
        disambiguation.isEmpty ? size : disambiguation.joined(separator: ", ")
    }

    nonisolated static func splatCountText(_ count: Int) -> String {
        let unit = count == 1 ? " splat" : " splats"
        guard count >= 1_000_000 else { return count.formatted() + unit }
        let millions = (Double(count) / 1_000_000)
            .formatted(.number.precision(.significantDigits(1...3)).grouping(.never))
        return "\(millions) million splats"
    }

    nonisolated static func failureText(stage: PipelineStage?) -> String {
        switch stage {
        case .importInput, .extractFrames, .selectFrames: "Failed while preparing"
        case .sfmFeatures, .sfmMatching, .sfmMapping: "Failed while placing photos"
        case .trainSplat: "Failed while training"
        case .exportSplat, .done: "Failed while saving"
        case nil: "Failed"
        }
    }

    nonisolated static func make(
        for project: ProjectSummary,
        isActiveRun: Bool,
        runPhase: String?,
        hasDuplicateTitle: Bool
    ) -> GalleryCaption {
        let state: String? = isActiveRun
            ? "In Progress"
            : ProjectListPresentation.rowCaption(
                status: project.status,
                isInterrupted: project.isInterrupted,
                hasPreviousResultHint: project.hasPreviousResultHint
            )
        let phase = isActiveRun ? runPhase : nil
        let lead: String
        if isActiveRun {
            lead = runPhase ?? "In Progress"
        } else if project.status == .failed, !project.isInterrupted {
            lead = project.hasPreviousResultHint ? "Last run failed" : failureText(stage: project.failedStage)
        } else {
            lead = state ?? project.lastActivityAt.formatted(date: .abbreviated, time: .omitted)
        }

        var disambiguation: [String] = []
        if hasDuplicateTitle {
            if let options = project.requestedRunOptions {
                disambiguation.append(RunOptionLabels.detailLabel(options.detailProfile))
            }
            disambiguation.append(project.createdAt.formatted(date: .omitted, time: .shortened))
        }

        let size = state == nil ? project.splatCount.map(splatCountText) : nil
        let spokenState = state == "Failed" ? lead : state ?? "Ready"
        let sentence: [String?] = [
            [spokenState, phase].compactMap { $0 }.joined(separator: ", "),
            disambiguation.isEmpty ? nil : disambiguation.joined(separator: ", "),
            project.lastActivityAt.formatted(date: .long, time: .omitted),
            size
        ]
        return GalleryCaption(
            lead: lead,
            size: size,
            disambiguation: disambiguation,
            statusSentence: sentence.compactMap { $0 }.joined(separator: ", ")
        )
    }

    nonisolated static func duplicateTitleKeys(_ projects: [ProjectSummary]) -> Set<String> {
        var seen: Set<String> = []
        var duplicates: Set<String> = []
        for project in projects {
            let key = titleKey(project.title)
            if !seen.insert(key).inserted { duplicates.insert(key) }
        }
        return duplicates
    }

    nonisolated static func titleKey(_ title: String) -> String {
        title.folding(options: [.caseInsensitive], locale: .current)
    }
}

struct GalleryTileAction: Equatable {
    let title: String
    let isEnabled: Bool
    let refusal: String?

    nonisolated static func make(
        status: ProjectStatus,
        hasPreviousResultHint: Bool,
        isActiveRun: Bool,
        canStartRun: Bool,
        runStartRefusal: String?
    ) -> GalleryTileAction? {
        guard !isActiveRun,
              !ProjectListPresentation.opensOnSelection(status: status, hasPreviousResultHint: hasPreviousResultHint),
              let title = ProjectListPresentation.rowActionTitle(
                status: status,
                hasPreviousResultHint: hasPreviousResultHint
              ) else {
            return nil
        }
        return GalleryTileAction(
            title: title,
            isEnabled: canStartRun,
            refusal: canStartRun ? nil : runStartRefusal
        )
    }
}

enum GalleryClickAction: Equatable {
    case open
    case select
    case ignore
}

enum GalleryMoveDirection: Equatable {
    case left, right, up, down
}

enum GalleryInteraction {
    nonisolated static func clickAction(
        status: ProjectStatus,
        hasPreviousResultHint: Bool,
        isActiveRun: Bool,
        isUnavailable: Bool,
        clickCount: Int
    ) -> GalleryClickAction {
        if isUnavailable { return .ignore }
        if clickCount >= 2 || isActiveRun { return .open }
        return ProjectListPresentation.opensOnSelection(status: status, hasPreviousResultHint: hasPreviousResultHint)
            ? .open
            : .select
    }

    nonisolated static func openActionTitle(status: ProjectStatus, hasPreviousResultHint: Bool) -> String {
        switch status {
        case .ready: return "Open"
        case .failed: return hasPreviousResultHint ? "View Previous Result" : "Try Again"
        case .inProgress: return "Resume"
        }
    }

    nonisolated static func canOpen(
        status: ProjectStatus,
        hasPreviousResultHint: Bool,
        isNavigationLocked: Bool,
        isRunActive: Bool,
        isActiveRun: Bool
    ) -> Bool {
        guard !isNavigationLocked else { return false }
        guard isRunActive else { return true }
        return isActiveRun
            || ProjectListPresentation.opensOnSelection(status: status, hasPreviousResultHint: hasPreviousResultHint)
    }

    nonisolated static func nextSelectionIndex(
        from current: Int?,
        direction: GalleryMoveDirection,
        count: Int,
        columns: Int
    ) -> Int? {
        guard count > 0 else { return nil }
        let columns = max(1, columns)
        guard let current, (0..<count).contains(current) else { return 0 }
        switch direction {
        case .left:
            return max(0, current - 1)
        case .right:
            return min(count - 1, current + 1)
        case .up:
            return current - columns >= 0 ? current - columns : current
        case .down:
            let lastRow = (count - 1) / columns
            guard current / columns < lastRow else { return current }
            return min(count - 1, current + columns)
        }
    }

    nonisolated static func typeSelectIndex(prefix: String, titles: [String]) -> Int? {
        guard !prefix.isEmpty else { return nil }
        return titles.firstIndex {
            $0.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    nonisolated static func countAnnouncement(_ count: Int) -> String {
        count == 1 ? "1 project" : "\(count) projects"
    }

    nonisolated static func badgeProgress(stage: PipelineStage?, progress: Double?) -> Double? {
        guard let stage, ProcessingPhase.forStage(stage) == .train else { return nil }
        return ProcessingView.phaseProgress(stage: stage, progress: progress)
    }
}

struct GalleryEmptyState: Equatable {
    enum Action: Equatable {
        case newSplat
        case showAll

        var title: String {
            switch self {
            case .newSplat: return "New Splat"
            case .showAll: return "Show All"
            }
        }
    }

    let message: String
    let action: Action?

    nonisolated static func make(
        projectCount: Int,
        visibleCount: Int,
        searchText: String,
        filter: ProjectListFilter
    ) -> GalleryEmptyState? {
        guard visibleCount == 0 else { return nil }
        guard projectCount > 0 else {
            return GalleryEmptyState(message: "No projects yet", action: .newSplat)
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let action: Action? = filter != .all ? .showAll : nil
        if !query.isEmpty {
            return GalleryEmptyState(message: "No projects match “\(query)”", action: action)
        }
        return GalleryEmptyState(
            message: "No \(filter.displayName.lowercased()) projects",
            action: .showAll
        )
    }
}

enum GalleryPosterSource: Equatable, Sendable {
    case preview(URL)
    case captureFrame(URL)
    case placeholder

    nonisolated static func previewURL(projectURL: URL) -> URL {
        projectURL
            .appending(path: "QuickLook", directoryHint: .isDirectory)
            .appending(path: "Preview.png", directoryHint: .notDirectory)
    }

    nonisolated static func resolve(projectURL: URL) -> GalleryPosterSource {
        let preview = previewURL(projectURL: projectURL)
        var isDirectory: ObjCBool = false
        let hasPreview = FileManager.default.fileExists(atPath: preview.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
        if hasPreview, ProjectPoster.isShowable(for: projectURL) {
            return .preview(preview)
        }
        if let frame = captureFrame(projectURL: projectURL) {
            return .captureFrame(frame)
        }
        return hasPreview ? .preview(preview) : .placeholder
    }

    nonisolated static func fallbackMedia(
        projectURL: URL,
        input: InputSpec?,
        stagedVideos: [URL],
        stagedPhotos: [URL]
    ) -> [URL] {
        let paths = ProjectPaths(root: projectURL)
        let ownVideos = (input?.videoFiles ?? []).compactMap { path -> URL? in
            if (path as NSString).isAbsolutePath { return nil }
            return try? paths.resolveProjectRelativePath(path)
        }
        return CaptureThumbnailLoader.evenlySampled(stagedPhotos, count: 1) + stagedVideos.prefix(1) + ownVideos.prefix(1)
    }

    nonisolated static func captureFrame(projectURL: URL) -> URL? {
        CaptureThumbnailLoader.evenlySampled(
            CaptureThumbnailLoader.projectFrameURLs(projectURL: projectURL),
            count: 1
        ).first
    }
}
