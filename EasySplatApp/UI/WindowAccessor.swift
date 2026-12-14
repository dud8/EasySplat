import SwiftUI
import AppKit

extension AppModel {
    func finishWindowEdits(in window: NSWindow?) -> Bool {
        if let window, let editor = window.firstResponder as? NSText, editor.isFieldEditor {
            let previousFailure = actionFailure
            guard window.makeFirstResponder(nil),
                  actionFailure == nil || actionFailure == previousFailure else { return false }
        }
        return flushPendingNotesSave()
    }
}

// takes the model as a plain value: an environment object would call updateNSView on every model publish
struct WindowAccessor: NSViewRepresentable {
    let model: AppModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> WindowTrackingView {
        let view = WindowTrackingView()
        let coordinator = context.coordinator
        view.onMoveToWindow = { [weak coordinator] window in coordinator?.attach(to: window) }
        return view
    }

    func updateNSView(_ nsView: WindowTrackingView, context: Context) {}

    final class WindowTrackingView: NSView {
        var onMoveToWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onMoveToWindow?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        private weak var model: AppModel?
        private weak var window: NSWindow?

        init(model: AppModel) {
            self.model = model
        }

        func attach(to window: NSWindow?) {
            guard let window else { return }
            guard self.window !== window else { return }
            self.window?.delegate = nil
            self.window = window
            window.delegate = self
            if window.frameAutosaveName.isEmpty {
                window.setFrameAutosaveName(AppDelegate.mainWindowFrameAutosaveName)
            }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard let model else { return true }

            if model.consumeWindowCloseBypass(for: sender) {
                return true
            }

            guard model.finishWindowEdits(in: sender) else { return false }

            return model.requestExit(.closeWindow, window: sender) == .terminateNow
        }
    }
}
