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

    var body: some View {
        Group {
            if model.lastError != nil {
                RunFailureBar()
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    RunStatusBar(
                        status: model.runStatus(now: context.date),
                        canStop: model.isRunActive && !model.isStopping,
                        showConsole: { ConsoleWindowController.show(for: model) },
                        stop: { RunStopRequest.shared.isPending = true }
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
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var drawnFraction: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Theme.StageBar.background
                    .overlay(alignment: .top) { Divider() }
                if let fraction {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * min(max(fraction, 0), 1))
                        .animation(
                            Theme.Motion.progressFill(advancing: fraction >= (drawnFraction ?? 0), reduceMotion: reduceMotion),
                            value: fraction
                        )
                } else if isMoving, !reduceMotion {
                    RunEdgeSweep(width: proxy.size.width)
                }
            }
        }
        .frame(height: RunFooterMetrics.lineThickness)
        .clipped()
        .accessibilityHidden(true)
        .onChange(of: fraction, initial: true) { _, next in drawnFraction = next }
    }
}

private struct RunEdgeSweep: View {
    let width: CGFloat

    private static let bandShare: CGFloat = 0.25
    private static let period: TimeInterval = 2.4

    var body: some View {
        TimelineView(.animation) { context in
            let band = width * Self.bandShare
            let t = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: Self.period) / Self.period
            Rectangle()
                .fill(LinearGradient(
                    colors: [.accentColor.opacity(0), .accentColor.opacity(0.8), .accentColor.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                ))
                .frame(width: band)
                .offset(x: -band + (width + band) * t)
        }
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
