import SwiftUI

struct PressFeedbackButtonStyle: ButtonStyle {
    nonisolated static let pressedOpacity: Double = 0.6

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed
        configuration.label
            .animation(Theme.Motion.state(.pressing(isPressed))) {
                $0.opacity(isPressed ? Self.pressedOpacity : 1)
            }
    }
}

extension ButtonStyle where Self == PressFeedbackButtonStyle {
    static var pressFeedback: PressFeedbackButtonStyle { PressFeedbackButtonStyle() }
}

extension View {
    func onPress(alongsideTaps: Bool = false, _ action: @escaping () -> Void) -> some View {
        modifier(PressAction(alongsideTaps: alongsideTaps, action: action))
    }
}

private struct PressAction: ViewModifier {
    let alongsideTaps: Bool
    let action: () -> Void
    @State private var isDown = false

    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard !isDown else { return }
                isDown = true
                action()
            }
            .onEnded { _ in isDown = false }
    }

    func body(content: Content) -> some View {
        if alongsideTaps {
            content.simultaneousGesture(press)
        } else {
            content.gesture(press)
        }
    }
}
