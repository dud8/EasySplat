import EasySplatCore
import SwiftUI

struct RunCaptureWall: View {
    private enum FallbackState {
        case idle(sawStagedInput: Bool)
        case loaded(items: CaptureWallItems, sawStagedInput: Bool)

        var sawStagedInput: Bool {
            switch self {
            case .idle(let seen), .loaded(_, let seen): seen
            }
        }

        var items: CaptureWallItems? {
            if case .loaded(let items, _) = self { return items }
            return nil
        }
    }

    @EnvironmentObject private var model: AppModel
    @State private var projectStore = CaptureWallStore()
    @State private var fallback: FallbackState = .idle(sawStagedInput: false)

    private struct ProjectSource: Hashable {
        var projectURL: URL
        var videoFiles: [String]
        var photosFolder: String?
        var photosName: String?
        var isDataset: Bool
    }

    private var projectSource: ProjectSource? {
        guard let projectURL = model.currentProjectURL, let input = model.currentInput else { return nil }
        return ProjectSource(
            projectURL: projectURL,
            videoFiles: input.videoFiles,
            photosFolder: input.photosFolder,
            photosName: model.runPhotosFolderName,
            isDataset: input.isDataset
        )
    }

    private var heldWall: CaptureWallStore.Snapshot? {
        Self.heldWall(
            store: model.captureWall,
            projectURL: model.currentProjectURL,
            staged: stagedForThisRun,
            sawStagedInput: fallback.sawStagedInput
        )
    }

    private var stagedForThisRun: CaptureWallItems {
        Self.stagedForRun(
            model.stagedCaptureWallItems,
            origin: model.currentRunOrigin,
            projectURL: model.currentProjectURL
        )
    }

    static func stagedForRun(
        _ staged: CaptureWallItems,
        origin: AppModel.RunOrigin,
        projectURL: URL?
    ) -> CaptureWallItems {
        origin == .fresh && projectURL == nil ? staged : CaptureWallItems()
    }

    static func heldWall(
        store: CaptureWallStore,
        projectURL: URL?,
        staged: CaptureWallItems,
        sawStagedInput: Bool
    ) -> CaptureWallStore.Snapshot? {
        guard let snapshot = store.snapshot else { return nil }
        if store.isHeld {
            guard store.isHeld(for: projectURL) else { return nil }
            let needsOriginals = !snapshot.items.videos.isEmpty || snapshot.items.dataset != nil
            return needsOriginals && !sawStagedInput ? nil : snapshot
        }
        return !staged.isEmpty && snapshot.items == staged ? snapshot : nil
    }

    var body: some View {
        Group {
            if let held = heldWall {
                CaptureWall(items: held.items, store: model.captureWall, frozen: held)
            } else {
                CaptureWall(items: fallbackItems, store: projectStore)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            if !stagedForThisRun.isEmpty {
                switch fallback {
                case .idle: fallback = .idle(sawStagedInput: true)
                case .loaded(let items, _): fallback = .loaded(items: items, sawStagedInput: true)
                }
            }
        }
        .onDisappear {
            if !ProcessingView.showsWall(stage: model.stage), model.captureWall.isHeld(for: model.currentProjectURL) {
                model.captureWall.release()
            }
        }
        .task(id: heldWall == nil ? projectSource : nil) {
            guard heldWall == nil, let source = projectSource, let input = model.currentInput else { return }
            fallback = .idle(sawStagedInput: fallback.sawStagedInput)
            let loaded = await Task.detached(priority: .utility) {
                Self.projectItems(input: input, projectURL: source.projectURL, photosName: source.photosName)
            }.value
            guard !Task.isCancelled else { return }
            fallback = .loaded(items: loaded, sawStagedInput: fallback.sawStagedInput)
        }
    }

    private var fallbackItems: CaptureWallItems {
        let staged = stagedForThisRun
        if !staged.isEmpty { return staged }
        return fallback.items ?? CaptureWallItems()
    }

    nonisolated static func projectItems(
        input: InputSpec,
        projectURL: URL,
        photosName: String? = nil
    ) -> CaptureWallItems {
        let paths = ProjectPaths(root: projectURL)
        func resolve(_ path: String) -> URL? {
            if (path as NSString).isAbsolutePath { return URL(fileURLWithPath: path) }
            return try? paths.resolveProjectRelativePath(path)
        }
        if case .dataset(let kind, let imagesFolder) = input {
            let folder = resolve(imagesFolder)
            return CaptureWallItems(dataset: CaptureWallItems.Dataset(
                name: kind.displayName,
                imageDirectories: folder.map { [$0] },
                imageCount: folder.map { CaptureThumbnailLoader.stillImages(in: $0).count }
            ))
        }
        let metadata = try? ProjectMetadataStore.load(from: paths.metadataURL)
        let originalNames = metadata.map(videoDisplayNames) ?? [:]
        let trims = Dictionary(
            (metadata?.videoInputReceipts ?? []).compactMap { receipt in
                receipt.trim.map { (receipt.projectRelativePath, $0.range) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        let videos = input.videoFiles.compactMap { path in
            resolve(path).map {
                CaptureWallItems.Video(url: $0, name: originalNames[path] ?? $0.lastPathComponent, trim: trims[path])
            }
        }
        let photos = input.photosFolder.flatMap(resolve).map(CaptureThumbnailLoader.stillImages(in:)) ?? []
        let name = photosName ?? metadata?.viewerPreferences.photosFolderName
        return CaptureWallItems(videos: videos, photos: photos, photosName: photos.isEmpty ? nil : name)
    }

    nonisolated static func videoDisplayNames(projectURL: URL) -> [String: String] {
        let metadataURL = ProjectPaths(root: projectURL).metadataURL
        return (try? ProjectMetadataStore.load(from: metadataURL)).map(videoDisplayNames) ?? [:]
    }

    nonisolated static func videoDisplayNames(_ metadata: ProjectMetadata) -> [String: String] {
        guard let receipts = metadata.videoInputReceipts else {
            return [:]
        }
        return Dictionary(
            receipts.map { ($0.projectRelativePath, $0.safeDisplayName) },
            uniquingKeysWith: { first, _ in first }
        )
    }
}
