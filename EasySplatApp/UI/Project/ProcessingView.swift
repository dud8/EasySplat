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
        // subscribed once per view and per scene, not rebuilt with every body
        .task {
            let refinements = model.liveRun.$state.map(\.isRefiningAlignment).removeDuplicates().dropFirst()
            for await refining in refinements.values {
                guard refining, !isDatasetInput else { continue }
                AccessibilityNotification.Announcement(RunStatus.placingAgainText).post()
            }
        }
        .task(id: scene.map { ObjectIdentifier($0) }) {
            guard let scene else {
                splatPresence = StageSplatPresence.none
                return
            }
            for await presence in scene.$splatPresence.removeDuplicates().values {
                splatPresence = presence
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
            isPresented: Binding(
                get: { model.stopConfirmationToken != nil },
                set: { if !$0 { model.stopConfirmationToken = nil } }
            ),
            titleVisibility: .visible,
            presenting: model.stopConfirmationToken
        ) { token in
            Button(Self.stopButtonTitle) {
                guard model.isCurrentTaskToken(token) else { return }
                model.cancelCurrentProject(deleteProject: false)
            }
            .keyboardShortcut(.defaultAction)
            if model.currentProjectURL != nil {
                Button(Self.trashButtonTitle, role: .destructive) {
                    guard model.isCurrentTaskToken(token) else { return }
                    model.cancelCurrentProject(deleteProject: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            if let stopDialogMessage {
                Text(stopDialogMessage)
            }
        }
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
        case .useAutomaticPhotoSelection: return "Use Best Subset"
        case .useMoreTrainingMemory: return "Use More Memory"
        case .restartIncompatibleTraining: return "Restart Training"
        case .retryRetrain, nil: return "Try Again"
        }
    }

    nonisolated static func failureMessage(_ message: String?) -> String {
        message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
