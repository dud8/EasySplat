import AppKit
import Combine
import os

/// thermal state, low power mode, memory pressure, main-window visibility, display sleep and wake.
/// a singleton rather than AppModel state, so a change here never invalidates the whole model tree.
@MainActor
final class SystemConditions: ObservableObject {
    static let shared = SystemConditions()

    enum MemoryPressure: Int, Comparable, Sendable {
        case normal = 0, warning = 1, critical = 2
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    @Published private(set) var thermalState: ProcessInfo.ThermalState
    @Published private(set) var isLowPowerModeEnabled: Bool
    /// thermalState >= .serious || isLowPowerModeEnabled. the one threshold used everywhere (never .fair).
    @Published private(set) var isConstrained: Bool
    @Published private(set) var memoryPressure: MemoryPressure = .normal
    /// main window occlusionState contains .visible && !isMiniaturized && !NSApp.isHidden && !areScreensAsleep.
    /// true until attach(mainWindow:) is called (tests, launch).
    @Published private(set) var isMainWindowVisible: Bool = true
    @Published private(set) var areScreensAsleep: Bool = false
    /// +1 on every NSWorkspace.didWakeNotification. lastSleepDuration and lastWakeAt are set before the increment.
    @Published private(set) var wakeCount: Int = 0
    private(set) var lastSleepDuration: TimeInterval = 0
    private(set) var lastWakeAt: Date?

    nonisolated static let memoryPressureDidChange = Notification.Name("EasySplat.SystemConditions.memoryPressureDidChange")
    nonisolated static let constraintsDidChange = Notification.Name("EasySplat.SystemConditions.constraintsDidChange")
    nonisolated static let physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory

    nonisolated static var isConstrainedNow: Bool {
        let info = ProcessInfo.processInfo
        return isConstrained(thermal: info.thermalState, lowPower: info.isLowPowerModeEnabled)
    }

    nonisolated static var memoryPressureNow: MemoryPressure {
        pressureSnapshot.withLock { $0 }
    }

    nonisolated static var isLowMemoryMachine: Bool {
        physicalMemoryBytes <= UInt64(8.5 * 1024 * 1024 * 1024)
    }

    nonisolated private static let pressureSnapshot = OSAllocatedUnfairLock(initialState: MemoryPressure.normal)

    private var observers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private weak var mainWindow: NSWindow?
    private var memorySource: (any DispatchSourceMemoryPressure)?
    private var willSleepAt: Date?

    private init() {
        let info = ProcessInfo.processInfo
        thermalState = info.thermalState
        isLowPowerModeEnabled = info.isLowPowerModeEnabled
        isConstrained = Self.isConstrained(thermal: info.thermalState, lowPower: info.isLowPowerModeEnabled)
        // the source below reports changes only; a launch already under pressure starts from the kernel's level
        let launchPressure = Self.currentKernelMemoryPressure()
        memoryPressure = launchPressure
        Self.pressureSnapshot.withLock { $0 = launchPressure }

        let center = NotificationCenter.default
        // both post on whatever thread changed the state
        for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.refreshPowerState() }
            })
        }
        observe(center, NSApplication.didHideNotification) { $0.updateMainWindowVisibility() }
        observe(center, NSApplication.didUnhideNotification) { $0.updateMainWindowVisibility() }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.setScreensAsleep(true) }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.setScreensAsleep(false) }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.willSleepAt = Date() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.didWake() }

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                guard let event = self.memorySource?.data else { return }
                self.memoryPressureChanged(event)
            }
        }
        memorySource = source
        source.resume()
    }

    func attach(mainWindow window: NSWindow) {
        if mainWindow === window, !windowObservers.isEmpty {
            updateMainWindowVisibility()
            return
        }
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        mainWindow = window
        let names = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in names {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated { self.updateMainWindowVisibility() }
            })
        }
        updateMainWindowVisibility()
    }

    // same levels as the dispatch source: 2 warning, 4 critical
    nonisolated private static func currentKernelMemoryPressure() -> MemoryPressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .normal }
        switch level {
        case 4: return .critical
        case 2: return .warning
        default: return .normal
        }
    }

    nonisolated private static func isConstrained(thermal: ProcessInfo.ThermalState, lowPower: Bool) -> Bool {
        thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue || lowPower
    }

    private func observe(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        _ action: @escaping @MainActor @Sendable (SystemConditions) -> Void
    ) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { action(self) }
        })
    }

    private func refreshPowerState() {
        let info = ProcessInfo.processInfo
        let thermal = info.thermalState
        let lowPower = info.isLowPowerModeEnabled
        let constrained = Self.isConstrained(thermal: thermal, lowPower: lowPower)
        if thermal != thermalState { thermalState = thermal }
        if lowPower != isLowPowerModeEnabled { isLowPowerModeEnabled = lowPower }
        guard constrained != isConstrained else { return }
        isConstrained = constrained
        ThumbnailDecodeQueue.shared.applyBudget(isConstrained: constrained)
        NotificationCenter.default.post(
            name: Self.constraintsDidChange,
            object: nil,
            userInfo: ["isConstrained": constrained]
        )
    }

    private func memoryPressureChanged(_ event: DispatchSource.MemoryPressureEvent) {
        let level: MemoryPressure = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
        Self.pressureSnapshot.withLock { $0 = level }
        guard level != memoryPressure else { return }
        memoryPressure = level
        NotificationCenter.default.post(
            name: Self.memoryPressureDidChange,
            object: nil,
            userInfo: ["level": level.rawValue]
        )
    }

    private func setScreensAsleep(_ asleep: Bool) {
        if asleep != areScreensAsleep { areScreensAsleep = asleep }
        updateMainWindowVisibility()
    }

    private func didWake() {
        let now = Date()
        lastSleepDuration = willSleepAt.map { now.timeIntervalSince($0) } ?? 0
        lastWakeAt = now
        willSleepAt = nil
        wakeCount += 1
    }

    private func updateMainWindowVisibility() {
        let visible = mainWindow?.isVisibleToUser ?? true
        if visible != isMainWindowVisible { isMainWindowVisible = visible }
    }
}

@MainActor
extension NSWindow {
    var isVisibleToUser: Bool {
        occlusionState.contains(.visible)
            && !isMiniaturized
            && !(NSApp?.isHidden ?? false)
            && !SystemConditions.shared.areScreensAsleep
    }

    /// current value first, then changes only, delivered on the main thread.
    func visibilityPublisher() -> AnyPublisher<Bool, Never> {
        let center = NotificationCenter.default
        let notifications = Publishers.MergeMany([
            center.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: self),
            center.publisher(for: NSWindow.didMiniaturizeNotification, object: self),
            center.publisher(for: NSWindow.didDeminiaturizeNotification, object: self),
            center.publisher(for: NSApplication.didHideNotification, object: nil),
            center.publisher(for: NSApplication.didUnhideNotification, object: nil)
        ])
        .map { _ in () }
        // $areScreensAsleep fires in willSet; the hop to main below reads the settled value
        return notifications
            .merge(with: SystemConditions.shared.$areScreensAsleep.map { _ in () })
            .receive(on: DispatchQueue.main)
            .map { [weak self] _ in
                MainActor.assumeIsolated { self?.isVisibleToUser ?? false }
            }
            .prepend(isVisibleToUser)
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
