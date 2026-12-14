import Darwin
import Foundation

struct ColmapMatchReuseSource {
    let attemptOrdinal: Int
    let schedule: ColmapPairSchedule
    let digests: ColmapDatabaseDigests
    let policy: ColmapRunner.MatchingPolicy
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
        let data = plan.serializedData
        guard plan.validates(data) else {
            throw PipelineError.outputMissing
        }
        try data.write(to: url, options: .atomic)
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
        let data = contract.serializedData
        guard data.count <= Self.maximumGeneratedPairListBytes else {
            throw ColmapPairPlanningError.invalidPairPlan
        }
        try data.write(to: url, options: .atomic)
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
        guard let deltaContext = pairContext.withMatchReuse(ColmapMatchReuseEvidence(
            sourceAttemptOrdinal: source.attemptOrdinal,
            importedPairCount: reuse.novelPairs.count,
            importedPairListDigest: PairGraphEvidence.digest(of: reuse.novelPairs)
        )) else {
            throw PairGraphEvidenceStoreError.invalidEvidence
        }
        try revalidateProjectRoot()
        try await runColmapMatcherAttempt(
            colmapToolLog: colmapToolLog, expectedPairs: reuse.novelPairs.count,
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
        colmapToolLog: ToolLogWriter,
        expectedPairs: Int,
        invokeMatcher: (@escaping @Sendable (String, Bool) -> Void) async throws -> Void,
        emit: @escaping @Sendable (PipelineEvent) -> Void
    ) async throws {
        // The importer switches journal modes at startup and commits only at the end.
        // A reader can block that switch and cannot see any intermediate counts.
        @Sendable func report(_ count: Int) {
            emit(.stageProgress(
                stage: .sfmMatching, fraction: min(0.99, Double(count) / Double(max(1, expectedPairs))),
                message: "Matching views (pairs \(count)/\(expectedPairs))"
            ))
        }
        // Older matchers do not report pair counts.
        emit(.stageProgress(stage: .sfmMatching, fraction: -1, message: "Matching views"))
        try await invokeMatcher { line, isErr in
            colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line)
            if let marker = line.range(of: "EasySplat matched pairs "),
               let count = Int(line[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)),
               count > 0, count <= expectedPairs {
                report(count)
                return
            }
            let sanitized = Self.sanitizeToolLogLine(line)
            let effectiveIsErr = Self.normalizedToolLogIsError(sanitized, isError: isErr)
            if Self.shouldEmitToolLogLine(sanitized, isError: effectiveIsErr) {
                emit(.stageLog(stage: .sfmMatching, line: sanitized, isError: effectiveIsErr))
            }
        }
    }
}
