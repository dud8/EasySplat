import SwiftUI

struct StraightenInspectorSection: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var controls: ResultStageControls

    var body: some View {
        let canLevel = controls.scene?.canEditCleanup == true
        if canLevel || model.resultAllowsUprightFlip {
            InspectorSection("Straighten") {
                if canLevel {
                    AutoLevelButton(controls: controls)
                }
                if model.resultAllowsUprightFlip {
                    flipRow
                }
                LevelingInspectorRows(controls: controls)
                if let scene = controls.scene, canLevel {
                    let controls = controls
                    HStack(spacing: Theme.Spacing.small) {
                        if scene.isEditingRotation {
                            Button("Keep") { controls.finishRotationEditing(keeping: true) }
                                .accessibilityIdentifier("result.rotationDone")
                            Button("Reset") { controls.resetLevel() }
                                .disabled(scene.effectiveLevel == scene.levelingBaseline)
                        } else {
                            Button("Rotate") { controls.toggleRotationEditing() }
                                .accessibilityIdentifier("result.editRotation")
                            if scene.effectiveLevel != scene.levelingBaseline {
                                Button("Reset") { controls.resetLevel() }
                                    .transition(.opacity)
                            }
                        }
                    }
                    .animation(Theme.Motion.dissolve, value: scene.effectiveLevel != scene.levelingBaseline)
                }
            }
            .accessibilityIdentifier("result.straighten")
        }
    }

    private var flipRow: some View {
        let controls = controls
        let model = model
        return InspectorRow.control("Flip upright") {
            Toggle("Flip upright", isOn: Binding(
                get: { model.currentViewerPreferences.isUprightFlipActive },
                set: { controls.setUprightFlip($0, model: model) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
        }
    }
}

private struct AutoLevelButton: View {
    @ObservedObject var controls: ResultStageControls

    var body: some View {
        let controls = controls
        Button(controls.autoLevelNote ?? "Auto-Level") {
            controls.autoLevel()
        }
        .disabled(controls.scene?.splatSpaceCameras.isEmpty != false)
        .accessibilityIdentifier("result.autoLevel")
    }
}
