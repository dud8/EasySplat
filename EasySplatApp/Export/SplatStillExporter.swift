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
        var width = max(1, (points.width * scale).rounded())
        var height = max(1, (points.height * scale).rounded())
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
    static func copy(_ image: CGImage, to pasteboard: NSPasteboard = .general) throws {
        let png = try pngData(image)
        let tiff = try tiffData(image)
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        item.setData(tiff, forType: .tiff)
        guard pasteboard.writeObjects([item]) else { throw SplatImageEncodingError.encodingFailed }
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
