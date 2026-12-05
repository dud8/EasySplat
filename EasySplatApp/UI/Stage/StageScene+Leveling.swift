import EasySplatCore
import Foundation
import simd

extension StageScene {
    var levelingBaseline: ViewerLevel {
        automaticLevelBaseline ?? ViewerLevel(focusContext.automaticLeveling)
    }

    func autoLevelOutcome() -> ViewerAutoLevel.Outcome {
        let cameras = splatSpaceCameras
        guard canEditCleanup, !cameras.isEmpty, let frame = levelingFrame else {
            return .rejected(.tooFewCameras)
        }
        return ViewerAutoLevel.outcome(
            plane: ViewerAutoLevel.plane(ViewerAutoLevel.cameras(cameras)),
            flip: frame.flip,
            heading: frame.heading,
            current: effectiveLevel
        )
    }

    @discardableResult
    func autoLevel() -> ViewerAutoLevel.Outcome {
        let outcome = autoLevelOutcome()
        if let level = outcome.level {
            if viewport.lockTargetCameraID != nil { viewport.unlock() }
            viewport.setLeveling(level, followingRotation: true)
            setLevel(level)
        }
        return outcome
    }

    func levelFreshResult(cameras: [ViewerOverlayCamera], frame: (flip: simd_quatf, heading: SIMD3<Float>)) {
        guard focusContext.leveling == nil, focusContext.automaticLeveling == nil,
              sessionLevel == nil, automaticLevelBaseline == nil, !cameras.isEmpty else { return }
        let plane = ViewerAutoLevel.plane(ViewerAutoLevel.cameras(cameras))
        let outcome = ViewerAutoLevel.outcome(plane: plane, flip: frame.flip, heading: frame.heading, current: .level)
        guard ViewerAutoLevel.appliesAutomatically(outcome, plane: plane), let level = outcome.level else { return }
        automaticLevelBaseline = level
        sessionLevel = level
        syncFocus()
        if let url = binding.projectURL {
            onViewerEdit?(url, .automaticLeveling(level.preference))
        }
    }
}

extension ViewerAutoLevel.Outcome {
    static let alreadyLevelNote = "Already level"

    var note: String? {
        switch self {
        case .level:
            return nil
        case .alreadyLevel:
            return Self.alreadyLevelNote
        case .outOfRange:
            return "Can’t level from cameras"
        case .rejected(.tooFewCameras):
            return "Not enough cameras"
        case .rejected:
            return "Can’t level from cameras"
        }
    }
}
