import AppKit
import FienBuffer
import FienEditor
import FienEditorView
import FienLSP

/// The completion list popup. A borderless, non-activating child panel of the editor's window: the
/// EditorView stays first responder and the app forwards key events to `handleKey(_:)`.
@MainActor
public final class CompletionController: NSObject {
    public private(set) var isVisible: Bool = false
    /// Optional lazy resolve (documentation/additionalTextEdits) for the selected item.
    public var resolve: ((CompletionItem) async -> CompletionItem)?
    /// Called after an item was committed (e.g. to run item.command or retrigger signature help).
    public var onCommitted: ((CompletionItem) -> Void)?
    /// Use the `replace` range of InsertReplaceEdits (overwrite the rest of the word) instead of `insert`.
    public var preferReplace = false
    /// Maximum number of visible rows.
    public var visibleRows = 10

    private weak var editorView: EditorView?
    private var model = CompletionModel(items: [])
    private var anchor = 0
    private var anchorLine = 0
    private var encoding: PositionEncoding = .utf16
    private var selectedRow = 0
    private var resolved: Set<Int> = []
    private var resolveTask: Task<Void, Never>?
    private var itemsGeneration = 0
    private var isCommitting = false
    private var placedAbove: Bool?
    private var selectionObserver: UUID?
    private var resignObserver: (any NSObjectProtocol)?
    private var style: PopupStyle?
    /// Query of the last filter pass for the current item set (nil = must filter). All refilter triggers
    /// (selection observer, app-side textTyped/selectionChanged) funnel through `update()`, which skips the
    /// pass when the query is unchanged, so each edit filters exactly once.
    private var lastFilteredQuery: String?
    /// Measured row widths by item index (cleared when items or fonts change).
    private var rowWidthCache: [Int: CGFloat] = [:]
    private var cachedListWidth: CGFloat?
    /// Diagnostics for tests: filter passes run / rows measured since creation.
    private(set) var filterPassCount = 0
    private(set) var measuredRowCount = 0

    // Views
    private let panel = PopupPanel()
    private let container = PopupContainerView(frame: .zero)
    private let listScroll = NSScrollView(frame: .zero)
    private let table = CompletionTableView(frame: .zero)
    private let doc = PopupTextView()
    private let divider = NSBox(frame: .zero)
    private var docVisible = false

    private static let labelX: CGFloat = 30
    private static let docWidth: CGFloat = 340

    public init(editorView: EditorView) {
        self.editorView = editorView
        super.init()
        setUpViews()
    }

    private func setUpViews() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = false
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(tableClicked(_:))
        table.doubleAction = #selector(tableDoubleClicked(_:))

        listScroll.documentView = table
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.scrollerStyle = .overlay
        listScroll.borderType = .noBorder
        listScroll.verticalScrollElasticity = .none
        listScroll.contentView.drawsBackground = false

        divider.boxType = .custom
        divider.borderWidth = 0
        divider.isTransparent = false

        container.addSubview(listScroll)
        container.addSubview(divider)
        container.addSubview(doc.scrollView)
        panel.contentView = container
    }

    // MARK: Public API

    /// Shows items. `anchor` = byte offset where the word being completed starts (the filter text is buffer[anchor..<caret]).
    public func show(items: [CompletionItem], anchor: Int, encoding: PositionEncoding) {
        guard let view = editorView, !items.isEmpty else { hide(); return }
        let wasVisible = isVisible
        let sameAnchor = wasVisible && anchor == self.anchor
        model = CompletionModel(items: items)
        self.anchor = anchor
        self.encoding = encoding
        anchorLine = view.editor.buffer.line(at: anchor)
        resolved = []
        resolveTask?.cancel()
        itemsGeneration += 1
        if !sameAnchor { placedAbove = nil }
        style = PopupStyle(view: view)
        lastFilteredQuery = nil
        rowWidthCache.removeAll(keepingCapacity: true)
        cachedListWidth = nil
        isVisible = true
        installObservers()
        update()
    }

    /// Re-filter after the user typed/deleted; hides if the caret moved before the anchor or off the line, or no matches.
    public func refilter() {
        guard isVisible else { return }
        update()
    }

    /// Up/Down/PageUp/PageDown/Enter/Tab/Escape handling while visible. Returns true if consumed.
    public func handleKey(_ event: NSEvent) -> Bool {
        guard isVisible, event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        let n = model.filtered.count
        guard n > 0 else { return false }
        switch event.keyCode {
        case 125: // Down
            guard mods.isEmpty else { return false }
            select((selectedRow + 1) % n)
        case 126: // Up
            guard mods.isEmpty else { return false }
            select((selectedRow - 1 + n) % n)
        case 121: // Page Down
            select(min(n - 1, selectedRow + visibleRows - 1))
        case 116: // Page Up
            select(max(0, selectedRow - (visibleRows - 1)))
        case 36, 76: // Return, keypad Enter
            guard mods.isEmpty else { return false }
            commit(row: selectedRow)
        case 48: // Tab
            guard mods.isEmpty, !event.modifierFlags.contains(.shift) else { return false }
            commit(row: selectedRow)
        case 53: // Escape
            hide()
        default:
            return false
        }
        return true
    }

    public func hide() {
        resolveTask?.cancel()
        resolveTask = nil
        if isVisible { panel.dismiss() }
        isVisible = false
        placedAbove = nil
        removeObservers()
    }

    /// The currently selected item (resolved, if resolution finished).
    public var selectedItem: CompletionItem? {
        guard isVisible, model.filtered.indices.contains(selectedRow) else { return nil }
        return model.items[model.filtered[selectedRow].index]
    }

    // MARK: Filtering

    private func currentQuery() -> String? {
        guard let view = editorView else { return nil }
        let editor = view.editor
        let sel = editor.selections.primary
        guard sel.isEmpty else { return nil }
        let caret = sel.head
        let buffer = editor.buffer
        guard caret >= anchor, anchor <= buffer.length, buffer.line(at: caret) == anchorLine, caret - anchor < 512 else { return nil }
        let q = buffer.string(in: anchor..<caret)
        if q.contains(where: { $0.isWhitespace }) { return nil }
        return q
    }

    private func update() {
        guard let query = currentQuery() else { hide(); return }
        if query == lastFilteredQuery { return }
        filterPassCount += 1
        let change = model.filter(query)
        lastFilteredQuery = query
        guard !model.filtered.isEmpty else { hide(); return }
        // After each keystroke the best match is selected (like Sublime / VS Code).
        let initial = model.initialSelection
        switch change {
        case .changed:
            selectedRow = initial
            cachedListWidth = nil
            table.reloadData()
            layoutAndPresent()
            select(selectedRow, force: true)
        case .highlightsOnly:
            let visible = table.rows(in: table.visibleRect)
            if visible.length > 0 {
                table.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)), columnIndexes: IndexSet(integer: 0))
            }
            select(initial)
        case .unchanged:
            select(initial)
        }
    }

    private var selectedItemIndex: Int? {
        model.filtered.indices.contains(selectedRow) ? model.filtered[selectedRow].index : nil
    }

    // MARK: Selection / resolve

    private func select(_ row: Int, force: Bool = false) {
        guard model.filtered.indices.contains(row) else { return }
        let changed = row != selectedRow || force
        selectedRow = row
        if table.selectedRow != row {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        table.scrollRowToVisible(row)
        if changed {
            updateDocPane()
            scheduleResolve()
        }
    }

    private func scheduleResolve() {
        resolveTask?.cancel()
        guard let resolve, let idx = selectedItemIndex, !resolved.contains(idx) else { return }
        let item = model.items[idx]
        let generation = itemsGeneration
        resolveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { return }
            let r = await resolve(item)
            guard let self, !Task.isCancelled, self.itemsGeneration == generation, self.isVisible else { return }
            self.model.replaceItem(at: idx, with: Self.merge(original: item, resolved: r))
            self.rowWidthCache[idx] = nil
            self.cachedListWidth = nil
            self.lastFilteredQuery = nil
            self.resolved.insert(idx)
            if self.selectedItemIndex == idx { self.updateDocPane() }
        }
    }

    /// Keeps the fields used for filtering/insertion from the original if the resolved item omits them.
    static func merge(original: CompletionItem, resolved: CompletionItem) -> CompletionItem {
        var r = resolved
        r.label = original.label
        if r.textEdit == nil { r.textEdit = original.textEdit }
        if r.insertText == nil { r.insertText = original.insertText }
        if r.insertTextFormat == nil { r.insertTextFormat = original.insertTextFormat }
        if r.filterText == nil { r.filterText = original.filterText }
        if r.sortText == nil { r.sortText = original.sortText }
        if r.kind == nil { r.kind = original.kind }
        if r.detail == nil { r.detail = original.detail }
        if r.documentation == nil { r.documentation = original.documentation }
        if r.additionalTextEdits == nil { r.additionalTextEdits = original.additionalTextEdits }
        if r.command == nil { r.command = original.command }
        if r.insertTextMode == nil { r.insertTextMode = original.insertTextMode }
        return r
    }

    // MARK: Commit

    private func commit(row: Int) {
        guard let view = editorView, model.filtered.indices.contains(row) else { hide(); return }
        let idx = model.filtered[row].index
        let item = model.items[idx]
        let wasResolved = resolved.contains(idx)
        let anchor = self.anchor
        let encoding = self.encoding
        hide()

        let editor = view.editor
        // Earliest offset the commit may touch; late additional edits must end before it.
        let prefixLen = max(0, editor.selections.primary.upper - anchor)
        var earliest = editor.selections.all.map { $0.lower - prefixLen }.min() ?? anchor
        earliest = min(earliest, anchor)
        if let te = item.textEdit {
            earliest = min(earliest, CompletionApplier.byteRange(te.range(preferReplace: preferReplace), in: editor.buffer, encoding: encoding).lowerBound)
        }

        isCommitting = true
        CompletionApplier.apply(item, to: editor, anchor: anchor, encoding: encoding, preferReplace: preferReplace)
        isCommitting = false
        onCommitted?(item)

        // Servers often provide auto-import edits only on resolve: apply them afterwards if they arrive quickly
        // and the document hasn't changed in between.
        if !wasResolved, let resolve, (item.additionalTextEdits ?? []).isEmpty {
            let version = editor.version
            Task { @MainActor [weak editor] in
                let r = await resolve(item)
                guard let editor, editor.version == version, let extra = r.additionalTextEdits, !extra.isEmpty else { return }
                let buffer = editor.buffer
                let edits = extra.map { e in
                    FienEditor.TextEdit(range: CompletionApplier.byteRange(e.range, in: buffer, encoding: encoding), string: e.newText)
                }
                guard edits.allSatisfy({ $0.range.upperBound <= earliest }) else { return }
                editor.transact(edits, selections: nil, kind: .other)
            }
        }
    }

    // MARK: Observers

    private func installObservers() {
        guard let view = editorView else { return }
        if selectionObserver == nil {
            selectionObserver = view.editor.observeSelection { [weak self] in
                guard let self, !self.isCommitting, self.isVisible else { return }
                self.refilter()
            }
        }
        if resignObserver == nil, let window = view.window {
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hide() }
            }
        }
    }

    private func removeObservers() {
        if let id = selectionObserver { editorView?.editor.removeObserver(id) }
        selectionObserver = nil
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
    }

    // MARK: Layout

    private var rowHeight: CGFloat {
        let f = style?.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        return ceil(f.ascender - f.descender + f.leading) + 7
    }

    private func listWidth() -> CGFloat {
        guard let style else { return 300 }
        if let cachedListWidth { return cachedListWidth }
        var w: CGFloat = 0
        for e in model.filtered.prefix(200) {
            w = max(w, rowWidth(e.index, style: style))
        }
        let result = min(620, max(240, ceil(w) + Self.labelX + 16))
        cachedListWidth = result
        return result
    }

    private func rowWidth(_ index: Int, style: PopupStyle) -> CGFloat {
        if let w = rowWidthCache[index] { return w }
        measuredRowCount += 1
        let item = model.items[index]
        var lw = (item.label as NSString).size(withAttributes: [.font: style.boldFont]).width
        if let d = item.labelDetails?.detail { lw += (d as NSString).size(withAttributes: [.font: style.font]).width }
        var dw: CGFloat = 0
        if let d = CompletionCellView.detailText(for: item) {
            dw = min(220, (d as NSString).size(withAttributes: [.font: style.font]).width) + 16
        }
        rowWidthCache[index] = lw + dw
        return lw + dw
    }

    private func layoutAndPresent() {
        guard let view = editorView, let window = view.window, let style else { hide(); return }
        panel.appearance = style.appearance
        container.fillColor = style.background
        container.strokeColor = style.border
        divider.fillColor = style.border
        table.rowHeight = rowHeight

        let rows = min(visibleRows, model.filtered.count)
        let listHeight = CGFloat(rows) * rowHeight + 8
        let lw = listWidth()
        let caret = view.caretRect(for: anchor)
        guard let anchorRect = PopupGeometry.screenRect(caret, in: view) else { hide(); return }

        let docW: CGFloat = docVisible ? Self.docWidth : 0
        let docHeight = docVisible ? max(listHeight, min(320, doc.fittingSize(maxSize: NSSize(width: docW, height: 320)).height)) : 0
        let height = max(listHeight, docHeight)
        let size = NSSize(width: lw + docW, height: height)
        let preferAbove = placedAbove ?? false
        var placed = PopupGeometry.place(size: size, anchor: anchorRect, xOffset: -Self.labelX - 1, preferAbove: preferAbove, gap: 2, window: window)
        if placedAbove == nil { placedAbove = placed.above }

        // Doc pane goes to the right of the list, or to the left when the list would be pushed off-screen.
        let vf = PopupGeometry.visibleFrame(for: anchorRect, window: window)
        let desiredListX = anchorRect.minX - Self.labelX - 1
        var docOnLeft = false
        if docVisible, desiredListX + lw + docW > vf.maxX - 4, desiredListX - docW >= vf.minX + 4 {
            docOnLeft = true
            placed.frame.origin.x = desiredListX - docW
        }
        let bounds = NSRect(origin: .zero, size: placed.frame.size)
        container.frame = bounds
        let listX: CGFloat = docOnLeft ? docW : 0
        listScroll.frame = NSRect(x: listX, y: 0, width: lw, height: bounds.height).insetBy(dx: 0, dy: 4)
        table.tableColumns.first?.width = lw
        if docVisible {
            let docX: CGFloat = docOnLeft ? 0 : lw
            divider.isHidden = false
            divider.frame = NSRect(x: docOnLeft ? docW : lw, y: 6, width: 1, height: bounds.height - 12)
            doc.scrollView.isHidden = false
            doc.layout(in: NSRect(x: docX + (docOnLeft ? 0 : 1), y: 1, width: docW - 1, height: bounds.height - 2))
        } else {
            divider.isHidden = true
            doc.scrollView.isHidden = true
        }
        panel.present(in: window, frame: placed.frame)
    }

    private func updateDocPane() {
        guard let style, let item = selectedItem else { return }
        let out = NSMutableAttributedString()
        if let detail = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            out.append(NSAttributedString(string: detail, attributes: [.font: style.font, .foregroundColor: style.dimmed]))
        }
        if let md = item.documentationMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines), !md.isEmpty {
            if out.length > 0 { out.append(NSAttributedString(string: "\n\n", attributes: [.font: style.proseFont])) }
            out.append(MarkdownRenderer(style: style).render(md))
        }
        let wantDoc = out.length > 0
        doc.setText(out)
        if wantDoc != docVisible || wantDoc {
            docVisible = wantDoc
            layoutAndPresent()
            if table.selectedRow != selectedRow { table.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false) }
            table.scrollRowToVisible(selectedRow)
        }
    }

    // MARK: Mouse

    @objc private func tableClicked(_ sender: Any?) {
        let row = table.clickedRow
        guard row >= 0 else { return }
        select(row)
    }

    @objc private func tableDoubleClicked(_ sender: Any?) {
        let row = table.clickedRow
        guard row >= 0 else { return }
        commit(row: row)
    }
}

// MARK: - Table data source / delegate

extension CompletionController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int { isVisible ? model.filtered.count : 0 }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let style, model.filtered.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("CompletionCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? CompletionCellView) ?? {
            let c = CompletionCellView(frame: .zero)
            c.identifier = id
            return c
        }()
        let entry = model.filtered[row]
        cell.configure(item: model.items[entry.index], positions: entry.labelPositions, style: style, labelX: Self.labelX)
        return cell
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("CompletionRow")
        let rv = (tableView.makeView(withIdentifier: id, owner: nil) as? CompletionRowView) ?? {
            let r = CompletionRowView(frame: .zero)
            r.identifier = id
            return r
        }()
        rv.selectionColor = style?.selection ?? .selectedContentBackgroundColor
        return rv
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        if row >= 0, row != selectedRow { select(row) }
    }
}

// MARK: - Views

final class CompletionTableView: NSTableView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }
}

final class CompletionRowView: NSTableRowView {
    var selectionColor: NSColor = .selectedContentBackgroundColor

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        selectionColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 0), xRadius: 4, yRadius: 4).fill()
    }
    override var isEmphasized: Bool { get { true } set {} }
    override func drawBackground(in dirtyRect: NSRect) {}
}

final class CompletionCellView: NSView {
    private var item: CompletionItem?
    private var positions: [Int] = []
    private var labelX: CGFloat = 30
    private var badgeLetter = ""
    private var badgeColor: NSColor = .gray
    private var font: NSFont = .systemFont(ofSize: 12)
    private var boldFont: NSFont = .boldSystemFont(ofSize: 12)
    private var foreground: NSColor = .labelColor
    private var dimmed: NSColor = .secondaryLabelColor
    private var accent: NSColor = .controlAccentColor

    override var isFlipped: Bool { true }

    @MainActor
    func configure(item: CompletionItem, positions: [Int], style: PopupStyle, labelX: CGFloat) {
        self.item = item
        self.positions = positions
        self.labelX = labelX
        (badgeLetter, badgeColor) = style.badge(for: item.kind)
        font = style.font
        boldFont = style.boldFont
        foreground = style.foreground
        dimmed = style.dimmed
        accent = style.accent
        needsDisplay = true
    }

    static func detailText(for item: CompletionItem) -> String? {
        let d = item.labelDetails?.description ?? item.detail
        guard let d else { return nil }
        let line = d.split(whereSeparator: \.isNewline).first.map(String.init) ?? d
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let h = bounds.height
        // Badge
        let bs = min(h - 6, 18)
        let badgeRect = NSRect(x: 10, y: (h - bs) / 2, width: bs, height: bs)
        badgeColor.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 4, yRadius: 4).fill()
        let badgeFont = NSFont.monospacedSystemFont(ofSize: max(8, bs * 0.62), weight: .bold)
        let letter = NSAttributedString(string: badgeLetter, attributes: [.font: badgeFont, .foregroundColor: badgeColor])
        let ls = letter.size()
        letter.draw(at: NSPoint(x: badgeRect.midX - ls.width / 2, y: badgeRect.midY - ls.height / 2))

        // Label with matched characters emphasized.
        let deprecated = item.deprecated == true || (item.tags ?? []).contains(1)
        var base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: foreground]
        if deprecated {
            base[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            base[.foregroundColor] = dimmed
        }
        let label = NSMutableAttributedString(string: item.label, attributes: base)
        let len = (item.label as NSString).length
        for p in positions where p < len {
            label.addAttributes([.font: boldFont, .foregroundColor: deprecated ? dimmed : accent], range: NSRange(location: p, length: 1))
        }
        if let ld = item.labelDetails?.detail, !ld.isEmpty {
            label.append(NSAttributedString(string: ld, attributes: [.font: font, .foregroundColor: dimmed]))
        }
        let labelSize = label.size()
        let textY = (h - labelSize.height) / 2
        let rightPad: CGFloat = 12
        let available = bounds.width - labelX - rightPad

        var detailWidth: CGFloat = 0
        if let detail = Self.detailText(for: item) {
            let room = available - labelSize.width - 16
            if room > 40 {
                let ps = NSMutableParagraphStyle()
                ps.lineBreakMode = .byTruncatingTail
                ps.alignment = .right
                let d = NSAttributedString(string: detail, attributes: [.font: font, .foregroundColor: dimmed, .paragraphStyle: ps])
                detailWidth = min(room, d.size().width)
                let r = NSRect(x: bounds.width - rightPad - detailWidth, y: textY, width: detailWidth, height: labelSize.height)
                d.draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail
        label.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: label.length))
        let labelRect = NSRect(x: labelX, y: textY, width: max(0, available - (detailWidth > 0 ? detailWidth + 16 : 0)), height: labelSize.height)
        label.draw(with: labelRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}
