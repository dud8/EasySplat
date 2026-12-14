import Foundation

package enum PipelineMetadataWriteOperation: String, Sendable, Hashable, CaseIterable {
    case runStart
    case checkpoint
    case stageCompletion
    case developmentStop
    case skipTrainingCompletion
    case terminalFailure
    case finalCompletion
}

package struct PipelinePresentedProcessingFailure: Sendable, Equatable {
    package let userMessage: String
    package let technicalMessage: String

    package init(userMessage: String, technicalMessage: String) {
        self.userMessage = userMessage
        self.technicalMessage = technicalMessage
    }
}

package struct PipelineMetadataPersistenceFailure: Error, LocalizedError, Sendable, Equatable {
    package enum FailurePersistenceState: Sendable, Equatable {
        case unpersisted(original: PipelinePresentedProcessingFailure?)
        case persisted(original: PipelinePresentedProcessingFailure?)
    }

    package static let maximumSummaryBytes = 512

    package let operation: PipelineMetadataWriteOperation
    package let stage: PipelineStage
    package let persistenceErrorSummary: String
    package let failurePersistence: FailurePersistenceState

    package var originalProcessingFailure: PipelinePresentedProcessingFailure? {
        switch failurePersistence {
        case .unpersisted(let failure), .persisted(let failure): failure
        }
    }

    package var terminalFailureWasPersisted: Bool {
        if case .persisted = failurePersistence { return true }
        return false
    }

    package init(
        operation: PipelineMetadataWriteOperation,
        stage: PipelineStage,
        persistenceError: Error,
        originalProcessingFailure: PipelinePresentedProcessingFailure? = nil
    ) {
        self.operation = operation
        self.stage = stage
        self.persistenceErrorSummary = Self.boundedSummary(for: persistenceError)
        self.failurePersistence = .unpersisted(original: originalProcessingFailure)
    }

    private init(
        operation: PipelineMetadataWriteOperation,
        stage: PipelineStage,
        persistenceErrorSummary: String,
        failurePersistence: FailurePersistenceState
    ) {
        self.operation = operation
        self.stage = stage
        self.persistenceErrorSummary = persistenceErrorSummary
        self.failurePersistence = failurePersistence
    }

    package func recordingPersistedTerminalFailure()
        -> PipelineMetadataPersistenceFailure {
        let updated: FailurePersistenceState = switch failurePersistence {
        case .unpersisted(let failure), .persisted(let failure): .persisted(original: failure)
        }
        return PipelineMetadataPersistenceFailure(
            operation: operation,
            stage: stage,
            persistenceErrorSummary: persistenceErrorSummary,
            failurePersistence: updated
        )
    }

    package var errorDescription: String? {
        "Project metadata could not be saved during \(operation.rawValue) at "
            + "\(stage.rawValue): \(persistenceErrorSummary)"
    }

    private static func boundedSummary(for error: Error) -> String {
        let localized = error.localizedDescription
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let reflected = String(reflecting: error)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let combined = localized == reflected
            ? localized
            : "\(localized) [\(reflected)]"
        var bytes = Array(combined.utf8.prefix(maximumSummaryBytes))
        while String(bytes: bytes, encoding: .utf8) == nil {
            bytes.removeLast()
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

package typealias PipelineMetadataWriter = @Sendable (
    _ metadata: ProjectMetadata,
    _ metadataURL: URL,
    _ operation: PipelineMetadataWriteOperation,
    _ stage: PipelineStage
) throws -> Void
