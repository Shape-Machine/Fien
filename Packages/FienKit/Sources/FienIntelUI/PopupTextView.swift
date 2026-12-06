import AppKit

/// A scrollable, read-only attributed text area with a transparent background, sized to its content.
@MainActor
final class PopupTextView: NSObject, NSTextViewDelegate {
    let scrollView: NSScrollView
    let textView: NSTextView
    let inset = NSSize(width: 10, height: 8)

    override init() {
        scrollView = NSScrollView(frame: .zero)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.verticalScrollElasticity = .allowed

        let tv = NSTextView(frame: .zero)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.textContainerInset = inset
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView = tv
        scrollView.documentView = tv
        super.init()
        tv.delegate = self
    }

    /// What clicking a link in hover/doc text (server-supplied markdown) may do.
    enum LinkAction: Equatable { case open(URL), reveal(URL), ignore }

    /// Only web and mail links open; `file:` links are revealed in Finder (never launched);
    /// any other scheme (custom app handlers, `javascript:` …) is ignored.
    nonisolated static func action(for link: Any) -> LinkAction {
        let url: URL? = (link as? URL) ?? (link as? String).flatMap { URL(string: $0) }
        guard let url, let scheme = url.scheme?.lowercased() else { return .ignore }
        switch scheme {
        case "http", "https", "mailto": return .open(url)
        case "file": return .reveal(url)
        default: return .ignore
        }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        switch Self.action(for: link) {
        case .open(let u): NSWorkspace.shared.open(u)
        case .reveal(let u): NSWorkspace.shared.activateFileViewerSelecting([u])
        case .ignore: NSSound.beep()
        }
        return true  // handled: never fall back to NSTextView's default (opens any scheme)
    }

    func setText(_ s: NSAttributedString) {
        textView.textStorage?.setAttributedString(s)
        textView.scroll(.zero)
    }

    /// Size needed to show the text, constrained to `maxSize` (the text wraps at `maxSize.width`).
    func fittingSize(maxSize: NSSize, minWidth: CGFloat = 60) -> NSSize {
        guard let storage = textView.textStorage, storage.length > 0 else { return NSSize(width: minWidth, height: inset.height * 2) }
        let avail = maxSize.width - inset.width * 2
        let rect = storage.boundingRect(with: NSSize(width: avail, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        let w = min(maxSize.width, max(minWidth, ceil(rect.width) + inset.width * 2 + 2))
        // Re-measure at the final width, since narrower widths can wrap differently.
        let rect2 = storage.boundingRect(with: NSSize(width: w - inset.width * 2, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading])
        let h = min(maxSize.height, ceil(rect2.height) + inset.height * 2 + 2)
        return NSSize(width: w, height: h)
    }

    func layout(in frame: NSRect) {
        scrollView.frame = frame
        textView.frame = NSRect(x: 0, y: 0, width: scrollView.contentSize.width, height: textView.frame.height)
        textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.sizeToFit()
    }
}
