import AppKit
import QuartzCore

@MainActor
final class ViewerPivotMarker {
    static let radiusPoints: CGFloat = 6
    static let lineWidth: CGFloat = 1.5
    static let opacity: Float = 0.9
    static let holdDuration: CFTimeInterval = 0.3

    private let ring = CAShapeLayer()
    private var hideWork: DispatchWorkItem?

    init() {
        let diameter = Self.radiusPoints * 2
        ring.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: Self.lineWidth / 2, dy: Self.lineWidth / 2), transform: nil)
        ring.fillColor = nil
        ring.lineWidth = Self.lineWidth
        ring.opacity = 0
        ring.actions = ["position": NSNull(), "opacity": NSNull(), "strokeColor": NSNull(), "contentsScale": NSNull()]
    }

    func show(at point: CGPoint, in view: NSView) {
        guard let host = view.layer, point.x.isFinite, point.y.isFinite else { return }
        if ring.superlayer !== host { host.addSublayer(ring) }
        hideWork?.cancel()
        ring.removeAllAnimations()
        let scale = view.window?.backingScaleFactor ?? 2
        ring.contentsScale = scale
        ring.strokeColor = NSColor.white.cgColor
        // on whole device pixels so the stroke does not smear across an extra pixel
        let y = view.isFlipped ? point.y : view.bounds.height - point.y
        ring.position = CGPoint(x: (point.x * scale).rounded() / scale, y: (y * scale).rounded() / scale)
        ring.zPosition = 1
        ring.opacity = Self.opacity
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Self.opacity
        fade.toValue = 0
        fade.beginTime = ring.convertTime(CACurrentMediaTime(), from: nil) + Self.holdDuration
        fade.duration = Theme.Motion.dissolveDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        ring.add(fade, forKey: "fade")
        let work = DispatchWorkItem { [weak self] in
            self?.ring.opacity = 0
            self?.ring.removeAnimation(forKey: "fade")
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration + Theme.Motion.dissolveDuration, execute: work)
    }
}
