import CryptoKit
import Darwin
import Foundation

public final class ProjectPublicationTransaction {
    public static let containerName = ".easysplat-project-transactions"

    public enum Checkpoint: String, CaseIterable, Sendable {
        case transactionRecordDurable
        case bundleRecordTemporaryDurable
        case bundleDirectoryCreated
        case stagedRootCreated
        case videoAdoptionRecordTemporaryDurable
        case videoAdopted
        case photoAdoptionRecordTemporaryDurable
        case photosAdopted
        case metadataValidationRecordTemporaryDurable
        case initialMetadataValidated
        case inputContentHashed
        case metadataDurable
        case readyReceiptDurable
        case renameComplete
        case librarySynced
        case cleanupIntentDurable
        case envelopeQuarantined
        case outerCleanupDurable
        case bundleCleanupDurable
        case cleanupProofRemoved
        case cleanupComplete
    }

    public typealias CheckpointHandler = @Sendable (Checkpoint) throws -> Void

    public let baseURL: URL
    public let envelopeURL: URL
    public let bundleURL: URL

    private static let maximumRecordBytes = 16 * 1_024 * 1_024
    private static let maximumLeafAttempts = 999_999
    private static let projectBundleLeafMaximumUTF8Bytes = 255

    private struct Seal {
        let metadataSHA256: String
        let receiptDigest: String
        let bundleIdentity: FreshProjectPublicationAttestation.BundleIdentity
    }

    private enum Phase {
        case staging
        case sealed(Seal)
        case published(url: URL, seal: Seal)
        case finished(publishedURL: URL?)
    }

    private let projectID: UUID
    private let title: String
    private let envelopeLease: ProjectRunLease
    private let checkpointHandler: CheckpointHandler
    private var phase: Phase = .staging

    private init(
        baseURL: URL,
        envelopeURL: URL,
        bundleURL: URL,
        projectID: UUID,
        title: String,
        checkpointHandler: @escaping CheckpointHandler
    ) throws {
        self.envelopeLease = try ProjectRunLease.acquire(projectURL: envelopeURL)
        self.baseURL = baseURL
        self.envelopeURL = envelopeURL
        self.bundleURL = bundleURL
        self.projectID = projectID
        self.title = title
        self.checkpointHandler = checkpointHandler
    }

    public static func begin(
        in requestedBaseURL: URL,
        title: String,
        projectID: UUID,
        checkpointHandler: @escaping CheckpointHandler = { _ in }
    ) throws -> ProjectPublicationTransaction {
        let fm = FileManager.default
        try fm.createDirectory(at: requestedBaseURL, withIntermediateDirectories: true)
        let baseURL = try canonicalExistingDirectoryURL(requestedBaseURL)
        var baseStat = stat()
        guard Darwin.lstat(baseURL.path, &baseStat) == 0,
              (baseStat.st_mode & S_IFMT) == S_IFDIR,
              baseStat.st_uid == getuid(),
              (baseStat.st_mode & 0o022) == 0 else {
            throw ProjectPublicationError.unsafeProjectLibrary
        }

        let containerURL = baseURL.appendingPathComponent(containerName, isDirectory: true)
        try fm.createDirectory(at: containerURL, withIntermediateDirectories: true)
        guard isTransactionContainer(containerURL) else {
            throw ProjectPublicationError.unsafeTransactionContainer
        }

        let envelopeURL = containerURL.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        let bundleURL = envelopeURL.appendingPathComponent("project.easysplatproj", isDirectory: true)
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        let tx = try ProjectPublicationTransaction(
            baseURL: baseURL,
            envelopeURL: envelopeURL,
            bundleURL: bundleURL,
            projectID: projectID,
            title: title,
            checkpointHandler: checkpointHandler
        )
        try checkpointHandler(.stagedRootCreated)
        return tx
    }

    public func reached(_ checkpoint: Checkpoint) throws {
        if case .finished = phase { throw ProjectPublicationError.transactionFinished }
        try checkpointHandler(checkpoint)
    }

    public func validateAndSeal(expectedMetadata: ProjectMetadata) throws {
        guard case .staging = phase else {
            throw ProjectPublicationError.transactionFinished
        }
        let paths = ProjectPaths(root: bundleURL)
        try paths.validateRootDirectory()
        let data = try BoundedFileReader.readRegularFile(at: paths.metadataURL, maximumBytes: Self.maximumRecordBytes)
        let decoded = try ProjectMetadataStore.decodeValidatedMetadataSnapshot(data, metadataURL: paths.metadataURL)
        guard decoded.id == projectID,
              decoded.title == title,
              decoded.id == expectedMetadata.id,
              decoded.title == expectedMetadata.title,
              decoded.input.videoFiles == expectedMetadata.input.videoFiles,
              decoded.input.photosFolder == expectedMetadata.input.photosFolder,
              decoded.input.datasetKind == expectedMetadata.input.datasetKind,
              decoded.input.isDataset == expectedMetadata.input.isDataset else {
            throw ProjectPublicationError.invalidInitialMetadata
        }
        var st = stat()
        guard Darwin.lstat(bundleURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw ProjectPublicationError.unsafePendingBundle
        }
        let seal = Seal(
            metadataSHA256: Self.sha256(data),
            receiptDigest: Self.inputReceiptDigest(decoded),
            bundleIdentity: FreshProjectPublicationAttestation.BundleIdentity(
                device: UInt64(bitPattern: Int64(st.st_dev)),
                inode: UInt64(st.st_ino),
                owner: st.st_uid,
                permissions: UInt16(st.st_mode & mode_t(0o7777))
            )
        )
        phase = .sealed(seal)
        try checkpointHandler(.readyReceiptDurable)
    }

    public func publish() throws -> URL {
        try publishResult(attestationHandoff: nil).projectURL
    }

    public func publishForAuthenticatedStartup() throws -> InitialProjectPublicationBinding {
        let seal: Seal
        switch phase {
        case .sealed(let sealed):
            seal = sealed
        case .staging:
            throw ProjectPublicationError.pendingBundleNotReady
        case .published, .finished:
            throw ProjectPublicationError.transactionFinished
        }
        let projectURL = try publishResult(attestationHandoff: nil).projectURL
        return InitialProjectPublicationBinding(
            projectURL: projectURL,
            projectID: projectID,
            rootIdentity: seal.bundleIdentity,
            metadataSHA256: seal.metadataSHA256,
            receiptDigest: seal.receiptDigest
        )
    }

    public func publishWithFreshAttestation(
        videoInputIntegrityHandoff: VideoInputIntegrityHandoff
    ) throws -> FreshProjectPublication {
        let result = try publishResult(attestationHandoff: {
            try videoInputIntegrityHandoff.consumeAfterSuccessorArmed()
        })
        guard let attestation = result.attestation else {
            throw ProjectPublicationError.pendingBundleNotReady
        }
        return FreshProjectPublication(projectURL: result.projectURL, attestation: attestation)
    }

    public func publishWithFreshAttestationForProjectWithoutVideos() throws -> FreshProjectPublication {
        let paths = ProjectPaths(root: bundleURL)
        let metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        guard !metadata.input.hasVideos else {
            throw ProjectPublicationError.pendingBundleNotReady
        }
        let result = try publishResult(attestationHandoff: {})
        guard let attestation = result.attestation else {
            throw ProjectPublicationError.pendingBundleNotReady
        }
        return FreshProjectPublication(projectURL: result.projectURL, attestation: attestation)
    }

    public func abort() throws {
        switch phase {
        case .finished:
            return
        case .staging, .sealed:
            phase = .finished(publishedURL: nil)
            try? FileManager.default.removeItem(at: envelopeURL)
        case .published:
            try withdrawFailedPublication()
        }
    }

    package var visiblePublishedURL: URL? {
        switch phase {
        case .published(let url, _):
            return url
        case .finished(let url):
            return url
        case .staging, .sealed:
            return nil
        }
    }

    public func withdrawFailedPublication() throws {
        let target: URL
        let seal: Seal
        switch phase {
        case .finished:
            return
        case .staging, .sealed:
            try abort()
            return
        case .published(let publishedTarget, let publishedSeal):
            target = publishedTarget
            seal = publishedSeal
        }
        let lease = try ProjectRunLease.acquire(projectURL: target)
        defer { lease.release() }
        let binding = InitialProjectPublicationBinding(
            projectURL: target, projectID: projectID, rootIdentity: seal.bundleIdentity,
            metadataSHA256: seal.metadataSHA256, receiptDigest: seal.receiptDigest
        )
        try lease.withLockedProjectRootDescriptor {
            try binding.validate(projectURL: target, projectRootDescriptor: $0)
        }
        let fm = FileManager.default
        try fm.removeItem(at: target)
        phase = .finished(publishedURL: nil)
        try? fm.removeItem(at: envelopeURL)
    }

    private static func isTransactionContainer(_ url: URL) -> Bool {
        var info = stat()
        return Darwin.lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            && info.st_uid == getuid() && (info.st_mode & 0o022) == 0
    }

    public static func reconcile(in requestedBaseURL: URL) -> [ProjectPublicationReconciliationEvent] {
        guard let baseURL = try? canonicalExistingDirectoryURL(requestedBaseURL) else { return [] }
        let containerURL = baseURL.appendingPathComponent(containerName, isDirectory: true)
        guard isTransactionContainer(containerURL), let entries = try? FileManager.default.contentsOfDirectory(
            at: containerURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var events: [ProjectPublicationReconciliationEvent] = []
        // Older versions don't hold an envelope lease.
        let staleCutoff = Date().addingTimeInterval(-300)
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified <= staleCutoff else {
                events.append(.active(entry))
                continue
            }
            do {
                let lease = try ProjectRunLease.acquire(projectURL: entry)
                defer { lease.release() }
                try FileManager.default.removeItem(at: entry)
                events.append(.removedIncomplete(entry))
            } catch ProjectRunLeaseError.alreadyRunning {
                events.append(.active(entry))
            } catch {
                events.append(.preserved(entry, reason: error.localizedDescription))
            }
        }
        return events
    }

    public static func candidateURL(in baseURL: URL, title: String, attempt: Int) -> URL {
        baseURL.appendingPathComponent(projectBundleLeaf(for: title, attempt: max(0, attempt)), isDirectory: true)
    }

    static func receiptDigestForFreshAttestation(_ metadata: ProjectMetadata) -> String {
        inputReceiptDigest(metadata)
    }

    static func authenticateStagedFileSHA256(
        descriptor: Int32,
        parentDescriptor: Int32,
        leaf: String,
        expected: stat
    ) throws -> String {
        var opened = stat()
        var named = stat()
        let namedResult = leaf.withCString { Darwin.fstatat(parentDescriptor, $0, &named, AT_SYMLINK_NOFOLLOW) }
        guard Darwin.fstat(descriptor, &opened) == 0,
              namedResult == 0,
              opened.st_dev == expected.st_dev,
              opened.st_ino == expected.st_ino,
              named.st_dev == expected.st_dev,
              named.st_ino == expected.st_ino else {
            throw ProjectPublicationError.pendingBundleChanged
        }
        var hasher = SHA256()
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            let n = buffer.withUnsafeMutableBytes { buf in
                Darwin.pread(descriptor, buf.baseAddress, buf.count, offset)
            }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw posixError(errno) }
            if n == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            offset += off_t(n)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func validateInitialPublicationBinding(
        _ binding: InitialProjectPublicationBinding,
        projectURL: URL,
        projectRootDescriptor: Int32
    ) throws {
        var heldRoot = stat()
        var namedRoot = stat()
        guard projectURL.standardizedFileURL.path == binding.projectURL.path,
              Darwin.fstat(projectRootDescriptor, &heldRoot) == 0,
              Darwin.lstat(projectURL.path, &namedRoot) == 0,
              binding.rootIdentity.matches(heldRoot),
              binding.rootIdentity.matches(namedRoot) else {
            throw ProjectPublicationError.publishedBundleIdentityChanged
        }
        let paths = ProjectPaths(root: projectURL)
        let data = try BoundedFileReader.readRegularFile(at: paths.metadataURL, maximumBytes: maximumRecordBytes)
        guard sha256(data) == binding.metadataSHA256 else {
            throw ProjectPublicationError.pendingBundleChanged
        }
        let metadata = try ProjectMetadataStore.decodeValidatedMetadataSnapshot(data, metadataURL: paths.metadataURL)
        guard metadata.id == binding.projectID,
              inputReceiptDigest(metadata) == binding.receiptDigest else {
            throw ProjectPublicationError.invalidInitialMetadata
        }
    }

    private func publishResult(attestationHandoff: (() throws -> Void)?) throws
        -> (projectURL: URL, attestation: FreshProjectPublicationAttestation?)
    {
        let seal: Seal
        switch phase {
        case .sealed(let sealed):
            seal = sealed
        case .staging:
            throw ProjectPublicationError.pendingBundleNotReady
        case .published, .finished:
            throw ProjectPublicationError.transactionFinished
        }
        let attestation: FreshProjectPublicationAttestation? = try attestationHandoff.map {
            try FreshProjectPublicationAttestation(
                expectedBundle: seal.bundleIdentity,
                projectID: projectID,
                metadataSHA256: seal.metadataSHA256,
                receiptDigest: seal.receiptDigest,
                consumeVideoIntegrityHandoff: $0
            )
        }

        let destinationURL = try moveBundleIntoBase()
        phase = .published(url: destinationURL, seal: seal)
        try checkpointHandler(.renameComplete)
        try attestation?.publicationDidComplete(projectURL: destinationURL)
        phase = .finished(publishedURL: destinationURL)
        try? FileManager.default.removeItem(at: envelopeURL)
        try checkpointHandler(.cleanupComplete)
        return (destinationURL, attestation)
    }

    // FileManager.moveItem won't do non-clobbering directory renames, so use Darwin renamex_np directly;
    // non-APFS drives and network shares throw ENOTSUP, better to fail loudly than fake atomicity
    private func moveBundleIntoBase() throws -> URL {
        for attempt in 0..<Self.maximumLeafAttempts {
            let candidate = Self.candidateURL(in: baseURL, title: title, attempt: attempt)
            let result = bundleURL.path.withCString { src in
                candidate.path.withCString { dst in
                    Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY))
                }
            }
            if result == 0 {
                return candidate
            }
            let code = errno
            if code == EEXIST { continue }
            if code == EXDEV { throw ProjectPublicationError.crossVolumePublication }
            if code == ENOTSUP { throw ProjectPublicationError.exclusiveRenameUnavailable }
            throw Self.posixError(code)
        }
        throw ProjectPublicationError.projectNameExhausted
    }
}

public struct PublishedProjectCleanupFailure: Error, LocalizedError, Sendable {
    public let projectURL: URL
    public let underlyingError: any Error
    public var errorDescription: String? { "Project saved. Setup stopped." }
}

public struct InitialProjectPublicationBinding: Sendable {
    public let projectURL: URL
    public let projectID: UUID
    fileprivate let rootIdentity: FreshProjectPublicationAttestation.BundleIdentity
    fileprivate let metadataSHA256: String
    fileprivate let receiptDigest: String

    init(
        projectURL: URL,
        projectID: UUID,
        rootIdentity: FreshProjectPublicationAttestation.BundleIdentity,
        metadataSHA256: String,
        receiptDigest: String
    ) {
        self.projectURL = projectURL.standardizedFileURL
        self.projectID = projectID
        self.rootIdentity = rootIdentity
        self.metadataSHA256 = metadataSHA256
        self.receiptDigest = receiptDigest
    }

    func validate(projectURL: URL, projectRootDescriptor: Int32) throws {
        try ProjectPublicationTransaction.validateInitialPublicationBinding(
            self,
            projectURL: projectURL,
            projectRootDescriptor: projectRootDescriptor
        )
    }
}

public enum ProjectPublicationError: Error, LocalizedError, Equatable, Sendable {
    case unsafeProjectLibrary
    case unsafeTransactionContainer
    case unsafeTransactionEnvelope
    case unsafePendingBundle
    case unsupportedFilesystemEntry(String)
    case transactionIdentityChanged
    case pendingBundleChanged
    case pendingBundleEntryChanged(String)
    case pendingBundleNotReady
    case invalidInitialMetadata
    case invalidReadinessReceipt
    case publishedBundleIdentityChanged
    case crossVolumePublication
    case exclusiveRenameUnavailable
    case publicationBusy
    case projectNameExhausted
    case transactionFinished

    public var errorDescription: String? {
        switch self {
        case .unsafeProjectLibrary: "The project library is not private and safe."
        case .unsafeTransactionContainer: "The project transaction folder is not private and safe."
        case .unsafeTransactionEnvelope: "The pending project transaction is not private and safe."
        case .unsafePendingBundle: "The pending project bundle is not private and safe."
        case .unsupportedFilesystemEntry(let path): "The pending project contains an unsupported entry: \(path)"
        case .transactionIdentityChanged: "The pending project changed while it was being prepared."
        case .pendingBundleChanged: "The pending project changed after validation."
        case .pendingBundleEntryChanged(let path): "The pending project changed after validation: \(path)"
        case .pendingBundleNotReady: "The pending project has not passed publication validation."
        case .invalidInitialMetadata: "The pending project metadata is not a valid new project."
        case .invalidReadinessReceipt: "The pending project readiness receipt is invalid."
        case .publishedBundleIdentityChanged: "The published project does not match the validated pending project."
        case .crossVolumePublication: "The pending project is not on the project library volume."
        case .exclusiveRenameUnavailable: "This volume does not support safe exclusive project publication."
        case .publicationBusy: "Another EasySplat process is publishing a project."
        case .projectNameExhausted: "EasySplat could not allocate a unique project name."
        case .transactionFinished: "The project publication transaction is already finished."
        }
    }
}

public enum ProjectPublicationReconciliationEvent: Equatable, Sendable {
    case active(URL)
    case published(URL)
    case removedIncomplete(URL)
    case cleanedPublished(URL)
    case preserved(URL, reason: String)
}

private extension ProjectPublicationTransaction {
    struct ProjectDirectoryName {
        let readablePrefix: String
        let digest: String
        let requiresDigest: Bool
    }

    static func projectBundleLeaf(for title: String, attempt: Int) -> String {
        let name = projectDirectoryName(for: title)
        let stem: String
        if attempt == 0 {
            stem = name.requiresDigest ? "\(name.readablePrefix)-\(name.digest)" : name.readablePrefix
        } else if attempt == 1, !name.requiresDigest {
            stem = "\(name.readablePrefix)-\(name.digest)"
        } else {
            let counter = name.requiresDigest ? attempt + 1 : attempt
            stem = "\(name.readablePrefix)-\(name.digest)-\(counter)"
        }
        let leaf = stem + ".easysplatproj"
        precondition(leaf.utf8.count <= projectBundleLeafMaximumUTF8Bytes)
        return leaf
    }

    // APFS caps leaf names in UTF-8 bytes rather than UTF-16; scrub bad chars and hash so "Foo:Bar" and "Foo/Bar" dont collide
    static func projectDirectoryName(for title: String) -> ProjectDirectoryName {
        let normalizedTitle = title.precomposedStringWithCanonicalMapping
        var normalized = ""
        var pendingSpace = false
        for scalar in normalizedTitle.unicodeScalars {
            let bad = scalar == "/" || scalar == "\\" || scalar == ":"
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
            if bad {
                if !normalized.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                normalized.append(" ")
                pendingSpace = false
            }
            normalized.unicodeScalars.append(scalar)
        }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.first == "." { normalized.removeFirst() }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty { normalized = "Project" }

        let maxPrefixBytes = projectBundleLeafMaximumUTF8Bytes
            - ".easysplatproj".utf8.count
            - "-000000000000-999999".utf8.count
        var prefix = utf8Prefix(normalized, maximumBytes: maxPrefixBytes).trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix.isEmpty { prefix = "Project" }
        let normalizedBytes = Data(normalizedTitle.utf8)
        let digest = SHA256.hash(data: normalizedBytes).prefix(6).map { String(format: "%02x", $0) }.joined()
        return ProjectDirectoryName(
            readablePrefix: prefix,
            digest: digest,
            requiresDigest: Data(normalized.utf8) != normalizedBytes || Data(prefix.utf8) != Data(normalized.utf8)
        )
    }

    static func utf8Prefix(_ value: String, maximumBytes: Int) -> String {
        var result = ""
        var byteCount = 0
        for ch in value {
            let bytes = String(ch).utf8.count
            guard byteCount + bytes <= maximumBytes else { break }
            result.append(ch)
            byteCount += bytes
        }
        return result
    }

    static func canonicalExistingDirectoryURL(_ url: URL) throws -> URL {
        guard let resolved = realpath(url.path, nil) else { throw posixError(errno) }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    static func inputReceiptDigest(_ metadata: ProjectMetadata) -> String {
        struct DigestEnvelope: Encodable {
            let input: InputSpec
            let videoInputReceipts: [VideoInputReceipt]?
            let photoInputReceipts: [PhotoInputReceipt]?
            let photoSelectionReceipt: PhotoSelectionReceipt?
            let datasetPoseSeed: DatasetPoseSeedReceipt?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(DigestEnvelope(
            input: metadata.input,
            videoInputReceipts: metadata.videoInputReceipts,
            photoInputReceipts: metadata.photoInputReceipts,
            photoSelectionReceipt: metadata.photoSelectionReceipt,
            datasetPoseSeed: metadata.datasetPoseSeed
        ))) ?? Data()
        return sha256(data)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}
