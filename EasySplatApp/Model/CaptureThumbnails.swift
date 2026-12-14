import AVFoundation
import CoreGraphics
import EasySplatCore
import Foundation
import ImageIO

enum CaptureThumbnailSource: Hashable, Sendable {
    case video(URL, timeline: VideoTrimRange? = nil)
    case images([URL])
    case directories([URL])
    case project(URL)
}

struct CaptureThumbnail: @unchecked Sendable, Identifiable {
    let id: Int
    let image: CGImage?
}

enum CaptureThumbnailLoader {
    private static let stillExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "bmp", "gif", "dng"
    ]

    // keep ShouldCache false or ImageIO hoards full RAW buffers in RAM
    nonisolated static func downsampledImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    }

    nonisolated static func isStillImage(_ url: URL) -> Bool {
        stillExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated static func projectFrameURLs(projectURL: URL) -> [URL] {
        let paths = ProjectPaths(root: projectURL)
        for directory in [paths.framesSelectedURL, paths.importedPhotosURL, paths.framesRawURL] {
            let stills = stillImages(in: directory)
            if !stills.isEmpty { return stills }
        }
        return []
    }

    nonisolated static func stillImages(in directory: URL) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )) ?? []
        return contents
            .filter { isStillImage($0) && !$0.hasDirectoryPath }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    nonisolated static func evenlySampled<Element>(_ items: [Element], count: Int) -> [Element] {
        guard count > 0, !items.isEmpty else { return [] }
        guard items.count > count else { return items }
        guard count > 1 else { return [items[items.count / 2]] }
        let step = Double(items.count - 1) / Double(count - 1)
        return (0..<count).map { items[Int((Double($0) * step).rounded())] }
    }

    static func thumbnails(
        for source: CaptureThumbnailSource,
        count: Int,
        maxPixelSize: Int
    ) async -> [CaptureThumbnail] {
        switch source {
        case let .video(url, timeline):
            return await videoThumbnails(url: url, timeline: timeline, count: count, maxPixelSize: maxPixelSize)
        case .images(let urls):
            return await stillThumbnails(urls: urls, count: count, maxPixelSize: maxPixelSize)
        case .directories(let directories):
            let urls = await Task.detached(priority: .utility) {
                directories.lazy.map(stillImages(in:)).first { !$0.isEmpty } ?? []
            }.value
            return await stillThumbnails(urls: urls, count: count, maxPixelSize: maxPixelSize)
        case .project(let projectURL):
            let urls = await Task.detached(priority: .utility) {
                projectFrameURLs(projectURL: projectURL)
            }.value
            return await stillThumbnails(urls: urls, count: count, maxPixelSize: maxPixelSize)
        }
    }

    private static func stillThumbnails(
        urls: [URL],
        count: Int,
        maxPixelSize: Int
    ) async -> [CaptureThumbnail] {
        let sampled = evenlySampled(urls, count: count)
        return await withTaskGroup(of: CaptureThumbnail?.self) { group in
            var next = 0
            func addNext() {
                guard next < sampled.count else { return }
                let index = next
                let url = sampled[index]
                next += 1
                group.addTask(priority: .utility) {
                    guard !Task.isCancelled else { return nil }
                    return CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize)
                        .map { CaptureThumbnail(id: index, image: $0) }
                }
            }
            for _ in 0..<maxConcurrentDecodes { addNext() }
            var thumbnails: [CaptureThumbnail] = []
            for await thumbnail in group {
                if let thumbnail { thumbnails.append(thumbnail) }
                addNext()
            }
            return thumbnails.sorted { $0.id < $1.id }
        }
    }

    private static let maxConcurrentDecodes = 4

    private static func videoThumbnails(
        url: URL,
        timeline: VideoTrimRange?,
        count: Int,
        maxPixelSize: Int
    ) async -> [CaptureThumbnail] {
        guard count > 0 else { return [] }
        let asset = AVURLAsset(url: url)
        let samplingRange: VideoTrimRange
        if let timeline {
            samplingRange = timeline
        } else {
            guard let duration = try? await asset.load(.duration),
                  duration.isNumeric, duration.seconds > 0 else { return [] }
            samplingRange = VideoTrimRange(startSeconds: 0, endSeconds: duration.seconds)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        let times = (0..<count).map { index in
            CMTime(
                seconds: samplingRange.startSeconds + samplingRange.keptSeconds * (Double(index) + 0.5) / Double(count),
                preferredTimescale: 600
            )
        }
        var thumbnails: [CaptureThumbnail] = []
        for (index, time) in times.enumerated() {
            guard !Task.isCancelled else { break }
            // Missing frames still own their time slot under the trim handles.
            let image = try? await generator.image(at: time).image
            thumbnails.append(CaptureThumbnail(id: index, image: image))
        }
        return thumbnails
    }

    static func videoDetails(url: URL) async -> VideoDetails {
        guard let source = try? await FrameExtractor.captureVideoDetails(for: url) else { return VideoDetails() }
        let size = source.pixelSize
        let validSize = size.width > 0 && size.height > 0
            && Int(exactly: size.width) != nil && Int(exactly: size.height) != nil
        return VideoDetails(
            timeline: source.timeline,
            pixelSize: validSize ? size : nil,
            frameRate: source.frameRate > 0 && source.frameRate.isFinite ? source.frameRate : nil
        )
    }

    nonisolated static func imageAspectRatio(at url: URL) -> CGFloat? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options)
                as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? height / width : width / height
    }

    static func imageAspectRatios(_ urls: [URL]) async -> [CGFloat?] {
        await withTaskGroup(of: (Int, CGFloat?).self) { group in
            var ratios = [CGFloat?](repeating: nil, count: urls.count)
            var next = 0
            func schedule() {
                guard next < urls.count, !Task.isCancelled else { return }
                let index = next
                next += 1
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return (index, nil) }
                    return (index, CaptureThumbnailCache.shared.aspectRatio(at: urls[index]))
                }
            }
            for _ in 0..<CaptureWallStore.decodeConcurrency { schedule() }
            for await (index, ratio) in group {
                ratios[index] = ratio
                schedule()
            }
            return ratios
        }
    }

    static func thumbnail(at url: URL, maxPixelSize: Int) async -> CGImage? {
        if let cached = CaptureThumbnailCache.shared.cachedImage(at: url, maxPixelSize: maxPixelSize) {
            return cached
        }
        await decodeGate.acquire()
        defer { Task { await decodeGate.release() } }
        guard !Task.isCancelled else { return nil }
        return await Task.detached(priority: .utility) {
            CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize)
        }.value
    }

    private static let decodeGate = DecodeGate(limit: maxConcurrentDecodes)

    nonisolated static func resolutionText(_ size: CGSize) -> String {
        "\(Int(size.width))×\(Int(size.height))"
    }

    nonisolated static func frameRateText(_ rate: Double) -> String {
        let whole = rate.rounded()
        if abs(rate - whole) < 0.02, let frames = Int(exactly: whole) { return String(frames) }
        return String(format: "%.2f", rate)
    }

    nonisolated static func durationText(seconds: TimeInterval) -> String {
        guard let total = Int(exactly: seconds.rounded()), total >= 0 else { return "Unavailable" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let remainder = total % 60
        return hours > 0
            ? "\(hours):" + String(format: "%02d:%02d", minutes, remainder)
            : String(format: "%d:%02d", minutes, remainder)
    }
}

@MainActor
final class VideoFrameScrubber: ObservableObject {
    @Published private(set) var image: CGImage?

    private final class Generator: @unchecked Sendable {
        let generator: AVAssetImageGenerator
        init(_ generator: AVAssetImageGenerator) { self.generator = generator }
    }

    private let generator: Generator
    private var task: Task<Void, Never>?
    private var requestedTime: Double?

    init(url: URL, maxPixelSize: Int, frameRate: Double?) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let tolerance = CMTime(seconds: 2 / max(frameRate ?? 30, 1), preferredTimescale: 6_000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        self.generator = Generator(generator)
    }

    func request(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0, requestedTime != seconds else { return }
        if requestedTime == nil { image = nil }
        requestedTime = seconds
        task?.cancel()
        generator.generator.cancelAllCGImageGeneration()
        let generator = generator
        task = Task { [weak self] in
            let time = CMTime(seconds: seconds, preferredTimescale: 6_000)
            guard let image = await Self.image(generator, at: time),
                  !Task.isCancelled else { return }
            self?.image = image
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        requestedTime = nil
        generator.generator.cancelAllCGImageGeneration()
    }

    private nonisolated static func image(_ generator: Generator, at time: CMTime) async -> CGImage? {
        try? await generator.generator.image(at: time).image
    }
}

struct VideoDetails: Equatable, Sendable {
    var timeline: VideoTrimRange?
    var pixelSize: CGSize?
    var frameRate: Double?

    var duration: TimeInterval? { timeline?.keptSeconds }
    var startTime: TimeInterval { timeline?.startSeconds ?? 0 }

    var aspectRatio: CGFloat? {
        pixelSize.map { $0.width / $0.height }
    }
}

actor DecodeGate {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            running = max(0, running - 1)
        } else {
            waiting.removeFirst().resume()
        }
    }
}

final class CaptureThumbnailCache: @unchecked Sendable {
    static let shared = CaptureThumbnailCache()

    private let cache = NSCache<NSString, CGImage>()
    private let aspectRatios = NSCache<NSString, NSNumber>()
    private let lock = NSLock()
    private var generations: [String: Int] = [:]

    private init() {
        cache.totalCostLimit = 96 * 1024 * 1024
        aspectRatios.countLimit = 20_000
    }

    func aspectRatio(at url: URL) -> CGFloat? {
        let key = self.key(url, size: 0) as NSString
        if let cached = aspectRatios.object(forKey: key) { return CGFloat(cached.doubleValue) }
        guard let ratio = CaptureThumbnailLoader.imageAspectRatio(at: url) else { return nil }
        aspectRatios.setObject(NSNumber(value: Double(ratio)), forKey: key)
        return ratio
    }

    func cachedImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        cache.object(forKey: key(url, size: maxPixelSize) as NSString)
    }

    private func key(_ url: URL, size: Int) -> String {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let generation = lock.withLock {
            generations.reduce(0) { $0 + (path.hasPrefix($1.key) ? $1.value : 0) }
        }
        let stamp = SplatFileStamp(fileAt: url)
        return "\(path)|\(size)|\(stamp?.hashValue ?? 0)|\(generation)"
    }

    func invalidate(under folder: URL) {
        let prefix = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        lock.withLock { generations[prefix, default: 0] += 1 }
    }

    func image(at url: URL, maxPixelSize: Int) -> CGImage? {
        let key = self.key(url, size: maxPixelSize) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = CaptureThumbnailLoader.downsampledImage(
            at: url,
            maxPixelSize: maxPixelSize
        ) else {
            return nil
        }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}
