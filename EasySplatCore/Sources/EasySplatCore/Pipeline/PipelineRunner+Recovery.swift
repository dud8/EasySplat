import Darwin
import Foundation
import SQLite3

enum CaptureFailureType: String, Sendable, Equatable {
    case disconnectedInput = "disconnected_input"
    case insufficientOverlap = "insufficient_overlap"
    case multipleScenes = "multiple_scenes"
}

extension PipelineRunner {
    enum ClassicalFeaturePreparationError: Error, LocalizedError, Equatable {
        case databaseStillPresent
        var errorDescription: String? { "The previous COLMAP feature database could not be removed safely." }
    }

    enum PipelineError: Error {
        case invalidInput
        case insufficientInputImages(Int)
        case lowQualityReconstruction(ReconstructionScore, mapper: String?)
        case fragmentedReconstruction(MappingFragmentationEvidence)
        case geometryCoverageTooLow(registered: Int, total: Int)
        case geometryResidualCoverageTooLow(measured: Int, total: Int)
        case geometryRegisteredImagesMismatch
        case geometryResidualsUnavailable(String)
        case geometryResidualsTooHigh(median: Double, p90: Double)
        case geometryConditioningRejected(GeometryConditioningFailure)
        case geometryProvenanceUnavailable(String)
        case geometryCameraModelMismatch(expected: String, actual: [String])
        case videoFrameBudgetTooSmall(required: Int, available: Int)
        case photoSelectionExceedsBudget(selected: Int, maximum: Int)
        case incompatibleSharedCameraDimensions
        case imageTranscodeFailed(String)
        case outputMissing
    }

    enum StageOutputStatus: Equatable, Sendable {
        case valid
        case missing
        case corrupt(reason: String)
    }

    static func captureFailureType(for error: Error) -> CaptureFailureType? {
        if error is CaptureRetrievalConnectionFailure || error is CaptureConnectionFailure { return .disconnectedInput }
        if let pairError = error as? ColmapPairPlanningError {
            switch pairError {
            case .disconnectedPairSchedule, .disconnectedVerifiedGraph: return .disconnectedInput
            case .invalidPairPlan, .pairLimitExceeded, .repeatedAttempt: return nil
            }
        }
        guard let pipelineError = error as? PipelineError else { return nil }
        switch pipelineError {
        case .fragmentedReconstruction: return .multipleScenes
        case .geometryConditioningRejected(let failure):
            switch failure {
            case .insufficientViewSupport, .collapsedCameraTrajectory, .insufficientParallax, .degeneratePointDistribution:
                return .insufficientOverlap
            case .insufficientDistinctTrackViews, .rayPairWorkLimitExceeded: return nil
            }
        case .lowQualityReconstruction, .geometryCoverageTooLow, .geometryResidualCoverageTooLow, .geometryResidualsTooHigh:
            return .insufficientOverlap
        default: return nil
        }
    }

    func resetDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func removeItemIfPresent(_ url: URL) throws {
        let fm = FileManager.default
        let isSymlink = (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
        if fm.fileExists(atPath: url.path) || isSymlink { try fm.removeItem(at: url) }
    }

    func removeIfExists(_ url: URL) { try? removeItemIfPresent(url) }

    func cleanupRawFramesAfterDurableSelection(
        paths: ProjectPaths,
        metadata: ProjectMetadata,
        verifiedSelectedFrameIdentities: [String: SelectedFrameContentIdentity]? = nil
    ) throws {
        let fm = FileManager.default
        let rawManifestExists = fm.fileExists(atPath: paths.framesRawManifestURL.path)
            || ((try? fm.destinationOfSymbolicLink(atPath: paths.framesRawManifestURL.path)) != nil)
        guard metadata.input.hasVideos, rawManifestExists,
              try validateStageOutput(
                  .selectFrames, paths: paths, metadata: metadata,
                  verifiedSelectedFrameIdentities: verifiedSelectedFrameIdentities
              ) == .valid else { return }
        try Task.checkCancellation()
        try removeItemIfPresent(paths.framesRawURL)
        try fm.removeItem(at: paths.framesRawManifestURL)
    }

    func prepareForClassicalFeatureExtraction(paths: ProjectPaths) throws {
        let dbURL = try paths.resolveProjectRelativePath("SfM/colmap/database.db")
        for url in [
            dbURL,
            URL(fileURLWithPath: dbURL.path + "-wal"),
            URL(fileURLWithPath: dbURL.path + "-shm"),
            URL(fileURLWithPath: dbURL.path + "-journal"),
            paths.colmapFeatureEvidenceURL,
            paths.pairGraphEvidenceURL,
            paths.pairGraphRecoveryURL,
            paths.colmapSeedURL,
            paths.colmapSparseURL,
            paths.geometryManifestURL,
            paths.viewEvidenceURL,
            paths.trainingURL,
        ] {
            try removeItemIfPresent(url)
        }
        let isSymlink = (try? FileManager.default.destinationOfSymbolicLink(atPath: dbURL.path)) != nil
        guard !FileManager.default.fileExists(atPath: dbURL.path), !isSymlink else {
            throw ClassicalFeaturePreparationError.databaseStillPresent
        }
        try resetDirectory(paths.colmapSeedURL)
        try resetDirectory(paths.colmapSparseURL)
    }

    func hasBoundTerminalPairRecovery(paths: ProjectPaths, resolvedRunPlan: ResolvedRunPlan) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.pairGraphRecoveryURL.path),
              fm.fileExists(atPath: paths.framesSelectedManifestURL.path),
              fm.fileExists(atPath: paths.framesSelectedURL.path) else { return false }
        do {
            let manifest = try loadSelectedFrameManifest(from: paths.framesSelectedManifestURL)
            let imageNames = try loadImages(in: paths.framesSelectedURL).map(\.lastPathComponent)
            guard imageNames == manifest.map(\.outputFileName) else { return false }
            let groups = try Self.colmapPairGroups(imageNames: imageNames, manifest: manifest)
            let recovered = try PairGraphRecoveryStore.loadBound(
                from: paths.pairGraphRecoveryURL, expectedImageNames: imageNames,
                expectedGroups: groups, projectPaths: paths
            ).restoredRecovery()
            return recovered.mode == .terminalExact && recovered.planBinding == PairGraphPlanBinding(resolvedRunPlan)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    func cleanForRetry(
        failedStage: PipelineStage,
        paths: ProjectPaths,
        preservingPairGraphRecovery: Bool = false
    ) throws {
        try Task.checkCancellation()
        switch failedStage {
        case .trainSplat, .exportSplat, .done: return
        case .importInput:
            try removeArtifactsDownstream(of: .sfmMatching, paths: paths)
        case .extractFrames, .selectFrames, .sfmFeatures:
            try removeArtifactsDownstream(of: failedStage == .extractFrames ? .importInput : (failedStage == .selectFrames ? .extractFrames : .selectFrames), paths: paths)
        case .sfmMatching:
            let dbIsSymlink = (try? FileManager.default.destinationOfSymbolicLink(atPath: paths.colmapDatabaseURL.path)) != nil
            if dbIsSymlink {
                try removeItemIfPresent(paths.colmapDatabaseURL)
            } else if FileManager.default.fileExists(atPath: paths.colmapDatabaseURL.path), !preservingPairGraphRecovery {
                try ColmapDatabaseMatchStore.clearMatchingResults(at: paths.colmapDatabaseURL)
            }
            try removeItemIfPresent(paths.pairGraphEvidenceURL)
            if !preservingPairGraphRecovery { try removeItemIfPresent(paths.pairGraphRecoveryURL) }
            try removeArtifactsDownstream(of: .sfmMatching, paths: paths)
        case .sfmMapping:
            try removeItemIfPresent(paths.pairGraphRecoveryURL)
            try removeArtifactsDownstream(of: .sfmMatching, paths: paths)
        }
    }

    func removeArtifactsDownstream(of completedBoundary: PipelineStage?, paths: ProjectPaths) throws {
        let stages = PipelineStage.allCases
        let boundaryIdx = completedBoundary.flatMap(stages.firstIndex(of:)) ?? -1
        func before(_ stage: PipelineStage) -> Bool { boundaryIdx < (stages.firstIndex(of: stage) ?? 0) }

        if before(.extractFrames) {
            try removeItemIfPresent(paths.framesRawURL)
            try removeItemIfPresent(paths.framesRawManifestURL)
        }
        if before(.selectFrames) {
            try removeItemIfPresent(paths.framesSelectedURL)
            try removeItemIfPresent(paths.framesSelectedManifestURL)
        }
        if before(.sfmFeatures) {
            try removeItemIfPresent(paths.colmapDatabaseURL)
            try removeItemIfPresent(paths.colmapFeatureEvidenceURL)
            try removeItemIfPresent(paths.colmapSeedURL)
            try removeItemIfPresent(paths.da3CoverageManifestURL)
        } else if before(.sfmMatching), FileManager.default.fileExists(atPath: paths.colmapDatabaseURL.path) {
            try ColmapDatabaseMatchStore.clearMatchingResults(at: paths.colmapDatabaseURL)
        }
        if before(.sfmMatching) {
            try removeItemIfPresent(paths.pairGraphEvidenceURL)
            try removeItemIfPresent(paths.pairGraphRecoveryURL)
        }
        if before(.sfmMapping) {
            try removeItemIfPresent(paths.colmapRefinementSeedModelURL.deletingLastPathComponent())
            try removeItemIfPresent(paths.colmapSparseURL)
            try removeItemIfPresent(paths.geometryManifestURL)
            try removeItemIfPresent(paths.viewEvidenceURL)
        }
        if before(.trainSplat) {
            try removeItemIfPresent(paths.trainingURL)
        }
    }

    @discardableResult
    func invalidateAcceptedArtifactsForGeometryRerun(
        startingAt stage: PipelineStage,
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        runLease: ProjectRunLease? = nil
    ) throws -> ProjectMetadata {
        try removeArtifactsDownstream(of: .sfmMatching, paths: paths)
        metadata.checkpoint = nil
        let rerunIdx = PipelineStage.allCases.firstIndex(of: stage) ?? 0
        metadata.stageTimings = metadata.stageTimings?.filter {
            (PipelineStage.allCases.firstIndex(of: $0.stage) ?? 0) < rerunIdx
        }
        return try persistRequiredMetadata(metadata, paths: paths, runLease: runLease, operation: .runStart, stage: stage)
    }

    @discardableResult
    func persistResolvedPlanChange(
        _ resolvedPlan: ResolvedRunPlan,
        completedBoundary: PipelineStage?,
        metadata: inout ProjectMetadata,
        paths: ProjectPaths,
        runLease: ProjectRunLease? = nil
    ) throws -> ProjectMetadata {
        let stages = PipelineStage.allCases
        let boundaryIdx = completedBoundary.flatMap(stages.firstIndex(of:)) ?? -1
        metadata.stageTimings = metadata.stageTimings?.filter {
            (stages.firstIndex(of: $0.stage) ?? stages.count) <= boundaryIdx
        }
        metadata.resolvedRunPlan = resolvedPlan
        metadata.geometryRecovery = nil
        metadata.state = PipelineState(stage: completedBoundary ?? .importInput, lastError: nil)
        metadata.checkpoint = nil
        metadata.lastFailureAt = nil
        return try persistRequiredMetadata(
            metadata, paths: paths, runLease: runLease, operation: .runStart, stage: completedBoundary ?? .importInput
        )
    }

    func failureMessages(for error: Error, stage: PipelineStage) -> (userMessage: String, debugMessage: String) {
        if let mismatch = error as? MsplatRunPolicyMismatchError {
            return (mismatch.localizedDescription, "The saved or requested split policy is unavailable in this trainer build.")
        }
        if let trainerChanged = error as? MsplatTrainerChangedError {
            return (trainerChanged.localizedDescription, "Saved checkpoint was created with a different trainer build and was preserved.")
        }
        if let input = error as? RuntimeInputSnapshotError {
            let message: String
            switch input {
            case .insufficientCapacity:
                message = "Free up space on the project drive and try again."
            case .copyFailed, .capacityUnavailable:
                message = "Couldn’t copy the project files. Check space and folder permissions."
            case .leaseUnavailable:
                message = "Couldn’t verify the project files."
            default:
                message = "The saved input doesn’t match the project. Choose the original files again."
            }
            return (message, String(reflecting: input))
        }
        if let analysis = error as? VideoFrameAnalysisArtifactStoreError {
            return ("Couldn’t verify the video analysis. Choose the original video again.", analysis.localizedDescription)
        }
        if error is FrameExtractor.ExtractionError {
            return ("Couldn’t extract the selected frames. Try a shorter clip or a new copy of the video.", String(reflecting: error))
        }
        if (error as? POSIXError)?.code == .ENOSPC || (error as? CocoaError)?.code == .fileWriteOutOfSpace {
            return ("Free up space on the project drive and try again.", String(reflecting: error))
        }
        if let pipelineError = error as? PipelineError {
            switch pipelineError {
            case .invalidInput:
                return ("No usable photos or video frames were found.", String(reflecting: pipelineError))
            case let .insufficientInputImages(actual):
                return ("At least \(RunPlanResolver.minimumReconstructionImageCount) usable photos or video frames are required.",
                        "Insufficient input images after selection: \(actual).")
            case let .lowQualityReconstruction(score, _):
                let summary = ReconstructionScorer.summary(score)
                let onlyCoverageFailed = score.registeredImages > 0 && ReconstructionScorer.isAcceptable(
                    ReconstructionScore(
                        registeredImages: score.registeredImages, totalImages: score.registeredImages,
                        meanReprojectionError: score.meanReprojectionError, pointCount: score.pointCount,
                        observationCount: score.observationCount, meanTrackLength: score.meanTrackLength
                    ),
                    capturePath: .automatic
                )
                if onlyCoverageFailed {
                    return ("Only \(score.registeredImages) of \(score.totalImages) photos could be placed. Add photos that overlap the missing areas.",
                            "Low-quality reconstruction. \(summary).")
                }
                return ("The camera solve was unstable. Try a slower capture with more light.", "Low-quality reconstruction. \(summary).")
            case let .fragmentedReconstruction(ev):
                return ("The photos didn’t connect into one scene. Keep the scene still and overlap the views more.",
                        "Fragmented reconstruction: selected model \(ev.selectedModelOrder) registered \(ev.selectedRegisteredViewCount) of \(ev.totalSelectedViewCount) views; credible union registered \(ev.credibleUnionRegisteredViewCount), leaving \(ev.omittedRecoverableViewCount) recoverable views outside the selected model.")
            case let .geometryCoverageTooLow(registered, total):
                return ("The photos didn’t connect into one scene. Keep the scene still and overlap the views more.",
                        "The reconstruction registered only \(registered) of \(total) selected views.")
            case let .geometryResidualCoverageTooLow(measured, total):
                return ("Not enough of the capture could be verified. Try again with more overlap.",
                        "Only \(measured) of \(total) selected views had enough tracked points.")
            case .geometryRegisteredImagesMismatch:
                return ("The camera solve did not match this capture. Try again.",
                        "The registered image names or count did not match the selected views and camera model.")
            case let .geometryResidualsUnavailable(reason):
                return ("The camera solve could not be verified. Try a slower capture with more overlap.",
                        "Real pixel residuals were unavailable: \(reason)")
            case let .geometryResidualsTooHigh(median, p90):
                return ("The camera solve was not stable enough. Try a slower capture with more overlap.",
                        String(format: "Measured pixel residuals exceeded the gate: median %.3f px, p90 %.3f px.", median, p90))
            case let .geometryConditioningRejected(failure):
                let debug = "Geometry conditioning rejected the solve: \(failure.localizedDescription)"
                switch failure {
                case .insufficientViewSupport:
                    return ("Not enough views contained reliable shared detail. Try again with more overlap.", debug)
                case .collapsedCameraTrajectory:
                    return ("The capture did not move through enough space. Move around or through the scene as you record.", debug)
                case .insufficientParallax:
                    return ("The views were too similar to recover stable depth. Move around or through the scene as you record.", debug)
                case .degeneratePointDistribution:
                    return ("The capture did not contain enough three-dimensional detail. Try more viewpoints with shared detail.", debug)
                case .insufficientDistinctTrackViews:
                    return ("The camera solve contained inconsistent track data.", debug)
                case .rayPairWorkLimitExceeded:
                    return ("This reconstruction exceeded the safe geometry-verification limit.", debug)
                }
            case let .geometryProvenanceUnavailable(reason):
                return ("The installed reconstruction tools could not be verified. Reinstall the required tools.",
                        "Geometry provenance was unavailable: \(reason)")
            case let .geometryCameraModelMismatch(expected, actual):
                return ("The reconstruction returned an incompatible camera model.",
                        "Expected DA3 camera model \(expected), received \(actual.joined(separator: ", ")).")
            case let .videoFrameBudgetTooSmall(required, available):
                return ("This capture has too many separate clips for the selected detail.",
                        "Preserving clip endpoints requires \(required) frames; the resolved budget is \(available).")
            case let .photoSelectionExceedsBudget(selected, maximum):
                return ("This run can use up to \(maximum) of the \(selected) photos. Choose Best Subset.",
                        "Use all valid photos requested \(selected) photos; the resolved safe limit is \(maximum).")
            case .incompatibleSharedCameraDimensions:
                return ("These images do not share one pixel size. Choose Automatic or Mixed cameras or lenses.",
                        "Same camera and lens was requested, but the selected images have different pixel dimensions.")
            case let .imageTranscodeFailed(message):
                return ("Failed to convert photos for processing. Try exporting as JPEG/PNG.", message)
            case .outputMissing:
                return ("Processing failed. Expected outputs were missing.", String(reflecting: pipelineError))
            }
        }
        if case ColmapPairPlanningError.disconnectedPairSchedule = error {
            return ("The photos didn’t connect into one scene. Keep the scene still and overlap the views more.",
                    "The planned pair schedule remained disconnected before matching.")
        }
        if case ColmapPairPlanningError.disconnectedVerifiedGraph = error {
            return ("The photos didn’t connect into one scene. Keep the scene still and overlap the views more.",
                    "The spatially verified pair graph remained disconnected after matching.")
        }
        if let failure = error as? CaptureRetrievalConnectionFailure {
            let attempts = failure.attempts.map { attempt in
                let noNeighborCount = attempt.retrieval.queryOutcomes.count { $0.status == .noRankedNeighbors }
                return "retrieval attempt \(attempt.retrievalAttemptOrdinal): recovery \(attempt.recoveryLevel.rawValue); \(attempt.retrieval.candidateCount) candidates; \(attempt.retrieval.returnedNeighborCount) requested neighbors; \(attempt.retrieval.queryOutcomes.count) queries; \(noNeighborCount) without ranked neighbors; " + String(format: "%.2fs", attempt.durationSeconds)
            }.joined(separator: " | ")
            return ("The capture split into separate parts. Add views between the gaps.",
                    "Capture connection failed before matching after all retrieval recovery attempts: policy \(failure.pairingPolicy.rawValue); \(failure.selectedViewCount) selected views; \(attempts).")
        }
        if let failure = error as? CaptureConnectionFailure {
            let a = failure.attempt
            let largestGroup = failure.componentViewCounts.first ?? 0
            return ("Only \(largestGroup) of \(failure.selectedViewCount) photos connected into one scene. Add photos that overlap the missing areas.",
                    "Capture connection failed after all recovery attempts: policy \(failure.pairingPolicy.rawValue); \(failure.selectedViewCount) selected views; attempt \(a.attemptNumber); matcher \(a.matcher.rawValue); recovery \(a.recoveryLevel.rawValue); scheduled \(a.scheduledPairCount); attempted \(a.attemptedPairCount); raw matched \(a.rawMatchedPairCount); verified \(a.spatiallyVerifiedPairCount); \(failure.connectedComponentCount) components; \(failure.isolatedViewCount) isolated; \(failure.descriptorlessViewCount) descriptorless; component sizes \(failure.componentViewCounts); degree p10/median/p90 \(failure.degreeP10)/\(failure.degreeMedian)/\(failure.degreeP90).")
        }
        if let memErr = error as? MsplatRasterMemoryBudgetExceeded {
            return ("Training needs more memory than this run allows.",
                    "Exact raster allocation required \(memErr.requiredBytes) bytes at iteration \(memErr.iteration); resolved budget \(memErr.budgetBytes) bytes.")
        }
        if let resErr = error as? MsplatRasterResourceLimitExceeded {
            return ("This scene exceeded Metal's size limit for one training buffer.",
                    "Exact raster allocation required \(resErr.requiredBytes) bytes at iteration \(resErr.iteration); Metal maximum \(resErr.maximumBufferBytes) bytes.")
        }
        if let allocErr = error as? MsplatMetalAllocationUnavailable {
            let intersections = allocErr.intersectionCount.map { "; \($0) intersections" } ?? ""
            return ("Training could not reserve unified memory. Close other demanding apps, then try again.",
                    "Metal allocation failed at iteration \(allocErr.iteration): requested \(allocErr.requestedBytes) bytes; currently allocated \(allocErr.currentAllocatedBytes) bytes; required \(allocErr.requiredBytes) bytes; budget \(allocErr.budgetBytes) bytes; recommended working set \(allocErr.recommendedWorkingSetBytes) bytes; maximum buffer \(allocErr.maximumBufferBytes) bytes\(intersections).")
        }
        if let admissionErr = error as? TrainingResourceAdmissionError {
            switch admissionErr {
            case .invalidObservation:
                return ("Current memory availability could not be verified. Try again.",
                        "Live trainer admission rejected contradictory or invalid memory evidence.")
            case .staleObservation:
                return ("Memory availability changed before training could start. Try again.",
                        "Live trainer admission evidence was older than the five-second launch boundary or came from a different boot.")
            case let .insufficientAvailableMemory(req, avail):
                return ("Training needs more free unified memory. Close other demanding apps, then try again.",
                        "Live trainer admission required \(req) bytes; available \(avail) bytes.")
            case let .insufficientAvailableMemoryForResume(req, avail):
                return (admissionErr.localizedDescription,
                        "Saved training resume admission required \(req) bytes; available \(avail) bytes. The checkpoint is unchanged.")
            }
        }
        if let subErr = error as? SubprocessFailure { return ("Processing failed.", subErr.debugDescription) }
        if let colmapErr = error as? ColmapRunnerError {
            let debug = debugDescription(for: colmapErr)
            if case let .failed(_, _, _, _, stderr) = colmapErr, stderr.contains("SQLite error: database is locked") {
                return ("The project database is in use. Try again.", debug)
            }
            if case let .failed(_, exitCode, reason, _, _) = colmapErr, reason == .uncaughtSignal && exitCode == 10 {
                return ("Matching the photos stopped. Try fewer photos or Draft quality.", debug)
            }
            return ("Processing failed.", debug)
        }
        return ("Processing failed.", String(reflecting: error))
    }

    static func requireDa3SeedCameraModel(at modelDirectory: URL, expectedCameraModel: String) throws {
        let actual = Set(try ColmapResidualAnalyzer.cameraModels(modelDirectory: modelDirectory).values)
        guard !actual.isEmpty, actual == [expectedCameraModel] else {
            throw PipelineError.geometryCameraModelMismatch(expected: expectedCameraModel, actual: actual.sorted())
        }
    }

    func debugDescription(for error: ColmapRunnerError) -> String {
        switch error {
        case let .failed(command, exitCode, reason, stdoutTail, stderrTail):
            return "Colmap error: \(command)\nExit code: \(exitCode)\nTermination reason: \(reason)\nStdout tail:\n\(stdoutTail)\nStderr tail:\n\(stderrTail)"
        case .executionEvidenceUnavailable(let command):
            return "COLMAP worker execution evidence was unavailable for \(command)."
        }
    }

    func emitColmapRetryDiagnostics(_ error: Error, stage: PipelineStage, emit: (PipelineEvent) -> Void) {
        guard case let ColmapRunnerError.failed(command, exitCode, reason, _, stderrTail) = error else { return }
        let lastStderr = stderrTail.split(separator: "\n", omittingEmptySubsequences: true).last
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        var detail = "Previous \(command) attempt failed: exit \(exitCode), \(reason)"
        if let lastStderr, !lastStderr.isEmpty { detail += ": \(lastStderr)" }
        emit(.stageLog(stage: stage, line: detail, isError: true))
    }

    static let weakTrackLengthThreshold = 3.0
    static let lowKeypointWarningThreshold = 100

    func warnIfWeakAcceptedSolve(score: ReconstructionScore, mapper: String, emit: (PipelineEvent) -> Void) {
        guard let tracks = score.meanTrackLength, tracks < Self.weakTrackLengthThreshold else { return }
        emit(.stageLog(
            stage: .sfmMapping,
            line: "Accepted \(mapper) solve has a short mean track length (\(String(format: "%.1f", tracks)) < \(Self.weakTrackLengthThreshold)); it met the coverage bar but the geometry is thin, so the splat may be sparse or fragmented.",
            isError: true
        ))
    }

    func logKeypointStats(database: URL, stage: PipelineStage = .sfmFeatures, emit: (PipelineEvent) -> Void) {
        guard let stats = ColmapDatabaseProgressPoller(databasePath: database).readKeypointStats() else { return }
        emit(.stageLog(
            stage: stage,
            line: "Extracted \(stats.totalKeypoints) keypoints across \(stats.imageCount) images (avg \(stats.averageKeypoints)/image, min \(stats.minKeypoints)).",
            isError: false
        ))
        if stats.minKeypoints < Self.lowKeypointWarningThreshold {
            emit(.stageLog(
                stage: stage,
                line: "At least one of \(stats.imageCount) frames extracted only \(stats.minKeypoints) keypoints (below \(Self.lowKeypointWarningThreshold)); low-texture or degenerate frames can weaken or fragment the reconstruction.",
                isError: true
            ))
        }
    }

    func validateStageOutput(
        _ stage: PipelineStage,
        paths: ProjectPaths,
        metadata: ProjectMetadata,
        verifiedSelectedFrameIdentities: [String: SelectedFrameContentIdentity]? = nil
    ) throws -> StageOutputStatus {
        let fm = FileManager.default
        switch stage {
        case .importInput:
            if metadata.input.videoFiles.isEmpty && metadata.input.photosFolder == nil { return .missing }
            for dest in try importedVideoURLs(for: metadata.input.videoFiles, paths: paths) {
                guard fm.fileExists(atPath: dest.path) else { return .missing }
                let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
                if size <= 0 { return .corrupt(reason: "input file \(dest.lastPathComponent) has zero size") }
            }
            if let photosFolder = metadata.input.photosFolder {
                guard fm.fileExists(atPath: paths.importedPhotosURL.path) else { return .missing }
                if try loadPhotos(in: paths.importedPhotosURL).isEmpty, !metadata.input.hasVideos {
                    return .corrupt(reason: "photos folder \(URL(fileURLWithPath: photosFolder).lastPathComponent) is empty")
                }
            }
            return .valid

        case .extractFrames:
            guard metadata.input.hasVideos else { return .valid }
            let currentIdx = PipelineStage.allCases.firstIndex(of: metadata.state.stage) ?? 0
            let selectIdx = PipelineStage.allCases.firstIndex(of: .selectFrames) ?? 2
            if currentIdx >= selectIdx,
               try validateStageOutput(.selectFrames, paths: paths, metadata: metadata, verifiedSelectedFrameIdentities: verifiedSelectedFrameIdentities) == .valid {
                return .valid
            }
            do {
                guard let receipts = metadata.videoInputReceipts, receipts.count == metadata.input.videoFiles.count else {
                    return .corrupt(reason: "raw frame manifest has no input receipts")
                }
                let processingReceipts = try Self.videoReceiptsInProcessingOrder(receipts, pairingPolicy: metadata.resolvedRunPlan?.pairingPolicy)
                _ = try ExtractedFrameManifestStore.loadVerified(
                    paths: paths,
                    expectedSourceEvidence: processingReceipts.map(ExtractedFrameSourceEvidence.init(receipt:)),
                    maximumTotalFrames: metadata.resolvedRunPlan?.keyframeBudget ?? 3_000
                )
            } catch ExtractedFrameManifestError.missingManifest {
                return .missing
            } catch {
                return .corrupt(reason: "raw frame manifest or extracted frames are invalid")
            }
            return .valid

        case .selectFrames:
            guard fm.fileExists(atPath: paths.framesSelectedURL.path) else { return .missing }
            let dirValues = try paths.framesSelectedURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard dirValues.isDirectory == true, dirValues.isSymbolicLink != true else {
                return .corrupt(reason: "selected frame directory is unsafe")
            }
            guard fm.fileExists(atPath: paths.framesSelectedManifestURL.path) else {
                return .corrupt(reason: "selected frame manifest is missing")
            }
            let manifest: [SelectedFrameMapping]
            do { manifest = try loadSelectedFrameManifest(from: paths.framesSelectedManifestURL) }
            catch { return .corrupt(reason: "selected frame manifest is invalid JSON") }
            if manifest.count < RunPlanResolver.minimumReconstructionImageCount {
                return .corrupt(reason: "selected frame manifest has fewer than \(RunPlanResolver.minimumReconstructionImageCount) frames")
            }
            let files = try loadImages(in: paths.framesSelectedURL)
            if files.count != manifest.count {
                return .corrupt(reason: "selected frame file count (\(files.count)) does not match manifest (\(manifest.count))")
            }
            let imageNames = files.map(\.lastPathComponent)
            guard Set(imageNames).count == imageNames.count, imageNames == manifest.map(\.outputFileName) else {
                return .corrupt(reason: "selected frame manifest does not match the selected files")
            }
            guard let plan = metadata.resolvedRunPlan else {
                return .corrupt(reason: "selected frame manifest has no resolved run plan")
            }
            let photoProjection: PhotoSelectionProjection?
            do { photoProjection = try PhotoSelectionProjection.loadVerified(metadata: metadata, paths: paths) }
            catch { return .corrupt(reason: "photo selection evidence is missing or invalid") }

            let receiptPairs = (metadata.videoInputReceipts ?? []).map { ($0.projectRelativePath, $0.sha256) }
                + (metadata.photoInputReceipts ?? []).map { ($0.projectRelativePath, $0.sha256) }
            guard Set(receiptPairs.map(\.0)).count == receiptPairs.count else {
                return .corrupt(reason: "selected frame receipts are invalid")
            }
            let receiptDigests = Dictionary(uniqueKeysWithValues: receiptPairs)
            let photoRanks = Dictionary(uniqueKeysWithValues: (metadata.photoInputReceipts ?? []).map { ($0.projectRelativePath, $0.retainedRank) })
            let expectedVideoGroups: [String: String]
            do {
                let videoReceipts = metadata.videoInputReceipts ?? []
                let identities = try VideoClipIdentityResolver.resolve(sourceSHA256s: videoReceipts.map(\.sha256), pairingPolicy: plan.pairingPolicy)
                expectedVideoGroups = Dictionary(uniqueKeysWithValues: identities.map { (videoReceipts[$0.sourceIndex].projectRelativePath, $0.groupID) })
            } catch {
                return .corrupt(reason: "selected video groups cannot be resolved")
            }

            var selectedPhotoLineage: [(path: String, retainedRank: Int)] = []
            var sourceSHAByPath: [String: String] = [:]
            for (index, entry) in manifest.enumerated() {
                try Task.checkCancellation()
                let expectedPrefix = String(format: "frame_%06d.", index)
                guard entry.schemaVersion == SelectedFrameMapping.currentSchemaVersion,
                      entry.outputFileName.hasPrefix(expectedPrefix),
                      let sourcePath = entry.sourceProjectRelativePath, sourcePath.hasPrefix("Originals/"),
                      let sourceSHA = entry.sourceSHA256, GeometryArtifactStore.isSHA256(sourceSHA),
                      receiptDigests[sourcePath] == sourceSHA,
                      let selectedSHA = entry.selectedSHA256, GeometryArtifactStore.isSHA256(selectedSHA),
                      let selectedPixelSHA = entry.selectedPixelSHA256, GeometryArtifactStore.isSHA256(selectedPixelSHA),
                      entry.normalization?.maximumPixelDimension == plan.maximumImageDimension else {
                    return .corrupt(reason: "selected frame manifest has incomplete lineage")
                }
                guard let source = try? paths.resolveProjectRelativePath(sourcePath) else {
                    return .corrupt(reason: "selected frame source path is unsafe")
                }
                let selected = paths.framesSelectedURL.appendingPathComponent(entry.outputFileName)
                guard ExtractedFrameManifestStore.isSafeRegularFrameFile(selected) else {
                    return .corrupt(reason: "selected frame directory contains an unsafe file")
                }
                let liveIdentity = verifiedSelectedFrameIdentities?[entry.outputFileName]
                guard let selectedIdentity = try? Self.selectedFrameContentIdentity(
                    at: selected, maximumPixelDimension: plan.maximumImageDimension,
                    matching: liveIdentity?.maximumPixelDimension == plan.maximumImageDimension ? liveIdentity : nil
                ) else {
                    return .corrupt(reason: "selected frame lineage digest changed")
                }
                let observedSourceSHA: String
                if let cached = sourceSHAByPath[sourcePath] { observedSourceSHA = cached }
                else if let computed = try? GeometryArtifactStore.sha256(of: source) {
                    sourceSHAByPath[sourcePath] = computed
                    observedSourceSHA = computed
                } else {
                    return .corrupt(reason: "selected frame lineage digest changed")
                }
                guard observedSourceSHA == sourceSHA, selectedIdentity.sha256 == selectedSHA,
                      selectedIdentity.pixelSHA256 == selectedPixelSHA else {
                    return .corrupt(reason: "selected frame lineage digest changed")
                }
                if entry.isVideo {
                    guard entry.photoRetainedRank == nil,
                          entry.videoSource?.projectRelativePath == sourcePath,
                          entry.videoSource?.sourceSHA256 == sourceSHA,
                          entry.videoSource?.isValidEvidence == true,
                          entry.videoOrigin?.isValidEvidence == true,
                          entry.timestampSeconds == entry.videoOrigin?.timestampSeconds,
                          expectedVideoGroups[sourcePath] == entry.groupId else {
                        return .corrupt(reason: "selected video sample lineage is invalid")
                    }
                } else {
                    guard let retainedRank = entry.photoRetainedRank, retainedRank >= 0,
                          photoRanks[sourcePath] == retainedRank, entry.groupId == "photos",
                          entry.videoSource == nil, entry.videoOrigin == nil, entry.timestampSeconds == nil else {
                        return .corrupt(reason: "selected photo lineage contains video evidence")
                    }
                    selectedPhotoLineage.append((sourcePath, retainedRank))
                }
            }
            let expectedPhotoLineage: [(path: String, retainedRank: Int)]
            do {
                expectedPhotoLineage = try photoProjection?.project(targetCount: selectedPhotoLineage.count).map {
                    ($0.projectRelativePath, $0.retainedRank)
                } ?? []
            } catch {
                return .corrupt(reason: "selected photo count does not match its projection")
            }
            guard selectedPhotoLineage.elementsEqual(expectedPhotoLineage, by: { $0.path == $1.path && $0.retainedRank == $1.retainedRank }) else {
                return .corrupt(reason: "selected photos do not match their projection")
            }
            do { _ = try Self.colmapPairGroups(imageNames: imageNames, manifest: manifest) }
            catch { return .corrupt(reason: "selected frame manifest has invalid groups or timestamps") }
            return .valid

        case .sfmFeatures:
            if metadata.resolvedRunPlan?.geometryBackend == .da3, sparseModelFilesExist(at: paths.colmapSeedModelURL) {
                return .valid
            }
            let dbStatus = validateColmapDatabaseOutput(paths: paths, requireMatches: false)
            guard dbStatus == .valid else { return dbStatus }
            guard let plan = metadata.resolvedRunPlan else { return .corrupt(reason: "the resolved reconstruction plan is missing") }
            var cpReceipt: ColmapCameraGroupingReceipt?
            var cpInit: ColmapCameraInitializationReceipt?
            var cpDigest: String?
            if metadata.checkpoint?.stage == .sfmFeatures {
                guard case let .sfmFeatures(fc)? = metadata.checkpoint?.details,
                      let r = fc.cameraGroupingReceipt, let i = fc.cameraInitializationReceipt, let d = fc.featureDatabaseDigest else {
                    return .corrupt(reason: "the camera grouping checkpoint is missing")
                }
                cpReceipt = r; cpInit = i; cpDigest = d
            }
            return try validateClassicalFeatureEvidence(
                metadata: metadata, paths: paths, resolvedRunPlan: plan,
                detailProfile: metadata.requestedRunOptions.detailProfile,
                checkpointReceipt: cpReceipt, checkpointInitializationReceipt: cpInit, checkpointFeatureDigest: cpDigest
            )

        case .sfmMatching:
            let dbStatus = validateColmapDatabaseOutput(paths: paths, requireMatches: true)
            guard dbStatus == .valid else { return dbStatus }
            guard let plan = metadata.resolvedRunPlan else { return .corrupt(reason: "the resolved reconstruction plan is missing") }
            let featureStatus = try validateClassicalFeatureEvidence(
                metadata: metadata, paths: paths, resolvedRunPlan: plan,
                detailProfile: metadata.requestedRunOptions.detailProfile,
                checkpointReceipt: nil, checkpointInitializationReceipt: nil, checkpointFeatureDigest: nil
            )
            guard featureStatus == .valid else { return featureStatus }
            return plan.geometryBackend == .da3
                ? try validateDa3MatchingEvidence(paths: paths, resolvedRunPlan: plan)
                : try validateClassicalMatchingEvidence(paths: paths, resolvedRunPlan: plan)

        case .sfmMapping:
            let sparseZero = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
            guard sparseModelFilesExist(at: sparseZero) else { return .missing }
            do {
                let stats = try ColmapResidualAnalyzer.analyze(modelDirectory: sparseZero)
                guard stats.registeredViewCount > 0, stats.pointCount > 0, stats.observationCount > 0 else {
                    return .corrupt(reason: "sparse model has empty geometry")
                }
                _ = try GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input)
            } catch {
                return .corrupt(reason: error.localizedDescription)
            }
            return .valid

        case .trainSplat:
            let artifact: TrainingArtifact
            do { artifact = try TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths) }
            catch where BoundedFileReader.isMissingFileError(error) { return .missing }
            catch { return .corrupt(reason: error.localizedDescription) }
            guard artifact.completionStatus == .completed else { return .missing }
            guard artifact.detailProfile == metadata.effectiveDetailProfile else {
                return .corrupt(reason: "completed training profile does not match the requested detail")
            }
            if let plan = metadata.resolvedRunPlan, !artifact.matchesResolvedTrainingPlan(plan, metadata: metadata) {
                return .corrupt(reason: "completed training manifest does not match the resolved training plan")
            }
            guard let outputPath = artifact.outputPath else { return .corrupt(reason: "completed training manifest has no output path") }
            let outputURL: URL
            do { outputURL = try paths.resolveProjectRelativePath(outputPath) }
            catch { return .corrupt(reason: error.localizedDescription) }
            var outputStatus = stat()
            if Darwin.lstat(outputURL.path, &outputStatus) != 0 {
                let code = errno
                return (code == ENOENT || code == ENOTDIR) ? .missing : .corrupt(reason: "completed training output could not be inspected (POSIX \(code))")
            }
            do {
                try TrainingArtifactStore.validateCompletedOutput(artifact, evidence: try tooling.completedTrainingOutputEvidence(outputURL))
                guard let plan = metadata.resolvedRunPlan else {
                    return .corrupt(reason: "completed training has no current geometry or run plan")
                }
                let geometry = try GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input)
                let derivation = try currentMsplatDatasetDerivation(
                    paths: paths, geometryArtifact: geometry, recorded: artifact.datasetDerivation.preparationKind,
                    maxImageSize: plan.maximumImageDimension
                )
                guard artifact.inputDigest == derivation.datasetInputDigest,
                      artifact.geometryDigest == derivation.datasetGeometryDigest,
                      artifact.datasetDerivation == derivation else {
                    return .corrupt(reason: "completed training manifest does not match current input, geometry, or derivation")
                }
                guard try TrainingArtifactStore.loadManifest(from: paths.trainingManifestURL, projectPaths: paths) == artifact else {
                    return .corrupt(reason: "completed training manifest changed during validation")
                }
            } catch {
                return .corrupt(reason: error.localizedDescription)
            }
            return .valid

        case .exportSplat, .done:
            do {
                let exists = fm.fileExists(atPath: paths.trainingManifestURL.path)
                    || ((try? fm.destinationOfSymbolicLink(atPath: paths.trainingManifestURL.path)) != nil)
                guard exists else { return .missing }
                guard let plan = metadata.resolvedRunPlan else { return .corrupt(reason: "published result has no resolved run plan") }
                _ = try GeometryArtifactStore.load(from: paths.geometryManifestURL, projectPaths: paths, expectedInput: metadata.input)
                guard try PublishedResultPublisher.resolveCompletedTraining(
                    metadata: metadata, resolvedRunPlan: plan, paths: paths, pairOperations: tooling.publishedResultPairOperations
                ) != nil else {
                    return .corrupt(reason: "published PLY and receipt do not match the completed run")
                }
                return .valid
            } catch where BoundedFileReader.isMissingFileError(error) {
                return .missing
            } catch {
                return .corrupt(reason: error.localizedDescription)
            }
        }
    }

    private static func videoReceiptsInProcessingOrder(
        _ receipts: [VideoInputReceipt],
        pairingPolicy: ResolvedPairingPolicy?
    ) throws -> [VideoInputReceipt] {
        guard let pairingPolicy else { return receipts }
        let identities = try VideoClipIdentityResolver.resolve(sourceSHA256s: receipts.map(\.sha256), pairingPolicy: pairingPolicy)
        return identities.map { receipts[$0.sourceIndex] }
    }

    func validateColmapDatabaseOutput(paths: ProjectPaths, requireMatches: Bool) -> StageOutputStatus {
        guard FileManager.default.fileExists(atPath: paths.colmapDatabaseURL.path) else { return .missing }
        let size = (try? FileManager.default.attributesOfItem(atPath: paths.colmapDatabaseURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= 0 { return .corrupt(reason: "database.db is empty") }

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(paths.colmapDatabaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return .corrupt(reason: "database.db is unreadable")
        }
        func count(_ sql: String) -> Int? {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt,
                  sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return Int(sqlite3_column_int64(stmt, 0))
        }
        guard let images = count("SELECT COUNT(*) FROM images;") else { return .corrupt(reason: "database missing images table") }
        guard images > 0 else { return .missing }
        guard let keypoints = count("SELECT COUNT(*) FROM keypoints;") else { return .corrupt(reason: "database missing keypoints table") }
        guard keypoints > 0 else { return .missing }
        if requireMatches {
            guard let matches = count("SELECT COUNT(*) FROM two_view_geometries;") ?? count("SELECT COUNT(*) FROM matches;") else {
                return .corrupt(reason: "database missing matches/two_view_geometries table")
            }
            if matches <= 0 { return .missing }
        }
        return .valid
    }

    private enum SelectedFrameLoadResult {
        case loaded(manifest: [SelectedFrameMapping], selectedFiles: [URL], names: [String])
        case unavailable(StageOutputStatus)
    }

    private func loadVerifiedSelectedFrameNames(paths: ProjectPaths) throws -> SelectedFrameLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.framesSelectedManifestURL.path),
              fm.fileExists(atPath: paths.framesSelectedURL.path) else {
            return .unavailable(.missing)
        }
        let manifest: [SelectedFrameMapping]
        let selectedFiles: [URL]
        do {
            manifest = try loadSelectedFrameManifest(from: paths.framesSelectedManifestURL)
            selectedFiles = try loadImages(in: paths.framesSelectedURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unavailable(.corrupt(reason: "selected frame evidence is unreadable"))
        }
        let manifestNames = manifest.map(\.outputFileName)
        let selectedNames = selectedFiles.map(\.lastPathComponent)
        guard !manifestNames.isEmpty, Set(manifestNames).count == manifestNames.count,
              manifestNames.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }),
              selectedNames.count == manifestNames.count, Set(selectedNames) == Set(manifestNames) else {
            return .unavailable(.corrupt(reason: "selected frame evidence does not match the manifest"))
        }
        return .loaded(manifest: manifest, selectedFiles: selectedFiles, names: selectedNames)
    }

    func validateClassicalMatchingEvidence(paths: ProjectPaths, resolvedRunPlan: ResolvedRunPlan) throws -> StageOutputStatus {
        guard FileManager.default.fileExists(atPath: paths.pairGraphEvidenceURL.path) else { return .missing }
        let selected: (manifest: [SelectedFrameMapping], selectedFiles: [URL], names: [String])
        switch try loadVerifiedSelectedFrameNames(paths: paths) {
        case .loaded(let manifest, let files, let names): selected = (manifest, files, names)
        case .unavailable(let status): return status
        }
        do {
            let evidence = try PairGraphEvidenceStore.loadVerified(
                from: paths.pairGraphEvidenceURL, expectedImageNames: selected.names,
                databaseURL: paths.colmapDatabaseURL, projectPaths: paths
            )
            guard evidence.planBinding == PairGraphPlanBinding(resolvedRunPlan) else {
                return .corrupt(reason: "image-pair evidence uses an obsolete camera initialization")
            }
            try PairGraphEvidenceStore.validateSchedule(
                evidence, resolvedPlan: resolvedRunPlan,
                groups: try Self.colmapPairGroups(imageNames: selected.names, manifest: selected.manifest)
            )
            return .valid
        } catch is CancellationError { throw CancellationError() }
        catch { return .corrupt(reason: error.localizedDescription) }
    }

    func validateDa3MatchingEvidence(paths: ProjectPaths, resolvedRunPlan: ResolvedRunPlan) throws -> StageOutputStatus {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.pairGraphEvidenceURL.path),
              fm.fileExists(atPath: paths.da3CoverageManifestURL.path),
              fm.fileExists(atPath: paths.workerExecutionURL.path) else { return .missing }
        let selected: (manifest: [SelectedFrameMapping], selectedFiles: [URL], names: [String])
        switch try loadVerifiedSelectedFrameNames(paths: paths) {
        case .loaded(let manifest, let files, let names): selected = (manifest, files, names)
        case .unavailable(let status): return status
        }
        do {
            let da3Manifest = try Da3CoverageManifest.load(from: paths.da3CoverageManifestURL)
            let pairPlan = try ColmapPairEstimator.validatedDa3RefinementPairPlan(
                manifest: da3Manifest, imageNames: selected.names, resolvedPlan: resolvedRunPlan
            )
            let planBinding = PairGraphPlanBinding(resolvedRunPlan)
            let evidence = try PairGraphEvidenceStore.loadVerifiedDa3Refinement(
                from: paths.pairGraphEvidenceURL, expectedImageNames: selected.names,
                expectedPlanBinding: planBinding, expectedPairPlan: pairPlan,
                databaseURL: paths.colmapDatabaseURL, projectPaths: paths
            )
            let workerExecution = try GeometryWorkerExecutionArtifactStore.load(
                from: paths.workerExecutionURL, expectedBudget: resolvedRunPlan.geometryWorkerBudget, projectPaths: paths
            )
            try PairGraphEvidenceStore.validateDa3WorkerExecution(
                evidence, expectedPlanBinding: planBinding, expectedPairPlan: pairPlan, workerExecution: workerExecution
            )
            return .valid
        } catch is CancellationError { throw CancellationError() }
        catch { return .corrupt(reason: error.localizedDescription) }
    }

    func validateClassicalFeatureEvidence(
        metadata: ProjectMetadata,
        paths: ProjectPaths,
        resolvedRunPlan: ResolvedRunPlan,
        detailProfile: DetailProfile,
        checkpointReceipt: ColmapCameraGroupingReceipt?,
        checkpointInitializationReceipt: ColmapCameraInitializationReceipt?,
        checkpointFeatureDigest: String?
    ) throws -> StageOutputStatus {
        guard FileManager.default.fileExists(atPath: paths.colmapFeatureEvidenceURL.path) else { return .missing }
        let selected: (manifest: [SelectedFrameMapping], selectedFiles: [URL], names: [String])
        switch try loadVerifiedSelectedFrameNames(paths: paths) {
        case .loaded(let manifest, let files, let names): selected = (manifest, files, names)
        case .unavailable(let status): return status
        }
        do {
            let cameraEvidence = try Self.colmapCameraGroupingEvidence(imageNames: selected.names, manifest: selected.manifest)
            let importedExpectations = try ImportedPoseCameraExpectations.resolve(
                metadata: metadata, paths: paths, plan: resolvedRunPlan, selectedFrameManifest: selected.manifest
            )
            let expectedInit = try importedExpectations?.initializationReceipt ?? ColmapCameraInitializationReceipt.resolve(
                plan: resolvedRunPlan, detailProfile: detailProfile, selectedImages: selected.selectedFiles
            )
            let evidence = try ColmapFeatureEvidenceStore.loadVerified(
                from: paths.colmapFeatureEvidenceURL,
                expectedImageNames: selected.names,
                expectedCameraEvidence: cameraEvidence,
                expectedCameraGroupingMode: importedExpectations != nil ? .preserveExisting : Self.colmapCameraGroupingMode(
                    cameraGrouping: resolvedRunPlan.cameraGrouping, evidence: cameraEvidence
                ),
                expectedCameraInitializationReceipt: expectedInit,
                importedCameraExpectations: importedExpectations,
                databaseURL: paths.colmapDatabaseURL,
                projectPaths: paths
            )
            guard checkpointReceipt.map({ evidence.cameraGroupingReceipt == $0 }) ?? true,
                  checkpointInitializationReceipt.map({ evidence.cameraInitializationReceipt == $0 }) ?? true,
                  checkpointFeatureDigest.map({ evidence.featureDatabaseDigest == $0 }) ?? true else {
                return .corrupt(reason: "the camera grouping checkpoint does not match feature evidence")
            }
            return .valid
        } catch is CancellationError { throw CancellationError() }
        catch { return .corrupt(reason: error.localizedDescription) }
    }
}
