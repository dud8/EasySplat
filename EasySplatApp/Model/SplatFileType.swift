import Foundation
import SplatIO

enum SplatFileType {
    static var viewableExtensions: Set<String> { SplatSceneFormat.readableExtensions }
    static let unreadableExtensions: Set<String> = ["ksplat"]

    static func isViewable(_ url: URL) -> Bool {
        viewableExtensions.contains(url.pathExtension.lowercased())
    }

    static func isSplat(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return viewableExtensions.contains(ext) || unreadableExtensions.contains(ext)
    }
}
