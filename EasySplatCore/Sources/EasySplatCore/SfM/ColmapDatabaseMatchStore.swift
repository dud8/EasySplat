import Darwin
import Foundation
import SQLite3

enum ColmapDatabaseMatchStoreError: LocalizedError, Equatable {
    case unsafeDatabaseFile
    case openFailed(code: Int32, message: String)
    case operationFailed(operation: String, code: Int32, message: String)
    case matchingResultsNotEmpty(rawMatchCount: Int64, verifiedMatchCount: Int64)
    case incrementalDatabaseChanged
    case incrementalPairCoverageMismatch(table: String)
    case noIncrementalPairOverlap

    var errorDescription: String? {
        switch self {
        case .unsafeDatabaseFile:
            return "The COLMAP database must be a plain regular file."
        case let .openFailed(code, message):
            return "Could not open the COLMAP database (SQLite \(code)): \(message)"
        case let .operationFailed(operation, code, message):
            return "Could not \(operation) in the COLMAP database (SQLite \(code)): \(message)"
        case let .matchingResultsNotEmpty(rawMatchCount, verifiedMatchCount):
            return "COLMAP matching requires an empty result database, but found \(rawMatchCount) raw and \(verifiedMatchCount) verified match rows."
        case .incrementalDatabaseChanged:
            return "The COLMAP database changed during incremental match reuse."
        case .incrementalPairCoverageMismatch(let table):
            return "The COLMAP \(table) table does not contain exactly the expected pair IDs."
        case .noIncrementalPairOverlap:
            return "The COLMAP attempts share no scheduled pairs."
        }
    }
}

enum ColmapDatabaseMatchStore {
    private static let matchTables = ["matches", "two_view_geometries"]
    private static let reusePairTable = "incremental_reuse_pair_ids"
    private static let sourceSchema = "reuse_source"

    struct IncrementalMatchReuse: Sendable {
        let novelPairs: [ColmapScheduledPair]
        var reusedPairCount: Int { reusedPairIDs.count }

        fileprivate let source: URL
        fileprivate let scratch: URL
        fileprivate let sourceIdentity: DatabaseFileIdentity
        fileprivate let scratchIdentity: DatabaseFileIdentity
        fileprivate let expectedSourceMatchDigest: String
        fileprivate let reusedPairIDs: Set<Int64>
        fileprivate let novelPairIDs: Set<Int64>

        func verifySourceUnchanged() throws {
            try sourceIdentity.verifySealedFile(at: source)
        }
    }

    static func incrementalNovelPairs(
        previous: [ColmapScheduledPair],
        expanded: [ColmapScheduledPair]
    ) -> [ColmapScheduledPair] {
        let previousEdges = Set(previous.map {
            ColmapPairGraphInspector.NameEdge($0.firstImageName, $0.secondImageName)
        })
        return expanded.filter {
            !previousEdges.contains(
                ColmapPairGraphInspector.NameEdge($0.firstImageName, $0.secondImageName)
            )
        }
    }

    static func prepareIncrementalReuse(
        source: URL,
        scratch: URL,
        previous: ColmapPairSchedule,
        expanded: ColmapPairSchedule,
        expectedSourceDigests: ColmapDatabaseDigests
    ) throws -> IncrementalMatchReuse {
        let sourceIdentity = try DatabaseFileIdentity(at: source)
        try sourceIdentity.verifySealedFile(at: source)
        let sourceHandle = try openDatabase(at: source, flags: SQLITE_OPEN_READONLY)
        let sourceDatabase = try requireDatabase(sourceHandle)
        sqlite3_busy_timeout(sourceDatabase, 5_000)
        let fd = Darwin.open(scratch.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ColmapDatabaseMatchStoreError.unsafeDatabaseFile }
        Darwin.close(fd)
        let scratchIdentity = try DatabaseFileIdentity(at: scratch)
        let candidateHandle = try openDatabase(at: scratch, flags: SQLITE_OPEN_READWRITE)
        let candidate = try requireDatabase(candidateHandle)
        sqlite3_busy_timeout(candidate, 5_000)
        try backup(from: sourceDatabase, to: candidate)

        let reuse = try withMatchTransaction(handle: candidateHandle) { candidate in
            guard try ColmapDatabaseDigester.digests(in: candidate) == expectedSourceDigests else {
                throw ColmapDatabaseMatchStoreError.incrementalDatabaseChanged
            }
            let previousIDs = Set(try ColmapPairGraphInspector.orderedPairIDs(
                for: previous,
                in: candidate
            ))
            let expandedIDs = try ColmapPairGraphInspector.orderedPairIDs(for: expanded, in: candidate)
            try requirePairIDs(previousIDs, schema: "main", in: candidate)
            let reusedIDs = previousIDs.intersection(expandedIDs)
            guard !reusedIDs.isEmpty else {
                throw ColmapDatabaseMatchStoreError.noIncrementalPairOverlap
            }

            let changesBefore = sqlite3_total_changes64(candidate)
            try clearRows(in: candidate)
            guard sqlite3_total_changes64(candidate) - changesBefore
                    == 2 * Int64(previousIDs.count) else {
                throw ColmapDatabaseMatchStoreError.incrementalDatabaseChanged
            }
            try requireMatchingResultsEmpty(in: candidate)
            try verifyUnchanged(candidateHandle)
            try verifyUnchanged(sourceHandle)
            try sourceIdentity.verifySealedFile(at: source)

            return IncrementalMatchReuse(
                novelPairs: zip(expanded.pairs, expandedIDs).compactMap { pair, id in
                    previousIDs.contains(id) ? nil : pair
                },
                source: source,
                scratch: scratch,
                sourceIdentity: sourceIdentity,
                scratchIdentity: scratchIdentity,
                expectedSourceMatchDigest: expectedSourceDigests.matching,
                reusedPairIDs: reusedIDs,
                novelPairIDs: Set(expandedIDs).subtracting(previousIDs)
            )
        }
        try verifyUnchanged(candidateHandle)
        return reuse
    }

    static func mergeIncrementalReuse(_ reuse: IncrementalMatchReuse, at scratch: URL) throws {
        guard scratch == reuse.scratch,
              try DatabaseFileIdentity(at: scratch).isSameFile(as: reuse.scratchIdentity) else {
            throw ColmapDatabaseMatchStoreError.incrementalDatabaseChanged
        }
        try reuse.verifySourceUnchanged()
        let handle = try openDatabase(at: scratch, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI)
        let database = try requireDatabase(handle)
        sqlite3_busy_timeout(database, 5_000)
        try attachSealedSource(reuse, to: database)

        try withMatchTransaction(handle: handle) { database in
            try requirePairIDs(reuse.novelPairIDs, schema: "main", in: database)
            let sourceMatchDigest = try ColmapDatabaseDigester.matchingDigest(
                in: database,
                schema: sourceSchema
            )
            guard sourceMatchDigest == reuse.expectedSourceMatchDigest else {
                throw ColmapDatabaseMatchStoreError.incrementalDatabaseChanged
            }
            try installReusePairIDs(reuse.reusedPairIDs, in: database)
            let expectedRetainedDigest = try ColmapDatabaseDigester.matchingDigest(
                in: database,
                schema: sourceSchema,
                restrictingToPairIDsIn: reusePairTable
            )
            let changesBefore = sqlite3_total_changes64(database)
            for table in matchTables {
                try execute(
                    """
                    INSERT INTO main.\(table)
                    SELECT * FROM \(sourceSchema).\(table)
                    WHERE pair_id IN (SELECT pair_id FROM temp.\(reusePairTable));
                    """,
                    operation: "copy retained \(table) rows",
                    in: database
                )
            }
            guard sqlite3_total_changes64(database) - changesBefore
                    == 2 * Int64(reuse.reusedPairCount),
                  try ColmapDatabaseDigester.matchingDigest(
                    in: database,
                    schema: "main",
                    restrictingToPairIDsIn: reusePairTable
                  ) == expectedRetainedDigest else {
                throw ColmapDatabaseMatchStoreError.incrementalDatabaseChanged
            }
            try requirePairIDs(
                reuse.novelPairIDs.union(reuse.reusedPairIDs),
                schema: "main",
                in: database
            )
            try verifyUnchanged(handle)
            try reuse.verifySourceUnchanged()
        }
        try verifyUnchanged(handle)
    }

    static func requireMatchingResultsEmpty(at databaseURL: URL) throws {
        let handle = try openDatabase(
            at: databaseURL,
            flags: SQLITE_OPEN_READONLY
        )
        let database = try requireDatabase(handle)
        try verifyUnchanged(handle)
        try requireMatchingResultsEmpty(in: database)
        try verifyUnchanged(handle)
    }

    static func clearMatchingResults(at databaseURL: URL) throws {
        let handle = try openDatabase(
            at: databaseURL,
            flags: SQLITE_OPEN_READWRITE
        )
        let database = try requireDatabase(handle)

        sqlite3_extended_result_codes(database, 1)
        sqlite3_busy_timeout(database, 5_000)

        try withMatchTransaction(handle: handle) { database in
            try verifyUnchanged(handle)
            try clearRows(in: database)
            try requireMatchingResultsEmpty(in: database)
            try verifyUnchanged(handle)
        }
        try verifyUnchanged(handle)
        try requireMatchingResultsEmpty(in: database)
        try verifyUnchanged(handle)
    }

    private static func clearRows(in database: OpaquePointer) throws {
        try execute("DELETE FROM matches;", operation: "clear raw matches", in: database)
        try execute("DELETE FROM two_view_geometries;", operation: "clear verified matches", in: database)
    }

    private static func withMatchTransaction<T>(
        handle: ColmapSQLiteDatabaseHandle,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        do {
            return try handle.withTransaction(
                mode: .immediate,
                operation: "the match transaction",
                makeOperationError: { operation, code, message in
                    ColmapDatabaseMatchStoreError.operationFailed(
                        operation: operation,
                        code: code,
                        message: message
                    )
                },
                body
            )
        } catch let error as ColmapSQLiteDatabaseHandleError {
            throw mapped(error)
        }
    }

    private static func backup(from source: OpaquePointer, to candidate: OpaquePointer) throws {
        guard let backup = sqlite3_backup_init(candidate, "main", source, "main") else {
            throw operationError(operation: "start the match database backup", code: sqlite3_errcode(candidate), in: candidate)
        }
        var step = SQLITE_OK
        var busyRetries = 0
        let maxBusyRetries = 200
        while (step == SQLITE_OK || step == SQLITE_BUSY || step == SQLITE_LOCKED) && !Task.isCancelled {
            step = sqlite3_backup_step(backup, 512)
            if step == SQLITE_BUSY || step == SQLITE_LOCKED {
                busyRetries += 1
                guard busyRetries <= maxBusyRetries else { break }
                sqlite3_sleep(25)
            }
        }
        let finish = sqlite3_backup_finish(backup)
        try Task.checkCancellation()
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw operationError(operation: "copy the match database", code: finish == SQLITE_OK ? step : finish, in: candidate)
        }
    }

    private static func attachSealedSource(_ reuse: IncrementalMatchReuse, to database: OpaquePointer) throws {
        let parent = reuse.source.standardizedFileURL.deletingLastPathComponent()
        guard let canonicalPath = try parent.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else {
            throw ColmapDatabaseMatchStoreError.unsafeDatabaseFile
        }
        let source = URL(fileURLWithPath: canonicalPath, isDirectory: true)
            .appendingPathComponent(reuse.source.lastPathComponent)
        try reuse.sourceIdentity.verifySealedFile(at: source)
        let uri = source.absoluteString + "?mode=ro&immutable=1"
        let operation = "open the previous match database"
        try uri.withCString { bytes in
            try withStatement("ATTACH DATABASE ? AS \(sourceSchema);", operation: operation, in: database) { statement in
                let bound = sqlite3_bind_text(statement, 1, bytes, -1, nil)
                guard bound == SQLITE_OK else {
                    throw operationError(operation: operation, code: bound, in: database)
                }
                let step = sqlite3_step(statement)
                guard step == SQLITE_DONE else {
                    throw operationError(operation: operation, code: step, in: database)
                }
            }
        }
        guard sqlite3_db_readonly(database, sourceSchema) == 1 else {
            throw ColmapDatabaseMatchStoreError.unsafeDatabaseFile
        }
    }

    private static func installReusePairIDs(_ pairIDs: Set<Int64>, in database: OpaquePointer) throws {
        let operation = "record retained pair IDs"
        try execute(
            "CREATE TEMP TABLE \(reusePairTable)(pair_id INTEGER PRIMARY KEY);",
            operation: operation,
            in: database
        )
        try withStatement(
            "INSERT INTO temp.\(reusePairTable) VALUES (?);",
            operation: operation,
            in: database
        ) { statement in
            for pairID in pairIDs {
                try Task.checkCancellation()
                let bound = sqlite3_bind_int64(statement, 1, pairID)
                guard bound == SQLITE_OK else {
                    throw operationError(operation: operation, code: bound, in: database)
                }
                let step = sqlite3_step(statement)
                guard step == SQLITE_DONE else {
                    throw operationError(operation: operation, code: step, in: database)
                }
                sqlite3_reset(statement)
            }
        }
    }

    private static func requirePairIDs(
        _ expected: Set<Int64>,
        schema: String,
        in database: OpaquePointer
    ) throws {
        for table in matchTables {
            let operation = "validate \(table) pair IDs"
            try withStatement("SELECT pair_id FROM \(schema).\(table);", operation: operation, in: database) { statement in
                var remaining = expected
                while true {
                    try Task.checkCancellation()
                    let step = sqlite3_step(statement)
                    if step == SQLITE_DONE { break }
                    guard step == SQLITE_ROW else {
                        throw operationError(operation: operation, code: step, in: database)
                    }
                    guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                          remaining.remove(sqlite3_column_int64(statement, 0)) != nil else {
                        throw ColmapDatabaseMatchStoreError.incrementalPairCoverageMismatch(table: table)
                    }
                }
                guard remaining.isEmpty else {
                    throw ColmapDatabaseMatchStoreError.incrementalPairCoverageMismatch(table: table)
                }
            }
        }
    }

    private static func withStatement<T>(
        _ sql: String,
        operation: String,
        in database: OpaquePointer,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw operationError(operation: operation, code: result, in: database)
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    fileprivate struct DatabaseFileIdentity: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(at url: URL) throws {
            var metadata = stat()
            guard url.isFileURL, lstat(url.path, &metadata) == 0,
                  (metadata.st_mode & S_IFMT) == S_IFREG, metadata.st_nlink == 1 else {
                throw ColmapDatabaseMatchStoreError.unsafeDatabaseFile
            }
            device = metadata.st_dev
            inode = metadata.st_ino
            size = metadata.st_size
            modifiedSeconds = metadata.st_mtimespec.tv_sec
            modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
            changedSeconds = metadata.st_ctimespec.tv_sec
            changedNanoseconds = metadata.st_ctimespec.tv_nsec
        }

        func isSameFile(as other: Self) -> Bool {
            device == other.device && inode == other.inode
        }

        func verifySealedFile(at url: URL) throws {
            guard try Self(at: url) == self else {
                throw ColmapDatabaseMatchStoreError.incrementalDatabaseChanged
            }
            for suffix in ["-journal", "-shm", "-wal"] {
                var metadata = stat()
                guard lstat(url.path + suffix, &metadata) != 0, errno == ENOENT else {
                    throw ColmapDatabaseMatchStoreError.unsafeDatabaseFile
                }
            }
        }
    }

    private static func openDatabase(
        at databaseURL: URL,
        flags: Int32
    ) throws -> ColmapSQLiteDatabaseHandle {
        do {
            return try ColmapSQLiteDatabaseHandle.open(
                at: databaseURL,
                flags: flags
            )
        } catch {
            throw mapped(error)
        }
    }

    private static func requireMatchingResultsEmpty(
        in database: OpaquePointer
    ) throws {
        let counts = try matchingResultCounts(in: database)
        guard counts.raw == 0, counts.verified == 0 else {
            throw ColmapDatabaseMatchStoreError.matchingResultsNotEmpty(
                rawMatchCount: counts.raw,
                verifiedMatchCount: counts.verified
            )
        }
    }

    private static func matchingResultCounts(
        in database: OpaquePointer
    ) throws -> (raw: Int64, verified: Int64) {
        let sql = "SELECT (SELECT COUNT(*) FROM matches),"
            + " (SELECT COUNT(*) FROM two_view_geometries);"
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw operationError(
                operation: "count matching results",
                code: prepareResult,
                in: database
            )
        }
        defer { sqlite3_finalize(statement) }

        let rowResult = sqlite3_step(statement)
        guard rowResult == SQLITE_ROW,
              sqlite3_column_count(statement) == 2,
              sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
              sqlite3_column_type(statement, 1) == SQLITE_INTEGER else {
            throw operationError(
                operation: "count matching results",
                code: rowResult,
                in: database
            )
        }
        let raw = sqlite3_column_int64(statement, 0)
        let verified = sqlite3_column_int64(statement, 1)
        let completionResult = sqlite3_step(statement)
        guard completionResult == SQLITE_DONE, raw >= 0, verified >= 0 else {
            throw operationError(
                operation: "count matching results",
                code: completionResult,
                in: database
            )
        }
        return (raw, verified)
    }

    private static func operationError(
        operation: String,
        code: Int32,
        in database: OpaquePointer
    ) -> ColmapDatabaseMatchStoreError {
        ColmapDatabaseMatchStoreError.operationFailed(
            operation: operation,
            code: code,
            message: String(cString: sqlite3_errmsg(database))
        )
    }

    private static func requireDatabase(_ handle: ColmapSQLiteDatabaseHandle) throws -> OpaquePointer {
        do {
            return try handle.requireDatabase()
        } catch {
            throw mapped(error)
        }
    }

    private static func verifyUnchanged(_ handle: ColmapSQLiteDatabaseHandle) throws {
        do {
            try handle.verifyUnchanged()
        } catch {
            throw mapped(error)
        }
    }

    private static func mapped(_ error: Error) -> ColmapDatabaseMatchStoreError {
        switch error as? ColmapSQLiteDatabaseHandleError {
        case .unsafeDatabaseFile, .handleClosed:
            return .unsafeDatabaseFile
        case let .openFailed(code, message):
            return .openFailed(code: code, message: message)
        case let .verificationFailed(code, message):
            return .openFailed(
                code: code,
                message: "File identity verification failed: \(message)"
            )
        case nil:
            return .openFailed(code: SQLITE_ERROR, message: error.localizedDescription)
        }
    }

    private static func execute(
        _ sql: String,
        operation: String,
        in database: OpaquePointer
    ) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        defer { sqlite3_free(errorMessage) }
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(database))
            throw ColmapDatabaseMatchStoreError.operationFailed(
                operation: operation,
                code: result,
                message: message
            )
        }
    }
}
