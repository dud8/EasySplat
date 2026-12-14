import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ReportSheet: View {
    let projectURL: URL
    @Binding var notes: String
    var notesStatus: AppModel.NotesSaveState
    var onLoadNotes: (String, ProjectReference?) -> Void
    var onDone: (() -> Void)?

    @Environment(\.displayScale) private var displayScale
    @State private var loaded: LoadedReport?
    @State private var thumbnails = ReportThumbnails()
    @State private var coverage: CoverageRing?
    @State private var heightLimit = ReportSheet.maximumHeight
    @State private var sheetWindow = SheetWindow()

    static let width = ReportGrid.screen.width + ReportGrid.screenMargin * 2
    /// Used until the sheet knows its parent window.
    static let maximumHeight: CGFloat = 560
    static let cornerClearance: CGFloat = 16
    static let emptyHeight: CGFloat = 160
    /// Room for the button row beneath the smallest content.
    static let buttonRowAllowance: CGFloat = 80

    init(
        projectURL: URL,
        notes: Binding<String>,
        notesStatus: AppModel.NotesSaveState = .idle,
        onLoadNotes: @escaping (String, ProjectReference?) -> Void = { _, _ in },
        onDone: (() -> Void)? = nil
    ) {
        self.projectURL = projectURL
        _notes = notes
        self.notesStatus = notesStatus
        self.onLoadNotes = onLoadNotes
        self.onDone = onDone
    }

    enum LoadedReport {
        case report(ProjectReport)
        case unreadable
    }

    var body: some View {
        ReportSheetContent(
            loaded: loaded,
            thumbnails: thumbnails,
            coverage: coverage,
            notes: $notes,
            notesStatus: notesStatus,
            heightLimit: heightLimit,
            onDone: onDone
        )
        .frame(width: Self.width)
        .frame(maxHeight: heightLimit)
        .background(WindowReader { window in
            sheetWindow.window = window
            Task { @MainActor in updateHeightLimit() }
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            if concerns(note) { updateHeightLimit() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { note in
            if concerns(note) { updateHeightLimit() }
        }
        // AppKit attaches the sheet to its parent after the reader sees the window
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if concerns(note) { updateHeightLimit() }
        }
        .task(id: projectURL) {
            if loaded == nil {
                let folder = ProjectFolderID(at: projectURL)
                let result = await ProjectReport.loadWithNotes(projectURL: projectURL)
                guard !Task.isCancelled else { return }
                guard let result, let folder, folder == ProjectFolderID(at: projectURL) else {
                    loaded = .unreadable
                    return
                }
                let id = result.report.identity.projectID.flatMap(UUID.init(uuidString:))
                onLoadNotes(result.notes, id.map { ProjectReference(id: $0, folder: folder) })
                loaded = .report(result.report)
            }
            if case .report(let report) = loaded, !thumbnails.isLoaded {
                let names = report.registration.map { ReportUnplacedPhotos.shownFrames($0).map(\.name) } ?? []
                let size = ReportThumbnails.maxPixelSize(
                    tileHeight: ReportGrid.screen.type(ReportUnplacedPhotos.tileHeight),
                    ratio: ReportThumbnails.widestRatio(report.capture),
                    displayScale: displayScale
                )
                await loadCoverageAndThumbnails(names: names, maxPixelSize: size)
            }
        }
    }

    // each arrival lands on its own, so the dial never waits for photos
    private func loadCoverageAndThumbnails(names: [String], maxPixelSize: Int) async {
        let projectURL = projectURL
        var pendingImages: [String: CGImage] = [:]
        var lastFlush = ContinuousClock.now
        let flushInterval: Duration = .milliseconds(75)
        await withTaskGroup(of: ReportArrival.self) { group in
            group.addTask {
                .coverage(await Task.detached(priority: .utility) { CoverageRing.load(projectURL: projectURL) }.value)
            }
            if !names.isEmpty {
                group.addTask {
                    let sources = await ReportThumbnails.sources(projectURL: projectURL, names: names)
                    return .sources(sources.urls, photoNames: sources.photoNames)
                }
            }
            while let arrival = await group.next() {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                switch arrival {
                case .coverage(let measured):
                    coverage = measured
                case .sources(let urls, let photoNames):
                    thumbnails.photoNames = photoNames
                    for name in names {
                        guard let url = urls[name] else { continue }
                        group.addTask {
                            .image(name, await CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize, lane: .background))
                        }
                    }
                case .image(let name, let image):
                    if let image { pendingImages[name] = image }
                    if !pendingImages.isEmpty, lastFlush.duration(to: .now) >= flushInterval {
                        thumbnails.images.merge(pendingImages) { _, new in new }
                        pendingImages.removeAll(keepingCapacity: true)
                        lastFlush = .now
                    }
                }
            }
        }
        guard !Task.isCancelled else { return }
        if !pendingImages.isEmpty {
            thumbnails.images.merge(pendingImages) { _, new in new }
        }
        thumbnails.isLoaded = true
    }

    private func concerns(_ note: Notification) -> Bool {
        guard let window = sheetWindow.window, let object = note.object as? NSWindow else { return false }
        return object === window || object === window.sheetParent
    }

    private func updateHeightLimit() {
        guard let window = sheetWindow.window else { return }
        let parentWindow = window.sheetParent
        let parent = parentWindow?.contentLayoutRect.height ?? .infinity
        let screen = (parentWindow?.screen ?? window.screen)?.visibleFrame.height ?? .infinity
        let limit = min(parent - Theme.Sheet.margin * 2, screen - Theme.Sheet.margin * 4)
        guard limit.isFinite else { return }
        let next = max(Self.emptyHeight + Self.buttonRowAllowance, limit.rounded(.down))
        if next != heightLimit { heightLimit = next }
    }
}

@MainActor
private final class SheetWindow {
    weak var window: NSWindow?
}

private enum ReportArrival: Sendable {
    case coverage(CoverageRing?)
    case sources([String: URL], photoNames: [String: String])
    case image(String, CGImage?)
}

private struct ReportSheetContent: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let loaded: ReportSheet.LoadedReport?
    let thumbnails: ReportThumbnails
    let coverage: CoverageRing?
    @Binding var notes: String
    let notesStatus: AppModel.NotesSaveState
    let heightLimit: CGFloat
    let onDone: (() -> Void)?

    private enum PDFExportState {
        case idle
        case rendering(Task<Void, Never>)
        case saving(ReportPDFFile)
        case failed(String)

        var isRendering: Bool {
            if case .rendering = self { return true }
            return false
        }
        var file: ReportPDFFile? {
            if case .saving(let file) = self { return file }
            return nil
        }
        var failure: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    @State private var pdfState: PDFExportState = .idle
    @State private var contentHeight = ReportSheet.emptyHeight
    @State private var animatesHeight = false
    @State private var buttonRowHeight: CGFloat = 0

    private var exporterPresented: Binding<Bool> {
        Binding(
            get: { if case .saving = pdfState { return true }; return false },
            set: { if !$0, case .saving = pdfState { pdfState = .idle } }
        )
    }

    private var failureAlertPresented: Binding<Bool> {
        Binding(
            get: { if case .failed = pdfState { return true }; return false },
            set: { if !$0, case .failed = pdfState { pdfState = .idle } }
        )
    }

    private let grid = ReportGrid.screen

    private var report: ProjectReport? {
        if case .report(let report) = loaded { return report }
        return nil
    }

    private var isSettled: Bool {
        guard let loaded else { return false }
        guard case .report(let report) = loaded else { return true }
        return thumbnails.isLoaded || report.registration == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            // one tree at every height, so the notes editor keeps focus, selection and undo
            ScrollView {
                column.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    contentHeight = height
                    // the first height of the finished report lands as is; only changes after it animate
                    if isSettled, !animatesHeight {
                        Task { @MainActor in animatesHeight = true }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .contentMargins(.top, ReportSheet.cornerClearance, for: .scrollIndicators)
            .frame(height: max(0, min(contentHeight, heightLimit - buttonRowHeight)))
            .animation(animatesHeight ? Theme.Motion.animation(.reveal, reduceMotion: reduceMotion) : nil, value: contentHeight)
            VStack(spacing: 0) {
                Divider()
                buttons
                    .padding(ReportGrid.screenMargin)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { buttonRowHeight = $0 }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.reportGrid, grid)
        .environment(\.reportPalette, ReportPalette.screen.adjusted(for: contrast))
        .onExitCommand(perform: close)
        .onDisappear {
            if case .rendering(let task) = pdfState {
                task.cancel()
                pdfState = .idle
            }
        }
        .fileExporter(
            isPresented: exporterPresented,
            document: pdfState.file,
            contentType: .pdf,
            defaultFilename: report.map(\.title)
        ) { result in
            if case .failure(let error) = result {
                pdfState = .failed(error.localizedDescription)
            } else {
                pdfState = .idle
            }
        }
        .alert("Couldn’t save PDF", isPresented: failureAlertPresented) {
            Button("OK") {}
        } message: {
            Text(pdfState.failure ?? "")
        }
    }

    private var column: some View {
        Group {
            if let report {
                ReportScreenBody(
                    content: ReportContent(report: report),
                    thumbnails: thumbnails,
                    coverage: coverage,
                    notes: $notes,
                    notesStatus: notesStatus
                )
            } else if case .unreadable = loaded {
                EmptyStateView(message: "This project’s files couldn’t be read.")
                    .frame(minHeight: ReportSheet.emptyHeight)
            }
        }
        .frame(width: grid.width, alignment: .leading)
        .padding(.leading, ReportGrid.screenMargin)
        .padding(.vertical, ReportGrid.screenMargin)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var buttons: some View {
        HStack {
            Menu("Export Report") {
                Button("PDF…", action: exportPDF)
                    .disabled(pdfState.isRendering || (!thumbnails.isLoaded && report?.registration != nil))
                Divider()
                Button("Copy JSON") {
                    guard let report, let json = try? ReportExport.json(report) else { return }
                    ReportPasteboard.copy(json)
                }
                Button("Copy LaTeX Row") {
                    guard let report else { return }
                    ReportPasteboard.copy(ReportExport.latexRow(report))
                }
            }
            .menuIndicator(.visible)
            .fixedSize()
            .disabled(report == nil)
            .accessibilityIdentifier("report.export")
            Spacer()
            Button("Done", action: close)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func exportPDF() {
        guard let report, case .idle = pdfState else { return }
        let thumbnails = thumbnails
        let coverage = coverage
        let notes = notes
        let task = Task { @MainActor in
            guard let data = await ReportPDF.render(
                report: report,
                thumbnails: thumbnails,
                coverage: coverage,
                notes: notes
            ) else {
                guard !Task.isCancelled else {
                    if case .rendering = pdfState { pdfState = .idle }
                    return
                }
                pdfState = .failed("The PDF couldn’t be drawn.")
                return
            }
            guard !Task.isCancelled else {
                if case .rendering = pdfState { pdfState = .idle }
                return
            }
            pdfState = .saving(ReportPDFFile(data: data))
        }
        pdfState = .rendering(task)
    }

    private func close() {
        if let onDone { onDone() } else { dismiss() }
    }
}

struct ReportScreenBody: View {
    @Environment(\.reportPalette) private var palette
    let content: ReportContent
    let thumbnails: ReportThumbnails
    let coverage: CoverageRing?
    @Binding var notes: String
    let notesStatus: AppModel.NotesSaveState

    @AppStorage("EasySplatProjectInfoDetailsExpanded") private var isDetailsExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: ReportMetrics.sectionSpacing) {
            ReportLede(content: content, coverage: coverage)
            if let unplaced = content.unplaced {
                ReportUnplacedPhotos(
                    registration: unplaced,
                    thumbnails: thumbnails,
                    placeholderRatio: ReportThumbnails.widestRatio(content.report.capture)
                )
            }
            if let timing = content.timing {
                ReportPhaseLine(timing: timing)
            }
            ReportSection("Notes") {
                notesEditor
            }
            if content.hasDetails {
                DisclosureGroup(isExpanded: $isDetailsExpanded) {
                    ReportDetails(content: content)
                        .padding(.top, 14)
                } label: {
                    ReportSectionTitle("Details")
                }
                .accessibilityIdentifier("report.details")
            }
        }
    }

    private var notesEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextEditor(text: $notes)
                .font(.system(size: Theme.FontSize.body))
                .textEditorStyle(.plain)
                .writingToolsBehavior(.disabled)
                .scrollIndicators(.never)
                .frame(minHeight: 72)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .accessibilityLabel("Project notes")
                .accessibilityIdentifier("report.notes")
            if case .failed(let message) = notesStatus {
                Text(message)
                    .font(.system(size: ReportMetrics.captionSize))
                    .foregroundStyle(Theme.failure)
                    .accessibilityLabel("Notes status: \(message)")
            }
        }
    }
}

struct ReportPDFFile: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
