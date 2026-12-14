import CoreGraphics
import Darwin
import Foundation
import ImageIO

public struct PreparedDatasetInput: Sendable {
    public struct StagedImage: Sendable, Equatable {
        public let entryID: String
        public let url: URL
        public let declaredPath: String
        public let sha256: String

        public init(entryID: String, url: URL, declaredPath: String, sha256: String) {
            self.entryID = entryID
            self.url = url
            self.declaredPath = declaredPath
            self.sha256 = sha256
        }
    }

    public let stagingDirectory: URL
    public let plan: DatasetImportPlan
    public let seedFileURLs: [URL]
    public let sourceFileURLs: [URL]
    public let stagedImages: [StagedImage]
    public let imageCount: Int
    public let totalImageBytes: Int64
    public let maximumImagePixelDimension: Int

    init(
        stagingDirectory: URL,
        plan: DatasetImportPlan,
        seedFileURLs: [URL],
        sourceFileURLs: [URL],
        stagedImages: [StagedImage],
        imageCount: Int,
        totalImageBytes: Int64,
        maximumImagePixelDimension: Int
    ) {
        self.stagingDirectory = stagingDirectory
        self.plan = plan
        self.seedFileURLs = seedFileURLs
        self.sourceFileURLs = sourceFileURLs
        self.stagedImages = stagedImages
        self.imageCount = imageCount
        self.totalImageBytes = totalImageBytes
        self.maximumImagePixelDimension = maximumImagePixelDimension
    }

    public func discard() {
        try? FileManager.default.removeItem(at: stagingDirectory)
    }
}

private extension ColmapModelReader.ReadError {
    var isUnsafeDatasetPath: Bool {
        switch self {
        case .invalidImagePath, .duplicateImagePath:
            return true
        default:
            return false
        }
    }

    var exceedsDatasetDepthLimit: Bool {
        guard case let .invalidImagePath(path) = self else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).count
            > DatasetContract.maximumRelativePathComponents
    }
}

private extension NerfstudioDatasetImporter.ImportError {
    var isUnsafeDatasetPath: Bool {
        switch self {
        case .invalidFramePath, .duplicateFramePath:
            return true
        default:
            return false
        }
    }

    var exceedsDatasetDepthLimit: Bool {
        guard case let .invalidFramePath(path) = self else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).count
            > DatasetContract.maximumRelativePathComponents
    }
}

public enum DatasetInputError: Swift.Error, LocalizedError, Equatable {
    case unreadableDataset
    case invalidModel(String)
    case noImages
    case missingImages(missing: Int, total: Int)
    case tooManyImages(count: Int, maximum: Int)
    case duplicateImages(count: Int)
    case rotatedImages(count: Int)
    case imageTooLarge(dimension: Int, maximum: Int)
    case unsupportedImageFormat
    case calibrationMismatch(image: String, width: Int, height: Int, expectedWidth: Int, expectedHeight: Int)
    case archiveNotADataset
    case unsafeLayout

    public var errorDescription: String? {
        switch self {
        case .unreadableDataset:
            return "This dataset couldn't be read. Make sure it's a complete, unmodified export and try again."
        case .invalidModel(let message):
            return message
        case .noImages:
            return "This dataset lists no images."
        case .missingImages(let missing, let total):
            return "This dataset is missing \(missing) of its \(total) images. Re-export it with every image included."
        case .tooManyImages(let count, let maximum):
            return "This dataset has \(count) images. EasySplat imports up to \(maximum)."
        case .duplicateImages(let count):
            return "This dataset contains \(count) duplicate images. Remove duplicates and try again."
        case .rotatedImages(let count):
            return "\(count) images use an EXIF rotation EasySplat can't import yet. Export them with the rotation applied."
        case .imageTooLarge(let dimension, let maximum):
            return "This dataset's images are up to \(dimension) pixels wide. EasySplat imports images up to \(maximum) pixels."
        case .unsupportedImageFormat:
            return "This dataset uses image formats EasySplat can't import. Use JPEG or PNG images."
        case let .calibrationMismatch(image, width, height, expectedWidth, expectedHeight):
            return "The image \(image) is \(width)x\(height) but the dataset's camera expects \(expectedWidth)x\(expectedHeight). Re-export the dataset with matching images."
        case .archiveNotADataset:
            return "This archive isn't a COLMAP, Nerfstudio, or Polycam dataset. Choose a supported export, or add photos or videos instead."
        case .unsafeLayout:
            return "This dataset contains a linked or out-of-folder file. Re-export it with regular files inside one folder."
        }
    }
}

public struct DatasetInputPreflight {
    private static let transformsMaximumBytes = 64 * 1024 * 1024
    private static let keyframeJSONMaximumBytes = 4 * 1024 * 1024
    private static let sourceMetadataMaximumBytes = 256 * 1024 * 1024
    private static let supportedImageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif"]
    static let importableImageExtensions: Set<String> = ["jpg", "jpeg", "png"]

    static let extractionLimits = SafeArchiveExtractor.ExtractionLimits(
        maxEntryCount: DatasetContract.maximumEntryCount,
        maxEntryUncompressedBytes: 512 * 1024 * 1024,
        maxTotalUncompressedBytes: 64 * 1024 * 1024 * 1024
    )

    public static func prepare(
        source: URL,
        isZip: Bool,
        kind: DatasetKind,
        stagingParent: URL,
        runner: SubprocessRunning
    ) async throws -> PreparedDatasetInput {
        try await prepare(
            source: isZip
                ? .zip(source)
                : .directory(selectedURL: source, resolvedRoot: source),
            kind: kind,
            stagingParent: stagingParent,
            runner: runner
        )
    }

    package static func prepare(
        source: DatasetInputSource,
        kind: DatasetKind,
        stagingParent: URL,
        runner: SubprocessRunning,
        sourceReadObserver: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> PreparedDatasetInput {
        try await prepare(
            source: source,
            kind: kind,
            stagingParent: stagingParent,
            runner: runner,
            sourceReadObserver: sourceReadObserver,
            directoryLimits: .datasetPreflight
        )
    }

    static func prepare(
        source: DatasetInputSource,
        kind: DatasetKind,
        stagingParent: URL,
        runner: SubprocessRunning,
        sourceReadObserver: @escaping @Sendable (String) -> Void,
        directoryLimits: DatasetSelectedRootReader.Limits
    ) async throws -> PreparedDatasetInput {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let stagingDirectory = stagingParent.appendingPathComponent(
            "dataset-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(
                at: stagingDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw DatasetInputError.unreadableDataset
        }
        var shouldClean = true
        defer { if shouldClean { try? fileManager.removeItem(at: stagingDirectory) } }

        let datasetRoot = try resolveDatasetRoot(
            source: source,
            kind: kind,
            stagingDirectory: stagingDirectory,
            runner: runner,
            sourceReadObserver: sourceReadObserver,
            directoryLimits: directoryLimits
        )

        let planned: (plan: DatasetImportPlan, sourceFileURLs: [URL])
        do {
            planned = try buildPlan(kind: kind, datasetRoot: datasetRoot)
        } catch {
            throw datasetError(for: error)
        }
        let plan = planned.plan
        guard !plan.images.isEmpty else { throw DatasetInputError.noImages }

        guard plan.images.count <= RunPlanResolver.maximumDatasetImageCount else {
            throw DatasetInputError.tooManyImages(
                count: plan.images.count,
                maximum: RunPlanResolver.maximumDatasetImageCount
            )
        }

        var resolved: [(ref: DatasetImageRef, url: URL, size: Int64)] = []
        resolved.reserveCapacity(plan.images.count)
        var missing = 0
        for ref in plan.images {
            try Task.checkCancellation()
            let url = datasetRoot.appendingPathComponent(ref.declaredPath)
            var status = stat()
            if lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG {
                resolved.append((ref, url, Int64(status.st_size)))
            } else {
                missing += 1
            }
        }
        guard missing == 0 else {
            throw DatasetInputError.missingImages(missing: missing, total: plan.images.count)
        }

        for item in resolved {
            try Task.checkCancellation()
            let fileExtension = (item.ref.declaredPath as NSString).pathExtension.lowercased()
            guard importableImageExtensions.contains(fileExtension),
                  imageMagicMatches(fileExtension: fileExtension, at: item.url) else {
                throw DatasetInputError.unsupportedImageFormat
            }
        }

        var rotated = 0
        var maximumPixelDimension = 0
        var measured: [(ref: DatasetImageRef, width: Int, height: Int)] = []
        measured.reserveCapacity(resolved.count)
        for item in resolved {
            try Task.checkCancellation()
            guard let inspected = imageProperties(item.url) else {
                throw DatasetInputError.invalidModel("Couldn't read \(item.ref.declaredPath). Replace the image and try again.")
            }
            if inspected.orientation != 1 { rotated += 1 }
            maximumPixelDimension = max(maximumPixelDimension, max(inspected.width, inspected.height))
            measured.append((item.ref, inspected.width, inspected.height))
        }
        guard maximumPixelDimension <= RunPlanResolver.maximumDatasetImagePixelDimension else {
            throw DatasetInputError.imageTooLarge(
                dimension: maximumPixelDimension,
                maximum: RunPlanResolver.maximumDatasetImagePixelDimension
            )
        }
        guard rotated == 0 else {
            throw DatasetInputError.rotatedImages(count: rotated)
        }

        let camerasByID = Dictionary(
            plan.model.cameras.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var expectedDimensionsByName: [String: (width: Int, height: Int)] = [:]
        for image in plan.model.images {
            guard let camera = camerasByID[image.cameraID] else { continue }
            expectedDimensionsByName[image.name] = (camera.width, camera.height)
        }
        for entry in measured {
            guard let expected = expectedDimensionsByName[entry.ref.declaredPath]
                    ?? expectedDimensionsByName[entry.ref.entryID] else {
                continue
            }
            guard entry.width == expected.width, entry.height == expected.height else {
                throw DatasetInputError.calibrationMismatch(
                    image: entry.ref.declaredPath,
                    width: entry.width,
                    height: entry.height,
                    expectedWidth: expected.width,
                    expectedHeight: expected.height
                )
            }
        }

        var stagedImages: [PreparedDatasetInput.StagedImage] = []
        stagedImages.reserveCapacity(resolved.count)
        var seenDigests = Set<String>()
        var duplicates = 0
        var totalBytes: Int64 = 0
        for item in resolved {
            try Task.checkCancellation()
            let digest: String
            do {
                digest = try GeometryArtifactStore.sha256(of: item.url)
            } catch {
                throw DatasetInputError.unreadableDataset
            }
            if seenDigests.insert(digest).inserted {
                totalBytes &+= item.size
                stagedImages.append(
                    PreparedDatasetInput.StagedImage(
                        entryID: item.ref.entryID,
                        url: item.url,
                        declaredPath: item.ref.declaredPath,
                        sha256: digest
                    )
                )
            } else {
                duplicates += 1
            }
        }
        guard duplicates == 0 else {
            throw DatasetInputError.duplicateImages(count: duplicates)
        }

        let seedFileURLs = try writeSeed(plan: plan, stagingDirectory: stagingDirectory)
        let sourceFileURLs = try copySourceFiles(
            planned.sourceFileURLs,
            stagingDirectory: stagingDirectory
        )

        shouldClean = false
        return PreparedDatasetInput(
            stagingDirectory: stagingDirectory,
            plan: plan,
            seedFileURLs: seedFileURLs,
            sourceFileURLs: sourceFileURLs,
            stagedImages: stagedImages,
            imageCount: stagedImages.count,
            totalImageBytes: totalBytes,
            maximumImagePixelDimension: maximumPixelDimension
        )
    }

    static func requireStagingSpace(bytes: UInt64, available: Int64) throws {
        let reserve = PhotoInputPreflightLimits().minimumFreeSpaceReserveBytes
        let (required, overflow) = Int64(clamping: bytes).addingReportingOverflow(reserve)
        guard !overflow, required <= available else {
            throw PhotoInputPreflightFailure(issue: .insufficientSpace(
                required: overflow ? .max : required, available: available
            ))
        }
    }

    private static func resolveDatasetRoot(
        source: DatasetInputSource,
        kind: DatasetKind,
        stagingDirectory: URL,
        runner: SubprocessRunning,
        sourceReadObserver: @escaping @Sendable (String) -> Void,
        directoryLimits: DatasetSelectedRootReader.Limits
    ) throws -> URL {
        _ = runner
        switch source {
        case .zip(let archiveURL):
            let extractionRoot = stagingDirectory.appendingPathComponent("extract", isDirectory: true)
            let snapshot: ZipArchiveReader.Snapshot
            do {
                try Task.checkCancellation()
                snapshot = try ZipArchiveReader.Snapshot(
                    opening: archiveURL,
                    maximumEntryCount: DatasetContract.maximumEntryCount,
                    maximumNameBytes: DatasetContract.maximumArchiveListingBytes,
                    shouldCancel: { Task.isCancelled }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DatasetInputError.unreadableDataset
            }
            guard archivePathsAreWithinLimits(snapshot.entries.map(\.path)) else {
                throw DatasetInputError.unreadableDataset
            }
            // The ZIP reader bounds both the number and the size of entries.
            let bytes = snapshot.entries.reduce(UInt64(0)) { $0 + ($1.isFinderMetadata ? 0 : $1.uncompressedSize) }
            try requireStagingSpace(bytes: bytes, available: PhotoInputPreflight.defaultPhotoAvailableCapacity(at: stagingDirectory))
            do {
                _ = try SafeArchiveExtractor.extract(
                    snapshot: snapshot,
                    to: extractionRoot,
                    limits: extractionLimits,
                    omitFinderMetadata: true,
                    shouldCancel: { Task.isCancelled }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DatasetInputError.unreadableDataset
            }
            if datasetAnchorPresent(kind: kind, datasetRoot: extractionRoot) { return extractionRoot }
            let root = descendSingleWrapper(extractionRoot)
            guard datasetAnchorPresent(kind: kind, datasetRoot: root) else {
                throw DatasetInputError.archiveNotADataset
            }
            return root
        case let .directory(selectedURL, resolvedRoot):
            let materializedRoot = stagingDirectory.appendingPathComponent(
                "materialized",
                isDirectory: true
            )
            do {
                try FileManager.default.createDirectory(
                    at: materializedRoot,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let reader = try DatasetSelectedRootReader(
                    selectedURL: selectedURL,
                    resolvedRoot: resolvedRoot,
                    sourceReadObserver: sourceReadObserver,
                    limits: directoryLimits
                )
                try materializeDirectoryDataset(
                    kind: kind,
                    reader: reader,
                    destinationRoot: materializedRoot
                )
                return materializedRoot
            } catch {
                throw datasetError(for: error)
            }
        }
    }

    static func archivePathsAreWithinLimits(_ paths: [String]) -> Bool {
        paths.count <= DatasetContract.maximumEntryCount
            && paths.allSatisfy(DatasetContract.archivePathIsWithinDepthLimit)
    }

    private static func descendSingleWrapper(_ root: URL) -> URL {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return root
        }
        let meaningful = entries.filter { $0.lastPathComponent != "__MACOSX" }
        guard meaningful.count == 1,
              (try? meaningful[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            return root
        }
        return root.appendingPathComponent(meaningful[0].lastPathComponent, isDirectory: true)
    }

    private static func datasetAnchorPresent(kind: DatasetKind, datasetRoot: URL) -> Bool {
        switch kind {
        case .colmap:
            do {
                _ = try ColmapDatasetImporter.locateModelDirectory(in: datasetRoot)
                return true
            } catch ColmapDatasetImporter.ImportError.multipleModels {
                return true
            } catch {
                return false
            }
        case .nerfstudio:
            return isRegularFile(
                datasetRoot.appendingPathComponent(DatasetContract.nerfstudioManifestName)
            )
        case .polycam:
            let keyframes = datasetRoot.appendingPathComponent("keyframes", isDirectory: true)
            return isDirectory(keyframes.appendingPathComponent("corrected_cameras", isDirectory: true))
                || isDirectory(keyframes.appendingPathComponent("cameras", isDirectory: true))
        }
    }

    private static func materializeDirectoryDataset(
        kind: DatasetKind,
        reader: DatasetSelectedRootReader,
        destinationRoot: URL
    ) throws {
        switch kind {
        case .nerfstudio:
            let manifestName = DatasetContract.nerfstudioManifestName
            _ = try reader.copyRegularFile(
                at: manifestName,
                to: destinationRoot,
                maximumBytes: Int64(transformsMaximumBytes)
            )
            let manifestURL = destinationRoot.appendingPathComponent(manifestName)
            let data = try BoundedFileReader.readRegularFile(
                at: manifestURL,
                maximumBytes: transformsMaximumBytes
            )
            let plan = try NerfstudioDatasetImporter.plan(fromTransformsJSON: data)
            try enforceImageCount(plan.images.count)
            try materializeDeclaredImages(
                plan.images,
                reader: reader,
                destinationRoot: destinationRoot
            )

        case .colmap:
            let modelPath = try locateColmapModelDirectory(reader: reader)
            let metadataNames = [
                "cameras.txt", "cameras.bin",
                "images.txt", "images.bin",
                "points3D.txt", "points3D.bin",
            ]
            for name in metadataNames {
                let relativePath = joined(modelPath, name)
                guard let kind = try reader.entryKind(at: relativePath) else { continue }
                guard kind == .regularFile else {
                    throw DatasetSelectedRootReader.ReaderError.unsafeLayout
                }
                _ = try reader.copyRegularFile(
                    at: relativePath,
                    to: destinationRoot,
                    maximumBytes: Int64(sourceMetadataMaximumBytes)
                )
            }
            let stagedModelDirectory = modelPath.isEmpty
                ? destinationRoot
                : destinationRoot.appendingPathComponent(modelPath, isDirectory: true)
            let (model, _) = try ColmapModelReader.read(modelDirectory: stagedModelDirectory)
            try enforceImageCount(model.images.count)
            let imagesPrefix: String
            if let imagesKind = try reader.entryKind(at: "images") {
                guard imagesKind == .directory else {
                    throw DatasetSelectedRootReader.ReaderError.unsafeLayout
                }
                imagesPrefix = "images/"
            } else {
                imagesPrefix = ""
            }
            try materializeDeclaredImages(
                model.images.map {
                    let path = imagesPrefix + $0.name
                    return DatasetImageRef(entryID: path, declaredPath: path)
                },
                reader: reader,
                destinationRoot: destinationRoot
            )

        case .polycam:
            try materializePolycamDataset(reader: reader, destinationRoot: destinationRoot)
        }
    }

    private static func locateColmapModelDirectory(
        reader: DatasetSelectedRootReader
    ) throws -> String {
        let children = try reader.entryKind(at: "sparse") == .directory
            ? try reader.directoryEntries(at: "sparse").filter { $0.kind == .directory }.map(\.name) : []
        return try ColmapDatasetImporter.locateModelPath(sparseChildren: children) {
            try containsColmapModel($0, reader: reader)
        }
    }

    private static func containsColmapModel(
        _ directory: String,
        reader: DatasetSelectedRootReader
    ) throws -> Bool {
        let cameras = try ["cameras.bin", "cameras.txt"].contains { name in
            try reader.entryKind(at: joined(directory, name)) == .regularFile
        }
        guard cameras else { return false }
        return try ["images.bin", "images.txt"].contains { name in
            try reader.entryKind(at: joined(directory, name)) == .regularFile
        }
    }

    private static func materializePolycamDataset(
        reader: DatasetSelectedRootReader,
        destinationRoot: URL
    ) throws {
        let correctedCameraPath = "keyframes/corrected_cameras"
        let correctedJSONs = try regularFileNames(
            in: correctedCameraPath,
            extension: "json",
            reader: reader
        )
        let usedCorrected = !correctedJSONs.isEmpty
        let cameraPath = usedCorrected ? correctedCameraPath : "keyframes/cameras"
        let cameraJSONs = usedCorrected
            ? correctedJSONs
            : try regularFileNames(in: cameraPath, extension: "json", reader: reader)
        let imagePath = usedCorrected ? "keyframes/corrected_images" : "keyframes/images"
        let imageNames = try regularFileNames(
            in: imagePath,
            allowedExtensions: supportedImageExtensions,
            reader: reader
        )
        var imageByStem: [String: String] = [:]
        for name in imageNames {
            let stem = (name as NSString).deletingPathExtension
            if imageByStem[stem] == nil { imageByStem[stem] = name }
        }

        var pairedImages: [DatasetImageRef] = []
        for cameraName in cameraJSONs {
            let stem = (cameraName as NSString).deletingPathExtension
            guard let imageName = imageByStem[stem] else { continue }
            _ = try reader.copyRegularFile(
                at: joined(cameraPath, cameraName),
                to: destinationRoot,
                maximumBytes: Int64(keyframeJSONMaximumBytes)
            )
            let declaredImagePath = joined(imagePath, imageName)
            pairedImages.append(
                DatasetImageRef(entryID: stem, declaredPath: declaredImagePath)
            )
        }
        try enforceImageCount(pairedImages.count)
        try materializeDeclaredImages(
            pairedImages,
            reader: reader,
            destinationRoot: destinationRoot
        )
    }

    private static func regularFileNames(
        in directory: String,
        extension fileExtension: String,
        reader: DatasetSelectedRootReader
    ) throws -> [String] {
        try regularFileNames(
            in: directory,
            allowedExtensions: [fileExtension],
            reader: reader
        )
    }

    private static func regularFileNames(
        in directory: String,
        allowedExtensions: Set<String>,
        reader: DatasetSelectedRootReader
    ) throws -> [String] {
        let entries: [DatasetSelectedRootReader.DirectoryEntry]
        do {
            entries = try reader.directoryEntries(at: directory)
        } catch DatasetSelectedRootReader.ReaderError.missing {
            return []
        }
        return entries.compactMap { entry in
            guard !entry.name.hasPrefix("."), entry.kind == .regularFile,
                  allowedExtensions.contains(
                    (entry.name as NSString).pathExtension.lowercased()
                  ) else {
                return nil
            }
            return entry.name
        }
    }

    private static func materializeDeclaredImages(
        _ images: [DatasetImageRef],
        reader: DatasetSelectedRootReader,
        destinationRoot: URL
    ) throws {
        var missing = 0
        for image in images {
            try Task.checkCancellation()
            guard DatasetDeclaredPath.normalized(image.declaredPath) == image.declaredPath else {
                throw DatasetInputError.unsafeLayout
            }
            do {
                _ = try reader.copyRegularFile(
                    at: image.declaredPath,
                    to: destinationRoot,
                    maximumBytes: Int64(extractionLimits.maxEntryUncompressedBytes)
                )
            } catch DatasetSelectedRootReader.ReaderError.missing {
                missing += 1
            }
        }
        guard missing == 0 else {
            throw DatasetInputError.missingImages(missing: missing, total: images.count)
        }
    }

    private static func enforceImageCount(_ count: Int) throws {
        guard count > 0 else { throw DatasetInputError.noImages }
        guard count <= RunPlanResolver.maximumDatasetImageCount else {
            throw DatasetInputError.tooManyImages(
                count: count,
                maximum: RunPlanResolver.maximumDatasetImageCount
            )
        }
    }

    private static func joined(_ directory: String, _ leaf: String) -> String {
        directory.isEmpty ? leaf : "\(directory)/\(leaf)"
    }

    private static func datasetError(for error: Error) -> Error {
        switch error {
        case is CancellationError, is DatasetInputError, is PhotoInputPreflightFailure:
            return error
        case let e as ColmapModelReader.ReadError where e.exceedsDatasetDepthLimit:
            return DatasetInputError.unreadableDataset
        case let e as NerfstudioDatasetImporter.ImportError where e.exceedsDatasetDepthLimit:
            return DatasetInputError.unreadableDataset
        case let e as ColmapModelReader.ReadError where e.isUnsafeDatasetPath:
            return DatasetInputError.unsafeLayout
        case let e as NerfstudioDatasetImporter.ImportError where e.isUnsafeDatasetPath:
            return DatasetInputError.unsafeLayout
        case DatasetSelectedRootReader.ReaderError.unsafeLayout, PolycamDatasetImporter.ImportError.invalidImagePath:
            return DatasetInputError.unsafeLayout
        case is ColmapModelReader.ReadError, is ColmapDatasetImporter.ImportError,
             is NerfstudioDatasetImporter.ImportError, is PolycamDatasetImporter.ImportError:
            return DatasetInputError.invalidModel(error.localizedDescription)
        default:
            return DatasetInputError.unreadableDataset
        }
    }

    private static func buildPlan(
        kind: DatasetKind,
        datasetRoot: URL
    ) throws -> (plan: DatasetImportPlan, sourceFileURLs: [URL]) {
        switch kind {
        case .colmap:
            let modelDirectory = try ColmapDatasetImporter.locateModelDirectory(in: datasetRoot)
            let sourceFileURLs = [
                "cameras.txt", "cameras.bin",
                "images.txt", "images.bin",
                "points3D.txt", "points3D.bin",
            ]
            .map { modelDirectory.appendingPathComponent($0) }
            .filter { isRegularFile($0) }
            let plan = try ColmapDatasetImporter.plan(datasetRoot: datasetRoot)
            return (plan, sourceFileURLs)
        case .nerfstudio:
            let transformsURL = datasetRoot.appendingPathComponent(
                DatasetContract.nerfstudioManifestName
            )
            let data: Data
            do {
                data = try BoundedFileReader.readRegularFile(
                    at: transformsURL,
                    maximumBytes: transformsMaximumBytes
                )
            } catch {
                throw DatasetInputError.unreadableDataset
            }
            let plan = try NerfstudioDatasetImporter.plan(fromTransformsJSON: data)
            return (plan, [transformsURL])
        case .polycam:
            let collected = try collectPolycamKeyframes(datasetRoot: datasetRoot)
            let plan = try PolycamDatasetImporter.plan(
                fromKeyframes: collected.keyframes,
                usedCorrectedCameras: collected.usedCorrectedCameras
            )
            return (plan, collected.sourceFileURLs)
        }
    }

    private static func collectPolycamKeyframes(
        datasetRoot: URL
    ) throws -> (keyframes: [PolycamDatasetImporter.Keyframe], usedCorrectedCameras: Bool, sourceFileURLs: [URL]) {
        let keyframesDir = datasetRoot.appendingPathComponent("keyframes", isDirectory: true)
        let correctedCamerasDir = keyframesDir.appendingPathComponent("corrected_cameras", isDirectory: true)
        let correctedJSONs = jsonFiles(in: correctedCamerasDir)
        let usedCorrected = !correctedJSONs.isEmpty
        let cameraJSONs = usedCorrected
            ? correctedJSONs
            : jsonFiles(in: keyframesDir.appendingPathComponent("cameras", isDirectory: true))
        let imagesDirName = usedCorrected ? "corrected_images" : "images"
        let imageFileByStem = imageFilesByStem(
            in: keyframesDir.appendingPathComponent(imagesDirName, isDirectory: true)
        )

        var keyframes: [PolycamDatasetImporter.Keyframe] = []
        var sourceFileURLs: [URL] = []
        for jsonURL in cameraJSONs {
            let stem = jsonURL.deletingPathExtension().lastPathComponent
            guard let imageFile = imageFileByStem[stem] else { continue }
            let camera: PolycamDatasetImporter.KeyframeCamera
            do {
                let data = try BoundedFileReader.readRegularFile(
                    at: jsonURL,
                    maximumBytes: keyframeJSONMaximumBytes
                )
                camera = try JSONDecoder().decode(
                    PolycamDatasetImporter.KeyframeCamera.self,
                    from: data
                )
            } catch {
                throw DatasetInputError.unreadableDataset
            }
            keyframes.append(
                PolycamDatasetImporter.Keyframe(
                    stem: stem,
                    imagePath: "keyframes/\(imagesDirName)/\(imageFile)",
                    camera: camera
                )
            )
            sourceFileURLs.append(jsonURL)
        }
        return (keyframes, usedCorrected, sourceFileURLs)
    }

    private static func jsonFiles(in directory: URL) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter {
                $0.pathExtension.lowercased() == "json"
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func imageFilesByStem(in directory: URL) -> [String: String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }
        var map: [String: String] = [:]
        for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard supportedImageExtensions.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                continue
            }
            let stem = url.deletingPathExtension().lastPathComponent
            if map[stem] == nil { map[stem] = url.lastPathComponent }
        }
        return map
    }

    private static func writeSeed(plan: DatasetImportPlan, stagingDirectory: URL) throws -> [URL] {
        let emitted = try ColmapTextModelEmitter.emit(plan.model)
        let seedDirectory = stagingDirectory.appendingPathComponent("seed", isDirectory: true)
        try FileManager.default.createDirectory(
            at: seedDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let files: [(name: String, contents: String)] = [
            ("cameras.txt", emitted.camerasTxt),
            ("images.txt", emitted.imagesTxt),
            ("points3D.txt", emitted.points3DTxt),
        ]
        var urls: [URL] = []
        for file in files {
            let url = seedDirectory.appendingPathComponent(file.name)
            try Data(file.contents.utf8).write(to: url, options: [.atomic])
            urls.append(url)
        }
        return urls
    }

    private static func copySourceFiles(_ urls: [URL], stagingDirectory: URL) throws -> [URL] {
        let sourceDirectory = stagingDirectory.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(
            at: sourceDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var stagedURLs: [URL] = []
        var usedNames = Set<String>()
        for (index, url) in urls.enumerated() {
            var name = url.lastPathComponent
            if !usedNames.insert(name).inserted {
                name = "\(index)-\(name)"
                usedNames.insert(name)
            }
            let destination = sourceDirectory.appendingPathComponent(name)
            let data: Data
            do {
                data = try BoundedFileReader.readRegularFile(
                    at: url,
                    maximumBytes: sourceMetadataMaximumBytes
                )
            } catch {
                throw DatasetInputError.unreadableDataset
            }
            try data.write(to: destination, options: [.atomic])
            stagedURLs.append(destination)
        }
        return stagedURLs
    }

    private static func imageProperties(
        _ url: URL
    ) -> (orientation: Int, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ),
            CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(
                source,
                0,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) as? [CFString: Any] else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        return (orientation, width, height)
    }

    private static func imageMagicMatches(fileExtension: String, at url: URL) -> Bool {
        guard let handle = try? BoundedFileReader.openRegularFile(at: url) else { return false }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 8)) ?? Data()
        let bytes = [UInt8](header)
        switch fileExtension {
        case "jpg", "jpeg":
            return bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
        case "png":
            return bytes.count >= 4
                && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
        default:
            return false
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }
}
