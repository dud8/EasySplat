import CoreGraphics
import SwiftUI

struct GalleryPosterImage: @unchecked Sendable {
    let image: CGImage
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
            } else if let image = await CaptureThumbnailLoader.thumbnails(
                for: .video(url),
                count: 1,
                maxPixelSize: maxPixelSize
            ).first?.image {
                return GalleryPosterImage(image: image)
            }
        }
        return nil
    }

    private static func loadFromProject(projectURL: URL, maxPixelSize: Int) async -> GalleryPosterImage? {
        let work = Task.detached(priority: .utility) { () -> GalleryPosterImage? in
            guard !Task.isCancelled else { return nil }
            let source = GalleryPosterSource.resolve(projectURL: projectURL)
            if case .preview(let url) = source,
               let image = CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize) {
                return GalleryPosterImage(image: image)
            }
            guard !Task.isCancelled else { return nil }
            let frame: URL? = switch source {
            case .captureFrame(let url): url
            case .preview: GalleryPosterSource.captureFrame(projectURL: projectURL)
            case .placeholder: nil
            }
            guard let frame, !Task.isCancelled else { return nil }
            return CaptureThumbnailCache.shared.image(at: frame, maxPixelSize: maxPixelSize)
                .map { GalleryPosterImage(image: $0) }
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

struct GalleryPoster: View {
    let projectURL: URL
    let revision: AnyHashable
    var fallback: [URL] = []
    var isHovered = false
    var isDimmed = false
    var onImage: (CGImage?) -> Void = { _ in }

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var phase: Phase = .loading
    @State private var redraws = 0

    private enum Phase {
        case loading
        case image(CGImage)
        case empty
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
                scale: displayScale,
                redraws: redraws
            )) {
                await load()
            }
            .onReceive(NotificationCenter.default.publisher(for: .projectPosterDidChange)) { note in
                guard let changed = note.userInfo?[ProjectPosterCoordinator.projectURLKey] as? URL,
                      ProjectSummary.hasSameLocation(changed, projectURL) else { return }
                CaptureThumbnailCache.shared.invalidate(under: projectURL)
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
                lineWidth: increased ? GalleryMetrics.contrastHairlineWidth : GalleryMetrics.hairlineWidth
            )
            .allowsHitTesting(false)
    }

    private func load() async {
        let started = Date()
        let loaded = await GalleryPosterLoader.load(
            projectURL: projectURL,
            fallback: fallback,
            maxPixelSize: GalleryMetrics.posterPixelSize(displayScale: displayScale)
        )
        guard !Task.isCancelled else { return }
        let next: Phase = loaded.map { .image($0.image) } ?? .empty
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) { phase = next }
        onImage(loaded?.image)
    }

    private struct LoadKey: Hashable {
        let projectURL: URL
        let revision: AnyHashable
        let fallback: [URL]
        let scale: CGFloat
        let redraws: Int
    }
}
