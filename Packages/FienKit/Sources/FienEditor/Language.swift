import Foundation

/// Static description of a language: detection, comments, brackets, indentation hints.
public struct Language: Sendable, Hashable, Identifiable {
    public let id: String            // LSP languageId
    public let name: String
    public let extensions: [String]
    public let fileNames: [String]
    public let shebangs: [String]
    public let lineComment: String?
    public let blockComment: (String, String)?
    public let brackets: [(String, String)]
    public let autoClosePairs: [(String, String)]
    /// Tree-sitter grammar key in FienSyntax (nil = plain text highlighting).
    public let grammar: String?
    /// Lines ending with one of these increase indentation of the next line.
    public let indentAfter: [String]
    /// Lines starting with one of these (after whitespace) dedent.
    public let dedentStart: [String]
    public let isProse: Bool

    public init(id: String, name: String, extensions: [String] = [], fileNames: [String] = [], shebangs: [String] = [],
                lineComment: String? = nil, blockComment: (String, String)? = nil,
                brackets: [(String, String)] = [("(", ")"), ("[", "]"), ("{", "}")],
                autoClosePairs: [(String, String)] = [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'")],
                grammar: String? = nil, indentAfter: [String] = ["{", "(", "["], dedentStart: [String] = ["}", ")", "]"],
                isProse: Bool = false) {
        self.id = id
        self.name = name
        self.extensions = extensions
        self.fileNames = fileNames
        self.shebangs = shebangs
        self.lineComment = lineComment
        self.blockComment = blockComment
        self.brackets = brackets
        self.autoClosePairs = autoClosePairs
        self.grammar = grammar
        self.indentAfter = indentAfter
        self.dedentStart = dedentStart
        self.isProse = isProse
    }

    public static func == (a: Language, b: Language) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }

    public static let plainText = Language(id: "plaintext", name: "Plain Text", extensions: ["txt", "text", "log"],
                                           brackets: [("(", ")"), ("[", "]"), ("{", "}")],
                                           autoClosePairs: [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\"")],
                                           indentAfter: [], dedentStart: [], isProse: true)
}

public enum LanguageRegistry {
    static let cStyle: (String, String) = ("/*", "*/")
    static let jsPairs: [(String, String)] = [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'"), ("`", "`")]

    public static let all: [Language] = [
        Language(id: "swift", name: "Swift", extensions: ["swift"], lineComment: "//", blockComment: cStyle, grammar: "swift"),
        Language(id: "javascript", name: "JavaScript", extensions: ["js", "mjs", "cjs"], shebangs: ["node"],
                 lineComment: "//", blockComment: cStyle, autoClosePairs: jsPairs, grammar: "javascript"),
        Language(id: "javascriptreact", name: "JavaScript JSX", extensions: ["jsx"], lineComment: "//", blockComment: cStyle,
                 autoClosePairs: jsPairs, grammar: "javascript"),
        Language(id: "typescript", name: "TypeScript", extensions: ["ts", "mts", "cts"], shebangs: ["deno", "bun", "ts-node"],
                 lineComment: "//", blockComment: cStyle, autoClosePairs: jsPairs, grammar: "typescript"),
        Language(id: "typescriptreact", name: "TypeScript JSX", extensions: ["tsx"], lineComment: "//", blockComment: cStyle,
                 autoClosePairs: jsPairs, grammar: "tsx"),
        Language(id: "python", name: "Python", extensions: ["py", "pyi", "pyw"], shebangs: ["python", "python3"],
                 lineComment: "#", blockComment: nil, grammar: "python", indentAfter: [":", "(", "[", "{"], dedentStart: [")", "]", "}"]),
        Language(id: "go", name: "Go", extensions: ["go"], lineComment: "//", blockComment: cStyle,
                 autoClosePairs: jsPairs, grammar: "go"),
        Language(id: "rust", name: "Rust", extensions: ["rs"], lineComment: "//", blockComment: cStyle,
                 autoClosePairs: [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\"")], grammar: "rust"),
        Language(id: "json", name: "JSON", extensions: ["json", "jsonc", "json5", "webmanifest"], fileNames: [".prettierrc", ".eslintrc", ".babelrc"],
                 lineComment: "//", blockComment: cStyle, autoClosePairs: [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\"")], grammar: "json"),
        Language(id: "html", name: "HTML", extensions: ["html", "htm", "xhtml"], blockComment: ("<!--", "-->"),
                 autoClosePairs: [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'"), ("<!--", "-->")], grammar: "html",
                 indentAfter: [">"], dedentStart: ["</"]),
        Language(id: "xml", name: "XML", extensions: ["xml", "plist", "svg", "xib", "storyboard", "csproj"], blockComment: ("<!--", "-->"),
                 indentAfter: [], dedentStart: ["</"]),
        Language(id: "css", name: "CSS", extensions: ["css", "scss", "less"], lineComment: nil, blockComment: cStyle, grammar: "css"),
        Language(id: "shellscript", name: "Shell", extensions: ["sh", "bash", "zsh", "command"],
                 fileNames: [".bashrc", ".zshrc", ".bash_profile", ".zprofile", ".profile", ".zshenv"],
                 shebangs: ["sh", "bash", "zsh", "dash", "ksh"], lineComment: "#", autoClosePairs: jsPairs, grammar: "bash",
                 indentAfter: ["{", "(", "then", "do"], dedentStart: ["}", ")", "fi", "done", "esac"]),
        Language(id: "markdown", name: "Markdown", extensions: ["md", "markdown", "mdown", "mkd", "mdx"],
                 blockComment: ("<!--", "-->"),
                 autoClosePairs: [("(", ")"), ("[", "]"), ("{", "}"), ("`", "`"), ("\"", "\"")], grammar: "markdown",
                 indentAfter: [], dedentStart: [], isProse: true),
        Language(id: "yaml", name: "YAML", extensions: ["yaml", "yml"], fileNames: [".clang-format"], lineComment: "#",
                 grammar: "yaml", indentAfter: [":"], dedentStart: []),
        Language(id: "toml", name: "TOML", extensions: ["toml"], fileNames: ["Cargo.lock", "Pipfile"], lineComment: "#",
                 grammar: "toml", indentAfter: [], dedentStart: []),
        Language(id: "c", name: "C", extensions: ["c", "h"], lineComment: "//", blockComment: cStyle, grammar: "c"),
        Language(id: "cpp", name: "C++", extensions: ["cpp", "cc", "cxx", "hpp", "hh", "hxx", "mm", "m"], lineComment: "//", blockComment: cStyle, grammar: "c"),
        Language(id: "makefile", name: "Makefile", extensions: ["mk", "mak"], fileNames: ["Makefile", "makefile", "GNUmakefile"],
                 lineComment: "#", indentAfter: [":"], dedentStart: []),
        Language(id: "dockerfile", name: "Dockerfile", extensions: ["dockerfile"], fileNames: ["Dockerfile", "Containerfile"],
                 lineComment: "#", indentAfter: [], dedentStart: []),
        Language(id: "ruby", name: "Ruby", extensions: ["rb", "rake", "gemspec"], fileNames: ["Gemfile", "Rakefile", "Podfile", "Fastfile"],
                 shebangs: ["ruby"], lineComment: "#", indentAfter: ["do", "{", "(", "["], dedentStart: ["end", "}", ")", "]"]),
        Language(id: "sql", name: "SQL", extensions: ["sql"], lineComment: "--", blockComment: cStyle),
        Language(id: "ini", name: "INI", extensions: ["ini", "cfg", "conf", "properties", "env"], fileNames: [".gitconfig", ".editorconfig", ".env"],
                 lineComment: "#", indentAfter: [], dedentStart: []),
        Language(id: "ignore", name: "Ignore", fileNames: [".gitignore", ".dockerignore", ".npmignore", ".gitattributes"],
                 lineComment: "#", indentAfter: [], dedentStart: []),
        Language(id: "diff", name: "Diff", extensions: ["diff", "patch"], indentAfter: [], dedentStart: []),
        Language(id: "git-commit", name: "Git Commit Message", fileNames: ["COMMIT_EDITMSG", "MERGE_MSG", "TAG_EDITMSG"],
                 lineComment: "#", indentAfter: [], dedentStart: [], isProse: true),
        Language.plainText,
    ]

    public static func language(id: String) -> Language? { all.first { $0.id == id } }

    /// Detects a language from a file name and (optionally) the first line.
    public static func detect(fileName: String, firstLine: String? = nil) -> Language {
        let lower = fileName.lowercased()
        if let l = all.first(where: { $0.fileNames.contains(fileName) || $0.fileNames.map { $0.lowercased() }.contains(lower) }) { return l }
        let ext = (fileName as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let l = all.first(where: { $0.extensions.contains(ext) }) { return l }
        if let first = firstLine, first.hasPrefix("#!") {
            let parts = first.dropFirst(2).split(separator: " ").map(String.init)
            var interp = (parts.first.map { ($0 as NSString).lastPathComponent }) ?? ""
            if interp == "env", parts.count > 1 { interp = parts[1] }
            if let l = all.first(where: { lang in lang.shebangs.contains { interp.hasPrefix($0) } }) { return l }
        }
        return .plainText
    }
}
