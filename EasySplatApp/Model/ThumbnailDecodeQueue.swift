import CoreGraphics
import Foundation
import os

enum ThumbnailDecodeLane: Sendable {
    /// .userInitiated: tiles and thumbnails on screen now
    case interactive
    /// .utility: strips, report thumbnails, fallback frames, anything not on screen yet
    case background
    /// .userInitiated: image header reads; small and I/O-bound
    case metadata
}

/// the one app-wide gate for blocking image work. operation queues, so waiting work holds no thread
/// and cancelling a task drops its queued operation.
final class ThumbnailDecodeQueue: @unchecked Sendable {
    static let shared = ThumbnailDecodeQueue()

    private let interactive = ThumbnailDecodeQueue.makeQueue("com.easysplat.decode.interactive", qos: .userInitiated)
    private let background = ThumbnailDecodeQueue.makeQueue("com.easysplat.decode.background", qos: .utility)
    private let metadata = ThumbnailDecodeQueue.makeQueue("com.easysplat.decode.metadata", qos: .userInitiated)

    private init() {
        applyBudget(isConstrained: SystemConditions.isConstrainedNow)
    }

    var interactiveWidth: Int { interactive.maxConcurrentOperationCount }
    var backgroundWidth: Int { background.maxConcurrentOperationCount }
    var metadataWidth: Int { metadata.maxConcurrentOperationCount }

    /// nil without running `work` when the task is cancelled before the operation starts.
    /// a started operation runs to completion and its value comes back; callers re-check Task.isCancelled.
    func run<T: Sendable>(_ lane: ThumbnailDecodeLane, _ work: @escaping @Sendable () -> T?) async -> T? {
        if Task.isCancelled { return nil }
        let queue = queue(for: lane)
        let box = OperationBox<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                let operation = BlockOperation()
                operation.addExecutionBlock {
                    guard !box.isOperationCancelled else { return }
                    box.store(work())
                }
                guard box.install(operation) else {
                    continuation.resume(returning: nil)
                    return
                }
                // the only resumer from here on; it also runs for an operation cancelled before it started
                operation.completionBlock = {
                    continuation.resume(returning: box.finish())
                }
                queue.addOperation(operation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func applyBudget(isConstrained: Bool) {
        let widths = Self.widths(
            physicalMemory: SystemConditions.physicalMemoryBytes,
            activeProcessors: ProcessInfo.processInfo.activeProcessorCount,
            isConstrained: isConstrained
        )
        interactive.maxConcurrentOperationCount = widths.interactive
        background.maxConcurrentOperationCount = widths.background
        metadata.maxConcurrentOperationCount = widths.metadata
    }

    nonisolated static func widths(
        physicalMemory: UInt64,
        activeProcessors: Int,
        isConstrained: Bool
    ) -> (interactive: Int, background: Int, metadata: Int) {
        if isConstrained { return (1, 1, 2) }
        let gib: UInt64 = 1024 * 1024 * 1024
        let interactive = if physicalMemory <= gib * 17 / 2 {
            2
        } else if physicalMemory <= gib * 33 / 2 {
            3
        } else {
            min(8, max(2, activeProcessors / 2))
        }
        return (interactive, 2, max(2, activeProcessors))
    }

    private func queue(for lane: ThumbnailDecodeLane) -> OperationQueue {
        switch lane {
        case .interactive: interactive
        case .background: background
        case .metadata: metadata
        }
    }

    private static func makeQueue(_ name: String, qos: QualityOfService) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.qualityOfService = qos
        return queue
    }
}

private final class OperationBox<T: Sendable>: @unchecked Sendable {
    private enum State {
        case pending
        case installed(BlockOperation, result: T?)
        case cancelled
        case finished(T?)
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: .pending)

    var isOperationCancelled: Bool {
        state.withLockUnchecked { current in
            switch current {
            case .cancelled: true
            case .installed(let operation, _): operation.isCancelled
            case .pending, .finished: false
            }
        }
    }

    /// false when the task was cancelled before the operation existed.
    func install(_ operation: BlockOperation) -> Bool {
        state.withLockUnchecked { current in
            guard case .pending = current else { return false }
            current = .installed(operation, result: nil)
            return true
        }
    }

    func cancel() {
        let operation = state.withLockUnchecked { current -> BlockOperation? in
            switch current {
            case .pending:
                current = .cancelled
                return nil
            case .installed(let operation, _):
                current = .cancelled
                return operation
            case .cancelled, .finished:
                return nil
            }
        }
        operation?.cancel()
    }

    func store(_ value: T?) {
        state.withLockUnchecked { current in
            guard case .installed(let operation, _) = current else { return }
            current = .installed(operation, result: value)
        }
    }

    func finish() -> T? {
        state.withLockUnchecked { current in
            switch current {
            case .installed(_, let result):
                current = .finished(result)
                return result
            case .finished(let result):
                return result
            case .pending, .cancelled:
                return nil
            }
        }
    }
}

extension CaptureThumbnailCache {
    /// a cache hit returns without a queue hop; a miss decodes on `lane` and coalesces concurrent callers.
    func image(at url: URL, maxPixelSize: Int, lane: ThumbnailDecodeLane) async -> CGImage? {
        await coalescedImage(at: url, maxPixelSize: maxPixelSize, lane: lane)
    }

    func aspectRatio(at url: URL, lane: ThumbnailDecodeLane) async -> CGFloat? {
        await ThumbnailDecodeQueue.shared.run(lane) {
            self.aspectRatio(at: url)
        }
    }
}
