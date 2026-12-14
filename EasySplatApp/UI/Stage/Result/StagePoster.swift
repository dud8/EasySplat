import ImageIO
import SwiftUI

struct StagePoster: View {
    let projectURL: URL?

    @Environment(\.stagePosterFrame) private var reportFrame
    @Environment(\.stageContentReady) private var stageContentReady
    @State private var loaded: Loaded?

    private struct Loaded {
        var url: URL
        var image: CGImage?
    }

    static func displaySize(of image: CGSize, canvasHeight: CGFloat) -> CGSize {
        CGSize(width: canvasHeight * image.width / max(1, image.height), height: canvasHeight)
    }

    var body: some View {
        ZStack {
            Color.black
            if let loaded, loaded.url == projectURL {
                if let image = loaded.image {
                    GeometryReader { proxy in
                        let size = Self.displaySize(of: CGSize(width: image.width, height: image.height), canvasHeight: proxy.size.height)
                        Image(decorative: image, scale: 1)
                            .interpolation(.high)
                            .resizable()
                            .frame(width: size.width, height: size.height)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                                reportFrame(frame)
                            }
                            .position(x: proxy.size.width / 2, y: size.height / 2)
                            .onAppear { stageContentReady() }
                            .onDisappear { reportFrame(nil) }
                    }
                } else {
                    ViewerOpeningLine()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
        .accessibilityIdentifier("result.opening")
        .task(id: projectURL) {
            guard let projectURL else { return }
            if let cached = StagePosterCache.image(for: projectURL) {
                loaded = Loaded(url: projectURL, image: cached)
                return
            }
            let image = await Task.detached(priority: .userInitiated) {
                StagePosterCache.decode(ProjectPoster.urls(for: projectURL).preview)
            }.value
            guard !Task.isCancelled else { return }
            if let image { StagePosterCache.store(image, for: projectURL) }
            loaded = Loaded(url: projectURL, image: image)
        }
    }
}

@MainActor
enum StagePosterCache {
    private static var last: (url: URL, image: CGImage)?
    private static let memoryObserver: any NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: SystemConditions.memoryPressureDidChange,
        object: nil,
        queue: .main
    ) { notification in
        let level = notification.userInfo?["level"] as? Int ?? 0
        guard level >= SystemConditions.MemoryPressure.warning.rawValue else { return }
        Task { @MainActor in StagePosterCache.last = nil }
    }

    static func image(for url: URL) -> CGImage? {
        guard let last, last.url.standardizedFileURL == url.standardizedFileURL else { return nil }
        return last.image
    }

    static func store(_ image: CGImage, for url: URL) {
        _ = memoryObserver
        last = (url, image)
    }

    static func invalidate(_ url: URL) {
        if last?.url.standardizedFileURL == url.standardizedFileURL { last = nil }
    }

    nonisolated static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
