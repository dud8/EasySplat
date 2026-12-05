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
