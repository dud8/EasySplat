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
    // time alone changes the status (a stall, an estimate running out), and nothing publishes then
    nonisolated static let idleRefreshInterval: TimeInterval = 30
    nonisolated static let idleRefreshTolerance: TimeInterval = 10

    private struct ActiveRunTracking {
        var timer: Timer
        var lastFraction: Double?
        var lastPhase: ProcessingPhase?
    }

    private let model: AppModel
    private let preferences: AppPreferences
    private let statusItem: RunStatusItemController?
    private let isUserAttending: () -> Bool
    private var cancellables: Set<AnyCancellable> = []
    private var activeRun: ActiveRunTracking?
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

        // Drive lifecycle transitions directly from AppModel instead of racing Combine willSet streams.
        model.onRunLifecycleEvent = { [weak self] event in
            self?.handleLifecycleEvent(event)
        }
        if model.isRunActive {
            runDidStart()
            if model.isRunBackgroundable { requestNotificationsForRun() }
        }

        // A pipeline event changes several properties. Read the final state once.
        model.objectWillChange
            .merge(with: preferences.objectWillChange)
            .debounce(for: .zero, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &cancellables)
    }

    private func handleLifecycleEvent(_ event: AppModel.RunLifecycleEvent) {
        switch event {
        case .started:
            runDidStart()
        case .becameExecutable:
            requestNotificationsForRun()
        case .stageChanged:
            break
        case .ended(let outcome, let projectURL):
            runDidEnd(outcome: outcome, projectURL: projectURL)
        }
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
        activeRun?.timer.invalidate()
        let timer = Timer(timeInterval: Self.idleRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatusItem() }
        }
        timer.tolerance = Self.idleRefreshTolerance
        RunLoop.main.add(timer, forMode: .common)
        activeRun = ActiveRunTracking(timer: timer, lastFraction: nil, lastPhase: nil)
    }

    private func requestNotificationsForRun() {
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

    private func runDidEnd(outcome: RunOutcome, projectURL: URL?) {
        activeRun?.timer.invalidate()
        activeRun = nil
        setDockProgress(nil)
        statusItem?.apply(nil)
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
        if let projectURL {
            content.body = RunStatusItemDisplay.menuTitle(for: model.projectTitle(at: projectURL))
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                runStatusLogger.error("Notification delivery failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func refreshStatusItem(now: Date = Date()) {
        let active = Self.isPipelineRun(model) && model.lastError == nil && !model.isStopping
        if active {
            let phase = model.stage.map(ProcessingPhase.forStage)
            if var tracking = activeRun {
                if phase != tracking.lastPhase {
                    tracking.lastPhase = phase
                    tracking.lastFraction = nil
                }
                if let fraction = model.runStatus(now: now).fraction { tracking.lastFraction = fraction }
                activeRun = tracking
                setDockProgress(tracking.lastFraction)
            } else {
                setDockProgress(model.runStatus(now: now).fraction)
            }
        } else {
            setDockProgress(nil)
        }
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
        let status = model.runStatus(now: now)
        return RunStatusItemDisplay(
            projectTitle: model.runWorkspaceTitle,
            phrase: status.text,
            fraction: status.fraction,
            remaining: status.trailing
        )
    }

    static func isPipelineRun(_ model: AppModel) -> Bool {
        model.isPipelineRun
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

    private func setDockProgress(_ fraction: Double?) {
        guard let fraction else {
            if lastDrawnPercent != nil {
                lastDrawnPercent = nil
                NSApp.dockTile.contentView = nil
                NSApp.dockTile.display()
            }
            return
        }
        let percent = RunStatus.percent(fraction)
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
