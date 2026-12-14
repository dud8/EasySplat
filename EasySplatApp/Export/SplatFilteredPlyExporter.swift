import CryptoKit
import Darwin
import EasySplatCore
import Foundation
import MetalSplatter

protocol SplatRowSelection: Sendable {
    var totalCount: Int { get }
    var count: Int { get }
    func contains(_ row: Int) -> Bool
}

extension SplatSelection: SplatRowSelection {}

enum SplatPlyExportError: LocalizedError, Equatable, Sendable {
    case unsupportedLayout(String)
    case sizeMismatch
    case selectionMismatch
    case sourceChanged
    case readFailed
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedLayout(let detail):
            "The splat file has a layout EasySplat can’t filter: \(detail)."
        case .sizeMismatch:
            "The splat file is truncated or has extra bytes after its last splat."
        case .selectionMismatch:
            "The cleanup was computed for a different splat file."
        case .sourceChanged:
            "The splat file changed while EasySplat was exporting it."
        case .readFailed:
            "EasySplat couldn’t read the splat file."
        case .writeFailed:
            "EasySplat couldn’t write the exported splat."
        }
    }
}

struct SplatPlyLayout: Equatable, Sendable {
    static let maximumHeaderBytes = 64 * 1024

    let header: Data
    let vertexCount: Int
    let rowStride: Int
    let vertexLineRange: Range<Int>

    var bodyByteCount: Int { vertexCount * rowStride }
    var fileByteCount: Int { header.count + bodyByteCount }

    private static let scalarSizes: [String: Int] = [
        "char": 1, "int8": 1, "uchar": 1, "uint8": 1,
        "short": 2, "int16": 2, "ushort": 2, "uint16": 2,
        "int": 4, "int32": 4, "uint": 4, "uint32": 4, "float": 4, "float32": 4,
        "double": 8, "float64": 8,
    ]

    static func parse(prefix: Data) throws -> SplatPlyLayout {
        let endings = [Data("\nend_header\n".utf8), Data("\r\nend_header\r\n".utf8)]
        let searchable = prefix.prefix(maximumHeaderBytes)
        guard let end = endings.compactMap({ searchable.range(of: $0)?.upperBound }).min() else {
            throw SplatPlyExportError.unsupportedLayout("no header end")
        }
        let header = Data(searchable[searchable.startIndex..<end])
        guard let text = String(data: header, encoding: .ascii) else {
            throw SplatPlyExportError.unsupportedLayout("header is not plain text")
        }
        func stripped(_ raw: Substring) throws -> Substring {
            let body = raw.hasSuffix("\r") ? raw.dropLast() : raw
            guard !body.contains("\r") else {
                throw SplatPlyExportError.unsupportedLayout("header is not plain text")
            }
            return body
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.last == "" else {
            throw SplatPlyExportError.unsupportedLayout("header is not terminated")
        }
        lines.removeLast()
        guard lines.count >= 4, try stripped(lines[0]) == "ply" else {
            throw SplatPlyExportError.unsupportedLayout("not a PLY file")
        }
        guard try stripped(lines[1]).split(separator: " ") == ["format", "binary_little_endian", "1.0"] else {
            throw SplatPlyExportError.unsupportedLayout("not binary little endian")
        }
        guard try stripped(lines[lines.count - 1]) == "end_header" else {
            throw SplatPlyExportError.unsupportedLayout("header is not terminated")
        }

        var vertexCount: Int?
        var vertexLineRange: Range<Int>?
        var stride = 0
        var names = Set<String>()
        var offset = lines[0].utf8.count + 1 + lines[1].utf8.count + 1
        for rawLine in lines[2..<(lines.count - 1)] {
            let rawLineBytes = rawLine.utf8.count
            let line = try stripped(rawLine)
            let lineBytes = line.utf8.count
            defer { offset += rawLineBytes + 1 }
            let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let keyword = tokens.first else {
                throw SplatPlyExportError.unsupportedLayout("empty header line")
            }
            switch keyword {
            case "comment", "obj_info":
                continue
            case "element":
                guard vertexCount == nil, tokens.count == 3, tokens[1] == "vertex",
                      tokens[2].allSatisfy(\.isASCIIDigit),
                      let count = Int(tokens[2]) else {
                    throw SplatPlyExportError.unsupportedLayout("only one vertex element is supported")
                }
                vertexCount = count
                vertexLineRange = offset..<(offset + lineBytes)
            case "property":
                guard vertexCount != nil else {
                    throw SplatPlyExportError.unsupportedLayout("property before its element")
                }
                guard tokens.count == 3, let size = scalarSizes[String(tokens[1])] else {
                    throw SplatPlyExportError.unsupportedLayout("only scalar properties are supported")
                }
                guard names.insert(String(tokens[2])).inserted else {
                    throw SplatPlyExportError.unsupportedLayout("duplicate property \(tokens[2])")
                }
                stride += size
            default:
                throw SplatPlyExportError.unsupportedLayout("unknown header line")
            }
        }
        guard let vertexCount, let vertexLineRange, stride > 0 else {
            throw SplatPlyExportError.unsupportedLayout("no vertex properties")
        }
        let (body, overflow) = vertexCount.multipliedReportingOverflow(by: stride)
        guard !overflow, body <= Int.max - header.count else {
            throw SplatPlyExportError.sizeMismatch
        }
        return SplatPlyLayout(
            header: header,
            vertexCount: vertexCount,
            rowStride: stride,
            vertexLineRange: vertexLineRange
        )
    }

    func header(vertexCount count: Int) -> Data {
        guard count != vertexCount else { return header }
        var rewritten = Data(header[header.startIndex..<(header.startIndex + vertexLineRange.lowerBound)])
        rewritten.append(Data("element vertex \(count)".utf8))
        rewritten.append(header[(header.startIndex + vertexLineRange.upperBound)...])
        return rewritten
    }
}

enum SplatFilteredPlyExporter {
    struct Result: Equatable, Sendable {
        let keptCount: Int
        let byteCount: UInt64
        let sha256: String
    }

    static let defaultChunkBytes = 4 * 1024 * 1024

    static func export(
        source: URL,
        to destination: URL,
        keeping selection: (any SplatRowSelection)?,
        expected: ExpectedPlyArtifactIdentity? = nil,
        viewHint: SplatPlyViewHint? = nil,
        chunkBytes: Int = defaultChunkBytes,
        shouldCancel: @Sendable () -> Bool = { Task.isCancelled },
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> Result {
        let input = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw SplatPlyExportError.readFailed }
        defer { Darwin.close(input) }
        var status = stat()
        guard fstat(input, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw SplatPlyExportError.readFailed
        }
        let fileSize = Int(status.st_size)
        if let expected, UInt64(fileSize) != expected.byteCount {
            throw SplatPlyExportError.sourceChanged
        }

        let prefix = try read(input, upTo: min(fileSize, SplatPlyLayout.maximumHeaderBytes), at: 0)
        let layout = try SplatPlyLayout.parse(prefix: prefix)
        guard layout.fileByteCount == fileSize else { throw SplatPlyExportError.sizeMismatch }
        if let expected, expected.vertexCount != layout.vertexCount {
            throw SplatPlyExportError.sourceChanged
        }
        if let selection, selection.totalCount != layout.vertexCount {
            throw SplatPlyExportError.selectionMismatch
        }
        let keptCount = selection?.count ?? layout.vertexCount
        let keepsEverything = keptCount == layout.vertexCount

        let directory = destination.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(
            ".easysplat.\(UUID().uuidString).partial"
        )
        let output = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard output >= 0 else { throw SplatPlyExportError.writeFailed }
        var published = false
        defer {
            Darwin.close(output)
            if !published { unlink(temporary.path) }
        }

        var sourceDigest = SHA256()
        var outputDigest = SHA256()
        var written: UInt64 = 0
        func emit(_ bytes: UnsafeRawBufferPointer) throws {
            outputDigest.update(bufferPointer: bytes)
            try writeAll(output, bytes)
            written += UInt64(bytes.count)
        }

        sourceDigest.update(data: layout.header)
        let filteredHeader = layout.header(vertexCount: keptCount)
        let outputHeader = try viewHint?.applying(to: filteredHeader) ?? filteredHeader
        try outputHeader.withUnsafeBytes { try emit($0) }

        let stride = layout.rowStride
        let rowsPerChunk = max(1, chunkBytes / stride)
        let inputBuffer = UnsafeMutableRawBufferPointer.allocate(
            byteCount: rowsPerChunk * stride,
            alignment: 16
        )
        defer { inputBuffer.deallocate() }
        let outputBuffer = keepsEverything
            ? nil
            : UnsafeMutableRawBufferPointer.allocate(
                byteCount: rowsPerChunk * stride,
                alignment: 16
            )
        defer { outputBuffer?.deallocate() }

        var row = 0
        var keptSoFar = 0
        while row < layout.vertexCount {
            if shouldCancel() { throw CancellationError() }
            let rows = min(rowsPerChunk, layout.vertexCount - row)
            let chunk = UnsafeMutableRawBufferPointer(rebasing: inputBuffer[0..<(rows * stride)])
            try readExactly(input, into: chunk, at: off_t(layout.header.count + row * stride))
            sourceDigest.update(bufferPointer: UnsafeRawBufferPointer(chunk))
            if keepsEverything {
                try emit(UnsafeRawBufferPointer(chunk))
                keptSoFar += rows
            } else if let selection, let outputBuffer {
                var filled = 0
                for local in 0..<rows where selection.contains(row + local) {
                    (outputBuffer.baseAddress! + filled).copyMemory(
                        from: chunk.baseAddress! + local * stride,
                        byteCount: stride
                    )
                    filled += stride
                }
                keptSoFar += filled / stride
                if filled > 0 {
                    try emit(UnsafeRawBufferPointer(rebasing: outputBuffer[0..<filled]))
                }
            }
            row += rows
            progress?(Double(row) / Double(layout.vertexCount))
        }
        guard keptSoFar == keptCount else { throw SplatPlyExportError.selectionMismatch }

        var finalStatus = stat()
        guard fstat(input, &finalStatus) == 0, Int(finalStatus.st_size) == fileSize else {
            throw SplatPlyExportError.sourceChanged
        }
        let sourceSHA = hex(sourceDigest.finalize())
        if let expected, sourceSHA != expected.sha256.lowercased() {
            throw SplatPlyExportError.sourceChanged
        }
        if shouldCancel() { throw CancellationError() }
        guard fsync(output) == 0, rename(temporary.path, destination.path) == 0 else {
            throw SplatPlyExportError.writeFailed
        }
        published = true
        return Result(
            keptCount: keptCount,
            byteCount: written,
            sha256: hex(outputDigest.finalize())
        )
    }

    static func read(_ descriptor: Int32, upTo count: Int, at offset: off_t = 0) throws -> Data {
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, count, offset) }
        guard read >= 0 else { throw SplatPlyExportError.readFailed }
        data.removeSubrange(read..<data.count)
        return data
    }

    static func readExactly(
        _ descriptor: Int32,
        into buffer: UnsafeMutableRawBufferPointer,
        at offset: off_t
    ) throws {
        var done = 0
        while done < buffer.count {
            let result = pread(descriptor, buffer.baseAddress! + done, buffer.count - done, offset + off_t(done))
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { throw SplatPlyExportError.sourceChanged }
            done += result
        }
    }

    private static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) throws {
        var done = 0
        while done < bytes.count {
            let result = Darwin.write(descriptor, bytes.baseAddress! + done, bytes.count - done)
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { throw SplatPlyExportError.writeFailed }
            done += result
        }
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
