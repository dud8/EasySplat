import EasySplatCore
import SwiftUI

struct CaptureBar: View {
    @EnvironmentObject private var model: AppModel
    let items: CaptureWallItems
    let selectedCount: Int
    let canCreate: Bool
    var isStarting = false
    let onCreate: () -> Void

    var body: some View {
        HStack(spacing: Theme.StageBar.spacing) {
            summary
            CaptureOptionsButton()
            Spacer(minLength: Theme.StageBar.spacing)
            HStack(spacing: Theme.Spacing.large) {
                detailPicker
                createButton
            }
        }
        .padding(.horizontal, Theme.StageBar.horizontalInset)
        .frame(maxWidth: .infinity)
        .frame(height: Theme.StageBar.height)
        .background(Theme.StageBar.background)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
    }

    private var summary: some View {
        HStack(spacing: Theme.StageBar.spacing) {
            if let summary = CaptureWall.summary(items, selected: selectedCount) {
                Text(summary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("home.summary")
            }
            if let warning = model.selectionWarning {
                SelectionWarning(message: warning, compact: true)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(warning)
            }
        }
    }

    private var detailPicker: some View {
        let memory = model.hardwareProfile.memoryGB
        let supported = HomeView.supportedDetailProfiles(memoryGB: memory)
        let estimates = self.estimates(for: supported)
        return Picker("Quality", selection: $model.requestedRunOptions.detailProfile) {
            ForEach(supported, id: \.self) { level in
                Text(Self.detailTitle(level, estimate: estimates[level])).tag(level)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .disabled(supported.count < 2)
        .help(HomeView.detailAvailabilityHelp(memoryGB: memory) ?? "")
        .accessibilityHint(HomeView.detailAvailabilityHelp(memoryGB: memory) ?? "")
        .accessibilityLabel("Quality")
        .accessibilityIdentifier("home.detail")
    }

    private var createButton: some View {
        Button(Self.createTitle, action: onCreate)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(
                !canCreate || isStarting || model.isScanningInputs || !model.canStartRun
                    || model.stagedTrimRefusal != nil
            )
            .help(Self.createHelp(canCreate: canCreate, refusal: model.runStartRefusal ?? model.stagedTrimRefusal))
            .fixedSize()
            .accessibilityIdentifier("home.start")
    }

    private func estimates(for levels: [DetailProfile]) -> [DetailProfile: TimeInterval] {
        guard canCreate, model.pendingDataset == nil, let input = model.buildInputSpec() else { return [:] }
        var estimates: [DetailProfile: TimeInterval] = [:]
        for level in levels {
            var options = model.requestedRunOptions
            options.detailProfile = level
            if let prediction = RunDurationPredictor.predict(options: options, input: input, from: model.projectSummaries) {
                estimates[level] = prediction.seconds
            }
        }
        return estimates
    }

    nonisolated static let createTitle = "Create Splat"

    nonisolated static func createHelp(canCreate: Bool, refusal: String?) -> String {
        if let refusal { return refusal }
        guard canCreate else {
            return "Add at least \(RunPlanResolver.minimumReconstructionImageCount) photos or a video."
        }
        return ""
    }

    nonisolated static func detailTitle(_ level: DetailProfile, estimate: TimeInterval?) -> String {
        let name = RunOptionLabels.detailLabel(level)
        guard let estimate else { return name }
        return "\(name), \(spokenDuration(estimate))"
    }

    nonisolated static func spokenDuration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "under a minute" }
        return "about \(RunStatus.spoken(minutes: minutes))"
    }
}
