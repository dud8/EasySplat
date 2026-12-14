import EasySplatCore
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selection: Set<CaptureItem>
    @FocusState private var isChooseFocused: Bool

    init(selection: Binding<Set<CaptureItem>> = .constant([])) {
        _selection = selection
    }

    private var hasInput: Bool {
        model.hasPendingInputs
    }

    var body: some View {
        stage
            .background(Theme.Stage.table.ignoresSafeArea())
            .defaultFocus($isChooseFocused, true)
            .toolbar { captureToolbar }
    }

    @ViewBuilder
    private var stage: some View {
        if hasInput {
            CaptureWall(
                items: model.stagedCaptureWallItems,
                store: model.captureWall,
                editing: model.stagedCaptureWallEditing,
                selection: $selection
            )
        } else {
            DropZoneView(
                title: "Drop photos or a video",
                warning: model.selectionWarning,
                onChoose: { model.inputImporter.present(.append) },
                onDropBatch: { model.addDroppedInputs($0) },
                chooseFocus: $isChooseFocused
            )
        }
    }

    @ToolbarContentBuilder
    private var captureToolbar: some ToolbarContent {
        if hasInput {
            ToolbarItem(placement: .automatic) {
                Button {
                    model.inputImporter.present(.append)
                } label: {
                    Label("Add Photos or Videos", systemImage: "photo.badge.plus")
                }
                .help("Add Photos or Videos (⇧⌘O)")
                .accessibilityIdentifier("home.addInput")
            }
            ToolbarTrailingMargin()
        }
    }

    nonisolated static func datasetImageDirectories(_ dataset: PendingDataset) -> [URL]? {
        guard !dataset.isZip else { return nil }
        let root = dataset.resolvedRoot
        let subpaths: [String]
        switch dataset.kind {
        case .polycam: subpaths = ["keyframes/corrected_images", "keyframes/images"]
        case .colmap, .nerfstudio: subpaths = ["images"]
        }
        return subpaths.map { root.appendingPathComponent($0, isDirectory: true) } + [root]
    }

    nonisolated static func supportedDetailProfiles(memoryGB: Double) -> [DetailProfile] {
        [DetailProfile.fast, .balanced, .highDetail].filter {
            $0 == .fast || RunPlanResolver.supports(detail: $0, memoryGB: memoryGB)
        }
    }

    nonisolated static func maximumPerformanceIsAvailable(memoryGB: Double) -> Bool {
        RunPlanResolver.supports(resourcePolicy: .maximumPerformance, memoryGB: memoryGB)
    }

    nonisolated static func resourceUseHelp(memoryGB: Double) -> String? {
        guard !maximumPerformanceIsAvailable(memoryGB: memoryGB) else { return nil }
        return "Maximum performance needs more than 16 GB of memory."
    }

    nonisolated static func detailAvailabilityHelp(memoryGB: Double) -> String? {
        if !RunPlanResolver.supports(detail: .balanced, memoryGB: memoryGB) {
            return "Standard and High need more than 8 GB of memory."
        }
        if !RunPlanResolver.supports(detail: .highDetail, memoryGB: memoryGB) {
            return "High needs at least 24 GB of memory."
        }
        return nil
    }

    nonisolated static func optionsSummary(
        options: RequestedRunOptions,
        isDataset: Bool,
        hasPhotos: Bool,
        defaultResourcePolicy: ResourcePolicy = .automatic
    ) -> String? {
        let sections = visibleOptionSections(forDataset: isDataset, hasPhotos: hasPhotos)
        var parts: [String] = []
        if sections.capturePath, options.capturePath != .automatic {
            parts.append(RunOptionLabels.capturePathLabel(options.capturePath))
        }
        if sections.camera {
            parts += cameraSummary(grouping: options.cameraGrouping, lens: options.lensProjection)
        }
        if sections.photos, options.photoSelection == .useAllValidPhotos {
            parts.append(RunOptionLabels.photoLabel(.useAllValidPhotos))
        }
        if !isDataset, options.inputOrdering != .automatic {
            parts.append(RunOptionLabels.orderLabel(options.inputOrdering))
        }
        if options.resourcePolicy != defaultResourcePolicy {
            parts.append(performanceSummary(options.resourcePolicy))
        }
        return parts.isEmpty ? nil : parts.map(RunOptionLabels.menuTitle).joined(separator: ", ")
    }

    private nonisolated static func cameraSummary(grouping: CameraGrouping, lens: LensProjection) -> [String] {
        let choice = CameraChoice(grouping: grouping, lens: lens)
        if choice.names(grouping: grouping, lens: lens) {
            return choice == .automatic ? [] : [choice.title]
        }
        var parts: [String] = []
        if grouping != .automatic { parts.append(RunOptionLabels.cameraLabel(grouping)) }
        if lens != .automatic { parts.append(RunOptionLabels.lensLabel(lens)) }
        return parts
    }

    nonisolated static func automaticOptions(
        keeping options: RequestedRunOptions,
        resourcePolicy: ResourcePolicy = .automatic
    ) -> RequestedRunOptions {
        var reset = options
        reset.capturePath = .automatic
        reset.cameraGrouping = .automatic
        reset.lensProjection = .automatic
        reset.inputOrdering = .automatic
        reset.resourcePolicy = resourcePolicy
        reset.photoSelection = .automatic
        return reset
    }

    struct VisibleOptionSections: Equatable {
        var capturePath: Bool
        var camera: Bool
        var photos: Bool
    }

    nonisolated static func visibleOptionSections(forDataset: Bool, hasPhotos: Bool) -> VisibleOptionSections {
        VisibleOptionSections(
            capturePath: !forDataset,
            camera: !forDataset,
            photos: !forDataset && hasPhotos
        )
    }

    private nonisolated static func performanceSummary(_ value: ResourcePolicy) -> String {
        value == .automatic ? "Automatic performance" : RunOptionLabels.resourceLabel(value)
    }
}

struct CaptureStageBar: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selection: Set<CaptureItem>
    @State private var showLowDiskWarning = false
    @State private var lowDiskWarningMessage = ""

    private var canCreateSplat: Bool {
        model.pendingDataset != nil || !model.pendingVideoURLs.isEmpty
            || model.pendingPhotoURLs.count >= RunPlanResolver.minimumReconstructionImageCount
    }

    var body: some View {
        CaptureBar(
            items: model.stagedCaptureWallItems,
            selectedCount: selection.count,
            canCreate: canCreateSplat,
            onCreate: start
        )
        .alert("Low disk space", isPresented: $showLowDiskWarning) {
            Button("Create Anyway") {
                createSplat(timingBoundary: nil)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(lowDiskWarningMessage)
        }
    }

    private func start() {
        let timingBoundary = RunTimingBoundary.capture()
        if let freeBytes = model.freeDiskSpaceBytes(), freeBytes < AppModel.recommendedFreeSpaceBytes {
            lowDiskWarningMessage = Self.lowDiskMessage(available: freeBytes)
            showLowDiskWarning = true
        } else {
            createSplat(timingBoundary: timingBoundary)
        }
    }

    private func createSplat(timingBoundary: RunTimingBoundary?) {
        model.captureWall.freeze()
        model.startFromPendingSelection(timingBoundary: timingBoundary)
        if !model.isRunActive { model.captureWall.thaw() }
    }

    private static func lowDiskMessage(available: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        let recommended = formatter.string(fromByteCount: AppModel.recommendedFreeSpaceBytes)
        let free = formatter.string(fromByteCount: available)
        return "\(free) free of the \(recommended) recommended."
    }
}
