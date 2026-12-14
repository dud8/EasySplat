import Foundation

public struct TrainingTelemetry: Sendable, Equatable, Codable {
    public static let currentSchemaVersion = 1
    public static let maximumSampleCount = 600
    static let maximumBytes = 4 << 20

    public struct Sample: Sendable, Equatable, Codable {
        public let iteration: Int
        public let loss: Double?
        public let gaussianCount: Int
        public let elapsedSeconds: Double
    }

    public let schemaVersion: Int
    public let inputDigest: String
    public let geometryDigest: String
    public let iterationLimit: Int
    public let samples: [Sample]
    public let isComplete: Bool
    public let holdout: MsplatHoldoutEvaluation?

    public static func load(projectURL: URL) -> TrainingTelemetry? {
        let paths = ProjectPaths(root: projectURL)
        guard let data = try? BoundedFileReader.readRegularFile(
                  at: paths.trainingTelemetryURL,
                  maximumBytes: maximumBytes
              ),
              let telemetry = try? JSONDecoder().decode(TrainingTelemetry.self, from: data),
              telemetry.schemaVersion == currentSchemaVersion,
              telemetry.iterationLimit > 0, telemetry.samples.count <= maximumSampleCount,
              telemetry.isComplete || telemetry.holdout == nil else {
            return nil
        }
        var previous = -1
        for sample in telemetry.samples {
            guard sample.iteration > previous, sample.iteration <= telemetry.iterationLimit,
                  sample.gaussianCount >= 0,
                  sample.elapsedSeconds.isFinite, sample.elapsedSeconds >= 0,
                  sample.loss.map(\.isFinite) ?? true else { return nil }
            previous = sample.iteration
        }
        return telemetry
    }
}

final class TrainingTelemetryRecorder: @unchecked Sendable {
    static let persistInterval: TimeInterval = 10

    private struct ActiveState {
        var samples: [TrainingTelemetry.Sample] = []
        var latest: TrainingTelemetry.Sample?
        var stride = 1
        var offered = 0
        var lastPersistedAt: ContinuousClock.Instant?
    }

    private enum Phase {
        case active(ActiveState)
        case finished
    }

    private let lock = NSLock()
    private let paths: ProjectPaths
    private let inputDigest: String
    private let geometryDigest: String
    private let iterationLimit: Int
    private let now: @Sendable () -> ContinuousClock.Instant
    private var phase: Phase

    init(
        paths: ProjectPaths,
        inputDigest: String,
        geometryDigest: String,
        iterationLimit: Int,
        continuing: Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.paths = paths
        self.inputDigest = inputDigest
        self.geometryDigest = geometryDigest
        self.iterationLimit = iterationLimit
        self.now = now
        var state = ActiveState()
        if continuing,
           let existing = TrainingTelemetry.load(projectURL: paths.root),
           existing.inputDigest == inputDigest,
           existing.geometryDigest == geometryDigest,
           existing.iterationLimit == iterationLimit,
           !existing.isComplete {
            state.samples = existing.samples
            while state.samples.count > 0,
                  state.stride * TrainingTelemetry.maximumSampleCount / 2 < state.samples.count {
                state.stride *= 2
            }
        }
        phase = .active(state)
    }

    func record(_ progress: MsplatTrainingProgress) {
        guard progress.elapsedSeconds.isFinite, progress.elapsedSeconds >= 0,
              progress.loss.map(\.isFinite) ?? true else { return }
        let sample = TrainingTelemetry.Sample(
            iteration: progress.iteration,
            loss: progress.loss,
            gaussianCount: progress.gaussianCount,
            elapsedSeconds: progress.elapsedSeconds
        )
        let snapshot: TrainingTelemetry? = lock.withLock {
            guard case .active(var state) = phase else { return nil }
            if let last = state.samples.last, last.iteration >= sample.iteration {
                state.samples.removeAll { $0.iteration >= sample.iteration }
            }
            if state.offered % state.stride == 0 {
                state.samples.append(sample)
                if state.samples.count > TrainingTelemetry.maximumSampleCount {
                    state.samples = state.samples.enumerated().compactMap { $0.offset % 2 == 0 ? $0.element : nil }
                    state.stride *= 2
                }
            }
            state.offered += 1
            state.latest = sample
            let current = now()
            let shouldPersist = state.lastPersistedAt
                .map { $0.duration(to: current) >= .seconds(Self.persistInterval) } ?? true
            if shouldPersist {
                state.lastPersistedAt = current
            }
            phase = .active(state)
            guard shouldPersist else { return nil }
            return makeTelemetry(from: state, isComplete: false, holdout: nil)
        }
        if let snapshot { write(snapshot) }
    }

    func finish(holdout: MsplatHoldoutEvaluation?) {
        let snapshot: TrainingTelemetry? = lock.withLock {
            guard case .active(let state) = phase else { return nil }
            phase = .finished
            return makeTelemetry(from: state, isComplete: true, holdout: holdout)
        }
        if let snapshot { write(snapshot) }
    }

    func flush() {
        let snapshot: TrainingTelemetry? = lock.withLock {
            guard case .active(let state) = phase else { return nil }
            return makeTelemetry(from: state, isComplete: false, holdout: nil)
        }
        if let snapshot { write(snapshot) }
    }

    private func makeTelemetry(
        from state: ActiveState,
        isComplete: Bool,
        holdout: MsplatHoldoutEvaluation?
    ) -> TrainingTelemetry {
        var series = state.samples
        if let latest = state.latest, series.last?.iteration != latest.iteration {
            if series.count == TrainingTelemetry.maximumSampleCount { series.removeLast() }
            series.append(latest)
        }
        return TrainingTelemetry(
            schemaVersion: TrainingTelemetry.currentSchemaVersion,
            inputDigest: inputDigest,
            geometryDigest: geometryDigest,
            iterationLimit: iterationLimit,
            samples: series,
            isComplete: isComplete,
            holdout: holdout
        )
    }

    private func write(_ telemetry: TrainingTelemetry) {
        do {
            let url = try paths.validateReservedProjectPath(
                paths.trainingTelemetryURL,
                relativePath: ProjectPaths.trainingTelemetryRelativePath
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(telemetry).write(to: url, options: [.atomic])
        } catch {
            return
        }
    }
}
