import EasySplatCore
import Foundation

extension AppModel {
    func refreshViewerPreferences(from metadata: ProjectMetadata) {
        let previous = currentViewerPreferences
        let next: ViewerPreferences
        if let original = displayedPublishedResult,
           original.receipt.projectID == metadata.id {
            next = metadata.viewerPreferences.resolvingLegacyOpeningView(
                publicationID: original.receipt.publicationID,
                outputSHA256: original.outputEvidence.sha256
            )
        } else {
            next = metadata.viewerPreferences
        }
        currentViewerPreferences = next
        if !isSwappingWorkspace, next != previous, let url = currentProjectURL {
            ProjectPosterCoordinator.noteViewerEdit(for: self, projectURL: url)
        }
    }

    func editViewerPreferences(
        at projectURL: URL, _ edit: @escaping @Sendable (inout ViewerPreferences) -> Void
    ) throws -> ProjectMetadata {
        let project = ProjectSummary.hasSameLocation(currentProjectURL, projectURL) ? displayedProject : nil
        let original = displayedPublishedResult
        let previous = currentViewerPreferences
        return try updateProjectMetadata(at: projectURL) { metadata in
            if let project {
                guard project.matchesOutput(at: projectURL) else { throw ProjectMetadataStore.SaveError.projectChanged }
                if let original {
                    metadata.viewerPreferences = metadata.viewerPreferences.resolvingLegacyOpeningView(
                        publicationID: original.receipt.publicationID, outputSHA256: original.outputEvidence.sha256
                    )
                }
                guard previous == metadata.viewerPreferences else { throw ProjectMetadataStore.SaveError.projectChanged }
            }
            edit(&metadata.viewerPreferences)
        }
    }

    @discardableResult
    func updateViewerPreferences(at projectURL: URL, applying edit: StageViewerEdit) throws -> ProjectMetadata {
        try editViewerPreferences(at: projectURL) { preferences in
            switch edit {
            case .focus(let focus):
                preferences.focus = focus
            case .leveling(let leveling):
                preferences.leveling = leveling.flatMap { $0.isLevel ? nil : $0 }
            case .automaticLeveling(let leveling):
                preferences.automaticLeveling = leveling.flatMap { $0.isLevel ? nil : $0 }
                preferences.leveling = preferences.automaticLeveling
            case .openingView(let view):
                preferences.openingView = view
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
        } catch ProjectMetadataStore.SaveError.projectChanged {
            actionFailure = .init(title: "Couldn’t save changes", message: "The project changed. Reopen it and try again.")
        } catch {
            actionFailure = ActionFailurePresentation(
                title: "Couldn’t save changes",
                message: "The edit is visible only in this window. Check free space and folder permissions."
            )
        }
    }
}
