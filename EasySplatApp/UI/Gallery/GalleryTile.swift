import AppKit
import SwiftUI

@MainActor
final class GalleryOriginRegistry {
    private var frames: [URL: CGRect] = [:]
    private var posters: [URL: CGImage] = [:]

    func setFrame(_ frame: CGRect, for id: URL) { frames[id] = frame }
    func setPoster(_ image: CGImage?, for id: URL) { posters[id] = image }

    func forget(_ id: URL) {
        frames[id] = nil
        posters[id] = nil
    }

    func origin(for id: URL) -> GalleryOpenOrigin? {
        guard let frame = frames[id] else { return nil }
        return GalleryOpenOrigin(frame: frame, poster: posters[id])
    }
}

struct GalleryTileModel {
    let project: ProjectSummary
    let caption: GalleryCaption
    let action: GalleryTileAction?
    let run: RunStatus?
    let isUnavailable: Bool
    let posterRevision: AnyHashable
    var posterFallback: [URL] = []
}

struct GalleryTileAccessibility {
    struct Action {
        let title: String
        let perform: () -> Void
    }

    let label: String
    let value: String
    let isSelected: Bool
    let identifier: String
    let open: () -> Void
    let actions: [Action]
}

struct GalleryTile: View {
    let model: GalleryTileModel
    let isSelected: Bool
    let isGridFocused: Bool
    @Environment(\.appearsActive) private var appearsActive
    let isRenaming: Bool
    @Binding var renameDraft: String
    let origins: GalleryOriginRegistry
    let onClick: (_ clickCount: Int) -> Void
    var onPress: () -> Void = {}
    let onAction: () -> Void
    let onRenameEnd: (_ commit: Bool) -> Void
    let accessibility: GalleryTileAccessibility

    @State private var isHovered = false
    @State private var actionWidth: CGFloat = 0

    private var project: ProjectSummary { model.project }

    var body: some View {
        summary
            .overlay(alignment: .bottomTrailing) { actionButton }
            .accessibilityElement(children: .contain)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: GalleryMetrics.captionTopSpacing) {
            poster
            VStack(alignment: .leading, spacing: GalleryMetrics.captionLineSpacing) {
                titleLine
                detailLine
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(Theme.Motion.state(.hovering(inside))) { isHovered = inside }
        }
        .gesture(
            TapGesture().onEnded {
                onClick(NSApp.currentEvent?.clickCount ?? 1)
            }
        )
        .onPress(alongsideTaps: true, onPress)
        .help(project.isRunningElsewhere ? AppModel.runningElsewhereRefusal :
            model.isUnavailable ? AppModel.runInProgressRefusal : project.title)
        .accessibilityElement(children: isRenaming ? .contain : .ignore)
        .accessibilityLabel(accessibility.label)
        .accessibilityValue(accessibility.value)
        .accessibilityAddTraits(accessibility.isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { accessibility.open() }
        .accessibilityActions {
            ForEach(accessibility.actions.indices, id: \.self) { index in
                let action = accessibility.actions[index]
                Button(action.title, action: action.perform)
            }
        }
        .accessibilityIdentifier(accessibility.identifier)
    }

    @ViewBuilder
    private var actionButton: some View {
        if let action = model.action {
            Button(action.title, action: onAction)
                .buttonStyle(.borderless)
                .foregroundStyle(.tint)
                .font(.system(size: GalleryMetrics.detailSize))
                .disabled(!action.isEnabled)
                .help(action.refusal ?? "")
                .fixedSize()
                .frame(height: GalleryMetrics.detailLineHeight)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { actionWidth = $0 }
                .accessibilityIdentifier(ProjectListPresentation.actionAccessibilityIdentifier(for: project.url))
                .accessibilityHidden(true)
        }
    }

    private var poster: some View {
        let id = project.selectionID
        return GalleryPoster(
            projectURL: project.url,
            revision: model.posterRevision,
            fallback: model.posterFallback,
            isHovered: isHovered && !model.isUnavailable,
            isDimmed: model.isUnavailable,
            onImage: { origins.setPoster($0, for: id) }
        )
        .overlay(alignment: .bottom) {
            if let fraction = model.run?.fraction {
                ProgressView(value: min(max(fraction, 0), 1))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .padding(GalleryMetrics.progressInset)
                    .accessibilityHidden(true)
            }
        }
        .overlay { selectionRing }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            origins.setFrame($0, for: id)
        }
    }

    @ViewBuilder
    private var selectionRing: some View {
        if isSelected {
            let outset = GalleryMetrics.selectionRingGap + GalleryMetrics.selectionRingWidth
            RoundedRectangle(
                cornerRadius: GalleryMetrics.posterCornerRadius + outset,
                style: .continuous
            )
            .strokeBorder(
                isGridFocused && appearsActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary),
                lineWidth: GalleryMetrics.selectionRingWidth
            )
            .padding(-outset)
            .allowsHitTesting(false)
        }
    }

    private static let titleFont = Font.system(size: GalleryMetrics.titleSize, weight: .medium)

    @ViewBuilder
    private var titleLine: some View {
        if isRenaming {
            GalleryRenameField(draft: $renameDraft, font: Self.titleFont, onEnd: onRenameEnd)
        } else {
            Text(project.title)
                .font(Self.titleFont)
                .foregroundStyle(model.isUnavailable ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var detailLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: GalleryMetrics.captionTopSpacing) {
                detailText(model.caption.lead).fixedSize()
                Spacer(minLength: 0)
                if let trailing = model.caption.trailing {
                    detailText(trailing).fixedSize()
                }
            }
            detailText(model.caption.lead)
        }
        .lineLimit(1)
        .monospacedDigit()
        .foregroundStyle(model.isUnavailable ? .tertiary : .secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, model.action == nil ? 0 : actionWidth + GalleryMetrics.captionTopSpacing)
        .frame(height: GalleryMetrics.detailLineHeight)
    }

    private func detailText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: GalleryMetrics.detailSize))
    }
}

private struct GalleryRenameField: View {
    @Binding var draft: String
    let font: Font
    let onEnd: (_ commit: Bool) -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Name", text: $draft)
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(font)
            .lineLimit(1)
            .focused($isFocused)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
                    .padding(.horizontal, -3)
                    .padding(.vertical, -1)
            }
            .onSubmit { onEnd(true) }
            .onExitCommand { onEnd(false) }
            .task {
                await Task.yield()
                if !Task.isCancelled { isFocused = true }
            }
            .onChange(of: isFocused) { _, focused in
                if !focused { onEnd(true) }
            }
            .accessibilityLabel("Project name")
            .accessibilityIdentifier("gallery.titleField")
    }
}
