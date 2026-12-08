import Foundation

/// The rows of a Changes list, either grouped under one header per folder or as a folder tree.
public enum ChangeOutline {
    public enum Style: String, Sendable, CaseIterable {
        /// One header per folder (its full path), with the folder's files beneath it.
        case grouped
        /// Nested folders. A folder whose only content is one subfolder shares its row ("a/b").
        case tree
    }

    public struct Row: Sendable, Hashable, Identifiable {
        public enum Kind: Sendable, Hashable {
            /// `path` is repository-relative; `name` is what the row shows; `changes` are every
            /// change under it, at any depth.
            case folder(path: String, name: String, changes: [GitChange])
            case file(GitChange)
        }

        public var kind: Kind
        /// Indent level, from 0.
        public var depth: Int

        public var id: String {
            switch kind {
            case .folder(let path, _, _): "folder|\(path)"
            case .file(let c): c.id
            }
        }
    }

    /// Rows for `changes`. Folders whose path is in `collapsed` show their row but not their contents.
    /// Files at the repository root come first, without a header.
    public static func rows(_ changes: [GitChange], style: Style, collapsed: Set<String> = []) -> [Row] {
        switch style {
        case .grouped: grouped(changes, collapsed: collapsed)
        case .tree: tree(changes, collapsed: collapsed)
        }
    }

    private static func byName(_ a: GitChange, _ b: GitChange) -> Bool {
        a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
    }

    private static func grouped(_ changes: [GitChange], collapsed: Set<String>) -> [Row] {
        let byFolder = Dictionary(grouping: changes, by: \.directory)
        var rows = (byFolder[""] ?? []).sorted(by: byName).map { Row(kind: .file($0), depth: 0) }
        let folders = byFolder.keys.filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for f in folders {
            let files = byFolder[f]!.sorted(by: byName)
            rows.append(Row(kind: .folder(path: f, name: f, changes: files), depth: 0))
            if !collapsed.contains(f) { rows += files.map { Row(kind: .file($0), depth: 1) } }
        }
        return rows
    }

    /// A folder in the tree being built.
    private final class Node {
        var folders: [String: Node] = [:]
        var files: [GitChange] = []

        var allChanges: [GitChange] { files + folders.values.flatMap(\.allChanges) }
    }

    private static func tree(_ changes: [GitChange], collapsed: Set<String>) -> [Row] {
        let root = Node()
        for c in changes {
            var node = root
            for part in c.directory.split(separator: "/") where !part.isEmpty {
                let key = String(part)
                if let next = node.folders[key] { node = next } else { let n = Node(); node.folders[key] = n; node = n }
            }
            node.files.append(c)
        }
        var rows: [Row] = []
        func emit(_ node: Node, path: String, depth: Int) {
            // Files at the root come first; inside a folder, subfolders come before files.
            if depth == 0 { rows += node.files.sorted(by: byName).map { Row(kind: .file($0), depth: 0) } }
            for name in node.folders.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                var child = node.folders[name]!
                var label = name
                var childPath = path.isEmpty ? name : path + "/" + name
                while child.files.isEmpty, child.folders.count == 1, let (n, next) = child.folders.first {
                    label += "/" + n
                    childPath += "/" + n
                    child = next
                }
                rows.append(Row(kind: .folder(path: childPath, name: label, changes: child.allChanges), depth: depth))
                if !collapsed.contains(childPath) { emit(child, path: childPath, depth: depth + 1) }
            }
            if depth > 0 { rows += node.files.sorted(by: byName).map { Row(kind: .file($0), depth: depth) } }
        }
        emit(root, path: "", depth: 0)
        return rows
    }
}
