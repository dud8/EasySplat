import CryptoKit
import Foundation

public enum PhotoSelectionStrategy: String, Codable, Sendable, Equatable {
    case visualDiversity
    case continuousEvenSpacing
    case useAll
}

public struct PhotoSelectionCandidateArtifact: Codable, Sendable, Equatable {
    public var admissionOrdinal: Int
    public var evidence: PhotoAnalysisEvidence
    public var retainedRank: Int?

    public init(
        admissionOrdinal: Int,
        evidence: PhotoAnalysisEvidence,
        retainedRank: Int?
    ) {
        self.admissionOrdinal = admissionOrdinal
        self.evidence = evidence
        self.retainedRank = retainedRank
    }
}

public struct PhotoSelectionArtifact: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let tiePolicyIdentifier = "source-sha256-final-tie-v1"

    public var schemaVersion: Int
    public var strategy: PhotoSelectionStrategy
    public var analysisRecipeVersion: Int
    public var analysisRecipeSHA256: String
    public var selectorPolicyVersion: Int
    public var selectorPolicySHA256: String
    public var inputOrdering: InputOrdering
    public var requestedPhotoSelection: PhotoSelection
    public var admissionCapacity: Int
    public var discoveredCount: Int
    public var acceptedCount: Int
    public var unreadableCount: Int
    public var exactDuplicateCount: Int
    public var companionDuplicateCount: Int
    public var candidates: [PhotoSelectionCandidateArtifact]
    public var retainedSourceSHA256s: [String]
    public var canonicalRetainedSourceSHA256s: [String]
    public var tiePolicyIdentifier: String

    public init<Candidates: Sequence>(
        strategy: PhotoSelectionStrategy,
        analysisRecipeVersion: Int,
        analysisRecipeSHA256: String,
        selectorPolicyVersion: Int,
        selectorPolicySHA256: String,
        inputOrdering: InputOrdering,
        requestedPhotoSelection: PhotoSelection,
        admissionCapacity: Int,
        discoveredCount: Int,
        acceptedCount: Int,
        unreadableCount: Int,
        exactDuplicateCount: Int,
        companionDuplicateCount: Int,
        candidates: Candidates,
        retainedSourceSHA256s: [String],
        canonicalRetainedSourceSHA256s: [String],
        tiePolicyIdentifier: String = Self.tiePolicyIdentifier
    ) where Candidates.Element == PhotoSelectionCandidateArtifact {
        schemaVersion = Self.currentSchemaVersion
        self.strategy = strategy
        self.analysisRecipeVersion = analysisRecipeVersion
        self.analysisRecipeSHA256 = analysisRecipeSHA256
        self.selectorPolicyVersion = selectorPolicyVersion
        self.selectorPolicySHA256 = selectorPolicySHA256
        self.inputOrdering = inputOrdering
        self.requestedPhotoSelection = requestedPhotoSelection
        self.admissionCapacity = admissionCapacity
        self.discoveredCount = discoveredCount
        self.acceptedCount = acceptedCount
        self.unreadableCount = unreadableCount
        self.exactDuplicateCount = exactDuplicateCount
        self.companionDuplicateCount = companionDuplicateCount
        self.candidates = candidates.sorted {
            $0.evidence.sourceSHA256 < $1.evidence.sourceSHA256
        }
        self.retainedSourceSHA256s = retainedSourceSHA256s
        self.canonicalRetainedSourceSHA256s = canonicalRetainedSourceSHA256s
        self.tiePolicyIdentifier = tiePolicyIdentifier
    }
}

struct PhotoSelectionArtifactFileEvidence: Equatable, Sendable {
    let byteCount: Int64
    let sha256: String
}

struct PhotoSelectionArtifactLeaseEvidence: Equatable, Sendable {
    let byteCount: Int64
    let sha256: String
}

enum PhotoSelectionArtifactStoreError: Error, LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case invalidArtifact
    case artifactSizeMismatch
    case artifactDigestMismatch
    case policyMismatch

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            return "Unsupported photo selection artifact schema \(version)."
        case .invalidArtifact:
            return "Photo selection artifact is incomplete or invalid."
        case .artifactSizeMismatch:
            return "Photo selection artifact no longer matches its recorded size."
        case .artifactDigestMismatch:
            return "Photo selection artifact no longer matches its digest."
        case .policyMismatch:
            return "Photo selection artifact does not match the current photo selection policy."
        }
    }
}

enum PhotoSelectionArtifactStore {
    static let maximumArtifactBytes = 64 * 1_024 * 1_024
    private static let maximumCandidateCount = 10_000
    static let projectRelativePath = "Frames/photo_selection.json"

    private struct SchemaEnvelope: Decodable {
        let schemaVersion: Int
    }

    static func save(
        _ artifact: PhotoSelectionArtifact,
        to url: URL,
        projectPaths: ProjectPaths,
        alreadyValidated: Bool = false
    ) throws -> PhotoSelectionArtifactFileEvidence {
        let data = try canonicalData(artifact, alreadyValidated: alreadyValidated)
        let reservedURL: URL
        do {
            reservedURL = try projectPaths.validateReservedProjectPath(url, relativePath: projectRelativePath)
            try projectPaths.validateRootDirectory()
        } catch {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        let fm = FileManager.default
        let framesURL = reservedURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: framesURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let vals = try framesURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard vals.isDirectory == true, vals.isSymbolicLink != true else {
                throw PhotoSelectionArtifactStoreError.invalidArtifact
            }
            if (try? fm.destinationOfSymbolicLink(atPath: reservedURL.path)) != nil {
                throw PhotoSelectionArtifactStoreError.invalidArtifact
            }
            try data.write(to: reservedURL, options: [.atomic])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reservedURL.path)
            return PhotoSelectionArtifactFileEvidence(byteCount: Int64(data.count), sha256: sha256(data))
        } catch let err as PhotoSelectionArtifactStoreError {
            throw err
        } catch {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
    }

    static func loadProjectBoundVerified(
        from url: URL,
        projectPaths: ProjectPaths,
        expectedByteCount: Int64,
        expectedSHA256: String,
        expectedAnalysisRecipeVersion: Int,
        expectedAnalysisRecipeSHA256: String,
        expectedSelectorPolicyVersion: Int,
        expectedSelectorPolicySHA256: String
    ) throws -> (
        artifact: PhotoSelectionArtifact,
        leaseEvidence: PhotoSelectionArtifactLeaseEvidence
    ) {
        guard expectedByteCount > 0,
              expectedByteCount <= Int64(maximumArtifactBytes),
              isSHA256(expectedSHA256) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        let reservedURL: URL
        do {
            reservedURL = try projectPaths.validateReservedProjectPath(url, relativePath: projectRelativePath)
        } catch {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(at: reservedURL, maximumBytes: maximumArtifactBytes)
        } catch {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        guard Int64(data.count) == expectedByteCount else {
            throw PhotoSelectionArtifactStoreError.artifactSizeMismatch
        }
        let digest = sha256(data)
        guard digest == expectedSHA256 else {
            throw PhotoSelectionArtifactStoreError.artifactDigestMismatch
        }
        let artifact = try decodeAndValidate(data)
        guard artifact.analysisRecipeVersion == expectedAnalysisRecipeVersion,
              artifact.analysisRecipeSHA256 == expectedAnalysisRecipeSHA256,
              artifact.selectorPolicyVersion == expectedSelectorPolicyVersion,
              artifact.selectorPolicySHA256 == expectedSelectorPolicySHA256 else {
            throw PhotoSelectionArtifactStoreError.policyMismatch
        }
        return (artifact, PhotoSelectionArtifactLeaseEvidence(byteCount: Int64(data.count), sha256: digest))
    }

    static func revalidateProjectBoundLeaseEvidence(
        _ expected: PhotoSelectionArtifactLeaseEvidence,
        at url: URL,
        projectPaths: ProjectPaths
    ) throws {
        guard expected.byteCount > 0,
              expected.byteCount <= Int64(maximumArtifactBytes),
              isSHA256(expected.sha256) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        let reservedURL: URL
        do {
            reservedURL = try projectPaths.validateReservedProjectPath(url, relativePath: projectRelativePath)
        } catch {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        let vals = try? reservedURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .linkCountKey])
        guard vals?.isRegularFile == true,
              vals?.isSymbolicLink != true,
              (vals?.linkCount ?? 1) == 1,
              Int64(vals?.fileSize ?? -1) == expected.byteCount else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
    }

    static func canonicalData(
        _ artifact: PhotoSelectionArtifact,
        skippingSelectorReplay: Bool = false,
        alreadyValidated: Bool = false
    ) throws -> Data {
        if !alreadyValidated {
            try validate(artifact, skippingSelectorReplay: skippingSelectorReplay)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(artifact)
        guard !data.isEmpty, data.count <= maximumArtifactBytes else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        return data
    }

    static func validate(
        _ artifact: PhotoSelectionArtifact,
        skippingSelectorReplay: Bool = false
    ) throws {
        guard artifact.schemaVersion == PhotoSelectionArtifact.currentSchemaVersion else {
            throw PhotoSelectionArtifactStoreError.unsupportedSchema(artifact.schemaVersion)
        }
        guard artifact.analysisRecipeVersion == PhotoAnalysisEvidenceBuilder.recipeVersion,
              artifact.analysisRecipeSHA256 == PhotoAnalysisEvidenceBuilder.recipeSHA256,
              artifact.selectorPolicyVersion == PhotoDiversitySelector.selectorPolicyVersion,
              artifact.selectorPolicySHA256 == PhotoDiversitySelector.selectorPolicySHA256,
              artifact.tiePolicyIdentifier == PhotoSelectionArtifact.tiePolicyIdentifier,
              artifact.discoveredCount > 0,
              artifact.acceptedCount > 0,
              artifact.acceptedCount <= maximumCandidateCount,
              artifact.unreadableCount >= 0,
              artifact.exactDuplicateCount >= 0,
              artifact.companionDuplicateCount >= 0,
              artifact.discoveredCount == artifact.acceptedCount
                + artifact.unreadableCount
                + artifact.exactDuplicateCount
                + artifact.companionDuplicateCount,
              artifact.candidates.count == artifact.acceptedCount,
              !artifact.retainedSourceSHA256s.isEmpty,
              artifact.retainedSourceSHA256s.count <= artifact.admissionCapacity,
              artifact.admissionCapacity <= artifact.acceptedCount else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }

        let sourceSHA256s = artifact.candidates.map(\.evidence.sourceSHA256)
        guard sourceSHA256s == sourceSHA256s.sorted(),
              Set(sourceSHA256s).count == sourceSHA256s.count,
              Set(artifact.candidates.map(\.admissionOrdinal)) == Set(0..<artifact.acceptedCount),
              Set(artifact.retainedSourceSHA256s).count == artifact.retainedSourceSHA256s.count,
              artifact.retainedSourceSHA256s.allSatisfy(Set(sourceSHA256s).contains),
              artifact.canonicalRetainedSourceSHA256s.count == artifact.retainedSourceSHA256s.count,
              Set(artifact.canonicalRetainedSourceSHA256s) == Set(artifact.retainedSourceSHA256s) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }

        let evidence = artifact.candidates.map(\.evidence)
        guard evidence.allSatisfy({ candidate in
            PhotoDiversitySelector.isValidEvidence(candidate)
                && candidate.analysisRecipeVersion == artifact.analysisRecipeVersion
                && candidate.analysisRecipeSHA256 == artifact.analysisRecipeSHA256
        }) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }

        let retainedRankBySHA256 = Dictionary(
            uniqueKeysWithValues: artifact.retainedSourceSHA256s.enumerated().map { ($0.element, $0.offset) }
        )
        guard artifact.candidates.allSatisfy({ candidate in
            candidate.retainedRank == retainedRankBySHA256[candidate.evidence.sourceSHA256]
        }), Set(artifact.candidates.compactMap(\.retainedRank))
                == Set(0..<artifact.retainedSourceSHA256s.count) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }

        let admissionOrder = artifact.candidates
            .sorted { $0.admissionOrdinal < $1.admissionOrdinal }
            .map(\.evidence.sourceSHA256)
        switch artifact.strategy {
        case .visualDiversity:
            guard artifact.requestedPhotoSelection == .automatic,
                  artifact.inputOrdering != .continuous,
                  artifact.retainedSourceSHA256s.count == artifact.admissionCapacity,
                  artifact.canonicalRetainedSourceSHA256s == artifact.retainedSourceSHA256s.sorted() else {
                throw PhotoSelectionArtifactStoreError.invalidArtifact
            }
            if !skippingSelectorReplay {
                let recomputed: [String]
                do {
                    recomputed = try PhotoDiversitySelector.rank(
                        evidence,
                        targetCount: artifact.admissionCapacity
                    ).map(\.sourceSHA256)
                } catch {
                    throw PhotoSelectionArtifactStoreError.invalidArtifact
                }
                guard recomputed == artifact.retainedSourceSHA256s else {
                    throw PhotoSelectionArtifactStoreError.invalidArtifact
                }
            }
        case .continuousEvenSpacing:
            let expected = evenlySpaced(admissionOrder, targetCount: artifact.admissionCapacity)
            guard artifact.requestedPhotoSelection == .automatic,
                  artifact.inputOrdering == .continuous,
                  artifact.retainedSourceSHA256s.count == artifact.admissionCapacity,
                  artifact.retainedSourceSHA256s == expected,
                  artifact.canonicalRetainedSourceSHA256s == expected else {
                throw PhotoSelectionArtifactStoreError.invalidArtifact
            }
        case .useAll:
            let expected = artifact.inputOrdering == .continuous ? admissionOrder : sourceSHA256s
            guard artifact.requestedPhotoSelection == .useAllValidPhotos,
                  artifact.admissionCapacity == artifact.acceptedCount,
                  artifact.retainedSourceSHA256s == expected,
                  artifact.canonicalRetainedSourceSHA256s == expected else {
                throw PhotoSelectionArtifactStoreError.invalidArtifact
            }
        }
    }

    static func evenlySpaced<Element>(_ items: [Element], targetCount: Int) -> [Element] {
        guard targetCount > 0, !items.isEmpty else { return [] }
        guard items.count > targetCount else { return items }
        guard targetCount > 1 else { return [items[items.count / 2]] }
        let step = Double(items.count - 1) / Double(targetCount - 1)
        return (0..<targetCount).map { index in
            items[Int((Double(index) * step).rounded())]
        }
    }

    private static func decodeAndValidate(_ data: Data) throws -> PhotoSelectionArtifact {
        guard !data.isEmpty, data.count <= maximumArtifactBytes else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        guard let envelope = try? JSONDecoder().decode(SchemaEnvelope.self, from: data) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        guard envelope.schemaVersion == PhotoSelectionArtifact.currentSchemaVersion else {
            throw PhotoSelectionArtifactStoreError.unsupportedSchema(envelope.schemaVersion)
        }
        guard let artifact = try? JSONDecoder().decode(PhotoSelectionArtifact.self, from: data) else {
            throw PhotoSelectionArtifactStoreError.invalidArtifact
        }
        try validate(artifact)
        return artifact
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }
}
