import Foundation
import Metal
import os

fileprivate let log =
    Logger(subsystem: Bundle.module.bundleIdentifier ?? "MetalSplatter",
           category: "MetalBuffer")

class MetalBuffer<T> {
    enum Error: LocalizedError {
        case capacityGreatedThanMaxCapacity(requested: Int, max: Int)
        case bufferCreationFailed

        var errorDescription: String? {
            switch self {
            case .capacityGreatedThanMaxCapacity(let requested, let max):
                "Requested metal buffer size (\(requested)) exceeds device maximum (\(max))"
            case .bufferCreationFailed:
                "Failed to create metal buffer"
            }
        }
    }

    let device: MTLDevice
    private let capacityLimit: Int

    var capacity: Int = 0
    var count: Int = 0
    var buffer: MTLBuffer
    var values: UnsafeMutablePointer<T>

    init(device: MTLDevice, capacity: Int = 1, maximumCapacity: Int? = nil) throws {
        let capacity = max(capacity, 1)
        let deviceCapacity = Self.maxCapacity(for: device)
        let capacityLimit = min(maximumCapacity ?? deviceCapacity, deviceCapacity)
        guard capacity <= capacityLimit else {
            throw Error.capacityGreatedThanMaxCapacity(requested: capacity, max: capacityLimit)
        }

        self.device = device
        self.capacityLimit = capacityLimit

        self.capacity = capacity
        self.count = 0
        guard let buffer = device.makeBuffer(length: MemoryLayout<T>.stride * self.capacity,
                                             options: .storageModeShared) else {
            throw Error.bufferCreationFailed
        }
        self.buffer = buffer
        self.values = UnsafeMutableRawPointer(self.buffer.contents()).bindMemory(to: T.self, capacity: self.capacity)
    }

    static func maxCapacity(for device: MTLDevice) -> Int {
        device.maxBufferLength / MemoryLayout<T>.stride
    }

    var maxCapacity: Int {
        capacityLimit
    }

    func setCapacity(_ newCapacity: Int) throws {
        let newCapacity = max(newCapacity, 1)
        guard newCapacity != capacity else { return }
        guard newCapacity <= maxCapacity else {
            throw Error.capacityGreatedThanMaxCapacity(requested: newCapacity, max: maxCapacity)
        }

        log.info("Allocating a new buffer of size \(MemoryLayout<T>.stride) * \(newCapacity) = \(Float(MemoryLayout<T>.stride * newCapacity) / (1024.0 * 1024.0))mb")
        guard let newBuffer = device.makeBuffer(length: MemoryLayout<T>.stride * newCapacity,
                                                options: .storageModeShared) else {
            throw Error.bufferCreationFailed
        }
        let newValues = UnsafeMutableRawPointer(newBuffer.contents()).bindMemory(to: T.self, capacity: newCapacity)
        let newCount = min(count, newCapacity)
        if newCount > 0 {
            memcpy(newValues, values, MemoryLayout<T>.stride * newCount)
        }

        self.capacity = newCapacity
        self.count = newCount
        self.buffer = newBuffer
        self.values = newValues
    }

    func ensureCapacity(_ minimumCapacity: Int, geometricGrowth: Bool = false) throws {
        guard capacity < minimumCapacity else { return }
        guard geometricGrowth else {
            try setCapacity(minimumCapacity)
            return
        }
        guard minimumCapacity <= maxCapacity else {
            throw Error.capacityGreatedThanMaxCapacity(requested: minimumCapacity, max: maxCapacity)
        }
        let doubled = capacity.multipliedReportingOverflow(by: 2)
        let grown = doubled.overflow ? maxCapacity : min(doubled.partialValue, maxCapacity)
        try setCapacity(max(minimumCapacity, grown))
    }

    /// Assumes capacity is available
    /// Returns the index of the value
    @discardableResult
    func append(_ element: T) -> Int {
        (values + count).pointee = element
        defer { count += 1 }
        return count
    }

    /// Assumes capacity is available.
    /// Returns the index of the first values.
    @discardableResult
    func append(_ elements: [T]) -> Int {
        (values + count).update(from: elements, count: elements.count)
        defer { count += elements.count }
        return count
    }
}
