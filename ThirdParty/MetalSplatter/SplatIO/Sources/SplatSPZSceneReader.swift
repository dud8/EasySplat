import Foundation
import simd
import SPZCodec

public class SplatSPZSceneReader: SplatSceneReader {
    public enum Error: LocalizedError, Equatable {
        case invalidArgument
        case invalidOrUnsupported
        case ioError
        case limitExceeded
        case workingSetExceeded
        case admissionDenied
        case internalError

        public var errorDescription: String? {
            switch self {
            case .invalidArgument:
                "The SPZ decoder received an invalid setting."
            case .invalidOrUnsupported:
                "This SPZ file is invalid or uses unsupported data."
            case .ioError:
                "The SPZ file could not be read."
            case .limitExceeded:
                "This SPZ file exceeds the decoder's size limit."
            case .workingSetExceeded:
                "There is not enough memory available to open this SPZ file."
            case .admissionDenied:
                "There is not enough memory available to open this SPZ file."
            case .internalError:
                "The SPZ decoder could not finish reading the file."
            }
        }
    }

    private final class ReadContext {
        let delegate: SplatSceneReaderDelegate
        let shouldCancel: @Sendable () -> Bool

        init(delegate: SplatSceneReaderDelegate, shouldCancel: @escaping @Sendable () -> Bool) {
            self.delegate = delegate
            self.shouldCancel = shouldCancel
        }
    }

    private let url: URL
    private let validatesRenderEncoding: Bool
    private let maximumDecodingWorkingSetBytes: Int

    /// Pass `false` only when the delegate validates every point with the shared render encoder.
    public init(
        _ url: URL,
        validatesRenderEncoding: Bool = true,
        maximumDecodingWorkingSetBytes: Int
    ) {
        self.url = url
        self.validatesRenderEncoding = validatesRenderEncoding
        self.maximumDecodingWorkingSetBytes = maximumDecodingWorkingSetBytes
    }

    public static func isRetryableReadError(_ error: Swift.Error) -> Bool {
        guard let error = error as? Error else { return false }
        switch error {
        case .ioError, .internalError, .workingSetExceeded:
            return true
        case .invalidArgument, .invalidOrUnsupported, .limitExceeded, .admissionDenied:
            return false
        }
    }

    public func read(to delegate: SplatSceneReaderDelegate) {
        read(to: delegate, shouldCancel: { false })
    }

    public func read(
        to delegate: SplatSceneReaderDelegate,
        shouldCancel: @escaping @Sendable () -> Bool
    ) {
        let context = ReadContext(delegate: delegate, shouldCancel: shouldCancel)
        do {
            try withExtendedLifetime(context) {
                guard maximumDecodingWorkingSetBytes >= 0 else { throw Error.invalidArgument }
                var options = ES_SpzImportOptions()
                options.maxInputBytes = UInt64(ES_SPZ_MAX_INPUT_BYTES)
                options.maxPackedBytes = UInt64(ES_SPZ_MAX_PACKED_BYTES)
                options.maxWorkingSetBytes = UInt64(maximumDecodingWorkingSetBytes)
                options.maxPoints = UInt32(ES_SPZ_MAX_POINTS)
                options.context = Unmanaged.passUnretained(context).toOpaque()
                options.shouldCancel = { opaque in
                    guard let opaque else { return 1 }
                    let context = Unmanaged<ReadContext>.fromOpaque(opaque).takeUnretainedValue()
                    return context.shouldCancel() ? 1 : 0
                }
                options.onHeader = { opaque, pointCount, modeledPeakBytes in
                    guard let opaque,
                          let additionalBytes = Int(exactly: modeledPeakBytes) else { return 0 }
                    let context = Unmanaged<ReadContext>.fromOpaque(opaque).takeUnretainedValue()
                    guard !context.shouldCancel() else { return 0 }
                    return context.delegate.didStartReading(
                        withPointCount: pointCount,
                        additionalWorkingSetBytes: additionalBytes
                    ) ? 1 : 0
                }

                var cloud: OpaquePointer?
                var info = ES_SpzInfo()
                defer {
                    if let cloud { _ = es_spz_import_release(cloud) }
                }
                let openStatus = url.withUnsafeFileSystemRepresentation {
                    es_spz_import_open($0, &options, &cloud, &info)
                }
                if shouldCancel() { throw CancellationError() }
                try Self.check(openStatus)
                guard let loadedCloud = cloud else { throw Error.internalError }
                guard info.pointCount > 0, info.shDegree <= 3 else {
                    throw Error.invalidOrUnsupported
                }
                let higherOrderCount = [0, 9, 24, 45][Int(info.shDegree)]
                var records = [ES_SpzSplat](
                    repeating: ES_SpzSplat(),
                    count: min(Int(info.pointCount), Int(ES_SPZ_MAX_BATCH_POINTS))
                )
                var batchPoints: [SplatScenePoint] = []
                batchPoints.reserveCapacity(records.count)
                var first: UInt32 = 0
                while first < info.pointCount {
                    if shouldCancel() { throw CancellationError() }
                    let count = min(UInt32(records.count), info.pointCount - first)
                    var written: UInt32 = 0
                    let status = records.withUnsafeMutableBufferPointer {
                        es_spz_import_read_batch(
                            loadedCloud, first, count, $0.baseAddress, UInt32($0.count), &written
                        )
                    }
                    try Self.check(status)
                    guard written == count else { throw Error.internalError }
                    for index in 0..<Int(count) {
                        if index == batchPoints.count {
                            batchPoints.append(
                                SplatScenePoint(
                                    position: .zero,
                                    normal: .zero,
                                    color: .none,
                                    opacity: .zero,
                                    scale: .zero,
                                    rotation: .init(vector: .zero)
                                )
                            )
                        }
                        try Self.fillPoint(
                            from: records[index],
                            higherOrderCount: higherOrderCount,
                            into: &batchPoints[index]
                        )
                        if validatesRenderEncoding {
                            try SplatRenderEncodingValidator.validate(batchPoints[index])
                        }
                    }
                    if shouldCancel() { throw CancellationError() }
                    let batch = Int(count) == batchPoints.count
                        ? batchPoints
                        : Array(batchPoints[..<Int(count)])
                    delegate.didRead(points: batch)
                    first += count
                }
                if shouldCancel() { throw CancellationError() }
                let releaseStatus = es_spz_import_release(loadedCloud)
                cloud = nil
                try Self.check(releaseStatus)
            }
            if shouldCancel() { throw CancellationError() }
            delegate.didFinishReading()
        } catch {
            delegate.didFailReading(withError: error)
        }
    }

    private static func fillPoint(
        from record: ES_SpzSplat,
        higherOrderCount: Int,
        into result: inout SplatScenePoint
    ) throws {
        // Every field in the C record is a float, including unused zero-filled SH slots.
        guard withUnsafeBytes(of: record, { $0.bindMemory(to: Float.self).allSatisfy(\.isFinite) }),
              (0...1).contains(record.opacity) else {
            throw Error.invalidOrUnsupported
        }
        if higherOrderCount == 0 {
            result.color = .firstOrderSphericalHarmonic(record.dc.0, record.dc.1, record.dc.2)
        } else {
            var higherOrder = result.color.nonFirstOrderSphericalHarmonics ??
                Array(repeating: .zero, count: higherOrderCount)
            result.color = .none
            if higherOrder.count != higherOrderCount {
                higherOrder = Array(repeating: .zero, count: higherOrderCount)
            }
            withUnsafeBytes(of: record.sh) { raw in
                let source = raw.bindMemory(to: Float.self)
                for index in 0..<higherOrderCount {
                    higherOrder[index] = source[index]
                }
            }
            result.color = .sphericalHarmonic(record.dc.0, record.dc.1, record.dc.2, higherOrder)
        }
        result.position = SIMD3(record.position.0, record.position.1, record.position.2)
        result.normal = .zero
        result.opacity = CompressedPLYMapping.inverseSigmoid(record.opacity)
        result.scale = SIMD3(record.logScale.0, record.logScale.1, record.logScale.2)
        result.rotation = simd_quatf(
            real: record.rotationXYZW.3,
            imag: SIMD3(record.rotationXYZW.0, record.rotationXYZW.1, record.rotationXYZW.2)
        )
    }

    private static func check(_ status: ES_SpzStatus) throws {
        switch status {
        case ES_SPZ_OK: return
        case ES_SPZ_INVALID_ARGUMENT: throw Error.invalidArgument
        case ES_SPZ_INVALID_OR_UNSUPPORTED: throw Error.invalidOrUnsupported
        case ES_SPZ_IO_ERROR: throw Error.ioError
        case ES_SPZ_LIMIT_EXCEEDED: throw Error.limitExceeded
        case ES_SPZ_WORKING_SET_EXCEEDED: throw Error.workingSetExceeded
        case ES_SPZ_CANCELLED: throw CancellationError()
        case ES_SPZ_ADMISSION_DENIED: throw Error.admissionDenied
        default: throw Error.internalError
        }
    }
}
