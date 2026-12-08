import Testing
@testable import FienGit

@Suite struct ChangeOutlineTests {
    private func m(_ p: String) -> GitChange { GitChange(path: p, area: .unstaged, code: "M") }

    private func describe(_ rows: [ChangeOutline.Row]) -> [String] {
        rows.map { r in
            let pad = String(repeating: "  ", count: r.depth)
            switch r.kind {
            case .folder(_, let name, let changes): return "\(pad)\(name)/ (\(changes.count))"
            case .file(let c): return pad + c.fileName
            }
        }
    }

    let changes = [
        "web/templates/posts/detail.html", "web/templates/posts/create.html", "web/templates/base.html",
        "web/app/models.py", "README.md", "deep/only/child/file.txt",
    ]

    @Test func groupsFilesUnderOneHeaderPerFolder() {
        let rows = ChangeOutline.rows(changes.map(m), style: .grouped)
        #expect(describe(rows) == [
            "README.md",
            "deep/only/child/ (1)", "  file.txt",
            "web/app/ (1)", "  models.py",
            "web/templates/ (1)", "  base.html",
            "web/templates/posts/ (2)", "  create.html", "  detail.html",
        ])
    }

    @Test func treeNestsFoldersAndMergesSingleChildChains() {
        let rows = ChangeOutline.rows(changes.map(m), style: .tree)
        #expect(describe(rows) == [
            "README.md",
            "deep/only/child/ (1)", "  file.txt",
            "web/ (4)",
            "  app/ (1)", "    models.py",
            "  templates/ (3)", "    posts/ (2)", "      create.html", "      detail.html",
            "    base.html",
        ])
    }

    @Test func collapsedFoldersHideTheirContents() {
        let grouped = ChangeOutline.rows(changes.map(m), style: .grouped, collapsed: ["web/templates/posts"])
        #expect(!describe(grouped).contains("  detail.html"))
        #expect(describe(grouped).contains("web/templates/posts/ (2)"))

        let tree = ChangeOutline.rows(changes.map(m), style: .tree, collapsed: ["web"])
        #expect(describe(tree) == ["README.md", "deep/only/child/ (1)", "  file.txt", "web/ (4)"])
    }

    @Test func folderRowsCarryEveryChangeBeneathThem() {
        let rows = ChangeOutline.rows(changes.map(m), style: .tree)
        guard case .folder(let path, _, let inside) = rows.first(where: { $0.id == "folder|web/templates" })?.kind else {
            Issue.record("no web/templates row"); return
        }
        #expect(path == "web/templates")
        #expect(Set(inside.map(\.path)) == ["web/templates/posts/detail.html", "web/templates/posts/create.html", "web/templates/base.html"])
    }
}
