import AppKit
import EasySplatCore
import SwiftUI

struct StageToolbar: ToolbarContent {
    @ObservedObject var model: AppModel
    @ObservedObject var shell: WindowShellState

    nonisolated static func namesDraft(hasProject: Bool, isNewCapture: Bool, hasInput: Bool) -> Bool {
        !hasProject && isNewCapture && hasInput
    }

    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) {
                StageTitle(model: model, shell: shell)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.flexible)
        } else {
            ToolbarItem(placement: .navigation) {
                StageTitle(model: model, shell: shell)
            }
        }
        ActiveRunToolbarItem(model: model)
    }
}

struct ActiveRunToolbarItem: ToolbarContent {
    @ObservedObject var model: AppModel

    var body: some ToolbarContent {
        if model.isRunOffStage {
            ToolbarItem(placement: .automatic) {
                ActiveRunToolbarButton(model: model)
            }
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .automatic)
            }
        }
    }
}

// HACK: keep mounted & hidden in gallery or toggling flashes a weird orphaned Liquid Glass pill
struct StageBackToolbarItem: ToolbarContent {
    @ObservedObject var model: AppModel

    private var isShown: Bool { model.workspaceRoute == .stage || model.hasPendingInputs }

    var body: some ToolbarContent {
        if !model.projectSummaries.isEmpty || (model.workspaceRoute == .gallery && model.hasPendingInputs) {
            if #available(macOS 26.0, *) {
                item.sharedBackgroundVisibility(isShown ? .automatic : .hidden)
            } else {
                item
            }
        }
    }

    private var item: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            StageBackButton(model: model)
                .opacity(isShown ? 1 : 0)
                .allowsHitTesting(isShown)
                .accessibilityHidden(!isShown)
                .transaction { $0.animation = nil }
        }
    }
}

private struct StageBackButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let forward = model.workspaceRoute == .gallery
        let title = forward ? "Return to Capture" : "Projects"
        Button {
            if forward { model.returnToCapture() } else { model.showGallery() }
        } label: {
            Label(title, systemImage: forward ? "chevron.forward" : "chevron.backward")
                .labelStyle(.iconOnly)
        }
        .disabled(forward ? !model.canReturnToCapture : !model.canShowGallery)
        .help(forward ? "Return to Capture (⌘])" : model.galleryRefusal ?? "Projects (⌘[)")
        .accessibilityLabel(title)
        .accessibilityIdentifier(forward ? "gallery.returnToCapture" : "stage.projects")
    }
}

private struct StageTitle: View {
    private struct RenameSession {
        var url: URL
        var title: String
        var project: ProjectReference?
        var draft: String
    }

    @ObservedObject var model: AppModel
    @ObservedObject var shell: WindowShellState
    @State private var renameSession: RenameSession?
    @State private var isEditingName = false

    private var renameDraftBinding: Binding<String> {
        Binding(
            get: { renameSession?.draft ?? "" },
            set: { next in
                if renameSession != nil { renameSession?.draft = next }
            }
        )
    }

    private var renameRefusal: String? {
        model.currentProjectURL.flatMap(model.projectMutationRefusal(for:))
    }

    private var canRename: Bool {
        model.currentProjectURL != nil && renameRefusal == nil
    }

    private var namesDraft: Bool {
        StageToolbar.namesDraft(
            hasProject: model.currentProjectURL != nil,
            isNewCapture: model.viewState == .home,
            hasInput: model.hasPendingInputs
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Spacing.tight) {
                if namesDraft {
                    StageDraftTitleField(model: model)
                } else if let renaming = renameSession, renaming.url == model.currentProjectURL {
                    StageRenameField(title: renaming.title, draft: renameDraftBinding) { name in
                        endRename(name, for: renaming.url)
                    }
                    .stageTitleField(text: renaming.draft, isFocused: true)
                    .padding(.leading, StageTitleFieldChrome.horizontalPadding)
                    .onDisappear { endRename(renameSession?.draft, for: renaming.url) }
                } else {
                    titleText
                }
                if model.currentProjectURL != nil || !model.recentProjectsForSwitching.isEmpty {
                    switcher
                        .opacity(isEditingName ? 0 : 1)
                        .allowsHitTesting(!isEditingName)
                        .accessibilityHidden(isEditingName)
                }
            }
            if let subtitle = shell.stageSubtitle, renameSession == nil {
                StageSubtitleText(subtitle: subtitle)
            }
        }
        .accessibilityElement(children: .contain)
        .onPreferenceChange(StageTitleEditingKey.self) { isEditingName = $0 }
        .onChange(of: shell.titleRenameRequest) { beginRename() }
    }

    private var titleText: some View {
        let title = model.stageTitle
        return Text(title)
            .font(.system(size: Theme.FontSize.body, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 320, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { shell.beginRename() }
            .help(title)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityAddTraits(.isHeader)
            .accessibilityAction(named: "Rename") { shell.beginRename() }
            .accessibilityIdentifier("stage.title")
    }

    private var switcher: some View {
        Menu {
            let recent = model.recentProjectsForSwitching
            ForEach(recent, id: \.selectionID) { project in
                Button(project.menuTitle) {
                    model.openProject(project)
                }
                .disabled(!model.canOpenProject(project))
            }
            if !recent.isEmpty {
                Divider()
            }
            Button("Rename") { shell.beginRename() }
                .disabled(!canRename)
                .help(renameRefusal ?? "")
        } label: {
            Label("Switch Project", systemImage: "chevron.down")
                .labelStyle(.iconOnly)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch Project")
        .accessibilityLabel("Switch Project")
        .accessibilityIdentifier("stage.switcher")
    }

    private func beginRename() {
        guard renameSession == nil, let url = model.currentProjectURL else { return }
        guard canRename else {
            if let refusal = renameRefusal {
                model.actionFailure = AppModel.ActionFailurePresentation(
                    title: "Couldn’t rename project",
                    message: refusal
                )
            }
            return
        }
        let title = model.stageTitle
        renameSession = RenameSession(url: url, title: title, project: model.projectReference(at: url), draft: title)
    }

    private func endRename(_ name: String?, for projectURL: URL) {
        guard let editing = renameSession, editing.url == projectURL else { return }
        renameSession = nil
        guard let name, !ProjectListPresentation.renameDraftIsInvalid(draft: name, currentTitle: editing.title) else { return }
        model.renameProject(at: projectURL, to: name, expected: editing.project, replacing: editing.title)
    }
}

// Toolbar items live in a different focus scope from the scene. Start editing
// once the native field joins its window so the next key replaces the title.
private struct StageRenameField: NSViewRepresentable {
    let title: String
    @Binding var draft: String
    let onEnd: (String?) -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field(string: title)
        field.font = StageTitleFieldChrome.font
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = field
        field.placeholderString = "Name"
        field.setAccessibilityLabel("Project name")
        field.setAccessibilityIdentifier("stage.titleField")
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.editor = self
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        var editor: StageRenameField?
        private weak var previousResponder: NSView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, window.attachedSheet == nil, currentEditor() == nil else { return }
                previousResponder = window.firstResponder as? NSView
                selectText(nil)
            }
        }

        override func textDidChange(_ notification: Notification) {
            super.textDidChange(notification)
            editor?.draft = stringValue
        }

        override func textDidEndEditing(_ notification: Notification) {
            let movement = notification.userInfo?[NSText.movementUserInfoKey] as? Int
            super.textDidEndEditing(notification)
            editor?.onEnd(movement == NSTextMovement.cancel.rawValue ? nil : stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            let cancel = command == #selector(NSResponder.cancelOperation(_:))
            guard cancel || command == #selector(NSResponder.insertNewline(_:)),
                  !textView.hasMarkedText() else { return false }
            let name = cancel ? nil : textView.string
            let finish = editor?.onEnd
            editor = nil
            abortEditing()
            if let window, let previousResponder, previousResponder.window === window {
                window.makeFirstResponder(previousResponder)
            }
            finish?(name)
            return true
        }
    }
}

private struct StageSubtitleText: View {
    let subtitle: StageSubtitle

    var body: some View {
        Text(subtitle.text)
            .font(.system(size: Theme.FontSize.caption))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: StageTitleFieldChrome.maximumWidth, alignment: .leading)
            .help(subtitle.help ?? (Self.isTruncated(subtitle.text) ? subtitle.text : ""))
            .accessibilityLabel(subtitle.text)
            .accessibilityHint(subtitle.help ?? "")
            .accessibilityIdentifier("stage.subtitle")
    }

    nonisolated static func isTruncated(_ text: String) -> Bool {
        let font = NSFont.monospacedDigitSystemFont(ofSize: Theme.FontSize.caption, weight: .regular)
        return (text as NSString).size(withAttributes: [.font: font]).width > StageTitleFieldChrome.maximumWidth
    }
}

private struct StageDraftTitleField: View {
    @ObservedObject var model: AppModel
    @FocusState private var isFocused: Bool
    @State private var previousTitle: String?

    var body: some View {
        let suggested = model.suggestedDraftTitle
        TextField(
            "Name",
            text: Binding(
                get: { model.draftTitle ?? "" },
                set: { model.draftTitle = $0.isEmpty ? nil : $0 }
            ),
            prompt: Text(suggested).foregroundStyle(.secondary)
        )
        .stageTitleField(text: model.draftTitle ?? suggested, isFocused: isFocused)
        .focused($isFocused)
        .onSubmit { isFocused = false }
        .onExitCommand {
            guard isFocused else { return }
            model.draftTitle = previousTitle
            isFocused = false
        }
        .onChange(of: isFocused) { _, focused in
            if focused {
                previousTitle = model.draftTitle
            } else {
                model.draftTitle = model.draftTitle.flatMap(AppModel.normalizedDraftTitle)
            }
        }
        .accessibilityLabel("Splat name")
        .accessibilityIdentifier("stage.draftTitle")
    }
}

struct StageTitleFieldChrome: ViewModifier {
    let text: String
    let isFocused: Bool
    @State private var isHovered = false

    nonisolated static var font: NSFont { .systemFont(ofSize: Theme.FontSize.body, weight: .semibold) }
    nonisolated static let horizontalPadding: CGFloat = 6
    nonisolated static let minimumWidth: CGFloat = 48
    nonisolated static let maximumWidth: CGFloat = 320

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        content
            .textFieldStyle(.plain)
            .font(Font(Self.font))
            .lineLimit(1)
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.vertical, 2)
            .frame(width: Self.width(for: text))
            .background(shape.fill(Color.white.opacity(Self.plateOpacity(isHovered: isHovered, isFocused: isFocused))))
            .overlay {
                if isFocused {
                    shape
                        .inset(by: -Theme.focusRingWidth / 2)
                        .stroke(Theme.focusRing, lineWidth: Theme.focusRingWidth)
                        .allowsHitTesting(false)
                }
            }
            .onHover { inside in
                withAnimation(Theme.Motion.state(.hovering(inside))) { isHovered = inside }
            }
            .padding(.leading, -Self.horizontalPadding)
            .padding(.trailing, -Self.trailingOverhang)
            .preference(key: StageTitleEditingKey.self, value: isFocused)
    }

    nonisolated static let caretRoom: CGFloat = 2
    nonisolated static var trailingOverhang: CGFloat { horizontalPadding + caretRoom }

    nonisolated static func plateOpacity(isHovered: Bool, isFocused: Bool) -> Double {
        if isFocused { return 0.10 }
        return isHovered ? 0.07 : 0
    }

    nonisolated static func width(for text: String) -> CGFloat {
        guard !text.isEmpty else { return minimumWidth }
        let measured = (text as NSString).size(withAttributes: [.font: font]).width
        return min(ceil(measured) + 2 * horizontalPadding + caretRoom, maximumWidth)
    }
}

private struct StageTitleEditingKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

private extension View {
    func stageTitleField(text: String, isFocused: Bool) -> some View {
        modifier(StageTitleFieldChrome(text: text, isFocused: isFocused))
    }
}

struct ActiveRunToolbarButton: View {
    @ObservedObject var model: AppModel

    private var phase: ProcessingPhase {
        model.stage.map(ProcessingPhase.forStage) ?? .prepare
    }

    var body: some View {
        let title = model.runWorkspaceTitle
        let status = model.runStatus()
        Button {
            model.showActiveRun()
        } label: {
            HStack(spacing: Theme.Spacing.tight) {
                Group {
                    if let fraction = status.fraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.circular)
                    } else {
                        ProgressView()
                    }
                }
                .controlSize(.mini)
                Text(phase.shortLabel)
                    .fixedSize()
            }
            .accessibilityHidden(true)
        }
        // leave Button as its own accessibility element, combining children broke VoiceOver presses
        .accessibilityAction { model.showActiveRun() }
        .help("Show \(title)")
        .accessibilityLabel("Show the running splat, \(title)")
        .accessibilityValue([status.text, status.accessibilityValue].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("shell.activeRun")
    }
}
