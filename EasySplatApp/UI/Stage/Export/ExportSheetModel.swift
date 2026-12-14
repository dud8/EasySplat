import AppKit
import Combine
import EasySplatCore
import MetalSplatter
import os
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ExportSheetModel: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case editing
        case working(fraction: Double?, status: String)
        case failed(String)
        case finished(URL)
    }

    @Published var options: ExportOptions {
        didSet {
            guard options != oldValue else { return }
            options.save(to: .standard)
            preview?.subject = previewSubject
        }
    }
    @Published private(set) var phase: Phase = .editing {
        didSet { preview?.suspend(isWorking || finishedURL != nil) }
    }
    @Published private(set) var keptCount: Int?
    @Published private(set) var totalCount: Int?
    @Published private(set) var previewFailure: String?
    private var fileBytes: Int64?

    let kind: ExportOptions.Kind
    let filter: SplatFilter
    var isFilterActive: Bool { filter.isActive }
    let view: SplatExportView?
    let preview: ExportPreview?
    var dismiss: () -> Void = {}
    weak var window: NSWindow? {
        didSet { if window !== oldValue { observeVisibility() } }
    }

    private struct ActiveWork {
        let token: UUID
        let task: Task<Void, Never>
    }

    private enum SelectionLoad {
        case notNeeded
        case loading(Task<Void, Never>)
        case loaded(SplatSelection)
        case failed
    }

    private let app: AppModel
    private let presentedSource: AppModel.CurrentSplatPublicationSource?
    private weak var viewport: ViewportModel?
    private var selectionLoad: SelectionLoad = .notNeeded
    private var activeWork: ActiveWork?
    private var visibility: AnyCancellable?
    private var parentAttachment: AnyCancellable?
    private var thermal: AnyCancellable?

    init(
        app: AppModel,
        viewport: ViewportModel?,
        kind: ExportOptions.Kind = .splat
    ) {
        self.app = app
        let source = app.displayedSplatForExport
        presentedSource = source
        self.viewport = viewport
        self.kind = kind
        let view = viewport.flatMap(SplatExportView.init(viewport:))
        let filter = viewport?.exportFilter ?? .none
        self.filter = filter
        self.view = view
        var options = ExportOptions.load(from: .standard)
        options.kind = kind
        if kind == .splat, filter.isActive { options.splatContent = .cleaned }
        self.options = options
        options.save(to: .standard)
        preview = view.map { view in
            ExportPreview(view: view, subject: Self.previewSubject(kind: kind, options: options, view: view, filter: filter)) { [app] in
                guard let source else { throw ExportRequestError.nothingOnStage }
                try source.checkSource()
                return try await app.makeExportRenderer().open(
                    url: source.outputURL, expectedSplatCount: source.expectedIdentity.vertexCount
                )
            }
        }
        preview?.$content.map(\.failure).removeDuplicates().assign(to: &$previewFailure)
        thermal = SystemConditions.shared.$thermalState.sink { [weak preview] state in
            if state == .critical { preview?.isPaused = true }
        }
        refreshSelection()
    }

    // not on inactivity: people watch the move beside another app
    private func observeVisibility() {
        visibility = nil
        parentAttachment = nil
        guard let window, let preview else { return }
        // before AppKit attaches and orders in the sheet its occlusion state reads hidden, so the
        // preview keeps playing until then; afterwards the sheet's own visibility decides
        guard window.sheetParent != nil else {
            parentAttachment = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)
                .first()
                .sink { [weak self] _ in self?.observeVisibility() }
            return
        }
        visibility = window.visibilityPublisher().sink { [weak preview] in preview?.setHidden(.window, !$0) }
    }

    var isWorking: Bool {
        if case .working = phase { return true }
        return false
    }

    var errorMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    var finishedURL: URL? {
        if case .finished(let url) = phase { return url }
        return nil
    }

    private var appliesCleanup: Bool {
        isFilterActive && options.splatContent == .cleaned
    }

    var canExport: Bool {
        switch kind {
        case .splat: !appliesCleanup || keptCount.map { $0 > 0 } ?? true
        case .video, .image: view != nil
        }
    }

    private var previewSubject: ExportPreview.Subject {
        Self.previewSubject(kind: kind, options: options, view: view, filter: filter)
    }

    static func previewSubject(
        kind: ExportOptions.Kind,
        options: ExportOptions,
        view: SplatExportView?,
        filter: SplatFilter
    ) -> ExportPreview.Subject {
        switch kind {
        case .video:
            return .video(options.video.normalized)
        case .image:
            let pixels = options.imageSize.pixels(forViewPoints: view?.pointSize ?? CGSize(width: 16, height: 9))
            return .still(width: pixels.width, height: pixels.height, transparent: options.imageTransparentBackground)
        case .splat:
            return .splats(cleaned: filter.isActive && options.splatContent == .cleaned)
        }
    }

    var previewAspect: CGFloat {
        switch previewSubject {
        case .video(let settings): CGFloat(settings.resolution.width) / CGFloat(settings.resolution.height)
        case .still(let width, let height, _): CGFloat(width) / CGFloat(max(height, 1))
        case .splats: CGFloat(view?.aspectRatio ?? 16.0 / 9.0)
        }
    }

    var showsTransparency: Bool {
        switch kind {
        case .video: options.video.keepsAlpha
        case .image: options.imageTransparentBackground
        case .splat: false
        }
    }

    var videoEstimate: String {
        let splats = totalCount ?? 1_000_000
        let estimate = ExportEstimate.video(options.video.normalized, splats: splats)
        let size = ByteCountFormatter.string(fromByteCount: estimate.bytes, countStyle: .file)
        let time = ExportEstimate.approximateDuration(estimate.seconds).replacingOccurrences(of: "about ", with: "")
        func glued(_ text: String) -> String { text.replacingOccurrences(of: " ", with: "\u{00A0}") }
        return "About \(glued(size)) and \(glued(time)) to render"
    }

    var keptSplats: String? { keptCount.map(Self.splats) }
    var allSplats: String? { totalCount.map(Self.splats) }

    func splatSize(format: ExportOptions.SplatFormat, cleaned: Bool? = nil) -> String? {
        let count = (cleaned ?? appliesCleanup) ? keptCount : totalCount
        guard let count, let totalCount, let fileBytes, fileBytes > 0 else { return nil }
        let bytes = switch format {
        case .ply: ExportEstimate.plyBytes(splats: count, fileBytes: fileBytes, fileSplats: totalCount)
        case .spz: format.estimatedBytes(rows: count, sourceRows: totalCount, sourceBytes: UInt64(fileBytes))
        }
        guard let bytes else { return nil }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return format == .ply ? size : "about \(size)"
    }

    func imageSizeTitle(_ size: SplatStillSize) -> String {
        let pixels = size.pixels(forViewPoints: view?.pointSize ?? CGSize(width: 1280, height: 720))
        let dimensions = "\(pixels.width)×\(pixels.height)"
        return size == .uhd ? "4K, \(dimensions)" : dimensions
    }

    private static func splats(_ count: Int) -> String {
        "\(count.formatted()) \(count == 1 ? "splat" : "splats")"
    }

    private func validatedSource(includingOpeningView: Bool = false) async throws -> AppModel.CurrentSplatPublicationSource {
        guard let presentedSource, app.displayedSplatForExport?.matches(presentedSource) == true else {
            throw CurrentSplatExportError.changedSource
        }
        let source = try await app.validatedCurrentSplatForPublication(includingOpeningView: includingOpeningView)
        guard presentedSource.matches(source) else { throw CurrentSplatExportError.changedSource }
        return source
    }

    func export() {
        guard activeWork == nil, canExport else { return }
        let kind = kind
        let options = self.options
        let token = UUID()
        begin(fraction: kind == .video ? 0 : nil, status: "Preparing…")
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await validatedSource(includingOpeningView: kind == .splat)
                let (name, type) = Self.saveName(for: kind, options: options, source: source, cleaned: appliesCleanup)
                try Task.checkCancellation()
                guard let destination = await Self.chooseDestination(name: name, type: type, window: window),
                      !Task.isCancelled else {
                    finishWork(token: token, to: .editing)
                    return
                }
                let ticket = app.beginConfirmedExport()
                do {
                    try source.checkSource()
                    let selected = try SelectedExportDestination(destination)
                    try await run(kind, options: options, source: source, to: selected, token: token)
                    finishWork(token: token, to: .finished(destination))
                    app.finishConfirmedExport(ticket, failed: false)
                } catch {
                    let failed = !(error is CancellationError)
                    if activeWork?.token == token {
                        fail(error, token: token)
                    } else if failed {
                        app.actionFailure = AppModel.ActionFailurePresentation(
                            title: "Couldn’t export",
                            message: error.localizedDescription
                        )
                    }
                    app.finishConfirmedExport(ticket, failed: failed)
                }
            } catch {
                fail(error, token: token)
            }
        }
        activeWork = ActiveWork(token: token, task: task)
    }

    func copyImage() {
        guard activeWork == nil, let view else { return }
        let options = self.options
        let token = UUID()
        begin(status: "Rendering…")
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await validatedSource()
                try await app.copyStillImage(
                    source,
                    view: view,
                    size: options.imageSize,
                    transparentBackground: options.imageTransparentBackground
                )
                if activeWork?.token == token { finish(token: token) }
            } catch {
                fail(error, token: token)
            }
        }
        activeWork = ActiveWork(token: token, task: task)
    }

    func cancel() {
        if let activeWork {
            activeWork.task.cancel()
            return
        }
        close()
    }

    func close() {
        stop()
        dismiss()
    }

    func showInFinder() {
        guard let url = finishedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func stop() {
        activeWork?.task.cancel()
        activeWork = nil
        if case .loading(let task) = selectionLoad {
            task.cancel()
            selectionLoad = .notNeeded
        }
        if case .working = phase { phase = .editing }
        visibility = nil
        parentAttachment = nil
        thermal = nil
        preview?.stop()
    }

    private func run(
        _ kind: ExportOptions.Kind,
        options: ExportOptions,
        source: AppModel.CurrentSplatPublicationSource,
        to destination: SelectedExportDestination,
        token: UUID
    ) async throws {
        switch kind {
        case .splat:
            var kept: SplatSelection?
            if isFilterActive && options.splatContent == .cleaned {
                begin(status: "Applying cleanup…")
                if case .loading(let task) = selectionLoad {
                    await withTaskCancellationHandler {
                        await task.value
                    } onCancel: {
                        task.cancel()
                    }
                }
                try Task.checkCancellation()
                if case .loaded(let existing) = selectionLoad {
                    kept = existing
                } else {
                    let selected = try await app.splatSelection(for: filter, in: source, viewport: viewport)
                    selectionLoad = .loaded(selected)
                    keptCount = selected.count
                    kept = selected
                }
            }
            try Task.checkCancellation()
            begin(fraction: 0, status: "Writing splats")
            let gate = ExportProgressGate()
            try await app.exportSplat(source, keeping: kept, to: destination.url,
                                      format: options.splatFormat, selectedDestination: destination) { [weak self] fraction in
                guard gate.shouldEmit(force: fraction <= 0 || fraction >= 1) else { return }
                Task { @MainActor in
                    guard let self, self.activeWork?.token == token else { return }
                    self.progress(fraction: fraction, status: "Writing splats")
                }
            }
        case .image:
            guard let view else { throw ExportRequestError.nothingOnStage }
            begin(status: "Rendering…")
            try await app.exportStillImage(
                source,
                view: view,
                size: options.imageSize,
                transparentBackground: options.imageTransparentBackground,
                to: destination.url,
                selectedDestination: destination
            )
        case .video:
            guard let view else { throw ExportRequestError.nothingOnStage }
            let total = options.video.normalized.frameCount
            begin(fraction: 0, status: "Preparing…")
            let gate = ExportProgressGate()
            try await app.exportVideo(source, view: view, settings: options.video,
                                      to: destination.url, selectedDestination: destination) { [weak self] frame, total in
                guard gate.shouldEmit(force: frame <= 0 || frame >= total) else { return }
                Task { @MainActor in
                    guard let self, self.activeWork?.token == token else { return }
                    self.progress(
                        fraction: Double(frame) / Double(max(total, 1)),
                        status: "Frame \(frame.formatted()) of \(total.formatted())"
                    )
                }
            }
            if activeWork?.token == token {
                progress(fraction: 1, status: "Frame \(total.formatted()) of \(total.formatted())")
            }
        }
    }

    private func refreshSelection() {
        guard let source = presentedSource else { return }
        totalCount = source.expectedIdentity.vertexCount
        fileBytes = Int64(clamping: source.expectedIdentity.byteCount)
        keptCount = isFilterActive ? nil : totalCount
        guard kind == .splat, isFilterActive else {
            selectionLoad = .notNeeded
            return
        }
        let task = Task { [weak self, weak viewport, app, filter] in
            do {
                let kept = try await app.splatSelection(for: filter, in: source, viewport: viewport)
                guard !Task.isCancelled, let self else { return }
                self.selectionLoad = .loaded(kept)
                self.keptCount = kept.count
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.selectionLoad = .failed
            }
        }
        selectionLoad = .loading(task)
    }

    private func begin(fraction: Double? = nil, status: String) {
        phase = .working(fraction: fraction, status: status)
    }

    private func progress(fraction: Double, status: String) {
        guard case .working = phase else { return }
        let safe = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let next = Phase.working(fraction: safe, status: status)
        guard phase != next else { return }
        phase = next
    }

    private func finishWork(token: UUID, to nextPhase: Phase) {
        guard activeWork?.token == token else { return }
        activeWork = nil
        phase = nextPhase
    }

    private func finish(token: UUID) {
        finishWork(token: token, to: .editing)
        close()
    }

    private func fail(_ error: Error, token: UUID) {
        finishWork(token: token, to: error is CancellationError ? .editing : .failed(error.localizedDescription))
    }

    static func saveName(
        for kind: ExportOptions.Kind,
        options: ExportOptions,
        source: AppModel.CurrentSplatPublicationSource,
        cleaned: Bool
    ) -> (name: String, type: UTType) {
        switch kind {
        case .splat:
            let format = options.splatFormat
            let type = format.contentType
            return cleaned || format != .ply
                ? (AppModel.exportFilename(for: source, suffix: cleaned ? " (Cleaned)" : "", fileExtension: format.fileExtension), type)
                : (source.defaultFilename, type)
        case .image:
            return (AppModel.exportFilename(for: source, suffix: "", fileExtension: "png"), .png)
        case .video:
            let suffix = switch options.video.move {
            case .orbit: " Orbit"
            case .swing: " Swing"
            case .dollyIn: " Dolly"
            }
            let codec = options.video.codec
            return (
                AppModel.exportFilename(for: source, suffix: suffix, fileExtension: codec.fileExtension),
                codec == .hevc ? .mpeg4Movie : .quickTimeMovie
            )
        }
    }

    static func chooseDestination(name: String, type: UTType, window: NSWindow? = nil) async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowsOtherFileTypes = false
        panel.allowedContentTypes = [type]
        // The save panel appends dynamic type extensions even when shown.
        if type.isDynamic, let ext = type.preferredFilenameExtension,
           name.lowercased().hasSuffix("." + ext.lowercased()) {
            panel.nameFieldStringValue = String(name.dropLast(ext.count + 1))
        } else {
            panel.nameFieldStringValue = name
        }
        let window = window ?? NSApp.keyWindow
        return await withCheckedContinuation { continuation in
            let completion: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let window {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }
}

private final class ExportProgressGate: Sendable {
    private let interval: Duration
    private let lastEmittedAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    init(interval: Duration = .milliseconds(80)) {
        self.interval = interval
    }

    func shouldEmit(force: Bool) -> Bool {
        let now = ContinuousClock.now
        return lastEmittedAt.withLock { last in
            guard force || last == nil || last.map({ $0.duration(to: now) >= interval }) == true else {
                return false
            }
            last = now
            return true
        }
    }
}
