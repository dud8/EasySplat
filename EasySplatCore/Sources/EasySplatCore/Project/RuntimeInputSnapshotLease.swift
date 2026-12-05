import CryptoKit
import Foundation

enum RuntimeInputKind: String, Equatable, Sendable {
    case video
    case photo
}

enum RuntimeInputSnapshotError: Error, Equatable, Sendable {
    case invalidMetadata
    case unsafeSource(kind: RuntimeInputKind, index: Int)
    case sizeMismatch(kind: RuntimeInputKind, index: Int)
    case digestMismatch(kind: RuntimeInputKind, index: Int)
    case sourceChanged(kind: RuntimeInputKind, index: Int)
    case leaseUnavailable
    case capacityUnavailable(kind: RuntimeInputKind, index: Int)
    case insufficientCapacity(kind: RuntimeInputKind, index: Int)
    case copyFailed(kind: RuntimeInputKind, index: Int)
}

final class RuntimeInputSnapshotLease: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        let kind: RuntimeInputKind
        let index: Int
        let url: URL
        let projectRelativePath: String
        let byteCount: Int64
        let sha256: String
        var trim: VideoInputTrim? = nil
    }

    let directoryURL: URL
    let videos: [Snapshot]
    let photos: [Snapshot]
    let photoSelectionProjection: PhotoSelectionProjection?
    let receiptDigest: String

    private static let parentLeaf = ".runtime-input-leases"
    private static let maximumInputCount = 10_064
    private static let maximumAggregateBytes: Int64 = 512 * 1_024 * 1_024 * 1_024

    private let parentURL: URL
    private let files: [(url: URL, byteCount: Int64)]
    private let photoSelectionBinding: (url: URL, projectPaths: ProjectPaths, evidence: PhotoSelectionArtifactLeaseEvidence)?
    private let lock = NSLock()
    private var active = true

    private init(
        directoryURL: URL,
        parentURL: URL,
        videos: [Snapshot],
        photos: [Snapshot],
        photoSelectionProjection: PhotoSelectionProjection?,
        receiptDigest: String,
        files: [(url: URL, byteCount: Int64)],
        photoSelectionBinding: (url: URL, projectPaths: ProjectPaths, evidence: PhotoSelectionArtifactLeaseEvidence)?
    ) {
        self.directoryURL = directoryURL
        self.parentURL = parentURL
        self.videos = videos
        self.photos = photos
        self.photoSelectionProjection = photoSelectionProjection
        self.receiptDigest = receiptDigest
        self.files = files
        self.photoSelectionBinding = photoSelectionBinding
    }

    deinit { discard() }

    func validate() throws {
        guard lock.withLock({ active }) else {
            throw RuntimeInputSnapshotError.leaseUnavailable
        }
        let fm = FileManager.default
        for entry in files {
            let vals = try? entry.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard vals?.isRegularFile == true,
                  vals?.isSymbolicLink != true,
                  Int64(vals?.fileSize ?? -1) == entry.byteCount,
                  fm.fileExists(atPath: entry.url.path) else {
                throw RuntimeInputSnapshotError.leaseUnavailable
            }
        }
        if let photoSelectionBinding {
            do {
                try PhotoSelectionArtifactStore.revalidateProjectBoundLeaseEvidence(
                    photoSelectionBinding.evidence,
                    at: photoSelectionBinding.url,
                    projectPaths: photoSelectionBinding.projectPaths
                )
            } catch {
                throw RuntimeInputSnapshotError.leaseUnavailable
            }
        }
    }

    func discard() {
        let shouldDiscard = lock.withLock { () -> Bool in
            guard active else { return false }
            active = false
            return true
        }
        guard shouldDiscard else { return }
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
        for entry in files {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: entry.url.path)
        }
        try? fm.removeItem(at: directoryURL)
        let remaining = (try? fm.contentsOfDirectory(atPath: parentURL.path)) ?? []
        if remaining.isEmpty {
            try? fm.removeItem(at: parentURL)
        }
    }

    static func prepare(
        metadata: ProjectMetadata,
        paths: ProjectPaths,
        pairingPolicy: ResolvedPairingPolicy? = nil
    ) throws -> RuntimeInputSnapshotLease {
        let loaded: (projection: PhotoSelectionProjection?, leaseEvidence: PhotoSelectionArtifactLeaseEvidence?)
        do {
            try VideoInputReceiptValidator.validateMetadata(metadata, paths: paths)
            try PhotoInputReceiptValidator.validateMetadata(metadata, paths: paths)
            loaded = try PhotoSelectionProjection.loadProjectBoundVerified(metadata: metadata, paths: paths)
        } catch {
            throw RuntimeInputSnapshotError.invalidMetadata
        }

        let bindings = videoBindings(metadata: metadata) + photoBindings(metadata: metadata)
        guard !bindings.isEmpty,
              bindings.count <= maximumInputCount,
              try aggregateByteCount(bindings) <= maximumAggregateBytes else {
            throw RuntimeInputSnapshotError.invalidMetadata
        }
        try Task.checkCancellation()
        do {
            try paths.validateRootDirectory()
        } catch {
            throw RuntimeInputSnapshotError.leaseUnavailable
        }

        let fm = FileManager.default
        let parentURL = paths.root.appendingPathComponent(parentLeaf, isDirectory: true)
        let runURL = parentURL.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let pVals = try parentURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard pVals.isDirectory == true, pVals.isSymbolicLink != true else {
                throw RuntimeInputSnapshotError.leaseUnavailable
            }
            try fm.createDirectory(at: runURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch let err as RuntimeInputSnapshotError {
            throw err
        } catch {
            throw RuntimeInputSnapshotError.leaseUnavailable
        }

        var cleanup = true
        defer {
            if cleanup {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runURL.path)
                try? fm.removeItem(at: runURL)
            }
        }

        var snapshots: [Snapshot] = []
        var files: [(url: URL, byteCount: Int64)] = []
        snapshots.reserveCapacity(bindings.count)
        files.reserveCapacity(bindings.count)

        for binding in bindings {
            try Task.checkCancellation()
            let sourceURL: URL
            do {
                sourceURL = try paths.resolveProjectRelativePath(binding.projectRelativePath)
            } catch {
                throw RuntimeInputSnapshotError.unsafeSource(kind: binding.kind, index: binding.index)
            }
            guard let vals = try? sourceURL.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .linkCountKey, .fileSizeKey,
            ]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true,
                  (vals.linkCount ?? 1) == 1 else {
                throw RuntimeInputSnapshotError.unsafeSource(kind: binding.kind, index: binding.index)
            }
            guard Int64(vals.fileSize ?? -1) == binding.byteCount else {
                throw RuntimeInputSnapshotError.sizeMismatch(kind: binding.kind, index: binding.index)
            }

            let ext = sourceURL.pathExtension
            let leaf = ext.isEmpty
                ? "\(binding.kind.rawValue)-\(binding.index)"
                : "\(binding.kind.rawValue)-\(binding.index).\(ext)"
            let destURL = runURL.appendingPathComponent(leaf, isDirectory: false)
            do {
                try fm.copyItem(at: sourceURL, to: destURL)
                try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: destURL.path)
            } catch {
                throw RuntimeInputSnapshotError.copyFailed(kind: binding.kind, index: binding.index)
            }

            let copiedSize = (try? destURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            guard copiedSize == binding.byteCount else {
                throw RuntimeInputSnapshotError.sizeMismatch(kind: binding.kind, index: binding.index)
            }
            let copiedSHA = (try? GeometryArtifactStore.sha256(of: destURL)) ?? ""
            guard copiedSHA == binding.sha256 else {
                throw RuntimeInputSnapshotError.digestMismatch(kind: binding.kind, index: binding.index)
            }

            snapshots.append(Snapshot(
                kind: binding.kind,
                index: binding.index,
                url: destURL,
                projectRelativePath: binding.projectRelativePath,
                byteCount: binding.byteCount,
                sha256: binding.sha256,
                trim: binding.trim
            ))
            files.append((destURL, binding.byteCount))
        }

        let bindingTuple = loaded.leaseEvidence.map {
            (url: paths.photoSelectionArtifactURL, projectPaths: paths, evidence: $0)
        }
        if let bindingTuple {
            do {
                try PhotoSelectionArtifactStore.revalidateProjectBoundLeaseEvidence(
                    bindingTuple.evidence,
                    at: bindingTuple.url,
                    projectPaths: bindingTuple.projectPaths
                )
            } catch {
                throw RuntimeInputSnapshotError.invalidMetadata
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: runURL.path)

        let digest = try receiptDigest(
            bindings: bindings,
            pairingPolicy: pairingPolicy ?? metadata.resolvedRunPlan?.pairingPolicy,
            photoSelectionReceipt: metadata.photoSelectionReceipt
        )
        let lease = RuntimeInputSnapshotLease(
            directoryURL: runURL,
            parentURL: parentURL,
            videos: snapshots.filter { $0.kind == .video },
            photos: snapshots.filter { $0.kind == .photo },
            photoSelectionProjection: loaded.projection,
            receiptDigest: digest,
            files: files,
            photoSelectionBinding: bindingTuple
        )
        cleanup = false
        return lease
    }

    static func receiptDigest(
        metadata: ProjectMetadata,
        pairingPolicy: ResolvedPairingPolicy? = nil
    ) throws -> String {
        let bindings = videoBindings(metadata: metadata) + photoBindings(metadata: metadata)
        guard !bindings.isEmpty,
              bindings.count <= maximumInputCount,
              try aggregateByteCount(bindings) <= maximumAggregateBytes,
              bindings.allSatisfy({ !$0.projectRelativePath.isEmpty && validSHA256($0.sha256) }) else {
            throw RuntimeInputSnapshotError.invalidMetadata
        }
        return try receiptDigest(
            bindings: bindings,
            pairingPolicy: pairingPolicy ?? metadata.resolvedRunPlan?.pairingPolicy,
            photoSelectionReceipt: metadata.photoSelectionReceipt
        )
    }

    private struct Binding {
        let kind: RuntimeInputKind
        let index: Int
        let projectRelativePath: String
        let byteCount: Int64
        let sha256: String
        let sourceSHA256: String?
        let retainedRank: Int?
        var trim: VideoInputTrim? = nil
    }

    private static func videoBindings(metadata: ProjectMetadata) -> [Binding] {
        (metadata.videoInputReceipts ?? []).enumerated().map {
            Binding(
                kind: .video,
                index: $0.offset,
                projectRelativePath: $0.element.projectRelativePath,
                byteCount: $0.element.byteCount,
                sha256: $0.element.sha256,
                sourceSHA256: nil,
                retainedRank: nil,
                trim: $0.element.trim
            )
        }
    }

    private static func photoBindings(metadata: ProjectMetadata) -> [Binding] {
        (metadata.photoInputReceipts ?? []).enumerated().map {
            Binding(
                kind: .photo,
                index: $0.offset,
                projectRelativePath: $0.element.projectRelativePath,
                byteCount: $0.element.byteCount,
                sha256: $0.element.sha256,
                sourceSHA256: $0.element.source.sha256,
                retainedRank: $0.element.retainedRank
            )
        }
    }

    private static func receiptDigest(
        bindings: [Binding],
        pairingPolicy: ResolvedPairingPolicy?,
        photoSelectionReceipt: PhotoSelectionReceipt?
    ) throws -> String {
        guard let pairingPolicy else { throw RuntimeInputSnapshotError.invalidMetadata }
        let videos = bindings.filter { $0.kind == .video }
        let videoIdentities = try VideoClipIdentityResolver.resolve(
            sourceSHA256s: videos.map(\.sha256),
            pairingPolicy: pairingPolicy
        )
        let orderedVideos = videoIdentities.map { videos[$0.sourceIndex] }
        let orderedPhotos = bindings
            .filter { $0.kind == .photo }
            .sorted {
                let left = $0.sourceSHA256 ?? ""
                let right = $1.sourceSHA256 ?? ""
                if left != right { return left < right }
                if $0.sha256 != $1.sha256 { return $0.sha256 < $1.sha256 }
                return $0.byteCount < $1.byteCount
            }
        guard orderedPhotos.allSatisfy({ binding in
            binding.sourceSHA256.map(validSHA256) == true && binding.retainedRank.map { $0 >= 0 } == true
        }), orderedPhotos.isEmpty == (photoSelectionReceipt == nil) else {
            throw RuntimeInputSnapshotError.invalidMetadata
        }
        let identityBindings = orderedVideos + orderedPhotos
        var hasher = SHA256()
        updateDigestField(Data("EasySplat runtime content receipts v3".utf8), in: &hasher)
        if let receipt = photoSelectionReceipt {
            guard receipt.schemaVersion == PhotoSelectionReceipt.currentSchemaVersion,
                  receipt.projectRelativePath == PhotoSelectionReceipt.projectRelativePath,
                  receipt.byteCount > 0,
                  receipt.byteCount <= Int64(PhotoSelectionArtifactStore.maximumArtifactBytes),
                  validSHA256(receipt.sha256),
                  receipt.artifactSchemaVersion == PhotoSelectionArtifact.currentSchemaVersion,
                  receipt.analysisRecipeVersion == PhotoAnalysisEvidenceBuilder.recipeVersion,
                  receipt.analysisRecipeSHA256 == PhotoAnalysisEvidenceBuilder.recipeSHA256,
                  receipt.selectorPolicyVersion == PhotoDiversitySelector.selectorPolicyVersion,
                  receipt.selectorPolicySHA256 == PhotoDiversitySelector.selectorPolicySHA256 else {
                throw RuntimeInputSnapshotError.invalidMetadata
            }
            updateDigestInteger(1, in: &hasher)
            updateDigestField(Data(receipt.projectRelativePath.utf8), in: &hasher)
            updateDigestInteger(UInt64(receipt.byteCount), in: &hasher)
            updateDigestField(Data(receipt.sha256.utf8), in: &hasher)
            updateDigestInteger(UInt64(receipt.artifactSchemaVersion), in: &hasher)
            updateDigestInteger(UInt64(receipt.analysisRecipeVersion), in: &hasher)
            updateDigestField(Data(receipt.analysisRecipeSHA256.utf8), in: &hasher)
            updateDigestInteger(UInt64(receipt.selectorPolicyVersion), in: &hasher)
            updateDigestField(Data(receipt.selectorPolicySHA256.utf8), in: &hasher)
        } else {
            updateDigestInteger(0, in: &hasher)
        }
        updateDigestInteger(UInt64(identityBindings.count), in: &hasher)
        for (index, binding) in identityBindings.enumerated() {
            updateDigestField(Data(binding.kind.rawValue.utf8), in: &hasher)
            updateDigestInteger(UInt64(index), in: &hasher)
            updateDigestInteger(UInt64(binding.byteCount), in: &hasher)
            updateDigestField(Data(binding.sha256.utf8), in: &hasher)
            if binding.kind == .photo,
               let sourceSHA256 = binding.sourceSHA256,
               let retainedRank = binding.retainedRank,
               retainedRank >= 0 {
                updateDigestField(Data(sourceSHA256.utf8), in: &hasher)
                updateDigestInteger(UInt64(retainedRank), in: &hasher)
            } else if binding.kind == .photo {
                throw RuntimeInputSnapshotError.invalidMetadata
            }
            if binding.kind == .video, let trim = binding.trim {
                updateDigestField(Data("trim".utf8), in: &hasher)
                updateDigestInteger(UInt64(bitPattern: trim.startTimeValue), in: &hasher)
                updateDigestInteger(UInt64(UInt32(bitPattern: trim.startTimeScale)), in: &hasher)
                updateDigestInteger(UInt64(bitPattern: trim.endTimeValue), in: &hasher)
                updateDigestInteger(UInt64(UInt32(bitPattern: trim.endTimeScale)), in: &hasher)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func aggregateByteCount(_ bindings: [Binding]) throws -> Int64 {
        var total: Int64 = 0
        for binding in bindings {
            let (next, overflow) = total.addingReportingOverflow(binding.byteCount)
            guard !overflow, next >= 0 else { throw RuntimeInputSnapshotError.invalidMetadata }
            total = next
        }
        return total
    }

    private static func validSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }

    private static func updateDigestField(_ data: Data, in hasher: inout SHA256) {
        updateDigestInteger(UInt64(data.count), in: &hasher)
        hasher.update(data: data)
    }

    private static func updateDigestInteger(_ value: UInt64, in hasher: inout SHA256) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            hasher.update(data: Data(bytes))
        }
    }
}
