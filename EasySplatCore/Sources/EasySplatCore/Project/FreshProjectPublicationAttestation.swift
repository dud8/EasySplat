import CryptoKit
import Darwin
import Foundation

public enum FreshProjectPublicationAttestationError: Error, Equatable, Sendable {
    case alreadyConsumed
    case discarded
    case projectURLMismatch
    case projectIdentityChanged
    case metadataChanged
    case receiptChanged
    case filesystemChanged
}

public struct FreshProjectPublication {
    public let projectURL: URL
    public let attestation: FreshProjectPublicationAttestation
}

public final class FreshProjectPublicationAttestation {
    struct BundleIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let owner: UInt32
        let permissions: UInt16

        func matches(_ status: stat) -> Bool {
            status.st_mode & S_IFMT == S_IFDIR
                && UInt64(bitPattern: Int64(status.st_dev)) == device
                && UInt64(status.st_ino) == inode
                && status.st_uid == owner
                && UInt16(status.st_mode & mode_t(0o7777)) == permissions
        }
    }

    private enum State: Equatable {
        case prepared, published, consuming, consumed, discarded
    }

    private let lock = NSLock()
    private var expectedProjectURL: URL?
    private let expectedBundle: BundleIdentity
    private let expectedProjectID: UUID
    private let expectedMetadataSHA256: String
    private let expectedReceiptDigest: String
    private var state: State = .prepared

    init(
        expectedBundle: BundleIdentity,
        projectID: UUID,
        metadataSHA256: String,
        receiptDigest: String,
        consumeVideoIntegrityHandoff: (() throws -> Void)?
    ) throws {
        try consumeVideoIntegrityHandoff?()
        self.expectedBundle = expectedBundle
        self.expectedProjectID = projectID
        self.expectedMetadataSHA256 = metadataSHA256
        self.expectedReceiptDigest = receiptDigest
    }

    func publicationDidComplete(projectURL: URL) throws {
        try lock.withLock {
            guard state == .prepared else {
                throw FreshProjectPublicationAttestationError.discarded
            }
            var st = stat()
            guard Darwin.lstat(projectURL.path, &st) == 0, expectedBundle.matches(st) else {
                throw FreshProjectPublicationAttestationError.projectIdentityChanged
            }
            expectedProjectURL = projectURL.standardizedFileURL
            state = .published
        }
    }

    func projectRunLeaseDidAcquire() throws {
        try lock.withLock {
            guard state == .published, let projectURL = expectedProjectURL else {
                throw state == .consumed || state == .consuming
                    ? FreshProjectPublicationAttestationError.alreadyConsumed
                    : FreshProjectPublicationAttestationError.discarded
            }
            var st = stat()
            guard Darwin.lstat(projectURL.path, &st) == 0, expectedBundle.matches(st) else {
                throw FreshProjectPublicationAttestationError.projectIdentityChanged
            }
        }
    }

    func consume(projectURL: URL, metadata: ProjectMetadata) throws {
        try lock.withLock {
            switch state {
            case .published: break
            case .consuming, .consumed: throw FreshProjectPublicationAttestationError.alreadyConsumed
            case .prepared, .discarded: throw FreshProjectPublicationAttestationError.discarded
            }
            guard let expectedURL = expectedProjectURL,
                  projectURL.standardizedFileURL.path == expectedURL.path else {
                throw FreshProjectPublicationAttestationError.projectURLMismatch
            }
            var st = stat()
            guard Darwin.lstat(expectedURL.path, &st) == 0, expectedBundle.matches(st) else {
                throw FreshProjectPublicationAttestationError.projectIdentityChanged
            }
            let metadataURL = ProjectPaths(root: expectedURL).metadataURL
            guard let data = try? BoundedFileReader.readRegularFile(at: metadataURL, maximumBytes: 8 * 1_024 * 1_024),
                  sha256(data) == expectedMetadataSHA256 else {
                throw FreshProjectPublicationAttestationError.metadataChanged
            }
            guard metadata.id == expectedProjectID,
                  ProjectPublicationTransaction.receiptDigestForFreshAttestation(metadata) == expectedReceiptDigest else {
                throw FreshProjectPublicationAttestationError.receiptChanged
            }
            state = .consuming
        }
    }

    func completeConsumption() throws {
        try lock.withLock {
            switch state {
            case .consuming:
                state = .consumed
            case .consumed:
                throw FreshProjectPublicationAttestationError.alreadyConsumed
            case .prepared, .published, .discarded:
                throw FreshProjectPublicationAttestationError.discarded
            }
        }
    }

    public func discard() {
        lock.withLock {
            state = .discarded
        }
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
