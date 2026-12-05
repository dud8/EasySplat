import SwiftUI

enum WallHandoff {
    static let endScale: CGFloat = 0.6

    static func animation(reduceMotion: Bool) -> Animation? {
        Theme.Motion.animation(.settle, reduceMotion: reduceMotion)
    }

    static func wallTransition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return AnyTransition.opacity.animation(Theme.Motion.dissolve) }
        return .asymmetric(
            insertion: .opacity,
            removal: .modifier(
                active: WallCollapse(progress: 1, endScale: endScale),
                identity: WallCollapse(progress: 0, endScale: endScale)
            )
        )
    }

    static func groundTransition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? AnyTransition.opacity.animation(Theme.Motion.dissolve) : .opacity
    }
}

struct WallCollapse: ViewModifier, Animatable {
    var progress: Double
    let endScale: CGFloat

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    private var opacity: Double {
        let start = 0.2
        let t = min(max((progress - start) / (1 - start), 0), 1)
        return 1 - t * t * (3 - 2 * t)
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(1 - (1 - endScale) * progress, anchor: .bottom)
            .opacity(opacity)
    }
}
