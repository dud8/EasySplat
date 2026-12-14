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

    nonisolated static let dollyHold: Double = 1
    nonisolated static let maximumPixels: CGFloat = 880

    @Published private(set) var image: CGImage?
    @Published private(set) var failure: String?
    @Published private(set) var position: Double = 0
    @Published var skim: Double? {
        didSet { if skim != oldValue { wake() } }
    }
    @Published var isPaused = false {
        didSet { if isPaused != oldValue { wake() } }
    }

    var subject: Subject {
        didSet { if subject != oldValue { restart() } }
    }

    let view: SplatExportView
    private let open: @MainActor () async throws -> OffscreenSplatSession
    private var session: OffscreenSplatSession?
    private var opening: Task<OffscreenSplatSession, Error>?
    private var loop: Task<Void, Never>?
    private var nudge: CheckedContinuation<Void, Never>?
    private var isSuspended = false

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
        guard loop == nil, !isSuspended else { return }
        restart()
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
            skim = nil
            loop?.cancel()
            loop = nil
            wake()
        } else {
            restart()
        }
    }

    private func restart() {
        guard !isSuspended else { return }
        loop?.cancel()
        wake()
        let subject = subject
        loop = Task { [weak self] in
            guard let self else { return }
            do {
                let session = try await self.session()
                switch subject {
                case .video(let settings):
                    try await play(settings, in: session)
                case .still(let width, let height, let transparent):
                    let size = Self.pixelSize(aspect: Double(width) / Double(max(height, 1)))
                    try await show(
                        Self.stillShot(of: view, width: size.width, height: size.height, transparent: transparent),
                        size: size,
                        in: session
                    )
                case .splats(let cleaned):
                    let size = Self.pixelSize(aspect: Double(view.aspectRatio))
                    try await show(
                        Self.splatShot(of: view, cleaned: cleaned, width: size.width, height: size.height),
                        size: size,
                        in: session
                    )
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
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
        image = frame
        failure = nil
    }

    private func play(_ settings: SplatVideoSettings, in session: OffscreenSplatSession) async throws {
        let aspect = Double(settings.resolution.width) / Double(settings.resolution.height)
        let size = Self.pixelSize(aspect: aspect)
        let path = SplatCameraPath(move: settings.move, view: view, width: size.width, height: size.height)
        let background: OffscreenSplatBackground = settings.keepsAlpha ? .transparent : .black
        let interval = 1 / Double(max(settings.framesPerSecond, 1))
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
            let t = skim ?? Self.position(atPlayhead: playhead, settings: settings)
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
                image = frame
                position = t
                failure = nil
                drawn = t
            }
            if let skim { playhead = Self.playhead(at: skim, settings: settings) }
            if isPaused || skim != nil {
                await waitForChange()
                last = clock.now
            } else {
                let elapsed = clock.now - now
                let rest = interval - Self.seconds(elapsed)
                if rest > 0 { try await Task.sleep(for: .seconds(rest)) }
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

    nonisolated static func pixelSize(aspect: Double) -> (width: Int, height: Int) {
        let aspect = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9.0
        let long = Double(maximumPixels)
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
