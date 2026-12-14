import Foundation

struct SelectedTrainingFrameSnapshot: Sendable, Equatable {
    let digest: String
}

package struct MsplatPublicationLineageSnapshot: Sendable, Equatable {
    package let geometryArtifact: GeometryArtifact
    package let geometryManifestSHA256: String

    package static func capture(matching training: TrainingArtifact, paths: ProjectPaths) throws -> MsplatPublicationLineageSnapshot {
        let geometry = try GeometryArtifactStore.loadManifest(from: paths.geometryManifestURL, projectPaths: paths)
        let manifestSHA = try GeometryArtifactStore.manifestDigest(matching: geometry, at: paths.geometryManifestURL)
        let derivation = training.datasetDerivation
        guard training.completionStatus == .completed,
              derivation.sourceGeometryManifestSHA256 == manifestSHA,
              derivation.sourceSelectedFramesDigest == geometry.selectedFramesDigest else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("training publication lineage")
        }
        return MsplatPublicationLineageSnapshot(geometryArtifact: geometry, geometryManifestSHA256: manifestSHA)
    }

    package func revalidate(matching training: TrainingArtifact, paths: ProjectPaths) throws {
        guard try Self.capture(matching: training, paths: paths) == self else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("training publication lineage")
        }
    }
}

extension PipelineRunner {
    func prepareMsplatDataset(
        paths: ProjectPaths,
        maxImageSize: Int,
        geometryArtifact: GeometryArtifact,
        checkpointForDatasetReuse: TrainingArtifact? = nil,
        verifiedSelectedFrameIdentities: [String: SelectedFrameContentIdentity]? = nil,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> PreparedMsplatDataset {
        progress(-1, "Checking camera solve")
        let sourceGeometryManifestSHA = try GeometryArtifactStore.manifestDigest(
            matching: geometryArtifact,
            at: paths.geometryManifestURL
        )
        let (sourceSparse, sourceSnapshot) = try verifiedGeometrySource(geometryArtifact, paths: paths)
        let canonicalRegisteredNames = try ColmapResidualAnalyzer.analyze(modelDirectory: sourceSparse).registeredImageNames
        let preparationKind = try MsplatCameraCompatibility.preparationKind(
            modelDirectory: sourceSparse, recorded: checkpointForDatasetReuse?.datasetDerivation.preparationKind
        )

        if preparationKind == .undistorted,
           geometryArtifact.resolvedSource != .imported,
           let checkpointForDatasetReuse,
           let retained = try retainedCheckpointMsplatDataset(
               paths: paths,
               checkpoint: checkpointForDatasetReuse,
               geometryArtifact: geometryArtifact,
               sourceGeometryManifestSHA256: sourceGeometryManifestSHA,
               sourceSparse: sourceSparse,
               sourceSnapshot: sourceSnapshot,
               canonicalRegisteredImageNames: canonicalRegisteredNames,
               maxImageSize: maxImageSize,
               progress: progress
           ) {
            progress(1, "Reusing corrected lens images")
            return retained
        }

        let selectedSnapshot = try verifySelectedFramesForTraining(
            paths: paths,
            geometryArtifact: geometryArtifact,
            maximumImageDimension: maxImageSize,
            progress: progress
        )
        let prepared: (url: URL, identity: MsplatDatasetIdentity, registeredImageNames: [String]) =
            if preparationKind == .undistorted {
                try await prepareUndistortedMsplatDataset(
                    paths: paths, sourceSparse: sourceSparse, sourceSnapshot: sourceSnapshot,
                    maxImageSize: maxImageSize, geometryArtifact: geometryArtifact,
                    sourceGeometryManifestSHA256: sourceGeometryManifestSHA,
                    selectedFrameSnapshot: selectedSnapshot, progress: progress
                )
            } else {
                try await prepareDirectMsplatDataset(
                    paths: paths, sourceSparse: sourceSparse, sourceSnapshot: sourceSnapshot,
                    maxImageSize: maxImageSize, geometryArtifact: geometryArtifact,
                    sourceGeometryManifestSHA256: sourceGeometryManifestSHA,
                    selectedFrameSnapshot: selectedSnapshot, progress: progress
                )
            }

        guard try GeometryArtifactStore.manifestDigest(matching: geometryArtifact, at: paths.geometryManifestURL) == sourceGeometryManifestSHA,
              prepared.registeredImageNames.count == canonicalRegisteredNames.count,
              Set(prepared.registeredImageNames) == Set(canonicalRegisteredNames) else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("geometry manifest")
        }
        try GeometryModelSnapshot.validate(sourceSnapshot, at: sourceSparse)
        let derivation = makeMsplatDatasetDerivation(
            geometryArtifact: geometryArtifact,
            sourceGeometryManifestSHA256: sourceGeometryManifestSHA,
            preparationKind: preparationKind,
            maxImageSize: maxImageSize,
            registeredImageNames: prepared.registeredImageNames,
            datasetIdentity: prepared.identity
        )
        return PreparedMsplatDataset(
            url: prepared.url,
            identity: prepared.identity,
            derivation: derivation,
            selectedFrameSnapshot: selectedSnapshot
        )
    }

    private func retainedCheckpointMsplatDataset(
        paths: ProjectPaths,
        checkpoint: TrainingArtifact,
        geometryArtifact: GeometryArtifact,
        sourceGeometryManifestSHA256: String,
        sourceSparse: URL,
        sourceSnapshot: GeometryModelSnapshot.Verified,
        canonicalRegisteredImageNames: [String],
        maxImageSize: Int,
        progress: (Double, String) -> Void
    ) throws -> PreparedMsplatDataset? {
        let derivation = checkpoint.datasetDerivation
        let expectedIdentity = MsplatDatasetIdentity(inputDigest: checkpoint.inputDigest, geometryDigest: checkpoint.geometryDigest)
        let canonicalNames = Set(canonicalRegisteredImageNames)
        let orderedRegisteredNames = geometryArtifact.orderedImageNames.filter(canonicalNames.contains)
        guard checkpoint.completionStatus == .checkpointed,
              orderedRegisteredNames.count == canonicalNames.count,
              derivation == makeMsplatDatasetDerivation(
                  geometryArtifact: geometryArtifact,
                  sourceGeometryManifestSHA256: sourceGeometryManifestSHA256,
                  preparationKind: .undistorted,
                  maxImageSize: maxImageSize,
                  registeredImageNames: orderedRegisteredNames,
                  datasetIdentity: expectedIdentity
              ) else { return nil }

        do {
            try Task.checkCancellation()
            progress(-1, "Checking saved corrected lens images")
            let dataset = try paths.resolveProjectRelativePath("Training/msplat_dataset")
            let retained = try ProjectArtifactValidator.validateRetainedMsplatDataset(paths: paths, geometry: geometryArtifact)
            guard retained.identity == expectedIdentity, retained.registeredImageNames == orderedRegisteredNames else { return nil }
            let checkpointURL = try paths.resolveProjectRelativePath("Training/checkpoints/msplat")
            _ = try MsplatCheckpointValidator.validateResume(checkpointURL: checkpointURL, artifact: checkpoint)
            try Task.checkCancellation()
            guard try GeometryArtifactStore.selectedFramesDigest(
                      orderedImageNames: geometryArtifact.orderedImageNames, projectPaths: paths
                  ) == derivation.sourceSelectedFramesDigest,
                  try GeometryArtifactStore.manifestDigest(
                      matching: geometryArtifact, at: paths.geometryManifestURL
                  ) == sourceGeometryManifestSHA256,
                  try TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths) == checkpoint else {
                return nil
            }
            try GeometryModelSnapshot.validate(sourceSnapshot, at: sourceSparse)
            try Task.checkCancellation()
            return PreparedMsplatDataset(url: dataset, identity: retained.identity, derivation: derivation, reusedCheckpointDataset: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func verifySelectedFramesForTraining(
        paths: ProjectPaths,
        geometryArtifact: GeometryArtifact,
        maximumImageDimension: Int,
        progress: (Double, String) -> Void = { _, _ in }
    ) throws -> SelectedTrainingFrameSnapshot {
        let orderedNames = geometryArtifact.orderedImageNames
        guard maximumImageDimension > 0, !orderedNames.isEmpty, orderedNames.count <= 3_000,
              Set(orderedNames).count == orderedNames.count,
              orderedNames.allSatisfy({ !$0.isEmpty && !$0.contains("/") && !$0.contains("\\") && $0 != "." && $0 != ".." }) else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("selected frame names")
        }
        progress(-1, "Checking photos (0/\(orderedNames.count))")
        let digest = try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: orderedNames, projectPaths: paths)
        guard digest == geometryArtifact.selectedFramesDigest else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("selected frames")
        }
        return SelectedTrainingFrameSnapshot(digest: digest)
    }

    private func verifiedGeometrySource(
        _ geometryArtifact: GeometryArtifact,
        paths: ProjectPaths
    ) throws -> (URL, GeometryModelSnapshot.Verified) {
        guard geometryArtifact.schemaVersion == GeometryArtifact.currentSchemaVersion else {
            throw GeometryArtifactStore.Error.invalidSchema(geometryArtifact.schemaVersion)
        }
        let sourceSparse = try paths.resolveProjectRelativePath(geometryArtifact.sourceModelPath)
        let sourceSnapshot = try GeometryModelSnapshot.capture(in: sourceSparse)
        let requiredNames = ["cameras.txt", "images.txt", "points3D.txt"]
        guard Set(geometryArtifact.modelHashes.keys) == Set(requiredNames) else {
            throw GeometryArtifactStore.Error.invalidDigest("model")
        }
        for name in requiredNames where geometryArtifact.modelHashes[name] != sourceSnapshot.modelHashes[name] {
            throw GeometryArtifactStore.Error.modelHashMismatch(name)
        }
        return (sourceSparse, sourceSnapshot)
    }

    static func undistortedImageCount(_ line: String) -> (done: Int, total: Int)? {
        guard let marker = line.range(of: "Undistorting image [") else { return nil }
        let rest = line[marker.upperBound...]
        guard let close = rest.firstIndex(of: "]") else { return nil }
        let parts = rest[..<close].split(separator: "/")
        guard parts.count == 2,
              let done = Int(parts[0].trimmingCharacters(in: .whitespaces)),
              let total = Int(parts[1].trimmingCharacters(in: .whitespaces)),
              total > 0, (0...total).contains(done) else { return nil }
        return (done, total)
    }

    private func prepareUndistortedMsplatDataset(
        paths: ProjectPaths,
        sourceSparse: URL,
        sourceSnapshot: GeometryModelSnapshot.Verified,
        maxImageSize: Int,
        geometryArtifact: GeometryArtifact,
        sourceGeometryManifestSHA256: String,
        selectedFrameSnapshot: SelectedTrainingFrameSnapshot,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> (url: URL, identity: MsplatDatasetIdentity, registeredImageNames: [String]) {
        let fm = FileManager.default
        try requireTextSparseModelFiles(at: sourceSparse)

        let stagingRoot = paths.trainingURL.appendingPathComponent(".msplat-undistort-\(UUID().uuidString)", isDirectory: true)
        let undistorterInput = stagingRoot.appendingPathComponent("verified-source", isDirectory: true)
        let workspace = stagingRoot.appendingPathComponent("workspace", isDirectory: true)
        let candidate = stagingRoot.appendingPathComponent("candidate", isDirectory: true)
        try fm.createDirectory(at: undistorterInput, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        progress(0.05, "Preparing corrected lens images")
        for name in ["cameras.txt", "images.txt", "points3D.txt"] {
            try fm.copyItem(at: sourceSparse.appendingPathComponent(name), to: undistorterInput.appendingPathComponent(name))
        }
        _ = try await regenerateBinarySparseModelFiles(at: undistorterInput)
        try requireBinarySparseModelFiles(at: undistorterInput)
        try Task.checkCancellation()
        try await tooling.colmap.runImageUndistorter(
            colmapPath: config.toolchain.colmap,
            imagePath: paths.framesSelectedURL,
            inputPath: undistorterInput,
            outputPath: workspace,
            maxImageSize: maxImageSize,
            environment: colmapUtilityEnvironment(),
            onLog: { line, _ in
                guard let count = Self.undistortedImageCount(line),
                      count.done % 5 == 0 || count.done == count.total else { return }
                progress(-1, "Preparing corrected lens images (\(count.done)/\(count.total))")
            }
        )
        try Task.checkCancellation()

        let workspaceImages = workspace.appendingPathComponent("images", isDirectory: true)
        let workspaceSparse = workspace.appendingPathComponent("sparse", isDirectory: true)
        try requireBinarySparseModelFiles(at: workspaceSparse)
        let correctedImages = try fm.contentsOfDirectory(
            at: workspaceImages,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ).filter { supportedImageExtensions.contains($0.pathExtension.lowercased()) }
        guard !correctedImages.isEmpty else { throw PipelineError.outputMissing }

        let candidateSparse = candidate.appendingPathComponent("sparse/0", isDirectory: true)
        try fm.createDirectory(at: candidateSparse, withIntermediateDirectories: true)
        try fm.moveItem(at: workspaceImages, to: candidate.appendingPathComponent("images", isDirectory: true))
        for name in ["cameras.bin", "images.bin", "points3D.bin"] {
            try Task.checkCancellation()
            try fm.moveItem(at: workspaceSparse.appendingPathComponent(name), to: candidateSparse.appendingPathComponent(name))
        }
        try requireBinarySparseModelFiles(at: candidateSparse)
        if let learnedPointInitializer = geometryArtifact.learnedPointInitializer {
            _ = try await ensureTextSparseModelFiles(at: candidateSparse)
            try mergeLearnedPointInitializer(learnedPointInitializer, paths: paths, into: candidateSparse.appendingPathComponent("points3D.txt"))
            _ = try await regenerateBinarySparseModelFiles(at: candidateSparse)
        }
        for name in ["cameras.txt", "images.txt", "points3D.txt"] {
            try? fm.removeItem(at: candidateSparse.appendingPathComponent(name))
        }
        let registeredImageNames = try registeredMsplatImageNames(paths: paths, sparseDirectory: candidateSparse, geometryArtifact: geometryArtifact)
        guard registeredImageNames.count == geometryArtifact.registeredViewCount,
              correctedImages.map(\.lastPathComponent).sorted() == registeredImageNames.sorted() else {
            throw PipelineError.outputMissing
        }
        let published = try finalizeAndPublishMsplatCandidate(
            candidate, candidateSparse: candidateSparse, paths: paths, sourceSparse: sourceSparse,
            sourceSnapshot: sourceSnapshot, geometryArtifact: geometryArtifact,
            sourceGeometryManifestSHA256: sourceGeometryManifestSHA256,
            selectedFrameSnapshot: selectedFrameSnapshot, maximumImageDimension: maxImageSize
        )
        progress(1.0, "Corrected lens images are ready")
        return (published.dataset, published.identity, registeredImageNames)
    }

    private func prepareDirectMsplatDataset(
        paths: ProjectPaths,
        sourceSparse: URL,
        sourceSnapshot: GeometryModelSnapshot.Verified,
        maxImageSize: Int,
        geometryArtifact: GeometryArtifact,
        sourceGeometryManifestSHA256: String,
        selectedFrameSnapshot: SelectedTrainingFrameSnapshot,
        progress: (Double, String) -> Void
    ) async throws -> (url: URL, identity: MsplatDatasetIdentity, registeredImageNames: [String]) {
        let fm = FileManager.default
        let stagingRoot = paths.trainingURL.appendingPathComponent(".msplat-prepare-\(UUID().uuidString)", isDirectory: true)
        let candidate = stagingRoot.appendingPathComponent("candidate", isDirectory: true)
        let images = candidate.appendingPathComponent("images", isDirectory: true)
        let sparse = candidate.appendingPathComponent("sparse/0", isDirectory: true)
        try fm.createDirectory(at: images, withIntermediateDirectories: true)
        try fm.createDirectory(at: sparse, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let imageFiles = try ProjectPaths.artifactEntries(in: paths.framesSelectedURL)
            .filter { supportedImageExtensions.contains($0.pathExtension.lowercased()) }
        guard !imageFiles.isEmpty else { throw PipelineError.invalidInput }
        let imageTotal = max(1, imageFiles.count)
        for (index, url) in imageFiles.enumerated() {
            try Task.checkCancellation()
            let dest = images.appendingPathComponent(url.lastPathComponent)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: url, to: dest)
            if index % 5 == 0 || index + 1 == imageFiles.count {
                progress(0.7 * (Double(index + 1) / Double(imageTotal)), "Preparing msplat dataset (images) \(index + 1)/\(imageTotal)")
            }
        }

        try requireTextSparseModelFiles(at: sourceSparse)
        let textFiles = Set(["cameras.txt", "images.txt", "points3D.txt"])
        let fileItems = try fm.contentsOfDirectory(at: sourceSparse, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            .filter { textFiles.contains($0.lastPathComponent) && ((try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false) }
        let sparseTotal = max(1, fileItems.count)
        for (index, file) in fileItems.enumerated() {
            try Task.checkCancellation()
            let dest = sparse.appendingPathComponent(file.lastPathComponent)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: file, to: dest)
            progress(0.7 + 0.25 * (Double(index + 1) / Double(sparseTotal)), "Preparing msplat dataset (sparse) \(index + 1)/\(sparseTotal)")
        }

        progress(0.98, "Preparing msplat dataset (sparse): ensuring binary model files.")
        if let learnedPointInitializer = geometryArtifact.learnedPointInitializer {
            try mergeLearnedPointInitializer(learnedPointInitializer, paths: paths, into: sparse.appendingPathComponent("points3D.txt"))
        }
        _ = try await regenerateBinarySparseModelFiles(at: sparse)
        try requireBinarySparseModelFiles(at: sparse)
        for name in ["cameras.txt", "images.txt", "points3D.txt"] {
            try fm.removeItem(at: sparse.appendingPathComponent(name))
        }
        let registeredImageNames = try registeredMsplatImageNames(paths: paths, sparseDirectory: sparse, geometryArtifact: geometryArtifact)
        guard registeredImageNames.count == geometryArtifact.registeredViewCount else { throw PipelineError.outputMissing }
        let registeredSet = Set(registeredImageNames)
        for image in imageFiles where !registeredSet.contains(image.lastPathComponent) {
            try fm.removeItem(at: images.appendingPathComponent(image.lastPathComponent))
        }
        guard try ProjectPaths.artifactEntries(in: images).map(\.lastPathComponent).sorted() == registeredImageNames.sorted() else {
            throw PipelineError.outputMissing
        }
        progress(0.99, "Preparing msplat dataset (sparse): conversion complete.")
        let published = try finalizeAndPublishMsplatCandidate(
            candidate, candidateSparse: sparse, paths: paths, sourceSparse: sourceSparse,
            sourceSnapshot: sourceSnapshot, geometryArtifact: geometryArtifact,
            sourceGeometryManifestSHA256: sourceGeometryManifestSHA256,
            selectedFrameSnapshot: selectedFrameSnapshot, maximumImageDimension: maxImageSize
        )
        progress(1.0, "Preparing msplat dataset: ready.")
        return (published.dataset, published.identity, registeredImageNames)
    }

    private func finalizeAndPublishMsplatCandidate(
        _ candidate: URL,
        candidateSparse: URL,
        paths: ProjectPaths,
        sourceSparse: URL,
        sourceSnapshot: GeometryModelSnapshot.Verified,
        geometryArtifact: GeometryArtifact,
        sourceGeometryManifestSHA256: String,
        selectedFrameSnapshot: SelectedTrainingFrameSnapshot,
        maximumImageDimension: Int
    ) throws -> (dataset: URL, identity: MsplatDatasetIdentity) {
        try Task.checkCancellation()
        try MsplatOrientationOverlay.write(geometryArtifact.canonicalOrientation, to: candidateSparse)
        let identity = try msplatDatasetIdentity(at: candidate)
        try Task.checkCancellation()
        try GeometryModelSnapshot.validate(sourceSnapshot, at: sourceSparse)
        guard try GeometryArtifactStore.manifestDigest(matching: geometryArtifact, at: paths.geometryManifestURL) == sourceGeometryManifestSHA256,
              try verifySelectedFramesForTraining(paths: paths, geometryArtifact: geometryArtifact, maximumImageDimension: maximumImageDimension) == selectedFrameSnapshot else {
            throw GeometryArtifactStore.Error.artifactDigestMismatch("selected frames")
        }

        let fm = FileManager.default
        let dataset = paths.trainingURL.appendingPathComponent("msplat_dataset", isDirectory: true)
        let backup = paths.trainingURL.appendingPathComponent(".msplat-dataset-backup", isDirectory: true)
        try removeItemIfPresent(backup)
        if entryExists(at: dataset) { try fm.moveItem(at: dataset, to: backup) }
        do {
            try fm.moveItem(at: candidate, to: dataset)
            guard try msplatDatasetIdentity(at: dataset) == identity else {
                throw GeometryArtifactStore.Error.artifactDigestMismatch("selected frames")
            }
            try removeItemIfPresent(backup)
            return (dataset, identity)
        } catch {
            try? removeItemIfPresent(dataset)
            if entryExists(at: backup) { try? fm.moveItem(at: backup, to: dataset) }
            throw error
        }
    }

    private func mergeLearnedPointInitializer(
        _ initializer: LearnedPointInitializerArtifact,
        paths: ProjectPaths,
        into pointsURL: URL
    ) throws {
        let initializerURL = try paths.resolveProjectRelativePath(initializer.path)
        try Da3LearnedPointInitializer.merge(
            learnedPointsURL: initializerURL, into: pointsURL,
            expectedPointCount: initializer.pointCount, maximumPointCount: initializer.pointCount,
            expectedSHA256: initializer.sha256
        )
    }

    func currentMsplatDatasetDerivation(
        paths: ProjectPaths,
        geometryArtifact: GeometryArtifact,
        recorded: MsplatDatasetPreparationKind,
        maxImageSize: Int
    ) throws -> MsplatDatasetDerivationArtifact {
        let _ = try verifySelectedFramesForTraining(
            paths: paths, geometryArtifact: geometryArtifact, maximumImageDimension: maxImageSize
        )
        let sourceSparse = try paths.resolveProjectRelativePath(geometryArtifact.sourceModelPath)
        let preparationKind = try MsplatCameraCompatibility.preparationKind(
            modelDirectory: sourceSparse, recorded: recorded
        )
        let dataset = paths.trainingURL.appendingPathComponent("msplat_dataset", isDirectory: true)
        let images = dataset.appendingPathComponent("images", isDirectory: true)
        let sparse = dataset.appendingPathComponent("sparse/0", isDirectory: true)
        let registeredImageNames = try registeredMsplatImageNames(paths: paths, sparseDirectory: sparse, geometryArtifact: geometryArtifact)
        guard registeredImageNames.count == geometryArtifact.registeredViewCount,
              try ProjectPaths.artifactEntries(in: images).map(\.lastPathComponent).sorted() == registeredImageNames.sorted() else {
            throw PipelineError.outputMissing
        }
        let identity = try msplatDatasetIdentity(at: dataset)
        return makeMsplatDatasetDerivation(
            geometryArtifact: geometryArtifact,
            sourceGeometryManifestSHA256: try GeometryArtifactStore.manifestDigest(matching: geometryArtifact, at: paths.geometryManifestURL),
            preparationKind: preparationKind,
            maxImageSize: maxImageSize,
            registeredImageNames: registeredImageNames,
            datasetIdentity: identity
        )
    }

    private func makeMsplatDatasetDerivation(
        geometryArtifact: GeometryArtifact,
        sourceGeometryManifestSHA256: String,
        preparationKind: MsplatDatasetPreparationKind,
        maxImageSize: Int,
        registeredImageNames: [String],
        datasetIdentity: MsplatDatasetIdentity
    ) -> MsplatDatasetDerivationArtifact {
        MsplatDatasetDerivationArtifact(
            sourceGeometryManifestSHA256: sourceGeometryManifestSHA256,
            sourceSelectedFramesDigest: geometryArtifact.selectedFramesDigest,
            preparationKind: preparationKind,
            maximumImageDimension: maxImageSize,
            toolchainVersion: geometryArtifact.provenance.toolchainVersion,
            colmapProvenance: geometryArtifact.provenance.solver,
            registeredImageNames: registeredImageNames,
            datasetInputDigest: datasetIdentity.inputDigest,
            datasetGeometryDigest: datasetIdentity.geometryDigest
        )
    }

    func msplatDatasetIdentity(at datasetURL: URL) throws -> MsplatDatasetIdentity {
        try MsplatDatasetIdentity.compute(
            imageDirectory: datasetURL.appendingPathComponent("images", isDirectory: true),
            sparseDirectory: datasetURL.appendingPathComponent("sparse/0", isDirectory: true)
        )
    }

    private func registeredMsplatImageNames(
        paths: ProjectPaths,
        sparseDirectory: URL,
        geometryArtifact: GeometryArtifact
    ) throws -> [String] {
        if geometryArtifact.resolvedSource == .imported {
            return try ColmapModelReader.readImageNames(modelDirectory: sparseDirectory).sorted()
        }
        return try ColmapSparseModelMembershipReader(
            databaseURL: paths.colmapDatabaseURL,
            selectedImageNames: geometryArtifact.orderedImageNames
        ).registeredImageNames(in: sparseDirectory, checkCancellation: { try Task.checkCancellation() })
    }

    private func entryExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
            || ((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil)
    }

    func requireTextSparseModelFiles(at url: URL) throws {
        let fm = FileManager.default
        guard ["cameras.txt", "images.txt", "points3D.txt"].allSatisfy({ fm.fileExists(atPath: url.appendingPathComponent($0).path) }) else {
            throw PipelineError.outputMissing
        }
    }

    func requireBinarySparseModelFiles(at url: URL) throws {
        let fm = FileManager.default
        for name in ["cameras.bin", "images.bin", "points3D.bin"] {
            let file = url.appendingPathComponent(name)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard fm.fileExists(atPath: file.path), values.isRegularFile == true,
                  values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
                throw PipelineError.outputMissing
            }
        }
    }

    func msplatToolPath() -> URL { config.toolchain.msplat }
    func msplatMetallibPath() -> URL { config.toolchain.metallib }

    func trainingAdmission(
        metadata: ProjectMetadata,
        plan: ResolvedRunPlan,
        hardware: HardwareProfile,
        checkpoint: TrainingArtifact?
    ) throws -> (observation: TrainingResourceAdmission, budget: Int64) {
        let checkpointBytes = checkpoint?.memoryBudgetBytes
        let policy = TrainingMemoryBudget.resourcePolicyForRetry(
            requestedPolicy: metadata.requestedRunOptions.resourcePolicy,
            retryBudgetBytes: metadata.trainingMemoryRetryBudgetBytes,
            hardware: hardware
        )
        let observation = try TrainingMemoryBudget.admit(observing: tooling.trainingResourceObserver, resourcePolicy: policy)
        var minimum: Int64?
        if let ceiling = metadata.trainingMemoryRetryBudgetBytes {
            if let failure = metadata.trainingMemoryRecovery, (checkpointBytes ?? 0) < failure.requiredBytes {
                minimum = failure.requiredBytes
            } else if let source = metadata.trainingMemoryRetrySourceBudgetBytes,
                      let checkpointBytes, checkpointBytes <= source, source < ceiling {
                minimum = source + 1
            }
        }
        do {
            let fixedBudget = metadata.trainingMemoryRetryBudgetBytes != nil || metadata.trainingMemoryRecovery != nil
            let bytes = try TrainingMemoryBudget.trainerBudget(
                plannedBytes: plan.trainerMemoryBudgetBytes, checkpointBytes: checkpointBytes,
                checkpointMinimumBytes: fixedBudget ? nil : checkpoint?.minimumResumeBudgetBytes,
                retryMinimumBytes: minimum, admission: observation
            )
            return (observation, bytes)
        } catch let TrainingResourceAdmissionError.insufficientAvailableMemory(required, available) where checkpointBytes != nil {
            throw TrainingResourceAdmissionError.insufficientAvailableMemoryForResume(requiredBytes: required, availableBytes: available)
        }
    }

    func validatedMsplatResume(
        paths: ProjectPaths,
        profile: DetailProfile,
        cameraOrderSeed: UInt64,
        resolvedPlan: ResolvedRunPlan,
        datasetIdentity: MsplatDatasetIdentity,
        datasetDerivation: MsplatDatasetDerivationArtifact
    ) throws -> (artifact: TrainingArtifact, checkpoint: MsplatCheckpointReceipt)? {
        guard FileManager.default.fileExists(atPath: paths.trainingManifestURL.path) else { return nil }
        let artifact = try TrainingArtifactStore.load(from: paths.trainingManifestURL, projectPaths: paths)
        guard artifact.completionStatus == .checkpointed,
              artifact.detailProfile == profile,
              artifact.iterationLimit == resolvedPlan.trainerIterationLimit,
              artifact.plateauWindow == resolvedPlan.plateauWindow,
              artifact.memoryBudgetBytes > 0,
              artifact.cameraOrderSeed == cameraOrderSeed,
              artifact.checkpointPath == "Training/checkpoints/msplat" else {
            throw MsplatCheckpointValidationError("saved training state does not match the resolved training plan")
        }
        do {
            guard artifact.inputDigest == datasetIdentity.inputDigest,
                  artifact.geometryDigest == datasetIdentity.geometryDigest,
                  artifact.datasetDerivation == datasetDerivation else {
                throw MsplatCheckpointValidationError("saved training state does not match the current input or geometry")
            }
            let checkpointURL = try paths.resolveProjectRelativePath("Training/checkpoints").appendingPathComponent("msplat", isDirectory: true)
            let checkpoint = try MsplatCheckpointValidator.validateResume(checkpointURL: checkpointURL, artifact: artifact)
            return (artifact, checkpoint)
        } catch let error as MsplatRunPolicyMismatchError {
            throw error
        } catch let error as MsplatCheckpointValidationError {
            throw error
        } catch {
            throw MsplatCheckpointValidationError(error.localizedDescription)
        }
    }

    @discardableResult
    func persistMsplatCheckpoint(
        _ receipt: MsplatCheckpointReceipt,
        profile: DetailProfile,
        cameraOrderSeed: UInt64,
        resolvedPlan: ResolvedRunPlan,
        resourceAdmission: TrainingResourceAdmission,
        datasetIdentity: MsplatDatasetIdentity,
        datasetDerivation: MsplatDatasetDerivationArtifact,
        paths: ProjectPaths
    ) throws -> TrainingArtifact {
        guard receipt.inputDigest == datasetIdentity.inputDigest,
              receipt.geometryDigest == datasetIdentity.geometryDigest,
              datasetDerivation.datasetInputDigest == datasetIdentity.inputDigest,
              datasetDerivation.datasetGeometryDigest == datasetIdentity.geometryDigest,
              receipt.memoryBudgetBytes > 0,
              receipt.memoryBudgetBytes <= resolvedPlan.trainerMemoryBudgetBytes,
              UInt64(exactly: receipt.memoryBudgetBytes).map({ $0 <= resourceAdmission.allowedTrainerBytes }) == true,
              TrainingMemoryBudget.isValid(resourceAdmission),
              receipt.droppedIntersectionCount == 0 else {
            throw MsplatCheckpointValidationError("native checkpoint identity does not match the prepared dataset")
        }
        let artifact = TrainingArtifact(
            trainerVersion: MsplatRunner.trainerVersion,
            runtimeVersion: MsplatRunner.runtimeVersion,
            trainerBuildDigest: receipt.trainerBuildDigest,
            inputDigest: receipt.inputDigest,
            geometryDigest: receipt.geometryDigest,
            datasetDerivation: datasetDerivation,
            detailProfile: profile,
            iterationLimit: resolvedPlan.trainerIterationLimit,
            plateauWindow: resolvedPlan.plateauWindow,
            cameraOrderSeed: cameraOrderSeed,
            completedIteration: receipt.iteration,
            checkpointPath: "Training/checkpoints/msplat",
            checkpointDigest: receipt.payloadSHA256,
            outputPath: nil,
            gaussianCount: receipt.gaussianCount,
            elapsedSeconds: nil,
            peakMemoryBytes: receipt.peakMemoryBytes,
            memoryBudgetBytes: receipt.memoryBudgetBytes,
            resourceAdmission: resourceAdmission,
            rasterFallbackCount: receipt.rasterFallbackCount,
            rasterExactFallbackElapsedSeconds: receipt.rasterExactFallbackElapsedSeconds,
            rasterExactBufferGrowthCount: receipt.rasterExactBufferGrowthCount,
            rasterExactBufferBytesAdded: receipt.rasterExactBufferBytesAdded,
            rasterReplayElapsedSeconds: receipt.rasterReplayElapsedSeconds,
            rasterPeakExactIntersectionCapacity: receipt.rasterPeakExactIntersectionCapacity,
            droppedIntersectionCount: receipt.droppedIntersectionCount,
            completionStatus: .checkpointed
        )
        try TrainingArtifactStore.persist(artifact, paths: paths)
        return artifact
    }

    @discardableResult
    func persistMsplatCompletion(
        _ result: MsplatTrainingResult,
        profile: DetailProfile,
        cameraOrderSeed: UInt64,
        resolvedPlan: ResolvedRunPlan,
        resourceAdmission: TrainingResourceAdmission,
        datasetIdentity: MsplatDatasetIdentity,
        datasetDerivation: MsplatDatasetDerivationArtifact,
        paths: ProjectPaths,
        verifiedOutputEvidence: ValidatedPlyArtifactEvidence? = nil
    ) throws -> TrainingArtifact {
        guard result.inputDigest == datasetIdentity.inputDigest,
              result.geometryDigest == datasetIdentity.geometryDigest,
              datasetDerivation.datasetInputDigest == datasetIdentity.inputDigest,
              datasetDerivation.datasetGeometryDigest == datasetIdentity.geometryDigest else {
            throw PipelineError.outputMissing
        }
        let outputEvidence: ValidatedPlyArtifactEvidence
        if let verifiedOutputEvidence {
            outputEvidence = verifiedOutputEvidence
        } else {
            do {
                outputEvidence = try ProjectArtifactValidator.validatedPlyEvidence(at: paths.msplatOutputURL)
            } catch {
                throw PipelineError.outputMissing
            }
        }
        guard result.memoryBudgetBytes > 0,
              result.memoryBudgetBytes <= resolvedPlan.trainerMemoryBudgetBytes,
              UInt64(exactly: result.memoryBudgetBytes).map({ $0 <= resourceAdmission.allowedTrainerBytes }) == true,
              TrainingMemoryBudget.isValid(resourceAdmission),
              result.droppedIntersectionCount == 0,
              outputEvidence.vertexCount == result.gaussianCount else {
            throw PipelineError.outputMissing
        }
        let artifact = TrainingArtifact(
            trainerVersion: MsplatRunner.trainerVersion,
            runtimeVersion: MsplatRunner.runtimeVersion,
            trainerBuildDigest: result.trainerBuildDigest,
            inputDigest: result.inputDigest,
            geometryDigest: result.geometryDigest,
            datasetDerivation: datasetDerivation,
            detailProfile: profile,
            iterationLimit: result.iterationLimit,
            plateauWindow: result.plateauWindow,
            cameraOrderSeed: cameraOrderSeed,
            completedIteration: result.completedIteration,
            checkpointPath: nil,
            checkpointDigest: nil,
            outputPath: "Training/msplat/splat.ply",
            outputSHA256: outputEvidence.sha256,
            outputBytes: Int64(outputEvidence.byteCount),
            gaussianCount: result.gaussianCount,
            elapsedSeconds: result.elapsedSeconds,
            peakMemoryBytes: result.peakMemoryBytes,
            memoryBudgetBytes: result.memoryBudgetBytes,
            resourceAdmission: resourceAdmission,
            rasterFallbackCount: result.rasterFallbackCount,
            rasterExactFallbackElapsedSeconds: result.rasterExactFallbackElapsedSeconds,
            rasterExactBufferGrowthCount: result.rasterExactBufferGrowthCount,
            rasterExactBufferBytesAdded: result.rasterExactBufferBytesAdded,
            rasterReplayElapsedSeconds: result.rasterReplayElapsedSeconds,
            rasterPeakExactIntersectionCapacity: result.rasterPeakExactIntersectionCapacity,
            droppedIntersectionCount: result.droppedIntersectionCount,
            sceneBounds: outputEvidence.sceneBounds,
            completionStatus: .completed
        )
        try TrainingArtifactStore.persist(artifact, paths: paths)
        return artifact
    }

    func removeDisposableCompletedTrainingPayload(
        paths: ProjectPaths,
        publishedResult: ValidatedPublishedResult,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        try TrainingArtifactStore.removeDisposableCompletedPayload(paths: paths, publishedResult: publishedResult, operations: operations)
    }

    func removeDisposableCompletedTrainingPayload(
        paths: ProjectPaths,
        projectRootDescriptor: Int32,
        publishedResult: ValidatedPublishedResult,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        try TrainingArtifactStore.removeDisposableCompletedPayload(
            paths: paths, projectRootDescriptor: projectRootDescriptor,
            publishedResult: publishedResult, operations: operations
        )
    }

    func removeTrainingPreviewPayload(
        paths: ProjectPaths,
        operations: TrainingFilesystemOperations = .live
    ) throws {
        try TrainingArtifactStore.removePreviewPayload(paths: paths, operations: operations)
    }
}
