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

struct WindowAccessor: NSViewRepresentable {
    @EnvironmentObject private var model: AppModel

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Task { @MainActor in
            context.coordinator.attach(to: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor in
            context.coordinator.attach(to: nsView.window)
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

            if model.hasConfirmedExports {
                model.registerExitIntent(.closeWindow, window: sender)
                return false
            }

            if model.isStopping {
                model.registerExitIntent(.closeWindow, window: sender)
                return false
            }

            guard model.hasActiveWork else { return true }

            let decision = model.presentExitConfirmation()
            switch decision {
            case .save:
                model.cancelCurrentProject(deleteProject: false, exitIntent: .closeWindow, window: sender)
            case .delete:
                model.cancelCurrentProject(deleteProject: true, exitIntent: .closeWindow, window: sender)
            case .cancel:
                break
            }
            return false
        }
    }
}
