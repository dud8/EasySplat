import Foundation
import SwiftUI

enum StageInspectorMetrics {
    static let minimumWidth = Theme.Inspector.minimumWidth
    static let idealWidth = Theme.Inspector.idealWidth
    static let maximumWidth = Theme.Inspector.maximumWidth
}

@MainActor
final class StageInspectorState: ObservableObject {
    nonisolated static let resultPreferenceKey = "EasySplatResultInspectorShown"

    @Published private(set) var isAvailable = false
    @Published private(set) var isPresented = false

    var toggleTitle: String { isPresented ? "Hide Inspector" : "Show Inspector" }

    func setAvailable(_ available: Bool) {
        guard available != isAvailable else { return }
        isAvailable = available
        let shown = available && rememberedVisibility
        if isPresented != shown { isPresented = shown }
    }

    // without remember it shows or hides for now and leaves what the next project opens with
    func setPresented(_ shown: Bool, remember: Bool = true) {
        guard isAvailable else { return }
        if remember { UserDefaults.standard.set(shown, forKey: Self.resultPreferenceKey) }
        if isPresented != shown { isPresented = shown }
    }

    func toggle() {
        setPresented(!isPresented)
    }

    var rememberedVisibility: Bool {
        UserDefaults.standard.object(forKey: Self.resultPreferenceKey) as? Bool ?? false
    }
}

struct ToolbarTrailingMargin: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
    }
}

struct StageInspectorToggle: View {
    @EnvironmentObject private var inspector: StageInspectorState
    var identifier = "stage.inspector"

    var body: some View {
        Button {
            inspector.toggle()
        } label: {
            Label("Inspector", systemImage: "rectangle.trailingthird.inset.filled")
        }
        .disabled(!inspector.isAvailable)
        .help("\(inspector.toggleTitle) (⌃⌘I)")
        .accessibilityIdentifier(identifier)
    }
}
