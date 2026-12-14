import SwiftUI

struct ReportDefinitionTables: View {
    @Environment(\.reportGrid) private var grid
    let settings: [ReportDefinition]
    let provenance: [ReportDefinition]

    var body: some View {
        HStack(alignment: .top, spacing: grid.gutter) {
            if !settings.isEmpty {
                ReportDefinitionTable(rows: settings)
                    .frame(width: grid.span(6), alignment: .leading)
            }
            if !provenance.isEmpty {
                ReportDefinitionTable(rows: provenance)
                    .frame(width: grid.span(6), alignment: .leading)
            }
        }
    }
}

struct ReportDefinitionTable: View {
    @Environment(\.reportGrid) private var grid
    let rows: [ReportDefinition]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: grid.gutter, verticalSpacing: 5) {
            ForEach(rows) { row in
                GridRow {
                    ReportDefinitionName(text: row.name)
                        .frame(width: grid.span(2.5), alignment: .leading)
                    ReportDefinitionValue(row: row)
                        .frame(width: grid.span(3.5), alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct ReportDefinitionName: View {
    @Environment(\.reportGrid) private var grid
    @Environment(\.reportPalette) private var palette
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: grid.type(ReportMetrics.captionSize)))
            .foregroundStyle(palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ReportDefinitionValue: View {
    @Environment(\.reportGrid) private var grid
    @Environment(\.reportPalette) private var palette
    let row: ReportDefinition

    @State private var copiedAt: Date?

    var body: some View {
        switch row.style {
        case .text:
            Text(row.value)
                .font(.system(size: grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        case .number:
            Text(row.value)
                .font(.report(grid.type(ReportMetrics.captionSize)))
                .foregroundStyle(palette.ink)
                .textSelection(.enabled)
        case .digest:
            if palette.isPrint {
                Text(row.value)
                    .font(.system(size: grid.type(ReportMetrics.captionSize - 2), design: .monospaced))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Button {
                    guard ReportPasteboard.copy(row.value) else { return }
                    let stamp = Date()
                    copiedAt = stamp
                    Task {
                        try? await Task.sleep(for: ReportMetrics.copiedDuration)
                        if copiedAt == stamp { copiedAt = nil }
                    }
                } label: {
                    Text(copiedAt == nil ? ReportFormat.middleTruncated(row.value) : "Copied")
                        .font(.system(size: grid.type(ReportMetrics.captionSize), design: .monospaced))
                        .foregroundStyle(palette.ink)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressFeedback)
                .animation(Theme.Motion.dissolve, value: copiedAt == nil)
                .help(row.value)
                .accessibilityLabel(row.name)
                .accessibilityValue(row.value)
                .accessibilityHint("Copies the full digest")
            }
        }
    }
}
