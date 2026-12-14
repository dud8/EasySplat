import AppKit
import SwiftUI

@MainActor
final class GalleryOriginRegistry {
    private var frames: [URL: CGRect] = [:]
    private var posters: [URL: GalleryPosterImage] = [:]

    func setFrame(_ frame: CGRect, for id: URL) { frames[id] = frame }
    func setPoster(_ poster: GalleryPosterImage?, for id: URL) {
        posters[id] = poster
    }

    func forget(_ id: URL) {
        frames[id] = nil
        posters[id] = nil
    }

    func origin(for id: URL) -> GalleryOpenOrigin? {
        guard let frame = frames[id] else { return nil }
        return GalleryOpenOrigin(frame: frame, poster: posters[id]?.image)
    }

    func posterIsPreview(for id: URL) -> Bool {
        posters[id]?.isPreview == true
    }

    func hasShowablePoster(for id: URL) -> Bool {
        posters[id]?.hasShowablePoster == true
    }

    func knownShowability(for id: URL) -> Bool? {
        posters[id]?.hasShowablePoster
    }
}

struct GalleryTileModel: Equatable {
    let project: ProjectSummary
    let caption: GalleryCaption
    let action: GalleryTileAction?
    let run: RunStatus?
    let isUnavailable: Bool
    let posterRevision: GalleryPosterRevision
    let posterBucket: Int
    var posterFallback: [URL] = []
}

struct GalleryTileAccessibility: Equatable {
    struct Action {
        let title: String
        let perform: () -> Void
    }

    let label: String
    let value: String
    let isSelected: Bool
    let identifier: String
    let actionTitles: [String]
}

struct GalleryTileHandlers {
    let click: (_ clickCount: Int) -> Void
    let press: () -> Void
    let action: () -> Void
    let renameEnd: (_ commit: Bool) -> Void
    let open: () -> Void
    let accessibilityAction: (_ index: Int) -> Void
}

struct GalleryTile: View {
    let model: GalleryTileModel
    let isSelected: Bool
    let isGridFocused: Bool
    @Environment(\.appearsActive) private var appearsActive
    let isRenaming: Bool
    @Binding var renameDraft: String
    let origins: GalleryOriginRegistry
    let accessibility: GalleryTileAccessibility
    let handlers: GalleryTileHandlers

    @State private var isHovered = false

    private var project: ProjectSummary { model.project }

    var body: some View {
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
                handlers.click(NSApp.currentEvent?.clickCount ?? 1)
            }
        )
        .onPress(alongsideTaps: true, handlers.press)
        .help(project.isRunningElsewhere ? AppModel.runningElsewhereRefusal :
            model.isUnavailable ? AppModel.runInProgressRefusal : project.menuTitle)
        .accessibilityElement(children: isRenaming ? .contain : .ignore)
        .accessibilityLabel(accessibility.label)
        .accessibilityValue(accessibility.value)
        .accessibilityAddTraits(accessibility.isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { handlers.open() }
        .accessibilityActions {
            ForEach(accessibility.actionTitles.indices, id: \.self) { index in
                Button(accessibility.actionTitles[index]) { handlers.accessibilityAction(index) }
            }
        }
        .accessibilityIdentifier(accessibility.identifier)
    }

    @ViewBuilder
    private var actionButton: some View {
        if let action = model.action {
            Button(action.title, action: handlers.action)
                .buttonStyle(.borderless)
                .foregroundStyle(action.isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .font(.system(size: GalleryMetrics.detailSize))
                .disabled(!action.isEnabled)
                .help(action.refusal ?? "")
                .fixedSize()
                .accessibilityIdentifier(project.actionAccessibilityID)
                .accessibilityHidden(true)
        }
    }

    private var poster: some View {
        let id = project.selectionID
        return GalleryPoster(
            projectURL: project.url,
            selectionID: id,
            revision: model.posterRevision,
            sourceBucket: model.posterBucket,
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
            GalleryRenameField(draft: $renameDraft, font: Self.titleFont, onEnd: handlers.renameEnd)
        } else {
            Text(project.title)
                .font(Self.titleFont)
                .foregroundStyle(model.isUnavailable ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var detailLine: some View {
        HStack(spacing: GalleryMetrics.captionTopSpacing) {
            detail.frame(maxWidth: .infinity, alignment: .leading)
            actionButton
        }
        .lineLimit(1)
        .monospacedDigit()
        .foregroundStyle(model.isUnavailable ? .tertiary : .secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: GalleryMetrics.detailLineHeight)
    }

    // a disambiguator middle-truncates; a size is dropped whole when it does not fit
    @ViewBuilder
    private var detail: some View {
        if project.titleDetail != nil, let trailing = model.caption.trailing {
            HStack(spacing: GalleryMetrics.captionTopSpacing) {
                detailText(model.caption.lead).fixedSize()
                Spacer(minLength: 0)
                detailText(trailing)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else {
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
        }
    }

    private func detailText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: GalleryMetrics.detailSize))
    }
}

extension GalleryTile: Equatable {
    // handlers are left out: they capture only the project, which is compared, and the gallery,
    // which reads its state when they run. a tile being renamed always redraws for its field.
    nonisolated static func == (lhs: GalleryTile, rhs: GalleryTile) -> Bool {
        !lhs.isRenaming && !rhs.isRenaming
            && lhs.isSelected == rhs.isSelected
            && lhs.isGridFocused == rhs.isGridFocused
            && lhs.model == rhs.model
            && lhs.accessibility == rhs.accessibility
            && lhs.origins === rhs.origins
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
            .onDisappear { onEnd(true) }
            .accessibilityLabel("Project name")
            .accessibilityIdentifier("gallery.titleField")
    }
}
