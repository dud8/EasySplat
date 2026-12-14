import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct PhotoInputPreflightLimits: Equatable, Sendable {
    public var maximumPhotoCount: Int
    public var maximumTotalBytes: Int64
    public var maximumSinglePhotoBytes: Int64
    public var maximumPixelCount: Int64
    public var maximumDecodedDimension: Int
    public var maximumConcurrentAnalyses: Int
    public var maximumTraversalEntryCount: Int
    public var maximumRecursionDepth: Int
    public var minimumFreeSpaceReserveBytes: Int64

    public init(
        maximumPhotoCount: Int = 10_000,
        maximumTotalBytes: Int64 = 256 * 1_024 * 1_024 * 1_024,
        maximumSinglePhotoBytes: Int64 = 512 * 1_024 * 1_024,
        maximumPixelCount: Int64 = 250_000_000,
        maximumDecodedDimension: Int = 4_096,
        maximumConcurrentAnalyses: Int = 4,
        maximumTraversalEntryCount: Int = 50_000,
        maximumRecursionDepth: Int = 64,
        minimumFreeSpaceReserveBytes: Int64 = 1_024 * 1_024 * 1_024
    ) {
        self.maximumPhotoCount = maximumPhotoCount
        self.maximumTotalBytes = maximumTotalBytes
        self.maximumSinglePhotoBytes = min(maximumSinglePhotoBytes, maximumTotalBytes)
        self.maximumPixelCount = maximumPixelCount
        self.maximumDecodedDimension = maximumDecodedDimension
        self.maximumConcurrentAnalyses = maximumConcurrentAnalyses
        self.maximumTraversalEntryCount = maximumTraversalEntryCount
        self.maximumRecursionDepth = maximumRecursionDepth
        self.minimumFreeSpaceReserveBytes = minimumFreeSpaceReserveBytes
    }

    fileprivate var isValid: Bool {
        maximumPhotoCount > 0
            && maximumTotalBytes > 0
            && maximumSinglePhotoBytes > 0
            && maximumSinglePhotoBytes <= maximumTotalBytes
            && maximumPixelCount > 0
            && maximumDecodedDimension > 0
            && maximumDecodedDimension <= 8_192
            && maximumTraversalEntryCount >= maximumPhotoCount
            && maximumRecursionDepth > 0
            && maximumRecursionDepth <= 256
            && minimumFreeSpaceReserveBytes >= 0
    }
}

public enum PhotoInputPreflightIssue: Equatable, Sendable {
    case folderUnavailable
    case accessDenied(relativePath: String)
    case symbolicLink(relativePath: String)
    case unreadableEntry(relativePath: String)
    case sourceChanged(relativePath: String)
    case tooManyPhotos(maximum: Int)
    case totalBytesExceeded(maximum: Int64)
    case noValidPhotos
    case useAllExceedsBudget(selected: Int, maximum: Int)
    case insufficientSpace(required: Int64, available: Int64)
    case capacityUnavailable
    case traversalLimitExceeded
    case invalidLimits
    case stagingUnavailable
    case copyFailed(relativePath: String)
    case unsupportedSpherical(UnsupportedSphericalMediaIssue)
}

public struct PhotoInputPreflightFailure: Error, Equatable, Sendable {
    public let issue: PhotoInputPreflightIssue

    public init(issue: PhotoInputPreflightIssue) {
        self.issue = issue
    }
}

private func isPermissionFailure(_ error: Error) -> Bool {
    if BoundedFileReader.isPermissionError(error) { return true }
    let ns = error as NSError
    if ns.domain == NSPOSIXErrorDomain {
        return ns.code == Int(EACCES) || ns.code == Int(EPERM)
    }
    if ns.domain == NSCocoaErrorDomain {
        return ns.code == CocoaError.fileReadNoPermission.rawValue
    }
    return false
}

public final class PreparedPhotoInput: @unchecked Sendable {
    public struct Photo: Equatable, Sendable {
        public let safeDisplayName: String
        public let stagedURL: URL
        public let byteCount: Int64
        public let sha256: String
        public let pixelWidth: Int
        public let pixelHeight: Int
        public let orientation: Int
        public let typeIdentifier: String
        public let source: PhotoSourceProvenance
        public let importMode: PhotoImportMode
        public let analysisEvidence: PhotoAnalysisEvidence
        public let retainedRank: Int

        fileprivate func replacingURL(_ url: URL) -> Photo {
            Photo(
                safeDisplayName: safeDisplayName,
                stagedURL: url,
                byteCount: byteCount,
                sha256: sha256,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                orientation: orientation,
                typeIdentifier: typeIdentifier,
                source: source,
                importMode: importMode,
                analysisEvidence: analysisEvidence,
                retainedRank: retainedRank
            )
        }
    }

    public let stagingRoot: URL
    public let photos: [Photo]
    public let summary: PhotoInputPreflight
    public let selectionArtifact: PhotoSelectionArtifact
    private let stagingContainer: URL
    private let requiredFreeBytesAtAdoption: Int64
    private let lock = NSLock()
    private var state: State = .active

    private enum State {
        case active
        case adopting(moved: Bool)
        case adopted([Photo])
        case discarded
    }

    fileprivate init(
        stagingContainer: URL,
        stagingRoot: URL,
        photos: [Photo],
        summary: PhotoInputPreflight,
        selectionArtifact: PhotoSelectionArtifact,
        requiredFreeBytesAtAdoption: Int64
    ) {
        self.stagingContainer = stagingContainer
        self.stagingRoot = stagingRoot
        self.photos = photos
        self.summary = summary
        self.selectionArtifact = selectionArtifact
        self.requiredFreeBytesAtAdoption = requiredFreeBytesAtAdoption
    }

    deinit { discard() }

    public func discard() {
        let mayDiscard = lock.withLock { () -> Bool in
            guard case .active = state else { return false }
            state = .discarded
            return true
        }
        guard mayDiscard else { return }
        try? FileManager.default.removeItem(at: stagingRoot)
        // Never recursively delete the shared container. Another import may have just started.
        _ = rmdir(stagingContainer.path)
    }

    public func adopt(into destination: URL) throws -> [Photo] {
        try Task.checkCancellation()
        if let adopted = lock.withLock({ () -> [Photo]? in
            if case .adopted(let photos) = state { return photos }
            return nil
        }) {
            return adopted
        }
        let mayAdopt = lock.withLock { () -> Bool in
            guard case .active = state else { return false }
            state = .adopting(moved: false)
            return true
        }
        guard mayAdopt else { throw PhotoInputPreflightFailure(issue: .stagingUnavailable) }
        do {
            let paths = ProjectPaths(root: destination.deletingLastPathComponent().deletingLastPathComponent())
            try paths.validateRootDirectory()
            guard destination.standardizedFileURL.path == paths.importedPhotosURL.standardizedFileURL.path else {
                throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
            }
            let fm = FileManager.default
            guard fm.fileExists(atPath: stagingRoot.path),
                  (try? fm.destinationOfSymbolicLink(atPath: stagingRoot.path)) == nil,
                  !fm.fileExists(atPath: destination.path),
                  (try? fm.destinationOfSymbolicLink(atPath: destination.path)) == nil else {
                throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
            }
            try fm.createDirectory(
                at: paths.originalsURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let parentValues = try paths.originalsURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard parentValues.isDirectory == true, parentValues.isSymbolicLink != true else {
                throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
            }
            let available = try PhotoInputPreflight.defaultPhotoAvailableCapacity(at: stagingContainer)
            guard available >= requiredFreeBytesAtAdoption else {
                throw PhotoInputPreflightFailure(issue: .insufficientSpace(
                    required: requiredFreeBytesAtAdoption,
                    available: max(0, available)
                ))
            }
            try Task.checkCancellation()
            try fm.moveItem(at: stagingRoot, to: destination)
            let adopted = photos.map {
                $0.replacingURL(destination.appendingPathComponent($0.stagedURL.lastPathComponent))
            }
            lock.withLock {
                state = .adopting(moved: true)
            }
            _ = rmdir(stagingContainer.path)

            for photo in adopted {
                let values = try? photo.stagedURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
                    throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
                }
            }
            lock.withLock {
                state = .adopted(adopted)
            }
            return adopted
        } catch let failure as PhotoInputPreflightFailure {
            lock.withLock {
                if case .adopting(let moved) = state {
                    state = moved
                        ? .adopted(photos.map {
                            $0.replacingURL(destination.appendingPathComponent($0.stagedURL.lastPathComponent))
                        })
                        : .active
                }
            }
            throw failure
        } catch {
            lock.withLock {
                if case .adopting(let moved) = state {
                    state = moved
                        ? .adopted(photos.map {
                            $0.replacingURL(destination.appendingPathComponent($0.stagedURL.lastPathComponent))
                        })
                        : .active
                }
            }
            throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
        }
    }
}

extension PhotoInputPreflight {
    public static let supportedContentTypes: [UTType] = [.jpeg, .png, .heic, .heif, .tiff, .rawImage]

    public static func supportsContentType(_ type: UTType) -> Bool {
        controlledPhotoExtension(for: type.identifier) != nil || type.conforms(to: .rawImage)
    }

    private struct Source: Sendable {
        let discoveryIndex: Int
        let url: URL
        let relativePath: String
        let safeDisplayName: String
        let byteCount: Int64
        let needsExclusiveAnalysis: Bool
    }

    private struct Analyzed: Sendable {
        let source: Source
        let sha256: String
        let pixelWidth: Int
        let pixelHeight: Int
        let orientation: Int
        let typeIdentifier: String
        let controlledExtension: String
        let rawInspection: RawPhotoInspection?
        let companionEvidence: RawCompanionEvidence?
        let analysisEvidence: PhotoAnalysisEvidence

        var companionCandidate: RawCompanionCandidate? {
            guard let companionEvidence else { return nil }
            return RawCompanionCandidate(
                relativePath: source.url.standardizedFileURL.path,
                typeIdentifier: typeIdentifier,
                isRaw: rawInspection != nil,
                dimensions: RawPixelDimensions(width: pixelWidth, height: pixelHeight),
                orientation: orientation,
                evidence: companionEvidence
            )
        }

        var sourceProvenance: PhotoSourceProvenance {
            PhotoSourceProvenance(
                byteCount: source.byteCount,
                sha256: sha256,
                typeIdentifier: typeIdentifier
            )
        }
    }

    public static func prepare(
        folder: URL,
        stagingParent: URL,
        photoSelection: PhotoSelection,
        inputOrdering: InputOrdering,
        keyframeBudget: Int,
        requiredAtomicWorkspaceReserveBytes: Int64,
        limits: PhotoInputPreflightLimits = .init(),
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> PreparedPhotoInput {
        guard limits.isValid, keyframeBudget > 0, requiredAtomicWorkspaceReserveBytes >= 0 else {
            throw PhotoInputPreflightFailure(issue: .invalidLimits)
        }
        try Task.checkCancellation()
        progress(0, "Checking photos")
        let sources = try secureSources(in: folder, limits: limits)
        return try await prepareFromSecuredSources(
            sources: sources,
            stagingParent: stagingParent,
            photoSelection: photoSelection,
            inputOrdering: inputOrdering,
            keyframeBudget: keyframeBudget,
            requiredAtomicWorkspaceReserveBytes: requiredAtomicWorkspaceReserveBytes,
            limits: limits,
            progress: progress
        )
    }

    public static func prepare(
        photos: [URL],
        stagingParent: URL,
        photoSelection: PhotoSelection,
        inputOrdering: InputOrdering,
        keyframeBudget: Int,
        requiredAtomicWorkspaceReserveBytes: Int64,
        limits: PhotoInputPreflightLimits = .init(),
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> PreparedPhotoInput {
        guard limits.isValid, keyframeBudget > 0, requiredAtomicWorkspaceReserveBytes >= 0 else {
            throw PhotoInputPreflightFailure(issue: .invalidLimits)
        }
        try Task.checkCancellation()
        progress(0, "Checking photos")
        let sources = try securedSources(from: photos, limits: limits)
        return try await prepareFromSecuredSources(
            sources: sources,
            stagingParent: stagingParent,
            photoSelection: photoSelection,
            inputOrdering: inputOrdering,
            keyframeBudget: keyframeBudget,
            requiredAtomicWorkspaceReserveBytes: requiredAtomicWorkspaceReserveBytes,
            limits: limits,
            progress: progress
        )
    }

    private static func prepareFromSecuredSources(
        sources: [Source],
        stagingParent: URL,
        photoSelection: PhotoSelection,
        inputOrdering: InputOrdering,
        keyframeBudget: Int,
        requiredAtomicWorkspaceReserveBytes: Int64,
        limits: PhotoInputPreflightLimits,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> PreparedPhotoInput {
        let fm = FileManager.default
        let container = stagingParent.appendingPathComponent(".easysplat-photo-input-staging", isDirectory: true)
        let root = container.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try fm.createDirectory(at: stagingParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            if mkdir(container.path, 0o700) != 0, errno != EEXIST {
                throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
            }
            var info = stat()
            guard lstat(container.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
            }
            try PhotoStagingCleanup.cleanupStaleRuns(in: container)
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch let failure as PhotoInputPreflightFailure {
            throw failure
        } catch {
            throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
        }

        var shouldClean = true
        defer {
            if shouldClean {
                try? fm.removeItem(at: root)
            }
        }

        let rawDecoder = RawPhotoDecoder()
        var analyzed = try await analyzeSources(
            sources, limits: limits, stagingRoot: root, rawDecoder: rawDecoder, progress: progress
        )
        let unreadableCount = sources.count - analyzed.count
        var seenDigests = Set<String>()
        analyzed.removeAll { !seenDigests.insert($0.sha256).inserted }
        let exactDuplicateCount = sources.count - unreadableCount - analyzed.count

        var companionGroups: [String: [Int]] = [:]
        for (index, item) in analyzed.enumerated() {
            companionGroups[RawPhotoDecoder.companionPathKey(item.source.url.standardizedFileURL.path), default: []]
                .append(index)
        }
        var companionDrops = Set<Int>()
        for indexes in companionGroups.values where indexes.count == 2 {
            let first = indexes[0]
            let second = indexes[1]
            guard let firstCandidate = analyzed[first].companionCandidate,
                  let secondCandidate = analyzed[second].companionCandidate,
                  RawPhotoDecoder.areCompanions(firstCandidate, secondCandidate) else {
                continue
            }
            companionDrops.insert(analyzed[first].rawInspection == nil ? first : second)
        }
        let companionDuplicateCount = companionDrops.count
        if !companionDrops.isEmpty {
            analyzed = analyzed.enumerated().compactMap { companionDrops.contains($0.offset) ? nil : $0.element }
        }
        guard !analyzed.isEmpty else {
            throw PhotoInputPreflightFailure(issue: .noValidPhotos)
        }

        let ordered = inputOrdering == .continuous
            ? analyzed
            : analyzed.sorted { $0.sha256 < $1.sha256 }
        let strategy: PhotoSelectionStrategy
        let retainedInStrategyOrder: [Analyzed]
        if photoSelection == .useAllValidPhotos {
            guard ordered.count <= keyframeBudget else {
                throw PhotoInputPreflightFailure(issue: .useAllExceedsBudget(
                    selected: ordered.count,
                    maximum: keyframeBudget
                ))
            }
            strategy = .useAll
            retainedInStrategyOrder = ordered
        } else if inputOrdering == .continuous {
            strategy = .continuousEvenSpacing
            retainedInStrategyOrder = PhotoSelectionArtifactStore.evenlySpaced(ordered, targetCount: keyframeBudget)
        } else {
            strategy = .visualDiversity
            let rankedEvidence = try PhotoDiversitySelector.rank(
                ordered.map(\.analysisEvidence),
                targetCount: keyframeBudget
            )
            let analyzedBySHA256 = Dictionary(uniqueKeysWithValues: ordered.map { ($0.sha256, $0) })
            retainedInStrategyOrder = try rankedEvidence.map { evidence in
                guard let retained = analyzedBySHA256[evidence.sourceSHA256] else {
                    throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
                }
                return retained
            }
        }

        let rankBySourceSHA256 = Dictionary(
            uniqueKeysWithValues: retainedInStrategyOrder.enumerated().map { ($0.element.sha256, $0.offset) }
        )
        let selected: [(analyzed: Analyzed, retainedRank: Int)] = ordered.compactMap { item in
            rankBySourceSHA256[item.sha256].map { (item, $0) }
        }
        guard let recipe = analyzed.first?.analysisEvidence else {
            throw PhotoInputPreflightFailure(issue: .noValidPhotos)
        }
        let artifactAdmissionOrder = inputOrdering == .continuous ? analyzed : ordered
        let selectionArtifact = PhotoSelectionArtifact(
            strategy: strategy,
            analysisRecipeVersion: recipe.analysisRecipeVersion,
            analysisRecipeSHA256: recipe.analysisRecipeSHA256,
            selectorPolicyVersion: PhotoDiversitySelector.selectorPolicyVersion,
            selectorPolicySHA256: PhotoDiversitySelector.selectorPolicySHA256,
            inputOrdering: inputOrdering,
            requestedPhotoSelection: photoSelection,
            admissionCapacity: retainedInStrategyOrder.count,
            discoveredCount: sources.count,
            acceptedCount: analyzed.count,
            unreadableCount: unreadableCount,
            exactDuplicateCount: exactDuplicateCount,
            companionDuplicateCount: companionDuplicateCount,
            candidates: artifactAdmissionOrder.enumerated().map { ordinal, candidate in
                PhotoSelectionCandidateArtifact(
                    admissionOrdinal: ordinal,
                    evidence: candidate.analysisEvidence,
                    retainedRank: rankBySourceSHA256[candidate.sha256]
                )
            },
            retainedSourceSHA256s: retainedInStrategyOrder.map(\.sha256),
            canonicalRetainedSourceSHA256s: selected.map(\.analyzed.sha256)
        )
        let selectionArtifactByteCount: Int64
        do {
            selectionArtifactByteCount = Int64(try PhotoSelectionArtifactStore.canonicalData(
                selectionArtifact,
                skippingSelectorReplay: strategy == .visualDiversity
            ).count)
        } catch {
            throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
        }

        let reserve = max(limits.minimumFreeSpaceReserveBytes, requiredAtomicWorkspaceReserveBytes)
        var selectedBytes = selected.reduce(into: Int64(0)) { total, selection in
            let item = selection.analyzed
            if let inspection = item.rawInspection {
                total += rawOutputBudget(inspection: inspection, maximumDimension: limits.maximumDecodedDimension)
            } else {
                total += item.source.byteCount
            }
        }
        let maximumTransientRawBytes = selected
            .map(\.analyzed)
            .filter { $0.rawInspection != nil }
            .map { $0.source.byteCount }
            .max() ?? 0
        let (selectedWithTransientRaw, selectedOverflow) = selectedBytes.addingReportingOverflow(maximumTransientRawBytes)
        let (selectionWorkspaceBytes, selectionWorkspaceOverflow) = selectionArtifactByteCount.multipliedReportingOverflow(by: 2)
        let (selectedWithArtifact, artifactOverflow) = selectedWithTransientRaw.addingReportingOverflow(selectionWorkspaceBytes)
        selectedBytes = selectedWithArtifact
        let (required, overflow) = selectedBytes.addingReportingOverflow(reserve)
        guard !selectedOverflow, !selectionWorkspaceOverflow, !artifactOverflow, !overflow else {
            throw PhotoInputPreflightFailure(issue: .insufficientSpace(required: .max, available: 0))
        }
        let available = try defaultPhotoAvailableCapacity(at: container)
        guard available >= required else {
            throw PhotoInputPreflightFailure(issue: .insufficientSpace(
                required: required,
                available: max(0, available)
            ))
        }

        var preparedPhotos: [PreparedPhotoInput.Photo] = []
        for (index, selection) in selected.enumerated() {
            try Task.checkCancellation()
            progress(
                0.4 + 0.6 * Double(index) / Double(max(1, selected.count)),
                "Securing photo \(index + 1) of \(selected.count)"
            )
            preparedPhotos.append(try snapshot(
                selection.analyzed,
                index: index,
                retainedRank: selection.retainedRank,
                root: root,
                maximumDecodedDimension: limits.maximumDecodedDimension,
                rawDecoder: rawDecoder
            ))
        }
        shouldClean = false
        return PreparedPhotoInput(
            stagingContainer: container,
            stagingRoot: root,
            photos: preparedPhotos,
            summary: PhotoInputPreflight(
                discoveredPhotoCount: sources.count,
                validPhotoCount: analyzed.count,
                unreadablePhotoCount: unreadableCount,
                duplicatePhotoCount: exactDuplicateCount + companionDuplicateCount
            ),
            selectionArtifact: selectionArtifact,
            requiredFreeBytesAtAdoption: reserve
        )
    }

    private static func secureSources(
        in folder: URL,
        limits: PhotoInputPreflightLimits
    ) throws -> [Source] {
        guard folder.isFileURL else { throw PhotoInputPreflightFailure(issue: .folderUnavailable) }
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: folder.path)) != nil {
            throw PhotoInputPreflightFailure(issue: .folderUnavailable)
        }
        let rootVals: URLResourceValues
        do {
            rootVals = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            if isPermissionFailure(error) {
                throw PhotoInputPreflightFailure(issue: .accessDenied(relativePath: folder.lastPathComponent))
            }
            throw PhotoInputPreflightFailure(issue: .folderUnavailable)
        }
        guard rootVals.isDirectory == true, rootVals.isSymbolicLink != true else {
            throw PhotoInputPreflightFailure(issue: .folderUnavailable)
        }

        var items: [(url: URL, relativePath: String, byteCount: Int64)] = []
        var traversed = 0
        try walkDirectory(
            folder,
            prefix: "",
            depth: 0,
            limits: limits,
            traversedCount: &traversed,
            output: &items
        )
        items.sort { $0.relativePath < $1.relativePath }
        return try validateSourceCandidates(items, limits: limits)
    }

    private static func securedSources(
        from photoURLs: [URL],
        limits: PhotoInputPreflightLimits
    ) throws -> [Source] {
        let orderedURLs = photoURLs.map(\.standardizedFileURL).sorted { $0.path < $1.path }
        var items: [(url: URL, relativePath: String, byteCount: Int64)] = []
        var seenIdentities = Set<String>()

        for url in orderedURLs {
            try Task.checkCancellation()
            guard url.isFileURL else { throw PhotoInputPreflightFailure(issue: .folderUnavailable) }
            let relativePath = url.lastPathComponent
            let vals: URLResourceValues
            do {
                vals = try url.resourceValues(forKeys: [
                    .isSymbolicLinkKey, .isRegularFileKey, .linkCountKey, .fileSizeKey, .fileResourceIdentifierKey,
                ])
            } catch {
                throw PhotoInputPreflightFailure(
                    issue: isPermissionFailure(error)
                        ? .accessDenied(relativePath: relativePath)
                        : .unreadableEntry(relativePath: relativePath)
                )
            }
            if vals.isSymbolicLink == true {
                throw PhotoInputPreflightFailure(issue: .symbolicLink(relativePath: relativePath))
            }
            guard vals.isRegularFile == true, (vals.linkCount ?? 1) == 1, let size = vals.fileSize else {
                throw PhotoInputPreflightFailure(issue: .unreadableEntry(relativePath: relativePath))
            }
            if let id = vals.fileResourceIdentifier {
                let key = "\(id)"
                if !seenIdentities.insert(key).inserted { continue }
            }
            guard items.count < limits.maximumTraversalEntryCount else {
                throw PhotoInputPreflightFailure(issue: .traversalLimitExceeded)
            }
            items.append((url, relativePath, Int64(size)))
        }
        return try validateSourceCandidates(items, limits: limits)
    }

    private static func walkDirectory(
        _ directory: URL,
        prefix: String,
        depth: Int,
        limits: PhotoInputPreflightLimits,
        traversedCount: inout Int,
        output: inout [(url: URL, relativePath: String, byteCount: Int64)]
    ) throws {
        guard depth <= limits.maximumRecursionDepth else {
            throw PhotoInputPreflightFailure(issue: .traversalLimitExceeded)
        }
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .linkCountKey, .fileSizeKey],
                options: []
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            throw PhotoInputPreflightFailure(
                issue: isPermissionFailure(error)
                    ? .accessDenied(relativePath: prefix)
                    : .unreadableEntry(relativePath: prefix)
            )
        }

        var projects: [URL: Bool] = [:]
        for child in children {
            try Task.checkCancellation()
            let name = child.lastPathComponent
            traversedCount += 1
            guard traversedCount <= limits.maximumTraversalEntryCount else {
                throw PhotoInputPreflightFailure(issue: .traversalLimitExceeded)
            }
            guard !name.hasPrefix(".") else { continue }
            let relative = prefix.isEmpty ? name : "\(prefix)/\(name)"
            let vals: URLResourceValues
            do {
                vals = try child.resourceValues(forKeys: [
                    .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .linkCountKey, .fileSizeKey,
                ])
            } catch {
                throw PhotoInputPreflightFailure(
                    issue: isPermissionFailure(error)
                        ? .accessDenied(relativePath: relative)
                        : .unreadableEntry(relativePath: relative)
                )
            }
            if vals.isSymbolicLink == true {
                throw PhotoInputPreflightFailure(issue: .symbolicLink(relativePath: relative))
            }
            if isProjectArtifact(child, projects: &projects) { continue }
            if vals.isDirectory == true {
                try walkDirectory(
                    child,
                    prefix: relative,
                    depth: depth + 1,
                    limits: limits,
                    traversedCount: &traversedCount,
                    output: &output
                )
                continue
            }
            guard vals.isRegularFile == true, (vals.linkCount ?? 1) == 1, let size = vals.fileSize else {
                throw PhotoInputPreflightFailure(issue: .unreadableEntry(relativePath: relative))
            }
            output.append((child, relative, Int64(size)))
        }
    }

    private static func validateSourceCandidates(
        _ items: [(url: URL, relativePath: String, byteCount: Int64)],
        limits: PhotoInputPreflightLimits
    ) throws -> [Source] {
        var total: Int64 = 0
        var sources: [Source] = []
        for item in items {
            try Task.checkCancellation()
            let declared = UTType(filenameExtension: item.url.pathExtension)
            let isImage = declared?.conforms(to: .image) == true
            if item.byteCount < 0 || item.byteCount > limits.maximumSinglePhotoBytes {
                guard isImage else { continue }
                guard sources.count < limits.maximumPhotoCount else {
                    throw PhotoInputPreflightFailure(issue: .tooManyPhotos(maximum: limits.maximumPhotoCount))
                }
                throw PhotoInputPreflightFailure(issue: .totalBytesExceeded(maximum: limits.maximumTotalBytes))
            }
            // Only probe ambiguous names here. Analysis determines the format from
            // the same bytes it hashes, so normal camera files need just one read.
            if !isImage {
                guard try hasDefaultPhotoContentType(
                    at: item.url,
                    expectedSize: item.byteCount,
                    relativePath: item.relativePath
                ) else { continue }
            }
            guard sources.count < limits.maximumPhotoCount else {
                throw PhotoInputPreflightFailure(issue: .tooManyPhotos(maximum: limits.maximumPhotoCount))
            }
            let (next, overflow) = total.addingReportingOverflow(item.byteCount)
            guard !overflow, next <= limits.maximumTotalBytes else {
                throw PhotoInputPreflightFailure(issue: .totalBytesExceeded(maximum: limits.maximumTotalBytes))
            }
            total = next
            sources.append(Source(
                discoveryIndex: sources.count,
                url: item.url,
                relativePath: item.relativePath,
                safeDisplayName: safePhotoDisplayName(item.url.lastPathComponent, index: sources.count),
                byteCount: item.byteCount,
                needsExclusiveAnalysis: item.byteCount > 32 * 1_024 * 1_024
                    || declared.flatMap({ controlledPhotoExtension(for: $0.identifier) }) == nil
            ))
        }
        return sources
    }

    private static let rawInspectionLock = NSLock()

    private static func hasDefaultPhotoContentType(
        at url: URL,
        expectedSize: Int64,
        relativePath: String
    ) throws -> Bool {
        guard expectedSize >= 0 else {
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: relativePath))
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw PhotoInputPreflightFailure(
                issue: (errno == EACCES || errno == EPERM)
                    ? .accessDenied(relativePath: relativePath)
                    : .sourceChanged(relativePath: relativePath)
            )
        }
        defer { Darwin.close(fd) }
        var initial = stat()
        guard fstat(fd, &initial) == 0,
              (initial.st_mode & S_IFMT) == S_IFREG,
              initial.st_nlink == 1,
              initial.st_size == expectedSize else {
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: relativePath))
        }
        let source = CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        )
        var rebound = stat()
        guard lstat(url.path, &rebound) == 0, sameRegularFile(rebound, initial) else {
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: relativePath))
        }
        guard let source, CGImageSourceGetCount(source) > 0 else {
            return false
        }
        return CGImageSourceGetType(source) != nil
    }

    private static func sameRegularFile(_ lhs: stat, _ rhs: stat) -> Bool {
        (lhs.st_mode & S_IFMT) == S_IFREG
            && lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_uid == rhs.st_uid
            && lhs.st_nlink == rhs.st_nlink
            && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private static func streamSHA256(
        descriptor: Int32,
        expected: stat,
        relativePath: String
    ) throws -> String {
        var hasher = SHA256()
        var total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else {
                throw PhotoInputPreflightFailure(
                    issue: (errno == EACCES || errno == EPERM)
                        ? .accessDenied(relativePath: relativePath)
                        : .sourceChanged(relativePath: relativePath)
                )
            }
            if count == 0 { break }
            total += Int64(count)
            guard total <= expected.st_size else {
                throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: relativePath))
            }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
        }
        var final = stat()
        guard total == expected.st_size,
              fstat(descriptor, &final) == 0,
              sameRegularFile(final, expected) else {
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: relativePath))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func analyzeSources(
        _ sources: [Source], limits: PhotoInputPreflightLimits, stagingRoot: URL,
        rawDecoder: RawPhotoDecoder, progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [Analyzed] {
        // Keep the first copy of a duplicate and preserve continuous capture order
        // independently of when the image decoders finish.
        var results = [Analyzed?](repeating: nil, count: sources.count)
        let memoryCap = ProcessInfo.processInfo.physicalMemory <= 16 * 1_024 * 1_024 * 1_024 ? 2 : 4
        let concurrency = min(memoryCap, max(1, limits.maximumConcurrentAnalyses))
        try await withThrowingTaskGroup(of: Analyzed?.self) { group in
            var next = 0
            var completed = 0
            while completed < sources.count {
                try Task.checkCancellation()
                progress(0.4 * Double(completed) / Double(sources.count), "Checking photo \(completed + 1) of \(sources.count)")
                while next < sources.count, next - completed < concurrency {
                    let source = sources[next]
                    let exclusive = source.needsExclusiveAnalysis
                    if exclusive, next != completed { break }
                    group.addTask {
                        try Task.checkCancellation()
                        return try autoreleasepool {
                            try analyze(
                                source, maximumPixelCount: limits.maximumPixelCount,
                                maximumDecodedDimension: limits.maximumDecodedDimension,
                                stagingRoot: stagingRoot, minimumReserve: limits.minimumFreeSpaceReserveBytes,
                                rawDecoder: rawDecoder
                            )
                        }
                    }
                    next += 1
                    if exclusive { break }
                }
                guard let result = try await group.next() else { throw CancellationError() }
                if let result { results[result.source.discoveryIndex] = result }
                completed += 1
            }
        }
        return results.compactMap { $0 }
    }

    private static func analyze(
        _ source: Source,
        maximumPixelCount: Int64,
        maximumDecodedDimension: Int,
        stagingRoot: URL,
        minimumReserve: Int64,
        rawDecoder: any RawPhotoDecoding
    ) throws -> Analyzed? {
        guard source.byteCount > 0 else { return nil }
        let fd = Darwin.open(source.url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw PhotoInputPreflightFailure(
                issue: (errno == EACCES || errno == EPERM)
                    ? .accessDenied(relativePath: source.safeDisplayName)
                    : .sourceChanged(relativePath: source.safeDisplayName)
            )
        }
        defer { Darwin.close(fd) }
        var initial = stat()
        guard fstat(fd, &initial) == 0,
              (initial.st_mode & S_IFMT) == S_IFREG,
              initial.st_nlink == 1,
              initial.st_size == source.byteCount else {
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
        }
        let imageSource = CGImageSourceCreateWithURL(
            source.url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        )
        let detectedType = imageSource.flatMap { CGImageSourceGetCount($0) > 0 ? CGImageSourceGetType($0) as String? : nil }
        guard let type = detectedType ?? rawHintedPhotoContentType(at: source.url, declaredFilename: source.url.lastPathComponent) else {
            var rebound = stat()
            guard lstat(source.url.path, &rebound) == 0, sameRegularFile(rebound, initial) else {
                throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
            }
            return nil
        }
        let controlledExtension = controlledPhotoExtension(for: type)
        let rawContentType = controlledExtension == nil ? UTType(type) : nil
        guard controlledExtension != nil || rawContentType?.conforms(to: .rawImage) == true else {
            var rebound = stat()
            guard lstat(source.url.path, &rebound) == 0, sameRegularFile(rebound, initial) else {
                throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
            }
            return nil
        }

        let analysisProxyDimension = min(maximumDecodedDimension, 256)
        if rawContentType?.conforms(to: .rawImage) == true {
            try Task.checkCancellation()
            rawInspectionLock.lock()
            defer { rawInspectionLock.unlock() }
            try Task.checkCancellation()
            let proxyBudget = rawProxyBudget(sourceBytes: source.byteCount, maximumDimension: analysisProxyDimension)
            let available = try defaultPhotoAvailableCapacity(at: stagingRoot)
            let (required, overflow) = proxyBudget.addingReportingOverflow(minimumReserve)
            guard !overflow, available >= required else {
                throw PhotoInputPreflightFailure(issue: .insufficientSpace(
                    required: overflow ? .max : required,
                    available: max(0, available)
                ))
            }
            let parentFd = Darwin.open(stagingRoot.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard parentFd >= 0 else {
                throw PhotoInputPreflightFailure(issue: .stagingUnavailable)
            }
            defer { Darwin.close(parentFd) }
            let stagedName = ".raw-analysis-\(UUID().uuidString.lowercased())"
            let staged = stagingRoot.appendingPathComponent(stagedName)
            let stagedCopy: InputSnapshotCopy
            do {
                stagedCopy = try InputSnapshotCopy.make(
                    from: fd,
                    source: initial,
                    in: parentFd,
                    name: stagedName,
                    purpose: .photo
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw PhotoInputPreflightFailure(
                    issue: isPermissionFailure(error)
                        ? .accessDenied(relativePath: source.safeDisplayName)
                        : .sourceChanged(relativePath: source.safeDisplayName)
                )
            }
            defer { try? FileManager.default.removeItem(at: staged) }
            var afterCopy = stat()
            guard fstat(fd, &afterCopy) == 0, sameRegularFile(afterCopy, initial) else {
                throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
            }
            let stagedImageSource = CGImageSourceCreateWithURL(
                staged as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            )
            if let stagedImageSource, CGImageSourceGetCount(stagedImageSource) > 0,
               let projectionTag = NativeProjectionMetadataProbe.tag(inImageSource: stagedImageSource) {
                throw PhotoInputPreflightFailure(issue: .unsupportedSpherical(.init(tag: projectionTag)))
            }

            let inspection: RawPhotoInspection
            do {
                inspection = try rawDecoder.inspect(stagedSource: staged, maximumProxyDimension: analysisProxyDimension)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
            guard inspection.nativeDimensions.width > 0,
                  inspection.nativeDimensions.height > 0,
                  Int64(inspection.nativeDimensions.width) <= maximumPixelCount / Int64(inspection.nativeDimensions.height),
                  (1...8).contains(inspection.sourceOrientation) else {
                return nil
            }
            return Analyzed(
                source: source,
                sha256: stagedCopy.sha256,
                pixelWidth: inspection.nativeDimensions.width,
                pixelHeight: inspection.nativeDimensions.height,
                orientation: inspection.sourceOrientation,
                typeIdentifier: type,
                controlledExtension: "png",
                rawInspection: inspection,
                companionEvidence: inspection.companionEvidence,
                analysisEvidence: inspection.analysisMeasurements.evidence(sourceSHA256: stagedCopy.sha256)
            )
        }

        if let imageSource, CGImageSourceGetCount(imageSource) > 0,
           let projectionTag = NativeProjectionMetadataProbe.tag(inImageSource: imageSource) {
            throw PhotoInputPreflightFailure(issue: .unsupportedSpherical(.init(tag: projectionTag)))
        }
        let sourceSHA256 = try streamSHA256(
            descriptor: fd,
            expected: initial,
            relativePath: source.safeDisplayName
        )

        guard let controlledExtension,
              let imageSource,
              hasSinglePhotoIfTIFF(imageSource, url: source.url),
              let properties = CGImageSourceCopyPropertiesAtIndex(
                imageSource, CGImageSourceGetPrimaryImageIndex(imageSource), nil
              ) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.intValue > 0,
              height.intValue > 0,
              Int64(width.intValue) <= maximumPixelCount / Int64(height.intValue),
              let thumbnail = SDRImageDecoder.createOrientedThumbnail(
                source: imageSource,
                properties: properties,
                maximumPixelDimension: analysisProxyDimension
              ),
              let analysisEvidence = try? PhotoAnalysisEvidenceBuilder.build(
                sourceSHA256: sourceSHA256,
                orientedImage: thumbnail
              ) else {
            var rebound = stat()
            guard lstat(source.url.path, &rebound) == 0, sameRegularFile(rebound, initial) else {
                throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
            }
            return nil
        }
        var rebound = stat()
        guard lstat(source.url.path, &rebound) == 0, sameRegularFile(rebound, initial) else {
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        guard (1...8).contains(orientation) else { return nil }
        return Analyzed(
            source: source,
            sha256: sourceSHA256,
            pixelWidth: width.intValue,
            pixelHeight: height.intValue,
            orientation: orientation,
            typeIdentifier: type,
            controlledExtension: controlledExtension,
            rawInspection: nil,
            companionEvidence: RawPhotoDecoder.companionEvidence(properties: properties),
            analysisEvidence: analysisEvidence
        )
    }

    private static func snapshot(
        _ analyzed: Analyzed,
        index: Int,
        retainedRank: Int,
        root: URL,
        maximumDecodedDimension: Int,
        rawDecoder: any RawPhotoDecoding
    ) throws -> PreparedPhotoInput.Photo {
        if analyzed.rawInspection != nil {
            return try developRaw(
                analyzed,
                index: index,
                retainedRank: retainedRank,
                root: root,
                maximumDecodedDimension: maximumDecodedDimension,
                rawDecoder: rawDecoder
            )
        }
        let source = analyzed.source
        let destination = root.appendingPathComponent(String(format: "photo-%04d.%@", index, analyzed.controlledExtension))
        let fm = FileManager.default
        do {
            try InputSnapshotCopy.stageFile(from: source.url, to: destination, size: source.byteCount, matching: analyzed.sha256)
            return PreparedPhotoInput.Photo(
                safeDisplayName: source.safeDisplayName,
                stagedURL: destination,
                byteCount: source.byteCount,
                sha256: analyzed.sha256,
                pixelWidth: analyzed.pixelWidth,
                pixelHeight: analyzed.pixelHeight,
                orientation: analyzed.orientation,
                typeIdentifier: analyzed.typeIdentifier,
                source: analyzed.sourceProvenance,
                importMode: .unchanged,
                analysisEvidence: analyzed.analysisEvidence,
                retainedRank: retainedRank
            )
        } catch is CancellationError {
            try? fm.removeItem(at: destination)
            throw CancellationError()
        } catch let failure as PhotoInputPreflightFailure {
            try? fm.removeItem(at: destination)
            throw failure
        } catch {
            try? fm.removeItem(at: destination)
            throw PhotoInputPreflightFailure(issue: .copyFailed(relativePath: source.relativePath))
        }
    }

    private static func developRaw(
        _ analyzed: Analyzed,
        index: Int,
        retainedRank: Int,
        root: URL,
        maximumDecodedDimension: Int,
        rawDecoder: any RawPhotoDecoding
    ) throws -> PreparedPhotoInput.Photo {
        let source = analyzed.source
        let fm = FileManager.default
        let stagedRaw = root.appendingPathComponent(".raw-development-\(UUID().uuidString.lowercased())")
        let destination = root.appendingPathComponent(String(format: "photo-%04d.png", index))
        do {
            try InputSnapshotCopy.stageFile(from: source.url, to: stagedRaw, size: source.byteCount, matching: analyzed.sha256)
        } catch is CancellationError {
            try? fm.removeItem(at: stagedRaw)
            throw CancellationError()
        } catch {
            try? fm.removeItem(at: stagedRaw)
            throw PhotoInputPreflightFailure(issue: .sourceChanged(relativePath: source.safeDisplayName))
        }
        defer { try? fm.removeItem(at: stagedRaw) }

        let development: RawPhotoDevelopment
        do {
            development = try rawDecoder.develop(
                stagedSource: stagedRaw,
                destination: destination,
                maximumPixelDimension: maximumDecodedDimension
            )
            let validated = try RawPhotoDecoder.validateControlledOutput(
                at: destination,
                expectedMaximumPixelDimension: maximumDecodedDimension
            )
            guard validated == development.controlledDimensions,
                  development.evidence.decoderIdentifier == RawPhotoDecoder.decoderIdentifier,
                  development.evidence.settings == .production(maximumPixelDimension: maximumDecodedDimension),
                  development.evidence.sourceOrientation == analyzed.orientation else {
                throw RawPhotoDecodingError.invalidControlledOutput
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let sha = try GeometryArtifactStore.sha256(of: destination)
            let size = (try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            guard size > 0 else { throw RawPhotoDecodingError.invalidControlledOutput }
            return PreparedPhotoInput.Photo(
                safeDisplayName: source.safeDisplayName,
                stagedURL: destination,
                byteCount: size,
                sha256: sha,
                pixelWidth: development.controlledDimensions.width,
                pixelHeight: development.controlledDimensions.height,
                orientation: 1,
                typeIdentifier: UTType.png.identifier,
                source: analyzed.sourceProvenance,
                importMode: .rawDevelopment(development.evidence),
                analysisEvidence: analyzed.analysisEvidence,
                retainedRank: retainedRank
            )
        } catch is CancellationError {
            try? fm.removeItem(at: destination)
            throw CancellationError()
        } catch {
            try? fm.removeItem(at: destination)
            throw PhotoInputPreflightFailure(issue: .copyFailed(relativePath: source.safeDisplayName))
        }
    }

    private static func rawProxyBudget(sourceBytes: Int64, maximumDimension: Int) -> Int64 {
        let clamped = Int64(max(1, maximumDimension))
        return max(sourceBytes, clamped * clamped * 4)
    }

    private static func rawOutputBudget(inspection: RawPhotoInspection, maximumDimension: Int) -> Int64 {
        let longest = max(inspection.nativeDimensions.width, inspection.nativeDimensions.height)
        let scale = longest > maximumDimension ? Double(maximumDimension) / Double(longest) : 1
        let width = Int64(max(1, Int((Double(inspection.nativeDimensions.width) * scale).rounded())))
        let height = Int64(max(1, Int((Double(inspection.nativeDimensions.height) * scale).rounded())))
        return width * height * 4
    }

    static func defaultPhotoAvailableCapacity(at url: URL) throws -> Int64 {
        do {
            return try ProjectPaths.availableCapacity(at: url)
        } catch {
            throw PhotoInputPreflightFailure(issue: .capacityUnavailable)
        }
    }

    private static func safePhotoDisplayName(_ value: String, index: Int) -> String {
        let cleaned = value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
                && !CharacterSet.illegalCharacters.contains($0)
                && $0.properties.generalCategory != .format
        }
        let bounded = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = String(bounded.prefix(96)).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? "Photo \(index + 1)" : prefix
    }

    // Some RAW containers expose a TIFF preview when the camera is unsupported.
    static func hasSinglePhotoIfTIFF(_ source: CGImageSource, url: URL) -> Bool {
        guard CGImageSourceGetType(source) as String? == UTType.tiff.identifier else { return true }
        return CGImageSourceGetCount(source) == 1
            && UTType(filenameExtension: url.pathExtension)?.conforms(to: .rawImage) != true
    }

    static func controlledPhotoExtension(for typeIdentifier: String) -> String? {
        switch typeIdentifier {
        case "public.jpeg": return "jpg"
        case "public.png": return "png"
        case "public.heic": return "heic"
        case "public.heif": return "heif"
        case "public.tiff": return "tiff"
        default: return nil
        }
    }

    private static func rawHintedPhotoContentType(at url: URL, declaredFilename: String) -> String? {
        let pathExtension = (declaredFilename as NSString).pathExtension
        guard let declaredType = UTType(filenameExtension: pathExtension),
              declaredType.conforms(to: .rawImage) else {
            return nil
        }
        let options = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceTypeIdentifierHint: declaredType.identifier,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetCount(source) > 0,
              let typeIdentifier = CGImageSourceGetType(source) as String?,
              UTType(typeIdentifier)?.conforms(to: .rawImage) == true else {
            return nil
        }
        return typeIdentifier
    }
}
