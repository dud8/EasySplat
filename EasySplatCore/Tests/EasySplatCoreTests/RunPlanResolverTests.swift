import Foundation
import XCTest
@testable import EasySplatCore

final class RunPlanResolverTests: XCTestCase {
    private func hardware(memoryGB: Double = 48, cpuCount: Int = 16) -> HardwareProfile {
        HardwareProfile(memoryGB: memoryGB, cpuCount: cpuCount, gpuWorkingSetGB: memoryGB * 0.75)
    }

    func testHardwareValidationAndSupportBoundaries() {
        XCTAssertFalse(RunPlanResolver.supports(detail: .balanced, memoryGB: 8))
        XCTAssertTrue(RunPlanResolver.supports(detail: .fast, memoryGB: 8))
        XCTAssertTrue(RunPlanResolver.supports(detail: .balanced, memoryGB: 16))
        XCTAssertFalse(RunPlanResolver.supports(detail: .highDetail, memoryGB: 16))
        XCTAssertTrue(RunPlanResolver.supports(detail: .highDetail, memoryGB: 24))

        XCTAssertFalse(RunPlanResolver.supports(resourcePolicy: .maximumPerformance, memoryGB: 16))
        XCTAssertTrue(RunPlanResolver.supports(resourcePolicy: .maximumPerformance, memoryGB: 24))

        XCTAssertThrowsError(
            try RunPlanResolver.validate(
                requestedOptions: RequestedRunOptions(detailProfile: .balanced),
                input: .video(files: ["/tmp/a.mov"]),
                hardware: hardware(memoryGB: 8, cpuCount: 8)
            )
        ) { XCTAssertEqual($0 as? RunPlanResolver.ValidationError, .fastDetailRequired) }

        XCTAssertThrowsError(
            try RunPlanResolver.validate(
                requestedOptions: RequestedRunOptions(detailProfile: .highDetail),
                input: .video(files: ["/tmp/a.mov"]),
                hardware: hardware(memoryGB: 16, cpuCount: 10)
            )
        ) { XCTAssertEqual($0 as? RunPlanResolver.ValidationError, .highDetailRequiresMoreMemory) }

        XCTAssertThrowsError(
            try RunPlanResolver.validate(
                requestedOptions: RequestedRunOptions(inputOrdering: .continuous),
                input: .mixed(videos: ["/tmp/a.mov"], photosFolder: "/tmp/photos"),
                hardware: hardware()
            )
        ) { XCTAssertEqual($0 as? RunPlanResolver.ValidationError, .continuousMixedInputUnsupported) }
    }

    func testGeometryWorkerAndRetrievalBudgetsScaleWithHardwareAndPolicy() {
        let constrained = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(detailProfile: .balanced, resourcePolicy: .conserveMemory),
            input: .video(files: ["/tmp/clip.mov"]),
            hardware: hardware(memoryGB: 48, cpuCount: 16),
            developmentOverrides: .none
        )
        XCTAssertEqual(constrained.geometryWorkerBudget.featureExtractionWorkers, 4)
        XCTAssertEqual(constrained.geometryWorkerBudget.coupledMatchingWorkers, 4)
        XCTAssertEqual(constrained.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks, 2)

        let auto48 = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(detailProfile: .balanced, resourcePolicy: .automatic),
            input: .video(files: ["/tmp/clip.mov"]),
            hardware: hardware(memoryGB: 48, cpuCount: 16),
            developmentOverrides: .none
        )
        XCTAssertEqual(auto48.geometryWorkerBudget.featureExtractionWorkers, 12)
        XCTAssertEqual(auto48.geometryWorkerBudget.coupledMatchingWorkers, 8)
        XCTAssertEqual(auto48.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks, 4)

        let maxPerf = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(detailProfile: .balanced, resourcePolicy: .maximumPerformance),
            input: .video(files: ["/tmp/clip.mov"]),
            hardware: hardware(memoryGB: 48, cpuCount: 16),
            developmentOverrides: .none
        )
        XCTAssertEqual(maxPerf.geometryWorkerBudget.featureExtractionWorkers, 16)
        XCTAssertGreaterThanOrEqual(
            maxPerf.geometryWorkerBudget.retrievalMemoryBudgetBytes,
            ColmapVocabularyRetrievalOptions.minimumMemoryBudgetBytes
        )
        XCTAssertLessThanOrEqual(
            maxPerf.geometryWorkerBudget.retrievalMemoryBudgetBytes,
            ColmapVocabularyRetrievalOptions.maximumMemoryBudgetBytes
        )

        let photoPlan = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(),
            input: .photos(folder: "/tmp/photos"),
            hardware: hardware(memoryGB: 48, cpuCount: 16),
            developmentOverrides: .none
        )
        XCTAssertEqual(photoPlan.geometryWorkerBudget.maximumConcurrentVideoSourceAnalysisTasks, 1)
        XCTAssertEqual(photoPlan.geometryBackend, .colmap)
    }

    func testInputTopologyAndOrderingResolveDistinctPairingAndCrossClipPolicies() {
        let singleVideo = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(capturePath: .automatic, inputOrdering: .automatic),
            input: .video(files: ["/tmp/a.mov"]),
            hardware: hardware(),
            developmentOverrides: .none
        )
        XCTAssertEqual(singleVideo.inputOrdering, .continuous)
        XCTAssertEqual(singleVideo.pairingPolicy, .orderedContinuous)
        XCTAssertFalse(singleVideo.requiresCrossClipRetrieval)
        XCTAssertEqual(singleVideo.cameraGrouping, .sameCameraAndLens)

        let multiAuto = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(inputOrdering: .automatic),
            input: .video(files: ["/tmp/a.mov", "/tmp/b.mov"]),
            hardware: hardware(),
            developmentOverrides: .none
        )
        XCTAssertEqual(multiAuto.inputOrdering, .unordered)
        XCTAssertEqual(multiAuto.pairingPolicy, .segmentedMixed)
        XCTAssertTrue(multiAuto.requiresCrossClipRetrieval)
        XCTAssertEqual(multiAuto.cameraGrouping, .mixedCamerasOrLenses)

        let multiUnordered = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(inputOrdering: .unordered),
            input: .video(files: ["/tmp/a.mov", "/tmp/b.mov"]),
            hardware: hardware(),
            developmentOverrides: .none
        )
        XCTAssertEqual(multiUnordered.pairingPolicy, .unorderedRetrieval)
        XCTAssertFalse(multiUnordered.requiresCrossClipRetrieval)

        let dataset = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(capturePath: .orbit, photoSelection: .automatic),
            input: .dataset(kind: .colmap, imagesFolder: "Originals/Photos"),
            hardware: hardware(),
            developmentOverrides: .none,
            datasetImport: RunPlanResolver.DatasetImportContext(route: .seedTriangulate, imageCount: 12, maximumImagePixelDimension: 4000)
        )
        XCTAssertEqual(dataset.geometryBackend, .importedPoses)
        XCTAssertEqual(dataset.datasetGeometryRoute, .seedTriangulate)
        XCTAssertEqual(dataset.photoSelection, .useAllValidPhotos)
        XCTAssertEqual(dataset.keyframeBudget, 12)
        XCTAssertGreaterThanOrEqual(dataset.maximumImageDimension, 4000)
    }

    func testPhotoSelectionValidationEnforcesMinimumAndMixedVideoReserve() throws {
        let photoInput = InputSpec.photos(folder: "/tmp/photos")
        let mixedInput = InputSpec.mixed(videos: ["/tmp/a.mov"], photosFolder: "/tmp/photos")
        let photoPlan = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(photoSelection: .useAllValidPhotos),
            input: photoInput,
            hardware: hardware(),
            developmentOverrides: .none
        )
        let mixedPlan = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(photoSelection: .useAllValidPhotos),
            input: mixedInput,
            hardware: hardware(),
            developmentOverrides: .none
        )

        XCTAssertThrowsError(try RunPlanResolver.validatePhotoSelection(validPhotoCount: 0, resolvedPlan: photoPlan, input: photoInput)) {
            XCTAssertEqual($0 as? RunPlanResolver.ValidationError, .noValidPhotos)
        }
        XCTAssertThrowsError(try RunPlanResolver.validatePhotoSelection(validPhotoCount: 2, resolvedPlan: photoPlan, input: photoInput)) {
            XCTAssertEqual($0 as? RunPlanResolver.ValidationError, .insufficientValidPhotos(actual: 2, minimum: 3))
        }
        XCTAssertNoThrow(try RunPlanResolver.validatePhotoSelection(validPhotoCount: 0, resolvedPlan: mixedPlan, input: mixedInput))

        let maxPhotos = try XCTUnwrap(RunPlanResolver.maximumValidPhotoCount(for: mixedPlan, input: mixedInput))
        let reserved = RunPlanResolver.minimumReservedVideoFrameCount(keyframeBudget: mixedPlan.keyframeBudget, videoCount: 1)
        XCTAssertEqual(maxPhotos, mixedPlan.keyframeBudget - reserved)
        XCTAssertThrowsError(
            try RunPlanResolver.validatePhotoSelection(validPhotoCount: maxPhotos + 1, resolvedPlan: mixedPlan, input: mixedInput)
        ) {
            XCTAssertEqual($0 as? RunPlanResolver.ValidationError, .photoSelectionExceedsSafeLimit(selected: maxPhotos + 1, maximum: maxPhotos))
        }
    }

    func testSafeResumeStagePreservesUnchangedPrefixesAndInvalidatesChangedStages() {
        let videoInput = InputSpec.video(files: ["/tmp/a.mov"])
        let basePlan = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(detailProfile: .balanced, resourcePolicy: .automatic),
            input: videoInput,
            hardware: hardware(memoryGB: 48, cpuCount: 16),
            developmentOverrides: .none
        )
        let retryPlan = RunPlanResolver.resolve(
            requestedOptions: RequestedRunOptions(detailProfile: .balanced, resourcePolicy: .automatic),
            input: videoInput,
            hardware: hardware(memoryGB: 48, cpuCount: 16),
            developmentOverrides: .none,
            trainingMemoryRetryBudgetBytes: basePlan.trainerMemoryBudgetBytes + 1_024
        )
        XCTAssertEqual(
            RunPlanResolver.safeResumeStage(.sfmMapping, input: videoInput, previousPlan: basePlan, currentPlan: retryPlan),
            .sfmMapping
        )

        var framePlan = basePlan
        framePlan.keyframeBudget += 10
        XCTAssertEqual(
            RunPlanResolver.safeResumeStage(.trainSplat, input: videoInput, previousPlan: basePlan, currentPlan: framePlan),
            .importInput
        )

        var matchingPlan = basePlan
        matchingPlan.runSeed += 1
        XCTAssertEqual(
            RunPlanResolver.safeResumeStage(.trainSplat, input: videoInput, previousPlan: basePlan, currentPlan: matchingPlan),
            .sfmFeatures
        )
    }
}
