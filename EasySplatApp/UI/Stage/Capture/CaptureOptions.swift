import EasySplatCore
import SwiftUI

struct CaptureOptionsButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let summary = model.stagedOptionsSummary
        if model.pendingDataset == nil || summary != nil {
            menu(summary: summary)
        }
    }

    private func menu(summary: String?) -> some View {
        Menu {
            CaptureOptionsMenuItems()
        } label: {
            Text(summary ?? "Options")
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .layoutPriority(-1)
        .help(summary ?? "")
        .accessibilityLabel("Options")
        .accessibilityValue(summary ?? "Automatic")
        .accessibilityIdentifier("home.options")
    }
}

private struct CaptureOptionsMenuItems: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let sections = HomeView.visibleOptionSections(
            forDataset: model.pendingDataset != nil,
            hasPhotos: !model.pendingPhotoURLs.isEmpty
        )
        if sections.capturePath {
            Picker("Capture", selection: $model.requestedRunOptions.capturePath) {
                ForEach([CapturePath.automatic, .orbit, .walkthrough, .largeArea], id: \.self) { path in
                    Text(RunOptionLabels.menuTitle(RunOptionLabels.capturePathLabel(path))).tag(path)
                }
            }
            .pickerStyle(.inline)
            .accessibilityIdentifier("home.capturePath")
        }
        if sections.camera {
            Picker("Camera", selection: $model.cameraChoice) {
                ForEach(CameraChoice.allCases, id: \.self) { choice in
                    Text(RunOptionLabels.menuTitle(choice.title)).tag(choice)
                }
            }
            .pickerStyle(.inline)
            .accessibilityIdentifier("home.camera")
        }
        if sections.photos {
            Picker("Photos", selection: $model.requestedRunOptions.photoSelection) {
                ForEach([PhotoSelection.automatic, .useAllValidPhotos], id: \.self) { selection in
                    Text(RunOptionLabels.menuTitle(RunOptionLabels.photoLabel(selection))).tag(selection)
                }
            }
            .pickerStyle(.inline)
            .accessibilityIdentifier("home.photos")
        }
        let recovered = recoveredChoices
        if !recovered.isEmpty {
            Divider()
            ForEach(recovered, id: \.self) { Text($0) }
                .disabled(true)
        }
        if model.stagedOptionsSummary != nil {
            Divider()
            Button("Reset to Automatic", action: model.resetCaptureOptions)
                .accessibilityIdentifier("capture.resetOptions")
        }
    }

    private var recoveredChoices: [String] {
        var choices: [String] = []
        if model.pendingDataset == nil, model.requestedRunOptions.inputOrdering != .automatic {
            choices.append("Order: " + RunOptionLabels.menuTitle(RunOptionLabels.orderLabel(model.requestedRunOptions.inputOrdering)))
        }
        if model.requestedRunOptions.resourcePolicy != model.defaultResourcePolicy {
            choices.append("Performance: " + RunOptionLabels.menuTitle(RunOptionLabels.resourceLabel(model.requestedRunOptions.resourcePolicy)))
        }
        return choices
    }
}
