import AppKit
import SwiftUI

@MainActor
final class ConsoleWindowController: NSWindowController {
    nonisolated static let frameAutosaveName = "EasySplatConsoleWindow"
    nonisolated static let defaultContentSize = NSSize(width: 760, height: 480)
    nonisolated static let minimumContentSize = NSSize(width: 520, height: 320)

    private(set) static var shared: ConsoleWindowController?

    nonisolated static let findRequested = Notification.Name("EasySplatConsoleFindRequested")

    static func show(for model: AppModel) {
        let controller = shared ?? ConsoleWindowController(model: model)
        shared = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    init(model: AppModel) {
        let hosting = NSHostingController(
            rootView: ConsoleView(model: model, store: model.consoleLog)
        )
        hosting.sceneBridgingOptions = [.title, .toolbars]
        let window = Self.makeWindow(contentViewController: hosting)
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    static func makeWindow(contentViewController: NSViewController) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = contentViewController
        window.title = "Console"
        window.contentMinSize = minimumContentSize
        window.setContentSize(defaultContentSize)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        if !window.setFrameUsingName(frameAutosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(frameAutosaveName)
        return window
    }
}
