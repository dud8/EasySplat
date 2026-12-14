import CryptoKit
import Darwin
import Foundation

package enum ProjectRunLeaseError: Error, Equatable, LocalizedError {
    case alreadyRunning
    case unsafeProject
    case system(operation: String, code: Int32)

    package var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            return "This project is already being processed."
        case .unsafeProject:
            return "The selected project directory is not safe to process."
        case .system(let operation, let code):
            return "Could not \(operation) (POSIX \(code))."
        }
    }
}

package final class ProjectRunLease: @unchecked Sendable {
    private static let processClaims = ProcessClaimRegistry()

    private let stateLock = NSLock()
    private var projectDescriptor: Int32
    private var lockFileDescriptor: Int32
    private var activeLoans = 0
    private var releaseRequested = false
    private var invalidated = false
    private let projectPath: String
    private let claimKeys: [String]

    private init(
        projectDescriptor: Int32,
        lockFileDescriptor: Int32,
        projectPath: String,
        claimKeys: [String]
    ) {
        self.projectDescriptor = projectDescriptor
        self.lockFileDescriptor = lockFileDescriptor
        self.projectPath = projectPath
        self.claimKeys = claimKeys
    }

    deinit {
        release()
    }

    package static func acquire(projectURL: URL) throws -> ProjectRunLease {
        try acquire(projectURL: projectURL, registryURL: nil)
    }

    // A gallery hint only. A writer must still acquire the exclusive lease.
    package static func isLocked(at url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK | O_NONBLOCK)
        if fd < 0 { return errno == EAGAIN || errno == EWOULDBLOCK }
        Darwin.close(fd)
        return false
    }

    package static func acquire(projectURL: URL, registryURL: URL?) throws -> ProjectRunLease {
        try validateAbsoluteFileURL(projectURL)
        let projectPath = projectURL.path

        // BSD flock/O_EXLOCK tracks open file descriptions so same-process double opens can race,
        // and Finder duplicates can share odd path states; cover all three layers
        let fd = Darwin.open(
            projectPath,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
        )
        guard fd >= 0 else {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                throw ProjectRunLeaseError.alreadyRunning
            }
            throw mappedSystemError(operation: "lock the project for processing", code: errno)
        }
        var keepFD = false
        defer { if !keepFD { Darwin.close(fd) } }

        let rootStat = try validateDirectory(descriptor: fd, path: projectPath)
        let canonicalPath = projectURL.resolvingSymlinksInPath().standardizedFileURL.path
        let claimKeys = Array(Set([
            "path:\(canonicalPath)",
            "inode:\(rootStat.st_dev):\(rootStat.st_ino)",
        ]))
        try processClaims.claim(claimKeys)
        var keepClaims = false
        defer { if !keepClaims { processClaims.release(claimKeys) } }

        var lockFD: Int32 = -1
        if let registryURL {
            try validateAbsoluteFileURL(registryURL)
            lockFD = try openRegistryLockFile(registryURL: registryURL, key: canonicalPath)
        }
        keepFD = true
        keepClaims = true
        return ProjectRunLease(
            projectDescriptor: fd,
            lockFileDescriptor: lockFD,
            projectPath: projectPath,
            claimKeys: claimKeys
        )
    }

    package static func defaultRegistryURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw ProjectRunLeaseError.system(operation: "locate the processing-lock registry", code: ENOENT)
        }
        do {
            try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        } catch {
            throw ProjectRunLeaseError.system(operation: "prepare the processing-lock registry", code: posixCode(from: error))
        }
        return appSupport.appendingPathComponent(".easysplat-run-leases", isDirectory: true)
    }

    package func revalidateProjectRoot() throws {
        try stateLock.withLock {
            guard !invalidated, !releaseRequested, projectDescriptor >= 0 else {
                throw ProjectRunLeaseError.unsafeProject
            }
            do {
                _ = try Self.validateDirectory(descriptor: projectDescriptor, path: projectPath)
            } catch {
                invalidated = true
                throw error
            }
        }
    }

    package func withLockedProjectRootDescriptor<Result>(
        _ operation: (Int32) throws -> Result
    ) throws -> Result {
        try stateLock.withLock {
            let dup = try duplicateValidatedDescriptorLocked()
            defer { Darwin.close(dup) }
            let result = try operation(dup)
            do {
                _ = try Self.validateDirectory(descriptor: projectDescriptor, path: projectPath)
            } catch {
                invalidated = true
                throw error
            }
            return result
        }
    }

    // drop stateLock before running operation since publication locks block and can deadlock cancel checks
    package func withValidatedProjectRootDescriptor<Result>(
        _ operation: (Int32) throws -> Result
    ) throws -> Result {
        let dup = try stateLock.withLock { () -> Int32 in
            let descriptor = try duplicateValidatedDescriptorLocked()
            activeLoans += 1
            return descriptor
        }

        let opResult = Swift.Result { try operation(dup) }
        let (validationError, fdsToClose) = stateLock.withLock { () -> (Error?, (Int32, Int32)?) in
            var err: Error?
            if invalidated {
                err = ProjectRunLeaseError.unsafeProject
            } else {
                do {
                    _ = try Self.validateDirectory(descriptor: projectDescriptor, path: projectPath)
                } catch {
                    invalidated = true
                    err = error
                }
            }
            activeLoans -= 1
            return (err, detachIfReleasableLocked())
        }
        Darwin.close(dup)
        finishClose(fdsToClose)
        if let validationError { throw validationError }
        return try opResult.get()
    }

    package func release() {
        let fds = stateLock.withLock { () -> (Int32, Int32)? in
            releaseRequested = true
            return detachIfReleasableLocked()
        }
        finishClose(fds)
    }

    private func duplicateValidatedDescriptorLocked() throws -> Int32 {
        guard !invalidated, !releaseRequested, projectDescriptor >= 0 else {
            throw ProjectRunLeaseError.unsafeProject
        }
        do {
            _ = try Self.validateDirectory(descriptor: projectDescriptor, path: projectPath)
        } catch {
            invalidated = true
            throw error
        }
        let dup = Darwin.fcntl(projectDescriptor, F_DUPFD_CLOEXEC, 0)
        guard dup >= 0 else {
            throw ProjectRunLeaseError.system(operation: "duplicate the locked project root", code: errno)
        }
        return dup
    }

    private func detachIfReleasableLocked() -> (Int32, Int32)? {
        guard releaseRequested, activeLoans == 0, projectDescriptor >= 0 else { return nil }
        let fds = (projectDescriptor, lockFileDescriptor)
        projectDescriptor = -1
        lockFileDescriptor = -1
        return fds
    }

    private func finishClose(_ fds: (Int32, Int32)?) {
        guard let (projFD, lockFD) = fds else { return }
        Self.processClaims.release(claimKeys)
        if lockFD >= 0 { Darwin.close(lockFD) }
        if projFD >= 0 { Darwin.close(projFD) }
    }

    private static func validateAbsoluteFileURL(_ url: URL) throws {
        let path = url.path
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard url.isFileURL,
              path.hasPrefix("/"),
              !path.contains("\0"),
              components.first?.isEmpty == true,
              components.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ProjectRunLeaseError.unsafeProject
        }
    }

    // fstat vs lstat check in case somebody drags the .easysplatproj to Trash mid-run
    @discardableResult
    private static func validateDirectory(descriptor: Int32, path: String) throws -> stat {
        var opened = stat()
        guard Darwin.fstat(descriptor, &opened) == 0 else {
            throw ProjectRunLeaseError.system(operation: "inspect the locked project", code: errno)
        }
        var named = stat()
        guard Darwin.lstat(path, &named) == 0 else {
            if [ENOENT, ELOOP, ENOTDIR, EISDIR, EACCES, EPERM].contains(errno) {
                throw ProjectRunLeaseError.unsafeProject
            }
            throw ProjectRunLeaseError.system(operation: "revalidate the processing lease", code: errno)
        }
        guard (opened.st_mode & S_IFMT) == S_IFDIR,
              (named.st_mode & S_IFMT) == S_IFDIR,
              opened.st_dev == named.st_dev,
              opened.st_ino == named.st_ino,
              opened.st_uid == geteuid(),
              named.st_uid == geteuid() else {
            throw ProjectRunLeaseError.unsafeProject
        }
        return opened
    }

    private static func openRegistryLockFile(registryURL: URL, key: String) throws -> Int32 {
        do {
            try FileManager.default.createDirectory(at: registryURL, withIntermediateDirectories: true)
        } catch {
            throw ProjectRunLeaseError.system(operation: "create the processing-lock registry", code: posixCode(from: error))
        }
        let digest = SHA256.hash(data: Data("EasySplat project run lease v1\0\(key)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let lockURL = registryURL.appendingPathComponent("\(digest).lock")
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, 0o600)
        guard fd >= 0 else {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                throw ProjectRunLeaseError.alreadyRunning
            }
            throw mappedSystemError(operation: "open the project processing lock", code: errno)
        }
        return fd
    }

    private static func mappedSystemError(operation: String, code: Int32) -> Error {
        switch code {
        case ELOOP, ENOTDIR, EISDIR, EACCES, EPERM, ENOTSUP, EOPNOTSUPP:
            return ProjectRunLeaseError.unsafeProject
        default:
            return ProjectRunLeaseError.system(operation: operation, code: code)
        }
    }

    private static func posixCode(from error: Error) -> Int32 {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return Int32(clamping: nsError.code) }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain {
            return Int32(clamping: underlying.code)
        }
        return EIO
    }
}

private final class ProcessClaimRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var claims: Set<String> = []

    func claim(_ requested: [String]) throws {
        try lock.withLock {
            guard claims.isDisjoint(with: requested) else {
                throw ProjectRunLeaseError.alreadyRunning
            }
            claims.formUnion(requested)
        }
    }

    func release(_ released: [String]) {
        lock.withLock { claims.subtract(released) }
    }
}
