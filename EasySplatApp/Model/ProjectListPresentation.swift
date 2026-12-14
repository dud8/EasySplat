import CryptoKit
import EasySplatCore
import Foundation

enum ProjectListPresentation {
    nonisolated static func distinguishTitles(in projects: inout [ProjectSummary]) {
        let groups = Dictionary(grouping: projects.indices) {
            projects[$0].title.folding(options: .caseInsensitive, locale: .current)
        }
        for group in groups.values where group.count > 1 {
            let byCaption = Dictionary(grouping: group) { index in
                let project = projects[index]
                let quality = project.requestedRunOptions.map { RunOptionLabels.detailLabel($0.detailProfile) }
                let time = project.lastActivityAt.formatted(date: .omitted, time: .shortened)
                return [quality, time].compactMap { $0 }.joined(separator: ", ")
            }
            for (caption, matches) in byCaption {
                let files = Dictionary(grouping: matches) { projects[$0].url.lastPathComponent }
                for index in matches {
                    // Finder copies have the same title, timestamp and project ID.
                    let url = projects[index].url
                    let file = url.deletingPathExtension().lastPathComponent
                    if let copies = files[url.lastPathComponent], copies.count > 1 {
                        let parent = url.deletingLastPathComponent()
                        let folders = Set(copies.map { projects[$0].url.deletingLastPathComponent().lastPathComponent })
                        projects[index].titleDetail = folders.count == copies.count
                            ? parent.lastPathComponent : SettingsPresentation.displayPath(parent)
                    } else {
                        projects[index].titleDetail = matches.count > 1 && file != projects[index].title ? file : caption
                    }
                }
            }
        }
    }

    nonisolated static func rowCaption(for state: ProjectState) -> String? {
        switch state {
        case .ready: nil
        case .active, .runningElsewhere: "In Progress"
        case .interrupted: "Unfinished"
        case .failed(_, let hasPreviousResult):
            hasPreviousResult ? "Failed, previous result available" : "Failed"
        }
    }

    nonisolated static func statusText(for state: ProjectState) -> String {
        rowCaption(for: state) ?? "Ready"
    }

    nonisolated static func rowCaption(
        status: ProjectStatus,
        isInterrupted: Bool,
        hasPreviousResultHint: Bool = false
    ) -> String? {
        if isInterrupted { return rowCaption(for: .interrupted(hasPreviousResult: hasPreviousResultHint)) }
        switch status {
        case .ready: return rowCaption(for: .ready)
        case .inProgress: return rowCaption(for: .active)
        case .failed: return rowCaption(for: .failed(stage: nil, hasPreviousResult: hasPreviousResultHint))
        }
    }

    nonisolated static func statusText(
        status: ProjectStatus,
        isInterrupted: Bool,
        hasPreviousResultHint: Bool = false
    ) -> String {
        rowCaption(
            status: status,
            isInterrupted: isInterrupted,
            hasPreviousResultHint: hasPreviousResultHint
        ) ?? "Ready"
    }

    nonisolated static func opensOnSelection(
        status: ProjectStatus,
        hasPreviousResultHint: Bool = false
    ) -> Bool {
        status == .ready || (status == .failed && hasPreviousResultHint)
    }

    nonisolated static func rowIsUnavailableDuringRun(
        isNavigationLocked: Bool,
        isActiveProject: Bool
    ) -> Bool {
        isNavigationLocked && !isActiveProject
    }

    nonisolated static func rowActionTitle(
        status: ProjectStatus,
        hasPreviousResultHint: Bool = false
    ) -> String? {
        switch status {
        case .inProgress: return "Resume"
        case .failed:
            return hasPreviousResultHint ? "View Previous Result" : "Try Again"
        case .ready: return nil
        }
    }

    nonisolated static func renameDraftIsInvalid(draft: String, currentTitle: String) -> Bool {
        let trimmed = AppModel.sanitizedTitle(draft)
        return trimmed.isEmpty || trimmed == currentTitle
    }

    nonisolated static func selectionID(for projectURL: URL) -> URL {
        ProjectSummary.canonicalURL(for: projectURL)
    }

    nonisolated static func rowAccessibilityIdentifier(for project: ProjectSummary) -> String {
        rowAccessibilityIdentifier(selectionID: project.selectionID)
    }

    nonisolated static func actionAccessibilityIdentifier(for project: ProjectSummary) -> String {
        actionAccessibilityIdentifier(selectionID: project.selectionID)
    }

    nonisolated static func rowAccessibilityIdentifier(selectionID: URL) -> String {
        accessibilityIdentifier(prefix: "project.row", selectionID: selectionID)
    }

    nonisolated static func actionAccessibilityIdentifier(selectionID: URL) -> String {
        accessibilityIdentifier(prefix: "project.action", selectionID: selectionID)
    }

    private nonisolated static func accessibilityIdentifier(prefix: String, selectionID: URL) -> String {
        let canonicalPath = selectionID.path
        let digest = SHA256.hash(data: Data(canonicalPath.utf8))
        let shortDigest = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(prefix).\(shortDigest)"
    }

    nonisolated static func visibleProjects(
        _ projects: [ProjectSummary],
        filter: ProjectListFilter,
        sort: ProjectListSort,
        searchText: String
    ) -> [ProjectSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = projects.filter { project in
            filter.matches(project)
                && (query.isEmpty || project.menuTitle.localizedStandardContains(query))
        }
        return sort.apply(to: filtered)
    }

    nonisolated static func recentProjects(
        _ projects: [ProjectSummary],
        excluding projectURL: URL?,
        limit: Int
    ) -> [ProjectSummary] {
        let selection = projectURL.map(ProjectSummary.canonicalURL(for:))
        let others = projects.lazy.filter { selection != $0.selectionID }
        return Array(others.prefix(max(0, limit)))
    }
}
