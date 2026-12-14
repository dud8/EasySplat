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

    enum ComparisonState: Equatable {
        case off
        case wiping
        case holdingPhoto
        case failed(URL)
    }

    enum LockState {
        case unlocked
        case leaving(Task<Void, Never>)
        case locked(frame: StageFrame, comparison: ComparisonState)
    }

    private struct AutoLevelNote {
        var text: String
        var task: Task<Void, Never>
    }

    private(set) var lockState: LockState = .unlocked
    @Published var isRetrainSheetPresented = false
    private var autoLevelNoteState: AutoLevelNote?
    @Published var alert: ResultAlert?
    // the scene's own publishes go to the views that read it; the toolbar and the
    // info bar see only this, which changes when one of its values does
    @Published private(set) var toolbar = ResultToolbarSnapshot()

    var lockFrame: StageFrame? {
        if case .locked(let frame, _) = lockState { return frame }
        return nil
    }
    var isComparing: Bool {
        if case .locked(_, let comparison) = lockState {
            return comparison == .wiping || comparison == .holdingPhoto
        }
        return false
    }
    var isHoldingPhoto: Bool {
        if case .locked(_, .holdingPhoto) = lockState { return true }
        return false
    }
    var autoLevelNote: String? { autoLevelNoteState?.text }

    private func setLockState(_ next: LockState, cancelLeaving: Bool = true) {
        if cancelLeaving, case .leaving(let task) = lockState { task.cancel() }
        let oldFrame = lockFrame
        let oldComparing = isComparing
        let oldHolding = isHoldingPhoto
        let nextFrame: StageFrame? = if case .locked(let frame, _) = next { frame } else { nil }
        let nextComparing: Bool = if case .locked(_, let comp) = next {
            comp == .wiping || comp == .holdingPhoto
        } else {
            false
        }
        let nextHolding: Bool = if case .locked(_, .holdingPhoto) = next { true } else { false }
        if oldFrame != nextFrame || oldComparing != nextComparing || oldHolding != nextHolding {
            objectWillChange.send()
        }
        lockState = next
        if oldComparing != nextComparing {
            scene?.isCleanupSuspended = nextComparing
        }
    }

    private func setAutoLevelNote(_ next: AutoLevelNote?) {
        autoLevelNoteState?.task.cancel()
        if autoLevelNoteState?.text != next?.text {
            objectWillChange.send()
        }
        autoLevelNoteState = next
    }

    let wipe = ResultWipeState()
    let weakViewport: WeakViewport

    private struct FocusedFieldHandlers {
        var commit: () -> Void
        var cancel: () -> Void
    }

    private var lockObservation: AnyCancellable?
    private var sceneObservation: AnyCancellable?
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

    func restoreViewerFocus() {
        // SwiftUI can leave the window itself as first responder after a field
        // closes. Let Tab or a click put focus on another control first.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, Self.active === self, let view = scene?.viewport.view,
                  let window = view.window, window.attachedSheet == nil,
                  window.firstResponder === window else { return }
            window.makeFirstResponder(view)
        }
    }

    private init(scene: StageScene) {
        self.scene = scene
        weakViewport = WeakViewport(scene.viewport)
        lockObservation = scene.$lockedFrame
            .removeDuplicates()
            .sink { [weak self] frame in self?.lockedFrameChanged(frame) }
        // willChange fires before the value is set, so read it on the next turn.
        // the main queue also runs during slider and live-resize tracking
        sceneObservation = scene.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshSnapshots() }
        refreshSnapshots()
    }

    private func refreshSnapshots() {
        let next = toolbarSnapshot()
        if toolbar != next { toolbar = next }
    }

    private func toolbarSnapshot() -> ResultToolbarSnapshot {
        guard let scene else { return ResultToolbarSnapshot() }
        return ResultToolbarSnapshot(
            isFocusOn: scene.isFocusOn,
            isFocusAvailable: scene.isFocusAvailable,
            isEditingCrop: scene.isEditingCrop,
            isEditingRotation: scene.isEditingRotation,
            renderMode: scene.renderMode,
            showsCameras: scene.showsCameras,
            showsPoints: scene.showsPoints,
            canShowCameras: scene.canShowCameras,
            canTintCamerasByError: canTintCamerasByError,
            showsCamerasByError: showsCamerasByError,
            showsFilmstrip: scene.showsFilmstrip,
            canToggleFrames: canToggleFrames,
            stillsAreVideoFrames: scene.stillsAreVideoFrames,
            canExportSplat: scene.canExportSplat,
            canPublishView: scene.canPublishView
        )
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
        if case .locked(let frame, .holdingPhoto) = lockState {
            setLockState(.locked(frame: frame, comparison: .wiping))
        }
        PhotoDecoder.purge()
    }

    var isLocked: Bool { lockFrame != nil }
    var canCompare: Bool {
        guard scene?.canSelectFrame == true,
              case .locked(let frame, let comparison) = lockState,
              let url = frame.comparisonImageURL else { return false }
        if case .failed(let failedURL) = comparison, failedURL == url { return false }
        return true
    }

    func comparisonFailed(at url: URL) {
        guard case .locked(let frame, _) = lockState, frame.comparisonImageURL == url else { return }
        setLockState(.locked(frame: frame, comparison: .failed(url)))
    }

    var cameraFrames: [StageFrame] {
        scene?.frames.filter { $0.cameraID != nil } ?? []
    }

    func setRenderMode(_ mode: SplatRenderMode) {
        scene?.dismissUnplacedPhoto()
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

    var canToggleFrames: Bool { scene?.frames.isEmpty == false }

    func toggleFrames() {
        guard canToggleFrames else { return }
        scene?.showsFilmstrip.toggle()
    }

    @discardableResult
    func toggleFocus() -> Bool {
        guard let scene, scene.isFocusAvailable, !scene.isEditingCrop else { return false }
        scene.dismissUnplacedPhoto()
        turnOffComparison()
        scene.toggleFocus()
        AccessibilityNotification.Announcement(
            scene.isFocusOn ? "Showing only the subject" : "Showing the whole scene"
        ).post()
        return true
    }

    var isEditingCrop: Bool { scene?.isEditingCrop ?? false }
    var isEditingRotation: Bool { scene?.isEditingRotation ?? false }

    private func turnOffComparison() {
        guard case .locked(let frame, let comparison) = lockState,
              comparison == .wiping || comparison == .holdingPhoto else { return }
        setLockState(.locked(frame: frame, comparison: .off))
    }

    private func beginEditing(_ announcement: String, _ begin: (StageScene) -> Bool) -> Bool {
        guard let scene, scene.canEditCleanup else { return false }
        commitFocusedFields()
        guard begin(scene) else { return false }
        restoreViewerFocus()
        turnOffComparison()
        if scene.lockedFrame == nil { endLock() }
        AccessibilityNotification.Announcement(announcement).post()
        return true
    }

    @discardableResult
    func toggleCropEditing() -> Bool {
        if isEditingCrop {
            finishCropEditing(keeping: true)
            return true
        }
        return beginEditing("Editing crop") { $0.beginCropEditing() }
    }

    func finishCropEditing(keeping: Bool, thenRotate: Bool = false) {
        guard let scene, let token = scene.cropEditStart?.token else { return }
        guard keeping else {
            cancelFocusedFields()
            scene.endCropEditing(commit: false)
            AccessibilityNotification.Announcement("Crop unchanged").post()
            return
        }
        commitFocusedFields()
        // A numeric edit can reach Keep before its debounced count finishes.
        let filter = scene.countedFilter
        let finish = { [weak self, weak scene] in
            guard let self, let scene, scene.cropEditStart?.token === token,
                  scene.countedFilter == filter else { return }
            scene.endCropEditing(commit: true)
            guard !scene.isEditingCrop else {
                AccessibilityNotification.Announcement(ExportRequestError.nothingKept.localizedDescription).post()
                return
            }
            if thenRotate { self.toggleRotationEditing() }
            else { AccessibilityNotification.Announcement("Crop kept").post() }
        }
        if let count = scene.cropCountTask {
            Task { await count.value; finish() }
        } else {
            finish()
        }
    }

    func resetCrop() {
        cancelFocusedFields()
        scene?.resetCrop()
    }

    @discardableResult
    func toggleRotationEditing() -> Bool {
        if isEditingCrop {
            finishCropEditing(keeping: true, thenRotate: true)
            return true
        }
        if isEditingRotation {
            finishRotationEditing(keeping: true)
            return true
        }
        return beginEditing("Editing rotation") { $0.beginRotationEditing() }
    }

    func finishRotationEditing(keeping: Bool) {
        guard let scene, isEditingRotation else { return }
        if keeping { commitFocusedFields() } else { cancelFocusedFields() }
        scene.endRotationEditing(commit: keeping)
        AccessibilityNotification.Announcement(keeping ? "Rotation kept" : "Rotation unchanged").post()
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
        guard let note = outcome.note else {
            setAutoLevelNote(nil)
            turnOffComparison()
            if scene.lockedFrame == nil { endLock() }
            AccessibilityNotification.Announcement("Leveled").post()
            return true
        }
        AccessibilityNotification.Announcement(note).post()
        let duration = if case .alreadyLevel = outcome { Self.alreadyLevelNoteDuration } else { Self.refusalNoteDuration }
        let task = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.setAutoLevelNote(nil)
        }
        setAutoLevelNote(AutoLevelNote(text: note, task: task))
        return false
    }

    @discardableResult
    func stepCamera(by delta: Int) -> Bool {
        guard scene?.canSelectFrame == true else { return false }
        return scene?.stepCamera(by: delta) ?? false
    }

    @discardableResult
    func toggleCompare() -> Bool {
        guard canCompare, case .locked(let frame, let comparison) = lockState else { return false }
        let next: ComparisonState = (comparison == .wiping || comparison == .holdingPhoto) ? .off : .wiping
        setLockState(.locked(frame: frame, comparison: next))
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
        endLock()
        scene?.leaveLock()
        scene?.selectedFrameName = nil
        return true
    }

    func setUprightFlip(_ isActive: Bool, model: AppModel) {
        commitFocusedFields()
        scene?.unlockForEditing()
        guard let error = model.applyResultUprightFlip(isActive) else { return }
        alert = ResultAlert(title: "Couldn’t update view", message: error.localizedDescription)
    }

    func fit() {
        scene?.dismissUnplacedPhoto()
        scene?.viewport.fit()
    }

    func resetCamera() {
        scene?.dismissUnplacedPhoto()
        scene?.viewport.resetCamera()
    }

    func handle(_ key: ViewerStageKey, phase: ViewerKeyPhase) -> Bool {
        if case .up = phase {
            guard key == .holdPhoto, case .locked(let frame, .holdingPhoto) = lockState else { return false }
            setLockState(.locked(frame: frame, comparison: .wiping))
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
            guard case .locked(let frame, .wiping) = lockState else {
                return caseMatchesHoldingPhoto
            }
            if !isRepeat { setLockState(.locked(frame: frame, comparison: .holdingPhoto)) }
            return true
        case .cancel:
            return isRepeat || cancel()
        }
    }

    func moveWipe(by step: CGFloat) {
        setWipe(wipe.fraction + step)
    }

    func setWipe(_ fraction: CGFloat) {
        let next = min(1, max(0, fraction))
        guard next != wipe.fraction else { return }
        wipe.fraction = next
    }

    private var caseMatchesHoldingPhoto: Bool {
        if case .locked(_, .holdingPhoto) = lockState { return true }
        return false
    }

    private func lockedFrameChanged(_ frame: StageFrame?) {
        if let frame {
            let previousCanCompare = canCompare
            let previousName: String?
            let previousFailedURL: URL?
            let previousComparison: ComparisonState
            if case .locked(let previousFrame, let comparison) = lockState {
                previousName = previousFrame.name
                previousComparison = comparison
                previousFailedURL = if case .failed(let url) = comparison { url } else { nil }
            } else {
                previousName = nil
                previousComparison = .off
                previousFailedURL = nil
            }
            let changed = frame.name != previousName
            let keptFailed = frame.comparisonImageURL.flatMap { $0 == previousFailedURL ? $0 : nil }
            let nextCanCompare = scene?.canSelectFrame == true && frame.comparisonImageURL != nil && keptFailed == nil
            let nextComparison: ComparisonState
            if let keptFailed {
                nextComparison = .failed(keptFailed)
            } else if !nextCanCompare {
                nextComparison = .off
            } else if !previousCanCompare, scene?.isEditingCrop != true, scene?.isEditingRotation != true {
                nextComparison = .wiping
            } else if case .failed = previousComparison {
                nextComparison = .off
            } else {
                nextComparison = previousComparison
            }
            setLockState(.locked(frame: frame, comparison: nextComparison))
            if changed { announce(frame) }
            return
        }
        if let scene, let name = scene.selectedFrameName, scene.frame(named: name)?.cameraID == nil {
            endLock()
            return
        }
        let task = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            if scene?.viewport.renderer?.cameraAnimation?.lockTargetID != nil {
                try? await Task.sleep(for: Theme.Result.lockTravelGrace)
                guard !Task.isCancelled else { return }
            }
            endLock()
        }
        setLockState(.leaving(task))
    }

    private func endLock() {
        setLockState(.unlocked)
    }

    private func announce(_ frame: StageFrame) {
        guard let scene, let position = scene.position(of: frame.name) else { return }
        AccessibilityNotification.Announcement(
            ResultLockPresentation.announcement(
                name: scene.displayName(of: frame),
                position: position + 1,
                count: scene.frames.count,
                residual: frame.meanReprojectionError
            )
        ).post()
    }
}

struct ResultToolbarSnapshot: Equatable {
    var isFocusOn = false
    var isFocusAvailable = false
    var isEditingCrop = false
    var isEditingRotation = false
    var renderMode: SplatRenderMode = .splat
    var showsCameras = false
    var showsPoints = false
    var canShowCameras = false
    var canTintCamerasByError = false
    var showsCamerasByError = false
    var showsFilmstrip = false
    var canToggleFrames = false
    var stillsAreVideoFrames = false
    var canExportSplat = false
    var canPublishView = false
}

@MainActor
final class ResultWipeState: ObservableObject {
    @Published var fraction: CGFloat = 0.5
}

struct ResultAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum ResultLockPresentation {
    nonisolated static func announcement(name: String, position: Int, count: Int, residual: Float?) -> String {
        var text = StagePhotoCaption.place(name: name, position: position, count: count)
        if let residual, residual.isFinite {
            text += ", error \(StageFrame.formattedResidual(residual)) pixels"
        }
        return text
    }
}
