import CryptoKit
import Darwin
import EasySplatCore
import Foundation
import SplatIO
import UniformTypeIdentifiers

extension ExportOptions {
    enum SplatFormat: String, CaseIterable, Codable, Sendable {
        case ply
        case spz

        var fileExtension: String { rawValue }

        var contentType: UTType {
            UTType(filenameExtension: fileExtension) ?? .data
        }

        func estimatedBytes(rows: Int, sourceRows: Int, sourceBytes: UInt64) -> Int64 {
            guard sourceRows > 0 else { return 0 }
            let perRow = Double(sourceBytes) / Double(sourceRows)
            switch self {
            case .ply:
                return Int64((perRow * Double(rows)).rounded())
            case .spz:
                let floats = perRow / 4
                let higherOrder = max(0, min(45, floats - 17))
                return Int64(Double(rows) * (SplatSpzExporter.bytesPerSplatSH0
                    + SplatSpzExporter.bytesPerHigherOrderValue * higherOrder))
            }
        }
    }
}

enum SplatSpzExporter {
    struct Result: Equatable, Sendable {
        let keptCount: Int
        let byteCount: UInt64
    }

    static let bytesPerSplatSH0 = 17.0
    static let bytesPerHigherOrderValue = 0.073

    static let defaultChunkBytes = 4 * 1024 * 1024

    static func export(
        source: URL,
        to destination: URL,
        keeping selection: (any SplatRowSelection)?,
        expected: ExpectedPlyArtifactIdentity? = nil,
        chunkBytes: Int = defaultChunkBytes,
        shouldCancel: @escaping @Sendable () -> Bool = { Task.isCancelled },
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> Result {
        let input = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw SplatPlyExportError.readFailed }
        defer { Darwin.close(input) }
        var initial = stat()
        guard fstat(input, &initial) == 0, (initial.st_mode & S_IFMT) == S_IFREG else {
            throw SplatPlyExportError.readFailed
        }
        let fileSize = Int(initial.st_size)
        if let expected, UInt64(fileSize) != expected.byteCount {
            throw SplatPlyExportError.sourceChanged
        }
        let prefix = try SplatFilteredPlyExporter.read(input, upTo: min(fileSize, SplatPlyLayout.maximumHeaderBytes))
        let layout = try SplatPlyLayout.parse(prefix: prefix)
        guard layout.fileByteCount == fileSize else { throw SplatPlyExportError.sizeMismatch }
        if let expected, expected.vertexCount != layout.vertexCount {
            throw SplatPlyExportError.sourceChanged
        }
        if let selection, selection.totalCount != layout.vertexCount {
            throw SplatPlyExportError.selectionMismatch
        }
        let rowLayout: SplatSPZRowLayout
        do {
            rowLayout = try SplatSPZRowLayout(stride: layout.rowStride, floatOffsets: floatOffsets(in: layout.header))
        } catch {
            throw SplatPlyExportError.unsupportedLayout(error.localizedDescription)
        }
        let keptCount = selection?.count ?? layout.vertexCount
        guard keptCount > 0 else { throw ExportRequestError.nothingKept }
        let filters = keptCount < layout.vertexCount

        let stride = layout.rowStride
        let rowsPerChunk = max(1, chunkBytes / stride)
        let inputBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: rowsPerChunk * stride, alignment: 16)
        defer { inputBuffer.deallocate() }
        let keptBuffer = filters
            ? UnsafeMutableRawBufferPointer.allocate(byteCount: rowsPerChunk * stride, alignment: 16)
            : nil
        defer { keptBuffer?.deallocate() }
        var keptBits = filters
            ? [UInt64](repeating: 0, count: (layout.vertexCount + 63) >> 6)
            : []

        var firstDigest: String?
        let result: SplatSPZSceneWriter.Result
        do {
            result = try SplatSPZSceneWriter.write(
                to: destination,
                pointCount: keptCount,
                layout: rowLayout,
                shouldCancel: shouldCancel,
                progress: progress
            ) { emit in
                let isFirstPass = firstDigest == nil
                var digest = SHA256()
                if isFirstPass {
                    digest.update(data: layout.header)
                }
                var row = 0
                while row < layout.vertexCount {
                    let rows = min(rowsPerChunk, layout.vertexCount - row)
                    let chunk = UnsafeMutableRawBufferPointer(rebasing: inputBuffer[0..<(rows * stride)])
                    try SplatFilteredPlyExporter.readExactly(input, into: chunk, at: off_t(layout.header.count + row * stride))
                    if isFirstPass {
                        digest.update(bufferPointer: UnsafeRawBufferPointer(chunk))
                    }
                    if filters, let keptBuffer {
                        var filled = 0
                        for local in 0..<rows {
                            let global = row + local
                            let keep: Bool
                            if isFirstPass, let selection {
                                keep = selection.contains(global)
                                if keep { keptBits[global >> 6] |= UInt64(1) << UInt64(global & 63) }
                            } else {
                                keep = keptBits[global >> 6] & (UInt64(1) << UInt64(global & 63)) != 0
                            }
                            if keep {
                                (keptBuffer.baseAddress! + filled).copyMemory(
                                    from: chunk.baseAddress! + local * stride,
                                    byteCount: stride
                                )
                                filled += stride
                            }
                        }
                        try emit(UnsafeRawBufferPointer(rebasing: keptBuffer[0..<filled]))
                    } else {
                        try emit(UnsafeRawBufferPointer(chunk))
                    }
                    row += rows
                }
                var now = stat()
                guard fstat(input, &now) == 0, matches(now, initial) else {
                    throw SplatPlyExportError.sourceChanged
                }
                if isFirstPass {
                    let sha = SplatFilteredPlyExporter.hex(digest.finalize())
                    if let expected, sha != expected.sha256.lowercased() {
                        throw SplatPlyExportError.sourceChanged
                    }
                    firstDigest = sha
                }
            }
        } catch let error as SplatSPZSceneWriter.Error {
            switch error {
            case .rowCountMismatch: throw SplatPlyExportError.selectionMismatch
            case .ioError: throw SplatPlyExportError.writeFailed
            default: throw error
            }
        }
        return Result(keptCount: result.pointCount, byteCount: result.byteCount)
    }

    private static func matches(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    static func floatOffsets(in header: Data) throws -> [String: Int] {
        let sizes = ["char": 1, "int8": 1, "uchar": 1, "uint8": 1, "short": 2, "int16": 2,
                     "ushort": 2, "uint16": 2, "int": 4, "int32": 4, "uint": 4, "uint32": 4,
                     "float": 4, "float32": 4, "double": 8, "float64": 8]
        guard let text = String(data: header, encoding: .ascii) else {
            throw SplatPlyExportError.unsupportedLayout("header is not plain text")
        }
        var offsets: [String: Int] = [:]
        var offset = 0
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine
            let tokens = line.split(separator: " ")
            guard tokens.count == 3, tokens[0] == "property", let size = sizes[String(tokens[1])] else { continue }
            if size == 4, tokens[1].hasPrefix("float") { offsets[String(tokens[2])] = offset }
            offset += size
        }
        return offsets
    }
}
