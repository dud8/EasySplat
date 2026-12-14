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
              telemetry.iterationLimit > 0, telemetry.samples.count <= maximumSampleCount else {
            return nil
        }
        var previous = -1
        for sample in telemetry.samples {
            guard sample.iteration > previous, sample.iteration <= telemetry.iterationLimit,
                  sample.gaussianCount >= 0, sample.elapsedSeconds >= 0 else { return nil }
            previous = sample.iteration
        }
        return telemetry
    }
}

final class TrainingTelemetryRecorder: @unchecked Sendable {
    static let persistInterval: TimeInterval = 10

    private let lock = NSLock()
    private let paths: ProjectPaths
    private let inputDigest: String
    private let geometryDigest: String
    private let iterationLimit: Int
    private let now: @Sendable () -> Date
    private var samples: [TrainingTelemetry.Sample] = []
    private var latest: TrainingTelemetry.Sample?
    private var stride = 1
    private var offered = 0
    private var lastPersistedAt: Date?

    init(
        paths: ProjectPaths,
        inputDigest: String,
        geometryDigest: String,
        iterationLimit: Int,
        continuing: Bool,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.inputDigest = inputDigest
        self.geometryDigest = geometryDigest
        self.iterationLimit = iterationLimit
        self.now = now
        if continuing,
           let existing = TrainingTelemetry.load(projectURL: paths.root),
           existing.inputDigest == inputDigest,
           existing.geometryDigest == geometryDigest,
           existing.iterationLimit == iterationLimit,
           !existing.isComplete {
            samples = existing.samples
            while samples.count > 0, stride * TrainingTelemetry.maximumSampleCount / 2 < samples.count {
                stride *= 2
            }
        }
    }

    func record(_ progress: MsplatTrainingProgress) {
        let sample = TrainingTelemetry.Sample(
            iteration: progress.iteration,
            loss: progress.loss,
            gaussianCount: progress.gaussianCount,
            elapsedSeconds: progress.elapsedSeconds
        )
        let snapshot: TrainingTelemetry? = lock.withLock {
            if let last = samples.last, last.iteration >= sample.iteration {
                samples.removeAll { $0.iteration >= sample.iteration }
            }
            if offered % stride == 0 {
                samples.append(sample)
                if samples.count > TrainingTelemetry.maximumSampleCount {
                    samples = samples.enumerated().compactMap { $0.offset % 2 == 0 ? $0.element : nil }
                    stride *= 2
                }
            }
            offered += 1
            latest = sample
            let current = now()
            guard lastPersistedAt.map({ current.timeIntervalSince($0) >= Self.persistInterval }) ?? true else {
                return nil
            }
            lastPersistedAt = current
            return makeTelemetry(isComplete: false, holdout: nil)
        }
        if let snapshot { write(snapshot) }
    }

    func finish(holdout: MsplatHoldoutEvaluation?) {
        write(lock.withLock { makeTelemetry(isComplete: true, holdout: holdout) })
    }

    func flush() {
        write(lock.withLock { makeTelemetry(isComplete: false, holdout: nil) })
    }

    private func makeTelemetry(
        isComplete: Bool,
        holdout: MsplatHoldoutEvaluation?
    ) -> TrainingTelemetry {
        var series = samples
        if let latest, series.last?.iteration != latest.iteration {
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
