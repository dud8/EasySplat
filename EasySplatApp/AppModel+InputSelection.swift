import Darwin
import EasySplatCore
import Foundation
import UniformTypeIdentifiers

enum InputSelectionMode: Equatable {
    case append
    case replace
}

struct InputImporterState {
    var isPresented = false
    private var pending: InputSelectionMode?

    mutating func present(_ mode: InputSelectionMode) {
        guard pending == nil else { return }
        pending = mode
        isPresented = true
    }

    mutating func consume() -> InputSelectionMode? {
        defer { pending = nil; isPresented = false }
        return pending
    }
}

struct DropURLLoadBatch: Equatable, Sendable {
    let urls: [URL]
    let failedProviderCount: Int

    init(urls: [URL], failedProviderCount: Int) {
        self.urls = urls
        self.failedProviderCount = max(0, failedProviderCount)
    }
}

struct DropURLLoadResult: Sendable {
    let index: Int
    let url: URL?

    init(index: Int, url: URL?, providerFailed: Bool = false) {
        self.index = index
        self.url = providerFailed ? nil : url
    }
}

enum CaptureItem: Hashable, Sendable {
    case photo(URL)
    case video(URL)
    case dataset

    var mediaURL: URL? {
        switch self {
        case .photo(let url), .video(let url): url
        case .dataset: nil
        }
    }
}

private struct StagedRemoval {
    var photoOrder: [URL]
    var videoOrder: [URL]
    var photos: Set<URL>
    var videos: Set<URL>
    var trims: [URL: VideoTrimRange]
    var dataset: PendingDataset?
    var draftTitle: String?
}

enum CameraChoice: CaseIterable, Hashable, Sendable {
    case automatic
    case singleStandardLens
    case singleFisheyeLens
    case mixed

    init(grouping: CameraGrouping, lens: LensProjection) {
        if grouping == .mixedCamerasOrLenses {
            self = .mixed
        } else if lens == .fisheye {
            self = .singleFisheyeLens
        } else if grouping == .sameCameraAndLens || lens == .perspective {
            self = .singleStandardLens
        } else {
            self = .automatic
        }
    }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .singleStandardLens: "Single standard lens"
        case .singleFisheyeLens: "Single fisheye lens"
        case .mixed: "Mixed cameras or lenses"
        }
    }

    var grouping: CameraGrouping {
        switch self {
        case .automatic: .automatic
        case .singleStandardLens, .singleFisheyeLens: .sameCameraAndLens
        case .mixed: .mixedCamerasOrLenses
        }
    }

    var lens: LensProjection {
        switch self {
        case .automatic, .mixed: .automatic
        case .singleStandardLens: .perspective
        case .singleFisheyeLens: .fisheye
        }
    }

    func names(grouping: CameraGrouping, lens: LensProjection) -> Bool {
        self.grouping == grouping && self.lens == lens
    }
}

extension AppModel {
    private static let supportedVideoExtensions: Set<String> = [
        "3gp", "avi", "m2ts", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "mts", "qt",
    ]
    nonisolated static let minimumRecommendedPhotos: Int = 12
    nonisolated static let untitledProjectTitle = "Untitled Splat"

    private enum SelectedInputKind: Hashable {
        case regularFile
        case directory
        case unsupported
    }

    private struct SelectedInputIdentity: Hashable {
        enum Storage: Hashable {
            case fileSystem(device: UInt64, inode: UInt64)
            case resolvedPath(String)
        }
        let kind: SelectedInputKind
        let storage: Storage
    }

    private struct ClassifiedInput {
        let kind: SelectedInputKind
        let identity: SelectedInputIdentity?
    }

    private struct SelectionCandidate {
        var videos: [URL]
        var photos: [URL]
        var dataset: PendingDataset?
        var splatOpenRequests: [URL]
        var warnings: [String] = []
        var acceptedInput = false
        var acceptedClaimRoots: Set<URL> = []
    }

    private struct ExpandedFolderMediaItem {
        let url: URL
        let identity: SelectedInputIdentity
    }

    private enum ExpandedFolder {
        case complete(images: [ExpandedFolderMediaItem], videos: [ExpandedFolderMediaItem], skippedCount: Int)
        case empty
        case unreadable
        case traversalLimitExceeded
    }

    func addInputs(urls: [URL]) {
        selectInputs(urls: urls, mode: .append)
    }

    func addDroppedInputs(_ batch: DropURLLoadBatch) {
        let projects = batch.urls.filter(AppDelegate.isProjectBundle)
        guard projects.count <= 1 else {
            actionFailure = .init(title: "Couldn’t open projects", message: AppDelegate.oneProjectMessage)
            return
        }
        let project = projects.first
        let otherURLs = batch.urls.filter { !AppDelegate.isProjectBundle($0) }
        let hasCaptureMedia = otherURLs.contains { !SplatFileType.isViewable($0) }
        let canOpenProject = workspaceRoute == .gallery || !hasPendingInputs
        let accepted: Bool
        if let project, !hasCaptureMedia, canOpenProject {
            if !otherURLs.isEmpty { selectInputs(urls: otherURLs, mode: .append) }
            accepted = openProjectBundle(at: project)
            if !accepted { selectionWarning = galleryRefusal ?? "Couldn’t open project" }
        } else {
            let startsNew = workspaceRoute == .gallery && hasCaptureMedia
            accepted = selectInputs(urls: batch.urls, mode: startsNew ? .replace : .append)
        }
        if batch.failedProviderCount > 0 {
            let feedback = Self.dropProviderFailureMessage(count: batch.failedProviderCount, addedReadableInput: accepted)
            selectionWarning = selectionWarning.map { "\($0)\n\(feedback)" } ?? feedback
        }
        if !accepted { showSelectionWarningIfNeeded() }
    }

    @discardableResult
    func selectInputs(urls: [URL], mode: InputSelectionMode) -> Bool {
        let priorClaims = inputAccess.snapshot()
        let priorSplatOpenRequests = splatOpenRequests
        let provisionalClaims = inputAccess.beginClaimBatch(
            urls,
            reusingCoverageFrom: mode == .append ? priorClaims : nil
        )
        var committedCapture = false
        var newlyQueuedSplatOpenRequests: [URL] = []
        var acceptedProvisionalRoots: Set<URL> = []
        defer {
            if committedCapture {
                presentStage()
                var selected = pendingPhotoURLs + pendingVideoURLs + splatOpenRequests
                if let pendingDataset { selected.append(pendingDataset.selectedURL) }
                inputAccess.releaseClaims(
                    in: provisionalClaims,
                    retainingExactRoots: Array(acceptedProvisionalRoots) + newlyQueuedSplatOpenRequests
                )
                let priorToKeep = mode == .replace ? priorSplatOpenRequests : selected
                inputAccess.releaseClaims(in: priorClaims, notCovering: priorToKeep)
            } else {
                inputAccess.releaseClaims(in: provisionalClaims, retainingExactRoots: newlyQueuedSplatOpenRequests)
            }
        }

        var candidate = SelectionCandidate(
            videos: mode == .append ? pendingVideoURLs : [],
            photos: mode == .append ? pendingPhotoURLs : [],
            dataset: mode == .append ? pendingDataset : nil,
            splatOpenRequests: splatOpenRequests
        )

        var queuedSplatPaths = Set(candidate.splatOpenRequests.map { $0.standardizedFileURL.path })
        for splat in urls where SplatFileType.isViewable(splat) {
            guard queuedSplatPaths.insert(splat.standardizedFileURL.path).inserted else { continue }
            candidate.splatOpenRequests.append(splat)
            newlyQueuedSplatOpenRequests.append(splat)
        }
        let media = urls.filter { !SplatFileType.isViewable($0) }
            .map { (url: $0, input: Self.classifyInput($0)) }
        let detectedDatasets = media.compactMap { detectDataset(at: $0.url, kind: $0.input.kind) }
            .sorted { $0.selectedURL.path < $1.selectedURL.path }

        if let existing = candidate.dataset {
            var warnings: [String] = []
            if !detectedDatasets.isEmpty {
                warnings.append("One dataset at a time. Kept \(existing.kind.displayName).")
            }
            if detectedDatasets.count < media.count {
                warnings.append("A dataset is selected. Remove it to add photos or videos.")
            }
            splatOpenRequests = candidate.splatOpenRequests
            selectionWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
            return false
        }

        if let winner = detectedDatasets.first {
            guard candidate.videos.isEmpty, candidate.photos.isEmpty else {
                splatOpenRequests = candidate.splatOpenRequests
                selectionWarning = "Start a new splat to use this dataset."
                return false
            }
            candidate.dataset = winner
            candidate.acceptedInput = true
            candidate.acceptedClaimRoots.insert(winner.selectedURL)
            if detectedDatasets.count < media.count {
                candidate.warnings.append("Only the dataset was added. Photos and videos need a separate splat.")
            }
            if detectedDatasets.count > 1 {
                candidate.warnings.append("One dataset at a time. Kept \(winner.kind.displayName).")
            }
        } else {
            var videoIDs = Set(candidate.videos.compactMap { Self.classifyInput($0).identity })
            var photoIDs = Set(candidate.photos.compactMap { Self.classifyInput($0).identity })
            var newVideos: [URL] = []
            var newPhotos: [URL] = []
            var ignoredCount = 0
            var ignoredSplatCount = 0
            var skippedCount = 0

            func admit(
                _ url: URL,
                identity: SelectedInputIdentity?,
                claimRoot: URL,
                into list: inout [URL],
                seen: inout Set<SelectedInputIdentity>
            ) {
                guard let identity else { return }
                candidate.acceptedInput = true
                guard seen.insert(identity).inserted else { return }
                list.append(url)
                candidate.acceptedClaimRoots.insert(claimRoot)
            }

            for (url, input) in media {
                if AppDelegate.isProjectBundle(url) {
                    ignoredCount += 1
                    continue
                }
                switch input.kind {
                case .directory:
                    switch Self.expandFolder(url) {
                    case let .complete(images, videos, skipped):
                        videos.forEach { admit($0.url, identity: $0.identity, claimRoot: url, into: &newVideos, seen: &videoIDs) }
                        images.forEach { admit($0.url, identity: $0.identity, claimRoot: url, into: &newPhotos, seen: &photoIDs) }
                        skippedCount += skipped
                    case .empty:
                        candidate.warnings.append("“\(url.lastPathComponent)” has no usable photos or videos.")
                    case .unreadable:
                        candidate.warnings.append("Couldn’t read all of “\(url.lastPathComponent)”, so none of it was added. Check its permissions.")
                    case .traversalLimitExceeded:
                        candidate.warnings.append("“\(url.lastPathComponent)” is too large to add. Choose a smaller folder.")
                    }
                case .regularFile:
                    if Self.isSupportedVideo(url) {
                        admit(url, identity: input.identity, claimRoot: url, into: &newVideos, seen: &videoIDs)
                    } else if Self.isSupportedImage(url) {
                        admit(url, identity: input.identity, claimRoot: url, into: &newPhotos, seen: &photoIDs)
                    } else {
                        ignoredCount += 1
                        if SplatFileType.isSplat(url) { ignoredSplatCount += 1 }
                    }
                case .unsupported:
                    ignoredCount += 1
                    if SplatFileType.isSplat(url) { ignoredSplatCount += 1 }
                }
            }

            candidate.videos.append(contentsOf: newVideos)
            candidate.photos.append(contentsOf: newPhotos)

            if ignoredCount > 0, ignoredSplatCount == ignoredCount {
                if skippedCount > 0 { candidate.warnings.append(Self.folderSkippedFilesMessage(count: skippedCount)) }
                let noun = ignoredCount == 1 ? "splat" : "splats"
                candidate.warnings.append("Ignored \(ignoredCount) \(noun). EasySplat opens .ply, .splat, and .spz files.")
            } else if ignoredCount > 0, newVideos.isEmpty, newPhotos.isEmpty, skippedCount == 0 {
                candidate.warnings.append(
                    ignoredCount == 1
                        ? "Ignored 1 file that isn’t a photo or video."
                        : "Ignored \(ignoredCount) files that aren’t photos or videos."
                )
            } else {
                skippedCount += ignoredCount
                if skippedCount > 0 { candidate.warnings.append(Self.folderSkippedFilesMessage(count: skippedCount)) }
            }
        }

        guard candidate.acceptedInput else {
            splatOpenRequests = candidate.splatOpenRequests
            selectionWarning = candidate.warnings.isEmpty ? nil : candidate.warnings.joined(separator: "\n")
            return false
        }

        if mode == .replace {
            guard !isNavigationLocked, flushPendingNotesSave() else { return false }
            if isRunActive { leaveActiveRunWorkspace() } else { reset() }
            captureWall.release()
            startNewCaptureDraft()
            viewState = .home
            pendingVideoTrims.removeAll()
        }
        if mode == .replace || candidate.dataset != pendingDataset {
            captureUndoManager?.removeAllActions(withTarget: self)
            draftTitle = nil
        }
        pendingVideoURLs = candidate.videos
        pendingPhotoURLs = candidate.photos
        pendingDataset = candidate.dataset
        splatOpenRequests = candidate.splatOpenRequests
        acceptedProvisionalRoots = candidate.acceptedClaimRoots

        if requestedRunOptions.inputOrdering == .continuous,
           let input = buildInputSpec(),
           !RunPlanResolver.supports(inputOrdering: .continuous, input: input) {
            requestedRunOptions.inputOrdering = .automatic
            candidate.warnings.append("Order is Automatic because photos and video can’t share one sequence.")
        }
        if let hint = lowPhotoCountWarning() { candidate.warnings.append(hint) }
        selectionWarning = candidate.warnings.isEmpty ? nil : candidate.warnings.joined(separator: "\n")
        committedCapture = true
        return true
    }

    func handleInputImporterResult(_ result: Result<[URL], any Error>, mode: InputSelectionMode, failureMessage: String) {
        switch result {
        case let .success(urls):
            if !selectInputs(urls: urls, mode: mode) { showSelectionWarningIfNeeded() }
        case let .failure(error):
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.Code.userCancelled.rawValue { return }
            selectionWarning = failureMessage
            showSelectionWarningIfNeeded()
        }
    }

    private func showSelectionWarningIfNeeded() {
        guard workspaceRoute != .stage || viewState != .home,
              let selectionWarning, actionFailure == nil else { return }
        actionFailure = .init(title: "Couldn’t add input", message: selectionWarning)
        self.selectionWarning = nil
    }

    private static func folderSkippedFilesMessage(count: Int) -> String {
        "Skipped \(count) unusable \(count == 1 ? "file" : "files")."
    }

    private static func dropProviderFailureMessage(count: Int, addedReadableInput: Bool) -> String {
        let item = count == 1 ? "item" : "items"
        return addedReadableInput
            ? "\(count) dropped \(item) couldn’t be opened."
            : "Couldn’t read \(count) dropped \(item). Try choosing them instead."
    }

    private func lowPhotoCountWarning() -> String? {
        guard pendingVideoURLs.isEmpty else { return nil }
        let count = pendingPhotoURLs.count
        guard count > 0, count < Self.minimumRecommendedPhotos else { return nil }
        if count < RunPlanResolver.minimumReconstructionImageCount {
            return "Add at least \(RunPlanResolver.minimumReconstructionImageCount) photos from different viewpoints."
        }
        return "\(Self.minimumRecommendedPhotos) or more photos work best."
    }

    private func detectDataset(at url: URL, kind: SelectedInputKind) -> PendingDataset? {
        guard !AppDelegate.isProjectBundle(url) else { return nil }
        switch kind {
        case .directory:
            guard (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage != true,
                  let detection = DatasetSniffer.detect(at: url) else { return nil }
            return PendingDataset(kind: detection.kind, selectedURL: url, resolvedRoot: detection.root, isZip: false, imageCount: nil)
        case .regularFile:
            guard url.pathExtension.lowercased() == "zip",
                  let detection = DatasetSniffer.detectInZip(at: url) else { return nil }
            return PendingDataset(kind: detection.kind, selectedURL: url, resolvedRoot: url, isZip: true, imageCount: nil)
        case .unsupported:
            return nil
        }
    }

    private static func classifyInput(_ url: URL) -> ClassifiedInput {
        guard url.isFileURL else { return ClassifiedInput(kind: .unsupported, identity: nil) }
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { $0.map { Darwin.lstat($0, &st) } ?? -1 }
        if rc == 0 {
            let kindFlag = st.st_mode & S_IFMT
            if kindFlag == S_IFLNK { return ClassifiedInput(kind: .unsupported, identity: nil) }
            let kind: SelectedInputKind = kindFlag == S_IFREG ? .regularFile : (kindFlag == S_IFDIR ? .directory : .unsupported)
            guard kind != .unsupported else { return ClassifiedInput(kind: .unsupported, identity: nil) }
            return ClassifiedInput(
                kind: kind,
                identity: SelectedInputIdentity(kind: kind, storage: .fileSystem(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino)))
            )
        }
        guard url.hasDirectoryPath else { return ClassifiedInput(kind: .unsupported, identity: nil) }
        let resolvedPath = url.standardizedFileURL.resolvingSymlinksInPath().path
        return ClassifiedInput(kind: .directory, identity: SelectedInputIdentity(kind: .directory, storage: .resolvedPath(resolvedPath)))
    }

    private static func isSupportedVideo(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedVideoExtensions.contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    static func isSupportedImage(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return PhotoInputPreflight.supportsContentType(type)
    }

    private static func expandFolder(_ folder: URL) -> ExpandedFolder {
        let root = folder.standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey, .isPackageKey, .nameKey]
        let resourceKeys = Set(keys)
        guard let rootValues = try? root.resourceValues(forKeys: resourceKeys),
              rootValues.isRegularFile == false, rootValues.isDirectory == true else {
            return .unreadable
        }
        if rootValues.isSymbolicLink == true || rootValues.isHidden == true || rootValues.isPackage == true {
            return .empty
        }

        var hadError = false
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in hadError = true; return false }
        ) else {
            return .unreadable
        }

        let excludedProjectDirs: Set<String> = FileManager.default.fileExists(atPath: root.appendingPathComponent("project.json").path)
            ? ["Frames", "SfM", "Training", "Output", "Logs"]
            : []

        var images: [ExpandedFolderMediaItem] = []
        var videos: [ExpandedFolderMediaItem] = []
        var skipped = 0
        var visited = 0

        while let url = enumerator.nextObject() as? URL {
            if visited >= 50_000 || enumerator.level > 64 {
                enumerator.skipDescendants()
                return .traversalLimitExceeded
            }
            visited += 1
            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  let isRegular = values.isRegularFile,
                  let isDir = values.isDirectory,
                  !(isRegular && isDir) else {
                return .unreadable
            }
            if values.isHidden == true || values.isSymbolicLink == true || values.isPackage == true || AppDelegate.isProjectBundle(url) {
                if isDir { enumerator.skipDescendants() }
                continue
            }
            if isDir {
                if !excludedProjectDirs.isEmpty,
                   url.deletingLastPathComponent().standardizedFileURL == root,
                   let name = values.name,
                   excludedProjectDirs.contains(name) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard isRegular else { continue }
            if isSupportedVideo(url) {
                guard let id = classifyInput(url).identity else { return .unreadable }
                videos.append(ExpandedFolderMediaItem(url: url, identity: id))
            } else if isSupportedImage(url) {
                guard let id = classifyInput(url).identity else { return .unreadable }
                images.append(ExpandedFolderMediaItem(url: url, identity: id))
            } else {
                skipped += 1
            }
        }
        if hadError { return .unreadable }
        guard !images.isEmpty || !videos.isEmpty else { return .empty }
        images.sort { $0.url.path < $1.url.path }
        videos.sort { $0.url.path < $1.url.path }
        return .complete(images: images, videos: videos, skippedCount: skipped)
    }

    var stagedVideoTrims: [VideoTrimRange?] {
        pendingVideoURLs.map { pendingVideoTrims[$0] }
    }

    func setTrim(_ range: VideoTrimRange?, forVideo url: URL, undoManager: UndoManager? = nil) {
        guard viewState == .home, pendingVideoURLs.contains(url), pendingVideoTrims[url] != range else { return }
        let previous = pendingVideoTrims[url]
        pendingVideoTrims[url] = range
        selectionWarning = lowPhotoCountWarning()
        guard let undoManager else { return }
        captureUndoManager = undoManager
        undoManager.registerUndo(withTarget: self) { [weak undoManager] model in
            MainActor.assumeIsolated { model.setTrim(previous, forVideo: url, undoManager: undoManager) }
        }
        undoManager.setActionName("Trim")
    }

    var stagedTrimRefusal: String? {
        for url in pendingVideoURLs {
            guard let trim = pendingVideoTrims[url] else { continue }
            if !trim.isValid(durationSeconds: .greatestFiniteMagnitude) {
                return "Keep at least \(Int(VideoTrimRange.minimumKeptSeconds)) seconds of \(url.lastPathComponent)."
            }
        }
        return nil
    }

    func removeStagedItems(_ items: Set<CaptureItem>, undoManager: UndoManager? = nil) {
        guard viewState == .home else { return }
        let photos = pendingPhotoURLs.filter { items.contains(.photo($0)) }
        let videos = pendingVideoURLs.filter { items.contains(.video($0)) }
        let dataset = items.contains(.dataset) ? pendingDataset : nil
        guard !photos.isEmpty || !videos.isEmpty || dataset != nil else { return }
        let removedVideos = Set(videos)
        let removal = StagedRemoval(
            photoOrder: pendingPhotoURLs,
            videoOrder: pendingVideoURLs,
            photos: Set(photos),
            videos: removedVideos,
            trims: pendingVideoTrims.filter { removedVideos.contains($0.key) },
            dataset: dataset,
            draftTitle: draftTitle
        )
        let claimsBefore = undoManager == nil ? [] : inputAccess.claimed
        if !photos.isEmpty { pendingPhotoURLs.removeAll { removal.photos.contains($0) } }
        if !videos.isEmpty { pendingVideoURLs.removeAll { removal.videos.contains($0) } }
        if dataset != nil { pendingDataset = nil }
        selectionWarning = lowPhotoCountWarning()
        forgetDraftTitleWithoutInput()
        pruneInputAccess()

        guard let undoManager else { return }
        captureUndoManager = undoManager
        let stillClaimed = Set(inputAccess.claimed.map(\.standardizedFileURL.path))
        let released = claimsBefore.filter { !stillClaimed.contains($0.standardizedFileURL.path) }
        undoManager.registerUndo(withTarget: self) { [weak undoManager] model in
            MainActor.assumeIsolated { model.restore(removal, claiming: released, undoManager: undoManager) }
        }
        undoManager.setActionName(Self.removalActionName(photos: photos.count, videos: videos.count, dataset: dataset != nil))
    }

    private func restore(_ removal: StagedRemoval, claiming released: [URL], undoManager: UndoManager?) {
        guard viewState == .home, pendingDataset == nil else { return }
        let wasEmpty = pendingPhotoURLs.isEmpty && pendingVideoURLs.isEmpty
        if removal.dataset != nil, !wasEmpty { return }
        _ = inputAccess.beginClaimBatch(released, reusingCoverageFrom: inputAccess.snapshot())
        defer { pruneInputAccess() }
        var restored: Set<CaptureItem> = []
        var restoredPhotoCount = 0
        var restoredVideoCount = 0
        if let dataset = removal.dataset {
            pendingDataset = dataset
            restored.insert(.dataset)
        } else {
            let photos = Self.restoring(removal.photos, in: pendingPhotoURLs, previousOrder: removal.photoOrder)
            if !photos.additions.isEmpty { pendingPhotoURLs = photos.urls }
            restored.formUnion(photos.additions.map(CaptureItem.photo))
            restoredPhotoCount = photos.additions.count
            let videos = Self.restoring(removal.videos, in: pendingVideoURLs, previousOrder: removal.videoOrder)
            if !videos.additions.isEmpty { pendingVideoURLs = videos.urls }
            for url in videos.additions { pendingVideoTrims[url] = removal.trims[url] }
            restored.formUnion(videos.additions.map(CaptureItem.video))
            restoredVideoCount = videos.additions.count
        }
        guard !restored.isEmpty else { return }
        if wasEmpty, draftTitle == nil { draftTitle = removal.draftTitle }
        selectionWarning = lowPhotoCountWarning()
        presentStage()
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] model in
            MainActor.assumeIsolated { model.removeStagedItems(restored, undoManager: undoManager) }
        }
        undoManager?.setActionName(Self.removalActionName(photos: restoredPhotoCount, videos: restoredVideoCount, dataset: removal.dataset != nil))
    }

    private static func restoring(
        _ removed: Set<URL>,
        in current: [URL],
        previousOrder: [URL]
    ) -> (urls: [URL], additions: [URL]) {
        guard !removed.isEmpty else { return (current, []) }
        let currentURLs = Set(current)
        var identities = Set(current.compactMap { classifyInput($0).identity })
        let additions = previousOrder.filter { url in
            guard removed.contains(url), !currentURLs.contains(url) else { return false }
            return classifyInput(url).identity.map { identities.insert($0).inserted } ?? true
        }
        guard !additions.isEmpty else { return (current, []) }
        let previousURLs = Set(previousOrder)
        let restoredURLs = currentURLs.union(additions)
        return (previousOrder.filter(restoredURLs.contains) + current.filter { !previousURLs.contains($0) }, additions)
    }

    nonisolated static func removalActionName(photos: Int, videos: Int, dataset: Bool) -> String {
        let kinds = (photos > 0 ? 1 : 0) + (videos > 0 ? 1 : 0) + (dataset ? 1 : 0)
        if kinds > 1 { return "Remove \(photos + videos + (dataset ? 1 : 0)) Items" }
        if dataset { return "Remove Dataset" }
        if videos > 0 { return videos == 1 ? "Remove Video" : "Remove \(videos) Videos" }
        return photos == 1 ? "Remove Photo" : "Remove \(photos) Photos"
    }

    func pruneInputAccess() {
        var selected = pendingPhotoURLs + pendingVideoURLs + splatOpenRequests
        if let pendingDataset { selected.append(pendingDataset.selectedURL) }
        inputAccess.releaseRootsNotCovering(selected)
    }

    func clearPendingInputs() {
        captureUndoManager?.removeAllActions(withTarget: self)
        if isRunActive, let currentProjectURL, captureWall.snapshot?.items == stagedCaptureWallItems {
            captureWall.hold(for: currentProjectURL)
        } else if !isRunActive || !captureWall.isHeld {
            captureWall.release()
        }
        pendingVideoURLs = []
        pendingPhotoURLs = []
        pendingDataset = nil
        selectionWarning = nil
        draftTitle = nil
        inputAccess.releaseAll()
        startNewCaptureDraft()
    }

    private func startNewCaptureDraft() {
        draftID = UUID()
        requestedRunOptions = RequestedRunOptions(
            detailProfile: defaultDetailProfile, resourcePolicy: defaultResourcePolicy
        )
    }

    func buildInputSpec() -> InputSpec? {
        if let pendingDataset {
            return .dataset(kind: pendingDataset.kind, imagesFolder: pendingDataset.resolvedRoot.path)
        }
        let videos = pendingVideoURLs
        let photosFolder = nominalPhotosFolderPath(for: pendingPhotoURLs)
        if !videos.isEmpty, let photosFolder { return .mixed(videos: videos.map(\.path), photosFolder: photosFolder) }
        if !videos.isEmpty { return .video(files: videos.map(\.path)) }
        if let photosFolder { return .photos(folder: photosFolder) }
        return nil
    }

    private func nominalPhotosFolderPath(for photos: [URL]) -> String? {
        guard let first = photos.first else { return nil }
        guard photos.count > 1 else { return first.deletingLastPathComponent().path }
        let lists = photos.map { $0.deletingLastPathComponent().standardizedFileURL.pathComponents }
        let shortest = lists.map(\.count).min() ?? 0
        var shared: [String] = []
        for i in 0..<shortest {
            let component = lists[0][i]
            guard lists.allSatisfy({ $0[i] == component }) else { break }
            shared.append(component)
        }
        return shared.count > 1 ? NSString.path(withComponents: shared) : first.deletingLastPathComponent().path
    }

    func projectTitle(for input: InputSpec) -> String {
        if let typed = draftTitle.flatMap(Self.normalizedDraftTitle) { return typed }
        return Self.presentableTitle(derivedTitle(for: input))
    }

    var suggestedDraftTitle: String {
        buildInputSpec().map { Self.presentableTitle(derivedTitle(for: $0)) } ?? Self.untitledProjectTitle
    }

    nonisolated static func normalizedDraftTitle(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated static func presentableTitle(_ derived: String) -> String {
        isCameraGeneratedName(derived) ? untitledProjectTitle : derived
    }

    nonisolated static func isCameraGeneratedName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? cameraNamePattern.wholeMatch(in: trimmed)) != nil else { return false }
        return trimmed.filter(\.isNumber).count >= 3
    }

    nonisolated(unsafe) private static let cameraNamePattern = #/(?i)(?:IMG|IMG_E|DSC|DSCF|DSCN|_DSC|MVI|MOV|VID|PXL|GOPR|GOPRO|GH|GX|DJI|PANO|CIMG|SAM|WP|PIC|P|Screen Recording|Screenshot)?[ _-]*\d[\d _.\-]*(?:\.MP|~\d+| ?\(\d+\)| copy)?/#

    private func forgetDraftTitleWithoutInput() {
        if pendingVideoURLs.isEmpty, pendingPhotoURLs.isEmpty, pendingDataset == nil { draftTitle = nil }
    }

    private func derivedTitle(for input: InputSpec) -> String {
        if input.isDataset, let source = input.photosFolder {
            return URL(fileURLWithPath: source).deletingPathExtension().lastPathComponent
        }
        if let firstVideo = input.videoFiles.first {
            return URL(fileURLWithPath: firstVideo).deletingPathExtension().lastPathComponent
        }
        if let photosFolder = input.photosFolder {
            return URL(fileURLWithPath: photosFolder).lastPathComponent
        }
        return "Project"
    }

    var cameraChoice: CameraChoice {
        get { CameraChoice(grouping: requestedRunOptions.cameraGrouping, lens: requestedRunOptions.lensProjection) }
        set {
            guard newValue != cameraChoice else { return }
            requestedRunOptions.cameraGrouping = newValue.grouping
            requestedRunOptions.lensProjection = newValue.lens
        }
    }

    var stagedOptionsSummary: String? {
        HomeView.optionsSummary(
            options: requestedRunOptions,
            isDataset: pendingDataset != nil,
            hasPhotos: !pendingPhotoURLs.isEmpty,
            defaultResourcePolicy: defaultResourcePolicy
        )
    }

    func resetCaptureOptions() {
        requestedRunOptions = HomeView.automaticOptions(keeping: requestedRunOptions, resourcePolicy: defaultResourcePolicy)
    }

    func applyDefaultResourcePolicy(_ policy: ResourcePolicy) {
        let clamped = AppPreferences.clampedPerformance(policy, memoryGB: hardwareProfile.memoryGB)
        if requestedRunOptions.resourcePolicy == defaultResourcePolicy, requestedRunOptions.resourcePolicy != clamped {
            requestedRunOptions.resourcePolicy = clamped
        }
        if defaultResourcePolicy != clamped { defaultResourcePolicy = clamped }
    }
}
