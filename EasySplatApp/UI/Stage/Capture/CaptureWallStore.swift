import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
final class CaptureWallStore {
    struct PhotoPlan: Equatable {
        let photos: [URL]
        let ratios: [CGFloat]
    }

    struct Snapshot: Equatable {
        var items: CaptureWallItems
        var layout: CaptureWallLayout
        var columnWidth: CGFloat
        var freeHeight: CGFloat
        var scrollOffset: CGFloat = 0
    }

    struct Tile: Hashable {
        let url: URL
        let pixelSize: Int
    }

    nonisolated static let decodeConcurrency = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount / 2))

    private(set) var plan: PhotoPlan?
    private(set) var images: [URL: CGImage] = [:]
    private(set) var revealed: Set<URL> = []

    private(set) var snapshot: Snapshot?
    private(set) var isFrozen = false
    private(set) var heldProjectURL: URL?
    private(set) var plannedAt: Date?
    private(set) var completedAt: Date?

    private var decoded: [URL: (image: CGImage, pixelSize: Int)] = [:]
    private var failed: Set<URL> = []
    private var rows: [[Tile]] = []
    private var planTask: Task<Void, Never>?
    private var decodeTask: Task<Void, Never>?
    private var decodeQueue: [Tile] = []

    var isHeld: Bool { heldProjectURL != nil }

    func isHeld(for projectURL: URL?) -> Bool {
        guard let heldProjectURL, let projectURL else { return false }
        return ProjectSummary.hasSameLocation(heldProjectURL, projectURL)
    }

    func plan(photos: [URL]) {
        if plan?.photos == photos || (planTask != nil && plannedFor == photos) { return }
        planTask?.cancel()
        planTask = nil
        guard !photos.isEmpty else {
            release()
            return
        }
        plannedFor = photos
        if plannedAt == nil { plannedAt = Date() }
        forget(keeping: Set(photos))
        let known = knownRatios
        let unknown = photos.filter { known[$0] == nil }
        if unknown.isEmpty {
            plan = PhotoPlan(photos: photos, ratios: photos.map { known[$0] ?? 4.0 / 3.0 })
            return
        }
        planTask = Task { [weak self] in
            let read = await CaptureThumbnailLoader.imageAspectRatios(unknown)
            guard !Task.isCancelled, let self else { return }
            for (url, ratio) in zip(unknown, read) {
                self.knownRatios[url] = ratio ?? 4.0 / 3.0
            }
            self.planTask = nil
            self.plan = PhotoPlan(photos: photos, ratios: photos.map { self.knownRatios[$0] ?? 4.0 / 3.0 })
        }
    }

    private var knownRatios: [URL: CGFloat] = [:]

    struct Ratios: Equatable {
        var values: [CGFloat]
        var isComplete: Bool
    }

    func ratios(for photos: [URL]) -> Ratios {
        if let plan, plan.photos == photos { return Ratios(values: plan.ratios, isComplete: true) }
        var complete = true
        let values = photos.map { url -> CGFloat in
            if let ratio = knownRatios[url] { return ratio }
            complete = false
            return 4.0 / 3.0
        }
        return Ratios(values: values, isComplete: complete)
    }

    private func forget(keeping photos: Set<URL>) {
        knownRatios = knownRatios.filter { photos.contains($0.key) }
        retainTiles(for: photos)
    }

    private func retainTiles(for photos: Set<URL>) {
        decoded = decoded.filter { photos.contains($0.key) }
        failed = failed.filter(photos.contains)
        if images.keys.contains(where: { !photos.contains($0) }) {
            images = images.filter { photos.contains($0.key) }
        }
        if revealed.contains(where: { !photos.contains($0) }) {
            revealed = revealed.filter(photos.contains)
        }
    }

    private var plannedFor: [URL]?

    func record(_ snapshot: Snapshot) {
        var snapshot = snapshot
        snapshot.scrollOffset = self.snapshot?.scrollOffset ?? 0
        guard !isFrozen, self.snapshot != snapshot else { return }
        self.snapshot = snapshot
    }

    func recordScroll(_ offset: CGFloat) {
        guard !isFrozen, snapshot != nil, snapshot?.scrollOffset != offset else { return }
        snapshot?.scrollOffset = offset
    }

    func freeze() {
        if snapshot != nil, !isFrozen { isFrozen = true }
    }

    func thaw() {
        if isFrozen, !isHeld { isFrozen = false }
    }

    func hold(for projectURL: URL) {
        guard heldProjectURL == nil, snapshot != nil || plan != nil else { return }
        heldProjectURL = projectURL
        if !isFrozen { isFrozen = true }
    }

    func release() {
        planTask?.cancel()
        decodeTask?.cancel()
        planTask = nil
        decodeTask = nil
        plannedFor = nil
        plannedAt = nil
        knownRatios = [:]
        completedAt = nil
        decoded = [:]
        failed = []
        rows = []
        decodeQueue = []
        snapshot = nil
        heldProjectURL = nil
        if isFrozen { isFrozen = false }
        if plan != nil { plan = nil }
        if !images.isEmpty { images = [:] }
        if !revealed.isEmpty { revealed = [] }
    }

    func request(rows: [[Tile]]) {
        guard rows != self.rows else { return }
        self.rows = rows
        // The shared thumbnail cache handles revisits. Keep strong references
        // only for the rows on screen and the rows immediately around them.
        retainTiles(for: Set(rows.joined().map(\.url)))
        let needed = rows.joined().filter { tile in
            guard !failed.contains(tile.url) else { return false }
            guard let existing = decoded[tile.url] else { return true }
            return existing.pixelSize < tile.pixelSize
        }
        if needed != decodeQueue {
            decodeQueue = needed
            startDecoding(needed)
        }
        reconcile()
    }

    private func startDecoding(_ tiles: [Tile]) {
        decodeTask?.cancel()
        guard !tiles.isEmpty else {
            decodeTask = nil
            return
        }
        decodeTask = Task { [weak self] in
            await withTaskGroup(of: (Tile, CGImage?).self) { group in
                var next = 0
                func addNext() {
                    guard next < tiles.count else { return }
                    let tile = tiles[next]
                    next += 1
                    group.addTask(priority: .userInitiated) {
                        guard !Task.isCancelled else { return (tile, nil) }
                        return (tile, CaptureThumbnailCache.shared.image(at: tile.url, maxPixelSize: tile.pixelSize))
                    }
                }
                for _ in 0..<Self.decodeConcurrency { addNext() }
                for await (tile, image) in group {
                    guard !Task.isCancelled else { break }
                    self?.finishDecode(tile, image: image)
                    addNext()
                }
            }
        }
    }

    private func finishDecode(_ tile: Tile, image: CGImage?) {
        if let image {
            if (decoded[tile.url]?.pixelSize ?? 0) < tile.pixelSize {
                decoded[tile.url] = (image, tile.pixelSize)
            }
        } else if decoded[tile.url] == nil {
            failed.insert(tile.url)
        }
        decodeQueue.removeAll { $0 == tile }
        reconcile()
    }

    private func reconcile() {
        var nextRevealed = revealed
        for row in rows {
            let ready = row.allSatisfy { decoded[$0.url] != nil || failed.contains($0.url) }
            guard ready else { break }
            nextRevealed.formUnion(row.map(\.url))
        }
        var nextImages = images
        for url in nextRevealed {
            if let image = decoded[url]?.image, nextImages[url] !== image {
                nextImages[url] = image
            }
        }
        if nextRevealed != revealed { revealed = nextRevealed }
        if nextImages.count != images.count || nextImages.contains(where: { images[$0.key] !== $0.value }) {
            images = nextImages
        }
        if completedAt == nil, !rows.isEmpty, rows.joined().allSatisfy({ revealed.contains($0.url) }) {
            completedAt = Date()
        }
    }

    nonisolated static func pixelSize(for size: CGSize, scale: CGFloat) -> Int {
        let longest = max(size.width, size.height) * scale
        return max(64, Int((longest / 64).rounded(.up)) * 64)
    }

    nonisolated static func tiles(
        for sheet: ContactSheetLayout,
        photos: [URL],
        scale: CGFloat,
        gap: CGFloat = Theme.Capture.tileGap,
        visible: ClosedRange<CGFloat>? = nil
    ) -> [[Tile]] {
        var top: CGFloat = 0
        var rows: [[Tile]] = []
        for row in sheet.rows {
            defer { top += row.height + gap }
            if let visible {
                if top > visible.upperBound { break }
                if top + row.height < visible.lowerBound { continue }
            }
            rows.append(row.items.enumerated().compactMap { offset, index in
                guard photos.indices.contains(index) else { return nil }
                return Tile(
                    url: photos[index],
                    pixelSize: pixelSize(for: CGSize(width: row.widths[offset], height: row.height), scale: scale)
                )
            })
        }
        return rows
    }
}
