import Darwin
import Foundation
import SQLite3

enum ColmapSparseModelFormat: String, Sendable, Equatable {
    case binary
    case text
}

enum ColmapSparseModelBinaryIssue: Sendable, Equatable {
    case invalidImageCount
    case truncated
    case missingNameTerminator
    case nameTooLong
    case invalidUTF8
    case invalidImageID
    case nonfinitePose
    case zeroQuaternion
    case invalidCameraID
    case pointCountOverflow
    case trailingBytes
}

enum ColmapSparseModelTextIssue: Sendable, Equatable {
    case missingImages
    case invalidPoseLine
    case missingObservationLine
    case invalidObservationLine
    case invalidUTF8
    case lineTooLong
}

enum ColmapSparseModelMembershipReaderError: Error, LocalizedError, Equatable {
    case emptySelectedImageSet
    case invalidSelectedImageName(String)
    case duplicateSelectedImageName(String)
    case unsafeDatabaseFile
    case databaseOpenFailed(code: Int32, message: String)
    case databaseReadFailed(code: Int32, message: String)
    case invalidDatabaseImageID(Int64)
    case invalidDatabaseImageName
    case duplicateDatabaseImageID(UInt32)
    case duplicateDatabaseImageName(String)
    case databaseImageSetMismatch(expected: [String], actual: [String])
    case emptyModelSet
    case invalidModelDirectory(String)
    case duplicateModelOrder(Int)
    case missingModelFamily(modelOrder: Int)
    case partialModelFamily(modelOrder: Int, format: ColmapSparseModelFormat)
    case unsafeModelFile(modelOrder: Int, file: String)
    case malformedBinary(modelOrder: Int, issue: ColmapSparseModelBinaryIssue)
    case malformedText(modelOrder: Int, line: Int, issue: ColmapSparseModelTextIssue)
    case duplicateModelImageID(modelOrder: Int, imageID: UInt32)
    case duplicateModelImageName(modelOrder: Int, name: String)
    case unknownModelImageID(modelOrder: Int, imageID: UInt32)
    case imageBindingMismatch(modelOrder: Int, imageID: UInt32, expectedName: String, actualName: String)
    case unknownModelImageName(modelOrder: Int, name: String)

    var errorDescription: String? {
        switch self {
        case .emptySelectedImageSet: "The selected input does not contain any images."
        case .invalidSelectedImageName(let name): "The selected input contains an invalid image name: \(name)."
        case .duplicateSelectedImageName(let name): "The selected input contains the image more than once: \(name)."
        case .unsafeDatabaseFile: "The COLMAP database must be a stable, ordinary file."
        case .databaseOpenFailed(let code, let message): "Could not open the COLMAP database (SQLite \(code)): \(message)"
        case .databaseReadFailed(let code, let message): "Could not read the COLMAP image table (SQLite \(code)): \(message)"
        case .invalidDatabaseImageID(let imageID): "The COLMAP database contains an invalid image ID: \(imageID)."
        case .invalidDatabaseImageName: "The COLMAP database contains an invalid image name."
        case .duplicateDatabaseImageID(let imageID): "The COLMAP database contains image ID \(imageID) more than once."
        case .duplicateDatabaseImageName(let name): "The COLMAP database contains the image more than once: \(name)."
        case .databaseImageSetMismatch(let expected, let actual): "The COLMAP database image set does not match the selected input (expected \(expected), found \(actual))."
        case .emptyModelSet: "COLMAP did not produce any sparse models."
        case .invalidModelDirectory(let name): "COLMAP produced an invalid sparse-model directory: \(name)."
        case .duplicateModelOrder(let order): "COLMAP produced sparse-model directory \(order) more than once."
        case .missingModelFamily(let order): "COLMAP sparse model \(order) has no complete model files."
        case .partialModelFamily(let order, let format): "COLMAP sparse model \(order) has an incomplete \(format.rawValue) file family."
        case .unsafeModelFile(let order, let file): "COLMAP sparse model \(order) contains an unsafe or changing \(file)."
        case .malformedBinary(let order, let issue): "COLMAP sparse model \(order) has malformed images.bin data (\(issue))."
        case .malformedText(let order, let line, let issue): "COLMAP sparse model \(order) has malformed images.txt data at line \(line) (\(issue))."
        case .duplicateModelImageID(let order, let imageID): "COLMAP sparse model \(order) contains image ID \(imageID) more than once."
        case .duplicateModelImageName(let order, let name): "COLMAP sparse model \(order) contains the image more than once: \(name)."
        case .unknownModelImageID(let order, let imageID): "COLMAP sparse model \(order) refers to unknown image ID \(imageID)."
        case .imageBindingMismatch(let order, let imageID, let expected, let actual): "COLMAP sparse model \(order) binds image ID \(imageID) to \(actual), but the database binds it to \(expected)."
        case .unknownModelImageName(let order, let name): "COLMAP sparse model \(order) refers to an image outside the selected set: \(name)."
        }
    }
}

struct ColmapSparseModelMembership: Sendable, Equatable {
    let modelOrder: Int
    let imageIDs: Set<UInt32>
}

struct ColmapSparseModelMembershipSummary: Sendable, Equatable {
    let models: [ColmapSparseModelMembership]
    let unionImageIDs: Set<UInt32>
    let largestModelRegisteredViewCount: Int
    let secondLargestModelRegisteredViewCount: Int
    let imageNamesByID: [UInt32: String]

    var modelCount: Int { models.count }
    var unionRegisteredViewCount: Int { unionImageIDs.count }

    fileprivate init(models: [ColmapSparseModelMembership], imageNamesByID: [UInt32: String]) {
        self.models = models.sorted { $0.modelOrder < $1.modelOrder }
        unionImageIDs = models.reduce(into: Set<UInt32>()) { $0.formUnion($1.imageIDs) }
        let sizes = models.map { $0.imageIDs.count }.sorted(by: >)
        largestModelRegisteredViewCount = sizes.first ?? 0
        secondLargestModelRegisteredViewCount = sizes.dropFirst().first ?? 0
        self.imageNamesByID = imageNamesByID
    }
}

struct ColmapSparseModelMembershipReader: Sendable {
    private static let maximumCOLMAPImageID: Int64 = 2_147_483_646
    private static let maximumImageNameBytes = 4_096
    private static let binaryFiles = ["cameras.bin", "images.bin", "points3D.bin"]
    private static let textFiles = ["cameras.txt", "images.txt", "points3D.txt"]

    let databaseURL: URL
    let selectedImageNames: [String]

    func read(
        modelDirectories: [URL],
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ColmapSparseModelMembershipSummary {
        try checkCancellation()
        let selectedNames = try validatedSelectedImageNames(checkCancellation: checkCancellation)
        let orderedModels = try validatedModelDirectories(modelDirectories, checkCancellation: checkCancellation)
        let handle = try openDatabase()
        let database: OpaquePointer
        do {
            database = try handle.requireDatabase()
        } catch {
            throw mappedDatabase(error)
        }
        sqlite3_extended_result_codes(database, 1)
        guard sqlite3_busy_timeout(database, 5_000) == SQLITE_OK else { throw databaseFailure(database) }
        try execute("PRAGMA query_only = ON;", in: database)
        let memberships = try handle.withTransaction(
            mode: .deferred,
            operation: "sparse model membership snapshot",
            makeOperationError: { _, code, message in
                ColmapSparseModelMembershipReaderError.databaseReadFailed(code: code, message: message)
            }
        ) { database -> (memberships: [ColmapSparseModelMembership], imageNamesByID: [UInt32: String]) in
            let databaseImages = try readDatabaseImages(database, checkCancellation: checkCancellation)
            let actualNames = databaseImages.values.sorted()
            guard actualNames == selectedNames.sorted() else {
                throw ColmapSparseModelMembershipReaderError.databaseImageSetMismatch(
                    expected: selectedNames.sorted(),
                    actual: actualNames
                )
            }

            var memberships: [ColmapSparseModelMembership] = []
            memberships.reserveCapacity(orderedModels.count)
            for model in orderedModels {
                try checkCancellation()
                let records = try readModel(model, maximumImageCount: databaseImages.count, checkCancellation: checkCancellation)
                let imageIDs = try bind(records, modelOrder: model.order, databaseImages: databaseImages, checkCancellation: checkCancellation)
                memberships.append(ColmapSparseModelMembership(modelOrder: model.order, imageIDs: imageIDs))
            }

            try checkCancellation()
            return (memberships, databaseImages)
        }
        do {
            try handle.verifyUnchanged()
        } catch {
            throw mappedDatabase(error)
        }
        return ColmapSparseModelMembershipSummary(models: memberships.memberships, imageNamesByID: memberships.imageNamesByID)
    }

    func registeredImageNames(
        in modelDirectory: URL,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> [String] {
        try checkCancellation()
        let selectedNames = try validatedSelectedImageNames(checkCancellation: checkCancellation)
        let models = try validatedModelDirectories([modelDirectory], checkCancellation: checkCancellation)
        guard let model = models.first else { throw ColmapSparseModelMembershipReaderError.emptyModelSet }
        let records = try readModel(model, maximumImageCount: selectedNames.count, checkCancellation: checkCancellation)
        let selectedSet = Set(selectedNames)
        var imageIDs: Set<UInt32> = []
        var registeredNames: Set<String> = []
        for record in records {
            try checkCancellation()
            guard imageIDs.insert(record.id).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateModelImageID(modelOrder: model.order, imageID: record.id)
            }
            guard registeredNames.insert(record.name).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateModelImageName(modelOrder: model.order, name: record.name)
            }
            guard selectedSet.contains(record.name) else {
                throw ColmapSparseModelMembershipReaderError.unknownModelImageName(modelOrder: model.order, name: record.name)
            }
        }
        let ordered = selectedNames.filter(registeredNames.contains)
        guard !ordered.isEmpty, ordered.count == registeredNames.count else {
            throw ColmapSparseModelMembershipReaderError.emptySelectedImageSet
        }
        return ordered
    }

    private func validatedSelectedImageNames(checkCancellation: () throws -> Void) throws -> [String] {
        guard !selectedImageNames.isEmpty else { throw ColmapSparseModelMembershipReaderError.emptySelectedImageSet }
        var seen: Set<String> = []
        for name in selectedImageNames {
            try checkCancellation()
            guard !name.isEmpty, !name.contains("\0"), name.utf8.count <= Self.maximumImageNameBytes else {
                throw ColmapSparseModelMembershipReaderError.invalidSelectedImageName(name)
            }
            guard seen.insert(name).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateSelectedImageName(name)
            }
        }
        return selectedImageNames
    }

    private func validatedModelDirectories(_ directories: [URL], checkCancellation: () throws -> Void) throws -> [ModelDirectory] {
        guard !directories.isEmpty else { throw ColmapSparseModelMembershipReaderError.emptyModelSet }
        var seenOrders: Set<Int> = []
        var models: [ModelDirectory] = []
        models.reserveCapacity(directories.count)
        for directory in directories {
            try checkCancellation()
            let name = directory.lastPathComponent
            guard directory.isFileURL,
                  let order = Int(name),
                  order >= 0,
                  String(order) == name,
                  let snapshot = try? lstatSnapshot(at: directory),
                  (snapshot.mode & S_IFMT) == S_IFDIR else {
                throw ColmapSparseModelMembershipReaderError.invalidModelDirectory(name)
            }
            guard seenOrders.insert(order).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateModelOrder(order)
            }
            models.append(ModelDirectory(url: directory, order: order))
        }
        return models.sorted { $0.order < $1.order }
    }

    private func openDatabase() throws -> ColmapSQLiteDatabaseHandle {
        do {
            return try ColmapSQLiteDatabaseHandle.open(at: databaseURL, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
        } catch {
            throw mappedDatabase(error)
        }
    }

    private func mappedDatabase(_ error: Error) -> ColmapSparseModelMembershipReaderError {
        switch error as? ColmapSQLiteDatabaseHandleError {
        case .unsafeDatabaseFile, .handleClosed: .unsafeDatabaseFile
        case .openFailed(let code, let message): .databaseOpenFailed(code: code, message: message)
        case .verificationFailed(let code, let message): .databaseOpenFailed(code: code, message: "File identity verification failed: \(message)")
        case nil: .databaseOpenFailed(code: SQLITE_ERROR, message: error.localizedDescription)
        }
    }

    private func databaseFailure(_ database: OpaquePointer) -> ColmapSparseModelMembershipReaderError {
        .databaseReadFailed(code: sqlite3_extended_errcode(database), message: String(cString: sqlite3_errmsg(database)))
    }

    private func execute(_ sql: String, in database: OpaquePointer) throws {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &message)
        defer { sqlite3_free(message) }
        guard result == SQLITE_OK else {
            throw ColmapSparseModelMembershipReaderError.databaseReadFailed(
                code: result,
                message: message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            )
        }
    }

    private func readDatabaseImages(_ database: OpaquePointer, checkCancellation: () throws -> Void) throws -> [UInt32: String] {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, "SELECT image_id, name FROM images ORDER BY image_id;", -1, &statement, nil)
        guard result == SQLITE_OK, let statement else { throw databaseFailure(database) }
        defer { sqlite3_finalize(statement) }

        var images: [UInt32: String] = [:]
        var names: Set<String> = []
        while true {
            try checkCancellation()
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW,
                  sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 1) == SQLITE_TEXT else {
                throw databaseFailure(database)
            }
            let rawID = sqlite3_column_int64(statement, 0)
            guard rawID > 0, rawID <= Self.maximumCOLMAPImageID else {
                throw ColmapSparseModelMembershipReaderError.invalidDatabaseImageID(rawID)
            }
            guard let namePointer = sqlite3_column_text(statement, 1) else {
                throw ColmapSparseModelMembershipReaderError.invalidDatabaseImageName
            }
            let byteCount = Int(sqlite3_column_bytes(statement, 1))
            let bytes = UnsafeBufferPointer(start: namePointer, count: byteCount)
            guard byteCount > 0, byteCount <= Self.maximumImageNameBytes, !bytes.contains(0),
                  let name = String(bytes: bytes, encoding: .utf8) else {
                throw ColmapSparseModelMembershipReaderError.invalidDatabaseImageName
            }
            let imageID = UInt32(rawID)
            guard images.updateValue(name, forKey: imageID) == nil else {
                throw ColmapSparseModelMembershipReaderError.duplicateDatabaseImageID(imageID)
            }
            guard names.insert(name).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateDatabaseImageName(name)
            }
        }
        return images
    }

    private func readModel(
        _ model: ModelDirectory,
        maximumImageCount: Int,
        checkCancellation: () throws -> Void
    ) throws -> [ParsedImage] {
        let binary = try presentFiles(Self.binaryFiles, in: model, checkCancellation: checkCancellation)
        let text = try presentFiles(Self.textFiles, in: model, checkCancellation: checkCancellation)
        if !binary.isEmpty, binary.count != Self.binaryFiles.count {
            throw ColmapSparseModelMembershipReaderError.partialModelFamily(modelOrder: model.order, format: .binary)
        }
        if !text.isEmpty, text.count != Self.textFiles.count {
            throw ColmapSparseModelMembershipReaderError.partialModelFamily(modelOrder: model.order, format: .text)
        }
        guard !binary.isEmpty || !text.isEmpty else {
            throw ColmapSparseModelMembershipReaderError.missingModelFamily(modelOrder: model.order)
        }
        if binary.count == Self.binaryFiles.count {
            return try readBinaryImages(
                at: model.url.appendingPathComponent("images.bin"),
                modelOrder: model.order,
                maximumImageCount: maximumImageCount,
                checkCancellation: checkCancellation
            )
        }
        return try readTextImages(
            at: model.url.appendingPathComponent("images.txt"),
            modelOrder: model.order,
            maximumImageCount: maximumImageCount,
            checkCancellation: checkCancellation
        )
    }

    private func presentFiles(_ fileNames: [String], in model: ModelDirectory, checkCancellation: () throws -> Void) throws -> [String] {
        var present: [String] = []
        for name in fileNames {
            try checkCancellation()
            let url = model.url.appendingPathComponent(name)
            do {
                guard let snapshot = try lstatSnapshot(at: url) else { continue }
                guard (snapshot.mode & S_IFMT) == S_IFREG,
                      snapshot.linkCount == 1,
                      snapshot.size >= 0,
                      snapshot.size <= maximumBytes(for: name) else {
                    throw ColmapSparseModelMembershipReaderError.unsafeModelFile(modelOrder: model.order, file: name)
                }
                present.append(name)
            } catch let error as ColmapSparseModelMembershipReaderError {
                throw error
            } catch {
                throw ColmapSparseModelMembershipReaderError.unsafeModelFile(modelOrder: model.order, file: name)
            }
        }
        return present
    }

    private func lstatSnapshot(at url: URL) throws -> (mode: mode_t, linkCount: nlink_t, size: off_t)? {
        var st = stat()
        while true {
            let result = Darwin.lstat(url.path, &st)
            if result < 0, errno == EINTR { continue }
            if result < 0, errno == ENOENT { return nil }
            guard result == 0 else { throw POSIXError(.EIO) }
            return (st.st_mode, st.st_nlink, st.st_size)
        }
    }

    private func maximumBytes(for name: String) -> off_t {
        switch name {
        case "cameras.bin", "cameras.txt": off_t(ColmapTextFileLimits.cameras)
        case "images.bin", "images.txt": off_t(ColmapTextFileLimits.images)
        default: off_t(ColmapTextFileLimits.points)
        }
    }

    private func readBinaryImages(
        at url: URL,
        modelOrder: Int,
        maximumImageCount: Int,
        checkCancellation: () throws -> Void
    ) throws -> [ParsedImage] {
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: ColmapTextFileLimits.images)
        } catch {
            throw ColmapSparseModelMembershipReaderError.unsafeModelFile(modelOrder: modelOrder, file: url.lastPathComponent)
        }
        var cursor = BinaryCursor(data: data, modelOrder: modelOrder)
        let count = try cursor.readUInt64()
        guard count > 0, count <= UInt64(maximumImageCount), count <= UInt64(Int.max) else {
            throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .invalidImageCount)
        }
        var records: [ParsedImage] = []
        records.reserveCapacity(Int(count))
        for _ in 0..<count {
            try checkCancellation()
            let imageID = try cursor.readUInt32()
            guard imageID > 0, Int64(imageID) <= Self.maximumCOLMAPImageID else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .invalidImageID)
            }
            var pose: [Double] = []
            pose.reserveCapacity(7)
            for _ in 0..<7 { pose.append(try cursor.readDouble()) }
            guard pose.allSatisfy(\.isFinite) else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .nonfinitePose)
            }
            let norm = pose[0..<4].reduce(0.0) { $0 + $1 * $1 }
            guard norm.isFinite else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .nonfinitePose)
            }
            guard norm > 0 else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .zeroQuaternion)
            }
            guard try cursor.readUInt32() > 0 else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .invalidCameraID)
            }
            let name = try cursor.readName(maximumBytes: Self.maximumImageNameBytes)
            try cursor.skipPointRecords(count: try cursor.readUInt64())
            records.append(ParsedImage(id: imageID, name: name, line: nil))
        }
        try cursor.requireEndOfFile()
        return records
    }

    private func readTextImages(
        at url: URL,
        modelOrder: Int,
        maximumImageCount: Int,
        checkCancellation: () throws -> Void
    ) throws -> [ParsedImage] {
        let reader: BoundedUTF8LineReader
        do {
            reader = try BoundedUTF8LineReader(at: url, maximumBytes: ColmapTextFileLimits.images, maximumLineBytes: ColmapTextFileLimits.maximumLine)
        } catch {
            throw mappedTextReader(error, modelOrder: modelOrder)
        }
        var records: [ParsedImage] = []
        var pendingPoseLine: Int?
        while true {
            let line: BoundedUTF8LineReader.Line?
            do {
                line = try reader.next(checkCancellation: checkCancellation)
            } catch {
                throw mappedTextReader(error, modelOrder: modelOrder)
            }
            guard let line else { break }
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if pendingPoseLine != nil {
                guard !trimmed.hasPrefix("#"), validObservationLine(trimmed) else {
                    throw ColmapSparseModelMembershipReaderError.malformedText(modelOrder: modelOrder, line: line.number, issue: .invalidObservationLine)
                }
                pendingPoseLine = nil
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let record = parsedTextPose(line.text, line: line.number) else {
                throw ColmapSparseModelMembershipReaderError.malformedText(modelOrder: modelOrder, line: line.number, issue: .invalidPoseLine)
            }
            records.append(record)
            guard records.count <= maximumImageCount else {
                throw ColmapSparseModelMembershipReaderError.malformedText(modelOrder: modelOrder, line: line.number, issue: .invalidPoseLine)
            }
            pendingPoseLine = line.number
        }
        if let pendingPoseLine {
            throw ColmapSparseModelMembershipReaderError.malformedText(modelOrder: modelOrder, line: pendingPoseLine, issue: .missingObservationLine)
        }
        guard !records.isEmpty else {
            throw ColmapSparseModelMembershipReaderError.malformedText(modelOrder: modelOrder, line: 0, issue: .missingImages)
        }
        return records
    }

    private func mappedTextReader(_ error: Error, modelOrder: Int) -> ColmapSparseModelMembershipReaderError {
        switch error as? BoundedUTF8LineReader.Error {
        case .invalidUTF8: .malformedText(modelOrder: modelOrder, line: 0, issue: .invalidUTF8)
        case .lineTooLong: .malformedText(modelOrder: modelOrder, line: 0, issue: .lineTooLong)
        default: .unsafeModelFile(modelOrder: modelOrder, file: "images.txt")
        }
    }

    private func parsedTextPose(_ text: String, line: Int) -> ParsedImage? {
        var cursor = TokenCursor(text)
        var fields: [Substring] = []
        fields.reserveCapacity(9)
        for _ in 0..<9 {
            guard let token = cursor.next() else { return nil }
            fields.append(token)
        }
        guard let name = cursor.remainder(),
              name.utf8.count <= Self.maximumImageNameBytes,
              !name.contains("\0"),
              let imageID = UInt32(fields[0]), imageID > 0, Int64(imageID) <= Self.maximumCOLMAPImageID,
              let cameraID = UInt32(fields[8]), cameraID > 0 else {
            return nil
        }
        let pose = fields[1...7].compactMap(Double.init)
        guard pose.count == 7, pose.allSatisfy(\.isFinite) else { return nil }
        let norm = pose[0..<4].reduce(0.0) { $0 + $1 * $1 }
        guard norm.isFinite, norm > 0 else { return nil }
        return ParsedImage(id: imageID, name: String(name), line: line)
    }

    private func validObservationLine(_ text: String) -> Bool {
        if text.isEmpty { return true }
        var cursor = TokenCursor(text)
        var tokens: [Substring] = []
        while let token = cursor.next() { tokens.append(token) }
        guard !tokens.isEmpty, tokens.count.isMultiple(of: 3) else { return false }
        for index in stride(from: 0, to: tokens.count, by: 3) {
            guard let x = Double(tokens[index]), x.isFinite,
                  let y = Double(tokens[index + 1]), y.isFinite else { return false }
            let pointID = tokens[index + 2]
            guard pointID == "-1" || UInt64(pointID) != nil else { return false }
        }
        return true
    }

    private func bind(
        _ records: [ParsedImage],
        modelOrder: Int,
        databaseImages: [UInt32: String],
        checkCancellation: () throws -> Void
    ) throws -> Set<UInt32> {
        var imageIDs: Set<UInt32> = []
        var names: Set<String> = []
        for record in records {
            try checkCancellation()
            guard imageIDs.insert(record.id).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateModelImageID(modelOrder: modelOrder, imageID: record.id)
            }
            guard names.insert(record.name).inserted else {
                throw ColmapSparseModelMembershipReaderError.duplicateModelImageName(modelOrder: modelOrder, name: record.name)
            }
            guard let expectedName = databaseImages[record.id] else {
                throw ColmapSparseModelMembershipReaderError.unknownModelImageID(modelOrder: modelOrder, imageID: record.id)
            }
            guard record.name == expectedName else {
                throw ColmapSparseModelMembershipReaderError.imageBindingMismatch(
                    modelOrder: modelOrder,
                    imageID: record.id,
                    expectedName: expectedName,
                    actualName: record.name
                )
            }
        }
        return imageIDs
    }

    private struct ModelDirectory { let url: URL; let order: Int }
    private struct ParsedImage { let id: UInt32; let name: String; let line: Int? }

    private struct TokenCursor {
        let text: String
        var index: String.Index

        init(_ text: String) {
            self.text = text
            index = text.startIndex
        }

        mutating func next() -> Substring? {
            skipWhitespace()
            guard index < text.endIndex else { return nil }
            let start = index
            while index < text.endIndex, !text[index].isWhitespace { index = text.index(after: index) }
            return text[start..<index]
        }

        mutating func remainder() -> Substring? {
            skipWhitespace()
            return index < text.endIndex ? text[index...] : nil
        }

        private mutating func skipWhitespace() {
            while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
        }
    }

    private struct BinaryCursor {
        let data: Data
        let modelOrder: Int
        var offset = 0

        mutating func readUInt32() throws -> UInt32 {
            let slice = try take(4)
            return slice.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << UInt32($1.offset * 8) }
        }

        mutating func readUInt64() throws -> UInt64 {
            let slice = try take(8)
            return slice.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << UInt64($1.offset * 8) }
        }

        mutating func readDouble() throws -> Double {
            Double(bitPattern: try readUInt64())
        }

        mutating func readName(maximumBytes: Int) throws -> String {
            let remaining = data[offset...]
            guard let zeroIndex = remaining.firstIndex(of: 0) else {
                if remaining.count > maximumBytes {
                    throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .nameTooLong)
                }
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .missingNameTerminator)
            }
            let length = zeroIndex - offset
            guard length <= maximumBytes else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .nameTooLong)
            }
            let nameSlice = data[offset..<zeroIndex]
            offset = zeroIndex + 1
            guard !nameSlice.isEmpty, let name = String(data: nameSlice, encoding: .utf8) else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .invalidUTF8)
            }
            return name
        }

        mutating func skipPointRecords(count: UInt64) throws {
            let (bytes, overflow) = count.multipliedReportingOverflow(by: 24)
            guard !overflow else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .pointCountOverflow)
            }
            guard bytes <= UInt64(data.count - offset) else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .truncated)
            }
            offset += Int(bytes)
        }

        func requireEndOfFile() throws {
            guard offset == data.count else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .trailingBytes)
            }
        }

        private mutating func take(_ count: Int) throws -> Data.SubSequence {
            guard offset + count <= data.count else {
                throw ColmapSparseModelMembershipReaderError.malformedBinary(modelOrder: modelOrder, issue: .truncated)
            }
            defer { offset += count }
            return data[offset..<(offset + count)]
        }
    }
}
