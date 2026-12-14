import AppKit
import MetalSplatter
import SwiftUI

enum SplatViewerLoadState: Equatable {
    case loading
    case ready
    case failed(String)
}

struct SplatViewerView: View {
    let splatURL: URL
    var reloadToken: Int = 0
    var resetCameraToken: Int = 0
    var sceneConfiguration = SplatViewerSceneConfiguration()
    var showsLoadErrors: Bool = true
    var onLoadStateChanged: ((SplatViewerLoadState) -> Void)? = nil
    @StateObject private var viewport = ViewportModel(releasesResourcesWhenUnhosted: true)

    var body: some View {
        SplatViewerContent(
            viewport: viewport,
            controller: viewport.controller,
            splatURL: splatURL,
            reloadToken: reloadToken,
            resetCameraToken: resetCameraToken,
            sceneConfiguration: sceneConfiguration,
            showsLoadErrors: showsLoadErrors,
            onLoadStateChanged: onLoadStateChanged
        )
    }
}

private struct SplatViewerContent: View {
    @ObservedObject var viewport: ViewportModel
    @ObservedObject var controller: SplatViewerController
    let splatURL: URL
    let reloadToken: Int
    let resetCameraToken: Int
    let sceneConfiguration: SplatViewerSceneConfiguration
    let showsLoadErrors: Bool
    let onLoadStateChanged: ((SplatViewerLoadState) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            MotionMirror(
                value: controller.sortFailureMessage != nil,
                animation: Theme.Motion.animation(.reveal, reduceMotion: reduceMotion)
            ) { shown in
                VStack(spacing: 0) {
                    if shown {
                        ViewerSortFailureNotice(controller: controller)
                            .transition(Theme.Motion.revealTransition(edge: .top, reduceMotion: reduceMotion))
                    }
                }
                .clipped()
            }
            ZStack {
                ViewportView(model: viewport) { model in
                    model.onLoadStateChanged = onLoadStateChanged
                    model.load(
                        splatURL: splatURL,
                        kind: .final,
                        sceneConfiguration: sceneConfiguration,
                        reloadToken: reloadToken
                    )
                }
                if controller.isLoading {
                    ViewerOpeningLine()
                }
                ViewerLoadStatus(controller: controller, showsLoadErrors: showsLoadErrors) {
                    controller.retryFailedLoad()
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                StandaloneRenderModeMenu(viewport: viewport)
                    .disabled(controller.isLoading)
            }
        }
        .onAppear { [weak viewport] in
            viewport?.onKeyCommand = { [weak viewport] key, phase in
                guard case .renderMode(let mode) = key, phase != .up else { return false }
                viewport?.renderMode = mode
                return true
            }
        }
        .onChange(of: resetCameraToken) { _, _ in
            viewport.resetCamera()
        }
        .onChange(of: reduceMotion, initial: true) { _, reduce in
            viewport.reducesMotion = reduce
        }
    }
}

private struct StandaloneRenderModeMenu: View {
    @ObservedObject var viewport: ViewportModel

    var body: some View {
        let viewport = viewport
        Menu {
            Picker("Mode", selection: Binding(
                get: { viewport.renderMode },
                set: { viewport.renderMode = $0 }
            )) {
                ForEach(ViewerStageKey.modeOrder, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            ViewMenuLabel()
        }
        .help("View")
        .accessibilityLabel("View")
        .accessibilityValue(viewport.renderMode.title)
    }
}

struct ViewMenuLabel: View {
    var body: some View {
        Label("View", systemImage: "cube")
    }
}

struct ViewerOpeningLine: View {
    nonisolated static let text = "Opening splat…"

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            ProgressView()
                .controlSize(.small)
            Text(Self.text)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
    }
}

struct ViewerLoadStatus: View {
    @ObservedObject var controller: SplatViewerController
    var showsLoadErrors = true
    let onRetry: () -> Void

    var body: some View {
        if showsLoadErrors, let error = controller.errorMessage {
            CanvasUnavailableView(
                title: controller.loadErrorTitle,
                message: error,
                tryAgain: controller.canRetryLoad ? onRetry : nil
            )
        }
    }
}

struct CanvasUnavailableView: View {
    let title: String
    var message: String?
    var tryAgain: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.triangle")
        } description: {
            if let message { Text(message) }
        } actions: {
            if let tryAgain { Button("Try Again", action: tryAgain) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Stage.canvas)
        .environment(\.colorScheme, .dark)
    }
}

struct ViewerSortFailureNotice: View {
    @ObservedObject var controller: SplatViewerController

    var body: some View {
        if let sortFailure = controller.sortFailureMessage {
            CanvasInfoBar(
                systemImage: "exclamationmark.triangle.fill",
                isWarning: true,
                message: "Transparency order needs updating.",
                actionTitle: "Try Again",
                action: { controller.retrySortOrdering() }
            )
            .help(sortFailure)
        }
    }
}

struct CanvasInfoBar: View {
    var systemImage: String?
    var isWarning = false
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?
    var onDismiss: (() -> Void)?

    static let height: CGFloat = 34
    static let controlHeight: CGFloat = 20
    static let controlInset = (height - controlHeight) / 2

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.small) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .foregroundStyle(isWarning ? AnyShapeStyle(Theme.caution) : AnyShapeStyle(.secondary))
                        .accessibilityHidden(true)
                }
                Text(message)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Theme.Spacing.small)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .controlSize(.small)
                }
                if let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: Self.controlHeight, height: Self.controlHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
            }
            .font(.system(size: Theme.FontSize.small))
            .padding(.leading, Theme.Stage.inset)
            .padding(.trailing, actionTitle == nil && onDismiss == nil ? Theme.Stage.inset : Self.controlInset)
            .frame(height: Self.height)
            Divider()
        }
        .background(Theme.Stage.bar)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }
}

struct ViewerControlsReference: View {
    var maxHeight: CGFloat = (NSScreen.main?.visibleFrame.height ?? .infinity) - Theme.Spacing.large * 2

    static func pointer(scrollGesture: AppPreferences.ScrollGesture) -> [(String, String)] {
        switch scrollGesture {
        case .zoom:
            [
                ("Orbit", "Drag"),
                ("Look around", "Right-drag or Control-drag"),
                ("Pan", "Option-drag"),
                ("Zoom", "Scroll or pinch"),
                ("Set orbit center", "Double-click"),
            ]
        case .orbit:
            [
                ("Orbit", "Drag or trackpad scroll"),
                ("Look around", "Right-drag or Control-drag"),
                ("Pan", "Option-drag"),
                ("Zoom", "Pinch or scroll wheel"),
                ("Set orbit center", "Double-click"),
            ]
        }
    }

    private static let keyboard: [(String, String)] = [
        ("Fly", "W A S D"),
        ("Up and down", "E and Q"),
        ("Fly slower", "Hold Option"),
        ("Fly faster", "Hold Shift"),
        ("Orbit", "Arrow keys"),
        ("Pan", "Option-arrow keys"),
        ("Zoom", "+ and −"),
        ("Fit", "F"),
        ("Reset", "R")
    ]

    private static let stage: [(String, String)] = [
        ("Splat to Points", "1 to 5"),
        ("Subject Only", "B"),
        ("Photos", "V"),
        ("Cameras", "C"),
        ("Edit Crop, then Keep Crop", "K, Return"),
        ("Previous or next photo", "[ and ]"),
        ("Photo or splat alone", "\\"),
        ("Whole photo", "Hold Space"),
        ("Leave crop, then photo", "Esc")
    ]

    var body: some View {
        // 23 rows outgrow a 1024 × 640 screen with the Dock showing, so the list scrolls there instead of running off
        ScrollView(.vertical) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Theme.Spacing.large, verticalSpacing: 6) {
                rows(Self.pointer(scrollGesture: AppPreferences.viewerScrollGesture))
                separator
                rows(Self.keyboard)
                separator
                rows(Self.stage)
            }
            .font(.system(size: Theme.FontSize.small))
            .padding(Theme.Spacing.large)
            .fixedSize()
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: maxHeight)
        .fixedSize()
    }

    private var separator: some View {
        Divider()
            .gridCellUnsizedAxes(.horizontal)
            .padding(.vertical, Theme.Spacing.tight)
    }

    private func rows(_ entries: [(String, String)]) -> some View {
        ForEach(entries, id: \.0) { action, input in
            GridRow {
                Text(action)
                    .foregroundStyle(.secondary)
                Text(input)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

@MainActor
enum ViewerControlsPanel {
    private static var panel: NSPanel?
    private static var host: NSHostingController<ViewerControlsReference>?

    private static func maxHeight(for panel: NSPanel?) -> CGFloat {
        let screen = (panel?.isVisible == true ? panel?.screen : nil)
            ?? NSApp.keyWindow?.screen
            ?? panel?.screen
            ?? NSScreen.main
        let height = screen?.visibleFrame.height ?? .infinity
        return max(120, height - Theme.Spacing.large * 2)
    }

    static func show() {
        let reference = ViewerControlsReference(maxHeight: maxHeight(for: panel))
        if let panel, let host {
            host.rootView = reference
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: reference)
        let panel = NSPanel(contentViewController: host)
        panel.title = "Viewer Controls"
        panel.styleMask = [.titled, .closable, .utilityWindow]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.center()
        self.host = host
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }
}
