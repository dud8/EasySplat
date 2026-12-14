import CoreGraphics
import Foundation
import ImageIO
import os
import SwiftUI

struct PhotoComparison: View {
    // actions only; the wipe and the hold come in as their own values so a drag
    // redraws this view and nothing else
    let controls: ResultStageControls
    @ObservedObject var wipe: ResultWipeState
    let frame: StageFrame
    let rect: CGRect
    var isInverted: Bool = false
    var isHoldingPhoto: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var loaded: LoadedPhoto?
    @FocusState private var isHandleFocused: Bool

    private struct LoadedPhoto {
        var key: PhotoKey
        var image: CGImage
    }

    private struct PhotoKey: Equatable {
        var url: URL
        var width: Int
        var height: Int
    }

    private var key: PhotoKey? {
        guard let url = frame.comparisonImageURL else { return nil }
        let width = Int((rect.width * displayScale).rounded())
        let height = Int((rect.height * displayScale).rounded())
        guard width > 0, height > 0 else { return nil }
        return PhotoKey(url: url, width: width, height: height)
    }

    private static let space = "comparison"

    private var split: CGFloat {
        isHoldingPhoto ? 1 : wipe.fraction
    }

    // on a device pixel, so the photo's edge and the line stay sharp on a 1x display
    private var dividerX: CGFloat {
        let scale = max(displayScale, 1)
        return ((rect.minX + rect.width * split) * scale).rounded() / scale
    }

    static func photoLayer(
        photo: CGImage,
        displayScale: CGFloat,
        rect: CGRect,
        visibleWidth: CGFloat,
        isInverted: Bool,
        isExactSize: Bool
    ) -> some View {
        Image(decorative: photo, scale: displayScale)
            .resizable()
            // 1:1 at rest; filtered while a resize waits for its decode
            .interpolation(isExactSize ? .none : .high)
            .frame(width: rect.width, height: rect.height)
            .rotationEffect(isInverted ? .degrees(180) : .zero)
            .frame(width: min(max(visibleWidth, 0), rect.width), height: rect.height, alignment: .leading)
            .clipped()
            .offset(x: rect.minX, y: rect.minY)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let loaded, loaded.key.url == key?.url {
                Self.photoLayer(
                    photo: loaded.image,
                    displayScale: displayScale,
                    rect: rect,
                    visibleWidth: dividerX - rect.minX,
                    isInverted: isInverted,
                    isExactSize: loaded.key == key
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
                if !isHoldingPhoto {
                    divider
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(.named(Self.space))
        .task(id: key) { await load() }
    }

    private var divider: some View {
        let controls = controls
        let edge = Color.black.opacity(Theme.Result.wipeEdgeOpacity)
        return ZStack {
            Rectangle()
                .fill(Color.white)
                .frame(width: Theme.Result.wipeLineWidth, height: rect.height)
                .background {
                    Rectangle()
                        .fill(edge)
                        .padding(.horizontal, -Theme.Stroke.hairline(displayScale: displayScale))
                }
                // the line sits on the splat side of the edge, whole pixels at any scale
                .offset(x: Theme.Result.wipeLineWidth / 2)
            Circle()
                .fill(Color.white)
                .frame(width: Theme.Result.wipeHandleDiameter, height: Theme.Result.wipeHandleDiameter)
                .overlay {
                    Circle().strokeBorder(
                        Color.black.opacity(contrast == .increased ? 1 : Theme.Result.wipeEdgeOpacity),
                        lineWidth: Theme.Result.wipeHandleEdgeWidth
                    )
                }
                .overlay {
                    Image(systemName: "arrow.left.and.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.7))
                }
                .overlay {
                    if isHandleFocused {
                        Circle().stroke(Theme.focusRing, lineWidth: Theme.focusRingWidth).padding(-Theme.focusRingWidth / 2)
                    }
                }
                .shadow(color: .black.opacity(contrast == .increased ? 0 : 0.35), radius: 2)
        }
        .frame(width: Theme.Result.wipeHitWidth, height: rect.height)
        .contentShape(Rectangle())
        .position(x: dividerX, y: rect.midY)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                .onChanged { [rect] value in
                    controls.setWipe((value.location.x - rect.minX) / max(rect.width, 1))
                }
        )
        .pointerStyle(.columnResize)
        .focusable()
        .focused($isHandleFocused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) {
            controls.moveWipe(by: -Theme.Result.wipeKeyboardStep)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            controls.moveWipe(by: Theme.Result.wipeKeyboardStep)
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel("Photo divider")
        .accessibilityValue("\(Int((wipe.fraction * 100).rounded())) percent photo")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: controls.moveWipe(by: Theme.Result.wipeKeyboardStep)
            case .decrement: controls.moveWipe(by: -Theme.Result.wipeKeyboardStep)
            @unknown default: break
            }
        }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        guard let key else {
            loaded = nil
            return
        }
        if let loaded, loaded.key.url == key.url {
            if loaded.key == key { return }
            // same photo, new size: the canvas is resizing or revealing a bar, so wait for it to settle
            try? await Task.sleep(for: Theme.Result.comparisonResizeSettle)
            guard !Task.isCancelled else { return }
        }
        let started = Date()
        let image = await PhotoDecoder.image(at: key.url, width: key.width, height: key.height)
        guard !Task.isCancelled else { return }
        guard let image else {
            if loaded?.key.url != key.url { controls.comparisonFailed(at: key.url) }
            return
        }
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) {
            loaded = LoadedPhoto(key: key, image: image)
        }
    }
}

enum PhotoDecoder {
    // one comparison decode at a time; a superseded request leaves the queue when its task is cancelled
    private static let gate = StageDecodeGate(limit: 1)
    // stepping back and forth between neighbours costs nothing; a 6K canvas photo is about 100 MB
    private static let recent = RecentComparisonPhotos(
        countLimit: 3,
        totalCostLimit: Int(min(256 << 20, max(64 << 20, SystemConditions.physicalMemoryBytes / 64)))
    )

    // full-canvas bitmaps have no business outliving the comparison
    static func purge() {
        recent.removeAll()
    }

    static func image(at url: URL, width: Int, height: Int) async -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let cacheKey = await Task.detached(priority: .userInitiated) {
            RecentComparisonPhotos.key(url: url, width: width, height: height)
        }.value
        guard !Task.isCancelled else { return nil }
        if let hit = recent.image(for: cacheKey) { return hit }
        guard await gate.acquire() else { return nil }
        var decoded: CGImage?
        if !Task.isCancelled {
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            decoded = await withTaskCancellationHandler {
                await ThumbnailDecodeQueue.shared.run(.interactive) {
                    PhotoDecoder.decode(at: url, width: width, height: height) { cancelled.withLock { $0 } }
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
        }
        await gate.release()
        if let decoded { recent.insert(decoded, for: cacheKey) }
        return decoded
    }

    static func decode(at url: URL, width: Int, height: Int, isCancelled: () -> Bool = { false }) -> CGImage? {
        guard width > 0, height > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        // the target edge itself, so ImageIO can decode at a reduced scale instead of full size
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              !isCancelled(),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        if decoded.width == width, decoded.height == height, decoded.colorSpace?.name == CGColorSpace.sRGB {
            return decoded
        }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

// display-size photos only; the shared thumbnail cache stays for thumbnails
private final class RecentComparisonPhotos: @unchecked Sendable {
    private let cache = NSCache<NSString, CGImage>()

    init(countLimit: Int, totalCostLimit: Int) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    // a retrain rewrites the comparison images at the same path
    static func key(url: URL, width: Int, height: Int) -> String {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        return "\(width)x\(height) \(modified) \(url.standardizedFileURL.path)"
    }

    func image(for key: String) -> CGImage? {
        cache.object(forKey: key as NSString)
    }

    func insert(_ image: CGImage, for key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}
