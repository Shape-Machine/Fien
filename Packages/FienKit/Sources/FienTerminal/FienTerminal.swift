import AppKit
import SwiftTerm

/// A shell session in the built-in terminal panel.
@MainActor
public final class TerminalSession: NSObject, LocalProcessTerminalViewDelegate, Identifiable {
    public let id = UUID()
    public let view: LocalProcessTerminalView
    public private(set) var title: String
    public private(set) var isRunning = false
    public var onTitleChange: ((String) -> Void)?
    public var onExit: ((Int32?) -> Void)?
    private let shell: String
    private let cwd: URL?

    public init(shell: String = "", workingDirectory: URL?, fontFamily: String = "", fontSize: CGFloat = 12) {
        let sh = shell.isEmpty ? (ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") : shell
        self.shell = sh
        self.cwd = workingDirectory
        self.title = (sh as NSString).lastPathComponent
        view = FienTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 240))
        super.init()
        view.processDelegate = self
        view.font = Self.font(family: fontFamily, size: fontSize)
        view.optionAsMetaKey = true
    }

    /// Starts the login shell once (idempotent).
    public func start() {
        guard !isRunning else { return }
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Fien"
        env.removeValue(forKey: "NSZombieEnabled")
        let envList = env.map { "\($0.key)=\($0.value)" }
        let exec = "-" + (shell as NSString).lastPathComponent   // login shell
        view.startProcess(executable: shell, args: [], environment: envList, execName: exec, currentDirectory: cwd?.path)
        isRunning = true
    }

    public func applyColors(foreground: NSColor, background: NSColor, caret: NSColor, selection: NSColor) {
        view.nativeForegroundColor = foreground
        view.nativeBackgroundColor = background
        view.caretColor = caret
        view.selectedTextBackgroundColor = selection
    }

    /// The font for a family's PostScript name: "" or an unknown name gives the system monospaced font.
    public static func font(family: String, size: CGFloat) -> NSFont {
        (family.isEmpty ? nil : NSFont(name: family, size: size)) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// Changes the font, if it differs (setting it redraws and reflows the terminal).
    public func setFont(family: String, size: CGFloat) {
        let f = Self.font(family: family, size: size)
        if view.font.fontName != f.fontName || view.font.pointSize != f.pointSize { view.font = f }
    }

    /// Types text into the shell (e.g. "Run file" commands).
    public func send(_ text: String) {
        view.send(txt: text)
    }

    /// Plain text of the active screen buffer (used by tests and debugging).
    public var bufferText: String {
        view.selectAll()
        defer { view.selectNone() }
        return view.getSelection() ?? ""
    }

    /// True while a program other than the shell itself owns the terminal (e.g. a build, a
    /// server, an editor): the pty's foreground process group differs from the shell's.
    public var hasForegroundJob: Bool {
        guard isRunning, let process = view.process else { return false }
        return Self.hasForegroundJob(ptyFD: process.childfd, shellPid: process.shellPid)
    }

    /// `tcgetpgrp` on the pty primary vs the shell pid (an interactive shell leads its own
    /// process group; a job it runs in the foreground gets a new one).
    nonisolated static func hasForegroundJob(ptyFD: Int32, shellPid: pid_t) -> Bool {
        guard ptyFD >= 0, shellPid > 0 else { return false }
        let group = tcgetpgrp(ptyFD)
        return group > 0 && group != shellPid
    }

    public func terminate() {
        holding = false
        if isRunning { view.terminate() }
        isRunning = false
    }

    /// True after the shell exited while its tab stays open (a pinned tab). Return starts a new shell.
    public private(set) var holding = false {
        didSet { (view as? FienTerminalView)?.onReturnWhileHeld = holding ? { [weak self] in self?.restart() } : nil }
    }

    /// Keeps the session after its shell exited: says so in the terminal and waits for Return.
    public func holdAfterExit(status: Int32?) {
        guard !isRunning else { return }
        holding = true
        view.feed(text: "\r\n\u{1b}[2m" + Self.exitMessage(status: status) + "\u{1b}[0m\r\n")
    }

    /// The line shown when a held shell exits.
    nonisolated static func exitMessage(status: Int32?) -> String {
        if let status, status != 0 { return "Shell exited with status \(status). Press Return to restart." }
        return "Shell exited. Press Return to restart."
    }

    /// Starts a new shell in a held session, once the old process has fully wound down.
    public func restart() {
        guard holding, let p = view.process, !p.running, !p.windingDown else { return }
        holding = false
        view.feed(text: "\r\n")
        start()
    }

    // MARK: LocalProcessTerminalViewDelegate

    // OSC 5522 (Kitty clipboard): no services, every permission request denied.
    nonisolated public func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    nonisolated public func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }

    nonisolated public func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    nonisolated public func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        Task { @MainActor in
            self.title = title.isEmpty ? (self.shell as NSString).lastPathComponent : title
            self.onTitleChange?(self.title)
        }
    }

    nonisolated public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated public func processTerminated(source: TerminalView, exitCode: Int32?) {
        Task { @MainActor in
            self.isRunning = false
            self.onExit?(exitCode)
        }
    }

    nonisolated public func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        Task { @MainActor in
            self.isRunning = false
            self.onExit?(nil)
        }
    }
}

// MARK: - Clipboard guard

/// `LocalProcessTerminalView` answers OSC 52 by handing the general pasteboard to any program
/// that writes `ESC ] 52 ; c ; ?` (the reply is typed back into the pty, so `cat`-ing a file or
/// an SSH session can steal it) and lets output overwrite the clipboard silently. Its
/// `clipboardRead`/`clipboardCopy` aren't `open`, so this view installs a delegate proxy that
/// forwards everything to the `LocalProcessTerminalView` implementation except those two,
/// which are refused. (Copy/paste by the user goes through the view's own menu actions, not
/// these hooks, and is unaffected.)
final class FienTerminalView: LocalProcessTerminalView {
    private var clipboardGuard: ClipboardGuardDelegate?

    override init(frame: CGRect) {
        super.init(frame: frame)
        installClipboardGuard()
    }

    override init(frame: CGRect, font: NSFont? = nil, options: TerminalOptions) {
        super.init(frame: frame, font: font, options: options)
        installClipboardGuard()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installClipboardGuard()
    }

    /// Set while the shell has exited and the session waits: input goes nowhere, and Return calls it.
    var onReturnWhileHeld: (() -> Void)?

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let held = onReturnWhileHeld {
            if data.contains(13) { held() }
            return
        }
        super.send(source: source, data: data)
    }

    private func installClipboardGuard() {
        let proxy = ClipboardGuardDelegate(target: self)
        clipboardGuard = proxy           // terminalDelegate is weak
        terminalDelegate = proxy
    }
}

/// Forwards `TerminalViewDelegate` calls to the `LocalProcessTerminalView`, refusing OSC 52.
@MainActor
final class ClipboardGuardDelegate: TerminalViewDelegate {
    private(set) weak var target: LocalProcessTerminalView?

    init(target: LocalProcessTerminalView) { self.target = target }

    // Refused: terminal output may neither read nor write the system clipboard.
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func clipboardCopy(source: TerminalView, content: Data) {}

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        target?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) {
        target?.setTerminalTitle(source: source, title: title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        target?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        target?.send(source: source, data: data)
    }
    func scrolled(source: TerminalView, position: Double) {
        target?.scrolled(source: source, position: position)
    }
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        target?.requestOpenLink(source: source, request: request)
    }
    func bell(source: TerminalView) {
        target?.playDefaultBell()
    }
    func bell(source: TerminalView, style: BellStyle) {
        target?.bell(source: source, style: style)
    }
    // OSC 5522: forwarded, so the session's policy (no capabilities, deny) applies.
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities {
        target?.kittyClipboardCapabilities(source: source) ?? []
    }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? {
        target?.kittyClipboardAvailableMimeTypes(source: source, location: location)
    }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? {
        target?.kittyClipboardRead(source: source, location: location, mimeType: mimeType)
    }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult {
        target?.kittyClipboardWrite(source: source, location: location, content: content) ?? .unsupported
    }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult {
        target?.kittyClipboardRequestPermission(source: source, request: request) ?? .deny
    }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
        target?.rangeChanged(source: source, startY: startY, endY: endY)
    }
    func programStatusChanged(source: TerminalView, records: [TerminalProgramStatus]) {
        target?.programStatusChanged(source: source, records: records)
    }
    func selectionFinished(source: TerminalView) {
        target?.selectionFinished(source: source)
    }
    func progressReport(source: TerminalView, report: Terminal.ProgressReport) {
        target?.progressReport(source: source, report: report)
    }
    func notification(source: TerminalView, title: String, body: String) {
        target?.notification(source: source, title: title, body: body)
    }
}
