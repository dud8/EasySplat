import SwiftUI

struct CaptureStrip: View {
    let source: CaptureThumbnailSource
    var rows = 1
    var revision: AnyHashable?
    var rowHeightOverride: CGFloat?
    var slotAspectRatio: CGFloat = 4.0 / 3.0
    var cornerRadius: CGFloat = Theme.Radius.small
    var rowLabels: [String] = []

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnails: [CaptureThumbnail] = []
    @State private var loadedKey: LoadKey?
    @State private var showsEmptySlots = false

    private var rowHeight: CGFloat {
        if let rowHeightOverride { return rowHeightOverride }
        return rows > 1 ? Theme.Strip.contactRowHeight : Theme.Strip.height
    }

    private var gap: CGFloat {
        if case .video = source { return 0 }
        return Theme.Strip.gap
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
            let key = LoadKey(source: source, slotCount: perRow * rows, revision: revision)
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
                    let labels = arranged.count == rowLabels.count ? rowLabels : []
                    ForEach(arranged.indices, id: \.self) { row in
                        HStack(spacing: gap) {
                            ForEach(arranged[row]) { thumbnail in
                                Color.clear
                                    .overlay {
                                        Image(decorative: thumbnail.image, scale: displayScale)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                    }
                                    .clipped()
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if labels.indices.contains(row) {
                                FrameLabel(text: labels[row])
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
        if isEmptyAfterLoading { return 0 }
        let shown = loadedPerRow.map {
            Self.arrangedRows(thumbnails, rows: rows, perRow: $0).count
        } ?? rows
        return CGFloat(shown) * rowHeight + CGFloat(shown - 1) * Theme.Strip.gap
    }

    private var loadedPerRow: Int? {
        guard let loadedKey, !thumbnails.isEmpty, rows > 0 else { return nil }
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
        guard key != loadedKey, key.slotCount > 0 else { return }
        if loadedKey != nil, loadedKey?.revision == key.revision {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
        }
        let pixelSize = Int((rowHeight * 2.4 * displayScale).rounded(.up))
        let started = Date()
        let loaded = await CaptureThumbnailLoader.thumbnails(
            for: key.source,
            count: key.slotCount,
            maxPixelSize: pixelSize
        )
        guard !Task.isCancelled else { return }
        withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) {
            thumbnails = loaded
            loadedKey = key
        }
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
    }
}

private struct FrameLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: Theme.Capture.timecodeSize, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .fill(.black.opacity(Theme.Capture.timecodeBacking))
            )
            .padding(Theme.Capture.timecodeInset)
    }
}
