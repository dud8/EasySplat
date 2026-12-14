import Darwin
import Foundation
import EasySplatCore

// Finder copies share project.json and its UUID. An open editor belongs to one folder.
struct ProjectFolderID: Sendable, Hashable {
    private let device: dev_t
    private let inode: ino_t

    init?(at url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }

    func validate(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            throw ProjectMetadataStore.SaveError.projectChanged
        }
    }
}

struct ProjectReference: Sendable, Equatable {
    let id: UUID
    let folder: ProjectFolderID
    var output: SplatFileStamp? = nil

    func matchesOutput(at url: URL) -> Bool {
        guard let output else { return true }
        return SplatFileStamp(fileAt: ProjectPaths(root: url).outputSplatURL) == output
    }
}

struct ProjectSummary: Identifiable, Sendable, Equatable {
    let reference: ProjectReference
    var id: URL { selectionID }
    let selectionID: URL
    var title: String
    let url: URL
    let createdAt: Date
    let state: ProjectState
    let lastRunCompletedAt: Date
    let lastActivityAt: Date
    let stageTimings: [StageTimingRecord]
    let createToViewerReadySeconds: TimeInterval?
    let input: InputSpec?
    let requestedRunOptions: RequestedRunOptions?
    let lastOpenedAt: Date?
    var splatCount: Int? = nil
    var titleDetail: String?
    let rowAccessibilityID: String
    let actionAccessibilityID: String
    let posterFallback: [URL]

    var status: ProjectStatus {
        switch state {
        case .ready: .ready
        case .active, .runningElsewhere, .interrupted: .inProgress
        case .failed: .failed
        }
    }

    var hasPreviousResultHint: Bool {
        switch state {
        case .interrupted(let hint), .failed(_, let hint): hint
        case .ready, .active, .runningElsewhere: false
        }
    }

    var isActive: Bool {
        if case .active = state { return true }
        return false
    }

    var isInterrupted: Bool {
        if case .interrupted = state { return true }
        return false
    }

    var isRunningElsewhere: Bool {
        if case .runningElsewhere = state { return true }
        return false
    }

    var failedStage: PipelineStage? {
        if case .failed(let stage, _) = state { return stage }
        return nil
    }

    var menuTitle: String { titleDetail.map { "\(title) (\($0))" } ?? title }
}

extension ProjectSummary {
    static func canonicalURL(for url: URL) -> URL {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        return URL(filePath: resolved.path, directoryHint: .notDirectory)
    }

    static func hasSameLocation(_ first: URL?, _ second: URL) -> Bool {
        guard let first else { return false }
        // library urls carry a trailing slash, so compare plain paths before touching the disk
        return first == second || plainPath(first) == plainPath(second)
            || canonicalURL(for: first) == canonicalURL(for: second)
    }

    static func plainPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.utf8.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    var mostRecentUse: Date {
        max(lastOpenedAt ?? createdAt, lastActivityAt)
    }
}

enum ProjectListFilter: String, CaseIterable, Identifiable {
    case all
    case ready
    case inProgress
    case failed

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "All"
        case .ready: return "Ready"
        case .inProgress: return "In Progress"
        case .failed: return "Failed"
        }
    }

    func matches(_ project: ProjectSummary) -> Bool {
        switch self {
        case .all: return true
        case .ready: return project.status == .ready
        case .inProgress: return project.status == .inProgress
        case .failed: return project.status == .failed
        }
    }
}

enum ProjectListSort: String, CaseIterable, Identifiable {
    case createdNewest
    case lastActivityNewest
    case titleAlphabetical

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .createdNewest: return "Created"
        case .lastActivityNewest: return "Recent"
        case .titleAlphabetical: return "Name"
        }
    }

    func apply(to projects: [ProjectSummary]) -> [ProjectSummary] {
        switch self {
        case .createdNewest:
            return projects.sorted { $0.createdAt > $1.createdAt }
        case .lastActivityNewest:
            return projects.sorted { $0.mostRecentUse > $1.mostRecentUse }
        case .titleAlphabetical:
            return projects.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }
}

enum ProjectState: Sendable, Equatable {
    case ready
    case active
    case runningElsewhere
    case interrupted(hasPreviousResult: Bool)
    case failed(stage: PipelineStage?, hasPreviousResult: Bool)
}

enum ProjectStatus: String, Sendable {
    case ready
    case inProgress
    case failed
}
