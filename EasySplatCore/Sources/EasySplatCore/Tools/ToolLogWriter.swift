import Darwin
import Foundation

enum SecureLogFileHandle {
    private enum OpenError: Error {
        case cannotOpen(Int32)
        case notRegularFile
    }

    static func openForAppending(at url: URL) throws -> FileHandle {
        try open(at: url, append: true, truncate: false)
    }

    static func openForReplacing(at url: URL) throws -> FileHandle {
        try open(at: url, append: true, truncate: true)
    }

    private static func open(at url: URL, append: Bool, truncate: Bool) throws -> FileHandle {
        let accessFlags = append ? O_APPEND : 0
        let descriptor = Darwin.open(
            url.path,
            O_WRONLY | accessFlags | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else { throw OpenError.cannotOpen(errno) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_nlink == 1 else {
            Darwin.close(descriptor)
            throw OpenError.notRegularFile
        }
        if truncate, ftruncate(descriptor, 0) != 0 {
            let code = errno
            Darwin.close(descriptor)
            throw OpenError.cannotOpen(code)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

final class ToolLogWriter: @unchecked Sendable {
    static func commandLine(_ executable: URL, _ arguments: [String]) -> String {
        ([executable.path] + arguments).map { value in
            value.hasPrefix("/") || value.contains(where: \.isWhitespace) ? value.debugDescription : value
        }.joined(separator: " ")
    }

    private static let timestampLock = NSLock()
    private nonisolated(unsafe) static let timestampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func timestamp() -> String {
        timestampLock.lock()
        defer { timestampLock.unlock() }
        return timestampFormatter.string(from: Date())
    }

    private let fileURL: URL
    private let toolName: String
    private let lock = NSLock()
    private var handle: FileHandle?
    private var lastLineByStream: [String: String] = [:]

    init(fileURL: URL, toolName: String) {
        self.fileURL = fileURL
        self.toolName = toolName
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let opened = try? SecureLogFileHandle.openForAppending(at: fileURL)
        self.handle = opened
        if self.handle == nil {
            FileHandle.standardError.write(Data("ToolLogWriter[\(toolName)]: failed to open log at \(fileURL.path)\n".utf8))
        }
    }

    deinit {
        try? handle?.close()
    }

    func beginSection(title: String, metadata: [String: String] = [:]) {
        let now = Self.timestamp()
        var lines: [String] = []
        lines.append("")
        lines.append("=== \(now) \(toolName) \(title) ===")
        for (key, value) in metadata.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        write(lines.joined(separator: "\n") + "\n")
    }

    func append(stream: String, line: String) {
        let cleaned = Self.stripAnsi(from: line)
        guard !cleaned.isEmpty else { return }

        lock.lock()
        if lastLineByStream[stream] == cleaned {
            lock.unlock()
            return
        }
        lastLineByStream[stream] = cleaned
        lock.unlock()

        let now = Self.timestamp()
        write("[\(now)][\(stream)] \(cleaned)\n")
    }

    private func write(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            if Self.isFatalWriteError(error) {
                try? handle.close()
                self.handle = nil
            }
            return
        }
    }

    private static func isFatalWriteError(_ error: Error) -> Bool {
        let nsError = error as NSError
        let posixCode: POSIXErrorCode?
        if nsError.domain == NSPOSIXErrorDomain {
            posixCode = POSIXErrorCode(rawValue: Int32(nsError.code))
        } else if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
                  underlying.domain == NSPOSIXErrorDomain {
            posixCode = POSIXErrorCode(rawValue: Int32(underlying.code))
        } else if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return true
        } else {
            posixCode = nil
        }
        guard let posixCode else { return false }
        switch posixCode {
        case .ENOSPC, .EIO, .EBADF, .EPIPE, .EROFS, .EFBIG, .EDQUOT:
            return true
        default:
            return false
        }
    }

    private static func stripAnsi(from text: String) -> String {
        let scalars = text.unicodeScalars
        var output: [UnicodeScalar] = []
        output.reserveCapacity(scalars.count)

        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar.value == 0x1B {
                scalars.formIndex(after: &index)
                if index < scalars.endIndex {
                    let intro = scalars[index].value
                    if intro == 0x5B {
                        scalars.formIndex(after: &index)
                        while index < scalars.endIndex {
                            let v = scalars[index].value
                            scalars.formIndex(after: &index)
                            if v >= 0x40 && v <= 0x7E { break }
                        }
                    } else if intro == 0x5D {
                        scalars.formIndex(after: &index)
                        while index < scalars.endIndex {
                            let v = scalars[index].value
                            scalars.formIndex(after: &index)
                            if v == 0x07 || v == 0x9C { break }
                            if v == 0x1B, index < scalars.endIndex, scalars[index].value == 0x5C {
                                scalars.formIndex(after: &index)
                                break
                            }
                        }
                    }
                }
                continue
            }

            if scalar.value == 9 || (scalar.value >= 32 && scalar.value != 127) {
                output.append(scalar)
            }
            scalars.formIndex(after: &index)
        }

        return String(String.UnicodeScalarView(output)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
