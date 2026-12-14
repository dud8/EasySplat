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
    static let followRotationThresholdDegrees: Float = 30

    private var undoManager: UndoManager? { viewport.view.window?.undoManager }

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
        sessionOpeningView ?? ViewerOpeningCamera(focusContext.openingView)
    }

    var minimumOpacity: Double { effectiveFocusPreference?.effectiveMinimumOpacity ?? 0 }

    var largestSplatPercentile: Double { effectiveFocusPreference?.effectiveLargestSplatPercentile ?? 1 }

    var displayedCrop: SplatFocusBounds? { isEditingCrop ? cropDraft : focusBounds }

    var hasCustomCrop: Bool { effectiveFocusPreference?.region.flatMap(SplatFocusBounds.init(region:)) != nil }

    var canEditCleanup: Bool { isFocusLive && splatPresence == .final }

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
        sessionFocus = nil
        sessionLevel = nil
        automaticLevelBaseline = nil
        sessionOpeningView = nil
        pendingUndo = nil
        pendingCropDraftUndo = nil
        pendingRotationDraftUndo = nil
        traceTableTask?.cancel()
        traceTableTask = nil
        if traceTable != nil { traceTable = nil }
        cropCountTask?.cancel()
        cropCountTask = nil
        countedFilter = nil
        if shownSplatCount != nil { shownSplatCount = nil }
        if totalSplatCount != nil { totalSplatCount = nil }
        levelGridActivity = nil
        gridFadeTask?.cancel()
        gridFadeTask = nil
        refreshGuide()
    }

    @discardableResult
    func beginCropEditing() -> Bool {
        guard !isEditingCrop, canEditCleanup else { return false }
        if isEditingRotation { endRotationEditing(commit: true) }
        if pendingUndo != nil { endCleanupChange(named: StageCleanupUndo.cleanup) }
        let hadExisting = focusBounds != nil
        guard let rawRegion = focusBounds ?? defaultCropRegion else { return false }
        let region = SplatCropEditing.orientedUpright(rawRegion, relativeTo: displayUpInSplatSpace)
        if viewport.lockTargetCameraID != nil { viewport.unlock() }
        let token = StageUndoToken()
        cropUndoTokens.append(token)
        cropEditStart = StageCropEditStart(token: token, initialDraft: region, hadExistingRegion: hadExisting)
        cropDraft = region
        isEditingCrop = true
        installCropInput()
        refreshGuide()
        syncFocus()
        return true
    }

    func endCropEditing(commit: Bool) {
        guard isEditingCrop else { return }
        let draft = cropDraft
        let start = cropEditStart
        isEditingCrop = false
        cropDraft = nil
        activeCropHandle = nil
        hoveredCropHandle = nil
        cropDrag = nil
        cropEditStart = nil
        pendingCropDraftUndo = nil
        removeViewportHandleInput()
        if let token = start?.token {
            undoManager?.removeAllActions(withTarget: token)
            cropUndoTokens.removeAll { $0 === token }
        }
        if commit, let draft {
            let changed = start?.hadExistingRegion != true || draft != start?.initialDraft || !isFocusOn
            if changed { commitRegion(draft) }
        }
        syncFocus()
        refreshGuide()
    }

    func toggleCropEditing() -> Bool {
        if isEditingCrop {
            endCropEditing(commit: true)
            return true
        }
        return beginCropEditing()
    }

    func chooseCropShape(_ shape: SplatCropShape) {
        guard let region = displayedCrop, SplatCropShape(region.shape) != shape else { return }
        updateCrop(SplatCropEditing.converting(region, to: shape))
    }

    func chooseCropEdge(_ edge: SplatCropEdge) {
        guard var region = cropDraft, SplatCropEdge(softness: region.edgeSoftness) != edge else { return }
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
        changeCleanup(named: StageCleanupUndo.crop) {
            var focus = $0.effectiveFocusPreference ?? ViewerFocusPreference()
            focus.region = nil
            $0.sessionFocus = focus
        }
    }

    func beginCropDraftChange() {
        if isEditingCrop {
            if pendingCropDraftUndo == nil { pendingCropDraftUndo = cropDraft }
        } else {
            beginCleanupChange()
        }
    }

    func endCropDraftChange() {
        if isEditingCrop {
            guard let before = pendingCropDraftUndo else { return }
            pendingCropDraftUndo = nil
            if let current = cropDraft, current != before {
                registerDraftUndo(restoring: before)
            }
        } else {
            endCleanupChange(named: StageCleanupUndo.crop)
        }
    }

    func updateCrop(_ region: SplatFocusBounds) {
        guard region.isUsable else { return }
        if isEditingCrop {
            guard let previous = cropDraft, previous != region else { return }
            cropDraft = region
            if pendingCropDraftUndo == nil {
                registerDraftUndo(restoring: previous)
            }
            syncFocus()
            viewport.requestDraw()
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
        if isEditingCrop {
            guard let current = cropDraft else { return }
            cropDraft = SplatCropEditing.orientedUpright(region, relativeTo: displayUpInSplatSpace)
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
                guard let self else { return }
                let handle = point.flatMap { self.cropHandle(at: $0) }
                if handle != hoveredCropHandle {
                    hoveredCropHandle = handle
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
        guard isEditingCrop, let region = cropDraft, let eye = viewport.splatEye else { return nil }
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
        switch phase {
        case .began:
            guard let handle = cropHandle(at: point), let region = cropDraft,
                  let ray = viewport.splatRay(at: point), let eye = viewport.splatEye else { return }
            cropDrag = StageCropDrag(start: SplatCropDragMapping.Start(
                handle: handle,
                region: region,
                point: point,
                ray: ray,
                rim: SplatCropEditing.rimDirection(of: region, eye: eye)
            ))
            activeCropHandle = handle
            viewport.requestDraw()
        case .changed:
            guard var drag = cropDrag, let ray = viewport.splatRay(at: point) else { return }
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
            guard next.isUsable, next != cropDraft else { return }
            drag.changed = true
            cropDrag = drag
            cropDraft = next
            syncFocus()
            viewport.requestDraw()
        case .ended:
            if let drag = cropDrag, drag.changed, cropDraft != drag.start.region {
                registerDraftUndo(restoring: drag.start.region)
            }
            cropDrag = nil
            activeCropHandle = nil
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
        let isGrouped = pendingUndo != nil
        if !isGrouped { beginCleanupChange() }
        var focus = effectiveFocusPreference ?? ViewerFocusPreference()
        change(&focus)
        focus.mode = .on
        sessionFocus = focus
        focusOverride = true
        syncFocus()
        if !isGrouped { endCleanupChange(named: StageCleanupUndo.cleanup) }
    }

    @discardableResult
    func beginRotationEditing() -> Bool {
        guard !isEditingRotation, canEditCleanup else { return false }
        if isEditingCrop { endCropEditing(commit: true) }
        if pendingUndo != nil { endCleanupChange(named: StageCleanupUndo.cleanup) }
        if viewport.lockTargetCameraID != nil { viewport.unlock() }
        viewport.renderer?.clearCameraRoll()
        let initial = committedLevel
        let token = StageUndoToken()
        rotationUndoTokens.append(token)
        rotationEditStart = StageRotationEditStart(token: token, initialLevel: initial)
        rotationDraft = initial
        isEditingRotation = true
        levelGridActivity = nil
        gridFadeTask?.cancel()
        gridFadeTask = nil
        installRotationInput()
        refreshGuide()
        syncFocus()
        return true
    }

    func endRotationEditing(commit: Bool) {
        guard isEditingRotation else { return }
        let draft = rotationDraft
        let start = rotationEditStart
        isEditingRotation = false
        rotationDraft = nil
        activeRotationAxis = nil
        hoveredRotationAxis = nil
        rotationDrag = nil
        rotationEditStart = nil
        pendingRotationDraftUndo = nil
        removeViewportHandleInput()
        if let token = start?.token {
            undoManager?.removeAllActions(withTarget: token)
            rotationUndoTokens.removeAll { $0 === token }
        }
        if commit, let draft, draft != start?.initialLevel {
            commitLevel(draft)
        } else if !commit, let draft, draft != committedLevel,
                  displayRotationAngleDegrees(from: draft, to: committedLevel) >= Self.followRotationThresholdDegrees {
            viewport.setLeveling(committedLevel, followingRotation: true)
        }
        syncFocus()
        refreshGuide()
    }

    @discardableResult
    func toggleRotationEditing() -> Bool {
        if isEditingRotation {
            endRotationEditing(commit: true)
            return true
        }
        return beginRotationEditing()
    }

    func beginLevelChange() {
        if isEditingRotation {
            if pendingRotationDraftUndo == nil { pendingRotationDraftUndo = rotationDraft ?? committedLevel }
        } else {
            beginCleanupChange()
        }
    }

    func endLevelChange() {
        if isEditingRotation {
            guard let before = pendingRotationDraftUndo else { return }
            pendingRotationDraftUndo = nil
            if let current = rotationDraft, current != before {
                registerRotationDraftUndo(restoring: before)
            }
        } else {
            endCleanupChange(named: StageCleanupUndo.leveling)
        }
    }

    func setLevel(_ level: ViewerLevel) {
        if viewport.lockTargetCameraID != nil { viewport.unlock() }
        if isEditingRotation {
            let previous = rotationDraft ?? committedLevel
            guard previous != level else { return }
            rotationDraft = level
            if pendingRotationDraftUndo == nil {
                registerRotationDraftUndo(restoring: previous)
            }
            syncFocus()
            viewport.requestDraw()
            return
        }
        let isGrouped = pendingUndo != nil
        if !isGrouped { beginCleanupChange() }
        sessionLevel = level
        reorientCropDraftUprightIfNeeded(sync: false)
        noteLevelingActivity()
        syncFocus()
        if !isGrouped { endCleanupChange(named: StageCleanupUndo.leveling) }
    }

    func reorientCropDraftUprightIfNeeded(sync: Bool = true) {
        guard isEditingCrop, let draft = cropDraft else { return }
        let oriented = SplatCropEditing.orientedUpright(draft, relativeTo: displayUpInSplatSpace)
        guard oriented != draft else { return }
        cropDraft = oriented
        if cropEditStart?.initialDraft == draft {
            cropEditStart?.initialDraft = oriented
        }
        if sync { syncFocus() }
    }

    func resetLevel() {
        let baseline = levelingBaseline
        guard effectiveLevel != baseline else { return }
        if viewport.lockTargetCameraID != nil { viewport.unlock() }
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
        if isEditingRotation {
            let current = rotationDraft ?? committedLevel
            if displayRotationAngleDegrees(from: current, to: level) >= Self.followRotationThresholdDegrees {
                viewport.setLeveling(level, followingRotation: true)
            }
            rotationDraft = level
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
                guard let self else { return }
                let axis = point.flatMap { self.rotationRingHit(at: $0)?.axis }
                if axis != hoveredRotationAxis {
                    hoveredRotationAxis = axis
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
        switch phase {
        case .began:
            guard isEditingRotation,
                  let projection = viewport.splatProjection,
                  let displayEye = rotationDisplayEye,
                  let frame = currentRotationGizmoFrame(projection: projection),
                  let hit = rotationRingHit(at: point) else {
                return
            }
            let flipped = isViewOnlyFlipped
            let startLevel = effectiveLevel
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
            rotationDrag = StageRotationDrag(
                start: start,
                startLevel: startLevel,
                isFlipped: flipped,
                isSnapped: modifiers.contains(.shift)
            )
            activeRotationAxis = hit.axis
            viewport.requestDraw()

        case .changed:
            guard var drag = rotationDrag else { return }
            let update = SplatRotationGizmo.updateDrag(
                start: drag.start,
                currentPoint: point,
                previousRawDeltaRadians: drag.lastRawDeltaRadians,
                previousAngles: Self.gizmoAngles(for: effectiveLevel, isFlipped: drag.isFlipped),
                shift: modifiers.contains(.shift)
            )
            drag.lastRawDeltaRadians = update.rawDeltaRadians
            drag.appliedRadians = update.appliedRadians
            drag.isSnapped = update.isSnapped
            let nextLevel = Self.level(fromGizmoAngles: update.angles, isFlipped: drag.isFlipped)
            if nextLevel != rotationDraft {
                drag.changed = true
                rotationDraft = nextLevel
                syncFocus()
            }
            rotationDrag = drag
            viewport.requestDraw()

        case .ended:
            if let drag = rotationDrag, drag.changed, rotationDraft != drag.startLevel {
                registerRotationDraftUndo(restoring: drag.startLevel)
            }
            rotationDrag = nil
            activeRotationAxis = nil
            hoveredRotationAxis = rotationRingHit(at: point)?.axis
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
                verticalFOV: state.verticalFOV,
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
        levelGridActivity = Date()
        refreshGuide()
        startGridFade()
    }

    @discardableResult
    func setOpeningView() -> Bool {
        guard canEditCleanup, let camera = viewport.currentSplatSpaceCamera else { return false }
        changeCleanup(named: StageCleanupUndo.openingView) { $0.sessionOpeningView = .some(camera) }
        return true
    }

    func clearOpeningView() {
        guard effectiveOpeningView != nil else { return }
        changeCleanup(named: StageCleanupUndo.clearOpeningView) { $0.sessionOpeningView = .some(nil) }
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
            scene.store(snapshot, comparedWith: current)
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
        sessionOpeningView = .some(snapshot.openingView)
        if isEditingCrop {
            if snapshot.focus?.region != previousCommittedFocus?.region {
                let restored = SplatFocus.bounds(source: focusSource, preference: snapshot.focus) ?? defaultCropRegion
                cropDraft = restored.map {
                    SplatCropEditing.orientedUpright($0, relativeTo: displayUpInSplatSpace)
                }
            } else if snapshot.level != previousCommittedLevel {
                reorientCropDraftUprightIfNeeded(sync: false)
            }
        }
        if isEditingRotation, snapshot.level != previousCommittedLevel {
            rotationDraft = snapshot.level
        }
        if effectiveLevel != previousEffectiveLevel,
           displayRotationAngleDegrees(from: previousEffectiveLevel, to: effectiveLevel) >= Self.followRotationThresholdDegrees {
            viewport.setLeveling(effectiveLevel, followingRotation: true)
        }
        syncFocus()
        if !isEditingRotation && snapshot.level != previousEffectiveLevel { noteLevelingActivity() }
    }

    func store(_ snapshot: StageCleanupSnapshot, comparedWith previous: StageCleanupSnapshot) {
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
            onViewerEdit?(url, .openingView(snapshot.openingView?.storedView))
        }
    }

    var splatSelectionSource: SplatSelectionSource? {
        guard splatPresence == .final || isFocusLive,
              let splat = viewport.renderer?.modelRenderer as? SplatRenderer else { return nil }
        return splat.selectionSource()
    }

    func scheduleSplatCount(_ filter: SplatFilter) {
        guard isFocusLive, let source = splatSelectionSource, source.splatCount > 0 else {
            cropCountTask?.cancel()
            cropCountTask = nil
            countedFilter = nil
            if shownSplatCount != nil { shownSplatCount = nil }
            if totalSplatCount != nil { totalSplatCount = nil }
            return
        }
        if totalSplatCount != source.splatCount { totalSplatCount = source.splatCount }
        guard filter != countedFilter else { return }
        countedFilter = filter
        cropCountTask?.cancel()
        if filter == .none {
            cropCountTask = nil
            if shownSplatCount != source.splatCount { shownSplatCount = source.splatCount }
            return
        }
        cropCountTask = Task { [weak self] in
            try? await Task.sleep(for: Self.splatCountDebounce)
            guard !Task.isCancelled else { return }
            guard let count = try? await source.survivorCount(for: filter), !Task.isCancelled,
                  let self, self.countedFilter == filter else { return }
            if shownSplatCount != count { shownSplatCount = count }
        }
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

    nonisolated static func levelGrid(center: SIMD3<Float>, radius: Float, modelMatrix: simd_float4x4, steps: Int = 96) -> [ViewerGuide.Segment] {
        let inverse = modelMatrix.inverse
        let c4 = modelMatrix * SIMD4<Float>(center, 1)
        let c = SIMD3<Float>(c4.x, c4.y, c4.z)
        func back(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let q = inverse * SIMD4<Float>(p, 1)
            return SIMD3<Float>(q.x, q.y, q.z)
        }
        var segments: [ViewerGuide.Segment] = []
        for ring: Float in [1, 0.5] {
            let r = radius * ring
            for step in 0..<steps {
                let t0 = Float(step) / Float(steps) * 2 * .pi
                let t1 = Float(step + 1) / Float(steps) * 2 * .pi
                segments.append(ViewerGuide.Segment(
                    a: back(c + SIMD3(cos(t0) * r, 0, sin(t0) * r)),
                    b: back(c + SIMD3(cos(t1) * r, 0, sin(t1) * r)),
                    tone: .grid
                ))
            }
        }
        for axis in [SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 0, 1)] {
            segments.append(ViewerGuide.Segment(a: back(c - axis * radius), b: back(c + axis * radius), tone: .grid))
        }
        return segments
    }

    private func startGridFade() {
        gridFadeTask?.cancel()
        gridFadeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, !Task.isCancelled else { return }
                let opacity = Self.gridOpacity(since: levelGridActivity, now: Date()) ?? 0
                viewport.requestDraw()
                if opacity <= 0 {
                    levelGridActivity = nil
                    refreshGuide()
                    return
                }
            }
        }
    }
}
