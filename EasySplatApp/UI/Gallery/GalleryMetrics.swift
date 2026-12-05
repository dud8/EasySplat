import AppKit
import CoreGraphics
import Foundation
import SwiftUI

enum GalleryMetrics {
    static let minimumTileWidth: CGFloat = 240
    static let maximumTileWidth: CGFloat = 320
    static let smallLibraryMaximumTileWidth: CGFloat = 540
    static let columnSpacing: CGFloat = 20
    static let rowSpacing: CGFloat = 28
    static let outerInset: CGFloat = 28

    static let searchThreshold = 9

    nonisolated static func showsSearch(projectCount: Int, searchText: String) -> Bool {
        projectCount >= searchThreshold || !searchText.isEmpty
    }

    static let wall = Color(nsColor: NSColor(name: "GalleryWall") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.17, alpha: 1)
            : .textBackgroundColor
    })

    static let posterAspectRatio: CGFloat = 16 / 10
    static let posterCornerRadius = Theme.Radius.poster
    static let hairlineWidth: CGFloat = 0.5
    static let hairlineOpacity: Double = 0.08
    static let hoverHairlineOpacity: Double = 0.22
    static let contrastHairlineWidth: CGFloat = 1
    static let contrastHairlineOpacity: Double = 0.3
    static let contrastHoverHairlineOpacity: Double = 0.55

    static let selectionRingWidth: CGFloat = 2
    static let selectionRingGap: CGFloat = 3

    static let captionTopSpacing: CGFloat = 8
    static let captionLineSpacing: CGFloat = 2
    static let titleSize = Theme.FontSize.body
    static let detailSize = Theme.FontSize.small
    static let detailLineHeight: CGFloat = 20

    static let progressInset: CGFloat = 10
    static let unavailablePosterOpacity: Double = 0.5

    static let searchFieldWidth: CGFloat = 200
    static let typeSelectInterval: TimeInterval = 1

    nonisolated static func columnCount(forWidth width: CGFloat) -> Int {
        guard width.isFinite, width > 0 else { return 1 }
        return max(1, Int(((width + columnSpacing) / (minimumTileWidth + columnSpacing)).rounded(.down)))
    }

    struct Grid: Equatable {
        var columns: Int
        var maximumTileWidth: CGFloat
    }

    nonisolated static func grid(forWidth width: CGFloat, projectCount count: Int) -> Grid {
        let fitting = columnCount(forWidth: width)
        guard count <= 3 else { return Grid(columns: fitting, maximumTileWidth: maximumTileWidth) }
        return Grid(columns: min(fitting, max(count, 2)), maximumTileWidth: smallLibraryMaximumTileWidth)
    }

    nonisolated static func posterPixelSize(displayScale: CGFloat) -> Int {
        Int((smallLibraryMaximumTileWidth * max(displayScale, 1) * 4 / 3).rounded(.up))
    }
}
