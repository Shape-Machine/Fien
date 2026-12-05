import AppKit
import FienEditorView
import FienLSP

/// Signature help popup: active signature with the active parameter emphasized, shown above the caret.
@MainActor
public final class SignatureHelpController {
    private let panel = PopupPanel()
    private let container = PopupContainerView(frame: .zero)
    private let text = PopupTextView()
    private var help: SignatureHelp?
    private var activeIndex = 0
    private weak var view: EditorView?
    private var rect: NSRect = .zero

    public static let maxSize = NSSize(width: 640, height: 260)

    public init() {
        container.addSubview(text.scrollView)
        panel.contentView = container
    }

    public var isVisible: Bool { panel.isVisible }

    /// Shows the active signature above `rect` (caret rect, view coordinates). If the same set of signatures is
    /// already showing, the user's Up/Down choice is kept unless the server changed `activeSignature`.
    public func show(_ help: SignatureHelp, at rect: NSRect, in view: EditorView) {
        guard !help.signatures.isEmpty else { hide(); return }
        let sameSignatures = isVisible && self.help.map { $0.signatures.map(\.label) == help.signatures.map(\.label) } == true
        let serverActive = min(max(0, help.activeSignature ?? 0), help.signatures.count - 1)
        if !(sameSignatures && self.help?.activeSignature == help.activeSignature) {
            activeIndex = serverActive
        }
        self.help = help
        self.view = view
        self.rect = rect
        render()
    }

    /// Up/Down cycle signatures (when there are several); Escape hides. Returns true if consumed.
    public func handleKey(_ event: NSEvent) -> Bool {
        guard isVisible, let help else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 53: // Escape
            hide()
            return true
        case 125, 126: // Down, Up
            guard mods.isEmpty, help.signatures.count > 1 else { return false }
            let n = help.signatures.count
            activeIndex = (activeIndex + (event.keyCode == 125 ? 1 : n - 1)) % n
            render()
            return true
        default:
            return false
        }
    }

    public func hide() {
        panel.dismiss()
        help = nil
    }

    // MARK: Rendering

    private func render() {
        guard let help, let view, let window = view.window,
              let anchor = PopupGeometry.screenRect(rect, in: view) else { return }
        let style = PopupStyle(view: view)
        let s = Self.attributedSignature(help, index: activeIndex, style: style)
        panel.appearance = style.appearance
        container.fillColor = style.background
        container.strokeColor = style.border
        text.setText(s)
        let size = text.fittingSize(maxSize: Self.maxSize, minWidth: 80)
        let placed = PopupGeometry.place(size: size, anchor: anchor, xOffset: -text.inset.width, preferAbove: true, gap: 2, window: window)
        let bounds = NSRect(origin: .zero, size: placed.frame.size)
        container.frame = bounds
        text.layout(in: bounds.insetBy(dx: 1, dy: 1))
        panel.present(in: window, frame: placed.frame)
    }

    static func attributedSignature(_ help: SignatureHelp, index: Int, style: PopupStyle) -> NSAttributedString {
        let sig = help.signatures[index]
        let out = NSMutableAttributedString()
        let code: [NSAttributedString.Key: Any] = [.font: style.font, .foregroundColor: style.foreground]
        if help.signatures.count > 1 {
            out.append(NSAttributedString(string: "\(index + 1)/\(help.signatures.count)  ",
                                          attributes: [.font: style.font, .foregroundColor: style.dimmed]))
        }
        let labelStart = out.length
        out.append(NSAttributedString(string: sig.label, attributes: code))

        // Active parameter: signature-level value wins, then help-level (only meaningful for the server's active signature).
        let activeParam: Int? = sig.activeParameter ?? help.activeParameter
        var paramDoc: String?
        if let ap = activeParam, let params = sig.parameters, params.indices.contains(ap) {
            let p = params[ap]
            if let r = p.label.utf16Range(in: sig.label), !r.isEmpty {
                let nsr = NSRange(location: labelStart + r.lowerBound, length: r.count)
                out.addAttributes([.font: style.boldFont, .foregroundColor: style.accent,
                                   .underlineStyle: NSUnderlineStyle.single.rawValue,
                                   .underlineColor: style.accent.withAlphaComponent(0.5)], range: nsr)
            }
            if let d = p.documentation?.markdown.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                let name = p.label.text(in: sig.label)
                paramDoc = "`\(name)`: " + d
            }
        }

        let renderer = MarkdownRenderer(style: style)
        if let paramDoc {
            out.append(NSAttributedString(string: "\n", attributes: code))
            let r = NSMutableAttributedString(attributedString: renderer.render(paramDoc))
            out.append(r)
        }
        if let d = sig.documentation?.markdown.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
            out.append(NSAttributedString(string: "\n", attributes: code))
            let r = NSMutableAttributedString(attributedString: renderer.render(d))
            r.addAttribute(.foregroundColor, value: style.dimmed, range: NSRange(location: 0, length: r.length))
            out.append(r)
        }
        return out
    }
}
