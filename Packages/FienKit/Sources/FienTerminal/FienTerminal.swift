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

    public init(shell: String = "", workingDirectory: URL?, fontSize: CGFloat = 12) {
        let sh = shell.isEmpty ? (ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") : shell
        self.shell = sh
        self.cwd = workingDirectory
        self.title = (sh as NSString).lastPathComponent
        view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 240))
        super.init()
        view.processDelegate = self
        view.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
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

    public func setFontSize(_ size: CGFloat) {
        view.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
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

    public func terminate() {
        if isRunning { view.terminate() }
        isRunning = false
    }

    // MARK: LocalProcessTerminalViewDelegate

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
