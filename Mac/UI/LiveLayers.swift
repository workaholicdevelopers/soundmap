import AppKit
import SwiftUI

// Core Animation versions of the Desk Map's moving parts. Their animations run in the window server, so the app
// does no work per frame (measured in the VM, Release build: Desk Map 9.8 % CPU with SwiftUI TimelineViews).

private struct LiveAnimationsKey: EnvironmentKey { static let defaultValue = true }
public extension EnvironmentValues {
    /// false for offscreen renders (screenshot tests): they can't capture CA layers, so views draw a still frame.
    var liveAnimations: Bool {
        get { self[LiveAnimationsKey.self] }
        set { self[LiveAnimationsKey.self] = newValue }
    }
}

private struct MetersLiveKey: EnvironmentKey { static let defaultValue = true }
public extension EnvironmentValues {
    /// false while the window holding the view can't be seen (panel closed, Studio closed, minimised or covered):
    /// meters then read no levels at all, so the 20 Hz level updates cost nothing.
    var metersLive: Bool {
        get { self[MetersLiveKey.self] }
        set { self[MetersLiveKey.self] = newValue }
    }
}

struct FlowLine: Equatable {
    var from: CGPoint
    var to: CGPoint
    var color: NSColor
    /// the curve from the app's orb to its device: sags 20 pt below the lower end
    var path: CGPath {
        let p = CGMutablePath()
        p.move(to: from)
        p.addQuadCurve(to: to, control: CGPoint(x: (from.x + to.x) / 2, y: max(from.y, to.y) + 20))
        return p
    }
}

/// Dashed lines whose dashes flow from the app to its speaker.
struct FlowLines: NSViewRepresentable {
    var lines: [FlowLine]
    func makeNSView(context: Context) -> FlowLinesView { FlowLinesView() }
    func updateNSView(_ v: FlowLinesView, context: Context) { v.show(lines) }
}

final class FlowLinesView: NSView {
    private var current: [FlowLine] = []
    private let box = CALayer()
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// the backing layer exists only once AppKit has made it, so the container is attached on first use
    private func attachBox() {
        guard let layer, box.superlayer !== layer else { return }
        box.isGeometryFlipped = !layer.contentsAreFlipped()   // top-left origin, like SwiftUI, whatever AppKit did
        layer.addSublayer(box)
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        attachBox(); box.frame = bounds
        CATransaction.commit()
    }
    func show(_ lines: [FlowLine]) {
        guard lines != current || box.superlayer == nil else { return }
        current = lines
        CATransaction.begin(); CATransaction.setDisableActions(true)
        attachBox(); box.frame = bounds
        box.sublayers?.forEach { $0.removeFromSuperlayer() }
        for l in lines {
            let s = CAShapeLayer()
            s.path = l.path
            s.strokeColor = l.color.cgColor
            s.fillColor = nil
            s.lineWidth = 2
            s.lineCap = .round
            s.lineDashPattern = [4, 5]
            let a = CABasicAnimation(keyPath: "lineDashPhase")
            a.fromValue = 0; a.toValue = -18; a.duration = 1; a.repeatCount = .infinity
            s.add(a, forKey: "flow")
            box.addSublayer(s)
        }
        CATransaction.commit()
    }
}

/// Three rounded squares that grow and fade out from behind an orb, one after another.
struct PulseRings: NSViewRepresentable {
    var color: NSColor
    var size: CGFloat
    var strength: Double   // 0 hides the rings (nothing heard)
    func makeNSView(context: Context) -> PulseRingsView { PulseRingsView() }
    func updateNSView(_ v: PulseRingsView, context: Context) { v.show(color: color, size: size, strength: strength) }
}

final class PulseRingsView: NSView {
    private var rings: [CALayer] = []
    private var shownColor: NSColor?
    private var shownSize: CGFloat = 0
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for r in rings { r.position = CGPoint(x: bounds.midX, y: bounds.midY) }
        CATransaction.commit()
    }
    func show(color: NSColor, size: CGFloat, strength: Double) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer?.opacity = Float(strength)
        layer?.isHidden = strength <= 0
        guard color != shownColor || size != shownSize else { return }
        shownColor = color; shownSize = size
        rings.forEach { $0.removeFromSuperlayer() }
        rings = (0..<3).map { k in
            let r = CALayer()
            r.bounds = CGRect(x: 0, y: 0, width: size * 1.2, height: size * 1.2)
            r.position = CGPoint(x: bounds.midX, y: bounds.midY)
            r.borderColor = color.cgColor
            r.borderWidth = 2
            r.cornerRadius = size * 0.4
            r.cornerCurve = .continuous
            r.opacity = 0
            let grow = CABasicAnimation(keyPath: "bounds.size")
            grow.fromValue = CGSize(width: size * 1.2, height: size * 1.2)
            grow.toValue = CGSize(width: size * 2.2, height: size * 2.2)
            let round = CABasicAnimation(keyPath: "cornerRadius")
            round.fromValue = size * 0.4; round.toValue = size
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.7; fade.toValue = 0
            let g = CAAnimationGroup()
            g.animations = [grow, round, fade]
            g.duration = 2.4
            g.repeatCount = .infinity
            g.timeOffset = 2.4 * Double(k) / 3
            r.add(g, forKey: "pulse")
            layer?.addSublayer(r)
            return r
        }
    }
}
