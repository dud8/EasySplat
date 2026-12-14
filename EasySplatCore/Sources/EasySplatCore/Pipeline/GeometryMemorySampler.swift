import Foundation

#if os(macOS)
import Darwin

final class GeometryMemorySampler: @unchecked Sendable {
    private enum RunState {
        case stopped
        case running(DispatchSourceTimer)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    private let queue = DispatchQueue(label: "com.easysplat.geometry-memory")
    private let rootPID: pid_t
    private let sampleInterval: TimeInterval
    private var runState: RunState = .stopped
    private var peakBytes: Int64 = 0
    private var childPIDBuffer = [pid_t](repeating: 0, count: 64)

    init(rootPID: pid_t = getpid(), sampleInterval: TimeInterval = 0.25) {
        self.rootPID = rootPID
        self.sampleInterval = max(0.001, sampleInterval)
    }

    func start() {
        queue.sync {
            guard !runState.isRunning else { return }
            peakBytes = 0

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + sampleInterval,
                repeating: sampleInterval,
                leeway: .milliseconds(5)
            )
            timer.setEventHandler { [weak self] in
                self?.sampleLocked()
            }
            runState = .running(timer)
            sampleLocked()
            timer.resume()
        }
    }

    func sampledPeak() -> Int64? {
        queue.sync {
            guard runState.isRunning else { return peakBytes > 0 ? peakBytes : nil }
            sampleLocked()
            return peakBytes > 0 ? peakBytes : nil
        }
    }

    func stop() -> Int64? {
        queue.sync {
            guard case .running(let timer) = runState else { return peakBytes > 0 ? peakBytes : nil }
            sampleLocked()
            runState = .stopped
            timer.setEventHandler {}
            timer.cancel()
            return peakBytes > 0 ? peakBytes : nil
        }
    }

    func cancel() {
        _ = stop()
    }

    deinit {
        if case .running(let timer) = runState {
            timer.setEventHandler {}
            timer.cancel()
        }
    }

    private func sampleLocked() {
        guard runState.isRunning,
              let currentBytes = Self.processTreePhysicalFootprintBytes(
                  rootPID: rootPID,
                  childPIDBuffer: &childPIDBuffer
              ) else {
            return
        }
        peakBytes = max(peakBytes, currentBytes)
    }

    private static func processTreePhysicalFootprintBytes(
        rootPID: pid_t,
        childPIDBuffer: inout [pid_t]
    ) -> Int64? {
        var pending = [rootPID]
        var visited = Set<pid_t>()
        var total: UInt64 = 0
        var measuredProcess = false

        while let pid = pending.popLast() {
            guard pid > 0, visited.insert(pid).inserted else { continue }
            appendChildPIDs(of: pid, visited: visited, to: &pending, scratch: &childPIDBuffer)
            guard let footprint = physicalFootprintBytes(of: pid) else { continue }
            measuredProcess = true
            let addition = total.addingReportingOverflow(footprint)
            total = addition.overflow ? UInt64.max : addition.partialValue
        }

        guard measuredProcess else { return nil }
        return Int64(min(total, UInt64(Int64.max)))
    }

    private static func physicalFootprintBytes(of pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        return usage.ri_phys_footprint
    }

    private static func appendChildPIDs(
        of parent: pid_t,
        visited: Set<pid_t>,
        to pending: inout [pid_t],
        scratch: inout [pid_t]
    ) {
        var capacity = scratch.count
        while true {
            let count = scratch.withUnsafeMutableBytes { buffer in
                proc_listchildpids(parent, buffer.baseAddress, Int32(buffer.count))
            }
            guard count > 0 else { return }
            let listed = Int(count)
            if listed < capacity || capacity >= 8_192 {
                for index in 0..<min(listed, scratch.count) {
                    let child = scratch[index]
                    if child > 0, !visited.contains(child) {
                        pending.append(child)
                    }
                }
                return
            }
            capacity *= 2
            scratch = [pid_t](repeating: 0, count: capacity)
        }
    }
}
#endif
