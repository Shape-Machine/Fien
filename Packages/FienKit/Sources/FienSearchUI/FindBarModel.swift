import Foundation
import Observation
import FienBuffer
import FienEditor
import FienSearch

/// State and behaviour of the in-file find / replace bar.
///
/// Offsets are UTF-8 byte offsets into the active editor's buffer. Small buffers are searched
/// synchronously on every keystroke; large buffers are searched off the main actor after a short
/// debounce, against an immutable buffer snapshot.
@MainActor
@Observable
public final class FindBarModel {
    /// Maximum number of matches collected for highlighting / counting.
    public nonisolated static let matchLimit = 100_000
    /// Buffers at or below this size are searched synchronously.
    nonisolated static let syncSearchBytes = 1 << 20

    public init() {}

    // MARK: Inputs

    /// The editor the bar operates on. The app sets this when the active editor changes.
    public var editor: Editor? {
        didSet {
            guard editor !== oldValue else { return }
            if let oldValue, let changeObserver { oldValue.removeObserver(changeObserver) }
            changeObserver = nil
            scope = nil
            searchAnchor = nil
            if let editor {
                changeObserver = editor.observeChanges { [weak self] change in self?.editorDidChange(change) }
            }
            if inSelection { captureScope() }
            recompute(reason: .external)
        }
    }

    public var isVisible: Bool = false
    public var showReplace: Bool = false

    /// The search string. Changing it searches live.
    public var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            recompute(reason: .typing)
        }
    }

    public var replacement: String = ""

    public var isRegex: Bool = false { didSet { if isRegex != oldValue { recompute(reason: .options) } } }
    public var caseSensitive: Bool = false { didSet { if caseSensitive != oldValue { recompute(reason: .options) } } }
    public var wholeWord: Bool = false { didSet { if wholeWord != oldValue { recompute(reason: .options) } } }
    public var inSelection: Bool = false {
        didSet {
            guard inSelection != oldValue else { return }
            if inSelection { captureScope() } else { scope = nil }
            recompute(reason: .options)
        }
    }

    // MARK: Outputs

    public private(set) var matches: [Range<Int>] = []
    public private(set) var currentIndex: Int?
    public private(set) var errorText: String?
    /// True when the match count hit `matchLimit` (the counter shows "N+").
    public private(set) var isCapped: Bool = false
    /// True while a background search for a large buffer is pending.
    public private(set) var isSearching: Bool = false

    /// Pushes match highlights into the editor view (`EditorView.decorations`).
    @ObservationIgnored public var onDecorationsChanged: (([Range<Int>], Range<Int>?) -> Void)?
    /// Asks the app to scroll the editor so the range is visible.
    @ObservationIgnored public var onReveal: ((Range<Int>) -> Void)?

    /// Incremented by `show()`; the view focuses (and selects) the query field when it changes.
    public var focusRequest: Int = 0

    /// "3 of 41", "No results", "41 matches", or "" for an empty query.
    public var statusText: String {
        if let errorText { return errorText }
        if query.isEmpty { return "" }
        if isSearching && matches.isEmpty { return "Searching…" }
        if matches.isEmpty { return "No results" }
        let total = matches.count.formatted() + (isCapped ? "+" : "")
        if let currentIndex { return "\((currentIndex + 1).formatted()) of \(total)" }
        return matches.count == 1 ? "1 match" : "\(total) matches"
    }

    // MARK: Private state

    @ObservationIgnored private var changeObserver: UUID?
    /// Ranges searched when `inSelection` is on (kept in sync with edits).
    @ObservationIgnored private var scope: [Range<Int>]?
    /// Where incremental search starts from while typing a query.
    @ObservationIgnored private var searchAnchor: Int?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// Editor version the current `matches` were computed for.
    @ObservationIgnored private var matchesVersion: Int?
    @ObservationIgnored private var matchesKey: SearchKey?

    private struct SearchKey: Equatable {
        var query: FindQuery
        var scope: [Range<Int>]?
    }

    private enum Reason { case typing, options, external }

    /// In-selection search with a captured scope: the editor selection is left alone.
    private var isScoped: Bool { inSelection && scope != nil }

    private var findQuery: FindQuery {
        FindQuery(pattern: query, isRegex: isRegex, caseSensitive: caseSensitive, wholeWord: wholeWord)
    }

    // MARK: Commands

    /// Shows the bar (Cmd+F / Cmd+Opt+F). Seeds the query from the primary selection when it is a
    /// non-empty single line; a multi-line selection becomes the in-selection scope instead.
    public func show(replace: Bool, seedFromSelection: Bool) {
        showReplace = replace
        searchAnchor = nil
        if seedFromSelection, let editor {
            let sel = editor.selections.primary
            if !sel.isEmpty {
                let text = editor.text(in: sel.range)
                if !text.contains("\n") {
                    let seeded = isRegex ? NSRegularExpression.escapedPattern(for: text) : text
                    if seeded != query {
                        searchAnchor = sel.lower
                        query = seeded
                    }
                } else if inSelection {
                    captureScope()
                }
            }
        }
        let wasVisible = isVisible
        isVisible = true
        focusRequest &+= 1
        if !wasVisible || matchesVersion != editor?.version { recompute(reason: .external) } else { publishDecorations() }
    }

    public func hide() {
        isVisible = false
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
        searchAnchor = nil
        onDecorationsChanged?([], nil)
    }

    public func findNext() { step(forward: true) }
    public func findPrevious() { step(forward: false) }

    /// Replaces the current match (if the primary selection is a match) and moves to the next one.
    public func replaceCurrent() {
        guard let editor, !query.isEmpty else { return }
        flush()
        let target: Int?
        if isScoped {
            target = currentIndex.flatMap { matches.indices.contains($0) ? $0 : nil }
        } else {
            target = matchIndex(exactly: editor.selections.primary.range)
        }
        guard let i = target else {
            findNext()
            return
        }
        let r = matches[i]
        let q = findQuery
        let newText = q.isRegex
            ? regexReplacements(for: [r], query: q, buffer: editor.buffer, scope: inSelection ? scope : nil)[0]
            : replacement
        let newBytes = Array(newText.utf8)
        let caret = r.lowerBound + newBytes.count
        editor.transact([TextEdit(range: r, text: newBytes)], selections: isScoped ? nil : SelectionSet(caret: caret), kind: .other)
        // The change observer recomputed matches synchronously or scheduled a search; select the next one.
        flush()
        searchAnchor = nil
        guard !matches.isEmpty else { publishDecorations(); return }
        let next = matches.firstIndex { $0.lowerBound >= caret } ?? 0
        select(index: next)
    }

    /// Replaces every match in one undoable transaction. Supports regex templates ($0, $1, \n, \t).
    public func replaceAll() {
        guard let editor, !query.isEmpty else { return }
        let q = findQuery
        let all: [Range<Int>]
        do {
            all = try collect(q, buffer: editor.buffer, scope: scope, limit: Int.max)
        } catch {
            errorText = Self.message(for: error)
            return
        }
        guard !all.isEmpty else { return }
        let edits: [TextEdit]
        if q.isRegex {
            let texts = regexReplacements(for: all, query: q, buffer: editor.buffer, scope: scope)
            edits = zip(all, texts).map { TextEdit(range: $0, string: $1) }
        } else {
            let literal = Array(replacement.utf8)
            edits = all.map { TextEdit(range: $0, text: literal) }
        }
        editor.transact(edits, kind: .other)
        flush()
    }

    /// Alt+Enter: turns every match into a selection (multi-cursor) and closes the bar.
    public func selectAllMatches() {
        guard let editor else { return }
        flush()
        guard !matches.isEmpty else { return }
        let primaryRange = currentIndex.map { matches[$0] } ?? matches[0]
        let sels = matches.map { Selection(anchor: $0.lowerBound, head: $0.upperBound) }
        let primary = matches.firstIndex(of: primaryRange) ?? 0
        editor.setSelections(SelectionSet(sels, primary: primary))
        onReveal?(primaryRange)
        hide()
    }

    /// Cmd+E: uses the primary selection (or the word at the caret) as the find string.
    public func useSelectionForFind() {
        guard let editor else { return }
        let sel = editor.selections.primary
        var range = sel.range
        if sel.isEmpty {
            let line = editor.buffer.line(at: sel.head)
            let start = editor.buffer.lineStart(line)
            let w = TextUnicode.wordRange(in: editor.lineBytes(line), at: sel.head - start)
            guard !w.isEmpty else { return }
            range = (start + w.lowerBound)..<(start + w.upperBound)
        }
        let text = editor.text(in: range)
        guard !text.isEmpty, !text.contains("\n") else { return }
        searchAnchor = range.lowerBound
        let seeded = isRegex ? NSRegularExpression.escapedPattern(for: text) : text
        if seeded == query { recompute(reason: .external) } else { query = seeded }
    }

    /// Recomputes matches (after external edits or when the active editor changes).
    public func refresh() {
        recompute(reason: .external)
    }

    // MARK: Navigation

    private func step(forward: Bool) {
        guard let editor, !query.isEmpty else { return }
        flush()
        searchAnchor = nil
        guard !matches.isEmpty else { return }
        if isScoped {
            // The editor selection is the scope; navigate by index without touching it.
            let n = matches.count
            let index: Int
            if let c = currentIndex { index = ((c + (forward ? 1 : -1)) % n + n) % n } else { index = forward ? 0 : n - 1 }
            select(index: index)
            return
        }
        let sel = editor.selections.primary
        let index: Int
        if forward {
            let from = sel.isEmpty ? sel.head : sel.upper
            // An empty selection sitting on a match start selects that match first.
            index = matches.firstIndex { $0.lowerBound >= from && $0 != sel.range } ?? 0
        } else {
            let to = sel.isEmpty ? sel.head : sel.lower
            index = matches.lastIndex { $0.upperBound <= to && $0 != sel.range } ?? (matches.count - 1)
        }
        select(index: index)
    }

    private func select(index: Int) {
        guard let editor, matches.indices.contains(index) else { return }
        let r = matches[index]
        currentIndex = index
        if !isScoped {
            editor.setSelection(Selection(anchor: r.lowerBound, head: r.upperBound))
        }
        publishDecorations()
        onReveal?(r)
    }

    private func matchIndex(exactly r: Range<Int>) -> Int? {
        guard !r.isEmpty else { return nil }
        let i = lowerBoundIndex(r.lowerBound)
        return i < matches.count && matches[i] == r ? i : nil
    }

    /// First index whose match starts at or after `offset`.
    private func lowerBoundIndex(_ offset: Int) -> Int {
        var lo = 0, hi = matches.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if matches[mid].lowerBound < offset { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: Searching

    private func captureScope() {
        guard let editor else { scope = nil; return }
        let ranges = editor.selections.all.map(\.range).filter { !$0.isEmpty }
        scope = ranges.isEmpty ? nil : ranges
    }

    private func editorDidChange(_ change: EditorChange) {
        if var s = scope {
            for c in change.changes {
                let e = [TextEdit(range: c.range, text: c.newText)]
                s = s.map { r in
                    let lo = Editor.map(r.lowerBound, through: e, stickToEnd: false)
                    let hi = max(lo, Editor.map(r.upperBound, through: e, stickToEnd: true))
                    return lo..<hi
                }
            }
            scope = s
        }
        guard isVisible else { matchesVersion = nil; return }
        recompute(reason: .external)
    }

    /// Ensures `matches` reflect the current buffer and query (synchronously).
    private func flush() {
        guard let editor else { return }
        let key = SearchKey(query: findQuery, scope: inSelection ? scope : nil)
        if matchesVersion == editor.version && matchesKey == key && !isSearching { return }
        searchTask?.cancel()
        searchTask = nil
        generation += 1
        isSearching = false
        do {
            let found = try collect(key.query, buffer: editor.buffer, scope: key.scope, limit: Self.matchLimit)
            apply(found, error: nil, version: editor.version, key: key, reason: .external)
        } catch {
            apply([], error: error, version: editor.version, key: key, reason: .external)
        }
    }

    private func recompute(reason: Reason) {
        searchTask?.cancel()
        searchTask = nil
        generation += 1
        guard let editor, !query.isEmpty else {
            matches = []
            currentIndex = nil
            errorText = nil
            isCapped = false
            isSearching = false
            matchesVersion = editor?.version
            matchesKey = nil
            publishDecorations()
            return
        }
        if reason == .typing && searchAnchor == nil {
            searchAnchor = editor.selections.primary.lower
        }
        // While hidden, only keep the query; search when shown.
        guard isVisible else { matchesVersion = nil; return }

        let key = SearchKey(query: findQuery, scope: inSelection ? scope : nil)
        let buffer = editor.buffer
        let version = editor.version
        if buffer.length <= Self.syncSearchBytes {
            do {
                let found = try collect(key.query, buffer: buffer, scope: key.scope, limit: Self.matchLimit)
                apply(found, error: nil, version: version, key: key, reason: reason)
            } catch {
                apply([], error: error, version: version, key: key, reason: reason)
            }
            return
        }
        let gen = generation
        isSearching = true
        let debounce = reason == .typing || reason == .external
        searchTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(80)) }
            guard !Task.isCancelled else { return }
            let result: Result<[Range<Int>], Error> = await Task.detached(priority: .userInitiated) {
                Result { try FindBarModel.collectDetached(key.query, buffer: buffer, scope: key.scope, limit: FindBarModel.matchLimit) }
            }.value
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.isSearching = false
            switch result {
            case .success(let found): self.apply(found, error: nil, version: version, key: key, reason: reason)
            case .failure(let error): self.apply([], error: error, version: version, key: key, reason: reason)
            }
        }
    }

    private func collect(_ q: FindQuery, buffer: TextBuffer, scope: [Range<Int>]?, limit: Int) throws -> [Range<Int>] {
        try Self.collectDetached(q, buffer: buffer, scope: scope, limit: limit)
    }

    nonisolated static func collectDetached(_ q: FindQuery, buffer: TextBuffer, scope: [Range<Int>]?, limit: Int) throws -> [Range<Int>] {
        guard !q.pattern.isEmpty else { return [] }
        if InBufferSearch.needsRegex(q) {
            _ = try InBufferSearch.makeRegex(q)  // surface invalid patterns
            let size = scope.map { $0.reduce(0) { max($0, $1.count) } } ?? buffer.length
            if size > InBufferSearch.regexMaxBytes { throw TooLargeError() }
        }
        guard let scope else { return try InBufferSearch.findAll(q, in: buffer, limit: limit) }
        var out: [Range<Int>] = []
        for r in scope.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let clamped = min(r.lowerBound, buffer.length)..<min(r.upperBound, buffer.length)
            guard !clamped.isEmpty else { continue }
            out += try InBufferSearch.findAll(q, in: buffer, limit: max(1, limit - out.count), range: clamped)
            if out.count >= limit { break }
        }
        return out
    }

    struct TooLargeError: Error {}

    static func message(for error: Error) -> String {
        switch error {
        case FindError.invalidRegex(let msg):
            // NSRegularExpression messages are verbose; keep the bar compact.
            return msg.isEmpty ? "Invalid regular expression" : "Invalid regex"
        case is TooLargeError:
            return "Too large for regex search"
        default:
            return error.localizedDescription
        }
    }

    private func apply(_ found: [Range<Int>], error: Error?, version: Int, key: SearchKey, reason: Reason) {
        guard let editor else { return }
        matches = found
        isCapped = found.count >= Self.matchLimit
        errorText = error.map(Self.message(for:))
        matchesVersion = version
        matchesKey = key
        guard !found.isEmpty else {
            currentIndex = nil
            publishDecorations()
            return
        }
        switch reason {
        case .typing, .options:
            // Incremental search: jump to the first match at/after where the search started.
            let anchor = searchAnchor ?? editor.selections.primary.lower
            let i = lowerBoundIndex(anchor)
            select(index: i < found.count ? i : 0)
        case .external:
            // Keep the selection; mark the match under/after the primary caret as current.
            let sel = editor.selections.primary
            if let exact = matchIndex(exactly: sel.range) {
                currentIndex = exact
            } else {
                let i = lowerBoundIndex(sel.lower)
                currentIndex = i < found.count ? i : nil
            }
            publishDecorations()
        }
    }

    private func publishDecorations() {
        guard isVisible else { return }
        let current = currentIndex.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        onDecorationsChanged?(matches, current)
    }

    // MARK: Replacement templates

    /// Regex-mode replacement text for each of `ranges` (sorted matches of `q`). Templates (`$0`,
    /// `$1`…, `\n`, `\t`) are expanded against the match in its context: the regex runs over the
    /// same text the search ran on (the whole buffer, or the scope range holding the match) with
    /// transparent bounds, so lookbehind/lookahead/anchors behave as during the search. (Expanding
    /// a match re-matched in isolation lost that context and inserted a literal `$1`.)
    private func regexReplacements(for ranges: [Range<Int>], query q: FindQuery, buffer: TextBuffer, scope: [Range<Int>]?) -> [String] {
        let t = replacement.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
        guard let regex = try? InBufferSearch.makeRegex(q) else { return ranges.map { _ in t } }
        let regions: [Range<Int>]
        if let scope {
            regions = scope.sorted { $0.lowerBound < $1.lowerBound }
                .map { min($0.lowerBound, buffer.length)..<min($0.upperBound, buffer.length) }
                .filter { !$0.isEmpty }
        } else {
            regions = [0..<buffer.length]
        }
        var out = [String?](repeating: nil, count: ranges.count)
        var assigned = Set<Int>()
        for region in regions {
            let idx = ranges.indices.filter { !assigned.contains($0) && region.contains(ranges[$0].lowerBound) && ranges[$0].upperBound <= region.upperBound }
            guard !idx.isEmpty else { continue }
            let rel = idx.map { (ranges[$0].lowerBound - region.lowerBound)..<(ranges[$0].upperBound - region.lowerBound) }
            let texts = RegexTemplate.expansions(regex: regex, text: buffer.bytes(in: region), matches: rel, template: t)
            for (k, i) in idx.enumerated() { out[i] = texts[k]; assigned.insert(i) }
        }
        // Fallback (a match that no longer re-matches in place): expand it in isolation.
        return out.enumerated().map { i, s in
            if let s { return s }
            let matched = buffer.string(in: ranges[i])
            let ns = matched as NSString
            guard let m = regex.firstMatch(in: matched, range: NSRange(location: 0, length: ns.length)) else { return t }
            return regex.replacementString(for: m, in: matched, offset: 0, template: t)
        }
    }
}
