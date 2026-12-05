import CoreGraphics

struct ContactSheetLayout: Equatable {
    struct Row: Equatable {
        let items: Range<Int>
        let height: CGFloat
        let widths: [CGFloat]
    }

    struct Metrics: Equatable {
        var gap: CGFloat
        var minHeight: CGFloat
        var idealHeight: CGFloat
        var maxHeight: CGFloat
    }

    let rows: [Row]

    func totalHeight(gap: CGFloat) -> CGFloat {
        guard !rows.isEmpty else { return 0 }
        return rows.reduce(0) { $0 + $1.height } + gap * CGFloat(rows.count - 1)
    }

    func frames(gap: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for row in rows {
            var x: CGFloat = 0
            for width in row.widths {
                frames.append(CGRect(x: x, y: y, width: width, height: row.height))
                x += width + gap
            }
            y += row.height + gap
        }
        return frames
    }

    static func justified(
        aspectRatios: [CGFloat],
        width: CGFloat,
        metrics: Metrics
    ) -> [Row] {
        let ratios = aspectRatios.map(clampedRatio)
        let count = ratios.count
        guard count > 0, width > 0 else { return [] }

        var prefix = [CGFloat](repeating: 0, count: count + 1)
        for index in 0..<count { prefix[index + 1] = prefix[index] + ratios[index] }

        func naturalHeight(_ start: Int, _ end: Int) -> CGFloat? {
            let available = width - metrics.gap * CGFloat(end - start - 1)
            guard available > 0 else { return nil }
            return available / (prefix[end] - prefix[start])
        }

        if let single = naturalHeight(0, count), single > metrics.maxHeight {
            return [Row(
                items: 0..<count,
                height: metrics.maxHeight,
                widths: ratios.map { $0 * metrics.maxHeight }
            )]
        }

        var cost = [CGFloat](repeating: .infinity, count: count + 1)
        var breakBefore = [Int](repeating: 0, count: count + 1)
        cost[0] = 0
        for end in 1...count {
            for start in max(0, end - maxItemsPerRow)..<end where cost[start].isFinite {
                guard let height = naturalHeight(start, end) else { continue }
                let total = cost[start] + penalty(height, metrics: metrics)
                if total < cost[end] {
                    cost[end] = total
                    breakBefore[end] = start
                }
            }
        }

        var ranges: [Range<Int>] = []
        var end = count
        while end > 0 {
            let start = breakBefore[end]
            ranges.append(start..<end)
            end = start
        }
        return ranges.reversed().map { range in
            row(range, ratios: ratios, width: width, metrics: metrics)
        }
    }

    private static let maxItemsPerRow = 48

    private static func clampedRatio(_ ratio: CGFloat) -> CGFloat {
        guard ratio.isFinite, ratio > 0 else { return 4.0 / 3.0 }
        return min(max(ratio, 0.25), 6)
    }

    private static func penalty(_ height: CGFloat, metrics: Metrics) -> CGFloat {
        let distance = height - metrics.idealHeight
        var value = distance * distance
        if height < metrics.minHeight {
            let excess = metrics.minHeight - height
            value += 1_000 * excess * excess + 10_000
        } else if height > metrics.maxHeight {
            let excess = height - metrics.maxHeight
            value += 1_000 * excess * excess + 10_000
        }
        return value
    }

    private static func row(
        _ range: Range<Int>,
        ratios: [CGFloat],
        width: CGFloat,
        metrics: Metrics
    ) -> Row {
        let slice = ratios[range]
        let available = width - metrics.gap * CGFloat(range.count - 1)
        let sum = slice.reduce(0, +)
        let natural = available / sum
        let height = min(max(natural, metrics.minHeight), metrics.maxHeight)
        var widths = slice.map { available * $0 / sum }
        if let last = widths.indices.last {
            widths[last] = available - widths.dropLast().reduce(0, +)
        }
        return Row(items: range, height: height, widths: widths)
    }
}
