import CoreGraphics
import ImageIO
import SwiftUI

struct PhotoComparison: View {
    @ObservedObject var controls: ResultStageControls
    let frame: StageFrame
    let rect: CGRect
    var isInverted: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var photo: CGImage?
    @State private var photoKey: PhotoKey?
    @FocusState private var isHandleFocused: Bool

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
        controls.isHoldingPhoto ? 1 : controls.wipeFraction
    }

    static func photoLayer(
        photo: CGImage,
        displayScale: CGFloat,
        rect: CGRect,
        split: CGFloat,
        isInverted: Bool
    ) -> some View {
        Image(decorative: photo, scale: displayScale)
            .resizable()
            .interpolation(.none)
            .frame(width: rect.width, height: rect.height)
            .rotationEffect(isInverted ? .degrees(180) : .zero)
            .mask(alignment: .leading) {
                Rectangle().frame(width: rect.width * split)
            }
            .offset(x: rect.minX, y: rect.minY)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let photo, photoKey?.url == key?.url {
                Self.photoLayer(
                    photo: photo,
                    displayScale: displayScale,
                    rect: rect,
                    split: split,
                    isInverted: isInverted
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
                if !controls.isHoldingPhoto {
                    divider
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .coordinateSpace(.named(Self.space))
        .task(id: key) { await load() }
    }

    private var dividerX: CGFloat { rect.minX + rect.width * split }

    private var divider: some View {
        ZStack {
            Rectangle()
                .fill(Color.white)
                .frame(width: Theme.Result.wipeLineWidth, height: rect.height)
            Circle()
                .fill(Color.white)
                .frame(width: Theme.Result.wipeHandleDiameter, height: Theme.Result.wipeHandleDiameter)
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
                .onChanged { value in
                    controls.setWipe((value.location.x - rect.minX) / max(rect.width, 1))
                }
        )
        .onHover { inside in
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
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
        .accessibilityValue("\(Int((controls.wipeFraction * 100).rounded())) percent photo")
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
            photo = nil
            photoKey = nil
            return
        }
        let url = key.url
        let width = key.width
        let height = key.height
        let started = Date()
        let decode = Task.detached(priority: .userInitiated) {
            ComparisonPhoto(Task.isCancelled ? nil : PhotoDecoder.image(at: url, width: width, height: height))
        }
        let decoded = await withTaskCancellationHandler {
            await decode.value
        } onCancel: {
            decode.cancel()
        }
        guard !Task.isCancelled else { return }
        guard let image = decoded.image else {
            if photoKey?.url != url, controls.lockFrame?.comparisonImageURL == url {
                controls.isComparing = false
            }
            return
        }
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) {
            photo = image
            photoKey = key
        }
    }
}

private struct ComparisonPhoto: @unchecked Sendable {
    let image: CGImage?
    init(_ image: CGImage?) { self.image = image }
}

enum PhotoDecoder {
    static func image(at url: URL, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height) * 2,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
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
