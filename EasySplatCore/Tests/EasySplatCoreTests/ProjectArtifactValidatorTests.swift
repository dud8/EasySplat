import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import EasySplatCore

final class ProjectArtifactValidatorTests: XCTestCase {
    func testValidatePlyFileRejectsEmptyHeaderOnlyZeroVertexAndXYZOnly() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let missing = root.appendingPathComponent("missing.ply")
        XCTAssertEqual(ProjectArtifactValidator.validatePlyFile(at: missing), .missing)

        let empty = root.appendingPathComponent("empty.ply")
        TestFileBuilder.createFile(at: empty)
        XCTAssertEqual(ProjectArtifactValidator.validatePlyFile(at: empty), .corrupt(reason: "empty.ply is empty"))

        let headerOnly = root.appendingPathComponent("header-only.ply")
        let minimalURL = root.appendingPathComponent("minimal.ply")
        try TestFileBuilder.writeMinimalPly(at: minimalURL, vertexCount: 1)
        let minimalText = try String(contentsOf: minimalURL, encoding: .utf8)
        let headerText = minimalText.components(separatedBy: "end_header\n")[0] + "end_header\n"
        try headerText.write(to: headerOnly, atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectArtifactValidator.validatePlyFile(at: headerOnly), .corrupt(reason: "header-only.ply has no vertex data"))

        let zeroVertex = root.appendingPathComponent("zero.ply")
        try "ply\nformat ascii 1.0\nelement vertex 0\nend_header\n".write(to: zeroVertex, atomically: true, encoding: .utf8)
        XCTAssertEqual(ProjectArtifactValidator.validatePlyFile(at: zeroVertex), .corrupt(reason: "zero.ply has invalid vertex count"))

        let xyzOnly = root.appendingPathComponent("xyz.ply")
        try TestFileBuilder.writeXYZOnlyPly(at: xyzOnly)
        XCTAssertEqual(
            ProjectArtifactValidator.validatePlyFile(at: xyzOnly),
            .corrupt(reason: "xyz.ply is missing Gaussian splat property f_dc_0")
        )
    }

    func testValidatePlyFileRejectsWrongPropertyTypesAndTruncatedBody() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let canonicalURL = root.appendingPathComponent("canonical.ply")
        try TestFileBuilder.writeMinimalPly(at: canonicalURL, vertexCount: 2)
        let canonical = try String(contentsOf: canonicalURL, encoding: .utf8)

        let wrongType = root.appendingPathComponent("double-opacity.ply")
        try canonical.replacingOccurrences(of: "property float opacity\n", with: "property double opacity\n")
            .write(to: wrongType, atomically: true, encoding: .utf8)
        if case .corrupt = ProjectArtifactValidator.validatePlyFile(at: wrongType) {} else {
            XCTFail("Expected wrong property type to be corrupt")
        }

        let extraColumn = root.appendingPathComponent("extra-col.ply")
        try canonical.replacingOccurrences(
            of: "0.0 0 0 1 1 1 -4 -4 -4 1 1 0 0 0",
            with: "0.0 0 0 1 1 1 -4 -4 -4 1 1 0 0 0 99"
        ).write(to: extraColumn, atomically: true, encoding: .utf8)
        if case .corrupt = ProjectArtifactValidator.validatePlyFile(at: extraColumn) {} else {
            XCTFail("Expected extra ASCII column to be corrupt")
        }

        let binaryURL = root.appendingPathComponent("binary.ply")
        let binaryHeader = """
        ply
        format binary_little_endian 1.0
        element vertex 1
        property float x
        property float y
        property float z
        property float f_dc_0
        property float f_dc_1
        property float f_dc_2
        property float scale_0
        property float scale_1
        property float scale_2
        property float opacity
        property float rot_0
        property float rot_1
        property float rot_2
        property float rot_3
        end_header
        """
        let floats: [Float] = [1, 2, 3, 1, 1, 1, -4, -4, -4, 1, 1, 0, 0, 0]
        var binaryData = Data(binaryHeader.utf8)
        binaryData.append(0x0A)
        floats.withUnsafeBytes { binaryData.append(contentsOf: $0) }
        try binaryData.write(to: binaryURL)
        XCTAssertEqual(ProjectArtifactValidator.validatePlyFile(at: binaryURL), .valid)

        let truncatedURL = root.appendingPathComponent("truncated.ply")
        try binaryData.dropLast(1).write(to: truncatedURL)
        if case .corrupt = ProjectArtifactValidator.validatePlyFile(at: truncatedURL) {} else {
            XCTFail("Expected truncated binary PLY to be corrupt")
        }
    }

    func testValidatedPlyEvidenceAndResolveValidatedOutput() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ProjectPaths(root: root.appendingPathComponent("Proj.easysplatproj", isDirectory: true))
        try paths.ensureDirectories()

        try TestFileBuilder.writeMinimalPly(at: paths.outputSplatURL, vertexCount: 3, xOffset: 2)
        let data = try Data(contentsOf: paths.outputSplatURL)
        let expectedSHA = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        let evidence = try ProjectArtifactValidator.validatedPlyEvidence(at: paths.outputSplatURL)
        XCTAssertEqual(evidence.vertexCount, 3)
        XCTAssertEqual(evidence.format, "ascii")
        XCTAssertEqual(evidence.byteCount, UInt64(data.count))
        XCTAssertEqual(evidence.sha256, expectedSHA)

        let resolved = try ProjectArtifactValidator.resolveValidatedOutputPly(paths: paths, relativePath: "Output/splat.ply")
        XCTAssertEqual(resolved.standardizedFileURL, paths.outputSplatURL.standardizedFileURL)

        XCTAssertThrowsError(
            try ProjectArtifactValidator.resolveValidatedOutputPly(paths: paths, relativePath: "../outside.ply")
        )
    }

    func testPublishValidatedPlyCopiesAtomicallyAndRejectsInvalidOrConflictingDestination() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("source.ply")
        try TestFileBuilder.writeMinimalPly(at: source, vertexCount: 2)
        let dest = root.appendingPathComponent("exported/final.ply")
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        let expectation = try ProjectArtifactValidator.captureUserSelectedPlyDestination(at: dest)
        let evidence = try ProjectArtifactValidator.publishValidatedPly(
            from: source,
            to: dest,
            destinationKind: .userSelected,
            destinationExpectation: expectation
        )
        XCTAssertEqual(evidence.vertexCount, 2)
        XCTAssertEqual(try Data(contentsOf: dest), try Data(contentsOf: source))

        let badSource = root.appendingPathComponent("bad.ply")
        try TestFileBuilder.writeXYZOnlyPly(at: badSource)
        XCTAssertThrowsError(try ProjectArtifactValidator.publishValidatedPly(from: badSource, to: dest))
        XCTAssertEqual(ProjectArtifactValidator.validatePlyFile(at: dest), .valid)

        let wrongExpected = ExpectedPlyArtifactIdentity(
            byteCount: evidence.byteCount + 1,
            vertexCount: evidence.vertexCount,
            sha256: evidence.sha256
        )
        let guardedDest = root.appendingPathComponent("exported/guarded.ply")
        try Data("preexisting".utf8).write(to: guardedDest)
        XCTAssertThrowsError(
            try ProjectArtifactValidator.publishValidatedPly(
                from: source,
                to: guardedDest,
                expected: wrongExpected,
                destinationKind: .userSelected
            )
        )
        XCTAssertEqual(try Data(contentsOf: guardedDest), Data("preexisting".utf8))
    }
}
