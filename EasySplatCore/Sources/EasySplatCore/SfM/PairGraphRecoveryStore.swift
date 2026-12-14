import Foundation

enum PairGraphRecoveryMode: String, Codable, Sendable, Equatable {
    case policy
    case sameScheduleExact
    case terminalExact
}

enum PairGraphRecoveryPhase: String, Codable, Sendable, Equatable {
    case preparing
    case matching
}

struct PairGraphRecoveryState: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 18

    var schemaVersion: Int
    var selectedFramesDigest: String
    var imageNames: [String]
    var groups: [ColmapPairGroup]
    var pairingPolicy: ResolvedPairingPolicy
    var planBinding: PairGraphPlanBinding
    var mode: PairGraphRecoveryMode
    var exactRecoveryReason: DescriptorMatcherRecoveryReason?
    var computeMode: GeometryRecoveryComputeMode
    var phase: PairGraphRecoveryPhase
    var activeRecoveryLevel: PairGraphRecoveryLevel
    var activeScheduledPairs: [ColmapScheduledPair]
    var activeRetrieval: PairGraphRetrievalAttemptEvidence?
    var attempts: [PairGraphAttemptEvidence]
    var matchingDurationSeconds: Double
    var fallbackReasons: [String]

    var activePairListDigest: String {
        PairGraphEvidence.digest(of: activeScheduledPairs)
    }

    var retrievalWasScheduled: Bool {
        PairGraphRetrievalScheduling.isRequired(
            pairingPolicy: pairingPolicy,
            selectedFrameCount: imageNames.count,
            requiresCrossClipRetrieval: planBinding.requiresCrossClipRetrieval
        )
    }

    var usedLocalVocabularyRetrieval: Bool {
        activeRetrieval != nil || attempts.contains(where: \.retrievalWasExecuted)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case selectedFramesDigest
        case imageNames
        case groups
        case pairingPolicy
        case planBinding
        case mode
        case exactRecoveryReason
        case computeMode
        case phase
        case activeRecoveryLevel
        case activeScheduledPairs
        case activePairListDigest
        case activeRetrieval
        case attempts
        case retrievalWasScheduled
        case usedLocalVocabularyRetrieval
        case matchingDurationSeconds
        case fallbackReasons
    }

    init(
        selectedFramesDigest: String,
        imageNames: [String],
        groups: [ColmapPairGroup],
        pairingPolicy: ResolvedPairingPolicy = .orderedContinuous,
        planBinding: PairGraphPlanBinding,
        mode: PairGraphRecoveryMode,
        exactRecoveryReason: DescriptorMatcherRecoveryReason? = nil,
        computeMode: GeometryRecoveryComputeMode = .gpu,
        phase: PairGraphRecoveryPhase = .matching,
        activeRecoveryLevel: PairGraphRecoveryLevel,
        activePlan: ColmapPairPlan,
        activeRetrieval: PairGraphRetrievalAttemptEvidence? = nil,
        attempts: [PairGraphAttemptEvidence],
        matchingDurationSeconds: Double,
        fallbackReasons: [String]
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.selectedFramesDigest = selectedFramesDigest
        self.imageNames = imageNames
        self.groups = groups
        self.pairingPolicy = pairingPolicy
        self.planBinding = planBinding
        self.mode = mode
        self.exactRecoveryReason = exactRecoveryReason
        self.computeMode = computeMode
        self.phase = phase
        self.activeRecoveryLevel = activeRecoveryLevel
        activeScheduledPairs = activePlan.pairs
        self.activeRetrieval = activeRetrieval
        self.attempts = attempts
        self.matchingDurationSeconds = matchingDurationSeconds
        self.fallbackReasons = fallbackReasons
    }

#if DEBUG
    init(
        selectedFramesDigest: String,
        imageNames: [String],
        groups: [ColmapPairGroup]? = nil,
        pairingPolicy: ResolvedPairingPolicy = .orderedContinuous,
        mode: PairGraphRecoveryMode,
        exactRecoveryReason: DescriptorMatcherRecoveryReason? = nil,
        computeMode: GeometryRecoveryComputeMode = .gpu,
        phase: PairGraphRecoveryPhase = .matching,
        activeRecoveryLevel: PairGraphRecoveryLevel,
        activePlan: ColmapPairPlan,
        activeRetrieval: PairGraphRetrievalAttemptEvidence? = nil,
        attempts: [PairGraphAttemptEvidence],
        matchingDurationSeconds: Double,
        fallbackReasons: [String]
    ) {
        self.init(
            selectedFramesDigest: selectedFramesDigest,
            imageNames: imageNames,
            groups: groups ?? [ColmapPairGroup(
                imageNames: imageNames,
                isVideo: pairingPolicy != .unorderedRetrieval
            )],
            pairingPolicy: pairingPolicy,
            planBinding: .testingDefault(pairingPolicy: pairingPolicy),
            mode: mode,
            exactRecoveryReason: exactRecoveryReason,
            computeMode: computeMode,
            phase: phase,
            activeRecoveryLevel: activeRecoveryLevel,
            activePlan: activePlan,
            activeRetrieval: activeRetrieval,
            attempts: attempts,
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
        groups = try container.decode([ColmapPairGroup].self, forKey: .groups)
        pairingPolicy = try container.decode(ResolvedPairingPolicy.self, forKey: .pairingPolicy)
        planBinding = try container.decode(PairGraphPlanBinding.self, forKey: .planBinding)
        mode = try container.decode(PairGraphRecoveryMode.self, forKey: .mode)
        exactRecoveryReason = try container.decodeIfPresent(DescriptorMatcherRecoveryReason.self, forKey: .exactRecoveryReason)
        computeMode = try container.decode(GeometryRecoveryComputeMode.self, forKey: .computeMode)
        phase = try container.decode(PairGraphRecoveryPhase.self, forKey: .phase)
        activeRecoveryLevel = try container.decode(PairGraphRecoveryLevel.self, forKey: .activeRecoveryLevel)
        activeScheduledPairs = try container.decode([ColmapScheduledPair].self, forKey: .activeScheduledPairs)
        activeRetrieval = try container.decodeIfPresent(PairGraphRetrievalAttemptEvidence.self, forKey: .activeRetrieval)
        attempts = try container.decode([PairGraphAttemptEvidence].self, forKey: .attempts)
        matchingDurationSeconds = try container.decode(Double.self, forKey: .matchingDurationSeconds)
        fallbackReasons = try container.decode([String].self, forKey: .fallbackReasons)

        let decodedDigest = try container.decode(String.self, forKey: .activePairListDigest)
        let decodedScheduled = try container.decode(Bool.self, forKey: .retrievalWasScheduled)
        let decodedUsedRetrieval = try container.decode(Bool.self, forKey: .usedLocalVocabularyRetrieval)
        guard decodedDigest == activePairListDigest,
              decodedScheduled == retrievalWasScheduled,
              decodedUsedRetrieval == usedLocalVocabularyRetrieval else {
            throw DecodingError.dataCorruptedError(
                forKey: .activePairListDigest,
                in: container,
                debugDescription: "Persisted pair-graph recovery summary fields do not match canonical state."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(selectedFramesDigest, forKey: .selectedFramesDigest)
        try container.encode(imageNames, forKey: .imageNames)
        try container.encode(groups, forKey: .groups)
        try container.encode(pairingPolicy, forKey: .pairingPolicy)
        try container.encode(planBinding, forKey: .planBinding)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(exactRecoveryReason, forKey: .exactRecoveryReason)
        try container.encode(computeMode, forKey: .computeMode)
        try container.encode(phase, forKey: .phase)
        try container.encode(activeRecoveryLevel, forKey: .activeRecoveryLevel)
        try container.encode(activeScheduledPairs, forKey: .activeScheduledPairs)
        try container.encode(activePairListDigest, forKey: .activePairListDigest)
        try container.encodeIfPresent(activeRetrieval, forKey: .activeRetrieval)
        try container.encode(attempts, forKey: .attempts)
        try container.encode(retrievalWasScheduled, forKey: .retrievalWasScheduled)
        try container.encode(usedLocalVocabularyRetrieval, forKey: .usedLocalVocabularyRetrieval)
        try container.encode(matchingDurationSeconds, forKey: .matchingDurationSeconds)
        try container.encode(fallbackReasons, forKey: .fallbackReasons)
    }

    func restoredRecovery() throws -> RestoredPairGraphRecovery {
        try PairGraphRecoveryStore.restore(self)
    }
}

enum RestoredPairGraphRecoveryState: Sendable, Equatable {
    case preparingPolicy(
        recoveryLevel: PairGraphRecoveryLevel,
        activePlan: ColmapPairPlan,
        attempts: [PairGraphAttemptEvidence]
    )
    case matchingPolicy(
        recoveryLevel: PairGraphRecoveryLevel,
        activePlan: ColmapPairPlan,
        activeRetrieval: PairGraphRetrievalAttemptEvidence?,
        attempts: [PairGraphAttemptEvidence]
    )
    case sameScheduleExact(
        reason: DescriptorMatcherRecoveryReason,
        recoveryLevel: PairGraphRecoveryLevel,
        activePlan: ColmapPairPlan,
        activeRetrieval: PairGraphRetrievalAttemptEvidence?,
        attempts: [PairGraphAttemptEvidence]
    )
    case terminalExact(
        reason: DescriptorMatcherRecoveryReason,
        recoveryLevel: PairGraphRecoveryLevel,
        activePlan: ColmapPairPlan,
        activeRetrieval: PairGraphRetrievalAttemptEvidence?,
        attempts: [PairGraphAttemptEvidence]
    )
}

struct RestoredPairGraphRecovery: Sendable, Equatable {
    let state: RestoredPairGraphRecoveryState
    let pairingPolicy: ResolvedPairingPolicy
    let groups: [ColmapPairGroup]
    let planBinding: PairGraphPlanBinding
    let computeMode: GeometryRecoveryComputeMode
    let matchingDurationSeconds: Double
    let fallbackReasons: [String]

    var mode: PairGraphRecoveryMode {
        switch state {
        case .preparingPolicy, .matchingPolicy: .policy
        case .sameScheduleExact: .sameScheduleExact
        case .terminalExact: .terminalExact
        }
    }

    var exactRecoveryReason: DescriptorMatcherRecoveryReason? {
        switch state {
        case .preparingPolicy, .matchingPolicy: nil
        case .sameScheduleExact(let reason, _, _, _, _),
             .terminalExact(let reason, _, _, _, _):
            reason
        }
    }

    var phase: PairGraphRecoveryPhase {
        switch state {
        case .preparingPolicy: .preparing
        case .matchingPolicy, .sameScheduleExact, .terminalExact: .matching
        }
    }

    var activePlan: ColmapPairPlan {
        switch state {
        case .preparingPolicy(_, let activePlan, _),
             .matchingPolicy(_, let activePlan, _, _),
             .sameScheduleExact(_, _, let activePlan, _, _),
             .terminalExact(_, _, let activePlan, _, _):
            activePlan
        }
    }

    var activeRetrieval: PairGraphRetrievalAttemptEvidence? {
        switch state {
        case .preparingPolicy: nil
        case .matchingPolicy(_, _, let activeRetrieval, _),
             .sameScheduleExact(_, _, _, let activeRetrieval, _),
             .terminalExact(_, _, _, let activeRetrieval, _):
            activeRetrieval
        }
    }

    var recoveryLevel: PairGraphRecoveryLevel {
        switch state {
        case .preparingPolicy(let recoveryLevel, _, _),
             .matchingPolicy(let recoveryLevel, _, _, _),
             .sameScheduleExact(_, let recoveryLevel, _, _, _),
             .terminalExact(_, let recoveryLevel, _, _, _):
            recoveryLevel
        }
    }

    var attempts: [PairGraphAttemptEvidence] {
        switch state {
        case .preparingPolicy(_, _, let attempts),
             .matchingPolicy(_, _, _, let attempts),
             .sameScheduleExact(_, _, _, _, let attempts),
             .terminalExact(_, _, _, _, let attempts):
            attempts
        }
    }

    var retrievalWasScheduled: Bool {
        PairGraphRetrievalScheduling.isRequired(
            pairingPolicy: pairingPolicy,
            selectedFrameCount: activePlan.imageNames.count,
            requiresCrossClipRetrieval: planBinding.requiresCrossClipRetrieval
        )
    }

    var usedLocalVocabularyRetrieval: Bool {
        activeRetrieval != nil || attempts.contains(where: \.retrievalWasExecuted)
    }
}

enum PairGraphRecoveryStore {
    static let maximumBytes = 64 * 1_024 * 1_024

    static func load(
        from url: URL,
        projectPaths: ProjectPaths
    ) throws -> PairGraphRecoveryState {
        try Task.checkCancellation()
        try validateLocation(url, projectPaths: projectPaths)
        let data = try BoundedFileReader.readRegularFile(
            at: url,
            maximumBytes: maximumBytes
        )
        try Task.checkCancellation()
        guard !data.isEmpty else {
            throw PairGraphRecoveryStoreError.invalidState
        }
        let state: PairGraphRecoveryState
        do {
            state = try JSONDecoder().decode(PairGraphRecoveryState.self, from: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let envelope = try? JSONDecoder().decode(SchemaEnvelope.self, from: data),
               envelope.schemaVersion != PairGraphRecoveryState.currentSchemaVersion {
                throw PairGraphRecoveryStoreError.invalidSchema(envelope.schemaVersion)
            }
            throw PairGraphRecoveryStoreError.invalidState
        }
        try validate(state)
        try Task.checkCancellation()
        return state
    }

    static func loadBound(
        from url: URL,
        expectedImageNames: [String],
        expectedGroups: [ColmapPairGroup]? = nil,
        projectPaths: ProjectPaths
    ) throws -> PairGraphRecoveryState {
        try Task.checkCancellation()
        let state = try load(from: url, projectPaths: projectPaths)
        let selectedFramesDigest = try GeometryArtifactStore.selectedFramesDigest(
            orderedImageNames: expectedImageNames,
            projectPaths: projectPaths
        )
        guard state.imageNames == expectedImageNames,
              expectedGroups.map({ $0 == state.groups }) ?? true,
              state.selectedFramesDigest == selectedFramesDigest else {
            throw PairGraphRecoveryStoreError.invalidState
        }
        try Task.checkCancellation()
        return state
    }

    static func save(
        _ state: PairGraphRecoveryState,
        to url: URL,
        projectPaths: ProjectPaths
    ) throws {
        try Task.checkCancellation()
        try validateLocation(url, projectPaths: projectPaths)
        try validateExistingDestinationIfPresent(url)
        try validate(state)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(state)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PairGraphRecoveryStoreError.invalidState
        }
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw PairGraphRecoveryStoreError.invalidState
        }
        try Task.checkCancellation()
        try data.write(to: url, options: [.atomic])
    }

    static func validate(_ state: PairGraphRecoveryState) throws {
        try Task.checkCancellation()
        guard state.schemaVersion == PairGraphRecoveryState.currentSchemaVersion else {
            throw PairGraphRecoveryStoreError.invalidSchema(state.schemaVersion)
        }
        guard isSHA256(state.selectedFramesDigest),
              isSHA256(state.activePairListDigest),
              state.planBinding.isStructurallyValid,
              state.planBinding.pairingPolicy == state.pairingPolicy,
              state.planBinding.normalDescriptorMatcher == .faiss,
              state.planBinding.retrievalCandidateCount > 0,
              state.planBinding.retrievalNeighborCount > 0,
              state.planBinding.retrievalNeighborCount
                <= state.planBinding.retrievalCandidateCount,
              state.planBinding.retrievalQueryStride > 0,
              !state.groups.isEmpty,
              state.groups.allSatisfy({ !$0.imageNames.isEmpty }),
              state.groups.flatMap(\.imageNames) == state.imageNames,
              !state.planBinding.requiresCrossClipRetrieval
                || (state.groups.count > 1
                    && state.groups.allSatisfy(\.isVideo)),
              state.retrievalWasScheduled
                == PairGraphRetrievalScheduling.isRequired(
                    pairingPolicy: state.pairingPolicy,
                    selectedFrameCount: state.imageNames.count,
                    requiresCrossClipRetrieval:
                        state.planBinding.requiresCrossClipRetrieval
                ),
              !state.usedLocalVocabularyRetrieval || state.retrievalWasScheduled,
              state.imageNames.allSatisfy({ imageName in
                  !imageName.isEmpty
                      && imageName != "."
                      && imageName != ".."
                      && !imageName.contains("/")
                      && !imageName.contains("\\")
                      && !imageName.contains(where: \.isWhitespace)
                      && !imageName.utf8.contains(0)
              }) else {
            throw PairGraphRecoveryStoreError.invalidState
        }
        do {
            for attempt in state.attempts {
                let expectsRetrieval = PairGraphEvidenceStore.retrievalIsRequired(
                    pairingPolicy: state.pairingPolicy,
                    imageCount: state.imageNames.count,
                    recoveryLevel: attempt.artifact.recoveryLevel,
                    requiresCrossClipRetrieval:
                        state.planBinding.requiresCrossClipRetrieval
                )
                guard (attempt.retrieval != nil) == expectsRetrieval else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
                if let retrieval = attempt.retrieval {
                    try validateRetrievalBinding(
                        retrieval,
                        recoveryLevel: attempt.artifact.recoveryLevel,
                        state: state,
                        scheduledPairs: attempt.scheduledPairs
                    )
                }
            }
            let activeExpectsRetrieval = PairGraphEvidenceStore.retrievalIsRequired(
                pairingPolicy: state.pairingPolicy,
                imageCount: state.imageNames.count,
                recoveryLevel: state.activeRecoveryLevel,
                requiresCrossClipRetrieval:
                    state.planBinding.requiresCrossClipRetrieval
            )
            guard state.phase == .preparing
                    ? state.activeRetrieval == nil
                    : (state.activeRetrieval != nil) == activeExpectsRetrieval else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            if let activeRetrieval = state.activeRetrieval {
                try validateRetrievalBinding(
                    activeRetrieval,
                    recoveryLevel: state.activeRecoveryLevel,
                    state: state,
                    scheduledPairs: state.activeScheduledPairs
                )
                let scheduledNonlocalEdges = Set(state.activeScheduledPairs.compactMap { pair in
                    pair.role == .local
                        ? nil
                        : PairGraphRecoveryEdge(pair.firstImageName, pair.secondImageName)
                })
                let retrievalEdges: Set<PairGraphRecoveryEdge> = Set(
                    activeRetrieval.directedPairLines.compactMap { line in
                        let fields = line.split(whereSeparator: \.isWhitespace)
                        guard fields.count == 2 else { return nil }
                        return PairGraphRecoveryEdge(String(fields[0]), String(fields[1]))
                    }
                )
                guard state.usedLocalVocabularyRetrieval,
                      retrievalEdges.isSubset(of: scheduledNonlocalEdges) else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
            }
            let hasExecutedRetrieval = state.activeRetrieval != nil
                || state.attempts.contains(where: \.retrievalWasExecuted)
            guard state.usedLocalVocabularyRetrieval == hasExecutedRetrieval else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            if state.attempts.isEmpty {
                guard state.matchingDurationSeconds.isFinite else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
            } else {
                try PairGraphEvidenceStore.validateAttemptHistory(
                    imageNames: state.imageNames,
                    pairingPolicy: state.pairingPolicy,
                    attempts: state.attempts,
                    matchingDurationSeconds: state.matchingDurationSeconds,
                    fallbackReasons: state.fallbackReasons
                )
            }
            _ = try restoreValidated(state)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PairGraphRecoveryStoreError {
            throw error
        } catch {
            throw PairGraphRecoveryStoreError.invalidState
        }
        try Task.checkCancellation()
    }

    static func restore(
        _ state: PairGraphRecoveryState
    ) throws -> RestoredPairGraphRecovery {
        try validate(state)
        return try restoreValidated(state)
    }

    private static func restoreValidated(
        _ state: PairGraphRecoveryState
    ) throws -> RestoredPairGraphRecovery {
        try Task.checkCancellation()
        let activePlan = try ColmapPairPlan.persisted(
            imageNames: state.imageNames,
            scheduledPairs: state.activeScheduledPairs
        )
        guard activePlan.sha256 == state.activePairListDigest else {
            throw PairGraphRecoveryStoreError.invalidState
        }
        guard let lastAttempt = state.attempts.last else {
            guard state.mode == .policy,
                  state.exactRecoveryReason == nil,
                  state.phase == .preparing,
                  state.retrievalWasScheduled,
                  state.matchingDurationSeconds == 0,
                  Set(state.fallbackReasons).count == state.fallbackReasons.count,
                  state.fallbackReasons.allSatisfy({ reason in
                      let trimmed = reason.trimmingCharacters(
                          in: .whitespacesAndNewlines
                      )
                      return !trimmed.isEmpty
                          && trimmed == reason
                          && reason.utf8.count <= 512
                  }) else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            return RestoredPairGraphRecovery(
                state: .preparingPolicy(
                    recoveryLevel: state.activeRecoveryLevel,
                    activePlan: activePlan,
                    attempts: []
                ),
                pairingPolicy: state.pairingPolicy,
                groups: state.groups,
                planBinding: state.planBinding,
                computeMode: state.computeMode,
                matchingDurationSeconds: 0,
                fallbackReasons: state.fallbackReasons
            )
        }
        let lastPlan = try ColmapPairPlan.persisted(
            imageNames: state.imageNames,
            scheduledPairs: lastAttempt.scheduledPairs
        )
        if state.mode == .policy {
            guard state.exactRecoveryReason == nil,
                  lastAttempt.artifact.matcher == .faiss else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            let historicalLevel = PairGraphEvidenceStore.recoveryLevelIndex(
                lastAttempt.artifact.recoveryLevel
            )
            let activeLevel = PairGraphEvidenceStore.recoveryLevelIndex(state.activeRecoveryLevel)
            let restoredState: RestoredPairGraphRecoveryState
            switch state.phase {
            case .preparing:
                guard activeLevel > historicalLevel,
                      activeLevel - historicalLevel <= min(2, state.fallbackReasons.count),
                      activePlan == lastPlan else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
                restoredState = .preparingPolicy(
                    recoveryLevel: state.activeRecoveryLevel,
                    activePlan: activePlan,
                    attempts: state.attempts
                )
            case .matching:
                guard activePlan.isConnected,
                      activeLevel >= historicalLevel,
                      activeLevel - historicalLevel <= min(2, max(1, state.fallbackReasons.count)),
                      activeLevel != historicalLevel || activePlan == lastPlan,
                      activeLevel != historicalLevel || state.activeRetrieval == lastAttempt.retrieval else {
                    throw PairGraphRecoveryStoreError.invalidState
                }
                restoredState = .matchingPolicy(
                    recoveryLevel: state.activeRecoveryLevel,
                    activePlan: activePlan,
                    activeRetrieval: state.activeRetrieval,
                    attempts: state.attempts
                )
            }
            return RestoredPairGraphRecovery(
                state: restoredState,
                pairingPolicy: state.pairingPolicy,
                groups: state.groups,
                planBinding: state.planBinding,
                computeMode: state.computeMode,
                matchingDurationSeconds: state.matchingDurationSeconds,
                fallbackReasons: state.fallbackReasons
            )
        }
        if state.mode == .sameScheduleExact {
            let historicalLevel = PairGraphEvidenceStore.recoveryLevelIndex(
                lastAttempt.artifact.recoveryLevel
            )
            let activeLevel = PairGraphEvidenceStore.recoveryLevelIndex(state.activeRecoveryLevel)
            let exactTransitionIsPermitted = PairGraphEvidenceStore
                .permitsExactMatcherTransition(
                    after: lastAttempt.artifact,
                    reason: state.exactRecoveryReason,
                    imageCount: state.imageNames.count,
                    pairingPolicy: state.pairingPolicy
                )
            guard state.phase == .matching,
                  let reason = state.exactRecoveryReason,
                  activeLevel == historicalLevel,
                  activePlan == lastPlan,
                  DescriptorMatcherRecoveryPolicy.permitsExactRecovery(
                      scheduledPairCount: activePlan.pairs.count
                  ),
                  exactTransitionIsPermitted else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            return RestoredPairGraphRecovery(
                state: .sameScheduleExact(
                    reason: reason,
                    recoveryLevel: state.activeRecoveryLevel,
                    activePlan: activePlan,
                    activeRetrieval: state.activeRetrieval,
                    attempts: state.attempts
                ),
                pairingPolicy: state.pairingPolicy,
                groups: state.groups,
                planBinding: state.planBinding,
                computeMode: state.computeMode,
                matchingDurationSeconds: state.matchingDurationSeconds,
                fallbackReasons: state.fallbackReasons
            )
        }
        if state.mode == .terminalExact {
            guard state.phase == .matching,
                  let reason = state.exactRecoveryReason,
                  lastAttempt.artifact.matcher == .exact,
                  lastAttempt.artifact.outcome != .completed,
                  lastAttempt.artifact.exactRecoveryReason == reason,
                  state.attempts.count >= 2 else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            let previousAttempt = state.attempts[state.attempts.count - 2]
            let previousPlan = try ColmapPairPlan.persisted(
                imageNames: state.imageNames,
                scheduledPairs: previousAttempt.scheduledPairs
            )
            guard previousAttempt.artifact.recoveryLevel
                    == lastAttempt.artifact.recoveryLevel,
                  previousPlan == lastPlan,
                  activePlan == lastPlan,
                  PairGraphEvidenceStore.permitsExactMatcherTransition(
                    after: previousAttempt.artifact,
                    reason: reason,
                    imageCount: state.imageNames.count,
                    pairingPolicy: state.pairingPolicy
                  ) else {
                throw PairGraphRecoveryStoreError.invalidState
            }
            return RestoredPairGraphRecovery(
                state: .terminalExact(
                    reason: reason,
                    recoveryLevel: state.activeRecoveryLevel,
                    activePlan: activePlan,
                    activeRetrieval: state.activeRetrieval,
                    attempts: state.attempts
                ),
                pairingPolicy: state.pairingPolicy,
                groups: state.groups,
                planBinding: state.planBinding,
                computeMode: state.computeMode,
                matchingDurationSeconds: state.matchingDurationSeconds,
                fallbackReasons: state.fallbackReasons
            )
        }
        throw PairGraphRecoveryStoreError.invalidState
    }

    private static func validateRetrievalBinding(
        _ retrieval: PairGraphRetrievalAttemptEvidence,
        recoveryLevel: PairGraphRecoveryLevel,
        state: PairGraphRecoveryState,
        scheduledPairs: [ColmapScheduledPair]
    ) throws {
        try PairGraphEvidenceStore.validateRetrievalEvidence(
            retrieval,
            imageNames: state.imageNames
        )
        let expectedCandidateCount: Int
        let expectedNeighborCount: Int
        switch recoveryLevel {
        case .normal:
            expectedCandidateCount = state.planBinding.retrievalCandidateCount
            expectedNeighborCount = state.planBinding.retrievalNeighborCount
        case .expanded:
            switch state.pairingPolicy {
            case .unorderedRetrieval, .segmentedMixed:
                expectedCandidateCount = 40
                expectedNeighborCount = 16
            case .orderedContinuous, .orderedOrbit, .orderedWalkthrough,
                 .orderedLargeArea:
                expectedCandidateCount = state.planBinding.retrievalCandidateCount
                expectedNeighborCount = state.planBinding.retrievalNeighborCount
            }
        case .maximum:
            expectedCandidateCount = 80
            expectedNeighborCount = 32
        }
        let expectedQueries = try PipelineRunner.vocabularyRetrievalQueryImageNames(
            imageNames: state.imageNames,
            groups: state.groups,
            queryStride: state.planBinding.retrievalQueryStride,
            requiresCrossClipRetrieval:
                state.planBinding.requiresCrossClipRetrieval
        )
        let expectedMinimumSeparation: Int
        switch (state.planBinding.requiresCrossClipRetrieval, state.pairingPolicy) {
        case (true, _):
            expectedMinimumSeparation = 0
        case (false, .orderedContinuous), (false, .orderedOrbit),
             (false, .orderedWalkthrough), (false, .orderedLargeArea):
            expectedMinimumSeparation = max(12, state.imageNames.count / 10)
        case (false, .segmentedMixed), (false, .unorderedRetrieval):
            expectedMinimumSeparation = 0
        }
        guard retrieval.engine == state.planBinding.retrievalEngine,
              retrieval.queryImageNames == expectedQueries,
              retrieval.queryStride == state.planBinding.retrievalQueryStride,
              retrieval.candidateCount == expectedCandidateCount,
              retrieval.returnedNeighborCount == expectedNeighborCount,
              retrieval.minimumFrameSeparation == expectedMinimumSeparation else {
            throw PairGraphRecoveryStoreError.invalidState
        }
        let scheduledNonlocalEdges = Set(scheduledPairs.compactMap { pair in
            pair.role == .local
                ? nil
                : PairGraphRecoveryEdge(pair.firstImageName, pair.secondImageName)
        })
        let retrievalEdges: Set<PairGraphRecoveryEdge> = Set(
            retrieval.directedPairLines.compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2 else { return nil }
            return PairGraphRecoveryEdge(String(fields[0]), String(fields[1]))
            }
        )
        guard retrievalEdges.isSubset(of: scheduledNonlocalEdges) else {
            throw PairGraphRecoveryStoreError.invalidState
        }
    }

    private static func validateLocation(
        _ url: URL,
        projectPaths: ProjectPaths
    ) throws {
        let expected: URL
        do {
            expected = try projectPaths.validateReservedProjectPath(
                url,
                relativePath: "SfM/pair_graph_recovery.json"
            )
        } catch {
            throw PairGraphRecoveryStoreError.invalidLocation
        }
        let parentValues = try expected.deletingLastPathComponent().resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )
        guard parentValues.isDirectory == true,
              parentValues.isSymbolicLink != true else {
            throw PairGraphRecoveryStoreError.invalidLocation
        }
    }

    private static func validateExistingDestinationIfPresent(_ url: URL) throws {
        let fileManager = FileManager.default
        let isSymbolicLink = (try? fileManager.destinationOfSymbolicLink(
            atPath: url.path
        )) != nil
        guard fileManager.fileExists(atPath: url.path) || isSymbolicLink else {
            return
        }
        do {
            _ = try BoundedFileReader.readRegularFile(
                at: url,
                maximumBytes: maximumBytes
            )
        } catch {
            throw PairGraphRecoveryStoreError.invalidLocation
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }

    private struct SchemaEnvelope: Decodable { let schemaVersion: Int }
}

private struct PairGraphRecoveryEdge: Hashable {
    let first: String
    let second: String

    init(_ lhs: String, _ rhs: String) {
        if lhs < rhs {
            first = lhs
            second = rhs
        } else {
            first = rhs
            second = lhs
        }
    }
}

enum PairGraphRecoveryStoreError: Error, LocalizedError, Equatable {
    case invalidLocation
    case invalidSchema(Int)
    case invalidState
    case terminalExactRecovery
    case conflictingCompletedEvidence

    var errorDescription: String? {
        switch self {
        case .invalidLocation:
            return "Pair-graph recovery state must stay at its canonical project path."
        case .invalidSchema(let schema):
            return "Unsupported pair-graph recovery schema \(schema)."
        case .invalidState:
            return "Pair-graph recovery state is incomplete or inconsistent."
        case .terminalExactRecovery:
            return "The one permitted exact-matching recovery already failed."
        case .conflictingCompletedEvidence:
            return "Completed matching evidence conflicts with the pending recovery state."
        }
    }
}
