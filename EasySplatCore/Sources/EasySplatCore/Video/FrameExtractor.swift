import Foundation
import AVFoundation
import CoreGraphics
import CoreImage
import Darwin
import ImageIO
import Metal
import UniformTypeIdentifiers

public enum FrameOutputFormat: String, Sendable {
    case jpeg
    case png

    public var fileExtension: String {
        switch self {
        case .jpeg: return "jpg"
        case .png: return "png"
        }
    }

    public var utType: UTType {
        switch self {
        case .jpeg: return .jpeg
        case .png: return .png
        }
    }
}

public struct FrameExtractionOptions: Sendable {
    public var targetCount: Int
    public var maxDimension: CGFloat
    public var targetFPS: Int
    public var minDistanceRatio: Double
    public var outputFormat: FrameOutputFormat
    public var trim: VideoTrimRange?

    public init(
        targetCount: Int,
        maxDimension: CGFloat,
        targetFPS: Int = 3,
        minDistanceRatio: Double = 0.20,
        outputFormat: FrameOutputFormat = .jpeg,
        trim: VideoTrimRange? = nil
    ) {
        self.targetCount = targetCount
        self.maxDimension = maxDimension
        self.targetFPS = targetFPS
        self.minDistanceRatio = minDistanceRatio
        self.outputFormat = outputFormat
        self.trim = trim
    }
}

struct VideoTrackDescriptor: Equatable, Sendable {
    enum TrackRange: Equatable, Sendable {
        case fullTrack
        case playable(CMTimeRange)
        case legacyIncludingEmptyEdits(playableRange: CMTimeRange?)

        var activeRange: CMTimeRange? {
            if case .playable(let range) = self { return range }
            return nil
        }
    }

    let index: Int
    let trackID: Int32
    let width: Int
    let height: Int
    let nominalFrameRate: Double
    let durationSeconds: Double
    private let trackStartSeconds: Double
    var trackRange: TrackRange = .fullTrack
    var startSeconds: Double { trackRange.activeRange?.start.seconds ?? trackStartSeconds }
    let estimatedDataRate: Double
    let isEnabled: Bool
    let isDecodable: Bool
    let isAuxiliary: Bool
    let isHDR: Bool

    init(
        index: Int,
        trackID: Int32,
        width: Int,
        height: Int,
        nominalFrameRate: Double,
        durationSeconds: Double,
        estimatedDataRate: Double,
        isEnabled: Bool,
        isDecodable: Bool = true,
        isAuxiliary: Bool = false,
        isHDR: Bool = false,
        startSeconds: Double = 0
    ) {
        self.index = index
        self.trackID = trackID
        self.width = width
        self.height = height
        self.nominalFrameRate = nominalFrameRate
        self.durationSeconds = durationSeconds
        self.trackStartSeconds = startSeconds
        self.estimatedDataRate = estimatedDataRate
        self.isEnabled = isEnabled
        self.isDecodable = isDecodable
        self.isAuxiliary = isAuxiliary
        self.isHDR = isHDR
    }
}

struct PrimaryVideoTrackSelection {
    let track: AVAssetTrack
    let descriptor: VideoTrackDescriptor
}

struct FrameAnalysisDimensions: Equatable, Sendable {
    let width: Int
    let height: Int
}

struct FrameAnalysisScheduler: Sendable {
    private let interval: Double
    private let tolerance: Double
    private var nextAnalysisTime: Double?

    init(analysisRate: Double, sourceFPS: Double) {
        let safeAnalysisRate = analysisRate.isFinite && analysisRate > 0 ? max(analysisRate, 1) : 1
        let safeSourceRate = sourceFPS.isFinite && sourceFPS > 0 ? sourceFPS : 1
        interval = 1 / safeAnalysisRate
        tolerance = 0.5 / max(safeSourceRate, safeAnalysisRate)
    }

    mutating func shouldAnalyze(_ timestamp: Double) -> Bool {
        guard timestamp.isFinite, timestamp >= 0 else { return false }
        guard let scheduledTime = nextAnalysisTime else {
            nextAnalysisTime = nextSchedule(after: timestamp)
            return true
        }
        let rawThreshold = timestamp + tolerance
        let threshold = rawThreshold.isFinite ? rawThreshold : timestamp
        guard threshold >= scheduledTime else { return false }

        let skipped = floor((threshold - scheduledTime) / interval) + 1
        let advanced = scheduledTime + skipped * interval
        nextAnalysisTime = (advanced.isFinite && advanced > threshold)
            ? advanced
            : nextSchedule(after: threshold)
        return true
    }

    private func nextSchedule(after timestamp: Double) -> Double {
        let advanced = timestamp + interval
        return (advanced.isFinite && advanced > timestamp) ? advanced : timestamp.nextUp
    }
}

struct FrameExtractionAnalysis: Sendable {
    let videoURL: URL
    let primaryTrack: VideoTrackDescriptor
    let durationSeconds: Double
    let preferredTransform: CGAffineTransform
    let candidates: [TimedFrameCandidate]
    let decodedFrameCount: Int
    let hadRepairedTimestamps: Bool
    var trim: VideoInputTrim? = nil

    var availableCandidateCount: Int { candidates.count }
    var keptDurationSeconds: Double { trim?.keptSeconds ?? durationSeconds }
}

enum FrameSecondPassStrategy: Equatable, Sendable {
    case sparse
    case sequential
}

struct NormalizedFrameTimestamp: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case presentation(CMTime)
        case repaired
    }

    let seconds: Double
    let source: Source

    var presentationTime: CMTime? {
        if case .presentation(let time) = source { return time }
        return nil
    }

    var wasRepaired: Bool {
        if case .repaired = source { return true }
        return false
    }
}

struct FrameExtractionSource: @unchecked Sendable {
    let videoURL: URL
    let asset: AVURLAsset
    let track: AVAssetTrack
    var primaryTrack: VideoTrackDescriptor
    let preferredTransform: CGAffineTransform
    var trim: VideoInputTrim? = nil

    var durationSeconds: Double { primaryTrack.trackRange.activeRange?.duration.seconds ?? primaryTrack.durationSeconds }
    var keptDurationSeconds: Double { trim?.keptSeconds ?? durationSeconds }
}

struct ExtractedFrameOutput: Equatable, Sendable {
    let url: URL
    let origin: VideoFrameOrigin
}

public final class FrameExtractor {
    private static let maximumConcurrentFrameJobs = 4

    public enum ExtractionError: Error {
        case invalidVideo
        case invalidTrim
        case extractionFailed
    }

    private enum SparseDecodeError: Error {
        case readerSetup
        case readerFailed
        case frameMissing
    }

    private struct SparseDecodedFrame: @unchecked Sendable {
        let selectedIndex: Int
        let image: CGImage
    }

    // AVAssetReader isnt Sendable
    private final class SparseReaderJob: @unchecked Sendable {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let targetTime: CMTime
        let context: CIContext
        let preferredTransform: CGAffineTransform

        init(
            reader: AVAssetReader,
            output: AVAssetReaderTrackOutput,
            targetTime: CMTime,
            context: CIContext,
            preferredTransform: CGAffineTransform
        ) {
            self.reader = reader
            self.output = output
            self.targetTime = targetTime
            self.context = context
            self.preferredTransform = preferredTransform
        }

        func decode() throws -> CGImage {
            try Task.checkCancellation()
            guard reader.startReading() else { throw SparseDecodeError.readerFailed }
            defer {
                if reader.status == .reading { reader.cancelReading() }
            }

            var exactSample: CMSampleBuffer?
            while reader.status == .reading {
                if Task.isCancelled {
                    reader.cancelReading()
                    throw CancellationError()
                }
                let shouldStop = autoreleasepool { () -> Bool in
                    guard let sample = output.copyNextSampleBuffer() else { return true }
                    guard CMSampleBufferGetNumSamples(sample) > 0,
                          CMSampleBufferGetImageBuffer(sample) != nil else { return false }
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    let seconds = CMTimeGetSeconds(time)
                    guard time.isValid, time.isNumeric, time.epoch == 0,
                          seconds.isFinite, seconds >= 0,
                          CMTimeCompare(time, targetTime) == 0 else { return false }
                    exactSample = sample
                    return true
                }
                if shouldStop { break }
            }
            try Task.checkCancellation()
            guard (exactSample != nil && reader.status != .failed) || reader.status == .completed else {
                throw SparseDecodeError.readerFailed
            }
            guard let exactSample,
                  let imageBuffer = CMSampleBufferGetImageBuffer(exactSample),
                  let image = FrameExtractor.makeCGImage(
                    from: imageBuffer,
                    context: context,
                    maxDimension: 0,
                    transform: preferredTransform
                  ) else {
                throw SparseDecodeError.frameMissing
            }
            return image
        }
    }

    public init() {}

    public func extractFrames(
        from videoURL: URL,
        to outputDir: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [URL] {
        let analysis = try await analyze(videoURL, options: options) { fraction, message in
            progress(fraction * 0.45, message)
        }
        return try await extractFrameOutputs(
            from: analysis,
            targetCount: options.targetCount,
            to: outputDir,
            options: options,
            progress: { fraction, message in progress(0.45 + fraction * 0.55, message) }
        ).map(\.url)
    }

    func analyze(
        _ videoURL: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> FrameExtractionAnalysis {
        var source = try await inspect(videoURL)
        if let request = options.trim {
            let trackTimeRange = try await source.track.load(.timeRange)
            do {
                source.trim = try VideoInputTrim.snapping(
                    request,
                    asset: source.asset,
                    track: source.track,
                    trackTimeRange: source.primaryTrack.trackRange.activeRange ?? trackTimeRange,
                    nominalFrameRate: source.primaryTrack.nominalFrameRate
                )
            } catch {
                throw ExtractionError.invalidTrim
            }
        }
        return try await analyze(source, options: options, progress: progress)
    }

    func inspect(_ videoURL: URL, receipt: VideoInputReceipt) async throws -> FrameExtractionSource {
        var source = try await inspect(videoURL, trim: receipt.trim)
        // Older imports counted empty edits. Replay their original frame indices and duration.
        if receipt.durationSeconds == source.primaryTrack.durationSeconds {
            source.primaryTrack.trackRange = .legacyIncludingEmptyEdits(
                playableRange: source.primaryTrack.trackRange.activeRange
            )
        }
        return source
    }

    func inspect(_ videoURL: URL, trim: VideoInputTrim?) async throws -> FrameExtractionSource {
        var source = try await inspect(videoURL)
        guard let trim else { return source }
        let trackTimeRange = try await source.track.load(.timeRange)
        guard trim.isValid(sourceDurationSeconds: source.primaryTrack.durationSeconds),
              trim.fits(trackTimeRange) else {
            throw ExtractionError.invalidVideo
        }
        source.trim = trim
        return source
    }

    func inspect(_ videoURL: URL) async throws -> FrameExtractionSource {
        let asset = AVURLAsset(url: videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let primary = try await Self.loadPrimaryTrack(from: tracks)
        guard primary.descriptor.durationSeconds.isFinite,
              primary.descriptor.durationSeconds > 0 else {
            throw ExtractionError.invalidVideo
        }
        let preferredTransform = try await primary.track.load(.preferredTransform)
        return FrameExtractionSource(
            videoURL: videoURL,
            asset: asset,
            track: primary.track,
            primaryTrack: primary.descriptor,
            preferredTransform: preferredTransform
        )
    }

    package static func captureVideoDetails(
        for url: URL
    ) async throws -> (timeline: VideoTrimRange, pixelSize: CGSize, frameRate: Double) {
        let source = try await FrameExtractor().inspect(url)
        let timeRange = try await source.track.load(.timeRange)
        guard timeRange.start.isNumeric else { throw ExtractionError.invalidVideo }
        let media = source.primaryTrack.trackRange.activeRange ?? timeRange
        let start = max(0, media.start.seconds)
        let end = media.end.seconds
        guard start.isFinite, end.isFinite, end > start else { throw ExtractionError.invalidVideo }
        let bounds = CGRect(x: 0, y: 0, width: source.primaryTrack.width, height: source.primaryTrack.height)
            .applying(source.preferredTransform)
        return (
            VideoTrimRange(startSeconds: start, endSeconds: end),
            CGSize(width: bounds.width.rounded(), height: bounds.height.rounded()),
            source.primaryTrack.nominalFrameRate
        )
    }

    func analyze(
        _ source: FrameExtractionSource,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> FrameExtractionAnalysis {
        try Task.checkCancellation()
        let sourceFPS = source.primaryTrack.nominalFrameRate
        let dimensions = Self.analysisDimensions(
            width: source.primaryTrack.width,
            height: source.primaryTrack.height
        )
        let analysisRate = Self.analysisFrameRate(
            options: options,
            duration: source.keptDurationSeconds,
            videoFPS: sourceFPS
        )
        progress(0, "Analyzing video")

        let (reader, output) = try Self.makeReader(
            asset: source.asset,
            track: source.track,
            dimensions: dimensions,
            isHDR: source.primaryTrack.isHDR,
            metalCompatible: source.primaryTrack.isHDR
        )
        if let range = source.trim?.timeRange ?? source.primaryTrack.trackRange.activeRange { reader.timeRange = range }
        try Task.checkCancellation()
        guard reader.startReading() else { throw ExtractionError.extractionFailed }
        defer {
            if reader.status == .reading { reader.cancelReading() }
        }

        let context = source.primaryTrack.isHDR ? Self.makeCIContext() : nil
        var scheduler = FrameAnalysisScheduler(analysisRate: analysisRate, sourceFPS: sourceFPS)
        var candidates: [TimedFrameCandidate] = []
        var previousLuma: [UInt8]?
        var previousTimestamp: Double?
        var firstTimestamp: Double?
        var frameIndex = 0
        var lastProgressTime = -Double.infinity
        var lastSample: (buffer: CMSampleBuffer, index: Int, timestamp: NormalizedFrameTimestamp)?
        var hadRepairedTimestamps = false

        func appendCandidate(
            from sampleBuffer: CMSampleBuffer,
            index: Int,
            timestamp: NormalizedFrameTimestamp
        ) {
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let luma: [UInt8]
            let score: FrameScore
            if let context {
                guard let image = Self.makeCGImage(
                    from: imageBuffer, context: context, maxDimension: 0, transform: source.preferredTransform
                ) else { return }
                luma = FrameScoring.lumaPixels(cgImage: image, width: 64, height: 64)
                score = FrameScoring.scoreLumaPixels(luma, width: 64, height: 64)
            } else if let sampled = Self.sampledLumaPixels(from: imageBuffer) {
                luma = sampled
                score = FrameScoring.scoreLumaPixels(sampled, width: 64, height: 64)
            } else {
                return
            }
            candidates.append(TimedFrameCandidate(
                frameIndex: index,
                timestampSeconds: timestamp.seconds,
                candidate: SmartFrameCandidate(
                    index: index,
                    sharpness: max(score.blurScore, score.laplacianScore),
                    brightness: score.brightness,
                    clippedFraction: score.clippedFraction,
                    motionScore: Self.lumaMotionScore(luma, previous: previousLuma),
                    dHash: score.dHash
                ),
                presentationTime: timestamp.presentationTime
            ))
            previousLuma = luma
        }

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            let shouldStop = autoreleasepool { () -> Bool in
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return true }
                guard CMSampleBufferGetNumSamples(sampleBuffer) > 0,
                      CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return false }
                if let trim = source.trim, !Self.isInside(trim, sampleBuffer) { return false }
                let timestamp = Self.normalizedPresentationTime(
                    CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                    frameIndex: frameIndex,
                    sourceFPS: sourceFPS,
                    previous: previousTimestamp,
                    origin: source.trim?.startSeconds ?? source.primaryTrack.startSeconds
                )
                previousTimestamp = timestamp.seconds
                hadRepairedTimestamps = hadRepairedTimestamps || timestamp.wasRepaired
                if firstTimestamp == nil { firstTimestamp = timestamp.seconds }
                lastSample = (sampleBuffer, frameIndex, timestamp)
                if scheduler.shouldAnalyze(timestamp.seconds) {
                    appendCandidate(from: sampleBuffer, index: frameIndex, timestamp: timestamp)
                }
                let elapsed = max(0, timestamp.seconds - (firstTimestamp ?? timestamp.seconds))
                if elapsed - lastProgressTime >= 0.5 {
                    lastProgressTime = elapsed
                    progress(min(max(elapsed / source.keptDurationSeconds, 0), 1), "Analyzing video")
                }
                frameIndex += 1
                return false
            }
            if shouldStop { break }
        }
        guard reader.status == .completed else { throw ExtractionError.extractionFailed }
        if let lastSample, candidates.last?.frameIndex != lastSample.index {
            appendCandidate(from: lastSample.buffer, index: lastSample.index, timestamp: lastSample.timestamp)
        }
        guard !candidates.isEmpty else { throw ExtractionError.extractionFailed }
        progress(1, "Choosing frames")

        return FrameExtractionAnalysis(
            videoURL: source.videoURL,
            primaryTrack: source.primaryTrack,
            durationSeconds: source.durationSeconds,
            preferredTransform: source.preferredTransform,
            candidates: candidates,
            decodedFrameCount: frameIndex,
            hadRepairedTimestamps: hadRepairedTimestamps,
            trim: source.trim
        )
    }

    func extractFrames(
        from analysis: FrameExtractionAnalysis,
        targetCount: Int,
        to outputDir: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [URL] {
        try await extractFrameOutputs(
            from: analysis,
            targetCount: targetCount,
            to: outputDir,
            options: options,
            progress: progress
        ).map(\.url)
    }

    func extractFrameOutputs(
        from analysis: FrameExtractionAnalysis,
        targetCount: Int,
        to outputDir: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [ExtractedFrameOutput] {
        let selected = SmartFrameSelection.selectTimeline(
            analysis.candidates,
            targetCount: max(1, targetCount),
            minimumTimeDistance: options.minDistanceRatio
        )
        guard !selected.isEmpty else { throw ExtractionError.extractionFailed }

        let asset = AVURLAsset(url: analysis.videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let primary = try await Self.loadPrimaryTrack(from: tracks)
        guard primary.descriptor.trackID == analysis.primaryTrack.trackID,
              primary.descriptor.width == analysis.primaryTrack.width,
              primary.descriptor.height == analysis.primaryTrack.height,
              primary.descriptor.isHDR == analysis.primaryTrack.isHDR else {
            throw ExtractionError.invalidVideo
        }
        let sourceDimensions = FrameAnalysisDimensions(
            width: analysis.primaryTrack.width,
            height: analysis.primaryTrack.height
        )
        let outputs = try await extractSelectedFramesThroughStaging(
            selected,
            analysis: analysis,
            asset: asset,
            track: primary.track,
            playableRange: primary.descriptor.trackRange.activeRange,
            sourceDimensions: sourceDimensions,
            to: outputDir,
            options: options,
            progress: progress
        )
        progress(1, "Extracted \(outputs.count) frame(s)")
        return outputs
    }

    func reextractRecordedFrames(
        from videoURL: URL,
        origins: [VideoFrameOrigin],
        to outputDir: URL,
        options: FrameExtractionOptions,
        trim: VideoInputTrim? = nil
    ) async throws -> (source: FrameExtractionSource, outputs: [ExtractedFrameOutput]) {
        guard !origins.isEmpty,
              Set(origins.map(\.decodedFrameIndex)).count == origins.count else {
            throw ExtractionError.invalidVideo
        }
        let source = try await inspect(videoURL, trim: trim)
        let candidates = origins.map { origin in
            TimedFrameCandidate(
                frameIndex: origin.decodedFrameIndex,
                timestampSeconds: origin.timestampSeconds,
                candidate: SmartFrameCandidate(index: origin.decodedFrameIndex, sharpness: 1),
                presentationTime: origin.presentationTime
            )
        }
        let analysis = FrameExtractionAnalysis(
            videoURL: videoURL,
            primaryTrack: source.primaryTrack,
            durationSeconds: source.durationSeconds,
            preferredTransform: source.preferredTransform,
            candidates: candidates,
            decodedFrameCount: (origins.map(\.decodedFrameIndex).max() ?? -1) + 1,
            hadRepairedTimestamps: origins.contains(where: \.timestampWasRepaired),
            trim: trim
        )
        var exactOptions = options
        exactOptions.targetCount = origins.count
        exactOptions.minDistanceRatio = 0
        let outputs = try await extractFrameOutputs(
            from: analysis,
            targetCount: origins.count,
            to: outputDir,
            options: exactOptions,
            progress: { _, _ in }
        )
        guard outputs.map(\.origin) == origins else {
            throw ExtractionError.extractionFailed
        }
        return (source, outputs)
    }

    static func loadPrimaryTrack(from tracks: [AVAssetTrack]) async throws -> PrimaryVideoTrackSelection {
        var descriptors: [VideoTrackDescriptor] = []
        descriptors.reserveCapacity(tracks.count)
        for (index, track) in tracks.enumerated() {
            let naturalSize = try await track.load(.naturalSize)
            let nominalFrameRate = Double(try await track.load(.nominalFrameRate))
            let timeRange = try await track.load(.timeRange)
            let durationSeconds = CMTimeGetSeconds(timeRange.duration)
            let estimatedDataRate = Double(try await track.load(.estimatedDataRate))
            let characteristics = try await track.load(.mediaCharacteristics)
            descriptors.append(VideoTrackDescriptor(
                index: index,
                trackID: track.trackID,
                width: pixelDimension(naturalSize.width),
                height: pixelDimension(naturalSize.height),
                nominalFrameRate: nominalFrameRate.isFinite ? nominalFrameRate : 0,
                durationSeconds: durationSeconds.isFinite ? max(0, durationSeconds) : 0,
                estimatedDataRate: estimatedDataRate.isFinite ? max(0, estimatedDataRate) : 0,
                isEnabled: try await track.load(.isEnabled),
                isDecodable: try await track.load(.isDecodable),
                isAuxiliary: characteristics.contains(.isAuxiliaryContent),
                isHDR: characteristics.contains(.containsHDRVideo),
                startSeconds: timeRange.start.isNumeric ? max(0, timeRange.start.seconds) : 0
            ))
        }
        guard let selectedIndex = primaryTrackIndex(descriptors),
              tracks.indices.contains(selectedIndex),
              var descriptor = descriptors.first(where: { $0.index == selectedIndex }),
              descriptor.width > 0, descriptor.height > 0 else {
            throw ExtractionError.invalidVideo
        }
        let track = tracks[selectedIndex]
        // An empty edit at either end of the track produces a placeholder frame.
        // Keep the raw duration for old receipts and share the playable range across both passes.
        if let segments = try? await track.load(.segments),
           segments.first?.isEmpty == true || segments.last?.isEmpty == true {
            guard let first = segments.first(where: { !$0.isEmpty }),
                  let last = segments.last(where: { !$0.isEmpty }) else { throw ExtractionError.invalidVideo }
            let range = CMTimeRange(start: first.timeMapping.target.start, end: last.timeMapping.target.end)
            guard range.isValid, range.start.isNumeric, range.start.seconds >= 0,
                  range.duration.isNumeric, range.duration.seconds > 0 else {
                throw ExtractionError.invalidVideo
            }
            if range.duration.seconds < descriptor.durationSeconds { descriptor.trackRange = .playable(range) }
        }
        return PrimaryVideoTrackSelection(track: track, descriptor: descriptor)
    }

    private func extractSelectedFramesThroughStaging(
        _ selected: [TimedFrameCandidate],
        analysis: FrameExtractionAnalysis,
        asset: AVAsset,
        track: AVAssetTrack,
        playableRange: CMTimeRange?,
        sourceDimensions: FrameAnalysisDimensions,
        to outputDir: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [ExtractedFrameOutput] {
        let fm = FileManager.default
        let parent = outputDir.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".\(outputDir.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer {
            if fm.fileExists(atPath: staging.path) { try? fm.removeItem(at: staging) }
        }

        // Older receipts counted the empty edit in the duration. Some decoders
        // skipped its placeholder frame. Follow the recorded first sample.
        let mediaRange: CMTimeRange?
        switch analysis.primaryTrack.trackRange {
        case .playable(let range):
            mediaRange = range
        case .fullTrack:
            mediaRange = nil
        case .legacyIncludingEmptyEdits(let legacyPlayable):
            if let candidateRange = legacyPlayable ?? playableRange,
               let first = analysis.candidates.first,
               first.frameIndex == 0,
               let pts = first.presentationTime,
               CMTimeCompare(pts, candidateRange.start) == 0 {
                mediaRange = candidateRange
            } else {
                mediaRange = nil
            }
        }
        let strategy = Self.secondPassStrategy(
            selected: selected,
            decodedFrameCount: analysis.decodedFrameCount,
            hadRepairedTimestamps: analysis.hadRepairedTimestamps
        )
        let stagedOutputs: [ExtractedFrameOutput]
        switch strategy {
        case .sparse:
            do {
                let trackTimeRange = try await track.load(.timeRange)
                stagedOutputs = try await extractSelectedFramesSparsely(
                    selected, asset: asset, track: track, trackTimeRange: analysis.trim?.timeRange ?? mediaRange ?? trackTimeRange,
                    sourceDimensions: sourceDimensions, preferredTransform: analysis.preferredTransform,
                    sourceFPS: analysis.primaryTrack.nominalFrameRate, decodedFrameCount: analysis.decodedFrameCount,
                    durationSeconds: analysis.durationSeconds, isHDR: analysis.primaryTrack.isHDR,
                    to: staging, options: options,
                    progress: { fraction, message in progress(fraction * 0.2, message) }
                )
            } catch is SparseDecodeError {
                // GoPro/DJI VFR clips often drop B-frames on sparse seeks; if one vanishes,
                // nuke staging and redo the pass sequentially rather than guessing decode windows
                try Task.checkCancellation()
                try fm.removeItem(at: staging)
                try fm.createDirectory(at: staging, withIntermediateDirectories: false)
                stagedOutputs = try await extractSelectedFramesSequentially(
                    selected, asset: asset, track: track, trim: analysis.trim, mediaRange: mediaRange,
                    sourceDimensions: sourceDimensions, preferredTransform: analysis.preferredTransform,
                    isHDR: analysis.primaryTrack.isHDR, to: staging, options: options,
                    progress: { fraction, message in progress(0.2 + fraction * 0.8, message) }
                )
            }
        case .sequential:
            stagedOutputs = try await extractSelectedFramesSequentially(
                selected, asset: asset, track: track, trim: analysis.trim, mediaRange: mediaRange,
                sourceDimensions: sourceDimensions, preferredTransform: analysis.preferredTransform,
                isHDR: analysis.primaryTrack.isHDR, to: staging, options: options, progress: progress
            )
        }

        try Task.checkCancellation()
        guard stagedOutputs.count == selected.count else { throw ExtractionError.extractionFailed }
        // The caller prepares an empty destination. Never erase files added
        // while the decoder was running, even when the output path is reused.
        guard Darwin.rename(staging.path, outputDir.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return stagedOutputs.map {
            ExtractedFrameOutput(url: outputDir.appendingPathComponent($0.url.lastPathComponent), origin: $0.origin)
        }
    }

    private func extractSelectedFramesSequentially(
        _ selected: [TimedFrameCandidate],
        asset: AVAsset,
        track: AVAssetTrack,
        trim: VideoInputTrim?,
        mediaRange: CMTimeRange?,
        sourceDimensions: FrameAnalysisDimensions,
        preferredTransform: CGAffineTransform,
        isHDR: Bool,
        to outputDir: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [ExtractedFrameOutput] {
        let outputDimensions = Self.requestedOutputDimensions(source: sourceDimensions, maxDimension: options.maxDimension)
        let (reader, output) = try Self.makeReader(asset: asset, track: track, dimensions: outputDimensions, isHDR: isHDR)
        if let range = trim?.timeRange ?? mediaRange { reader.timeRange = range }
        guard reader.startReading() else { throw ExtractionError.extractionFailed }
        defer {
            if reader.status == .reading { reader.cancelReading() }
        }
        let context = Self.makeCIContext()
        var outputs: [ExtractedFrameOutput] = []
        outputs.reserveCapacity(selected.count)
        var pendingWrites: [(image: CGImage, url: URL)] = []
        pendingWrites.reserveCapacity(Self.maximumConcurrentFrameJobs)
        var selectedIndex = 0
        var frameIndex = 0

        func flushPendingWrites() async throws {
            guard !pendingWrites.isEmpty else { return }
            try Task.checkCancellation()
            try await Self.writeImages(pendingWrites, format: options.outputFormat)
            for write in pendingWrites {
                outputs.append(ExtractedFrameOutput(
                    url: write.url,
                    origin: VideoFrameOrigin(candidate: selected[outputs.count])
                ))
            }
            progress(Double(outputs.count) / Double(selected.count), "Extracting selected frames \(outputs.count)/\(selected.count)")
            pendingWrites.removeAll(keepingCapacity: true)
        }

        while reader.status == .reading, selectedIndex < selected.count {
            try Task.checkCancellation()
            let shouldStop = try autoreleasepool { () -> Bool in
                guard let sampleBuffer = output.copyNextSampleBuffer() else { return true }
                guard CMSampleBufferGetNumSamples(sampleBuffer) > 0,
                      let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return false }
                if let trim, !Self.isInside(trim, sampleBuffer) { return false }
                let target = selected[selectedIndex]
                guard frameIndex <= target.frameIndex else { throw ExtractionError.extractionFailed }
                guard frameIndex == target.frameIndex else {
                    frameIndex += 1
                    return false
                }
                if let expectedTime = target.presentationTime {
                    let actualTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    guard actualTime.isValid, actualTime.isNumeric, actualTime.epoch == 0,
                          CMTimeCompare(actualTime, expectedTime) == 0 else {
                        throw ExtractionError.extractionFailed
                    }
                }
                guard let image = Self.makeCGImage(
                    from: imageBuffer, context: context, maxDimension: 0, transform: preferredTransform
                ) else {
                    throw ExtractionError.extractionFailed
                }
                let fileURL = outputDir.appendingPathComponent(
                    Self.timestampedFilename(index: selectedIndex, seconds: target.timestampSeconds, format: options.outputFormat)
                )
                pendingWrites.append((image, fileURL))
                selectedIndex += 1
                frameIndex += 1
                return false
            }
            if shouldStop { break }
            if pendingWrites.count == Self.maximumConcurrentFrameJobs {
                try await flushPendingWrites()
            }
        }

        try await flushPendingWrites()
        guard outputs.count == selected.count else { throw ExtractionError.extractionFailed }
        return outputs
    }

    private func extractSelectedFramesSparsely(
        _ selected: [TimedFrameCandidate],
        asset: AVAsset,
        track: AVAssetTrack,
        trackTimeRange: CMTimeRange,
        sourceDimensions: FrameAnalysisDimensions,
        preferredTransform: CGAffineTransform,
        sourceFPS: Double,
        decodedFrameCount: Int,
        durationSeconds: Double,
        isHDR: Bool,
        to outputDir: URL,
        options: FrameExtractionOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [ExtractedFrameOutput] {
        let outputDimensions = Self.requestedOutputDimensions(source: sourceDimensions, maxDimension: options.maxDimension)
        let estimatedFPS = durationSeconds > 0 ? Double(decodedFrameCount) / durationSeconds : 0
        let effectiveFPS = sourceFPS.isFinite && sourceFPS > 0 ? sourceFPS : max(estimatedFPS, 1)
        let searchHalfWindow = min(0.25, max(0.05, 1.5 / effectiveFPS))
        let context = Self.makeCIContext()
        var outputs: [ExtractedFrameOutput] = []
        outputs.reserveCapacity(selected.count)

        for batchStart in stride(from: 0, to: selected.count, by: Self.maximumConcurrentFrameJobs) {
            try Task.checkCancellation()
            let batchEnd = min(selected.count, batchStart + Self.maximumConcurrentFrameJobs)
            var jobs: [(index: Int, job: SparseReaderJob)] = []
            jobs.reserveCapacity(batchEnd - batchStart)
            for selectedIndex in batchStart..<batchEnd {
                guard let targetTime = selected[selectedIndex].presentationTime else {
                    throw SparseDecodeError.readerSetup
                }
                jobs.append((
                    selectedIndex,
                    try Self.makeSparseReaderJob(
                        asset: asset, track: track, trackTimeRange: trackTimeRange,
                        targetTime: targetTime, searchHalfWindow: searchHalfWindow,
                        dimensions: outputDimensions,
                        isHDR: isHDR, context: context, preferredTransform: preferredTransform
                    )
                ))
            }

            let decoded = try await withThrowingTaskGroup(of: SparseDecodedFrame.self, returning: [SparseDecodedFrame].self) { group in
                for item in jobs {
                    group.addTask { SparseDecodedFrame(selectedIndex: item.index, image: try item.job.decode()) }
                }
                var results: [SparseDecodedFrame] = []
                results.reserveCapacity(jobs.count)
                for try await result in group { results.append(result) }
                return results.sorted { $0.selectedIndex < $1.selectedIndex }
            }

            let writes = decoded.map { result in
                let target = selected[result.selectedIndex]
                let url = outputDir.appendingPathComponent(
                    Self.timestampedFilename(index: result.selectedIndex, seconds: target.timestampSeconds, format: options.outputFormat)
                )
                return (image: result.image, url: url)
            }
            try await Self.writeImages(writes, format: options.outputFormat)
            for write in writes {
                outputs.append(ExtractedFrameOutput(
                    url: write.url,
                    origin: VideoFrameOrigin(candidate: selected[outputs.count])
                ))
            }
            progress(Double(outputs.count) / Double(selected.count), "Extracting selected frames \(outputs.count)/\(selected.count)")
        }
        return outputs
    }

    private static func makeSparseReaderJob(
        asset: AVAsset,
        track: AVAssetTrack,
        trackTimeRange: CMTimeRange,
        targetTime: CMTime,
        searchHalfWindow: Double,
        dimensions: FrameAnalysisDimensions?,
        isHDR: Bool,
        context: CIContext,
        preferredTransform: CGAffineTransform
    ) throws -> SparseReaderJob {
        let targetSeconds = CMTimeGetSeconds(targetTime)
        let trackStartSeconds = CMTimeGetSeconds(trackTimeRange.start)
        guard targetTime.isValid, targetTime.isNumeric, targetTime.epoch == 0,
              targetSeconds.isFinite, targetSeconds >= 0,
              searchHalfWindow.isFinite, searchHalfWindow > 0 else {
            throw SparseDecodeError.readerSetup
        }
        let lowerBound = trackStartSeconds.isFinite ? trackStartSeconds : 0
        let startSeconds = max(lowerBound, targetSeconds - searchHalfWindow)
        let endSeconds = targetSeconds + searchHalfWindow
        guard endSeconds > startSeconds else { throw SparseDecodeError.readerSetup }

        let (reader, output): (AVAssetReader, AVAssetReaderTrackOutput)
        do {
            (reader, output) = try makeReader(asset: asset, track: track, dimensions: dimensions, isHDR: isHDR)
        } catch {
            throw SparseDecodeError.readerSetup
        }
        let timescale = max(CMTimeScale(600_000), targetTime.timescale)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: timescale),
            duration: CMTime(seconds: endSeconds - startSeconds, preferredTimescale: timescale)
        )
        return SparseReaderJob(
            reader: reader, output: output, targetTime: targetTime,
            context: context, preferredTransform: preferredTransform
        )
    }

    private static func makeReader(
        asset: AVAsset,
        track: AVAssetTrack,
        dimensions: FrameAnalysisDimensions?,
        isHDR: Bool,
        metalCompatible: Bool = true
    ) throws -> (reader: AVAssetReader, output: AVAssetReaderTrackOutput) {
        var outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: isHDR
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ]
        if metalCompatible {
            outputSettings[kCVPixelBufferMetalCompatibilityKey as String] = true
        }
        if let dimensions {
            outputSettings[kCVPixelBufferWidthKey as String] = dimensions.width
            outputSettings[kCVPixelBufferHeightKey as String] = dimensions.height
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ExtractionError.invalidVideo }
        reader.add(output)
        return (reader, output)
    }

    private static func writeImages(_ images: [(image: CGImage, url: URL)], format: FrameOutputFormat) async throws {
        precondition(images.count <= maximumConcurrentFrameJobs)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for item in images {
                group.addTask { try writeImage(cgImage: item.image, to: item.url, format: format) }
            }
            try await group.waitForAll()
        }
    }

    private static func primaryTrackIndex(_ descriptors: [VideoTrackDescriptor]) -> Int? {
        let enabled = descriptors.filter {
            $0.isEnabled && $0.isDecodable && !$0.isAuxiliary && $0.width > 0 && $0.height > 0 && $0.durationSeconds > 0
        }
        guard let longestDuration = enabled.map(\.durationSeconds).max() else { return nil }
        return enabled
            .filter { $0.durationSeconds >= longestDuration * 0.95 }
            .max { lhs, rhs in
                let lhsPixels = pixelArea(width: lhs.width, height: lhs.height)
                let rhsPixels = pixelArea(width: rhs.width, height: rhs.height)
                if lhsPixels != rhsPixels { return lhsPixels < rhsPixels }
                if lhs.estimatedDataRate != rhs.estimatedDataRate { return lhs.estimatedDataRate < rhs.estimatedDataRate }
                if lhs.durationSeconds != rhs.durationSeconds { return lhs.durationSeconds < rhs.durationSeconds }
                return lhs.trackID > rhs.trackID
            }?
            .index
    }

    private static func pixelDimension(_ value: CGFloat) -> Int {
        let rounded = abs(Double(value)).rounded()
        guard rounded.isFinite, rounded > 0, rounded < Double(Int.max) else { return 0 }
        return Int(rounded)
    }

    private static func pixelArea(width: Int, height: Int) -> UInt64 {
        guard width > 0, height > 0 else { return 0 }
        let product = UInt64(width).multipliedReportingOverflow(by: UInt64(height))
        return product.overflow ? .max : product.partialValue
    }

    private static func requestedOutputDimensions(
        source: FrameAnalysisDimensions,
        maxDimension: CGFloat
    ) -> FrameAnalysisDimensions? {
        let requestedLongEdge = Int(maxDimension.rounded(.down))
        guard requestedLongEdge > 1 else { return nil }
        return analysisDimensions(width: source.width, height: source.height, maximumLongEdge: requestedLongEdge)
    }

    private static func analysisDimensions(width: Int, height: Int, maximumLongEdge: Int = 384) -> FrameAnalysisDimensions {
        guard width > 0, height > 0, maximumLongEdge > 1 else {
            return FrameAnalysisDimensions(width: 2, height: 2)
        }
        let scale = min(1, Double(maximumLongEdge) / Double(max(width, height)))
        func evenFloor(_ value: Double) -> Int { max(2, Int(floor(value / 2)) * 2) }
        return FrameAnalysisDimensions(width: evenFloor(Double(width) * scale), height: evenFloor(Double(height) * scale))
    }

    private static func analysisFrameRate(options: FrameExtractionOptions, duration: Double, videoFPS _: Double) -> Double {
        let baseRate = Double(max(1, options.targetFPS))
        guard duration.isFinite, duration > 0 else { return baseRate }
        let requestedRate = max(baseRate, Double(max(1, options.targetCount)) * 3.0 / duration)
        return requestedRate.isFinite ? requestedRate : Double.greatestFiniteMagnitude
    }

    private static func secondPassStrategy(
        selected: [TimedFrameCandidate],
        decodedFrameCount: Int,
        hadRepairedTimestamps: Bool
    ) -> FrameSecondPassStrategy {
        guard !selected.isEmpty,
              decodedFrameCount > 0,
              selected.count <= decodedFrameCount / 20,
              !hadRepairedTimestamps,
              selected.allSatisfy({ $0.presentationTime != nil }) else {
            return .sequential
        }
        return .sparse
    }

    private static func isInside(_ trim: VideoInputTrim, _ sampleBuffer: CMSampleBuffer) -> Bool {
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard time.isValid, time.isNumeric, time.epoch == 0 else { return true }
        return trim.contains(presentationTime: time, seconds: CMTimeGetSeconds(time))
    }

    private static func normalizedPresentationTime(
        _ rawTime: CMTime,
        frameIndex: Int,
        sourceFPS: Double,
        previous: Double?,
        origin: Double = 0
    ) -> NormalizedFrameTimestamp {
        let rawSeconds = CMTimeGetSeconds(rawTime)
        if rawTime.isValid, rawTime.isNumeric, rawTime.epoch == 0, rawTime.timescale > 0,
           rawSeconds.isFinite, rawSeconds >= origin,
           previous.map({ rawSeconds > $0 }) ?? true {
            return NormalizedFrameTimestamp(seconds: rawSeconds, source: .presentation(rawTime))
        }
        let fallbackFPS = sourceFPS.isFinite && sourceFPS > 0 ? sourceFPS : 30
        let fallback = origin + Double(frameIndex) / fallbackFPS
        let candidate = (rawSeconds.isFinite && rawSeconds >= origin) ? rawSeconds : fallback
        let repaired = previous.map { candidate > $0 ? candidate : $0 + 1 / fallbackFPS } ?? candidate
        return NormalizedFrameTimestamp(seconds: repaired, source: .repaired)
    }

    static func timestampedFilename(index: Int, seconds: Double, format: FrameOutputFormat) -> String {
        let safeSeconds = seconds.isFinite ? max(0, seconds) : 0
        let scaled = (safeSeconds * 1_000_000).rounded()
        let microseconds = scaled.isFinite && scaled < Double(Int64.max) ? Int64(scaled) : Int64.max
        return String(format: "frame_%06d_t%012lld.%@", index, microseconds, format.fileExtension)
    }

    static func timestampSeconds(from filename: String) -> Double? {
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        guard let marker = stem.range(of: "_t", options: .backwards) else { return nil }
        let digits = stem[marker.upperBound...]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let microseconds = Int64(digits) else { return nil }
        return Double(microseconds) / 1_000_000
    }

    private static func sampledLumaPixels(from buffer: CVPixelBuffer, width: Int = 64, height: Int = 64) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) > 0,
              let baseAddress = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let sourceWidth = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let sourceHeight = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard sourceWidth > 0, sourceHeight > 0, bytesPerRow >= sourceWidth else { return nil }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
        let usesVideoRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        var pixels = [UInt8](repeating: 0, count: width * height)
        for targetY in 0..<height {
            let sourceY = min(sourceHeight - 1, targetY * sourceHeight / height)
            let row = bytes.advanced(by: sourceY * bytesPerRow)
            for targetX in 0..<width {
                let sourceX = min(sourceWidth - 1, targetX * sourceWidth / width)
                let raw = Int(row[sourceX])
                pixels[targetY * width + targetX] = UInt8(
                    usesVideoRange ? min(255, max(0, (raw - 16) * 255 / 219)) : raw
                )
            }
        }
        return pixels
    }

    private static func lumaMotionScore(_ pixels: [UInt8], previous: [UInt8]?) -> Double {
        guard let previous, previous.count == pixels.count, !pixels.isEmpty else { return 0 }
        let mean = Double(pixels.reduce(0) { $0 + Int($1) }) / Double(pixels.count)
        let prevMean = Double(previous.reduce(0) { $0 + Int($1) }) / Double(previous.count)
        var diff = 0.0
        for (lhs, rhs) in zip(pixels, previous) {
            diff += abs((Double(lhs) - mean) - (Double(rhs) - prevMean))
        }
        return min(1, (diff / Double(pixels.count)) / 32)
    }

    private static func makeCIContext() -> CIContext {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options.merging([.useSoftwareRenderer: false]) { first, _ in first })
    }

    static func coreImageTransform(forTrackPreferredTransform transform: CGAffineTransform) -> CGAffineTransform {
        // CoreImage is Y-up while AVAssetTrack.preferredTransform is Y-down, so flip b and c for portrait clips
        CGAffineTransform(
            a: transform.a,
            b: transform.b == 0 ? 0 : -transform.b,
            c: transform.c == 0 ? 0 : -transform.c,
            d: transform.d,
            tx: 0,
            ty: 0
        )
    }

    private static func makeCGImage(
        from buffer: CVPixelBuffer,
        context: CIContext,
        maxDimension: CGFloat,
        transform: CGAffineTransform
    ) -> CGImage? {
        let ciTransform = coreImageTransform(forTrackPreferredTransform: transform)
        var image = CIImage(cvPixelBuffer: buffer, options: [.toneMapHDRtoSDR: true])
        if !ciTransform.isIdentity { image = image.transformed(by: ciTransform) }
        if image.extent.origin != .zero {
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))
        }
        let largest = max(image.extent.width, image.extent.height)
        if maxDimension > 0, largest > maxDimension {
            let scale = maxDimension / largest
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    private static func writeImage(cgImage: CGImage, to url: URL, format: FrameOutputFormat) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, format.utType.identifier as CFString, 1, nil
        ) else {
            throw ExtractionError.extractionFailed
        }
        let options: CFDictionary = format == .jpeg
            ? [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
            : [:] as CFDictionary
        CGImageDestinationAddImage(destination, cgImage, options)
        if !CGImageDestinationFinalize(destination) {
            throw ExtractionError.extractionFailed
        }
    }
}
