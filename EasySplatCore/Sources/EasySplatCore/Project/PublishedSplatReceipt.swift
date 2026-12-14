import Foundation

package struct PublishedSplatReceipt: Sendable, Equatable, Codable {
    package static let currentSchemaVersion = 1
    package static let canonicalOutputPath = "Output/splat.ply"

    package let schemaVersion: Int
    package let publicationID: UUID
    package let projectID: UUID
    package let publishedAt: Date
    package let outputPath: String
    package let outputEvidence: ValidatedPlyArtifactEvidence
    package let lineage: PublishedSplatLineage
    package let presentation: PublishedResultPresentation

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case publicationID
        case projectID
        case publishedAt
        case outputPath
        case outputEvidence
        case lineage
        case presentation
    }

    package init(
        schemaVersion: Int = Self.currentSchemaVersion,
        publicationID: UUID,
        projectID: UUID,
        publishedAt: Date,
        outputPath: String = Self.canonicalOutputPath,
        outputEvidence: ValidatedPlyArtifactEvidence,
        lineage: PublishedSplatLineage,
        presentation: PublishedResultPresentation
    ) {
        self.schemaVersion = schemaVersion
        self.publicationID = publicationID
        self.projectID = projectID
        self.publishedAt = publishedAt
        self.outputPath = outputPath
        self.outputEvidence = outputEvidence
        self.lineage = lineage
        self.presentation = presentation
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        publicationID = try c.decode(UUID.self, forKey: .publicationID)
        projectID = try c.decode(UUID.self, forKey: .projectID)
        publishedAt = try c.decode(Date.self, forKey: .publishedAt)
        outputPath = try c.decode(String.self, forKey: .outputPath)
        outputEvidence = try c.decode(OutputEvidenceWire.self, forKey: .outputEvidence).value
        lineage = try c.decode(PublishedSplatLineage.self, forKey: .lineage)
        presentation = try c.decode(PublishedResultPresentation.self, forKey: .presentation)
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(publicationID, forKey: .publicationID)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(publishedAt, forKey: .publishedAt)
        try c.encode(outputPath, forKey: .outputPath)
        try c.encode(OutputEvidenceWire(outputEvidence), forKey: .outputEvidence)
        try c.encode(lineage, forKey: .lineage)
        try c.encode(presentation, forKey: .presentation)
    }
}

private struct OutputEvidenceWire: Codable {
    let byteCount: UInt64
    let gaussianCount: Int
    let format: String
    let sha256: String
    let sceneBounds: SplatSceneBounds

    init(_ evidence: ValidatedPlyArtifactEvidence) {
        byteCount = evidence.byteCount
        gaussianCount = evidence.vertexCount
        format = evidence.format
        sha256 = evidence.sha256
        sceneBounds = evidence.sceneBounds
    }

    var value: ValidatedPlyArtifactEvidence {
        ValidatedPlyArtifactEvidence(
            byteCount: byteCount,
            vertexCount: gaussianCount,
            format: format,
            sha256: sha256,
            sceneBounds: sceneBounds
        )
    }
}

package struct PublishedSplatLineage: Sendable, Equatable, Codable {
    package let trainingManifestSHA256: String
    package let trainingInputDigest: String
    package let trainingGeometryDigest: String

    package init(
        trainingManifestSHA256: String,
        trainingInputDigest: String,
        trainingGeometryDigest: String
    ) {
        self.trainingManifestSHA256 = trainingManifestSHA256
        self.trainingInputDigest = trainingInputDigest
        self.trainingGeometryDigest = trainingGeometryDigest
    }
}

package struct PublishedResultPresentation: Sendable, Equatable, Codable {
    package let requestedRunOptions: RequestedRunOptions
    package let resolvedRunPlan: ResolvedRunPlan
    package let reconstruction: PublishedReconstructionSummary
    package let orientation: PublishedOrientationSummary
    package let stageTimings: [StageTimingRecord]
    package let autoTunerSnapshot: PublishedAutoTunerSnapshot
    package let trainerVersion: String
    package let runtimeVersion: String
    package let completedIteration: Int
    package let trainingDurationSeconds: Double
    package let createToViewerReadySeconds: Double?

    package init(
        requestedRunOptions: RequestedRunOptions,
        resolvedRunPlan: ResolvedRunPlan,
        reconstruction: PublishedReconstructionSummary,
        orientation: PublishedOrientationSummary,
        stageTimings: [StageTimingRecord],
        autoTunerSnapshot: PublishedAutoTunerSnapshot,
        trainerVersion: String,
        runtimeVersion: String,
        completedIteration: Int,
        trainingDurationSeconds: Double,
        createToViewerReadySeconds: Double?
    ) {
        self.requestedRunOptions = requestedRunOptions
        self.resolvedRunPlan = resolvedRunPlan
        self.reconstruction = reconstruction
        self.orientation = orientation
        self.stageTimings = stageTimings
        self.autoTunerSnapshot = autoTunerSnapshot
        self.trainerVersion = trainerVersion
        self.runtimeVersion = runtimeVersion
        self.completedIteration = completedIteration
        self.trainingDurationSeconds = trainingDurationSeconds
        self.createToViewerReadySeconds = createToViewerReadySeconds
    }
}

package struct PublishedReconstructionSummary: Sendable, Equatable, Codable {
    package let registeredViewCount: Int
    package let totalViewCount: Int
    package let pointCount: Int
    package let observationCount: Int
    package let medianPixelResidual: Double
    package let p90PixelResidual: Double
    package let solverVersion: String
    package let modelVersion: String
    package let cameraModel: String
    package let residualProvenance: String
    package let usedPartialCoverageAcceptance: Bool
    package let secondLargestModelRegisteredViewCount: Int

    package init(
        registeredViewCount: Int,
        totalViewCount: Int,
        pointCount: Int,
        observationCount: Int,
        medianPixelResidual: Double,
        p90PixelResidual: Double,
        solverVersion: String,
        modelVersion: String,
        cameraModel: String,
        residualProvenance: String,
        usedPartialCoverageAcceptance: Bool,
        secondLargestModelRegisteredViewCount: Int
    ) {
        self.registeredViewCount = registeredViewCount
        self.totalViewCount = totalViewCount
        self.pointCount = pointCount
        self.observationCount = observationCount
        self.medianPixelResidual = medianPixelResidual
        self.p90PixelResidual = p90PixelResidual
        self.solverVersion = solverVersion
        self.modelVersion = modelVersion
        self.cameraModel = cameraModel
        self.residualProvenance = residualProvenance
        self.usedPartialCoverageAcceptance = usedPartialCoverageAcceptance
        self.secondLargestModelRegisteredViewCount = secondLargestModelRegisteredViewCount
    }

    package init(geometry: GeometryArtifact) {
        self.init(
            registeredViewCount: geometry.registeredViewCount,
            totalViewCount: geometry.totalViewCount,
            pointCount: geometry.pointCount,
            observationCount: geometry.observationCount,
            medianPixelResidual: geometry.medianPixelResidual,
            p90PixelResidual: geometry.p90PixelResidual,
            solverVersion: geometry.solverVersion,
            modelVersion: geometry.modelVersion,
            cameraModel: geometry.cameraModel,
            residualProvenance: geometry.residualProvenance,
            usedPartialCoverageAcceptance: geometry.usedPartialCoverageAcceptance,
            secondLargestModelRegisteredViewCount:
                geometry.mapping.secondLargestModelRegisteredViewCount
        )
    }
}

package struct PublishedOrientationSummary: Sendable, Equatable, Codable {
    package let status: CanonicalOrientationStatus
    package let openingDirection: CanonicalDirection?
    package let allowsViewOnlyUprightFlip: Bool

    package init(
        status: CanonicalOrientationStatus,
        openingDirection: CanonicalDirection?,
        allowsViewOnlyUprightFlip: Bool
    ) {
        self.status = status
        self.openingDirection = openingDirection
        self.allowsViewOnlyUprightFlip = allowsViewOnlyUprightFlip
    }

    package init(geometry: GeometryArtifact) {
        self.init(
            status: geometry.canonicalOrientation.status,
            openingDirection: geometry.canonicalOrientation.canonicalOpeningViewDirection,
            allowsViewOnlyUprightFlip: geometry.allowsViewOnlyUprightFlip
        )
    }
}

package struct PublishedAutoTunerSnapshot: Sendable, Equatable, Codable {
    package let memoryTier: String
    package let keyframeBudget: Int
    package let maximumImageDimension: Int
    package let colmapMaximumImageDimension: Int
    package let trainerIterationLimit: Int
    package let trainerMemoryBudgetBytes: Int64
    package let colmapMaximumFeatureCount: Int
    package let colmapMaximumMatchCount: Int
    package let geometryWorkerBudget: GeometryWorkerBudget

    package init(
        memoryTier: String,
        keyframeBudget: Int,
        maximumImageDimension: Int,
        colmapMaximumImageDimension: Int,
        trainerIterationLimit: Int,
        trainerMemoryBudgetBytes: Int64,
        colmapMaximumFeatureCount: Int,
        colmapMaximumMatchCount: Int,
        geometryWorkerBudget: GeometryWorkerBudget
    ) {
        self.memoryTier = memoryTier
        self.keyframeBudget = keyframeBudget
        self.maximumImageDimension = maximumImageDimension
        self.colmapMaximumImageDimension = colmapMaximumImageDimension
        self.trainerIterationLimit = trainerIterationLimit
        self.trainerMemoryBudgetBytes = trainerMemoryBudgetBytes
        self.colmapMaximumFeatureCount = colmapMaximumFeatureCount
        self.colmapMaximumMatchCount = colmapMaximumMatchCount
        self.geometryWorkerBudget = geometryWorkerBudget
    }

    package init(resolvedRunPlan plan: ResolvedRunPlan) {
        self.init(
            memoryTier: plan.memoryTier,
            keyframeBudget: plan.keyframeBudget,
            maximumImageDimension: plan.maximumImageDimension,
            colmapMaximumImageDimension: plan.colmapMaximumImageDimension,
            trainerIterationLimit: plan.trainerIterationLimit,
            trainerMemoryBudgetBytes: plan.trainerMemoryBudgetBytes,
            colmapMaximumFeatureCount: plan.colmapMaximumFeatureCount,
            colmapMaximumMatchCount: plan.colmapMaximumMatchCount,
            geometryWorkerBudget: plan.geometryWorkerBudget
        )
    }
}
