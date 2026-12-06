import AppKit
import Testing
import FienBuffer
import FienEditor
import FienTheme
@testable import FienEditorView

// MARK: Helpers

private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

private func classes(_ text: String) -> [MDLineClass] {
    MarkdownBlockMap(buffer: TextBuffer(text), version: 0).classes
}

private func deco(_ line: String, kind: MDBlockKind = .text, level: UInt8 = 0, raw: Bool = false) -> MDLineDeco {
    var c = MDLineClass()
    c.kind = kind
    c.level = level
    return MDInline.decorate(bytes(line), cls: c, raw: raw)
}

/// Deco for a line classified in the context of a whole document.
private func deco(in text: String, line: Int, raw: Bool = false) -> MDLineDeco {
    let buf = TextBuffer(text)
    let map = MarkdownBlockMap(buffer: buf, version: 0)
    let cls = map.classes[line]
    let layout = cls.isTable && !raw ? EditorView.tableLayout(lines: map.table(containing: line)!, buffer: buf, classes: map.classes) : nil
    return MDInline.decorate(buf.lineBytes(line), cls: cls, raw: raw, table: layout)
}

private func rendered(_ line: String, kind: MDBlockKind = .text, level: UInt8 = 0) -> String {
    deco(line, kind: kind, level: level).displayString(bytes(line))
}

@MainActor
private func makeView(_ text: String, language: Language? = LanguageRegistry.language(id: "markdown"), live: Bool = true,
                      wrap: Bool = false, size: NSSize = NSSize(width: 800, height: 600), dir: URL? = nil) -> (EditorView, NSWindow) {
    let editor = Editor(buffer: TextBuffer(text), language: language ?? .plainText)
    let theme = Theme(name: "Test", isDark: true, colors: [.background: ThemeColor(hex: "#101010"), .foreground: ThemeColor(hex: "#e0e0e0")], rules: [])
    var style = EditorStyle()
    style.cursorBlink = false
    style.markdownLivePreview = live
    style.wordWrap = wrap
    style.documentDirectory = dir
    let v = EditorView(editor: editor, theme: theme, style: style)
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
    v.frame = NSRect(origin: .zero, size: size)
    w.contentView = v
    return (v, w)
}

// MARK: Block structure

@Suite struct MarkdownBlockTests {
    @Test func classifiesBlocks() {
        let c = classes("# Title\ntext\n```swift\nlet x = 1\n# not a heading\n```\n---\n- item\n> quote\n")
        #expect(c[0].kind == .heading && c[0].level == 1)
        #expect(c[1].kind == .text)
        #expect(c[2].kind == .fenceOpen)
        #expect(c[3].kind == .code)
        #expect(c[4].kind == .code)          // inside the fence
        #expect(c[5].kind == .fenceClose)
        #expect(c[6].kind == .hr)            // after a fence, not a setext underline
        #expect(c[7].kind == .listItem)
        #expect(c[8].kind == .quote)
    }

    @Test func setextHeadingsAndTables() {
        let c = classes("Title\n=====\n\n| a | b |\n|---|:-:|\n| 1 | 2 |\nafter\n")
        #expect(c[0].kind == .heading && c[0].level == 1)
        #expect(c[1].kind == .setextUnderline)
        #expect(c[3].kind == .tableHeader && c[3].cells == 2)
        #expect(c[4].kind == .tableDelimiter)
        #expect(c[5].kind == .tableRow)
        #expect(c[6].kind == .text)
        let map = MarkdownBlockMap(buffer: TextBuffer("x\n\n| a | b |\n|---|---|\n| 1 | 2 |\n"), version: 0)
        #expect(map.table(containing: 4) == 2...4)
        #expect(map.table(containing: 0) == nil)
    }

    @Test func frontMatterNeedsAClosingLine() {
        let fm = classes("---\ntitle: x\n---\n# H\n")
        #expect(fm[0].kind == .fenceOpen && fm[1].kind == .code && fm[2].kind == .fenceClose && fm[3].kind == .heading)
        let hr = classes("---\ntext\n")
        #expect(hr[0].kind == .hr)
    }

    @Test func codeBlockRange() {
        let map = MarkdownBlockMap(buffer: TextBuffer("a\n```\nx\ny\n```\nb\n```\nunclosed\n"), version: 0)
        #expect(map.codeBlock(containing: 2) == 1...4)
        #expect(map.codeBlock(containing: 1) == 1...4)
        #expect(map.codeBlock(containing: 4) == 1...4)
        #expect(map.codeBlock(containing: 7) == 6...8)   // runs to the end
        #expect(map.codeBlock(containing: 0) == nil)
    }

    @MainActor @Test func incrementalUpdatesMatchAFullRescan() {
        let text = (0..<60).map { i in
            switch i % 12 {
            case 0: "# Heading \(i)"
            case 3: "```"
            case 5: "```"
            case 7: "| a | b |"
            case 8: "|---|---|"
            case 9: "| 1 | 2 |"
            case 10: "Para"
            case 11: "---"
            default: "line \(i) with **bold**"
            }
        }.joined(separator: "\n")
        let editor = Editor(buffer: TextBuffer(text))
        let map = MarkdownBlockMap(buffer: editor.buffer, version: editor.version)
        let id = editor.observeChanges { change in map.apply(change) }
        defer { editor.removeObserver(id) }
        let edits: [(Int, String)] = [(0, "```\n"), (30, "x"), (5, "\n\n"), (0, "---\nk: v\n---\n"), (100, "| q |\n|--|\n"), (2, "#")]
        for (off, s) in edits {
            let o = min(off, editor.buffer.length)
            editor.transact([TextEdit(range: o..<o, string: s)])
            #expect(map.classes == MarkdownBlockMap(buffer: editor.buffer, version: 0).classes)
        }
        // Deleting a fence opener: everything below changes back.
        let r = editor.buffer.lineRange(0)
        editor.transact([TextEdit(range: r.lowerBound..<(r.upperBound + 1), string: "")])
        #expect(map.classes == MarkdownBlockMap(buffer: editor.buffer, version: 0).classes)
        // Typing inside a paragraph rescans only a couple of lines.
        let p = editor.buffer.lineStart(20) + 2
        editor.transact([TextEdit(range: p..<p, string: "z")])
        #expect(map.lastScanCount <= 4)
        #expect(map.classes == MarkdownBlockMap(buffer: editor.buffer, version: 0).classes)
    }
}

// MARK: Inline decorations

@Suite struct MarkdownDecorationTests {
    @Test func headingHidesHashesAndClosingSequence() {
        let d = deco("## Title ##", kind: .heading, level: 2)
        #expect(d.headingLevel == 2)
        #expect(d.hidden == [0..<3, 8..<11])
        #expect(d.displayString(bytes("## Title ##")) == "Title")
    }

    @Test func emphasisCodeAndStrike() {
        #expect(rendered("a **bold** b") == "a bold b")
        #expect(rendered("an *it* and _it2_") == "an it and it2")
        #expect(rendered("~~gone~~ `co*de*`") == "gone co*de*")
        #expect(rendered("***both***") == "both")
        #expect(rendered("snake_case_word stays") == "snake_case_word stays")
        #expect(rendered("2 * 3 * 4") == "2 * 3 * 4")
        #expect(rendered(#"\*not em\*"#) == "*not em*")
        let d = deco("x **b** `c`")
        #expect(d.runs.contains(MDRun(range: 4..<5, style: .bold)))
        #expect(d.runs.contains(MDRun(range: 9..<10, style: .code)))
    }

    @Test func linksHideTheirURL() {
        let line = "see [the docs](https://example.com/a_b \"Title\") now"
        let d = deco(line)
        #expect(d.displayString(bytes(line)) == "see the docs now")
        #expect(d.links.count == 1)
        #expect(d.links[0].url == "https://example.com/a_b")
        #expect(d.links[0].textRange == 5..<13)
        #expect(rendered("<https://x.org>") == "https://x.org")
        let bare = deco("go to https://example.com/x.")
        #expect(bare.links.first?.url == "https://example.com/x")
        #expect(bare.hidden.isEmpty)
    }

    @Test func imagesAreCollectedAndHidden() {
        let line = "![a cat](img/cat.png)"
        let d = deco(line)
        #expect(d.images == [MDImageRef(range: 0..<21, alt: "a cat", src: "img/cat.png")])
        #expect(d.isVisuallyEmpty(lineLength: line.utf8.count))
        #expect(d.links.isEmpty)
    }

    @Test func quotesListsAndTasks() {
        let q = deco("> quoted *x*", kind: .quote)
        #expect(q.quoteDepth == 1)
        #expect(q.displayString(bytes("> quoted *x*")) == "   quoted x")
        #expect(rendered("- item", kind: .listItem) == "• item")
        #expect(rendered("3. third", kind: .listItem) == "3. third")
        let t = deco("- [x] done", kind: .listItem)
        #expect(t.checkbox == 2..<5)
        #expect(t.checked)
        #expect(t.displayString(bytes("- [x] done")) == "    done")
        #expect(t.runs.contains { $0.style.contains(.strike) })
        let open = deco("  * [ ] todo", kind: .listItem)
        #expect(open.checkbox == 4..<7)
        #expect(!open.checked)
    }

    @Test func rawLinesShowEverythingAndDimMarkers() {
        let line = "# **Hi** [l](u)"
        let d = deco(line, kind: .heading, level: 1, raw: true)
        #expect(d.raw)
        #expect(d.hidden.isEmpty && d.replacements.isEmpty)
        #expect(d.displayString(bytes(line)) == line)
        #expect(d.runs.contains(MDRun(range: 0..<2, style: .marker)))
        #expect(d.runs.contains(MDRun(range: 4..<6, style: .bold)))   // styling stays
        #expect(d.headingLevel == 1)
    }

    @Test func fencesRulesAndCode() {
        var c = MDLineClass(); c.kind = .fenceOpen
        #expect(MDInline.decorate(bytes("```swift"), cls: c, raw: false).hidden == [0..<8])
        #expect(MDInline.decorate(bytes("```swift"), cls: c, raw: true).hidden.isEmpty)
        c.kind = .code
        let code = MDInline.decorate(bytes("let **x** = 1"), cls: c, raw: false)
        #expect(code.hidden.isEmpty && code.block == .code(fence: false))
        c.kind = .hr
        #expect(MDInline.decorate(bytes("***"), cls: c, raw: false).block == .hr)
    }
}

// MARK: Tables

@Suite struct MarkdownTableTests {
    @Test func splitsCells() {
        let r = MDTable.split(bytes("| a | bb |"))
        #expect(r.cells == [2..<3, 6..<8])
        #expect(r.gaps == [0..<2, 3..<6, 8..<10])
        let bare = MDTable.split(bytes("a | b"))
        #expect(bare.cells == [0..<1, 4..<5])
        #expect(MDTable.split(bytes(#"| a \| b | c |"#)).cells.count == 2)
        #expect(MDTable.isDelimiterRow(bytes("|:--|--:|:-:|")))
        #expect(!MDTable.isDelimiterRow(bytes("| a | b |")))
        #expect(MDTable.alignments(bytes("|:--|--:|:-:|---|")) == [.left, .right, .center, .none])
    }

    @Test func columnLayoutAlignsRenderedRows() {
        let text = "| Name | Qty |\n|:-----|----:|\n| **apple** | 3 |\n| fig | 120 |\n"
        let buf = TextBuffer(text)
        let map = MarkdownBlockMap(buffer: buf, version: 0)
        let layout = EditorView.tableLayout(lines: map.table(containing: 0)!, buffer: buf, classes: map.classes)
        #expect(layout.widths == [5, 3])                   // "apple" without its markers
        #expect(layout.alignments == [.left, .right])
        let rows = [0, 2, 3].map { deco(in: text, line: $0).displayString(buf.lineBytes($0)) }
        // Every rendered row has the same width, and the right-aligned column lines up.
        #expect(Set(rows.map { $0.count }).count == 1)
        #expect(rows[2].hasSuffix("120  "))
        #expect(rows[1].contains("apple"))
        #expect(!rows[1].contains("*"))
        #expect(!rows.joined().contains("|"))
        // The delimiter row is hidden; raw rows keep their pipes.
        #expect(deco(in: text, line: 1).displayString(buf.lineBytes(1)).isEmpty)
        #expect(deco(in: text, line: 2, raw: true).displayString(buf.lineBytes(2)) == "| **apple** | 3 |")
    }

    @Test func shortRowsGetPaddedCells() {
        let text = "| a | b | c |\n|---|---|---|\n| 1 |\n"
        let buf = TextBuffer(text)
        let rows = [0, 2].map { deco(in: text, line: $0).displayString(buf.lineBytes($0)) }
        #expect(rows[0].count == rows[1].count)
    }
}

// MARK: Links and images

@Suite struct MarkdownTargetTests {
    @Test func linkTargets() {
        let dir = URL(fileURLWithPath: "/tmp/docs")
        #expect(EditorView.markdownLinkTarget("https://a.org/x", documentDirectory: dir) == .open(URL(string: "https://a.org/x")!))
        #expect(EditorView.markdownLinkTarget("mailto:me@x.org", documentDirectory: dir) == .open(URL(string: "mailto:me@x.org")!))
        #expect(EditorView.markdownLinkTarget("other.md#sec", documentDirectory: dir) == .reveal(URL(fileURLWithPath: "/tmp/docs/other.md")))
        #expect(EditorView.markdownLinkTarget("#anchor", documentDirectory: dir) == .none)
        #expect(EditorView.markdownLinkTarget("javascript:alert(1)", documentDirectory: dir) == .none)
    }

    @Test func imageSources() {
        let dir = URL(fileURLWithPath: "/tmp/docs")
        #expect(MDImageSource.resolve("img/a%20b.png", documentDirectory: dir) == .file(URL(fileURLWithPath: "/tmp/docs/img/a b.png")))
        #expect(MDImageSource.resolve("../x.png", documentDirectory: dir) == .file(URL(fileURLWithPath: "/tmp/x.png")))
        #expect(MDImageSource.resolve("/abs/y.png", documentDirectory: dir) == .file(URL(fileURLWithPath: "/abs/y.png")))
        #expect(MDImageSource.resolve("https://e.com/t.png", documentDirectory: dir) == .remote("https://e.com/t.png"))
        #expect(MDImageSource.resolve("data:image/png;base64,AAA", documentDirectory: dir) == .remote("data:image/png;base64,AAA"))
        #expect(MDImageSource.resolve("rel.png", documentDirectory: nil) == .unresolved("rel.png"))
        #expect(mdFitImageSize(CGSize(width: 1000, height: 500), maxWidth: 400, maxHeight: 480) == CGSize(width: 400, height: 200))
        #expect(mdFitImageSize(CGSize(width: 100, height: 50), maxWidth: 400, maxHeight: 480) == CGSize(width: 100, height: 50))
    }
}

// MARK: Editor view integration

@MainActor @Suite struct MarkdownLiveViewTests {
    static let doc = "# Big title\nplain line\n**bold** text\n```swift\nlet x = 1\n```\n- [ ] task one\nlast\n"

    @Test func nonMarkdownDocumentsKeepFixedRows() {
        let (v, _) = makeView(Self.doc, language: .plainText)
        #expect(!v.isMarkdownLive)
        #expect(v.markdownHeights() == nil)
        for row in 0..<v.display.rowCount {
            #expect(v.rowY(row) == CGFloat(row) * v.lineHeight)
            #expect(v.row(atContentY: CGFloat(row) * v.lineHeight + 1) == row)
        }
        #expect(v.rowsHeight == CGFloat(v.display.rowCount) * v.lineHeight)
        // The setting off: Markdown shows as source.
        let (off, _) = makeView(Self.doc, live: false)
        #expect(!off.isMarkdownLive)
        #expect(off.markdownDeco(line: 2, bytes: off.editor.buffer.lineBytes(2)) == nil)
    }

    @Test func headingsAndFencesChangeRowHeights() throws {
        let (v, _) = makeView(Self.doc)
        v.editor.setSelections(SelectionSet(caret: v.editor.buffer.length))   // caret on the last line
        let h = try #require(v.markdownHeights())
        let lh = v.lineHeight
        #expect(h.rowH[0] == ceil(lh * MDRender.headingScale(1)))
        #expect(h.rowH[1] == lh)
        #expect(h.rowH[3] == ceil(lh * MDRender.compactFactor))    // hidden fence line
        #expect(v.rowY(1) == h.rowH[0])
        #expect(v.rowY(4) == h.rowH[0] + 2 * lh + h.rowH[3])
        // Caret inside the code block: its fences show raw at full height.
        v.editor.setSelections(SelectionSet(caret: v.editor.buffer.lineStart(4)))
        let h2 = try #require(v.markdownHeights())
        #expect(h2.rowH[3] == lh && h2.rowH[5] == lh)
    }

    @Test func yRowRoundTrip() throws {
        let text = (0..<80).map { i in i % 7 == 0 ? "## Section \(i)" : (i % 11 == 0 ? "```" : "line \(i)") }.joined(separator: "\n")
        for wrap in [false, true] {
            let (v, _) = makeView(text, wrap: wrap, size: NSSize(width: 300, height: 400))
            _ = try #require(v.markdownHeights())
            var lastY: CGFloat = -1
            for row in 0..<v.display.rowCount {
                let g = v.rowGeometry(row)
                #expect(g.y >= lastY)
                lastY = g.y
                guard g.height > 0 else { continue }
                #expect(v.row(atContentY: g.y) == row)
                #expect(v.row(atContentY: g.y + g.height - 0.5) == row)
            }
            #expect(v.row(atContentY: v.rowsHeight + 10) == v.display.rowCount)
            #expect(v.row(atContentY: -5) < 0)
        }
    }

    @Test func caretLineIsRawOthersRendered() throws {
        let (v, _) = makeView(Self.doc)
        v.editor.setSelections(SelectionSet(caret: v.editor.buffer.lineStart(2) + 3))
        let b2 = v.editor.buffer.lineBytes(2), b0 = v.editor.buffer.lineBytes(0)
        let onCaret = try #require(v.markdownDeco(line: 2, bytes: b2))
        #expect(onCaret.raw && onCaret.hidden.isEmpty)
        let other = try #require(v.markdownDeco(line: 0, bytes: b0))
        #expect(!other.raw && other.hidden == [0..<2])
        // Moving the caret away renders line 2.
        v.editor.setSelections(SelectionSet(caret: 0))
        #expect(try #require(v.markdownDeco(line: 2, bytes: b2)).hidden == [0..<2, 6..<8])
    }

    @Test func hitTestingSkipsHiddenMarkers() throws {
        let (v, _) = makeView(Self.doc)
        v.editor.setSelections(SelectionSet(caret: v.editor.buffer.length))
        let start = v.editor.buffer.lineStart(2)    // "**bold** text", rendered as "bold text"
        // Hidden marker bytes collapse to the same x as the first visible character.
        let x0 = v.caretRect(for: start).minX
        #expect(v.caretRect(for: start + 1).minX == x0)
        #expect(v.caretRect(for: start + 2).minX == x0)
        let xB = v.caretRect(for: start + 3).minX
        #expect(xB > x0)
        // Clicking on the "o" of "bold" lands on the raw byte of that "o".
        let y = v.caretRect(for: start).midY
        #expect(v.offset(at: NSPoint(x: (x0 + xB) / 2 + 0.3 * (xB - x0), y: y)) == start + 3)
        // The closing "**" takes no space: " text" follows "bold" directly.
        #expect(v.caretRect(for: start + 6).minX == v.caretRect(for: start + 8).minX)
        // On the caret line everything is visible again.
        v.editor.setSelections(SelectionSet(caret: start))
        #expect(v.caretRect(for: start + 2).minX > v.caretRect(for: start).minX)
    }

    @Test func clickingACheckboxTogglesItUndoably() throws {
        let (v, w) = makeView(Self.doc)
        v.editor.setSelections(SelectionSet(caret: 0))
        let box = try #require(v.cachedVisibleRows().first { $0.line == 6 })
        let mark = try #require(box.layout.marks.first { if case .checkbox = $0.kind { return true }; return false })
        let p = NSPoint(x: v.textOriginX - v.scrollX + (mark.x0 + mark.x1) / 2, y: box.top + box.textHeight / 2)
        let lineStart = v.editor.buffer.lineStart(6)
        #expect(v.markdownCheckbox(at: p) == (lineStart + 2)..<(lineStart + 5))
        let e = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: v.convert(p, to: nil), modifierFlags: [], timestamp: 0,
                                                windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        v.mouseDown(with: e)
        #expect(v.editor.buffer.lineString(6) == "- [x] task one")
        #expect(v.editor.selections.primary == Selection(caret: 0))   // caret didn't move
        v.toggleMarkdownTask((lineStart + 2)..<(lineStart + 5))
        #expect(v.editor.buffer.lineString(6) == "- [ ] task one")
        v.editor.undo()
        #expect(v.editor.buffer.lineString(6) == "- [x] task one")
        v.editor.undo()
        #expect(v.editor.buffer.lineString(6) == "- [ ] task one")
    }

    @Test func linksUnderThePointer() throws {
        let (v, _) = makeView("intro\nsee [docs](https://example.com) ok\n")
        v.editor.setSelections(SelectionSet(caret: 0))
        let s = v.editor.buffer.lineStart(1)
        let r = v.caretRect(for: s + 6)    // inside "docs"
        let link = try #require(v.markdownLink(at: NSPoint(x: r.minX + 2, y: r.midY)))
        #expect(link.url == "https://example.com")
        #expect(link.range == (s + 5)..<(s + 9))
        #expect(v.markdownLink(at: NSPoint(x: v.caretRect(for: s + 1).minX, y: r.midY)) == nil)
    }

    @Test func imagesAddHeightBelowTheirLine() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-md-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try #require(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("pic.png"))
        let (v, _) = makeView("top\n![pic](pic.png)\n![remote](https://e.com/x.png)\nend\n", dir: dir)
        v.editor.setSelections(SelectionSet(caret: 0))
        let h = try #require(v.markdownHeights())
        #expect(h.rowH[1] == 0)    // image-only line: no text row when rendered
        #expect(h.tail[1] == 100 + 2 * MDRender.imageSpacing)
        #expect(h.tail[2] == ceil(v.lineHeight * 1.6) + 2 * MDRender.imageSpacing)   // placeholder, never fetched
        #expect(v.rowGeometry(1).height == h.tail[1])
        // With the caret on the image line its text row comes back.
        v.editor.setSelections(SelectionSet(caret: v.editor.buffer.lineStart(1)))
        #expect(try #require(v.markdownHeights()).rowH[1] == v.lineHeight)
    }

    @Test func longHeadingsShrinkToFitWrappedRows() throws {
        let long = "# " + String(repeating: "word ", count: 30)
        let (v, _) = makeView("x\n" + long + "\n# Short\n", wrap: true, size: NSSize(width: 360, height: 400))
        v.editor.setSelections(SelectionSet(caret: 0))
        let wrapped = try #require(v.markdownDeco(line: 1, bytes: v.editor.buffer.lineBytes(1)))
        let short = try #require(v.markdownDeco(line: 2, bytes: v.editor.buffer.lineBytes(2)))
        #expect(wrapped.scale < MDRender.headingScale(1))
        #expect(short.scale == MDRender.headingScale(1))
        let h = try #require(v.markdownHeights())
        #expect(h.rowH[1] == ceil(v.lineHeight * wrapped.scale))
        // Rows of the wrapped heading stay inside the text area.
        for r in v.cachedVisibleRows() where r.line == 1 {
            #expect(r.layout.xOffset + r.layout.width <= v.textAreaWidth + 1)
        }
    }

    @Test func largeDocumentTypingIsIncremental() throws {
        let text = (0..<30_000).map { i in i % 50 == 0 ? "## Section \(i)" : "Line \(i) with *some* `code` and a [link](u)." }.joined(separator: "\n")
        let (v, _) = makeView(text)
        v.setScrollPosition(topLine: 15_000)
        v.editor.setSelections(SelectionSet(caret: v.editor.buffer.lineStart(15_005)))
        _ = v.cachedVisibleRows()
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<20 {
                v.editor.insertText("x")
                _ = v.cachedVisibleRows()
                _ = v.caretRect(for: v.editor.selections.primary.head)
            }
        }
        #expect(try #require(v.markdownState()).blocks.lastScanCount <= 4)
        #expect(v.firstVisibleLine >= 14_990)
        print("30k-line markdown: 20 keystrokes in \(elapsed)")
        #expect(elapsed < .seconds(10))
    }

    @Test func drawingDoesNotCrash() throws {
        let text = "# H1\n## H2\n> quote with **bold**\n- bullet\n- [x] done\n| a | b |\n|---|---|\n| 1 | 2 |\n---\n```js\nlet a = `x`\n```\n![i](missing.png)\n"
        for caretLine in [0, 6, 10] {
            let (v, _) = makeView(text, wrap: caretLine == 6)
            v.editor.setSelections(SelectionSet(caret: v.editor.buffer.lineStart(caretLine)))
            let img = NSImage(size: v.bounds.size, flipped: true) { _ in v.draw(v.bounds); return true }
            #expect(img.tiffRepresentation != nil)
            #expect(!v.cachedVisibleRows().isEmpty)
        }
    }
}
