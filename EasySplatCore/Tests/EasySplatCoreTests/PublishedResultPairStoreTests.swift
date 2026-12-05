import Darwin
import Foundation
import XCTest
@testable import EasySplatCore

final class PublishedResultPairStoreTests: XCTestCase {
    private func makeProject() throws -> (tempRoot: URL, paths: ProjectPaths) {
        let tempRoot = try TestFileBuilder.makeTempDir()
        let projectRoot = tempRoot.appendingPathComponent("Test.easysplatproj", isDirectory: true)
        let paths = ProjectPaths(root: projectRoot)
        try paths.ensureDirectories()
        return (tempRoot, paths)
    }

    private func writeSplat(at url: URL, x: Float) throws -> ValidatedPlyArtifactEvidence {
        try TestFileBuilder.writeMinimalPly(at: url, vertexCount: 1, xOffset: x)
        XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
        return try ProjectArtifactValidator.validatedPlyEvidence(at: url)
    }

    private func makeReceipt(
        evidence: ValidatedPlyArtifactEvidence,
        publicationID: UUID = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!,
        createToViewerReadySeconds: Double? = nil
    ) -> PublishedSplatReceipt {
        let options = RequestedRunOptions(
            capturePath: .orbit,
            detailProfile: .balanced,
            cameraGrouping: .sameCameraAndLens,
            lensProjection: .perspective,
            inputOrdering: .automatic,
            resourcePolicy: .maximumPerformance,
            photoSelection: .useAllValidPhotos
        )
        let plan = RunPlanResolver.resolve(
            requestedOptions: options,
            input: .photos(folder: "Inputs/photos"),
            hardware: HardwareProfile(memoryGB: 48, cpuCount: 16, gpuWorkingSetGB: 36),
            developmentOverrides: .none
        )
        return PublishedSplatReceipt(
            publicationID: publicationID,
            projectID: UUID(uuidString: "99999999-8888-4777-8666-555555555555")!,
            publishedAt: Date(timeIntervalSince1970: 1_767_225_600),
            outputEvidence: evidence,
            lineage: PublishedSplatLineage(
                trainingManifestSHA256: String(repeating: "b", count: 64),
                trainingInputDigest: String(repeating: "c", count: 64),
                trainingGeometryDigest: String(repeating: "d", count: 64)
            ),
            presentation: PublishedResultPresentation(
                requestedRunOptions: options,
                resolvedRunPlan: plan,
                reconstruction: PublishedReconstructionSummary(
                    registeredViewCount: 18, totalViewCount: 20, pointCount: 45_678, observationCount: 123_456,
                    medianPixelResidual: 0.42, p90PixelResidual: 1.25, solverVersion: "COLMAP 3.12",
                    modelVersion: "classic-incremental", cameraModel: "SIMPLE_RADIAL",
                    residualProvenance: "colmap-text-tracks-v1", usedPartialCoverageAcceptance: true,
                    secondLargestModelRegisteredViewCount: 2
                ),
                orientation: PublishedOrientationSummary(
                    status: .verified,
                    openingDirection: CanonicalDirection(x: 0, y: 0, z: -1),
                    allowsViewOnlyUprightFlip: false
                ),
                stageTimings: [
                    StageTimingRecord(
                        stage: .trainSplat,
                        startedAt: Date(timeIntervalSince1970: 1_767_225_100),
                        durationSeconds: 95.5
                    ),
                ],
                autoTunerSnapshot: PublishedAutoTunerSnapshot(resolvedRunPlan: plan),
                trainerVersion: "msplat-test",
                runtimeVersion: "runtime-test",
                completedIteration: 12_345,
                trainingDurationSeconds: 12.5,
                createToViewerReadySeconds: createToViewerReadySeconds
            )
        )
    }

    private func fileMode(at url: URL) -> mode_t? {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return nil }
        return st.st_mode & 0o7777
    }

    func testReconcileIfPresentAllowsMissingOutputAndRejectsFileOutput() throws {
        let tempRoot = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let paths = ProjectPaths(root: tempRoot)

        XCTAssertNoThrow(try PublishedResultPairStore.reconcileIfPresent(projectPaths: paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.outputURL.path))

        TestFileBuilder.createFile(at: paths.outputURL, data: Data("not a dir".utf8))
        XCTAssertThrowsError(try PublishedResultPairStore.reconcileIfPresent(projectPaths: paths)) { error in
            XCTAssertEqual(error as? PublishedResultPairError, .unsafeOutput)
        }
    }

    func testMissingIncompleteValidAndTamperedPairs() throws {
        let (tempRoot, paths) = try makeProject()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        XCTAssertEqual(try PublishedResultPairStore.resolve(projectPaths: paths), .unavailable(.missingPair))

        let source = paths.trainingURL.appendingPathComponent("source.ply")
        let evidence = try writeSplat(at: source, x: 1)

        try FileManager.default.copyItem(at: source, to: paths.outputSplatURL)
        XCTAssertEqual(Darwin.chmod(paths.outputSplatURL.path, 0o600), 0)
        XCTAssertEqual(try PublishedResultPairStore.resolve(projectPaths: paths), .unavailable(.incompletePair))

        try Data("not json".utf8).write(to: paths.outputSplatReceiptURL)
        XCTAssertEqual(try PublishedResultPairStore.resolve(projectPaths: paths), .unavailable(.invalidReceipt))

        try FileManager.default.removeItem(at: paths.outputSplatURL)
        try FileManager.default.removeItem(at: paths.outputSplatReceiptURL)
        let receipt = makeReceipt(evidence: evidence)
        let published = try PublishedResultPairStore.publish(sourceURL: source, receipt: receipt, projectPaths: paths)
        XCTAssertEqual(published.receipt, receipt)
        XCTAssertEqual(published.outputEvidence, evidence)
        XCTAssertEqual(fileMode(at: paths.outputSplatURL), 0o600)
        XCTAssertEqual(fileMode(at: paths.outputSplatReceiptURL), 0o600)
        XCTAssertEqual(try PublishedResultPairStore.resolve(projectPaths: paths), .available(published))

        var bytes = try Data(contentsOf: paths.outputSplatURL)
        bytes[bytes.count - 1] ^= 0x01
        try bytes.write(to: paths.outputSplatURL)
        XCTAssertEqual(try PublishedResultPairStore.resolve(projectPaths: paths), .unavailable(.evidenceMismatch))
    }

    func testPublishRejectsExternalSourceAndMismatchedReceipt() throws {
        let (tempRoot, paths) = try makeProject()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let outside = tempRoot.appendingPathComponent("outside.ply")
        let outsideEvidence = try writeSplat(at: outside, x: 1)
        XCTAssertThrowsError(
            try PublishedResultPairStore.publish(
                sourceURL: outside,
                receipt: makeReceipt(evidence: outsideEvidence),
                projectPaths: paths
            )
        ) { error in
            XCTAssertEqual(error as? PublishedResultPairError, .invalidSource)
        }

        let inside = paths.trainingURL.appendingPathComponent("inside.ply")
        let insideEvidence = try writeSplat(at: inside, x: 2)
        let other = paths.trainingURL.appendingPathComponent("other.ply")
        let otherEvidence = try writeSplat(at: other, x: 9)
        XCTAssertNotEqual(insideEvidence, otherEvidence)
        XCTAssertThrowsError(
            try PublishedResultPairStore.publish(
                sourceURL: inside,
                receipt: makeReceipt(evidence: otherEvidence),
                projectPaths: paths
            )
        ) { error in
            XCTAssertEqual(error as? PublishedResultPairError, .invalidSource)
        }
    }

    func testSecondPublishReplacesPairAndRejectsReusedPublicationIDForDifferentBytes() throws {
        let (tempRoot, paths) = try makeProject()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let sourceA = paths.trainingURL.appendingPathComponent("a.ply")
        let sourceB = paths.trainingURL.appendingPathComponent("b.ply")
        let evA = try writeSplat(at: sourceA, x: 1)
        let evB = try writeSplat(at: sourceB, x: 5)
        let idA = UUID()
        let idB = UUID()

        let first = try PublishedResultPairStore.publish(
            sourceURL: sourceA,
            receipt: makeReceipt(evidence: evA, publicationID: idA),
            projectPaths: paths
        )
        XCTAssertEqual(first.outputEvidence, evA)

        XCTAssertThrowsError(
            try PublishedResultPairStore.publish(
                sourceURL: sourceB,
                receipt: makeReceipt(evidence: evB, publicationID: idA),
                projectPaths: paths
            )
        ) { error in
            guard case PublishedResultPairError.publicationConflict = error else {
                return XCTFail("Expected publicationConflict, got \(error)")
            }
        }

        let second = try PublishedResultPairStore.publish(
            sourceURL: sourceB,
            receipt: makeReceipt(evidence: evB, publicationID: idB),
            projectPaths: paths
        )
        XCTAssertEqual(second.outputEvidence, evB)
        XCTAssertEqual(try PublishedResultPairStore.resolve(projectPaths: paths), .available(second))
    }

    func testRecordFirstViewerReadyTimingAndGenerationBoundCommit() throws {
        let (tempRoot, paths) = try makeProject()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let source = paths.trainingURL.appendingPathComponent("source.ply")
        let evidence = try writeSplat(at: source, x: 3)
        let pubID = UUID()
        let published = try PublishedResultPairStore.publish(
            sourceURL: source,
            receipt: makeReceipt(evidence: evidence, publicationID: pubID, createToViewerReadySeconds: nil),
            projectPaths: paths
        )
        let gen = try XCTUnwrap(published.generation)

        let updated = try PublishedResultPairStore.recordFirstViewerReadyTiming(
            117.75,
            expectedPublicationID: pubID,
            expectedGeneration: gen,
            projectPaths: paths
        )
        XCTAssertEqual(updated.receipt.presentation.createToViewerReadySeconds, 117.75)

        XCTAssertThrowsError(
            try PublishedResultPairStore.recordFirstViewerReadyTiming(
                150.0,
                expectedPublicationID: pubID,
                expectedGeneration: updated.generation,
                projectPaths: paths
            )
        ) { error in
            guard case PublishedResultPairError.publicationConflict = error else {
                return XCTFail("Expected publicationConflict, got \(error)")
            }
        }

        var ranAfterValidation = false
        let committed = try PublishedResultPairStore.commitReceiptBoundStateIf(
            projectPaths: paths,
            expectedGeneration: try XCTUnwrap(updated.generation),
            expectedViewerReadySeconds: 117.75
        ) {
            ranAfterValidation = true
        }
        XCTAssertTrue(committed)
        XCTAssertTrue(ranAfterValidation)

        XCTAssertThrowsError(
            try PublishedResultPairStore.commitReceiptBoundStateIf(
                projectPaths: paths,
                expectedGeneration: gen,
                expectedViewerReadySeconds: 117.75,
                allowingFirstViewerTimingTransition: false
            ) {}
        ) { error in
            guard case PublishedResultPairError.publicationConflict = error else {
                return XCTFail("Expected publicationConflict, got \(error)")
            }
        }
    }
}
