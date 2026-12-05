import CryptoKit
import EasySplatCore
import Foundation

enum ProjectListPresentation {
    nonisolated static func rowCaption(
        status: ProjectStatus,
        isInterrupted: Bool,
        hasPreviousResultHint: Bool = false
    ) -> String? {
        if isInterrupted { return "Unfinished" }
        switch status {
        case .ready: return nil
        case .inProgress: return "In Progress"
        case .failed:
            return hasPreviousResultHint
                ? "Failed, previous result available"
                : "Failed"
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
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == currentTitle
    }

    nonisolated static func selectionID(for projectURL: URL) -> URL {
        ProjectSummary.canonicalURL(for: projectURL)
    }

    nonisolated static func rowAccessibilityIdentifier(for projectURL: URL) -> String {
        accessibilityIdentifier(prefix: "project.row", projectURL: projectURL)
    }

    nonisolated static func actionAccessibilityIdentifier(for projectURL: URL) -> String {
        accessibilityIdentifier(prefix: "project.action", projectURL: projectURL)
    }

    private nonisolated static func accessibilityIdentifier(prefix: String, projectURL: URL) -> String {
        let canonicalPath = ProjectSummary.canonicalURL(for: projectURL).path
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
                && (query.isEmpty || project.title.localizedCaseInsensitiveContains(query))
        }
        return sort.apply(to: filtered)
    }

    nonisolated static func recentProjects(
        _ projects: [ProjectSummary],
        excluding projectURL: URL?,
        limit: Int
    ) -> [ProjectSummary] {
        let others = projects.filter { !ProjectSummary.hasSameLocation(projectURL, $0.url) }
        let ordered = others.sorted {
            ($0.lastOpenedAt ?? $0.lastActivityAt) > ($1.lastOpenedAt ?? $1.lastActivityAt)
        }
        return Array(ordered.prefix(max(0, limit)))
    }
}
