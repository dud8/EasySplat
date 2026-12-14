import Darwin
import Foundation

final class GeometryWorkerExecutionRecorder: @unchecked Sendable {
    private enum QuarantineReason: String {
        case corrupt = "worker_execution.corrupt-"
        case staleBudget = "worker_execution.stale-budget-"
        case staleRuntimeClosure = "worker_execution.stale-runtime-closure-"
    }

    private enum BaselineState {
        case pendingQuarantine(reason: QuarantineReason, safeResumeBoundary: PipelineStage)
        case missingBaseline(safeResumeBoundary: PipelineStage)
        case ready(quarantinedBoundary: PipelineStage?, activeMappingAttemptOrdinal: Int?)

        var safeResumeBoundary: PipelineStage? {
            switch self {
            case .pendingQuarantine(_, let boundary), .missingBaseline(let boundary): boundary
            case .ready(let boundary, _): boundary
            }
        }

        var activeMappingAttemptOrdinal: Int? {
            if case .ready(_, let ordinal) = self { return ordinal }
            return nil
        }
    }

    private let lock = NSLock()
    private let paths: ProjectPaths
    private let budget: GeometryWorkerBudget
    private let runtimeClosure: ColmapRuntimeClosureEvidence
    private var artifact: GeometryWorkerExecutionArtifact
    private var baselineState: BaselineState

    var maximumSafeResumeBoundary: PipelineStage? {
        lock.withLock { baselineState.safeResumeBoundary }
    }

    var maximumRecordedMappingAttemptOrdinal: Int {
        lock.withLock {
            artifact.mappingAndRefinementInvocations.compactMap(\.mappingAttemptOrdinal).max() ?? 0
        }
    }

    func successfulModelConverterInvocationCount(mappingAttemptOrdinal: Int) -> Int {
        lock.withLock {
            artifact.mappingAndRefinementInvocations.count {
                $0.mappingAttemptOrdinal == mappingAttemptOrdinal && $0.command == .modelConverter && $0.succeeded
            }
        }
    }

    func modelConverterInvocationCount(mappingAttemptOrdinal: Int) -> Int {
        lock.withLock {
            artifact.mappingAndRefinementInvocations.count {
                $0.mappingAttemptOrdinal == mappingAttemptOrdinal && $0.command == .modelConverter
            }
        }
    }

    func modelConverterInvocation(mappingAttemptOrdinal: Int, oneBasedOrdinal: Int) -> ColmapWorkerInvocationEvidence? {
        lock.withLock {
            let invocations = artifact.mappingAndRefinementInvocations.filter {
                $0.mappingAttemptOrdinal == mappingAttemptOrdinal && $0.command == .modelConverter
            }
            guard oneBasedOrdinal > 0, oneBasedOrdinal <= invocations.count else { return nil }
            return invocations[oneBasedOrdinal - 1]
        }
    }

    func hasSuccessfulVocabularyRetrieval(attemptOrdinal: Int) -> Bool {
        lock.withLock {
            artifact.vocabularyRetrievalInvocations.contains {
                $0.succeeded && $0.pairExecution?.attemptOrdinal == attemptOrdinal
            }
        }
    }

    func matchingInvocations(attemptOrdinal: Int) -> [ColmapWorkerInvocationEvidence] {
        lock.withLock {
            artifact.matchingInvocations.filter { $0.pairExecution?.attemptOrdinal == attemptOrdinal }
        }
    }

    init(
        paths: ProjectPaths,
        budget: GeometryWorkerBudget,
        runtimeClosure: ColmapRuntimeClosureEvidence,
        resumeAfter lastCompletedStage: PipelineStage?,
        inputHasVideos: Bool,
        resetForPlanChange: Bool = false
    ) throws {
        self.paths = paths
        self.budget = budget
        self.runtimeClosure = runtimeClosure
        guard runtimeClosure.isValid else { throw GeometryWorkerExecutionArtifactError.invalidRuntimeClosure }
        artifact = Self.emptyArtifact(budget: budget, runtimeClosure: runtimeClosure)
        baselineState = .ready(quarantinedBoundary: nil, activeMappingAttemptOrdinal: nil)

        let url = GeometryWorkerExecutionArtifactStore.canonicalURL(for: paths)
        let fallbackBoundary: PipelineStage = inputHasVideos ? .importInput : .selectFrames
        if Self.pathEntryExists(at: url) {
            var quarantineReason: QuarantineReason?
            do {
                artifact = try GeometryWorkerExecutionArtifactStore.load(from: url, projectPaths: paths)
                if artifact.colmapRuntimeClosure != runtimeClosure {
                    quarantineReason = .staleRuntimeClosure
                } else if resetForPlanChange {
                    artifact.resolvedBudget = budget
                    clearStagesAfter(lastCompletedStage)
                } else if artifact.resolvedBudget != budget {
                    quarantineReason = .staleBudget
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                quarantineReason = .corrupt
            }
            if let quarantineReason {
                try Self.validateLedger(at: url, paths: paths)
                artifact = Self.emptyArtifact(budget: budget, runtimeClosure: runtimeClosure)
                baselineState = .pendingQuarantine(reason: quarantineReason, safeResumeBoundary: fallbackBoundary)
            }
        } else if Self.evidenceShouldExist(after: lastCompletedStage, inputHasVideos: inputHasVideos) {
            baselineState = .missingBaseline(safeResumeBoundary: fallbackBoundary)
        }
        artifact.vocabularyRetrievalInvocations = Self.retrievalReceiptsWithoutRedundantDuplicates(
            artifact.vocabularyRetrievalInvocations
        )
    }

    // The old record authenticates the last solve until the new plan is durable.
    func commitRecoveryBaseline() throws {
        try lock.withLock {
            let url = GeometryWorkerExecutionArtifactStore.canonicalURL(for: paths)
            switch baselineState {
            case .pendingQuarantine(let reason, let boundary):
                try Self.quarantineLedger(at: url, paths: paths, reason: reason)
                if Self.pathEntryExists(at: url) {
                    throw GeometryWorkerExecutionArtifactError.invalidLocation
                }
                baselineState = .ready(quarantinedBoundary: boundary, activeMappingAttemptOrdinal: nil)
            case .missingBaseline(let boundary):
                if Self.pathEntryExists(at: url) {
                    throw GeometryWorkerExecutionArtifactError.invalidLocation
                }
                baselineState = .ready(quarantinedBoundary: boundary, activeMappingAttemptOrdinal: nil)
            case .ready(let quarantinedBoundary, _):
                if quarantinedBoundary != nil && Self.pathEntryExists(at: url) {
                    throw GeometryWorkerExecutionArtifactError.invalidLocation
                }
            }
            try persistLocked()
        }
    }

    func record(_ invocation: ColmapWorkerInvocationEvidence) throws {
        try lock.withLock {
            var invocation = invocation
            switch invocation.command {
            case .featureExtractor, .featureImporter:
                guard invocation.mappingAttemptOrdinal == nil else {
                    throw GeometryWorkerExecutionArtifactError.invalidMappingAttemptOrdinal
                }
                artifact.featureExtractionInvocations.append(invocation)
            case .matchesImporter:
                guard invocation.mappingAttemptOrdinal == nil else {
                    throw GeometryWorkerExecutionArtifactError.invalidMappingAttemptOrdinal
                }
                artifact.matchingInvocations.append(invocation)
            case .localVocabularyRetriever:
                guard invocation.mappingAttemptOrdinal == nil else {
                    throw GeometryWorkerExecutionArtifactError.invalidMappingAttemptOrdinal
                }
                if invocation.succeeded, let binding = invocation.pairExecution,
                   let existing = artifact.rejectedVocabularyRetrievalInvocations.first(where: {
                       $0.invocation.pairExecution?.retrievalRequestDigest == binding.retrievalRequestDigest
                           && $0.invocation.pairExecution?.retrievalOutputDigest == binding.retrievalOutputDigest
                   }) {
                    guard existing.invocation == invocation else {
                        throw GeometryWorkerExecutionArtifactError.incompleteStage
                    }
                    return
                }
                if let ordinal = invocation.pairExecution?.attemptOrdinal,
                   let superseded = artifact.vocabularyRetrievalInvocations.firstIndex(where: {
                       $0.pairExecution?.attemptOrdinal == ordinal
                   }) {
                    artifact.vocabularyRetrievalInvocations[superseded] = invocation
                } else {
                    artifact.vocabularyRetrievalInvocations.append(invocation)
                }
            case .mapper, .pointTriangulator, .bundleAdjuster, .modelAnalyzer, .modelConverter:
                guard invocation.mappingAttemptOrdinal == nil,
                      let activeMappingAttemptOrdinal = baselineState.activeMappingAttemptOrdinal else {
                    throw GeometryWorkerExecutionArtifactError.invalidMappingAttemptOrdinal
                }
                invocation.mappingAttemptOrdinal = activeMappingAttemptOrdinal
                artifact.mappingAndRefinementInvocations.append(invocation)
            }
            try persistLocked()
        }
    }

    func rejectCompletedVocabularyRetrieval(
        pairAttemptOrdinal: Int,
        planBinding: PairGraphPlanBinding,
        recoveryLevel: PairGraphRecoveryLevel,
        imageNames: [String],
        groups: [ColmapPairGroup],
        retrieval: PairGraphRetrievalAttemptEvidence,
        durationSeconds: Double
    ) throws {
        try lock.withLock {
            let requestDigest = PairGraphEvidenceStore.retrievalRequestDigest(retrieval)
            let outputDigest = retrieval.outputDigest
            if artifact.rejectedVocabularyRetrievalInvocations.contains(where: {
                $0.pairingPolicy == planBinding.pairingPolicy
                    && $0.planBinding == planBinding
                    && $0.recoveryLevel == recoveryLevel
                    && $0.imageNames == imageNames
                    && $0.groups == groups
                    && $0.retrieval == retrieval
                    && $0.invocation.pairExecution?.attemptOrdinal == pairAttemptOrdinal
                    && $0.invocation.pairExecution?.retrievalRequestDigest == requestDigest
                    && $0.invocation.pairExecution?.retrievalOutputDigest == outputDigest
            }) { return }

            let matches = artifact.vocabularyRetrievalInvocations.indices.filter {
                let inv = artifact.vocabularyRetrievalInvocations[$0]
                return inv.command == .localVocabularyRetriever && inv.succeeded
                    && inv.pairExecution?.attemptOrdinal == pairAttemptOrdinal
                    && inv.pairExecution?.retrievalRequestDigest == requestDigest
                    && inv.pairExecution?.retrievalOutputDigest == outputDigest
            }
            guard matches.count <= 1 else { throw GeometryWorkerExecutionArtifactError.incompleteStage }

            var candidate = artifact
            let invocation: ColmapWorkerInvocationEvidence
            if let index = matches.first {
                invocation = candidate.vocabularyRetrievalInvocations.remove(at: index)
            } else if let prior = candidate.rejectedVocabularyRetrievalInvocations.last(where: {
                $0.invocation.pairExecution?.attemptOrdinal == pairAttemptOrdinal
                    && $0.invocation.pairExecution?.retrievalRequestDigest == requestDigest
                    && $0.invocation.pairExecution?.retrievalOutputDigest == outputDigest
            }) {
                invocation = prior.invocation
            } else {
                throw GeometryWorkerExecutionArtifactError.incompleteStage
            }
            candidate.rejectedVocabularyRetrievalInvocations.append(
                RejectedVocabularyRetrievalExecutionEvidence(
                    retrievalAttemptOrdinal: candidate.rejectedVocabularyRetrievalInvocations.count + 1,
                    pairingPolicy: planBinding.pairingPolicy,
                    planBinding: planBinding,
                    recoveryLevel: recoveryLevel,
                    imageNames: imageNames,
                    groups: groups,
                    invocation: invocation,
                    retrieval: retrieval,
                    durationSeconds: durationSeconds
                )
            )
            try candidate.validate(expectedBudget: budget)
            try GeometryWorkerExecutionArtifactStore.save(
                candidate,
                to: GeometryWorkerExecutionArtifactStore.canonicalURL(for: paths),
                expectedBudget: budget,
                projectPaths: paths
            )
            artifact = candidate
        }
    }

    func discardPairPreparationWithoutMatcher(attemptOrdinal: Int) throws {
        try lock.withLock {
            guard attemptOrdinal > 0,
                  !artifact.matchingInvocations.contains(where: { $0.pairExecution?.attemptOrdinal == attemptOrdinal }) else {
                throw GeometryWorkerExecutionArtifactError.invalidInvocationCount
            }
            artifact.vocabularyRetrievalInvocations.removeAll { $0.pairExecution?.attemptOrdinal == attemptOrdinal }
            try persistLocked()
        }
    }

    func discardUnacceptedMatcherInvocation(attemptOrdinal: Int) throws {
        try lock.withLock {
            guard attemptOrdinal > 0 else { throw GeometryWorkerExecutionArtifactError.invalidInvocationCount }
            let before = artifact.matchingInvocations.count
            artifact.matchingInvocations.removeAll { $0.pairExecution?.attemptOrdinal == attemptOrdinal }
            guard artifact.matchingInvocations.count != before else { return }
            try persistLocked()
        }
    }

    func beginMappingAttempt() throws -> Int {
        try lock.withLock {
            guard case .ready(let quarantinedBoundary, let activeOrdinal) = baselineState else {
                throw GeometryWorkerExecutionArtifactError.invalidLocation
            }
            let maxRecorded = artifact.mappingAndRefinementInvocations.compactMap(\.mappingAttemptOrdinal).max() ?? 0
            let allocatedMax = max(maxRecorded, activeOrdinal ?? 0)
            guard allocatedMax < GeometryRecoveryState.maximumMappingAttemptCount else {
                throw GeometryRecoveryState.ValidationError.invalidMappingAttemptCount
            }
            let ordinal = allocatedMax + 1
            baselineState = .ready(quarantinedBoundary: quarantinedBoundary, activeMappingAttemptOrdinal: ordinal)
            if artifact.mappingAndRefinementInvocations.contains(where: {
                $0.command == .mapper && $0.succeeded && $0.mapperExecution?.evaluation?.status == .accepted
            }) {
                artifact.mappingAndRefinementInvocations.removeAll()
                try persistLocked()
            }
            return ordinal
        }
    }

    func recordMapperEvaluation(mappingAttemptOrdinal: Int, evaluation: ColmapMapperEvaluationEvidence) throws {
        try lock.withLock {
            guard mappingAttemptOrdinal > 0, evaluation.isValid else {
                throw GeometryWorkerExecutionArtifactError.incompleteStage
            }
            let matches = artifact.mappingAndRefinementInvocations.indices.filter {
                let inv = artifact.mappingAndRefinementInvocations[$0]
                return inv.command == .mapper && inv.mappingAttemptOrdinal == mappingAttemptOrdinal && inv.succeeded
            }
            guard matches.count == 1, let index = matches.first else {
                throw GeometryWorkerExecutionArtifactError.incompleteStage
            }
            if let existing = artifact.mappingAndRefinementInvocations[index].mapperExecution?.evaluation {
                guard existing == evaluation else { throw GeometryWorkerExecutionArtifactError.incompleteStage }
                return
            }
            guard artifact.mappingAndRefinementInvocations[index].mapperExecution != nil else {
                throw GeometryWorkerExecutionArtifactError.incompleteStage
            }
            var candidate = artifact
            candidate.mappingAndRefinementInvocations[index].mapperExecution?.evaluation = evaluation
            try candidate.validate(expectedBudget: budget)
            try GeometryWorkerExecutionArtifactStore.save(
                candidate,
                to: GeometryWorkerExecutionArtifactStore.canonicalURL(for: paths),
                expectedBudget: budget,
                projectPaths: paths
            )
            artifact = candidate
        }
    }

    func invalidate(startingAt stage: PipelineStage) throws {
        try lock.withLock {
            let stages = PipelineStage.allCases
            let startIndex = stages.firstIndex(of: stage) ?? 0
            let completedBoundary: PipelineStage? = startIndex > 0 ? stages[startIndex - 1] : nil
            clearStagesAfter(completedBoundary)
            if startIndex <= (stages.firstIndex(of: .sfmMapping) ?? 5),
               case .ready(let quarantinedBoundary, _) = baselineState {
                baselineState = .ready(quarantinedBoundary: quarantinedBoundary, activeMappingAttemptOrdinal: nil)
            }
            try persistLocked()
        }
    }

    func recordVideoSourceAnalysis(videoSourceCount: Int, snapshot: VideoSourceAnalysisConcurrencySnapshot) throws {
        try lock.withLock {
            artifact.videoSourceAnalysis = VideoSourceAnalysisExecutionEvidence(
                videoSourceCount: videoSourceCount,
                startedAnalysisTaskCount: snapshot.startedAnalysisTaskCount,
                peakInFlightAnalysisTaskCount: snapshot.peakInFlightAnalysisTaskCount
            )
            try persistLocked()
        }
    }

    func validatedArtifact() throws -> GeometryWorkerExecutionArtifact {
        try lock.withLock {
            try artifact.validate(expectedBudget: budget)
            return artifact
        }
    }

    func rebindColmapRuntimeClosure(_ closure: ColmapRuntimeClosureEvidence) throws {
        try lock.withLock {
            guard closure.isValid, closure == runtimeClosure else {
                throw GeometryWorkerExecutionArtifactError.invalidRuntimeClosure
            }
            artifact.colmapRuntimeClosure = closure
            try persistLocked()
        }
    }

    private func clearStagesAfter(_ lastCompletedStage: PipelineStage?) {
        let stages = PipelineStage.allCases
        guard let lastCompletedStage, let completedIndex = stages.firstIndex(of: lastCompletedStage) else {
            artifact = Self.emptyArtifact(budget: budget, runtimeClosure: runtimeClosure)
            return
        }
        func completed(_ stage: PipelineStage) -> Bool {
            (stages.firstIndex(of: stage) ?? .max) <= completedIndex
        }
        if !completed(.extractFrames) {
            artifact.videoSourceAnalysis = VideoSourceAnalysisExecutionEvidence(
                videoSourceCount: 0, startedAnalysisTaskCount: 0, peakInFlightAnalysisTaskCount: 0
            )
        }
        if !completed(.sfmFeatures) {
            artifact.featureExtractionInvocations.removeAll(keepingCapacity: false)
        }
        if !completed(.sfmMatching) {
            artifact.matchingInvocations.removeAll(keepingCapacity: false)
            artifact.vocabularyRetrievalInvocations.removeAll(keepingCapacity: false)
            artifact.rejectedVocabularyRetrievalInvocations.removeAll(keepingCapacity: false)
        }
        if !completed(.sfmMapping) {
            artifact.mappingAndRefinementInvocations.removeAll(keepingCapacity: false)
        }
    }

    private static func emptyArtifact(
        budget: GeometryWorkerBudget,
        runtimeClosure: ColmapRuntimeClosureEvidence
    ) -> GeometryWorkerExecutionArtifact {
        GeometryWorkerExecutionArtifact(
            colmapRuntimeClosure: runtimeClosure,
            resolvedBudget: budget,
            featureExtractionInvocations: [],
            matchingInvocations: [],
            vocabularyRetrievalInvocations: [],
            mappingAndRefinementInvocations: [],
            videoSourceAnalysis: VideoSourceAnalysisExecutionEvidence(
                videoSourceCount: 0, startedAnalysisTaskCount: 0, peakInFlightAnalysisTaskCount: 0
            )
        )
    }

    private static func evidenceShouldExist(after lastCompletedStage: PipelineStage?, inputHasVideos: Bool) -> Bool {
        guard let lastCompletedStage,
              let completedIndex = PipelineStage.allCases.firstIndex(of: lastCompletedStage),
              let evidenceIndex = PipelineStage.allCases.firstIndex(of: inputHasVideos ? .extractFrames : .sfmFeatures) else {
            return false
        }
        return completedIndex >= evidenceIndex
    }

    private static func pathEntryExists(at url: URL) -> Bool {
        var metadata = stat()
        return Darwin.lstat(url.path, &metadata) == 0 || errno != ENOENT
    }

    private static func validateLedger(at url: URL, paths: ProjectPaths) throws {
        do {
            _ = try paths.validateReservedProjectPath(url, relativePath: "SfM/worker_execution.json")
        } catch {
            throw GeometryWorkerExecutionArtifactError.invalidLocation
        }
        var source = stat()
        guard Darwin.lstat(url.path, &source) == 0,
              (source.st_mode & S_IFMT) == S_IFREG,
              source.st_nlink == 1 else {
            throw GeometryWorkerExecutionArtifactError.invalidLocation
        }
    }

    private static func quarantineLedger(at url: URL, paths: ProjectPaths, reason: QuarantineReason) throws {
        try validateLedger(at: url, paths: paths)
        let fileName = reason.rawValue + UUID().uuidString.lowercased() + ".json"
        let destination = paths.logsURL.appendingPathComponent(fileName)
        do {
            _ = try paths.validateReservedProjectPath(destination, relativePath: "Logs/\(fileName)")
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            throw GeometryWorkerExecutionArtifactError.invalidLocation
        }
    }

    private static func retrievalReceiptsWithoutRedundantDuplicates(
        _ invocations: [ColmapWorkerInvocationEvidence]
    ) -> [ColmapWorkerInvocationEvidence] {
        var kept: [ColmapWorkerInvocationEvidence] = []
        for invocation in invocations {
            guard invocation.succeeded, let binding = invocation.pairExecution else {
                kept.append(invocation)
                continue
            }
            guard !kept.contains(invocation) else { continue }
            kept.removeAll { superseded in
                guard !superseded.succeeded, let failed = superseded.pairExecution else { return false }
                return failed.attemptOrdinal == binding.attemptOrdinal
                    && failed.retrievalRequestDigest == binding.retrievalRequestDigest
            }
            kept.append(invocation)
        }
        return kept
    }

    private func persistLocked() throws {
        try GeometryWorkerExecutionArtifactStore.save(
            artifact,
            to: GeometryWorkerExecutionArtifactStore.canonicalURL(for: paths),
            expectedBudget: budget,
            projectPaths: paths
        )
    }
}
