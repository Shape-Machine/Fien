import AppKit
import SwiftUI
import FienEditor
import FienEditorView
import FienSearchUI
import FienTheme
import FienWorkspace

/// SwiftUI colors derived from the editor theme for chrome that sits next to the editor.
struct ThemeColors {
    let background: Color
    let foreground: Color
    let secondary: Color
    let gutter: Color
    let accent: Color
    let selection: Color
    let tabBar: Color
    let activeTab: Color
    let activeTabForeground: Color
    let inactiveTabForeground: Color
    let sidebar: Color
    let sidebarForeground: Color
    let panel: Color
    let border: Color
    let isDark: Bool

    init(_ t: Theme) {
        func c(_ x: ThemeColor) -> Color { Color(cgColor: x.cgColor) }
        let p = InterfacePalette(t)
        background = c(t.background)
        foreground = c(t.foreground)
        secondary = c(p.secondary)
        gutter = c(t.gutterBackground)
        accent = c(t.accent)
        selection = c(p.selection)
        tabBar = c(p.tabBar)
        activeTab = c(p.activeTab)
        activeTabForeground = c(p.activeTabForeground)
        inactiveTabForeground = c(p.inactiveTabForeground)
        sidebar = c(p.sidebar)
        sidebarForeground = c(p.sidebarForeground)
        panel = c(p.panel)
        border = c(p.border)
        isDark = t.isDark
    }
}

struct RootView: View {
    let controller: WorkspaceWindowController
    @AppStorage("FienSidebarWidth") private var sidebarWidth: Double = 250
    @AppStorage(TabColumn.manualWidthKey) private var manualTabColumnWidth: Double = 0

    var body: some View {
        let ui = controller.ui
        let ws = controller.workspace
        let colors = ThemeColors(controller.app.theme)
        // A plain split (not NavigationSplitView) so SwiftUI adds no window toolbar:
        // the tab row can then share the title bar strip with the traffic lights.
        let sidebarOnRight = ws.settings.sidebarPosition == .right
        HStack(spacing: 0) {
            if ui.sidebarVisible && !sidebarOnRight {
                sidebar(colors)
                SidebarDivider(width: $sidebarWidth, colors: colors)
            }
            VStack(spacing: 0) {
                EditorArea(controller: controller, colors: colors)
                    .overlay(alignment: .bottomTrailing) {
                        // Keep clear of bottom or right-hand tab strips.
                        FloatingStatus(controller: controller, colors: colors)
                            .padding(.trailing, 14 + (ws.settings.tabPlacement == .right
                                ? TabColumn.width(for: ws.groups.last?.tabs ?? [], manual: manualTabColumnWidth) + 1 : 0))
                            .padding(.bottom, 10 + (ws.settings.tabPlacement == .bottom ? TabBar.height : 0))
                    }
                if let panel = ui.panel {
                    PanelContainer(controller: controller, kind: panel, colors: colors)
                }
            }
            .background(colors.background)
            .overlay(alignment: .top) {
                if ui.palette != nil {
                    ZStack(alignment: .top) {
                        Color.black.opacity(0.001)
                            .onTapGesture { controller.closePalette(refocus: true) }
                        PaletteView(model: controller.palette, theme: colors) { controller.closePalette(refocus: true) }
                            .padding(.top, 8)
                    }
                }
            }
            if ui.sidebarVisible && sidebarOnRight {
                SidebarDivider(width: $sidebarWidth, colors: colors, sign: -1)
                sidebar(colors)
            }
        }
        // The tab row sits in the title bar strip, beside the traffic lights.
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: ws.activeDocument?.id) { _, _ in controller.updateTitle() }
        // The title shows only the name and dirty state: don't re-evaluate the root on every keystroke (revision).
        .onChange(of: ws.activeDocument?.isDirty) { _, _ in controller.updateTitle() }
        .onChange(of: ws.activeDocument?.displayName) { _, _ in controller.updateTitle() }
        .preferredColorScheme(nil)
    }

    private func sidebar(_ colors: ThemeColors) -> some View {
        VStack(spacing: 0) {
            // Title bar strip above the sidebar: holds the traffic lights when on the left, drags the window.
            Color.clear.frame(height: TabBar.height).contentShape(Rectangle()).windowDraggable()
            SidebarView(controller: controller)
                .foregroundStyle(colors.sidebarForeground)
        }
        .frame(width: sidebarWidth)
        .background(colors.sidebar)
    }
}

/// One-point divider between sidebar and editor; drag to resize the sidebar.
struct SidebarDivider: View {
    @Binding var width: Double
    let colors: ThemeColors
    /// +1 when the resized column is to the divider's left, -1 when it is to the right.
    var sign: Double = 1
    var range: ClosedRange<Double> = 160...520
    /// Double-click action (e.g. back to automatic width).
    var onReset: (() -> Void)? = nil
    @State private var start: Double?

    var body: some View {
        Rectangle().fill(colors.border).frame(width: 1)
            .overlay {
                Color.clear.frame(width: 7).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            let s = start ?? width
                            start = s
                            width = min(max(s + sign * v.translation.width, range.lowerBound), range.upperBound)
                        }
                        .onEnded { _ in start = nil })
                    .onTapGesture(count: 2) { onReset?() }
            }
    }
}

// MARK: Editor area

struct EditorArea: View {
    let controller: WorkspaceWindowController
    let colors: ThemeColors

    var body: some View {
        let ws = controller.workspace
        let groups = ws.groups
        Group {
            if groups.count == 1, let g = groups.first {
                // No split view for one group: AppKit split panes re-apply the title bar inset.
                GroupView(controller: controller, group: g, colors: colors)
            } else {
                EditorSplit(controller: controller, node: ws.layout, colors: colors, touchesTop: true, touchesLeading: true)
            }
        }
    }
}

/// One node of the split tree: a group, or a row/column of nested nodes.
struct EditorSplit: View {
    let controller: WorkspaceWindowController
    let node: SplitNode
    let colors: ThemeColors
    /// This node touches the top of the window.
    let touchesTop: Bool
    /// This node touches the left edge of the editor area.
    let touchesLeading: Bool

    var body: some View {
        switch node {
        case .group(let id):
            if let g = controller.workspace.groups.first(where: { $0.id == id }) {
                GroupView(controller: controller, group: g, colors: colors, isTitleRow: touchesTop, isLeading: touchesLeading)
            }
        case .split(.horizontal, let children):
            HSplitView {
                ForEach(Array(children.enumerated()), id: \.element.id) { i, child in
                    EditorSplit(controller: controller, node: child, colors: colors,
                                touchesTop: touchesTop, touchesLeading: touchesLeading && i == 0)
                        .frame(minWidth: 200)
                }
            }
        case .split(.vertical, let children):
            VSplitView {
                ForEach(Array(children.enumerated()), id: \.element.id) { i, child in
                    EditorSplit(controller: controller, node: child, colors: colors,
                                touchesTop: touchesTop && i == 0, touchesLeading: touchesLeading)
                        .frame(minHeight: 120)
                }
            }
        }
    }
}

struct GroupView: View {
    let controller: WorkspaceWindowController
    let group: EditorGroup
    let colors: ThemeColors
    /// This group touches the top of the window.
    var isTitleRow = true
    /// Leftmost group in the top row.
    var isLeading = true
    @AppStorage(TabColumn.manualWidthKey) private var manualTabColumnWidth: Double = 0

    /// Height of the bare title strip used when no tab row or sidebar covers the window's top-left corner.
    static let titleStripHeight: CGFloat = 28

    var body: some View {
        let ws = controller.workspace
        let isActive = ws.activeGroup.id == group.id
        let placement = ws.settings.tabPlacement
        let leftChrome = controller.ui.sidebarVisible && ws.settings.sidebarPosition == .left
        // This group owns the window's top-left corner (where the traffic lights are).
        let ownsCorner = isTitleRow && isLeading && !leftChrome
        let showToggle = isTitleRow && isLeading
        let showPreview = isActive && ws.activeDocument?.language.id == "markdown"
        // Tabs at the bottom or right leave nothing at the top-left: add a slim strip for the traffic lights.
        let titleStrip = ownsCorner && (placement == .bottom || placement == .right)
        // Only vertical tab strips need the (text-measured) column width.
        let columnWidth: CGFloat = (placement == .left || placement == .right)
            ? TabColumn.width(for: group.tabs, manual: manualTabColumnWidth) : 0
        // Dragging the divider sets the width until the tabs change (opened, closed, renamed);
        // then the column fits its titles again. Double-clicking the divider also returns to automatic.
        let columnBinding = Binding<Double>(get: { Double(columnWidth) }, set: { manualTabColumnWidth = $0 })

        Group {
            switch placement {
            case .top:
                VStack(spacing: 0) {
                    TabBar(controller: controller, group: group, colors: colors, isActiveGroup: isActive, edge: .top,
                           reserveTrafficLights: ownsCorner, showSidebarToggle: showToggle, showPreviewToggle: showPreview)
                    editor(isActive: isActive)
                }
            case .bottom:
                VStack(spacing: 0) {
                    if titleStrip { strip(showToggle: showToggle) }
                    editor(isActive: isActive)
                    TabBar(controller: controller, group: group, colors: colors, isActiveGroup: isActive, edge: .bottom,
                           showSidebarToggle: showToggle && !titleStrip, showPreviewToggle: showPreview)
                }
            case .left:
                HStack(spacing: 0) {
                    VerticalTabBar(controller: controller, group: group, colors: colors, isActiveGroup: isActive, side: .leading,
                                   reserveTrafficLights: ownsCorner, showSidebarToggle: showToggle, showPreviewToggle: showPreview)
                        .frame(width: columnWidth)
                    SidebarDivider(width: columnBinding, colors: colors, range: TabColumn.manualRange,
                                   onReset: { manualTabColumnWidth = 0 })
                    editor(isActive: isActive)
                }
            case .right:
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if titleStrip { strip(showToggle: showToggle) }
                        editor(isActive: isActive)
                    }
                    SidebarDivider(width: columnBinding, colors: colors, sign: -1, range: TabColumn.manualRange,
                                   onReset: { manualTabColumnWidth = 0 })
                    VerticalTabBar(controller: controller, group: group, colors: colors, isActiveGroup: isActive, side: .trailing,
                                   showSidebarToggle: showToggle && !titleStrip, showPreviewToggle: showPreview)
                        .frame(width: columnWidth)
                }
            }
        }
        // Split panes are hosted separately and would otherwise inherit the title bar inset.
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .top) {
            if ws.groups.count > 1 && isActive {
                Rectangle().fill(colors.accent).frame(height: 2)
            }
        }
        .dropDestination(for: String.self) { items, _ in
            for s in items {
                if let (gid, did) = TabActions.parseDrag(s), let from = ws.groups.first(where: { $0.id == gid }),
                   let d = from.tabs.first(where: { $0.id == did }) {
                    ws.moveTab(d, from: from, to: group)
                    controller.pruneEditorViews()
                    controller.activeEditorChanged()
                }
            }
            return true
        }
        .onChange(of: group.tabs.map(\.displayName)) { _, _ in
            if manualTabColumnWidth > 0 { manualTabColumnWidth = 0 }
        }
    }

    /// Bare title strip: traffic-light room, sidebar toggle, and a draggable area.
    private func strip(showToggle: Bool) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 72)
            if showToggle {
                TabStripButton(systemImage: controller.sidebarToggleIcon, help: "Toggle Sidebar (⌘K ⌘B)", colors: colors) {
                    controller.ui.sidebarVisible.toggle()
                }
                .frame(height: Self.titleStripHeight)
            }
            Color.clear.frame(maxWidth: .infinity)
        }
        .frame(height: Self.titleStripHeight)
        .contentShape(Rectangle())
        .windowDraggable()
        .background(colors.background)
    }

    @ViewBuilder
    private func editor(isActive: Bool) -> some View {
        Group {
            if let doc = group.selected, doc.kind == .settings {
                controller.app.preferences.view
                    .background(colors.background)
            } else if let doc = group.selected, doc.kind == .terminal {
                if let t = controller.terminalSessions[doc.id] {
                    TerminalHost(session: t)
                        .id(doc.id)
                        .padding(.leading, 6)
                        .background(colors.background)
                } else {
                    colors.background
                }
            } else if let doc = group.selected, doc.kind == .diff {
                if let m = DiffModel.model(for: doc, controller: controller) {
                    DiffPage(controller: controller, doc: doc, model: m, colors: colors).id(doc.id)
                }
            } else if let doc = group.selected {
                DocumentEditor(controller: controller, group: group, doc: doc, colors: colors)
            } else {
                EmptyGroupView(controller: controller, colors: colors)
            }
        }
        .overlay(alignment: .topTrailing) {
            if isActive && controller.findBar.isVisible && group.selected?.kind == .text {
                FindBarView(model: controller.findBar)
                    .frame(maxWidth: 560)
                    .padding(.top, 8)
                    .padding(.trailing, 18)
                    .padding(.leading, 40)
            }
        }
    }
}

/// The text editor (and optional Markdown preview) for one document. Kept as its own view so that the
/// per-keystroke `doc.revision` / diagnostics dependencies invalidate only this view, not GroupView (tab
/// strips, column width) or the root.
struct DocumentEditor: View {
    let controller: WorkspaceWindowController
    let group: EditorGroup
    let doc: Document
    let colors: ThemeColors

    var body: some View {
        HStack(spacing: 0) {
            EditorHost(controller: controller, group: group, doc: doc,
                       revision: doc.revision, diagnostics: doc.diagnostics, gutter: doc.gutterMarks,
                       decorationRevision: controller.ui.decorationRevision,
                       theme: controller.app.theme, style: controller.style(for: doc))
                .id(EditorHost.identity(group, doc))
            if controller.ui.markdownPreview.contains(doc.id) {
                Divider()
                MarkdownPreview(doc: doc, revision: doc.revision, isDark: colors.isDark,
                                fontSize: controller.workspace.settings.markdownPreviewFontSize,
                                topLine: doc.topLine,
                                allowRemoteImages: controller.workspace.settings.markdownPreviewRemoteImages)
                    // One web view per document (and per base folder / image policy): reusing it
                    // across tabs would keep showing the previous document with the wrong baseURL.
                    .id("\(doc.id.uuidString)|\(doc.url?.path ?? "")|\(controller.workspace.settings.markdownPreviewRemoteImages)")
                    .frame(minWidth: 240)
            }
        }
    }
}

struct EmptyGroupView: View {
    let controller: WorkspaceWindowController
    let colors: ThemeColors
    var body: some View {
        VStack(spacing: 10) {
            FienMark(lineColor: colors.secondary, accent: colors.accent)
                .frame(width: 58, height: 41)
                .padding(.bottom, 6)
            VStack(alignment: .leading, spacing: 6) {
                hint("Goto Anything", "⌘P")
                hint("Command Palette", "⇧⌘P")
                hint("New File", "⌘N")
                hint("Open…", "⌘O")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(colors.background)
        .onTapGesture(count: 2) { controller.app.commands.run("new_file", window: controller) }
    }
    func hint(_ t: String, _ k: String) -> some View {
        HStack { Text(t).foregroundStyle(colors.secondary); Spacer(minLength: 24); Text(k).foregroundStyle(colors.secondary).monospaced() }
            .font(.ui(12)).frame(width: 220)
    }
}

/// Fien's icon artwork (the lines, selected line and caret of `App/AppIcon.icon`) drawn flat in
/// theme colors, for empty editor panes.
struct FienMark: View {
    let lineColor: Color
    let accent: Color

    /// Bars in the icon's 1024-point space: x, y, width, opacity; `nil` opacity = the accent line.
    private static let bars: [(x: CGFloat, y: CGFloat, w: CGFloat, opacity: Double?)] = [
        (186, 271, 522, 0.55), (286, 397, 552, 0.8), (286, 524, 373, nil), (186, 651, 452, 0.4),
    ]
    private static let box = CGRect(x: 186, y: 271, width: 652, height: 460)

    var body: some View {
        Canvas { ctx, size in
            let k = min(size.width / Self.box.width, size.height / Self.box.height)
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: (x - Self.box.minX) * k, y: (y - Self.box.minY) * k, width: w * k, height: h * k)
            }
            for b in Self.bars {
                let r = rect(b.x, b.y, b.w, 80)
                let path = Path(roundedRect: r, cornerRadius: r.height / 2)
                if let o = b.opacity { ctx.fill(path, with: .color(lineColor.opacity(o))) } else { ctx.fill(path, with: .color(accent)) }
            }
            let caret = rect(685, 507, 22, 114)
            ctx.fill(Path(roundedRect: caret, cornerRadius: caret.width / 2), with: .color(lineColor))
        }
        .accessibilityHidden(true)
    }
}

/// Hosts the cached AppKit EditorView for a (group, document) pair.
struct EditorHost: NSViewRepresentable {
    let controller: WorkspaceWindowController
    let group: EditorGroup
    let doc: Document
    let revision: Int
    let diagnostics: [DiagnosticMark]
    let gutter: [GutterMark]
    let decorationRevision: Int
    let theme: Theme
    let style: EditorStyle

    static func identity(_ g: EditorGroup, _ d: Document) -> String { WorkspaceWindowController.key(g, d) }

    func makeNSView(context: Context) -> EditorContainer {
        let c = EditorContainer()
        c.clipsToBounds = true
        attach(c)
        return c
    }

    func updateNSView(_ c: EditorContainer, context: Context) {
        attach(c)
    }

    private func attach(_ c: EditorContainer) {
        let v = controller.editorView(for: doc, in: group)
        if v.superview !== c {
            v.removeFromSuperview()
            c.subviews.forEach { $0.removeFromSuperview() }
            v.frame = c.bounds
            v.autoresizingMask = [.width, .height]
            c.addSubview(v)
            if controller.workspace.activeGroup.id == group.id && controller.workspace.activeDocument?.id == doc.id {
                controller.focusEditor()
            }
        }
        if v.highlighter !== doc.highlighter { v.highlighter = doc.highlighter }
        if v.theme.name != theme.name || v.theme.isDark != theme.isDark { v.theme = theme }
        if v.style != style { v.style = style }
        controller.refreshDecorations(v)
    }

    static func dismantleNSView(_ c: EditorContainer, coordinator: ()) {
        // Keep the EditorView cached in the controller; just detach it.
        c.subviews.forEach { $0.removeFromSuperview() }
    }
}

final class EditorContainer: NSView {
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        subviews.first?.frame = bounds
    }
}
