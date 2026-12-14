import SwiftUI

@MainActor
final class OpenTransitionController: ObservableObject {
    enum FlightPhase: Equatable {
        case lifting(finishWhenSettled: Bool)
        case flying(finishWhenSettled: Bool)
        case settled
        case fading
    }

    struct Flight: Identifiable, Equatable {
        let id = UUID()
        let poster: CGImage
        let origin: CGRect
        var phase: FlightPhase = .lifting(finishWhenSettled: false)

        var hasLanded: Bool {
            switch phase {
            case .lifting: false
            case .flying, .settled, .fading: true
            }
        }
        var isFading: Bool { phase == .fading }

        static func == (lhs: Flight, rhs: Flight) -> Bool {
            lhs.id == rhs.id && lhs.phase == rhs.phase
        }
    }

    nonisolated static let maximumHold: TimeInterval = 1.2

    @Published private(set) var flight: Flight?
    @Published var landingRect: CGRect?
    private var holdTask: Task<Void, Never>?

    func begin(origin: GalleryOpenOrigin?) {
        guard let origin, let poster = origin.poster,
              origin.frame.width > 0, origin.frame.height > 0 else { return }
        flight = Flight(poster: poster, origin: origin.frame)
        let id = flight?.id
        holdTask?.cancel()
        holdTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maximumHold))
            guard !Task.isCancelled, self?.flight?.id == id else { return }
            self?.finish()
        }
    }

    func land() {
        guard var current = flight, case .lifting(let finishWhenSettled) = current.phase else { return }
        current.phase = .flying(finishWhenSettled: finishWhenSettled)
        flight = current
    }

    func didSettle() {
        guard var current = flight, case .flying(let finishWhenSettled) = current.phase else { return }
        current.phase = .settled
        flight = current
        if finishWhenSettled { finish() }
    }

    func finish() {
        guard var current = flight else { return }
        switch current.phase {
        case .lifting(false):
            current.phase = .lifting(finishWhenSettled: true)
            flight = current
        case .flying(false):
            current.phase = .flying(finishWhenSettled: true)
            flight = current
        case .lifting(true), .flying(true), .fading:
            return
        case .settled:
            current.phase = .fading
            withAnimation(Theme.Motion.dissolve) {
                flight = current
            }
            let id = current.id
            holdTask?.cancel()
            holdTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Theme.Motion.dissolveDuration))
                guard !Task.isCancelled, self?.flight?.id == id else { return }
                self?.flight = nil
            }
        }
    }

    func cancel() {
        holdTask?.cancel()
        holdTask = nil
        flight = nil
        landingRect = nil
    }

    nonisolated static func landingFrame(posterSize: CGSize, in container: CGRect) -> CGRect {
        guard posterSize.width > 0, posterSize.height > 0,
              container.width > 0, container.height > 0 else { return container }
        let scale = min(container.width / posterSize.width, container.height / posterSize.height)
        let size = CGSize(width: posterSize.width * scale, height: posterSize.height * scale)
        return CGRect(
            x: container.midX - size.width / 2,
            y: container.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }
}

struct OpenTransitionOverlay: View {
    @ObservedObject var controller: OpenTransitionController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            if let flight = controller.flight {
                poster(for: flight, in: proxy)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func poster(
        for flight: OpenTransitionController.Flight,
        in proxy: GeometryProxy
    ) -> some View {
        let windowOrigin = proxy.frame(in: .global).origin
        let insets = proxy.safeAreaInsets
        let stage = CGRect(
            x: insets.leading,
            y: insets.top,
            width: max(0, proxy.size.width - insets.leading - insets.trailing),
            height: max(0, proxy.size.height - insets.top - insets.bottom)
        )
        let origin = flight.origin.offsetBy(dx: -windowOrigin.x, dy: -windowOrigin.y)
        let posterSize = CGSize(width: flight.poster.width, height: flight.poster.height)
        let landing = controller.landingRect.map { $0.offsetBy(dx: -windowOrigin.x, dy: -windowOrigin.y) } ?? stage
        let frame = flight.hasLanded
            ? OpenTransitionController.landingFrame(posterSize: posterSize, in: landing)
            : origin
        return Image(decorative: flight.poster, scale: 1)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: frame.width, height: frame.height)
            .clipShape(RoundedRectangle(
                cornerRadius: flight.hasLanded ? 0 : Theme.Radius.poster,
                style: .continuous
            ))
            .position(x: frame.midX, y: frame.midY)
            .opacity(flight.isFading ? 0 : 1)
            .id(flight.id)
            .onAppear {
                withAnimation(Theme.Motion.animation(.travel, reduceMotion: reduceMotion)) {
                    controller.land()
                } completion: {
                    controller.didSettle()
                }
            }
    }
}
