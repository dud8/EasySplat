import CoreGraphics
import CoreImage
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

struct VideoFrameAllocationInput: Equatable, Sendable {
    let durationSeconds: Double
    let availableCandidateCount: Int
}

enum VideoFrameAllocationError: Error, Equatable {
    case invalidInput(index: Int)
    case insufficientBudgetForClipCoverage(required: Int, available: Int)
}

struct GlobalFrameTargets: Equatable, Sendable {
    let videoTargets: [Int]
    let photoTarget: Int
    var totalTargetCount: Int { videoTargets.reduce(0, +) + photoTarget }
}

struct IndexedFrameAnalysis: Sendable {
    let index: Int
    let analysis: FrameExtractionAnalysis
}

struct RefreshedVideoFrameAnalysis: Sendable {
    let receipts: [VideoInputReceipt]
    let supersededArtifactRemovals: [VideoFrameAnalysisArtifactRemovalToken]
    let creationLedger: VideoFrameAnalysisArtifactCreationLedger
}

struct VideoSourceAnalysisConcurrencySnapshot: Sendable, Equatable {
    let startedAnalysisTaskCount: Int
    let peakInFlightAnalysisTaskCount: Int
}

final class VideoSourceAnalysisConcurrencyMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var activeCount = 0
    private var startedCount = 0
    private var peakCount = 0

    func measure<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        lock.withLock {
            activeCount += 1
            startedCount += 1
            peakCount = max(peakCount, activeCount)
        }
        defer { lock.withLock { activeCount -= 1 } }
        return try await operation()
    }

    func snapshot() -> VideoSourceAnalysisConcurrencySnapshot {
        lock.withLock {
            VideoSourceAnalysisConcurrencySnapshot(startedAnalysisTaskCount: startedCount, peakInFlightAnalysisTaskCount: peakCount)
        }
    }
}

extension PipelineRunner {
    private static let maximumSelectedFrameManifestBytes = 4 * 1_024 * 1_024
    static let selectedFrameWorkerCount = 4
    static let selectedFrameWorkingByteBudget: UInt64 = 384 * 1_024 * 1_024
    static let maximumSelectedFrameDecodeDimension = RunPlanResolver.maximumDatasetImagePixelDimension
    private static let maximumSelectedFrameEncodedBytes: UInt64 = 512 * 1_024 * 1_024

    static func videoSourceAnalysisConcurrency(maximumConcurrentTasks: Int, videoSourceCount: Int) -> Int {
        guard videoSourceCount > 0 else { return 0 }
        return min(videoSourceCount, max(1, maximumConcurrentTasks))
    }

    func videoFrameAnalysisRequiresRefresh(metadata: ProjectMetadata, currentPlan: ResolvedRunPlan) throws -> Bool {
        guard metadata.input.hasVideos, let receipts = metadata.videoInputReceipts, !receipts.isEmpty else {
            return false
        }
        let policy = VideoFrameAnalysisPolicy(resolvedRunPlan: currentPlan)
        let identities = try VideoClipIdentityResolver.resolve(
            sourceSHA256s: receipts.map(\.sha256),
            pairingPolicy: currentPlan.pairingPolicy
        )
        let byIndex = Dictionary(uniqueKeysWithValues: identities.map { ($0.sourceIndex, $0) })
        return receipts.enumerated().contains { index, receipt in
            receipt.analysisPolicySHA256 != policy.sha256 || receipt.clipGroupID != byIndex[index]?.groupID
        }
    }

    func refreshVideoFrameAnalysisIfNeeded(
        metadata: ProjectMetadata,
        currentPlan: ResolvedRunPlan,
        inputLease: RuntimeInputSnapshotLease,
        paths: ProjectPaths
    ) async throws -> RefreshedVideoFrameAnalysis? {
        guard metadata.input.hasVideos, let receipts = metadata.videoInputReceipts,
              receipts.count == inputLease.videos.count, !receipts.isEmpty else { return nil }
        let policy = VideoFrameAnalysisPolicy(resolvedRunPlan: currentPlan)
        let identities = try VideoClipIdentityResolver.resolve(
            sourceSHA256s: receipts.map(\.sha256),
            pairingPolicy: currentPlan.pairingPolicy
        )
        let byIndex = Dictionary(uniqueKeysWithValues: identities.map { ($0.sourceIndex, $0) })
        guard try videoFrameAnalysisRequiresRefresh(metadata: metadata, currentPlan: currentPlan) else { return nil }

        try Task.checkCancellation()
        try inputLease.validate()
        let snapshotsByIndex = Dictionary(uniqueKeysWithValues: inputLease.videos.map { ($0.index, $0) })
        guard snapshotsByIndex.count == receipts.count else { throw RuntimeInputSnapshotError.invalidMetadata }

        let extractor = FrameExtractor()
        var sources: [FrameExtractionSource] = []
        sources.reserveCapacity(receipts.count)
        for index in receipts.indices {
            try Task.checkCancellation()
            guard let snap = snapshotsByIndex[index],
                  snap.projectRelativePath == receipts[index].projectRelativePath,
                  snap.byteCount == receipts[index].byteCount,
                  snap.sha256 == receipts[index].sha256 else {
                throw RuntimeInputSnapshotError.invalidMetadata
            }
            sources.append(try await extractor.inspect(snap.url, trim: receipts[index].trim))
        }
        let analyses = try await analyzeVideoSources(
            sources, options: policy.extractionOptions,
            targetCounts: [Int](repeating: policy.targetFrameCeiling, count: sources.count),
            maximumConcurrentTasks: policy.maximumConcurrentDecoders,
            concurrencyMeter: VideoSourceAnalysisConcurrencyMeter(),
            progress: { _, _ in }
        )
        try inputLease.validate()

        let creationLedger = VideoFrameAnalysisArtifactCreationLedger()
        var handedOff = false
        defer { if !handedOff { creationLedger.rollback() } }

        var refreshedReceipts: [VideoInputReceipt] = []
        var supersededRemovals: [VideoFrameAnalysisArtifactRemovalToken] = []
        for index in receipts.indices {
            try Task.checkCancellation()
            let receipt = receipts[index]
            guard let identity = byIndex[index] else { throw RuntimeInputSnapshotError.invalidMetadata }
            let analysis = analyses[index]
            let artifact = VideoFrameAnalysisArtifact(
                receipt: receipt, sourceIndex: index, clipGroupID: identity.groupID, policy: policy, analysis: analysis
            )
            let saved = try VideoFrameAnalysisArtifactStore.saveRegenerated(artifact, projectPaths: paths)
            creationLedger.record(saved.cleanupToken)
            let newPath = try paths.projectRelativePath(for: saved.url)
            guard newPath != receipt.analysisArtifactPath else { throw VideoFrameAnalysisArtifactStoreError.unsafePath }

            refreshedReceipts.append(VideoInputReceipt(
                projectRelativePath: receipt.projectRelativePath, safeDisplayName: receipt.safeDisplayName,
                byteCount: receipt.byteCount, sha256: receipt.sha256,
                trackID: analysis.primaryTrack.trackID, pixelWidth: analysis.primaryTrack.width,
                pixelHeight: analysis.primaryTrack.height, durationSeconds: analysis.durationSeconds,
                nominalFrameRate: analysis.primaryTrack.nominalFrameRate, isHDR: analysis.primaryTrack.isHDR,
                decodedFrameCount: analysis.decodedFrameCount,
                transformA: analysis.preferredTransform.a, transformB: analysis.preferredTransform.b,
                transformC: analysis.preferredTransform.c, transformD: analysis.preferredTransform.d,
                transformTX: analysis.preferredTransform.tx, transformTY: analysis.preferredTransform.ty,
                clipGroupID: identity.groupID, analysisPolicySHA256: policy.sha256,
                analysisArtifactPath: newPath, analysisArtifactByteCount: saved.evidence.byteCount,
                analysisArtifactSHA256: saved.evidence.sha256, trim: receipt.trim
            ))
            supersededRemovals.append(try VideoFrameAnalysisArtifactStore.makeRemovalToken(
                at: paths.resolveProjectRelativePath(receipt.analysisArtifactPath),
                expectedEvidence: VideoFrameAnalysisArtifactFileEvidence(
                    byteCount: receipt.analysisArtifactByteCount, sha256: receipt.analysisArtifactSHA256
                ),
                sourceIndex: index, projectPaths: paths
            ))
        }
        try tooling.checkCancellation()
        try inputLease.validate()
        handedOff = true
        return RefreshedVideoFrameAnalysis(
            receipts: refreshedReceipts, supersededArtifactRemovals: supersededRemovals, creationLedger: creationLedger
        )
    }

    static func durationAwareVideoFrameTarget(
        durations: [Double],
        frameCeiling: Int,
        analysisFrameRate: Int,
        detail: DetailProfile
    ) -> Int? {
        guard !durations.isEmpty, frameCeiling > 0, analysisFrameRate > 0,
              durations.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        guard detail == .fast else { return frameCeiling }
        let totalDuration = durations.reduce(0, +)
        guard totalDuration.isFinite, totalDuration > 0 else { return nil }
        let durationTarget = ceil(totalDuration * Double(analysisFrameRate))
        guard durationTarget.isFinite, durationTarget > 0 else { return nil }
        if durationTarget >= Double(frameCeiling) { return frameCeiling }
        let (clipCoverage, overflowed) = durations.count.multipliedReportingOverflow(by: 2)
        guard !overflowed else { return frameCeiling }
        return min(frameCeiling, max(30, clipCoverage, Int(durationTarget)))
    }

    func analyzeVideoSources(
        _ sources: [FrameExtractionSource],
        options: FrameExtractionOptions,
        targetCounts: [Int],
        maximumConcurrentTasks: Int,
        concurrencyMeter: VideoSourceAnalysisConcurrencyMeter,
        progress: @escaping @Sendable (Int, Double) -> Void
    ) async throws -> [FrameExtractionAnalysis] {
        guard !sources.isEmpty, sources.count == targetCounts.count, targetCounts.allSatisfy({ $0 > 0 }) else {
            throw PipelineError.invalidInput
        }
        let concurrency = min(sources.count, max(1, maximumConcurrentTasks))
        return try await withThrowingTaskGroup(of: IndexedFrameAnalysis.self) { group in
            var nextIndex = 0
            var results = [FrameExtractionAnalysis?](repeating: nil, count: sources.count)

            func submit(_ index: Int) {
                let source = sources[index]
                var mutableOptions = options
                mutableOptions.targetCount = targetCounts[index]
                let sourceOptions = mutableOptions
                group.addTask {
                    try Task.checkCancellation()
                    let analysis = try await concurrencyMeter.measure {
                        try await FrameExtractor().analyze(source, options: sourceOptions) { fraction, _ in
                            progress(index, fraction)
                        }
                    }
                    return IndexedFrameAnalysis(index: index, analysis: analysis)
                }
            }

            while nextIndex < concurrency {
                submit(nextIndex)
                nextIndex += 1
            }
            while let result = try await group.next() {
                results[result.index] = result.analysis
                if nextIndex < sources.count {
                    submit(nextIndex)
                    nextIndex += 1
                }
            }
            guard results.allSatisfy({ $0 != nil }) else { throw PipelineError.invalidInput }
            return results.compactMap { $0 }
        }
    }

    enum FrameBudgetProjection: Equatable, Sendable {
        case evenlySpaced, rankedPrefix, preserve
    }

    struct SelectedFrameGroup: Sendable {
        let id: String
        let frames: [URL]
        let isVideo: Bool
        let budgetProjection: FrameBudgetProjection
        let videoSource: SelectedVideoSource?
        let videoOriginsByFileName: [String: VideoFrameOrigin]
        let sourceBindingsByFileName: [String: SelectedInputSource]

        init(
            id: String,
            frames: [URL],
            isVideo: Bool,
            budgetProjection: FrameBudgetProjection = .evenlySpaced,
            videoSource: SelectedVideoSource? = nil,
            videoOriginsByFileName: [String: VideoFrameOrigin] = [:],
            sourceBindingsByFileName: [String: SelectedInputSource] = [:]
        ) {
            self.id = id
            self.frames = frames
            self.isVideo = isVideo
            self.budgetProjection = budgetProjection
            self.videoSource = videoSource
            self.videoOriginsByFileName = videoOriginsByFileName
            self.sourceBindingsByFileName = sourceBindingsByFileName
        }
    }

    struct SelectedInputSource: Equatable, Sendable {
        let projectRelativePath: String
        let sha256: String
        let photoRetainedRank: Int?

        init(projectRelativePath: String, sha256: String, photoRetainedRank: Int? = nil) {
            self.projectRelativePath = projectRelativePath
            self.sha256 = sha256
            self.photoRetainedRank = photoRetainedRank
        }
    }

    struct SelectedVideoSource: Codable, Equatable, Sendable {
        let projectRelativePath, sourceSHA256: String
        let trackID: Int32
        let pixelWidth, pixelHeight: Int
        let nominalFrameRate: Double
        let trackStartSeconds: Double?
        let transformA, transformB, transformC, transformD, transformTX, transformTY: Double

        init(projectRelativePath: String, sourceSHA256: String, source: FrameExtractionSource) {
            self.projectRelativePath = projectRelativePath
            self.sourceSHA256 = sourceSHA256
            trackID = source.primaryTrack.trackID
            pixelWidth = source.primaryTrack.width
            pixelHeight = source.primaryTrack.height
            nominalFrameRate = source.primaryTrack.nominalFrameRate
            trackStartSeconds = source.primaryTrack.startSeconds == 0 ? nil : source.primaryTrack.startSeconds
            transformA = source.preferredTransform.a
            transformB = source.preferredTransform.b
            transformC = source.preferredTransform.c
            transformD = source.preferredTransform.d
            transformTX = source.preferredTransform.tx
            transformTY = source.preferredTransform.ty
        }

        var isValidEvidence: Bool {
            let comps = projectRelativePath.split(separator: "/")
            return comps.count == 2 && comps[0] == "Originals"
                && sourceSHA256.count == 64 && sourceSHA256 == sourceSHA256.lowercased()
                && sourceSHA256.allSatisfy(\.isHexDigit)
                && trackID > 0 && pixelWidth > 0 && pixelHeight > 0
                && nominalFrameRate.isFinite && nominalFrameRate >= 0
                && (trackStartSeconds.map { $0.isFinite && $0 >= 0 } ?? true)
                && [transformA, transformB, transformC, transformD, transformTX, transformTY].allSatisfy(\.isFinite)
        }
    }

    struct SelectedFrameNormalization: Codable, Equatable, Sendable {
        let sourcePixelWidth, sourcePixelHeight, sourceOrientation, maximumPixelDimension: Int
        let outputPixelWidth, outputPixelHeight: Int
        let outputFormat: String
        let transcoded: Bool
    }

    struct SelectedFrameMapping: Codable, Equatable, Sendable {
        enum Source: Equatable, Sendable {
            case video(timestampSeconds: Double?, videoSource: SelectedVideoSource?, videoOrigin: VideoFrameOrigin?)
            case photo(retainedRank: Int?)
        }

        static let currentSchemaVersion = 3

        let schemaVersion: Int
        let outputFileName, groupId: String
        let source: Source
        let lowLightExposureEV: Double?
        let sourceProjectRelativePath, sourceSHA256: String?
        let selectedSHA256, selectedPixelSHA256: String?
        let normalization: SelectedFrameNormalization?

        var isVideo: Bool {
            if case .video = source { return true }
            return false
        }

        var timestampSeconds: Double? {
            if case .video(let timestampSeconds, _, _) = source { return timestampSeconds }
            return nil
        }

        var photoRetainedRank: Int? {
            if case .photo(let retainedRank) = source { return retainedRank }
            return nil
        }

        var videoSource: SelectedVideoSource? {
            if case .video(_, let videoSource, _) = source { return videoSource }
            return nil
        }

        var videoOrigin: VideoFrameOrigin? {
            if case .video(_, _, let videoOrigin) = source { return videoOrigin }
            return nil
        }

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case outputFileName
            case groupId
            case isVideo
            case timestampSeconds
            case lowLightExposureEV
            case sourceProjectRelativePath
            case sourceSHA256
            case photoRetainedRank
            case selectedSHA256
            case selectedPixelSHA256
            case normalization
            case videoSource
            case videoOrigin
        }

        init(
            schemaVersion: Int = currentSchemaVersion,
            outputFileName: String,
            groupId: String,
            source: Source,
            lowLightExposureEV: Double? = nil,
            sourceProjectRelativePath: String? = nil,
            sourceSHA256: String? = nil,
            selectedSHA256: String? = nil,
            selectedPixelSHA256: String? = nil,
            normalization: SelectedFrameNormalization? = nil
        ) {
            self.schemaVersion = schemaVersion
            self.outputFileName = outputFileName
            self.groupId = groupId
            self.source = source
            self.lowLightExposureEV = lowLightExposureEV
            self.sourceProjectRelativePath = sourceProjectRelativePath
            self.sourceSHA256 = sourceSHA256
            self.selectedSHA256 = selectedSHA256
            self.selectedPixelSHA256 = selectedPixelSHA256
            self.normalization = normalization
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            outputFileName = try container.decode(String.self, forKey: .outputFileName)
            groupId = try container.decode(String.self, forKey: .groupId)
            let isVideo = try container.decode(Bool.self, forKey: .isVideo)
            let timestampSeconds = try container.decodeIfPresent(Double.self, forKey: .timestampSeconds)
            lowLightExposureEV = try container.decodeIfPresent(Double.self, forKey: .lowLightExposureEV)
            sourceProjectRelativePath = try container.decodeIfPresent(String.self, forKey: .sourceProjectRelativePath)
            sourceSHA256 = try container.decodeIfPresent(String.self, forKey: .sourceSHA256)
            let photoRetainedRank = try container.decodeIfPresent(Int.self, forKey: .photoRetainedRank)
            selectedSHA256 = try container.decodeIfPresent(String.self, forKey: .selectedSHA256)
            selectedPixelSHA256 = try container.decodeIfPresent(String.self, forKey: .selectedPixelSHA256)
            normalization = try container.decodeIfPresent(SelectedFrameNormalization.self, forKey: .normalization)
            let videoSource = try container.decodeIfPresent(SelectedVideoSource.self, forKey: .videoSource)
            let videoOrigin = try container.decodeIfPresent(VideoFrameOrigin.self, forKey: .videoOrigin)
            if isVideo {
                guard photoRetainedRank == nil else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .photoRetainedRank,
                        in: container,
                        debugDescription: "Video frame mapping must not carry photoRetainedRank."
                    )
                }
                source = .video(timestampSeconds: timestampSeconds, videoSource: videoSource, videoOrigin: videoOrigin)
            } else {
                guard timestampSeconds == nil, videoSource == nil, videoOrigin == nil else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .isVideo,
                        in: container,
                        debugDescription: "Photo frame mapping must not carry video metadata."
                    )
                }
                source = .photo(retainedRank: photoRetainedRank)
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(outputFileName, forKey: .outputFileName)
            try container.encode(groupId, forKey: .groupId)
            switch source {
            case let .video(timestampSeconds, videoSource, videoOrigin):
                try container.encode(true, forKey: .isVideo)
                try container.encodeIfPresent(timestampSeconds, forKey: .timestampSeconds)
                try container.encodeIfPresent(videoSource, forKey: .videoSource)
                try container.encodeIfPresent(videoOrigin, forKey: .videoOrigin)
            case let .photo(retainedRank):
                try container.encode(false, forKey: .isVideo)
                try container.encodeIfPresent(retainedRank, forKey: .photoRetainedRank)
            }
            try container.encodeIfPresent(lowLightExposureEV, forKey: .lowLightExposureEV)
            try container.encodeIfPresent(sourceProjectRelativePath, forKey: .sourceProjectRelativePath)
            try container.encodeIfPresent(sourceSHA256, forKey: .sourceSHA256)
            try container.encodeIfPresent(selectedSHA256, forKey: .selectedSHA256)
            try container.encodeIfPresent(selectedPixelSHA256, forKey: .selectedPixelSHA256)
            try container.encodeIfPresent(normalization, forKey: .normalization)
        }

        var hasValidPhotoRetainedRankLineage: Bool {
            switch source {
            case .video: true
            case .photo(let retainedRank): retainedRank.map { $0 >= 0 } == true
            }
        }
    }

    var supportedImageExtensions: Set<String> { PhotoInputPreflight.supportedExtensions }

    func selectedFrameOutputExtension(for source: URL) -> String {
        switch source.pathExtension.lowercased() {
        case "", "heic", "heif", "jpeg": "jpg"
        case "tif", "tiff": "png"
        case let ext: ext
        }
    }

    func datasetSelectedFrameOutputExtension(for source: URL) -> String {
        let ext = source.pathExtension.lowercased()
        return ext.isEmpty ? "jpg" : ext
    }

    func selectedImagesHaveUniformPixelDimensions(_ images: [URL]) throws -> Bool {
        try selectedImageUniformPixelDimensions(images) != nil
    }

    func selectedImageUniformPixelDimensions(_ images: [URL]) throws -> SelectedImagePixelDimensions? {
        do {
            return try SelectedImageCameraGroupingPolicy.uniformPixelDimensions(images)
        } catch SelectedImageCameraGroupingPolicy.Error.unreadableImage(let name) {
            throw PipelineError.imageTranscodeFailed("Failed to inspect selected image: \(name)")
        }
    }

    func copySelected(
        groups: [SelectedFrameGroup],
        to directory: URL,
        manifestURL: URL,
        maxDimension: CGFloat,
        projectPaths: ProjectPaths? = nil,
        datasetPreservesSourceBytes: Bool = false,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> (frames: [URL], manifest: [SelectedFrameMapping], verifiedIdentities: [String: SelectedFrameContentIdentity]) {
        let total = groups.reduce(0) { $0 + $1.frames.count }
        let requiresLineage = projectPaths != nil
        var copies: [SelectedFrameCopy] = []
        copies.reserveCapacity(total)
        for group in groups {
            for frame in group.frames {
                try Task.checkCancellation()
                let name = frame.lastPathComponent
                let ext = datasetPreservesSourceBytes
                    ? datasetSelectedFrameOutputExtension(for: frame)
                    : selectedFrameOutputExtension(for: frame)
                let destination = directory.appendingPathComponent(String(format: "frame_%06d.%@", copies.count, ext))
                let sourceBinding: SelectedInputSource? = if !requiresLineage { nil }
                else if group.isVideo {
                    group.videoSource.map { SelectedInputSource(projectRelativePath: $0.projectRelativePath, sha256: $0.sourceSHA256) }
                } else {
                    group.sourceBindingsByFileName[name]
                }
                copies.append(SelectedFrameCopy(
                    source: frame, destination: destination, groupID: group.id, isVideo: group.isVideo,
                    videoSource: group.videoSource, videoOrigin: group.videoOriginsByFileName[name], sourceBinding: sourceBinding
                ))
            }
        }

        var manifest: [SelectedFrameMapping] = []
        var identities: [String: SelectedFrameContentIdentity] = [:]
        manifest.reserveCapacity(total)
        identities.reserveCapacity(total)

        let immutableCopies = copies
        let contextPool = CIContextPool()
        func runBatch(_ indices: Range<Int>) throws {
            try Task.checkCancellation()
            let results = Self.selectedFrameBatch(indices) { index -> (SelectedFrameNormalizationResult, SelectedFrameContentIdentity) in
                let copy = immutableCopies[index]
                if requiresLineage, copy.isVideo {
                    guard copy.videoSource != nil, copy.videoOrigin?.isValidEvidence == true else { throw PipelineError.invalidInput }
                }
                if requiresLineage, !copy.isVideo {
                    guard let rank = copy.sourceBinding?.photoRetainedRank, rank >= 0 else { throw PipelineError.invalidInput }
                }
                try? FileManager.default.removeItem(at: copy.destination)
                var ciContext = contextPool.checkout()
                defer { contextPool.checkin(ciContext) }
                let norm = try copySelectedFrame(
                    source: copy.source, destination: copy.destination, maxDimension: maxDimension,
                    preservesSourceBytes: datasetPreservesSourceBytes, context: &ciContext
                )
                let identity = try Self.selectedFrameContentIdentity(
                    at: copy.destination, maximumPixelDimension: norm.evidence.maximumPixelDimension
                )
                return (norm, identity)
            }
            for (offset, result) in results.enumerated() {
                let (norm, identity) = try result.get()
                let copy = copies[indices.lowerBound + offset]
                let name = copy.destination.lastPathComponent
                identities[name] = identity
                let source: SelectedFrameMapping.Source = copy.isVideo
                    ? .video(
                        timestampSeconds: copy.videoOrigin?.timestampSeconds,
                        videoSource: copy.videoSource,
                        videoOrigin: copy.videoOrigin
                    )
                    : .photo(retainedRank: copy.sourceBinding?.photoRetainedRank)
                manifest.append(SelectedFrameMapping(
                    outputFileName: name, groupId: copy.groupID, source: source,
                    lowLightExposureEV: norm.lowLightExposureEV,
                    sourceProjectRelativePath: copy.sourceBinding?.projectRelativePath,
                    sourceSHA256: copy.sourceBinding?.sha256,
                    selectedSHA256: identity.sha256, selectedPixelSHA256: identity.pixelSHA256,
                    normalization: norm.evidence
                ))
                let count = manifest.count
                if count % 5 == 0 || count == total {
                    progress?(Double(count) / Double(total), "Copying selected frames \(count)/\(total)")
                }
            }
        }

        var batchStart = 0
        var batchBytes: UInt64 = 0
        for index in copies.indices {
            try Task.checkCancellation()
            let bytes = Self.selectedFrameCopyWorkingBytes(at: copies[index].source)
            if index - batchStart == Self.selectedFrameWorkerCount || bytes > Self.selectedFrameWorkingByteBudget - batchBytes {
                try runBatch(batchStart..<index)
                batchStart = index
                batchBytes = 0
            }
            batchBytes += bytes
        }
        try runBatch(batchStart..<copies.count)

        try Task.checkCancellation()
        try saveSelectedFrameManifest(manifest, to: manifestURL)
        return (copies.map(\.destination), manifest, identities)
    }

    private final class CIContextPool: @unchecked Sendable {
        private let lock = NSLock()
        private var contexts: [CIContext] = []

        func checkout() -> CIContext? {
            lock.withLock { contexts.popLast() }
        }

        func checkin(_ context: CIContext?) {
            guard let context else { return }
            lock.withLock { contexts.append(context) }
        }
    }

    private struct SelectedFrameCopy: Sendable {
        let source, destination: URL
        let groupID: String
        let isVideo: Bool
        let videoSource: SelectedVideoSource?
        let videoOrigin: VideoFrameOrigin?
        let sourceBinding: SelectedInputSource?
    }

    private struct SelectedFrameNormalizationResult: Sendable {
        let lowLightExposureEV: Double?
        let evidence: SelectedFrameNormalization
    }

    // keep autoreleasepool inside concurrentPerform or ImageIO/Metal buffers pile up in RAM
    static func selectedFrameBatch<Value: Sendable>(_ indices: Range<Int>, work: @Sendable (Int) throws -> Value) -> [Result<Value, Error>] {
        if indices.count <= 1 {
            return indices.map { i in Result { try autoreleasepool { try work(i) } } }
        }
        let results = Mutex(Array<Result<Value, Error>?>(repeating: nil, count: indices.count))
        DispatchQueue.concurrentPerform(iterations: indices.count) { offset in
            let res = Result { try autoreleasepool { try work(indices.lowerBound + offset) } }
            results.withLock { $0[offset] = res }
        }
        return results.withLock { $0.map { $0! } }
    }

    static func selectedFrameWorkingBytes(encodedBytes: UInt64, width: Int, height: Int) -> UInt64 {
        let bytesPerPixel: UInt64 = 16
        let budget = selectedFrameWorkingByteBudget
        guard width > 0, height > 0, encodedBytes < budget,
              UInt64(width) <= (budget - encodedBytes) / bytesPerPixel / UInt64(height) else {
            return budget
        }
        return encodedBytes + UInt64(width) * UInt64(height) * bytesPerPixel
    }

    private static func selectedFrameCopyWorkingBytes(at url: URL) -> UInt64 {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
                  let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                return selectedFrameWorkingByteBudget
            }
            return selectedFrameWorkingBytes(encodedBytes: UInt64(max(0, size)), width: width, height: height)
        }
    }

    struct SelectedFrameContentIdentity: Equatable, Sendable {
        let byteCount: UInt64
        let sha256: String
        let pixelSHA256: String
        let maximumPixelDimension: Int
    }

    static func selectedFrameRequiresTranscode(
        exposureEV: Double,
        sourceExtension: String,
        orientation: Int,
        largestDimension: Int,
        boundedDimension: Int,
        requiresSDRBridge: Bool
    ) -> Bool {
        exposureEV > 0
            || ["heic", "heif", "tif", "tiff"].contains(sourceExtension.lowercased())
            || orientation != 1
            || largestDimension > boundedDimension
            || requiresSDRBridge
    }

    private func copySelectedFrame(
        source: URL,
        destination: URL,
        maxDimension: CGFloat,
        preservesSourceBytes: Bool,
        context: inout CIContext?
    ) throws -> SelectedFrameNormalizationResult {
        let exposureEV = preservesSourceBytes ? 0 : ((try? FrameScoring.scoreFrame(at: source).lowLightExposureEV) ?? 0)
        guard let sourceRef = CGImageSourceCreateWithURL(source as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(sourceRef, CGImageSourceGetPrimaryImageIndex(sourceRef), nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            throw PipelineError.imageTranscodeFailed("Failed to inspect selected image: \(source.lastPathComponent)")
        }
        let largestDim = max(width, height)
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let resolvedMaxDim: Int = if maxDimension.isFinite, maxDimension > 0 {
            maxDimension >= CGFloat(Int.max) ? Int.max : max(1, Int(maxDimension.rounded(.down)))
        } else {
            largestDim
        }
        let boundedDim = min(largestDim, resolvedMaxDim)
        let needsTranscode = preservesSourceBytes ? false : Self.selectedFrameRequiresTranscode(
            exposureEV: exposureEV, sourceExtension: source.pathExtension, orientation: orientation,
            largestDimension: largestDim, boundedDimension: boundedDim,
            requiresSDRBridge: SDRImageDecoder.bridgeReason(source: sourceRef, properties: props) != nil
        )
        guard needsTranscode else {
            try FileManager.default.copyItem(at: source, to: destination)
            return SelectedFrameNormalizationResult(
                lowLightExposureEV: nil,
                evidence: SelectedFrameNormalization(
                    sourcePixelWidth: width, sourcePixelHeight: height, sourceOrientation: orientation,
                    maximumPixelDimension: resolvedMaxDim, outputPixelWidth: width, outputPixelHeight: height,
                    outputFormat: destination.pathExtension.lowercased(), transcoded: false
                )
            )
        }
        let outDims = try Self.transcodeSelectedFrame(
            source: source, sourceRef: sourceRef, properties: props, destination: destination,
            boundedDimension: boundedDim, exposureEV: exposureEV, context: &context
        )
        return SelectedFrameNormalizationResult(
            lowLightExposureEV: exposureEV > 0 ? exposureEV : nil,
            evidence: SelectedFrameNormalization(
                sourcePixelWidth: width, sourcePixelHeight: height, sourceOrientation: orientation,
                maximumPixelDimension: resolvedMaxDim, outputPixelWidth: outDims.width, outputPixelHeight: outDims.height,
                outputFormat: destination.pathExtension.lowercased(), transcoded: true
            )
        )
    }

    static func reproduceSelectedFrame(
        source: URL,
        destination: URL,
        normalization: SelectedFrameNormalization,
        exposureEV: Double?
    ) throws {
        guard let sourceRef = CGImageSourceCreateWithURL(source as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(sourceRef, CGImageSourceGetPrimaryImageIndex(sourceRef), nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width == normalization.sourcePixelWidth, height == normalization.sourcePixelHeight,
              ((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == normalization.sourceOrientation,
              normalization.maximumPixelDimension > 0, normalization.outputPixelWidth > 0, normalization.outputPixelHeight > 0,
              normalization.outputFormat == destination.pathExtension.lowercased(),
              exposureEV.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw PipelineError.imageTranscodeFailed("Selected-frame normalization evidence does not match its source.")
        }
        let boundedDim = min(max(width, height), normalization.maximumPixelDimension)
        let mustTranscode = Self.selectedFrameRequiresTranscode(
            exposureEV: exposureEV ?? 0, sourceExtension: source.pathExtension, orientation: normalization.sourceOrientation,
            largestDimension: max(width, height), boundedDimension: boundedDim,
            requiresSDRBridge: SDRImageDecoder.bridgeReason(source: sourceRef, properties: props) != nil
        )
        guard mustTranscode == normalization.transcoded else {
            throw PipelineError.imageTranscodeFailed("Selected-frame normalization mode does not match its source.")
        }
        if !mustTranscode {
            guard width == normalization.outputPixelWidth, height == normalization.outputPixelHeight else {
                throw PipelineError.imageTranscodeFailed("Selected-frame output dimensions changed during verification.")
            }
            try FileManager.default.copyItem(at: source, to: destination)
        } else {
            var context: CIContext?
            let dims = try transcodeSelectedFrame(
                source: source, sourceRef: sourceRef, properties: props, destination: destination,
                boundedDimension: boundedDim, exposureEV: exposureEV ?? 0, context: &context,
                recordedDimension: max(normalization.outputPixelWidth, normalization.outputPixelHeight)
            )
            guard dims.width == normalization.outputPixelWidth, dims.height == normalization.outputPixelHeight else {
                throw PipelineError.imageTranscodeFailed("Selected-frame output dimensions changed during verification.")
            }
        }
    }

    static func selectedFrameContentIdentity(
        at url: URL,
        maximumBytes: UInt64 = maximumSelectedFrameEncodedBytes,
        maximumPixelDimension: Int = maximumSelectedFrameDecodeDimension,
        matching verifiedIdentity: SelectedFrameContentIdentity? = nil
    ) throws -> SelectedFrameContentIdentity {
        guard maximumBytes > 0, maximumPixelDimension > 0, maximumPixelDimension <= maximumSelectedFrameDecodeDimension else {
            throw PipelineError.imageTranscodeFailed("Selected image decode limits are invalid: \(url.lastPathComponent)")
        }
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(
                at: url,
                maximumBytes: Int(min(maximumBytes, UInt64(Int.max)))
            )
        } catch {
            throw PipelineError.imageTranscodeFailed("Failed to read selected image: \(url.lastPathComponent)")
        }
        guard !data.isEmpty else {
            throw PipelineError.imageTranscodeFailed("Selected image is empty: \(url.lastPathComponent)")
        }
        let byteCount = UInt64(data.count)
        let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let verifiedIdentity {
            guard verifiedIdentity.byteCount == byteCount,
                  verifiedIdentity.sha256 == sha256,
                  verifiedIdentity.maximumPixelDimension <= maximumPixelDimension else {
                throw PipelineError.imageTranscodeFailed("Selected image content changed: \(url.lastPathComponent)")
            }
            return SelectedFrameContentIdentity(
                byteCount: byteCount, sha256: sha256,
                pixelSHA256: verifiedIdentity.pixelSHA256,
                maximumPixelDimension: maximumPixelDimension
            )
        }
        let pixelSHA256 = try autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw PipelineError.imageTranscodeFailed("Failed to inspect selected image pixels: \(url.lastPathComponent)")
            }
            return try selectedFramePixelSHA256(
                source: source, label: url.lastPathComponent, maximumPixelDimension: maximumPixelDimension
            )
        }
        return SelectedFrameContentIdentity(
            byteCount: byteCount, sha256: sha256, pixelSHA256: pixelSHA256, maximumPixelDimension: maximumPixelDimension
        )
    }

    static func selectedFramePixelSHA256(at url: URL, maximumPixelDimension: Int = maximumSelectedFrameDecodeDimension) throws -> String {
        try selectedFrameContentIdentity(at: url, maximumPixelDimension: maximumPixelDimension).pixelSHA256
    }

    private static func selectedFramePixelSHA256(source: CGImageSource, label: String, maximumPixelDimension: Int) throws -> String {
        let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, primaryIndex, nil) as? [CFString: Any],
              let declaredWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let declaredHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              declaredWidth > 0, declaredHeight > 0,
              declaredWidth <= maximumPixelDimension, declaredHeight <= maximumPixelDimension,
              let image = CGImageSourceCreateThumbnailAtIndex(source, primaryIndex, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: false,
                  kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary),
              image.width == declaredWidth, image.height == declaredHeight,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw PipelineError.imageTranscodeFailed("Failed to decode selected image pixels: \(label)")
        }
        let (bytesPerRow, rowOverflow) = image.width.multipliedReportingOverflow(by: 4)
        let (pixelBytes, imageOverflow) = bytesPerRow.multipliedReportingOverflow(by: image.height)
        let maxPixelBytes = maximumSelectedFrameDecodeDimension * maximumSelectedFrameDecodeDimension * 4
        guard !rowOverflow, !imageOverflow, pixelBytes > 0, pixelBytes <= maxPixelBytes else {
            throw PipelineError.imageTranscodeFailed("Selected image dimensions are too large: \(label)")
        }
        var pixels = [UInt8](repeating: 0, count: pixelBytes)
        guard let ctx = CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw PipelineError.imageTranscodeFailed("Failed to normalize selected image pixels: \(label)")
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var hasher = SHA256()
        var w = UInt64(image.width).bigEndian
        var h = UInt64(image.height).bigEndian
        withUnsafeBytes(of: &w) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: &h) { hasher.update(bufferPointer: $0) }
        pixels.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func transcodeSelectedFrame(
        source: URL,
        sourceRef: CGImageSource,
        properties: [CFString: Any],
        destination: URL,
        boundedDimension: Int,
        exposureEV: Double,
        context: inout CIContext?,
        recordedDimension: Int? = nil
    ) throws -> (width: Int, height: Int) {
        try Task.checkCancellation()
        guard let image = SDRImageDecoder.createOrientedThumbnail(
            source: sourceRef, properties: properties, maximumPixelDimension: boundedDimension
        ) else {
            throw PipelineError.imageTranscodeFailed("Failed to decode selected image: \(source.lastPathComponent)")
        }
        try Task.checkCancellation()
        // ImageIO can cap a later HEIC image at the dimensions of image zero.
        // When replaying an old selection, reproduce the size it actually saved.
        var outputImage = image
        var orientation: Int32 = 1
        let primary = CGImageSourceGetPrimaryImageIndex(sourceRef)
        if primary != 0, max(image.width, image.height) < (recordedDimension ?? boundedDimension) {
            let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            var options: [CFString: Any] = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR]
            if let factor = [8, 4, 2].first(where: { max(width, height) / $0 >= boundedDimension }) {
                options[kCGImageSourceSubsampleFactor] = factor
            }
            guard let full = CGImageSourceCreateImageAtIndex(sourceRef, primary, options as CFDictionary) else {
                throw PipelineError.imageTranscodeFailed("Failed to decode selected image: \(source.lastPathComponent)")
            }
            outputImage = full
            orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
        }
        let longest = max(outputImage.width, outputImage.height)
        if exposureEV > 0 || orientation != 1 || longest > boundedDimension {
            var adjusted = CIImage(cgImage: outputImage).oriented(forExifOrientation: orientation)
            if longest > boundedDimension {
                let scale = CGFloat(boundedDimension) / CGFloat(longest)
                adjusted = adjusted.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
            }
            if exposureEV > 0 {
                adjusted = adjusted.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposureEV])
            }
            let linearCS = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
            let outCS = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let ciCtx = context ?? CIContext(options: [.cacheIntermediates: false, .workingColorSpace: linearCS, .outputColorSpace: outCS])
            context = ciCtx
            let extent = adjusted.extent
            let bounds = CGRect(x: 0, y: 0, width: max(1, extent.width.rounded()), height: max(1, extent.height.rounded()))
            guard let rendered = ciCtx.createCGImage(adjusted, from: bounds)
                ?? (orientation == 1 && longest <= boundedDimension ? softwareExposureAdjustedImage(outputImage, exposureEV: exposureEV) : nil) else {
                throw PipelineError.imageTranscodeFailed("Failed to adjust low-light image: \(source.lastPathComponent)")
            }
            outputImage = rendered
        }
        let outputType: UTType = destination.pathExtension.lowercased() == "png" ? .png : .jpeg
        guard let destRef = CGImageDestinationCreateWithURL(destination as CFURL, outputType.identifier as CFString, 1, nil) else {
            throw PipelineError.imageTranscodeFailed("Failed to create selected image: \(destination.lastPathComponent)")
        }
        var options = safeCameraMetadata(from: properties)
        if outputType == .jpeg { options[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        CGImageDestinationAddImage(destRef, outputImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destRef) else {
            throw PipelineError.imageTranscodeFailed("Failed to write selected image: \(destination.lastPathComponent)")
        }
        return (outputImage.width, outputImage.height)
    }

    static func softwareExposureAdjustedImage(_ image: CGImage, exposureEV: Double) -> CGImage? {
        guard exposureEV.isFinite, image.width > 0, image.height > 0 else { return nil }
        let (pixelCount, pOverflow) = image.width.multipliedReportingOverflow(by: image.height)
        let (byteCount, bOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        let multiplier = exp2(exposureEV)
        guard !pOverflow, !bOverflow, byteCount > 0, multiplier.isFinite, multiplier > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        // CPU fallback when CIContext.createCGImage bails; premultiplied sRGB LUT avoids pow() per pixel
        var lut = [UInt8](repeating: 0, count: 256 * 256)
        for alphaByte in 1...255 {
            let alpha = Double(alphaByte) / 255
            for ch in 0...255 {
                let encoded = min(1, Double(ch) / 255 / alpha)
                let linear = encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
                let adj = min(1, linear * multiplier)
                let adjEnc = adj <= 0.0031308 ? adj * 12.92 : 1.055 * pow(adj, 1 / 2.4) - 0.055
                lut[alphaByte * 256 + ch] = UInt8(min(255, max(0, adjEnc * alpha * 255)).rounded())
            }
        }
        var pixels = [UInt8](repeating: 0, count: byteCount)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress,
                  let ctx = CGContext(
                      data: base, width: image.width, height: image.height, bitsPerComponent: 8,
                      bytesPerRow: image.width * 4, space: colorSpace,
                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let ptr = bytes.bindMemory(to: UInt8.self)
            for offset in stride(from: 0, to: byteCount, by: 4) {
                let alpha = Int(ptr[offset + 3])
                for c in 0..<3 { ptr[offset + c] = lut[alpha * 256 + Int(ptr[offset + c])] }
            }
            return ctx.makeImage()
        }
    }

    private static func safeCameraMetadata(from properties: [CFString: Any]) -> [CFString: Any] {
        var output: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if let sourceTIFF = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            var tiff: [CFString: Any] = [:]
            for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel] {
                if let val = boundedMetadataString(sourceTIFF[key]) { tiff[key] = val }
            }
            if !tiff.isEmpty { output[kCGImagePropertyTIFFDictionary] = tiff }
        }
        if let sourceExif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            var exif: [CFString: Any] = [:]
            for key in [kCGImagePropertyExifFocalLength, kCGImagePropertyExifFocalLenIn35mmFilm] {
                if let val = sourceExif[key] as? NSNumber, val.doubleValue.isFinite, val.doubleValue > 0, val.doubleValue <= 10_000 {
                    exif[key] = val
                }
            }
            if let lens = boundedMetadataString(sourceExif[kCGImagePropertyExifLensModel]) {
                exif[kCGImagePropertyExifLensModel] = lens
            }
            if !exif.isEmpty { output[kCGImagePropertyExifDictionary] = exif }
        }
        return output
    }

    private static func boundedMetadataString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256, !trimmed.contains("\0") else { return nil }
        return trimmed
    }

    func saveSelectedFrameManifest(_ manifest: [SelectedFrameMapping], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: url, options: [.atomic])
    }

    func loadSelectedFrameManifest(from url: URL) throws -> [SelectedFrameMapping] {
        try loadSelectedFrameManifest(data: try BoundedFileReader.readRegularFile(at: url, maximumBytes: Self.maximumSelectedFrameManifestBytes))
    }

    func loadSelectedFrameManifest(data: Data) throws -> [SelectedFrameMapping] {
        guard !data.isEmpty, data.count <= Self.maximumSelectedFrameManifestBytes else { throw PipelineError.invalidInput }
        let manifest = try JSONDecoder().decode([SelectedFrameMapping].self, from: data)
        guard manifest.allSatisfy({ $0.schemaVersion == SelectedFrameMapping.currentSchemaVersion && $0.hasValidPhotoRetainedRankLineage }) else {
            throw PipelineError.invalidInput
        }
        return manifest
    }

    func importedVideoURLs(for videoFiles: [String], paths: ProjectPaths) throws -> [URL] {
        try videoFiles.map { try paths.resolveProjectRelativePath($0) }
    }

    func importInputs(metadata: ProjectMetadata, paths: ProjectPaths, progress: (Double, String) -> Void) throws {
        var tasks: [(label: String, action: () throws -> Void)] = []
        let importedVideos = try importedVideoURLs(for: metadata.input.videoFiles, paths: paths)
        for (file, dest) in zip(metadata.input.videoFiles, importedVideos) {
            let source = try paths.resolveProjectRelativePath(file)
            tasks.append((dest.lastPathComponent, {
                if try self.importedVideoNeedsCopy(dest) { try self.copyFileAtomically(from: source, to: dest) }
            }))
        }
        if metadata.input.photosFolder != nil {
            try PhotoInputReceiptValidator.validateFiles(metadata: metadata, paths: paths)
        }
        guard !tasks.isEmpty else { return }
        for (index, task) in tasks.enumerated() {
            try Task.checkCancellation()
            let message = "Copying input \(index + 1)/\(tasks.count): \(task.label)"
            progress(Double(index) / Double(tasks.count), message)
            try task.action()
            progress(Double(index + 1) / Double(tasks.count), message)
        }
    }

    func importedVideoNeedsCopy(_ destination: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: destination.path) else { return true }
        let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        return size <= 0
    }

    func copyFileAtomically(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: source, to: temp)
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temp, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: temp, to: destination)
        }
    }

    func rawFramesDirectory(index: Int, paths: ProjectPaths) -> URL {
        paths.framesRawURL.appendingPathComponent(String(format: "video_%03d", index), isDirectory: true)
    }

    func loadImages(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try ProjectPaths.artifactEntries(in: directory)
            .filter { !$0.hasDirectoryPath && supportedImageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func loadPhotos(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try PhotoInputPreflight.discoveredPhotos(in: directory)
    }

    func applyFrameBudget(
        to groups: [SelectedFrameGroup],
        targetCount: Int,
        photoSelection: PhotoSelection = .automatic
    ) throws -> [SelectedFrameGroup] {
        let targets = try resolveGroupTargetCounts(
            capacities: groups.map { $0.frames.count },
            isVideo: groups.map(\.isVideo),
            targetCount: targetCount,
            photoSelection: photoSelection
        )
        return try zip(groups, targets).compactMap { group, count in
            guard count > 0 else { return nil }
            let frames: [URL]
            switch group.budgetProjection {
            case .evenlySpaced: frames = evenlySpacedFrames(group.frames, targetCount: count)
            case .rankedPrefix: frames = Array(group.frames.prefix(count))
            case .preserve:
                guard count == group.frames.count else {
                    throw PipelineError.photoSelectionExceedsBudget(selected: group.frames.count, maximum: count)
                }
                frames = group.frames
            }
            return SelectedFrameGroup(
                id: group.id, frames: frames, isVideo: group.isVideo, budgetProjection: group.budgetProjection,
                videoSource: group.videoSource, videoOriginsByFileName: group.videoOriginsByFileName,
                sourceBindingsByFileName: group.sourceBindingsByFileName
            )
        }
    }

    func resolveGlobalFrameTargets(
        videos: [VideoFrameAllocationInput],
        validPhotoCount: Int,
        targetCount: Int,
        photoSelection: PhotoSelection
    ) throws -> GlobalFrameTargets {
        guard validPhotoCount >= 0 else { throw PipelineError.invalidInput }
        var capacities = try allocateRequiredVideoFrameTargets(videos, totalTargetCount: targetCount)
        var videoFlags = [Bool](repeating: true, count: videos.count)
        if validPhotoCount > 0 {
            capacities.append(validPhotoCount)
            videoFlags.append(false)
        }
        let targets = try resolveGroupTargetCounts(
            capacities: capacities, isVideo: videoFlags, targetCount: targetCount, photoSelection: photoSelection
        )
        return GlobalFrameTargets(
            videoTargets: Array(targets.prefix(videos.count)),
            photoTarget: validPhotoCount > 0 ? targets.last ?? 0 : 0
        )
    }

    private func resolveGroupTargetCounts(
        capacities: [Int],
        isVideo: [Bool],
        targetCount: Int,
        photoSelection: PhotoSelection
    ) throws -> [Int] {
        guard capacities.count == isVideo.count, capacities.allSatisfy({ $0 >= 0 }) else { throw PipelineError.invalidInput }
        guard photoSelection == .useAllValidPhotos else {
            return try resolveNormalGroupTargetCounts(capacities: capacities, isVideo: isVideo, targetCount: targetCount)
        }
        let videoIndices = capacities.indices.filter { isVideo[$0] }
        let photoCount = capacities.indices.filter { !isVideo[$0] }.reduce(0) { $0 + capacities[$1] }
        let availableVideoCount = videoIndices.reduce(0) { $0 + capacities[$1] }
        let reservedVideo = min(availableVideoCount, RunPlanResolver.minimumReservedVideoFrameCount(
            keyframeBudget: targetCount, videoCount: videoIndices.count
        ))
        let maxPhotos = max(0, targetCount - reservedVideo)
        guard photoCount <= maxPhotos else {
            throw PipelineError.photoSelectionExceedsBudget(selected: photoCount, maximum: maxPhotos)
        }
        let videoTargets = try resolveNormalGroupTargetCounts(
            capacities: videoIndices.map { capacities[$0] },
            isVideo: [Bool](repeating: true, count: videoIndices.count),
            targetCount: max(0, targetCount - photoCount)
        )
        var result = capacities.indices.map { isVideo[$0] ? 0 : capacities[$0] }
        for (offset, index) in videoIndices.enumerated() { result[index] = videoTargets[offset] }
        return result
    }

    private func resolveNormalGroupTargetCounts(capacities: [Int], isVideo: [Bool], targetCount: Int) throws -> [Int] {
        guard targetCount > 0 else { return [Int](repeating: 0, count: capacities.count) }
        guard capacities.reduce(0, +) > targetCount else { return capacities }
        var targets = capacities.indices.map { isVideo[$0] ? min(2, capacities[$0]) : 0 }
        let requiredVideo = targets.reduce(0, +)
        guard requiredVideo <= targetCount else {
            throw PipelineError.videoFrameBudgetTooSmall(required: requiredVideo, available: targetCount)
        }
        let residual = zip(capacities, targets).map(-)
        let extras = allocateProportionally(weights: residual.map(Double.init), capacities: residual, totalCount: targetCount - requiredVideo)
        for i in targets.indices { targets[i] += extras[i] }
        return targets
    }

    func evenlySpacedFrames(_ frames: [URL], targetCount: Int) -> [URL] {
        guard targetCount > 0, !frames.isEmpty else { return [] }
        guard frames.count > targetCount else { return frames }
        guard targetCount > 1 else { return [frames[frames.count / 2]] }
        let step = Double(frames.count - 1) / Double(targetCount - 1)
        return (0..<targetCount).map { frames[Int((Double($0) * step).rounded())] }
    }

    func allocateVideoFrameTargets(_ inputs: [VideoFrameAllocationInput], totalTargetCount: Int) throws -> [Int] {
        guard totalTargetCount > 0 else { return [Int](repeating: 0, count: inputs.count) }
        for (index, input) in inputs.enumerated() {
            guard input.availableCandidateCount >= 0,
                  input.availableCandidateCount == 0 || (input.durationSeconds.isFinite && input.durationSeconds > 0) else {
                throw VideoFrameAllocationError.invalidInput(index: index)
            }
        }
        let capacities = inputs.map(\.availableCandidateCount)
        let effectiveBudget = min(totalTargetCount, capacities.reduce(0, +))
        var allocations = capacities.map { min(2, $0) }
        let required = allocations.reduce(0, +)
        guard effectiveBudget >= required else {
            throw VideoFrameAllocationError.insufficientBudgetForClipCoverage(required: required, available: effectiveBudget)
        }
        let residual = zip(capacities, allocations).map(-)
        let extras = allocateProportionally(weights: inputs.map(\.durationSeconds), capacities: residual, totalCount: effectiveBudget - required)
        for i in allocations.indices { allocations[i] += extras[i] }
        return allocations
    }

    func allocateRequiredVideoFrameTargets(_ inputs: [VideoFrameAllocationInput], totalTargetCount: Int) throws -> [Int] {
        do {
            return try allocateVideoFrameTargets(inputs, totalTargetCount: totalTargetCount)
        } catch let error as VideoFrameAllocationError {
            switch error {
            case .invalidInput: throw PipelineError.invalidInput
            case let .insufficientBudgetForClipCoverage(required, available):
                throw PipelineError.videoFrameBudgetTooSmall(required: required, available: available)
            }
        }
    }

    private func allocateProportionally(weights: [Double], capacities: [Int], totalCount: Int) -> [Int] {
        precondition(weights.count == capacities.count)
        var remaining = min(max(0, totalCount), capacities.reduce(0, +))
        var allocations = [Int](repeating: 0, count: capacities.count)
        var active = capacities.indices.filter { capacities[$0] > 0 && weights[$0].isFinite && weights[$0] > 0 }

        while remaining > 0, !active.isEmpty {
            let totalWeight = active.reduce(0.0) { $0 + weights[$1] }
            let ideals = Dictionary(uniqueKeysWithValues: active.map { ($0, Double(remaining) * weights[$0] / totalWeight) })
            let saturated = active.filter { Double(capacities[$0] - allocations[$0]) <= (ideals[$0] ?? 0) }
            if !saturated.isEmpty {
                for idx in saturated.sorted() {
                    let avail = capacities[idx] - allocations[idx]
                    allocations[idx] += avail
                    remaining -= avail
                }
                let saturatedSet = Set(saturated)
                active.removeAll { saturatedSet.contains($0) }
                continue
            }
            var remainders: [(index: Int, fraction: Double)] = []
            for idx in active {
                let ideal = ideals[idx] ?? 0
                let whole = min(capacities[idx] - allocations[idx], Int(floor(ideal)))
                allocations[idx] += whole
                remaining -= whole
                remainders.append((idx, ideal - floor(ideal)))
            }
            remainders.sort { $0.fraction == $1.fraction ? $0.index < $1.index : $0.fraction > $1.fraction }
            for rem in remainders where remaining > 0 && allocations[rem.index] < capacities[rem.index] {
                allocations[rem.index] += 1
                remaining -= 1
            }
        }
        return allocations
    }

    struct FrameExtractionProfile {
        let targetCount: Int
        let maxDimension: CGFloat
        let targetFPS: Int
        let minDistanceRatio: Double
        let outputFormat: FrameOutputFormat
    }

    func frameExtractionProfile(for plan: ResolvedRunPlan, detail: DetailProfile) -> FrameExtractionProfile {
        let minDistanceRatio: Double = switch plan.capturePath {
        case .orbit: 0.12
        case .automatic, .walkthrough: 0.20
        case .largeArea: 0.30
        }
        return FrameExtractionProfile(
            targetCount: plan.keyframeBudget, maxDimension: CGFloat(plan.maximumImageDimension),
            targetFPS: plan.analysisFrameRate, minDistanceRatio: minDistanceRatio,
            outputFormat: detail == .highDetail ? .png : .jpeg
        )
    }

    func cameraModel(detailProfile: DetailProfile, capturePath: CapturePath, lensProjection: LensProjection = .automatic) -> String {
        ResolvedCameraModelPolicy.model(detailProfile: detailProfile, capturePath: capturePath, lensProjection: lensProjection)
    }

    func shouldUseSequential(
        selectedFrames: [URL],
        input: InputSpec,
        forceExhaustive: Bool,
        pairingPolicy: ResolvedPairingPolicy? = nil
    ) -> Bool {
        if forceExhaustive { return false }
        if let pairingPolicy {
            return pairingPolicy != .unorderedRetrieval && selectedFrames.count >= 30
        }
        return input.hasVideos && !input.hasPhotos && input.videoFiles.count == 1 && selectedFrames.count >= 30
    }
}
