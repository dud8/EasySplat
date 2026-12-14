import Darwin
import Foundation
import XCTest
@testable import EasySplatApp
@testable import EasySplatCore

@MainActor
final class AppModelTests: XCTestCase {
    private let standardHardware = HardwareProfile(memoryGB: 48, cpuCount: 16, gpuWorkingSetGB: 36)

    private func makeTempBase() throws -> URL {
        let raw = FileManager.default.temporaryDirectory
        let root: URL
        if let cPath = Darwin.realpath(raw.path, nil) {
            root = URL(fileURLWithPath: String(cString: cPath), isDirectory: true)
            free(cPath)
        } else {
            root = raw
        }
        let dir = root.appendingPathComponent("AppModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeModel(
        base: URL,
        hardware: HardwareProfile? = nil,
        toolchainManager: ToolchainManaging = MockToolchainManager(),
        videoInputPreflight: VideoInputPreflight? = nil,
        pipelineRunnerFactory: ((URL, PipelineRunner.PipelineConfig) -> PipelineRunning)? = nil
    ) -> AppModel {
        AppModel(
            toolchainManager: toolchainManager,
            projectBaseURL: base,
            hardwareProfile: hardware ?? standardHardware,
            videoInputPreflight: videoInputPreflight ?? passingAppVideoPreflight(),
            pipelineRunnerFactory: pipelineRunnerFactory ?? { url, config in
                MockPipelineRunner(projectURL: url, config: config)
            }
        )
    }

    private func waitForViewState(_ model: AppModel, state: AppModel.ViewState, timeout: TimeInterval = 3) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if model.viewState == state { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTFail("Timed out waiting for viewState \(state), got \(model.viewState), error: \(model.lastError ?? "none")")
    }

    private func makeFinishedProject(at base: URL, name: String) throws -> URL {
        let url = base.appendingPathComponent("\(name).easysplatproj", isDirectory: true)
        let paths = ProjectPaths(root: url)
        try paths.ensureDirectories()
        try writeMinimalAppPly(at: paths.outputSplatURL)

        var metadata = ProjectMetadata(
            title: name,
            input: .video(files: []),
            requestedRunOptions: RequestedRunOptions(capturePath: .orbit, detailProfile: .balanced),
            state: PipelineState(stage: .done, lastError: nil)
        )
        metadata.resolvedRunPlan = RunPlanResolver.resolve(
            requestedOptions: metadata.requestedRunOptions,
            input: metadata.input,
            hardware: standardHardware,
            developmentOverrides: .none
        )
        try ProjectMetadataStore.save(metadata, to: paths.metadataURL)
        let training = try makeCompletedAppTrainingArtifact(for: paths.outputSplatURL, metadata: metadata)
        try persistCompletedAppTestArtifacts(metadata: metadata, paths: paths, trainingArtifact: training)
        return url
    }

    func testHardwareDefaultsAndWorkspaceRouting() throws {
        let base = try makeTempBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let standard = makeModel(base: base, hardware: standardHardware)
        XCTAssertEqual(standard.requestedRunOptions, RequestedRunOptions())
        XCTAssertEqual(standard.requestedRunOptions.detailProfile, .balanced)

        let lowMem = makeModel(base: base, hardware: HardwareProfile(memoryGB: 8, cpuCount: 8, gpuWorkingSetGB: 6))
        XCTAssertEqual(lowMem.requestedRunOptions.detailProfile, .fast)
        XCTAssertEqual(lowMem.requestedRunOptions.resourcePolicy, .conserveMemory)

        XCTAssertEqual(WorkspaceRouter.launchRoute(hasProjects: false), .stage)
        XCTAssertEqual(WorkspaceRouter.launchRoute(hasProjects: true), .gallery)
        XCTAssertEqual(
            WorkspaceRouter.windowTitle(
                route: .gallery, viewState: .home, hasProject: false,
                hasCaptureInput: true, stageTitle: "Proj", draftTitle: "Draft"
            ),
            "EasySplat"
        )
        XCTAssertEqual(
            WorkspaceRouter.windowTitle(
                route: .stage, viewState: .home, hasProject: false,
                hasCaptureInput: true, stageTitle: "Proj", draftTitle: "Draft"
            ),
            "Draft"
        )

        standard.prepareLaunchRoute()
        XCTAssertTrue(standard.isLaunchRoutePending)
        standard.resolvePendingLaunchRoute()
        XCTAssertFalse(standard.isLaunchRoutePending)
        XCTAssertEqual(standard.workspaceRoute, .stage)

        _ = try makeFinishedProject(at: base, name: "Scene")
        standard.refreshProjectSummaries()
        XCTAssertEqual(standard.projectSummaries.count, 1)
        XCTAssertTrue(standard.showGallery())
        XCTAssertEqual(standard.workspaceRoute, .gallery)
        XCTAssertTrue(standard.beginNewSplat())
        XCTAssertEqual(standard.workspaceRoute, .stage)
        XCTAssertEqual(standard.viewState, .home)
    }

    func testInputSelectionHandlesMediaFoldersMixedOrderingAndCameraChoice() throws {
        let base = try makeTempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let mediaDir = base.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let video = mediaDir.appendingPathComponent("clip.mov")
        let photo1 = mediaDir.appendingPathComponent("a.jpg")
        let photo2 = mediaDir.appendingPathComponent("b.jpg")
        let bogus = mediaDir.appendingPathComponent("notes.txt")
        try Data("vid".utf8).write(to: video)
        try Data("jpg".utf8).write(to: photo1)
        try Data("jpg".utf8).write(to: photo2)
        try Data("txt".utf8).write(to: bogus)

        let model = makeModel(base: base)
        model.requestedRunOptions.inputOrdering = .continuous
        model.addInputs(urls: [mediaDir])

        XCTAssertEqual(
            model.pendingVideoURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath() },
            [video.standardizedFileURL.resolvingSymlinksInPath()]
        )
        XCTAssertEqual(
            model.pendingPhotoURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath() },
            [photo1, photo2].map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        )
        XCTAssertEqual(model.requestedRunOptions.inputOrdering, .automatic)
        XCTAssertNotNil(model.selectionWarning)

        let clip2 = base.appendingPathComponent("clip2.mp4")
        try Data("vid2".utf8).write(to: clip2)
        XCTAssertTrue(model.selectInputs(urls: [clip2], mode: .replace))
        XCTAssertEqual(model.pendingVideoURLs, [clip2])
        XCTAssertTrue(model.pendingPhotoURLs.isEmpty)

        for choice in CameraChoice.allCases {
            XCTAssertEqual(CameraChoice(grouping: choice.grouping, lens: choice.lens), choice)
        }
    }

    func testDatasetSelectionIsExclusiveAndResolvesWrappedParent() throws {
        let base = try makeTempBase()
        defer { try? FileManager.default.removeItem(at: base) }

        let parent = base.appendingPathComponent("ExportWrapper", isDirectory: true)
        let sparse0 = parent.appendingPathComponent("scene/sparse/0", isDirectory: true)
        let images = parent.appendingPathComponent("scene/images", isDirectory: true)
        try FileManager.default.createDirectory(at: sparse0, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try Data("c".utf8).write(to: sparse0.appendingPathComponent("cameras.bin"))
        try Data("i".utf8).write(to: sparse0.appendingPathComponent("images.bin"))
        try Data("jpg".utf8).write(to: images.appendingPathComponent("001.jpg"))

        let photo = base.appendingPathComponent("p.jpg")
        try Data("jpg".utf8).write(to: photo)

        let model = makeModel(base: base)
        model.addInputs(urls: [photo])
        XCTAssertEqual(model.pendingPhotoURLs, [photo])

        XCTAssertFalse(model.selectInputs(urls: [parent], mode: .append))
        XCTAssertEqual(model.pendingPhotoURLs, [photo])
        XCTAssertNil(model.pendingDataset)

        XCTAssertTrue(model.selectInputs(urls: [parent], mode: .replace))
        XCTAssertTrue(model.pendingPhotoURLs.isEmpty)
        XCTAssertEqual(model.pendingDataset?.kind, .colmap)
        XCTAssertEqual(model.pendingDataset?.selectedURL, parent)
        XCTAssertEqual(model.pendingDataset?.resolvedRoot, parent.appendingPathComponent("scene", isDirectory: true))
        XCTAssertEqual(model.pendingDataset?.isZip, false)

        XCTAssertFalse(model.selectInputs(urls: [photo], mode: .append))
        XCTAssertEqual(model.pendingDataset?.kind, .colmap)
    }

    func testStartProjectTransitionsToViewerAndSupportsRenameNotesAndResume() async throws {
        let base = try makeTempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let input = base.appendingPathComponent("input.mov")
        try Data("video".utf8).write(to: input)

        let model = makeModel(base: base)
        model.addInputs(urls: [input])
        model.startFromPendingSelection()
        try await waitForViewState(model, state: .viewer)

        let projectURL = try XCTUnwrap(model.currentProjectURL)
        XCTAssertFalse(model.isRunActive)
        XCTAssertNotNil(model.outputPlyURL)
        XCTAssertTrue(model.pendingVideoURLs.isEmpty)

        XCTAssertTrue(model.renameProject(at: projectURL, to: "Renamed Splat"))
        XCTAssertTrue(model.updateProjectNotes(at: projectURL, to: "Good outdoor lighting"))
        let saved = try ProjectMetadataStore.load(from: ProjectPaths(root: projectURL).metadataURL)
        XCTAssertEqual(saved.title, "Renamed Splat")
        XCTAssertEqual(saved.notes, "Good outdoor lighting")

        XCTAssertTrue(model.showGallery())
        XCTAssertEqual(model.workspaceRoute, .gallery)
        await model.projectSummaryRefreshTask?.value
        let summary = try XCTUnwrap(model.projectSummaries.first { ProjectSummary.hasSameLocation($0.url, projectURL) })
        XCTAssertEqual(summary.status, .ready)
        XCTAssertTrue(model.openProject(summary))
        try await waitForViewState(model, state: .viewer)
        XCTAssertEqual(model.workspaceRoute, .stage)
    }

    func testCancelWithDeleteTrashesProjectAndToolchainFailurePresentsError() async throws {
        let base = try makeTempBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let input = base.appendingPathComponent("input.mov")
        try Data("video".utf8).write(to: input)

        var trashed: [URL] = []
        let activeModel = AppModel(
            toolchainManager: MockToolchainManager(),
            projectBaseURL: base,
            hardwareProfile: standardHardware,
            videoInputPreflight: passingAppVideoPreflight(),
            pipelineRunnerFactory: { _, _ in BlockingPipelineRunner() },
            projectTrashHandler: { url in
                trashed.append(url)
                try FileManager.default.removeItem(at: url)
            }
        )

        activeModel.addInputs(urls: [input])
        activeModel.startFromPendingSelection()
        let deadline = Date().addingTimeInterval(3)
        while (activeModel.currentProjectURL == nil || activeModel.stage == nil), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let projectURL = try XCTUnwrap(activeModel.currentProjectURL)

        activeModel.cancelCurrentProject(deleteProject: true)
        try await waitForViewState(activeModel, state: .home)
        XCTAssertEqual(trashed, [projectURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectURL.path))

        let failingBase = base.appendingPathComponent("failing-library", isDirectory: true)
        try FileManager.default.createDirectory(at: failingBase, withIntermediateDirectories: true)
        let failingModel = makeModel(
            base: failingBase,
            toolchainManager: FailingToolchainManager(message: "Toolchain missing")
        )
        failingModel.addInputs(urls: [input])
        failingModel.startFromPendingSelection()
        try await waitForViewState(failingModel, state: .processing)
        let failDeadline = Date().addingTimeInterval(2)
        while failingModel.lastError == nil, Date() < failDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(failingModel.lastError, "Couldn’t prepare the required tools.")
        XCTAssertTrue(failingModel.errorDetails?.contains("Toolchain missing") == true)
        XCTAssertFalse(failingModel.isRunActive)
    }
}
