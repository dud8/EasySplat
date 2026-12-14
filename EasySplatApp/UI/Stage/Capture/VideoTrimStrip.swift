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

    func labelWidth(row: Int, handles: VideoTrimRange?) -> CGFloat {
        guard let handles else { return width }
        let start = position(of: handles.startSeconds, side: .leading)
        let end = position(of: handles.endSeconds, side: .trailing)
        let left = start.row == row ? start.x : width
        let right = end.row == row ? end.x - Theme.Capture.trimHandleWidth : width
        return max(0, min(left, right) - Theme.focusRingWidth)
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
        if time <= 0 { return 0 }
        if time >= duration { return duration }
        let increment = byFrame ? frameStep(frameRate) : step
        let value = (time / increment).rounded() * increment
        return min(max(value, 0), duration)
    }

    // a hundredth of the clip per VoiceOver increment, on the tenth-of-a-second grid
    static func accessibilityStep(duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return step }
        return max(step, ((duration / 100) / step).rounded() * step)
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
    static func time(_ seconds: Double, precise: Bool = false) -> String {
        guard seconds.isFinite else { return "Unavailable" }
        let scale = precise ? 1000 : 10
        guard let ticks = Int(exactly: (max(0, seconds) * Double(scale)).rounded()) else { return "Unavailable" }
        let whole = ticks / scale
        let hours = whole / 3600
        let minutes = (whole % 3600) / 60
        let remainder = whole % 60
        let fraction = ticks % scale
        let clock = hours > 0
            ? "\(hours):" + String(format: "%02d:%02d", minutes, remainder)
            : String(format: "%d:%02d", minutes, remainder)
        let separator = Locale.current.decimalSeparator ?? "."
        if precise, !fraction.isMultiple(of: 100) { return clock + separator + String(format: "%03d", fraction) }
        return clock + separator + "\(precise ? fraction / 100 : fraction)"
    }

    static func seconds(_ seconds: Double) -> String {
        ((max(0, seconds) * 10).rounded() / 10).formatted(.number.precision(.fractionLength(1)).grouping(.never))
    }

    static func captionParts(_ range: VideoTrimRange, duration: Double) -> [CaptionPart] {
        let precise = (range.startSeconds * 10 - (range.startSeconds * 10).rounded()).magnitude > 1e-6
            || (range.endSeconds < duration && (range.endSeconds * 10 - (range.endSeconds * 10).rounded()).magnitude > 1e-6)
        return [
            .number(time(range.startSeconds, precise: precise) + "–" + time(range.endSeconds, precise: precise)),
            .word(" of "),
            .number(time(duration, precise: precise)),
        ]
    }

    static func spoken(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "Unavailable" }
        guard let ticks = Int(exactly: (max(0, seconds) * 1000).rounded()) else { return "Unavailable" }
        let hours = ticks / 3_600_000
        let minutes = (ticks % 3_600_000) / 60_000
        let rest = Double(ticks % 60_000) / 1000
        let restText = rest.formatted(.number.precision(.fractionLength(0...3)))
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours) \(hours == 1 ? "hour" : "hours")") }
        if minutes > 0 { parts.append("\(minutes) \(minutes == 1 ? "minute" : "minutes")") }
        if parts.isEmpty || rest > 0 { parts.append("\(restText) \(rest == 1 ? "second" : "seconds")") }
        return parts.joined(separator: " ")
    }
}

struct VideoTrimOverlay: View {
    let url: URL
    let duration: Double
    let startTime: Double
    let frameRate: Double?
    let aspectRatio: CGFloat
    let rows: Int
    let rowHeight: CGFloat
    let range: VideoTrimRange?
    let edit: VideoTrimEditing?

    var body: some View {
        GeometryReader { proxy in
            let geometry = VideoTrimGeometry(
                duration: duration,
                rows: rows,
                width: proxy.size.width,
                rowHeight: rowHeight,
                gap: Theme.Strip.gap
            )
            let handles = edit != nil && VideoTrimSnapping.canTrim(duration: duration)
                ? range ?? VideoTrimSnapping.whole(duration) : nil
            let labels = CaptureWall.rowTimecodes(duration: duration, rows: rows)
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
                ForEach(labels.indices, id: \.self) { row in
                    ViewThatFits(in: .horizontal) {
                        FrameLabel(text: labels[row]).fixedSize()
                        Color.clear
                    }
                    .frame(width: geometry.labelWidth(row: row, handles: handles), height: rowHeight, alignment: .bottomLeading)
                    .offset(y: geometry.rowTop(row))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                if let edit, let handles {
                    VideoTrimHandles(
                        url: url,
                        duration: duration,
                        startTime: startTime,
                        frameRate: frameRate,
                        aspectRatio: aspectRatio,
                        geometry: geometry,
                        range: handles,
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
    var commit: (VideoTrimRange?) -> Void
}

extension FocusedValues {
    @Entry var videoTrimHandleFocused: Bool?
}

private struct VideoTrimHandles: View {
    let url: URL
    let duration: Double
    let startTime: Double
    let frameRate: Double?
    let aspectRatio: CGFloat
    let geometry: VideoTrimGeometry
    let range: VideoTrimRange
    let edit: VideoTrimEditing

    private struct ActiveDrag {
        var side: VideoTrimGeometry.Side
        var start: VideoTrimRange
    }

    @StateObject private var scrubber: VideoFrameScrubber
    @State private var activeDrag: ActiveDrag?
    @FocusState private var focused: VideoTrimGeometry.Side?

    init(
        url: URL,
        duration: Double,
        startTime: Double,
        frameRate: Double?,
        aspectRatio: CGFloat,
        geometry: VideoTrimGeometry,
        range: VideoTrimRange,
        edit: VideoTrimEditing
    ) {
        self.url = url
        self.duration = duration
        self.startTime = startTime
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
            if let dragging = activeDrag?.side {
                bubble(for: dragging)
                    .transition(.opacity)
            }
        }
        .animation(Theme.Motion.dissolve, value: activeDrag != nil)
        .onDisappear {
            scrubber.cancel()
            if activeDrag != nil {
                activeDrag = nil
                edit.endPreview()
            }
        }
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
        return TrimHandleBar(side: side, isActive: activeDrag?.side == side, isFocused: focused == side)
            .frame(width: barWidth, height: geometry.rowHeight)
            .frame(width: hitWidth, height: geometry.rowHeight)
            .contentShape(Rectangle())
            .offset(x: barX + barWidth / 2 - hitWidth / 2, y: geometry.rowTop(position.row))
            .pointerStyle(.columnResize)
            .gesture(drag(side))
            .focusable()
            .focusEffectDisabled()
            .focused($focused, equals: side)
            .focusedValue(\.videoTrimHandleFocused, true)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                let byFrame = press.modifiers.contains(.option)
                let step = byFrame ? VideoTrimSnapping.frameStep(frameRate)
                    : press.modifiers.contains(.shift) ? VideoTrimSnapping.largeStep : VideoTrimSnapping.step
                nudge(side, by: press.key == .leftArrow ? -step : step)
                return .handled
            }
            .onKeyPress(keys: [.home, .end]) { press in
                move(side, to: press.key == .home ? 0 : duration)
                return .handled
            }
            .accessibilityRepresentation {
                Slider(
                    value: Binding(get: { time(of: side) }, set: { move(side, to: $0) }),
                    in: 0...duration, step: VideoTrimSnapping.accessibilityStep(duration: duration)
                ) { Text(side == .leading ? "Start" : "End") }
                .accessibilityValue(VideoTrimText.spoken(time(of: side)))
                .accessibilityActions {
                    let frame = VideoTrimSnapping.frameStep(frameRate)
                    Button("Back One Frame") { nudge(side, by: -frame) }
                    Button("Forward One Frame") { nudge(side, by: frame) }
                    Button("Back One Second") { nudge(side, by: -VideoTrimSnapping.largeStep) }
                    Button("Forward One Second") { nudge(side, by: VideoTrimSnapping.largeStep) }
                }
            }
    }

    private func drag(_ side: VideoTrimGeometry.Side) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(VideoTrimSpace.name))
            .onChanged { value in
                let drag = activeDrag ?? {
                    focused = side
                    let created = ActiveDrag(side: side, start: range)
                    activeDrag = created
                    return created
                }()
                let next = trim(for: value, side: side, startingAt: drag.start)
                edit.preview(next)
                let relativeTime = (next ?? VideoTrimSnapping.whole(duration)).time(of: side, frameRate: frameRate)
                scrubber.request(startTime + relativeTime)
            }
            .onEnded { value in
                guard let drag = activeDrag else { return }
                let final = trim(for: value, side: side, startingAt: drag.start)
                activeDrag = nil
                scrubber.cancel()
                if final != VideoTrimSnapping.normalized(drag.start, duration: duration) {
                    edit.commit(final)
                }
                edit.endPreview()
            }
    }

    private func trim(
        for drag: DragGesture.Value,
        side: VideoTrimGeometry.Side,
        startingAt start: VideoTrimRange
    ) -> VideoTrimRange? {
        guard drag.location != drag.startLocation else {
            return VideoTrimSnapping.normalized(start, duration: duration)
        }
        guard drag.translation != .zero else { return VideoTrimSnapping.normalized(start, duration: duration) }
        let initialTime = side == .leading ? start.startSeconds : start.endSeconds
        let initialPosition = geometry.position(of: initialTime, side: side)
        let point = CGPoint(x: initialPosition.x + drag.translation.width, y: drag.location.y)
        let raw = geometry.time(at: point)
        let byFrame = NSEvent.modifierFlags.contains(.option)
        let snapped = VideoTrimSnapping.snapped(raw, frameRate: frameRate, byFrame: byFrame, duration: duration)
        return VideoTrimSnapping.moving(side, of: start, to: snapped, duration: duration)
    }

    private func nudge(_ side: VideoTrimGeometry.Side, by delta: Double) {
        move(side, to: time(of: side) + delta)
    }

    private func move(_ side: VideoTrimGeometry.Side, to target: Double) {
        edit.commit(VideoTrimSnapping.moving(side, of: range, to: target, duration: duration))
    }

    private func bubble(for side: VideoTrimGeometry.Side) -> some View {
        let position = geometry.position(of: time(of: side), side: side)
        let gap = Theme.Capture.trimPreviewSpacing
        let height = min(Theme.Capture.trimPreviewWidth / aspectRatio, max(0, geometry.rowHeight - 2 * gap))
        let width = height * aspectRatio
        let offset = Theme.Capture.trimHandleHitWidth / 2 + gap
        let x = position.x < geometry.width / 2 ? position.x + offset : position.x - offset - width
        let y = geometry.rowTop(position.row) + (geometry.rowHeight - height) / 2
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

    @Environment(\.displayScale) private var displayScale

    // a whole number of device pixels, so the grip stays crisp at 1x
    private var gripWidth: CGFloat {
        max(1, (1.5 * displayScale).rounded()) / max(displayScale, 1)
    }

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
                .frame(width: gripWidth, height: Theme.Capture.trimGripHeight)
        }
        .animation(Theme.Motion.state(.pressing(isActive))) {
            $0.brightness(isActive ? Self.pressedBrightness : 0)
        }
        .shadow(color: .black.opacity(0.35), radius: 1.5)
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(Theme.focusRing, lineWidth: Theme.focusRingWidth)
                    .padding(-Theme.focusRingWidth)
            }
        }
    }
}

private struct VideoTrimPreview: View {
    let image: CGImage?

    @Environment(\.displayScale) private var displayScale
    @Environment(\.pixelLength) private var pixelLength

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
                .strokeBorder(.white.opacity(0.3), lineWidth: pixelLength)
        }
    }
}
