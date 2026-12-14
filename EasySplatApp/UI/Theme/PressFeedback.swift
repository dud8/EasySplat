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
    @GestureState private var isDown = false

    private var press: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDown) { _, state, _ in
                state = true
            }
    }

    func body(content: Content) -> some View {
        let base = content.onChange(of: isDown) { _, down in
            if down { action() }
        }
        if alongsideTaps {
            base.simultaneousGesture(press)
        } else {
            base.gesture(press)
        }
    }
}
