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

    /// Shown when a search runs with no folder open; the window sets it from the keymap.
    public var noFolderMessage: () -> String = { "No folder open" }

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

    /// Starts a new search from the input fields, cancelling any running one.
    public func run() {
        lastReplaceStatus = nil
        lastReplaceFailures = []
        run(options: query.isEmpty ? nil : makeOptions())
    }

    /// Starts a new search with explicit options (nil or an empty pattern clears the results).
    private func run(options: SearchOptions?) {
        cancel()
        generation += 1
        let gen = generation
        results = []
        matchCount = 0
        isCapped = false
        errorText = nil
        guard let options, !options.pattern.isEmpty else { summary = ""; lastOptions = nil; return }
        let roots = workspace.folderURLs
        guard !roots.isEmpty else {
            summary = noFolderMessage()
            return
        }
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
        Self.insertSorted(batch, into: &all)
        results = all
        matchCount += batch.reduce(0) { $0 + $1.matches.count }
    }

    /// Inserts each result at its sorted position (binary search): O(k log n) comparisons per
    /// flush instead of re-sorting every result already shown.
    nonisolated static func insertSorted(_ batch: [FileSearchResult], into all: inout [FileSearchResult]) {
        for r in batch {
            var lo = 0, hi = all.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if all[mid].relativePath.localizedStandardCompare(r.relativePath) != .orderedDescending { lo = mid + 1 } else { hi = mid }
            }
            all.insert(r, at: lo)
        }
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
        return isCapped || isSearching ? "\(base) shown (more may be replaced)" : base
    }

    /// Replace All is only offered for a finished search with results: it replaces what
    /// `lastOptions` finds, not whatever is typed in the query field now.
    public var canReplaceAll: Bool {
        lastOptions != nil && !results.isEmpty && !isSearching
    }

    /// The search that Replace all will run, e.g. `foo\(bar) (regex, match case)`.
    public var replacePatternDescription: String {
        guard let o = lastOptions else { return "" }
        var flags: [String] = []
        if o.isRegex { flags.append("regex") }
        if o.caseSensitive { flags.append("match case") }
        if o.wholeWord { flags.append("whole word") }
        return flags.isEmpty ? o.pattern : "\(o.pattern) (\(flags.joined(separator: ", ")))"
    }

    /// Title of the Replace all confirmation: the question, naming what is replaced.
    public var replaceConfirmationTitle: String {
        "Replace \(Self.resultsText(matchCount, files: results.count))?"
    }

    /// Body of the Replace all confirmation: what happens, and the cost.
    public var replaceConfirmationMessage: String {
        let with = replacement.isEmpty ? "nothing" : replacement
        let more = isCapped || isSearching ? " More results than shown may be replaced." : ""
        return "Replaces \(replacePatternDescription) with \(with).\(more) Open files change in the editor and stay unsaved; other files are rewritten on disk. UTF-16 files that aren’t open are skipped."
    }

    /// Files left untouched by the last replace-all because they are UTF-16 on disk (and not
    /// open in an editor): rewriting them as UTF-8 would silently change their encoding.
    public private(set) var lastReplaceSkippedFiles: Int = 0

    /// Replaces every match in the project. Files open in an editor are edited through their
    /// `Editor` (one undoable transaction each, left unsaved); other files are rewritten on disk.
    /// Returns the number of replacements. Searches again afterwards.
    public func replaceAll() async throws -> Int {
        let roots = workspace.folderURLs
        // Replace what the results on screen (and the confirmation) were built from, not
        // whatever has been typed into the fields since.
        guard let options = lastOptions, !options.pattern.isEmpty, !roots.isEmpty else { return 0 }
        cancel()
        let replacementText = replacement
        let overrides = workspace.searchOverrides
        let search = MultiRootSearch(roots: roots, options: options)
        // Full (uncapped) search for the file list.
        let found = try await Task.detached(priority: .userInitiated) {
            try search.search(overrides: overrides)
        }.value

        var total = 0
        var skip = Set<URL>()
        var diskFiles: [URL] = []
        var seen = Set<URL>()
        var skippedUTF16 = 0
        var editorFiles = 0
        // Nested roots can list one file twice; replace each file once.
        for r in MultiRootSearch.deduplicated(found) {
            let url = r.url.standardizedFileURL
            guard seen.insert(url).inserted else { continue }
            if let doc = workspace.document(for: url) {
                // Large mmap'd documents that are clean are rewritten on disk (and reload);
                // dirty large documents are skipped to avoid clobbering unsaved edits.
                if doc.isLargeFile {
                    if doc.isDirty { skip.insert(url); continue }
                    diskFiles.append(url)
                    continue
                }
                skip.insert(url)
                let n = try ProjectReplaceEngine.replace(in: doc.editor, options: options, template: replacementText)
                total += n
                if n > 0 { editorFiles += 1 }
            } else if r.isTranscodedUTF16 {
                skippedUTF16 += 1
            } else {
                diskFiles.append(url)
            }
        }
        lastReplaceSkippedFiles = skippedUTF16
        var disk = SearchReplace.Summary()
        if !diskFiles.isEmpty {
            let files = diskFiles
            let skipped = skip
            disk = try await Task.detached(priority: .userInitiated) {
                try SearchReplace.replaceFiles(files, options: options, with: replacementText, skip: skipped, roots: roots)
            }.value
            total += disk.replacements
            workspace.checkExternalChanges()
        }
        let changedFiles = editorFiles + disk.replacedFiles.count
        lastReplaceFailures = disk.failures
        lastReplaceStatus = Self.replaceStatusText(replacements: total, files: changedFiles, failures: disk.failures.count)
        // Refresh with the search that was replaced, not whatever the fields hold now.
        run(options: options)
        return total
    }

    /// Outcome of the last Replace all, e.g. "Replaced 12 in 4 files; can’t change 2 files" (nil
    /// until one runs; cleared by the next search started from the fields).
    public private(set) var lastReplaceStatus: String?
    /// Files the last Replace All could not change, with reasons.
    public private(set) var lastReplaceFailures: [SearchReplace.Failure] = []

    /// One line per failed file ("path — reason"), for a tooltip or details sheet.
    public var lastReplaceFailureDetails: String {
        lastReplaceFailures.map { f in
            "\(workspace.displayPath(for: f.url)) — \(f.reason)"
        }.joined(separator: "\n")
    }

    static func replaceStatusText(replacements: Int, files: Int, failures: Int) -> String {
        var s = "Replaced \(replacements.formatted()) in \(files.formatted()) \(files == 1 ? "file" : "files")"
        if failures > 0 { s += "; can’t change \(failures.formatted()) \(failures == 1 ? "file" : "files")" }
        return s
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
            workspace.statusMessage = "Can’t open \(result.relativePath): \(error.localizedDescription)"
        }
    }
}

/// Replacement inside an open editor, using the same matcher as project search and on-disk
/// replace (`SearchReplace.edits`), so open and closed files get exactly the replacements the
/// results showed.
enum ProjectReplaceEngine {
    /// Applies all replacements as one transaction. Returns the count.
    @MainActor
    static func replace(in editor: Editor, options: SearchOptions, template: String) throws -> Int {
        guard !editor.isReadOnly else { return 0 }
        let found = try SearchReplace.edits(in: editor.buffer.string, options: options, with: template)
        guard !found.isEmpty else { return 0 }
        editor.transact(found.map { TextEdit(range: $0.range, string: $0.text) }, kind: .other)
        return found.count
    }
}
