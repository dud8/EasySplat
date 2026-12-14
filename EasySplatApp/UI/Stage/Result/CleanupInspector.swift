import SwiftUI

// each section observes the scene itself; the controls carry the actions
struct CropInspectorSection: View {
    let controls: ResultStageControls

    var body: some View {
        if let scene = controls.scene {
            CropInspectorContent(controls: controls, scene: scene)
        }
    }
}

private struct CropInspectorContent: View {
    let controls: ResultStageControls
    @ObservedObject var scene: StageScene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if scene.canEditCleanup {
            let controls = controls
            InspectorSection("Crop") {
                MotionMirror(
                    value: scene.isEditingCrop,
                    animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)
                ) { editing in
                    if editing, let region = scene.displayedCrop {
                        VStack(alignment: .leading, spacing: Theme.Inspector.rowSpacing) {
                            Picker("Shape", selection: Binding(
                                get: { SplatCropShape(region.shape) },
                                set: {
                                    controls.commitFocusedFields()
                                    controls.scene?.chooseCropShape($0)
                                }
                            )) {
                                ForEach(SplatCropShape.allCases, id: \.self) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .fixedSize()
                            .accessibilityLabel("Crop shape")
                            InspectorRow.control("Edge") {
                                Picker("Edge", selection: Binding(
                                    get: { SplatCropEdge(softness: region.edgeSoftness) },
                                    set: {
                                        controls.commitFocusedFields()
                                        controls.scene?.chooseCropEdge($0)
                                    }
                                )) {
                                    ForEach(SplatCropEdge.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                                .fixedSize()
                                .accessibilityIdentifier("result.cropEdge")
                            }
                            ForEach(CropDimension.dimensions(for: SplatCropShape(region.shape)), id: \.self) { dimension in
                                CropDimensionRow(dimension: dimension, controls: controls, scene: scene)
                            }
                        }
                        .transition(Theme.Motion.revealedRowTransition(reduceMotion: reduceMotion))
                    }
                }
                HStack(spacing: Theme.Spacing.small) {
                    if scene.isEditingCrop {
                        Button("Keep Crop") { controls.finishCropEditing(keeping: true) }
                            .disabled(scene.shownSplatCount == 0)
                            .accessibilityIdentifier("result.cropDone")
                        Button("Reset Crop") { controls.resetCrop() }
                            .disabled(scene.defaultCropRegion == nil || scene.defaultCropRegion == scene.cropDraft)
                    } else {
                        Button("Edit Crop") { controls.toggleCropEditing() }
                            .accessibilityIdentifier("result.editCrop")
                    }
                }
            }
        }
    }
}

struct CleanInspectorSection: View {
    let controls: ResultStageControls

    var body: some View {
        if let scene = controls.scene {
            CleanInspectorContent(controls: controls, scene: scene)
        }
    }
}

private struct CleanInspectorContent: View {
    let controls: ResultStageControls
    @ObservedObject var scene: StageScene

    var body: some View {
        if scene.canEditCleanup {
            let controls = controls
            InspectorSection("Clean") {
                ThresholdSlider(
                    label: "Remove faint splats",
                    value: scene.minimumOpacity,
                    range: 0...0.5,
                    step: 0.01,
                    readout: CleanReadout.faint,
                    controls: controls,
                    set: { controls.scene?.setMinimumOpacity($0) },
                    resetValue: 0
                )
                ThresholdSlider(
                    label: "Remove large splats",
                    value: 1 - scene.largestSplatPercentile,
                    range: 0...(1 - Double(SplatTraceTable.lowestShare)),
                    step: Double(SplatTraceTable.shareStep),
                    readout: CleanReadout.large,
                    controls: controls,
                    set: { controls.scene?.setLargestSplatPercentile(1 - $0) },
                    resetValue: 0
                )
                .disabled(scene.traceTable == nil)
                if let shown = scene.shownSplatCount, let total = scene.totalSplatCount {
                    Text(SplatCountText.line(scene.isFocusOn || scene.isEditingCrop ? shown : total, of: total))
                        .monospacedDigit()
                        .font(.system(size: Theme.Inspector.fontSize))
                        .foregroundStyle(.secondary)
                        // one line at any inspector width, never under the 11-point floor
                        .lineLimit(1)
                        .minimumScaleFactor(Theme.FontSize.caption / Theme.FontSize.small)
                        .accessibilityIdentifier("result.cleanupCount")
                }
            }
        }
    }
}

enum CleanReadout {
    static func faint(_ opacity: Double) -> String {
        let percent = Int((opacity * 100).rounded())
        return percent <= 0 ? "None" : "Under \(percent)% opacity"
    }

    static func large(_ share: Double) -> String {
        let percent = share * 100
        guard percent >= 0.05 else { return "None" }
        return "Largest " + percent.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }
}

enum CropDimension: Hashable {
    case radius, floor, top
    case width, depth, height, yaw

    static func dimensions(for shape: SplatCropShape) -> [CropDimension] {
        switch shape {
        case .cylinder: [.radius, .floor, .top]
        case .box: [.width, .depth, .height, .yaw]
        }
    }

    var title: String {
        switch self {
        case .radius: "Radius"
        case .floor: "Floor"
        case .top: "Top"
        case .width: "Width"
        case .depth: "Depth"
        case .height: "Height"
        case .yaw: "Yaw"
        }
    }

    var isAngle: Bool { self == .yaw }

    func value(of region: SplatFocusBounds, origin: SIMD3<Float>, upReference: SIMD3<Float>? = nil) -> Double {
        let h = region.halfExtents
        switch self {
        case .radius: return Double(h.x)
        case .floor: return Double(SplatCropEditing.heights(of: region, origin: origin, upReference: upReference).floor)
        case .top: return Double(SplatCropEditing.heights(of: region, origin: origin, upReference: upReference).top)
        case .width: return Double(2 * h.x)
        case .depth: return Double(2 * h.z)
        case .height: return Double(2 * h.y)
        case .yaw: return Double(SplatCropEditing.yaw(of: region) * 180 / .pi)
        }
    }

    func setting(
        _ value: Double,
        of region: SplatFocusBounds,
        origin: SIMD3<Float>,
        minimumExtent: Float,
        maximumExtent: Float = .greatestFiniteMagnitude,
        upReference: SIMD3<Float>? = nil
    ) -> SplatFocusBounds {
        guard value.isFinite else { return region }
        let v = Float(value)
        guard v.isFinite else { return region }
        let hasMax = maximumExtent.isFinite && maximumExtent > minimumExtent
        switch self {
        case .radius:
            let clamped = hasMax ? min(max(v, minimumExtent), maximumExtent) : max(v, minimumExtent)
            return SplatCropEditing.settingRadius(region, to: clamped, minimumExtent: minimumExtent)
        case .floor:
            let top = SplatCropEditing.heights(of: region, origin: origin, upReference: upReference).top
            let upper = top - 2 * minimumExtent
            let lower = min(-maximumExtent, top - 2 * maximumExtent)
            let clamped = hasMax ? min(max(v, min(lower, upper)), upper) : min(v, upper)
            return SplatCropEditing.settingHeights(
                region, floor: clamped, top: top, origin: origin,
                minimumExtent: minimumExtent, upReference: upReference
            )
        case .top:
            let floor = SplatCropEditing.heights(of: region, origin: origin, upReference: upReference).floor
            let lower = floor + 2 * minimumExtent
            let upper = max(maximumExtent, floor + 2 * maximumExtent)
            let clamped = hasMax ? max(min(v, max(upper, lower)), lower) : max(v, lower)
            return SplatCropEditing.settingHeights(
                region, floor: floor, top: clamped, origin: origin,
                minimumExtent: minimumExtent, upReference: upReference
            )
        case .width:
            let clamped = hasMax ? min(max(v, 2 * minimumExtent), 2 * maximumExtent) : max(v, 2 * minimumExtent)
            return SplatCropEditing.settingSize(region, axis: 0, to: clamped, minimumExtent: minimumExtent)
        case .depth:
            let clamped = hasMax ? min(max(v, 2 * minimumExtent), 2 * maximumExtent) : max(v, 2 * minimumExtent)
            return SplatCropEditing.settingSize(region, axis: 2, to: clamped, minimumExtent: minimumExtent)
        case .height:
            let clamped = hasMax ? min(max(v, 2 * minimumExtent), 2 * maximumExtent) : max(v, 2 * minimumExtent)
            return SplatCropEditing.settingSize(region, axis: 1, to: clamped, minimumExtent: minimumExtent)
        case .yaw:
            return SplatCropEditing.setting(yaw: SplatCropEditing.wrappedAngle(v * .pi / 180), of: region)
        }
    }

    func hardRange(
        for region: SplatFocusBounds,
        origin: SIMD3<Float>,
        scale: Float,
        minimumExtent: Float,
        upReference: SIMD3<Float>? = nil
    ) -> ClosedRange<Double> {
        let minExt = Double(max(minimumExtent, 1e-6))
        let safeScale = Double(scale.isFinite && scale > 0 ? scale : 1)
        let maxExt = max(10 * safeScale, minExt * 4)
        switch self {
        case .radius:
            return minExt...maxExt
        case .width, .depth, .height:
            return (2 * minExt)...(2 * maxExt)
        case .floor:
            let top = Double(SplatCropEditing.heights(of: region, origin: origin, upReference: upReference).top)
            let upper = top - 2 * minExt
            let lower = min(-maxExt, top - 2 * maxExt)
            return min(lower, upper)...upper
        case .top:
            let floor = Double(SplatCropEditing.heights(of: region, origin: origin, upReference: upReference).floor)
            let lower = floor + 2 * minExt
            let upper = max(maxExt, floor + 2 * maxExt)
            return lower...max(upper, lower)
        case .yaw:
            return -180...180
        }
    }

    func sliderRange(
        scale: Float,
        defaultRegion: SplatFocusBounds?,
        origin: SIMD3<Float>,
        minimumExtent: Float,
        upReference: SIMD3<Float>? = nil
    ) -> ClosedRange<Double> {
        let minExt = Double(max(minimumExtent, 1e-6))
        let safeScale = Double(scale.isFinite && scale > 0 ? scale : 1)
        let maxExt = max(10 * safeScale, minExt * 4)
        switch self {
        case .yaw:
            return -180...180
        case .radius:
            let defaultVal = defaultRegion.map {
                Double(SplatCropEditing.converting($0, to: .cylinder).halfExtents.x)
            } ?? (safeScale * 0.5)
            let upper = min(maxExt, max(safeScale * 1.5, defaultVal * 2.5, minExt * 2))
            return minExt...upper
        case .width, .depth, .height:
            let defaultBox = defaultRegion.map { SplatCropEditing.converting($0, to: .box) }
            let defaultVal = defaultBox.map { value(of: $0, origin: origin, upReference: upReference) } ?? safeScale
            let upper = min(2 * maxExt, max(safeScale * 3, defaultVal * 2.5, 4 * minExt))
            return (2 * minExt)...upper
        case .floor, .top:
            let defaultSpan = defaultRegion.map { region -> Double in
                let heights = SplatCropEditing.heights(of: region, origin: origin, upReference: upReference)
                return max(abs(Double(heights.floor)), abs(Double(heights.top))) * 2
            } ?? (safeScale * 1.5)
            let span = min(maxExt, max(safeScale * 1.5, defaultSpan, 2 * minExt))
            return (-span)...span
        }
    }

    func defaultValue(
        defaultRegion: SplatFocusBounds?,
        shape: SplatCropShape,
        origin: SIMD3<Float>,
        fallback: Double,
        upReference: SIMD3<Float>? = nil
    ) -> Double {
        if self == .yaw { return 0 }
        guard let defaultRegion else { return fallback }
        return value(of: SplatCropEditing.converting(defaultRegion, to: shape), origin: origin, upReference: upReference)
    }

    static func step(forScale scale: Float) -> Double {
        let raw = Double(scale) / 100
        guard raw.isFinite, raw > 0 else { return 0.01 }
        return max(0.01, pow(10, (log10(raw)).rounded(.down)))
    }

    // as many decimals as the step moves: 0.01 shows two, 10 shows none
    static func fractionDigits(forStep step: Double) -> Int {
        guard step.isFinite, step > 0 else { return 2 }
        return max(0, min(2, Int(-log10(step).rounded(.down))))
    }
}

enum InspectorNumberFormat {
    static func format(_ value: Double, fractionDigits: Int, suffix: String = "") -> String {
        guard value.isFinite else { return "0" + suffix }
        let factor = pow(10.0, Double(max(0, fractionDigits)))
        let rounded = (value * factor).rounded() / factor
        let clean = abs(rounded) == 0 ? 0 : rounded
        return clean.formatted(.number.grouping(.never).precision(.fractionLength(fractionDigits))) + suffix
    }

    static func parse(_ text: String, suffix: String = "") -> Double? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !suffix.isEmpty, cleaned.hasSuffix(suffix) {
            cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        cleaned = cleaned.replacingOccurrences(of: "\u{2212}", with: "-")
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()
        if lower.hasPrefix("0x") || lower.hasPrefix("-0x") || lower.hasPrefix("+0x") {
            return nil
        }
        // These fields display ungrouped values. A pasted 0,125 is a fraction
        // even when the system formatter would treat the comma as grouping.
        if let direct = Double(cleaned.replacingOccurrences(of: ",", with: ".")), direct.isFinite {
            return direct == 0 ? 0 : direct
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        if let number = formatter.number(from: cleaned) {
            let value = number.doubleValue
            if value.isFinite { return value == 0 ? 0 : value }
        }
        return nil
    }

    static func spokenDegrees(_ value: Double, fractionDigits: Int = 1) -> String {
        "\(format(value, fractionDigits: fractionDigits)) degrees"
    }
}

private struct CropDimensionRow: View {
    let dimension: CropDimension
    let controls: ResultStageControls
    @ObservedObject var scene: StageScene

    var body: some View {
        if let region = scene.displayedCrop {
            let controls = controls
            let dimension = dimension
            let scale = scene.cropScale
            let step = dimension.isAngle ? 1 : CropDimension.step(forScale: scale)
            let fractionDigits = dimension.isAngle ? 0 : CropDimension.fractionDigits(forStep: step)
            let minimumExtent = scene.cropMinimumExtent
            let maximumExtent = 10 * scale
            let origin = scene.cropHeightOrigin
            let upReference = scene.displayUpInSplatSpace
            let current = dimension.value(of: region, origin: origin, upReference: upReference)
            let sliderRange = dimension.sliderRange(
                scale: scale,
                defaultRegion: scene.defaultCropRegion,
                origin: origin,
                minimumExtent: minimumExtent,
                upReference: upReference
            )
            let hardRange = dimension.hardRange(
                for: region,
                origin: origin,
                scale: scale,
                minimumExtent: minimumExtent,
                upReference: upReference
            )
            let resetValue = dimension.defaultValue(
                defaultRegion: scene.defaultCropRegion,
                shape: SplatCropShape(region.shape),
                origin: origin,
                fallback: current,
                upReference: upReference
            )
            NumericSlider(
                label: dimension.title,
                value: current,
                sliderRange: sliderRange,
                clampRange: hardRange,
                step: step,
                fractionDigits: fractionDigits,
                suffix: dimension.isAngle ? "°" : "",
                spokenValue: { Self.spoken($0, dimension: dimension, fractionDigits: fractionDigits) },
                resetValue: resetValue,
                controls: controls,
                onBeginEdit: { controls.scene?.beginCropDraftChange() },
                onChange: { newValue in
                    guard newValue.isFinite,
                          let activeScene = controls.scene,
                          let activeRegion = activeScene.displayedCrop else { return }
                    activeScene.updateCrop(dimension.setting(
                        newValue,
                        of: activeRegion,
                        origin: activeScene.cropHeightOrigin,
                        minimumExtent: activeScene.cropMinimumExtent,
                        maximumExtent: maximumExtent,
                        upReference: activeScene.displayUpInSplatSpace
                    ))
                },
                onEndEdit: { controls.scene?.endCropDraftChange() }
            )
        }
    }

    static func spoken(_ value: Double, dimension: CropDimension, fractionDigits: Int) -> String {
        dimension.isAngle
            ? InspectorNumberFormat.spokenDegrees(value, fractionDigits: 0)
            : InspectorNumberFormat.format(value, fractionDigits: fractionDigits)
    }
}

struct NumericSlider: View {
    let label: String
    let value: Double
    let sliderRange: ClosedRange<Double>
    let clampRange: ClosedRange<Double>
    let step: Double
    let fractionDigits: Int
    var suffix: String = ""
    let spokenValue: (Double) -> String
    let resetValue: Double
    var controls: ResultStageControls? = nil
    let onBeginEdit: () -> Void
    let onChange: (Double) -> Void
    let onEndEdit: () -> Void

    @State private var fieldID = UUID()
    @State private var draftText: String
    @State private var focusStartText = ""
    @State private var latchedDragRange: ClosedRange<Double>?
    @FocusState private var isFieldFocused: Bool

    init(
        label: String,
        value: Double,
        sliderRange: ClosedRange<Double>,
        clampRange: ClosedRange<Double>,
        step: Double,
        fractionDigits: Int,
        suffix: String = "",
        spokenValue: @escaping (Double) -> String,
        resetValue: Double,
        controls: ResultStageControls? = nil,
        onBeginEdit: @escaping () -> Void,
        onChange: @escaping (Double) -> Void,
        onEndEdit: @escaping () -> Void
    ) {
        self.label = label
        self.value = value
        self.sliderRange = sliderRange
        self.clampRange = clampRange
        self.step = step
        self.fractionDigits = fractionDigits
        self.suffix = suffix
        self.spokenValue = spokenValue
        self.resetValue = resetValue
        self.controls = controls
        self.onBeginEdit = onBeginEdit
        self.onChange = onChange
        self.onEndEdit = onEndEdit
        _draftText = State(initialValue: InspectorNumberFormat.format(value, fractionDigits: fractionDigits, suffix: suffix))
    }

    private var displayText: String {
        InspectorNumberFormat.format(value, fractionDigits: fractionDigits, suffix: suffix)
    }

    private var activeSliderRange: ClosedRange<Double> {
        if let latchedDragRange { return latchedDragRange }
        return Self.expandedRange(sliderRange, including: value, within: clampRange)
    }

    var body: some View {
        let range = activeSliderRange
        VStack(alignment: .leading, spacing: Theme.Inspector.sliderGap) {
            InspectorRow.control(label) {
                TextField(label, text: fieldBinding)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(.system(size: Theme.Inspector.fontSize).monospacedDigit())
                    .frame(width: Theme.Inspector.fieldWidth)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFieldFocused)
                    .onSubmit {
                        commitDraft()
                        isFieldFocused = false
                    }
                    .onExitCommand { cancelDraft() }
                    .onChange(of: isFieldFocused) { _, focused in
                        if focused {
                            draftText = displayText
                            focusStartText = displayText
                            registerFieldFocus()
                        } else {
                            controls?.unregisterFocusedField(id: fieldID)
                            commitDraft()
                            controls?.restoreViewerFocus()
                        }
                    }
                    .onChange(of: draftText) { _, _ in
                        if isFieldFocused { registerFieldFocus() }
                    }
                    .onChange(of: value) { _, _ in
                        if !isFieldFocused {
                            draftText = displayText
                        }
                    }
            }
            // round manually in the Binding, AppKit step sliders draw ugly tick marks everywhere
            Slider(
                value: Binding(
                    get: { min(max(value, range.lowerBound), range.upperBound) },
                    set: { raw in
                        let stepped = step > 0 ? (raw / step).rounded() * step : raw
                        let clamped = min(max(stepped, clampRange.lowerBound), clampRange.upperBound)
                        // most drag events land on the same step; only a new value is an edit
                        guard clamped != value else { return }
                        onChange(clamped)
                    }
                ),
                in: range,
                onEditingChanged: { editing in
                    if editing {
                        var anchor = value
                        if isFieldFocused {
                            if let committed = commitDraft() { anchor = committed }
                            isFieldFocused = false
                        }
                        latchedDragRange = Self.expandedRange(sliderRange, including: anchor, within: clampRange)
                        onBeginEdit()
                    } else {
                        latchedDragRange = nil
                        onEndEdit()
                    }
                }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                resetToDefault()
            })
            .accessibilityLabel(label)
            .accessibilityValue(spokenValue(value))
            .accessibilityAction(named: "Reset") {
                resetToDefault()
            }
        }
        .onDisappear {
            controls?.unregisterFocusedField(id: fieldID)
            if latchedDragRange != nil {
                latchedDragRange = nil
                onEndEdit()
            }
        }
    }

    private func registerFieldFocus() {
        controls?.registerFocusedField(
            id: fieldID,
            commit: {
                commitDraft()
                isFieldFocused = false
            },
            cancel: { cancelDraft() }
        )
    }

    private func resetToDefault() {
        let target = min(max(resetValue, clampRange.lowerBound), clampRange.upperBound)
        if isFieldFocused {
            draftText = displayText
            focusStartText = displayText
            isFieldFocused = false
        }
        guard abs(value - target) > 1e-6 else { return }
        onBeginEdit()
        onChange(target)
        onEndEdit()
    }

    private var fieldBinding: Binding<String> {
        Binding(
            get: { isFieldFocused ? draftText : displayText },
            set: { draftText = $0 }
        )
    }

    @discardableResult
    private func commitDraft() -> Double? {
        guard draftText != focusStartText else { return nil }
        guard let parsed = InspectorNumberFormat.parse(draftText, suffix: suffix) else {
            draftText = displayText
            focusStartText = displayText
            return nil
        }
        let clamped = min(max(parsed, clampRange.lowerBound), clampRange.upperBound)
        onBeginEdit()
        onChange(clamped)
        onEndEdit()
        let formatted = InspectorNumberFormat.format(clamped, fractionDigits: fractionDigits, suffix: suffix)
        draftText = formatted
        focusStartText = formatted
        return clamped
    }

    private func cancelDraft() {
        draftText = displayText
        focusStartText = displayText
        isFieldFocused = false
    }

    nonisolated static func expandedRange(
        _ base: ClosedRange<Double>,
        including value: Double,
        within limit: ClosedRange<Double>
    ) -> ClosedRange<Double> {
        let clamped = value.isFinite ? min(max(value, limit.lowerBound), limit.upperBound) : base.lowerBound
        let lower = min(base.lowerBound, clamped)
        let upper = max(base.upperBound, clamped)
        guard lower < upper else { return base }
        return lower...upper
    }
}

struct ThresholdSlider: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let readout: (Double) -> String
    let controls: ResultStageControls
    let set: (Double) -> Void
    var undoName = StageCleanupUndo.cleanup
    var resetValue: Double = 0
    @State private var isDragging = false

    var body: some View {
        let controls = controls
        let undoName = undoName
        let step = step
        let set = set
        let resetValue = resetValue
        let value = value
        VStack(alignment: .leading, spacing: Theme.Inspector.sliderGap) {
            InspectorRow(label, widestValue: readout(range.upperBound)) {
                Text(readout(value))
                    .monospacedDigit()
                    .foregroundStyle(value == resetValue ? .secondary : .primary)
            }
            .accessibilityHidden(true)
            Slider(
                value: Binding(get: { value }, set: { raw in
                    let stepped = (raw / step).rounded() * step
                    guard stepped != value else { return }
                    set(stepped)
                }),
                in: range,
                onEditingChanged: { editing in
                    if editing {
                        isDragging = true
                        controls.scene?.beginCleanupChange()
                    } else {
                        isDragging = false
                        controls.scene?.endCleanupChange(named: undoName)
                    }
                }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                guard value != resetValue else { return }
                controls.scene?.beginCleanupChange()
                set(resetValue)
                controls.scene?.endCleanupChange(named: undoName)
            })
            .accessibilityLabel(label)
            .accessibilityValue(readout(value))
            .accessibilityAction(named: "Reset") {
                controls.scene?.beginCleanupChange()
                set(resetValue)
                controls.scene?.endCleanupChange(named: undoName)
            }
        }
        .onDisappear {
            if isDragging {
                isDragging = false
                controls.scene?.endCleanupChange(named: undoName)
            }
        }
    }
}

struct LevelingInspectorRows: View {
    let controls: ResultStageControls
    @ObservedObject var scene: StageScene

    var body: some View {
        if scene.canEditCleanup {
            let controls = controls
            let level = scene.effectiveLevel
            let baseline = scene.levelingBaseline
            row("Tilt forward", value: level.pitchDegrees, baseline: baseline.pitchDegrees) { degrees in
                var next = controls.scene?.effectiveLevel ?? .level
                next.pitchDegrees = SplatLevelingMath.stepped(degrees)
                controls.scene?.setLevel(next)
            }
            row("Tilt sideways", value: level.rollDegrees, baseline: baseline.rollDegrees) { degrees in
                var next = controls.scene?.effectiveLevel ?? .level
                next.rollDegrees = SplatLevelingMath.stepped(degrees)
                controls.scene?.setLevel(next)
            }
            row("Turn", value: level.yawDegrees, baseline: baseline.yawDegrees) { degrees in
                var next = controls.scene?.effectiveLevel ?? .level
                next.yawDegrees = SplatLevelingMath.stepped(degrees)
                controls.scene?.setLevel(next)
            }
        }
    }

    private func row(_ label: String, value: Float, baseline: Float, set: @escaping (Float) -> Void) -> some View {
        let limit = Double(SplatLevelingMath.limitDegrees)
        let range = (-limit)...limit
        return NumericSlider(
            label: label,
            value: Double(value),
            sliderRange: range,
            clampRange: range,
            step: Double(SplatLevelingMath.stepDegrees),
            fractionDigits: 1,
            suffix: "°",
            spokenValue: { InspectorNumberFormat.spokenDegrees($0) },
            resetValue: Double(baseline),
            controls: controls,
            onBeginEdit: { controls.scene?.beginLevelChange() },
            onChange: { set(Float($0)) },
            onEndEdit: { controls.scene?.endLevelChange() }
        )
    }
}

struct OpeningViewInspectorSection: View {
    let controls: ResultStageControls

    var body: some View {
        if let scene = controls.scene {
            OpeningViewInspectorContent(controls: controls, scene: scene)
        }
    }
}

private struct OpeningViewInspectorContent: View {
    let controls: ResultStageControls
    @ObservedObject var scene: StageScene

    var body: some View {
        if scene.canEditCleanup {
            let controls = controls
            InspectorSection("Opening View") {
                HStack(spacing: Theme.Spacing.small) {
                    Button("Use This View") {
                        controls.setOpeningView()
                    }
                    .accessibilityIdentifier("result.setOpeningView")
                    .disabled(!scene.canSetOpeningView)
                    if scene.effectiveOpeningView != nil {
                        Button("Use Best Photo") {
                            controls.clearOpeningView()
                        }
                        .transition(.opacity)
                    }
                }
                .animation(Theme.Motion.dissolve, value: scene.effectiveOpeningView != nil)
            }
        }
    }
}
