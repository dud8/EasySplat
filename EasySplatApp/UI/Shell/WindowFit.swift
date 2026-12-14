import AppKit

/// the one screen clamp: main window, Console, Settings and splat file windows.
enum WindowFit {
    nonisolated static let minimumFloor = NSSize(width: 720, height: 480)

    nonisolated static func minimum(preferred: NSSize, in visible: NSRect, floor: NSSize = minimumFloor) -> NSSize {
        NSSize(
            width: max(floor.width, min(preferred.width, visible.width)),
            height: max(floor.height, min(preferred.height, visible.height))
        )
    }

    /// shrinks to the visible size (never grows), then slides the origin inside.
    /// returns `frame` untouched when it already fits, so callers can skip a no-op setFrame.
    nonisolated static func fitted(_ frame: NSRect, in visible: NSRect) -> NSRect {
        guard !visible.isEmpty, !visible.contains(frame) else { return frame }
        var f = frame
        f.size.width = min(f.width, visible.width)
        f.size.height = min(f.height, visible.height)
        f.origin.x = min(max(f.minX, visible.minX), visible.maxX - f.width)
        f.origin.y = min(max(f.minY, visible.minY), visible.maxY - f.height)
        return f
    }

    /// the light touch for focus and screen moves: a window parked partly off an edge or spanning displays stays put.
    /// shrinks only a frame larger than the screen it sits on alone, and slides it back only once its title bar is out of reach.
    nonisolated static func rescued(_ frame: NSRect, in visible: NSRect, spansScreens: Bool, titleBarHeight: CGFloat = 30) -> NSRect {
        guard !visible.isEmpty else { return frame }
        var f = frame
        if !spansScreens, f.width > visible.width || f.height > visible.height {
            let top = f.maxY
            f.size.width = min(f.width, visible.width)
            f.size.height = min(f.height, visible.height)
            f.origin.y = top - f.height
        }
        let titleBar = NSRect(x: f.minX, y: f.maxY - titleBarHeight, width: f.width, height: titleBarHeight)
        guard !spansScreens, !titleBar.intersects(visible) else { return f }
        f.origin.x = min(max(f.minX, visible.minX), visible.maxX - f.width)
        f.origin.y = min(max(f.minY, visible.minY), visible.maxY - f.height)
        return f
    }

    nonisolated static func fittedSize(_ size: NSSize, in visible: NSRect) -> NSSize {
        NSSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
    }

    @MainActor static func visibleFrame(for window: NSWindow) -> NSRect? {
        (window.screen ?? NSScreen.main)?.visibleFrame
    }

    @MainActor @discardableResult static func fit(_ window: NSWindow, gently: Bool = false) -> Bool {
        // a full-screen window owns its space; its frame is the screen, not the visible frame
        guard !window.styleMask.contains(.fullScreen), let visible = visibleFrame(for: window) else { return false }
        let fitted: NSRect
        if gently {
            // a drag in flight owns the frame
            guard NSEvent.pressedMouseButtons == 0 else { return false }
            let frame = window.frame
            let spans = NSScreen.screens.filter { $0.frame.intersects(frame) }.count > 1
            fitted = rescued(frame, in: visible, spansScreens: spans)
        } else {
            fitted = self.fitted(window.frame, in: visible)
        }
        guard fitted != window.frame else { return false }
        window.setFrame(fitted, display: false)
        return true
    }
}
