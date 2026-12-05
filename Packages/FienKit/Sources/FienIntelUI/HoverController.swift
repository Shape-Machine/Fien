import AppKit
import FienEditorView

/// Hover documentation / diagnostics popup.
@MainActor
public final class HoverController {
    private let panel = PopupPanel()
    private let container = PopupContainerView(frame: .zero)
    private let text = PopupTextView()
    private var trackingView: HoverTrackingView?
    private var pendingHide = false

    public static let maxSize = NSSize(width: 520, height: 360)

    public init() {
        let tracking = HoverTrackingView(frame: .zero)
        tracking.onExit = { [weak self] in
            guard let self, self.pendingHide else { return }
            self.hide()
        }
        trackingView = tracking
        container.addSubview(text.scrollView)
        tracking.addSubview(container)
        panel.contentView = tracking
    }

    public var isVisible: Bool { panel.isVisible }

    /// Shows Markdown documentation near `rect` (view coordinates), above it when there's room.
    public func show(markdown: String, at rect: NSRect, in view: EditorView) {
        let style = PopupStyle(view: view)
        let rendered = MarkdownRenderer(style: style).render(markdown)
        guard rendered.length > 0 else { hide(); return }
        present(rendered, style: style, at: rect, in: view)
    }

    /// Shows diagnostic messages as a plain list.
    public func showDiagnostics(_ messages: [String], at rect: NSRect, in view: EditorView) {
        let msgs = messages.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !msgs.isEmpty else { hide(); return }
        let style = PopupStyle(view: view)
        let out = NSMutableAttributedString()
        let ps = NSMutableParagraphStyle()
        ps.paragraphSpacing = 4
        ps.lineSpacing = 1.5
        if msgs.count > 1 {
            ps.headIndent = 12
        }
        for (i, m) in msgs.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            if msgs.count > 1 {
                out.append(NSAttributedString(string: "\u{2022} ", attributes: [.font: style.proseFont, .foregroundColor: style.dimmed, .paragraphStyle: ps]))
            }
            out.append(NSAttributedString(string: m, attributes: [.font: style.proseFont, .foregroundColor: style.foreground, .paragraphStyle: ps]))
        }
        present(out, style: style, at: rect, in: view)
    }

    /// Hides the popup. If the mouse is inside the popup (e.g. the user moved there to scroll or select),
    /// hiding is deferred until it leaves.
    public func hide() {
        if panel.isVisible, NSPointInRect(NSEvent.mouseLocation, panel.frame) {
            pendingHide = true
            return
        }
        pendingHide = false
        panel.dismiss()
    }

    private func present(_ s: NSAttributedString, style: PopupStyle, at rect: NSRect, in view: EditorView) {
        guard let window = view.window, let anchor = PopupGeometry.screenRect(rect, in: view) else { return }
        pendingHide = false
        panel.appearance = style.appearance
        container.fillColor = style.background
        container.strokeColor = style.border
        text.setText(s)
        let size = text.fittingSize(maxSize: Self.maxSize)
        let placed = PopupGeometry.place(size: size, anchor: anchor, xOffset: -text.inset.width, preferAbove: true, gap: 3, window: window)
        let bounds = NSRect(origin: .zero, size: placed.frame.size)
        trackingView?.frame = bounds
        container.frame = bounds
        text.layout(in: bounds.insetBy(dx: 1, dy: 1))
        panel.present(in: window, frame: placed.frame)
    }
}

/// Content view that reports when the mouse leaves the panel.
final class HoverTrackingView: NSView {
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }

    override func mouseExited(with event: NSEvent) { onExit?() }
}
