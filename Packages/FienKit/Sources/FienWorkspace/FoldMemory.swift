import Foundation
import FienEditor
import FienSettings

/// Folds remembered for a file, valid while it has the same number of lines.
public struct RememberedFolds: Codable, Sendable, Hashable {
    public var lineCount: Int
    /// `[header, end]` pairs (0-based lines).
    public var folds: [[Int]]

    public init(lineCount: Int, folds: [Fold]) {
        self.lineCount = lineCount
        self.folds = folds.map { [$0.header, $0.end] }
    }

    public var foldList: [Fold] { folds.compactMap { $0.count == 2 ? Fold(header: $0[0], end: $0[1]) : nil } }
}

extension FoldOnOpen {
    /// The editor-level rule for these modes.
    public var autoFold: AutoFold { AutoFold(imports: imports, comments: comments, level: level) }
}

extension Workspace {
    /// How many closed files' folds are kept.
    public static let foldMemoryLimit = 300

    /// Folds a document should open with: its remembered folds if it still has the same line
    /// count, otherwise what `fold_on_open` (resolved for its language) asks for.
    public func applyInitialFolds(_ doc: Document) {
        guard doc.kind == .text, !doc.isMapped else { return }
        let lines = doc.editor.buffer.lineCount
        if let path = doc.url?.standardizedFileURL.path, let r = foldMemory[path], r.lineCount == lines {
            restoreRememberedFolds(doc, r)
            return
        }
        applyOpenRule(doc)
    }

    /// Applies the language's `fold_on_open` rule and records what it folded.
    private func applyOpenRule(_ doc: Document) {
        doc.autoAppliedFolds = []
        let rule = settingsStore.settings(forLanguage: doc.language.id).foldOnOpen.autoFold
        guard !rule.isEmpty else { return }
        doc.editor.applyAutoFold(rule, language: doc.language)
        doc.autoAppliedFolds = doc.editor.display.folds
    }

    /// Restores remembered folds. `autoAppliedFolds` is still set to what the open rule would
    /// produce, so remembered state that differs from the rule (even "nothing folded") is kept
    /// when the file closes again.
    public func restoreRememberedFolds(_ doc: Document, _ remembered: RememberedFolds) {
        applyOpenRule(doc)
        doc.editor.restoreFolds(remembered.foldList)
    }

    /// Folds worth saving for a document, or nil when the open rule would recreate them.
    public func foldsToRemember(_ doc: Document) -> RememberedFolds? {
        guard doc.kind == .text, doc.url != nil else { return nil }
        let folds = doc.editor.display.folds
        if folds == doc.autoAppliedFolds { return nil }
        return RememberedFolds(lineCount: doc.editor.buffer.lineCount, folds: folds)
    }

    /// Replaces the remembered folds (session restore).
    /// `order` lists paths least recently closed first; paths missing from it (older sessions)
    /// are treated as the oldest.
    public func restoreFoldMemory(_ memory: [String: RememberedFolds], order: [String]? = nil) {
        foldMemory = memory
        var seen = Set<String>()
        let kept = (order ?? []).filter { memory[$0] != nil && seen.insert($0).inserted }
        foldMemoryOrder = memory.keys.filter { !seen.contains($0) }.sorted() + kept
    }

    /// Records a closing document's folds (or forgets them when the open rule covers them).
    func rememberFolds(of doc: Document) {
        guard let path = doc.url?.standardizedFileURL.path else { return }
        foldMemoryOrder.removeAll { $0 == path }
        if let r = foldsToRemember(doc) {
            foldMemory[path] = r
            foldMemoryOrder.append(path)
            while foldMemoryOrder.count > Self.foldMemoryLimit { foldMemory[foldMemoryOrder.removeFirst()] = nil }
        } else {
            foldMemory[path] = nil
        }
    }
}
