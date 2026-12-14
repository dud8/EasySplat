import SwiftUI

struct ResultInspector: View {
    let controls: ResultStageControls

    var body: some View {
        InspectorColumn(identifier: "result.inspectorContent") {
            ResultInspectorSections(controls: controls)
        }
    }
}

struct ResultInspectorSections: View {
    let controls: ResultStageControls

    var body: some View {
        CropInspectorSection(controls: controls)
        CleanInspectorSection(controls: controls)
        StraightenInspectorSection(controls: controls)
        OpeningViewInspectorSection(controls: controls)
    }
}
