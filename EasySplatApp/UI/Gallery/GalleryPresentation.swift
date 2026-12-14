import Darwin
import EasySplatCore
import Foundation
import os

struct GalleryCaption: Equatable {
    var lead: String
    var trailing: String?
    var statusSentence: String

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
        runPhase: String?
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

        let size = state == nil ? project.splatCount.map(splatCountText) : nil
        let spokenState = state == "Failed" ? lead : state ?? "Ready"
        let sentence: [String?] = [
            [spokenState, phase].compactMap { $0 }.joined(separator: ", "),
            project.titleDetail,
            project.lastActivityAt.formatted(date: .long, time: .omitted),
            size
        ]
        return GalleryCaption(
            lead: lead,
            trailing: project.titleDetail ?? size,
            statusSentence: sentence.compactMap { $0 }.joined(separator: ", ")
        )
    }

}

struct GalleryTileAction: Equatable {
    let title: String
    let isEnabled: Bool
    let refusal: String?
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

    nonisolated static func resolve(
        projectURL: URL,
        prefersThumbnail: Bool = false
    ) -> (source: GalleryPosterSource, isVerifiedPreview: Bool) {
        let preview = previewURL(projectURL: projectURL)
        var isDirectory: ObjCBool = false
        let hasPreview = FileManager.default.fileExists(atPath: preview.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
        if hasPreview, ProjectPoster.isShowable(for: projectURL) {
            // the thumbnail is written and stamped together with the preview
            return (.preview(prefersThumbnail ? ProjectPoster.urls(for: projectURL).thumbnail : preview), true)
        }
        if let frame = captureFrame(projectURL: projectURL) {
            return (.captureFrame(frame), false)
        }
        return (hasPreview ? .preview(preview) : .placeholder, false)
    }

    nonisolated static func fallbackMedia(projectURL: URL, input: InputSpec?) -> [URL] {
        let paths = ProjectPaths(root: projectURL)
        let ownVideos = (input?.videoFiles ?? []).compactMap { path -> URL? in
            if (path as NSString).isAbsolutePath { return nil }
            return try? paths.resolveProjectRelativePath(path)
        }
        return Array(ownVideos.prefix(1))
    }

    private struct FolderStamp: Equatable, Sendable {
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(_ url: URL) {
            var status = stat()
            guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
            inode = UInt64(status.st_ino)
            modifiedSeconds = status.st_mtimespec.tv_sec
            modifiedNanoseconds = status.st_mtimespec.tv_nsec
        }
    }

    private struct CaptureFrameEntry: Sendable {
        let stamps: [FolderStamp?]
        let frame: URL?
    }

    // a folder's mtime moves when a frame is added or removed, which is all that changes the pick
    private static let captureFrames = OSAllocatedUnfairLock(initialState: [URL: CaptureFrameEntry]())

    nonisolated static func captureFrame(projectURL: URL) -> URL? {
        let paths = ProjectPaths(root: projectURL)
        let folders = [paths.framesSelectedURL, paths.importedPhotosURL, paths.framesRawURL]
        let stamps = folders.map(FolderStamp.init)
        if let entry = captureFrames.withLock({ $0[projectURL] }), entry.stamps == stamps {
            return entry.frame
        }
        var frame: URL?
        for (folder, stamp) in zip(folders, stamps) where stamp != nil {
            frame = middleStill(in: folder)
            if frame != nil { break }
        }
        let entry = CaptureFrameEntry(stamps: stamps, frame: frame)
        captureFrames.withLock { $0[projectURL] = entry }
        return frame
    }

    nonisolated static func middleStill(in folder: URL) -> URL? {
        let stills = ((try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )) ?? []).filter { CaptureThumbnailLoader.isStillImage($0) && !$0.hasDirectoryPath }
        guard !stills.isEmpty else { return nil }
        let sorted = stills.sorted {
            $0.lastPathComponent.compare($1.lastPathComponent, options: [.numeric]) == .orderedAscending
        }
        return sorted[sorted.count / 2]
    }
}
