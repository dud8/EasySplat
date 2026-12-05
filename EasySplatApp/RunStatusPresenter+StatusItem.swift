import AppKit
import Combine
import Foundation

struct RunStatusItemDisplay: Equatable {
    var projectTitle: String
    var phrase: String
    var fraction: Double?
    var remaining: String?

    var percent: Int? {
        fraction.map { Int((min(max($0, 0), 1) * 100).rounded()) }
    }

    var accessibilityTitle: String {
        let progress = percent.map { ", \($0) percent" } ?? ""
        return "EasySplat: \(phrase)\(progress)"
    }

    var phaseLine: String {
        guard let remaining, let first = remaining.first else { return phrase }
        return "\(phrase), \(first.lowercased())\(remaining.dropFirst())"
    }
}

@MainActor
protocol RunStatusBarHosting: AnyObject {
    func makeItem() -> any RunStatusItemHandle
    func removeItem(_ item: any RunStatusItemHandle)
}

@MainActor
protocol RunStatusItemHandle: AnyObject {
    func show(_ display: RunStatusItemDisplay)
}

@MainActor
final class RunStatusItemController {
    nonisolated static let minimumUpdateInterval: TimeInterval = 0.5

    typealias Scheduler = (TimeInterval, @escaping @MainActor () -> Void) -> AnyCancellable

    private let host: any RunStatusBarHosting
    private let now: () -> Date
    private let schedule: Scheduler
    private(set) var item: (any RunStatusItemHandle)?
    private var shown: RunStatusItemDisplay?
    private var pending: RunStatusItemDisplay?
    private var lastShownAt: Date?
    private var trailingUpdate: AnyCancellable?

    init(
        host: any RunStatusBarHosting,
        now: @escaping () -> Date = Date.init,
        schedule: @escaping Scheduler = RunStatusItemController.mainQueueScheduler
    ) {
        self.host = host
        self.now = now
        self.schedule = schedule
    }

    var isInstalled: Bool { item != nil }

    func apply(_ display: RunStatusItemDisplay?) {
        guard let display else {
            trailingUpdate = nil
            pending = nil
            shown = nil
            lastShownAt = nil
            if let item {
                host.removeItem(item)
                self.item = nil
            }
            return
        }
        let item = self.item ?? host.makeItem()
        self.item = item
        guard display != shown else { pending = nil; return }
        let moment = now()
        if let lastShownAt, moment.timeIntervalSince(lastShownAt) < Self.minimumUpdateInterval {
            pending = display
            guard trailingUpdate == nil else { return }
            let delay = Self.minimumUpdateInterval - moment.timeIntervalSince(lastShownAt)
            trailingUpdate = schedule(delay) { [weak self] in
                guard let self else { return }
                trailingUpdate = nil
                if let pending { apply(pending) }
            }
            return
        }
        pending = nil
        shown = display
        lastShownAt = moment
        item.show(display)
    }

    static let mainQueueScheduler: Scheduler = { delay, work in
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { work() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return AnyCancellable { timer.invalidate() }
    }
}

@MainActor
final class SystemRunStatusBar: RunStatusBarHosting {
    private let showApp: () -> Void
    private let requestStop: () -> Void

    init(showApp: @escaping () -> Void, requestStop: @escaping () -> Void) {
        self.showApp = showApp
        self.requestStop = requestStop
    }

    func makeItem() -> any RunStatusItemHandle {
        SystemRunStatusItem(showApp: showApp, requestStop: requestStop)
    }

    func removeItem(_ item: any RunStatusItemHandle) {
        (item as? SystemRunStatusItem)?.remove()
    }
}

@MainActor
private final class SystemRunStatusItem: NSObject, RunStatusItemHandle {
    private let statusItem: NSStatusItem
    private let titleItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let phaseItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let showApp: () -> Void
    private let requestStop: () -> Void
    private var drawnPercent: Int?? = .none

    init(showApp: @escaping () -> Void, requestStop: @escaping () -> Void) {
        self.showApp = showApp
        self.requestStop = requestStop
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        let menu = NSMenu()
        menu.autoenablesItems = false
        titleItem.isEnabled = false
        phaseItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(phaseItem)
        menu.addItem(.separator())
        let show = NSMenuItem(title: "Show EasySplat", action: #selector(showAppAction(_:)), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        let stop = NSMenuItem(title: "Stop Run…", action: #selector(stopAction(_:)), keyEquivalent: "")
        stop.target = self
        menu.addItem(stop)
        statusItem.menu = menu
    }

    func show(_ display: RunStatusItemDisplay) {
        titleItem.title = display.projectTitle
        phaseItem.title = display.phaseLine
        if drawnPercent != .some(display.percent) {
            drawnPercent = .some(display.percent)
            statusItem.button?.image = RunStatusRingImage.make(fraction: display.fraction)
        }
        statusItem.button?.setAccessibilityTitle(display.accessibilityTitle)
        statusItem.button?.toolTip = display.phaseLine
    }

    func remove() { NSStatusBar.system.removeStatusItem(statusItem) }
    @objc private func showAppAction(_ sender: Any?) { showApp() }
    @objc private func stopAction(_ sender: Any?) { requestStop() }
}

enum RunStatusRingImage {
    nonisolated static let size = NSSize(width: 16, height: 16)
    nonisolated static let lineWidth: CGFloat = 2
    nonisolated static let radius: CGFloat = 5.5
    nonisolated static let trackAlpha: CGFloat = 0.3
    nonisolated static let indeterminateFraction = 0.75

    static func make(fraction: Double?) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            draw(fraction: fraction, in: rect)
            return true
        }
        image.isTemplate = true
        return image
    }

    static func draw(fraction: Double?, in rect: NSRect) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lineWidth
        NSColor.black.withAlphaComponent(trackAlpha).setStroke()
        track.stroke()

        let filled = min(max(fraction ?? indeterminateFraction, 0), 1)
        guard filled > 0 else { return }
        let arc = NSBezierPath()
        arc.appendArc(
            withCenter: center, radius: radius,
            startAngle: 90, endAngle: 90 - 360 * filled, clockwise: true
        )
        arc.lineWidth = lineWidth
        arc.lineCapStyle = filled < 1 ? .round : .butt
        NSColor.black.setStroke()
        arc.stroke()
    }
}

@MainActor
final class RunStopRequest: ObservableObject {
    static let shared = RunStopRequest()
    @Published var isPending = false
}
