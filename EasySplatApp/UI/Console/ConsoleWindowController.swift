import AppKit
import Combine
import SwiftUI

// the few AppModel facts the Console shows, so run progress publishes don't re-render it
@MainActor
final class ConsoleSourceModel: ObservableObject {
    @Published private(set) var isRunActive = false
    @Published private(set) var isRunInBackground = false
    @Published private(set) var currentProjectURL: URL?
    @Published private(set) var phase: ProcessingPhase?
    private var subscriptions: [AnyCancellable] = []

    init(model: AppModel) {
        model.$activeTask
            .map {
                if case .running = $0 { return true }
                return false
            }
            .removeDuplicates()
            .sink { [weak self] in self?.isRunActive = $0 }
            .store(in: &subscriptions)
        model.$activeTask
            .map { task in
                switch task {
                case .running(let session):
                    if case .background = session.placement { return true }
                    return false
                case .failedBackgroundRun:
                    return true
                case .idle, .openingPreviousResult:
                    return false
                }
            }
            .removeDuplicates()
            .sink { [weak self] in self?.isRunInBackground = $0 }
            .store(in: &subscriptions)
        model.$currentProjectURL
            .removeDuplicates()
            .sink { [weak self] in self?.currentProjectURL = $0 }
            .store(in: &subscriptions)
        model.$runActivity
            .map { $0.stage.map(ProcessingPhase.forStage) }
            .removeDuplicates()
            .sink { [weak self] in self?.phase = $0 }
            .store(in: &subscriptions)
    }

    func disconnect() {
        subscriptions.removeAll()
    }
}

@MainActor
final class ConsoleWindowController: NSWindowController, NSWindowDelegate {
    nonisolated static let frameAutosaveName = "EasySplatConsoleWindow"
    nonisolated static let defaultContentSize = NSSize(width: 760, height: 480)
    nonisolated static let minimumContentSize = NSSize(width: 520, height: 320)

    private(set) static var shared: ConsoleWindowController?

    nonisolated static let findRequested = Notification.Name("EasySplatConsoleFindRequested")

    private let model: AppModel
    private var source: ConsoleSourceModel?

    static func show(for model: AppModel) {
        let controller = shared ?? ConsoleWindowController(model: model)
        shared = controller
        controller.installContentIfNeeded()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    init(model: AppModel) {
        self.model = model
        let source = ConsoleSourceModel(model: model)
        self.source = source
        let window = Self.makeWindow(contentViewController: Self.makeHostingController(model: model, source: source))
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    private static func makeHostingController(model: AppModel, source: ConsoleSourceModel) -> NSViewController {
        let hosting = NSHostingController(
            rootView: ConsoleView(source: source, app: model, store: model.consoleLog)
        )
        hosting.sceneBridgingOptions = [.title, .toolbars]
        return hosting
    }

    // a closed Console keeps no view graph or styled text; the store still has every line for the reopen
    private func installContentIfNeeded() {
        guard let window, window.contentViewController == nil else { return }
        let source = ConsoleSourceModel(model: model)
        self.source = source
        let frame = window.frame
        window.contentViewController = Self.makeHostingController(model: model, source: source)
        window.setFrame(frame, display: false)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window else { return }
        source?.disconnect()
        source = nil
        let frame = window.frame
        window.contentViewController = nil
        if window.frame != frame { window.setFrame(frame, display: false) }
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
        // opens over a full-screen main window instead of switching Spaces away from the run
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        if !window.setFrameUsingName(frameAutosaveName) {
            window.center()
        }
        WindowFit.fit(window)
        window.setFrameAutosaveName(frameAutosaveName)
        return window
    }
}
