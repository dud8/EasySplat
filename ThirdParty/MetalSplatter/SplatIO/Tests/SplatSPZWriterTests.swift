import Darwin
import Foundation
import simd
import SPZCodec
import SplatIO
import XCTest
import Zstd

final class SplatSPZWriterTests: XCTestCase {
    // Bounds from the format's bit depths: half a step of each quantiser, plus float slack.
    static let positionBound: Float = 0.5 / 4096 + 1e-5      // 12 fractional bits
    static let logScaleBound: Float = 0.5 / 16 + 1e-5        // 1/16 steps
    static let alphaBound: Float = 0.5 / 255 + 1e-6          // 8-bit linear opacity
    static let dcBound: Float = 0.5 / (0.15 * 255) + 1e-5    // 8-bit DC, scaled by 0.15
    static let sh1Bound: Float = 4.5 / 128 + 1e-6            // 5-bit buckets of 8/128
    static let shRestBound: Float = 8.5 / 128 + 1e-6         // 4-bit buckets of 16/128
    // Three 9-bit magnitudes over [0, 1/√2], half a step each, about 0.12° per component
    // and below 0.3° combined once the largest component is rebuilt from them.
    static let rotationBoundDegrees: Float = 0.3

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SplatSPZWriterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Round trips

    func testSH3SceneRoundTripsWithinQuantisationBounds() throws {
        let points = Self.scene(count: 5_000, restCount: 45, seed: 3)
        let url = directory.appendingPathComponent("sh3.spz")
        let result = try SplatSPZSceneWriter.write(points, to: url)
        XCTAssertEqual(result.pointCount, points.count)
        XCTAssertEqual(result.byteCount, try fileSize(url))
        try assertMatches(points, try Self.read(url))
    }

    func testSH0SceneRoundTripsWithinQuantisationBounds() throws {
        let points = Self.scene(count: 3_000, restCount: 0, seed: 9)
        let url = directory.appendingPathComponent("sh0.spz")
        _ = try SplatSPZSceneWriter.write(points, to: url)
        let read = try Self.read(url)
        try assertMatches(points, read)
        if case .sphericalHarmonic = read[0].color { XCTFail("SH0 read back with higher orders") }
    }

    func testPLYRowsRoundTripThroughTheStreamingWriter() throws {
        let points = Self.scene(count: 2_048, restCount: 45, seed: 21)
        let ply = directory.appendingPathComponent("scene.ply")
        let (layout, body) = try writePLY(points, to: ply)
        let fromPLY = try Self.readPLY(ply)
        XCTAssertEqual(fromPLY.count, points.count)

        let url = directory.appendingPathComponent("scene.spz")
        var passes = 0
        var fractions: [Double] = []
        _ = try SplatSPZSceneWriter.write(
            to: url,
            pointCount: points.count,
            layout: layout,
            progress: { fractions.append($0) }
        ) { emit in
            passes += 1
            // Uneven buffers: any whole number of rows is accepted.
            var start = 0
            for rows in [1, 700, 1_000, 347] {
                try body.withUnsafeBytes {
                    try emit(UnsafeRawBufferPointer(rebasing: $0[(start * layout.stride)..<((start + rows) * layout.stride)]))
                }
                start += rows
            }
        }
        XCTAssertEqual(passes, 6)
        XCTAssertEqual(fractions.last ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(fractions, fractions.sorted())
        try assertMatches(fromPLY, try Self.read(url))
    }

    func testPositionsAreStoredInRUB() throws {
        var point = Self.scene(count: 1, restCount: 0, seed: 1)[0]
        point.position = SIMD3(1, 2, -3)
        let url = directory.appendingPathComponent("frame.spz")
        _ = try SplatSPZSceneWriter.write([point], to: url)
        let data = try Data(contentsOf: url)
        // Header (32 bytes), then five 16-byte stream entries; positions come first.
        let compressed = Int(data.withUnsafeBytes { $0.load(fromByteOffset: 32, as: UInt64.self) })
        let start = 32 + 5 * 16
        var raw = [UInt8](repeating: 0, count: 9)
        let produced = data.withUnsafeBytes {
            ZSTD_decompress(&raw, 9, $0.baseAddress! + start, compressed)
        }
        XCTAssertEqual(produced, 9)
        let fixed = (0..<3).map { axis -> Int32 in
            let value = Int32(raw[axis * 3]) | Int32(raw[axis * 3 + 1]) << 8 | Int32(raw[axis * 3 + 2]) << 16
            return (value << 8) >> 8
        }
        XCTAssertEqual(fixed, [4096, -8192, 12288])
        XCTAssertEqual(data.prefix(4), Data("NGSP".utf8))
        XCTAssertEqual(data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }, 4)
    }

    func testSubsetWritesOnlyTheRowsEmitted() throws {
        let points = Self.scene(count: 1_000, restCount: 9, seed: 5)
        let kept = points.enumerated().filter { $0.offset % 3 != 0 }.map(\.element)
        let url = directory.appendingPathComponent("subset.spz")
        _ = try SplatSPZSceneWriter.write(kept, to: url)
        let read = try Self.read(url)
        XCTAssertEqual(read.count, 666)
        try assertMatches(kept, read)
    }

    func testOutputIsDeterministic() throws {
        let points = Self.scene(count: 10_000, restCount: 45, seed: 11)
        let a = directory.appendingPathComponent("a.spz")
        let b = directory.appendingPathComponent("b.spz")
        _ = try SplatSPZSceneWriter.write(points, to: a)
        _ = try SplatSPZSceneWriter.write(points, to: b)
        XCTAssertEqual(try Data(contentsOf: a), try Data(contentsOf: b))
    }

    // MARK: Failure leaves nothing

    func testCancellationLeavesNoFile() throws {
        let points = Self.scene(count: 20_000, restCount: 45, seed: 2)
        let url = directory.appendingPathComponent("cancelled.spz")
        var checks = 0
        XCTAssertThrowsError(try SplatSPZSceneWriter.write(points, to: url, shouldCancel: {
            checks += 1
            return checks > 8
        })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testShortStreamFailsAndLeavesNoFile() throws {
        let points = Self.scene(count: 100, restCount: 0, seed: 4)
        let ply = directory.appendingPathComponent("short.ply")
        let (rowLayout, body) = try writePLY(points, to: ply)
        try FileManager.default.removeItem(at: ply)
        let url = directory.appendingPathComponent("short.spz")
        var pass = 0
        XCTAssertThrowsError(try SplatSPZSceneWriter.write(to: url, pointCount: 100, layout: rowLayout) { emit in
            pass += 1
            let rows = pass == 3 ? 99 : 100
            try body.withUnsafeBytes { try emit(UnsafeRawBufferPointer(rebasing: $0[0..<(rows * rowLayout.stride)])) }
        }) { XCTAssertEqual($0 as? SplatSPZSceneWriter.Error, .rowCountMismatch) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testNonFiniteValueIsRefused() throws {
        var points = Self.scene(count: 10, restCount: 0, seed: 6)
        points[4].position.y = .nan
        let url = directory.appendingPathComponent("nan.spz")
        XCTAssertThrowsError(try SplatSPZSceneWriter.write(points, to: url)) {
            XCTAssertEqual($0 as? SplatSPZSceneWriter.Error, .invalidValue)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Scale

    /// Opt-in: `SPZ_WRITER_BENCHMARK=1 swift test -c release --filter testLargeSceneEncode`.
    func testLargeSceneEncode() throws {
        guard ProcessInfo.processInfo.environment["SPZ_WRITER_BENCHMARK"] == "1" else {
            throw XCTSkip("Set SPZ_WRITER_BENCHMARK=1 to run")
        }
        let count = 1_600_000
        let layout = try SplatSPZRowLayout(stride: 62 * 4, floatOffsets: Self.trainerOffsets())
        let url = directory.appendingPathComponent("large.spz")
        let batch = 16_384
        var rows = [Float](repeating: 0, count: batch * 62)
        let baseline = Self.footprint().current
        let start = Date()
        let result = try SplatSPZSceneWriter.write(to: url, pointCount: count, layout: layout) { emit in
            for first in stride(from: 0, to: count, by: batch) {
                let n = min(batch, count - first)
                for row in 0..<n { Self.syntheticRow(first + row, into: &rows, at: row * 62) }
                try rows.withUnsafeBytes { try emit(UnsafeRawBufferPointer(rebasing: $0[0..<(n * 62 * 4)])) }
            }
        }
        let seconds = Date().timeIntervalSince(start)
        let peak = Self.footprint().peak
        print(String(
            format: "SPZ encode: %d splats in %.2f s, %.1f MB (%.1f B/splat), footprint %.1f MB before, peak %.1f MB",
            count, seconds, Double(result.byteCount) / 1e6, Double(result.byteCount) / Double(count),
            Double(baseline) / 1e6, Double(peak) / 1e6
        ))
        XCTAssertEqual(result.pointCount, count)
    }

    /// Opt-in: `SPZ_WRITER_REAL_PLY=/path/to/copy.ply`. Encodes a trainer PLY from its
    /// rows and compares every value read back, within the format's representable range.
    func testRealPLYRoundTrip() throws {
        guard let path = ProcessInfo.processInfo.environment["SPZ_WRITER_REAL_PLY"] else {
            throw XCTSkip("Set SPZ_WRITER_REAL_PLY to run")
        }
        let source = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: source, options: .alwaysMapped)
        let end = try XCTUnwrap(data.range(of: Data("end_header\n".utf8)))
        let header = try XCTUnwrap(String(data: data[..<end.upperBound], encoding: .ascii))
        var offsets: [String: Int] = [:]
        var stride = 0
        for line in header.split(separator: "\n") where line.hasPrefix("property float ") {
            offsets[String(line.dropFirst(15))] = stride
            stride += 4
        }
        let layout = try SplatSPZRowLayout(stride: stride, floatOffsets: offsets)
        let body = data[end.upperBound...]
        let count = body.count / stride
        let url = directory.appendingPathComponent("real.spz")
        let start = Date()
        let result = try SplatSPZSceneWriter.write(to: url, pointCount: count, layout: layout) { emit in
            try body.withUnsafeBytes { bytes in
                for first in Swift.stride(from: 0, to: count, by: 16_384) {
                    let n = min(16_384, count - first)
                    try emit(UnsafeRawBufferPointer(rebasing: bytes[(first * stride)..<((first + n) * stride)]))
                }
            }
        }
        print(String(format: "SPZ real: %d splats, %d -> %llu bytes (%.2fx) in %.2f s, peak footprint %.1f MB",
                     count, data.count, result.byteCount, Double(data.count) / Double(result.byteCount),
                     Date().timeIntervalSince(start), Double(Self.footprint().peak) / 1e6))
        let ply = try Self.readPLY(source)
        let spz = try Self.read(url)
        XCTAssertEqual(ply.count, spz.count)
        var clamped = ply
        for index in clamped.indices {
            clamped[index].scale = simd_clamp(clamped[index].scale, SIMD3(repeating: -10), SIMD3(repeating: 5.9375))
            let (dc, rest) = Self.coefficients(clamped[index].color)
            let maxDC: Float = 127.5 / (0.15 * 255)
            let d = dc.map { min(max($0, -maxDC), maxDC) }
            let r = rest.map { min(max($0, -1), 127.0 / 128) }
            clamped[index].color = r.isEmpty ? .firstOrderSphericalHarmonic(d[0], d[1], d[2])
                : .sphericalHarmonic(d[0], d[1], d[2], r)
        }
        try assertMatches(clamped, spz)
    }

    // MARK: Fixtures

    static func scene(count: Int, restCount: Int, seed: UInt64) -> [SplatScenePoint] {
        var rng = SplitMix(seed: seed)
        let edgeLogits: [Float] = [-12, -6, 0, 6, 12]
        return (0..<count).map { index in
            let position = SIMD3<Float>(rng.float(-40, 40), rng.float(-40, 40), rng.float(-40, 40))
            let scale = SIMD3<Float>(rng.float(-9.5, -1), rng.float(-6, 2), rng.float(-9.9, 5.5))
            let axis = simd_normalize(SIMD3<Float>(rng.float(-1, 1), rng.float(-1, 1), rng.float(-1, 1)) + 1e-3)
            var rotation = simd_quatf(angle: rng.float(-.pi, .pi), axis: axis)
            rotation.vector *= rng.float(0.3, 3) // Unnormalised, like trainer output.
            let opacity = index < edgeLogits.count ? edgeLogits[index] : rng.float(-8, 8)
            let dc = (rng.float(-3, 3), rng.float(-3, 3), rng.float(-3, 3))
            let color: SplatScenePoint.Color = restCount == 0
                ? .firstOrderSphericalHarmonic(dc.0, dc.1, dc.2)
                : .sphericalHarmonic(dc.0, dc.1, dc.2, (0..<restCount).map { _ in rng.float(-0.9, 0.9) })
            return SplatScenePoint(position: position, normal: .zero, color: color, opacity: opacity,
                                   scale: scale, rotation: rotation)
        }
    }

    func assertMatches(
        _ expected: [SplatScenePoint],
        _ actual: [SplatScenePoint],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(expected.count, actual.count, file: file, line: line)
        var worst = [String: Float]()
        func note(_ key: String, _ value: Float) { worst[key] = max(worst[key] ?? 0, value) }
        for (a, b) in zip(expected, actual) {
            note("position", simd_reduce_max(simd_abs(a.position - b.position)))
            note("scale", simd_reduce_max(simd_abs(a.scale - b.scale)))
            note("alpha", abs(Self.sigmoid(a.opacity) - Self.sigmoid(b.opacity)))
            let qa = simd_normalize(a.rotation.vector), qb = simd_normalize(b.rotation.vector)
            note("rotation", 2 * acos(min(1, abs(simd_dot(qa, qb)))) * 180 / .pi)
            let (dcA, restA) = Self.coefficients(a.color)
            let (dcB, restB) = Self.coefficients(b.color)
            XCTAssertEqual(restA.count, restB.count, file: file, line: line)
            note("dc", zip(dcA, dcB).map { abs($0 - $1) }.max() ?? 0)
            let dim = restA.count / 3
            for (index, pair) in zip(restA, restB).enumerated() {
                note(index % max(dim, 1) < 3 ? "sh1" : "shRest", abs(pair.0 - pair.1))
            }
        }
        XCTAssertLessThanOrEqual(worst["position"] ?? 0, Self.positionBound, file: file, line: line)
        XCTAssertLessThanOrEqual(worst["scale"] ?? 0, Self.logScaleBound, file: file, line: line)
        XCTAssertLessThanOrEqual(worst["alpha"] ?? 0, Self.alphaBound, file: file, line: line)
        XCTAssertLessThanOrEqual(worst["rotation"] ?? 0, Self.rotationBoundDegrees, file: file, line: line)
        XCTAssertLessThanOrEqual(worst["dc"] ?? 0, Self.dcBound, file: file, line: line)
        XCTAssertLessThanOrEqual(worst["sh1"] ?? 0, Self.sh1Bound, file: file, line: line)
        XCTAssertLessThanOrEqual(worst["shRest"] ?? 0, Self.shRestBound, file: file, line: line)
    }

    static func coefficients(_ color: SplatScenePoint.Color) -> ([Float], [Float]) {
        switch color {
        case .sphericalHarmonic(let r, let g, let b, let rest): ([r, g, b], rest)
        case .firstOrderSphericalHarmonic(let r, let g, let b): ([r, g, b], [])
        default: ([], [])
        }
    }

    static func sigmoid(_ x: Float) -> Float { 1 / (1 + exp(-x)) }

    static func trainerOffsets(restCount: Int = 45) -> [String: Int] {
        var names = ["x", "y", "z", "nx", "ny", "nz", "f_dc_0", "f_dc_1", "f_dc_2"]
        names += (0..<restCount).map { "f_rest_\($0)" }
        names += ["opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"]
        return Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0 * 4) })
    }

    /// Writes `points` in the trainer's binary layout; returns the layout and the body.
    func writePLY(_ points: [SplatScenePoint], to url: URL) throws -> (SplatSPZRowLayout, Data) {
        let restCount = Self.coefficients(points[0].color).1.count
        let offsets = Self.trainerOffsets(restCount: restCount)
        let names = offsets.sorted { $0.value < $1.value }.map(\.key)
        var header = "ply\nformat binary_little_endian 1.0\nelement vertex \(points.count)\n"
        for name in names { header += "property float \(name)\n" }
        header += "end_header\n"
        var body = Data(capacity: points.count * names.count * 4)
        for point in points {
            let (dc, rest) = Self.coefficients(point.color)
            var row: [Float] = [point.position.x, point.position.y, point.position.z, 0, 0, 0] + dc + rest
            row += [point.opacity, point.scale.x, point.scale.y, point.scale.z,
                    point.rotation.real, point.rotation.imag.x, point.rotation.imag.y, point.rotation.imag.z]
            row.withUnsafeBytes { body.append(contentsOf: $0) }
        }
        try (Data(header.utf8) + body).write(to: url)
        return (try SplatSPZRowLayout(stride: names.count * 4, floatOffsets: offsets), body)
    }

    static func syntheticRow(_ index: Int, into rows: inout [Float], at base: Int) {
        var rng = SplitMix(seed: UInt64(index))
        for slot in 0..<62 { rows[base + slot] = rng.float(-0.9, 0.9) }
        rows[base + 0] *= 20; rows[base + 1] *= 20; rows[base + 2] *= 20
        for slot in 55...57 { rows[base + slot] = rows[base + slot] * 4 - 5 }
    }

    static func footprint() -> (current: UInt64, peak: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return (0, 0) }
        return (info.phys_footprint, UInt64(info.ledger_phys_footprint_peak))
    }

    private func fileSize(_ url: URL) throws -> UInt64 {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
    }

    // MARK: Reading

    final class Collector: SplatSceneReaderDelegate {
        var points: [SplatScenePoint] = []
        var error: Error?
        func didStartReading(withPointCount pointCount: UInt32) {}
        func didRead(points: [SplatScenePoint]) { self.points += points }
        func didFinishReading() {}
        func didFailReading(withError error: Error?) { self.error = error ?? CancellationError() }
    }

    static func read(_ url: URL) throws -> [SplatScenePoint] {
        let collector = Collector()
        SplatSPZSceneReader(url, maximumDecodingWorkingSetBytes: Int(ES_SPZ_MAX_WORKING_BYTES)).read(to: collector)
        if let error = collector.error { throw error }
        return collector.points
    }

    static func readPLY(_ url: URL) throws -> [SplatScenePoint] {
        let collector = Collector()
        SplatPLYSceneReader(url).read(to: collector)
        if let error = collector.error { throw error }
        return collector.points
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func float(_ low: Float, _ high: Float) -> Float {
        low + (high - low) * Float(next() >> 40) / Float(1 << 24)
    }
}
