import Foundation
import XCTest
@testable import EasySplatCore

final class ProjectPathsTests: XCTestCase {
    func testEnsureDirectoriesCreatesAllPaths() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ProjectPaths(root: root)

        try paths.ensureDirectories()

        let fm = FileManager.default
        for url in [
            paths.originalsURL,
            paths.framesRawURL,
            paths.framesSelectedURL,
            paths.colmapSparseURL,
            paths.trainingURL,
            paths.msplatCheckpointURL,
            paths.msplatOutputURL.deletingLastPathComponent(),
            paths.trainingURL.appendingPathComponent("msplat_dataset/sparse/0", isDirectory: true),
            paths.outputURL,
            paths.logsURL,
        ] {
            XCTAssertTrue(fm.fileExists(atPath: url.path), "Missing \(url.path)")
        }
        XCTAssertEqual(paths.importedPhotosURL.lastPathComponent, "Photos")
    }

    func testResolveProjectRelativePathAcceptsNestedAndEnumeratedAlias() throws {
        let parent = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let originalRoot = parent.appendingPathComponent("Project.easysplatproj", isDirectory: true)
        try ProjectPaths(root: originalRoot).ensureDirectories()

        let resolved = try ProjectPaths(root: originalRoot).resolveProjectRelativePath("Output/splat.ply")
        XCTAssertEqual(
            resolved.standardizedFileURL,
            originalRoot.appendingPathComponent("Output/splat.ply").standardizedFileURL
        )

        let enumeratedRoot = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent == originalRoot.lastPathComponent }
        )
        let missingLeaf = try ProjectPaths(root: enumeratedRoot).resolveProjectRelativePath("SfM/colmap/sparse/0")
        XCTAssertEqual(missingLeaf.lastPathComponent, "0")
    }

    func testResolveProjectRelativePathRejectsTraversalAndEmpty() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ProjectPaths(root: root)

        for value in ["", "   ", "/tmp/splat.ply", "../splat.ply", "Output/../splat.ply", "Output//splat.ply", "./Output/splat.ply"] {
            XCTAssertThrowsError(try paths.resolveProjectRelativePath(value), "Expected rejection for \(value)")
        }
    }

    func testProjectRelativePathRoundTripsAndHandlesPrivateTmpAlias() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/EasySplat-ProjectPaths-\(UUID().uuidString).easysplatproj",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ProjectPaths(root: root)
        try paths.ensureDirectories()

        let artifact = paths.framesSelectedURL.appendingPathComponent("frame_000001.jpg")
        try Data([0x01]).write(to: artifact)
        let rel = try paths.projectRelativePath(for: artifact)
        XCTAssertEqual(rel, "Frames/selected/frame_000001.jpg")
        XCTAssertEqual(try paths.resolveProjectRelativePath(rel), artifact.standardizedFileURL)
        XCTAssertEqual(try paths.projectRelativePath(for: paths.colmapDatabaseURL), "SfM/colmap/database.db")

        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).jpg")
        XCTAssertThrowsError(try paths.projectRelativePath(for: outside))
    }

    func testRejectsEscapingSymlinksOnResolveAndEnsureDirectories() throws {
        let parent = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }

        let rootA = parent.appendingPathComponent("A.easysplatproj", isDirectory: true)
        let outside = parent.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: rootA.appendingPathComponent("Output", isDirectory: true),
            withDestinationURL: outside
        )
        XCTAssertThrowsError(try ProjectPaths(root: rootA).resolveProjectRelativePath("Output/splat.ply"))

        try FileManager.default.createSymbolicLink(
            at: rootA.appendingPathComponent("dangling.ply"),
            withDestinationURL: outside.appendingPathComponent("missing.ply")
        )
        XCTAssertThrowsError(try ProjectPaths(root: rootA).resolveProjectRelativePath("dangling.ply"))

        for symlinkSubpath in ["Training", "Training/checkpoints", "Training/msplat", "Training/checkpoints/msplat"] {
            let rootB = parent.appendingPathComponent("\(UUID().uuidString).easysplatproj", isDirectory: true)
            let linkURL = rootB.appendingPathComponent(symlinkSubpath, isDirectory: true)
            try FileManager.default.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outside)

            XCTAssertThrowsError(try ProjectPaths(root: rootB).ensureDirectories(), symlinkSubpath)
            XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: outside.path)).isEmpty)
        }
    }
}
