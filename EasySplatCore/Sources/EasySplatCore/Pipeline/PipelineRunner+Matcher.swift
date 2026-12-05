import Darwin
import Foundation

struct ColmapMatchReuseSource {
    let attemptOrdinal: Int
    let schedule: ColmapPairSchedule
    let digests: ColmapDatabaseDigests
    let policy: ColmapRunner.MatchingPolicy
}

private final class ColmapMatchingProgressState: @unchecked Sendable {
    private let lock = NSLock()
    private var latestBlockMessage: String?

    func updateBlockMessage(_ message: String) {
        lock.lock()
        latestBlockMessage = message
        lock.unlock()
    }

    func blockMessage() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return latestBlockMessage
    }
}

extension PipelineRunner {
    private static let maximumGeneratedPairListBytes = 64 * 1_024 * 1_024

    func writeColmapPairList(_ pairs: [String], fileName: String, paths: ProjectPaths) throws -> URL {
        let url = paths.colmapSeedURL.appendingPathComponent(fileName)
        try (pairs.joined(separator: "\n") + "\n").write(
            to: url,
            atomically: true,
            encoding: .utf8
        )
        return url
    }

    func writeColmapPairPlan(
        _ plan: ColmapPairPlan,
        attemptNumber: Int,
        paths: ProjectPaths
    ) throws -> URL {
        let url = paths.colmapSeedURL.appendingPathComponent(
            "match_pairs_attempt_\(attemptNumber).txt"
        )
        try plan.serializedData.write(to: url, options: .atomic)
        guard plan.validates(try Data(contentsOf: url)) else {
            throw PipelineError.outputMissing
        }
        return url
    }

    func writeVocabularyQueryList(
        _ imageNames: [String],
        recoveryLevel: PairGraphRecoveryLevel,
        paths: ProjectPaths
    ) throws -> URL {
        guard !imageNames.isEmpty,
              Set(imageNames).count == imageNames.count,
              imageNames.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }) else {
            throw ColmapPairPlanningError.invalidPairPlan
        }
        return try writeColmapPairList(
            imageNames,
            fileName: "retrieval_queries_\(recoveryLevel.rawValue).txt",
            paths: paths
        )
    }

    func writeVocabularyImageGroupList(
        _ contract: VocabularyRetrievalImageGroupContract,
        recoveryLevel: PairGraphRecoveryLevel,
        paths: ProjectPaths
    ) throws -> URL {
        guard !contract.canonicalLines.isEmpty,
              contract.digest == PairGraphEvidenceStore.imageGroupListDigest(
                  policy: contract.policy,
                  canonicalLines: contract.canonicalLines
              ) else {
            throw ColmapPairPlanningError.invalidPairPlan
        }
        let url = paths.colmapSeedURL.appendingPathComponent(
            "retrieval_image_groups_\(recoveryLevel.rawValue).txt"
        )
        try contract.serializedData.write(to: url, options: .atomic)
        guard try BoundedFileReader.readRegularFile(
            at: url,
            maximumBytes: Self.maximumGeneratedPairListBytes
        ) == contract.serializedData else {
            throw ColmapPairPlanningError.invalidPairPlan
        }
        return url
    }

    func readGeneratedPairLines(from url: URL) throws -> [String] {
        let data = try BoundedFileReader.readRegularFile(
            at: url,
            maximumBytes: Self.maximumGeneratedPairListBytes
        )
        guard let text = String(data: data, encoding: .utf8) else {
            throw ColmapPairPlanningError.invalidPairPlan
        }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    func runExpandedColmapMatchReuse(
        source: ColmapMatchReuseSource,
        schedule: ColmapPairSchedule,
        paths: ProjectPaths,
        colmapToolLog: ToolLogWriter,
        randomSeed: UInt64,
        options: ColmapOptions,
        pairContext: ColmapPairWorkerInvocationContext,
        runtimeClosure: ColmapRuntimeClosureEvidence,
        revalidateProjectRoot: () throws -> Void,
        emit: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws -> ColmapPairGraphInspection? {
        guard source.policy == (try ColmapRunner.matchingPolicy(
            randomSeed: randomSeed,
            options: options
        )) else { return nil }
        let novelPairs = ColmapDatabaseMatchStore.incrementalNovelPairs(
            previous: source.schedule.pairs,
            expanded: schedule.pairs
        )
        guard !novelPairs.isEmpty, novelPairs.count < schedule.pairs.count else {
            return nil
        }

        try revalidateProjectRoot()
        let database = paths.colmapDatabaseURL
        let directory = database.deletingLastPathComponent().appendingPathComponent(
            ".expanded-matching-\(UUID().uuidString)",
            isDirectory: true
        )
        guard Darwin.mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        let scratch = directory.appendingPathComponent(database.lastPathComponent)
        let reuse = try ColmapDatabaseMatchStore.prepareIncrementalReuse(
            source: database,
            scratch: scratch,
            previous: source.schedule,
            expanded: schedule,
            expectedSourceDigests: source.digests
        )
        let pairList = directory.appendingPathComponent("novel_pairs.txt")
        try (reuse.novelPairs.map(\.line).joined(separator: "\n") + "\n")
            .write(to: pairList, atomically: true, encoding: .utf8)
        var boundContext = pairContext
        boundContext.matchReuse = ColmapMatchReuseEvidence(
            sourceAttemptOrdinal: source.attemptOrdinal,
            importedPairCount: reuse.novelPairs.count,
            importedPairListDigest: PairGraphEvidence.digest(of: reuse.novelPairs)
        )
        let deltaContext = boundContext
        try revalidateProjectRoot()
        try await runColmapMatcherAttempt(
            stage: .sfmMatching,
            paths: paths,
            database: scratch,
            colmapToolLog: colmapToolLog,
            expectedPairs: reuse.novelPairs.count,
            progressStart: 0,
            progressSpan: 1,
            blockMessageFallback: "Matching additional pairs",
            invokeMatcher: { onLog in
                try await self.tooling.colmap.runMatchesImporter(
                    colmapPath: self.config.toolchain.colmap,
                    database: scratch,
                    matchListPath: pairList,
                    matchType: "pairs",
                    randomSeed: randomSeed,
                    options: options,
                    pairContext: deltaContext,
                    expectedRuntimeClosure: runtimeClosure,
                    onLog: onLog
                )
            },
            emit: emit
        )
        try ColmapDatabaseMatchStore.mergeIncrementalReuse(reuse, at: scratch)
        try ColmapDatabaseDurability.seal(at: scratch)
        let inspection = try ColmapPairGraphInspector(databaseURL: scratch)
            .inspect(schedule: schedule, completion: .succeeded)
        guard inspection.featureDatabaseDigest == source.digests.feature else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try Task.checkCancellation()
        try revalidateProjectRoot()
        try reuse.verifySourceUnchanged()
        guard Darwin.rename(scratch.path, database.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        emit(.stageLog(
            stage: .sfmMatching,
            line: "Reused \(reuse.reusedPairCount) pair results and matched \(reuse.novelPairs.count) additional pairs.",
            isError: false
        ))
        return inspection
    }

    func runColmapMatcherAttempt(
        stage: PipelineStage,
        paths: ProjectPaths,
        database: URL? = nil,
        colmapToolLog: ToolLogWriter,
        expectedPairs: Int,
        progressStart: Double,
        progressSpan: Double,
        blockMessageFallback: String,
        invokeMatcher: @escaping (@escaping @Sendable (String, Bool) -> Void) async throws -> Void,
        emit: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        let state = ColmapMatchingProgressState()
        let blockProgress = ColmapMatchingProgressTracker()
        let onLog: @Sendable (String, Bool) -> Void = { line, isErr in
            colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line)
            let sanitized = Self.sanitizeToolLogLine(line)
            let effectiveIsErr = Self.normalizedToolLogIsError(sanitized, isError: isErr)
            if Self.shouldEmitToolLogLine(sanitized, isError: effectiveIsErr) {
                emit(.stageLog(stage: stage, line: sanitized, isError: effectiveIsErr))
            }
            if let update = blockProgress.ingest(line) {
                state.updateBlockMessage(update.message)
            }
        }

        let poller = ColmapDatabaseProgressPoller(
            databasePath: database ?? paths.colmapDatabaseURL
        )
        let pollTask = Task.detached(priority: .utility) {
            [expectedPairs, poller, state, emit, stage, progressStart, progressSpan, blockMessageFallback] in
            let denom = max(1, expectedPairs)
            var lastFraction: Double = 0
            var lastProcessed = -1
            var lastEmit = Date.distantPast

            while !Task.isCancelled {
                var processed = (try? poller.readAttemptedPairCount()) ?? 0
                if lastProcessed >= 0, processed < lastProcessed {
                    processed = lastProcessed
                }
                let rawFraction = Double(processed) / Double(denom)
                let clamped = max(0, min(0.99, rawFraction))
                if clamped > lastFraction {
                    lastFraction = clamped
                }

                let now = Date()
                let shouldEmitZeroHeartbeat = processed == 0 && now.timeIntervalSince(lastEmit) >= 10
                if processed != lastProcessed || shouldEmitZeroHeartbeat {
                    lastProcessed = processed
                    lastEmit = now
                    let base = state.blockMessage()
                    let message: String
                    if let base {
                        message = "\(base), pairs \(processed)/\(denom)"
                    } else {
                        message = "\(blockMessageFallback) (pairs \(processed)/\(denom))"
                    }
                    let scaled = min(0.99, progressStart + lastFraction * progressSpan)
                    emit(.stageProgress(stage: stage, fraction: scaled, message: message))
                }

                try? await Task.sleep(for: .seconds(1))
            }
        }
        do {
            try await invokeMatcher(onLog)
        } catch {
            pollTask.cancel()
            await pollTask.value
            throw error
        }
        pollTask.cancel()
        await pollTask.value
    }
}
