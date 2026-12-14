import Foundation

struct TrainingTimeEstimate: Equatable {
    struct Sample: Equatable {
        var time: TimeInterval
        var iteration: Int
        var splatCount: Int
    }

    static let window: TimeInterval = 45
    static let minimumSpan: TimeInterval = 20
    static let minimumSamples = 4
    static let smoothing = 0.5
    static let deadBandSeconds: TimeInterval = 8
    static let deadBandFraction = 0.04
    static let stepChangeFraction = 0.15

    private(set) var samples: [Sample] = []
    private(set) var iterationLimit = 0
    private(set) var finish: TimeInterval?

    mutating func reset() {
        self = TrainingTimeEstimate()
    }

    mutating func record(time: TimeInterval, iteration: Int, iterationLimit: Int, splatCount: Int) {
        guard iterationLimit > 0, time.isFinite else { return }
        if let last = samples.last,
           iteration < last.iteration || iterationLimit != self.iterationLimit ||
           time < last.time || time - last.time > Self.window {
            reset()
        }
        self.iterationLimit = iterationLimit
        if let last = samples.last, iteration == last.iteration { return }
        samples.append(Sample(time: time, iteration: iteration, splatCount: max(splatCount, 1)))
        samples.removeAll { time - $0.time > Self.window }
        guard let projected = Self.projectedFinish(samples: samples, iterationLimit: iterationLimit) else {
            return
        }
        let previous = samples.dropLast().last?.splatCount
        let isStepChange = previous.map {
            abs(Double(samples[samples.count - 1].splatCount - $0)) / Double($0) > Self.stepChangeFraction
        } ?? false
        guard let current = finish, !isStepChange else {
            finish = projected
            return
        }
        let remaining = max(current - time, 0)
        let deadBand = max(Self.deadBandSeconds, remaining * Self.deadBandFraction)
        if abs(projected - current) > deadBand {
            finish = current + Self.smoothing * (projected - current)
        }
    }

    func remaining(at time: TimeInterval) -> TimeInterval? {
        guard let finish, let last = samples.last, last.iteration < iterationLimit,
              (0...Self.window).contains(time - last.time) else { return nil }
        return max(finish - time, 0)
    }

    static func projectedFinish(samples: [Sample], iterationLimit: Int) -> TimeInterval? {
        guard samples.count >= minimumSamples,
              let first = samples.first, let last = samples.last,
              last.time - first.time >= minimumSpan,
              last.iteration < iterationLimit else { return nil }
        var work = 0.0
        for (previous, sample) in zip(samples, samples.dropFirst()) {
            work += Double(sample.iteration - previous.iteration) * Double(sample.splatCount)
        }
        guard work > 0 else { return nil }
        let secondsPerSplatStep = (last.time - first.time) / work
        let left = Double(iterationLimit - last.iteration) * Double(last.splatCount) * secondsPerSplatStep
        guard left.isFinite, left >= 0 else { return nil }
        return last.time + left
    }

    private(set) var shownMinutes: Int?

    mutating func text(at time: TimeInterval, canStopEarly: Bool) -> String? {
        guard let remaining = remaining(at: time), remaining.isFinite else {
            shownMinutes = nil
            return nil
        }
        let minutes = remaining / 60
        var shown = remaining < 60 ? 0 : Self.rounded(minutes: minutes)
        if let previous = shownMinutes, shown > previous, minutes < Double(previous + Self.step(previous)) {
            shown = previous
        }
        shownMinutes = shown
        return Self.text(minutes: shown, canStopEarly: canStopEarly)
    }

    static func text(remaining: TimeInterval?, canStopEarly: Bool) -> String? {
        guard let remaining, remaining.isFinite, remaining >= 0 else { return nil }
        return text(minutes: remaining < 60 ? 0 : rounded(minutes: remaining / 60), canStopEarly: canStopEarly)
    }

    static func rounded(minutes: Double) -> Int {
        switch minutes {
        case ..<10: max(1, Int(minutes.rounded()))
        case ..<60: Int((minutes / 5).rounded()) * 5
        default: Int((minutes / 10).rounded()) * 10
        }
    }

    private static func step(_ minutes: Int) -> Int {
        minutes < 10 ? 1 : minutes < 60 ? 5 : 10
    }

    private static func text(minutes: Int, canStopEarly: Bool) -> String {
        if minutes == 0 { return "Less than a minute left" }
        let lead = canStopEarly ? "Up to" : "About"
        return "\(lead) \(RunStatus.spoken(minutes: minutes)) left"
    }
}
