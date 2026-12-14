import Foundation

public enum RasterRecoveryState: Sendable, Equatable {
    public static let minimumRecoveredPeakExactIntersectionCapacity: Int64 = 2_048

    case none
    case recovered(
        fallbackCount: Int,
        exactFallbackElapsedSeconds: Double,
        exactBufferGrowthCount: Int,
        exactBufferBytesAdded: Int64,
        replayElapsedSeconds: Double,
        peakExactIntersectionCapacity: Int64
    )

    public init?(
        fallbackCount: Int,
        exactFallbackElapsedSeconds: Double,
        exactBufferGrowthCount: Int,
        exactBufferBytesAdded: Int64,
        replayElapsedSeconds: Double,
        peakExactIntersectionCapacity: Int64
    ) {
        guard fallbackCount >= 0,
              exactFallbackElapsedSeconds.isFinite,
              exactFallbackElapsedSeconds >= 0,
              exactBufferGrowthCount >= 0,
              exactBufferGrowthCount <= fallbackCount,
              exactBufferBytesAdded >= 0,
              replayElapsedSeconds.isFinite,
              replayElapsedSeconds >= 0,
              peakExactIntersectionCapacity >= 0,
              peakExactIntersectionCapacity <= Int64(UInt32.max) else {
            return nil
        }
        if fallbackCount == 0,
           exactFallbackElapsedSeconds == 0,
           exactBufferGrowthCount == 0,
           exactBufferBytesAdded == 0,
           replayElapsedSeconds == 0,
           peakExactIntersectionCapacity == 0 {
            self = .none
            return
        }
        guard fallbackCount > 0,
              fallbackCount <= Int(UInt32.max),
              exactFallbackElapsedSeconds > 0,
              exactBufferGrowthCount > 0,
              exactBufferBytesAdded > 0,
              replayElapsedSeconds > 0,
              peakExactIntersectionCapacity > Self.minimumRecoveredPeakExactIntersectionCapacity else {
            return nil
        }
        self = .recovered(
            fallbackCount: fallbackCount,
            exactFallbackElapsedSeconds: exactFallbackElapsedSeconds,
            exactBufferGrowthCount: exactBufferGrowthCount,
            exactBufferBytesAdded: exactBufferBytesAdded,
            replayElapsedSeconds: replayElapsedSeconds,
            peakExactIntersectionCapacity: peakExactIntersectionCapacity
        )
    }

    public init?(
        fallbackCount: Int,
        exactFallbackElapsedSeconds: Double,
        exactBufferGrowthCount: Int,
        exactBufferBytesAdded: Int64,
        replayElapsedSeconds: Double,
        peakExactIntersectionCapacity: Int64,
        throughIteration iteration: Int,
        memoryBudgetBytes: Int64
    ) {
        guard let state = Self(
            fallbackCount: fallbackCount,
            exactFallbackElapsedSeconds: exactFallbackElapsedSeconds,
            exactBufferGrowthCount: exactBufferGrowthCount,
            exactBufferBytesAdded: exactBufferBytesAdded,
            replayElapsedSeconds: replayElapsedSeconds,
            peakExactIntersectionCapacity: peakExactIntersectionCapacity
        ),
              state.isValid(throughIteration: iteration),
              state.fitsMemoryBudget(memoryBudgetBytes) else {
            return nil
        }
        self = state
    }

    public var fallbackCount: Int {
        switch self {
        case .none: 0
        case .recovered(let fallbackCount, _, _, _, _, _): fallbackCount
        }
    }

    public var exactFallbackElapsedSeconds: Double {
        switch self {
        case .none: 0
        case .recovered(_, let exactFallbackElapsedSeconds, _, _, _, _): exactFallbackElapsedSeconds
        }
    }

    public var exactBufferGrowthCount: Int {
        switch self {
        case .none: 0
        case .recovered(_, _, let exactBufferGrowthCount, _, _, _): exactBufferGrowthCount
        }
    }

    public var exactBufferBytesAdded: Int64 {
        switch self {
        case .none: 0
        case .recovered(_, _, _, let exactBufferBytesAdded, _, _): exactBufferBytesAdded
        }
    }

    public var replayElapsedSeconds: Double {
        switch self {
        case .none: 0
        case .recovered(_, _, _, _, let replayElapsedSeconds, _): replayElapsedSeconds
        }
    }

    public var peakExactIntersectionCapacity: Int64 {
        switch self {
        case .none: 0
        case .recovered(_, _, _, _, _, let peakExactIntersectionCapacity): peakExactIntersectionCapacity
        }
    }

    public func isValid(throughIteration iteration: Int) -> Bool {
        guard iteration >= 0,
              Self(
                  fallbackCount: fallbackCount,
                  exactFallbackElapsedSeconds: exactFallbackElapsedSeconds,
                  exactBufferGrowthCount: exactBufferGrowthCount,
                  exactBufferBytesAdded: exactBufferBytesAdded,
                  replayElapsedSeconds: replayElapsedSeconds,
                  peakExactIntersectionCapacity: peakExactIntersectionCapacity
              ) != nil else {
            return false
        }
        return fallbackCount <= min(iteration, Int(UInt32.max))
    }

    public func fitsMemoryBudget(_ memoryBudgetBytes: Int64) -> Bool {
        guard memoryBudgetBytes > 0,
              exactBufferBytesAdded >= 0,
              exactBufferGrowthCount >= 0 else {
            return false
        }
        return exactBufferBytesAdded == 0
            || 1 + ((exactBufferBytesAdded - 1) / memoryBudgetBytes) <= Int64(exactBufferGrowthCount)
    }

    public func fitsElapsedSeconds(_ elapsedSeconds: Double) -> Bool {
        elapsedSeconds.isFinite
            && elapsedSeconds >= 0
            && exactFallbackElapsedSeconds <= elapsedSeconds
            && replayElapsedSeconds <= elapsedSeconds
    }

    public func isAtLeast(_ prior: Self) -> Bool {
        fallbackCount >= prior.fallbackCount
            && exactFallbackElapsedSeconds >= prior.exactFallbackElapsedSeconds
            && exactBufferGrowthCount >= prior.exactBufferGrowthCount
            && exactBufferBytesAdded >= prior.exactBufferBytesAdded
            && replayElapsedSeconds >= prior.replayElapsedSeconds
            && peakExactIntersectionCapacity >= prior.peakExactIntersectionCapacity
    }
}
