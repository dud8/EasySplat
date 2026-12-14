import EasySplatCore
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selection: Set<CaptureItem>
    @FocusState private var isChooseFocused: Bool
    @State private var showScanProgress = false

    init(selection: Binding<Set<CaptureItem>> = .constant([])) {
        _selection = selection
    }

    private var hasInput: Bool {
        model.hasPendingInputs
    }

    private var isShowingScanProgress: Bool {
        showScanProgress && model.isScanningInputs
    }

    var body: some View {
        stage
            .overlay {
                if isShowingScanProgress {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Adding photos")
                }
            }
            .background(Theme.Stage.table.ignoresSafeArea())
            .defaultFocus($isChooseFocused, true)
            .toolbar { captureToolbar }
            .task(id: model.isScanningInputs) {
                // a quick read never flashes the indicator
                showScanProgress = false
                guard model.isScanningInputs else { return }
                do { try await Task.sleep(for: .seconds(Theme.Motion.dissolveDuration)) } catch { return }
                showScanProgress = true
            }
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
                onDropBatch: model.captureDropHandler,
                chooseFocus: $isChooseFocused
            )
            .opacity(isShowingScanProgress ? 0 : 1)
            .disabled(isShowingScanProgress)
            .accessibilityHidden(isShowingScanProgress)
        }
    }

    @ToolbarContentBuilder
    private var captureToolbar: some ToolbarContent {
        if hasInput, model.pendingDataset == nil {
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
    private enum StartState {
        case idle
        case checkingSpace
        case confirmingLowDisk(draftID: UUID, message: String)

        var isCheckingSpace: Bool {
            if case .checkingSpace = self { return true }
            return false
        }
        var lowDiskMessage: String? {
            if case .confirmingLowDisk(_, let message) = self { return message }
            return nil
        }
    }

    @EnvironmentObject private var model: AppModel
    @Binding var selection: Set<CaptureItem>
    @State private var startState: StartState = .idle

    private var lowDiskPresented: Binding<Bool> {
        Binding(
            get: { if case .confirmingLowDisk = startState { return true }; return false },
            set: { if !$0, case .confirmingLowDisk = startState { startState = .idle } }
        )
    }

    private var canCreateSplat: Bool {
        model.pendingDataset != nil || !model.pendingVideoURLs.isEmpty
            || model.pendingPhotoURLs.count >= RunPlanResolver.minimumReconstructionImageCount
    }

    var body: some View {
        CaptureBar(
            items: model.stagedCaptureWallItems,
            selectedCount: selection.count,
            canCreate: canCreateSplat,
            isStarting: startState.isCheckingSpace,
            onCreate: start
        )
        .alert("Low disk space", isPresented: lowDiskPresented) {
            Button("Create Anyway") {
                guard case .confirmingLowDisk(let draftID, _) = startState else { return }
                startState = .idle
                guard model.workspaceRoute == .stage,
                      model.viewState == .home,
                      model.draftID == draftID,
                      canCreateSplat,
                      model.canStartRun,
                      !model.isScanningInputs else { return }
                createSplat(timingBoundary: nil)
            }
            Button("Cancel", role: .cancel) {
                startState = .idle
            }
        } message: {
            Text(startState.lowDiskMessage ?? "")
        }
    }

    private func start() {
        guard case .idle = startState else { return }
        let timingBoundary = RunTimingBoundary.capture()
        let base = model.projectBaseDirectory()
        let draftID = model.draftID
        startState = .checkingSpace
        // purgeable space can take a while to compute on a nearly full disk
        Task {
            let freeBytes = await Task.detached(priority: .userInitiated) {
                try? ProjectPaths.availableCapacity(at: base)
            }.value
            guard model.workspaceRoute == .stage,
                  model.viewState == .home,
                  model.draftID == draftID,
                  canCreateSplat,
                  model.canStartRun,
                  !model.isScanningInputs else {
                startState = .idle
                return
            }
            if let freeBytes, freeBytes < AppModel.recommendedFreeSpaceBytes {
                startState = .confirmingLowDisk(draftID: draftID, message: Self.lowDiskMessage(available: freeBytes))
            } else {
                startState = .idle
                createSplat(timingBoundary: timingBoundary)
            }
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
