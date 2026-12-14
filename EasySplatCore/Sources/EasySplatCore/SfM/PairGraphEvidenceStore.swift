import CryptoKit
import Foundation

struct PairGraphPlanBinding: Codable, Sendable, Equatable {
    enum BackendBinding: Sendable, Equatable {
        case colmap
        case importedPoses
        case da3(modelIdentifier: String)
    }

    enum TemporalSchedule: Sendable, Equatable {
        case none
        case linear(offsets: [Int])
        case multiscale(offsets: [Int])
    }

    var backendBinding: BackendBinding
    var pairingPolicy: ResolvedPairingPolicy
    var temporalSchedule: TemporalSchedule
    var retrievalEngine: RetrievalEngine
    var retrievalCandidateCount: Int
    var retrievalNeighborCount: Int
    var retrievalQueryStride: Int
    var requiresCrossClipRetrieval: Bool
    var normalDescriptorMatcher: DescriptorMatcher
    var cameraInitializationRecipe: ColmapCameraInitializationRecipe
    var runSeed: UInt64

    var geometryBackend: SfmBackend {
        switch backendBinding {
        case .colmap: .colmap
        case .importedPoses: .importedPoses
        case .da3: .da3
        }
    }

    var modelIdentifier: String {
        switch backendBinding {
        case .colmap, .importedPoses: "none"
        case .da3(let id): id
        }
    }

    var temporalPairing: TemporalPairing {
        switch temporalSchedule {
        case .none: .none
        case .linear: .linear
        case .multiscale: .multiscale
        }
    }

    var temporalOffsets: [Int] {
        switch temporalSchedule {
        case .none: []
        case .linear(let offsets), .multiscale(let offsets): offsets
        }
    }

    private enum CodingKeys: String, CodingKey {
        case geometryBackend
        case modelIdentifier
        case pairingPolicy
        case temporalPairing
        case temporalOffsets
        case retrievalEngine
        case retrievalCandidateCount
        case retrievalNeighborCount
        case retrievalQueryStride
        case requiresCrossClipRetrieval
        case normalDescriptorMatcher
        case cameraInitializationRecipe
        case runSeed
    }

    var isStructurallyValid: Bool {
        let offsetsAreCanonical = temporalOffsets.allSatisfy { $0 > 0 }
            && temporalOffsets == temporalOffsets.sorted()
            && Set(temporalOffsets).count == temporalOffsets.count
        let temporalPolicyIsCoherent = switch temporalSchedule {
        case .none: true
        case .linear(let offsets), .multiscale(let offsets): !offsets.isEmpty
        }
        let backendIsCoherent = switch backendBinding {
        case .colmap, .importedPoses: true
        case .da3(let id): id == "DA3-BASE" || id == "DA3-SMALL"
        }
        let supportsCrossClipRetrieval = pairingPolicy != .unorderedRetrieval
        let recipeValid = cameraInitializationRecipe == .colmapAutomatic
            || cameraInitializationRecipe == .sharedOpenCVFisheyeEquidistantDiagonal150V1
            || (geometryBackend == .importedPoses && cameraInitializationRecipe == .importedSeedPerImageV1)
        return backendIsCoherent
            && offsetsAreCanonical
            && temporalPolicyIsCoherent
            && retrievalCandidateCount > 0
            && retrievalNeighborCount > 0
            && retrievalNeighborCount <= retrievalCandidateCount
            && retrievalQueryStride > 0
            && normalDescriptorMatcher == .faiss
            && recipeValid
            && runSeed <= UInt64(Int32.max)
            && (!requiresCrossClipRetrieval || (supportsCrossClipRetrieval && temporalPairing != .none))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawBackend = try container.decode(SfmBackend.self, forKey: .geometryBackend)
        let rawModelIdentifier = try container.decode(String.self, forKey: .modelIdentifier)
        switch (rawBackend, rawModelIdentifier) {
        case (.colmap, "none"):
            backendBinding = .colmap
        case (.importedPoses, "none"):
            backendBinding = .importedPoses
        case (.da3, "DA3-BASE"), (.da3, "DA3-SMALL"):
            backendBinding = .da3(modelIdentifier: rawModelIdentifier)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .modelIdentifier,
                in: container,
                debugDescription: "modelIdentifier \(rawModelIdentifier) is incompatible with backend \(rawBackend.rawValue)."
            )
        }
        let rawTemporalPairing = try container.decode(TemporalPairing.self, forKey: .temporalPairing)
        let rawTemporalOffsets = try container.decode([Int].self, forKey: .temporalOffsets)
        switch rawTemporalPairing {
        case .none:
            guard rawTemporalOffsets.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .temporalOffsets,
                    in: container,
                    debugDescription: "temporalOffsets must be empty when temporalPairing is none."
                )
            }
            temporalSchedule = .none
        case .linear:
            guard !rawTemporalOffsets.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .temporalOffsets,
                    in: container,
                    debugDescription: "temporalOffsets must be non-empty when temporalPairing is linear."
                )
            }
            temporalSchedule = .linear(offsets: rawTemporalOffsets)
        case .multiscale:
            guard !rawTemporalOffsets.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .temporalOffsets,
                    in: container,
                    debugDescription: "temporalOffsets must be non-empty when temporalPairing is multiscale."
                )
            }
            temporalSchedule = .multiscale(offsets: rawTemporalOffsets)
        }
        pairingPolicy = try container.decode(ResolvedPairingPolicy.self, forKey: .pairingPolicy)
        retrievalEngine = try container.decode(RetrievalEngine.self, forKey: .retrievalEngine)
        retrievalCandidateCount = try container.decode(Int.self, forKey: .retrievalCandidateCount)
        retrievalNeighborCount = try container.decode(Int.self, forKey: .retrievalNeighborCount)
        retrievalQueryStride = try container.decode(Int.self, forKey: .retrievalQueryStride)
        requiresCrossClipRetrieval = try container.decode(Bool.self, forKey: .requiresCrossClipRetrieval)
        normalDescriptorMatcher = try container.decode(DescriptorMatcher.self, forKey: .normalDescriptorMatcher)
        cameraInitializationRecipe = try container.decode(ColmapCameraInitializationRecipe.self, forKey: .cameraInitializationRecipe)
        runSeed = try container.decode(UInt64.self, forKey: .runSeed)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(geometryBackend, forKey: .geometryBackend)
        try container.encode(modelIdentifier, forKey: .modelIdentifier)
        try container.encode(pairingPolicy, forKey: .pairingPolicy)
        try container.encode(temporalPairing, forKey: .temporalPairing)
        try container.encode(temporalOffsets, forKey: .temporalOffsets)
        try container.encode(retrievalEngine, forKey: .retrievalEngine)
        try container.encode(retrievalCandidateCount, forKey: .retrievalCandidateCount)
        try container.encode(retrievalNeighborCount, forKey: .retrievalNeighborCount)
        try container.encode(retrievalQueryStride, forKey: .retrievalQueryStride)
        try container.encode(requiresCrossClipRetrieval, forKey: .requiresCrossClipRetrieval)
        try container.encode(normalDescriptorMatcher, forKey: .normalDescriptorMatcher)
        try container.encode(cameraInitializationRecipe, forKey: .cameraInitializationRecipe)
        try container.encode(runSeed, forKey: .runSeed)
    }

    init(_ plan: ResolvedRunPlan) {
        switch plan.geometryBackend {
        case .colmap:
            backendBinding = .colmap
        case .importedPoses:
            backendBinding = .importedPoses
        case .da3:
            backendBinding = .da3(modelIdentifier: plan.modelIdentifier)
        }
        pairingPolicy = plan.pairingPolicy
        switch plan.temporalPairing {
        case .none:
            temporalSchedule = .none
        case .linear:
            temporalSchedule = .linear(offsets: plan.temporalOffsets)
        case .multiscale:
            temporalSchedule = .multiscale(offsets: plan.temporalOffsets)
        }
        retrievalEngine = plan.retrievalEngine
        retrievalCandidateCount = plan.retrievalCandidateCount
        retrievalNeighborCount = plan.retrievalNeighborCount
        retrievalQueryStride = plan.retrievalQueryStride
        requiresCrossClipRetrieval = plan.requiresCrossClipRetrieval
        normalDescriptorMatcher = plan.normalDescriptorMatcher
        cameraInitializationRecipe = plan.cameraInitializationRecipe
        runSeed = plan.runSeed
    }

#if DEBUG
    static func testingDefault(pairingPolicy: ResolvedPairingPolicy) -> PairGraphPlanBinding {
        PairGraphPlanBinding(
            backendBinding: .colmap,
            pairingPolicy: pairingPolicy,
            temporalSchedule: .none,
            retrievalEngine: .localSiftVocabularyV2,
            retrievalCandidateCount: 20,
            retrievalNeighborCount: 8,
            retrievalQueryStride: 1,
            requiresCrossClipRetrieval: false,
            normalDescriptorMatcher: .faiss,
            cameraInitializationRecipe: .colmapAutomatic,
            runSeed: 42
        )
    }

    private init(
        backendBinding: BackendBinding,
        pairingPolicy: ResolvedPairingPolicy,
        temporalSchedule: TemporalSchedule,
        retrievalEngine: RetrievalEngine,
        retrievalCandidateCount: Int,
        retrievalNeighborCount: Int,
        retrievalQueryStride: Int,
        requiresCrossClipRetrieval: Bool,
        normalDescriptorMatcher: DescriptorMatcher,
        cameraInitializationRecipe: ColmapCameraInitializationRecipe,
        runSeed: UInt64
    ) {
        self.backendBinding = backendBinding
        self.pairingPolicy = pairingPolicy
        self.temporalSchedule = temporalSchedule
        self.retrievalEngine = retrievalEngine
        self.retrievalCandidateCount = retrievalCandidateCount
        self.retrievalNeighborCount = retrievalNeighborCount
        self.retrievalQueryStride = retrievalQueryStride
        self.requiresCrossClipRetrieval = requiresCrossClipRetrieval
        self.normalDescriptorMatcher = normalDescriptorMatcher
        self.cameraInitializationRecipe = cameraInitializationRecipe
        self.runSeed = runSeed
    }
#endif
}

enum PairGraphRetrievalCandidatePolicy: String, Codable, Sendable, Equatable {
    case crossGroupV1
}

enum PairGraphRetrievalQueryStatus: String, Codable, Sendable, Equatable {
    case ranked
    case noRankedNeighbors
}

struct PairGraphRetrievalQueryOutcome: Codable, Sendable, Equatable {
    enum Outcome: Sendable, Equatable {
        case noRankedNeighbors
        case ranked(neighbors: [String])
    }

    var queryImageName: String
    var outcome: Outcome

    var status: PairGraphRetrievalQueryStatus {
        switch outcome {
        case .noRankedNeighbors: .noRankedNeighbors
        case .ranked: .ranked
        }
    }

    var rankedNeighborImageNames: [String] {
        switch outcome {
        case .noRankedNeighbors: []
        case .ranked(let neighbors): neighbors
        }
    }

    private enum CodingKeys: String, CodingKey {
        case queryImageName
        case status
        case rankedNeighborImageNames
    }

    init(queryImageName: String, outcome: Outcome) {
        self.queryImageName = queryImageName
        self.outcome = outcome
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        queryImageName = try container.decode(String.self, forKey: .queryImageName)
        let status = try container.decode(PairGraphRetrievalQueryStatus.self, forKey: .status)
        let neighbors = try container.decode([String].self, forKey: .rankedNeighborImageNames)
        switch status {
        case .noRankedNeighbors:
            guard neighbors.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .rankedNeighborImageNames,
                    in: container,
                    debugDescription: "noRankedNeighbors outcome must have no ranked neighbors."
                )
            }
            outcome = .noRankedNeighbors
        case .ranked:
            guard !neighbors.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .rankedNeighborImageNames,
                    in: container,
                    debugDescription: "ranked outcome must have at least one ranked neighbor."
                )
            }
            outcome = .ranked(neighbors: neighbors)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(queryImageName, forKey: .queryImageName)
        try container.encode(status, forKey: .status)
        try container.encode(rankedNeighborImageNames, forKey: .rankedNeighborImageNames)
    }
}

struct PairGraphRetrievalAttemptEvidence: Codable, Sendable, Equatable {
    enum CandidateConstraint: Sendable, Equatable {
        case unconstrained
        case crossGroupV1(imageGroupListDigest: String, imageGroupLines: [String])
    }

    var engine: RetrievalEngine
    var queryImageNames: [String]
    var queryStride: Int
    var candidateCount: Int
    var returnedNeighborCount: Int
    var minimumFrameSeparation: Int
    var candidateConstraint: CandidateConstraint
    var queryOutcomes: [PairGraphRetrievalQueryOutcome]
    var directedPairLines: [String]
    var outputDigest: String

    var candidatePolicy: PairGraphRetrievalCandidatePolicy? {
        switch candidateConstraint {
        case .unconstrained: nil
        case .crossGroupV1: .crossGroupV1
        }
    }

    var imageGroupListDigest: String? {
        switch candidateConstraint {
        case .unconstrained: nil
        case .crossGroupV1(let digest, _): digest
        }
    }

    var imageGroupLines: [String]? {
        switch candidateConstraint {
        case .unconstrained: nil
        case .crossGroupV1(_, let lines): lines
        }
    }

    private enum CodingKeys: String, CodingKey {
        case engine
        case queryImageNames
        case queryStride
        case candidateCount
        case returnedNeighborCount
        case minimumFrameSeparation
        case candidatePolicy
        case imageGroupListDigest
        case imageGroupLines
        case queryOutcomes
        case directedPairLines
        case outputDigest
    }

    init(
        engine: RetrievalEngine,
        queryImageNames: [String],
        queryStride: Int,
        candidateCount: Int,
        returnedNeighborCount: Int,
        minimumFrameSeparation: Int,
        candidateConstraint: CandidateConstraint = .unconstrained,
        queryOutcomes: [PairGraphRetrievalQueryOutcome],
        directedPairLines: [String]
    ) {
        self.engine = engine
        self.queryImageNames = queryImageNames
        self.queryStride = queryStride
        self.candidateCount = candidateCount
        self.returnedNeighborCount = returnedNeighborCount
        self.minimumFrameSeparation = minimumFrameSeparation
        self.candidateConstraint = candidateConstraint
        self.queryOutcomes = queryOutcomes
        self.directedPairLines = directedPairLines
        outputDigest = ""
        outputDigest = PairGraphEvidenceStore.retrievalOutputDigest(self)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        engine = try container.decode(RetrievalEngine.self, forKey: .engine)
        queryImageNames = try container.decode([String].self, forKey: .queryImageNames)
        queryStride = try container.decode(Int.self, forKey: .queryStride)
        candidateCount = try container.decode(Int.self, forKey: .candidateCount)
        returnedNeighborCount = try container.decode(Int.self, forKey: .returnedNeighborCount)
        minimumFrameSeparation = try container.decode(Int.self, forKey: .minimumFrameSeparation)
        let policy = try container.decodeIfPresent(PairGraphRetrievalCandidatePolicy.self, forKey: .candidatePolicy)
        let digest = try container.decodeIfPresent(String.self, forKey: .imageGroupListDigest)
        let lines = try container.decodeIfPresent([String].self, forKey: .imageGroupLines)
        switch (policy, digest, lines) {
        case (nil, nil, nil):
            candidateConstraint = .unconstrained
        case let (.crossGroupV1?, digest?, lines?):
            candidateConstraint = .crossGroupV1(imageGroupListDigest: digest, imageGroupLines: lines)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .candidatePolicy,
                in: container,
                debugDescription: "candidatePolicy, imageGroupListDigest, and imageGroupLines must either all be nil or all be present for crossGroupV1."
            )
        }
        queryOutcomes = try container.decode([PairGraphRetrievalQueryOutcome].self, forKey: .queryOutcomes)
        directedPairLines = try container.decode([String].self, forKey: .directedPairLines)
        outputDigest = try container.decode(String.self, forKey: .outputDigest)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(engine, forKey: .engine)
        try container.encode(queryImageNames, forKey: .queryImageNames)
        try container.encode(queryStride, forKey: .queryStride)
        try container.encode(candidateCount, forKey: .candidateCount)
        try container.encode(returnedNeighborCount, forKey: .returnedNeighborCount)
        try container.encode(minimumFrameSeparation, forKey: .minimumFrameSeparation)
        switch candidateConstraint {
        case .unconstrained:
            break
        case let .crossGroupV1(digest, lines):
            try container.encode(PairGraphRetrievalCandidatePolicy.crossGroupV1, forKey: .candidatePolicy)
            try container.encode(digest, forKey: .imageGroupListDigest)
            try container.encode(lines, forKey: .imageGroupLines)
        }
        try container.encode(queryOutcomes, forKey: .queryOutcomes)
        try container.encode(directedPairLines, forKey: .directedPairLines)
        try container.encode(outputDigest, forKey: .outputDigest)
    }
}

struct PairGraphAttemptEvidence: Codable, Sendable, Equatable {
    enum RetrievalState: Sendable, Equatable {
        case none
        case prepared(PairGraphRetrievalAttemptEvidence)
        case executed(PairGraphRetrievalAttemptEvidence)
    }

    var artifact: PairMatchingAttemptArtifact
    var scheduledPairs: [ColmapScheduledPair]
    var retrievalState: RetrievalState

    var retrieval: PairGraphRetrievalAttemptEvidence? {
        switch retrievalState {
        case .none: nil
        case .prepared(let evidence), .executed(let evidence): evidence
        }
    }

    var retrievalWasExecuted: Bool {
        if case .executed = retrievalState { true } else { false }
    }

    private enum CodingKeys: String, CodingKey {
        case artifact
        case scheduledPairs
        case retrieval
        case retrievalWasExecuted
    }

    init(
        artifact: PairMatchingAttemptArtifact,
        scheduledPairs: [ColmapScheduledPair],
        retrievalState: RetrievalState = .none
    ) {
        self.artifact = artifact
        self.scheduledPairs = scheduledPairs
        self.retrievalState = retrievalState
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        artifact = try container.decode(PairMatchingAttemptArtifact.self, forKey: .artifact)
        scheduledPairs = try container.decode([ColmapScheduledPair].self, forKey: .scheduledPairs)
        let retrieval = try container.decodeIfPresent(PairGraphRetrievalAttemptEvidence.self, forKey: .retrieval)
        let retrievalWasExecuted = try container.decode(Bool.self, forKey: .retrievalWasExecuted)
        switch (retrieval, retrievalWasExecuted) {
        case (nil, false):
            retrievalState = .none
        case let (evidence?, false):
            retrievalState = .prepared(evidence)
        case let (evidence?, true):
            retrievalState = .executed(evidence)
        case (nil, true):
            throw DecodingError.dataCorruptedError(
                forKey: .retrievalWasExecuted,
                in: container,
                debugDescription: "retrievalWasExecuted cannot be true when retrieval is nil."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(artifact, forKey: .artifact)
        try container.encode(scheduledPairs, forKey: .scheduledPairs)
        try container.encodeIfPresent(retrieval, forKey: .retrieval)
        try container.encode(retrievalWasExecuted, forKey: .retrievalWasExecuted)
    }
}

struct PersistedColmapPairGraphInspection: Codable, Sendable, Equatable {
    var localPairCount: Int
    var retrievalPairCount: Int
    var loopRevisitPairCount: Int
    var descriptorlessViewCount: Int
    var componentViewCounts: [Int]
    var articulationViewCount: Int
    var biconnectedBlockCount: Int
    var largestBiconnectedBlockViewCount: Int
    var secondLargestBiconnectedBlockViewCount: Int
    var degreeP10: Int
    var degreeMedian: Int
    var degreeP90: Int
    var featureDatabaseDigest: String
    var matchingDatabaseDigest: String
    var attemptedPairs: [ColmapScheduledPair]
    var rawMatchedPairs: [ColmapScheduledPair]
    var spatiallyVerifiedPairs: [ColmapScheduledPair]

    var scheduledPairCount: Int { localPairCount + retrievalPairCount + loopRevisitPairCount }
    var attemptedPairCount: Int { attemptedPairs.count }
    var rawMatchedPairCount: Int { rawMatchedPairs.count }
    var spatiallyVerifiedPairCount: Int { spatiallyVerifiedPairs.count }
    var connectedComponentCount: Int { componentViewCounts.count }
    var isolatedViewCount: Int { componentViewCounts.count { $0 == 1 } }

    private enum CodingKeys: String, CodingKey {
        case scheduledPairCount
        case attemptedPairCount
        case rawMatchedPairCount
        case spatiallyVerifiedPairCount
        case localPairCount
        case retrievalPairCount
        case loopRevisitPairCount
        case connectedComponentCount
        case isolatedViewCount
        case descriptorlessViewCount
        case componentViewCounts
        case articulationViewCount
        case biconnectedBlockCount
        case largestBiconnectedBlockViewCount
        case secondLargestBiconnectedBlockViewCount
        case degreeP10
        case degreeMedian
        case degreeP90
        case featureDatabaseDigest
        case matchingDatabaseDigest
        case attemptedPairs
        case rawMatchedPairs
        case spatiallyVerifiedPairs
    }

    init(_ inspection: ColmapPairGraphInspection) {
        localPairCount = inspection.localPairCount
        retrievalPairCount = inspection.retrievalPairCount
        loopRevisitPairCount = inspection.loopRevisitPairCount
        descriptorlessViewCount = inspection.descriptorlessViewCount
        componentViewCounts = inspection.verifiedGraph.components.map(\.count).sorted(by: >)
        articulationViewCount = inspection.articulationViewCount
        biconnectedBlockCount = inspection.biconnectedBlockCount
        largestBiconnectedBlockViewCount = inspection.largestBiconnectedBlockViewCount
        secondLargestBiconnectedBlockViewCount = inspection.secondLargestBiconnectedBlockViewCount
        degreeP10 = inspection.degreeP10
        degreeMedian = inspection.degreeMedian
        degreeP90 = inspection.degreeP90
        featureDatabaseDigest = inspection.featureDatabaseDigest
        matchingDatabaseDigest = inspection.matchingDatabaseDigest
        attemptedPairs = inspection.attemptedPairs
        rawMatchedPairs = inspection.rawMatchedPairs
        spatiallyVerifiedPairs = inspection.verifiedGraph.verifiedPairs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        localPairCount = try container.decode(Int.self, forKey: .localPairCount)
        retrievalPairCount = try container.decode(Int.self, forKey: .retrievalPairCount)
        loopRevisitPairCount = try container.decode(Int.self, forKey: .loopRevisitPairCount)
        descriptorlessViewCount = try container.decode(Int.self, forKey: .descriptorlessViewCount)
        componentViewCounts = try container.decode([Int].self, forKey: .componentViewCounts)
        articulationViewCount = try container.decode(Int.self, forKey: .articulationViewCount)
        biconnectedBlockCount = try container.decode(Int.self, forKey: .biconnectedBlockCount)
        largestBiconnectedBlockViewCount = try container.decode(Int.self, forKey: .largestBiconnectedBlockViewCount)
        secondLargestBiconnectedBlockViewCount = try container.decode(Int.self, forKey: .secondLargestBiconnectedBlockViewCount)
        degreeP10 = try container.decode(Int.self, forKey: .degreeP10)
        degreeMedian = try container.decode(Int.self, forKey: .degreeMedian)
        degreeP90 = try container.decode(Int.self, forKey: .degreeP90)
        featureDatabaseDigest = try container.decode(String.self, forKey: .featureDatabaseDigest)
        matchingDatabaseDigest = try container.decode(String.self, forKey: .matchingDatabaseDigest)
        attemptedPairs = try container.decode([ColmapScheduledPair].self, forKey: .attemptedPairs)
        rawMatchedPairs = try container.decode([ColmapScheduledPair].self, forKey: .rawMatchedPairs)
        spatiallyVerifiedPairs = try container.decode([ColmapScheduledPair].self, forKey: .spatiallyVerifiedPairs)

        let decodedScheduled = try container.decode(Int.self, forKey: .scheduledPairCount)
        let decodedAttempted = try container.decode(Int.self, forKey: .attemptedPairCount)
        let decodedRaw = try container.decode(Int.self, forKey: .rawMatchedPairCount)
        let decodedVerified = try container.decode(Int.self, forKey: .spatiallyVerifiedPairCount)
        let decodedComponents = try container.decode(Int.self, forKey: .connectedComponentCount)
        let decodedIsolated = try container.decode(Int.self, forKey: .isolatedViewCount)
        guard decodedScheduled == scheduledPairCount,
              decodedAttempted == attemptedPairCount,
              decodedRaw == rawMatchedPairCount,
              decodedVerified == spatiallyVerifiedPairCount,
              decodedComponents == connectedComponentCount,
              decodedIsolated == isolatedViewCount else {
            throw DecodingError.dataCorruptedError(
                forKey: .scheduledPairCount,
                in: container,
                debugDescription: "Persisted pair-graph inspection counts do not match canonical collections."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scheduledPairCount, forKey: .scheduledPairCount)
        try container.encode(attemptedPairCount, forKey: .attemptedPairCount)
        try container.encode(rawMatchedPairCount, forKey: .rawMatchedPairCount)
        try container.encode(spatiallyVerifiedPairCount, forKey: .spatiallyVerifiedPairCount)
        try container.encode(localPairCount, forKey: .localPairCount)
        try container.encode(retrievalPairCount, forKey: .retrievalPairCount)
        try container.encode(loopRevisitPairCount, forKey: .loopRevisitPairCount)
        try container.encode(connectedComponentCount, forKey: .connectedComponentCount)
        try container.encode(isolatedViewCount, forKey: .isolatedViewCount)
        try container.encode(descriptorlessViewCount, forKey: .descriptorlessViewCount)
        try container.encode(componentViewCounts, forKey: .componentViewCounts)
        try container.encode(articulationViewCount, forKey: .articulationViewCount)
        try container.encode(biconnectedBlockCount, forKey: .biconnectedBlockCount)
        try container.encode(largestBiconnectedBlockViewCount, forKey: .largestBiconnectedBlockViewCount)
        try container.encode(secondLargestBiconnectedBlockViewCount, forKey: .secondLargestBiconnectedBlockViewCount)
        try container.encode(degreeP10, forKey: .degreeP10)
        try container.encode(degreeMedian, forKey: .degreeMedian)
        try container.encode(degreeP90, forKey: .degreeP90)
        try container.encode(featureDatabaseDigest, forKey: .featureDatabaseDigest)
        try container.encode(matchingDatabaseDigest, forKey: .matchingDatabaseDigest)
        try container.encode(attemptedPairs, forKey: .attemptedPairs)
        try container.encode(rawMatchedPairs, forKey: .rawMatchedPairs)
        try container.encode(spatiallyVerifiedPairs, forKey: .spatiallyVerifiedPairs)
    }
}

struct PairGraphEvidence: Codable, Sendable, Equatable {
    // TODO: schemaVersion 20... please let this be the last bump before v1
    static let currentSchemaVersion = 20

    var schemaVersion: Int
    var selectedFramesDigest: String
    var imageNames: [String]
    var pairingPolicy: ResolvedPairingPolicy
    var planBinding: PairGraphPlanBinding
    var attempts: [PairGraphAttemptEvidence]
    var acceptedInspection: PersistedColmapPairGraphInspection
    var matchingDurationSeconds: Double
    var fallbackReasons: [String]

    var acceptedAttemptNumber: Int { attempts.count }
    var retrievalWasScheduled: Bool {
        PairGraphRetrievalScheduling.isRequired(
            pairingPolicy: pairingPolicy,
            selectedFrameCount: imageNames.count,
            requiresCrossClipRetrieval: planBinding.requiresCrossClipRetrieval
        )
    }
    var usedLocalVocabularyRetrieval: Bool { attempts.last?.retrieval != nil }
    var pairListDigest: String { Self.digest(of: attempts.last?.scheduledPairs ?? []) }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case selectedFramesDigest
        case imageNames
        case pairingPolicy
        case planBinding
        case attempts
        case acceptedAttemptNumber
        case acceptedInspection
        case retrievalWasScheduled
        case usedLocalVocabularyRetrieval
        case pairListDigest
        case matchingDurationSeconds
        case fallbackReasons
    }

    init(
        selectedFramesDigest: String,
        imageNames: [String],
        pairingPolicy: ResolvedPairingPolicy = .orderedContinuous,
        planBinding: PairGraphPlanBinding,
        attempts: [PairGraphAttemptEvidence],
        acceptedInspection: ColmapPairGraphInspection,
        matchingDurationSeconds: Double,
        fallbackReasons: [String]
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.selectedFramesDigest = selectedFramesDigest
        self.imageNames = imageNames
        self.pairingPolicy = pairingPolicy
        self.planBinding = planBinding
        self.attempts = attempts
        self.acceptedInspection = PersistedColmapPairGraphInspection(acceptedInspection)
        self.matchingDurationSeconds = matchingDurationSeconds
        self.fallbackReasons = fallbackReasons
    }

#if DEBUG
    init(
        selectedFramesDigest: String,
        imageNames: [String],
        pairingPolicy: ResolvedPairingPolicy = .orderedContinuous,
        attempts: [PairGraphAttemptEvidence],
        acceptedInspection: ColmapPairGraphInspection,
        matchingDurationSeconds: Double,
        fallbackReasons: [String]
    ) {
        self.init(
            selectedFramesDigest: selectedFramesDigest,
            imageNames: imageNames,
            pairingPolicy: pairingPolicy,
            planBinding: .testingDefault(pairingPolicy: pairingPolicy),
            attempts: attempts,
            acceptedInspection: acceptedInspection,
            matchingDurationSeconds: matchingDurationSeconds,
            fallbackReasons: fallbackReasons
        )
    }
#endif

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        selectedFramesDigest = try container.decode(String.self, forKey: .selectedFramesDigest)
        imageNames = try container.decode([String].self, forKey: .imageNames)
        pairingPolicy = try container.decode(ResolvedPairingPolicy.self, forKey: .pairingPolicy)
        planBinding = try container.decode(PairGraphPlanBinding.self, forKey: .planBinding)
        attempts = try container.decode([PairGraphAttemptEvidence].self, forKey: .attempts)
        acceptedInspection = try container.decode(PersistedColmapPairGraphInspection.self, forKey: .acceptedInspection)
        matchingDurationSeconds = try container.decode(Double.self, forKey: .matchingDurationSeconds)
        fallbackReasons = try container.decode([String].self, forKey: .fallbackReasons)

        let decodedAttemptNumber = try container.decode(Int.self, forKey: .acceptedAttemptNumber)
        let decodedScheduled = try container.decode(Bool.self, forKey: .retrievalWasScheduled)
        let decodedUsedRetrieval = try container.decode(Bool.self, forKey: .usedLocalVocabularyRetrieval)
        let decodedPairListDigest = try container.decode(String.self, forKey: .pairListDigest)
        guard decodedAttemptNumber == acceptedAttemptNumber,
              decodedScheduled == retrievalWasScheduled,
              decodedUsedRetrieval == usedLocalVocabularyRetrieval,
              decodedPairListDigest == pairListDigest else {
            throw DecodingError.dataCorruptedError(
                forKey: .acceptedAttemptNumber,
                in: container,
                debugDescription: "Persisted pair-graph evidence summary fields do not match canonical state."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(selectedFramesDigest, forKey: .selectedFramesDigest)
        try container.encode(imageNames, forKey: .imageNames)
        try container.encode(pairingPolicy, forKey: .pairingPolicy)
        try container.encode(planBinding, forKey: .planBinding)
        try container.encode(attempts, forKey: .attempts)
        try container.encode(acceptedAttemptNumber, forKey: .acceptedAttemptNumber)
        try container.encode(acceptedInspection, forKey: .acceptedInspection)
        try container.encode(retrievalWasScheduled, forKey: .retrievalWasScheduled)
        try container.encode(usedLocalVocabularyRetrieval, forKey: .usedLocalVocabularyRetrieval)
        try container.encode(pairListDigest, forKey: .pairListDigest)
        try container.encode(matchingDurationSeconds, forKey: .matchingDurationSeconds)
        try container.encode(fallbackReasons, forKey: .fallbackReasons)
    }

    func pairGraphMeasurement() throws -> PairGraphMeasurement {
        try PairGraphEvidenceStore.validate(self)
        return uncheckedPairGraphMeasurement()
    }

    fileprivate func uncheckedPairGraphMeasurement() -> PairGraphMeasurement {
        PairGraphMeasurement(
            pairingPolicy: pairingPolicy,
            scheduledPairCount: acceptedInspection.scheduledPairCount,
            attemptedPairCount: acceptedInspection.attemptedPairCount,
            rawMatchedPairCount: acceptedInspection.rawMatchedPairCount,
            spatiallyVerifiedPairCount: acceptedInspection.spatiallyVerifiedPairCount,
            localPairCount: acceptedInspection.localPairCount,
            retrievalPairCount: acceptedInspection.retrievalPairCount,
            loopRevisitPairCount: acceptedInspection.loopRevisitPairCount,
            connectedComponentCount: acceptedInspection.connectedComponentCount,
            isolatedViewCount: acceptedInspection.isolatedViewCount,
            descriptorlessViewCount: acceptedInspection.descriptorlessViewCount,
            componentViewCounts: acceptedInspection.componentViewCounts,
            articulationViewCount: acceptedInspection.articulationViewCount,
            biconnectedBlockCount: acceptedInspection.biconnectedBlockCount,
            largestBiconnectedBlockViewCount: acceptedInspection.largestBiconnectedBlockViewCount,
            secondLargestBiconnectedBlockViewCount: acceptedInspection.secondLargestBiconnectedBlockViewCount,
            degreeP10: acceptedInspection.degreeP10,
            degreeMedian: acceptedInspection.degreeMedian,
            degreeP90: acceptedInspection.degreeP90,
            matcherAttempts: attempts.map(\.artifact),
            pairListDigest: pairListDigest,
            featureDatabaseDigest: acceptedInspection.featureDatabaseDigest,
            matchingDatabaseDigest: acceptedInspection.matchingDatabaseDigest,
            matchingDurationSeconds: matchingDurationSeconds
        )
    }

    func pairGraphArtifact() throws -> PairGraphArtifact {
        .measured(
            try pairGraphMeasurement(),
            requiresCrossClipRetrieval: planBinding.requiresCrossClipRetrieval,
            retrievalWasScheduled: retrievalWasScheduled,
            usedLocalVocabularyRetrieval: usedLocalVocabularyRetrieval
        )
    }

    func mapperWorkerInvocationContext() throws -> ColmapMapperWorkerInvocationContext {
        try PairGraphEvidenceStore.validate(self)
        guard let acceptedAttempt = attempts.last else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        return ColmapMapperWorkerInvocationContext(
            pairGraphAttemptOrdinal: acceptedAttemptNumber,
            pairListDigest: pairListDigest,
            descriptorMatcher: acceptedAttempt.artifact.matcher,
            matchingDatabaseDigest: acceptedInspection.matchingDatabaseDigest
        )
    }

    func restoredPairPlan() throws -> ColmapPairPlan {
        try PairGraphEvidenceStore.validate(self)
        guard let acceptedAttempt = attempts.last else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        return try ColmapPairPlan.persisted(imageNames: imageNames, scheduledPairs: acceptedAttempt.scheduledPairs)
    }

    var admittedViewCount: Int? {
        PairGraphConnectivityPolicy.admissibleDominantViewCount(
            totalViewCount: imageNames.count,
            componentViewCounts: acceptedInspection.componentViewCounts,
            connectedComponentCount: acceptedInspection.connectedComponentCount,
            isolatedViewCount: acceptedInspection.isolatedViewCount,
            descriptorlessViewCount: acceptedInspection.descriptorlessViewCount
        )
    }

    func dominantComponentImageNames() -> Set<String>? {
        let expectedDominant = acceptedInspection.componentViewCounts.first ?? 0
        guard expectedDominant >= 2, expectedDominant < imageNames.count else { return nil }
        var adjacency: [String: Set<String>] = [:]
        for pair in acceptedInspection.spatiallyVerifiedPairs {
            adjacency[pair.firstImageName, default: []].insert(pair.secondImageName)
            adjacency[pair.secondImageName, default: []].insert(pair.firstImageName)
        }
        var visited: Set<String> = []
        var dominant: Set<String> = []
        for imageName in imageNames where !visited.contains(imageName) {
            visited.insert(imageName)
            var component: Set<String> = [imageName]
            var pending = [imageName]
            while let current = pending.popLast() {
                for neighbor in adjacency[current, default: []] where visited.insert(neighbor).inserted {
                    component.insert(neighbor)
                    pending.append(neighbor)
                }
            }
            if component.count > dominant.count { dominant = component }
        }
        return dominant.count == expectedDominant ? dominant : nil
    }

    static func digest(of pairs: [ColmapScheduledPair]) -> String {
        let data = pairs.isEmpty ? Data() : Data((pairs.map(\.line).joined(separator: "\n") + "\n").utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum PairGraphEvidenceStore {
    static let maximumBytes = 64 * 1_024 * 1_024

    static func load(from url: URL, projectPaths: ProjectPaths) throws -> PairGraphEvidence {
        try load(data: readEvidenceData(from: url, projectPaths: projectPaths))
    }

    static func load(data: Data) throws -> PairGraphEvidence {
        let evidence = try decodeUnchecked(data: data)
        try validate(evidence)
        return evidence
    }

    private static func decodeUnchecked(data: Data) throws -> PairGraphEvidence {
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        let evidence: PairGraphEvidence
        do {
            evidence = try JSONDecoder().decode(PairGraphEvidence.self, from: data)
        } catch {
            if let envelope = try? JSONDecoder().decode(SchemaEnvelope.self, from: data),
               envelope.schemaVersion != PairGraphEvidence.currentSchemaVersion {
                throw PairGraphEvidenceStoreError.invalidSchema(envelope.schemaVersion)
            }
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        guard evidence.schemaVersion == PairGraphEvidence.currentSchemaVersion else {
            throw PairGraphEvidenceStoreError.invalidSchema(evidence.schemaVersion)
        }
        return evidence
    }

    static func loadVerifiedDa3Refinement(
        from url: URL,
        expectedImageNames: [String],
        expectedPlanBinding: PairGraphPlanBinding,
        expectedPairPlan: ColmapPairPlan,
        databaseURL: URL,
        projectPaths: ProjectPaths
    ) throws -> PairGraphEvidence {
        try loadVerifiedEvidence(
            data: readEvidenceData(from: url, projectPaths: projectPaths),
            expectedImageNames: expectedImageNames,
            databaseURL: databaseURL,
            projectPaths: projectPaths
        ) {
            try validateDa3Refinement($0, expectedPlanBinding: expectedPlanBinding, expectedPairPlan: expectedPairPlan)
        }
    }

    static func saveDa3Refinement(
        _ evidence: PairGraphEvidence,
        expectedPlanBinding: PairGraphPlanBinding,
        expectedPairPlan: ColmapPairPlan,
        to url: URL,
        projectPaths: ProjectPaths
    ) throws {
        try writeValidated(evidence, to: url, projectPaths: projectPaths) {
            try validateDa3Refinement($0, expectedPlanBinding: expectedPlanBinding, expectedPairPlan: expectedPairPlan)
        }
    }

    static func validateDa3Refinement(
        _ evidence: PairGraphEvidence,
        expectedPlanBinding: PairGraphPlanBinding,
        expectedPairPlan: ColmapPairPlan
    ) throws {
        guard evidence.schemaVersion == PairGraphEvidence.currentSchemaVersion,
              evidence.planBinding == expectedPlanBinding,
              evidence.planBinding.geometryBackend == .da3,
              expectedPairPlan.imageNames == evidence.imageNames,
              !evidence.retrievalWasScheduled,
              !evidence.usedLocalVocabularyRetrieval,
              evidence.attempts.allSatisfy({
                  $0.retrieval == nil && !$0.retrievalWasExecuted && $0.scheduledPairs == expectedPairPlan.pairs
              }),
              evidence.pairListDigest == expectedPairPlan.sha256 else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try validateCommon(evidence)
    }

    static func validateDa3WorkerExecution(
        _ evidence: PairGraphEvidence,
        expectedPlanBinding: PairGraphPlanBinding,
        expectedPairPlan: ColmapPairPlan,
        workerExecution: GeometryWorkerExecutionArtifact
    ) throws {
        try validateDa3Refinement(evidence, expectedPlanBinding: expectedPlanBinding, expectedPairPlan: expectedPairPlan)
        let invocations = workerExecution.matchingInvocations
        guard invocations.count == evidence.attempts.count,
              workerExecution.vocabularyRetrievalInvocations.isEmpty,
              workerExecution.rejectedVocabularyRetrievalInvocations.isEmpty else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        for (index, (attempt, invocation)) in zip(evidence.attempts, invocations).enumerated() {
            let outcomeOK = switch attempt.artifact.outcome {
            case .completed: invocation.succeeded
            case .failed: !invocation.succeeded
            case .rejected: false
            }
            guard invocation.command == .matchesImporter,
                  let binding = invocation.pairExecution,
                  binding.attemptOrdinal == attempt.artifact.attemptNumber,
                  binding.descriptorMatcher == attempt.artifact.matcher,
                  binding.scheduledPairCount == attempt.artifact.scheduledPairCount,
                  binding.pairListDigest == evidence.pairListDigest,
                  binding.exactRecoveryReason == attempt.artifact.exactRecoveryReason,
                  binding.retrievalRequestDigest == nil,
                  binding.retrievalOutputDigest == nil,
                  binding.matchReuse == nil,
                  outcomeOK else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            if attempt.artifact.matcher == .exact {
                guard index > 0, !invocations[index - 1].succeeded else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
            }
        }
    }

    static func da3PairGraphArtifact(
        _ evidence: PairGraphEvidence,
        expectedPlanBinding: PairGraphPlanBinding,
        expectedPairPlan: ColmapPairPlan
    ) throws -> PairGraphArtifact {
        try validateDa3Refinement(evidence, expectedPlanBinding: expectedPlanBinding, expectedPairPlan: expectedPairPlan)
        return .measured(
            evidence.uncheckedPairGraphMeasurement(),
            requiresCrossClipRetrieval: false,
            retrievalWasScheduled: false,
            usedLocalVocabularyRetrieval: false
        )
    }

    static func loadVerified(
        from url: URL,
        expectedImageNames: [String],
        databaseURL: URL,
        projectPaths: ProjectPaths
    ) throws -> PairGraphEvidence {
        try loadVerified(
            data: readEvidenceData(from: url, projectPaths: projectPaths),
            expectedImageNames: expectedImageNames,
            databaseURL: databaseURL,
            projectPaths: projectPaths
        )
    }

    static func loadVerified(
        data: Data,
        expectedImageNames: [String],
        databaseURL: URL,
        projectPaths: ProjectPaths
    ) throws -> PairGraphEvidence {
        try loadVerifiedEvidence(
            data: data,
            expectedImageNames: expectedImageNames,
            databaseURL: databaseURL,
            projectPaths: projectPaths,
            validator: validate
        )
    }

    static func loadBound(from url: URL, expectedImageNames: [String], projectPaths: ProjectPaths) throws -> PairGraphEvidence {
        try loadBound(data: readEvidenceData(from: url, projectPaths: projectPaths), expectedImageNames: expectedImageNames, projectPaths: projectPaths)
    }

    static func loadBound(data: Data, expectedImageNames: [String], projectPaths: ProjectPaths) throws -> PairGraphEvidence {
        let evidence = try load(data: data)
        try assertSelectedFramesMatch(evidence, expectedImageNames: expectedImageNames, projectPaths: projectPaths)
        return evidence
    }

    private static func loadVerifiedEvidence(
        data: Data,
        expectedImageNames: [String],
        databaseURL: URL,
        projectPaths: ProjectPaths,
        validator: (PairGraphEvidence) throws -> Void
    ) throws -> PairGraphEvidence {
        try Task.checkCancellation()
        let evidence = try decodeUnchecked(data: data)
        try assertSelectedFramesMatch(evidence, expectedImageNames: expectedImageNames, projectPaths: projectPaths)
        try validator(evidence)
        guard let acceptedAttempt = evidence.attempts.last else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        let liveInspection = try ColmapPairGraphInspector(databaseURL: databaseURL).inspect(
            schedule: ColmapPairSchedule(imageNames: evidence.imageNames, pairs: acceptedAttempt.scheduledPairs),
            completion: .succeeded
        )
        guard PersistedColmapPairGraphInspection(liveInspection) == evidence.acceptedInspection else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try Task.checkCancellation()
        return evidence
    }

    private static func assertSelectedFramesMatch(
        _ evidence: PairGraphEvidence,
        expectedImageNames: [String],
        projectPaths: ProjectPaths
    ) throws {
        let selectedDigest = try GeometryArtifactStore.selectedFramesDigest(
            orderedImageNames: expectedImageNames,
            projectPaths: projectPaths
        )
        guard evidence.imageNames == expectedImageNames, evidence.selectedFramesDigest == selectedDigest else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
    }

    private static func readEvidenceData(from url: URL, projectPaths: ProjectPaths) throws -> Data {
        try validateLocation(url, projectPaths: projectPaths)
        return try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumBytes)
    }

    static func save(_ evidence: PairGraphEvidence, to url: URL, projectPaths: ProjectPaths) throws {
        try writeValidated(evidence, to: url, projectPaths: projectPaths, validator: validate)
    }

    private static func writeValidated(
        _ evidence: PairGraphEvidence,
        to url: URL,
        projectPaths: ProjectPaths,
        validator: (PairGraphEvidence) throws -> Void
    ) throws {
        try validateLocation(url, projectPaths: projectPaths)
        try validator(evidence)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(evidence)
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try data.write(to: url, options: [.atomic])
    }

    static func validate(_ evidence: PairGraphEvidence) throws {
        guard evidence.schemaVersion == PairGraphEvidence.currentSchemaVersion else {
            throw PairGraphEvidenceStoreError.invalidSchema(evidence.schemaVersion)
        }
        let acceptedAttempt = evidence.attempts.last
        guard evidence.planBinding.geometryBackend == .colmap || evidence.planBinding.geometryBackend == .importedPoses,
              evidence.retrievalWasScheduled == PairGraphRetrievalScheduling.isRequired(
                  pairingPolicy: evidence.pairingPolicy,
                  selectedFrameCount: evidence.imageNames.count,
                  requiresCrossClipRetrieval: evidence.planBinding.requiresCrossClipRetrieval
              ),
              evidence.attempts.allSatisfy({
                  ($0.retrieval != nil) == retrievalIsRequired(
                      pairingPolicy: evidence.pairingPolicy,
                      imageCount: evidence.imageNames.count,
                      recoveryLevel: $0.artifact.recoveryLevel,
                      requiresCrossClipRetrieval: evidence.planBinding.requiresCrossClipRetrieval
                  )
              }),
              evidence.usedLocalVocabularyRetrieval == (acceptedAttempt?.retrieval != nil),
              !evidence.usedLocalVocabularyRetrieval || evidence.retrievalWasScheduled else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try validateCommon(evidence)
    }

    private static func validateCommon(_ evidence: PairGraphEvidence) throws {
        guard isSHA256(evidence.selectedFramesDigest),
              evidence.planBinding.pairingPolicy == evidence.pairingPolicy,
              evidence.planBinding.isStructurallyValid,
              evidence.acceptedAttemptNumber == evidence.attempts.count else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try validateAttemptHistory(
            imageNames: evidence.imageNames,
            pairingPolicy: evidence.pairingPolicy,
            attempts: evidence.attempts,
            matchingDurationSeconds: evidence.matchingDurationSeconds,
            fallbackReasons: evidence.fallbackReasons
        )
        guard let acceptedAttempt = evidence.attempts.last,
              acceptedAttempt.artifact.attemptNumber == evidence.acceptedAttemptNumber,
              acceptedAttempt.artifact.outcome == .completed,
              PairGraphEvidence.digest(of: acceptedAttempt.scheduledPairs) == evidence.pairListDigest else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try validate(
            evidence.acceptedInspection,
            against: acceptedAttempt,
            imageCount: evidence.imageNames.count,
            pairingPolicy: evidence.pairingPolicy
        )
    }

    static func validateWorkerExecution(
        _ evidence: PairGraphEvidence,
        workerExecution: GeometryWorkerExecutionArtifact
    ) throws {
        try validate(evidence)
        let matcherInvocations = workerExecution.matchingInvocations
        guard matcherInvocations.count == evidence.attempts.count else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        for (index, (attempt, invocation)) in zip(evidence.attempts, matcherInvocations).enumerated() {
            guard invocation.command == .matchesImporter,
                  let binding = invocation.pairExecution,
                  binding.attemptOrdinal == attempt.artifact.attemptNumber,
                  binding.descriptorMatcher == attempt.artifact.matcher,
                  binding.scheduledPairCount == attempt.artifact.scheduledPairCount,
                  binding.pairListDigest == PairGraphEvidence.digest(of: attempt.scheduledPairs),
                  binding.exactRecoveryReason == attempt.artifact.exactRecoveryReason,
                  binding.retrievalRequestDigest == attempt.retrieval.map(retrievalRequestDigest),
                  binding.retrievalOutputDigest == attempt.retrieval.map(retrievalOutputDigest),
                  attempt.artifact.outcome == .failed || invocation.succeeded else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            if let reuse = binding.matchReuse {
                guard index > 0,
                      invocation.succeeded,
                      attempt.artifact.outcome != .failed,
                      attempt.artifact.recoveryLevel == .expanded,
                      attempt.artifact.matcher == .faiss else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                let source = evidence.attempts[index - 1]
                let prevInvocation = matcherInvocations[index - 1]
                let novelPairs = ColmapDatabaseMatchStore.incrementalNovelPairs(
                    previous: source.scheduledPairs,
                    expanded: attempt.scheduledPairs
                )
                guard source.artifact.attemptNumber == reuse.sourceAttemptOrdinal,
                      source.artifact.recoveryLevel == .normal,
                      source.artifact.matcher == .faiss,
                      source.artifact.outcome == .rejected,
                      prevInvocation.succeeded,
                      prevInvocation.argvWorkerCount == invocation.argvWorkerCount,
                      prevInvocation.effectiveSanitizedThreadEnvironment == invocation.effectiveSanitizedThreadEnvironment,
                      novelPairs.count == reuse.importedPairCount,
                      PairGraphEvidence.digest(of: novelPairs) == reuse.importedPairListDigest else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
            }
        }
        for index in evidence.attempts.indices where evidence.attempts[index].artifact.matcher == .exact {
            guard index > 0, let reason = evidence.attempts[index].artifact.exactRecoveryReason else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            let predecessorSucceeded = matcherInvocations[index - 1].succeeded
            switch reason {
            case .faissCrash, .faissUnsupportedOperation:
                guard !predecessorSucceeded else { throw PairGraphEvidenceStoreError.invalidEvidence }
            case .faissGeometryRejectedAfterRetries:
                guard predecessorSucceeded else { throw PairGraphEvidenceStoreError.invalidEvidence }
            }
        }

        let expectedRetrievals = evidence.attempts.compactMap { attempt -> (Int, DescriptorMatcher, String, String)? in
            guard attempt.retrievalWasExecuted, let retrieval = attempt.retrieval else { return nil }
            return (
                attempt.artifact.attemptNumber,
                attempt.artifact.matcher,
                retrievalRequestDigest(retrieval),
                retrievalOutputDigest(retrieval)
            )
        }
        guard workerExecution.vocabularyRetrievalInvocations.count == expectedRetrievals.count else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        for (expected, invocation) in zip(expectedRetrievals, workerExecution.vocabularyRetrievalInvocations) {
            guard invocation.command == .localVocabularyRetriever,
                  invocation.succeeded,
                  let binding = invocation.pairExecution,
                  binding.attemptOrdinal == expected.0,
                  binding.descriptorMatcher == expected.1,
                  binding.scheduledPairCount == nil,
                  binding.pairListDigest == nil,
                  binding.exactRecoveryReason == nil,
                  binding.retrievalRequestDigest == expected.2,
                  binding.retrievalOutputDigest == expected.3 else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
        }
    }

    static func matchingSeedSidecarContents(
        evidence: PairGraphEvidence,
        workerExecution: GeometryWorkerExecutionArtifact,
        resolvedPlan: ResolvedRunPlan,
        groups: [ColmapPairGroup]
    ) throws -> [String: Data] {
        try workerExecution.validate(expectedBudget: workerExecution.resolvedBudget)
        try validateSchedule(evidence, resolvedPlan: resolvedPlan, groups: groups)
        try validateWorkerExecution(evidence, workerExecution: workerExecution)

        var sidecars: [String: Data] = [:]
        var attemptNumbers: Set<Int> = []
        for attempt in evidence.attempts {
            guard attemptNumbers.insert(attempt.artifact.attemptNumber).inserted else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            let plan = try ColmapPairPlan.persisted(imageNames: evidence.imageNames, scheduledPairs: attempt.scheduledPairs)
            sidecars["match_pairs_attempt_\(attempt.artifact.attemptNumber).txt"] = plan.serializedData
        }

        var retrievalByLevel: [String: (retrieval: PairGraphRetrievalAttemptEvidence, basePlan: ColmapPairPlan)] = [:]
        func recordRetrieval(_ retrieval: PairGraphRetrievalAttemptEvidence, recoveryLevel: PairGraphRecoveryLevel, groups: [ColmapPairGroup]) throws {
            let basePlan = try PipelineRunner.baseColmapPairPlan(
                imageNames: evidence.imageNames,
                groups: groups,
                resolvedPlan: resolvedPlan,
                recoveryLevel: PipelineRunner.PairRecoveryLevel(recoveryLevel)
            )
            if let existing = retrievalByLevel[recoveryLevel.rawValue] {
                guard existing.retrieval == retrieval, existing.basePlan == basePlan else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                return
            }
            retrievalByLevel[recoveryLevel.rawValue] = (retrieval, basePlan)
        }

        let expectedBinding = PairGraphPlanBinding(resolvedPlan)
        for rejected in workerExecution.rejectedVocabularyRetrievalInvocations {
            guard rejected.planBinding == expectedBinding,
                  rejected.pairingPolicy == evidence.pairingPolicy,
                  rejected.imageNames == evidence.imageNames,
                  rejected.groups == groups,
                  let attemptNumber = rejected.invocation.pairExecution?.attemptOrdinal,
                  attemptNumbers.contains(attemptNumber) else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            try recordRetrieval(rejected.retrieval, recoveryLevel: rejected.recoveryLevel, groups: rejected.groups)
        }
        for attempt in evidence.attempts where attempt.retrievalWasExecuted {
            guard let retrieval = attempt.retrieval else { throw PairGraphEvidenceStoreError.invalidEvidence }
            try recordRetrieval(retrieval, recoveryLevel: attempt.artifact.recoveryLevel, groups: groups)
        }

        for level in retrievalByLevel.keys.sorted() {
            guard let closure = retrievalByLevel[level], !closure.retrieval.queryImageNames.isEmpty else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            sidecars["retrieval_queries_\(level).txt"] = Data((closure.retrieval.queryImageNames.joined(separator: "\n") + "\n").utf8)
            let groupContract = try PipelineRunner.vocabularyRetrievalImageGroupContract(
                imageNames: evidence.imageNames,
                groups: groups,
                requiresCrossClipRetrieval: resolvedPlan.requiresCrossClipRetrieval
            )
            if let groupContract {
                guard case let .crossGroupV1(digest, lines) = closure.retrieval.candidateConstraint,
                      digest == groupContract.digest,
                      lines == groupContract.canonicalLines else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                sidecars["retrieval_image_groups_\(level).txt"] = groupContract.serializedData
            } else if closure.retrieval.candidateConstraint != .unconstrained {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            sidecars["retrieval_pairs_\(level).txt"] = Data((retrievalContractLines(closure.retrieval).joined(separator: "\n") + "\n").utf8)
            if !closure.basePlan.pairs.isEmpty {
                sidecars["retrieval_exclusions_\(level).txt"] = closure.basePlan.serializedData
            }
        }
        guard sidecars.values.allSatisfy({ !$0.isEmpty }) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        return sidecars
    }

    static func retrievalRequestDigest(_ retrieval: PairGraphRetrievalAttemptEvidence) -> String {
        var fields = [
            retrieval.engine.rawValue,
            String(retrieval.queryStride),
            String(retrieval.candidateCount),
            String(retrieval.returnedNeighborCount),
            String(retrieval.minimumFrameSeparation),
        ]
        switch retrieval.candidateConstraint {
        case .unconstrained:
            break
        case .crossGroupV1(let digest, _):
            fields.append(contentsOf: [PairGraphRetrievalCandidatePolicy.crossGroupV1.rawValue, digest])
        }
        return canonicalStringDigest(fields + retrieval.queryImageNames)
    }

    static func retrievalRequestDigest(
        engine: RetrievalEngine,
        queryImageNames: [String],
        queryStride: Int,
        candidateCount: Int,
        returnedNeighborCount: Int,
        minimumFrameSeparation: Int,
        candidatePolicy: PairGraphRetrievalCandidatePolicy? = nil,
        imageGroupListDigest: String? = nil
    ) -> String {
        var fields = [
            engine.rawValue,
            String(queryStride),
            String(candidateCount),
            String(returnedNeighborCount),
            String(minimumFrameSeparation),
        ]
        switch (candidatePolicy, imageGroupListDigest) {
        case let (policy?, digest?): fields.append(contentsOf: [policy.rawValue, digest])
        case (nil, nil): break
        case (_?, nil): fields.append("invalidMissingImageGroupDigest")
        case (nil, _?): fields.append("invalidMissingCandidatePolicy")
        }
        return canonicalStringDigest(fields + queryImageNames)
    }

    static func imageGroupListDigest(policy: PairGraphRetrievalCandidatePolicy, canonicalLines: [String]) -> String {
        canonicalStringDigest([policy.rawValue] + canonicalLines)
    }

    static func retrievalOutputDigest(_ retrieval: PairGraphRetrievalAttemptEvidence) -> String {
        retrievalOutputDigest(lines: retrievalContractLines(retrieval))
    }

    static func retrievalOutputDigest(lines: [String]) -> String {
        canonicalStringDigest(lines)
    }

    static func retrievalContractLines(_ retrieval: PairGraphRetrievalAttemptEvidence) -> [String] {
        let isConstrained: Bool
        if case .crossGroupV1 = retrieval.candidateConstraint {
            isConstrained = true
        } else {
            isConstrained = false
        }
        var headerFields = [
            isConstrained
                ? "EASYSPLAT_RETRIEVAL_OUTCOMES_V3"
                : "EASYSPLAT_RETRIEVAL_OUTCOMES_V2",
            retrieval.engine.rawValue,
            String(retrieval.queryStride),
            String(retrieval.candidateCount),
            String(retrieval.returnedNeighborCount),
            String(retrieval.minimumFrameSeparation),
        ]
        if case .crossGroupV1(let digest, _) = retrieval.candidateConstraint {
            headerFields.append(contentsOf: [PairGraphRetrievalCandidatePolicy.crossGroupV1.rawValue, digest])
        }
        headerFields.append(contentsOf: [String(retrieval.queryImageNames.count), retrievalRequestDigest(retrieval)])
        let outcomes = retrieval.queryOutcomes.map {
            (["Q", $0.status.rawValue, $0.queryImageName, String($0.rankedNeighborImageNames.count)] + $0.rankedNeighborImageNames).joined(separator: " ")
        }
        return [headerFields.joined(separator: " ")] + outcomes + retrieval.directedPairLines.map { "P \($0)" }
    }

    private static func canonicalStringDigest(_ fields: [String]) -> String {
        var data = Data()
        for field in fields {
            data.append(Data("\(field.utf8.count):".utf8))
            data.append(Data(field.utf8))
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func validateSchedule(
        _ evidence: PairGraphEvidence,
        resolvedPlan: ResolvedRunPlan,
        groups: [ColmapPairGroup]
    ) throws {
        try validate(evidence)
        guard evidence.planBinding == PairGraphPlanBinding(resolvedPlan),
              resolvedPlan.geometryBackend == .colmap || resolvedPlan.geometryBackend == .importedPoses,
              resolvedPlan.normalDescriptorMatcher == .faiss else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        for (index, attempt) in evidence.attempts.enumerated() {
            try Task.checkCancellation()
            if attempt.artifact.matcher == .exact {
                guard index > 0,
                      DescriptorMatcherRecoveryPolicy.permitsExactRecovery(scheduledPairCount: attempt.scheduledPairs.count) else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                let pred = evidence.attempts[index - 1]
                guard attempt.artifact.recoveryLevel == pred.artifact.recoveryLevel,
                      attempt.scheduledPairs == pred.scheduledPairs,
                      attempt.retrieval == pred.retrieval else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                continue
            } else if attempt.artifact.matcher != resolvedPlan.normalDescriptorMatcher {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            let recoveryLevel = PipelineRunner.PairRecoveryLevel(attempt.artifact.recoveryLevel)
            var expected = try PipelineRunner.baseColmapPairPlan(
                imageNames: evidence.imageNames,
                groups: groups,
                resolvedPlan: resolvedPlan,
                recoveryLevel: recoveryLevel
            )
            let expectedRequest = try PipelineRunner.vocabularyRetrievalRequest(
                imageNames: evidence.imageNames,
                groups: groups,
                resolvedPlan: resolvedPlan,
                recoveryLevel: recoveryLevel
            )
            if let expectedRequest {
                guard let retrieval = attempt.retrieval,
                      retrieval.engine == resolvedPlan.retrievalEngine,
                      retrieval.queryImageNames == expectedRequest.queryImageNames,
                      retrieval.queryStride == resolvedPlan.retrievalQueryStride,
                      retrieval.candidateCount == expectedRequest.candidateCount,
                      retrieval.returnedNeighborCount == expectedRequest.returnedNeighborCount,
                      retrieval.minimumFrameSeparation == expectedRequest.minimumFrameSeparation else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                let lines: [String]
                do {
                    lines = try PipelineRunner.validatedVocabularyRetrievalEvidence(
                        retrieval,
                        request: expectedRequest,
                        imageNames: evidence.imageNames,
                        excluding: expected
                    )
                } catch {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
                expected = try expected.addingRetrievalPairLines(
                    lines,
                    pairingPolicy: resolvedPlan.pairingPolicy,
                    groups: groups,
                    requiresCrossClipRetrieval: resolvedPlan.requiresCrossClipRetrieval
                )
            } else if attempt.retrieval != nil {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            guard expected.pairs == attempt.scheduledPairs else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
        }
    }

    static func validateAttemptHistory(
        imageNames: [String],
        pairingPolicy: ResolvedPairingPolicy,
        attempts: [PairGraphAttemptEvidence],
        matchingDurationSeconds: Double,
        fallbackReasons: [String]
    ) throws {
        try Task.checkCancellation()
        guard !imageNames.isEmpty,
              Set(imageNames).count == imageNames.count,
              imageNames.allSatisfy(validImageName),
              !attempts.isEmpty,
              matchingDurationSeconds.isFinite,
              matchingDurationSeconds >= 0,
              Set(fallbackReasons).count == fallbackReasons.count,
              fallbackReasons.allSatisfy({
                  let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                  return !trimmed.isEmpty && trimmed == $0 && $0.utf8.count <= 512
              }) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }

        let imageIndexByName = Dictionary(uniqueKeysWithValues: imageNames.enumerated().map { ($0.element, $0.offset) })
        for (index, attempt) in attempts.enumerated() {
            try Task.checkCancellation()
            try validate(attempt, expectedNumber: index + 1, imageIndexByName: imageIndexByName)
        }
        try validateRecoverySequence(attempts, imageNames: imageNames, pairingPolicy: pairingPolicy, fallbackReasons: fallbackReasons)

        let measuredDuration = attempts.reduce(0.0) { $0 + $1.artifact.durationSeconds }
        let durationScale = max(1, abs(measuredDuration), abs(matchingDurationSeconds))
        guard measuredDuration.isFinite, abs(measuredDuration - matchingDurationSeconds) <= durationScale * 1e-12 else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try Task.checkCancellation()
    }

    private static func validate(
        _ attempt: PairGraphAttemptEvidence,
        expectedNumber: Int,
        imageIndexByName: [String: Int]
    ) throws {
        let artifact = attempt.artifact
        guard artifact.attemptNumber == expectedNumber,
              (artifact.matcher == .exact) == (artifact.exactRecoveryReason != nil),
              artifact.scheduledPairCount == attempt.scheduledPairs.count,
              artifact.attemptedPairCount >= 0,
              artifact.attemptedPairCount <= artifact.scheduledPairCount,
              artifact.rawMatchedPairCount >= 0,
              artifact.rawMatchedPairCount <= artifact.attemptedPairCount,
              artifact.spatiallyVerifiedPairCount >= 0,
              artifact.spatiallyVerifiedPairCount <= artifact.rawMatchedPairCount,
              artifact.durationSeconds.isFinite,
              artifact.durationSeconds >= 0 else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }

        var priorEdge: PairEdge?
        var edges: Set<PairEdge> = []
        for pair in attempt.scheduledPairs {
            try Task.checkCancellation()
            guard let firstIndex = imageIndexByName[pair.firstImageName],
                  let secondIndex = imageIndexByName[pair.secondImageName],
                  firstIndex < secondIndex else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            let edge = PairEdge(first: firstIndex, second: secondIndex)
            guard edges.insert(edge).inserted else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            if let priorEdge {
                guard priorEdge.first < edge.first || (priorEdge.first == edge.first && priorEdge.second < edge.second) else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
            }
            priorEdge = edge
        }
        if let retrieval = attempt.retrieval {
            let imageNames = imageIndexByName.sorted { $0.value < $1.value }.map(\.key)
            try validateRetrievalEvidence(retrieval, imageNames: imageNames)
        } else if attempt.retrievalWasExecuted {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
    }

    static func validateRetrievalEvidence(_ retrieval: PairGraphRetrievalAttemptEvidence, imageNames: [String]) throws {
        try validateRetrievalContractEvidence(retrieval, imageNames: imageNames)
    }

    static func validateRetrievalContractEvidence(_ retrieval: PairGraphRetrievalAttemptEvidence, imageNames: [String]) throws {
        let imageNameSet = Set(imageNames)
        let groupIndexByImageName = try validatedImageGroupIndices(retrieval, imageNames: imageNames)
        let outcomeEdges = Set(retrieval.queryOutcomes.flatMap { outcome in
            outcome.rankedNeighborImageNames.map { RetrievalEdge(outcome.queryImageName, $0) }
        })
        guard imageNameSet.count == imageNames.count,
              imageNames.allSatisfy(validImageName),
              retrieval.queryStride > 0,
              retrieval.candidateCount > 0,
              retrieval.returnedNeighborCount > 0,
              retrieval.returnedNeighborCount <= retrieval.candidateCount,
              retrieval.minimumFrameSeparation >= 0,
              !retrieval.queryImageNames.isEmpty,
              Set(retrieval.queryImageNames).count == retrieval.queryImageNames.count,
              retrieval.queryImageNames.allSatisfy(imageNameSet.contains),
              retrieval.queryOutcomes.map(\.queryImageName) == retrieval.queryImageNames,
              retrieval.queryOutcomes.allSatisfy({ outcome in
                  let neighbors = outcome.rankedNeighborImageNames
                  return neighbors.count == Set(neighbors).count
                      && neighbors.allSatisfy { neighbor in
                          imageNameSet.contains(neighbor)
                              && neighbor != outcome.queryImageName
                              && groupIndexByImageName.map { $0[outcome.queryImageName] != $0[neighbor] } != false
                      }
                      && neighbors == neighbors.sorted(by: canonicalUTF8Less)
                      && ((outcome.status == .ranked && !neighbors.isEmpty)
                          || (outcome.status == .noRankedNeighbors && neighbors.isEmpty))
              }),
              Set(retrieval.directedPairLines).count == retrieval.directedPairLines.count,
              retrieval.directedPairLines == retrieval.directedPairLines.sorted(by: canonicalUTF8Less),
              retrieval.directedPairLines.allSatisfy({ line in
                  let fields = line.split(whereSeparator: \.isWhitespace)
                  guard fields.count == 2 else { return false }
                  let first = String(fields[0])
                  let second = String(fields[1])
                  return imageNameSet.contains(first)
                      && imageNameSet.contains(second)
                      && first != second
                      && outcomeEdges.contains(RetrievalEdge(first, second))
              }),
              isSHA256(retrieval.outputDigest),
              retrieval.outputDigest == retrievalOutputDigest(retrieval) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
    }

    private static func validatedImageGroupIndices(
        _ retrieval: PairGraphRetrievalAttemptEvidence,
        imageNames: [String]
    ) throws -> [String: Int]? {
        switch retrieval.candidateConstraint {
        case .unconstrained:
            return nil
        case let .crossGroupV1(digest, lines):
            guard isSHA256(digest),
                  lines.count == imageNames.count,
                  lines == lines.sorted(by: canonicalUTF8Less) else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            var groups: [String: Int] = [:]
            for line in lines {
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 2 else { throw PairGraphEvidenceStoreError.invalidEvidence }
                let imageName = String(fields[0])
                let rawGroupIndex = String(fields[1])
                guard validImageName(imageName),
                      let groupIndex = Int(rawGroupIndex),
                      groupIndex >= 0,
                      String(groupIndex) == rawGroupIndex,
                      groups.updateValue(groupIndex, forKey: imageName) == nil else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
            }
            let groupIndices = Set(groups.values)
            guard Set(groups.keys) == Set(imageNames),
                  groupIndices.count >= 2,
                  groupIndices == Set(0..<groupIndices.count),
                  digest == imageGroupListDigest(policy: .crossGroupV1, canonicalLines: lines) else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            return groups
        }
    }

    private static func validate(
        _ inspection: PersistedColmapPairGraphInspection,
        against attempt: PairGraphAttemptEvidence,
        imageCount: Int,
        pairingPolicy: ResolvedPairingPolicy
    ) throws {
        let artifact = attempt.artifact
        let localCount = attempt.scheduledPairs.count { $0.role == .local }
        let retrievalCount = attempt.scheduledPairs.count { $0.role == .retrieval }
        let loopCount = attempt.scheduledPairs.count { $0.role == .loopRevisit }
        let descriptorlessViewCount = inspection.descriptorlessViewCount
        guard descriptorlessViewCount >= 0,
              descriptorlessViewCount < imageCount,
              let dominantViewCount = PairGraphConnectivityPolicy.admissibleDominantViewCount(
                  totalViewCount: imageCount,
                  componentViewCounts: inspection.componentViewCounts,
                  connectedComponentCount: inspection.connectedComponentCount,
                  isolatedViewCount: inspection.isolatedViewCount,
                  descriptorlessViewCount: descriptorlessViewCount
              ) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        if inspection.componentViewCounts.dropFirst().contains(where: { $0 > 1 }),
           isOrdered(pairingPolicy),
           artifact.recoveryLevel == .normal {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        let hasSingleBiconnectedBlock = inspection.biconnectedBlockCount == 1
        let scheduledPairs = attempt.scheduledPairs
        let scheduledPairSet = Set(scheduledPairs)
        let attemptedPairSet = Set(inspection.attemptedPairs)
        let rawMatchedPairSet = Set(inspection.rawMatchedPairs)
        let verifiedPairSet = Set(inspection.spatiallyVerifiedPairs)
        func isCanonicalSubset(_ pairs: [ColmapScheduledPair]) -> Bool {
            let pairSet = Set(pairs)
            return pairSet.count == pairs.count
                && pairSet.isSubset(of: scheduledPairSet)
                && pairs == scheduledPairs.filter(pairSet.contains)
        }
        let verifiedEdges = inspection.spatiallyVerifiedPairCount
        guard inspection.scheduledPairCount == artifact.scheduledPairCount,
              artifact.outcome == .completed,
              inspection.attemptedPairCount == artifact.attemptedPairCount,
              inspection.rawMatchedPairCount == artifact.rawMatchedPairCount,
              inspection.spatiallyVerifiedPairCount == artifact.spatiallyVerifiedPairCount,
              inspection.attemptedPairs.count == inspection.attemptedPairCount,
              inspection.rawMatchedPairs.count == inspection.rawMatchedPairCount,
              inspection.spatiallyVerifiedPairs.count == inspection.spatiallyVerifiedPairCount,
              isCanonicalSubset(inspection.attemptedPairs),
              isCanonicalSubset(inspection.rawMatchedPairs),
              isCanonicalSubset(inspection.spatiallyVerifiedPairs),
              rawMatchedPairSet.isSubset(of: attemptedPairSet),
              verifiedPairSet.isSubset(of: rawMatchedPairSet),
              inspection.localPairCount == localCount,
              inspection.retrievalPairCount == retrievalCount,
              inspection.loopRevisitPairCount == loopCount,
              localCount + retrievalCount + loopCount == artifact.scheduledPairCount,
              dominantViewCount >= 2,
              inspection.articulationViewCount >= 0,
              inspection.articulationViewCount <= dominantViewCount - 2,
              inspection.biconnectedBlockCount >= 1,
              inspection.biconnectedBlockCount <= min(verifiedEdges, dominantViewCount - 1),
              inspection.articulationViewCount < inspection.biconnectedBlockCount,
              inspection.largestBiconnectedBlockViewCount >= 2,
              inspection.largestBiconnectedBlockViewCount <= dominantViewCount,
              inspection.secondLargestBiconnectedBlockViewCount >= 0,
              inspection.secondLargestBiconnectedBlockViewCount <= inspection.largestBiconnectedBlockViewCount,
              hasSingleBiconnectedBlock
                ? inspection.articulationViewCount == 0
                    && inspection.largestBiconnectedBlockViewCount == dominantViewCount
                    && inspection.secondLargestBiconnectedBlockViewCount == 0
                : inspection.articulationViewCount > 0
                    && inspection.largestBiconnectedBlockViewCount < dominantViewCount
                    && inspection.secondLargestBiconnectedBlockViewCount >= 2,
              inspection.degreeP10 >= 0,
              inspection.degreeP10 <= inspection.degreeMedian,
              inspection.degreeMedian <= inspection.degreeP90,
              inspection.degreeP90 < imageCount,
              isSHA256(inspection.featureDatabaseDigest),
              isSHA256(inspection.matchingDatabaseDigest),
              verifiedEdges >= dominantViewCount - 1,
              inspection.degreeP90 <= min(dominantViewCount - 1, verifiedEdges) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
    }

    private static func validateRecoverySequence(
        _ attempts: [PairGraphAttemptEvidence],
        imageNames: [String],
        pairingPolicy: ResolvedPairingPolicy,
        fallbackReasons: [String]
    ) throws {
        guard let first = attempts.first,
              first.artifact.matcher == .faiss,
              recoveryLevelIndex(first.artifact.recoveryLevel) <= min(2, fallbackReasons.count) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        var previousAttempt: PairGraphAttemptEvidence?
        var previousPlan: ColmapPairPlan?
        for attempt in attempts {
            try Task.checkCancellation()
            let plan = try ColmapPairPlan.persisted(imageNames: imageNames, scheduledPairs: attempt.scheduledPairs)
            if attempt.artifact.outcome != .failed {
                guard plan.isConnected, attempt.artifact.attemptedPairCount == attempt.artifact.scheduledPairCount else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
            }
            if attempt.artifact.matcher == .exact,
               !DescriptorMatcherRecoveryPolicy.permitsExactRecovery(scheduledPairCount: attempt.artifact.scheduledPairCount) {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            defer {
                previousAttempt = attempt
                previousPlan = plan
            }
            guard let previousAttempt, let previousPlan else { continue }
            let previousLevel = recoveryLevelIndex(previousAttempt.artifact.recoveryLevel)
            let level = recoveryLevelIndex(attempt.artifact.recoveryLevel)
            guard level >= previousLevel, level - previousLevel <= min(2, max(1, fallbackReasons.count)) else {
                throw PairGraphEvidenceStoreError.invalidEvidence
            }
            if level == previousLevel {
                if attempt.artifact.matcher == previousAttempt.artifact.matcher {
                    guard attempt.artifact.matcher == .faiss,
                          previousAttempt.artifact.outcome != .completed,
                          plan == previousPlan else {
                        throw PairGraphEvidenceStoreError.invalidEvidence
                    }
                } else {
                    guard previousAttempt.artifact.matcher == .faiss,
                          attempt.artifact.matcher == .exact,
                          plan == previousPlan,
                          permitsExactMatcherTransition(
                              after: previousAttempt.artifact,
                              reason: attempt.artifact.exactRecoveryReason,
                              imageCount: imageNames.count,
                              pairingPolicy: pairingPolicy
                          ) else {
                        throw PairGraphEvidenceStoreError.invalidEvidence
                    }
                }
            } else {
                let repeatedPlanningFailure = plan == previousPlan
                    && attempt.artifact.outcome == .failed
                    && attempt.artifact.attemptedPairCount == 0
                    && attempt.artifact.rawMatchedPairCount == 0
                    && attempt.artifact.spatiallyVerifiedPairCount == 0
                guard attempt.artifact.matcher == .faiss,
                      previousAttempt.artifact.matcher == .faiss,
                      plan != previousPlan || repeatedPlanningFailure else {
                    throw PairGraphEvidenceStoreError.invalidEvidence
                }
            }
        }
    }

    static func permitsExactMatcherTransition(
        after previous: PairMatchingAttemptArtifact,
        reason: DescriptorMatcherRecoveryReason?,
        imageCount: Int,
        pairingPolicy: ResolvedPairingPolicy
    ) -> Bool {
        guard previous.matcher == .faiss,
              previous.exactRecoveryReason == nil,
              let reason,
              DescriptorMatcherRecoveryPolicy.permitsExactRecovery(scheduledPairCount: previous.scheduledPairCount) else {
            return false
        }
        switch reason {
        case .faissCrash, .faissUnsupportedOperation:
            return previous.outcome == .failed
        case .faissGeometryRejectedAfterRetries:
            guard previous.outcome == .rejected else { return false }
            if previous.recoveryLevel == .maximum { return true }
            guard previous.recoveryLevel == .normal,
                  pairingPolicy == .unorderedRetrieval,
                  imageCount >= 2,
                  imageCount <= 60 else {
                return false
            }
            let product = imageCount.multipliedReportingOverflow(by: imageCount - 1)
            return !product.overflow && previous.scheduledPairCount == product.partialValue / 2
        }
    }

    static func recoveryLevelIndex(_ level: PairGraphRecoveryLevel) -> Int {
        switch level {
        case .normal: 0
        case .expanded: 1
        case .maximum: 2
        }
    }

    static func retrievalIsRequired(
        pairingPolicy: ResolvedPairingPolicy,
        imageCount: Int,
        recoveryLevel: PairGraphRecoveryLevel,
        requiresCrossClipRetrieval: Bool = false
    ) -> Bool {
        if recoveryLevel == .maximum, imageCount <= 250 { return false }
        if pairingPolicy == .unorderedRetrieval, imageCount <= 60 { return false }
        return PairGraphRetrievalScheduling.isRequired(
            pairingPolicy: pairingPolicy,
            selectedFrameCount: imageCount,
            requiresCrossClipRetrieval: requiresCrossClipRetrieval
        )
    }

    static func isOrdered(_ policy: ResolvedPairingPolicy) -> Bool {
        switch policy {
        case .orderedContinuous, .orderedOrbit, .orderedWalkthrough, .orderedLargeArea: true
        case .unorderedRetrieval, .segmentedMixed: false
        }
    }

    private static func validateLocation(_ url: URL, projectPaths: ProjectPaths) throws {
        let expected: URL
        do {
            expected = try projectPaths.validateReservedProjectPath(url, relativePath: "SfM/pair_graph_evidence.json")
        } catch {
            throw PairGraphEvidenceStoreError.invalidLocation
        }
        let parentValues = try expected.deletingLastPathComponent().resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard parentValues.isDirectory == true, parentValues.isSymbolicLink != true else {
            throw PairGraphEvidenceStoreError.invalidLocation
        }
    }

    private static func validImageName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && !name.contains(where: \.isWhitespace) && !name.utf8.contains(0)
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func canonicalUTF8Less(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private struct PairEdge: Hashable { let first, second: Int }

    private struct RetrievalEdge: Hashable {
        let first, second: String
        init(_ lhs: String, _ rhs: String) {
            (first, second) = canonicalUTF8Less(lhs, rhs) ? (lhs, rhs) : (rhs, lhs)
        }
    }

    private struct SchemaEnvelope: Decodable { let schemaVersion: Int }
}

enum PairGraphEvidenceStoreError: Error, LocalizedError, Equatable {
    case invalidLocation
    case invalidSchema(Int)
    case invalidEvidence

    var errorDescription: String? {
        switch self {
        case .invalidLocation: "Pair-graph evidence must stay at its canonical project path."
        case .invalidSchema(let schema): "Unsupported pair-graph evidence schema \(schema)."
        case .invalidEvidence: "Pair-graph evidence is incomplete or inconsistent."
        }
    }
}
