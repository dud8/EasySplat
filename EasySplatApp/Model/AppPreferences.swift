import AppKit
import Combine
import EasySplatCore
import Foundation

@MainActor
final class AppPreferences: ObservableObject {
    enum Key {
        static let defaultDetail = "EasySplatDefaultDetail"
        static let performance = "EasySplatPerformance"
        static let completionSound = "EasySplatCompletionSound"
        static let menuBarProgress = "EasySplatMenuBarProgress"
        static let scrollGesture = "EasySplatViewerScrollGesture"
        static let invertsVerticalLook = "EasySplatViewerInvertsVerticalLook"
        static let recentProjectsClearedAt = "EasySplatRecentProjectsClearedAt"
    }

    enum ScrollGesture: String, CaseIterable, Identifiable, Sendable {
        case zoom
        case orbit

        var id: String { rawValue }

        var title: String {
            switch self {
            case .zoom: "Zoom"
            case .orbit: "Orbit"
            }
        }
    }

    nonisolated static let defaultDetailProfile = DetailProfile.balanced

    static let shared = AppPreferences(defaults: sharedDefaults)

    nonisolated(unsafe) private static let sharedDefaults: UserDefaults = {
        guard AppModel.isHostedByXCTest else { return .standard }
        let name = "EasySplatTests.Preferences.\(ProcessInfo.processInfo.processIdentifier)"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()

    nonisolated(unsafe) let defaults: UserDefaults

    @Published var defaultDetail: DetailProfile {
        didSet { defaults.set(defaultDetail.rawValue, forKey: Key.defaultDetail) }
    }
    @Published var performance: ResourcePolicy {
        didSet { defaults.set(performance.rawValue, forKey: Key.performance) }
    }
    @Published var playsCompletionSound: Bool {
        didSet { defaults.set(playsCompletionSound, forKey: Key.completionSound) }
    }
    @Published var showsMenuBarProgress: Bool {
        didSet { defaults.set(showsMenuBarProgress, forKey: Key.menuBarProgress) }
    }
    @Published var scrollGesture: ScrollGesture {
        didSet { defaults.set(scrollGesture.rawValue, forKey: Key.scrollGesture) }
    }
    @Published var invertsVerticalLook: Bool {
        didSet { defaults.set(invertsVerticalLook, forKey: Key.invertsVerticalLook) }
    }
    @Published var recentProjectsClearedAt: Date? {
        didSet { defaults.set(recentProjectsClearedAt, forKey: Key.recentProjectsClearedAt) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaultDetail = Self.storedDetail(in: defaults)
        performance = defaults.string(forKey: Key.performance).flatMap(ResourcePolicy.init(rawValue:))
            ?? .automatic
        playsCompletionSound = defaults.bool(forKey: Key.completionSound)
        showsMenuBarProgress = defaults.object(forKey: Key.menuBarProgress) as? Bool ?? true
        scrollGesture = Self.storedScrollGesture(in: defaults)
        invertsVerticalLook = defaults.bool(forKey: Key.invertsVerticalLook)
        recentProjectsClearedAt = defaults.object(forKey: Key.recentProjectsClearedAt) as? Date
    }

    func defaultDetail(memoryGB: Double) -> DetailProfile {
        Self.clampedDetail(defaultDetail, memoryGB: memoryGB)
    }

    nonisolated static func clampedDetail(_ detail: DetailProfile, memoryGB: Double) -> DetailProfile {
        let supported = HomeView.supportedDetailProfiles(memoryGB: memoryGB)
        if supported.contains(detail) { return detail }
        let order: [DetailProfile] = [.fast, .balanced, .highDetail]
        let rank = order.firstIndex(of: detail) ?? 0
        return order.prefix(rank).last(where: supported.contains) ?? .fast
    }

    func performance(memoryGB: Double) -> ResourcePolicy {
        Self.clampedPerformance(performance, memoryGB: memoryGB)
    }

    nonisolated static func clampedPerformance(_ policy: ResourcePolicy, memoryGB: Double) -> ResourcePolicy {
        let supported = RunPlanResolver.supports(resourcePolicy: policy, memoryGB: memoryGB) ? policy : .automatic
        return supported == .automatic && memoryGB <= 8.5 ? .conserveMemory : supported
    }

    nonisolated static var viewerScrollGesture: ScrollGesture {
        storedScrollGesture(in: sharedDefaults)
    }

    nonisolated static var viewerInvertsVerticalLook: Bool {
        sharedDefaults.bool(forKey: Key.invertsVerticalLook)
    }

    nonisolated static func scrollOrbitDelta(for event: NSEvent) -> CGSize? {
        guard viewerScrollGesture == .orbit, event.hasPreciseScrollingDeltas else { return nil }
        return event.isDirectionInvertedFromDevice
            ? CGSize(width: event.scrollingDeltaX, height: -event.scrollingDeltaY)
            : CGSize(width: -event.scrollingDeltaX, height: event.scrollingDeltaY)
    }

    nonisolated static func verticalLookDelta(_ deltaY: CGFloat) -> CGFloat {
        viewerInvertsVerticalLook ? -deltaY : deltaY
    }

    nonisolated private static func storedDetail(in defaults: UserDefaults) -> DetailProfile {
        defaults.string(forKey: Key.defaultDetail).flatMap(DetailProfile.init(rawValue:))
            ?? defaultDetailProfile
    }

    nonisolated private static func storedScrollGesture(in defaults: UserDefaults) -> ScrollGesture {
        defaults.string(forKey: Key.scrollGesture).flatMap(ScrollGesture.init(rawValue:)) ?? .zoom
    }
}
