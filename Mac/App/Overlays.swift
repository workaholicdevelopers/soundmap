import AppKit
import SoundmapCore
import SoundmapUI
import SwiftUI

/// Small always-on-top, click-through panel (mic-muted badge).
@MainActor
final class OverlayPanel: NSPanel {
    let host: NSHostingView<AnyView>
    init(_ view: AnyView) {
        host = NSHostingView(rootView: view)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = host
        isReleasedWhenClosed = false
    }

    func set(_ view: AnyView) { host.rootView = view; setContentSize(host.fittingSize) }

    /// The screen that has the mouse.
    static var mouseScreen: NSScreen? {
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) } ?? NSScreen.main
    }
}

/// "Mic muted" badge, top right of the screen with the mouse, while the mic is muted.
@MainActor
final class MicBadge {
    private let panel = OverlayPanel(AnyView(MicMutedBadge().themed()))
    func update(muted: Bool) {
        if muted {
            panel.set(AnyView(MicMutedBadge().themed().padding(16)))
            if let s = OverlayPanel.mouseScreen {
                let f = s.visibleFrame, sz = panel.frame.size
                panel.setFrameOrigin(NSPoint(x: f.maxX - sz.width - 12, y: f.maxY - sz.height - 8))
            }
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }
}
