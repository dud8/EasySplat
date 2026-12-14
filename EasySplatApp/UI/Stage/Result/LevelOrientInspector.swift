import SwiftUI

// reads the two model values once, so a pipeline event elsewhere does not rebuild the section
struct StraightenInspectorSection: View {
    @EnvironmentObject private var model: AppModel
    let controls: ResultStageControls

    var body: some View {
        if let scene = controls.scene {
            StraightenInspectorContent(
                controls: controls,
                scene: scene,
                model: model,
                allowsUprightFlip: model.resultAllowsUprightFlip,
                isUprightFlipActive: model.currentViewerPreferences.isUprightFlipActive
            )
        }
    }
}

private struct StraightenInspectorContent: View {
    let controls: ResultStageControls
    @ObservedObject var scene: StageScene
    let model: AppModel
    let allowsUprightFlip: Bool
    let isUprightFlipActive: Bool

    var body: some View {
        let canLevel = scene.canEditCleanup
        if canLevel || allowsUprightFlip {
            InspectorSection("Straighten") {
                if canLevel {
                    AutoLevelButton(controls: controls, scene: scene)
                }
                if allowsUprightFlip {
                    flipRow
                }
                LevelingInspectorRows(controls: controls, scene: scene)
                if canLevel {
                    let controls = controls
                    HStack(spacing: Theme.Spacing.small) {
                        if scene.isEditingRotation {
                            Button("Keep") { controls.finishRotationEditing(keeping: true) }
                                .accessibilityIdentifier("result.rotationDone")
                            Button("Reset") { controls.resetLevel() }
                                .disabled(scene.effectiveLevel == scene.levelingBaseline)
                        } else {
                            Button("Rotate") { controls.toggleRotationEditing() }
                                .disabled(scene.isEditingCrop && scene.shownSplatCount == 0)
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
        let isActive = isUprightFlipActive
        return InspectorRow.control("Flip upright") {
            Toggle("Flip upright", isOn: Binding(
                get: { isActive },
                set: { controls.setUprightFlip($0, model: model) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
        }
    }
}

private struct AutoLevelButton: View {
    @ObservedObject var controls: ResultStageControls
    @ObservedObject var scene: StageScene

    var body: some View {
        let controls = controls
        Button(controls.autoLevelNote ?? "Auto-Level") {
            controls.autoLevel()
        }
        .disabled(scene.splatSpaceCameras.isEmpty)
        .accessibilityIdentifier("result.autoLevel")
    }
}
