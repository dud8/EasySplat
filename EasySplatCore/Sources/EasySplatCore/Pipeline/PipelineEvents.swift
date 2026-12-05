import Foundation

public enum PipelineEvent: Codable, Sendable {
    case stageStarted(stage: PipelineStage)
    case stageProgress(stage: PipelineStage, fraction: Double, message: String)
    case stageLog(stage: PipelineStage, line: String, isError: Bool)
    case stageFinished(stage: PipelineStage)
    case pipelineFailed(stage: PipelineStage, userMessage: String, debugMessage: String)
    case trainingPreviewPublished(url: URL, iteration: Int, publication: Int, sceneBounds: SplatSceneBounds)
    case trainingPreviewDisabled(reason: String)
    case trainingPreviewWithheld(reason: String)
    case sfmMappingAttemptStarted(attempt: Int, totalImageCount: Int)
    case sfmImageRegistered(registration: SfmImageRegistration)
    case sfmSnapshotPublished(snapshot: SfmMapperSnapshot)
    case trainingTelemetry(sample: TrainingProgressSample)
    case trainingHoldoutEvaluated(evaluation: MsplatHoldoutEvaluation)
}

public struct SfmImageRegistration: Sendable, Equatable, Codable {
    public let attempt: Int
    public let modelIndex: Int
    public let imageID: Int
    public let imageName: String?
    public let registeredCount: Int
    public let totalImageCount: Int

    public init(
        attempt: Int, modelIndex: Int, imageID: Int, imageName: String?,
        registeredCount: Int, totalImageCount: Int
    ) {
        self.attempt = attempt
        self.modelIndex = modelIndex
        self.imageID = imageID
        self.imageName = imageName
        self.registeredCount = registeredCount
        self.totalImageCount = totalImageCount
    }
}

public struct SfmMapperSnapshot: Sendable, Equatable, Codable {
    public let attempt: Int
    public let sequence: Int
    public let totalImageCount: Int
    public let scene: SparseSceneSnapshot

    public init(attempt: Int, sequence: Int, totalImageCount: Int, scene: SparseSceneSnapshot) {
        self.attempt = attempt
        self.sequence = sequence
        self.totalImageCount = totalImageCount
        self.scene = scene
    }
}

public struct TrainingProgressSample: Sendable, Equatable, Codable {
    public let iteration: Int
    public let iterationLimit: Int
    public let gaussianCount: Int
    public let loss: Double?
    public let lossIteration: Int?
    public let elapsedSeconds: Double
    public let iterationsPerSecond: Double
    public let etaSeconds: Double

    public init(_ progress: MsplatTrainingProgress) {
        iteration = progress.iteration
        iterationLimit = progress.iterationLimit
        gaussianCount = progress.gaussianCount
        loss = progress.loss
        lossIteration = progress.lossIteration
        elapsedSeconds = progress.elapsedSeconds
        iterationsPerSecond = progress.iterationsPerSecond
        etaSeconds = progress.etaSeconds
    }
}
