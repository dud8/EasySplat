import AppKit
import EasySplatCore
import SwiftUI

struct VideoBlock: View {
    let video: CaptureWallItems.Video
    let rowHeight: CGFloat
    let rows: Int
    let isSelected: Bool
    let actions: CaptureItemActions?
    let setTrim: ((VideoTrimRange?, UndoManager?) -> Void)?

    private var url: URL { video.url }

    @State private var details: VideoDetails?
    @State private var draggedTrim: VideoTrimRange??
    @Environment(\.undoManager) private var undoManager

    private var shownTrim: VideoTrimRange? {
        if let draggedTrim { return draggedTrim }
        guard let trim = video.trim else { return nil }
        let startTime = details?.startTime ?? 0
        return VideoTrimRange(startSeconds: trim.startSeconds - startTime, endSeconds: trim.endSeconds - startTime)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Capture.captionSpacing) {
            strip
                .overlay {
                    if isSelected { StageSelectionRing(placement: .outside) }
                }
                .modifier(BlockInteraction(actions: actions, url: url, resetTrim: resetTrim))
            CaptionLine(
                name: video.name,
                details: captionDetails,
                reset: resetTrim,
                remove: actions?.remove,
                removalLabel: "Remove \(video.name)"
            )
        }
        .task(id: url) {
            details = await CaptureThumbnailLoader.videoDetails(url: url)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(video.name)
    }

    @ViewBuilder
    private var strip: some View {
        if let details {
            CaptureStrip(
                source: .video(url, timeline: details.timeline),
                rows: rows,
                rowHeightOverride: rowHeight,
                slotAspectRatio: details.aspectRatio ?? 16.0 / 9.0,
                cornerRadius: Theme.Capture.tileRadius
            )
            .onTapGesture(count: 2) { actions?.quickLook() }
            .overlay {
                if let duration = details.duration {
                    VideoTrimOverlay(
                        url: url,
                        duration: duration,
                        startTime: details.startTime,
                        frameRate: details.frameRate,
                        aspectRatio: details.aspectRatio ?? 16.0 / 9.0,
                        rows: rows,
                        rowHeight: rowHeight,
                        range: shownTrim,
                        edit: setTrim.map { setTrim in
                            VideoTrimEditing(
                                preview: { draggedTrim = .some($0) },
                                endPreview: { draggedTrim = nil },
                                commit: { trim, undoManager in
                                    let sourceTrim = trim.map {
                                        VideoTrimRange(
                                            startSeconds: details.startTime + $0.startSeconds,
                                            endSeconds: details.startTime + $0.endSeconds
                                        )
                                    }
                                    setTrim(sourceTrim, undoManager)
                                }
                            )
                        }
                    )
                }
            }
        } else {
            TilePlaceholder(delayed: true)
                .frame(height: rowHeight * CGFloat(rows) + Theme.Strip.gap * CGFloat(rows - 1))
        }
    }

    private var resetTrim: (() -> Void)? {
        guard let setTrim, shownTrim != nil else { return nil }
        return { setTrim(nil, undoManager) }
    }

    private var captionDetails: [CaptionPart] {
        guard let details else { return [] }
        if let trim = shownTrim, let duration = details.duration {
            return VideoTrimText.captionParts(trim, duration: duration)
        }
        return CaptureWall.videoDetailParts(details)
    }
}

struct DatasetBlock: View {
    let dataset: CaptureWallItems.Dataset
    let rowHeight: CGFloat
    let isSelected: Bool
    let actions: CaptureItemActions?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Capture.captionSpacing) {
            if let directories = dataset.imageDirectories {
                CaptureStrip(
                    source: .directories(directories),
                    rows: 2,
                    rowHeightOverride: rowHeight,
                    cornerRadius: Theme.Capture.tileRadius
                )
                .overlay {
                    if isSelected { StageSelectionRing(placement: .outside) }
                }
                .modifier(BlockInteraction(actions: actions, url: directories.first, resetTrim: nil))
            }
            CaptionLine(
                name: dataset.name,
                details: CaptureWall.datasetCountParts(dataset.imageCount),
                remove: actions?.remove,
                removalLabel: "Remove \(dataset.name)"
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(dataset.name)
    }
}

private struct BlockInteraction: ViewModifier {
    let actions: CaptureItemActions?
    let url: URL?
    let resetTrim: (() -> Void)?

    func body(content: Content) -> some View {
        if let actions {
            content
                .contentShape(Rectangle())
                .onPress { actions.click() }
                .contextMenu {
                    if let url {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    if let resetTrim {
                        Button("Reset Trim", action: resetTrim)
                    }
                    Divider()
                    Button(actions.selectionCount > 1 ? "Remove \(actions.selectionCount) Items" : "Remove", action: actions.remove)
                }
        } else {
            content
        }
    }
}

private struct CaptionLine: View {
    var name: String
    var details: [CaptionPart]
    var reset: (() -> Void)?
    var remove: (() -> Void)?
    let removalLabel: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Capture.captionGap) {
            Text(name)
                .font(.system(size: Theme.Capture.captionSize))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
            if !details.isEmpty {
                Text(captionParts: details, size: Theme.Capture.metadataSize)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            Spacer(minLength: Theme.Capture.captionSpacing)
            Group {
                if let reset {
                    Button("Reset", action: reset)
                        .accessibilityLabel("Reset trim")
                }
                if let remove {
                    Button("Remove", action: remove)
                        .accessibilityLabel(removalLabel)
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tint)
            .font(.system(size: Theme.Capture.metadataSize))
        }
        .frame(height: Theme.Capture.captionLineHeight)
    }
}
