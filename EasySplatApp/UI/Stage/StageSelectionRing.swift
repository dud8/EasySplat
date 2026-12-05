import SwiftUI

struct StageSelectionRing: View {
    enum Placement {
        case edge
        case inside
        case outside
    }

    var width: CGFloat = Theme.Capture.selectionWidth
    var cornerRadius: CGFloat = Theme.Radius.small
    var placement: Placement = .edge
    @Environment(\.stageSelectionIsActive) private var isActive

    static let inactiveOpacity: Double = 0.5

    private var outset: CGFloat {
        switch placement {
        case .edge: 1
        case .inside: 0
        case .outside: width + 1
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius + outset, style: .continuous)
            .strokeBorder(Color.white.opacity(isActive ? 1 : Self.inactiveOpacity), lineWidth: width)
            .padding(-outset)
            .allowsHitTesting(false)
    }
}

extension EnvironmentValues {
    @Entry var stageSelectionIsActive = true
}

extension View {
    func stageSelectionFocus(isFocused: Bool, hasSelection: Bool) -> some View {
        modifier(StageSelectionFocus(isFocused: isFocused, hasSelection: hasSelection))
    }
}

private struct StageSelectionFocus: ViewModifier {
    let isFocused: Bool
    let hasSelection: Bool
    @Environment(\.appearsActive) private var appearsActive

    func body(content: Content) -> some View {
        content
            .focusEffectDisabled(hasSelection || !NSApplication.shared.isFullKeyboardAccessEnabled)
            .environment(\.stageSelectionIsActive, isFocused && appearsActive)
    }
}
