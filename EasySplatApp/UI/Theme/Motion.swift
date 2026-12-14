import SwiftUI

extension Theme {
    enum Motion {
        enum Kind: CaseIterable, Sendable {
            case reveal
            case dissolve
            case travel
            case settle
        }

        nonisolated static let revealDuration: TimeInterval = 0.25
        nonisolated static let dissolveDuration: TimeInterval = 0.18
        nonisolated static let travelDuration: TimeInterval = 0.3
        nonisolated static let settleDuration: TimeInterval = 0.45
        nonisolated static let arrivalThreshold: TimeInterval = 0.03

        struct Timing: Equatable, Sendable {
            var curve: Curve
            var duration: TimeInterval

            var animation: Animation { curve.animation(duration: duration) }
        }

        nonisolated static func timing(_ kind: Kind, reduceMotion: Bool) -> Timing? {
            switch kind {
            case .dissolve:
                Timing(curve: .easeOut, duration: dissolveDuration)
            case .reveal:
                reduceMotion ? nil : Timing(curve: .smooth, duration: revealDuration)
            case .travel:
                reduceMotion ? nil : Timing(curve: .leavesAtOnce, duration: travelDuration)
            case .settle:
                reduceMotion ? nil : Timing(curve: .easeInOut, duration: settleDuration)
            }
        }

        static func animation(_ kind: Kind, reduceMotion: Bool) -> Animation? {
            timing(kind, reduceMotion: reduceMotion)?.animation
        }

        enum StateChange: CaseIterable, Sendable {
            case press
            case release
            case hoverIn
            case hoverOut

            static func pressing(_ isDown: Bool) -> Self { isDown ? .press : .release }
            static func hovering(_ isInside: Bool) -> Self { isInside ? .hoverIn : .hoverOut }
        }

        nonisolated static let releaseDuration: TimeInterval = 0.15
        nonisolated static let hoverInDuration: TimeInterval = 0.1
        nonisolated static let hoverOutDuration: TimeInterval = 0.2

        nonisolated static func stateTiming(_ change: StateChange, reduceMotion: Bool) -> Timing? {
            switch change {
            case .press: nil
            case .release: Timing(curve: .easeOut, duration: releaseDuration)
            case .hoverIn: Timing(curve: .easeOut, duration: hoverInDuration)
            case .hoverOut: Timing(curve: .easeOut, duration: hoverOutDuration)
            }
        }

        static func state(_ change: StateChange) -> Animation? {
            stateTiming(change, reduceMotion: false)?.animation
        }

        static var dissolve: Animation { Curve.easeOut.animation(duration: dissolveDuration) }

        static func revealTransition(edge: Edge, reduceMotion: Bool) -> AnyTransition {
            reduceMotion ? AnyTransition.opacity.animation(dissolve) : .move(edge: edge)
        }

        static func revealedRowTransition(reduceMotion: Bool) -> AnyTransition {
            reduceMotion ? AnyTransition.opacity.animation(dissolve) : .opacity
        }

        nonisolated static func arrivalTiming(after elapsed: TimeInterval) -> Timing? {
            elapsed < arrivalThreshold ? nil : timing(.dissolve, reduceMotion: false)
        }

        static func arrival(after elapsed: TimeInterval) -> Animation? {
            arrivalTiming(after: elapsed)?.animation
        }

        nonisolated static let progressSampleInterval: TimeInterval = 1
        nonisolated static let progressFillMinimumStepPixels: CGFloat = 2

        // a step under two pixels lands at once; animating it would redraw for a second to move nothing
        nonisolated static func progressFillTiming(
            advancing: Bool,
            reduceMotion: Bool,
            stepPixels: CGFloat = .infinity
        ) -> TimeInterval? {
            guard advancing, !reduceMotion, stepPixels >= progressFillMinimumStepPixels else { return nil }
            return progressSampleInterval
        }

        static func progressFill(advancing: Bool, reduceMotion: Bool, stepPixels: CGFloat = .infinity) -> Animation? {
            progressFillTiming(advancing: advancing, reduceMotion: reduceMotion, stepPixels: stepPixels)
                .map { .linear(duration: $0) }
        }

        nonisolated static let indeterminateSweepPeriod: Double = 2.4
        nonisolated static let indeterminateSweepBandShare: CGFloat = 0.25

        struct CameraMove: Equatable, Sendable {
            var curve: Curve
            var duration: TimeInterval

            static let answer = CameraMove(curve: .leavesAtOnce, duration: travelDuration)
            static let settle = CameraMove(curve: .easeInOut, duration: settleDuration)
        }

        enum Curve: Equatable, Sendable {
            case easeOut
            case easeInOut
            case leavesAtOnce
            case smooth

            nonisolated var controlPoints: (x1: Double, y1: Double, x2: Double, y2: Double)? {
                switch self {
                case .easeOut: (0, 0, 0.58, 1)
                case .easeInOut: (0.42, 0, 0.58, 1)
                case .leavesAtOnce: (0.215, 0.61, 0.355, 1)
                case .smooth: nil
                }
            }

            func animation(duration: TimeInterval) -> Animation {
                switch self {
                case .easeOut: .easeOut(duration: duration)
                case .easeInOut: .easeInOut(duration: duration)
                case .smooth: .smooth(duration: duration)
                case .leavesAtOnce:
                    .timingCurve(0.215, 0.61, 0.355, 1, duration: duration)
                }
            }

            nonisolated func progress(_ t: Double) -> Double {
                let t = min(max(t, 0), 1)
                guard t > 0, t < 1 else { return t }
                guard let p = controlPoints else {
                    let omega = 2 * Double.pi
                    let raw = { (s: Double) in 1 - (1 + omega * s) * exp(-omega * s) }
                    return raw(t) / raw(1)
                }
                return Self.bezier(t, p.x1, p.y1, p.x2, p.y2)
            }

            private nonisolated static func bezier(_ x: Double, _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> Double {
                func coordinate(_ s: Double, _ a: Double, _ b: Double) -> Double {
                    let u = 1 - s
                    return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
                }
                func slope(_ s: Double, _ a: Double, _ b: Double) -> Double {
                    let u = 1 - s
                    return 3 * u * u * a + 6 * u * s * (b - a) + 3 * s * s * (1 - b)
                }
                var s = x
                for _ in 0..<8 {
                    let error = coordinate(s, x1, x2) - x
                    let d = slope(s, x1, x2)
                    guard abs(error) > 1e-7, abs(d) > 1e-6 else { break }
                    s -= error / d
                }
                if abs(coordinate(s, x1, x2) - x) > 1e-5 || s < 0 || s > 1 {
                    var low = 0.0, high = 1.0
                    s = x
                    for _ in 0..<40 {
                        if coordinate(s, x1, x2) < x { low = s } else { high = s }
                        s = (low + high) / 2
                    }
                }
                return coordinate(s, y1, y2)
            }
        }
    }
}

struct MotionMirror<Value: Equatable, Content: View>: View {
    let value: Value
    let animation: Animation?
    @ViewBuilder let content: (Value) -> Content
    @State private var shown: Value?

    var body: some View {
        content(shown ?? value)
            .onChange(of: value, initial: true) { old, new in
                withAnimation(old == new ? nil : animation) { shown = new }
            }
    }
}
