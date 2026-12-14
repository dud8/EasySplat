import EasySplatCore
import Foundation

extension AppModel {
    func refreshViewerPreferences(from metadata: ProjectMetadata) {
        guard let original = displayedPublishedResult,
              original.receipt.projectID == metadata.id else {
            currentViewerPreferences = metadata.viewerPreferences
            return
        }
        currentViewerPreferences = metadata.viewerPreferences.resolvingLegacyOpeningView(
            publicationID: original.receipt.publicationID,
            outputSHA256: original.outputEvidence.sha256
        )
    }

    @discardableResult
    func updateViewerPreferences(at projectURL: URL, applying edit: StageViewerEdit) throws -> ProjectMetadata {
        try updateProjectMetadata(at: projectURL) { metadata in
            switch edit {
            case .focus(let focus):
                metadata.viewerPreferences.focus = focus
            case .leveling(let leveling):
                metadata.viewerPreferences.leveling = leveling.flatMap { $0.isLevel ? nil : $0 }
            case .automaticLeveling(let leveling):
                metadata.viewerPreferences.automaticLeveling = leveling.flatMap { $0.isLevel ? nil : $0 }
                metadata.viewerPreferences.leveling = metadata.viewerPreferences.automaticLeveling
            case .openingView(let view):
                metadata.viewerPreferences.openingView = view
            }
        }
    }

    func applyViewerEdit(_ edit: StageViewerEdit, forProjectAt projectURL: URL) {
        saveViewerChange(at: projectURL) { try updateViewerPreferences(at: projectURL, applying: edit) }
    }

    func saveViewerChange(at projectURL: URL, _ save: () throws -> ProjectMetadata) {
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL) else { return }
        do {
            refreshViewerPreferences(from: try save())
        } catch {
            actionFailure = ActionFailurePresentation(
                title: "Couldn’t save changes",
                message: "The edit is visible only in this window. Check free space and folder permissions."
            )
        }
    }
}
