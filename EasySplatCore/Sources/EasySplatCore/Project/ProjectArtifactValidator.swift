import CryptoKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import SplatIO
import UniformTypeIdentifiers

private final class ViewerPlyCompatibilityProbe: SplatSceneReaderDelegate {
    enum State {
        case reading
        case finished
        case failed(Error?)
    }

    private(set) var state: State = .reading
    func didStartReading(withPointCount pointCount: UInt32) {}
    func didRead(points: [SplatScenePoint]) {}
    func didFinishReading() {
        if case .reading = state { state = .finished }
    }
    func didFailReading(withError error: Error?) {
        state = .failed(error)
    }
}

private final class PlyReadCursor {
    let byteCount: Int64
    private let readAt: (UnsafeMutableRawPointer?, Int, off_t) -> Int
    private let asciiBodyStart: Int64?
    private let maxASCIIRowBytes: Int
    private var offset: Int64 = 0
    private var asciiRowBytes = 0
    private var hasher = SHA256()

    init(
        byteCount: Int64, asciiBodyStart: Int64?, maxASCIIRowBytes: Int,
        readAt: @escaping (UnsafeMutableRawPointer?, Int, off_t) -> Int
    ) {
        self.byteCount = byteCount
        self.asciiBodyStart = asciiBodyStart
        self.maxASCIIRowBytes = maxASCIIRowBytes
        self.readAt = readAt
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>, maximumLength: Int) -> Int {
        guard maximumLength > 0, offset < byteCount else { return 0 }
        let requested = min(maximumLength, Int(byteCount - offset))
        var count: Int
        repeat { count = readAt(buffer, requested, offset) } while count < 0 && errno == EINTR
        guard count > 0, count <= requested else { return -1 }
        if let asciiBodyStart {
            let start = min(count, max(0, Int(asciiBodyStart - offset)))
            for i in start..<count {
                if buffer[i] == 10 || buffer[i] == 13 {
                    asciiRowBytes = 0
                } else {
                    asciiRowBytes += 1
                    if asciiRowBytes > maxASCIIRowBytes {
                        errno = EFBIG
                        return -1
                    }
                }
            }
        }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
        offset += Int64(count)
        return count
    }

    // The PLY reader may stop at the last vertex. The receipt covers every byte.
    func finishDigest(label: String, shouldCancel: () -> Bool) throws -> String {
        if offset < byteCount {
            var buffer = [UInt8](repeating: 0, count: min(1 << 20, Int(byteCount - offset)))
            while offset < byteCount {
                if shouldCancel() { throw CancellationError() }
                let count = buffer.withUnsafeMutableBufferPointer { read($0.baseAddress!, maximumLength: $0.count) }
                guard count > 0 else { throw ProjectArtifactError.invalidOutput(label) }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public enum ProjectArtifactStatus: Equatable, Sendable {
    case valid
    case missing
    case corrupt(reason: String)
}

public enum ProjectArtifactValidationDepth: Sendable {
    case quick
    case full
}

public struct PlyHeaderInfo: Sendable, Equatable {
    public var vertexCount: Int
    public var format: String

    public init(vertexCount: Int, format: String) {
        self.vertexCount = vertexCount
        self.format = format
    }
}

public struct ValidatedPlyArtifactEvidence: Sendable, Equatable {
    public let byteCount: UInt64
    public let vertexCount: Int
    public let format: String
    public let sha256: String
    public let sceneBounds: SplatSceneBounds

    public init(byteCount: UInt64, vertexCount: Int, format: String, sha256: String, sceneBounds: SplatSceneBounds) {
        self.byteCount = byteCount
        self.vertexCount = vertexCount
        self.format = format
        self.sha256 = sha256
        self.sceneBounds = sceneBounds
    }
}

public struct ExpectedPlyArtifactIdentity: Sendable, Equatable {
    public let byteCount: UInt64
    public let vertexCount: Int
    public let sha256: String

    public init(byteCount: UInt64, vertexCount: Int, sha256: String) {
        self.byteCount = byteCount
        self.vertexCount = vertexCount
        self.sha256 = sha256
    }
}

public typealias UserSelectedPlyDestinationExpectation = UserSelectedExportDestination

public struct UserSelectedExportDestination: Sendable, Equatable {
    private let url: URL
    private let identity: PublishedResolverFileIdentity?

    package static func capture(at destination: URL) throws -> Self {
        let url = destination.standardizedFileURL
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return Self(url: url, identity: nil) }
            throw ProjectArtifactError.publicationFailed(url.lastPathComponent)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw ProjectArtifactError.publicationConflict(url.lastPathComponent)
        }
        return Self(url: url, identity: PublishedResolverFileIdentity(info))
    }

    // A save panel grant may cover only the chosen file. Stage on its volume
    // and finish all expensive, cancellable work before checking for a conflict.
    package func publish<Value>(
        _ source: URL, to destination: URL, fileManager: FileManager = .default,
        validating validate: (URL) throws -> Value
    ) throws -> Value {
        guard url == destination.standardizedFileURL else {
            throw ProjectArtifactError.publicationConflict(destination.lastPathComponent)
        }
        try Task.checkCancellation()
        let staging: URL
        do {
            staging = try fileManager.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true
            )
        } catch {
            throw ProjectArtifactError.publicationFailed(url.lastPathComponent)
        }
        defer { try? fileManager.removeItem(at: staging) }
        let candidate = staging.appendingPathComponent(url.lastPathComponent)
        do {
            try fileManager.copyItem(at: source, to: candidate)
        } catch {
            throw ProjectArtifactError.publicationFailed(url.lastPathComponent)
        }
        let value = try validate(candidate)
        try Task.checkCancellation()
        guard try Self.capture(at: url) == self else {
            throw ProjectArtifactError.publicationConflict(url.lastPathComponent)
        }
        do {
            if identity != nil {
                _ = try fileManager.replaceItemAt(url, withItemAt: candidate)
            } else {
                try fileManager.moveItem(at: candidate, to: url)
            }
        } catch CocoaError.fileWriteFileExists {
            throw ProjectArtifactError.publicationConflict(url.lastPathComponent)
        } catch {
            throw ProjectArtifactError.publicationFailed(url.lastPathComponent)
        }
        return value
    }
}

public struct FinishedProjectValidationContext: Sendable {
    public let hardwareProfile: HardwareProfile
    public init(hardwareProfile: HardwareProfile) { self.hardwareProfile = hardwareProfile }
    public static func currentReleaseHost() -> Self { Self(hardwareProfile: .detect()) }
}

public enum FinishedProjectExpectedInput: Sendable, Equatable {
    case videoFiles([URL])
    case photoFolder(URL)
    case mixed(videoFiles: [URL], photoFolder: URL)
}

public struct FinishedProjectExpectedInputContinuitySnapshot: Sendable, Equatable {
    private let fingerprint: String
    fileprivate init(fingerprint: String) { self.fingerprint = fingerprint }
}

public struct FinishedProjectArtifactEvidence: Sendable {
    public let metadata: ProjectMetadata
    public let input: InputSpec
    public let requestedRunOptions: RequestedRunOptions
    public let resolvedRunPlan: ResolvedRunPlan
    public let toolchainRequest: ToolchainCapabilityRequest
    public let geometryArtifact: GeometryArtifact
    public let trainingArtifact: TrainingArtifact
    public let outputURL: URL
    public let outputEvidence: ValidatedPlyArtifactEvidence

    public init(
        metadata: ProjectMetadata,
        input: InputSpec,
        requestedRunOptions: RequestedRunOptions,
        resolvedRunPlan: ResolvedRunPlan,
        toolchainRequest: ToolchainCapabilityRequest,
        geometryArtifact: GeometryArtifact,
        trainingArtifact: TrainingArtifact,
        outputURL: URL,
        outputEvidence: ValidatedPlyArtifactEvidence
    ) {
        self.metadata = metadata
        self.input = input
        self.requestedRunOptions = requestedRunOptions
        self.resolvedRunPlan = resolvedRunPlan
        self.toolchainRequest = toolchainRequest
        self.geometryArtifact = geometryArtifact
        self.trainingArtifact = trainingArtifact
        self.outputURL = outputURL
        self.outputEvidence = outputEvidence
    }
}

public enum FinishedProjectArtifactValidationError: Error, LocalizedError, Equatable {
    case invalidProject(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProject(let reason):
            return "Finished project validation failed: \(reason)"
        }
    }
}

public enum PlyPublicationDestination: Sendable, Equatable {
    case projectOwned
    case userSelected
}

public enum ProjectArtifactError: Error, LocalizedError, Equatable, Sendable {
    case invalidOutput(String)
    case publicationFailed(String)
    case publicationConflict(String)
    case publicationConflictPreservingPrevious(String, String)
    case publicationConflictPreservingFiles(String, [String])

    public var errorDescription: String? {
        switch self {
        case .invalidOutput(let path):
            return "Invalid project output: \(path)"
        case .publicationFailed(let path):
            return "Could not publish the selected destination: \(path)"
        case .publicationConflict(let path):
            return "The destination changed while EasySplat was publishing: \(path)"
        case .publicationConflictPreservingPrevious(let path, let recoveredPath):
            return "The destination changed while EasySplat was publishing: \(path). The prior file was preserved as \(recoveredPath)."
        case .publicationConflictPreservingFiles(let path, let recoveredPaths):
            return "The destination changed while EasySplat was publishing: \(path). Displaced files were preserved as \(recoveredPaths.joined(separator: ", "))."
        }
    }
}

public enum ProjectArtifactValidator {
    private static let maxHeaderBytes = 64 * 1024
    private static let maxAsciiVertexRowBytes = 1024 * 1024

    public static func captureExpectedInputSnapshot(
        _ expectedInput: FinishedProjectExpectedInput
    ) throws -> FinishedProjectExpectedInputContinuitySnapshot {
        expectedInputContinuitySnapshot(try canonicalExpectedInput(expectedInput))
    }

    public static func readPlyHeader(at url: URL) -> PlyHeaderInfo? {
        guard let handle = try? BoundedFileReader.openRegularFile(at: url) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxHeaderBytes)) ?? Data()
        return plyHeaderInfo(in: data)
    }

    public static func resolveValidatedOutputPly(paths: ProjectPaths, relativePath: String) throws -> URL {
        let url = try paths.resolveProjectRelativePath(relativePath)
        guard validatePlyFile(at: url) == .valid else {
            throw ProjectArtifactError.invalidOutput(relativePath)
        }
        return url
    }

    public static func validatedPlyEvidence(at url: URL) throws -> ValidatedPlyArtifactEvidence {
        try validatedPlyEvidence(at: url, shouldCancel: { false }, reusesMeasurement: false)
    }

    static func validatedPlyEvidence(
        at url: URL,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> ValidatedPlyArtifactEvidence {
        try validatedPlyEvidence(at: url, shouldCancel: shouldCancel, reusesMeasurement: false)
    }

    package static func validatedPlyEvidence(
        descriptor: Int32,
        label: String,
        beforeBoundsMeasurement: () throws -> Void = {},
        readAt: @escaping (Int32, UnsafeMutableRawPointer?, Int, off_t) -> Int = { Darwin.pread($0, $1, $2, $3) },
        shouldCancel: @escaping @Sendable () -> Bool = { false },
        reusesMeasurement: Bool = false
    ) throws -> ValidatedPlyArtifactEvidence {
        if shouldCancel() { throw CancellationError() }
        var st = stat()
        guard Darwin.fstat(descriptor, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_size > 0 else {
            throw ProjectArtifactError.invalidOutput(label)
        }
        let headerLen = min(maxHeaderBytes, Int(st.st_size))
        var headerBuf = Data(count: headerLen)
        var hdrRead = 0
        while hdrRead < headerLen {
            let n = headerBuf.withUnsafeMutableBytes { buf in
                readAt(descriptor, buf.baseAddress!.advanced(by: hdrRead), headerLen - hdrRead, off_t(hdrRead))
            }
            if n < 0 && errno == EINTR { continue }
            guard n > 0, n <= headerLen - hdrRead else { throw ProjectArtifactError.invalidOutput(label) }
            hdrRead += n
        }
        headerBuf.count = hdrRead
        guard let header = validatedArtifactPlyHeader(in: headerBuf),
              header.info.vertexCount <= (Int(st.st_size) - header.bodyStart) / header.minimumRowBytes else {
            throw ProjectArtifactError.invalidOutput(label)
        }

        func cursor() -> PlyReadCursor {
            PlyReadCursor(
                byteCount: st.st_size,
                asciiBodyStart: header.info.format == "ascii" ? Int64(header.bodyStart) : nil,
                maxASCIIRowBytes: maxAsciiVertexRowBytes
            ) { readAt(descriptor, $0, $1, $2) }
        }

        func finish(_ input: PlyReadCursor) throws -> String {
            let digest = try input.finishDigest(label: label, shouldCancel: shouldCancel)
            var current = stat()
            guard fstat(descriptor, &current) == 0,
                  PublishedResolverFileIdentity(st) == PublishedResolverFileIdentity(current) else {
                throw ProjectArtifactError.invalidOutput(label)
            }
            return digest
        }

        // A copy can reuse measured bounds only after hashing its actual contents.
        let bytes = UInt64(st.st_size)
        let cache = PlyMeasurementMemo.shared
        if reusesMeasurement, cache.hasCandidate(byteCount: bytes, header: header.info),
           let evidence = cache.evidence(for: try finish(cursor())) {
            return evidence
        }

        try beforeBoundsMeasurement()
        let input = cursor()
        let reader = SplatPLYSceneReader(sourceLabel: URL(fileURLWithPath: label)) { buf, maxLen in
            input.read(buf, maximumLength: maxLen)
        }
        guard let measurement = try SplatSceneBoundsCalculator.measure(using: reader, shouldCancel: shouldCancel),
              measurement.pointCount == header.info.vertexCount else {
            throw ProjectArtifactError.invalidOutput(label)
        }
        let evidence = ValidatedPlyArtifactEvidence(
            byteCount: bytes, vertexCount: header.info.vertexCount, format: header.info.format,
            sha256: try finish(input), sceneBounds: measurement.bounds
        )
        cache.store(evidence)
        return evidence
    }

    private static func validatedPlyEvidence(
        at url: URL,
        shouldCancel: @escaping @Sendable () -> Bool,
        reusesMeasurement: Bool = false
    ) throws -> ValidatedPlyArtifactEvidence {
        if shouldCancel() { throw CancellationError() }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ProjectArtifactError.invalidOutput(url.lastPathComponent) }
        defer { Darwin.close(fd) }
        return try validatedPlyEvidence(
            descriptor: fd,
            label: url.lastPathComponent,
            shouldCancel: shouldCancel,
            reusesMeasurement: reusesMeasurement
        )
    }

    public static func captureUserSelectedPlyDestination(at destination: URL) throws -> UserSelectedPlyDestinationExpectation {
        try .capture(at: destination)
    }

    public static func publishValidatedPly(
        from source: URL,
        to destination: URL,
        destinationKind: PlyPublicationDestination = .projectOwned,
        destinationExpectation: UserSelectedPlyDestinationExpectation? = nil
    ) throws -> ValidatedPlyArtifactEvidence {
        try publishValidatedPly(
            from: source,
            to: destination,
            expected: nil,
            destinationKind: destinationKind,
            destinationExpectation: destinationExpectation
        )
    }

    public static func publishValidatedPly(
        from source: URL,
        to destination: URL,
        expected: ExpectedPlyArtifactIdentity,
        destinationKind: PlyPublicationDestination = .projectOwned,
        destinationExpectation: UserSelectedPlyDestinationExpectation? = nil
    ) throws -> ValidatedPlyArtifactEvidence {
        try publishValidatedPly(
            from: source,
            to: destination,
            expected: Optional(expected),
            destinationKind: destinationKind,
            destinationExpectation: destinationExpectation
        )
    }

    private static func publishValidatedPly(
        from source: URL,
        to destination: URL,
        expected: ExpectedPlyArtifactIdentity?,
        destinationKind: PlyPublicationDestination,
        destinationExpectation: UserSelectedPlyDestinationExpectation?
    ) throws -> ValidatedPlyArtifactEvidence {
        try Task.checkCancellation()
        var original = stat()
        guard lstat(source.path, &original) == 0, (original.st_mode & S_IFMT) == S_IFREG,
              original.st_nlink == 1, original.st_size > 0 else {
            throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
        }
        func validateCopy(_ candidate: URL) throws -> ValidatedPlyArtifactEvidence {
            let evidence = try validatedPlyEvidence(at: candidate, shouldCancel: { Task.isCancelled })
            var current = stat()
            guard lstat(source.path, &current) == 0,
                  PublishedResolverFileIdentity(original) == PublishedResolverFileIdentity(current),
                  evidence.byteCount == UInt64(original.st_size) else {
                throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
            }
            if let expected, evidence.byteCount != expected.byteCount
                || evidence.vertexCount != expected.vertexCount || evidence.sha256 != expected.sha256 {
                throw ProjectArtifactError.invalidOutput(source.lastPathComponent)
            }
            return evidence
        }
        let fm = FileManager.default
        let dest = destination.standardizedFileURL
        switch destinationKind {
        case .projectOwned:
            let parent = dest.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let tmp = parent.appendingPathComponent(".\(dest.lastPathComponent).tmp.\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try fm.copyItem(at: source, to: tmp)
            let evidence = try validateCopy(tmp)
            try Task.checkCancellation()
            guard Darwin.chmod(tmp.path, 0o600) == 0 else {
                throw ProjectArtifactError.publicationFailed(dest.lastPathComponent)
            }
            if Darwin.rename(tmp.path, dest.path) != 0 {
                throw ProjectArtifactError.publicationFailed(dest.lastPathComponent)
            }
            return evidence
        case .userSelected:
            let expectation = try destinationExpectation ?? .capture(at: dest)
            return try expectation.publish(source, to: dest, validating: validateCopy)
        }
    }

    public static func validatePlyFile(at url: URL, depth: ProjectArtifactValidationDepth = .full) -> ProjectArtifactStatus {
        do {
            return try validatePlyFile(at: url, depth: depth, shouldCancel: { false })
        } catch {
            return .corrupt(reason: "failed to read \(url.lastPathComponent)")
        }
    }

    public static func validatePublishedGeometry(
        at projectURL: URL,
        expectedGeometry: GeometryArtifact
    ) throws -> GeometryArtifact {
        let canonicalProject = try canonicalFinishedProjectDirectory(projectURL)
        let paths = ProjectPaths(root: canonicalProject)
        let metadata: ProjectMetadata
        do {
            metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        } catch {
            throw finishedProjectError("project.json is not valid current-format metadata")
        }
        guard let plan = metadata.resolvedRunPlan else {
            throw finishedProjectError("the project has no resolved plan and published geometry")
        }
        let geometry: GeometryArtifact
        do {
            geometry = try GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths)
        } catch {
            throw finishedProjectError("the geometry sidecar is missing or invalid")
        }
        guard geometry == expectedGeometry else {
            throw finishedProjectError("the published geometry does not match the expected artifact")
        }
        try requireGeometryPlanBinding(geometry, plan: plan)

        let manifestData = try BoundedFileReader.readRegularFile(at: paths.framesSelectedManifestURL, maximumBytes: 4 * 1_024 * 1_024)
        let manifest = try JSONDecoder().decode([PipelineRunner.SelectedFrameMapping].self, from: manifestData)
        let imageNames = manifest.map(\.outputFileName)
        guard imageNames == geometry.orderedImageNames, Set(imageNames).count == imageNames.count else {
            throw finishedProjectError("selected_manifest.json does not bind the published geometry")
        }
        let selectedImages = imageNames.map { paths.framesSelectedURL.appendingPathComponent($0) }
        let cameraEvidence = try PipelineRunner.colmapCameraGroupingEvidence(imageNames: imageNames, manifest: manifest)
        let importedExpectations = try ImportedPoseCameraExpectations.resolve(
            metadata: metadata, paths: paths, plan: plan, selectedFrameManifest: manifest
        )
        try importedExpectations?.verifyCanonicalCameras(at: paths.colmapSparseModelURL)
        let expectedInit = try importedExpectations?.initializationReceipt
            ?? ColmapCameraInitializationReceipt.resolve(
                plan: plan, detailProfile: metadata.requestedRunOptions.detailProfile, selectedImages: selectedImages
            )
        let featureEvidence = try ColmapFeatureEvidenceStore.loadVerified(
            from: paths.colmapFeatureEvidenceURL,
            expectedImageNames: imageNames,
            expectedCameraEvidence: cameraEvidence,
            expectedCameraGroupingMode: importedExpectations != nil ? .preserveExisting : PipelineRunner.colmapCameraGroupingMode(
                cameraGrouping: plan.cameraGrouping, evidence: cameraEvidence
            ),
            expectedCameraInitializationReceipt: expectedInit,
            importedCameraExpectations: importedExpectations,
            databaseURL: paths.colmapDatabaseURL,
            projectPaths: paths
        )
        guard featureEvidence.cameraGroupingReceipt == geometry.cameraGroupingReceipt,
              featureEvidence.cameraInitializationReceipt == geometry.cameraInitializationReceipt,
              featureEvidence.featureDatabaseDigest == geometry.featureDatabaseDigest,
              geometry.cameraInitializationReceipt == expectedInit,
              geometry.cameraInitializationReceipt.recipe == plan.cameraInitializationRecipe else {
            throw finishedProjectError("the feature, camera, and geometry evidence do not describe one publication")
        }
        return geometry
    }

    public static func validateFinishedProject(
        at projectURL: URL,
        expectedInput: FinishedProjectExpectedInput,
        context: FinishedProjectValidationContext = .currentReleaseHost()
    ) throws -> FinishedProjectArtifactEvidence {
        try validateFinishedProjectCore(
            at: projectURL,
            expectedInput: try canonicalExpectedInput(expectedInput),
            context: context,
            allowPendingVideoLineage: false
        )
    }

    public static func validateFinishedProject(
        at projectURL: URL,
        expectedInput: FinishedProjectExpectedInput,
        context: FinishedProjectValidationContext = .currentReleaseHost(),
        independentlyRederiveVideoFrames: Bool
    ) async throws -> FinishedProjectArtifactEvidence {
        guard independentlyRederiveVideoFrames else {
            throw finishedProjectError("video lineage validation cannot be disabled on the asynchronous release path")
        }
        let canonical = try canonicalExpectedInput(expectedInput)
        let evidence = try validateFinishedProjectCore(
            at: projectURL,
            expectedInput: canonical,
            context: context,
            allowPendingVideoLineage: true
        )
        try await validateSelectedVideoLineage(projectURL: projectURL, evidence: evidence)
        return try validateFinishedProjectCore(
            at: projectURL,
            expectedInput: canonical,
            context: context,
            allowPendingVideoLineage: true
        )
    }

    public static func validateToolchainBinding(
        finishedProject: FinishedProjectArtifactEvidence,
        installation: ToolchainInstallationEvidence
    ) throws {
        let geometry = finishedProject.geometryArtifact
        let training = finishedProject.trainingArtifact
        let installedCapabilities = Set(installation.installedCapabilities)
        let requiredCapabilities = Set(finishedProject.toolchainRequest.capabilities.map(\.rawValue))
        guard requiredCapabilities.isSubset(of: installedCapabilities),
              !installation.installedArtifacts.isEmpty,
              geometry.provenance.toolchainVersion == installation.toolchainVersion else {
            throw finishedProjectError("the authenticated toolchain does not satisfy the finished run")
        }

        let runtimeClosure = geometry.workerExecution.colmapRuntimeClosure
        let solverOK: Bool = switch geometry.resolvedSource {
        case .computed:
            geometry.provenance.solver.identifier == "colmap"
                && geometry.provenance.solver.payloadSHA256 == runtimeClosure.closureSHA256
        case .imported:
            geometry.provenance.solver.identifier == "imported"
        }
        guard solverOK,
              runtimeClosure.isValid,
              runtimeClosure.components.allSatisfy({
                  installation.installedCriticalFileSHA256[$0.toolchainRelativePath] == $0.sha256
              }) else {
            throw finishedProjectError("the geometry solver does not match the authenticated toolchain")
        }
        guard training.trainerBuildDigest == installation.nativeTrainerBuildDigest else {
            throw finishedProjectError("the trainer does not match the authenticated toolchain")
        }
        let componentNames = installation.signedComponents.map(\.name)
        let closurePaths = Set(runtimeClosure.components.map(\.toolchainRelativePath))
        guard Set(componentNames).count == componentNames.count,
              installation.signedComponents.filter({ closurePaths.isSubset(of: Set($0.declaredContents)) }).count == 1 else {
            throw finishedProjectError("the authenticated toolchain has duplicate or missing signed components")
        }

        switch geometry.resolvedSource {
        case .computed:
            let colmapRecord = try uniqueProvenanceRecord(path: "provenance/colmap.json", installation: installation)
            guard colmapRecord.fileSHA256 == installation.installedCriticalFileSHA256["provenance/colmap.json"],
                  colmapRecord.stringFields["toolchain_name"] == "colmap",
                  colmapRecord.stringFields["source_version"] == geometry.provenance.solver.version,
                  colmapRecord.stringFields["source_commit"] == geometry.provenance.solver.revision,
                  installation.integrityPolicy != .unsignedDevelopmentTree
                    || colmapRecord.stringFields["executable_sha256"] == runtimeClosure.sha256(for: "bin/colmap"),
                  geometry.solverVersion.hasSuffix(
                    "COLMAP \(geometry.provenance.solver.version) (git \(geometry.provenance.solver.revision.prefix(7)))"
                  ) else {
                throw finishedProjectError("the persisted COLMAP version and revision are not signed provenance")
            }
        case .imported:
            guard let imported = geometry.importedEvidence,
                  geometry.provenance.solver.identifier == "imported",
                  DatasetKind(rawValue: geometry.provenance.solver.version) != nil,
                  geometry.provenance.solver.revision == imported.sourceClosureSHA256,
                  geometry.provenance.solver.payloadSHA256 == imported.seedClosureSHA256,
                  geometry.solverVersion == "imported \(geometry.provenance.solver.version); \(imported.route)" else {
                throw finishedProjectError("the imported dataset provenance is not internally consistent")
            }
        }

        let msplatRecord = try uniqueProvenanceRecord(path: "msplat/build_info.json", installation: installation)
        guard msplatRecord.fileSHA256 == installation.installedCriticalFileSHA256["msplat/build_info.json"],
              msplatRecord.stringFields["toolchain_name"] == "msplat",
              let msplatVersion = msplatRecord.stringFields["source_version"], !msplatVersion.isEmpty,
              let msplatCommit = msplatRecord.stringFields["source_commit"],
              msplatCommit.count == 40, isLowercaseGitCommit(msplatCommit),
              installation.integrityPolicy != .unsignedDevelopmentTree
                || msplatRecord.stringFields["executable_sha256"] == installation.installedCriticalFileSHA256["bin/easysplat-train"],
              msplatRecord.stringFields["metallib_sha256"] == installation.installedCriticalFileSHA256["bin/default.metallib"],
              training.trainerVersion == "\(msplatVersion) (git \(msplatCommit.prefix(7)))",
              training.runtimeVersion == MsplatRunner.runtimeVersion else {
            throw finishedProjectError("the persisted native trainer version and revision are not signed provenance")
        }

        switch (geometry.provenance.runtime, geometry.provenance.model) {
        case (nil, nil):
            guard geometry.modelVersion == "none",
                  geometry.runtimeVersion == "toolchain \(geometry.provenance.toolchainVersion)",
                  [.colmap, .importedPoses].contains(finishedProject.resolvedRunPlan.geometryBackend) else {
                throw finishedProjectError("classical geometry provenance does not match the resolved route")
            }
        case (let runtime?, let model?):
            guard runtime.identifier == "da3_mps",
                  installation.installedArtifacts["geometry-da3-base"] != nil,
                  installedCapabilities.contains(ToolchainCapability.da3Runtime.rawValue),
                  installation.installedCriticalFileSHA256["da3_mps/build_info.json"] == runtime.payloadSHA256 else {
                throw finishedProjectError("the learned geometry runtime does not match the authenticated toolchain")
            }
            let (modelPath, componentName, capability): (String, String, ToolchainCapability) = switch model.identifier {
            case "DA3-BASE": ("da3_mps/models/DA3-BASE/model.safetensors", "geometry-da3-base", .da3Base)
            case "DA3-SMALL": ("da3_mps/models/DA3-SMALL/model.safetensors", "geometry-da3-small", .da3Small)
            default: throw finishedProjectError("the learned geometry model is not a supported signed component")
            }
            guard installation.installedArtifacts[componentName] != nil,
                  installedCapabilities.contains(capability.rawValue),
                  finishedProject.resolvedRunPlan.geometryBackend == .da3,
                  finishedProject.resolvedRunPlan.requiredToolchainCapabilities.contains(capability.rawValue),
                  installation.installedCriticalFileSHA256[modelPath] == model.payloadSHA256 else {
                throw finishedProjectError("the learned geometry model does not match the authenticated toolchain")
            }
            let runtimeRecord = try uniqueProvenanceRecord(path: "da3_mps/build_info.json", installation: installation)
            let modelInfoPath = "da3_mps/models/\(model.identifier)/easysplat_model_info.json"
            let modelRecord = try uniqueProvenanceRecord(path: modelInfoPath, installation: installation)
            let commitKey = model.identifier == "DA3-BASE" ? "base_checkpoint_commit" : "small_checkpoint_commit"
            guard runtimeRecord.fileSHA256 == installation.installedCriticalFileSHA256["da3_mps/build_info.json"],
                  runtimeRecord.stringFields["toolchain_name"] == "da3_mps",
                  runtimeRecord.stringFields["source_ref"] == runtime.version,
                  runtimeRecord.stringFields["source_commit"] == runtime.revision,
                  runtimeRecord.stringFields[commitKey] == model.revision,
                  modelRecord.fileSHA256 == installation.installedCriticalFileSHA256[modelInfoPath],
                  modelRecord.stringFields["requested_revision"] == model.version,
                  modelRecord.stringFields["resolved_sha"] == model.revision,
                  modelRecord.stringFields["license"]?.lowercased() == "apache-2.0",
                  geometry.runtimeVersion == "toolchain \(geometry.provenance.toolchainVersion); \(runtime.identifier) \(runtime.version) (git \(runtime.revision.prefix(7)))",
                  geometry.modelVersion == "\(model.identifier)@\(model.revision)",
                  let signedModelComponent = uniqueSignedComponent(named: componentName, installation: installation),
                  signedModelComponent.declaredContents.contains(modelPath),
                  signedModelComponent.declaredContents.contains(modelInfoPath) else {
                throw finishedProjectError("the learned runtime and model versions are not signed provenance")
            }
        default:
            throw finishedProjectError("the geometry artifact has incomplete learned-component provenance")
        }
    }

    static func validateRetainedMsplatDataset(
        paths: ProjectPaths,
        geometry: GeometryArtifact
    ) throws -> (identity: MsplatDatasetIdentity, registeredImageNames: [String]) {
        let ordered = geometry.orderedImageNames
        guard !ordered.isEmpty, Set(ordered).count == ordered.count, ordered.allSatisfy(isSafeSelectedImageName) else {
            throw finishedProjectError("the geometry has an invalid selected-image order")
        }
        let dataset = try paths.resolveProjectRelativePath("Training/msplat_dataset")
        let images = try paths.resolveProjectRelativePath("Training/msplat_dataset/images")
        let sparseRoot = try paths.resolveProjectRelativePath("Training/msplat_dataset/sparse")
        let sparse = try paths.resolveProjectRelativePath("Training/msplat_dataset/sparse/0")
        try requireExactEntries(dataset, expected: ["images", "sparse"])
        try requireExactEntries(sparseRoot, expected: ["0"])
        let registeredNames = try ColmapSparseModelMembershipReader(
            databaseURL: paths.colmapDatabaseURL,
            selectedImageNames: ordered
        ).registeredImageNames(in: sparse) { try Task.checkCancellation() }
        guard registeredNames.count == geometry.registeredViewCount else {
            throw finishedProjectError("the retained training cameras do not match registered geometry coverage")
        }
        try requireExactEntries(images, expected: registeredNames)
        try requireExactEntries(sparse, expected: ["cameras.bin", "images.bin", "points3D.bin", MsplatOrientationOverlay.fileName])
        let imageFiles = registeredNames.map { images.appendingPathComponent($0) }
        let identity = try MsplatDatasetIdentity.compute(imageFiles: imageFiles, sparseDirectory: sparse)
        let retainedOrientation = try BoundedFileReader.readRegularFile(
            at: sparse.appendingPathComponent(MsplatOrientationOverlay.fileName),
            maximumBytes: 4_096
        )
        let expectedOrientation = try MsplatOrientationOverlay(canonicalOrientation: geometry.canonicalOrientation).encodedData()
        guard retainedOrientation == expectedOrientation else {
            throw finishedProjectError("the retained training orientation does not match accepted geometry")
        }
        return (identity, registeredNames)
    }
}

private extension ProjectArtifactValidator {
    struct CanonicalFile {
        let url: URL
        let relativePath: String?
        let byteCount: Int64
        let sha256: String
        let typeIdentifier: String?
        let pixelWidth: Int?
        let pixelHeight: Int?
        let orientation: Int?
        let isReadablePhoto: Bool
        let inode: UInt64
        let device: UInt64
    }

    struct CanonicalPhotoFolder {
        let url: URL
        let discovered: [CanonicalFile]
        let accepted: [CanonicalFile]
    }

    struct CanonicalExpectedInput {
        enum Kind { case videos, photos, mixed }
        let kind: Kind
        let videos: [CanonicalFile]
        let photoFolder: CanonicalPhotoFolder?
    }

    static func validateFinishedProjectCore(
        at projectURL: URL,
        expectedInput: CanonicalExpectedInput,
        context: FinishedProjectValidationContext,
        allowPendingVideoLineage: Bool
    ) throws -> FinishedProjectArtifactEvidence {
        let canonicalProject = try canonicalFinishedProjectDirectory(projectURL)
        let paths = ProjectPaths(root: canonicalProject)
        let canonicalModel = paths.colmapSparseModelURL
        let canonicalOutput = paths.outputSplatURL

        let metadata: ProjectMetadata
        do {
            metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        } catch {
            throw finishedProjectError("project.json is not valid current-format metadata")
        }
        try VideoInputReceiptValidator.validateFiles(metadata: metadata, paths: paths)
        try PhotoInputReceiptValidator.validateFiles(metadata: metadata, paths: paths)
        let photoSelectionProjection = try PhotoSelectionProjection.loadVerified(metadata: metadata, paths: paths)

        guard metadata.isCompleted else {
            throw finishedProjectError("the pipeline is not durably finished")
        }
        if metadata.input.hasVideos, !allowPendingVideoLineage {
            throw finishedProjectError("video projects require independent asynchronous frame rederivation")
        }
        try validateCompletedStageTimings(
            metadata.stageTimings,
            input: metadata.input,
            datasetGeometryRoute: metadata.resolvedRunPlan?.datasetGeometryRoute
        )
        try requireExpectedInput(metadata.input, canonicalInput: expectedInput)
        guard let plan = metadata.resolvedRunPlan else {
            throw finishedProjectError("the project has no resolved run plan")
        }
        try validateImportedInputBinding(
            input: metadata.input,
            videoInputReceipts: metadata.videoInputReceipts,
            photoInputReceipts: metadata.photoInputReceipts,
            photoSelectionProjection: photoSelectionProjection,
            plan: plan,
            canonicalInput: expectedInput,
            paths: paths
        )
        try RunPlanResolver.validate(requestedOptions: metadata.requestedRunOptions, input: metadata.input, hardware: context.hardwareProfile)
        let independentlyResolvedPlan = RunPlanResolver.resolve(
            requestedOptions: metadata.requestedRunOptions,
            input: metadata.input,
            hardware: context.hardwareProfile,
            developmentOverrides: DevelopmentOverrides(benchmarkSeed: 42),
            trainingMemoryRetryBudgetBytes: metadata.trainingMemoryRetryBudgetBytes,
            datasetImport: RunPlanResolver.DatasetImportContext(project: metadata)
        )
        guard plan == independentlyResolvedPlan else {
            throw finishedProjectError("the resolved run plan was not derived from the release host and fixed seed")
        }
        let toolchainRequest = try plan.toolchainCapabilityRequest()

        let geometry = try GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths)
        guard geometry.sourceModelPath == "SfM/colmap/sparse/0" else {
            throw finishedProjectError("the project has no canonical geometry artifact")
        }
        try requireGeometryPlanBinding(geometry, plan: plan)
        let measured = try ColmapResidualAnalyzer.analyze(modelDirectory: canonicalModel)
        try requireCanonicalOrientationBinding(geometry: geometry, measured: measured, plan: plan)

        let selectedManifest = try validateSelectedFrameLineage(
            paths: paths,
            input: metadata.input,
            videoInputReceipts: metadata.videoInputReceipts,
            photoSelectionProjection: photoSelectionProjection,
            plan: plan,
            geometry: geometry,
            allowPendingVideoLineage: allowPendingVideoLineage
        )

        if geometry.resolvedSource != .imported {
            let cameraEvidence = try PipelineRunner.colmapCameraGroupingEvidence(
                imageNames: geometry.orderedImageNames, manifest: selectedManifest
            )
            let selectedImages = geometry.orderedImageNames.map { paths.framesSelectedURL.appendingPathComponent($0) }
            let importedExpectations = try ImportedPoseCameraExpectations.resolve(
                metadata: metadata, paths: paths, plan: plan, selectedFrameManifest: selectedManifest
            )
            try importedExpectations?.verifyCanonicalCameras(at: canonicalModel)
            let expectedInit = try importedExpectations?.initializationReceipt
                ?? ColmapCameraInitializationReceipt.resolve(
                    plan: plan, detailProfile: metadata.requestedRunOptions.detailProfile, selectedImages: selectedImages
                )
            let featureEvidence = try ColmapFeatureEvidenceStore.loadVerified(
                from: paths.colmapFeatureEvidenceURL,
                expectedImageNames: geometry.orderedImageNames,
                expectedCameraEvidence: cameraEvidence,
                expectedCameraGroupingMode: importedExpectations != nil ? .preserveExisting : PipelineRunner.colmapCameraGroupingMode(
                    cameraGrouping: plan.cameraGrouping, evidence: cameraEvidence
                ),
                expectedCameraInitializationReceipt: expectedInit,
                importedCameraExpectations: importedExpectations,
                databaseURL: paths.colmapDatabaseURL,
                projectPaths: paths
            )
            guard featureEvidence.cameraGroupingReceipt == geometry.cameraGroupingReceipt,
                  featureEvidence.cameraInitializationReceipt == geometry.cameraInitializationReceipt,
                  geometry.cameraInitializationReceipt.recipe == plan.cameraInitializationRecipe,
                  featureEvidence.featureDatabaseDigest == geometry.featureDatabaseDigest else {
                throw finishedProjectError("the camera grouping evidence does not match the geometry artifact")
            }
            try requireCanonicalCameraBinding(
                geometry: geometry,
                measured: measured,
                plan: plan,
                detailProfile: metadata.requestedRunOptions.detailProfile,
                selectedImages: selectedImages,
                selectedFrameManifest: selectedManifest,
                importedCameraExpectations: importedExpectations
            )
        }

        let reproducedPairGraph = try reproducePairGraph(
            plan: plan, geometry: geometry, selectedFrameManifest: selectedManifest, paths: paths
        )
        guard reproducedPairGraph == geometry.pairGraph else {
            throw finishedProjectError("the pair-graph evidence does not match the geometry artifact")
        }

        let training = try TrainingArtifactStore.load(from: paths.trainingManifestURL, projectPaths: paths)
        guard training.completionStatus == .completed,
              training.outputPath == "Output/splat.ply",
              training.droppedIntersectionCount == 0,
              training.detailProfile == metadata.requestedRunOptions.detailProfile,
              training.matchesResolvedTrainingPlan(plan, metadata: metadata),
              TrainingMemoryBudget.isValid(training.resourceAdmission) else {
            throw finishedProjectError("the training artifact does not match the resolved run plan")
        }

        let dataset = try validateRetainedMsplatDataset(paths: paths, geometry: geometry)
        let currentInputDigest = try GeometryArtifactStore.inputDigest(projectPaths: paths)
        let currentFramesDigest = try GeometryArtifactStore.selectedFramesDigest(
            orderedImageNames: geometry.orderedImageNames, projectPaths: paths
        )
        guard training.inputDigest == dataset.identity.inputDigest,
              training.geometryDigest == dataset.identity.geometryDigest,
              geometry.inputDigest == currentInputDigest,
              geometry.selectedFramesDigest == currentFramesDigest else {
            throw finishedProjectError("the training artifact does not match the retained msplat dataset and geometry")
        }
        let prepKind = try MsplatCameraCompatibility.preparationKind(
            modelDirectory: canonicalModel, recorded: training.datasetDerivation.preparationKind
        )
        let expectedDerivation = MsplatDatasetDerivationArtifact(
            sourceGeometryManifestSHA256: try GeometryArtifactStore.manifestDigest(matching: geometry, at: paths.geometryManifestURL),
            sourceSelectedFramesDigest: geometry.selectedFramesDigest,
            preparationKind: prepKind,
            maximumImageDimension: plan.maximumImageDimension,
            toolchainVersion: geometry.provenance.toolchainVersion,
            colmapProvenance: geometry.provenance.solver,
            registeredImageNames: dataset.registeredImageNames,
            datasetInputDigest: dataset.identity.inputDigest,
            datasetGeometryDigest: dataset.identity.geometryDigest
        )
        guard training.datasetDerivation == expectedDerivation,
              Set(measured.registeredImageNames) == Set(dataset.registeredImageNames) else {
            throw finishedProjectError("the training artifact was not derived from the accepted geometry")
        }
        if prepKind == .direct {
            for name in dataset.registeredImageNames {
                let a = try PipelineRunner.selectedFrameContentIdentity(at: paths.framesSelectedURL.appendingPathComponent(name), maximumPixelDimension: plan.maximumImageDimension)
                let b = try PipelineRunner.selectedFrameContentIdentity(at: paths.resolveProjectRelativePath("Training/msplat_dataset/images/\(name)"), maximumPixelDimension: plan.maximumImageDimension)
                guard a == b else {
                    throw finishedProjectError("the retained training image \(name) does not match its selected frame")
                }
            }
        }

        let outputEvidence = try validatedPlyEvidence(at: canonicalOutput)
        guard let outputBytes = training.outputBytes,
              outputBytes > 0,
              UInt64(outputBytes) == outputEvidence.byteCount,
              training.outputSHA256 == outputEvidence.sha256,
              training.gaussianCount == outputEvidence.vertexCount,
              let recordedBounds = training.sceneBounds,
              SplatSceneBoundsCalculator.matches(recordedBounds, outputEvidence.sceneBounds) else {
            throw finishedProjectError("the canonical PLY does not match the training artifact")
        }

        return FinishedProjectArtifactEvidence(
            metadata: metadata,
            input: metadata.input,
            requestedRunOptions: metadata.requestedRunOptions,
            resolvedRunPlan: plan,
            toolchainRequest: toolchainRequest,
            geometryArtifact: geometry,
            trainingArtifact: training,
            outputURL: canonicalOutput,
            outputEvidence: outputEvidence
        )
    }

    static func reproducePairGraph(
        plan: ResolvedRunPlan,
        geometry: GeometryArtifact,
        selectedFrameManifest: [PipelineRunner.SelectedFrameMapping],
        paths: ProjectPaths
    ) throws -> PairGraphArtifact {
        switch plan.geometryBackend {
        case .importedPoses where plan.datasetGeometryRoute == .adoptDirect:
            guard geometry.resolvedSource == .imported, geometry.pairGraph.status == .notEvaluated else {
                throw finishedProjectError("an adopted-geometry project has inconsistent pair-graph evidence")
            }
            return .notEvaluated()
        case .colmap, .importedPoses:
            let pairEvidence = try PairGraphEvidenceStore.loadVerified(
                from: paths.pairGraphEvidenceURL,
                expectedImageNames: geometry.orderedImageNames,
                databaseURL: paths.colmapDatabaseURL,
                projectPaths: paths
            )
            let groups = try PipelineRunner.colmapPairGroups(imageNames: geometry.orderedImageNames, manifest: selectedFrameManifest)
            try PairGraphEvidenceStore.validateSchedule(pairEvidence, resolvedPlan: plan, groups: groups)
            try PairGraphEvidenceStore.validateWorkerExecution(pairEvidence, workerExecution: geometry.workerExecution)
            return try pairEvidence.pairGraphArtifact()
        case .da3:
            let pairPlan = try ColmapPairEstimator.validatedDa3RefinementPairPlan(
                manifest: try Da3CoverageManifest.load(from: paths.da3CoverageManifestURL),
                imageNames: geometry.orderedImageNames,
                resolvedPlan: plan
            )
            let planBinding = PairGraphPlanBinding(plan)
            let pairEvidence = try PairGraphEvidenceStore.loadVerifiedDa3Refinement(
                from: paths.pairGraphEvidenceURL,
                expectedImageNames: geometry.orderedImageNames,
                expectedPlanBinding: planBinding,
                expectedPairPlan: pairPlan,
                databaseURL: paths.colmapDatabaseURL,
                projectPaths: paths
            )
            try PairGraphEvidenceStore.validateDa3WorkerExecution(
                pairEvidence, expectedPlanBinding: planBinding, expectedPairPlan: pairPlan, workerExecution: geometry.workerExecution
            )
            return try PairGraphEvidenceStore.da3PairGraphArtifact(pairEvidence, expectedPlanBinding: planBinding, expectedPairPlan: pairPlan)
        }
    }

    static func validateSelectedFrameLineage(
        paths: ProjectPaths,
        input: InputSpec,
        videoInputReceipts: [VideoInputReceipt]?,
        photoSelectionProjection: PhotoSelectionProjection?,
        plan: ResolvedRunPlan,
        geometry: GeometryArtifact,
        allowPendingVideoLineage: Bool
    ) throws -> [PipelineRunner.SelectedFrameMapping] {
        let data = try BoundedFileReader.readRegularFile(at: paths.framesSelectedManifestURL, maximumBytes: 4 * 1_024 * 1_024)
        let manifest = try JSONDecoder().decode([PipelineRunner.SelectedFrameMapping].self, from: data)
        let orderedNames = manifest.map(\.outputFileName)
        guard manifest.map(\.timestampSeconds).count == geometry.orderedImageTimestamps.count,
              zip(manifest.map(\.timestampSeconds), geometry.orderedImageTimestamps).allSatisfy({ equalOptionalFiniteDouble($0, $1, tolerance: 0) }),
              !manifest.isEmpty,
              orderedNames == geometry.orderedImageNames,
              Set(orderedNames).count == orderedNames.count,
              manifest.count <= 3_000 else {
            throw finishedProjectError("selected_manifest.json does not bind the exact ordered geometry frames")
        }
        let entries = try ProjectPaths.artifactEntries(in: paths.framesSelectedURL)
        guard entries.map(\.lastPathComponent).sorted() == orderedNames.sorted() else {
            throw finishedProjectError("Frames/selected contains unrecorded or missing files")
        }

        var selectedPhotoLineage: [(path: String, sha256: String, retainedRank: Int)] = []
        var priorVideoFrameByGroup: [String: Int] = [:]
        let reproRoot = FileManager.default.temporaryDirectory.appendingPathComponent("EasySplat-selected-lineage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: reproRoot, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: reproRoot) }

        for (index, entry) in manifest.enumerated() {
            let expectedPrefix = String(format: "frame_%06d.", index)
            guard entry.schemaVersion == PipelineRunner.SelectedFrameMapping.currentSchemaVersion,
                  entry.outputFileName.hasPrefix(expectedPrefix),
                  let sourceRel = entry.sourceProjectRelativePath, sourceRel.hasPrefix("Originals/"),
                  let sourceSHA = entry.sourceSHA256, GeometryArtifactStore.isSHA256(sourceSHA),
                  let selectedSHA = entry.selectedSHA256, GeometryArtifactStore.isSHA256(selectedSHA),
                  let pixelSHA = entry.selectedPixelSHA256, GeometryArtifactStore.isSHA256(pixelSHA),
                  let norm = entry.normalization,
                  norm.maximumPixelDimension == plan.maximumImageDimension,
                  norm.outputFormat == URL(fileURLWithPath: entry.outputFileName).pathExtension.lowercased() else {
                throw finishedProjectError("selected frame \(index) has incomplete or invalid lineage evidence")
            }
            let source = try paths.resolveProjectRelativePath(sourceRel)
            let selected = try paths.resolveProjectRelativePath("Frames/selected/\(entry.outputFileName)")
            let selectedID = try PipelineRunner.selectedFrameContentIdentity(at: selected, maximumPixelDimension: norm.maximumPixelDimension)
            guard try GeometryArtifactStore.sha256(of: source) == sourceSHA,
                  selectedID.sha256 == selectedSHA,
                  selectedID.pixelSHA256 == pixelSHA else {
                throw finishedProjectError("selected frame \(index) does not match its recorded source and output")
            }
            if entry.isVideo {
                guard allowPendingVideoLineage, entry.photoRetainedRank == nil, input.hasVideos,
                      let vs = entry.videoSource, vs.projectRelativePath == sourceRel, vs.sourceSHA256 == sourceSHA, vs.isValidEvidence,
                      let origin = entry.videoOrigin, origin.isValidEvidence, entry.timestampSeconds == origin.timestampSeconds,
                      entry.groupId.hasPrefix("video_"), !sourceRel.hasPrefix("Originals/Photos/") else {
                    throw finishedProjectError("selected video frame \(index) has invalid source-sample evidence")
                }
                if let prior = priorVideoFrameByGroup[entry.groupId], origin.decodedFrameIndex <= prior {
                    throw finishedProjectError("selected video samples are not in source decode order")
                }
                priorVideoFrameByGroup[entry.groupId] = origin.decodedFrameIndex
            } else {
                guard input.hasPhotos, let rank = entry.photoRetainedRank, entry.groupId == "photos",
                      entry.timestampSeconds == nil, entry.videoSource == nil, entry.videoOrigin == nil,
                      sourceRel.hasPrefix("Originals/Photos/") else {
                    throw finishedProjectError("selected photo frame \(index) has invalid source evidence")
                }
                if case .dataset = input {
                    guard entry.lowLightExposureEV == nil, sourceSHA == selectedSHA else {
                        throw finishedProjectError("selected dataset frame \(index) is not a byte-identical copy of its source")
                    }
                } else {
                    let ev = try FrameScoring.scoreFrame(at: source).lowLightExposureEV
                    guard equalOptionalFiniteDouble(entry.lowLightExposureEV, ev > 0 ? ev : nil, tolerance: 1e-12) else {
                        throw finishedProjectError("selected photo frame \(index) has untrusted exposure evidence")
                    }
                    let reproduced = reproRoot.appendingPathComponent(entry.outputFileName)
                    try PipelineRunner.reproduceSelectedFrame(source: source, destination: reproduced, normalization: norm, exposureEV: entry.lowLightExposureEV)
                    let reproID = try PipelineRunner.selectedFrameContentIdentity(at: reproduced, maximumPixelDimension: norm.maximumPixelDimension)
                    guard reproID.sha256 == selectedSHA, reproID.pixelSHA256 == pixelSHA else {
                        throw finishedProjectError("selected photo frame \(index) cannot be independently reproduced")
                    }
                }
                selectedPhotoLineage.append((sourceRel, sourceSHA, rank))
            }
        }

        switch input {
        case .photos, .dataset:
            guard let proj = photoSelectionProjection else { throw finishedProjectError("the photo selection evidence is missing") }
            let target = plan.photoSelection == .useAllValidPhotos ? proj.canonicalReceipts.count : min(proj.canonicalReceipts.count, plan.keyframeBudget)
            guard target <= plan.keyframeBudget else { throw finishedProjectError("the selected photo set exceeds the resolved frame budget") }
            try requireExactPhotoProjection(selectedPhotoLineage, projection: proj, targetCount: target)
        case .video(let files):
            guard selectedPhotoLineage.isEmpty, photoSelectionProjection == nil else {
                throw finishedProjectError("a video-only project selected a photo frame")
            }
            try requireExactVideoCoverage(manifest, files: files, receipts: videoInputReceipts, policy: plan.pairingPolicy)
        case .mixed(let files, _):
            try requireExactVideoCoverage(manifest, files: files, receipts: videoInputReceipts, policy: plan.pairingPolicy)
            if let proj = photoSelectionProjection {
                guard selectedPhotoLineage.count <= proj.canonicalReceipts.count else {
                    throw finishedProjectError("selected photos exceed the controlled mixed-input projection")
                }
                try requireExactPhotoProjection(selectedPhotoLineage, projection: proj, targetCount: selectedPhotoLineage.count)
            } else if !selectedPhotoLineage.isEmpty {
                throw finishedProjectError("selected mixed-input photos have no authenticated selection evidence")
            }
        }
        return manifest
    }

    static func validateSelectedVideoLineage(projectURL: URL, evidence: FinishedProjectArtifactEvidence) async throws {
        guard evidence.input.hasVideos else { return }
        let paths = ProjectPaths(root: try canonicalFinishedProjectDirectory(projectURL))
        let data = try BoundedFileReader.readRegularFile(at: paths.framesSelectedManifestURL, maximumBytes: 4 * 1_024 * 1_024)
        let manifest = try JSONDecoder().decode([PipelineRunner.SelectedFrameMapping].self, from: data)
        let videoEntries = manifest.filter(\.isVideo)
        guard !videoEntries.isEmpty, let videoReceipts = evidence.metadata.videoInputReceipts else {
            throw finishedProjectError("video analysis receipts are missing")
        }
        let identities = try VideoClipIdentityResolver.resolve(sourceSHA256s: videoReceipts.map(\.sha256), pairingPolicy: evidence.resolvedRunPlan.pairingPolicy)
        let grouped = Dictionary(grouping: videoEntries, by: \.groupId)
        guard Set(grouped.keys) == Set(identities.map(\.groupID)) else {
            throw finishedProjectError("selected video groups do not match the declared inputs")
        }
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("EasySplat-video-lineage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let extractor = FrameExtractor()
        var sources: [FrameExtractionSource] = []
        var analyses: [FrameExtractionAnalysis] = []
        let policy = VideoFrameAnalysisPolicy(resolvedRunPlan: evidence.resolvedRunPlan)
        let sourcePaths = evidence.input.videoFiles
        guard sourcePaths == videoReceipts.map(\.projectRelativePath), Set(sourcePaths).count == sourcePaths.count else {
            throw finishedProjectError("the declared video inputs do not match their receipts")
        }
        var orderedGroups: [[PipelineRunner.SelectedFrameMapping]] = []
        var outputFormat: FrameOutputFormat = .jpeg

        for id in identities {
            let rIdx = id.sourceIndex
            let sourcePath = sourcePaths[rIdx]
            guard let entries = grouped[id.groupID], let norm = entries.first?.normalization else {
                throw finishedProjectError("selected video group \(id.groupID) has inconsistent lineage evidence")
            }
            outputFormat = norm.outputFormat == "png" ? .png : .jpeg
            orderedGroups.append(entries)
            let sourceURL = try paths.resolveProjectRelativePath(sourcePath)
            let src = try await extractor.inspect(sourceURL, receipt: videoReceipts[rIdx])
            sources.append(src)
            let artURL = try paths.resolveProjectRelativePath(videoReceipts[rIdx].analysisArtifactPath)
            let art = try VideoFrameAnalysisArtifactStore.load(
                from: artURL, receipt: videoReceipts[rIdx], expectedPolicy: policy,
                expectedClipGroupID: id.groupID, expectedSourceIndex: rIdx, projectPaths: paths
            )
            analyses.append(try art.frameExtractionAnalysis(source: src))
        }

        let validPhotos = evidence.metadata.photoInputReceipts?.count ?? 0
        let target: Int
        if validPhotos > 0 {
            target = evidence.resolvedRunPlan.keyframeBudget
        } else if let dt = PipelineRunner.durationAwareVideoFrameTarget(
            durations: sources.map(\.keptDurationSeconds),
            frameCeiling: evidence.resolvedRunPlan.keyframeBudget,
            analysisFrameRate: evidence.resolvedRunPlan.analysisFrameRate,
            detail: evidence.requestedRunOptions.detailProfile
        ) {
            target = dt
        } else {
            throw finishedProjectError("the resolved video frame target is invalid")
        }
        let minDist: Double = switch evidence.resolvedRunPlan.capturePath {
        case .orbit: 0.12
        case .automatic, .walkthrough: 0.20
        case .largeArea: 0.30
        }
        let options = FrameExtractionOptions(
            targetCount: target, maxDimension: CGFloat(evidence.resolvedRunPlan.maximumImageDimension),
            targetFPS: evidence.resolvedRunPlan.analysisFrameRate, minDistanceRatio: minDist, outputFormat: outputFormat
        )
        let dummyRoot = URL(fileURLWithPath: "/")
        let policyRunner = PipelineRunner(projectURL: dummyRoot, config: .init(toolchain: ToolchainPaths(
            root: dummyRoot, dataRoot: dummyRoot, toolchainIdentity: "local", colmap: dummyRoot, msplat: dummyRoot, metallib: dummyRoot,
            da3: Da3Toolchain(root: dummyRoot, sfmTool: dummyRoot, python: dummyRoot, models: dummyRoot, modelBundle: dummyRoot, smallModelBundle: dummyRoot)
        )))
        let targets = try policyRunner.resolveGlobalFrameTargets(
            videos: analyses.map { VideoFrameAllocationInput(durationSeconds: $0.keptDurationSeconds, availableCandidateCount: $0.availableCandidateCount) },
            validPhotoCount: validPhotos, targetCount: target, photoSelection: evidence.resolvedRunPlan.photoSelection
        )
        guard targets.videoTargets == orderedGroups.map(\.count),
              targets.photoTarget == manifest.filter({ !$0.isVideo }).count else {
            throw finishedProjectError("selected frame groups do not match the resolved global frame budget")
        }

        for (i, analysis) in analyses.enumerated() {
            var opts = options
            opts.targetCount = targets.videoTargets[i]
            let outDir = tmpRoot.appendingPathComponent(String(format: "video_%03d-raw", i), isDirectory: true)
            let outputs = try await extractor.extractFrameOutputs(from: analysis, targetCount: targets.videoTargets[i], to: outDir, options: opts) { _, _ in }
            let entries = orderedGroups[i]
            guard outputs.count == entries.count, outputs.map(\.origin) == entries.compactMap(\.videoOrigin) else {
                throw finishedProjectError("selected video frames do not match the resolved deterministic policy")
            }
            let selDir = tmpRoot.appendingPathComponent("\(identities[i].groupID)-selected", isDirectory: true)
            try FileManager.default.createDirectory(at: selDir, withIntermediateDirectories: false)
            for (j, (entry, raw)) in zip(entries, outputs).enumerated() {
                guard let norm = entry.normalization, let expSHA = entry.selectedSHA256, let expPix = entry.selectedPixelSHA256 else {
                    throw finishedProjectError("selected video frame \(j) has incomplete evidence")
                }
                let ev = try FrameScoring.scoreFrame(at: raw.url).lowLightExposureEV
                guard equalOptionalFiniteDouble(entry.lowLightExposureEV, ev > 0 ? ev : nil, tolerance: 1e-12) else {
                    throw finishedProjectError("selected video frame \(j) has untrusted exposure evidence")
                }
                let repro = selDir.appendingPathComponent(entry.outputFileName)
                try PipelineRunner.reproduceSelectedFrame(source: raw.url, destination: repro, normalization: norm, exposureEV: entry.lowLightExposureEV)
                let reproID = try PipelineRunner.selectedFrameContentIdentity(at: repro, maximumPixelDimension: norm.maximumPixelDimension)
                guard reproID.sha256 == expSHA, reproID.pixelSHA256 == expPix else {
                    throw finishedProjectError("selected video frame \(j) differs from its source sample")
                }
            }
        }
    }

    static func requireExactVideoCoverage(
        _ manifest: [PipelineRunner.SelectedFrameMapping],
        files: [String],
        receipts: [VideoInputReceipt]?,
        policy: ResolvedPairingPolicy
    ) throws {
        guard let receipts, receipts.count == files.count, zip(files, receipts).allSatisfy({ $0 == $1.projectRelativePath }) else {
            throw finishedProjectError("the declared video inputs do not match their receipts")
        }
        let identities = try VideoClipIdentityResolver.resolve(sourceSHA256s: receipts.map(\.sha256), pairingPolicy: policy)
        let videoEntries = manifest.filter(\.isVideo)
        var order: [String] = []
        for entry in videoEntries where order.last != entry.groupId { order.append(entry.groupId) }
        guard order == identities.map(\.groupID), videoEntries.count >= identities.count * 2 else {
            throw finishedProjectError("selected video frames do not cover the exact imported source group")
        }
        for id in identities {
            let entries = videoEntries.filter { $0.groupId == id.groupID }
            guard entries.count >= 2,
                  entries.allSatisfy({ $0.sourceProjectRelativePath == files[id.sourceIndex] && $0.sourceSHA256 == id.sourceSHA256 }) else {
                throw finishedProjectError("selected video frames do not cover the exact imported source group")
            }
        }
    }

    static func requireExactPhotoProjection(
        _ observed: [(path: String, sha256: String, retainedRank: Int)],
        projection: PhotoSelectionProjection,
        targetCount: Int
    ) throws {
        let expected = try projection.project(targetCount: targetCount)
        guard observed.elementsEqual(expected, by: { $0.path == $1.projectRelativePath && $0.sha256 == $1.sha256 && $0.retainedRank == $1.retainedRank }) else {
            throw finishedProjectError("selected photos were not derived from the resolved deterministic policy")
        }
    }

    static func validateImportedInputBinding(
        input: InputSpec,
        videoInputReceipts: [VideoInputReceipt]?,
        photoInputReceipts: [PhotoInputReceipt]?,
        photoSelectionProjection: PhotoSelectionProjection?,
        plan: ResolvedRunPlan,
        canonicalInput: CanonicalExpectedInput,
        paths: ProjectPaths
    ) throws {
        switch input {
        case .video(let files):
            try validateVideoMappings(files: files, receipts: videoInputReceipts, canonicalInput: canonicalInput, plan: plan, paths: paths)
        case .photos, .dataset:
            try validatePhotoMappings(receipts: photoInputReceipts, projection: photoSelectionProjection, requireNonempty: true, canonicalInput: canonicalInput, paths: paths)
        case .mixed(let files, _):
            try validateVideoMappings(files: files, receipts: videoInputReceipts, canonicalInput: canonicalInput, plan: plan, paths: paths)
            try validatePhotoMappings(receipts: photoInputReceipts, projection: photoSelectionProjection, requireNonempty: false, canonicalInput: canonicalInput, paths: paths)
        }
    }

    static func validateVideoMappings(
        files: [String],
        receipts: [VideoInputReceipt]?,
        canonicalInput: CanonicalExpectedInput,
        plan: ResolvedRunPlan,
        paths: ProjectPaths
    ) throws {
        guard files.count == canonicalInput.videos.count, let receipts, receipts.count == files.count else {
            throw finishedProjectError("the packaged video input is ambiguous")
        }
        let sources: [CanonicalFile]
        if plan.pairingPolicy.canonicalizesVideoClipOrder {
            var byDigest: [String: CanonicalFile] = [:]
            for video in canonicalInput.videos {
                guard byDigest.updateValue(video, forKey: video.sha256) == nil else {
                    throw finishedProjectError("the packaged video input is ambiguous")
                }
            }
            sources = try receipts.map {
                guard let s = byDigest.removeValue(forKey: $0.sha256) else { throw finishedProjectError("the packaged video input does not match its receipts") }
                return s
            }
        } else {
            sources = canonicalInput.videos
        }
        for (source, (file, receipt)) in zip(sources, zip(files, receipts)) {
            guard receipt.projectRelativePath == file,
                  receipt.projectRelativePath.hasPrefix("Originals/"),
                  source.byteCount == receipt.byteCount,
                  source.sha256 == receipt.sha256 else {
                throw finishedProjectError("packaged video input does not match its receipt")
            }
            let dest = try paths.resolveProjectRelativePath(receipt.projectRelativePath)
            guard try GeometryArtifactStore.sha256(of: dest) == receipt.sha256 else {
                throw finishedProjectError("the project Originals were not copied from the packaged input")
            }
        }
    }

    static func validatePhotoMappings(
        receipts: [PhotoInputReceipt]?,
        projection: PhotoSelectionProjection?,
        requireNonempty: Bool,
        canonicalInput: CanonicalExpectedInput,
        paths: ProjectPaths
    ) throws {
        guard let folder = canonicalInput.photoFolder, let receipts,
              !requireNonempty || (!receipts.isEmpty && !folder.accepted.isEmpty) else {
            throw finishedProjectError("the controlled photo receipts are missing")
        }
        if receipts.isEmpty {
            guard projection == nil else { throw finishedProjectError("the controlled photo projection is ambiguous") }
            return
        }
        guard let projection, projection.canonicalReceipts == receipts else {
            throw finishedProjectError("the controlled photo receipts do not match their selection evidence")
        }
        let bySHA = Dictionary(uniqueKeysWithValues: folder.accepted.map { ($0.sha256, $0) })
        for receipt in receipts {
            guard let source = bySHA[receipt.source.sha256],
                  source.byteCount == receipt.source.byteCount,
                  source.typeIdentifier == receipt.source.typeIdentifier,
                  source.isReadablePhoto,
                  receipt.projectRelativePath.hasPrefix("Originals/Photos/") else {
                throw finishedProjectError("controlled photo receipt is not derived from the packaged input")
            }
            let dest = try paths.resolveProjectRelativePath(receipt.projectRelativePath)
            let imported = try inspectInputFile(at: dest, relativePath: nil, inspectAsPhoto: true)
            guard imported.sha256 == receipt.sha256,
                  imported.byteCount == receipt.byteCount,
                  imported.typeIdentifier == receipt.typeIdentifier,
                  imported.pixelWidth == receipt.pixelWidth,
                  imported.pixelHeight == receipt.pixelHeight,
                  imported.orientation == receipt.orientation,
                  imported.isReadablePhoto else {
                throw finishedProjectError("a controlled photo does not match its authenticated receipt")
            }
        }
    }

    static func canonicalExpectedInput(_ input: FinishedProjectExpectedInput) throws -> CanonicalExpectedInput {
        switch input {
        case .videoFiles(let files):
            return CanonicalExpectedInput(kind: .videos, videos: try files.map { try inspectInputFile(at: $0, relativePath: nil) }, photoFolder: nil)
        case .photoFolder(let folder):
            return CanonicalExpectedInput(kind: .photos, videos: [], photoFolder: try scanPhotoFolder(folder))
        case .mixed(let videos, let folder):
            return CanonicalExpectedInput(
                kind: .mixed,
                videos: try videos.map { try inspectInputFile(at: $0, relativePath: nil) },
                photoFolder: try scanPhotoFolder(folder)
            )
        }
    }

    static func scanPhotoFolder(_ url: URL) throws -> CanonicalPhotoFolder {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDir), isDir.boolValue,
              let enumerator = FileManager.default.enumerator(
                at: canonical,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              ) else {
            throw finishedProjectError("the expected photo input could not be opened safely")
        }
        let prefix = canonical.path.hasSuffix("/") ? canonical.path : canonical.path + "/"
        var discovered: [CanonicalFile] = []
        for case let item as URL in enumerator {
            let vals = try item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard vals.isSymbolicLink != true else {
                throw finishedProjectError("the expected photo input contains a symbolic link")
            }
            guard vals.isRegularFile == true else { continue }
            let rel = String(item.standardizedFileURL.resolvingSymlinksInPath().path.dropFirst(prefix.count))
            discovered.append(try inspectInputFile(at: item, relativePath: rel, inspectAsPhoto: true))
        }
        discovered.sort { ($0.relativePath ?? "") < ($1.relativePath ?? "") }
        var accepted: [CanonicalFile] = []
        var seen = Set<String>()
        for photo in discovered where photo.isReadablePhoto {
            if seen.insert(photo.sha256).inserted { accepted.append(photo) }
        }
        return CanonicalPhotoFolder(url: canonical, discovered: discovered, accepted: accepted)
    }

    static func inspectInputFile(at url: URL, relativePath: String?, inspectAsPhoto: Bool = false) throws -> CanonicalFile {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_size > 0 else {
            throw finishedProjectError("the expected input is not an ordinary single-link file")
        }
        let sha = try GeometryArtifactStore.sha256(of: url)
        var typeID: String?
        var width: Int?
        var height: Int?
        var orientation: Int?
        var readable = false
        if inspectAsPhoto {
            let opts = [kCGImageSourceShouldCache: false] as CFDictionary
            if let src = CGImageSourceCreateWithURL(url as CFURL, opts),
               CGImageSourceGetCount(src) > 0,
               let t = CGImageSourceGetType(src) as String?,
               PhotoInputPreflight.hasSinglePhotoIfTIFF(src, url: url),
               let props = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil) as? [CFString: Any],
               let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
               w > 0, h > 0 {
                typeID = t
                width = w
                height = h
                orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                readable = PhotoInputPreflight.controlledPhotoExtension(for: t) != nil
                    || UTType(t)?.conforms(to: .rawImage) == true
            }
        }
        return CanonicalFile(
            url: url, relativePath: relativePath, byteCount: st.st_size, sha256: sha,
            typeIdentifier: typeID, pixelWidth: width, pixelHeight: height, orientation: orientation,
            isReadablePhoto: readable, inode: UInt64(st.st_ino), device: UInt64(bitPattern: Int64(st.st_dev))
        )
    }

    static func expectedInputContinuitySnapshot(_ input: CanonicalExpectedInput) -> FinishedProjectExpectedInputContinuitySnapshot {
        var hasher = SHA256()
        func feed(_ s: String) { hasher.update(data: Data(s.utf8)); hasher.update(data: Data([0])) }
        for v in input.videos {
            feed("\(v.device):\(v.inode):\(v.byteCount):\(v.sha256)")
        }
        if let folder = input.photoFolder {
            for p in folder.discovered {
                feed("\(p.relativePath ?? ""):\(p.device):\(p.inode):\(p.byteCount):\(p.sha256)")
            }
        }
        return FinishedProjectExpectedInputContinuitySnapshot(
            fingerprint: hasher.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    static func requireExpectedInput(_ input: InputSpec, canonicalInput: CanonicalExpectedInput) throws {
        switch (canonicalInput.kind, input) {
        case (.photos, .photos(let folder)), (.photos, .dataset(_, let folder)):
            guard folder == "Originals/Photos", canonicalInput.photoFolder != nil else {
                throw finishedProjectError("project.json does not record the controlled photo directory")
            }
        case (.videos, .video(let files)):
            guard files.count == canonicalInput.videos.count, files.allSatisfy({ !($0 as NSString).isAbsolutePath }) else {
                throw finishedProjectError("project.json records an external video path")
            }
        case (.mixed, .mixed(let videos, let folder)):
            guard videos.count == canonicalInput.videos.count,
                  videos.allSatisfy({ !($0 as NSString).isAbsolutePath }),
                  folder == "Originals/Photos",
                  canonicalInput.photoFolder != nil else {
                throw finishedProjectError("project.json records a different mixed input")
            }
        default:
            throw finishedProjectError("project.json records a different input kind")
        }
    }

    static func requireGeometryPlanBinding(_ geometry: GeometryArtifact, plan: ResolvedRunPlan) throws {
        do {
            try GeometryArtifactStore.requireRunPlanBinding(geometry, plan: plan)
        } catch {
            throw finishedProjectError("the geometry artifact does not match the resolved run plan")
        }
    }

    static func requireCanonicalOrientationBinding(
        geometry: GeometryArtifact,
        measured: ColmapResidualAnalyzer.Result,
        plan: ResolvedRunPlan
    ) throws {
        let orderedInput: Bool = switch plan.pairingPolicy {
        case .unorderedRetrieval, .segmentedMixed: false
        case .orderedContinuous, .orderedOrbit, .orderedWalkthrough, .orderedLargeArea: true
        }
        let allowFallback = plan.pairingPolicy == .orderedContinuous || plan.pairingPolicy == .orderedWalkthrough
        let estimated = CanonicalOrientationEstimator.estimate(
            cameras: measured.cameraSamples, orderedImageNames: geometry.orderedImageNames,
            orderedInput: orderedInput, allowCameraUpFallback: allowFallback, deterministicSeed: plan.runSeed
        ).artifact
        guard estimated == geometry.canonicalOrientation else {
            throw finishedProjectError("the canonical orientation does not match the deterministic estimator")
        }
    }

    static func requireCanonicalCameraBinding(
        geometry: GeometryArtifact,
        measured: ColmapResidualAnalyzer.Result,
        plan: ResolvedRunPlan,
        detailProfile: DetailProfile,
        selectedImages: [URL],
        selectedFrameManifest: [PipelineRunner.SelectedFrameMapping],
        importedCameraExpectations: ImportedPoseCameraExpectations?
    ) throws {
        if let imported = importedCameraExpectations {
            guard plan.geometryBackend == .importedPoses,
                  plan.datasetGeometryRoute == .seedTriangulate,
                  geometry.cameraInitializationReceipt == imported.initializationReceipt,
                  geometry.cameraGroupingReceipt?.mode == .preserveExisting,
                  geometry.cameraModel == measured.cameraModel,
                  measured.registeredViewCount > 0,
                  measured.cameraIDsByImageName.count == measured.registeredViewCount else {
                throw finishedProjectError("the canonical cameras do not match the authenticated imported calibration")
            }
            return
        }
        let expectedModel = ResolvedCameraModelPolicy.model(
            detailProfile: detailProfile, capturePath: plan.capturePath, lensProjection: plan.lensProjection
        )
        guard geometry.cameraModel == expectedModel, measured.cameraModel == expectedModel,
              plan.cameraGrouping != .automatic, geometry.cameraGroupingReceipt != nil else {
            throw finishedProjectError("the canonical camera model does not match the resolved run plan")
        }
    }

    static func canonicalFinishedProjectDirectory(_ url: URL) throws -> URL {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              url.pathExtension == "easysplatproj" else {
            throw finishedProjectError("the project root is not an ordinary .easysplatproj directory")
        }
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func uniqueProvenanceRecord(path: String, installation: ToolchainInstallationEvidence) throws -> ToolchainInstallationEvidence.ProvenanceRecord {
        let matches = installation.provenanceRecords.filter { $0.path == path }
        guard matches.count == 1, let record = matches.first else {
            throw finishedProjectError("the authenticated toolchain has duplicate or missing provenance: \(path)")
        }
        return record
    }

    static func uniqueSignedComponent(named name: String, installation: ToolchainInstallationEvidence) -> ToolchainInstallationEvidence.SignedComponent? {
        let matches = installation.signedComponents.filter { $0.name == name }
        return matches.count == 1 ? matches[0] : nil
    }

    static func isLowercaseGitCommit(_ value: String) -> Bool {
        value.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isSafeSelectedImageName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", URL(fileURLWithPath: name).lastPathComponent == name else {
            return false
        }
        return ["jpg", "jpeg", "png"].contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }

    static func requireExactEntries(_ directory: URL, expected: [String]) throws {
        let entries = try ProjectPaths.artifactEntries(in: directory)
        guard entries.count == expected.count, Set(entries.map(\.lastPathComponent)) == Set(expected) else {
            throw finishedProjectError("the retained dataset layout has unexpected entries")
        }
    }

    static func equalOptionalFiniteDouble(_ lhs: Double?, _ rhs: Double?, tolerance: Double) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case (let l?, let r?): l.isFinite && r.isFinite && abs(l - r) <= tolerance
        default: false
        }
    }

    static func finishedProjectError(_ reason: String) -> FinishedProjectArtifactValidationError {
        .invalidProject(reason)
    }
}

private extension ProjectArtifactValidator {
    static func plyHeaderInfo(in data: Data) -> PlyHeaderInfo? {
        guard !data.isEmpty, let bounds = plyHeaderBounds(in: data),
              let header = String(data: data.prefix(bounds.headerEnd), encoding: .utf8) else {
            return nil
        }
        let lines = header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        guard let vertexLine = lines.first(where: { $0.lowercased().hasPrefix("element vertex ") }),
              let raw = vertexLine.split(separator: " ").last,
              let vertexCount = Int(raw), vertexCount > 0 else {
            return nil
        }
        let format = lines.first(where: { $0.lowercased().hasPrefix("format ") })?
            .split(separator: " ").dropFirst().first.map(String.init)?.lowercased() ?? ""
        return PlyHeaderInfo(vertexCount: vertexCount, format: format)
    }

    static func validatedArtifactPlyHeader(in data: Data) -> (info: PlyHeaderInfo, bodyStart: Int, minimumRowBytes: Int)? {
        guard !data.isEmpty, let bounds = plyHeaderBounds(in: data),
              let header = String(data: data.prefix(bounds.headerEnd), encoding: .utf8) else {
            return nil
        }
        let lines = header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces).lowercased() == "ply",
              let format = lines.first(where: { $0.lowercased().hasPrefix("format ") })?
                  .split(separator: " ").dropFirst().first.map(String.init)?.lowercased(),
              ["ascii", "binary_little_endian", "binary_big_endian"].contains(format) else {
            return nil
        }

        var vertexCount: Int?
        var vertexProperties: [String] = []
        var inVertex = false
        var minimumRowBytes = 0
        for line in lines {
            let parts = line.split(separator: " ")
            guard let kw = parts.first?.lowercased() else { continue }
            if kw == "element" {
                inVertex = parts.count >= 3 && parts[1].lowercased() == "vertex"
                if inVertex {
                    guard vertexCount == nil, let count = Int(parts[2]), count > 0, UInt32(exactly: count) != nil else { return nil }
                    vertexCount = count
                }
                continue
            }
            guard inVertex, kw == "property" else { continue }
            guard parts.count >= 3, parts[1].lowercased() != "list", let name = parts.last?.lowercased() else {
                return nil
            }
            guard let size = binaryPropertySize(parts[1].lowercased()) else { return nil }
            minimumRowBytes += format == "ascii" ? 1 : size
            vertexProperties.append(String(name))
        }
        guard let vertexCount, Set(vertexProperties).count == vertexProperties.count else { return nil }
        let props = Set(vertexProperties)
        let required = ["x", "y", "z", "scale_0", "scale_1", "scale_2", "opacity", "rot_0", "rot_1", "rot_2", "rot_3"]
        let hasSH = ["f_dc_0", "f_dc_1", "f_dc_2"].allSatisfy(props.contains)
        let hasRGB = ["red", "green", "blue"].allSatisfy(props.contains)
        guard required.allSatisfy(props.contains), hasSH || hasRGB else { return nil }
        return (PlyHeaderInfo(vertexCount: vertexCount, format: format), bounds.bodyStart, minimumRowBytes)
    }

    static func validatePlyFile(
        at url: URL,
        depth: ProjectArtifactValidationDepth,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> ProjectArtifactStatus {
        if shouldCancel() { throw CancellationError() }
        let fm = FileManager.default
        var isDir = ObjCBool(false)
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return .missing }
        if isDir.boolValue { return .corrupt(reason: "\(url.lastPathComponent) is a directory") }
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= 0 { return .corrupt(reason: "\(url.lastPathComponent) is empty") }
        guard let handle = try? BoundedFileReader.openRegularFile(at: url) else {
            return .corrupt(reason: "failed to read \(url.lastPathComponent)")
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxHeaderBytes)) ?? Data()
        if shouldCancel() { throw CancellationError() }
        guard !data.isEmpty else { return .corrupt(reason: "failed to read \(url.lastPathComponent)") }
        guard let headerBounds = plyHeaderBounds(in: data) else {
            let isPly = String(data: data.prefix(4096), encoding: .utf8)?.lowercased().hasPrefix("ply") == true
            return .corrupt(reason: isPly ? "\(url.lastPathComponent) is missing end_header" : "\(url.lastPathComponent) is not a PLY file")
        }
        guard let header = String(data: data.prefix(headerBounds.headerEnd), encoding: .utf8) else {
            return .corrupt(reason: "\(url.lastPathComponent) is not valid UTF-8 near header")
        }
        guard header.lowercased().hasPrefix("ply") else {
            return .corrupt(reason: "\(url.lastPathComponent) is not a PLY file")
        }
        let lines = header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init)
        guard let vertexLine = lines.first(where: { $0.lowercased().hasPrefix("element vertex ") }),
              let rawCount = vertexLine.split(separator: " ").last,
              let vertexCount = Int(rawCount), vertexCount > 0 else {
            return .corrupt(reason: "\(url.lastPathComponent) has invalid vertex count")
        }
        guard let format = lines.first(where: { $0.lowercased().hasPrefix("format ") })?.split(separator: " ").dropFirst().first?.lowercased() else {
            return .corrupt(reason: "\(url.lastPathComponent) is missing PLY format")
        }

        var vertexProperties: [(name: String, type: String)] = []
        var inVertex = false
        var seenVertexElement = false
        for line in lines {
            let parts = line.split(separator: " ")
            guard let first = parts.first?.lowercased() else { continue }
            if first == "element" {
                inVertex = parts.count >= 2 && parts[1].lowercased() == "vertex"
                if inVertex {
                    if seenVertexElement {
                        return .corrupt(reason: "\(url.lastPathComponent) has duplicate vertex element")
                    }
                    seenVertexElement = true
                }
                continue
            }
            guard inVertex, first == "property" else { continue }
            if parts.count >= 5, parts[1].lowercased() == "list" {
                return .corrupt(reason: "\(url.lastPathComponent) has unsupported list property in vertex element")
            }
            guard parts.count >= 3 else { continue }
            vertexProperties.append((String(parts.last?.lowercased() ?? ""), String(parts[1].lowercased())))
        }
        let props = Set(vertexProperties.map(\.name))
        for req in ["x", "y", "z"] where !props.contains(req) {
            return .corrupt(reason: "\(url.lastPathComponent) is missing Gaussian splat property \(req)")
        }
        let hasSH = ["f_dc_0", "f_dc_1", "f_dc_2"].allSatisfy(props.contains)
        let hasRGB = ["red", "green", "blue"].allSatisfy(props.contains)
        if !hasSH && !hasRGB {
            return .corrupt(reason: "\(url.lastPathComponent) is missing Gaussian splat property f_dc_0")
        }
        for req in ["scale_0", "scale_1", "scale_2", "opacity", "rot_0", "rot_1", "rot_2", "rot_3"] where !props.contains(req) {
            return .corrupt(reason: "\(url.lastPathComponent) is missing Gaussian splat property \(req)")
        }

        let bodyStart = headerBounds.bodyStart
        let body = data[min(bodyStart, data.count)...]
        if body.drop(while: { $0 == 10 || $0 == 13 || $0 == 32 || $0 == 9 }).isEmpty && size <= Int64(data.count) {
            return .corrupt(reason: "\(url.lastPathComponent) has no vertex data")
        }

        switch format {
        case "ascii":
            if depth == .quick { return .valid }
            if let corrupt = try validateAsciiVertexBody(handle: handle, at: url, bodyStart: bodyStart, vertexCount: vertexCount, vertexProperties: vertexProperties, shouldCancel: shouldCancel) {
                return corrupt
            }
        case "binary_little_endian", "binary_big_endian":
            var stride: Int64 = 0
            for prop in vertexProperties {
                guard let propSize = binaryPropertySize(prop.type) else {
                    return .corrupt(reason: "\(url.lastPathComponent) has unsupported binary vertex property type")
                }
                stride += Int64(propSize)
            }
            guard stride > 0 else { return .corrupt(reason: "\(url.lastPathComponent) has unsupported binary vertex property type") }
            let (required, overflow) = stride.multipliedReportingOverflow(by: Int64(vertexCount))
            guard !overflow else { return .corrupt(reason: "\(url.lastPathComponent) vertex byte count is too large") }
            let available = size - Int64(bodyStart)
            guard available >= required else {
                return .corrupt(reason: "\(url.lastPathComponent) expected at least \(required) vertex bytes, found \(max(0, available))")
            }
            if depth == .full,
               let corrupt = try validateBinaryVertexBody(handle: handle, label: url.lastPathComponent, bodyStart: bodyStart, vertexCount: vertexCount, vertexProperties: vertexProperties, littleEndian: format == "binary_little_endian", shouldCancel: shouldCancel) {
                return corrupt
            }
        default:
            return .corrupt(reason: "\(url.lastPathComponent) has unsupported PLY format \(format)")
        }

        if depth == .full {
            let probe = ViewerPlyCompatibilityProbe()
            SplatPLYSceneReader(url).read(to: probe, shouldCancel: shouldCancel)
            switch probe.state {
            case .failed(let error):
                if error is CancellationError { throw CancellationError() }
                if shouldCancel() { throw CancellationError() }
                return .corrupt(reason: "\(url.lastPathComponent) cannot be opened by the splat viewer: \(error?.localizedDescription ?? "unknown reader failure")")
            case .reading:
                if shouldCancel() { throw CancellationError() }
                return .corrupt(reason: "\(url.lastPathComponent) cannot be opened by the splat viewer: unknown reader failure")
            case .finished:
                if shouldCancel() { throw CancellationError() }
            }
        }
        return .valid
    }

    static func plyHeaderBounds(in data: Data) -> (headerEnd: Int, bodyStart: Int)? {
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            var lineEnd = lineStart
            while lineEnd < data.endIndex, data[lineEnd] != 10, data[lineEnd] != 13 { lineEnd += 1 }
            let line = String(decoding: data[lineStart..<lineEnd], as: UTF8.self)
            var next = lineEnd
            if next < data.endIndex {
                if data[next] == 13 {
                    next += 1
                    if next < data.endIndex, data[next] == 10 { next += 1 }
                } else if data[next] == 10 {
                    next += 1
                }
            }
            if line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "end_header" {
                return (lineEnd, next)
            }
            guard lineEnd < data.endIndex else { break }
            lineStart = next
        }
        return nil
    }

    static func validateAsciiVertexBody(
        handle: FileHandle,
        at url: URL,
        bodyStart: Int,
        vertexCount: Int,
        vertexProperties: [(name: String, type: String)],
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> ProjectArtifactStatus? {
        try handle.seek(toOffset: UInt64(bodyStart))
        var rowCount = 0
        var carry = ""

        func consume(_ row: String) -> ProjectArtifactStatus? {
            let trimmed = row.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            rowCount += 1
            let cols = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard cols.count >= vertexProperties.count else {
                return .corrupt(reason: "\(url.lastPathComponent) has incomplete vertex data")
            }
            for (i, prop) in vertexProperties.enumerated() where !asciiValue(String(cols[i]), isValidFor: prop.type) {
                return .corrupt(reason: "\(url.lastPathComponent) has invalid vertex value for \(prop.name)")
            }
            return nil
        }

        while rowCount < vertexCount {
            if shouldCancel() { throw CancellationError() }
            guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
            carry += String(decoding: chunk, as: UTF8.self)
            if carry.utf8.count > maxAsciiVertexRowBytes, !carry.contains("\n"), !carry.contains("\r") {
                return .corrupt(reason: "\(url.lastPathComponent) has an oversized vertex row")
            }
            let parts = carry.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
            let endsWithNL = carry.last == "\n" || carry.last == "\r"
            for row in (endsWithNL ? parts[...] : parts.dropLast()) {
                if let err = consume(String(row)) { return err }
                if rowCount >= vertexCount { return nil }
            }
            carry = endsWithNL ? "" : String(parts.last ?? "")
        }
        if rowCount < vertexCount, let err = consume(carry) { return err }
        guard rowCount >= vertexCount else {
            return .corrupt(reason: "\(url.lastPathComponent) expected \(vertexCount) vertices, found \(rowCount)")
        }
        return nil
    }

    static func validateBinaryVertexBody(
        handle: FileHandle,
        label: String,
        bodyStart: Int,
        vertexCount: Int,
        vertexProperties: [(name: String, type: String)],
        littleEndian: Bool,
        shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> ProjectArtifactStatus? {
        var stride = 0
        var floats: [(name: String, isDouble: Bool, offset: Int)] = []
        for prop in vertexProperties {
            guard let size = binaryPropertySize(prop.type) else {
                return .corrupt(reason: "\(label) has unsupported binary vertex property type")
            }
            if ["float", "float32", "double", "float64"].contains(prop.type) {
                floats.append((prop.name, size == 8, stride))
            }
            stride += size
        }
        guard stride > 0 else { return .corrupt(reason: "\(label) has unsupported binary vertex property type") }
        let packedFloats = littleEndian && floats.count * 4 == stride
        try handle.seek(toOffset: UInt64(bodyStart))
        var carry = Data()
        var verticesRead = 0
        while verticesRead < vertexCount {
            if shouldCancel() { throw CancellationError() }
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty, carry.count < stride {
                return .corrupt(reason: "\(label) expected \(vertexCount) binary vertices, found \(verticesRead)")
            }
            carry.append(chunk)
            let count = min(vertexCount - verticesRead, carry.count / stride)
            if count == 0 { continue }
            var badProp: String?
            carry.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let ptr = raw.baseAddress else { return }
                // Native output is packed Float32. PLY headers need not end on a word boundary.
                if packedFloats {
                    var offset = 0
                    while offset < count * stride {
                        let bits = ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                        guard Float(bitPattern: UInt32(littleEndian: bits)).isFinite else {
                            badProp = floats[(offset % stride) / 4].name
                            return
                        }
                        offset += 4
                    }
                    return
                }
                for rec in 0..<count {
                    let base = rec * stride
                    for prop in floats {
                        let offset = base + prop.offset
                        if prop.isDouble {
                            let bits = ptr.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                            if Double(bitPattern: littleEndian ? UInt64(littleEndian: bits) : UInt64(bigEndian: bits)).isFinite { continue }
                        } else {
                            let bits = ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                            if Float(bitPattern: littleEndian ? UInt32(littleEndian: bits) : UInt32(bigEndian: bits)).isFinite { continue }
                        }
                        badProp = prop.name
                        return
                    }
                }
            }
            if let badProp { return .corrupt(reason: "\(label) has invalid vertex value for \(badProp)") }
            carry.removeFirst(count * stride)
            verticesRead += count
        }
        return nil
    }

    static func binaryPropertySize(_ type: String) -> Int? {
        switch type {
        case "char", "uchar", "int8", "uint8": 1
        case "short", "ushort", "int16", "uint16": 2
        case "int", "uint", "int32", "uint32", "float", "float32": 4
        case "double", "float64": 8
        default: nil
        }
    }

    static func asciiValue(_ value: String, isValidFor type: String) -> Bool {
        switch type {
        case "char", "int8", "short", "int16", "int", "int32": Int64(value) != nil
        case "uchar", "uint8", "ushort", "uint16", "uint", "uint32": UInt64(value) != nil
        case "float", "float32", "double", "float64": Double(value)?.isFinite == true
        default: false
        }
    }
}

private final class PlyMeasurementMemo: @unchecked Sendable {
    static let shared = PlyMeasurementMemo()
    private let lock = NSLock()
    private var entries: [ValidatedPlyArtifactEvidence] = []

    func hasCandidate(byteCount: UInt64, header: PlyHeaderInfo) -> Bool {
        lock.withLock {
            entries.contains { $0.byteCount == byteCount && $0.vertexCount == header.vertexCount && $0.format == header.format }
        }
    }

    func evidence(for digest: String) -> ValidatedPlyArtifactEvidence? {
        lock.withLock { entries.first { $0.sha256 == digest } }
    }

    func store(_ evidence: ValidatedPlyArtifactEvidence) {
        lock.withLock {
            guard !entries.contains(where: { $0.sha256 == evidence.sha256 }) else { return }
            if entries.count >= 16 { entries.removeFirst() }
            entries.append(evidence)
        }
    }
}
