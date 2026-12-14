import Combine
import EasySplatCore
import Foundation
import os

extension Notification.Name {
    static let projectPosterDidChange = Notification.Name("EasySplat.projectPosterDidChange")
}

@MainActor
final class ProjectPosterCoordinator {
    static let projectURLKey = "projectURL"
    nonisolated static let projectIDKey = "projectID"
    nonisolated static let viewerEditDelay: TimeInterval = 2

    struct Activity: Equatable {
        // a run pauses every job; the viewer and a constrained Mac hold only backfill
        var isRunActive = false
        var holdsBackfill = false
    }

    private struct Job: Equatable, Sendable {
        let projectURL: URL
        let key: URL
        var force: Bool
        let isBackfill: Bool
    }

    private enum WorkerPhase {
        case draining
        case waiting([CheckedContinuation<Void, Never>])
        case running(job: Job, task: Task<ProjectPosterRefreshOutcome, Error>)
    }

    private enum WorkerState {
        case idle
        case active(loop: Task<Void, Never>, phase: WorkerPhase)

        var runningJob: (job: Job, task: Task<ProjectPosterRefreshOutcome, Error>)? {
            if case .active(_, .running(let job, let task)) = self { return (job, task) }
            return nil
        }
    }

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "EasySplat",
        category: "ProjectPoster"
    )

    private let poster: ProjectPoster
    private weak var notificationObject: AnyObject?
    private var cancellables: Set<AnyCancellable> = []
    private var isBusy = false
    private var holdsBackfill = false
    private var pendingViewerEdit: URL?
    private let viewerEditSubject = PassthroughSubject<Void, Never>()
    private var pending: [Job] = []
    private var workerState: WorkerState = .idle
    private var memoryRefusals: Set<URL> = []
    private(set) var hasStartedBackfill = false

    private init(
        poster: ProjectPoster,
        activity: AnyPublisher<Activity, Never>,
        notificationObject: AnyObject?
    ) {
        self.poster = poster
        self.notificationObject = notificationObject
        activity
            .removeDuplicates()
            .sink { [weak self] activity in self?.setActivity(activity) }
            .store(in: &cancellables)
    }

    func schedule(_ projectURL: URL, force: Bool = false) {
        let key = ProjectSummary.canonicalURL(for: projectURL)
        memoryRefusals.remove(key)
        if let index = pending.firstIndex(where: { $0.key == key }) {
            let existing = pending.remove(at: index)
            if !existing.isBackfill {
                pending.insert(
                    Job(projectURL: projectURL, key: key, force: existing.force || force, isBackfill: false),
                    at: index
                )
                if let running = workerState.runningJob, running.job.key == key {
                    running.task.cancel()
                }
                return
            }
        }
        let insertion = pending.firstIndex(where: \.isBackfill) ?? pending.endIndex
        pending.insert(Job(projectURL: projectURL, key: key, force: force, isBackfill: false), at: insertion)
        if let running = workerState.runningJob, running.job.key == key {
            running.task.cancel()
        }
        startWorkerIfNeeded()
        wakeWorker()
    }

    func backfill(projects: [ProjectSummary]) {
        hasStartedBackfill = true
        let candidates = projects
            .filter { $0.status == .ready }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
        var seen = memoryRefusals.union(pending.map(\.key))
        if let running = workerState.runningJob { seen.insert(running.job.key) }
        for project in candidates where seen.insert(project.selectionID).inserted {
            pending.append(Job(projectURL: project.url, key: project.selectionID, force: false, isBackfill: true))
        }
        startWorkerIfNeeded()
    }

    func markBackfillStarted() {
        hasStartedBackfill = true
    }

    private func setActivity(_ activity: Activity) {
        isBusy = activity.isRunActive
        holdsBackfill = activity.holdsBackfill
        if let running = workerState.runningJob, isBusy || (holdsBackfill && running.job.isBackfill) {
            running.task.cancel()
        }
        wakeWorker()
    }

    private func wakeWorker() {
        guard case .active(let loop, .waiting(let waiters)) = workerState else { return }
        workerState = .active(loop: loop, phase: .draining)
        waiters.forEach { $0.resume() }
    }

    private func nextJobIndex() -> Int? {
        guard !isBusy else { return nil }
        return holdsBackfill ? pending.firstIndex { !$0.isBackfill } : pending.indices.first
    }

    fileprivate func noteViewerEdit(_ projectURL: URL?) {
        pendingViewerEdit = projectURL
    }

    // a settled edit, or leaving the project before it settles, renders the poster
    fileprivate func flushViewerEdit() {
        guard let url = pendingViewerEdit else { return }
        pendingViewerEdit = nil
        schedule(url)
    }

    private func startWorkerIfNeeded() {
        guard case .idle = workerState, !pending.isEmpty else { return }
        let loop = Task<Void, Never> { [weak self] in
            await self?.drain()
            self?.workerState = .idle
            self?.startWorkerIfNeeded()
        }
        workerState = .active(loop: loop, phase: .draining)
    }

    private func drain() async {
        while !pending.isEmpty {
            guard let index = nextJobIndex() else {
                await withCheckedContinuation { continuation in
                    guard case .active(let loop, let phase) = workerState else {
                        continuation.resume()
                        return
                    }
                    var waiters: [CheckedContinuation<Void, Never>] = if case .waiting(let existing) = phase { existing } else { [] }
                    waiters.append(continuation)
                    workerState = .active(loop: loop, phase: .waiting(waiters))
                }
                continue
            }
            let job = pending.remove(at: index)
            let poster = self.poster
            let task = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return try await poster.refresh(for: job.projectURL, force: job.force, isBackfill: job.isBackfill)
            }
            if case .active(let loop, _) = workerState {
                workerState = .active(loop: loop, phase: .running(job: job, task: task))
            }
            let result = await task.result
            if case .active(let loop, _) = workerState {
                workerState = .active(loop: loop, phase: .draining)
            }
            finish(job, result: result)
        }
    }

    private func finish(_ job: Job, result: Result<ProjectPosterRefreshOutcome, Error>) {
        switch result {
        case .success(.written), .success(.recorded):
            // A Finder copy may be showing a capture frame until its poster is verified.
            StagePosterCache.invalidate(job.projectURL)
            GalleryPosterMemo.forget(job.key)
            CaptureThumbnailCache.shared.invalidate(under: ProjectPoster.directoryURL(for: job.projectURL))
            NotificationCenter.default.post(
                name: .projectPosterDidChange,
                object: notificationObject,
                userInfo: [Self.projectURLKey: job.projectURL, Self.projectIDKey: job.key]
            )
        case .success(.unchanged):
            break
        case .failure(let error) where error is CancellationError:
            if let existingIndex = pending.firstIndex(where: { $0.key == job.key }) {
                pending[existingIndex].force = pending[existingIndex].force || job.force
            } else {
                let insertion = job.isBackfill
                    ? (pending.firstIndex(where: \.isBackfill) ?? pending.endIndex)
                    : 0
                pending.insert(job, at: insertion)
            }
        case .failure(let error):
            if (error as? OffscreenSplatRenderError)?.isMemoryRefusal == true {
                memoryRefusals.insert(job.key)
            }
            Self.log.error(
                "Poster skipped: \(error.localizedDescription, privacy: .public) project=\(job.projectURL.lastPathComponent, privacy: .private)"
            )
        }
    }

}

extension ProjectPosterCoordinator {
    private static let registry = NSMapTable<AppModel, ProjectPosterCoordinator>.weakToStrongObjects()

    static func noteViewerEdit(for model: AppModel, projectURL: URL) {
        guard let coordinator = registry.object(forKey: model) else { return }
        coordinator.noteViewerEdit(projectURL)
        coordinator.viewerEditSubject.send()
    }

    static func coordinator(for model: AppModel) -> ProjectPosterCoordinator? {
        if let existing = registry.object(forKey: model) { return existing }
        guard model.projectBaseURL == nil,
              AppConfig.releaseVerificationConfiguration == nil,
              let offscreen = try? OffscreenSplatRenderer(
                isTrainingInFlight: { [weak model] in
                    await MainActor.run { model?.isTrainingInFlight ?? false }
                }
              ) else {
            return nil
        }
        let poster = ProjectPoster(
            resolver: model.publishedResultResolver,
            renderer: offscreen
        )
        let activity = model.objectWillChange
            .prepend(())
            .combineLatest(SystemConditions.shared.$isConstrained)
            .receive(on: DispatchQueue.main)
            .map { [weak model] _, isConstrained in
                Activity(
                    isRunActive: model?.isRunActive ?? false,
                    holdsBackfill: (model?.viewState == .viewer) || isConstrained
                )
            }
            .removeDuplicates()
        let coordinator = ProjectPosterCoordinator(
            poster: poster,
            activity: activity.eraseToAnyPublisher(),
            notificationObject: model
        )
        coordinator.viewerEditSubject
            .debounce(for: .seconds(viewerEditDelay), scheduler: DispatchQueue.main)
            .sink { [weak coordinator] _ in coordinator?.flushViewerEdit() }
            .store(in: &coordinator.cancellables)
        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .map { [weak model] _ in model?.workspaceRoute }
            .removeDuplicates()
            .filter { $0 == .gallery }
            .sink { [weak model, weak coordinator] _ in
                guard model?.isSwappingWorkspace == false else { return }
                coordinator?.flushViewerEdit()
            }
            .store(in: &coordinator.cancellables)
        model.$currentProjectURL
            .removeDuplicates()
            .dropFirst()
            .sink { [weak model, weak coordinator] _ in
                guard model?.isSwappingWorkspace == false else { return }
                coordinator?.flushViewerEdit()
            }
            .store(in: &coordinator.cancellables)
        registry.setObject(coordinator, forKey: model)
        return coordinator
    }
}

extension AppModel {
    func scheduleProjectPoster(for projectURL: URL) {
        ProjectPosterCoordinator.coordinator(for: self)?.schedule(projectURL)
    }

    func startProjectPosterBackfill() {
        guard let coordinator = ProjectPosterCoordinator.coordinator(for: self),
              !coordinator.hasStartedBackfill else { return }
        coordinator.markBackfillStarted()
        Task { [weak self, weak coordinator] in
            // a later refresh cancels the launch one, so wait for whichever is current
            var waited: Task<Void, Never>?
            while let refresh = self?.projectSummaryRefreshTask, refresh != waited {
                waited = refresh
                await refresh.value
            }
            guard let self, let coordinator else { return }
            coordinator.backfill(projects: projectSummaries)
        }
    }
}
