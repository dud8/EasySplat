import Darwin
import Foundation

public enum BoundedFileReader {
    // FileHandle(forReadingFrom:) can block opening a pipe before we can inspect it.
    package static func openRegularFile(at url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BoundedFileReadError.cannotOpen(url.lastPathComponent, errno) }
        let info: stat
        do {
            info = try statDescriptor(fd, name: url.lastPathComponent)
        } catch {
            Darwin.close(fd)
            throw error
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw BoundedFileReadError.notBoundedRegularFile(url.lastPathComponent)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func isMissingFileError(_ error: Error) -> Bool {
        guard let error = error as? BoundedFileReadError,
              case .cannotOpen(_, let code) = error else {
            return false
        }
        return code == ENOENT
    }

    // true when the file is missing or not one we would read; false for i/o, permission and racing writes
    static func isSettledReadFailure(_ error: Error) -> Bool {
        switch error as? BoundedFileReadError {
        case .cannotOpen(_, let code): return code == ENOENT || code == ENOTDIR
        case .notBoundedRegularFile, .invalidLimit: return true
        case .cannotRead, .changedDuringRead, nil: return false
        }
    }

    static func isPermissionError(_ error: Error) -> Bool {
        switch error as? BoundedFileReadError {
        case .cannotOpen(_, let code), .cannotRead(_, let code):
            return code == EACCES || code == EPERM
        default:
            return false
        }
    }

    public static func readRegularFile(at url: URL, maximumBytes: Int) throws -> Data {
        try readRegularFile(
            at: url,
            maximumBytes: maximumBytes,
            shouldCancel: { false }
        )
    }

    static func readRegularFile(
        at url: URL,
        maximumBytes: Int,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> Data {
        try throwIfCancelled(shouldCancel)
        guard maximumBytes >= 0 else { throw BoundedFileReadError.invalidLimit }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw BoundedFileReadError.cannotOpen(url.lastPathComponent, errno)
        }
        defer { Darwin.close(descriptor) }

        let metadata = try statDescriptor(descriptor, name: url.lastPathComponent)
        guard (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_size >= 0,
              metadata.st_size <= off_t(maximumBytes) else {
            throw BoundedFileReadError.notBoundedRegularFile(url.lastPathComponent)
        }
        let initialSize = metadata.st_size
        var data = Data()
        data.reserveCapacity(Int(initialSize))
        var buffer = [UInt8](repeating: 0, count: min(1_048_575, Int(initialSize)) + 1)

        while true {
            try throwIfCancelled(shouldCancel)
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else {
                throw BoundedFileReadError.cannotRead(url.lastPathComponent, errno)
            }
            if count == 0 { break }
            guard data.count <= maximumBytes - count else {
                throw BoundedFileReadError.changedDuringRead(url.lastPathComponent)
            }
            data.append(buffer, count: count)
        }

        try throwIfCancelled(shouldCancel)
        var finalMetadata = stat()
        guard fstat(descriptor, &finalMetadata) == 0,
              (finalMetadata.st_mode & S_IFMT) == S_IFREG,
              finalMetadata.st_nlink == 1,
              finalMetadata.st_size == initialSize,
              finalMetadata.st_mtimespec.tv_sec == metadata.st_mtimespec.tv_sec,
              finalMetadata.st_mtimespec.tv_nsec == metadata.st_mtimespec.tv_nsec,
              data.count == Int(initialSize) else {
            throw BoundedFileReadError.changedDuringRead(url.lastPathComponent)
        }
        return data
    }

    // a failed fstat is an i/o error, not a verdict on the file
    private static func statDescriptor(_ descriptor: Int32, name: String) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw BoundedFileReadError.cannotRead(name, errno)
        }
        return info
    }

    private static func throwIfCancelled(
        _ shouldCancel: @escaping @Sendable () -> Bool
    ) throws {
        if shouldCancel() {
            throw CancellationError()
        }
    }

    public static func readRegularFileTail(
        at url: URL,
        maximumBytes: Int
    ) throws -> (data: Data, startsAtFileBeginning: Bool) {
        guard maximumBytes >= 0 else { throw BoundedFileReadError.invalidLimit }
        let descriptor = Darwin.open(
            url.path,
            O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else {
            throw BoundedFileReadError.cannotOpen(url.lastPathComponent, errno)
        }
        defer { Darwin.close(descriptor) }

        let metadata = try statDescriptor(descriptor, name: url.lastPathComponent)
        guard (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1,
              metadata.st_size >= 0 else {
            throw BoundedFileReadError.notBoundedRegularFile(url.lastPathComponent)
        }

        let initialSize = metadata.st_size
        let readLength = min(initialSize, off_t(maximumBytes))
        let offset = initialSize - readLength
        var data = Data(count: Int(readLength))
        var bytesRead = 0
        while bytesRead < data.count {
            let count = data.withUnsafeMutableBytes { bytes in
                Darwin.pread(
                    descriptor,
                    bytes.baseAddress?.advanced(by: bytesRead),
                    bytes.count - bytesRead,
                    offset + off_t(bytesRead)
                )
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                if count < 0 {
                    throw BoundedFileReadError.cannotRead(url.lastPathComponent, errno)
                }
                throw BoundedFileReadError.changedDuringRead(url.lastPathComponent)
            }
            bytesRead += count
        }

        var finalMetadata = stat()
        guard fstat(descriptor, &finalMetadata) == 0,
              (finalMetadata.st_mode & S_IFMT) == S_IFREG,
              finalMetadata.st_nlink == 1,
              finalMetadata.st_size == initialSize else {
            throw BoundedFileReadError.changedDuringRead(url.lastPathComponent)
        }
        return (data, offset == 0)
    }
}

private enum BoundedFileReadError: Error, LocalizedError {
    case invalidLimit
    case cannotOpen(String, Int32)
    case cannotRead(String, Int32)
    case notBoundedRegularFile(String)
    case changedDuringRead(String)

    var errorDescription: String? {
        switch self {
        case .invalidLimit:
            return "File read limit is invalid."
        case .cannotOpen(let name, _):
            return "Could not safely open \(name)."
        case .cannotRead(let name, _):
            return "Could not safely read \(name)."
        case .notBoundedRegularFile(let name):
            return "\(name) is not an ordinary file within the allowed size."
        case .changedDuringRead(let name):
            return "\(name) changed while it was being read."
        }
    }
}
