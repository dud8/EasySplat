import EasySplatCore
import Foundation

@MainActor
extension AppModel {
    typealias PartialCoverage = (registered: Int, total: Int, separateGroupViewCount: Int)

    var resultArtifactSnapshot: ProjectArtifactSnapshot? { displayedResultSnapshot }

    var resultPartialCoverage: PartialCoverage? {
        if let reconstruction = displayedResultPresentation?.reconstruction {
            let componentCounts = reconstruction.secondLargestModelRegisteredViewCount > 0
                ? [reconstruction.registeredViewCount, reconstruction.secondLargestModelRegisteredViewCount]
                : nil
            return ViewerView.partialCoverageSummary(
                registeredViewCount: reconstruction.registeredViewCount,
                totalViewCount: reconstruction.totalViewCount,
                builtFromPartialAcceptance: reconstruction.usedPartialCoverageAcceptance,
                componentViewCounts: componentCounts
            )
        }
        guard let geometry = resultArtifactSnapshot?.geometryArtifact else { return nil }
        return ViewerView.partialCoverageSummary(
            registeredViewCount: geometry.registeredViewCount,
            totalViewCount: geometry.totalViewCount,
            builtFromPartialAcceptance: geometry.usedPartialCoverageAcceptance,
            componentViewCounts: geometry.pairGraph.measurement?.componentViewCounts
        )
    }

    var resultOrientationStatus: CanonicalOrientationStatus? {
        displayedResultPresentation?.orientation.status
            ?? resultArtifactSnapshot?.geometryArtifact?.canonicalOrientation.status
    }

    var resultAllowsUprightFlip: Bool {
        displayedResultPresentation?.orientation.allowsViewOnlyUprightFlip
            ?? resultArtifactSnapshot?.geometryArtifact?.allowsViewOnlyUprightFlip
            ?? false
    }

    var resultHasStoredOpeningCamera: Bool {
        guard case .current(.receiptBound(let current)) = resolvedPublishedResult else { return false }
        return current.openingCamera != nil
    }

    var resultSceneBounds: SplatSceneBounds? {
        displayedOutputSceneBounds ?? resultArtifactSnapshot?.trainingArtifact?.sceneBounds
    }

    var canRetrainResult: Bool {
        currentProjectURL != nil && !hasActiveWork
    }

    var resultRetrainProfile: DetailProfile {
        displayedResultPresentation?.requestedRunOptions.detailProfile
            ?? resultArtifactSnapshot?.metadata.requestedRunOptions.detailProfile
            ?? .balanced
    }

    func retrainOptions(
        _ profile: DetailProfile, from original: RequestedRunOptions, input: InputSpec, photoCount: Int
    ) -> (options: RequestedRunOptions, subsetLimit: Int?) {
        var options = original
        options.detailProfile = profile
        options.resourcePolicy = defaultResourcePolicy
        guard !input.isDataset, photoCount > 0, options.photoSelection == .useAllValidPhotos else { return (options, nil) }
        let plan = RunPlanResolver.resolve(
            requestedOptions: options, input: input, hardware: hardwareProfile,
            developmentOverrides: AppConfig.currentDevelopmentOverrides
        )
        guard let limit = RunPlanResolver.maximumValidPhotoCount(for: plan, input: input), photoCount > limit else { return (options, nil) }
        options.photoSelection = .automatic
        return (options, limit)
    }

    func applyResultUprightFlip(_ isActive: Bool) -> Error? {
        guard let projectURL = currentProjectURL else { return nil }
        do {
            let metadata = try updateViewerUprightFlip(at: projectURL, isActive: isActive)
            refreshViewerPreferences(from: metadata)
            return nil
        } catch {
            return error
        }
    }
}
