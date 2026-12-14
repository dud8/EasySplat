import AppKit
import EasySplatCore
import SwiftUI

enum RunFooterMetrics {
    static let height = Theme.StageBar.height
    static let horizontalInset = Theme.StageBar.horizontalInset
    static let lineThickness: CGFloat = 2
}

struct RunFooter: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var conditions = SystemConditions.shared

    // the clock only needs to tick for someone watching; hidden, a minute keeps it roughly honest
    private var tick: TimeInterval { conditions.isMainWindowVisible ? 1 : 60 }

    var body: some View {
        Group {
            if model.lastError != nil {
                RunFailureBar()
            } else {
                TimelineView(.periodic(from: .now, by: tick)) { context in
                    RunStatusBar(
                        status: model.runStatus(now: context.date),
                        canStop: model.isRunActive && !model.isStopping,
                        showConsole: { ConsoleWindowController.show(for: model) },
                        stop: { model.stopConfirmationToken = model.currentTaskToken }
                    )
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.colorScheme, .dark)
    }
}

struct RunStatusBar: View {
    let status: RunStatus
    let canStop: Bool
    let showConsole: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(spacing: Theme.StageBar.spacing) {
            Button(action: showConsole) {
                words
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressFeedback)
            .help("Show Console (⇧⌘C)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.text)
            .accessibilityValue(status.accessibilityValue)
            .accessibilityHint("Opens the Console")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, showConsole)
            .accessibilityIdentifier("processing.status")
            if canStop {
                Button(ProcessingView.stopButtonTitle, action: stop)
                    .fixedSize()
                    .accessibilityIdentifier("processing.stop")
            }
        }
        .padding(.horizontal, RunFooterMetrics.horizontalInset)
        .frame(maxWidth: .infinity)
        .frame(height: RunFooterMetrics.height)
        .overlay(alignment: .top) {
            RunProgressEdge(fraction: status.fraction, isMoving: !status.isStalled)
        }
        .background(Theme.StageBar.background)
    }

    private var words: some View {
        HStack(spacing: Theme.Spacing.small) {
            Text(status.text)
                .foregroundStyle(.primary)
            if let aside = status.aside {
                Text(aside)
                    .foregroundStyle(.secondary)
            }
            if let trailing = status.trailing {
                Text(trailing)
                    .foregroundStyle(status.isStalled ? Theme.caution : .secondary)
            }
        }
        .monospacedDigit()
        .lineLimit(1)
    }
}

struct RunProgressEdge: View {
    let fraction: Double?
    let isMoving: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @ObservedObject private var conditions = SystemConditions.shared
    @State private var drawn: DrawnFill?

    private struct DrawnFill: Equatable {
        var pixels: CGFloat
        var width: CGFloat
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Theme.StageBar.background
                    .overlay(alignment: .top) { Divider() }
                if let fraction {
                    fill(fraction: fraction, width: proxy.size.width)
                } else if isMoving, !reduceMotion {
                    RunEdgeSweep(isVisible: conditions.isMainWindowVisible, isStill: conditions.isConstrained)
                }
            }
        }
        .frame(height: RunFooterMetrics.lineThickness)
        .clipped()
        .accessibilityHidden(true)
    }

    // whole device pixels, so a sample that moves the edge less than a pixel changes nothing on screen
    private func fill(fraction: Double, width: CGFloat) -> some View {
        let scale = max(displayScale, 1)
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let next = DrawnFill(pixels: (width * clamped * scale).rounded(), width: width)
        // a resize moves the edge with the window, never as a timed fill
        let animation = drawn.flatMap { drawn in
            drawn.width == width
                ? Theme.Motion.progressFill(
                    advancing: next.pixels >= drawn.pixels,
                    reduceMotion: reduceMotion,
                    stepPixels: abs(next.pixels - drawn.pixels)
                )
                : nil
        }
        return Rectangle()
            .fill(Color.accentColor)
            .frame(width: next.pixels / scale)
            .animation(animation, value: next.pixels)
            .onChange(of: next, initial: true) { _, value in drawn = value }
    }
}

// core animation carries the band, so a long quiet step costs no main-thread work per frame
private struct RunEdgeSweep: NSViewRepresentable {
    let isVisible: Bool
    let isStill: Bool

    func makeNSView(context: Context) -> RunEdgeSweepView { RunEdgeSweepView() }

    func updateNSView(_ view: RunEdgeSweepView, context: Context) {
        view.mode = isStill ? .still : (isVisible ? .sweeping : .stopped)
    }
}

private final class RunEdgeSweepView: NSView {
    enum Mode { case sweeping, still, stopped }

    private static let animationKey = "sweep"

    var mode: Mode = .sweeping {
        didSet { if mode != oldValue { applyMode() } }
    }

    private let band = CAGradientLayer()
    private var sweptWidth: CGFloat?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.actions = ["position": NSNull(), "bounds": NSNull(), "colors": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(band)
        recolor()
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemColorsDidChange),
            name: NSColor.systemColorsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        applyMode()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        band.contentsScale = window?.backingScaleFactor ?? 2
        applyMode()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        band.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolor()
    }

    @objc private func systemColorsDidChange(_ note: Notification) { recolor() }

    private func recolor() {
        var colors: [CGColor] = []
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor
            colors = [0, 0.8, 0].map { accent.withAlphaComponent($0).cgColor }
        }
        band.colors = colors
    }

    private func applyMode() {
        let width = bounds.width
        let bandWidth = width * Theme.Motion.indeterminateSweepBandShare
        band.bounds = CGRect(x: 0, y: 0, width: bandWidth, height: bounds.height)
        band.position = CGPoint(x: width / 2, y: bounds.midY)
        band.isHidden = mode == .stopped || width <= 0
        guard mode == .sweeping, width > 0, window != nil else {
            band.removeAnimation(forKey: Self.animationKey)
            sweptWidth = nil
            return
        }
        guard sweptWidth != width || band.animation(forKey: Self.animationKey) == nil else { return }
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -bandWidth / 2
        sweep.toValue = width + bandWidth / 2
        sweep.duration = Theme.Motion.indeterminateSweepPeriod
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        sweep.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        // keep the phase on the wall clock so a resize or a return to view doesn't restart the band
        sweep.timeOffset = Date.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: Theme.Motion.indeterminateSweepPeriod)
        band.add(sweep, forKey: Self.animationKey)
        sweptWidth = width
    }
}

struct RunFailureBar: View {
    @EnvironmentObject private var model: AppModel

    private var isBusy: Bool { model.isStopping || model.isRunActive }

    var body: some View {
        HStack(spacing: Theme.StageBar.spacing) {
            message
            actions
        }
        .padding(.horizontal, RunFooterMetrics.horizontalInset)
        .frame(maxWidth: .infinity)
        .frame(height: RunFooterMetrics.height)
        .background(Theme.StageBar.background)
        .overlay(alignment: .top) { Divider() }
    }

    private var details: String {
        ProcessingView.failureMessage(model.lastError)
    }

    private var message: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.small) {
                Text(ProcessingView.failureTitle).fontWeight(.semibold)
                Text(details).foregroundStyle(.secondary)
            }
            .fixedSize()
            Text(details)
                .truncationMode(.middle)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(details)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ProcessingView.failureTitle)
        .accessibilityValue(details)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("processing.phase")
    }

    private var actions: some View {
        HStack(spacing: Theme.Spacing.small) {
            moreMenu
            if model.hasValidatedPreviousResult, let projectURL = model.currentProjectURL {
                if model.failureRetryAllowed { retryButton }
                Button("View Previous Result") {
                    _ = model.viewPreviousResult(at: projectURL)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
                .accessibilityIdentifier("processing.viewPreviousResult")
            } else if model.failureRetryAllowed {
                retryButton.keyboardShortcut(.defaultAction)
            } else if model.currentProjectURL == nil, canTryAgain {
                Button("Edit Inputs") {
                    model.editInputsAfterFailure()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
                .accessibilityIdentifier("processing.editInputs")
            }
        }
        .fixedSize()
    }

    private var retryButton: some View {
        Button(ProcessingView.failureActionTitle(recovery: model.validationRecovery)) {
            model.retryAfterFailure()
        }
        .disabled(!canTryAgain || isBusy)
        .accessibilityIdentifier("processing.tryAgain")
    }

    private var canTryAgain: Bool {
        ProcessingView.canTryAgain(
            projectExists: model.currentProjectURL != nil,
            pendingInputExists: model.hasPendingInputs
        )
    }

    private var moreMenu: some View {
        Menu("Diagnostics") {
            Button("Show Console") {
                ConsoleWindowController.show(for: model)
            }
            if let projectURL = model.currentProjectURL {
                Divider()
                Button("Copy Diagnostics") {
                    model.copyDiagnosticBundle(forProjectURL: projectURL)
                }
                .disabled(isBusy)
                Button("Save Diagnostics…") {
                    model.saveDiagnosticBundle(forProjectURL: projectURL)
                }
                .disabled(isBusy)
            }
        }
        .fixedSize()
        .accessibilityIdentifier("processing.failureMore")
    }
}
