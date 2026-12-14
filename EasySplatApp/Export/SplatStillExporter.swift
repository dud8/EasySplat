import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum SplatStillSize: String, CaseIterable, Codable, Sendable {
    case window
    case window2x
    case uhd

    func pixels(forViewPoints points: CGSize) -> (width: Int, height: Int) {
        let scale: CGFloat
        switch self {
        case .uhd: return (3840, 2160)
        case .window: scale = 1
        case .window2x: scale = 2
        }
        let rawWidth = points.width.isFinite && points.width > 0 ? points.width * scale : 1
        let rawHeight = points.height.isFinite && points.height > 0 ? points.height * scale : 1
        var width = rawWidth.isFinite && rawWidth > 0 ? max(1, rawWidth.rounded()) : 1
        var height = rawHeight.isFinite && rawHeight > 0 ? max(1, rawHeight.rounded()) : 1
        let limit = CGFloat(OffscreenSplatRenderer.maximumDimension)
        let fit = min(1, limit / max(width, height))
        width = max(1, (width * fit).rounded(.down))
        height = max(1, (height * fit).rounded(.down))
        return (Int(width), Int(height))
    }
}

enum SplatImageEncodingError: LocalizedError {
    case encodingFailed

    var errorDescription: String? { "EasySplat couldn’t encode the image." }
}

enum SplatStillExporter {
    static func render(
        session: OffscreenSplatSession,
        view: SplatExportView,
        width: Int,
        height: Int,
        transparentBackground: Bool
    ) async throws -> CGImage {
        let shot = view.shot(
            pose: view.pose,
            verticalFOV: view.verticalFOV(forWidth: width, height: height),
            width: width,
            height: height,
            background: transparentBackground ? .transparent : .black
        )
        return try await session.render(
            camera: shot.camera,
            width: width,
            height: height,
            options: shot.options
        )
    }

    static func pngData(_ image: CGImage) throws -> Data {
        try encode(image, as: .png)
    }

    static func tiffData(_ image: CGImage) throws -> Data {
        try encode(image, as: .tiff)
    }

    @MainActor
    static func copy(_ image: CGImage, to pasteboard: NSPasteboard = .general) async throws {
        let worker = Task.detached(priority: .userInitiated) {
            try pngData(image)
        }
        let png = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        let item = NSPasteboardItem()
        let provider = LazyImagePasteboardProvider(image: image)
        guard item.setData(png, forType: .png),
              item.setDataProvider(provider, forTypes: [.tiff]) else {
            throw SplatImageEncodingError.encodingFailed
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw SplatImageEncodingError.encodingFailed }
        LazyImagePasteboardProvider.retain(provider, for: pasteboard)
    }

    private static func encode(_ image: CGImage, as type: UTType) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            type.identifier as CFString,
            1,
            nil
        ) else {
            throw SplatImageEncodingError.encodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SplatImageEncodingError.encodingFailed
        }
        return data as Data
    }
}

@MainActor
private final class LazyImagePasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    private static var active: [NSPasteboard.Name: LazyImagePasteboardProvider] = [:]

    private let image: CGImage

    init(image: CGImage) {
        self.image = image
    }

    static func retain(_ provider: LazyImagePasteboardProvider, for pasteboard: NSPasteboard) {
        active[pasteboard.name] = provider
    }

    nonisolated func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .tiff, let data = try? SplatStillExporter.tiffData(image) else { return }
        item.setData(data, forType: type)
    }

    nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        let name = pasteboard.name
        Task { @MainActor [weak self] in
            guard let self, Self.active[name] === self else { return }
            Self.active.removeValue(forKey: name)
        }
    }
}
