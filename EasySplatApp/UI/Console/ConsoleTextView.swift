import AppKit
import Combine
import SwiftUI

struct ConsoleFeed {
    struct Snapshot {
        var lines: [String]
        // ConsoleLine.parse of each raw line, same indices
        var parsed: [ConsoleLine]
        var firstNumber: Int

        var end: Int { firstNumber + lines.count }
    }

    var resetKey: AnyHashable
    // read when used, never kept: a held copy of the live store's arrays would make its next append copy the whole buffer
    let read: @MainActor () -> Snapshot
}

struct ConsoleTextView: NSViewRepresentable {
    let feed: ConsoleFeed
    let filter: ConsoleFilter
    let query: String
    var liveStore: ConsoleLogStore? = nil
    var onDisplayedCountChange: (Int) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.usesFindBar = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.textContainerInset = NSSize(width: ConsoleMetrics.horizontalInset, height: ConsoleMetrics.verticalInset)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.setAccessibilityLabel("Log")

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        context.coordinator.observe(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.onDisplayedCountChange = onDisplayedCountChange
        context.coordinator.observeLiveStore(liveStore, feed: feed)
        if let count = context.coordinator.update(textView, in: scrollView, feed: feed, filter: filter, query: query) {
            context.coordinator.report(count)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelAll()
    }

    @MainActor
    final class Coordinator: NSObject {
        // above this many lines a full rebuild is styled off the main thread
        nonisolated static let detachedRebuildThreshold = 2_000
        nonisolated static let liveFlushInterval: Duration = .milliseconds(75)

        private struct Key: Equatable {
            var reset: AnyHashable
            var filter: ConsoleFilter
            var query: String
        }

        fileprivate struct Shown: Sendable {
            var number: Int
            var length: Int
            var markerLength: Int
            var severity: ConsoleLine.Severity
        }

        private struct Rebuild: @unchecked Sendable {
            let text: NSMutableAttributedString
            let shown: [Shown]
            let end: Int
        }

        private enum RebuildState {
            case idle
            case rebuilding(generation: Int, task: Task<Void, Never>, latestFeed: ConsoleFeed?)
        }

        private struct LiveObservation {
            weak var store: ConsoleLogStore?
            var cancellable: AnyCancellable
            var feed: ConsoleFeed
            var flushTask: Task<Void, Never>?
        }

        private var key: Key?
        private var nextNumber = 0
        private var shown: [Shown] = []
        private var shownStart = 0
        private var rebuildGeneration = 0
        private var rebuildState: RebuildState = .idle
        private var liveObservation: LiveObservation?
        private var reportedCount = -1
        var onDisplayedCountChange: (Int) -> Void = { _ in }
        // track pin-to-bottom on scroll events since NSTextView already resized by the time updateNSView runs
        private var isPinned = true
        private var isScrollingToEnd = false
        private weak var scrollView: NSScrollView?

        func observe(_ scrollView: NSScrollView) {
            self.scrollView = scrollView
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(clipBoundsDidChange),
                name: NSView.boundsDidChangeNotification,
                object: clip
            )
            if let document = scrollView.documentView {
                document.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(documentFrameDidChange),
                    name: NSView.frameDidChangeNotification,
                    object: document
                )
            }
        }

        func report(_ count: Int) {
            guard count != reportedCount else { return }
            reportedCount = count
            let report = onDisplayedCountChange
            DispatchQueue.main.async { report(count) }
        }

        func observeLiveStore(_ store: ConsoleLogStore?, feed: ConsoleFeed) {
            if let store, liveObservation?.store === store {
                liveObservation?.feed = feed
                return
            }
            liveObservation?.cancellable.cancel()
            liveObservation?.flushTask?.cancel()
            liveObservation = nil
            guard let store else { return }
            let cancellable = store.liveLinesDidAppend.sink { [weak self] in
                self?.scheduleLiveFlush()
            }
            liveObservation = LiveObservation(store: store, cancellable: cancellable, feed: feed, flushTask: nil)
        }

        private func scheduleLiveFlush() {
            guard var observation = liveObservation, observation.flushTask == nil else { return }
            observation.flushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.liveFlushInterval)
                guard !Task.isCancelled, let self else { return }
                self.liveObservation?.flushTask = nil
                self.flushLive()
            }
            liveObservation = observation
        }

        private func flushLive() {
            guard let key, let feed = liveObservation?.feed,
                  let scrollView, let textView = scrollView.documentView as? NSTextView else { return }
            if let count = update(textView, in: scrollView, feed: feed, filter: key.filter, query: key.query) {
                report(count)
            }
        }

        func cancelRebuild() {
            rebuildGeneration &+= 1
            if case .rebuilding(_, let task, _) = rebuildState {
                task.cancel()
            }
            rebuildState = .idle
        }

        func cancelAll() {
            cancelRebuild()
            liveObservation?.cancellable.cancel()
            liveObservation?.flushTask?.cancel()
            liveObservation = nil
        }

        @objc private func documentFrameDidChange(_ notification: Notification) {
            guard isPinned, !isScrollingToEnd, let textView = scrollView?.documentView as? NSTextView else { return }
            scrollToEnd(textView)
        }

        @objc private func clipBoundsDidChange(_ notification: Notification) {
            guard let scrollView, !isScrollingToEnd else { return }
            isPinned = isAtEnd(scrollView)
        }

        /// the number of lines shown, or nil while a rebuild is still being styled
        func update(
            _ textView: NSTextView,
            in scrollView: NSScrollView,
            feed: ConsoleFeed,
            filter: ConsoleFilter,
            query: String
        ) -> Int? {
            guard let storage = textView.textStorage else { return 0 }
            let next = Key(reset: feed.resetKey, filter: filter, query: query.trimmingCharacters(in: .whitespacesAndNewlines))
            let snapshot = feed.read()
            let feedEnd = snapshot.end
            if next != key || nextNumber > feedEnd {
                key = next
                cancelRebuild()
                if snapshot.lines.count > Self.detachedRebuildThreshold {
                    // lines past the snapshot are appended once the rebuild lands
                    nextNumber = feedEnd
                    startRebuild(snapshot, end: feedEnd, key: next)
                    return nil
                }
                shown = []
                shownStart = 0
                nextNumber = snapshot.firstNumber
                isScrollingToEnd = true
                defer { isScrollingToEnd = false }
                storage.beginEditing()
                storage.setAttributedString(NSAttributedString())
                append(snapshot, upTo: feedEnd, to: storage)
                storage.endEditing()
                isPinned = true
                scrollToEnd(textView)
                // FIXME: SwiftUI's first updateNSView runs while the scrollview still has zero frame,
                // scrollToEndOfDocument does literally nothing until next tick
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView, self.isPinned else { return }
                    self.scrollToEnd(textView)
                }
                return shown.count - shownStart
            }
            // the rebuild in flight catches up with this feed when it lands
            if case .rebuilding(let token, let task, _) = rebuildState {
                rebuildState = .rebuilding(generation: token, task: task, latestFeed: feed)
                return nil
            }
            liveObservation?.flushTask?.cancel()
            liveObservation?.flushTask = nil
            let needsTrim = shownStart < shown.count && shown[shownStart].number < snapshot.firstNumber
            if nextNumber == feedEnd, !needsTrim { return shown.count - shownStart }
            applyIncrement(snapshot, upTo: feedEnd, textView: textView, scrollView: scrollView)
            return shown.count - shownStart
        }

        private func applyIncrement(_ feed: ConsoleFeed.Snapshot, upTo feedEnd: Int, textView: NSTextView, scrollView: NSScrollView) {
            guard let storage = textView.textStorage else { return }
            let wasAtEnd = isPinned
            isScrollingToEnd = true
            defer { isScrollingToEnd = false }
            storage.beginEditing()
            let trimmed = trimLines(before: feed.firstNumber)
            var trimmedHeight: CGFloat = 0
            if trimmed > 0 {
                if !wasAtEnd { trimmedHeight = height(ofCharacters: trimmed, in: textView) }
                storage.deleteCharacters(in: NSRange(location: 0, length: trimmed))
            }
            append(feed, upTo: feedEnd, to: storage)
            storage.endEditing()
            if wasAtEnd {
                scrollToEnd(textView)
            } else if trimmedHeight > 0 {
                let clip = scrollView.contentView
                clip.scroll(to: NSPoint(x: 0, y: max(0, clip.bounds.origin.y - trimmedHeight)))
                scrollView.reflectScrolledClipView(clip)
            }
        }

        // the old text stays up until the new one is ready, so typing never flashes an empty log
        private func startRebuild(_ feed: ConsoleFeed.Snapshot, end: Int, key: Key) {
            let token = rebuildGeneration
            let lines = feed.lines
            let parsed = feed.parsed
            let firstNumber = feed.firstNumber
            let filter = key.filter
            let query = key.query
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let text = NSMutableAttributedString()
                var shown: [Shown] = []
                let finished = Coordinator.appendLines(
                    lines: lines,
                    parsed: parsed,
                    firstNumber: firstNumber,
                    range: firstNumber..<end,
                    filter: filter,
                    query: query,
                    to: text,
                    shown: &shown,
                    shownStart: 0
                )
                guard finished, !Task.isCancelled else { return }
                await self?.finishRebuild(Rebuild(text: text, shown: shown, end: end), token: token)
            }
            rebuildState = .rebuilding(generation: token, task: task, latestFeed: nil)
        }

        private func finishRebuild(_ rebuild: Rebuild, token: Int) {
            guard case .rebuilding(let activeToken, _, let latestFeed) = rebuildState, activeToken == token else { return }
            rebuildState = .idle
            guard let scrollView, let textView = scrollView.documentView as? NSTextView,
                  let storage = textView.textStorage else { return }
            isScrollingToEnd = true
            storage.beginEditing()
            storage.setAttributedString(rebuild.text)
            storage.endEditing()
            isScrollingToEnd = false
            shown = rebuild.shown
            shownStart = 0
            nextNumber = rebuild.end
            isPinned = true
            if let feed = latestFeed {
                let snapshot = feed.read()
                let feedEnd = snapshot.end
                // a reset that landed meanwhile changes the key and starts its own rebuild
                if nextNumber <= feedEnd {
                    applyIncrement(snapshot, upTo: feedEnd, textView: textView, scrollView: scrollView)
                }
            }
            scrollToEnd(textView)
            report(shown.count - shownStart)
        }

        private func trimLines(before first: Int) -> Int {
            var length = 0
            while shownStart < shown.count, shown[shownStart].number < first {
                length += shown[shownStart].length
                shownStart += 1
            }
            if shownStart > 4_096, shownStart * 2 > shown.count {
                shown.removeFirst(shownStart)
                shownStart = 0
            }
            return length
        }

        private func append(_ feed: ConsoleFeed.Snapshot, upTo end: Int, to storage: NSTextStorage) {
            guard let key else { return }
            let start = max(nextNumber, feed.firstNumber)
            nextNumber = end
            guard start < end else { return }
            Self.appendLines(
                lines: feed.lines,
                parsed: feed.parsed,
                firstNumber: feed.firstNumber,
                range: start..<end,
                filter: key.filter,
                query: key.query,
                to: storage,
                shown: &shown,
                shownStart: shownStart
            )
        }

        /// styles the matching lines of `range` onto the end of `text`, whose tail holds shown[shownStart...].
        /// false when the calling task was cancelled part way.
        @discardableResult
        private nonisolated static func appendLines(
            lines: [String],
            parsed: [ConsoleLine],
            firstNumber: Int,
            range: Range<Int>,
            filter: ConsoleFilter,
            query: String,
            to text: NSMutableAttributedString,
            shown: inout [Shown],
            shownStart: Int
        ) -> Bool {
            for number in range {
                if number & 1_023 == 0, Task.isCancelled { return false }
                let index = number - firstNumber
                guard query.isEmpty || ConsoleLine.matches(lines[index], query) else { continue }
                let line = parsed[index]
                guard filter.includes(line) else { continue }
                if line.upgradesPreviousWarning,
                   let last = shown.indices.last, last >= shownStart,
                   shown[last].severity == .warning {
                    let start = text.length - shown[last].length
                    let delta = ConsoleStyle.markError(
                        text,
                        range: NSRange(location: start, length: shown[last].length),
                        markerLength: shown[last].markerLength
                    )
                    shown[last].length += delta
                    shown[last].markerLength += delta
                    shown[last].severity = .error
                }
                let styled = ConsoleStyle.attributed(line, highlighting: query)
                shown.append(Shown(
                    number: number,
                    length: styled.text.length,
                    markerLength: styled.markerLength,
                    severity: line.severity
                ))
                text.append(styled.text)
            }
            return true
        }

        private func isAtEnd(_ scrollView: NSScrollView) -> Bool {
            guard let document = scrollView.documentView else { return true }
            let clip = scrollView.contentView.bounds
            return ProcessingView.isPinnedToBottom(
                contentOffsetY: clip.origin.y,
                contentHeight: document.frame.height,
                containerHeight: clip.height,
                tolerance: ConsoleMetrics.endTolerance
            )
        }

        private func height(ofCharacters length: Int, in textView: NSTextView) -> CGFloat {
            guard let layout = textView.layoutManager, let container = textView.textContainer else { return 0 }
            let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: 0, length: length), actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            return rect.maxY
        }

        private func scrollToEnd(_ textView: NSTextView) {
            let wasScrolling = isScrollingToEnd
            isScrollingToEnd = true
            defer { isScrollingToEnd = wasScrolling }
            let length = textView.textStorage?.length ?? 0
            textView.layoutManager?.ensureLayout(forCharacterRange: NSRange(location: max(0, length - 1), length: min(1, length)))
            textView.scrollToEndOfDocument(nil)
        }
    }
}

enum ConsoleMetrics {
    static let horizontalInset: CGFloat = 14
    static let verticalInset: CGFloat = 10
    static let factSpacing: CGFloat = 16
    static let factsVerticalInset: CGFloat = 6
    static let fontSize: CGFloat = 11
    static let lineSpacing: CGFloat = 3
    static let wrapIndent: CGFloat = 16
    static let endTolerance: CGFloat = 24
}

@MainActor
enum ConsoleStyle {
    // pure styling runs off the main thread for big rebuilds, so everything up to the layout measuring is nonisolated
    nonisolated static func attributed(
        _ line: ConsoleLine,
        highlighting query: String
    ) -> (text: NSAttributedString, markerLength: Int) {
        let text = NSMutableAttributedString()
        let marker = ConsoleLine.marker(for: line.severity)
        text.append(NSAttributedString(string: marker + line.tag, attributes: [.foregroundColor: tagColor]))
        text.append(NSAttributedString(string: line.message + "\n", attributes: [.foregroundColor: messageColor(line.severity)]))
        let whole = NSRange(location: 0, length: text.length)
        text.addAttributes([.font: font, .paragraphStyle: paragraph], range: whole)
        let markerLength = (marker as NSString).length
        if !query.isEmpty {
            highlight(query, in: text, from: markerLength)
        }
        return (text, markerLength)
    }

    /// turns a shown warning line into an error: rewrites its marker word and recolours its message.
    /// returns the change in the line's length.
    nonisolated static func markError(_ text: NSMutableAttributedString, range: NSRange, markerLength: Int) -> Int {
        let word = ConsoleLine.marker(for: .error)
        text.replaceCharacters(
            in: NSRange(location: range.location, length: markerLength),
            with: NSAttributedString(string: word, attributes: [.foregroundColor: tagColor, .font: font, .paragraphStyle: paragraph])
        )
        let delta = (word as NSString).length - markerLength
        let line = NSRange(location: range.location, length: range.length + delta)
        text.enumerateAttribute(.foregroundColor, in: line) { value, run, _ in
            guard (value as? NSColor) == messageColor(.warning) else { return }
            text.addAttribute(.foregroundColor, value: messageColor(.error), range: run)
        }
        return delta
    }

    nonisolated static func messageColor(_ severity: ConsoleLine.Severity) -> NSColor {
        switch severity {
        case .info: .labelColor
        case .warning: Theme.cautionColor
        case .error: Theme.failureColor
        }
    }

    private nonisolated static let tagColor = NSColor.tertiaryLabelColor
    private nonisolated static let highlightColor = NSColor.systemYellow.withAlphaComponent(0.32)

    // same options as ConsoleLine.matches, so what's highlighted is what matched
    private nonisolated static func highlight(_ query: String, in text: NSMutableAttributedString, from start: Int) {
        let string = text.string as NSString
        var searchRange = NSRange(location: start, length: string.length - start)
        while true {
            let found = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { return }
            text.addAttribute(.backgroundColor, value: highlightColor, range: found)
            let next = found.location + found.length
            searchRange = NSRange(location: next, length: string.length - next)
        }
    }

    // immutable once built; NSFont and a never-mutated paragraph style are safe to share across threads
    nonisolated(unsafe) private static let font = NSFont.monospacedSystemFont(ofSize: ConsoleMetrics.fontSize, weight: .regular)

    // ask NSLayoutManager for real line pitch instead of CoreText half-leading math
    private static let measuredLines: (pitch: CGFloat, tail: CGFloat) = {
        let storage = NSTextStorage(string: "X\nX\nX\n", attributes: [.font: font, .paragraphStyle: paragraph])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 1_000, height: CGFloat.greatestFiniteMagnitude))
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let second = layout.lineFragmentRect(forGlyphAt: 2, effectiveRange: nil)
        let third = layout.lineFragmentRect(forGlyphAt: 4, effectiveRange: nil)
        return (third.minY - second.minY, layout.extraLineFragmentRect.height)
    }()

    static func snappedHeight(_ available: CGFloat) -> CGFloat {
        let (pitch, tail) = measuredLines
        let bottom = ConsoleMetrics.verticalInset + tail
        let lines = max(1, ((available - bottom) / pitch).rounded(.down))
        return min(available, bottom + lines * pitch)
    }

    nonisolated(unsafe) private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ConsoleMetrics.lineSpacing
        style.headIndent = ConsoleMetrics.wrapIndent
        style.lineBreakMode = .byWordWrapping
        return style
    }()
}
