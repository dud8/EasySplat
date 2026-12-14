import EasySplatCore
import Foundation

extension AppModel {
    func runStatus(now: Date = Date()) -> RunStatus {
        let input = RunStatus.Input(
            stage: stage,
            substep: runSubstep,
            progress: progress,
            material: RunStatus.Material(
                input: backgroundRun?.presentation.currentInput ?? currentInput,
                pendingVideoCount: pendingVideoURLs.count,
                pendingPhotoCount: pendingPhotoURLs.count,
                hasPendingDataset: pendingDataset != nil
            ),
            hasProject: runWorkspaceProjectURL != nil,
            isRefiningAlignment: liveRun.state.isRefiningAlignment,
            timeLeft: trainingTimeLeftText(now: now),
            silence: lastPipelineEventAt.map { now.timeIntervalSince($0) },
            stepAge: (runSubstepStartedAt ?? stageStartedAt).map { now.timeIntervalSince($0) },
            isPreviewWithheldForMemory: stagePreviewNotice == .previewWithheldForMemory,
            stoppingText: isStopping ? ProcessingView.stoppingText(
                projectExists: runWorkspaceProjectURL != nil,
                deletesProject: stopAction == .deleteProject,
                isTraining: isTrainingStageActive
            ) : nil
        )
        return RunStatus.make(input)
    }
}

struct RunStatus: Equatable {
    var text: String
    var aside: String?
    var trailing: String?
    var fraction: Double?
    var isStalled = false

    enum Material: Equatable {
        case photos
        case videos(count: Int)
        case dataset

        var noun: String {
            if case .videos = self { return "frames" }
            return "photos"
        }

        init(input: InputSpec?, pendingVideoCount: Int, pendingPhotoCount: Int, hasPendingDataset: Bool) {
            if let input {
                if input.isDataset {
                    self = .dataset
                } else if input.hasPhotos {
                    self = .photos
                } else {
                    self = .videos(count: input.videoFiles.count)
                }
            } else if hasPendingDataset {
                self = .dataset
            } else if pendingPhotoCount == 0, pendingVideoCount > 0 {
                self = .videos(count: pendingVideoCount)
            } else {
                self = .photos
            }
        }
    }

    struct Input: Equatable {
        var stage: PipelineStage?
        var substep: RunSubstep?
        var progress: Double?
        var material: Material = .photos
        var hasProject = true
        var isRefiningAlignment = false
        var timeLeft: String?
        var silence: TimeInterval?
        var stepAge: TimeInterval?
        var isPreviewWithheldForMemory = false
        var stoppingText: String?
    }

    static let stallAfter: TimeInterval = 180
    static let quietStallAfter: TimeInterval = 20 * 60
    static let nearlyPlacedFraction = 0.9

    static let previewWithheldAside = "Preview off to save memory"
    static let placingAgainText = "Placing photos again"

    static func make(_ input: Input) -> RunStatus {
        if let stoppingText = input.stoppingText {
            return RunStatus(text: stoppingText)
        }
        let step = sentence(input)
        var status = RunStatus(text: step.text, aside: step.count, fraction: step.fraction)
        if step.isTraining, input.isPreviewWithheldForMemory {
            status.aside = previewWithheldAside
        }
        let limit = step.isQuiet ? quietStallAfter : stallAfter
        if let silence = input.silence, silence >= limit {
            status.isStalled = true
            status.trailing = "Nothing new for \(minutes(silence))"
        } else if let timeLeft = input.timeLeft, step.isTraining {
            status.trailing = timeLeft
        }
        return status
    }

    private struct Step {
        var text: String
        var count: String?
        var fraction: Double?
        var isQuiet = false
        var isTraining = false
    }

    private static func sentence(_ input: Input) -> Step {
        let noun = input.material.noun
        let progress = input.progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        guard let stage = input.stage else {
            return input.hasProject
                ? Step(text: "Preparing", isQuiet: true)
                : Step(text: "Preparing", fraction: progress)
        }
        if let substep = input.substep {
            return sentence(for: substep, noun: noun, isRefiningAlignment: input.isRefiningAlignment)
        }
        switch stage {
        case .importInput:
            switch input.material {
            case .dataset: return Step(text: "Copying the dataset", fraction: progress)
            case .videos(let count): return Step(text: count > 1 ? "Copying videos" : "Copying video", fraction: progress)
            case .photos: return Step(text: "Copying photos", fraction: progress)
            }
        case .extractFrames:
            return Step(text: "Taking frames", fraction: progress)
        case .selectFrames:
            if input.material == .dataset { return Step(text: "Copying photos", fraction: progress) }
            return Step(text: "Choosing \(noun)", fraction: progress)
        case .sfmFeatures:
            return Step(text: "Looking at \(noun)", fraction: progress)
        case .sfmMatching:
            return Step(text: "Matching \(noun)", fraction: progress)
        case .sfmMapping:
            if input.material == .dataset { return Step(text: "Reading camera poses", fraction: progress) }
            return Step(text: input.isRefiningAlignment ? "Placing \(noun) again" : "Placing \(noun)", fraction: progress)
        case .trainSplat:
            guard let progress else { return Step(text: "Getting ready to train", isQuiet: true) }
            if progress >= 1 { return Step(text: "Finishing training", isQuiet: true) }
            return Step(text: "Training", fraction: progress, isTraining: true)
        case .exportSplat:
            return Step(text: "Saving the splat", isQuiet: true)
        case .done:
            return Step(text: "Finishing", isQuiet: true)
        }
    }

    private static func sentence(for substep: RunSubstep, noun: String, isRefiningAlignment: Bool) -> Step {
        let count = substep.count
        let fraction = count.flatMap { $0.done > 0 ? $0.fraction : nil }
        func tally(unit: String = "") -> String? {
            guard let count, count.done > 0 else { return nil }
            return "\(count.done.formatted()) of \(count.total.formatted())\(unit)"
        }
        switch substep.kind {
        case .findingFeatures:
            return Step(text: "Looking at \(noun)", count: tally(), fraction: fraction)
        case .pairingPhotos:
            return Step(text: "Finding \(noun) that overlap")
        case .matchingPhotos:
            return Step(text: "Matching \(noun)", count: tally(unit: " pairs"), fraction: fraction)
        case .placingCameras:
            if let count, count.total > 0, count.done >= count.total {
                return Step(text: "Adjusting placement", isQuiet: true)
            }
            let isNearlyDone = (fraction ?? 0) >= nearlyPlacedFraction
            return Step(
                text: isRefiningAlignment ? "Placing \(noun) again" : "Placing \(noun)",
                count: tally(),
                fraction: fraction,
                isQuiet: isNearlyDone
            )
        case .adjustingCameras:
            return Step(text: "Adjusting placement", isQuiet: true)
        case .checkingCameraSolve:
            return Step(text: "Checking placement", isQuiet: true)
        case .checkingPhotos:
            return Step(text: "Getting \(noun) ready to train", count: tally(), fraction: fraction, isQuiet: substep.isKnownQuiet)
        case .preparingImages:
            return Step(text: "Correcting lens distortion", count: tally(), fraction: fraction, isQuiet: substep.isKnownQuiet)
        case .startingTraining:
            return Step(text: "Starting training", isQuiet: true)
        case .checkingSplat:
            return Step(text: "Checking the splat", isQuiet: true)
        case .savingSplat:
            return Step(text: "Saving the splat", isQuiet: true)
        case .verifyingSplat:
            return Step(text: "Checking the saved splat", isQuiet: true)
        }
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        spoken(minutes: max(1, Int(seconds / 60)))
    }

    nonisolated static func spoken(minutes total: Int) -> String {
        func unit(_ count: Int, _ word: String) -> String {
            "\(count) \(word)\(count == 1 ? "" : "s")"
        }
        guard total >= 60 else { return unit(total, "minute") }
        let rest = total % 60
        let hours = unit(total / 60, "hour")
        return rest == 0 ? hours : "\(hours) \(unit(rest, "minute"))"
    }

    nonisolated static func percent(_ fraction: Double) -> Int {
        guard fraction.isFinite else { return 0 }
        if fraction >= 1 { return 100 }
        return min(99, Int((max(0, fraction) * 100).rounded()))
    }

    var accessibilityValue: String {
        let percent = fraction.map { "\(Self.percent($0)) percent" }
        return [aside, percent, trailing].compactMap { $0 }.joined(separator: ", ")
    }
}
