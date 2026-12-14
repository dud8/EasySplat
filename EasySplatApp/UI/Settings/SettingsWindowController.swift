import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSWindowController {
    nonisolated static let frameAutosaveName = "EasySplatSettingsWindow"
    nonisolated static let contentWidth: CGFloat = 480

    enum Pane: String, CaseIterable {
        case general
        case viewer

        var title: String {
            switch self {
            case .general: "General"
            case .viewer: "Viewer"
            }
        }

        var symbolName: String {
            switch self {
            case .general: "gearshape"
            case .viewer: "cube"
            }
        }
    }

    private(set) static var shared: SettingsWindowController?

    static func show(for model: AppModel, preferences: AppPreferences = .shared) {
        let controller = shared ?? SettingsWindowController(model: model, preferences: preferences)
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    let tabs: SettingsTabViewController

    init(model: AppModel, preferences: AppPreferences) {
        tabs = SettingsTabViewController()
        for pane in Pane.allCases {
            let content: AnyView = switch pane {
            case .general: AnyView(GeneralSettingsPane(model: model, preferences: preferences))
            case .viewer: AnyView(ViewerSettingsPane(preferences: preferences))
            }
            let hosting = NSHostingController(rootView: content)
            hosting.sizingOptions = [.preferredContentSize]
            hosting.title = pane.title
            let item = NSTabViewItem(viewController: hosting)
            item.identifier = pane.rawValue
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: pane.title)
            tabs.addTabViewItem(item)
        }
        let window = SettingsWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        super.init(window: window)
        tabs.fitWindowToSelectedPane(animated: false)
        let size = window.frame.size
        if window.setFrameUsingName(Self.frameAutosaveName) {
            let top = window.frame.maxY
            window.setFrame(
                NSRect(x: window.frame.minX, y: top - size.height, width: size.width, height: size.height),
                display: false
            )
        } else {
            window.center()
        }
        WindowFit.fit(window)
        window.setFrameAutosaveName(Self.frameAutosaveName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}

@MainActor
final class SettingsTabViewController: NSTabViewController {
    override init(nibName: NSNib.Name?, bundle: Bundle?) {
        super.init(nibName: nibName, bundle: bundle)
        tabStyle = .toolbar
        transitionOptions = [.allowUserInteraction]
        canPropagateSelectedChildViewControllerTitle = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        fitWindowToSelectedPane(animated: view.window?.isVisible == true)
    }

    func fitWindowToSelectedPane(animated: Bool) {
        guard let window = view.window,
              let pane = tabViewItems[safe: selectedTabViewItemIndex]?.viewController else { return }
        let height = Self.paneHeight(for: pane.view)
        let contentRect = NSRect(x: 0, y: 0, width: SettingsWindowController.contentWidth, height: height)
        var frame = window.frameRect(forContentRect: contentRect)
        frame.origin.x = window.frame.minX
        frame.origin.y = window.frame.maxY - frame.height
        if let visible = WindowFit.visibleFrame(for: window) {
            frame = WindowFit.fitted(frame, in: visible)
        }
        window.setFrame(frame, display: true, animate: animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    static func paneHeight(for view: NSView) -> CGFloat {
        view.layoutSubtreeIfNeeded()
        return ceil(view.fittingSize.height)
    }
}

private final class SettingsWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
