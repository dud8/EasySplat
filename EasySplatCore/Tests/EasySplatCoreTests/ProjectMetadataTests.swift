import Foundation
import XCTest
@testable import EasySplatCore

final class ProjectMetadataTests: XCTestCase {
    private func makeProjectRoot() throws -> (tempParent: URL, paths: ProjectPaths) {
        let parent = try TestFileBuilder.makeTempDir()
        let root = parent.appendingPathComponent("p.easysplatproj", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (parent, ProjectPaths(root: root))
    }

    private func encodeRaw(_ metadata: ProjectMetadata) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(metadata)
    }

    func testRoundTripMetadataAndPreservesUserEditableFields() throws {
        let (parent, paths) = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: parent) }
        let (_, receipt) = try TestFileBuilder.writeControlledVideoReceipt(paths: paths)

        let checkpoint = PipelineCheckpoint(
            stage: .trainSplat,
            updatedAt: Date(timeIntervalSince1970: 123_460),
            progressFraction: 0.5,
            message: "heartbeat",
            details: .trainSplat(TrainSplatCheckpoint(progressStep: 1_200, progressTotal: 40_000))
        )
        let metadata = ProjectMetadata(
            title: "Original",
            input: .video(files: [receipt.projectRelativePath]),
            videoInputReceipts: [receipt],
            requestedRunOptions: RequestedRunOptions(capturePath: .walkthrough, detailProfile: .highDetail),
            viewerPreferences: ViewerPreferences(isUprightFlipActive: true, photosFolderName: "Garden"),
            state: PipelineState(stage: .sfmMatching, lastError: "boom"),
            checkpoint: checkpoint,
            lastRunStartedAt: Date(timeIntervalSince1970: 123_499),
            notes: "initial notes"
        )

        try ProjectMetadataStore.save(metadata, to: paths.metadataURL)
        let loaded = try ProjectMetadataStore.load(from: paths.metadataURL)
        XCTAssertEqual(loaded.formatVersion, ProjectMetadataStore.supportedFormatVersion)
        XCTAssertEqual(loaded.title, "Original")
        XCTAssertEqual(loaded.viewerPreferences.isUprightFlipActive, true)
        XCTAssertEqual(loaded.viewerPreferences.photosFolderName, "Garden")
        if case let .trainSplat(details)? = loaded.checkpoint?.details {
            XCTAssertEqual(details.progressStep, 1_200)
            XCTAssertEqual(details.progressTotal, 40_000)
        } else {
            XCTFail("Expected trainSplat checkpoint")
        }

        var background = loaded
        background.title = "Stale"
        background.notes = "Stale"
        background.viewerPreferences.isUprightFlipActive = false
        background.state = PipelineState(stage: .trainSplat, lastError: nil)
        try ProjectMetadataStore.savePreservingUserEditableFields(background, to: paths.metadataURL)

        let merged = try ProjectMetadataStore.load(from: paths.metadataURL)
        XCTAssertEqual(merged.title, "Original")
        XCTAssertEqual(merged.notes, "initial notes")
        XCTAssertTrue(merged.viewerPreferences.isUprightFlipActive)
        XCTAssertEqual(merged.state.stage, .trainSplat)
    }

    func testFormats31To33MigrateForwardOnSave() throws {
        let (parent, paths) = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: parent) }

        for version in [31, 32, 33] {
            let legacy = ProjectMetadata(
                formatVersion: version,
                title: "Format \(version)",
                input: .video(files: [])
            )
            try encodeRaw(legacy).write(to: paths.metadataURL, options: .atomic)

            let loaded = try ProjectMetadataStore.load(from: paths.metadataURL)
            XCTAssertEqual(loaded.formatVersion, version)

            try ProjectMetadataStore.save(loaded, to: paths.metadataURL)
            let migrated = try ProjectMetadataStore.load(from: paths.metadataURL)
            XCTAssertEqual(migrated.formatVersion, ProjectMetadataStore.supportedFormatVersion)
            XCTAssertEqual(migrated.title, "Format \(version)")
        }
    }

    func testRejectsUnsupportedFormatVersionsAndSmuggledNewerFields() throws {
        let (parent, paths) = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: parent) }

        for badVersion in [30, 35] {
            try encodeRaw(ProjectMetadata(formatVersion: badVersion, title: "Bad", input: .video(files: [])))
                .write(to: paths.metadataURL, options: .atomic)
            XCTAssertThrowsError(try ProjectMetadataStore.load(from: paths.metadataURL)) { error in
                guard case ProjectMetadataStore.LoadError.unsupportedFormatVersion(let v) = error else {
                    return XCTFail("Expected unsupportedFormatVersion, got \(error)")
                }
                XCTAssertEqual(v, badVersion)
            }
        }

        let importedPlan = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(),
            input: .dataset(kind: .colmap, imagesFolder: "Originals/Photos"),
            hardware: HardwareProfile(memoryGB: 48, cpuCount: 16, gpuWorkingSetGB: 36),
            developmentOverrides: .none,
            datasetImport: RunPlanResolver.DatasetImportContext(route: .adoptDirect, imageCount: 8)
        )
        let smuggledPlan = ProjectMetadata(
            formatVersion: 31,
            title: "Smuggled plan",
            input: .video(files: []),
            resolvedRunPlan: importedPlan
        )
        try encodeRaw(smuggledPlan).write(to: paths.metadataURL, options: .atomic)
        XCTAssertThrowsError(try ProjectMetadataStore.load(from: paths.metadataURL)) { error in
            guard case ProjectMetadataStore.LoadError.unexpectedFields = error else {
                return XCTFail("Expected unexpectedFields, got \(error)")
            }
        }

        var obj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodeRaw(ProjectMetadata(formatVersion: 32, title: "T", input: .video(files: [])))) as? [String: Any]
        )
        obj["pendingPublicationID"] = UUID().uuidString
        try JSONSerialization.data(withJSONObject: obj).write(to: paths.metadataURL, options: .atomic)
        XCTAssertThrowsError(try ProjectMetadataStore.load(from: paths.metadataURL)) { error in
            guard case ProjectMetadataStore.LoadError.unexpectedFields = error else {
                return XCTFail("Expected unexpectedFields, got \(error)")
            }
        }

        let staleDone = ProjectMetadata(
            formatVersion: 33,
            title: "Stale",
            input: .video(files: []),
            state: PipelineState(stage: .done, lastError: nil),
            pendingPublicationID: UUID()
        )
        try encodeRaw(staleDone).write(to: paths.metadataURL, options: .atomic)
        XCTAssertThrowsError(try ProjectMetadataStore.load(from: paths.metadataURL)) { error in
            guard case ProjectMetadataStore.LoadError.invalidPendingPublicationID = error else {
                return XCTFail("Expected invalidPendingPublicationID, got \(error)")
            }
        }
    }

    func testValidatesRunPlanCrossClipBindingAndCheckpointNamespaces() throws {
        let (parent, paths) = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: parent) }

        let first = try TestFileBuilder.writeControlledVideoReceipt(paths: paths, index: 0, bytes: Data("a".utf8))
        let second = try TestFileBuilder.writeControlledVideoReceipt(paths: paths, index: 1, bytes: Data("b".utf8))
        let input = InputSpec.video(files: [first.receipt.projectRelativePath, second.receipt.projectRelativePath])
        let options = RequestedRunOptions(capturePath: .orbit, detailProfile: .balanced, inputOrdering: .continuous)
        var plan = RunPlanResolver.resolve(
            requestedOptions: options,
            input: input,
            hardware: HardwareProfile(memoryGB: 48, cpuCount: 16, gpuWorkingSetGB: 36),
            developmentOverrides: .none
        )
        XCTAssertTrue(plan.requiresCrossClipRetrieval)
        plan.requiresCrossClipRetrieval = false

        let badCrossClip = ProjectMetadata(
            title: "Mismatch",
            input: input,
            videoInputReceipts: [first.receipt, second.receipt],
            requestedRunOptions: options,
            resolvedRunPlan: plan
        )
        XCTAssertThrowsError(try ProjectMetadataStore.save(badCrossClip, to: paths.metadataURL)) { error in
            guard case ProjectMetadataStore.LoadError.invalidResolvedRunPlan = error else {
                return XCTFail("Expected invalidResolvedRunPlan, got \(error)")
            }
        }

        let badCheckpoint = ProjectMetadata(
            title: "Wrong namespace",
            input: .video(files: []),
            checkpoint: PipelineCheckpoint(
                stage: .exportSplat,
                updatedAt: Date(),
                progressFraction: 1,
                message: "export",
                details: .exportSplat(ExportSplatCheckpoint(outputPath: "Training/splat.ply", sourcePath: "Training/msplat/splat.ply", sizeBytes: 1_024))
            )
        )
        XCTAssertThrowsError(try ProjectMetadataStore.save(badCheckpoint, to: paths.metadataURL)) { error in
            guard case ProjectMetadataStore.LoadError.invalidArtifactNamespace = error else {
                return XCTFail("Expected invalidArtifactNamespace, got \(error)")
            }
        }
    }

    func testCorruptGeometryRecoveryIsRejectedOnSaveButDroppedOnLoad() throws {
        let (parent, paths) = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: parent) }

        let badRecovery = GeometryRecoveryState(
            selectedFramesDigest: String(repeating: "a", count: 64),
            orderedImageNames: ["frame_000001.jpg", "frame_000002.jpg", "frame_000003.jpg"],
            activeBackend: .colmap,
            mappingAttemptCount: -1,
            mappingFallbackReasons: [],
            colmapComputeMode: .cpu,
            plannedIncrementalCadence: .balancedGlobal,
            activeIncrementalCadence: .balancedGlobal
        )
        let metadata = ProjectMetadata(
            title: "Recovery",
            input: .video(files: []),
            geometryRecovery: badRecovery
        )

        XCTAssertThrowsError(try ProjectMetadataStore.save(metadata, to: paths.metadataURL)) { error in
            guard case ProjectMetadataStore.LoadError.invalidGeometryRecovery = error else {
                return XCTFail("Expected invalidGeometryRecovery, got \(error)")
            }
        }

        try encodeRaw(metadata).write(to: paths.metadataURL, options: .atomic)
        let loaded = try ProjectMetadataStore.load(from: paths.metadataURL)
        XCTAssertNil(loaded.geometryRecovery)
    }

    func testViewerLevelingSupportsFullRangeAndLegacyJSON() throws {
        let legacy = try JSONDecoder().decode(
            ViewerPreferences.self,
            from: Data(#"{"isUprightFlipActive":true,"leveling":{"pitchDegrees":-15,"rollDegrees":12.5}}"#.utf8)
        )
        XCTAssertEqual(legacy.leveling, ViewerLeveling(pitchDegrees: -15, rollDegrees: 12.5, yawDegrees: 0))

        let full = ViewerLeveling(pitchDegrees: -135, rollDegrees: 180, yawDegrees: -90)
        let roundTripped = try JSONDecoder().decode(
            ViewerPreferences.self,
            from: JSONEncoder().encode(ViewerPreferences(leveling: full))
        )
        XCTAssertEqual(roundTripped.leveling, full)

        let outOfRange = try JSONDecoder().decode(
            ViewerPreferences.self,
            from: Data(#"{"isUprightFlipActive":false,"leveling":{"pitchDegrees":0,"rollDegrees":0,"yawDegrees":200}}"#.utf8)
        )
        XCTAssertNil(outOfRange.leveling)
    }
}
