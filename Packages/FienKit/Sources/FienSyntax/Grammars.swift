import Foundation
import SwiftTreeSitter
import TSSwift
import TSJavaScript
import TSTypeScript
import TSTSX
import TSPython
import TSGo
import TSRust
import TSJSON
import TSHTML
import TSCSS
import TSBash
import TSMarkdown
import TSMarkdownInline
import TSYAML
import TSTOML
import TSC
import TSHTMLDjango
import TSJinja
import TSJinjaInline
import TSEmbeddedTemplate
import TSTwig
import TSBlade
import TSLiquid
import TSGlimmer
import TSGoTemplate

/// A loaded Tree-sitter grammar with its queries.
public final class SyntaxGrammar: @unchecked Sendable {
    public let name: String
    public let language: SwiftTreeSitter.Language
    public let highlights: Query?
    public let injections: Query?
    public let tags: Query?
    /// For identical node ranges: nvim-style queries let later patterns win; tree-sitter CLI queries let earlier ones win.
    public let laterPatternsWin: Bool

    init(name: String, pointer: OpaquePointer, laterPatternsWin: Bool) {
        self.name = name
        self.laterPatternsWin = laterPatternsWin
        let lang = SwiftTreeSitter.Language(language: pointer)
        self.language = lang
        func load(_ file: String) -> Query? {
            guard let url = Bundle.module.url(forResource: file, withExtension: "scm", subdirectory: "queries/\(name)"),
                  let data = try? Data(contentsOf: url) else { return nil }
            do { return try Query(language: lang, data: data) } catch {
                NSLog("Fien: failed to load \(name)/\(file).scm: \(error)")
                return nil
            }
        }
        highlights = load("highlights")
        injections = load("injections")
        tags = load("tags")
    }
}

public enum GrammarRegistry {
    nonisolated(unsafe) private static var cache: [String: SyntaxGrammar] = [:]
    private static let lock = NSLock()

    static func pointer(for name: String) -> (OpaquePointer, Bool)? {
        switch name {
        case "swift": return (tree_sitter_swift(), true)
        case "javascript": return (tree_sitter_javascript(), false)
        case "typescript": return (tree_sitter_typescript(), false)
        case "tsx": return (tree_sitter_tsx(), false)
        case "python": return (tree_sitter_python(), false)
        case "go": return (tree_sitter_go(), false)
        case "rust": return (tree_sitter_rust(), false)
        case "json": return (tree_sitter_json(), false)
        case "html": return (tree_sitter_html(), false)
        case "css": return (tree_sitter_css(), false)
        case "bash": return (tree_sitter_bash(), false)
        case "markdown": return (tree_sitter_markdown(), true)
        case "markdown_inline": return (tree_sitter_markdown_inline(), true)
        case "yaml": return (tree_sitter_yaml(), false)
        case "toml": return (tree_sitter_toml(), false)
        case "c": return (tree_sitter_c(), false)
        // Templating languages (queries adapted from nvim-treesitter: later patterns win).
        // Some grammars serve several languages, each with its own query folder: ERB and EJS
        // embed different code, and Go templates are written in HTML or YAML.
        case "htmldjango": return (tree_sitter_htmldjango(), true)
        case "jinja": return (tree_sitter_jinja(), true)
        case "jinja_inline": return (tree_sitter_jinja_inline(), true)
        case "erb", "ejs": return (tree_sitter_embedded_template(), true)
        case "twig": return (tree_sitter_twig(), true)
        case "blade": return (tree_sitter_blade(), true)
        case "liquid": return (tree_sitter_liquid(), true)
        case "glimmer": return (tree_sitter_glimmer(), true)
        case "gotmpl", "gotmpl_yaml": return (tree_sitter_gotmpl(), true)
        default: return nil
        }
    }

    public static func grammar(named name: String) -> SyntaxGrammar? {
        lock.lock()
        defer { lock.unlock() }
        if let g = cache[name] { return g }
        guard let (p, later) = pointer(for: name) else { return nil }
        let g = SyntaxGrammar(name: name, pointer: p, laterPatternsWin: later)
        cache[name] = g
        return g
    }

    /// Maps a fenced-code info string / injection language name to a grammar name.
    public static func grammarName(forInjection raw: String) -> String? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        switch s {
        case "swift": return "swift"
        case "js", "javascript", "jsx", "mjs", "cjs", "node": return "javascript"
        case "ts", "typescript", "mts": return "typescript"
        case "tsx": return "tsx"
        case "py", "python", "python3": return "python"
        case "go", "golang": return "go"
        case "rs", "rust": return "rust"
        case "json", "jsonc", "json5": return "json"
        case "html", "xhtml", "htm": return "html"
        case "css", "scss": return "css"
        case "sh", "bash", "shell", "zsh", "console", "shellscript": return "bash"
        case "md", "markdown": return "markdown"
        case "markdown_inline": return "markdown_inline"
        case "yaml", "yml": return "yaml"
        case "toml": return "toml"
        case "c", "h", "cpp", "c++", "objc", "objective-c", "cc": return "c"
        case "jinja_inline": return "jinja_inline"
        case "htmldjango", "django": return "htmldjango"
        case "jinja", "jinja2", "nunjucks": return "jinja"
        case "twig": return "twig"
        case "liquid": return "liquid"
        case "handlebars", "hbs", "glimmer", "mustache": return "glimmer"
        case "erb": return "erb"
        case "ejs": return "ejs"
        case "gotmpl", "gohtml": return "gotmpl"
        default: return nil
        }
    }
}
