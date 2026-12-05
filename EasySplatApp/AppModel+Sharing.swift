import AppKit
import EasySplatCore
import Foundation

struct ShareSnapshotDirectory: Equatable, Sendable {
    let url: URL
}

// TODO: check if Mail.app still leaks the temp folder when someone closes compose without sending
// AirDrop and Messages keep reading the shared file after NSSharingServicePicker dismisses,
// so cleaning up in didChoose breaks them; stage in a fresh temp dir and sweep old ones next launch
enum ShareSnapshotStorage {
    private static let directoryPrefix = "EasySplatShare."

    static func create(in temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> ShareSnapshotDirectory {
        let dir = temporaryRoot.appendingPathComponent(directoryPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return ShareSnapshotDirectory(url: dir.standardizedFileURL)
    }

    static func remove(_ directory: ShareSnapshotDirectory) {
        try? FileManager.default.removeItem(at: directory.url)
    }

    @discardableResult
    static func reclaimStaleSnapshots(
        in temporaryRoot: URL = FileManager.default.temporaryDirectory,
        olderThan maxAge: TimeInterval = 3600
    ) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: temporaryRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let cutoff = Date().addingTimeInterval(-maxAge)
        var removed = 0
        for url in entries where url.lastPathComponent.hasPrefix(directoryPrefix) {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true, let modified = values?.contentModificationDate, modified < cutoff else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }
}

struct PreparedShareItem: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case splatFile, video, image }

    let source: AppModel.CurrentSplatPublicationSource
    let shareURL: URL
    let shareDirectory: ShareSnapshotDirectory
    var kind: Kind = .splatFile

    var projectURL: URL { source.projectURL }
    var outputURL: URL { source.outputURL }
}

extension AppModel {
    nonisolated static let shareVideoSettings = SplatVideoSettings(
        move: .orbit, resolution: .hd720, framesPerSecond: 30, seconds: 4, codec: .hevc
    )

    func requestCurrentSplatShare(from sourceView: NSView) {
        startShare(
            from: sourceView,
            includingOpeningView: true,
            unavailableMessage: { [weak self] projectURL in
                let expected = ProjectPaths(root: projectURL).outputSplatURL
                let exists = self?.outputFileState(at: expected).exists ?? false
                return "Couldn’t \(exists ? "open" : "find") \(expected.lastPathComponent). Rebuild or reopen the project."
            },
            failureMessage: "Couldn’t prepare the splat for sharing. Try again."
        ) { source, _ in
            try Self.prepareSplatShareItem(source: source)
        }
    }

    func requestCurrentVideoShare(from sourceView: NSView, view: SplatExportView) {
        shareVideoProgress = 0
        startShare(
            from: sourceView,
            includingOpeningView: false,
            unavailableMessage: { _ in "Couldn’t make the video. Try again." },
            failureMessage: "Couldn’t make the video. Try again.",
            onFinish: { [weak self] in self?.shareVideoProgress = nil }
        ) { [weak self] source, token in
            guard let self else { throw CancellationError() }
            let renderer = try self.makeExportRenderer()
            let progress: @Sendable (Int, Int) -> Void = { [weak self] frame, total in
                Task { @MainActor in
                    guard let self, self.sharePreparationToken == token else { return }
                    self.shareVideoProgress = Double(frame) / Double(max(total, 1))
                }
            }
            return try await Task.detached(priority: .userInitiated) {
                try await Self.prepareVideoShareItem(source: source, view: view, renderer: renderer, progress: progress)
            }.value
        }
    }

    func requestCurrentImageShare(from sourceView: NSView, view: SplatExportView) {
        startShare(
            from: sourceView,
            includingOpeningView: false,
            unavailableMessage: { _ in "Couldn’t make the image. Try again." },
            failureMessage: "Couldn’t make the image. Try again."
        ) { [weak self] source, _ in
            guard let self else { throw CancellationError() }
            let renderer = try self.makeExportRenderer()
            return try await Task.detached(priority: .userInitiated) {
                try await Self.prepareImageShareItem(source: source, view: view, renderer: renderer)
            }.value
        }
    }

    private func startShare(
        from sourceView: NSView,
        includingOpeningView: Bool,
        unavailableMessage: @escaping (URL) -> String,
        failureMessage: String,
        onFinish: (() -> Void)? = nil,
        prepare: @escaping (CurrentSplatPublicationSource, UUID) async throws -> PreparedShareItem
    ) {
        guard activeShareSession == nil else {
            shareStatusMessage = "Share is already open."
            shareStatusIsError = false
            onFinish?()
            return
        }
        guard !isShareSheetActive, !isPreparingShare, sharePreparationTask == nil else { onFinish?(); return }

        isPreparingShare = true
        let token = UUID()
        sharePreparationToken = token
        latestShareOperationID = nil
        cleanupPreparedShareItem()

        sharePreparationTask = Task { [weak self, sourceView] in
            guard let self else { return }
            defer {
                onFinish?()
                if self.sharePreparationToken == token {
                    self.sharePreparationToken = nil
                    self.isPreparingShare = false
                    self.sharePreparationTask = nil
                }
            }

            let source: CurrentSplatPublicationSource
            do {
                source = try await self.validatedCurrentSplatForPublication(includingOpeningView: includingOpeningView)
            } catch is CancellationError {
                return
            } catch {
                self.failSharePreparation(token: token, message: self.currentProjectURL.map(unavailableMessage) ?? "Finish a project before sharing.")
                return
            }

            guard !Task.isCancelled, self.sharePreparationToken == token,
                  ProjectSummary.hasSameLocation(self.currentProjectURL, source.projectURL) else { return }

            do {
                let item = try await prepare(source, token)
                guard !Task.isCancelled, self.sharePreparationToken == token,
                      ProjectSummary.hasSameLocation(self.currentProjectURL, source.projectURL),
                      ProjectSummary.hasSameLocation(self.displayedOutputURL, source.outputURL) else {
                    ShareSnapshotStorage.remove(item.shareDirectory)
                    return
                }
                self.presentPreparedShare(item, token: token, from: sourceView)
            } catch is CancellationError {
                return
            } catch {
                self.failSharePreparation(token: token, message: failureMessage)
            }
        }
    }

    private func presentPreparedShare(_ item: PreparedShareItem, token: UUID, from sourceView: NSView) {
        guard sharePreparationToken == token, activeShareSession == nil, !isShareSheetActive else {
            ShareSnapshotStorage.remove(item.shareDirectory)
            return
        }
        sharePreparationToken = nil
        isPreparingShare = false
        sharePreparationTask = nil
        preparedShareItem = item

        let session = ShareSession(model: self, preparedItem: item)
        activeShareSession = session
        isShareSheetActive = true
        shareStatusMessage = nil
        shareStatusIsError = false
        session.present(items: [item.shareURL], from: sourceView)
    }

    private func failSharePreparation(token: UUID, message: String) {
        guard sharePreparationToken == token else { return }
        sharePreparationToken = nil
        isPreparingShare = false
        sharePreparationTask = nil
        cleanupPreparedShareItem()
        shareStatusMessage = message
        shareStatusIsError = true
    }

    @discardableResult
    func shareDidStart(from session: ShareSession) -> Bool {
        guard activeShareSession === session, session.preparedItem != nil else { return false }
        preparedShareItem = nil
        activeShareSession = nil
        inFlightShareSessions[session.id] = session
        latestShareOperationID = session.id
        isShareSheetActive = false
        shareStatusMessage = "Sharing…"
        shareStatusIsError = false
        return true
    }

    func shareDidComplete(from session: ShareSession) {
        finishInFlightShare(session, message: "Shared.", isError: false)
    }

    func shareDidFail(from session: ShareSession) {
        finishInFlightShare(session, message: "Couldn’t share the file. Try again.", isError: true)
    }

    private func finishInFlightShare(_ session: ShareSession, message: String, isError: Bool) {
        guard inFlightShareSessions.removeValue(forKey: session.id) === session else { return }
        session.releasePreparedSnapshot()
        guard latestShareOperationID == session.id else { return }
        latestShareOperationID = nil
        guard let item = session.preparedItem, ProjectSummary.hasSameLocation(currentProjectURL, item.projectURL) else { return }
        shareStatusMessage = message
        shareStatusIsError = isError
    }

    func clearShareSession(_ session: ShareSession) {
        guard activeShareSession === session else { return }
        session.finish()
        activeShareSession = nil
        isShareSheetActive = false
        if preparedShareItem == session.preparedItem { preparedShareItem = nil }
        shareStatusMessage = nil
        shareStatusIsError = false
        session.releasePreparedSnapshot()
    }

    func cancelSharing() {
        sharePreparationTask?.cancel()
        sharePreparationTask = nil
        sharePreparationToken = nil
        isPreparingShare = false
        shareVideoProgress = nil
        if let activeShareSession { clearShareSession(activeShareSession) }
        latestShareOperationID = nil
        isShareSheetActive = false
        cleanupPreparedShareItem()
    }

    private func cleanupPreparedShareItem() {
        if let preparedShareItem { ShareSnapshotStorage.remove(preparedShareItem.shareDirectory) }
        preparedShareItem = nil
    }

    private nonisolated static func prepareSplatShareItem(source: CurrentSplatPublicationSource) throws -> PreparedShareItem {
        let dir = try ShareSnapshotStorage.create()
        do {
            let shareURL = dir.url.appendingPathComponent(source.defaultFilename, isDirectory: false)
            if let hint = source.viewHint {
                _ = try SplatPlyViewHint.publish(
                    from: source.outputURL, to: shareURL, expected: source.expectedIdentity,
                    viewHint: hint, destinationKind: .projectOwned
                )
            } else {
                _ = try ProjectArtifactValidator.publishValidatedPly(
                    from: source.outputURL, to: shareURL, expected: source.expectedIdentity
                )
            }
            try Task.checkCancellation()
            return PreparedShareItem(source: source, shareURL: shareURL, shareDirectory: dir, kind: .splatFile)
        } catch {
            ShareSnapshotStorage.remove(dir)
            throw error
        }
    }

    private nonisolated static func prepareVideoShareItem(
        source: CurrentSplatPublicationSource,
        view: SplatExportView,
        renderer: OffscreenSplatRenderer,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> PreparedShareItem {
        let settings = shareVideoSettings
        let workspace = try ExportWorkspace.make()
        defer { workspace.remove() }
        let encoded = workspace.file(named: "orbit.\(settings.codec.fileExtension)")
        try await withExportSession(source, renderer: renderer) { session in
            try await SplatVideoExporter.export(session: session, view: view, settings: settings, to: encoded, progress: progress)
        }
        try Task.checkCancellation()
        return try moveToShareSnapshot(
            encoded, leaf: exportFilename(for: source, suffix: " Orbit", fileExtension: settings.codec.fileExtension),
            source: source, kind: .video
        )
    }

    private nonisolated static func prepareImageShareItem(
        source: CurrentSplatPublicationSource,
        view: SplatExportView,
        renderer: OffscreenSplatRenderer
    ) async throws -> PreparedShareItem {
        let pixels = SplatStillSize.window2x.pixels(forViewPoints: view.pointSize)
        let png = try await withExportSession(source, renderer: renderer) { session in
            try SplatStillExporter.pngData(try await SplatStillExporter.render(
                session: session, view: view, width: pixels.width, height: pixels.height, transparentBackground: false
            ))
        }
        try Task.checkCancellation()
        let workspace = try ExportWorkspace.make()
        defer { workspace.remove() }
        let file = workspace.file(named: "view.png")
        try png.write(to: file, options: .withoutOverwriting)
        return try moveToShareSnapshot(
            file, leaf: exportFilename(for: source, suffix: "", fileExtension: "png"), source: source, kind: .image
        )
    }

    private nonisolated static func moveToShareSnapshot(
        _ file: URL, leaf: String, source: CurrentSplatPublicationSource, kind: PreparedShareItem.Kind
    ) throws -> PreparedShareItem {
        let dir = try ShareSnapshotStorage.create()
        do {
            let shareURL = dir.url.appendingPathComponent(leaf, isDirectory: false)
            try FileManager.default.moveItem(at: file, to: shareURL)
            return PreparedShareItem(source: source, shareURL: shareURL, shareDirectory: dir, kind: kind)
        } catch {
            ShareSnapshotStorage.remove(dir)
            throw error
        }
    }
}

@MainActor
final class ShareSession: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private enum ServiceState { case awaitingSelection, serviceInFlight, terminal }

    private weak var model: AppModel?
    private weak var anchorView: NSView?
    private var picker: NSSharingServicePicker?
    private var selectedService: NSSharingService?
    private var serviceState: ServiceState = .awaitingSelection
    private var didReleaseSnapshot = false
    private var windowCloseObserver: NSObjectProtocol?

    let id: UUID
    let preparedItem: PreparedShareItem?

    init(model: AppModel, preparedItem: PreparedShareItem? = nil, id: UUID = UUID()) {
        self.model = model
        self.preparedItem = preparedItem
        self.id = id
    }

    func present(items: [Any], from sourceView: NSView) {
        guard serviceState == .awaitingSelection, picker == nil else { return }
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = self
        self.picker = picker
        anchorView = sourceView
        if let window = sourceView.window {
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.model?.clearShareSession(self)
                }
            }
        }
        picker.show(relativeTo: sourceView.bounds, of: sourceView, preferredEdge: .minY)
    }

    func finish() {
        guard serviceState != .serviceInFlight else { return }
        serviceState = .terminal
        stopObservingWindow()
        picker?.delegate = nil
        picker?.close()
        picker = nil
        anchorView = nil
        selectedService?.delegate = nil
        selectedService = nil
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        serviceState == .awaitingSelection && preparedItem != nil ? self : nil
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard serviceState == .awaitingSelection else { return }
        guard let service, preparedItem != nil else { model?.clearShareSession(self); return }
        stopObservingWindow()
        picker?.delegate = nil
        picker = nil
        serviceState = .serviceInFlight
        selectedService = service
        service.delegate = self
        if model?.shareDidStart(from: self) != true {
            service.delegate = nil
            selectedService = nil
            serviceState = .awaitingSelection
            model?.clearShareSession(self)
        }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        if finishService(sharingService) { model?.shareDidComplete(from: self) }
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        if finishService(sharingService) { model?.shareDidFail(from: self) }
    }

    func anchoringView(
        for sharingService: NSSharingService,
        showRelativeTo positioningRect: UnsafeMutablePointer<NSRect>,
        preferredEdge: UnsafeMutablePointer<NSRectEdge>
    ) -> NSView? {
        guard let anchorView else { return nil }
        positioningRect.pointee = anchorView.bounds
        preferredEdge.pointee = .minY
        return anchorView
    }

    func releasePreparedSnapshot() {
        guard serviceState == .terminal, !didReleaseSnapshot, let preparedItem else { return }
        didReleaseSnapshot = true
        ShareSnapshotStorage.remove(preparedItem.shareDirectory)
    }

    private func finishService(_ sharingService: NSSharingService) -> Bool {
        guard serviceState == .serviceInFlight, selectedService === sharingService else { return false }
        serviceState = .terminal
        selectedService?.delegate = nil
        selectedService = nil
        anchorView = nil
        return true
    }

    private func stopObservingWindow() {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
    }
}
