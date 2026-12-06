import AppKit
import SwiftUI
import FienTheme
import FienSettings
import FienWorkspace

// MARK: Shared tab behaviour

/// Actions shared by the horizontal and vertical tab strips.
@MainActor
struct TabActions {
    let controller: WorkspaceWindowController
    let group: EditorGroup

    static func dragID(_ g: EditorGroup, _ d: Document) -> String { "fien-tab:\(g.id.uuidString):\(d.id.uuidString)" }
    static func parseDrag(_ s: String) -> (UUID, UUID)? {
        let p = s.split(separator: ":")
        guard p.count == 3, p[0] == "fien-tab", let g = UUID(uuidString: String(p[1])), let d = UUID(uuidString: String(p[2])) else { return nil }
        return (g, d)
    }

    func select(_ d: Document) {
        controller.workspace.select(d, in: group)
        controller.activeEditorChanged()
        controller.focusEditor()
    }

    @discardableResult
    func close(_ d: Document) -> Bool { controller.closeTab(d, in: group) }

    /// Drops a dragged tab before `target` (or at the end when nil).
    func drop(_ items: [String], before target: Document?) -> Bool {
        guard let s = items.first, let (gid, did) = Self.parseDrag(s),
              let from = controller.workspace.groups.first(where: { $0.id == gid }),
              let moving = from.tabs.first(where: { $0.id == did }) else { return false }
        let idx = target.flatMap { t in group.tabs.firstIndex { $0.id == t.id } }
        controller.workspace.moveTab(moving, from: from, to: group, at: idx)
        controller.pruneEditorViews()
        controller.activeEditorChanged()
        return true
    }

    @ViewBuilder
    func menu(for d: Document) -> some View {
        Button("Close") { close(d) }
        Button("Close Others") { for o in group.tabs where o.id != d.id { guard close(o) else { break } } }  // stop on Cancel
        Button("Close Tabs After") {
            if let i = group.tabs.firstIndex(where: { $0.id == d.id }) {
                for o in group.tabs.suffix(from: i + 1) { guard close(o) else { break } }
            }
        }
        Divider()
        Button("Split Right") {
            controller.workspace.select(d, in: group)
            controller.workspace.splitActive(axis: .horizontal)
        }
        Button("Split Down") {
            controller.workspace.select(d, in: group)
            controller.workspace.splitActive(axis: .vertical)
        }
        if let u = d.url {
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([u]) }
            Button("Reveal in Side Bar") {
                controller.ui.sidebarVisible = true
                controller.workspace.folder(containing: u)?.tree.reveal(u)
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(u.path, forType: .string)
            }
        }
    }
}

/// Small icon buttons shown at the ends of the tab strips.
struct TabStripButton: View {
    let systemImage: String
    let help: String
    let colors: ThemeColors
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage).font(.ui(12))
                .frame(width: 28, height: TabBar.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(colors.secondary)
        .help(help)
    }
}

extension WorkspaceWindowController {
    var sidebarToggleIcon: String {
        workspace.settings.sidebarPosition == .right ? "sidebar.right" : "sidebar.left"
    }
}

/// Close button / dirty dot shared by both tab styles.
private struct TabCloseMark: View {
    let doc: Document
    let hovering: Bool
    let isSelected: Bool
    let colors: ThemeColors
    let close: () -> Void

    var body: some View {
        ZStack {
            if doc.isDirty && !hovering {
                Circle().fill(colors.foreground.opacity(0.7)).frame(width: 7, height: 7)
            } else if hovering || isSelected {
                Button(action: close) {
                    Image(systemName: "xmark").font(.ui(9, weight: .bold))
                        .frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(colors.secondary)
            }
        }
        .frame(width: 16, height: 16)
    }
}

// MARK: Horizontal tabs (top / bottom)

struct TabBar: View {
    let controller: WorkspaceWindowController
    let group: EditorGroup
    let colors: ThemeColors
    let isActiveGroup: Bool
    /// `.top` or `.bottom`: decides where the selection accent and border go.
    var edge: VerticalEdge = .top
    /// Leave room for the traffic lights (this strip is the window's top-left corner).
    var reserveTrafficLights = false
    var showSidebarToggle = false
    var showPreviewToggle = false

    /// Height of a horizontal tab row (and of the title bar strip).
    static let height: CGFloat = 34

    var body: some View {
        let actions = TabActions(controller: controller, group: group)
        HStack(spacing: 0) {
            if reserveTrafficLights { Color.clear.frame(width: 72).contentShape(Rectangle()).windowDraggable() }
            if showSidebarToggle {
                TabStripButton(systemImage: controller.sidebarToggleIcon, help: "Toggle Sidebar (⌘K ⌘B)", colors: colors) {
                    controller.ui.sidebarVisible.toggle()
                }
            }
            ForEach(group.tabs) { d in
                HorizontalTabItem(doc: d, isSelected: group.selected?.id == d.id, isActiveGroup: isActiveGroup,
                                  colors: colors, edge: edge, select: { actions.select(d) }, close: { actions.close(d) })
                    .id(d.id)
                    .draggable(TabActions.dragID(group, d))
                    .dropDestination(for: String.self) { items, _ in actions.drop(items, before: d) }
                    .contextMenu { actions.menu(for: d) }
            }
            // Empty space at the end of the row drags the window, like a title bar.
            Color.clear.frame(minWidth: 24, maxWidth: .infinity).contentShape(Rectangle())
                .windowDraggable()
                .dropDestination(for: String.self) { items, _ in actions.drop(items, before: nil) }
            if showPreviewToggle {
                TabStripButton(systemImage: "doc.richtext", help: "Toggle Markdown Preview (⌘K V)", colors: colors) {
                    controller.toggleMarkdownPreview()
                }
                .padding(.trailing, 4)
            }
        }
        .frame(height: TabBar.height)
        .background(colors.tabBar)
        .overlay(alignment: edge == .top ? .bottom : .top) { Rectangle().fill(colors.border).frame(height: 1) }
    }
}

/// A horizontal tab sized to its title (no stretching), so tabs sit close together.
private struct HorizontalTabItem: View {
    let doc: Document
    let isSelected: Bool
    let isActiveGroup: Bool
    let colors: ThemeColors
    let edge: VerticalEdge
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            if doc.kind != .text {
                Image(systemName: doc.kind == .settings ? "gearshape" : doc.kind == .diff ? "plusminus" : "terminal").font(.ui(11)).foregroundStyle(colors.secondary)
            }
            Text(doc.displayName)
                .font(.ui(12, weight: isSelected ? .medium : .regular))
                .italic(doc.url == nil && doc.kind == .text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isSelected ? colors.activeTabForeground : colors.inactiveTabForeground)
            TabCloseMark(doc: doc, hovering: hovering, isSelected: isSelected, colors: colors, close: close)
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: TabBar.height)
        .background(isSelected ? colors.activeTab : Color.clear)
        .overlay(alignment: edge == .top ? .top : .bottom) {
            if isSelected && isActiveGroup { Rectangle().fill(colors.accent).frame(height: 2) }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(colors.border).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .help(doc.url?.path ?? doc.displayName)
        .simultaneousGesture(TapGesture().modifiers(.option).onEnded { close() })
    }
}

// MARK: Vertical tabs (left / right)

/// Width of the vertical tab column. By default it fits the longest tab title (so short names
/// give a narrow column), clamped to a sensible range. Dragging the divider sets a fixed width;
/// double-clicking the divider goes back to automatic.
@MainActor
enum TabColumn {
    static let manualWidthKey = "FienTabColumnManualWidth"
    static let autoRange: ClosedRange<CGFloat> = 112...240
    static let manualRange: ClosedRange<Double> = 100...420

    /// Row chrome around the title: paddings, close button, list insets, accent bar.
    private static let chrome: CGFloat = 10 + 6 + 6 + 16 + 12 + 8 + 14   // + slack so short titles never truncate

    /// Measured widths by (font, titles) so re-renders don't re-measure every tab title.
    private static var cache: [CacheKey: CGFloat] = [:]
    struct CacheKey: Hashable {
        var family: String
        var size: Double
        var titles: [String]
    }

    @MainActor static func autoWidth(for tabs: [Document]) -> CGFloat {
        let names = Dictionary(grouping: tabs, by: \.displayName)
        // Everything the measurement depends on: kind (icon), title, and the parent shown for duplicate names.
        let titles = tabs.map { d -> String in
            let dup = (names[d.displayName]?.count ?? 0) > 1
            let parent = dup ? (d.url?.deletingLastPathComponent().lastPathComponent ?? "") : ""
            return "\(d.kind == .text ? 0 : 1)\u{1}\(d.displayName)\u{1}\(parent)"
        }
        let key = CacheKey(family: InterfaceFont.shared.family, size: InterfaceFont.shared.size, titles: titles)
        if let w = cache[key] { return w }
        let w = measure(tabs, names: names)
        if cache.count > 32 { cache.removeAll() }
        cache[key] = w
        return w
    }

    private static func measure(_ tabs: [Document], names: [String: [Document]]) -> CGFloat {
        let titleFont = InterfaceFont.shared.nsFont(12, weight: .medium)
        var widest: CGFloat = 0
        for d in tabs {
            var w = (d.displayName as NSString).size(withAttributes: [.font: titleFont]).width
            if d.kind != .text { w += 22 * InterfaceFont.shared.scale }
            if (names[d.displayName]?.count ?? 0) > 1, let parent = d.url?.deletingLastPathComponent().lastPathComponent {
                w = max(w, (parent as NSString).size(withAttributes: [.font: InterfaceFont.shared.nsFont(10)]).width)
            }
            widest = max(widest, w)
        }
        let scale = InterfaceFont.shared.scale
        return min(max(ceil(widest + chrome), autoRange.lowerBound * scale), autoRange.upperBound * scale)
    }

    /// The column width to use: the user's fixed width if they set one, otherwise automatic.
    @MainActor static func width(for tabs: [Document], manual: Double) -> CGFloat {
        manual > 0 ? CGFloat(manual) : autoWidth(for: tabs)
    }
}

struct VerticalTabBar: View {
    let controller: WorkspaceWindowController
    let group: EditorGroup
    let colors: ThemeColors
    let isActiveGroup: Bool
    let side: HorizontalEdge
    var reserveTrafficLights = false
    var showSidebarToggle = false
    var showPreviewToggle = false

    var body: some View {
        let actions = TabActions(controller: controller, group: group)
        let names = Dictionary(grouping: group.tabs, by: \.displayName)
        VStack(spacing: 0) {
            // Header strip: lines up with the title bar, holds the traffic lights when leftmost.
            HStack(spacing: 0) {
                if reserveTrafficLights { Color.clear.frame(width: 72).contentShape(Rectangle()).windowDraggable() }
                if showSidebarToggle {
                    TabStripButton(systemImage: controller.sidebarToggleIcon, help: "Toggle Sidebar (⌘K ⌘B)", colors: colors) {
                        controller.ui.sidebarVisible.toggle()
                    }
                }
                Color.clear.frame(maxWidth: .infinity).contentShape(Rectangle()).windowDraggable()
                if showPreviewToggle {
                    TabStripButton(systemImage: "doc.richtext", help: "Toggle Markdown Preview (⌘K V)", colors: colors) {
                        controller.toggleMarkdownPreview()
                    }
                }
            }
            .padding(.horizontal, 4)
            .frame(height: TabBar.height)

            ScrollView(.vertical) {
                LazyVStack(spacing: 1) {
                    ForEach(group.tabs) { d in
                        // Show the parent folder only when two open tabs share a name.
                        let showParent = (names[d.displayName]?.count ?? 0) > 1
                        VerticalTabItem(doc: d, isSelected: group.selected?.id == d.id, isActiveGroup: isActiveGroup,
                                        showParent: showParent, colors: colors,
                                        select: { actions.select(d) }, close: { actions.close(d) })
                            .id(d.id)
                            .draggable(TabActions.dragID(group, d))
                            .dropDestination(for: String.self) { items, _ in actions.drop(items, before: d) }
                            .contextMenu { actions.menu(for: d) }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
            }
            .scrollIndicators(.never)
            .dropDestination(for: String.self) { items, _ in actions.drop(items, before: nil) }
        }
        .background(colors.tabBar)
    }
}

private struct VerticalTabItem: View {
    let doc: Document
    let isSelected: Bool
    let isActiveGroup: Bool
    let showParent: Bool
    let colors: ThemeColors
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            if doc.kind != .text {
                Image(systemName: doc.kind == .settings ? "gearshape" : doc.kind == .diff ? "plusminus" : "terminal").font(.ui(11)).foregroundStyle(colors.secondary)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(doc.displayName)
                    .font(.ui(12, weight: isSelected ? .medium : .regular))
                    .italic(doc.url == nil && doc.kind == .text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isSelected ? colors.activeTabForeground : colors.inactiveTabForeground)
                if showParent, let parent = doc.url?.deletingLastPathComponent().lastPathComponent {
                    Text(parent).font(.ui(10)).foregroundStyle(colors.secondary.opacity(0.8)).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            TabCloseMark(doc: doc, hovering: hovering, isSelected: isSelected, colors: colors, close: close)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: (showParent ? 36 : 28) * max(1, InterfaceFont.shared.scale))
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? colors.activeTab : (hovering ? colors.activeTab.opacity(0.5) : .clear))
        }
        .overlay(alignment: .leading) {
            if isSelected && isActiveGroup {
                Capsule().fill(colors.accent).frame(width: 3, height: 14).padding(.leading, 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .help(doc.url?.path ?? doc.displayName)
        .simultaneousGesture(TapGesture().modifiers(.option).onEnded { close() })
    }
}
