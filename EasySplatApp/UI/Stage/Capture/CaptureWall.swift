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
        var selectedURL: URL?
    }

    let videos: [Video]
    let photos: [URL]
    let photosName: String?
    let dataset: Dataset?
    // built once, so a view pass that reads them costs nothing
    let allItems: [CaptureItem]
    let mediaURLs: [URL]

    init(videos: [Video] = [], photos: [URL] = [], photosName: String? = nil, dataset: Dataset? = nil) {
        self.videos = videos
        self.photos = photos
        self.photosName = photosName
        self.dataset = dataset
        if dataset != nil {
            allItems = [.dataset]
        } else {
            allItems = videos.map { CaptureItem.video($0.url) } + photos.map(CaptureItem.photo)
        }
        mediaURLs = videos.map(\.url) + photos
    }

    var isEmpty: Bool { videos.isEmpty && photos.isEmpty && dataset == nil }
    var count: Int { dataset == nil ? videos.count + photos.count : 1 }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.photos == rhs.photos && lhs.videos == rhs.videos && lhs.photosName == rhs.photosName && lhs.dataset == rhs.dataset
    }
}

struct CaptureWallEditing {
    var remove: (Set<CaptureItem>) -> Void
    var setTrim: (URL, VideoTrimRange?) -> Void = { _, _ in }
}

extension AppModel {
    var stagedCaptureWallItems: CaptureWallItems {
        if let dataset = pendingDataset {
            return CaptureWallItems(dataset: CaptureWallItems.Dataset(
                name: dataset.kind.displayName,
                imageDirectories: HomeView.datasetImageDirectories(dataset),
                imageCount: dataset.imageCount,
                selectedURL: dataset.selectedURL
            ))
        }
        return CaptureWallItems(
            videos: pendingVideoURLs.map {
                CaptureWallItems.Video(url: $0, name: $0.lastPathComponent, trim: pendingVideoTrims[$0])
            },
            photos: pendingPhotoURLs
        )
    }

    // one value for the model's life, so passing it down never invalidates the wall
    var stagedCaptureWallEditing: CaptureWallEditing {
        if let cached = stagedCaptureWallEditingCache { return cached }
        let editing = CaptureWallEditing(
            remove: { [weak self] items in self?.removeStagedItems(items) },
            setTrim: { [weak self] url, trim in self?.setTrim(trim, forVideo: url) }
        )
        stagedCaptureWallEditingCache = editing
        return editing
    }
}

struct CaptureWall: View {
    let items: CaptureWallItems
    let store: CaptureWallStore
    var editing: CaptureWallEditing?
    var frozen: CaptureWallStore.Snapshot?
    var selection: Binding<Set<CaptureItem>> = .constant([])

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    // keep scroll offset out of @State or SwiftUI relayouts every tile on each scroll tick
    @State private var scroll = CaptureWallScroll()
    @State private var layouts = CaptureWallLayoutCache()
    // what the latest pass drew; tile closures read it so a tile skipped by the diff never acts on stale items
    @State private var live = CaptureWallLive()
    @State private var scrollerWidth = CaptureWall.legacyScrollerWidth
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

    nonisolated static func layoutInput(items: CaptureWallItems, ratios: [CGFloat]) -> CaptureWallLayout.Input {
        CaptureWallLayout.Input(
            videoCount: items.dataset == nil ? items.videos.count : 0,
            photoRatios: items.dataset == nil ? ratios : [],
            hasDataset: items.dataset != nil
        )
    }

    nonisolated static func layout(
        items: CaptureWallItems,
        ratios: [CGFloat],
        viewport: CGSize,
        planner: ((CGFloat) -> CaptureWallLayout)? = nil
    ) -> CaptureWallLayout {
        CaptureWallLayout.make(
            input: layoutInput(items: items, ratios: ratios),
            width: columnWidth(forViewportWidth: viewport.width),
            height: max(0, viewport.height - 2 * Theme.Capture.wallInset),
            metrics: .standard,
            planner: planner
        )
    }

    // a legacy scroller narrows the clip view; the wall measures outside the scroll view, so take it off here
    private static var legacyScrollerWidth: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            : 0
    }

    private func wall(in proposed: CGSize) -> some View {
        live.items = items
        let ratios = store.ratios(for: items.photos)
        let ratioRevision = store.ratioRevision
        let viewport = layouts.viewport(
            items: items,
            ratios: ratios.values,
            ratioRevision: ratioRevision,
            proposed: proposed,
            scrollerWidth: scrollerWidth
        )
        let frozen = frozen ?? (editing != nil && store.isFrozen ? store.snapshot : nil)
        let usesFrozen = frozen.map { $0.columnWidth <= Self.columnWidth(forViewportWidth: viewport.width) + 0.5 } ?? false
        let columnWidth = usesFrozen ? frozen!.columnWidth : Self.columnWidth(forViewportWidth: viewport.width)
        let layout = usesFrozen ? frozen!.layout : layouts.layout(
            items: items,
            ratios: ratios.values,
            ratioRevision: ratioRevision,
            viewport: viewport
        )
        let freeHeight = usesFrozen ? frozen!.freeHeight : max(0, viewport.height - 2 * Theme.Capture.wallInset)
        let sheetHeight = layout.sheet.totalHeight(gap: Theme.Capture.tileGap)
        let sheetTop = Theme.Capture.wallInset + layout.height - sheetHeight
        let frames = layouts.frames(for: layout.sheet, scale: displayScale)
        let isEditable = editing != nil
        // appended photos lay out at 4:3 until their headers land, so the wall never blanks
        let ratiosKnown = viewport.width > 0 && (ratios.isComplete || store.plan != nil || store.hasLeadingRatios)
        return ScrollView {
            VStack(alignment: .leading, spacing: Theme.Capture.blockSpacing) {
                blocks(
                    layout: layout,
                    columnWidth: columnWidth,
                    sheetHeight: sheetHeight,
                    sheetTop: sheetTop,
                    viewportHeight: viewport.height,
                    frames: ratiosKnown ? frames : [],
                    animatesRatioChanges: ratios.isComplete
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
            scroll.update(offset, quantum: viewport.height / CaptureWallStore.scrollBandsPerViewport)
            if isEditable { store.recordScroll(offset) }
        }
        .onChange(of: viewport.height, initial: true) { _, height in
            scroll.update(scroll.offset, quantum: height / CaptureWallStore.scrollBandsPerViewport)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
            scrollerWidth = Self.legacyScrollerWidth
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
            return moveSelection(
                press.key,
                extending: press.modifiers.contains(.shift),
                layout: layout,
                frames: frames,
                viewport: viewport,
                sheetTop: sheetTop
            ) ? .handled : .ignored
        }
        .onDeleteCommand { _ = removeSelection() }
        .onCommand(#selector(NSText.selectAll(_:))) {
            guard isEditable else { return }
            selection.wrappedValue = Set(live.items.allItems)
        }
        .quickLookPreview($quickLook, in: items.mediaURLs)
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
        .onChange(of: items) { _, items in
            let present = Set(items.allItems)
            if let anchor, !present.contains(anchor) { self.anchor = nil }
            if let cursor, !present.contains(cursor) { self.cursor = nil }
            if let quickLook, !present.contains(.photo(quickLook)), !present.contains(.video(quickLook)) {
                self.quickLook = nil
            }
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
        frames: [CGRect],
        animatesRatioChanges: Bool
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
                    setTrim: editing.map { editing in { editing.setTrim(video.url, $0) } }
                )
            }
            if !items.photos.isEmpty {
                CapturePhotoSheet(
                    photos: items.photos,
                    frames: frames,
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
                .animation(
                    animatesRatioChanges ? Theme.Motion.animation(.reveal, reduceMotion: reduceMotion) : nil,
                    value: store.ratioRevision
                )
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
        let all = live.items.allItems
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
        editing.remove(removed)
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
        guard let first = live.items.allItems.first(where: { selected.isEmpty || selected.contains($0) })?.mediaURL else { return false }
        quickLook = first
        return true
    }

    private func moveSelection(
        _ key: KeyEquivalent,
        extending: Bool,
        layout: CaptureWallLayout,
        frames: [CGRect],
        viewport: CGSize,
        sheetTop: CGFloat
    ) -> Bool {
        guard editing != nil else { return false }
        let items = live.items
        let all = items.allItems
        guard !all.isEmpty else { return false }
        let current = cursor.flatMap { all.firstIndex(of: $0) }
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
        let frame: CGRect
        switch item {
        case .photo where frames.indices.contains(next - firstPhoto):
            frame = frames[next - firstPhoto].offsetBy(dx: 0, dy: sheetTop)
        case .video where layout.videoRows == 1:
            let height = layout.videoRowHeight + Theme.Capture.captionSpacing + Theme.Capture.captionLineHeight
            let top = Theme.Capture.wallInset + CGFloat(next) * (height + Theme.Capture.blockSpacing)
            frame = CGRect(x: 0, y: top, width: viewport.width, height: height)
        default: return true
        }
        let scrollOffset = scroll.offset
        if frame.minY < scrollOffset {
            withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) { position.scrollTo(y: frame.minY - Theme.Capture.wallInset) }
        } else if frame.maxY > scrollOffset + viewport.height {
            withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) { position.scrollTo(y: frame.maxY - viewport.height + Theme.Capture.wallInset) }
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

    nonisolated static func summary(_ items: CaptureWallItems, selected: Int = 0) -> String? {
        let total = items.count
        if selected > 0, total > 1 {
            return "\(selected.formatted()) of \(total.formatted()) selected"
        }
        guard items.dataset == nil else { return nil }
        if items.videos.count == 1, items.photos.isEmpty {
            return items.videos.first?.trim.map { "\(VideoTrimText.time($0.keptSeconds)) kept" }
        }
        var parts: [String] = []
        if !items.videos.isEmpty {
            parts.append(items.videos.count == 1 ? "1 video" : "\(items.videos.count.formatted()) videos")
        }
        if !items.photos.isEmpty {
            parts.append(items.photos.count == 1 ? "1 photo" : "\(items.photos.count.formatted()) photos")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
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
        return [.number(count.formatted()), .word(count == 1 ? " image" : " images")]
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

/// scroll position for the sheet. the raw offset is unobserved; views see `band`, which moves
/// once per `quantum` scrolled, so a scroll costs a few sheet passes per viewport instead of one per frame
@Observable
final class CaptureWallScroll {
    @ObservationIgnored private(set) var offset: CGFloat = 0
    private(set) var band = 0
    @ObservationIgnored private(set) var quantum: CGFloat = 1
    /// 1 when the last band change went down the wall, -1 when it went up
    @ObservationIgnored private(set) var direction = 1

    func update(_ offset: CGFloat, quantum: CGFloat) {
        self.offset = offset
        self.quantum = max(1, quantum)
        let next = Int((offset / self.quantum).rounded(.down))
        guard next != band else { return }
        direction = next > band ? 1 : -1
        band = next
    }
}

final class CaptureWallLive {
    var items = CaptureWallItems()
}

final class CaptureWallLayoutCache {
    private var key: (items: CaptureWallItems, ratioRevision: Int, viewport: CGSize)?
    private var cached: CaptureWallLayout?
    // plans by width and scale for one input, so height-only resizes and legacy-scrollbar checks run no justification
    private var plansKey: (items: CaptureWallItems, ratioRevision: Int)?
    private var plansInput: CaptureWallLayout.Input?
    private var plansByWidth: [CGFloat: [Int: CaptureWallLayout]] = [:]
    private var framesKey: (sheet: ContactSheetLayout, scale: CGFloat)?
    private var cachedFrames: [CGRect] = []

    private func makeLayout(items: CaptureWallItems, ratios: [CGFloat], ratioRevision: Int, viewport: CGSize) -> CaptureWallLayout {
        let width = CaptureWall.columnWidth(forViewportWidth: viewport.width)
        if plansKey?.items != items || plansKey?.ratioRevision != ratioRevision {
            plansKey = (items, ratioRevision)
            plansInput = CaptureWall.layoutInput(items: items, ratios: ratios)
            plansByWidth = [:]
        } else if plansByWidth.count >= 2, plansByWidth[width] == nil {
            plansByWidth = [:]
        }
        let input = plansInput ?? CaptureWall.layoutInput(items: items, ratios: ratios)
        return CaptureWall.layout(items: items, ratios: ratios, viewport: viewport) { scale in
            let id = Int((scale * 1000).rounded())
            if let plan = self.plansByWidth[width]?[id] { return plan }
            let plan = CaptureWallLayout.plan(input: input, scale: scale, width: width, metrics: .standard)
            self.plansByWidth[width, default: [:]][id] = plan
            return plan
        }
    }

    func layout(items: CaptureWallItems, ratios: [CGFloat], ratioRevision: Int, viewport: CGSize) -> CaptureWallLayout {
        if let key, let cached, key.items == items, key.ratioRevision == ratioRevision, key.viewport == viewport {
            return cached
        }
        let layout = makeLayout(items: items, ratios: ratios, ratioRevision: ratioRevision, viewport: viewport)
        key = (items, ratioRevision, viewport)
        cached = layout
        return layout
    }

    private var viewportKey: (items: CaptureWallItems, ratioRevision: Int, proposed: CGSize, scrollerWidth: CGFloat)?
    private var cachedViewport: CGSize = .zero

    // a legacy scroller only takes room once the wall scrolls; while it fits, the wall keeps the full width
    func viewport(items: CaptureWallItems, ratios: [CGFloat], ratioRevision: Int, proposed: CGSize, scrollerWidth: CGFloat) -> CGSize {
        guard scrollerWidth > 0 else { return proposed }
        if let viewportKey, viewportKey.items == items, viewportKey.ratioRevision == ratioRevision,
           viewportKey.proposed == proposed, viewportKey.scrollerWidth == scrollerWidth {
            return cachedViewport
        }
        let full = makeLayout(items: items, ratios: ratios, ratioRevision: ratioRevision, viewport: proposed)
        let scrolls = full.height + 2 * Theme.Capture.wallInset > proposed.height + 0.5
        cachedViewport = scrolls ? CGSize(width: max(0, proposed.width - scrollerWidth), height: proposed.height) : proposed
        viewportKey = (items, ratioRevision, proposed, scrollerWidth)
        return cachedViewport
    }

    func frames(for sheet: ContactSheetLayout, scale: CGFloat) -> [CGRect] {
        if let framesKey, framesKey.scale == scale, framesKey.sheet == sheet { return cachedFrames }
        cachedFrames = sheet.frames(gap: Theme.Capture.tileGap, scale: scale)
        framesKey = (sheet, scale)
        return cachedFrames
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
