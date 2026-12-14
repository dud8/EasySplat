import Darwin
import Foundation

enum ColmapTextFileLimits {
    static let cameras = 16 * 1_024 * 1_024
    static let images = 2 * 1_024 * 1_024 * 1_024
    static let points = 2 * 1_024 * 1_024 * 1_024
    static let maximumLine = 64 * 1_024 * 1_024
}

final class BoundedUTF8LineReader {
    struct Line: Sendable, Equatable {
        enum Terminator: Sendable, Equatable {
            case lf
            case crlf
            case endOfFile
        }

        let number: Int
        let text: String
        let terminator: Terminator
    }

    enum Error: Swift.Error, LocalizedError, Equatable {
        case invalidLimit
        case cannotOpen(String, Int32)
        case cannotRead(String, Int32)
        case notBoundedRegularFile(String)
        case changedDuringRead(String)
        case invalidUTF8(String)
        case lineTooLong(String)

        var errorDescription: String? {
            switch self {
            case .invalidLimit: "File read limit is invalid."
            case .cannotOpen(let name, _): "Could not safely open \(name)."
            case .cannotRead(let name, _): "Could not safely read \(name)."
            case .notBoundedRegularFile(let name): "\(name) is not an ordinary file within the allowed size."
            case .changedDuringRead(let name): "\(name) changed while it was being read."
            case .invalidUTF8(let name): "\(name) contains invalid UTF-8."
            case .lineTooLong(let name): "\(name) contains a line larger than the allowed size."
            }
        }
    }

    private let url: URL
    private let descriptor: Int32
    private let initialSize: off_t
    private let initialDevice: dev_t
    private let initialInode: ino_t
    private let maximumLineBytes: Int
    private var readBuffer: [UInt8]
    private var readBufferCount = 0
    private var readBufferIndex = 0
    private var lineBuffer: [UInt8] = []
    private var bytesRead: off_t = 0
    private var lineNumber = 0
    private var reachedEnd = false

    init(
        at url: URL,
        maximumBytes: Int,
        maximumLineBytes: Int = 64 * 1_024 * 1_024,
        readChunkBytes: Int = 64 * 1_024
    ) throws {
        guard maximumBytes >= 0, maximumLineBytes >= 0, (1...(1_024 * 1_024)).contains(readChunkBytes) else {
            throw Error.invalidLimit
        }
        self.url = url
        self.maximumLineBytes = min(maximumLineBytes, maximumBytes)

        var fd: Int32 = -1
        while true {
            fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd < 0 && errno == EINTR { continue }
            guard fd >= 0 else { throw Error.cannotOpen(url.lastPathComponent, errno) }
            break
        }
        self.descriptor = fd
        do {
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0 else { throw Error.cannotRead(url.lastPathComponent, errno) }
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1, st.st_size >= 0, st.st_size <= off_t(maximumBytes) else {
                throw Error.notBoundedRegularFile(url.lastPathComponent)
            }
            initialSize = st.st_size
            initialDevice = st.st_dev
            initialInode = st.st_ino
            readBuffer = [UInt8](repeating: 0, count: readChunkBytes)
            lineBuffer.reserveCapacity(min(readChunkBytes, self.maximumLineBytes, Int(st.st_size)))
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    deinit {
        Darwin.close(descriptor)
    }

    func next(checkCancellation: () throws -> Void = {}) throws -> Line? {
        guard !reachedEnd else { return nil }
        while true {
            try checkCancellation()
            if readBufferIndex < readBufferCount {
                let newlineIndex = readBuffer[readBufferIndex..<readBufferCount].firstIndex(of: 0x0A)
                let fragmentEnd = newlineIndex ?? readBufferCount
                let slice = readBuffer[readBufferIndex..<fragmentEnd]
                guard slice.count <= maximumLineBytes - lineBuffer.count else {
                    throw Error.lineTooLong(url.lastPathComponent)
                }
                lineBuffer.append(contentsOf: slice)
                readBufferIndex = fragmentEnd
                if newlineIndex != nil {
                    readBufferIndex += 1
                    return try finishLine(hasTerminator: true)
                }
                continue
            }

            let count = try refill()
            if count > 0 { continue }

            reachedEnd = true
            var final = stat()
            guard Darwin.fstat(descriptor, &final) == 0,
                  final.st_dev == initialDevice, final.st_ino == initialInode,
                  final.st_size == initialSize, bytesRead == initialSize else {
                throw Error.changedDuringRead(url.lastPathComponent)
            }
            guard !lineBuffer.isEmpty else { return nil }
            return try finishLine(hasTerminator: false)
        }
    }

    private func refill() throws -> Int {
        while true {
            let count = readBuffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw Error.cannotRead(url.lastPathComponent, errno) }
            guard bytesRead <= initialSize - off_t(count) else {
                throw Error.changedDuringRead(url.lastPathComponent)
            }
            bytesRead += off_t(count)
            readBufferCount = count
            readBufferIndex = 0
            return count
        }
    }

    private func finishLine(hasTerminator: Bool) throws -> Line {
        let hasCR = hasTerminator && lineBuffer.last == 0x0D
        let content = hasCR ? lineBuffer.dropLast() : lineBuffer[...]
        guard let text = String(bytes: content, encoding: .utf8) else {
            throw Error.invalidUTF8(url.lastPathComponent)
        }
        lineBuffer.removeAll(keepingCapacity: true)
        lineNumber += 1
        let terminator: Line.Terminator = hasCR ? .crlf : (hasTerminator ? .lf : .endOfFile)
        return Line(number: lineNumber, text: text, terminator: terminator)
    }
}

final class BufferedUTF8LineWriter {
    enum Error: Swift.Error, LocalizedError, Equatable {
        case invalidCapacity
        case cannotCreate(String, Int32)
        case cannotWrite(String, Int32)
        case notOrdinaryFile(String)
        case changedDuringWrite(String)
        case alreadyFinished

        var errorDescription: String? {
            switch self {
            case .invalidCapacity: "File write buffer size is invalid."
            case .cannotCreate(let name, _): "Could not safely create \(name)."
            case .cannotWrite(let name, _): "Could not safely write \(name)."
            case .notOrdinaryFile(let name): "\(name) is not a fresh ordinary file."
            case .changedDuringWrite(let name): "\(name) changed while it was being written."
            case .alreadyFinished: "The text output has already been finished."
            }
        }
    }

    private enum State {
        case open(descriptor: Int32)
        case finished
    }

    private let url: URL
    private let capacity: Int
    private var state: State
    private var buffer = Data()
    private var bytesWritten: off_t = 0

    init(at url: URL, capacity: Int = 256 * 1_024) throws {
        guard (1...(16 * 1_024 * 1_024)).contains(capacity) else { throw Error.invalidCapacity }
        self.url = url
        self.capacity = capacity

        var fd: Int32 = -1
        while true {
            fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
            if fd < 0 && errno == EINTR { continue }
            guard fd >= 0 else { throw Error.cannotCreate(url.lastPathComponent, errno) }
            break
        }
        self.state = .open(descriptor: fd)
        buffer.reserveCapacity(capacity)
    }

    deinit {
        if case .open(let descriptor) = state { _ = Darwin.close(descriptor) }
    }

    func write(_ line: BoundedUTF8LineReader.Line) throws {
        try append(line.text[...])
        try write(line.terminator)
    }

    func write(fragment: Substring) throws { try append(fragment) }
    func write(fragment: String) throws { try append(fragment[...]) }

    func write(
        text: String,
        tokenRanges: [Range<String.Index>],
        replacements: [Int: String],
        terminator: BoundedUTF8LineReader.Line.Terminator
    ) throws {
        var cursor = text.startIndex
        for index in tokenRanges.indices {
            guard let replacement = replacements[index] else { continue }
            let range = tokenRanges[index]
            try append(text[cursor..<range.lowerBound])
            try append(replacement[...])
            cursor = range.upperBound
        }
        try append(text[cursor...])
        try write(terminator)
    }

    func write(_ terminator: BoundedUTF8LineReader.Line.Terminator) throws {
        _ = try requireOpen()
        switch terminator {
        case .lf: try append(byte: 0x0A)
        case .crlf:
            try append(byte: 0x0D)
            try append(byte: 0x0A)
        case .endOfFile: return
        }
    }

    func finish() throws {
        guard case .open(let descriptor) = state else { return }
        do {
            try flush()
            while Darwin.fsync(descriptor) != 0 {
                if errno == EINTR { continue }
                throw Error.cannotWrite(url.lastPathComponent, errno)
            }
            state = .finished
            guard Darwin.close(descriptor) == 0 else { throw Error.cannotWrite(url.lastPathComponent, errno) }
        } catch {
            if case .open(let openFD) = state {
                _ = Darwin.close(openFD)
                state = .finished
            }
            throw error
        }
    }

    private func append(_ text: Substring) throws {
        _ = try requireOpen()
        let utf8 = text.utf8
        var cursor = utf8.startIndex
        while cursor < utf8.endIndex {
            if buffer.count == capacity { try flush() }
            let end = utf8.index(cursor, offsetBy: capacity - buffer.count, limitedBy: utf8.endIndex) ?? utf8.endIndex
            buffer.append(contentsOf: utf8[cursor..<end])
            cursor = end
        }
    }

    private func append(byte: UInt8) throws {
        _ = try requireOpen()
        if buffer.count == capacity { try flush() }
        buffer.append(byte)
    }

    private func requireOpen() throws -> Int32 {
        guard case .open(let descriptor) = state else { throw Error.alreadyFinished }
        return descriptor
    }

    private func flush() throws {
        let descriptor = try requireOpen()
        guard !buffer.isEmpty else { return }
        var offset = 0
        try buffer.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Error.cannotWrite(url.lastPathComponent, count < 0 ? errno : EIO) }
                offset += count
                bytesWritten += off_t(count)
            }
        }
        buffer.removeAll(keepingCapacity: true)
    }
}
