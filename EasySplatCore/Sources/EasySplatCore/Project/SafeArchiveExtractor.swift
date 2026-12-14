import Darwin
import Foundation

public enum SafeArchiveExtractor {
    public struct ExtractionLimits: Sendable, Equatable {
        public var maxEntryCount: Int
        public var maxEntryUncompressedBytes: UInt64
        public var maxTotalUncompressedBytes: UInt64
        public var maxEntryCompressedBytes: UInt64
        public var maxTotalCompressedBytes: UInt64

        public init(
            maxEntryCount: Int,
            maxEntryUncompressedBytes: UInt64,
            maxTotalUncompressedBytes: UInt64,
            maxEntryCompressedBytes: UInt64 = 2 * 1024 * 1024 * 1024,
            maxTotalCompressedBytes: UInt64 = 16 * 1024 * 1024 * 1024
        ) {
            self.maxEntryCount = maxEntryCount
            self.maxEntryUncompressedBytes = maxEntryUncompressedBytes
            self.maxTotalUncompressedBytes = maxTotalUncompressedBytes
            self.maxEntryCompressedBytes = maxEntryCompressedBytes
            self.maxTotalCompressedBytes = maxTotalCompressedBytes
        }

        public static let `default` = ExtractionLimits(
            maxEntryCount: 100_000,
            maxEntryUncompressedBytes: 2 * 1024 * 1024 * 1024,
            maxTotalUncompressedBytes: 16 * 1024 * 1024 * 1024,
            maxEntryCompressedBytes: 2 * 1024 * 1024 * 1024,
            maxTotalCompressedBytes: 16 * 1024 * 1024 * 1024
        )
    }

    public struct Inventory: Sendable, Equatable {
        public struct Entry: Sendable, Equatable {
            public let relativePath: String
            public let byteCount: UInt64

            public init(relativePath: String, byteCount: UInt64) {
                self.relativePath = relativePath
                self.byteCount = byteCount
            }
        }

        public let entries: [Entry]

        public init(entries: [Entry]) {
            self.entries = entries
        }

        public var totalBytes: UInt64 {
            entries.reduce(UInt64.zero) { partial, entry in
                let sum = partial.addingReportingOverflow(entry.byteCount)
                return sum.overflow ? UInt64.max : sum.partialValue
            }
        }
    }

    public enum ExtractionError: Swift.Error, LocalizedError, Equatable {
        case listingFailed
        case extractionFailed
        case extractionRootUnavailable
        case symbolicLinkEntry
        case specialFileEntry
        case unsafeEntryPath(String)
        case pathTraversal(String)
        case duplicateEntry(String)
        case caseInsensitiveCollision(String, String)
        case pathTypeCollision(String)
        case entryCountExceeded(limit: Int)
        case archiveListingTooLarge
        case entryTooLarge(path: String, bytes: UInt64, limit: UInt64)
        case totalSizeExceeded(bytes: UInt64, limit: UInt64)
        case compressedEntryTooLarge(path: String, bytes: UInt64, limit: UInt64)
        case compressedTotalSizeExceeded(bytes: UInt64, limit: UInt64)
        case enumerationFailed
        case extractedSymbolicLink(String)
        case foreignFileType(String)

        public var errorDescription: String? {
            switch self {
            case .listingFailed:
                return "The archive could not be inspected before extraction."
            case .extractionFailed:
                return "The archive could not be unpacked."
            case .extractionRootUnavailable:
                return "The extraction destination could not be prepared."
            case .symbolicLinkEntry:
                return "The archive contains a symbolic link entry, which is not allowed."
            case .specialFileEntry:
                return "The archive contains a special file entry, which is not allowed."
            case .unsafeEntryPath(let path):
                return "The archive contains an unsafe entry path: \(path)."
            case .pathTraversal(let path):
                return "The archive contains a path traversal entry: \(path)."
            case .duplicateEntry(let path):
                return "The archive lists the entry \(path) more than once."
            case .caseInsensitiveCollision(let first, let second):
                return "The archive lists entries that collide on a case-insensitive file system: \(first) and \(second)."
            case .pathTypeCollision(let path):
                return "The archive uses \(path) as both a file and a directory."
            case .entryCountExceeded(let limit):
                return "The archive contains more than \(limit) entries."
            case .archiveListingTooLarge:
                return "The archive entry listing is too large to inspect safely."
            case .entryTooLarge(let path, let bytes, let limit):
                return "The archive entry \(path) expands to \(bytes) bytes, exceeding the \(limit)-byte per-entry limit."
            case .totalSizeExceeded(let bytes, let limit):
                return "The archive expands to \(bytes) bytes, exceeding the \(limit)-byte total limit."
            case .compressedEntryTooLarge(let path, let bytes, let limit):
                return "The compressed archive entry \(path) is \(bytes) bytes, exceeding the \(limit)-byte per-entry limit."
            case .compressedTotalSizeExceeded(let bytes, let limit):
                return "The archive contains \(bytes) compressed bytes, exceeding the \(limit)-byte total limit."
            case .enumerationFailed:
                return "The extracted archive could not be enumerated."
            case .extractedSymbolicLink(let path):
                return "The extracted archive produced a symbolic link, which is not allowed: \(path)."
            case .foreignFileType(let path):
                return "The extracted archive produced an entry that is neither a regular file nor a directory: \(path)."
            }
        }
    }

    static let listingByteBudget = 128 * 1024 * 1024
    private static let maximumTraversalDepth = 64

    @discardableResult
    public static func extract(
        zipURL: URL,
        to destination: URL,
        limits: ExtractionLimits = .default
    ) throws -> Inventory {
        let shouldCancel: @Sendable () -> Bool = { Task.isCancelled }
        try throwIfCancelled(shouldCancel)
        let snapshot = try openSnapshot(at: zipURL, limits: limits, shouldCancel: shouldCancel)
        return try extract(snapshot: snapshot, to: destination, limits: limits, shouldCancel: shouldCancel)
    }

    @discardableResult
    static func extract(
        snapshot: ZipArchiveReader.Snapshot,
        to destination: URL,
        limits: ExtractionLimits,
        omitFinderMetadata: Bool = false,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> Inventory {
        let listing = try listArchive(
            snapshot: snapshot,
            maximumListingBytes: listingByteBudget,
            maximumEntryCount: limits.maxEntryCount
        )
        try validateListing(listing, limits: limits)
        try validateEntryPaths(listing.names, allowingDirectoryEntries: true)
        try validatePathCollisions(snapshot.entries.map {
            CollisionPath(path: $0.path, isDirectory: $0.isDirectory)
        })
        try throwIfCancelled(shouldCancel)

        let boundDestination = try destinationPathForBinding(destination)
        let fm = FileManager.default
        if fm.fileExists(atPath: boundDestination.path)
            || (try? fm.destinationOfSymbolicLink(atPath: boundDestination.path)) != nil {
            throw ExtractionError.extractionRootUnavailable
        }
        let parentURL = boundDestination.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw ExtractionError.extractionRootUnavailable
        }

        let stagingRoot = parentURL.appendingPathComponent(
            ".easysplat-unzip-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        do {
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw ExtractionError.extractionRootUnavailable
        }

        var cleanupStaging = true
        defer {
            if cleanupStaging {
                try? fm.removeItem(at: stagingRoot)
            }
        }

        let stagingPrefix = stagingRoot.path + "/"
        var extractedEntries: [Inventory.Entry] = []
        var totalProduced: UInt64 = 0

        do {
            for entry in snapshot.entries {
                try throwIfCancelled(shouldCancel)
                // Finder's AppleDouble sidecars can be hidden even from an unfiltered enumerator.
                if omitFinderMetadata, entry.isFinderMetadata { continue }
                let cleanPath = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
                let targetURL = stagingRoot.appendingPathComponent(cleanPath, isDirectory: entry.isDirectory)
                guard try destinationPathForBinding(targetURL).path.hasPrefix(stagingPrefix) else {
                    throw ExtractionError.pathTraversal(entry.path)
                }
                if entry.isDirectory {
                    try fm.createDirectory(
                        at: targetURL,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    continue
                }
                try fm.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let remainingBudget = limits.maxTotalUncompressedBytes >= totalProduced
                    ? limits.maxTotalUncompressedBytes - totalProduced
                    : 0
                let entryBudget = min(limits.maxEntryUncompressedBytes, remainingBudget)
                let bytes = try snapshot.extract(
                    entry: entry,
                    to: targetURL,
                    maximumOutputBytes: entryBudget,
                    shouldCancel: shouldCancel
                )
                totalProduced += bytes
                extractedEntries.append(Inventory.Entry(relativePath: cleanPath, byteCount: bytes))
            }

            try snapshot.requireUnchanged()
            try throwIfCancelled(shouldCancel)
            let written = Inventory(entries: extractedEntries.sorted { $0.relativePath < $1.relativePath })
            let observed = try inventory(of: stagingRoot)
            guard observed == written else {
                throw ExtractionError.extractionFailed
            }
            try fm.moveItem(at: stagingRoot, to: boundDestination)
            cleanupStaging = false
            return written
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as ExtractionError {
            throw err
        } catch {
            throw ExtractionError.extractionFailed
        }
    }

    static func validateEntryPaths(
        _ entries: [String],
        allowingDirectoryEntries: Bool = false
    ) throws {
        var seen = Set<String>()
        for entry in entries {
            guard seen.insert(entry).inserted else {
                throw ExtractionError.duplicateEntry(entry)
            }
        }
        for entry in entries {
            guard !entry.isEmpty,
                  !entry.hasPrefix("/"),
                  !entry.contains("\\"),
                  !entry.unicodeScalars.contains(where: { $0.value == 0 }) else {
                throw ExtractionError.unsafeEntryPath(entry)
            }
            var parts = entry.split(separator: "/", omittingEmptySubsequences: false)
            if allowingDirectoryEntries, parts.count > 1, parts.last == "" {
                parts.removeLast()
            }
            guard parts.count <= maximumTraversalDepth,
                  parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }) else {
                throw ExtractionError.pathTraversal(entry)
            }
        }
    }

    private enum PathKind: Equatable {
        case file
        case directory
    }

    private struct CollisionPath {
        let path: String
        let isDirectory: Bool
    }

    private final class PathCollisionNode {
        struct Child {
            let spelling: String
            let firstEntry: String
            let node: PathCollisionNode
        }

        var children: [String: Child] = [:]
        var declaredKind: PathKind?
        var declaredPath: String?
    }

    // APFS is case-insensitive by default, so zips with both Photos/a.jpg and photos/A.jpg
    // (or the same path as file and dir) silently clobber on disk if we dont check up front
    @discardableResult
    private static func validatePathCollisions(_ entries: [CollisionPath]) throws -> Int {
        let root = PathCollisionNode()
        var componentVisits = 0

        for entry in entries {
            let normalized = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
            var node = root

            for (index, componentSubstring) in components.enumerated() {
                componentVisits += 1
                let component = String(componentSubstring)
                let key = component.lowercased()
                let child: PathCollisionNode.Child
                if let existing = node.children[key] {
                    guard existing.spelling == component else {
                        throw ExtractionError.caseInsensitiveCollision(existing.firstEntry, entry.path)
                    }
                    child = existing
                } else {
                    child = PathCollisionNode.Child(
                        spelling: component,
                        firstEntry: entry.path,
                        node: PathCollisionNode()
                    )
                    node.children[key] = child
                }
                node = child.node

                if index < components.count - 1, node.declaredKind == .file {
                    throw ExtractionError.pathTypeCollision(node.declaredPath ?? normalized)
                }
            }

            let kind: PathKind = entry.isDirectory ? .directory : .file
            if let existing = node.declaredKind, existing != kind {
                throw ExtractionError.pathTypeCollision(normalized)
            }
            if kind == .file, !node.children.isEmpty {
                throw ExtractionError.pathTypeCollision(normalized)
            }
            node.declaredKind = kind
            node.declaredPath = normalized
        }
        return componentVisits
    }

    static func collisionValidationComponentCount(
        _ entries: [(path: String, isDirectory: Bool)]
    ) throws -> Int {
        try validatePathCollisions(entries.map {
            CollisionPath(path: $0.path, isDirectory: $0.isDirectory)
        })
    }

    static func destinationPathForBinding(_ destination: URL) throws -> URL {
        guard destination.isFileURL else {
            throw ExtractionError.extractionRootUnavailable
        }
        let standardized = destination.standardizedFileURL
        let path = standardized.path
        for alias in ["/var", "/tmp"] where path == alias || path.hasPrefix(alias + "/") {
            guard let resolvedAlias = alias.withCString({ source -> String? in
                guard let resolved = Darwin.realpath(source, nil) else { return nil }
                defer { Darwin.free(resolved) }
                return String(cString: resolved)
            }) else {
                throw ExtractionError.extractionRootUnavailable
            }
            let suffix = path.dropFirst(alias.count)
            // dont call standardizedFileURL again or Foundation rewrites /private/var back to /var and breaks prefix checks
            return URL(fileURLWithPath: resolvedAlias + suffix)
        }
        return standardized
    }

    enum ListingLimitBreach: Equatable {
        case none
        case entryCount
        case byteBudget
    }

    struct ArchiveListing {
        let names: [String]
        let breach: ListingLimitBreach
        let containsSymbolicLink: Bool
        let containsSpecialFile: Bool
        let totalUncompressedBytes: UInt64
        let totalOverflowed: Bool
        let largestEntryName: String
        let largestEntryBytes: UInt64
        let totalCompressedBytes: UInt64
        let compressedTotalOverflowed: Bool
        let largestCompressedEntryName: String
        let largestCompressedEntryBytes: UInt64
    }

    static func listArchive(
        zipURL: URL,
        maximumListingBytes: Int,
        maximumEntryCount: Int
    ) throws -> ArchiveListing {
        let limits = ExtractionLimits(
            maxEntryCount: maximumEntryCount,
            maxEntryUncompressedBytes: UInt64.max,
            maxTotalUncompressedBytes: UInt64.max
        )
        let snapshot = try openSnapshot(
            at: zipURL,
            limits: limits,
            maximumListingBytes: maximumListingBytes
        )
        return try listArchive(
            snapshot: snapshot,
            maximumListingBytes: maximumListingBytes,
            maximumEntryCount: maximumEntryCount
        )
    }

    private static func listArchive(
        snapshot: ZipArchiveReader.Snapshot,
        maximumListingBytes: Int,
        maximumEntryCount: Int
    ) throws -> ArchiveListing {
        var names: [String] = []
        names.reserveCapacity(snapshot.entries.count)
        var listingBytes = 0
        var breach: ListingLimitBreach = .none
        var totalUncompressed: UInt64 = 0
        var totalOverflowed = false
        var largestName = ""
        var largestBytes: UInt64 = 0
        var totalCompressed: UInt64 = 0
        var compressedTotalOverflowed = false
        var largestCompressedName = ""
        var largestCompressedBytes: UInt64 = 0

        for entry in snapshot.entries {
            if entry.isSymbolicLink { throw ExtractionError.symbolicLinkEntry }
            let mode = entry.unixMode & S_IFMT
            if mode != 0 && mode != S_IFREG && mode != S_IFDIR {
                throw ExtractionError.specialFileEntry
            }
            if mode == S_IFDIR && !entry.isDirectory
                || mode == S_IFREG && entry.isDirectory
                || entry.isDirectory && (entry.compressedSize != 0 || entry.uncompressedSize != 0) {
                throw ExtractionError.specialFileEntry
            }
            guard names.count < maximumEntryCount else {
                breach = .entryCount
                break
            }
            let added = entry.path.utf8.count.addingReportingOverflow(1)
            let next = listingBytes.addingReportingOverflow(added.partialValue)
            guard !added.overflow, !next.overflow, next.partialValue <= maximumListingBytes else {
                breach = .byteBudget
                break
            }
            names.append(entry.path)
            listingBytes = next.partialValue
            if entry.isDirectory { continue }
            let sum = totalUncompressed.addingReportingOverflow(entry.uncompressedSize)
            if sum.overflow {
                totalOverflowed = true
                totalUncompressed = UInt64.max
            } else {
                totalUncompressed = sum.partialValue
            }
            if entry.uncompressedSize > largestBytes {
                largestBytes = entry.uncompressedSize
                largestName = entry.path
            }
            let compressedSum = totalCompressed.addingReportingOverflow(entry.compressedSize)
            if compressedSum.overflow {
                compressedTotalOverflowed = true
                totalCompressed = UInt64.max
            } else {
                totalCompressed = compressedSum.partialValue
            }
            if entry.compressedSize > largestCompressedBytes {
                largestCompressedBytes = entry.compressedSize
                largestCompressedName = entry.path
            }
        }

        return ArchiveListing(
            names: names,
            breach: breach,
            containsSymbolicLink: false,
            containsSpecialFile: false,
            totalUncompressedBytes: totalUncompressed,
            totalOverflowed: totalOverflowed,
            largestEntryName: largestName,
            largestEntryBytes: largestBytes,
            totalCompressedBytes: totalCompressed,
            compressedTotalOverflowed: compressedTotalOverflowed,
            largestCompressedEntryName: largestCompressedName,
            largestCompressedEntryBytes: largestCompressedBytes
        )
    }

    private static func validateListing(_ listing: ArchiveListing, limits: ExtractionLimits) throws {
        switch listing.breach {
        case .entryCount:
            throw ExtractionError.entryCountExceeded(limit: limits.maxEntryCount)
        case .byteBudget:
            throw ExtractionError.archiveListingTooLarge
        case .none:
            break
        }
        if listing.largestEntryBytes > limits.maxEntryUncompressedBytes {
            throw ExtractionError.entryTooLarge(
                path: listing.largestEntryName,
                bytes: listing.largestEntryBytes,
                limit: limits.maxEntryUncompressedBytes
            )
        }
        if listing.totalOverflowed || listing.totalUncompressedBytes > limits.maxTotalUncompressedBytes {
            throw ExtractionError.totalSizeExceeded(
                bytes: listing.totalOverflowed ? UInt64.max : listing.totalUncompressedBytes,
                limit: limits.maxTotalUncompressedBytes
            )
        }
        if listing.largestCompressedEntryBytes > limits.maxEntryCompressedBytes {
            throw ExtractionError.compressedEntryTooLarge(
                path: listing.largestCompressedEntryName,
                bytes: listing.largestCompressedEntryBytes,
                limit: limits.maxEntryCompressedBytes
            )
        }
        if listing.compressedTotalOverflowed || listing.totalCompressedBytes > limits.maxTotalCompressedBytes {
            throw ExtractionError.compressedTotalSizeExceeded(
                bytes: listing.compressedTotalOverflowed ? UInt64.max : listing.totalCompressedBytes,
                limit: limits.maxTotalCompressedBytes
            )
        }
    }

    private static func openSnapshot(
        at url: URL,
        limits: ExtractionLimits,
        maximumListingBytes: Int = listingByteBudget,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> ZipArchiveReader.Snapshot {
        do {
            guard limits.maxEntryCount >= 0, maximumListingBytes >= 0 else {
                throw ExtractionError.archiveListingTooLarge
            }
            let entryOverhead = UInt64(limits.maxEntryCount).multipliedReportingOverflow(by: 256)
            let listingOverhead = UInt64(maximumListingBytes).addingReportingOverflow(1024 * 1024)
            guard !entryOverhead.overflow, !listingOverhead.overflow else {
                throw ExtractionError.archiveListingTooLarge
            }
            let structuralOverhead = entryOverhead.partialValue.addingReportingOverflow(listingOverhead.partialValue)
            let maximumArchiveBytes = limits.maxTotalCompressedBytes.addingReportingOverflow(structuralOverhead.partialValue)
            guard !structuralOverhead.overflow, !maximumArchiveBytes.overflow else {
                throw ExtractionError.archiveListingTooLarge
            }
            return try ZipArchiveReader.Snapshot(
                opening: url,
                maximumEntryCount: limits.maxEntryCount,
                maximumNameBytes: maximumListingBytes,
                maximumArchiveBytes: maximumArchiveBytes.partialValue,
                maximumPathComponents: maximumTraversalDepth,
                shouldCancel: shouldCancel
            )
        } catch ZipArchiveReader.ReaderError.entryCountExceeded {
            throw ExtractionError.entryCountExceeded(limit: limits.maxEntryCount)
        } catch ZipArchiveReader.ReaderError.listingTooLarge {
            throw ExtractionError.archiveListingTooLarge
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ExtractionError.listingFailed
        }
    }

    static func inventory(of root: URL) throws -> Inventory {
        let boundRoot = try destinationPathForBinding(root)
        let fm = FileManager.default
        let rootPrefix = boundRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: boundRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: []
        ) else {
            throw ExtractionError.enumerationFailed
        }
        var entries: [Inventory.Entry] = []
        for case let url as URL in enumerator {
            let stdPath = try destinationPathForBinding(url).path
            guard stdPath.hasPrefix(rootPrefix) else { throw ExtractionError.enumerationFailed }
            let relPath = String(stdPath.dropFirst(rootPrefix.count))
            let vals: URLResourceValues
            do {
                vals = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            } catch {
                throw ExtractionError.enumerationFailed
            }
            if vals.isSymbolicLink == true {
                throw ExtractionError.extractedSymbolicLink(relPath)
            }
            if vals.isDirectory == true { continue }
            guard vals.isRegularFile == true, let size = vals.fileSize, size >= 0 else {
                throw ExtractionError.foreignFileType(relPath)
            }
            entries.append(Inventory.Entry(relativePath: relPath, byteCount: UInt64(size)))
        }
        return Inventory(entries: entries.sorted { $0.relativePath < $1.relativePath })
    }

    private static func throwIfCancelled(_ shouldCancel: () -> Bool) throws {
        if shouldCancel() { throw CancellationError() }
    }
}
