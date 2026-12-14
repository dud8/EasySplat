import EasySplatCore
import SwiftUI

enum ExportSheetLayout {
    static let margin = Theme.Sheet.margin
    static let columnSpacing: CGFloat = 20
    static let previewWidth: CGFloat = 400
    static let previewMaximumHeight: CGFloat = 300
    static let formWidth: CGFloat = 288
    static let previewRadius = Theme.Radius.control
    static let statusHeight: CGFloat = 36

    static var width: CGFloat { margin * 2 + previewWidth + columnSpacing + formWidth }

    static func previewSize(aspect: CGFloat) -> CGSize {
        let aspect = aspect.isFinite && aspect > 0 ? aspect : 16 / 9
        let height = min(previewWidth / aspect, previewMaximumHeight)
        return CGSize(width: (height * aspect).rounded(), height: height.rounded())
    }
}

struct ExportSheet: View {
    @ObservedObject var model: ExportSheetModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Sheet.margin) {
            HStack(alignment: .top, spacing: ExportSheetLayout.columnSpacing) {
                picture
                    .frame(width: ExportSheetLayout.previewWidth, alignment: .leading)
                form
                    .disabled(model.isWorking || model.finishedURL != nil)
                    .frame(width: ExportSheetLayout.formWidth, alignment: .leading)
            }
            buttons
        }
        .padding(ExportSheetLayout.margin)
        .frame(width: ExportSheetLayout.width)
        .background(ExportSheetWindowReader { model.window = $0 })
        .onAppear {
            model.preview?.isPaused = reduceMotion
            model.preview?.start()
        }
        .onDisappear(perform: model.stop)
    }

    @ViewBuilder
    private var picture: some View {
        let size = ExportSheetLayout.previewSize(aspect: model.previewAspect)
        if let preview = model.preview {
            ExportPreviewPicture(
                preview: preview,
                size: size,
                showsTransparency: model.showsTransparency,
                isMove: model.kind == .video && !model.isWorking && model.finishedURL == nil
            )
            .frame(width: ExportSheetLayout.previewWidth, alignment: .center)
        } else {
            RoundedRectangle(cornerRadius: ExportSheetLayout.previewRadius, style: .continuous)
                .fill(Color.black)
                .frame(width: size.width, height: size.height)
                .overlay {
                    EmptyStateView(message: ExportRequestError.nothingOnStage.localizedDescription)
                        .environment(\.colorScheme, .dark)
                }
        }
    }

    @ViewBuilder
    private var form: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Theme.Sheet.labelSpacing, verticalSpacing: Theme.Sheet.rowSpacing) {
            switch model.kind {
            case .splat: splatRows
            case .video: videoRows
            case .image: imageRows
            }
        }
    }

    @ViewBuilder
    private var splatRows: some View {
        if model.isFilterActive {
            row("Splats") {
                Picker("Splats", selection: $model.options.splatContent) {
                    choice("Current view", detail: model.keptSplats).tag(ExportOptions.SplatContent.cleaned)
                    choice("Full scene", detail: model.allSplats).tag(ExportOptions.SplatContent.original)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
        }
        row("Format") {
            Picker("Format", selection: $model.options.splatFormat) {
                ForEach(ExportOptions.SplatFormat.allCases, id: \.self) { format in
                    choice(
                        format.rawValue.uppercased() + (model.splatSize(format: format).map { ", \($0)" } ?? ""),
                        detail: nil
                    )
                    .tag(format)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityIdentifier("export.format")
        }
    }

    @ViewBuilder
    private var videoRows: some View {
        row("Move") {
            Picker("Move", selection: $model.options.video.move) {
                Text("Orbit").tag(SplatCameraMove.orbit)
                Text("Swing").tag(SplatCameraMove.swing)
                Text("Dolly In").tag(SplatCameraMove.dollyIn)
            }
            .sheetPopUp()
            .accessibilityIdentifier("export.move")
        }
        row("Length") {
            Picker("Length", selection: $model.options.video.seconds) {
                ForEach(SplatVideoSettings.lengths, id: \.self) { Text("\($0) seconds").tag($0) }
            }
            .sheetPopUp()
        }
        row("Size") {
            Picker("Size", selection: videoQuality) {
                ForEach(SplatVideoSettings.offeredResolutions, id: \.self) { resolution in
                    ForEach(SplatVideoSettings.frameRates, id: \.self) { rate in
                        Text("\(Self.title(resolution)), \(rate) fps").tag(VideoQuality(resolution: resolution, framesPerSecond: rate))
                    }
                }
            }
            .sheetPopUp()
        }
        row("Format") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Format", selection: $model.options.video.codec) {
                    Text("HEVC").tag(SplatVideoSettings.Codec.hevc)
                    Text("ProRes 4444").tag(SplatVideoSettings.Codec.prores4444)
                }
                .sheetPopUp()
                if model.options.video.codec == .prores4444 {
                    Toggle("Transparent background", isOn: $model.options.video.transparentBackground)
                        .transition(.opacity)
                }
            }
            .animation(Theme.Motion.dissolve, value: model.options.video.codec)
        }
        row(nil) {
            Text(model.videoEstimate)
                .font(.system(size: Theme.FontSize.small).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(model.finishedURL == nil && !model.isWorking ? 1 : 0)
                .accessibilityHidden(model.finishedURL != nil || model.isWorking)
        }
    }

    @ViewBuilder
    private var imageRows: some View {
        row("Size") {
            Picker("Size", selection: $model.options.imageSize) {
                ForEach(SplatStillSize.allCases, id: \.self) { size in
                    Text(model.imageSizeTitle(size)).tag(size)
                }
            }
            .sheetPopUp()
        }
        row(nil) {
            Toggle("Transparent background", isOn: $model.options.imageTransparentBackground)
        }
    }

    private struct VideoQuality: Hashable {
        var resolution: SplatVideoSettings.Resolution
        var framesPerSecond: Int
    }

    private var videoQuality: Binding<VideoQuality> {
        Binding(
            get: { VideoQuality(resolution: model.options.video.resolution, framesPerSecond: model.options.video.framesPerSecond) },
            set: {
                model.options.video.resolution = $0.resolution
                model.options.video.framesPerSecond = $0.framesPerSecond
            }
        )
    }

    nonisolated static func title(_ resolution: SplatVideoSettings.Resolution) -> String {
        switch resolution {
        case .hd720: "720p"
        case .hd1080: "1080p"
        case .qhd1440: "1440p"
        case .uhd2160: "4K"
        }
    }

    private func choice(_ title: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            if let detail {
                Text(detail)
                    .font(.system(size: Theme.FontSize.caption).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 4)
    }

    private func row<Content: View>(_ label: String?, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(label.map { "\($0):" } ?? "")
                .gridColumnAlignment(.trailing)
                .accessibilityHidden(true)
            content()
                .gridColumnAlignment(.leading)
        }
    }

    @ViewBuilder
    private var status: some View {
        ZStack(alignment: .leading) {
            if let url = model.finishedURL {
                Text("Saved “\(url.lastPathComponent)”")
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("export.finished")
            } else if case .working(let fraction, let text) = model.phase {
                VStack(alignment: .leading, spacing: 4) {
                    if let fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Text(text)
                        .font(.system(size: Theme.FontSize.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if let message = model.errorMessage {
                Text(message)
                    .foregroundStyle(Theme.failure)
                    .textSelection(.enabled)
            } else if let failure = model.preview?.failure {
                Text(failure)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: Theme.FontSize.small))
        .fixedSize(horizontal: false, vertical: true)
        .animation(Theme.Motion.dissolve, value: statusKind)
        .frame(width: ExportSheetLayout.previewWidth, alignment: .leading)
        .frame(minHeight: ExportSheetLayout.statusHeight, alignment: .bottomLeading)
    }

    private enum StatusKind: Equatable {
        case none, finished, working, error, previewFailure
    }

    private var statusKind: StatusKind {
        if model.finishedURL != nil { return .finished }
        if case .working = model.phase { return .working }
        if model.errorMessage != nil { return .error }
        return model.preview?.failure == nil ? .none : .previewFailure
    }

    private var buttons: some View {
        HStack(alignment: .bottom, spacing: Theme.Spacing.small) {
            status
            Spacer(minLength: ExportSheetLayout.columnSpacing)
            if model.finishedURL != nil {
                Button("Show in Finder", action: model.showInFinder)
                Button("Done", action: model.close)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel", action: model.cancel)
                    .keyboardShortcut(.cancelAction)
                if model.kind == .image {
                    Button("Copy", action: model.copyImage)
                        .disabled(model.isWorking || model.view == nil)
                }
                Button("Export…", action: model.export)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isWorking || !model.canExport)
            }
        }
    }
}

struct ExportPreviewPicture: View {
    @ObservedObject var preview: ExportPreview
    let size: CGSize
    let showsTransparency: Bool
    let isMove: Bool

    var body: some View {
        ZStack {
            if showsTransparency {
                ExportCheckerboard()
            } else {
                Color.black
            }
            if let image = preview.image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: ExportSheetLayout.previewRadius, style: .continuous))
        .overlay(alignment: .bottom) {
            if isMove {
                GeometryReader { geometry in
                    Rectangle()
                        .fill(Color.white.opacity(0.7))
                        .frame(width: geometry.size.width * preview.position, height: 2)
                }
                .frame(height: 2)
                .clipShape(RoundedRectangle(cornerRadius: ExportSheetLayout.previewRadius, style: .continuous))
                .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard isMove else { return }
            switch phase {
            case .active(let location):
                preview.skim = min(max(location.x / max(size.width, 1), 0), 1)
            case .ended:
                preview.skim = nil
            }
        }
        .onTapGesture {
            if isMove { preview.isPaused.toggle() }
        }
        .accessibilityElement()
        .accessibilityLabel(isMove ? "Preview of the move" : "Preview")
        .accessibilityValue(isMove ? (preview.isPaused ? "Paused" : "Playing") : "")
        .accessibilityAddTraits(isMove ? .allowsDirectInteraction : [])
        .accessibilityActions {
            if isMove {
                Button(preview.isPaused ? "Play" : "Pause") { preview.isPaused.toggle() }
            }
        }
    }
}

struct ExportCheckerboard: View {
    static let square: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.primary.opacity(0.06)))
            var dark = Path()
            let columns = Int((size.width / Self.square).rounded(.up))
            let rows = Int((size.height / Self.square).rounded(.up))
            for row in 0..<rows {
                for column in 0..<columns where (row + column) % 2 == 0 {
                    dark.addRect(CGRect(x: CGFloat(column) * Self.square, y: CGFloat(row) * Self.square, width: Self.square, height: Self.square))
                }
            }
            context.fill(dark, with: .color(Color.primary.opacity(0.12)))
        }
    }
}

private struct ExportSheetWindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.found = found
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ReaderView: NSView {
        var found: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            found?(window)
        }
    }
}
