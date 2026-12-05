import AppKit
import EasySplatCore
import SwiftUI

struct VideoTrimGeometry: Equatable {
    var duration: Double
    var rows: Int
    var width: CGFloat
    var rowHeight: CGFloat
    var gap: CGFloat

    enum Side {
        case leading
        case trailing
    }

    private var rowSeconds: Double { duration / Double(max(1, rows)) }

    func rowTop(_ row: Int) -> CGFloat {
        CGFloat(row) * (rowHeight + gap)
    }

    func position(of time: Double, side: Side) -> (row: Int, x: CGFloat) {
        guard duration > 0, rows > 0, width > 0 else { return (0, 0) }
        let clamped = min(max(time, 0), duration)
        let place = clamped / rowSeconds
        let row: Int
        switch side {
        case .leading: row = Int(place.rounded(.down))
        case .trailing: row = Int(place.rounded(.up)) - 1
        }
        let bounded = min(max(row, 0), rows - 1)
        let fraction = min(max(place - Double(bounded), 0), 1)
        return (bounded, CGFloat(fraction) * width)
    }

    func time(at point: CGPoint) -> Double {
        guard duration > 0, rows > 0, width > 0 else { return 0 }
        let pitch = rowHeight + gap
        let row = min(max(Int(((point.y + gap / 2) / pitch).rounded(.down)), 0), rows - 1)
        let fraction = min(max(Double(point.x / width), 0), 1)
        return min(duration, (Double(row) + fraction) * rowSeconds)
    }

    func dimmedRects(for range: VideoTrimRange) -> [CGRect] {
        rects(covering: [(0.0, range.startSeconds), (range.endSeconds, duration)])
    }

    func keptRects(for range: VideoTrimRange) -> [CGRect] {
        rects(covering: [(range.startSeconds, range.endSeconds)])
    }

    private func rects(covering spans: [(Double, Double)]) -> [CGRect] {
        guard duration > 0, rows > 0, width > 0 else { return [] }
        var rects: [CGRect] = []
        for span in spans where span.1 > span.0 {
            for row in 0..<rows {
                let rowStart = Double(row) * rowSeconds
                let lower = max(span.0, rowStart)
                let upper = min(span.1, rowStart + rowSeconds)
                guard upper > lower else { continue }
                let minX = CGFloat((lower - rowStart) / rowSeconds) * width
                let maxX = CGFloat((upper - rowStart) / rowSeconds) * width
                rects.append(CGRect(x: minX, y: rowTop(row), width: maxX - minX, height: rowHeight))
            }
        }
        return rects
    }
}

enum VideoTrimSnapping {
    static let step: Double = 0.1
    static let largeStep: Double = 1

    static func snapped(_ time: Double, frameRate: Double?, byFrame: Bool, duration: Double) -> Double {
        let increment = byFrame ? frameStep(frameRate) : step
        let value = (time / increment).rounded() * increment
        return min(max(value, 0), duration)
    }

    static func frameStep(_ frameRate: Double?) -> Double {
        guard let frameRate, frameRate.isFinite, frameRate > 0 else { return 1.0 / 30 }
        return 1 / frameRate
    }

    static func canTrim(duration: Double?) -> Bool {
        guard let duration, duration.isFinite else { return false }
        return duration > VideoTrimRange.minimumKeptSeconds + step / 2
    }

    static func moving(
        _ side: VideoTrimGeometry.Side,
        of range: VideoTrimRange,
        to time: Double,
        duration: Double
    ) -> VideoTrimRange? {
        var next = range
        switch side {
        case .leading:
            next.startSeconds = min(max(time, 0), range.endSeconds - VideoTrimRange.minimumKeptSeconds)
            next.startSeconds = max(0, next.startSeconds)
        case .trailing:
            next.endSeconds = max(min(time, duration), range.startSeconds + VideoTrimRange.minimumKeptSeconds)
            next.endSeconds = min(duration, next.endSeconds)
        }
        return normalized(next, duration: duration)
    }

    static func normalized(_ range: VideoTrimRange?, duration: Double) -> VideoTrimRange? {
        guard let range, !range.coversWhole(durationSeconds: duration) else { return nil }
        return range
    }

    static func whole(_ duration: Double) -> VideoTrimRange {
        VideoTrimRange(startSeconds: 0, endSeconds: duration)
    }
}

enum VideoTrimText {
    static func time(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        let whole = tenths / 10
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let remainder = whole % 60
        let fraction = tenths % 10
        return hours > 0
            ? String(format: "%d:%02d:%02d.%d", hours, minutes, remainder, fraction)
            : String(format: "%d:%02d.%d", minutes, remainder, fraction)
    }

    static func seconds(_ seconds: Double) -> String {
        String(format: "%.1f", (max(0, seconds) * 10).rounded() / 10)
    }

    static func captionParts(_ range: VideoTrimRange, duration: Double) -> [CaptionPart] {
        [
            .number(time(range.startSeconds) + "–" + time(range.endSeconds)),
            .word(" of "),
            .number(CaptureThumbnailLoader.durationText(seconds: duration)),
        ]
    }

    static func spoken(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        let minutes = tenths / 600
        let rest = Double(tenths % 600) / 10
        let restText = rest == rest.rounded() ? String(Int(rest)) : String(format: "%.1f", rest)
        let secondsText = "\(restText) \(rest == 1 ? "second" : "seconds")"
        guard minutes > 0 else { return secondsText }
        return "\(minutes) \(minutes == 1 ? "minute" : "minutes") \(secondsText)"
    }
}

struct VideoTrimOverlay: View {
    let url: URL
    let duration: Double
    let frameRate: Double?
    let aspectRatio: CGFloat
    let rows: Int
    let rowHeight: CGFloat
    let range: VideoTrimRange?
    let edit: VideoTrimEditing?

    var body: some View {
        GeometryReader { proxy in
            // TODO: pass decoded row count up directly, guessing from height is gross
            let drawnRows = max(1, min(rows, Int(((proxy.size.height + Theme.Strip.gap) / (rowHeight + Theme.Strip.gap)).rounded())))
            let geometry = VideoTrimGeometry(
                duration: duration,
                rows: drawnRows,
                width: proxy.size.width,
                rowHeight: rowHeight,
                gap: Theme.Strip.gap
            )
            ZStack(alignment: .topLeading) {
                if let range {
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(geometry.dimmedRects(for: range).enumerated()), id: \.offset) { _, rect in
                            Rectangle()
                                .fill(.black.opacity(Theme.Capture.trimDimming))
                                .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Capture.tileRadius, style: .continuous))
                    .allowsHitTesting(false)
                    if edit != nil {
                        ForEach(Array(geometry.keptRects(for: range).enumerated()), id: \.offset) { _, rect in
                            VStack(spacing: 0) {
                                Rectangle().fill(Theme.Capture.trimColor).frame(height: Theme.Capture.trimRailWidth)
                                Spacer(minLength: 0)
                                Rectangle().fill(Theme.Capture.trimColor).frame(height: Theme.Capture.trimRailWidth)
                            }
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                        }
                        .allowsHitTesting(false)
                    }
                }
                if let edit, VideoTrimSnapping.canTrim(duration: duration) {
                    VideoTrimHandles(
                        url: url,
                        duration: duration,
                        frameRate: frameRate,
                        aspectRatio: aspectRatio,
                        geometry: geometry,
                        range: range ?? VideoTrimSnapping.whole(duration),
                        edit: edit
                    )
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .coordinateSpace(.named(VideoTrimSpace.name))
        }
    }
}

struct VideoTrimEditing {
    var preview: (VideoTrimRange?) -> Void
    var endPreview: () -> Void
    var commit: (VideoTrimRange?, UndoManager?) -> Void
}

private struct VideoTrimHandles: View {
    let url: URL
    let duration: Double
    let frameRate: Double?
    let aspectRatio: CGFloat
    let geometry: VideoTrimGeometry
    let range: VideoTrimRange
    let edit: VideoTrimEditing

    @Environment(\.undoManager) private var undoManager
    @StateObject private var scrubber: VideoFrameScrubber
    @State private var dragging: VideoTrimGeometry.Side?
    @State private var dragStart: VideoTrimRange?
    @FocusState private var focused: VideoTrimGeometry.Side?

    init(
        url: URL,
        duration: Double,
        frameRate: Double?,
        aspectRatio: CGFloat,
        geometry: VideoTrimGeometry,
        range: VideoTrimRange,
        edit: VideoTrimEditing
    ) {
        self.url = url
        self.duration = duration
        self.frameRate = frameRate
        self.aspectRatio = aspectRatio
        self.geometry = geometry
        self.range = range
        self.edit = edit
        _scrubber = StateObject(wrappedValue: VideoFrameScrubber(
            url: url,
            maxPixelSize: Theme.Capture.trimPreviewPixelSize,
            frameRate: frameRate
        ))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            handle(.leading)
            handle(.trailing)
            if let dragging {
                bubble(for: dragging)
                    .transition(.opacity)
            }
        }
        .animation(Theme.Motion.dissolve, value: dragging != nil)
        .onDisappear { scrubber.cancel() }
    }

    private func time(of side: VideoTrimGeometry.Side) -> Double {
        side == .leading ? range.startSeconds : range.endSeconds
    }

    private func handle(_ side: VideoTrimGeometry.Side) -> some View {
        let position = geometry.position(of: time(of: side), side: side)
        let barWidth = Theme.Capture.trimHandleWidth
        let barX = side == .leading
            ? min(position.x, geometry.width - barWidth)
            : max(position.x - barWidth, 0)
        let hitWidth = Theme.Capture.trimHandleHitWidth
        return TrimHandleBar(side: side, isActive: dragging == side, isFocused: focused == side)
            .frame(width: barWidth, height: geometry.rowHeight)
            .frame(width: hitWidth, height: geometry.rowHeight)
            .contentShape(Rectangle())
            .offset(x: barX + barWidth / 2 - hitWidth / 2, y: geometry.rowTop(position.row))
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(drag(side))
            .focusable()
            .focusEffectDisabled()
            .focused($focused, equals: side)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                let step = press.modifiers.contains(.shift) ? VideoTrimSnapping.largeStep : VideoTrimSnapping.step
                nudge(side, by: press.key == .leftArrow ? -step : step)
                return .handled
            }
            .onKeyPress(keys: [.home, .end]) { _ in
                reset(side)
                return .handled
            }
            .accessibilityElement()
            .accessibilityLabel(side == .leading ? "Start" : "End")
            .accessibilityValue(VideoTrimText.spoken(time(of: side)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: nudge(side, by: VideoTrimSnapping.step)
                case .decrement: nudge(side, by: -VideoTrimSnapping.step)
                @unknown default: break
                }
            }
    }

    private func drag(_ side: VideoTrimGeometry.Side) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(VideoTrimSpace.name))
            .onChanged { value in
                if dragging == nil {
                    dragging = side
                    dragStart = VideoTrimSnapping.normalized(range, duration: duration)
                    focused = side
                }
                let byFrame = NSEvent.modifierFlags.contains(.option)
                let raw = geometry.time(at: value.location)
                let snapped = VideoTrimSnapping.snapped(raw, frameRate: frameRate, byFrame: byFrame, duration: duration)
                let next = VideoTrimSnapping.moving(side, of: range, to: snapped, duration: duration)
                edit.preview(next)
                scrubber.request((next ?? VideoTrimSnapping.whole(duration)).time(of: side, frameRate: frameRate))
            }
            .onEnded { _ in
                let start = dragStart
                dragging = nil
                dragStart = nil
                let final = VideoTrimSnapping.normalized(range, duration: duration)
                if final != start { edit.commit(final, undoManager) }
                edit.endPreview()
            }
    }

    private func nudge(_ side: VideoTrimGeometry.Side, by delta: Double) {
        let target = VideoTrimSnapping.snapped(time(of: side) + delta, frameRate: frameRate, byFrame: false, duration: duration)
        edit.commit(VideoTrimSnapping.moving(side, of: range, to: target, duration: duration), undoManager)
    }

    private func reset(_ side: VideoTrimGeometry.Side) {
        edit.commit(VideoTrimSnapping.moving(side, of: range, to: side == .leading ? 0 : duration, duration: duration), undoManager)
    }

    private func bubble(for side: VideoTrimGeometry.Side) -> some View {
        let position = geometry.position(of: time(of: side), side: side)
        let width = Theme.Capture.trimPreviewWidth
        let height = width / max(aspectRatio, 0.3)
        let x = min(max(position.x - width / 2, 0), max(0, geometry.width - width))
        let y = geometry.rowTop(position.row) - height - Theme.Capture.trimPreviewSpacing
        return VideoTrimPreview(image: scrubber.image)
            .frame(width: width, height: height)
            .offset(x: x, y: y)
            .allowsHitTesting(false)
    }
}

enum VideoTrimSpace {
    static let name = "videoTrimStrip"
}

private extension VideoTrimRange {
    func time(of side: VideoTrimGeometry.Side, frameRate: Double?) -> Double {
        switch side {
        case .leading: startSeconds
        case .trailing: max(startSeconds, endSeconds - VideoTrimSnapping.frameStep(frameRate) / 2)
        }
    }
}

private struct TrimHandleBar: View {
    let side: VideoTrimGeometry.Side
    let isActive: Bool
    let isFocused: Bool

    static let pressedBrightness: Double = -0.15

    var body: some View {
        ZStack {
            UnevenRoundedRectangle(
                topLeadingRadius: side == .leading ? 2 : 0,
                bottomLeadingRadius: side == .leading ? 2 : 0,
                bottomTrailingRadius: side == .trailing ? 2 : 0,
                topTrailingRadius: side == .trailing ? 2 : 0,
                style: .continuous
            )
            .fill(Theme.Capture.trimColor)
            Capsule()
                .fill(.black.opacity(0.55))
                .frame(width: 1.5, height: Theme.Capture.trimGripHeight)
        }
        .animation(Theme.Motion.state(.pressing(isActive))) {
            $0.brightness(isActive ? Self.pressedBrightness : 0)
        }
        .shadow(color: .black.opacity(0.35), radius: 1.5)
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(-3)
            }
        }
    }
}

private struct VideoTrimPreview: View {
    let image: CGImage?

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            Rectangle().fill(.black)
            if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Capture.tileRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Capture.tileRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.3), lineWidth: 0.5)
        }
    }
}
