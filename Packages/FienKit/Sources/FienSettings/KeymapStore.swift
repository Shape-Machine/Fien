import Foundation
import Observation

/// Owns the user keymap file (a JSONC array of `Keybinding`s), layers it over the app's defaults
/// and reloads on external edits.
@MainActor @Observable
public final class KeymapStore {
    public private(set) var resolver: KeymapResolver
    public private(set) var userBindings: [Keybinding] = []
    /// Last parse/IO error; the previous good user bindings stay active meanwhile.
    public var loadError: String?
    public let fileURL: URL
    public var defaults: [Keybinding] {
        didSet { resolver = KeymapResolver(defaults: defaults, user: userBindings) }
    }

    public static let userFileTemplate = #"""
    // Fien key bindings. An entry here replaces the command's default shortcuts; list a
    // default too if you want to keep it. In a terminal, only keys with cmd reach Fien (plus
    // ctrl+tab and ctrl+`); add "when": "terminalFocus" to an entry to claim another key there.
    //   { "keys": "cmd+shift+d", "command": "duplicate_line" },
    //   { "keys": "cmd+k cmd+u", "command": "upper_case", "when": "editorFocus" },
    //   { "keys": "cmd+d", "command": "-find_under_expand" }   // remove a default binding
    [
    ]

    """#

    @ObservationIgnored private let watcher: FileWatcher

    public init(fileURL: URL = FienPaths.keymapFile, defaults: [Keybinding]) {
        self.fileURL = fileURL
        self.defaults = defaults
        self.resolver = KeymapResolver(defaults: defaults, user: [])
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            try? Data(Self.userFileTemplate.utf8).write(to: fileURL, options: .atomic)
        }
        let box = WeakBox()
        watcher = FileWatcher(url: fileURL) { box.fire() }
        box.action = { [weak self] in self?.reload() }
        reload()
    }

    deinit { watcher.stop() }

    public func reload() {
        do {
            let data = try Data(contentsOf: fileURL)
            let user = try Keybinding.parseList(data)
            if user != userBindings {
                userBindings = user
                resolver = KeymapResolver(defaults: defaults, user: user)
            }
            let invalid = resolver.invalidBindings.filter { user.contains($0) }
            loadError = invalid.isEmpty ? nil : "keymap.json: invalid keys " + invalid.map { "\"\($0.keys)\"" }.joined(separator: ", ")
        } catch let e as JSONCError {
            loadError = "keymap.json: \(e.message)"
        } catch {
            loadError = "keymap.json: \(error.localizedDescription)"
        }
    }

    /// The shortcut a command answers to, as menus show it (`"⇧⌘P"`), or nil when it has none.
    public func shortcut(for command: String) -> String? {
        resolver.bindings(forCommand: command).first?.displayString
    }

    /// "No folder open", with the open shortcut when there is one.
    public var noFolderMessage: String {
        shortcut(for: "open").map { "No folder open. Open one (\($0))" } ?? "No folder open"
    }

    /// A tooltip naming a command's shortcut, `"Toggle sidebar (⌘K ⌘B)"`, or just the label.
    public func help(_ label: String, _ command: String) -> String {
        shortcut(for: command).map { "\(label) (\($0))" } ?? label
    }
}
