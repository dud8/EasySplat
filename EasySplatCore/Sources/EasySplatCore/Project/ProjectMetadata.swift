import Foundation
import simd

public struct ProjectMetadata: Codable, Sendable {
    public var formatVersion: Int
    public var id: UUID
    public var createdAt: Date
    public var title: String
    public var input: InputSpec
    public var videoInputReceipts: [VideoInputReceipt]?
    public var photoInputReceipts: [PhotoInputReceipt]?
    public var photoSelectionReceipt: PhotoSelectionReceipt?
    public var datasetPoseSeed: DatasetPoseSeedReceipt?
    public var requestedRunOptions: RequestedRunOptions
    public var resolvedRunPlan: ResolvedRunPlan?
    public var trainingMemoryRetryBudgetBytes: Int64?
    public var trainingMemoryRetrySourceBudgetBytes: Int64?
    public var trainingMemoryRecovery: TrainingMemoryRecovery?
    public var geometryRecovery: GeometryRecoveryState?
    public var viewerPreferences: ViewerPreferences
    public var state: PipelineState
    public var checkpoint: PipelineCheckpoint?
    public var lastRunStartedAt: Date?
    public var pendingPublicationID: UUID?
    public var stageTimings: [StageTimingRecord]?
    public var createToViewerReadySeconds: Double?
    public var notes: String?
    public var lastFailureAt: Date?

    public enum LifecycleState: Sendable {
        case idle
        case running(stage: PipelineStage, startedAt: Date, checkpoint: PipelineCheckpoint?, pendingPublicationID: UUID?)
        case interrupted(stage: PipelineStage, checkpoint: PipelineCheckpoint?, pendingPublicationID: UUID?)
        case failed(stage: PipelineStage, error: String, failedAt: Date?, checkpoint: PipelineCheckpoint?, pendingPublicationID: UUID?)
        case completed
    }

    public enum TrainingMemoryRetryState: Sendable, Equatable {
        case none
        case awaitingApproval(TrainingMemoryRecovery)
        case approved(budgetBytes: Int64, sourceBudgetBytes: Int64?, pendingRecovery: TrainingMemoryRecovery?)
    }

    public var lifecycleState: LifecycleState {
        if let error = state.lastError {
            return .failed(
                stage: state.stage,
                error: error,
                failedAt: lastFailureAt,
                checkpoint: checkpoint,
                pendingPublicationID: pendingPublicationID
            )
        }
        if let startedAt = lastRunStartedAt {
            return .running(
                stage: state.stage,
                startedAt: startedAt,
                checkpoint: checkpoint,
                pendingPublicationID: pendingPublicationID
            )
        }
        if state.stage == .done, checkpoint == nil, pendingPublicationID == nil {
            return .completed
        }
        if state.stage == .importInput, checkpoint == nil, pendingPublicationID == nil {
            return .idle
        }
        return .interrupted(
            stage: state.stage,
            checkpoint: checkpoint,
            pendingPublicationID: pendingPublicationID
        )
    }

    public var isCompleted: Bool {
        if case .completed = lifecycleState { return true }
        return false
    }

    public mutating func markCompleted() {
        state = PipelineState(stage: .done, lastError: nil)
        checkpoint = nil
        lastRunStartedAt = nil
        pendingPublicationID = nil
    }

    public mutating func markFailed(
        stage: PipelineStage,
        error: String,
        at failedAt: Date = Date(),
        clearCheckpoint: Bool = false
    ) {
        state = PipelineState(stage: stage, lastError: error)
        if clearCheckpoint {
            checkpoint = nil
        }
        lastRunStartedAt = nil
        pendingPublicationID = nil
        lastFailureAt = failedAt
    }

    public var trainingMemoryRetryState: TrainingMemoryRetryState {
        if let recovery = trainingMemoryRecovery {
            if let budget = trainingMemoryRetryBudgetBytes, budget >= recovery.requiredBytes {
                return .approved(
                    budgetBytes: budget,
                    sourceBudgetBytes: trainingMemoryRetrySourceBudgetBytes,
                    pendingRecovery: recovery
                )
            }
            return .awaitingApproval(recovery)
        }
        if let budget = trainingMemoryRetryBudgetBytes {
            return .approved(
                budgetBytes: budget,
                sourceBudgetBytes: trainingMemoryRetrySourceBudgetBytes,
                pendingRecovery: nil
            )
        }
        return .none
    }

    package var needsTrainingMemoryApproval: Bool {
        if case .awaitingApproval = trainingMemoryRetryState { return true }
        return false
    }

    mutating func recordTrainingMemoryFailure(_ error: Error) {
        guard let failure = error as? MsplatRasterMemoryBudgetExceeded else { return }
        trainingMemoryRecovery = TrainingMemoryRecovery(
            requiredBytes: failure.requiredBytes, failedBudgetBytes: failure.budgetBytes,
            iteration: failure.iteration
        )
        // A new OOM supersedes any earlier approved budget (including when host headroom shrinks).
        trainingMemoryRetryBudgetBytes = nil
        trainingMemoryRetrySourceBudgetBytes = nil
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case formatVersion
        case id
        case createdAt
        case title
        case input
        case videoInputReceipts
        case photoInputReceipts
        case photoSelectionReceipt
        case datasetPoseSeed
        case requestedRunOptions
        case resolvedRunPlan
        case trainingMemoryRetryBudgetBytes
        case trainingMemoryRetrySourceBudgetBytes
        case trainingMemoryRecovery
        case geometryRecovery
        case viewerPreferences
        case state
        case checkpoint
        case lastRunStartedAt
        case pendingPublicationID
        case stageTimings
        case createToViewerReadySeconds
        case notes
        case lastFailureAt
    }

    public init(
        formatVersion: Int = ProjectMetadataStore.supportedFormatVersion,
        id: UUID = UUID(),
        createdAt: Date = Date(),
        title: String,
        input: InputSpec,
        videoInputReceipts: [VideoInputReceipt]? = nil,
        photoInputReceipts: [PhotoInputReceipt]? = nil,
        photoSelectionReceipt: PhotoSelectionReceipt? = nil,
        datasetPoseSeed: DatasetPoseSeedReceipt? = nil,
        requestedRunOptions: RequestedRunOptions = RequestedRunOptions(),
        resolvedRunPlan: ResolvedRunPlan? = nil,
        trainingMemoryRetryBudgetBytes: Int64? = nil,
        trainingMemoryRetrySourceBudgetBytes: Int64? = nil,
        trainingMemoryRecovery: TrainingMemoryRecovery? = nil,
        geometryRecovery: GeometryRecoveryState? = nil,
        viewerPreferences: ViewerPreferences = ViewerPreferences(),
        state: PipelineState = PipelineState(stage: .importInput, lastError: nil),
        checkpoint: PipelineCheckpoint? = nil,
        lastRunStartedAt: Date? = nil,
        pendingPublicationID: UUID? = nil,
        stageTimings: [StageTimingRecord]? = nil,
        createToViewerReadySeconds: Double? = nil,
        notes: String? = nil,
        lastFailureAt: Date? = nil
    ) {
        self.formatVersion = formatVersion
        self.id = id
        self.createdAt = createdAt
        self.title = title
        self.input = input
        self.videoInputReceipts = videoInputReceipts
        self.photoInputReceipts = photoInputReceipts
        self.photoSelectionReceipt = photoSelectionReceipt
        self.datasetPoseSeed = datasetPoseSeed
        self.requestedRunOptions = requestedRunOptions
        self.resolvedRunPlan = resolvedRunPlan
        self.trainingMemoryRetryBudgetBytes = trainingMemoryRetryBudgetBytes
        self.trainingMemoryRetrySourceBudgetBytes = trainingMemoryRetrySourceBudgetBytes
        self.trainingMemoryRecovery = trainingMemoryRecovery
        self.geometryRecovery = geometryRecovery
        self.viewerPreferences = viewerPreferences
        self.state = state
        self.checkpoint = checkpoint
        self.lastRunStartedAt = lastRunStartedAt
        self.pendingPublicationID = pendingPublicationID
        self.stageTimings = stageTimings
        self.createToViewerReadySeconds = createToViewerReadySeconds
        self.notes = notes
        self.lastFailureAt = lastFailureAt
    }
}

public struct TrainingMemoryRecovery: Codable, Sendable, Equatable {
    public let requiredBytes: Int64
    public let failedBudgetBytes: Int64
    public let iteration: Int

    public init(requiredBytes: Int64, failedBudgetBytes: Int64, iteration: Int) {
        self.requiredBytes = requiredBytes
        self.failedBudgetBytes = failedBudgetBytes
        self.iteration = iteration
    }

    public var isValid: Bool {
        iteration >= 0 && failedBudgetBytes > 0 && requiredBytes > failedBudgetBytes
    }
}

public struct ViewerPreferences: Codable, Sendable, Equatable {
    public var isUprightFlipActive: Bool
    public var focus: ViewerFocusPreference?
    public var photosFolderName: String?
    public var leveling: ViewerLeveling?
    public var automaticLeveling: ViewerLeveling?
    // Tilt, roll and upright flip are relative to the default photo's heading.
    // Keep that basis for projects that were already straightened.
    package private(set) var prefersSupportedOpening = true
    private enum OpeningViewPreference: Sendable, Equatable {
        case none
        case current(ViewerOpeningView)
        case legacy(LegacyOriginalStartingView)
    }

    private var openingViewPreference: OpeningViewPreference = .none

    public var openingView: ViewerOpeningView? {
        get {
            if case .current(let view) = openingViewPreference { return view }
            return nil
        }
        set {
            openingViewPreference = newValue.map(OpeningViewPreference.current) ?? .none
        }
    }

    private struct LegacyOriginalStartingView: Codable, Sendable, Equatable {
        let publicationID: UUID
        let outputSHA256: String
        let camera: ViewerOpeningView

        var isValid: Bool {
            camera.isValid && outputSHA256.utf8.count == 64
                && outputSHA256.utf8.allSatisfy {
                    (48...57).contains($0) || (97...102).contains($0)
                }
        }
    }

    // A retrain may replace all camera poses before it replaces the published splat.
    package struct RetainedCapture: Codable, Sendable, Equatable {
        let geometryDigest: String
        package let opening: ViewerOpeningView?
        package let up: SIMD3<Float>?
        package let crop: ViewerFocusRegion?
        package let carriesWholeScene: Bool?

        package init(
            geometryDigest: String, opening: ViewerOpeningView?, up: SIMD3<Float>?,
            crop: ViewerFocusRegion?, carriesWholeScene: Bool?
        ) {
            self.geometryDigest = geometryDigest
            self.opening = opening
            self.up = up
            self.crop = crop
            self.carriesWholeScene = carriesWholeScene
        }
    }
    package var retainedCapture: RetainedCapture?

    package func captureForPreviousResult(geometryDigest: String) -> RetainedCapture? {
        guard retainedCapture?.geometryDigest == geometryDigest else { return nil }
        return retainedCapture
    }

    mutating func finishRetrain(geometryDigest: String) {
        guard let previous = retainedCapture else { return }
        retainedCapture = nil
        guard previous.geometryDigest != geometryDigest else { return }
        // Only positions and angles depend on the old coordinate system.
        openingView = nil
        leveling = nil
        automaticLeveling = nil
        prefersSupportedOpening = true
        isUprightFlipActive = false
        focus?.region = nil
    }

    package func resolvingLegacyOpeningView(publicationID: UUID, outputSHA256: String) -> Self {
        var preferences = self
        if case .legacy(let saved) = preferences.openingViewPreference {
            if saved.publicationID == publicationID,
               saved.outputSHA256 == outputSHA256 {
                preferences.openingViewPreference = .current(saved.camera)
            } else {
                preferences.openingViewPreference = .none
            }
        }
        return preferences
    }

    public init(
        isUprightFlipActive: Bool = false,
        focus: ViewerFocusPreference? = nil,
        photosFolderName: String? = nil,
        leveling: ViewerLeveling? = nil,
        automaticLeveling: ViewerLeveling? = nil,
        openingView: ViewerOpeningView? = nil
    ) {
        self.isUprightFlipActive = isUprightFlipActive
        self.focus = focus
        self.photosFolderName = photosFolderName
        self.leveling = leveling
        self.automaticLeveling = automaticLeveling
        self.openingView = openingView
    }

    private enum CodingKeys: String, CodingKey {
        case isUprightFlipActive
        case focus
        case photosFolderName
        case leveling
        case automaticLeveling
        case prefersSupportedOpening
        case openingView
        case originalStartingView
        case retainedCapture
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isUprightFlipActive = try container.decode(Bool.self, forKey: .isUprightFlipActive)
        focus = try? container.decodeIfPresent(ViewerFocusPreference.self, forKey: .focus)
        photosFolderName = (try? container.decodeIfPresent(String.self, forKey: .photosFolderName))
            .flatMap { $0 }
            .flatMap { $0.isEmpty ? nil : $0 }
        leveling = (try? container.decodeIfPresent(ViewerLeveling.self, forKey: .leveling))
            .flatMap { $0 }
            .flatMap { $0.isValid && !$0.isLevel ? $0 : nil }
        automaticLeveling = (try? container.decodeIfPresent(ViewerLeveling.self, forKey: .automaticLeveling))
            .flatMap { $0 }
            .flatMap { $0.isValid && !$0.isLevel ? $0 : nil }
        prefersSupportedOpening = (try? container.decode(Bool.self, forKey: .prefersSupportedOpening))
            ?? (leveling == nil && automaticLeveling == nil && !isUprightFlipActive)
        if let decodedOpeningView = (try? container.decodeIfPresent(ViewerOpeningView.self, forKey: .openingView))
            .flatMap({ $0 })
            .flatMap({ $0.isValid ? $0 : nil }) {
            openingViewPreference = .current(decodedOpeningView)
        } else if let legacy = (try? container.decodeIfPresent(
            LegacyOriginalStartingView.self, forKey: .originalStartingView
        )).flatMap({ $0.isValid ? $0 : nil }) {
            openingViewPreference = .legacy(legacy)
        } else {
            openingViewPreference = .none
        }
        retainedCapture = try? container.decodeIfPresent(RetainedCapture.self, forKey: .retainedCapture)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isUprightFlipActive, forKey: .isUprightFlipActive)
        try container.encodeIfPresent(focus, forKey: .focus)
        try container.encodeIfPresent(photosFolderName, forKey: .photosFolderName)
        try container.encodeIfPresent(leveling.flatMap { $0.isValid && !$0.isLevel ? $0 : nil }, forKey: .leveling)
        try container.encodeIfPresent(automaticLeveling.flatMap { $0.isValid && !$0.isLevel ? $0 : nil }, forKey: .automaticLeveling)
        if !prefersSupportedOpening || leveling != nil || automaticLeveling != nil || isUprightFlipActive {
            try container.encode(prefersSupportedOpening, forKey: .prefersSupportedOpening)
        }
        switch openingViewPreference {
        case .none:
            break
        case .current(let view):
            if view.isValid {
                try container.encode(view, forKey: .openingView)
            }
        case .legacy(let legacy):
            try container.encode(legacy, forKey: .originalStartingView)
        }
        try container.encodeIfPresent(retainedCapture, forKey: .retainedCapture)
    }
}

public struct ViewerLeveling: Codable, Sendable, Equatable {
    public static let limitDegrees: Double = 180

    public var pitchDegrees: Double
    public var rollDegrees: Double
    public var yawDegrees: Double

    public init(pitchDegrees: Double = 0, rollDegrees: Double = 0, yawDegrees: Double = 0) {
        self.pitchDegrees = pitchDegrees
        self.rollDegrees = rollDegrees
        self.yawDegrees = yawDegrees
    }

    private enum CodingKeys: String, CodingKey {
        case pitchDegrees
        case rollDegrees
        case yawDegrees
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pitchDegrees = try container.decode(Double.self, forKey: .pitchDegrees)
        rollDegrees = try container.decode(Double.self, forKey: .rollDegrees)
        yawDegrees = try container.decodeIfPresent(Double.self, forKey: .yawDegrees) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pitchDegrees == 0 ? 0 : pitchDegrees, forKey: .pitchDegrees)
        try container.encode(rollDegrees == 0 ? 0 : rollDegrees, forKey: .rollDegrees)
        if yawDegrees != 0 {
            try container.encode(yawDegrees, forKey: .yawDegrees)
        }
    }

    public var isValid: Bool {
        pitchDegrees.isFinite && rollDegrees.isFinite && yawDegrees.isFinite
            && abs(pitchDegrees) <= Self.limitDegrees
            && abs(rollDegrees) <= Self.limitDegrees
            && abs(yawDegrees) <= Self.limitDegrees
    }

    public var isLevel: Bool { pitchDegrees == 0 && rollDegrees == 0 && yawDegrees == 0 }
}

public struct ViewerOpeningView: Codable, Sendable, Equatable {
    public var eye: SIMD3<Double>
    public var forward: SIMD3<Double>
    public var up: SIMD3<Double>
    public var verticalFOVRadians: Double
    public var orbitDistance: Double?

    public init(
        eye: SIMD3<Double>,
        forward: SIMD3<Double>,
        up: SIMD3<Double>,
        verticalFOVRadians: Double,
        orbitDistance: Double? = nil
    ) {
        self.eye = eye
        self.forward = forward
        self.up = up
        self.verticalFOVRadians = verticalFOVRadians
        self.orbitDistance = orbitDistance
    }

    public var isValid: Bool {
        let values = [eye.x, eye.y, eye.z, forward.x, forward.y, forward.z, up.x, up.y, up.z, verticalFOVRadians]
        guard values.allSatisfy({ Float($0).isFinite }) else { return false }
        let forwardLength = simd_length(forward)
        let upLength = simd_length(up)
        guard forwardLength > 1e-6, upLength > 1e-6,
              abs(simd_dot(forward / forwardLength, up / upLength)) < 0.999,
              verticalFOVRadians > 0, verticalFOVRadians < .pi else { return false }
        if let orbitDistance {
            return Float(orbitDistance).isFinite && Float(orbitDistance) > 0
        }
        return true
    }
}

public struct ViewerFocusPreference: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, Equatable, CaseIterable {
        case automatic
        case on
        case off
    }

    public static let opacityRange: ClosedRange<Double> = 0...0.5
    public static let percentileRange: ClosedRange<Double> = 0.9...1

    public var mode: Mode
    public var region: ViewerFocusRegion?
    public var minimumOpacity: Double?
    public var largestSplatPercentile: Double?

    public init(
        mode: Mode = .automatic,
        region: ViewerFocusRegion? = nil,
        minimumOpacity: Double? = nil,
        largestSplatPercentile: Double? = nil
    ) {
        self.mode = mode
        self.region = region
        self.minimumOpacity = minimumOpacity
        self.largestSplatPercentile = largestSplatPercentile
    }

    public var effectiveMinimumOpacity: Double {
        guard let minimumOpacity, minimumOpacity.isFinite, Self.opacityRange.contains(minimumOpacity) else { return 0 }
        return minimumOpacity
    }

    public var effectiveLargestSplatPercentile: Double {
        guard let largestSplatPercentile, largestSplatPercentile.isFinite,
              Self.percentileRange.contains(largestSplatPercentile) else { return 1 }
        return largestSplatPercentile
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case region
        case minimumOpacity
        case largestSplatPercentile
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawMode = try? container.decodeIfPresent(String.self, forKey: .mode)
        mode = rawMode.flatMap { $0 }.flatMap(Mode.init(rawValue:)) ?? .automatic
        region = (try? container.decodeIfPresent(ViewerFocusRegion.self, forKey: .region)).flatMap { $0 }
        minimumOpacity = (try? container.decodeIfPresent(Double.self, forKey: .minimumOpacity))
            .flatMap { $0 }
            .flatMap { $0.isFinite && Self.opacityRange.contains($0) && $0 > 0 ? $0 : nil }
        largestSplatPercentile = (try? container.decodeIfPresent(Double.self, forKey: .largestSplatPercentile))
            .flatMap { $0 }
            .flatMap { $0.isFinite && Self.percentileRange.contains($0) && $0 < 1 ? $0 : nil }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(region, forKey: .region)
        let opacity = effectiveMinimumOpacity
        try container.encodeIfPresent(opacity > 0 ? opacity : nil, forKey: .minimumOpacity)
        let percentile = effectiveLargestSplatPercentile
        try container.encodeIfPresent(percentile < 1 ? percentile : nil, forKey: .largestSplatPercentile)
    }
}

public struct ViewerFocusRegion: Codable, Sendable, Equatable {
    public enum Shape: String, Codable, Sendable, Equatable, CaseIterable {
        case box
        case ellipsoid
        case cylinder
    }

    public var shape: Shape
    public var center: SIMD3<Double>
    public var halfExtents: SIMD3<Double>
    public var rotation: SIMD4<Double>
    public var edgeSoftness: Double

    public init(
        shape: Shape,
        center: SIMD3<Double>,
        halfExtents: SIMD3<Double>,
        rotation: SIMD4<Double> = SIMD4(0, 0, 0, 1),
        edgeSoftness: Double
    ) {
        self.shape = shape
        self.center = center
        self.halfExtents = halfExtents
        self.rotation = rotation
        self.edgeSoftness = edgeSoftness
    }

    public var isValid: Bool {
        let values = [center.x, center.y, center.z, halfExtents.x, halfExtents.y, halfExtents.z,
                      rotation.x, rotation.y, rotation.z, rotation.w, edgeSoftness]
        return values.allSatisfy(\.isFinite)
            && halfExtents.x > 0 && halfExtents.y > 0 && halfExtents.z > 0
            && edgeSoftness >= 0
            && simd_length(rotation) > 1e-6
    }
}

extension ProjectMetadata {
    var effectiveDetailProfile: DetailProfile {
        requestedRunOptions.detailProfile
    }
}

public struct StageTimingRecord: Codable, Sendable, Equatable {
    public var stage: PipelineStage
    public var startedAt: Date
    public var durationSeconds: Double

    public init(stage: PipelineStage, startedAt: Date, durationSeconds: Double) {
        self.stage = stage
        self.startedAt = startedAt
        self.durationSeconds = max(0, durationSeconds)
    }
}

extension Array where Element == StageTimingRecord {
    public var totalDurationSeconds: Double? {
        guard !isEmpty else { return nil }
        return reduce(0) { $0 + $1.durationSeconds }
    }
}

public struct PipelineCheckpoint: Codable, Sendable {
    public var stage: PipelineStage
    public var updatedAt: Date
    public var progressFraction: Double?
    public var message: String?
    public var inputReceiptDigest: String?
    public var details: PipelineCheckpointDetails?

    public init(
        stage: PipelineStage,
        updatedAt: Date = Date(),
        progressFraction: Double? = nil,
        message: String? = nil,
        inputReceiptDigest: String? = nil,
        details: PipelineCheckpointDetails? = nil
    ) {
        self.stage = stage
        self.updatedAt = updatedAt
        self.progressFraction = progressFraction
        self.message = message
        self.inputReceiptDigest = inputReceiptDigest
        self.details = details
    }
}

public enum PipelineCheckpointDetails: Codable, Sendable {
    case extractFrames(ExtractFramesCheckpoint)
    case selectFrames(SelectFramesCheckpoint)
    case sfmFeatures(SfmFeaturesCheckpoint)
    case sfmMatching(SfmMatchingCheckpoint)
    case trainSplat(TrainSplatCheckpoint)
    case exportSplat(ExportSplatCheckpoint)

    private enum CaseKey: String, CodingKey {
        case extractFrames
        case selectFrames
        case sfmFeatures
        case sfmMatching
        case trainSplat
        case exportSplat
    }

    private enum ValueKey: String, CodingKey {
        case value = "_0"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CaseKey.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Pipeline checkpoint details must contain exactly one known stage."
            ))
        }

        func decode<Value: Decodable>(_ type: Value.Type, for key: CaseKey) throws -> Value {
            let value = try container.nestedContainer(keyedBy: ValueKey.self, forKey: key)
            return try value.decode(Value.self, forKey: .value)
        }

        switch key {
        case .extractFrames:
            self = .extractFrames(try decode(ExtractFramesCheckpoint.self, for: key))
        case .selectFrames:
            self = .selectFrames(try decode(SelectFramesCheckpoint.self, for: key))
        case .sfmFeatures:
            self = .sfmFeatures(try decode(SfmFeaturesCheckpoint.self, for: key))
        case .sfmMatching:
            self = .sfmMatching(try decode(SfmMatchingCheckpoint.self, for: key))
        case .trainSplat:
            self = .trainSplat(try decode(TrainSplatCheckpoint.self, for: key))
        case .exportSplat:
            self = .exportSplat(try decode(ExportSplatCheckpoint.self, for: key))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CaseKey.self)

        switch self {
        case .extractFrames(let details):
            var value = container.nestedContainer(keyedBy: ValueKey.self, forKey: .extractFrames)
            try value.encode(details, forKey: .value)
        case .selectFrames(let details):
            var value = container.nestedContainer(keyedBy: ValueKey.self, forKey: .selectFrames)
            try value.encode(details, forKey: .value)
        case .sfmFeatures(let details):
            var value = container.nestedContainer(keyedBy: ValueKey.self, forKey: .sfmFeatures)
            try value.encode(details, forKey: .value)
        case .sfmMatching(let details):
            var value = container.nestedContainer(keyedBy: ValueKey.self, forKey: .sfmMatching)
            try value.encode(details, forKey: .value)
        case .trainSplat(let details):
            var value = container.nestedContainer(keyedBy: ValueKey.self, forKey: .trainSplat)
            try value.encode(details, forKey: .value)
        case .exportSplat(let details):
            var value = container.nestedContainer(keyedBy: ValueKey.self, forKey: .exportSplat)
            try value.encode(details, forKey: .value)
        }
    }
}

public struct ExtractFramesCheckpoint: Codable, Sendable {
    public var videoIndex: Int
    public var videoName: String
    public var extractedCount: Int
    public var targetCount: Int

    public init(videoIndex: Int, videoName: String, extractedCount: Int, targetCount: Int) {
        self.videoIndex = videoIndex
        self.videoName = videoName
        self.extractedCount = extractedCount
        self.targetCount = targetCount
    }
}

public struct SelectFramesCheckpoint: Codable, Sendable {
    public var groupsProcessed: Int
    public var selectedCount: Int
    public var manifestPath: String?

    public init(groupsProcessed: Int, selectedCount: Int, manifestPath: String?) {
        self.groupsProcessed = groupsProcessed
        self.selectedCount = selectedCount
        self.manifestPath = manifestPath
    }
}

public struct SfmFeaturesCheckpoint: Codable, Sendable {
    public var databasePath: String
    public var imageCount: Int
    public var cameraGroupingReceipt: ColmapCameraGroupingReceipt?
    public var cameraInitializationReceipt: ColmapCameraInitializationReceipt?
    public var featureDatabaseDigest: String?

    public init(
        databasePath: String,
        imageCount: Int,
        cameraGroupingReceipt: ColmapCameraGroupingReceipt? = nil,
        cameraInitializationReceipt: ColmapCameraInitializationReceipt? = nil,
        featureDatabaseDigest: String? = nil
    ) {
        self.databasePath = databasePath
        self.imageCount = imageCount
        self.cameraGroupingReceipt = cameraGroupingReceipt
        self.cameraInitializationReceipt = cameraInitializationReceipt
        self.featureDatabaseDigest = featureDatabaseDigest
    }
}

public struct SfmMatchingCheckpoint: Codable, Sendable {
    public var databasePath: String
    public var expectedPairs: Int?
    public var processedPairs: Int?

    public init(databasePath: String, expectedPairs: Int?, processedPairs: Int?) {
        self.databasePath = databasePath
        self.expectedPairs = expectedPairs
        self.processedPairs = processedPairs
    }
}

public struct TrainSplatCheckpoint: Codable, Sendable {
    public var progressStep: Int?
    public var progressTotal: Int?

    public init(progressStep: Int? = nil, progressTotal: Int? = nil) {
        self.progressStep = progressStep
        self.progressTotal = progressTotal
    }
}

public struct ExportSplatCheckpoint: Codable, Sendable {
    public var outputPath: String
    public var sourcePath: String
    public var sizeBytes: Int64

    public init(outputPath: String, sourcePath: String, sizeBytes: Int64) {
        self.outputPath = outputPath
        self.sourcePath = sourcePath
        self.sizeBytes = sizeBytes
    }
}

public struct VideoInputReceipt: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let projectRelativePath: String
    public let safeDisplayName: String
    public let byteCount: Int64
    public let sha256: String
    public let trackID: Int32
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double
    public let nominalFrameRate: Double
    public let isHDR: Bool
    public let decodedFrameCount: Int
    public let transformA: Double
    public let transformB: Double
    public let transformC: Double
    public let transformD: Double
    public let transformTX: Double
    public let transformTY: Double
    public let clipGroupID: String
    public let analysisPolicySHA256: String
    public let analysisArtifactPath: String
    public let analysisArtifactByteCount: Int64
    public let analysisArtifactSHA256: String
    public let trim: VideoInputTrim?

    public init(
        schemaVersion: Int = VideoInputReceipt.currentSchemaVersion,
        projectRelativePath: String,
        safeDisplayName: String,
        byteCount: Int64,
        sha256: String,
        trackID: Int32,
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double,
        nominalFrameRate: Double,
        isHDR: Bool,
        decodedFrameCount: Int,
        transformA: Double,
        transformB: Double,
        transformC: Double,
        transformD: Double,
        transformTX: Double,
        transformTY: Double,
        clipGroupID: String,
        analysisPolicySHA256: String,
        analysisArtifactPath: String,
        analysisArtifactByteCount: Int64,
        analysisArtifactSHA256: String,
        trim: VideoInputTrim? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.projectRelativePath = projectRelativePath
        self.safeDisplayName = safeDisplayName
        self.byteCount = byteCount
        self.sha256 = sha256
        self.trackID = trackID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.nominalFrameRate = nominalFrameRate
        self.isHDR = isHDR
        self.decodedFrameCount = decodedFrameCount
        self.transformA = transformA
        self.transformB = transformB
        self.transformC = transformC
        self.transformD = transformD
        self.transformTX = transformTX
        self.transformTY = transformTY
        self.clipGroupID = clipGroupID
        self.analysisPolicySHA256 = analysisPolicySHA256
        self.analysisArtifactPath = analysisArtifactPath
        self.analysisArtifactByteCount = analysisArtifactByteCount
        self.analysisArtifactSHA256 = analysisArtifactSHA256
        self.trim = trim
    }
}

public struct PhotoSourceProvenance: Codable, Equatable, Sendable {
    public let byteCount: Int64
    public let sha256: String
    public let typeIdentifier: String

    public init(byteCount: Int64, sha256: String, typeIdentifier: String) {
        self.byteCount = byteCount
        self.sha256 = sha256
        self.typeIdentifier = typeIdentifier
    }
}

public struct RawDevelopmentSettings: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public let version: Int
    public let maximumPixelDimension: Int
    public let draftModeEnabled: Bool
    public let lensCorrectionEnabled: Bool
    public let highlightRecoveryEnabled: Bool
    public let luminanceNoiseReductionAmount: Float
    public let colorNoiseReductionAmount: Float
    public let sharpnessAmount: Float
    public let detailAmount: Float
    public let moireReductionAmount: Float
    public let extendedDynamicRangeAmount: Float
    public let outputTypeIdentifier: String
    public let outputColorSpace: String
    public let outputBitDepth: Int

    public static func production(maximumPixelDimension: Int) -> Self {
        Self(
            version: currentVersion,
            maximumPixelDimension: maximumPixelDimension,
            draftModeEnabled: false,
            lensCorrectionEnabled: true,
            highlightRecoveryEnabled: true,
            luminanceNoiseReductionAmount: 0.5,
            colorNoiseReductionAmount: 0.5,
            sharpnessAmount: 0,
            detailAmount: 0,
            moireReductionAmount: 0,
            extendedDynamicRangeAmount: 0,
            outputTypeIdentifier: "public.png",
            outputColorSpace: "sRGB IEC61966-2.1",
            outputBitDepth: 8
        )
    }

    public init(
        version: Int,
        maximumPixelDimension: Int,
        draftModeEnabled: Bool,
        lensCorrectionEnabled: Bool,
        highlightRecoveryEnabled: Bool,
        luminanceNoiseReductionAmount: Float,
        colorNoiseReductionAmount: Float,
        sharpnessAmount: Float,
        detailAmount: Float,
        moireReductionAmount: Float,
        extendedDynamicRangeAmount: Float,
        outputTypeIdentifier: String,
        outputColorSpace: String,
        outputBitDepth: Int
    ) {
        self.version = version
        self.maximumPixelDimension = maximumPixelDimension
        self.draftModeEnabled = draftModeEnabled
        self.lensCorrectionEnabled = lensCorrectionEnabled
        self.highlightRecoveryEnabled = highlightRecoveryEnabled
        self.luminanceNoiseReductionAmount = luminanceNoiseReductionAmount
        self.colorNoiseReductionAmount = colorNoiseReductionAmount
        self.sharpnessAmount = sharpnessAmount
        self.detailAmount = detailAmount
        self.moireReductionAmount = moireReductionAmount
        self.extendedDynamicRangeAmount = extendedDynamicRangeAmount
        self.outputTypeIdentifier = outputTypeIdentifier
        self.outputColorSpace = outputColorSpace
        self.outputBitDepth = outputBitDepth
    }
}

public struct RawDevelopmentEvidence: Codable, Equatable, Sendable {
    public let decoderIdentifier: String
    public let decoderVersion: String
    public let settings: RawDevelopmentSettings
    public let nativePixelWidth: Int
    public let nativePixelHeight: Int
    public let sourceOrientation: Int

    public init(
        decoderIdentifier: String,
        decoderVersion: String,
        settings: RawDevelopmentSettings,
        nativePixelWidth: Int,
        nativePixelHeight: Int,
        sourceOrientation: Int
    ) {
        self.decoderIdentifier = decoderIdentifier
        self.decoderVersion = decoderVersion
        self.settings = settings
        self.nativePixelWidth = nativePixelWidth
        self.nativePixelHeight = nativePixelHeight
        self.sourceOrientation = sourceOrientation
    }
}

public enum PhotoImportMode: Codable, Equatable, Sendable {
    case unchanged
    case rawDevelopment(RawDevelopmentEvidence)
}

public struct PhotoSelectionReceipt: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let projectRelativePath = "Frames/photo_selection.json"

    public let schemaVersion: Int
    public let projectRelativePath: String
    public let byteCount: Int64
    public let sha256: String
    public let artifactSchemaVersion: Int
    public let analysisRecipeVersion: Int
    public let analysisRecipeSHA256: String
    public let selectorPolicyVersion: Int
    public let selectorPolicySHA256: String

    public init(
        schemaVersion: Int = PhotoSelectionReceipt.currentSchemaVersion,
        projectRelativePath: String,
        byteCount: Int64,
        sha256: String,
        artifactSchemaVersion: Int,
        analysisRecipeVersion: Int,
        analysisRecipeSHA256: String,
        selectorPolicyVersion: Int,
        selectorPolicySHA256: String
    ) {
        self.schemaVersion = schemaVersion
        self.projectRelativePath = projectRelativePath
        self.byteCount = byteCount
        self.sha256 = sha256
        self.artifactSchemaVersion = artifactSchemaVersion
        self.analysisRecipeVersion = analysisRecipeVersion
        self.analysisRecipeSHA256 = analysisRecipeSHA256
        self.selectorPolicyVersion = selectorPolicyVersion
        self.selectorPolicySHA256 = selectorPolicySHA256
    }
}

public struct PhotoInputReceipt: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 3

    public let schemaVersion: Int
    public let projectRelativePath: String
    public let safeDisplayName: String
    public let byteCount: Int64
    public let sha256: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: Int
    public let typeIdentifier: String
    public let source: PhotoSourceProvenance
    public let importMode: PhotoImportMode
    public let analysisEvidence: PhotoAnalysisEvidence
    public let retainedRank: Int

    public init(
        schemaVersion: Int = PhotoInputReceipt.currentSchemaVersion,
        projectRelativePath: String,
        safeDisplayName: String,
        byteCount: Int64,
        sha256: String,
        pixelWidth: Int,
        pixelHeight: Int,
        orientation: Int,
        typeIdentifier: String,
        source: PhotoSourceProvenance,
        importMode: PhotoImportMode,
        analysisEvidence: PhotoAnalysisEvidence,
        retainedRank: Int
    ) {
        self.schemaVersion = schemaVersion
        self.projectRelativePath = projectRelativePath
        self.safeDisplayName = safeDisplayName
        self.byteCount = byteCount
        self.sha256 = sha256
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.orientation = orientation
        self.typeIdentifier = typeIdentifier
        self.source = source
        self.importMode = importMode
        self.analysisEvidence = analysisEvidence
        self.retainedRank = retainedRank
    }

    public init(
        schemaVersion: Int = PhotoInputReceipt.currentSchemaVersion,
        projectRelativePath: String,
        safeDisplayName: String,
        byteCount: Int64,
        sha256: String,
        pixelWidth: Int,
        pixelHeight: Int,
        orientation: Int,
        typeIdentifier: String,
        analysisEvidence: PhotoAnalysisEvidence,
        retainedRank: Int
    ) {
        self.init(
            schemaVersion: schemaVersion,
            projectRelativePath: projectRelativePath,
            safeDisplayName: safeDisplayName,
            byteCount: byteCount,
            sha256: sha256,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            orientation: orientation,
            typeIdentifier: typeIdentifier,
            source: PhotoSourceProvenance(
                byteCount: byteCount,
                sha256: sha256,
                typeIdentifier: typeIdentifier
            ),
            importMode: .unchanged,
            analysisEvidence: analysisEvidence,
            retainedRank: retainedRank
        )
    }
}

public enum InputSpec: Codable, Sendable, Equatable {
    case video(files: [String])
    case photos(folder: String)
    case mixed(videos: [String], photosFolder: String)
    case dataset(kind: DatasetKind, imagesFolder: String)

    public var videoFiles: [String] {
        switch self {
        case .video(let files):
            return files
        case .photos, .dataset:
            return []
        case .mixed(let videos, _):
            return videos
        }
    }

    public var photosFolder: String? {
        switch self {
        case .video:
            return nil
        case .photos(let folder):
            return folder
        case .mixed(_, let photosFolder):
            return photosFolder
        case .dataset(_, let imagesFolder):
            return imagesFolder
        }
    }

    public var hasVideos: Bool { !videoFiles.isEmpty }
    public var hasPhotos: Bool { photosFolder != nil }

    public var isDataset: Bool {
        if case .dataset = self { return true }
        return false
    }

    public var datasetKind: DatasetKind? {
        if case .dataset(let kind, _) = self { return kind }
        return nil
    }
}

public struct PipelineState: Codable, Sendable {
    public var stage: PipelineStage
    public var lastError: String?

    public init(stage: PipelineStage, lastError: String?) {
        self.stage = stage
        self.lastError = lastError
    }
}
