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
    /// Template tags closed when the opener is typed: (`"{% "`, `" %}"`) turns `{%` into
    /// `{% | %}`. Spaces in the strings are inserted too.
    public let templateTags: [(String, String)]

    public init(id: String, name: String, extensions: [String] = [], fileNames: [String] = [], shebangs: [String] = [],
                lineComment: String? = nil, blockComment: (String, String)? = nil,
                brackets: [(String, String)] = [("(", ")"), ("[", "]"), ("{", "}")],
                autoClosePairs: [(String, String)] = [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'")],
                grammar: String? = nil, indentAfter: [String] = ["{", "(", "["], dedentStart: [String] = ["}", ")", "]"],
                isProse: Bool = false, templateTags: [(String, String)] = []) {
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
        self.templateTags = templateTags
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
        Language(id: "json", name: "JSON", extensions: ["json", "jsonc", "json5", "webmanifest"], fileNames: [".prettierrc", ".eslintrc", ".babelrc", ".kateproject", "composer.lock", "flake.lock", "Pipfile.lock", "deno.lock"],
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
        Language(id: "toml", name: "TOML", extensions: ["toml"], fileNames: ["Cargo.lock", "Pipfile", "uv.lock", "poetry.lock", "pdm.lock"], lineComment: "#",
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
        // Templating languages.
        Language(id: "django-html", name: "Django HTML", extensions: ["djhtml", "django", "dtl"], blockComment: ("{#", "#}"),
                 autoClosePairs: htmlPairs, grammar: "htmldjango", indentAfter: [">"], dedentStart: ["</", "{% end", "{% el", "{% empty"],
                 templateTags: braceTags),
        Language(id: "jinja", name: "Jinja", extensions: ["jinja", "jinja2", "j2", "njk", "nunjucks"], blockComment: ("{#", "#}"),
                 autoClosePairs: htmlPairs, grammar: "jinja", indentAfter: [">"], dedentStart: ["</", "{% end", "{% el", "{%- end", "{%- el"],
                 templateTags: braceTags),
        Language(id: "erb", name: "ERB", extensions: ["erb", "rhtml", "html.erb"], blockComment: ("<%#", "%>"),
                 autoClosePairs: htmlPairs, grammar: "erb", indentAfter: [">"], dedentStart: ["</", "<% end", "<% else", "<% elsif"],
                 templateTags: [("<% ", " %>")]),
        Language(id: "ejs", name: "EJS", extensions: ["ejs"], blockComment: ("<%#", "%>"),
                 autoClosePairs: htmlPairs, grammar: "ejs", indentAfter: [">"], dedentStart: ["</", "<% }"],
                 templateTags: [("<% ", " %>")]),
        Language(id: "twig", name: "Twig", extensions: ["twig", "html.twig"], blockComment: ("{#", "#}"),
                 autoClosePairs: htmlPairs, grammar: "twig", indentAfter: [">"], dedentStart: ["</", "{% end", "{% el"],
                 templateTags: braceTags),
        Language(id: "blade", name: "Blade", extensions: ["blade.php"], blockComment: ("{{--", "--}}"),
                 autoClosePairs: htmlPairs, grammar: "blade", indentAfter: [">"], dedentStart: ["</", "@end", "@else"],
                 templateTags: [("{{ ", " }}"), ("{!! ", " !!}")]),
        Language(id: "liquid", name: "Liquid", extensions: ["liquid"], blockComment: ("{% comment %}", "{% endcomment %}"),
                 autoClosePairs: htmlPairs, grammar: "liquid", indentAfter: [">"], dedentStart: ["</", "{% end", "{% els", "{%- end"],
                 templateTags: braceTags),
        Language(id: "handlebars", name: "Handlebars", extensions: ["hbs", "handlebars", "mustache"], blockComment: ("{{!--", "--}}"),
                 autoClosePairs: htmlPairs, grammar: "glimmer", indentAfter: [">"], dedentStart: ["</", "{{/", "{{else"],
                 templateTags: [("{{", "}}")]),
        Language(id: "go-template", name: "Go Template", extensions: ["tmpl", "gotmpl", "gohtml", "html.tmpl"], blockComment: ("{{/*", "*/}}"),
                 autoClosePairs: htmlPairs, grammar: "gotmpl", indentAfter: [">"], dedentStart: ["</", "{{ end", "{{- end", "{{ else", "{{- else"],
                 templateTags: [("{{ ", " }}")]),
        Language(id: "helm", name: "Helm Template", extensions: ["yaml.tmpl", "yml.tmpl", "yaml.gotmpl"], lineComment: "#", blockComment: ("{{/*", "*/}}"),
                 grammar: "gotmpl_yaml", indentAfter: [":"], dedentStart: ["{{ end", "{{- end", "{{ else", "{{- else"],
                 templateTags: [("{{ ", " }}")]),
        Language.plainText,
    ]

    static let htmlPairs: [(String, String)] = [("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'")]
    static let braceTags: [(String, String)] = [("{% ", " %}"), ("{{ ", " }}"), ("{# ", " #}")]

    public static func language(id: String) -> Language? { all.first { $0.id == id } }

    /// Detects a language from a file name and (optionally) the first line.
    public static func detect(fileName: String, firstLine: String? = nil) -> Language {
        let lower = fileName.lowercased()
        if let l = all.first(where: { $0.fileNames.contains(fileName) || $0.fileNames.map { $0.lowercased() }.contains(lower) }) { return l }
        if let l = byCompoundExtension(lower) { return l }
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

    /// Detects a language from a whole path, in this order: `associations` (glob → language id or
    /// name), the file name and extension, the project around the file (Django, Hugo and Helm
    /// folders), then the text itself (`head`: the start of the file) for template tags in HTML.
    public static func detect(path: String, head: String? = nil, associations: [String: String] = [:],
                              fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Language {
        if let l = associated(path: path, associations: associations) { return l }
        let name = (path as NSString).lastPathComponent
        let firstLine = head.map { String($0.prefix { $0 != "\n" }.prefix(200)) }
        let base = detect(fileName: name, firstLine: firstLine)
        guard base.id == "html" || base.id == "yaml" || name.lowercased().hasSuffix(".tpl") else { return base }
        if let l = byProject(path: path, base: base, fileExists: fileExists) { return l }
        if base.id == "html", let head, let l = sniffTemplate(head) { return l }
        return base
    }

    /// The language for `path` from user associations: a pattern without "/" matches the file
    /// name; one with "/" matches the end of the path at a folder boundary (or the whole path if it
    /// starts with "/"). Globs: `*` and `?` never cross "/", `**/` matches zero or more folders,
    /// `/**` everything below. The longest matching pattern wins; equal lengths are tie-broken
    /// lexicographically so the result never depends on dictionary order.
    public static func associated(path: String, associations: [String: String]) -> Language? {
        let name = (path as NSString).lastPathComponent
        let ordered = associations.sorted { a, b in
            a.key.count != b.key.count ? a.key.count > b.key.count : a.key < b.key
        }
        for (pattern, target) in ordered {
            let matches = pattern.contains("/") ? pathGlob(pattern, path) : glob(pattern, name)
            guard matches else { continue }
            let t = target.lowercased()
            if let l = all.first(where: { $0.id == t || $0.name.lowercased() == t }) { return l }
        }
        return nil
    }

    /// Matches a single path component (no "/" in `s`); `**` inside a component acts like `*`.
    static func glob(_ pattern: String, _ s: String) -> Bool {
        var p = pattern
        while p.contains("**") { p = p.replacingOccurrences(of: "**", with: "*") }
        return fnmatch(p, s, FNM_CASEFOLD | FNM_PATHNAME) == 0
    }

    /// Matches a slash-containing glob against the end of `path` (component-wise).
    static func pathGlob(_ pattern: String, _ path: String) -> Bool {
        let anchored = pattern.hasPrefix("/")
        var pat = pattern.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if !anchored { pat.insert("**", at: 0) }
        let comps = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return matchComponents(pat[...], comps[...])
    }

    private static func matchComponents(_ p: ArraySlice<String>, _ s: ArraySlice<String>) -> Bool {
        guard let first = p.first else { return s.isEmpty }
        if first == "**" {
            let rest = p.dropFirst()
            if rest.first == "**" { return matchComponents(rest, s) }
            var i = s.startIndex
            while true {
                if matchComponents(rest, s[i...]) { return true }
                if i == s.endIndex { return false }
                i += 1
            }
        }
        guard let head = s.first, glob(first, head) else { return false }
        return matchComponents(p.dropFirst(), s.dropFirst())
    }

    /// Extensions with a dot in them (`html.erb`, `blade.php`) win over the last extension.
    static func byCompoundExtension(_ lowerName: String) -> Language? {
        var best: (Language, Int)?
        for l in all {
            for e in l.extensions where e.contains(".") && lowerName.hasSuffix("." + e) {
                if e.count > (best?.1 ?? 0) { best = (l, e.count) }
            }
        }
        return best?.0
    }

    /// Template languages implied by where the file is: a Django project's `templates/`, a Hugo
    /// site's `layouts/`, a Helm chart's `templates/`.
    static func byProject(path: String, base: Language, fileExists: (String) -> Bool) -> Language? {
        let parts = (path as NSString).pathComponents
        guard parts.count > 2 else { return nil }
        let dirs = parts.dropLast()
        func dir(_ upTo: Int) -> String { NSString.path(withComponents: Array(parts[...upTo])) }
        for i in stride(from: dirs.count - 1, through: 1, by: -1) {
            let folder = parts[i]
            if folder == "templates" {
                let parent = dir(i - 1)
                if fileExists((parent as NSString).appendingPathComponent("Chart.yaml")) {
                    return language(id: base.id == "html" ? "go-template" : "helm")
                }
                if base.id == "html" {
                    // manage.py sits at the project root, a few levels above any templates folder.
                    for j in stride(from: i - 1, through: max(0, i - 4), by: -1)
                    where fileExists((dir(j) as NSString).appendingPathComponent("manage.py")) {
                        return language(id: "django-html")
                    }
                }
            }
            if folder == "layouts", base.id == "html" {
                let parent = dir(i - 1)
                for f in ["hugo.toml", "hugo.yaml", "hugo.json", "config.toml"]
                where fileExists((parent as NSString).appendingPathComponent(f)) {
                    return language(id: "go-template")
                }
            }
        }
        return nil
    }

    /// Template tags in the start of an HTML file.
    static func sniffTemplate(_ head: String) -> Language? {
        let h = head.prefix(8192)
        if h.contains("{{#") || h.contains("{{/") || h.contains("{{>") { return language(id: "handlebars") }
        if h.contains("{%") { return language(id: "django-html") }
        if h.contains("<%=") || h.contains("<% ") || h.contains("<%-") { return language(id: "ejs") }
        if h.contains("{{ end") || h.contains("{{- ") || h.contains("{{ define") || h.contains("{{ template") { return language(id: "go-template") }
        return nil
    }
}
