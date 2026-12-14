import CryptoKit
import Darwin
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

// Both import and replay need an immutable view of a possibly moving file.
// APFS can clone it. On other drives, hash each block as it is copied.
struct InputSnapshotCopy {
    let name: String
    let status: stat
    let sha256: String

    func matches(in directory: Int32) -> Bool {
        var current = stat()
        return fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && current.st_mode & S_IFMT == S_IFREG && current.st_nlink == 1
            && current.st_dev == status.st_dev && current.st_ino == status.st_ino
            && current.st_size == status.st_size
            && current.st_mtimespec.tv_sec == status.st_mtimespec.tv_sec
            && current.st_mtimespec.tv_nsec == status.st_mtimespec.tv_nsec
    }

    private static func openCopy(
        from input: Int32, source: stat, in directory: Int32, name: String
    ) throws -> (descriptor: Int32, cloned: Bool) {
        // APFS clones inherit the Finder lock. A staged copy must be removable
        // even when the original is immutable or only readable through an ACL.
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK)
        let canClone = source.st_flags & locks == 0 && source.st_mode & S_IRUSR != 0
        let cloned = canClone && fclonefileat(input, directory, name, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0
        if canClone && !cloned && errno != EXDEV && errno != ENOTSUP && errno != ENOSYS {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let flags = (cloned ? O_RDONLY : O_RDWR | O_CREAT | O_EXCL) | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
        let output = openat(directory, name, flags, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return (output, cloned)
    }

    static func stageFile(from source: URL, to destination: URL, size: Int64, matching sha256: String? = nil) throws {
        let file = try BoundedFileReader.openRegularFile(at: source)
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_nlink == 1,
              info.st_size == size else { throw POSIXError(.ESTALE) }
        let parent = open(destination.deletingLastPathComponent().path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(parent) }
        let name = destination.lastPathComponent
        if let sha256 {
            let copy = try make(from: file.fileDescriptor, source: info, in: parent, name: name, purpose: .photo)
            guard copy.sha256 == sha256 else { throw POSIXError(.ESTALE) }
        } else {
            // The dataset importer validates the complete tree in a separate pass.
            let (output, cloned) = try openCopy(from: file.fileDescriptor, source: info, in: parent, name: name)
            defer { Darwin.close(output) }
            guard cloned || fcopyfile(file.fileDescriptor, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0,
                  fchmod(output, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    enum Purpose { case video, photo, lease }

    static func make(
        from input: Int32, source: stat, in directory: Int32, name: String,
        purpose: Purpose, onBytes: (Int) -> Void = { _ in }
    ) throws -> Self {
        let size = source.st_size
        let (output, cloned) = try openCopy(from: input, source: source, in: directory, name: name)
        defer { Darwin.close(output) }

        var initial = stat()
        guard fstat(output, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG,
              initial.st_nlink == 1 else { throw POSIXError(.ESTALE) }
        var complete = false
        defer {
            var opened = stat(), named = stat()
            if !complete, fstat(output, &opened) == 0,
               fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
               named.st_dev == opened.st_dev, named.st_ino == opened.st_ino {
                _ = unlinkat(directory, name, 0)
            }
        }

        let file = FileHandle(fileDescriptor: output, closeOnDealloc: false)
        let reader = cloned ? file : FileHandle(fileDescriptor: input, closeOnDealloc: false)
        var hasher = SHA256()
        var remaining = size
        while true {
            try Task.checkCancellation()
            guard let chunk = try reader.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            remaining -= Int64(chunk.count)
            guard remaining >= 0 else { throw POSIXError(.ESTALE) }
            hasher.update(data: chunk)
            if !cloned { try file.write(contentsOf: chunk) }
            onBytes(chunk.count)
        }
        guard fchmod(output, purpose == .lease ? 0o400 : 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // exFAT assigns a provisional file ID until the data reaches disk.
        if purpose == .video || (purpose == .lease && !cloned), fsync(output) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard remaining == 0, fstat(output, &info) == 0, info.st_size == size else { throw POSIXError(.ESTALE) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let copy = Self(name: name, status: info, sha256: digest)
        guard copy.matches(in: directory) else { throw POSIXError(.ESTALE) }
        complete = true
        return copy
    }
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

    private let directory: Int32
    private let files: [InputSnapshotCopy]
    private let photoSelectionBinding: (url: URL, projectPaths: ProjectPaths, evidence: PhotoSelectionArtifactLeaseEvidence)?
    private let lock = NSLock()
    private var active = true

    private init(
        directoryURL: URL,
        directory: Int32,
        videos: [Snapshot],
        photos: [Snapshot],
        photoSelectionProjection: PhotoSelectionProjection?,
        receiptDigest: String,
        files: [InputSnapshotCopy],
        photoSelectionBinding: (url: URL, projectPaths: ProjectPaths, evidence: PhotoSelectionArtifactLeaseEvidence)?
    ) {
        self.directoryURL = directoryURL
        self.directory = directory
        self.videos = videos
        self.photos = photos
        self.photoSelectionProjection = photoSelectionProjection
        self.receiptDigest = receiptDigest
        self.files = files
        self.photoSelectionBinding = photoSelectionBinding
    }

    deinit { discard() }

    private static func isCurrent(_ directory: Int32, at url: URL) -> Bool {
        var opened = stat(), named = stat()
        return fstat(directory, &opened) == 0 && lstat(url.path, &named) == 0
            && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }

    func validate() throws {
        guard lock.withLock({
            active && Self.isCurrent(directory, at: directoryURL) && files.allSatisfy { $0.matches(in: directory) }
        }) else {
            throw RuntimeInputSnapshotError.leaseUnavailable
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

    func validatedSnapshots() throws -> [Snapshot] {
        try validate()
        return videos + photos
    }

    func discard() {
        let shouldDiscard = lock.withLock { () -> Bool in
            guard active else { return false }
            active = false
            return true
        }
        if shouldDiscard { Self.removeCopies(files, in: directory, at: directoryURL) }
    }

    // Finder can move or replace a project during a run. Never recurse through
    // the old path or change permissions on a replacement file.
    private static func removeCopies(_ files: [InputSnapshotCopy], in directory: Int32, at url: URL) {
        defer { Darwin.close(directory) }
        guard fchmod(directory, 0o700) == 0 else { return }
        for copy in files where copy.matches(in: directory) {
            _ = unlinkat(directory, copy.name, 0)
        }
        if isCurrent(directory, at: url), rmdir(url.path) == 0 { _ = rmdir(url.deletingLastPathComponent().path) }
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

        let directory = open(runURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw RuntimeInputSnapshotError.leaseUnavailable }
        var files: [InputSnapshotCopy] = []
        var cleanup = true
        defer { if cleanup { removeCopies(files, in: directory, at: runURL) } }

        var snapshots: [Snapshot] = []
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
            let input = open(sourceURL.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard input >= 0 else { throw RuntimeInputSnapshotError.unsafeSource(kind: binding.kind, index: binding.index) }
            defer { Darwin.close(input) }
            var source = stat()
            guard fstat(input, &source) == 0, source.st_mode & S_IFMT == S_IFREG, source.st_nlink == 1 else {
                throw RuntimeInputSnapshotError.unsafeSource(kind: binding.kind, index: binding.index)
            }
            guard source.st_size == binding.byteCount else {
                throw RuntimeInputSnapshotError.sizeMismatch(kind: binding.kind, index: binding.index)
            }

            let ext = sourceURL.pathExtension
            let leaf = ext.isEmpty
                ? "\(binding.kind.rawValue)-\(binding.index)"
                : "\(binding.kind.rawValue)-\(binding.index).\(ext)"
            let destURL = runURL.appendingPathComponent(leaf, isDirectory: false)
            let copy: InputSnapshotCopy
            do {
                copy = try InputSnapshotCopy.make(
                    from: input, source: source, in: directory, name: leaf, purpose: .lease
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch POSIXError.ESTALE {
                throw RuntimeInputSnapshotError.sourceChanged(kind: binding.kind, index: binding.index)
            } catch where (error as? POSIXError)?.code == .ENOSPC || (error as? CocoaError)?.code == .fileWriteOutOfSpace {
                throw RuntimeInputSnapshotError.insufficientCapacity(kind: binding.kind, index: binding.index)
            } catch {
                throw RuntimeInputSnapshotError.copyFailed(kind: binding.kind, index: binding.index)
            }
            files.append(copy)
            guard copy.sha256 == binding.sha256 else {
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
        _ = fchmod(directory, 0o500)

        let digest = try receiptDigest(
            bindings: bindings,
            pairingPolicy: pairingPolicy ?? metadata.resolvedRunPlan?.pairingPolicy,
            photoSelectionReceipt: metadata.photoSelectionReceipt
        )
        let lease = RuntimeInputSnapshotLease(
            directoryURL: runURL,
            directory: directory,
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
