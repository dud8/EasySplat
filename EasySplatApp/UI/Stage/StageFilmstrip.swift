import AppKit
import CoreGraphics
import SwiftUI

enum StageFilmstripMetrics {
    static let height: CGFloat = 54
    static let gap: CGFloat = 3
    static let cornerRadius = Theme.Radius.small
    static let verticalPadding: CGFloat = 8
    static let edgePadding = Theme.Stage.inset
    static let markHeight: CGFloat = 2
    // an outlier's mark with Differentiate Without Color, so it does not rest on amber alone
    static let markHeightEmphasised: CGFloat = 4
    static let markGap: CGFloat = 3
    static let cellHeight = height + markGap + markHeight
    static let captionHeight: CGFloat = 22
    static let unplacedOpacity: Double = 0.3
    static let selectedOutlineWidth: CGFloat = 2
    static let hoveredOutlineWidth: CGFloat = 1
    static let fallbackAspectRatio: CGFloat = 4.0 / 3.0
    static let pixelBucket = 32

    static func markSlotHeight(differentiatesWithoutColor: Bool) -> CGFloat {
        differentiatesWithoutColor ? markHeightEmphasised : markHeight
    }

    static func cellHeight(differentiatesWithoutColor: Bool) -> CGFloat {
        height + markGap + markSlotHeight(differentiatesWithoutColor: differentiatesWithoutColor)
    }

    static func cellWidth(_ frame: StageFrame, fallbackAspect: CGFloat) -> CGFloat {
        let aspect = frame.aspectRatio.flatMap { $0.isFinite && $0 > 0 ? CGFloat($0) : nil } ?? fallbackAspect
        return (height * aspect).rounded()
    }
}

struct StageFilmstripPane: View {
    @ObservedObject var scene: StageScene
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiatesWithoutColor

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            caption
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: StageFilmstripMetrics.captionHeight)
                .padding(.horizontal, StageFilmstripMetrics.edgePadding)
            StageFilmstrip(scene: scene)
                .frame(height: StageFilmstripMetrics.cellHeight(differentiatesWithoutColor: differentiatesWithoutColor))
                .padding(.bottom, StageFilmstripMetrics.verticalPadding)
        }
        .background(Theme.Stage.pane)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(scene.stillsAreVideoFrames ? "Frames" : "Photos")
        .accessibilityIdentifier("stage.frames")
    }

    // a long name gives way in its middle; the position and the error always show
    private var caption: some View {
        let chosen = scene.lockedFrame ?? scene.selectedFrameName.flatMap(scene.frame(named:))
        let parts = chosen.map { frame in
            StagePhotoCaption.parts(
                name: scene.displayName(of: frame),
                position: (scene.position(of: frame.name) ?? 0) + 1,
                count: scene.frames.count,
                frame: frame
            )
        }
        return HStack(spacing: 0) {
            Text(verbatim: parts?.name ?? "")
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: parts?.detail ?? "")
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(1)
        }
        .font(.system(size: Theme.FontSize.caption))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.map { $0.name + $0.detail } ?? "")
        .accessibilityHidden(parts == nil)
        .accessibilityIdentifier("stage.photoCaption")
    }
}

enum StagePhotoCaption {
    nonisolated static func text(name: String, position: Int, count: Int, frame: StageFrame) -> String {
        let parts = parts(name: name, position: position, count: count, frame: frame)
        return parts.name + parts.detail
    }

    /// `name` is the file's own name, which may be cut; `detail` is everything after it
    nonisolated static func parts(
        name: String,
        position: Int,
        count: Int,
        frame: StageFrame
    ) -> (name: String, detail: String) {
        let place = placeParts(name: name, position: position, count: count)
        let detail: String
        switch frame.registration {
        case .registered:
            let approximate = frame.comparisonImageURL != nil && !frame.comparisonIsExact ? ", approximate" : ""
            if let error = frame.meanReprojectionError, error.isFinite {
                detail = ", error \(StageFrame.formattedResidual(error)) px" + approximate
            } else {
                detail = approximate
            }
        case .unregistered:
            detail = ", not placed"
        case .unknown:
            detail = ""
        }
        return (place.name, place.detail + detail)
    }

    nonisolated static func place(name: String, position: Int, count: Int) -> String {
        let parts = placeParts(name: name, position: position, count: count)
        return parts.name + parts.detail
    }

    private nonisolated static func placeParts(name: String, position: Int, count: Int) -> (name: String, detail: String) {
        let number = position.formatted()
        let total = count.formatted()
        // made-up names are matched whole: a grouped number like 1.234 would read as a file extension
        if name.hasPrefix("Frame \(number) at "), let time = name.range(of: " at ") {
            return ("", "\(name[..<time.lowerBound]) of \(total)\(name[time.lowerBound...])")
        }
        if name == "Photo \(number)" || name == "Frame \(number)" {
            return ("", "\(name) of \(total)")
        }
        let stem = (name as NSString).deletingPathExtension
        // isolated, so a right-to-left name cannot reorder the numbers after it
        return ("\u{2068}" + stem + "\u{2069}", ", \(number) of \(total)")
    }
}

enum StageFrameStanding: Equatable {
    case notPlaced
    case unknown
    case placed(emphasis: Double, standsOut: Bool)

    static let outlierRatio: Float = 2
    static let outlierFloor: Float = 0.5

    static func standings(of frames: [StageFrame]) -> [String: StageFrameStanding] {
        let errors = frames.compactMap { $0.isRegistered ? $0.meanReprojectionError : nil }
            .filter(\.isFinite)
            .sorted()
        let median = errors.isEmpty ? 0 : errors[errors.count / 2]
        let low = errors.first ?? 0
        let high = errors.last ?? 0
        var result: [String: StageFrameStanding] = [:]
        for frame in frames {
            switch frame.registration {
            case .unregistered:
                result[frame.name] = .notPlaced
            case .unknown:
                result[frame.name] = .unknown
            case .registered:
                guard let error = frame.meanReprojectionError, error.isFinite else {
                    result[frame.name] = .unknown
                    continue
                }
                let emphasis = high > low ? Double((error - low) / (high - low)) : 0
                let standsOut = error > max(median * outlierRatio, outlierFloor)
                result[frame.name] = .placed(emphasis: emphasis, standsOut: standsOut)
            }
        }
        return result
    }

    static func caption(name: String, frame: StageFrame) -> String {
        switch frame.registration {
        case .registered:
            guard let error = frame.meanReprojectionError, error.isFinite else { return name }
            return "\(name), error \(StageFrame.formattedResidual(error)) px"
        case .unregistered:
            guard let reason = frame.failureReason else { return "\(name), not placed" }
            return "\(name), not placed, \(StageFrame.reasonPhrase(reason))"
        case .unknown:
            return name
        }
    }

    static func spoken(_ frame: StageFrame) -> String {
        frame.accessibilityValue ?? ""
    }
}

struct StageFilmstrip: View {
    @ObservedObject var scene: StageScene
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool

    var body: some View {
        let scene = scene
        let frames = scene.frames
        let fallbackAspect = scene.typicalFrameAspect
        let standings = scene.frameStandings
        let lockedName = scene.lockedFrame?.name
        let selectedName = scene.selectedFrameName
        let hoverState = scene.hoverState
        let canSelect = scene.canSelectFrame
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: StageFilmstripMetrics.gap) {
                    ForEach(frames) { frame in
                        StageFilmstripCell(
                            frame: frame,
                            name: scene.displayName(of: frame),
                            standing: standings[frame.name] ?? .unknown,
                            isSelected: frame.name == selectedName || frame.name == lockedName,
                            hoverState: hoverState,
                            fallbackAspectRatio: fallbackAspect,
                            displayScale: displayScale,
                            onActivate: {
                                isFocused = true
                                scene.activateFrame(named: frame.name)
                            },
                            onHover: { inside in
                                if inside {
                                    scene.hoverFrame(named: frame.name)
                                } else if scene.hoveredFrameName == frame.name {
                                    scene.hoverFrame(named: nil)
                                }
                            }
                        )
                        .equatable()
                        .id(frame.name)
                        .disabled(!canSelect)
                    }
                }
                .padding(.horizontal, StageFilmstripMetrics.edgePadding)
                .background { FilmstripWheelScroller().accessibilityHidden(true) }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .focusable()
            .stageSelectionFocus(isFocused: isFocused, hasSelection: (lockedName ?? selectedName) != nil)
            .focused($isFocused)
            .onKeyPress(.leftArrow) {
                guard scene.canSelectFrame else { return .ignored }
                scene.selectAdjacentFrame(by: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard scene.canSelectFrame else { return .ignored }
                scene.selectAdjacentFrame(by: 1)
                return .handled
            }
            .onKeyPress(.escape) {
                ResultStageControls.shared(for: scene).cancel() ? .handled : .ignored
            }
            .onChange(of: lockedName ?? selectedName) { _, name in
                guard let name else { return }
                withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) { proxy.scrollTo(name) }
            }
        }
    }

    nonisolated static func typicalAspectRatio(of frames: [StageFrame]) -> CGFloat {
        var counts: [Int: Int] = [:]
        for frame in frames {
            guard let aspect = frame.aspectRatio, aspect.isFinite, aspect > 0 else { continue }
            counts[Int((aspect * 100).rounded()), default: 0] += 1
        }
        guard let common = counts.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }) else {
            return StageFilmstripMetrics.fallbackAspectRatio
        }
        return CGFloat(common.key) / 100
    }
}

private struct StageFilmstripHoverOutline: View {
    let frameName: String
    let isSelected: Bool
    let hoverState: StageHoverState

    var body: some View {
        let isHovered = hoverState.frameName == frameName
        RoundedRectangle(cornerRadius: StageFilmstripMetrics.cornerRadius)
            .strokeBorder(Color.white.opacity(0.7), lineWidth: StageFilmstripMetrics.hoveredOutlineWidth)
            .animation(Theme.Motion.state(.hovering(isHovered))) {
                $0.opacity(isHovered && !isSelected ? 1 : 0)
            }
    }
}

private struct StageFilmstripCell: View, Equatable {
    let frame: StageFrame
    let name: String
    let standing: StageFrameStanding
    let isSelected: Bool
    let hoverState: StageHoverState
    let fallbackAspectRatio: CGFloat
    let displayScale: CGFloat
    // left out of ==: they capture only the scene and this frame's name, which is compared
    let onActivate: () -> Void
    let onHover: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiatesWithoutColor
    @State private var image: CGImage?

    nonisolated static func == (lhs: StageFilmstripCell, rhs: StageFilmstripCell) -> Bool {
        lhs.frame == rhs.frame
            && lhs.name == rhs.name
            && lhs.standing == rhs.standing
            && lhs.isSelected == rhs.isSelected
            && lhs.fallbackAspectRatio == rhs.fallbackAspectRatio
            && lhs.displayScale == rhs.displayScale
    }

    private var width: CGFloat {
        StageFilmstripMetrics.cellWidth(frame, fallbackAspect: fallbackAspectRatio)
    }

    private var pixelSize: Int {
        let points = max(width, StageFilmstripMetrics.height) * max(displayScale, 1)
        let bucket = StageFilmstripMetrics.pixelBucket
        return max(bucket, Int((points / CGFloat(bucket)).rounded(.up)) * bucket)
    }

    private struct LoadKey: Equatable {
        var url: URL?
        var pixelSize: Int
    }

    var body: some View {
        Button(action: onActivate) {
            VStack(spacing: StageFilmstripMetrics.markGap) {
                thumbnail
                    .frame(width: width, height: StageFilmstripMetrics.height)
                    .clipShape(RoundedRectangle(cornerRadius: StageFilmstripMetrics.cornerRadius))
                    .opacity(standing == .notPlaced ? StageFilmstripMetrics.unplacedOpacity : 1)
                    .overlay { outline }
                mark
                    .frame(
                        width: width,
                        height: StageFilmstripMetrics.markSlotHeight(differentiatesWithoutColor: differentiatesWithoutColor),
                        alignment: .top
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressFeedback)
        // the strip is one stop for Tab and takes the arrow keys itself
        .focusable(false)
        .onHover(perform: onHover)
        .help(StageFrameStanding.caption(name: name, frame: frame))
        .accessibilityLabel(name)
        .accessibilityValue(StageFrameStanding.spoken(frame))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task(id: LoadKey(url: frame.imageURL, pixelSize: pixelSize)) {
            guard let url = frame.imageURL else {
                image = nil
                return
            }
            let started = Date()
            let loaded = await StageThumbnails.image(at: url, maxPixelSize: pixelSize)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.arrival(after: Date().timeIntervalSince(started))) { image = loaded }
        }
    }

    @ViewBuilder
    private var thumbnail: some View {
        ZStack {
            Theme.Stage.placeholder
            if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var outline: some View {
        StageFilmstripHoverOutline(frameName: frame.name, isSelected: isSelected, hoverState: hoverState)
        if isSelected {
            StageSelectionRing(
                width: StageFilmstripMetrics.selectedOutlineWidth,
                cornerRadius: StageFilmstripMetrics.cornerRadius,
                placement: .inside
            )
        }
    }

    @ViewBuilder
    private var mark: some View {
        if case .placed(let emphasis, let standsOut) = standing {
            let quiet = contrast == .increased ? 0.45 : 0.18
            Capsule()
                .fill(standsOut ? Theme.caution : Color.white.opacity(quiet + (0.6 - quiet) * emphasis))
                .frame(
                    height: standsOut && differentiatesWithoutColor
                        ? StageFilmstripMetrics.markHeightEmphasised
                        : StageFilmstripMetrics.markHeight
                )
                .accessibilityHidden(true)
        } else {
            Color.clear
        }
    }
}

// a plain mouse wheel scrolls the strip sideways; trackpad scrolling is left to the scroll view
private struct FilmstripWheelScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> FilmstripWheelView {
        FilmstripWheelView(frame: .zero)
    }

    func updateNSView(_ view: FilmstripWheelView, context: Context) {}

    static func dismantleNSView(_ view: FilmstripWheelView, coordinator: ()) {
        view.stopMonitoring()
    }
}

private final class FilmstripWheelView: NSView {
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
        } else if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.scrollSideways(event) else { return event }
                return nil
            }
        }
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    // a wheel reports whole lines; the scroll view's line is the unit, as for a Shift-wheel
    private func scrollSideways(_ event: NSEvent) -> Bool {
        guard !event.hasPreciseScrollingDeltas, event.window === window,
              abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX),
              visibleRect.contains(convert(event.locationInWindow, from: nil)),
              let scrollView = enclosingScrollView else { return false }
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.x -= event.scrollingDeltaY * scrollView.horizontalLineScroll
        let origin = clip.constrainBoundsRect(bounds).origin
        if origin != clip.bounds.origin {
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
        return true
    }
}

enum StageThumbnailLane: Sendable {
    case strip
    case single
}

enum StageThumbnails {
    // the strip decodes a few at a time; a single image (a hovered camera) has its own lane
    // so it never waits behind the strip
    private static let stripGate = StageDecodeGate(limit: 4)
    private static let singleGate = StageDecodeGate(limit: 1)

    static func image(at url: URL, maxPixelSize: Int, lane: StageThumbnailLane = .strip) async -> CGImage? {
        let cache = CaptureThumbnailCache.shared
        if let cached = cache.cachedImage(at: url, maxPixelSize: maxPixelSize) { return cached }
        let gate = lane == .strip ? stripGate : singleGate
        guard await gate.acquire() else { return nil }
        var image: CGImage?
        if !Task.isCancelled {
            image = await cache.image(at: url, maxPixelSize: maxPixelSize, lane: .interactive)
        }
        await gate.release()
        return image
    }
}

actor StageDecodeGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextWaiterID = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// false when the task is cancelled before it gets a slot; release only after a true.
    /// a cancelled waiter leaves the queue at once, so a fling leaves nothing ahead of live requests.
    func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if running < limit {
            running += 1
            return true
        }
        let id = nextWaiterID
        nextWaiterID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.dropWaiter(id) }
        }
    }

    func release() {
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func dropWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}
