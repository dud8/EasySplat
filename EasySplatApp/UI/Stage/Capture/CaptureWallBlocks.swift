import AppKit
import EasySplatCore
import Observation
import SwiftUI

@MainActor
@Observable
private final class VideoTrimPreviewState {
    enum Preview {
        case none
        case range(VideoTrimRange?)
    }

    var preview: Preview = .none

    func resolved(fallback: VideoTrimRange?) -> VideoTrimRange? {
        switch preview {
        case .none: fallback
        case .range(let range): range
        }
    }
}

struct VideoBlock: View {
    let video: CaptureWallItems.Video
    let rowHeight: CGFloat
    let rows: Int
    let isSelected: Bool
    let actions: CaptureItemActions?
    let setTrim: ((VideoTrimRange?) -> Void)?

    private var url: URL { video.url }

    @State private var details: VideoDetails?
    // kept out of VideoBlock.body so dragging a handle does not re-evaluate CaptureStrip
    @State private var trimPreview = VideoTrimPreviewState()

    private var committedTrim: VideoTrimRange? {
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
            VideoCaptionLine(
                name: video.name,
                details: details,
                committedTrim: committedTrim,
                trimPreview: trimPreview,
                setTrim: setTrim,
                remove: actions?.remove
            )
        }
        .task(id: url) {
            let loaded = await CaptureThumbnailLoader.videoDetails(url: url)
            guard !Task.isCancelled else { return }
            details = loaded
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(video.name)
        .accessibilityValue(isUnreadable ? "Preview unavailable" : "")
    }

    private var isUnreadable: Bool {
        details != nil && details?.duration == nil
    }

    private var stripHeight: CGFloat {
        rowHeight * CGFloat(rows) + Theme.Strip.gap * CGFloat(rows - 1)
    }

    @ViewBuilder
    private var strip: some View {
        if isUnreadable {
            // keeps the height the wall reserved, with the name and warning a photo tile shows
            TilePlaceholder()
                .frame(height: stripHeight)
                .overlay {
                    SelectionWarning(message: video.name, compact: true)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, Theme.Capture.captionGap)
                }
                .accessibilityHidden(true)
        } else if let details {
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
                    VideoTrimOverlayHost(
                        url: url,
                        duration: duration,
                        startTime: details.startTime,
                        frameRate: details.frameRate,
                        aspectRatio: details.aspectRatio ?? 16.0 / 9.0,
                        rows: rows,
                        rowHeight: rowHeight,
                        committedTrim: committedTrim,
                        trimPreview: trimPreview,
                        setTrim: setTrim
                    )
                }
            }
        } else {
            TilePlaceholder(delayed: true)
                .frame(height: stripHeight)
        }
    }

    private var resetTrim: (() -> Void)? {
        guard let setTrim, committedTrim != nil else { return nil }
        return { setTrim(nil) }
    }
}

private struct VideoTrimOverlayHost: View {
    let url: URL
    let duration: Double
    let startTime: Double
    let frameRate: Double?
    let aspectRatio: CGFloat
    let rows: Int
    let rowHeight: CGFloat
    let committedTrim: VideoTrimRange?
    let trimPreview: VideoTrimPreviewState
    let setTrim: ((VideoTrimRange?) -> Void)?

    var body: some View {
        let range = trimPreview.resolved(fallback: committedTrim)
        VideoTrimOverlay(
            url: url,
            duration: duration,
            startTime: startTime,
            frameRate: frameRate,
            aspectRatio: aspectRatio,
            rows: rows,
            rowHeight: rowHeight,
            range: range,
            edit: setTrim.map { setTrim in
                VideoTrimEditing(
                    preview: { trimPreview.preview = .range($0) },
                    endPreview: { trimPreview.preview = .none },
                    commit: { trim in
                        let sourceTrim = trim.map {
                            VideoTrimRange(
                                startSeconds: startTime + $0.startSeconds,
                                endSeconds: startTime + $0.endSeconds
                            )
                        }
                        setTrim(sourceTrim)
                    }
                )
            }
        )
    }
}

private struct VideoCaptionLine: View {
    let name: String
    let details: VideoDetails?
    let committedTrim: VideoTrimRange?
    let trimPreview: VideoTrimPreviewState
    let setTrim: ((VideoTrimRange?) -> Void)?
    let remove: (() -> Void)?

    var body: some View {
        let shownTrim = trimPreview.resolved(fallback: committedTrim)
        let captionDetails: [CaptionPart] = {
            guard let details else { return [] }
            if let trim = shownTrim, let duration = details.duration {
                return VideoTrimText.captionParts(trim, duration: duration)
            }
            return CaptureWall.videoDetailParts(details)
        }()
        let reset: (() -> Void)? = setTrim.flatMap { setTrim in
            shownTrim == nil ? nil : { setTrim(nil) }
        }
        CaptionLine(
            name: name,
            details: captionDetails,
            reset: reset,
            remove: remove,
            removalLabel: "Remove \(name)"
        )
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
                .modifier(BlockInteraction(actions: actions, url: dataset.selectedURL, resetTrim: nil))
            }
            CaptionLine(
                name: dataset.name,
                details: CaptureWall.datasetCountParts(dataset.imageCount),
                remove: actions?.remove,
                removalLabel: "Remove \(dataset.name)"
            )
            .overlay {
                if dataset.imageDirectories == nil, isSelected { StageSelectionRing(placement: .outside) }
            }
            .modifier(BlockInteraction(
                actions: dataset.imageDirectories == nil ? actions : nil, url: dataset.selectedURL, resetTrim: nil
            ))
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
                    Button(
                        actions.selectionCount > 1 ? "Remove \(actions.selectionCount.formatted()) Items" : "Remove",
                        action: actions.remove
                    )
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
