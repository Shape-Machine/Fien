import AppKit
import SwiftUI
import FienBuffer
import FienEditor
import FienEditorView
import FienGit
import FienSettings
import FienSyntax
import FienTheme
import FienWorkspace

enum HunkAction: Sendable { case stage, unstage, revert }

/// The content and selection behind one diff tab.
@MainActor
@Observable
final class DiffModel {
    private(set) var spec: DiffSpec
    private(set) var rows: [DiffRow] = []
    private(set) var hunks: [DiffHunk] = []
    /// Two columns, or one column with removed lines above added ones (the `diff_layout` setting).
    private(set) var layout: DiffLayoutMode = .sideBySide
    /// The row at the top of the view when it was last taken off screen (restored when shown again,
    /// in either layout).
    @ObservationIgnored var scrollAnchor: (row: DiffRow, offset: CGFloat)?
    /// Shown instead of rows: "No changes", "Binary file", an error.
    private(set) var message: String?
    var selection = LineSelection() { didSet { if selection != oldValue { revision += 1 } } }
    /// Bumped whenever what's drawn changes.
    private(set) var revision = 0
    /// Bumped when the compared texts change (drawn lines must be rebuilt).
    @ObservationIgnored private(set) var textRevision = 0
    @ObservationIgnored private(set) var oldLines: [Substring] = []
    @ObservationIgnored private(set) var newLines: [Substring] = []
    @ObservationIgnored private(set) var oldText: String?
    @ObservationIgnored private(set) var newText: String?
    /// The file exists on the old side (false for a new or untracked file).
    @ObservationIgnored private(set) var oldExists = true
    @ObservationIgnored private(set) var oldHighlighter: SyntaxHighlighter?
    @ObservationIgnored private(set) var newHighlighter: SyntaxHighlighter?
    @ObservationIgnored private(set) var oldLineStarts: [Int] = []
    @ObservationIgnored private(set) var newLineStarts: [Int] = []
    @ObservationIgnored private var expanded: Set<Int> = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var discovered: GitRepository?
    @ObservationIgnored weak var controller: WorkspaceWindowController?

    /// Models by diff tab, so a tab keeps its selection and folds while other tabs are shown.
    private static var models: [UUID: DiffModel] = [:]

    static func model(for doc: Document, controller: WorkspaceWindowController) -> DiffModel? {
        guard let spec = doc.diff else { return nil }
        if let m = models[doc.id] { return m }
        // Prune tabs closed in any window (the cache is app-wide: pruning by this window's tabs
        // alone would throw away the diff state of every other window).
        let windows = controller.app.windows.contains { $0 === controller } ? controller.app.windows : controller.app.windows + [controller]
        let open = Set(windows.flatMap { $0.workspace.allDocuments.map(\.id) })
        models = models.filter { open.contains($0.key) && $0.value.controller != nil }
        let m = DiffModel(spec: spec, controller: controller)
        models[doc.id] = m
        return m
    }

    init(spec: DiffSpec, controller: WorkspaceWindowController) {
        self.spec = spec
        self.controller = controller
    }

    static let maxBytes = 8 << 20
    static let maxLines = 40_000

    var git: GitCoordinator? { controller?.workspace.gitFolder(repoRoot: spec.repoRoot)?.git }

    private func repository() async -> GitRepository? {
        if let r = git?.repository { return r }
        if discovered == nil { discovered = await GitRepository.discover(at: spec.repoRoot) }
        return discovered
    }

    func update(spec new: DiffSpec) {
        guard new != spec else { return }
        spec = new
        selection = LineSelection()
        expanded = []
        oldText = nil
        newText = nil
        reload()
    }

    func reload() {
        loadTask?.cancel()
        let spec = self.spec
        loadTask = Task { [weak self] in
            guard let self else { return }
            guard let repo = await self.repository() else { self.show("This file isn’t in a Git repository."); return }
            do {
                let (o, n) = try await Self.load(spec, repo: repo)
                guard !Task.isCancelled, spec == self.spec else { return }
                await self.apply(old: o, new: n)
            } catch {
                guard !Task.isCancelled else { return }
                self.show(error.localizedDescription)
            }
        }
    }

    private func show(_ text: String) {
        message = text
        rows = []
        hunks = []
        // Nothing is shown any more: a stale selection or texts must not drive stage/revert actions,
        // and the next successful load must not be skipped as "unchanged".
        selection = LineSelection()
        oldText = nil
        newText = nil
        textRevision += 1
        revision += 1
    }

    /// The two sides' bytes (nil = the file isn't on that side).
    private static func load(_ spec: DiffSpec, repo: GitRepository) async throws -> (Data?, Data?) {
        switch spec.mode {
        case .unstaged:
            let old = try await repo.contentData(of: spec.path, at: nil)
            return (old, FileManager.default.contents(atPath: spec.fileURL.path))
        case .staged:
            return (try await repo.contentData(of: spec.path, at: "HEAD"), try await repo.contentData(of: spec.path, at: nil))
        case .commit(let oid, _, _, let previous):
            return (try await repo.contentData(of: previous ?? spec.path, at: oid + "^"),
                    try await repo.contentData(of: spec.path, at: oid))
        }
    }

    private static func text(_ data: Data?) -> String?? {
        guard let data else { return .some(nil) }
        if data.prefix(8000).contains(0) { return nil }
        guard let s = String(data: data, encoding: .utf8) else { return nil }
        return .some(s)
    }

    private func apply(old: Data?, new: Data?) async {
        if (old?.count ?? 0) > Self.maxBytes || (new?.count ?? 0) > Self.maxBytes {
            show("This file is too large to compare here.")
            return
        }
        guard let o = Self.text(old), let n = Self.text(new) else {
            show("Binary file: there’s no text to compare.")
            return
        }
        let ot = o ?? "", nt = n ?? ""
        if ot == oldText, nt == newText, message == nil || !rows.isEmpty { return }   // nothing changed
        let ol = PartialStaging.lines(ot), nl = PartialStaging.lines(nt)
        if ol.count > Self.maxLines || nl.count > Self.maxLines {
            show("This file is too large to compare here.")
            return
        }
        let hunks = await Task.detached(priority: .userInitiated) { PartialStaging.hunks(old: ot, new: nt) }.value
        guard !Task.isCancelled else { return }
        oldText = ot
        newText = nt
        oldExists = o != nil
        oldLines = ol
        newLines = nl
        oldLineStarts = Self.starts(ol)
        newLineStarts = Self.starts(nl)
        let grammar = LanguageRegistry.detect(path: spec.repoRoot.appendingPathComponent(spec.path).path,
                                              head: String(nt.prefix(8192)),
                                              associations: controller?.workspace.settings.fileAssociations.patterns ?? [:]).grammar
        oldHighlighter = grammar.flatMap { SyntaxHighlighter(grammarName: $0, buffer: TextBuffer(ot)) }
        newHighlighter = grammar.flatMap { SyntaxHighlighter(grammarName: $0, buffer: TextBuffer(nt)) }
        self.hunks = hunks
        selection = LineSelection()
        textRevision += 1
        if hunks.isEmpty {
            message = o == nil && n == nil ? "The file isn’t here any more." : "No changes"
        } else {
            message = nil
        }
        rebuildRows()
    }

    private static func starts(_ lines: [Substring]) -> [Int] {
        var out: [Int] = []
        out.reserveCapacity(lines.count)
        var off = 0
        for l in lines { out.append(off); off += l.utf8.count }
        return out
    }

    private func rebuildRows() {
        rows = layout == .unified
            ? DiffLayout.unifiedRows(oldCount: oldLines.count, newCount: newLines.count, hunks: hunks, expanded: expanded)
            : DiffLayout.rows(oldCount: oldLines.count, newCount: newLines.count, hunks: hunks, expanded: expanded)
        revision += 1
    }

    /// Switches between side-by-side and unified rows (the selection's line numbers stay valid).
    func setLayout(_ l: DiffLayoutMode) {
        guard l != layout else { return }
        layout = l
        if !rows.isEmpty { rebuildRows() }
    }

    func expandFold(at oldStart: Int) {
        expanded.insert(oldStart)
        rebuildRows()
    }

    /// The selected lines inside hunk `i`, or the whole hunk when none are selected there.
    func selection(forHunk i: Int) -> LineSelection {
        let h = hunks[i]
        let part = LineSelection(old: selection.old.intersection(h.old), new: selection.new.intersection(h.new))
        return part.isEmpty ? .hunk(h) : part
    }

    func hasSelection(inHunk i: Int) -> Bool {
        guard i < hunks.count else { return false }
        let h = hunks[i]
        return selection.old.contains { h.old.contains($0) } || selection.new.contains { h.new.contains($0) }
    }

    /// What can be done to this diff's changes.
    var actions: [HunkAction] {
        switch spec.mode {
        case .unstaged: [.revert, .stage]
        case .staged: [.unstage]
        case .commit: []
        }
    }

    /// Stages, unstages or reverts hunk `hunk` (or its selected lines), or the whole selection.
    func perform(_ action: HunkAction, hunk: Int?) {
        let sel = hunk.map { selection(forHunk: $0) } ?? selection
        guard !sel.isEmpty, let c = controller, let shownOld = oldText, let shownNew = newText else { return }
        if action == .revert {
            let n = sel.old.count + sel.new.count
            let a = NSAlert()
            a.messageText = "Revert \(n == 1 ? "this changed line" : "these \(n) changed lines")?"
            a.informativeText = c.workspace.document(for: spec.fileURL) != nil
                ? "They go back to their staged version. The open file reloads, and Undo there brings them back."
                : "They go back to their staged version. This can’t be undone."
            a.alertStyle = .warning
            a.addButton(withTitle: "Revert").hasDestructiveAction = true
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        let path = spec.path
        // The texts the selection's line numbers refer to: git refuses if the file moved on.
        let sides = DiffSides(old: shownOld, new: shownNew)
        let op: @Sendable (GitRepository) async throws -> Void = { repo in
            switch action {
            case .stage: try await repo.stage(sel, in: path, expecting: sides)
            case .unstage: try await repo.unstage(sel, in: path, expecting: sides)
            case .revert: _ = try await repo.revert(sel, in: path, expecting: sides)
            }
        }
        let n = sel.old.count + sel.new.count
        let lines = "\(n) \(n == 1 ? "line" : "lines")"
        let done = switch action { case .stage: "Staged \(lines)"; case .unstage: "Unstaged \(lines)"; case .revert: "Reverted \(lines)" }
        Task {
            if let git {
                if await git.perform(nil, op) { c.announce(done) } else if let e = git.lastError { c.app.alert("Can’t change \(spec.fileName)", e) }
            } else if let repo = await repository() {
                do { try await op(repo); c.announce(done) } catch { c.app.alert("Can’t change \(spec.fileName)", WorkspaceWindowController.reason(error)) }
            }
            selection = LineSelection()
            reload()
        }
    }

    /// The file line to open for a row (its new side when it has one).
    func fileLine(for row: DiffRow) -> Int? {
        if let n = row.new { return n }
        guard let o = row.old else { return nil }
        // Map an old-only line to the new side through the hunks before it.
        var delta = 0
        for h in hunks where h.old.upperBound <= o { delta += h.new.count - h.old.count }
        return max(0, o + delta)
    }
}

// MARK: Page

/// A diff tab: a bar with the comparison and file actions, and the rows (side by side or unified).
struct DiffPage: View {
    let controller: WorkspaceWindowController
    let doc: Document
    let model: DiffModel
    let colors: ThemeColors

    var body: some View {
        let spec = model.spec
        let rev = model.git?.statusRevision ?? 0
        let layout = controller.app.settings.settings.diffLayout
        let _ = model.revision
        VStack(spacing: 0) {
            bar(spec)
            Divider()
            if model.rows.isEmpty {
                VStack(spacing: 8) {
                    if let m = model.message {
                        Image(systemName: m.hasPrefix("No changes") ? "checkmark.circle" : "doc.questionmark")
                            .font(.system(size: 26, weight: .light))
                        Text(m)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .foregroundStyle(colors.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                columnHeaders(spec)
                DiffHost(model: model, controller: controller, theme: controller.app.theme,
                         style: controller.workspace.editorStyle(for: doc), revision: model.revision)
            }
        }
        .background(colors.background)
        .onAppear { model.setLayout(layout); model.update(spec: doc.diff ?? spec); model.reload() }
        .onChange(of: layout) { _, l in model.setLayout(l) }
        .onChange(of: doc.diff) { _, s in if let s { model.update(spec: s) } }
        .onChange(of: rev) { _, _ in model.reload() }
    }

    private func bar(_ spec: DiffSpec) -> some View {
        let dirty = spec.mode == .unstaged && (controller.workspace.document(for: spec.fileURL)?.isDirty ?? false)
        let hasSelection = !model.selection.isEmpty
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(spec.path).font(.ui(12, weight: .medium)).lineLimit(1).truncationMode(.head)
                Text(description(spec)).font(.ui(11)).foregroundStyle(colors.secondary).lineLimit(1)
                Spacer(minLength: 8)
                if !spec.isCommit {
                    Picker("Compare", selection: Binding(get: { spec.mode == .staged }, set: { staged in
                        controller.workspace.openDiffTab(DiffSpec(repoRoot: spec.repoRoot, path: spec.path, mode: staged ? .staged : .unstaged))
                    })) {
                        Text("Working tree").tag(false)
                        Text("Staged").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                }
                switch spec.mode {
                case .unstaged:
                    if hasSelection {
                        Button("Revert lines") { model.perform(.revert, hunk: nil) }.controlSize(.small)
                        Button("Stage lines") { model.perform(.stage, hunk: nil) }.controlSize(.small).buttonStyle(.borderedProminent)
                    } else {
                        Button("Revert file…") { revertFile(spec) }.controlSize(.small).disabled(model.hunks.isEmpty)
                        Button("Stage file") { stageFile(spec) }.controlSize(.small).disabled(model.hunks.isEmpty)
                    }
                case .staged:
                    if hasSelection {
                        Button("Unstage lines") { model.perform(.unstage, hunk: nil) }.controlSize(.small).buttonStyle(.borderedProminent)
                    } else {
                        Button("Unstage file") { unstageFile(spec) }.controlSize(.small).disabled(model.hunks.isEmpty)
                    }
                case .commit:
                    EmptyView()
                }
                layoutPicker
                iconButton("clock.arrow.circlepath", "File history") { controller.showFileHistory(spec.fileURL) }
                iconButton("doc.text", "Open file") { _ = controller.openFile(spec.fileURL) }
                    .disabled(!FileManager.default.fileExists(atPath: spec.fileURL.path))
            }
            if dirty {
                Label("Unsaved edits in the editor aren’t included. Save the file to stage them.", systemImage: "exclamationmark.circle")
                    .font(.ui(11)).foregroundStyle(.orange)
            }
        }
        .foregroundStyle(colors.foreground)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    /// Side by side / unified, written to the `diff_layout` setting (so every diff tab follows).
    private var layoutPicker: some View {
        let settings = controller.app.settings
        return Picker("Layout", selection: Binding(get: { settings.settings.diffLayout },
                                                   set: { settings.update(\.diffLayout, $0) })) {
            Image(systemName: "rectangle.split.2x1").help("Side by side").accessibilityLabel("Side by side")
                .tag(DiffLayoutMode.sideBySide)
            Image(systemName: "rectangle.split.1x2").help("Unified").accessibilityLabel("Unified")
                .tag(DiffLayoutMode.unified)
        }
        .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
        .help("Show the diff side by side or unified")
    }

    @ViewBuilder
    private func columnHeaders(_ spec: DiffSpec) -> some View {
        if model.layout == .unified {
            let (l, r) = sideNames(spec)
            HStack(spacing: 0) {
                Text("\(l)  →  \(r)").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10)
            }
            .font(.ui(10, weight: .semibold))
            .foregroundStyle(colors.secondary)
            .frame(height: 20)
            .background(colors.foreground.opacity(0.03))
        } else {
            sideBySideHeaders(spec)
        }
    }

    private func sideNames(_ spec: DiffSpec) -> (String, String) {
        switch spec.mode {
        case .unstaged: ("Staged", "Working tree")
        case .staged: ("HEAD", "Staged")
        case .commit(_, let short, _, let prev): (prev.map { "\(short)^ · \($0)" } ?? "\(short)^", short)
        }
    }

    private func sideBySideHeaders(_ spec: DiffSpec) -> some View {
        let (l, r) = sideNames(spec)
        return HStack(spacing: 0) {
            Text(l).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10)
            Rectangle().fill(colors.border).frame(width: 1)
            Text(r).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10)
        }
        .font(.ui(10, weight: .semibold))
        .foregroundStyle(colors.secondary)
        .frame(height: 20)
        .background(colors.foreground.opacity(0.03))
    }

    private func description(_ spec: DiffSpec) -> String {
        let n = model.hunks.count
        let count = n == 0 ? "" : " · \(n) \(n == 1 ? "hunk" : "hunks")"
        switch spec.mode {
        case .unstaged: return "Unstaged" + count
        case .staged: return "Staged" + count
        case .commit(_, let short, let subject, _): return "\(short) \(subject)"
        }
    }

    private func change(_ spec: DiffSpec, area: GitChange.Area) -> GitChange {
        GitChange(path: spec.path, area: area, code: "M")
    }

    private func stageFile(_ spec: DiffSpec) {
        guard let git = model.git else { return }
        controller.stage([change(spec, area: .unstaged)], in: git)
    }

    private func unstageFile(_ spec: DiffSpec) {
        guard let git = model.git else { return }
        controller.unstage([change(spec, area: .staged)], in: git)
    }

    private func revertFile(_ spec: DiffSpec) {
        guard let git = model.git else { return }
        // A file with nothing in the index is untracked: reverting deletes it.
        controller.confirmDiscard([change(spec, area: model.oldExists ? .unstaged : .untracked)], in: git)
    }
}

// MARK: AppKit view

/// Hosts the scrolling diff view.
struct DiffHost: NSViewRepresentable {
    let model: DiffModel
    let controller: WorkspaceWindowController
    let theme: Theme
    let style: EditorStyle
    let revision: Int

    func makeNSView(context: Context) -> DiffScrollView {
        let v = DiffScrollView()
        v.diff.model = model
        v.diff.controller = controller
        return v
    }

    func updateNSView(_ v: DiffScrollView, context: Context) {
        v.diff.model = model
        v.diff.controller = controller
        v.diff.configure(theme: theme, style: style)
        v.diff.modelChanged()
        v.needsLayout = true
    }
}

final class DiffScrollView: NSScrollView {
    let diff = DiffTextView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
        documentView = diff
    }

    required init?(coder: NSCoder) { fatalError() }

    override func tile() {
        super.tile()
        diff.fitWidth(contentSize.width)
    }
}

final class DiffTextView: NSView {
    weak var model: DiffModel?
    weak var controller: WorkspaceWindowController?
    private var theme: Theme?
    private var style: EditorStyle?
    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var smallFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
    private var lineHeight: CGFloat = 18
    private var textHeight: CGFloat = 15
    private var charWidth: CGFloat = 7
    private var cache: [Int: NSAttributedString] = [:]
    private var cachedTextRevision = -1
    private var drawnRevision = -1
    /// The rows last laid out, to keep the place when the layout switches.
    private var laidOutRows: [DiffRow] = []
    private var laidOutLayout: DiffLayoutMode?
    /// Drag selection: the row it started on, the side clicked, and the selection before it.
    private var anchor: (row: Int, side: Side?, base: LineSelection)?

    enum Side { case old, new }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func configure(theme t: Theme, style s: EditorStyle) {
        if theme?.name != t.name || theme?.isDark != t.isDark { theme = t; cache = [:]; needsDisplay = true }
        guard style != s else { return }
        style = s
        let size = s.fontSize
        font = s.fontFamily.isEmpty ? .monospacedSystemFont(ofSize: size, weight: .regular)
            : (NSFont(name: s.fontFamily, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular))
        smallFont = NSFont.monospacedDigitSystemFont(ofSize: max(9, size - 2), weight: .regular)
        let natural = font.ascender - font.descender + max(0, font.leading)
        textHeight = ceil(natural)
        lineHeight = ceil(natural * s.lineHeightMultiple)
        charWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        cache = [:]
        needsDisplay = true
    }

    func modelChanged() {
        guard let m = model else { return }
        if m.textRevision != cachedTextRevision { cache = [:]; cachedTextRevision = m.textRevision }
        if m.revision != drawnRevision { drawnRevision = m.revision; needsDisplay = true }
        // Keep the line at the top in view when switching layouts.
        let anchor: (row: DiffRow, offset: CGFloat)? =
            laidOutLayout != nil && laidOutLayout != m.layout ? topAnchor(in: laidOutRows) : nil
        fitWidth(enclosingScrollView?.contentSize.width ?? bounds.width)
        if let anchor { scroll(to: anchor) }
        else if laidOutLayout == nil, !m.rows.isEmpty, let saved = m.scrollAnchor { scroll(to: saved) }
        if !m.rows.isEmpty { laidOutLayout = m.layout; laidOutRows = m.rows }
    }

    /// The row at the top of the visible area, and how far into it the view is scrolled.
    private func topAnchor(in rows: [DiffRow]) -> (row: DiffRow, offset: CGFloat)? {
        guard !rows.isEmpty else { return nil }
        let y = max(0, visibleRect.minY)
        let i = min(rows.count - 1, Int(y / lineHeight))
        return (rows[i], y - CGFloat(i) * lineHeight)
    }

    private func scroll(to anchor: (row: DiffRow, offset: CGFloat)) {
        guard let m = model, let i = DiffLayout.matchingRow(for: anchor.row, in: m.rows),
              let clip = enclosingScrollView?.contentView else { return }
        let maxY = max(0, bounds.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(maxY, CGFloat(i) * lineHeight + min(anchor.offset, lineHeight))))
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        // Leaving the screen (tab switched away): remember the place for when the tab comes back.
        if newWindow == nil, let m = model, let a = topAnchor(in: m.rows) { m.scrollAnchor = a }
        super.viewWillMove(toWindow: newWindow)
    }

    func fitWidth(_ width: CGFloat) {
        let h = max(CGFloat(model?.rows.count ?? 0) * lineHeight + 8, enclosingScrollView?.contentSize.height ?? 0)
        let size = NSSize(width: width, height: h)
        if frame.size != size { setFrameSize(size); needsDisplay = true }
    }

    // MARK: Geometry

    private var mid: CGFloat { floor(bounds.width / 2) }

    private var gutterWidth: CGFloat {
        let m = model
        let digits = max(3, String(max(m?.oldLines.count ?? 0, m?.newLines.count ?? 0)).count)
        return CGFloat(digits) * charWidth * 0.85 + 14
    }

    private func row(at p: NSPoint) -> Int? {
        guard let m = model, p.y >= 0 else { return nil }
        let i = Int(p.y / lineHeight)
        return i < m.rows.count ? i : nil
    }

    private struct HeaderButton { let title: String; let action: HunkAction; let rect: NSRect }

    private func headerButtons(row i: Int, hunk h: Int) -> [HeaderButton] {
        guard let m = model else { return [] }
        let partial = m.hasSelection(inHunk: h)
        var x = bounds.width - 8
        var out: [HeaderButton] = []
        for action in m.actions.reversed() {
            let title = switch action {
            case .stage: partial ? "Stage lines" : "Stage hunk"
            case .unstage: partial ? "Unstage lines" : "Unstage hunk"
            case .revert: partial ? "Revert lines" : "Revert hunk"
            }
            let w = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11)]).width + 16
            x -= w
            out.append(HeaderButton(title: title, action: action,
                                    rect: NSRect(x: x, y: CGFloat(i) * lineHeight + 2, width: w, height: lineHeight - 4)))
            x -= 6
        }
        return out
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let m = model, let theme else { return }
        theme.background.nsColor.setFill()
        dirtyRect.fill()
        let rows = m.rows
        guard !rows.isEmpty else { return }
        let first = max(0, Int(dirtyRect.minY / lineHeight))
        let last = min(rows.count, Int(ceil(dirtyRect.maxY / lineHeight)) + 1)
        guard first < last else { return }
        let fg = theme.foreground
        let secondary = fg.withAlpha(0.5).nsColor
        let w = bounds.width, mid = self.mid
        let unified = m.layout == .unified
        for i in first..<last {
            let row = rows[i]
            let y = CGFloat(i) * lineHeight
            switch row.kind {
            case .hunkHeader(let h):
                fg.withAlpha(0.05).nsColor.setFill()
                NSRect(x: 0, y: y, width: w, height: lineHeight).fill()
                if h < m.hunks.count {
                    let hk = m.hunks[h]
                    let label = "@@ -\(hk.old.lowerBound + 1),\(hk.old.count) +\(hk.new.lowerBound + 1),\(hk.new.count) @@"
                    drawText(label, at: NSPoint(x: 10, y: y), font: smallFont, color: secondary)
                }
                for b in headerButtons(row: i, hunk: h) {
                    let path = NSBezierPath(roundedRect: b.rect, xRadius: 4, yRadius: 4)
                    (b.action == .revert ? fg.withAlpha(0.08) : theme.accent.withAlpha(0.22)).nsColor.setFill()
                    path.fill()
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: fg.nsColor]
                    let size = (b.title as NSString).size(withAttributes: attrs)
                    (b.title as NSString).draw(at: NSPoint(x: b.rect.midX - size.width / 2, y: b.rect.midY - size.height / 2), withAttributes: attrs)
                }
            case .fold(let count):
                fg.withAlpha(0.03).nsColor.setFill()
                NSRect(x: 0, y: y, width: w, height: lineHeight).fill()
                drawText("⋯  \(count) unchanged lines", at: NSPoint(x: 10, y: y), font: NSFont.systemFont(ofSize: 11), color: secondary)
            case .context where unified, .change where unified:
                drawUnified(row, y: y, width: w)
            case .context:
                drawSide(.old, row.old, x: 0, width: mid, y: y, change: false)
                drawSide(.new, row.new, x: mid + 1, width: w - mid - 1, y: y, change: false)
            case .change:
                drawSide(.old, row.old, x: 0, width: mid, y: y, change: true)
                drawSide(.new, row.new, x: mid + 1, width: w - mid - 1, y: y, change: true)
            }
        }
        guard !unified else { return }
        fg.withAlpha(0.12).nsColor.setFill()
        NSRect(x: mid, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
    }

    /// Width of one line-number column in the unified layout (old and new each get one).
    private var unifiedNumberWidth: CGFloat {
        let m = model
        let digits = max(3, String(max(m?.oldLines.count ?? 0, m?.newLines.count ?? 0)).count)
        return CGFloat(digits) * charWidth * 0.85 + 10
    }

    /// One unified row: old and new line numbers, a −/+ sign, and the line (syntax colored from
    /// the side it comes from; a context line from the new side).
    private func drawUnified(_ row: DiffRow, y: CGFloat, width w: CGFloat) {
        guard let m = model, let theme else { return }
        let isChange: Bool = if case .change = row.kind { true } else { false }
        // A unified change row has one side: a removed old line or an added new line.
        let removed = isChange && row.new == nil
        let side: Side = removed || row.new == nil ? .old : .new
        guard let line = side == .old ? row.old : row.new else { return }
        if isChange {
            let selected = removed ? m.selection.old.contains(line) : m.selection.new.contains(line)
            (removed ? theme.gitDeleted : theme.gitAdded).withAlpha(selected ? 0.36 : 0.14).nsColor.setFill()
            NSRect(x: 0, y: y, width: w, height: lineHeight).fill()
            if selected {
                theme.accent.nsColor.setFill()
                NSRect(x: 0, y: y, width: 3, height: lineHeight).fill()
            }
        }
        let numW = unifiedNumberWidth
        let numAttrs: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: theme.gutterForeground.nsColor]
        let numH = ("0" as NSString).size(withAttributes: numAttrs).height
        for (n, right) in [(row.old, numW - 4), (row.new, 2 * numW - 4)] {
            guard let n else { continue }
            let s = "\(n + 1)" as NSString
            s.draw(at: NSPoint(x: right - s.size(withAttributes: numAttrs).width, y: y + (lineHeight - numH) / 2), withAttributes: numAttrs)
        }
        if isChange {
            let sign = (removed ? "−" : "+") as NSString
            sign.draw(at: NSPoint(x: 2 * numW + 2, y: y + (lineHeight - numH) / 2),
                      withAttributes: [.font: smallFont, .foregroundColor: (removed ? theme.gitDeleted : theme.gitAdded).nsColor])
        }
        let textX = 2 * numW + 14
        guard textX < w else { return }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: textX, y: y, width: w - textX - 2, height: lineHeight).clip()
        attributed(side, line, change: isChange).draw(
            with: NSRect(x: textX, y: y + (lineHeight - textHeight) / 2, width: 100_000, height: textHeight),
            options: [.usesLineFragmentOrigin])
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawText(_ s: String, at p: NSPoint, font f: NSFont, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
        let h = (s as NSString).size(withAttributes: attrs).height
        (s as NSString).draw(at: NSPoint(x: p.x, y: p.y + (lineHeight - h) / 2), withAttributes: attrs)
    }

    private func drawSide(_ side: Side, _ line: Int?, x: CGFloat, width: CGFloat, y: CGFloat, change: Bool) {
        guard let m = model, let theme else { return }
        let rect = NSRect(x: x, y: y, width: width, height: lineHeight)
        guard let line else {
            // Nothing on this side of a changed row.
            theme.foreground.withAlpha(0.025).nsColor.setFill()
            rect.fill()
            return
        }
        let selected = change && (side == .old ? m.selection.old.contains(line) : m.selection.new.contains(line))
        if change {
            let base = side == .old ? theme.gitDeleted : theme.gitAdded
            base.withAlpha(selected ? 0.36 : 0.14).nsColor.setFill()
            rect.fill()
            if selected {
                theme.accent.nsColor.setFill()
                NSRect(x: x, y: y, width: 3, height: lineHeight).fill()
            }
        }
        let gutter = gutterWidth
        let number = "\(line + 1)" as NSString
        let numAttrs: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: theme.gutterForeground.nsColor]
        let ns = number.size(withAttributes: numAttrs)
        number.draw(at: NSPoint(x: x + gutter - 8 - ns.width, y: y + (lineHeight - ns.height) / 2), withAttributes: numAttrs)
        if change {
            let sign = (side == .old ? "−" : "+") as NSString
            sign.draw(at: NSPoint(x: x + gutter - 2, y: y + (lineHeight - ns.height) / 2),
                      withAttributes: [.font: smallFont, .foregroundColor: (side == .old ? theme.gitDeleted : theme.gitAdded).nsColor])
        }
        let textX = x + gutter + 10
        guard textX < x + width else { return }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: textX, y: y, width: x + width - textX - 2, height: lineHeight).clip()
        attributed(side, line, change: change).draw(
            with: NSRect(x: textX, y: y + (lineHeight - textHeight) / 2, width: 100_000, height: textHeight),
            options: [.usesLineFragmentOrigin])
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A line with syntax colors (cached until the texts or theme change).
    private func attributed(_ side: Side, _ line: Int, change: Bool) -> NSAttributedString {
        let key = (side == .old ? 0 : 1) + line * 2
        if let a = cache[key] { return a }
        guard let m = model, let theme else { return NSAttributedString() }
        let lines = side == .old ? m.oldLines : m.newLines
        guard line < lines.count else { return NSAttributedString() }
        let full = lines[line]
        let hasNewline = full.hasSuffix("\n")
        var raw = full
        while let last = raw.last, last == "\n" || last == "\r" { raw = raw.dropLast() }
        let a = NSMutableAttributedString(string: String(raw), attributes: [.font: font, .foregroundColor: theme.foreground.nsColor])
        let starts = side == .old ? m.oldLineStarts : m.newLineStarts
        if let h = side == .old ? m.oldHighlighter : m.newHighlighter, line < starts.count {
            let start = starts[line]
            let bytes = Array(raw.utf8)
            let fm = NSFontManager.shared
            for span in h.highlights(in: start..<(start + bytes.count)) {
                let lo = max(0, span.range.lowerBound - start), hi = min(bytes.count, span.range.upperBound - start)
                guard lo < hi, let st = theme.style(forCapture: span.capture, languageID: h.grammar.name) else { continue }
                let u0 = String(decoding: bytes[0..<lo], as: UTF8.self).utf16.count
                let u1 = String(decoding: bytes[0..<hi], as: UTF8.self).utf16.count
                guard u1 > u0, u1 <= a.length else { continue }
                let r = NSRange(location: u0, length: u1 - u0)
                if let c = st.foreground { a.addAttribute(.foregroundColor, value: c.nsColor, range: r) }
                if st.bold || st.italic {
                    var f = font
                    if st.bold { f = fm.convert(f, toHaveTrait: .boldFontMask) }
                    if st.italic { f = fm.convert(f, toHaveTrait: .italicFontMask) }
                    a.addAttribute(.font, value: f, range: r)
                }
            }
        }
        a.mutableString.replaceOccurrences(of: "\t", with: "    ", options: [], range: NSRange(location: 0, length: a.length))
        if change && !hasNewline {
            a.append(NSAttributedString(string: "  ⏎ no newline at end of file",
                                        attributes: [.font: smallFont, .foregroundColor: theme.foreground.withAlpha(0.4).nsColor]))
        }
        cache[key] = a
        return a
    }

    // MARK: Mouse

    /// The changed lines a row contributes to a selection (one side only when `side` is given).
    private func lines(of row: DiffRow, side: Side?) -> LineSelection {
        DiffLayout.selection(of: row, old: side != .new, new: side != .old)
    }

    private func union(_ a: LineSelection, _ b: LineSelection) -> LineSelection {
        LineSelection(old: a.old.union(b.old), new: a.new.union(b.new))
    }

    private func rangeSelection(from a: Int, to b: Int, side: Side?) -> LineSelection {
        guard let m = model else { return LineSelection() }
        return DiffLayout.selection(in: m.rows, from: a, to: b, old: side != .new, new: side != .old)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        guard let m = model, let i = row(at: p) else { model?.selection = LineSelection(); return }
        let row = m.rows[i]
        switch row.kind {
        case .hunkHeader(let h):
            if let b = headerButtons(row: i, hunk: h).first(where: { $0.rect.contains(p) }) {
                m.perform(b.action, hunk: h)
            }
        case .fold:
            if let o = row.old { m.expandFold(at: o) }
        case .context:
            if e.clickCount >= 2 { openFile(at: row) } else { m.selection = LineSelection() }
        case .change:
            if e.clickCount >= 2 { openFile(at: row); return }
            // ⌥ picks one side of the row only (just the deletion, or just the addition). Unified
            // rows already have one side each.
            let side: Side? = e.modifierFlags.contains(.option) && m.layout == .sideBySide ? (p.x < mid ? .old : .new) : nil
            let mine = lines(of: row, side: side)
            if e.modifierFlags.contains(.shift), let a = anchor {
                m.selection = union(a.base, rangeSelection(from: a.row, to: i, side: a.side))
                return
            }
            if e.modifierFlags.contains(.command) {
                let isOn = mine.old.isSubset(of: m.selection.old) && mine.new.isSubset(of: m.selection.new)
                m.selection = isOn
                    ? LineSelection(old: m.selection.old.subtracting(mine.old), new: m.selection.new.subtracting(mine.new))
                    : union(m.selection, mine)
                anchor = (i, side, m.selection)
                return
            }
            anchor = (i, side, LineSelection())
            m.selection = mine
        }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let m = model, let a = anchor else { return }
        autoscroll(with: e)
        let p = convert(e.locationInWindow, from: nil)
        let i = row(at: p) ?? (p.y < 0 ? 0 : m.rows.count - 1)
        m.selection = union(a.base, rangeSelection(from: a.row, to: i, side: a.side))
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53 { model?.selection = LineSelection() } else { super.keyDown(with: e) }
    }

    private func openFile(at row: DiffRow) {
        guard let m = model, let c = controller, let line = m.fileLine(for: row) else { return }
        _ = c.openFile(m.spec.fileURL, line: line + 1)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let m = model else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        if let i = row(at: p), case .change = m.rows[i].kind, m.selection.isEmpty {
            m.selection = lines(of: m.rows[i], side: nil)
        }
        let has = !m.selection.isEmpty
        for action in m.actions {
            let title = switch action {
            case .stage: "Stage selected lines"
            case .unstage: "Unstage selected lines"
            case .revert: "Revert selected lines…"
            }
            let item = ClosureMenuItem(title: title) { [weak m] in m?.perform(action, hunk: nil) }
            item.isEnabled = has
            menu.addItem(item)
        }
        if !m.actions.isEmpty { menu.addItem(.separator()) }
        if let i = row(at: p) {
            let r = m.rows[i]
            menu.addItem(ClosureMenuItem(title: "Open file at this line") { [weak self] in self?.openFile(at: r) })
        }
        menu.addItem(ClosureMenuItem(title: "Copy selected lines") { [weak self] in self?.copySelection() })
        return menu
    }

    @objc func copy(_ sender: Any?) { copySelection() }

    private func copySelection() {
        guard let m = model else { return }
        var out: [String] = []
        for o in m.selection.old.sorted() where o < m.oldLines.count { out.append("-" + m.oldLines[o]) }
        for n in m.selection.new.sorted() where n < m.newLines.count { out.append("+" + m.newLines[n]) }
        guard !out.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(out.joined(), forType: .string)
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { handler() }
}
