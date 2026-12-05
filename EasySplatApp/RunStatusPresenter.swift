import AppKit
import Combine
import EasySplatCore
import OSLog
import UserNotifications

private let runStatusLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.easysplat.app",
    category: "RunStatus"
)

@MainActor
final class RunStatusPresenter {
    enum RunOutcome: Equatable {
        case finished, failed, stopped
    }

    nonisolated static let completionSoundName = "Tink"

    private let model: AppModel
    private let preferences: AppPreferences
    private let statusItem: RunStatusItemController?
    private let isUserAttending: () -> Bool
    private var cancellables: Set<AnyCancellable> = []
    private var wasRunActive = false
    private var sawCompletionDuringRun = false
    private var sawFailureDuringRun = false
    private var previousStage: PipelineStage?
    private var previousLastError: String?
    private var hasRequestedAuthorization = false
    private var lastDrawnPercent: Int?
    private let dockProgressView = DockProgressView()

    init(
        model: AppModel,
        preferences: AppPreferences = .shared,
        statusBar: (any RunStatusBarHosting)? = nil,
        isUserAttending: @escaping () -> Bool
    ) {
        self.model = model
        self.preferences = preferences
        self.statusItem = statusBar.map { RunStatusItemController(host: $0) }
        self.isUserAttending = isUserAttending

        model.$isRunActive
            .removeDuplicates()
            .sink { [weak self] isActive in
                guard let self, isActive != wasRunActive else { return }
                wasRunActive = isActive
                if isActive { runDidStart() } else { runDidEnd() }
            }
            .store(in: &cancellables)

        model.$stage
            .combineLatest(model.$progress, model.$isRunActive)
            .sink { [weak self] stage, progress, isActive in
                guard let self else { return }
                if isActive, stage == .done, previousStage != .done {
                    sawCompletionDuringRun = true
                }
                previousStage = stage
                updateDockProgress(stage: stage, progress: progress, isRunActive: isActive)
            }
            .store(in: &cancellables)

        model.$lastError
            .sink { [weak self] lastError in
                guard let self else { return }
                if wasRunActive,
                   previousLastError == nil,
                   let lastError,
                   !lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sawFailureDuringRun = true
                }
                previousLastError = lastError
            }
            .store(in: &cancellables)

        // objectWillChange fires BEFORE the property actually changes (thanks Combine)
        model.objectWillChange
            .merge(with: preferences.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &cancellables)
    }

    nonisolated static func outcome(sawFailure: Bool, sawCompletion: Bool) -> RunOutcome {
        if sawFailure { return .failed }
        return sawCompletion ? .finished : .stopped
    }

    nonisolated static func shouldNotify(isUserAttending: Bool, outcome: RunOutcome) -> Bool {
        !isUserAttending && outcome != .stopped
    }

    nonisolated static func notificationTitle(for outcome: RunOutcome) -> String? {
        switch outcome {
        case .finished: "Splat ready"
        case .failed: "Couldn’t finish this splat"
        case .stopped: nil
        }
    }

    private var notificationsAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    private func runDidStart() {
        sawCompletionDuringRun = false
        sawFailureDuringRun = false
        guard notificationsAvailable, !hasRequestedAuthorization else { return }
        hasRequestedAuthorization = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
            if let error {
                runStatusLogger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            } else if !granted {
                runStatusLogger.notice("Notification authorization declined")
            }
        }
    }

    private func runDidEnd() {
        setDockProgress(nil)
        statusItem?.apply(nil)
        RunStopRequest.shared.isPending = false
        let outcome = Self.outcome(sawFailure: sawFailureDuringRun, sawCompletion: sawCompletionDuringRun)
        if Self.shouldPlayCompletionSound(
            isEnabled: preferences.playsCompletionSound,
            isAppActive: NSApp.isActive,
            outcome: outcome,
            interfaceSoundsEnabled: Self.interfaceSoundsEnabled
        ) {
            NSSound(named: Self.completionSoundName)?.play()
        }
        guard Self.shouldNotify(isUserAttending: isUserAttending(), outcome: outcome),
              let title = Self.notificationTitle(for: outcome),
              notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        if let projectTitle { content.body = projectTitle }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                runStatusLogger.error("Notification delivery failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private var projectTitle: String? {
        model.runWorkspaceProjectURL == nil ? nil : Self.runTitle(model)
    }

    func refreshStatusItem(now: Date = Date()) {
        statusItem?.apply(Self.statusItemDisplay(model: model, preferences: preferences, now: now))
    }

    static func statusItemDisplay(
        model: AppModel,
        preferences: AppPreferences,
        now: Date
    ) -> RunStatusItemDisplay? {
        guard preferences.showsMenuBarProgress,
              isPipelineRun(model),
              !model.isStopping,
              model.lastError == nil else { return nil }
        let phase = model.stage.map(ProcessingPhase.forStage) ?? .prepare
        let input = model.backgroundRun?.presentation.currentInput ?? model.currentInput
        return RunStatusItemDisplay(
            projectTitle: runTitle(model),
            phrase: phase.phrase(isDataset: input?.isDataset == true),
            fraction: ProcessingView.phaseProgress(
                stage: model.stage, progress: model.progress, substep: model.runSubstep
            ),
            remaining: model.trainingTimeLeftText(now: now)
        )
    }

    static func isPipelineRun(_ model: AppModel) -> Bool {
        model.isRunActive && (model.backgroundRun != nil || model.viewState == .processing)
    }

    private static func runTitle(_ model: AppModel) -> String {
        guard let projectURL = model.runWorkspaceProjectURL else { return AppModel.newCaptureTitle }
        if let summary = model.projectSummaries.first(where: { ProjectSummary.hasSameLocation($0.url, projectURL) }) {
            return summary.title
        }
        return projectURL.deletingPathExtension().lastPathComponent
    }

    nonisolated static func shouldPlayCompletionSound(
        isEnabled: Bool,
        isAppActive: Bool,
        outcome: RunOutcome,
        interfaceSoundsEnabled: Bool
    ) -> Bool {
        isEnabled && !isAppActive && outcome == .finished && interfaceSoundsEnabled
    }

    nonisolated static var interfaceSoundsEnabled: Bool {
        let value = UserDefaults(suiteName: "com.apple.systemsound")?.object(forKey: "com.apple.sound.uiaudio.enabled")
        return (value as? NSNumber)?.boolValue ?? true
    }

    private func updateDockProgress(stage: PipelineStage?, progress: Double?, isRunActive: Bool) {
        let fraction = isRunActive ? ProcessingView.phaseProgress(stage: stage, progress: progress) : nil
        setDockProgress(fraction)
    }

    private func setDockProgress(_ fraction: Double?) {
        guard let fraction else {
            if lastDrawnPercent != nil {
                lastDrawnPercent = nil
                NSApp.dockTile.contentView = nil
                NSApp.dockTile.display()
            }
            return
        }
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        guard percent != lastDrawnPercent else { return }
        lastDrawnPercent = percent
        dockProgressView.progress = Double(percent) / 100
        if NSApp.dockTile.contentView !== dockProgressView {
            NSApp.dockTile.contentView = dockProgressView
        }
        NSApp.dockTile.display()
    }
}

private final class DockProgressView: NSView {
    var progress: Double = 0

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)

        let barHeight = bounds.height * 0.07
        let horizontalInset = bounds.width * 0.14
        let track = NSRect(
            x: horizontalInset,
            y: bounds.height * 0.08,
            width: bounds.width - horizontalInset * 2,
            height: barHeight
        )
        let radius = barHeight / 2

        let trackPath = NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius)
        NSColor.white.withAlphaComponent(0.9).setFill()
        trackPath.fill()
        NSColor.black.withAlphaComponent(0.25).setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()

        let clamped = min(max(progress, 0), 1)
        guard clamped > 0 else { return }
        let fill = NSRect(x: track.minX, y: track.minY, width: track.width * clamped, height: track.height)
        NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).addClip()
        NSColor.controlAccentColor.setFill()
        fill.fill()
    }
}
