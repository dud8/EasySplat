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
        nonmutating set { model.gallerySelection = newValue }
    }
    @State private var renamingID: URL?
    @State private var renameDraft = ""
    @State private var projectToTrash: ProjectSummary?
    @State private var isDropTargeted = false
    @State private var contentWidth: CGFloat = 0
    @State private var origins = GalleryOriginRegistry()
    @State private var typeSelectBuffer = ""
    @State private var typeSelectLastKey = Date.distantPast
    @FocusState private var isGridFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        ProjectListPresentation.visibleProjects(
            model.projectSummaries,
            filter: filter,
            sort: sort,
            searchText: state.searchText
        )
    }

    private func gridPlan(_ projects: [ProjectSummary]) -> GalleryMetrics.Grid {
        GalleryMetrics.grid(
            forWidth: contentWidth - GalleryMetrics.outerInset * 2,
            projectCount: projects.count
        )
    }

    var body: some View {
        let projects = visibleProjects
        ScrollViewReader { proxy in
            ScrollView {
                grid(projects)
                    .padding(GalleryMetrics.outerInset)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            }
            .background(GalleryMetrics.wall.ignoresSafeArea())
            .focusable(!projects.isEmpty && renamingID == nil)
            .focused($isGridFocused)
            .focusEffectDisabled()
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
            .onChange(of: selection) {
                if quickLook != nil { quickLook = selectedProject(in: projects).flatMap(previewURL) }
            }
            .onChange(of: state.renameRequest) {
                if let project = selectedProject(in: projects), !isLocked(project) {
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
            .onAppear { restoreSelection(in: projects, proxy: proxy) }
        }
        .overlay { emptyState(projects) }
        .task(id: model.projectSummaries.filter(\.isRunningElsewhere).map(\.url)) {
            await model.watchOtherRuns()
        }
        .galleryDropTarget(isTargeted: $isDropTargeted) { actions.addInputs($0) }
        .onChange(of: GalleryQuery(text: state.searchText, filter: filter)) {
            AccessibilityNotification.Announcement(
                GalleryInteraction.countAnnouncement(visibleProjects.count)
            ).post()
        }
        .onChange(of: projects.map(\.selectionID)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
            if let renamingID, !ids.contains(renamingID) { self.renamingID = nil }
        }
        .confirmationDialog(
            "Move project to Trash?",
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

    private func grid(_ projects: [ProjectSummary]) -> some View {
        let plan = gridPlan(projects)
        let items = Array(
            repeating: GridItem(
                .flexible(minimum: 1, maximum: plan.maximumTileWidth),
                spacing: GalleryMetrics.columnSpacing,
                alignment: .top
            ),
            count: plan.columns
        )
        let duplicates = GalleryCaption.duplicateTitleKeys(model.projectSummaries)
        return LazyVGrid(columns: items, alignment: .leading, spacing: GalleryMetrics.rowSpacing) {
            ForEach(projects, id: \.selectionID) { project in
                tile(
                    project,
                    hasDuplicateTitle: duplicates.contains(GalleryCaption.titleKey(project.title))
                )
                .id(project.selectionID)
            }
        }
        .animation(Theme.Motion.animation(.reveal, reduceMotion: reduceMotion), value: projects.map(\.selectionID))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tile(_ project: ProjectSummary, hasDuplicateTitle: Bool) -> some View {
        let id = project.selectionID
        let tileModel = makeTileModel(project, hasDuplicateTitle: hasDuplicateTitle)
        return GalleryTile(
            model: tileModel,
            isSelected: selection == id,
            isGridFocused: isGridFocused,
            isRenaming: renamingID == id,
            renameDraft: $renameDraft,
            origins: origins,
            onClick: { click(project, count: $0, isUnavailable: tileModel.isUnavailable) },
            onPress: { press(project, isUnavailable: tileModel.isUnavailable) },
            onAction: { open(project) },
            onRenameEnd: { endRename(project, commit: $0) },
            accessibility: GalleryTileAccessibility(
                label: project.title,
                value: [tileModel.caption.statusSentence, tileModel.run?.accessibilityValue]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "),
                isSelected: selection == id,
                identifier: ProjectListPresentation.rowAccessibilityIdentifier(for: project.url),
                open: { open(project) },
                actions: accessibilityActions(project)
            )
        )
        .contextMenu { menu(project) }
        .onDisappear { origins.forget(id) }
    }

    private func makeTileModel(_ project: ProjectSummary, hasDuplicateTitle: Bool) -> GalleryTileModel {
        let isActiveRun = model.isActiveRunProject(project.url)
        let run = isActiveRun ? model.runStatus() : nil
        return GalleryTileModel(
            project: project,
            caption: GalleryCaption.make(
                for: project,
                isActiveRun: isActiveRun,
                runPhase: run?.text,
                hasDuplicateTitle: hasDuplicateTitle
            ),
            action: project.isRunningElsewhere ? nil : GalleryTileAction.make(
                status: project.status,
                hasPreviousResultHint: project.hasPreviousResultHint,
                isActiveRun: isActiveRun,
                canStartRun: model.canStartRun,
                runStartRefusal: model.runStartRefusal
            ),
            run: run,
            isUnavailable: isUnavailable(project),
            posterRevision: AnyHashable([
                AnyHashable(project.lastActivityAt),
                AnyHashable(isActiveRun ? model.stage.map(\.rawValue) : nil)
            ]),
            posterFallback: GalleryPosterSource.fallbackMedia(projectURL: project.url, input: project.input)
        )
    }

    @ViewBuilder
    private func emptyState(_ projects: [ProjectSummary]) -> some View {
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
                isActionEnabled: !(empty.action == .newSplat && model.isNavigationLocked)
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

    @ViewBuilder
    private func menu(_ project: ProjectSummary) -> some View {
        if !project.isRunningElsewhere {
            Button(GalleryInteraction.openActionTitle(
                status: project.status,
                hasPreviousResultHint: project.hasPreviousResultHint
            )) {
                open(project)
            }
            .disabled(!model.canOpenProject(project))
        }

        if project.status == .failed, project.hasPreviousResultHint {
            Button("Try Again") { retry(project) }
                .disabled(!model.canStartRun)
        }

        if !project.isRunningElsewhere, !model.isActiveRunProject(project.url), project.status == .ready || project.hasPreviousResultHint {
            Button("Project Info") { model.presentReport(for: project.url) }
        }

        Button("Rename") { beginRename(project) }
            .disabled(isLocked(project))

        Divider()

        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([project.url])
        }
        Button("Copy Diagnostics") {
            model.copyDiagnosticBundle(forProjectURL: project.url)
        }
        Button("Save Diagnostics…") {
            model.saveDiagnosticBundle(forProjectURL: project.url)
        }

        Divider()

        Button("Move to Trash…", role: .destructive) { requestTrash(project) }
            .disabled(isLocked(project))
    }

    private func accessibilityActions(_ project: ProjectSummary) -> [GalleryTileAccessibility.Action] {
        var actions: [GalleryTileAccessibility.Action] = []
        if model.canOpenProject(project) {
            let openTitle = GalleryInteraction.openActionTitle(
                status: project.status,
                hasPreviousResultHint: project.hasPreviousResultHint
            )
            actions.append(.init(title: openTitle) { open(project) })
        }
        if project.status == .failed, project.hasPreviousResultHint, model.canStartRun {
            actions.append(.init(title: "Try Again") { retry(project) })
        }
        if !project.isRunningElsewhere, !model.isActiveRunProject(project.url), project.status == .ready || project.hasPreviousResultHint {
            actions.append(.init(title: "Project Info") { model.presentReport(for: project.url) })
        }
        if !isLocked(project) {
            actions.append(.init(title: "Rename") { beginRename(project) })
            actions.append(.init(title: "Move to Trash") { requestTrash(project) })
        }
        return actions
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
        return model.openProject(project)
    }

    private func retry(_ project: ProjectSummary) {
        guard model.canStartRun else { return }
        announceOpen(project)
        _ = model.resumeProject(at: project.url)
    }

    private func announceOpen(_ project: ProjectSummary) {
        actions.willOpen(project, origins.origin(for: project.selectionID))
    }

    private func isLocked(_ project: ProjectSummary) -> Bool {
        project.isRunningElsewhere || model.isNavigationLocked || model.isActiveRunProject(project.url)
    }

    private func isUnavailable(_ project: ProjectSummary) -> Bool {
        project.isRunningElsewhere || ProjectListPresentation.rowIsUnavailableDuringRun(
            isNavigationLocked: model.isNavigationLocked,
            isActiveProject: ProjectSummary.hasSameLocation(
                model.activeRunProjectURL ?? model.currentProjectURL,
                project.url
            )
        )
    }

    private func beginRename(_ project: ProjectSummary) {
        guard !isLocked(project), renamingID != project.selectionID else { return }
        renameDraft = project.title
        selection = project.selectionID
        renamingID = project.selectionID
    }

    private func endRename(_ project: ProjectSummary, commit: Bool) {
        guard renamingID == project.selectionID else { return }
        renamingID = nil
        isGridFocused = true
        guard commit,
              !ProjectListPresentation.renameDraftIsInvalid(draft: renameDraft, currentTitle: project.title) else {
            return
        }
        model.renameProject(at: project.url, to: renameDraft)
    }

    private func requestTrash(_ project: ProjectSummary) {
        guard !isLocked(project) else { return }
        projectToTrash = project
    }

    private func moveToTrash(_ project: ProjectSummary) {
        defer { projectToTrash = nil }
        if model.isActiveRunProject(project.url) {
            model.cancelCurrentProject(deleteProject: true)
            return
        }
        if model.moveProjectToTrash(at: project.url), selection == project.selectionID {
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
        guard renamingID == nil,
              press.modifiers.isDisjoint(with: [.command, .control, .option]),
              let scalar = press.characters.unicodeScalars.first,
              press.characters.unicodeScalars.count == 1,
              !CharacterSet.whitespacesAndNewlines.contains(scalar),
              !CharacterSet.controlCharacters.contains(scalar),
              (0xF700...0xF8FF).contains(scalar.value) == false else {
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
        if !projects.isEmpty { isGridFocused = true }
        guard let selection else { return }
        guard projects.contains(where: { $0.selectionID == selection }) else {
            self.selection = nil
            return
        }
        proxy.scrollTo(selection)
    }

    private func previewURL(for project: ProjectSummary) -> URL? {
        guard ProjectPoster.isShowable(for: project.url) else { return nil }
        return ProjectPoster.urls(for: project.url).preview
    }
}

private struct GalleryQuery: Equatable {
    let text: String
    let filter: ProjectListFilter
}
