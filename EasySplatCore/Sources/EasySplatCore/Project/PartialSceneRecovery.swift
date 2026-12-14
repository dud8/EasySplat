import CryptoKit
import Darwin
import Foundation

public struct PartialSceneRecoveryChoice: Codable, Sendable, Equatable {
    public let projectID: UUID
    public let orderedImageNames: [String]
    public let registeredImageNames: [String]
    public let selectedFramesDigest: String
    public let selectedManifestDigest: String
    public let sourceReceiptsDigest: String
    public let inputDigest: String
    public let runPlanDigest: String
    public let workerExecutionDigest: String
    public let pairGraphEvidenceDigest: String
    public let mappingAttemptOrdinal: Int
    public let pairAttemptOrdinal: Int
    public let pairListDigest: String
    public let matchingDatabaseDigest: String
    public let featureDatabaseDigest: String
    public let modelHashes: [String: [String: String]]
    public let canonicalPublication: CanonicalModelPublicationArtifact
    public let credibleUnionRegisteredViewCount: Int
    public let omittedRecoverableViewCount: Int

    public var registeredViewCount: Int { registeredImageNames.count }
    public var totalSelectedViewCount: Int { orderedImageNames.count }
    public var excludedImageNames: [String] {
        let registered = Set(registeredImageNames)
        return orderedImageNames.filter { !registered.contains($0) }
    }

    func validateStructure() throws {
        let names = Set(orderedImageNames)
        let registered = Set(registeredImageNames)
        guard orderedImageNames.count >= RunPlanResolver.minimumReconstructionImageCount,
              names.count == orderedImageNames.count,
              orderedImageNames.allSatisfy(Self.safeName),
              registered.count == registeredImageNames.count,
              registered.isSubset(of: names),
              registeredViewCount < totalSelectedViewCount,
              Double(registeredViewCount) / Double(totalSelectedViewCount)
                >= ReconstructionScorer.minimumRegisteredViewFraction,
              mappingAttemptOrdinal > 0, pairAttemptOrdinal > 0,
              credibleUnionRegisteredViewCount <= totalSelectedViewCount,
              credibleUnionRegisteredViewCount - registeredViewCount == omittedRecoverableViewCount,
              omittedRecoverableViewCount > ColmapMappingPolicy.maximumAcceptedRecoverableViewLoss,
              modelHashes.count > 1, modelHashes["0"] != nil,
              [selectedFramesDigest, selectedManifestDigest, sourceReceiptsDigest, inputDigest,
               runPlanDigest, workerExecutionDigest, pairGraphEvidenceDigest,
               pairListDigest, matchingDatabaseDigest, featureDatabaseDigest]
                .allSatisfy(GeometryArtifactStore.isSHA256),
              canonicalPublication.kind == .convertedFromBinary,
              canonicalPublication.conversion != nil else {
            throw PartialSceneRecoveryError.changedEvidence
        }
        let expectedFiles = Set(["cameras.bin", "images.bin", "points3D.bin",
                                 "cameras.txt", "images.txt", "points3D.txt"])
        for (order, hashes) in modelHashes {
            guard let number = Int(order), number >= 0, String(number) == order,
                  Set(hashes.keys) == expectedFiles,
                  hashes.values.allSatisfy(GeometryArtifactStore.isSHA256) else {
                throw PartialSceneRecoveryError.changedEvidence
            }
        }
    }

    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}

public struct PartialSceneAcceptance: Codable, Sendable, Equatable {
    public let choice: PartialSceneRecoveryChoice
    public let acceptedAt: Date

    public init(choice: PartialSceneRecoveryChoice, acceptedAt: Date = Date()) {
        self.choice = choice
        self.acceptedAt = acceptedAt
    }

    func validateStructure() throws {
        try choice.validateStructure()
        guard acceptedAt.timeIntervalSince1970.isFinite,
              acceptedAt.timeIntervalSince1970 > 0 else {
            throw PartialSceneRecoveryError.changedEvidence
        }
    }
}

struct ValidatedPartialSceneRecovery: Sendable {
    let choice: PartialSceneRecoveryChoice
    let mapping: MappingArtifact
    let workerExecution: GeometryWorkerExecutionArtifact
    let resolvedRunPlan: ResolvedRunPlan
    let conditioning: GeometryConditioningAnalysis
    let pairEvidence: PairGraphEvidence
}

private enum PartialSceneRecoveryError: Error, LocalizedError {
    case unavailable
    case changedEvidence
    case existingTrainingOrOutput

    var errorDescription: String? {
        switch self {
        case .unavailable: "This project has no retained partial scene available."
        case .changedEvidence: "The retained scene no longer matches this recovery choice."
        case .existingTrainingOrOutput: "Saved training or output already belongs to this project."
        }
    }
}

enum PartialSceneRecovery {
    static func validate(
        choice: PartialSceneRecoveryChoice,
        projectURL: URL
    ) throws -> ValidatedPartialSceneRecovery {
        try choice.validateStructure()
        let result = try inspectRetained(projectURL: projectURL)
        guard result.choice == choice else { throw PartialSceneRecoveryError.changedEvidence }
        return result
    }

    static func publishedWorkerExecution(projectURL: URL) throws -> GeometryWorkerExecutionArtifact? {
        let paths = ProjectPaths(root: projectURL)
        try paths.validateRootDirectory()
        guard entryExists(paths.geometryManifestURL) else { return nil }
        guard let url = try? paths.resolveProjectRelativePath("SfM/geometry_manifest.json"),
              let data = try? BoundedFileReader.readRegularFile(
                at: url, maximumBytes: GeometryArtifactStore.maximumManifestBytes
              ),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        guard let mapping = object["mapping"] as? [String: Any],
              let acceptance = mapping["partialSceneAcceptance"], !(acceptance is NSNull) else { return nil }
        let artifact = try GeometryArtifactStore.load(from: url, projectPaths: paths)
        let metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        guard let plan = metadata.resolvedRunPlan else { throw PartialSceneRecoveryError.changedEvidence }
        try GeometryArtifactStore.requireRunPlanBinding(artifact, plan: plan)
        return artifact.workerExecution
    }

    static func validatePublished(_ artifact: GeometryArtifact, paths: ProjectPaths) throws {
        guard let acceptance = artifact.mapping.partialSceneAcceptance else { return }
        try acceptance.validateStructure()
        let c = acceptance.choice
        guard artifact.resolvedSource == .computed,
              artifact.sourceModelPath == "SfM/colmap/sparse/0",
              artifact.mapping.acceptedRefinementKind == .incrementalGlobal,
              artifact.mapping.modelCount == c.modelHashes.count,
              artifact.mapping.largestModelRegisteredViewCount == c.registeredViewCount,
              artifact.mapping.unionRegisteredViewCount >= c.credibleUnionRegisteredViewCount,
              c.inputDigest == artifact.inputDigest,
              c.selectedFramesDigest == artifact.selectedFramesDigest,
              c.orderedImageNames == artifact.orderedImageNames,
              c.registeredViewCount == artifact.registeredViewCount,
              c.totalSelectedViewCount == artifact.totalViewCount,
              c.canonicalPublication == artifact.mapping.canonicalModelPublication,
              c.mappingAttemptOrdinal == artifact.mapping.acceptedMappingAttemptOrdinal,
              c.pairAttemptOrdinal == artifact.pairGraph.measurement?.matcherAttempts.last?.attemptNumber,
              c.pairListDigest == artifact.pairGraph.measurement?.pairListDigest,
              c.matchingDatabaseDigest == artifact.pairGraph.measurement?.matchingDatabaseDigest,
              c.featureDatabaseDigest == artifact.featureDatabaseDigest,
              c.workerExecutionDigest == (try evidenceDigest(artifact.workerExecution)),
              c.modelHashes["0"]?.filter({ $0.key.hasSuffix(".txt") }) == artifact.modelHashes else {
            throw PartialSceneRecoveryError.changedEvidence
        }
        let metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        guard metadata.id == c.projectID,
              c.sourceReceiptsDigest == (try evidenceDigest(SourceReceipts(
                input: metadata.input, videos: metadata.videoInputReceipts,
                photos: metadata.photoInputReceipts, selection: metadata.photoSelectionReceipt
              ))) else { throw PartialSceneRecoveryError.changedEvidence }
        let source = try paths.resolveProjectRelativePath(artifact.sourceModelPath)
        let residuals = try ColmapResidualAnalyzer.analyze(modelDirectory: source)
        guard residuals.registeredImageNames.sorted() == c.registeredImageNames else {
            throw PartialSceneRecoveryError.changedEvidence
        }
        for (order, files) in c.modelHashes {
            for (name, digest) in files {
                let file = try paths.resolveProjectRelativePath("SfM/colmap/sparse/\(order)/\(name)")
                guard try GeometryArtifactStore.sha256(of: file) == digest else {
                    throw PartialSceneRecoveryError.changedEvidence
                }
            }
        }
    }

    static func evidenceDigest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }

    private struct SourceReceipts: Encodable {
        let input: InputSpec
        let videos: [VideoInputReceipt]?
        let photos: [PhotoInputReceipt]?
        let selection: PhotoSelectionReceipt?
    }

    private static func inspectRetained(projectURL: URL) throws -> ValidatedPartialSceneRecovery {
        try Task.checkCancellation()
        let paths = ProjectPaths(root: projectURL)
        try paths.validateRootDirectory()
        let metadata = try ProjectMetadataStore.load(from: paths.metadataURL)
        guard let recovery = metadata.geometryRecovery,
              let plan = metadata.resolvedRunPlan,
              plan.geometryBackend == .colmap,
              metadata.datasetPoseSeed == nil,
              metadata.state.stage == .sfmMapping,
              recovery.partialSceneChoice != nil else {
            throw PartialSceneRecoveryError.unavailable
        }
        try recovery.validate()
        try plan.validate()
        try requireNoTrainingOrOutput(metadata: metadata, paths: paths)
        guard !entryExists(paths.geometryManifestURL) else { throw PartialSceneRecoveryError.unavailable }
        try VideoInputReceiptValidator.validateFiles(metadata: metadata, paths: paths)
        try PhotoInputReceiptValidator.validateFiles(metadata: metadata, paths: paths)
        let names = recovery.orderedImageNames
        let frameDigest = try GeometryArtifactStore.selectedFramesDigest(
            orderedImageNames: names, projectPaths: paths
        )
        try recovery.validateBinding(
            expectedImageNames: names, expectedSelectedFramesDigest: frameDigest,
            expectedGeometryBackend: .colmap,
            expectedPlannedIncrementalCadence: plan.incrementalMappingCadence
        )
        let manifestData = try BoundedFileReader.readRegularFile(
            at: paths.framesSelectedManifestURL, maximumBytes: 32 * 1_024 * 1_024
        )
        let manifest = try JSONDecoder().decode([PipelineRunner.SelectedFrameMapping].self, from: manifestData)
        guard manifest.map(\.outputFileName) == names,
              manifest.allSatisfy({
                  $0.schemaVersion == PipelineRunner.SelectedFrameMapping.currentSchemaVersion
                    && $0.hasValidPhotoRetainedRankLineage
                    && $0.selectedSHA256 != nil && $0.selectedPixelSHA256 != nil
              }) else {
            throw PartialSceneRecoveryError.changedEvidence
        }
        for entry in manifest {
            let url = try paths.resolveProjectRelativePath("Frames/selected/\(entry.outputFileName)")
            guard try GeometryArtifactStore.sha256(of: url) == entry.selectedSHA256 else {
                throw PartialSceneRecoveryError.changedEvidence
            }
        }
        let pair = try PairGraphEvidenceStore.loadVerified(
            from: paths.pairGraphEvidenceURL, expectedImageNames: names,
            databaseURL: paths.colmapDatabaseURL, projectPaths: paths
        )
        guard pair.planBinding == PairGraphPlanBinding(plan),
              pair.admittedViewCount == names.count else { throw PartialSceneRecoveryError.changedEvidence }
        let database = try ColmapDatabaseDigester.digests(at: paths.colmapDatabaseURL)
        try recovery.validatePairGraphBinding(
            acceptedPairAttemptOrdinal: pair.acceptedAttemptNumber,
            pairListDigest: pair.pairListDigest, matchingDatabaseDigest: database.matching
        )
        let workers = try GeometryWorkerExecutionArtifactStore.load(from: paths.workerExecutionURL, projectPaths: paths)
        try workers.validate(expectedBudget: plan.geometryWorkerBudget)
        try PairGraphEvidenceStore.validateWorkerExecution(pair, workerExecution: workers)
        let attempts = workers.mappingAndRefinementInvocations.filter { $0.command == .mapper }
        guard let last = attempts.last, last.succeeded,
              last.mappingAttemptOrdinal == recovery.mappingAttemptCount,
              let execution = last.mapperExecution,
              execution.evaluation?.status == .rejected,
              execution.evaluation?.fallbackTrigger == .fragmentedReconstruction,
              execution.pairGraphAttemptOrdinal == pair.acceptedAttemptNumber,
              execution.pairListDigest == pair.pairListDigest,
              execution.matchingDatabaseDigest == database.matching,
              execution.incrementalCadence == recovery.activeIncrementalCadence,
              !attempts.contains(where: { $0.mapperExecution?.evaluation?.status == .accepted }) else {
            throw PartialSceneRecoveryError.unavailable
        }
        let directories = try FileManager.default.contentsOfDirectory(
            at: paths.colmapSparseURL, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard directories.count > 1, directories.allSatisfy({
            guard let order = Int($0.lastPathComponent) else { return false }
            return order >= 0 && String(order) == $0.lastPathComponent
        }) else { throw PartialSceneRecoveryError.changedEvidence }
        var hashes: [String: [String: String]] = [:]
        for directory in directories {
            let resolved = try paths.resolveProjectRelativePath("SfM/colmap/sparse/\(directory.lastPathComponent)")
            var files: [String: String] = [:]
            for file in ["cameras.bin", "images.bin", "points3D.bin", "cameras.txt", "images.txt", "points3D.txt"] {
                files[file] = try GeometryArtifactStore.sha256(of: resolved.appendingPathComponent(file))
            }
            hashes[directory.lastPathComponent] = files
        }
        let memberships = try ColmapSparseModelMembershipReader(
            databaseURL: paths.colmapDatabaseURL, selectedImageNames: names
        ).read(modelDirectories: directories)
        var candidates: [MappedSparseModelCandidate] = []
        var analyses: [Int: GeometryConditioningAnalysis] = [:]
        for model in memberships.models {
            let url = paths.colmapSparseURL.appendingPathComponent(String(model.modelOrder))
            let analysis = try ColmapResidualAnalyzer.analyzeConditioning(modelDirectory: url, checkCancellation: { try Task.checkCancellation() })
            let r = analysis.residuals
            guard r.registeredViewCount == model.imageIDs.count,
                  Set(r.registeredImageNames) == Set(model.imageIDs.compactMap { memberships.imageNamesByID[$0] }),
                  r.measuredImageNames.count == r.registeredViewCount,
                  r.medianPixelResidual <= GeometryArtifactStore.maximumMedianPixelResidual,
                  r.p90PixelResidual <= GeometryArtifactStore.maximumP90PixelResidual,
                  let parsed = ReconstructionScorer.parseSparseTextModel(at: url, expectedTotalImages: names.count) else {
                throw PartialSceneRecoveryError.changedEvidence
            }
            var score = parsed
            score.meanReprojectionError = try meanPointError(at: url.appendingPathComponent("points3D.txt"))
            candidates.append(MappedSparseModelCandidate(url: url, order: model.modelOrder, score: score))
            analyses[model.modelOrder] = analysis
        }
        guard let main = PipelineRunner.rankedMappedSparseModels(candidates, capturePath: plan.capturePath).first,
              main.order == 0,
              ReconstructionScorer.isAcceptable(main.score, capturePath: plan.capturePath),
              let conditioning = analyses[0],
              let fragmentation = PipelineRunner.mappingFragmentationEvidence(
                selected: main, candidates: candidates, memberships: memberships.models,
                residualValidatedModelOrders: Set(analyses.keys), totalSelectedViewCount: names.count
              ),
              let mainHashes = hashes["0"] else { throw PartialSceneRecoveryError.unavailable }
        let sourceHashes = mainHashes.filter { $0.key.hasSuffix(".bin") }
        let textHashes = mainHashes.filter { $0.key.hasSuffix(".txt") }
        let conversions = workers.mappingAndRefinementInvocations.filter {
            $0.mappingAttemptOrdinal == recovery.mappingAttemptCount && $0.command == .modelConverter
        }
        guard let index = conversions.indices.last(where: { index in
            guard conversions[index].succeeded, let c = conversions[index].modelConversion else { return false }
            return c.candidateProjectRelativePath == "SfM/colmap/sparse/0"
                && c.sourceModelDigest == GeometryArtifactStore.modelClosureDigest(sourceHashes, expectedNames: Array(sourceHashes.keys))
                && c.convertedModelDigest == GeometryArtifactStore.modelClosureDigest(textHashes, expectedNames: Array(textHashes.keys))
                && c.candidateIdentitySHA256 == GeometryArtifactStore.modelCandidateIdentity(
                    mappingAttemptOrdinal: recovery.mappingAttemptCount,
                    candidateProjectRelativePath: c.candidateProjectRelativePath, sourceModelDigest: c.sourceModelDigest
                )
                && c.executableComponentPath == "bin/colmap"
                && c.executableSHA256 == workers.colmapRuntimeClosure.sha256(for: "bin/colmap")
        }), let conversion = conversions[index].modelConversion else { throw PartialSceneRecoveryError.changedEvidence }
        let publication = CanonicalModelPublicationArtifact(
            kind: .convertedFromBinary, sourceModelHashes: sourceHashes,
            conversion: CanonicalModelConversionArtifact(invocationOrdinal: index + 1, workerEvidence: conversion)
        )
        let choice = PartialSceneRecoveryChoice(
            projectID: metadata.id, orderedImageNames: names,
            registeredImageNames: conditioning.residuals.registeredImageNames.sorted(),
            selectedFramesDigest: frameDigest,
            selectedManifestDigest: SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined(),
            sourceReceiptsDigest: try evidenceDigest(SourceReceipts(input: metadata.input, videos: metadata.videoInputReceipts, photos: metadata.photoInputReceipts, selection: metadata.photoSelectionReceipt)),
            inputDigest: try GeometryArtifactStore.inputDigest(projectPaths: paths),
            runPlanDigest: try evidenceDigest(plan), workerExecutionDigest: try evidenceDigest(workers),
            pairGraphEvidenceDigest: try evidenceDigest(pair), mappingAttemptOrdinal: recovery.mappingAttemptCount,
            pairAttemptOrdinal: pair.acceptedAttemptNumber, pairListDigest: pair.pairListDigest,
            matchingDatabaseDigest: database.matching, featureDatabaseDigest: database.feature,
            modelHashes: hashes, canonicalPublication: publication,
            credibleUnionRegisteredViewCount: fragmentation.credibleUnionRegisteredViewCount,
            omittedRecoverableViewCount: fragmentation.omittedRecoverableViewCount
        )
        try choice.validateStructure()
        for (order, analysis) in analyses {
            try GeometryModelSnapshot.validate(analysis.modelSnapshot, at: paths.colmapSparseURL.appendingPathComponent(String(order)))
        }
        for (order, files) in hashes {
            for (name, digest) in files {
                guard try GeometryArtifactStore.sha256(of: paths.colmapSparseURL.appendingPathComponent(order).appendingPathComponent(name)) == digest else {
                    throw PartialSceneRecoveryError.changedEvidence
                }
            }
        }
        let joinedFallback = recovery.mappingFallbackReasons
            .joined(separator: "; ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackReason = joinedFallback.isEmpty
            ? nil
            : Self.utf8TruncatedFallbackReason(
                joinedFallback,
                maxBytes: GeometryArtifactStore.maximumMappingFallbackReasonBytes
            )
        let mapping = MappingArtifact(
            modelCount: memberships.modelCount,
            largestModelRegisteredViewCount: memberships.largestModelRegisteredViewCount,
            secondLargestModelRegisteredViewCount: memberships.secondLargestModelRegisteredViewCount,
            unionRegisteredViewCount: memberships.unionRegisteredViewCount,
            attemptCount: recovery.mappingAttemptCount, acceptedMappingAttemptOrdinal: recovery.mappingAttemptCount,
            acceptedRefinementKind: .incrementalGlobal,
            acceptedRefinementInvocationCount: workers.mappingAndRefinementInvocations.filter {
                $0.mappingAttemptOrdinal == recovery.mappingAttemptCount && $0.command == .bundleAdjuster && $0.succeeded
            }.count,
            plannedIncrementalCadence: recovery.plannedIncrementalCadence,
            incrementalCadence: recovery.activeIncrementalCadence,
            cadenceFallbackTrigger: recovery.cadenceFallbackTrigger,
            canonicalModelPublication: publication,
            fallbackReason: fallbackReason,
            partialSceneAcceptance: PartialSceneAcceptance(choice: choice)
        )
        return ValidatedPartialSceneRecovery(
            choice: choice, mapping: mapping, workerExecution: workers,
            resolvedRunPlan: plan, conditioning: conditioning, pairEvidence: pair
        )
    }

    private static func utf8TruncatedFallbackReason(_ value: String, maxBytes: Int) -> String? {
        guard value.utf8.count > maxBytes else { return value.isEmpty ? nil : value }
        var used = 0
        var end = value.startIndex
        for character in value {
            let size = character.utf8.count
            if used + size > maxBytes { break }
            used += size
            end = value.index(after: end)
        }
        let trimmed = value[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func meanPointError(at url: URL) throws -> Double {
        let maximumBytes: Int64 = 256 * 1_024 * 1_024
        let handle = try BoundedFileReader.openRegularFile(at: url)
        defer { try? handle.close() }
        var initial = stat()
        guard fstat(handle.fileDescriptor, &initial) == 0,
              (initial.st_mode & S_IFMT) == S_IFREG,
              initial.st_nlink == 1,
              initial.st_size >= 0,
              initial.st_size <= maximumBytes else {
            throw PartialSceneRecoveryError.changedEvidence
        }
        let fd = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 1_048_576)
        var lineBuffer: [UInt8] = []
        var totalBytes: Int64 = 0
        var sum = 0.0
        var count = 0

        func consumeLine(_ bytes: ArraySlice<UInt8>) throws {
            guard !bytes.isEmpty else { return }
            guard let line = String(bytes: bytes, encoding: .utf8) else {
                throw PartialSceneRecoveryError.changedEvidence
            }
            if line.hasPrefix("#") { return }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 8, let error = Double(fields[7]), error.isFinite, error >= 0 else {
                throw PartialSceneRecoveryError.changedEvidence
            }
            sum += error
            count += 1
        }

        while true {
            try Task.checkCancellation()
            let readCount = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount >= 0 else { throw PartialSceneRecoveryError.changedEvidence }
            if readCount == 0 { break }
            totalBytes += Int64(readCount)
            guard totalBytes <= initial.st_size else { throw PartialSceneRecoveryError.changedEvidence }

            var sliceStart = 0
            for index in 0..<readCount where buffer[index] == 0x0A {
                if lineBuffer.isEmpty {
                    try consumeLine(buffer[sliceStart..<index])
                } else {
                    lineBuffer.append(contentsOf: buffer[sliceStart..<index])
                    try consumeLine(lineBuffer[...])
                    lineBuffer.removeAll(keepingCapacity: true)
                }
                sliceStart = index + 1
            }
            if sliceStart < readCount {
                lineBuffer.append(contentsOf: buffer[sliceStart..<readCount])
            }
        }
        if !lineBuffer.isEmpty {
            try consumeLine(lineBuffer[...])
        }
        var final = stat()
        guard totalBytes == initial.st_size,
              fstat(fd, &final) == 0,
              (final.st_mode & S_IFMT) == S_IFREG,
              final.st_nlink == 1,
              final.st_size == initial.st_size,
              final.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec,
              count > 0, sum.isFinite else {
            throw PartialSceneRecoveryError.changedEvidence
        }
        return sum / Double(count)
    }

    private static func requireNoTrainingOrOutput(metadata: ProjectMetadata, paths: ProjectPaths) throws {
        if let checkpoint = metadata.checkpoint,
           [.trainSplat, .exportSplat, .done].contains(checkpoint.stage) {
            throw PartialSceneRecoveryError.existingTrainingOrOutput
        }
        if entryExists(paths.trainingURL) {
            var pending = [paths.trainingURL]
            var count = 0
            while let directory = pending.popLast() {
                count += 1
                var status = stat()
                guard count <= 1_024, lstat(directory.path, &status) == 0,
                      status.st_mode & S_IFMT == S_IFDIR else {
                    throw PartialSceneRecoveryError.existingTrainingOrOutput
                }
                pending += try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            }
        }
        if entryExists(paths.outputURL) {
            var status = stat()
            guard lstat(paths.outputURL.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else {
                throw PartialSceneRecoveryError.existingTrainingOrOutput
            }
            for child in try FileManager.default.contentsOfDirectory(at: paths.outputURL, includingPropertiesForKeys: nil) {
                guard child == paths.publishedResultLockURL else { throw PartialSceneRecoveryError.existingTrainingOrOutput }
                var file = stat()
                guard lstat(child.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1 else { throw PartialSceneRecoveryError.existingTrainingOrOutput }
            }
        }
    }

    private static func entryExists(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 || errno != ENOENT
    }
}
