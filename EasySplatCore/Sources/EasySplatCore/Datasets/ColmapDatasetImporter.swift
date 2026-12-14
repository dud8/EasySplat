import Foundation

public enum ColmapDatasetImporter {
    public enum ImportError: Swift.Error, LocalizedError, Equatable {
        case noModelFound
        case multipleModels
        case noPosedImages
        case missingImageFiles(missing: Int, total: Int)

        public var errorDescription: String? {
            switch self {
            case .noModelFound:
                return "This folder has no readable COLMAP sparse model."
            case .multipleModels:
                return "This COLMAP project contains more than one sparse model. Keep a single model (sparse/0) and try again."
            case .noPosedImages:
                return "This COLMAP model registers no images."
            case .missingImageFiles(let missing, let total):
                return "This dataset is missing \(missing) of its \(total) images. Re-export it with every image included."
            }
        }
    }

    private static let maximumEnumeratedEntries = 50_000

    static let minimumDirectAdoptionPoints = 100

    public static func plan(datasetRoot: URL) throws -> DatasetImportPlan {
        let modelDirectory = try locateModelDirectory(in: datasetRoot)
        let (importedModel, format) = try ColmapModelReader.read(modelDirectory: modelDirectory)
        guard !importedModel.images.isEmpty else { throw ImportError.noPosedImages }

        let imagesDirectory = locateImagesDirectory(in: datasetRoot)
        let imagesPrefix = imagesDirectory == datasetRoot ? "" : "images/"

        var missing = 0
        var imageRefs: [DatasetImageRef] = []
        for image in importedModel.images.sorted(by: { $0.name < $1.name }) {
            let fileURL = imagesDirectory.appendingPathComponent(image.name)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                let declaredPath = imagesPrefix + image.name
                imageRefs.append(
                    DatasetImageRef(entryID: declaredPath, declaredPath: declaredPath)
                )
            } else {
                missing += 1
            }
        }
        guard missing == 0 else {
            throw ImportError.missingImageFiles(missing: missing, total: importedModel.images.count)
        }

        let model = ColmapTextModel(
            cameras: importedModel.cameras,
            images: importedModel.images.map { image in
                var canonical = image
                canonical.name = imagesPrefix + image.name
                return canonical
            },
            points: importedModel.points
        )

        let observationCount = model.images.reduce(0) { $0 + $1.observations.count }
        let complete = observationCount > 0 && model.points.lazy.filter(\.hasMultipleViews)
            .prefix(minimumDirectAdoptionPoints).count == minimumDirectAdoptionPoints

        var notes: [String] = []
        notes.append("Read a \(format == .binary ? "binary" : "text") COLMAP model with \(model.images.count) posed images.")

        let unposed = unposedImageCount(
            in: imagesDirectory,
            registeredNames: Set(importedModel.images.map(\.name))
        )
        if unposed > 0 {
            notes.append("\(unposed) images in the folder have no camera pose and are not used.")
        }

        let planModel: ColmapTextModel
        let route: DatasetGeometryRoute
        if complete {
            route = .adoptDirect
            planModel = model
        } else {
            route = .seedTriangulate
            planModel = ColmapTextModel(
                cameras: model.cameras,
                images: model.images.map { image in
                    ColmapTextImage(id: image.id, pose: image.pose, cameraID: image.cameraID, name: image.name)
                }
            )
            if !model.points.isEmpty || observationCount > 0 {
                notes.append("The model's sparse points are too sparse to adopt directly; they will be re-triangulated.")
            }
        }

        return DatasetImportPlan(
            kind: .colmap,
            route: route,
            images: imageRefs,
            model: planModel,
            notes: notes
        )
    }

    package static func isModelIndex(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func locateModelPath(sparseChildren: [String], contains: (String) throws -> Bool) throws -> String {
        var found: String?
        for name in sparseChildren where isModelIndex(name) {
            let path = "sparse/\(name)"
            guard try contains(path) else { continue }
            guard found == nil else { throw ImportError.multipleModels }
            found = path
        }
        if let found { return found }
        for path in ["sparse", "model", ""] where try contains(path) { return path }
        throw ImportError.noModelFound
    }

    static func locateModelDirectory(in root: URL) throws -> URL {
        let sparse = root.appendingPathComponent("sparse", isDirectory: true)
        let children = (try? FileManager.default.contentsOfDirectory(atPath: sparse.path)) ?? []
        let path = try locateModelPath(sparseChildren: children) { path in
            containsModel(path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true))
        }
        return path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
    }

    static func containsModel(_ directory: URL) -> Bool {
        let fileManager = FileManager.default
        return ["cameras.bin", "cameras.txt"].contains { name in
            fileManager.fileExists(atPath: directory.appendingPathComponent(name).path)
        } && ["images.bin", "images.txt"].contains { name in
            fileManager.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
    }

    private static func locateImagesDirectory(in root: URL) -> URL {
        let images = root.appendingPathComponent("images", isDirectory: true)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: images.path, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return images
        }
        return root
    }

    private static func unposedImageCount(in directory: URL, registeredNames: Set<String>) -> Int {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return 0
        }
        let base = directory.standardizedFileURL.path
        var visited = 0
        var unposed = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited > maximumEnumeratedEntries { break }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                continue
            }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base + "/") else { continue }
            let relative = String(path.dropFirst(base.count + 1))
            let ext = url.pathExtension.lowercased()
            guard ["jpg", "jpeg", "png"].contains(ext) else { continue }
            if !registeredNames.contains(relative) {
                unposed += 1
            }
        }
        return unposed
    }
}
