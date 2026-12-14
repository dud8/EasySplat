import EasySplatCore
import Foundation

#if DEBUG
extension AppModel {
    func test_loadPipelineLogTail(projectURL: URL, maxLines: Int = 200, maxBytes: Int = 64 * 1024) -> [String] {
        loadPipelineLogTail(projectURL: projectURL, maxLines: maxLines, maxBytes: maxBytes)
    }

    func test_applyToolchainProgress(fraction: Double, message: String) {
        handleToolchainProgress(fraction: fraction, message: message)
    }

    func test_preparedShareItem() -> PreparedShareItem? {
        preparedShareItem
    }

    func test_inFlightShareSessionCount() -> Int {
        inFlightShareSessions.count
    }

    func test_activateShareSession() {
        let placeholder = PreparedShareItem(
            source: CurrentSplatPublicationSource(
                projectURL: URL(fileURLWithPath: "/dev/null"),
                outputURL: URL(fileURLWithPath: "/dev/null"),
                expectedIdentity: ExpectedPlyArtifactIdentity(byteCount: 0, vertexCount: 0, sha256: ""),
                publicationID: nil,
                publicationGeneration: nil,
                defaultFilename: "test.ply"
            ),
            shareURL: URL(fileURLWithPath: "/dev/null"),
            shareDirectory: ShareSnapshotDirectory(url: URL(fileURLWithPath: "/dev/null"))
        )
        shareState = .presenting(session: ShareSession(model: self), item: placeholder)
    }
}
#endif
