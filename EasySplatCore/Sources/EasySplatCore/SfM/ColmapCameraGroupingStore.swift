import Foundation
import SQLite3

struct ColmapSelectedImageCameraEvidence: Sendable, Equatable {
    let imageName: String
    let sourceGroupID: String
    let isVideo: Bool
}

public enum ColmapCameraGroupingMode: String, Codable, Sendable, Equatable {
    case preserveExisting
    case videoSourceGroups
    case allSelectedImagesShared
}

public struct ColmapCameraGroupReceipt: Codable, Sendable, Equatable {
    public let sourceGroupID: String
    public let memberCount: Int
    public let canonicalCameraID: Int64

    public init(sourceGroupID: String, memberCount: Int, canonicalCameraID: Int64) {
        self.sourceGroupID = sourceGroupID
        self.memberCount = memberCount
        self.canonicalCameraID = canonicalCameraID
    }
}

public struct ColmapCameraGroupingReceipt: Codable, Sendable, Equatable {
    public enum GroupingResult: Sendable, Equatable {
        case preservedExisting(cameraCount: Int)
        case videoSourceGroups(
            cameraCountBefore: Int,
            cameraCountAfter: Int,
            groups: [ColmapCameraGroupReceipt]
        )
        case allSelectedImagesShared(
            cameraCountBefore: Int,
            cameraCountAfter: Int,
            canonicalCameraID: Int64,
            memberCount: Int
        )
    }

    static let allSelectedImagesGroupID = "all-selected-images"

    public let mode: ColmapCameraGroupingMode
    public let cameraCountBefore: Int
    public let cameraCountAfter: Int
    public let groupedVideoSourceCount: Int
    public let groups: [ColmapCameraGroupReceipt]

    public init(
        mode: ColmapCameraGroupingMode,
        cameraCountBefore: Int,
        cameraCountAfter: Int,
        groupedVideoSourceCount: Int,
        groups: [ColmapCameraGroupReceipt]
    ) {
        self.mode = mode
        self.cameraCountBefore = cameraCountBefore
        self.cameraCountAfter = cameraCountAfter
        self.groupedVideoSourceCount = groupedVideoSourceCount
        self.groups = groups
    }

    public init(_ result: GroupingResult) {
        switch result {
        case .preservedExisting(let cameraCount):
            self.init(
                mode: .preserveExisting,
                cameraCountBefore: cameraCount,
                cameraCountAfter: cameraCount,
                groupedVideoSourceCount: 0,
                groups: []
            )
        case let .videoSourceGroups(cameraCountBefore, cameraCountAfter, groups):
            self.init(
                mode: .videoSourceGroups,
                cameraCountBefore: cameraCountBefore,
                cameraCountAfter: cameraCountAfter,
                groupedVideoSourceCount: groups.count,
                groups: groups
            )
        case let .allSelectedImagesShared(cameraCountBefore, cameraCountAfter, canonicalCameraID, memberCount):
            self.init(
                mode: .allSelectedImagesShared,
                cameraCountBefore: cameraCountBefore,
                cameraCountAfter: cameraCountAfter,
                groupedVideoSourceCount: 0,
                groups: [ColmapCameraGroupReceipt(
                    sourceGroupID: Self.allSelectedImagesGroupID,
                    memberCount: memberCount,
                    canonicalCameraID: canonicalCameraID
                )]
            )
        }
    }

    public func validatedGrouping(selectedImageCount: Int) -> GroupingResult? {
        guard selectedImageCount >= 2,
              cameraCountBefore > 0,
              cameraCountAfter > 0,
              cameraCountAfter <= cameraCountBefore,
              groupedVideoSourceCount >= 0,
              groups.allSatisfy({ !$0.sourceGroupID.isEmpty && $0.memberCount > 0 && $0.canonicalCameraID > 0 }),
              Set(groups.map(\.sourceGroupID)).count == groups.count,
              Set(groups.map(\.canonicalCameraID)).count == groups.count else {
            return nil
        }
        switch mode {
        case .preserveExisting:
            guard cameraCountBefore == cameraCountAfter,
                  groupedVideoSourceCount == 0,
                  groups.isEmpty else {
                return nil
            }
            return .preservedExisting(cameraCount: cameraCountAfter)
        case .videoSourceGroups:
            guard groupedVideoSourceCount > 0,
                  groups.count == groupedVideoSourceCount,
                  groups.reduce(0, { $0 + $1.memberCount }) <= selectedImageCount,
                  cameraCountAfter >= groups.count else {
                return nil
            }
            return .videoSourceGroups(
                cameraCountBefore: cameraCountBefore,
                cameraCountAfter: cameraCountAfter,
                groups: groups
            )
        case .allSelectedImagesShared:
            guard groups.count == 1,
                  groups[0].sourceGroupID == Self.allSelectedImagesGroupID,
                  groups[0].memberCount == selectedImageCount else {
                return nil
            }
            return .allSelectedImagesShared(
                cameraCountBefore: cameraCountBefore,
                cameraCountAfter: cameraCountAfter,
                canonicalCameraID: groups[0].canonicalCameraID,
                memberCount: groups[0].memberCount
            )
        }
    }

    func isValid(selectedImageCount: Int) -> Bool {
        validatedGrouping(selectedImageCount: selectedImageCount) != nil
    }
}

enum ColmapCameraGroupingStoreError: LocalizedError, Equatable {
    case emptySelectedImageSet
    case invalidImageName(String)
    case duplicateSelectedImageName(String)
    case invalidSourceGroupID(String)
    case sourceGroupMediaCollision(String)
    case noVideoSourceGroups
    case unsafeDatabaseFile
    case databaseOpenFailed(code: Int32, message: String)
    case databaseOperationFailed(operation: String, code: Int32, message: String)
    case unsafeSchema(table: String)
    case invalidDatabaseImageName
    case duplicateDatabaseImageName(String)
    case databaseImageSetMismatch(expected: [String], actual: [String])
    case invalidCameraReference(imageName: String, cameraID: Int64)
    case invalidCameraRecord(cameraID: Int64)
    case invalidCameraRelation(imageName: String)
    case invalidRigRecord(rigID: Int64)
    case receiptMismatch
    case cameraSharedAcrossSourceGroups(cameraID: Int64)
    case incompatibleCameras(sourceGroupID: String, canonicalCameraID: Int64, incompatibleCameraID: Int64)

    var errorDescription: String? {
        switch self {
        case .emptySelectedImageSet: "The selected-frame camera evidence is empty."
        case .invalidImageName(let name): "The selected-frame camera evidence contains an invalid image name: \(name)."
        case .duplicateSelectedImageName(let name): "The selected-frame camera evidence maps \(name) more than once."
        case .invalidSourceGroupID(let groupID): "The selected-frame camera evidence contains an invalid source group: \(groupID)."
        case .sourceGroupMediaCollision(let groupID): "Source group \(groupID) contains both video frames and photos."
        case .noVideoSourceGroups: "The selected-frame camera evidence contains no video source groups."
        case .unsafeDatabaseFile: "The COLMAP database must be a stable, ordinary file."
        case let .databaseOpenFailed(code, message): "Could not open the COLMAP database (SQLite \(code)): \(message)"
        case let .databaseOperationFailed(operation, code, message): "Could not \(operation) in the COLMAP database (SQLite \(code)): \(message)"
        case .unsafeSchema(let table): "The COLMAP database has an invalid or unsafe \(table) table."
        case .invalidDatabaseImageName: "The COLMAP database contains an invalid image name."
        case .duplicateDatabaseImageName(let name): "The COLMAP database contains \(name) more than once."
        case let .databaseImageSetMismatch(expected, actual): "The COLMAP database image set does not match the selected-frame evidence (expected \(expected), found \(actual))."
        case let .invalidCameraReference(imageName, cameraID): "COLMAP image \(imageName) refers to missing camera \(cameraID)."
        case .invalidCameraRecord(let cameraID): "The COLMAP database contains an invalid camera record: \(cameraID)."
        case .invalidCameraRelation(let imageName): "COLMAP image \(imageName) has an inconsistent camera, frame, or pose-prior assignment."
        case .invalidRigRecord(let rigID): "The COLMAP database contains an unsupported or inconsistent camera rig: \(rigID)."
        case .receiptMismatch: "The COLMAP camera grouping receipt does not match the selected frames or database."
        case .cameraSharedAcrossSourceGroups(let cameraID): "COLMAP camera \(cameraID) is already shared across source groups."
        case let .incompatibleCameras(groupID, canonicalID, incompatibleID): "Source group \(groupID) contains incompatible cameras \(canonicalID) and \(incompatibleID)."
        }
    }
}

enum ColmapCameraGroupingStore {
    private static let maximumNameBytes = 4_096
    private static let cameraModelParameterCounts: [Int64: (total: Int, focal: Int)] = [
        0: (3, 1), 1: (4, 2), 2: (4, 1), 3: (5, 1), 4: (8, 2), 5: (8, 2),
        6: (12, 2), 7: (5, 2), 8: (4, 1), 9: (5, 1), 10: (12, 2), 11: (16, 2),
        12: (4, 1), 13: (5, 2), 14: (3, 1), 15: (4, 2), 16: (6, 2), 17: (2, 0),
    ]

    static func applyImportedCalibration(
        databaseURL: URL,
        expected: ImportedPoseCameraExpectations,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws {
        try withTransaction(databaseURL: databaseURL, immediate: true, operation: "imported calibration") { database in
            let rows = try importedCalibrationRows(in: database, expected: expected, checkCancellation: checkCancellation)
            let statement = try prepare(
                "UPDATE cameras SET model = ?, width = ?, height = ?, params = ?, prior_focal_length = 1 WHERE camera_id = ?;",
                operation: "apply imported camera calibration",
                in: database
            )
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (image, camera) in rows {
                try checkCancellation()
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                let boundParams = camera.parameterData.withUnsafeBytes {
                    sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32($0.count), transient)
                }
                guard sqlite3_bind_int64(statement, 1, camera.modelID) == SQLITE_OK,
                      sqlite3_bind_int64(statement, 2, Int64(camera.calibration.width)) == SQLITE_OK,
                      sqlite3_bind_int64(statement, 3, Int64(camera.calibration.height)) == SQLITE_OK,
                      boundParams == SQLITE_OK,
                      sqlite3_bind_int64(statement, 5, image.cameraID) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE,
                      sqlite3_changes(database) == 1 else {
                    throw operationFailure("apply imported camera calibration", database: database)
                }
            }
            try verifyImportedCalibration(in: database, expected: expected, checkCancellation: checkCancellation)
        }
    }

    static func verifyImportedCalibration(
        in database: OpaquePointer,
        expected: ImportedPoseCameraExpectations,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws {
        let rows = try importedCalibrationRows(in: database, expected: expected, checkCancellation: checkCancellation)
        let cameras = try readCameras(database, checkCancellation: checkCancellation)
        for (image, camera) in rows {
            let signature = CameraSignature(
                model: camera.modelID,
                width: Int64(camera.calibration.width),
                height: Int64(camera.calibration.height),
                parameters: camera.parameterData,
                hasPriorFocalLength: true
            )
            guard cameras[image.cameraID]?.signature == signature else {
                throw ColmapCameraGroupingStoreError.invalidCameraRecord(cameraID: image.cameraID)
            }
        }
    }

    private static func importedCalibrationRows(
        in database: OpaquePointer,
        expected: ImportedPoseCameraExpectations,
        checkCancellation: () throws -> Void
    ) throws -> [(DatabaseImage, ImportedPoseCameraExpectations.Camera)] {
        try validateSchema(database, checkCancellation: checkCancellation)
        let images = try readImages(database, checkCancellation: checkCancellation)
        let cameras = try readCameras(database, checkCancellation: checkCancellation)
        guard Set(images.map(\.name)) == Set(expected.camerasByImageName.keys),
              images.count == expected.camerasByImageName.count,
              cameras.count == images.count,
              Set(images.map(\.cameraID)).count == images.count,
              Set(images.map(\.rigID)).count == images.count else {
            throw ColmapCameraGroupingStoreError.receiptMismatch
        }
        return try images.map { image in
            try checkCancellation()
            guard let camera = expected.camerasByImageName[image.name],
                  let existing = cameras[image.cameraID],
                  existing.signature.width == Int64(camera.calibration.width),
                  existing.signature.height == Int64(camera.calibration.height) else {
                throw ColmapCameraGroupingStoreError.invalidCameraRecord(cameraID: image.cameraID)
            }
            return (image, camera)
        }
    }

    static func normalize(
        databaseURL: URL,
        selectedImages: [ColmapSelectedImageCameraEvidence],
        mode: ColmapCameraGroupingMode,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ColmapCameraGroupingReceipt {
        let evidence = try validatedEvidence(selectedImages, checkCancellation: checkCancellation)
        return try withTransaction(databaseURL: databaseURL, immediate: true, operation: "camera grouping") { database in
            try checkCancellation()
            try validateSchema(database, checkCancellation: checkCancellation)
            let images = try readImages(database, checkCancellation: checkCancellation)
            let expectedNames = evidence.map(\.imageName).sorted()
            let actualNames = images.map(\.name).sorted()
            guard expectedNames == actualNames else {
                throw ColmapCameraGroupingStoreError.databaseImageSetMismatch(expected: expectedNames, actual: actualNames)
            }
            let cameras = try readCameras(database, checkCancellation: checkCancellation)
            for image in images where cameras[image.cameraID] == nil {
                throw ColmapCameraGroupingStoreError.invalidCameraReference(imageName: image.name, cameraID: image.cameraID)
            }
            let cameraCountBefore = cameras.count
            let imagesByName = Dictionary(uniqueKeysWithValues: images.map { ($0.name, $0) })
            let groups = try targetGroups(for: evidence, mode: mode)
            let references = Dictionary(grouping: images, by: \.cameraID)

            let updateStatements = try CameraUpdateStatements(in: database)
            defer { updateStatements.finalize() }

            var receipts: [ColmapCameraGroupReceipt] = []
            var obsoleteCameraIDs = Set<Int64>()
            var obsoleteRigIDs = Set<Int64>()
            for group in groups {
                try checkCancellation()
                let members = group.imageNames.compactMap { imagesByName[$0] }
                let memberNames = Set(group.imageNames)
                let cameraIDs = Set(members.map(\.cameraID))
                guard let canonicalCameraID = cameraIDs.min(),
                      let canonicalCamera = cameras[canonicalCameraID],
                      let canonicalMember = members.first(where: { $0.cameraID == canonicalCameraID }) else {
                    throw ColmapCameraGroupingStoreError.invalidCameraReference(
                        imageName: group.imageNames[0],
                        cameraID: members.first?.cameraID ?? 0
                    )
                }
                for cameraID in cameraIDs.sorted() {
                    guard let camera = cameras[cameraID] else {
                        let imageName = members.first(where: { $0.cameraID == cameraID })?.name ?? group.imageNames[0]
                        throw ColmapCameraGroupingStoreError.invalidCameraReference(imageName: imageName, cameraID: cameraID)
                    }
                    if mode == .videoSourceGroups,
                       !(references[cameraID] ?? []).allSatisfy({ memberNames.contains($0.name) }) {
                        throw ColmapCameraGroupingStoreError.cameraSharedAcrossSourceGroups(cameraID: cameraID)
                    }
                    guard camera.signature == canonicalCamera.signature else {
                        throw ColmapCameraGroupingStoreError.incompatibleCameras(
                            sourceGroupID: group.sourceGroupID,
                            canonicalCameraID: canonicalCameraID,
                            incompatibleCameraID: cameraID
                        )
                    }
                }

                for member in members where member.cameraID != canonicalCameraID || member.rigID != canonicalMember.rigID {
                    try checkCancellation()
                    try updateCamera(canonicalCameraID, canonicalRigID: canonicalMember.rigID, for: member, using: updateStatements, in: database)
                    if member.cameraID != canonicalCameraID { obsoleteCameraIDs.insert(member.cameraID) }
                    if member.rigID != canonicalMember.rigID { obsoleteRigIDs.insert(member.rigID) }
                }
                receipts.append(ColmapCameraGroupReceipt(
                    sourceGroupID: group.sourceGroupID,
                    memberCount: members.count,
                    canonicalCameraID: canonicalCameraID
                ))
            }

            try deleteUnreferencedRigs(obsoleteRigIDs, in: database, checkCancellation: checkCancellation)
            try deleteUnreferencedCameras(obsoleteCameraIDs, in: database, checkCancellation: checkCancellation)
            try checkCancellation()
            let normalizedImages = try readImages(database, checkCancellation: checkCancellation)
            try verifyTargets(groups, receipts: receipts, images: normalizedImages)
            let cameraCountAfter = try cameraCount(database)
            try checkCancellation()
            let receipt: ColmapCameraGroupingReceipt
            switch mode {
            case .preserveExisting:
                guard cameraCountBefore == cameraCountAfter,
                      receipts.isEmpty else {
                    throw ColmapCameraGroupingStoreError.receiptMismatch
                }
                receipt = ColmapCameraGroupingReceipt(
                    .preservedExisting(cameraCount: cameraCountAfter)
                )
            case .videoSourceGroups:
                let groupedVideoSourceCount = Set(evidence.lazy.filter(\.isVideo).map(\.sourceGroupID)).count
                guard !receipts.isEmpty, receipts.count == groupedVideoSourceCount else {
                    throw ColmapCameraGroupingStoreError.receiptMismatch
                }
                receipt = ColmapCameraGroupingReceipt(
                    .videoSourceGroups(
                        cameraCountBefore: cameraCountBefore,
                        cameraCountAfter: cameraCountAfter,
                        groups: receipts
                    )
                )
            case .allSelectedImagesShared:
                guard receipts.count == 1, let shared = receipts.first else {
                    throw ColmapCameraGroupingStoreError.receiptMismatch
                }
                receipt = ColmapCameraGroupingReceipt(
                    .allSelectedImagesShared(
                        cameraCountBefore: cameraCountBefore,
                        cameraCountAfter: cameraCountAfter,
                        canonicalCameraID: shared.canonicalCameraID,
                        memberCount: shared.memberCount
                    )
                )
            }
            return receipt
        }
    }

    static func verify(
        databaseURL: URL,
        selectedImages: [ColmapSelectedImageCameraEvidence],
        expectedMode: ColmapCameraGroupingMode,
        expectedReceipt: ColmapCameraGroupingReceipt,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ColmapCameraGroupingReceipt {
        let evidence = try validatedEvidence(selectedImages, checkCancellation: checkCancellation)
        guard expectedReceipt.mode == expectedMode, expectedReceipt.isValid(selectedImageCount: evidence.count) else {
            throw ColmapCameraGroupingStoreError.receiptMismatch
        }
        return try withTransaction(databaseURL: databaseURL, immediate: false, operation: "camera grouping verification") { database in
            try checkCancellation()
            let result = try verify(
                in: database,
                evidence: evidence,
                expectedMode: expectedMode,
                expectedReceipt: expectedReceipt,
                checkCancellation: checkCancellation
            )
            try checkCancellation()
            return result
        }
    }

    static func verify(
        in database: OpaquePointer,
        selectedImages: [ColmapSelectedImageCameraEvidence],
        expectedMode: ColmapCameraGroupingMode,
        expectedReceipt: ColmapCameraGroupingReceipt,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ColmapCameraGroupingReceipt {
        let evidence = try validatedEvidence(selectedImages, checkCancellation: checkCancellation)
        guard expectedReceipt.mode == expectedMode, expectedReceipt.isValid(selectedImageCount: evidence.count) else {
            throw ColmapCameraGroupingStoreError.receiptMismatch
        }
        return try verify(
            in: database,
            evidence: evidence,
            expectedMode: expectedMode,
            expectedReceipt: expectedReceipt,
            checkCancellation: checkCancellation
        )
    }

    private static func verify(
        in database: OpaquePointer,
        evidence: [ValidatedEvidence],
        expectedMode: ColmapCameraGroupingMode,
        expectedReceipt: ColmapCameraGroupingReceipt,
        checkCancellation: () throws -> Void
    ) throws -> ColmapCameraGroupingReceipt {
        try validateSchema(database, checkCancellation: checkCancellation)
        let images = try readImages(database, checkCancellation: checkCancellation)
        let cameras = try readCameras(database, checkCancellation: checkCancellation)
        let targets = try targetGroups(for: evidence, mode: expectedMode)
        guard images.map(\.name).sorted() == evidence.map(\.imageName).sorted(),
              cameras.count == expectedReceipt.cameraCountAfter,
              targets.count == expectedReceipt.groups.count,
              expectedReceipt.groupedVideoSourceCount == Set(evidence.lazy.filter(\.isVideo).map(\.sourceGroupID)).count else {
            throw ColmapCameraGroupingStoreError.receiptMismatch
        }
        let references = Dictionary(grouping: images, by: \.cameraID)
        for (target, receipt) in zip(targets, expectedReceipt.groups) {
            try checkCancellation()
            guard cameras[receipt.canonicalCameraID] != nil else {
                throw ColmapCameraGroupingStoreError.receiptMismatch
            }
            if expectedMode == .videoSourceGroups {
                let memberNames = Set(target.imageNames)
                guard (references[receipt.canonicalCameraID] ?? []).allSatisfy({ memberNames.contains($0.name) }) else {
                    throw ColmapCameraGroupingStoreError.receiptMismatch
                }
            }
        }
        try verifyTargets(targets, receipts: expectedReceipt.groups, images: images)
        return expectedReceipt
    }

    private struct ValidatedEvidence { let imageName, sourceGroupID: String; let isVideo: Bool }
    private struct DatabaseImage { let imageID: Int64; let name: String; let cameraID, frameID, rigID: Int64 }
    private struct CameraSignature: Equatable {
        let model, width, height: Int64
        let parameters: Data
        let hasPriorFocalLength: Bool
    }
    private struct DatabaseCamera { let signature: CameraSignature }
    private struct TargetGroup { let sourceGroupID: String; let imageNames: [String] }
    private struct SchemaColumn { let type: String; let primaryKeyOrder: Int64 }

    private static func validatedEvidence(
        _ selectedImages: [ColmapSelectedImageCameraEvidence],
        checkCancellation: () throws -> Void
    ) throws -> [ValidatedEvidence] {
        guard !selectedImages.isEmpty else { throw ColmapCameraGroupingStoreError.emptySelectedImageSet }
        var names = Set<String>()
        var mediaByGroup: [String: Bool] = [:]
        var result: [ValidatedEvidence] = []
        result.reserveCapacity(selectedImages.count)
        for image in selectedImages {
            try checkCancellation()
            guard !image.imageName.isEmpty, image.imageName.utf8.count <= maximumNameBytes, !image.imageName.contains("\0") else {
                throw ColmapCameraGroupingStoreError.invalidImageName(image.imageName)
            }
            guard names.insert(image.imageName).inserted else {
                throw ColmapCameraGroupingStoreError.duplicateSelectedImageName(image.imageName)
            }
            guard !image.sourceGroupID.isEmpty, image.sourceGroupID.utf8.count <= maximumNameBytes, !image.sourceGroupID.contains("\0") else {
                throw ColmapCameraGroupingStoreError.invalidSourceGroupID(image.sourceGroupID)
            }
            if let isVideo = mediaByGroup[image.sourceGroupID], isVideo != image.isVideo {
                throw ColmapCameraGroupingStoreError.sourceGroupMediaCollision(image.sourceGroupID)
            }
            mediaByGroup[image.sourceGroupID] = image.isVideo
            result.append(ValidatedEvidence(imageName: image.imageName, sourceGroupID: image.sourceGroupID, isVideo: image.isVideo))
        }
        return result
    }

    private static func targetGroups(for evidence: [ValidatedEvidence], mode: ColmapCameraGroupingMode) throws -> [TargetGroup] {
        switch mode {
        case .preserveExisting:
            return []
        case .videoSourceGroups:
            let videos = evidence.filter(\.isVideo)
            guard !videos.isEmpty else { throw ColmapCameraGroupingStoreError.noVideoSourceGroups }
            return Dictionary(grouping: videos, by: \.sourceGroupID)
                .map { TargetGroup(sourceGroupID: $0.key, imageNames: $0.value.map(\.imageName).sorted()) }
                .sorted { $0.sourceGroupID < $1.sourceGroupID }
        case .allSelectedImagesShared:
            return [TargetGroup(sourceGroupID: "all-selected-images", imageNames: evidence.map(\.imageName).sorted())]
        }
    }

    private static func withTransaction<T>(
        databaseURL: URL,
        immediate: Bool,
        operation: String,
        body: (OpaquePointer) throws -> T
    ) throws -> T {
        let handle = try openDatabase(at: databaseURL)
        let database: OpaquePointer
        do {
            database = try handle.requireDatabase()
        } catch {
            throw mapped(error)
        }
        sqlite3_extended_result_codes(database, 1)
        let timeoutResult = sqlite3_busy_timeout(database, 5_000)
        guard timeoutResult == SQLITE_OK else {
            throw operationFailure("set the \(operation) timeout", database: database, code: timeoutResult)
        }
        let result = try handle.withTransaction(
            mode: immediate ? .immediate : .standard,
            operation: operation,
            makeOperationError: { operation, code, message in
                ColmapCameraGroupingStoreError.databaseOperationFailed(
                    operation: operation,
                    code: code,
                    message: message
                )
            }
        ) { database in
            try verifyUnchanged(handle)
            let result = try body(database)
            try verifyUnchanged(handle)
            return result
        }
        try verifyUnchanged(handle)
        return result
    }

    private static func openDatabase(at databaseURL: URL) throws -> ColmapSQLiteDatabaseHandle {
        do {
            return try ColmapSQLiteDatabaseHandle.open(at: databaseURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX)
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

    private static func mapped(_ error: Error) -> ColmapCameraGroupingStoreError {
        switch error as? ColmapSQLiteDatabaseHandleError {
        case .unsafeDatabaseFile, .handleClosed: .unsafeDatabaseFile
        case let .openFailed(code, message): .databaseOpenFailed(code: code, message: message)
        case let .verificationFailed(code, message): .databaseOpenFailed(code: code, message: "File identity verification failed: \(message)")
        case nil: .databaseOpenFailed(code: SQLITE_ERROR, message: error.localizedDescription)
        }
    }

    private static func readImages(_ database: OpaquePointer, checkCancellation: () throws -> Void) throws -> [DatabaseImage] {
        let sql = """
            SELECT i.image_id, i.name, i.camera_id, fd.frame_id, fd.sensor_id, \
            f.rig_id, r.ref_sensor_id, r.ref_sensor_type, \
            (SELECT COUNT(*) FROM frame_data x WHERE x.data_id = i.image_id AND x.sensor_type = 0), \
            (SELECT COUNT(*) FROM frame_data x WHERE x.frame_id = fd.frame_id), \
            (SELECT COUNT(*) FROM rig_sensors x WHERE x.rig_id = f.rig_id), \
            (SELECT COUNT(*) FROM rig_sensors x WHERE x.rig_id = f.rig_id AND x.sensor_id = fd.sensor_id AND x.sensor_type = 0), \
            (SELECT COUNT(*) FROM pose_priors x WHERE x.corr_data_id = i.image_id), \
            (SELECT COUNT(*) FROM pose_priors x WHERE x.corr_data_id = i.image_id AND x.corr_sensor_id = i.camera_id AND x.corr_sensor_type = 0) \
            FROM images i LEFT JOIN frame_data fd ON fd.data_id = i.image_id AND fd.sensor_type = 0 \
            LEFT JOIN frames f ON f.frame_id = fd.frame_id \
            LEFT JOIN rigs r ON r.rig_id = f.rig_id ORDER BY i.image_id;
            """
        let statement = try prepare(sql, operation: "read image camera assignments", in: database)
        defer { sqlite3_finalize(statement) }
        var images: [DatabaseImage] = []
        var names = Set<String>()
        while true {
            try checkCancellation()
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 1) == SQLITE_TEXT,
                  sqlite3_column_type(statement, 2) == SQLITE_INTEGER,
                  (3...13).allSatisfy({ sqlite3_column_type(statement, Int32($0)) == SQLITE_INTEGER }),
                  let nameBytes = sqlite3_column_text(statement, 1) else {
                throw operationFailure("read image camera assignments", database: database, code: result)
            }
            let byteCount = Int(sqlite3_column_bytes(statement, 1))
            let bytes = UnsafeBufferPointer(start: nameBytes, count: byteCount)
            guard byteCount > 0, byteCount <= maximumNameBytes, !bytes.contains(0),
                  let name = String(bytes: bytes, encoding: .utf8) else {
                throw ColmapCameraGroupingStoreError.invalidDatabaseImageName
            }
            guard names.insert(name).inserted else {
                throw ColmapCameraGroupingStoreError.duplicateDatabaseImageName(name)
            }
            let (imageID, cameraID, frameID) = (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 2), sqlite3_column_int64(statement, 3))
            let (frameSensorID, rigID, refSensorID) = (sqlite3_column_int64(statement, 4), sqlite3_column_int64(statement, 5), sqlite3_column_int64(statement, 6))
            let refSensorType = sqlite3_column_int64(statement, 7)
            let (camFDCount, fdCount) = (sqlite3_column_int64(statement, 8), sqlite3_column_int64(statement, 9))
            let (rigSensorCount, matchingRigSensorCount) = (sqlite3_column_int64(statement, 10), sqlite3_column_int64(statement, 11))
            let (posePriorCount, matchingPosePriorCount) = (sqlite3_column_int64(statement, 12), sqlite3_column_int64(statement, 13))
            guard imageID > 0, cameraID > 0, frameID > 0, rigID > 0,
                  cameraID == frameSensorID, cameraID == refSensorID, refSensorType == 0,
                  camFDCount == 1, fdCount == 1, rigSensorCount == 0, matchingRigSensorCount == 0,
                  posePriorCount == 0 || posePriorCount == 1, matchingPosePriorCount == posePriorCount else {
                throw ColmapCameraGroupingStoreError.invalidCameraRelation(imageName: name)
            }
            images.append(DatabaseImage(imageID: imageID, name: name, cameraID: cameraID, frameID: frameID, rigID: rigID))
        }
        return images
    }

    private static func validateSchema(_ database: OpaquePointer, checkCancellation: () throws -> Void) throws {
        let required: [(table: String, columns: [String: (type: String, primaryKey: Bool)])] = [
            ("cameras", ["camera_id": ("INTEGER", true), "model": ("INTEGER", false), "width": ("INTEGER", false), "height": ("INTEGER", false), "params": ("BLOB", false), "prior_focal_length": ("INTEGER", false)]),
            ("images", ["image_id": ("INTEGER", true), "name": ("TEXT", false), "camera_id": ("INTEGER", false)]),
            ("rigs", ["rig_id": ("INTEGER", true), "ref_sensor_id": ("INTEGER", false), "ref_sensor_type": ("INTEGER", false)]),
            ("rig_sensors", ["rig_id": ("INTEGER", false), "sensor_id": ("INTEGER", false), "sensor_type": ("INTEGER", false), "sensor_from_rig": ("BLOB", false)]),
            ("frames", ["frame_id": ("INTEGER", true), "rig_id": ("INTEGER", false)]),
            ("frame_data", ["frame_id": ("INTEGER", false), "data_id": ("INTEGER", false), "sensor_id": ("INTEGER", false), "sensor_type": ("INTEGER", false)]),
            ("pose_priors", ["pose_prior_id": ("INTEGER", true), "corr_data_id": ("INTEGER", false), "corr_sensor_id": ("INTEGER", false), "corr_sensor_type": ("INTEGER", false), "position": ("BLOB", false), "position_covariance": ("BLOB", false), "gravity": ("BLOB", false), "coordinate_system": ("INTEGER", false)]),
        ]
        for table in required {
            try checkCancellation()
            let columns = try schemaColumns(table: table.table, in: database)
            guard table.columns.allSatisfy({ name, expected in
                guard let actual = columns[name], actual.type == expected.type else { return false }
                return !expected.primaryKey || actual.primaryKeyOrder == 1
            }) else {
                throw ColmapCameraGroupingStoreError.unsafeSchema(table: table.table)
            }
        }
        let uniqueIndices: [(table: String, columns: [String])] = [
            ("rigs", ["ref_sensor_id", "ref_sensor_type"]),
            ("rig_sensors", ["sensor_id", "sensor_type"]),
            ("frame_data", ["data_id", "sensor_type"]),
            ("images", ["name"]),
            ("pose_priors", ["corr_data_id", "corr_sensor_id", "corr_sensor_type"]),
        ]
        for contract in uniqueIndices {
            try checkCancellation()
            guard try hasUniqueIndex(table: contract.table, columns: contract.columns, in: database) else {
                throw ColmapCameraGroupingStoreError.unsafeSchema(table: contract.table)
            }
        }
    }

    private static func hasUniqueIndex(table: String, columns: [String], in database: OpaquePointer) throws -> Bool {
        let statement = try prepare(
            "SELECT name FROM pragma_index_list(?) WHERE \"unique\" = 1 AND partial = 0 ORDER BY name;",
            operation: "inspect the \(table) indices",
            in: database
        )
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard table.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
            throw operationFailure("inspect the \(table) indices", database: database)
        }
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                  let nameBytes = sqlite3_column_text(statement, 0) else {
                throw operationFailure("inspect the \(table) indices", database: database, code: result)
            }
            let name = String(cString: nameBytes)
            guard !name.isEmpty, name.utf8.count <= maximumNameBytes else {
                throw ColmapCameraGroupingStoreError.unsafeSchema(table: table)
            }
            if try indexColumns(name: name, table: table, in: database) == columns { return true }
        }
        return false
    }

    private static func indexColumns(name: String, table: String, in database: OpaquePointer) throws -> [String] {
        let statement = try prepare("SELECT name FROM pragma_index_info(?) ORDER BY seqno;", operation: "inspect an index on \(table)", in: database)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard name.withCString({ sqlite3_bind_text(statement, 1, $0, -1, transient) }) == SQLITE_OK else {
            throw operationFailure("inspect an index on \(table)", database: database)
        }
        var columns: [String] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                  let bytes = sqlite3_column_text(statement, 0) else {
                throw operationFailure("inspect an index on \(table)", database: database, code: result)
            }
            columns.append(String(cString: bytes))
        }
        return columns
    }

    private static func schemaColumns(table: String, in database: OpaquePointer) throws -> [String: SchemaColumn] {
        let statement = try prepare("PRAGMA table_info(\(table));", operation: "inspect the \(table) schema", in: database)
        defer { sqlite3_finalize(statement) }
        var columns: [String: SchemaColumn] = [:]
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  sqlite3_column_type(statement, 1) == SQLITE_TEXT,
                  sqlite3_column_type(statement, 2) == SQLITE_TEXT,
                  let nameBytes = sqlite3_column_text(statement, 1),
                  let typeBytes = sqlite3_column_text(statement, 2) else {
                throw ColmapCameraGroupingStoreError.unsafeSchema(table: table)
            }
            let column = SchemaColumn(type: String(cString: typeBytes).uppercased(), primaryKeyOrder: sqlite3_column_int64(statement, 5))
            guard columns.updateValue(column, forKey: String(cString: nameBytes)) == nil else {
                throw ColmapCameraGroupingStoreError.unsafeSchema(table: table)
            }
        }
        return columns
    }

    private static func readCameras(_ database: OpaquePointer, checkCancellation: () throws -> Void) throws -> [Int64: DatabaseCamera] {
        let statement = try prepare(
            "SELECT camera_id, model, width, height, params, prior_focal_length FROM cameras ORDER BY camera_id;",
            operation: "read camera records",
            in: database
        )
        defer { sqlite3_finalize(statement) }
        var cameras: [Int64: DatabaseCamera] = [:]
        while true {
            try checkCancellation()
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  (0...3).allSatisfy({ sqlite3_column_type(statement, Int32($0)) == SQLITE_INTEGER }),
                  sqlite3_column_type(statement, 4) == SQLITE_BLOB,
                  sqlite3_column_type(statement, 5) == SQLITE_INTEGER else {
                throw operationFailure("read camera records", database: database, code: result)
            }
            let cameraID = sqlite3_column_int64(statement, 0)
            let model = sqlite3_column_int64(statement, 1)
            let width = sqlite3_column_int64(statement, 2)
            let height = sqlite3_column_int64(statement, 3)
            let byteCount = Int(sqlite3_column_bytes(statement, 4))
            let priorFocalLength = sqlite3_column_int64(statement, 5)
            guard cameraID > 0,
                  let modelContract = cameraModelParameterCounts[model],
                  width > 0, height > 0,
                  byteCount == modelContract.total * MemoryLayout<UInt64>.size,
                  priorFocalLength == 0 || priorFocalLength == 1,
                  let bytes = sqlite3_column_blob(statement, 4) else {
                throw ColmapCameraGroupingStoreError.invalidCameraRecord(cameraID: cameraID)
            }
            let parameters = Data(bytes: bytes, count: byteCount)
            let values = parameters.withUnsafeBytes { rawBuffer in
                (0..<modelContract.total).map {
                    Double(bitPattern: UInt64(littleEndian: rawBuffer.loadUnaligned(fromByteOffset: $0 * MemoryLayout<UInt64>.size, as: UInt64.self)))
                }
            }
            guard values.allSatisfy(\.isFinite), values.prefix(modelContract.focal).allSatisfy({ $0 > 0 }) else {
                throw ColmapCameraGroupingStoreError.invalidCameraRecord(cameraID: cameraID)
            }
            let signature = CameraSignature(
                model: model,
                width: width,
                height: height,
                parameters: parameters,
                hasPriorFocalLength: priorFocalLength == 1
            )
            guard cameras.updateValue(DatabaseCamera(signature: signature), forKey: cameraID) == nil else {
                throw ColmapCameraGroupingStoreError.invalidCameraRecord(cameraID: cameraID)
            }
        }
        return cameras
    }

    private final class CameraUpdateStatements {
        let imageCamera: OpaquePointer
        let frameDataCamera: OpaquePointer
        let frameRig: OpaquePointer
        let posePriorCamera: OpaquePointer

        init(in database: OpaquePointer) throws {
            let imageCamera = try ColmapCameraGroupingStore.prepare("UPDATE images SET camera_id = ? WHERE image_id = ?;", operation: "update image camera assignment", in: database)
            do {
                let frameDataCamera = try ColmapCameraGroupingStore.prepare("UPDATE frame_data SET sensor_id = ? WHERE frame_id = ? AND data_id = ? AND sensor_type = 0;", operation: "update frame camera assignment", in: database)
                do {
                    let frameRig = try ColmapCameraGroupingStore.prepare("UPDATE frames SET rig_id = ? WHERE frame_id = ?;", operation: "update frame rig assignment", in: database)
                    do {
                        let posePriorCamera = try ColmapCameraGroupingStore.prepare("UPDATE pose_priors SET corr_sensor_id = ? WHERE corr_data_id = ? AND corr_sensor_type = 0;", operation: "update pose-prior camera assignment", in: database)
                        self.imageCamera = imageCamera
                        self.frameDataCamera = frameDataCamera
                        self.frameRig = frameRig
                        self.posePriorCamera = posePriorCamera
                    } catch {
                        sqlite3_finalize(frameRig)
                        throw error
                    }
                } catch {
                    sqlite3_finalize(frameDataCamera)
                    throw error
                }
            } catch {
                sqlite3_finalize(imageCamera)
                throw error
            }
        }

        func finalize() {
            sqlite3_finalize(imageCamera)
            sqlite3_finalize(frameDataCamera)
            sqlite3_finalize(frameRig)
            sqlite3_finalize(posePriorCamera)
        }
    }

    private static func updateCamera(
        _ cameraID: Int64,
        canonicalRigID: Int64,
        for image: DatabaseImage,
        using statements: CameraUpdateStatements,
        in database: OpaquePointer
    ) throws {
        try runPreparedUpdate(statements.imageCamera, bindings: [cameraID, image.imageID], expectedChanges: 1...1, operation: "update image camera assignment", in: database)
        try runPreparedUpdate(statements.frameDataCamera, bindings: [cameraID, image.frameID, image.imageID], expectedChanges: 1...1, operation: "update frame camera assignment", in: database)
        try runPreparedUpdate(statements.frameRig, bindings: [canonicalRigID, image.frameID], expectedChanges: 1...1, operation: "update frame rig assignment", in: database)
        try runPreparedUpdate(statements.posePriorCamera, bindings: [cameraID, image.imageID], expectedChanges: 0...1, operation: "update pose-prior camera assignment", in: database)
    }

    private static func deleteUnreferencedRigs(
        _ rigIDs: Set<Int64>,
        in database: OpaquePointer,
        checkCancellation: () throws -> Void
    ) throws {
        guard !rigIDs.isEmpty else { return }
        let referencedByFrames = try readIDSet("SELECT DISTINCT rig_id FROM frames WHERE rig_id IS NOT NULL;", operation: "inspect rig references", in: database, checkCancellation: checkCancellation)
        let referencedBySensors = try readIDSet("SELECT DISTINCT rig_id FROM rig_sensors WHERE rig_id IS NOT NULL;", operation: "inspect rig sensor references", in: database, checkCancellation: checkCancellation)
        let statement = try prepare("DELETE FROM rigs WHERE rig_id = ?;", operation: "delete an unreferenced rig", in: database)
        defer { sqlite3_finalize(statement) }
        for rigID in rigIDs.sorted() {
            try checkCancellation()
            guard !referencedByFrames.contains(rigID), !referencedBySensors.contains(rigID) else {
                throw ColmapCameraGroupingStoreError.invalidRigRecord(rigID: rigID)
            }
            do {
                try runPreparedUpdate(statement, bindings: [rigID], expectedChanges: 1...1, operation: "delete an unreferenced rig", in: database)
            } catch {
                throw ColmapCameraGroupingStoreError.invalidRigRecord(rigID: rigID)
            }
        }
    }

    private static func deleteUnreferencedCameras(
        _ cameraIDs: Set<Int64>,
        in database: OpaquePointer,
        checkCancellation: () throws -> Void
    ) throws {
        guard !cameraIDs.isEmpty else { return }
        let sql = """
            SELECT camera_id FROM images WHERE camera_id IS NOT NULL \
            UNION SELECT sensor_id FROM rig_sensors WHERE sensor_type = 0 AND sensor_id IS NOT NULL \
            UNION SELECT sensor_id FROM frame_data WHERE sensor_type = 0 AND sensor_id IS NOT NULL \
            UNION SELECT corr_sensor_id FROM pose_priors WHERE corr_sensor_type = 0 AND corr_sensor_id IS NOT NULL \
            UNION SELECT ref_sensor_id FROM rigs WHERE ref_sensor_type = 0 AND ref_sensor_id IS NOT NULL;
            """
        let referenced = try readIDSet(sql, operation: "inspect camera references", in: database, checkCancellation: checkCancellation)
        let statement = try prepare("DELETE FROM cameras WHERE camera_id = ?;", operation: "delete an unreferenced camera", in: database)
        defer { sqlite3_finalize(statement) }
        for cameraID in cameraIDs.sorted() {
            try checkCancellation()
            guard !referenced.contains(cameraID) else {
                throw operationFailure("delete an unreferenced camera", database: database)
            }
            try runPreparedUpdate(statement, bindings: [cameraID], expectedChanges: 1...1, operation: "delete an unreferenced camera", in: database)
        }
    }

    private static func readIDSet(
        _ sql: String,
        operation: String,
        in database: OpaquePointer,
        checkCancellation: () throws -> Void
    ) throws -> Set<Int64> {
        let statement = try prepare(sql, operation: operation, in: database)
        defer { sqlite3_finalize(statement) }
        var ids = Set<Int64>()
        while true {
            try checkCancellation()
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_INTEGER else {
                throw operationFailure(operation, database: database, code: result)
            }
            ids.insert(sqlite3_column_int64(statement, 0))
        }
        return ids
    }

    private static func runPreparedUpdate(
        _ statement: OpaquePointer,
        bindings: [Int64],
        expectedChanges: ClosedRange<Int32>,
        operation: String,
        in database: OpaquePointer
    ) throws {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        for (index, value) in bindings.enumerated() {
            guard sqlite3_bind_int64(statement, Int32(index + 1), value) == SQLITE_OK else {
                throw operationFailure(operation, database: database)
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE, expectedChanges.contains(sqlite3_changes(database)) else {
            throw operationFailure(operation, database: database)
        }
    }

    private static func verifyTargets(_ targets: [TargetGroup], receipts: [ColmapCameraGroupReceipt], images: [DatabaseImage]) throws {
        guard targets.count == receipts.count else { throw ColmapCameraGroupingStoreError.receiptMismatch }
        let imagesByName = Dictionary(uniqueKeysWithValues: images.map { ($0.name, $0) })
        for (target, receipt) in zip(targets, receipts) {
            let members = target.imageNames.compactMap { imagesByName[$0] }
            guard target.sourceGroupID == receipt.sourceGroupID,
                  members.count == target.imageNames.count,
                  members.count == receipt.memberCount,
                  Set(members.map(\.cameraID)) == [receipt.canonicalCameraID],
                  Set(members.map(\.rigID)).count == 1 else {
                throw ColmapCameraGroupingStoreError.receiptMismatch
            }
        }
    }

    private static func cameraCount(_ database: OpaquePointer) throws -> Int {
        let statement = try prepare("SELECT COUNT(*) FROM cameras;", operation: "count camera records", in: database)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw operationFailure("count camera records", database: database)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private static func prepare(_ sql: String, operation: String, in database: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw operationFailure(operation, database: database, code: result)
        }
        return statement
    }

    private static func execute(_ sql: String, operation: String, in database: OpaquePointer) throws {
        var message: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &message)
        defer { sqlite3_free(message) }
        guard result == SQLITE_OK else {
            throw ColmapCameraGroupingStoreError.databaseOperationFailed(
                operation: operation,
                code: result,
                message: message.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            )
        }
    }

    private static func operationFailure(_ operation: String, database: OpaquePointer, code: Int32? = nil) -> ColmapCameraGroupingStoreError {
        .databaseOperationFailed(
            operation: operation,
            code: code ?? sqlite3_extended_errcode(database),
            message: String(cString: sqlite3_errmsg(database))
        )
    }
}
