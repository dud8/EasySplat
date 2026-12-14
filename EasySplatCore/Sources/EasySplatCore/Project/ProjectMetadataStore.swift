import Darwin
import Foundation

public enum ProjectMetadataStore {
    private static let maximumMetadataBytes = 8 * 1_024 * 1_024
    private static let fileLocks = MetadataPathLocks()
    public static let supportedFormatVersion: Int = 34
    public static let acceptedFormatVersions: Set<Int> = [31, 32, 33, 34]

    private static let fieldsIntroducedInFormat32: Set<String> = [
        ProjectMetadata.CodingKeys.datasetPoseSeed.rawValue,
    ]
    private static let fieldsIntroducedInFormat33: Set<String> = [
        ProjectMetadata.CodingKeys.pendingPublicationID.rawValue,
    ]

    public enum LoadError: Error, LocalizedError {
        case unsupportedFormatVersion(Int)
        case invalidArtifactPath(field: String, path: String)
        case invalidArtifactNamespace(field: String, path: String)
        case invalidTrainingMemoryRetryBudget(Int64)
        case invalidTrainingMemoryRetrySourceBudget
        case invalidTrainingMemoryRecovery
        case invalidGeometryRecovery(String)
        case invalidResolvedRunPlan
        case invalidProjectID
        case invalidPendingPublicationID
        case malformedJSON
        case unexpectedFields

        public var errorDescription: String? {
            switch self {
            case .unsupportedFormatVersion(let version):
                let versions = ProjectMetadataStore.acceptedFormatVersions.sorted().map(String.init)
                let accepted: String
                switch versions.count {
                case 0: accepted = ""
                case 1: accepted = versions[0]
                case 2: accepted = "\(versions[0]) and \(versions[1])"
                default: accepted = "\(versions.dropLast().joined(separator: ", ")), and \(versions.last!)"
                }
                return "Project format \(version) is not supported. This version of EasySplat opens format \(accepted) projects only."
            case .invalidArtifactPath(let field, let path):
                return "Project metadata contains an invalid project-relative artifact path for \(field): \(path)"
            case .invalidArtifactNamespace(let field, let path):
                return "Project metadata stores \(field) outside its allowed project directory: \(path)"
            case .invalidTrainingMemoryRetryBudget(let bytes):
                return "Project metadata contains an invalid training memory retry budget: \(bytes) bytes."
            case .invalidTrainingMemoryRetrySourceBudget:
                return "Project metadata contains an invalid original training memory budget."
            case .invalidTrainingMemoryRecovery:
                return "Project metadata contains invalid training memory recovery."
            case .invalidGeometryRecovery(let reason):
                return "Project metadata contains invalid geometry recovery state: \(reason)"
            case .invalidResolvedRunPlan:
                return "Project metadata contains an invalid resolved run plan."
            case .invalidProjectID:
                return "Project metadata contains an invalid project identity."
            case .invalidPendingPublicationID:
                return "Project metadata contains an invalid pending publication identity."
            case .malformedJSON:
                return "Project metadata is not valid strict JSON."
            case .unexpectedFields:
                return "Project metadata contains fields outside the current project format."
            }
        }
    }

    public enum SaveError: Error, LocalizedError {
        case invalidFormatVersion(Int)
        case metadataTooLarge(maximumBytes: Int)
        case projectChanged

        public var errorDescription: String? {
            switch self {
            case .invalidFormatVersion(let version):
                return "Cannot save project format \(version)."
            case .metadataTooLarge(let maximumBytes):
                return "Project metadata exceeds the \(maximumBytes)-byte save limit."
            case .projectChanged:
                return "The project changed. Reopen it and try again."
            }
        }
    }

    // Folder imports may encounter older or newer projects that this build cannot open.
    static func recognizesProject(at url: URL) -> Bool {
        guard let data = try? BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumMetadataBytes),
              let header = try? JSONDecoder().decode(FieldEnvelope.self, from: data) else { return false }
        return header.fields.isSuperset(of: ["formatVersion", "id", "input", "viewerPreferences", "state"])
    }

    public static func load(from url: URL) throws -> ProjectMetadata {
        try fileLocks.withLock(for: url) {
            try loadWithoutLock(from: url)
        }
    }

    package static func load(fromProjectRootDescriptor projectRootDescriptor: Int32) throws -> ProjectMetadata {
        let url = try metadataURL(forProjectRootDescriptor: projectRootDescriptor)
        return try load(from: url)
    }

    public static func save(_ metadata: ProjectMetadata, to url: URL) throws {
        try fileLocks.withLock(for: url) {
            try saveWithoutLock(metadata, to: url)
        }
    }

    package static func save(_ metadata: ProjectMetadata, toProjectRootDescriptor projectRootDescriptor: Int32) throws {
        let url = try metadataURL(forProjectRootDescriptor: projectRootDescriptor)
        try save(metadata, to: url)
    }

    public static func savePreservingUserEditableFields(
        _ metadata: ProjectMetadata, to url: URL, publishedGeometryDigest: String? = nil
    ) throws {
        try fileLocks.withLock(for: url) {
            var merged = metadata
            do {
                let current = try decodeWithoutArtifactValidation(from: url)
                guard current.id == metadata.id else { throw SaveError.projectChanged }
                merged.title = current.title
                merged.notes = current.notes
                merged.viewerPreferences = current.viewerPreferences
                if let publishedGeometryDigest {
                    merged.viewerPreferences.finishRetrain(geometryDigest: publishedGeometryDigest)
                }
            } catch {
                guard BoundedFileReader.isMissingFileError(error) else { throw error }
            }
            try saveWithoutLock(merged, to: url)
        }
    }

    package static func savePreservingUserEditableFields(
        _ metadata: ProjectMetadata,
        toProjectRootDescriptor projectRootDescriptor: Int32,
        publishedGeometryDigest: String? = nil
    ) throws {
        let url = try metadataURL(forProjectRootDescriptor: projectRootDescriptor)
        try savePreservingUserEditableFields(metadata, to: url, publishedGeometryDigest: publishedGeometryDigest)
    }

    @discardableResult
    public static func update(at url: URL, _ mutation: (inout ProjectMetadata) throws -> Void) throws -> ProjectMetadata {
        try fileLocks.withLock(for: url) {
            var metadata = try loadWithoutLock(from: url)
            try mutation(&metadata)
            try saveWithoutLock(metadata, to: url)
            return metadata
        }
    }

    @discardableResult
    package static func update(
        atProjectRootDescriptor projectRootDescriptor: Int32,
        _ mutation: (inout ProjectMetadata) throws -> Void
    ) throws -> ProjectMetadata {
        let url = try metadataURL(forProjectRootDescriptor: projectRootDescriptor)
        return try update(at: url, mutation)
    }

    static func decodeValidatedMetadataSnapshot(_ data: Data, metadataURL: URL) throws -> ProjectMetadata {
        guard data.count <= maximumMetadataBytes else {
            throw SaveError.metadataTooLarge(maximumBytes: maximumMetadataBytes)
        }
        try ProjectPaths(root: metadataURL.deletingLastPathComponent()).validateRootDirectory()
        var metadata = try decodePayload(data)
        if let recovery = metadata.geometryRecovery, (try? recovery.validate()) == nil {
            metadata.geometryRecovery = nil
        }
        try validateMetadataSemantics(metadata, metadataURL: metadataURL)
        return metadata
    }
}

private extension ProjectMetadataStore {
    // Swift Codable drops unknown keys silently; envelope pass catches version and unknown fields together.
    struct FieldEnvelope: Decodable {
        let formatVersion: Int?
        let fields: Set<String>
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: FieldKey.self)
            let keys = container.allKeys
            fields = Set(keys.map(\.stringValue))
            if keys.contains(where: { $0.stringValue == ProjectMetadata.CodingKeys.formatVersion.rawValue }),
               let versionKey = FieldKey(stringValue: ProjectMetadata.CodingKeys.formatVersion.rawValue) {
                formatVersion = try container.decode(Int.self, forKey: versionKey)
            } else {
                formatVersion = nil
            }
        }
    }

    struct FieldKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    // HACK: using a Darwin.flock array as the buffer for F_GETPATH avoids raw CChar tuple wrangling in Swift
    static func metadataURL(forProjectRootDescriptor descriptor: Int32) throws -> URL {
        let storageCount = (Int(MAXPATHLEN) + MemoryLayout<Darwin.flock>.stride - 1) / MemoryLayout<Darwin.flock>.stride
        var storage = [Darwin.flock](repeating: Darwin.flock(), count: storageCount)
        let status = storage.withUnsafeMutableBufferPointer { buf in
            Darwin.fcntl(descriptor, F_GETPATH, buf.baseAddress!)
        }
        guard status == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let bytes = storage.withUnsafeBytes { Array($0.prefix(Int(MAXPATHLEN))) }
        guard let end = bytes.firstIndex(of: 0), end > 1,
              let path = String(bytes: bytes[..<end], encoding: .utf8),
              path.hasPrefix("/") else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        return ProjectPaths(root: URL(fileURLWithPath: path, isDirectory: true)).metadataURL
    }

    static func loadWithoutLock(from url: URL) throws -> ProjectMetadata {
        var metadata = try decodeWithoutArtifactValidation(from: url)
        if let recovery = metadata.geometryRecovery, (try? recovery.validate()) == nil {
            metadata.geometryRecovery = nil
        }
        try validateMetadataSemantics(metadata, metadataURL: url)
        // Older builds saved a new quality before retraining passed preflight.
        // The interrupted run still owns the saved plan and checkpoint.
        if metadata.state.stage == .sfmMapping, metadata.checkpoint?.stage == .trainSplat,
           let plan = metadata.resolvedRunPlan {
            let paths = ProjectPaths(root: url.deletingLastPathComponent())
            if let training = try? TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths),
               training.detailProfile != metadata.requestedRunOptions.detailProfile,
               training.matchesResolvedTrainingPlan(plan, metadata: metadata) {
                metadata.requestedRunOptions.detailProfile = training.detailProfile
            }
        }
        return metadata
    }

    static func decodeWithoutArtifactValidation(from url: URL) throws -> ProjectMetadata {
        try ProjectPaths(root: url.deletingLastPathComponent()).validateRootDirectory()
        let data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: maximumMetadataBytes)
        return try decodePayload(data)
    }

    static func decodePayload(_ data: Data) throws -> ProjectMetadata {
        guard !data.isEmpty else { throw LoadError.malformedJSON }
        let fieldEnvelope: FieldEnvelope
        let formatVersion: Int
        do {
            fieldEnvelope = try JSONDecoder().decode(FieldEnvelope.self, from: data)
            guard let decodedVersion = fieldEnvelope.formatVersion else {
                throw LoadError.malformedJSON
            }
            formatVersion = decodedVersion
        } catch {
            throw LoadError.malformedJSON
        }
        guard acceptedFormatVersions.contains(formatVersion) else {
            throw LoadError.unsupportedFormatVersion(formatVersion)
        }

        var allowedFields = Set(ProjectMetadata.CodingKeys.allCases.map(\.rawValue))
        if formatVersion < 32 { allowedFields.subtract(fieldsIntroducedInFormat32) }
        if formatVersion < 33 { allowedFields.subtract(fieldsIntroducedInFormat33) }
        guard fieldEnvelope.fields.isSubset(of: allowedFields) else {
            throw LoadError.unexpectedFields
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata: ProjectMetadata
        do {
            metadata = try decoder.decode(ProjectMetadata.self, from: data)
        } catch {
            throw LoadError.malformedJSON
        }
        guard metadata.formatVersion == formatVersion else {
            throw SaveError.invalidFormatVersion(metadata.formatVersion)
        }

        if formatVersion < 32 {
            let has32State = metadata.input.isDataset
                || metadata.resolvedRunPlan?.geometryBackend == .importedPoses
                || metadata.resolvedRunPlan?.datasetGeometryRoute != nil
                || metadata.geometryRecovery?.activeBackend == .importedPoses
            guard !has32State else { throw LoadError.unexpectedFields }
        }
        if formatVersion < 34,
           metadata.videoInputReceipts?.contains(where: { $0.trim != nil }) == true {
            throw LoadError.unexpectedFields
        }

        try validateRequiredIdentities(in: metadata)
        return metadata
    }

    static func saveWithoutLock(_ metadata: ProjectMetadata, to url: URL) throws {
        let data = try encodedValidatedMetadata(metadata, metadataURL: url)
        let parent = url.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".project.json.tmp.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try data.write(to: tempURL, options: [])
        _ = Darwin.chmod(tempURL.path, 0o600)
        if Darwin.rename(tempURL.path, url.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func encodedValidatedMetadata(_ metadata: ProjectMetadata, metadataURL: URL) throws -> Data {
        try ProjectPaths(root: metadataURL.deletingLastPathComponent()).validateRootDirectory()
        var persisted = metadata
        guard acceptedFormatVersions.contains(persisted.formatVersion) else {
            throw SaveError.invalidFormatVersion(persisted.formatVersion)
        }
        persisted.formatVersion = supportedFormatVersion
        try validateMetadataSemantics(persisted, metadataURL: metadataURL)
        try validateRequiredIdentities(in: persisted)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(persisted)
        guard data.count <= maximumMetadataBytes else {
            throw SaveError.metadataTooLarge(maximumBytes: maximumMetadataBytes)
        }
        return data
    }

    static func validateMetadataSemantics(_ metadata: ProjectMetadata, metadataURL: URL) throws {
        try validateArtifactPaths(in: metadata, metadataURL: metadataURL)
        let paths = ProjectPaths(root: metadataURL.deletingLastPathComponent())
        try VideoInputReceiptValidator.validateMetadata(metadata, paths: paths)
        try PhotoInputReceiptValidator.validateMetadata(metadata, paths: paths)
        try DatasetPoseSeedReceiptValidator.validateMetadata(metadata)
    }

    static func validateRequiredIdentities(in metadata: ProjectMetadata) throws {
        let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        guard metadata.id != zeroUUID else { throw LoadError.invalidProjectID }
        guard metadata.pendingPublicationID != zeroUUID else { throw LoadError.invalidPendingPublicationID }
        if metadata.pendingPublicationID != nil,
           metadata.state.stage == .done,
           metadata.state.lastError == nil,
           metadata.lastRunStartedAt == nil {
            throw LoadError.invalidPendingPublicationID
        }
    }

    static func validateArtifactPaths(in metadata: ProjectMetadata, metadataURL: URL) throws {
        let paths = ProjectPaths(root: metadataURL.deletingLastPathComponent())
        if let retryBudget = metadata.trainingMemoryRetryBudgetBytes, retryBudget <= 0 {
            throw LoadError.invalidTrainingMemoryRetryBudget(retryBudget)
        }
        if let sourceBudget = metadata.trainingMemoryRetrySourceBudgetBytes {
            guard let retryBudget = metadata.trainingMemoryRetryBudgetBytes,
                  sourceBudget > 0,
                  sourceBudget <= retryBudget else {
                throw LoadError.invalidTrainingMemoryRetrySourceBudget
            }
        }
        if let recovery = metadata.trainingMemoryRecovery, !recovery.isValid {
            throw LoadError.invalidTrainingMemoryRecovery
        }
        if let plan = metadata.resolvedRunPlan {
            do { try plan.validate() } catch { throw LoadError.invalidResolvedRunPlan }
            let requiresCrossClip = RunPlanResolver.requiresCrossClipRetrieval(
                requestedInputOrdering: metadata.requestedRunOptions.inputOrdering,
                input: metadata.input
            )
            guard plan.requiresCrossClipRetrieval == requiresCrossClip else {
                throw LoadError.invalidResolvedRunPlan
            }
        }
        if let recovery = metadata.geometryRecovery {
            do {
                try recovery.validate()
            } catch {
                throw LoadError.invalidGeometryRecovery(error.localizedDescription)
            }
        }
        var artifactPaths: [(field: String, path: String)] = []
        if let details = metadata.checkpoint?.details {
            switch details {
            case .extractFrames, .trainSplat:
                break
            case .selectFrames(let c):
                if let path = c.manifestPath {
                    artifactPaths.append(("checkpoint.selectFrames.manifestPath", path))
                }
            case .sfmFeatures(let c):
                artifactPaths.append(("checkpoint.sfmFeatures.databasePath", c.databasePath))
            case .sfmMatching(let c):
                artifactPaths.append(("checkpoint.sfmMatching.databasePath", c.databasePath))
            case .exportSplat(let c):
                artifactPaths.append(("checkpoint.exportSplat.outputPath", c.outputPath))
                artifactPaths.append(("checkpoint.exportSplat.sourcePath", c.sourcePath))
            }
        }
        for item in artifactPaths {
            do {
                _ = try paths.resolveProjectRelativePath(item.path)
            } catch {
                throw LoadError.invalidArtifactPath(field: item.field, path: item.path)
            }
            guard pathUsesAllowedNamespace(field: item.field, path: item.path) else {
                throw LoadError.invalidArtifactNamespace(field: item.field, path: item.path)
            }
        }
    }

    static func pathUsesAllowedNamespace(field: String, path: String) -> Bool {
        switch field {
        case "checkpoint.exportSplat.outputPath": path.hasPrefix("Output/")
        case "checkpoint.selectFrames.manifestPath": path.hasPrefix("Frames/")
        case "checkpoint.sfmFeatures.databasePath", "checkpoint.sfmMatching.databasePath":
            path == "SfM/colmap/database.db"
        case "checkpoint.exportSplat.sourcePath": path.hasPrefix("Training/")
        default: false
        }
    }
}

enum ProjectLockIdentity: Hashable {
    case entry(parentDevice: Int32, parentInode: UInt64, leaf: String)
    case path(String)

    // Key by parent directory (st_dev, st_ino) + volume-appropriate leaf casing so
    // atomic rename/mkdir does not split locks across inode replacements.
    static func make(for url: URL) -> Self {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        let parent = canonical.deletingLastPathComponent()
        var parentStat = stat()
        guard Darwin.lstat(parent.path, &parentStat) == 0 else {
            return .path(canonical.path)
        }
        let caseSensitive = (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        let leaf = canonical.lastPathComponent
        let normalizedLeaf = caseSensitive ? leaf : leaf.lowercased()
        return .entry(
            parentDevice: Int32(parentStat.st_dev),
            parentInode: UInt64(parentStat.st_ino),
            leaf: normalizedLeaf
        )
    }
}

private final class MetadataPathLocks: @unchecked Sendable {
    private let mapLock = NSLock()
    private var locks: [ProjectLockIdentity: (lock: NSRecursiveLock, users: Int)] = [:]

    func withLock<T>(for url: URL, body: () throws -> T) throws -> T {
        let key = ProjectLockIdentity.make(for: url)
        let lock: NSRecursiveLock = mapLock.withLock {
            var entry = locks[key] ?? (lock: NSRecursiveLock(), users: 0)
            entry.users += 1
            locks[key] = entry
            return entry.lock
        }
        lock.lock()
        defer {
            lock.unlock()
            mapLock.withLock {
                locks[key]?.users -= 1
                if locks[key]?.users == 0 { locks[key] = nil }
            }
        }
        return try body()
    }
}
