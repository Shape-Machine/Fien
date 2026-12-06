import AppKit
import WebKit
import Observation
import FienIPC
import FienLSP
import FienPrefsUI
import FienSettings
import FienTheme
import FienThemeStore
import FienWorkspace

/// Process-wide state: settings, keymap, themes, windows, session/hot exit and the CLI socket.
@MainActor
@Observable
public final class AppController: NSObject, NSApplicationDelegate {
    public static let shared = AppController()

    public let settings: SettingsStore
    public let keymap: KeymapStore
    public let themes = ThemeLibrary()
    /// Theme catalog and installer (Settings ▸ Themes and "Theme: Browse Themes").
    @ObservationIgnored public lazy var themeStore = ThemeStore(library: themes)
    /// A theme shown on every window without being saved (Themes page / palette preview).
    @ObservationIgnored private var previewTheme: Theme?
    public let servers = ServerManager()
    public let commands = CommandRegistry()
    public private(set) var theme: Theme = ThemeLibrary.builtInDark
    public private(set) var windows: [WorkspaceWindowController] = []
    @ObservationIgnored let sessions = SessionStore()
    @ObservationIgnored private var ipc: IPCServer?
    /// Settings page state, shared by every window's Settings tab.
    @ObservationIgnored lazy var preferences: PreferencesController = PreferencesController(
        settings: settings, keymap: keymap, themeStore: themeStore, servers: servers,
        onOpenFile: { [weak self] url in self?.open(urls: [url], newWindow: false) },
        onThemesChanged: { [weak self] in self?.updateTheme() },
        onPreviewTheme: { [weak self] t in self?.setPreviewTheme(t) },
        onRestartServers: { [weak self] in
            guard let self else { return }
            for w in self.windows { w.workspace.lsp.applyOverrides(); Task { await w.workspace.lsp.restartAll() } }
        })
    @ObservationIgnored private var appearanceObserver: NSKeyValueObservation?
    @ObservationIgnored private var didRestore = false
    @ObservationIgnored private var pendingOpenURLs: [URL] = []
    @ObservationIgnored private var isTerminating = false
    @ObservationIgnored var recentFolders: [String] = []
    @ObservationIgnored var closedTabs: [URL] = []

    override init() {
        settings = SettingsStore()
        keymap = KeymapStore(defaults: DefaultKeymap.bindings)
        super.init()
    }

    /// Entry point used by the app target's main.swift.
    public static func runApplication() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = AppController.shared
        app.run()
    }

    // MARK: NSApplicationDelegate

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Commands.registerAll(in: commands)
        applyInterfaceFont()
        updateTheme()
        appearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.new]) { _, _ in
            Task { @MainActor in AppController.shared.updateTheme() }
        }
        observeSettings()
        observeKeymap()
        NSApp.mainMenu = MainMenu.build(commands: commands, keymap: keymap)
        restoreOrCreateWindows()
        startIPC()
        NSApp.activate()
        #if DEBUG
        runDebugCommands()
        #endif
    }

    #if DEBUG
    /// Debug aid: FIEN_DEBUG_COMMANDS="cmd1;cmd2" runs palette commands in the first window after launch,
    /// one per second, so UI states can be checked without synthetic key events.
    private func runDebugCommands() {
        guard let spec = ProcessInfo.processInfo.environment["FIEN_DEBUG_COMMANDS"], !spec.isEmpty else { return }
        let ids = spec.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }
        Task { @MainActor in
            for id in ids {
                try? await Task.sleep(for: .seconds(1))
                guard let w = windows.first else { return }
                if id.hasPrefix("palette_move:") {
                    w.palette.move(Int(id.dropFirst("palette_move:".count)) ?? 1)
                    continue
                }
                if id.hasPrefix("prefs_tab:"), let tab = PreferencesTab(rawValue: String(id.dropFirst("prefs_tab:".count))) {
                    // Times switching the Settings page until the window has laid out and drawn.
                    let start = CFAbsoluteTimeGetCurrent()
                    showPreferences(tab: tab)
                    w.window?.contentView?.layoutSubtreeIfNeeded()
                    w.window?.displayIfNeeded()
                    let sync = (CFAbsoluteTimeGetCurrent() - start) * 1000
                    DispatchQueue.main.async {
                        w.window?.displayIfNeeded()
                        let total = (CFAbsoluteTimeGetCurrent() - start) * 1000
                        FileHandle.standardError.write("DUMP prefs_tab \(tab.rawValue) sync=\(Int(sync))ms total=\(Int(total))ms\n".data(using: .utf8)!)
                    }
                    continue
                }
                if id.hasPrefix("open:") {
                    _ = w.openFile(URL(fileURLWithPath: String(id.dropFirst("open:".count))))
                    continue
                }
                if id.hasPrefix("git_diff:"), let git = w.gitFolders.first?.git, let root = git.repoRoot {
                    // git_diff:<path>[:staged]
                    let parts = id.dropFirst("git_diff:".count).split(separator: ":")
                    let mode: DiffSpec.Mode = parts.count > 1 && parts[1] == "staged" ? .staged : .unstaged
                    w.workspace.openDiffTab(DiffSpec(repoRoot: root, path: String(parts.first ?? ""), mode: mode))
                    continue
                }
                if id.hasPrefix("palette_query:") {
                    w.palette.query = String(id.dropFirst("palette_query:".count))
                    let titles = w.palette.results.map(\.item.title)
                    FileHandle.standardError.write("DUMP palette(\(w.palette.query))=\(titles.prefix(10))\n".data(using: .utf8)!)
                    continue
                }
                if id == "debug_dump" { FileHandle.standardError.write("DUMP tabs=\(w.workspace.groups.map { $0.tabs.map { "\($0.displayName)[\($0.kind)]" } }) active=\(w.workspace.activeDocument?.displayName ?? "-") sessions=\(w.terminalSessions.count)\n".data(using: .utf8)!); for t in w.terminals { FileHandle.standardError.write("DUMP term=\(t.bufferText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))\n".data(using: .utf8)!) }; FileHandle.standardError.write("DUMP occlusionVisible=\(w.window?.occlusionState.contains(.visible) ?? false) key=\(w.window?.isKeyWindow ?? false) active=\(NSApp.isActive) firstResponder=\(w.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")\n".data(using: .utf8)!); debugDump(w.window?.contentView, depth: 0); continue }
                _ = commands.run(id, window: w)
            }
        }
    }

    private func debugDump(_ v: NSView?, depth: Int) {
        guard let v, depth < 60 else { return }
        let name = String(describing: type(of: v))
        if name.contains("WKWebView") || name.contains("Terminal") || name.contains("EditorContainer") {
            FileHandle.standardError.write("DUMP \(depth) \(name) frame=\(v.convert(v.bounds, to: nil)) hidden=\(v.isHiddenOrHasHiddenAncestor) alpha=\(v.alphaValue)\n".data(using: .utf8)!)
            let dir = ProcessInfo.processInfo.environment["FIEN_DEBUG_DIR"] ?? NSTemporaryDirectory()
            if let wk = v as? WKWebView {
                wk.takeSnapshot(with: nil) { img, _ in
                    if let img, let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                        try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/web.png"))
                    }
                }
                wk.evaluateJavaScript("document.body ? document.body.innerText.length + ' ' + getComputedStyle(document.body).color : 'nobody'") { r, e in
                    FileHandle.standardError.write("DUMP js=\(String(describing: r)) err=\(String(describing: e))\n".data(using: .utf8)!)
                }
            }
        }
        for s in v.subviews { debugDump(s, depth: depth + 1) }
    }
    #endif

    public func application(_ application: NSApplication, open urls: [URL]) {
        if !didRestore { pendingOpenURLs += urls; return }
        open(urls: urls, newWindow: false)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { newWindow(root: nil) }
        return true
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let hotExit = settings.settings.hotExit
        if !WorkspaceWindowController.confirmTerminateRunningJobs(windows.flatMap(\.terminals)) {
            return .terminateCancel
        }
        if !hotExit {
            for w in windows where !w.confirmCloseDirtyDocuments(w.workspace.dirtyDocuments) { return .terminateCancel }
        }
        isTerminating = true
        saveSessionNow()
        if hotExit {
            // Hot exit can't keep edits it couldn't back up (large mapped files, failed writes).
            for w in windows {
                let unbacked = sessions.documentsWithoutBackup(w.workspace.dirtyDocuments)
                if !unbacked.isEmpty, !w.confirmCloseDirtyDocuments(unbacked) {
                    isTerminating = false
                    return .terminateCancel
                }
            }
            // The prompts may have saved or discarded documents: record the final state.
            saveSessionNow()
        }
        ipc?.stop()
        let ws = windows.map(\.workspace)
        Task {
            for w in ws { await w.shutdown() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Windows

    @discardableResult
    public func newWindow(root: URL?) -> WorkspaceWindowController {
        let ws = Workspace(rootURL: root, settingsStore: settings)
        let wc = WorkspaceWindowController(workspace: ws, app: self)
        register(wc)
        wc.showWindow(nil)
        if let r = root { noteRecent(folder: r) }
        return wc
    }

    func register(_ wc: WorkspaceWindowController) {
        wc.window?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        windows.append(wc)
        wc.workspace.lsp.applyOverrides()
        wc.workspace.onContentChanged = { [weak self] in self?.scheduleSessionSave() }
    }

    func windowClosed(_ wc: WorkspaceWindowController) {
        windows.removeAll { $0 === wc }
        if !isTerminating { scheduleSessionSave() }
    }

    var activeWindow: WorkspaceWindowController? {
        (NSApp.keyWindow?.windowController as? WorkspaceWindowController)
            ?? (NSApp.mainWindow?.windowController as? WorkspaceWindowController)
            ?? windows.last
    }

    /// Opens files/folders: folders become windows (or reuse one already showing them), files go to the active window.
    public func open(urls: [URL], newWindow forceNew: Bool, line: Int? = nil, column: Int? = nil) {
        var fileURLs: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                if let existing = windows.first(where: { $0.workspace.folderURLs.contains(u.standardizedFileURL) }) {
                    existing.window?.makeKeyAndOrderFront(nil)
                } else if !forceNew, let w = activeWindow, w.workspace.rootURL == nil, w.workspace.dirtyDocuments.isEmpty,
                          w.workspace.allDocuments.allSatisfy({ $0.url == nil }) {
                    w.workspace.setRoot(u)
                    // Only drop pristine untitled text tabs. Terminal (and settings/diff) tabs also have
                    // no URL and an empty buffer, but closing them here would orphan running shells.
                    for d in w.workspace.allDocuments where d.kind == .text && d.editor.buffer.length == 0 { w.workspace.close(d, force: true) }
                    w.pruneEditorViews()
                    noteRecent(folder: u)
                } else {
                    newWindow(root: u)
                }
            } else {
                fileURLs.append(u)
            }
        }
        guard !fileURLs.isEmpty else { return }
        let target: WorkspaceWindowController = {
            if forceNew { return newWindow(root: nil) }
            // Prefer a window whose folder contains the file.
            if let w = windows.first(where: { $0.workspace.folder(containing: fileURLs[0]) != nil }) { return w }
            return activeWindow ?? newWindow(root: nil)
        }()
        for u in fileURLs { target.openFile(u, line: line, column: column) }
        target.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func noteRecent(folder: URL) {
        recentFolders.removeAll { $0 == folder.path }
        recentFolders.insert(folder.path, at: 0)
        if recentFolders.count > 20 { recentFolders.removeLast() }
        NSDocumentController.shared.noteNewRecentDocumentURL(folder)
    }

    // MARK: Themes

    func applyInterfaceFont() {
        let s = settings.settings
        InterfaceFont.shared.update(family: s.uiFontFamily, size: s.uiFontSize)
    }

    /// Shows `t` everywhere without saving it; nil goes back to the configured theme.
    func setPreviewTheme(_ t: Theme?) {
        previewTheme = t
        updateTheme()
    }

    func updateTheme() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let s = settings.settings
        let name = dark ? s.themeDark : s.themeLight
        let t = previewTheme ?? themes.theme(named: name) ?? (dark ? ThemeLibrary.builtInDark : ThemeLibrary.builtInLight)
        // Settings changes that don't touch the theme (most of them) must not re-lay-out every editor.
        guard !t.isSameInstance(as: theme) else { return }
        theme = t
        for w in windows { w.themeChanged() }
    }

    private func observeSettings() {
        withObservationTracking {
            _ = settings.settings
        } onChange: {
            Task { @MainActor in
                let app = AppController.shared
                app.updateTheme()
                app.applyInterfaceFont()
                for w in app.windows { w.settingsChanged() }
                app.observeSettings()
            }
        }
    }

    private func observeKeymap() {
        withObservationTracking {
            _ = keymap.userBindings
        } onChange: {
            Task { @MainActor in
                let app = AppController.shared
                NSApp.mainMenu = MainMenu.build(commands: app.commands, keymap: app.keymap)
                app.observeKeymap()
            }
        }
    }

    // MARK: Preferences

    /// Opens Settings as a tab in the active window (⌘W closes it like any tab).
    func showPreferences(tab: PreferencesTab? = nil) {
        let w = activeWindow ?? newWindow(root: nil)
        preferences.select(tab)
        w.workspace.openSettingsTab()
        w.activeEditorChanged()
        w.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: Session & hot exit

    private func restoreOrCreateWindows() {
        defer {
            didRestore = true
            if !pendingOpenURLs.isEmpty { open(urls: pendingOpenURLs, newWindow: false); pendingOpenURLs = [] }
            if windows.isEmpty { newWindow(root: nil) }
        }
        let s = settings.settings
        guard s.restoreSession || s.hotExit, let state = sessions.load() else { return }
        recentFolders = state.recentFolders
        for w in state.windows {
            let ws = sessions.restore(w, settingsStore: settings)
            if ws.allDocuments.isEmpty && ws.rootURL == nil { continue }
            let wc = WorkspaceWindowController(workspace: ws, app: self)
            wc.sidebarVisibleInitial = w.sidebarVisible ?? true
            if let f = w.frame { wc.window?.setFrame(from: f) }
            register(wc)
            wc.showWindow(nil)
        }
    }

    func scheduleSessionSave() {
        sessions.scheduleSave { [weak self] in
            guard let self else { return (SessionState(), []) }
            return (self.captureSession(), self.windows.flatMap { $0.workspace.allDocuments })
        }
    }

    func saveSessionNow() {
        sessions.save(captureSession(), documents: windows.flatMap { $0.workspace.allDocuments }, hotExit: settings.settings.hotExit)
    }

    private func captureSession() -> SessionState {
        var st = SessionState()
        let hot = settings.settings.hotExit
        st.windows = windows.map { w in
            SessionStore.capture(w.workspace, hotExit: hot, frame: w.window?.frameDescriptor,
                                 sidebarVisible: w.ui.sidebarVisible, panelVisible: w.ui.panel != nil)
        }
        st.recentFolders = recentFolders
        return st
    }

    // MARK: CLI socket

    private func startIPC(attempt: Int = 0) {
        let server = IPCServer { request, reply in
            AppController.shared.handle(request, reply: reply)
        }
        do {
            try server.start()
            ipc = server
        } catch {
            // A previous instance may still be tearing down (e.g. after a crash); retry briefly.
            if attempt < 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.startIPC(attempt: attempt + 1) }
            } else {
                NSLog("Fien: IPC server failed: \(error)")
            }
        }
    }

    private func handle(_ req: FienIPC.OpenRequest, reply: @escaping @Sendable (FienIPC.Response) -> Void) {
        NSApp.activate()
        if req.paths.isEmpty && req.stdinText == nil {
            if req.newWindow || windows.isEmpty { newWindow(root: nil) } else { activeWindow?.window?.makeKeyAndOrderFront(nil) }
            reply(FienIPC.Response(id: req.id, ok: true, message: nil))
            return
        }
        var target: WorkspaceWindowController? = req.newWindow ? nil : activeWindow
        var opened: [UUID] = []
        for spec in req.paths {
            let url = URL(fileURLWithPath: spec.path)
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if exists && isDir.boolValue {
                if req.addToWindow, let t = target { t.addFolder(url) }
                else { open(urls: [url], newWindow: req.newWindow); target = activeWindow }
                continue
            }
            if target == nil { target = newWindow(root: nil) }
            guard let t = target else { continue }
            if let doc = t.openFile(url, line: spec.line, column: spec.column, createIfMissing: true) { opened.append(doc.id) }
        }
        if let text = req.stdinText {
            if target == nil { target = newWindow(root: nil) }
            if let t = target {
                let d = t.workspace.newUntitled(text: text)
                opened.append(d.id)
            }
        }
        target?.window?.makeKeyAndOrderFront(nil)
        if req.wait, let t = target, !opened.isEmpty {
            t.waitForClose(documents: Set(opened)) { reply(FienIPC.Response(id: req.id, ok: true, message: nil)) }
        } else {
            reply(FienIPC.Response(id: req.id, ok: true, message: nil))
        }
    }

    // MARK: CLI install

    func installCommandLineTool() {
        let src = Bundle.main.bundleURL.appendingPathComponent("Contents/SharedSupport/bin/fien")
        let candidates = ["/usr/local/bin", (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin")]
        var lastError = ""
        for dir in candidates {
            let dest = URL(fileURLWithPath: dir).appendingPathComponent("fien")
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) || (try? dest.checkResourceIsReachable()) == false {
                    try? FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.createSymbolicLink(at: dest, withDestinationURL: src)
                alert("Installed “fien”", "Linked \(dest.path) → \(src.path).\(dir.contains(".local") ? "\nMake sure ~/.local/bin is on your PATH." : "")")
                return
            } catch { lastError = error.localizedDescription }
        }
        alert("Could not install “fien”", "\(lastError)\n\nRun manually:\nsudo ln -sf \"\(src.path)\" /usr/local/bin/fien")
    }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
