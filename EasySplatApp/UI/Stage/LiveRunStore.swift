import Combine
import EasySplatCore
import Foundation
import simd

enum LiveRunTuning {
    static let fastSolveGuard: TimeInterval = 1.5
    static let canonicalPointLimit = 300_000
    static let telemetryPublishInterval: TimeInterval = 0.5
    static let registrationPublishInterval: TimeInterval = 0.25
    static let telemetryPointLimit = 600
}

enum LiveRunOutcome: Sendable, Equatable {
    case running
    case finished
    case failed
}

struct LiveTrainingPoint: Sendable, Equatable {
    var iteration: Int
    var loss: Double?
    var gaussianCount: Int
    var elapsedSeconds: Double
}

struct LiveTrainingSeries: Sendable, Equatable {
    private(set) var storedPoints: [LiveTrainingPoint] = []
    private(set) var latest: LiveTrainingPoint?
    private(set) var stride = 1
    private var offered = 0
    let limit: Int

    init(limit: Int = LiveRunTuning.telemetryPointLimit) {
        self.limit = max(2, limit)
    }

    var points: [LiveTrainingPoint] {
        guard let latest, storedPoints.last?.iteration != latest.iteration else {
            return storedPoints
        }
        var series = storedPoints
        if series.count >= limit { series.removeLast() }
        series.append(latest)
        return series
    }

    var isEmpty: Bool { storedPoints.isEmpty && latest == nil }

    mutating func append(_ point: LiveTrainingPoint) {
        if let last = storedPoints.last, last.iteration >= point.iteration {
            storedPoints.removeAll { $0.iteration >= point.iteration }
        }
        if offered % stride == 0 {
            storedPoints.append(point)
            if storedPoints.count > limit {
                storedPoints = storedPoints.enumerated().compactMap {
                    $0.offset % 2 == 0 ? $0.element : nil
                }
                stride *= 2
            }
        }
        offered += 1
        latest = point
    }

    func seeded(with samples: [LiveTrainingPoint]) -> LiveTrainingSeries {
        var series = LiveTrainingSeries(limit: limit)
        for sample in samples { series.append(sample) }
        for point in points { series.append(point) }
        return series
    }
}

struct LiveRunState: Sendable {
    var runID = 0
    var projectURL: URL?
    var outcome: LiveRunOutcome?
    var stage: PipelineStage?

    var mappingAttempt = 0
    var totalImageCount = 0
    var attemptStartedAt: Date?
    var registeredImageCount = 0
    var registeredNamesRevision = 0
    var rawSnapshot: SfmMapperSnapshot?
    var rawSnapshotRevision = 0

    enum CanonicalLoadState: Sendable {
        case idle
        case pending
        case loaded(SparseSceneSnapshot)
    }

    var canonicalLoad: CanonicalLoadState = .idle
    var viewEvidence: ViewEvidence?
    var sourceToCanonical: simd_quatf?
    var canonicalRevision = 0

    var canonicalScene: SparseSceneSnapshot? {
        if case .loaded(let scene) = canonicalLoad { return scene }
        return nil
    }
    var isCanonicalLoadPending: Bool {
        if case .pending = canonicalLoad { return true }
        return false
    }

    var training = LiveTrainingSeries()
    var latestTraining: TrainingProgressSample?
    var holdout: MsplatHoldoutEvaluation?

    var isRefiningAlignment: Bool { mappingAttempt > 1 }
    var isHalted: Bool { outcome == .failed }
}

// kept outside the published LiveRunState value so state = core never triggers COW copies of per-model registration collections
private struct LiveRunTracker: Sendable {
    var registrationsByModel: [Int: [String]] = [:]
    var registeredNamesByModel: [Int: Set<String>] = [:]
    var registeredCountByModel: [Int: Int] = [:]
    var largestModel: Int?
    var pendingSnapshot: SfmMapperSnapshot?
    var needsTelemetrySeed = false

    mutating func reset() {
        registrationsByModel = [:]
        registeredNamesByModel = [:]
        registeredCountByModel = [:]
        largestModel = nil
        pendingSnapshot = nil
        needsTelemetrySeed = false
    }

    var largestRegistrations: [String] {
        guard let largestModel else { return [] }
        return registrationsByModel[largestModel] ?? []
    }

    var largestNameSet: Set<String> {
        guard let largestModel else { return [] }
        return registeredNamesByModel[largestModel] ?? []
    }
}

private enum LiveRunInput: Sendable {
    case runStarted(projectURL: URL?, isResume: Bool)
    case projectIdentified(URL)
    case stageChanged(PipelineStage?)
    case event(PipelineEvent)
    case guardElapsed
    case canonicalLoaded(runID: Int, LiveCanonicalScene?)
    case telemetryLoaded(runID: Int, TrainingTelemetry?)
    case runEnded(LiveRunOutcome)
    case cleared
}

private struct LiveCanonicalScene: Sendable {
    var scene: SparseSceneSnapshot
    var evidence: ViewEvidence?
    var sourceToCanonical: simd_quatf
}

private enum LiveRunEffect: Sendable, Equatable {
    case scheduleGuard(at: Date)
    case loadCanonical(projectURL: URL, runID: Int)
    case loadTelemetry(projectURL: URL, runID: Int)
}

private enum LiveRunReducer {
    static func reduce(
        _ state: inout LiveRunState,
        tracker: inout LiveRunTracker,
        _ input: LiveRunInput,
        now: Date
    ) -> [LiveRunEffect] {
        switch input {
        case .runStarted(let projectURL, let isResume):
            let runID = state.runID &+ 1
            state = LiveRunState()
            tracker.reset()
            state.runID = runID
            state.outcome = .running
            state.projectURL = projectURL
            tracker.needsTelemetrySeed = isResume
            return seedEffects(&state, tracker: &tracker)

        case .projectIdentified(let url):
            guard state.outcome != nil, state.projectURL != url else { return [] }
            state.projectURL = url
            return seedEffects(&state, tracker: &tracker) + canonicalEffects(&state)

        case .stageChanged(let stage):
            guard state.outcome != nil else { return [] }
            state.stage = stage
            return canonicalEffects(&state)

        case .event(let event):
            guard state.outcome == .running else { return [] }
            return reduce(&state, tracker: &tracker, event: event, now: now)

        case .guardElapsed:
            guard let pending = tracker.pendingSnapshot,
                  isGuardElapsed(state, now: now) else { return [] }
            tracker.pendingSnapshot = nil
            present(pending, in: &state)
            return []

        case .canonicalLoaded(let runID, let loaded):
            guard runID == state.runID, state.outcome != nil else { return [] }
            guard let loaded else {
                if case .pending = state.canonicalLoad { state.canonicalLoad = .idle }
                return []
            }
            state.canonicalLoad = .loaded(loaded.scene)
            state.viewEvidence = loaded.evidence
            state.sourceToCanonical = loaded.sourceToCanonical
            tracker.pendingSnapshot = nil
            state.canonicalRevision &+= 1
            return []

        case .telemetryLoaded(let runID, let telemetry):
            guard runID == state.runID, state.outcome != nil,
                  let telemetry, !telemetry.isComplete else { return [] }
            state.training = state.training.seeded(with: telemetry.samples.map {
                LiveTrainingPoint(
                    iteration: $0.iteration,
                    loss: $0.loss,
                    gaussianCount: $0.gaussianCount,
                    elapsedSeconds: $0.elapsedSeconds
                )
            })
            return []

        case .runEnded(let outcome):
            guard state.outcome == .running else { return [] }
            state.outcome = outcome == .running ? .finished : outcome
            tracker.pendingSnapshot = nil
            return outcome == .finished ? canonicalEffects(&state, force: true) : []

        case .cleared:
            guard state.outcome != nil else { return [] }
            let runID = state.runID &+ 1
            state = LiveRunState()
            tracker.reset()
            state.runID = runID
            return []
        }
    }

    private static func reduce(
        _ state: inout LiveRunState,
        tracker: inout LiveRunTracker,
        event: PipelineEvent,
        now: Date
    ) -> [LiveRunEffect] {
        switch event {
        case .sfmMappingAttemptStarted(let attempt, let totalImageCount):
            return beginAttempt(attempt, totalImageCount: totalImageCount, in: &state, tracker: &tracker, now: now)

        case .sfmImageRegistered(let registration):
            var effects: [LiveRunEffect] = []
            if state.mappingAttempt == 0 {
                effects = beginAttempt(
                    registration.attempt,
                    totalImageCount: registration.totalImageCount,
                    in: &state,
                    tracker: &tracker,
                    now: now
                )
            }
            guard registration.attempt == state.mappingAttempt else { return effects }
            let model = registration.modelIndex
            var inserted = false
            if let name = registration.imageName,
               tracker.registeredNamesByModel[model, default: []].insert(name).inserted {
                tracker.registrationsByModel[model, default: []].append(name)
                inserted = true
            }
            tracker.registeredCountByModel[model] = max(
                tracker.registeredCountByModel[model] ?? 0,
                registration.registeredCount
            )
            let largest = tracker.registeredCountByModel.max {
                $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value
            }?.key ?? model
            let largestChanged = tracker.largestModel != largest
            tracker.largestModel = largest
            state.registeredImageCount = tracker.registeredCountByModel[largest] ?? 0
            if (inserted && model == largest) || largestChanged {
                state.registeredNamesRevision &+= 1
            }
            if registration.totalImageCount > 0 {
                state.totalImageCount = registration.totalImageCount
            }
            return effects

        case .sfmSnapshotPublished(let snapshot):
            var effects: [LiveRunEffect] = []
            if state.mappingAttempt == 0 {
                effects = beginAttempt(
                    snapshot.attempt,
                    totalImageCount: snapshot.totalImageCount,
                    in: &state,
                    tracker: &tracker,
                    now: now
                )
            }
            guard snapshot.attempt == state.mappingAttempt,
                  state.canonicalScene == nil,
                  snapshot.sequence > (tracker.pendingSnapshot ?? state.rawSnapshot)?.sequence ?? 0
            else { return effects }
            if isGuardElapsed(state, now: now) {
                tracker.pendingSnapshot = nil
                present(snapshot, in: &state)
            } else {
                tracker.pendingSnapshot = snapshot
            }
            return effects

        case .trainingTelemetry(let sample):
            state.latestTraining = sample
            state.training.append(LiveTrainingPoint(
                iteration: sample.iteration,
                loss: sample.loss,
                gaussianCount: sample.gaussianCount,
                elapsedSeconds: sample.elapsedSeconds
            ))
            return []

        case .trainingHoldoutEvaluated(let evaluation):
            state.holdout = evaluation
            return []

        case .stageStarted, .stageProgress, .stageLog, .stageFinished, .pipelineFailed,
             .trainingPreviewPublished, .trainingPreviewDisabled, .trainingPreviewWithheld:
            return []
        }
    }

    private static func beginAttempt(
        _ attempt: Int,
        totalImageCount: Int,
        in state: inout LiveRunState,
        tracker: inout LiveRunTracker,
        now: Date
    ) -> [LiveRunEffect] {
        guard attempt != state.mappingAttempt else { return [] }
        state.mappingAttempt = attempt
        state.totalImageCount = totalImageCount
        state.attemptStartedAt = now
        state.registeredImageCount = 0
        state.registeredNamesRevision &+= 1
        tracker.registrationsByModel = [:]
        tracker.registeredNamesByModel = [:]
        tracker.registeredCountByModel = [:]
        tracker.largestModel = nil
        tracker.pendingSnapshot = nil
        if state.rawSnapshot != nil {
            state.rawSnapshot = nil
            state.rawSnapshotRevision &+= 1
        }
        return [.scheduleGuard(at: now.addingTimeInterval(LiveRunTuning.fastSolveGuard))]
    }

    private static func present(_ snapshot: SfmMapperSnapshot, in state: inout LiveRunState) {
        state.rawSnapshot = snapshot
        state.rawSnapshotRevision &+= 1
    }

    static func isGuardElapsed(_ state: LiveRunState, now: Date) -> Bool {
        guard let start = state.attemptStartedAt else { return true }
        return now.timeIntervalSince(start) >= LiveRunTuning.fastSolveGuard
    }

    private static func canonicalEffects(
        _ state: inout LiveRunState,
        force: Bool = false
    ) -> [LiveRunEffect] {
        guard case .idle = state.canonicalLoad,
              let projectURL = state.projectURL else { return [] }
        let isPastMapping = switch state.stage {
        case .trainSplat, .exportSplat, .done: true
        default: false
        }
        guard isPastMapping || force else { return [] }
        state.canonicalLoad = .pending
        return [.loadCanonical(projectURL: projectURL, runID: state.runID)]
    }

    private static func seedEffects(_ state: inout LiveRunState, tracker: inout LiveRunTracker) -> [LiveRunEffect] {
        guard tracker.needsTelemetrySeed, let projectURL = state.projectURL else { return [] }
        tracker.needsTelemetrySeed = false
        return [.loadTelemetry(projectURL: projectURL, runID: state.runID)]
    }
}

private struct LiveRunPublishGate: Sendable, Equatable {
    enum Decision: Equatable {
        case publishNow
        case publishAt(Date)
        case deferred
    }

    let interval: TimeInterval
    private(set) var lastPublishedAt: Date?
    private(set) var scheduledAt: Date?

    init(interval: TimeInterval = LiveRunTuning.telemetryPublishInterval) {
        self.interval = interval
    }

    mutating func decide(isThrottled: Bool, now: Date) -> Decision {
        guard isThrottled else {
            published(at: now)
            return .publishNow
        }
        if scheduledAt != nil { return .deferred }
        guard let last = lastPublishedAt, now.timeIntervalSince(last) < interval else {
            published(at: now)
            return .publishNow
        }
        let due = last.addingTimeInterval(interval)
        scheduledAt = due
        return .publishAt(due)
    }

    mutating func published(at date: Date) {
        lastPublishedAt = date
        scheduledAt = nil
    }
}

@MainActor
final class LiveRunStore: ObservableObject {
    @Published private(set) var state = LiveRunState()

    private var core = LiveRunState()
    private var tracker = LiveRunTracker()
    private var telemetryGate = LiveRunPublishGate()
    private var registrationGate = LiveRunPublishGate(interval: LiveRunTuning.registrationPublishInterval)
    private var telemetryFlush: Task<Void, Never>?
    private var registrationFlush: Task<Void, Never>?
    private var guardTask: Task<Void, Never>?
    private var loadTasks: [Task<Void, Never>] = []
    private var observations: Set<AnyCancellable> = []

    static func observing(_ model: AppModel) -> LiveRunStore {
        let store = LiveRunStore()
        store.observe(model)
        return store
    }

    var mappingAttempt: Int { state.mappingAttempt }
    var totalImageCount: Int { state.totalImageCount }
    var registeredImageNames: [String] { tracker.largestRegistrations }
    var registeredNameSet: Set<String> { tracker.largestNameSet }
    var rawSnapshot: SfmMapperSnapshot? { state.rawSnapshot }
    var canonicalScene: SparseSceneSnapshot? { state.canonicalScene }
    var viewEvidence: ViewEvidence? { state.viewEvidence }
    var training: LiveTrainingSeries { state.training }
    var latestTraining: TrainingProgressSample? { state.latestTraining }
    var holdout: MsplatHoldoutEvaluation? { state.holdout }
    var outcome: LiveRunOutcome? { state.outcome }
    var projectURL: URL? { state.projectURL }

    func receive(_ event: PipelineEvent, projectURL: URL?) {
        if let projectURL, core.outcome != nil, core.projectURL != projectURL {
            send(.projectIdentified(projectURL))
        }
        // log and progress lines leave the state alone, so they shouldn't wake every subscriber
        guard Self.isTracked(event) else { return }
        send(.event(event))
    }

    private static func isTracked(_ event: PipelineEvent) -> Bool {
        switch event {
        case .sfmMappingAttemptStarted, .sfmImageRegistered, .sfmSnapshotPublished,
             .trainingTelemetry, .trainingHoldoutEvaluated:
            true
        case .stageStarted, .stageProgress, .stageLog, .stageFinished, .pipelineFailed,
             .trainingPreviewPublished, .trainingPreviewDisabled, .trainingPreviewWithheld:
            false
        }
    }

    private func send(_ input: LiveRunInput) {
        let now = Date()
        let attempt = core.mappingAttempt
        let effects = LiveRunReducer.reduce(&core, tracker: &tracker, input, now: now)
        if case .runStarted = input { cancelWork() }
        if case .cleared = input { cancelWork() }
        perform(effects)
        // a registration that opens an attempt goes out at once so the attempt start isn't held back
        let lane = core.mappingAttempt == attempt ? Self.coalescibleLane(of: input) : nil
        publish(lane: lane, now: now)
    }

    private enum PublishLane {
        case telemetry
        case registration
    }

    private static func coalescibleLane(of input: LiveRunInput) -> PublishLane? {
        switch input {
        case .event(.trainingTelemetry): .telemetry
        case .event(.sfmImageRegistered): .registration
        default: nil
        }
    }

    private func publish(lane: PublishLane?, now: Date) {
        guard let lane else {
            publishNow(at: now)
            return
        }
        let decision = switch lane {
        case .telemetry: telemetryGate.decide(isThrottled: true, now: now)
        case .registration: registrationGate.decide(isThrottled: true, now: now)
        }
        switch decision {
        case .publishNow:
            publishNow(at: now)
        case .deferred:
            break
        case .publishAt(let due):
            let delay = due.timeIntervalSince(now)
            let flush = Task { @MainActor [weak self] in
                if delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled else { return }
                self?.publishNow(at: Date())
            }
            switch lane {
            case .telemetry: telemetryFlush = flush
            case .registration: registrationFlush = flush
            }
        }
    }

    // state = core copies everything, so any publish also flushes whatever either gate was holding
    private func publishNow(at date: Date) {
        telemetryFlush?.cancel()
        telemetryFlush = nil
        registrationFlush?.cancel()
        registrationFlush = nil
        telemetryGate.published(at: date)
        registrationGate.published(at: date)
        state = core
    }

    private func perform(_ effects: [LiveRunEffect]) {
        for effect in effects {
            switch effect {
            case .scheduleGuard(let deadline):
                guardTask?.cancel()
                let delay = deadline.timeIntervalSince(Date())
                guardTask = Task { @MainActor [weak self] in
                    if delay > 0 {
                        try? await Task.sleep(for: .seconds(delay))
                    }
                    guard !Task.isCancelled else { return }
                    self?.send(.guardElapsed)
                }
            case .loadCanonical(let url, let runID):
                loadTasks.append(Task { @MainActor [weak self] in
                    let loaded = await Task.detached(priority: .userInitiated) {
                        Self.loadCanonicalScene(projectURL: url)
                    }.value
                    guard !Task.isCancelled else { return }
                    self?.send(.canonicalLoaded(runID: runID, loaded))
                })
            case .loadTelemetry(let url, let runID):
                loadTasks.append(Task { @MainActor [weak self] in
                    let loaded = await Task.detached(priority: .utility) {
                        TrainingTelemetry.load(projectURL: url)
                    }.value
                    guard !Task.isCancelled else { return }
                    self?.send(.telemetryLoaded(runID: runID, loaded))
                })
            }
        }
        loadTasks.removeAll { $0.isCancelled }
    }

    private nonisolated static func loadCanonicalScene(projectURL: URL) -> LiveCanonicalScene? {
        guard let scene = SparseSceneSnapshot.load(
            projectURL: projectURL,
            maxPointCount: LiveRunTuning.canonicalPointLimit
        ) else { return nil }
        return LiveCanonicalScene(
            scene: scene,
            evidence: ViewEvidence.load(projectURL: projectURL),
            sourceToCanonical: StageProjectData.sourceToCanonical(projectURL: projectURL)
                ?? simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        )
    }

    private func cancelWork() {
        guardTask?.cancel()
        guardTask = nil
        for task in loadTasks { task.cancel() }
        loadTasks = []
    }

    func observe(_ model: AppModel) {
        observations = []
        var wasActive: Bool?
        model.$activeTask
            .map {
                if case .running = $0 { return true }
                return false
            }
            .removeDuplicates()
            .sink { [weak self, weak model] isActive in
                guard let self, let model else { return }
                defer { wasActive = isActive }
                if isActive {
                    guard wasActive != true else { return }
                    send(.runStarted(
                        projectURL: model.runWorkspaceProjectURL,
                        isResume: model.currentRunOrigin == .resume
                    ))
                    if let stage = model.stage {
                        send(.stageChanged(stage))
                    }
                } else if wasActive == true {
                    if model.stopAction != nil {
                        send(.cleared)
                    } else {
                        send(.runEnded(model.lastError == nil ? .finished : .failed))
                    }
                }
            }
            .store(in: &observations)
        model.$runActivity
            .map(\.stage)
            .removeDuplicates()
            .sink { [weak self, weak model] stage in
                guard let self, let model else { return }
                if stage == nil, !model.isRunActive {
                    send(.cleared)
                    return
                }
                if let url = model.runWorkspaceProjectURL {
                    send(.projectIdentified(url))
                }
                send(.stageChanged(stage))
            }
            .store(in: &observations)
        model.$runActivity
            .map {
                if case .failed = $0 { return true }
                return false
            }
            .removeDuplicates()
            .sink { [weak self, weak model] hasFailed in
                guard let self, let model, hasFailed, model.isRunActive,
                      model.stopAction == nil else { return }
                send(.runEnded(.failed))
            }
            .store(in: &observations)
    }
}
