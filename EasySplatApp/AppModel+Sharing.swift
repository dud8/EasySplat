import AppKit
import EasySplatCore
import Foundation
import MetalSplatter
import os

struct ShareSnapshotDirectory: Equatable, Sendable {
    let url: URL
}

// AirDrop and Messages keep reading the shared file after NSSharingServicePicker dismisses,
// so cleaning up in didChoose breaks them; stage in a fresh temp dir and sweep old ones next launch
enum ShareSnapshotStorage {
    private static let directoryPrefix = "EasySplatShare."

    static func create(in temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> ShareSnapshotDirectory {
        let dir = temporaryRoot.appendingPathComponent(directoryPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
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
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let cutoff = Date().addingTimeInterval(-maxAge)
        var removed = 0
        for url in entries where url.lastPathComponent.hasPrefix(directoryPrefix) {
            guard UUID(uuidString: String(url.lastPathComponent.dropFirst(directoryPrefix.count))) != nil,
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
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

    func requestCurrentSplatShare(from sourceView: NSView, viewport: ViewportModel) {
        let filter = viewport.exportFilter
        startShare(
            from: sourceView,
            includingOpeningView: true,
            unavailableMessage: { [weak self] projectURL in
                let expected = ProjectPaths(root: projectURL).outputSplatURL
                let exists = self?.outputFileState(at: expected).exists ?? false
                return "Couldn’t \(exists ? "open" : "find") \(expected.lastPathComponent). Rebuild or reopen the project."
            },
            failureMessage: "Couldn’t prepare the splat for sharing. Try again."
        ) { [weak self, weak viewport] source, _ in
            guard let self else { throw CancellationError() }
            let selection = filter.isActive
                ? try await self.splatSelection(for: filter, in: source, viewport: viewport)
                : nil
            return try await Self.prepareSplatShareItem(source: source, keeping: selection)
        }
    }

    func requestCurrentVideoShare(from sourceView: NSView, view: SplatExportView) {
        startShare(
            from: sourceView,
            includingOpeningView: false,
            unavailableMessage: { _ in "Couldn’t make the video. Try again." },
            failureMessage: "Couldn’t make the video. Try again.",
            rendersVideo: true
        ) { [weak self] source, token in
            guard let self else { throw CancellationError() }
            let renderer = try self.makeExportRenderer()
            let lastBucket = OSAllocatedUnfairLock<Double?>(initialState: nil)
            let progress: @Sendable (Int, Int) -> Void = { [weak self] frame, total in
                // fiftieths: a step the bar can show, not one publish per rendered frame
                let value = (Double(frame) / Double(max(total, 1)) * 50).rounded(.down) / 50
                let shouldSend = lastBucket.withLock { previous -> Bool in
                    if previous == value { return false }
                    previous = value
                    return true
                }
                guard shouldSend else { return }
                Task { @MainActor in
                    guard let self,
                          case .preparing(let current, let task, let previous) = self.shareState,
                          current == token,
                          previous != value else { return }
                    self.shareState = .preparing(token: current, task: task, videoProgress: value)
                }
            }
            return try await Self.prepareVideoShareItem(source: source, view: view, renderer: renderer, progress: progress)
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
            return try await Self.prepareImageShareItem(source: source, view: view, renderer: renderer)
        }
    }

    private func startShare(
        from sourceView: NSView,
        includingOpeningView: Bool,
        unavailableMessage: @escaping (URL) -> String,
        failureMessage: String,
        rendersVideo: Bool = false,
        prepare: @escaping (CurrentSplatPublicationSource, UUID) async throws -> PreparedShareItem
    ) {
        if case .presenting = shareState {
            shareStatus = .status("Share is already open.")
            return
        }
        guard case .idle = shareState else { return }

        let token = UUID()
        if case .inFlight = shareStatus { shareStatus = nil }

        let task = Task(priority: .userInitiated) { [weak self, weak sourceView] in
            guard let self else { return }
            defer {
                if self.sharePreparationToken == token { self.clearSharePreparation() }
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
                      let sourceView, sourceView.window != nil,
                      self.displayedSplatForExport?.matches(source) == true else {
                    ShareSnapshotStorage.remove(item.shareDirectory)
                    return
                }
                self.presentPreparedShare(item, token: token, from: sourceView)
            } catch is CancellationError {
                return
            } catch ExportRequestError.nothingKept {
                self.failSharePreparation(token: token, message: ExportRequestError.nothingKept.localizedDescription)
            } catch {
                self.failSharePreparation(token: token, message: failureMessage)
            }
        }
        shareState = .preparing(token: token, task: task, videoProgress: rendersVideo ? 0 : nil)
    }

    private func presentPreparedShare(_ item: PreparedShareItem, token: UUID, from sourceView: NSView) {
        guard sharePreparationToken == token else {
            ShareSnapshotStorage.remove(item.shareDirectory)
            return
        }
        let session = ShareSession(model: self, preparedItem: item)
        shareState = .presenting(session: session, item: item)
        shareStatus = nil
        session.present(items: [item.shareURL], from: sourceView)
    }

    private func failSharePreparation(token: UUID, message: String) {
        guard sharePreparationToken == token else { return }
        shareState = .idle
        shareStatus = .error(message)
    }

    @discardableResult
    func shareDidStart(from session: ShareSession) -> Bool {
        guard case .presenting(let active, _) = shareState, active === session, session.preparedItem != nil else { return false }
        shareState = .idle
        inFlightShareSessions[session.id] = session
        shareStatus = .inFlight(operationID: session.id, message: "Sharing…")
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
        guard case .inFlight(let opID, _) = shareStatus, opID == session.id else { return }
        guard let item = session.preparedItem, ProjectSummary.hasSameLocation(currentProjectURL, item.projectURL) else {
            shareStatus = nil
            return
        }
        shareStatus = isError ? .error(message) : .status(message)
    }

    func clearShareSession(_ session: ShareSession) {
        guard case .presenting(let active, _) = shareState, active === session else { return }
        session.finish()
        shareState = .idle
        shareStatus = nil
        session.releasePreparedSnapshot()
    }

    func clearShareStatus() {
        shareStatus = nil
    }

    private func clearSharePreparation() {
        if case .preparing = shareState { shareState = .idle }
    }

    func cancelSharing() {
        switch shareState {
        case .idle:
            break
        case .preparing(_, let task, _):
            task.cancel()
            shareState = .idle
        case .presenting(let session, _):
            clearShareSession(session)
        }
        shareStatus = nil
    }

    private nonisolated static func prepareSplatShareItem(
        source: CurrentSplatPublicationSource, keeping selection: SplatSelection?
    ) async throws -> PreparedShareItem {
        if selection?.count == 0 { throw ExportRequestError.nothingKept }
        let dir = try ShareSnapshotStorage.create()
        do {
            let shareURL = dir.url.appendingPathComponent(source.defaultFilename, isDirectory: false)
            if let selection, selection.count < selection.totalCount {
                _ = try SplatFilteredPlyExporter.export(
                    source: source.outputURL, to: shareURL, keeping: selection,
                    expected: source.expectedIdentity, viewHint: source.viewHint
                )
            } else if let hint = source.viewHint {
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
    private struct WeakViewBox {
        weak var view: NSView?
        init(_ view: NSView?) { self.view = view }
    }

    private enum ServiceState {
        case awaitingSelection(picker: NSSharingServicePicker?, anchorView: WeakViewBox, windowCloseObserver: NSObjectProtocol?)
        case serviceInFlight(service: NSSharingService, anchorView: WeakViewBox)
        case terminal(snapshotReleased: Bool)
    }

    private weak var model: AppModel?
    private var serviceState: ServiceState = .awaitingSelection(picker: nil, anchorView: WeakViewBox(nil), windowCloseObserver: nil)

    let id: UUID
    let preparedItem: PreparedShareItem?

    init(model: AppModel, preparedItem: PreparedShareItem? = nil, id: UUID = UUID()) {
        self.model = model
        self.preparedItem = preparedItem
        self.id = id
    }

    func present(items: [Any], from sourceView: NSView) {
        guard case .awaitingSelection(picker: nil, anchorView: _, windowCloseObserver: _) = serviceState else { return }
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = self
        var observer: NSObjectProtocol?
        if let window = sourceView.window {
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.model?.clearShareSession(self)
                }
            }
        }
        serviceState = .awaitingSelection(picker: picker, anchorView: WeakViewBox(sourceView), windowCloseObserver: observer)
        picker.show(relativeTo: sourceView.bounds, of: sourceView, preferredEdge: .minY)
    }

    func finish() {
        guard case .awaitingSelection(let picker, _, let observer) = serviceState else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        picker?.delegate = nil
        picker?.close()
        serviceState = .terminal(snapshotReleased: false)
    }

    func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        if case .awaitingSelection = serviceState, preparedItem != nil { return self }
        return nil
    }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard case .awaitingSelection(let picker, let anchorView, let observer) = serviceState else { return }
        guard let service, preparedItem != nil else { model?.clearShareSession(self); return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        picker?.delegate = nil
        serviceState = .serviceInFlight(service: service, anchorView: anchorView)
        service.delegate = self
        if model?.shareDidStart(from: self) != true {
            service.delegate = nil
            serviceState = .awaitingSelection(picker: nil, anchorView: anchorView, windowCloseObserver: nil)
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
        guard case .serviceInFlight(_, let anchorBox) = serviceState, let anchorView = anchorBox.view else { return nil }
        positioningRect.pointee = anchorView.bounds
        preferredEdge.pointee = .minY
        return anchorView
    }

    func releasePreparedSnapshot() {
        guard case .terminal(snapshotReleased: false) = serviceState, let preparedItem else { return }
        serviceState = .terminal(snapshotReleased: true)
        ShareSnapshotStorage.remove(preparedItem.shareDirectory)
    }

    private func finishService(_ sharingService: NSSharingService) -> Bool {
        guard case .serviceInFlight(let selected, _) = serviceState, selected === sharingService else { return false }
        selected.delegate = nil
        serviceState = .terminal(snapshotReleased: false)
        return true
    }
}
