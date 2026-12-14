import AVFoundation
import CoreGraphics
import EasySplatCore
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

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
        let index = CGImageSourceGetPrimaryImageIndex(source)
        // a raw file's embedded preview is enough for a tile and skips a full develop
        if maxPixelSize <= embeddedPreviewMaxPixelSize, isRawImage(url) {
            let previewOptions = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ] as CFDictionary
            if let preview = CGImageSourceCreateThumbnailAtIndex(source, index, previewOptions),
               max(preview.width, preview.height) >= Int(Double(maxPixelSize) * 0.9) {
                return preview
            }
        }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, index, thumbnailOptions)
    }

    private static let embeddedPreviewMaxPixelSize = 1024

    private nonisolated static func isRawImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .rawImage) == true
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

    // one stat per call; the folder is listed and sorted again only when it changed
    nonisolated static func stillImages(in directory: URL) -> [URL] {
        let path = directory.path
        var status = stat()
        guard stat(path, &status) == 0 else { return [] }
        let stamp = ListingStamp(
            device: Int64(status.st_dev),
            inode: UInt64(status.st_ino),
            seconds: Int(status.st_mtimespec.tv_sec),
            nanoseconds: Int(status.st_mtimespec.tv_nsec)
        )
        if let urls = listings.withLock({ $0.urls(at: path, stamp: stamp) }) { return urls }
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )) ?? []
        let urls = contents
            .filter { isStillImage($0) && !$0.hasDirectoryPath }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        listings.withLock { $0.store(urls, at: path, stamp: stamp) }
        return urls
    }

    private struct ListingStamp: Equatable, Sendable {
        var device: Int64
        var inode: UInt64
        var seconds: Int
        var nanoseconds: Int
    }

    private struct Listings: Sendable {
        static let limit = 32

        private var entries: [String: (stamp: ListingStamp, urls: [URL])] = [:]
        private var order: [String] = []

        mutating func urls(at path: String, stamp: ListingStamp) -> [URL]? {
            guard let entry = entries[path], entry.stamp == stamp else { return nil }
            touch(path)
            return entry.urls
        }

        mutating func store(_ urls: [URL], at path: String, stamp: ListingStamp) {
            entries[path] = (stamp, urls)
            touch(path)
            while order.count > Self.limit {
                entries[order.removeFirst()] = nil
            }
        }

        private mutating func touch(_ path: String) {
            order.removeAll { $0 == path }
            order.append(path)
        }
    }

    private static let listings = OSAllocatedUnfairLock(initialState: Listings())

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
            var frames: [CaptureThumbnail] = []
            let stream = videoThumbnails(
                url: url,
                timeline: timeline,
                count: count,
                maximumSize: CGSize(width: maxPixelSize, height: maxPixelSize)
            )
            for await frame in stream { frames.append(frame) }
            return frames.sorted { $0.id < $1.id }
        case .images(let urls):
            return await stillThumbnails(urls: urls, count: count, maxPixelSize: maxPixelSize)
        case .directories(let directories):
            let urls = await ThumbnailDecodeQueue.shared.run(.metadata) {
                directories.lazy.map(stillImages(in:)).first { !$0.isEmpty } ?? []
            } ?? []
            return await stillThumbnails(urls: urls, count: count, maxPixelSize: maxPixelSize)
        case .project(let projectURL):
            let urls = await ThumbnailDecodeQueue.shared.run(.metadata) {
                projectFrameURLs(projectURL: projectURL)
            } ?? []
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
                    return await CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize, lane: .background)
                        .map { CaptureThumbnail(id: index, image: $0) }
                }
            }
            // a few queued per strip keeps its frames in order and lets other strips interleave
            for _ in 0..<maxQueuedDecodes { addNext() }
            var thumbnails: [CaptureThumbnail] = []
            for await thumbnail in group {
                if let thumbnail { thumbnails.append(thumbnail) }
                addNext()
            }
            return thumbnails.sorted { $0.id < $1.id }
        }
    }

    private static let maxQueuedDecodes = 4

    /// one frame per slot, cached frames first, then the rest in slot order as they decode.
    /// a slot whose frame fails still arrives, with a nil image, so it keeps its place under the trim handles.
    /// ending the iteration (or cancelling its task) stops the generator.
    static func videoThumbnails(
        url: URL,
        timeline: VideoTrimRange?,
        count: Int,
        maximumSize: CGSize
    ) -> AsyncStream<CaptureThumbnail> {
        AsyncStream { continuation in
            let task = Task(priority: .utility) {
                await produceVideoFrames(url: url, timeline: timeline, count: count, maximumSize: maximumSize) {
                    continuation.yield($0)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // each generator holds a hardware decoder session; two at a time bounds a drop of many clips.
    // a header read is cheap and gates the strip's own layout, so it never queues behind frame generation
    private static let videoGate = StageDecodeGate(limit: 2)
    private static let detailsGate = StageDecodeGate(limit: 4)

    private static func produceVideoFrames(
        url: URL,
        timeline: VideoTrimRange?,
        count: Int,
        maximumSize: CGSize,
        deliver: (CaptureThumbnail) -> Void
    ) async {
        guard count > 0, maximumSize.width > 0, maximumSize.height > 0 else { return }
        let asset = AVURLAsset(url: url)
        let samplingRange: VideoTrimRange
        if let timeline {
            samplingRange = timeline
        } else {
            guard let duration = try? await asset.load(.duration),
                  duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0 else { return }
            samplingRange = VideoTrimRange(startSeconds: 0, endSeconds: duration.seconds)
        }
        let seconds = (0..<count).map { index in
            samplingRange.startSeconds + samplingRange.keptSeconds * (Double(index) + 0.5) / Double(count)
        }
        let cache = CaptureThumbnailCache.shared
        let cacheKey = cache.videoFrameKey(url: url, maximumSize: maximumSize)
        var missing: [Int] = []
        for (index, time) in seconds.enumerated() {
            if let image = cache.cachedVideoFrame(cacheKey, seconds: time) {
                deliver(CaptureThumbnail(id: index, image: image))
            } else {
                missing.append(index)
            }
        }
        guard !missing.isEmpty, !Task.isCancelled else { return }

        guard await videoGate.acquire() else { return }
        defer { Task { await videoGate.release() } }
        guard !Task.isCancelled else { return }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        // Unbounded seeks can return the same keyframe for every slot in a long GOP.
        let halfSlot = CMTime(seconds: samplingRange.keptSeconds / (2 * Double(count)), preferredTimescale: 60_000)
        generator.requestedTimeToleranceBefore = halfSlot
        generator.requestedTimeToleranceAfter = halfSlot
        let box = ImageGeneratorBox(generator)

        await withTaskCancellationHandler {
            for index in missing {
                guard !Task.isCancelled else { return }
                let time = CMTime(seconds: seconds[index], preferredTimescale: 600)
                let image = try? await box.generator.image(at: time).image
                guard !Task.isCancelled else { return }
                if let image { cache.storeVideoFrame(image, cacheKey, seconds: seconds[index]) }
                deliver(CaptureThumbnail(id: index, image: image))
            }
        } onCancel: {
            box.generator.cancelAllCGImageGeneration()
        }
    }

    static func videoDetails(url: URL) async -> VideoDetails {
        guard await detailsGate.acquire() else { return VideoDetails() }
        defer { Task { await detailsGate.release() } }
        guard !Task.isCancelled,
              let source = try? await FrameExtractor.captureVideoDetails(for: url) else { return VideoDetails() }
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
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options)
                as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? height / width : width / height
    }

    static func thumbnail(at url: URL, maxPixelSize: Int) async -> CGImage? {
        await CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize, lane: .background)
    }

    nonisolated static func resolutionText(_ size: CGSize) -> String {
        "\(Int(size.width))×\(Int(size.height))"
    }

    nonisolated static func frameRateText(_ rate: Double) -> String {
        let whole = rate.rounded()
        if abs(rate - whole) < 0.02, let frames = Int(exactly: whole) { return String(frames) }
        return rate.formatted(.number.precision(.fractionLength(2)).grouping(.never))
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

private final class ImageGeneratorBox: @unchecked Sendable {
    let generator: AVAssetImageGenerator
    init(_ generator: AVAssetImageGenerator) { self.generator = generator }
}

/// latest wins with one request in flight: a quick keyframe-near frame while the pointer moves,
/// an exact one once it has been still for a moment.
@MainActor
final class VideoFrameScrubber: ObservableObject {
    @Published private(set) var image: CGImage?

    static let coarseTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
    static let settleDelay: Duration = .milliseconds(120)

    private struct Request: Equatable {
        var seconds: Double
        var isExact: Bool
    }

    private struct Session {
        var latest: Double
        var pending: Request?
        var shown: Request?
        var inFlight: Task<Void, Never>?
        var settle: Task<Void, Never>?
    }

    private let coarse: ImageGeneratorBox
    private let exact: ImageGeneratorBox
    private var session: Session?

    init(url: URL, maxPixelSize: Int, frameRate: Double?) {
        let asset = AVURLAsset(url: url)
        let size = CGSize(width: maxPixelSize, height: maxPixelSize)
        let coarse = AVAssetImageGenerator(asset: asset)
        coarse.appliesPreferredTrackTransform = true
        coarse.maximumSize = size
        coarse.requestedTimeToleranceBefore = Self.coarseTolerance
        coarse.requestedTimeToleranceAfter = Self.coarseTolerance
        let exact = AVAssetImageGenerator(asset: asset)
        exact.appliesPreferredTrackTransform = true
        exact.maximumSize = size
        let tolerance = CMTime(seconds: 2 / max(frameRate ?? 30, 1), preferredTimescale: 6_000)
        exact.requestedTimeToleranceBefore = tolerance
        exact.requestedTimeToleranceAfter = tolerance
        self.coarse = ImageGeneratorBox(coarse)
        self.exact = ImageGeneratorBox(exact)
    }

    func request(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0, session?.latest != seconds else { return }
        if session == nil {
            image = nil
            session = Session(latest: seconds)
        } else {
            session?.latest = seconds
        }
        enqueue(Request(seconds: seconds, isExact: false))
        session?.settle?.cancel()
        session?.settle = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.enqueue(Request(seconds: seconds, isExact: true))
        }
    }

    func cancel() {
        session?.settle?.cancel()
        session?.inFlight?.cancel()
        session = nil
        coarse.generator.cancelAllCGImageGeneration()
        exact.generator.cancelAllCGImageGeneration()
    }

    private func enqueue(_ request: Request) {
        guard session != nil else { return }
        session?.pending = request
        if session?.inFlight == nil { startPending() }
    }

    private func startPending() {
        guard let next = session?.pending else { return }
        session?.pending = nil
        guard next != session?.shown else { return }
        let generator = next.isExact ? exact : coarse
        session?.inFlight = Task { [weak self] in
            let image = await Self.image(generator, at: CMTime(seconds: next.seconds, preferredTimescale: 6_000))
            guard !Task.isCancelled, let self, self.session != nil else { return }
            if let image {
                self.image = image
                self.session?.shown = next
            }
            self.session?.inFlight = nil
            self.startPending()
        }
    }

    private nonisolated static func image(_ generator: ImageGeneratorBox, at time: CMTime) async -> CGImage? {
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

final class CaptureThumbnailCache: @unchecked Sendable {
    static let shared = CaptureThumbnailCache()

    private final class ImageWaiter: @unchecked Sendable {
        enum State {
            case pending
            case waiting(CheckedContinuation<CGImage?, Never>)
            case cancelled
            case resumed
        }
        var state: State = .pending
    }

    private struct InFlightImage {
        let id: UUID
        let task: Task<CGImage?, Never>
        var waiters: [ImageWaiter]
    }

    private let cache = NSCache<NSString, CGImage>()
    private let aspectRatios = NSCache<NSString, NSNumber>()
    private let resolvedFolders = NSCache<NSURL, NSString>()
    private let lock = NSLock()
    private var generations: [String: Int] = [:]
    private var inFlightImages: [String: InFlightImage] = [:]
    private var epoch = 0
    private var memoryObserver: (any NSObjectProtocol)?

    private init() {
        // 128 MB on 8 GB, 256 MB from 16 GB up
        cache.totalCostLimit = Int(min(256 * 1024 * 1024, SystemConditions.physicalMemoryBytes / 64))
        aspectRatios.countLimit = 20_000
        resolvedFolders.countLimit = 4_096
        memoryObserver = NotificationCenter.default.addObserver(
            forName: SystemConditions.memoryPressureDidChange,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let level = notification.userInfo?["level"] as? Int ?? 0
            if level >= SystemConditions.MemoryPressure.warning.rawValue { self?.removeAll() }
        }
    }

    func aspectRatio(at url: URL) -> CGFloat? {
        let key = self.key(url, size: 0) as NSString
        if let cached = aspectRatios.object(forKey: key) { return CGFloat(cached.doubleValue) }
        guard let ratio = CaptureThumbnailLoader.imageAspectRatio(at: url) else { return nil }
        aspectRatios.setObject(NSNumber(value: Double(ratio)), forKey: key)
        return ratio
    }

    func cachedAspectRatio(at url: URL) -> CGFloat? {
        aspectRatios.object(forKey: key(url, size: 0) as NSString).map { CGFloat($0.doubleValue) }
    }

    func cachedImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        cache.object(forKey: key(url, size: maxPixelSize) as NSString)
    }

    private func key(_ url: URL, size: Int) -> String {
        keyWithEpoch(url, size: size).key
    }

    private func keyWithEpoch(_ url: URL, size: Int) -> (key: String, epoch: Int) {
        let path = resolvedPath(url)
        let (currentEpoch, total) = lock.withLock { () -> (Int, Int) in
            var total = 0
            if !generations.isEmpty {
                var folder = (path as NSString).deletingLastPathComponent
                while folder.utf8.count > 1 {
                    total += generations[folder + "/"] ?? 0
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
            return (epoch, total)
        }
        let stamp = SplatFileStamp(fileAt: URL(fileURLWithPath: path))
        return ("\(path)|\(size)|\(stamp?.hashValue ?? 0)|\(currentEpoch).\(total)", currentEpoch)
    }

    // resolves the folder once and appends the name, so a lookup is one lstat for the stamp
    private func resolvedPath(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        let folder = standardized.deletingLastPathComponent()
        let folderPath: String
        if let cached = resolvedFolders.object(forKey: folder as NSURL) {
            folderPath = cached as String
        } else {
            folderPath = folder.resolvingSymlinksInPath().path
            resolvedFolders.setObject(folderPath as NSString, forKey: folder as NSURL)
        }
        return (folderPath as NSString).appendingPathComponent(standardized.lastPathComponent)
    }

    func invalidate(under folder: URL) {
        let prefix = folder.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        lock.withLock { generations[prefix, default: 0] += 1 }
    }

    /// drops every image, ratio and generation; keys made before this never match again.
    func removeAll() {
        lock.withLock {
            cache.removeAllObjects()
            aspectRatios.removeAllObjects()
            resolvedFolders.removeAllObjects()
            generations.removeAll()
            epoch += 1
        }
    }

    func image(at url: URL, maxPixelSize: Int) -> CGImage? {
        let (key, keyEpoch) = self.keyWithEpoch(url, size: maxPixelSize)
        return decodeAndStore(url: url, maxPixelSize: maxPixelSize, key: key, keyEpoch: keyEpoch)
    }

    func coalescedImage(at url: URL, maxPixelSize: Int, lane: ThumbnailDecodeLane) async -> CGImage? {
        let (key, keyEpoch) = self.keyWithEpoch(url, size: maxPixelSize)
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard !Task.isCancelled else { return nil }
        let waiter = ImageWaiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var resumeImmediately = false
                lock.lock()
                switch waiter.state {
                case .cancelled:
                    resumeImmediately = true
                case .pending, .waiting, .resumed:
                    if var existing = inFlightImages[key] {
                        waiter.state = .waiting(continuation)
                        existing.waiters.append(waiter)
                        inFlightImages[key] = existing
                    } else {
                        waiter.state = .waiting(continuation)
                        let flightID = UUID()
                        let task = Task<CGImage?, Never> { [weak self] in
                            guard let owner = self else { return nil }
                            let result = await ThumbnailDecodeQueue.shared.run(lane) {
                                owner.decodeAndStore(url: url, maxPixelSize: maxPixelSize, key: key, keyEpoch: keyEpoch)
                            }
                            owner.finishInFlightImage(key: key, flightID: flightID, result: result)
                            return result
                        }
                        inFlightImages[key] = InFlightImage(id: flightID, task: task, waiters: [waiter])
                    }
                }
                lock.unlock()
                if resumeImmediately { continuation.resume(returning: nil) }
            }
        } onCancel: {
            let toResume: CheckedContinuation<CGImage?, Never>?
            let toCancel: Task<CGImage?, Never>?
            lock.lock()
            switch waiter.state {
            case .waiting(let continuation):
                toResume = continuation
                waiter.state = .cancelled
            case .pending:
                toResume = nil
                waiter.state = .cancelled
            case .cancelled, .resumed:
                toResume = nil
            }
            if var existing = inFlightImages[key] {
                existing.waiters.removeAll { $0 === waiter }
                if existing.waiters.isEmpty {
                    inFlightImages[key] = nil
                    toCancel = existing.task
                } else {
                    inFlightImages[key] = existing
                    toCancel = nil
                }
            } else {
                toCancel = nil
            }
            lock.unlock()
            toResume?.resume(returning: nil)
            toCancel?.cancel()
        }
    }

    private func decodeAndStore(url: URL, maxPixelSize: Int, key: String, keyEpoch: Int) -> CGImage? {
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let image = CaptureThumbnailLoader.downsampledImage(
            at: url,
            maxPixelSize: maxPixelSize
        ) else {
            return nil
        }
        storeImage(image, forKey: key as NSString, keyEpoch: keyEpoch)
        return image
    }

    private func storeImage(_ image: CGImage, forKey key: NSString, keyEpoch: Int) {
        lock.withLock {
            guard epoch == keyEpoch else { return }
            cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        }
    }

    private func finishInFlightImage(key: String, flightID: UUID, result: CGImage?) {
        let pending: [CheckedContinuation<CGImage?, Never>]
        lock.lock()
        guard let existing = inFlightImages[key], existing.id == flightID else {
            lock.unlock()
            return
        }
        inFlightImages[key] = nil
        pending = existing.waiters.compactMap { waiter in
            guard case .waiting(let continuation) = waiter.state else { return nil }
            waiter.state = .resumed
            return continuation
        }
        lock.unlock()
        for continuation in pending {
            continuation.resume(returning: result)
        }
    }

    func videoFrameKey(url: URL, maximumSize: CGSize) -> String {
        "\(key(url, size: 0))|v|\(Int(maximumSize.width))x\(Int(maximumSize.height))"
    }

    func cachedVideoFrame(_ videoKey: String, seconds: Double) -> CGImage? {
        guard let frameKey = Self.frameKey(videoKey, seconds: seconds) else { return nil }
        return cache.object(forKey: frameKey)
    }

    func storeVideoFrame(_ image: CGImage, _ videoKey: String, seconds: Double) {
        guard let frameKey = Self.frameKey(videoKey, seconds: seconds),
              let keyEpoch = Self.keyEpoch(fromVideoKey: videoKey) else { return }
        storeImage(image, forKey: frameKey, keyEpoch: keyEpoch)
    }

    private static func keyEpoch(fromVideoKey videoKey: String) -> Int? {
        guard let vRange = videoKey.range(of: "|v|", options: .backwards) else { return nil }
        let prefix = videoKey[..<vRange.lowerBound]
        guard let pipe = prefix.lastIndex(of: "|") else { return nil }
        let generation = prefix[prefix.index(after: pipe)...]
        return generation.split(separator: ".", maxSplits: 1).first.flatMap { Int($0) }
    }

    private static func frameKey(_ videoKey: String, seconds: Double) -> NSString? {
        guard seconds.isFinite else { return nil }
        let milliseconds = (seconds * 1_000).rounded()
        guard let bucket = Int64(exactly: milliseconds) else { return nil }
        return "\(videoKey)|\(bucket)" as NSString
    }
}
