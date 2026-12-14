import EasySplatCore
import SwiftUI

struct CaptureStrip: View {
    let source: CaptureThumbnailSource
    var rows = 1
    var revision: AnyHashable?
    var rowHeightOverride: CGFloat?
    var slotAspectRatio: CGFloat = 4.0 / 3.0
    var cornerRadius: CGFloat = Theme.Radius.small

    private enum LoadState {
        case idle
        case streaming(key: LoadKey, thumbnails: [CaptureThumbnail])
        case complete(key: LoadKey, thumbnails: [CaptureThumbnail])

        var key: LoadKey? {
            switch self {
            case .idle: nil
            case .streaming(let key, _), .complete(let key, _): key
            }
        }
        var thumbnails: [CaptureThumbnail] {
            switch self {
            case .idle: []
            case .streaming(_, let thumbnails), .complete(_, let thumbnails): thumbnails
            }
        }
        var isComplete: Bool {
            if case .complete = self { return true }
            return false
        }
    }

    @Environment(\.displayScale) private var displayScale
    @State private var loadState: LoadState = .idle
    @State private var showsEmptySlots = false

    private var thumbnails: [CaptureThumbnail] { loadState.thumbnails }
    private var loadedKey: LoadKey? { loadState.key }
    private var isLoadComplete: Bool { loadState.isComplete }

    private var rowHeight: CGFloat {
        if let rowHeightOverride { return rowHeightOverride }
        return rows > 1 ? Theme.Strip.contactRowHeight : Theme.Strip.height
    }

    private var isVideo: Bool {
        if case .video = source { return true }
        return false
    }

    private var gap: CGFloat {
        isVideo ? 0 : Theme.Strip.gap
    }

    // a video frame fits its slot exactly; a still may be portrait filling a landscape slot
    private var pixelSize: Int {
        Self.bucketed(rowHeight * (isVideo ? 1 : Self.stillPixelFactor) * displayScale)
    }

    private var isEmptyAfterLoading: Bool {
        loadedKey != nil && thumbnails.isEmpty
    }

    var body: some View {
        GeometryReader { proxy in
            let perRow = Self.slotCount(
                forWidth: proxy.size.width,
                height: rowHeight,
                aspectRatio: slotAspectRatio
            )
            let key = LoadKey(source: source, slotCount: perRow * rows, revision: revision, pixelSize: pixelSize)
            VStack(spacing: Theme.Strip.gap) {
                if thumbnails.isEmpty {
                    ForEach(0..<rows, id: \.self) { _ in
                        HStack(spacing: gap) {
                            ForEach(0..<perRow, id: \.self) { _ in
                                Rectangle().fill(.quaternary)
                            }
                        }
                    }
                    .opacity(showsEmptySlots ? 1 : 0)
                } else {
                    let arranged = Self.arrangedRows(
                        thumbnails,
                        rows: rows,
                        perRow: loadedPerRow ?? perRow
                    )
                    ForEach(arranged.indices, id: \.self) { row in
                        HStack(spacing: gap) {
                            ForEach(arranged[row]) { thumbnail in
                                if let image = thumbnail.image {
                                    Color.clear
                                        .overlay {
                                            Image(decorative: image, scale: displayScale)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                        }
                                        .clipped()
                                } else {
                                    Rectangle().fill(.quaternary)
                                        .opacity(showsEmptySlots ? 1 : 0)
                                }
                            }
                        }
                    }
                }
            }
            .task(id: key) {
                await load(key)
            }
        }
        .task {
            try? await Task.sleep(for: Theme.Capture.placeholderDelay)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.dissolve) {
                showsEmptySlots = true
            }
        }
        .frame(height: totalHeight)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }

    private var totalHeight: CGFloat {
        // a video keeps the height the wall reserved for it, so layout and keyboard scrolling agree
        if isEmptyAfterLoading {
            return isVideo ? CGFloat(rows) * rowHeight + CGFloat(rows - 1) * Theme.Strip.gap : 0
        }
        let shown = loadedPerRow.map {
            Self.arrangedRows(thumbnails, rows: rows, perRow: $0).count
        } ?? rows
        return CGFloat(shown) * rowHeight + CGFloat(shown - 1) * Theme.Strip.gap
    }

    private var loadedPerRow: Int? {
        guard let loadedKey, loadedKey.source == source, !thumbnails.isEmpty, rows > 0 else { return nil }
        return loadedKey.slotCount / rows
    }

    nonisolated static func arrangedRows<Element>(
        _ items: [Element],
        rows: Int,
        perRow: Int
    ) -> [[Element]] {
        guard !items.isEmpty, rows > 0, perRow > 0 else { return [] }
        let length = items.count / rows
        let shortestUsefulRow = Int((Double(perRow) * 0.7).rounded(.up))
        guard rows > 1, length >= shortestUsefulRow else {
            return [CaptureThumbnailLoader.evenlySampled(items, count: perRow)]
        }
        return (0..<rows).map { row in
            Array(items[(row * length)..<((row + 1) * length)])
        }
    }

    private func load(_ key: LoadKey) async {
        guard key.slotCount > 0 else { return }
        // fewer pixels than already shown costs nothing; more pixels reloads
        if isLoadComplete, let loadedKey, loadedKey.source == key.source,
           loadedKey.slotCount == key.slotCount, loadedKey.revision == key.revision,
           key.pixelSize <= loadedKey.pixelSize {
            return
        }
        if loadedKey != nil, loadedKey?.revision == key.revision {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
        }
        if case let .video(url, timeline) = key.source {
            await loadVideo(key, url: url, timeline: timeline)
            return
        }
        let started = Date()
        let loaded = await CaptureThumbnailLoader.thumbnails(
            for: key.source,
            count: key.slotCount,
            maxPixelSize: key.pixelSize
        )
        guard !Task.isCancelled else { return }
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) {
            loadState = .complete(key: key, thumbnails: loaded)
        }
    }

    // every slot exists from the start, so the layout holds still while frames arrive
    private func loadVideo(_ key: LoadKey, url: URL, timeline: VideoTrimRange?) async {
        let slots = key.slotCount
        let requestCount = min(slots, Self.maxVideoFrames)
        let previous = loadedKey?.source == key.source ? thumbnails : []
        let seeded = (0..<slots).map { slot in
            CaptureThumbnail(id: slot, image: Self.nearestImage(in: previous, slot: slot, of: slots))
        }
        loadState = .streaming(key: key, thumbnails: seeded)
        let height = CGFloat(key.pixelSize)
        let aspectRatio = slotAspectRatio > 0 ? slotAspectRatio : 16.0 / 9.0
        let size = CGSize(width: CGFloat(Self.bucketed(height * aspectRatio)), height: height)
        let started = Date()
        let batch = FrameBatch()
        let frames = CaptureThumbnailLoader.videoThumbnails(
            url: url,
            timeline: timeline,
            count: requestCount,
            maximumSize: size
        )
        for await frame in frames {
            batch.frames.append(frame)
            let now = ContinuousClock.now
            if let last = batch.lastShown, now - last < Self.frameBatchInterval {
                // held frames go up when the interval runs out, not whenever the next frame arrives
                if batch.flush == nil {
                    let wait = Self.frameBatchInterval - (now - last)
                    batch.flush = Task {
                        try? await Task.sleep(for: wait)
                        guard !Task.isCancelled else { return }
                        batch.flush = nil
                        batch.lastShown = .now
                        show(batch.take(), slotCount: slots, requestCount: requestCount, started: started)
                    }
                }
                continue
            }
            batch.flush?.cancel()
            batch.flush = nil
            show(batch.take(), slotCount: slots, requestCount: requestCount, started: started)
            batch.lastShown = now
        }
        batch.flush?.cancel()
        guard !Task.isCancelled else { return }
        show(batch.take(), slotCount: slots, requestCount: requestCount, started: started)
        if case .streaming(let activeKey, let current) = loadState {
            loadState = .complete(key: activeKey, thumbnails: current)
        }
    }

    @MainActor
    private final class FrameBatch {
        var frames: [CaptureThumbnail] = []
        var lastShown: ContinuousClock.Instant?
        var flush: Task<Void, Never>?

        func take() -> [CaptureThumbnail] {
            defer { frames.removeAll() }
            return frames
        }
    }

    private func show(_ frames: [CaptureThumbnail], slotCount: Int, requestCount: Int, started: Date) {
        guard !frames.isEmpty, !Task.isCancelled else { return }
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) {
            guard case .streaming(let activeKey, var current) = loadState else { return }
            for frame in frames {
                for slot in Self.videoSlotIndices(forFrame: frame.id, of: requestCount, in: slotCount)
                where current.indices.contains(slot) {
                    current[slot] = CaptureThumbnail(id: slot, image: frame.image)
                }
            }
            loadState = .streaming(key: activeKey, thumbnails: current)
        }
    }

    private static let frameBatchInterval: Duration = .milliseconds(100)
    private static let stillPixelFactor: CGFloat = 2.4
    private static let pixelBucket: CGFloat = 32
    private static let maxVideoFrames = 32

    private static func bucketed(_ pixels: CGFloat) -> Int {
        guard pixels.isFinite, pixels > 0 else { return Int(pixelBucket) }
        return Int((pixels / pixelBucket).rounded(.up) * pixelBucket)
    }

    private static func nearestImage(in previous: [CaptureThumbnail], slot: Int, of slots: Int) -> CGImage? {
        guard !previous.isEmpty, slots > 0 else { return nil }
        let index = Int((Double(slot) + 0.5) * Double(previous.count) / Double(slots))
        return previous[min(previous.count - 1, max(0, index))].image
    }

    nonisolated static func videoSlotIndices(forFrame frameIndex: Int, of frameCount: Int, in slots: Int) -> Range<Int> {
        guard frameCount > 0, slots > 0, frameIndex >= 0, frameIndex < frameCount else { return 0..<0 }
        guard frameCount < slots else { return frameIndex..<(frameIndex + 1) }
        let lower = frameIndex == 0 ? 0 : (frameIndex * slots) / frameCount
        let upper = frameIndex == frameCount - 1 ? slots : ((frameIndex + 1) * slots) / frameCount
        return lower..<upper
    }

    nonisolated static func slotCount(
        forWidth width: CGFloat,
        height: CGFloat,
        aspectRatio: CGFloat = 4.0 / 3.0
    ) -> Int {
        guard width > 0, height > 0 else { return 0 }
        let idealSlotWidth = height * (aspectRatio > 0 ? aspectRatio : 4.0 / 3.0)
        return max(1, Int((width / (idealSlotWidth + Theme.Strip.gap)).rounded()))
    }

    private struct LoadKey: Hashable {
        let source: CaptureThumbnailSource
        let slotCount: Int
        let revision: AnyHashable?
        let pixelSize: Int
    }
}

struct FrameLabel: View {
    let text: String

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var backing: Double {
        reduceTransparency || contrast == .increased
            ? Theme.Capture.timecodeBackingOpaque
            : Theme.Capture.timecodeBacking
    }

    var body: some View {
        Text(text)
            .font(.system(size: Theme.Capture.timecodeSize, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, Theme.Capture.timecodePaddingHorizontal)
            .padding(.vertical, Theme.Capture.timecodePaddingVertical)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .fill(.black.opacity(backing))
            )
            .padding(Theme.Capture.timecodeInset)
    }
}
