import AVFoundation
import Darwin
import Foundation
import XCTest
@testable import EasySplatCore

final class VideoTrimTests: XCTestCase {
    private static let frameTimes = (0..<80).map { Double($0) / 10 }
    private static let policy = VideoFrameAnalysisPolicy(targetFrameCeiling: 30, targetFPS: 3, maximumConcurrentDecoders: 1)

    private func makeClip(in root: URL, name: String = "clip.mov") async throws -> URL {
        let url = root.appendingPathComponent(name)
        do {
            try await TestVideoBuilder.writeH264(
                to: url,
                times: Self.frameTimes,
                levels: Self.frameTimes.indices.map { UInt8(16 + ($0 * 3) % 220) },
                expectedFrameRate: 10,
                keyFrameInterval: 10,
                requireH264: true
            )
        } catch TestVideoBuilder.FixtureError.unsupportedCodec(let reason) {
            // headless CI VMs occassionally have no VideoToolbox H264 encoder, skip cleanly when that happens
            throw XCTSkip(reason)
        }
        return url
    }

    private func snap(_ range: VideoTrimRange, in url: URL) async throws -> VideoInputTrim? {
        let source = try await FrameExtractor().inspect(url)
        return try VideoInputTrim.snapping(
            range,
            asset: source.asset,
            track: source.track,
            trackTimeRange: try await source.track.load(.timeRange),
            nominalFrameRate: source.primaryTrack.nominalFrameRate
        )
    }

    func testRangeAndTrimValidation() throws {
        XCTAssertTrue(VideoTrimRange(startSeconds: 0, endSeconds: 2).isValid(durationSeconds: 10))
        XCTAssertFalse(VideoTrimRange(startSeconds: 0, endSeconds: 1.99).isValid(durationSeconds: 10))
        XCTAssertFalse(VideoTrimRange(startSeconds: -0.1, endSeconds: 5).isValid(durationSeconds: 10))
        XCTAssertFalse(VideoTrimRange(startSeconds: .nan, endSeconds: 5).isValid(durationSeconds: 10))
        XCTAssertTrue(VideoTrimRange(startSeconds: 0, endSeconds: 10).coversWhole(durationSeconds: 10))
        XCTAssertFalse(VideoTrimRange(startSeconds: 0.1, endSeconds: 10).coversWhole(durationSeconds: 10))

        let trim = VideoInputTrim(start: CMTime(value: 720, timescale: 600), end: CMTime(value: 3_060, timescale: 600))
        XCTAssertTrue(trim.isValid(sourceDurationSeconds: 8))
        XCTAssertFalse(trim.isValid(sourceDurationSeconds: 3))

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(trim)) as? [String: Any])
        json["startSeconds"] = 1.0
        let forged = try JSONDecoder().decode(VideoInputTrim.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(forged.isValid(sourceDurationSeconds: 8))
    }

    func testSnappingRoundsToFrameBoundariesAndDropsWholeClipTrim() async throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try await makeClip(in: root)

        let snapped = try await snap(VideoTrimRange(startSeconds: 1.234, endSeconds: 5.01), in: clip)
        let trim = try XCTUnwrap(snapped)
        XCTAssertEqual(trim.startSeconds, 1.2, accuracy: 1e-9)
        XCTAssertEqual(trim.endSeconds, 5.1, accuracy: 1e-9)
        XCTAssertTrue(trim.isValid(sourceDurationSeconds: 8))

        let whole = try await snap(VideoTrimRange(startSeconds: 0, endSeconds: 8), in: clip)
        let wholeToo = try await snap(VideoTrimRange(startSeconds: 0.04, endSeconds: 7.95), in: clip)
        XCTAssertNil(whole)
        XCTAssertNil(wholeToo)

        do {
            _ = try await snap(VideoTrimRange(startSeconds: 1, endSeconds: 2.5), in: clip)
            XCTFail("Expected invalidRange for < 2s span")
        } catch {
            XCTAssertEqual(error as? VideoTrimError, .invalidRange)
        }
    }

    func testTrimmedPreflightBindsAnalysisAndExtractionToTrimmedRange() async throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try await makeClip(in: root)

        let library = root.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let stagingParent: URL
        if let cPath = Darwin.realpath(library.path, nil) {
            stagingParent = URL(fileURLWithPath: String(cString: cPath), isDirectory: true)
            free(cPath)
        } else {
            stagingParent = library
        }
        let preflight = VideoInputPreflight(limits: .init(
            maximumVideoCount: 4, maximumTotalBytes: 64 * 1_024 * 1_024, minimumFreeSpaceReserveBytes: 0, maximumConcurrentDecoders: 1
        ))
        let prepared = try await preflight.prepare(
            videoURLs: [clip],
            trims: [VideoTrimRange(startSeconds: 1.234, endSeconds: 5.01)],
            stagingParent: stagingParent,
            requiredAtomicWorkspaceReserveBytes: 0,
            analysisPolicy: Self.policy,
            progress: { _, _ in }
        )
        defer { prepared.discard() }

        let project = library.appendingPathComponent("Result.easysplatproj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let paths = ProjectPaths(root: project)
        var adoption = ProjectInputAdoption(requestedInput: .video(files: [clip.path]))
        try adoption.adoptVideos(prepared, into: paths)
        adoption.videoInputIntegrityHandoff?.discard()

        let receipt = try XCTUnwrap(adoption.videoInputReceipts?.first)
        let trim = try XCTUnwrap(receipt.trim)
        XCTAssertEqual(trim.startSeconds, 1.2, accuracy: 1e-9)
        XCTAssertEqual(trim.endSeconds, 5.1, accuracy: 1e-9)
        XCTAssertEqual(receipt.decodedFrameCount, 39)

        let artifact = try VideoFrameAnalysisArtifactStore.load(
            from: paths.resolveProjectRelativePath(receipt.analysisArtifactPath),
            receipt: receipt,
            expectedPolicy: Self.policy,
            expectedClipGroupID: "video_000",
            expectedSourceIndex: 0,
            projectPaths: paths
        )
        XCTAssertEqual(artifact.trim, trim)
        XCTAssertTrue(artifact.candidates.allSatisfy { $0.timestampSeconds >= 1.2 - 1e-9 && $0.timestampSeconds < 5.1 })
        XCTAssertNoThrow(try VideoInputReceiptValidator.validateFiles(
            metadata: ProjectMetadata(title: "Trimmed", input: adoption.input, videoInputReceipts: [receipt]),
            paths: paths
        ))

        let videoURL = try paths.resolveProjectRelativePath(receipt.projectRelativePath)
        let untrimmed = try await FrameExtractor().inspect(videoURL)
        XCTAssertThrowsError(try artifact.frameExtractionAnalysis(source: untrimmed)) { error in
            XCTAssertEqual(error as? VideoFrameAnalysisArtifactStoreError, .trimMismatch)
        }
        let bound = try await FrameExtractor().inspect(videoURL, trim: receipt.trim)
        XCTAssertNoThrow(try artifact.frameExtractionAnalysis(source: bound))

        let extractor = FrameExtractor()
        var options = FrameExtractionOptions(targetCount: 12, maxDimension: 0, targetFPS: 10, minDistanceRatio: 0)
        options.trim = VideoTrimRange(startSeconds: 2.3, endSeconds: 6.0)
        let analysis = try await extractor.analyze(clip, options: options, progress: { _, _ in })
        let extracted = try await extractor.extractFrameOutputs(
            from: analysis, targetCount: 12,
            to: root.appendingPathComponent("ext", isDirectory: true),
            options: options, progress: { _, _ in }
        )
        XCTAssertEqual(extracted.count, 12)
        for out in extracted {
            XCTAssertTrue(try XCTUnwrap(analysis.trim).contains(
                presentationTime: out.origin.presentationTime,
                seconds: out.origin.timestampSeconds
            ))
        }
        options.trim = nil
        let reextracted = try await extractor.reextractRecordedFrames(
            from: clip, origins: extracted.map(\.origin),
            to: root.appendingPathComponent("reext", isDirectory: true),
            options: options, trim: analysis.trim
        )
        XCTAssertEqual(reextracted.outputs.map(\.origin), extracted.map(\.origin))
    }

    func testTrimmedReceiptRejectedInPre34FormatsAndMigratesInFormat34() throws {
        let root = try TestFileBuilder.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let proj = root.appendingPathComponent("t.easysplatproj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let url = proj.appendingPathComponent("project.json")

        let trim = VideoInputTrim(start: CMTime(value: 720, timescale: 600), end: CMTime(value: 3_060, timescale: 600))
        let receipt = VideoInputReceipt(
            projectRelativePath: "Originals/video-0000.mov", safeDisplayName: "clip.mov",
            byteCount: 1_024, sha256: String(repeating: "a", count: 64),
            trackID: 1, pixelWidth: 64, pixelHeight: 48, durationSeconds: 8, nominalFrameRate: 10,
            isHDR: false, decodedFrameCount: 39,
            transformA: 1, transformB: 0, transformC: 0, transformD: 1, transformTX: 0, transformTY: 0,
            clipGroupID: "video_000", analysisPolicySHA256: String(repeating: "b", count: 64),
            analysisArtifactPath: "Frames/video-analysis-0000.json", analysisArtifactByteCount: 2_048,
            analysisArtifactSHA256: String(repeating: "c", count: 64), trim: trim
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        for version in [31, 32, 33] {
            let legacy = ProjectMetadata(
                formatVersion: version, title: "T",
                input: .video(files: ["Originals/video-0000.mov"]), videoInputReceipts: [receipt]
            )
            try encoder.encode(legacy).write(to: url, options: .atomic)
            XCTAssertThrowsError(try ProjectMetadataStore.load(from: url)) { error in
                guard case ProjectMetadataStore.LoadError.unexpectedFields = error else {
                    return XCTFail("Expected unexpectedFields for format \(version), got \(error)")
                }
            }
        }

        let current = ProjectMetadata(
            formatVersion: 34, title: "T",
            input: .video(files: ["Originals/video-0000.mov"]), videoInputReceipts: [receipt]
        )
        try ProjectMetadataStore.save(current, to: url)
        let loaded = try ProjectMetadataStore.load(from: url)
        XCTAssertEqual(loaded.videoInputReceipts?.first?.trim, trim)
    }
}
