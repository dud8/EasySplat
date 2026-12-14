import CoreGraphics
import SwiftUI

enum StageFilmstripMetrics {
    static let height: CGFloat = 54
    static let gap: CGFloat = 3
    static let cornerRadius = Theme.Radius.small
    static let verticalPadding: CGFloat = 8
    static let edgePadding = Theme.Stage.inset
    static let markHeight: CGFloat = 2
    static let markGap: CGFloat = 3
    static let cellHeight = height + markGap + markHeight
    static let captionHeight: CGFloat = 22
    static let unplacedOpacity: Double = 0.3
    static let selectedOutlineWidth: CGFloat = 2
    static let hoveredOutlineWidth: CGFloat = 1
    static let fallbackAspectRatio: CGFloat = 4.0 / 3.0
    static let pixelBucket = 32

    static func cellWidth(_ frame: StageFrame, fallbackAspect: CGFloat) -> CGFloat {
        let aspect = frame.aspectRatio.flatMap { $0.isFinite && $0 > 0 ? CGFloat($0) : nil } ?? fallbackAspect
        return (height * aspect).rounded()
    }
}

struct StageFilmstripPane: View {
    @ObservedObject var scene: StageScene

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            caption
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: StageFilmstripMetrics.captionHeight)
                .padding(.horizontal, StageFilmstripMetrics.edgePadding)
            StageFilmstrip(scene: scene)
                .frame(height: StageFilmstripMetrics.cellHeight)
                .padding(.bottom, StageFilmstripMetrics.verticalPadding)
        }
        .background(Theme.Stage.pane)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(scene.stillsAreVideoFrames ? "Frames" : "Photos")
        .accessibilityIdentifier("stage.frames")
    }

    private var caption: some View {
        let frames = scene.frames
        let chosen = scene.lockedFrame ?? scene.selectedFrameName.flatMap(scene.frame(named:))
        let text = chosen.map { frame in
            StagePhotoCaption.text(
                name: scene.displayName(of: frame),
                position: (frames.firstIndex { $0.name == frame.name } ?? 0) + 1,
                count: frames.count,
                frame: frame
            )
        }
        return Text(text ?? "")
            .font(.system(size: Theme.FontSize.caption))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityHidden(text == nil)
            .accessibilityIdentifier("stage.photoCaption")
    }
}

enum StagePhotoCaption {
    nonisolated static func text(name: String, position: Int, count: Int, frame: StageFrame) -> String {
        let place = self.place(name: name, position: position, count: count)
        switch frame.registration {
        case .registered:
            let approximate = frame.comparisonImageURL != nil && !frame.comparisonIsExact ? ", approximate" : ""
            guard let error = frame.meanReprojectionError, error.isFinite else { return place + approximate }
            return "\(place), error \(StageFrame.formattedResidual(error)) px" + approximate
        case .unregistered:
            return "\(place), not placed"
        case .unknown:
            return place
        }
    }

    nonisolated static func place(name: String, position: Int, count: Int) -> String {
        let stem = (name as NSString).deletingPathExtension
        if stem.hasPrefix("Frame "), let time = stem.range(of: " at ") {
            return "\(stem[..<time.lowerBound]) of \(count)\(stem[time.lowerBound...])"
        }
        return stem.hasPrefix("Photo ") || stem.hasPrefix("Frame ")
            ? "\(stem) of \(count)"
            : "\(stem), \(position) of \(count)"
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
        let frames = scene.frames
        let fallbackAspect = Self.typicalAspectRatio(of: frames)
        let standings = StageFrameStanding.standings(of: frames)
        let lockedName = scene.lockedFrame?.name
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: StageFilmstripMetrics.gap) {
                    ForEach(frames) { frame in
                        StageFilmstripCell(
                            frame: frame,
                            name: scene.displayName(of: frame),
                            standing: standings[frame.name] ?? .unknown,
                            isSelected: frame.name == scene.selectedFrameName || frame.name == lockedName,
                            isHovered: frame.name == scene.hoveredFrameName,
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
                        .id(frame.name)
                    }
                }
                .padding(.horizontal, StageFilmstripMetrics.edgePadding)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .focusable()
            .stageSelectionFocus(isFocused: isFocused, hasSelection: (lockedName ?? scene.selectedFrameName) != nil)
            .focused($isFocused)
            .onKeyPress(.leftArrow) {
                scene.selectAdjacentFrame(by: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                scene.selectAdjacentFrame(by: 1)
                return .handled
            }
            .onKeyPress(.escape) {
                ResultStageControls.shared(for: scene).cancel() ? .handled : .ignored
            }
            .onChange(of: lockedName ?? scene.selectedFrameName) { _, name in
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

private struct StageFilmstripCell: View {
    let frame: StageFrame
    let name: String
    let standing: StageFrameStanding
    let isSelected: Bool
    let isHovered: Bool
    let fallbackAspectRatio: CGFloat
    let displayScale: CGFloat
    let onActivate: () -> Void
    let onHover: (Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var image: CGImage?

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
                    .frame(width: width, height: StageFilmstripMetrics.markHeight)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressFeedback)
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
        let shape = RoundedRectangle(cornerRadius: StageFilmstripMetrics.cornerRadius)
        shape.strokeBorder(Color.white.opacity(0.7), lineWidth: StageFilmstripMetrics.hoveredOutlineWidth)
            .animation(Theme.Motion.state(.hovering(isHovered))) {
                $0.opacity(isHovered && !isSelected ? 1 : 0)
            }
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
                .accessibilityHidden(true)
        } else {
            Color.clear
        }
    }
}

enum StageThumbnails {
    private static let gate = StageDecodeGate(limit: 4)

    static func image(at url: URL, maxPixelSize: Int) async -> CGImage? {
        await gate.acquire()
        defer { Task { await gate.release() } }
        guard !Task.isCancelled else { return nil }
        let task = Task.detached(priority: .utility) {
            StageDecodedImage(CaptureThumbnailCache.shared.image(at: url, maxPixelSize: maxPixelSize))
        }
        return await withTaskCancellationHandler {
            await task.value.image
        } onCancel: {
            task.cancel()
        }
    }
}

private actor StageDecodeGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            running = max(0, running - 1)
        } else {
            waiters.removeFirst().resume()
        }
    }
}

private struct StageDecodedImage: @unchecked Sendable {
    let image: CGImage?
    init(_ image: CGImage?) { self.image = image }
}
