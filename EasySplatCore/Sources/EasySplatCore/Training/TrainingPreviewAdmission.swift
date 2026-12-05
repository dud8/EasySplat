import Foundation

public enum TrainingPreviewRefusal: String, Codable, Sendable, Equatable {
    case constrainedMemory = "constrained_memory"
    case insufficientSurplus = "insufficient_surplus"
    case memoryPressure = "memory_pressure"
    case invalidObservation = "invalid_observation"
}

public enum TrainingPreviewPermit: Sendable, Equatable {
    case granted
    case refused(TrainingPreviewRefusal)

    public var isGranted: Bool {
        if case .granted = self { return true }
        return false
    }

    public var refusal: TrainingPreviewRefusal? {
        if case .refused(let refusal) = self { return refusal }
        return nil
    }
}

public enum TrainingPreviewAdmissionPolicy {
    private static let mebibyte: Int64 = 1_048_576

    public static let previewReserveBytes: Int64 = 384 * mebibyte

    public static let warningHeadroomBytes: Int64 = 2 * 1_073_741_824

    private static let constrainedMemoryBoundary: UInt64 = 33 * 1_073_741_824 / 2

    public static func evaluate(
        admission: TrainingResourceAdmission,
        admittedTrainerBytes: Int64,
        physicalMemoryBytes: UInt64,
        memoryPressure: MemoryPressureState
    ) -> TrainingPreviewPermit {
        guard TrainingMemoryBudget.isValid(admission),
              admittedTrainerBytes > 0,
              admission.allowedTrainerBytes <= UInt64(Int64.max) else {
            return .refused(.invalidObservation)
        }
        guard physicalMemoryBytes > constrainedMemoryBoundary else {
            return .refused(.constrainedMemory)
        }
        switch memoryPressure {
        case .normal:
            break
        case .warning:
            let available = Int64(clamping: admission.observation.availableHostMemoryBytes)
            guard available - admittedTrainerBytes >= previewReserveBytes + warningHeadroomBytes else {
                return .refused(.memoryPressure)
            }
        case .critical, .unknown:
            return .refused(.memoryPressure)
        }
        let surplus = Int64(admission.allowedTrainerBytes) - admittedTrainerBytes
        guard surplus >= previewReserveBytes
            || headroomFundsPreview(
                hostHeadroomBytes: admission.hostHeadroomBytes,
                metalHeadroomBytes: admission.metalHeadroomBytes
            ) else {
            return .refused(.insufficientSurplus)
        }
        return .granted
    }

    public static let hostFloorAfterPreviewBytes: Int64 = 2 * 1_073_741_824
    public static let metalFloorAfterPreviewBytes: Int64 = 512 * mebibyte

    public static func headroomFundsPreview(hostHeadroomBytes: UInt64, metalHeadroomBytes: UInt64?) -> Bool {
        guard Int64(clamping: hostHeadroomBytes) - previewReserveBytes >= hostFloorAfterPreviewBytes else {
            return false
        }
        guard let metalHeadroomBytes else { return true }
        return Int64(clamping: metalHeadroomBytes) - previewReserveBytes >= metalFloorAfterPreviewBytes
    }

    public static func permitsResidentPreview(
        memoryPressure: MemoryPressureState,
        availableHostMemoryBytes: UInt64?
    ) -> Bool {
        switch memoryPressure {
        case .normal:
            return true
        case .warning:
            guard let availableHostMemoryBytes else { return false }
            return Int64(clamping: availableHostMemoryBytes) >= previewReserveBytes + warningHeadroomBytes
        case .critical, .unknown:
            return false
        }
    }
}
