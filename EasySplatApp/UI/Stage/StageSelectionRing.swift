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
    @Environment(\.colorSchemeContrast) private var contrast

    static let inactiveOpacity: Double = 0.5

    private var outset: CGFloat {
        switch placement {
        case .edge: 1
        case .inside: 0
        case .outside: width + 1
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius + outset, style: .continuous)
                .strokeBorder(Color.white.opacity(isActive ? 1 : Self.inactiveOpacity), lineWidth: width)
            // a dark keyline inside the white keeps the ring readable on white photos
            if placement != .outside {
                RoundedRectangle(cornerRadius: max(0, cornerRadius + outset - width), style: .continuous)
                    .strokeBorder(Color.black.opacity(keylineOpacity), lineWidth: keylineWidth)
                    .padding(width)
            }
        }
        .padding(-outset)
        .allowsHitTesting(false)
    }

    private var keylineWidth: CGFloat {
        contrast == .increased ? Theme.Capture.selectionKeylineWidthIncreased : Theme.Capture.selectionKeylineWidth
    }

    private var keylineOpacity: Double {
        contrast == .increased ? Theme.Capture.selectionKeylineOpacityIncreased : Theme.Capture.selectionKeylineOpacity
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
