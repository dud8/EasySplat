import AppKit
import CoreGraphics
import EasySplatCore
import Foundation
import MetalSplatter
import simd

enum CurrentSplatExportError: LocalizedError, Equatable, Sendable {
    case noFinishedOutput, destinationPublicationFailed, destinationPublicationConflict
    case changedSource, originalDestination

    var errorDescription: String? {
        switch self {
        case .noFinishedOutput: "This project does not have a valid finished splat."
        case .destinationPublicationFailed: "EasySplat couldn’t write the file."
        case .destinationPublicationConflict: "The file changed during export. Try again."
        case .changedSource: "The splat changed. Reopen the project and try again."
        case .originalDestination: "Choose a different location to keep the original splat."
        }
    }
}

enum ExportRequestError: LocalizedError, Equatable {
    case nothingKept, nothingOnStage

    var errorDescription: String? {
        switch self {
        case .nothingKept: "The current cleanup removes every splat."
        case .nothingOnStage: "No splat to export"
        }
    }
}

struct SelectedExportDestination {
    let url: URL
    let access: SecurityScopedAccess
    let expectation: UserSelectedExportDestination

    init(_ url: URL) throws {
        self.url = url
        let access = SecurityScopedAccess()
        access.claim([url])
        self.access = access
        do {
            expectation = try .capture(at: url)
        } catch {
            access.releaseAll()
            throw AppModel.currentSplatExportError(for: error)
        }
    }
}

private struct ExportImageBox: @unchecked Sendable { let image: CGImage }

extension AppModel {
    typealias CurrentSplatPublisher = @Sendable (_ source: URL, _ destination: URL, _ expected: ExpectedPlyArtifactIdentity) throws -> Void

    struct CurrentSplatPublicationSource: Equatable, Sendable {
        let projectURL: URL
        let outputURL: URL
        let expectedIdentity: ExpectedPlyArtifactIdentity
        let publicationID: UUID?
        let publicationGeneration: PublishedResultGeneration?
        let defaultFilename: String
        var viewHint: SplatPlyViewHint? = nil
        var fileStamp: SplatFileStamp? = nil

        func checkSource() throws {
            if let fileStamp, SplatFileStamp(fileAt: outputURL) != fileStamp {
                throw CurrentSplatExportError.changedSource
            }
        }

        func checkDestination(_ destination: URL) throws {
            if ProjectSummary.hasSameLocation(outputURL, destination)
                || (fileStamp != nil && SplatFileStamp(fileAt: destination) == fileStamp) {
                throw CurrentSplatExportError.originalDestination
            }
        }

        func matches(_ other: Self) -> Bool {
            ProjectSummary.hasSameLocation(projectURL, other.projectURL)
                && publicationID == other.publicationID && expectedIdentity == other.expectedIdentity
        }
    }

    var hasConfirmedExports: Bool { !confirmedExportTickets.isEmpty }

    func beginConfirmedExport() -> UUID {
        let ticket = UUID()
        confirmedExportTickets.insert(ticket)
        return ticket
    }

    func finishConfirmedExport(_ ticket: UUID, failed: Bool) {
        guard confirmedExportTickets.remove(ticket) != nil else { return }
        if failed { abortPendingExitAfterStopFailure(); return }
        guard !hasConfirmedExports else { return }
        switch exitIntent {
        case .none: break
        case .quit: resumeQuitAfterConfirmedExports?()
        case .closeWindow:
            let window = pendingCloseWindow
            exitIntent = .none
            pendingCloseWindow = nil
            window?.performClose(nil)
        }
    }

    var displayedSplatForExport: CurrentSplatPublicationSource? {
        guard let projectURL = currentProjectURL, let result = resolvedPublishedResult else { return nil }
        return try? Self.publicationSource(projectURL: projectURL, resolvedResult: result, includingOpeningView: false)
    }

    func validatedCurrentSplatForPublication(includingOpeningView: Bool = false) async throws -> CurrentSplatPublicationSource {
        guard let projectURL = currentProjectURL else { throw CurrentSplatExportError.noFinishedOutput }
        let displayed = displayedSplatForExport
        let resolver = publishedResultResolver
        let validation = Task.detached(priority: .userInitiated) {
            let stamp = SplatFileStamp(fileAt: ProjectPaths(root: projectURL).outputSplatURL)
            let source = try Self.publicationSource(
                projectURL: projectURL, resolvedResult: try resolver(projectURL), includingOpeningView: includingOpeningView
            )
            guard let stamp, stamp == source.fileStamp, displayed?.matches(source) != false else {
                throw CurrentSplatExportError.changedSource
            }
            return source
        }
        let source = try await withTaskCancellationHandler { try await validation.value } onCancel: { validation.cancel() }
        try Task.checkCancellation()
        guard ProjectSummary.hasSameLocation(currentProjectURL, projectURL) else { throw CancellationError() }
        if let displayed, displayedSplatForExport?.matches(displayed) != true { throw CancellationError() }
        return source
    }

    func exportCurrentSplat(to destination: URL) async throws {
        let source = try await validatedCurrentSplatForPublication(includingOpeningView: true)
        try await exportCurrentSplat(source, to: destination)
    }

    func exportCurrentSplat(
        _ source: CurrentSplatPublicationSource,
        to destination: URL,
        destinationExpectation: UserSelectedPlyDestinationExpectation? = nil,
        destinationAccess: SecurityScopedAccess = SecurityScopedAccess()
    ) async throws {
        try await exportCurrentSplat(
            source,
            to: destination,
            publisher: { sourceURL, destination, expected in
                if let viewHint = source.viewHint {
                    try SplatPlyViewHint.publish(
                        from: sourceURL, to: destination, expected: expected,
                        viewHint: viewHint, destinationExpectation: destinationExpectation
                    )
                } else {
                    try Self.exportValidatedSplat(
                        from: sourceURL, to: destination, expected: expected,
                        destinationExpectation: destinationExpectation
                    )
                }
            },
            destinationAccess: destinationAccess
        )
    }

    func exportCurrentSplat(
        _ source: CurrentSplatPublicationSource,
        to destination: URL,
        publisher: @escaping CurrentSplatPublisher,
        destinationAccess: SecurityScopedAccess = SecurityScopedAccess()
    ) async throws {
        if !destinationAccess.claimed.contains(destination) { destinationAccess.claim([destination]) }
        defer { destinationAccess.releaseAll() }
        try source.checkDestination(destination)
        let worker = Task.detached(priority: .userInitiated) { try publisher(source.outputURL, destination, source.expectedIdentity) }
        do {
            try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        } catch {
            throw Self.currentSplatExportError(for: error)
        }
    }

    fileprivate nonisolated static func currentSplatExportError(for error: Error) -> Error {
        guard let artifactError = error as? ProjectArtifactError else { return error }
        switch artifactError {
        case .invalidOutput: return CurrentSplatExportError.noFinishedOutput
        case .publicationFailed: return CurrentSplatExportError.destinationPublicationFailed
        case .publicationConflict: return CurrentSplatExportError.destinationPublicationConflict
        case .publicationConflictPreservingPrevious, .publicationConflictPreservingFiles: return artifactError
        }
    }

    private nonisolated static func publicationSource(
        projectURL: URL, resolvedResult: ResolvedPublishedResult, includingOpeningView: Bool
    ) throws -> CurrentSplatPublicationSource {
        try Task.checkCancellation()
        let paths = ProjectPaths(root: projectURL)
        let title: String
        let outputURL: URL
        let expectedIdentity: ExpectedPlyArtifactIdentity
        let publicationID: UUID?
        let publicationGeneration: PublishedResultGeneration?

        switch resolvedResult {
        case .current(.receiptBound(let current)):
            title = current.liveProject.title
            outputURL = current.publishedResult.outputURL
            expectedIdentity = expectedPlyIdentity(from: current.publishedResult.outputEvidence)
            publicationID = current.publishedResult.receipt.publicationID
            publicationGeneration = current.publishedResult.generation
        case .current(.legacy(let legacy)):
            guard let training = legacy.snapshot.trainingArtifact,
                  training.completionStatus == .completed,
                  training.outputPath == "Output/splat.ply",
                  let identity = expectedPlyIdentity(from: training) else {
                throw CurrentSplatExportError.noFinishedOutput
            }
            title = legacy.liveProject.title
            outputURL = legacy.outputURL
            expectedIdentity = identity
            publicationID = nil
            publicationGeneration = nil
        case .previous(let previous):
            title = previous.liveProject.title
            outputURL = previous.publishedResult.outputURL
            expectedIdentity = expectedPlyIdentity(from: previous.publishedResult.outputEvidence)
            publicationID = previous.publishedResult.receipt.publicationID
            publicationGeneration = previous.publishedResult.generation
        case .unavailable:
            throw CurrentSplatExportError.noFinishedOutput
        }
        guard ProjectSummary.hasSameLocation(outputURL, paths.outputSplatURL) else { throw CurrentSplatExportError.noFinishedOutput }
        let viewHint = includingOpeningView ? ProjectPosterScene(resolved: resolvedResult).flatMap {
            publicationViewHint(for: $0, projectURL: projectURL)
        } : nil
        try Task.checkCancellation()
        return CurrentSplatPublicationSource(
            projectURL: projectURL.standardizedFileURL,
            outputURL: outputURL.standardizedFileURL,
            expectedIdentity: expectedIdentity,
            publicationID: publicationID,
            publicationGeneration: publicationGeneration,
            defaultFilename: publicationFilename(title: title),
            viewHint: viewHint,
            fileStamp: SplatFileStamp(fileAt: outputURL)
        )
    }

    nonisolated static func publicationViewHint(for scene: ProjectPosterScene, projectURL: URL) -> SplatPlyViewHint? {
        let config = scene.configuration
        let level = scene.leveling
        let isFlipped = config.isViewOnlyFlipActive
        let savedOpening = ViewerOpeningCamera(scene.identity.openingView)
        let captureOpening: ViewerOpeningCamera? = (savedOpening == nil || config.levelingDirection == nil) ? {
            let capture = StageProjectData.loadCameras(projectURL: projectURL)
            return ViewerCaptureOpening.opening(
                stored: config.openingCamera,
                cameras: capture?.cameras ?? [],
                canonicalUp: capture.map(\.canonicalUp) ?? ViewerSceneLevel.canonicalUp
            )
        }() : nil

        if let opening = savedOpening ?? captureOpening {
            guard isFlipped || !level.isLevel else { return SplatPlyViewHint(camera: opening) }
            let fwdLen = simd_length(opening.forward)
            let unitForward = fwdLen.isFinite && fwdLen > 1e-6 ? opening.forward / fwdLen : SIMD3<Float>(0, 0, -1)
            let rawAxis = config.levelingDirection ?? captureOpening?.forward ?? config.openingCamera?.forward
                ?? config.openingDirection ?? (savedOpening != nil ? SIMD3<Float>(0, 0, -1) : unitForward)
            let axisLen = simd_length(rawAxis)
            let levelingAxis = axisLen.isFinite && axisLen > 1e-6 ? rawAxis / axisLen : SIMD3<Float>(0, 0, -1)
            let display = SplatLevelingMath.displayRotation(
                pitchDegrees: level.pitchDegrees, rollDegrees: level.rollDegrees, yawDegrees: level.yawDegrees,
                isFlipped: isFlipped, heading: ViewerCameraState.stableHorizontalHeading(for: levelingAxis)
            )
            let rawDisplayUp = isFlipped ? -display.act(opening.up) : display.act(opening.up)
            let displayUp = level.isLevel ? rawDisplayUp : ViewerCaptureOpening.levelUp(
                for: display.act(unitForward), sceneUp: SIMD3<Float>(0, 1, 0), fallback: rawDisplayUp
            )
            return SplatPlyViewHint(camera: ViewerOpeningCamera(
                eye: opening.eye, forward: unitForward, up: display.inverse.act(displayUp), verticalFOVRadians: opening.verticalFOVRadians
            ))
        }
        guard isFlipped || !level.isLevel, let bounds = config.bounds else { return nil }
        let rawDir = config.openingDirection ?? SIMD3<Float>(0, 0, -1)
        let dirLen = simd_length(rawDir)
        let sourceDir = dirLen.isFinite && dirLen > 1e-6 ? rawDir / dirLen : SIMD3<Float>(0, 0, -1)
        let display = SplatLevelingMath.displayRotation(
            pitchDegrees: level.pitchDegrees, rollDegrees: level.rollDegrees, yawDegrees: level.yawDegrees,
            isFlipped: isFlipped, heading: ViewerCameraState.stableHorizontalHeading(for: sourceDir)
        )
        let fitted = ViewerCameraState(target: bounds.center, sceneRadius: bounds.radius, openingDirection: display.act(sourceDir))
        let inverse = display.inverse
        return SplatPlyViewHint(camera: ViewerOpeningCamera(
            eye: bounds.center + inverse.act(fitted.cameraPosition - bounds.center),
            forward: inverse.act(fitted.forwardDirection),
            up: inverse.act(fitted.upDirection),
            verticalFOVRadians: fitted.verticalFOV
        ))
    }

    nonisolated static func exportValidatedSplat(
        from source: URL,
        to destination: URL,
        expected: ExpectedPlyArtifactIdentity? = nil,
        destinationExpectation: UserSelectedPlyDestinationExpectation? = nil
    ) throws {
        if let expected {
            _ = try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination, expected: expected,
                destinationKind: .userSelected, destinationExpectation: destinationExpectation
            )
        } else {
            _ = try ProjectArtifactValidator.publishValidatedPly(
                from: source, to: destination,
                destinationKind: .userSelected, destinationExpectation: destinationExpectation
            )
        }
    }

    nonisolated static func expectedPlyIdentity(from evidence: ValidatedPlyArtifactEvidence) -> ExpectedPlyArtifactIdentity {
        ExpectedPlyArtifactIdentity(byteCount: evidence.byteCount, vertexCount: evidence.vertexCount, sha256: evidence.sha256)
    }

    nonisolated static func expectedPlyIdentity(from artifact: TrainingArtifact?) -> ExpectedPlyArtifactIdentity? {
        guard let artifact, let sha = artifact.outputSHA256, let bytes = artifact.outputBytes, bytes > 0, artifact.gaussianCount > 0 else {
            return nil
        }
        return ExpectedPlyArtifactIdentity(byteCount: UInt64(bytes), vertexCount: artifact.gaussianCount, sha256: sha)
    }

    nonisolated static func publicationFilename(title: String) -> String {
        var component = ""
        var separatorPending = false
        for scalar in title.precomposedStringWithCanonicalMapping.unicodeScalars {
            let isUnsafe = scalar == "/" || scalar == "\\" || scalar == ":"
            let isSpacing = CharacterSet.whitespacesAndNewlines.contains(scalar) || CharacterSet.controlCharacters.contains(scalar)
            if isUnsafe || isSpacing {
                if !component.isEmpty { separatorPending = true }
                continue
            }
            if separatorPending { component.append(" "); separatorPending = false }
            component.unicodeScalars.append(scalar)
        }
        component = component.trimmingCharacters(in: .whitespacesAndNewlines)
        while component.first == "." { component.removeFirst() }
        component = component.trimmingCharacters(in: .whitespacesAndNewlines)
        if component.isEmpty { component = "Project" }

        let suffix = ".ply"
        if component.lowercased().hasSuffix(suffix) { component.removeLast(suffix.count) }
        let maxStemBytes = 240 - suffix.utf8.count
        var bounded = ""
        for ch in component {
            let candidate = bounded + String(ch)
            guard candidate.utf8.count <= maxStemBytes else { break }
            bounded = candidate
        }
        bounded = bounded.trimmingCharacters(in: .whitespacesAndNewlines)
        return (bounded.isEmpty ? "Project" : bounded) + suffix
    }

    func makeExportRenderer() throws -> OffscreenSplatRenderer {
        try OffscreenSplatRenderer(isTrainingInFlight: { [weak self] in
            await MainActor.run { self?.isRunBackgroundable ?? false }
        })
    }

    func splatSelection(for filter: SplatFilter, in source: CurrentSplatPublicationSource, viewport: ViewportModel?) async throws -> SplatSelection {
        try source.checkSource()
        if let renderer = viewport?.renderer,
           case .gaussianSplat(let loadedURL)? = renderer.model,
           ProjectSummary.hasSameLocation(loadedURL, source.outputURL),
           let splat = renderer.modelRenderer as? SplatRenderer,
           splat.splatCount == source.expectedIdentity.vertexCount,
           DecodedSplatRegistry.shared.renderer(for: source.outputURL) === splat {
            return try await splat.selectionSource().survivors(for: filter)
        }
        return try await withExportSession(source) { session in
            try await session.selection(for: filter)
        }
    }

    func exportSplat(
        _ source: CurrentSplatPublicationSource,
        keeping selection: SplatSelection?,
        to destination: URL,
        format: ExportOptions.SplatFormat = .ply,
        selectedDestination: SelectedExportDestination? = nil,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let selected = try selectedDestination ?? SelectedExportDestination(destination)
        try source.checkDestination(selected.url)
        if format == .spz {
            if let selection, selection.count == 0 { throw ExportRequestError.nothingKept }
            let expectation = selected.expectation
            try await publishExport(to: selected) { workspace in
                let file = workspace.file(named: "splat.spz")
                _ = try SplatSpzExporter.export(
                    source: source.outputURL, to: file, keeping: selection, expected: source.expectedIdentity, progress: progress
                )
                source.viewHint?.attachToSPZ(at: file)
                return file
            } publish: { file, destination in
                try ExportFilePublisher.publish(file, to: destination, expecting: expectation)
            }
            return
        }
        guard let selection, selection.count < selection.totalCount else {
            try await exportCurrentSplat(
                source, to: destination, destinationExpectation: selected.expectation, destinationAccess: selected.access
            )
            return
        }
        guard selection.count > 0 else { throw ExportRequestError.nothingKept }
        let expectation = selected.expectation
        let viewHint = source.viewHint
        try await publishExport(to: selected) { workspace in
            let filtered = workspace.file(named: "splat.ply")
            _ = try SplatFilteredPlyExporter.export(
                source: source.outputURL, to: filtered, keeping: selection,
                expected: source.expectedIdentity, viewHint: viewHint, progress: progress
            )
            return filtered
        } publish: { filtered, destination in
            do {
                _ = try ProjectArtifactValidator.publishValidatedPly(
                    from: filtered, to: destination, destinationKind: .userSelected, destinationExpectation: expectation
                )
            } catch {
                throw Self.currentSplatExportError(for: error)
            }
        }
    }

    func exportStillImage(
        _ source: CurrentSplatPublicationSource,
        view: SplatExportView,
        size: SplatStillSize,
        transparentBackground: Bool,
        to destination: URL,
        selectedDestination: SelectedExportDestination? = nil
    ) async throws {
        let selected = try selectedDestination ?? SelectedExportDestination(destination)
        try source.checkDestination(selected.url)
        let expectation = selected.expectation
        let image = ExportImageBox(image: try await renderStillImage(
            source, view: view, size: size, transparentBackground: transparentBackground
        ))
        try await publishExport(to: selected) { workspace in
            let data = try SplatStillExporter.pngData(image.image)
            try Task.checkCancellation()
            let file = workspace.file(named: "still.png")
            try data.write(to: file, options: .withoutOverwriting)
            return file
        } publish: { file, destination in
            try ExportFilePublisher.publish(file, to: destination, expecting: expectation)
        }
    }

    func copyStillImage(_ source: CurrentSplatPublicationSource, view: SplatExportView, size: SplatStillSize, transparentBackground: Bool) async throws {
        let image = try await renderStillImage(source, view: view, size: size, transparentBackground: transparentBackground)
        try Task.checkCancellation()
        try await SplatStillExporter.copy(image)
    }

    func renderStillImage(_ source: CurrentSplatPublicationSource, view: SplatExportView, size: SplatStillSize, transparentBackground: Bool) async throws -> CGImage {
        let pixels = size.pixels(forViewPoints: view.pointSize)
        return try await withExportSession(source) { session in
            ExportImageBox(image: try await SplatStillExporter.render(
                session: session, view: view, width: pixels.width, height: pixels.height, transparentBackground: transparentBackground
            ))
        }.image
    }

    func exportVideo(
        _ source: CurrentSplatPublicationSource,
        view: SplatExportView,
        settings: SplatVideoSettings,
        to destination: URL,
        selectedDestination: SelectedExportDestination? = nil,
        progress: @escaping @Sendable (_ frame: Int, _ total: Int) -> Void = { _, _ in }
    ) async throws {
        let selected = try selectedDestination ?? SelectedExportDestination(destination)
        try source.checkDestination(selected.url)
        let expectation = selected.expectation
        let renderer = try makeExportRenderer()
        try await publishExport(to: selected) { workspace in
            let file = workspace.file(named: "video.\(settings.codec.fileExtension)")
            try await Self.withExportSession(source, renderer: renderer) { session in
                try await SplatVideoExporter.export(session: session, view: view, settings: settings, to: file, progress: progress)
            }
            return file
        } publish: { file, destination in
            try ExportFilePublisher.publish(file, to: destination, expecting: expectation)
        }
    }

    nonisolated static func exportFilename(for source: CurrentSplatPublicationSource, suffix: String, fileExtension: String) -> String {
        var stem = source.defaultFilename.lowercased().hasSuffix(".ply") ? String(source.defaultFilename.dropLast(4)) : source.defaultFilename
        if stem.lowercased().hasSuffix("." + fileExtension.lowercased()) {
            stem.removeLast(fileExtension.count + 1)
        }
        return stem + suffix + "." + fileExtension
    }

    private func withExportSession<Result: Sendable>(_ source: CurrentSplatPublicationSource, _ body: @Sendable (OffscreenSplatSession) async throws -> Result) async throws -> Result {
        try await Self.withExportSession(source, renderer: makeExportRenderer(), body)
    }

    nonisolated static func withExportSession<Result: Sendable>(
        _ source: CurrentSplatPublicationSource,
        renderer: OffscreenSplatRenderer,
        _ body: @Sendable (OffscreenSplatSession) async throws -> Result
    ) async throws -> Result {
        try source.checkSource()
        let session = try await renderer.open(url: source.outputURL, expectedSplatCount: source.expectedIdentity.vertexCount)
        do {
            try source.checkSource()
            try Task.checkCancellation()
            let result = try await body(session)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    func publishExport(
        to selected: SelectedExportDestination,
        produce: @escaping @Sendable (ExportWorkspace) async throws -> URL,
        publish: @escaping @Sendable (URL, URL) throws -> Void
    ) async throws {
        let destination = selected.url
        defer { selected.access.releaseAll() }
        let worker = Task.detached(priority: .userInitiated) {
            let workspace = try ExportWorkspace.make()
            defer { workspace.remove() }
            let file = try await produce(workspace)
            try Task.checkCancellation()
            try publish(file, destination)
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

extension SplatFilter {
    var isActive: Bool { cropBox.isEnabled || minimumOpacity > 0 || maximumCovarianceTrace.isFinite }
}
