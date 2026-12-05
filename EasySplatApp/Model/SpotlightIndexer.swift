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
}

@MainActor
final class SpotlightIndexer {
    nonisolated static let domain = "projects"
    nonisolated static let batchSize = 50

    private let model: AppModel
    private var cancellables: Set<AnyCancellable> = []
    private var indexed: [String: SpotlightRecord]?
    private var syncTask: Task<Void, Never>?
    private var needsSync = false
    private var staleIDs: Set<String> = []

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
        model.$projectSummaries
            .sink { [weak self] summaries in self?.scheduleSync(summaries) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .projectPosterDidChange, object: model)
            .compactMap { $0.userInfo?[ProjectPosterCoordinator.projectURLKey] as? URL }
            .sink { [weak self] url in self?.posterDidChange(at: url) }
            .store(in: &cancellables)
    }

    nonisolated static func projectURL(for activity: NSUserActivity) -> URL? {
        guard activity.activityType == CSSearchableItemActionType,
              let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
              id.hasPrefix("/") else {
            return nil
        }
        return URL(fileURLWithPath: id, isDirectory: true)
    }

    private func posterDidChange(at projectURL: URL) {
        staleIDs.insert(Self.id(for: projectURL))
        scheduleSync(model.projectSummaries)
    }

    private func scheduleSync(_ summaries: [ProjectSummary]) {
        guard syncTask == nil else {
            needsSync = true
            return
        }
        syncTask = Task { [weak self] in
            await self?.sync(summaries)
        }
    }

    private func sync(_ summaries: [ProjectSummary]) async {
        let inputs = summaries.map(SpotlightRecordInput.init)
        let records = await Task.detached(priority: .utility) {
            inputs.map(SpotlightIndexer.record(for:))
        }.value
        let stale = staleIDs
        staleIDs = []
        if let indexed {
            let currentIDs = Set(records.map(\.id))
            let upserts = records.filter { indexed[$0.id] != $0 || stale.contains($0.id) }
            let deletions = indexed.keys.filter { !currentIDs.contains($0) }.sorted()
            if !deletions.isEmpty {
                await CoreSpotlight.delete(ids: deletions)
            }
            for batch in Self.batches(upserts) {
                await CoreSpotlight.index(batch)
            }
        } else {
            await CoreSpotlight.replaceAll(with: records)
        }
        indexed = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        syncTask = nil
        if needsSync {
            needsSync = false
            scheduleSync(model.projectSummaries)
        }
    }

    private nonisolated static func batches(_ records: [SpotlightRecord]) -> [[SpotlightRecord]] {
        stride(from: 0, to: records.count, by: batchSize).map {
            Array(records[$0..<min($0 + batchSize, records.count)])
        }
    }

    private nonisolated static func id(for projectURL: URL) -> String {
        ProjectSummary.canonicalURL(for: projectURL).path
    }

    private nonisolated static func record(for input: SpotlightRecordInput) -> SpotlightRecord {
        let splatCount = input.status == .ready
            ? ProjectArtifactValidator.readPlyHeader(at: ProjectPaths(root: input.url).outputSplatURL)?.vertexCount
            : nil
        let thumbnail = ProjectPoster.urls(for: input.url).thumbnail
        let thumbnailDate = (try? thumbnail.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        return SpotlightRecord(
            id: id(for: input.url),
            title: input.title,
            contentDescription: contentDescription(for: input, splatCount: splatCount),
            keywords: keywords(for: input.input),
            projectURL: input.url,
            thumbnailURL: thumbnailDate == nil ? nil : thumbnail,
            thumbnailModifiedAt: thumbnailDate
        )
    }

    private nonisolated static func contentDescription(for input: SpotlightRecordInput, splatCount: Int?) -> String {
        guard input.status == .ready else {
            return ProjectListPresentation.statusText(
                status: input.status,
                isInterrupted: input.isInterrupted,
                hasPreviousResultHint: input.hasPreviousResultHint
            )
        }
        let date = input.completedAt.formatted(.dateTime.month(.abbreviated).day().year())
        guard let splatCount else { return date }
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

private struct SpotlightRecordInput: Sendable {
    var url: URL
    var title: String
    var status: ProjectStatus
    var isInterrupted: Bool
    var hasPreviousResultHint: Bool
    var completedAt: Date
    var input: InputSpec?

    init(_ summary: ProjectSummary) {
        url = summary.url
        title = summary.title
        status = summary.status
        isInterrupted = summary.isInterrupted
        hasPreviousResultHint = summary.hasPreviousResultHint
        completedAt = summary.lastRunCompletedAt
        input = summary.input
    }
}

private enum CoreSpotlight {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.easysplat.app",
        category: "Spotlight"
    )

    static func replaceAll(with records: [SpotlightRecord]) async {
        await perform("reset") { index, done in
            index.deleteSearchableItems(withDomainIdentifiers: [SpotlightIndexer.domain], completionHandler: done)
        }
        for start in stride(from: 0, to: records.count, by: SpotlightIndexer.batchSize) {
            await index(Array(records[start..<min(start + SpotlightIndexer.batchSize, records.count)]))
        }
    }

    static func index(_ records: [SpotlightRecord]) async {
        guard !records.isEmpty else { return }
        let items = records.map(item(for:))
        await perform("index") { index, done in
            index.indexSearchableItems(items, completionHandler: done)
        }
    }

    static func delete(ids: [String]) async {
        guard !ids.isEmpty else { return }
        await perform("delete") { index, done in
            index.deleteSearchableItems(withIdentifiers: ids, completionHandler: done)
        }
    }

    private static func perform(
        _ name: String,
        _ body: @escaping (CSSearchableIndex, @escaping @Sendable ((any Error)?) -> Void) -> Void
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            body(CSSearchableIndex.default()) { error in
                if let error {
                    log.error("Spotlight \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume()
            }
        }
    }

    private static let contentType = UTType(filenameExtension: "easysplatproj", conformingTo: .package) ?? .package

    private static func item(for record: SpotlightRecord) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: contentType)
        attributes.title = record.title
        attributes.displayName = record.title
        attributes.contentDescription = record.contentDescription
        attributes.keywords = record.keywords
        attributes.contentURL = record.projectURL
        if let thumbnailURL = record.thumbnailURL {
            attributes.thumbnailData = try? Data(contentsOf: thumbnailURL)
        }
        return CSSearchableItem(
            uniqueIdentifier: record.id,
            domainIdentifier: SpotlightIndexer.domain,
            attributeSet: attributes
        )
    }
}
