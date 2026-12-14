import AppKit
import SwiftUI

struct ReportGrid: Equatable {
    var width: CGFloat
    var gutter: CGFloat
    var typeScale: CGFloat = 1

    static let columns = 12
    static let screen = ReportGrid(width: 544, gutter: 16)
    static let screenMargin = Theme.Sheet.margin
    static let printMargin: CGFloat = 48

    static func print(pageWidth: CGFloat) -> ReportGrid {
        ReportGrid(width: pageWidth - printMargin * 2, gutter: 12, typeScale: 0.82)
    }

    var column: CGFloat { (width - gutter * CGFloat(Self.columns - 1)) / CGFloat(Self.columns) }
    var chartAxisWidth: CGFloat { column + gutter }

    func type(_ size: CGFloat) -> CGFloat {
        (size * typeScale * 2).rounded() / 2
    }

    func span(_ columns: Int) -> CGFloat {
        column * CGFloat(columns) + gutter * CGFloat(max(columns - 1, 0))
    }

    func span(_ columns: Double) -> CGFloat {
        column * CGFloat(columns) + gutter * CGFloat(max(columns - 1, 0))
    }
}

struct ReportPalette {
    var ink: Color
    var secondary: Color
    var tertiary: Color
    var rule: Color
    var neutral: Color
    var mark: Color
    var isPrint: Bool

    static let screen = ReportPalette(
        ink: .primary,
        secondary: .secondary,
        tertiary: Color(nsColor: .tertiaryLabelColor),
        rule: Color.primary.opacity(0.25),
        neutral: Color.primary.opacity(0.42),
        mark: .accentColor,
        isPrint: false
    )

    static let print = ReportPalette(
        ink: Color(white: 0.08),
        secondary: Color(white: 0.36),
        tertiary: Color(white: 0.52),
        rule: Color(white: 0.55),
        neutral: Color(white: 0.66),
        mark: Color(red: 0x12 / 255, green: 0x5E / 255, blue: 0xA8 / 255),
        isPrint: true
    )

    func adjusted(for contrast: ColorSchemeContrast) -> ReportPalette {
        guard contrast == .increased, !isPrint else { return self }
        var palette = self
        palette.rule = Color.primary.opacity(0.6)
        palette.neutral = Color.primary.opacity(0.65)
        palette.tertiary = .secondary
        return palette
    }
}

private struct ReportPaletteKey: EnvironmentKey {
    static let defaultValue = ReportPalette.screen
}

private struct ReportGridKey: EnvironmentKey {
    static let defaultValue = ReportGrid.screen
}

extension EnvironmentValues {
    var reportPalette: ReportPalette {
        get { self[ReportPaletteKey.self] }
        set { self[ReportPaletteKey.self] = newValue }
    }

    var reportGrid: ReportGrid {
        get { self[ReportGridKey.self] }
        set { self[ReportGridKey.self] = newValue }
    }
}

enum ReportMetrics {
    static let sectionSpacing: CGFloat = 24
    static let headerToContent: CGFloat = 8
    static let phaseSpacing: CGFloat = 20
    static let chartHeight: CGFloat = 160
    static let titleSize = Theme.FontSize.title
    static let ledeSize = Theme.FontSize.lede
    static let axisSize: CGFloat = 10
    static let captionSize = Theme.FontSize.caption
    static let bodySize = Theme.FontSize.small
    static let dialDiameter: CGFloat = 64
    static let copiedDuration: Duration = .milliseconds(1500)
}

extension Font {
    static func report(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

struct ReportSectionTitle: View {
    @Environment(\.reportGrid) private var grid
    @Environment(\.reportPalette) private var palette
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: grid.type(ReportMetrics.bodySize), weight: .semibold))
            .foregroundStyle(palette.ink)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ReportSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ReportMetrics.headerToContent) {
            ReportSectionTitle(title)
            content()
        }
    }
}

enum ReportPasteboard {
    @discardableResult
    static func copy(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
