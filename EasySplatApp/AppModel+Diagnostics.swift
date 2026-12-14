import AppKit
import EasySplatCore
import Foundation

// one technical-details copy at a time; a second click while the first sanitizes is dropped
@MainActor
private enum TechnicalDetailsCopy {
    static var isRunning = false
}

extension AppModel {
    // sanitizing a 20k-line log is a dozen regex passes, so it runs off the main thread and the
    // confirmation follows it
    func copyTechnicalDetails(
        _ text: String,
        projectURL: URL?,
        pasteboard: NSPasteboard = .general,
        confirmation: @escaping @MainActor (String) -> Bool = AppModel.confirmTechnicalDetailsCopy
    ) {
        guard !TechnicalDetailsCopy.isRunning else { return }
        TechnicalDetailsCopy.isRunning = true
        Task { @MainActor in
            let sanitized = await Task.detached(priority: .userInitiated) {
                ProjectDiagnosticBundle.sanitizeForSharing(text, projectURL: projectURL)
            }.value
            defer { TechnicalDetailsCopy.isRunning = false }
            guard confirmation(sanitized) else { return }
            pasteboard.clearContents()
            pasteboard.setString(sanitized, forType: .string)
        }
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
            guard let self else { return }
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
            let requestedNotes = includeNotesCheckbox.state == .on
            do {
                let selected = try SelectedExportDestination(destination)
                let payload = await Task.detached(priority: .userInitiated) {
                    ProjectDiagnosticBundle.build(
                        projectURL: projectURL, hardwareLine: hardwareLine, includeNotes: requestedNotes
                    )
                }.value
                guard let finalText = payload else {
                    self.actionFailure = ActionFailurePresentation(
                        title: "Couldn’t prepare diagnostics",
                        message: "Check the project files and try again."
                    )
                    return
                }
                guard AppModel.confirmDiagnosticSave(finalText) else { return }
                let expectation = selected.expectation
                try await publishExport(to: selected) { workspace in
                    let file = workspace.file(named: "diagnostics.md")
                    try Data(finalText.utf8).write(to: file, options: .withoutOverwriting)
                    return file
                } publish: { file, url in
                    try ExportFilePublisher.publish(file, to: url, expecting: expectation)
                }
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
        // a fixed file-name stamp: Gregorian, Western digits, whatever the user's calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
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
