import Combine
import SwiftUI

@MainActor
final class GalleryState: ObservableObject {
    @Published var searchText = ""
    @Published private(set) var findRequest = 0
    @Published var renameRequest = 0
    let searchNavigation = PassthroughSubject<KeyEquivalent, Never>()
    // remembered so a returning gallery lays out its columns on the first frame
    var lastFittingColumns = 0
    private var memo: (key: MemoKey, projects: [ProjectSummary], ids: [URL])?
    private var captions: (generation: Int, entries: [URL: CaptionEntry]) = (0, [:])
    private var cachedCanonicalActiveRun: (raw: URL, canonical: URL)?
    private var cachedCanonicalActiveOrCurrent: (raw: URL, canonical: URL)?

    private struct CaptionEntry {
        let isActiveRun: Bool
        let runPhase: String?
        let caption: GalleryCaption
    }

    struct MemoKey: Equatable {
        let generation: Int
        let filter: ProjectListFilter
        let sort: ProjectListSort
        let query: String
    }

    struct VisibleProjects {
        let key: MemoKey
        let projects: [ProjectSummary]
        let ids: [URL]
    }

    func requestFind() {
        findRequest += 1
    }

    func canonicalActiveRunID(for url: URL?) -> URL? {
        guard let url else {
            cachedCanonicalActiveRun = nil
            return nil
        }
        if let cached = cachedCanonicalActiveRun, cached.raw == url { return cached.canonical }
        let canonical = ProjectSummary.canonicalURL(for: url)
        cachedCanonicalActiveRun = (url, canonical)
        return canonical
    }

    func canonicalActiveOrCurrentID(for url: URL?, activeRunURL: URL?, activeRunID: URL?) -> URL? {
        guard let url else {
            cachedCanonicalActiveOrCurrent = nil
            return nil
        }
        if let activeRunURL, url == activeRunURL, let activeRunID {
            cachedCanonicalActiveOrCurrent = (url, activeRunID)
            return activeRunID
        }
        if let cached = cachedCanonicalActiveOrCurrent, cached.raw == url { return cached.canonical }
        let canonical = ProjectSummary.canonicalURL(for: url)
        cachedCanonicalActiveOrCurrent = (url, canonical)
        return canonical
    }

    func visibleProjectsAndIDs(
        from model: AppModel,
        filter: ProjectListFilter,
        sort: ProjectListSort,
        query: String
    ) -> VisibleProjects {
        let key = MemoKey(
            generation: model.projectSummariesGeneration,
            filter: filter,
            sort: sort,
            query: query.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if let memo, memo.key == key {
            return VisibleProjects(key: memo.key, projects: memo.projects, ids: memo.ids)
        }
        let projects = ProjectListPresentation.visibleProjects(
            model.projectSummaries,
            filter: filter,
            sort: sort,
            searchText: key.query
        )
        let ids = projects.map(\.selectionID)
        memo = (key, projects, ids)
        return VisibleProjects(key: key, projects: projects, ids: ids)
    }

    func visibleProjects(
        from model: AppModel,
        filter: ProjectListFilter,
        sort: ProjectListSort,
        query: String
    ) -> [ProjectSummary] {
        visibleProjectsAndIDs(from: model, filter: filter, sort: sort, query: query).projects
    }

    // captions format dates, so a tile reuses its own until the library or its run phase changes
    func caption(
        for project: ProjectSummary,
        generation: Int,
        isActiveRun: Bool,
        runPhase: String?
    ) -> GalleryCaption {
        if captions.generation != generation { captions = (generation, [:]) }
        if let entry = captions.entries[project.selectionID],
           entry.isActiveRun == isActiveRun, entry.runPhase == runPhase {
            return entry.caption
        }
        let caption = GalleryCaption.make(for: project, isActiveRun: isActiveRun, runPhase: runPhase)
        captions.entries[project.selectionID] = CaptionEntry(
            isActiveRun: isActiveRun,
            runPhase: runPhase,
            caption: caption
        )
        return caption
    }
}

struct GalleryOpenOrigin {
    var frame: CGRect
    var poster: CGImage?
}

struct GalleryActions {
    var willOpen: @MainActor (ProjectSummary, GalleryOpenOrigin?) -> Void = { _, _ in }
    var cancelOpen: @MainActor () -> Void = {}
    var newSplat: @MainActor () -> Void = {}
    var addInputs: @MainActor (DropURLLoadBatch) -> Void = { _ in }
}
