import AppKit
import SwiftUI

// AppKit only shows its own tooltips (SwiftUI's .help) while the app is active, and this panel
// never activates: it is a non-activating panel in an accessory app. So the panel draws its own.

extension View {
    /// Tooltip that shows on hover even though the app is never active.
    func tip(_ text: String) -> some View {
        background(HoverTip(text: text)).accessibilityHint(text)
    }
}

struct HoverTip: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> TipTrackingView { TipTrackingView(text: text) }
    func updateNSView(_ view: TipTrackingView, context: Context) { view.text = text }
}

/// Watches the mouse over its bounds and never takes a click, so it can sit behind or on top of a control.
final class TipTrackingView: NSView {
    var text: String {
        didSet { if text != oldValue { TipWindow.shared.textChanged(for: self) } }
    }

    init(text: String) {
        self.text = text
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { TipWindow.shared.entered(self) }
    override func mouseExited(with event: NSEvent) { TipWindow.shared.exited(self) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { TipWindow.shared.exited(self) }
    }
}

/// The one tooltip bubble: a small click-through child window, so it can hang outside the panel
/// (the minimised panel is only as tall as its header).
final class TipWindow {
    static let shared = TipWindow()

    private static let delay: TimeInterval = 0.6
    private static let maxTextWidth: CGFloat = 230

    private let window: NSPanel
    private let label = NSTextField(wrappingLabelWithString: "")
    private weak var target: TipTrackingView?
    private var pending: DispatchWorkItem?
    private var lastHidden = Date.distantPast

    private init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none

        let bubble = NSView()
        bubble.wantsLayer = true
        bubble.layer?.backgroundColor = NSColor(srgbRed: 0.22, green: 0.22, blue: 0.24, alpha: 1).cgColor
        bubble.layer?.cornerRadius = 6
        bubble.layer?.borderWidth = 1
        bubble.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        label.font = .systemFont(ofSize: 11)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.isSelectable = false
        bubble.addSubview(label)
        window.contentView = bubble

        // A click or scroll dismisses the tip, like the system's.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] e in
            self?.dismiss()
            return e
        }
    }

    func entered(_ view: TipTrackingView) {
        pending?.cancel()
        target = view
        // Moving from one button straight to the next shows the next tip at once.
        let wait = Date().timeIntervalSince(lastHidden) < 0.4 ? 0.05 : Self.delay
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.target === view else { return }
            self.show(for: view)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    func exited(_ view: TipTrackingView) {
        guard target === view else { return }
        target = nil
        hide()
    }

    func textChanged(for view: TipTrackingView) {
        if target === view, window.isVisible { show(for: view) }
    }

    /// Hide until the mouse leaves and comes back.
    private func dismiss() {
        target = nil
        hide()
    }

    private func hide() {
        pending?.cancel()
        pending = nil
        guard window.isVisible else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
        lastHidden = Date()
    }

    private func show(for view: TipTrackingView) {
        guard let host = view.window, host.isVisible, !view.text.isEmpty else { return }
        label.stringValue = view.text
        let pad = NSSize(width: 8, height: 5)
        let fit = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: Self.maxTextWidth, height: 1000)) ?? .zero
        let text = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        let size = NSSize(width: text.width + pad.width * 2, height: text.height + pad.height * 2)
        label.frame = NSRect(origin: NSPoint(x: pad.width, y: pad.height), size: text)

        // Centred under the control; above it if there's no room below; kept on screen.
        let anchor = host.convertToScreen(view.convert(view.bounds, to: nil))
        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height - 6)
        if let screen = (host.screen ?? NSScreen.main)?.visibleFrame {
            if origin.y < screen.minY { origin.y = anchor.maxY + 6 }
            origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - size.width - 4)
        }
        window.setFrame(NSRect(origin: origin, size: size), display: true)
        if window.parent !== host {
            window.parent?.removeChildWindow(window)
            host.addChildWindow(window, ordered: .above)   // moves and hides with the panel
        }
        window.orderFront(nil)
    }
}
