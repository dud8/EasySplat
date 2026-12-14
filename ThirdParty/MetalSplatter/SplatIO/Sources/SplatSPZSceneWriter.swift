import Darwin
import Foundation
import SPZCodec

/// Where a splat's values sit in one fixed-stride row of little-endian float32s, in
/// the splat PLY convention (see `ESSpzExport.h`).
public struct SplatSPZRowLayout: @unchecked Sendable {
    public let stride: Int
    public let shDegree: Int
    /// Boxed: a client that does not import SPZCodec cannot lay out the C struct,
    /// and an inline copy left it passing a wrong-sized value to this module.
    private final class Storage: @unchecked Sendable {
        let raw: ES_SpzRowLayout
        init(_ raw: ES_SpzRowLayout) { self.raw = raw }
    }
    private let storage: Storage
    var raw: ES_SpzRowLayout { storage.raw }

    public enum Error: LocalizedError, Equatable {
        case missingProperty(String)
        case unsupportedHigherOrderCount(Int)
        case invalidStride

        public var errorDescription: String? {
            switch self {
            case .missingProperty(let name): "The splat has no float property \(name)."
            case .unsupportedHigherOrderCount(let count): "SPZ cannot store \(count) higher-order SH values."
            case .invalidStride: "The splat's row size is invalid."
            }
        }
    }

    /// `floatOffsets` maps the PLY names (`x`, `scale_0`, `rot_0`, `opacity`, `f_dc_0`,
    /// `f_rest_0`, ...) of float32 properties to their byte offsets within a row.
    public init(stride: Int, floatOffsets: [String: Int]) throws {
        guard stride > 0, stride <= Int(UInt32.max) else { throw Error.invalidStride }
        func offset(_ name: String) throws -> UInt32 {
            guard let value = floatOffsets[name], value >= 0, value <= stride - 4 else {
                throw Error.missingProperty(name)
            }
            return UInt32(value)
        }
        let restCount = floatOffsets.keys.filter { $0.hasPrefix("f_rest_") }.count
        guard let degree = [0: 0, 9: 1, 24: 2, 45: 3][restCount] else {
            throw Error.unsupportedHigherOrderCount(restCount)
        }
        var raw = ES_SpzRowLayout()
        raw.stride = UInt32(stride)
        raw.position = (try offset("x"), try offset("y"), try offset("z"))
        raw.logScale = (try offset("scale_0"), try offset("scale_1"), try offset("scale_2"))
        raw.rotationWXYZ = (try offset("rot_0"), try offset("rot_1"), try offset("rot_2"), try offset("rot_3"))
        raw.opacityLogit = try offset("opacity")
        raw.dc = (try offset("f_dc_0"), try offset("f_dc_1"), try offset("f_dc_2"))
        try withUnsafeMutableBytes(of: &raw.shRest) { bytes in
            let slots = bytes.bindMemory(to: UInt32.self)
            for index in 0..<restCount {
                slots[index] = try offset("f_rest_\(index)")
            }
        }
        self.stride = stride
        self.shDegree = degree
        self.storage = Storage(raw)
    }

    /// Rows of `14 + 3·dim` floats: position, log scale, rotation w x y z, opacity
    /// logit, DC, then higher-order SH in f_rest order.
    static func packed(shDegree: Int) -> SplatSPZRowLayout {
        let restCount = [0, 9, 24, 45][shDegree]
        var names = ["x", "y", "z", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3",
                     "opacity", "f_dc_0", "f_dc_1", "f_dc_2"]
        names += (0..<restCount).map { "f_rest_\($0)" }
        let offsets = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0 * 4) })
        // The names and count above are always valid.
        return try! SplatSPZRowLayout(stride: names.count * 4, floatOffsets: offsets)
    }
}

/// Writes splats as SPZ version 4, the codec's current Zstd format.
///
/// Rows arrive in the PLY frame (RDF: x right, y down, z forward) and are stored in
/// RUB, the SPZ convention; `SplatSPZSceneReader` converts back to RDF, so an export
/// reads back where the PLY sits, and SPZ viewers place it as they place a PLY.
public enum SplatSPZSceneWriter {
    public enum Error: LocalizedError, Equatable {
        case invalidValue
        case rowCountMismatch
        case ioError
        case limitExceeded
        case workingSetExceeded
        case internalError

        public var errorDescription: String? {
            switch self {
            case .invalidValue: "The splat has a value SPZ can’t store."
            case .rowCountMismatch: "The splat’s rows changed while it was being written."
            case .ioError: "The SPZ file could not be written."
            case .limitExceeded: "The splat has more points than SPZ can hold."
            case .workingSetExceeded: "There is not enough memory to write this SPZ file."
            case .internalError: "The SPZ encoder could not finish the file."
            }
        }
    }

    public struct Result: Equatable, Sendable {
        public let pointCount: Int
        public let byteCount: UInt64
    }

    /// Writes `destination`, which appears complete or not at all.
    ///
    /// `rows` is called once for each of the file's attribute streams (five or six) and
    /// must emit the same `pointCount` rows, in the same order, every time. It emits
    /// row bytes laid out as `layout` describes, in buffers of any whole number of rows.
    /// Memory stays at one compression context and one batch, whatever the count.
    public static func write(
        to destination: URL,
        pointCount: Int,
        layout: SplatSPZRowLayout,
        shouldCancel: @escaping () -> Bool = { false },
        progress: ((Double) -> Void)? = nil,
        rows: (_ emit: (UnsafeRawBufferPointer) throws -> Void) throws -> Void
    ) throws -> Result {
        try writeImpl(
            to: destination,
            pointCount: pointCount,
            layout: layout,
            shouldCancel: shouldCancel,
            progress: progress,
            rows: rows
        )
    }

    private static func writeImpl(
        to destination: URL,
        pointCount: Int,
        layout: SplatSPZRowLayout,
        shouldCancel: @escaping () -> Bool,
        progress: ((Double) -> Void)?,
        onStream: ((Int) -> Void)? = nil,
        rows: (_ emit: (UnsafeRawBufferPointer) throws -> Void) throws -> Void
    ) throws -> Result {
        guard pointCount > 0 else { throw Error.invalidValue }
        guard pointCount <= Int(ES_SPZ_MAX_POINTS) else { throw Error.limitExceeded }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(
            ".easysplat-\(UUID().uuidString).spz.partial"
        )
        let descriptor = Darwin.open(
            temporary.path,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else { throw Error.ioError }
        var published = false
        defer {
            Darwin.close(descriptor)
            if !published { unlink(temporary.path) }
        }

        var writer: OpaquePointer?
        try check(es_spz_export_open(descriptor, UInt32(pointCount), UInt32(layout.shDegree), &writer))
        guard let writer else { throw Error.internalError }
        defer { _ = es_spz_export_release(writer) }

        let streams = Int(es_spz_export_stream_count(writer))
        let dim = [0, 3, 8, 15][layout.shDegree]
        let weights = [9.0, 1, 3, 3, 4, Double(3 * dim)].prefix(streams)
        let totalWeight = weights.reduce(0, +)
        var doneWeight = 0.0
        var raw = layout.raw
        for stream in 0..<streams {
            if shouldCancel() { throw CancellationError() }
            onStream?(stream)
            var emitted = 0
            let weight = weights[stream]
            try rows { buffer in
                if shouldCancel() { throw CancellationError() }
                guard buffer.count % layout.stride == 0 else { throw Error.rowCountMismatch }
                let count = buffer.count / layout.stride
                guard count <= pointCount - emitted else { throw Error.rowCountMismatch }
                guard count > 0 else { return }
                try check(es_spz_export_write_rows(writer, buffer.baseAddress, UInt32(count), &raw))
                emitted += count
                progress?((doneWeight + weight * Double(emitted) / Double(pointCount)) / totalWeight)
            }
            guard emitted == pointCount else { throw Error.rowCountMismatch }
            try check(es_spz_export_end_stream(writer))
            doneWeight += weight
        }
        var byteCount: UInt64 = 0
        try check(es_spz_export_finish(writer, &byteCount))
        if shouldCancel() { throw CancellationError() }
        guard fsync(descriptor) == 0, rename(temporary.path, destination.path) == 0 else {
            throw Error.ioError
        }
        published = true
        return Result(pointCount: pointCount, byteCount: byteCount)
    }

    /// Writes points as the PLY reader produces them. SH degree follows the first
    /// point's color; every point must carry the same number of coefficients.
    public static func write(
        _ points: [SplatScenePoint],
        to destination: URL,
        shouldCancel: @escaping () -> Bool = { false }
    ) throws -> Result {
        guard let first = points.first else { throw Error.invalidValue }
        let degree: Int = switch first.color {
        case .sphericalHarmonic(_, _, _, let rest): [9: 1, 24: 2, 45: 3][rest.count] ?? -1
        default: 0
        }
        guard degree >= 0 else { throw Error.invalidValue }
        let layout = SplatSPZRowLayout.packed(shDegree: degree)
        let floatsPerRow = layout.stride / 4
        let batch = Int(ES_SPZ_MAX_BATCH_POINTS)
        var buffer = [Float](repeating: 0, count: batch * floatsPerRow)
        var activeStream = 0
        return try writeImpl(
            to: destination,
            pointCount: points.count,
            layout: layout,
            shouldCancel: shouldCancel,
            progress: nil,
            onStream: { activeStream = $0 }
        ) { emit in
            let restCount = floatsPerRow - 14
            for start in Swift.stride(from: 0, to: points.count, by: batch) {
                let end = min(start + batch, points.count)
                for (row, point) in points[start..<end].enumerated() {
                    try fill(&buffer, at: row * floatsPerRow, with: point, restCount: restCount, stream: activeStream)
                }
                try buffer.withUnsafeBytes {
                    try emit(UnsafeRawBufferPointer(rebasing: $0[0..<((end - start) * layout.stride)]))
                }
            }
        }
    }

    private static func fill(
        _ buffer: inout [Float],
        at base: Int,
        with point: SplatScenePoint,
        restCount: Int,
        stream: Int
    ) throws {
        switch stream {
        case 0:
            if case .sphericalHarmonic(_, _, _, let higher) = point.color {
                guard higher.count == restCount else { throw Error.invalidValue }
            } else if restCount != 0 {
                throw Error.invalidValue
            }
            buffer[base + 0] = point.position.x
            buffer[base + 1] = point.position.y
            buffer[base + 2] = point.position.z
        case 1:
            buffer[base + 10] = point.opacity
        case 2:
            let dc: (Float, Float, Float)
            switch point.color {
            case .sphericalHarmonic(let r, let g, let b, _),
                 .firstOrderSphericalHarmonic(let r, let g, let b):
                dc = (r, g, b)
            case .linearFloat(let r, let g, let b):
                dc = (dcFromLinear(r / 255), dcFromLinear(g / 255), dcFromLinear(b / 255))
            case .linearUInt8(let r, let g, let b):
                dc = (dcFromLinear(Float(r) / 255), dcFromLinear(Float(g) / 255), dcFromLinear(Float(b) / 255))
            case .none:
                dc = (0, 0, 0)
            }
            buffer[base + 11] = dc.0
            buffer[base + 12] = dc.1
            buffer[base + 13] = dc.2
        case 3:
            buffer[base + 3] = point.scale.x
            buffer[base + 4] = point.scale.y
            buffer[base + 5] = point.scale.z
        case 4:
            buffer[base + 6] = point.rotation.real
            buffer[base + 7] = point.rotation.imag.x
            buffer[base + 8] = point.rotation.imag.y
            buffer[base + 9] = point.rotation.imag.z
        default:
            if case .sphericalHarmonic(_, _, _, let higher) = point.color {
                guard higher.count == restCount else { throw Error.invalidValue }
                for index in 0..<restCount {
                    buffer[base + 14 + index] = higher[index]
                }
            } else if restCount != 0 {
                throw Error.invalidValue
            }
        }
    }

    private static func dcFromLinear(_ value: Float) -> Float {
        (value - 0.5) / 0.282_094_79
    }

    private static func check(_ status: ES_SpzStatus) throws {
        switch status {
        case ES_SPZ_OK: return
        case ES_SPZ_INVALID_ARGUMENT, ES_SPZ_INVALID_OR_UNSUPPORTED: throw Error.invalidValue
        case ES_SPZ_IO_ERROR: throw Error.ioError
        case ES_SPZ_LIMIT_EXCEEDED: throw Error.limitExceeded
        case ES_SPZ_WORKING_SET_EXCEEDED: throw Error.workingSetExceeded
        case ES_SPZ_CANCELLED: throw CancellationError()
        default: throw Error.internalError
        }
    }
}
