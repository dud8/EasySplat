import Foundation

@MainActor
final class StageSceneSlot {
    private(set) var scene: StageScene?
    private(set) var projectURL: URL?

    func scene(for projectURL: URL) -> StageScene {
        if let scene, ProjectSummary.hasSameLocation(self.projectURL, projectURL) {
            return scene
        }
        let next = StageScene()
        scene = next
        self.projectURL = projectURL
        return next
    }

    func release() {
        scene = nil
        projectURL = nil
    }
}
