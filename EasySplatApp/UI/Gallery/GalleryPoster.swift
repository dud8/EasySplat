import CoreGraphics
import SwiftUI

struct GalleryPosterImage: @unchecked Sendable {
    enum Kind: Sendable {
        case verifiedPreview
        case verifiedThumbnail
        case verifiedCaptureFallback
        case captureFrame
        case unverifiedPreview
    }

    let image: CGImage
    let kind: Kind

    init(image: CGImage, kind: Kind = .captureFrame) {
        self.image = image
        self.kind = kind
    }

    // the project's own Preview, not a capture frame standing in for it
    var isPreview: Bool { kind == .verifiedPreview }
    // whether QuickLook/Preview.png matched poster.json when loaded off-main
    var hasShowablePoster: Bool {
        switch kind {
        case .verifiedPreview, .verifiedThumbnail, .verifiedCaptureFallback: true
        case .captureFrame, .unverifiedPreview: false
        }
    }
}

struct GalleryPosterRevision: Hashable, Sendable {
    let lastActivityAt: Date
    let stage: String?
}

enum GalleryPosterLoader {
    static func load(projectURL: URL, fallback: [URL] = [], maxPixelSize: Int) async -> GalleryPosterImage? {
        if let image = await loadFromProject(projectURL: projectURL, maxPixelSize: maxPixelSize) {
            return image
        }
        for url in fallback {
            guard !Task.isCancelled else { return nil }
            if CaptureThumbnailLoader.isStillImage(url) {
                let image = await CaptureThumbnailLoader.thumbnail(at: url, maxPixelSize: maxPixelSize)
                if let image { return GalleryPosterImage(image: image) }
            } else if let image = await GalleryVideoFrames.shared.frame(of: url, maxPixelSize: maxPixelSize) {
                return GalleryPosterImage(image: image)
            }
        }
        return nil
    }

    private static func loadFromProject(projectURL: URL, maxPixelSize: Int) async -> GalleryPosterImage? {
        let prefersThumbnail = maxPixelSize <= ProjectPoster.thumbnailSize.width
        let loaded = await ThumbnailDecodeQueue.shared.run(.interactive) { () -> GalleryPosterImage? in
            let (source, isVerifiedPreview) = GalleryPosterSource.resolve(
                projectURL: projectURL,
                prefersThumbnail: prefersThumbnail
            )
            if case .preview(let url) = source,
               let image = CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize) {
                // an unstamped Preview can also come back when nothing better exists
                let kind: GalleryPosterImage.Kind = isVerifiedPreview
                    ? (prefersThumbnail ? .verifiedThumbnail : .verifiedPreview)
                    : .unverifiedPreview
                return GalleryPosterImage(image: image, kind: kind)
            }
            let frame: URL? = switch source {
            case .captureFrame(let url): url
            case .preview: GalleryPosterSource.captureFrame(projectURL: projectURL)
            case .placeholder: nil
            }
            guard let frame else { return nil }
            let kind: GalleryPosterImage.Kind = isVerifiedPreview ? .verifiedCaptureFallback : .captureFrame
            return CaptureThumbnailCache.shared.image(at: frame, maxPixelSize: maxPixelSize)
                .map { GalleryPosterImage(image: $0, kind: kind) }
        }
        guard !Task.isCancelled else { return nil }
        return loaded
    }
}

// a video-only draft would otherwise seek its clip again every time its tile scrolls in
private final class GalleryVideoFrames: @unchecked Sendable {
    static let shared = GalleryVideoFrames()

    private let cache = NSCache<NSString, CGImage>()
    private var memoryObserver: (any NSObjectProtocol)?

    private init() {
        cache.countLimit = 32
        cache.totalCostLimit = 32 * 1024 * 1024
        memoryObserver = NotificationCenter.default.addObserver(
            forName: SystemConditions.memoryPressureDidChange,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let level = notification.userInfo?["level"] as? Int ?? 0
            if level >= SystemConditions.MemoryPressure.warning.rawValue {
                self?.cache.removeAllObjects()
            }
        }
    }

    func frame(of url: URL, maxPixelSize: Int) async -> CGImage? {
        guard let keyString = await ThumbnailDecodeQueue.shared.run(.metadata, {
            "\(url.path)|\(maxPixelSize)|\(SplatFileStamp(fileAt: url)?.hashValue ?? 0)"
        }), !Task.isCancelled else { return nil }
        let key = keyString as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = await CaptureThumbnailLoader.thumbnails(
            for: .video(url),
            count: 1,
            maxPixelSize: maxPixelSize
        ).first?.image else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

// keeps decoded posters across gallery visits so a return from the stage does not flash grey
@MainActor
enum GalleryPosterMemo {
    struct Key {
        let selectionID: URL
        let revision: GalleryPosterRevision
        let bucket: Int
        // taken when the key is made, so a load that crosses a forget() stores under the dead name
        let generation: Int

        @MainActor init(selectionID: URL, revision: GalleryPosterRevision, bucket: Int) {
            self.selectionID = selectionID
            self.revision = revision
            self.bucket = bucket
            generation = GalleryPosterMemo.generations[selectionID] ?? 0
        }
    }

    private final class Entry {
        let poster: GalleryPosterImage
        init(_ poster: GalleryPosterImage) { self.poster = poster }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    private static let memoryObserver: any NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: SystemConditions.memoryPressureDidChange,
        object: nil,
        queue: .main
    ) { notification in
        let level = notification.userInfo?["level"] as? Int ?? 0
        guard level >= SystemConditions.MemoryPressure.warning.rawValue else { return }
        Task { @MainActor in GalleryPosterMemo.cache.removeAllObjects() }
    }
    fileprivate static var generations: [URL: Int] = [:]

    static func image(for key: Key) -> GalleryPosterImage? {
        cache.object(forKey: name(key))?.poster
    }

    static func store(_ poster: GalleryPosterImage, for key: Key) {
        _ = memoryObserver
        cache.setObject(Entry(poster), forKey: name(key), cost: poster.image.bytesPerRow * poster.image.height)
    }

    static func forget(_ selectionID: URL) {
        generations[selectionID, default: 0] += 1
    }

    private static func name(_ key: Key) -> NSString {
        "\(key.selectionID.path)|\(key.generation)|\(key.revision.hashValue)|\(key.bucket)" as NSString
    }
}

struct GalleryPoster: View {
    let projectURL: URL
    let selectionID: URL
    let revision: GalleryPosterRevision
    let sourceBucket: Int
    var fallback: [URL] = []
    var isHovered = false
    var isDimmed = false
    var onImage: (GalleryPosterImage?) -> Void = { _ in }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var phase: Phase
    @State private var redraws = 0

    private enum Phase {
        case loading
        case image(CGImage)
        case empty
    }

    init(
        projectURL: URL,
        selectionID: URL,
        revision: GalleryPosterRevision,
        sourceBucket: Int,
        fallback: [URL] = [],
        isHovered: Bool = false,
        isDimmed: Bool = false,
        onImage: @escaping (GalleryPosterImage?) -> Void = { _ in }
    ) {
        self.projectURL = projectURL
        self.selectionID = selectionID
        self.revision = revision
        self.sourceBucket = sourceBucket
        self.fallback = fallback
        self.isHovered = isHovered
        self.isDimmed = isDimmed
        self.onImage = onImage
        let memo = GalleryPosterMemo.image(
            for: GalleryPosterMemo.Key(selectionID: selectionID, revision: revision, bucket: sourceBucket)
        )
        _phase = State(initialValue: memo.map { Phase.image($0.image) } ?? .loading)
    }

    private var memoKey: GalleryPosterMemo.Key {
        GalleryPosterMemo.Key(selectionID: selectionID, revision: revision, bucket: sourceBucket)
    }

    private var opacity: Double {
        isDimmed ? GalleryMetrics.unavailablePosterOpacity : 1
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: GalleryMetrics.posterCornerRadius, style: .continuous)
    }

    var body: some View {
        Rectangle().fill(.quaternary)
            .overlay { content }
            .aspectRatio(GalleryMetrics.posterAspectRatio, contentMode: .fit)
            .clipShape(shape)
            .opacity(opacity)
            .overlay { hairline }
            .accessibilityHidden(true)
            .task(id: LoadKey(
                projectURL: projectURL,
                revision: revision,
                fallback: fallback,
                bucket: sourceBucket,
                redraws: redraws
            )) {
                await load()
            }
            .onAppear {
                if case .loading = phase, let memo = GalleryPosterMemo.image(for: memoKey) {
                    phase = .image(memo.image)
                }
            }
            .onDisappear { phase = .loading }
            .onReceive(NotificationCenter.default.publisher(for: .projectPosterDidChange)) { note in
                guard note.userInfo?[ProjectPosterCoordinator.projectIDKey] as? URL == selectionID else { return }
                redraws += 1
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            EmptyView()
        case .image(let image):
            Image(decorative: image, scale: displayScale)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .transition(.opacity)
        case .empty:
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
        }
    }

    private var hairline: some View {
        let increased = contrast == .increased
        let opacity = increased
            ? (isHovered ? GalleryMetrics.contrastHoverHairlineOpacity : GalleryMetrics.contrastHairlineOpacity)
            : (isHovered ? GalleryMetrics.hoverHairlineOpacity : GalleryMetrics.hairlineOpacity)
        return shape
            .strokeBorder(
                Color.primary.opacity(opacity),
                lineWidth: increased ? GalleryMetrics.contrastHairlineWidth : pixelLength
            )
            .allowsHitTesting(false)
    }

    private func load() async {
        let key = memoKey
        if let memo = GalleryPosterMemo.image(for: key) {
            phase = .image(memo.image)
            onImage(memo)
            return
        }
        let started = Date()
        let loaded = await GalleryPosterLoader.load(
            projectURL: projectURL,
            fallback: fallback,
            maxPixelSize: sourceBucket
        )
        guard !Task.isCancelled else { return }
        if let loaded { GalleryPosterMemo.store(loaded, for: key) }
        let next: Phase = loaded.map { .image($0.image) } ?? .empty
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) { phase = next }
        onImage(loaded)
    }

    private struct LoadKey: Hashable {
        let projectURL: URL
        let revision: GalleryPosterRevision
        let fallback: [URL]
        let bucket: Int
        let redraws: Int
    }
}
