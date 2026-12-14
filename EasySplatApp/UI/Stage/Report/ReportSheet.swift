import SwiftUI
import UniformTypeIdentifiers

struct ReportSheet: View {
    let projectURL: URL
    @Binding var notes: String
    var notesStatus: AppModel.NotesSaveState
    var onLoadNotes: (String) -> Void
    var onDone: (() -> Void)?

    @State private var loaded: LoadedReport?
    @State private var thumbnails = ReportThumbnails()
    @State private var coverage: CoverageRing?

    static let width = ReportGrid.screen.width + ReportGrid.screenMargin * 2
    static let maximumHeight: CGFloat = 560
    static let cornerClearance: CGFloat = 16
    static let emptyHeight: CGFloat = 160

    init(
        projectURL: URL,
        notes: Binding<String>,
        notesStatus: AppModel.NotesSaveState = .idle,
        onLoadNotes: @escaping (String) -> Void = { _ in },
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
            onDone: onDone
        )
        .frame(width: Self.width)
        .frame(maxHeight: Self.maximumHeight)
        .task(id: projectURL) {
            if loaded == nil {
                async let ring = Task.detached(priority: .utility) { CoverageRing.load(projectURL: projectURL) }.value
                let result = await ProjectReport.loadWithNotes(projectURL: projectURL)
                guard !Task.isCancelled else { return }
                if let result { onLoadNotes(result.notes) }
                loaded = result.map { .report($0.report) } ?? .unreadable
                coverage = await ring
            }
            if case .report(let report) = loaded, !thumbnails.isLoaded, let registration = report.registration {
                let names = ReportUnplacedPhotos.shownFrames(registration).map(\.name)
                let images = await ReportThumbnails.load(projectURL: projectURL, names: names)
                guard !Task.isCancelled else { return }
                thumbnails = images
            }
        }
    }
}

private struct ReportSheetContent: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var contrast
    let loaded: ReportSheet.LoadedReport?
    let thumbnails: ReportThumbnails
    let coverage: CoverageRing?
    @Binding var notes: String
    let notesStatus: AppModel.NotesSaveState
    let onDone: (() -> Void)?

    @State private var exportedPDF: ReportPDFFile?
    @State private var isExporting = false
    @State private var exportFailure: String?

    private let grid = ReportGrid.screen

    private var report: ProjectReport? {
        if case .report(let report) = loaded { return report }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                column
                ScrollView { column }
                    .contentMargins(.top, ReportSheet.cornerClearance, for: .scrollIndicators)
            }
            Divider()
            buttons
                .padding(ReportGrid.screenMargin)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.reportGrid, grid)
        .environment(\.reportPalette, ReportPalette.screen.adjusted(for: contrast))
        .onExitCommand(perform: close)
        .fileExporter(
            isPresented: $isExporting,
            document: exportedPDF,
            contentType: .pdf,
            defaultFilename: report.map(\.title)
        ) { result in
            if case .failure(let error) = result { exportFailure = error.localizedDescription }
            exportedPDF = nil
        }
        .alert("Couldn’t save PDF", isPresented: Binding(
            get: { exportFailure != nil },
            set: { if !$0 { exportFailure = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(exportFailure ?? "")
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
                    .disabled(!thumbnails.isLoaded && report?.registration != nil)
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
        guard let report, let data = ReportPDF.render(
            report: report,
            thumbnails: thumbnails,
            coverage: coverage,
            notes: notes
        ) else {
            exportFailure = "The PDF couldn’t be drawn."
            return
        }
        exportedPDF = ReportPDFFile(data: data)
        isExporting = true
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
                ReportUnplacedPhotos(registration: unplaced, thumbnails: thumbnails)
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
