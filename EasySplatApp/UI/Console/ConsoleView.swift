import AppKit
import EasySplatCore
import SwiftUI

struct ConsoleView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: ConsoleLogStore

    @State private var query = ""
    @State private var filter: ConsoleFilter = .all
    @State private var savedLog = SavedLog()
    @State private var displayedCount = 0
    @State private var isSearchFocused = false
    @State private var didCopy = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var source: ConsoleSource {
        ConsoleSource.resolve(
            isRunActive: model.isRunActive,
            isRunInBackground: model.isRunInBackground,
            hasLiveLines: !store.lines.isEmpty,
            viewedProjectURL: model.currentProjectURL
        )
    }

    private var feed: ConsoleFeed {
        switch source {
        case .live:
            if filter == .errors {
                return ConsoleFeed(
                    lines: store.errorLines,
                    firstNumber: store.droppedErrorLineCount,
                    resetKey: "live-errors-\(store.generation)"
                )
            }
            return ConsoleFeed(lines: store.lines, firstNumber: store.droppedLineCount, resetKey: "live-\(store.generation)")
        case .projectLog(let url):
            let lines = savedLog.url == url ? savedLog.lines : []
            return ConsoleFeed(lines: lines, firstNumber: 0, resetKey: "\(url.path)#\(savedLog.revision)")
        case .none:
            return ConsoleFeed(lines: [], firstNumber: 0, resetKey: "none")
        }
    }

    private var lineFilter: ConsoleFilter {
        source == .live && filter == .errors ? .all : filter
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { toolbarContent }
                .searchable(text: $query, isPresented: $isSearchFocused, placement: .toolbar, prompt: "Search")
                .navigationTitle("Console")
        }
        .frame(
            minWidth: ConsoleWindowController.minimumContentSize.width,
            minHeight: ConsoleWindowController.minimumContentSize.height
        )
        .onReceive(NotificationCenter.default.publisher(for: ConsoleWindowController.findRequested)) { _ in
            isSearchFocused = true
        }
        .task(id: source) { await loadSavedLogIfNeeded() }
    }

    private var content: some View {
        VStack(spacing: 0) {
            log
            MotionMirror(
                value: source == .live,
                animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)
            ) { isLive in
                VStack(spacing: 0) {
                    if isLive {
                        ConsoleRunFactsBar(live: model.liveRun, phase: model.stage.map(ProcessingPhase.forStage))
                            .transition(Theme.Motion.revealTransition(edge: .bottom, reduceMotion: reduceMotion))
                    }
                }
                .clipped()
            }
        }
    }

    private var log: some View {
        GeometryReader { proxy in
            ConsoleTextView(feed: feed, filter: lineFilter, query: query) { displayedCount = $0 }
                .frame(height: ConsoleStyle.snappedHeight(proxy.size.height))
                .clipped()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .overlay {
            if let message = Self.emptyMessage(hasLines: hasAnyLines, displayedCount: displayedCount) {
                EmptyStateView(message: message)
                    .allowsHitTesting(false)
            }
        }
    }

    private var hasAnyLines: Bool {
        switch source {
        case .live: return !store.lines.isEmpty
        case .projectLog(let url): return savedLog.url == url && !savedLog.lines.isEmpty
        case .none: return false
        }
    }

    nonisolated static func emptyMessage(hasLines: Bool, displayedCount: Int) -> String? {
        if !hasLines { return "No log yet" }
        return displayedCount == 0 ? "No matches" : nil
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Show", selection: $filter) {
                    ForEach(ConsoleFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(
                    "Filter",
                    systemImage: filter == .all
                        ? "line.3.horizontal.decrease"
                        : "line.3.horizontal.decrease.circle.fill"
                )
                .contentTransition(.symbolEffect(.replace))
            }
            .help(filter == .all ? "Filter" : "Showing \(filter.title)")
            .accessibilityValue(filter.title)
            .accessibilityIdentifier("console.filter")
        }
        ToolbarItem(placement: .primaryAction) {
            copyMenu
        }
    }

    private var copyMenu: some View {
        Menu {
            Button("Copy Lines Shown") { copyVisibleLines() }
            Button("Copy Whole Log…") { copyDetails() }
        } label: {
            Label("Copy", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .disabled(!hasAnyLines)
        .help("Copy")
    }

    nonisolated static func matchingLines(_ lines: [String], query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return lines }
        return lines.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    nonisolated static func visibleText(_ lines: [String], filter: ConsoleFilter, query: String) -> String {
        matchingLines(lines, query: query)
            .map(ConsoleLine.parse)
            .filter(filter.includes)
            .map { $0.tag + $0.message }
            .joined(separator: "\n")
    }

    private func copyVisibleLines() {
        let text = Self.visibleText(feed.lines, filter: lineFilter, query: query)
        guard !text.isEmpty else { return }
        let sanitized = ProjectDiagnosticBundle.sanitizeForSharing(text, projectURL: model.currentProjectURL)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sanitized, forType: .string)
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            didCopy = false
        }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: "Copied", .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }

    private func copyDetails() {
        switch source {
        case .live:
            model.copyTechnicalDetails(
                model.errorDetailsText ?? store.lines.joined(separator: "\n")
            )
        case .projectLog:
            model.copyTechnicalDetails(savedLog.lines.joined(separator: "\n"))
        case .none:
            break
        }
    }

    private func loadSavedLogIfNeeded() async {
        guard case .projectLog(let url) = source else { return }
        let lines = await ConsoleProjectLog.readTail(projectURL: url)
        guard !Task.isCancelled else { return }
        savedLog = SavedLog(url: url, lines: lines, revision: savedLog.revision + 1)
    }

    private struct SavedLog {
        var url: URL?
        var lines: [String] = []
        var revision = 0
    }
}
