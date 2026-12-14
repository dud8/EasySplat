import CoreGraphics
import Foundation
import SwiftUI

@MainActor
final class ExportPreview: ObservableObject {
    enum Subject: Equatable {
        case video(SplatVideoSettings)
        case still(width: Int, height: Int, transparent: Bool)
        case splats(cleaned: Bool)
    }

    enum HiddenReason: Hashable, Sendable {
        case window
    }

    enum Content {
        case loading
        case frame(CGImage, isStale: Bool)
        case failed(String)

        var image: CGImage? {
            if case .frame(let image, _) = self { return image }
            return nil
        }

        var failure: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    enum Playback: Equatable {
        case playing
        case paused
        case skimming(position: Double, wasPaused: Bool)

        var isPaused: Bool {
            switch self {
            case .playing: false
            case .paused: true
            case .skimming(_, let wasPaused): wasPaused
            }
        }

        var skimPosition: Double? {
            if case .skimming(let position, _) = self { return position }
            return nil
        }
    }

    nonisolated static let dollyHold: Double = 1
    nonisolated static let maximumPixels: CGFloat = 880
    // the move is time-based, so a slower preview still plays at real speed; the export keeps its own rate
    nonisolated static let maximumPreviewRate = 30
    nonisolated static let constrainedPreviewRate = 15

    @Published private(set) var content: Content = .loading
    @Published private(set) var position: Double = 0
    @Published private(set) var playback: Playback = .playing {
        didSet { if playback != oldValue { wake() } }
    }
    private var pendingSeek: Double?

    var image: CGImage? { content.image }
    var failure: String? { content.failure }
    var skim: Double? {
        get { playback.skimPosition }
        set {
            guard newValue != playback.skimPosition else { return }
            if let newValue {
                pendingSeek = newValue
                playback = .skimming(position: newValue, wasPaused: playback.isPaused)
            } else {
                playback = playback.isPaused ? .paused : .playing
            }
        }
    }
    var isPaused: Bool {
        get { playback.isPaused }
        set {
            switch playback {
            case .playing, .paused:
                let next: Playback = newValue ? .paused : .playing
                if playback != next { playback = next }
            case .skimming(let position, let wasPaused):
                if wasPaused != newValue {
                    playback = .skimming(position: position, wasPaused: newValue)
                }
            }
        }
    }

    var subject: Subject {
        didSet { if subject != oldValue { restart() } }
    }

    var displayScale: CGFloat = 2 {
        didSet { if displayScale != oldValue { restart() } }
    }

    let view: SplatExportView
    private let open: @MainActor () async throws -> OffscreenSplatSession
    private var session: OffscreenSplatSession?
    private var opening: Task<OffscreenSplatSession, Error>?
    private var loop: Task<Void, Never>?
    private var nudge: CheckedContinuation<Void, Never>?
    private var isSuspended = false
    private var hiddenReasons: Set<HiddenReason> = []

    init(
        view: SplatExportView,
        subject: Subject,
        open: @escaping @MainActor () async throws -> OffscreenSplatSession
    ) {
        self.view = view
        self.subject = subject
        self.open = open
    }

    func start() {
        guard loop == nil, !isSuspended, hiddenReasons.isEmpty else { return }
        restart()
    }

    func togglePlayback() {
        playback = playback.isPaused ? .playing : .paused
    }

    func stop() {
        loop?.cancel()
        loop = nil
        opening?.cancel()
        opening = nil
        wake()
        if let session {
            self.session = nil
            Task { await session.close() }
        }
    }

    func suspend(_ suspended: Bool) {
        guard suspended != isSuspended else { return }
        isSuspended = suspended
        if suspended {
            halt()
        } else {
            restart()
        }
    }

    /// Visibility stays apart from `suspend`, so a finished export never restarts on unhide.
    func setHidden(_ reason: HiddenReason, _ hidden: Bool) {
        let wasHidden = !hiddenReasons.isEmpty
        if hidden { hiddenReasons.insert(reason) } else { hiddenReasons.remove(reason) }
        guard hiddenReasons.isEmpty == wasHidden else { return }
        if hidden {
            halt()
        } else {
            restart()
        }
    }

    // keeps the session open and `position` where it was
    private func halt() {
        skim = nil
        pendingSeek = nil
        loop?.cancel()
        loop = nil
        wake()
    }

    private func restart() {
        guard !isSuspended, hiddenReasons.isEmpty else { return }
        loop?.cancel()
        wake()
        switch content {
        case .frame(let existing, false):
            content = .frame(existing, isStale: true)
        case .failed:
            content = .loading
        case .loading, .frame(_, true):
            break
        }
        let subject = subject
        loop = Task { [weak self] in
            guard let self else { return }
            do {
                let session = try await self.session()
                switch subject {
                case .video(let settings):
                    try await play(settings, in: session)
                case .still(let width, let height, let transparent):
                    let size = Self.pixelSize(aspect: Double(width) / Double(max(height, 1)), displayScale: displayScale)
                    try await show(
                        Self.stillShot(of: view, width: size.width, height: size.height, transparent: transparent),
                        size: size,
                        in: session
                    )
                case .splats(let cleaned):
                    let size = Self.pixelSize(aspect: Double(view.aspectRatio), displayScale: displayScale)
                    try await show(
                        Self.splatShot(of: view, cleaned: cleaned, width: size.width, height: size.height),
                        size: size,
                        in: session
                    )
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                content = .failed(error.localizedDescription)
            }
        }
    }

    private func session() async throws -> OffscreenSplatSession {
        if let session { return session }
        let task = opening ?? Task { try await open() }
        opening = task
        defer { if opening == task { opening = nil } }
        let session = try await task.value
        try Task.checkCancellation()
        self.session = session
        return session
    }

    private func show(
        _ shot: (camera: OffscreenSplatCamera, options: OffscreenSplatRenderOptions),
        size: (width: Int, height: Int),
        in session: OffscreenSplatSession
    ) async throws {
        let frame = try await session.render(camera: shot.camera, width: size.width, height: size.height, options: shot.options)
        try Task.checkCancellation()
        content = .frame(frame, isStale: false)
    }

    private func play(_ settings: SplatVideoSettings, in session: OffscreenSplatSession) async throws {
        let aspect = Double(settings.resolution.width) / Double(settings.resolution.height)
        let size = Self.pixelSize(aspect: aspect, displayScale: displayScale)
        let path = SplatCameraPath(move: settings.move, view: view, width: size.width, height: size.height)
        let background: OffscreenSplatBackground = settings.keepsAlpha ? .transparent : .black
        let clock = ContinuousClock()
        var playhead = Self.playhead(at: position, settings: settings)
        var last = clock.now
        var drawn: Double?
        while !Task.isCancelled {
            let now = clock.now
            if skim == nil, !isPaused {
                playhead += Self.seconds(now - last)
            }
            last = now
            let requested = skim ?? pendingSeek
            pendingSeek = nil
            if let requested { playhead = Self.playhead(at: requested, settings: settings) }
            let t = requested ?? Self.position(atPlayhead: playhead, settings: settings)
            if t != drawn {
                let pose = path.shot(at: Float(t))
                let shot = path.view.shot(
                    pose: pose.pose,
                    verticalFOV: pose.verticalFOV,
                    width: size.width,
                    height: size.height,
                    background: background
                )
                let frame = try await session.render(camera: shot.camera, width: size.width, height: size.height, options: shot.options)
                try Task.checkCancellation()
                content = .frame(frame, isStale: false)
                position = t
                drawn = t
            }
            // A seek during rendering has no waiting continuation to wake.
            if pendingSeek != nil { continue }
            if isPaused || skim != nil {
                await waitForChange()
                last = clock.now
            } else {
                let ceiling = SystemConditions.shared.isConstrained ? Self.constrainedPreviewRate : Self.maximumPreviewRate
                let interval = 1 / Double(min(max(settings.framesPerSecond, 1), ceiling))
                let elapsed = Self.seconds(clock.now - now)
                let rest = interval - elapsed
                // a frame slower than the interval still rests for half its own time
                try await Task.sleep(for: .seconds(rest > 0 ? rest : elapsed * 0.5))
            }
        }
    }

    private func waitForChange() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                nudge = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
    }

    private func wake() {
        let continuation = nudge
        nudge = nil
        continuation?.resume()
    }

    nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Only the long side follows the screen; framing depends on the aspect alone.
    nonisolated static func pixelSize(aspect: Double, displayScale: CGFloat = 2) -> (width: Int, height: Int) {
        let aspect = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9.0
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 2
        let box = ExportSheetLayout.previewSize(aspect: CGFloat(aspect))
        let long = Double(max(1, min(maximumPixels, ceil(max(box.width, box.height) * scale))))
        return aspect >= 1
            ? (Int(long), max(1, Int((long / aspect).rounded())))
            : (max(1, Int((long * aspect).rounded())), Int(long))
    }

    nonisolated static func position(atPlayhead playhead: Double, settings: SplatVideoSettings) -> Double {
        let length = Double(max(settings.seconds, 1))
        if settings.move.loops {
            let phase = playhead.truncatingRemainder(dividingBy: length)
            return (phase < 0 ? phase + length : phase) / length
        }
        let cycle = length + dollyHold
        let phase = playhead.truncatingRemainder(dividingBy: cycle)
        return min(max(phase, 0) / length, 1)
    }

    nonisolated static func playhead(at position: Double, settings: SplatVideoSettings) -> Double {
        min(max(position, 0), 1) * Double(max(settings.seconds, 1))
    }

    nonisolated static func stillShot(
        of view: SplatExportView,
        width: Int,
        height: Int,
        transparent: Bool
    ) -> (camera: OffscreenSplatCamera, options: OffscreenSplatRenderOptions) {
        view.shot(
            pose: view.pose,
            verticalFOV: view.verticalFOV(forWidth: width, height: height),
            width: width,
            height: height,
            background: transparent ? .transparent : .black
        )
    }

    nonisolated static func splatShot(
        of view: SplatExportView,
        cleaned: Bool,
        width: Int,
        height: Int
    ) -> (camera: OffscreenSplatCamera, options: OffscreenSplatRenderOptions) {
        var shot = stillShot(of: view, width: width, height: height, transparent: false)
        if !cleaned { shot.options.filter = .none }
        return shot
    }
}
