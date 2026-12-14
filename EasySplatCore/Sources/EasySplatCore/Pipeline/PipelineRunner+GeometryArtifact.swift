import Foundation

extension GeometryArtifact {
    // The optional ESF1 file contains one point ID and six floats per record.
    // Older projects have no digest. A missing or damaged file still allows
    // ordinary initialization from the validated sparse model.
    func pointFisher(in paths: ProjectPaths) -> (url: URL, digest: String)? {
        guard resolvedSource == .computed, learnedPointInitializer == nil, pointCount > 0,
              let url = try? paths.resolveProjectRelativePath(ProjectPaths.sfmFisherPath),
              let file = try? BoundedFileReader.openRegularFile(at: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 16), header.count == 16,
              header.starts(with: "ESF1".utf8),
              header[4..<8].elementsEqual([1, 0, 0, 0]) else { return nil }
        let count = header.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        guard count > 0, count <= UInt64(pointCount), let size = try? file.seekToEnd(),
              size >= 16, (size - 16).isMultiple(of: 32), (size - 16) / 32 == count,
              let digest = try? GeometryArtifactStore.sha256(of: url, maximumBytes: size, shouldCancel: { Task.isCancelled }),
              sfmFisherSHA256 == nil || sfmFisherSHA256 == digest else { return nil }
        return (url, digest)
    }
}

extension PipelineRunner {
    func validatedConditionedGeometry(
        modelDirectory: URL,
        selectedFrames: [URL],
        minimumRegisteredViewCount: Int? = nil,
        admittedViewCount: Int? = nil,
        requireStrongObservationCoverage: Bool
    ) throws -> GeometryConditioningAnalysis {
        let analysis: GeometryConditioningAnalysis
        do {
            analysis = try ColmapResidualAnalyzer.analyzeConditioning(
                modelDirectory: modelDirectory,
                maximumRayPairEvaluations: GeometryConditioningArtifact.defaultMaximumRayPairEvaluations,
                includeViewEvidence: true,
                checkCancellation: { try Task.checkCancellation() }
            )
        } catch let failure as GeometryConditioningFailure {
            throw PipelineError.geometryConditioningRejected(failure)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PipelineError.geometryResidualsUnavailable(error.localizedDescription)
        }

        let residuals = analysis.residuals
        let requiredRegisteredViews: Int
        if let minimumRegisteredViewCount {
            guard minimumRegisteredViewCount > 0, minimumRegisteredViewCount <= selectedFrames.count else {
                throw PipelineError.geometryCoverageTooLow(
                    registered: residuals.registeredViewCount,
                    total: selectedFrames.count
                )
            }
            requiredRegisteredViews = minimumRegisteredViewCount
        } else if let admittedViewCount, admittedViewCount > 0, admittedViewCount <= selectedFrames.count {
            requiredRegisteredViews = Int(ceil(Double(admittedViewCount) * ReconstructionScorer.minimumRegisteredViewFraction))
        } else {
            requiredRegisteredViews = Int(ceil(Double(selectedFrames.count) * ReconstructionScorer.minimumRegisteredViewFraction))
        }

        let selectedNames = Set(selectedFrames.map(\.lastPathComponent))
        guard Set(residuals.registeredImageNames).isSubset(of: selectedNames) else {
            throw PipelineError.geometryRegisteredImagesMismatch
        }
        guard residuals.registeredViewCount >= requiredRegisteredViews else {
            throw PipelineError.geometryCoverageTooLow(registered: residuals.registeredViewCount, total: selectedFrames.count)
        }
        guard residuals.measuredImageNames.count >= requiredRegisteredViews else {
            throw PipelineError.geometryResidualCoverageTooLow(
                measured: residuals.measuredImageNames.count,
                total: selectedFrames.count
            )
        }
        if requireStrongObservationCoverage {
            let stronglyMeasured = residuals.observationCountByImage.values.filter {
                $0 >= GeometryArtifactStore.minimumLearnedObservationsPerView
            }.count
            guard stronglyMeasured >= requiredRegisteredViews else {
                throw PipelineError.geometryResidualCoverageTooLow(measured: stronglyMeasured, total: selectedFrames.count)
            }
        }
        guard residuals.medianPixelResidual <= GeometryArtifactStore.maximumMedianPixelResidual,
              residuals.p90PixelResidual <= GeometryArtifactStore.maximumP90PixelResidual else {
            throw PipelineError.geometryResidualsTooHigh(
                median: residuals.medianPixelResidual,
                p90: residuals.p90PixelResidual
            )
        }
        return analysis
    }

    func requirePublishedGeometry(
        _ published: GeometryConditioningAnalysis,
        matches accepted: GeometryConditioningAnalysis,
        at modelDirectory: URL
    ) throws {
        do {
            try GeometryModelSnapshot.validate(accepted.modelSnapshot, at: modelDirectory)
            try GeometryModelSnapshot.validate(published.modelSnapshot, at: modelDirectory)
        } catch {
            throw PipelineError.geometryResidualsUnavailable("The published geometry model changed after acceptance")
        }
        let expectedNames = ["cameras.txt", "images.txt", "points3D.txt"]
        let acceptedClosure = GeometryArtifactStore.modelClosureDigest(accepted.modelSnapshot.modelHashes, expectedNames: expectedNames)
        let publishedClosure = GeometryArtifactStore.modelClosureDigest(published.modelSnapshot.modelHashes, expectedNames: expectedNames)
        guard accepted.residuals == published.residuals,
              accepted.measurement == published.measurement,
              accepted.modelSnapshot.modelHashes == published.modelSnapshot.modelHashes,
              acceptedClosure != nil,
              acceptedClosure == publishedClosure else {
            throw PipelineError.geometryResidualsUnavailable("The published geometry did not exactly match the accepted candidate")
        }
    }

    func persistMeasuredGeometryArtifact(
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        resolvedPlan: ResolvedRunPlan,
        mapper: String,
        acceptedDa3ModelSubdirectory: String?,
        selectedFrames: [URL],
        selectedFrameManifest: [SelectedFrameMapping],
        inputSnapshots: [RuntimeInputSnapshotLease.Snapshot],
        peakMemoryBytes: Int64,
        pairGraph: PairGraphArtifact,
        mapping: MappingArtifact,
        workerExecution: GeometryWorkerExecutionArtifact,
        acceptedAnalysis: GeometryConditioningAnalysis,
        currentMappingDurationSeconds: () -> TimeInterval?
    ) throws {
        let modelDirectory = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
        try validateCanonicalGeometryCandidate(acceptedAnalysis: acceptedAnalysis, at: modelDirectory, peakMemoryBytes: peakMemoryBytes)

        let orderedFrames = selectedFrames.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let cameraGroupingEvidence = try Self.colmapCameraGroupingEvidence(
            imageNames: selectedFrames.map(\.lastPathComponent),
            manifest: selectedFrameManifest
        )
        let importedCameraExpectations = try ImportedPoseCameraExpectations.resolve(
            metadata: metadata, paths: paths, plan: resolvedPlan, selectedFrameManifest: selectedFrameManifest
        )
        try importedCameraExpectations?.verifyCanonicalCameras(at: modelDirectory)
        let expectedCameraInitialization = try importedCameraExpectations?.initializationReceipt
            ?? ColmapCameraInitializationReceipt.resolve(
                plan: resolvedPlan,
                detailProfile: metadata.requestedRunOptions.detailProfile,
                selectedImages: selectedFrames
            )
        let featureEvidence = try ColmapFeatureEvidenceStore.loadVerified(
            from: paths.colmapFeatureEvidenceURL,
            expectedImageNames: selectedFrames.map(\.lastPathComponent),
            expectedCameraEvidence: cameraGroupingEvidence,
            expectedCameraGroupingMode: importedCameraExpectations != nil ? .preserveExisting : Self.colmapCameraGroupingMode(
                cameraGrouping: resolvedPlan.cameraGrouping,
                evidence: cameraGroupingEvidence
            ),
            expectedCameraInitializationReceipt: expectedCameraInitialization,
            importedCameraExpectations: importedCameraExpectations,
            databaseURL: paths.colmapDatabaseURL,
            projectPaths: paths
        )

        let isRetainedPartialScene = mapping.partialSceneAcceptance != nil
        let provenance: GeometryProvenance = if isRetainedPartialScene {
            GeometryProvenance(
                toolchainVersion: "unrecorded (retained solve)",
                solver: GeometryComponentProvenance(
                    identifier: "colmap", version: "unrecorded", revision: "unrecorded",
                    payloadSHA256: workerExecution.colmapRuntimeClosure.closureSHA256
                ),
                runtime: nil, model: nil
            )
        } else {
            try geometryProvenance(
                acceptedDa3ModelSubdirectory: acceptedDa3ModelSubdirectory,
                colmapRuntimeClosure: workerExecution.colmapRuntimeClosure
            )
        }
        let solverVersion = isRetainedPartialScene
            ? "\(mapper); retained COLMAP (source version unrecorded)"
            : "\(mapper); COLMAP \(provenance.solver.version) (git \(provenance.solver.revision.prefix(7)))"
        let runtimeVersion = if isRetainedPartialScene {
            "retained COLMAP runtime \(workerExecution.colmapRuntimeClosure.closureSHA256)"
        } else if let runtime = provenance.runtime {
            "toolchain \(provenance.toolchainVersion); \(runtime.identifier) \(runtime.version) (git \(runtime.revision.prefix(7)))"
        } else {
            "toolchain \(provenance.toolchainVersion)"
        }
        let modelVersion = provenance.model.map { "\($0.identifier)@\($0.revision)" } ?? "none"

        let learnedPointInitializer: LearnedPointInitializerArtifact?
        if provenance.model != nil {
            let manifest = try Da3CoverageManifest.load(from: paths.da3CoverageManifestURL)
            let maxPoints = da3MaxPointsPreference(detailProfile: metadata.requestedRunOptions.detailProfile)
            guard manifest.maxPoints == maxPoints, let pointCount = manifest.fusedSparsePointCount,
                  pointCount > 0, pointCount <= maxPoints else {
                throw PipelineError.outputMissing
            }
            let validation = try Da3LearnedPointInitializer.inspect(
                learnedPointsURL: paths.colmapSeedModelURL.appendingPathComponent("learned_points3D.txt"),
                expectedPointCount: pointCount,
                maximumPointCount: maxPoints
            )
            learnedPointInitializer = LearnedPointInitializerArtifact(
                path: "SfM/colmap/seed/0/learned_points3D.txt",
                sha256: validation.sha256,
                pointCount: validation.pointCount
            )
        } else {
            learnedPointInitializer = nil
        }

        let tail = try measureGeometryTail(
            metadata: metadata,
            paths: paths,
            resolvedPlan: resolvedPlan,
            orderedFrames: orderedFrames,
            selectedFrameManifest: selectedFrameManifest,
            inputSnapshots: inputSnapshots,
            acceptedAnalysis: acceptedAnalysis,
            modelDirectory: modelDirectory,
            currentMappingDurationSeconds: currentMappingDurationSeconds
        )
        let residuals = acceptedAnalysis.residuals
        var artifact = GeometryArtifact(
            schemaVersion: GeometryArtifact.currentSchemaVersion,
            solverVersion: solverVersion,
            runtimeVersion: runtimeVersion,
            modelVersion: modelVersion,
            inputDigest: tail.inputDigest,
            selectedFramesDigest: tail.selectedFramesDigest,
            orderedImageNames: tail.orderedImageNames,
            orderedImageTimestamps: tail.orderedTimestamps,
            sourceModelPath: "SfM/colmap/sparse/0",
            poseConvention: "world-to-camera",
            quaternionOrder: "wxyz",
            handedness: "right-handed",
            scaleType: "arbitrary-sim3",
            cameraModel: residuals.cameraModel,
            cameraGrouping: resolvedPlan.cameraGrouping,
            cameraGroupingReceipt: featureEvidence.cameraGroupingReceipt,
            cameraInitializationReceipt: featureEvidence.cameraInitializationReceipt,
            featureDatabaseDigest: featureEvidence.featureDatabaseDigest,
            registeredViewCount: residuals.registeredViewCount,
            totalViewCount: orderedFrames.count,
            observationCount: residuals.observationCount,
            pointCount: residuals.pointCount,
            residualProvenance: residuals.provenance,
            medianPixelResidual: residuals.medianPixelResidual,
            p90PixelResidual: residuals.p90PixelResidual,
            conditioning: tail.conditioning,
            timings: tail.timings,
            peakMemoryBytes: peakMemoryBytes,
            modelHashes: tail.sourceModelHashes,
            provenance: provenance,
            workerExecution: workerExecution,
            pairGraph: pairGraph,
            mapping: mapping,
            learnedPointInitializer: learnedPointInitializer,
            canonicalOrientation: tail.orientation.artifact
        )
        artifact.sfmFisherSHA256 = artifact.pointFisher(in: paths)?.digest
        try Task.checkCancellation()
        try persistGeometryArtifact(artifact, metadata: &metadata, paths: paths, acceptedAnalysis: acceptedAnalysis)
    }

    func persistImportedGeometryArtifact(
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        resolvedPlan: ResolvedRunPlan,
        receipt: DatasetPoseSeedReceipt,
        selectedFrames: [URL],
        selectedFrameManifest: [SelectedFrameMapping],
        inputSnapshots: [RuntimeInputSnapshotLease.Snapshot],
        peakMemoryBytes: Int64,
        colmapRuntimeClosure: ColmapRuntimeClosureEvidence,
        acceptedAnalysis: GeometryConditioningAnalysis,
        currentMappingDurationSeconds: () -> TimeInterval?
    ) throws {
        guard receipt.route == .adoptDirect else { throw PipelineError.invalidInput }
        let modelDirectory = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
        try validateCanonicalGeometryCandidate(acceptedAnalysis: acceptedAnalysis, at: modelDirectory, peakMemoryBytes: peakMemoryBytes)

        let toolchainVersion = config.toolchain.toolchainIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toolchainVersion.isEmpty else {
            throw PipelineError.geometryProvenanceUnavailable("toolchain version was empty")
        }
        guard let seedClosure = GeometryArtifactStore.datasetReceiptClosureDigest(
                  receipt.seedFiles, domain: GeometryArtifactStore.importedSeedClosureDomain
              ),
              let sourceClosure = GeometryArtifactStore.datasetReceiptClosureDigest(
                  receipt.sourceFiles, domain: GeometryArtifactStore.importedSourceClosureDomain
              ) else {
            throw PipelineError.geometryProvenanceUnavailable("The imported dataset seed receipt could not be digested")
        }

        let orderedFrames = selectedFrames.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let tail = try measureGeometryTail(
            metadata: metadata,
            paths: paths,
            resolvedPlan: resolvedPlan,
            orderedFrames: orderedFrames,
            selectedFrameManifest: selectedFrameManifest,
            inputSnapshots: inputSnapshots,
            acceptedAnalysis: acceptedAnalysis,
            modelDirectory: modelDirectory,
            currentMappingDurationSeconds: currentMappingDurationSeconds
        )
        let residuals = acceptedAnalysis.residuals
        let importedEvidence = ImportedGeometryEvidence(
            datasetKind: receipt.kind.rawValue,
            route: receipt.route.rawValue,
            seedFiles: receipt.seedFiles,
            sourceFiles: receipt.sourceFiles,
            seedClosureSHA256: seedClosure,
            sourceClosureSHA256: sourceClosure,
            imageCount: orderedFrames.count
        )
        let provenance = GeometryProvenance(
            toolchainVersion: toolchainVersion,
            solver: GeometryComponentProvenance(
                identifier: "imported", version: receipt.kind.rawValue, revision: sourceClosure, payloadSHA256: seedClosure
            ),
            runtime: nil, model: nil
        )
        let workerExecution = GeometryWorkerExecutionArtifact(
            colmapRuntimeClosure: colmapRuntimeClosure,
            resolvedBudget: resolvedPlan.geometryWorkerBudget,
            featureExtractionInvocations: [],
            matchingInvocations: [],
            vocabularyRetrievalInvocations: [],
            mappingAndRefinementInvocations: [],
            videoSourceAnalysis: VideoSourceAnalysisExecutionEvidence(
                videoSourceCount: 0, startedAnalysisTaskCount: 0, peakInFlightAnalysisTaskCount: 0
            )
        )
        let mapping = MappingArtifact(
            modelCount: 1,
            largestModelRegisteredViewCount: residuals.registeredViewCount,
            secondLargestModelRegisteredViewCount: 0,
            unionRegisteredViewCount: residuals.registeredViewCount,
            attemptCount: 1,
            acceptedMappingAttemptOrdinal: 1,
            acceptedRefinementKind: .seededBundleAdjustment,
            acceptedRefinementInvocationCount: 0,
            incrementalCadence: nil,
            canonicalModelPublication: CanonicalModelPublicationArtifact(
                kind: .directText, sourceModelHashes: tail.sourceModelHashes, conversion: nil
            ),
            fallbackReason: nil
        )
        let cameraInit = ColmapCameraInitializationReceipt(
            recipe: resolvedPlan.cameraInitializationRecipe,
            cameraModel: residuals.cameraModel,
            singleCamera: resolvedPlan.cameraGrouping == .sameCameraAndLens,
            pixelWidth: nil, pixelHeight: nil, diagonalFieldOfViewDegrees: nil,
            cameraParameters: nil, priorFocalLength: false
        )
        let artifact = GeometryArtifact(
            schemaVersion: GeometryArtifact.currentSchemaVersion,
            source: .imported,
            importedEvidence: importedEvidence,
            solverVersion: "imported \(receipt.kind.rawValue); adoptDirect",
            runtimeVersion: "toolchain \(toolchainVersion)",
            modelVersion: "none",
            inputDigest: tail.inputDigest,
            selectedFramesDigest: tail.selectedFramesDigest,
            orderedImageNames: tail.orderedImageNames,
            orderedImageTimestamps: tail.orderedTimestamps,
            sourceModelPath: "SfM/colmap/sparse/0",
            poseConvention: "world-to-camera",
            quaternionOrder: "wxyz",
            handedness: "right-handed",
            scaleType: "arbitrary-sim3",
            cameraModel: residuals.cameraModel,
            cameraGrouping: resolvedPlan.cameraGrouping,
            cameraGroupingReceipt: nil,
            cameraInitializationReceipt: cameraInit,
            featureDatabaseDigest: nil,
            registeredViewCount: residuals.registeredViewCount,
            totalViewCount: orderedFrames.count,
            observationCount: residuals.observationCount,
            pointCount: residuals.pointCount,
            residualProvenance: residuals.provenance,
            medianPixelResidual: residuals.medianPixelResidual,
            p90PixelResidual: residuals.p90PixelResidual,
            conditioning: tail.conditioning,
            timings: tail.timings,
            peakMemoryBytes: peakMemoryBytes,
            modelHashes: tail.sourceModelHashes,
            provenance: provenance,
            workerExecution: workerExecution,
            pairGraph: .notEvaluated(),
            mapping: mapping,
            learnedPointInitializer: nil,
            canonicalOrientation: tail.orientation.artifact
        )
        try persistGeometryArtifact(artifact, metadata: &metadata, paths: paths, acceptedAnalysis: acceptedAnalysis)
    }

    private func validateCanonicalGeometryCandidate(
        acceptedAnalysis: GeometryConditioningAnalysis,
        at modelDirectory: URL,
        peakMemoryBytes: Int64
    ) throws {
        try requireTextSparseModelFiles(at: modelDirectory)
        let expectedNames = ["cameras.txt", "images.txt", "points3D.txt"]
        do {
            try GeometryModelSnapshot.validate(acceptedAnalysis.modelSnapshot, at: modelDirectory)
        } catch {
            throw PipelineError.geometryResidualsUnavailable("The published geometry model changed after acceptance")
        }
        guard GeometryArtifactStore.modelClosureDigest(acceptedAnalysis.modelSnapshot.modelHashes, expectedNames: expectedNames) != nil else {
            throw PipelineError.geometryResidualsUnavailable("The published geometry did not exactly match the accepted candidate")
        }
        guard peakMemoryBytes > 0 else {
            throw PipelineError.geometryResidualsUnavailable("Peak resident memory could not be measured")
        }
    }

    private func measureGeometryTail(
        metadata: ProjectMetadata,
        paths: ProjectPaths,
        resolvedPlan: ResolvedRunPlan,
        orderedFrames: [URL],
        selectedFrameManifest: [SelectedFrameMapping],
        inputSnapshots: [RuntimeInputSnapshotLease.Snapshot],
        acceptedAnalysis: GeometryConditioningAnalysis,
        modelDirectory: URL,
        currentMappingDurationSeconds: () -> TimeInterval?
    ) throws -> (
        orderedImageNames: [String],
        orderedTimestamps: [Double?],
        inputDigest: String,
        selectedFramesDigest: String,
        sourceModelHashes: [String: String],
        conditioning: GeometryConditioningArtifact,
        orientation: CanonicalOrientationSolution,
        timings: [String: Double]
    ) {
        let orderedImageNames = orderedFrames.map(\.lastPathComponent)
        let mappingByName = Dictionary(selectedFrameManifest.map { ($0.outputFileName, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedTimestamps = orderedImageNames.map { mappingByName[$0]?.timestampSeconds }

        let clock = ContinuousClock()
        let start = clock.now
        let isOrdered: Bool = switch resolvedPlan.pairingPolicy {
        case .unorderedRetrieval, .segmentedMixed: false
        case .orderedContinuous, .orderedOrbit, .orderedWalkthrough, .orderedLargeArea: true
        }
        let orientation = CanonicalOrientationEstimator.estimate(
            cameras: acceptedAnalysis.residuals.cameraSamples,
            orderedImageNames: orderedImageNames,
            orderedInput: isOrdered,
            allowCameraUpFallback: resolvedPlan.pairingPolicy == .orderedContinuous || resolvedPlan.pairingPolicy == .orderedWalkthrough,
            deterministicSeed: resolvedPlan.runSeed
        )
        let orientationDuration = Self.durationInSeconds(clock.now - start)
        try Task.checkCancellation()
        try GeometryModelSnapshot.validate(acceptedAnalysis.modelSnapshot, at: modelDirectory)
        let sourceModelHashes = acceptedAnalysis.modelSnapshot.modelHashes
        guard let closureSHA256 = GeometryArtifactStore.modelClosureDigest(
            sourceModelHashes,
            expectedNames: ["cameras.txt", "images.txt", "points3D.txt"]
        ) else {
            throw PipelineError.geometryResidualsUnavailable("The accepted geometry model closure could not be measured")
        }
        var timings = Dictionary(uniqueKeysWithValues: (metadata.stageTimings ?? []).map { ($0.stage.rawValue, $0.durationSeconds) })
        if let mappingDuration = currentMappingDurationSeconds() {
            timings[PipelineStage.sfmMapping.rawValue] = mappingDuration
        }
        timings["orientation_estimation_seconds"] = orientationDuration

        return (
            orderedImageNames,
            orderedTimestamps,
            try GeometryArtifactStore.inputDigest(snapshots: inputSnapshots),
            try GeometryArtifactStore.selectedFramesDigest(orderedImageNames: orderedImageNames, projectPaths: paths),
            sourceModelHashes,
            GeometryConditioningArtifact(sourceModelClosureSHA256: closureSHA256, measurement: acceptedAnalysis.measurement),
            orientation,
            timings
        )
    }

    private func persistGeometryArtifact(
        _ artifact: GeometryArtifact,
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        acceptedAnalysis: GeometryConditioningAnalysis
    ) throws {
        try Task.checkCancellation()
        var persistedMetadata = metadata
        persistedMetadata.geometryRecovery = nil
        try GeometryArtifactStore.persist(
            artifact,
            metadata: &persistedMetadata,
            paths: paths,
            measuredResiduals: acceptedAnalysis.residuals,
            verifiedSourceSnapshot: acceptedAnalysis.modelSnapshot,
            measuredAnalysis: acceptedAnalysis
        )
        metadata = persistedMetadata
    }

    private func geometryProvenance(
        acceptedDa3ModelSubdirectory: String?,
        colmapRuntimeClosure: ColmapRuntimeClosureEvidence
    ) throws -> GeometryProvenance {
        let toolchain = config.toolchain
        let toolchainVersion = toolchain.toolchainIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toolchainVersion.isEmpty else {
            throw PipelineError.geometryProvenanceUnavailable("toolchain version was empty")
        }
        let colmapReceipt: ColmapBuildReceipt = try decodeProvenanceReceipt(
            at: toolchain.dataRoot.appendingPathComponent("provenance/colmap.json"), label: "COLMAP"
        )
        guard colmapRuntimeClosure.isValid, let colmapSHA256 = colmapRuntimeClosure.sha256(for: "bin/colmap") else {
            throw PipelineError.geometryProvenanceUnavailable("COLMAP runtime closure was invalid")
        }
        let checkExecutableHash = toolchain.integrityPolicy == .unsignedDevelopmentTree
        guard colmapReceipt.toolchainName == "colmap",
              !colmapReceipt.sourceVersion.isEmpty,
              !colmapReceipt.sourceCommit.isEmpty,
              !checkExecutableHash || colmapReceipt.executableSHA256 == colmapSHA256 else {
            throw PipelineError.geometryProvenanceUnavailable("COLMAP receipt did not match the installed executable")
        }
        let solver = GeometryComponentProvenance(
            identifier: "colmap",
            version: colmapReceipt.sourceVersion,
            revision: colmapReceipt.sourceCommit,
            payloadSHA256: colmapRuntimeClosure.closureSHA256
        )
        guard let acceptedDa3ModelSubdirectory else {
            return GeometryProvenance(toolchainVersion: toolchainVersion, solver: solver, runtime: nil, model: nil)
        }

        let modelBundle: URL = switch acceptedDa3ModelSubdirectory {
        case "DA3-BASE": toolchain.da3.modelBundle
        case "DA3-SMALL": toolchain.da3.smallModelBundle
        default: throw PipelineError.geometryProvenanceUnavailable("DA3 selected an unrecognized model \(acceptedDa3ModelSubdirectory)")
        }
        let da3ReceiptURL = toolchain.da3.root.appendingPathComponent("build_info.json")
        let da3Receipt: Da3BuildReceipt = try decodeProvenanceReceipt(at: da3ReceiptURL, label: "DA3")
        guard da3Receipt.toolchainName == "da3_mps", !da3Receipt.sourceRef.isEmpty, !da3Receipt.sourceCommit.isEmpty else {
            throw PipelineError.geometryProvenanceUnavailable("DA3 build receipt was incomplete")
        }
        let modelInfo: Da3ModelReceipt = try decodeProvenanceReceipt(
            at: modelBundle.appendingPathComponent("easysplat_model_info.json"),
            label: acceptedDa3ModelSubdirectory
        )
        let expectedCommit = acceptedDa3ModelSubdirectory == "DA3-BASE"
            ? da3Receipt.baseCheckpointCommit
            : da3Receipt.smallCheckpointCommit
        guard !modelInfo.repositoryID.isEmpty, !modelInfo.requestedRevision.isEmpty,
              !modelInfo.resolvedSHA.isEmpty, expectedCommit == modelInfo.resolvedSHA else {
            throw PipelineError.geometryProvenanceUnavailable("\(acceptedDa3ModelSubdirectory) receipt did not match the DA3 build")
        }

        return GeometryProvenance(
            toolchainVersion: toolchainVersion,
            solver: solver,
            runtime: GeometryComponentProvenance(
                identifier: "da3_mps",
                version: da3Receipt.sourceRef,
                revision: da3Receipt.sourceCommit,
                payloadSHA256: try GeometryArtifactStore.sha256(of: da3ReceiptURL)
            ),
            model: GeometryComponentProvenance(
                identifier: acceptedDa3ModelSubdirectory,
                version: modelInfo.requestedRevision,
                revision: modelInfo.resolvedSHA,
                payloadSHA256: try GeometryArtifactStore.sha256(of: modelBundle.appendingPathComponent("model.safetensors"))
            )
        )
    }

    private func decodeProvenanceReceipt<T: Decodable>(at url: URL, label: String) throws -> T {
        do {
            let data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: 1_048_576)
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw PipelineError.geometryProvenanceUnavailable("\(label) receipt could not be read: \(error.localizedDescription)")
        }
    }
}

private struct ColmapBuildReceipt: Decodable {
    let toolchainName, sourceVersion, sourceCommit, executableSHA256: String
    enum CodingKeys: String, CodingKey {
        case toolchainName = "toolchain_name", sourceVersion = "source_version"
        case sourceCommit = "source_commit", executableSHA256 = "executable_sha256"
    }
}

private struct Da3BuildReceipt: Decodable {
    let toolchainName, sourceRef, sourceCommit, baseCheckpointCommit, smallCheckpointCommit: String
    enum CodingKeys: String, CodingKey {
        case toolchainName = "toolchain_name", sourceRef = "source_ref", sourceCommit = "source_commit"
        case baseCheckpointCommit = "base_checkpoint_commit", smallCheckpointCommit = "small_checkpoint_commit"
    }
}

private struct Da3ModelReceipt: Decodable {
    let repositoryID, requestedRevision, resolvedSHA: String
    enum CodingKeys: String, CodingKey {
        case repositoryID = "repo_id", requestedRevision = "requested_revision", resolvedSHA = "resolved_sha"
    }
}
