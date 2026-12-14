import SwiftUI

struct ReportContent {
    let report: ProjectReport

    var sentence: String? { ReportSummary.sentence(report) }

    var histogram: ProjectReport.Histogram? {
        guard let histogram = report.geometry?.histogram,
              histogram.counts.reduce(0, +) + histogram.overflowCount > 0 else { return nil }
        return histogram
    }

    var training: ProjectReport.Training? {
        guard let training = report.training, ReportTrainingCurves.hasCurve(training) else { return nil }
        return training
    }

    var unplaced: ProjectReport.Registration? {
        guard let registration = report.registration,
              registration.frames.contains(where: { !$0.isRegistered }) else { return nil }
        return registration
    }

    var timing: ProjectReport.Timing? {
        guard let timing = report.timing, timing.totalSeconds > 0, !timing.phases.isEmpty else { return nil }
        return timing
    }

    var heldOutViews: [ProjectReport.HeldOutView] { report.training?.heldOut?.views ?? [] }

    var settings: [ReportDefinition] { ReportDefinition.settings(report) }
    var provenance: [ReportDefinition] { ReportDefinition.provenance(report) }

    var hasCharts: Bool { histogram != nil || training != nil }
    var hasTables: Bool { !heldOutViews.isEmpty || !settings.isEmpty || !provenance.isEmpty }
    var hasDetails: Bool { hasCharts || hasTables }
}

struct ReportLede: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    let content: ReportContent
    let coverage: CoverageRing?

    var body: some View {
        HStack(alignment: .top, spacing: grid.gutter) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(content.report.title)
                        .font(.system(size: grid.type(ReportMetrics.titleSize), weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(content.report.title)
                        .accessibilityAddTraits(.isHeader)
                    if let created = content.report.identity.createdAt {
                        Text(ReportFormat.date(created))
                            .font(.system(size: grid.type(ReportMetrics.bodySize)))
                            .foregroundStyle(palette.secondary)
                    }
                }
                if let sentence = content.sentence {
                    Text(sentence)
                        .font(.system(size: grid.type(ReportMetrics.ledeSize)))
                        .foregroundStyle(palette.ink)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(sentence)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let coverage {
                VStack(spacing: 6) {
                    CoverageDial(ring: coverage, diameter: grid.type(ReportMetrics.dialDiameter), ink: palette.ink)
                    if let caption = coverage.caption {
                        Text(caption)
                            .font(.report(grid.type(ReportMetrics.captionSize)))
                            .foregroundStyle(palette.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: grid.span(2))
                .padding(.top, 4)
            }
        }
        .frame(width: grid.width, alignment: .leading)
    }
}

struct ReportPhaseLine: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    let timing: ProjectReport.Timing

    var body: some View {
        let phases = ReportFormat.phaseDurations(timing)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: grid.type(ReportMetrics.phaseSpacing)) {
                ForEach(phases, id: \.self) { Text($0).fixedSize() }
            }
            Text(phases.joined(separator: ", "))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.report(grid.type(ReportMetrics.bodySize)))
        .monospacedDigit()
        .foregroundStyle(palette.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(timing.phases.map {
            "\(ReportFormat.phaseTitle($0.name)), \(ReportFormat.spokenDuration($0.seconds))"
        }.joined(separator: "; "))
    }
}

struct ReportDetails: View {
    let content: ReportContent
    var isInteractive = true

    var body: some View {
        VStack(alignment: .leading, spacing: ReportMetrics.sectionSpacing) {
            histogram
            training
            if !content.heldOutViews.isEmpty { heldOut(content.heldOutViews) }
            settings
        }
    }

    @ViewBuilder
    var histogram: some View {
        if let histogram = content.histogram {
            ReportSection("Reprojection Error") {
                ReportResidualHistogram(
                    histogram: histogram,
                    median: content.report.geometry?.medianResidualPixels,
                    isInteractive: isInteractive
                )
            }
        }
    }

    @ViewBuilder
    var training: some View {
        if let training = content.training {
            ReportSection("Training") {
                ReportTrainingCurves(training: training, isInteractive: isInteractive)
            }
        }
    }

    func heldOut(_ views: [ProjectReport.HeldOutView]) -> some View {
        ReportSection("Held-Out Views (PSNR, dB)") {
            ReportHeldOutTable(views: views)
        }
    }

    @ViewBuilder
    var settings: some View {
        if !content.settings.isEmpty || !content.provenance.isEmpty {
            ReportSection("Settings and Provenance") {
                ReportDefinitionTables(settings: content.settings, provenance: content.provenance)
            }
        }
    }
}

struct ReportHeldOutTable: View {
    @Environment(\.reportPalette) private var palette
    @Environment(\.reportGrid) private var grid
    let views: [ProjectReport.HeldOutView]

    static let perRow = 3

    var body: some View {
        let rows = stride(from: 0, to: views.count, by: Self.perRow).map {
            Array(views[$0..<min($0 + Self.perRow, views.count)])
        }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: grid.gutter, verticalSpacing: 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, view in
                        cell(view).frame(width: grid.span(4), alignment: .leading)
                    }
                }
            }
        }
        .frame(width: grid.width, alignment: .leading)
    }

    private func cell(_ view: ProjectReport.HeldOutView) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(view.name)
                .font(.system(size: grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text(ReportFormat.decibels(view.psnr))
                .font(.report(grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.ink)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(view.name), \(ReportFormat.decibels(view.psnr)) decibels")
    }
}
