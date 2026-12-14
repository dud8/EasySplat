import AppKit
import EasySplatCore
import MetalSplatter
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
    private var fileBytes: Int64?

    let kind: ExportOptions.Kind
    let filter: SplatFilter
    var isFilterActive: Bool { filter.isActive }
    let view: SplatExportView?
    let preview: ExportPreview?
    var dismiss: () -> Void = {}
    weak var window: NSWindow?

    private let app: AppModel
    private let presentedSource: AppModel.CurrentSplatPublicationSource?
    private weak var viewport: ViewportModel?
    private var selection: SplatSelection?
    private var selectionTask: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var workToken: UUID?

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
        let filter = viewport.map { $0.settledFilter ?? $0.filter } ?? .none
        self.filter = filter
        self.view = view
        var options = ExportOptions.load(from: .standard)
        options.kind = kind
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
        refreshSelection()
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
        let dimensions = "\(pixels.width) × \(pixels.height)"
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
        guard work == nil, canExport else { return }
        let kind = kind
        let options = self.options
        let token = UUID()
        workToken = token
        begin(fraction: kind == .video ? 0 : nil, status: "Preparing…")
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await validatedSource(includingOpeningView: kind == .splat)
                let (name, type) = Self.saveName(for: kind, options: options, source: source, cleaned: appliesCleanup)
                try Task.checkCancellation()
                guard let destination = await Self.chooseDestination(name: name, type: type, window: window),
                      !Task.isCancelled else {
                    if workToken == token {
                        work = nil
                        phase = .editing
                    }
                    return
                }
                let ticket = app.beginConfirmedExport()
                do {
                    try source.checkSource()
                    let selected = try SelectedExportDestination(destination)
                    try await run(kind, options: options, source: source, to: selected, token: token)
                    if workToken == token {
                        work = nil
                        phase = .finished(destination)
                    }
                    app.finishConfirmedExport(ticket, failed: false)
                } catch {
                    if workToken == token { fail(error) }
                    let failed = !(error is CancellationError)
                    if failed, workToken != token {
                        app.actionFailure = AppModel.ActionFailurePresentation(
                            title: "Couldn’t export",
                            message: error.localizedDescription
                        )
                    }
                    app.finishConfirmedExport(ticket, failed: failed)
                }
            } catch {
                if workToken == token { fail(error) }
            }
        }
    }

    func copyImage() {
        guard work == nil, let view else { return }
        let options = self.options
        let token = UUID()
        workToken = token
        begin(status: "Rendering…")
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await validatedSource()
                try await app.copyStillImage(
                    source,
                    view: view,
                    size: options.imageSize,
                    transparentBackground: options.imageTransparentBackground
                )
                if workToken == token { finish() }
            } catch {
                if workToken == token { fail(error) }
            }
        }
    }

    func cancel() {
        if let work {
            work.cancel()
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
        workToken = nil
        selectionTask?.cancel()
        work?.cancel()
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
                await selectionTask?.value
                try Task.checkCancellation()
                if let selection {
                    kept = selection
                } else {
                    kept = try await app.splatSelection(for: filter, in: source, viewport: viewport)
                }
            }
            try Task.checkCancellation()
            begin(fraction: 0, status: "Writing splats")
            try await app.exportSplat(source, keeping: kept, to: destination.url,
                                      format: options.splatFormat, selectedDestination: destination) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.workToken == token else { return }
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
            try await app.exportVideo(source, view: view, settings: options.video,
                                      to: destination.url, selectedDestination: destination) { [weak self] frame, total in
                Task { @MainActor in
                    guard let self, self.workToken == token else { return }
                    self.progress(
                        fraction: Double(frame) / Double(max(total, 1)),
                        status: "Frame \(frame) of \(total)"
                    )
                }
            }
            if workToken == token {
                progress(fraction: 1, status: "Frame \(total) of \(total)")
            }
        }
    }

    private func refreshSelection() {
        guard let source = presentedSource else { return }
        totalCount = source.expectedIdentity.vertexCount
        fileBytes = Int64(clamping: source.expectedIdentity.byteCount)
        keptCount = isFilterActive ? nil : totalCount
        guard kind == .splat, isFilterActive else { return }
        selectionTask = Task { [weak self, weak viewport, app, filter] in
            guard let kept = try? await app.splatSelection(for: filter, in: source, viewport: viewport),
                  !Task.isCancelled else { return }
            self?.selection = kept
            self?.keptCount = kept.count
        }
    }

    private func begin(fraction: Double? = nil, status: String) {
        phase = .working(fraction: fraction, status: status)
    }

    private func progress(fraction: Double, status: String) {
        guard case .working = phase else { return }
        phase = .working(fraction: min(max(fraction, 0), 1), status: status)
    }

    private func finish() {
        work = nil
        phase = .editing
        close()
    }

    private func fail(_ error: Error) {
        work = nil
        if error is CancellationError {
            phase = .editing
            return
        }
        phase = .failed(error.localizedDescription)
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
