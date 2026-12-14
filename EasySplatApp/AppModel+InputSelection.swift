import Darwin
import EasySplatCore
import Foundation
import UniformTypeIdentifiers

enum InputSelectionMode: Equatable {
    case append
    case replace
}

struct InputImporterState {
    static let contentTypes: [UTType] = [.folder, .image, .movie, .video, .mpeg4Movie, .quickTimeMovie, .zip]

    private(set) var mode: InputSelectionMode?

    var isPresented: Bool {
        get { mode != nil }
        set { if !newValue { mode = nil } }
    }

    mutating func present(_ mode: InputSelectionMode) {
        guard self.mode == nil else { return }
        self.mode = mode
    }

    mutating func consume() -> InputSelectionMode? {
        defer { mode = nil }
        return mode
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
    var identities: [URL: AppModel.SelectedInputIdentity]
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
    nonisolated private static let supportedVideoExtensions: Set<String> = [
        "3gp", "avi", "m2ts", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "mts", "qt",
    ]
    // answered without a UTType lookup; anything else still asks PhotoInputPreflight
    nonisolated private static let knownImageExtensions: Set<String> = [
        "heic", "heif", "jpeg", "jpg", "png", "tif", "tiff",
    ]
    // past this many dropped items even the lstat per item belongs off the main actor
    nonisolated private static let backgroundScanItemThreshold = 32
    nonisolated static let minimumRecommendedPhotos: Int = 12
    nonisolated static let untitledProjectTitle = "Untitled Splat"
    nonisolated static let maximumTitleLength = 120

    enum SelectedInputKind: Hashable, Sendable {
        case regularFile
        case directory
        case unsupported
    }

    struct SelectedInputIdentity: Hashable, Sendable {
        enum Storage: Hashable, Sendable {
            case fileSystem(device: UInt64, inode: UInt64)
            case resolvedPath(String)
        }
        let kind: SelectedInputKind
        let storage: Storage
    }

    private struct ClassifiedInput: Sendable {
        let kind: SelectedInputKind
        let identity: SelectedInputIdentity?
    }

    private struct SelectionCandidate: Sendable {
        var videos: [URL]
        var photos: [URL]
        var dataset: PendingDataset?
        var warnings: [String] = []
        var acceptedInput = false
        var acceptedClaimRoots: Set<URL> = []
    }

    private struct ExpandedFolderMediaItem: Sendable {
        let url: URL
        let identity: SelectedInputIdentity
    }

    private enum ExpandedFolder: Sendable {
        case complete(images: [ExpandedFolderMediaItem], videos: [ExpandedFolderMediaItem], skippedCount: Int)
        case empty
        case unreadable
        case traversalLimitExceeded
        case cancelled
    }

    private enum MediaKind: Sendable {
        case video
        case image
        case other
    }

    // what the file system said about one selection; the staged state it lands in is read at commit
    private struct ScannedMedia: Sendable {
        let url: URL
        let identity: SelectedInputIdentity?
        let claimRoot: URL
        let isVideo: Bool
    }

    private struct ScanResult: Sendable {
        var mediaCount = 0
        var detectedDatasets: [PendingDataset] = []
        var media: [ScannedMedia] = []
        var warnings: [String] = []
        var ignoredCount = 0
        var ignoredSplatCount = 0
        var skippedCount = 0
    }

    // where the person was when a background selection was asked for
    struct InputPlace: Equatable {
        let route: WorkspaceRoute
        let capturing: Bool
        let projectURL: URL?
        let draftID: UUID
    }

    // a background selection still reading; its claims stay held and its place is checked when it lands.
    // an import's place follows commits ahead of it, never the person: once they go elsewhere it stays left.
    // new splat's never moves
    @MainActor
    final class InputScanGate {
        private var isOpen = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                }
            }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let pending = continuations
            continuations.removeAll()
            for continuation in pending { continuation.resume() }
        }
    }

    enum InputScanTracking: Equatable {
        case pinnedToOrigin(InputPlace)
        case following(InputPlace)
        case leftOrigin

        var isPinnedToOrigin: Bool {
            if case .pinnedToOrigin = self { return true }
            return false
        }

        var origin: InputPlace? {
            switch self {
            case .pinnedToOrigin(let place), .following(let place): place
            case .leftOrigin: nil
            }
        }
    }

    struct InputScan {
        let task: Task<Void, Never>
        let gate: InputScanGate
        let claims: SecurityScopedAccess.ClaimBatch
        var tracking: InputScanTracking
    }

    private struct SelectionClaims {
        let media: [URL]
        let prior: SecurityScopedAccess.ClaimSnapshot
        let provisional: SecurityScopedAccess.ClaimBatch
        let priorSplatOpenRequests: [URL]
        let newlyQueuedSplatOpenRequests: [URL]
    }

    private enum SelectionStart {
        case finished(accepted: Bool)
        case scanning

        var accepted: Bool {
            switch self {
            case .finished(let accepted): accepted
            case .scanning: true
            }
        }
    }

    func addInputs(urls: [URL]) {
        selectInputs(urls: urls, mode: .append)
    }

    // true also means "reading in the background"; that commit raises its own warning
    func openCaptureInputs(_ urls: [URL]) -> Bool {
        startCaptureInputs(urls) { [weak self] accepted in
            if !accepted { self?.showSelectionWarningIfNeeded() }
        }.accepted
    }

    private func startCaptureInputs(
        _ urls: [URL],
        onBackgroundCommit: @escaping @MainActor @Sendable (Bool) -> Void
    ) -> SelectionStart {
        startSelection(urls: urls, mode: nil, onBackgroundCommit: onBackgroundCommit)
    }

    // Only New Splat replaces a draft, even when the gallery covers it.
    private var addsToDraft: Bool {
        hasPendingInputs || (workspaceRoute == .stage && viewState == .home)
    }

    private var currentInputPlace: InputPlace {
        InputPlace(
            route: workspaceRoute,
            capturing: workspaceRoute == .stage && viewState == .home,
            projectURL: currentProjectURL,
            draftID: draftID
        )
    }

    // no mode: add to the draft, or start one when there's nothing to add to
    private func startSelection(
        urls: [URL],
        mode: InputSelectionMode?,
        onBackgroundCommit: @escaping @MainActor @Sendable (Bool) -> Void
    ) -> SelectionStart {
        // a scan in flight keeps later selections behind it, even small ones
        guard isScanningInputs || Self.needsBackgroundScan(urls) else {
            return .finished(accepted: selectInputs(urls: urls, mode: mode ?? (addsToDraft ? .append : .replace)))
        }
        selectInputsInBackground(urls: urls, isNewSplat: mode == .replace, onCommit: onBackgroundCommit)
        return .scanning
    }

    var captureDropHandler: @MainActor @Sendable (DropURLLoadBatch) -> Void {
        { [weak self, draftID] batch in
            guard let self, self.draftID == draftID, self.workspaceRoute == .stage,
                  self.viewState == .home, !self.isNavigationLocked else { return }
            self.addDroppedInputs(batch)
        }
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
        let failedProviderCount = batch.failedProviderCount
        if let project {
            guard !hasCaptureMedia else {
                actionFailure = .init(title: "Couldn’t open projects", message: AppDelegate.separateProjectMessage)
                return
            }
            if !otherURLs.isEmpty { selectInputs(urls: otherURLs, mode: .append) }
            let accepted = openProjectBundle(at: project)
            if !accepted { selectionWarning = galleryRefusal ?? "Couldn’t open project" }
            finishDroppedInputs(failedProviderCount: failedProviderCount, accepted: accepted)
            return
        }
        let start = startCaptureInputs(batch.urls) { [weak self] accepted in
            self?.finishDroppedInputs(failedProviderCount: failedProviderCount, accepted: accepted)
        }
        if case .finished(let accepted) = start {
            finishDroppedInputs(failedProviderCount: failedProviderCount, accepted: accepted)
        }
    }

    private func finishDroppedInputs(failedProviderCount: Int, accepted: Bool) {
        if failedProviderCount > 0 {
            let feedback = Self.dropProviderFailureMessage(count: failedProviderCount, addedReadableInput: accepted)
            selectionWarning = selectionWarning.map { "\($0)\n\(feedback)" } ?? feedback
        }
        if !accepted { showSelectionWarningIfNeeded() }
    }

    @discardableResult
    func selectInputs(urls: [URL], mode: InputSelectionMode) -> Bool {
        let claims = beginSelection(urls: urls, reusingCoverage: mode == .append)
        let scan = Self.scanSelection(
            urls: claims.media,
            expandsFolders: mode == .replace || pendingDataset == nil,
            cancellable: false
        )
        return commitSelection(scan, mode: mode, claims: claims)
    }

    // security-scoped access has to start here, before anything reads the files
    private func beginSelection(urls: [URL], reusingCoverage: Bool) -> SelectionClaims {
        // claims of scans still reading are theirs alone: never coverage for this batch, never released by its commit
        let prior = inputAccess.snapshot(
            excluding: inputScansInFlight.values.map(\.claims) + supersededInputScans.values.map(\.claims)
        )
        let priorSplatOpenRequests = splatOpenRequests
        let provisional = inputAccess.beginClaimBatch(urls, reusingCoverageFrom: reusingCoverage ? prior : nil)
        var newlyQueued: [URL] = []
        var queuedSplatPaths = Set(priorSplatOpenRequests.map { $0.standardizedFileURL.path })
        for splat in urls where SplatFileType.isViewable(splat) {
            guard queuedSplatPaths.insert(splat.standardizedFileURL.path).inserted else { continue }
            newlyQueued.append(splat)
        }
        if !newlyQueued.isEmpty { splatOpenRequests += newlyQueued }
        return SelectionClaims(
            media: urls.filter { !SplatFileType.isViewable($0) },
            prior: prior,
            provisional: provisional,
            priorSplatOpenRequests: priorSplatOpenRequests,
            newlyQueuedSplatOpenRequests: newlyQueued
        )
    }

    private func abandonSelection(_ claims: SelectionClaims) {
        inputAccess.releaseClaims(
            in: claims.provisional,
            retainingExactRoots: claims.newlyQueuedSplatOpenRequests,
            keepingCoverOf: stagedAccessURLs
        )
    }

    private func selectInputsInBackground(
        urls: [URL],
        isNewSplat: Bool,
        onCommit: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        // claims of its own: whether it adds to the draft or replaces it is only known when it lands
        let claims = beginSelection(urls: urls, reusingCoverage: false)
        let media = claims.media
        // and every grant it reads through, the draft's too, stays open until then
        let pin = inputAccess.pin(coverageOf: media)
        // selections land in the order they were asked for. new splat lands once read and drops
        // whatever still reads ahead of it, so a rejected one discards nothing
        let ahead = isNewSplat ? [] : inputScansInFlight.values.map(\.gate)
        let gate = InputScanGate()
        inputScanGeneration &+= 1
        let id = inputScanGeneration
        let task = Task<Void, Never> { [weak self] in
            defer { gate.open() }
            let scan = Task.detached(priority: .userInitiated) {
                AppModel.scanSelection(urls: media, expandsFolders: true, cancellable: true)
            }
            let result = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            if !Task.isCancelled {
                for prior in ahead {
                    guard !Task.isCancelled else { break }
                    await prior.wait()
                }
            }
            self?.landInputScan(
                id, result: result, isNewSplat: isNewSplat, claims: claims, pin: pin,
                cancelled: Task.isCancelled, onCommit: onCommit
            )
        }
        let tracking: InputScanTracking = isNewSplat
            ? .pinnedToOrigin(currentInputPlace)
            : .following(currentInputPlace)
        inputScansInFlight[id] = InputScan(
            task: task, gate: gate, claims: claims.provisional, tracking: tracking
        )
    }

    private func landInputScan(
        _ id: Int,
        result: ScanResult,
        isNewSplat: Bool,
        claims: SelectionClaims,
        pin: SecurityScopedAccess.ClaimPin,
        cancelled: Bool,
        onCommit: @MainActor @Sendable (Bool) -> Void
    ) {
        inputAccess.unpin(pin)
        supersededInputScans[id] = nil
        defer {
            finishInputScan(id)
            // grants held open for a scan's sake are settled against what is staged now
            pruneInputAccess()
        }
        let place = currentInputPlace
        for (key, other) in inputScansInFlight where key != id {
            if case .following(let origin) = other.tracking, origin != place {
                inputScansInFlight[key]?.tracking = .leftOrigin
            }
        }
        guard !cancelled, let scan = inputScansInFlight[id] else { return abandonSelection(claims) }
        // new splat lands only where it was asked for, whatever happened in between
        let moved: Bool
        let originatedCapturingSameDraft: Bool
        switch scan.tracking {
        case .pinnedToOrigin(let origin):
            moved = origin != place
            originatedCapturingSameDraft = origin.capturing && origin.draftID == draftID
        case .following(let origin):
            moved = origin != place
            originatedCapturingSameDraft = origin.capturing && origin.draftID == draftID
        case .leftOrigin:
            moved = true
            originatedCapturingSameDraft = false
        }
        let mode: InputSelectionMode
        if isNewSplat {
            mode = .replace
        } else if addsToDraft || originatedCapturingSameDraft {
            mode = .append
        } else {
            mode = .replace
        }
        // the person went to the gallery or another project meanwhile: an addition lands in the draft
        // without pulling them back, anything that would close what they opened lets go
        guard mode == .append || !moved else { return abandonSelection(claims) }
        let committed = commitSelection(
            result, mode: mode, claims: claims, navigates: !moved, supersedingScansBefore: isNewSplat ? id : nil
        )
        if committed {
            // whatever this commit opened is where the selections behind it were asked from
            let landed = currentInputPlace
            for (key, other) in inputScansInFlight where key > id {
                if case .following = other.tracking {
                    inputScansInFlight[key]?.tracking = .following(landed)
                }
            }
        }
        onCommit(committed)
    }

    private func finishInputScan(_ id: Int) {
        inputScansInFlight.removeValue(forKey: id)?.gate.open()
    }

    private func cancelInputScans() {
        for id in Array(inputScansInFlight.keys) { supersedeInputScan(id) }
    }

    // a reader stuck on a slow volume can outlive its cancellation; until it returns its claims stay
    // its own, but it no longer orders later selections or holds Create Splat back
    private func supersedeInputScan(_ id: Int) {
        guard let scan = inputScansInFlight.removeValue(forKey: id) else { return }
        scan.task.cancel()
        scan.gate.open()
        supersededInputScans[id] = scan
    }

    nonisolated private static func needsBackgroundScan(_ urls: [URL]) -> Bool {
        let media = urls.filter { !SplatFileType.isViewable($0) }
        if media.count > backgroundScanItemThreshold { return true }
        return media.contains { url in
            url.pathExtension.lowercased() == "zip" || classifyInput(url).kind == .directory
        }
    }

    // reads the file system only; touches no model state so it can run detached
    nonisolated private static func scanSelection(urls media: [URL], expandsFolders: Bool, cancellable: Bool) -> ScanResult {
        var result = ScanResult()
        let classified = media.map { (url: $0, input: classifyInput($0)) }
        result.mediaCount = classified.count
        result.detectedDatasets = classified.compactMap { detectDataset(at: $0.url, kind: $0.input.kind) }
            .sorted { $0.selectedURL.path < $1.selectedURL.path }
        guard result.detectedDatasets.isEmpty, expandsFolders else { return result }

        for (url, input) in classified {
            if cancellable, Task.isCancelled { return result }
            if AppDelegate.isProjectBundle(url) {
                result.ignoredCount += 1
                continue
            }
            switch input.kind {
            case .directory:
                switch expandFolder(url, cancellable: cancellable) {
                case let .complete(images, videos, skipped):
                    result.media += videos.map { ScannedMedia(url: $0.url, identity: $0.identity, claimRoot: url, isVideo: true) }
                    result.media += images.map { ScannedMedia(url: $0.url, identity: $0.identity, claimRoot: url, isVideo: false) }
                    result.skippedCount += skipped
                case .empty:
                    result.warnings.append("“\(url.lastPathComponent)” has no usable photos or videos.")
                case .unreadable:
                    result.warnings.append("Couldn’t read all of “\(url.lastPathComponent)”, so none of it was added. Check its permissions.")
                case .traversalLimitExceeded:
                    result.warnings.append("“\(url.lastPathComponent)” is too large to add. Choose a smaller folder.")
                case .cancelled:
                    return result
                }
            case .regularFile:
                if isSupportedVideo(url) {
                    result.media.append(ScannedMedia(url: url, identity: input.identity, claimRoot: url, isVideo: true))
                } else if isSupportedImage(url) {
                    result.media.append(ScannedMedia(url: url, identity: input.identity, claimRoot: url, isVideo: false))
                } else {
                    result.ignoredCount += 1
                    if SplatFileType.isSplat(url) { result.ignoredSplatCount += 1 }
                }
            case .unsupported:
                result.ignoredCount += 1
                if SplatFileType.isSplat(url) { result.ignoredSplatCount += 1 }
            }
        }
        return result
    }

    // runs against the live staged state, which may have moved on while a background scan ran
    private func commitSelection(
        _ scan: ScanResult,
        mode: InputSelectionMode,
        claims: SelectionClaims,
        navigates: Bool = true,
        supersedingScansBefore scanID: Int? = nil
    ) -> Bool {
        var committedCapture = false
        var acceptedProvisionalRoots: Set<URL> = []
        defer {
            if committedCapture {
                if navigates { presentStage() }
                let selected = stagedAccessURLs
                inputAccess.releaseClaims(
                    in: claims.provisional,
                    retainingExactRoots: Array(acceptedProvisionalRoots) + claims.newlyQueuedSplatOpenRequests,
                    keepingCoverOf: selected
                )
                let priorToKeep = mode == .replace ? claims.priorSplatOpenRequests : selected
                inputAccess.releaseClaims(in: claims.prior, notCovering: priorToKeep, keepingCoverOf: selected)
                // a selection that committed while this one read isn't in its prior claims
                if mode == .replace { pruneInputAccess() }
            } else {
                abandonSelection(claims)
            }
        }

        var candidate = SelectionCandidate(
            videos: mode == .append ? pendingVideoURLs : [],
            photos: mode == .append ? pendingPhotoURLs : [],
            dataset: mode == .append ? pendingDataset : nil
        )
        let detectedDatasets = scan.detectedDatasets
        var admitted: [URL: SelectedInputIdentity] = [:]

        if let existing = candidate.dataset {
            var warnings: [String] = []
            if !detectedDatasets.isEmpty {
                warnings.append("One dataset at a time. Kept \(existing.kind.displayName).")
            }
            if detectedDatasets.count < scan.mediaCount {
                warnings.append("A dataset is selected. Remove it to add photos or videos.")
            }
            selectionWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
            return false
        }

        if let winner = detectedDatasets.first {
            guard candidate.videos.isEmpty, candidate.photos.isEmpty else {
                selectionWarning = "Start a new splat to use this dataset."
                return false
            }
            candidate.dataset = winner
            candidate.acceptedInput = true
            candidate.acceptedClaimRoots.insert(winner.selectedURL)
            if detectedDatasets.count < scan.mediaCount {
                candidate.warnings.append("Only the dataset was added. Photos and videos need a separate splat.")
            }
            if detectedDatasets.count > 1 {
                candidate.warnings.append("One dataset at a time. Kept \(winner.kind.displayName).")
            }
        } else {
            var videoIDs = stagedIdentities(of: candidate.videos)
            var photoIDs = stagedIdentities(of: candidate.photos)
            // the cached identity can be stale (a file saved over in place), so the path counts too
            var stagedPaths = Set((candidate.videos + candidate.photos).lazy.map(\.standardizedFileURL.path))
            var newVideos: [URL] = []
            var newPhotos: [URL] = []
            let ignoredCount = scan.ignoredCount
            let ignoredSplatCount = scan.ignoredSplatCount
            var skippedCount = scan.skippedCount

            for item in scan.media {
                guard let identity = item.identity else { continue }
                candidate.acceptedInput = true
                guard stagedPaths.insert(item.url.standardizedFileURL.path).inserted else { continue }
                if item.isVideo {
                    guard videoIDs.insert(identity).inserted else { continue }
                    newVideos.append(item.url)
                } else {
                    guard photoIDs.insert(identity).inserted else { continue }
                    newPhotos.append(item.url)
                }
                admitted[item.url] = identity
                candidate.acceptedClaimRoots.insert(item.claimRoot)
            }

            candidate.videos.append(contentsOf: newVideos)
            candidate.photos.append(contentsOf: newPhotos)
            candidate.warnings += scan.warnings

            if ignoredCount > 0, ignoredSplatCount == ignoredCount {
                if skippedCount > 0 { candidate.warnings.append(Self.folderSkippedFilesMessage(count: skippedCount)) }
                let noun = ignoredCount == 1 ? "splat" : "splats"
                candidate.warnings.append("Ignored \(ignoredCount.formatted()) \(noun). EasySplat opens .ply, .splat, and .spz files.")
            } else if ignoredCount > 0, newVideos.isEmpty, newPhotos.isEmpty, skippedCount == 0 {
                candidate.warnings.append(
                    ignoredCount == 1
                        ? "Ignored 1 file that isn’t a photo or video."
                        : "Ignored \(ignoredCount.formatted()) files that aren’t photos or videos."
                )
            } else {
                skippedCount += ignoredCount
                if skippedCount > 0 { candidate.warnings.append(Self.folderSkippedFilesMessage(count: skippedCount)) }
            }
        }

        guard candidate.acceptedInput else {
            selectionWarning = candidate.warnings.isEmpty ? nil : candidate.warnings.joined(separator: "\n")
            return false
        }

        if mode == .replace {
            guard !isNavigationLocked, flushPendingNotesSave() else { return false }
            if let scanID {
                for key in inputScansInFlight.keys.filter({ $0 < scanID }) { supersedeInputScan(key) }
            }
            if isRunActive { leaveActiveRunWorkspace() } else { reset() }
            captureWall.release()
            // later scans queued behind this one land in the new draft
            startNewCaptureDraft(cancelsInputScans: false)
            workspaceScreen = .capture
            captureUndoManager.removeAllActions()
            draftTitle = nil
        } else if navigates, hasPendingInputs && (workspaceRoute != .stage || viewState != .home) {
            guard returnToCapture() else { return false }
        }
        if candidate.dataset != nil {
            registerRemoval(of: [.dataset], named: "Add Dataset")
        } else {
            let photos = candidate.photos.dropFirst(mode == .append ? pendingPhotoURLs.count : 0)
            let videos = candidate.videos.dropFirst(mode == .append ? pendingVideoURLs.count : 0)
            if !photos.isEmpty || !videos.isEmpty {
                let added = Set(photos.map(CaptureItem.photo) + videos.map(CaptureItem.video))
                registerRemoval(of: added, named: Self.inputActionName("Add", photos: photos.count, videos: videos.count))
            }
        }
        if let dataset = candidate.dataset {
            stagedInput = .dataset(dataset)
        } else if !candidate.photos.isEmpty || !candidate.videos.isEmpty {
            let keptTrims: [URL: VideoTrimRange]
            let nextIdentities: [URL: SelectedInputIdentity]
            if mode == .replace {
                keptTrims = [:]
                nextIdentities = admitted
            } else {
                let videoSet = Set(candidate.videos)
                keptTrims = pendingVideoTrims.filter { videoSet.contains($0.key) }
                let mediaSet = videoSet.union(candidate.photos)
                var merged = stagedInputIdentities.filter { mediaSet.contains($0.key) }
                if !admitted.isEmpty { merged.merge(admitted) { _, new in new } }
                nextIdentities = merged
            }
            stagedInput = .media(
                photos: candidate.photos,
                videos: candidate.videos,
                trims: keptTrims,
                identities: nextIdentities
            )
        } else {
            stagedInput = .empty
        }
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

    // identities recorded when the items were added; a stat only for anything staged some other way
    private func stagedIdentities(of urls: [URL]) -> Set<SelectedInputIdentity> {
        var identities = Set<SelectedInputIdentity>(minimumCapacity: urls.count)
        for url in urls {
            if let identity = stagedInputIdentities[url] ?? Self.classifyInput(url).identity {
                identities.insert(identity)
            }
        }
        return identities
    }

    func handleInputImporterResult(_ result: Result<[URL], any Error>, mode: InputSelectionMode, failureMessage: String) {
        switch result {
        case let .success(urls):
            let start = startSelection(urls: urls, mode: mode) { [weak self] accepted in
                if !accepted { self?.showSelectionWarningIfNeeded() }
            }
            if !start.accepted { showSelectionWarningIfNeeded() }
        case let .failure(error):
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.Code.userCancelled.rawValue { return }
            selectionWarning = failureMessage
            showSelectionWarningIfNeeded()
        }
    }

    func showSelectionWarningIfNeeded() {
        guard workspaceRoute != .stage || viewState != .home,
              let selectionWarning, actionFailure == nil else { return }
        actionFailure = .init(title: "Couldn’t add input", message: selectionWarning)
        self.selectionWarning = nil
    }

    private static func folderSkippedFilesMessage(count: Int) -> String {
        "Skipped \(count.formatted()) unusable \(count == 1 ? "file" : "files")."
    }

    private static func dropProviderFailureMessage(count: Int, addedReadableInput: Bool) -> String {
        let item = count == 1 ? "item" : "items"
        return addedReadableInput
            ? "\(count.formatted()) dropped \(item) couldn’t be opened."
            : "Couldn’t read \(count.formatted()) dropped \(item). Try choosing them instead."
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

    nonisolated private static func detectDataset(at url: URL, kind: SelectedInputKind) -> PendingDataset? {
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

    nonisolated private static func classifyInput(_ url: URL) -> ClassifiedInput {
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

    nonisolated private static func isSupportedVideo(_ url: URL) -> Bool {
        isSupportedVideo(extension: url.pathExtension.lowercased())
    }

    nonisolated private static func isSupportedVideo(extension ext: String) -> Bool {
        if supportedVideoExtensions.contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .movie) || type.conforms(to: .video)
    }

    nonisolated static func isSupportedImage(_ url: URL) -> Bool {
        isSupportedImage(extension: url.pathExtension.lowercased())
    }

    nonisolated private static func isSupportedImage(extension ext: String) -> Bool {
        if knownImageExtensions.contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return PhotoInputPreflight.supportsContentType(type)
    }

    nonisolated private static func expandFolder(_ folder: URL, cancellable: Bool = false) -> ExpandedFolder {
        let root = folder.standardizedFileURL
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey, .isPackageKey]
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

        var projects: [URL: Bool] = [:]
        var kinds: [String: MediaKind] = [:]
        var images: [ExpandedFolderMediaItem] = []
        var videos: [ExpandedFolderMediaItem] = []
        var skipped = 0
        var visited = 0

        while let url = enumerator.nextObject() as? URL {
            if visited >= 50_000 || enumerator.level > 64 {
                enumerator.skipDescendants()
                return .traversalLimitExceeded
            }
            if cancellable, visited & 255 == 0, Task.isCancelled { return .cancelled }
            visited += 1
            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  let isRegular = values.isRegularFile,
                  let isDir = values.isDirectory,
                  !(isRegular && isDir) else {
                return .unreadable
            }
            if values.isHidden == true || values.isSymbolicLink == true || values.isPackage == true
                || AppDelegate.isProjectBundle(url) || PhotoInputPreflight.isProjectArtifact(url, projects: &projects) {
                if isDir { enumerator.skipDescendants() }
                continue
            }
            guard isRegular else { continue }
            let ext = url.pathExtension.lowercased()
            let kind: MediaKind
            if let known = kinds[ext] {
                kind = known
            } else {
                kind = isSupportedVideo(extension: ext) ? .video : (isSupportedImage(extension: ext) ? .image : .other)
                kinds[ext] = kind
            }
            switch kind {
            case .video:
                guard let id = classifyInput(url).identity else { return .unreadable }
                videos.append(ExpandedFolderMediaItem(url: url, identity: id))
            case .image:
                guard let id = classifyInput(url).identity else { return .unreadable }
                images.append(ExpandedFolderMediaItem(url: url, identity: id))
            case .other:
                skipped += 1
            }
        }
        if hadError { return .unreadable }
        guard !images.isEmpty || !videos.isEmpty else { return .empty }
        return .complete(images: finderOrder(images), videos: finderOrder(videos), skippedCount: skipped)
    }

    // folder by folder, then names the way Finder sorts them, so frame2 comes before frame10
    nonisolated private static func finderOrder(_ items: [ExpandedFolderMediaItem]) -> [ExpandedFolderMediaItem] {
        typealias Keyed = (parent: String, name: String, item: ExpandedFolderMediaItem)
        let keyed: [Keyed] = items.map { item in
            (parent: item.url.deletingLastPathComponent().path, name: item.url.lastPathComponent, item: item)
        }
        let sorted = keyed.sorted { (lhs: Keyed, rhs: Keyed) -> Bool in
            if lhs.parent != rhs.parent { return lhs.parent < rhs.parent }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return sorted.map(\.item)
    }

    var stagedVideoTrims: [VideoTrimRange?] {
        pendingVideoURLs.map { pendingVideoTrims[$0] }
    }

    func setTrim(_ range: VideoTrimRange?, forVideo url: URL) {
        guard workspaceRoute == .stage, viewState == .home,
              case .media(let photos, let videos, var trims, let identities) = stagedInput,
              videos.contains(url), trims[url] != range else { return }
        let previous = trims[url]
        trims[url] = range
        stagedInput = .media(photos: photos, videos: videos, trims: trims, identities: identities)
        selectionWarning = lowPhotoCountWarning()
        captureUndoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.setTrim(previous, forVideo: url) }
        }
        captureUndoManager.setActionName("Trim")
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

    private func registerRemoval(of items: Set<CaptureItem>, named name: String) {
        captureUndoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.removeStagedItems(items, actionName: name) }
        }
        captureUndoManager.setActionName(name)
    }

    func removeStagedItems(_ items: Set<CaptureItem>, actionName: String? = nil) {
        guard workspaceRoute == .stage, viewState == .home else { return }
        let photos = pendingPhotoURLs.filter { items.contains(.photo($0)) }
        let videos = pendingVideoURLs.filter { items.contains(.video($0)) }
        let dataset = items.contains(.dataset) ? pendingDataset : nil
        guard !photos.isEmpty || !videos.isEmpty || dataset != nil else { return }
        let removedVideos = Set(videos)
        let currentIdentities = stagedInputIdentities
        var removedIdentities: [URL: SelectedInputIdentity] = [:]
        for url in photos + videos {
            if let identity = currentIdentities[url] { removedIdentities[url] = identity }
        }
        let removal = StagedRemoval(
            photoOrder: pendingPhotoURLs,
            videoOrder: pendingVideoURLs,
            photos: Set(photos),
            videos: removedVideos,
            identities: removedIdentities,
            trims: pendingVideoTrims.filter { removedVideos.contains($0.key) },
            dataset: dataset,
            draftTitle: draftTitle
        )
        switch stagedInput {
        case .empty:
            break
        case .dataset:
            if dataset != nil { stagedInput = .empty }
        case .media(var nextPhotos, var nextVideos, var nextTrims, var nextIdentities):
            if !photos.isEmpty { nextPhotos.removeAll { removal.photos.contains($0) } }
            if !videos.isEmpty { nextVideos.removeAll { removal.videos.contains($0) } }
            for url in photos + videos {
                nextIdentities.removeValue(forKey: url)
                nextTrims.removeValue(forKey: url)
            }
            stagedInput = nextPhotos.isEmpty && nextVideos.isEmpty
                ? .empty
                : .media(photos: nextPhotos, videos: nextVideos, trims: nextTrims, identities: nextIdentities)
        }
        selectionWarning = lowPhotoCountWarning()
        forgetDraftTitleWithoutInput()
        // includes grants a scan still holds open; they stop when it lands, so undo has to claim them again
        let released = pruneInputAccess()

        let name = actionName ?? (dataset == nil ? Self.inputActionName("Remove", photos: photos.count, videos: videos.count) : "Remove Dataset")
        captureUndoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.restore(removal, claiming: released, named: name) }
        }
        captureUndoManager.setActionName(name)
    }

    private func restore(_ removal: StagedRemoval, claiming released: [URL], named name: String) {
        guard workspaceRoute == .stage, viewState == .home, pendingDataset == nil else { return }
        let wasEmpty = pendingPhotoURLs.isEmpty && pendingVideoURLs.isEmpty
        if removal.dataset != nil, !wasEmpty { return }
        _ = inputAccess.beginClaimBatch(released, reusingCoverageFrom: inputAccess.snapshot())
        defer { pruneInputAccess() }
        var restored: Set<CaptureItem> = []
        if let dataset = removal.dataset {
            stagedInput = .dataset(dataset)
            restored.insert(.dataset)
        } else {
            let currentPhotos = pendingPhotoURLs
            let currentVideos = pendingVideoURLs
            var nextTrims = pendingVideoTrims
            var nextIdentities = stagedInputIdentities
            let identity: (URL) -> SelectedInputIdentity? = { url in
                nextIdentities[url] ?? removal.identities[url] ?? Self.classifyInput(url).identity
            }
            let photos = Self.restoring(removal.photos, in: currentPhotos, previousOrder: removal.photoOrder, identity: identity)
            restored.formUnion(photos.additions.map(CaptureItem.photo))
            let videos = Self.restoring(removal.videos, in: currentVideos, previousOrder: removal.videoOrder, identity: identity)
            for url in videos.additions { nextTrims[url] = removal.trims[url] }
            restored.formUnion(videos.additions.map(CaptureItem.video))
            for url in photos.additions + videos.additions {
                if let identity = removal.identities[url] { nextIdentities[url] = identity }
            }
            if !restored.isEmpty {
                stagedInput = .media(
                    photos: photos.additions.isEmpty ? currentPhotos : photos.urls,
                    videos: videos.additions.isEmpty ? currentVideos : videos.urls,
                    trims: nextTrims,
                    identities: nextIdentities
                )
            }
        }
        guard !restored.isEmpty else { return }
        // a grant stopped after the removal (a scan's, once it landed) isn't in released: anything restored
        // that no held grant reaches is claimed again from its own url
        let restoredURLs = removal.dataset.map { [$0.selectedURL] } ?? restored.compactMap(\.mediaURL)
        _ = inputAccess.beginClaimBatch(restoredURLs, reusingCoverageFrom: inputAccess.snapshot())
        if wasEmpty, draftTitle == nil { draftTitle = removal.draftTitle }
        selectionWarning = lowPhotoCountWarning()
        registerRemoval(of: restored, named: name)
    }

    private static func restoring(
        _ removed: Set<URL>,
        in current: [URL],
        previousOrder: [URL],
        identity: (URL) -> SelectedInputIdentity?
    ) -> (urls: [URL], additions: [URL]) {
        guard !removed.isEmpty else { return (current, []) }
        let currentURLs = Set(current)
        var identities = Set(current.compactMap(identity))
        let additions = previousOrder.filter { url in
            guard removed.contains(url), !currentURLs.contains(url) else { return false }
            return identity(url).map { identities.insert($0).inserted } ?? true
        }
        guard !additions.isEmpty else { return (current, []) }
        let previousURLs = Set(previousOrder)
        let restoredURLs = currentURLs.union(additions)
        return (previousOrder.filter(restoredURLs.contains) + current.filter { !previousURLs.contains($0) }, additions)
    }

    private static func inputActionName(_ verb: String, photos: Int, videos: Int) -> String {
        if photos > 0, videos > 0 { return "\(verb) \((photos + videos).formatted()) Items" }
        if videos > 0 { return videos == 1 ? "\(verb) Video" : "\(verb) \(videos.formatted()) Videos" }
        return photos == 1 ? "\(verb) Photo" : "\(verb) \(photos.formatted()) Photos"
    }

    // what a held grant may be the last way into; no grant stops while it is
    private var stagedAccessURLs: [URL] {
        var selected = pendingPhotoURLs + pendingVideoURLs + splatOpenRequests
        if let pendingDataset { selected.append(pendingDataset.selectedURL) }
        return selected
    }

    // a scan still reading keeps the roots it reads through its pin
    @discardableResult
    func pruneInputAccess() -> [URL] {
        inputAccess.releaseRootsNotCovering(stagedAccessURLs)
    }

    func clearPendingInputs() {
        captureUndoManager.removeAllActions()
        if isRunActive, let currentProjectURL, captureWall.snapshot?.items == stagedCaptureWallItems {
            captureWall.hold(for: currentProjectURL)
        } else if !isRunActive || !captureWall.isHeld {
            captureWall.release()
        }
        stagedInput = .empty
        selectionWarning = nil
        draftTitle = nil
        inputAccess.releaseAll(keepingCoverOf: stagedAccessURLs)
        startNewCaptureDraft()
    }

    private func startNewCaptureDraft(cancelsInputScans: Bool = true) {
        if cancelsInputScans { cancelInputScans() }
        draftID = UUID()
        requestedRunOptions = RequestedRunOptions(
            detailProfile: defaultDetailProfile, resourcePolicy: defaultResourcePolicy
        )
    }

    // views read this on every body pass; it only changes with the staged inputs
    func buildInputSpec() -> InputSpec? {
        if let cache = inputSpecCache, cache.revision == stagedInputRevision { return cache.spec }
        let spec = makeInputSpec()
        inputSpecCache = (stagedInputRevision, spec)
        return spec
    }

    private func makeInputSpec() -> InputSpec? {
        if let pendingDataset {
            return .dataset(kind: pendingDataset.kind, imagesFolder: pendingDataset.resolvedRoot.path)
        }
        let videos = pendingVideoURLs
        let photosFolder = Self.nominalPhotosFolderPath(for: pendingPhotoURLs)
        if !videos.isEmpty, let photosFolder { return .mixed(videos: videos.map(\.path), photosFolder: photosFolder) }
        if !videos.isEmpty { return .video(files: videos.map(\.path)) }
        if let photosFolder { return .photos(folder: photosFolder) }
        return nil
    }

    nonisolated private static func nominalPhotosFolderPath(for photos: [URL]) -> String? {
        guard let first = photos.first else { return nil }
        guard photos.count > 1 else { return first.deletingLastPathComponent().path }
        // thousands of photos usually share a handful of folders, so walk those, not every photo
        let parents = Set(photos.lazy.map { $0.deletingLastPathComponent().path })
        if parents.count == 1, let parent = parents.first {
            return URL(filePath: parent).standardizedFileURL.path
        }
        let lists = parents.map { URL(filePath: $0).standardizedFileURL.pathComponents }
        let shortest = lists.map(\.count).min() ?? 0
        var shared: [String] = []
        for i in 0..<shortest {
            let component = lists[0][i]
            guard lists.allSatisfy({ $0[i] == component }) else { break }
            shared.append(component)
        }
        guard shared.count > 1 else { return first.deletingLastPathComponent().path }
        let candidate = ProjectSummary.plainPath(URL(filePath: NSString.path(withComponents: shared)))
        let home = ProjectSummary.plainPath(FileManager.default.homeDirectoryForCurrentUser)
        if candidate == "/" || candidate == "/Volumes" || candidate == "/Users" || candidate == home {
            return first.deletingLastPathComponent().path
        }
        return candidate
    }

    func projectTitle(for input: InputSpec) -> String {
        if let typed = draftTitle.flatMap(Self.normalizedDraftTitle) { return typed }
        return Self.presentableTitle(derivedTitle(for: input))
    }

    var suggestedDraftTitle: String {
        buildInputSpec().map { Self.presentableTitle(derivedTitle(for: $0)) } ?? Self.untitledProjectTitle
    }

    nonisolated static func normalizedDraftTitle(_ title: String) -> String? {
        let clean = sanitizedTitle(title)
        return clean.isEmpty ? nil : clean
    }

    nonisolated static func presentableTitle(_ derived: String) -> String {
        let clean = sanitizedTitle(derived)
        return clean.isEmpty || isCameraGeneratedName(clean) ? untitledProjectTitle : clean
    }

    // one line of plain text: no controls, no bidi overrides that reorder tiles and menus, no runaway length
    nonisolated static func sanitizedTitle(_ title: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in title.unicodeScalars {
            switch scalar.value {
            case 0x202A...0x202E, 0x2066...0x2069: continue
            default: break
            }
            let isSpace: Bool
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: isSpace = true
            default: isSpace = scalar.properties.isWhitespace
            }
            if isSpace {
                pendingSpace = !scalars.isEmpty
                continue
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        let clean = String(scalars)
        guard clean.count > maximumTitleLength else { return clean }
        return String(clean.prefix(maximumTitleLength)).trimmingCharacters(in: .whitespaces)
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
