import EasySplatCore
import Foundation

enum RunDurationPredictor {
    static let minimumSamples = 3

    struct Prediction: Equatable {
        var seconds: TimeInterval
        var minimumSeconds: TimeInterval
        var maximumSeconds: TimeInterval
        var sampleCount: Int
    }

    static func predict(
        options: RequestedRunOptions,
        input: InputSpec,
        from projects: [ProjectSummary],
        excluding excludingURL: URL? = nil
    ) -> Prediction? {
        let inputShape = InputShape(input)
        let durations = projects
            .filter { $0.status == .ready && $0.url != excludingURL && $0.requestedRunOptions == options }
            .filter { $0.input.map(InputShape.init) == inputShape }
            .compactMap { $0.createToViewerReadySeconds ?? $0.stageTimings.totalDurationSeconds }
            .filter { $0 > 0 && $0 < Double(Int.max) }
        guard durations.count >= minimumSamples else { return nil }
        return Prediction(
            seconds: median(of: durations),
            minimumSeconds: durations.min() ?? 0,
            maximumSeconds: durations.max() ?? 0,
            sampleCount: durations.count
        )
    }

    private enum InputShape: Equatable {
        case videos(ClipCount)
        case photos
        case mixed(ClipCount)
        case dataset(DatasetKind)

        init(_ input: InputSpec) {
            switch input {
            case .video(let files): self = .videos(ClipCount(files.count))
            case .photos: self = .photos
            case .mixed(let videos, _): self = .mixed(ClipCount(videos.count))
            case .dataset(let kind, _): self = .dataset(kind)
            }
        }
    }

    private enum ClipCount: Equatable {
        case one, few, many

        init(_ count: Int) {
            if count <= 1 { self = .one }
            else if count <= 3 { self = .few }
            else { self = .many }
        }
    }

    private static func median(of values: [TimeInterval]) -> TimeInterval {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}
