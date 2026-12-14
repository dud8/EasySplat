import AppKit
import Combine
import Foundation

struct RunStatusItemDisplay: Equatable {
    var projectTitle: String
    var phrase: String
    var fraction: Double?
    var remaining: String?

    var percent: Int? {
        fraction.map(RunStatus.percent)
    }

    var accessibilityTitle: String {
        let progress = percent.map { ", \($0) percent" } ?? ""
        return "EasySplat: \(phrase)\(progress)"
    }

    var phaseLine: String {
        guard let remaining, let first = remaining.first else { return phrase }
        return "\(phrase), \(first.lowercased())\(remaining.dropFirst())"
    }

    nonisolated static let menuTitleLimit = 60

    // menu items and notification bodies never truncate on their own
    var menuTitle: String { Self.menuTitle(for: projectTitle) }

    nonisolated static func menuTitle(for title: String) -> String {
        let line = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard line.count > menuTitleLimit else { return line }
        return String(line.prefix(29)) + "…" + String(line.suffix(30))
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

    private enum State {
        case removed
        case shown(item: any RunStatusItemHandle, display: RunStatusItemDisplay, shownAt: Date)
        case throttled(
            item: any RunStatusItemHandle,
            shown: RunStatusItemDisplay,
            shownAt: Date,
            pending: RunStatusItemDisplay,
            timer: AnyCancellable
        )
    }

    private let host: any RunStatusBarHosting
    private let now: () -> Date
    private let schedule: Scheduler
    private var state: State = .removed

    init(
        host: any RunStatusBarHosting,
        now: @escaping () -> Date = Date.init,
        schedule: @escaping Scheduler = RunStatusItemController.mainQueueScheduler
    ) {
        self.host = host
        self.now = now
        self.schedule = schedule
    }

    var item: (any RunStatusItemHandle)? {
        switch state {
        case .removed: nil
        case .shown(let item, _, _), .throttled(let item, _, _, _, _): item
        }
    }

    var isInstalled: Bool { item != nil }

    func apply(_ display: RunStatusItemDisplay?) {
        guard let display else {
            if let item { host.removeItem(item) }
            state = .removed
            return
        }
        let moment = now()
        switch state {
        case .removed:
            let item = host.makeItem()
            state = .shown(item: item, display: display, shownAt: moment)
            item.show(display)
        case .shown(let item, let shown, let shownAt):
            guard display != shown else { return }
            let elapsed = moment.timeIntervalSince(shownAt)
            if elapsed < Self.minimumUpdateInterval {
                let timer = schedule(Self.minimumUpdateInterval - elapsed) { [weak self] in
                    self?.flushPendingUpdate()
                }
                state = .throttled(item: item, shown: shown, shownAt: shownAt, pending: display, timer: timer)
                return
            }
            state = .shown(item: item, display: display, shownAt: moment)
            item.show(display)
        case .throttled(let item, let shown, let shownAt, _, let timer):
            if display == shown {
                state = .shown(item: item, display: shown, shownAt: shownAt)
                return
            }
            state = .throttled(item: item, shown: shown, shownAt: shownAt, pending: display, timer: timer)
        }
    }

    private func flushPendingUpdate() {
        guard case .throttled(let item, let shown, let shownAt, let pending, _) = state else { return }
        state = .shown(item: item, display: shown, shownAt: shownAt)
        apply(pending)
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
        titleItem.title = display.menuTitle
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
    // stroke edges at 4 and 6 sit on whole pixels at 1x and 2x
    nonisolated static let radius: CGFloat = 5
    nonisolated static let trackAlpha: CGFloat = 0.3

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

        // no count draws the track alone; a made-up arc would read as real progress
        guard let fraction, fraction.isFinite else { return }
        let filled = min(max(fraction, 0), 1)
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

