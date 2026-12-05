import Foundation

extension PipelineRunner {
    func startMapperSnapshotWatcher(
        paths: ProjectPaths,
        attempt: Int,
        totalImageCount: Int,
        emit: @escaping @Sendable (PipelineEvent) -> Void,
        diagnostic: @escaping @Sendable (String) -> Void
    ) -> (watcher: ColmapMapperSnapshotWatcher, options: ColmapMapperSnapshotOptions)? {
        let directory = paths.colmapSnapshotsURL.appendingPathComponent(
            "attempt-\(attempt)",
            isDirectory: true
        )
        do {
            _ = try paths.resolveProjectRelativePath("SfM/colmap/snapshots/attempt-\(attempt)")
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            diagnostic("EasySplat: mapper snapshots unavailable: \(error.localizedDescription)")
            return nil
        }
        let watcher = ColmapMapperSnapshotWatcher(
            directory: directory,
            attempt: attempt,
            totalImageCount: totalImageCount,
            keepSnapshots: config.developmentOverrides.keepSfmSnapshots,
            onSnapshot: { emit(.sfmSnapshotPublished(snapshot: $0)) },
            onDiagnostic: diagnostic
        )
        let options = ColmapMapperSnapshotOptions(
            directory: directory,
            registrationInterval: ColmapMapperSnapshotWatcher.snapshotFrequency(
                selectedImageCount: totalImageCount
            )
        )
        return (watcher, options)
    }

    func removeMapperSnapshots(paths: ProjectPaths) {
        guard !config.developmentOverrides.keepSfmSnapshots,
              (try? paths.resolveProjectRelativePath("SfM/colmap/snapshots")) != nil else {
            return
        }
        try? FileManager.default.removeItem(at: paths.colmapSnapshotsURL)
    }

    func persistViewEvidence(
        paths: ProjectPaths,
        selectedImageNames: [String],
        conditioning: GeometryConditioningAnalysis? = nil,
        emit: (PipelineEvent) -> Void
    ) {
        do {
            let geometry = try SparseSceneSnapshot.loadGeometryManifest(paths: paths)
            guard let imagesDigest = geometry.modelHashes["images.txt"] else { return }
            let modelDirectory = try paths.resolveProjectRelativePath(geometry.sourceModelPath)
            let summary: ViewEvidence.ResidualSummary
            if let verified = conditioning?.verifiedViewResidualSummary(
                at: modelDirectory,
                modelHashes: geometry.modelHashes,
                maximumRayPairEvaluations: geometry.conditioning.maximumRayPairEvaluations
            ) {
                summary = verified
            } else {
                let snapshot = try GeometryModelSnapshot.capture(
                    in: modelDirectory,
                    checkCancellation: tooling.checkCancellation
                )
                guard snapshot.modelHashes == geometry.modelHashes else {
                    throw GeometryModelSnapshot.Error.modelChanged
                }
                summary = ViewEvidence.ResidualSummary(try ColmapResidualAnalyzer.viewResiduals(
                    modelDirectory: modelDirectory,
                    checkCancellation: tooling.checkCancellation
                ))
                try GeometryModelSnapshot.validate(snapshot, at: modelDirectory)
            }
            let pairEvidence = (try? BoundedFileReader.readRegularFile(
                at: paths.pairGraphEvidenceURL,
                maximumBytes: PairGraphEvidenceStore.maximumBytes
            )).flatMap { try? JSONDecoder().decode(PairGraphEvidence.self, from: $0) }
            let evidence = ViewEvidence.build(
                selectedImageNames: selectedImageNames,
                residualSummary: summary,
                imageRecords: ColmapDatabaseProgressPoller(
                    databasePath: paths.colmapDatabaseURL
                ).readImageRecords(),
                pairGraph: pairEvidence.map { ViewEvidence.VerifiedPairGraph($0) },
                modelImagesSHA256: imagesDigest,
                lowKeypointThreshold: Self.lowKeypointWarningThreshold
            )
            try ViewEvidence.save(evidence, paths: paths)
        } catch is CancellationError {
            return
        } catch {
            emit(.stageLog(
                stage: .sfmMapping,
                line: "Per-view registration evidence was not recorded: \(error.localizedDescription)",
                isError: false
            ))
        }
    }
}
