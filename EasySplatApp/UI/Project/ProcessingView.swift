import AppKit
import Combine
import EasySplatCore
import Foundation
import SwiftUI

enum ProcessingPhase: Int, Equatable {
    case prepare = 1
    case reconstruct
    case train
    case finish

    var phrase: String {
        switch self {
        case .prepare: return "Preparing"
        case .reconstruct: return "Placing photos"
        case .train: return "Training"
        case .finish: return "Finishing"
        }
    }

    func phrase(isDataset: Bool) -> String {
        if isDataset, self == .reconstruct { return "Reading camera poses" }
        return phrase
    }

    static func forStage(_ stage: PipelineStage) -> ProcessingPhase {
        switch stage {
        case .importInput, .extractFrames, .selectFrames:
            return .prepare
        case .sfmFeatures, .sfmMatching, .sfmMapping:
            return .reconstruct
        case .trainSplat:
            return .train
        case .exportSplat, .done:
            return .finish
        }
    }

    var shortLabel: String { phrase }

    static func windowSubtitle(stage: PipelineStage?, isRunOnStage: Bool) -> String {
        guard isRunOnStage else { return "" }
        return (stage.map(ProcessingPhase.forStage) ?? .prepare).phrase
    }
}

struct ProcessingView: View {
    var scene: StageScene?

    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showStopConfirmation = false
    @State private var splatPresence: StageSplatPresence?

    private var phase: ProcessingPhase {
        model.stage.map(ProcessingPhase.forStage) ?? .prepare
    }

    private var isDatasetInput: Bool {
        model.currentInput?.isDataset == true
    }

    private var showsWall: Bool {
        Self.showsWall(stage: model.stage, splatPresence: splatPresence ?? scene?.splatPresence ?? .none)
    }

    var body: some View {
        ZStack {
            if showsWall {
                Theme.Stage.table
                    .ignoresSafeArea()
                    .transition(WallHandoff.groundTransition(reduceMotion: reduceMotion))
                RunCaptureWall()
                    .transition(WallHandoff.wallTransition(reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(WallHandoff.animation(reduceMotion: reduceMotion), value: showsWall)
        .onChange(of: phase) { _, newPhase in
            AccessibilityNotification.Announcement(
                newPhase.phrase(isDataset: isDatasetInput)
            ).post()
        }
        .onReceive(model.liveRun.$state.map(\.isRefiningAlignment).removeDuplicates().dropFirst()) { refining in
            guard refining, !isDatasetInput else { return }
            AccessibilityNotification.Announcement(RunStatus.placingAgainText).post()
        }
        .onReceive(splatPresencePublisher) { splatPresence = $0 }
        .onReceive(RunStopRequest.shared.$isPending) { isPending in
            guard isPending else { return }
            RunStopRequest.shared.isPending = false
            if model.isRunActive, !model.isStopping {
                showStopConfirmation = true
            }
        }
        .onChange(of: model.lastError) { _, error in
            guard error != nil else { return }
            let message = Self.failureMessage(error)
            AccessibilityNotification.Announcement(
                message.isEmpty ? Self.failureTitle : "\(Self.failureTitle). \(message)"
            ).post()
        }
        .confirmationDialog(
            Self.stopDialogTitle,
            isPresented: $showStopConfirmation,
            titleVisibility: .visible
        ) {
            Button(Self.stopButtonTitle) {
                model.cancelCurrentProject(deleteProject: false)
            }
            .keyboardShortcut(.defaultAction)
            if model.currentProjectURL != nil {
                Button(Self.trashButtonTitle, role: .destructive) {
                    model.cancelCurrentProject(deleteProject: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let stopDialogMessage {
                Text(stopDialogMessage)
            }
        }
    }

    private var splatPresencePublisher: AnyPublisher<StageSplatPresence, Never> {
        scene?.$splatPresence.removeDuplicates().eraseToAnyPublisher()
            ?? Just(.none).eraseToAnyPublisher()
    }

    nonisolated static func showsStage(stage: PipelineStage?, splatPresence: StageSplatPresence = .none) -> Bool {
        if splatPresence == .final { return true }
        guard let stage else { return false }
        return ProcessingPhase.forStage(stage).rawValue >= ProcessingPhase.reconstruct.rawValue
    }

    nonisolated static func showsWall(stage: PipelineStage?, splatPresence: StageSplatPresence = .none) -> Bool {
        if splatPresence == .final || splatPresence == .preview { return false }
        switch stage {
        case nil, .importInput, .extractFrames, .selectFrames, .sfmFeatures, .sfmMatching: return true
        case .sfmMapping, .trainSplat, .exportSplat, .done: return false
        }
    }

    nonisolated static func showsFramesPane(
        stage: PipelineStage?,
        splatPresence: StageSplatPresence,
        sceneShowsFilmstrip: Bool
    ) -> Bool {
        sceneShowsFilmstrip && !showsWall(stage: stage, splatPresence: splatPresence)
    }

    nonisolated static func stoppingText(projectExists: Bool, deletesProject: Bool, isTraining: Bool) -> String {
        guard projectExists else { return "Stopping…" }
        if deletesProject { return "Moving to Trash…" }
        if isTraining { return "Saving training…" }
        return "Stopping…"
    }

    nonisolated static func previewToggleTitle(isShown: Bool, isAvailable: Bool) -> String {
        isShown && isAvailable ? "Hide Training Preview" : "Show Training Preview"
    }

    nonisolated static func viewerBounds(_ bounds: SplatSceneBounds?) -> ViewerSceneBounds? {
        guard let bounds,
              bounds.radius.isFinite,
              bounds.radius > 0,
              bounds.center.x.isFinite,
              bounds.center.y.isFinite,
              bounds.center.z.isFinite else {
            return nil
        }
        return ViewerSceneBounds(
            center: SIMD3<Float>(
                Float(bounds.center.x),
                Float(bounds.center.y),
                Float(bounds.center.z)
            ),
            radius: Float(bounds.radius)
        )
    }

    nonisolated static let failureTitle = "Couldn’t finish this splat"

    nonisolated static func canTryAgain(projectExists: Bool, pendingInputExists: Bool) -> Bool {
        projectExists || pendingInputExists
    }

    nonisolated static func failureActionTitle(recovery: RunValidationRecovery?) -> String {
        switch recovery {
        case .useUnordered: return "Use Any Order"
        case .useFast, .useFastForMemory: return "Use \(RunOptionLabels.detailLabel(.fast))"
        case .useBalanced: return "Use \(RunOptionLabels.detailLabel(.balanced))"
        case .useAutomaticPhotoSelection: return "Use Automatic Selection"
        case .useMoreTrainingMemory: return "Use More Memory"
        case .restartIncompatibleTraining, nil: return "Try Again"
        }
    }

    nonisolated static func failureMessage(_ message: String?) -> String {
        message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    nonisolated static let trainingPreparationShare = 0.1

    nonisolated static func phaseProgress(
        stage: PipelineStage?,
        progress: Double?,
        substep: RunSubstep? = nil
    ) -> Double? {
        if let substep {
            let share = trainingPreparationShare
            switch substep.kind {
            case .findingFeatures, .pairingPhotos, .matchingPhotos, .placingCameras, .adjustingCameras:
                break
            case .checkingPhotos:
                return substep.count.map { share * 0.4 * $0.fraction }
            case .preparingImages:
                return substep.count.map { share * (0.4 + 0.6 * $0.fraction) }
            case .startingTraining:
                return share
            case .checkingCameraSolve, .checkingSplat, .savingSplat, .verifyingSplat:
                return nil
            }
        }
        guard let progress else { return nil }
        let fraction = min(max(progress, 0), 1)
        let prepareShares = Double(phaseSteps(of: .prepare).count + 1)
        guard let stage else { return fraction / prepareShares }
        let phase = ProcessingPhase.forStage(stage)
        if phase == .train {
            return trainingPreparationShare + (1 - trainingPreparationShare) * fraction
        }
        let steps = phaseSteps(of: phase)
        guard let index = steps.firstIndex(of: stage) else { return fraction }
        if phase == .prepare { return (Double(index + 1) + fraction) / prepareShares }
        guard steps.count > 1 else { return fraction }
        return (Double(index) + fraction) / Double(steps.count)
    }

    nonisolated static func phaseSteps(of phase: ProcessingPhase) -> [PipelineStage] {
        switch phase {
        case .prepare: [.importInput, .extractFrames, .selectFrames]
        case .reconstruct: [.sfmFeatures, .sfmMatching, .sfmMapping]
        case .train: [.trainSplat]
        case .finish: [.exportSplat, .done]
        }
    }

    nonisolated static func isPinnedToBottom(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        tolerance: CGFloat
    ) -> Bool {
        let maxOffset = max(0, contentHeight - containerHeight)
        return contentOffsetY >= maxOffset - tolerance
    }

    private var stopDialogMessage: String? {
        Self.stopDialogMessage(projectExists: model.currentProjectURL != nil)
    }

    nonisolated static let stopButtonTitle = "Stop"
    nonisolated static let trashButtonTitle = "Move to Trash"

    nonisolated static let stopDialogTitle = "Stop this splat?"

    nonisolated static func stopDialogMessage(projectExists: Bool) -> String? {
        projectExists ? "You can resume it later." : nil
    }
}
