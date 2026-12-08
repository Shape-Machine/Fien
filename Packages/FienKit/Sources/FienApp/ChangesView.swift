import AppKit
import SwiftUI
import FienGit
import FienTheme
import FienWorkspace

/// The sidebar's Changes view: one section per repository with its branch, sync buttons,
/// commit box and the staged and unstaged changes.
struct ChangesView: View {
    let controller: WorkspaceWindowController
    let rowHeight: CGFloat
    @State private var collapsed: Set<String> = []
    @State private var selection: String?

    var body: some View {
        let repos = controller.gitFolders
        Group {
            if repos.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
                    Text(controller.workspace.folders.isEmpty ? controller.app.keymap.noFolderMessage : "No Git repository").foregroundStyle(.secondary)
                    if !controller.workspace.folders.isEmpty {
                        Text("The project’s folders aren’t in a Git repository.")
                            .font(.ui(11)).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(repos.enumerated()), id: \.element.id) { i, folder in
                            let key = folder.git.repoRoot?.path ?? folder.url.path
                            if i > 0 {
                                Divider().padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
                            }
                            RepoSection(controller: controller, folder: folder, git: folder.git, rowHeight: rowHeight,
                                        isCollapsed: collapsed.contains(key), selection: $selection) {
                                if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
                            }
                        }
                    }
                    .padding(.bottom, 12)
                }
                .scrollContentBackground(.hidden)
            }
        }
        .font(.ui(13))
        .onAppear { track(true) }
        .onDisappear { track(false) }
        .onChange(of: controller.workspace.folders.map(\.id)) { _, _ in track(true) }
    }

    private func track(_ on: Bool) {
        for f in controller.workspace.folders where f.git.tracksChanges != on { f.git.tracksChanges = on }
    }
}

/// One repository: header with branch and sync, commit box, Staged and Changes lists.
private struct RepoSection: View {
    let controller: WorkspaceWindowController
    let folder: ProjectFolder
    let git: GitCoordinator
    let rowHeight: CGFloat
    let isCollapsed: Bool
    @Binding var selection: String?
    let toggle: () -> Void
    @State private var hoveringHeader = false
    /// Collapsed sections ("staged", "changes", "untracked") and folders ("<section>|<path>").
    @State private var collapsedKeys: Set<String> = []
    @AppStorage("fien.changes.style") private var styleRaw = ChangeOutline.Style.grouped.rawValue
    private var style: ChangeOutline.Style { ChangeOutline.Style(rawValue: styleRaw) ?? .grouped }

    var body: some View {
        let snap = git.snapshot
        // A repo with nothing to commit shrinks to its header line (unless amending or showing an error).
        let isClean = snap.map { $0.changes.isEmpty } ?? false
        let showsBody = !isCollapsed && !(isClean && !git.amend && git.lastError == nil)
        VStack(alignment: .leading, spacing: 0) {
            header(snap, isClean: isClean)
            if let statusError = git.statusError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Can’t read Git status: \(statusError.trimmingCharacters(in: .whitespacesAndNewlines))")
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .font(.ui(11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }
            if showsBody {
                CommitBox(git: git, canCommit: !(snap?.staged.isEmpty ?? true) || git.amend, branch: snap?.headLabel,
                          stagedCount: snap?.staged.count ?? 0) { [weak controller] in controller?.announce($0) }
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                if let err = git.lastError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(err.trimmingCharacters(in: .whitespacesAndNewlines))
                            .font(.ui(11)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button { git.lastError = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
                    }
                    .font(.ui(11))
                    .padding(8)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }
                if let snap {
                    let staged = snap.staged
                    let tracked = snap.changes.filter { $0.area == .unstaged || $0.area == .conflicted }
                    let untracked = snap.changes.filter { $0.area == .untracked }
                    if !staged.isEmpty {
                        groupHeader("staged", "Staged changes", staged.count) {
                            iconButton("minus", "Unstage all") { controller.unstage(staged, in: git) }
                        }
                        outline("staged", staged)
                    }
                    if !tracked.isEmpty {
                        groupHeader("changes", "Changes", tracked.count) {
                            iconButton("arrow.uturn.backward", "Discard all changes…") {
                                controller.confirmDiscard(tracked, in: git)
                            }
                            iconButton("plus", "Stage all") {
                                controller.stage(tracked.filter { $0.area != .conflicted }, in: git)
                            }
                        }
                        outline("changes", tracked)
                    }
                    if !untracked.isEmpty {
                        groupHeader("untracked", "Untracked", untracked.count) {
                            iconButton("trash", "Delete all untracked files…") { controller.confirmDiscard(untracked, in: git) }
                            iconButton("plus", "Stage all") { controller.stage(untracked, in: git) }
                        }
                        outline("untracked", untracked)
                    }
                } else {
                    ProgressView().controlSize(.small).padding(.horizontal, 14).padding(.vertical, 6)
                }
            }
        }
    }

    private func header(_ snap: GitStatusSnapshot?, isClean: Bool) -> some View {
        let count = snap?.changes.count ?? git.changedCount
        let ahead = snap?.ahead ?? 0, behind = snap?.behind ?? 0
        // Sync buttons show on hover, while busy, or when there's something to sync.
        let showsSync = hoveringHeader || git.busy != nil || ahead > 0 || behind > 0
        return HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.ui(9, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .frame(width: 10)
                .opacity(isClean ? 0 : 1)
            Text(git.repoRoot?.lastPathComponent ?? folder.name)
                .font(.ui(12, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
            if count > 0 {
                Text("\(count)")
                    .font(.ui(10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .background(Color.primary.opacity(0.1), in: Capsule())
            } else if snap != nil {
                Image(systemName: "checkmark").font(.ui(9, weight: .semibold)).foregroundStyle(.tertiary)
                    .help("No changes")
            }
            Button { controller.showBranchPicker(git) } label: {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch").font(.ui(10))
                    Text(snap?.headLabel ?? git.branch ?? "…").lineLimit(1).truncationMode(.middle)
                    if ahead > 0 { Text("↑\(ahead)").monospacedDigit() }
                    if behind > 0 { Text("↓\(behind)").monospacedDigit() }
                }
                .font(.ui(11))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(snap?.upstream.map { "Switch branch… (tracks \($0))" } ?? "Switch branch… (not published)")
            Spacer(minLength: 4)
            if count > 0 && !isCollapsed && (hoveringHeader || showsSync) {
                iconButton(style == .grouped ? "list.bullet.indent" : "list.bullet",
                           style == .grouped ? "View as tree" : "Group by folder") {
                    styleRaw = (style == .grouped ? ChangeOutline.Style.tree : .grouped).rawValue
                }
                .foregroundStyle(.secondary)
            }
            if showsSync {
                if let busy = git.busy { ProgressView().controlSize(.mini).help(busy) }
                // Commits/push/pull have no timeout: a hung hook or credential prompt must be cancellable.
                if git.canCancelAction {
                    Button("Cancel") { git.cancelAction() }
                        .buttonStyle(.plain)
                        .font(.ui(11))
                        .foregroundStyle(.secondary)
                        .help("Stop the running Git action")
                }
                Group {
                    iconButton("arrow.trianglehead.2.clockwise", "Fetch") { controller.sync(.fetch, git) }
                    iconButton("arrow.down", behind > 0 ? "Pull \(behind) commits" : "Pull") { controller.sync(.pull, git) }
                    iconButton("arrow.up", snap?.upstream == nil ? "Push (sets the upstream)" : ahead > 0 ? "Push \(ahead) commits" : "Push") {
                        controller.sync(.push, git)
                    }
                }
                .foregroundStyle(.secondary)
                .disabled(git.busy != nil)
            }
        }
        .frame(height: max(rowHeight, 24))
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        .onTapGesture { if !isClean { toggle() } }
        .onHover { hoveringHeader = $0 }
        .help(git.repoRoot?.path ?? "")
        .contextMenu {
            Button("Switch branch…") { controller.showBranchPicker(git) }
            Button("Create branch…") { controller.promptCreateBranch(git) }
            Divider()
            Button("Fetch") { controller.sync(.fetch, git) }
            Button("Pull") { controller.sync(.pull, git) }
            Button("Push") { controller.sync(.push, git) }
            Divider()
            Button(style == .grouped ? "View as tree" : "Group by folder") {
                styleRaw = (style == .grouped ? ChangeOutline.Style.tree : .grouped).rawValue
            }
            Divider()
            Button("Amend last commit") { git.amend = true }
            Button("Reveal in Finder") { if let r = git.repoRoot { NSWorkspace.shared.activateFileViewerSelecting([r]) } }
        }
    }

    private func toggleKey(_ key: String) {
        if collapsedKeys.contains(key) { collapsedKeys.remove(key) } else { collapsedKeys.insert(key) }
    }

    private func groupHeader<B: View>(_ key: String, _ title: String, _ count: Int, @ViewBuilder buttons: () -> B) -> some View {
        let isCollapsed = collapsedKeys.contains(key)
        return HStack(spacing: 4) {
            Image(systemName: "chevron.right")
                .font(.ui(8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .frame(width: 10)
            Text(title.uppercased()).font(.ui(10, weight: .semibold)).foregroundStyle(.secondary)
            Text("\(count)").font(.ui(10).monospacedDigit()).foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            buttons().foregroundStyle(.secondary)
        }
        .frame(height: rowHeight)
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onTapGesture { toggleKey(key) }
    }

    /// A section's files, grouped by folder or as a tree.
    @ViewBuilder
    private func outline(_ section: String, _ changes: [GitChange]) -> some View {
        if !collapsedKeys.contains(section) {
            let prefix = section + "|"
            let collapsedFolders = Set(collapsedKeys.lazy.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
            ForEach(ChangeOutline.rows(changes, style: style, collapsed: collapsedFolders)) { r in
                switch r.kind {
                case .file(let c):
                    row(c, depth: r.depth)
                case .folder(let path, let name, let inside):
                    ChangeFolderRow(name: name, path: path, count: inside.count, depth: r.depth,
                                    isCollapsed: collapsedFolders.contains(path), rowHeight: rowHeight,
                                    stage: section == "staged" ? nil : { controller.stage(inside.filter { $0.area != .conflicted }, in: git) },
                                    unstage: section == "staged" ? { controller.unstage(inside, in: git) } : nil,
                                    discard: section == "staged" ? nil : { controller.confirmDiscard(inside, in: git) },
                                    deletes: section == "untracked") { toggleKey(prefix + path) }
                }
            }
        }
    }

    private func row(_ c: GitChange, depth: Int) -> some View {
        let id = (git.repoRoot?.path ?? "") + "|" + c.id
        return ChangeRow(change: c, isSelected: selection == id, rowHeight: rowHeight, depth: depth,
                         stage: c.area == .staged ? nil : { controller.stage([c], in: git) },
                         unstage: c.area == .staged ? { controller.unstage([c], in: git) } : nil,
                         discard: c.area == .unstaged || c.area == .untracked ? { controller.confirmDiscard([c], in: git) } : nil)
            .contentShape(Rectangle())
            .onTapGesture {
                selection = id
                if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { openFile(c) } else { controller.openDiff(c, in: git) }
            }
            .contextMenu {
                Button("Open changes") { controller.openDiff(c, in: git) }.disabled(c.area == .conflicted)
                Button("Open file") { openFile(c) }.disabled(c.code == "D")
                Divider()
                if c.area == .staged {
                    Button("Unstage") { controller.unstage([c], in: git) }
                } else {
                    Button("Stage") { controller.stage([c], in: git) }
                    if c.area != .conflicted {
                        Button(c.area == .untracked ? "Delete file…" : "Discard changes…") { controller.confirmDiscard([c], in: git) }
                    }
                }
                Divider()
                Button("File history") { if let root = git.repoRoot { controller.showFileHistory(root.appendingPathComponent(c.path)) } }
                    .disabled(c.area == .untracked)
                Button("Reveal in Finder") {
                    if let root = git.repoRoot { NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(c.path)]) }
                }
                Button("Copy relative path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(c.path, forType: .string)
                    controller.announce("Path copied")
                }
            }
    }

    private func openFile(_ c: GitChange) {
        guard let root = git.repoRoot, c.code != "D" else { return }
        _ = controller.openFile(root.appendingPathComponent(c.path))
    }
}

func iconButton(_ systemImage: String, _ help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: systemImage).font(.ui(11)).frame(width: 18, height: 18).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
}

/// One changed file: name, folder, status letter; stage/unstage/discard buttons on hover.
private struct ChangeRow: View {
    let change: GitChange
    let isSelected: Bool
    let rowHeight: CGFloat
    let depth: Int
    let stage: (() -> Void)?
    let unstage: (() -> Void)?
    let discard: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.ui(12)).foregroundStyle(.secondary).frame(width: 16)
            // The name stays in the text color; the status letter carries the color.
            Text(change.fileName)
                .lineLimit(1)
                .truncationMode(.middle)
                .strikethrough(change.code == "D", color: .secondary)
                .foregroundStyle(change.code == "D" ? .secondary : .primary)
            Spacer(minLength: 4)
            if hovering {
                if let discard { iconButton(change.area == .untracked ? "trash" : "arrow.uturn.backward",
                                            change.area == .untracked ? "Delete file…" : "Discard changes…", action: discard) }
                if let stage { iconButton("plus", "Stage", action: stage) }
                if let unstage { iconButton("minus", "Unstage", action: unstage) }
            }
            Text(letter)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .frame(width: 12)
        }
        .frame(height: rowHeight)
        .padding(.leading, ChangeFolderRow.indent(depth) + 15)
        .padding(.trailing, 8)
        .background(isSelected ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .padding(.horizontal, 4)
        .onHover { hovering = $0 }
        .help(change.originalPath.map { "\($0) → \(change.path)" } ?? change.path)
    }

    private var letter: String {
        switch change.area {
        case .untracked: "U"
        case .conflicted: "!"
        default: String(change.code)
        }
    }

    private var color: Color {
        switch change.area {
        case .conflicted: .pink
        case .untracked: .green
        default:
            switch change.code {
            case "A", "C": .green
            case "D": .red
            case "R", "M", "T": .orange
            default: .primary
            }
        }
    }

    private var icon: String {
        switch (change.fileName as NSString).pathExtension.lowercased() {
        case "swift": "swift"
        case "md", "markdown", "txt": "doc.plaintext"
        case "json", "yaml", "yml", "toml", "plist": "curlybraces"
        case "png", "jpg", "jpeg", "gif", "svg", "webp": "photo"
        case "sh", "zsh", "bash": "terminal"
        default: "doc.text"
        }
    }
}

/// A folder in a Changes section: chevron, name, file count; stage/unstage/discard on hover.
private struct ChangeFolderRow: View {
    let name: String
    let path: String
    let count: Int
    let depth: Int
    let isCollapsed: Bool
    let rowHeight: CGFloat
    let stage: (() -> Void)?
    let unstage: (() -> Void)?
    let discard: (() -> Void)?
    /// Discarding deletes the files (untracked).
    let deletes: Bool
    let toggle: () -> Void
    @State private var hovering = false

    static func indent(_ depth: Int) -> CGFloat { 10 + CGFloat(depth) * 14 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.ui(8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .frame(width: 10)
            Image(systemName: isCollapsed ? "folder" : "folder.fill").font(.ui(11)).foregroundStyle(.secondary).frame(width: 16)
            Text(name)
                .font(.ui(12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(count)").font(.ui(10).monospacedDigit()).foregroundStyle(.tertiary)
            Spacer(minLength: 4)
            if hovering {
                Group {
                    if let discard { iconButton(deletes ? "trash" : "arrow.uturn.backward",
                                                deletes ? "Delete files in \(name)…" : "Discard changes in \(name)…", action: discard) }
                    if let stage { iconButton("plus", "Stage \(name)", action: stage) }
                    if let unstage { iconButton("minus", "Unstage \(name)", action: unstage) }
                }
                .foregroundStyle(.secondary)
            }
        }
        .frame(height: rowHeight)
        .padding(.leading, Self.indent(depth))
        .padding(.trailing, 8 + 12 + 5)   // lines the buttons up with the file rows' status letters
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .onHover { hovering = $0 }
        .help(path)
    }
}

/// The commit message box: ⌘↩ commits, Amend toggle, subject length hint.
private struct CommitBox: View {
    @Bindable var git: GitCoordinator
    let canCommit: Bool
    let branch: String?
    /// Staged files when the commit starts, for the success status.
    let stagedCount: Int
    let onCommitted: @MainActor (String) -> Void
    @FocusState private var focused: Bool
    /// Set synchronously when a commit starts: `git.busy` is only set once the async commit runs,
    /// so a quick second ⌘↩ would otherwise start a second commit.
    @State private var committing = false

    /// Subject lines over this many characters get a hint (the 50/72 convention).
    static let subjectLimit = 50

    var body: some View {
        let subject = git.commitMessage.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let blank = git.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $git.commitMessage)
                    .font(.ui(12))
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .frame(minHeight: 38, maxHeight: 120)
                    .fixedSize(horizontal: false, vertical: true)
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.contains(.command) else { return .ignored }
                        commit()
                        return .handled
                    }
                if git.commitMessage.isEmpty {
                    Text(branch.map { "Message (⌘↩ to commit on \($0))" } ?? "Message (⌘↩ to commit)")
                        .font(.ui(12)).foregroundStyle(.tertiary)
                        .padding(.leading, 5).padding(.top, 0)
                        .allowsHitTesting(false)
                }
            }
            .padding(6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08)))
            HStack(spacing: 8) {
                Toggle("Amend", isOn: $git.amend)
                    .toggleStyle(.checkbox)
                    .font(.ui(11))
                    .help("Replace the last commit with the staged changes and this message")
                if subject.count > Self.subjectLimit {
                    Text("\(subject.count)").font(.ui(10).monospacedDigit()).foregroundStyle(.orange)
                        .help("Subject lines read best at \(Self.subjectLimit) characters or fewer; wrap the body at 72.")
                }
                Spacer(minLength: 0)
                let enabled = canCommit && !blank && git.busy == nil && !committing
                Group {
                    // A disabled prominent button still reads as active: use a plain one until it can commit.
                    if enabled {
                        Button(git.amend ? "Amend" : "Commit") { commit() }.buttonStyle(.borderedProminent)
                    } else {
                        Button(git.amend ? "Amend" : "Commit") {}.buttonStyle(.bordered).disabled(true)
                    }
                }
                .controlSize(.small)
                .help(canCommit ? (blank ? "Write a commit message" : "Commit (⌘↩)") : "Stage changes to commit them")
            }
        }
    }

    private func commit() {
        guard !committing, git.busy == nil else { return }
        guard canCommit else { git.lastError = "Nothing is staged. Stage changes to commit them."; return }
        committing = true
        let done = git.amend ? "Amended last commit" : "Committed \(stagedCount) \(stagedCount == 1 ? "file" : "files")"
        Task {
            if await git.commit() { onCommitted(done) }
            committing = false
        }
    }
}
