import Darwin
import EasySplatCore
import Foundation

enum DatasetSniffer {
    private struct DirectDirectoryEntry {
        let name: String
        let mode: mode_t
    }

    private enum DirectDirectoryScan {
        case complete([DirectDirectoryEntry])
        case unavailableOrLimitExceeded
    }

    enum DatasetDetection: Equatable {
        case colmap(root: URL)
        case nerfstudio(root: URL)
        case polycam(root: URL)

        var kind: DatasetKind {
            switch self {
            case .colmap: return .colmap
            case .nerfstudio: return .nerfstudio
            case .polycam: return .polycam
            }
        }

        var root: URL {
            switch self {
            case let .colmap(root), let .nerfstudio(root), let .polycam(root):
                return root
            }
        }
    }

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff",
    ]

    nonisolated static func detect(at url: URL) -> DatasetDetection? {
        if let detection = probeFolder(url) {
            return detection
        }
        guard let child = soleVisibleChildDirectory(of: url) else {
            return nil
        }
        return probeFolder(child)
    }

    private nonisolated static func probeFolder(_ root: URL) -> DatasetDetection? {
        if isColmap(root) { return .colmap(root: root) }
        if isNerfstudio(root) { return .nerfstudio(root: root) }
        if isPolycam(root) { return .polycam(root: root) }
        return nil
    }

    private nonisolated static func isColmap(_ root: URL) -> Bool {
        colmapModelPresent(under: root)
            && (isDirectory(root.appendingPathComponent("images", isDirectory: true))
                || hasLooseImages(in: root))
    }

    private nonisolated static func colmapModelPresent(under root: URL) -> Bool {
        let sparse = root.appendingPathComponent("sparse", isDirectory: true)
        let candidates = [
            sparse,
            root.appendingPathComponent("model", isDirectory: true),
            root,
        ]
        if candidates.contains(where: modelFilesPresent) { return true }
        guard case let .complete(entries) = directDirectoryEntries(at: sparse) else { return false }
        return entries.contains {
            ($0.mode & S_IFMT) == S_IFDIR && ColmapDatasetImporter.isModelIndex($0.name)
                && modelFilesPresent(in: sparse.appendingPathComponent($0.name, isDirectory: true))
        }
    }

    private nonisolated static func modelFilesPresent(in directory: URL) -> Bool {
        let hasCameras = ["cameras.bin", "cameras.txt"].contains {
            isRegularFile(directory.appendingPathComponent($0))
        }
        let hasImages = ["images.bin", "images.txt"].contains {
            isRegularFile(directory.appendingPathComponent($0))
        }
        return hasCameras && hasImages
    }

    private nonisolated static func isNerfstudio(_ root: URL) -> Bool {
        isRegularFile(
            root.appendingPathComponent(DatasetContract.nerfstudioManifestName)
        )
    }

    private nonisolated static func isPolycam(_ root: URL) -> Bool {
        let keyframes = root.appendingPathComponent("keyframes", isDirectory: true)
        guard isDirectory(keyframes) else { return false }
        let hasCameras = isDirectory(keyframes.appendingPathComponent("cameras", isDirectory: true))
            || isDirectory(keyframes.appendingPathComponent("corrected_cameras", isDirectory: true))
        let hasImages = isDirectory(keyframes.appendingPathComponent("images", isDirectory: true))
            || isDirectory(keyframes.appendingPathComponent("corrected_images", isDirectory: true))
        return hasCameras && hasImages
    }

    private nonisolated static func isDirectory(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFDIR
    }

    private nonisolated static func isRegularFile(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && (status.st_mode & S_IFMT) == S_IFREG
    }

    private nonisolated static func hasLooseImages(in root: URL) -> Bool {
        guard case let .complete(entries) = directDirectoryEntries(at: root) else {
            return false
        }
        return entries.contains { entry in
            (entry.mode & S_IFMT) == S_IFREG
                && imageExtensions.contains(
                    (entry.name as NSString).pathExtension.lowercased()
                )
        }
    }

    private nonisolated static func soleVisibleChildDirectory(of url: URL) -> URL? {
        guard case let .complete(entries) = directDirectoryEntries(at: url) else {
            return nil
        }
        let directories = entries.filter { ($0.mode & S_IFMT) == S_IFDIR }
        guard directories.count == 1, let sole = directories.first else { return nil }
        return url.appendingPathComponent(sole.name, isDirectory: true)
    }

    private nonisolated static func directDirectoryEntries(at url: URL) -> DirectDirectoryScan {
        let limit = DatasetContract.maximumEntryCount
        guard limit >= 0 else { return .unavailableOrLimitExceeded }
        var namedStatus = stat()
        guard lstat(url.path, &namedStatus) == 0,
              (namedStatus.st_mode & S_IFMT) == S_IFDIR else {
            return .unavailableOrLimitExceeded
        }
        let descriptor = Darwin.open(
            url.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else { return .unavailableOrLimitExceeded }
        defer { Darwin.close(descriptor) }
        var openedStatus = stat()
        guard fstat(descriptor, &openedStatus) == 0,
              openedStatus.st_dev == namedStatus.st_dev,
              openedStatus.st_ino == namedStatus.st_ino,
              (openedStatus.st_mode & S_IFMT) == S_IFDIR else {
            return .unavailableOrLimitExceeded
        }
        let duplicate = dup(descriptor)
        guard duplicate >= 0, let directory = fdopendir(duplicate) else {
            if duplicate >= 0 { Darwin.close(duplicate) }
            return .unavailableOrLimitExceeded
        }
        defer { closedir(directory) }

        var visited = 0
        var output: [DirectDirectoryEntry] = []
        output.reserveCapacity(min(limit, 1_024))
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            guard name != ".", name != ".." else {
                errno = 0
                continue
            }
            visited += 1
            guard visited <= limit else {
                return .unavailableOrLimitExceeded
            }
            var status = stat()
            guard name.withCString({
                fstatat(descriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
            }) == 0 else {
                return .unavailableOrLimitExceeded
            }
            let isHidden = name.hasPrefix(".") || (status.st_flags & UInt32(UF_HIDDEN)) != 0
            if !isHidden {
                output.append(DirectDirectoryEntry(name: name, mode: status.st_mode))
            }
            errno = 0
        }
        guard errno == 0 else { return .unavailableOrLimitExceeded }
        return .complete(output)
    }

    nonisolated static func detectInZip(at url: URL) -> DatasetDetection? {
        guard let names = try? DatasetContract.archiveEntryNames(at: url),
              names.count <= DatasetContract.maximumEntryCount,
              names.allSatisfy(DatasetContract.archivePathIsWithinDepthLimit),
              !names.isEmpty else {
            return nil
        }
        let paths = Set(names.filter { !$0.hasPrefix(".") && !$0.hasPrefix("__MACOSX/") })
        if let detection = matchZipSignatures(paths, url: url) {
            return detection
        }
        guard let stripped = strippingSingleTopLevelPrefix(paths) else { return nil }
        return matchZipSignatures(stripped, url: url)
    }

    private nonisolated static func matchZipSignatures(
        _ paths: Set<String>,
        url: URL
    ) -> DatasetDetection? {
        if zipHasColmap(paths) { return .colmap(root: url) }
        if zipHasNerfstudio(paths) { return .nerfstudio(root: url) }
        if zipHasPolycam(paths) { return .polycam(root: url) }
        return nil
    }

    private nonisolated static func strippingSingleTopLevelPrefix(
        _ paths: Set<String>
    ) -> Set<String>? {
        var firstComponents = Set<String>()
        var anyNested = false
        for path in paths {
            let components = path.split(separator: "/", omittingEmptySubsequences: true)
            guard let first = components.first else { continue }
            firstComponents.insert(String(first))
            if components.count > 1 { anyNested = true }
        }
        guard firstComponents.count == 1, anyNested, let prefix = firstComponents.first else {
            return nil
        }
        let stripped = paths.compactMap { path -> String? in
            guard path.hasPrefix(prefix + "/") else { return nil }
            let remainder = String(path.dropFirst(prefix.count + 1))
            return remainder.isEmpty ? nil : remainder
        }
        return Set(stripped)
    }

    private nonisolated static func zipHasColmap(_ paths: Set<String>) -> Bool {
        let hasModel = paths.contains { path in
            guard path.hasSuffix("cameras.bin") || path.hasSuffix("cameras.txt") else { return false }
            let parts = path.split(separator: "/")
            guard parts.last == "cameras.bin" || parts.last == "cameras.txt" else { return false }
            if parts.count == 2 {
                guard parts[0] == "sparse" || parts[0] == "model" else { return false }
            } else if parts.count == 3 {
                guard parts[0] == "sparse", ColmapDatasetImporter.isModelIndex(String(parts[1])) else { return false }
            } else if parts.count != 1 { return false }
            let prefix = path.dropLast("cameras.bin".count)
            return paths.contains(prefix + "images.bin") || paths.contains(prefix + "images.txt")
        }
        guard hasModel else { return false }
        return paths.contains { $0.hasPrefix("images/") || isImagePath($0) }
    }

    private nonisolated static func zipHasNerfstudio(_ paths: Set<String>) -> Bool {
        paths.contains(DatasetContract.nerfstudioManifestName)
    }

    private nonisolated static func zipHasPolycam(_ paths: Set<String>) -> Bool {
        let hasCameras = paths.contains {
            $0.hasPrefix("keyframes/cameras/") || $0.hasPrefix("keyframes/corrected_cameras/")
        }
        let hasImages = paths.contains {
            $0.hasPrefix("keyframes/images/") || $0.hasPrefix("keyframes/corrected_images/")
        }
        return hasCameras && hasImages
    }

    private nonisolated static func isImagePath(_ path: String) -> Bool {
        guard !path.hasSuffix("/") else { return false }
        return imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }
}
