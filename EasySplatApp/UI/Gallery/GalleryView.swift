import AppKit
import QuickLook
import SwiftUI

struct GalleryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var state: GalleryState
    let actions: GalleryActions

    @AppStorage(GalleryView.filterStorageKey) private var filterRawValue = ProjectListFilter.all.rawValue
    @AppStorage(GalleryView.sortStorageKey) private var sortRawValue = ProjectListSort.lastActivityNewest.rawValue
    @State private var quickLook: URL?
    private var selection: URL? {
        get { model.gallerySelection }
        nonmutating set { if model.gallerySelection != newValue { model.gallerySelection = newValue } }
    }
    private struct RenameSession {
        var project: ProjectSummary
        var draft: String
    }

    @State private var renameSession: RenameSession?
    private var renamingID: URL? { renameSession?.project.selectionID }
    private var renameDraftBinding: Binding<String> {
        Binding(
            get: { renameSession?.draft ?? "" },
            set: { next in
                if renameSession != nil { renameSession?.draft = next }
            }
        )
    }
    @State private var projectToTrash: ProjectSummary?
    @State private var isDropTargeted = false
    @State private var fittingColumns = 0
    @State private var pendingRestore = true
    @State private var announcement: Task<Void, Never>?
    @State private var origins = GalleryOriginRegistry()
    @State private var typeSelectBuffer = ""
    @State private var typeSelectLastKey = Date.distantPast
    @State private var showScanProgress = false
    @FocusState private var isGridFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    nonisolated static let filterStorageKey = "EasySplatProjectListFilter"
    nonisolated static let sortStorageKey = "EasySplatProjectListSort"

    private var filter: ProjectListFilter {
        guard GalleryMetrics.showsSearch(projectCount: model.projectSummaries.count, searchText: state.searchText) else { return .all }
        return ProjectListFilter(rawValue: filterRawValue) ?? .all
    }

    private var sort: ProjectListSort {
        ProjectListSort(rawValue: sortRawValue) ?? .lastActivityNewest
    }

    private var visibleProjects: [ProjectSummary] {
        state.visibleProjects(from: model, filter: filter, sort: sort, query: state.searchText)
    }

    // zero until the first measurement of this gallery; a returning gallery reuses the last one
    private var columnsInUse: Int {
        fittingColumns > 0 ? fittingColumns : state.lastFittingColumns
    }

    private func gridPlan(_ projects: [ProjectSummary]) -> GalleryMetrics.Grid {
        GalleryMetrics.grid(fittingColumns: columnsInUse, projectCount: projects.count)
    }

    var body: some View {
        let context = GalleryRunContext(model: model, state: state)
        let visible = state.visibleProjectsAndIDs(
            from: model,
            filter: filter,
            sort: sort,
            query: state.searchText
        )
        let projects = visible.projects
        let ids = visible.ids
        ScrollViewReader { proxy in
            ScrollView {
                GalleryGridSection(
                    memoKey: visible.key,
                    projects: projects,
                    ids: ids,
                    totalProjectCount: model.projectSummaries.count,
                    context: context,
                    state: state,
                    columnsInUse: columnsInUse,
                    selection: selection,
                    isGridFocused: isGridFocused,
                    renamingID: renamingID,
                    renameDraft: renameDraftBinding,
                    origins: origins,
                    displayScale: displayScale,
                    reduceMotion: reduceMotion,
                    handlers: gridHandlers
                )
                .equatable()
                .padding(GalleryMetrics.outerInset)
                .onGeometryChange(for: Int.self) { geometry in
                    let width = geometry.size.width - GalleryMetrics.outerInset * 2
                    return width > 0 ? GalleryMetrics.columnCount(forWidth: width) : 0
                } action: { columns in
                    fittingColumns = columns
                    if columns > 0 { state.lastFittingColumns = columns }
                }
            }
            .background(GalleryMetrics.wall.ignoresSafeArea())
            .focusable(!projects.isEmpty && renamingID == nil)
            .focused($isGridFocused)
            .focusEffectDisabled(selection != nil || !NSApplication.shared.isFullKeyboardAccessEnabled)
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                move(press.key, in: projects, proxy: proxy)
            }
            .onKeyPress(.return) {
                guard renamingID == nil, let project = selectedProject(in: projects) else { return .ignored }
                open(project)
                return .handled
            }
            .onKeyPress(.space) {
                guard renamingID == nil, let project = selectedProject(in: projects) else { return .ignored }
                quickLook = quickLook == nil ? previewURL(for: project) : nil
                return .handled
            }
            .quickLookPreview($quickLook)
            .onReceive(state.searchNavigation) { key in
                guard renamingID == nil, let project = key == .upArrow ? projects.last : projects.first else { return }
                if key == .return,
                   projects.count == 1,
                   !state.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   ProjectListPresentation.opensOnSelection(
                       status: project.status, hasPreviousResultHint: project.hasPreviousResultHint
                   ), open(project) { return }
                isGridFocused = true
                select(project, proxy: proxy)
            }
            .onChange(of: selection) {
                if quickLook != nil { quickLook = selectedProject(in: projects).flatMap(previewURL) }
            }
            .onChange(of: state.renameRequest) {
                if let project = selectedProject(in: projects), !GalleryRunContext(model: model, state: state).isLocked(project) {
                    proxy.scrollTo(project.selectionID)
                    beginRename(project)
                }
            }
            .onKeyPress(.delete, phases: .down) { press in
                guard renamingID == nil,
                      press.modifiers.contains(.command),
                      let project = selectedProject(in: projects) else { return .ignored }
                requestTrash(project)
                return .handled
            }
            .onKeyPress(phases: .down) { press in
                typeSelect(press, in: projects, proxy: proxy)
            }
            .onAppear {
                if !projects.isEmpty { isGridFocused = true }
            }
            .onChange(of: fittingColumns) { _, columns in
                guard pendingRestore, columns > 0 else { return }
                pendingRestore = false
                restoreSelection(in: projects, proxy: proxy)
            }
        }
        .overlay {
            if showScanProgress && model.isScanningInputs {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Adding photos")
            } else {
                emptyState(projects, context: context)
            }
        }
        .task(id: model.isScanningInputs) {
            // a dropped folder reads before the stage appears; a quick read never flashes this
            showScanProgress = false
            guard model.isScanningInputs else { return }
            do { try await Task.sleep(for: .seconds(Theme.Motion.dissolveDuration)) } catch { return }
            showScanProgress = true
        }
        .galleryDropTarget(isTargeted: $isDropTargeted) { actions.addInputs($0) }
        .onChange(of: GalleryQuery(text: state.searchText, filter: filter)) {
            announcement?.cancel()
            announcement = Task {
                guard (try? await Task.sleep(for: .seconds(GalleryMetrics.announcementDelay))) != nil else { return }
                AccessibilityNotification.Announcement(
                    GalleryInteraction.countAnnouncement(visibleProjects.count)
                ).post()
            }
        }
        .onDisappear { announcement?.cancel() }
        .onChange(of: ids) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
            if let renamingID, !ids.contains(renamingID) { renameSession = nil }
        }
        .confirmationDialog(
            projectToTrash.map { "Move “\($0.menuTitle)” to Trash?" } ?? "Move project to Trash?",
            isPresented: Binding(
                get: { projectToTrash != nil },
                set: { if !$0 { projectToTrash = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let project = projectToTrash {
                Button("Move to Trash", role: .destructive) {
                    moveToTrash(project)
                }
            }
            Button("Cancel", role: .cancel) {
                projectToTrash = nil
            }
        }
    }

    private var gridHandlers: GalleryGridHandlers {
        GalleryGridHandlers(
            click: { click($0, count: $1, isUnavailable: $2) },
            press: { press($0, isUnavailable: $1) },
            open: { open($0) },
            renameEnd: { endRename($0, commit: $1) },
            retry: { retry($0) },
            viewBeforeResuming: { viewBeforeResuming($0) },
            presentReport: { model.presentReport(for: $0.url) },
            beginRename: { beginRename($0) },
            copyDiagnostics: { model.copyDiagnosticBundle(forProjectURL: $0.url) },
            saveDiagnostics: { model.saveDiagnosticBundle(forProjectURL: $0.url) },
            requestTrash: { requestTrash($0) }
        )
    }

    @ViewBuilder
    private func emptyState(_ projects: [ProjectSummary], context: GalleryRunContext) -> some View {
        if let empty = GalleryEmptyState.make(
            projectCount: model.projectSummaries.count,
            visibleCount: projects.count,
            searchText: state.searchText,
            filter: filter
        ) {
            EmptyStateView(
                message: empty.message,
                actionTitle: empty.action?.title,
                action: empty.action.map { action in { perform(action) } },
                isActionEnabled: !(empty.action == .newSplat && context.isNavigationLocked)
            )
            .padding(GalleryMetrics.outerInset)
        }
    }

    private func perform(_ action: GalleryEmptyState.Action) {
        switch action {
        case .newSplat: actions.newSplat()
        case .showAll: filterRawValue = ProjectListFilter.all.rawValue
        }
    }

    private func press(_ project: ProjectSummary, isUnavailable: Bool) {
        guard !isUnavailable, renamingID == nil || renamingID != project.selectionID else { return }
        selection = project.selectionID
        isGridFocused = true
    }

    private func click(_ project: ProjectSummary, count: Int, isUnavailable: Bool) {
        guard renamingID == nil || renamingID != project.selectionID else { return }
        let action = GalleryInteraction.clickAction(
            status: project.status,
            hasPreviousResultHint: project.hasPreviousResultHint,
            isActiveRun: model.isActiveRunProject(project.url),
            isUnavailable: isUnavailable,
            clickCount: count
        )
        switch action {
        case .ignore:
            return
        case .select:
            selection = project.selectionID
            isGridFocused = true
        case .open:
            selection = project.selectionID
            isGridFocused = true
            open(project)
        }
    }

    @discardableResult
    private func open(_ project: ProjectSummary) -> Bool {
        guard !model.isNavigationLocked else { return false }
        selection = project.selectionID
        let isBackgroundRun = ProjectSummary.hasSameLocation(model.backgroundRunProjectURL, project.url)
        guard isBackgroundRun || model.canOpenProject(project) else { return false }
        announceOpen(project)
        let opened = model.openProject(project)
        if !opened { actions.cancelOpen() }
        return opened
    }

    private func viewBeforeResuming(_ project: ProjectSummary) {
        guard GalleryRunContext(model: model, state: state).canViewBeforeResuming(project),
              model.checkProjectLocation(project.reference, at: project.url) else { return }
        selection = project.selectionID
        announceOpen(project)
        if !model.viewPreviousResult(at: project.url) {
            actions.cancelOpen()
        }
    }

    private func retry(_ project: ProjectSummary) {
        guard model.canStartRun, model.checkProjectLocation(project.reference, at: project.url) else { return }
        selection = project.selectionID
        announceOpen(project)
        if !model.resumeProject(at: project.url, expected: project.reference) {
            actions.cancelOpen()
        }
    }

    private func announceOpen(_ project: ProjectSummary) {
        var origin = origins.origin(for: project.selectionID)
        let tileImage = origin?.poster
        let tileIsPreview = origins.posterIsPreview(for: project.selectionID)
        let hasShowablePoster = origins.hasShowablePoster(for: project.selectionID)
        origin?.poster = flightPoster(
            for: project,
            tileImage: tileImage,
            tileIsPreview: tileIsPreview,
            hasShowablePoster: hasShowablePoster
        )
        actions.willOpen(project, origin)
    }

    // the tile may hold the small thumbnail; the stage poster swaps in the full preview off-main
    private func flightPoster(
        for project: ProjectSummary,
        tileImage: CGImage?,
        tileIsPreview: Bool,
        hasShowablePoster: Bool
    ) -> CGImage? {
        guard let tileImage, hasShowablePoster else { return tileImage }
        // a capture frame standing in for the poster never seeds the stage's cache
        if tileIsPreview, tileImage.width >= ProjectPoster.previewSize.width {
            StagePosterCache.store(tileImage, for: project.url)
            return tileImage
        }
        return StagePosterCache.image(for: project.url) ?? tileImage
    }

    private func beginRename(_ project: ProjectSummary) {
        guard !GalleryRunContext(model: model, state: state).isLocked(project), renamingID != project.selectionID else { return }
        selection = project.selectionID
        renameSession = RenameSession(project: project, draft: project.title)
    }

    private func endRename(_ project: ProjectSummary, commit: Bool) {
        guard let editing = renameSession, editing.project.selectionID == project.selectionID else { return }
        renameSession = nil
        isGridFocused = true
        guard commit,
              !ProjectListPresentation.renameDraftIsInvalid(draft: editing.draft, currentTitle: editing.project.title) else {
            return
        }
        model.renameProject(at: editing.project.url, to: editing.draft, expected: editing.project.reference, replacing: editing.project.title)
    }

    private func requestTrash(_ project: ProjectSummary) {
        guard !GalleryRunContext(model: model, state: state).isLocked(project) else { return }
        projectToTrash = project
    }

    private func moveToTrash(_ project: ProjectSummary) {
        defer { projectToTrash = nil }
        guard !GalleryRunContext(model: model, state: state).isLocked(project) else { return }
        if model.moveProjectToTrash(at: project.url, expected: project.reference), selection == project.selectionID {
            selection = nil
        }
    }

    private func selectedProject(in projects: [ProjectSummary]) -> ProjectSummary? {
        guard let selection else { return nil }
        return projects.first { $0.selectionID == selection }
    }

    private func move(_ key: KeyEquivalent, in projects: [ProjectSummary], proxy: ScrollViewProxy) -> KeyPress.Result {
        guard renamingID == nil else { return .ignored }
        let direction: GalleryMoveDirection
        switch key {
        case .leftArrow: direction = .left
        case .rightArrow: direction = .right
        case .upArrow: direction = .up
        case .downArrow: direction = .down
        default: return .ignored
        }
        let current = selection.flatMap { id in projects.firstIndex { $0.selectionID == id } }
        guard let next = GalleryInteraction.nextSelectionIndex(
            from: current,
            direction: direction,
            count: projects.count,
            columns: gridPlan(projects).columns
        ) else { return .ignored }
        select(projects[next], proxy: proxy)
        return .handled
    }

    private func typeSelect(_ press: KeyPress, in projects: [ProjectSummary], proxy: ScrollViewProxy) -> KeyPress.Result {
        let chars = press.characters
        guard renamingID == nil,
              press.modifiers.isDisjoint(with: [.command, .control, .option]),
              chars.count == 1,
              chars.unicodeScalars.allSatisfy({
                  !CharacterSet.whitespacesAndNewlines.contains($0)
                      && !CharacterSet.controlCharacters.contains($0)
                      && !(0xF700...0xF8FF).contains($0.value)
              }) else {
            return .ignored
        }
        let now = Date()
        if now.timeIntervalSince(typeSelectLastKey) > GalleryMetrics.typeSelectInterval {
            typeSelectBuffer = ""
        }
        typeSelectLastKey = now
        typeSelectBuffer += press.characters
        guard let index = GalleryInteraction.typeSelectIndex(
            prefix: typeSelectBuffer,
            titles: projects.map(\.title)
        ) else { return .handled }
        select(projects[index], proxy: proxy)
        return .handled
    }

    private func select(_ project: ProjectSummary, proxy: ScrollViewProxy) {
        selection = project.selectionID
        withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) {
            proxy.scrollTo(project.selectionID)
        }
    }

    private func restoreSelection(in projects: [ProjectSummary], proxy: ScrollViewProxy) {
        guard let selection else { return }
        guard projects.contains(where: { $0.selectionID == selection }) else {
            self.selection = nil
            return
        }
        proxy.scrollTo(selection)
    }

    private func previewURL(for project: ProjectSummary) -> URL? {
        if let showable = origins.knownShowability(for: project.selectionID) {
            return showable ? ProjectPoster.urls(for: project.url).preview : nil
        }
        guard ProjectPoster.isShowable(for: project.url) else { return nil }
        return ProjectPoster.urls(for: project.url).preview
    }
}

private struct GalleryGridHandlers {
    let click: (ProjectSummary, Int, Bool) -> Void
    let press: (ProjectSummary, Bool) -> Void
    let open: (ProjectSummary) -> Void
    let renameEnd: (ProjectSummary, Bool) -> Void
    let retry: (ProjectSummary) -> Void
    let viewBeforeResuming: (ProjectSummary) -> Void
    let presentReport: (ProjectSummary) -> Void
    let beginRename: (ProjectSummary) -> Void
    let copyDiagnostics: (ProjectSummary) -> Void
    let saveDiagnostics: (ProjectSummary) -> Void
    let requestTrash: (ProjectSummary) -> Void
}

private struct GalleryGridSection: View, Equatable {
    private static let animationProjectLimit = 200

    let memoKey: GalleryState.MemoKey
    let projects: [ProjectSummary]
    let ids: [URL]
    let totalProjectCount: Int
    let context: GalleryRunContext
    let state: GalleryState
    let columnsInUse: Int
    let selection: URL?
    let isGridFocused: Bool
    let renamingID: URL?
    @Binding var renameDraft: String
    let origins: GalleryOriginRegistry
    let displayScale: CGFloat
    let reduceMotion: Bool
    let handlers: GalleryGridHandlers

    nonisolated static func == (lhs: GalleryGridSection, rhs: GalleryGridSection) -> Bool {
        lhs.renamingID == nil && rhs.renamingID == nil
            && lhs.memoKey == rhs.memoKey
            && lhs.totalProjectCount == rhs.totalProjectCount
            && lhs.context == rhs.context
            && lhs.columnsInUse == rhs.columnsInUse
            && lhs.selection == rhs.selection
            && lhs.isGridFocused == rhs.isGridFocused
            && lhs.displayScale == rhs.displayScale
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.origins === rhs.origins
    }

    var body: some View {
        if columnsInUse > 0 {
            let plan = GalleryMetrics.grid(fittingColumns: columnsInUse, projectCount: projects.count)
            let bucket = GalleryMetrics.posterSource(
                tileWidth: GalleryMetrics.widestColumn(fittingColumns: columnsInUse, grid: plan),
                displayScale: displayScale
            ).maxPixelSize
            let items = Array(
                repeating: GridItem(
                    .flexible(minimum: 1, maximum: plan.maximumTileWidth),
                    spacing: GalleryMetrics.columnSpacing,
                    alignment: .top
                ),
                count: plan.columns
            )
            LazyVGrid(columns: items, alignment: .leading, spacing: GalleryMetrics.rowSpacing) {
                ForEach(projects, id: \.selectionID) { project in
                    tile(project, posterBucket: bucket).id(project.selectionID)
                }
            }
            .animation(
                totalProjectCount > Self.animationProjectLimit
                    ? nil
                    : Theme.Motion.animation(.reveal, reduceMotion: reduceMotion),
                value: ids
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // nothing is laid out, and no poster loads, until the width is known
            Color.clear.frame(maxWidth: .infinity, minHeight: 1)
        }
    }

    private func tile(_ project: ProjectSummary, posterBucket: Int) -> some View {
        let id = project.selectionID
        let tileModel = makeTileModel(project, posterBucket: posterBucket)
        let actions = accessibilityActions(project)
        return GalleryTile(
            model: tileModel,
            isSelected: selection == id,
            isGridFocused: isGridFocused,
            isRenaming: renamingID == id,
            renameDraft: $renameDraft,
            origins: origins,
            accessibility: GalleryTileAccessibility(
                label: project.title,
                value: [tileModel.caption.statusSentence, tileModel.run?.accessibilityValue]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "),
                isSelected: selection == id,
                identifier: project.rowAccessibilityID,
                actionTitles: actions.map(\.title)
            ),
            handlers: GalleryTileHandlers(
                click: { handlers.click(project, $0, tileModel.isUnavailable) },
                press: { handlers.press(project, tileModel.isUnavailable) },
                action: { handlers.open(project) },
                renameEnd: { handlers.renameEnd(project, $0) },
                open: { handlers.open(project) },
                accessibilityAction: { index in
                    if actions.indices.contains(index) { actions[index].perform() }
                }
            )
        )
        .equatable()
        .contextMenu { menu(project) }
        .onDisappear { origins.forget(id) }
    }

    private func makeTileModel(_ project: ProjectSummary, posterBucket: Int) -> GalleryTileModel {
        let isActiveRun = project.selectionID == context.activeRunID
        let run = isActiveRun ? context.runStatus : nil
        return GalleryTileModel(
            project: project,
            caption: state.caption(
                for: project,
                generation: memoKey.generation,
                isActiveRun: isActiveRun,
                runPhase: run?.text
            ),
            action: context.tileAction(for: project, isActiveRun: isActiveRun),
            run: run,
            isUnavailable: context.isUnavailable(project),
            posterRevision: GalleryPosterRevision(
                lastActivityAt: project.lastActivityAt,
                stage: isActiveRun ? context.stageRaw : nil
            ),
            posterBucket: posterBucket,
            posterFallback: project.posterFallback
        )
    }

    @ViewBuilder
    private func menu(_ project: ProjectSummary) -> some View {
        if !project.isRunningElsewhere {
            Button(context.openTitle(project)) { handlers.open(project) }
                .disabled(!context.canOpen(project))
        }

        if project.status == .failed, project.hasPreviousResultHint {
            Button("Try Again") { handlers.retry(project) }
                .disabled(!context.canStartRun)
        } else if context.canViewBeforeResuming(project) {
            Button("View Previous Result") { handlers.viewBeforeResuming(project) }
        }

        if context.showsProjectInfo(project) {
            Button("Project Info") { handlers.presentReport(project) }
        }

        Button("Rename") { handlers.beginRename(project) }
            .disabled(context.isLocked(project))

        Divider()

        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([project.url])
        }
        Button("Copy Diagnostics") {
            handlers.copyDiagnostics(project)
        }
        Button("Save Diagnostics…") {
            handlers.saveDiagnostics(project)
        }

        Divider()

        Button("Move to Trash…", role: .destructive) { handlers.requestTrash(project) }
            .disabled(context.isLocked(project))
    }

    private func accessibilityActions(_ project: ProjectSummary) -> [GalleryTileAccessibility.Action] {
        var actions: [GalleryTileAccessibility.Action] = []
        if context.canOpen(project) {
            actions.append(.init(title: context.openTitle(project)) { handlers.open(project) })
        }
        if project.status == .failed, project.hasPreviousResultHint, context.canStartRun {
            actions.append(.init(title: "Try Again") { handlers.retry(project) })
        } else if context.canViewBeforeResuming(project) {
            actions.append(.init(title: "View Previous Result") { handlers.viewBeforeResuming(project) })
        }
        if context.showsProjectInfo(project) {
            actions.append(.init(title: "Project Info") { handlers.presentReport(project) })
        }
        if !context.isLocked(project) {
            actions.append(.init(title: "Rename") { handlers.beginRename(project) })
            actions.append(.init(title: "Move to Trash") { handlers.requestTrash(project) })
        }
        return actions
    }
}

private struct GalleryRunContext: Equatable {
    let activeRunID: URL?
    let activeOrCurrentID: URL?
    let isRunActive: Bool
    let isNavigationLocked: Bool
    let canStartRun: Bool
    let runStartRefusal: String?
    let runStatus: RunStatus?
    let stageRaw: String?

    @MainActor
    init(model: AppModel, state: GalleryState) {
        let activeRunURL = model.activeRunProjectURL
        let resolvedActiveRunID = state.canonicalActiveRunID(for: activeRunURL)
        activeRunID = resolvedActiveRunID
        activeOrCurrentID = state.canonicalActiveOrCurrentID(
            for: activeRunURL ?? model.currentProjectURL,
            activeRunURL: activeRunURL,
            activeRunID: resolvedActiveRunID
        )
        isRunActive = model.isRunActive
        isNavigationLocked = model.isNavigationLocked
        canStartRun = model.canStartRun
        runStartRefusal = model.runStartRefusal
        runStatus = resolvedActiveRunID == nil ? nil : model.runStatus()
        stageRaw = model.stage?.rawValue
    }

    func openTitle(_ project: ProjectSummary) -> String {
        if project.selectionID == activeRunID { return "Open" }
        if isRunActive && project.hasPreviousResultHint { return "View Previous Result" }
        return ProjectListPresentation.rowActionTitle(
            status: project.status, hasPreviousResultHint: project.hasPreviousResultHint
        ) ?? "Open"
    }

    // mirrors AppModel.canOpenProject without resolving paths per tile
    func canOpen(_ project: ProjectSummary) -> Bool {
        guard !isNavigationLocked, !project.isRunningElsewhere else { return false }
        guard isRunActive else { return true }
        return project.selectionID == activeRunID || project.status == .ready || project.hasPreviousResultHint
    }

    func tileAction(for project: ProjectSummary, isActiveRun: Bool) -> GalleryTileAction? {
        guard !project.isRunningElsewhere, !isActiveRun,
              !ProjectListPresentation.opensOnSelection(
                status: project.status, hasPreviousResultHint: project.hasPreviousResultHint
              ) else { return nil }
        let enabled = canOpen(project)
        return GalleryTileAction(
            title: openTitle(project),
            isEnabled: enabled,
            refusal: enabled ? nil : runStartRefusal
        )
    }

    func showsProjectInfo(_ project: ProjectSummary) -> Bool {
        !project.isRunningElsewhere && project.selectionID != activeRunID
            && (project.status == .ready || project.hasPreviousResultHint)
    }

    func canViewBeforeResuming(_ project: ProjectSummary) -> Bool {
        !isRunActive && project.isInterrupted && project.hasPreviousResultHint && !isLocked(project)
    }

    func isLocked(_ project: ProjectSummary) -> Bool {
        project.isRunningElsewhere || isNavigationLocked || project.selectionID == activeRunID
    }

    func isUnavailable(_ project: ProjectSummary) -> Bool {
        project.isRunningElsewhere || ProjectListPresentation.rowIsUnavailableDuringRun(
            isNavigationLocked: isNavigationLocked,
            isActiveProject: project.selectionID == activeOrCurrentID
        )
    }
}

private struct GalleryQuery: Equatable {
    let text: String
    let filter: ProjectListFilter
}
