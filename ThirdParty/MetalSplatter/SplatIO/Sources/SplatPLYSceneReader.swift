import Foundation
import PLYIO

public class SplatPLYSceneReader: SplatSceneReader {
    enum Error: LocalizedError {
        case unsupportedFileContents(String?)
        case unexpectedPointCountDiscrepancy
        case internalConsistency(String?)

        public var errorDescription: String? {
            switch self {
            case .unsupportedFileContents(let description):
                if let description {
                    "Unexpected file contents for a splat PLY: \(description)"
                } else {
                    "Unexpected file contents for a splat PLY"
                }
            case .unexpectedPointCountDiscrepancy:
                "Unexpected point count discrepancy"
            case .internalConsistency(let description):
                "Internal error in SplatPLYSceneReader: \(description ?? "(unknown)")"
            }
        }
    }

    private let ply: PLYReader
    private let validatesRenderEncoding: Bool

    /// Set `validatesRenderEncoding` to `false` only when the delegate encodes every
    /// point with ``SplatRenderEncodingValidator`` before retaining or publishing it.
    public convenience init(_ url: URL, validatesRenderEncoding: Bool = true) {
        self.init(
            PLYReader(url),
            validatesRenderEncoding: validatesRenderEncoding
        )
    }

    /// Reads bytes supplied by a caller that has already bound the source,
    /// avoiding a second pathname open for sandboxed or race-sensitive inputs.
    public convenience init(
        sourceLabel: URL,
        validatesRenderEncoding: Bool = true,
        read: @escaping (
            _ buffer: UnsafeMutablePointer<UInt8>,
            _ maximumLength: Int
        ) -> Int
    ) {
        self.init(
            PLYReader(sourceLabel: sourceLabel, read: read),
            validatesRenderEncoding: validatesRenderEncoding
        )
    }

    /// Set `validatesRenderEncoding` to `false` only when the delegate encodes every
    /// point with ``SplatRenderEncodingValidator`` before retaining or publishing it.
    public init(_ ply: PLYReader, validatesRenderEncoding: Bool = true) {
        self.ply = ply
        self.validatesRenderEncoding = validatesRenderEncoding
    }

    public static func isRetryableReadError(_ error: Swift.Error) -> Bool {
        if error is SplatRenderEncodingValidationError || error is Error {
            return false
        }
        guard let plyError = error as? PLYReader.Error else {
            return true
        }
        switch plyError {
        case .cannotOpenSource, .readError:
            return true
        case .headerStartMissing,
             .headerEndMissing,
             .headerFormatMissing,
             .headerInvalidCharacters,
             .headerUnknownKeyword,
             .headerUnexpectedKeyword,
             .headerInvalidLine,
             .headerInvalidFileFormatType,
             .headerUnknownPropertyType,
             .headerInvalidListCountType,
             .bodyInvalidListCount,
             .bodyInvalidStringForPropertyType,
             .bodyMissingPropertyValuesInElement,
             .bodyUnexpectedValuesInElement,
             .unexpectedEndOfFile,
             .internalConsistency:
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
        SplatPLYSceneReaderStream(
            validatesRenderEncoding: validatesRenderEncoding
        ).read(
            ply,
            to: delegate,
            shouldCancel: shouldCancel
        )
    }
}

private class SplatPLYSceneReaderStream {
    private static let batchSize = 4096

    private let validatesRenderEncoding: Bool
    private weak var delegate: SplatSceneReaderDelegate? = nil
    private var active = false
    private var pointElementMapping: PointElementMapping?
    private var compressedMapping: CompressedPLYMapping?
    private var chunks: [CompressedPLYMapping.Chunk] = []
    private var maxCompressedChunkCount = 0
    private var expectedPointCount: UInt32 = 0
    private var pointCount: UInt32 = 0
    private var batchPoints: [SplatScenePoint] = []
    private var batchCount = 0

    init(validatesRenderEncoding: Bool) {
        self.validatesRenderEncoding = validatesRenderEncoding
    }

    func read(
        _ ply: PLYReader,
        to delegate: SplatSceneReaderDelegate,
        shouldCancel: @escaping @Sendable () -> Bool
    ) {
        self.delegate = delegate
        active = true
        pointElementMapping = nil
        compressedMapping = nil
        chunks = []
        maxCompressedChunkCount = 0
        expectedPointCount = 0
        pointCount = 0
        batchPoints = []
        batchCount = 0

        ply.read(to: self, shouldCancel: shouldCancel)

        assert(!active)
    }

    private func ensureBatchSlot() {
        if batchCount == batchPoints.count {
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
    }

    private func commitBatchSlot() {
        pointCount += 1
        batchCount += 1
        if batchCount == Self.batchSize {
            batchCount = 0
            delegate?.didRead(points: batchPoints)
        }
    }

    private func flushPendingPoints() {
        guard batchCount > 0 else { return }
        let pending = batchCount == batchPoints.count ? batchPoints : Array(batchPoints[..<batchCount])
        batchCount = 0
        delegate?.didRead(points: pending)
    }
}

extension SplatPLYSceneReaderStream: PLYReaderDelegate {
    func didStartReading(withHeader header: PLYHeader) {
        guard active else { return }
        guard pointElementMapping == nil else {
            delegate?.didFailReading(withError: SplatPLYSceneReader.Error.internalConsistency("didStart called while pointElementMapping is non-nil"))
            active = false
            return
        }

        do {
            // A chunked file has no float positions to map, so this has to come first.
            if let compressedMapping = try CompressedPLYMapping.mapping(for: header) {
                self.compressedMapping = compressedMapping
                expectedPointCount = header.elements[compressedMapping.vertexElementTypeIndex].count
                let maxChunks = (Int(expectedPointCount) + CompressedPLYMapping.verticesPerChunk - 1)
                    / CompressedPLYMapping.verticesPerChunk
                let declaredChunks = header.elements[compressedMapping.chunkElementTypeIndex].count
                guard Int(declaredChunks) <= maxChunks else {
                    throw SplatPLYSceneReader.Error.unsupportedFileContents(
                        "Compressed PLY declares \(declaredChunks) chunks for \(expectedPointCount) vertices"
                    )
                }
                let chunkWorkingSet = Int(declaredChunks).multipliedReportingOverflow(
                    by: MemoryLayout<CompressedPLYMapping.Chunk>.stride
                )
                guard !chunkWorkingSet.overflow else {
                    throw SplatPLYSceneReader.Error.unsupportedFileContents("Compressed PLY chunk table is too large")
                }
                guard delegate?.didStartReading(
                    withPointCount: expectedPointCount,
                    additionalWorkingSetBytes: chunkWorkingSet.partialValue
                ) == true else {
                    active = false
                    return
                }
                maxCompressedChunkCount = maxChunks
                chunks.reserveCapacity(min(Int(declaredChunks), 1 << 20))
                batchPoints.reserveCapacity(min(Int(expectedPointCount), Self.batchSize))
                return
            }
            let pointElementMapping = try PointElementMapping.pointElementMapping(for: header)
            self.pointElementMapping = pointElementMapping
            expectedPointCount = header.elements[pointElementMapping.elementTypeIndex].count
            guard delegate?.didStartReading(
                withPointCount: expectedPointCount,
                additionalWorkingSetBytes: 0
            ) == true else {
                active = false
                return
            }
            batchPoints.reserveCapacity(min(Int(expectedPointCount), Self.batchSize))
        } catch {
            delegate?.didFailReading(withError: error)
            active = false
            return
        }
    }

    func didRead(element: PLYElement, typeIndex: Int, withHeader elementHeader: PLYHeader.Element) {
        guard active else { return }
        if let compressedMapping {
            didReadCompressed(element: element, typeIndex: typeIndex, mapping: compressedMapping)
            return
        }
        guard let pointElementMapping else {
            delegate?.didFailReading(withError: SplatPLYSceneReader.Error.internalConsistency("didRead(element:typeIndex:withHeader:) called but pointElementMapping is nil"))
            active = false
            return
        }

        guard typeIndex == pointElementMapping.elementTypeIndex else { return }
        do {
            ensureBatchSlot()
            try pointElementMapping.apply(from: element, to: &batchPoints[batchCount])
            if validatesRenderEncoding {
                try SplatRenderEncodingValidator.validate(batchPoints[batchCount])
            }
            commitBatchSlot()
        } catch {
            delegate?.didFailReading(withError: error)
            active = false
            return
        }
    }

    private func didReadCompressed(
        element: PLYElement,
        typeIndex: Int,
        mapping: CompressedPLYMapping
    ) {
        do {
            switch typeIndex {
            case mapping.chunkElementTypeIndex:
                guard chunks.count < maxCompressedChunkCount else {
                    throw SplatPLYSceneReader.Error.unsupportedFileContents(
                        "Compressed PLY contains more chunks than needed for \(expectedPointCount) vertices"
                    )
                }
                chunks.append(try mapping.chunk(from: element))
            case mapping.vertexElementTypeIndex:
                let chunkIndex = Int(pointCount) / CompressedPLYMapping.verticesPerChunk
                guard chunkIndex < chunks.count else {
                    throw SplatPLYSceneReader.Error.unsupportedFileContents(
                        "Vertex \(pointCount) has no chunk to dequantize against"
                    )
                }
                ensureBatchSlot()
                try mapping.apply(from: element, in: chunks[chunkIndex], to: &batchPoints[batchCount])
                if validatesRenderEncoding {
                    try SplatRenderEncodingValidator.validate(batchPoints[batchCount])
                }
                commitBatchSlot()
            default:
                return
            }
        } catch {
            delegate?.didFailReading(withError: error)
            active = false
        }
    }

    func didFinishReading() {
        guard active else { return }
        guard expectedPointCount == pointCount else {
            delegate?.didFailReading(withError: SplatPLYSceneReader.Error.unexpectedPointCountDiscrepancy)
            active = false
            return
        }

        flushPendingPoints()
        delegate?.didFinishReading()
        active = false
    }

    func didFailReading(withError error: Swift.Error?) {
        guard active else { return }
        delegate?.didFailReading(withError: error)
        active = false
    }
}

private struct PointElementMapping {
    enum ElementName: String {
        case point = "vertex"
    }

    enum PropertyName {
        static let positionX = [ "x" ]
        static let positionY = [ "y" ]
        static let positionZ = [ "z" ]
        static let normalX = [ "nx", "nxx" ]
        static let normalY = [ "ny" ]
        static let normalZ = [ "nz" ]
        static let sh0_r = [ "f_dc_0" ]
        static let sh0_g = [ "f_dc_1" ]
        static let sh0_b = [ "f_dc_2" ]
        static let sphericalHarmonicsPrefix = "f_rest_"
        static let colorR = [ "red" ]
        static let colorG = [ "green" ]
        static let colorB = [ "blue" ]
        static let scaleX = [ "scale_0" ]
        static let scaleY = [ "scale_1" ]
        static let scaleZ = [ "scale_2" ]
        static let opacity = [ "opacity" ]
        static let rotation0 = [ "rot_0" ]
        static let rotation1 = [ "rot_1" ]
        static let rotation2 = [ "rot_2" ]
        static let rotation3 = [ "rot_3" ]
    }

    public enum Color {
        case sphericalHarmonic(Int, Int, Int, [Int])
        case firstOrderSphericalHarmonic(Int, Int, Int)
        case linearFloat(Int, Int, Int)
        case linearUInt8(Int, Int, Int)
    }


    let elementTypeIndex: Int

    let positionXPropertyIndex: Int
    let positionYPropertyIndex: Int
    let positionZPropertyIndex: Int
    let normalXPropertyIndex: Int?
    let normalYPropertyIndex: Int?
    let normalZPropertyIndex: Int?
    let colorPropertyIndices: Color
    let scaleXPropertyIndex: Int
    let scaleYPropertyIndex: Int
    let scaleZPropertyIndex: Int
    let opacityPropertyIndex: Int
    let rotation0PropertyIndex: Int
    let rotation1PropertyIndex: Int
    let rotation2PropertyIndex: Int
    let rotation3PropertyIndex: Int

    static func pointElementMapping(for header: PLYHeader) throws -> PointElementMapping {
        guard let elementTypeIndex = header.index(forElementNamed: ElementName.point.rawValue) else {
            throw SplatPLYSceneReader.Error.unsupportedFileContents("No element type \"\(ElementName.point.rawValue)\" found")
        }
        let headerElement = header.elements[elementTypeIndex]

        let positionXPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.positionX)
        let positionYPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.positionY)
        let positionZPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.positionZ)
        let normalXPropertyIndex = try headerElement.index(forOptionalFloat32PropertyNamed: PropertyName.normalX)
        let normalYPropertyIndex = try headerElement.index(forOptionalFloat32PropertyNamed: PropertyName.normalY)
        let normalZPropertyIndex = try headerElement.index(forOptionalFloat32PropertyNamed: PropertyName.normalZ)
        let hasAnyNormal = normalXPropertyIndex != nil || normalYPropertyIndex != nil || normalZPropertyIndex != nil
        let hasAllNormals = normalXPropertyIndex != nil && normalYPropertyIndex != nil && normalZPropertyIndex != nil
        if hasAnyNormal && !hasAllNormals {
            throw SplatPLYSceneReader.Error.unsupportedFileContents("Incomplete normal property set")
        }

        let color: Color
        if let sh0_rPropertyIndex = try headerElement.index(forOptionalFloat32PropertyNamed: PropertyName.sh0_r),
           let sh0_gPropertyIndex = try headerElement.index(forOptionalFloat32PropertyNamed: PropertyName.sh0_g),
            let sh0_bPropertyIndex = try headerElement.index(forOptionalFloat32PropertyNamed: PropertyName.sh0_b) {
            let sphericalHarmonicsPropertyIndices = try headerElement.sphericalHarmonicPropertyIndices(
                prefix: PropertyName.sphericalHarmonicsPrefix
            )
            if !sphericalHarmonicsPropertyIndices.isEmpty {
                color = .sphericalHarmonic(sh0_rPropertyIndex, sh0_gPropertyIndex, sh0_bPropertyIndex, sphericalHarmonicsPropertyIndices)
            } else {
                color = .firstOrderSphericalHarmonic(sh0_rPropertyIndex, sh0_gPropertyIndex, sh0_bPropertyIndex)
            }
        } else if headerElement.hasProperty(forName: PropertyName.colorR, type: .float32) &&
                    headerElement.hasProperty(forName: PropertyName.colorG, type: .float32) &&
                    headerElement.hasProperty(forName: PropertyName.colorB, type: .float32) {
            let colorRPropertyIndex = try headerElement.index(forPropertyNamed: PropertyName.colorR, type: .float32)
            let colorGPropertyIndex = try headerElement.index(forPropertyNamed: PropertyName.colorG, type: .float32)
            let colorBPropertyIndex = try headerElement.index(forPropertyNamed: PropertyName.colorB, type: .float32)
            color = .linearFloat(colorRPropertyIndex, colorGPropertyIndex, colorBPropertyIndex)
        } else if headerElement.hasProperty(forName: PropertyName.colorR, type: .uint8) &&
                    headerElement.hasProperty(forName: PropertyName.colorG, type: .uint8) &&
                    headerElement.hasProperty(forName: PropertyName.colorB, type: .uint8) {
            let colorRPropertyIndex = try headerElement.index(forPropertyNamed: PropertyName.colorR, type: .uint8)
            let colorGPropertyIndex = try headerElement.index(forPropertyNamed: PropertyName.colorG, type: .uint8)
            let colorBPropertyIndex = try headerElement.index(forPropertyNamed: PropertyName.colorB, type: .uint8)
            color = .linearUInt8(colorRPropertyIndex, colorGPropertyIndex, colorBPropertyIndex)
        } else {
            throw SplatPLYSceneReader.Error.unsupportedFileContents("No color property elements found with the expected types")
        }


        let scaleXPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.scaleX)
        let scaleYPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.scaleY)
        let scaleZPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.scaleZ)
        let opacityPropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.opacity)

        let rotation0PropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.rotation0)
        let rotation1PropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.rotation1)
        let rotation2PropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.rotation2)
        let rotation3PropertyIndex = try headerElement.index(forFloat32PropertyNamed: PropertyName.rotation3)

        return PointElementMapping(elementTypeIndex: elementTypeIndex,
                                   positionXPropertyIndex: positionXPropertyIndex,
                                   positionYPropertyIndex: positionYPropertyIndex,
                                   positionZPropertyIndex: positionZPropertyIndex,
                                   normalXPropertyIndex: normalXPropertyIndex,
                                   normalYPropertyIndex: normalYPropertyIndex,
                                   normalZPropertyIndex: normalZPropertyIndex,
                                   colorPropertyIndices: color,
                                   scaleXPropertyIndex: scaleXPropertyIndex,
                                   scaleYPropertyIndex: scaleYPropertyIndex,
                                   scaleZPropertyIndex: scaleZPropertyIndex,
                                   opacityPropertyIndex: opacityPropertyIndex,
                                   rotation0PropertyIndex: rotation0PropertyIndex,
                                   rotation1PropertyIndex: rotation1PropertyIndex,
                                   rotation2PropertyIndex: rotation2PropertyIndex,
                                   rotation3PropertyIndex: rotation3PropertyIndex)
    }

    func apply(from element: PLYElement, to result: inout SplatScenePoint) throws {
        result.position.x = try element.float32Value(forPropertyIndex: positionXPropertyIndex)
        result.position.y = try element.float32Value(forPropertyIndex: positionYPropertyIndex)
        result.position.z = try element.float32Value(forPropertyIndex: positionZPropertyIndex)
        if let normalXPropertyIndex, let normalYPropertyIndex, let normalZPropertyIndex {
            result.normal.x = try element.float32Value(forPropertyIndex: normalXPropertyIndex)
            result.normal.y = try element.float32Value(forPropertyIndex: normalYPropertyIndex)
            result.normal.z = try element.float32Value(forPropertyIndex: normalZPropertyIndex)
        } else {
            result.normal = .zero
        }

        switch colorPropertyIndices {
        case .sphericalHarmonic(let r, let g, let b, let sphericalHarmonicsPropertyIndices):
            var shValues =
                result.color.nonFirstOrderSphericalHarmonics ??
                Array(repeating: .zero, count: sphericalHarmonicsPropertyIndices.count)
            // Release the point's reference so the local buffer can be reused.
            result.color = .none
            if shValues.count != sphericalHarmonicsPropertyIndices.count {
                shValues = Array(repeating: .zero, count: sphericalHarmonicsPropertyIndices.count)
            }
            for i in 0..<sphericalHarmonicsPropertyIndices.count {
                shValues[i] = try element.float32Value(forPropertyIndex: sphericalHarmonicsPropertyIndices[i])
            }
            result.color = .sphericalHarmonic(try element.float32Value(forPropertyIndex: r),
                                              try element.float32Value(forPropertyIndex: g),
                                              try element.float32Value(forPropertyIndex: b),
                                              shValues)
        case .firstOrderSphericalHarmonic(let r, let g, let b):
            result.color = .firstOrderSphericalHarmonic(try element.float32Value(forPropertyIndex: r),
                                                        try element.float32Value(forPropertyIndex: g),
                                                        try element.float32Value(forPropertyIndex: b))
        case .linearFloat(let r, let g, let b):
            result.color = .linearFloat(try element.float32Value(forPropertyIndex: r),
                                        try element.float32Value(forPropertyIndex: g),
                                        try element.float32Value(forPropertyIndex: b))
        case .linearUInt8(let r, let g, let b):
            result.color = .linearUInt8(try element.uint8Value(forPropertyIndex: r),
                                        try element.uint8Value(forPropertyIndex: g),
                                        try element.uint8Value(forPropertyIndex: b))
        }

        result.scale.x = try element.float32Value(forPropertyIndex: scaleXPropertyIndex)
        result.scale.y = try element.float32Value(forPropertyIndex: scaleYPropertyIndex)
        result.scale.z = try element.float32Value(forPropertyIndex: scaleZPropertyIndex)
        result.opacity = try element.float32Value(forPropertyIndex: opacityPropertyIndex)
        result.rotation.real   = try element.float32Value(forPropertyIndex: rotation0PropertyIndex)
        result.rotation.imag.x = try element.float32Value(forPropertyIndex: rotation1PropertyIndex)
        result.rotation.imag.y = try element.float32Value(forPropertyIndex: rotation2PropertyIndex)
        result.rotation.imag.z = try element.float32Value(forPropertyIndex: rotation3PropertyIndex)
    }
}

extension PLYHeader.Element {
    func sphericalHarmonicPropertyIndices(prefix: String) throws -> [Int] {
        let names = properties.lazy.map(\.name).filter { $0.hasPrefix(prefix) }
        guard !names.isEmpty else { return [] }

        let expectedCount = names.count
        guard SplatRenderEncodingValidator.supportedHigherOrderSphericalHarmonicCounts.contains(expectedCount),
              Set(names) == Set((0..<expectedCount).map { "\(prefix)\($0)" }) else {
            throw SplatPLYSceneReader.Error.unsupportedFileContents(
                "Expected 9, 24, or 45 contiguous \(prefix) properties"
            )
        }
        return try (0..<expectedCount).map {
            try index(forFloat32PropertyNamed: ["\(prefix)\($0)"])
        }
    }

    func hasProperty(forName name: String, type: PLYHeader.PrimitivePropertyType? = nil) -> Bool {
        guard let index = index(forPropertyNamed: name) else {
            return false
        }

        if let type {
            guard case .primitive(type) = properties[index].type else {
                return false
            }
        }

        return true
    }

    func hasProperty(forName names: [String], type: PLYHeader.PrimitivePropertyType? = nil) -> Bool {
        for name in names {
            if hasProperty(forName: name, type: type) {
                return true
            }
        }
        return false
    }

    func index(forOptionalPropertyNamed names: [String], type: PLYHeader.PrimitivePropertyType) throws -> Int? {
        for name in names {
            if let index = index(forPropertyNamed: name) {
                guard case .primitive(type) = properties[index].type else { throw SplatPLYSceneReader.Error.unsupportedFileContents("Unexpected type for property \"\(name)\"") }
                return index
            }
        }
        return nil
    }

    func index(forPropertyNamed names: [String], type: PLYHeader.PrimitivePropertyType) throws -> Int {
        guard let result = try index(forOptionalPropertyNamed: names, type: type) else {
            throw SplatPLYSceneReader.Error.unsupportedFileContents("No property named \"\(names.first ?? "(none)")\" found")
        }
        return result
    }

    func index(forOptionalFloat32PropertyNamed names: [String]) throws -> Int? {
        try index(forOptionalPropertyNamed: names, type: .float32)
    }

    func index(forFloat32PropertyNamed names: [String]) throws -> Int {
        try index(forPropertyNamed: names, type: .float32)
    }
}

extension PLYElement {
    func float32Value(forPropertyIndex propertyIndex: Int) throws -> Float {
        guard case .float32(let typedValue) = properties[propertyIndex] else { throw SplatPLYSceneReader.Error.internalConsistency("Unexpected type for property at index \(propertyIndex)") }
        return typedValue
    }

    func uint8Value(forPropertyIndex propertyIndex: Int) throws -> UInt8 {
        guard case .uint8(let typedValue) = properties[propertyIndex] else { throw SplatPLYSceneReader.Error.internalConsistency("Unexpected type for property at index \(propertyIndex)") }
        return typedValue
    }

    func uint32Value(forPropertyIndex propertyIndex: Int) throws -> UInt32 {
        guard case .uint32(let typedValue) = properties[propertyIndex] else { throw SplatPLYSceneReader.Error.internalConsistency("Unexpected type for property at index \(propertyIndex)") }
        return typedValue
    }
}
