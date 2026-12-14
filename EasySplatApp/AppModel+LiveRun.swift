import EasySplatCore
import Foundation

extension AppModel {
    func receiveLiveRunEvent(_ event: PipelineEvent) {
        liveRun.receive(event, projectURL: runWorkspaceProjectURL)
    }

    func stageSplatSource(forProjectAt projectURL: URL) -> StageSplatSource? {
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL),
              let url = displayedOutputURL else { return nil }
        let direction = displayedResultPresentation?.orientation.openingDirection
            ?? resultArtifactSnapshot?.geometryArtifact?.canonicalOrientation.canonicalOpeningViewDirection
        return StageSplatSource(
            url: url,
            configuration: SplatViewerSceneConfiguration(
                bounds: StageSplatSource.viewerBounds(resultSceneBounds),
                openingDirection: direction.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) },
                openingCamera: resolvedPublishedResult?.captureOpeningCamera,
                isViewOnlyFlipActive: resultAllowsUprightFlip && currentViewerPreferences.isUprightFlipActive
            ),
            reloadToken: displayedPublicationID?.hashValue ?? 0,
            isPrevious: isShowingPreviousResult,
            retainedCapture: resolvedPublishedResult?.retainedCapture
        )
    }

    var stageLivePreview: StageLivePreview? {
        guard isTrainingPreviewAvailable,
              let url = trainingPreviewURL,
              let bounds = StageSplatSource.viewerBounds(trainingPreviewSceneBounds) else { return nil }
        return StageLivePreview(url: url, publication: trainingPreviewPublication, bounds: bounds)
    }

    var stagePreviewNotice: StagePreviewNotice? {
        StagePreviewNotice.resolve(
            isTraining: isRunActive && isTrainingStageActive && lastError == nil,
            isShownByUser: isTrainingPreviewShown,
            isMemoryRefused: isTrainingPreviewMemoryRefused,
            isConstrainedMachine: ProcessInfo.processInfo.physicalMemory <= StageTuning.previewMemoryBoundaryBytes
        )
    }
}
