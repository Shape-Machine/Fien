import Foundation

/// How a language server can be installed.
public enum InstallMethod: Sendable, Hashable, Codable {
    public enum Archive: String, Sendable, Hashable, Codable {
        case gz, zip, tarGz, none
    }

    /// Ships with the system / Xcode (located via `xcrun --find`). The hint is shown to the user.
    case system(hint: String)
    /// `npm install --prefix <dir> <packages>`; the binary is `node_modules/.bin/<binName>`.
    case npm(packages: [String], binName: String)
    /// `GOBIN=<dir>/bin go install <module>`.
    case goInstall(module: String, binName: String)
    /// Download the latest GitHub release asset matching `assetPattern`.
    /// Placeholders: `{arch}` = aarch64|x86_64, `{os}` = darwin; `*` matches any run of characters.
    /// `binaryPathInArchive` is relative to the install dir (defaults to the first executable name).
    case githubRelease(repo: String, assetPattern: String, archive: Archive, binaryPathInArchive: String?)
    /// Hint-only: Homebrew formula.
    case brew(formula: String)
}

/// A language server Fien knows how to find and (possibly) install.
public struct ServerDefinition: Sendable, Identifiable, Codable, Hashable {
    public var id: String
    public var name: String
    /// Language ids this server is the preferred choice for.
    public var languages: [String]
    /// Language ids this server can serve when no preferred server is available.
    public var fallbackLanguages: [String]
    /// Executable names to look for on PATH (first is canonical).
    public var executableNames: [String]
    public var arguments: [String]
    public var install: InstallMethod
    /// Several definitions may share one installation (e.g. vscode-langservers-extracted).
    public var installGroup: String?
    public var initializationOptions: JSONValue?
    public var settings: JSONValue?
    public var homepage: URL?

    public init(id: String, name: String, languages: [String], fallbackLanguages: [String] = [],
                executableNames: [String], arguments: [String] = [], install: InstallMethod,
                installGroup: String? = nil, initializationOptions: JSONValue? = nil, settings: JSONValue? = nil,
                homepage: URL? = nil) {
        self.id = id
        self.name = name
        self.languages = languages
        self.fallbackLanguages = fallbackLanguages
        self.executableNames = executableNames
        self.arguments = arguments
        self.install = install
        self.installGroup = installGroup
        self.initializationOptions = initializationOptions
        self.settings = settings
        self.homepage = homepage
    }

    /// Directory name under the install root.
    public var installDirectoryName: String { installGroup ?? id }

    /// Path (relative to the install directory) of the executable after a Fien install, if Fien can install it.
    public var installedExecutableRelativePath: String? {
        switch install {
        case .npm(_, let bin): "node_modules/.bin/\(bin)"
        case .goInstall(_, let bin): "bin/\(bin)"
        case .githubRelease(_, _, _, let path): path ?? executableNames.first
        case .system, .brew: nil
        }
    }

    /// Whether Fien can install this server itself (vs. showing a hint).
    public var isInstallable: Bool { installedExecutableRelativePath != nil }
}

public enum ServerRegistry {
    public static let builtIn: [ServerDefinition] = [
        ServerDefinition(
            id: "sourcekit-lsp", name: "SourceKit-LSP",
            languages: ["swift"], fallbackLanguages: ["c", "cpp", "objective-c", "objective-cpp"],
            executableNames: ["sourcekit-lsp"],
            install: .system(hint: "SourceKit-LSP ships with Xcode and the Swift toolchain. Install Xcode or the Command Line Tools (xcode-select --install)."),
            homepage: URL(string: "https://github.com/swiftlang/sourcekit-lsp")),
        ServerDefinition(
            id: "clangd", name: "clangd",
            languages: ["c", "cpp", "objective-c", "objective-cpp"],
            executableNames: ["clangd"],
            install: .system(hint: "clangd ships with Xcode (xcrun clangd) or via Homebrew: brew install llvm."),
            homepage: URL(string: "https://clangd.llvm.org")),
        ServerDefinition(
            id: "typescript-language-server", name: "TypeScript Language Server",
            languages: ["typescript", "typescriptreact", "javascript", "javascriptreact"],
            executableNames: ["typescript-language-server"], arguments: ["--stdio"],
            install: .npm(packages: ["typescript-language-server", "typescript"], binName: "typescript-language-server"),
            homepage: URL(string: "https://github.com/typescript-language-server/typescript-language-server")),
        ServerDefinition(
            id: "basedpyright", name: "basedpyright",
            languages: ["python"],
            executableNames: ["basedpyright-langserver"], arguments: ["--stdio"],
            install: .npm(packages: ["basedpyright"], binName: "basedpyright-langserver"),
            homepage: URL(string: "https://docs.basedpyright.com")),
        ServerDefinition(
            id: "pyright", name: "Pyright",
            languages: ["python"],
            executableNames: ["pyright-langserver"], arguments: ["--stdio"],
            install: .npm(packages: ["pyright"], binName: "pyright-langserver"),
            homepage: URL(string: "https://github.com/microsoft/pyright")),
        ServerDefinition(
            id: "djlsp", name: "Django Template LSP",
            languages: ["django-html"],
            executableNames: ["djlsp"],
            install: .system(hint: "Install it with Python: pipx install django-template-lsp (or uv tool install django-template-lsp)."),
            homepage: URL(string: "https://github.com/fourdigits/django-template-lsp")),
        ServerDefinition(
            id: "gopls", name: "gopls",
            languages: ["go", "gomod", "gowork"],
            executableNames: ["gopls"],
            install: .goInstall(module: "golang.org/x/tools/gopls@latest", binName: "gopls"),
            homepage: URL(string: "https://pkg.go.dev/golang.org/x/tools/gopls")),
        ServerDefinition(
            id: "rust-analyzer", name: "rust-analyzer",
            languages: ["rust"],
            executableNames: ["rust-analyzer"],
            install: .githubRelease(repo: "rust-lang/rust-analyzer", assetPattern: "rust-analyzer-{arch}-apple-darwin.gz",
                                    archive: .gz, binaryPathInArchive: nil),
            homepage: URL(string: "https://rust-analyzer.github.io")),
        ServerDefinition(
            id: "vscode-html-language-server", name: "HTML Language Server",
            languages: ["html"],
            executableNames: ["vscode-html-language-server"], arguments: ["--stdio"],
            install: .npm(packages: ["vscode-langservers-extracted"], binName: "vscode-html-language-server"),
            installGroup: "vscode-langservers-extracted",
            initializationOptions: ["provideFormatter": true, "embeddedLanguages": ["css": true, "javascript": true]],
            homepage: URL(string: "https://github.com/hrsh7th/vscode-langservers-extracted")),
        ServerDefinition(
            id: "vscode-css-language-server", name: "CSS Language Server",
            languages: ["css", "scss", "less"],
            executableNames: ["vscode-css-language-server"], arguments: ["--stdio"],
            install: .npm(packages: ["vscode-langservers-extracted"], binName: "vscode-css-language-server"),
            installGroup: "vscode-langservers-extracted",
            initializationOptions: ["provideFormatter": true],
            settings: ["css": ["validate": true], "scss": ["validate": true], "less": ["validate": true]],
            homepage: URL(string: "https://github.com/hrsh7th/vscode-langservers-extracted")),
        ServerDefinition(
            id: "vscode-json-language-server", name: "JSON Language Server",
            languages: ["json", "jsonc"],
            executableNames: ["vscode-json-language-server"], arguments: ["--stdio"],
            install: .npm(packages: ["vscode-langservers-extracted"], binName: "vscode-json-language-server"),
            installGroup: "vscode-langservers-extracted",
            initializationOptions: ["provideFormatter": true],
            settings: ["json": ["validate": ["enable": true], "format": ["enable": true]]],
            homepage: URL(string: "https://github.com/hrsh7th/vscode-langservers-extracted")),
        ServerDefinition(
            id: "yaml-language-server", name: "YAML Language Server",
            languages: ["yaml"],
            executableNames: ["yaml-language-server"], arguments: ["--stdio"],
            install: .npm(packages: ["yaml-language-server"], binName: "yaml-language-server"),
            settings: ["yaml": ["validate": true, "hover": true, "completion": true, "format": ["enable": true]],
                       "redhat": ["telemetry": ["enabled": false]]],
            homepage: URL(string: "https://github.com/redhat-developer/yaml-language-server")),
        ServerDefinition(
            id: "bash-language-server", name: "Bash Language Server",
            languages: ["bash", "shellscript", "sh", "zsh"],
            executableNames: ["bash-language-server"], arguments: ["start"],
            install: .npm(packages: ["bash-language-server"], binName: "bash-language-server"),
            homepage: URL(string: "https://github.com/bash-lsp/bash-language-server")),
        ServerDefinition(
            id: "marksman", name: "Marksman",
            languages: ["markdown"],
            executableNames: ["marksman"], arguments: ["server"],
            install: .githubRelease(repo: "artemave/marksman", assetPattern: "marksman-macos", archive: .none,
                                    binaryPathInArchive: nil),
            homepage: URL(string: "https://github.com/artemave/marksman")),
        ServerDefinition(
            id: "taplo", name: "Taplo",
            languages: ["toml"],
            executableNames: ["taplo"], arguments: ["lsp", "stdio"],
            install: .githubRelease(repo: "tamasfe/taplo", assetPattern: "taplo-darwin-{arch}.gz", archive: .gz,
                                    binaryPathInArchive: nil),
            homepage: URL(string: "https://taplo.tamasfe.dev")),
    ]

    public static func definition(id: String, in registry: [ServerDefinition] = builtIn) -> ServerDefinition? {
        registry.first { $0.id == id }
    }

    /// Expands `{arch}` / `{os}` in an asset pattern for the running machine.
    public static func expandAssetPattern(_ pattern: String, arch: String = currentArch, os: String = "darwin") -> String {
        pattern.replacingOccurrences(of: "{arch}", with: arch).replacingOccurrences(of: "{os}", with: os)
    }

    public static var currentArch: String {
        #if arch(arm64)
        "aarch64"
        #else
        "x86_64"
        #endif
    }

    /// Glob-style match supporting `*`.
    public static func assetMatches(_ name: String, pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 1 { return name == pattern }
        var rest = Substring(name)
        guard rest.hasPrefix(parts[0]) else { return false }
        rest = rest.dropFirst(parts[0].count)
        for part in parts.dropFirst().dropLast() where !part.isEmpty {
            guard let r = rest.range(of: part) else { return false }
            rest = rest[r.upperBound...]
        }
        return rest.hasSuffix(parts.last!)
    }
}
