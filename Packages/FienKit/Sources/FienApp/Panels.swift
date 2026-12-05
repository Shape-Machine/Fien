import AppKit
import SwiftUI
import WebKit
import FienEditor
import FienLSP
import FienMarkdown
import FienSearchUI
import FienSyntax
import FienTerminal
import FienWorkspace

// MARK: Bottom panel

struct PanelContainer: View {
    let controller: WorkspaceWindowController
    let kind: PanelKind
    let colors: ThemeColors
    @State private var dragStart: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            // Resize handle
            Rectangle().fill(colors.border).frame(height: 1)
                .overlay(Color.clear.frame(height: 6).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(coordinateSpace: .global).onChanged { g in
                        if dragStart == nil { dragStart = controller.ui.panelHeight }
                        controller.ui.panelHeight = min(900, max(100, (dragStart ?? 260) - g.translation.height))
                    }.onEnded { _ in dragStart = nil }))
            HStack(spacing: 2) {
                ForEach(PanelKind.allCases) { k in
                    Button { controller.togglePanel(k, show: true) } label: {
                        Text(k.title).font(.system(size: 11, weight: k == kind ? .semibold : .regular))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(k == kind ? colors.selection.opacity(0.6) : .clear, in: Capsule())
                    }.buttonStyle(.plain)
                }
                Spacer()
                if kind == .terminal {
                    Button { controller.newTerminal() } label: { Image(systemName: "plus") }.buttonStyle(.plain).help("New Terminal")
                }
                Button { controller.togglePanel(kind, show: false) } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Close Panel")
            }
            .foregroundStyle(colors.secondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            Group {
                switch kind {
                case .terminal: TerminalPanel(controller: controller, colors: colors)
                case .search: ProjectSearchView(model: controller.projectSearch)
                case .problems: ProblemsPanel(controller: controller)
                case .output: OutputPanel(lines: controller.workspace.lsp.logLines)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: controller.ui.panelHeight)
        .background(colors.tabBar)
    }
}

struct TerminalPanel: View {
    let controller: WorkspaceWindowController
    let colors: ThemeColors

    var body: some View {
        let _ = controller.ui.terminalRevision
        HStack(spacing: 0) {
            if controller.activeTerminal < controller.terminals.count {
                TerminalHost(session: controller.terminals[controller.activeTerminal])
                    .id(controller.terminals[controller.activeTerminal].id)
            } else {
                Button("New Terminal") { controller.newTerminal() }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if controller.terminals.count > 1 {
                Divider()
                List(Array(controller.terminals.enumerated()), id: \.element.id) { i, t in
                    HStack {
                        Image(systemName: "terminal")
                        Text(t.title).lineLimit(1)
                        Spacer()
                        Button { controller.closeTerminal(t) } label: { Image(systemName: "trash") }.buttonStyle(.plain)
                    }
                    .font(.system(size: 11))
                    .contentShape(Rectangle())
                    .listRowBackground(i == controller.activeTerminal ? colors.selection.opacity(0.5) : Color.clear)
                    .onTapGesture {
                        controller.activeTerminal = i
                        controller.ui.terminalRevision += 1
                        controller.focusTerminal()
                    }
                }
                .frame(width: 170)
                .listStyle(.plain)
            }
        }
    }
}

struct TerminalHost: NSViewRepresentable {
    let session: TerminalSession
    func makeNSView(context: Context) -> NSView {
        let c = NSView()
        session.view.frame = c.bounds
        session.view.autoresizingMask = [.width, .height]
        c.addSubview(session.view)
        return c
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if session.view.superview !== nsView {
            session.view.removeFromSuperview()
            session.view.frame = nsView.bounds
            nsView.addSubview(session.view)
        }
    }
    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        nsView.subviews.forEach { $0.removeFromSuperview() }
    }
}

struct ProblemsPanel: View {
    let controller: WorkspaceWindowController

    var body: some View {
        let lsp = controller.workspace.lsp
        let ws = controller.workspace
        let files = lsp.allDiagnostics.keys.sorted { $0.path < $1.path }
        if files.isEmpty {
            Text("No problems have been detected.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(files, id: \.self) { url in
                    Section {
                        ForEach(Array((lsp.allDiagnostics[url] ?? []).enumerated()), id: \.offset) { _, d in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: icon(d.severity)).foregroundStyle(color(d.severity))
                                Text(d.message).lineLimit(2)
                                Spacer()
                                if let s = d.source { Text(s).foregroundStyle(.secondary) }
                                Text("[\(d.range.start.line + 1):\(d.range.start.character + 1)]").foregroundStyle(.secondary).monospaced()
                            }
                            .font(.system(size: 12))
                            .contentShape(Rectangle())
                            .onTapGesture { controller.navigate(to: Location(uri: DocumentURI.string(from: url), range: d.range)) }
                        }
                    } header: {
                        Text(ws.displayPath(for: url)).font(.system(size: 11, weight: .semibold))
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private func icon(_ s: FienLSP.DiagnosticSeverity?) -> String {
        switch s {
        case .warning?: "exclamationmark.triangle.fill"
        case .information?, .hint?: "info.circle.fill"
        default: "xmark.circle.fill"
        }
    }

    private func color(_ s: FienLSP.DiagnosticSeverity?) -> Color {
        switch s {
        case .warning?: .yellow
        case .information?, .hint?: .blue
        default: .red
        }
    }
}

struct OutputPanel: View {
    let lines: [String]
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.suffix(1000).enumerated()), id: \.offset) { i, l in
                        Text(l).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).id(i)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: lines.count) { _, _ in proxy.scrollTo(min(999, lines.count - 1)) }
        }
    }
}

// MARK: Markdown preview

struct MarkdownPreview: NSViewRepresentable {
    let doc: Document
    let revision: Int
    let isDark: Bool
    let fontSize: Double
    let topLine: Int

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded = false
        var pendingBody: String?
        var lastRevision = -1
        var lastDark: Bool?
        var renderTask: Task<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            if let b = pendingBody { webView.evaluateJavaScript(MarkdownHTMLRenderer.setBodyScript(forBody: b), completionHandler: nil); pendingBody = nil }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let u = action.request.url, u.scheme != "about" {
                NSWorkspace.shared.open(u)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.navigationDelegate = context.coordinator
        w.setValue(false, forKey: "drawsBackground")
        let html = MarkdownHTMLRenderer.renderPage(doc.editor.buffer.string, isDark: isDark, baseFontSize: fontSize)
        w.loadHTMLString(html, baseURL: doc.url?.deletingLastPathComponent())
        context.coordinator.lastRevision = revision
        context.coordinator.lastDark = isDark
        return w
    }

    func updateNSView(_ w: WKWebView, context: Context) {
        let c = context.coordinator
        if c.lastDark != isDark {
            c.lastDark = isDark
            w.evaluateJavaScript("fienSetDark && fienSetDark(\(isDark))", completionHandler: nil)
        }
        w.evaluateJavaScript("fienSetFontSize && fienSetFontSize(\(fontSize))", completionHandler: nil)
        if c.lastRevision != revision {
            c.lastRevision = revision
            c.renderTask?.cancel()
            let buffer = doc.editor.buffer
            c.renderTask = Task { @MainActor [weak w] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let w else { return }
                let text = buffer.string
                let body: String = await Task.detached { () -> String in MarkdownHTMLRenderer.renderBody(text) }.value
                guard !Task.isCancelled else { return }
                if c.loaded { w.evaluateJavaScript(MarkdownHTMLRenderer.setBodyScript(forBody: body), completionHandler: nil) } else { c.pendingBody = body }
            }
        }
        if c.loaded { w.evaluateJavaScript("fienScrollToLine && fienScrollToLine(\(topLine))", completionHandler: nil) }
    }
}

// MARK: Spell checking

/// Spell checks visible prose (Markdown/plain text) and comments/strings in code.
@MainActor
final class SpellChecker {
    private(set) var errors: [UUID: [Range<Int>]] = [:]
    var onUpdate: ((UUID) -> Void)?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let tag = NSSpellChecker.uniqueSpellDocumentTag()

    func schedule(doc: Document, lines: Range<Int>, enabled: Bool) {
        tasks[doc.id]?.cancel()
        guard enabled else {
            if errors[doc.id] != nil { errors[doc.id] = nil; onUpdate?(doc.id) }
            return
        }
        tasks[doc.id] = Task { [weak self, weak doc] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let doc else { return }
            let found = self.check(doc, lines: lines)
            if self.errors[doc.id] != found {
                self.errors[doc.id] = found
                self.onUpdate?(doc.id)
            }
        }
    }

    func invalidate(_ id: UUID) {
        errors[id] = nil
        onUpdate?(id)
    }

    private func check(_ doc: Document, lines: Range<Int>) -> [Range<Int>] {
        let buf = doc.editor.buffer
        guard buf.lineCount > 0, !lines.isEmpty else { return [] }
        let first = max(0, lines.lowerBound)
        let last = min(buf.lineCount - 1, lines.upperBound)
        guard first <= last else { return [] }
        let lo = buf.lineStart(first)
        let hi = buf.lineEnd(last)
        var regions: [Range<Int>] = []
        if doc.language.isProse || doc.language.id == "plaintext" || doc.language.id == "git-commit" {
            regions = [lo..<hi]
            // Skip fenced/inline code in Markdown.
            if let h = doc.highlighter {
                let code = h.highlights(in: lo..<hi).filter { $0.capture.contains("raw") || $0.capture.contains("code") || $0.capture.contains("link.uri") }.map(\.range)
                regions = subtract(regions, code)
            }
        } else if let h = doc.highlighter {
            regions = h.highlights(in: lo..<hi).filter { $0.capture.hasPrefix("comment") || ($0.capture.hasPrefix("string") && !$0.capture.contains("escape")) }.map(\.range)
        }
        var out: [Range<Int>] = []
        let checker = NSSpellChecker.shared
        for r in regions where !r.isEmpty && r.count < 200_000 {
            let bytes = buf.bytes(in: r)
            let text = String(decoding: bytes, as: UTF8.self)
            let ns = text as NSString
            let results = checker.check(text, range: NSRange(location: 0, length: ns.length),
                                        types: NSTextCheckingResult.CheckingType.spelling.rawValue,
                                        options: nil, inSpellDocumentWithTag: tag, orthography: nil, wordCount: nil)
            for res in results {
                let word = ns.substring(with: res.range)
                if !Self.shouldCheck(word) { continue }
                let pre = ns.substring(to: res.range.location).utf8.count
                let len = word.utf8.count
                out.append((r.lowerBound + pre)..<(r.lowerBound + pre + len))
            }
        }
        return out
    }

    /// Skip identifiers: camelCase, ALLCAPS, words with digits/underscores.
    static func shouldCheck(_ w: String) -> Bool {
        guard w.count > 2 else { return false }
        if w.contains(where: { $0.isNumber || $0 == "_" }) { return false }
        let uppers = w.dropFirst().filter(\.isUppercase).count
        return uppers == 0
    }

    private func subtract(_ a: [Range<Int>], _ b: [Range<Int>]) -> [Range<Int>] {
        var result = a
        for cut in b {
            result = result.flatMap { r -> [Range<Int>] in
                guard r.overlaps(cut) else { return [r] }
                var parts: [Range<Int>] = []
                if r.lowerBound < cut.lowerBound { parts.append(r.lowerBound..<cut.lowerBound) }
                if cut.upperBound < r.upperBound { parts.append(cut.upperBound..<r.upperBound) }
                return parts
            }
        }
        return result
    }

    func guesses(for word: String) -> [String] {
        NSSpellChecker.shared.guesses(forWordRange: NSRange(location: 0, length: (word as NSString).length), in: word,
                                      language: nil, inSpellDocumentWithTag: tag) ?? []
    }

    func learn(_ word: String) { NSSpellChecker.shared.learnWord(word) }
}
