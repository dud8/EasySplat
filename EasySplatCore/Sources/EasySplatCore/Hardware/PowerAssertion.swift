import Foundation

// idle system sleep only, let the display sleep
public protocol PowerAssertionManaging: Sendable {
    func beginPreventingIdleSleep(reason: String) -> PowerAssertionHandle
}

public protocol PowerAssertionHandle: Sendable {
    func release()
}

public struct SystemPowerAssertion: PowerAssertionManaging {
    public init() {}

    public func beginPreventingIdleSleep(reason: String) -> PowerAssertionHandle {
        let token = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: reason
        )
        return SystemPowerAssertionHandle(token: token)
    }
}

private final class SystemPowerAssertionHandle: PowerAssertionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    init(token: NSObjectProtocol) {
        self.token = token
    }

    func release() {
        lock.lock()
        let pending = token
        token = nil
        lock.unlock()
        if let pending {
            ProcessInfo.processInfo.endActivity(pending)
        }
    }

    deinit {
        release()
    }
}
