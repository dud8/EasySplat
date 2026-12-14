import Darwin
import Foundation

struct MappedSparseModelCandidate: Sendable {
    let url: URL
    let order: Int
    let score: ReconstructionScore
}

struct MappingFragmentationEvidence: Sendable, Equatable {
    let selectedModelOrder: Int
    let selectedRegisteredViewCount: Int
    let credibleUnionRegisteredViewCount: Int
    let omittedRecoverableViewCount: Int
    let totalSelectedViewCount: Int
}

struct Da3MatchingExecution: Sendable {
    let attempts: [PairGraphAttemptEvidence]
    let acceptedInspection: ColmapPairGraphInspection
    var matchingDurationSeconds: Double { attempts.reduce(0) { $0 + $1.artifact.durationSeconds } }
}

enum SparseModelFormat { case text, binary }

enum SparseModelConversionMode {
    case binary
    case text(recording: (mappingAttemptOrdinal: Int, candidateProjectRelativePath: String)?, prepareConditioning: Bool)

    var target: SparseModelFormat {
        switch self {
        case .binary: .binary
        case .text: .text
        }
    }

    var prepareConditioning: Bool {
        if case .text(_, let prepareConditioning) = self { return prepareConditioning }
        return false
    }
}

extension PipelineRunner {
    private static let binaryModelFileNames = ["cameras.bin", "images.bin", "points3D.bin"]
    private static let textModelFileNames = ["cameras.txt", "images.txt", "points3D.txt"]

    func prepareTextSparseModelForCanonicalPublication(
        at url: URL,
        mappingAttemptOrdinal: Int,
        workerExecutionRecorder: GeometryWorkerExecutionRecorder
    ) async throws -> CanonicalModelPublicationArtifact {
        try Task.checkCancellation()
        let hasBinarySource = Self.binaryModelFileNames.allSatisfy {
            FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path)
        }
        let sourceNames = hasBinarySource ? Self.binaryModelFileNames : Self.textModelFileNames
        let sourceHashes = try Dictionary(uniqueKeysWithValues: sourceNames.map { name in
            (name, try GeometryArtifactStore.sha256(of: url.appendingPathComponent(name), shouldCancel: { Task.isCancelled }))
        })
        let candidatePath = try ProjectPaths(root: projectURL).projectRelativePath(for: url)
        let invocationsBefore = workerExecutionRecorder.modelConverterInvocationCount(mappingAttemptOrdinal: mappingAttemptOrdinal)
        let successesBefore = workerExecutionRecorder.successfulModelConverterInvocationCount(mappingAttemptOrdinal: mappingAttemptOrdinal)

        let converted = try await ensureTextSparseModelFiles(
            at: url,
            mappingAttemptOrdinal: mappingAttemptOrdinal,
            candidateProjectRelativePath: candidatePath,
            prepareConditioning: true
        )

        let invocationsAfter = workerExecutionRecorder.modelConverterInvocationCount(mappingAttemptOrdinal: mappingAttemptOrdinal)
        let successesAfter = workerExecutionRecorder.successfulModelConverterInvocationCount(mappingAttemptOrdinal: mappingAttemptOrdinal)
        if hasBinarySource {
            guard converted,
                  invocationsAfter == invocationsBefore + 1,
                  successesAfter == successesBefore + 1,
                  let invocation = workerExecutionRecorder.modelConverterInvocation(
                      mappingAttemptOrdinal: mappingAttemptOrdinal, oneBasedOrdinal: invocationsAfter
                  ),
                  invocation.succeeded,
                  let workerEvidence = invocation.modelConversion,
                  let sourceDigest = GeometryArtifactStore.modelClosureDigest(sourceHashes, expectedNames: Self.binaryModelFileNames),
                  workerEvidence.sourceModelDigest == sourceDigest,
                  workerEvidence.candidateIdentitySHA256 == GeometryArtifactStore.modelCandidateIdentity(
                      mappingAttemptOrdinal: mappingAttemptOrdinal,
                      candidateProjectRelativePath: candidatePath,
                      sourceModelDigest: sourceDigest
                  ) else {
                throw PipelineError.outputMissing
            }
            return CanonicalModelPublicationArtifact(
                kind: .convertedFromBinary,
                sourceModelHashes: sourceHashes,
                conversion: CanonicalModelConversionArtifact(invocationOrdinal: invocationsAfter, workerEvidence: workerEvidence)
            )
        }
        guard !converted, invocationsAfter == invocationsBefore, successesAfter == successesBefore else {
            throw PipelineError.outputMissing
        }
        return CanonicalModelPublicationArtifact(kind: .directText, sourceModelHashes: sourceHashes, conversion: nil)
    }

    static func normalizedUnusableSparseModelError(_ error: Error) -> Error {
        if let pathError = error as? ProjectPathError {
            switch pathError {
            case .escapesProjectRoot, .unsafeDirectory: return PipelineError.outputMissing
            case .emptyPath, .absolutePath, .unsafeComponent: return error
            }
        }
        return error
    }

    func sparseModelFilesExist(at url: URL) -> Bool {
        let fm = FileManager.default
        return Self.binaryModelFileNames.allSatisfy { fm.fileExists(atPath: url.appendingPathComponent($0).path) }
            || Self.textModelFileNames.allSatisfy { fm.fileExists(atPath: url.appendingPathComponent($0).path) }
    }

    func mappedSparseModelDirectories(in root: URL) throws -> [(url: URL, order: Int)] {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var candidates: [(url: URL, order: Int)] = []
        for child in children {
            let name = child.lastPathComponent
            guard let order = Int(name), order >= 0, String(order) == name else { continue }
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true,
                  sparseModelFilesExist(at: child) else {
                throw PipelineError.outputMissing
            }
            candidates.append((child, order))
        }
        candidates.sort { $0.order < $1.order }
        guard !candidates.isEmpty else { throw PipelineError.outputMissing }
        return candidates
    }

    static func preferredMappedSparseModel(_ lhs: MappedSparseModelCandidate, over rhs: MappedSparseModelCandidate) -> Bool {
        if lhs.score.registeredImages != rhs.score.registeredImages {
            return lhs.score.registeredImages > rhs.score.registeredImages
        }
        let lhsObs = lhs.score.observationCount ?? -1
        let rhsObs = rhs.score.observationCount ?? -1
        if lhsObs != rhsObs { return lhsObs > rhsObs }
        let lhsPts = lhs.score.pointCount ?? -1
        let rhsPts = rhs.score.pointCount ?? -1
        if lhsPts != rhsPts { return lhsPts > rhsPts }
        let lhsRes = lhs.score.meanReprojectionError.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        let rhsRes = rhs.score.meanReprojectionError.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        if lhsRes != rhsRes { return lhsRes < rhsRes }
        return lhs.order < rhs.order
    }

    static func selectMappedSparseModel(
        from candidates: [MappedSparseModelCandidate],
        capturePath: CapturePath
    ) -> MappedSparseModelCandidate? {
        rankedMappedSparseModels(candidates, capturePath: capturePath).first
    }

    static func rankedMappedSparseModels(
        _ candidates: [MappedSparseModelCandidate],
        capturePath: CapturePath
    ) -> [MappedSparseModelCandidate] {
        candidates.sorted { lhs, rhs in
            let lhsOK = ReconstructionScorer.isAcceptable(lhs.score, capturePath: capturePath)
            let rhsOK = ReconstructionScorer.isAcceptable(rhs.score, capturePath: capturePath)
            if lhsOK != rhsOK { return lhsOK }
            return preferredMappedSparseModel(lhs, over: rhs)
        }
    }

    static func mappingFragmentationEvidence(
        selected: MappedSparseModelCandidate,
        candidates: [MappedSparseModelCandidate],
        memberships: [ColmapSparseModelMembership],
        residualValidatedModelOrders: Set<Int>,
        totalSelectedViewCount: Int,
        admittedImageIDs: Set<UInt32>? = nil
    ) -> MappingFragmentationEvidence? {
        guard totalSelectedViewCount > 0 else { return nil }
        var membershipByOrder: [Int: Set<UInt32>] = [:]
        for membership in memberships {
            guard membershipByOrder[membership.modelOrder] == nil else { return nil }
            membershipByOrder[membership.modelOrder] = membership.imageIDs
        }
        guard let selectedIDs = membershipByOrder[selected.order],
              selectedIDs.count == selected.score.registeredImages,
              selectedIDs.count <= totalSelectedViewCount else { return nil }

        var credibleUnion = selectedIDs
        var seenOrders: Set<Int> = []
        for candidate in candidates {
            guard seenOrders.insert(candidate.order).inserted,
                  candidate.order != selected.order,
                  let ids = membershipByOrder[candidate.order],
                  residualValidatedModelOrders.contains(candidate.order),
                  credibleFragmentCandidate(candidate, imageIDs: ids, totalSelectedViewCount: totalSelectedViewCount) else {
                continue
            }
            credibleUnion.formUnion(ids)
        }
        guard credibleUnion.count <= totalSelectedViewCount else { return nil }
        var omitted = credibleUnion.subtracting(selectedIDs)
        if let admittedImageIDs { omitted.formIntersection(admittedImageIDs) }
        guard omitted.count > ColmapMappingPolicy.maximumAcceptedRecoverableViewLoss else { return nil }

        return MappingFragmentationEvidence(
            selectedModelOrder: selected.order,
            selectedRegisteredViewCount: selectedIDs.count,
            credibleUnionRegisteredViewCount: credibleUnion.count,
            omittedRecoverableViewCount: omitted.count,
            totalSelectedViewCount: totalSelectedViewCount
        )
    }

    static func credibleFragmentCandidate(
        _ candidate: MappedSparseModelCandidate,
        imageIDs: Set<UInt32>,
        totalSelectedViewCount: Int
    ) -> Bool {
        guard imageIDs.count == candidate.score.registeredImages,
              imageIDs.count > ColmapMappingPolicy.maximumAcceptedRecoverableViewLoss,
              imageIDs.count <= totalSelectedViewCount,
              let points = candidate.score.pointCount, points > 0,
              let observations = candidate.score.observationCount, observations > 0,
              let trackLength = candidate.score.meanTrackLength, trackLength.isFinite, trackLength > 0,
              let residual = candidate.score.meanReprojectionError, residual.isFinite, residual >= 0,
              residual <= ReconstructionScorer.maximumMeanReprojectionError else {
            return false
        }
        return true
    }

    func publishCanonicalSparseModel(
        from selectedModel: URL,
        at sparseRoot: URL,
        preserveSiblingModels: Bool = false,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws {
        let canonical = sparseRoot.appendingPathComponent("0", isDirectory: true)
        guard selectedModel.deletingLastPathComponent().standardizedFileURL == sparseRoot.standardizedFileURL,
              let selectedOrder = Int(selectedModel.lastPathComponent),
              selectedOrder >= 0,
              String(selectedOrder) == selectedModel.lastPathComponent,
              sparseModelFilesExist(at: selectedModel) else {
            throw PipelineError.outputMissing
        }
        try checkCancellation()
        if selectedOrder != 0 {
            let fm = FileManager.default
            if fm.fileExists(atPath: canonical.path) {
                let displaced = sparseRoot.appendingPathComponent(".displaced-\(UUID().uuidString)", isDirectory: true)
                try fm.moveItem(at: canonical, to: displaced)
                do {
                    try fm.moveItem(at: selectedModel, to: canonical)
                } catch {
                    try? fm.moveItem(at: displaced, to: canonical)
                    throw error
                }
                try? fm.removeItem(at: displaced)
            } else {
                try fm.moveItem(at: selectedModel, to: canonical)
            }
        }
        guard sparseModelFilesExist(at: canonical) else { throw PipelineError.outputMissing }
        if preserveSiblingModels { return }
        let children = try FileManager.default.contentsOfDirectory(
            at: sparseRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for child in children where child.lastPathComponent != "0" {
            if let order = Int(child.lastPathComponent), order >= 0, String(order) == child.lastPathComponent {
                try removeItemIfPresent(child)
            }
        }
    }

    @discardableResult
    func ensureTextSparseModelFiles(
        at url: URL,
        mappingAttemptOrdinal: Int? = nil,
        candidateProjectRelativePath: String? = nil,
        prepareConditioning: Bool = false
    ) async throws -> Bool {
        let recording: (mappingAttemptOrdinal: Int, candidateProjectRelativePath: String)?
        switch (mappingAttemptOrdinal, candidateProjectRelativePath) {
        case let (.some(attempt), .some(candidatePath)):
            recording = (attempt, candidatePath)
        case (nil, nil):
            recording = nil
        default:
            throw PipelineError.outputMissing
        }
        return try await convertSparseModelFiles(
            at: url,
            mode: .text(recording: recording, prepareConditioning: prepareConditioning)
        )
    }

    @discardableResult
    func regenerateBinarySparseModelFiles(at url: URL) async throws -> Bool {
        try await convertSparseModelFiles(at: url, mode: .binary)
    }

    func convertSparseModelFiles(
        at url: URL,
        mode: SparseModelConversionMode
    ) async throws -> Bool {
        try Task.checkCancellation()
        let fm = FileManager.default
        let target = mode.target
        let sourceNames = target == .text ? Self.binaryModelFileNames : Self.textModelFileNames
        let destNames = target == .text ? Self.textModelFileNames : Self.binaryModelFileNames
        let hasSource = sourceNames.allSatisfy { fm.fileExists(atPath: url.appendingPathComponent($0).path) }

        if target == .text && !hasSource {
            guard destNames.allSatisfy({ fm.fileExists(atPath: url.appendingPathComponent($0).path) }) else {
                throw PipelineError.outputMissing
            }
            return false
        }
        guard hasSource else { throw PipelineError.outputMissing }

        typealias ConversionPath = GeometryArtifactStore.ConversionPath
        let stagingRoot = url.deletingLastPathComponent().appendingPathComponent(ConversionPath.prefix + UUID().uuidString, isDirectory: true)
        let binary = stagingRoot.appendingPathComponent(ConversionPath.binary, isDirectory: true)
        let text = stagingRoot.appendingPathComponent(ConversionPath.text, isDirectory: true)
        let inputDir = target == .text ? binary : text
        let outputDir = target == .text ? text : binary
        let checkDir = stagingRoot.appendingPathComponent("check", isDirectory: true)
        try fm.createDirectory(at: inputDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        for name in sourceNames {
            try fm.copyItem(at: url.appendingPathComponent(name), to: inputDir.appendingPathComponent(name))
        }

        let conversionContext: ColmapModelConversionWorkerInvocationContext?
        if case let .text(.some(recording), _) = mode {
            let paths = ProjectPaths(root: projectURL)
            conversionContext = ColmapModelConversionWorkerInvocationContext(
                mappingAttemptOrdinal: recording.mappingAttemptOrdinal,
                projectRootURL: projectURL,
                candidateProjectRelativePath: recording.candidateProjectRelativePath,
                inputProjectRelativePath: try paths.projectRelativePath(for: inputDir),
                outputProjectRelativePath: try paths.projectRelativePath(for: outputDir),
                inputURL: inputDir,
                outputURL: outputDir
            )
        } else {
            conversionContext = nil
        }

        try await tooling.colmap.runModelConverter(
            colmapPath: config.toolchain.colmap,
            inputPath: inputDir,
            outputPath: outputDir,
            outputType: target == .text ? "TXT" : "BIN",
            environment: colmapUtilityEnvironment(),
            modelConversionContext: conversionContext,
            onLog: { _, _ in }
        )
        try Task.checkCancellation()

        for name in destNames {
            let file = outputDir.appendingPathComponent(name)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
                throw PipelineError.outputMissing
            }
        }

        if target == .text {
            try fm.createDirectory(at: checkDir, withIntermediateDirectories: true)
            for name in destNames {
                let dst = checkDir.appendingPathComponent(name)
                try fm.copyItem(at: outputDir.appendingPathComponent(name), to: dst)
            }
            let analyzed = mode.prepareConditioning
                ? try ColmapResidualAnalyzer.analyzeConvertedMappingModel(modelDirectory: checkDir, checkCancellation: tooling.checkCancellation)
                : try ColmapResidualAnalyzer.analyze(modelDirectory: checkDir)
            guard analyzed.registeredViewCount > 0, analyzed.pointCount > 0, analyzed.observationCount > 0 else {
                throw PipelineError.outputMissing
            }
        }

        for name in destNames {
            let src = outputDir.appendingPathComponent(name)
            let dst = url.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) {
                _ = try fm.replaceItemAt(dst, withItemAt: src, backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: src, to: dst)
            }
        }
        return true
    }

    func prepareExternalRefinementSeed(
        rawModelURL: URL,
        outputModelURL: URL,
        databaseURL: URL,
        checkCancellation: () throws -> Void = {}
    ) throws -> Bool {
        let outputRootURL = outputModelURL.deletingLastPathComponent()
        try removeItemIfPresent(outputRootURL)
        let files = [
            (name: "cameras.txt", maxBytes: ColmapTextFileLimits.cameras),
            (name: "images.txt", maxBytes: ColmapTextFileLimits.images),
            (name: "points3D.txt", maxBytes: ColmapTextFileLimits.points),
        ]
        do {
            try checkCancellation()
            try FileManager.default.createDirectory(at: outputModelURL, withIntermediateDirectories: true)
            for file in files {
                try checkCancellation()
                let reader = try BoundedUTF8LineReader(
                    at: rawModelURL.appendingPathComponent(file.name),
                    maximumBytes: file.maxBytes,
                    maximumLineBytes: min(file.maxBytes, ColmapTextFileLimits.maximumLine)
                )
                let writer = try BufferedUTF8LineWriter(at: outputModelURL.appendingPathComponent(file.name))
                while let line = try reader.next(checkCancellation: checkCancellation) { try writer.write(line) }
                try writer.finish()
            }
            let normalized = try ColmapTextModelNormalizer.normalizeImagesTxtIfNeeded(
                at: outputModelURL.appendingPathComponent("images.txt"),
                checkCancellation: checkCancellation
            )
            let remapped = try ColmapTextModelNormalizer.remapSeedModelIDsToDatabase(
                seedModelURL: outputModelURL,
                databaseURL: databaseURL,
                checkCancellation: checkCancellation
            )
            try checkCancellation()
            return normalized || remapped
        } catch {
            try removeItemIfPresent(outputRootURL)
            throw error
        }
    }

    func finalizeImportedPoseSeed(
        receipt: DatasetPoseSeedReceipt,
        paths: ProjectPaths,
        selectedFrameManifest: [SelectedFrameMapping],
        importedCameraExpectations: ImportedPoseCameraExpectations? = nil,
        checkCancellation: () throws -> Void = {},
        onLog: (String) -> Void = { _ in }
    ) throws -> URL {
        var model: ColmapTextModel
        if let importedCameraExpectations {
            guard receipt.route == .seedTriangulate else { throw PipelineError.geometryRegisteredImagesMismatch }
            model = importedCameraExpectations.seedModel
        } else {
            model = try ColmapModelReader.readText(modelDirectory: paths.importSeedURL)
            let entriesByPath = Dictionary(receipt.entries.map { ($0.declaredPath, $0) }, uniquingKeysWith: { first, _ in first })
            var selectedNameBySHA: [String: String] = [:]
            for mapping in selectedFrameManifest {
                if let sha = mapping.sourceSHA256, selectedNameBySHA[sha] == nil {
                    selectedNameBySHA[sha] = mapping.outputFileName
                }
            }
            for index in model.images.indices {
                try checkCancellation()
                let declaredPath = model.images[index].name
                guard let entry = entriesByPath[declaredPath] else {
                    onLog("The imported pose seed lists \(declaredPath), which has no adoption receipt entry.")
                    throw PipelineError.geometryRegisteredImagesMismatch
                }
                guard let selectedName = selectedNameBySHA[entry.sourceSHA256] else {
                    onLog("The imported pose seed image \(declaredPath) has no selected frame.")
                    throw PipelineError.geometryRegisteredImagesMismatch
                }
                model.images[index].name = selectedName
            }
            if receipt.route == .adoptDirect {
                // COLMAP can retain several observations in just one image after subsetting.
                // Keep the seed untouched and preserve feature indices in every surviving track.
                let untriangulated = Set(model.points.lazy.filter { !$0.hasMultipleViews }.map(\.id))
                if !untriangulated.isEmpty {
                    model.points.removeAll { untriangulated.contains($0.id) }
                    for i in model.images.indices {
                        try checkCancellation()
                        for j in model.images[i].observations.indices
                        where untriangulated.contains(model.images[i].observations[j].point3DID) {
                            model.images[i].observations[j].point3DID = -1
                        }
                    }
                    onLog("Skipped \(untriangulated.count) points seen in fewer than two images.")
                }
            }
        }
        let stagingRoot = paths.colmapSeedURL.appendingPathComponent("import", isDirectory: true)
        let stagingModel = stagingRoot.appendingPathComponent("0", isDirectory: true)
        try removeItemIfPresent(stagingRoot)
        do {
            try checkCancellation()
            try FileManager.default.createDirectory(at: stagingModel, withIntermediateDirectories: true)
            try ColmapTextModelEmitter.emit(model, to: stagingModel)
        } catch {
            try removeItemIfPresent(stagingRoot)
            throw error
        }
        return stagingModel
    }

    func runSeededTriangulationMapping(
        seedModelURL: URL,
        paths: ProjectPaths,
        selectedFrames: [URL],
        capturePath: CapturePath,
        bundleOptions: ColmapBundleAdjustmentOptions,
        mapperLabel: String,
        toolLogSectionTitle: String,
        refinementLogNoun: String,
        scoreLogLabel: String,
        beginMappingAttempt: () throws -> Int,
        currentMappingAttemptCount: () -> Int,
        prepareCanonicalTextCandidate: (URL, Int) async throws -> CanonicalModelPublicationArtifact,
        emit: (PipelineEvent) -> Void
    ) async throws -> (artifact: MappingArtifact, conditioning: GeometryConditioningAnalysis) {
        let fm = FileManager.default
        let sparseZero = paths.colmapSparseURL.appendingPathComponent("0", isDirectory: true)
        let mappingAttemptOrdinal = try beginMappingAttempt()
        try resetDirectory(paths.colmapSparseURL)
        try resetDirectory(sparseZero)
        let colmapToolLog = ToolLogWriter(fileURL: paths.colmapLogURL, toolName: "colmap")
        colmapToolLog.beginSection(title: toolLogSectionTitle, metadata: [
            "database": paths.colmapDatabaseURL.path,
            "images": paths.framesSelectedURL.path,
            "seed": seedModelURL.path,
            "output": sparseZero.path,
            "tool": config.toolchain.colmap.path,
        ])
        emit(.stageLog(stage: .sfmMapping, line: "Running \(refinementLogNoun): point_triangulator.", isError: false))
        try tooling.checkCancellation()
        try await tooling.colmap.runPointTriangulator(
            colmapPath: config.toolchain.colmap,
            database: paths.colmapDatabaseURL,
            imagePath: paths.framesSelectedURL,
            inputPath: seedModelURL,
            outputPath: sparseZero,
            environment: [:],
            onLog: { line, isErr in colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line) }
        )

        let baOutput = paths.colmapSparseURL.appendingPathComponent("0_ba", isDirectory: true)
        removeIfExists(baOutput)
        try fm.createDirectory(at: baOutput, withIntermediateDirectories: true)
        emit(.stageLog(stage: .sfmMapping, line: "Running \(refinementLogNoun): bundle_adjuster.", isError: false))
        try await tooling.colmap.runBundleAdjuster(
            colmapPath: config.toolchain.colmap,
            inputPath: sparseZero,
            outputPath: baOutput,
            environment: [:],
            bundleOptions: bundleOptions,
            onLog: { line, isErr in colmapToolLog.append(stream: isErr ? "stderr" : "stdout", line: line) }
        )
        guard sparseModelFilesExist(at: baOutput) else { throw PipelineError.outputMissing }
        removeIfExists(sparseZero)
        try fm.moveItem(at: baOutput, to: sparseZero)

        let canonicalPublication = try await prepareCanonicalTextCandidate(sparseZero, mappingAttemptOrdinal)
        let conditioning = try validatedConditionedGeometry(
            modelDirectory: sparseZero,
            selectedFrames: selectedFrames,
            requireStrongObservationCoverage: true
        )
        let membership = try ColmapSparseModelMembershipReader(
            databaseURL: paths.colmapDatabaseURL,
            selectedImageNames: selectedFrames.map(\.lastPathComponent)
        ).read(modelDirectories: [sparseZero], checkCancellation: tooling.checkCancellation)

        let report = try await tooling.colmap.runModelAnalyzer(
            colmapPath: config.toolchain.colmap, modelPath: sparseZero, environment: [:]
        )
        for line in report.split(separator: "\n", omittingEmptySubsequences: false) {
            colmapToolLog.append(stream: "stdout", line: String(line))
        }
        let score = ReconstructionScorer.applyingExpectedTotalImages(
            ReconstructionScorer.parseModelAnalyzerOutput(report),
            expectedTotalImages: selectedFrames.count
        )
        emit(.stageLog(stage: .sfmMapping, line: "\(scoreLogLabel): \(ReconstructionScorer.summary(score)).", isError: false))
        guard ReconstructionScorer.isAcceptable(score, capturePath: capturePath),
              score.registeredImages == membership.largestModelRegisteredViewCount,
              conditioning.residuals.registeredViewCount == score.registeredImages,
              let residual = score.meanReprojectionError, residual.isFinite else {
            throw PipelineError.lowQualityReconstruction(score, mapper: mapperLabel)
        }
        let artifact = MappingArtifact(
            modelCount: membership.modelCount,
            largestModelRegisteredViewCount: membership.largestModelRegisteredViewCount,
            secondLargestModelRegisteredViewCount: membership.secondLargestModelRegisteredViewCount,
            unionRegisteredViewCount: membership.unionRegisteredViewCount,
            attemptCount: currentMappingAttemptCount(),
            acceptedMappingAttemptOrdinal: mappingAttemptOrdinal,
            acceptedRefinementKind: .seededBundleAdjustment,
            acceptedRefinementInvocationCount: 1,
            incrementalCadence: nil,
            canonicalModelPublication: canonicalPublication,
            fallbackReason: nil
        )
        return (artifact, conditioning)
    }

    func colmapOptionsForExtraction(workerCount: Int) -> ColmapOptions {
        ColmapOptions(
            useGPU: false, extractThreads: workerCount, matchThreads: 1,
            maxNumFeatures: 8192, maxNumMatches: nil, descriptorMatcher: .faiss,
            environment: colmapWorkerEnvironment(workerCount: workerCount)
        )
    }

    func colmapOptionsForMatching(workerCount: Int) -> ColmapOptions {
        ColmapOptions(
            useGPU: false, extractThreads: workerCount, matchThreads: workerCount,
            maxNumFeatures: nil, maxNumMatches: 8192, descriptorMatcher: .faiss,
            environment: colmapWorkerEnvironment(workerCount: workerCount)
        )
    }

    func colmapUtilityEnvironment() -> [String: String] { [:] }

    func colmapWorkerEnvironment(workerCount: Int) -> [String: String] {
        ["OMP_NUM_THREADS": "\(workerCount)", "OPENBLAS_NUM_THREADS": "\(workerCount)", "MKL_NUM_THREADS": "\(workerCount)"]
    }

    func runDa3MatchesImporterWithOneShotExactRecovery(
        database: URL,
        matchListPath: URL,
        pairPlan: ColmapPairPlan,
        randomSeed: UInt64,
        options: ColmapOptions,
        onLog: @escaping @Sendable (String, Bool) -> Void,
        emit: @escaping @Sendable (PipelineEvent) -> Void,
        onExactRecovery: (DescriptorMatcherRecoveryReason) throws -> Void
    ) async throws -> Da3MatchingExecution {
        guard !pairPlan.imageNames.isEmpty, !pairPlan.pairs.isEmpty,
              GeometryArtifactStore.isSHA256(pairPlan.sha256),
              options.descriptorMatcher == .faiss else {
            throw GeometryRecoveryState.ValidationError.invalidBackendFields
        }
        let schedule = ColmapPairSchedule(imageNames: pairPlan.imageNames, pairs: pairPlan.pairs)
        let clock = ContinuousClock()
        var attempts: [PairGraphAttemptEvidence] = []
        var attemptOptions = options

        func inspect(_ completion: ColmapPairAttemptCompletion) throws -> ColmapPairGraphInspection {
            try ColmapDatabaseDurability.seal(at: database)
            return try ColmapPairGraphInspector(databaseURL: database).inspect(schedule: schedule, completion: completion)
        }

        func evidence(
            number: Int, matcher: DescriptorMatcher, outcome: PairMatchingAttemptOutcome,
            exactReason: DescriptorMatcherRecoveryReason?, inspection: ColmapPairGraphInspection, duration: Double
        ) -> PairGraphAttemptEvidence {
            PairGraphAttemptEvidence(
                artifact: PairMatchingAttemptArtifact(
                    attemptNumber: number, matcher: matcher, recoveryLevel: .normal, outcome: outcome,
                    exactRecoveryReason: exactReason, scheduledPairCount: pairPlan.pairs.count,
                    attemptedPairCount: inspection.attemptedPairCount, rawMatchedPairCount: inspection.rawMatchedPairCount,
                    spatiallyVerifiedPairCount: inspection.spatiallyVerifiedPairCount, durationSeconds: duration
                ),
                scheduledPairs: pairPlan.pairs, retrievalState: .none
            )
        }

        let faissStart = clock.now
        do {
            try await tooling.colmap.runMatchesImporter(
                colmapPath: config.toolchain.colmap, database: database, matchListPath: matchListPath,
                matchType: "pairs", randomSeed: randomSeed, options: attemptOptions,
                pairContext: .matchesImporter(
                    attemptOrdinal: 1, descriptorMatcher: .faiss,
                    scheduledPairCount: pairPlan.pairs.count, pairListDigest: pairPlan.sha256
                ),
                onLog: onLog
            )
            let accepted = try inspect(.succeeded)
            guard accepted.hasAcceptableDominantVerifiedComponent(allowMinorVerifiedComponents: false) else {
                throw ColmapPairPlanningError.disconnectedVerifiedGraph
            }
            attempts.append(evidence(
                number: 1, matcher: .faiss, outcome: .completed, exactReason: nil,
                inspection: accepted, duration: Self.durationInSeconds(clock.now - faissStart)
            ))
            return Da3MatchingExecution(attempts: attempts, acceptedInspection: accepted)
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            guard let reason = DescriptorMatcherRecoveryPolicy.reason(
                for: error, currentMatcher: attemptOptions.descriptorMatcher, scheduledPairCount: pairPlan.pairs.count
            ) else { throw error }

            let failedInspection = try inspect(.failed)
            attempts.append(evidence(
                number: 1, matcher: .faiss, outcome: .failed, exactReason: nil,
                inspection: failedInspection, duration: Self.durationInSeconds(clock.now - faissStart)
            ))
            attemptOptions.descriptorMatcher = .exact
            try onExactRecovery(reason)
            try ColmapDatabaseMatchStore.clearMatchingResults(at: database)
            emit(.stageLog(stage: .sfmMatching, line: "FAISS matching failed (\(reason.rawValue)); preserving features and retrying with exact matching.", isError: true))
            emitColmapRetryDiagnostics(error, stage: .sfmMatching, emit: emit)
            try Task.checkCancellation()

            let exactStart = clock.now
            try await tooling.colmap.runMatchesImporter(
                colmapPath: config.toolchain.colmap, database: database, matchListPath: matchListPath,
                matchType: "pairs", randomSeed: randomSeed, options: attemptOptions,
                pairContext: .matchesImporter(
                    attemptOrdinal: 2, descriptorMatcher: .exact,
                    scheduledPairCount: pairPlan.pairs.count, pairListDigest: pairPlan.sha256,
                    exactRecoveryReason: reason
                ),
                onLog: onLog
            )
            let accepted = try inspect(.succeeded)
            guard accepted.hasAcceptableDominantVerifiedComponent(allowMinorVerifiedComponents: false) else {
                throw ColmapPairPlanningError.disconnectedVerifiedGraph
            }
            attempts.append(evidence(
                number: 2, matcher: .exact, outcome: .completed, exactReason: reason,
                inspection: accepted, duration: Self.durationInSeconds(clock.now - exactStart)
            ))
            return Da3MatchingExecution(attempts: attempts, acceptedInspection: accepted)
        }
    }
}
