import AppKit
import Foundation
import Observation
import FienBuffer
import FienEditor
import FienEditorView
import FienSettings
import FienSyntax

/// An open text document: file identity, encoding, editor state, syntax and decorations.
@MainActor
@Observable
public final class Document: Identifiable {
    /// What a tab shows: a text file, or a built-in page such as Settings.
    public enum Kind: Sendable { case text, settings, terminal, diff }

    public let id: UUID
    public internal(set) var kind: Kind = .text
    /// What a `.diff` tab compares.
    public internal(set) var diff: DiffSpec?
    public private(set) var url: URL?
    public var untitledName: String
    public let editor: Editor
    public private(set) var language: Language
    public var encoding: TextEncoding
    public var lineEnding: LineEnding
    public private(set) var isMapped: Bool
    public private(set) var isLargeFile: Bool
    public private(set) var looksBinary: Bool
    /// Bumped on every edit/save so SwiftUI can observe dirty state and titles.
    public private(set) var revision: Int = 0
    public private(set) var isDirty: Bool = false
    public var fileModificationDate: Date?
    /// Identity of the file on disk when it was last loaded or saved (see `DiskStamp`).
    @ObservationIgnored public private(set) var diskStamp: DiskStamp?
    public var fileSize: Int = 0
    @ObservationIgnored public private(set) var highlighter: SyntaxHighlighter?
    public var diagnostics: [DiagnosticMark] = []
    public var gutterMarks: [GutterMark] = []
    /// Last known scroll position (top line) for session restore.
    @ObservationIgnored public var topLine: Int = 0
    /// The folds `fold_on_open` applied when the file opened. If the folds are still exactly
    /// these when the file closes, nothing is remembered (the rule will produce them again).
    @ObservationIgnored public var autoAppliedFolds: [Fold] = []
    @ObservationIgnored public var lspVersion: Int = 0
    /// True while the document has unsaved changes recovered from hot exit.
    public var restoredFromHotExit = false
    @ObservationIgnored var observer: UUID?
    /// The `file_associations` the language was detected with.
    @ObservationIgnored var fileAssociations: FileAssociations
    @ObservationIgnored public var onChange: ((EditorChange) -> Void)?

    public init(id: UUID = UUID(), url: URL?, untitledName: String = "Untitled", loaded: LoadedText, settings: Settings) {
        self.id = id
        self.url = url
        self.untitledName = untitledName
        self.fileAssociations = settings.fileAssociations
        let lang = url.map { Document.detectLanguage(path: $0.path, buffer: loaded.buffer, associations: settings.fileAssociations) } ?? .plainText
        self.language = lang
        self.encoding = loaded.encoding
        self.lineEnding = loaded.lineEnding
        self.isMapped = loaded.isMapped
        self.looksBinary = loaded.looksBinary
        self.fileSize = loaded.fileSize
        let large = Document.isLarge(loaded, settings: settings)
        self.isLargeFile = large
        let editor = Editor(buffer: loaded.buffer, language: lang, config: Document.editorConfig(settings.resolved(forLanguage: lang.id)))
        editor.isLargeFile = large
        self.editor = editor
        if url != nil, settings.detectIndentation, !large, let guess = IndentationDetector.detect(loaded.buffer) {
            var c = editor.config
            c.insertSpaces = guess.insertSpaces
            if guess.insertSpaces { c.tabSize = guess.tabSize }
            editor.config = c
        }
        if url != nil { recordDiskState() }
        setupHighlighter(settings: settings)
        observer = editor.observeChanges { [weak self] change in self?.didChange(change) }
    }

    /// Opens a file from disk.
    public static func open(url: URL, settings: Settings) throws -> Document {
        let loaded = try TextBuffer.load(contentsOf: url, options: LoadOptions(mapThreshold: Int(settings.largeFileThresholdMB * 1_048_576)))
        return Document(url: url, loaded: loaded, settings: settings)
    }

    public static func untitled(name: String, settings: Settings, text: String = "") -> Document {
        let loaded = LoadedText(buffer: TextBuffer(text), encoding: .utf8, lineEnding: .lf, isMapped: false, fileSize: text.utf8.count, looksBinary: false)
        return Document(url: nil, untitledName: name, loaded: loaded, settings: settings)
    }

    public static func editorConfig(_ s: Settings) -> EditorConfig {
        var c = EditorConfig()
        c.tabSize = max(1, s.tabSize)
        c.insertSpaces = s.insertSpaces
        c.autoCloseBrackets = s.autoCloseBrackets
        c.autoIndent = s.autoIndent
        c.trimTrailingWhitespaceOnSave = s.trimTrailingWhitespaceOnSave
        c.ensureNewlineAtEOF = s.ensureNewlineAtEOF
        return c
    }

    static func detectLanguage(path: String, buffer: TextBuffer, associations: FileAssociations) -> Language {
        LanguageRegistry.detect(path: path, head: buffer.string(in: 0..<min(buffer.length, 8192)),
                                associations: associations.patterns)
    }

    func setupHighlighter(settings: Settings) {
        highlighter = nil
        let maxBytes = Int(settings.syntaxMaxFileMB * 1_048_576)
        guard !isLargeFile, editor.buffer.length <= maxBytes, let g = language.grammar else { return }
        highlighter = SyntaxHighlighter(grammarName: g, buffer: editor.buffer)
    }

    public var displayName: String { url?.lastPathComponent ?? untitledName }

    public var path: String? { url?.path }

    private func didChange(_ change: EditorChange) {
        if let h = highlighter {
            if change.changes.count == 1, change.changes[0].oldText.isEmpty && change.changes[0].newText.isEmpty && change.changes[0].range.lowerBound == 0 {
                h.reset(buffer: change.newBuffer)
            } else {
                h.apply(edits: change.changes.map {
                    SyntaxEdit(startByte: $0.range.lowerBound, oldEndByte: $0.range.upperBound, newEndByte: $0.range.lowerBound + $0.newLength,
                               start: $0.start, oldEnd: $0.oldEnd, newEnd: $0.newEnd)
                }, newBuffer: change.newBuffer)
            }
        }
        lspVersion += 1
        revision += 1
        isDirty = editor.isDirty
        // Shift decorations so they stay attached to text until fresh results arrive.
        if !diagnostics.isEmpty {
            let edits = change.changes.map { TextEdit(range: $0.range, text: $0.newText) }
            diagnostics = diagnostics.map { d in
                var m = d
                let lo = Editor.map(d.range.lowerBound, through: edits, stickToEnd: false)
                let hi = max(lo, Editor.map(d.range.upperBound, through: edits, stickToEnd: false))
                m.range = lo..<hi
                return m
            }
        }
        onChange?(change)
    }

    public func refreshDirtyState() {
        isDirty = editor.isDirty
        revision += 1
    }

    /// Applies settings changes (indentation, auto-close, syntax limits).
    public func apply(settings: Settings) {
        if settings.fileAssociations != fileAssociations {
            fileAssociations = settings.fileAssociations
            if let url {
                let lang = Document.detectLanguage(path: url.path, buffer: editor.buffer, associations: fileAssociations)
                if lang.id != language.id { setLanguage(lang, settings: settings); return }
            }
        }
        let resolved = settings.resolved(forLanguage: language.id)
        var c = Document.editorConfig(resolved)
        if !resolved.detectIndentation || url == nil {
            editor.config = c
        } else {
            c.tabSize = editor.config.tabSize
            c.insertSpaces = editor.config.insertSpaces
            editor.config = c
        }
    }

    public func setLanguage(_ lang: Language, settings: Settings) {
        language = lang
        editor.language = lang
        setupHighlighter(settings: settings)
        apply(settings: settings)
        revision += 1
    }

    // MARK: Saving

    public enum SaveError: Error, LocalizedError {
        case noURL
        case modifiedOnDisk
        public var errorDescription: String? {
            switch self {
            case .noURL: "The document has no file location."
            case .modifiedOnDisk: "The file was changed on disk by another application."
            }
        }
    }

    public func save(to newURL: URL? = nil) throws {
        guard let target = newURL ?? url else { throw SaveError.noURL }
        editor.prepareForSave()
        try editor.buffer.write(to: target, encoding: encoding, lineEnding: lineEnding, rawLineEndings: isMapped)
        let renamed = target != url
        url = target
        if renamed {
            let lang = Document.detectLanguage(path: target.path, buffer: editor.buffer, associations: fileAssociations)
            if lang.id != language.id { language = lang; editor.language = lang }
        }
        recordDiskState()
        editor.markSaved()
        restoredFromHotExit = false
        refreshDirtyState()
    }

    /// Whether the file on disk changed since we loaded/saved it: its modification time moved
    /// (either way: `rsync -a` and `cp -p` carry an older time over), its size changed, or it was
    /// replaced by another file (different inode or device).
    public func diskChangedExternally() -> Bool {
        guard let url, let known = diskStamp, let now = DiskStamp(path: url.path) else { return false }
        return now != known
    }

    /// Takes the file's current state on disk as the known one (after loading or saving it, or
    /// when the user chose to keep their version of an externally changed file).
    public func recordDiskState() {
        guard let url else { diskStamp = nil; fileModificationDate = nil; return }
        diskStamp = DiskStamp(path: url.path)
        fileModificationDate = diskStamp?.modificationDate
    }

    public var existsOnDisk: Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// Reloads content from disk as an undoable edit (keeps undo history).
    public func reloadFromDisk(settings: Settings) throws {
        guard let url else { return }
        let loaded = try TextBuffer.load(contentsOf: url, options: LoadOptions(mapThreshold: Int(settings.largeFileThresholdMB * 1_048_576)))
        let sel = editor.selections
        if loaded.isMapped || isMapped {
            editor.resetBuffer(loaded.buffer)
        } else {
            editor.replaceAll(with: loaded.buffer.string)
            editor.setSelections(sel.clamped(to: editor.buffer.length))
        }
        let wasLarge = isLargeFile
        adoptLoadState(loaded, settings: settings)
        if isLargeFile != wasLarge { setupHighlighter(settings: settings) }
        recordDiskState()
        editor.markSaved()
        refreshDirtyState()
    }

    /// Takes over everything a fresh load decides, exactly as `init` does: a mapped buffer holds
    /// raw bytes (saved with `rawLineEndings`), an in-memory one holds normalized `\n` text
    /// (converted to `lineEnding` on save). Keeping a stale `isMapped` after a reload would
    /// double or drop the CRs of a CRLF file on the next save.
    private func adoptLoadState(_ loaded: LoadedText, settings: Settings) {
        encoding = loaded.encoding
        lineEnding = loaded.lineEnding
        isMapped = loaded.isMapped
        looksBinary = loaded.looksBinary
        fileSize = loaded.fileSize
        let large = Document.isLarge(loaded, settings: settings)
        isLargeFile = large
        editor.isLargeFile = large
    }

    static func isLarge(_ loaded: LoadedText, settings: Settings) -> Bool {
        loaded.fileSize >= Int(settings.largeFileThresholdMB * 1_048_576) || loaded.isMapped
    }

    /// Re-decodes the file with a different encoding (discarding unsaved changes).
    public func reopen(with enc: TextEncoding, settings: Settings) throws {
        guard let url else { encoding = enc; return }
        let loaded = try TextBuffer.load(contentsOf: url, options: LoadOptions(mapThreshold: Int(settings.largeFileThresholdMB * 1_048_576), forcedEncoding: enc))
        editor.resetBuffer(loaded.buffer)
        adoptLoadState(loaded, settings: settings)
        recordDiskState()
        editor.markSaved()
        setupHighlighter(settings: settings)
        refreshDirtyState()
    }

    /// Restores unsaved content (hot exit).
    public func restoreContent(_ text: String) {
        // The text now lives in memory (backups hold normalized text), so it is no longer a
        // mapped file: it gets backed up again, and saving converts line endings as usual.
        isMapped = false
        editor.resetBuffer(TextBuffer(text))
        editor.markDirtyUnknown()
        restoredFromHotExit = true
        highlighter?.reset(buffer: editor.buffer)
        refreshDirtyState()
    }

    /// Changes how the file is written on save; marks the document dirty.
    public func setLineEnding(_ le: LineEnding) {
        guard le != lineEnding else { return }
        lineEnding = le
        editor.markDirtyUnknown()
        refreshDirtyState()
    }

    public func setEncoding(_ enc: TextEncoding) {
        guard enc != encoding else { return }
        encoding = enc
        editor.markDirtyUnknown()
        refreshDirtyState()
    }

    public func rename(to newURL: URL) {
        url = newURL
        revision += 1
    }
}

/// What identifies a version of a file on disk: modification time (nanoseconds), size, and the
/// file's identity (device and inode), so a same-size replacement with an older time
/// (`rsync -a`, `cp -p`, `git checkout` of an old blob via rename) is still noticed.
public struct DiskStamp: Sendable, Equatable {
    public var modificationSeconds: Int64
    public var modificationNanoseconds: Int64
    public var size: Int64
    public var device: Int64
    public var inode: UInt64

    public init(modificationSeconds: Int64, modificationNanoseconds: Int64, size: Int64, device: Int64, inode: UInt64) {
        self.modificationSeconds = modificationSeconds
        self.modificationNanoseconds = modificationNanoseconds
        self.size = size
        self.device = device
        self.inode = inode
    }

    /// The stamp of the file at `path` (following symlinks, like reading it does); nil when it
    /// can't be read.
    public init?(path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        self.init(modificationSeconds: Int64(st.st_mtimespec.tv_sec), modificationNanoseconds: Int64(st.st_mtimespec.tv_nsec),
                  size: Int64(st.st_size), device: Int64(st.st_dev), inode: UInt64(st.st_ino))
    }

    public var modificationDate: Date {
        Date(timeIntervalSince1970: TimeInterval(modificationSeconds) + TimeInterval(modificationNanoseconds) / 1e9)
    }
}
