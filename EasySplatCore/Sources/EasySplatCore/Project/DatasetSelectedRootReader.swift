import Foundation

final class DatasetSelectedRootReader {
    struct Limits: Sendable, Equatable {
        let maximumRelativePathComponents: Int
        let maximumVisitedOperations: Int
        let maximumAcceptedEntries: Int
        let maximumTotalCopiedBytes: UInt64

        static let datasetPreflight = Limits(
            maximumRelativePathComponents: DatasetContract.maximumRelativePathComponents,
            maximumVisitedOperations: DatasetContract.maximumEntryCount,
            maximumAcceptedEntries: DatasetContract.maximumEntryCount,
            maximumTotalCopiedBytes: 64 * 1_024 * 1_024 * 1_024
        )
    }

    enum EntryKind: Equatable {
        case directory
        case regularFile
    }

    struct CopiedFile {
        let url: URL
        let byteCount: Int64
    }

    enum ReaderError: Error {
        case missing(String)
        case unreadable
        case unsafeLayout
        case destinationUnavailable
        case resourceLimitExceeded
    }

    struct DirectoryEntry {
        let name: String
        let kind: EntryKind
    }

    private let rootURL: URL
    private let sourceReadObserver: @Sendable (String) -> Void
    private let limits: Limits
    private var visitedOperations = 0
    private var acceptedEntries = Set<String>()
    private var totalCopiedBytes: UInt64 = 0
    private var availableBeforeCopy: Int64?

    init(
        selectedURL: URL,
        resolvedRoot: URL,
        sourceReadObserver: @escaping @Sendable (String) -> Void,
        limits: Limits = .datasetPreflight
    ) throws {
        guard selectedURL.isFileURL, resolvedRoot.isFileURL else {
            throw ReaderError.unreadable
        }
        guard limits.maximumRelativePathComponents > 0,
              limits.maximumVisitedOperations > 0,
              limits.maximumAcceptedEntries > 0 else {
            throw ReaderError.resourceLimitExceeded
        }
        guard try Self.isNonSymlinkDirectory(selectedURL) else {
            throw ReaderError.unsafeLayout
        }
        if selectedURL.path != resolvedRoot.path {
            let child = resolvedRoot.lastPathComponent
            guard resolvedRoot.deletingLastPathComponent().path == selectedURL.path,
                  DatasetDeclaredPath.normalized(child) == child,
                  !child.contains("/"),
                  try Self.isNonSymlinkDirectory(resolvedRoot) else {
                throw ReaderError.unsafeLayout
            }
        }
        self.rootURL = resolvedRoot
        self.sourceReadObserver = sourceReadObserver
        self.limits = limits
    }

    func entryKind(at relativePath: String) throws -> EntryKind? {
        guard let url = try resolveEntry(at: relativePath, allowMissing: true) else {
            return nil
        }
        try recordOperation()
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw ReaderError.unsafeLayout
        }
        guard fm.fileExists(atPath: url.path) else {
            return nil
        }
        let kind = try acceptedKind(at: url)
        try recordAcceptedEntry(path: normalizePath(relativePath))
        return kind
    }

    func directoryEntries(at relativePath: String) throws -> [DirectoryEntry] {
        let normalizedDir = relativePath.isEmpty ? "" : (try normalizePath(relativePath))
        let dirURL: URL
        if normalizedDir.isEmpty {
            guard try Self.isNonSymlinkDirectory(rootURL) else {
                throw ReaderError.unsafeLayout
            }
            dirURL = rootURL
        } else {
            guard let resolved = try resolveEntry(at: normalizedDir, allowMissing: false),
                  try acceptedKind(at: resolved) == .directory else {
                throw ReaderError.missing(normalizedDir)
            }
            dirURL = resolved
        }

        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .linkCountKey],
                options: []
            )
        } catch {
            throw ReaderError.unreadable
        }

        var output: [DirectoryEntry] = []
        for child in children {
            let name = child.lastPathComponent
            guard DatasetDeclaredPath.normalized(name) == name, !name.contains("/") else {
                throw ReaderError.unsafeLayout
            }
            try recordOperation()
            let kind = try acceptedKind(at: child)
            let rel = normalizedDir.isEmpty ? name : "\(normalizedDir)/\(name)"
            guard let norm = DatasetDeclaredPath.normalized(rel),
                  norm.split(separator: "/").count <= limits.maximumRelativePathComponents else {
                throw ReaderError.resourceLimitExceeded
            }
            try recordAcceptedEntry(path: norm)
            output.append(DirectoryEntry(name: name, kind: kind))
        }
        return output.sorted { $0.name < $1.name }
    }

    func copyRegularFile(
        at relativePath: String,
        to destinationRoot: URL,
        maximumBytes: Int64
    ) throws -> CopiedFile {
        guard maximumBytes >= 0 else { throw ReaderError.unreadable }
        let norm = try normalizePath(relativePath)
        guard let sourceURL = try resolveEntry(at: norm, allowMissing: false) else {
            throw ReaderError.missing(norm)
        }
        try recordOperation()
        guard try acceptedKind(at: sourceURL) == .regularFile else {
            throw ReaderError.unsafeLayout
        }
        let vals = try sourceURL.resourceValues(forKeys: [.fileSizeKey])
        guard let rawSize = vals.fileSize, rawSize >= 0 else {
            throw ReaderError.unreadable
        }
        let byteCount = Int64(rawSize)
        guard byteCount <= maximumBytes else {
            throw ReaderError.resourceLimitExceeded
        }
        try recordAcceptedEntry(path: norm)
        let nextTotal = totalCopiedBytes.addingReportingOverflow(UInt64(byteCount))
        guard !nextTotal.overflow, nextTotal.partialValue <= limits.maximumTotalCopiedBytes else {
            throw ReaderError.resourceLimitExceeded
        }
        let available = try availableBeforeCopy ?? PhotoInputPreflight.defaultPhotoAvailableCapacity(at: destinationRoot)
        availableBeforeCopy = available
        try DatasetInputPreflight.requireStagingSpace(bytes: nextTotal.partialValue, available: available)

        sourceReadObserver(norm)
        try recordOperation()
        let fm = FileManager.default
        let destVals = try? destinationRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard destVals?.isDirectory == true, destVals?.isSymbolicLink != true else {
            throw ReaderError.destinationUnavailable
        }
        // Camera manifests refer to images by their original relative paths.
        let destination = destinationRoot.appendingPathComponent(norm, isDirectory: false)
        do {
            var parent = destinationRoot
            for component in norm.split(separator: "/").dropLast() {
                parent.appendPathComponent(String(component), isDirectory: true)
                if mkdir(parent.path, 0o700) != 0 {
                    guard errno == EEXIST, try Self.isNonSymlinkDirectory(parent) else {
                        throw ReaderError.destinationUnavailable
                    }
                }
            }
            try fm.copyItem(at: sourceURL, to: destination)
            guard try acceptedKind(at: destination) == .regularFile else { throw ReaderError.unsafeLayout }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let copiedSize = (try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            guard copiedSize == byteCount else {
                throw ReaderError.unreadable
            }
        } catch let err as ReaderError {
            throw err
        } catch {
            throw ReaderError.destinationUnavailable
        }

        totalCopiedBytes = nextTotal.partialValue
        return CopiedFile(url: destination, byteCount: byteCount)
    }

    private func normalizePath(_ relativePath: String) throws -> String {
        guard let normalized = DatasetDeclaredPath.normalized(relativePath) else {
            throw ReaderError.unsafeLayout
        }
        guard normalized.split(separator: "/").count <= limits.maximumRelativePathComponents else {
            throw ReaderError.resourceLimitExceeded
        }
        return normalized
    }

    private func resolveEntry(at relativePath: String, allowMissing: Bool) throws -> URL? {
        let normalized = try normalizePath(relativePath)
        let components = normalized.split(separator: "/").map(String.init)
        var cursor = rootURL
        guard try Self.isNonSymlinkDirectory(cursor) else {
            throw ReaderError.unsafeLayout
        }
        let fm = FileManager.default
        for (index, component) in components.enumerated() {
            try recordOperation()
            cursor = cursor.appendingPathComponent(component, isDirectory: false)
            if (try? fm.destinationOfSymbolicLink(atPath: cursor.path)) != nil {
                throw ReaderError.unsafeLayout
            }
            if !fm.fileExists(atPath: cursor.path) {
                if allowMissing { return nil }
                throw ReaderError.missing(normalized)
            }
            if index < components.count - 1 {
                guard try acceptedKind(at: cursor) == .directory else {
                    throw ReaderError.unsafeLayout
                }
            }
        }
        return cursor
    }

    private static func isNonSymlinkDirectory(_ url: URL) throws -> Bool {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            return false
        }
        guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
            throw ReaderError.unreadable
        }
        return vals.isDirectory == true && vals.isSymbolicLink != true
    }

    private func acceptedKind(at url: URL) throws -> EntryKind {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw ReaderError.unsafeLayout
        }
        let vals: URLResourceValues
        do {
            vals = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .linkCountKey])
        } catch {
            throw ReaderError.unreadable
        }
        if vals.isSymbolicLink == true { throw ReaderError.unsafeLayout }
        if vals.isDirectory == true { return .directory }
        if vals.isRegularFile == true {
            guard (vals.linkCount ?? 1) == 1 else { throw ReaderError.unsafeLayout }
            return .regularFile
        }
        throw ReaderError.unsafeLayout
    }

    private func recordOperation() throws {
        visitedOperations += 1
        guard visitedOperations <= limits.maximumVisitedOperations else {
            throw ReaderError.resourceLimitExceeded
        }
    }

    private func recordAcceptedEntry(path: String) throws {
        acceptedEntries.insert(path)
        guard acceptedEntries.count <= limits.maximumAcceptedEntries else {
            throw ReaderError.resourceLimitExceeded
        }
    }
}
