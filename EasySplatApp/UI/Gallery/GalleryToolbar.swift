import AppKit
import SwiftUI

struct GalleryToolbar: ToolbarContent {
    @ObservedObject var state: GalleryState
    let actions: GalleryActions
    let model: AppModel

    var body: some ToolbarContent {
        GalleryToolbarSpace(.flexible)
        ActiveRunToolbarItem(model: model)
        ToolbarItem(placement: .automatic) {
            GalleryNewSplatButton(action: actions.newSplat)
        }
        if GalleryMetrics.showsSearch(projectCount: model.projectSummaries.count, searchText: state.searchText) {
            GalleryToolbarSpace(.fixed)
            ToolbarItem(placement: .automatic) {
                GalleryFilterMenu()
            }
            ToolbarItem(placement: .automatic) {
                GallerySearchField(text: $state.searchText, focusRequest: state.findRequest)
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
    @Binding var text: String
    let focusRequest: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = "Search"
        field.setAccessibilityLabel("Search projects")
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchFieldDidSendAction(_:))
        context.coordinator.focusRequest = focusRequest
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            field.window?.makeFirstResponder(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var focusRequest = 0

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }

        @objc func searchFieldDidSendAction(_ sender: NSSearchField) {
            text.wrappedValue = sender.stringValue
        }
    }
}
