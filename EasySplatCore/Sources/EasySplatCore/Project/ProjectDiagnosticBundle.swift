import Foundation

public enum ProjectDiagnosticBundle {
    public static let defaultTailLineLimit = 120
    public static let defaultTailByteLimit = 32 * 1024
    public static let machineReadableSchemaVersion = 19

    public static func sanitizeForSharing(
        _ text: String,
        projectURL: URL? = nil
    ) -> String {
        var sensitiveValues: [String] = []
        if let projectURL {
            sensitiveValues.append(projectURL.lastPathComponent)
            if let metadata = try? ProjectMetadataStore.load(
                from: ProjectPaths(root: projectURL).metadataURL
            ) {
                sensitiveValues.append(metadata.title)
                sensitiveValues.append(metadata.id.uuidString)
            }
        }
        return HomePathSanitizer(projectURL: projectURL, sensitiveValues: sensitiveValues).sanitize(text)
    }

    // includeNotes stays false by default, dont want random Discord bug reports leaking peoples notes
    public static func build(
        projectURL: URL,
        hardwareLine: String? = nil,
        includeNotes: Bool = false,
        now: Date = Date(),
        tailLineLimit: Int = defaultTailLineLimit,
        tailByteLimit: Int = defaultTailByteLimit
    ) -> String? {
        let paths = ProjectPaths(root: projectURL)
        let snapshot = try? ProjectArtifactSnapshotStore.load(
            projectURL: projectURL,
            validationDepth: .quick
        )
        guard let metadata = snapshot?.metadata
                ?? (try? ProjectMetadataStore.load(from: paths.metadataURL)) else {
            return nil
        }
        let geometry = snapshot?.geometryArtifact
        let training = snapshot?.trainingArtifact
        let pathSanitizer = HomePathSanitizer(
            projectURL: projectURL,
            sensitiveValues: [metadata.title, metadata.id.uuidString, projectURL.lastPathComponent]
        )
        let pairMatchingRecovery = validatedPairMatchingRecovery(
            metadata: metadata,
            paths: paths
        )
        let rejectedVocabularyRetrievals = validatedRejectedVocabularyRetrievals(
            metadata: metadata,
            paths: paths
        )

        var sections: [String] = []
        sections.append(buildHeader(metadata: metadata, now: now, hardwareLine: hardwareLine.map(pathSanitizer.sanitize), includeNotes: includeNotes))

        if includeNotes,
           let notes = metadata.notes?.trimmingCharacters(in: .whitespacesAndNewlines),
           !notes.isEmpty {
            let cap = 2048
            let truncated = String(notes.prefix(cap))
            let sanitized = pathSanitizer.sanitize(truncated)
            let suffix = notes.count > cap ? "\n…(notes truncated to \(cap) characters)" : ""
            sections.append("## Notes\n\(sanitized)\(suffix)")
        }
        if let reconstructionSection = reconstructionSection(
            metadata: metadata,
            geometry: geometry,
            sanitizer: pathSanitizer
        ) {
            sections.append(reconstructionSection)
        }
        if let timingSection = stageTimingSection(metadata: metadata) {
            sections.append(timingSection)
        }
        if let stateSection = stateSection(
            metadata: metadata,
            training: training,
            pairMatchingRecovery: pairMatchingRecovery,
            rejectedVocabularyRetrievals: rejectedVocabularyRetrievals,
            sanitizer: pathSanitizer
        ) {
            sections.append(stateSection)
        }
        if let machineSection = machineReadableSection(
            metadata: metadata,
            geometry: geometry,
            training: training,
            pairMatchingRecovery: pairMatchingRecovery,
            rejectedVocabularyRetrievals: rejectedVocabularyRetrievals,
            sanitizer: pathSanitizer
        ) {
            sections.append(machineSection)
        }

        let logSources: [(label: String, url: URL)] = [
            ("pipeline.log", paths.pipelineLogURL),
            ("colmap.log", paths.colmapLogURL),
            ("da3.log", paths.da3LogURL),
            ("msplat.log", paths.msplatLogURL)
        ]
        for source in logSources {
            guard (try? paths.projectRelativePath(for: source.url)) != nil else { continue }
            if let tail = logTailSection(label: source.label, url: source.url, sanitizer: pathSanitizer, tailLineLimit: tailLineLimit, tailByteLimit: tailByteLimit) {
                sections.append(tail)
            }
        }

        return sections.joined(separator: "\n\n")
    }

    private static func buildHeader(
        metadata: ProjectMetadata,
        now: Date,
        hardwareLine: String?,
        includeNotes: Bool
    ) -> String {
        var lines: [String] = []
        lines.append("# EasySplat Diagnostic Bundle")
        lines.append("Generated: \(iso8601(now))")
        lines.append("Privacy: \(includeNotes ? "notes opted in" : "notes excluded by default")")
        lines.append("Created: \(iso8601(metadata.createdAt))")
        let options = metadata.requestedRunOptions
        lines.append("Options: capture=\(options.capturePath.rawValue) detail=\(options.detailProfile.rawValue)")
        if let workers = metadata.resolvedRunPlan?.geometryWorkerBudget {
            let videoSourceLimit = workers.maximumConcurrentVideoSourceAnalysisTasks
            let clipNoun = videoSourceLimit == 1 ? "clip" : "clips"
            lines.append(
                "Geometry workers: extract \(workers.featureExtractionWorkers), "
                    + "match \(workers.coupledMatchingWorkers), "
                    + "retrieve \(workers.vocabularyRetrievalWorkers)"
            )
            lines.append(
                "Video source analysis: up to "
                    + "\(videoSourceLimit) \(clipNoun) at once"
            )
        }
        switch metadata.input {
        case .video(let files):
            lines.append("Input: \(files.count) video(s)")
        case .photos:
            lines.append("Input: photos folder")
        case .mixed(let videos, _):
            lines.append("Input: mixed (\(videos.count) videos + photos folder)")
        case .dataset(let kind, _):
            lines.append("Input: \(kind.rawValue) dataset")
        }
        for (index, receipt) in (metadata.videoInputReceipts ?? []).enumerated() {
            guard let trim = receipt.trim else { continue }
            lines.append(String(
                format: "Video %d trim: %.3f-%.3f s (%.3f s of %.3f s, %d frames)",
                locale: posixLocale,
                index + 1,
                trim.startSeconds,
                trim.endSeconds,
                trim.keptSeconds,
                receipt.durationSeconds,
                receipt.decodedFrameCount
            ))
        }
        if let hardwareLine, !hardwareLine.isEmpty {
            lines.append("Hardware: \(hardwareLine)")
        }
        return lines.joined(separator: "\n")
    }

    private static func reconstructionSection(
        metadata: ProjectMetadata,
        geometry: GeometryArtifact?,
        sanitizer: HomePathSanitizer
    ) -> String? {
        guard let geometry else { return nil }
        let mapping = geometry.mapping
        var lines: [String] = ["## Reconstruction"]
        lines.append("Solver: \(sanitizer.sanitize(geometry.solverVersion))")
        lines.append("Registered: \(geometry.registeredViewCount) / \(geometry.totalViewCount)")
        lines.append("Points: \(geometry.pointCount)")
        lines.append("Observations: \(geometry.observationCount)")
        lines.append(
            "Median residual: \(String(format: "%.3f px", locale: posixLocale, geometry.medianPixelResidual))"
        )
        lines.append(
            "P90 residual: \(String(format: "%.3f px", locale: posixLocale, geometry.p90PixelResidual))"
        )
        if let grouping = geometry.cameraGroupingReceipt {
            lines.append(
                "Camera grouping: \(grouping.mode.rawValue), \(geometry.totalViewCount) images, "
                    + "\(grouping.cameraCountBefore) to \(grouping.cameraCountAfter) cameras"
            )
        }
        lines.append(
            "Models: \(mapping.modelCount) "
                + "(largest \(mapping.largestModelRegisteredViewCount), "
                + "second \(mapping.secondLargestModelRegisteredViewCount))"
        )
        lines.append("Union registered: \(mapping.unionRegisteredViewCount)")
        lines.append("Mapping attempts: \(mapping.attemptCount)")
        lines.append(
            "Accepted mapping attempt: \(mapping.acceptedMappingAttemptOrdinal)"
        )
        let invocationLabel = mapping.acceptedRefinementInvocationCount == 1
            ? "invocation"
            : "invocations"
        let refinementName = switch mapping.acceptedRefinementKind {
        case .incrementalGlobal: "Incremental global"
        case .seededBundleAdjustment: "Seeded bundle adjustment"
        }
        lines.append(
            "Accepted refinement: \(refinementName) "
                + "(\(mapping.acceptedRefinementInvocationCount) \(invocationLabel))"
        )
        if let plannedCadence = mapping.plannedIncrementalCadence,
           plannedCadence != mapping.incrementalCadence {
            lines.append(
                "Bundle adjustment plan: local \(plannedCadence.localMaxRefinements), "
                    + "global \(String(format: "%.1f", locale: posixLocale, plannedCadence.globalFramesRatio))× frames / "
                    + "\(String(format: "%.1f", locale: posixLocale, plannedCadence.globalPointsRatio))× points, "
                    + "up to \(plannedCadence.globalMaxRefinements) refinements"
            )
        }
        if let cadence = mapping.incrementalCadence {
            let label = mapping.plannedIncrementalCadence == cadence
                ? "Bundle adjustment"
                : "Bundle adjustment accepted"
            lines.append(
                "\(label): local \(cadence.localMaxRefinements), "
                    + "global \(String(format: "%.1f", locale: posixLocale, cadence.globalFramesRatio))× frames / "
                    + "\(String(format: "%.1f", locale: posixLocale, cadence.globalPointsRatio))× points, "
                    + "up to \(cadence.globalMaxRefinements) refinements"
            )
        }
        if let trigger = mapping.cadenceFallbackTrigger {
            lines.append("Bundle adjustment retry trigger: \(trigger.rawValue)")
        }
        if let fallbackReason = mapping.fallbackReason {
            lines.append("Mapping fallback: \(sanitizer.sanitize(fallbackReason))")
        }
        return lines.joined(separator: "\n")
    }

    private static func stageTimingSection(metadata: ProjectMetadata) -> String? {
        let timings = metadata.stageTimings ?? []
        guard metadata.createToViewerReadySeconds != nil || !timings.isEmpty else { return nil }
        var lines: [String] = ["## Stage Timings"]
        func duration(_ seconds: Double) -> String {
            guard seconds >= 0, let rounded = Int(exactly: seconds.rounded()) else { return "Unavailable" }
            return "\(rounded)s"
        }
        if let total = metadata.createToViewerReadySeconds {
            lines.append("Create-to-viewer-ready: \(duration(total))")
        }
        for record in timings.sorted(by: { $0.startedAt < $1.startedAt }) {
            lines.append("\(record.stage.rawValue): \(duration(record.durationSeconds))")
        }
        if let total = timings.totalDurationSeconds {
            lines.append("Stage total: \(duration(total))")
        }
        return lines.joined(separator: "\n")
    }

    private static func stateSection(
        metadata: ProjectMetadata,
        training: TrainingArtifact?,
        pairMatchingRecovery: PairGraphRecoveryState?,
        rejectedVocabularyRetrievals: [RejectedVocabularyRetrievalExecutionEvidence],
        sanitizer: HomePathSanitizer
    ) -> String? {
        var lines: [String] = ["## Pipeline State"]
        lines.append("Current stage: \(metadata.state.stage.rawValue)")
        if let lastFailureAt = metadata.lastFailureAt {
            lines.append("Last failure: \(iso8601(lastFailureAt))")
        }
        if let lastError = metadata.state.lastError, !lastError.isEmpty {
            lines.append("Last error: \(sanitizer.sanitize(lastError))")
        }
        if let checkpoint = metadata.checkpoint {
            lines.append("Checkpoint stage: \(checkpoint.stage.rawValue)")
            if let progress = checkpoint.progressFraction {
                lines.append("Checkpoint progress: \(String(format: "%.1f%%", locale: posixLocale, progress * 100))")
            }
            if let message = checkpoint.message, !message.isEmpty {
                lines.append("Checkpoint message: \(sanitizer.sanitize(message))")
            }
        }
        if let recovery = metadata.geometryRecovery {
            lines.append("Recovery backend: \(recovery.activeBackend.rawValue)")
            lines.append("Recovery mapping attempts: \(recovery.mappingAttemptCount)")
            if let mode = recovery.colmapComputeMode {
                lines.append("Recovery compute: \(mode.rawValue)")
            }
            if let level = recovery.pendingPairRecoveryLevel {
                lines.append("Pending pair recovery: \(level.rawValue)")
            }
            if let trigger = recovery.cadenceFallbackTrigger {
                lines.append("Recovery cadence retry: \(trigger.rawValue)")
            }
            if let pairAttempt = recovery.acceptedPairAttemptOrdinal {
                lines.append("Recovery pair attempt: \(pairAttempt)")
            }
            for reason in recovery.mappingFallbackReasons {
                lines.append("Recovery reason: \(sanitizer.sanitize(reason))")
            }
        }
        if let trainingResource = trainingResourceEvidence(training: training) {
            lines.append(
                "Training memory: \(trainingResource.memoryBudgetBytes) bytes budgeted of "
                    + "\(trainingResource.admission.allowedTrainerBytes) bytes admitted; "
                    + "\(trainingResource.peakMemoryBytes) bytes peak"
            )
        }
        if let pairMatchingRecovery {
            lines.append("Matching attempts: \(pairMatchingRecovery.attempts.count)")
            lines.append(String(
                format: "Matching time: %.2fs",
                locale: posixLocale,
                pairMatchingRecovery.matchingDurationSeconds
            ))
            for attempt in pairMatchingRecovery.attempts.map(\.artifact) {
                lines.append(
                    "Matching attempt \(attempt.attemptNumber): "
                        + "\(attempt.matcher.rawValue), \(attempt.outcome.rawValue), "
                        + "\(attempt.scheduledPairCount) scheduled, "
                        + "\(attempt.attemptedPairCount) attempted, "
                        + "\(attempt.rawMatchedPairCount) raw, "
                        + "\(attempt.spatiallyVerifiedPairCount) verified, "
                        + String(format: "%.2fs", locale: posixLocale, attempt.durationSeconds)
                )
            }
        }
        if !rejectedVocabularyRetrievals.isEmpty {
            lines.append(
                "Rejected retrieval attempts: \(rejectedVocabularyRetrievals.count)"
            )
            for attempt in rejectedVocabularyRetrievals {
                let noNeighborCount = attempt.retrieval.queryOutcomes.count {
                    $0.status == .noRankedNeighbors
                }
                lines.append(
                    "Retrieval rejection \(attempt.retrievalAttemptOrdinal): "
                        + "\(attempt.recoveryLevel.rawValue), "
                        + "\(attempt.retrieval.queryOutcomes.count) queries, "
                        + "\(noNeighborCount) without ranked neighbors, "
                        + String(format: "%.2fs", locale: posixLocale, attempt.durationSeconds)
                )
            }
        }
        if lines.count == 1 { return nil }
        return lines.joined(separator: "\n")
    }

    private static func machineReadableSection(
        metadata: ProjectMetadata,
        geometry: GeometryArtifact?,
        training: TrainingArtifact?,
        pairMatchingRecovery: PairGraphRecoveryState?,
        rejectedVocabularyRetrievals: [RejectedVocabularyRetrievalExecutionEvidence],
        sanitizer: HomePathSanitizer
    ) -> String? {
        guard geometry != nil
            || metadata.geometryRecovery != nil
            || training != nil
            || (metadata.stageTimings?.isEmpty == false)
            || metadata.createToViewerReadySeconds != nil
            || metadata.lastFailureAt != nil
            || !rejectedVocabularyRetrievals.isEmpty else {
            return nil
        }
        struct DiagnosticMapping: Encodable {
            var modelCount: Int
            var largestModelRegisteredViewCount: Int
            var secondLargestModelRegisteredViewCount: Int
            var unionRegisteredViewCount: Int
            var attemptCount: Int
            var acceptedMappingAttemptOrdinal: Int
            var acceptedRefinementKind: String
            var acceptedRefinementInvocationCount: Int
            var plannedIncrementalCadence: IncrementalMappingCadenceArtifact?
            var incrementalCadence: IncrementalMappingCadenceArtifact?
            var cadenceFallbackTrigger: String?
            var fallbackReason: String?

            init(_ mapping: MappingArtifact, sanitizer: HomePathSanitizer) {
                modelCount = mapping.modelCount
                largestModelRegisteredViewCount = mapping.largestModelRegisteredViewCount
                secondLargestModelRegisteredViewCount = mapping.secondLargestModelRegisteredViewCount
                unionRegisteredViewCount = mapping.unionRegisteredViewCount
                attemptCount = mapping.attemptCount
                acceptedMappingAttemptOrdinal = mapping.acceptedMappingAttemptOrdinal
                acceptedRefinementKind = mapping.acceptedRefinementKind.rawValue
                acceptedRefinementInvocationCount = mapping.acceptedRefinementInvocationCount
                plannedIncrementalCadence = mapping.plannedIncrementalCadence
                incrementalCadence = mapping.incrementalCadence
                cadenceFallbackTrigger = mapping.cadenceFallbackTrigger?.rawValue
                fallbackReason = mapping.fallbackReason.map(sanitizer.sanitize)
            }
        }
        struct DiagnosticReconstruction: Encodable {
            var solverVersion: String
            var registeredViewCount: Int
            var totalViewCount: Int
            var pointCount: Int
            var observationCount: Int
            var medianPixelResidual: Double
            var p90PixelResidual: Double
            var residualProvenance: String

            init(_ geometry: GeometryArtifact, sanitizer: HomePathSanitizer) {
                solverVersion = sanitizer.sanitize(geometry.solverVersion)
                registeredViewCount = geometry.registeredViewCount
                totalViewCount = geometry.totalViewCount
                pointCount = geometry.pointCount
                observationCount = geometry.observationCount
                medianPixelResidual = geometry.medianPixelResidual
                p90PixelResidual = geometry.p90PixelResidual
                residualProvenance = sanitizer.sanitize(geometry.residualProvenance)
            }
        }
        struct DiagnosticGeometryRecovery: Encodable {
            var activeBackend: String
            var mappingAttemptCount: Int
            var mappingFallbackReasons: [String]
            var pendingPairRecoveryLevel: String?
            var colmapComputeMode: String?
            var plannedIncrementalCadence: IncrementalMappingCadenceArtifact?
            var activeIncrementalCadence: IncrementalMappingCadenceArtifact?
            var cadenceFallbackTrigger: String?
            var acceptedPairAttemptOrdinal: Int?
            var pairListDigest: String?
            var matchingDatabaseDigest: String?

            init(_ recovery: GeometryRecoveryState, sanitizer: HomePathSanitizer) {
                activeBackend = recovery.activeBackend.rawValue
                mappingAttemptCount = recovery.mappingAttemptCount
                mappingFallbackReasons = recovery.mappingFallbackReasons.map(sanitizer.sanitize)
                pendingPairRecoveryLevel = recovery.pendingPairRecoveryLevel?.rawValue
                colmapComputeMode = recovery.colmapComputeMode?.rawValue
                plannedIncrementalCadence = recovery.plannedIncrementalCadence
                activeIncrementalCadence = recovery.activeIncrementalCadence
                cadenceFallbackTrigger = recovery.cadenceFallbackTrigger?.rawValue
                acceptedPairAttemptOrdinal = recovery.acceptedPairAttemptOrdinal
                pairListDigest = recovery.pairListDigest.map(sanitizer.sanitize)
                matchingDatabaseDigest = recovery.matchingDatabaseDigest.map(sanitizer.sanitize)
            }
        }
        struct DiagnosticPairMatchingRecovery: Encodable {
            var attempts: [PairMatchingAttemptArtifact]
            var matchingDurationSeconds: Double

            init(_ recovery: PairGraphRecoveryState) {
                attempts = recovery.attempts.map(\.artifact)
                matchingDurationSeconds = recovery.matchingDurationSeconds
            }
        }
        struct DiagnosticRejectedVocabularyRetrieval: Encodable {
            var retrievalAttemptOrdinal: Int
            var pairAttemptOrdinal: Int
            var pairingPolicy: String
            var recoveryLevel: String
            var selectedViewCount: Int
            var queryCount: Int
            var noRankedNeighborQueryCount: Int
            var candidateCount: Int
            var returnedNeighborCount: Int
            var durationSeconds: Double
            var retrievalRequestDigest: String
            var retrievalOutputDigest: String

            init(_ evidence: RejectedVocabularyRetrievalExecutionEvidence, sanitizer: HomePathSanitizer) {
                retrievalAttemptOrdinal = evidence.retrievalAttemptOrdinal
                pairAttemptOrdinal = evidence.invocation.pairExecution?.attemptOrdinal ?? 0
                pairingPolicy = evidence.pairingPolicy.rawValue
                recoveryLevel = evidence.recoveryLevel.rawValue
                selectedViewCount = evidence.imageNames.count
                queryCount = evidence.retrieval.queryOutcomes.count
                noRankedNeighborQueryCount = evidence.retrieval.queryOutcomes.count {
                    $0.status == .noRankedNeighbors
                }
                candidateCount = evidence.retrieval.candidateCount
                returnedNeighborCount = evidence.retrieval.returnedNeighborCount
                durationSeconds = evidence.durationSeconds
                retrievalRequestDigest = sanitizer.sanitize(evidence.invocation.pairExecution?.retrievalRequestDigest ?? "")
                retrievalOutputDigest = sanitizer.sanitize(evidence.invocation.pairExecution?.retrievalOutputDigest ?? "")
            }
        }
        struct Payload: Encodable {
            var schemaVersion: Int
            var requestedRunOptions: RequestedRunOptions
            var resolvedGeometryExecutionBudget: GeometryWorkerBudget?
            var reconstruction: DiagnosticReconstruction?
            var cameraGrouping: ColmapCameraGroupingReceipt?
            var mapping: DiagnosticMapping?
            var geometryRecovery: DiagnosticGeometryRecovery?
            var pairMatchingRecovery: DiagnosticPairMatchingRecovery?
            var rejectedVocabularyRetrievalAttempts: [
                DiagnosticRejectedVocabularyRetrieval
            ]
            var trainingResource: TrainingResourceDiagnosticEvidence?
            var stageTimings: [StageTimingRecord]?
            var createToViewerReadySeconds: Double?
            var lastFailureAt: Date?
        }
        // Redact free text before encoding. A title like "42" or "stage" must
        // never replace a number, a key or a typed enum in the JSON.
        let payload = Payload(
            schemaVersion: ProjectDiagnosticBundle.machineReadableSchemaVersion,
            requestedRunOptions: metadata.requestedRunOptions,
            resolvedGeometryExecutionBudget: metadata.resolvedRunPlan?.geometryWorkerBudget,
            reconstruction: geometry.map { DiagnosticReconstruction($0, sanitizer: sanitizer) },
            cameraGrouping: geometry?.cameraGroupingReceipt.map { grouping in
                ColmapCameraGroupingReceipt(
                    mode: grouping.mode, cameraCountBefore: grouping.cameraCountBefore,
                    cameraCountAfter: grouping.cameraCountAfter,
                    groupedVideoSourceCount: grouping.groupedVideoSourceCount,
                    groups: grouping.groups.map {
                        ColmapCameraGroupReceipt(
                            sourceGroupID: sanitizer.sanitize($0.sourceGroupID),
                            memberCount: $0.memberCount, canonicalCameraID: $0.canonicalCameraID
                        )
                    }
                )
            },
            mapping: geometry.map { DiagnosticMapping($0.mapping, sanitizer: sanitizer) },
            geometryRecovery: metadata.geometryRecovery.map { DiagnosticGeometryRecovery($0, sanitizer: sanitizer) },
            pairMatchingRecovery: pairMatchingRecovery.map(
                DiagnosticPairMatchingRecovery.init
            ),
            rejectedVocabularyRetrievalAttempts: rejectedVocabularyRetrievals.map {
                DiagnosticRejectedVocabularyRetrieval($0, sanitizer: sanitizer)
            },
            trainingResource: trainingResourceEvidence(training: training),
            stageTimings: metadata.stageTimings,
            createToViewerReadySeconds: metadata.createToViewerReadySeconds,
            lastFailureAt: metadata.lastFailureAt
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return "## Metrics (machine readable)\n```json\n\(json)\n```"
    }

    private static func validatedPairMatchingRecovery(
        metadata: ProjectMetadata,
        paths: ProjectPaths
    ) -> PairGraphRecoveryState? {
        guard let geometryRecovery = metadata.geometryRecovery,
              case .colmap(let computeMode, let pendingLevel?, _, _, _)? = try? geometryRecovery.resolvedBackendState(),
              let state = try? PairGraphRecoveryStore.loadBound(
                  from: paths.pairGraphRecoveryURL,
                  expectedImageNames: geometryRecovery.orderedImageNames,
                  projectPaths: paths
              ),
              state.activeRecoveryLevel == pendingLevel,
              state.computeMode == computeMode,
              state.fallbackReasons == geometryRecovery.mappingFallbackReasons else {
            return nil
        }
        return state
    }

    private static func validatedRejectedVocabularyRetrievals(
        metadata: ProjectMetadata,
        paths: ProjectPaths
    ) -> [RejectedVocabularyRetrievalExecutionEvidence] {
        guard let plan = metadata.resolvedRunPlan,
              let artifact = try? GeometryWorkerExecutionArtifactStore.load(
                from: paths.workerExecutionURL,
                expectedBudget: plan.geometryWorkerBudget,
                projectPaths: paths
              ),
              artifact.rejectedVocabularyRetrievalInvocations.allSatisfy({
                  $0.pairingPolicy == plan.pairingPolicy
                      && $0.planBinding == PairGraphPlanBinding(plan)
              }) else {
            return []
        }
        if let recovery = metadata.geometryRecovery,
           !artifact.rejectedVocabularyRetrievalInvocations.allSatisfy({
               $0.imageNames == recovery.orderedImageNames
           }) {
            return []
        }
        return artifact.rejectedVocabularyRetrievalInvocations
    }

    private static func trainingResourceEvidence(
        training: TrainingArtifact?
    ) -> TrainingResourceDiagnosticEvidence? {
        guard let training,
              TrainingMemoryBudget.isValid(training.resourceAdmission),
              let memoryBudgetBytes = UInt64(exactly: training.memoryBudgetBytes),
              memoryBudgetBytes > 0,
              memoryBudgetBytes <= training.resourceAdmission.allowedTrainerBytes,
              let peakMemoryBytes = UInt64(exactly: training.peakMemoryBytes),
              let growthCount = UInt64(exactly: training.rasterExactBufferGrowthCount),
              let bytesAdded = UInt64(exactly: training.rasterExactBufferBytesAdded) else {
            return nil
        }
        return TrainingResourceDiagnosticEvidence(
            admission: training.resourceAdmission,
            memoryBudgetBytes: memoryBudgetBytes,
            peakMemoryBytes: peakMemoryBytes,
            rasterExactBufferGrowthCount: growthCount,
            rasterExactBufferBytesAdded: bytesAdded
        )
    }

    private static func logTailSection(
        label: String,
        url: URL,
        sanitizer: HomePathSanitizer,
        tailLineLimit: Int,
        tailByteLimit: Int
    ) -> String? {
        guard let tail = boundedTail(of: url, byteLimit: tailByteLimit), !tail.isEmpty else { return nil }
        let limitedByLines = TextTails.tailLines(tail, limit: tailLineLimit, byteLimit: tailByteLimit)
        let sanitized = sanitizer.sanitize(limitedByLines)
        return "## \(label) (tail)\n```\n\(sanitized)\n```"
    }

    private static func boundedTail(of url: URL, byteLimit: Int) -> String? {
        guard byteLimit > 0 else { return nil }
        guard let tail = try? BoundedFileReader.readRegularFileTail(
            at: url,
            maximumBytes: byteLimit
        ), !tail.data.isEmpty else { return nil }
        // chopping tail by bytes can slice right thru a multi-byte utf8 emoji and make String(data:encoding:.utf8) return nil for the whole log
        var trimmed = tail.data
        if !tail.startsAtFileBeginning {
            while let first = trimmed.first, first & 0b1100_0000 == 0b1000_0000 {
                trimmed.removeFirst()
            }
        }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}


struct HomePathSanitizer {
    let homePath: String
    let sensitiveValues: [String]
    private let pathExpressions: [NSRegularExpression]
    private let sensitiveExpressions: [NSRegularExpression]

    init(homePath: String = NSHomeDirectory(), projectURL: URL? = nil, sensitiveValues: [String] = []) {
        self.homePath = homePath
        self.sensitiveValues = sensitiveValues
        self.pathExpressions = Self.makePathExpressions(homePath: homePath, projectURL: projectURL)
        self.sensitiveExpressions = Self.makeSensitiveExpressions(for: sensitiveValues)
    }

    func sanitize(_ text: String) -> String {
        var sanitized = text
        for expr in pathExpressions {
            let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = expr.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "<redacted-path>")
        }
        sanitized = sanitized.replacingOccurrences(of: "<redacted-path><redacted-path>", with: "<redacted-path>")
        for expr in sensitiveExpressions {
            let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = expr.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "<redacted>")
        }
        return sanitized
    }

    private static func makePathExpressions(homePath: String, projectURL: URL?) -> [NSRegularExpression] {
        // Match whole arguments before a path with spaces can be partially redacted.
        let prefix = #"(?:file:|(?:\\?/(?:Users|Volumes|private|tmp|var)|~)\\?/)"#
        let quoted = [
            #"(?<=\\")\#(prefix)[^"\r\n]*?(?=\\")"#,
            #"(?<=")\#(prefix)(?:[^"\\\r\n]|\\.)*(?=")"#,
        ]
        var patterns = [
            // Logs can refer to a previous bundle name, including spaces.
            #"(?i)(?:\\?/EasySplat(?: |%20)Projects)?\\?/[^/\r\n]+\.easysplatproj\b(?:\\?/[^\s"'<>`|)\\\]]*)*"#,
            #"file:(?:\\?/)?(?:\\?/)?(?:\\?/)[^\s"'<>`|)\\\]]+"#,
            #"(?<![A-Za-z0-9._-])(?:\\?/Users|\\?/Volumes|\\?/private\\?/var|\\?/private\\?/tmp|\\?/var|\\?/tmp)(?:\\?/[^\s"'<>`|)\\\]]*)+"#,
            #"(?:(?<=^)|(?<=[\s"'=:(]))~(?:\\?/[^\s"'<>`|)\\\]]*)?"#,
        ]
        if !homePath.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: homePath)
            let jsonEscaped = NSRegularExpression.escapedPattern(
                for: homePath.replacingOccurrences(of: "/", with: #"\/"#)
            )
            patterns.insert(#"(?:\#(escaped)|\#(jsonEscaped))(?:\\?/[^\s"'<>`|)\\\]]*)*"#, at: 2)
        }
        // Older logs can contain unquoted paths.
        if let projectURL, projectURL.isFileURL {
            for root in Set([projectURL.path, projectURL.resolvingSymlinksInPath().path]) where root.count > 1 {
                let path = root.split(separator: "/", omittingEmptySubsequences: false)
                    .map { NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined(separator: #"\\?/"#)
                patterns.insert(#"(?i)\#(path)(?:\\?/[^\s"'<>`|)\\\]]*)*"#, at: 0)
            }
        }
        return (quoted + patterns).compactMap { try? NSRegularExpression(pattern: $0) }
    }

    // macOS/APFS loves NFD decomposed unicode while Swift/JSON is NFC, gotta match both or project titles still leak
    private static func makeSensitiveExpressions(for values: [String]) -> [NSRegularExpression] {
        var representations = Set<String>()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        for value in values where !value.isEmpty {
            for normalized in [
                value,
                value.precomposedStringWithCanonicalMapping,
                value.decomposedStringWithCanonicalMapping,
            ] {
                representations.insert(normalized)
                if let encoded = normalized.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                    representations.insert(encoded)
                }
                if let encodedData = try? encoder.encode(normalized),
                   let encodedString = String(data: encodedData, encoding: .utf8),
                   encodedString.count >= 2 {
                    representations.insert(String(encodedString.dropFirst().dropLast()))
                }
            }
        }
        return representations.sorted {
            $0.count == $1.count ? ($0 < $1) : ($0.count > $1.count)
        }.compactMap { representation in
            let escaped = NSRegularExpression.escapedPattern(for: representation)
            return try? NSRegularExpression(pattern: "(?i)(?<![A-Za-z0-9])\(escaped)(?![A-Za-z0-9])")
        }
    }
}
