import Foundation
import simd
import SplatIO

public struct SplatBoundsSample: Equatable, Sendable {
    public let position: SIMD3<Float>
    public let logScale: SIMD3<Float>
    public let opacityLogit: Float

    public init(
        position: SIMD3<Float>,
        logScale: SIMD3<Float>,
        opacityLogit: Float
    ) {
        self.position = position
        self.logScale = logScale
        self.opacityLogit = opacityLogit
    }
}

public struct ViewerSceneBounds: Equatable, Sendable {
    public let center: SIMD3<Float>
    public let radius: Float

    public init(center: SIMD3<Float>, radius: Float) {
        self.center = center
        self.radius = radius
    }
}

public enum RobustSplatBounds {
    public static let maximumFallbackSampleCount = 100_000

    public static func sampleIndex(
        slot: Int,
        pointCount: Int,
        limit: Int = maximumFallbackSampleCount
    ) -> Int? {
        guard pointCount > 0, limit > 0 else { return nil }
        let sampleCount = min(pointCount, limit)
        guard slot >= 0, slot < sampleCount else { return nil }
        guard sampleCount > 1 else { return 0 }

        let numerator = UInt64(slot) * UInt64(pointCount - 1)
        let denominator = UInt64(sampleCount - 1)
        return Int((numerator + denominator / 2) / denominator)
    }

    public static func compute(samples: [SplatBoundsSample]) -> ViewerSceneBounds? {
        guard let bounds = computeTrainingBounds(samples: samples) else { return nil }
        let center = SIMD3<Float>(
            Float(bounds.center.x),
            Float(bounds.center.y),
            Float(bounds.center.z)
        )
        let radius = Float(bounds.radius)
        guard center.x.isFinite,
              center.y.isFinite,
              center.z.isFinite,
              radius.isFinite,
              radius > 0 else {
            return nil
        }
        return ViewerSceneBounds(center: center, radius: radius)
    }

    public static func computeTrainingBounds(
        samples: [SplatBoundsSample]
    ) -> SplatSceneBounds? {
        computeTrainingBounds(preparedSamples: samples.compactMap(prepare))
    }

    fileprivate static func computeTrainingBounds(
        preparedSamples: [PreparedSample]
    ) -> SplatSceneBounds? {
        guard !preparedSamples.isEmpty else { return nil }

        let visibleCount = preparedSamples.count(where: \.isVisible)
        let minimumVisibleCount = min(
            preparedSamples.count,
            max(8, (preparedSamples.count + 999) / 1_000)
        )
        let useVisibleSamples = visibleCount >= minimumVisibleCount
        let selectedCount = useVisibleSamples ? visibleCount : preparedSamples.count

        var values = [Double]()
        values.reserveCapacity(selectedCount)
        var center = SIMD3<Double>(repeating: 0)
        for axis in 0..<3 {
            values.removeAll(keepingCapacity: true)
            for sample in preparedSamples where !useVisibleSamples || sample.isVisible {
                values.append(Double(sample.position[axis]))
            }
            guard values.count == selectedCount,
                  let coordinateMedian = medianInPlace(&values) else {
                return nil
            }
            center[axis] = coordinateMedian
        }
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite else { return nil }

        values.removeAll(keepingCapacity: true)
        for sample in preparedSamples where !useVisibleSamples || sample.isVisible {
            let position = SIMD3<Double>(
                Double(sample.position.x),
                Double(sample.position.y),
                Double(sample.position.z)
            )
            let delta = position - center
            let distance = hypot(hypot(delta.x, delta.y), delta.z)
            let extent = distance + 3 * sample.largestPhysicalScale
            if extent.isFinite && extent > 0 {
                values.append(extent)
            }
        }
        guard !values.isEmpty else { return nil }
        let rank = max(1, (995 * values.count + 999) / 1_000)
        let radius = selectKthInPlace(&values, index: min(rank, values.count) - 1)
        guard radius.isFinite, radius > 0 else { return nil }
        return SplatSceneBounds(
            center: ScenePoint3D(x: center.x, y: center.y, z: center.z),
            radius: radius
        )
    }

    fileprivate struct PreparedSample {
        let position: SIMD3<Float>
        let largestPhysicalScale: Double
        let isVisible: Bool
    }

    fileprivate static func prepare(_ sample: SplatBoundsSample) -> PreparedSample? {
        guard sample.position.x.isFinite,
              sample.position.y.isFinite,
              sample.position.z.isFinite,
              sample.logScale.x.isFinite,
              sample.logScale.y.isFinite,
              sample.logScale.z.isFinite,
              sample.opacityLogit.isFinite else {
            return nil
        }

        let physicalScale = SIMD3<Double>(
            exp(Double(sample.logScale.x)),
            exp(Double(sample.logScale.y)),
            exp(Double(sample.logScale.z))
        )
        guard physicalScale.x.isFinite,
              physicalScale.y.isFinite,
              physicalScale.z.isFinite,
              physicalScale.x > 0,
              physicalScale.y > 0,
              physicalScale.z > 0,
              physicalScale.x <= Double(Float.greatestFiniteMagnitude),
              physicalScale.y <= Double(Float.greatestFiniteMagnitude),
              physicalScale.z <= Double(Float.greatestFiniteMagnitude) else {
            return nil
        }
        let alpha = sigmoid(Double(sample.opacityLogit))
        guard alpha.isFinite else { return nil }
        return PreparedSample(
            position: sample.position,
            largestPhysicalScale: max(
                physicalScale.x,
                physicalScale.y,
                physicalScale.z
            ),
            isVisible: alpha >= 0.01
        )
    }

    private static func medianInPlace(_ values: inout [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let middle = values.count / 2
        let upper = selectKthInPlace(&values, index: middle)
        if values.count.isMultiple(of: 2) {
            let lower = values[0..<middle].max() ?? upper
            return lower + (upper - lower) * 0.5
        }
        return upper
    }

    private static func selectKthInPlace(_ values: inout [Double], index target: Int) -> Double {
        precondition(target >= 0 && target < values.count)
        var low = 0
        var high = values.count - 1
        while low < high {
            let mid = low + ((high - low) >> 1)
            if values[mid] < values[low] { values.swapAt(low, mid) }
            if values[high] < values[low] { values.swapAt(low, high) }
            if values[high] < values[mid] { values.swapAt(mid, high) }
            let pivot = values[mid]

            var lt = low
            var i = low
            var gt = high
            while i <= gt {
                let value = values[i]
                if value < pivot {
                    values.swapAt(lt, i)
                    lt += 1
                    i += 1
                } else if value > pivot {
                    values.swapAt(i, gt)
                    gt -= 1
                } else {
                    i += 1
                }
            }
            if target < lt {
                high = lt - 1
            } else if target > gt {
                low = gt + 1
            } else {
                return pivot
            }
        }
        return values[low]
    }

    private static func sigmoid(_ value: Double) -> Double {
        if value >= 0 {
            return 1 / (1 + exp(-value))
        }
        let exponential = exp(value)
        return exponential / (1 + exponential)
    }
}

public enum SplatSceneBoundsCalculator {
    struct Measurement {
        let bounds: SplatSceneBounds
        let pointCount: Int
    }

    static func matches(_ lhs: SplatSceneBounds, _ rhs: SplatSceneBounds) -> Bool {
        approximatelyEqual(lhs.center.x, rhs.center.x)
            && approximatelyEqual(lhs.center.y, rhs.center.y)
            && approximatelyEqual(lhs.center.z, rhs.center.z)
            && approximatelyEqual(lhs.radius, rhs.radius)
    }

    public static func compute(
        at url: URL,
        format: SplatSceneFormat = .ply,
        maximumSampleCount: Int? = nil,
        maximumDecodingWorkingSetBytes: Int? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> SplatSceneBounds? {
        try compute(
            using: SplatSceneReaderFactory.reader(
                for: url,
                format: format,
                maximumDecodingWorkingSetBytes: maximumDecodingWorkingSetBytes ?? 0
            ),
            maximumSampleCount: maximumSampleCount,
            maximumDecodingWorkingSetBytes: maximumDecodingWorkingSetBytes,
            shouldCancel: shouldCancel
        )
    }

    static func compute(
        using reader: SplatSceneReader,
        maximumSampleCount: Int? = nil,
        maximumDecodingWorkingSetBytes: Int? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> SplatSceneBounds? {
        try measure(
            using: reader,
            maximumSampleCount: maximumSampleCount,
            maximumDecodingWorkingSetBytes: maximumDecodingWorkingSetBytes,
            shouldCancel: shouldCancel
        )?.bounds
    }

    static func measure(
        using reader: SplatSceneReader,
        maximumSampleCount: Int? = nil,
        maximumDecodingWorkingSetBytes: Int? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> Measurement? {
        let collector = BoundsCollector(
            maximumSampleCount: maximumSampleCount,
            maximumDecodingWorkingSetBytes: maximumDecodingWorkingSetBytes
        )
        reader.read(to: collector, shouldCancel: shouldCancel)
        if let error = collector.error { throw error }
        guard let bounds = RobustSplatBounds.computeTrainingBounds(
            preparedSamples: collector.samples
        ) else {
            return nil
        }
        return Measurement(bounds: bounds, pointCount: collector.pointCount)
    }

    private static func approximatelyEqual(_ lhs: Double, _ rhs: Double) -> Bool {
        guard lhs.isFinite, rhs.isFinite else { return false }
        return abs(lhs - rhs) <= max(1e-9, max(abs(lhs), abs(rhs)) * 1e-9)
    }

    private final class BoundsCollector: NSObject, SplatSceneReaderDelegate {
        fileprivate var samples: [RobustSplatBounds.PreparedSample] = []
        fileprivate var error: Error?
        private let maximumSampleCount: Int?
        private let maximumDecodingWorkingSetBytes: Int?
        fileprivate var pointCount = 0
        private var pointIndex = 0
        private var sampleSlot = 0
        private var nextSampleIndex: Int?

        init(maximumSampleCount: Int?, maximumDecodingWorkingSetBytes: Int?) {
            self.maximumSampleCount = maximumSampleCount
            self.maximumDecodingWorkingSetBytes = maximumDecodingWorkingSetBytes
        }

        func didStartReading(withPointCount pointCount: UInt32, additionalWorkingSetBytes: Int) -> Bool {
            let sampleCount = min(Int(pointCount), max(0, maximumSampleCount ?? Int(pointCount)))
            let samples = sampleCount.multipliedReportingOverflow(
                by: MemoryLayout<RobustSplatBounds.PreparedSample>.stride + MemoryLayout<Double>.stride
            )
            let total = additionalWorkingSetBytes.addingReportingOverflow(samples.partialValue)
            guard additionalWorkingSetBytes >= 0, !samples.overflow, !total.overflow,
                  maximumDecodingWorkingSetBytes.map({ total.partialValue <= $0 }) ?? true else {
                error = SplatSceneBoundsCalculatorError.memoryBudgetExceeded
                return false
            }
            didStartReading(withPointCount: pointCount)
            return true
        }

        func didStartReading(withPointCount pointCount: UInt32) {
            self.pointCount = Int(pointCount)
            let limit = maximumSampleCount ?? self.pointCount
            samples.reserveCapacity(min(self.pointCount, max(0, limit)))
            nextSampleIndex = RobustSplatBounds.sampleIndex(
                slot: sampleSlot,
                pointCount: self.pointCount,
                limit: limit
            )
        }

        func didRead(points: [SplatScenePoint]) {
            for point in points {
                if pointIndex == nextSampleIndex {
                    if let sample = RobustSplatBounds.prepare(
                        SplatBoundsSample(
                            position: point.position,
                            logScale: point.scale,
                            opacityLogit: point.opacity
                        )
                    ) {
                        samples.append(sample)
                    }
                    sampleSlot += 1
                    nextSampleIndex = RobustSplatBounds.sampleIndex(
                        slot: sampleSlot,
                        pointCount: pointCount,
                        limit: maximumSampleCount ?? pointCount
                    )
                }
                pointIndex += 1
            }
        }

        func didFinishReading() {}

        func didFailReading(withError error: Error?) {
            if self.error == nil {
                self.error = error ?? SplatSceneBoundsCalculatorError.readerFailed
            }
        }
    }
}

public enum SplatSceneBoundsCalculatorError: LocalizedError {
    case readerFailed
    case memoryBudgetExceeded

    public var errorDescription: String? {
        switch self {
        case .readerFailed:
            "The splat could not be read."
        case .memoryBudgetExceeded:
            "There is not enough memory to open this splat."
        }
    }
}
