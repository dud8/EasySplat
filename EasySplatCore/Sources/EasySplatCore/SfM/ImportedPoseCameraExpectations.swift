import Foundation

struct ImportedPoseCameraExpectations: Sendable {
    struct Camera: Sendable {
        let calibration: ColmapTextCamera
        let modelID: Int64
        let parameterData: Data
    }

    let seedModel: ColmapTextModel
    let camerasByImageName: [String: Camera]
    let initializationReceipt: ColmapCameraInitializationReceipt

    static func resolve(
        metadata: ProjectMetadata,
        paths: ProjectPaths,
        plan: ResolvedRunPlan,
        selectedFrameManifest: [PipelineRunner.SelectedFrameMapping],
        authenticatedSeed: ColmapTextModel? = nil
    ) throws -> Self? {
        guard plan.cameraInitializationRecipe == .importedSeedPerImageV1 else {
            return nil
        }
        guard metadata.input.isDataset,
              plan.geometryBackend == .importedPoses,
              plan.datasetGeometryRoute == .seedTriangulate,
              let receipt = metadata.datasetPoseSeed,
              receipt.route == .seedTriangulate else {
            throw ColmapFeatureEvidenceStoreError.invalidEvidence
        }
        let sourceModel: ColmapTextModel
        if let authenticatedSeed {
            sourceModel = authenticatedSeed
        } else {
            try DatasetPoseSeedReceiptValidator.validateFiles(
                receipt: receipt,
                projectRoot: paths.root
            )
            sourceModel = try ColmapModelReader.readText(modelDirectory: paths.importSeedURL)
            try DatasetPoseSeedReceiptValidator.validateClosure(
                receipt: receipt,
                photoReceipts: metadata.photoInputReceipts ?? [],
                seedModel: sourceModel
            )
        }
        let sourceCameras = Dictionary(
            sourceModel.cameras.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let entries = Dictionary(
            receipt.entries.map { ($0.declaredPath, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var selectedBySource: [String: PipelineRunner.SelectedFrameMapping] = [:]
        for mapping in selectedFrameManifest {
            guard !mapping.isVideo,
                  let sourcePath = mapping.sourceProjectRelativePath,
                  let sourceSHA = mapping.sourceSHA256,
                  selectedBySource.updateValue(
                      mapping, forKey: sourcePath + ":" + sourceSHA
                  ) == nil else {
                throw ColmapFeatureEvidenceStoreError.invalidEvidence
            }
        }
        var model = sourceModel
        model.cameras = []
        var expected: [String: Camera] = [:]
        var cameraIDs = Set<Int>()
        for index in model.images.indices {
            try Task.checkCancellation()
            let image = model.images[index]
            guard let entry = entries[image.name],
                  let mapping = selectedBySource.removeValue(
                      forKey: "Originals/Photos/" + entry.adoptedFileName + ":" + entry.sourceSHA256
                  ),
                  var camera = sourceCameras[image.cameraID],
                  image.id >= 0,
                  cameraIDs.insert(image.id).inserted,
                  camera.width > 0, camera.height > 0,
                  camera.parameters.allSatisfy(\.isFinite),
                  let modelContract = ColmapModelReader.cameraModels.first(where: {
                      $0.name == camera.model && $0.parameterCount == camera.parameters.count
                  }) else {
                throw ColmapFeatureEvidenceStoreError.invalidEvidence
            }
            camera.id = image.id
            var parameterData = Data()
            for parameter in camera.parameters {
                var bits = parameter.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { parameterData.append(contentsOf: $0) }
            }
            guard expected.updateValue(
                Camera(calibration: camera, modelID: Int64(modelContract.id), parameterData: parameterData),
                forKey: mapping.outputFileName
            ) == nil else {
                throw ColmapFeatureEvidenceStoreError.invalidEvidence
            }
            model.cameras.append(camera)
            model.images[index].cameraID = camera.id
            model.images[index].name = mapping.outputFileName
        }
        guard selectedBySource.isEmpty,
              sourceCameras.count == sourceModel.cameras.count,
              entries.count == receipt.entries.count,
              model.images.count == receipt.imageCount,
              expected.count == selectedFrameManifest.count,
              let first = model.images.sorted(by: { $0.name < $1.name }).first,
              let firstCamera = expected[first.name] else {
            throw ColmapFeatureEvidenceStoreError.invalidEvidence
        }
        return Self(
            seedModel: model,
            camerasByImageName: expected,
            initializationReceipt: ColmapCameraInitializationReceipt(
                recipe: .importedSeedPerImageV1,
                cameraModel: firstCamera.calibration.model,
                singleCamera: false,
                pixelWidth: nil, pixelHeight: nil,
                diagonalFieldOfViewDegrees: nil, cameraParameters: nil,
                priorFocalLength: true
            )
        )
    }

    func verifyCanonicalCameras(at modelDirectory: URL) throws {
        let model = try ColmapModelReader.readText(modelDirectory: modelDirectory)
        let cameras = Dictionary(
            model.cameras.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !model.images.isEmpty,
              cameras.count == model.cameras.count,
              Set(model.images.map(\.name)).count == model.images.count,
              Set(model.images.map(\.cameraID)).count == model.images.count,
              Set(model.images.map(\.cameraID)) == Set(cameras.keys) else {
            throw ColmapFeatureEvidenceStoreError.invalidEvidence
        }
        for image in model.images {
            try Task.checkCancellation()
            guard let expected = camerasByImageName[image.name]?.calibration,
                  let actual = cameras[image.cameraID],
                  actual.model == expected.model,
                  actual.width == expected.width, actual.height == expected.height,
                  actual.parameters.map(\.bitPattern) == expected.parameters.map(\.bitPattern) else {
                throw ColmapFeatureEvidenceStoreError.invalidEvidence
            }
        }
    }
}
