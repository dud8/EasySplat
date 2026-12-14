import Foundation
import SQLite3

struct ColmapPairSchedule: Sendable, Equatable {
    let imageNames: [String]
    let pairs: [ColmapScheduledPair]
}

enum ColmapPairAttemptCompletion: Sendable, Equatable {
    case succeeded
    case failed
}

struct ColmapVerifiedGraphSnapshot: Sendable, Equatable {
    let verifiedPairs: [ColmapScheduledPair]
    let components: [[String]]
}

enum PairGraphConnectivityPolicy {
    static let minimumDominantFractionWithVerifiedMinority = 0.95
    static let minimumViableDominantViewCount = 8

    static func dominantViewCount(
        totalViewCount: Int,
        componentViewCounts: [Int],
        connectedComponentCount: Int,
        isolatedViewCount: Int,
        descriptorlessViewCount: Int
    ) -> Int? {
        guard let partition = validatedPartition(
            totalViewCount: totalViewCount,
            componentViewCounts: componentViewCounts,
            connectedComponentCount: connectedComponentCount,
            isolatedViewCount: isolatedViewCount,
            descriptorlessViewCount: descriptorlessViewCount
        ) else {
            return nil
        }
        let requiredFraction = partition.hasMinorVerifiedComponent
            ? minimumDominantFractionWithVerifiedMinority
            : ReconstructionScorer.minimumRegisteredViewFraction
        return Double(partition.dominantViewCount) / Double(totalViewCount) >= requiredFraction
            ? partition.dominantViewCount
            : nil
    }

    static func viableDominantViewCount(
        totalViewCount: Int,
        componentViewCounts: [Int],
        connectedComponentCount: Int,
        isolatedViewCount: Int,
        descriptorlessViewCount: Int
    ) -> Int? {
        guard let partition = validatedPartition(
            totalViewCount: totalViewCount,
            componentViewCounts: componentViewCounts,
            connectedComponentCount: connectedComponentCount,
            isolatedViewCount: isolatedViewCount,
            descriptorlessViewCount: descriptorlessViewCount
        ), partition.dominantViewCount >= minimumViableDominantViewCount else {
            return nil
        }
        return partition.dominantViewCount
    }

    static func admissibleDominantViewCount(
        totalViewCount: Int,
        componentViewCounts: [Int],
        connectedComponentCount: Int,
        isolatedViewCount: Int,
        descriptorlessViewCount: Int
    ) -> Int? {
        dominantViewCount(
            totalViewCount: totalViewCount,
            componentViewCounts: componentViewCounts,
            connectedComponentCount: connectedComponentCount,
            isolatedViewCount: isolatedViewCount,
            descriptorlessViewCount: descriptorlessViewCount
        ) ?? viableDominantViewCount(
            totalViewCount: totalViewCount,
            componentViewCounts: componentViewCounts,
            connectedComponentCount: connectedComponentCount,
            isolatedViewCount: isolatedViewCount,
            descriptorlessViewCount: descriptorlessViewCount
        )
    }

    private static func validatedPartition(
        totalViewCount: Int,
        componentViewCounts: [Int],
        connectedComponentCount: Int,
        isolatedViewCount: Int,
        descriptorlessViewCount: Int
    ) -> (dominantViewCount: Int, hasMinorVerifiedComponent: Bool)? {
        guard totalViewCount >= 2,
              !componentViewCounts.isEmpty,
              componentViewCounts.count <= totalViewCount,
              connectedComponentCount == componentViewCounts.count,
              descriptorlessViewCount >= 0,
              descriptorlessViewCount <= isolatedViewCount,
              isolatedViewCount >= 0,
              isolatedViewCount <= totalViewCount - 2 else {
            return nil
        }
        var sum = 0
        var previous = totalViewCount
        var measuredIsolatedViewCount = 0
        for count in componentViewCounts {
            guard count > 0, count <= previous, count <= totalViewCount else { return nil }
            let addition = sum.addingReportingOverflow(count)
            guard !addition.overflow, addition.partialValue <= totalViewCount else { return nil }
            sum = addition.partialValue
            previous = count
            if count == 1 { measuredIsolatedViewCount += 1 }
        }
        guard sum == totalViewCount,
              measuredIsolatedViewCount == isolatedViewCount,
              let dominantViewCount = componentViewCounts.first,
              dominantViewCount >= 2,
              componentViewCounts.dropFirst().first.map({ dominantViewCount > $0 }) ?? true else {
            return nil
        }
        return (dominantViewCount, componentViewCounts.dropFirst().contains { $0 > 1 })
    }
}

struct ColmapPairGraphInspection: Sendable, Equatable {
    let localPairCount: Int
    let retrievalPairCount: Int
    let loopRevisitPairCount: Int
    let articulationViewCount: Int
    let biconnectedBlockCount: Int
    let largestBiconnectedBlockViewCount: Int
    let secondLargestBiconnectedBlockViewCount: Int
    let degreeP10: Int
    let degreeMedian: Int
    let degreeP90: Int
    let featureDatabaseDigest: String
    let matchingDatabaseDigest: String
    let descriptorlessImageNames: [String]
    private(set) var attemptedPairs: [ColmapScheduledPair] = []
    private(set) var rawMatchedPairs: [ColmapScheduledPair] = []
    private(set) var verifiedGraph = ColmapVerifiedGraphSnapshot(verifiedPairs: [], components: [])

    var scheduledPairCount: Int { localPairCount + retrievalPairCount + loopRevisitPairCount }
    var attemptedPairCount: Int { attemptedPairs.count }
    var rawMatchedPairCount: Int { rawMatchedPairs.count }
    var spatiallyVerifiedPairCount: Int { verifiedGraph.verifiedPairs.count }
    var connectedComponentCount: Int { verifiedGraph.components.count }
    var isolatedViewCount: Int { verifiedGraph.components.count { $0.count == 1 } }
    var descriptorlessViewCount: Int { descriptorlessImageNames.count }

    var hasAcceptableDominantVerifiedComponent: Bool {
        hasAcceptableDominantVerifiedComponent(allowMinorVerifiedComponents: false)
    }

    func hasAcceptableDominantVerifiedComponent(allowMinorVerifiedComponents: Bool) -> Bool {
        guard let partition = structurallyValidatedPartition(),
              PairGraphConnectivityPolicy.dominantViewCount(
                  totalViewCount: partition.totalViewCount,
                  componentViewCounts: partition.sortedComponentSizes,
                  connectedComponentCount: connectedComponentCount,
                  isolatedViewCount: isolatedViewCount,
                  descriptorlessViewCount: descriptorlessViewCount
              ) != nil else {
            return false
        }
        let hasMinorVerifiedComponent = partition.sortedComponentSizes.dropFirst().contains { $0 > 1 }
        return !hasMinorVerifiedComponent || allowMinorVerifiedComponents
    }

    var hasViableDominantVerifiedComponent: Bool {
        guard let partition = structurallyValidatedPartition() else { return false }
        return PairGraphConnectivityPolicy.viableDominantViewCount(
            totalViewCount: partition.totalViewCount,
            componentViewCounts: partition.sortedComponentSizes,
            connectedComponentCount: connectedComponentCount,
            isolatedViewCount: isolatedViewCount,
            descriptorlessViewCount: descriptorlessViewCount
        ) != nil
    }

    private func structurallyValidatedPartition() -> (totalViewCount: Int, sortedComponentSizes: [Int])? {
        let components = verifiedGraph.components
        guard components.allSatisfy({ !$0.isEmpty }) else {
            return nil
        }

        var componentIndexByImageName: [String: Int] = [:]
        var componentNames: [Set<String>] = []
        componentNames.reserveCapacity(components.count)
        for (componentIndex, component) in components.enumerated() {
            let names = Set(component)
            guard names.count == component.count else { return nil }
            for name in names {
                guard componentIndexByImageName.updateValue(componentIndex, forKey: name) == nil else { return nil }
            }
            componentNames.append(names)
        }

        let descriptorlessNames = Set(descriptorlessImageNames)
        let singletonNames = Set(components.filter { $0.count == 1 }.compactMap(\.first))
        guard descriptorlessNames.count == descriptorlessImageNames.count,
              descriptorlessNames.isSubset(of: singletonNames) else {
            return nil
        }

        var adjacency = Dictionary(uniqueKeysWithValues: componentIndexByImageName.keys.map { ($0, Set<String>()) })
        var verifiedEdges: Set<ColmapPairGraphInspector.NameEdge> = []
        for pair in verifiedGraph.verifiedPairs {
            let (first, second) = (pair.firstImageName, pair.secondImageName)
            guard first != second,
                  let c1 = componentIndexByImageName[first],
                  let c2 = componentIndexByImageName[second],
                  c1 == c2,
                  verifiedEdges.insert(ColmapPairGraphInspector.NameEdge(first, second)).inserted else {
                return nil
            }
            adjacency[first, default: []].insert(second)
            adjacency[second, default: []].insert(first)
        }

        for names in componentNames {
            guard let start = names.first else { return nil }
            var reached: Set<String> = [start]
            var pending = [start]
            while let imageName = pending.popLast() {
                for neighbor in adjacency[imageName, default: []] where reached.insert(neighbor).inserted {
                    pending.append(neighbor)
                }
            }
            guard reached == names else { return nil }
        }

        return (componentIndexByImageName.count, components.map(\.count).sorted(by: >))
    }
}

enum ColmapPairGraphInspectorError: Error, LocalizedError, Equatable {
    case unsafeDatabaseFile
    case emptyImageSet
    case invalidImageName(String)
    case duplicateImageName(String)
    case scheduledPairUnknownImage(String)
    case scheduledSelfPair(String)
    case duplicateScheduledPair(String, String)
    case invalidImageID(Int64)
    case duplicateDatabaseImageID(Int64)
    case duplicateDatabaseImageName(String)
    case imageSetMismatch(expected: [String], actual: [String])
    case databaseOpenFailed(code: Int32, message: String)
    case databaseOperationFailed(operation: String, code: Int32, message: String)
    case malformedSchema(table: String, message: String)
    case databaseReadFailed(table: String, code: Int32, message: String)
    case invalidPairID(table: String, pairID: Int64)
    case unknownImageID(table: String, pairID: Int64, imageID: Int64)
    case pairOutsideSchedule(table: String, pairID: Int64)
    case tableExceedsSchedule(table: String, rows: Int, scheduledPairs: Int)
    case duplicateDatabasePair(table: String, pairID: Int64)
    case negativeRows(table: String, pairID: Int64, rows: Int64)
    case verifiedRowsExceedRaw(pairID: Int64, verifiedRows: Int64, rawRows: Int64)
    case descriptorlessImageHasCorrespondences(table: String, pairID: Int64)
    case incompleteSuccessfulAttempt(table: String, missingPairIDs: [Int64])

    var errorDescription: String? {
        switch self {
        case .unsafeDatabaseFile: "The COLMAP database must be a plain regular file."
        case .emptyImageSet: "The pair schedule does not contain any images."
        case .invalidImageName(let name): "The pair schedule contains an invalid image name: \(name)."
        case .duplicateImageName(let name): "The pair schedule contains the image more than once: \(name)."
        case .scheduledPairUnknownImage(let name): "A scheduled pair refers to an unknown image: \(name)."
        case .scheduledSelfPair(let name): "A scheduled pair refers to the same image twice: \(name)."
        case .duplicateScheduledPair(let first, let second): "The pair schedule contains a duplicate pair: \(first) and \(second)."
        case .invalidImageID(let imageID): "The COLMAP database contains an invalid image ID: \(imageID)."
        case .duplicateDatabaseImageID(let imageID): "The COLMAP database contains image ID more than once: \(imageID)."
        case .duplicateDatabaseImageName(let name): "The COLMAP database contains the image name more than once: \(name)."
        case .imageSetMismatch(let expected, let actual): "The COLMAP database image set does not match the schedule (expected \(expected), found \(actual))."
        case .databaseOpenFailed(let code, let message): "Could not open the COLMAP database (SQLite \(code)): \(message)"
        case .databaseOperationFailed(let operation, let code, let message): "Could not \(operation) in the COLMAP database (SQLite \(code)): \(message)"
        case .malformedSchema(let table, let message): "The COLMAP \(table) table has an invalid schema: \(message)"
        case .databaseReadFailed(let table, let code, let message): "Could not read the COLMAP \(table) table (SQLite \(code)): \(message)"
        case .invalidPairID(let table, let pairID): "The COLMAP \(table) table contains an invalid pair ID: \(pairID)."
        case .unknownImageID(let table, let pairID, let imageID): "The COLMAP \(table) pair \(pairID) refers to unknown image ID \(imageID)."
        case .pairOutsideSchedule(let table, let pairID): "The COLMAP \(table) pair \(pairID) is outside the attempted schedule."
        case .tableExceedsSchedule(let table, let rows, let scheduledPairs): "The COLMAP \(table) table has \(rows) rows for a \(scheduledPairs)-pair schedule."
        case .duplicateDatabasePair(let table, let pairID): "The COLMAP \(table) table contains pair \(pairID) more than once."
        case .negativeRows(let table, let pairID, let rows): "The COLMAP \(table) pair \(pairID) has a negative row count: \(rows)."
        case .verifiedRowsExceedRaw(let pairID, let verifiedRows, let rawRows): "The COLMAP pair \(pairID) has \(verifiedRows) verified rows but only \(rawRows) raw rows."
        case .descriptorlessImageHasCorrespondences(let table, let pairID): "The COLMAP \(table) pair \(pairID) contains correspondences for an image without descriptors."
        case .incompleteSuccessfulAttempt(let table, let missingPairIDs): "The successful matching attempt is missing \(table) rows for pair IDs \(missingPairIDs)."
        }
    }
}

struct ColmapPairGraphInspector: Sendable {
    static let pairIDDivisor: Int64 = 2_147_483_647
    private let databaseURL: URL

    init(databaseURL: URL) { self.databaseURL = databaseURL }

    static func orderedPairIDs(for schedule: ColmapPairSchedule, in database: OpaquePointer) throws -> [Int64] {
        let validatedSchedule = try ValidatedSchedule(schedule)
        let images = try readImages(from: database)
        try validate(images, against: validatedSchedule)
        let imageIDByName = Dictionary(uniqueKeysWithValues: images.map { ($0.name, $0.id) })
        return try validatedSchedule.pairs.map { try validatedSchedule.pairID(for: $0, imageIDByName: imageIDByName) }
    }

    func inspect(schedule: ColmapPairSchedule, completion: ColmapPairAttemptCompletion) throws -> ColmapPairGraphInspection {
        try Task.checkCancellation()
        let validatedSchedule = try ValidatedSchedule(schedule)
        let handle = try openDatabase()
        let database: OpaquePointer
        do {
            database = try handle.requireDatabase()
        } catch {
            throw mapped(error)
        }

        sqlite3_extended_result_codes(database, 1)
        let timeoutResult = sqlite3_busy_timeout(database, 500)
        guard timeoutResult == SQLITE_OK else {
            throw ColmapPairGraphInspectorError.databaseOperationFailed(
                operation: "set the read timeout",
                code: timeoutResult,
                message: String(cString: sqlite3_errmsg(database))
            )
        }
        try execute("PRAGMA query_only = ON;", operation: "enable query-only mode", in: database)
        let inspection = try handle.withTransaction(
            mode: .deferred,
            operation: "the pair-graph snapshot",
            makeOperationError: { operation, code, message in
                ColmapPairGraphInspectorError.databaseOperationFailed(
                    operation: operation,
                    code: code,
                    message: message
                )
            }
        ) { database -> ColmapPairGraphInspection in
            let databaseImages = try Self.readImages(from: database)
            try Self.validate(databaseImages, against: validatedSchedule)
            let imageNameByID = Dictionary(uniqueKeysWithValues: databaseImages.map { ($0.id, $0.name) })
            let descriptorRowsByImageID = try readDescriptorRows(imageNameByID: imageNameByID, from: database)
            let descriptorlessImageIDs = Set(descriptorRowsByImageID.compactMap { $0.value == 0 ? $0.key : nil })
            let imageIDByName = Dictionary(uniqueKeysWithValues: databaseImages.map { ($0.name, $0.id) })
            let pairIDByNames = try validatedSchedule.pairIDs(imageIDByName: imageIDByName)
            let scheduledPairIDs = Set(pairIDByNames.values)

            let rawRows = try readPairRows(table: "matches", scheduledPairIDs: scheduledPairIDs, imageNameByID: imageNameByID, from: database)
            let verifiedRows = try readPairRows(table: "two_view_geometries", scheduledPairIDs: scheduledPairIDs, imageNameByID: imageNameByID, from: database)
            try validatePairRows(rawRows, table: "matches", descriptorlessImageIDs: descriptorlessImageIDs)
            try validatePairRows(verifiedRows, table: "two_view_geometries", descriptorlessImageIDs: descriptorlessImageIDs)

            if completion == .succeeded {
                try requireComplete(table: "matches", scheduledPairIDs: scheduledPairIDs, recordedPairIDs: Set(rawRows.keys))
                try requireComplete(table: "two_view_geometries", scheduledPairIDs: scheduledPairIDs, recordedPairIDs: Set(verifiedRows.keys))
            }

            for (pairID, rows) in verifiedRows {
                try Task.checkCancellation()
                let raw = rawRows[pairID] ?? 0
                guard rows <= raw else {
                    throw ColmapPairGraphInspectorError.verifiedRowsExceedRaw(pairID: pairID, verifiedRows: rows, rawRows: raw)
                }
            }

            let attemptedPairIDs = Set(rawRows.keys).union(verifiedRows.keys)
            let rawMatchedPairIDs = Set(rawRows.compactMap { $0.value > 0 ? $0.key : nil })
            let verifiedPairIDs = Set(verifiedRows.compactMap { $0.value >= ColmapMappingPolicy.minimumPairInlierCount ? $0.key : nil })
            func scheduledPairs(with pairIDs: Set<Int64>) -> [ColmapScheduledPair] {
                validatedSchedule.pairs.filter {
                    pairIDByNames[NameEdge($0.firstImageName, $0.secondImageName)].map(pairIDs.contains) ?? false
                }
            }
            let attemptedPairs = scheduledPairs(with: attemptedPairIDs)
            let rawMatchedPairs = scheduledPairs(with: rawMatchedPairIDs)
            let verifiedPairs = scheduledPairs(with: verifiedPairIDs)
            let descriptorlessImageNames = validatedSchedule.imageNames.filter {
                imageIDByName[$0].map(descriptorlessImageIDs.contains) ?? false
            }
            let graph = try graphSnapshot(
                imageNames: validatedSchedule.imageNames,
                verifiedPairs: verifiedPairs,
                descriptorlessImageNames: Set(descriptorlessImageNames)
            )
            let databaseDigests = try ColmapDatabaseDigester.digests(in: database)
            let inspection = ColmapPairGraphInspection(
                localPairCount: validatedSchedule.pairs.count(where: { $0.role == .local }),
                retrievalPairCount: validatedSchedule.pairs.count(where: { $0.role == .retrieval }),
                loopRevisitPairCount: validatedSchedule.pairs.count(where: { $0.role == .loopRevisit }),
                articulationViewCount: graph.articulationCount,
                biconnectedBlockCount: graph.biconnectedBlockSizes.count,
                largestBiconnectedBlockViewCount: graph.biconnectedBlockSizes.first ?? 0,
                secondLargestBiconnectedBlockViewCount: graph.biconnectedBlockSizes.dropFirst().first ?? 0,
                degreeP10: nearestRank(graph.sortedDegrees, percentile: 0.10),
                degreeMedian: nearestRank(graph.sortedDegrees, percentile: 0.50),
                degreeP90: nearestRank(graph.sortedDegrees, percentile: 0.90),
                featureDatabaseDigest: databaseDigests.feature,
                matchingDatabaseDigest: databaseDigests.matching,
                descriptorlessImageNames: descriptorlessImageNames,
                attemptedPairs: attemptedPairs,
                rawMatchedPairs: rawMatchedPairs,
                verifiedGraph: graph.snapshot
            )
            try Task.checkCancellation()
            return inspection
        }
        try verifyUnchanged(handle)
        return inspection
    }

    private func openDatabase() throws -> ColmapSQLiteDatabaseHandle {
        do {
            return try ColmapSQLiteDatabaseHandle.open(at: databaseURL, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
        } catch {
            throw mapped(error)
        }
    }

    private func verifyUnchanged(_ handle: ColmapSQLiteDatabaseHandle) throws {
        do {
            try handle.verifyUnchanged()
        } catch {
            throw mapped(error)
        }
    }

    private func mapped(_ error: Error) -> ColmapPairGraphInspectorError {
        switch error as? ColmapSQLiteDatabaseHandleError {
        case .unsafeDatabaseFile, .handleClosed: .unsafeDatabaseFile
        case let .openFailed(code, message): .databaseOpenFailed(code: code, message: message)
        case let .verificationFailed(code, message): .databaseOpenFailed(code: code, message: "File identity verification failed: \(message)")
        case nil: .databaseOpenFailed(code: SQLITE_ERROR, message: error.localizedDescription)
        }
    }

    private static func prepareStatement(_ sql: String, table: String, in database: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ColmapPairGraphInspectorError.malformedSchema(table: table, message: String(cString: sqlite3_errmsg(database)))
        }
        return statement
    }

    private static func stepStatement(_ statement: OpaquePointer, table: String, in database: OpaquePointer) throws -> Bool {
        try Task.checkCancellation()
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else {
            throw ColmapPairGraphInspectorError.databaseReadFailed(table: table, code: result, message: String(cString: sqlite3_errmsg(database)))
        }
        return true
    }

    private static func readImages(from database: OpaquePointer) throws -> [DatabaseImage] {
        let statement = try prepareStatement("SELECT image_id, name FROM images ORDER BY image_id;", table: "images", in: database)
        defer { sqlite3_finalize(statement) }
        var images: [DatabaseImage] = []
        while try stepStatement(statement, table: "images", in: database) {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 1) == SQLITE_TEXT,
                  let nameBytes = sqlite3_column_text(statement, 1) else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "images", message: "image_id and name must be non-null INTEGER and TEXT values")
            }
            let imageID = sqlite3_column_int64(statement, 0)
            guard imageID >= 0, imageID < Self.pairIDDivisor else {
                throw ColmapPairGraphInspectorError.invalidImageID(imageID)
            }
            images.append(DatabaseImage(id: imageID, name: String(cString: nameBytes)))
        }
        return images
    }

    private static func validate(_ databaseImages: [DatabaseImage], against schedule: ValidatedSchedule) throws {
        var names: Set<String> = []
        var imageIDs: Set<Int64> = []
        for image in databaseImages {
            try Task.checkCancellation()
            guard imageIDs.insert(image.id).inserted else {
                throw ColmapPairGraphInspectorError.duplicateDatabaseImageID(image.id)
            }
            guard names.insert(image.name).inserted else {
                throw ColmapPairGraphInspectorError.duplicateDatabaseImageName(image.name)
            }
        }
        guard Set(schedule.imageNames) == names else {
            throw ColmapPairGraphInspectorError.imageSetMismatch(expected: schedule.imageNames.sorted(), actual: names.sorted())
        }
    }

    private func readPairRows(
        table: String,
        scheduledPairIDs: Set<Int64>,
        imageNameByID: [Int64: String],
        from database: OpaquePointer
    ) throws -> [Int64: Int64] {
        let rowCount = try readRowCount(table: table, from: database)
        guard rowCount <= scheduledPairIDs.count else {
            throw ColmapPairGraphInspectorError.tableExceedsSchedule(table: table, rows: rowCount, scheduledPairs: scheduledPairIDs.count)
        }
        let statement = try Self.prepareStatement("SELECT pair_id, rows FROM \(table);", table: table, in: database)
        defer { sqlite3_finalize(statement) }
        var result: [Int64: Int64] = [:]
        while try Self.stepStatement(statement, table: table, in: database) {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: table, message: "pair_id and rows must be non-null INTEGER values")
            }
            let pairID = sqlite3_column_int64(statement, 0)
            let rows = sqlite3_column_int64(statement, 1)
            let endpoints = try decode(pairID: pairID, table: table)
            guard imageNameByID[endpoints.first] != nil else {
                throw ColmapPairGraphInspectorError.unknownImageID(table: table, pairID: pairID, imageID: endpoints.first)
            }
            guard imageNameByID[endpoints.second] != nil else {
                throw ColmapPairGraphInspectorError.unknownImageID(table: table, pairID: pairID, imageID: endpoints.second)
            }
            guard scheduledPairIDs.contains(pairID) else {
                throw ColmapPairGraphInspectorError.pairOutsideSchedule(table: table, pairID: pairID)
            }
            guard rows >= 0 else {
                throw ColmapPairGraphInspectorError.negativeRows(table: table, pairID: pairID, rows: rows)
            }
            guard result.updateValue(rows, forKey: pairID) == nil else {
                throw ColmapPairGraphInspectorError.duplicateDatabasePair(table: table, pairID: pairID)
            }
        }
        return result
    }

    private func readDescriptorRows(imageNameByID: [Int64: String], from database: OpaquePointer) throws -> [Int64: Int64] {
        let statement = try Self.prepareStatement("SELECT image_id, rows FROM descriptors ORDER BY image_id;", table: "descriptors", in: database)
        defer { sqlite3_finalize(statement) }
        var rowsByImageID: [Int64: Int64] = [:]
        while try Self.stepStatement(statement, table: "descriptors", in: database) {
            guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "descriptors", message: "image_id and rows must be non-null INTEGER values")
            }
            let imageID = sqlite3_column_int64(statement, 0)
            let rows = sqlite3_column_int64(statement, 1)
            guard imageNameByID[imageID] != nil else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "descriptors", message: "descriptor row refers to unknown image ID \(imageID)")
            }
            guard rows >= 0 else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "descriptors", message: "descriptor row count is negative for image ID \(imageID)")
            }
            guard rowsByImageID.updateValue(rows, forKey: imageID) == nil else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "descriptors", message: "descriptor evidence contains image ID \(imageID) more than once")
            }
        }
        let expected = Set(imageNameByID.keys)
        let actual = Set(rowsByImageID.keys)
        guard actual == expected else {
            throw ColmapPairGraphInspectorError.malformedSchema(table: "descriptors", message: "descriptor evidence is missing image IDs \(expected.subtracting(actual).sorted())")
        }
        return rowsByImageID
    }

    private func validatePairRows(_ rowsByPairID: [Int64: Int64], table: String, descriptorlessImageIDs: Set<Int64>) throws {
        guard !descriptorlessImageIDs.isEmpty else { return }
        for (pairID, rows) in rowsByPairID where rows > 0 {
            try Task.checkCancellation()
            let endpoints = try decode(pairID: pairID, table: table)
            guard !descriptorlessImageIDs.contains(endpoints.first), !descriptorlessImageIDs.contains(endpoints.second) else {
                throw ColmapPairGraphInspectorError.descriptorlessImageHasCorrespondences(table: table, pairID: pairID)
            }
        }
    }

    private func readRowCount(table: String, from database: OpaquePointer) throws -> Int {
        let statement = try Self.prepareStatement("SELECT COUNT(*) FROM \(table);", table: table, in: database)
        defer { sqlite3_finalize(statement) }
        guard try Self.stepStatement(statement, table: table, in: database),
              sqlite3_column_type(statement, 0) == SQLITE_INTEGER else {
            throw ColmapPairGraphInspectorError.malformedSchema(table: table, message: "missing row count")
        }
        let count = sqlite3_column_int64(statement, 0)
        guard count >= 0, count <= Int64(Int.max) else {
            throw ColmapPairGraphInspectorError.malformedSchema(table: table, message: "row count is outside the supported range")
        }
        return Int(count)
    }

    private func requireComplete(table: String, scheduledPairIDs: Set<Int64>, recordedPairIDs: Set<Int64>) throws {
        let missing = scheduledPairIDs.subtracting(recordedPairIDs).sorted()
        guard missing.isEmpty else {
            throw ColmapPairGraphInspectorError.incompleteSuccessfulAttempt(table: table, missingPairIDs: missing)
        }
    }

    private func graphSnapshot(
        imageNames: [String],
        verifiedPairs: [ColmapScheduledPair],
        descriptorlessImageNames: Set<String>
    ) throws -> (
        componentCount: Int,
        isolatedCount: Int,
        sortedDegrees: [Int],
        articulationCount: Int,
        biconnectedBlockSizes: [Int],
        snapshot: ColmapVerifiedGraphSnapshot
    ) {
        let indexByName = Dictionary(uniqueKeysWithValues: imageNames.enumerated().map { ($0.element, $0.offset) })
        var parent = Array(imageNames.indices)
        var size = Array(repeating: 1, count: imageNames.count)
        var degrees = Array(repeating: 0, count: imageNames.count)
        func root(of index: Int) -> Int {
            var current = index
            while parent[current] != current {
                parent[current] = parent[parent[current]]
                current = parent[current]
            }
            return current
        }

        for pair in verifiedPairs {
            try Task.checkCancellation()
            guard let first = indexByName[pair.firstImageName], let second = indexByName[pair.secondImageName] else {
                throw ColmapPairGraphInspectorError.scheduledPairUnknownImage(
                    indexByName[pair.firstImageName] == nil ? pair.firstImageName : pair.secondImageName
                )
            }
            degrees[first] += 1
            degrees[second] += 1
            var r1 = root(of: first)
            var r2 = root(of: second)
            if r1 != r2 {
                if size[r1] < size[r2] || (size[r1] == size[r2] && r1 > r2) { swap(&r1, &r2) }
                parent[r2] = r1
                size[r1] += size[r2]
            }
        }

        var membersByRoot: [Int: [String]] = [:]
        for index in imageNames.indices {
            try Task.checkCancellation()
            membersByRoot[root(of: index), default: []].append(imageNames[index])
        }
        let components = membersByRoot.values.sorted { indexByName[$0[0]]! < indexByName[$1[0]]! }
        let dominantComponent = components.max { $0.count < $1.count } ?? components[0]
        let sortedDegrees = degrees.sorted()
        let robustness = try biconnectedRobustness(
            imageNames: imageNames,
            verifiedPairs: verifiedPairs,
            descriptorlessImageNames: descriptorlessImageNames,
            includedImageNames: Set(dominantComponent),
            indexByName: indexByName
        )
        return (
            componentCount: components.count,
            isolatedCount: sortedDegrees.count(where: { $0 == 0 }),
            sortedDegrees: sortedDegrees,
            articulationCount: robustness.articulationCount,
            biconnectedBlockSizes: robustness.blockSizes,
            snapshot: ColmapVerifiedGraphSnapshot(verifiedPairs: verifiedPairs, components: components)
        )
    }

    private func biconnectedRobustness(
        imageNames: [String],
        verifiedPairs: [ColmapScheduledPair],
        descriptorlessImageNames: Set<String>,
        includedImageNames: Set<String>,
        indexByName: [String: Int]
    ) throws -> (articulationCount: Int, blockSizes: [Int]) {
        struct Edge: Sendable {
            let id, first, second: Int
            func other(than vertex: Int) -> Int { vertex == first ? second : first }
        }
        struct Frame: Sendable { let vertex: Int; var nextEdgeIndex: Int }

        var adjacency = Array(repeating: [Edge](), count: imageNames.count)
        for (edgeID, pair) in verifiedPairs.enumerated() {
            try Task.checkCancellation()
            if !includedImageNames.contains(pair.firstImageName) || !includedImageNames.contains(pair.secondImageName)
                || descriptorlessImageNames.contains(pair.firstImageName) || descriptorlessImageNames.contains(pair.secondImageName) {
                continue
            }
            guard let first = indexByName[pair.firstImageName], let second = indexByName[pair.secondImageName] else {
                throw ColmapPairGraphInspectorError.scheduledPairUnknownImage(
                    indexByName[pair.firstImageName] == nil ? pair.firstImageName : pair.secondImageName
                )
            }
            let edge = Edge(id: edgeID, first: first, second: second)
            adjacency[first].append(edge)
            adjacency[second].append(edge)
        }

        var discovery = Array(repeating: -1, count: imageNames.count)
        var low = Array(repeating: 0, count: imageNames.count)
        var parent = Array(repeating: -1, count: imageNames.count)
        var parentEdge = Array(repeating: -1, count: imageNames.count)
        var childCount = Array(repeating: 0, count: imageNames.count)
        var articulationVertices: Set<Int> = []
        var edgeStack: [Edge] = []
        var blockSizes: [Int] = []
        var timestamp = 0

        func popBlock(endingAt edgeID: Int) throws -> Int {
            var vertices: Set<Int> = []
            var foundBoundary = false
            while let edge = edgeStack.popLast() {
                try Task.checkCancellation()
                vertices.insert(edge.first)
                vertices.insert(edge.second)
                if edge.id == edgeID { foundBoundary = true; break }
            }
            guard foundBoundary else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "two_view_geometries", message: "verified graph block boundary is missing")
            }
            return vertices.count
        }

        for root in imageNames.indices {
            try Task.checkCancellation()
            guard includedImageNames.contains(imageNames[root]),
                  !descriptorlessImageNames.contains(imageNames[root]),
                  discovery[root] == -1 else {
                continue
            }
            discovery[root] = timestamp
            low[root] = timestamp
            timestamp += 1
            var traversal = [Frame(vertex: root, nextEdgeIndex: 0)]

            while !traversal.isEmpty {
                try Task.checkCancellation()
                let vertex = traversal[traversal.count - 1].vertex
                let nextEdgeIndex = traversal[traversal.count - 1].nextEdgeIndex
                if nextEdgeIndex < adjacency[vertex].count {
                    let edge = adjacency[vertex][nextEdgeIndex]
                    traversal[traversal.count - 1].nextEdgeIndex += 1
                    let neighbor = edge.other(than: vertex)
                    if discovery[neighbor] == -1 {
                        parent[neighbor] = vertex
                        parentEdge[neighbor] = edge.id
                        childCount[vertex] += 1
                        edgeStack.append(edge)
                        discovery[neighbor] = timestamp
                        low[neighbor] = timestamp
                        timestamp += 1
                        traversal.append(Frame(vertex: neighbor, nextEdgeIndex: 0))
                    } else if edge.id != parentEdge[vertex], discovery[neighbor] < discovery[vertex] {
                        low[vertex] = min(low[vertex], discovery[neighbor])
                        edgeStack.append(edge)
                    }
                    continue
                }
                traversal.removeLast()
                let parentVertex = parent[vertex]
                guard parentVertex != -1 else {
                    if childCount[vertex] > 1 { articulationVertices.insert(vertex) }
                    continue
                }
                low[parentVertex] = min(low[parentVertex], low[vertex])
                if low[vertex] >= discovery[parentVertex] {
                    if parent[parentVertex] != -1 || childCount[parentVertex] > 1 {
                        articulationVertices.insert(parentVertex)
                    }
                    let blockSize = try popBlock(endingAt: parentEdge[vertex])
                    if blockSize > 0 { blockSizes.append(blockSize) }
                }
            }
            guard edgeStack.isEmpty else {
                throw ColmapPairGraphInspectorError.malformedSchema(table: "two_view_geometries", message: "verified graph traversal left unassigned edges")
            }
        }
        blockSizes.sort(by: >)
        return (articulationVertices.count, blockSizes)
    }

    private func nearestRank(_ sortedValues: [Int], percentile: Double) -> Int {
        guard !sortedValues.isEmpty else { return 0 }
        let rank = max(1, Int(ceil(percentile * Double(sortedValues.count))))
        return sortedValues[min(rank - 1, sortedValues.count - 1)]
    }

    private func decode(pairID: Int64, table: String) throws -> (first: Int64, second: Int64) {
        guard pairID > 0 else { throw ColmapPairGraphInspectorError.invalidPairID(table: table, pairID: pairID) }
        let (first, second) = (pairID / Self.pairIDDivisor, pairID % Self.pairIDDivisor)
        guard first >= 0, second > first, second < Self.pairIDDivisor else {
            throw ColmapPairGraphInspectorError.invalidPairID(table: table, pairID: pairID)
        }
        return (first, second)
    }

    private func execute(_ sql: String, operation: String, in database: OpaquePointer) throws {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &message)
        defer { sqlite3_free(message) }
        guard result == SQLITE_OK else {
            throw ColmapPairGraphInspectorError.databaseOperationFailed(
                operation: operation,
                code: result,
                message: message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            )
        }
    }

    private struct DatabaseImage { let id: Int64; let name: String }

    private struct ValidatedSchedule {
        let imageNames: [String]
        let pairs: [ColmapScheduledPair]

        init(_ schedule: ColmapPairSchedule) throws {
            guard !schedule.imageNames.isEmpty else { throw ColmapPairGraphInspectorError.emptyImageSet }
            var names: Set<String> = []
            for name in schedule.imageNames {
                try Task.checkCancellation()
                guard !name.isEmpty, !name.contains(where: \.isWhitespace) else {
                    throw ColmapPairGraphInspectorError.invalidImageName(name)
                }
                guard names.insert(name).inserted else {
                    throw ColmapPairGraphInspectorError.duplicateImageName(name)
                }
            }
            var edges: Set<NameEdge> = []
            for pair in schedule.pairs {
                try Task.checkCancellation()
                guard names.contains(pair.firstImageName) else {
                    throw ColmapPairGraphInspectorError.scheduledPairUnknownImage(pair.firstImageName)
                }
                guard names.contains(pair.secondImageName) else {
                    throw ColmapPairGraphInspectorError.scheduledPairUnknownImage(pair.secondImageName)
                }
                guard pair.firstImageName != pair.secondImageName else {
                    throw ColmapPairGraphInspectorError.scheduledSelfPair(pair.firstImageName)
                }
                let edge = NameEdge(pair.firstImageName, pair.secondImageName)
                guard edges.insert(edge).inserted else {
                    throw ColmapPairGraphInspectorError.duplicateScheduledPair(edge.first, edge.second)
                }
            }
            imageNames = schedule.imageNames
            pairs = schedule.pairs
        }

        func pairIDs(imageIDByName: [String: Int64]) throws -> [NameEdge: Int64] {
            var result: [NameEdge: Int64] = [:]
            for pair in pairs {
                result[NameEdge(pair.firstImageName, pair.secondImageName)] = try pairID(for: pair, imageIDByName: imageIDByName)
            }
            return result
        }

        func pairID(for pair: ColmapScheduledPair, imageIDByName: [String: Int64]) throws -> Int64 {
            try Task.checkCancellation()
            guard let firstID = imageIDByName[pair.firstImageName], let secondID = imageIDByName[pair.secondImageName] else {
                throw ColmapPairGraphInspectorError.imageSetMismatch(expected: imageNames.sorted(), actual: imageIDByName.keys.sorted())
            }
            return min(firstID, secondID) * ColmapPairGraphInspector.pairIDDivisor + max(firstID, secondID)
        }
    }

    struct NameEdge: Hashable {
        let first, second: String
        init(_ first: String, _ second: String) {
            (self.first, self.second) = first < second ? (first, second) : (second, first)
        }
    }
}
