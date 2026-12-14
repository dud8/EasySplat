import AppKit
import EasySplatCore
import SwiftUI

struct ConsoleView: View {
    @ObservedObject var source: ConsoleSourceModel
    // actions only; observing the whole model would re-render the Console on every run progress publish
    let app: AppModel
    @ObservedObject var store: ConsoleLogStore

    @State private var query = ""
    // the query the log shows: typing settles for a moment first, clearing applies at once
    @State private var appliedQuery = ""
    @State private var filter: ConsoleFilter = .all
    @State private var savedLog = SavedLog()
    // nil until the first build lands, so a big log never flashes "No matches"
    @State private var displayedCount: Int?
    @State private var isSearchFocused = false
    private enum CopyState {
        case idle
        case copying
        case copied(Task<Void, Never>)

        var isCopying: Bool {
            if case .copying = self { return true }
            return false
        }
        var didCopy: Bool {
            if case .copied = self { return true }
            return false
        }
    }

    @State private var copyState: CopyState = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static let searchSettleDelay: Duration = .milliseconds(150)

    private var logSource: ConsoleSource {
        ConsoleSource.resolve(
            isRunActive: source.isRunActive,
            isRunInBackground: source.isRunInBackground,
            hasLiveLines: !store.lines.isEmpty,
            viewedProjectURL: source.currentProjectURL
        )
    }

    private var logProjectURL: URL? {
        switch logSource {
        case .live: app.runWorkspaceProjectURL
        case .projectLog(let url): url
        case .none: nil
        }
    }

    private var feed: ConsoleFeed {
        switch logSource {
        case .live:
            let store = self.store
            if filter == .errors {
                return ConsoleFeed(resetKey: "live-errors-\(store.generation)") {
                    ConsoleFeed.Snapshot(
                        lines: store.errorLines,
                        parsed: store.parsedErrorLines,
                        firstNumber: store.droppedErrorLineCount
                    )
                }
            }
            return ConsoleFeed(resetKey: "live-\(store.generation)") {
                ConsoleFeed.Snapshot(lines: store.lines, parsed: store.parsedLines, firstNumber: store.droppedLineCount)
            }
        case .projectLog(let url):
            let isLoaded = savedLog.url == url
            let snapshot = ConsoleFeed.Snapshot(
                lines: isLoaded ? savedLog.lines : [],
                parsed: isLoaded ? savedLog.parsed : [],
                firstNumber: 0
            )
            return ConsoleFeed(resetKey: "\(url.path)#\(savedLog.revision)") { snapshot }
        case .none:
            return ConsoleFeed(resetKey: "none") { ConsoleFeed.Snapshot(lines: [], parsed: [], firstNumber: 0) }
        }
    }

    private var lineFilter: ConsoleFilter {
        logSource == .live && filter == .errors ? .all : filter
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
        .task(id: logSource) { await loadSavedLogIfNeeded() }
        .task(id: query) {
            let next = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if next.isEmpty {
                appliedQuery = ""
                return
            }
            try? await Task.sleep(for: Self.searchSettleDelay)
            guard !Task.isCancelled else { return }
            appliedQuery = next
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            log
            MotionMirror(
                value: logSource == .live,
                animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)
            ) { isLive in
                VStack(spacing: 0) {
                    if isLive {
                        ConsoleRunFactsBar(live: app.liveRun, phase: source.phase)
                            .transition(Theme.Motion.revealTransition(edge: .bottom, reduceMotion: reduceMotion))
                    }
                }
                .clipped()
            }
        }
    }

    private var log: some View {
        GeometryReader { proxy in
            ConsoleTextView(
                feed: feed,
                filter: lineFilter,
                query: appliedQuery,
                liveStore: logSource == .live ? store : nil
            ) { displayedCount = $0 }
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
        switch logSource {
        case .live: return !store.lines.isEmpty
        case .projectLog(let url): return savedLog.url == url && !savedLog.lines.isEmpty
        case .none: return false
        }
    }

    nonisolated static func emptyMessage(hasLines: Bool, displayedCount: Int?) -> String? {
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
            Label("Copy", systemImage: copyState.didCopy ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .disabled(!hasAnyLines || copyState.isCopying)
        .help("Copy")
    }

    // what the log shows, as text: same match, same filter, same warning-to-error upgrade
    nonisolated static func visibleText(
        _ lines: [String],
        parsed: [ConsoleLine],
        filter: ConsoleFilter,
        query: String
    ) -> String {
        var shown: [ConsoleLine] = []
        for (raw, line) in zip(lines, parsed) {
            guard query.isEmpty || ConsoleLine.matches(raw, query), filter.includes(line) else { continue }
            if line.upgradesPreviousWarning, shown.last?.severity == .warning {
                shown[shown.count - 1].severity = .error
            }
            shown.append(line)
        }
        return shown.map(\.displayText).joined(separator: "\n")
    }

    private func copyVisibleLines() {
        guard !copyState.isCopying else { return }
        if case .copied(let task) = copyState { task.cancel() }
        let snapshot = feed.read()
        let lines = snapshot.lines
        let parsed = snapshot.parsed
        let filter = lineFilter
        let query = appliedQuery
        let projectURL = logProjectURL
        copyState = .copying
        Task {
            let text = await Task.detached(priority: .userInitiated) {
                let visible = Self.visibleText(lines, parsed: parsed, filter: filter, query: query)
                return visible.isEmpty ? nil : ProjectDiagnosticBundle.sanitizeForSharing(visible, projectURL: projectURL)
            }.value
            guard let text else {
                copyState = .idle
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            let resetTask = Task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                if case .copied = copyState { copyState = .idle }
            }
            copyState = .copied(resetTask)
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [.announcement: "Copied", .priority: NSAccessibilityPriorityLevel.medium.rawValue]
            )
        }
    }

    private func copyDetails() {
        guard !copyState.isCopying else { return }
        if case .copied(let task) = copyState {
            task.cancel()
            copyState = .idle
        }
        let lines: [String]
        let projectURL: URL?
        switch logSource {
        case .live:
            if let details = app.errorDetailsText {
                app.copyTechnicalDetails(details, projectURL: logProjectURL)
                return
            }
            lines = store.lines
            projectURL = logProjectURL
        case .projectLog(let url):
            guard savedLog.url == url else { return }
            lines = savedLog.lines
            projectURL = url
        case .none:
            return
        }
        copyState = .copying
        Task {
            let joined = await Task.detached(priority: .userInitiated) {
                lines.joined(separator: "\n")
            }.value
            copyState = .idle
            app.copyTechnicalDetails(joined, projectURL: projectURL)
        }
    }

    private func loadSavedLogIfNeeded() async {
        guard case .projectLog(let url) = logSource else { return }
        let tail = await ConsoleProjectLog.readTail(projectURL: url)
        guard !Task.isCancelled else { return }
        savedLog = SavedLog(url: url, lines: tail.lines, parsed: tail.parsed, revision: savedLog.revision + 1)
    }

    private struct SavedLog {
        var url: URL?
        var lines: [String] = []
        var parsed: [ConsoleLine] = []
        var revision = 0
    }
}
