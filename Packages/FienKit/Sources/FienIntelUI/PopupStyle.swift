import AppKit
import FienEditorView
import FienLSP
import FienTheme

/// Colors and fonts for the intel popups, derived from the editor's theme and style.
@MainActor
struct PopupStyle {
    let background: NSColor
    let border: NSColor
    let foreground: NSColor
    let dimmed: NSColor
    let selection: NSColor
    let accent: NSColor
    let codeBackground: NSColor
    let isDark: Bool
    let font: NSFont
    let boldFont: NSFont
    let proseFont: NSFont
    let theme: Theme

    init(view: EditorView) {
        let t = view.theme
        theme = t
        isDark = t.isDark
        let bg = t.foreground.withAlpha(t.isDark ? 0.06 : 0.035).blended(over: t.background.withAlpha(1))
        background = bg.nsColor
        border = t.foreground.withAlpha(t.isDark ? 0.16 : 0.18).nsColor
        foreground = t.foreground.nsColor
        dimmed = t.foreground.withAlpha(0.55).blended(over: bg).nsColor
        let sel = t.selection.a < 0.5 ? t.selection.withAlpha(min(1, t.selection.a * 2)) : t.selection
        selection = sel.blended(over: bg).nsColor
        accent = t.accent.nsColor
        codeBackground = t.foreground.withAlpha(0.07).blended(over: bg).nsColor
        let size = max(9, view.style.fontSize)
        let family = view.style.fontFamily
        let base = family.isEmpty ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            : (NSFont(name: family, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular))
        font = base
        boldFont = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
        proseFont = NSFont.systemFont(ofSize: max(10, size - 0.5))
    }

    var appearance: NSAppearance? { NSAppearance(named: isDark ? .darkAqua : .aqua) }

    /// Badge letter + color for a completion kind, preferring the theme's syntax colors.
    func badge(for kind: CompletionItemKind?) -> (letter: String, color: NSColor) {
        func cap(_ name: String, _ fallback: NSColor) -> NSColor {
            theme.style(forCapture: name)?.foreground?.nsColor ?? fallback
        }
        guard let kind else { return ("·", dimmed) }
        switch kind {
        case .method: return ("m", cap("function.method", .systemPurple))
        case .function: return ("f", cap("function", .systemPurple))
        case .constructor: return ("c", cap("constructor", .systemPurple))
        case .field: return ("F", cap("property", .systemBlue))
        case .variable: return ("v", cap("variable", .systemBlue))
        case .class: return ("C", cap("type", .systemOrange))
        case .interface: return ("I", cap("type", .systemOrange))
        case .module: return ("M", cap("module", .systemBrown))
        case .property: return ("p", cap("property", .systemBlue))
        case .unit: return ("u", cap("number", .systemTeal))
        case .value: return ("V", cap("constant", .systemTeal))
        case .enum: return ("E", cap("type", .systemOrange))
        case .keyword: return ("k", cap("keyword", .systemPink))
        case .snippet: return ("s", cap("string", .systemGreen))
        case .color: return ("#", cap("constant", .systemTeal))
        case .file: return ("d", dimmed)
        case .reference: return ("r", dimmed)
        case .folder: return ("D", dimmed)
        case .enumMember: return ("e", cap("constant", .systemTeal))
        case .constant: return ("K", cap("constant", .systemTeal))
        case .struct: return ("S", cap("type", .systemOrange))
        case .event: return ("!", cap("keyword", .systemPink))
        case .operator: return ("o", cap("operator", .systemGray))
        case .typeParameter: return ("T", cap("type", .systemOrange))
        case .text: return ("w", dimmed)
        default: return ("·", dimmed)
        }
    }
}

/// Borderless, non-activating child panel: never becomes key, so the editor keeps keyboard focus.
final class PopupPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = true
        hidesOnDeactivate = true
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Attaches to `parent` (if needed) and shows at `frame`.
    func present(in parent: NSWindow, frame: NSRect) {
        setFrame(frame, display: true)
        if self.parent !== parent {
            self.parent?.removeChildWindow(self)
            parent.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
    }

    func dismiss() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }
}

/// Rounded, bordered container used as the panels' content view.
final class PopupContainerView: NSView {
    var fillColor: NSColor = .windowBackgroundColor { didSet { needsDisplay = true } }
    var strokeColor: NSColor = .separatorColor { didSet { needsDisplay = true } }
    let radius: CGFloat = 7

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        fillColor.setFill()
        path.fill()
        strokeColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Screen geometry helpers.
@MainActor
enum PopupGeometry {
    /// Converts a rect in `view` coordinates to screen coordinates.
    static func screenRect(_ rect: NSRect, in view: NSView) -> NSRect? {
        guard let window = view.window else { return nil }
        return window.convertToScreen(view.convert(rect, to: nil))
    }

    static func visibleFrame(for rect: NSRect, window: NSWindow?) -> NSRect {
        let screens = NSScreen.screens
        let s = screens.first { $0.frame.intersects(rect) } ?? window?.screen ?? NSScreen.main
        return s?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// Places a popup of `size` below `anchor` (screen rect) or above it if there's no room.
    /// `preferAbove` flips the preference. Returns the frame and whether it ended up above.
    static func place(size: NSSize, anchor: NSRect, xOffset: CGFloat = 0, preferAbove: Bool, gap: CGFloat = 2,
                      window: NSWindow?) -> (frame: NSRect, above: Bool) {
        let vf = visibleFrame(for: anchor, window: window)
        let spaceBelow = anchor.minY - gap - vf.minY
        let spaceAbove = vf.maxY - (anchor.maxY + gap)
        var above: Bool
        if preferAbove { above = spaceAbove >= size.height || spaceAbove >= spaceBelow }
        else { above = !(spaceBelow >= size.height || spaceBelow >= spaceAbove) }
        var h = size.height
        if above { h = min(h, max(40, spaceAbove)) } else { h = min(h, max(40, spaceBelow)) }
        let y = above ? anchor.maxY + gap : anchor.minY - gap - h
        var x = anchor.minX + xOffset
        x = min(x, vf.maxX - size.width - 4)
        x = max(x, vf.minX + 4)
        return (NSRect(x: x, y: y, width: size.width, height: h), above)
    }
}
