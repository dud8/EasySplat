import AppKit
import EasySplatCore
import QuickLook
import SwiftUI

struct CaptureWallItems: Equatable {
    struct Video: Equatable {
        var url: URL
        var name: String
        var trim: VideoTrimRange?
    }

    struct Dataset: Equatable {
        var name: String
        var imageDirectories: [URL]?
        var imageCount: Int?
    }

    var videos: [Video] = []
    var photos: [URL] = []
    var photosName: String?
    var dataset: Dataset?

    var isEmpty: Bool { videos.isEmpty && photos.isEmpty && dataset == nil }
    var count: Int { dataset == nil ? videos.count + photos.count : 1 }

    var allItems: [CaptureItem] {
        if dataset != nil { return [.dataset] }
        return videos.map { .video($0.url) } + photos.map(CaptureItem.photo)
    }
}

struct CaptureWallEditing {
    var remove: (Set<CaptureItem>, UndoManager?) -> Void
    var setTrim: (URL, VideoTrimRange?, UndoManager?) -> Void = { _, _, _ in }
}

extension AppModel {
    var stagedCaptureWallItems: CaptureWallItems {
        if let dataset = pendingDataset {
            return CaptureWallItems(dataset: CaptureWallItems.Dataset(
                name: dataset.kind.displayName,
                imageDirectories: HomeView.datasetImageDirectories(dataset),
                imageCount: dataset.imageCount
            ))
        }
        return CaptureWallItems(
            videos: pendingVideoURLs.map {
                CaptureWallItems.Video(url: $0, name: $0.lastPathComponent, trim: pendingVideoTrims[$0])
            },
            photos: pendingPhotoURLs
        )
    }

    var stagedCaptureWallEditing: CaptureWallEditing {
        CaptureWallEditing(
            remove: { [weak self] items, undoManager in
                self?.removeStagedItems(items, undoManager: undoManager)
            },
            setTrim: { [weak self] url, trim, undoManager in
                self?.setTrim(trim, forVideo: url, undoManager: undoManager)
            }
        )
    }
}

struct CaptureWall: View {
    let items: CaptureWallItems
    let store: CaptureWallStore
    var editing: CaptureWallEditing?
    var frozen: CaptureWallStore.Snapshot?
    var selection: Binding<Set<CaptureItem>> = .constant([])

    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // keep scroll offset out of @State or SwiftUI relayouts every tile on each scroll tick
    @State private var scroll = CaptureWallScroll()
    @State private var layouts = CaptureWallLayoutCache()
    @State private var position = ScrollPosition(edge: .top)
    @State private var anchor: CaptureItem?
    @State private var cursor: CaptureItem?
    @State private var quickLook: URL?
    @FocusState private var isFocused: Bool
    @FocusedValue(\.videoTrimHandleFocused) private var trimHandleFocused

    var body: some View {
        GeometryReader { proxy in
            wall(in: proxy.size)
        }
    }

    nonisolated static func columnWidth(forViewportWidth width: CGFloat) -> CGFloat {
        max(0, width - 2 * Theme.Capture.wallInset)
    }

    nonisolated static func layout(
        items: CaptureWallItems,
        ratios: [CGFloat],
        viewport: CGSize
    ) -> CaptureWallLayout {
        CaptureWallLayout.make(
            input: CaptureWallLayout.Input(
                videoCount: items.dataset == nil ? items.videos.count : 0,
                photoRatios: items.dataset == nil ? ratios : [],
                hasDataset: items.dataset != nil
            ),
            width: columnWidth(forViewportWidth: viewport.width),
            height: max(0, viewport.height - 2 * Theme.Capture.wallInset),
            metrics: .standard
        )
    }

    private func wall(in viewport: CGSize) -> some View {
        let frozen = frozen ?? (editing != nil && store.isFrozen ? store.snapshot : nil)
        let ratios = store.ratios(for: items.photos)
        let usesFrozen = frozen.map { $0.columnWidth <= Self.columnWidth(forViewportWidth: viewport.width) + 0.5 } ?? false
        let columnWidth = usesFrozen ? frozen!.columnWidth : Self.columnWidth(forViewportWidth: viewport.width)
        let layout = usesFrozen ? frozen!.layout : layouts.layout(items: items, ratios: ratios.values, viewport: viewport)
        let freeHeight = usesFrozen ? frozen!.freeHeight : max(0, viewport.height - 2 * Theme.Capture.wallInset)
        let sheetHeight = layout.sheet.totalHeight(gap: Theme.Capture.tileGap)
        let sheetTop = Theme.Capture.wallInset + layout.height - sheetHeight
        let isEditable = editing != nil
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.Capture.blockSpacing) {
                blocks(
                    layout: layout,
                    columnWidth: columnWidth,
                    sheetHeight: sheetHeight,
                    sheetTop: sheetTop,
                    viewportHeight: viewport.height,
                    ratiosKnown: ratios.isComplete && viewport.width > 0
                )
            }
            .frame(width: columnWidth, alignment: .leading)
            .padding(Theme.Capture.wallInset)
            .frame(maxWidth: .infinity, minHeight: viewport.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .onTapGesture { if isEditable { select(nil) } }
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, offset in
            scroll.offset = offset
            if isEditable { store.recordScroll(offset) }
        }
        .pageScrollEdgeEffect()
        .focusable(isEditable)
        .stageSelectionFocus(isFocused: isFocused, hasSelection: !selection.wrappedValue.isEmpty)
        .focused($isFocused)
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in
            removeSelection() ? .handled : .ignored
        }
        .onKeyPress(.space) {
            toggleQuickLook() ? .handled : .ignored
        }
        .onKeyPress(.escape) {
            if trimHandleFocused == true {
                isFocused = true
                return .handled
            }
            guard !selection.wrappedValue.isEmpty else { return .ignored }
            select(nil)
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            guard trimHandleFocused != true else { return .ignored }
            return moveSelection(press.key, extending: press.modifiers.contains(.shift), layout: layout, viewport: viewport, sheetTop: sheetTop)
                ? .handled : .ignored
        }
        .onDeleteCommand { _ = removeSelection() }
        .onCommand(#selector(NSText.selectAll(_:))) {
            guard isEditable else { return }
            selection.wrappedValue = Set(items.allItems)
        }
        .quickLookPreview($quickLook, in: items.videos.map(\.url) + items.photos)
        .onAppear {
            if editing != nil { store.thaw() }
            if let frozen = self.frozen, frozen.scrollOffset > 0 {
                position.scrollTo(y: frozen.scrollOffset)
            }
        }
        .onChange(of: items.photos, initial: true) { _, photos in
            guard self.frozen == nil else { return }
            store.plan(photos: photos)
        }
        .onChange(of: items.allItems) { _, all in
            let present = Set(all)
            if !selection.wrappedValue.isSubset(of: present) {
                selection.wrappedValue.formIntersection(present)
            }
        }
        .onChange(of: editing != nil && viewport.width > 0 && ratios.isComplete
            ? CaptureWallStore.Snapshot(items: items, layout: layout, columnWidth: columnWidth, freeHeight: freeHeight)
            : nil, initial: true
        ) { _, snapshot in
            if let snapshot { store.record(snapshot) }
        }
    }

    @ViewBuilder
    private func blocks(
        layout: CaptureWallLayout,
        columnWidth: CGFloat,
        sheetHeight: CGFloat,
        sheetTop: CGFloat,
        viewportHeight: CGFloat,
        ratiosKnown: Bool
    ) -> some View {
        let selected = selection.wrappedValue
        if let dataset = items.dataset {
            DatasetBlock(
                dataset: dataset,
                rowHeight: layout.datasetRowHeight,
                isSelected: selected.contains(.dataset),
                actions: actions(for: .dataset)
            )
        } else {
            ForEach(items.videos, id: \.url) { video in
                VideoBlock(
                    video: video,
                    rowHeight: layout.videoRowHeight,
                    rows: layout.videoRows,
                    isSelected: selected.contains(.video(video.url)),
                    actions: actions(for: .video(video.url)),
                    setTrim: editing.map { editing in { editing.setTrim(video.url, $0, $1) } }
                )
            }
            if !items.photos.isEmpty {
                CapturePhotoSheet(
                    photos: items.photos,
                    frames: ratiosKnown ? layout.sheet.frames(gap: Theme.Capture.tileGap) : [],
                    width: columnWidth,
                    height: max(sheetHeight, Theme.Capture.sheetIdealRowHeight),
                    rows: layout.sheet,
                    top: sheetTop,
                    viewportHeight: viewportHeight,
                    scroll: scroll,
                    store: store,
                    selection: selected,
                    actions: { actions(for: .photo($0)) }
                )
                .animation(Theme.Motion.animation(.reveal, reduceMotion: reduceMotion), value: store.plan?.photos)
            }
        }
    }

    private func actions(for item: CaptureItem) -> CaptureItemActions? {
        guard editing != nil else { return nil }
        return CaptureItemActions(
            select: { extending, toggling in
                isFocused = true
                select(item, extending: extending, toggling: toggling)
            },
            remove: { remove(selection.wrappedValue.contains(item) ? selection.wrappedValue : [item]) },
            quickLook: { quickLook = item.mediaURL },
            selectionCount: selection.wrappedValue.contains(item) ? selection.wrappedValue.count : 1
        )
    }

    private func select(_ item: CaptureItem?, extending: Bool = false, toggling: Bool = false) {
        guard let item else {
            selection.wrappedValue = []
            anchor = nil
            cursor = nil
            return
        }
        let all = items.allItems
        if toggling {
            selection.wrappedValue.formSymmetricDifference([item])
            anchor = item
        } else if extending, let anchor, let from = all.firstIndex(of: anchor), let to = all.firstIndex(of: item) {
            selection.wrappedValue = Set(all[min(from, to)...max(from, to)])
        } else {
            selection.wrappedValue = [item]
            anchor = item
        }
        cursor = item
        if quickLook != nil { quickLook = item.mediaURL }
    }

    private func remove(_ removed: Set<CaptureItem>) {
        guard let editing, !removed.isEmpty else { return }
        editing.remove(removed, undoManager)
        selection.wrappedValue.subtract(removed)
    }

    private func removeSelection() -> Bool {
        guard editing != nil, trimHandleFocused != true, !selection.wrappedValue.isEmpty else { return false }
        remove(selection.wrappedValue)
        return true
    }

    private func toggleQuickLook() -> Bool {
        if quickLook != nil {
            quickLook = nil
            return true
        }
        guard editing != nil, trimHandleFocused != true else { return false }
        let selected = selection.wrappedValue
        guard let first = items.allItems.first(where: { selected.isEmpty || selected.contains($0) })?.mediaURL else { return false }
        quickLook = first
        return true
    }

    private func moveSelection(
        _ key: KeyEquivalent,
        extending: Bool,
        layout: CaptureWallLayout,
        viewport: CGSize,
        sheetTop: CGFloat
    ) -> Bool {
        guard editing != nil else { return false }
        let all = items.allItems
        guard !all.isEmpty else { return false }
        let current = cursor.flatMap { all.firstIndex(of: $0) }
        let frames = layout.sheet.frames(gap: Theme.Capture.tileGap)
        let firstPhoto = all.count - items.photos.count
        var next: Int
        switch key {
        case .leftArrow: next = (current ?? 1) - 1
        case .rightArrow: next = (current ?? -1) + 1
        default:
            guard let current, current >= firstPhoto, frames.count == items.photos.count else {
                next = key == .downArrow ? (current ?? -1) + 1 : (current ?? 1) - 1
                break
            }
            let frame = frames[current - firstPhoto]
            let candidates = frames.enumerated().filter {
                key == .downArrow ? $0.element.minY > frame.maxY : $0.element.maxY < frame.minY
            }
            let rowY = key == .downArrow ? candidates.map(\.element.minY).min() : candidates.map(\.element.minY).max()
            if let rowY, let nearest = candidates.filter({ $0.element.minY == rowY })
                .min(by: { abs($0.element.midX - frame.midX) < abs($1.element.midX - frame.midX) }) {
                next = firstPhoto + nearest.offset
            } else {
                next = key == .upArrow && firstPhoto > 0 ? firstPhoto - 1 : current
            }
        }
        next = min(max(next, 0), all.count - 1)
        let item = all[next]
        select(item, extending: extending)
        if case .photo = item, next - firstPhoto < frames.count {
            let frame = frames[next - firstPhoto].offsetBy(dx: 0, dy: sheetTop)
            let scrollOffset = scroll.offset
            if frame.minY < scrollOffset {
                withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) { position.scrollTo(y: frame.minY - Theme.Capture.wallInset) }
            } else if frame.maxY > scrollOffset + viewport.height {
                withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) { position.scrollTo(y: frame.maxY - viewport.height + Theme.Capture.wallInset) }
            }
        }
        return true
    }

    nonisolated static func commonFolderName(_ photos: [URL]) -> String? {
        guard let first = photos.first?.deletingLastPathComponent().standardizedFileURL else {
            return nil
        }
        let shared = photos.allSatisfy {
            $0.deletingLastPathComponent().standardizedFileURL == first
        }
        return shared ? first.lastPathComponent : nil
    }

    nonisolated static func summary(_ items: CaptureWallItems, selected: Int = 0) -> String {
        let total = items.count
        if selected > 0, total > 1 {
            return "\(selected) of \(total) selected"
        }
        if let dataset = items.dataset {
            guard let count = dataset.imageCount else { return dataset.name }
            return "\(dataset.name), \(count) \(count == 1 ? "image" : "images")"
        }
        var parts: [String] = []
        if items.videos.count == 1, let video = items.videos.first {
            if let trim = video.trim {
                parts.append("\(video.name), \(VideoTrimText.time(trim.keptSeconds)) kept")
            } else {
                parts.append(video.name)
            }
        } else if items.videos.count > 1 {
            parts.append("\(items.videos.count) videos")
        }
        if !items.photos.isEmpty {
            parts.append("\(items.photos.count) \(items.photos.count == 1 ? "photo" : "photos")")
        }
        return parts.joined(separator: " and ")
    }

    nonisolated static func videoDetailParts(_ details: VideoDetails) -> [CaptionPart] {
        var groups: [[CaptionPart]] = []
        if let duration = details.duration {
            groups.append([.number(CaptureThumbnailLoader.durationText(seconds: duration))])
        }
        if let size = details.pixelSize {
            groups.append([.number(CaptureThumbnailLoader.resolutionText(size))])
        }
        if let rate = details.frameRate {
            groups.append([.number(CaptureThumbnailLoader.frameRateText(rate)), .word(" fps")])
        }
        return joined(groups)
    }

    nonisolated static func rowTimecodes(duration: TimeInterval?, rows: Int) -> [String] {
        guard rows > 1, let duration, duration > 0 else { return [] }
        return (0..<rows).map {
            CaptureThumbnailLoader.durationText(seconds: duration * Double($0) / Double(rows))
        }
    }

    nonisolated static func datasetCountParts(_ count: Int?) -> [CaptionPart] {
        guard let count else { return [] }
        return [.number("\(count)"), .word(count == 1 ? " image" : " images")]
    }

    nonisolated static func joined(_ groups: [[CaptionPart]]) -> [CaptionPart] {
        var parts: [CaptionPart] = []
        for (index, group) in groups.enumerated() {
            if index > 0 { parts.append(.word(", ")) }
            parts.append(contentsOf: group)
        }
        return parts
    }
}

@Observable
final class CaptureWallScroll {
    var offset: CGFloat = 0
}

final class CaptureWallLayoutCache {
    private var key: (items: CaptureWallItems, ratios: [CGFloat], viewport: CGSize)?
    private var cached: CaptureWallLayout?

    func layout(items: CaptureWallItems, ratios: [CGFloat], viewport: CGSize) -> CaptureWallLayout {
        if let key, let cached, key.items == items, key.ratios == ratios, key.viewport == viewport {
            return cached
        }
        let layout = CaptureWall.layout(items: items, ratios: ratios, viewport: viewport)
        key = (items, ratios, viewport)
        cached = layout
        return layout
    }
}

struct CaptureItemActions {
    var select: (_ extending: Bool, _ toggling: Bool) -> Void
    var remove: () -> Void
    var quickLook: () -> Void
    var selectionCount: Int

    func click() {
        let flags = NSEvent.modifierFlags
        select(flags.contains(.shift), flags.contains(.command))
    }
}

enum CaptionPart: Equatable, Sendable {
    case word(String)
    case number(String)

    var string: String {
        switch self {
        case .word(let value), .number(let value): value
        }
    }
}

extension Text {
    init(captionParts parts: [CaptionPart], size: CGFloat) {
        var line = AttributedString()
        for part in parts {
            var piece = AttributedString(part.string)
            switch part {
            case .word: piece.font = .system(size: size)
            case .number: piece.font = .system(size: size).monospacedDigit()
            }
            line += piece
        }
        self.init(line)
    }
}
