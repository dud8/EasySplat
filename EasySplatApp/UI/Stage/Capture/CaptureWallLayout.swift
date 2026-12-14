import CoreGraphics

struct CaptureWallLayout: Equatable {
    struct Input: Equatable {
        var videoCount = 0
        var photoRatios: [CGFloat] = []
        var hasDataset = false

        var blockCount: Int {
            videoCount + (photoRatios.isEmpty ? 0 : 1) + (hasDataset ? 1 : 0)
        }
    }

    struct Metrics: Equatable {
        var blockSpacing: CGFloat
        var captionSpacing: CGFloat
        var captionHeight: CGFloat
        var fillFraction: CGFloat
        var smallestFittingScale: CGFloat
        var filmstripHeight: CGFloat
        var filmstripMaxHeight: CGFloat
        var filmstripSplitMinHeight: CGFloat
        var filmstripSplitMaxHeight: CGFloat
        var filmstripMaxRows: Int
        var stripGap: CGFloat
        var sheet: ContactSheetLayout.Metrics
        var sheetLargestRowHeight: CGFloat
        var datasetRowHeight: CGFloat
        var datasetMaxRowHeight: CGFloat
    }

    var videoRowHeight: CGFloat
    var videoRows: Int
    var datasetRowHeight: CGFloat
    var sheet: ContactSheetLayout
    var height: CGFloat
    var fits: Bool

    /// `planner` hands back `plan(input:scale:width:metrics:)` for the same input and width, so a caller can memoize it
    static func make(
        input: Input,
        width: CGFloat,
        height: CGFloat,
        metrics: Metrics,
        planner: ((CGFloat) -> CaptureWallLayout)? = nil
    ) -> CaptureWallLayout {
        func planned(_ scale: CGFloat) -> CaptureWallLayout {
            planner?(scale) ?? plan(input: input, scale: scale, width: width, metrics: metrics)
        }
        let compact = planned(1)
        guard width > 0, height > 0, input.blockCount > 0 else { return compact }

        guard compact.height <= height else {
            // height falls with scale, so when the smallest scale overflows no scale between fits
            let smallest = planned(metrics.smallestFittingScale)
            if smallest.height <= height {
                var scale: CGFloat = 1 - 0.025
                while scale >= metrics.smallestFittingScale - 0.0001 {
                    var candidate = planned(scale)
                    if candidate.height <= height {
                        candidate.fits = true
                        return candidate
                    }
                    scale -= 0.025
                }
            }
            let crowding = crowdedSheetScale(photoCount: input.photoRatios.count)
            guard crowding < 1 else { return compact }
            var crowded = compact
            crowded.sheet = crowding == metrics.smallestFittingScale
                ? smallest.sheet
                : planned(crowding).sheet
            crowded.height += crowded.sheet.totalHeight(gap: metrics.sheet.gap) - compact.sheet.totalHeight(gap: metrics.sheet.gap)
            return crowded
        }

        let target = max(height * metrics.fillFraction, compact.height)
        if input.blockCount == 1, input.videoCount == 1 {
            return loneVideo(target: target, width: width, metrics: metrics)
        }

        var best = compact
        var scale: CGFloat = 1
        while scale <= maximumScale(metrics) + 0.0001 {
            let candidate = planned(scale)
            if candidate.height <= target, candidate.height > best.height {
                best = candidate
            }
            scale += 0.025
        }
        best.fits = true
        return best
    }

    static func crowdedSheetScale(photoCount: Int) -> CGFloat {
        let excess = CGFloat(max(0, photoCount - 40)) / 110
        return max(0.75, 1 - 0.25 * min(1, excess))
    }

    private static func maximumScale(_ metrics: Metrics) -> CGFloat {
        max(
            metrics.sheetLargestRowHeight / metrics.sheet.maxHeight,
            metrics.filmstripMaxHeight / metrics.filmstripHeight,
            metrics.datasetMaxRowHeight / metrics.datasetRowHeight
        )
    }

    private static func loneVideo(target: CGFloat, width: CGFloat, metrics: Metrics) -> CaptureWallLayout {
        let caption = metrics.captionSpacing + metrics.captionHeight
        var rows = 1
        var rowHeight = min(max(target - caption, metrics.filmstripHeight), metrics.filmstripMaxHeight)
        for count in stride(from: metrics.filmstripMaxRows, through: 2, by: -1) {
            let split = (target - caption - metrics.stripGap * CGFloat(count - 1)) / CGFloat(count)
            if split >= metrics.filmstripSplitMinHeight {
                rows = count
                rowHeight = min(split, metrics.filmstripSplitMaxHeight)
                break
            }
        }
        let strip = rowHeight * CGFloat(rows) + metrics.stripGap * CGFloat(rows - 1)
        return CaptureWallLayout(
            videoRowHeight: rowHeight,
            videoRows: rows,
            datasetRowHeight: metrics.datasetRowHeight,
            sheet: ContactSheetLayout(rows: []),
            height: strip + caption,
            fits: true
        )
    }

    static func plan(input: Input, scale: CGFloat, width: CGFloat, metrics: Metrics) -> CaptureWallLayout {
        let videoHeight = min(metrics.filmstripHeight * scale, max(metrics.filmstripMaxHeight, metrics.filmstripHeight))
        let datasetHeight = min(metrics.datasetRowHeight * scale, max(metrics.datasetMaxRowHeight, metrics.datasetRowHeight))
        let sheetMetrics = scaledSheetMetrics(metrics, scale: scale)
        let sheet = ContactSheetLayout(
            rows: ContactSheetLayout.justified(aspectRatios: input.photoRatios, width: width, metrics: sheetMetrics)
        )

        var total = CGFloat(input.videoCount) * videoHeight
        if !input.photoRatios.isEmpty { total += sheet.totalHeight(gap: sheetMetrics.gap) }
        if input.hasDataset { total += datasetHeight * 2 + metrics.stripGap }
        let captioned = input.videoCount + (input.hasDataset ? 1 : 0)
        total += CGFloat(captioned) * (metrics.captionSpacing + metrics.captionHeight)
        if input.blockCount > 1 {
            total += CGFloat(input.blockCount - 1) * metrics.blockSpacing
        }
        return CaptureWallLayout(
            videoRowHeight: videoHeight,
            videoRows: 1,
            datasetRowHeight: datasetHeight,
            sheet: sheet,
            height: total,
            fits: false
        )
    }

    private static func scaledSheetMetrics(_ metrics: Metrics, scale: CGFloat) -> ContactSheetLayout.Metrics {
        let base = metrics.sheet
        let cap = max(metrics.sheetLargestRowHeight, base.maxHeight)
        return ContactSheetLayout.Metrics(
            gap: base.gap,
            minHeight: min(base.minHeight * scale, cap),
            idealHeight: min(base.idealHeight * scale, cap),
            maxHeight: min(base.maxHeight * scale, cap)
        )
    }
}

extension CaptureWallLayout.Metrics {
    static let standard = CaptureWallLayout.Metrics(
        blockSpacing: Theme.Capture.blockSpacing,
        captionSpacing: Theme.Capture.captionSpacing,
        captionHeight: Theme.Capture.captionLineHeight,
        fillFraction: Theme.Capture.wallFillFraction,
        smallestFittingScale: Theme.Capture.smallestFittingScale,
        filmstripHeight: Theme.Capture.filmstripHeight,
        filmstripMaxHeight: Theme.Capture.filmstripMaxHeight,
        filmstripSplitMinHeight: Theme.Capture.filmstripSplitMinHeight,
        filmstripSplitMaxHeight: Theme.Capture.filmstripSplitMaxHeight,
        filmstripMaxRows: Theme.Capture.filmstripMaxRows,
        stripGap: Theme.Strip.gap,
        sheet: ContactSheetLayout.Metrics(
            gap: Theme.Capture.tileGap,
            minHeight: Theme.Capture.sheetMinRowHeight,
            idealHeight: Theme.Capture.sheetIdealRowHeight,
            maxHeight: Theme.Capture.sheetMaxRowHeight
        ),
        sheetLargestRowHeight: Theme.Capture.sheetLargestRowHeight,
        datasetRowHeight: Theme.Capture.datasetRowHeight,
        datasetMaxRowHeight: Theme.Capture.datasetMaxRowHeight
    )
}
