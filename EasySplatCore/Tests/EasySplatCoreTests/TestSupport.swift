import AVFoundation
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import XCTest
@testable import EasySplatCore

enum TestFileBuilder {
    static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func createFile(at url: URL, data: Data = Data()) {
        FileManager.default.createFile(atPath: url.path, contents: data)
    }

    static func writeGrayscaleImage(url: URL, size: Int, value: UInt8, utType: UTType) throws -> Bool {
        var pixels = [UInt8](repeating: value, count: size * size)
        let data = Data(bytes: &pixels, count: pixels.count)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: size,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let destination = CGImageDestinationCreateWithURL(
                  url as CFURL,
                  utType.identifier as CFString,
                  1,
                  nil
              ) else {
            return false
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination)
    }

    static func writeXYZOnlyPly(at url: URL, vertexCount: Int = 1) throws {
        let count = max(1, vertexCount)
        let body = (0..<count).map { _ in "0 0 0" }.joined(separator: "\n")
        let text = """
        ply
        format ascii 1.0
        element vertex \(count)
        property float x
        property float y
        property float z
        end_header
        \(body)
        """
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func writeMinimalPly(at url: URL, vertexCount: Int = 1, xOffset: Float = 0) throws {
        let count = max(1, vertexCount)
        let body = (0..<count).map { index in
            "\(xOffset + Float(index)) 0 0 1 1 1 -4 -4 -4 1 1 0 0 0"
        }.joined(separator: "\n")
        let text = """
        ply
        format ascii 1.0
        element vertex \(count)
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
        \(body)
        """
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func writeControlledVideoReceipt(
        paths: ProjectPaths,
        index: Int = 0,
        bytes: Data = Data("test-video".utf8),
        safeDisplayName: String = "Capture.mov",
        analysisPolicy: VideoFrameAnalysisPolicy = VideoFrameAnalysisPolicy(
            targetFrameCeiling: 250,
            targetFPS: 3
        ),
        clipGroupID: String? = nil
    ) throws -> (url: URL, receipt: VideoInputReceipt) {
        try paths.ensureDirectories()
        let leaf = String(format: "video-%04d.mov", index)
        let relativePath = "Originals/\(leaf)"
        let url = paths.originalsURL.appendingPathComponent(leaf)
        try bytes.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let sourceSHA256 = try GeometryArtifactStore.sha256(of: url)
        let resolvedGroup = clipGroupID ?? String(format: "video_%03d", index)
        let candidates: [VideoFrameAnalysisCandidate] = (0..<3).map { frameIndex in
            VideoFrameAnalysisCandidate(
                TimedFrameCandidate(
                    frameIndex: frameIndex,
                    timestampSeconds: Double(frameIndex) / 2,
                    candidate: SmartFrameCandidate(
                        index: frameIndex,
                        sharpness: 1,
                        brightness: 0.5,
                        clippedFraction: 0,
                        motionScore: 0,
                        dHash: UInt64(frameIndex)
                    ),
                    presentationTime: CMTime(value: Int64(frameIndex * 15), timescale: 30)
                )
            )
        }
        let artifact = VideoFrameAnalysisArtifact(
            sourceIndex: index,
            sourceProjectRelativePath: relativePath,
            sourceByteCount: Int64(bytes.count),
            sourceSHA256: sourceSHA256,
            clipGroupID: resolvedGroup,
            policy: analysisPolicy,
            trackID: 1,
            pixelWidth: 64,
            pixelHeight: 48,
            durationSeconds: 1,
            nominalFrameRate: 30,
            isHDR: false,
            decodedFrameCount: 3,
            hadRepairedTimestamps: false,
            transformA: 1, transformB: 0, transformC: 0, transformD: 1, transformTX: 0, transformTY: 0,
            candidates: candidates
        )
        let analysisURL = paths.videoFrameAnalysisURL(index: index)
        let analysisEvidence = try VideoFrameAnalysisArtifactStore.save(artifact, to: analysisURL, projectPaths: paths)
        return (
            url,
            VideoInputReceipt(
                projectRelativePath: relativePath,
                safeDisplayName: safeDisplayName,
                byteCount: Int64(bytes.count),
                sha256: sourceSHA256,
                trackID: 1, pixelWidth: 64, pixelHeight: 48, durationSeconds: 1, nominalFrameRate: 30,
                isHDR: false, decodedFrameCount: 3,
                transformA: 1, transformB: 0, transformC: 0, transformD: 1, transformTX: 0, transformTY: 0,
                clipGroupID: resolvedGroup,
                analysisPolicySHA256: analysisPolicy.sha256,
                analysisArtifactPath: try paths.projectRelativePath(for: analysisURL),
                analysisArtifactByteCount: analysisEvidence.byteCount,
                analysisArtifactSHA256: analysisEvidence.sha256
            )
        )
    }

    static func writeControlledPhotoReceipt(
        paths: ProjectPaths,
        index: Int = 0,
        size: Int = 16,
        value: UInt8 = 128,
        safeDisplayName: String = "Test Photo.jpg"
    ) throws -> (url: URL, receipt: PhotoInputReceipt) {
        try paths.ensureDirectories()
        try FileManager.default.createDirectory(at: paths.importedPhotosURL, withIntermediateDirectories: true)
        let leaf = String(format: "photo-%04d.jpg", index)
        let relativePath = "Originals/Photos/\(leaf)"
        let url = paths.importedPhotosURL.appendingPathComponent(leaf)
        guard try writeGrayscaleImage(url: url, size: size, value: value, utType: .jpeg) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard byteCount > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let sha = try GeometryArtifactStore.sha256(of: url)
        let evidence = PhotoAnalysisEvidence(
            sourceSHA256: sha,
            spatialDescriptor: (0..<PhotoAnalysisEvidence.spatialDescriptorLength).map {
                UInt8(truncatingIfNeeded: index) &+ UInt8(truncatingIfNeeded: $0)
            },
            qualityBucket: UInt8(truncatingIfNeeded: index),
            dHash: UInt64(index),
            proxyPixelWidth: 256,
            proxyPixelHeight: 192,
            proxyPixelSHA256: String(repeating: "f", count: 64),
            analysisRecipeVersion: PhotoAnalysisEvidence.currentRecipeVersion,
            analysisRecipeSHA256: PhotoAnalysisEvidence.currentRecipeSHA256
        )
        return (
            url,
            PhotoInputReceipt(
                projectRelativePath: relativePath,
                safeDisplayName: safeDisplayName,
                byteCount: byteCount,
                sha256: sha,
                pixelWidth: size,
                pixelHeight: size,
                orientation: 1,
                typeIdentifier: "public.jpeg",
                analysisEvidence: evidence,
                retainedRank: index
            )
        )
    }

    static func structuralPhotoSelectionReceipt() -> PhotoSelectionReceipt {
        PhotoSelectionReceipt(
            projectRelativePath: PhotoSelectionReceipt.projectRelativePath,
            byteCount: 1,
            sha256: String(repeating: "a", count: 64),
            artifactSchemaVersion: PhotoSelectionArtifact.currentSchemaVersion,
            analysisRecipeVersion: PhotoAnalysisEvidenceBuilder.recipeVersion,
            analysisRecipeSHA256: PhotoAnalysisEvidenceBuilder.recipeSHA256,
            selectorPolicyVersion: PhotoDiversitySelector.selectorPolicyVersion,
            selectorPolicySHA256: PhotoDiversitySelector.selectorPolicySHA256
        )
    }
}

enum TestVideoBuilder {
    enum FixtureError: Error {
        case unsupportedCodec(String)
    }

    static func writeH264(
        to url: URL,
        times: [Double],
        levels: [UInt8],
        width: Int = 64,
        height: Int = 48,
        expectedFrameRate: Int = 30,
        keyFrameInterval: Int = 1,
        requireH264: Bool = false
    ) async throws {
        do {
            try await writeClip(
                to: url, times: times, levels: levels, width: width, height: height,
                expectedFrameRate: expectedFrameRate, keyFrameInterval: keyFrameInterval, codec: .h264
            )
        } catch FixtureError.unsupportedCodec where !requireH264 {
            try await writeClip(
                to: url, times: times, levels: levels, width: width, height: height,
                expectedFrameRate: expectedFrameRate, keyFrameInterval: 1, codec: .jpeg
            )
        }
    }

    private static func writeClip(
        to url: URL,
        times: [Double],
        levels: [UInt8],
        width: Int,
        height: Int,
        expectedFrameRate: Int,
        keyFrameInterval: Int,
        codec: AVVideoCodecType
    ) async throws {
        precondition(!times.isEmpty && times.count == levels.count)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        if codec == .h264 {
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: 500_000,
                AVVideoExpectedSourceFrameRateKey: expectedFrameRate,
                AVVideoMaxKeyFrameIntervalKey: max(1, keyFrameInterval),
                AVVideoAllowFrameReorderingKey: keyFrameInterval > 1,
                AVVideoProfileLevelKey: keyFrameInterval > 1
                    ? AVVideoProfileLevelH264HighAutoLevel
                    : AVVideoProfileLevelH264BaselineAutoLevel,
            ]
        } else {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoQualityKey: 1.0]
        }
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw FixtureError.unsupportedCodec("\(codec.rawValue) invalid on host")
        }

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else {
            throw wrapWriterError(writer.error, codec: codec)
        }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }

        let deadline = ContinuousClock().now.advanced(by: .seconds(5))
        for (index, seconds) in times.enumerated() {
            while !input.isReadyForMoreMediaData {
                if ContinuousClock().now >= deadline {
                    writer.cancelWriting()
                    throw CocoaError(.fileWriteUnknown)
                }
                try await Task.sleep(for: .milliseconds(1))
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let pb = buffer else {
                throw CocoaError(.fileWriteUnknown)
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let baseAddress = CVPixelBufferGetBaseAddress(pb) {
                let base = baseAddress.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRow(pb)
                let level = levels[index]
                for y in 0..<height {
                    let row = base.advanced(by: y * stride)
                    for x in 0..<width {
                        let px = row.advanced(by: x * 4)
                        px[0] = level; px[1] = level; px[2] = level; px[3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            guard adaptor.append(pb, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw wrapWriterError(writer.error, codec: codec)
        }
    }

    private static func wrapWriterError(_ err: Error?, codec: AVVideoCodecType) -> Error {
        guard let ns = err as NSError? else { return CocoaError(.fileWriteUnknown) }
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        if ns.domain == AVFoundationErrorDomain,
           ns.code == AVError.Code.encoderNotFound.rawValue
            || (underlying?.domain == NSOSStatusErrorDomain && underlying?.code == Int(kVTInvalidSessionErr)) {
            return FixtureError.unsupportedCodec("\(codec.rawValue) unavailable")
        }
        return ns
    }
}
