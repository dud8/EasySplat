import CoreMedia
import CryptoKit
import Foundation

public struct VideoFrameAnalysisPolicy: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let currentAnalyzerVersion = 1
    public static let productionMaximumLongEdge = 384

    public let schemaVersion: Int
    public let analyzerVersion: Int
    public let maximumLongEdge: Int
    public let targetFrameCeiling: Int
    public let targetFPS: Int
    public let maximumConcurrentDecoders: Int

    public init(
        schemaVersion: Int = VideoFrameAnalysisPolicy.currentSchemaVersion,
        analyzerVersion: Int = VideoFrameAnalysisPolicy.currentAnalyzerVersion,
        maximumLongEdge: Int = VideoFrameAnalysisPolicy.productionMaximumLongEdge,
        targetFrameCeiling: Int,
        targetFPS: Int,
        maximumConcurrentDecoders: Int = 2
    ) {
        self.schemaVersion = schemaVersion
        self.analyzerVersion = analyzerVersion
        self.maximumLongEdge = maximumLongEdge
        self.targetFrameCeiling = targetFrameCeiling
        self.targetFPS = targetFPS
        self.maximumConcurrentDecoders = maximumConcurrentDecoders
    }

    public init(resolvedRunPlan: ResolvedRunPlan) {
        self.init(
            targetFrameCeiling: resolvedRunPlan.keyframeBudget,
            targetFPS: resolvedRunPlan.analysisFrameRate,
            maximumConcurrentDecoders: min(
                2,
                resolvedRunPlan.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks
            )
        )
    }

    public var sha256: String {
        let binding = [
            "video-frame-analysis-policy",
            String(schemaVersion),
            String(analyzerVersion),
            String(maximumLongEdge),
            String(targetFrameCeiling),
            String(targetFPS),
            String(maximumConcurrentDecoders),
        ].joined(separator: "\t")
        return SHA256.hash(data: Data(binding.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var isValid: Bool {
        schemaVersion == Self.currentSchemaVersion
            && analyzerVersion == Self.currentAnalyzerVersion
            && maximumLongEdge == Self.productionMaximumLongEdge
            && (1...100_000).contains(targetFrameCeiling)
            && (1...240).contains(targetFPS)
            && (1...2).contains(maximumConcurrentDecoders)
    }

    var extractionOptions: FrameExtractionOptions {
        FrameExtractionOptions(
            targetCount: targetFrameCeiling,
            maxDimension: CGFloat(maximumLongEdge),
            targetFPS: targetFPS,
            minDistanceRatio: 0,
            outputFormat: .jpeg
        )
    }
}

struct VideoFrameAnalysisCandidate: Codable, Equatable, Sendable {
    struct RecordedPresentationTime: Equatable, Sendable {
        let value: Int64
        let timescale: Int32

        var time: CMTime { CMTime(value: value, timescale: timescale) }
    }

    let frameIndex: Int
    let timestampSeconds: Double
    let recordedPresentationTime: RecordedPresentationTime?
    let sharpness: Double
    let brightness: Double
    let clippedFraction: Double
    let motionScore: Double
    let dHash: UInt64?

    var presentationTime: CMTime? { recordedPresentationTime?.time }
    var presentationTimeValue: Int64? { recordedPresentationTime?.value }
    var presentationTimeTimescale: Int32? { recordedPresentationTime?.timescale }

    init(_ candidate: TimedFrameCandidate) {
        frameIndex = candidate.frameIndex
        timestampSeconds = candidate.timestampSeconds
        recordedPresentationTime = candidate.presentationTime.flatMap { time in
            guard time.timescale > 0 else { return nil }
            return RecordedPresentationTime(value: time.value, timescale: time.timescale)
        }
        sharpness = candidate.candidate.sharpness
        brightness = candidate.candidate.brightness
        clippedFraction = candidate.candidate.clippedFraction
        motionScore = candidate.candidate.motionScore
        dHash = candidate.candidate.dHash
    }

    enum CodingKeys: String, CodingKey {
        case frameIndex
        case timestampSeconds
        case presentationTimeValue
        case presentationTimeTimescale
        case sharpness
        case brightness
        case clippedFraction
        case motionScore
        case dHash
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        frameIndex = try container.decode(Int.self, forKey: .frameIndex)
        timestampSeconds = try container.decode(Double.self, forKey: .timestampSeconds)
        let value = try container.decodeIfPresent(Int64.self, forKey: .presentationTimeValue)
        let timescale = try container.decodeIfPresent(Int32.self, forKey: .presentationTimeTimescale)
        switch (value, timescale) {
        case (nil, nil):
            recordedPresentationTime = nil
        case let (value?, timescale?) where timescale > 0:
            recordedPresentationTime = RecordedPresentationTime(value: value, timescale: timescale)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .presentationTimeValue,
                in: container,
                debugDescription: "presentationTimeValue and presentationTimeTimescale must both be present with positive timescale, or both be nil"
            )
        }
        sharpness = try container.decode(Double.self, forKey: .sharpness)
        brightness = try container.decode(Double.self, forKey: .brightness)
        clippedFraction = try container.decode(Double.self, forKey: .clippedFraction)
        motionScore = try container.decode(Double.self, forKey: .motionScore)
        dHash = try container.decodeIfPresent(UInt64.self, forKey: .dHash)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(frameIndex, forKey: .frameIndex)
        try container.encode(timestampSeconds, forKey: .timestampSeconds)
        try container.encodeIfPresent(recordedPresentationTime?.value, forKey: .presentationTimeValue)
        try container.encodeIfPresent(recordedPresentationTime?.timescale, forKey: .presentationTimeTimescale)
        try container.encode(sharpness, forKey: .sharpness)
        try container.encode(brightness, forKey: .brightness)
        try container.encode(clippedFraction, forKey: .clippedFraction)
        try container.encode(motionScore, forKey: .motionScore)
        try container.encodeIfPresent(dHash, forKey: .dHash)
    }

    var timedCandidate: TimedFrameCandidate {
        TimedFrameCandidate(
            frameIndex: frameIndex,
            timestampSeconds: timestampSeconds,
            candidate: SmartFrameCandidate(
                index: frameIndex,
                sharpness: sharpness,
                brightness: brightness,
                clippedFraction: clippedFraction,
                motionScore: motionScore,
                dHash: dHash
            ),
            presentationTime: presentationTime
        )
    }

    var isValid: Bool {
        guard frameIndex >= 0,
              timestampSeconds.isFinite, timestampSeconds >= 0,
              sharpness.isFinite, sharpness >= 0,
              brightness.isFinite, (0...1).contains(brightness),
              clippedFraction.isFinite, (0...1).contains(clippedFraction),
              motionScore.isFinite, (0...1).contains(motionScore) else {
            return false
        }
        guard let presentationTime else { return true }
        return presentationTime.isValid
            && presentationTime.isNumeric
            && presentationTime.epoch == 0
            && abs(CMTimeGetSeconds(presentationTime) - timestampSeconds) <= 1e-6
    }
}

struct VideoFrameAnalysisArtifact: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let sourceIndex: Int
    let sourceProjectRelativePath: String
    let sourceByteCount: Int64
    let sourceSHA256: String
    let clipGroupID: String
    let policy: VideoFrameAnalysisPolicy
    let trackID: Int32
    let pixelWidth: Int
    let pixelHeight: Int
    let durationSeconds: Double
    let nominalFrameRate: Double
    let isHDR: Bool
    let decodedFrameCount: Int
    let hadRepairedTimestamps: Bool
    let transformA: Double
    let transformB: Double
    let transformC: Double
    let transformD: Double
    let transformTX: Double
    let transformTY: Double
    let candidates: [VideoFrameAnalysisCandidate]
    let trim: VideoInputTrim?
    let trackStartSeconds: Double?

    init(
        schemaVersion: Int = VideoFrameAnalysisArtifact.currentSchemaVersion,
        sourceIndex: Int,
        sourceProjectRelativePath: String,
        sourceByteCount: Int64,
        sourceSHA256: String,
        clipGroupID: String,
        policy: VideoFrameAnalysisPolicy,
        trackID: Int32,
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double,
        nominalFrameRate: Double,
        isHDR: Bool,
        decodedFrameCount: Int,
        hadRepairedTimestamps: Bool,
        transformA: Double,
        transformB: Double,
        transformC: Double,
        transformD: Double,
        transformTX: Double,
        transformTY: Double,
        candidates: [VideoFrameAnalysisCandidate],
        trim: VideoInputTrim? = nil,
        trackStartSeconds: Double = 0
    ) {
        self.schemaVersion = schemaVersion
        self.sourceIndex = sourceIndex
        self.sourceProjectRelativePath = sourceProjectRelativePath
        self.sourceByteCount = sourceByteCount
        self.sourceSHA256 = sourceSHA256
        self.clipGroupID = clipGroupID
        self.policy = policy
        self.trackID = trackID
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.nominalFrameRate = nominalFrameRate
        self.isHDR = isHDR
        self.decodedFrameCount = decodedFrameCount
        self.hadRepairedTimestamps = hadRepairedTimestamps
        self.transformA = transformA
        self.transformB = transformB
        self.transformC = transformC
        self.transformD = transformD
        self.transformTX = transformTX
        self.transformTY = transformTY
        self.candidates = candidates
        self.trim = trim
        self.trackStartSeconds = trackStartSeconds
    }

    init(video: PreparedVideoInput.Video, sourceProjectRelativePath: String) {
        let analysis = video.analysisEvidence
        self.init(
            sourceIndex: video.index,
            sourceProjectRelativePath: sourceProjectRelativePath,
            sourceByteCount: video.byteCount,
            sourceSHA256: video.sha256,
            clipGroupID: video.clipGroupID,
            policy: video.analysisPolicy,
            trackID: analysis.trackID,
            pixelWidth: analysis.pixelWidth,
            pixelHeight: analysis.pixelHeight,
            durationSeconds: analysis.durationSeconds,
            nominalFrameRate: analysis.nominalFrameRate,
            isHDR: analysis.isHDR,
            decodedFrameCount: analysis.decodedFrameCount,
            hadRepairedTimestamps: analysis.hadRepairedTimestamps,
            transformA: analysis.preferredTransform.a,
            transformB: analysis.preferredTransform.b,
            transformC: analysis.preferredTransform.c,
            transformD: analysis.preferredTransform.d,
            transformTX: analysis.preferredTransform.tx,
            transformTY: analysis.preferredTransform.ty,
            candidates: analysis.candidates.map(VideoFrameAnalysisCandidate.init),
            trim: analysis.trim,
            trackStartSeconds: analysis.trackStartSeconds
        )
    }

    init(
        receipt: VideoInputReceipt,
        sourceIndex: Int,
        clipGroupID: String,
        policy: VideoFrameAnalysisPolicy,
        analysis: FrameExtractionAnalysis
    ) {
        self.init(
            sourceIndex: sourceIndex,
            sourceProjectRelativePath: receipt.projectRelativePath,
            sourceByteCount: receipt.byteCount,
            sourceSHA256: receipt.sha256,
            clipGroupID: clipGroupID,
            policy: policy,
            trackID: analysis.primaryTrack.trackID,
            pixelWidth: analysis.primaryTrack.width,
            pixelHeight: analysis.primaryTrack.height,
            durationSeconds: analysis.durationSeconds,
            nominalFrameRate: analysis.primaryTrack.nominalFrameRate,
            isHDR: analysis.primaryTrack.isHDR,
            decodedFrameCount: analysis.decodedFrameCount,
            hadRepairedTimestamps: analysis.hadRepairedTimestamps,
            transformA: analysis.preferredTransform.a,
            transformB: analysis.preferredTransform.b,
            transformC: analysis.preferredTransform.c,
            transformD: analysis.preferredTransform.d,
            transformTX: analysis.preferredTransform.tx,
            transformTY: analysis.preferredTransform.ty,
            candidates: analysis.candidates.map(VideoFrameAnalysisCandidate.init),
            trim: analysis.trim,
            trackStartSeconds: analysis.primaryTrack.startSeconds
        )
    }

    func frameExtractionAnalysis(source: FrameExtractionSource) throws -> FrameExtractionAnalysis {
        guard source.primaryTrack.trackID == trackID,
              source.primaryTrack.width == pixelWidth,
              source.primaryTrack.height == pixelHeight,
              approximatelyEqual(source.durationSeconds, durationSeconds),
              trackStartSeconds.map({ approximatelyEqual(source.primaryTrack.startSeconds, $0) }) ?? true,
              approximatelyEqual(source.primaryTrack.nominalFrameRate, nominalFrameRate),
              source.primaryTrack.isHDR == isHDR,
              approximatelyEqual(source.preferredTransform.a, transformA),
              approximatelyEqual(source.preferredTransform.b, transformB),
              approximatelyEqual(source.preferredTransform.c, transformC),
              approximatelyEqual(source.preferredTransform.d, transformD),
              approximatelyEqual(source.preferredTransform.tx, transformTX),
              approximatelyEqual(source.preferredTransform.ty, transformTY) else {
            throw VideoFrameAnalysisArtifactStoreError.sourceTrackMismatch
        }
        guard source.trim == trim else {
            throw VideoFrameAnalysisArtifactStoreError.trimMismatch
        }
        return FrameExtractionAnalysis(
            videoURL: source.videoURL,
            primaryTrack: source.primaryTrack,
            durationSeconds: durationSeconds,
            preferredTransform: source.preferredTransform,
            candidates: candidates.map(\.timedCandidate),
            decodedFrameCount: decodedFrameCount,
            hadRepairedTimestamps: hadRepairedTimestamps,
            trim: trim
        )
    }

    private func approximatelyEqual(_ lhs: Double, _ rhs: Double) -> Bool {
        let scale = max(1, abs(lhs), abs(rhs))
        return abs(lhs - rhs) <= scale * 1e-9
    }
}

struct VideoFrameAnalysisArtifactFileEvidence: Equatable, Sendable {
    let byteCount: Int64
    let sha256: String
}

enum VideoFrameAnalysisArtifactStoreError: Error, LocalizedError, Equatable {
    case unsafePath
    case invalidArtifact
    case unsupportedSchema(Int)
    case artifactDigestMismatch
    case artifactSizeMismatch
    case sourceMismatch
    case sourceTrackMismatch
    case policyMismatch
    case clipIdentityMismatch
    case trimMismatch

    var errorDescription: String? {
        switch self {
        case .unsafePath: "Video analysis is outside its reserved project location."
        case .invalidArtifact: "Video analysis evidence is invalid."
        case .unsupportedSchema(let version): "Unsupported video analysis schema \(version)."
        case .artifactDigestMismatch: "Video analysis evidence has changed."
        case .artifactSizeMismatch: "Video analysis evidence has changed size."
        case .sourceMismatch: "Video analysis evidence belongs to different source bytes."
        case .sourceTrackMismatch: "Video analysis evidence belongs to a different video track."
        case .policyMismatch: "Video analysis evidence was produced with a different frame policy."
        case .clipIdentityMismatch: "Video analysis evidence has a different clip identity."
        case .trimMismatch: "Video analysis evidence covers a different part of the video."
        }
    }
}

struct VideoFrameAnalysisArtifactRemovalToken: Sendable {
    let url: URL
    let expectedEvidence: VideoFrameAnalysisArtifactFileEvidence
}

final class VideoFrameAnalysisArtifactCreationLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [VideoFrameAnalysisArtifactRemovalToken] = []

    func record(_ token: VideoFrameAnalysisArtifactRemovalToken?) {
        guard let token else { return }
        lock.withLock { tokens.append(token) }
    }

    func commit() {
        lock.withLock { tokens.removeAll() }
    }

    func rollback() {
        let pending = lock.withLock {
            let reversed = Array(tokens.reversed())
            tokens.removeAll()
            return reversed
        }
        for token in pending {
            _ = try? VideoFrameAnalysisArtifactStore.removeExpectedRegularFile(token)
        }
    }
}

enum VideoFrameAnalysisArtifactStore {
    static let maximumArtifactBytes = 64 * 1_024 * 1_024
    private static let maximumCandidateCount = 500_000

    private struct SchemaEnvelope: Decodable {
        let schemaVersion: Int
    }

    static func save(
        _ artifact: VideoFrameAnalysisArtifact,
        to url: URL,
        projectPaths: ProjectPaths
    ) throws -> VideoFrameAnalysisArtifactFileEvidence {
        try validateReservedLocation(url, sourceIndex: artifact.sourceIndex, projectPaths: projectPaths)
        let data = try encodedData(artifact)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return VideoFrameAnalysisArtifactFileEvidence(byteCount: Int64(data.count), sha256: sha256Hex(data))
    }

    static func saveRegenerated(
        _ artifact: VideoFrameAnalysisArtifact,
        projectPaths: ProjectPaths
    ) throws -> (
        url: URL,
        evidence: VideoFrameAnalysisArtifactFileEvidence,
        cleanupToken: VideoFrameAnalysisArtifactRemovalToken?
    ) {
        let data = try encodedData(artifact)
        let digest = sha256Hex(data)
        let url = projectPaths.videoFrameAnalysisURL(index: artifact.sourceIndex, artifactSHA256: digest)
        try validateReservedLocation(
            url,
            sourceIndex: artifact.sourceIndex,
            artifactSHA256: digest,
            projectPaths: projectPaths
        )
        let evidence = VideoFrameAnalysisArtifactFileEvidence(byteCount: Int64(data.count), sha256: digest)
        let created: Bool
        if FileManager.default.fileExists(atPath: url.path) {
            let existing = (try? BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumArtifactBytes))
            guard existing == data else { throw VideoFrameAnalysisArtifactStoreError.artifactDigestMismatch }
            created = false
        } else {
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            created = true
        }
        let token = created ? VideoFrameAnalysisArtifactRemovalToken(url: url, expectedEvidence: evidence) : nil
        return (url, evidence, token)
    }

    static func makeRemovalToken(
        at url: URL,
        expectedEvidence: VideoFrameAnalysisArtifactFileEvidence,
        sourceIndex: Int,
        projectPaths: ProjectPaths
    ) throws -> VideoFrameAnalysisArtifactRemovalToken {
        try validateReservedLocation(
            url,
            sourceIndex: sourceIndex,
            artifactSHA256: expectedEvidence.sha256,
            projectPaths: projectPaths
        )
        return VideoFrameAnalysisArtifactRemovalToken(url: url, expectedEvidence: expectedEvidence)
    }

    @discardableResult
    static func removeExpectedRegularFile(_ token: VideoFrameAnalysisArtifactRemovalToken) throws -> Bool {
        guard let data = try? BoundedFileReader.readRegularFile(at: token.url, maximumBytes: maximumArtifactBytes),
              Int64(data.count) == token.expectedEvidence.byteCount,
              sha256Hex(data) == token.expectedEvidence.sha256 else {
            return false
        }
        return (try? FileManager.default.removeItem(at: token.url)) != nil
    }

    static func load(
        from url: URL,
        receipt: VideoInputReceipt,
        expectedPolicy: VideoFrameAnalysisPolicy,
        expectedClipGroupID: String,
        expectedSourceIndex: Int,
        projectPaths: ProjectPaths
    ) throws -> VideoFrameAnalysisArtifact {
        try validateReservedLocation(
            url,
            sourceIndex: expectedSourceIndex,
            artifactSHA256: receipt.analysisArtifactSHA256,
            projectPaths: projectPaths
        )
        guard receipt.analysisArtifactPath == (try? projectPaths.projectRelativePath(for: url)) else {
            throw VideoFrameAnalysisArtifactStoreError.unsafePath
        }
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumArtifactBytes)
        } catch {
            throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
        }
        guard Int64(data.count) == receipt.analysisArtifactByteCount else {
            throw VideoFrameAnalysisArtifactStoreError.artifactSizeMismatch
        }
        guard sha256Hex(data) == receipt.analysisArtifactSHA256 else {
            throw VideoFrameAnalysisArtifactStoreError.artifactDigestMismatch
        }
        guard let envelope = try? JSONDecoder().decode(SchemaEnvelope.self, from: data) else {
            throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
        }
        guard envelope.schemaVersion == VideoFrameAnalysisArtifact.currentSchemaVersion else {
            throw VideoFrameAnalysisArtifactStoreError.unsupportedSchema(envelope.schemaVersion)
        }
        guard let artifact = try? JSONDecoder().decode(VideoFrameAnalysisArtifact.self, from: data) else {
            throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
        }
        try validate(artifact)
        guard artifact.sourceIndex == expectedSourceIndex,
              artifact.sourceProjectRelativePath == receipt.projectRelativePath,
              artifact.sourceByteCount == receipt.byteCount,
              artifact.sourceSHA256 == receipt.sha256 else {
            throw VideoFrameAnalysisArtifactStoreError.sourceMismatch
        }
        guard artifact.trackID == receipt.trackID,
              artifact.pixelWidth == receipt.pixelWidth,
              artifact.pixelHeight == receipt.pixelHeight,
              approximatelyEqual(artifact.durationSeconds, receipt.durationSeconds),
              approximatelyEqual(artifact.nominalFrameRate, receipt.nominalFrameRate),
              artifact.isHDR == receipt.isHDR,
              artifact.decodedFrameCount == receipt.decodedFrameCount,
              approximatelyEqual(artifact.transformA, receipt.transformA),
              approximatelyEqual(artifact.transformB, receipt.transformB),
              approximatelyEqual(artifact.transformC, receipt.transformC),
              approximatelyEqual(artifact.transformD, receipt.transformD),
              approximatelyEqual(artifact.transformTX, receipt.transformTX),
              approximatelyEqual(artifact.transformTY, receipt.transformTY) else {
            throw VideoFrameAnalysisArtifactStoreError.sourceTrackMismatch
        }
        guard expectedPolicy.isValid,
              artifact.policy == expectedPolicy,
              receipt.analysisPolicySHA256 == expectedPolicy.sha256 else {
            throw VideoFrameAnalysisArtifactStoreError.policyMismatch
        }
        guard artifact.clipGroupID == expectedClipGroupID,
              receipt.clipGroupID == expectedClipGroupID else {
            throw VideoFrameAnalysisArtifactStoreError.clipIdentityMismatch
        }
        guard artifact.trim == receipt.trim else {
            throw VideoFrameAnalysisArtifactStoreError.trimMismatch
        }
        return artifact
    }

    static func validate(_ artifact: VideoFrameAnalysisArtifact) throws {
        let det = artifact.transformA * artifact.transformD - artifact.transformB * artifact.transformC
        guard artifact.schemaVersion == VideoFrameAnalysisArtifact.currentSchemaVersion,
              (0..<10_000).contains(artifact.sourceIndex),
              controlledVideoPath(artifact.sourceProjectRelativePath, sourceIndex: artifact.sourceIndex),
              artifact.sourceByteCount > 0,
              isSHA256(artifact.sourceSHA256),
              !artifact.clipGroupID.isEmpty,
              artifact.clipGroupID.utf8.count <= 160,
              artifact.clipGroupID.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 122) || $0 == "_"
              }),
              artifact.policy.isValid,
              artifact.trackID > 0,
              (1...131_072).contains(artifact.pixelWidth),
              (1...131_072).contains(artifact.pixelHeight),
              artifact.durationSeconds.isFinite && artifact.durationSeconds > 0,
              artifact.nominalFrameRate.isFinite && artifact.nominalFrameRate >= 0,
              artifact.decodedFrameCount > 0,
              !artifact.candidates.isEmpty,
              artifact.candidates.count <= maximumCandidateCount,
              artifact.candidates.count <= artifact.decodedFrameCount,
              [artifact.transformA, artifact.transformB, artifact.transformC,
               artifact.transformD, artifact.transformTX, artifact.transformTY].allSatisfy(\.isFinite),
              det.isFinite && abs(det) > 1e-12,
              artifact.trim.map({ $0.isValid(sourceDurationSeconds: artifact.durationSeconds) }) ?? true else {
            throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
        }
        // Presentation timestamps are on the asset timeline. A track duration is a length.
        // Legacy artifacts did not record an origin. Their trim is checked against the track on replay.
        let start = artifact.trackStartSeconds ?? 0
        let end = start + artifact.durationSeconds
        guard start.isFinite, start >= 0, end.isFinite, end > start,
              artifact.trackStartSeconds == nil ||
                artifact.trim.map({ $0.startSeconds >= start && $0.endSeconds <= end + 1e-6 }) ?? true else {
            throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
        }
        var priorFrameIndex = -1
        var priorTimestamp = start
        for candidate in artifact.candidates {
            guard candidate.isValid,
                  candidate.frameIndex > priorFrameIndex,
                  candidate.frameIndex < artifact.decodedFrameCount,
                  candidate.timestampSeconds >= priorTimestamp,
                  candidate.timestampSeconds <= end + 1,
                  artifact.trim.map({
                      $0.contains(
                          presentationTime: candidate.timedCandidate.presentationTime,
                          seconds: candidate.timestampSeconds
                      )
                  }) ?? true else {
                throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
            }
            if candidate.recordedPresentationTime == nil, !artifact.hadRepairedTimestamps {
                throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
            }
            priorFrameIndex = candidate.frameIndex
            priorTimestamp = candidate.timestampSeconds
        }
    }

    private static func validateReservedLocation(
        _ url: URL,
        sourceIndex: Int,
        artifactSHA256: String? = nil,
        projectPaths: ProjectPaths
    ) throws {
        guard (0..<10_000).contains(sourceIndex) else {
            throw VideoFrameAnalysisArtifactStoreError.unsafePath
        }
        let name = url.lastPathComponent
        if name != projectPaths.videoFrameAnalysisURL(index: sourceIndex).lastPathComponent {
            guard let artifactSHA256, isSHA256(artifactSHA256),
                  name == projectPaths.videoFrameAnalysisURL(index: sourceIndex, artifactSHA256: artifactSHA256).lastPathComponent else {
                throw VideoFrameAnalysisArtifactStoreError.unsafePath
            }
        }
        do {
            _ = try projectPaths.validateReservedProjectPath(url, relativePath: "Frames/\(name)")
        } catch {
            throw VideoFrameAnalysisArtifactStoreError.unsafePath
        }
    }

    private static func encodedData(_ artifact: VideoFrameAnalysisArtifact) throws -> Data {
        try validate(artifact)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(artifact)
        guard !data.isEmpty, data.count <= maximumArtifactBytes else {
            throw VideoFrameAnalysisArtifactStoreError.invalidArtifact
        }
        return data
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func controlledVideoPath(_ path: String, sourceIndex: Int) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count == 2, components[0] == "Originals" else { return false }
        let prefix = String(format: "video-%04d.", sourceIndex)
        guard components[1].hasPrefix(prefix) else { return false }
        let suffix = components[1].dropFirst(prefix.count)
        return !suffix.isEmpty && suffix.utf8.count <= 8
            && suffix.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 122)
            }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value == value.lowercased()
            && value.unicodeScalars.allSatisfy {
                ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
            }
    }

    private static func approximatelyEqual(_ lhs: Double, _ rhs: Double) -> Bool {
        let scale = max(1, abs(lhs), abs(rhs))
        return abs(lhs - rhs) <= scale * 1e-9
    }
}
