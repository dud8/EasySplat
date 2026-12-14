import SwiftUI

extension Theme {
    enum Capture {
        static let wallInset = Theme.Stage.inset
        static let blockSpacing: CGFloat = 24
        static let captionSpacing: CGFloat = 6
        static let captionGap = Theme.Spacing.small
        static let captionSize = Theme.FontSize.body
        static let metadataSize = Theme.FontSize.small
        static let captionLineHeight: CGFloat = 18

        static let filmstripHeight: CGFloat = 96
        static let tileRadius = Theme.Radius.small
        static let tileGap: CGFloat = 4
        static let sheetMinRowHeight: CGFloat = 112
        static let sheetIdealRowHeight: CGFloat = 132
        static let sheetMaxRowHeight: CGFloat = 156
        static let datasetRowHeight: CGFloat = 96

        static let wallFillFraction: CGFloat = 0.92
        static let smallestFittingScale: CGFloat = 0.75
        static let filmstripMaxHeight: CGFloat = 150
        static let sheetLargestRowHeight: CGFloat = 260
        static let datasetMaxRowHeight: CGFloat = 130
        static let filmstripSplitMinHeight: CGFloat = 104
        static let filmstripSplitMaxHeight: CGFloat = 140
        static let filmstripMaxRows = 3
        static let timecodeSize = Theme.FontSize.caption
        static let timecodeInset: CGFloat = 4
        static let timecodeBacking: Double = 0.6
        static let timecodeBackingOpaque: Double = 0.85
        static let timecodePaddingHorizontal: CGFloat = 4
        static let timecodePaddingVertical: CGFloat = 1
        static let trimDimming: Double = 0.65
        static let trimHandleWidth: CGFloat = 8
        static let trimRailWidth: CGFloat = 2
        static let trimHandleHitWidth: CGFloat = 22
        static let trimGripHeight: CGFloat = 14
        static let trimColor = Color(nsColor: .systemYellow)
        static let trimPreviewWidth: CGFloat = 132
        static let trimPreviewPixelSize = 400
        static let trimPreviewSpacing: CGFloat = Theme.Capture.captionSpacing
        static let placeholderDelay: Duration = .milliseconds(200)

        static let selectionWidth: CGFloat = 3
        static let selectionKeylineWidth: CGFloat = 1
        static let selectionKeylineWidthIncreased: CGFloat = 2
        static let selectionKeylineOpacity: Double = 0.5
        static let selectionKeylineOpacityIncreased: Double = 0.7
        static let removeControlSize: CGFloat = 18
        static let removeControlInset: CGFloat = 5
    }
}
