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

    private struct Descriptors {
        let project: Int32
        let lockFile: Int32?
    }

    private enum State {
        case open(descriptors: Descriptors, activeLoans: Int, invalidated: Bool)
        case draining(descriptors: Descriptors, activeLoans: Int, invalidated: Bool)
        case closed
    }

    private let stateLock = NSLock()
    private var state: State
    private let projectPath: String
    private let claimKeys: [String]

    private init(
        projectDescriptor: Int32,
        lockFileDescriptor: Int32?,
        projectPath: String,
        claimKeys: [String]
    ) {
        self.state = .open(
            descriptors: Descriptors(project: projectDescriptor, lockFile: lockFileDescriptor),
            activeLoans: 0,
            invalidated: false
        )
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

        var lockFD: Int32?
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
            guard case .open(let descriptors, let activeLoans, false) = state else {
                throw ProjectRunLeaseError.unsafeProject
            }
            do {
                _ = try Self.validateDirectory(descriptor: descriptors.project, path: projectPath)
            } catch {
                state = .open(descriptors: descriptors, activeLoans: activeLoans, invalidated: true)
                throw error
            }
        }
    }

    package func withLockedProjectRootDescriptor<Result>(
        _ operation: (Int32) throws -> Result
    ) throws -> Result {
        try stateLock.withLock {
            let (descriptors, activeLoans, dup) = try duplicateValidatedDescriptorLocked()
            defer { Darwin.close(dup) }
            let result = try operation(dup)
            do {
                _ = try Self.validateDirectory(descriptor: descriptors.project, path: projectPath)
            } catch {
                state = .open(descriptors: descriptors, activeLoans: activeLoans, invalidated: true)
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
            let (descriptors, activeLoans, descriptor) = try duplicateValidatedDescriptorLocked()
            state = .open(descriptors: descriptors, activeLoans: activeLoans + 1, invalidated: false)
            return descriptor
        }

        let opResult = Swift.Result { try operation(dup) }
        let (validationError, toClose) = stateLock.withLock { () -> (Error?, Descriptors?) in
            switch state {
            case .open(let descriptors, let activeLoans, let invalidated):
                let nextLoans = activeLoans - 1
                if invalidated {
                    state = .open(descriptors: descriptors, activeLoans: nextLoans, invalidated: true)
                    return (ProjectRunLeaseError.unsafeProject, nil)
                }
                do {
                    _ = try Self.validateDirectory(descriptor: descriptors.project, path: projectPath)
                    state = .open(descriptors: descriptors, activeLoans: nextLoans, invalidated: false)
                    return (nil, nil)
                } catch {
                    state = .open(descriptors: descriptors, activeLoans: nextLoans, invalidated: true)
                    return (error, nil)
                }
            case .draining(let descriptors, let activeLoans, let invalidated):
                let nextLoans = activeLoans - 1
                let err: Error?
                var nextInvalidated = invalidated
                if invalidated {
                    err = ProjectRunLeaseError.unsafeProject
                } else {
                    do {
                        _ = try Self.validateDirectory(descriptor: descriptors.project, path: projectPath)
                        err = nil
                    } catch {
                        nextInvalidated = true
                        err = error
                    }
                }
                if nextLoans == 0 {
                    state = .closed
                    return (err, descriptors)
                }
                state = .draining(descriptors: descriptors, activeLoans: nextLoans, invalidated: nextInvalidated)
                return (err, nil)
            case .closed:
                return (ProjectRunLeaseError.unsafeProject, nil)
            }
        }
        Darwin.close(dup)
        finishClose(toClose)
        if let validationError { throw validationError }
        return try opResult.get()
    }

    package func release() {
        let toClose = stateLock.withLock { () -> Descriptors? in
            switch state {
            case .open(let descriptors, let activeLoans, let invalidated):
                if activeLoans == 0 {
                    state = .closed
                    return descriptors
                }
                state = .draining(descriptors: descriptors, activeLoans: activeLoans, invalidated: invalidated)
                return nil
            case .draining, .closed:
                return nil
            }
        }
        finishClose(toClose)
    }

    private func duplicateValidatedDescriptorLocked() throws -> (Descriptors, Int, Int32) {
        guard case .open(let descriptors, let activeLoans, false) = state else {
            throw ProjectRunLeaseError.unsafeProject
        }
        do {
            _ = try Self.validateDirectory(descriptor: descriptors.project, path: projectPath)
        } catch {
            state = .open(descriptors: descriptors, activeLoans: activeLoans, invalidated: true)
            throw error
        }
        let dup = Darwin.fcntl(descriptors.project, F_DUPFD_CLOEXEC, 0)
        guard dup >= 0 else {
            throw ProjectRunLeaseError.system(operation: "duplicate the locked project root", code: errno)
        }
        return (descriptors, activeLoans, dup)
    }

    private func finishClose(_ descriptors: Descriptors?) {
        guard let descriptors else { return }
        Self.processClaims.release(claimKeys)
        if let lockFD = descriptors.lockFile { Darwin.close(lockFD) }
        Darwin.close(descriptors.project)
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
