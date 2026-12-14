import SwiftUI

@MainActor
final class OpenTransitionController: ObservableObject {
    struct Flight: Identifiable, Equatable {
        let id = UUID()
        let poster: CGImage
        let origin: CGRect
        var hasLanded = false
        var hasSettled = false
        var isFading = false

        static func == (lhs: Flight, rhs: Flight) -> Bool {
            lhs.id == rhs.id && lhs.hasLanded == rhs.hasLanded && lhs.hasSettled == rhs.hasSettled
                && lhs.isFading == rhs.isFading
        }
    }

    nonisolated static let maximumHold: TimeInterval = 1.2

    @Published private(set) var flight: Flight?
    @Published var landingRect: CGRect?
    private var holdTask: Task<Void, Never>?
    private var finishesOnSettle = false

    func begin(origin: GalleryOpenOrigin?) {
        guard let origin, let poster = origin.poster,
              origin.frame.width > 0, origin.frame.height > 0 else { return }
        flight = Flight(poster: poster, origin: origin.frame)
        finishesOnSettle = false
        let id = flight?.id
        holdTask?.cancel()
        holdTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maximumHold))
            guard !Task.isCancelled, self?.flight?.id == id else { return }
            self?.finish()
        }
    }

    func land() {
        flight?.hasLanded = true
    }

    func didSettle() {
        guard flight?.hasLanded == true else { return }
        flight?.hasSettled = true
        if finishesOnSettle { finish() }
    }

    func finish() {
        guard var current = flight, !current.isFading else { return }
        guard current.hasSettled else {
            finishesOnSettle = true
            return
        }
        current.isFading = true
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
                withAnimation(Theme.Motion.animation(.travel, reduceMotion: false)) {
                    controller.land()
                } completion: {
                    controller.didSettle()
                }
            }
    }
}
