import Combine
import CoreSpotlight
import EasySplatCore
import Foundation
import OSLog
import UniformTypeIdentifiers

private struct SpotlightRecord: Equatable, Sendable {
    var id: String
    var title: String
    var contentDescription: String
    var keywords: [String]
    var projectURL: URL
    var thumbnailURL: URL?
    var thumbnailModifiedAt: Date?

    var fingerprint: SpotlightFingerprint {
        SpotlightFingerprint(
            title: title, contentDescription: contentDescription, keywords: keywords,
            projectPath: projectURL.path, thumbnailModifiedAt: thumbnailModifiedAt
        )
    }
}

// what CoreSpotlight was last given for one item; kept across launches
private struct SpotlightFingerprint: Codable, Equatable, Sendable {
    var title: String
    var contentDescription: String
    var keywords: [String]
    var projectPath: String
    var thumbnailModifiedAt: Date?
}

private struct SpotlightIndexEntry: Sendable {
    // nil when loaded from disk, so the first sync after launch rebuilds and diffs every record once
    var input: SpotlightRecordInput?
    var fingerprint: SpotlightFingerprint
}

private struct SpotlightSyncPlan: Sendable {
    var entries: [String: SpotlightIndexEntry]
    var upserts: [SpotlightRecord]
    var deletions: [String]
}

private struct PersistedSpotlightIndex: Codable {
    static let currentVersion = 1
    var version: Int
    var bundleIdentifier: String
    var items: [String: SpotlightFingerprint]
}

@MainActor
final class SpotlightIndexer {
    nonisolated static let domain = "projects"
    nonisolated static let batchSize = 50
    nonisolated static let coalesceDelay: Duration = .seconds(2)
    // the system store can be erased or rebuilt behind our back; past this age the saved diff is not trusted
    nonisolated static let persistedIndexMaximumAge: TimeInterval = 7 * 24 * 60 * 60

    private enum IndexState {
        case unknown
        case replaceAllRequired
        case synced([String: SpotlightIndexEntry])
    }

    private enum SyncFollowUp {
        case none
        case diff
        case fullReplace
    }

    private enum SyncLoop {
        case idle
        case scheduled(task: Task<Void, Never>, followUp: SyncFollowUp)
    }

    private let model: AppModel
    private var cancellables: Set<AnyCancellable> = []
    private var indexState: IndexState = .unknown
    private var syncLoop: SyncLoop = .idle
    private var syncGeneration: UInt64 = 0
    private var staleIDs: Set<String> = []
    private var reindexDelegate: SpotlightReindexDelegate?

    // skip CoreSpotlight from xctest / swift run so dev builds dont pollute the index
    static func make(for model: AppModel) -> SpotlightIndexer? {
        guard model.projectBaseURL == nil,
              !AppModel.isHostedByXCTest,
              AppConfig.releaseVerificationConfiguration == nil,
              Bundle.main.bundleIdentifier != nil,
              CSSearchableIndex.isIndexingAvailable() else {
            return nil
        }
        return SpotlightIndexer(model: model)
    }

    private init(model: AppModel) {
        self.model = model
        let delegate = SpotlightReindexDelegate { [weak self] ids in
            Task { @MainActor in self?.reindexRequested(ids) }
        }
        reindexDelegate = delegate
        CSSearchableIndex.default().indexDelegate = delegate
        model.$projectSummaries
            .sink { [weak self] _ in self?.scheduleSync() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .projectPosterDidChange, object: model)
            .compactMap { note -> URL? in
                if let id = note.userInfo?[ProjectPosterCoordinator.projectIDKey] as? URL { return id }
                return (note.userInfo?[ProjectPosterCoordinator.projectURLKey] as? URL).map(ProjectSummary.canonicalURL(for:))
            }
            .sink { [weak self] id in self?.posterDidChange(projectID: id) }
            .store(in: &cancellables)
    }

    nonisolated static func projectURL(for activity: NSUserActivity) -> URL? {
        guard activity.activityType == CSSearchableItemActionType,
              let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              id.hasPrefix("/") else {
            return nil
        }
        let url = URL(fileURLWithPath: id, isDirectory: true)
        guard AppDelegate.isProjectBundle(url) else { return nil }
        return url
    }

    // a new poster changes one item; leave the rest of the index alone
    private func posterDidChange(projectID: URL) {
        guard let summary = model.projectSummaries.first(where: { $0.selectionID == projectID }) else { return }
        let input = SpotlightRecordInput(summary)
        guard case .synced = indexState, case .idle = syncLoop else {
            staleIDs.insert(input.id)
            scheduleSync()
            return
        }
        let generation = syncGeneration
        Task { [weak self] in
            let record = await Task.detached(priority: .utility) { SpotlightIndexer.record(for: input) }.value
            let succeeded = await CoreSpotlight.index([record])
            guard let self else { return }
            if succeeded, case .synced(var entries) = indexState, syncGeneration == generation, case .idle = syncLoop {
                entries[input.id] = SpotlightIndexEntry(input: input, fingerprint: record.fingerprint)
                indexState = .synced(entries)
            } else {
                staleIDs.insert(input.id)
                scheduleSync()
            }
        }
    }

    // nil asks for everything: Spotlight lost its store
    private func reindexRequested(_ ids: Set<String>?) {
        if let ids {
            staleIDs.formUnion(ids)
            scheduleSync(followUp: .diff)
        } else {
            indexState = .replaceAllRequired
            scheduleSync(followUp: .fullReplace)
        }
    }

    private func scheduleSync(followUp: SyncFollowUp = .diff) {
        if case .scheduled(let task, let existing) = syncLoop {
            let next: SyncFollowUp = (existing == .fullReplace || followUp == .fullReplace) ? .fullReplace : .diff
            syncLoop = .scheduled(task: task, followUp: next)
            return
        }
        let task = Task<Void, Never> { [weak self] in
            try? await Task.sleep(for: SpotlightIndexer.coalesceDelay)
            await self?.sync()
        }
        syncLoop = .scheduled(task: task, followUp: .none)
    }

    private func sync() async {
        // everything published during the delay is covered by this read
        if case .scheduled(let task, _) = syncLoop {
            syncLoop = .scheduled(task: task, followUp: .none)
        }
        syncGeneration &+= 1
        // a partial launch list would delete every item it doesnt hold yet
        guard model.lastLibraryScanAt != nil else {
            syncLoop = .idle
            return
        }
        let inputs = model.projectSummaries.map(SpotlightRecordInput.init)
        let previous: [String: SpotlightIndexEntry]?
        let loadedFromDisk: Bool
        switch indexState {
        case .synced(let entries):
            previous = entries
            loadedFromDisk = false
        case .replaceAllRequired:
            previous = nil
            loadedFromDisk = false
        case .unknown:
            previous = await Task.detached(priority: .utility) { SpotlightIndexer.loadPersistedIndex() }.value
            loadedFromDisk = previous != nil
        }
        let stale = staleIDs
        staleIDs = []
        let plan = await Task.detached(priority: .utility) {
            SpotlightIndexer.plan(inputs: inputs, previous: previous, stale: stale)
        }.value
        var succeeded = true
        if previous != nil {
            if !plan.deletions.isEmpty {
                succeeded = await CoreSpotlight.delete(ids: plan.deletions) && succeeded
            }
            for batch in Self.batches(plan.upserts) {
                succeeded = await CoreSpotlight.index(batch) && succeeded
            }
        } else {
            succeeded = await CoreSpotlight.replaceAll(with: plan.upserts)
        }
        let fullReplaceArrivedMidSync: Bool = {
            if case .scheduled(_, .fullReplace) = syncLoop { return true }
            if case .replaceAllRequired = indexState { return previous != nil }
            return false
        }()
        if fullReplaceArrivedMidSync {
            indexState = .replaceAllRequired
            await Task.detached(priority: .utility) { SpotlightIndexer.persist(nil) }.value
            syncLoop = .idle
            scheduleSync(followUp: .fullReplace)
            return
        }
        // a failed call leaves the index unknown; start over from a full replace next time
        indexState = succeeded ? .synced(plan.entries) : .unknown
        if !succeeded || !loadedFromDisk || previous == nil || !plan.upserts.isEmpty || !plan.deletions.isEmpty {
            let fingerprints = succeeded ? plan.entries.mapValues(\.fingerprint) : nil
            await Task.detached(priority: .utility) { SpotlightIndexer.persist(fingerprints) }.value
        }
        // re-check in case reindexRequested(nil) arrived during persist
        let followUp: SyncFollowUp
        if case .scheduled(_, let pending) = syncLoop {
            followUp = pending
        } else {
            followUp = .none
        }
        syncLoop = .idle
        if followUp == .fullReplace {
            indexState = .replaceAllRequired
            await Task.detached(priority: .utility) { SpotlightIndexer.persist(nil) }.value
            scheduleSync(followUp: .fullReplace)
        } else if followUp == .diff || !staleIDs.isEmpty {
            scheduleSync(followUp: .diff)
        }
    }

    private nonisolated static func plan(
        inputs: [SpotlightRecordInput], previous: [String: SpotlightIndexEntry]?, stale: Set<String>
    ) -> SpotlightSyncPlan {
        var entries: [String: SpotlightIndexEntry] = [:]
        var upserts: [SpotlightRecord] = []
        for input in inputs where entries[input.id] == nil {
            let earlier = previous?[input.id]
            if let earlier, earlier.input == input, !stale.contains(input.id) {
                entries[input.id] = earlier
                continue
            }
            let record = record(for: input)
            entries[input.id] = SpotlightIndexEntry(input: input, fingerprint: record.fingerprint)
            if earlier?.fingerprint != record.fingerprint || stale.contains(input.id) {
                upserts.append(record)
            }
        }
        let deletions = previous.map { $0.keys.filter { entries[$0] == nil }.sorted() } ?? []
        return SpotlightSyncPlan(entries: entries, upserts: upserts, deletions: deletions)
    }

    private nonisolated static var persistedIndexURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("EasySplat", isDirectory: true)
            .appendingPathComponent("spotlight-index.json")
    }

    // missing, unreadable, old or written by another build means a full replace
    private nonisolated static func loadPersistedIndex() -> [String: SpotlightIndexEntry]? {
        guard let url = persistedIndexURL, let bundleIdentifier = Bundle.main.bundleIdentifier,
              let savedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(savedAt) < persistedIndexMaximumAge,
              let data = try? Data(contentsOf: url),
              let persisted = try? JSONDecoder().decode(PersistedSpotlightIndex.self, from: data),
              persisted.version == PersistedSpotlightIndex.currentVersion,
              persisted.bundleIdentifier == bundleIdentifier else { return nil }
        return persisted.items.mapValues { SpotlightIndexEntry(input: nil, fingerprint: $0) }
    }

    private nonisolated static func persist(_ items: [String: SpotlightFingerprint]?) {
        guard let url = persistedIndexURL else { return }
        guard let items, let bundleIdentifier = Bundle.main.bundleIdentifier else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let persisted = PersistedSpotlightIndex(
            version: PersistedSpotlightIndex.currentVersion, bundleIdentifier: bundleIdentifier, items: items
        )
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(persisted).write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private nonisolated static func batches(_ records: [SpotlightRecord]) -> [[SpotlightRecord]] {
        stride(from: 0, to: records.count, by: batchSize).map {
            Array(records[$0..<min($0 + batchSize, records.count)])
        }
    }

    private nonisolated static func record(for input: SpotlightRecordInput) -> SpotlightRecord {
        let thumbnail = ProjectPoster.urls(for: input.url).thumbnail
        let thumbnailDate = (try? thumbnail.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        return SpotlightRecord(
            id: input.id,
            title: input.title,
            contentDescription: contentDescription(for: input),
            keywords: keywords(for: input.input),
            projectURL: input.url,
            thumbnailURL: thumbnailDate == nil ? nil : thumbnail,
            thumbnailModifiedAt: thumbnailDate
        )
    }

    private nonisolated static func contentDescription(for input: SpotlightRecordInput) -> String {
        guard input.state == .ready else {
            return ProjectListPresentation.statusText(for: input.state)
        }
        let date = input.completedAt.formatted(.dateTime.month(.abbreviated).day().year())
        guard let splatCount = input.splatCount else { return date }
        let count = splatCount.formatted(.number)
        return "\(count) \(splatCount == 1 ? "splat" : "splats"), \(date)"
    }

    private nonisolated static func keywords(for input: InputSpec?) -> [String] {
        var words = ["splat", "3D"]
        switch input {
        case .video: words.append("video")
        case .photos: words.append("photos")
        case .mixed: words += ["video", "photos"]
        case .dataset(let kind, _): words.append(kind.displayName)
        case nil: break
        }
        return words
    }
}

private struct SpotlightRecordInput: Sendable, Equatable {
    var id: String
    var url: URL
    var title: String
    var state: ProjectState
    var completedAt: Date
    var input: InputSpec?
    var splatCount: Int?

    init(_ summary: ProjectSummary) {
        id = summary.selectionID.path
        url = summary.url
        title = summary.title
        state = summary.state
        completedAt = summary.lastRunCompletedAt
        input = summary.input
        splatCount = summary.state == .ready ? summary.splatCount : nil
    }
}

private final class SpotlightReindexDelegate: NSObject, CSSearchableIndexDelegate {
    private let onReindex: @Sendable (Set<String>?) -> Void

    init(onReindex: @escaping @Sendable (Set<String>?) -> Void) {
        self.onReindex = onReindex
    }

    func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexAllSearchableItemsWithAcknowledgementHandler acknowledgementHandler: @escaping () -> Void
    ) {
        onReindex(nil)
        acknowledgementHandler()
    }

    func searchableIndex(
        _ searchableIndex: CSSearchableIndex,
        reindexSearchableItemsWithIdentifiers identifiers: [String],
        acknowledgementHandler: @escaping () -> Void
    ) {
        onReindex(Set(identifiers))
        acknowledgementHandler()
    }
}

private enum CoreSpotlight {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.easysplat.app",
        category: "Spotlight"
    )

    static func replaceAll(with records: [SpotlightRecord]) async -> Bool {
        var succeeded = await perform("reset") { index, done in
            index.deleteSearchableItems(withDomainIdentifiers: [SpotlightIndexer.domain], completionHandler: done)
        }
        for start in stride(from: 0, to: records.count, by: SpotlightIndexer.batchSize) {
            succeeded = await index(Array(records[start..<min(start + SpotlightIndexer.batchSize, records.count)])) && succeeded
        }
        return succeeded
    }

    static func index(_ records: [SpotlightRecord]) async -> Bool {
        guard !records.isEmpty else { return true }
        let items = records.map(item(for:))
        return await perform("index") { index, done in
            index.indexSearchableItems(items, completionHandler: done)
        }
    }

    static func delete(ids: [String]) async -> Bool {
        guard !ids.isEmpty else { return true }
        return await perform("delete") { index, done in
            index.deleteSearchableItems(withIdentifiers: ids, completionHandler: done)
        }
    }

    private static func perform(
        _ name: String,
        _ body: @escaping (CSSearchableIndex, @escaping @Sendable ((any Error)?) -> Void) -> Void
    ) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            body(CSSearchableIndex.default()) { error in
                if let error {
                    log.error("Spotlight \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume(returning: error == nil)
            }
        }
    }

    private static func item(for record: SpotlightRecord) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: AppDelegate.projectBundleType ?? .package)
        attributes.title = record.title
        attributes.displayName = record.title
        attributes.contentDescription = record.contentDescription
        attributes.keywords = record.keywords
        attributes.contentURL = record.projectURL
        attributes.thumbnailURL = record.thumbnailURL
        return CSSearchableItem(
            uniqueIdentifier: record.id,
            domainIdentifier: SpotlightIndexer.domain,
            attributeSet: attributes
        )
    }
}
