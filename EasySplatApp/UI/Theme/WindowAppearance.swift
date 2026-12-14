import AppKit
import SwiftUI

extension Theme {
    @MainActor
    static var stageAppearance: NSAppearance? {
        NSAppearance(named: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ? .accessibilityHighContrastDarkAqua
            : .darkAqua)
    }
}

@MainActor
final class SystemAppearance: ObservableObject {
    static let shared = SystemAppearance()

    @Published private(set) var appearance: NSAppearance
    private var observation: NSKeyValueObservation?

    var colorScheme: ColorScheme {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    private init() {
        appearance = Self.current
        observation = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.appearance = Self.current }
        }
    }

    private static var current: NSAppearance {
        let names: [NSAppearance.Name] = [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
        ]
        let effective = NSApplication.shared.effectiveAppearance
        return effective.bestMatch(from: names).flatMap(NSAppearance.init(named:)) ?? effective
    }
}

extension View {
    func windowAppearance(_ appearance: NSAppearance?) -> some View {
        background(WindowAppearanceSetter(appearance: appearance))
    }

    func followsSystemAppearance() -> some View {
        modifier(SystemAppearanceFollower())
    }
}

private struct SystemAppearanceFollower: ViewModifier {
    @ObservedObject private var system = SystemAppearance.shared

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, system.colorScheme)
            .windowAppearance(system.appearance)
    }
}

private struct WindowAppearanceSetter: NSViewRepresentable {
    let appearance: NSAppearance?

    func makeNSView(context: Context) -> AppearanceView {
        AppearanceView()
    }

    func updateNSView(_ view: AppearanceView, context: Context) {
        view.appearanceForWindow = appearance
    }

    final class AppearanceView: NSView {
        var appearanceForWindow: NSAppearance? {
            didSet { apply() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            guard let window, window.appearance?.name != appearanceForWindow?.name else { return }
            window.appearance = appearanceForWindow
        }
    }
}
