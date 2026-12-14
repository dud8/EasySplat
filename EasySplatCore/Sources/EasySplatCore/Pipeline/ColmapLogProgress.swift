import Foundation

final class ColmapFeatureProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction: Double = 0

    func ingest(_ line: String) -> (fraction: Double, message: String)? {
        guard let parsed = Self.parseProcessedFile(line) else { return nil }
        let (done, total) = parsed
        guard total > 0 else { return nil }
        let rawFraction = Double(done) / Double(total)
        let fraction = max(0, min(0.99, rawFraction))

        lock.lock()
        defer { lock.unlock() }
        guard fraction > lastFraction else { return nil }
        lastFraction = fraction
        return (fraction, "Finding features (\(done)/\(total))")
    }

    private static func parseProcessedFile(_ line: String) -> (done: Int, total: Int)? {
        guard let range = line.range(of: "Processed file [") else { return nil }
        let afterLeft = range.upperBound
        guard let right = line[afterLeft...].firstIndex(of: "]") else { return nil }
        let inside = line[afterLeft..<right]
        let parts = inside.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let done = Int(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
              let total = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return (done, total)
    }
}

final class ColmapMatchingProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastFraction: Double = 0

    func ingest(_ line: String) -> (fraction: Double, message: String)? {
        guard let parsed = Self.parseProcessingBlock(line) else { return nil }
        let (outerIndex, outerTotal, innerIndex, innerTotal) = parsed
        guard outerIndex > 0, outerTotal > 0, innerIndex > 0, innerTotal > 0 else { return nil }

        let (totalBlocks, overflow) = outerTotal.multipliedReportingOverflow(by: innerTotal)
        guard !overflow, outerIndex <= outerTotal, innerIndex <= innerTotal else { return nil }

        let currentIndex = (outerIndex - 1) * innerTotal + (innerIndex - 1)
        let completedBlocks = currentIndex + 1
        let rawFraction = Double(completedBlocks) / Double(totalBlocks)
        let fraction = max(0, min(0.99, rawFraction))

        lock.lock()
        defer { lock.unlock() }
        guard fraction > lastFraction else { return nil }
        lastFraction = fraction
        let message = "Matching views (block \(completedBlocks)/\(totalBlocks), tile \(outerIndex)/\(outerTotal) x \(innerIndex)/\(innerTotal))"
        return (fraction, message)
    }

    private static func parseProcessingBlock(_ line: String) -> (outerIndex: Int, outerTotal: Int, innerIndex: Int, innerTotal: Int)? {
        guard let range = line.range(of: "Processing block [") else { return nil }
        let afterLeft = range.upperBound
        guard let right = line[afterLeft...].firstIndex(of: "]") else { return nil }
        let inside = line[afterLeft..<right]
        let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        func parseFraction(_ part: Substring) -> (Int, Int)? {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            let pair = trimmed.split(separator: "/", omittingEmptySubsequences: false)
            guard pair.count == 2,
                  let a = Int(pair[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                  let b = Int(pair[1].trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return (a, b)
        }

        guard let outer = parseFraction(parts[0]),
              let inner = parseFraction(parts[1]) else { return nil }
        return (outer.0, outer.1, inner.0, inner.1)
    }
}

final class ColmapMappingProgressTracker: @unchecked Sendable {
    private static let globalRefinementMarker = "Retriangulation and Global bundle adjustment"

    private let lock = NSLock()
    private let totalImages: Int
    private var lastFraction: Double = 0
    private var lastMessage = ""
    private var lastRegisteredCount = 0
    private var recordedGlobalRefinementInvocationCount = 0

    init(totalImages: Int) {
        self.totalImages = totalImages
    }

    var globalRefinementInvocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedGlobalRefinementInvocationCount
    }

    func ingest(_ line: String) -> (fraction: Double, message: String)? {
        let denom = max(totalImages, 1)
        lock.lock()
        defer { lock.unlock() }
        if line.contains(Self.globalRefinementMarker) {
            recordedGlobalRefinementInvocationCount += 1
            let registered = lastRegisteredCount
            guard registered > 0 else { return nil }
            return update(
                fraction: lastFraction,
                message: "Adjusting cameras (\(registered)/\(denom) registered)",
                allowsSameFraction: true
            )
        }

        if line.contains("Keeping successful reconstruction") {
            return update(
                fraction: max(lastFraction, 0.95),
                message: "Solving cameras (finalizing reconstruction)",
                allowsSameFraction: true
            )
        }

        guard let numRegistered = Self.parseNumRegistered(line) else { return nil }
        let rawFraction = Double(numRegistered) / Double(denom)
        let fraction = max(0, min(0.95, rawFraction * 0.95))
        lastRegisteredCount = max(lastRegisteredCount, numRegistered)
        return update(
            fraction: fraction,
            message: "Solving cameras (\(numRegistered)/\(denom) registered)",
            allowsSameFraction: true
        )
    }

    private func update(
        fraction: Double,
        message: String,
        allowsSameFraction: Bool = false
    ) -> (fraction: Double, message: String)? {
        let advances = fraction > lastFraction
            || (allowsSameFraction && fraction == lastFraction && message != lastMessage)
        guard advances else { return nil }
        lastFraction = fraction
        lastMessage = message
        return (fraction, message)
    }

    func ingestRegistrations(
        _ line: String,
        attempt: Int,
        imageNamesByID: [Int: String]
    ) -> [SfmImageRegistration] {
        lock.lock()
        defer { lock.unlock() }
        var confirmed: [SfmImageRegistration] = []
        func confirmPending() {
            guard let pending = pendingRegistration else { return }
            pendingRegistration = nil
            confirmed.append(pending)
        }
        func registration(imageID: Int, count: Int) -> SfmImageRegistration {
            SfmImageRegistration(
                attempt: attempt,
                modelIndex: modelIndex,
                imageID: imageID,
                imageName: imageNamesByID[imageID],
                registeredCount: count,
                totalImageCount: totalImages
            )
        }

        if let pair = Self.parseInitialPair(line) {
            pendingRegistration = nil
            modelIndex += 1
            confirmed.append(registration(imageID: pair.0, count: 1))
            pendingRegistration = registration(imageID: pair.1, count: 2)
            return confirmed
        }
        if line.contains("Could not register") {
            pendingRegistration = nil
            return confirmed
        }
        if let next = Self.parseRegisteringImage(line) {
            if let pending = pendingRegistration, next.alreadyRegistered >= pending.registeredCount {
                confirmPending()
            } else {
                pendingRegistration = nil
            }
            guard modelIndex >= 0 else { return confirmed }
            pendingRegistration = registration(
                imageID: next.imageID,
                count: next.alreadyRegistered + 1
            )
            return confirmed
        }
        if line.contains("bundle adjustment")
            || line.contains("Keeping successful reconstruction")
            || line.contains("Finding good initial image pair") {
            confirmPending()
        }
        return confirmed
    }

    private var pendingRegistration: SfmImageRegistration?
    private var modelIndex = -1

    private static func parseInitialPair(_ line: String) -> (Int, Int)? {
        guard let range = line.range(of: "Registering initial image pair #") else { return nil }
        let rest = line[range.upperBound...]
        let first = rest.prefix { $0.isNumber }
        guard let firstID = Int(first),
              let separator = rest.range(of: " and #") else { return nil }
        let second = rest[separator.upperBound...].prefix { $0.isNumber }
        guard let secondID = Int(second) else { return nil }
        return (firstID, secondID)
    }

    private static func parseRegisteringImage(_ line: String) -> (imageID: Int, alreadyRegistered: Int)? {
        guard let range = line.range(of: "Registering image #") else { return nil }
        let digits = line[range.upperBound...].prefix { $0.isNumber }
        guard let imageID = Int(digits), let count = parseNumRegistered(line) else { return nil }
        return (imageID, count)
    }

    private static func parseNumRegistered(_ line: String) -> Int? {
        guard let range = line.range(of: "num_reg_frames=") else { return nil }
        let after = line[range.upperBound...]
        let digits = after.prefix { $0.isNumber }
        return Int(digits)
    }
}
