import AppKit
import SwiftUI

struct ConsoleFeed {
    var lines: [String]
    var firstNumber: Int
    var resetKey: AnyHashable
}

struct ConsoleTextView: NSViewRepresentable {
    let feed: ConsoleFeed
    let filter: ConsoleFilter
    let query: String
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
        let count = context.coordinator.update(textView, in: scrollView, feed: feed, filter: filter, query: query)
        if count != context.coordinator.reportedCount {
            context.coordinator.reportedCount = count
            let report = onDisplayedCountChange
            DispatchQueue.main.async { report(count) }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private struct Key: Equatable {
            var reset: AnyHashable
            var filter: ConsoleFilter
            var query: String
        }

        private struct Shown {
            var number: Int
            var length: Int
            var severity: ConsoleLine.Severity
        }

        private var key: Key?
        private var nextNumber = 0
        private var shown: [Shown] = []
        private var shownStart = 0
        var reportedCount = -1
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

        @objc private func documentFrameDidChange(_ notification: Notification) {
            guard isPinned, !isScrollingToEnd, let textView = scrollView?.documentView as? NSTextView else { return }
            scrollToEnd(textView)
        }

        @objc private func clipBoundsDidChange(_ notification: Notification) {
            guard let scrollView, !isScrollingToEnd else { return }
            isPinned = isAtEnd(scrollView)
        }

        func update(
            _ textView: NSTextView,
            in scrollView: NSScrollView,
            feed: ConsoleFeed,
            filter: ConsoleFilter,
            query: String
        ) -> Int {
            guard let storage = textView.textStorage else { return 0 }
            let next = Key(reset: feed.resetKey, filter: filter, query: query.trimmingCharacters(in: .whitespacesAndNewlines))
            let feedEnd = feed.firstNumber + feed.lines.count
            let wasAtEnd = isPinned
            isScrollingToEnd = true
            defer { isScrollingToEnd = false }
            storage.beginEditing()
            if next != key || nextNumber > feedEnd {
                key = next
                shown = []
                shownStart = 0
                nextNumber = feed.firstNumber
                storage.setAttributedString(NSAttributedString())
                append(feed, upTo: feedEnd, to: storage)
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
            return shown.count - shownStart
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

        private func append(_ feed: ConsoleFeed, upTo end: Int, to storage: NSTextStorage) {
            guard let key else { return }
            let start = max(nextNumber, feed.firstNumber)
            nextNumber = end
            guard start < end else { return }
            let batch = NSMutableAttributedString()
            for number in start..<end {
                let raw = feed.lines[number - feed.firstNumber]
                guard key.query.isEmpty || raw.localizedCaseInsensitiveContains(key.query) else { continue }
                let line = ConsoleLine.parse(raw)
                guard key.filter.includes(line) else { continue }
                upgradePreviousWarning(before: line, storage: storage, batch: batch)
                let text = ConsoleStyle.attributed(line, highlighting: key.query)
                shown.append(Shown(number: number, length: text.length, severity: line.severity))
                batch.append(text)
            }
            storage.append(batch)
        }

        private func upgradePreviousWarning(
            before line: ConsoleLine,
            storage: NSTextStorage,
            batch: NSMutableAttributedString
        ) {
            guard line.severity == .error,
                  line.message.hasPrefix(ConsoleLine.failureDetailPrefix),
                  let last = shown.indices.last, last >= shownStart,
                  shown[last].severity == .warning else { return }
            shown[last].severity = .error
            let length = shown[last].length
            if batch.length >= length {
                ConsoleStyle.markError(batch, range: NSRange(location: batch.length - length, length: length))
            } else {
                ConsoleStyle.markError(storage, range: NSRange(location: storage.length - length, length: length))
            }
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
    static func attributed(_ line: ConsoleLine, highlighting query: String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: line.tag, attributes: [.foregroundColor: NSColor.tertiaryLabelColor]))
        text.append(NSAttributedString(string: line.message + "\n", attributes: [.foregroundColor: messageColor(line.severity)]))
        let whole = NSRange(location: 0, length: text.length)
        text.addAttributes([.font: font, .paragraphStyle: paragraph], range: whole)
        if !query.isEmpty {
            highlight(query, in: text)
        }
        return text
    }

    static func markError(_ text: NSMutableAttributedString, range: NSRange) {
        text.enumerateAttribute(.foregroundColor, in: range) { value, run, _ in
            guard (value as? NSColor) == messageColor(.warning) else { return }
            text.addAttribute(.foregroundColor, value: messageColor(.error), range: run)
        }
    }

    static func messageColor(_ severity: ConsoleLine.Severity) -> NSColor {
        switch severity {
        case .info: .labelColor
        case .warning: Theme.cautionColor
        case .error: Theme.failureColor
        }
    }

    private static func highlight(_ query: String, in text: NSMutableAttributedString) {
        let string = text.string as NSString
        var searchRange = NSRange(location: 0, length: string.length)
        while true {
            let found = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { return }
            text.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.32), range: found)
            let next = found.location + found.length
            searchRange = NSRange(location: next, length: string.length - next)
        }
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: ConsoleMetrics.fontSize, weight: .regular)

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

    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ConsoleMetrics.lineSpacing
        style.headIndent = ConsoleMetrics.wrapIndent
        style.lineBreakMode = .byWordWrapping
        return style
    }()
}
