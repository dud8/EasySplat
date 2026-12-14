import AppKit
import Combine
import MetalSplatter
import SwiftUI

@MainActor
final class ResultStageControls: ObservableObject {
    private(set) static weak var active: ResultStageControls?

    private static let registry = NSMapTable<StageScene, ResultStageControls>.weakToStrongObjects()

    static func shared(for scene: StageScene) -> ResultStageControls {
        if let existing = registry.object(forKey: scene) { return existing }
        let controls = ResultStageControls(scene: scene)
        registry.setObject(controls, forKey: scene)
        return controls
    }

    private(set) weak var scene: StageScene?

    @Published var isComparing = false {
        didSet {
            guard isComparing != oldValue else { return }
            if !isComparing { isHoldingPhoto = false }
            scene?.isCleanupSuspended = isComparing
        }
    }
    @Published var wipeFraction: CGFloat = 0.5
    @Published private(set) var isHoldingPhoto = false
    @Published private(set) var lockFrame: StageFrame?
    @Published var isRetrainSheetPresented = false
    @Published var alert: ResultAlert?
    @Published private(set) var autoLevelNote: String?

    private struct FocusedFieldHandlers {
        var commit: () -> Void
        var cancel: () -> Void
    }

    private var lockObservation: AnyCancellable?
    private var sceneObservation: AnyCancellable?
    private var travelTask: Task<Void, Never>?
    private var autoLevelNoteTask: Task<Void, Never>?
    private var focusedFields: [UUID: FocusedFieldHandlers] = [:]

    func registerFocusedField(id: UUID, commit: @escaping () -> Void, cancel: @escaping () -> Void) {
        focusedFields[id] = FocusedFieldHandlers(commit: commit, cancel: cancel)
    }

    func unregisterFocusedField(id: UUID) {
        focusedFields.removeValue(forKey: id)
    }

    func commitFocusedFields() {
        let handlers = Array(focusedFields.values)
        for handler in handlers { handler.commit() }
    }

    func cancelFocusedFields() {
        let handlers = Array(focusedFields.values)
        for handler in handlers { handler.cancel() }
    }

    private init(scene: StageScene) {
        self.scene = scene
        lockObservation = scene.$lockedFrame
            .removeDuplicates()
            .sink { [weak self] frame in self?.lockedFrameChanged(frame) }
        sceneObservation = scene.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func activate() {
        Self.active = self
        scene?.viewport.onKeyCommand = { [weak self] key, phase in
            self?.handle(key, phase: phase) ?? false
        }
    }

    func deactivate() {
        if Self.active === self { Self.active = nil }
        scene?.viewport.onKeyCommand = nil
        isHoldingPhoto = false
    }

    var isLocked: Bool { lockFrame != nil }
    var canCompare: Bool { lockFrame?.comparisonImageURL != nil }

    var cameraFrames: [StageFrame] {
        scene?.frames.filter { $0.cameraID != nil } ?? []
    }

    func setRenderMode(_ mode: SplatRenderMode) {
        scene?.renderMode = mode
    }

    @discardableResult
    func toggleCameras() -> Bool {
        guard let scene, scene.canShowCameras else { return false }
        scene.showsCameras.toggle()
        return true
    }

    var canTintCamerasByError: Bool {
        guard let scene, scene.canShowCameras else { return false }
        return scene.frames.contains { $0.meanReprojectionError != nil }
    }

    var showsCamerasByError: Bool {
        guard let scene else { return false }
        return scene.showsCameras && scene.cameraTintMode == .reprojectionError
    }

    @discardableResult
    func setCameras(_ shown: Bool, byError: Bool) -> Bool {
        guard let scene, scene.canShowCameras, !byError || canTintCamerasByError else { return false }
        scene.cameraTintMode = shown && byError ? .reprojectionError : .uniform
        scene.showsCameras = shown
        return true
    }

    @discardableResult
    func toggleCamerasByError() -> Bool {
        setCameras(!showsCamerasByError, byError: true)
    }

    @discardableResult
    func togglePoints() -> Bool {
        guard let scene, scene.canShowCameras else { return false }
        scene.showsPoints.toggle()
        return true
    }

    func toggleFrames() {
        scene?.showsFilmstrip.toggle()
    }

    @discardableResult
    func toggleFocus() -> Bool {
        guard let scene, scene.isFocusAvailable, !scene.isEditingCrop else { return false }
        scene.toggleFocus()
        AccessibilityNotification.Announcement(
            scene.isFocusOn ? "Showing only the subject" : "Showing the whole scene"
        ).post()
        return true
    }

    var isEditingCrop: Bool { scene?.isEditingCrop ?? false }
    var isEditingRotation: Bool { scene?.isEditingRotation ?? false }

    private func toggleEditingMode(
        wasEditing: Bool,
        isEditingNow: () -> Bool,
        toggle: (StageScene) -> Bool,
        startedAnnouncement: String,
        endedAnnouncement: String
    ) -> Bool {
        guard let scene, wasEditing || scene.canEditCleanup else { return false }
        commitFocusedFields()
        guard toggle(scene) else { return false }
        if !wasEditing {
            isComparing = false
            if scene.lockedFrame == nil { endLock() }
        }
        AccessibilityNotification.Announcement(isEditingNow() ? startedAnnouncement : endedAnnouncement).post()
        return true
    }

    private func finishEditingMode(
        isEditing: Bool,
        keeping: Bool,
        end: (StageScene, Bool) -> Void,
        keptAnnouncement: String,
        unchangedAnnouncement: String
    ) {
        guard let scene, isEditing else { return }
        if keeping { commitFocusedFields() } else { cancelFocusedFields() }
        end(scene, keeping)
        AccessibilityNotification.Announcement(keeping ? keptAnnouncement : unchangedAnnouncement).post()
    }

    @discardableResult
    func toggleCropEditing() -> Bool {
        toggleEditingMode(
            wasEditing: isEditingCrop,
            isEditingNow: { self.isEditingCrop },
            toggle: { $0.toggleCropEditing() },
            startedAnnouncement: "Editing crop",
            endedAnnouncement: "Crop kept"
        )
    }

    func finishCropEditing(keeping: Bool) {
        finishEditingMode(
            isEditing: isEditingCrop,
            keeping: keeping,
            end: { $0.endCropEditing(commit: $1) },
            keptAnnouncement: "Crop kept",
            unchangedAnnouncement: "Crop unchanged"
        )
    }

    func resetCrop() {
        cancelFocusedFields()
        scene?.resetCrop()
    }

    @discardableResult
    func toggleRotationEditing() -> Bool {
        toggleEditingMode(
            wasEditing: isEditingRotation,
            isEditingNow: { self.isEditingRotation },
            toggle: { $0.toggleRotationEditing() },
            startedAnnouncement: "Editing rotation",
            endedAnnouncement: "Rotation kept"
        )
    }

    func finishRotationEditing(keeping: Bool) {
        finishEditingMode(
            isEditing: isEditingRotation,
            keeping: keeping,
            end: { $0.endRotationEditing(commit: $1) },
            keptAnnouncement: "Rotation kept",
            unchangedAnnouncement: "Rotation unchanged"
        )
    }

    func resetLevel() {
        cancelFocusedFields()
        scene?.resetLevel()
    }

    @discardableResult
    func setOpeningView() -> Bool {
        guard scene?.setOpeningView() == true else { return false }
        AccessibilityNotification.Announcement("Opening view set").post()
        return true
    }

    func clearOpeningView() {
        scene?.clearOpeningView()
    }

    static let alreadyLevelNoteDuration: Duration = .milliseconds(1500)
    static let refusalNoteDuration: Duration = .seconds(4)

    @discardableResult
    func autoLevel() -> Bool {
        guard let scene, scene.canEditCleanup else { return false }
        cancelFocusedFields()
        let outcome = scene.autoLevel()
        autoLevelNoteTask?.cancel()
        guard let note = outcome.note else {
            autoLevelNote = nil
            isComparing = false
            if scene.lockedFrame == nil { endLock() }
            AccessibilityNotification.Announcement("Leveled").post()
            return true
        }
        autoLevelNote = note
        AccessibilityNotification.Announcement(note).post()
        let duration = if case .alreadyLevel = outcome { Self.alreadyLevelNoteDuration } else { Self.refusalNoteDuration }
        autoLevelNoteTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.autoLevelNote = nil
        }
        return false
    }

    @discardableResult
    func stepCamera(by delta: Int) -> Bool {
        guard !isEditingCrop, !isEditingRotation else { return false }
        return scene?.stepCamera(by: delta) ?? false
    }

    @discardableResult
    func toggleCompare() -> Bool {
        guard canCompare else { return false }
        isComparing.toggle()
        return true
    }

    @discardableResult
    func cancel() -> Bool {
        if isEditingCrop {
            finishCropEditing(keeping: false)
            return true
        }
        if isEditingRotation {
            finishRotationEditing(keeping: false)
            return true
        }
        if scene?.unplacedSelection != nil {
            scene?.selectedFrameName = nil
            return true
        }
        guard isLocked || scene?.viewport.lockTargetCameraID != nil else { return false }
        isComparing = false
        scene?.leaveLock()
        scene?.selectedFrameName = nil
        return true
    }

    func setUprightFlip(_ isActive: Bool, model: AppModel) {
        commitFocusedFields()
        guard let error = model.applyResultUprightFlip(isActive) else { return }
        alert = ResultAlert(title: "Couldn’t update view", message: error.localizedDescription)
    }

    func fit() { scene?.viewport.fit() }
    func resetCamera() { scene?.viewport.resetCamera() }

    func handle(_ key: ViewerStageKey, phase: ViewerKeyPhase) -> Bool {
        if case .up = phase {
            guard key == .holdPhoto, isHoldingPhoto else { return false }
            isHoldingPhoto = false
            return true
        }
        let isRepeat = phase == .down(isRepeat: true)
        switch key {
        case .renderMode(let mode):
            setRenderMode(mode)
            return true
        case .toggleCameras:
            return isRepeat || toggleCameras()
        case .toggleFrames:
            if !isRepeat { toggleFrames() }
            return true
        case .toggleFocus:
            return isRepeat || toggleFocus()
        case .toggleCropEditing:
            return isRepeat || toggleCropEditing()
        case .commit:
            if isEditingCrop {
                if !isRepeat { finishCropEditing(keeping: true) }
                return true
            }
            if isEditingRotation {
                if !isRepeat { finishRotationEditing(keeping: true) }
                return true
            }
            return false
        case .previousCamera:
            return stepCamera(by: -1) || isLocked
        case .nextCamera:
            return stepCamera(by: 1) || isLocked
        case .toggleCompare:
            return isRepeat || toggleCompare()
        case .holdPhoto:
            guard isComparing, isLocked else { return false }
            if !isRepeat { isHoldingPhoto = true }
            return true
        case .cancel:
            return isRepeat || cancel()
        }
    }

    func moveWipe(by step: CGFloat) {
        setWipe(wipeFraction + step)
    }

    func setWipe(_ fraction: CGFloat) {
        wipeFraction = min(1, max(0, fraction))
    }

    private func lockedFrameChanged(_ frame: StageFrame?) {
        travelTask?.cancel()
        if let frame {
            let changed = frame.name != lockFrame?.name
            let startingComparison = lockFrame?.comparisonImageURL == nil
            lockFrame = frame
            if frame.comparisonImageURL == nil {
                isComparing = false
            } else if startingComparison, scene?.isEditingCrop != true, scene?.isEditingRotation != true {
                isComparing = true
            }
            if changed { announce(frame) }
            return
        }
        if let scene, let name = scene.selectedFrameName, scene.frame(named: name)?.cameraID == nil {
            endLock()
            return
        }
        travelTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            if scene?.viewport.renderer?.cameraAnimation?.lockTargetID != nil {
                try? await Task.sleep(for: Theme.Result.lockTravelGrace)
                guard !Task.isCancelled else { return }
            }
            endLock()
        }
    }

    private func endLock() {
        lockFrame = nil
        isComparing = false
        isHoldingPhoto = false
    }

    private func announce(_ frame: StageFrame) {
        let frames = scene?.frames ?? []
        guard let position = frames.firstIndex(where: { $0.name == frame.name }) else { return }
        AccessibilityNotification.Announcement(
            ResultLockPresentation.announcement(
                name: scene?.displayName(of: frame) ?? frame.name,
                position: position + 1,
                count: frames.count,
                residual: frame.meanReprojectionError
            )
        ).post()
    }
}

struct ResultAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum ResultLockPresentation {
    nonisolated static func announcement(name: String, position: Int, count: Int, residual: Float?) -> String {
        let stem = (name as NSString).deletingPathExtension
        var text = "\(stem), \(position) of \(count)"
        if let residual, residual.isFinite {
            text += ", error \(StageFrame.formattedResidual(residual)) pixels"
        }
        return text
    }
}
