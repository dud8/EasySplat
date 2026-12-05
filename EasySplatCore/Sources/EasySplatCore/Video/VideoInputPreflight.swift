import CoreGraphics
import CoreMedia
import CryptoKit
import Darwin
import Foundation

public struct VideoInputPreflightLimits: Equatable, Sendable {
    public var maximumVideoCount: Int
    public var maximumTotalBytes: Int64
    public var minimumFreeSpaceReserveBytes: Int64
    public var maximumConcurrentDecoders: Int

    public init(
        maximumVideoCount: Int = 64,
        maximumTotalBytes: Int64 = 512 * 1_024 * 1_024 * 1_024,
        minimumFreeSpaceReserveBytes: Int64 = 1_024 * 1_024 * 1_024,
        maximumConcurrentDecoders: Int = 2
    ) {
        self.maximumVideoCount = maximumVideoCount
        self.maximumTotalBytes = maximumTotalBytes
        self.minimumFreeSpaceReserveBytes = minimumFreeSpaceReserveBytes
        self.maximumConcurrentDecoders = min(2, maximumConcurrentDecoders)
    }

    var isValid: Bool {
        maximumVideoCount > 0
            && maximumTotalBytes > 0
            && minimumFreeSpaceReserveBytes >= 0
            && maximumConcurrentDecoders > 0
            && maximumConcurrentDecoders <= 2
    }
}

public enum VideoInputPreflightIssue: Equatable, Sendable {
    case noVideosSelected
    case sourceUnavailable
    case accessDenied
    case symbolicLink
    case notRegularFile
    case emptyFile
    case duplicateSource(firstIndex: Int)
    case sourceChanged
    case unreadableMedia
    case noUsableVideoTrack
    case decodeFailed
    case tooManyVideos(maximum: Int)
    case totalBytesExceeded(maximum: Int64)
    case insufficientSpace(required: Int64, available: Int64)
    case invalidLimits
    case invalidTrim
    case stagingUnavailable
    case capacityUnavailable
    case copyFailed
    case unsupportedSpherical(UnsupportedSphericalMediaIssue)
}

public struct VideoInputRejection: Equatable, Sendable {
    public let index: Int
    public let safeDisplayName: String
    public let issue: VideoInputPreflightIssue
    public let technicalDetails: String?

    public init(
        index: Int,
        safeDisplayName: String,
        issue: VideoInputPreflightIssue,
        technicalDetails: String? = nil
    ) {
        self.index = index
        self.safeDisplayName = safeDisplayName
        self.issue = issue
        self.technicalDetails = technicalDetails
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index
            && lhs.safeDisplayName == rhs.safeDisplayName
            && lhs.issue == rhs.issue
    }
}

public struct VideoInputPreflightFailure: Error, Equatable, Sendable {
    public let rejectedVideos: [VideoInputRejection]

    public init(rejectedVideos: [VideoInputRejection]) {
        self.rejectedVideos = rejectedVideos
    }
}

struct VideoInputAnalysisEvidence: Equatable, Sendable {
    let trackID: Int32
    let pixelWidth: Int
    let pixelHeight: Int
    let durationSeconds: Double
    let nominalFrameRate: Double
    let isHDR: Bool
    let decodedFrameCount: Int
    let preferredTransform: CGAffineTransform
    let candidates: [TimedFrameCandidate]
    let hadRepairedTimestamps: Bool
    let trim: VideoInputTrim?
}

public enum VideoInputIntegrityHandoffError: Error, Equatable, Sendable {
    case unavailable
    case alreadyIssued
    case alreadyConsumed
    case discarded
    case filesystemChanged
}

public final class VideoInputIntegrityHandoff: @unchecked Sendable {
    private enum State {
        case prepared
        case consumed
        case discarded
    }

    private let lock = NSLock()
    private var state = State.prepared

    fileprivate init() {}

    func consumeAfterSuccessorArmed() throws {
        try lock.withLock {
            switch state {
            case .consumed:
                throw VideoInputIntegrityHandoffError.alreadyConsumed
            case .discarded:
                throw VideoInputIntegrityHandoffError.discarded
            case .prepared:
                state = .consumed
            }
        }
    }

    public func discard() {
        lock.withLock {
            if state == .prepared {
                state = .discarded
            }
        }
    }
}

public final class PreparedVideoInput: @unchecked Sendable {
    public struct Video: Equatable, Sendable {
        public let index: Int
        public let safeDisplayName: String
        public let stagedURL: URL
        public let byteCount: Int64
        public let sha256: String
        public let trackID: Int32
        public let pixelWidth: Int
        public let pixelHeight: Int
        public let durationSeconds: Double
        public let nominalFrameRate: Double
        public let isHDR: Bool
        public let decodedFrameCount: Int
        public let transformA: Double
        public let transformB: Double
        public let transformC: Double
        public let transformD: Double
        public let transformTX: Double
        public let transformTY: Double
        public let clipGroupID: String
        public let analysisPolicy: VideoFrameAnalysisPolicy
        public var trim: VideoInputTrim? { analysisEvidence.trim }
        let analysisEvidence: VideoInputAnalysisEvidence

        fileprivate init(
            index: Int,
            safeDisplayName: String,
            stagedURL: URL,
            byteCount: Int64,
            sha256: String,
            analysis: VideoInputAnalysisEvidence,
            clipGroupID: String,
            analysisPolicy: VideoFrameAnalysisPolicy
        ) {
            self.index = index
            self.safeDisplayName = safeDisplayName
            self.stagedURL = stagedURL
            self.byteCount = byteCount
            self.sha256 = sha256
            self.trackID = analysis.trackID
            self.pixelWidth = analysis.pixelWidth
            self.pixelHeight = analysis.pixelHeight
            self.durationSeconds = analysis.durationSeconds
            self.nominalFrameRate = analysis.nominalFrameRate
            self.isHDR = analysis.isHDR
            self.decodedFrameCount = analysis.decodedFrameCount
            self.transformA = analysis.preferredTransform.a
            self.transformB = analysis.preferredTransform.b
            self.transformC = analysis.preferredTransform.c
            self.transformD = analysis.preferredTransform.d
            self.transformTX = analysis.preferredTransform.tx
            self.transformTY = analysis.preferredTransform.ty
            self.clipGroupID = clipGroupID
            self.analysisPolicy = analysisPolicy
            self.analysisEvidence = analysis
        }

        func replacingURL(_ url: URL) -> Video {
            Video(
                index: index,
                safeDisplayName: safeDisplayName,
                stagedURL: url,
                byteCount: byteCount,
                sha256: sha256,
                analysis: analysisEvidence,
                clipGroupID: clipGroupID,
                analysisPolicy: analysisPolicy
            )
        }
    }

    public let stagingRoot: URL
    public let videos: [Video]
    private let stagingContainer: URL
    private let requiredFreeBytesAtAdoption: Int64
    private let availableCapacity: @Sendable (URL) throws -> Int64
    private let lock = NSLock()
    private var state = State.active
    private var adoptedVideos: [Video]?
    private var integrityHandoffIssued = false

    private enum State {
        case active
        case adopting
        case adopted
        case discarded
    }

    fileprivate init(
        stagingContainer: URL,
        stagingRoot: URL,
        videos: [Video],
        requiredFreeBytesAtAdoption: Int64,
        availableCapacity: @escaping @Sendable (URL) throws -> Int64
    ) {
        self.stagingContainer = stagingContainer
        self.stagingRoot = stagingRoot
        self.videos = videos
        self.requiredFreeBytesAtAdoption = requiredFreeBytesAtAdoption
        self.availableCapacity = availableCapacity
    }

    deinit {
        discard()
    }

    public func discard() {
        let shouldDiscard = lock.withLock { () -> Bool in
            guard state == .active else { return false }
            state = .discarded
            return true
        }
        guard shouldDiscard else { return }
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    public func adopt(into originalsURL: URL) throws -> [Video] {
        try Task.checkCancellation()
        if let existing = lock.withLock({ state == .adopted ? adoptedVideos : nil }) {
            return existing
        }
        let mayAdopt = lock.withLock { () -> Bool in
            guard state == .active else { return false }
            state = .adopting
            return true
        }
        guard mayAdopt else { throw CocoaError(.fileWriteFileExists) }

        var didMove = false
        do {
            let projectPaths = ProjectPaths(root: originalsURL.deletingLastPathComponent())
            try projectPaths.validateRootDirectory()
            guard originalsURL.standardizedFileURL.path
                    == projectPaths.originalsURL.standardizedFileURL.path else {
                throw Self.failure(for: videos, issue: .stagingUnavailable)
            }
            var destStat = stat()
            guard lstat(originalsURL.path, &destStat) != 0, errno == ENOENT else {
                throw Self.failure(for: videos, issue: .stagingUnavailable)
            }
            let available: Int64
            do {
                available = try availableCapacity(stagingContainer)
            } catch {
                throw Self.failure(for: videos, issue: .capacityUnavailable)
            }
            guard available >= 0 else {
                throw Self.failure(for: videos, issue: .capacityUnavailable)
            }
            guard available >= requiredFreeBytesAtAdoption else {
                throw Self.failure(
                    for: videos,
                    issue: .insufficientSpace(required: requiredFreeBytesAtAdoption, available: available)
                )
            }
            try Task.checkCancellation()
            try Self.moveStagingRoot(stagingRoot, to: originalsURL, videos: videos)
            didMove = true
            let adopted = videos.map {
                $0.replacingURL(originalsURL.appendingPathComponent($0.stagedURL.lastPathComponent))
            }
            lock.withLock {
                adoptedVideos = adopted
                state = .adopted
            }
            return adopted
        } catch {
            if !didMove {
                lock.withLock {
                    if state == .adopting { state = .active }
                }
            }
            throw error
        }
    }

    public func takeIntegrityHandoff() throws -> VideoInputIntegrityHandoff {
        try lock.withLock {
            guard state == .adopted else { throw VideoInputIntegrityHandoffError.unavailable }
            guard !integrityHandoffIssued else { throw VideoInputIntegrityHandoffError.alreadyIssued }
            integrityHandoffIssued = true
            return VideoInputIntegrityHandoff()
        }
    }

    private static func moveStagingRoot(
        _ sourceRoot: URL,
        to destinationRoot: URL,
        videos: [Video]
    ) throws {
        let srcParent = Darwin.open(
            sourceRoot.deletingLastPathComponent().path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard srcParent >= 0 else { throw failure(for: videos, issue: .stagingUnavailable) }
        defer { Darwin.close(srcParent) }

        let dstParent = Darwin.open(
            destinationRoot.deletingLastPathComponent().path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard dstParent >= 0 else { throw failure(for: videos, issue: .stagingUnavailable) }
        defer { Darwin.close(dstParent) }

        let renamed = sourceRoot.lastPathComponent.withCString { srcName in
            destinationRoot.lastPathComponent.withCString { dstName in
                renameatx_np(srcParent, srcName, dstParent, dstName, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY))
            }
        }
        guard renamed == 0 else {
            throw failure(for: videos, issue: .copyFailed, details: "renameatx_np errno=\(errno)")
        }
        _ = fsync(srcParent)
        _ = fsync(dstParent)
    }

    private static func failure(
        for videos: [Video],
        issue: VideoInputPreflightIssue,
        details: String? = nil
    ) -> VideoInputPreflightFailure {
        VideoInputPreflightFailure(rejectedVideos: [VideoInputRejection(
            index: videos.first?.index ?? 0,
            safeDisplayName: videos.first?.safeDisplayName ?? "Video 1",
            issue: issue,
            technicalDetails: details
        )])
    }
}

public struct VideoInputPreflight: Sendable {
    typealias AvailableCapacity = @Sendable (URL) throws -> Int64
    typealias Analyze = @Sendable (URL, FrameExtractionOptions) async throws -> VideoInputAnalysisEvidence
    typealias ProjectionProbe = @Sendable (URL) async throws -> NativeVideoProjectionInspection?

    static let stagingParentName = ".easysplat-input-staging"
    static let progressByteStride: Int64 = 64 * 1_024 * 1_024

    @TaskLocal static var analysisProgress: (@Sendable (Double) -> Void)?

    public let limits: VideoInputPreflightLimits
    private let availableCapacity: AvailableCapacity
    private let analyze: Analyze
    private let projectionProbe: ProjectionProbe

    public static func requiredAtomicWorkspaceReserveBytes(
        keyframeBudget: Int,
        maximumImageDimension: Int,
        maximumFeatureCount: Int = 8_192,
        maximumMatchCount: Int = 8_192,
        retrievalCandidateCount: Int = 20
    ) -> Int64 {
        let floor: Int64 = 4 * 1_024 * 1_024 * 1_024
        let trainerAtomicPublication: Int64 = 2 * 1_024 * 1_024 * 1_024
        guard keyframeBudget > 0,
              maximumImageDimension > 0,
              maximumFeatureCount > 0,
              maximumMatchCount > 0,
              retrievalCandidateCount > 0 else {
            return Int64.max
        }

        func product(_ values: [Int64]) -> Int64? {
            var result: Int64 = 1
            for value in values {
                let (next, overflow) = result.multipliedReportingOverflow(by: value)
                guard !overflow else { return nil }
                result = next
            }
            return result
        }
        func sum(_ values: [Int64]) -> Int64? {
            var result: Int64 = 0
            for value in values {
                let (next, overflow) = result.addingReportingOverflow(value)
                guard !overflow else { return nil }
                result = next
            }
            return result
        }

        let frames = Int64(keyframeBudget)
        let dimension = Int64(maximumImageDimension)
        let features = Int64(maximumFeatureCount)
        let matches = Int64(min(maximumFeatureCount, maximumMatchCount))
        let candidates = Int64(retrievalCandidateCount)
        guard let encodedFramePixels = product([frames, dimension, dimension]),
              let featureBytes = product([frames, features, 160]),
              let matchBytes = product([frames, candidates, matches, 8]) else {
            return Int64.max
        }
        let selectedFrameBytes = encodedFramePixels / 4
        guard let measuredTerms = sum([selectedFrameBytes, featureBytes, matchBytes, trainerAtomicPublication]),
              let withHalfMargin = sum([measuredTerms, measuredTerms / 2]) else {
            return Int64.max
        }
        return max(floor, withHalfMargin)
    }

    public init(limits: VideoInputPreflightLimits = .init()) {
        self.init(
            limits: limits,
            availableCapacity: Self.defaultAvailableCapacity,
            analyze: Self.defaultAnalyze,
            projectionProbe: { try await NativeProjectionMetadataProbe.inspection(inVideoAt: $0) }
        )
    }

    init(
        limits: VideoInputPreflightLimits,
        availableCapacity: @escaping AvailableCapacity,
        analyze: @escaping Analyze,
        projectionProbe: @escaping ProjectionProbe = { _ in nil }
    ) {
        self.limits = limits
        self.availableCapacity = availableCapacity
        self.analyze = analyze
        self.projectionProbe = projectionProbe
    }

    public func prepare(
        videoURLs: [URL],
        trims: [VideoTrimRange?] = [],
        stagingParent: URL,
        requiredAtomicWorkspaceReserveBytes: Int64 = 8 * 1_024 * 1_024 * 1_024,
        analysisPolicy: VideoFrameAnalysisPolicy = VideoFrameAnalysisPolicy(
            targetFrameCeiling: 1,
            targetFPS: 1
        ),
        pairingPolicy: ResolvedPairingPolicy = .orderedContinuous,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> PreparedVideoInput {
        try Task.checkCancellation()
        guard !videoURLs.isEmpty else {
            throw VideoInputPreflightFailure(rejectedVideos: [VideoInputRejection(
                index: 0, safeDisplayName: "Video 1", issue: .noVideosSelected
            )])
        }
        guard limits.isValid, analysisPolicy.isValid, requiredAtomicWorkspaceReserveBytes >= 0 else {
            throw makeFailure(index: 0, url: videoURLs[0], issue: .invalidLimits)
        }
        guard videoURLs.count <= limits.maximumVideoCount else {
            throw makeFailure(
                index: limits.maximumVideoCount,
                url: videoURLs[limits.maximumVideoCount],
                issue: .tooManyVideos(maximum: limits.maximumVideoCount)
            )
        }
        guard trims.isEmpty || trims.count == videoURLs.count else {
            throw makeFailure(index: 0, url: videoURLs[0], issue: .invalidTrim)
        }
        let requestedTrims = trims.isEmpty
            ? [VideoTrimRange?](repeating: nil, count: videoURLs.count)
            : trims
        for (index, trim) in requestedTrims.enumerated() {
            if let trim, !trim.isValid(durationSeconds: .greatestFiniteMagnitude) {
                throw makeFailure(index: index, url: videoURLs[index], issue: .invalidTrim)
            }
        }

        let sources = try inspectSources(videoURLs)
        let reserve = max(limits.minimumFreeSpaceReserveBytes, requiredAtomicWorkspaceReserveBytes)
        let required = try checkedRequiredBytes(for: sources, reserve: reserve)

        let stagingContainer: URL
        let stagingRoot: URL
        do {
            stagingContainer = try Self.ensureStagingContainer(beside: stagingParent)
            Self.cleanupStaleRuns(in: stagingContainer)
            let available = try availableCapacity(stagingContainer)
            guard available >= 0 else {
                throw makeFailure(index: 0, url: videoURLs[0], issue: .capacityUnavailable)
            }
            guard available >= required else {
                throw makeFailure(
                    index: 0,
                    url: videoURLs[0],
                    issue: .insufficientSpace(required: required, available: max(0, available))
                )
            }
            stagingRoot = try Self.createStagingRoot(in: stagingContainer)
        } catch let failure as VideoInputPreflightFailure {
            throw failure
        } catch {
            throw makeFailure(index: 0, url: videoURLs[0], issue: .stagingUnavailable)
        }

        var shouldClean = true
        defer {
            if shouldClean {
                try? FileManager.default.removeItem(at: stagingRoot)
            }
        }

        var snapshots: [Snapshot] = []
        snapshots.reserveCapacity(sources.count)
        let totalWork = max(1, Double(sources.reduce(Int64(0)) { $0 + $1.size }))
        var doneWork: Int64 = 0
        var reportedWork: Int64 = 0
        for source in sources {
            try Task.checkCancellation()
            let message = "Copying video \(source.index + 1) of \(sources.count)"
            progress(0.45 * Double(doneWork) / totalWork, message)
            do {
                let snapshot = try stageSource(source, to: stagingRoot) { count in
                    doneWork += Int64(count)
                    guard doneWork - reportedWork >= Self.progressByteStride else { return }
                    reportedWork = doneWork
                    progress(0.45 * min(1, Double(doneWork) / totalWork), message)
                }
                snapshots.append(snapshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as VideoInputPreflightFailure {
                throw failure
            } catch {
                throw makeFailure(
                    index: source.index,
                    name: source.safeDisplayName,
                    issue: .copyFailed,
                    details: error.localizedDescription
                )
            }
        }

        var firstIndexByDigest: [String: Int] = [:]
        var duplicateRejections: [VideoInputRejection] = []
        for snapshot in snapshots {
            if let firstIndex = firstIndexByDigest[snapshot.sha256] {
                duplicateRejections.append(VideoInputRejection(
                    index: snapshot.source.index,
                    safeDisplayName: snapshot.source.safeDisplayName,
                    issue: .duplicateSource(firstIndex: firstIndex)
                ))
            } else {
                firstIndexByDigest[snapshot.sha256] = snapshot.source.index
            }
        }
        if !duplicateRejections.isEmpty {
            throw VideoInputPreflightFailure(rejectedVideos: duplicateRejections)
        }

        let analyses = try await analyzeSnapshots(
            snapshots,
            options: analysisPolicy.extractionOptions,
            trims: requestedTrims,
            maximumConcurrentDecoders: analysisPolicy.maximumConcurrentDecoders,
            progress: progress
        )
        let clipIdentities: [Int: VideoClipIdentity]
        do {
            clipIdentities = Dictionary(
                uniqueKeysWithValues: try VideoClipIdentityResolver.resolve(
                    sourceSHA256s: snapshots.map(\.sha256),
                    pairingPolicy: pairingPolicy
                ).map { ($0.sourceIndex, $0) }
            )
        } catch {
            throw makeFailure(index: 0, url: videoURLs[0], issue: .sourceChanged)
        }

        let videos = zip(snapshots, analyses).map { snapshot, analysis in
            PreparedVideoInput.Video(
                index: snapshot.source.index,
                safeDisplayName: snapshot.source.safeDisplayName,
                stagedURL: snapshot.url,
                byteCount: snapshot.source.size,
                sha256: snapshot.sha256,
                analysis: analysis,
                clipGroupID: clipIdentities[snapshot.source.index]!.groupID,
                analysisPolicy: analysisPolicy
            )
        }
        progress(1, "Videos are ready")
        shouldClean = false
        return PreparedVideoInput(
            stagingContainer: stagingContainer,
            stagingRoot: stagingRoot,
            videos: videos,
            requiredFreeBytesAtAdoption: reserve,
            availableCapacity: availableCapacity
        )
    }

    private struct Source: Sendable {
        let index: Int
        let url: URL
        let safeDisplayName: String
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let controlledExtension: String
    }

    private struct Snapshot: Sendable {
        let source: Source
        let url: URL
        let sha256: String
    }

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private func inspectSources(_ urls: [URL]) throws -> [Source] {
        var sources: [Source] = []
        var identities: [FileIdentity: Int] = [:]
        var total: Int64 = 0
        var rejections: [VideoInputRejection] = []
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            do {
                let source = try inspectSource(url, index: index)
                let identity = FileIdentity(device: source.device, inode: source.inode)
                if let firstIndex = identities[identity] {
                    rejections.append(VideoInputRejection(
                        index: index, safeDisplayName: source.safeDisplayName,
                        issue: .duplicateSource(firstIndex: firstIndex)
                    ))
                    continue
                }
                identities[identity] = index
                let (nextTotal, overflow) = total.addingReportingOverflow(source.size)
                if overflow || nextTotal > limits.maximumTotalBytes {
                    rejections.append(VideoInputRejection(
                        index: index, safeDisplayName: source.safeDisplayName,
                        issue: .totalBytesExceeded(maximum: limits.maximumTotalBytes)
                    ))
                    continue
                }
                total = nextTotal
                sources.append(source)
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as VideoInputPreflightFailure {
                rejections.append(contentsOf: failure.rejectedVideos)
            } catch {
                rejections.append(VideoInputRejection(
                    index: index,
                    safeDisplayName: Self.safeDisplayName(for: url, fallbackIndex: index),
                    issue: .sourceUnavailable
                ))
            }
        }
        if !rejections.isEmpty {
            throw VideoInputPreflightFailure(rejectedVideos: rejections.sorted { $0.index < $1.index })
        }
        return sources
    }

    private static func issueForFailedCall(
        otherwise fallback: @autoclosure () -> VideoInputPreflightIssue
    ) -> VideoInputPreflightIssue {
        let code = errno
        return (code == EACCES || code == EPERM) ? .accessDenied : fallback()
    }

    private func inspectSource(_ url: URL, index: Int) throws -> Source {
        let name = Self.safeDisplayName(for: url, fallbackIndex: index)
        guard url.isFileURL else {
            throw makeFailure(index: index, name: name, issue: .sourceUnavailable)
        }
        var pathStat = stat()
        guard lstat(url.path, &pathStat) == 0 else {
            throw makeFailure(index: index, name: name, issue: Self.issueForFailedCall(otherwise: .sourceUnavailable))
        }
        if (pathStat.st_mode & S_IFMT) == S_IFLNK {
            throw makeFailure(index: index, name: name, issue: .symbolicLink)
        }
        guard (pathStat.st_mode & S_IFMT) == S_IFREG else {
            throw makeFailure(index: index, name: name, issue: .notRegularFile)
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw makeFailure(index: index, name: name, issue: Self.issueForFailedCall(otherwise: .sourceUnavailable))
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_dev == pathStat.st_dev,
              st.st_ino == pathStat.st_ino,
              st.st_nlink > 0 else {
            throw makeFailure(index: index, name: name, issue: .sourceChanged)
        }
        guard st.st_size > 0 else {
            throw makeFailure(index: index, name: name, issue: .emptyFile)
        }
        return Source(
            index: index,
            url: url,
            safeDisplayName: name,
            device: st.st_dev,
            inode: st.st_ino,
            size: st.st_size,
            modifiedSeconds: st.st_mtimespec.tv_sec,
            modifiedNanoseconds: st.st_mtimespec.tv_nsec,
            controlledExtension: Self.controlledExtension(for: url)
        )
    }

    private func checkedRequiredBytes(for sources: [Source], reserve: Int64) throws -> Int64 {
        let total = sources.reduce(into: Int64(0)) { $0 += $1.size }
        let (required, overflow) = total.addingReportingOverflow(reserve)
        guard !overflow else {
            throw makeFailure(
                index: 0,
                name: sources[0].safeDisplayName,
                issue: .insufficientSpace(required: Int64.max, available: 0)
            )
        }
        return required
    }

    private func stageSource(
        _ source: Source,
        to stagingRoot: URL,
        onBytes: (Int) -> Void
    ) throws -> Snapshot {
        let input = Darwin.open(source.url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else {
            throw makeFailure(
                index: source.index,
                name: source.safeDisplayName,
                issue: Self.issueForFailedCall(otherwise: .sourceUnavailable)
            )
        }
        defer { Darwin.close(input) }

        var initial = stat()
        guard fstat(input, &initial) == 0, Self.matches(initial, source: source) else {
            throw makeFailure(index: source.index, name: source.safeDisplayName, issue: .sourceChanged)
        }

        let dirFd = Darwin.open(stagingRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFd >= 0 else {
            throw makeFailure(index: source.index, name: source.safeDisplayName, issue: .stagingUnavailable)
        }
        defer { Darwin.close(dirFd) }

        let leaf = String(format: "video-%04d.%@", source.index, source.controlledExtension)
        let destination = stagingRoot.appendingPathComponent(leaf)

        let cloned: Bool
        do {
            cloned = try Self.cloneSnapshot(sourceFd: input, dirFd: dirFd, leaf: leaf)
        } catch {
            throw makeFailure(
                index: source.index,
                name: source.safeDisplayName,
                issue: .copyFailed,
                details: "fclonefileat failed: \(error.localizedDescription)"
            )
        }

        let outputFlags = cloned
            ? O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            : O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW
        let output = leaf.withCString { openat(dirFd, $0, outputFlags, S_IRUSR | S_IWUSR) }
        guard output >= 0 else {
            throw makeFailure(
                index: source.index,
                name: source.safeDisplayName,
                issue: .copyFailed,
                details: "openat output errno=\(errno)"
            )
        }
        defer { Darwin.close(output) }

        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        var hasher = SHA256()
        var totalBytes: Int64 = 0

        do {
            let readFd = cloned ? output : input
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(readFd, $0.baseAddress, $0.count)
                }
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else {
                    throw makeFailure(index: source.index, name: source.safeDisplayName, issue: .sourceChanged)
                }
                if count == 0 { break }
                totalBytes += Int64(count)
                guard totalBytes <= source.size else {
                    throw makeFailure(index: source.index, name: source.safeDisplayName, issue: .sourceChanged)
                }
                buffer.withUnsafeBytes {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count]))
                }
                if !cloned {
                    var written = 0
                    while written < count {
                        try Task.checkCancellation()
                        let n = buffer.withUnsafeBytes {
                            Darwin.write(output, $0.baseAddress?.advanced(by: written), count - written)
                        }
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else {
                            throw makeFailure(
                                index: source.index,
                                name: source.safeDisplayName,
                                issue: .copyFailed,
                                details: "write errno=\(errno)"
                            )
                        }
                        written += n
                    }
                }
                onBytes(count)
            }

            var finalSource = stat()
            guard totalBytes == source.size,
                  fstat(input, &finalSource) == 0,
                  Self.matches(finalSource, source: source) else {
                throw makeFailure(index: source.index, name: source.safeDisplayName, issue: .sourceChanged)
            }
            _ = fchmod(output, S_IRUSR | S_IWUSR)
            _ = fsync(output)
        } catch {
            _ = leaf.withCString { unlinkat(dirFd, $0, 0) }
            throw error
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return Snapshot(source: source, url: destination, sha256: digest)
    }

    private func analyzeSnapshots(
        _ snapshots: [Snapshot],
        options: FrameExtractionOptions,
        trims: [VideoTrimRange?],
        maximumConcurrentDecoders: Int,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [VideoInputAnalysisEvidence] {
        enum Result: Sendable {
            case accepted(index: Int, evidence: VideoInputAnalysisEvidence)
            case rejected(VideoInputRejection)
        }
        let concurrency = min(limits.maximumConcurrentDecoders, maximumConcurrentDecoders, snapshots.count)
        return try await withThrowingTaskGroup(of: Result.self, returning: [VideoInputAnalysisEvidence].self) { group in
            var nextIndex = 0
            var results = [VideoInputAnalysisEvidence?](repeating: nil, count: snapshots.count)
            var rejections: [VideoInputRejection] = []
            let decoded = AnalysisProgress(count: snapshots.count) { fraction in
                progress(0.45 + 0.55 * fraction, "Analyzing video")
            }

            func submit(_ index: Int) {
                let snapshot = snapshots[index]
                var videoOptions = options
                videoOptions.trim = trims[snapshot.source.index]
                let requestedTrim = videoOptions.trim
                let sourceOptions = videoOptions
                group.addTask {
                    do {
                        let projection = try await projectionProbe(snapshot.url)
                        if let tag = projection?.tag {
                            return .rejected(VideoInputRejection(
                                index: snapshot.source.index,
                                safeDisplayName: snapshot.source.safeDisplayName,
                                issue: .unsupportedSpherical(.init(tag: tag))
                            ))
                        }
                        let evidence = try await Self.$analysisProgress.withValue({
                            decoded.update(index, $0)
                        }) {
                            try await analyze(snapshot.url, sourceOptions)
                        }
                        guard requestedTrim != nil || evidence.trim == nil else {
                            return .rejected(VideoInputRejection(
                                index: snapshot.source.index,
                                safeDisplayName: snapshot.source.safeDisplayName,
                                issue: .invalidTrim
                            ))
                        }
                        guard Self.analysisEvidenceIsValid(evidence),
                              projection.map({ evidence.trackID == $0.primaryTrackID }) ?? true else {
                            return .rejected(VideoInputRejection(
                                index: snapshot.source.index,
                                safeDisplayName: snapshot.source.safeDisplayName,
                                issue: .unreadableMedia
                            ))
                        }
                        return .accepted(index: index, evidence: evidence)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let extraction as FrameExtractor.ExtractionError {
                        let issue: VideoInputPreflightIssue = switch extraction {
                        case .invalidVideo where requestedTrim != nil: .invalidTrim
                        case .invalidVideo: .noUsableVideoTrack
                        case .extractionFailed: .decodeFailed
                        }
                        return .rejected(VideoInputRejection(
                            index: snapshot.source.index,
                            safeDisplayName: snapshot.source.safeDisplayName,
                            issue: issue
                        ))
                    } catch {
                        return .rejected(VideoInputRejection(
                            index: snapshot.source.index,
                            safeDisplayName: snapshot.source.safeDisplayName,
                            issue: .unreadableMedia
                        ))
                    }
                }
            }

            while nextIndex < concurrency {
                submit(nextIndex)
                nextIndex += 1
            }
            while let result = try await group.next() {
                switch result {
                case .accepted(let index, let evidence):
                    results[index] = evidence
                    decoded.update(index, 1)
                case .rejected(let rejection):
                    rejections.append(rejection)
                    if let index = snapshots.firstIndex(where: { $0.source.index == rejection.index }) {
                        decoded.update(index, 1)
                    }
                }
                if nextIndex < snapshots.count {
                    submit(nextIndex)
                    nextIndex += 1
                }
            }
            if !rejections.isEmpty {
                throw VideoInputPreflightFailure(rejectedVideos: rejections.sorted { $0.index < $1.index })
            }
            return try results.map {
                guard let value = $0 else { throw CancellationError() }
                return value
            }
        }
    }

    private static func analysisEvidenceIsValid(_ evidence: VideoInputAnalysisEvidence) -> Bool {
        let t = evidence.preferredTransform
        let det = t.a * t.d - t.b * t.c
        return evidence.trackID > 0
            && (1...131_072).contains(evidence.pixelWidth)
            && (1...131_072).contains(evidence.pixelHeight)
            && evidence.durationSeconds.isFinite && evidence.durationSeconds > 0
            && evidence.nominalFrameRate.isFinite && evidence.nominalFrameRate >= 0
            && evidence.decodedFrameCount > 0
            && !evidence.candidates.isEmpty
            && evidence.candidates.count <= evidence.decodedFrameCount
            && (evidence.trim.map { $0.isValid(sourceDurationSeconds: evidence.durationSeconds) } ?? true)
            && evidence.candidates.allSatisfy { c in
                (evidence.trim.map {
                    $0.contains(presentationTime: c.presentationTime, seconds: c.timestampSeconds)
                } ?? true)
                && c.frameIndex >= 0
                    && c.frameIndex < evidence.decodedFrameCount
                    && c.timestampSeconds.isFinite && c.timestampSeconds >= 0
                    && c.candidate.index == c.frameIndex
                    && c.candidate.sharpness.isFinite && c.candidate.sharpness >= 0
                    && c.candidate.brightness.isFinite && (0...1).contains(c.candidate.brightness)
                    && c.candidate.clippedFraction.isFinite && (0...1).contains(c.candidate.clippedFraction)
                    && c.candidate.motionScore.isFinite && (0...1).contains(c.candidate.motionScore)
            }
            && [t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy(\.isFinite)
            && det.isFinite && abs(det) > 1e-12
    }

    private static func matches(_ status: stat, source: Source) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG
            && status.st_dev == source.device
            && status.st_ino == source.inode
            && status.st_size == source.size
            && status.st_mtimespec.tv_sec == source.modifiedSeconds
            && status.st_mtimespec.tv_nsec == source.modifiedNanoseconds
    }

    private static func ensureStagingContainer(beside parent: URL) throws -> URL {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // O_NOFOLLOW_ANY is weird Apple magic that saves us from walking from / component by
        // component, which completely faceplants in App Sandbox because /Users isnt readable
        let parentFd = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(parentFd) }

        let container = parent.appendingPathComponent(stagingParentName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: container,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return container
    }

    private static func createStagingRoot(in container: URL) throws -> URL {
        let root = container.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return root
    }

    private static func cleanupStaleRuns(in container: URL) {
        // TODO: only sweeping 4 stale dirs per launch in case someone force quits 50 times, clean up the rest later
        let expiration = Date().addingTimeInterval(-24 * 60 * 60)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: container,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: []
        ) else { return }
        var removed = 0
        for entry in entries where removed < 4 && entry.lastPathComponent.hasPrefix("run-") {
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  modified < expiration else { continue }
            if (try? FileManager.default.removeItem(at: entry)) != nil {
                removed += 1
            }
        }
    }

    private static func defaultAvailableCapacity(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ])
        guard let ordinary = values.volumeAvailableCapacity.map(Int64.init),
              let important = values.volumeAvailableCapacityForImportantUsage,
              ordinary >= 0, important >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        // macOS "available for important usage" includes purgeable caches that might not evict in time,
        // take the min with ordinary capacity or we fill the SSD mid-stage
        return min(ordinary, important)
    }

    private static func cloneSnapshot(sourceFd: Int32, dirFd: Int32, leaf: String) throws -> Bool {
        let result = leaf.withCString {
            fclonefileat(sourceFd, dirFd, $0, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY))
        }
        if result == 0 { return true }
        switch errno {
        case EXDEV, ENOTSUP, ENOSYS:
            return false
        default:
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func defaultAnalyze(
        url: URL,
        options: FrameExtractionOptions
    ) async throws -> VideoInputAnalysisEvidence {
        let report = analysisProgress
        let analysis = try await FrameExtractor().analyze(
            url,
            options: options,
            progress: { fraction, _ in report?(fraction) }
        )
        return VideoInputAnalysisEvidence(
            trackID: analysis.primaryTrack.trackID,
            pixelWidth: analysis.primaryTrack.width,
            pixelHeight: analysis.primaryTrack.height,
            durationSeconds: analysis.durationSeconds,
            nominalFrameRate: analysis.primaryTrack.nominalFrameRate,
            isHDR: analysis.primaryTrack.isHDR,
            decodedFrameCount: analysis.decodedFrameCount,
            preferredTransform: analysis.preferredTransform,
            candidates: analysis.candidates,
            hadRepairedTimestamps: analysis.hadRepairedTimestamps,
            trim: analysis.trim
        )
    }

    static func safeDisplayName(for url: URL, fallbackIndex: Int) -> String {
        let raw = url.lastPathComponent
        var output = ""
        var prevSpace = false
        for scalar in raw.unicodeScalars {
            let unsafe = CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.illegalCharacters.contains(scalar)
                || scalar.properties.generalCategory == .format
            if unsafe || CharacterSet.newlines.contains(scalar) {
                if !prevSpace { output.append(" ") }
                prevSpace = true
            } else {
                output.unicodeScalars.append(scalar)
                prevSpace = scalar.properties.isWhitespace
            }
        }
        let bounded = String(output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(96))
        return bounded.isEmpty ? "Video \(fallbackIndex + 1)" : bounded
    }

    private static func controlledExtension(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, ext.utf8.count <= 8,
              ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            return "media"
        }
        return ext
    }
}

private func makeFailure(
    index: Int,
    url: URL,
    issue: VideoInputPreflightIssue,
    details: String? = nil
) -> VideoInputPreflightFailure {
    makeFailure(
        index: index,
        name: VideoInputPreflight.safeDisplayName(for: url, fallbackIndex: index),
        issue: issue,
        details: details
    )
}

private func makeFailure(
    index: Int,
    name: String,
    issue: VideoInputPreflightIssue,
    details: String? = nil
) -> VideoInputPreflightFailure {
    VideoInputPreflightFailure(rejectedVideos: [VideoInputRejection(
        index: index,
        safeDisplayName: name,
        issue: issue,
        technicalDetails: issue == .copyFailed ? details.map { String($0.prefix(768)) } : nil
    )])
}

private final class AnalysisProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var fractions: [Double]
    private var reported = 0.0
    private let report: @Sendable (Double) -> Void

    init(count: Int, report: @escaping @Sendable (Double) -> Void) {
        fractions = Array(repeating: 0, count: max(1, count))
        self.report = report
    }

    func update(_ index: Int, _ fraction: Double) {
        let mean: Double? = lock.withLock {
            guard fractions.indices.contains(index), fraction.isFinite else { return nil }
            fractions[index] = max(fractions[index], min(max(fraction, 0), 1))
            let mean = fractions.reduce(0, +) / Double(fractions.count)
            guard mean > reported else { return nil }
            reported = mean
            return mean
        }
        if let mean { report(mean) }
    }
}
