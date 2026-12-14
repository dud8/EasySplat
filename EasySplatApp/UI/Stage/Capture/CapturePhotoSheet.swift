import AppKit
import SwiftUI

struct CapturePhotoSheet: View {
    let photos: [URL]
    let frames: [CGRect]
    let width: CGFloat
    let height: CGFloat
    let rows: ContactSheetLayout
    let top: CGFloat
    let viewportHeight: CGFloat
    let scroll: CaptureWallScroll
    let store: CaptureWallStore
    let selection: Set<CaptureItem>
    let actions: (URL) -> CaptureItemActions?

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let spans = self.spans
        let drawn = visibleIndices(in: spans.draw)
        let tiles = frames.count == photos.count
            ? CaptureWallStore.tiles(
                for: rows,
                photos: photos,
                scale: displayScale,
                visible: spans.decode,
                viewport: spans.viewport,
                direction: scroll.direction
            )
            : CaptureWallStore.TileRows()
        ZStack(alignment: .topLeading) {
            if frames.count == photos.count {
                ForEach(drawn, id: \.self) { index in
                    let url = photos[index]
                    let frame = frames[index]
                    PhotoTile(
                        url: url,
                        number: index + 1,
                        image: store.images[url],
                        isRevealed: store.revealed.contains(url),
                        isSelected: selection.contains(.photo(url)),
                        actions: actions(url)
                    )
                    .equatable()
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                }
            } else {
                TilePlaceholder(delayed: true)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photos")
        .onChange(of: tiles, initial: true) { _, tiles in
            store.request(tiles)
        }
    }

    /// sheet-space spans from the scroll band, so they move about four times per viewport, not per frame.
    /// the band rounds the offset down by up to one quantum, so each span reaches one quantum further.
    private var spans: (draw: ClosedRange<CGFloat>, decode: ClosedRange<CGFloat>, viewport: ClosedRange<CGFloat>) {
        let quantum = scroll.quantum
        let upper = CGFloat(scroll.band) * quantum - top
        let lower = upper + quantum + viewportHeight
        let margin = viewportHeight * CaptureWallStore.drawMargin
        let ahead = viewportHeight * CaptureWallStore.decodeAhead
        let behind = viewportHeight * CaptureWallStore.decodeBehind
        let isScrollingUp = scroll.direction < 0
        return (
            draw: (upper - margin)...(lower + margin),
            decode: (upper - (isScrollingUp ? ahead : behind))...(lower + (isScrollingUp ? behind : ahead)),
            viewport: upper...lower
        )
    }

    private func visibleIndices(in span: ClosedRange<CGFloat>) -> Range<Int> {
        var first = 0
        var end = frames.count
        while first < end {
            let mid = (first + end) / 2
            if frames[mid].maxY < span.lowerBound { first = mid + 1 } else { end = mid }
        }
        while end < frames.count, frames[end].minY <= span.upperBound { end += 1 }
        return first..<end
    }
}

private struct PhotoTile: View, Equatable {
    let url: URL
    let number: Int
    let image: CGImage?
    let isRevealed: Bool
    let isSelected: Bool
    let actions: CaptureItemActions?
    // what of `actions` can change the tile; its closures read live state, so they never go stale
    private let actionsKey: Int?

    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    init(url: URL, number: Int, image: CGImage?, isRevealed: Bool, isSelected: Bool, actions: CaptureItemActions?) {
        self.url = url
        self.number = number
        self.image = image
        self.isRevealed = isRevealed
        self.isSelected = isSelected
        self.actions = actions
        actionsKey = actions?.selectionCount
    }

    nonisolated static func == (lhs: PhotoTile, rhs: PhotoTile) -> Bool {
        lhs.url == rhs.url
            && lhs.number == rhs.number
            && lhs.image === rhs.image
            && lhs.isRevealed == rhs.isRevealed
            && lhs.isSelected == rhs.isSelected
            && lhs.actionsKey == rhs.actionsKey
    }

    var body: some View {
        picture
            .overlay {
                if isSelected {
                    StageSelectionRing()
                } else if contrast == .increased {
                    RoundedRectangle(cornerRadius: Theme.Capture.tileRadius, style: .continuous)
                        .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                }
            }
            .overlay(alignment: .topLeading) {
                if let actions, isHovered {
                    RemoveControl(action: actions.remove)
                        .padding(Theme.Capture.removeControlInset)
                }
            }
            .contentShape(Rectangle())
            .onHover { inside in
                withAnimation(Theme.Motion.state(.hovering(inside))) { isHovered = inside }
            }
            .modifier(TileInteraction(actions: actions, url: url))
            .accessibilityElement()
            .accessibilityLabel("Photo \(number), \(url.lastPathComponent)")
            .accessibilityValue(isRevealed && image == nil ? "Preview unavailable" : "")
            .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
            .modifier(TileAccessibilityActions(actions: actions))
    }

    private var picture: some View {
        // a revealed tile's placeholder sits under its picture; it needs no delay task of its own
        TilePlaceholder(delayed: !isRevealed)
            .opacity(isRevealed && image != nil ? 0 : 1)
            .overlay {
                if let image {
                    Image(decorative: image, scale: displayScale)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .opacity(isRevealed ? 1 : 0)
                } else if isRevealed {
                    SelectionWarning(message: url.lastPathComponent, compact: true)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, Theme.Capture.captionGap)
                }
            }
        .animation(Theme.Motion.dissolve, value: isRevealed)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Capture.tileRadius, style: .continuous))
    }
}

private struct TileInteraction: ViewModifier {
    let actions: CaptureItemActions?
    let url: URL

    func body(content: Content) -> some View {
        if let actions {
            content
                .onPress { actions.click() }
                .simultaneousGesture(TapGesture(count: 2).onEnded { actions.quickLook() })
                .contextMenu {
                    Button("Quick Look") { actions.quickLook() }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    Divider()
                    Button(actions.selectionCount > 1 ? "Remove \(actions.selectionCount.formatted()) Items" : "Remove", action: actions.remove)
                }
        } else {
            content
        }
    }
}

private struct TileAccessibilityActions: ViewModifier {
    let actions: CaptureItemActions?

    func body(content: Content) -> some View {
        if let actions {
            content
                .accessibilityAction { actions.select(false, false) }
                .accessibilityAction(named: "Remove", actions.remove)
                .accessibilityAction(named: "Quick Look", actions.quickLook)
        } else {
            content
        }
    }
}

struct RemoveControl: View {
    let action: () -> Void
    @Environment(\.pixelLength) private var pixelLength

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: Theme.Capture.removeControlSize, height: Theme.Capture.removeControlSize)
                .background(Circle().fill(.black.opacity(0.6)))
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: pixelLength))
                .contentShape(Circle())
        }
        .buttonStyle(.pressFeedback)
        .help("Remove")
        .accessibilityHidden(true)
    }
}

struct TilePlaceholder: View {
    var delayed = false
    @State private var isShown = false

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Capture.tileRadius, style: .continuous)
            .fill(Theme.Stage.placeholder)
            .opacity(!delayed || isShown ? 1 : 0)
            .task {
                guard delayed else { return }
                try? await Task.sleep(for: Theme.Capture.placeholderDelay)
                guard !Task.isCancelled else { return }
                withAnimation(Theme.Motion.dissolve) { isShown = true }
            }
    }
}
