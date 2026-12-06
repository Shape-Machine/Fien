import AppKit
import SwiftUI
import FienTheme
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
                        Text(k.title).font(.ui(11, weight: k == kind ? .semibold : .regular))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(k == kind ? colors.selection.opacity(0.6) : .clear, in: Capsule())
                    }.buttonStyle(.plain)
                }
                Spacer()
                Button { controller.togglePanel(kind, show: false) } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Close Panel")
            }
            .foregroundStyle(colors.secondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            Group {
                switch kind {
                case .search: ProjectSearchView(model: controller.projectSearch)
                case .problems: ProblemsPanel(controller: controller)
                case .output: OutputPanel(lines: controller.workspace.lsp.logLines)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: controller.ui.panelHeight)
        .background(colors.panel)
    }
}

struct TerminalHost: NSViewRepresentable {
    let session: TerminalSession
    func makeNSView(context: Context) -> TerminalContainer {
        let c = TerminalContainer()
        c.terminal = session.view
        return c
    }
    func updateNSView(_ nsView: TerminalContainer, context: Context) {
        if nsView.terminal !== session.view { nsView.terminal = session.view }
    }
    static func dismantleNSView(_ nsView: TerminalContainer, coordinator: ()) {
        nsView.terminal = nil
    }
}

/// Holds a terminal view and keeps it out from under the transparent title bar, like the editor's text.
final class TerminalContainer: NSView {
    static let gap: CGFloat = 6
    weak var terminal: NSView? {
        didSet {
            if oldValue !== terminal, oldValue?.superview === self { oldValue?.removeFromSuperview() }
            if let t = terminal, t.superview !== self { t.removeFromSuperview(); addSubview(t) }
            needsLayout = true
        }
    }
    override func layout() {
        super.layout()
        var top = Self.gap
        if let w = window {
            let inWindow = convert(bounds, to: nil)
            top += max(0, inWindow.maxY - w.contentLayoutRect.maxY)
        }
        terminal?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - top))
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); needsLayout = true }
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
                            .font(.ui(12))
                            .contentShape(Rectangle())
                            .onTapGesture { controller.navigate(to: Location(uri: DocumentURI.string(from: url), range: d.range)) }
                        }
                    } header: {
                        Text(ws.displayPath(for: url)).font(.ui(11, weight: .semibold))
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
    /// `markdown_preview_remote_images`: lets the page's CSP load http(s) images.
    var allowRemoteImages = false

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded = false
        var pendingBody: String?
        var lastRevision = -1
        var lastDark: Bool?
        var renderTask: Task<Void, Never>?
        /// Builds the full page from the document's current state (for the first load and for
        /// reloading after the web content process dies).
        var makePage: (() -> (html: String, baseURL: URL?))?

        func load(_ webView: WKWebView) {
            guard let page = makePage?() else { return }
            loaded = false
            pendingBody = nil
            renderTask?.cancel()
            renderTask = nil
            webView.loadHTMLString(page.html, baseURL: page.baseURL)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // The page (and its live-update functions) is gone: start over from the current text.
            load(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            if let b = pendingBody { webView.evaluateJavaScript(MarkdownHTMLRenderer.setBodyScript(forBody: b), completionHandler: nil); pendingBody = nil }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            // The page is loaded once (`makeNSView`): until it has finished, its own loading is
            // allowed; after that every navigation goes through the policy.
            let click = action.navigationType == .linkActivated
            let decision = PreviewLinkPolicy.decide(url: action.request.url, pageURL: webView.url,
                                                    isLinkClick: click, isFirstLoad: !loaded && !click)
            switch decision {
            case .allow: decisionHandler(.allow)
            case .cancel: decisionHandler(.cancel)
            case .openExternally:
                if let u = action.request.url { NSWorkspace.shared.open(u) }
                decisionHandler(.cancel)
            case .reveal:
                if let u = action.request.url { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                decisionHandler(.cancel)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.navigationDelegate = context.coordinator
        w.setValue(false, forKey: "drawsBackground")
        configurePageBuilder(context.coordinator)
        context.coordinator.load(w)
        context.coordinator.lastRevision = revision
        context.coordinator.lastDark = isDark
        return w
    }

    /// The coordinator outlives individual `MarkdownPreview` values: refresh what it renders from.
    private func configurePageBuilder(_ c: Coordinator) {
        let doc = doc, isDark = isDark, fontSize = fontSize, remote = allowRemoteImages
        c.makePage = { [weak doc] in
            guard let doc else { return ("", nil) }
            let html = MarkdownHTMLRenderer.renderPage(doc.editor.buffer.string, isDark: isDark,
                                                       baseFontSize: fontSize, allowRemoteImages: remote)
            return (html, doc.url?.deletingLastPathComponent())
        }
    }

    func updateNSView(_ w: WKWebView, context: Context) {
        let c = context.coordinator
        configurePageBuilder(c)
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
