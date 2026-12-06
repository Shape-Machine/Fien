import Foundation

/// How editor groups are arranged: a tree of splits whose leaves are groups. Splitting right
/// inside a column (or down inside a row) nests a new split instead of changing the direction of
/// every pane in the window.
public indirect enum SplitNode: Equatable, Sendable {
    case group(UUID)
    /// `.horizontal` lays children out left to right, `.vertical` top to bottom.
    case split(SplitAxis, [SplitNode])

    /// Group ids in reading order (the order of `Workspace.groups`).
    public var leaves: [UUID] {
        switch self {
        case .group(let id): [id]
        case .split(_, let children): children.flatMap(\.leaves)
        }
    }

    /// A stable identity for SwiftUI: the group id, or the split's axis and first group.
    public var id: String {
        switch self {
        case .group(let id): id.uuidString
        case .split(let axis, let children): "\(axis.rawValue)-\(children.first?.id ?? "")"
        }
    }

    /// Puts `newID` next to `target`, after it, along `axis`. Inside a split of the same axis it
    /// becomes a sibling; otherwise `target` is replaced by a new split of the two.
    public func inserting(_ newID: UUID, after target: UUID, axis: SplitAxis) -> SplitNode {
        switch self {
        case .group(let id):
            return id == target ? .split(axis, [self, .group(newID)]) : self
        case .split(let a, let children):
            if a == axis, let i = children.firstIndex(of: .group(target)) {
                var c = children
                c.insert(.group(newID), at: i + 1)
                return .split(a, c)
            }
            return .split(a, children.map { $0.inserting(newID, after: target, axis: axis) })
        }
    }

    /// The tree with only the groups in `ids`: missing groups removed, new ones added after the
    /// last group along `axis`, single-child splits collapsed and same-axis nesting flattened.
    public func reconciled(with ids: [UUID], axis: SplitAxis) -> SplitNode {
        let keep = Set(ids)
        var node = removing(notIn: keep) ?? .group(ids.first ?? UUID())
        let present = Set(node.leaves)
        for id in ids where !present.contains(id) {
            switch node {
            case .split(let a, var c) where a == axis: c.append(.group(id)); node = .split(a, c)
            default: node = .split(axis, [node, .group(id)])
            }
        }
        return node.normalized()
    }

    private func removing(notIn keep: Set<UUID>) -> SplitNode? {
        switch self {
        case .group(let id): return keep.contains(id) ? self : nil
        case .split(let a, let children):
            let c = children.compactMap { $0.removing(notIn: keep) }
            return c.isEmpty ? nil : .split(a, c)
        }
    }

    func normalized() -> SplitNode {
        guard case .split(let a, let children) = self else { return self }
        var flat: [SplitNode] = []
        for child in children.map({ $0.normalized() }) {
            if case .split(let ca, let cc) = child, ca == a { flat += cc } else { flat.append(child) }
        }
        return flat.count == 1 ? flat[0] : .split(a, flat)
    }
}

/// `SplitNode` as saved in a session: leaves are indexes into the window's group list, since
/// group ids are not kept across launches.
public indirect enum SavedSplitNode: Codable, Sendable, Equatable {
    case group(Int)
    case split(SplitAxis, [SavedSplitNode])

    init(_ node: SplitNode, ids: [UUID]) {
        switch node {
        case .group(let id): self = .group(ids.firstIndex(of: id) ?? 0)
        case .split(let a, let c): self = .split(a, c.map { SavedSplitNode($0, ids: ids) })
        }
    }

    /// The tree for groups with these ids (by index); out-of-range leaves are dropped later by
    /// `SplitNode.reconciled`.
    func node(ids: [UUID]) -> SplitNode {
        switch self {
        case .group(let i): .group(ids.indices.contains(i) ? ids[i] : UUID())
        case .split(let a, let c): .split(a, c.map { $0.node(ids: ids) })
        }
    }
}
