import CryptoKit
import Darwin
import Foundation

package struct PublishedResultGeneration: Sendable, Equatable {
    package let projectID: UUID
    package let publicationID: UUID
    package let outputEvidence: ValidatedPlyArtifactEvidence

    fileprivate let receipt: PublishedSplatReceipt
    fileprivate let plyIdentity: PairFileIdentity
    fileprivate let receiptIdentity: PairFileIdentity
    fileprivate let receiptSHA256: String

    fileprivate init(
        receipt: PublishedSplatReceipt,
        outputEvidence: ValidatedPlyArtifactEvidence,
        plyIdentity: PairFileIdentity,
        receiptIdentity: PairFileIdentity,
        receiptSHA256: String
    ) {
        self.projectID = receipt.projectID
        self.publicationID = receipt.publicationID
        self.outputEvidence = outputEvidence
        self.receipt = receipt
        self.plyIdentity = plyIdentity
        self.receiptIdentity = receiptIdentity
        self.receiptSHA256 = receiptSHA256
    }
}

private struct PairFileIdentity: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64
    let byteCount: Int64
    let owner: uid_t
    let mode: mode_t
    let linkCount: UInt64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64

    init(_ st: stat) {
        device = UInt64(bitPattern: Int64(st.st_dev))
        inode = UInt64(st.st_ino)
        byteCount = st.st_size
        owner = st.st_uid
        mode = st.st_mode
        linkCount = UInt64(st.st_nlink)
        modifiedSeconds = Int64(st.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(st.st_mtimespec.tv_nsec)
    }
}

package struct ValidatedPublishedResult: Sendable, Equatable {
    package let receipt: PublishedSplatReceipt
    package let outputURL: URL
    package let outputEvidence: ValidatedPlyArtifactEvidence
    package let generation: PublishedResultGeneration?

    package init(
        receipt: PublishedSplatReceipt,
        outputURL: URL,
        outputEvidence: ValidatedPlyArtifactEvidence,
        generation: PublishedResultGeneration? = nil
    ) {
        self.receipt = receipt
        self.outputURL = outputURL
        self.outputEvidence = outputEvidence
        self.generation = generation
    }

    package static func == (lhs: ValidatedPublishedResult, rhs: ValidatedPublishedResult) -> Bool {
        lhs.receipt == rhs.receipt
            && lhs.outputURL == rhs.outputURL
            && lhs.outputEvidence == rhs.outputEvidence
    }
}

package enum PublishedResultUnavailability: Sendable, Equatable {
    case missingPair
    case incompletePair
    case unsafePair
    case invalidReceipt
    case invalidPly
    case evidenceMismatch
}

package enum PublishedResultConflict: Sendable, Equatable {
    case pendingTransaction
    case unsafeTransaction
}

package enum PublishedResultAvailability: Sendable, Equatable {
    case available(ValidatedPublishedResult)
    case unavailable(PublishedResultUnavailability)
    case conflict(PublishedResultConflict)
}

package enum PublishedResultPairError: Error, LocalizedError, Equatable {
    case unsafeOutput
    case invalidSource
    case publicationConflict(String)
    case persistence(operation: String, code: Int32)

    package var errorDescription: String? {
        switch self {
        case .unsafeOutput:
            "The project Output folder is not safe to update."
        case .invalidSource:
            "The completed splat is invalid or changed while it was being published."
        case .publicationConflict(let detail):
            "The published result changed during publication: \(detail)"
        case .persistence(let operation, let code):
            "Could not durably publish the result during \(operation) (POSIX \(code))."
        }
    }
}

package struct PublishedResultPairOperations: @unchecked Sendable {
    package init() {}
    package static func system() -> Self { Self() }
}

package enum PublishedResultPairStore {
    private static let locks = OutputPathLocks()
    private static let tempPrefix = ".published-result.tmp."

    package static func reconcileIfPresent(
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        var st = stat()
        if Darwin.lstat(paths.outputURL.path, &st) != 0 {
            if errno == ENOENT { return }
            throw PublishedResultPairError.unsafeOutput
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw PublishedResultPairError.unsafeOutput
        }
        try withOutputLock(paths: paths) {
            cleanupTempFiles(in: paths.outputURL)
        }
    }

    package static func resolve(
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> PublishedResultAvailability {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)
            return resolveCanonicalPair(paths: paths)
        }
    }

    package static func reconcile(
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)
        }
    }

    package static func commitResolvedResultIf(
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        matches: (ValidatedPublishedResult) throws -> Bool,
        afterCommit: (ValidatedPublishedResult) throws -> Void
    ) throws -> ValidatedPublishedResult? {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)
            switch resolveCanonicalPair(paths: paths) {
            case .unavailable(.missingPair):
                return nil
            case .available(let result):
                guard try matches(result) else { return nil }
                try afterCommit(result)
                if shouldCancel() { throw CancellationError() }
                return result
            case .unavailable, .conflict:
                throw PublishedResultPairError.publicationConflict(
                    "the existing canonical files do not form a validated pair"
                )
            }
        }
    }

    @discardableResult
    package static func commitReceiptBoundStateIf(
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        expectedGeneration: PublishedResultGeneration,
        expectedViewerReadySeconds: Double? = nil,
        allowingFirstViewerTimingTransition: Bool = false,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { false },
        afterValidation: () throws -> Void
    ) throws -> Bool {
        if let expectedViewerReadySeconds {
            guard expectedViewerReadySeconds.isFinite, expectedViewerReadySeconds >= 0 else {
                throw PublishedResultPairError.invalidSource
            }
        }
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            guard let plyID = statRegularFile(paths.outputSplatURL),
                  let receiptID = statRegularFile(paths.outputSplatReceiptURL) else {
                return false
            }
            let receiptData = try BoundedFileReader.readRegularFile(
                at: paths.outputSplatReceiptURL,
                maximumBytes: PublishedSplatReceiptStore.maximumBytes
            )
            let receipt: PublishedSplatReceipt
            do {
                receipt = try PublishedSplatReceiptStore.decode(receiptData)
            } catch {
                throw PublishedResultPairError.publicationConflict("the canonical receipt is invalid")
            }
            guard receipt.projectID == expectedGeneration.projectID,
                  receipt.publicationID == expectedGeneration.publicationID else {
                return false
            }
            guard plyID == expectedGeneration.plyIdentity,
                  generationMatches(
                      receipt: receipt,
                      receiptIdentity: receiptID,
                      receiptData: receiptData,
                      expected: expectedGeneration,
                      allowingFirstViewerReadySeconds: allowingFirstViewerTimingTransition
                          ? expectedViewerReadySeconds
                          : nil
                  ) else {
                throw PublishedResultPairError.publicationConflict(
                    "the canonical published generation changed"
                )
            }
            if let expectedViewerReadySeconds,
               receipt.presentation.createToViewerReadySeconds != expectedViewerReadySeconds {
                return false
            }
            try afterValidation()
            guard statRegularFile(paths.outputSplatURL) == plyID,
                  statRegularFile(paths.outputSplatReceiptURL) == receiptID else {
                throw PublishedResultPairError.publicationConflict(
                    "the canonical published generation changed"
                )
            }
            return true
        }
    }

    package static func publish(
        sourceURL: URL,
        receipt: PublishedSplatReceipt,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        beforeCommit: () throws -> Void = {},
        afterCommit: (ValidatedPublishedResult) throws -> Void = { _ in }
    ) throws -> ValidatedPublishedResult {
        let relativePath = try projectRelativeSourcePath(sourceURL, projectPaths: projectPaths)
        return try publish(
            sourceProjectRelativePath: relativePath,
            projectPaths: projectPaths,
            projectRootDescriptor: projectRootDescriptor,
            operations: operations,
            shouldCancel: shouldCancel,
            beforeCommit: beforeCommit,
            afterCommit: afterCommit
        ) { evidence in
            guard evidence == receipt.outputEvidence else {
                throw PublishedResultPairError.invalidSource
            }
            return receipt
        }
    }

    package static func publish(
        sourceURL: URL,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        adoptExisting: (ValidatedPublishedResult, PublishedSplatReceipt) throws -> Bool = { _, _ in false },
        beforeAdopt: () throws -> Void = {},
        beforeCommit: () throws -> Void = {},
        afterCommit: (ValidatedPublishedResult) throws -> Void = { _ in },
        makeReceipt: (ValidatedPlyArtifactEvidence) throws -> PublishedSplatReceipt
    ) throws -> ValidatedPublishedResult {
        try publish(
            sourceProjectRelativePath: projectRelativeSourcePath(sourceURL, projectPaths: projectPaths),
            projectPaths: projectPaths,
            projectRootDescriptor: projectRootDescriptor,
            operations: operations,
            shouldCancel: shouldCancel,
            adoptExisting: adoptExisting,
            beforeAdopt: beforeAdopt,
            beforeCommit: beforeCommit,
            afterCommit: afterCommit,
            makeReceipt: makeReceipt
        )
    }

    package static func publish(
        sourceProjectRelativePath: String,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        adoptExisting: (ValidatedPublishedResult, PublishedSplatReceipt) throws -> Bool = { _, _ in false },
        beforeAdopt: () throws -> Void = {},
        beforeCommit: () throws -> Void = {},
        afterCommit: (ValidatedPublishedResult) throws -> Void = { _ in },
        makeReceipt: (ValidatedPlyArtifactEvidence) throws -> PublishedSplatReceipt
    ) throws -> ValidatedPublishedResult {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)

            let previous: ValidatedPublishedResult?
            switch resolveCanonicalPair(paths: paths) {
            case .unavailable(.missingPair):
                previous = nil
            case .available(let pair):
                previous = pair
            case .unavailable, .conflict:
                throw PublishedResultPairError.publicationConflict(
                    "the existing canonical files do not form a validated pair"
                )
            }

            let sourceURL: URL
            do {
                sourceURL = try paths.resolveProjectRelativePath(sourceProjectRelativePath)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            let evidence: ValidatedPlyArtifactEvidence
            do {
                evidence = try ProjectArtifactValidator.validatedPlyEvidence(at: sourceURL)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            let receipt = try makeReceipt(evidence)
            guard evidence == receipt.outputEvidence else {
                throw PublishedResultPairError.invalidSource
            }
            let receiptData: Data
            do {
                receiptData = try PublishedSplatReceiptStore.encode(receipt)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            if shouldCancel() { throw CancellationError() }

            if let previous, previous.outputEvidence == evidence,
               try adoptExisting(previous, receipt) {
                try beforeAdopt()
                try afterCommit(previous)
                if shouldCancel() { throw CancellationError() }
                return previous
            }
            if previous?.receipt.publicationID == receipt.publicationID {
                throw PublishedResultPairError.publicationConflict(
                    "one publication identity cannot authorize different result bytes"
                )
            }

            try beforeCommit()
            if shouldCancel() { throw CancellationError() }

            let tempPlyURL = paths.outputURL.appendingPathComponent(tempPrefix + "ply.\(UUID().uuidString)")
            let tempReceiptURL = paths.outputURL.appendingPathComponent(tempPrefix + "receipt.\(UUID().uuidString)")
            defer {
                try? FileManager.default.removeItem(at: tempPlyURL)
                try? FileManager.default.removeItem(at: tempReceiptURL)
            }

            try copyPrivateRegularFile(from: sourceURL, to: tempPlyURL, operation: "stage published ply")
            try writePrivateData(receiptData, to: tempReceiptURL, operation: "stage published receipt")

            // POSIX has no multi-file atomic rename and if splat.ply updates without its receipt
            // next launch sees a half-corrupt pair. park old ply -> move new ply -> move receipt
            // -> roll back if receipt fails; incompletePair covers the crash window between moves
            let backupPlyURL = paths.outputURL.appendingPathComponent(tempPrefix + "prev-ply.\(UUID().uuidString)")
            let hadPreviousPly = FileManager.default.fileExists(atPath: paths.outputSplatURL.path)
            if hadPreviousPly {
                try moveFile(from: paths.outputSplatURL, to: backupPlyURL, operation: "park previous ply")
            }
            var installedPly = false
            do {
                try moveFile(from: tempPlyURL, to: paths.outputSplatURL, operation: "install published ply")
                installedPly = true
                try moveFile(from: tempReceiptURL, to: paths.outputSplatReceiptURL, operation: "install published receipt")
                if hadPreviousPly {
                    try? FileManager.default.removeItem(at: backupPlyURL)
                }
            } catch {
                if hadPreviousPly {
                    try moveFile(from: backupPlyURL, to: paths.outputSplatURL, operation: "restore previous ply")
                } else if installedPly {
                    try FileManager.default.removeItem(at: paths.outputSplatURL)
                }
                throw error
            }

            guard let committed = makeValidatedResult(receiptData: receiptData, outputEvidence: evidence, paths: paths) else {
                throw PublishedResultPairError.persistence(operation: "validate published pair", code: EIO)
            }
            try afterCommit(committed)
            if shouldCancel() { throw CancellationError() }
            return committed
        }
    }

    package static func backfillLegacyReceipt(
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        makeReceipt: (ValidatedPlyArtifactEvidence, PublishedSplatReceipt?) throws -> PublishedSplatReceipt,
        beforeCommit: () throws -> Void
    ) throws -> ValidatedPublishedResult {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)
            guard case .unavailable(.incompletePair) = resolveCanonicalPair(paths: paths),
                  statRegularFile(paths.outputSplatURL) != nil,
                  !FileManager.default.fileExists(atPath: paths.outputSplatReceiptURL.path) else {
                throw PublishedResultPairError.publicationConflict(
                    "the legacy canonical output is not eligible for receipt backfill"
                )
            }
            let evidence: ValidatedPlyArtifactEvidence
            do {
                evidence = try ProjectArtifactValidator.validatedPlyEvidence(at: paths.outputSplatURL)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            let receipt = try makeReceipt(evidence, nil)
            guard receipt.outputPath == PublishedSplatReceipt.canonicalOutputPath,
                  receipt.outputEvidence == evidence else {
                throw PublishedResultPairError.invalidSource
            }
            let receiptData: Data
            do {
                receiptData = try PublishedSplatReceiptStore.encode(receipt)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            try beforeCommit()
            if shouldCancel() { throw CancellationError() }

            let tempURL = paths.outputURL.appendingPathComponent(tempPrefix + "backfill.\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            try writePrivateData(receiptData, to: tempURL, operation: "stage legacy receipt")
            try moveFile(from: tempURL, to: paths.outputSplatReceiptURL, operation: "install legacy receipt")

            guard let result = makeValidatedResult(receiptData: receiptData, outputEvidence: evidence, paths: paths) else {
                throw PublishedResultPairError.persistence(operation: "validate legacy receipt", code: EIO)
            }
            return result
        }
    }

    package static func recordFirstViewerReadyTiming(
        _ seconds: Double,
        expectedPublicationID: UUID,
        expectedGeneration: PublishedResultGeneration? = nil,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        beforeLockedUpdate: @escaping @Sendable () -> Void = {}
    ) throws -> ValidatedPublishedResult {
        guard seconds.isFinite, seconds >= 0 else {
            throw PublishedResultPairError.invalidSource
        }
        if shouldCancel() { throw CancellationError() }
        beforeLockedUpdate()
        if shouldCancel() { throw CancellationError() }

        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)
            let current = try resolvePairForReceiptUpdate(
                paths: paths,
                expectedGeneration: expectedGeneration,
                allowingFirstViewerReadySeconds: seconds,
                conflictMessage: "viewer timing predecessor changed"
            )
            guard current.receipt.publicationID == expectedPublicationID else {
                throw PublishedResultPairError.publicationConflict(
                    "viewer timing belongs to a stale publication"
                )
            }
            if let recorded = current.receipt.presentation.createToViewerReadySeconds {
                guard recorded == seconds else {
                    throw PublishedResultPairError.publicationConflict(
                        "viewer timing was already recorded"
                    )
                }
                return current
            }
            if shouldCancel() { throw CancellationError() }
            let updated = receipt(current.receipt, recordingFirstViewerReadySeconds: seconds)
            return try commitReceiptReplacement(updated, outputEvidence: current.outputEvidence, paths: paths, shouldCancel: shouldCancel)
        }
    }

    package static func recordStageTimings(
        _ stageTimings: [StageTimingRecord],
        expectedGeneration: PublishedResultGeneration,
        projectPaths: ProjectPaths,
        projectRootDescriptor: Int32? = nil,
        operations _: PublishedResultPairOperations = .system(),
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) throws -> ValidatedPublishedResult {
        if shouldCancel() { throw CancellationError() }
        let paths = try resolvedPaths(projectPaths, projectRootDescriptor: projectRootDescriptor)
        return try withOutputLock(paths: paths) {
            try ensureSafeOutputDirectory(paths)
            cleanupTempFiles(in: paths.outputURL)
            let current = try resolvePairForReceiptUpdate(
                paths: paths,
                expectedGeneration: expectedGeneration,
                allowingFirstViewerReadySeconds: nil,
                conflictMessage: "stage timings belong to a stale publication"
            )
            if current.receipt.presentation.stageTimings == stageTimings {
                return current
            }
            if shouldCancel() { throw CancellationError() }
            let updated = receipt(current.receipt, recordingStageTimings: stageTimings)
            return try commitReceiptReplacement(updated, outputEvidence: current.outputEvidence, paths: paths, shouldCancel: shouldCancel)
        }
    }
}

private extension PublishedResultPairStore {
    static func resolvedPaths(_ projectPaths: ProjectPaths, projectRootDescriptor: Int32?) throws -> ProjectPaths {
        guard let descriptor = projectRootDescriptor else { return projectPaths }
        let storageCount = (Int(MAXPATHLEN) + MemoryLayout<Darwin.flock>.stride - 1) / MemoryLayout<Darwin.flock>.stride
        var storage = [Darwin.flock](repeating: Darwin.flock(), count: storageCount)
        let status = storage.withUnsafeMutableBufferPointer { buf in
            Darwin.fcntl(descriptor, F_GETPATH, buf.baseAddress!)
        }
        guard status == 0 else {
            throw PublishedResultPairError.unsafeOutput
        }
        let bytes = storage.withUnsafeBytes { Array($0.prefix(Int(MAXPATHLEN))) }
        guard let end = bytes.firstIndex(of: 0), end > 1,
              let path = String(bytes: bytes[..<end], encoding: .utf8),
              path.hasPrefix("/") else {
            throw PublishedResultPairError.unsafeOutput
        }
        return ProjectPaths(root: URL(fileURLWithPath: path, isDirectory: true))
    }

    static func withOutputLock<T>(paths: ProjectPaths, body: () throws -> T) throws -> T {
        let key = paths.outputURL.standardizedFileURL.resolvingSymlinksInPath().path
        return try locks.withLock(for: key) {
            try body()
        }
    }

    static func ensureSafeOutputDirectory(_ paths: ProjectPaths) throws {
        do {
            try paths.validateRootDirectory()
            if !FileManager.default.fileExists(atPath: paths.outputURL.path) {
                try FileManager.default.createDirectory(at: paths.outputURL, withIntermediateDirectories: false)
            }
            _ = try paths.resolveProjectRelativePath("Output")
        } catch {
            throw PublishedResultPairError.unsafeOutput
        }
        var st = stat()
        guard Darwin.lstat(paths.outputURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & 0o022) == 0 else {
            throw PublishedResultPairError.unsafeOutput
        }
    }

    static func cleanupTempFiles(in outputURL: URL) {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: outputURL.path) else { return }
        for item in items where item.hasPrefix(tempPrefix) {
            try? FileManager.default.removeItem(at: outputURL.appendingPathComponent(item))
        }
    }

    static func resolveCanonicalPair(paths: ProjectPaths) -> PublishedResultAvailability {
        let hasPly = pathExistsOrSymlink(paths.outputSplatURL.path)
        let hasReceipt = pathExistsOrSymlink(paths.outputSplatReceiptURL.path)
        if !hasPly && !hasReceipt { return .unavailable(.missingPair) }
        if !hasPly || !hasReceipt { return .unavailable(.incompletePair) }

        guard let plyID = statRegularFile(paths.outputSplatURL),
              let receiptID = statRegularFile(paths.outputSplatReceiptURL) else {
            return .unavailable(.unsafePair)
        }
        let receiptData: Data
        let receipt: PublishedSplatReceipt
        do {
            receiptData = try BoundedFileReader.readRegularFile(
                at: paths.outputSplatReceiptURL,
                maximumBytes: PublishedSplatReceiptStore.maximumBytes
            )
            receipt = try PublishedSplatReceiptStore.decode(receiptData)
        } catch {
            return .unavailable(.invalidReceipt)
        }
        let evidence: ValidatedPlyArtifactEvidence
        do {
            evidence = try ProjectArtifactValidator.validatedPlyEvidence(at: paths.outputSplatURL)
        } catch {
            return .unavailable(.invalidPly)
        }
        guard evidence == receipt.outputEvidence else {
            return .unavailable(.evidenceMismatch)
        }
        let generation = PublishedResultGeneration(
            receipt: receipt,
            outputEvidence: evidence,
            plyIdentity: plyID,
            receiptIdentity: receiptID,
            receiptSHA256: sha256(receiptData)
        )
        return .available(ValidatedPublishedResult(
            receipt: receipt,
            outputURL: paths.outputSplatURL,
            outputEvidence: evidence,
            generation: generation
        ))
    }

    static func resolvePairForReceiptUpdate(
        paths: ProjectPaths,
        expectedGeneration: PublishedResultGeneration?,
        allowingFirstViewerReadySeconds: Double?,
        conflictMessage: String
    ) throws -> ValidatedPublishedResult {
        if let expectedGeneration {
            guard let plyID = statRegularFile(paths.outputSplatURL),
                  let receiptID = statRegularFile(paths.outputSplatReceiptURL) else {
                throw PublishedResultPairError.invalidSource
            }
            let receiptData = try BoundedFileReader.readRegularFile(
                at: paths.outputSplatReceiptURL,
                maximumBytes: PublishedSplatReceiptStore.maximumBytes
            )
            let receipt: PublishedSplatReceipt
            do {
                receipt = try PublishedSplatReceiptStore.decode(receiptData)
            } catch {
                throw PublishedResultPairError.invalidSource
            }
            guard plyID == expectedGeneration.plyIdentity,
                  generationMatches(
                      receipt: receipt,
                      receiptIdentity: receiptID,
                      receiptData: receiptData,
                      expected: expectedGeneration,
                      allowingFirstViewerReadySeconds: allowingFirstViewerReadySeconds
                  ) else {
                throw PublishedResultPairError.publicationConflict(conflictMessage)
            }
            let generation = PublishedResultGeneration(
                receipt: receipt,
                outputEvidence: expectedGeneration.outputEvidence,
                plyIdentity: plyID,
                receiptIdentity: receiptID,
                receiptSHA256: sha256(receiptData)
            )
            return ValidatedPublishedResult(
                receipt: receipt,
                outputURL: paths.outputSplatURL,
                outputEvidence: expectedGeneration.outputEvidence,
                generation: generation
            )
        }

        switch resolveCanonicalPair(paths: paths) {
        case .available(let result):
            return result
        case .unavailable, .conflict:
            throw PublishedResultPairError.invalidSource
        }
    }

    static func commitReceiptReplacement(
        _ updatedReceipt: PublishedSplatReceipt,
        outputEvidence: ValidatedPlyArtifactEvidence,
        paths: ProjectPaths,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> ValidatedPublishedResult {
        let updatedData: Data
        do {
            updatedData = try PublishedSplatReceiptStore.encode(updatedReceipt)
        } catch {
            throw PublishedResultPairError.invalidSource
        }
        if shouldCancel() { throw CancellationError() }

        let tempURL = paths.outputURL.appendingPathComponent(tempPrefix + "receipt.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try writePrivateData(updatedData, to: tempURL, operation: "stage viewer timing receipt")
        try moveFile(from: tempURL, to: paths.outputSplatReceiptURL, operation: "commit viewer timing receipt")

        guard let result = makeValidatedResult(receiptData: updatedData, outputEvidence: outputEvidence, paths: paths) else {
            throw PublishedResultPairError.persistence(operation: "validate updated receipt", code: EIO)
        }
        return result
    }

    static func makeValidatedResult(
        receiptData: Data,
        outputEvidence: ValidatedPlyArtifactEvidence,
        paths: ProjectPaths
    ) -> ValidatedPublishedResult? {
        // Subsequent generation checks compare the exact representation persisted to disk.
        guard let receipt = try? PublishedSplatReceiptStore.decode(receiptData),
              receipt.outputEvidence == outputEvidence,
              let plyID = statRegularFile(paths.outputSplatURL),
              let receiptID = statRegularFile(paths.outputSplatReceiptURL) else {
            return nil
        }
        let gen = PublishedResultGeneration(
            receipt: receipt,
            outputEvidence: outputEvidence,
            plyIdentity: plyID,
            receiptIdentity: receiptID,
            receiptSHA256: sha256(receiptData)
        )
        return ValidatedPublishedResult(
            receipt: receipt,
            outputURL: paths.outputSplatURL,
            outputEvidence: outputEvidence,
            generation: gen
        )
    }

    // viewer stamps createToViewerReadySeconds async after open, allow that one nil -> value flip
    static func generationMatches(
        receipt: PublishedSplatReceipt,
        receiptIdentity: PairFileIdentity,
        receiptData: Data,
        expected: PublishedResultGeneration,
        allowingFirstViewerReadySeconds: Double?
    ) -> Bool {
        if receiptIdentity == expected.receiptIdentity && sha256(receiptData) == expected.receiptSHA256 {
            return receipt == expected.receipt
        }
        guard let seconds = allowingFirstViewerReadySeconds,
              expected.receipt.presentation.createToViewerReadySeconds == nil,
              receipt.presentation.createToViewerReadySeconds == seconds else {
            return false
        }
        return receipt == self.receipt(expected.receipt, recordingFirstViewerReadySeconds: seconds)
    }

    static func receipt(_ current: PublishedSplatReceipt, recordingFirstViewerReadySeconds seconds: Double) -> PublishedSplatReceipt {
        let old = current.presentation
        return PublishedSplatReceipt(
            schemaVersion: current.schemaVersion,
            publicationID: current.publicationID,
            projectID: current.projectID,
            publishedAt: current.publishedAt,
            outputPath: current.outputPath,
            outputEvidence: current.outputEvidence,
            lineage: current.lineage,
            presentation: PublishedResultPresentation(
                requestedRunOptions: old.requestedRunOptions,
                resolvedRunPlan: old.resolvedRunPlan,
                reconstruction: old.reconstruction,
                orientation: old.orientation,
                stageTimings: old.stageTimings,
                autoTunerSnapshot: old.autoTunerSnapshot,
                trainerVersion: old.trainerVersion,
                runtimeVersion: old.runtimeVersion,
                completedIteration: old.completedIteration,
                trainingDurationSeconds: old.trainingDurationSeconds,
                createToViewerReadySeconds: seconds
            )
        )
    }

    static func receipt(_ current: PublishedSplatReceipt, recordingStageTimings stageTimings: [StageTimingRecord]) -> PublishedSplatReceipt {
        let completedAt = stageTimings.reduce(current.publishedAt) { latest, timing in
            let end = timing.startedAt.addingTimeInterval(timing.durationSeconds)
            return end > latest ? end : latest
        }
        let old = current.presentation
        return PublishedSplatReceipt(
            schemaVersion: current.schemaVersion,
            publicationID: current.publicationID,
            projectID: current.projectID,
            publishedAt: completedAt,
            outputPath: current.outputPath,
            outputEvidence: current.outputEvidence,
            lineage: current.lineage,
            presentation: PublishedResultPresentation(
                requestedRunOptions: old.requestedRunOptions,
                resolvedRunPlan: old.resolvedRunPlan,
                reconstruction: old.reconstruction,
                orientation: old.orientation,
                stageTimings: stageTimings,
                autoTunerSnapshot: old.autoTunerSnapshot,
                trainerVersion: old.trainerVersion,
                runtimeVersion: old.runtimeVersion,
                completedIteration: old.completedIteration,
                trainingDurationSeconds: old.trainingDurationSeconds,
                createToViewerReadySeconds: old.createToViewerReadySeconds
            )
        )
    }

    static func projectRelativeSourcePath(_ sourceURL: URL, projectPaths: ProjectPaths) throws -> String {
        do {
            return try projectPaths.projectRelativePath(for: sourceURL)
        } catch {
            throw PublishedResultPairError.invalidSource
        }
    }

    static func pathExistsOrSymlink(_ path: String) -> Bool {
        var st = stat()
        return Darwin.lstat(path, &st) == 0
    }

    static func statRegularFile(_ url: URL) -> PairFileIdentity? {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1 else {
            return nil
        }
        return PairFileIdentity(st)
    }

    static func copyPrivateRegularFile(from source: URL, to destination: URL, operation: String) throws {
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            if Darwin.chmod(destination.path, 0o600) != 0 {
                throw PublishedResultPairError.persistence(operation: operation, code: errno)
            }
        } catch let error as PublishedResultPairError {
            throw error
        } catch {
            throw PublishedResultPairError.persistence(operation: operation, code: EIO)
        }
    }

    static func writePrivateData(_ data: Data, to destination: URL, operation: String) throws {
        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw PublishedResultPairError.persistence(operation: operation, code: errno)
        }
        defer { Darwin.close(fd) }
        var written = 0
        try data.withUnsafeBytes { bytes in
            while written < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: written), bytes.count - written)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else {
                    throw PublishedResultPairError.persistence(operation: operation, code: errno)
                }
                written += n
            }
        }
        guard Darwin.fsync(fd) == 0 else {
            throw PublishedResultPairError.persistence(operation: operation, code: errno)
        }
    }

    static func moveFile(from source: URL, to destination: URL, operation: String) throws {
        if Darwin.rename(source.path, destination.path) != 0 {
            throw PublishedResultPairError.persistence(operation: operation, code: errno)
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class OutputPathLocks: @unchecked Sendable {
    private let mapLock = NSLock()
    private var locks: [String: NSRecursiveLock] = [:]

    func withLock<T>(for key: String, body: () throws -> T) throws -> T {
        let lock: NSRecursiveLock = mapLock.withLock {
            if let existing = locks[key] { return existing }
            let created = NSRecursiveLock()
            locks[key] = created
            return created
        }
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
