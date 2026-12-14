import Foundation

enum StagePreviewNotice: Sendable, Equatable {
    case previewWithheldForMemory
    case previewHiddenByUser

    static func resolve(
        isTraining: Bool,
        isShownByUser: Bool,
        isMemoryRefused: Bool,
        isConstrainedMachine: Bool
    ) -> StagePreviewNotice? {
        guard isTraining else { return nil }
        if isMemoryRefused || isConstrainedMachine { return .previewWithheldForMemory }
        return isShownByUser ? nil : .previewHiddenByUser
    }
}

struct StageChoreography: Sendable, Equatable {
    enum Geometry: Sendable, Equatable {
        case none
        case raw
        case canonical
    }

    enum Splat: Sendable, Equatable {
        case none
        case preview(publication: Int, isReady: Bool)
        case final(isReady: Bool)
    }

    enum Input: Sendable, Equatable {
        case mappingAttemptStarted(Int)
        case rawSnapshotPresented(attempt: Int)
        case canonicalSceneArrived
        case previewPublished(publication: Int)
        case previewReady(publication: Int)
        case previewNoticeChanged(StagePreviewNotice?)
        case finalResultAvailable(userMovedCamera: Bool)
        case finalReady
        case splatLoadFailed
        case runHalted
        case userSetCameras(Bool)
        case userSetPoints(Bool)
    }

    enum Command: Sendable, Equatable {
        case clearOverlay
        case showRawSnapshot(framesCamera: Bool)
        case showCanonical(turnsUprightFromRaw: Bool)
        case setVisibility(cameras: Bool, points: Bool)
        case loadPreview(publication: Int)
        case unloadSplat
        case loadFinal
        case settleToOpeningCamera
    }

    private(set) var geometry: Geometry = .none
    private(set) var attempt = 0
    private(set) var hasFramedAttempt = false
    private(set) var splat: Splat = .none
    private(set) var latestPublication: Int?
    private(set) var previewNotice: StagePreviewNotice?
    private(set) var isHalted = false
    private(set) var isFinished = false
    private(set) var settlesOnFinalReady = false
    private(set) var hidesSceneWhileFinalLoads = false
    private(set) var userCameras: Bool?
    private(set) var userPoints: Bool?
    private(set) var showsCameras = StageTuning.showsCamerasWhileSolving
    private(set) var showsPoints = StageTuning.showsPointsWhileSolving
    private(set) var retainsPreviousSplat = false

    init(retainingPreviousSplat: Bool = false) {
        self.retainsPreviousSplat = retainingPreviousSplat
        syncVisibility()
    }

    static func finishedProject(hasSplat: Bool) -> StageChoreography {
        var state = StageChoreography()
        state.geometry = .canonical
        state.isFinished = true
        state.splat = hasSplat ? .final(isReady: false) : .none
        state.hidesSceneWhileFinalLoads = hasSplat
        state.syncVisibility()
        return state
    }

    var hasSplat: Bool {
        if retainsPreviousSplat { return true }
        return switch splat {
        case .none: false
        case .preview(_, let isReady): isReady
        case .final(let isReady): isReady || hidesSceneWhileFinalLoads
        }
    }

    mutating func apply(_ input: Input) -> [Command] {
        var commands: [Command] = []
        switch input {
        case .mappingAttemptStarted(let next):
            guard next != attempt else { break }
            attempt = next
            hasFramedAttempt = false
            if geometry == .raw {
                geometry = .none
                commands.append(.clearOverlay)
            }

        case .rawSnapshotPresented(let snapshotAttempt):
            guard geometry != .canonical, !isHalted, !isFinished else { break }
            if attempt == 0 { attempt = snapshotAttempt }
            guard snapshotAttempt == attempt else { break }
            commands.append(.showRawSnapshot(framesCamera: !hasFramedAttempt && !retainsPreviousSplat))
            hasFramedAttempt = true
            geometry = .raw

        case .canonicalSceneArrived:
            guard geometry != .canonical else { break }
            commands.append(.showCanonical(turnsUprightFromRaw: geometry == .raw))
            geometry = .canonical

        case .previewPublished(let publication):
            latestPublication = publication
            guard !isFinished, !isHalted, previewNotice == nil else { break }
            let isOnScreen: Bool = if case .preview(_, true) = splat { true } else { false }
            splat = .preview(publication: publication, isReady: isOnScreen)
            commands.append(.loadPreview(publication: publication))

        case .previewReady(let publication):
            guard case .preview(let current, _) = splat, current == publication else { break }
            splat = .preview(publication: publication, isReady: true)
            retainsPreviousSplat = false

        case .previewNoticeChanged(let notice):
            guard notice != previewNotice else { break }
            previewNotice = notice
            if notice != nil {
                if case .preview = splat {
                    splat = .none
                    if !retainsPreviousSplat { commands.append(.unloadSplat) }
                }
            } else if splat == .none, !isFinished, !isHalted, let latestPublication {
                splat = .preview(publication: latestPublication, isReady: false)
                commands.append(.loadPreview(publication: latestPublication))
            }

        case .finalResultAvailable(let userMovedCamera):
            guard !isFinished else { break }
            isFinished = true
            isHalted = false
            previewNotice = nil
            settlesOnFinalReady = !userMovedCamera
            hidesSceneWhileFinalLoads = hasSplat
            splat = .final(isReady: false)
            commands.append(.loadFinal)

        case .finalReady:
            guard case .final(false) = splat else { break }
            splat = .final(isReady: true)
            retainsPreviousSplat = false
            if settlesOnFinalReady {
                settlesOnFinalReady = false
                commands.append(.settleToOpeningCamera)
            }

        case .splatLoadFailed:
            switch splat {
            case .preview: splat = .none
            case .final(false):
                splat = .none
                hidesSceneWhileFinalLoads = false
            case .final(true), .none: break
            }

        case .runHalted:
            guard !isHalted, !isFinished else { break }
            isHalted = true
            if case .preview = splat {
                splat = .none
                if !retainsPreviousSplat { commands.append(.unloadSplat) }
            }

        case .userSetCameras(let shows):
            userCameras = shows

        case .userSetPoints(let shows):
            userPoints = shows
        }
        if syncVisibility() {
            commands.append(.setVisibility(cameras: showsCameras, points: showsPoints))
        }
        return commands
    }

    @discardableResult
    private mutating func syncVisibility() -> Bool {
        let cameras = userCameras ?? (hasSplat ? StageTuning.showsCamerasOverSplat : StageTuning.showsCamerasWhileSolving)
        let points = userPoints ?? (hasSplat ? StageTuning.showsPointsOverSplat : StageTuning.showsPointsWhileSolving)
        guard cameras != showsCameras || points != showsPoints else { return false }
        showsCameras = cameras
        showsPoints = points
        return true
    }
}
