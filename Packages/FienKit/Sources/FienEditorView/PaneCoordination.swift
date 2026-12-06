import Foundation
import FienEditor
import FienSyntax

/// Tracks which `EditorView` the user last worked in for each `Editor` (split panes on one
/// document share an editor). That pane follows the caret on edits/selection changes and drives
/// the editor's shared display map; other panes keep their own scroll position.
@MainActor
enum ActivePane {
    private final class WeakView { weak var view: EditorView?; init(_ v: EditorView) { view = v } }
    private static var active: [ObjectIdentifier: WeakView] = [:]

    static func set(_ view: EditorView, editor: Editor) {
        active[ObjectIdentifier(editor)] = WeakView(view)
    }

    /// True when `view` is the editor's active pane, or no live pane has claimed it yet.
    static func isActive(_ view: EditorView, editor: Editor) -> Bool {
        guard let current = active[ObjectIdentifier(editor)]?.view else { return true }
        return current === view
    }

    static func forget(_ view: EditorView, editor: Editor) {
        let key = ObjectIdentifier(editor)
        if let entry = active[key], entry.view == nil || entry.view === view { active[key] = nil }
    }
}

/// Fans a highlighter's single `onReparse` callback out to every registered observer, so all
/// panes showing the same document redraw when a background parse finishes.
@MainActor
public enum ReparseObservers {
    public struct Token: Hashable, Sendable {
        let highlighter: ObjectIdentifier
        let id: UUID
    }

    private static var observers: [ObjectIdentifier: [(UUID, () -> Void)]] = [:]

    public static func add(_ highlighter: SyntaxHighlighter, _ callback: @escaping () -> Void) -> Token {
        let key = ObjectIdentifier(highlighter)
        let id = UUID()
        observers[key, default: []].append((id, callback))
        highlighter.onReparse = { ReparseObservers.fire(key) }
        return Token(highlighter: key, id: id)
    }

    public static func remove(_ token: Token) {
        observers[token.highlighter]?.removeAll { $0.0 == token.id }
        if observers[token.highlighter]?.isEmpty == true { observers[token.highlighter] = nil }
    }

    static func fire(_ key: ObjectIdentifier) {
        for (_, cb) in observers[key] ?? [] { cb() }
    }

    static func observerCount(for highlighter: SyntaxHighlighter) -> Int {
        observers[ObjectIdentifier(highlighter)]?.count ?? 0
    }
}
