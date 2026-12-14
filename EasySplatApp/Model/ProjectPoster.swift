import CoreGraphics
import Darwin
import EasySplatCore
import Foundation
import ImageIO
import MetalSplatter
import UniformTypeIdentifiers

struct ProjectPosterIdentity: Codable, Sendable, Equatable {
    var outputSHA256: String
    var uprightFlipPreference: Bool
    var focusPreference: ViewerFocusPreference?
    var leveling: ViewerLeveling?
    var openingView: ViewerOpeningView?
}

struct ProjectPosterOutputStamp: Codable, Sendable, Equatable {
    var byteCount: Int64
    var inode: UInt64
    var modifiedNanoseconds: Int64

    init?(fileAt url: URL) {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            return nil
        }
        byteCount = Int64(status.st_size)
        inode = UInt64(status.st_ino)
        let (seconds, overflow) = Int64(status.st_mtimespec.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        let (timestamp, sumOverflow) = seconds.addingReportingOverflow(Int64(status.st_mtimespec.tv_nsec))
        guard !overflow, !sumOverflow else { return nil }
        modifiedNanoseconds = timestamp
    }
}

struct ProjectPosterRecord: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 9

    var schemaVersion: Int = Self.currentSchemaVersion
    var identity: ProjectPosterIdentity
    var output: ProjectPosterOutputStamp
    var previewWidth: Int
    var previewHeight: Int
    var renderedAt: Date
}

struct ProjectPosterScene: Sendable {
    let splatURL: URL
    private(set) var configuration: SplatViewerSceneConfiguration
    private(set) var filter: SplatFilter = .none
    private(set) var largestSplatPercentile: Double = 1
    var leveling: ViewerLevel { ViewerLevel(identity.leveling) }
    let identity: ProjectPosterIdentity
    let expectedSplatCount: Int?
    private(set) var isPrevious = false
    private var retainedFocus: SplatFocusSource?

    init?(resolved: ResolvedPublishedResult) {
        let bounds: SplatSceneBounds?
        let direction: CanonicalDirection?
        let allowsFlip: Bool
        let preferences: ViewerPreferences
        let sha256: String?
        switch resolved {
        case .current(.receiptBound(let current)):
            splatURL = current.publishedResult.outputURL
            bounds = current.publishedResult.outputEvidence.sceneBounds
            direction = current.presentation.orientation.openingDirection
            allowsFlip = current.presentation.orientation.allowsViewOnlyUprightFlip
            preferences = current.liveProject.viewerPreferences
            sha256 = current.publishedResult.outputEvidence.sha256
            expectedSplatCount = current.publishedResult.outputEvidence.vertexCount
        case .current(.legacy(let legacy)):
            splatURL = legacy.outputURL
            bounds = legacy.snapshot.trainingArtifact?.sceneBounds
            direction = legacy.snapshot.geometryArtifact?.canonicalOrientation
                .canonicalOpeningViewDirection
            allowsFlip = legacy.snapshot.geometryArtifact?.allowsViewOnlyUprightFlip ?? false
            preferences = legacy.liveProject.viewerPreferences
            sha256 = legacy.snapshot.trainingArtifact?.outputSHA256
            expectedSplatCount = legacy.snapshot.trainingArtifact?.gaussianCount
        case .previous(let previous):
            isPrevious = true
            retainedFocus = SplatFocusSource(retained: resolved.retainedCapture)
            splatURL = previous.publishedResult.outputURL
            bounds = previous.publishedResult.outputEvidence.sceneBounds
            direction = previous.presentation.orientation.openingDirection
            allowsFlip = previous.presentation.orientation.allowsViewOnlyUprightFlip
            preferences = previous.liveProject.viewerPreferences
            sha256 = previous.publishedResult.outputEvidence.sha256
            expectedSplatCount = previous.publishedResult.outputEvidence.vertexCount
        case .unavailable:
            return nil
        }
        guard let bounds, let sha256, !sha256.isEmpty else { return nil }
        configuration = SplatViewerSceneConfiguration(
            bounds: ViewerSceneBounds(
                center: SIMD3<Float>(
                    Float(bounds.center.x),
                    Float(bounds.center.y),
                    Float(bounds.center.z)
                ),
                radius: Float(bounds.radius)
            ),
            openingDirection: direction.map {
                SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z))
            },
            openingCamera: resolved.captureOpeningCamera,
            isViewOnlyFlipActive: allowsFlip && preferences.isUprightFlipActive
        )
        identity = ProjectPosterIdentity(
            outputSHA256: sha256,
            uprightFlipPreference: preferences.isUprightFlipActive,
            focusPreference: preferences.focus,
            leveling: preferences.leveling,
            openingView: preferences.openingView
        )
    }

    func withCaptureOpening(projectURL: URL) -> ProjectPosterScene {
        var scene = self
        let savedOpening = ViewerOpeningCamera(identity.openingView, bounds: configuration.bounds)
        let loaded = isPrevious ? nil : StageProjectData.loadOpening(projectURL: projectURL)
        let captureOpening = loaded?.opening(stored: configuration.openingCamera)
        let defaultOpening = captureOpening ?? configuration.openingCamera
        let levelingDirection = defaultOpening?.forward
            ?? configuration.openingDirection
            ?? (savedOpening != nil ? SIMD3<Float>(0, 0, -1) : nil)
        if let opening = savedOpening ?? captureOpening {
            scene.configuration = configuration.withOpeningCamera(
                opening,
                levelingDirection: levelingDirection
            )
        }
        let source = loaded?.focus ?? retainedFocus
        let preference = identity.focusPreference
        let opacity = preference?.effectiveMinimumOpacity ?? 0
        let percentile = preference?.effectiveLargestSplatPercentile ?? 1
        let hasThresholds = opacity > 0 || percentile < 1
        guard SplatFocus.isOnByDefault(
            preference: preference, source: source, hasThresholds: hasThresholds
        ) else {
            return scene
        }
        let bounds = SplatFocus.bounds(source: source, preference: preference)
        scene.filter = SplatCleanupFilter.filter(
            crop: bounds, isEditing: false, minimumOpacity: opacity, maximumTrace: .infinity
        )
        scene.largestSplatPercentile = percentile
        return scene
    }
}

enum ProjectPosterError: Error, Equatable {
    case unavailableResult
    case unsafeLocation
    case encodingFailed
}

enum ProjectPosterRefreshOutcome: Equatable, Sendable {
    case unchanged
    case recorded
    case written
}

struct ProjectPoster: Sendable {
    static let previewSize = (width: 1280, height: 800)
    static let thumbnailSize = (width: 640, height: 400)
    static let directoryName = "QuickLook"
    static let recordName = "poster.json"

    typealias Resolver = @Sendable (URL) throws -> ResolvedPublishedResult

    let resolver: Resolver
    let renderer: OffscreenSplatRenderer

    static func urls(for projectURL: URL) -> (preview: URL, thumbnail: URL) {
        let directory = directoryURL(for: projectURL)
        return (
            directory.appendingPathComponent("Preview.png"),
            directory.appendingPathComponent("Thumbnail.png")
        )
    }

    static func directoryURL(for projectURL: URL) -> URL {
        projectURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func recordURL(for projectURL: URL) -> URL {
        directoryURL(for: projectURL).appendingPathComponent(recordName)
    }

    static func loadRecord(for projectURL: URL) -> ProjectPosterRecord? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var directory = stat()
        guard lstat(directoryURL(for: projectURL).path, &directory) == 0,
              directory.st_mode & S_IFMT == S_IFDIR,
              let data = try? BoundedFileReader.readRegularFile(at: recordURL(for: projectURL), maximumBytes: 65_536),
              let record = try? decoder.decode(ProjectPosterRecord.self, from: data),
              // Only custom openings could render a blank poster after an extreme zoom.
              record.schemaVersion == ProjectPosterRecord.currentSchemaVersion
                || (record.schemaVersion == 8 && record.identity.openingView == nil) else {
            return nil
        }
        return record
    }

    static func isCurrent(for projectURL: URL, isBackfill: Bool = false) -> Bool {
        // Refresh a valid older angle when its project opens, without rerendering
        // the entire gallery after an update.
        guard let record = loadRecord(for: projectURL),
              isBackfill || record.schemaVersion == ProjectPosterRecord.currentSchemaVersion,
              postersExist(for: projectURL),
              let stamp = ProjectPosterOutputStamp(
                fileAt: ProjectPaths(root: projectURL).outputSplatURL
              ),
              stamp == record.output,
              let metadata = try? ProjectMetadataStore.load(
                from: ProjectPaths(root: projectURL).metadataURL
              ) else {
            return false
        }
        return record.identity.uprightFlipPreference
                == metadata.viewerPreferences.isUprightFlipActive
            && record.identity.focusPreference == metadata.viewerPreferences.focus
            && record.identity.leveling == metadata.viewerPreferences.leveling
            && record.identity.openingView == metadata.viewerPreferences.openingView
    }

    static func isShowable(for projectURL: URL) -> Bool {
        guard let record = loadRecord(for: projectURL), postersExist(for: projectURL),
              let stamp = ProjectPosterOutputStamp(fileAt: ProjectPaths(root: projectURL).outputSplatURL) else {
            return false
        }
        return stamp == record.output
    }

    static func postersExist(for projectURL: URL) -> Bool {
        let urls = urls(for: projectURL)
        return isRegularFile(urls.preview) && isRegularFile(urls.thumbnail)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && status.st_mode & S_IFMT == S_IFREG && status.st_size > 0
    }

    func refresh(for projectURL: URL, force: Bool = false, isBackfill: Bool = false) async throws -> ProjectPosterRefreshOutcome {
        if !force, Self.isCurrent(for: projectURL, isBackfill: isBackfill) { return .unchanged }
        let resolved = try resolver(projectURL)
        guard let scene = ProjectPosterScene(resolved: resolved)?
            .withCaptureOpening(projectURL: projectURL) else {
            throw ProjectPosterError.unavailableResult
        }
        return try await refresh(for: projectURL, scene: scene, force: force)
    }

    private func refresh(
        for projectURL: URL,
        scene: ProjectPosterScene,
        force: Bool
    ) async throws -> ProjectPosterRefreshOutcome {
        guard let stamp = ProjectPosterOutputStamp(fileAt: scene.splatURL) else {
            throw ProjectPosterError.unavailableResult
        }
        if !force, var record = Self.loadRecord(for: projectURL),
           record.schemaVersion == ProjectPosterRecord.currentSchemaVersion,
           record.identity == scene.identity, Self.postersExist(for: projectURL) {
            guard record.output != stamp else { return .unchanged }
            record.output = stamp
            try writeRecord(record, for: projectURL)
            return .recorded
        }
        let preview = try await render(
            scene: scene,
            width: Self.previewSize.width,
            height: Self.previewSize.height
        )
        try Task.checkCancellation()
        let thumbnail = try Self.downsample(
            preview,
            width: Self.thumbnailSize.width,
            height: Self.thumbnailSize.height
        )
        try write(preview: preview, thumbnail: thumbnail, for: projectURL)
        try writeRecord(
            ProjectPosterRecord(
                identity: scene.identity,
                output: stamp,
                previewWidth: preview.width,
                previewHeight: preview.height,
                renderedAt: Date()
            ),
            for: projectURL
        )
        return .written
    }

    private func render(scene: ProjectPosterScene, width: Int, height: Int) async throws -> CGImage {
        let device = renderer.metalDevice
        let configuration = scene.configuration
        let leveling = scene.leveling
        let camera = try await MainActor.run {
            try OffscreenSplatCamera.viewerOpening(
                for: configuration,
                size: CGSize(width: width, height: height),
                device: device,
                leveling: leveling
            )
        }
        let session = try await renderer.open(
            url: scene.splatURL,
            expectedSplatCount: scene.expectedSplatCount
        )
        do {
            var filter = scene.filter
            if scene.largestSplatPercentile < 1 {
                filter.maximumCovarianceTrace = try await session.traceTable()
                    .maximumTrace(for: scene.largestSplatPercentile)
            }
            let image = try await session.render(
                camera: camera,
                width: width,
                height: height,
                filter: filter
            )
            await session.close()
            return image
        } catch {
            await session.close()
            throw error
        }
    }

    private func write(preview: CGImage, thumbnail: CGImage, for projectURL: URL) throws {
        let directory = try preparedDirectory(for: projectURL)
        let urls = Self.urls(for: projectURL)
        try writeAtomically(Self.pngData(preview), to: urls.preview, in: directory)
        try writeAtomically(Self.pngData(thumbnail), to: urls.thumbnail, in: directory)
    }

    private func writeRecord(_ record: ProjectPosterRecord, for projectURL: URL) throws {
        let directory = try preparedDirectory(for: projectURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try writeAtomically(
            try encoder.encode(record),
            to: Self.recordURL(for: projectURL),
            in: directory
        )
    }

    private func preparedDirectory(for projectURL: URL) throws -> URL {
        do {
            try ProjectPaths(root: projectURL).validateRootDirectory()
        } catch {
            throw ProjectPosterError.unsafeLocation
        }
        let directory = Self.directoryURL(for: projectURL)
        var status = stat()
        if lstat(directory.path, &status) == 0 {
            guard status.st_mode & S_IFMT == S_IFDIR else {
                throw ProjectPosterError.unsafeLocation
            }
        } else {
            guard errno == ENOENT else { throw ProjectPosterError.unsafeLocation }
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false
            )
        }
        return directory
    }

    private func writeAtomically(_ data: Data, to destination: URL, in directory: URL) throws {
        let temporary = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp"
        )
        do {
            try data.write(to: temporary)
            guard rename(temporary.path, destination.path) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func pngData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ProjectPosterError.encodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ProjectPosterError.encodingFailed
        }
        return data as Data
    }

    static func downsample(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.noneSkipFirst.rawValue
              ) else {
            throw ProjectPosterError.encodingFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else {
            throw ProjectPosterError.encodingFailed
        }
        return thumbnail
    }
}
