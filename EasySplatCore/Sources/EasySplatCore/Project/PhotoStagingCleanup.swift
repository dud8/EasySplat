import Foundation

enum PhotoStagingCleanup {
    private static let containerLeaf = ".easysplat-photo-input-staging"
    private static let staleInterval: TimeInterval = 24 * 60 * 60
    private static let maximumRemovals = 4

    static func cleanupStaleRuns(
        in container: URL,
        now: Date = Date()
    ) throws {
        guard container.isFileURL, container.lastPathComponent == containerLeaf else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let fm = FileManager.default
        let vals = try container.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard vals.isDirectory == true, vals.isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }

        let cutoff = now.addingTimeInterval(-staleInterval)
        let children = try fm.contentsOfDirectory(
            at: container,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: []
        )
        var removed = 0
        for child in children where removed < maximumRemovals {
            let leaf = child.lastPathComponent
            guard UUID(uuidString: leaf) != nil, leaf == leaf.lowercased() else { continue }
            guard let childVals = try? child.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey,
            ]),
                  childVals.isDirectory == true,
                  childVals.isSymbolicLink != true,
                  let modifiedAt = childVals.contentModificationDate,
                  modifiedAt < cutoff else {
                continue
            }
            if (try? fm.removeItem(at: child)) != nil {
                removed += 1
            }
        }
    }
}
