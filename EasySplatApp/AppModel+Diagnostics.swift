import AppKit
import EasySplatCore
import Foundation

extension AppModel {
    func copyTechnicalDetails(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        confirmation: @MainActor (String) -> Bool = AppModel.confirmTechnicalDetailsCopy
    ) {
        let sanitized = ProjectDiagnosticBundle.sanitizeForSharing(text, projectURL: currentProjectURL)
        guard confirmation(sanitized) else { return }
        pasteboard.clearContents()
        pasteboard.setString(sanitized, forType: .string)
    }

    func copyDiagnosticBundle(forProjectURL projectURL: URL) {
        actionFailure = nil
        let hardwareLine = AppModel.hardwareSummaryLine()
        Task { @MainActor [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                ProjectDiagnosticBundle.build(projectURL: projectURL, hardwareLine: hardwareLine)
            }.value
            guard let self else { return }
            guard let text else {
                self.actionFailure = ActionFailurePresentation(
                    title: "Couldn’t prepare diagnostics",
                    message: "Check the project files and try again."
                )
                return
            }
            guard AppModel.confirmDiagnosticCopy(text) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    func saveDiagnosticBundle(forProjectURL projectURL: URL, includeNotes: Bool = false) {
        actionFailure = nil
        let hardwareLine = AppModel.hardwareSummaryLine()
        Task { @MainActor [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                ProjectDiagnosticBundle.build(
                    projectURL: projectURL, hardwareLine: hardwareLine, includeNotes: includeNotes
                )
            }.value
            guard let self else { return }
            guard let text else {
                self.actionFailure = ActionFailurePresentation(
                    title: "Couldn’t prepare diagnostics",
                    message: "Check the project files and try again."
                )
                return
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.plainText]
            panel.nameFieldStringValue = AppModel.diagnosticBundleFileName(for: projectURL)
            panel.canCreateDirectories = true

            let includeNotesCheckbox = NSButton(checkboxWithTitle: "Include notes", target: nil, action: nil)
            includeNotesCheckbox.state = includeNotes ? .on : .off
            let accessory = NSStackView(views: [includeNotesCheckbox])
            accessory.orientation = .horizontal
            accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
            accessory.translatesAutoresizingMaskIntoConstraints = false
            panel.accessoryView = accessory

            guard panel.runModal() == .OK, let destination = panel.url else { return }
            let finalText: String
            if includeNotesCheckbox.state == .on, !includeNotes {
                finalText = await Task.detached(priority: .userInitiated) {
                    ProjectDiagnosticBundle.build(
                        projectURL: projectURL, hardwareLine: hardwareLine, includeNotes: true
                    )
                }.value ?? text
            } else {
                finalText = text
            }
            guard AppModel.confirmDiagnosticSave(finalText) else { return }
            do {
                let destinationAccess = SecurityScopedAccess()
                destinationAccess.claim([destination])
                defer { destinationAccess.releaseAll() }
                try finalText.data(using: .utf8)?.write(to: destination, options: [.atomic])
            } catch {
                self.actionFailure = ActionFailurePresentation(
                    title: "Couldn’t save diagnostics",
                    message: error.localizedDescription
                )
            }
        }
    }

    static func diagnosticBundleFileName(for projectURL: URL) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "easysplat-diagnostic-\(formatter.string(from: Date())).md"
    }

    static func confirmDiagnosticCopy(_ text: String) -> Bool {
        confirmDiagnosticPayload(text, message: "Copy these diagnostics?", actionTitle: "Copy")
    }

    static func confirmDiagnosticSave(_ text: String) -> Bool {
        confirmDiagnosticPayload(text, message: "Save these diagnostics?", actionTitle: "Save")
    }

    static func confirmTechnicalDetailsCopy(_ text: String) -> Bool {
        confirmDiagnosticPayload(text, message: "Copy these details?", actionTitle: "Copy")
    }

    private static func confirmDiagnosticPayload(_ text: String, message: String, actionTitle: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = message
        alert.addButton(withTitle: actionTitle)
        alert.addButton(withTitle: "Cancel")

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 280))
        textView.string = text
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.setAccessibilityLabel("Diagnostic preview")

        let scrollView = NSScrollView(frame: textView.frame)
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        alert.accessoryView = scrollView

        return alert.runModal() == .alertFirstButtonReturn
    }

    static func hardwareSummaryLine() -> String {
        let process = ProcessInfo.processInfo
        let memoryGB = Double(process.physicalMemory) / 1_073_741_824.0
        let cpu = process.activeProcessorCount
        let version = process.operatingSystemVersionString
        let arch: String
        #if arch(arm64)
        arch = "arm64"
        #elseif arch(x86_64)
        arch = "x86_64"
        #else
        arch = "unknown"
        #endif
        return String(format: "%@ on %@ (%d cores, %.1f GB RAM)", version, arch, cpu, memoryGB)
    }
}
