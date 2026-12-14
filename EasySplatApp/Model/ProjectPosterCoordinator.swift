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

    private struct Job: Equatable, Sendable {
        let projectURL: URL
        var force: Bool
        let isBackfill: Bool
    }

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "EasySplat",
        category: "ProjectPoster"
    )

    private let poster: ProjectPoster
    private weak var notificationObject: AnyObject?
    private var cancellables: Set<AnyCancellable> = []
    private var isBusy = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var pending: [Job] = []
    private var worker: Task<Void, Never>?
    private var running: (job: Job, task: Task<ProjectPosterRefreshOutcome, Error>)?
    private var memoryRefusals: Set<URL> = []
    private(set) var hasStartedBackfill = false

    private init(
        poster: ProjectPoster,
        activity: AnyPublisher<Bool, Never>,
        notificationObject: AnyObject?
    ) {
        self.poster = poster
        self.notificationObject = notificationObject
        activity
            .removeDuplicates()
            .sink { [weak self] busy in self?.setBusy(busy) }
            .store(in: &cancellables)
    }

    func schedule(_ projectURL: URL, force: Bool = false) {
        let key = ProjectSummary.canonicalURL(for: projectURL)
        memoryRefusals.remove(key)
        if let index = pending.firstIndex(where: { Self.sameProject($0.projectURL, key) }) {
            let existing = pending.remove(at: index)
            if !existing.isBackfill {
                pending.insert(
                    Job(projectURL: projectURL, force: existing.force || force, isBackfill: false),
                    at: index
                )
                if let running, Self.sameProject(running.job.projectURL, key) {
                    running.task.cancel()
                }
                return
            }
        }
        let insertion = pending.firstIndex(where: \.isBackfill) ?? pending.endIndex
        pending.insert(Job(projectURL: projectURL, force: force, isBackfill: false), at: insertion)
        if let running, Self.sameProject(running.job.projectURL, key) {
            running.task.cancel()
        }
        startWorkerIfNeeded()
    }

    func backfill(projects: [ProjectSummary]) {
        hasStartedBackfill = true
        let candidates = projects
            .filter { $0.status == .ready }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
        for project in candidates {
            let key = ProjectSummary.canonicalURL(for: project.url)
            guard !memoryRefusals.contains(key),
                  !pending.contains(where: { Self.sameProject($0.projectURL, key) }) else {
                continue
            }
            pending.append(Job(projectURL: project.url, force: false, isBackfill: true))
        }
        startWorkerIfNeeded()
    }

    func markBackfillStarted() {
        hasStartedBackfill = true
    }

    private func setBusy(_ busy: Bool) {
        isBusy = busy
        if busy {
            running?.task.cancel()
        } else {
            let waiters = idleWaiters
            idleWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private func startWorkerIfNeeded() {
        guard worker == nil, !pending.isEmpty else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            self?.startWorkerIfNeeded()
        }
    }

    private func drain() async {
        while !pending.isEmpty {
            if isBusy {
                await withCheckedContinuation { idleWaiters.append($0) }
                continue
            }
            let job = pending.removeFirst()
            let poster = self.poster
            let task = Task.detached(priority: .utility) {
                if !job.force, ProjectPoster.isCurrent(for: job.projectURL) {
                    return ProjectPosterRefreshOutcome.unchanged
                }
                try Task.checkCancellation()
                return try await poster.refresh(for: job.projectURL, force: job.force)
            }
            running = (job, task)
            let result = await task.result
            running = nil
            finish(job, result: result)
        }
    }

    private func finish(_ job: Job, result: Result<ProjectPosterRefreshOutcome, Error>) {
        switch result {
        case .success(.written):
            StagePosterCache.invalidate(job.projectURL)
            CaptureThumbnailCache.shared.invalidate(under: job.projectURL)
            NotificationCenter.default.post(
                name: .projectPosterDidChange,
                object: notificationObject,
                userInfo: [Self.projectURLKey: job.projectURL]
            )
        case .success(.unchanged), .success(.recorded):
            break
        case .failure(let error) where error is CancellationError:
            let key = ProjectSummary.canonicalURL(for: job.projectURL)
            if let existingIndex = pending.firstIndex(where: { Self.sameProject($0.projectURL, key) }) {
                pending[existingIndex].force = pending[existingIndex].force || job.force
            } else {
                let insertion = job.isBackfill
                    ? (pending.firstIndex(where: \.isBackfill) ?? pending.endIndex)
                    : 0
                pending.insert(job, at: insertion)
            }
        case .failure(let error):
            if (error as? OffscreenSplatRenderError)?.isMemoryRefusal == true {
                memoryRefusals.insert(ProjectSummary.canonicalURL(for: job.projectURL))
            }
            Self.log.error(
                "Poster skipped: \(error.localizedDescription, privacy: .public) project=\(job.projectURL.lastPathComponent, privacy: .private)"
            )
        }
    }

    private static func sameProject(_ url: URL, _ canonical: URL) -> Bool {
        ProjectSummary.canonicalURL(for: url) == canonical
    }
}

extension ProjectPosterCoordinator {
    private static let registry = NSMapTable<AppModel, ProjectPosterCoordinator>.weakToStrongObjects()

    static func coordinator(for model: AppModel) -> ProjectPosterCoordinator? {
        if let existing = registry.object(forKey: model) { return existing }
        guard model.projectBaseURL == nil,
              AppConfig.releaseVerificationConfiguration == nil,
              let offscreen = try? OffscreenSplatRenderer(
                isTrainingInFlight: { [weak model] in
                    await MainActor.run { model?.isRunBackgroundable ?? false }
                }
              ) else {
            return nil
        }
        let poster = ProjectPoster(
            resolver: model.publishedResultResolver,
            renderer: offscreen
        )
        let coordinator = ProjectPosterCoordinator(
            poster: poster,
            activity: model.$isRunActive.eraseToAnyPublisher(),
            notificationObject: model
        )
        model.$currentViewerPreferences
            .removeDuplicates()
            .dropFirst()
            .sink { [weak model, weak coordinator] _ in
                guard let url = model?.currentProjectURL else { return }
                coordinator?.schedule(url)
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
        let refresh = projectSummaryRefreshTask
        Task { [weak self, weak coordinator] in
            await refresh?.value
            guard let self, let coordinator else { return }
            coordinator.backfill(projects: projectSummaries)
        }
    }
}
