import Darwin
import Foundation

public struct ProjectPaths: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    static func hasPrivateFilePermissions(_ mode: mode_t, at url: URL) -> Bool {
        let permissions = mode & 0o7777
        if permissions == 0o600 { return true }
        // macOS reports owner-only files as 0700 on volumes without POSIX access permissions (e.g. exFAT, FAT32).
        guard permissions == 0o700,
              let volume = try? url.resourceValues(forKeys: [.volumeSupportsAccessPermissionsKey])
        else { return false }
        return volume.volumeSupportsAccessPermissions == false
    }

    // Finder can write .DS_Store and AppleDouble sidecars on removable drives.
    // Keep unknown files, links and orphaned sidecars visible to the validators.
    static func artifactEntries(in directory: URL, keys: [URLResourceKey]? = nil) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys).filter { entry in
            let name = entry.lastPathComponent
            if name != ".DS_Store" {
                guard name.hasPrefix("._") else { return true }
                let original = String(name.dropFirst(2))
                var sibling = stat()
                guard !original.isEmpty, !original.hasPrefix(".") || original == ".DS_Store",
                      lstat(directory.appendingPathComponent(original).path, &sibling) == 0,
                      (sibling.st_mode & S_IFMT) == S_IFREG || (sibling.st_mode & S_IFMT) == S_IFDIR else { return true }
            }
            var info = stat()
            return lstat(entry.path, &info) != 0 || (info.st_mode & S_IFMT) != S_IFREG || info.st_nlink != 1
        }
    }

    package static func availableCapacity(at url: URL) throws -> Int64 {
        var location = url
        location.removeAllCachedResourceValues()
        let values = try location.resourceValues(forKeys: [
            .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        guard let ordinary = values.volumeAvailableCapacity.map(Int64.init),
              let important = values.volumeAvailableCapacityForImportantUsage,
              ordinary >= 0, important >= 0 else { throw CocoaError(.fileReadUnknown) }
        // Purgeable caches may not be evicted before the next write.
        return min(ordinary, important)
    }

    public var metadataURL: URL { root.appendingPathComponent("project.json") }
    public var lastOpenedSidecarURL: URL { root.appendingPathComponent("last_opened.json") }
    public var originalsURL: URL { root.appendingPathComponent("Originals", isDirectory: true) }
    public var importedPhotosURL: URL { originalsURL.appendingPathComponent("Photos", isDirectory: true) }
    public var framesRawURL: URL { root.appendingPathComponent("Frames/raw", isDirectory: true) }
    public func videoFrameAnalysisURL(index: Int) -> URL {
        root.appendingPathComponent(
            String(format: "Frames/video-analysis-%04d.json", index)
        )
    }
    func videoFrameAnalysisURL(index: Int, artifactSHA256: String) -> URL {
        root.appendingPathComponent(
            String(
                format: "Frames/video-analysis-%04d-%@.json",
                index,
                artifactSHA256
            )
        )
    }
    public var framesRawManifestURL: URL { root.appendingPathComponent("Frames/raw_manifest.json") }
    public var photoSelectionArtifactURL: URL {
        root.appendingPathComponent("Frames/photo_selection.json")
    }
    public var framesSelectedURL: URL { root.appendingPathComponent("Frames/selected", isDirectory: true) }
    public var framesSelectedManifestURL: URL { root.appendingPathComponent("Frames/selected_manifest.json") }
    public var importURL: URL { root.appendingPathComponent("Import", isDirectory: true) }
    public var importSourceURL: URL { importURL.appendingPathComponent("source", isDirectory: true) }
    public var importSeedURL: URL { importURL.appendingPathComponent("seed", isDirectory: true) }
    public var colmapDatabaseURL: URL { root.appendingPathComponent("SfM/colmap/database.db") }
    static let sfmFisherPath = "SfM/colmap/points3D_fisher.bin"
    var sfmFisherURL: URL { root.appendingPathComponent(Self.sfmFisherPath) }
    public var colmapFeatureEvidenceURL: URL {
        root.appendingPathComponent("SfM/colmap/feature_evidence.json")
    }
    public var colmapSeedURL: URL { root.appendingPathComponent("SfM/colmap/seed", isDirectory: true) }
    public var colmapSeedModelURL: URL { colmapSeedURL.appendingPathComponent("0", isDirectory: true) }
    public var colmapRefinementSeedModelURL: URL {
        colmapSeedURL.appendingPathComponent("refinement/0", isDirectory: true)
    }
    public var colmapSparseURL: URL { root.appendingPathComponent("SfM/colmap/sparse", isDirectory: true) }
    public var colmapSparseModelURL: URL {
        colmapSparseURL.appendingPathComponent("0", isDirectory: true)
    }
    public var pairGraphEvidenceURL: URL { root.appendingPathComponent("SfM/pair_graph_evidence.json") }
    public var pairGraphRecoveryURL: URL { root.appendingPathComponent("SfM/pair_graph_recovery.json") }
    public var workerExecutionURL: URL { root.appendingPathComponent("SfM/worker_execution.json") }
    public var geometryManifestURL: URL { root.appendingPathComponent("SfM/geometry_manifest.json") }
    static let viewEvidenceRelativePath = "SfM/view_evidence.json"
    public var viewEvidenceURL: URL { root.appendingPathComponent(Self.viewEvidenceRelativePath) }
    var colmapSnapshotsURL: URL {
        root.appendingPathComponent("SfM/colmap/snapshots", isDirectory: true)
    }
    public var trainingURL: URL { root.appendingPathComponent("Training", isDirectory: true) }
    public var trainingManifestURL: URL { trainingURL.appendingPathComponent("training_manifest.json") }
    static let trainingTelemetryRelativePath = "Training/telemetry.json"
    public var trainingTelemetryURL: URL {
        root.appendingPathComponent(Self.trainingTelemetryRelativePath)
    }
    public var msplatCheckpointURL: URL {
        trainingURL.appendingPathComponent("checkpoints/msplat", isDirectory: true)
    }
    public var msplatOutputURL: URL { trainingURL.appendingPathComponent("msplat/splat.ply") }
    public var msplatPreviewURL: URL { trainingURL.appendingPathComponent("msplat/preview.ply") }
    package var completedTrainingCleanupJournalURL: URL {
        trainingURL.appendingPathComponent(".completed-training-cleanup.json")
    }
    package var checkpointDiscardCleanupJournalURL: URL {
        trainingURL.appendingPathComponent(".checkpoint-discard-cleanup.json")
    }
    public var outputURL: URL { root.appendingPathComponent("Output", isDirectory: true) }
    public var outputSplatURL: URL { outputURL.appendingPathComponent("splat.ply") }
    public var outputSplatReceiptURL: URL {
        outputURL.appendingPathComponent("splat_receipt.json")
    }
    package var publishedResultLockURL: URL {
        outputURL.appendingPathComponent(".published-result.lock")
    }
    public var logsURL: URL { root.appendingPathComponent("Logs", isDirectory: true) }
    public var pipelineLogURL: URL { logsURL.appendingPathComponent("pipeline.log") }
    public var eventsLogURL: URL { logsURL.appendingPathComponent("events.jsonl") }
    public var colmapLogURL: URL { logsURL.appendingPathComponent("colmap.log") }
    public var da3LogURL: URL { logsURL.appendingPathComponent("da3.log") }
    public var da3CoverageManifestURL: URL { logsURL.appendingPathComponent("da3_coverage_manifest.json") }
    public var msplatLogURL: URL { logsURL.appendingPathComponent("msplat.log") }

    public func ensureDirectories() throws {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: root.path) {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        }
        try validateRootDirectory()
        for relativePath in [
            "Originals",
            "Frames/raw",
            "Frames/selected",
            "SfM/colmap/seed",
            "SfM/colmap/sparse",
            "Output",
            "Logs",
        ] {
            try ensurePlainDirectory(relativePath)
        }
        try ensureMutableTrainingDirectories()
    }

    func ensureVideoFrameAnalysisDirectory() throws {
        try validateRootDirectory()
        try ensurePlainDirectory("Frames")
    }

    func ensureMutableTrainingDirectories() throws {
        try validateRootDirectory()
        for relativePath in [
            "Training",
            "Training/checkpoints",
            "Training/checkpoints/msplat",
            "Training/msplat",
            "Training/msplat_dataset",
            "Training/msplat_dataset/images",
            "Training/msplat_dataset/sparse",
            "Training/msplat_dataset/sparse/0",
        ] {
            try ensurePlainDirectory(relativePath)
        }
    }

    public func validateRootDirectory() throws {
        try requirePlainDirectory(root, relativePath: ".")
    }

    public func resolveProjectRelativePath(_ relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProjectPathError.emptyPath
        }
        guard !(trimmed as NSString).isAbsolutePath else {
            throw ProjectPathError.absolutePath(trimmed)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ProjectPathError.unsafeComponent(trimmed)
        }

        let standardizedRoot = root.standardizedFileURL
        let resolved = components.reduce(standardizedRoot) { partial, component in
            partial.appendingPathComponent(component)
        }.standardizedFileURL
        let rootPath = standardizedRoot.path
        guard resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/") else {
            throw ProjectPathError.escapesProjectRoot(trimmed)
        }

        // /var vs /private/var still breaks nonexistent leaf paths in Foundation
        let canonicalRoot = standardizedRoot.resolvingSymlinksInPath()
        var existingAncestor = standardizedRoot
        for (index, component) in components.enumerated() {
            let candidate = existingAncestor.appendingPathComponent(component)
            do {
                let values = try candidate.resourceValues(
                    forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
                )
                guard values.isSymbolicLink != true else {
                    throw ProjectPathError.escapesProjectRoot(trimmed)
                }
                if index < components.count - 1, values.isDirectory != true {
                    throw ProjectPathError.unsafeDirectory(trimmed)
                }
                existingAncestor = candidate
            } catch let error as ProjectPathError {
                throw error
            } catch {
                if (try? FileManager.default.destinationOfSymbolicLink(
                    atPath: candidate.path
                )) != nil {
                    throw ProjectPathError.escapesProjectRoot(trimmed)
                }
                guard Self.isNoSuchFileError(error) else {
                    throw error
                }
                break
            }
        }
        let canonicalResolved = existingAncestor.resolvingSymlinksInPath()
        let canonicalRootPath = canonicalRoot.path
        guard canonicalResolved.path == canonicalRootPath || canonicalResolved.path.hasPrefix(canonicalRootPath + "/") else {
            throw ProjectPathError.escapesProjectRoot(trimmed)
        }
        return resolved
    }

    public func projectRelativePath(for url: URL) throws -> String {
        let literalRootPath = root.path
        let literalPrefix = literalRootPath.hasSuffix("/")
            ? literalRootPath
            : literalRootPath + "/"
        let standardizedRoot = root.standardizedFileURL
        let standardizedURL = url.standardizedFileURL
        let rootPrefix = standardizedRoot.path + "/"
        let relativePath: String
        if url.path.hasPrefix(literalPrefix) {
            relativePath = String(url.path.dropFirst(literalPrefix.count))
        } else if standardizedURL.path.hasPrefix(rootPrefix) {
            relativePath = String(standardizedURL.path.dropFirst(rootPrefix.count))
        } else {
            let canonicalRoot = standardizedRoot.resolvingSymlinksInPath()
            let canonicalURL = standardizedURL.resolvingSymlinksInPath()
            let canonicalPrefix = canonicalRoot.path + "/"
            guard canonicalURL.path.hasPrefix(canonicalPrefix) else {
                throw ProjectPathError.escapesProjectRoot(url.path)
            }
            relativePath = String(canonicalURL.path.dropFirst(canonicalPrefix.count))
        }
        _ = try resolveProjectRelativePath(relativePath)
        return relativePath
    }

    func validateReservedProjectPath(_ url: URL, relativePath: String) throws -> URL {
        try validateRootDirectory()
        let resolved = try resolveProjectRelativePath(relativePath)
        let expected = root.appendingPathComponent(relativePath)
        // Finder can supply /private/tmp while resolveProjectRelativePath returns /tmp.
        // Only accept the two spellings built from this root, never normalize the caller's path.
        guard url.path == expected.path || url.path == resolved.path else {
            throw ProjectPathError.escapesProjectRoot(url.path)
        }
        return resolved
    }

    private func ensurePlainDirectory(_ relativePath: String) throws {
        var current = root
        for component in relativePath.split(separator: "/").map(String.init) {
            current.appendPathComponent(component, isDirectory: true)
            let fileManager = FileManager.default
            let isSymlink = (try? fileManager.destinationOfSymbolicLink(atPath: current.path)) != nil
            if fileManager.fileExists(atPath: current.path) || isSymlink {
                try requirePlainDirectory(current, relativePath: relativePath)
            } else {
                try fileManager.createDirectory(at: current, withIntermediateDirectories: false)
            }
        }
        _ = try resolveProjectRelativePath(relativePath)
    }

    private func requirePlainDirectory(_ url: URL, relativePath: String) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw ProjectPathError.unsafeDirectory(relativePath)
        }
    }

    private static func isNoSuchFileError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 4 {
            if nsError.domain == NSCocoaErrorDomain,
               nsError.code == CocoaError.fileReadNoSuchFile.rawValue {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain,
               nsError.code == Int(ENOENT) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}

public enum ProjectPathError: Error, LocalizedError, Equatable {
    case emptyPath
    case absolutePath(String)
    case unsafeComponent(String)
    case escapesProjectRoot(String)
    case unsafeDirectory(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "Project-relative path is empty"
        case .absolutePath(let path):
            return "Project-relative path must not be absolute: \(path)"
        case .unsafeComponent(let path):
            return "Project-relative path contains an unsafe component: \(path)"
        case .escapesProjectRoot(let path):
            return "Project-relative path escapes the project root: \(path)"
        case .unsafeDirectory(let path):
            return "Project directory is not a plain in-bundle directory: \(path)"
        }
    }
}
