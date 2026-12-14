import AppKit
import EasySplatCore
import Foundation
import MetalSplatter
import simd

final class StageUndoToken {}

struct StageCropEditStart {
    var token: StageUndoToken
    var initialDraft: SplatFocusBounds
    var hadExistingRegion: Bool
}

struct StageCropDrag {
    var start: SplatCropDragMapping.Start
    var changed = false
}

struct StageRotationEditStart {
    var token: StageUndoToken
    var initialLevel: ViewerLevel
}

struct StageRotationDrag {
    var start: SplatRotationGizmo.DragStart
    var startLevel: ViewerLevel
    var isFlipped: Bool
    var lastRawDeltaRadians: Float = 0
    var appliedRadians: Float = 0
    var isSnapped = false
    var changed = false
}

struct StageCropEdit {
    var start: StageCropEditStart
    var draft: SplatFocusBounds
    var hoveredHandle: SplatCropHandle?
    var drag: StageCropDrag?
    var pendingUndo: SplatFocusBounds?
    var activeHandle: SplatCropHandle? { drag?.start.handle }
}

struct StageRotationEdit {
    var start: StageRotationEditStart
    var draft: ViewerLevel
    var hoveredAxis: SplatRotationAxis?
    var drag: StageRotationDrag?
    var pendingUndo: ViewerLevel?
    var activeAxis: SplatRotationAxis? { drag?.start.axis }
}

enum StageEditMode {
    case none
    case crop(StageCropEdit)
    case rotation(StageRotationEdit)
}

enum SplatCountState {
    case unavailable
    case counting(filter: SplatFilter, total: Int, lastKnown: Int?, task: Task<Void, Never>)
    case ready(filter: SplatFilter, shown: Int, total: Int)
    case failed(filter: SplatFilter, total: Int)
}

struct LevelGridFade {
    var activity: Date
    var task: Task<Void, Never>
}

struct StageCleanupSnapshot: Equatable {
    var focus: ViewerFocusPreference?
    var focusOverride: Bool?
    var level: ViewerLevel
    var openingView: ViewerOpeningCamera?
}

enum StageCleanupUndo {
    static let crop = "Crop Change"
    static let cleanup = "Cleanup Change"
    static let leveling = "Leveling Change"
    static let openingView = "Set Opening View"
    static let clearOpeningView = "Clear Opening View"
}

extension StageScene {
    static let splatCountDebounce: Duration = .milliseconds(150)
    static let splatCountWorkersDuringRun = 2
    static let followRotationThresholdDegrees: Float = 30

    // The viewport may leave the window before SwiftUI unbinds this scene.
    private var undoManager: UndoManager? {
        if let manager = viewport.view.window?.undoManager { cleanupUndoManager = manager }
        return cleanupUndoManager
    }

    var effectiveFocusPreference: ViewerFocusPreference? {
        sessionFocus ?? focusContext.preference
    }

    var committedLevel: ViewerLevel {
        sessionLevel ?? ViewerLevel(focusContext.leveling)
    }

    var effectiveLevel: ViewerLevel {
        isEditingRotation ? (rotationDraft ?? committedLevel) : committedLevel
    }

    var effectiveOpeningView: ViewerOpeningCamera? {
        switch sessionOpeningViewOverride {
        case .inherited: ViewerOpeningCamera(focusContext.openingView, bounds: finalSceneBounds)
        case .cleared: nil
        case .custom(let camera): camera
        }
    }

    var minimumOpacity: Double { effectiveFocusPreference?.effectiveMinimumOpacity ?? 0 }

    var largestSplatPercentile: Double { effectiveFocusPreference?.effectiveLargestSplatPercentile ?? 1 }

    var displayedCrop: SplatFocusBounds? { isEditingCrop ? cropDraft : focusBounds }

    var hasCustomCrop: Bool { effectiveFocusPreference?.region.flatMap(SplatFocusBounds.init(region:)) != nil }

    var canEditCleanup: Bool { isFocusLive && splatPresence == .final && !isLoadingFinalSplat }
    var canExportSplat: Bool {
        guard canEditCleanup, !isOpeningProject else { return false }
        guard case .ready(_, _, _) = splatCountState else { return false }
        return !isFocusOn || largestSplatPercentile == 1 || traceTable != nil
    }
    var canPublishView: Bool { canExportSplat && (shownSplatCount ?? 0) > 0 }
    var canSetOpeningView: Bool { canPublishView && unplacedSelection == nil }

    func unlockForEditing() {
        dismissUnplacedPhoto()
        if viewport.lockTargetCameraID != nil { viewport.unlock() }
    }

    var cropHeightOrigin: SIMD3<Float> {
        focusSource?.derivedBounds?.center ?? finalSceneBounds?.center ?? .zero
    }

    var cropScale: Float {
        let radius = finalSceneBounds?.radius ?? focusBounds?.framingSphere.radius ?? 1
        return radius.isFinite && radius > 0 ? radius : 1
    }

    var cropMinimumExtent: Float { cropScale * 1e-3 }

    var displayUpInSplatSpace: SIMD3<Float> {
        let up = SIMD3<Float>(0, 1, 0)
        guard isViewOnlyFlipped || !effectiveLevel.isLevel else { return up }
        let heading = levelingFrame?.heading ?? SIMD3<Float>(0, 0, -1)
        let display = SplatLevelingMath.displayRotation(
            pitchDegrees: effectiveLevel.pitchDegrees,
            rollDegrees: effectiveLevel.rollDegrees,
            yawDegrees: effectiveLevel.yawDegrees,
            isFlipped: isViewOnlyFlipped,
            heading: heading
        )
        return simd_normalize(display.inverse.act(up))
    }

    func displayRotationAngleDegrees(from a: ViewerLevel, to b: ViewerLevel) -> Float {
        guard a != b else { return 0 }
        let heading = levelingFrame?.heading ?? SIMD3<Float>(0, 0, -1)
        let flipped = isViewOnlyFlipped
        let qa = SplatLevelingMath.displayRotation(
            pitchDegrees: a.pitchDegrees,
            rollDegrees: a.rollDegrees,
            yawDegrees: a.yawDegrees,
            isFlipped: flipped,
            heading: heading
        )
        let qb = SplatLevelingMath.displayRotation(
            pitchDegrees: b.pitchDegrees,
            rollDegrees: b.rollDegrees,
            yawDegrees: b.yawDegrees,
            isFlipped: flipped,
            heading: heading
        )
        let dot = min(1 as Float, abs(simd_dot(qa.vector, qb.vector)))
        return 2 * acos(dot) * 180 / .pi
    }

    var defaultCropRegion: SplatFocusBounds? {
        let displayUp = displayUpInSplatSpace
        if let derived = focusSource?.derivedBounds {
            return SplatCropEditing.orientedUpright(derived, relativeTo: displayUp)
        }
        guard let bounds = finalSceneBounds else { return nil }
        let r = bounds.radius * 0.5
        return SplatFocusBounds(
            cylinderAround: bounds.center, up: displayUp, radius: r, bottom: -r, top: r,
            edgeSoftness: SplatCropEdge.sharp.softness
        )
    }

    func resetCleanupSession() {
        cleanupUndoManager?.removeAllActions(withTarget: self)
        cleanupUndoManager = nil
        sessionFocus = nil
        sessionLevel = nil
        automaticLevelBaseline = nil
        sessionOpeningViewOverride = .inherited
        pendingUndo = nil
        if case .crop(var edit) = editMode, edit.pendingUndo != nil {
            edit.pendingUndo = nil
            editMode = .crop(edit)
        } else if case .rotation(var edit) = editMode, edit.pendingUndo != nil {
            edit.pendingUndo = nil
            editMode = .rotation(edit)
        }
        traceTableTask?.cancel()
        traceTableTask = nil
        if traceTable != nil { traceTable = nil }
        setSplatCountState(.unavailable)
        #if DEBUG
        testingSplatCount = nil
        #endif
        levelGridFade?.task.cancel()
        levelGridFade = nil
        refreshGuide()
    }

    private func setSplatCountState(_ next: SplatCountState, cancelCurrent: Bool = true) {
        if cancelCurrent, case .counting(_, _, _, let task) = splatCountState { task.cancel() }
        let oldShown = shownSplatCount
        let oldTotal = totalSplatCount
        let oldCounting: Bool = if case .counting = splatCountState { true } else { false }
        let nextShown: Int? = switch next {
        case .unavailable, .failed: nil
        case .counting(_, _, let lastKnown, _): lastKnown
        case .ready(_, let shown, _): shown
        }
        let nextTotal: Int? = switch next {
        case .unavailable: nil
        case .counting(_, let total, _, _), .ready(_, _, let total), .failed(_, let total): total
        }
        let nextCounting: Bool = if case .counting = next { true } else { false }
        if oldShown != nextShown || oldTotal != nextTotal || oldCounting != nextCounting {
            objectWillChange.send()
        }
        splatCountState = next
    }

    @discardableResult
    func beginCropEditing() -> Bool {
        guard !isEditingCrop, canEditCleanup else { return false }
        if isEditingRotation { endRotationEditing(commit: true) }
        if pendingUndo != nil { endCleanupChange(named: StageCleanupUndo.cleanup) }
        let hadExisting = isFocusOn && focusBounds != nil
        guard let rawRegion = focusBounds ?? defaultCropRegion else { return false }
        let region = SplatCropEditing.orientedUpright(rawRegion, relativeTo: displayUpInSplatSpace)
        unlockForEditing()
        let token = StageUndoToken()
        cropUndoTokens.append(token)
        let start = StageCropEditStart(token: token, initialDraft: region, hadExistingRegion: hadExisting)
        objectWillChange.send()
        editMode = .crop(StageCropEdit(start: start, draft: region))
        installCropInput()
        refreshGuide()
        syncFocus()
        return true
    }

    func endCropEditing(commit: Bool) {
        guard case .crop(let edit) = editMode, !commit || (cropCountTask == nil && (shownSplatCount ?? 0) > 0) else { return }
        objectWillChange.send()
        editMode = .none
        removeViewportHandleInput()
        undoManager?.removeAllActions(withTarget: edit.start.token)
        cropUndoTokens.removeAll { $0 === edit.start.token }
        if commit {
            let changed = !edit.start.hadExistingRegion || edit.draft != edit.start.initialDraft
            if changed { commitRegion(edit.draft) }
        }
        syncFocus()
        refreshGuide()
    }

    func chooseCropShape(_ shape: SplatCropShape) {
        guard let region = displayedCrop, SplatCropShape(region.shape) != shape else { return }
        updateCrop(SplatCropEditing.converting(region, to: shape))
    }

    func chooseCropEdge(_ edge: SplatCropEdge) {
        guard case .crop(let edit) = editMode, SplatCropEdge(softness: edit.draft.edgeSoftness) != edge else { return }
        var region = edit.draft
        region.edgeSoftness = edge.softness
        updateCrop(region)
    }

    func resetCrop() {
        if isEditingCrop {
            guard let automatic = defaultCropRegion else { return }
            updateCrop(automatic)
            return
        }
        guard hasCustomCrop else { return }
        unlockForEditing()
        changeCleanup(named: StageCleanupUndo.crop) {
            var focus = $0.effectiveFocusPreference ?? ViewerFocusPreference()
            focus.region = nil
            $0.sessionFocus = focus
        }
    }

    func beginCropDraftChange() {
        if case .crop(var edit) = editMode {
            if edit.pendingUndo == nil {
                edit.pendingUndo = edit.draft
                editMode = .crop(edit)
            }
        } else {
            beginCleanupChange()
        }
    }

    func endCropDraftChange() {
        if case .crop(var edit) = editMode {
            guard let before = edit.pendingUndo else { return }
            edit.pendingUndo = nil
            editMode = .crop(edit)
            if edit.draft != before {
                registerDraftUndo(restoring: before)
            }
        } else {
            endCleanupChange(named: StageCleanupUndo.crop)
        }
    }

    func updateCrop(_ region: SplatFocusBounds) {
        guard region.isUsable else { return }
        if case .crop(var edit) = editMode {
            guard edit.draft != region else { return }
            let previous = edit.draft
            let registersNow = edit.pendingUndo == nil
            objectWillChange.send()
            edit.draft = region
            editMode = .crop(edit)
            if registersNow {
                registerDraftUndo(restoring: previous)
            }
            // the draft lives in the filter, so syncFocus already asks for a frame
            syncFocus()
            return
        }
        guard region != focusBounds else { return }
        commitRegion(region)
    }

    private func commitRegion(_ region: SplatFocusBounds) {
        changeCleanup(named: StageCleanupUndo.crop) { scene in
            var focus = scene.effectiveFocusPreference ?? ViewerFocusPreference()
            let matchesDerived = scene.focusSource?.derivedBounds.map { derived in
                region == derived || region == SplatCropEditing.orientedUpright(derived, relativeTo: scene.displayUpInSplatSpace)
            } == true
            focus.region = matchesDerived ? nil : region.region
            focus.mode = .on
            scene.sessionFocus = focus
            scene.focusOverride = true
        }
    }

    private func registerDraftUndo(restoring previous: SplatFocusBounds) {
        guard let token = cropEditStart?.token ?? cropUndoTokens.last,
              let manager = undoManager else { return }
        manager.registerUndo(withTarget: token) { [weak self] _ in
            self?.restoreDraft(previous)
        }
        manager.setActionName(StageCleanupUndo.crop)
    }

    private func restoreDraft(_ region: SplatFocusBounds) {
        if case .crop(var edit) = editMode {
            let current = edit.draft
            objectWillChange.send()
            edit.draft = SplatCropEditing.orientedUpright(region, relativeTo: displayUpInSplatSpace)
            editMode = .crop(edit)
            registerDraftUndo(restoring: current)
            syncFocus()
            viewport.requestDraw()
        } else {
            commitRegion(region)
        }
    }

    private func installHandleInput(
        hit: @escaping (CGPoint) -> Bool,
        drag: @escaping (ViewerHandleDragPhase, CGPoint, ViewerKeyboardModifiers) -> Void,
        hover: @escaping (CGPoint?) -> Void
    ) {
        viewport.handleTarget = hit
        viewport.onHandleDrag = drag
        viewport.onPointerHover = hover
    }

    private func installCropInput() {
        installHandleInput(
            hit: { [weak self] point in self?.cropHandle(at: point) != nil },
            drag: { [weak self] phase, point, modifiers in
                self?.dragCropHandle(phase, at: point, modifiers: modifiers)
            },
            hover: { [weak self] point in
                guard let self, case .crop(var edit) = editMode else { return }
                let handle = point.flatMap { self.cropHandle(at: $0) }
                if handle != edit.hoveredHandle {
                    edit.hoveredHandle = handle
                    editMode = .crop(edit)
                    viewport.requestDraw()
                }
            }
        )
    }

    private func removeViewportHandleInput() {
        viewport.handleTarget = nil
        viewport.onHandleDrag = nil
        viewport.onPointerHover = nil
    }

    func cropHandle(at point: CGPoint) -> SplatCropHandle? {
        guard case .crop(let edit) = editMode, let eye = viewport.splatEye else { return nil }
        let region = edit.draft
        var best: (SplatCropHandle, CGFloat)?
        for (handle, position) in SplatCropEditing.handlePositions(of: region, eye: eye) {
            guard let screen = viewport.viewPoint(ofSplatPoint: position) else { continue }
            var distance = hypot(screen.x - point.x, screen.y - point.y)
            guard distance <= ViewerGuideStyle.hitRadiusPoints else { continue }
            if handle == .center { distance += 6 }
            if best.map({ distance < $0.1 }) ?? true { best = (handle, distance) }
        }
        return best?.0
    }

    func dragCropHandle(_ phase: ViewerHandleDragPhase, at point: CGPoint, modifiers: ViewerKeyboardModifiers) {
        guard case .crop(var edit) = editMode else { return }
        switch phase {
        case .began:
            guard let handle = cropHandle(at: point),
                  let ray = viewport.splatRay(at: point), let eye = viewport.splatEye else { return }
            edit.drag = StageCropDrag(start: SplatCropDragMapping.Start(
                handle: handle,
                region: edit.draft,
                point: point,
                ray: ray,
                rim: SplatCropEditing.rimDirection(of: edit.draft, eye: eye)
            ))
            editMode = .crop(edit)
            viewport.requestDraw()
        case .changed:
            guard var drag = edit.drag, let ray = viewport.splatRay(at: point) else { return }
            let next = SplatCropDragMapping.region(
                from: drag.start,
                to: point,
                ray: ray,
                option: modifiers.contains(.option),
                shift: modifiers.contains(.shift),
                minimumExtent: cropMinimumExtent,
                limit: 10 * cropScale,
                project: { [viewport] in viewport.viewPoint(ofSplatPoint: $0) }
            )
            guard next.isUsable, next != edit.draft else { return }
            drag.changed = true
            objectWillChange.send()
            edit.drag = drag
            edit.draft = next
            editMode = .crop(edit)
            syncFocus()
        case .ended:
            if let drag = edit.drag, drag.changed, edit.draft != drag.start.region {
                registerDraftUndo(restoring: drag.start.region)
            }
            edit.drag = nil
            editMode = .crop(edit)
            viewport.requestDraw()
        }
    }

    func setMinimumOpacity(_ value: Double) {
        let clamped = min(max(value.isFinite ? value : 0, ViewerFocusPreference.opacityRange.lowerBound), ViewerFocusPreference.opacityRange.upperBound)
        editThresholds { $0.minimumOpacity = clamped > 0 ? clamped : nil }
    }

    func setLargestSplatPercentile(_ value: Double) {
        let index = SplatTraceTable.index(for: value)
        let snapped = Double(SplatTraceTable.shares[index])
        editThresholds { $0.largestSplatPercentile = index < SplatTraceTable.shares.count - 1 ? snapped : nil }
    }

    private func editThresholds(_ change: (inout ViewerFocusPreference) -> Void) {
        var focus = effectiveFocusPreference ?? ViewerFocusPreference()
        change(&focus)
        focus.mode = .on
        // sliders repeat the same stepped value for most pointer events
        guard focus != effectiveFocusPreference || focusOverride != true else { return }
        unlockForEditing()
        let isGrouped = pendingUndo != nil
        if !isGrouped { beginCleanupChange() }
        sessionFocus = focus
        focusOverride = true
        syncFocus()
        if !isGrouped { endCleanupChange(named: StageCleanupUndo.cleanup) }
    }

    @discardableResult
    func beginRotationEditing() -> Bool {
        guard case .none = editMode, canEditCleanup else { return false }
        if pendingUndo != nil { endCleanupChange(named: StageCleanupUndo.cleanup) }
        unlockForEditing()
        viewport.renderer?.clearCameraRoll()
        let initial = committedLevel
        let token = StageUndoToken()
        rotationUndoTokens.append(token)
        let start = StageRotationEditStart(token: token, initialLevel: initial)
        objectWillChange.send()
        editMode = .rotation(StageRotationEdit(start: start, draft: initial))
        levelGridFade?.task.cancel()
        levelGridFade = nil
        installRotationInput()
        refreshGuide()
        syncFocus()
        return true
    }

    func endRotationEditing(commit: Bool) {
        guard case .rotation(let edit) = editMode else { return }
        objectWillChange.send()
        editMode = .none
        removeViewportHandleInput()
        undoManager?.removeAllActions(withTarget: edit.start.token)
        rotationUndoTokens.removeAll { $0 === edit.start.token }
        if commit, edit.draft != edit.start.initialLevel {
            commitLevel(edit.draft)
        } else if !commit, edit.draft != committedLevel,
                  displayRotationAngleDegrees(from: edit.draft, to: committedLevel) >= Self.followRotationThresholdDegrees {
            viewport.setLeveling(committedLevel, followingRotation: true)
        }
        syncFocus()
        refreshGuide()
    }

    func beginLevelChange() {
        if case .rotation(var edit) = editMode {
            if edit.pendingUndo == nil {
                edit.pendingUndo = edit.draft
                editMode = .rotation(edit)
            }
        } else {
            beginCleanupChange()
        }
    }

    func endLevelChange() {
        if case .rotation(var edit) = editMode {
            guard let before = edit.pendingUndo else { return }
            edit.pendingUndo = nil
            editMode = .rotation(edit)
            if edit.draft != before {
                registerRotationDraftUndo(restoring: before)
            }
        } else {
            endCleanupChange(named: StageCleanupUndo.leveling)
        }
    }

    func setLevel(_ level: ViewerLevel) {
        if case .rotation(var edit) = editMode {
            let previous = edit.draft
            guard previous != level else { return }
            unlockForEditing()
            let registersNow = edit.pendingUndo == nil
            objectWillChange.send()
            edit.draft = level
            editMode = .rotation(edit)
            if registersNow {
                registerRotationDraftUndo(restoring: previous)
            }
            syncFocus()
            return
        }
        guard level != effectiveLevel else { return }
        unlockForEditing()
        let isGrouped = pendingUndo != nil
        if !isGrouped { beginCleanupChange() }
        sessionLevel = level
        reorientCropDraftUprightIfNeeded(sync: false)
        noteLevelingActivity()
        syncFocus()
        if !isGrouped { endCleanupChange(named: StageCleanupUndo.leveling) }
    }

    func reorientCropDraftUprightIfNeeded(sync: Bool = true) {
        guard case .crop(var edit) = editMode else { return }
        let draft = edit.draft
        let oriented = SplatCropEditing.orientedUpright(draft, relativeTo: displayUpInSplatSpace)
        guard oriented != draft else { return }
        objectWillChange.send()
        edit.draft = oriented
        if edit.start.initialDraft == draft {
            edit.start.initialDraft = oriented
        }
        editMode = .crop(edit)
        if sync { syncFocus() }
    }

    func resetLevel() {
        let baseline = levelingBaseline
        guard effectiveLevel != baseline else { return }
        unlockForEditing()
        if displayRotationAngleDegrees(from: effectiveLevel, to: baseline) >= Self.followRotationThresholdDegrees {
            viewport.setLeveling(baseline, followingRotation: true)
        }
        setLevel(baseline)
    }

    private func commitLevel(_ level: ViewerLevel) {
        changeCleanup(named: StageCleanupUndo.leveling) { scene in
            scene.sessionLevel = level
        }
    }

    private func registerRotationDraftUndo(restoring previous: ViewerLevel) {
        guard let token = rotationEditStart?.token ?? rotationUndoTokens.last,
              let manager = undoManager else { return }
        manager.registerUndo(withTarget: token) { [weak self] _ in
            self?.restoreRotationDraft(previous)
        }
        manager.setActionName(StageCleanupUndo.leveling)
    }

    private func restoreRotationDraft(_ level: ViewerLevel) {
        if case .rotation(var edit) = editMode {
            let current = edit.draft
            if displayRotationAngleDegrees(from: current, to: level) >= Self.followRotationThresholdDegrees {
                viewport.setLeveling(level, followingRotation: true)
            }
            objectWillChange.send()
            edit.draft = level
            editMode = .rotation(edit)
            registerRotationDraftUndo(restoring: current)
            syncFocus()
            viewport.requestDraw()
        } else {
            commitLevel(level)
        }
    }

    private func installRotationInput() {
        installHandleInput(
            hit: { [weak self] point in self?.rotationRingHit(at: point) != nil },
            drag: { [weak self] phase, point, modifiers in
                self?.dragRotationRing(phase, at: point, modifiers: modifiers)
            },
            hover: { [weak self] point in
                guard let self, case .rotation(var edit) = editMode else { return }
                let axis = point.flatMap { self.rotationRingHit(at: $0)?.axis }
                if axis != edit.hoveredAxis {
                    edit.hoveredAxis = axis
                    editMode = .rotation(edit)
                    viewport.requestDraw()
                }
            }
        )
    }

    func rotationRingHit(at point: CGPoint) -> SplatRotationGizmo.Hit? {
        guard isEditingRotation,
              let projection = viewport.splatProjection,
              let displayEye = rotationDisplayEye,
              let frame = currentRotationGizmoFrame(projection: projection) else {
            return nil
        }
        let displayViewProjection = projection.viewProjection * viewport.viewOnlyModelMatrix.inverse
        return SplatRotationGizmo.hitTest(
            point: point,
            frame: frame,
            displayEye: displayEye,
            projectDisplay: { displayPoint in
                ViewportModel.viewPoint(
                    of: displayPoint,
                    viewProjection: displayViewProjection,
                    viewSize: projection.viewSize
                )
            }
        )
    }

    var isViewOnlyFlipped: Bool {
        if viewport.hasSplat, let renderer = viewport.renderer {
            return renderer.isViewOnlyFlipActive
        }
        return levelingFrame.map { abs($0.flip.real) < 0.5 } ?? false
    }

    nonisolated static func gizmoAngles(for level: ViewerLevel, isFlipped: Bool) -> SplatRotationAngles {
        let roll = isFlipped
            ? SplatLevelingMath.wrapped(level.rollDegrees + 180)
            : level.rollDegrees
        return SplatRotationAngles(
            pitchDegrees: level.pitchDegrees,
            rollDegrees: roll,
            yawDegrees: level.yawDegrees
        )
    }

    nonisolated static func level(fromGizmoAngles angles: SplatRotationAngles, isFlipped: Bool) -> ViewerLevel {
        let roll = isFlipped
            ? SplatLevelingMath.wrapped(angles.rollDegrees - 180)
            : angles.rollDegrees
        return ViewerLevel(
            pitchDegrees: angles.pitchDegrees,
            rollDegrees: roll,
            yawDegrees: angles.yawDegrees
        )
    }

    func dragRotationRing(_ phase: ViewerHandleDragPhase, at point: CGPoint, modifiers: ViewerKeyboardModifiers) {
        guard case .rotation(var edit) = editMode else { return }
        switch phase {
        case .began:
            guard let projection = viewport.splatProjection,
                  let displayEye = rotationDisplayEye,
                  let frame = currentRotationGizmoFrame(projection: projection),
                  let hit = rotationRingHit(at: point) else {
                return
            }
            let flipped = isViewOnlyFlipped
            let startLevel = edit.draft
            let displayViewProjection = projection.viewProjection * viewport.viewOnlyModelMatrix.inverse
            let start = SplatRotationGizmo.beginDrag(
                hit: hit,
                frame: frame,
                startAngles: Self.gizmoAngles(for: startLevel, isFlipped: flipped),
                startPoint: point,
                displayEye: displayEye,
                projectDisplay: { displayPoint in
                    ViewportModel.viewPoint(
                        of: displayPoint,
                        viewProjection: displayViewProjection,
                        viewSize: projection.viewSize
                    )
                }
            )
            edit.drag = StageRotationDrag(
                start: start,
                startLevel: startLevel,
                isFlipped: flipped,
                isSnapped: modifiers.contains(.shift)
            )
            editMode = .rotation(edit)
            viewport.requestDraw()

        case .changed:
            guard var drag = edit.drag else { return }
            let update = SplatRotationGizmo.updateDrag(
                start: drag.start,
                currentPoint: point,
                previousRawDeltaRadians: drag.lastRawDeltaRadians,
                previousAngles: Self.gizmoAngles(for: edit.draft, isFlipped: drag.isFlipped),
                shift: modifiers.contains(.shift)
            )
            drag.lastRawDeltaRadians = update.rawDeltaRadians
            drag.appliedRadians = update.appliedRadians
            drag.isSnapped = update.isSnapped
            let nextLevel = Self.level(fromGizmoAngles: update.angles, isFlipped: drag.isFlipped)
            let levelChanged = nextLevel != edit.draft
            if levelChanged {
                drag.changed = true
                objectWillChange.send()
                edit.draft = nextLevel
            }
            edit.drag = drag
            editMode = .rotation(edit)
            // a new level redraws through syncFocus; only the ring's own state needs a frame otherwise
            if levelChanged {
                syncFocus()
            } else {
                viewport.requestDraw()
            }

        case .ended:
            if let drag = edit.drag, drag.changed, edit.draft != drag.startLevel {
                registerRotationDraftUndo(restoring: drag.startLevel)
            }
            edit.drag = nil
            editMode = .rotation(edit)
            if let axis = rotationRingHit(at: point)?.axis {
                edit.hoveredAxis = axis
                editMode = .rotation(edit)
            } else if edit.hoveredAxis != nil {
                edit.hoveredAxis = nil
                editMode = .rotation(edit)
            }
            viewport.requestDraw()
        }
    }

    private var rotationDisplayEye: SIMD3<Float>? {
        if let eye = viewport.renderer?.cameraState.cameraPosition { return eye }
        guard let splatEye = viewport.splatEye else { return nil }
        return Self.transformPoint(splatEye, by: viewport.viewOnlyModelMatrix)
    }

    private func fallbackRotationGizmoFrame(
        heading: SIMD3<Float>,
        subjectDisplay: SIMD3<Float>
    ) -> SplatRotationGizmo.Frame {
        let radius = displayedCrop?.framingSphere.radius ?? cropScale * 0.5
        return SplatRotationGizmo.Frame(
            center: subjectDisplay,
            radius: max(radius, 1e-4),
            heading: SplatRotationGizmo.normalizedHorizontal(heading)
        )
    }

    private func currentRotationGizmoFrame(
        projection: (viewProjection: simd_float4x4, viewSize: CGSize)
    ) -> SplatRotationGizmo.Frame? {
        if let drag = rotationDrag { return drag.start.frame }
        let heading = levelingFrame?.heading ?? SIMD3<Float>(0, 0, -1)
        let modelMatrix = viewport.viewOnlyModelMatrix
        let subjectSplat = displayedCrop?.center ?? focusBounds?.center ?? finalSceneBounds?.center ?? .zero
        let subjectDisplay = Self.transformPoint(subjectSplat, by: modelMatrix)
        let displayViewProjection = projection.viewProjection * modelMatrix.inverse

        if let state = viewport.renderer?.cameraState {
            return SplatRotationGizmo.frame(
                subjectDisplayCenter: subjectDisplay,
                fallbackDisplayCenter: state.target,
                displayEye: state.cameraPosition,
                displayForward: state.forwardDirection,
                verticalFOV: state.effectiveVerticalFOV,
                viewSize: projection.viewSize,
                heading: heading,
                projectDisplay: { displayPoint in
                    ViewportModel.viewPoint(
                        of: displayPoint,
                        viewProjection: displayViewProjection,
                        viewSize: projection.viewSize
                    )
                }
            )
        }
        return fallbackRotationGizmoFrame(heading: heading, subjectDisplay: subjectDisplay)
    }

    private func rotationGizmoFrame(in context: ViewerGuideContext) -> SplatRotationGizmo.Frame? {
        if let drag = rotationDrag { return drag.start.frame }
        if let projection = viewport.splatProjection {
            return currentRotationGizmoFrame(projection: projection)
        }
        let heading = levelingFrame?.heading ?? SIMD3<Float>(0, 0, -1)
        let subjectSplat = displayedCrop?.center ?? focusBounds?.center ?? finalSceneBounds?.center ?? .zero
        let subjectDisplay = Self.transformPoint(subjectSplat, by: viewport.viewOnlyModelMatrix)
        return fallbackRotationGizmoFrame(heading: heading, subjectDisplay: subjectDisplay)
    }

    nonisolated static func transformPoint(_ point: SIMD3<Float>, by matrix: simd_float4x4) -> SIMD3<Float> {
        let p = matrix * SIMD4<Float>(point, 1)
        return SIMD3<Float>(p.x, p.y, p.z)
    }

    func noteLevelingActivity() {
        let now = Date()
        if var fade = levelGridFade {
            fade.activity = now
            levelGridFade = fade
        } else {
            levelGridFade = LevelGridFade(activity: now, task: makeGridFadeTask())
        }
        refreshGuide()
    }

    @discardableResult
    func setOpeningView() -> Bool {
        guard canSetOpeningView, let camera = viewport.currentSplatSpaceCamera else { return false }
        changeCleanup(named: StageCleanupUndo.openingView) { $0.sessionOpeningViewOverride = .custom(camera) }
        return true
    }

    func clearOpeningView() {
        guard effectiveOpeningView != nil else { return }
        changeCleanup(named: StageCleanupUndo.clearOpeningView) { $0.sessionOpeningViewOverride = .cleared }
    }

    var cleanupSnapshot: StageCleanupSnapshot {
        StageCleanupSnapshot(
            focus: effectiveFocusPreference,
            focusOverride: focusOverride,
            level: committedLevel,
            openingView: effectiveOpeningView
        )
    }

    func beginCleanupChange() {
        if pendingUndo == nil { pendingUndo = cleanupSnapshot }
    }

    func endCleanupChange(named name: String) {
        guard let before = pendingUndo else { return }
        pendingUndo = nil
        let after = cleanupSnapshot
        guard before != after else { return }
        store(after, comparedWith: before)
        registerUndo(named: name, restoring: before)
    }

    private func changeCleanup(named name: String, _ change: (StageScene) -> Void) {
        let isGrouped = pendingUndo != nil
        if !isGrouped { beginCleanupChange() }
        change(self)
        syncFocus()
        if !isGrouped { endCleanupChange(named: name) }
    }

    private func registerUndo(named name: String, restoring snapshot: StageCleanupSnapshot) {
        guard let manager = undoManager else { return }
        manager.registerUndo(withTarget: self) { scene in
            let current = scene.cleanupSnapshot
            scene.apply(snapshot)
            scene.store(snapshot, comparedWith: current, restoring: true)
            scene.registerUndo(named: name, restoring: current)
        }
        manager.setActionName(name)
    }

    func apply(_ snapshot: StageCleanupSnapshot) {
        let previousCommittedFocus = effectiveFocusPreference
        let previousCommittedLevel = committedLevel
        let previousEffectiveLevel = effectiveLevel
        sessionFocus = snapshot.focus
        focusOverride = snapshot.focusOverride
        sessionLevel = snapshot.level
        sessionOpeningViewOverride = snapshot.openingView.map(OpeningViewOverride.custom) ?? .cleared
        if case .crop(var edit) = editMode {
            if snapshot.focus?.region != previousCommittedFocus?.region {
                if let restored = SplatFocus.bounds(source: focusSource, preference: snapshot.focus) ?? defaultCropRegion {
                    objectWillChange.send()
                    edit.draft = SplatCropEditing.orientedUpright(restored, relativeTo: displayUpInSplatSpace)
                    editMode = .crop(edit)
                }
            } else if snapshot.level != previousCommittedLevel {
                reorientCropDraftUprightIfNeeded(sync: false)
            }
        }
        if case .rotation(var edit) = editMode, snapshot.level != previousCommittedLevel {
            objectWillChange.send()
            edit.draft = snapshot.level
            editMode = .rotation(edit)
        }
        if effectiveLevel != previousEffectiveLevel,
           displayRotationAngleDegrees(from: previousEffectiveLevel, to: effectiveLevel) >= Self.followRotationThresholdDegrees {
            viewport.setLeveling(effectiveLevel, followingRotation: true)
        }
        syncFocus()
        if !isEditingRotation && snapshot.level != previousEffectiveLevel { noteLevelingActivity() }
    }

    func store(_ snapshot: StageCleanupSnapshot, comparedWith previous: StageCleanupSnapshot, restoring: Bool = false) {
        guard let url = binding.projectURL else { return }
        if snapshot.focus != previous.focus || snapshot.focusOverride != previous.focusOverride {
            var focus = snapshot.focus ?? ViewerFocusPreference()
            if let override = snapshot.focusOverride { focus.mode = override ? .on : .off }
            onViewerEdit?(url, .focus(focus))
        }
        if snapshot.level != previous.level {
            onViewerEdit?(url, .leveling(snapshot.level.preference))
        }
        if snapshot.openingView != previous.openingView {
            updateFinalCamera()
            if restoring || snapshot.openingView == nil {
                unlockForEditing()
                viewport.resetCamera()
            }
            onViewerEdit?(url, .openingView(snapshot.openingView?.storedView))
        }
    }

    var splatSelectionSource: SplatSelectionSource? {
        // The renderer still owns the last preview until the final file is ready.
        guard isFocusLive, !isLoadingFinalSplat, viewport.loadState == .ready,
              let splat = viewport.renderer?.modelRenderer as? SplatRenderer else { return nil }
        return splat.selectionSource()
    }

    func scheduleSplatCount(_ filter: SplatFilter) {
        #if DEBUG
        if isFocusLive, let count = testingSplatCount {
            setSplatCountState(.ready(filter: filter, shown: count, total: count))
            return
        }
        #endif
        guard isFocusLive, let source = splatSelectionSource, source.splatCount > 0 else {
            setSplatCountState(.unavailable)
            return
        }
        let total = source.splatCount
        if countedFilter == filter {
            switch splatCountState {
            case .counting(let active, let oldTotal, let lastKnown, let task) where oldTotal != total:
                setSplatCountState(.counting(filter: active, total: total, lastKnown: lastKnown, task: task), cancelCurrent: false)
            case .ready(let active, let shown, let oldTotal) where oldTotal != total:
                setSplatCountState(.ready(filter: active, shown: shown, total: total))
            case .failed(let active, let oldTotal) where oldTotal != total:
                setSplatCountState(.failed(filter: active, total: total))
            default:
                break
            }
            return
        }
        if filter == .none {
            setSplatCountState(.ready(filter: filter, shown: total, total: total))
            return
        }
        let lastKnown = shownSplatCount == 0 ? nil : shownSplatCount
        let workers = isPipelineRunActive ? Self.splatCountWorkersDuringRun : SplatSelectionSource.defaultMaximumWorkers
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.splatCountDebounce)
            guard !Task.isCancelled else { return }
            do {
                let count = try await source.survivorCount(for: filter, maximumWorkers: workers)
                guard !Task.isCancelled, let self, self.countedFilter == filter else { return }
                self.setSplatCountState(.ready(filter: filter, shown: count, total: total))
            } catch {
                guard !Task.isCancelled, let self, self.countedFilter == filter else { return }
                self.setSplatCountState(.failed(filter: filter, total: total))
            }
        }
        setSplatCountState(.counting(filter: filter, total: total, lastKnown: lastKnown, task: task))
    }

    func loadTraceTable() {
        traceTableTask?.cancel()
        guard let source = splatSelectionSource else { return }
        let token = bindToken
        traceTableTask = Task { [weak self] in
            guard let table = try? await SplatTraceTable.load(from: source), !Task.isCancelled,
                  let self, self.bindToken == token else { return }
            traceTable = table
            syncFocus()
        }
    }

    func refreshGuide() {
        let needsGuide = isEditingCrop || isEditingRotation || levelGridActivity != nil
        if needsGuide {
            if viewport.guideProvider == nil {
                viewport.guideProvider = { [weak self] context in self?.guide(in: context) }
            } else {
                viewport.requestDraw()
            }
        } else if viewport.guideProvider != nil {
            viewport.guideProvider = nil
        }
    }

    func guide(in context: ViewerGuideContext, now: Date = Date()) -> ViewerGuide? {
        if isEditingRotation, let frame = rotationGizmoFrame(in: context) {
            let modelMatrix = viewport.viewOnlyModelMatrix
            let displayEye = viewport.renderer?.cameraState.cameraPosition
                ?? Self.transformPoint(context.eye, by: modelMatrix)
            let activeVisual = rotationDrag.map { drag in
                SplatRotationGizmo.ActiveDragVisual(
                    axis: drag.start.axis,
                    grabRingAngle: drag.start.grabRingAngle,
                    appliedRadians: drag.appliedRadians,
                    isSnapped: drag.isSnapped
                )
            }
            return SplatRotationGizmo.buildGuide(
                frame: frame,
                displayEye: displayEye,
                modelMatrix: modelMatrix,
                hoveredAxis: activeRotationAxis == nil ? hoveredRotationAxis : nil,
                activeDrag: activeVisual,
                accentColor: ViewerGuideStyle.stageAccentColor
            )
        }
        var guide = ViewerGuide()
        if isEditingCrop, let region = cropDraft {
            guide.segments = SplatCropEditing.outline(of: region, eye: context.eye).map {
                ViewerGuide.Segment(a: $0.0, b: $0.1)
            }
            let highlighted = activeCropHandle ?? hoveredCropHandle
            guide.handles = SplatCropEditing.handlePositions(of: region, eye: context.eye).map {
                ViewerGuide.Handle(position: $0.1, isSquare: $0.0.isSquare, isActive: $0.0 == highlighted)
            }
        }
        if let opacity = Self.gridOpacity(since: levelGridActivity, now: now), opacity > 0 {
            guide.gridOpacity = opacity
            guide.segments += levelGrid()
        }
        return guide.segments.isEmpty && guide.handles.isEmpty ? nil : guide
    }

    nonisolated static func gridOpacity(since activity: Date?, now: Date) -> Float? {
        guard let activity else { return nil }
        let elapsed = now.timeIntervalSince(activity) - ViewerGuideStyle.gridFadeDelay
        if elapsed <= 0 { return 1 }
        return Float(max(0, 1 - elapsed / ViewerGuideStyle.gridFadeDuration))
    }

    func levelGrid() -> [ViewerGuide.Segment] {
        let center = displayedCrop?.center ?? focusBounds?.center ?? finalSceneBounds?.center ?? .zero
        let radius = displayedCrop?.framingSphere.radius ?? cropScale * 0.5
        return Self.levelGrid(center: center, radius: radius, modelMatrix: viewport.viewOnlyModelMatrix)
    }

    nonisolated static let defaultGridSteps = 96
    // the grid redraws every frame while it shows, so its circle is sampled once
    nonisolated static let defaultGridCircle = unitCircle(steps: defaultGridSteps)

    nonisolated static func unitCircle(steps: Int) -> [SIMD2<Float>] {
        (0...steps).map { step in
            let t = Float(step) / Float(steps) * 2 * .pi
            return SIMD2(cos(t), sin(t))
        }
    }

    nonisolated static func levelGrid(center: SIMD3<Float>, radius: Float, modelMatrix: simd_float4x4, steps: Int = StageScene.defaultGridSteps) -> [ViewerGuide.Segment] {
        let inverse = modelMatrix.inverse
        let c4 = modelMatrix * SIMD4<Float>(center, 1)
        let c = SIMD3<Float>(c4.x, c4.y, c4.z)
        func back(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let q = inverse * SIMD4<Float>(p, 1)
            return SIMD3<Float>(q.x, q.y, q.z)
        }
        let circle = steps == defaultGridSteps ? defaultGridCircle : unitCircle(steps: steps)
        var segments: [ViewerGuide.Segment] = []
        segments.reserveCapacity(2 * steps + 2)
        for ring: Float in [1, 0.5] {
            let r = radius * ring
            for step in 0..<steps {
                let p0 = circle[step] * r
                let p1 = circle[step + 1] * r
                segments.append(ViewerGuide.Segment(
                    a: back(c + SIMD3(p0.x, 0, p0.y)),
                    b: back(c + SIMD3(p1.x, 0, p1.y)),
                    tone: .grid
                ))
            }
        }
        for axis in [SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1)] {
            segments.append(ViewerGuide.Segment(a: back(c - axis * radius), b: back(c + axis * radius), tone: .grid))
        }
        return segments
    }

    private var gridHoldRemaining: TimeInterval {
        levelGridActivity.map { $0.addingTimeInterval(ViewerGuideStyle.gridFadeDelay).timeIntervalSinceNow } ?? 0
    }

    // a running loop re-reads levelGridFade?.activity, so newer activity just extends the hold
    private func makeGridFadeTask() -> Task<Void, Never> {
        Task { [weak self] in
            while let hold = self?.gridHoldRemaining, !Task.isCancelled {
                // the grid is fully opaque through the hold, so sleep it out and only step the fade
                try? await Task.sleep(for: hold > 0 ? .seconds(hold) : .milliseconds(33))
                guard let self, !Task.isCancelled else { return }
                guard hold <= 0 else { continue }
                let opacity = Self.gridOpacity(since: levelGridActivity, now: Date()) ?? 0
                viewport.requestDraw()
                if opacity <= 0 {
                    levelGridFade = nil
                    refreshGuide()
                    return
                }
            }
        }
    }
}
