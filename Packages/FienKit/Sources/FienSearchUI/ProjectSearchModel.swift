import Foundation
import Observation
import FienBuffer
import FienEditor
import FienSearch
import FienSettings
import FienWorkspace

/// State of the project-wide find / replace panel.
@MainActor
@Observable
public final class ProjectSearchModel {
    /// The UI stops collecting results after this many line matches.
    public nonisolated static let displayMatchLimit = 20_000

    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    // MARK: Inputs

    public var query: String = ""
    public var replacement: String = ""
    public var isRegex: Bool = false
    public var caseSensitive: Bool = false
    public var wholeWord: Bool = false
    /// Comma-separated globs (e.g. `*.swift, src/**`).
    public var includeGlobs: String = ""
    /// Comma-separated globs, in addition to the `search_exclude_patterns` setting.
    public var excludeGlobs: String = ""

    // MARK: Outputs

    /// Results sorted by relative path, streamed in as files are searched.
    public private(set) var results: [FileSearchResult] = []
    public private(set) var isSearching: Bool = false
    /// "1,234 results in 56 files (0.21s)", "No results", an error message, or "".
    public private(set) var summary: String = ""
    /// True if results were capped at `displayMatchLimit`.
    public private(set) var isCapped: Bool = false
    public private(set) var errorText: String?
    /// Total line matches currently in `results`.
    public private(set) var matchCount: Int = 0
    /// The options used for the current `results` (replace-all uses these).
    public private(set) var lastOptions: SearchOptions?

    /// Incremented to ask the view to focus the query field.
    public var focusRequest: Int = 0

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    // MARK: Search

    public func makeOptions() -> SearchOptions {
        let s = workspace.settings
        return SearchOptions(
            pattern: query,
            isRegex: isRegex,
            caseSensitive: caseSensitive,
            wholeWord: wholeWord,
            includeGlobs: Self.splitGlobs(includeGlobs),
            excludeGlobs: Self.splitGlobs(excludeGlobs) + s.fileExcludePatterns + s.searchExcludePatterns,
            respectGitignore: s.respectGitignore
        )
    }

    static func splitGlobs(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Starts a new search, cancelling any running one.
    public func run() {
        cancel()
        generation += 1
        let gen = generation
        results = []
        matchCount = 0
        isCapped = false
        errorText = nil
        guard !query.isEmpty else { summary = ""; lastOptions = nil; return }
        let roots = workspace.folderURLs
        guard !roots.isEmpty else {
            summary = "Open a folder to search the project"
            return
        }
        let options = makeOptions()
        lastOptions = options
        let overrides = workspace.searchOverrides
        let stream = MultiRootSearch(roots: roots, options: options).run(overrides: overrides)
        isSearching = true
        summary = "Searching…"
        let start = ContinuousClock.now
        searchTask = Task { [weak self] in
            var pending: [FileSearchResult] = []
            var lastFlush = ContinuousClock.now
            var failure: Error?
            var capped = false
            var total = 0
            do {
                for try await r in stream {
                    if Task.isCancelled { break }
                    // The last file may push the total slightly past the cap (results are per file).
                    total += r.matches.count
                    if total >= Self.displayMatchLimit { capped = true }
                    if !r.matches.isEmpty { pending.append(r) }
                    let now = ContinuousClock.now
                    if now - lastFlush > .milliseconds(60) || capped {
                        guard let self, gen == self.generation else { return }
                        self.merge(pending)
                        pending.removeAll()
                        lastFlush = now
                        self.summary = "Searching… \(self.matchCount.formatted()) results"
                    }
                    if capped { break }
                }
            } catch {
                failure = error
            }
            guard let self, gen == self.generation, !Task.isCancelled else { return }
            self.merge(pending)
            self.isSearching = false
            self.isCapped = capped
            self.searchTask = nil
            if let failure {
                self.errorText = Self.message(for: failure)
                self.summary = self.errorText ?? ""
                return
            }
            let elapsed = ContinuousClock.now - start
            self.summary = self.makeSummary(elapsed: elapsed)
        }
    }

    public func cancel() {
        searchTask?.cancel()
        searchTask = nil
        if isSearching {
            isSearching = false
            generation += 1
            summary = matchCount > 0 ? "\(Self.resultsText(matchCount, files: results.count)) (cancelled)" : "Cancelled"
        }
    }

    private func merge(_ batch: [FileSearchResult]) {
        guard !batch.isEmpty else { return }
        var all = results
        all.append(contentsOf: batch)
        all.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        results = all
        matchCount += batch.reduce(0) { $0 + $1.matches.count }
    }

    private func makeSummary(elapsed: Duration) -> String {
        if results.isEmpty { return "No results" }
        let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        var s = "\(Self.resultsText(matchCount, files: results.count)) (\(String(format: "%.2f", secs))s)"
        if isCapped { s += " — showing the first \(Self.displayMatchLimit.formatted())" }
        return s
    }

    static func resultsText(_ n: Int, files: Int) -> String {
        "\(n.formatted()) \(n == 1 ? "result" : "results") in \(files.formatted()) \(files == 1 ? "file" : "files")"
    }

    static func message(for error: Error) -> String {
        switch error {
        case SearchError.invalidRegex(_, let message): return "Invalid regex: \(message)"
        case SearchError.rootNotFound(let path): return "Folder not found: \(path)"
        default: return error.localizedDescription
        }
    }

    // MARK: Replace

    /// Counts for the replace-all confirmation (based on the displayed results).
    public var replaceSummary: String {
        let base = Self.resultsText(matchCount, files: results.count)
        return isCapped ? "\(base) shown (more may be replaced)" : base
    }

    /// Replaces every match in the project. Files open in an editor are edited through their
    /// `Editor` (one undoable transaction each, left unsaved); other files are rewritten on disk.
    /// Returns the number of replacements. Searches again afterwards.
    public func replaceAll() async throws -> Int {
        cancel()
        let roots = workspace.folderURLs
        guard !query.isEmpty, !roots.isEmpty else { return 0 }
        let options = makeOptions()
        let replacementText = replacement
        let overrides = workspace.searchOverrides
        let search = MultiRootSearch(roots: roots, options: options)
        // Full (uncapped) search for the file list.
        let found = try await Task.detached(priority: .userInitiated) {
            try search.search(overrides: overrides)
        }.value
        let regex = try ProjectReplaceEngine.regex(for: options)

        var total = 0
        var skip = Set<URL>()
        var diskFiles: [URL] = []
        for r in found {
            let url = r.url.standardizedFileURL
            if let doc = workspace.document(for: url) {
                // Large mmap'd documents that are clean are rewritten on disk (and reload);
                // dirty large documents are skipped to avoid clobbering unsaved edits.
                if doc.isLargeFile {
                    if doc.isDirty { skip.insert(url); continue }
                    diskFiles.append(url)
                    continue
                }
                skip.insert(url)
                total += ProjectReplaceEngine.replace(in: doc.editor, regex: regex, options: options, template: replacementText)
            } else {
                diskFiles.append(url)
            }
        }
        if !diskFiles.isEmpty {
            let files = diskFiles
            let skipped = skip
            total += try await Task.detached(priority: .userInitiated) {
                try SearchReplace.replaceInFiles(files, options: options, with: replacementText, skip: skipped)
            }.value
            workspace.checkExternalChanges()
        }
        run()
        return total
    }

    // MARK: Navigation

    /// Opens the file and selects the match.
    public func open(_ result: FileSearchResult, match: LineMatch) {
        do {
            let doc = try workspace.open(result.url, line: match.lineNumber + 1, column: nil)
            let buffer = doc.editor.buffer
            guard match.lineNumber < buffer.lineCount else { return }
            let lineStart = buffer.lineStart(match.lineNumber)
            let lineLen = buffer.lineEnd(match.lineNumber) - lineStart
            let r = match.byteRanges.first ?? 0..<0
            let lo = lineStart + min(r.lowerBound, lineLen)
            let hi = lineStart + min(max(r.upperBound, r.lowerBound), lineLen)
            doc.editor.setSelection(Selection(anchor: lo, head: hi))
            workspace.reveal(doc, range: lo..<hi)
        } catch {
            workspace.statusMessage = "Couldn't open \(result.relativePath): \(error.localizedDescription)"
        }
    }
}

/// Regex-based replacement inside an open editor, matching `SearchReplace` semantics.
enum ProjectReplaceEngine {
    static func regex(for o: SearchOptions) throws -> NSRegularExpression {
        var pattern = o.isRegex ? o.pattern : NSRegularExpression.escapedPattern(for: o.pattern)
        if o.wholeWord { pattern = wholeWordPattern(pattern, literal: o.isRegex ? nil : o.pattern) }
        var opts: NSRegularExpression.Options = [.anchorsMatchLines]
        if !o.caseSensitive { opts.insert(.caseInsensitive) }
        do {
            return try NSRegularExpression(pattern: pattern, options: opts)
        } catch {
            throw SearchError.invalidRegex(pattern: o.pattern, message: error.localizedDescription)
        }
    }

    /// Mirrors FienSearch's whole-word wrapping (a literal side is only constrained if its edge
    /// character is a word character).
    static func wholeWordPattern(_ pattern: String, literal: String?) -> String {
        func isWord(_ c: Character?) -> Bool {
            guard let c else { return false }
            return c.isLetter || c.isNumber || c == "_"
        }
        let pre = literal == nil || isWord(literal!.first) ? "(?<!\\w)" : ""
        let post = literal == nil || isWord(literal!.last) ? "(?!\\w)" : ""
        return pre + "(?:" + pattern + ")" + post
    }

    /// Applies all replacements as one transaction. Returns the count.
    @MainActor
    static func replace(in editor: Editor, regex: NSRegularExpression, options: SearchOptions, template: String) -> Int {
        guard !editor.isReadOnly else { return 0 }
        let text = editor.buffer.string
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return 0 }
        let tmpl = options.isRegex ? template : NSRegularExpression.escapedTemplate(for: template)
        let utf8 = text.utf8
        var edits: [TextEdit] = []
        edits.reserveCapacity(matches.count)
        for m in matches where m.range.length > 0 {
            guard let r = Range(m.range, in: text) else { continue }
            let lo = utf8.distance(from: utf8.startIndex, to: r.lowerBound)
            let hi = lo + utf8.distance(from: r.lowerBound, to: r.upperBound)
            let s = regex.replacementString(for: m, in: text, offset: 0, template: tmpl)
            edits.append(TextEdit(range: lo..<hi, string: s))
        }
        guard !edits.isEmpty else { return 0 }
        editor.transact(edits, kind: .other)
        return edits.count
    }
}
