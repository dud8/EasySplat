import Combine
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

    /// the rows the sheet wants decoded, top-down, and which of them meet the viewport
    struct TileRows: Equatable {
        var rows: [[Tile]] = []
        var visible: Range<Int> = 0..<0
        /// 1 while scrolling down, -1 while scrolling up
        var direction = 1
    }

    nonisolated static let ratioChunkSize = 256
    // the first chunk is the leading run, so the flag a chunk sets is the one a re-plan computes
    nonisolated static let leadingRatioCount = ratioChunkSize
    nonisolated static let rowRevealDeadline: Duration = .milliseconds(600)
    nonisolated static let upgradeDelay: Duration = .milliseconds(250)

    // spans, in viewport heights. the sheet re-reads them about four times per viewport scrolled
    nonisolated static let scrollBandsPerViewport: CGFloat = 4
    nonisolated static let drawMargin: CGFloat = 0.25
    nonisolated static let decodeAhead: CGFloat = 1
    nonisolated static let decodeBehind: CGFloat = 0.25

    /// strong references the wall keeps beside the shared cache: a 128th of memory, 48 to 256 MB
    nonisolated static let decodeByteBudget: Int = {
        let megabyte: UInt64 = 1024 * 1024
        return Int(min(256 * megabyte, max(48 * megabyte, SystemConditions.physicalMemoryBytes / 128)))
    }()

    enum HoldState: Equatable {
        case live(Snapshot?)
        case frozen(Snapshot)
        case held(projectURL: URL, snapshot: Snapshot?, plan: PhotoPlan?)
    }

    enum PlanState {
        case idle
        case loading(photos: [URL], task: Task<Void, Never>, hasLeading: Bool)
        case ready(PhotoPlan)
    }

    private struct PendingDeadline {
        var at: ContinuousClock.Instant
        var task: Task<Void, Never>
    }

    private struct PendingReconcile {
        var finished: Set<URL> = []
        var healedRatios = false
    }

    private(set) var planState: PlanState = .idle
    private(set) var images: [URL: CGImage] = [:]
    private(set) var revealed: Set<URL> = []
    /// bumps whenever photo aspect ratios change the layout
    private(set) var ratioRevision = 0

    private(set) var holdState: HoldState = .live(nil)
    private(set) var plannedAt: Date?
    private(set) var completedAt: Date?

    var plan: PhotoPlan? {
        if case .ready(let plan) = planState { return plan }
        return nil
    }
    var hasLeadingRatios: Bool {
        switch planState {
        case .idle: false
        case .loading(_, _, let hasLeading): hasLeading
        case .ready: true
        }
    }
    var snapshot: Snapshot? {
        switch holdState {
        case .live(let snapshot): snapshot
        case .frozen(let snapshot): snapshot
        case .held(_, let snapshot, _): snapshot
        }
    }
    var isFrozen: Bool {
        switch holdState {
        case .live: false
        case .frozen, .held: true
        }
    }
    var heldProjectURL: URL? {
        if case .held(let url, _, _) = holdState { return url }
        return nil
    }

    @ObservationIgnored private var knownRatios: [URL: CGFloat] = [:]
    @ObservationIgnored private var fallbackRatios: Set<URL> = []

    @ObservationIgnored private var decoded: [URL: (image: CGImage, pixelSize: Int)] = [:]
    @ObservationIgnored private var failed: Set<URL> = []
    @ObservationIgnored private var finishedAt: [URL: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var requested = TileRows()
    @ObservationIgnored private var rows: [[Tile]] = []
    @ObservationIgnored private var visibleRows: Range<Int> = 0..<0
    @ObservationIgnored private var rowOfURL: [URL: Int] = [:]
    @ObservationIgnored private var decodeTask: Task<Void, Never>?
    @ObservationIgnored private var decodeQueue: Set<Tile> = []
    @ObservationIgnored private var upgradeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReconcile: PendingReconcile?
    @ObservationIgnored private var cachedPartialRatios: (photos: [URL], revision: Int, value: Ratios)?
    @ObservationIgnored private var pendingDeadline: PendingDeadline?
    @ObservationIgnored private var memoryPressure = SystemConditions.MemoryPressure.normal
    @ObservationIgnored private var memoryObservation: AnyCancellable?

    var isHeld: Bool { heldProjectURL != nil }

    func isHeld(for projectURL: URL?) -> Bool {
        guard let heldProjectURL, let projectURL else { return false }
        return ProjectSummary.hasSameLocation(heldProjectURL, projectURL)
    }

    func plan(photos: [URL]) {
        switch planState {
        case .ready(let existing) where existing.photos == photos:
            return
        case .loading(let loadingPhotos, _, _) where loadingPhotos == photos:
            return
        case .loading(_, let task, _):
            task.cancel()
        case .idle, .ready:
            break
        }
        guard !photos.isEmpty else {
            release()
            return
        }
        plannedAt = Date()
        completedAt = nil
        forget(keeping: Set(photos))
        let known = knownRatios
        let unknown = photos.filter { known[$0] == nil }
        if unknown.isEmpty {
            setPlan(photos)
            return
        }
        let leading = photos.prefix(Self.leadingRatioCount).allSatisfy { known[$0] != nil }
        // headers land a chunk at a time in display order, so the top of the wall lays out first
        let task = Task { [weak self] in
            var start = 0
            while start < unknown.count {
                let chunk = Array(unknown[start..<min(start + Self.ratioChunkSize, unknown.count)])
                start += chunk.count
                let read = await Self.readRatios(chunk)
                guard !Task.isCancelled, let self else { return }
                for (url, ratio) in zip(chunk, read) {
                    if let ratio {
                        self.knownRatios[url] = ratio
                        self.fallbackRatios.remove(url)
                    } else {
                        self.knownRatios[url] = 4.0 / 3.0
                        self.fallbackRatios.insert(url)
                    }
                }
                if case .loading(let loadingPhotos, let activeTask, false) = self.planState {
                    self.planState = .loading(photos: loadingPhotos, task: activeTask, hasLeading: true)
                }
                self.ratioRevision &+= 1
            }
            guard !Task.isCancelled, let self else { return }
            self.setPlan(photos)
        }
        planState = .loading(photos: photos, task: task, hasLeading: leading)
    }

    private func setPlan(_ photos: [URL]) {
        let next = PhotoPlan(photos: photos, ratios: photos.map { knownRatios[$0] ?? 4.0 / 3.0 })
        if case .ready(let existing) = planState, existing == next { return }
        planState = .ready(next)
        ratioRevision &+= 1
    }

    nonisolated private static func readRatios(_ urls: [URL]) async -> [CGFloat?] {
        await withTaskGroup(of: (Int, CGFloat?).self) { group in
            // the metadata lane bounds how many headers are read at once
            for (index, url) in urls.enumerated() {
                group.addTask { (index, await CaptureThumbnailCache.shared.aspectRatio(at: url, lane: .metadata)) }
            }
            var ratios = [CGFloat?](repeating: nil, count: urls.count)
            for await (index, ratio) in group { ratios[index] = ratio }
            return ratios
        }
    }

    struct Ratios: Equatable {
        var values: [CGFloat]
        var isComplete: Bool
    }

    func ratios(for photos: [URL]) -> Ratios {
        if let plan, plan.photos == photos { return Ratios(values: plan.ratios, isComplete: true) }
        if let cachedPartialRatios, cachedPartialRatios.revision == ratioRevision, cachedPartialRatios.photos == photos {
            return cachedPartialRatios.value
        }
        var complete = true
        let values = photos.map { url -> CGFloat in
            if let ratio = knownRatios[url] { return ratio }
            complete = false
            return 4.0 / 3.0
        }
        let result = Ratios(values: values, isComplete: complete)
        cachedPartialRatios = (photos, ratioRevision, result)
        return result
    }

    // ratios of removed photos stay until the draft ends, so undoing a removal needs no rescan
    private func forget(keeping photos: Set<URL>) {
        retainTiles(for: photos)
    }

    private func retainTiles(for photos: Set<URL>) {
        decoded = decoded.filter { photos.contains($0.key) }
        failed = failed.filter(photos.contains)
        finishedAt = finishedAt.filter { photos.contains($0.key) }
        if images.keys.contains(where: { !photos.contains($0) }) {
            images = images.filter { photos.contains($0.key) }
        }
        if revealed.contains(where: { !photos.contains($0) }) {
            revealed = revealed.filter(photos.contains)
        }
    }

    func record(_ snapshot: Snapshot) {
        guard case .live(let current) = holdState else { return }
        var snapshot = snapshot
        snapshot.scrollOffset = current?.scrollOffset ?? 0
        guard current != snapshot else { return }
        holdState = .live(snapshot)
    }

    func recordScroll(_ offset: CGFloat) {
        guard case .live(var current?) = holdState, current.scrollOffset != offset else { return }
        current.scrollOffset = offset
        holdState = .live(current)
    }

    func freeze() {
        guard case .live(let current?) = holdState else { return }
        holdState = .frozen(current)
    }

    func thaw() {
        guard case .frozen(let current) = holdState else { return }
        holdState = .live(current)
    }

    func hold(for projectURL: URL) {
        switch holdState {
        case .live(let snapshot) where snapshot != nil || plan != nil:
            holdState = .held(projectURL: projectURL, snapshot: snapshot, plan: plan)
        case .frozen(let snapshot):
            holdState = .held(projectURL: projectURL, snapshot: snapshot, plan: plan)
        case .live, .held:
            break
        }
    }

    func release() {
        if case .loading(_, let task, _) = planState { task.cancel() }
        decodeTask?.cancel()
        upgradeTask?.cancel()
        pendingDeadline?.task.cancel()
        planState = .idle
        decodeTask = nil
        upgradeTask = nil
        pendingDeadline = nil
        plannedAt = nil
        knownRatios = [:]
        fallbackRatios = []
        completedAt = nil
        decoded = [:]
        failed = []
        finishedAt = [:]
        requested = TileRows()
        rows = []
        visibleRows = 0..<0
        rowOfURL = [:]
        decodeQueue = []
        pendingReconcile = nil
        cachedPartialRatios = nil
        holdState = .live(nil)
        if !images.isEmpty { images = [:] }
        if !revealed.isEmpty { revealed = [] }
        ratioRevision &+= 1
    }

    func request(_ tiles: TileRows) {
        // an empty request is a transition (no width yet, a gate flip); clearing here would blank the wall
        guard !tiles.rows.isEmpty, tiles != requested else { return }
        requested = tiles
        observeMemoryPressure()

        let count = tiles.rows.count
        let visible = tiles.visible.clamped(to: 0..<count)
        let below = Array(visible.upperBound..<count)
        let above = Array((0..<visible.lowerBound).reversed())
        let around = tiles.direction < 0 ? above + below : below + above
        // what is on screen first, then the way the wall is moving, within the byte budget
        var order = Array(visible)
        var bytes = order.reduce(0) { $0 + self.bytes(of: tiles.rows[$1]) }
        if memoryPressure < .critical {
            // a warning can last; the wall keeps looking ahead on half the budget
            let budget = memoryPressure < .warning ? Self.decodeByteBudget : Self.decodeByteBudget / 2
            for index in around {
                let rowBytes = self.bytes(of: tiles.rows[index])
                guard bytes + rowBytes <= budget else { break }
                bytes += rowBytes
                order.append(index)
            }
        }
        guard let first = order.min(), let last = order.max() else {
            decodeTask?.cancel()
            decodeTask = nil
            decodeQueue = []
            return
        }

        rows = Array(tiles.rows[first...last])
        visibleRows = visible.isEmpty ? 0..<0 : (visible.lowerBound - first)..<(visible.upperBound - first)
        rowOfURL = [:]
        for (index, row) in rows.enumerated() {
            for tile in row { rowOfURL[tile.url] = index }
        }
        // the shared thumbnail cache handles revisits. keep strong references
        // only for the rows on screen and the rows immediately around them.
        retainTiles(for: Set(rowOfURL.keys))

        var missing: [Tile] = []
        var upgrades: [Tile] = []
        for index in order {
            for tile in tiles.rows[index] where !failed.contains(tile.url) {
                if let existing = decoded[tile.url] {
                    if existing.pixelSize < tile.pixelSize { upgrades.append(tile) }
                } else {
                    missing.append(tile)
                }
            }
        }
        let queue = Set(missing)
        if queue != decodeQueue {
            decodeQueue = queue
            startDecoding(missing)
        }
        // a live resize asks for larger buckets every frame; sharpen once it settles
        upgradeTask?.cancel()
        upgradeTask = nil
        if !upgrades.isEmpty, memoryPressure < .critical {
            upgradeTask = Task { [weak self] in
                try? await Task.sleep(for: Self.upgradeDelay)
                guard !Task.isCancelled else { return }
                await Self.decode(upgrades) { self?.finishDecode($0, image: $1) }
            }
        }
        reconcile(rows.indices)
    }

    private func bytes(of row: [Tile]) -> Int {
        row.reduce(0) { total, tile in
            if let image = decoded[tile.url]?.image {
                return total + max(0, image.bytesPerRow * image.height)
            }
            return total + tile.pixelSize * tile.pixelSize * 4
        }
    }

    private func startDecoding(_ tiles: [Tile]) {
        decodeTask?.cancel()
        guard !tiles.isEmpty else {
            decodeTask = nil
            return
        }
        decodeTask = Task { [weak self] in
            await Self.decode(tiles) { self?.finishDecode($0, image: $1) }
        }
    }

    /// decodes in order through the interactive lane. a few more requests than the lane is wide stay
    /// in flight, so the queue never idles and the order still holds. cancelling drops queued work.
    private static func decode(_ tiles: [Tile], finish: (Tile, CGImage?) -> Void) async {
        await withTaskGroup(of: (Tile, CGImage?).self) { group in
            var next = 0
            func addNext() {
                guard next < tiles.count else { return }
                let tile = tiles[next]
                next += 1
                group.addTask {
                    (tile, await CaptureThumbnailCache.shared.image(at: tile.url, maxPixelSize: tile.pixelSize, lane: .interactive))
                }
            }
            for _ in 0..<max(2, ThumbnailDecodeQueue.shared.interactiveWidth * 2) { addNext() }
            for await (tile, image) in group {
                guard !Task.isCancelled else { break }
                finish(tile, image)
                addNext()
            }
        }
    }

    private func finishDecode(_ tile: Tile, image: CGImage?) {
        decodeQueue.remove(tile)
        guard rowOfURL[tile.url] != nil else { return }
        if let image {
            if (decoded[tile.url]?.pixelSize ?? 0) < tile.pixelSize {
                decoded[tile.url] = (image, tile.pixelSize)
            }
            if healRatio(of: tile.url, from: image) {
                var batch = pendingReconcile ?? PendingReconcile()
                batch.healedRatios = true
                pendingReconcile = batch
            }
        } else if decoded[tile.url] == nil {
            failed.insert(tile.url)
        }
        if finishedAt[tile.url] == nil { finishedAt[tile.url] = .now }
        let needsSchedule = pendingReconcile == nil
        var batch = pendingReconcile ?? PendingReconcile()
        batch.finished.insert(tile.url)
        pendingReconcile = batch
        guard needsSchedule else { return }
        Task { [weak self] in
            guard let self, let batch = self.pendingReconcile else { return }
            self.pendingReconcile = nil
            if batch.healedRatios {
                if let plan = self.plan {
                    self.setPlan(plan.photos)
                } else {
                    self.ratioRevision &+= 1
                }
            }
            for url in batch.finished where self.revealed.contains(url) {
                if let image = self.decoded[url]?.image, self.images[url] !== image {
                    self.images[url] = image
                }
            }
            self.reconcile(Set(batch.finished.compactMap { self.rowOfURL[$0] }))
        }
    }

    // a header that could not be read was laid out at 4:3; the decoded picture knows better
    private func healRatio(of url: URL, from image: CGImage) -> Bool {
        guard fallbackRatios.contains(url), image.width > 0, image.height > 0 else { return false }
        fallbackRatios.remove(url)
        knownRatios[url] = CGFloat(image.width) / CGFloat(image.height)
        return true
    }

    /// rows reveal whole, each as soon as its own tiles are in. a visible row that is still waiting
    /// `rowRevealDeadline` after its first tile finished shows what it has.
    private func reconcile<Indices: Sequence<Int>>(_ indices: Indices) {
        let now = ContinuousClock.now
        var nextDeadline: ContinuousClock.Instant?
        for index in indices where rows.indices.contains(index) {
            var ready: [URL] = []
            var isWaiting = false
            var firstFinish: ContinuousClock.Instant?
            for tile in rows[index] where !revealed.contains(tile.url) {
                if decoded[tile.url] != nil || failed.contains(tile.url) {
                    ready.append(tile.url)
                    if let at = finishedAt[tile.url] { firstFinish = min(firstFinish ?? at, at) }
                } else {
                    isWaiting = true
                }
            }
            guard !ready.isEmpty else { continue }
            if isWaiting {
                guard visibleRows.contains(index), let firstFinish else { continue }
                let due = firstFinish.advanced(by: Self.rowRevealDeadline)
                if due > now {
                    nextDeadline = min(nextDeadline ?? due, due)
                    continue
                }
            }
            for url in ready {
                revealed.insert(url)
                if let image = decoded[url]?.image { images[url] = image }
            }
        }
        if let nextDeadline { scheduleDeadline(nextDeadline) }
        if completedAt == nil, !rows.isEmpty, revealed.count >= rowOfURL.count {
            completedAt = Date()
        }
    }

    private func scheduleDeadline(_ instant: ContinuousClock.Instant) {
        if let pendingDeadline, pendingDeadline.at <= instant { return }
        pendingDeadline?.task.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(until: instant, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.pendingDeadline = nil
            self.reconcile(self.visibleRows)
        }
        pendingDeadline = PendingDeadline(at: instant, task: task)
    }

    nonisolated static func pixelSize(for size: CGSize, scale: CGFloat) -> Int {
        let longest = max(size.width, size.height) * scale
        return max(64, Int((longest / 64).rounded(.up)) * 64)
    }

    /// rows meeting `visible`, top-down; `viewport` marks which of them are on screen (all when nil)
    nonisolated static func tiles(
        for sheet: ContactSheetLayout,
        photos: [URL],
        scale: CGFloat,
        gap: CGFloat = Theme.Capture.tileGap,
        visible: ClosedRange<CGFloat>? = nil,
        viewport: ClosedRange<CGFloat>? = nil,
        direction: Int = 1
    ) -> TileRows {
        var top: CGFloat = 0
        var result = TileRows(direction: direction)
        var onScreen: Range<Int>?
        for row in sheet.rows {
            defer { top += row.height + gap }
            if let visible {
                if top > visible.upperBound { break }
                if top + row.height < visible.lowerBound { continue }
            }
            let rowIndex = result.rows.count
            if let viewport, top <= viewport.upperBound, top + row.height >= viewport.lowerBound {
                onScreen = (onScreen?.lowerBound ?? rowIndex)..<(rowIndex + 1)
            }
            result.rows.append(row.items.enumerated().compactMap { offset, index in
                guard photos.indices.contains(index) else { return nil }
                return Tile(
                    url: photos[index],
                    pixelSize: pixelSize(for: CGSize(width: row.widths[offset], height: row.height), scale: scale)
                )
            })
        }
        result.visible = onScreen ?? (viewport == nil ? 0..<result.rows.count : 0..<0)
        return result
    }

    private func observeMemoryPressure() {
        guard memoryObservation == nil else { return }
        memoryPressure = SystemConditions.shared.memoryPressure
        memoryObservation = SystemConditions.shared.$memoryPressure
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] level in self?.memoryPressureChanged(level) }
    }

    // a warning halves what the wall holds around the screen; critical keeps only the rows on screen and stops sharpening
    private func memoryPressureChanged(_ level: SystemConditions.MemoryPressure) {
        let previous = memoryPressure
        memoryPressure = level
        guard level != previous, !requested.rows.isEmpty else { return }
        let current = requested
        requested = TileRows()
        request(current)
    }
}
