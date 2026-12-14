import EasySplatCore
import Foundation

struct StageFrame: Identifiable, Equatable, Sendable {
    enum Registration: Sendable, Equatable {
        case registered
        case unregistered
        case unknown
    }

    var id: String { name }
    let name: String
    let index: Int
    let imageURL: URL?
    let comparisonImageURL: URL?
    let comparisonIsExact: Bool
    let cameraID: Int?
    let registration: Registration
    let meanReprojectionError: Float?
    let failureReason: ViewEvidence.UnregisteredReason?
    let aspectRatio: Float?

    var isRegistered: Bool { registration == .registered }

    var accessibilityValue: String? {
        switch registration {
        case .registered:
            guard let error = meanReprojectionError, error.isFinite else { return "Placed" }
            return "Placed, error \(Self.formattedResidual(error)) pixels"
        case .unregistered:
            guard let failureReason else { return "Not placed" }
            return "Not placed, \(Self.reasonPhrase(failureReason))"
        case .unknown:
            return nil
        }
    }

    static func formattedResidual(_ pixels: Float) -> String {
        Double(pixels).formatted(.number.precision(.fractionLength(2)).grouping(.never))
    }

    static func reasonPhrase(_ reason: ViewEvidence.UnregisteredReason) -> String {
        switch reason {
        case .tooFewKeypoints: "too little detail"
        case .noVerifiedMatches: "no reliable matches"
        case .disconnectedComponent: "matched only unplaced photos"
        case .rejectedByMapper: "didn’t line up"
        case .notAttempted: "not compared"
        case .unknown: "reason unknown"
        }
    }
}

enum StageRegistrationSource: Sendable, Equatable {
    case evidence(ViewEvidence)
    case acceptedModel
    case liveMapping(registered: Set<String>)
    case none
}

enum StageFrameAssembler {
    static func assemble(
        names: [String],
        registration source: StageRegistrationSource,
        scene: SparseSceneSnapshot?,
        cameraIDsByName: [String: Int],
        imageURLs: [String: URL],
        exactComparisonURLs: [String: URL]
    ) -> [StageFrame] {
        var order = names
        var seen = Set(order)
        if case .evidence(let evidence) = source {
            for view in evidence.views where seen.insert(view.imageName).inserted {
                order.append(view.imageName)
            }
        }
        for name in (scene?.cameras.map(\.imageName) ?? []).sorted() where seen.insert(name).inserted {
            order.append(name)
        }

        let views = Dictionary(
            (scene?.cameras ?? []).map { ($0.imageName, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let evidenceViews: [String: ViewEvidence.View] = if case .evidence(let evidence) = source {
            Dictionary(evidence.views.map { ($0.imageName, $0) }, uniquingKeysWith: { first, _ in first })
        } else {
            [:]
        }

        return order.enumerated().map { index, name in
            let view = views[name]
            let evidence = evidenceViews[name]
            let registration: StageFrame.Registration
            switch source {
            case .evidence:
                if let evidence {
                    registration = evidence.isRegistered ? .registered : .unregistered
                } else {
                    registration = view == nil ? .unknown : .registered
                }
            case .acceptedModel:
                registration = view == nil ? .unregistered : .registered
            case .liveMapping(let registered):
                registration = registered.contains(name) || view != nil ? .registered : .unregistered
            case .none:
                registration = view == nil ? .unknown : .registered
            }
            let residual = evidence?.meanReprojectionError ?? view?.meanReprojectionError
            let exact = exactComparisonURLs[name]
            let image = imageURLs[name]
            let aspect = view.flatMap { view -> Float? in
                let intrinsics = view.intrinsics
                guard intrinsics.width > 0, intrinsics.height > 0 else { return nil }
                return Float(intrinsics.width) / Float(intrinsics.height)
            }
            return StageFrame(
                name: name,
                index: index,
                imageURL: image,
                comparisonImageURL: exact ?? image,
                comparisonIsExact: exact != nil,
                cameraID: registration == .registered ? cameraIDsByName[name] : nil,
                registration: registration,
                meanReprojectionError: registration == .registered ? residual.map(Float.init) : nil,
                failureReason: registration == .unregistered ? evidence?.unregisteredReason : nil,
                aspectRatio: aspect
            )
        }
    }
}
