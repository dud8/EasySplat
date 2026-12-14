import Charts
import SwiftUI

enum ReportChartMath {
    struct Bin: Identifiable, Equatable {
        var index: Int
        var lower: Double
        var upper: Double
        var count: Int
        var isOverflow: Bool
        var id: Int { index }
        var center: Double { (lower + upper) / 2 }
    }

    static func bins(_ histogram: ProjectReport.Histogram) -> [Bin] {
        let width = histogram.binWidthPixels
        var bins = histogram.counts.enumerated().map { index, count in
            Bin(index: index, lower: Double(index) * width, upper: Double(index + 1) * width, count: count, isOverflow: false)
        }
        bins.append(Bin(
            index: histogram.counts.count,
            lower: histogram.upperBoundPixels,
            upper: histogram.upperBoundPixels + width,
            count: histogram.overflowCount,
            isOverflow: true
        ))
        return bins
    }

    static func bin(at pixels: Double, in bins: [Bin]) -> Bin? {
        guard pixels >= 0 else { return nil }
        return bins.first { pixels >= $0.lower && pixels < $0.upper } ?? (pixels >= (bins.last?.lower ?? .infinity) ? bins.last : nil)
    }

    static func countTicks(maximum: Int) -> [Int] {
        guard maximum > 0 else { return [0] }
        let magnitude = Int(pow(10, floor(log10(Double(maximum)))))
        let top = [5, 2, 1].map { $0 * magnitude }.first { $0 <= maximum } ?? magnitude
        if top >= 2, top % 2 == 0 { return [0, top / 2, top] }
        return [0, top]
    }

    static func iterationTicks(limit: Int) -> [Int] {
        guard limit > 0 else { return [0] }
        return limit % 2 == 0 ? [0, limit / 2, limit] : [0, limit]
    }

    static func histogramSummary(_ histogram: ProjectReport.Histogram, median: Double?, locale: Locale = .current) -> String {
        let total = histogram.counts.reduce(0, +) + histogram.overflowCount
        var parts: [String] = []
        if let median { parts.append("Median \(ReportFormat.pixels(median, locale: locale)) px") }
        parts.append("\(ReportFormat.count(total, locale: locale)) observations")
        return parts.joined(separator: "   ")
    }

    static func binReadout(_ bin: Bin, locale: Locale = .current) -> String {
        let range = bin.isOverflow
            ? "\(ReportFormat.pixels(bin.lower, locale: locale))+ px"
            : "\(ReportFormat.pixels(bin.lower, locale: locale))–\(ReportFormat.pixels(bin.upper, locale: locale)) px"
        return "\(range)   \(ReportFormat.count(bin.count, locale: locale))"
    }

    static func sampleReadout(_ sample: ProjectReport.Sample, locale: Locale = .current) -> String {
        var parts = ["Iteration \(ReportFormat.count(sample.iteration, locale: locale))"]
        if let loss = sample.loss { parts.append("loss \(ReportFormat.loss(loss, locale: locale))") }
        parts.append("\(ReportFormat.count(sample.splatCount, locale: locale)) splats")
        return parts.joined(separator: "   ")
    }

    static func trainingSummary(_ training: ProjectReport.Training, locale: Locale = .current) -> String {
        var parts: [String] = []
        if let loss = training.finalLoss { parts.append("Final loss \(ReportFormat.loss(loss, locale: locale))") }
        if let splats = training.finalSplatCount ?? training.series?.last?.splatCount {
            parts.append("\(ReportFormat.count(splats, locale: locale)) splats")
        }
        return parts.joined(separator: "   ")
    }

    static func axisLoss(_ value: Double, locale: Locale = .current) -> String {
        value.formatted(.number.precision(.significantDigits(3)).locale(locale))
    }

    static func axisCount(_ value: Int, locale: Locale = .current) -> String {
        guard value >= 10_000 else { return ReportFormat.count(value, locale: locale) }
        let scale = value >= 1_000_000 ? 1_000_000.0 : 1_000.0
        let amount = Double(value) / scale
        return amount.formatted(.number.precision(.fractionLength(0...(amount >= 100 ? 0 : 1))).locale(locale))
            + (scale == 1_000 ? "k" : "M")
    }

    static let logScaleRatio: Double = 3

    static func lossAxis(_ losses: [Double]) -> (low: Double, high: Double, isLog: Bool)? {
        let positive = losses.filter { $0.isFinite && $0 > 0 }
        guard let low = positive.min(), let high = positive.max() else { return nil }
        guard high > low else { return (low * 0.9, high * 1.1, false) }
        if high / low > logScaleRatio {
            return (low / 1.05, high * 1.05, true)
        }
        let margin = (high - low) * 0.05
        return (max(low - margin, low * 0.5), high + margin, false)
    }

    static func plottedResets(_ resets: [Int], limit: Int) -> [Int] {
        Array(Set(resets.filter { $0 > 0 && $0 <= limit })).sorted()
    }

    static func trainingSummary(_ training: ProjectReport.Training, resetCount: Int, locale: Locale = .current) -> String {
        let summary = trainingSummary(training, locale: locale)
        guard resetCount > 0 else { return summary }
        let resets = resetCount == 1 ? "1 opacity reset" : "\(resetCount) opacity resets"
        return summary.isEmpty ? resets.prefix(1).uppercased() + resets.dropFirst() : summary + "   " + resets
    }

    /// `samples` are in iteration order.
    static func nearest(to iteration: Double, in samples: [ProjectReport.Sample]) -> ProjectReport.Sample? {
        guard !samples.isEmpty else { return nil }
        var low = 0, high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if Double(samples[mid].iteration) < iteration { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return samples[0] }
        guard low < samples.count else { return samples[samples.count - 1] }
        let before = samples[low - 1], after = samples[low]
        return iteration - Double(before.iteration) <= Double(after.iteration) - iteration ? before : after
    }
}

private extension ReportPalette {
    static let printAxisLineWidth: CGFloat = 0.75

    // print has no pixels to snap to
    func axisLineWidth(displayScale: CGFloat) -> CGFloat {
        isPrint ? Self.printAxisLineWidth : Theme.Stroke.hairline(displayScale: displayScale)
    }
}

private struct ChartReadout: View {
    @Environment(\.reportGrid) private var grid
    @Environment(\.reportPalette) private var palette
    let text: String

    var body: some View {
        Text(text)
            .font(.report(grid.type(ReportMetrics.captionSize)))
            .foregroundStyle(palette.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AxisLabel: View {
    @Environment(\.reportGrid) private var grid
    @Environment(\.reportPalette) private var palette
    let text: String
    var width: CGFloat?
    var alignment: Alignment = .trailing

    var body: some View {
        Text(text)
            .font(.report(grid.type(ReportMetrics.axisSize)))
            .foregroundStyle(palette.secondary)
            .lineLimit(1)
            .fixedSize()
            .frame(width: width, alignment: alignment)
    }
}

private struct ChartHoverOverlay: View {
    let isInteractive: Bool
    let proxy: ChartProxy
    let onHoverX: (Double?) -> Void

    var body: some View {
        if isInteractive {
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let location) = phase, let plot = proxy.plotFrame else {
                            onHoverX(nil)
                            return
                        }
                        onHoverX(proxy.value(atX: location.x - geometry[plot].origin.x))
                    }
            }
        }
    }
}

struct ReportResidualHistogram: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    @Environment(\.displayScale) private var displayScale
    let histogram: ProjectReport.Histogram
    let median: Double?
    var isInteractive = true

    @State private var hovered: ReportChartMath.Bin?

    private var bins: [ReportChartMath.Bin] { ReportChartMath.bins(histogram) }

    var body: some View {
        let bins = bins
        let maximum = bins.map(\.count).max() ?? 0
        let ticks = ReportChartMath.countTicks(maximum: maximum)
        let top = Double(max(maximum, ticks.last ?? 0)) * 1.16
        let gap = histogram.binWidthPixels * 0.08
        VStack(alignment: .leading, spacing: 6) {
            Chart {
                ForEach(bins) { bin in
                    RectangleMark(
                        xStart: .value("Error", bin.lower + gap),
                        xEnd: .value("Error", bin.upper - gap),
                        yStart: .value("Observations", 0),
                        yEnd: .value("Observations", bin.count)
                    )
                    .foregroundStyle(hovered == bin ? palette.ink : palette.neutral)
                }
                RuleMark(y: .value("Observations", 0))
                    .foregroundStyle(palette.rule)
                    .lineStyle(StrokeStyle(lineWidth: palette.axisLineWidth(displayScale: displayScale)))
                if let median {
                    RuleMark(x: .value("Median", min(median, bins.last?.center ?? median)), yStart: .value("Observations", 0), yEnd: .value("Observations", top))
                        .foregroundStyle(palette.mark)
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .annotation(position: median > histogram.upperBoundPixels / 2 ? .leading : .trailing, alignment: .top, spacing: 4) {
                            Text("median \(ReportFormat.pixels(median)) px")
                                .font(.report(grid.type(ReportMetrics.axisSize), weight: .medium))
                                .foregroundStyle(palette.mark)
                        }
                }
            }
            .chartXScale(domain: 0...(histogram.upperBoundPixels + histogram.binWidthPixels * 2.5))
            .chartYScale(domain: 0...max(top, 1))
            .chartXAxis {
                AxisMarks(values: xTicks) { value in
                    AxisTick(length: 3, stroke: StrokeStyle(lineWidth: palette.axisLineWidth(displayScale: displayScale)))
                        .foregroundStyle(palette.rule)
                    let bin = value.as(Double.self) ?? 0
                    AxisValueLabel(anchor: bin > histogram.upperBoundPixels ? .topTrailing : bin == 0 ? .topLeading : .top) {
                        AxisLabel(text: xLabel(bin))
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: ticks) { value in
                    AxisValueLabel(horizontalSpacing: 6) {
                        AxisLabel(text: ReportChartMath.axisCount(value.as(Int.self) ?? 0), width: grid.chartAxisWidth - 6)
                    }
                }
            }
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                ChartHoverOverlay(isInteractive: isInteractive, proxy: proxy) { pixels in
                    let next = pixels.flatMap { ReportChartMath.bin(at: $0, in: bins) }
                    if next?.index != hovered?.index { hovered = next }
                }
            }
            .frame(height: ReportMetrics.chartHeight - 32)
            .accessibilityLabel("Reprojection error")
            .accessibilityValue(accessibilitySummary)
            ChartReadout(text: hovered.map { ReportChartMath.binReadout($0) }
                ?? ReportChartMath.histogramSummary(histogram, median: median))
                .padding(.leading, grid.chartAxisWidth)
        }
    }

    private var xTicks: [Double] {
        let whole = Int(histogram.upperBoundPixels.rounded(.down))
        return (0..<whole).map(Double.init) + [histogram.upperBoundPixels + histogram.binWidthPixels / 2]
    }

    private func xLabel(_ value: Double) -> String {
        value > histogram.upperBoundPixels
            ? "\(Int(histogram.upperBoundPixels))+ px"
            : "\(Int(value.rounded()))"
    }

    private var accessibilitySummary: String {
        let total = histogram.counts.reduce(0, +) + histogram.overflowCount
        var parts: [String] = []
        if let median { parts.append("median \(ReportFormat.pixels(median)) pixels") }
        parts.append("\(ReportFormat.count(total)) observations")
        parts.append("\(ReportFormat.count(histogram.overflowCount)) beyond \(Int(histogram.upperBoundPixels)) pixels")
        return parts.joined(separator: ", ")
    }
}

struct ReportTrainingCurves: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    @Environment(\.displayScale) private var displayScale
    let training: ProjectReport.Training
    var isInteractive = true

    @State private var hovered: ProjectReport.Sample?

    static let stripHeight: CGFloat = 34

    private nonisolated static func hasFinitePositiveLoss(_ sample: ProjectReport.Sample) -> Bool {
        guard let loss = sample.loss else { return false }
        return loss.isFinite && loss > 0
    }

    nonisolated static func hasCurve(_ training: ProjectReport.Training) -> Bool {
        (training.series?.filter(hasFinitePositiveLoss).count ?? 0) >= 2
    }

    private var samples: [ProjectReport.Sample] { training.series ?? [] }
    private var lossSamples: [ProjectReport.Sample] {
        samples.filter(Self.hasFinitePositiveLoss)
    }

    private var limit: Int {
        max(training.iterationLimit ?? 0, samples.last?.iteration ?? 0, 1)
    }

    private var resets: [Int] {
        ReportChartMath.plottedResets(training.opacityResets ?? [], limit: limit)
    }

    var body: some View {
        let axis = ReportChartMath.lossAxis(lossSamples.compactMap(\.loss)) ?? (0, 1, false)
        let maximum = samples.map(\.splatCount).max() ?? 0
        VStack(alignment: .leading, spacing: 6) {
            VStack(spacing: 10) {
                HStack(spacing: 0) {
                    edgeLabels(
                        top: ReportChartMath.axisLoss(axis.high),
                        name: "Loss",
                        bottom: ReportChartMath.axisLoss(axis.low)
                    )
                    lossChart(axis)
                }
                HStack(alignment: .top, spacing: 0) {
                    edgeLabels(top: ReportChartMath.axisCount(maximum), name: "Splats", bottom: nil)
                        .frame(height: Self.stripHeight)
                    splatStrip(maximum: maximum)
                }
            }
            .frame(height: ReportMetrics.chartHeight)
            ChartReadout(text: hovered.map { ReportChartMath.sampleReadout($0) }
                ?? ReportChartMath.trainingSummary(training, resetCount: resets.count))
                .padding(.leading, grid.chartAxisWidth)
        }
    }

    private func edgeLabels(top: String, name: String, bottom: String?) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            AxisLabel(text: top)
            Spacer(minLength: 2)
            Text(name)
                .font(.system(size: grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 2)
            if let bottom { AxisLabel(text: bottom) }
        }
        .padding(.trailing, 6)
        .frame(width: grid.chartAxisWidth, alignment: .trailing)
        .accessibilityHidden(true)
    }

    private func lossChart(_ axis: (low: Double, high: Double, isLog: Bool)) -> some View {
        Chart {
            ForEach(resets, id: \.self) { reset in
                RuleMark(x: .value("Iteration", reset))
                    .foregroundStyle(palette.tertiary)
                    .lineStyle(StrokeStyle(lineWidth: 0.75))
                    .annotation(position: .top, alignment: reset > limit / 2 ? .trailing : .leading, spacing: 2) {
                        Text("reset")
                            .font(.system(size: grid.type(ReportMetrics.axisSize)))
                            .foregroundStyle(palette.secondary)
                            .fixedSize()
                    }
            }
            ForEach(lossSamples, id: \.iteration) { sample in
                LineMark(x: .value("Iteration", sample.iteration), y: .value("Loss", sample.loss ?? axis.low))
                    .foregroundStyle(palette.mark)
                    .lineStyle(StrokeStyle(lineWidth: 1.25, lineJoin: .round))
                    .interpolationMethod(.linear)
            }
            if let hovered {
                RuleMark(x: .value("Iteration", hovered.iteration))
                    .foregroundStyle(palette.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 0.5))
            }
        }
        .chartXScale(domain: 0...limit)
        .chartYScale(domain: axis.low...max(axis.high, axis.low * 1.0001), type: axis.isLog ? .log : .linear)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            ChartHoverOverlay(isInteractive: isInteractive, proxy: proxy) { value in
                hover(at: value)
            }
        }
        .padding(.top, resets.isEmpty ? 0 : 14)
        .accessibilityLabel("Training loss")
        .accessibilityValue(lossSummary)
    }

    private func splatStrip(maximum: Int) -> some View {
        Chart {
            ForEach(samples, id: \.iteration) { sample in
                LineMark(x: .value("Iteration", sample.iteration), y: .value("Splats", sample.splatCount))
                    .foregroundStyle(palette.neutral)
                    .lineStyle(StrokeStyle(lineWidth: 1, lineJoin: .round))
                    .interpolationMethod(.stepEnd)
            }
            RuleMark(y: .value("Splats", 0))
                .foregroundStyle(palette.rule)
                .lineStyle(StrokeStyle(lineWidth: palette.axisLineWidth(displayScale: displayScale)))
            if let hovered {
                RuleMark(x: .value("Iteration", hovered.iteration))
                    .foregroundStyle(palette.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 0.5))
            }
        }
        .chartXScale(domain: 0...limit)
        .chartYScale(domain: 0...max(Double(maximum), 1))
        .chartXAxis {
            AxisMarks(values: ReportChartMath.iterationTicks(limit: limit)) { value in
                AxisTick(length: 3, stroke: StrokeStyle(lineWidth: palette.axisLineWidth(displayScale: displayScale)))
                    .foregroundStyle(palette.rule)
                AxisValueLabel(anchor: anchor(for: value.as(Int.self) ?? 0)) {
                    AxisLabel(text: ReportFormat.count(value.as(Int.self) ?? 0))
                }
            }
        }
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            ChartHoverOverlay(isInteractive: isInteractive, proxy: proxy) { value in
                hover(at: value)
            }
        }
        .frame(height: Self.stripHeight + 18)
        .accessibilityLabel("Splat count")
        .accessibilityValue("\(ReportFormat.count(samples.last?.splatCount ?? 0)) at the end, \(ReportFormat.count(maximum)) at most")
    }

    private func hover(at iteration: Double?) {
        let next = iteration.flatMap { ReportChartMath.nearest(to: $0, in: samples) }
        if next?.iteration != hovered?.iteration { hovered = next }
    }

    private func anchor(for iteration: Int) -> UnitPoint {
        if iteration == 0 { return .topLeading }
        if iteration == limit { return .topTrailing }
        return .top
    }

    private var lossSummary: String {
        guard let last = lossSamples.last, let loss = last.loss else { return "" }
        var text = "\(ReportFormat.loss(loss)) at iteration \(ReportFormat.count(last.iteration))"
        if !resets.isEmpty {
            text += ", \(resets.count) opacity \(resets.count == 1 ? "reset" : "resets") marked"
        }
        return text
    }
}
