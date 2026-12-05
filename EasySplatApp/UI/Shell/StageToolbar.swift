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

    private var isShown: Bool { model.workspaceRoute == .stage }

    var body: some ToolbarContent {
        if !model.projectSummaries.isEmpty {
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
        Button {
            model.showGallery()
        } label: {
            Label("Projects", systemImage: "chevron.backward")
                .labelStyle(.iconOnly)
        }
        .disabled(!model.canShowGallery)
        .help(model.galleryRefusal ?? "Projects (⌘[)")
        .accessibilityLabel("Projects")
        .accessibilityIdentifier("stage.projects")
    }
}

private struct StageTitle: View {
    @ObservedObject var model: AppModel
    @ObservedObject var shell: WindowShellState
    @State private var draft = ""
    @FocusState private var isFieldFocused: Bool
    @State private var isEditingName = false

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
            hasInput: !model.pendingVideoURLs.isEmpty || !model.pendingPhotoURLs.isEmpty
                || model.pendingDataset != nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Spacing.tight) {
                if namesDraft {
                    StageDraftTitleField(model: model)
                } else if shell.isRenamingTitle, model.currentProjectURL != nil {
                    renameField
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
            if let subtitle = shell.stageSubtitle, !shell.isRenamingTitle {
                StageSubtitleText(subtitle: subtitle)
            }
        }
        .onPreferenceChange(StageTitleEditingKey.self) { isEditingName = $0 }
        .onChange(of: model.currentProjectURL) { _, _ in
            shell.isRenamingTitle = false
        }
        .onChange(of: shell.isRenamingTitle) { _, isRenaming in
            guard isRenaming else { return }
            beginRename()
        }
    }

    private var titleText: some View {
        Text(model.stageTitle)
            .font(.system(size: Theme.FontSize.body, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 320, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { shell.beginRename() }
            .help(model.stageTitle)
            .accessibilityAddTraits(.isHeader)
            .accessibilityAction(named: "Rename") { shell.beginRename() }
            .accessibilityIdentifier("stage.title")
    }

    private var renameField: some View {
        TextField("Name", text: $draft)
            .stageTitleField(text: draft, isFocused: isFieldFocused)
            .focused($isFieldFocused)
            .onSubmit(commitRename)
            .onExitCommand(perform: cancelRename)
            .onChange(of: isFieldFocused) { _, focused in
                if !focused, shell.isRenamingTitle { commitRename() }
            }
            .accessibilityLabel("Project name")
            .accessibilityIdentifier("stage.titleField")
    }

    private var switcher: some View {
        Menu {
            let recent = model.recentProjectsForSwitching
            ForEach(recent, id: \.selectionID) { project in
                Button(project.title) {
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
        .accessibilityIdentifier("stage.switcher")
    }

    private func beginRename() {
        guard canRename else {
            shell.isRenamingTitle = false
            if let refusal = renameRefusal {
                model.actionFailure = AppModel.ActionFailurePresentation(
                    title: "Couldn’t rename project",
                    message: refusal
                )
            }
            return
        }
        draft = model.stageTitle
        DispatchQueue.main.async { isFieldFocused = true }
    }

    private func commitRename() {
        guard shell.isRenamingTitle else { return }
        shell.isRenamingTitle = false
        guard let projectURL = model.currentProjectURL,
              !ProjectListPresentation.renameDraftIsInvalid(
                draft: draft,
                currentTitle: model.stageTitle
              ) else { return }
        model.renameProject(at: projectURL, to: draft)
    }

    private func cancelRename() {
        shell.isRenamingTitle = false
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
            .fixedSize(horizontal: true, vertical: false)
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

    var body: some View {
        TextField(
            "Name",
            text: Binding(
                get: { model.draftTitle ?? "" },
                set: { model.draftTitle = $0.isEmpty ? nil : $0 }
            ),
            prompt: Text(model.suggestedDraftTitle).foregroundStyle(.secondary)
        )
        .stageTitleField(text: model.draftTitle ?? model.suggestedDraftTitle, isFocused: isFocused)
        .focused($isFocused)
        .onSubmit(commit)
        .onChange(of: isFocused) { _, focused in
            if !focused { commit() }
        }
        .accessibilityLabel("Splat name")
        .accessibilityIdentifier("stage.draftTitle")
    }

    private func commit() {
        model.draftTitle = model.draftTitle.flatMap(AppModel.normalizedDraftTitle)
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

    private var title: String {
        guard let projectURL = model.runWorkspaceProjectURL else { return AppModel.newCaptureTitle }
        return model.projectSummaries.first { ProjectSummary.hasSameLocation($0.url, projectURL) }?.title
            ?? projectURL.deletingPathExtension().lastPathComponent
    }

    private var fraction: Double? {
        ProcessingView.phaseProgress(stage: model.stage, progress: model.progress)
            .map { min(max($0, 0), 1) }
    }

    var body: some View {
        Button {
            model.showActiveRun()
        } label: {
            HStack(spacing: Theme.Spacing.tight) {
                Group {
                    if let fraction {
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
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("shell.activeRun")
    }

    private var accessibilityValue: String {
        let phrase = phase.phrase(isDataset: model.backgroundRun?.presentation.currentInput?.isDataset == true)
        guard let fraction else { return phrase }
        return "\(phrase), \(Int((fraction * 100).rounded())) percent"
    }
}
