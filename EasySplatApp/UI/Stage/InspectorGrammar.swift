import SwiftUI

struct InspectorColumn<Content: View>: View {
    let identifier: String
    @ViewBuilder let content: Content

    init(identifier: String, @ViewBuilder content: () -> Content) {
        self.identifier = identifier
        self.content = content()
    }

    var body: some View {
        ScrollView {
            InspectorStack { content }
                .controlSize(.small)
                .padding(Theme.Inspector.padding)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .pageScrollEdgeEffect()
        .accessibilityIdentifier(identifier)
    }
}

struct InspectorStack<Content: View>: View {
    @ViewBuilder let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group(subviews: content) { sections in
                ForEach(sections) { section in
                    if section.id != sections.first?.id {
                        InspectorDivider()
                    }
                    section
                }
            }
        }
    }
}

struct InspectorDivider: View {
    var body: some View {
        Divider()
            .padding(.vertical, Theme.Inspector.sectionGap)
            .accessibilityHidden(true)
    }
}

struct InspectorSection<Content: View>: View {
    let title: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Inspector.rowSpacing) {
            if let title {
                Text(title)
                    .inspectorHeaderStyle()
                    .padding(.bottom, Theme.Inspector.titleGap - Theme.Inspector.rowSpacing)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct InspectorRow<Value: View>: View {
    let label: String
    var labelWidth: CGFloat?
    var isControl = false
    // the longest readout the row can show, so it picks one layout for a whole drag
    var widestValue: String?
    @ViewBuilder let value: () -> Value

    init(_ label: String, widestValue: String? = nil, @ViewBuilder value: @escaping () -> Value) {
        self.label = label
        self.widestValue = widestValue
        self.value = value
    }

    static func control(
        _ label: String,
        labelWidth: CGFloat? = nil,
        @ViewBuilder _ control: @escaping () -> Value
    ) -> InspectorRow {
        var row = InspectorRow(label, value: control)
        row.labelWidth = labelWidth
        row.isControl = true
        return row
    }

    var body: some View {
        Group {
            if isControl {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Inspector.rowSpacing) {
                    name
                    value().accessibilityLabel(Text(label))
                }
            } else {
                // a readout never wraps: side by side when the widest one fits, else under its label
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Inspector.rowSpacing) {
                        name
                        ZStack(alignment: .trailing) {
                            if let widestValue {
                                Text(verbatim: widestValue)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .fixedSize()
                                    .hidden()
                                    .accessibilityHidden(true)
                            }
                            readout
                        }
                    }
                    VStack(alignment: .leading, spacing: Theme.Inspector.sliderGap) {
                        name
                        readout
                    }
                }
            }
        }
        .font(.system(size: Theme.Inspector.fontSize))
        .frame(minHeight: Theme.Inspector.rowMinHeight)
        .accessibilityElement(children: isControl ? .contain : .combine)
    }

    private var readout: some View {
        value()
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private var name: some View {
        let text = Text(label)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .accessibilityHidden(isControl)
        if let labelWidth {
            text.frame(width: labelWidth, alignment: .leading)
        } else {
            text.fixedSize().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension View {
    func inspectorHeaderStyle() -> some View {
        font(.system(size: Theme.Inspector.fontSize, weight: .semibold))
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
    }
}
