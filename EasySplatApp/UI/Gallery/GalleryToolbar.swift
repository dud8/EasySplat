import AppKit
import SwiftUI

struct GalleryToolbar: ToolbarContent {
    let state: GalleryState
    let actions: GalleryActions
    let model: AppModel
    // a value, so the toolbar rebuilds only when search visibility flips rather than on every keystroke
    let showsSearch: Bool

    var body: some ToolbarContent {
        GalleryToolbarSpace(.flexible)
        ActiveRunToolbarItem(model: model)
        ToolbarItem(placement: .automatic) {
            GalleryNewSplatButton(action: actions.newSplat)
        }
        if showsSearch {
            GalleryToolbarSpace(.fixed)
            ToolbarItem(placement: .automatic) {
                GalleryFilterMenu()
            }
            ToolbarItem(placement: .automatic) {
                GallerySearchField(state: state)
                    .frame(width: GalleryMetrics.searchFieldWidth)
            }
        }
        ToolbarTrailingMargin()
    }
}

private struct GalleryToolbarSpace: ToolbarContent {
    enum Kind { case flexible, fixed }
    let kind: Kind

    init(_ kind: Kind) { self.kind = kind }

    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(kind == .flexible ? .flexible : .fixed, placement: .automatic)
        }
    }
}

private struct GalleryNewSplatButton: View {
    let action: @MainActor () -> Void
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            action()
        } label: {
            Label("New Splat", systemImage: "plus")
        }
        .disabled(model.isNavigationLocked)
        .help("New Splat (⌘N)")
        .accessibilityIdentifier("gallery.newSplat")
    }
}

private struct GalleryFilterMenu: View {
    @AppStorage(GalleryView.filterStorageKey) private var filterRawValue = ProjectListFilter.all.rawValue
    @AppStorage(GalleryView.sortStorageKey) private var sortRawValue = ProjectListSort.lastActivityNewest.rawValue

    private var filter: ProjectListFilter {
        ProjectListFilter(rawValue: filterRawValue) ?? .all
    }

    private var sort: ProjectListSort {
        ProjectListSort(rawValue: sortRawValue) ?? .lastActivityNewest
    }

    var body: some View {
        Menu {
            Picker("Show", selection: Binding(
                get: { filter },
                set: { filterRawValue = $0.rawValue }
            )) {
                ForEach(ProjectListFilter.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.inline)

            Picker("Sort By", selection: Binding(
                get: { sort },
                set: { sortRawValue = $0.rawValue }
            )) {
                ForEach(ProjectListSort.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(
                "Filter and Sort",
                systemImage: filter == .all
                    ? "line.3.horizontal.decrease"
                    : "line.3.horizontal.decrease.circle.fill"
            )
            .contentTransition(.symbolEffect(.replace))
        }
        .help(filter == .all ? "Filter and Sort" : "Showing \(filter.displayName)")
        .accessibilityValue("\(filter.displayName), \(sort.displayName)")
        .accessibilityIdentifier("gallery.listOptions")
    }
}

private struct GallerySearchField: NSViewRepresentable {
    @ObservedObject var state: GalleryState

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.setAccessibilityLabel("Search projects")
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchFieldDidSendAction(_:))
        context.coordinator.focusRequest = state.findRequest
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != state.searchText {
            field.stringValue = state.searchText
        }
        if context.coordinator.focusRequest != state.findRequest {
            context.coordinator.focusRequest = state.findRequest
            field.selectText(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let state: GalleryState
        var focusRequest = 0

        init(state: GalleryState) {
            self.state = state
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            let key: KeyEquivalent
            switch command {
            case #selector(NSResponder.moveDown(_:)): key = .downArrow
            case #selector(NSResponder.moveUp(_:)): key = .upArrow
            case #selector(NSResponder.insertNewline(_:)): key = .return
            default: return false
            }
            state.searchNavigation.send(key)
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            update(from: field)
        }

        @objc func searchFieldDidSendAction(_ sender: NSSearchField) {
            update(from: sender)
        }

        // half-composed input filters nothing; the change that commits it does
        private func update(from field: NSSearchField) {
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
            if state.searchText != field.stringValue { state.searchText = field.stringValue }
        }
    }
}
