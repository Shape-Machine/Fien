import AppKit
import SwiftUI
import FienTheme
import FienGit
import FienWorkspace
import FienIntelUI

// MARK: Sidebar

struct SidebarView: View {
    let controller: WorkspaceWindowController
    @State private var selection: URL?
    @State private var renaming: URL?
    @State private var renameText = ""
    @FocusState private var listFocused: Bool

    /// The file row height: the setting, but never shorter than the interface font needs.
    private var rowHeight: CGFloat {
        let wanted = CGFloat(min(max(controller.workspace.settings.sidebarRowHeight, 16), 44))
        return max(wanted, ceil(13 * InterfaceFont.shared.scale * 1.25) + 2)
    }

    var body: some View {
        VStack(spacing: 0) {
            // The Files / Changes switch sits in the title bar strip (RootView), not here.
            if controller.ui.sidebarMode == .changes && !controller.workspace.folders.isEmpty {
                ChangesView(controller: controller, rowHeight: rowHeight)
            } else {
                files
            }
        }
    }

    /// Files / Changes switch, shown in the title bar strip above the sidebar.
    static func modePicker(_ controller: WorkspaceWindowController) -> some View {
        let changed = controller.gitFolders.reduce(0) { $0 + $1.git.changedCount }
        let mode = Binding(get: { controller.ui.sidebarMode }, set: { controller.ui.sidebarMode = $0 })
        // Drawn in SwiftUI rather than as a segmented `Picker`: AppKit's segmented control
        // ignores SwiftUI fonts, and this switch must follow the interface font.
        return SidebarModeSwitch(mode: mode, changesCount: changed)
        .help(controller.app.keymap.help("Files", "toggle_side_bar") + " / " + controller.app.keymap.help("Changes", "show_changes"))
    }

    private var files: some View {
        let ws = controller.workspace
        return Group {
            if !ws.folders.isEmpty {
                List(selection: $selection) {
                    ForEach(Array(ws.folders.enumerated()), id: \.element.id) { index, folder in
                        let tree = folder.tree
                        let _ = tree.generation
                        let collapsible = ws.foldersAreCollapsible
                        let showsTree = ws.showsTree(of: folder)
                        // Folders after the first get a divider and some space above their header.
                        let gap: CGFloat = collapsible && index > 0 ? 10 : 0
                        Section {
                            if gap > 0 {
                                // Its own untagged row, so selecting the header below doesn't highlight it.
                                Rectangle().fill(Color.primary.opacity(0.1)).frame(height: 1)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: gap)
                                    .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .selectionDisabled()
                                    .accessibilityHidden(true)
                            }
                            folderHeader(folder, ws: ws, collapsible: collapsible)
                                .frame(height: max(rowHeight, 24))
                                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .tag(folder.url)
                                .selectionDisabled(!collapsible)
                            if showsTree, tree.root.children?.isEmpty == true {
                                Text("Empty folder").foregroundStyle(.tertiary).font(.ui(12)).frame(height: rowHeight).listRowSeparator(.hidden)
                            }
                            ForEach(showsTree ? tree.visibleRows() : [], id: \.node.id) { row in
                                FileRow(node: row.node, depth: row.depth, tree: tree,
                                        isRenaming: renaming == row.node.url, renameText: $renameText,
                                        commitRename: { commitRename(row.node, tree) })
                                    .frame(height: rowHeight)
                                    .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 8))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .tag(row.node.url)
                                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                                        if row.node.isDirectory { tree.toggle(row.node) }
                                    })
                                    // A click on a row that is already selected doesn't change the
                                    // selection, so `onChange(of: selection)` can't reopen a file
                                    // whose tab was closed. Open it here too (openFile only focuses
                                    // the tab if it's already open).
                                    .simultaneousGesture(TapGesture().onEnded {
                                        if !row.node.isDirectory, selection == row.node.url,
                                           controller.workspace.activeDocument?.url != row.node.url {
                                            controller.openFile(row.node.url)
                                        }
                                    })
                                    .contextMenu { menu(for: row.node, tree: tree) }
                            }
                        }
                        .listSectionSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 1)
                .font(.ui(13))
                .scrollContentBackground(.hidden)
                .focused($listFocused)
                .onChange(of: selection) { old, url in
                    // A click opens files; folders only toggle from their chevron or a double click.
                    // Keyboard moves (↑/↓) only select.
                    let event = NSApp.currentEvent
                    let isClick = Self.isMouseEvent(event, in: controller.window)
                    // The list selects its first row by itself when it gets focus; don't leave a
                    // folder header highlighted for that.
                    if let url, header(url) != nil, !isClick, event?.type != .keyDown {
                        selection = old
                        return
                    }
                    guard isClick, let url else { return }
                    if header(url) != nil { return }
                    guard let (node, _) = find(url), !node.isDirectory else { return }
                    controller.openFile(url)
                }
                .onKeyPress(.rightArrow) {
                    // → expands a folder; on an expanded folder it moves to the first child.
                    guard let s = selection else { return .ignored }
                    if let folder = header(s) {
                        if folder.isCollapsed { ws.setFolder(folder, collapsed: false) }
                        else if let first = folder.tree.visibleRows().first { selection = first.node.url }
                        return .handled
                    }
                    guard let (n, tree) = find(s), n.isDirectory else { return .ignored }
                    if !n.isExpanded { tree.expand(n) }
                    else if let first = n.children?.first { selection = first.url }
                    return .handled
                }
                .onKeyPress(.leftArrow) {
                    // ← collapses a folder; otherwise it moves to the parent folder (or the
                    // project folder's header, when headers can collapse).
                    guard let s = selection else { return .ignored }
                    if let folder = header(s) { ws.setFolder(folder, collapsed: true); return .handled }
                    guard let (n, tree) = find(s) else { return .ignored }
                    if n.isDirectory && n.isExpanded { tree.toggle(n) }
                    else if let parent = n.parent, parent !== tree.root { selection = parent.url }
                    else if ws.foldersAreCollapsible { selection = tree.root.url }
                    return .handled
                }
                .onKeyPress(.return) {
                    // Return opens the file or toggles the folder.
                    guard let s = selection else { return .ignored }
                    if let folder = header(s) { ws.setFolder(folder, collapsed: !folder.isCollapsed); return .handled }
                    guard let (n, tree) = find(s) else { return .ignored }
                    if n.isDirectory { tree.toggle(n) } else { controller.openFile(n.url) }
                    return .handled
                }
                .onKeyPress(keys: [KeyEquivalent(Character(UnicodeScalar(NSF2FunctionKey)!))]) { _ in
                    // F2 renames.
                    guard let s = selection, let (n, _) = find(s) else { return .ignored }
                    renaming = n.url
                    renameText = n.name
                    return .handled
                }
                .onChange(of: controller.ui.focusSidebarRequest) { _, _ in listFocused = true }
                .dropDestination(for: URL.self) { urls, _ in addFolders(urls) }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "folder").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                    Text(controller.app.keymap.noFolderMessage).foregroundStyle(.secondary)
                    Button("Open folder…") { controller.app.commands.run("open_folder", window: controller) }
                        .buttonStyle(.glass)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dropDestination(for: URL.self) { urls, _ in addFolders(urls) }
            }
        }
    }

    private func folderHeader(_ folder: ProjectFolder, ws: Workspace, collapsible: Bool) -> some View {
        HStack(spacing: 5) {
            if collapsible {
                Image(systemName: "chevron.right")
                    .font(.ui(9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(folder.isCollapsed ? 0 : 90))
                    .frame(width: 12)
                    .contentShape(Rectangle())
                    .onTapGesture { ws.setFolder(folder, collapsed: !folder.isCollapsed) }
            }
            Text(folder.name).font(.ui(12, weight: .semibold)).lineLimit(1)
            if let branch = folder.git.branch {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch").font(.ui(10))
                    Text(branch).lineLimit(1).truncationMode(.middle)
                }
                .font(.ui(11))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            if collapsible { ws.setFolder(folder, collapsed: !folder.isCollapsed) }
        })
        .help(folder.url.path)
        .contextMenu {
            Button("Add folder to project…") { controller.app.commands.run("add_folder", window: controller) }
            Button("Close folder") {
                ws.removeFolder(folder)
                controller.updateTitle()
            }
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder.url]) }
            Button("Find in folder…") {
                controller.projectSearch.includeGlobs = ""
                controller.showProjectSearch()
            }
            Button("Collapse all") { folder.tree.collapseAll() }
            if collapsible {
                Divider()
                Button("Collapse all folders") { for f in ws.folders { ws.setFolder(f, collapsed: true) } }
                Button("Expand all folders") { for f in ws.folders { ws.setFolder(f, collapsed: false) } }
            }
        }
        .accessibilityAddTraits(collapsible ? .isButton : [])
        .accessibilityValue(collapsible ? (folder.isCollapsed ? "collapsed" : "expanded") : "")
    }

    /// The project folder whose header has this selection tag (folder roots are never file rows).
    private func header(_ url: URL) -> ProjectFolder? {
        let ws = controller.workspace
        guard ws.foldersAreCollapsible else { return nil }
        return ws.folders.first { $0.url == url }
    }

    /// Adds dropped directories to the project (files are opened instead).
    private func addFolders(_ urls: [URL]) -> Bool {
        var handled = false
        for u in urls where u.isFileURL {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue { controller.addFolder(u) } else { controller.openFile(u) }
            handled = true
        }
        return handled
    }

    /// Whether `e` is a click that just happened in `window`. `NSApp.currentEvent` keeps the last
    /// event, so without the age and window checks a selection the list makes by itself (on focus)
    /// would count as a click from long ago.
    static func isMouseEvent(_ e: NSEvent?, in window: NSWindow?) -> Bool {
        guard let e, e.type == .leftMouseDown || e.type == .leftMouseUp else { return false }
        if let window, let w = e.window, w !== window { return false }
        return ProcessInfo.processInfo.systemUptime - e.timestamp < 1
    }

    private func find(_ url: URL) -> (FileNode, FileTree)? {
        for f in controller.workspace.folders where controller.workspace.showsTree(of: f) {
            if let n = f.tree.visibleRows().first(where: { $0.node.url == url })?.node { return (n, f.tree) }
        }
        return nil
    }

    private func commitRename(_ node: FileNode, _ tree: FileTree) {
        defer { renaming = nil }
        let name = renameText.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != node.name else { return }
        do {
            let old = node.url
            let dest = try tree.rename(node, to: name)
            // A renamed folder moves every open file under it: retarget them in all windows.
            for w in controller.app.windows { w.documentsMoved(from: old, to: dest) }
            controller.app.scheduleSessionSave()
        } catch { controller.app.alert("Can’t rename \(node.name)", WorkspaceWindowController.reason(error)) }
    }

    @ViewBuilder
    private func menu(for node: FileNode, tree: FileTree) -> some View {
        let dir = node.isDirectory ? node : (node.parent ?? tree.root)
        Button("New file…") { prompt("New file", "File name:") { name in
            do { let u = try tree.createFile(named: name, in: dir); tree.expand(dir); controller.openFile(u) }
            catch { controller.app.alert("Can’t create \(name)", WorkspaceWindowController.reason(error)) }
        } }
        Button("New folder…") { prompt("New folder", "Folder name:") { name in
            do { _ = try tree.createFolder(named: name, in: dir); tree.expand(dir) }
            catch { controller.app.alert("Can’t create \(name)", WorkspaceWindowController.reason(error)) }
        } }
        Divider()
        Button("Rename…") { renaming = node.url; renameText = node.name }
        Button("Move to Trash") {
            do { try tree.trash(node) } catch { controller.app.alert("Can’t move \(node.name) to Trash", WorkspaceWindowController.reason(error)) }
        }
        Divider()
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
        Button("Copy path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.url.path, forType: .string)
            controller.showStatus("Path copied")
        }
        Button("Copy relative path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(node.relativePath, forType: .string)
            controller.showStatus("Path copied")
        }
        Divider()
        Button("Find in folder…") {
            controller.projectSearch.includeGlobs = node.isDirectory ? node.relativePath + "/**" : node.relativePath
            controller.showProjectSearch()
        }
        Button("Open in terminal") {
            controller.newTerminal(in: node.isDirectory ? node.url : node.url.deletingLastPathComponent())
        }
    }

    private func prompt(_ title: String, _ text: String, _ done: (String) -> Void) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        a.accessoryView = f
        a.addButton(withTitle: "Create")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        if a.runModal() == .alertFirstButtonReturn, !f.stringValue.isEmpty { done(f.stringValue) }
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }


private struct FileRow: View {
    let node: FileNode
    let depth: Int
    let tree: FileTree
    let isRenaming: Bool
    @Binding var renameText: String
    let commitRename: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if node.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.ui(9, weight: .semibold))
                    .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                    .frame(width: 12)
                    .contentShape(Rectangle())
                    .onTapGesture { tree.toggle(node) }
            } else {
                Spacer().frame(width: 12)
            }
            Image(systemName: node.isDirectory ? (node.isExpanded ? "folder.fill" : "folder") : icon(for: node.name))
                .font(.ui(12))
                .foregroundStyle(node.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 16)
            if isRenaming {
                TextField("", text: $renameText).font(.ui(13)).onSubmit(commitRename).textFieldStyle(.roundedBorder)
            } else {
                Text(node.name)
                    .font(.ui(13))
                    .lineLimit(1)
                    .foregroundStyle(color)
                    .opacity(node.isIgnored ? 0.5 : 1)
            }
            Spacer(minLength: 0)
            if let s = node.gitStatus, !node.isDirectory {
                Text(badge(s)).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(color)
            }
        }
        .padding(.leading, CGFloat(depth) * 12)
    }

    private var color: Color {
        switch node.gitStatus {
        case .modified?, .renamed?: .orange
        case .added?, .untracked?: .green
        case .deleted?: .red
        case .conflicted?: .pink
        default: .primary
        }
    }

    private func badge(_ s: GitFileStatus) -> String {
        switch s {
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .untracked: "U"
        case .conflicted: "!"
        case .ignored: ""
        }
    }

    private func icon(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "swift": "swift"
        case "md", "markdown", "txt": "doc.plaintext"
        case "json", "yaml", "yml", "toml", "plist": "curlybraces"
        case "png", "jpg", "jpeg", "gif", "svg", "webp": "photo"
        case "sh", "zsh", "bash": "terminal"
        default: "doc.text"
        }
    }
}

extension View {
    /// Lets this region drag the window and zoom it on double-click, like a title bar.
    func windowDraggable() -> some View {
        self.gesture(WindowDragGesture())
            .onTapGesture(count: 2) { NSApp.keyWindow?.performZoom(nil) }
    }
}

// MARK: Status bar

/// Status that takes no vertical space: a small capsule floating at the editor's bottom-right.
/// It shows the caret position and language, plus problems and messages when there are any.
/// It fades almost away while you type and expands to the full status (branch, indentation,
/// encoding, line endings, language server) when the pointer is over it.
struct FloatingStatus: View {
    let controller: WorkspaceWindowController
    let colors: ThemeColors
    @State private var hovering = false
    @State private var typing = false
    @State private var typingTask: Task<Void, Never>?

    var body: some View {
        let ws = controller.workspace
        let _ = controller.ui.selectionRevision
        let doc = ws.activeDocument.flatMap { $0.kind == .text ? $0 : nil }
        let editor = doc == nil ? nil : (controller.activeEditorView?.editor ?? doc?.editor)
        let message = controller.ui.chordHint ?? ws.statusMessage
        let problems = ws.lsp.errorCount + ws.lsp.warningCount
        if doc != nil || message != nil || ws.lsp.progressText != nil {
            HStack(spacing: 12) {
                if problems > 0 {
                    item({ controller.togglePanel(.problems) }) {
                        HStack(spacing: 3) {
                            if ws.lsp.errorCount > 0 {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.red.opacity(0.85))
                                Text("\(ws.lsp.errorCount)")
                            }
                            if ws.lsp.warningCount > 0 {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange.opacity(0.85))
                                Text("\(ws.lsp.warningCount)")
                            }
                        }
                    }
                }
                if let message {
                    Text(message).lineLimit(1).frame(maxWidth: 320)
                        .onTapGesture { ws.statusMessage = nil }
                } else if let p = ws.lsp.progressText {
                    HStack(spacing: 4) { ProgressView().controlSize(.mini); Text(p).lineLimit(1).frame(maxWidth: 220) }
                }
                if hovering {
                    if let branch = ws.folder(containing: doc?.url ?? URL(fileURLWithPath: "/"))?.git.branch ?? ws.git.branch {
                        item({ controller.showBranchPicker() }) {
                            Label(branch, systemImage: "arrow.triangle.branch")
                        }
                        .help("Switch branch…")
                    }
                    if let d = doc, let status = ws.lsp.statusByLanguage[d.language.id] {
                        item({ controller.app.showPreferences(tab: .languageServers) }) {
                            Label(status, systemImage: "bolt.horizontal.circle")
                        }
                    }
                }
                if let e = editor {
                    let sel = e.selections
                    let head = sel.primary.head
                    let (line1, col) = CaretPosition.lineColumn(of: head, in: e.buffer, tabSize: e.config.tabSize)
                    let line = line1 - 1
                    item({ controller.showPalette(.line) }) {
                        if sel.count > 1 {
                            Text("\(sel.count) selections")
                        } else if !sel.primary.isEmpty {
                            Text("\(line + 1):\(col) (\(sel.primary.range.count) selected)")
                        } else {
                            Text("\(line + 1):\(col)")
                        }
                    }
                    if hovering {
                        item({ controller.showPalette(.indentation) }) {
                            Text(e.config.insertSpaces ? "Spaces: \(e.config.tabSize)" : "Tabs: \(e.config.tabSize)")
                        }
                    }
                }
                if let d = doc {
                    if hovering {
                        item({ controller.showPalette(.encodings) }) { Text(d.encoding.displayName) }
                        item({ controller.showPalette(.lineEndings) }) { Text(d.lineEnding.displayName) }
                    }
                    item({ controller.showPalette(.languages) }) { Text(d.language.name) }
                    if d.isMapped { Text("Large file").foregroundStyle(.orange) }
                }
            }
            .font(.ui(11).monospacedDigit())
            .foregroundStyle(colors.secondary)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(height: 24)
            .glassEffect(.regular, in: Capsule())
            .opacity(hovering ? 1 : (typing ? 0.08 : 0.8))
            .animation(.easeOut(duration: 0.18), value: hovering)
            .animation(.easeInOut(duration: typing ? 0.12 : 0.6), value: typing)
            .onHover { hovering = $0 }
            .onChange(of: doc?.revision) { _, _ in noteTyping() }
        }
    }

    private func item<L: View>(_ action: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        Button(action: action, label: label).buttonStyle(.plain)
    }

    /// Fades the capsule while the user types, so it never sits on top of text being written.
    private func noteTyping() {
        typing = true
        typingTask?.cancel()
        typingTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            typing = false
        }
    }
}

import FienEditor


/// A compact two-segment switch (Files / Changes) in the interface font.
struct SidebarModeSwitch: View {
    @Binding var mode: SidebarMode
    let changesCount: Int

    var body: some View {
        HStack(spacing: 2) {
            segment("Files", .files)
            segment("Changes", .changes, count: changesCount)
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    private func segment(_ title: String, _ value: SidebarMode, count: Int = 0) -> some View {
        let selected = mode == value
        return Button { mode = value } label: {
            HStack(spacing: 5) {
                Text(title).font(.ui(.callout, weight: selected ? .semibold : .regular))
                // The count reads as a quiet annotation: smaller, lighter, never bold.
                if count > 0 {
                    Text("\(count)").font(.ui(11).monospacedDigit()).opacity(0.6)
                }
            }
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.accentColor : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
