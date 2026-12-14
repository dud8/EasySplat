import CryptoKit
import Darwin
import Foundation

enum Da3LearnedPointInitializer {
    enum Error: Swift.Error, LocalizedError, Equatable {
        case invalidLimit
        case malformedPoint(line: Int)
        case pointCount(expected: Int, actual: Int)
        case malformedCanonicalPoint(line: Int)
        case digestMismatch

        var errorDescription: String? {
            switch self {
            case .invalidLimit:
                return "The learned point limit is invalid."
            case .malformedPoint(let line):
                return "The learned point initializer is malformed at line \(line)."
            case .pointCount(let expected, let actual):
                return "The learned point initializer contains \(actual) points; expected \(expected)."
            case .malformedCanonicalPoint(let line):
                return "The refined point model is malformed at line \(line)."
            case .digestMismatch:
                return "The learned point initializer no longer matches accepted geometry."
            }
        }
    }

    struct Validation: Equatable {
        let pointCount: Int
        let sha256: String
    }

    private struct Point {
        let x: Double
        let y: Double
        let z: Double
        let red: Int
        let green: Int
        let blue: Int
    }

    @discardableResult
    static func validate(
        learnedPointsURL: URL,
        expectedPointCount: Int,
        maximumPointCount: Int,
        expectedSHA256: String? = nil
    ) throws -> Int {
        try inspect(
            learnedPointsURL: learnedPointsURL,
            expectedPointCount: expectedPointCount,
            maximumPointCount: maximumPointCount,
            expectedSHA256: expectedSHA256
        ).pointCount
    }

    static func inspect(
        learnedPointsURL: URL,
        expectedPointCount: Int,
        maximumPointCount: Int,
        expectedSHA256: String? = nil
    ) throws -> Validation {
        let loaded = try load(
            learnedPointsURL: learnedPointsURL,
            expectedPointCount: expectedPointCount,
            maximumPointCount: maximumPointCount,
            expectedSHA256: expectedSHA256
        )
        return Validation(pointCount: loaded.points.count, sha256: loaded.sha256)
    }

    @discardableResult
    static func merge(
        learnedPointsURL: URL,
        into canonicalPointsURL: URL,
        expectedPointCount: Int,
        maximumPointCount: Int,
        expectedSHA256: String? = nil
    ) throws -> Int {
        let learned = try load(
            learnedPointsURL: learnedPointsURL,
            expectedPointCount: expectedPointCount,
            maximumPointCount: maximumPointCount,
            expectedSHA256: expectedSHA256
        ).points
        let maximumCanonicalBytes = 512 * 1_024 * 1_024
        var maximumID: Int64 = 0
        var endsWithNewline = false
        let validationReader = try BoundedUTF8LineReader(
            at: canonicalPointsURL,
            maximumBytes: maximumCanonicalBytes
        )
        do {
            while let record = try validationReader.next() {
                endsWithNewline = record.terminator != .endOfFile
                if let identifier = try parseCanonicalPointID(from: record.text, lineNumber: record.number) {
                    maximumID = max(maximumID, identifier)
                }
            }
        } catch BoundedUTF8LineReader.Error.invalidUTF8 {
            throw Error.malformedCanonicalPoint(line: 0)
        }
        guard maximumID <= Int64.max - Int64(learned.count) else {
            throw Error.malformedCanonicalPoint(line: 0)
        }

        let tempURL = canonicalPointsURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(canonicalPointsURL.lastPathComponent).da3-merge-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let copyReader = try BoundedUTF8LineReader(
            at: canonicalPointsURL,
            maximumBytes: maximumCanonicalBytes
        )
        let writer = try BufferedUTF8LineWriter(at: tempURL)
        do {
            while let record = try copyReader.next() {
                try writer.write(record)
            }
        } catch BoundedUTF8LineReader.Error.invalidUTF8 {
            throw Error.malformedCanonicalPoint(line: 0)
        }
        if !endsWithNewline {
            try writer.write(.lf)
        }
        try writer.write(fragment: "# DA3 confidence-filtered initialization points; no measured tracks.\n")
        for (offset, point) in learned.enumerated() {
            let identifier = maximumID + Int64(offset) + 1
            try writer.write(
                fragment: "\(identifier) \(point.x) \(point.y) \(point.z) "
                    + "\(point.red) \(point.green) \(point.blue) -1.0\n"
            )
        }
        try writer.finish()
        guard Darwin.rename(tempURL.path, canonicalPointsURL.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return learned.count
    }

    private static func parseCanonicalPointID(from rawLine: String, lineNumber: Int) throws -> Int64? {
        let utf8 = rawLine.utf8
        var index = utf8.startIndex
        func isWhitespace(_ i: String.Index) -> Bool {
            let byte = utf8[i]
            return byte < 0x80 ? (byte == 0x20 || (0x09...0x0D).contains(byte)) : rawLine[i].isWhitespace
        }
        func advance(_ i: inout String.Index) {
            if utf8[i] < 0x80 {
                let next = utf8.index(after: i)
                if next < utf8.endIndex, utf8[next] >= 0x80 {
                    rawLine.formIndex(after: &i)
                } else {
                    i = next
                }
            } else {
                rawLine.formIndex(after: &i)
            }
        }
        while index < rawLine.endIndex, isWhitespace(index) { advance(&index) }
        guard index < rawLine.endIndex, utf8[index] != 0x23 else { return nil }
        var fieldCount = 0
        var firstField: Substring?
        while index < rawLine.endIndex {
            let start = index
            while index < rawLine.endIndex, !isWhitespace(index) { advance(&index) }
            if fieldCount == 0 { firstField = rawLine[start..<index] }
            fieldCount += 1
            while index < rawLine.endIndex, isWhitespace(index) { advance(&index) }
        }
        guard fieldCount >= 10,
              fieldCount.isMultiple(of: 2),
              let firstField,
              let identifier = Int64(firstField),
              identifier > 0 else {
            throw Error.malformedCanonicalPoint(line: lineNumber)
        }
        return identifier
    }

    private static func load(
        learnedPointsURL: URL,
        expectedPointCount: Int,
        maximumPointCount: Int,
        expectedSHA256: String?
    ) throws -> (points: [Point], sha256: String) {
        guard expectedPointCount > 0,
              maximumPointCount > 0,
              expectedPointCount <= maximumPointCount else {
            throw Error.invalidLimit
        }
        let byteEstimate = maximumPointCount.multipliedReportingOverflow(by: 192)
        let maximumBytes = byteEstimate.overflow
            ? 64 * 1_024 * 1_024
            : min(64 * 1_024 * 1_024, max(4_096, byteEstimate.partialValue))
        let data = try BoundedFileReader.readRegularFile(
            at: learnedPointsURL,
            maximumBytes: maximumBytes
        )
        let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let expectedSHA256, sha256 != expectedSHA256 {
            throw Error.digestMismatch
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw Error.malformedPoint(line: 0)
        }
        var points: [Point] = []
        points.reserveCapacity(expectedPointCount)
        for (offset, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 8,
                  let identifier = Int(fields[0]),
                  identifier == points.count + 1,
                  let x = Double(fields[1]), x.isFinite,
                  let y = Double(fields[2]), y.isFinite,
                  let z = Double(fields[3]), z.isFinite,
                  safeForNativeDistanceMath(x, y, z),
                  let red = Int(fields[4]), (0...255).contains(red),
                  let green = Int(fields[5]), (0...255).contains(green),
                  let blue = Int(fields[6]), (0...255).contains(blue),
                  let error = Double(fields[7]), error == -1.0,
                  points.count < maximumPointCount else {
                throw Error.malformedPoint(line: offset + 1)
            }
            points.append(Point(x: x, y: y, z: z, red: red, green: green, blue: blue))
        }
        guard points.count == expectedPointCount else {
            throw Error.pointCount(expected: expectedPointCount, actual: points.count)
        }
        return (points, sha256)
    }

    private static func safeForNativeDistanceMath(_ x: Double, _ y: Double, _ z: Double) -> Bool {
        let limit = sqrt(Double(Float.greatestFiniteMagnitude) / 16.0)
        return abs(x) <= limit && abs(y) <= limit && abs(z) <= limit
    }
}
